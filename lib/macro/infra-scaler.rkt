#lang racket/base

;; =============================================================================
;; Stage 5 Controller: Steady-State Infrastructure Scaler
;; (`lib/macro/infra-scaler.rkt`)
;;
;; Scales production facilities, Terran TechLab/Reactor stoichiometry, Zerg Queens
;; & Macro Hatcheries, and upgrade bays strictly from resource flow conservation:
;;   1. `N*_F` matches combat mineral flow (+ smooth bank-flush above 600M) to
;;      per-facility mineral throughput weighted by `comp-mix`.
;;   2. Terran TechLab/Reactor ratio `rho_TL(F)` matches TechLab unit build-time
;;      share on Barracks, Factory, and Starport.
;;   3. Zerg Queens scale on `'townhall-any` (`Q* <= 8`) and Macro Hatcheries trigger
;;      when mineral flow exceeds Larva spending capacity by > 20%.
;;   4. Upgrade bays scale `1 -> 2` on >= 3 bases with safe army coverage.
;; =============================================================================

(require racket/list
         racket/math
         racket/set
         "../../builds/schema.rkt"
         "../sc2-game-constants.rkt"
         (only-in "../perception/frame-perception.rkt"
                  frame-perception?
                  fp-ally-army-supply
                  frame-perception-ally-total-counts
                  frame-perception-ally-workers
                  frame-perception-ally-ths
                  frame-perception-ally-tech-bldgs
                  frame-perception-ally-prod-bldgs
                  frame-perception-ally-in-prog-bldgs
                  frame-perception-ally-all-grid
                  frame-perception-enemy-all-grid
                  frame-perception-enemy-combat-units
                  frame-perception-enemy-cloaked-or-burrowed
                  frame-perception-threat-summary
                  threat-summary?
                  threat-summary-enemy-prod-bldg-cnt
                  spatial-grid-entries
                  spatial-grid-count
                  fp-grid-for-each-within
                  fp-grid-ormap-within
                  fp-entry-combat?
                  fp-entry-air?
                  fp-entry-bldg?
                  fp-entry-sym
                  fp-entry-unit
                  fp-entry-val
                  fp-entry-x
                  fp-entry-y
                  fp-ally-army-val
                  fp-enemy-count
                  fp-enemy-near-th-14?
                  fp-enemy-near-th-26?)
         "../opponent-world-model.rkt"
         "../plan/pro-curves.rkt"
         "../neural/goal-cortex.rkt"
         "macro-types.rkt"
         "tech-dag.rkt"
         "resource-ledger.rkt"
         (only-in "bo-executor.rkt"
                  dedup-in-progress-th-morph-bldgs)
         "worker-and-expand-governor.rkt")

(provide perception-aware-total-bldgs
         plan-terran-addons!
         detect-early-tvp-3gate-chargelot-rush?
         maxout-midgame-prod-accel-active?
         compute-maxout-prod-accel-steps
         run-infra-scaler!)

(define INFRA-BANK-FLUSH-PIVOT-MIN   350.0) ; physics: > 350M bank flushes into extra facilities over 36s
(define INFRA-BANK-FLUSH-WINDOW-SEC  36.0)  ; governor-param: 36s bank-flush amortization window
(define INFRA-GOAL-SCALE-FLOOR       0.45)  ; governor-param: >= 0.45 neural infra activation enables smooth scaling
(define INFRA-THROUGHPUT-HEADROOM    1.10)  ; governor-param: 1.10x facility capacity margin prevents float
(define INFRA-MAX-PENDING-PER-FAMILY 2)     ; governor-param: cap 2 concurrent builds per facility family
(define INFRA-ZERG-MACRO-HATCH-MIN   450)   ; physics: >= 450M required before adding Macro Hatchery
(define INFRA-ZERG-BANK-STARVED-MIN  650)   ; physics: >= 650M with <= 3 Larvae forces Macro Hatchery
(define INFRA-ZERG-LARVA-OVERFLOW    1.20)  ; governor-param: > 1.20x income/larva-drain triggers Macro Hatch
(define INFRA-SINGLE-BAY-MIN-WORKERS 28)    ; pro-data: >= 28 workers on >= 2 bases unlocks 1st upgrade bay
(define INFRA-DUAL-BAY-MIN-WORKERS   46)    ; pro-data: >= 46 workers on >= 3 bases unlocks 2nd P/T upgrade bay
(define INFRA-DUAL-BAY-MATURE-W      50)    ; pro-data: >= 50 workers unlocks Zerg 2nd bay & unsafe-army dual bay
(define INFRA-FIRST-BAY-CADENCE-FRAME  5712) ; pro-data: 4:15 (5712f @ 22.4fps) universal 1st upgrade bay cadence start
(define INFRA-FIRST-BAY-MIN-WORKERS    28)   ; pro-data: >= 28 workers on >= 2 bases (ready or constructing) funds 4:15 1st upgrade bay
(define INFRA-SECOND-BAY-CADENCE-SEC   360.0) ; pro-data: 6:00 (360.0s) 2nd parallel upgrade bay cadence on >= 3 bases
(define INFRA-SECOND-BAY-MIN-WORKERS   50)   ; pro-data: >= 50 workers on >= 3 bases sustains 2nd EBay / Evo Chamber
(define INFRA-SECOND-FORGE-MIN-WORKERS 38)   ; pro-data: >= 38 Probes on >= 3 bases sustains double-Forge +1/+1 cadence
(define INFRA-UPG2-PREREQ-MIN-WORKERS  46)   ; pro-data: >= 46 workers on >= 2 bases unlocks +2/+2 tech prerequisite
(define INFRA-UPG2-PREREQ-MIN-PROG     0.40) ; physics: >= 40% +1 progress leaves ~68s for 36-57s +2/+2 prerequisite
(define INFRA-UPG3-PREREQ-MIN-PROG     0.20) ; physics: >= 20% +2 progress leaves ~108s for 36s Pit + 71s Hive chain
(define INFRA-RUSH-DEFENSE-2ND-MIN   150)   ; physics: 150M exact cost of defensive Barracks/Gateway
(define INFRA-BACKBONE-RESERVE-SEC   15.0)  ; governor-param: <= 15.0s save horizon for missing Gate/Rax backbone
(define INFRA-MECH-AIR-HEAVY-SHARE   0.45)  ; governor-param: >= 0.45 Fac+Starport or Robo+Stargate share shifts infra curve
(define INFRA-PRIM-PROD-BW-CAP       (quotient (* 7 SC2-MAX-SUPPLY) 100)) ; physics: 14 primary Rax/Gate remaxes 140 combat supply within 200-cap bandwidth
(define INFRA-MAXOUT-AMORT-HAVE-FLOOR (quotient SC2-MAX-SUPPLY 20))       ; physics: >= 10 active Rax/Gate at >= 192/200 supply needs zero bank-amort inflation
(define INFRA-TERRAN-RAX-PER-SAT-BASE 2.4)                                ; physics: ~14.5 M/s saturated mineral base / ~6.0 M/s Reactor+TechLab Rax burn
(define INFRA-TERRAN-RAX-FLOOR-PER-SAT-BASE 2.0)                          ; physics: >= 2.0 Barracks per active saturated mineral base prevents 4-Rax starvation
(define INFRA-TERRAN-RAX-BW-CAP       (quotient (* 6 SC2-MAX-SUPPLY) 100)) ; physics: 12 Terran Barracks (~18 Bio slots) remaxes full 140-sup Bio within 200-cap
(define INFRA-TERRAN-RAX-MAXOUT-SUP   (- SC2-MAX-SUPPLY 12))              ; physics: >= 188/200 supply (<= 12 free supply) forbids adding new Barracks
(define INFRA-TERRAN-RAX-IDLE-SLOTS   3)                                  ; physics: >= 3 idle open Barracks slots proves existing Bio capacity is unsaturated
(define INFRA-HIGH-BANK-BURST-MIN     2000.0)                             ; physics: >= 2000M mineral bank triggers burst Barracks/Starport production scaling
(define INFRA-HIGH-BANK-BURST-MAXSUP  (- SC2-MAX-SUPPLY 8))               ; sc2-constant: < 192/200 supply permits high-bank burst production scaling
(define INFRA-MAXOUT-ACCEL-START-SEC  360.0)                              ; pro-data: 6:00 (360s) midgame max-out production acceleration onset
(define INFRA-MAXOUT-ACCEL-END-SEC    570.0)                              ; pro-data: 9:30 (570s) midgame max-out production acceleration ceiling
(define INFRA-MAXOUT-ACCEL-MIN-BANK   450.0)                              ; physics: > 450M mineral bank accelerates Barracks/Factory/Gateway/Macro-Hatchery
(define INFRA-MAXOUT-ACCEL-MAX-SUP    185)                                ; sc2-constant: < 185/200 supply allows 6:00..9:30 max-out production acceleration
(define INFRA-MAXOUT-ACCEL-MIN-W      42)                                 ; pro-data: balanced 3-base worker saturation floor for max-out production scaling

;; Pure 6:00..9:30 Max-Out Production Acceleration gate:
;; Active whenever mineral bank > 450M and supply < 185 with balanced worker saturation,
;; tightening 9:30..10:00 army value scaling across Barracks, Factory, Gateway, and Macro-Hatchery.
(define (maxout-midgame-prod-accel-active? sec avail-m supply-used workers r-bases posture)
  (and (>= sec INFRA-MAXOUT-ACCEL-START-SEC)
       (<= sec INFRA-MAXOUT-ACCEL-END-SEC)
       (> avail-m INFRA-MAXOUT-ACCEL-MIN-BANK)
       (< supply-used INFRA-MAXOUT-ACCEL-MAX-SUP)
       (or (>= r-bases 3) ; pro-data: 3+ base economy scales 6:00..9:30 max-out production freely
           (and (>= r-bases 2)
                (> avail-m 950.0))) ; physics: 2-base economy reserves 400M 3rd TownHall before >450M max-out facility acceleration
       (>= workers (min INFRA-MAXOUT-ACCEL-MIN-W (* 14 (min r-bases 3)))) ; pro-data: balanced >= 28w (2b) / >= 42w (3b+) worker saturation
       (not (memq posture '(defend-worker-rush cheese-commit)))))

(define (compute-maxout-prod-accel-steps sec avail-m supply-used workers r-bases posture)
  (if (maxout-midgame-prod-accel-active? sec avail-m supply-used workers r-bases posture)
      (+ 1 (inexact->exact (floor (/ (max 0.0 (- avail-m INFRA-MAXOUT-ACCEL-MIN-BANK)) 250.0)))) ; physics: +1 facility step per 250M above 450M
      0))

(define (ht-int ht k [d 0])
  (if (hash? ht)
      (let ([v (hash-ref ht k d)])
        (if (real? v) (max 0 (inexact->exact (floor v))) d))
      d))

(define (ht-fl ht k [d 0.0])
  (if (hash? ht)
      (let ([v (hash-ref ht k d)])
        (if (and (real? v) (< v +inf.0) (> v -inf.0))
            (exact->inexact v)
            d))
      d))

(define (clamp-int v lo hi)
  (max lo (min hi v)))

(define INFRA-GAS-BANK-FLUSH-PIVOT   180.0) ; physics: > 180G Vespene bank flushes into tech facilities over 36s
(define INFRA-LOW-GAS-DRAIN-FLOOR    0.85)  ; physics: < 0.85 G/s per-facility burn marks mineral-dominant Gate/Rax

;; Fog-consistent enemy building & unit queries combining OWM neural/remembered counts,
;; OWM implied-tech witnesses, Tech-DAG unit->structure implications, and live `frame-perception`.
(define (owm-or-fp-enemy-bldg-cnt owm sum fp sym)
  (define kb (if sum (opponent-world-summary-known-bldg-counts sum) (hasheq)))
  (define ku0 (if sum (opponent-world-summary-known-unit-counts sum) (hasheq)))
  (define cal-u0 (owm-calibrated-unit-counts owm))
  (define drop-unverified-phx?
    (and (opponent-world-model? owm)
         (not (owm-real-phoenix-verified? owm)))) ; physics: lone unverified Phoenix may be Sentry Hallucination (w44-7b1)
  (define ku (if (and drop-unverified-phx? (hash? ku0)) (hash-remove ku0 'phoenix) ku0))
  (define cal-u (if (and drop-unverified-phx? (hash? cal-u0)) (hash-remove cal-u0 'phoenix) cal-u0))
  (define iset (and (opponent-world-model? owm) (opponent-world-model-implied-tech-set owm)))
  (define implied-owm?
    (or (and (set-eq? iset) (set-member? iset sym))
        (and (hash? iset) (hash-ref iset sym #f))))
  (define implied-unit?
    (or (> (enemy-structures-implied-by-units cal-u (list sym)) 0)
        (> (enemy-structures-implied-by-units ku (list sym)) 0)))
  (max (ht-int kb sym 0)
       (if (frame-perception? fp) (fp-enemy-count fp sym) 0)
       (if (or implied-owm? implied-unit?) 1 0)))

(define (owm-or-fp-enemy-unit-cnt owm sum fp sym)
  (define ku (if sum (opponent-world-summary-known-unit-counts sum) (hasheq)))
  (define cal-u (owm-calibrated-unit-counts owm))
  (max (if (hash? cal-u) (inexact->exact (floor (ht-fl cal-u sym 0.0))) 0)
       (ht-int ku sym 0)
       (if (frame-perception? fp) (fp-enemy-count fp sym) 0)))

;; W62-P0-2D (#5189896) + W63-P0-2 (#5190006): Early < 5:45 TvP 1-3 base 3-Gate Chargelot / Zealot rush detector.
;; Shared canonical detector imported by counter-comp-solver.rkt so both layers agree identically.
(define (detect-early-tvp-3gate-chargelot-rush? input [enemy-dist #f])
  (and (eq? (macro-step-input-race input) 'Terran)
       (eq? (macro-step-input-enemy-race input) 'Protoss)
       (< (macro-step-input-frame input) 7728) ; pro-data: W63-P0-2 < 5:45 (7728f @ 22.4fps) early 1-3 base 3-Gate Chargelot rush window (#5190006)
       (let* ([owm (macro-step-input-owm input)]
              [sum (cond [(opponent-world-summary? owm) owm]
                         [(opponent-world-model? owm) (opponent-world-model-last-summary owm)]
                         [else #f])]
              [fp (macro-step-input-perception input)]
              [kb (if sum (opponent-world-summary-known-bldg-counts sum) (hasheq))]
              [ku (if sum (opponent-world-summary-known-unit-counts sum) (hasheq))]
              [conf-b (if sum (opponent-world-summary-confirmed-bases sum) 2)]
              [gw-cnt (max (+ (ht-int kb 'gateway 0) (ht-int kb 'warp-gate 0))
                           (if (frame-perception? fp)
                               (+ (fp-enemy-count fp 'gateway) (fp-enemy-count fp 'warp-gate))
                               0))]
              [twilight-cnt (max (ht-int kb 'twilight-council 0)
                                 (if (frame-perception? fp) (fp-enemy-count fp 'twilight-council) 0))]
              [robo-cnt (max (ht-int kb 'robotics-facility 0)
                             (if (frame-perception? fp) (fp-enemy-count fp 'robotics-facility) 0))]
              [sg-cnt (max (ht-int kb 'stargate 0)
                           (if (frame-perception? fp) (fp-enemy-count fp 'stargate) 0))]
              [z-cnt (max (if (hash? enemy-dist) (ht-fl enemy-dist 'zealot 0.0) 0.0)
                          (ht-fl (owm-calibrated-unit-counts owm) 'zealot 0.0)
                          (exact->inexact (ht-int ku 'zealot 0))
                          (if (frame-perception? fp) (exact->inexact (fp-enemy-count fp 'zealot)) 0.0))]
              [st-cnt (max (if (hash? enemy-dist) (ht-fl enemy-dist 'stalker 0.0) 0.0)
                           (ht-fl (owm-calibrated-unit-counts owm) 'stalker 0.0)
                           (exact->inexact (ht-int ku 'stalker 0))
                           (if (frame-perception? fp) (exact->inexact (fp-enemy-count fp 'stalker)) 0.0))]
              [has-chg? (not (not (memq 'charge (owm-calibrated-upgrades owm))))])
         (and (<= conf-b 3) ; pro-data: <= 3 Protoss bases (covers fast-3rd 3-Gate Chargelot timing #5190006)
              (>= gw-cnt 3) ; pro-data: >= 3 Gateways/WarpGates confirms 3-Gate Zealot pressure
              (or has-chg? ; physics: scouted Charge confirms Chargelot timing
                  (>= z-cnt 6.0) ; physics: >= 6 Zealots confirms mass Zealot pressure even alongside Stalkers
                  (and (>= z-cnt 4.0) (or (> twilight-cnt 0) (>= z-cnt st-cnt))) ; physics: >= 4 Zealots with Twilight or Zealot-led comp threatens Terran Bio
                  (and (> twilight-cnt 0) (= robo-cnt 0) (= sg-cnt 0))))))) ; physics: 3+ Gate + Twilight with 0 Robo/SG signals Chargelot timing

;; W63-P0-2 (#5187702): Early PvT anti-Tank Stargate/FleetBeacon window helper.
(define (pvt-anti-tank-fb-due-helper? race enemy-race frame r-bases tot enemy-bc-cnt enemy-tank-cnt enemy-fac-cnt)
  (and (eq? race 'Protoss)
       (eq? enemy-race 'Terran)
       (< enemy-bc-cnt 1.0)
       (or (and (>= frame 11424) ; pro-data: W61-P0-2D >= 8:30 (11424f @ 22.4fps) PvT anti-Tank Tempest wing window
                (>= r-bases 3) ; pro-data: >= 3 bases sustains Stargate -> FleetBeacon transition
                (or (>= enemy-tank-cnt 5.0) ; physics: >= 5 Siege Tanks form overlapping 13t splash walls
                    (and (>= enemy-fac-cnt 2) (>= enemy-tank-cnt 3.0)))) ; physics: >= 2 Factories + >= 3 Tanks predicts Tank wall escalation
           (and (>= frame 8736) ; pro-data: W63-P0-2 >= 6:30 (8736f @ 22.4fps) early PvT anti-Tank FleetBeacon window (#5187702)
                (or (and (>= r-bases 3) ; pro-data: >= 3 bases with >= 6 Siege Tanks pivots to FleetBeacon before 9:00
                         (>= enemy-tank-cnt 6.0)) ; physics: >= 6 Siege Tanks lock down ground approaches
                    (and (>= r-bases 2) ; pro-data: >= 2 bases with existing Stargate upgrades straight to FleetBeacon
                         (> (count-equivalent-structures tot 'stargate) 0)
                         (or (>= enemy-tank-cnt 5.0)
                             (and (>= enemy-fac-cnt 2) (>= enemy-tank-cnt 4.0)))))))))

(define LIGHT-GND-UNIT-SYMS-INF
  '(zergling marine zealot adept reaper hellion hydralisk baneling sentry high-templar dark-templar))

(define WEAPONLESS-SUPPORT-FLYER-SYMS-INF
  '(medivac observer observer-siege-mode overseer overseer-siege-mode
    warp-prism warp-prism-phasing overlord overlord-transport))

(define (compute-enemy-bio-light-air-shares-inf fp owm sum)
  (define cal-u (owm-calibrated-unit-counts owm))
  (define kn-u (if sum (opponent-world-summary-known-unit-counts sum) (hasheq)))
  (define (en-u s)
    (max (ht-fl cal-u s 0.0)
         (ht-fl kn-u s 0.0)
         (if (frame-perception? fp) (exact->inexact (fp-enemy-count fp s)) 0.0)))
  (define seen (make-hasheq))
  (for ([k (in-hash-keys cal-u)]) (hash-set! seen k #t))
  (for ([k (in-hash-keys kn-u)]) (hash-set! seen k #t))
  (when (frame-perception? fp)
    (for ([e (in-list (frame-perception-enemy-combat-units fp))])
      (define esym
        (if (hash? e)
            (or (hash-ref e 'type #f) (hash-ref e 'unit-type #f))
            (fp-entry-sym e)))
      (when (symbol? esym)
        (hash-set! seen esym #t))))
  (define-values (tot-v air-v light-gnd-v)
    (for/fold ([tv 0.0] [av 0.0] [lv 0.0]) ([s (in-hash-keys seen)])
      (define cnt (en-u s))
      (if (or (<= cnt 0.0) (memq s WEAPONLESS-SUPPORT-FLYER-SYMS-INF))
          (values tv av lv)
          (let* ([uv (exact->inexact (max 25 (sc2-combat-unit-resource-value s)))] ; physics: >= 25 combat value floor
                 [v (* cnt uv)]
                 [is-air? (memq s AIR-COMBAT-UNIT-SYMS-INF)]
                 [is-lg? (and (not is-air?) (memq s LIGHT-GND-UNIT-SYMS-INF))])
            (values (+ tv v)
                    (if is-air? (+ av v) av)
                    (if is-lg? (+ lv v) lv))))))
  (define gnd-v (max 1.0 (- tot-v air-v)))
  (define air-sh (if (> tot-v 0.0) (/ air-v tot-v) 0.0))
  (define lg-sh (if (> tot-v 0.0) (/ light-gnd-v gnd-v) 0.0))
  (values (en-u 'marine) (en-u 'marauder) (en-u 'battlecruiser) lg-sh air-sh))

;; W67-P0-2 (#5189377): PvT >= 3 bases with ready RoboticsFacility & 0 RoboticsBay facing Terran Bio mass
;; promotes & exempts RoboticsBay at T1-core even when TemplarArchive already exists.
(define (pvt-bio-robo-bay-due-helper? race enemy-race r-bases rdy tot en-marine-cnt en-marauder-cnt
                                      light-gnd-share air-share en-bc-cnt)
  (and (eq? race 'Protoss)
       (eq? enemy-race 'Terran)
       (>= r-bases 3) ; pro-data: >= 3 bases sustains Robotics Bay ranged splash alongside Templar Archive
       (>= (count-equivalent-structures tot 'gateway) 3) ; pro-data: >= 3 Gateways foundation before T3 splash
       (> (count-equivalent-structures rdy 'robotics-facility) 0)
       (= (count-equivalent-structures tot 'robotics-bay) 0)
       (< air-share 0.40) ; physics: < 40% enemy air value marks ground/Bio Terran engagement
       (< en-bc-cnt 3.0) ; physics: < 3 Battlecruisers preserves Robo splash priority
       (or (>= (+ en-marine-cnt en-marauder-cnt) 18.0) ; physics: >= 18 Marine+Marauder Bio mass demands sustained ranged splash
           (>= light-gnd-share 0.35)))) ; physics: >= 35% Light ground share demands sustained ranged splash

;; Returns `(values m-drain-sec g-drain-sec)` per facility on `family`, weighted by active `comp-mix`.
(define (single-facility-drain-sec family comp-mix r-upgs)
  (define default-mg
    (case family
      [(barracks)          (cons 3.80 0.30)] ; physics: blended Marine/Marauder/Reactor per-Rax M & G burn/sec
      [(factory)           (cons 4.80 3.85)] ; physics: Siege Tank / Thor / Hellion per-Factory M & G burn/sec
      [(starport)          (cons 4.50 4.35)] ; physics: Medivac / Viking / BC / Raven per-Starport M & G burn/sec
      [(gateway)           (cons 3.95 1.35)] ; physics: Zealot / Stalker / Adept / HT per-Gate effective M & G burn/sec
      [(robotics-facility) (cons 5.80 3.40)] ; physics: Immortal / Colossus / Disruptor per-Robo M & G burn/sec
      [(stargate)          (cons 5.60 3.85)] ; physics: VoidRay / Tempest / Carrier / Phoenix per-Stargate M & G burn/sec
      [else                (cons 4.50 0.0)]))
  (if (or (not (hash? comp-mix)) (= (hash-count comp-mix) 0))
      (values (car default-mg) (cdr default-mg))
      (let-values ([(w-sum m-sum g-sum)
                    (for/fold ([ws 0.0] [ms 0.0] [gs 0.0]) ([(u w) (in-hash comp-mix)])
                      (define u-canon (if (eq? u 'viking) 'viking-fighter u))
                      (define wt (if (real? w) (max 0.0 (exact->inexact w)) 0.0))
                      (define node (lookup-sc2-tech-node u-canon))
                      (cond
                        [(<= wt 0.01) (values ws ms gs)]
                        [(and (eq? family 'gateway) (eq? u-canon 'archon))
                         ;; 1 Archon consumes 2x High Templar (100M / 300G) across ~32s Warp-Gate cycle
                         (values (+ ws wt)
                                 (+ ms (* wt (/ 100.0 32.0))) ; physics: 100M / 32s HT pair mineral burn
                                 (+ gs (* wt (/ 300.0 32.0))))] ; physics: 300G / 32s HT pair Vespene burn
                        [(and node (eq? (sc2-tech-node-producer-slot node) family))
                         (define cyc-sec
                           (if (and (eq? family 'gateway) (memq 'warp-gate-research r-upgs))
                               25.0 ; physics: ~25s effective Warp Gate cooldown cycle including warp-in cadence
                               (max 12.0 (/ (exact->inexact (sc2-tech-node-build-frames node))
                                            SC2-FASTER-FPS))))
                         (define rx-eligible?
                           (memq u-canon '(marine reaper hellion widow-mine medivac viking-fighter liberator)))
                         (define rx-mult (if rx-eligible? 1.55 1.0)) ; physics: Reactor-capable Terran throughput factor
                         (define um (* rx-mult (/ (exact->inexact (sc2-tech-node-min-cost node)) cyc-sec)))
                         (define ug (* rx-mult (/ (exact->inexact (sc2-tech-node-gas-cost node)) cyc-sec)))
                         (values (+ ws wt) (+ ms (* wt um)) (+ gs (* wt ug)))]
                        [else (values ws ms gs)]))])
        (if (> w-sum 0.02)
            (values (max 2.50 (/ m-sum w-sum))
                    (max 0.0 (/ g-sum w-sum)))
            (values (car default-mg) (cdr default-mg))))))

;; W69-P0-2: Raised Protoss 3-4 base Gateway target (7..8 on 3b >= 52w, 10..12 on 4b >= 66w)
;; and Terran 3b Barracks target (7..8 on 3b >= 50..54w) for 8:00..10:00 macro throughput.
(define (w69-protoss-target-gateways r-bases workers sec)
  (define base-t (pro-protoss-target-gateways r-bases workers sec))
  (cond
    [(and (>= r-bases 5) (>= workers 66)) (max base-t 14)] ; pro-data: 5+b >= 66 Probes scales to 14 Gateways
    [(and (>= r-bases 4) (>= workers 66)) (max base-t 12)] ; pro-data: 4b >= 66 Probes scales to 10..12 Gateways by 9:30
    [(and (>= r-bases 4) (>= workers 58)) (max base-t 10)] ; pro-data: 4b >= 58 Probes scales to 10 Gateways
    [(and (>= r-bases 3) (>= workers 52)) (max base-t 8)]  ; pro-data: 3b >= 52 Probes scales to 7..8 Gateways by 7:30
    [else base-t]))

(define (w69-terran-target-barracks r-bases workers sec)
  (define base-t (pro-terran-target-barracks r-bases workers sec))
  (cond
    [(and (>= r-bases 4) (>= workers 54)) (max base-t 8)] ; pro-data: 4b >= 54 SCVs scales to 8..10 Barracks
    [(and (>= r-bases 3) (>= workers 54)) (max base-t 8)] ; pro-data: 3b >= 54 SCVs scales to 8 Barracks
    [(and (>= r-bases 3) (>= workers 50)) (max base-t 7)] ; pro-data: 3b >= 50 SCVs scales smoothly to 7..8 Barracks
    [else base-t]))

(define (single-facility-mineral-drain-sec family [comp-mix #f] [r-upgs '()])
  (define-values (m-d _g-d) (single-facility-drain-sec family comp-mix r-upgs))
  m-d)

(define SC2-PROTOSS-BUILD-CYBERNETICS-CORE-ABILITY-ID 894) ; sc2-constant: AbilityId 894 = PROTOSSBUILD_CYBERNETICSCORE

(define (worker-order-matches-cybercore? ord)
  (and (hash? ord)
       (or (equal? (hash-ref ord 'ability-id #f) SC2-PROTOSS-BUILD-CYBERNETICS-CORE-ABILITY-ID)
           (equal? (hash-ref ord 'ability_id #f) SC2-PROTOSS-BUILD-CYBERNETICS-CORE-ABILITY-ID)
           (memq (hash-ref ord 'ability #f) '(cybernetics-core build-cybernetics-core protoss-build-cybernetics-core))
           (memq (hash-ref ord 'type #f) '(cybernetics-core build-cybernetics-core protoss-build-cybernetics-core))
           (memq (hash-ref ord 'target-type #f) '(cybernetics-core build-cybernetics-core))
           (memq (hash-ref ord 'unit-type #f) '(cybernetics-core build-cybernetics-core)))))

(define (fp-pending-worker-cybercore-count fp)
  (if (and (frame-perception? fp)
           (list? (frame-perception-ally-workers fp)))
      (for/sum ([w (in-list (frame-perception-ally-workers fp))]
                #:when (hash? w))
        (define ords (hash-ref w 'orders #f))
        (if (or (equal? (hash-ref w 'ability-id #f) SC2-PROTOSS-BUILD-CYBERNETICS-CORE-ABILITY-ID)
                (equal? (hash-ref w 'order-ability-id #f) SC2-PROTOSS-BUILD-CYBERNETICS-CORE-ABILITY-ID)
                (memq (hash-ref w 'build-target #f) '(cybernetics-core build-cybernetics-core))
                (memq (hash-ref w 'assigned-build #f) '(cybernetics-core build-cybernetics-core))
                (and (list? ords)
                     (for/or ([o (in-list ords)])
                       (worker-order-matches-cybercore? o))))
            1
            0))
      0))

(define *perception-aware-tot-cache* (make-weak-hasheq))

;; Computes Terran `desired-addons` hash and commits OR reserves missing addons at `'T1-core`
;; on bare facilities BEFORE Stage 6 unit filler can occupy them with naked units.
(define (perception-aware-total-bldgs input)
  (or (hash-ref *perception-aware-tot-cache* input #f)
      (let ([res (compute-perception-aware-total-bldgs input)])
        (hash-set! *perception-aware-tot-cache* input res)
        res)))

(define (compute-perception-aware-total-bldgs input)
  (define rdy (macro-step-input-ready-bldg-counts input))
  (define tot (macro-step-input-total-bldg-counts input))
  (define fp (macro-step-input-perception input))
  (define etas (macro-step-input-in-progress-etas-sec input))
  (define anchors (macro-step-input-anchors-xy input))
  (define m (make-hasheq))
  (when (hash? rdy)
    (for ([(k v) (in-hash rdy)])
      (when (and (symbol? k) (real? v))
        (hash-set! m k (max 0 (inexact->exact (floor v)))))))
  (when (hash? tot)
    (for ([(k v) (in-hash tot)])
      (when (and (symbol? k) (real? v))
        (hash-set! m k (max (hash-ref m k 0) (max 0 (inexact->exact (floor v))))))))
  (when (frame-perception? fp)
    (define fp-seen (make-hasheq))
    (define fp-unpow-or-inprog (make-hasheq))
    (for ([bl (in-list (list (frame-perception-ally-ths fp)
                             (frame-perception-ally-tech-bldgs fp)
                             (frame-perception-ally-prod-bldgs fp)
                             (frame-perception-ally-in-prog-bldgs fp)))]
          #:when (list? bl))
      (for ([b (in-list bl)] #:when (hash? b))
        (define btag (or (hash-ref b 'tag #f) (hash-ref b 'id #f) b))
        (unless (hash-has-key? fp-seen btag)
          (hash-set! fp-seen btag #t)
          (define bsym (or (hash-ref b 'type #f) (hash-ref b 'unit-type #f)))
          (define bp-raw (or (hash-ref b 'build-progress #f) (hash-ref b 'build_progress 1.0)))
          (define bp (if (real? bp-raw) (exact->inexact bp-raw) 1.0))
          (define in-prog?
            (or (< bp SC2-BUILD-COMPLETE-PROGRESS)
                (eq? (hash-ref b 'under-construction #f) #t)
                (eq? (hash-ref b 'is-completed #t) #f)))
          (define unpowered?
            (or (eq? (hash-ref b 'powered? #t) #f)
                (eq? (hash-ref b 'is-powered #t) #f)))
          (when (and (symbol? bsym) (or in-prog? unpowered?))
            (hash-set! fp-unpow-or-inprog bsym (add1 (hash-ref fp-unpow-or-inprog bsym 0)))))))
    (for ([(k cnt) (in-hash fp-unpow-or-inprog)])
      (hash-set! m k (max (hash-ref m k 0) (+ (ht-int rdy k 0) cnt))))
    (when (and (eq? (macro-step-input-race input) 'Protoss)
               (= (hash-ref m 'cybernetics-core 0) 0)) ; physics: only scan workers when 0 CyberCore footprints exist
      (define pend-worker-cybers (fp-pending-worker-cybercore-count fp))
      (when (> pend-worker-cybers 0)
        (hash-set! m 'cybernetics-core
                   (max (hash-ref m 'cybernetics-core 0)
                        (+ (ht-int rdy 'cybernetics-core 0)
                           (hash-ref fp-unpow-or-inprog 'cybernetics-core 0)
                           pend-worker-cybers))))))
  (when (and (hash? anchors) (> (ht-int anchors 'pending-cybernetics-core 0) 0))
    (hash-set! m 'cybernetics-core
               (max (hash-ref m 'cybernetics-core 0)
                    (+ (ht-int rdy 'cybernetics-core 0)
                       (ht-int anchors 'pending-cybernetics-core 0)))))
  (when (hash? etas)
    (for ([(k eta-v) (in-hash etas)])
      (when (and (symbol? k) (real? eta-v) (>= eta-v 0.0))
        (define nd (lookup-sc2-tech-node k))
        (when (and nd (memq (sc2-tech-node-kind nd) '(build morph-bldg addon expand)))
          (hash-set! m k (max (hash-ref m k 0) (+ (ht-int rdy k 0) 1)))))))
  m)

(define (enemy-live-capital-ship-inbound? input)
  (define owm-in (macro-step-input-owm input))
  (define fp-in (macro-step-input-perception input))
  (define sum-in
    (cond
      [(opponent-world-summary? owm-in) owm-in]
      [(opponent-world-model? owm-in) (opponent-world-model-last-summary owm-in)]
      [else #f]))
  (define cal-ht (owm-calibrated-unit-counts owm-in))
  (define raw-ht (if sum-in (opponent-world-summary-known-unit-counts sum-in) (hasheq)))
  (for/or ([s (in-list '(battlecruiser carrier tempest brood-lord mothership))])
    (> (max (if (hash? cal-ht) (ht-int cal-ht s 0) 0)
            (ht-int raw-ht s 0)
            (if (frame-perception? fp-in) (fp-enemy-count fp-in s) 0))
       0)))

(define (enemy-ground-siege-mass-val cal-ht raw-ht bldgs-ht fp-in)
  (define (u-cnt . syms)
    (max (for/sum ([s (in-list syms)]) (if (hash? cal-ht) (ht-int cal-ht s 0) 0))
         (for/sum ([s (in-list syms)]) (ht-int raw-ht s 0))
         (if (frame-perception? fp-in)
             (for/sum ([s (in-list syms)]) (fp-enemy-count fp-in s))
             0)))
  (define pf-cnt
    (max (ht-int bldgs-ht 'planetary-fortress 0)
         (if (frame-perception? fp-in) (fp-enemy-count fp-in 'planetary-fortress) 0)))
  (+ (* 275.0 (exact->inexact (u-cnt 'siege-tank 'siege-tank-sieged))) ; physics: 150M+125G Siege Tank value
     (* 300.0 (exact->inexact (u-cnt 'lurker 'lurker-mp 'lurker-burrowed 'lurker-mp-burrowed))) ; physics: 150M+150G Lurker value
     (* 500.0 (exact->inexact (u-cnt 'colossus))) ; physics: 300M+200G Colossus value
     (* 450.0 (exact->inexact (u-cnt 'disruptor))) ; physics: 150M+300G Disruptor value
     (* 375.0 (exact->inexact (u-cnt 'immortal))) ; physics: 275M+100G Immortal value
     (* 500.0 (exact->inexact (u-cnt 'thor 'thor-ap))) ; physics: 300M+200G Thor value
     (* 550.0 (exact->inexact pf-cnt)))) ; physics: 550M+150G Planetary Fortress siege mass

(define (enemy-capital-or-heavy-air-input? input)
  (define owm-in (macro-step-input-owm input))
  (define fp-in (macro-step-input-perception input))
  (define sum-in
    (cond
      [(opponent-world-summary? owm-in) owm-in]
      [(opponent-world-model? owm-in) (opponent-world-model-last-summary owm-in)]
      [else #f]))
  (define sig-in (if (owm-control-signals? owm-in) owm-in (owm-build-control-signals owm-in)))
  (define cal-ht (owm-calibrated-unit-counts owm-in))
  (define raw-ht (if sum-in (opponent-world-summary-known-unit-counts sum-in) (hasheq)))
  (define bldgs-ht (if sum-in (opponent-world-summary-known-bldg-counts sum-in) (hasheq)))
  (define anc-in (macro-step-input-anchors-xy input))
  (define confirmed-cap?
    (or (enemy-live-capital-ship-inbound? input)
        (and (hash? anc-in) (> (ht-fl anc-in 'enemy-capital-air-count 0.0) 0.0))))
  (define heavy-air-prod-cnt
    (+ (max (ht-int bldgs-ht 'starport-techlab 0)
            (if (frame-perception? fp-in) (fp-enemy-count fp-in 'starport-techlab) 0))
       (max (ht-int bldgs-ht 'stargate 0)
            (if (frame-perception? fp-in) (fp-enemy-count fp-in 'stargate) 0))))
  (define gnd-siege-val (enemy-ground-siege-mass-val cal-ht raw-ht bldgs-ht fp-in))
  (define unconfirmed-cap-air-allowed?
    (or confirmed-cap?
        (>= heavy-air-prod-cnt 2) ; pro-data: >= 2 StarportTechLab/Stargate confirms heavy air commitment
        (< gnd-siege-val 1100.0))) ; physics: < 1100 ground siege mass (< 4 Siege Tanks) permits unseen-gas/0-BC air pivot
  (or confirmed-cap?
      (and unconfirmed-cap-air-allowed?
           (or (>= (owm-signals-capital-air-share sig-in) 0.10) ; physics: >= 10% believed capital-air share
               (> (max (ht-int bldgs-ht 'fusion-core 0)
                       (if (frame-perception? fp-in) (fp-enemy-count fp-in 'fusion-core) 0))
                  0)))
      (for/or ([bs (in-list '(fleet-beacon greater-spire))])
        (> (max (ht-int bldgs-ht bs 0)
                (if (frame-perception? fp-in) (fp-enemy-count fp-in bs) 0))
           0))))

(define (compute-enemy-capital-air-value-share input owm sum sig)
  (define fp-i (macro-step-input-perception input))
  (define cal-u (owm-calibrated-unit-counts owm))
  (define kn-u (if sum (opponent-world-summary-known-unit-counts sum) (hasheq)))
  (define (unit-val s)
    (define nd (lookup-sc2-tech-node s))
    (if nd (exact->inexact (+ (sc2-tech-node-min-cost nd) (sc2-tech-node-gas-cost nd))) 0.0))
  (define cap-syms '(tempest carrier battlecruiser brood-lord mothership))
  (define cap-val
    (for/fold ([v 0.0]) ([s (in-list cap-syms)])
      (define cnt (max (ht-fl cal-u s 0.0) (ht-fl kn-u s 0.0)
                       (if (frame-perception? fp-i) (exact->inexact (fp-enemy-count fp-i s)) 0.0)))
      (+ v (* cnt (max 425.0 (unit-val s)))))) ; physics: >= 425 M+G per capital ship
  (define all-u-syms
    (remove-duplicates
     (append (if (hash? cal-u) (hash-keys cal-u) '())
             (if (hash? kn-u) (hash-keys kn-u) '())
             (if (frame-perception? fp-i)
                 (filter-map (lambda (u) (and (hash? u) (or (hash-ref u 'type #f) (hash-ref u 'unit-type #f))))
                             (frame-perception-enemy-combat-units fp-i))
                 '()))))
  (define tot-val
    (for/fold ([tv 0.0]) ([s (in-list all-u-syms)]
                          #:when (not (memq s '(scv probe drone mule larva egg overlord observer-siege-mode))))
      (define cnt (max (ht-fl cal-u s 0.0) (ht-fl kn-u s 0.0)
                       (if (frame-perception? fp-i) (exact->inexact (fp-enemy-count fp-i s)) 0.0)))
      (+ tv (* cnt (max 50.0 (unit-val s)))))) ; physics: >= 50 M+G combat unit value
  (define obs-share (if (> tot-val 0.0) (/ cap-val tot-val) 0.0))
  (if (enemy-capital-or-heavy-air-input? input)
      (max obs-share (owm-signals-capital-air-share sig))
      obs-share))

(define (protoss-pure-ground-post-sg-opener? input owm sum units)
  (define fp-i (macro-step-input-perception input))
  (define cal-u (owm-calibrated-unit-counts owm))
  (define kn-u (if sum (opponent-world-summary-known-unit-counts sum) (hasheq)))
  (define kn-b (if sum (opponent-world-summary-known-bldg-counts sum) (hasheq)))
  (define prod-u (macro-step-input-produced-unit-counts input))
  (define (en-u-cnt s)
    (max (ht-fl cal-u s 0.0) (ht-fl kn-u s 0.0)
         (if (frame-perception? fp-i) (exact->inexact (fp-enemy-count fp-i s)) 0.0)))
  (define (en-b-cnt s)
    (+ (ht-int kn-b s 0) (if (frame-perception? fp-i) (fp-enemy-count fp-i s) 0)))
  (define sg-trained-cnt
    (for/sum ([su (in-list '(oracle phoenix void-ray tempest carrier))])
      (max (count-equivalent-units units su)
           (if (hash? prod-u) (count-equivalent-units prod-u su) 0))))
  (define en-air-cnt
    (for/fold ([ac 0.0]) ([s (in-list '(mutalisk corruptor brood-lord viper banshee viking viking-fighter
                                        liberator liberator-ag battlecruiser raven phoenix void-ray
                                        oracle carrier tempest mothership))])
      (+ ac (en-u-cnt s))))
  (define en-gnd-cnt
    (+ (for/fold ([gc 0.0]) ([s (in-list '(roach ravager hydralisk zergling baneling queen
                                           marine marauder siege-tank siege-tank-sieged hellion hellbat
                                           zealot stalker adept sentry immortal))])
         (+ gc (en-u-cnt s)))
       (exact->inexact (+ (en-b-cnt 'roach-warren) (en-b-cnt 'hydralisk-den) (en-b-cnt 'barracks)))))
  (and (>= sg-trained-cnt 1)
       (<= en-air-cnt 0.05)
       (> en-gnd-cnt 0.0)
       (<= (+ (en-u-cnt 'lurker) (en-u-cnt 'lurker-burrowed) (en-u-cnt 'colossus)) 0.05)
       (= (+ (en-b-cnt 'lurker-den) (en-b-cnt 'lurker-den-mp)
             (en-b-cnt 'fleet-beacon) (en-b-cnt 'greater-spire) (en-b-cnt 'fusion-core))
          0)))

;; A PvZ wall may be more than 32 tiles from the main before the
;; natural Nexus starts. Its Gateway still contributes to home defense.
(define PVZ-WALL-RADIUS 14.0) ; pro-data: PvZ opening wall zone
(define (at-natural-wall? natural x y)
  (and (pair? natural) (real? (car natural)) (real? (cdr natural))
       (<= (+ (sqr (- x (car natural))) (sqr (- y (cdr natural))))
           (sqr PVZ-WALL-RADIUS))))

(define (protoss-proxy-gw-discount-from-pts fp nexus-pts tot-gw natural)
  (define spatial-gws
    (filter (lambda (b)
              (and (hash? b)
                   (memq (or (hash-ref b 'type #f) (hash-ref b 'unit-type #f)) '(gateway warp-gate))
                   (real? (hash-ref b 'x #f)) (real? (hash-ref b 'y #f))))
            (frame-perception-ally-prod-bldgs fp)))
  (cond
    [(or (null? nexus-pts) (null? spatial-gws)) (values 0 #f)]
    [else
     (define agrid (frame-perception-ally-all-grid fp))
     (define-values (home-sp unesc-proxy)
       (for/fold ([hm 0] [up 0]) ([b (in-list spatial-gws)])
         (define bx (exact->inexact (hash-ref b 'x)))
         (define by (exact->inexact (hash-ref b 'y)))
         (define near-home?
           (for/or ([np (in-list nexus-pts)])
             (<= (+ (sqr (- bx (car np))) (sqr (- by (cdr np)))) 1024.0))) ; physics: <= 32.0t^2 home Gateway radius
         (cond
           [(or near-home? (at-natural-wall? natural bx by)) (values (add1 hm) up)]
           [else
            (define esc-val 0.0)
            (fp-grid-for-each-within agrid bx by 14.0 ; physics: 14.0t escort radius around forward proxy Gateway
              (lambda (a _d2)
                (when (and (fp-entry-combat? a) (not (fp-entry-bldg? a)))
                  (set! esc-val (+ esc-val (fp-entry-val a)))))
              #:include-bldgs? #f)
            (if (< esc-val 300.0) ; physics: < 300 combat value (< 2..3 Gateway units) = unescorted proxy Gateway
                (values hm (add1 up))
                (values hm up))])))
     (define home-gw-cnt (+ home-sp (max 0 (- tot-gw (length spatial-gws)))))
     (if (and (< home-gw-cnt 2) (> unesc-proxy 0)) ; pro-data: < 2 home Gateways ignores unescorted > 32.0t proxies
         (values (min tot-gw unesc-proxy) (car nexus-pts))
         (values 0 #f))]))

(define (protoss-unescorted-proxy-gw-discount input fp tot-gw posture)
  (cond
    [(or (not (eq? (macro-step-input-race input) 'Protoss))
         (eq? posture 'cheese-commit)
         (not (frame-perception? fp)))
     (values 0 #f)]
    [else
     (define anch (macro-step-input-anchors-xy input))
     (define fp-nxs
       (filter-map (lambda (th)
                     (and (hash? th) (real? (hash-ref th 'x #f)) (real? (hash-ref th 'y #f))
                          (cons (exact->inexact (hash-ref th 'x)) (exact->inexact (hash-ref th 'y)))))
                   (frame-perception-ally-ths fp)))
     (define nexus-pts
       (if (pair? fp-nxs)
           fp-nxs
           (if (hash? anch)
               (filter-map (lambda (k)
                             (define p (hash-ref anch k #f))
                             (and (pair? p) (real? (car p)) (real? (cdr p))
                                  (cons (exact->inexact (car p)) (exact->inexact (cdr p)))))
                           '(main base natural))
               '())))
     (define natural (and (eq? (macro-step-input-enemy-race input) 'Zerg)
                          (hash? anch) (hash-ref anch 'natural #f)))
     (protoss-proxy-gw-discount-from-pts fp nexus-pts tot-gw natural)]))

(define (count-fp-terran-attached-parents-inf fp pfac)
  (if (not (frame-perception? fp))
      0
      (let* ([addon-syms
              '(barracks-techlab barracks-tech-lab barracks-reactor
                factory-techlab factory-tech-lab factory-reactor
                starport-techlab starport-tech-lab starport-reactor
                tech-lab techlab reactor)]
             [all-addons
              (for/fold ([acc '()]) ([bl (in-list (list (frame-perception-ally-tech-bldgs fp)
                                                        (frame-perception-ally-prod-bldgs fp)
                                                        (frame-perception-ally-in-prog-bldgs fp)))]
                                     #:when (list? bl))
                (for/fold ([a acc]) ([b (in-list bl)] #:when (hash? b))
                  (define bs (or (hash-ref b 'type #f) (hash-ref b 'unit-type #f)))
                  (if (and (memq bs addon-syms)
                           (real? (hash-ref b 'x #f))
                           (real? (hash-ref b 'y #f)))
                      (cons (cons (exact->inexact (hash-ref b 'x))
                                  (exact->inexact (hash-ref b 'y)))
                            a)
                      a)))])
        (for/fold ([attached 0]) ([b (in-list (frame-perception-ally-prod-bldgs fp))]
                                  #:when (and (hash? b)
                                              (eq? (or (hash-ref b 'type #f) (hash-ref b 'unit-type #f)) pfac)
                                              (>= (exact->inexact (or (hash-ref b 'build-progress #f)
                                                                      (hash-ref b 'build_progress 1.0)))
                                                  SC2-BUILD-COMPLETE-PROGRESS)))
          (define atag (or (hash-ref b 'addon-tag #f) (hash-ref b 'addon_tag 0)))
          (define bx (hash-ref b 'x #f))
          (define by (hash-ref b 'y #f))
          (define has-adj-addon?
            (or (and (real? atag) (> atag 0))
                (and (real? bx) (real? by)
                     (for/or ([ap (in-list all-addons)])
                       (and (<= (abs (- (car ap) (+ (exact->inexact bx) 2.5))) 1.2) ; physics: Terran addon sits at (+2.5, -0.5)
                            (<= (abs (- (cdr ap) (- (exact->inexact by) 0.5))) 1.2))))))
          (if has-adj-addon? (add1 attached) attached)))))

(define (count-fp-terran-rax-addons-inf fp)
  (if (not (frame-perception? fp))
      (values #f #f)
      (let ([seen (make-hasheqv)]
            [tl-cnt 0]
            [rx-cnt 0])
        (for ([bl (in-list (list (frame-perception-ally-tech-bldgs fp)
                                 (frame-perception-ally-prod-bldgs fp)
                                 (frame-perception-ally-in-prog-bldgs fp)))]
              #:when (list? bl))
          (for ([b (in-list bl)] #:when (hash? b))
            (define btag (or (hash-ref b 'id #f) (hash-ref b 'tag 0))) ; physics: 0 null tag sentinel
            (define bs (or (hash-ref b 'type #f) (hash-ref b 'unit-type #f)))
            (when (not (and (exact-positive-integer? btag) (hash-has-key? seen btag)))
              (when (exact-positive-integer? btag) (hash-set! seen btag #t))
              (cond
                [(memq bs '(barracks-techlab barracks-tech-lab))
                 (set! tl-cnt (add1 tl-cnt))]
                [(eq? bs 'barracks-reactor)
                 (set! rx-cnt (add1 rx-cnt))]))))
        (values tl-cnt rx-cnt))))

(define (plan-terran-addons! ledger input comp-mix handoff-active?
                             #:allow-reserve? [allow-reserve? #t])
  (define rdy (macro-step-input-ready-bldg-counts input))
  (define tot (perception-aware-total-bldgs input))
  (define r-upgs (macro-step-input-researched-upgrades input))
  (define p-upgs (macro-step-input-pending-upgrades input))
  (define units-in (macro-step-input-unit-counts input))
  (define owm-in (macro-step-input-owm input))
  (define fp-in (macro-step-input-perception input))
  (define sig-addon (if (owm-control-signals? owm-in) owm-in (owm-build-control-signals owm-in)))
  (define sum-in
    (cond
      [(opponent-world-summary? owm-in) owm-in]
      [(opponent-world-model? owm-in) (opponent-world-model-last-summary owm-in)]
      [else #f]))
  (define bldgs-in (if sum-in (opponent-world-summary-known-bldg-counts sum-in) (hasheq)))
  (define entropy-in (owm-tech-posterior-entropy owm-in))
  (define hidden-gas-in?
    (or (owm-control-signals-hidden-gas-tech-risk? sig-addon)
        (and sum-in (opponent-world-summary-hidden-gas-tech-risk? sum-in))
        (owm-enemy-1base-double-gas? owm-in)))
  (define cloak-bldg-in?
    (> (+ (ht-int bldgs-in 'dark-shrine 0)
          (ht-int bldgs-in 'ghost-academy 0)
          (ht-int bldgs-in 'lurker-den 0)
          (ht-int bldgs-in 'lurker-den-mp 0)
          (ht-int bldgs-in 'starport-techlab 0))
       0))
  (define en-units-in
    (if sum-in (opponent-world-summary-known-unit-counts sum-in) (hasheq)))
  (define cal-units-addon (owm-calibrated-unit-counts owm-in))
  (define (en-cnt-in sym)
    (max (ht-int en-units-in sym 0)
         (if (frame-perception? fp-in) (fp-enemy-count fp-in sym) 0)))
  (define (en-cnt-cal-addon sym)
    (max (ht-fl cal-units-addon sym 0.0)
         (exact->inexact (en-cnt-in sym))))
  (define enemy-armored-siege-gnd-sup-addon
    (+ (* 3.0 (+ (en-cnt-cal-addon 'siege-tank) (en-cnt-cal-addon 'siege-tank-sieged))) ; sc2-constant: 3 supply per Siege Tank
       (* 2.0 (en-cnt-cal-addon 'roach)) ; sc2-constant: 2 supply per Roach
       (* 3.0 (en-cnt-cal-addon 'ravager)) ; sc2-constant: 3 supply per Ravager
       (* 2.0 (en-cnt-cal-addon 'hydralisk)) ; sc2-constant: 2 supply per Hydralisk
       (* 3.0 (+ (en-cnt-cal-addon 'lurker) (en-cnt-cal-addon 'lurker-mp)
                 (en-cnt-cal-addon 'lurker-burrowed) (en-cnt-cal-addon 'lurker-mp-burrowed))) ; sc2-constant: 3 supply per Lurker
       (* 2.0 (en-cnt-cal-addon 'stalker)) ; sc2-constant: 2 supply per Stalker
       (* 4.0 (en-cnt-cal-addon 'immortal)) ; sc2-constant: 4 supply per Immortal
       (* 6.0 (+ (en-cnt-cal-addon 'colossus) (en-cnt-cal-addon 'ultralisk) (en-cnt-cal-addon 'thor))))) ; sc2-constant: 6 supply per T3 heavy ground
  (define enemy-air-control-sup-addon
    (+ (* 2.0 (+ (en-cnt-cal-addon 'viking-fighter) (en-cnt-cal-addon 'viking))) ; sc2-constant: 2 supply per Viking
       (* 3.0 (+ (en-cnt-cal-addon 'liberator) (en-cnt-cal-addon 'liberator-ag))) ; sc2-constant: 3 supply per Liberator
       (* 3.0 (en-cnt-cal-addon 'banshee)))) ; sc2-constant: 3 supply per Banshee
  (define enemy-sp-cnt-addon
    (+ (max (ht-int bldgs-in 'starport 0)
            (if (frame-perception? fp-in) (fp-enemy-count fp-in 'starport) 0))
       (max (ht-int bldgs-in 'starport-flying 0)
            (if (frame-perception? fp-in) (fp-enemy-count fp-in 'starport-flying) 0))))
  (define tvt-air-control-war-addon?
    (and (eq? (macro-step-input-enemy-race input) 'Terran)
         (< (en-cnt-cal-addon 'battlecruiser) 1.0) ; physics: Mass BC uses capital-air Thor+BC+Viking balance, not Reactor-only TvT Viking war
         (or (>= enemy-air-control-sup-addon 4.0) ; sc2-constant: >= 4 supply of enemy Viking/Liberator/Banshee triggers TvT air-control war
             (>= enemy-sp-cnt-addon 2)))) ; pro-data: >= 2 enemy Starports triggers TvT air-control war
  (define en-reaper-cnt (en-cnt-in 'reaper))
  (define en-non-reaper-cnt
    (for/fold ([acc 0]) ([(k v) (in-hash en-units-in)])
      (if (or (memq k '(reaper scv probe drone mule overlord)) (not (real? v)))
          acc
          (+ acc (max 0 (inexact->exact (floor v)))))))
  (define-values (en-armored-gnd-val en-tot-combat-val)
    (for/fold ([agv 0.0] [tcv 0.0])
              ([sym (in-list '(marine marauder reaper ghost hellion hellbat widow-mine cyclone
                               siege-tank siege-tank-sieged thor viking-fighter banshee liberator battlecruiser
                               zealot stalker sentry adept high-templar dark-templar archon immortal colossus
                               disruptor phoenix void-ray oracle carrier tempest
                               zergling baneling roach ravager hydralisk lurker lurker-burrowed
                               ultralisk queen mutalisk corruptor brood-lord viper))])
      (define cnt (en-cnt-in sym))
      (if (<= cnt 0)
          (values agv tcv)
          (let* ([nd (lookup-sc2-tech-node (if (eq? sym 'siege-tank-sieged) 'siege-tank
                                               (if (eq? sym 'lurker-burrowed) 'lurker sym)))]
                 [uval (* (exact->inexact cnt)
                          (exact->inexact (if nd (max 50 (+ (sc2-tech-node-min-cost nd) (sc2-tech-node-gas-cost nd))) 100)))] ; physics: unit resource mass
                 [arm-gnd? (memq sym '(marauder stalker immortal roach siege-tank siege-tank-sieged
                                       thor ultralisk lurker lurker-burrowed colossus cyclone))])
            (values (if arm-gnd? (+ agv uval) agv) (+ tcv uval))))))
  (define enemy-armored-gnd-share
    (if (> en-tot-combat-val 0.0) (/ en-armored-gnd-val en-tot-combat-val) 0.0))
  (define en-rax-cnt (owm-or-fp-enemy-count owm-in fp-in 'barracks))
  (define en-rax-tl-cnt (owm-or-fp-enemy-count owm-in fp-in 'barracks-techlab))
  (define en-rax-rx-cnt
    (max (if sum-in (ht-int (opponent-world-summary-known-bldg-counts sum-in) 'barracks-reactor 0) 0)
         (if (frame-perception? fp-in) (fp-enemy-count fp-in 'barracks-reactor) 0)))
  (define terran-reaper-rush-addon-active?
    (terran-defer-starport-vs-reaper-rush?
     'Terran (macro-step-input-frame input) units-in
     en-reaper-cnt en-rax-cnt en-rax-tl-cnt en-rax-rx-cnt (en-cnt-in 'marauder)))
  (define reaper-cyclone-tl-only?
    (and terran-reaper-rush-addon-active?
         (>= (ht-fl comp-mix 'cyclone 0.0) 0.25) ; governor-param: >= 0.25 explicit Cyclone share allows Cyclone-only FactoryTechLab
         (> (ht-fl comp-mix 'cyclone 0.0) (ht-fl comp-mix 'hellion 0.0))
         (= (count-equivalent-units units-in 'cyclone) 0)))
  (define reaper-rush-addon-guard?
    (or terran-reaper-rush-addon-active?
        (and (or (>= en-reaper-cnt 2) ; pro-data: >= 2 enemy Reapers requires immediate Hellion response
                 (and (>= en-rax-cnt 3) (= (en-cnt-in 'marauder) 0))) ; pro-data: >= 3 naked Barracks (3-Rax Reaper) holds Factory for Hellions
             (or (< (/ (exact->inexact (macro-step-input-frame input)) SC2-FASTER-FPS) 420.0) ; pro-data: < 420s Reaper rush window
                 (>= (exact->inexact en-reaper-cnt)
                     (* 0.40 (exact->inexact (+ en-reaper-cnt en-non-reaper-cnt))))))))
  (define prod-in (macro-step-input-produced-unit-counts input))
  (define prod-or-live-hellions
    (max (count-equivalent-units units-in 'hellion)
         (ht-int prod-in 'hellion 0)))
  (define fac-hellion-tank-defenders
    (+ (count-equivalent-units units-in 'hellion)
       (count-equivalent-units units-in 'hellbat)
       (count-equivalent-units units-in 'siege-tank)))
  (define committed-reqs (ledger-committed-requests ledger))
  (define active-resvs (resource-ledger-reservations ledger))
  (define out (make-hasheq))

  (for ([fac (in-list '(barracks factory starport))])
    (define tl-sym (string->symbol (string-append (symbol->string fac) "-techlab")))
    (define rx-sym (string->symbol (string-append (symbol->string fac) "-reactor")))
    (define bare-slot (string->symbol (string-append (symbol->string fac) "-bare")))

    (define same-step-tl
      (+ (for/sum ([r (in-list committed-reqs)] #:when (eq? (ledger-request-id r) tl-sym))
           (ledger-request-count r))
         (for/sum ([rv (in-list active-resvs)] #:when (eq? (ledger-request-id (ledger-reservation-req rv)) tl-sym))
           (ledger-request-count (ledger-reservation-req rv)))))
    (define same-step-rx
      (+ (for/sum ([r (in-list committed-reqs)] #:when (eq? (ledger-request-id r) rx-sym))
           (ledger-request-count r))
         (for/sum ([rv (in-list active-resvs)] #:when (eq? (ledger-request-id (ledger-reservation-req rv)) rx-sym))
           (ledger-request-count (ledger-reservation-req rv)))))
    (define n-rdy (ht-int rdy fac))
    (define have-tl (+ (count-equivalent-structures tot tl-sym) same-step-tl))
    (define have-rx (+ (ht-int tot rx-sym) same-step-rx))

    ;; Build-time weighted TechLab share across `comp-mix` units on `fac`
    (define-values (tl-time tot-time)
      (for/fold ([tlt 0.0] [tt 0.0]) ([(u w) (in-hash comp-mix)])
        (define node (lookup-sc2-tech-node u))
        (if (and node (> w 0.01) (eq? (sc2-tech-node-producer-slot node) fac))
            (let* ([bf (/ (exact->inexact (sc2-tech-node-build-frames node)) SC2-FASTER-FPS)]
                   [req-tl? (memq tl-sym (sc2-tech-node-prereqs node))]
                   [eff-t (* w (if req-tl? bf (* 0.5 bf)))]) ; physics: Reactor halves per-unit facility time
              (values (if req-tl? (+ tlt eff-t) tlt) (+ tt eff-t)))
            (values tlt tt))))

    (define live-bio-sup
      (+ (count-equivalent-units (macro-step-input-unit-counts input) 'marine)
         (* 2 (count-equivalent-units (macro-step-input-unit-counts input) 'marauder))))
    (define need-bio-tl-upg?
      (and (eq? fac 'barracks)
           (or (not (or (memq 'stimpack r-upgs) (memq 'stimpack p-upgs)))
               (not (or (memq 'combat-shield r-upgs) (memq 'combat-shield p-upgs))))
           (or (> (+ (ht-fl comp-mix 'marine 0.0) (ht-fl comp-mix 'marauder 0.0)) 0.20)
               (>= live-bio-sup 8)))) ; physics: >= 8 standing Bio supply justifies TechLab #1 for Stim/Shield
    ;; Law C: Prefer `starport-reactor` on Starport #1 whenever `(medivac + viking)` weight
    ;; exceeds `(raven + banshee + battlecruiser)` so Bio/Tank armies never starve for Medivacs/Vikings!
    (define cap-air-addon? (enemy-capital-or-heavy-air-input? input))
    (define zero-aa-vs-inbound-cap?
      (and (enemy-live-capital-ship-inbound? input)
           (> (ht-int rdy 'starport 0) 0)
           (= (+ (count-equivalent-units units-in 'viking-fighter)
                 (count-equivalent-units units-in 'thor))
              0)))
    (define hold-other-addon-for-viking1?
      (and zero-aa-vs-inbound-cap?
           (not (eq? fac 'starport))
           (< (resource-ledger-avail-gas ledger) 250))) ; physics: < 250G preserves 175G for Viking #1 (75G) + 2nd Starport (100G)
    (define bc-inbound-hold-sp1-addon?
      (and (eq? fac 'starport)
           (= n-rdy 1)
           (= (+ have-tl have-rx) 0)
           (or zero-aa-vs-inbound-cap?
               (and (= (count-equivalent-units units-in 'viking-fighter) 0)
                    (or (>= (+ (* 6.0 (en-cnt-cal-addon 'battlecruiser)) ; sc2-constant: 6 supply per Battlecruiser
                               (* 6.0 (en-cnt-cal-addon 'carrier)) ; sc2-constant: 6 supply per Carrier
                               (* 5.0 (en-cnt-cal-addon 'tempest)) ; sc2-constant: 5 supply per Tempest
                               (* 4.0 (+ (en-cnt-cal-addon 'brood-lord) (en-cnt-cal-addon 'broodlord))) ; sc2-constant: 4 supply per Brood Lord
                               (* 8.0 (en-cnt-cal-addon 'mothership))) ; sc2-constant: 8 supply per Mothership
                            18.0) ; sc2-constant: >= 18 cap-air supply queues Viking #1 before 36s Reactor lock on lone Starport
                        (>= (+ (en-cnt-cal-addon 'tempest)
                               (en-cnt-cal-addon 'carrier)
                               (en-cnt-cal-addon 'battlecruiser)
                               (en-cnt-cal-addon 'brood-lord)
                               (en-cnt-cal-addon 'broodlord)
                               (en-cnt-cal-addon 'mothership))
                            3.0)))))) ; physics: train Viking #1 immediately on bare Starport #1 before 36s Reactor lock vs inbound/heavy capital air
    (define active-cloak-u-in?
      (> (+ (en-cnt-in 'dark-templar)
            (en-cnt-in 'banshee)
            (en-cnt-in 'ghost)
            (en-cnt-in 'lurker)
            (en-cnt-in 'lurker-burrowed)
            (en-cnt-in 'widow-mine)
            (en-cnt-in 'widow-mine-burrowed))
         0))
    (define sp1-cloak-risk
      (max (if active-cloak-u-in? 0.95 0.0)
           (if cloak-bldg-in? 0.80 0.0)
           (if (and hidden-gas-in? (>= entropy-in 1.15)) 0.55 0.0)
           (min 0.55 (* 0.22 entropy-in)))) ; governor-param: matches cloak posterior in counter-comp-solver
    (define sp1-block-reactor?
      (and (eq? fac 'starport)
           (or (not handoff-active?) ; physics: protect pre-handoff Starport #1 from Reactor lock
               (and (not (and tvt-air-control-war-addon?
                              (= (en-cnt-in 'banshee) 0)
                              (not active-cloak-u-in?))) ; pro-data: TvT Viking/Liberator air war without Banshee prioritizes Starport Reactor
                    (< (+ (count-equivalent-structures tot 'starport)
                          (for/sum ([r (in-list committed-reqs)] #:when (eq? (ledger-request-id r) 'starport))
                            (ledger-request-count r)))
                       2) ; physics: < 2 Starports must keep TechLab option open when 0 Ravens under cloak risk
                    (= (count-equivalent-units units-in 'raven) 0)
                    (or (>= sp1-cloak-risk 0.40) ; governor-param: >= 0.40 cloak risk reserves Starport #1 for Raven TechLab
                        (owm-control-signals-requires-detection? sig-addon)
                        (and sum-in (opponent-world-summary-requires-detection? sum-in)))))))
    (define starport1-prefer-reactor?
      (and (eq? fac 'starport)
           (= n-rdy 1)
           (not bc-inbound-hold-sp1-addon?)
           (not sp1-block-reactor?)
           (or tvt-air-control-war-addon?
               (> (+ (ht-fl comp-mix 'medivac 0.0)
                     (ht-fl comp-mix 'viking-fighter 0.0)
                     (ht-fl comp-mix 'viking 0.0))
                  (+ (ht-fl comp-mix 'raven 0.0)
                     (ht-fl comp-mix 'banshee 0.0)
                     (ht-fl comp-mix 'battlecruiser 0.0))))))
    (define enemy-cap-ships-addon
      (+ (en-cnt-cal-addon 'tempest)
         (en-cnt-cal-addon 'carrier)
         (en-cnt-cal-addon 'battlecruiser)
         (en-cnt-cal-addon 'brood-lord)
         (en-cnt-cal-addon 'broodlord)
         (en-cnt-cal-addon 'mothership)))
    (define enemy-cap-air-sup-addon
      (+ (* 6.0 (en-cnt-cal-addon 'battlecruiser)) ; sc2-constant: 6 supply per Battlecruiser
         (* 6.0 (en-cnt-cal-addon 'carrier)) ; sc2-constant: 6 supply per Carrier
         (* 5.0 (en-cnt-cal-addon 'tempest)) ; sc2-constant: 5 supply per Tempest
         (* 4.0 (+ (en-cnt-cal-addon 'brood-lord) (en-cnt-cal-addon 'broodlord))) ; sc2-constant: 4 supply per Brood Lord
         (* 8.0 (en-cnt-cal-addon 'mothership)))) ; sc2-constant: 8 supply per Mothership
    (define heavy-cap-air-addon?
      (or (>= enemy-cap-air-sup-addon 18.0) ; sc2-constant: W57-P0-1 >= 18 supply capital air scales 2-3 TechLab Factories & 2-3 Reactor Starports
          (>= enemy-cap-ships-addon 3.0))) ; sc2-constant: >= 3 enemy Tempests/BCs/Carriers/BroodLords
    (define rho-tl (if (> tot-time 1e-6) (/ tl-time tot-time) 0.0))
    (define fac-tl-share
      (+ (ht-fl comp-mix 'siege-tank 0.0)
         (ht-fl comp-mix 'thor 0.0)
         (ht-fl comp-mix 'cyclone 0.0)))
    (define enemy-tank-cnt-addon
      (+ (en-cnt-cal-addon 'siege-tank) (en-cnt-cal-addon 'siege-tank-sieged)))
    (define fac-siege-tl-floor
      (if (and (eq? fac 'factory)
               (>= n-rdy 2)
               (>= enemy-armored-siege-gnd-sup-addon 12.0) ; sc2-constant: >= 12 supply heavy armored/siege ground scales Factory TechLabs
               (> tl-time 0.02))
          (min n-rdy (if (>= enemy-armored-siege-gnd-sup-addon 24.0) 3 2)) ; pro-data: 2..3 Factory TechLabs match heavy Roach/Hydra/Tank armies
          0))
    (define tvt-tank-fac-tl-floor
      (if (and (eq? fac 'factory)
               (eq? (macro-step-input-enemy-race input) 'Terran)
               (< (en-cnt-cal-addon 'battlecruiser) 2.0) ; physics: preserve Starport BC focus vs >= 2 BCs
               (>= n-rdy 2)
               (or (>= enemy-tank-cnt-addon 4.0) ; physics: W58-P1-4C >= 4 enemy Siege Tanks scales TvT Factory TechLabs (#5185242)
                   (and (>= (/ (exact->inexact (macro-step-input-frame input)) SC2-FASTER-FPS) 390.0) ; pro-data: >= 6:30 TvT Tank parity
                        (>= fac-tl-share 0.14))))
          (min n-rdy (if (>= enemy-tank-cnt-addon 8.0) 4 (if (>= enemy-tank-cnt-addon 4.0) 3 2))) ; pro-data: 2..4 Factory TechLabs in TvT Tank war
          0))
    (define cap-air-thor-fac-tl-floor
      (if (and (eq? fac 'factory)
               (>= n-rdy 2)
               heavy-cap-air-addon?)
          (min n-rdy (if (or (>= enemy-cap-air-sup-addon 24.0) (>= enemy-cap-ships-addon 5.0)) 3 2)) ; pro-data: W57-P0-1 2-3 TechLab Factories for nonstop HIP Thor output
          0))
    (define dual-fac-tl?
      (and (eq? fac 'factory)
           (or (and (>= n-rdy 3) (> tl-time 0.06)) ; pro-data: >= 3 Factories with Tank/Thor share unlocks 2nd TechLab
               (and (>= n-rdy 2)
                    (or (= have-rx 0) (< (- tot-time tl-time) (* 0.25 (max 1e-6 tot-time))))
                    (>= fac-tl-share 0.20))))) ; pro-data: >= 0.20 Tank/Thor share sustains dual Factory TechLab
    (define sp-rx-share
      (+ (ht-fl comp-mix 'medivac 0.0)
         (ht-fl comp-mix 'viking-fighter 0.0)
         (ht-fl comp-mix 'viking 0.0)
         (ht-fl comp-mix 'liberator 0.0)))
    (define sp-tl-share
      (+ (ht-fl comp-mix 'raven 0.0)
         (ht-fl comp-mix 'banshee 0.0)
         (ht-fl comp-mix 'battlecruiser 0.0)))
    (define sp-need-detector-tl?
      (or (>= sp1-cloak-risk 0.40) ; governor-param: >= 0.40 cloak risk guarantees >= 1 StarportTechLab on >= 2 Starports
          (owm-control-signals-requires-detection? sig-addon)
          (and sum-in (opponent-world-summary-requires-detection? sum-in))))
    (define cap-air-viking-surge-addon?
      (and (eq? fac 'starport)
           (>= n-rdy 2)
           heavy-cap-air-addon?
           (>= (+ (ht-fl comp-mix 'viking-fighter 0.0) (ht-fl comp-mix 'viking 0.0) sp-rx-share) 0.10))) ; physics: W57-P0-1 multi-Starport Reactor Viking surge vs heavy capital air
    (define tvt-4base-dual-sp-addon?
      (and (eq? fac 'starport)
           (eq? (macro-step-input-enemy-race input) 'Terran)
           (>= (count-equivalent-structures rdy 'command-center) 4) ; pro-data: W66-P1-4 >= 4-base TvT maintains >= 1 Reactor + >= 1 TechLab Starport (#5187394)
           (>= n-rdy 2)))
    (define multi-sp-mixed?
      (and (eq? fac 'starport)
           (>= n-rdy 2)
           (or tvt-4base-dual-sp-addon?
               (and cap-air-addon?
                    (or (> (count-equivalent-structures tot 'fusion-core) 0)
                        (>= sp-tl-share 0.05))) ; physics: W62-P0-2A cap-air only demands StarportTechLab when FusionCore/Raven/BC/Banshee active
               sp-need-detector-tl?
               (> (count-equivalent-structures tot 'fusion-core) 0)
               (>= (ht-fl comp-mix 'raven 0.0) 0.05) ; governor-param: >= 0.05 Raven share guarantees >= 1 StarportTechLab
               (>= (ht-fl comp-mix 'battlecruiser 0.0) 0.05) ; governor-param: >= 0.05 BC share guarantees >= 1 StarportTechLab
               (and (>= sp-rx-share 0.12) ; governor-param: >= 0.12 Viking/Medivac/Lib share keeps >= 1 Starport Reactor
                    (>= sp-tl-share 0.08))))) ; governor-param: >= 0.08 Raven/BC/Banshee share keeps >= 1 Starport TechLab
    (define marauder-share (ht-fl comp-mix 'marauder 0.0))
    (define marine-share (ht-fl comp-mix 'marine 0.0))
    (define reaper-fac-reactor-prio?
      (and (eq? fac 'factory)
           terran-reaper-rush-addon-active?
           (not reaper-cyclone-tl-only?)))
    (define reaper-sp-addon-defer?
      (and (eq? fac 'starport)
           terran-reaper-rush-addon-active?))
    (define hold-fac1-for-hellions?
      (and (eq? fac 'factory)
           (<= n-rdy 1)
           (not reaper-cyclone-tl-only?)
           reaper-rush-addon-guard?
           (or terran-reaper-rush-addon-active?
               (< (count-equivalent-units units-in 'hellion) 2) ; physics: >= 2 live completed Hellions before locking Factory #1
               (< prod-or-live-hellions 2)
               (< fac-hellion-tank-defenders 3)))) ; physics: train >= 2 Hellions and >= 3 Factory defenders before TechLab
    (define ghost-academy-active?
      (> (count-equivalent-structures tot 'ghost-academy) 0))
    (define en-ht-archon-ta-addon
      (+ (en-cnt-cal-addon 'high-templar)
         (en-cnt-cal-addon 'archon)
         (exact->inexact
          (max (ht-int bldgs-in 'templar-archive 0)
               (if (frame-perception? fp-in) (fp-enemy-count fp-in 'templar-archive) 0)))))
    (define en-protoss-shield-sup-addon
      (+ (* 2.0 (+ (en-cnt-cal-addon 'zealot)
                   (en-cnt-cal-addon 'stalker)
                   (en-cnt-cal-addon 'adept)
                   (en-cnt-cal-addon 'sentry)
                   (en-cnt-cal-addon 'high-templar))) ; sc2-constant: 2 supply per Gateway shield unit
         (* 4.0 (+ (en-cnt-cal-addon 'archon)
                   (en-cnt-cal-addon 'immortal))) ; sc2-constant: 4 supply per Archon/Immortal
         (* 6.0 (en-cnt-cal-addon 'colossus)) ; sc2-constant: 6 supply per Colossus
         (* 3.0 (en-cnt-cal-addon 'disruptor)))) ; sc2-constant: 3 supply per Disruptor
    (define r-bases-addon
      (count-equivalent-structures rdy 'command-center))
    (define en-conf-bases-addon
      (if sum-in (opponent-world-summary-confirmed-bases sum-in) 0))
    (define tvp-late-4b-shield-ball-addon?
      (and (eq? (macro-step-input-enemy-race input) 'Protoss)
           (>= (macro-step-input-frame input) 13440) ; pro-data: >= 10:00 (13440f) 4-base late TvP shield-ball window
           (>= r-bases-addon 4)
           (>= (max r-bases-addon en-conf-bases-addon) 4)
           (< (en-cnt-cal-addon 'tempest) 3.0) ; physics: < 3 Tempests excludes range-14 air siege where Vikings beat Ghosts
           (>= en-protoss-shield-sup-addon 26.0))) ; pro-data: >= 26 supply 4-base ground shield ball
    ;; When Protoss combat units are scouted with 0 HT / 0 Archon / 0 TemplarArchive (and not >= 10:00
    ;; 4-base >= 26-sup ground shield-ball), enforce Reactor >= TechLab on Barracks (#5190962, #5191220, #5191225).
    (define en-protoss-prod-scouted?
      (> (+ (ht-int bldgs-in 'gateway 0)
            (ht-int bldgs-in 'warp-gate 0)
            (ht-int bldgs-in 'cybernetics-core 0)
            (ht-int bldgs-in 'robotics-facility 0)
            (ht-int bldgs-in 'stargate 0)
            (if (frame-perception? fp-in)
                (+ (fp-enemy-count fp-in 'gateway)
                   (fp-enemy-count fp-in 'warp-gate)
                   (fp-enemy-count fp-in 'robotics-facility))
                0))
         0))
    (define tvp-scouted-zero-ht-addon?
      (and (eq? (macro-step-input-enemy-race input) 'Protoss)
           (or (> en-tot-combat-val 0.0) en-protoss-prod-scouted?)
           (< en-ht-archon-ta-addon 1.0) ; sc2-constant: < 1 scouted HighTemplar / Archon / TemplarArchive (ignores <1.0 OWM prior)
           (< (en-cnt-cal-addon 'carrier) 2.0) ; sc2-constant: < 2 Carriers
           (not tvp-late-4b-shield-ball-addon?)))
    (define rax-ghost-academy-tl-floor
      (cond
        [(and (eq? fac 'barracks) ghost-academy-active? tvp-scouted-zero-ht-addon?)
         (if (>= n-rdy 4) 2 (if (>= n-rdy 2) 1 0))] ; pro-data: 1 TechLab on 2-3 Rax, 2 TechLabs on >= 4 Rax when 0 HT scouted
        [(and (eq? fac 'barracks) ghost-academy-active? (>= n-rdy 2))
         2] ; pro-data: >= 2 BarracksTechLab once GhostAcademy starts prevents single-TechLab Ghost/Marauder choke
        [else 0]))
    (define rax-armored-50pct?
      (and (eq? fac 'barracks)
           (>= enemy-armored-gnd-share 0.30))) ; pro-data: >= 0.30 enemy Armored ground share scales BarracksTechLab >= 50%
    (define three-rax-bio-cap-tl1?
      (and (eq? fac 'barracks)
           (not rax-armored-50pct?)
           (not ghost-academy-active?) ; pro-data: GhostAcademy requires >= 2 BarracksTechLab even on 2-3 Barracks
           (<= n-rdy 3) ; pro-data: <= 3 Barracks Marine-heavy Bio uses 1 TechLab + 2 Reactors
           (< marauder-share 0.22) ; pro-data: >= 0.22 Marauder share unlocks balanced TechLab ratio
           (>= marine-share (* 0.65 marauder-share)))) ; pro-data: Marine-inclusive Bio keeps 2x Reactor throughput
    (define rax-marauder-tl-floor
      (cond
        [(and rax-armored-50pct? (>= n-rdy 2))
         (inexact->exact (ceiling (* 0.50 (exact->inexact n-rdy))))] ; pro-data: >= 50% BarracksTechLab ratio vs Armored ground
        [(and (eq? fac 'barracks) (>= marauder-share 0.20) (>= n-rdy 3))
         (min (if (> marine-share 0.10) (sub1 n-rdy) n-rdy)
              (max 2 (inexact->exact (ceiling (* 0.40 (exact->inexact n-rdy))))))] ; pro-data: >= 20% Marauder share scales TechLabs
        [else 0]))
    (define fusion-core-rdy?
      (> (count-equivalent-structures rdy 'fusion-core) 0))
    (define sp-bc-tl-floor
      (if (and (eq? fac 'starport)
               fusion-core-rdy?
               (>= n-rdy 2)
               (or (>= (ht-fl comp-mix 'battlecruiser 0.0) 0.08) ; governor-param: >= 0.08 BC share scales StarportTechLabs
                   (and (>= n-rdy 3) (>= (resource-ledger-avail-gas ledger) 600)))) ; physics: >= 600G on >= 3 Starports funds dual+ BCs
          (min (if (>= sp-rx-share 0.08) (sub1 n-rdy) n-rdy) ; physics: preserve >= 1 StarportReactor when Medivac/Viking/Liberator share >= 8%
               (max 2 (inexact->exact (ceiling (* 0.50 (exact->inexact n-rdy)))))) ; pro-data: >= 50% StarportTechLab floor post-FusionCore
          0))
    (define raw-target-tl
      (cond
        [reaper-sp-addon-defer? 0]
        [(and (eq? fac 'factory) reaper-cyclone-tl-only?) (min n-rdy 1)]
        [hold-fac1-for-hellions? 0]
        [hold-other-addon-for-viking1? 0]
        [bc-inbound-hold-sp1-addon? 0]
        [starport1-prefer-reactor? 0]
        [three-rax-bio-cap-tl1?
         (min 1 (max (if (or (> tl-time 0.02) need-bio-tl-upg?) 1 0)
                     (inexact->exact (round (* (exact->inexact n-rdy) rho-tl)))))]
        [else
         (min n-rdy
              (max rax-ghost-academy-tl-floor
                   rax-marauder-tl-floor
                   sp-bc-tl-floor
                   fac-siege-tl-floor
                   tvt-tank-fac-tl-floor
                   cap-air-thor-fac-tl-floor
                   (if dual-fac-tl? 2 0)
                   (if (or (> tl-time 0.02) need-bio-tl-upg?) 1 0)
                   (inexact->exact (round (* (exact->inexact n-rdy) rho-tl)))))]))
    (define target-tl
      (cond
        [(or reaper-sp-addon-defer? bc-inbound-hold-sp1-addon? hold-other-addon-for-viking1?) 0]
        [(and (eq? fac 'factory) reaper-cyclone-tl-only?) (min n-rdy 1)]
        [(and (eq? fac 'factory) reaper-fac-reactor-prio?) 0]
        [(and (eq? fac 'starport) tvt-air-control-war-addon? (>= n-rdy 2))
         (define tvt-sp-tl-upper
           (if (and (>= n-rdy 3) (not fusion-core-rdy?)) (- n-rdy 2) (sub1 n-rdy))) ; pro-data: keep >= 1..2 Starport Reactors in TvT air war
         (clamp-int raw-target-tl
                    (if (or sp-need-detector-tl? fusion-core-rdy? (> sp-bc-tl-floor 0) tvt-4base-dual-sp-addon?) (max 1 sp-bc-tl-floor) 0)
                    (max sp-bc-tl-floor tvt-sp-tl-upper))]
        [cap-air-viking-surge-addon?
         ;; W57-P0-1 (#5185742/#5185744/#5185276): Guarantee 2-3 Reactor Starports (4-6 concurrent Vikings)
         ;; against heavy capital air (>= 18 sup or >= 3 Tempests/BCs/Carriers/BLs) so Vikings hit >= 12 muster parity,
         ;; while preserving 1 StarportTechLab when FusionCore or cloak detection requires it!
         (define cap-need-sp-tl? (or sp-need-detector-tl? fusion-core-rdy? (> sp-bc-tl-floor 0)))
         (define cap-want-sp-rx
           (min n-rdy
                (if (and (>= n-rdy 3)
                         (or (>= enemy-cap-air-sup-addon 24.0) (>= enemy-cap-ships-addon 5.0)))
                    (if cap-need-sp-tl? (min 3 (sub1 n-rdy)) 3) ; pro-data: 3 Reactor Starports (6 concurrent Vikings) vs >= 24 cap-air sup
                    (if cap-need-sp-tl? (max 1 (sub1 n-rdy)) 2)))) ; pro-data: 2 Reactor Starports (4 concurrent Vikings) vs 18..23 cap-air sup
         (define cap-sp-tl-upper (max 0 (- n-rdy cap-want-sp-rx)))
         (define cap-sp-tl-lower (if (and cap-need-sp-tl? (> cap-sp-tl-upper 0)) 1 0))
         (clamp-int raw-target-tl cap-sp-tl-lower cap-sp-tl-upper)]
        [multi-sp-mixed?
         (define sp-tl-upper
           (cond
             [(and (>= n-rdy 4) (>= sp-rx-share 0.20)) (- n-rdy 2)] ; pro-data: >= 4 Starports with >= 20% Viking/Medivac keeps >= 2 Reactors
             [(or (>= sp-rx-share 0.08) tvt-4base-dual-sp-addon?) (sub1 n-rdy)] ; governor-param: >= 8% Reactor share or 4b TvT keeps >= 1 Starport Reactor
             [else n-rdy]))
         (clamp-int raw-target-tl
                    (max 1 sp-bc-tl-floor)
                    (max sp-bc-tl-floor sp-tl-upper))]
        [(and (eq? fac 'barracks) tvp-scouted-zero-ht-addon? (>= n-rdy 2))
         (min (quotient n-rdy 2) ; pro-data: Reactor >= TechLab (1:1, 1:2, 2:2, 2:3, 3:3, 3:4, 4:4) vs 0-HT Protoss
              (max rax-ghost-academy-tl-floor raw-target-tl))]
        [(and (eq? fac 'barracks) (>= n-rdy 2) (> marine-share 0.15))
         (max rax-ghost-academy-tl-floor
              (min (sub1 n-rdy) raw-target-tl))] ; physics: keep >= 1 Reactor for Marines unless GhostAcademy needs >= 2 TechLabs
        [else raw-target-tl]))
    (define target-rx
      (cond
        [reaper-sp-addon-defer? 0]
        [reaper-fac-reactor-prio? (min n-rdy 1)] ; pro-data: W65-P0-2 accelerate Factory Reactor for double Hellion lockdown vs 3-Rax Reaper
        [(and (not hold-fac1-for-hellions?)
              (not hold-other-addon-for-viking1?)
              (not bc-inbound-hold-sp1-addon?)
              (> (+ tot-time (if (or need-bio-tl-upg? starport1-prefer-reactor? tvt-air-control-war-addon? tvt-4base-dual-sp-addon? cap-air-viking-surge-addon?) 1.0 0.0)) 1e-6))
         (max 0 (- n-rdy target-tl))]
        [else 0]))

    (hash-set! out tl-sym target-tl)
    (hash-set! out rx-sym target-rx)

    ;; W62-P0-2A (#5188648): NEVER emit an addon command, swap-addon, or addon reservation when
    ;; 0 naked ready parent facilities of `fac` exist (eliminates 17m starport-techlab #1 sched clog!).
    (define fp-attached-n (count-fp-terran-attached-parents-inf fp-in fac))
    (define eff-attached-n (max (+ have-tl have-rx) fp-attached-n))
    (define n-naked-rdy
      (min (ledger-open-slot-count ledger bare-slot)
           (max 0 (- n-rdy eff-attached-n))))

    (define allow-reaper-fac-addon-preho?
      (and (eq? fac 'factory)
           terran-reaper-rush-addon-active?
           (or reaper-cyclone-tl-only?
               (>= (+ (count-equivalent-units units-in 'hellion)
                      (count-equivalent-units units-in 'hellbat))
                   1)))) ; physics: attach Factory Reactor/Cyclone-TechLab promptly once Hellion #1 stands (or Cyclone chosen)
    (define-values (fp-rax-tl-cnt fp-rax-rx-cnt)
      (if (eq? fac 'barracks)
          (count-fp-terran-rax-addons-inf fp-in)
          (values #f #f)))
    (define eff-have-rx-for-zero-ht
      (if (and tvp-scouted-zero-ht-addon? fp-rax-rx-cnt)
          (+ (min (ht-int tot rx-sym) fp-rax-rx-cnt) same-step-rx)
          have-rx))
    (define zero-ht-block-tl?
      (and (eq? fac 'barracks)
           tvp-scouted-zero-ht-addon?
           (or (<= eff-have-rx-for-zero-ht have-tl)
               (and fp-rax-rx-cnt fp-rax-tl-cnt (<= fp-rax-rx-cnt fp-rax-tl-cnt)))))
    (define rax-interleave-reactor-next?
      (and (eq? fac 'barracks)
           (>= have-tl 1) ; physics: TechLab #1 exists for Stimpack/Combat Shield
           (< eff-have-rx-for-zero-ht target-rx)
           (or (< have-rx have-tl) ; physics: balance Reactor count up to TechLab count before adding more TechLabs
               zero-ht-block-tl?))) ; pro-data: keep live wire Reactor >= TechLab at every step vs 0-HT Protoss
    (when (and (or handoff-active? allow-reaper-fac-addon-preho?)
               (> n-naked-rdy 0)
               (not (slot-has-active-reservation? ledger bare-slot)))
      (define want-sym
        (cond
          [rax-interleave-reactor-next? rx-sym]
          [(and (< have-tl target-tl) (not zero-ht-block-tl?)) tl-sym]
          [(and (< eff-have-rx-for-zero-ht target-rx) (not sp1-block-reactor?)) rx-sym]
          [else #f]))
      (when want-sym
        (define is-techlab?
          (memq want-sym '(barracks-techlab factory-techlab starport-techlab)))
        (define open-tech-slot-needs-gas?
          (and (not is-techlab?)
               (> (+ (ledger-open-slot-count ledger 'factory-techlab)
                     (ledger-open-slot-count ledger 'starport-techlab)
                     (ledger-open-slot-count ledger 'starport))
                  0)
               (> (+ (ht-fl comp-mix 'siege-tank 0.0)
                     (ht-fl comp-mix 'viking-fighter 0.0)
                     (ht-fl comp-mix 'medivac 0.0)
                     (ht-fl comp-mix 'banshee 0.0)
                     (ht-fl comp-mix 'raven 0.0)
                     (ht-fl comp-mix 'liberator 0.0))
                  0.20))) ; governor-param: > 0.20 gas-unit share keeps ready Factory/Starport fed before 50G Reactor
        (define reaper-priority-fac-rx?
          (and (eq? want-sym 'factory-reactor)
               reaper-fac-reactor-prio?
               (= have-rx 0)))
        (define reaper-priority-cyclone-tl?
          (and (eq? want-sym 'factory-techlab)
               reaper-cyclone-tl-only?
               (= have-tl 0)))
        (define tvt-priority-sp-rx?
          (and (eq? want-sym 'starport-reactor)
               (or tvt-air-control-war-addon? tvt-4base-dual-sp-addon?)
               (= have-rx 0)))
        (define cap-air-priority-sp-rx?
          (and (eq? want-sym 'starport-reactor)
               cap-air-viking-surge-addon?
               (< have-rx target-rx))) ; physics: W57-P0-1 prioritize 2-3 Starport Reactors for 4-6 concurrent Vikings vs heavy capital air
        (define cap-air-priority-fac-tl?
          (and (eq? want-sym 'factory-techlab)
               (> cap-air-thor-fac-tl-floor 0)
               (< have-tl target-tl))) ; physics: W57-P0-1 prioritize 2-3 Factory TechLabs for nonstop HIP Thors vs heavy capital air
        (define tvt-priority-fac-tl?
          (and (eq? want-sym 'factory-techlab)
               (> tvt-tank-fac-tl-floor 0)
               (< have-tl target-tl))) ; physics: W58-P1-4C attach 2..4 Factory TechLabs in TvT Tank wars (#5185242)
        (define ghost-priority-rax-tl?
          (and (eq? want-sym 'barracks-techlab)
               (> rax-ghost-academy-tl-floor 0)
               (< have-tl rax-ghost-academy-tl-floor))) ; pro-data: W64-P0-3 prioritize 2nd BarracksTechLab once GhostAcademy starts
        (when (or is-techlab?
                  rax-interleave-reactor-next?
                  reaper-priority-fac-rx?
                  tvt-priority-sp-rx?
                  cap-air-priority-sp-rx?
                  (not open-tech-slot-needs-gas?)
                  (>= (resource-ledger-avail-gas ledger) 150)) ; physics: 50G Reactor + 100G reserve for Tank/Medivac/Viking
          (define anode (lookup-sc2-tech-node want-sym))
          ;; On >= 2 ready bases, a 50M/25G 1st TechLab (`have-tl == 0`) on an already-completed
          ;; bare Factory/Barracks/Starport commits at `'T0-survival` so a 400M 3rd CC reservation
          ;; never freezes the bare facility (`TVT_ZERO_TANK`), while reserving at `'T1-core` if < 25G!
          (define r-ths (count-equivalent-structures rdy 'command-center))
          (define commit-tier
            (if (or reaper-priority-fac-rx?
                    reaper-priority-cyclone-tl?
                    (and (>= r-ths 2) ; pro-data: >= 2 bases unlocks 1st TechLab or TvT Starport Reactor ahead of 400M 3rd CC
                         (or (and is-techlab? (= have-tl 0))
                             ghost-priority-rax-tl?
                             tvt-priority-sp-rx?
                             cap-air-priority-sp-rx?
                             cap-air-priority-fac-tl?
                             tvt-priority-fac-tl?)))
                'T0-survival
                'T1-core))
          (define addon-reason
            (cond
              [reaper-priority-cyclone-tl? 'reaper-cyclone-techlab]
              [reaper-priority-fac-rx?     'reaper-rush-factory-reactor]
              [else                        'terran-addon-stoichiometry]))
          (define areq-commit
            (ledger-request want-sym
                            'infra
                            commit-tier
                            'addon
                            (sc2-tech-node-min-cost anode)
                            (sc2-tech-node-gas-cost anode)
                            0
                            bare-slot
                            (tech-node-slot-duration-sec anode)
                            1
                            #f
                            addon-reason))
          (unless (ledger-try-commit! ledger areq-commit)
            (define existing-addon-resvs
              (for/sum ([rv (in-list (resource-ledger-reservations ledger))]
                        #:when (eq? (ledger-request-action-kind (ledger-reservation-req rv)) 'addon))
                1))
            (define rx-reserve-ok?
              (and (not is-techlab?)
                   (= existing-addon-resvs 0)
                   (or rax-interleave-reactor-next? (not open-tech-slot-needs-gas?))
                   (>= (resource-ledger-g-rate-sec ledger) 2.2))) ; physics: >= 2.2 G/s funds 50G Reactor in <= 23s
            (when (and allow-reserve?
                       (or reaper-priority-fac-rx?
                           reaper-priority-cyclone-tl?
                           (and is-techlab? (= have-tl 0))
                           (and ghost-priority-rax-tl? (<= existing-addon-resvs 1)) ; governor-param: <= 1 prior addon escrow secures 2nd BarracksTechLab for GhostAcademy
                           (and (eq? want-sym 'barracks-techlab)
                                rax-armored-50pct?
                                (< have-tl target-tl)
                                (= existing-addon-resvs 0))
                           (and cap-air-priority-fac-tl? (<= existing-addon-resvs 1)) ; governor-param: <= 1 prior addon escrow secures 2nd-3rd Factory TechLab vs capital air
                           (and tvt-priority-fac-tl? (<= existing-addon-resvs 1)) ; governor-param: <= 1 prior addon escrow secures TvT multi-Factory TechLabs
                           (and cap-air-priority-sp-rx? (<= existing-addon-resvs 1)) ; governor-param: <= 1 prior addon escrow secures 2nd-3rd Starport Reactor vs capital air
                           (and (eq? want-sym 'starport-reactor) (= (+ have-tl have-rx) 0))
                           (and tvt-priority-sp-rx? (<= existing-addon-resvs 1)) ; governor-param: <= 1 prior addon escrow secures TvT Starport Reactor
                           rx-reserve-ok?))
              (define areq-res (struct-copy ledger-request areq-commit [tier 'T1-core]))
              (ledger-reserve! ledger areq-res)))))))

  (for/hasheq ([(k v) (in-hash out)]) (values k v)))

(define *antifloat-zero-vis-since-table* (make-weak-hasheq))
(define *fac-escrow-stall-table* (make-weak-hasheq))

(define INFRA-FAC-SPILLOVER-STALL-FR 134) ; physics: 6.0s (134f @ 22.4fps) Factory stall triggers non-Main spillover pad
(define INFRA-FAC-ESCROW-STALL-FR    336) ; physics: 15.0s (336f @ 22.4fps) continuous Factory stall breaks T1-core escrow lock
(define INFRA-FAC-ESCROW-COOLDOWN-FR 336) ; physics: 15.0s (336f @ 22.4fps) cooldown before re-escrowing stalled Factory
(define INFRA-FAC-ESCROW-MAX-ETA-SEC 18.0) ; governor-param: <= 18.0s mineral/gas ETA required to hold T1-core Factory escrow

;; W60-P0-3B (#5188631): Pick a non-Main landed expansion anchor `(x . y)` for Terran
;; Factory #2/#3+ spillover so crowded Main bases never deadlock `sav=factory` for 140+ ticks.
(define (resolve-terran-factory-spillover-xy input fp have-tot stall-frames)
  (define anc (macro-step-input-anchors-xy input))
  (define main-xy (and (hash? anc) (hash-ref anc 'main #f)))
  (define (far-from-main? xy)
    (and (pair? xy)
         (real? (car xy))
         (real? (cdr xy))
         (or (not (and (pair? main-xy) (real? (car main-xy)) (real? (cdr main-xy))))
             (>= (+ (sqr (- (exact->inexact (car xy)) (exact->inexact (car main-xy))))
                    (sqr (- (exact->inexact (cdr xy)) (exact->inexact (cdr main-xy)))))
                 324.0)))) ; physics: >= 18.0t^2 separates Natural/3rd/4th expansion pad from Main
  (define th-cands
    (if (frame-perception? fp)
        (for/fold ([acc '()]) ([th (in-list (frame-perception-ally-ths fp))])
          (if (and (hash? th)
                   (not (eq? (hash-ref th 'flying? #f) #t))
                   (not (eq? (hash-ref th 'is-flying #f) #t))
                   (>= (exact->inexact (hash-ref th 'build-progress 1.0)) SC2-BUILD-COMPLETE-PROGRESS)
                   (real? (hash-ref th 'x #f))
                   (real? (hash-ref th 'y #f)))
              (let ([pt (cons (exact->inexact (hash-ref th 'x))
                              (exact->inexact (hash-ref th 'y)))])
                (if (far-from-main? pt) (cons pt acc) acc))
              acc))
        '()))
  (define anc-cands
    (if (hash? anc)
        (filter far-from-main?
                (filter-map (lambda (k) (hash-ref anc k #f))
                            '(natural third fourth)))
        '()))
  (define all-cands (if (pair? th-cands) (reverse th-cands) anc-cands))
  (if (pair? all-cands)
      (let* ([rot (+ (max 0 (- have-tot 1))
                     (quotient (max 0 stall-frames) INFRA-FAC-SPILLOVER-STALL-FR))]
             [idx (modulo rot (length all-cands))])
        (list-ref all-cands idx))
      #f))

;; Track continuous Terran Factory stall at unchanged `have-tot` -> `(values stall-frames in-cooldown?)`.
(define (track-terran-fac-stall! tkey have-tot frame)
  (if (or (not tkey) (< have-tot 1))
      (values 0 #f)
      (let ([prev (hash-ref *fac-escrow-stall-table* tkey #f)])
        (cond
          [(or (not prev) (not (= (car prev) have-tot)) (< frame (cadr prev)))
           (hash-set! *fac-escrow-stall-table* tkey (list have-tot frame 0))
           (values 0 #f)]
          [(> (caddr prev) frame)
           (values (- frame (cadr prev)) #t)]
          [(and (> (caddr prev) 0) (<= (caddr prev) frame))
           (hash-set! *fac-escrow-stall-table* tkey (list have-tot frame 0))
           (values 0 #f)]
          [(>= (- frame (cadr prev)) INFRA-FAC-ESCROW-STALL-FR)
           (hash-set! *fac-escrow-stall-table* tkey
                      (list have-tot (cadr prev) (+ frame INFRA-FAC-ESCROW-COOLDOWN-FR)))
           (values (- frame (cadr prev)) #t)]
          [else
           (values (- frame (cadr prev)) #f)]))))

(define *redundant-pylon-cadence-table* (make-weak-hasheq))
(define INFRA-REDUNDANT-PYLON-CADENCE-FR 560) ; physics: 25.0s (560f @ 22.4fps) Probe walk + 18s Pylon warp-in cadence

(define (redundant-pylon-cooldown-active? pkey frame)
  (and pkey
       (let ([last-f (hash-ref *redundant-pylon-cadence-table* pkey #f)])
         (cond
           [(not last-f) #f]
           [(< frame last-f)
            (hash-remove! *redundant-pylon-cadence-table* pkey)
            #f]
           [else
            (< (- frame last-f) INFRA-REDUNDANT-PYLON-CADENCE-FR)]))))

(define (record-redundant-pylon-dispatch! pkey frame)
  (when pkey
    (hash-set! *redundant-pylon-cadence-table* pkey frame)))

(define ZERG-MIDGAME-TECH-BLDG-SYMS
  '(roach-warren baneling-nest hydralisk-den lurker-den lurker-den-mp infestation-pit spire ultralisk-cavern))

(define PROTOSS-GROUND-UPG-1-SYMS
  '(protoss-ground-weapons-1 protoss-ground-armor-1 protoss-shields-1))

(define TERRAN-INFANTRY-UPG-1-SYMS
  '(terran-infantry-weapons-1 terran-infantry-armor-1))

(define ZERG-GROUND-UPG-1-SYMS
  '(zerg-melee-weapons-1 zerg-missile-weapons-1 zerg-ground-armor-1))

(define ZERG-GROUND-UPG-2-SYMS
  '(zerg-melee-weapons-2 zerg-missile-weapons-2 zerg-ground-armor-2))

(define (same-step-sym-count ledger sym)
  (+ (for/sum ([r (in-list (ledger-committed-requests ledger))]
               #:when (eq? (ledger-request-id r) sym))
       (ledger-request-count r))
     (for/sum ([rv (in-list (resource-ledger-reservations ledger))]
               #:when (eq? (ledger-request-id (ledger-reservation-req rv)) sym))
       (ledger-request-count (ledger-reservation-req rv)))))

(define (any-upg-progress>=? input r-upgs p-upgs frame upg-syms min-prog)
  (define etas (macro-step-input-in-progress-etas-sec input))
  (define nfree (macro-step-input-slot-next-free-sec input))
  (for/or ([us (in-list upg-syms)])
    (cond
      [(and (list? r-upgs) (memq us r-upgs)) #t]
      [else
       (define nd (lookup-sc2-tech-node us))
       (define dur-s
         (if nd
             (/ (exact->inexact (max 1 (sc2-tech-node-build-frames nd))) SC2-FASTER-FPS)
             114.0)) ; physics: ~114s LotV +1 upgrade duration fallback
       (define slot-s (and nd (sc2-tech-node-producer-slot nd)))
       (define rslot-s
         (and slot-s (string->symbol (string-append (symbol->string slot-s) "-research"))))
       (define direct-eta (and (hash? etas) (hash-ref etas us #f)))
       (define in-pending? (and (list? p-upgs) (memq us p-upgs)))
       (define slot-eta
         (and in-pending?
              (hash? nfree)
              (or (let ([v (and rslot-s (hash-ref nfree rslot-s #f))])
                    (and (real? v) (> v 0.0) v))
                  (let ([v (and slot-s (hash-ref nfree slot-s #f))])
                    (and (real? v) (> v 0.0) v)))))
       (define rem-eta (or direct-eta slot-eta))
       (cond
         [(and (real? rem-eta) (>= rem-eta 0.0))
          (>= (- 1.0 (/ (exact->inexact rem-eta) dur-s)) (- min-prog 1e-6))]
         [(and in-pending? (>= frame 7728)) ; pro-data: >= 5:45 (7728f) pending upgrade without explicit ETA treated as >= 50%
          (<= min-prog 0.55)]
         [else #f])])))

(define (compute-race-comp-shares race comp-mix units tot ally-sup)
  (define bio-w
    (if (eq? race 'Terran)
        (let* ([cm-bio (+ (ht-fl comp-mix 'marine 0.0)
                          (ht-fl comp-mix 'marauder 0.0)
                          (ht-fl comp-mix 'ghost 0.0)
                          (ht-fl comp-mix 'reaper 0.0))]
               [live-bio-sup (+ (* 1.0 (count-equivalent-units units 'marine))
                                (* 2.0 (count-equivalent-units units 'marauder))
                                (* 2.0 (count-equivalent-units units 'ghost)))]
               [live-bio-sh (if (> ally-sup 4.0) (/ live-bio-sup (max 1.0 ally-sup)) 0.0)]
               [n-rax-b (exact->inexact (count-equivalent-structures tot 'barracks))]
               [n-tot-f (max 1.0 (+ n-rax-b
                                    (exact->inexact (count-equivalent-structures tot 'factory))
                                    (exact->inexact (count-equivalent-structures tot 'starport))))]
               [rax-sh (if (>= n-rax-b 3.0) (/ n-rax-b n-tot-f) 0.0)])
          (max cm-bio live-bio-sh rax-sh))
        0.0))
  (define mech-air-w
    (if (eq? race 'Terran)
        (for/fold ([mw 0.0]) ([(u w) (in-hash comp-mix)])
          (define u-canon (if (eq? u 'viking) 'viking-fighter u))
          (define n (lookup-sc2-tech-node u-canon))
          (if (and n (memq (sc2-tech-node-producer-slot n) '(factory starport)))
              (+ mw w)
              mw))
        0.0))
  (define p-ground-w
    (if (eq? race 'Protoss)
        (for/fold ([gw 0.0]) ([(u w) (in-hash comp-mix)])
          (define n (lookup-sc2-tech-node u))
          (cond
            [(eq? u 'archon) (+ gw w)]
            [(and n (memq (sc2-tech-node-producer-slot n) '(gateway robotics-facility))) (+ gw w)]
            [else gw]))
        0.0))
  (values bio-w mech-air-w p-ground-w))

(define AIR-COMBAT-UNIT-SYMS-INF
  '(mutalisk corruptor brood-lord broodlord viper banshee viking viking-fighter
    liberator liberator-ag battlecruiser raven phoenix void-ray oracle carrier tempest mothership))

(define AIR-THREAT-TECH-BLDG-SYMS-INF
  '(spire greater-spire fleet-beacon fusion-core stargate starport-techlab))

(define (rebuild-ledger-reservations! ledger kept-rs)
  (define-values (_cm _cg rebuilt)
    (for/fold ([cm 0.0] [cg 0.0] [acc '()]) ([rv (in-list kept-rs)])
      (define rq (ledger-reservation-req rv))
      (define ncm (+ cm (exact->inexact (ledger-request-min-cost rq))))
      (define ncg (+ cg (exact->inexact (ledger-request-gas-cost rq))))
      (values ncm ncg
              (cons (ledger-reservation rq ncm ncg 0.0 (ledger-reservation-locks-slot? rv))
                    acc))))
  (set-resource-ledger-reservations! ledger (reverse rebuilt))
  (set-resource-ledger-reservations! ledger (recompute-reservations-etas ledger)))

(define (refund-ledger-pruned-build! ledger req)
  (set-resource-ledger-avail-min!
   ledger
   (+ (resource-ledger-avail-min ledger) (ledger-request-min-cost req)))
  (set-resource-ledger-avail-gas!
   ledger
   (+ (resource-ledger-avail-gas ledger) (ledger-request-gas-cost req)))
  (set-resource-ledger-avail-supply!
   ledger
   (+ (resource-ledger-avail-supply ledger) (ledger-request-supply-cost req)))
  (define slot (ledger-request-producer-slot req))
  (when (symbol? slot)
    (define slots (resource-ledger-open-slots ledger))
    (hash-set! slots slot (+ (ht-int slots slot 0) (max 1 (ledger-request-count req))))))

(define (compute-midgame-enemy-and-ally-val input fp owm sum sig units ally-sup frame race enemy-race)
  (define bv (exact->inexact (max (owm-control-signals-believed-army-value sig)
                                  (if sum (opponent-world-summary-believed-total-army-value sum) 0))))
  (define bs (exact->inexact (max (owm-control-signals-believed-army-supply sig)
                                  (if sum (opponent-world-summary-believed-total-army-supply sum) 0))))
  (define owm-v (max bv (* 75.0 bs))) ; physics: ~75 val/sup believed enemy army
  (define enemy-p50-val
    (if (>= owm-v 600.0) ; physics: >= 600 believed enemy army confirms non-blind OWM estimate
        owm-v
        (max owm-v (* 75.0 (pro-target-army-supply-at enemy-race race frame))))) ; pro-data: p50 enemy army value prior
  (define ally-val
    (if (and (frame-perception? fp) (> (fp-ally-army-val fp) 0.0))
        (exact->inexact (fp-ally-army-val fp))
        (let ([uval (for/sum ([(u c) (in-hash units)]
                              #:when (and (symbol? u) (real? c) (> c 0)))
                      (* (exact->inexact c) (exact->inexact (sc2-combat-unit-resource-value u))))])
          (if (> uval 0.0) uval (* 75.0 ally-sup))))) ; physics: ~75 val/sup fallback
  (values enemy-p50-val ally-val))

(define (enemy-strong-capital-air-signal? input)
  (define owm-in (macro-step-input-owm input))
  (define fp-in (macro-step-input-perception input))
  (define sum-in
    (cond
      [(opponent-world-summary? owm-in) owm-in]
      [(opponent-world-model? owm-in) (opponent-world-model-last-summary owm-in)]
      [else #f]))
  (define sig-in (if (owm-control-signals? owm-in) owm-in (owm-build-control-signals owm-in)))
  (define bldgs-ht (if sum-in (opponent-world-summary-known-bldg-counts sum-in) (hasheq)))
  (define anc-in (macro-step-input-anchors-xy input))
  (or (enemy-live-capital-ship-inbound? input)
      (and (hash? anc-in) (> (ht-fl anc-in 'enemy-capital-air-count 0.0) 0.0))
      (>= (owm-signals-capital-air-share sig-in) 0.25) ; physics: >= 25% capital-air signal exceeds unscouted fog prior
      (for/or ([bs (in-list '(fusion-core fleet-beacon greater-spire))])
        (> (max (ht-int bldgs-ht bs 0)
                (if (frame-perception? fp-in) (fp-enemy-count fp-in bs) 0))
           0))))

(define (enemy-confirmed-air-combat-or-tech? input fp owm sum)
  (define cal-u (owm-calibrated-unit-counts owm))
  (define kn-u (if sum (opponent-world-summary-known-unit-counts sum) (hasheq)))
  (define kn-b (if sum (opponent-world-summary-known-bldg-counts sum) (hasheq)))
  (define (en-u s)
    (max (ht-fl cal-u s 0.0)
         (ht-fl kn-u s 0.0)
         (if (frame-perception? fp) (exact->inexact (fp-enemy-count fp s)) 0.0)))
  (define (en-b s)
    (max (ht-int kn-b s 0)
         (if (frame-perception? fp) (fp-enemy-count fp s) 0)))
  (or (enemy-strong-capital-air-signal? input)
      (for/or ([s (in-list '(mutalisk battlecruiser carrier tempest brood-lord broodlord mothership
                             void-ray phoenix oracle banshee liberator liberator-ag corruptor))])
        (>= (en-u s) 1.0)) ; physics: >= 1 confirmed enemy air-combat unit
      (for/or ([bs (in-list AIR-THREAT-TECH-BLDG-SYMS-INF)])
        (> (en-b bs) 0))))

(define (zerg-enemy-needs-urgent-spire? input fp owm sum)
  (define cal-u (owm-calibrated-unit-counts owm))
  (define kn-u (if sum (opponent-world-summary-known-unit-counts sum) (hasheq)))
  (define kn-b (if sum (opponent-world-summary-known-bldg-counts sum) (hasheq)))
  (define (en-u s)
    (max (ht-fl cal-u s 0.0)
         (ht-fl kn-u s 0.0)
         (if (frame-perception? fp) (exact->inexact (fp-enemy-count fp s)) 0.0)))
  (define (en-b s)
    (max (ht-int kn-b s 0)
         (if (frame-perception? fp) (fp-enemy-count fp s) 0)))
  (or (enemy-strong-capital-air-signal? input)
      (for/or ([s (in-list '(battlecruiser carrier tempest brood-lord broodlord mothership mutalisk void-ray))])
        (>= (en-u s) 1.0)) ; physics: >= 1 confirmed capital/mass-air unit unlocks urgent Spire
      (> (+ (en-b 'spire) (en-b 'greater-spire) (en-b 'fleet-beacon) (en-b 'fusion-core)) 0)
      (>= (en-b 'stargate) 2))) ; pro-data: >= 2 enemy Stargates unlocks urgent Spire

;; Midgame (4:00-9:00) Tech-Branch Concurrency Throttle for Protoss & Zerg:
;; Prunes redundant secondary tech builds/reservations from `ledger` when standing combat army
;; is below parity so midgame resources fund combat units and foundational Gateways instead of
;; 2 Robos + RoboBay + Stargate on 4 Gates (`#5186614`) or 6 Zerg tech buildings before 7:30 (`#5185910`).
(define (prune-midgame-tech-bloat! ledger input fp owm sum sig rdy tot units
                                   race r-bases sec ally-sup ally-val enemy-p50-val
                                   posture proxy-gw-discount)
  (define enemy-air-threat? (enemy-confirmed-air-combat-or-tech? input fp owm sum))
  (define r-upgs-p (macro-step-input-researched-upgrades input))
  (define p-upgs-p (macro-step-input-pending-upgrades input))
  (define frame-p (macro-step-input-frame input))
  (define terran-inf-1-half-done?
    (any-upg-progress>=? input r-upgs-p p-upgs-p frame-p TERRAN-INFANTRY-UPG-1-SYMS 0.50)) ; physics: > 50% +1 Infantry unlocks Armory for +2/+2
  (define zerg-gnd-2-underway?
    (any-upg-progress>=? input r-upgs-p p-upgs-p frame-p ZERG-GROUND-UPG-2-SYMS INFRA-UPG3-PREREQ-MIN-PROG))
  ;; Explicitly exempt primary upgrade bays (`forge`, `evolution-chamber`, `engineering-bay`),
  ;; `armory` (when +1 Infantry is > 50% done), and `infestation-pit` (when +2 ground is underway)
  ;; so midgame tech-bloat pruning NEVER stalls combat upgrade cadence.
  (define (upgrade-bay-or-prereq-exempt? sym)
    (or (memq sym '(forge evolution-chamber engineering-bay))
        (and (eq? sym 'armory) terran-inf-1-half-done?)
        (and (eq? sym 'infestation-pit) zerg-gnd-2-underway?)))
  (cond
    [(and (eq? race 'Protoss)
          (>= r-bases 2)
          (<= r-bases 3) ; pro-data: 2-3 base midgame production foundation window
          (>= sec 240.0) ; pro-data: >= 4:00 midgame tech-concurrency discipline window
          (<= sec 540.0) ; pro-data: <= 9:00 midgame tech-concurrency discipline window
          (not enemy-air-threat?)
          (or (< ally-sup 42.0) ; pro-data: < 42.0 standing combat supply below parity
              (and (> enemy-p50-val 0.0)
                   (< ally-val (* 0.75 enemy-p50-val))))) ; governor-param: < 0.75x enemy army value parity
     (define eff-gw (max 0 (- (count-equivalent-structures tot 'gateway) proxy-gw-discount)))
     (define has-robo? (> (count-equivalent-structures tot 'robotics-facility) 0))
     (define has-rbay? (> (count-equivalent-structures tot 'robotics-bay) 0))
     (define en-cal-p (owm-calibrated-unit-counts owm))
     (define en-kn-u-p (if sum (opponent-world-summary-known-unit-counts sum) (hasheq)))
     (define en-kn-b-p (if sum (opponent-world-summary-known-bldg-counts sum) (hasheq)))
     (define (en-u-p s)
       (max (ht-fl en-cal-p s 0.0)
            (exact->inexact (ht-int en-kn-u-p s 0))
            (if (frame-perception? fp) (exact->inexact (fp-enemy-count fp s)) 0.0)))
     (define pvt-tank-sg-exempt?
       (pvt-anti-tank-fb-due-helper?
        race
        (macro-step-input-enemy-race input)
        frame-p
        r-bases
        tot
        (en-u-p 'battlecruiser)
        (+ (en-u-p 'siege-tank) (en-u-p 'siege-tank-sieged))
        (max (+ (ht-int en-kn-b-p 'factory 0) (ht-int en-kn-b-p 'factory-flying 0)
                (if (frame-perception? fp) (+ (fp-enemy-count fp 'factory) (fp-enemy-count fp 'factory-flying)) 0))
             (ht-int en-kn-b-p 'factory-techlab 0))))
     (define-values (en-mar-p en-mau-p en-bc-p en-lg-sh-p en-air-sh-p)
       (if (and (eq? race 'Protoss) (eq? (macro-step-input-enemy-race input) 'Terran))
           (compute-enemy-bio-light-air-shares-inf fp owm sum)
           (values 0.0 0.0 0.0 0.0 0.0)))
     (define pvt-bio-rbay-exempt?
       (pvt-bio-robo-bay-due-helper?
        race (macro-step-input-enemy-race input) r-bases rdy tot
        en-mar-p en-mau-p en-lg-sh-p en-air-sh-p en-bc-p))
     (when (and (< eff-gw 6) ; pro-data: enforce >= 6 Gateways foundation before opening 2nd independent tech branch
                has-robo?)
       (define (protoss-redundant-tech? req)
         (define rid (ledger-request-id req))
         (and (memq (ledger-request-action-kind req) '(build morph-bldg))
              (not (upgrade-bay-or-prereq-exempt? rid))
              (not (and pvt-bio-rbay-exempt? (eq? rid 'robotics-bay))) ; physics: W67-P0-2 never prune PvT Bio RoboticsBay even if TemplarArchive exists (#5189377)
              (or (and (not pvt-tank-sg-exempt?) (memq rid '(stargate fleet-beacon))) ; physics: W63-P0-2 never prune PvT anti-Tank Stargate/FleetBeacon (#5187702)
                  (and has-rbay? (memq rid '(templar-archive dark-shrine))))))
       (define rev-orders (reverse (resource-ledger-committed-orders ledger)))
       (define kept-orders
         (for/fold ([acc '()]) ([rq (in-list rev-orders)])
           (cond
             [(protoss-redundant-tech? rq)
              (refund-ledger-pruned-build! ledger rq)
              acc]
             [else (cons rq acc)])))
       (set-resource-ledger-committed-orders! ledger kept-orders)
       (define kept-rs
         (filter (lambda (rv) (not (protoss-redundant-tech? (ledger-reservation-req rv))))
                 (resource-ledger-reservations ledger)))
       (when (< (length kept-rs) (length (resource-ledger-reservations ledger)))
         (rebuild-ledger-reservations! ledger kept-rs)))]

    [(and (eq? race 'Zerg)
          (>= sec 240.0) ; pro-data: >= 4:00 midgame tech-concurrency discipline window
          (<= sec 540.0) ; pro-data: <= 9:00 midgame tech-concurrency discipline window
          (or (< ally-sup 45.0) ; pro-data: < 45.0 standing combat supply below Zerg midgame parity
              (and (> enemy-p50-val 0.0)
                   (< ally-val (* 0.75 enemy-p50-val))))) ; governor-param: < 0.75x enemy army value parity
     (define urgent-spire? (zerg-enemy-needs-urgent-spire? input fp owm sum))
     (define urgent-hydra? enemy-air-threat?)
     (define en-cal-zp (owm-calibrated-unit-counts owm))
     (define en-kn-u-zp (if sum (opponent-world-summary-known-unit-counts sum) (hasheq)))
     (define (en-u-zp s)
       (max (ht-fl en-cal-zp s 0.0)
            (exact->inexact (ht-int en-kn-u-zp s 0))
            (if (frame-perception? fp) (exact->inexact (fp-enemy-count fp s)) 0.0)))
     (define en-rax-zp (owm-or-fp-enemy-count owm fp 'barracks))
     (define zvt-bio-lurker-exempt?
       (zvt-multi-rax-bio-pressure?
        race (macro-step-input-enemy-race input)
        en-rax-zp (en-u-zp 'marine) (en-u-zp 'marauder)
        enemy-p50-val (* enemy-p50-val (owm-signals-enemy-air-share owm))))
     (define zvz-accel-rw-exempt?
       (and (eq? (macro-step-input-enemy-race input) 'Zerg)
            (or (>= (max (macro-step-input-gas input) (resource-ledger-avail-gas ledger)) ZVZ-ACCEL-TECH-GAS-MIN)
                (and (>= frame-p ZVZ-ACCEL-RW-FRAME)
                     (>= (count-equivalent-structures tot 'hatchery) 2))))) ; pro-data: W64-P0-3 never prune ZvZ RoachWarren past 3:45 on >=2b or >=200G
     (define (zerg-exempt-aa-tech? sym)
       (or (upgrade-bay-or-prereq-exempt? sym)
           (and (eq? sym 'roach-warren) zvz-accel-rw-exempt?)
           (and (eq? sym 'spire) urgent-spire?)
           (and (eq? sym 'hydralisk-den) (or urgent-hydra? zvt-bio-lurker-exempt?))
           (and (memq sym '(lurker-den lurker-den-mp))
                zvt-bio-lurker-exempt?
                (or (>= en-rax-zp ZVT-MULTI-RAX-BIO-MIN-RAX) ; pro-data: >= 6 Rax multi-Rax Bio immediately exempts LurkerDen
                    (>= fielded-hydras 4))))) ; pro-data: >= 4 fielded Hydralisks exempts Bio-heavy LurkerDen
     (define have-rw? (> (count-equivalent-structures tot 'roach-warren) 0))
     (define have-bn? (> (count-equivalent-structures tot 'baneling-nest) 0))
     (define have-hd? (> (count-equivalent-structures tot 'hydralisk-den) 0))
     (define have-ld? (> (count-equivalent-structures tot 'lurker-den) 0))
     (define have-ip? (> (count-equivalent-structures tot 'infestation-pit) 0))
     (define existing-zerg-tech-branches
       (+ (if have-rw? 1 0) (if have-bn? 1 0) (if have-hd? 1 0) (if have-ld? 1 0) (if have-ip? 1 0)))
     (define fielded-roach-rav
       (+ (count-equivalent-units units 'roach) (count-equivalent-units units 'ravager)))
     (define fielded-banes (count-equivalent-units units 'baneling))
     (define fielded-hydras (count-equivalent-units units 'hydralisk))
     (define fielded-t2-army
       (+ fielded-roach-rav fielded-banes fielded-hydras (count-equivalent-units units 'lurker)))
     (define existing-inprog-zerg-tech
       (for/sum ([ts (in-list ZERG-MIDGAME-TECH-BLDG-SYMS)])
         (max 0 (- (count-equivalent-structures tot ts) (count-equivalent-structures rdy ts)))))
     (define (zerg-tech-keep-rank sym)
       (case sym
         [(spire)                   1]
         [(lurker-den lurker-den-mp) 2]
         [(hydralisk-den)           3]
         [(baneling-nest)           4]
         [(roach-warren)            5]
         [(infestation-pit)         6]
         [(ultralisk-cavern)        7]
         [else                      8]))
     (define (zerg-redundant-branch? sym)
       (cond
         [(zerg-exempt-aa-tech? sym) #f]
         [(>= sec 450.0) #f] ; pro-data: redundant-branch block applies pre-7:30 (450s); 7:30..9:00 enforces <=1 in-progress tech
         [(and (memq sym '(infestation-pit ultralisk-cavern))
               (not (eq? posture 'anti-turtle)))
          (not enemy-air-threat?)] ; pro-data: no Infestation Pit / Ultra Cavern before 7:30 while below parity & 0 air threat
         [(memq sym '(lurker-den lurker-den-mp))
          (or (< fielded-hydras 4) ; pro-data: field >= 4 Hydralisks before adding Lurker Den pre-7:30
              (and (>= existing-zerg-tech-branches 3) ; pro-data: >= 3 simultaneous tech branches requires >= 6 Hydras
                   (< fielded-hydras 6)))]
         [(eq? sym 'baneling-nest)
          (or (and have-rw? (< fielded-roach-rav 6))
              (>= existing-zerg-tech-branches 2))] ; pro-data: avoid simultaneous RoachWarren + BanelingNest before 7:30 when army is empty
         [(eq? sym 'roach-warren)
          (or (and have-bn? (< fielded-banes 6))
              (>= existing-zerg-tech-branches 2))] ; pro-data: avoid simultaneous BanelingNest + RoachWarren before 7:30 when army is empty
         [(eq? sym 'hydralisk-den)
          (and have-rw?
               have-bn?
               (< (+ fielded-roach-rav fielded-banes) 8))] ; pro-data: field existing Roach/Bane army before 3rd tech branch pre-7:30
         [else #f]))
     (define (is-non-exempt-ztech-req? rq)
       (define rid (ledger-request-id rq))
       (and (memq (ledger-request-action-kind rq) '(build morph-bldg))
            (memq rid ZERG-MIDGAME-TECH-BLDG-SYMS)
            (not (zerg-exempt-aa-tech? rid))))
     (define rev-orders (reverse (resource-ledger-committed-orders ledger)))
     (define eligible-order-ztechs
       (filter (lambda (rq)
                 (and (is-non-exempt-ztech-req? rq)
                      (not (zerg-redundant-branch? (ledger-request-id rq)))))
               rev-orders))
     (define chosen-order-ztech
       (and (= existing-inprog-zerg-tech 0) ; governor-param: max 1 in-progress Zerg tech structure during 4:00-9:00 below parity
            (pair? eligible-order-ztechs)
            (car (sort eligible-order-ztechs < #:key (lambda (rq) (zerg-tech-keep-rank (ledger-request-id rq)))))))
     (define kept-orders
       (for/fold ([acc '()]) ([rq (in-list rev-orders)])
         (cond
           [(and (is-non-exempt-ztech-req? rq)
                 (not (eq? rq chosen-order-ztech)))
            (refund-ledger-pruned-build! ledger rq)
            acc]
           [else (cons rq acc)])))
     (set-resource-ledger-committed-orders! ledger kept-orders)
     (define inprog-after-orders
       (+ existing-inprog-zerg-tech (if chosen-order-ztech 1 0)))
     (define cur-resvs (resource-ledger-reservations ledger))
     (define eligible-resv-ztechs
       (filter (lambda (rv)
                 (define rq (ledger-reservation-req rv))
                 (and (is-non-exempt-ztech-req? rq)
                      (not (zerg-redundant-branch? (ledger-request-id rq)))))
               cur-resvs))
     (define chosen-resv-ztech
       (and (= inprog-after-orders 0)
            (pair? eligible-resv-ztechs)
            (car (sort eligible-resv-ztechs < #:key (lambda (rv) (zerg-tech-keep-rank (ledger-request-id (ledger-reservation-req rv))))))))
     (define kept-rs-ordered
       (filter (lambda (rv)
                 (define rq (ledger-reservation-req rv))
                 (or (not (is-non-exempt-ztech-req? rq))
                     (eq? rv chosen-resv-ztech)))
               cur-resvs))
     (when (< (length kept-rs-ordered) (length cur-resvs))
       (rebuild-ledger-reservations! ledger kept-rs-ordered))]

    [(and (eq? race 'Terran)
          (< sec 362.0) ; pro-data: < 6:02 (362s) preserves 6:00 3-base standing army benchmark before 2nd EBay / Armory
          (< ally-sup 28.0) ; pro-data: < 28.0 standing combat supply trains army before 275M/100G extra upgrade bays
          (not enemy-air-threat?))
     (define have-ebay1? (>= (count-equivalent-structures tot 'engineering-bay) 1))
     (define (terran-premature-pre6m-bay? rq)
       (define rid (ledger-request-id rq))
       (and (eq? (ledger-request-action-kind rq) 'build)
            (or (eq? rid 'armory)
                (and (eq? rid 'engineering-bay) have-ebay1?))))
     (define rev-orders-t (reverse (resource-ledger-committed-orders ledger)))
     (define kept-orders-t
       (for/fold ([acc '()]) ([rq (in-list rev-orders-t)])
         (cond
           [(terran-premature-pre6m-bay? rq)
            (refund-ledger-pruned-build! ledger rq)
            acc]
           [else (cons rq acc)])))
     (set-resource-ledger-committed-orders! ledger kept-orders-t)
     (define cur-resvs-t (resource-ledger-reservations ledger))
     (define kept-rs-t
       (filter (lambda (rv) (not (terran-premature-pre6m-bay? (ledger-reservation-req rv))))
               cur-resvs-t))
     (when (< (length kept-rs-t) (length cur-resvs-t))
       (rebuild-ledger-reservations! ledger kept-rs-t))]
    [else (void)]))

(define (enemy-confirmed-cloak-threat-inf? fp owm sum)
  (define cal-u (owm-calibrated-unit-counts owm))
  (define kn-u (if sum (opponent-world-summary-known-unit-counts sum) (hasheq)))
  (define kn-b (if sum (opponent-world-summary-known-bldg-counts sum) (hasheq)))
  (define (en-u s)
    (max (ht-fl cal-u s 0.0)
         (ht-fl kn-u s 0.0)
         (if (frame-perception? fp) (exact->inexact (fp-enemy-count fp s)) 0.0)))
  (define (en-b s)
    (max (ht-int kn-b s 0)
         (if (frame-perception? fp) (fp-enemy-count fp s) 0)))
  (or (and (frame-perception? fp) (pair? (frame-perception-enemy-cloaked-or-burrowed fp)))
      (for/or ([s (in-list '(dark-templar banshee ghost lurker lurker-mp lurker-burrowed
                             lurker-mp-burrowed widow-mine widow-mine-burrowed))])
        (>= (en-u s) 1.0)) ; physics: >= 1 confirmed enemy cloaked/burrowed unit
      (for/or ([bs (in-list '(dark-shrine ghost-academy lurker-den lurker-den-mp))])
        (> (en-b bs) 0))))

;; W64-P0-3 (#5190052): Throttle Protoss active non-Gateway tech structures to <= 2 before 6:30
;; (8736f) whenever live Protoss combat army supply < 24.0 (single emergency exception ONLY for
;; an urgent detector Robo or anti-air Stargate when confirmed Cloak/Air threat exists).
(define (prune-protoss-early-tech-throttle! ledger input fp owm sum tot race frame ally-sup)
  (when (and (eq? race 'Protoss)
             (< frame PROTOSS-EARLY-TECH-THROTTLE-FRAME)
             (< ally-sup PROTOSS-EARLY-TECH-MIN-ARMY-SUP))
    (define confirmed-cloak? (enemy-confirmed-cloak-threat-inf? fp owm sum))
    (define confirmed-air? (enemy-confirmed-air-combat-or-tech? input fp owm sum))
    (define (prune-req? rq extra-kept)
      (and (memq (ledger-request-action-kind rq) '(build morph-bldg))
           (protoss-early-tech-throttled? race frame ally-sup tot (ledger-request-id rq)
                                          #:confirmed-cloak-threat? confirmed-cloak?
                                          #:confirmed-air-threat? confirmed-air?
                                          #:extra-active extra-kept
                                          #:avail-min (max (macro-step-input-minerals input)
                                                           (resource-ledger-avail-min ledger)))))
    (define (counts-tech? rq)
      (and (memq (ledger-request-action-kind rq) '(build morph-bldg))
           (protoss-non-gw-tech-bldg? (ledger-request-id rq))))
    (define rev-orders (reverse (resource-ledger-committed-orders ledger)))
    (define-values (kept-orders extra-after-orders)
      (for/fold ([acc '()] [ek 0]) ([rq (in-list rev-orders)])
        (cond
          [(prune-req? rq ek)
           (refund-ledger-pruned-build! ledger rq)
           (values acc ek)]
          [else
           (values (cons rq acc)
                   (if (counts-tech? rq) (+ ek (max 1 (ledger-request-count rq))) ek))])))
    (when (< (length kept-orders) (length rev-orders))
      (set-resource-ledger-committed-orders! ledger kept-orders))
    (define cur-resvs (resource-ledger-reservations ledger))
    (define-values (kept-rs-rev _ek2)
      (for/fold ([acc '()] [ek extra-after-orders]) ([rv (in-list cur-resvs)])
        (define rq (ledger-reservation-req rv))
        (cond
          [(prune-req? rq ek) (values acc ek)]
          [else
           (values (cons rv acc)
                   (if (counts-tech? rq) (+ ek (max 1 (ledger-request-count rq))) ek))])))
    (define kept-rs (reverse kept-rs-rev))
    (when (< (length kept-rs) (length cur-resvs))
      (rebuild-ledger-reservations! ledger kept-rs))))

;; W64-P0-3 (#5188714): Prevent Zerg from spamming >= 4 extra tech structures on < 3 Hatcheries
;; before starting its 3rd Hatchery in macro/post-pressure states (exempting urgent AA/detection).
(define (prune-zerg-pre3rd-tech-cap! ledger input fp owm sum tot race t-bases posture)
  (when (and (eq? race 'Zerg)
             (< t-bases 3) ; pro-data: pre-3rd Hatchery extra Zerg tech cap window
             (not (memq posture '(defend-worker-rush cheese-commit))))
    (define confirmed-cloak? (enemy-confirmed-cloak-threat-inf? fp owm sum))
    (define confirmed-air? (enemy-confirmed-air-combat-or-tech? input fp owm sum))
    (define urgent-spire? (zerg-enemy-needs-urgent-spire? input fp owm sum))
    (define (prune-req? rq extra-kept)
      (and (memq (ledger-request-action-kind rq) '(build morph-bldg))
           (zerg-pre3rd-tech-throttled? race t-bases posture tot (ledger-request-id rq)
                                        #:urgent-spire? urgent-spire?
                                        #:urgent-hydra? confirmed-air?
                                        #:urgent-lair? (or confirmed-cloak? urgent-spire?)
                                        #:extra-active extra-kept)))
    (define (counts-tech? rq)
      (and (memq (ledger-request-action-kind rq) '(build morph-bldg))
           (zerg-extra-tech-bldg? (ledger-request-id rq))))
    (define rev-orders (reverse (resource-ledger-committed-orders ledger)))
    (define-values (kept-orders extra-after-orders)
      (for/fold ([acc '()] [ek 0]) ([rq (in-list rev-orders)])
        (cond
          [(prune-req? rq ek)
           (refund-ledger-pruned-build! ledger rq)
           (values acc ek)]
          [else
           (values (cons rq acc)
                   (if (counts-tech? rq) (+ ek (max 1 (ledger-request-count rq))) ek))])))
    (when (< (length kept-orders) (length rev-orders))
      (set-resource-ledger-committed-orders! ledger kept-orders))
    (define cur-resvs (resource-ledger-reservations ledger))
    (define-values (kept-rs-rev _ek2)
      (for/fold ([acc '()] [ek extra-after-orders]) ([rv (in-list cur-resvs)])
        (define rq (ledger-reservation-req rv))
        (cond
          [(prune-req? rq ek) (values acc ek)]
          [else
           (values (cons rv acc)
                   (if (counts-tech? rq) (+ ek (max 1 (ledger-request-count rq))) ek))])))
    (define kept-rs (reverse kept-rs-rev))
    (when (< (length kept-rs) (length cur-resvs))
      (rebuild-ledger-reservations! ledger kept-rs))))

;; W60-P0-3C (#5188705): Cap Zerg static `spore-crawler` ahead of 3rd Hatchery (`<= 1` Spore
;; per existing base) and never allow `sav=spore-crawler` escrow to preempt 3rd Hatchery when
;; no active enemy air/cloak raid is threatening Drones at home.
(define (prune-zerg-pre3rd-spore-panic! ledger fp owm sum tot units race r-bases t-bases posture we-plan)
  (when (and (eq? race 'Zerg)
             (< t-bases 3) ; pro-data: pre-3rd Hatchery Spore discipline window
             (not (memq posture '(defend-worker-rush cheese-commit))))
    (define existing-spores (count-equivalent-structures tot 'spore-crawler))
    (define cal-u-sp (if owm (owm-calibrated-unit-counts owm) (hasheq)))
    (define kn-u-sp (if sum (opponent-world-summary-known-unit-counts sum) (hasheq)))
    (define confirmed-cloak-raider-zero-det?
      (and (= existing-spores 0)
           (= (count-equivalent-units units 'overseer) 0)
           (for/or ([cs (in-list '(banshee dark-templar))])
             (>= (max (if (hash? cal-u-sp) (ht-fl cal-u-sp cs 0.0) 0.0)
                      (ht-fl kn-u-sp cs 0.0)
                      (if (frame-perception? fp) (exact->inexact (fp-enemy-count fp cs)) 0.0))
                 1.0)))) ; physics: >= 1 confirmed Banshee/DT with 0 Overseers & 0 Spores requires 1st emergency Spore (#5198871)
    (define active-air-raid-near-home?
      (or confirmed-cloak-raider-zero-det?
          (and (frame-perception? fp)
               (or (pair? (frame-perception-enemy-cloaked-or-burrowed fp))
                   (let ([egrid (frame-perception-enemy-all-grid fp)]
                         [ths (frame-perception-ally-ths fp)])
                     (for/or ([th (in-list ths)]
                              #:when (and (hash? th) (real? (hash-ref th 'x #f)) (real? (hash-ref th 'y #f))))
                       (fp-grid-ormap-within
                        egrid
                        (exact->inexact (hash-ref th 'x))
                        (exact->inexact (hash-ref th 'y))
                        28.0 ; physics: 28.0t air/cloak raider threat radius around allied Hatcheries
                        (lambda (e _d2)
                          (or (and (fp-entry-combat? e) (fp-entry-air? e))
                              (memq (fp-entry-sym e)
                                    '(dark-templar banshee oracle mutalisk liberator liberator-ag
                                                   void-ray phoenix battlecruiser)))))))))))
    (unless active-air-raid-near-home?
      (define exp-resv?
        (ormap (lambda (rv) (eq? (ledger-request-action-kind (ledger-reservation-req rv)) 'expand))
               (resource-ledger-reservations ledger)))
      (define want-3rd-hatch?
        (or exp-resv?
            (and (worker-expand-plan? we-plan)
                 (>= (worker-expand-plan-target-bases we-plan) 3))))
      (define max-new-spores
        (if exp-resv?
            0 ; physics: do not drain minerals into static Spores while 3rd Hatchery is actively saving
            (max 0 (- r-bases existing-spores)))) ; pro-data: <= 1 Spore per existing base before 3rd Hatchery starts
      (define rev-orders (reverse (resource-ledger-committed-orders ledger)))
      (define-values (kept-orders kept-spore-cnt)
        (for/fold ([acc '()] [scnt 0]) ([rq (in-list rev-orders)])
          (cond
            [(eq? (ledger-request-id rq) 'spore-crawler)
             (if (< scnt max-new-spores)
                 (values (cons rq acc) (+ scnt (ledger-request-count rq)))
                 (begin
                   (refund-ledger-pruned-build! ledger rq)
                   (values acc scnt)))]
            [else (values (cons rq acc) scnt)])))
      (set-resource-ledger-committed-orders! ledger kept-orders)
      (when (or (>= (+ existing-spores kept-spore-cnt) r-bases) want-3rd-hatch?)
        (define cur-resvs (resource-ledger-reservations ledger))
        (define kept-rs
          (filter (lambda (rv)
                    (not (eq? (ledger-request-id (ledger-reservation-req rv)) 'spore-crawler)))
                  cur-resvs))
        (when (< (length kept-rs) (length cur-resvs))
          (rebuild-ledger-reservations! ledger kept-rs))))))

;; W61-P0-2B (#5188649): Cap post-6:00 Zerg `spore-crawler` total count at <= 1 per active
;; Hatchery/Lair/Hive unless >= 4 enemy air-harass/flyer/cloak threats are tracked.
(define (prune-zerg-post6m-spore-cap! ledger fp owm sum tot race frame r-bases)
  (when (and (eq? race 'Zerg)
             (>= frame 8064) ; pro-data: >= 6:00 (8064f @ 22.4fps) post-opening Spore Crawler discipline
             (or (ormap (lambda (rq) (eq? (ledger-request-id rq) 'spore-crawler))
                        (resource-ledger-committed-orders ledger))
                 (ormap (lambda (rv) (eq? (ledger-request-id (ledger-reservation-req rv)) 'spore-crawler))
                        (resource-ledger-reservations ledger))))
    (define cal-u (owm-calibrated-unit-counts owm))
    (define kn-u (if sum (opponent-world-summary-known-unit-counts sum) (hasheq)))
    (define threat-cnt
      (for/fold ([tc 0.0])
                ([ts (in-list '(oracle banshee mutalisk void-ray voidray phoenix
                                dark-templar ghost liberator liberator-ag battlecruiser))])
        (+ tc (max (if (hash? cal-u) (ht-fl cal-u ts 0.0) 0.0)
                   (ht-fl kn-u ts 0.0)
                   (if (frame-perception? fp) (exact->inexact (fp-enemy-count fp ts)) 0.0)))))
    (when (< threat-cnt 4.0) ; physics: < 4 tracked air-harass/flyer/cloak threats caps Spores at <= 1/base
      (define existing-spores (count-equivalent-structures tot 'spore-crawler))
      (define cap-spores (max 1 r-bases))
      (define max-new-spores (max 0 (- cap-spores existing-spores)))
      (define rev-orders (reverse (resource-ledger-committed-orders ledger)))
      (define-values (kept-orders kept-spore-cnt)
        (for/fold ([acc '()] [scnt 0]) ([rq (in-list rev-orders)])
          (cond
            [(eq? (ledger-request-id rq) 'spore-crawler)
             (if (< scnt max-new-spores)
                 (values (cons rq acc) (+ scnt (ledger-request-count rq)))
                 (begin
                   (refund-ledger-pruned-build! ledger rq)
                   (values acc scnt)))]
            [else (values (cons rq acc) scnt)])))
      (set-resource-ledger-committed-orders! ledger kept-orders)
      (when (>= (+ existing-spores kept-spore-cnt) cap-spores)
        (define cur-resvs (resource-ledger-reservations ledger))
        (define kept-rs
          (filter (lambda (rv)
                    (not (eq? (ledger-request-id (ledger-reservation-req rv)) 'spore-crawler)))
                  cur-resvs))
        (when (< (length kept-rs) (length cur-resvs))
          (rebuild-ledger-reservations! ledger kept-rs))))))

;; W49-OPEN-3 Endgame Anti-Float Air-Tech Unlock (`#5186446`):
;; In winning-endgame sweep (`elapsed >= 12:00`, `ally-army-sup >= 90`, `0` visible enemies
;; for `>= 45s`, enemy is Terran) with 0 air-to-air/flying combat units, unlock 1 `starport` /
;; `stargate` / `spire` (or its missing prereq) so floated Terran corner buildings are always hunted!
(define (run-endgame-antifloat-air-tech-unlock! ledger input bo-front fp owm rdy tot units r-upgs
                                                race enemy-race frame sec ally-sup reserve-air-hunter-supply?)
  (when (and (eq? enemy-race 'Terran)
             (>= sec 720.0) ; pro-data: >= 12:00 winning-endgame anti-float threshold
             (>= ally-sup 90.0)) ; pro-data: >= 90 standing combat supply confirms winning endgame
    (define zero-vis-now?
      (if (frame-perception? fp)
          (= (spatial-grid-count (frame-perception-enemy-all-grid fp)) 0)
          #t))
    (define track-key (or owm bo-front))
    (define prev-since (and track-key (hash-ref *antifloat-zero-vis-since-table* track-key #f)))
    (define cur-since
      (cond
        [(not zero-vis-now?)
         (when (and track-key prev-since) (hash-remove! *antifloat-zero-vis-since-table* track-key))
         #f]
        [(and prev-since (<= prev-since frame)) prev-since]
        [else
         (when track-key (hash-set! *antifloat-zero-vis-since-table* track-key frame))
         frame]))
    (define anch-af (macro-step-input-anchors-xy input))
    (define explicit-zero-vis-sec
      (if (hash? anch-af)
          (max (ht-fl anch-af 'zero-visible-enemy-sec 0.0)
               (ht-fl anch-af 'no-visible-enemy-sec 0.0))
          0.0))
    (define owm-stale-sec (if owm (owm-enemy-production-staleness-sec owm frame) 0.0))
    (define zero-vis-ge-45s?
      (and zero-vis-now?
           (or reserve-air-hunter-supply?
               (>= explicit-zero-vis-sec 45.0) ; physics: >= 45.0s zero visible enemies triggers anti-float air unlock
               (>= owm-stale-sec 45.0) ; physics: >= 45.0s OWM zero-sighting staleness
               (and cur-since (>= (- frame cur-since) 1008))))) ; physics: >= 45.0s (1008f @ 22.4fps) tracked zero visibility
    (define have-aa-flyer-cnt
      (for/sum ([u (in-list AIR-COMBAT-UNIT-SYMS-INF)])
        (count-equivalent-units units u)))
    (when (and zero-vis-ge-45s? (= have-aa-flyer-cnt 0))
      (define air-bldg
        (case race
          [(Terran)  'starport]
          [(Protoss) 'stargate]
          [else      'spire]))
      (define air-prereq
        (case race
          [(Terran)  'factory]
          [(Protoss) 'cybernetics-core]
          [else      'lair]))
      (define (same-step-cnt sym)
        (+ (for/sum ([r (in-list (ledger-committed-requests ledger))]
                     #:when (eq? (ledger-request-id r) sym))
             (ledger-request-count r))
           (for/sum ([rv (in-list (resource-ledger-reservations ledger))]
                     #:when (eq? (ledger-request-id (ledger-reservation-req rv)) sym))
             (ledger-request-count (ledger-reservation-req rv)))))
      (when (= (+ (count-equivalent-structures tot air-bldg) (same-step-cnt air-bldg)) 0)
        (define target-sym
          (cond
            [(tech-prereqs-ready? air-bldg rdy units r-upgs) air-bldg]
            [(and (= (+ (count-equivalent-structures tot air-prereq) (same-step-cnt air-prereq)) 0)
                  (tech-prereqs-ready? air-prereq rdy units r-upgs))
             air-prereq]
            [else #f]))
        (when target-sym
          (define anode (lookup-sc2-tech-node target-sym))
          (when anode
            (define aslot (resolve-producer-slot-for-node ledger target-sym))
            (define areq
              (ledger-request target-sym
                              'infra
                              'T1-core
                              (tech-node-action-kind anode)
                              (sc2-tech-node-min-cost anode)
                              (sc2-tech-node-gas-cost anode)
                              0
                              aslot
                              (if (eq? aslot 'worker) 0.0 (tech-node-slot-duration-sec anode))
                              1
                              #f
                              'endgame-antifloat-air-tech))
            (unless (ledger-try-commit! ledger areq)
              (ledger-reserve! ledger areq))))))))

;; Both fast Pool defenses that opened Zealot started the second Gateway
;; while the first was building. Leave enough for that Zealot at completion.
;; Do not count future income during a breach.
(define (can-add-wall-gateway? ledger input fp)
  (define anchors (macro-step-input-anchors-xy input))
  (define natural (and (hash? anchors) (hash-ref anchors 'natural #f)))
  (define etas (macro-step-input-in-progress-etas-sec input))
  (define eta (and (hash? etas) (hash-ref etas 'gateway #f)))
  (and (frame-perception? fp) (pair? natural) (real? (car natural)) (real? (cdr natural))
       (real? eta) (< 0.0 eta +inf.0)
       (fp-grid-ormap-within
        (frame-perception-ally-all-grid fp) (car natural) (cdr natural)
        PVZ-WALL-RADIUS
        (lambda (e _d2)
          (and (eq? (fp-entry-sym e) 'gateway)
               (let ([b (fp-entry-unit e)])
                 (and (not (hash-ref b 'in-transit? #f))
                      (< 0.0 (hash-ref b 'build-progress 0.0) SC2-BUILD-COMPLETE-PROGRESS)))))
        #:include-bldgs? #t)
       (>= (+ (resource-ledger-avail-min ledger)
              (if (fp-enemy-near-th-26? fp) 0.0
                  (* eta (resource-ledger-m-rate-sec ledger))))
           (+ INFRA-RUSH-DEFENSE-2ND-MIN
              (sc2-tech-node-min-cost (lookup-sc2-tech-node 'zealot))))))

(define (run-infra-scaler! ledger input bo-front we-plan comp-mix
                           #:reserve-air-hunter-supply? [reserve-air-hunter-supply? #f]
                           #:allow-backbone-reserve? [allow-backbone-reserve? #t])
  (define race (macro-step-input-race input))
  (define enemy-race (macro-step-input-enemy-race input))
  (define frame (macro-step-input-frame input))
  (define sec (/ (exact->inexact frame) SC2-FASTER-FPS))
  (define rdy (macro-step-input-ready-bldg-counts input))
  (define tot (perception-aware-total-bldgs input))
  (define units (macro-step-input-unit-counts input))
  (define r-upgs (macro-step-input-researched-upgrades input))
  (define p-upgs (macro-step-input-pending-upgrades input))

  (define posture (worker-expand-plan-posture we-plan))
  (define s-safe (worker-expand-plan-army-safety-floor we-plan))
  (define ally-sup (worker-expand-plan-ally-army-supply we-plan))
  (define handoff-active?
    (or (not (bo-front-result? bo-front))
        (bo-front-result-handoff-active? bo-front)))

  (define workers
    (max (+ (macro-step-input-mineral-harvesters input)
            (macro-step-input-gas-harvesters input))
         (count-equivalent-units units (race-worker-sym race))))
  (define fp (macro-step-input-perception input))
  (define dedup-tot
    (dedup-in-progress-th-morph-bldgs rdy tot fp (macro-step-input-in-progress-etas-sec input)))
  (define r-bases
    (max 1
         (case race
           [(Zerg)    (count-equivalent-structures rdy 'hatchery)]
           [(Protoss) (count-equivalent-structures rdy 'nexus)]
           [else      (count-equivalent-structures rdy 'command-center)])))
  (define t-bases
    (max r-bases
         (case race
           [(Zerg)    (count-equivalent-structures dedup-tot 'hatchery)]
           [(Protoss) (count-equivalent-structures dedup-tot 'nexus)]
           [else      (count-equivalent-structures dedup-tot 'command-center)])))

  ;; 1. Multi-Facility Rush Defense Scaling (Law D):
  ;; Under `'defend-rush`, scale primary defensive production (`barracks`/`gateway`) at `>= 150M`
  ;; up to `clamp(believed_enemy_prod - 1, 2, 4)` so 2-base 7-Rax Reaper & 3-Rax Marauder floods
  ;; never overwhelm a lone 1-Gate / 1-Rax defender!
  (define owm (macro-step-input-owm input))
  (define sum
    (cond
      [(opponent-world-summary? owm) owm]
      [(opponent-world-model? owm) (opponent-world-model-last-summary owm)]
      [else #f]))
  (define sig (if (owm-control-signals? owm) owm (owm-build-control-signals owm)))
  (define fp-enemy-prod
    (if (and (frame-perception? fp) (threat-summary? (frame-perception-threat-summary fp)))
        (threat-summary-enemy-prod-bldg-cnt (frame-perception-threat-summary fp))
        0))
  (define believed-enemy-prod
    (max fp-enemy-prod
         (owm-control-signals-production-facility-count sig)
         (if sum (opponent-world-summary-production-facility-count sum) 0)))
  (define-values (proxy-gw-discount home-gw-hint-xy)
    (protoss-unescorted-proxy-gw-discount input fp (count-equivalent-structures tot 'gateway) posture))
  (define-values (enemy-p50-val-inf ally-val-inf)
    (compute-midgame-enemy-and-ally-val input fp owm sum sig units ally-sup frame race enemy-race))
  (define enemy-air-combat-or-tech-inf?
    (enemy-confirmed-air-combat-or-tech? input fp owm sum))
  (define enemy-confirmed-cloak-inf?
    (enemy-confirmed-cloak-threat-inf? fp owm sum))
  (define protoss-midgame-below-parity?
    (and (eq? race 'Protoss)
         (>= r-bases 2)
         (<= r-bases 3) ; pro-data: 2-3 base midgame production foundation window
         (>= sec 240.0) ; pro-data: >= 4:00 midgame tech-concurrency discipline window
         (<= sec 540.0) ; pro-data: <= 9:00 midgame tech-concurrency discipline window
         (not enemy-air-combat-or-tech-inf?)
         (or (< ally-sup 42.0) ; pro-data: < 42.0 standing combat supply below parity
             (and (> enemy-p50-val-inf 0.0)
                  (< ally-val-inf (* 0.75 enemy-p50-val-inf)))))) ; governor-param: < 0.75x enemy army value parity
  ;; 0a. W49-OPEN-2 Midgame (4:00-9:00) Tech-Branch Concurrency Throttle (Protoss & Zerg)
  (prune-midgame-tech-bloat! ledger input fp owm sum sig rdy tot units
                             race r-bases sec ally-sup ally-val-inf enemy-p50-val-inf
                             posture proxy-gw-discount)
  ;; 0a1. W64-P0-3 Protoss Early (< 6:30, < 24 army sup) Non-Gateway Tech Throttle & Zerg Pre-3rd Extra Tech Cap
  (prune-protoss-early-tech-throttle! ledger input fp owm sum tot race frame ally-sup)
  (prune-zerg-pre3rd-tech-cap! ledger input fp owm sum tot race t-bases posture)
  ;; 0a1b. W65-P0-2 3-Rax Mass Reaper Greed Pruner (Terran Starport/Viking/Medivac/Reaper/non-Cyclone FactoryTechLab;
  ;;       Protoss greedy Stargate/Nexus while unstabilized under >= 3 early Reapers)
  (define en-cal-u-inf (if owm (owm-calibrated-unit-counts owm) (hasheq)))
  (define en-known-u
    (if sum (opponent-world-summary-known-unit-counts sum) (hasheq)))
  (define en-known-b-inf
    (if sum (opponent-world-summary-known-bldg-counts sum) (hasheq)))
  (define (en-u-inf-cnt sym)
    (max (ht-int en-cal-u-inf sym 0)
         (ht-int en-known-u sym 0)
         (if (frame-perception? fp) (fp-enemy-count fp sym) 0)))
  (define (en-b-inf-cnt sym)
    (max (ht-int en-known-b-inf sym 0)
         (if (frame-perception? fp) (fp-enemy-count fp sym) 0)))
  (define en-reaper-cnt-inf
    (max (en-u-inf-cnt 'reaper)
         (owm-recent-unit-peak-count owm 'reaper)))
  (define en-marauder-cnt-inf (en-u-inf-cnt 'marauder))
  (define en-rax-cnt-inf (owm-or-fp-enemy-count owm fp 'barracks))
  (define en-rax-tl-cnt-inf (owm-or-fp-enemy-count owm fp 'barracks-techlab))
  (define en-rax-rx-cnt-inf (en-b-inf-cnt 'barracks-reactor))
  (define terran-reaper-rush-inf?
    (and (not (eq? posture 'cheese-commit))
         (terran-defer-starport-vs-reaper-rush?
          race frame units en-reaper-cnt-inf en-rax-cnt-inf
          en-rax-tl-cnt-inf en-rax-rx-cnt-inf en-marauder-cnt-inf)))
  (define protoss-reaper-rush-inf?
    (protoss-early-reaper-rush-active?
     race frame units en-reaper-cnt-inf en-rax-cnt-inf
     en-rax-tl-cnt-inf en-rax-rx-cnt-inf en-marauder-cnt-inf))
  (when (or terran-reaper-rush-inf? protoss-reaper-rush-inf?)
    (define (reaper-greed-req? rq)
      (define rid (ledger-request-id rq))
      (define rkind (ledger-request-action-kind rq))
      (or (and terran-reaper-rush-inf?
               (or (memq rid '(starport starport-techlab starport-reactor
                               viking-fighter viking medivac banshee liberator raven reaper))
                   (and (eq? rid 'factory-techlab)
                        (not (eq? (ledger-request-reason rq) 'reaper-cyclone-techlab)))))
          (and protoss-reaper-rush-inf?
               (or (and (eq? rkind 'expand) (eq? rid 'nexus) (>= t-bases 1))
                   (and (not enemy-air-combat-or-tech-inf?)
                        (memq rid '(stargate fleet-beacon void-ray phoenix oracle tempest carrier)))))))
    (define rev-orders-rr (reverse (resource-ledger-committed-orders ledger)))
    (define kept-orders-rr
      (for/fold ([acc '()]) ([rq (in-list rev-orders-rr)])
        (cond
          [(reaper-greed-req? rq)
           (refund-ledger-pruned-build! ledger rq)
           acc]
          [else (cons rq acc)])))
    (when (< (length kept-orders-rr) (length rev-orders-rr))
      (set-resource-ledger-committed-orders! ledger kept-orders-rr))
    (define cur-resvs-rr (resource-ledger-reservations ledger))
    (define kept-rs-rr
      (filter (lambda (rv) (not (reaper-greed-req? (ledger-reservation-req rv)))) cur-resvs-rr))
    (when (< (length kept-rs-rr) (length cur-resvs-rr))
      (rebuild-ledger-reservations! ledger kept-rs-rr)))
  ;; 0a2. W60-P0-3C (#5188705) & W61-P0-2B (#5188649): Zerg SporeCrawler Panic & Post-6m Cap Pruners
  (prune-zerg-pre3rd-spore-panic! ledger fp owm sum tot units race r-bases t-bases posture we-plan)
  (prune-zerg-post6m-spore-cap! ledger fp owm sum tot race frame r-bases)
  ;; 0b. W49-OPEN-3 Winning-Endgame Anti-Float Air-Tech Unlock vs Terran
  (run-endgame-antifloat-air-tech-unlock! ledger input bo-front fp owm rdy tot units r-upgs
                                          race enemy-race frame sec ally-sup reserve-air-hunter-supply?)
  (define early-tvp-3gate-chargelot-rush?
    (detect-early-tvp-3gate-chargelot-rush? input))
  ;; W63-P0-2 (#5190006): Defer greedy 3rd CC during early TvP 3-Gate Chargelot rush until
  ;; Terran meets defensive Barracks (>= 3), Factory (>= 1), and Bunker (>= 1) floor.
  (when (and early-tvp-3gate-chargelot-rush?
             (not (eq? posture 'defend-worker-rush))
             (>= t-bases 2) ; pro-data: never block Natural 2nd CC; defer greedy 3rd+ CC only
             (not (and (>= (count-equivalent-structures tot 'barracks) 3) ; pro-data: >= 3 Barracks Bio backbone
                       (>= (count-equivalent-structures tot 'factory) 1) ; pro-data: >= 1 Factory for Widow Mines
                       (>= (count-equivalent-structures tot 'bunker) 1)))) ; physics: >= 1 front Bunker anchors Natural choke
    (define rev-orders-cc (reverse (resource-ledger-committed-orders ledger)))
    (define kept-orders-cc
      (for/fold ([acc '()]) ([rq (in-list rev-orders-cc)])
        (cond
          [(and (eq? (ledger-request-id rq) 'command-center)
                (eq? (ledger-request-action-kind rq) 'expand))
           (refund-ledger-pruned-build! ledger rq)
           acc]
          [else (cons rq acc)])))
    (set-resource-ledger-committed-orders! ledger kept-orders-cc)
    (define cur-resvs-cc (resource-ledger-reservations ledger))
    (define kept-rs-cc
      (filter (lambda (rv)
                (define rq (ledger-reservation-req rv))
                (not (and (eq? (ledger-request-id rq) 'command-center)
                          (eq? (ledger-request-action-kind rq) 'expand))))
              cur-resvs-cc))
    (when (< (length kept-rs-cc) (length cur-resvs-cc))
      (rebuild-ledger-reservations! ledger kept-rs-cc)))
  (define early-reaper-or-marauder-rush?
    (or terran-reaper-rush-inf?
        protoss-reaper-rush-inf?
        (and handoff-active?
             (< frame 8064) ; pro-data: W57-P0-3 < 6:00 (8064f @ 22.4fps) early Reaper / Concussive Marauder rush window
             (< ally-sup (max 8.0 s-safe))
             (or (>= en-reaper-cnt-inf 3) ; physics: >= 3 confirmed Reapers (< 6:00) demands 2-3 defensive Gateways/Barracks even on 2 enemy bases
                 (and (< sec 330.0) ; pro-data: < 5:30 early proxy/1-base rush window
                      (or (>= (owm-inferred-proxy-rush-floor owm) 0.78) ; pro-data: >= 0.78 calibrated Reaper/proxy rush floor
                          (and (<= (if sum (opponent-world-summary-confirmed-bases sum) 2) 1)
                               (>= (+ en-reaper-cnt-inf
                                      en-marauder-cnt-inf)
                                   2)))))))) ; pro-data: >= 2 1-base Reapers/Marauders requires 2-3 Gateways/Barracks
  ;; W63-P0-2 (#5189242/#5189677/#5187702): Scale Protoss defend-rush WarpGate target smoothly
  ;; by base/worker economy (~4-5 on 2b, ~7 on 3b >= 48w, ~9 on 4b >= 62w) instead of capping at 5,
  ;; while keeping Skytoss (>= 40% Stargate share) capped at 5 so outer static defense & Stargates stay funded.
  (define pvz-2b-rush-def-gw-target
    (if (and (eq? race 'Protoss)
             (eq? posture 'defend-rush)
             (>= r-bases 2) ; pro-data: >= 2 bases Protoss defend-rush scales WarpGates by base/worker economy
             (or (eq? enemy-race 'Zerg) (>= r-bases 3)) ; pro-data: >= 2b PvZ or >= 3b any matchup scales defensive WarpGates
             (>= workers 28)) ; pro-data: >= 28 Probes funds >= 4 defensive Gateways
        (let* ([sg-share-def
                (for/sum ([u (in-list '(phoenix void-ray oracle tempest carrier))])
                  (ht-fl comp-mix u 0.0))]
               [pro-gw-ref (w69-protoss-target-gateways r-bases workers sec)]
               [base-gw-cap
                (if (or (>= sg-share-def 0.40) ; pro-data: >= 40% Stargate share is Skytoss, keep defensive Gate cap at 5
                        (>= (count-equivalent-structures tot 'stargate) 2) ; pro-data: >= 2 Stargates is active Skytoss transition
                        (>= (+ (count-equivalent-structures tot 'stargate)
                               (count-equivalent-structures tot 'robotics-facility))
                            4)) ; pro-data: >= 4 Stargate+Robo tech facilities caps defensive Gateways at 6
                    (if (>= r-bases 4) 6 5)
                    (cond
                      [(>= r-bases 4) (+ 2 (* 2 r-bases))] ; pro-data: 10 on 4b, 12 on 5b
                      [(= r-bases 3)  8] ; pro-data: 8 defensive WarpGates on 3 bases
                      [else           5]))] ; pro-data: 5 defensive WarpGates on 2 bases
               [econ-gw (inexact->exact (floor (/ (exact->inexact (+ workers 2)) 6.5)))]) ; physics: ~1 defensive WarpGate per 6.5 Probes (4@28w, 5@36w, 8@52w, 10@66w)
          (clamp-int (min pro-gw-ref base-gw-cap econ-gw) 4 (min pro-gw-ref base-gw-cap)))
        0))
  (define terran-2b-rush-def-rax-target
    (if (and (eq? race 'Terran)
             (eq? posture 'defend-rush)
             (>= r-bases 2))
        (cond
          [(and (>= r-bases 3)
                (>= workers 50) ; pro-data: >= 3b & >= 50 SCVs scales to 7 Barracks even under defend-rush
                (>= (resource-ledger-avail-min ledger) 350)) ; physics: >= 350M funds 3-base Barracks 5..7 without starving defenders
           7]
          [(and (>= workers 36) ; pro-data: >= 36 SCVs sustains 3..5 Barracks Bio production
                (>= (resource-ledger-avail-min ledger) 400)) ; physics: >= 400M banked funds Barracks 3..5 without starving defenders
           5]
          [else 0])
        0))
  (define rush-def-target-prod
    (max pvz-2b-rush-def-gw-target
         terran-2b-rush-def-rax-target
         (if early-tvp-3gate-chargelot-rush? 3 0) ; pro-data: W62-P0-2D surge 2nd/3rd Barracks vs early 3-Gate Chargelot all-in (#5189896)
         (clamp-int (sub1 (max (if early-reaper-or-marauder-rush? 4 3) believed-enemy-prod)) 2 4))) ; pro-data: scale 2..4 defensive Gate/Rax vs rush
  (when (and (or (eq? posture 'defend-rush) early-reaper-or-marauder-rush? early-tvp-3gate-chargelot-rush?)
             (memq race '(Terran Protoss)))
    (define prim-sym (if (eq? race 'Terran) 'barracks 'gateway))
    (define prim-disc (if (eq? prim-sym 'gateway) proxy-gw-discount 0))
    (define cur-prim
      (+ (max 0 (- (count-equivalent-structures tot prim-sym) prim-disc))
         (for/sum ([r (in-list (ledger-committed-requests ledger))]
                   #:when (eq? (ledger-request-id r) prim-sym))
           (ledger-request-count r))))
    (define pend-prim
      (max 0 (- cur-prim (max 0 (- (count-equivalent-structures rdy prim-sym) prim-disc)))))
    (define wall-gateway?
      (and (eq? race 'Protoss) (eq? enemy-race 'Zerg)
           (= t-bases 1) (= cur-prim 1) (= pend-prim 1)
           (zero? (count-equivalent-structures tot 'cybernetics-core))
           (not handoff-active?)
           (bo-playbook? (bo-front-result-active-playbook bo-front))
           (eq? (bo-playbook-id (bo-front-result-active-playbook bo-front)) 'PvZ-ANTI-EARLY-POOL)
           (frame-perception? fp)
           (>= (max (fp-enemy-count fp 'zergling)
                    (ht-int en-known-u 'zergling 0))
               4) ; pro-data: early Pool scout threshold
           (can-add-wall-gateway? ledger input fp)))
    (define protoss-cyber-started-or-emergency?
      (or wall-gateway?
          (not (eq? race 'Protoss))
          (> (count-equivalent-structures tot 'cybernetics-core) 0)
          (and (eq? posture 'defend-rush) (< cur-prim 2) (>= (resource-ledger-avail-min ledger) 300)))) ; physics: 150M CyberCore + 150M Gate #2
    (define req-min
      (cond
        [(< cur-prim 2) INFRA-RUSH-DEFENSE-2ND-MIN]
        [(and early-tvp-3gate-chargelot-rush? (< cur-prim 3)) INFRA-RUSH-DEFENSE-2ND-MIN] ; physics: W62-P0-2D immediate 150M 3rd Barracks vs 3-Gate Chargelots
        [(< cur-prim 3) 200] ; physics: >= 200M leaves 50M defender liquidity on 3rd defensive Gate/Rax
        [(and (> pvz-2b-rush-def-gw-target 0) (< cur-prim 5)) 225] ; physics: >= 225M funds 4th-5th defensive Gate without starving Zealot/Stalker
        [(and (> pvz-2b-rush-def-gw-target 5) (< cur-prim pvz-2b-rush-def-gw-target)) 275] ; physics: >= 275M scales 6th..9th defensive Gate on 3-4 bases
        [else           350])) ; physics: >= 350M on 4th defensive Gate/Rax preserves ready Tank/Medivac/Immortal liquidity
    (define max-rush-pend-prim
      (if (and (or (> pvz-2b-rush-def-gw-target 5) (> terran-2b-rush-def-rax-target 5))
               (>= (resource-ledger-avail-min ledger) 550)) ; physics: >= 550M bank on 3-4b defend-rush allows 2 concurrent Gates/Rax
          2
          1))
    (when (and (< cur-prim rush-def-target-prod)
               (<= pend-prim max-rush-pend-prim)
               protoss-cyber-started-or-emergency?
               (tech-prereqs-ready? prim-sym rdy units r-upgs))
      (define pnode (lookup-sc2-tech-node prim-sym))
      (define preq
        (ledger-request prim-sym
                        'infra
                        (if (or (eq? posture 'defend-rush)
                                (and early-tvp-3gate-chargelot-rush? (< cur-prim 2)))
                            'T0-survival
                            'T1-core)
                        'build
                        (sc2-tech-node-min-cost pnode)
                        0
                        0
                        'worker
                        0.0
                        1
                        (and (eq? prim-sym 'gateway) home-gw-hint-xy)
                        (if wall-gateway? 'early-pool-wall-gateway 'rush-defense-2nd-prod)))
      (cond
        [(>= (resource-ledger-avail-min ledger) req-min)
         (ledger-try-commit! ledger preq)]
        [(and early-tvp-3gate-chargelot-rush?
              (= pend-prim 0)
              (<= (length (resource-ledger-reservations ledger)) 1)) ; governor-param: W62-P0-2D reserve 2nd/3rd Barracks ahead of EBay/upgrades
         (ledger-reserve! ledger (struct-copy ledger-request preq [tier 'T1-core]))])))

  ;; 1b. Proactive Front-Choke Static Anchor (`ShieldBattery` / `Bunker`) vs 1-Base All-In:
  ;; When holding >= 2 bases (or on 1 base facing >= 3 1-base enemy production facilities) past 210s
  ;; against an opponent on <= 1 estimated base, anchor the front choke with 1..2 Batteries/Bunkers!
  (define enemy-est-bases-inf
    (cond
      [owm
       (max 1
            (owm-estimated-enemy-bases owm)
            (owm-control-signals-estimated-bases sig)
            (if sum (opponent-world-summary-confirmed-bases sum) 1))]
      [(>= fp-enemy-prod 3) 1] ; pro-data: >= 3 observed enemy facilities with 0 OWM expansion = 1-base all-in
      [else 2])) ; governor-param: default 2-base assumption when OWM is absent
  (define proactive-1base-allin-inf?
    (and (or owm (>= believed-enemy-prod 3))
         (memq race '(Protoss Terran))
         (not (memq posture '(defend-worker-rush cheese-commit)))
         (or (>= r-bases 2) (>= believed-enemy-prod 3)) ; pro-data: 1b defender vs >= 3 1b enemy prod still anchors front
         (<= enemy-est-bases-inf 1) ; pro-data: <= 1 enemy base confirms 1-base all-in pressure
         (>= sec 210.0))) ; pro-data: >= 210s (3:30) past standard natural window confirms 1-base pressure
  (define proactive-tvp-chargelot-bunker?
    (and early-tvp-3gate-chargelot-rush?
         (not (memq posture '(defend-worker-rush cheese-commit)))
         (>= r-bases 2) ; pro-data: >= 2 bases anchors Natural choke with front Bunker vs 3-Gate Chargelots (#5190006)
         (or (>= (+ (count-equivalent-structures tot 'barracks)
                    (for/sum ([r (in-list (ledger-committed-requests ledger))]
                              #:when (eq? (ledger-request-id r) 'barracks))
                      (ledger-request-count r)))
                 2) ; pro-data: secure >= 2 Barracks before spending 100M on front Bunker
             (>= (resource-ledger-avail-min ledger) 250)))) ; physics: >= 250M funds 150M Barracks + 100M Bunker together
  (when (or proactive-1base-allin-inf? proactive-tvp-chargelot-bunker?)
    (define static-sym-inf (race-static-ground-sym race))
    (define same-step-static-inf
      (+ (for/sum ([r (in-list (ledger-committed-requests ledger))]
                   #:when (eq? (ledger-request-id r) static-sym-inf))
           (ledger-request-count r))
         (for/sum ([rv (in-list (resource-ledger-reservations ledger))]
                   #:when (eq? (ledger-request-id (ledger-reservation-req rv)) static-sym-inf))
           (ledger-request-count (ledger-reservation-req rv)))))
    (define have-static-inf (+ (count-equivalent-structures tot static-sym-inf) same-step-static-inf))
    (define target-static-inf
      (if (and proactive-1base-allin-inf?
               (or (>= sec 270.0) ; pro-data: >= 4:30 1-base all-in adds 2nd front Battery/Bunker
                   (>= believed-enemy-prod 3) ; pro-data: >= 3 1-base enemy facilities warrants 2 anchors
                   (eq? posture 'defend-rush)
                   (owm-control-signals-stopped-expanding? sig)
                   (and sum (opponent-world-summary-stopped-expanding? sum))))
          2
          1))
    (define hold-min-for-core-robo-tl-inf?
      (or (and (> (ledger-open-slot-count ledger 'robotics-facility) 0)
               (>= (resource-ledger-avail-gas ledger) 100) ; physics: >= 100G ready for Immortal on open Robo
               (< (resource-ledger-avail-min ledger) 375)) ; physics: 275M Immortal + 100M Battery floor
          (and (> (ledger-open-slot-count ledger 'factory-techlab) 0)
               (>= (resource-ledger-avail-gas ledger) 125) ; physics: >= 125G ready for Siege Tank
               (< (resource-ledger-avail-min ledger) 250)))) ; physics: 150M Siege Tank + 100M Bunker floor
    (when (and (< have-static-inf target-static-inf)
               (not hold-min-for-core-robo-tl-inf?)
               (>= (resource-ledger-avail-min ledger) (if (= have-static-inf 0) 100 200)) ; physics: 100M 1st anchor, 200M 2nd anchor buffer
               (tech-prereqs-ready? static-sym-inf rdy units r-upgs))
      (define snode-inf (lookup-sc2-tech-node static-sym-inf))
      (define anchors-inf (macro-step-input-anchors-xy input))
      (define wall-xy-inf
        (and (hash? anchors-inf)
             (or (hash-ref anchors-inf 'wall #f) (hash-ref anchors-inf 'natural #f))))
      (when snode-inf
        (ledger-try-commit!
         ledger
         (ledger-request static-sym-inf 'infra
                         (if (eq? posture 'defend-rush) 'T0-survival 'T1-core)
                         'build (sc2-tech-node-min-cost snode-inf) 0 0 'worker 0.0 1
                         wall-xy-inf 'proactive-1base-choke-anchor)))))

  ;; 1b2. W65-P0-2 Main Mineral-Line Bunker (Terran) / Shield Battery (Protoss) vs >= 3 early Reapers (< 5:00)
  (when (and (<= frame EARLY-REAPER-RUSH-MAX-FRAME)
             (not (memq posture '(defend-worker-rush cheese-commit)))
             (>= en-reaper-cnt-inf TERRAN-REAPER-BUNKER-MIN-REAPERS)
             (memq race '(Terran Protoss)))
    (define main-anch-rr
      (let ([anc (macro-step-input-anchors-xy input)])
        (and (hash? anc) (or (hash-ref anc 'main #f) (hash-ref anc 'base #f)))))
    (define static-rr-sym (if (eq? race 'Terran) 'bunker 'shield-battery))
    (define already-main-rr?
      (or (> (same-step-sym-count ledger static-rr-sym) 0)
          (if (and (frame-perception? fp)
                   (pair? main-anch-rr) (real? (car main-anch-rr)) (real? (cdr main-anch-rr)))
              (fp-grid-ormap-within
               (frame-perception-ally-all-grid fp)
               (exact->inexact (car main-anch-rr))
               (exact->inexact (cdr main-anch-rr))
               16.0 ; physics: 16.0t Main mineral-line Bunker/Battery radius
               (lambda (e _d2) (eq? (fp-entry-sym e) static-rr-sym))
               #:include-bldgs? #t)
              (> (count-equivalent-structures tot static-rr-sym) 0))))
    (when (and (not already-main-rr?)
               (tech-prereqs-ready? static-rr-sym rdy units r-upgs))
      (define rrnode (lookup-sc2-tech-node static-rr-sym))
      (when rrnode
        (define rrreq
          (ledger-request static-rr-sym 'infra 'T0-survival 'build
                          (sc2-tech-node-min-cost rrnode) 0 0 'worker 0.0 1
                          main-anch-rr
                          (if (eq? race 'Terran) 'reaper-rush-main-bunker 'reaper-rush-main-battery)))
        (define open-t-def-rr?
          (and (eq? race 'Terran)
               (or (> (+ (ledger-open-slot-count ledger 'barracks)
                         (ledger-open-slot-count ledger 'barracks-naked)
                         (ledger-open-slot-count ledger 'barracks-reactor)
                         (ledger-open-slot-count ledger 'factory)
                         (ledger-open-slot-count ledger 'factory-naked))
                      0)
                   (ormap (lambda (r) (memq (ledger-request-id r) '(marine marauder hellion)))
                          (ledger-committed-requests ledger)))))
        (unless (ledger-try-commit! ledger rrreq)
          (unless (and open-t-def-rr? (< (resource-ledger-avail-min ledger) 150)) ; physics: < 150M with open Rax/Fac trains Marine/Hellion before reserving Bunker
            (ledger-reserve! ledger (struct-copy ledger-request rrreq [tier 'T1-core])))))))

  ;; 2. Zerg Queen Scaling on `'townhall-any` (`Q* <= 9` under AA/creep demand)
  (when (and (eq? race 'Zerg)
             (> (count-equivalent-structures rdy 'spawning-pool) 0)
             (> (ledger-open-slot-count ledger 'townhall-any) 0))
    (define en-known-b (if sum (opponent-world-summary-known-bldg-counts sum) (hasheq)))
    (define fp-q (macro-step-input-perception input))
    (define enemy-conf-geysers-q (if sum (opponent-world-summary-confirmed-geysers sum) 0))
    (define enemy-conf-bases-q (if sum (opponent-world-summary-confirmed-bases sum) 2))
    (define enemy-unacc-gas-q
      (max (owm-control-signals-unaccounted-gas sig)
           (if sum (opponent-world-summary-unaccounted-gas sum) 0)))
    (define scouted-zerg-fast-lair-or-spire-q?
      (and (eq? enemy-race 'Zerg)
           (or (> (+ (owm-or-fp-enemy-bldg-cnt owm sum fp-q 'spire)
                     (owm-or-fp-enemy-bldg-cnt owm sum fp-q 'greater-spire)
                     (owm-or-fp-enemy-unit-cnt owm sum fp-q 'mutalisk))
                  0)
               (and (>= enemy-conf-geysers-q 2) ; pro-data: >= 2 Zerg Extractors + fast Lair signals Spire/Muta
                    (<= frame 7392) ; pro-data: <= 5:30 (7392f) fast 2-gas Lair->Spire window
                    (or (> (owm-or-fp-enemy-bldg-cnt owm sum fp-q 'lair) 0)
                        (and (<= enemy-conf-bases-q 1) (>= frame 2688)) ; pro-data: 1-base 2-gas Zerg >= 2:00
                        (and (<= frame 6048) (>= enemy-unacc-gas-q 200))))))) ; physics: >= 200G hidden Vespene
    (define dedicated-air-tech-bays
      (+ (if scouted-zerg-fast-lair-or-spire-q? 1 0)
         (owm-or-fp-enemy-bldg-cnt owm sum fp-q 'stargate)
         (owm-or-fp-enemy-bldg-cnt owm sum fp-q 'fleet-beacon)
         (owm-or-fp-enemy-bldg-cnt owm sum fp-q 'spire)
         (owm-or-fp-enemy-bldg-cnt owm sum fp-q 'fusion-core)
         (owm-or-fp-enemy-bldg-cnt owm sum fp-q 'starport-techlab)))
    (define zerg-aa-queen-boost?
      (or (> dedicated-air-tech-bays 0)
          (and sum (opponent-world-summary-requires-anti-air? sum) (> frame 8176)))) ; pro-data: pre-6:05 boost only on dedicated air tech
    (define pro-q (inexact->exact (round (pro-target-queens-at 'Zerg enemy-race frame))))
    (define formula-q
      (cond
        [(> dedicated-air-tech-bays 0)
         (min 9 (+ r-bases 4))] ; pro-data: up to 9 Queens under scouted dedicated air-weapon tech
        [zerg-aa-queen-boost?
         (min 7 (+ r-bases 3))] ; pro-data: <= 7 Queens vs Medivac/transport support preserves creep ratio
        [else
         (min SC2-MAX-QUEENS-CAP (+ t-bases (min 3 r-bases)))]))
    (define q-star
      (if handoff-active?
          (max formula-q (min SC2-MAX-QUEENS-CAP pro-q))
          (if (and (> dedicated-air-tech-bays 0)
                   (or scouted-zerg-fast-lair-or-spire-q? (>= sec 190.0))) ; pro-data: fast Lair/Spire or >= 3:10 unlocks 4..6 AA Queens
              (min 6 (max 4 (+ r-bases 3))) ; pro-data: 4..6 0-gas anti-air Queens immediately
              (min 3 (max 1 r-bases))))) ; pro-data: pre-handoff 1 Queen per ready Hatchery preserves 6m Drone & 4th-base curve
    (define have-q (count-equivalent-units units 'queen))
    (define ready-mobile-gas-aa?
      (and zerg-aa-queen-boost?
           (> (+ (count-equivalent-structures rdy 'spire)
                 (count-equivalent-structures rdy 'hydralisk-den))
              0)
           (> (ledger-open-slot-count ledger 'larva) 0)
           (>= (resource-ledger-avail-gas ledger) 100))) ; physics: >= 100G + Larva ready for Corruptor/Hydralisk
    (define hold-queen-for-gas-aa?
      (and ready-mobile-gas-aa?
           (>= have-q 6) ; pro-data: secure first 6 0-gas AA/Transfuse Queens before holding minerals for gas AA
           (< (resource-ledger-avail-min ledger)
              (+ 150 (* 150 (min (ledger-open-slot-count ledger 'larva)
                                 (quotient (resource-ledger-avail-gas ledger) 100))))))) ; physics: preserve 150M/Corruptor before extra Queen
    (define anchors-q (macro-step-input-anchors-xy input))
    (define bilat-q (and (hash? anchors-q) (hash-ref anchors-q 'bilateral-attrition #f)))
    (define zerg-war-q?
      (or (eq? posture 'defend-rush)
          (and (hash? bilat-q) (> (ht-fl bilat-q 'own-total-resources-lost 0.0) 0.0))))
    (define core-queen-t1?
      (and (< have-q 6) ; pro-data: first 6 Queens secure inject + creep + early AA defense at T1-core
           (or (>= workers 24) ; pro-data: >= 24w 2-base Drone base supports T1-core Queen scaling
               scouted-zerg-fast-lair-or-spire-q?) ; pro-data: fast Lair/Spire unlocks T1-core AA Queens even post-13/12
           (not hold-queen-for-gas-aa?)
           (or (> dedicated-air-tech-bays 0)
               zerg-aa-queen-boost?
               (and (>= r-bases 3)
                    (>= workers (if zerg-war-q? 38 55)) ; pro-data: >= 38w active war, >= 55w peaceful ZvT/ZvP Queen #5/#6
                    (> frame (if zerg-war-q? 8176 8960)))))) ; pro-data: > 6:05 active war, > 6:40 peaceful 5th/6th Queen
    (define zvz-roach-fast-tech-hold-q?
      (and (eq? enemy-race 'Zerg)
           (= dedicated-air-tech-bays 0)
           (>= have-q 4) ; pro-data: W62-P0-2C >= 4 core inject/creep Queens yield to ZvZ Lair & HydraliskDen vs Roaches (#5189241)
           (or (> (owm-or-fp-enemy-bldg-cnt owm sum fp-q 'roach-warren) 0)
               (>= (+ (owm-or-fp-enemy-unit-cnt owm sum fp-q 'roach)
                      (owm-or-fp-enemy-unit-cnt owm sum fp-q 'ravager))
                   2)) ; physics: >= 2 enemy Roaches/Ravagers or RoachWarren triggers fast Lair/HydraDen ramp
           (or (and (= (count-equivalent-structures tot 'lair) 0)
                    (or (>= workers 38) (>= frame 7392))) ; pro-data: <= 5:30 / >= 38w fast ZvZ Lair
               (and (> (count-equivalent-structures rdy 'lair) 0)
                    (= (count-equivalent-structures tot 'hydralisk-den) 0)
                    (or (>= workers 42) (>= frame 8736)))) ; pro-data: <= 6:30 / >= 42w fast ZvZ HydraliskDen
           (< (resource-ledger-avail-min ledger) 300))) ; physics: < 300M preserves 150M Lair/HydraDen minerals ahead of 5th+ Queen
    (define larva-abundant-low-min?
      (or hold-queen-for-gas-aa?
          zvz-roach-fast-tech-hold-q?
          (and (not core-queen-t1?)
               (>= have-q 4) ; pro-data: >= 4 core inject/creep Queens already active
               (>= (ledger-open-slot-count ledger 'larva) 8) ; physics: >= 8 open Larvae waiting for minerals
               (< (resource-ledger-avail-min ledger)
                  (* 75 (ledger-open-slot-count ledger 'larva)))))) ; physics: 75M/Larva Roach-equivalent morph budget first
    (define queen-hive-siege-reserve?
      (and (> (count-equivalent-structures rdy 'hive) 0)
           (or (> (count-equivalent-structures tot 'greater-spire) 0)
               (enemy-capital-or-heavy-air-input? input)
               (>= (owm-control-signals-enemy-siege-or-turtle-count sig) 2) ; pro-data: >= 2 siege/turtle structures
               (and sum (>= (opponent-world-summary-enemy-siege-or-turtle-count sum) 2)))
           (or (< (count-equivalent-units units 'viper) 2) ; physics: < 2 Vipers needs 3-supply Viper headroom
               (< (count-equivalent-units units 'brood-lord) 4)))) ; physics: < 4 Brood Lords needs +2-supply morph headroom
    (define queen-splash-headroom-reserve?
      (and (>= have-q 4) ; pro-data: >= 4 core inject/creep Queens already active
           (>= workers 56) ; pro-data: >= 56w saturated 3.5-4 base Zerg respects high-tech splash supply headroom
           (for/or ([ts (in-list '(hive infestation-pit lurker-den greater-spire ultralisk-cavern))])
             (> (count-equivalent-structures rdy ts) 0))))
    (define queen-sup-reserve
      (cond
        [queen-hive-siege-reserve? 10] ; physics: 190/200 ground cap reserves 10 supply for Vipers & BroodLord morphs
        [(or reserve-air-hunter-supply? queen-splash-headroom-reserve?) 8] ; sc2-constant: 192/200 ground cap reserves 8 supply for air hunters / Hive splash
        [else 0]))
    (define queen-ground-cap-rem
      (if (<= queen-sup-reserve 0)
          (resource-ledger-avail-supply ledger)
          (max 0
               (- (- SC2-MAX-SUPPLY queen-sup-reserve)
                  (+ (inexact->exact (ceiling (macro-step-input-supply-used input)))
                     (for/sum ([rq (in-list (ledger-committed-requests ledger))])
                       (ledger-request-supply-cost rq)))))))
    (when (and (< have-q q-star)
               (not larva-abundant-low-min?)
               (>= queen-ground-cap-rem 2)) ; physics: Queen costs 2 ground supply
      (define qnode (lookup-sc2-tech-node 'queen))
      (define max-q-sup (quotient queen-ground-cap-rem (max 1 (sc2-tech-node-supply-cost qnode))))
      (define q-batch
        (if core-queen-t1?
            (max 1 (min 2 max-q-sup (- q-star have-q) (ledger-open-slot-count ledger 'townhall-any))) ; pro-data: dual-Hatch AA Queen surge
            1))
      (define qreq
        (ledger-request 'queen
                        'infra
                        (if core-queen-t1? 'T1-core 'T2-macro)
                        'train
                        (sc2-tech-node-min-cost qnode)
                        0
                        (sc2-tech-node-supply-cost qnode)
                        'townhall-any
                        (tech-node-slot-duration-sec qnode)
                        q-batch
                        #f
                        'zerg-queen-target))
      (unless (ledger-try-commit! ledger qreq)
        (when (> q-batch 1)
          (ledger-try-commit! ledger (struct-copy ledger-request qreq [count 1]))))))

  ;; 3. Steady-State Production Facility Throughput Scaling (`N*_F`) driven by Dual Mineral & Vespene
  ;;    Flow-to-Drain Stoichiometry (`#5175427` 9-Fac/9-Starport & `#5175397` 4-Robo fix!):
  ;;    `N*_f <= min(MineralFlowCap_f, VespeneFlowCap_f)`. Mineral bank flush ONLY increases
  ;;    `MineralFlowCap_f` and NEVER inflates `VespeneFlowCap_f`!
  (define goals (worker-expand-plan-goals we-plan))
  (define g-infra
    (if (goal-activations? goals) (goal-activations-infra goals) 0.50)) ; governor-param: default 0.50 infra activation
  (define r-m (resource-ledger-m-rate-sec ledger))
  (define r-g (resource-ledger-g-rate-sec ledger))
  (define avail-m (exact->inexact (resource-ledger-avail-min ledger)))
  (define avail-g (exact->inexact (resource-ledger-avail-gas ledger)))
  (define phys-w-def (max 0 (- (* SC2-IDEAL-WORKERS-PER-MINERAL-LINE r-bases) workers)))
  (define m-worker-sec
    (* (/ 50.0 12.0) (min (exact->inexact r-bases) (/ (exact->inexact phys-w-def) 2.5))))
  (define flush-gain (+ 0.85 (* 0.65 g-infra))) ; governor-param: neural infra gain on bank flush
  (define bank-flush-sec
    (* flush-gain
       (/ (max 0.0 (- avail-m INFRA-BANK-FLUSH-PIVOT-MIN)) INFRA-BANK-FLUSH-WINDOW-SEC)))
  (define g-bank-flush-sec
    (* flush-gain
       (/ (max 0.0 (- avail-g INFRA-GAS-BANK-FLUSH-PIVOT)) INFRA-BANK-FLUSH-WINDOW-SEC)))
  (define m-combat-avail (max 0.0 (+ (- r-m m-worker-sec) bank-flush-sec)))
  (define g-combat-avail (max 0.5 (+ r-g g-bank-flush-sec))) ; physics: real Vespene inflow + Vespene bank flush only

  ;; 2b. Prompt 1st Factory Unlock for Post-vc-Fallback / Mature 1-Rax Terran (`#5185025`):
  ;; Never stall 1st Factory to 233s once Barracks is complete and Refinery/gas is active!
  (define br-reason-inf (and (bo-front-result? bo-front) (bo-front-result-branched-reason bo-front)))
  (define cheese-followup-inf?
    (not (not (memq br-reason-inf '(cheese-fallback-followup cheese-deflected-followup cheese-rush-defend)))))
  (define rdy-refineries-pre
    (+ (ht-int rdy 'refinery 0) (ht-int rdy 'refinery-rich 0)))
  (when (and (eq? race 'Terran)
             (or handoff-active? cheese-followup-inf?)
             (not (memq posture '(defend-worker-rush cheese-commit)))
             (> (count-equivalent-structures rdy 'barracks) 0)
             (or cheese-followup-inf?
                 (>= r-bases 2) ; pro-data: >= 2 bases Terran unlocks 1st Factory promptly
                 (>= sec 180.0)) ; pro-data: >= 3:00 Terran with ready Barracks unlocks 1st Factory
             (or (> rdy-refineries-pre 0)
                 (>= (resource-ledger-avail-gas ledger) 50) ; physics: >= 50G bank approaches 100G Factory cost
                 (>= r-g 1.5)) ; physics: >= 1.5 G/s active gas income funds 100G Factory
             (tech-prereqs-ready? 'factory rdy units r-upgs))
    (define same-step-fac1
      (+ (for/sum ([r (in-list (ledger-committed-requests ledger))]
                   #:when (eq? (ledger-request-id r) 'factory))
           (ledger-request-count r))
         (for/sum ([rv (in-list (resource-ledger-reservations ledger))]
                   #:when (eq? (ledger-request-id (ledger-reservation-req rv)) 'factory))
           (ledger-request-count (ledger-reservation-req rv)))))
    (when (= (+ (count-equivalent-structures tot 'factory) same-step-fac1) 0)
      (define rush-ok-for-fac1?
        (or (not (eq? posture 'defend-rush))
            (and (>= (resource-ledger-avail-min ledger) 200) ; physics: 150M Factory + 50M Marine buffer under rush
                 (>= (resource-ledger-avail-gas ledger) 100)))) ; physics: 100G exact Factory gas cost
      (when rush-ok-for-fac1?
        (define f1node (lookup-sc2-tech-node 'factory))
        (define f1req
          (ledger-request 'factory
                          'infra
                          'T1-core
                          'build
                          (sc2-tech-node-min-cost f1node)
                          (sc2-tech-node-gas-cost f1node)
                          0
                          'worker
                          0.0
                          1
                          #f
                          'post-fallback-factory1-unlock))
        (unless (ledger-try-commit! ledger f1req)
          (when (and (not (eq? posture 'defend-rush))
                     (<= (length (resource-ledger-reservations ledger)) 2)) ; governor-param: <= 2 prior escrows avoids deadlock
            (ledger-reserve! ledger f1req))))))

  ;; 2c. Terran Addon Stoichiometry (runs BEFORE Stage 3/4 facility & upgrade-bay scaling so
  ;;     50M/25-50G bare Factory/Starport addons never get starved by 150M Barracks / 125M EBay)
  (define terran-addons-out
    (if (eq? race 'Terran)
        (plan-terran-addons! ledger input comp-mix handoff-active?)
        (hasheq)))

  ;; 2d. Universal Midgame Upgrade-Bay Cadence & +2/+2 / +3/+3 Prerequisite Unlocks (P/Z/T):
  ;;     Runs ahead of Stage 3 T2-macro production-facility expansion so T1-core 1st Forge/Evo/EBay
  ;;     (4:15 on >= 2 ready/constructing bases, >= 28w, even under non-critical defend-rush),
  ;;     +2/+2 tech unlocks (> 40% +1 progress), and 2nd parallel upgrade bays (>= 3 bases,
  ;;     >= 38w Protoss with >= 5 Gates / >= 50w T/Z) are never starved by T2-macro facilities.
  (define enemy-near-14-inf?
    (and (frame-perception? fp) (fp-enemy-near-th-14? fp)))
  (define enemy-near-26-inf?
    (and (frame-perception? fp) (fp-enemy-near-th-26? fp)))
  (define acute-main-breach?
    (or (eq? posture 'defend-worker-rush)
        enemy-near-14-inf?
        (and (< ally-sup 12.0) ; pro-data: < 12 standing combat supply during active perimeter breach = Main crisis
             (if (frame-perception? fp)
                 (and enemy-near-26-inf?
                      (or (eq? posture 'defend-rush)
                          (>= (worker-expand-plan-imminent-home-threat we-plan) 0.55))) ; governor-param: >= 0.55 imminent threat inside 26t with < 12 sup
                 (and (eq? posture 'defend-rush)
                      (>= (worker-expand-plan-imminent-home-threat we-plan) 0.70)))))) ; governor-param: fallback when fp absent: >= 0.70 imminent threat under defend-rush with < 12 sup
  (define unbreached-upgrade-cadence-ok?
    (and (not (memq posture '(defend-worker-rush cheese-commit)))
         (not acute-main-breach?)))
  (define-values (bio-w mech-air-w p-ground-w)
    (compute-race-comp-shares race comp-mix units tot ally-sup))
  (define protoss-gnd-1-prog40?
    (and (eq? race 'Protoss)
         (any-upg-progress>=? input r-upgs p-upgs frame PROTOSS-GROUND-UPG-1-SYMS INFRA-UPG2-PREREQ-MIN-PROG)))
  (define terran-inf-1-prog40?
    (and (eq? race 'Terran)
         (any-upg-progress>=? input r-upgs p-upgs frame TERRAN-INFANTRY-UPG-1-SYMS INFRA-UPG2-PREREQ-MIN-PROG)))
  (define terran-inf-1-active-or-done?
    (and (eq? race 'Terran)
         (ormap (lambda (u)
                  (or (and (list? r-upgs) (memq u r-upgs))
                      (and (list? p-upgs) (memq u p-upgs))))
                TERRAN-INFANTRY-UPG-1-SYMS)))
  (define zerg-gnd-1-prog40?
    (and (eq? race 'Zerg)
         (any-upg-progress>=? input r-upgs p-upgs frame ZERG-GROUND-UPG-1-SYMS INFRA-UPG2-PREREQ-MIN-PROG)))
  (define zerg-gnd-2-prog20?
    (and (eq? race 'Zerg)
         (any-upg-progress>=? input r-upgs p-upgs frame ZERG-GROUND-UPG-2-SYMS INFRA-UPG3-PREREQ-MIN-PROG)))
  (define primary-bay-sym
    (case race
      [(Protoss) 'forge]
      [(Zerg)    'evolution-chamber]
      [else      'engineering-bay]))
  (define (schedule-upgrade-infra-t1! sym reason)
    (define node (lookup-sc2-tech-node sym))
    (when (and node (tech-prereqs-ready? sym rdy units r-upgs))
      (define slot (resolve-producer-slot-for-node ledger sym))
      (define req
        (ledger-request sym
                        'infra
                        'T1-core
                        (tech-node-action-kind node)
                        (sc2-tech-node-min-cost node)
                        (sc2-tech-node-gas-cost node)
                        0
                        slot
                        (if (eq? slot 'worker) 0.0 (tech-node-slot-duration-sec node))
                        1
                        #f
                        reason))
      (unless (ledger-try-commit! ledger req)
        (when (<= (length (resource-ledger-reservations ledger))
                  (if (and (eq? race 'Terran)
                           (memq sym '(engineering-bay armory))
                           terran-inf-1-active-or-done?)
                      3 ; governor-param: <= 3 prior escrows guarantees Terran Bio 2nd EBay & Armory for parallel +2/+2
                      2)) ; governor-param: <= 2 prior escrows keeps T1-core upgrade cadence live
          (ledger-reserve! ledger req)))))
  (define (en-u-max-2d s)
    (define cal-u (owm-calibrated-unit-counts owm))
    (define kn-u (if sum (opponent-world-summary-known-unit-counts sum) (hasheq)))
    (max (ht-fl cal-u s 0.0)
         (ht-fl kn-u s 0.0)
         (if (frame-perception? fp) (exact->inexact (fp-enemy-count fp s)) 0.0)))
  (define defer-bay-after-urgent-stage3?
    (case race
      [(Protoss)
       (define eff-gw-now (max 0 (- (count-equivalent-structures tot 'gateway) proxy-gw-discount)))
       (define en-bc-2d (en-u-max-2d 'battlecruiser))
       (define en-tank-2d (+ (en-u-max-2d 'siege-tank) (en-u-max-2d 'siege-tank-sieged)))
       (define kn-b-p2d (if sum (opponent-world-summary-known-bldg-counts sum) (hasheq)))
       (define en-fac-2d
         (max (+ (ht-int kn-b-p2d 'factory 0) (ht-int kn-b-p2d 'factory-flying 0)
                 (if (frame-perception? fp) (+ (fp-enemy-count fp 'factory) (fp-enemy-count fp 'factory-flying)) 0))
              (ht-int kn-b-p2d 'factory-techlab 0)))
       (define pvt-tank-fb-2d?
         (pvt-anti-tank-fb-due-helper? race enemy-race frame r-bases tot en-bc-2d en-tank-2d en-fac-2d))
       (define en-cap-sup-2d
         (+ (* 6.0 en-bc-2d) ; sc2-constant: 6 supply per Battlecruiser
            (* 6.0 (en-u-max-2d 'carrier)) ; sc2-constant: 6 supply per Carrier
            (* 5.0 (en-u-max-2d 'tempest)) ; sc2-constant: 5 supply per Tempest
            (* 4.0 (+ (en-u-max-2d 'brood-lord) (en-u-max-2d 'broodlord))) ; sc2-constant: 4 supply per Brood Lord
            (* 8.0 (en-u-max-2d 'mothership)))) ; sc2-constant: 8 supply per Mothership
       (or (and (>= r-bases 3) (< eff-gw-now 3)) ; pro-data: rebuild critically starved < 3 Gateways on 3+ bases before Forge
           (and (or (>= en-bc-2d 2.0) (>= en-cap-sup-2d 12.0) pvt-tank-fb-2d?) ; sc2-constant: >= 2 BCs / 12 cap-air / PvT heavy Tanks prioritizes Fleet Beacon
                (= (count-equivalent-structures tot 'fleet-beacon) 0)
                (tech-prereqs-ready? 'fleet-beacon rdy units r-upgs))
           (and (or (>= en-bc-2d 1.0) (>= en-cap-sup-2d 12.0)) ; sc2-constant: >= 1 BC / 12 cap-air sup prioritizes Stargate #2-#3
                (< (count-equivalent-structures tot 'stargate) (if (>= r-bases 3) 3 2))
                (tech-prereqs-ready? 'stargate rdy units r-upgs)))]
      [(Terran)
       (define kn-b-2d (if sum (opponent-world-summary-known-bldg-counts sum) (hasheq)))
       (define en-sp-2d
         (+ (max (ht-int kn-b-2d 'starport 0) (if (frame-perception? fp) (fp-enemy-count fp 'starport) 0))
            (max (ht-int kn-b-2d 'starport-flying 0) (if (frame-perception? fp) (fp-enemy-count fp 'starport-flying) 0))))
       (define en-air-ctrl-2d
         (+ (* 2.0 (+ (en-u-max-2d 'viking-fighter) (en-u-max-2d 'viking))) ; sc2-constant: 2 supply per Viking
            (* 3.0 (+ (en-u-max-2d 'liberator) (en-u-max-2d 'liberator-ag))) ; sc2-constant: 3 supply per Liberator
            (* 3.0 (en-u-max-2d 'banshee)))) ; sc2-constant: 3 supply per Banshee
       (define tvt-sp2-urgent?
         (and (eq? enemy-race 'Terran)
              (>= r-bases 3)
              (>= rdy-refineries-pre 3) ; physics: >= 3 Refineries sustains 2nd Starport in TvT air war
              (>= workers 40) ; pro-data: >= 40 SCVs on 3 bases
              (< (count-equivalent-structures tot 'starport) 2)
              (or (>= en-air-ctrl-2d 4.0) (>= en-sp-2d 2)))) ; pro-data: active TvT air-control war prioritizes 2nd Starport
       (define cap-sp2-urgent?
         (and (enemy-capital-or-heavy-air-input? input)
              (>= rdy-refineries-pre 2) ; physics: >= 2 Refineries sustains 2nd Starport vs capital air
              (< (count-equivalent-structures tot 'starport) 2)))
       (or early-tvp-3gate-chargelot-rush? ; physics: W62-P0-2D suppress EngineeringBay vs < 5:00 3-Gate Chargelot rush (#5189896)
           (and (>= r-bases 2) (< (count-equivalent-structures tot 'barracks) 2)) ; pro-data: rebuild critically starved < 2 Barracks first
           (and (or tvt-sp2-urgent? cap-sp2-urgent?)
                (tech-prereqs-ready? 'starport rdy units r-upgs)))]
      [else #f]))
  ;; 2d-i. On-Schedule 1st Upgrade Structure (`4:15` / `>= 5712f`, `t-bases >= 2`, `workers >= 28`, not acutely breached)
  (when (and unbreached-upgrade-cadence-ok?
             (not defer-bay-after-urgent-stage3?)
             (>= frame INFRA-FIRST-BAY-CADENCE-FRAME)
             (>= t-bases 2)
             (>= workers INFRA-FIRST-BAY-MIN-WORKERS)
             (= (+ (count-equivalent-structures tot primary-bay-sym)
                   (same-step-sym-count ledger primary-bay-sym))
                0))
    (schedule-upgrade-infra-t1! primary-bay-sym 'on-schedule-first-upgrade-bay))
  ;; 2d-ii. +2/+2 (and Zerg +3/+3) Tech Prerequisite Unlocks On Time (`> 40%` +1 done / completed, `workers >= 46`)
  (when (and unbreached-upgrade-cadence-ok?
             (not defer-bay-after-urgent-stage3?)
             (>= r-bases 2)
             (>= workers INFRA-UPG2-PREREQ-MIN-WORKERS)
             (or handoff-active?
                 (>= sec 300.0))) ; pro-data: >= 5:00 (300.0s) guarantees +2/+2 prerequisite unlock
    (define upg-prereq-sym
      (case race
        [(Protoss)
         (and protoss-gnd-1-prog40?
              (not (protoss-early-tech-throttled? race frame ally-sup tot 'twilight-council
                                                  #:confirmed-cloak-threat? enemy-confirmed-cloak-inf?
                                                  #:confirmed-air-threat? enemy-air-combat-or-tech-inf?
                                                  #:avail-min (max (macro-step-input-minerals input)
                                                           (resource-ledger-avail-min ledger))))
              (= (+ (count-equivalent-structures tot 'twilight-council)
                    (same-step-sym-count ledger 'twilight-council))
                 0)
              'twilight-council)]
        [(Terran)
         (define terran-pre6m-army-hold-2d?
           (and (< sec 362.0) ; pro-data: < 6:02 (362s) preserves 6:00 3-base standing army benchmark before Armory
                (< ally-sup 28.0) ; pro-data: < 28.0 combat supply trains army before 150M/100G Armory
                (not (enemy-strong-capital-air-signal? input))))
         (and (not terran-pre6m-army-hold-2d?)
              (or terran-inf-1-prog40?
                  (terran-bio-armory-due? race (if (= (hash-count comp-mix) 0) 0.50 bio-w)
                                          rdy r-bases t-bases workers sec
                                          terran-inf-1-prog40? terran-inf-1-active-or-done?))
              (= (+ (count-equivalent-structures tot 'armory)
                    (same-step-sym-count ledger 'armory))
                 0)
              'armory)]
        [else
         (cond
           [(and zerg-gnd-1-prog40?
                 (= (+ (count-equivalent-structures tot 'lair)
                       (same-step-sym-count ledger 'lair))
                    0))
            'lair]
           [(and (>= r-bases 3)
                 (>= workers INFRA-SECOND-BAY-MIN-WORKERS)
                 zerg-gnd-2-prog20?
                 (= (+ (count-equivalent-structures tot 'hive)
                       (same-step-sym-count ledger 'hive))
                    0))
            (cond
              [(tech-prereqs-ready? 'hive rdy units r-upgs) 'hive]
              [(= (+ (count-equivalent-structures tot 'infestation-pit)
                     (same-step-sym-count ledger 'infestation-pit))
                  0)
               (and (or (>= sec 480.0) ; pro-data: >= 8:00 (480s) schedules Infestation Pit for +3/+3 without pre-8m 100M escrow freeze
                        (>= (resource-ledger-avail-min ledger) 150)) ; physics: >= 150M immediately funds 100M Infestation Pit + 50M Drone buffer
                    'infestation-pit)]
              [else #f])]
           [else #f])]))
    (when upg-prereq-sym
      (schedule-upgrade-infra-t1! upg-prereq-sym 'upgrade-tier-prereq-unlock)))
  ;; 2d-iii. 2nd Parallel Upgrade Structure (`~6:00` on `>= 3` bases / `workers >= 46` Terran / `>= 50` Zerg / `>= 38` Protoss)
  (when (and unbreached-upgrade-cadence-ok?
             (not defer-bay-after-urgent-stage3?)
             (if (memq race '(Protoss Terran))
                 (>= t-bases 3)
                 (>= r-bases 3))
             (or handoff-active?
                 (>= sec INFRA-SECOND-BAY-CADENCE-SEC))
             (>= (count-equivalent-structures rdy primary-bay-sym) 1)
             (= (+ (count-equivalent-structures tot primary-bay-sym)
                   (same-step-sym-count ledger primary-bay-sym))
                1))
    (define any-t1-upg-active-or-done?
      (case race
        [(Protoss)
         (ormap (lambda (u) (or (and (list? r-upgs) (memq u r-upgs))
                                (and (list? p-upgs) (memq u p-upgs))))
                PROTOSS-GROUND-UPG-1-SYMS)]
        [(Terran)
         terran-inf-1-active-or-done?]
        [else
         (ormap (lambda (u) (or (and (list? r-upgs) (memq u r-upgs))
                                (and (list? p-upgs) (memq u p-upgs))))
                ZERG-GROUND-UPG-1-SYMS)]))
    (define g-upg-2d
      (if (goal-activations? goals) (goal-activations-upgrades goals) 0.45)) ; governor-param: default 0.45 upgrade activation
    (define safe-2d? (>= ally-sup (* 0.80 s-safe))) ; governor-param: >= 0.80x OWM safety parity required before 2nd upgrade bay (#5197581)
    (define second-bay-on-schedule?
      (case race
        [(Terran)
         (define eff-rax-2d
           (+ (count-equivalent-structures tot 'barracks)
              (same-step-sym-count ledger 'barracks)))
         (define terran-pre6m-ebay2-hold?
           (and (< sec 362.0) ; pro-data: < 6:02 (362s) preserves 6:00 3-base standing army benchmark before 2nd EBay
                (< ally-sup 28.0) ; pro-data: < 28.0 combat supply trains army before 125M 2nd EBay
                (not (enemy-strong-capital-air-signal? input))))
         (and (not terran-pre6m-ebay2-hold?)
              safe-2d?
              (>= eff-rax-2d 5) ; pro-data: >= 5 Barracks Bio backbone before 2nd Engineering Bay (#5197581)
              (or (terran-dual-ebay-bio-due?
                   race (if (= (hash-count comp-mix) 0) 0.50 bio-w)
                   r-bases t-bases workers any-t1-upg-active-or-done? g-upg-2d)
                  (and (>= r-bases 3)
                       (>= workers INFRA-SECOND-BAY-MIN-WORKERS)
                       (or (= (hash-count comp-mix) 0) (>= bio-w TERRAN-DUAL-EBAY-MIN-BIO-SHARE))
                       (>= sec INFRA-SECOND-BAY-CADENCE-SEC))))]
        [(Zerg)
         (and (>= workers INFRA-SECOND-BAY-MIN-WORKERS)
              (or (>= sec INFRA-SECOND-BAY-CADENCE-SEC) any-t1-upg-active-or-done?))]
        [else
         (define eff-gw-2d (max 0 (- (count-equivalent-structures tot 'gateway) proxy-gw-discount)))
         (and (>= workers INFRA-SECOND-FORGE-MIN-WORKERS)
              (or safe-2d? unbreached-upgrade-cadence-ok?)
              (>= eff-gw-2d 5) ; pro-data: preserve >= 5 Gateway backbone before 2nd Forge
              (or (= (hash-count comp-mix) 0) (>= p-ground-w 0.45)) ; pro-data: >= 45% ground share scales 2nd Forge
              (or any-t1-upg-active-or-done?
                  (and (>= sec INFRA-SECOND-BAY-CADENCE-SEC)
                       (>= workers INFRA-SECOND-BAY-MIN-WORKERS))))]))
    (when second-bay-on-schedule?
      (schedule-upgrade-infra-t1! primary-bay-sym 'on-schedule-second-upgrade-bay)))

  ;; 2e. W64-P0-3 (#5188708/#5188713): ZvZ Accelerated Roach Warren (<= 4:15) & Lair (<= 5:00)
  ;;     whenever banked gas >= 200G or past 3:45 / 4:30 on >= 2 bases (outside cheese-commit).
  (when (eq? race 'Zerg)
    (define zvz-accel-sym
      (zvz-accelerated-tech-target
       race enemy-race frame t-bases
       (max (macro-step-input-gas input) (resource-ledger-avail-gas ledger))
       posture rdy tot units r-upgs))
    (when (and zvz-accel-sym
               (= (same-step-sym-count ledger zvz-accel-sym) 0)
               (not (zerg-pre3rd-tech-throttled? race t-bases posture tot zvz-accel-sym
                                                 #:urgent-lair? (eq? zvz-accel-sym 'lair))))
      (schedule-upgrade-infra-t1! zvz-accel-sym 'zvz-early-rw-lair-accel)))

  ;; Pre-handoff 2-base Terran >= 300..320M mineral-float Barracks #2-#3 sink while waiting on Stim/Starport gas:
  ;; Starts the 2nd & 3rd opening Barracks without delaying gas-waiting BO steps so 4:00 Bio army hits full tempo.
  (define pre-ho-rax-cnt
    (+ (count-equivalent-structures tot 'barracks)
       (same-step-sym-count ledger 'barracks)))
  (when (and (not handoff-active?)
             (eq? race 'Terran)
             (>= t-bases 2)
             (>= sec 145.0) ; pro-data: >= 2:25 (145s) post-Natural 2nd/3rd Barracks float sink window
             (< sec 210.0)  ; pro-data: < 3:30 (210s) pre-handoff opening window
             (not (memq posture '(defend-worker-rush cheese-commit)))
             (< pre-ho-rax-cnt 3) ; pro-data: up to 3 opening Barracks on 2 bases
             (>= (resource-ledger-avail-min ledger)
                 (if (= pre-ho-rax-cnt 1) 300 320))) ; physics: >= 300..320M covers 150M Barracks + pending gas-step minerals
    (define rax2-nd (lookup-sc2-tech-node 'barracks))
    (when rax2-nd
      (void (ledger-try-commit!
             ledger
             (ledger-request 'barracks 'infra 'T2-macro 'build
                             (sc2-tech-node-min-cost rax2-nd) 0 0 'worker 0.0 1 #f
                             'facility-throughput-scale)))))

  (when (and handoff-active? (not (eq? posture 'defend-worker-rush)))
    (case race
      [(Terran Protoss)
       (define families
         (if (eq? race 'Terran)
             '(barracks factory starport)
             '(gateway robotics-facility stargate)))
       (define (family-comp-share f)
         (for/fold ([cs 0.0]) ([(u w) (in-hash comp-mix)])
           (define u-canon (if (eq? u 'viking) 'viking-fighter u))
           (define node (lookup-sc2-tech-node u-canon))
           (cond
             [(and (eq? f 'gateway) (eq? u-canon 'archon)) (+ cs w)]
             [(and node (eq? (sc2-tech-node-producer-slot node) f)) (+ cs w)]
             [else cs])))
       (define rax-share  (if (eq? race 'Terran)  (family-comp-share 'barracks) 0.0))
       (define fac-share  (if (eq? race 'Terran)  (family-comp-share 'factory) 0.0))
       (define sp-share   (if (eq? race 'Terran)  (family-comp-share 'starport) 0.0))
       (define gw-share   (if (eq? race 'Protoss) (family-comp-share 'gateway) 0.0))
       (define robo-share (if (eq? race 'Protoss) (family-comp-share 'robotics-facility) 0.0))
       (define sg-share   (if (eq? race 'Protoss) (family-comp-share 'stargate) 0.0))
       (void gw-share)
       (define terran-cap-air-active?
         (and (eq? race 'Terran)
              (enemy-capital-or-heavy-air-input? input)))
       (define rdy-refineries rdy-refineries-pre)
       (define rdy-assimilators
         (+ (ht-int rdy 'assimilator 0) (ht-int rdy 'assimilator-rich 0)))
       (define cal-u-inf (owm-calibrated-unit-counts owm))
       (define kn-u-inf (if sum (opponent-world-summary-known-unit-counts sum) (hasheq)))
       (define kn-b-inf (if sum (opponent-world-summary-known-bldg-counts sum) (hasheq)))
       (define (en-u-max-inf s)
         (max (ht-fl cal-u-inf s 0.0)
              (ht-fl kn-u-inf s 0.0)
              (if (frame-perception? fp)
                  (exact->inexact (fp-enemy-count fp s))
                  0.0)))
       (define enemy-cap-ships-inf
         (let ([anc-i (macro-step-input-anchors-xy input)])
           (max (if (hash? anc-i) (ht-fl anc-i 'enemy-capital-air-count 0.0) 0.0)
                (for/fold ([cs 0.0]) ([s (in-list '(tempest carrier battlecruiser brood-lord mothership))])
                  (+ cs (en-u-max-inf s))))))
       (define enemy-bc-cnt-inf (en-u-max-inf 'battlecruiser))
       (define enemy-cap-air-sup-inf
         (+ (* 6.0 enemy-bc-cnt-inf) ; sc2-constant: 6 supply per Battlecruiser
            (* 6.0 (en-u-max-inf 'carrier)) ; sc2-constant: 6 supply per Carrier
            (* 5.0 (en-u-max-inf 'tempest)) ; sc2-constant: 5 supply per Tempest
            (* 4.0 (+ (en-u-max-inf 'brood-lord) (en-u-max-inf 'broodlord))) ; sc2-constant: 4 supply per Brood Lord
            (* 8.0 (en-u-max-inf 'mothership)))) ; sc2-constant: 8 supply per Mothership
       (define protoss-confirmed-bc-or-cap-air?
         (and (eq? race 'Protoss)
              (or (>= enemy-bc-cnt-inf 1.0) ; sc2-constant: >= 1 confirmed Battlecruiser scales Protoss Stargates immediately
                  (>= enemy-cap-air-sup-inf 12.0)))) ; sc2-constant: >= 12 supply confirmed capital air
       ;; W61-P0-2E (#5189894): PvZ emergency anti-Mutalisk Stargate target (1 on Spire/3+ Mutas, 2 on >= 6 Mutas & >= 2b).
       (define pvz-anti-muta-cnt-inf
         (if (and (eq? race 'Protoss) (eq? enemy-race 'Zerg))
             (en-u-max-inf 'mutalisk)
             0.0))
       (define pvz-anti-muta-infra?
         (and (eq? race 'Protoss)
              (eq? enemy-race 'Zerg)
              (or (>= pvz-anti-muta-cnt-inf 3.0) ; physics: >= 3 Mutalisks scales Stargate Phoenix production (#5189894)
                  (> (+ (ht-int kn-b-inf 'spire 0)
                        (ht-int kn-b-inf 'greater-spire 0)
                        (if (frame-perception? fp)
                            (+ (fp-enemy-count fp 'spire) (fp-enemy-count fp 'greater-spire))
                            0))
                     0))))
       (define enemy-siege-tank-cnt-inf
         (+ (en-u-max-inf 'siege-tank) (en-u-max-inf 'siege-tank-sieged)))
       (define enemy-fac-cnt-inf
         (max (+ (ht-int kn-b-inf 'factory 0) (ht-int kn-b-inf 'factory-flying 0)
                 (if (frame-perception? fp) (+ (fp-enemy-count fp 'factory) (fp-enemy-count fp 'factory-flying)) 0))
              (ht-int kn-b-inf 'factory-techlab 0)))
       (define pvt-anti-tank-fb-inf?
         (pvt-anti-tank-fb-due-helper?
          race enemy-race frame r-bases tot enemy-bc-cnt-inf enemy-siege-tank-cnt-inf enemy-fac-cnt-inf))
       (define-values (en-mar-inf en-mau-inf en-bc-bio-inf en-lg-sh-inf en-air-sh-inf)
         (if (and (eq? race 'Protoss) (eq? enemy-race 'Terran))
             (compute-enemy-bio-light-air-shares-inf fp owm sum)
             (values 0.0 0.0 0.0 0.0 0.0)))
       (define pvt-bio-rbay-inf?
         (pvt-bio-robo-bay-due-helper?
          race enemy-race r-bases rdy tot en-mar-inf en-mau-inf en-lg-sh-inf en-air-sh-inf en-bc-bio-inf))
       (define pvt-marine-dom-sg-cap-inf?
         (and (eq? race 'Protoss)
              (eq? enemy-race 'Terran)
              (>= en-mar-inf 24.0) ; physics: W67-P0-2 >= 24 Marines suppress dual-Stargate Tempest scaling (#5187404)
              (< enemy-bc-cnt-inf 3.0))) ; physics: preserve multi-Stargate anti-BC counter when >= 3 Battlecruisers present
       (define protoss-cap-sg-target
         (cond
           [(and pvz-anti-muta-infra?
                 (>= pvz-anti-muta-cnt-inf 6.0) ; physics: >= 6 Mutalisks scales 2 Stargates for rapid Phoenix parity
                 (>= r-bases 2)
                 (or (>= rdy-assimilators 2) (>= (resource-ledger-avail-gas ledger) 150)))
            2]
           [(and pvz-anti-muta-infra?
                 (>= r-bases 1)
                 (or (>= rdy-assimilators 1) (>= (resource-ledger-avail-gas ledger) 100)))
            1]
           [(and protoss-confirmed-bc-or-cap-air?
                 (>= r-bases 3) ; pro-data: >= 3 bases scales immediately to 3 Stargates vs BC / >= 12 sup capital air
                 (or (>= rdy-assimilators 2) (>= (resource-ledger-avail-gas ledger) 150))) ; physics: >= 2 Assimilators or 150G bank funds Stargates
            3]
           [(and protoss-confirmed-bc-or-cap-air?
                 (>= r-bases 2) ; pro-data: >= 2 bases scales immediately to 2 Stargates vs BC / >= 12 sup capital air
                 (or (>= rdy-assimilators 2) (>= (resource-ledger-avail-gas ledger) 150))) ; physics: >= 2 Assimilators or 150G bank funds Stargates
            2]
           [(and pvt-anti-tank-fb-inf?
                 (not pvt-marine-dom-sg-cap-inf?) ; physics: W67-P0-2 single Stargate suffices when >= 24 Marines cap Tempest wing (#5187404)
                 (>= r-bases 3) ; pro-data: W63-P0-2 >= 3 bases scales 2 Stargates once FleetBeacon active vs heavy Tanks (#5187702)
                 (>= workers 44) ; pro-data: >= 44w economy sustains dual-Stargate Tempest production
                 (> (count-equivalent-structures tot 'fleet-beacon) 0)
                 (or (>= rdy-assimilators 3) (>= (resource-ledger-avail-gas ledger) 200))) ; physics: >= 3 Assimilators or 200G sustains 2 Stargates
            2]
           [(and (eq? race 'Protoss)
                 (>= r-bases 4) ; pro-data: >= 4 bases funds multi-Stargate capital-air counter production
                 (>= rdy-assimilators 3) ; physics: >= 3 Assimilators sustains >= 2 Stargates
                 (>= workers 44) ; pro-data: >= 44w 4-base economy
                 (>= enemy-cap-ships-inf 3.0)) ; pro-data: >= 3 enemy Tempests/Carriers/BCs demands 2..3 Stargates
            (if (and (>= enemy-cap-ships-inf 5.0) (>= rdy-assimilators 5) (>= workers 54)) 3 2)] ; pro-data: 3 Stargates vs >= 5 capital ships
           [else 0]))
       (define enemy-cap-air-val-share-inf
         (if (eq? race 'Terran)
             (compute-enemy-capital-air-value-share input owm sum sig)
             0.0))
       (define enemy-cap-air-dominant-inf?
         (and (eq? race 'Terran)
              (>= enemy-cap-air-val-share-inf 0.60))) ; physics: >= 60% enemy capital-air value share bounds Barracks sink
       (define enemy-armored-siege-gnd-sup-inf
         (+ (* 3.0 (+ (en-u-max-inf 'siege-tank) (en-u-max-inf 'siege-tank-sieged))) ; sc2-constant: 3 supply per Siege Tank
            (* 2.0 (en-u-max-inf 'roach)) ; sc2-constant: 2 supply per Roach
            (* 3.0 (en-u-max-inf 'ravager)) ; sc2-constant: 3 supply per Ravager
            (* 2.0 (en-u-max-inf 'hydralisk)) ; sc2-constant: 2 supply per Hydralisk
            (* 3.0 (+ (en-u-max-inf 'lurker) (en-u-max-inf 'lurker-mp)
                      (en-u-max-inf 'lurker-burrowed) (en-u-max-inf 'lurker-mp-burrowed))) ; sc2-constant: 3 supply per Lurker
            (* 2.0 (en-u-max-inf 'stalker)) ; sc2-constant: 2 supply per Stalker
            (* 4.0 (en-u-max-inf 'immortal)) ; sc2-constant: 4 supply per Immortal
            (* 6.0 (+ (en-u-max-inf 'colossus) (en-u-max-inf 'ultralisk) (en-u-max-inf 'thor))))) ; sc2-constant: 6 supply per T3 heavy ground
       ;; W58-P1-4C (#5185242): Continuous TvT multi-Factory Tank parity (>= 2 by 6:30 on >= 2b, 3 on 3b, 3..4 on >= 4b).
       (define tvt-tank-parity-fac-target
         (cond
           [(and (eq? race 'Terran)
                 (eq? enemy-race 'Terran)
                 (not enemy-cap-air-dominant-inf?)
                 (< enemy-bc-cnt-inf 2.0) ; physics: preserve Starport BC/Viking focus vs >= 2 BCs
                 (>= r-bases 4) ; pro-data: >= 4 bases scales 3..4 Factories in TvT Tank war (#5185242)
                 (>= workers 52) ; pro-data: >= 52 SCVs on 4+ bases sustains 3..4 Tank Factories
                 (>= rdy-refineries 5) ; physics: >= 5 Refineries sustains 3..4 Tank Factories + Bio/Starport
                 (or (>= enemy-siege-tank-cnt-inf 4.0)
                     (>= (ht-fl comp-mix 'siege-tank 0.0) 0.18)))
            (if (or (>= enemy-siege-tank-cnt-inf 12.0) ; physics: >= 12 enemy Siege Tanks unlocks 4th Factory immediately
                    (>= r-bases 5) ; pro-data: >= 5 bases sustains 4 Tank Factories alongside Bio/Starport (#5185242)
                    (>= (count-equivalent-structures tot 'barracks) 8) ; pro-data: >= 8 Barracks (2*4b) Bio backbone complete before 4th Factory
                    (< rax-share 0.20)) ; pro-data: Mech-dominant (< 20% Bio) scales straight to 4 Factories
                (min 4 (max 3 (inexact->exact (floor (+ 2.0 (/ enemy-siege-tank-cnt-inf 4.0)))))) ; physics: continuous 3..4 Factories scaling with enemy Tanks
                3)]
           [(and (eq? race 'Terran)
                 (eq? enemy-race 'Terran)
                 (not enemy-cap-air-dominant-inf?)
                 (< enemy-bc-cnt-inf 2.0)
                 (>= r-bases 3) ; pro-data: >= 3 bases scales 3 Factories vs >= 4 Tanks in TvT
                 (>= workers 42) ; pro-data: >= 42 SCVs sustains 3 Tank Factories
                 (>= rdy-refineries 3) ; physics: >= 3 Refineries sustains 3 Tank Factories
                 (or (>= enemy-siege-tank-cnt-inf 4.0)
                     (>= (ht-fl comp-mix 'siege-tank 0.0) 0.16)))
            3]
           [(and (eq? race 'Terran)
                 (eq? enemy-race 'Terran)
                 (not enemy-cap-air-dominant-inf?)
                 (< enemy-bc-cnt-inf 2.0)
                 (>= r-bases 2) ; pro-data: >= 2 bases scales >= 2 Factories by 6:30 in TvT
                 (>= workers 32) ; pro-data: >= 32 SCVs sustains 2 Tank Factories
                 (>= rdy-refineries 2) ; physics: >= 2 Refineries sustains 2 Tank Factories
                 (or (>= enemy-siege-tank-cnt-inf 4.0)
                     (and (>= sec 390.0) ; pro-data: >= 6:30 (390s) TvT 2-Factory Tank parity timing
                          (or (>= enemy-siege-tank-cnt-inf 2.0)
                              (>= (ht-fl comp-mix 'siege-tank 0.0) 0.14)))))
            2]
           [else 0]))
       ;; W60-P0-3B (#5187909): In Bio-Tank TvZ/TvP (excluding pure TvT Tank parity and
       ;; heavy-capital-air Thor surge), cap Factories at <= 2 until >= 5 Barracks and <= 3
       ;; until >= 7 Barracks so Terran never builds 5 Factories on 4 Barracks!
       (define terran-bio-tank-fac-cap
         (if (and (eq? race 'Terran)
                  (not (eq? enemy-race 'Terran)) ; pro-data: preserve W58-P1-4C TvT multi-Factory Tank parity
                  (not enemy-cap-air-dominant-inf?)
                  (not (and (>= r-bases 3)
                            (or (>= enemy-cap-air-sup-inf 18.0) ; sc2-constant: preserve W57-P0-1 heavy capital-air Thor surge
                                (>= enemy-cap-ships-inf 3.0))))
                  (or (>= rax-share 0.25) (>= bio-w 0.20))) ; pro-data: Bio/Bio-Tank Terran, not pure Mech
             (let* ([have-rax-tot (count-equivalent-structures tot 'barracks)]
                    [have-rax-placed
                     (if (frame-perception? fp)
                         (min have-rax-tot (hash-ref (frame-perception-ally-total-counts fp) 'barracks 0))
                         have-rax-tot)])
               (cond
                 [(< have-rax-placed 5) 2] ; pro-data: <= 2 Factories until >= 5 placed Barracks Bio backbone
                 [(< have-rax-placed 7) 3] ; pro-data: <= 3 Factories until >= 7 placed Barracks Bio backbone
                 [else 4])) ; pro-data: <= 4 Factories on >= 7 placed Barracks Bio-Tank
             #f))
       (define terran-heavy-gnd-fac-target
         (let ([raw-gnd-fac
                (max tvt-tank-parity-fac-target
                     (cond
                       [(and (eq? race 'Terran)
                             (not enemy-cap-air-dominant-inf?)
                             (>= r-bases 3) ; pro-data: >= 3 bases sustains 3 Factories vs heavy armored/siege ground
                             (>= workers 44) ; pro-data: >= 44 SCVs on 3 bases funds 3-Factory Siege Tank throughput
                             (>= rdy-refineries 4) ; physics: >= 4 Refineries sustains 3 Tank Factories + Bio/Starport
                             (>= enemy-armored-siege-gnd-sup-inf 24.0)) ; sc2-constant: >= 24 supply armored/siege ground demands 3 Factories
                        3]
                       [(and (eq? race 'Terran)
                             (not enemy-cap-air-dominant-inf?)
                             (>= r-bases 2) ; pro-data: >= 2 bases sustains 2 Factories vs armored/siege ground
                             (>= workers 36) ; pro-data: >= 36 SCVs on 2-3 bases funds 2nd Factory
                             (>= rdy-refineries 2) ; physics: >= 2 Refineries sustains 2 Tank Factories
                             (>= enemy-armored-siege-gnd-sup-inf 12.0)) ; sc2-constant: >= 12 supply armored/siege ground demands 2nd Factory
                        2]
                       [else 0]))])
           (if terran-bio-tank-fac-cap
               (min terran-bio-tank-fac-cap raw-gnd-fac)
               raw-gnd-fac)))
       (define enemy-air-control-sup-inf
         (+ (* 2.0 (+ (en-u-max-inf 'viking-fighter) (en-u-max-inf 'viking))) ; sc2-constant: 2 supply per Viking
            (* 3.0 (+ (en-u-max-inf 'liberator) (en-u-max-inf 'liberator-ag))) ; sc2-constant: 3 supply per Liberator
            (* 3.0 (en-u-max-inf 'banshee)))) ; sc2-constant: 3 supply per Banshee
       (define enemy-sp-cnt-inf
         (+ (max (ht-int kn-b-inf 'starport 0)
                 (if (frame-perception? fp) (fp-enemy-count fp 'starport) 0))
            (max (ht-int kn-b-inf 'starport-flying 0)
                 (if (frame-perception? fp) (fp-enemy-count fp 'starport-flying) 0))))
       (define tvt-air-control-war-inf?
         (and (eq? race 'Terran)
              (eq? enemy-race 'Terran)
              (< enemy-bc-cnt-inf 1.0) ; physics: Mass BC uses capital-air Starport curve, not TvT Tank-Viking war
              (or (>= enemy-air-control-sup-inf 4.0) ; sc2-constant: >= 4 supply Viking/Liberator/Banshee triggers TvT air war
                  (>= enemy-sp-cnt-inf 2)))) ; pro-data: >= 2 enemy Starports triggers TvT air war
       (define tvt-4base-dual-sp-inf?
         (and (eq? race 'Terran)
              (eq? enemy-race 'Terran)
              (>= r-bases 4) ; pro-data: W66-P1-4 >= 4-base TvT scales to >= 2 Starports (1 Reactor + 1 TechLab) (#5187394)
              (not (memq posture '(defend-worker-rush cheese-commit)))
              (or (>= rdy-refineries 4) ; physics: >= 4 active Refineries supplies healthy TvT gas income
                  (>= (resource-ledger-g-rate-sec ledger) 4.0) ; physics: >= 4.0 G/s healthy Vespene income
                  (>= avail-g 250.0)))) ; physics: >= 250G Vespene bank sustains 2nd Starport
       (define tvt-air-sp-target
         (if (or (and tvt-air-control-war-inf?
                      (>= r-bases 3) ; pro-data: >= 3 bases scales 2nd Starport in TvT air-control war
                      (>= rdy-refineries 3) ; physics: >= 3 Refineries sustains 2 Starports + Tanks
                      (>= workers 40)) ; pro-data: >= 40 SCVs on 3 bases
                 tvt-4base-dual-sp-inf?)
             2
             0))
       (define enemy-air-combat-sup-inf
         (+ enemy-cap-air-sup-inf
            (* 2.0 (+ (en-u-max-inf 'viking-fighter) (en-u-max-inf 'viking))) ; sc2-constant: 2 supply per Viking
            (* 3.0 (+ (en-u-max-inf 'liberator) (en-u-max-inf 'liberator-ag))) ; sc2-constant: 3 supply per Liberator
            (* 3.0 (en-u-max-inf 'banshee)) ; sc2-constant: 3 supply per Banshee
            (* 2.0 (en-u-max-inf 'mutalisk)) ; sc2-constant: 2 supply per Mutalisk
            (* 2.0 (en-u-max-inf 'corruptor)) ; sc2-constant: 2 supply per Corruptor
            (* 3.0 (en-u-max-inf 'viper)) ; sc2-constant: 3 supply per Viper
            (* 2.0 (en-u-max-inf 'phoenix)) ; sc2-constant: 2 supply per Phoenix
            (* 4.0 (en-u-max-inf 'void-ray)) ; sc2-constant: 4 supply per Void Ray
            (* 3.0 (en-u-max-inf 'oracle)))) ; sc2-constant: 3 supply per Oracle
       (define terran-heavy-air-war?
         (and (eq? race 'Terran)
              (or (>= enemy-air-combat-sup-inf 18.0) ; sc2-constant: >= 18 supply enemy air-combat fleet unlocks 3rd Starport
                  (>= enemy-bc-cnt-inf 2.0) ; sc2-constant: >= 2 confirmed enemy Battlecruisers unlocks 3rd Starport
                  (>= enemy-cap-ships-inf 2.0)))) ; sc2-constant: >= 2 confirmed enemy capital ships unlocks 3rd Starport
       (define terran-heavy-cap-air-infra?
         (and (eq? race 'Terran)
              (>= r-bases 3) ; pro-data: W57-P0-1 >= 3 bases sustains 2-3 TechLab Factories + 2-3 Reactor Starports vs heavy capital air
              (or (>= enemy-cap-air-sup-inf 18.0) ; sc2-constant: >= 18 supply enemy capital air
                  (>= enemy-cap-ships-inf 3.0)))) ; sc2-constant: >= 3 Tempests/BCs/Carriers/BroodLords
       (define terran-cap-air-fac-target
         (cond
           [(and terran-heavy-cap-air-infra?
                 (>= workers 46) ; pro-data: >= 46 SCVs on >= 3 bases funds 3 TechLab Factories for nonstop HIP Thor output
                 (>= rdy-refineries 4) ; physics: >= 4 Refineries sustains 3 Thor Factories + Starports
                 (or (>= enemy-cap-air-sup-inf 24.0) (>= enemy-cap-ships-inf 5.0))) ; sc2-constant: >= 24 cap-air sup or >= 5 capital ships
            3]
           [(and terran-heavy-cap-air-infra?
                 (>= workers 36) ; pro-data: >= 36 SCVs on >= 3 bases funds 2 TechLab Factories for Thor output
                 (>= rdy-refineries 2)) ; physics: >= 2 Refineries sustains 2 Thor Factories
            2]
           [else 0]))
       (define terran-cap-air-sp-target
         (cond
           [(and terran-heavy-cap-air-infra?
                 (>= workers 44) ; pro-data: >= 44 SCVs on >= 3 bases funds 3 Starports (2-3 Reactors -> 4-6 concurrent Vikings)
                 (>= rdy-refineries 4) ; physics: >= 4 Refineries sustains 3 Starports + Thor Factories
                 (or (>= enemy-cap-air-sup-inf 24.0) (>= enemy-cap-ships-inf 4.0))) ; sc2-constant: >= 24 cap-air sup or >= 4 capital ships
            3]
           [(and terran-heavy-cap-air-infra?
                 (>= workers 36) ; pro-data: >= 36 SCVs on >= 3 bases funds 2 Reactor Starports (4 concurrent Vikings)
                 (>= rdy-refineries 2)) ; physics: >= 2 Refineries sustains 2 Starports
            2]
           [else 0]))
       (define terran-mass-cap-air-war?
         (and (eq? race 'Terran)
              (or (>= enemy-cap-ships-inf 4.0) ; sc2-constant: >= 4 enemy capital ships scales 4..5 Starports
                  enemy-cap-air-dominant-inf?)))
       (define sp-combat-share
         (max 0.0 (- sp-share (ht-fl comp-mix 'medivac 0.0)))) ; physics: exclude Bio-support Medivac from Mech/Air share
       (define terran-bio-heavy?
         (and (eq? race 'Terran)
              (not enemy-cap-air-dominant-inf?)
              (not terran-mass-cap-air-war?)
              (< sp-combat-share 0.30) ; physics: < 30% Starport air-combat share excludes Viking/BC air-superiority wars
              (>= rax-share 0.28))) ; pro-data: >= 28% Bio comp share marks Bio / Bio-Tank Terran scaling to 7..8 Rax
       (define terran-mech-air-heavy?
         (and (eq? race 'Terran)
              (or terran-mass-cap-air-war?
                  enemy-cap-air-dominant-inf?
                  (and terran-cap-air-active? (< rax-share 0.28))
                  (and (not terran-bio-heavy?)
                       (>= (+ fac-share sp-combat-share) INFRA-MECH-AIR-HEAVY-SHARE)))))
       (define protoss-tech-heavy?
         (and (eq? race 'Protoss)
              (or (> protoss-cap-sg-target 0)
                  (and (>= (+ robo-share sg-share) INFRA-MECH-AIR-HEAVY-SHARE)
                       (or (>= sg-share 0.30) ; pro-data: >= 30% Stargate fleet share justifies Skytoss Gateway pacing
                           (> (count-equivalent-structures tot 'fleet-beacon) 0)
                           (and sum
                                (opponent-world-summary-requires-anti-air? sum)
                                (>= sg-share 0.22))))))) ; pro-data: >= 22% Stargate share prevents ground Robo wars classifying as Skytoss

       (define pro-prim-cap
         (if (eq? race 'Terran)
             (w69-terran-target-barracks r-bases workers sec)
             (w69-protoss-target-gateways r-bases workers sec)))
       (define prim-sym (if (eq? race 'Terran) 'barracks 'gateway))
       (define other-combat-facs
         (if (eq? race 'Terran)
             (+ (count-equivalent-structures tot 'factory)
                (count-equivalent-structures tot 'starport))
             (+ (count-equivalent-structures tot 'robotics-facility)
                (count-equivalent-structures tot 'stargate))))
       (define total-backbone-floor
         (if (and (eq? race 'Protoss) (= r-bases 3))
             7 ; pro-data: 3-base Protoss scales to >= 6..7 total production structures (>= 5 WarpGates + Robo/SG)
             (* 2 (min r-bases 3)))) ; pro-data: >= 2 * min(r_bases, 3) total combat facilities
       (define eff-prim-tot
         (max 0 (- (count-equivalent-structures tot prim-sym)
                   (if (eq? prim-sym 'gateway) proxy-gw-discount 0))))
       (define maxout-prim-amort-zero?
         (and (>= (macro-step-input-supply-used input) (- SC2-MAX-SUPPLY 8)) ; sc2-constant: >= 192/200 near-maxout cap
              (>= eff-prim-tot INFRA-MAXOUT-AMORT-HAVE-FLOOR)))
       ;; W52-P0-1B: Bound Terran Barracks smoothly by active saturated mineral-base income
       ;; (`<= ~2.4` Barracks per active saturated base + OC MULE equiv, plateauing 8-10 on 4b
       ;; and 10-12 on 5+b) and halt adding Barracks when `>= 3` slots sit idle or `supply >= 188`.
       (define rdy-ocs-inf (min 3 (count-equivalent-structures rdy 'orbital-command))) ; physics: bases 1..3 run Orbital Commands
       (define active-sat-min-bases
         (min (exact->inexact (max 1 r-bases))
              (max 1.0
                   (+ (/ (exact->inexact (max 0 (macro-step-input-mineral-harvesters input)))
                         (exact->inexact SC2-IDEAL-WORKERS-PER-MINERAL-LINE)) ; physics: 16 SCVs = 1 saturated mineral line
                      (* 0.25 (exact->inexact rdy-ocs-inf)))))) ; physics: ~0.25 base mineral flow per active Orbital Command MULE
       (define terran-rax-income-cap0
         (if (eq? race 'Terran)
             (clamp-int (inexact->exact (ceiling (* INFRA-TERRAN-RAX-PER-SAT-BASE active-sat-min-bases)))
                        (cond
                          [(and (>= r-bases 3) (>= workers 50)) 8] ; pro-data: >= 3b & >= 50 SCVs sustains 7..8 Barracks across gas Refineries
                          [(>= r-bases 2) 3] ; pro-data: >= 2..3 baseline Barracks even after heavy worker losses
                          [else 2])
                        INFRA-TERRAN-RAX-BW-CAP)
             INFRA-PRIM-PROD-BW-CAP))
       (define raw-open-inf (macro-step-input-open-slots input))
       (define rax-slots-explicit?
         (and (hash? raw-open-inf)
              (or (hash-has-key? raw-open-inf 'barracks)
                  (hash-has-key? raw-open-inf 'barracks-reactor)
                  (hash-has-key? raw-open-inf 'barracks-techlab)
                  (hash-has-key? raw-open-inf 'barracks-naked))))
       (define idle-rax-open-slots
         (if rax-slots-explicit?
             (max (ledger-open-slot-count ledger 'barracks)
                  (+ (ledger-open-slot-count ledger 'barracks-reactor)
                     (ledger-open-slot-count ledger 'barracks-techlab)
                     (ledger-open-slot-count ledger 'barracks-naked)))
             0))
       (define sink-active-bases
         (min 5 r-bases (max 1 (quotient (+ workers 7) 14)))) ; physics: active worker-fed mining bases (~14+ workers/base)
       (define macro-prim-sink-window?
         (and (>= avail-m 900.0) ; physics: >= 900M unspent mineral float triggers primary production sink scaling
              (< (macro-step-input-supply-used input) 184) ; physics: < 184/200 open supply headroom for remax production
              (>= sink-active-bases 2) ; pro-data: >= 2 active worker-fed mining bases
              (or (not (eq? race 'Terran)) (< idle-rax-open-slots 3)) ; physics: >= 3 idle open Barracks slots adds 0 extra Barracks
              (not (memq posture '(defend-worker-rush cheese-commit)))
              (not enemy-cap-air-dominant-inf?)
              (not terran-mass-cap-air-war?)
              (not (and (eq? race 'Protoss)
                        (or (>= sg-share 0.55) ; pro-data: >= 55% pure Skytoss fleet share keeps Stargate priority
                            (>= enemy-cap-air-sup-inf 18.0)))))) ; physics: >= 18 enemy capital-air supply prioritizes Stargates
       (define macro-prim-sink-target
         (if macro-prim-sink-window?
             (min (if (eq? race 'Terran) 10 12) ; pro-data: up to 8..10 Barracks or 10..12 Gateways on 4-5 bases
                  (inexact->exact (ceiling (* 2.45 (exact->inexact sink-active-bases))))) ; physics: ~2.5 primary facilities per active mining base
             0))
       (define terran-rax-near-maxout?
         (and (eq? race 'Terran)
              (>= (macro-step-input-supply-used input) INFRA-TERRAN-RAX-MAXOUT-SUP)))
       (define terran-rax-idle-saturated?
         (and (eq? race 'Terran)
              (>= eff-prim-tot (max 8 macro-prim-sink-target)) ; pro-data: scale up to 8..10 Rax under >= 900M < 184-sup macro sink before idle-slot stop
              (>= idle-rax-open-slots INFRA-TERRAN-RAX-IDLE-SLOTS)
              (< avail-m 2400.0))) ; physics: < 2400M normal/mid-bank stops Rax bloat when >= 3 slots sit idle
       (define terran-rax-stop-adding?
         (or terran-rax-near-maxout?
             terran-rax-idle-saturated?))
       ;; W54-P0-4 (`#5186466` 4-Barracks 45m lock fix): non-pure-Mech Terran (`bio-w >= 0.20` or
       ;; `factories <= 3`, excluding mass/dominant capital-air wars) maintains a continuous
       ;; active-base Barracks floor `>= floor(2.0 * active_sat_min_bases)` (~6 on 3b, ~8 on 4b),
       ;; capped cleanly by `terran-rax-income-cap` (<= 12).
       (define terran-non-pure-mech?
         (and (eq? race 'Terran)
              (not enemy-cap-air-dominant-inf?)
              (not terran-mass-cap-air-war?)
              (or (>= bio-w 0.20) ; pro-data: >= 20% Bio composition/standing-army share marks non-pure-Mech Terran
                  (<= (count-equivalent-structures tot 'factory) 3)))) ; pro-data: <= 3 Factories is Bio/Bio-Tank, not pure Mech
       ;; W64-P0-3 (#5188635 10:08 Rax #3 & 30,825M bank freeze, #5188420 4-Rax stall):
       ;; Unblock Barracks 3..5 immediately once early defend-rush clears or on >= 2b with >= 36 SCVs & >= 400M,
       ;; and scale Barracks/Starports smoothly under >= 2,000M mineral bank while supply < 192.
       (define terran-rax-3-5-unblock-floor
         (if (and terran-non-pure-mech?
                  (not (memq posture '(defend-worker-rush cheese-commit)))
                  (not maxout-prim-amort-zero?)
                  (not terran-rax-stop-adding?)
                  (>= r-bases 2))
             (cond
               [(and (>= workers 36) (>= avail-m 400.0)) 5] ; pro-data: >= 2b, >= 36 SCVs & >= 400M unblocks Barracks 3..5
               [(and (not (eq? posture 'defend-rush))
                     (or (>= r-bases 3) (>= workers 32) (>= avail-m 400.0)))
                (if (>= r-bases 3) 5 3)] ; pro-data: unblock Rax #3 (2b) / #5 (3b+) immediately when defend-rush clears
               [else 0])
             0))
       (define terran-high-bank-burst?
         (and (eq? race 'Terran)
              (>= avail-m INFRA-HIGH-BANK-BURST-MIN)
              (< (macro-step-input-supply-used input) INFRA-HIGH-BANK-BURST-MAXSUP)
              (not (memq posture '(defend-worker-rush cheese-commit)))))
       (define terran-burst-steps
         (if terran-high-bank-burst?
             (inexact->exact (floor (/ (- avail-m 1500.0) 500.0))) ; physics: +1 burst step per 500M above 1500M
             0))
       (define terran-burst-rax-floor
         (if (and terran-high-bank-burst?
                  (not enemy-cap-air-dominant-inf?) ; physics: >= 0.60 enemy capital-air share keeps Barracks <= 5 even under high-bank flush
                  (not terran-rax-stop-adding?))
             (min INFRA-TERRAN-RAX-BW-CAP
                  (+ 5 terran-burst-steps)) ; physics: 6 Rax @ 2000M, 8 @ 3000M, 10 @ 4000M, 12 @ 5000M+
             0))
       (define terran-burst-sp-floor
         (if (and terran-high-bank-burst?
                  (>= avail-g 200.0) ; physics: >= 200G bank supports extra Starport air/Medivac/Liberator throughput
                  (or (>= sp-share 0.08) ; governor-param: >= 8% Starport comp share or existing Starport scales burst Starports
                      (>= (count-equivalent-structures tot 'starport) 1)))
             (min (if (or terran-mass-cap-air-war? (>= avail-g 600.0)) 5 4) ; pro-data: 4..5 Starport burst cap under high bank
                  (+ 2 (quotient (+ terran-burst-steps 1) 2))) ; physics: 3 Starports @ 2000M, 4 @ 3000M+, 5 @ 5000M+ w/ >= 600G
             0))
       (define terran-rax-income-cap
         (if (eq? race 'Terran)
             (min INFRA-TERRAN-RAX-BW-CAP
                  (max terran-rax-income-cap0
                       terran-rax-3-5-unblock-floor
                       terran-burst-rax-floor
                       macro-prim-sink-target))
             terran-rax-income-cap0))
       (define terran-active-base-rax-floor
         (if (and terran-non-pure-mech?
                  (>= r-bases 2)
                  (or (>= workers 28) (>= avail-m 400.0)) ; pro-data: >= 2 bases & >= 28w or 400M sustains active-base Barracks floor
                  (not maxout-prim-amort-zero?)
                  (not terran-rax-stop-adding?))
             (let ([sat-floor (inexact->exact (floor (* INFRA-TERRAN-RAX-FLOOR-PER-SAT-BASE active-sat-min-bases)))])
               (min terran-rax-income-cap
                    (if (>= r-bases 3)
                        (max sat-floor ; physics: ~2.0 Barracks per active saturated mineral base (~6 on 3b, ~8 on 4b)
                             (cond
                               [(and (not terran-mech-air-heavy?)
                                     (or (and (>= r-bases 4) (>= workers 50))
                                         (>= workers 54))) ; pro-data: >= 3b & >= 54 SCVs (or 4b >= 50 SCVs) scales smoothly to 8 Barracks
                                8]
                               [(and (not terran-mech-air-heavy?) (>= workers 48)) 7] ; pro-data: >= 3b & >= 48 SCVs scales smoothly to 7 Barracks
                               [else 0]))
                        (min 3 sat-floor)))) ; pro-data: 2-base Terran holds 3-Rax backbone before 3rd CC
             0))
       (define protoss-midgame-gw-foundation?
         (and protoss-midgame-below-parity?
              (>= (+ (count-equivalent-structures tot 'robotics-facility)
                     (count-equivalent-structures tot 'stargate)
                     (count-equivalent-structures tot 'twilight-council))
                  1) ; pro-data: >= 1 tech structure open requires >= 6 Gateways foundation before branching further
              (or (>= r-bases 3) (>= workers 34)))) ; pro-data: >= 3 bases or >= 34w 2-base economy sustains 6 Gateways
       (define terran-bio-rax-surplus-floor
         (if (and terran-bio-heavy?
                  (>= r-bases 2)
                  (or (>= r-bases 3) (>= workers 34) (>= avail-m 650.0)) ; pro-data: mature 2b (>=34w) or >=3b scales Bio Barracks
                  (>= avail-m 450.0) ; physics: >= 450M mineral surplus converts bank into Bio production
                  (not maxout-prim-amort-zero?)
                  (not terran-rax-stop-adding?))
             (let ([base-bio-rax
                    (cond
                      [(>= r-bases 5) 10] ; pro-data: 5+ base Bio Terran scales to 10 Barracks
                      [(= r-bases 4)  8] ; pro-data: 4-base Bio Terran scales to 8..10 Barracks
                      [(and (= r-bases 3) (or (>= workers 52) (>= avail-m 600.0))) 8] ; pro-data: saturated/banked 3b Bio scales to 8 Barracks
                      [else           5])] ; pro-data: 2-3 base banked Bio scales to 5 Barracks
                   [surplus-extra
                    (inexact->exact (floor (/ (max 0.0 (- avail-m 450.0)) 300.0)))]) ; physics: +1 Barracks per 300M above 450M
               (min terran-rax-income-cap
                    (if (>= r-bases 4) 10 8)
                    (+ base-bio-rax surplus-extra)))
             0))
       (define prim-backbone-floor0
         (if (and (>= r-bases 2)
                  (or (>= workers 28) (>= avail-m 400.0))) ; pro-data: >= 2 bases & >= 28w enforces Gate/Rax backbone
             (cond
               [terran-mech-air-heavy?
                ;; Shift Terran slots from 8 Barracks into Starports + Factories when Fac+Starport >= 0.45!
                (cond
                  [(< rax-share 0.15) (if (>= r-bases 4) 3 2)] ; pro-data: 2..3 Barracks support when >= 85% Mech/Air
                  [(< rax-share 0.35) (min 4 (+ 2 (quotient (max 0 (- r-bases 2)) 2)))] ; pro-data: 2..4 Barracks mixed Mech/Air
                  [else               (min 5 (+ 2 (sub1 r-bases)))])]
               [protoss-tech-heavy?
                ;; W63-P0-2 + W69-P0-2: Scale 3-4b Protoss Gateway floors when not pure-Skytoss
                ;; (7..8 on 3b >= 52w, 10..12 on 4b >= 66w) and amortize mineral float (+1 Gate per
                ;; 275M > 450M, capped at pro-prim-cap) whenever supply < 188.
                (let* ([pure-skytoss? (or (>= sg-share 0.40) ; pro-data: >= 40% Stargate share is true Skytoss
                                          (>= (count-equivalent-structures tot 'stargate) 2) ; pro-data: >= 2 Stargates is active Skytoss fleet
                                          (>= enemy-cap-air-sup-inf 12.0))] ; sc2-constant: >= 12 enemy capital-air supply prioritizes Stargates & outer static defense
                       [base-gw-floor
                        (cond
                          [(>= r-bases 5) (cond
                                            [pure-skytoss? 6] ; pro-data: 6 Warp-Gates on 5b Skytoss
                                            [(>= workers 66) 12] ; pro-data: 12 Warp-Gates on 5+b >= 66w non-Skytoss
                                            [else 10])] ; pro-data: 10 Warp-Gates on 5+b non-Skytoss
                          [(= r-bases 4)  (cond
                                            [(and (not pure-skytoss?) (>= workers 66)) 10] ; pro-data: 10..12 Warp-Gates on 4b >= 66 Probes
                                            [(and (not pure-skytoss?) (>= workers 58)) 9]  ; pro-data: 9 Warp-Gates on 4b >= 58 Probes
                                            [(not pure-skytoss?) 8] ; pro-data: 8 Warp-Gates on 4 Nexuses when sg-share < 0.40
                                            [(or (>= workers 64) (>= avail-m 900.0)) 6] ; pro-data: >= 6 Warp-Gates on 4b Skytoss
                                            [else 5])]
                          [(= r-bases 3)  (cond
                                            [(and (not pure-skytoss?) (>= workers 52)) ; pro-data: >= 52 Probes 3-base saturation scales 7..8 Warp-Gates
                                             (if (>= other-combat-facs 3) 7 8)] ; pro-data: 7..8 Warp-Gates on 3b >= 52 Probes
                                            [(not pure-skytoss?) 6] ; pro-data: 6 Warp-Gates on 3 Nexuses when sg-share < 0.40
                                            [else (max 5 (- 7 other-combat-facs))])] ; pro-data: >= 5 Warp-Gates on 3b Skytoss
                          [else           3])]
                       [tech-gw-amort
                        (if (and (not pure-skytoss?) ; pro-data: pure Skytoss (>= 40% SG / >= 2 SG) preserves minerals for Stargates & outer static defense
                                 (or (>= r-bases 3) (>= avail-m 650.0)) ; pro-data: 2-base Protoss preserves 400M 3rd Nexus ahead of extra Gateways
                                 (< other-combat-facs 4) ; pro-data: < 4 Stargate+Robo tech facilities amortizes bank into Gateways
                                 (< (macro-step-input-supply-used input) INFRA-TERRAN-RAX-MAXOUT-SUP) ; sc2-constant: < 188/200 open supply amortizes mineral bank
                                 (not maxout-prim-amort-zero?))
                            (inexact->exact (floor (/ (max 0.0 (- avail-m (if (>= r-bases 3) 450.0 650.0))) 275.0))) ; physics: +1 Gateway per 275M banked above 450M (3b+) / 650M (2b)
                            0)])
                  (min (max pro-prim-cap base-gw-floor)
                       INFRA-PRIM-PROD-BW-CAP
                       (+ base-gw-floor tech-gw-amort)))]
               [else
                (let ([prim-cap (if (eq? race 'Terran) terran-rax-income-cap INFRA-PRIM-PROD-BW-CAP)]
                      [stop-now? (or maxout-prim-amort-zero? terran-rax-stop-adding?)]
                      [bb (if (eq? race 'Protoss)
                              (cond
                                [(and (>= r-bases 5) (>= workers 66)) 12] ; pro-data: 5+b >= 66 Probes ground Protoss scales to 12 Gateways
                                [(and (>= r-bases 4) (>= workers 66)) 10] ; pro-data: 4b >= 66 Probes ground Protoss scales to 10..12 Gateways
                                [(and (>= r-bases 4) (>= workers 58)) 9]  ; pro-data: 4b >= 58 Probes scales to 9 Gateways
                                [(and (>= r-bases 3) (>= workers 52)) ; pro-data: >= 52 Probes 3-base ground Protoss scales 7..8 Gateways
                                 (if (>= other-combat-facs 3) 7 8)] ; pro-data: 3b >= 52 Probes scales to 7..8 Gateways
                                [else (max (- total-backbone-floor other-combat-facs)
                                           3
                                           (+ 1 (* 2 (sub1 r-bases))))])
                              (cond
                                [(and (>= r-bases 5) (>= workers 62)) 10] ; pro-data: 5+b >= 62 SCVs Bio Terran scales to 10 Barracks
                                [(and (>= r-bases 4) (>= workers 58)) 9]  ; pro-data: 4b >= 58 SCVs Bio Terran scales to 9 Barracks
                                [(or (and (>= r-bases 4) (>= workers 50))
                                     (and (>= r-bases 3) (>= workers 54))) ; pro-data: 3b >= 54w / 4b >= 50w Bio Terran scales to 8 Barracks
                                 8]
                                [(and (>= r-bases 3) (>= workers 48)) 7]  ; pro-data: 3b >= 48 SCVs Bio Terran scales to 7 Barracks
                                [(and (>= r-bases 3) (>= workers 42)) 6]  ; pro-data: 3b >= 42 SCVs Bio Terran scales to 6 Barracks
                                [else (max (- total-backbone-floor other-combat-facs)
                                           3
                                           (+ 1 (* 2 (sub1 r-bases))))]))] ; pro-data: 3 on 2b, 6..8 on 3b, 8..9 on 4b, 9..10 on 5b
                      [amort (if (or maxout-prim-amort-zero? terran-rax-stop-adding?)
                                 0
                                 (inexact->exact
                                  (floor (/ (max 0.0 (- avail-m (if (>= r-bases 3) 450.0 600.0)))
                                            (if (>= r-bases 3) 275.0 350.0)))))]) ; physics: +1 Rax/Gate per 275M > 450M (3b+) or 350M > 600M (2b)
                  (if stop-now?
                      (min eff-prim-tot
                           prim-cap
                           (if (and (>= r-bases 5) (>= workers 54)) ; pro-data: >= 5 bases lifts empirical cap to linear base scaling
                               (max pro-prim-cap bb)
                               (min pro-prim-cap bb)))
                      (max terran-bio-rax-surplus-floor
                           (min prim-cap
                                (+ amort
                                   (if (and (>= r-bases 5) (>= workers 54)) ; pro-data: >= 5 bases lifts empirical cap to linear base scaling
                                       (max pro-prim-cap bb)
                                       (min pro-prim-cap bb)))))))])
             0))
       (define maxout-accel-active?
         (maxout-midgame-prod-accel-active? sec avail-m (macro-step-input-supply-used input) workers r-bases posture))
       (define maxout-accel-steps
         (compute-maxout-prod-accel-steps sec avail-m (macro-step-input-supply-used input) workers r-bases posture))
       (define pure-skytoss-maxout-inf?
         (and (eq? race 'Protoss)
              (or (>= sg-share 0.40) ; pro-data: >= 40% Stargate share is true Skytoss
                  (>= (count-equivalent-structures tot 'stargate) 2) ; pro-data: >= 2 Stargates is active Skytoss fleet
                  (>= enemy-cap-air-sup-inf 12.0)))) ; sc2-constant: >= 12 enemy capital-air supply prioritizes Stargates
       (define maxout-prim-accel-floor
         (if (and maxout-accel-active?
                  (not maxout-prim-amort-zero?)
                  (not terran-rax-stop-adding?))
             (cond
               [(and (eq? race 'Terran)
                     terran-non-pure-mech?
                     (not enemy-cap-air-dominant-inf?)
                     (not terran-mech-air-heavy?))
                (min terran-rax-income-cap
                     (+ (max 4 (* 2 r-bases)) maxout-accel-steps))] ; physics: 6:00..9:30 >450M accelerates Barracks toward 9:30 max-out
               [(and (eq? race 'Protoss)
                     (not pure-skytoss-maxout-inf?))
                (min INFRA-PRIM-PROD-BW-CAP
                     (+ (max 4 (* 2 r-bases)) maxout-accel-steps))] ; physics: 6:00..9:30 >450M accelerates Gateways toward 9:30 max-out
               [else 0])
             0))
       (define maxout-fac-accel-floor
         (if (and (eq? race 'Terran)
                  maxout-accel-active?
                  (>= fac-share 0.14) ; governor-param: >= 14% Factory comp share unlocks 6:00..9:30 Factory scaling
                  (or (>= avail-g 150.0) ; physics: >= 150G bank feeds accelerated Factory
                      (>= (resource-ledger-g-rate-sec ledger) 3.0))) ; physics: >= 3.0 G/s sustains 2nd/3rd Factory
             (let ([raw-mf (if (and (>= r-bases 3) (>= avail-g 200.0)) 3 2)]
                   [cap-mf (if terran-bio-tank-fac-cap terran-bio-tank-fac-cap (min 4 r-bases))])
               (min cap-mf raw-mf))
             0))
       (define prim-backbone-floor
         (max macro-prim-sink-target
              maxout-prim-accel-floor
              (cond
                [protoss-midgame-gw-foundation?
                 (max 6 prim-backbone-floor0)] ; pro-data: enforce >= 6 Gateways production foundation before 2nd tech branch
                [(or (> terran-active-base-rax-floor 0)
                     (> terran-rax-3-5-unblock-floor 0)
                     (> terran-burst-rax-floor 0))
                 (max terran-active-base-rax-floor
                      terran-rax-3-5-unblock-floor
                      terran-burst-rax-floor
                      prim-backbone-floor0)]
                [else prim-backbone-floor0])))
       (define prim-backbone-deficit?
         (or (and (eq? prim-sym 'gateway) (> proxy-gw-discount 0) (< eff-prim-tot 2))
             (< eff-prim-tot prim-backbone-floor)))
       (define tech-fac-deficit?
         (or (and (> protoss-cap-sg-target 0)
                  (< (count-equivalent-structures tot 'stargate) protoss-cap-sg-target))
             (and (> maxout-fac-accel-floor 0)
                  (< (count-equivalent-structures tot 'factory) maxout-fac-accel-floor))
             (and (> terran-heavy-gnd-fac-target 0)
                  (< (count-equivalent-structures tot 'factory) terran-heavy-gnd-fac-target))
             (and (> terran-cap-air-fac-target 0)
                  (< (count-equivalent-structures tot 'factory) terran-cap-air-fac-target))
             (and (> terran-cap-air-sp-target 0)
                  (< (count-equivalent-structures tot 'starport) terran-cap-air-sp-target))
             (and (> terran-burst-sp-floor 0)
                  (< (count-equivalent-structures tot 'starport) terran-burst-sp-floor))
             (and (> tvt-air-sp-target 0)
                  (< (count-equivalent-structures tot 'starport) tvt-air-sp-target))
             (and terran-mech-air-heavy?
                  (< (+ (count-equivalent-structures tot 'factory)
                        (count-equivalent-structures tot 'starport))
                     (if (>= r-bases 4) 7 5))) ; pro-data: >= 5..7 Factory+Starport slots under Mech/Air regime
             (and protoss-tech-heavy?
                  (< (+ (count-equivalent-structures tot 'robotics-facility)
                        (count-equivalent-structures tot 'stargate))
                     (if (>= r-bases 4) 5 3))))) ; pro-data: >= 3..5 Robo+Stargate slots under Air/Robo regime
       (define active-fac-drain-sec
         (for/fold ([d 0.0]) ([f (in-list families)])
           (+ d (* (exact->inexact (count-equivalent-structures tot f))
                   (single-facility-mineral-drain-sec f)))))
       (define bank-exceeds-drain?
         (or (> r-m (* 1.15 (max 3.5 active-fac-drain-sec))) ; physics: income exceeds active facility mineral burn
             (>= avail-m (* 28.0 (max 4.0 active-fac-drain-sec))))) ; physics: >= 28s unspent mineral bank vs drain
       (when (or (>= g-infra INFRA-GOAL-SCALE-FLOOR)
                 bank-exceeds-drain?
                 prim-backbone-deficit?
                 tech-fac-deficit?)
         (define family-min-weights
           (for/hasheq ([f (in-list families)])
             (define fw
               (for/fold ([s 0.0]) ([(u w) (in-hash comp-mix)])
                 (define u-canon (if (eq? u 'viking) 'viking-fighter u))
                 (define node (lookup-sc2-tech-node u-canon))
                 (cond
                   [(and (eq? f 'gateway) (eq? u-canon 'archon))
                    (+ s (* w (/ 100.0 32.0)))] ; physics: 2x 50M High Templar / 32s Warp Gate cycle
                   [(and node (eq? (sc2-tech-node-producer-slot node) f))
                    (define cyc-sec
                      (if (and (eq? f 'gateway) (memq 'warp-gate-research r-upgs))
                          23.0 ; physics: ~23s Warp Gate cooldown cycle
                          (max 12.0 (/ (exact->inexact (sc2-tech-node-build-frames node))
                                       SC2-FASTER-FPS))))
                    (+ s (* w (/ (exact->inexact (max 50 (sc2-tech-node-min-cost node))) cyc-sec)))]
                   [else s])))
             (values f fw)))
         (define tot-fw
           (max 1e-6 (for/fold ([s 0.0]) ([v (in-hash-values family-min-weights)]) (+ s v))))
         (define high-min-overflow?
           (>= avail-m 450.0)) ; physics: >= 450M unspent mineral float expands primary Gate/Rax sink
         (define surge-bank-flush?
           (and (>= avail-m 1800.0) ; physics: >= 1800M bank surge converts float into siege-breaker facilities
                (< (macro-step-input-supply-used input) SC2-MAX-SUPPLY))) ; sc2-constant: < 200 max supply

         ;; Order tech families ahead of primary Barracks/Gateways when Mech/Air or Air/Robo heavy
         ;; so Starports/Factories/Stargates/Robos claim mineral+gas liquidity before surplus Rax/Gates!
         (define sit-fac-ht
           (pro-situational-facility-shares-at
            race enemy-race frame
            #:situation (cond
                          [(or (eq? posture 'anti-turtle)
                               terran-mech-air-heavy?
                               (>= sg-share 0.40)) ; pro-data: >= 40% Stargate share tracks capital-air-turtle curve
                           'capital-air-turtle]
                          [(eq? posture 'defend-rush) 'two-base-timing]
                          [else 'macro-3base])))
         (define ordered-families
           (cond
             [(and pvz-anti-muta-infra?
                   (> protoss-cap-sg-target 0)
                   (< (count-equivalent-structures tot 'stargate) protoss-cap-sg-target)) ; physics: W61-P0-2E prioritize Stargate + Gateways vs Spire/Mutalisks (#5189894)
              '(stargate gateway robotics-facility)]
             [(and protoss-midgame-below-parity? (< eff-prim-tot 6)) ; pro-data: build >= 6 Gateways foundation before secondary tech
              '(gateway robotics-facility stargate)]
             [(or terran-mech-air-heavy? terran-heavy-cap-air-infra?) '(starport factory barracks)]
             [(and (> tvt-air-sp-target 0)
                   (< (count-equivalent-structures tot 'starport) tvt-air-sp-target))
              '(starport factory barracks)]
             [(and (> terran-heavy-gnd-fac-target 0)
                   (< (count-equivalent-structures tot 'factory) terran-heavy-gnd-fac-target))
              '(factory starport barracks)]
             [protoss-tech-heavy?    '(stargate robotics-facility gateway)]
             [else                   families]))

         (define family-drains
           (for/hasheq ([f (in-list families)])
             (define-values (md gd) (single-facility-drain-sec f comp-mix r-upgs))
             (values f (cons md gd))))
         (define family-gas-weights
           (for/hasheq ([f (in-list families)])
             (define gd (cdr (hash-ref family-drains f (cons 4.5 0.0))))
             (values f (* (family-comp-share f) gd))))
         (define tot-gw
           (max 1e-6 (for/fold ([s 0.0]) ([v (in-hash-values family-gas-weights)]) (+ s v))))
         (define gas-starved-min-surplus?
           (and (not terran-cap-air-active?) ; physics: never dump minerals into 10 Barracks when enemy capital air is active
                (>= avail-m 450.0)
                (< avail-g INFRA-GAS-BANK-FLUSH-PIVOT))) ; physics: >= 450M post-expand bank while gas is unbanked (< 180G) routes mineral flush to Rax/Gates

         (for ([f (in-list ordered-families)])
           (define phi0 (/ (ht-fl family-min-weights f 0.0) tot-fw))
           (define comp-f-share (family-comp-share f))
           ;; Only redirect >= 500M mineral float into Barracks/Gateways when NOT starving a
           ;; Mech/Air or Air/Robo tech transition (unless gas-starved or >= 1100M overflow)!
           (define allow-prim-float-redirect?
             (cond
               [(> macro-prim-sink-target 0) #t]
               [terran-mech-air-heavy?
                (and (not enemy-cap-air-dominant-inf?)
                     (or surge-bank-flush?
                         gas-starved-min-surplus?))] ; physics: gas-starved mineral surplus flushes into Barracks unless enemy capital air >= 0.60
               [protoss-tech-heavy?
                (or surge-bank-flush?
                    (and (>= r-bases 3)
                         (not (and (> protoss-cap-sg-target 0)
                                   (< (count-equivalent-structures tot 'stargate) protoss-cap-sg-target)))
                         (>= avail-m 500.0)) ; physics: >= 500M float on >= 3b scales Gateways to 3*r_bases once Stargate target met
                    (>= avail-m 900.0) ; physics: >= 900M overflow funds Warp-Gate buffer alongside Robo/Stargate
                    (< (resource-ledger-avail-gas ledger) 100))] ; physics: < 100G gas-starved dump
               [else #t]))
           (define phi
             (cond
               [(and high-min-overflow? (memq f '(barracks gateway)) allow-prim-float-redirect?)
                (max phi0
                     (cond
                       [(or surge-bank-flush? gas-starved-min-surplus?) 0.85] ; governor-param: 0.85 mineral-flush sink when gas-capped
                       [terran-mech-air-heavy? 0.40] ; governor-param: <= 0.40 Rax share under Vespene-fed Mech/Air
                       [protoss-tech-heavy?    0.60] ; governor-param: <= 0.60 Gate share under Air/Robo
                       [else                0.75]))]
               [(and (memq f '(starport factory stargate robotics-facility)) (>= comp-f-share 0.25))
                (max phi0 comp-f-share)]
               [else phi0]))
           (define fd-pair (hash-ref family-drains f (cons 4.5 0.0)))
           (define m-single (car fd-pair))
           (define g-single (cdr fd-pair))
           (define gw-proxy-disc (if (eq? f 'gateway) proxy-gw-discount 0))
           (define same-step-fac
             (+ (for/sum ([r (in-list (ledger-committed-requests ledger))]
                          #:when (eq? (ledger-request-id r) f))
                  (ledger-request-count r))
                (for/sum ([rv (in-list (resource-ledger-reservations ledger))]
                          #:when (eq? (ledger-request-id (ledger-reservation-req rv)) f))
                  (ledger-request-count (ledger-reservation-req rv)))))
           (define have-tot (+ (max 0 (- (count-equivalent-structures tot f) gw-proxy-disc)) same-step-fac))
           (define maxout-prim-have10?
             (or (and (eq? f 'barracks) terran-rax-stop-adding?)
                 (and (memq f '(barracks gateway))
                      (>= (macro-step-input-supply-used input) (- SC2-MAX-SUPPLY 8)) ; sc2-constant: >= 192/200 cap
                      (>= have-tot INFRA-MAXOUT-AMORT-HAVE-FLOOR))))
           (define f-prim-bw-cap
             (if (eq? f 'barracks) terran-rax-income-cap INFRA-PRIM-PROD-BW-CAP))
           (define bank-amort-prim-facs
             (if (and (memq f '(barracks gateway))
                      allow-prim-float-redirect?
                      (not maxout-prim-have10?))
                 (min (max 0 (- f-prim-bw-cap have-tot))
                      (max (if maxout-accel-active? maxout-accel-steps 0)
                           (inexact->exact
                            (floor (/ (max 0.0 (- avail-m (if (>= r-bases 3) 450.0 600.0)))
                                      (if (>= r-bases 3) 275.0 350.0)))))) ; physics: +1 Rax/Gate per 275M > 450M (3b+) or 350M > 600M (2b)
                 0))
           (define mineral-flow-cap
             (+ (inexact->exact
                 (ceiling (/ (* INFRA-THROUGHPUT-HEADROOM phi (max 0.0 (- r-m m-worker-sec))) m-single)))
                (if maxout-prim-have10?
                    0
                    (max bank-amort-prim-facs
                         (inexact->exact
                          (floor (/ (* phi bank-flush-sec) m-single)))))))
           ;; Vespene Stoichiometry Ceiling (`VespeneFlowCap_f`): applies to Vespene-dependent tech
           ;; facilities (`factory`, `starport`, `robotics-facility`, `stargate` when `g-single >= 0.85 G/s`).
           ;; Mineral bank flush NEVER inflates `g-combat-avail` (`#5175427` 9-Starport & `#5175397` 4-Robo fix!).
           (define psi-g
             (max comp-f-share (/ (ht-fl family-gas-weights f 0.0) tot-gw)))
           (define vespene-flow-cap
             (if (and (memq f '(factory starport robotics-facility stargate))
                      (>= g-single INFRA-LOW-GAS-DRAIN-FLOOR))
                 (max (if (and (eq? f 'starport) terran-cap-air-active? (>= rdy-refineries 2)) 2 0) ; physics: >= 2 Refineries sustains >= 2 Starports vs capital air
                      (if (eq? f 'starport) (max tvt-air-sp-target terran-cap-air-sp-target terran-burst-sp-floor) 0)
                      (if (eq? f 'factory) (max terran-heavy-gnd-fac-target terran-cap-air-fac-target maxout-fac-accel-floor) 0)
                      (if (eq? f 'stargate) protoss-cap-sg-target 0)
                      (if (>= comp-f-share 0.08) 1 0) ; physics: >= 8% share unlocks 1st facility if >= 1 geyser active
                      (inexact->exact
                       (ceiling (/ (* INFRA-THROUGHPUT-HEADROOM psi-g g-combat-avail)
                                   (max 0.01 g-single)))))
                 999)) ; physics: mineral-dominant Barracks/Gateways/Hellion-Fac are unconstrained by Vespene
           (define raw-n (min mineral-flow-cap vespene-flow-cap))
           (define terran-pre6m-fac-hold?
             (and (eq? race 'Terran)
                  (< sec 362.0) ; pro-data: < 6:02 (362s) fills 3-Rax + 1-Fac + 1-Starport production before extra facilities
                  (< ally-sup 28.0) ; pro-data: < 28.0 combat supply prioritizes standing army before 4th+ Rax / 2nd Factory
                  (< avail-m 500.0) ; physics: >= 500M surplus mineral float still scales facilities
                  (not enemy-air-combat-or-tech-inf?)))
           (define f-max
             (cond
               [(eq? f 'barracks)
                (cond
                  [terran-rax-stop-adding? have-tot] ; physics: >= 3 idle Rax slots or supply >= 188 never adds Barracks
                  [terran-pre6m-fac-hold? 3] ; pro-data: hold at 3 Barracks before 6:00 while < 28 combat supply & < 500M
                  [enemy-cap-air-dominant-inf?
                   (max 3 (min (if (> terran-burst-rax-floor 0) terran-burst-rax-floor 5)
                               (max terran-burst-rax-floor (add1 prim-backbone-floor))))] ; pro-data: keep Barracks <= 5 normally, <= 8 on >= 2000M bank
                  [(and terran-mech-air-heavy?
                        (<= macro-prim-sink-target 0)
                        (not terran-non-pure-mech?)
                        (or terran-cap-air-active? (< rax-share 0.25))
                        (not surge-bank-flush?)
                        (not gas-starved-min-surplus?)) ; physics: cap Barracks at <= 3..4 only when pure-Mech or mass capital-air dominates
                   (max 3 (min 4 prim-backbone-floor))] ; pro-data: cap Barracks at <= 3..4 when >= 75% pure-Mech or mass capital air
                  [else
                   (if maxout-prim-have10?
                       have-tot
                       (min terran-rax-income-cap
                            (max macro-prim-sink-target
                                 terran-rax-3-5-unblock-floor
                                 terran-burst-rax-floor
                                 (+ (max pro-prim-cap (* 4 r-bases)) bank-amort-prim-facs))))])]
               [(eq? f 'gateway)
                (if maxout-prim-have10?
                    have-tot
                    (min INFRA-PRIM-PROD-BW-CAP
                         (max macro-prim-sink-target
                              (if (and protoss-tech-heavy? (< avail-m 1100.0) (not surge-bank-flush?))
                                  (if (>= r-bases 3)
                                      (max (* 3 r-bases) (+ prim-backbone-floor 2)) ; pro-data: >= 3-base Protoss scales Gateways to 3 * r_bases (8..10+ WarpGates)
                                      (max 6 (+ prim-backbone-floor 2))) ; pro-data: bounded 2-base Warp-Gate count when Air/Robo heavy
                                  (+ (max pro-prim-cap (* 4 r-bases)) bank-amort-prim-facs)))))]
               [(and (eq? f 'starport) terran-mass-cap-air-war?)
                (min 6 (+ r-bases 2))] ; pro-data: up to 5-6 Starports vs mass capital-air fleet (>= 4 capital ships / >= 60% cap-air)
               [(and (eq? f 'starport) (or terran-heavy-air-war? (> terran-cap-air-sp-target 2)))
                (max 3 terran-burst-sp-floor)] ; pro-data: cap Terran Starports at 3 during heavy air war (or burst cap >= 2000M)
               [(eq? f 'starport)
                (max 2 terran-burst-sp-floor)] ; pro-data: cap Terran Starports at 2 normally, lifted smoothly under >= 2000M bank burst
               [(and (eq? f 'factory) terran-pre6m-fac-hold? (< comp-f-share 0.55)) 1] ; pro-data: hold at 1 Factory before 6:00 outside pure Mech
               [(and (eq? f 'factory) (or terran-mech-air-heavy? (> terran-heavy-gnd-fac-target 0) (> terran-cap-air-fac-target 0) (>= comp-f-share 0.30)))
                (let ([raw-fm (min 4 (add1 r-bases))]) ; pro-data: up to 3..4 Factories for Thor/Tank production
                  (if terran-bio-tank-fac-cap (min terran-bio-tank-fac-cap raw-fm) raw-fm))]
               [(eq? f 'factory)
                (let ([raw-fm (min 3 (max 2 r-bases))]) ; physics: cap Factory at <= 3 outside heavy Mech/Tank/Air
                  (if terran-bio-tank-fac-cap (min terran-bio-tank-fac-cap raw-fm) raw-fm))]
               [(and (eq? f 'stargate) (or protoss-tech-heavy? (>= comp-f-share 0.35)))
                (min 5 (add1 r-bases))] ; pro-data: up to 4 Stargates on 3b, 5 on 4+b vs capital air
               [(and (>= r-bases 4)
                     (or (>= (resource-ledger-avail-gas ledger) 400)
                         (>= comp-f-share 0.45))) ; pro-data: 4+ bases & >= 400G or >= 45% share unlocks 4th tech fac
                4]
               [else (min 3 (max 2 r-bases))])) ; physics: cap Robo/Stargate/Factory at <=3 otherwise
           (define sit-fac-floor
             (if (and (>= r-bases 3) (>= workers 44) (or terran-mech-air-heavy? protoss-tech-heavy?)) ; pro-data: >= 3b & 44w unlocks empirical situation facility floor
                 (case f
                   [(starport)          (if terran-heavy-air-war?
                                            (inexact->exact (floor (ht-fl sit-fac-ht 'starport-count 0.0)))
                                            0)]
                   [(factory)           (inexact->exact (floor (ht-fl sit-fac-ht 'factory-count 0.0)))]
                   [(stargate)          (if (>= comp-f-share 0.25)
                                            (inexact->exact (floor (ht-fl sit-fac-ht 'stargate-count 0.0)))
                                            0)]
                   [(robotics-facility) (if (>= comp-f-share 0.25)
                                            (inexact->exact (floor (ht-fl sit-fac-ht 'robo-count 0.0)))
                                            0)]
                   [else 0])
                 0))
           (define tech-fac-floor
             (max sit-fac-floor
                  (case f
                    [(starport)
                     (max (if (and terran-cap-air-active? (>= rdy-refineries 2)) 2 0) ; physics: >= 2 Refineries guarantees >= 2 Starports vs capital air
                          tvt-air-sp-target
                          terran-cap-air-sp-target
                          terran-burst-sp-floor
                          (cond
                            [(and terran-mass-cap-air-war?
                                  (>= comp-f-share 0.30)
                                  (>= r-bases 4)
                                  (>= workers 48)) ; pro-data: >= 48w on 4+ bases unlocks 4..5 Starports vs mass capital air
                             (if (>= comp-f-share 0.42) 5 4)]
                            [(and terran-mass-cap-air-war?
                                  (>= comp-f-share 0.25)
                                  (>= r-bases 3)
                                  (>= workers 42)) ; pro-data: >= 42w on 3 bases unlocks 3..4 Starports vs mass capital air
                             (if (>= comp-f-share 0.40) 4 3)]
                            [(and terran-heavy-air-war?
                                  (>= comp-f-share 0.25)
                                  (>= r-bases 3)
                                  (>= workers 42)) ; pro-data: >= 42w on >= 3b unlocks 3rd Starport during heavy air-combat war
                             3]
                            [(and (>= comp-f-share 0.30) (>= r-bases 2) (>= workers 34)) 2] ; pro-data: 2-base 2-Starport air support
                            [(and (>= r-bases 3) (>= workers 48) (>= sec 390.0) (>= comp-f-share 0.22)
                                  (or (>= (resource-ledger-avail-gas ledger) 100) (>= (resource-ledger-g-rate-sec ledger) 3.0)))
                             2]
                            [else 0]))]
                    [(factory)
                     (let ([raw-fac-floor
                            (max terran-heavy-gnd-fac-target
                                 terran-cap-air-fac-target
                                 maxout-fac-accel-floor
                                 (cond
                                   [(and terran-mech-air-heavy? (>= comp-f-share 0.28) (>= r-bases 4) (>= workers 48)) 3] ; pro-data: 3 Factories on 4+b
                                   [(and terran-mech-air-heavy? (>= comp-f-share 0.42) (>= r-bases 3) (>= workers 46)) 3] ; pro-data: 3 Factories heavy Thor/Mech
                                   [(and (>= comp-f-share 0.18) ; pro-data: >= 18% Tank/Factory share on 4+b Bio-Tank with >= 5 Rax unlocks 3rd Factory
                                         (>= r-bases 4)
                                         (>= workers 52) ; pro-data: >= 52 SCVs on 4+ bases sustains 3 Tank Factories + Bio/Starport
                                         (>= rdy-refineries 5)
                                         (>= (count-equivalent-structures tot 'barracks) 5))
                                    3]
                                   [(and (or terran-mech-air-heavy? (>= comp-f-share 0.18)) ; pro-data: >= 18% Tank/Factory share unlocks 2nd Factory on 3+b
                                         (>= comp-f-share 0.16)
                                         (>= r-bases 3)
                                         (>= workers 42)) ; pro-data: >= 42w on 3+ bases unlocks 2nd Factory for Thor/Tank
                                    2]
                                   [else 0]))])
                       (if terran-bio-tank-fac-cap
                           (min terran-bio-tank-fac-cap raw-fac-floor)
                           raw-fac-floor))]
                    [(stargate)
                     (max protoss-cap-sg-target
                          (cond
                            [(and (>= comp-f-share 0.48) (>= r-bases 4) (>= workers 50)) 4] ; pro-data: 4 Stargates on 4+ bases
                            [(and (>= comp-f-share 0.38) (>= r-bases 3) (>= workers 42)) 3] ; pro-data: 3 Stargates on 3+ bases
                            [(and (>= comp-f-share 0.22) (>= r-bases 2) (>= workers 34)) 2] ; pro-data: 2 Stargates air counter
                            [else 0]))]
                    [(robotics-facility)
                     (cond
                       [(and (>= comp-f-share 0.45) (>= r-bases 4) (>= workers 52)) 3] ; pro-data: 3 Robos on 4+ bases
                       [(and (>= comp-f-share 0.55) (>= r-bases 3) (>= workers 48) (>= (resource-ledger-avail-gas ledger) 250)) 3]
                       [(and (>= comp-f-share 0.18) (>= r-bases 3) (>= workers 44)) 2] ; pro-data: 2 Robos on 3+ bases
                       [else 0])]
                    [else 0])))
           (define f-min
             (cond
               [(memq f '(barracks gateway))
                (let ([raw-fmin
                       (max (if (> gw-proxy-disc 0) 2 0) ; pro-data: rebuild >= 2 home Gateways when unescorted proxies excluded
                            (cond
                              [(> prim-backbone-floor 0) prim-backbone-floor]
                              [(> phi 0.10) 1] ; governor-param: > 0.10 comp share keeps >= 1 Gate/Rax pre-32w
                              [else 0]))])
                  (if maxout-prim-have10? (min f-max raw-fmin) raw-fmin))]
               [else (min f-max tech-fac-floor vespene-flow-cap)]))
           (define max-prim-cap
             (if (memq f '(barracks gateway))
                 (min f-prim-bw-cap (+ (* 4 r-bases) bank-amort-prim-facs 8))
                 (+ (* 4 r-bases) bank-amort-prim-facs 8))) ; physics: continuous base+bank facility bound within income/200-cap bandwidth
           (define protoss-secondary-tech-throttled?
             (or (and terran-reaper-rush-inf?
                      (eq? f 'starport)) ; physics: W65-P0-2 defer Starport until >= 6 Marines + >= 4 Hellions (or Cyclone) vs 3-Rax Reaper
                 (and protoss-reaper-rush-inf?
                      (not enemy-air-combat-or-tech-inf?)
                      (eq? f 'stargate)) ; physics: W65-P0-2 defer unguarded Stargate greed until >= 6 Stalkers/Adepts vs >= 3 early Reapers
                 (protoss-early-tech-throttled? race frame ally-sup tot f
                                                #:confirmed-cloak-threat? enemy-confirmed-cloak-inf?
                                                #:confirmed-air-threat? enemy-air-combat-or-tech-inf?
                                                #:avail-min (max (macro-step-input-minerals input)
                                                           (resource-ledger-avail-min ledger)))
                 (and protoss-midgame-below-parity?
                      (< eff-prim-tot 6) ; pro-data: require >= 6 Gateways before 2nd Robo or 2nd independent tech branch
                      (or (and (eq? f 'stargate)
                               (> (count-equivalent-structures tot 'robotics-facility) 0))
                          (and (eq? f 'robotics-facility)
                               (>= have-tot 1))))))
           (define n-star
             (if protoss-secondary-tech-throttled?
                 have-tot
                 (clamp-int raw-n f-min (min max-prim-cap f-max vespene-flow-cap))))
           (define have-rdy (max 0 (- (count-equivalent-structures rdy f) gw-proxy-disc)))
           (define pend (max 0 (- have-tot have-rdy)))
           (define max-pend
             (cond
               [surge-bank-flush? (max 3 (min 5 (add1 (quotient bank-amort-prim-facs 2))))] ; physics: bank-scaled concurrent builds
               [(and (memq f '(barracks gateway)) (< have-tot f-min) (>= avail-m (if (>= r-bases 3) 450.0 1200.0))) 3] ; physics: >= 450M (3b+) / 1200M (2b) bank recovers starved Rax/Gate backbone 3-wide
               [(and (memq f '(barracks gateway)) (>= r-bases 3) (< have-tot n-star) (>= avail-m 900.0)) 3] ; physics: >= 900M float on 3b+ drains 3-wide into Rax/Gateways even post-9:30
               [(and maxout-accel-active? (memq f '(barracks gateway))) (max 2 (min 3 maxout-accel-steps))] ; physics: 6:00..9:30 >450M builds 2..3 concurrent Rax/Gates
               [(>= avail-m INFRA-BANK-FLUSH-PIVOT-MIN) INFRA-MAX-PENDING-PER-FAMILY]
               [else 1]))
           (when (and (< have-tot n-star)
                      (< pend max-pend)
                      (not (and (eq? f 'barracks) terran-rax-stop-adding?))
                      (tech-prereqs-ready? f rdy units r-upgs))
             (define fnode (lookup-sc2-tech-node f))
             (define skip-pure-gnd-sg-hold?
               (and (eq? f 'gateway)
                    (protoss-pure-ground-post-sg-opener? input owm sum units)))
             ;; Preserve >= 150G gas liquidity on 2 bases (`econ-14`), relaxing to 0..50G when scaling
             ;; demanded >= 3-base Starport/Factory/Stargate/Robo tech floors (`< f-min`)!
             (define gas-cost (sc2-tech-node-gas-cost fnode))
             (define has-open-high-gas-slot?
               (> (+ (ledger-open-slot-count ledger 'factory-techlab)
                     (ledger-open-slot-count ledger 'starport-techlab)
                     (ledger-open-slot-count ledger 'robotics-facility)
                     (if skip-pure-gnd-sg-hold? 0 (ledger-open-slot-count ledger 'stargate)))
                  0))
             (define req-gas-buf
               (cond
                 [surge-bank-flush? 50] ; physics: >= 1800M bank surge needs minimal 50G buffer
                 [(and (eq? f 'starport)
                       (or (and terran-cap-air-active? (< have-tot 2))
                           (and (> tvt-air-sp-target 0) (< have-tot tvt-air-sp-target))))
                  (if has-open-high-gas-slot? 25 0)] ; physics: 0..25G buffer unlocks 2nd Starport promptly vs capital air / TvT air war
                 [(and (eq? f 'factory) (> terran-heavy-gnd-fac-target 0) (< have-tot terran-heavy-gnd-fac-target))
                  (if has-open-high-gas-slot? 25 0)] ; physics: 0..25G buffer unlocks 2nd-3rd Factory promptly vs heavy armored/siege ground
                 [(and (eq? f 'factory) (> maxout-fac-accel-floor 0) (< have-tot maxout-fac-accel-floor))
                  50] ; physics: 50G buffer accelerates 2nd/3rd Factory during 6:00..9:30 >450M max-out window
                 [(and (>= r-bases 3) (< have-tot f-min) (not has-open-high-gas-slot?)) 0] ; physics: all tech slots busy -> spend surplus gas on next fac
                 [(and (>= r-bases 3) (< have-tot f-min)) 50] ; physics: 50G buffer unlocks 3rd-5th Starport / 2nd-4th Stargate
                 [(and (>= r-bases 3) (= have-tot 1) (>= tech-fac-floor 2)) 100] ; physics: 100G buffer unlocks 2nd Fac/Robo on 3b
                 [else 150])) ; physics: 150G reserve keeps ready 2-base TechLab/Stargate fed
             (define gas-liquidity-ok?
               (or (= gas-cost 0)
                   (and (= have-tot 0) (not has-open-high-gas-slot?))
                   (>= (resource-ledger-avail-gas ledger) (+ gas-cost req-gas-buf))))
             (define starved-prim-backbone?
               (and (memq f '(barracks gateway))
                    (< have-tot f-min)
                    (not (and (eq? f 'gateway)
                              (>= have-tot 6) ; pro-data: >= 6 Gateways preserves 275M Immortal liquidity when open Robo already has >= 100G
                              (> (ledger-open-slot-count ledger 'robotics-facility) 0)
                              (>= (resource-ledger-avail-gas ledger) 100)
                              (< (resource-ledger-avail-min ledger) 425))))) ; sc2-constant: 150M Gateway + 275M Immortal (lowered from 600M)
             (define open-sg-cap-hm
               (if (and (eq? f 'gateway)
                        (= gw-proxy-disc 0)
                        (not skip-pure-gnd-sg-hold?)
                        (not (and starved-prim-backbone? (not pure-skytoss-maxout-inf?)))
                        protoss-tech-heavy?
                        (> (ledger-open-slot-count ledger 'stargate) 0)
                        (>= (resource-ledger-avail-gas ledger) 150)) ; physics: >= 150G ready for Tempest/VoidRay on open Stargate
                   250 ; physics: reserve 250M for ready Stargate unit before extra Gateway
                   0))
             (define min-liquidity-ok?
               (and (or (= open-sg-cap-hm 0)
                        (>= (resource-ledger-avail-min ledger)
                            (+ (sc2-tech-node-min-cost fnode) open-sg-cap-hm)))
                    (or (= have-tot 0)
                        starved-prim-backbone?
                        (not has-open-high-gas-slot?)
                        (< (resource-ledger-avail-gas ledger) 100) ; physics: < 100G means high-gas slot is gas-waiting anyway
                        (>= (resource-ledger-avail-min ledger)
                            (+ (sc2-tech-node-min-cost fnode)
                               (if (> (ledger-open-slot-count ledger 'robotics-facility) 0) 275 150)))))) ; sc2-constant: 275M Immortal / 150M Siege Tank reserve
             (define want-cap-sp2-early?
               (or (and (eq? f 'starport)
                        terran-cap-air-active?
                        (< have-tot 2)
                        (>= rdy-refineries 2) ; physics: >= 2 Refineries sustains 2nd Starport commit/escrow vs capital air
                        (= pend 0))
                   (and (eq? f 'starport)
                        (> tvt-air-sp-target 0)
                        (< have-tot tvt-air-sp-target)
                        (= pend 0))
                   (and (eq? f 'factory)
                        (> terran-heavy-gnd-fac-target 0)
                        (< have-tot terran-heavy-gnd-fac-target)
                        (= pend 0))
                   (and (eq? f 'stargate)
                        (> protoss-cap-sg-target 0)
                        (< have-tot protoss-cap-sg-target)
                        (or (= pend 0)
                            (and (>= avail-m 300.0) (>= avail-g 300.0)))))) ; physics: >= 300M/300G funds concurrent Stargate #2-#3 vs BC/capital air
             (define unbreached-3b-defend-backbone-ok?
               (and (eq? posture 'defend-rush)
                    (>= r-bases 3) ; pro-data: >= 3 ready bases sustains 150M backbone facility escrow
                    (>= workers 50) ; pro-data: >= 50 workers 3-base economy sustains 7..8 Rax / 8..10 Gates
                    (not (and (frame-perception? fp) (fp-enemy-near-th-26? fp)))))
             (define want-backbone-res?
               (and allow-backbone-reserve?
                    (memq f '(barracks gateway))
                    (= pend 0)
                    (<= (length (resource-ledger-reservations ledger)) 1)
                    (or (not (memq posture '(defend-worker-rush defend-rush)))
                        unbreached-3b-defend-backbone-ok?)
                    (or (< have-tot f-min)
                        (and (>= (resource-ledger-avail-gas ledger) 400) ; physics: >= 400G float with 0 open primary slots
                             (= (ledger-open-slot-count ledger f) 0)))
                    (<= (/ (max 0.0 (- (exact->inexact (sc2-tech-node-min-cost fnode))
                                       (exact->inexact (resource-ledger-avail-min ledger))))
                           (max 4.0 r-m))
                        INFRA-BACKBONE-RESERVE-SEC)))
             (cond
               [(or (and gas-liquidity-ok? min-liquidity-ok?)
                    want-cap-sp2-early?)
                (define-values (fac-stall-fr fac-escrow-cooldown?)
                  (if (eq? f 'factory)
                      (track-terran-fac-stall!
                       (or owm bo-front (and (hash? (macro-step-input-anchors-xy input))
                                             (macro-step-input-anchors-xy input)))
                       have-tot frame)
                      (values 0 #f)))
                (define fac-spillover-xy
                  (and (eq? f 'factory)
                       (or (and (>= r-bases 3) (>= have-tot 2)) ; physics: spill Factory #3+ out of crowded Main onto Natural/3rd
                           (>= fac-stall-fr INFRA-FAC-SPILLOVER-STALL-FR))
                       (resolve-terran-factory-spillover-xy input fp have-tot fac-stall-fr)))
                (define tier
                  (if (or want-cap-sp2-early?
                          (and (> gw-proxy-disc 0) (< have-tot 2))
                          (and (eq? f 'gateway) protoss-midgame-gw-foundation? (not pure-skytoss-maxout-inf?) (< have-tot 6)) ; pro-data: >=6 Gateways foundation on 3b+/34+w ground-macro commits ahead of T2-macro bloat
                          (and starved-prim-backbone? (>= avail-m 1200.0))) ; physics: >= 1200M bank with starved Rax/Gate backbone promotes to T1-core
                      'T1-core
                      'T2-macro))
                (define freq
                  (ledger-request f
                                  'infra
                                  tier
                                  'build
                                  (sc2-tech-node-min-cost fnode)
                                  gas-cost
                                  0
                                  'worker
                                  0.0
                                  1
                                  (or (and (> gw-proxy-disc 0) home-gw-hint-xy)
                                      fac-spillover-xy)
                                  'facility-throughput-scale))
                (define committed-fac1 (ledger-try-commit! ledger freq))
                (cond
                  [committed-fac1
                   ;; W69-P0-2: Active bank-drain concurrency for primary Gateways/Barracks so
                   ;; >= 700M..1,000M+ mineral floats commit 2..3 concurrent facilities immediately!
                   (when (and (memq f '(barracks gateway))
                              (>= r-bases 3)
                              (>= avail-m (if starved-prim-backbone? 450.0 550.0))) ; physics: >= 450M starved backbone / >= 550M float funds 2 concurrent 150M Gateways/Barracks
                     (define extra-allowed
                       (min (max 0 (- n-star (add1 have-tot)))
                            (max 0 (- max-pend (add1 pend)))
                            (if (>= avail-m 1000.0) 2 1))) ; physics: up to 3 total @ >= 1000M, 2 total @ >= 450..550M
                     (let loop-extra ([rem extra-allowed])
                       (when (and (> rem 0)
                                  (>= (resource-ledger-avail-min ledger)
                                      (+ (sc2-tech-node-min-cost fnode)
                                         (if starved-prim-backbone? 150 250)))) ; physics: keep >= 150M liquidity on starved Rax/Gate backbone, >= 250M otherwise
                         (when (ledger-try-commit! ledger freq)
                           (loop-extra (sub1 rem))))))]
                  [else
                   (define fac-escrow-ok?
                     (and (not fac-escrow-cooldown?)
                          (not (refusal-active? (resource-ledger-physical-refusals ledger) 'factory frame))
                          (<= (/ (max 0.0 (- (exact->inexact (sc2-tech-node-min-cost fnode))
                                             (exact->inexact (resource-ledger-avail-min ledger))))
                                 (max 4.0 r-m))
                              INFRA-FAC-ESCROW-MAX-ETA-SEC)
                          (or (= gas-cost 0)
                              (>= (resource-ledger-avail-gas ledger) gas-cost)
                              (and (> (resource-ledger-g-rate-sec ledger) 0.5) ; physics: > 0.5 G/s confirms active gas mining
                                   (<= (/ (max 0.0 (- (exact->inexact gas-cost)
                                                      (exact->inexact (resource-ledger-avail-gas ledger))))
                                          (resource-ledger-g-rate-sec ledger))
                                       INFRA-FAC-ESCROW-MAX-ETA-SEC)))))
                   (define want-cap-sp2-res?
                     (and (= pend 0)
                          (or (and (eq? f 'starport)
                                   (<= (length (resource-ledger-reservations ledger)) 2)
                                   (or (and terran-cap-air-active?
                                            (< have-tot 2)
                                            (>= rdy-refineries 2)) ; physics: >= 2 Refineries sustains 2nd Starport escrow vs capital air
                                       (and (> tvt-air-sp-target 0)
                                            (< have-tot tvt-air-sp-target))))
                              (and (eq? f 'factory)
                                   fac-escrow-ok?
                                   (<= (length (resource-ledger-reservations ledger)) 2)
                                   (> terran-heavy-gnd-fac-target 0)
                                   (< have-tot terran-heavy-gnd-fac-target))
                              (and (eq? f 'stargate)
                                   (<= (length (resource-ledger-reservations ledger)) 4) ; governor-param: <= 4 escrows keeps 2nd/3rd Stargate active alongside Forge/upgs
                                   (> protoss-cap-sg-target 0)
                                   (< have-tot protoss-cap-sg-target)))))
                   (when (or want-backbone-res? want-cap-sp2-res?)
                     (ledger-reserve! ledger (struct-copy ledger-request freq [tier 'T1-core])))])]
               ;; Even when `min-liquidity-ok?` defers immediate commit behind an open Robo/Factory slot,
               ;; still allow `want-backbone-res?` to place a 150M backbone reservation when `< f-min`!
               [want-backbone-res?
                (ledger-reserve!
                 ledger
                 (ledger-request f
                                 'infra
                                 'T1-core
                                 'build
                                 (sc2-tech-node-min-cost fnode)
                                 gas-cost
                                 0
                                 'worker
                                 0.0
                                 1
                                 (and (> gw-proxy-disc 0) home-gw-hint-xy)
                                 'facility-throughput-scale))])))

         ;; Protoss Fleet Beacon unlock on >= 2 Battlecruisers, >= 12 capital-air supply (`#5186054`),
         ;; or W63-P0-2 early PvT heavy Siege Tank Tempest pivot (`#5187702`)
         (when (and (eq? race 'Protoss)
                    (not (protoss-early-tech-throttled? race frame ally-sup tot 'fleet-beacon
                                                        #:confirmed-cloak-threat? enemy-confirmed-cloak-inf?
                                                        #:confirmed-air-threat? enemy-air-combat-or-tech-inf?
                                                        #:avail-min (max (macro-step-input-minerals input)
                                                           (resource-ledger-avail-min ledger))))
                    (>= r-bases 2) ; pro-data: >= 2 bases supports Fleet Beacon for Tempests vs mass BC / capital air / heavy Tanks
                    (or (>= enemy-bc-cnt-inf 2.0) ; sc2-constant: >= 2 Battlecruisers demands Fleet Beacon Tempest transition
                        (>= enemy-cap-air-sup-inf 12.0) ; sc2-constant: >= 12 capital-air supply demands Fleet Beacon
                        pvt-anti-tank-fb-inf?) ; physics: W63-P0-2 early PvT heavy Siege Tank Fleet Beacon transition (#5187702)
                    (tech-prereqs-ready? 'fleet-beacon rdy units r-upgs))
           (define same-step-fb
             (+ (for/sum ([r (in-list (ledger-committed-requests ledger))]
                          #:when (eq? (ledger-request-id r) 'fleet-beacon))
                  (ledger-request-count r))
                (for/sum ([rv (in-list (resource-ledger-reservations ledger))]
                          #:when (eq? (ledger-request-id (ledger-reservation-req rv)) 'fleet-beacon))
                  (ledger-request-count (ledger-reservation-req rv)))))
           (when (= (+ (count-equivalent-structures tot 'fleet-beacon) same-step-fb) 0)
             (define same-step-sg-committed
               (for/sum ([r (in-list (ledger-committed-requests ledger))]
                         #:when (eq? (ledger-request-id r) 'stargate))
                 (ledger-request-count r)))
             (define have-sg-with-step (+ (count-equivalent-structures tot 'stargate) same-step-sg-committed))
             (define fb-node (lookup-sc2-tech-node 'fleet-beacon))
             (define fb-req
               (ledger-request 'fleet-beacon
                               'infra
                               'T1-core
                               'build
                               (sc2-tech-node-min-cost fb-node)
                               (sc2-tech-node-gas-cost fb-node)
                               0
                               'worker
                               0.0
                               1
                               #f
                               (if pvt-anti-tank-fb-inf?
                                   'pvt-anti-tank-fleet-beacon
                                   'protoss-capital-air-fleet-beacon)))
             (unless (ledger-try-commit! ledger fb-req)
               (when (and (>= have-sg-with-step
                              (if pvt-anti-tank-fb-inf?
                                  1 ; pro-data: W63-P0-2 reserve FleetBeacon immediately once 1st Stargate is ready vs heavy Tanks
                                  (min 2 (max 1 protoss-cap-sg-target)))) ; pro-data: reserve Fleet Beacon once >= 2 Stargates exist
                          (<= (length (resource-ledger-reservations ledger)) 4)) ; governor-param: <= 4 escrows keeps Fleet Beacon active
                 (ledger-reserve! ledger fb-req)))))

         ;; W67-P0-2 (#5189377): PvT >= 3 bases with ready RoboticsFacility & 0 RoboticsBay facing Terran Bio mass
         ;; promotes RoboticsBay at T1-core even when TemplarArchive already exists.
         (when (and pvt-bio-rbay-inf?
                    (tech-prereqs-ready? 'robotics-bay rdy units r-upgs))
           (define same-step-rbay
             (+ (for/sum ([r (in-list (ledger-committed-requests ledger))]
                          #:when (eq? (ledger-request-id r) 'robotics-bay))
                  (ledger-request-count r))
                (for/sum ([rv (in-list (resource-ledger-reservations ledger))]
                          #:when (eq? (ledger-request-id (ledger-reservation-req rv)) 'robotics-bay))
                  (ledger-request-count (ledger-reservation-req rv)))))
           (when (= (+ (count-equivalent-structures tot 'robotics-bay) same-step-rbay) 0)
             (define rb-node (lookup-sc2-tech-node 'robotics-bay))
             (define rb-req
               (ledger-request 'robotics-bay
                               'infra
                               'T1-core
                               'build
                               (sc2-tech-node-min-cost rb-node)
                               (sc2-tech-node-gas-cost rb-node)
                               0
                               'worker
                               0.0
                               1
                               #f
                               'pvt-bio-ranged-splash))
             (unless (ledger-try-commit! ledger rb-req)
               (when (<= (length (resource-ledger-reservations ledger)) 4) ; governor-param: <= 4 escrows keeps RoboticsBay active
                 (ledger-reserve! ledger rb-req))))))]

      [(Zerg)
       ;; Zerg Macro Hatchery when mineral collection + bank amortization (`(minerals - 600)/350`)
       ;; exceeds Hatchery Larva spending rate
       (define same-step-h
         (for/sum ([r (in-list (ledger-committed-requests ledger))]
                   #:when (eq? (ledger-request-id r) 'hatchery))
           (ledger-request-count r)))
       (define n-h (max 1 (+ (count-equivalent-structures tot 'hatchery) same-step-h)))
       (define queens (count-equivalent-units units 'queen))
       (define larva-sec
         (+ (* (exact->inexact n-h) (/ 1.0 11.0))
            (* (exact->inexact (min n-h queens)) (/ 3.0 29.0))))
       (define larva-min-cap-sec (* larva-sec 70.0)) ; physics: ~70M average mineral spend per Larva
       (define pend-h (max 0 (- n-h (count-equivalent-structures rdy 'hatchery))))
       (define zerg-bank-amort-h
         (inexact->exact (floor (/ (max 0.0 (- avail-m 600.0)) 350.0)))) ; physics: +1 Macro Hatch per 350M above 600M
       (define max-pend-h
         (min 3 (max 2 (add1 (quotient zerg-bank-amort-h 2))))) ; physics: scale concurrent Macro Hatches with float
       (define zerg-live-mobile-sup
         (let ([live-s (if (frame-perception? fp)
                           (min ally-sup (exact->inexact (fp-ally-army-supply fp)))
                           ally-sup)])
           (max 0.0 (- live-s (* 2.0 (exact->inexact queens)))))) ; sc2-constant: exclude unhatched Eggs & 2.0-sup Queens from Macro Hatch floor
       (define zerg-maxout-accel?
         (and (maxout-midgame-prod-accel-active?
               sec (max avail-m (exact->inexact (macro-step-input-minerals input)))
               (macro-step-input-supply-used input) workers r-bases posture)
              (not (and (>= n-h 3)
                        (< zerg-live-mobile-sup
                           (max 34.0 (* 0.85 (worker-expand-plan-army-safety-floor we-plan)))))))) ; pro-data: >= 3 Hatcheries below 34 live mobile combat supply spends Larvae on army before Macro Hatchery
       (define droning-saturated?
         (or (>= workers (- (worker-expand-plan-worker-target we-plan) 3)) ; pro-data: <= 3w from target before Macro Hatch
             (and zerg-maxout-accel? (>= workers INFRA-MAXOUT-ACCEL-MIN-W)) ; pro-data: 6:00..9:30 >450M with >= 42 Drones unlocks Macro Hatchery
             (>= (resource-ledger-avail-min ledger) 650))) ; physics: >= 650M bank overrides droning hold
       (define open-lv-now (ledger-open-slot-count ledger 'larva))
       (define standing-larva-mineral-demand (* 75 open-lv-now)) ; physics: ~75M per standing Larva morph budget
       (define zerg-high-min-sink-target
         (min 10 (inexact->exact (ceiling (* 2.25 (exact->inexact (max 2 r-bases))))))) ; pro-data: ~2.25 Hatcheries/base macro sink cap (5@2b, 7@3b, 9@4b, 10@5b)
       (define zerg-high-min-sink-due?
         (and (>= (resource-ledger-avail-min ledger) 900) ; physics: >= 900M unspent mineral float triggers Zerg Macro Hatchery sink
              (< (macro-step-input-supply-used input) 184) ; physics: < 184/200 open supply headroom
              (>= workers 38) ; pro-data: >= 38 Drones 2+-base economy
              (< n-h zerg-high-min-sink-target)
              (<= open-lv-now 8))) ; physics: <= 8 standing Larvae confirms Larva production sink needed for >= 900M bank
       (define larva-truly-bottlenecked?
         (or zerg-high-min-sink-due?
             (<= open-lv-now 4) ; physics: <= 4 standing Larvae across all Hatcheries
             (and zerg-maxout-accel? (<= open-lv-now 6)) ; physics: <= 6 standing Larvae during 6:00..9:30 >450M max-out ramp
             (>= (resource-ledger-avail-min ledger)
                 (+ INFRA-ZERG-MACRO-HATCH-MIN standing-larva-mineral-demand)))) ; physics: surplus minerals beyond standing Larvae + 300M Hatch
       (define hnode (lookup-sc2-tech-node 'hatchery))
       (define h-min-cost (sc2-tech-node-min-cost hnode))
       (define zerg-hold-macro-hatch-for-thin-army?
         (and (>= n-h 3) ; pro-data: >= 3 Hatcheries already online
              (not zerg-high-min-sink-due?)
              (< zerg-live-mobile-sup 34.0) ; pro-data: < 34.0 live mobile combat supply prioritizes army morphs over 4th Macro Hatch
              (< zerg-live-mobile-sup (* 0.85 (worker-expand-plan-army-safety-floor we-plan))))) ; governor-param: < 0.85x army safety floor
       (when (and (not zerg-hold-macro-hatch-for-thin-army?)
                  (or (>= (resource-ledger-avail-min ledger) INFRA-ZERG-MACRO-HATCH-MIN)
                      (and zerg-maxout-accel?
                           (< n-h 4) ; pro-data: < 4 Hatcheries during 6:00..9:30 >450M entry bank commits Macro Hatch after Queen
                           (>= (resource-ledger-avail-min ledger) h-min-cost))) ; physics: >= 275M exact Hatchery cost on ledger
                  droning-saturated?
                  larva-truly-bottlenecked?
                  (< pend-h max-pend-h)
                  (or zerg-high-min-sink-due?
                      (and (>= g-infra INFRA-GOAL-SCALE-FLOOR)
                           (> (+ r-m bank-flush-sec) (* 1.08 larva-min-cap-sec))) ; governor-param: 1.08x overflow under neural infra signal
                      (> (+ r-m bank-flush-sec) (* INFRA-ZERG-LARVA-OVERFLOW larva-min-cap-sec))
                      (and zerg-maxout-accel?
                           (<= open-lv-now 6) ; physics: 6:00..9:30 >450M bank + <= 6 Larvae accelerates Macro Hatchery
                           (or (< n-h 4) ; pro-data: < 4 Hatcheries during 6:00..9:30 >450M max-out ramp needs Macro Hatchery
                               (> (+ r-m bank-flush-sec) (* 0.95 larva-min-cap-sec)))) ; physics: 4+ Hatcheries adds Macro Hatch when mineral+flush approaches Larva cap
                      (and (>= zerg-bank-amort-h 1)
                           (<= (ledger-open-slot-count ledger 'larva) 4)) ; physics: <= 4 Larvae with >= 950M float needs Macro Hatch
                      (and (>= (resource-ledger-avail-min ledger) INFRA-ZERG-BANK-STARVED-MIN)
                           (<= (ledger-open-slot-count ledger 'larva) 3)))) ; physics: <= 3 open Larvae at >= 550M bank
         (define hreq
           (ledger-request 'hatchery
                           'infra
                           'T2-macro
                           'build
                           h-min-cost
                           0
                           0
                           'worker
                           0.0
                           1
                           #f
                           'zerg-macro-hatchery))
         (when (and (ledger-try-commit! ledger hreq)
                    zerg-high-min-sink-due?
                    (>= (resource-ledger-avail-min ledger) (+ h-min-cost 350)) ; physics: >= 625..650M remaining after 1st Macro Hatch commits 2nd concurrent sink
                    (< (add1 pend-h) max-pend-h)
                    (< (add1 n-h) zerg-high-min-sink-target))
           (ledger-try-commit! ledger hreq)))]))

  ;; 4. Independent Per-Track Upgrade Bay Scaling (`<= 2` weapon+armor parallel bays;
  ;;    `CyberneticsCore` stays a `<= 1` singleton tech unlock; `EngineeringBay #2`,
  ;;    `Armory #1/#2`, `Forge #1/#2`, and `EvolutionChamber #1/#2` scale independently!)
  (define two-base-bay-rebuild-ok?
    (and (>= r-bases 2)
         (>= workers 42) ; pro-data: >= 42w saturated 2-base economy sustains 1st upgrade bay rebuild
         (or (not (eq? race 'Zerg))
             (> frame 8176) ; pro-data: > 6:05 (8176f) preserves peaceful Zerg 6:00 Drone curve when Evo consumes a Drone
             (eq? posture 'defend-rush))
         (or (>= (resource-ledger-avail-min ledger) 250) ; physics: >= 250M covers bay + defender mineral buffer
             (and (>= (macro-step-input-minerals input) 250) ; physics: >= 250M step liquidity before Stage 1 facility commit
                  (>= (resource-ledger-avail-min ledger) 125))))) ; physics: >= 125M remaining covers Engineering Bay / Evo
  (define mature-bay-under-pressure?
    (and (eq? posture 'defend-rush)
         (or (>= r-bases 3)
             (and (>= r-bases 2) (>= t-bases 3)) ; pro-data: >= 3 started bases sustains upgrade bay progression
             two-base-bay-rebuild-ok?)
         (>= workers 38) ; pro-data: >= 38w 2-3 base economy sustains 75..125M 0-gas upgrade bay
         (>= ally-sup 6.0))) ; physics: >= 6 standing army supply active
  (when (and (or handoff-active?
                 two-base-bay-rebuild-ok?
                 (and (eq? race 'Zerg) (> frame 8176) (>= t-bases 3) (>= workers 35))) ; pro-data: > 6:05 3b >=35w Zerg unlocks 2nd Evo pre-handoff
             (not (memq posture '(defend-worker-rush cheese-commit)))
             (or (not (eq? posture 'defend-rush))
                 mature-bay-under-pressure?
                 (and unbreached-upgrade-cadence-ok?
                      (>= frame INFRA-FIRST-BAY-CADENCE-FRAME)
                      (>= workers INFRA-FIRST-BAY-MIN-WORKERS)))
             (or (>= r-bases 2)
                 (and (>= t-bases 2)
                      (>= frame INFRA-FIRST-BAY-CADENCE-FRAME)
                      (>= workers INFRA-FIRST-BAY-MIN-WORKERS)))
             (>= workers INFRA-SINGLE-BAY-MIN-WORKERS))
    (define g-upg-bay
      (if (goal-activations? goals) (goal-activations-upgrades goals) 0.45)) ; governor-param: default 0.45 upgrade activation
    (define army-parity-s4
      (if (> s-safe 4.0)
          (/ (exact->inexact ally-sup) (exact->inexact s-safe))
          1.0)) ; physics: 1.0 parity when 0 enemy threat
    (define safe? (>= ally-sup (* 0.80 s-safe))) ; governor-param: >= 0.80x OWM safety floor (workers alone never mark wiped army safe, #5197581)
    (define prim-prod-s4
      (case race
        [(Terran) (+ (count-equivalent-structures tot 'barracks) (same-step-sym-count ledger 'barracks))]
        [(Protoss) (max 0 (- (count-equivalent-structures tot 'gateway) proxy-gw-discount))]
        [else (count-equivalent-structures tot 'hatchery)]))
    (define pro-bays
      (pro-desired-upgrade-bays race r-bases workers
                                #:threat-covered? safe?
                                #:army-parity-ratio army-parity-s4
                                #:primary-prod-cnt prim-prod-s4))
    (define fp-b (macro-step-input-perception input))
    (define enemy-dedicated-air-bays?
      (> (+ (owm-or-fp-enemy-bldg-cnt owm sum fp-b 'stargate)
            (owm-or-fp-enemy-bldg-cnt owm sum fp-b 'fleet-beacon)
            (owm-or-fp-enemy-bldg-cnt owm sum fp-b 'spire)
            (owm-or-fp-enemy-bldg-cnt owm sum fp-b 'fusion-core))
         0)) ; physics: fog-persistent OWM + perception dedicated enemy air-weapon tech structures
    (define prod-units-b (macro-step-input-produced-unit-counts input))
    (define anchors-b (macro-step-input-anchors-xy input))
    (define bilat-b (and (hash? anchors-b) (hash-ref anchors-b 'bilateral-attrition #f)))
    (define zerg-true-blood-spilled?
      (or (and (hash? bilat-b) (> (ht-fl bilat-b 'own-total-resources-lost 0.0) 0.0))
          (> (ht-int prod-units-b 'baneling 0) (count-equivalent-units units 'baneling)) ; physics: >= 1 detonated Baneling
          (> (ht-int prod-units-b 'queen 0) (count-equivalent-units units 'queen)) ; physics: >= 1 lost Queen
          (>= (ht-int prod-units-b 'baneling 0) 8))) ; pro-data: >= 8 morphed Banelings confirms active ground war
    (define zerg-combat-losses?
      (or zerg-true-blood-spilled?
          (and (opponent-world-model? owm)
               (> (length (owm-calibrated-upgrades owm))
                  (length (macro-step-input-researched-upgrades input)))))) ; physics: combat losses or enemy upgrade lead confirms active ground war
    (define zerg-ground-combat-active?
      (and (not enemy-dedicated-air-bays?)
           (or (and zerg-true-blood-spilled?
                    (> (count-equivalent-structures rdy 'evolution-chamber) 0)) ; physics: true combat + ready Evo #1 unlocks Evo #2
               (and (> frame 8176) ; pro-data: > 6:05 (8176f) post-opening window preserves 6:00 Drone benchmark
                    (or zerg-combat-losses?
                        (>= workers 54)))))) ; pro-data: > 6:05 & >= 54w peaceful Zerg runs dual Evolution Chambers
    (define zerg-dual-evo-w-min
      (cond
        [(and (not (eq? enemy-race 'Zerg))
              (or (eq? posture 'defend-rush)
                  zerg-true-blood-spilled?
                  (and (> frame 8176) zerg-combat-losses?))) 24] ; pro-data: >= 24w ZvT/ZvP active ground war sustains 75M Evo #2
        [(or (eq? posture 'defend-rush)
             zerg-ground-combat-active?
             (and (>= sec 365.0) (not enemy-dedicated-air-bays?))) 35] ; pro-data: >= 35w ZvZ or post-6:05 vs ground unlocks 2nd Evo
        [else 50])) ; pro-data: >= 50w pre-6:05 peaceful or vs air preserves 6:00 Drone & Spire Corruptor gas
    (define bay-specs
      (case race
        [(Zerg)
         (list (vector 'evolution-chamber
                       (if (and (or (>= r-bases 3)
                                    (and (>= r-bases 2)
                                         (or (>= t-bases 3)
                                             (and zerg-combat-losses? (not (eq? enemy-race 'Zerg)))))) ; pro-data: >= 2 bases under ZvT/ZvP war or >= 3 total bases sustains 2nd Evo
                                (>= workers zerg-dual-evo-w-min)
                                (or safe?
                                    zerg-ground-combat-active?
                                    (>= (resource-ledger-avail-min ledger) 150))) ; physics: 150M covers 75M 2nd Evo + defender buffer
                           (max 2 pro-bays)
                           1)))]
        [(Protoss)
         (define eff-gw-bay (max 0 (- (count-equivalent-structures tot 'gateway) proxy-gw-discount)))
         (define forge1-active-or-upgraded?
           (or (and (list? p-upgs)
                    (ormap (lambda (u)
                             (memq u '(protoss-ground-weapons-1 protoss-ground-weapons-2 protoss-ground-weapons-3
                                       protoss-ground-armor-1 protoss-ground-armor-2 protoss-ground-armor-3
                                       protoss-shields-1 protoss-shields-2 protoss-shields-3)))
                           p-upgs))
               (ormap (lambda (u)
                        (memq u '(protoss-ground-weapons-1 protoss-ground-armor-1 protoss-shields-1)))
                      r-upgs)))
         (list (vector 'forge
                       (cond
                         [(and (>= p-ground-w 0.45)
                               (>= t-bases 3)
                               (>= eff-gw-bay 5) ; pro-data: >= 5 Gateway backbone guard before 2nd Forge
                               forge1-active-or-upgraded?
                               (>= workers INFRA-SECOND-FORGE-MIN-WORKERS)
                               (or safe? unbreached-upgrade-cadence-ok?))
                          (min 2 (max 2 pro-bays))] ; pro-data: >= 45% ground share on >= 3 bases with active Forge #1 unlocks 2nd Forge (<= 2)
                         [(or (>= p-ground-w 0.15)
                              two-base-bay-rebuild-ok?
                              (and (>= r-bases 3) (>= workers 36))) ; pro-data: >= 3b 36w promptly rebuilds/unlocks Forge #1
                          1]
                         [else 0])))]
        [else
         (define terran-pre6m-army-hold-s4?
           (and (< sec 362.0) ; pro-data: < 6:02 (362s) preserves 6:00 3-base standing army benchmark before 2nd EBay / Armory
                (< ally-sup 28.0) ; pro-data: < 28.0 combat supply trains army before 275M/100G extra upgrade bays
                (not (enemy-strong-capital-air-signal? input))))
         (define mech-air-combat-w
           (max 0.0 (- mech-air-w (ht-fl comp-mix 'medivac 0.0))))
         (define mech-air-armory-due?
           (and (not terran-pre6m-army-hold-s4?)
                (or (>= mech-air-combat-w 0.32) ; pro-data: >= 0.32 Factory+Starport combat weight unlocks T1-core Armory #1/#2
                    (enemy-capital-or-heavy-air-input? input))))
         (define bio-dual-ebay-due-s4?
           (and (not terran-pre6m-army-hold-s4?)
                (terran-dual-ebay-bio-due? race bio-w r-bases t-bases workers terran-inf-1-active-or-done? g-upg-bay)))
         (define bio-armory-due-s4?
           (and (not terran-pre6m-army-hold-s4?)
                (terran-bio-armory-due? race bio-w rdy r-bases t-bases workers sec terran-inf-1-prog40? terran-inf-1-active-or-done?)))
         (define early-first-ebay-hold?
           (and (= (count-equivalent-structures tot 'engineering-bay) 0)
                (< frame INFRA-FIRST-BAY-CADENCE-FRAME)
                (not two-base-bay-rebuild-ok?)
                (< ally-sup 14.0))) ; pro-data: < 14.0 standing army supply before 4:15 trains Marines before 125M EBay #1
         (define fac-sp-cnt-s4
           (+ (count-equivalent-structures tot 'factory)
              (count-equivalent-structures tot 'starport)))
         (define armory1-active-or-upgraded?
           (or (and (list? p-upgs)
                    (ormap (lambda (u)
                             (memq u '(terran-vehicle-weapons-1 terran-vehicle-weapons-2 terran-vehicle-weapons-3
                                       terran-ship-weapons-1 terran-ship-weapons-2 terran-ship-weapons-3
                                       terran-vehicle-and-ship-plating-1 terran-vehicle-and-ship-plating-2
                                       terran-vehicle-and-ship-plating-3)))
                           p-upgs))
               (ormap (lambda (u)
                        (memq u '(terran-vehicle-weapons-1 terran-ship-weapons-1 terran-vehicle-and-ship-plating-1)))
                      r-upgs)))
         (define want-ebay
           (cond
             [(or early-tvp-3gate-chargelot-rush? early-first-ebay-hold?) 0] ; physics: W62-P0-2D & pre-4:15 <14-sup hold
             [(and (not terran-pre6m-army-hold-s4?)
                   safe?
                   (>= prim-prod-s4 5) ; pro-data: >= 5 Barracks Bio backbone before 2nd Engineering Bay (#5197581)
                   (or bio-dual-ebay-due-s4?
                       (and (>= bio-w TERRAN-DUAL-EBAY-MIN-BIO-SHARE) (>= r-bases 3) (>= workers INFRA-DUAL-BAY-MIN-WORKERS))))
              (max 2 pro-bays)] ; pro-data: >= 25% Bio share on >= 3 bases / >= 46 SCVs / >= 5 Rax unlocks EngineeringBay #2
             [(or (>= bio-w 0.18) (< mech-air-w 0.70) two-base-bay-rebuild-ok?) 1]
             [else 0]))
         (define want-armory
           (cond
             [(and mech-air-armory-due?
                   safe?
                   (>= fac-sp-cnt-s4 4) ; pro-data: >= 4 Factory+Starport mech/air backbone before 2nd Armory (#5197581)
                   armory1-active-or-upgraded?
                   (>= r-bases 3)
                   (>= workers 44)) ; pro-data: >= 32% Mech/Air or capital-air on 3b with >=4 Fac+SP unlocks Armory #2
              2]
             [(and (not terran-pre6m-army-hold-s4?)
                   (or (and mech-air-armory-due? (>= r-bases 2) (>= workers 36)) ; pro-data: >= 2b & >= 36w Mech/Air unlocks Armory #1
                       bio-armory-due-s4?
                       (and (>= r-bases 2) (>= workers INFRA-UPG2-PREREQ-MIN-WORKERS) terran-inf-1-prog40?) ; physics: > 40% +1 Infantry unlocks Armory #1 for +2/+2
                       (and (>= r-bases 3) (>= workers 44) (>= mech-air-w 0.22)))) ; pro-data: >= 3b Mech/Air support unlocks Armory #1
              1]
             [else 0]))
         (list (vector 'engineering-bay want-ebay)
               (vector 'armory want-armory))]))
    (define hold-min-for-ready-tank?
      (or (and (> (ledger-open-slot-count ledger 'factory-techlab) 0)
               (>= (resource-ledger-avail-gas ledger) 125) ; physics: 125G ready in hand for Siege Tank
               (= (count-equivalent-units units 'siege-tank) 0) ; pro-data: unlock 1st Siege Tank before extra bay mineral drain
               (< (resource-ledger-avail-min ledger) 275)) ; physics: 125M bay + 150M Siege Tank mineral floor
          (and (> (ledger-open-slot-count ledger 'stargate) 0)
               (>= (resource-ledger-avail-gas ledger) 150) ; physics: 150..175G ready in hand for VoidRay/Tempest
               (>= (+ (ht-fl comp-mix 'tempest 0.0)
                      (ht-fl comp-mix 'void-ray 0.0)
                      (ht-fl comp-mix 'carrier 0.0))
                   0.20) ; governor-param: >= 0.20 Stargate AA share protects open Stargate production
               (< (resource-ledger-avail-min ledger) 400)) ; physics: 150M Forge + 250M Tempest/VoidRay mineral floor
          (and (eq? race 'Zerg)
               (and sum (opponent-world-summary-requires-anti-air? sum))
               (> (count-equivalent-structures rdy 'spire) 0) ; physics: ready Spire AA Corruptor liquidity guard
               (> (ledger-open-slot-count ledger 'larva) 0)
               (>= (resource-ledger-avail-gas ledger) 100) ; physics: >= 100G ready for Corruptor
               (< (resource-ledger-avail-min ledger) 375)))) ; physics: 75M Evo + 2x150M Corruptor Larva liquidity floor
    (for ([bspec (in-list bay-specs)])
      (define bay-sym (vector-ref bspec 0))
      (define want-bays (min 2 (vector-ref bspec 1))) ; physics: <= 2 parallel weapon+armor upgrade bays
      (when (> want-bays 0)
        (define same-step-bays
          (+ (for/sum ([r (in-list (ledger-committed-requests ledger))]
                       #:when (eq? (ledger-request-id r) bay-sym))
               (ledger-request-count r))
             (for/sum ([rv (in-list (resource-ledger-reservations ledger))]
                       #:when (eq? (ledger-request-id (ledger-reservation-req rv)) bay-sym))
               (ledger-request-count (ledger-reservation-req rv)))))
        (define have-bays (+ (count-equivalent-structures tot bay-sym) same-step-bays))
        (define eff-want-bays
          (if (= (count-equivalent-structures rdy bay-sym) 0)
              1 ; physics: finish 1st upgrade bay before starting a 2nd bay
              (min 2 want-bays)))
        (when (and (< have-bays eff-want-bays)
                   (or (not hold-min-for-ready-tank?)
                       (and (= have-bays 0)
                            (memq bay-sym '(forge engineering-bay evolution-chamber))
                            (>= r-bases 3)
                            (>= workers 36))) ; pro-data: never starve 0-count 3-base Forge/EBay/Evo rebuild
                   (tech-prereqs-ready? bay-sym rdy units r-upgs))
          (define bnode (lookup-sc2-tech-node bay-sym))
          (define terran-bio-dual-ebay-t1?
            (and (eq? bay-sym 'engineering-bay)
                 (or (= have-bays 0)
                     (and safe? (>= prim-prod-s4 5))) ; pro-data: >= 5 Barracks & safe parity before EBay #2 T1-core escrow (#5197581)
                 (terran-dual-ebay-bio-due? race bio-w r-bases t-bases workers terran-inf-1-active-or-done? g-upg-bay)))
          (define terran-bio-armory-t1?
            (and (eq? bay-sym 'armory)
                 (= have-bays 0)
                 (terran-bio-armory-due? race bio-w rdy r-bases t-bases workers sec terran-inf-1-prog40? terran-inf-1-active-or-done?)))
          (define armory-mech-air-t1?
            (and (eq? bay-sym 'armory)
                 (or (= have-bays 0)
                     (and safe?
                          (>= (+ (count-equivalent-structures tot 'factory)
                                 (count-equivalent-structures tot 'starport))
                              4))) ; pro-data: >= 4 Factory+Starport before Armory #2 T1-core escrow (#5197581)
                 (or (>= (max 0.0 (- mech-air-w (ht-fl comp-mix 'medivac 0.0))) 0.32) ; pro-data: >= 0.32 Fac+Starport combat share promotes Armory to T1-core
                     terran-bio-armory-t1?
                     (and (= have-bays 0) (>= r-bases 2) (>= workers INFRA-UPG2-PREREQ-MIN-WORKERS) terran-inf-1-prog40?)
                     (enemy-capital-or-heavy-air-input? input))))
          (define destroyed-bay-upg-done?
            (case bay-sym
              [(forge)
               (ormap (lambda (u) (memq u r-upgs))
                      '(protoss-ground-weapons-1 protoss-ground-armor-1 protoss-shields-1))]
              [(engineering-bay)
               (ormap (lambda (u) (memq u r-upgs))
                      '(terran-infantry-weapons-1 terran-infantry-armor-1 hisec-auto-tracking))]
              [(evolution-chamber)
               (ormap (lambda (u) (memq u r-upgs))
                      '(zerg-melee-weapons-1 zerg-missile-weapons-1 zerg-ground-armor-1))]
              [else #f]))
          (define first-bay-overdue?
            (and (= have-bays 0)
                 (or (not (eq? bay-sym 'armory)) armory-mech-air-t1?)
                 (or armory-mech-air-t1?
                     (and (memq bay-sym '(forge evolution-chamber engineering-bay))
                          (>= r-bases 2) ; pro-data: >= 2 ready bases sustains early neural upgrade-bay drive
                          (>= workers INFRA-SINGLE-BAY-MIN-WORKERS)
                          (>= frame 4480) ; pro-data: >= 3:20 (4480f) earliest 2-base neural upgrade-bay window ahead of 4:15 static cadence
                          (>= ally-sup 14.0) ; pro-data: >= 14.0 standing army supply before jumping ahead of 4:15 static bay cadence
                          (>= g-upg-bay 0.55)) ; governor-param: >= 0.55 strong neural upgrade head promotes 1st bay ahead of 4:15 static timer
                     (and unbreached-upgrade-cadence-ok?
                          (memq bay-sym '(forge evolution-chamber engineering-bay))
                          (>= frame INFRA-FIRST-BAY-CADENCE-FRAME)
                          (>= t-bases 2)
                          (>= workers INFRA-FIRST-BAY-MIN-WORKERS))
                     (and (>= r-bases 2) ; pro-data: >= 2 bases neural upgrade drive promotes 0-bay catchup under pressure
                          (>= workers 32) ; pro-data: >= 32w 2-3 base economy sustains primary upgrade bay
                          (>= g-upg-bay 0.35) ; governor-param: >= 0.35 unshadowed neural upgrade activation
                          (or (>= r-bases 3) (>= sec 300.0))) ; pro-data: >= 3 bases or >= 5:00 neural 0-bay promotion
                     (and (>= r-bases 3) ; pro-data: >= 3 bases promptly rebuilds destroyed primary upgrade bay at T1-core
                          (>= workers 36) ; pro-data: >= 36w 3-base economy sustains primary upgrade bay rebuild
                          (or destroyed-bay-upg-done? (>= sec 420.0)))))) ; pro-data: destroyed bay or >= 7:00 overdue 0-bay catchup
          (define zerg-combat-evo-due?
            (and (eq? bay-sym 'evolution-chamber)
                 zerg-ground-combat-active?))
          (define zerg-evo-reserve?
            (and (eq? bay-sym 'evolution-chamber)
                 (>= r-bases 3) ; pro-data: >= 3 ready bases unlocks Evo escrow
                 (>= workers (if (and (= have-bays 0) zerg-combat-evo-due?) 38 50)))) ; pro-data: >= 38w when Banelings active, >= 50w peaceful
          (define second-bay-reserve?
            (and (= have-bays 1)
                 (= eff-want-bays 2)
                 (or (not (eq? bay-sym 'armory)) armory-mech-air-t1?)
                 (or (>= r-bases 3)
                     terran-bio-dual-ebay-t1?
                     (and (eq? bay-sym 'forge) (>= t-bases 3))
                     (and zerg-combat-evo-due?
                          (or (>= t-bases 3)
                              (and (>= r-bases 2) (not (eq? enemy-race 'Zerg)))))) ; pro-data: >= 2 bases ZvT/ZvP war or >= 3 total bases sustains 2nd bay escrow
                 (>= workers (cond [zerg-combat-evo-due? (if (eq? enemy-race 'Zerg) 35 24)]
                                   [(eq? bay-sym 'forge) INFRA-SECOND-FORGE-MIN-WORKERS] ; pro-data: >= 38w 3-base Protoss unlocks 2nd Forge escrow
                                   [terran-bio-dual-ebay-t1? (if (and (>= g-upg-bay 0.55) terran-inf-1-active-or-done?) 42 INFRA-DUAL-BAY-MIN-WORKERS)] ; pro-data: >= 46w (42w neural) Terran Bio 2nd EBay
                                   [armory-mech-air-t1? 44] ; pro-data: >= 44w 3-base Mech/Air unlocks 2nd Armory escrow
                                   [(>= g-upg-bay 0.50) INFRA-DUAL-BAY-MIN-WORKERS] ; governor-param: >= 0.50 neural upgrade head unlocks 2nd bay at 46w
                                   [else 48])) ; pro-data: >= 24w ZvT/ZvP combat, >= 35w ZvZ, >= 38w Protoss, >= 46w Terran/neural, >= 48w standard
                 (>= (resource-ledger-avail-min ledger)
                     (if (or zerg-combat-evo-due? terran-bio-dual-ebay-t1?) 0 75)) ; physics: >= 0M combat Evo / Terran Bio 2nd EBay escrow, >= 75M standard
                 (>= r-m (if terran-bio-dual-ebay-t1? 6.0 8.0)))) ; physics: >= 6.0..8.0 M/s mineral collection rate
          (define b-tier
            (if (or armory-mech-air-t1? first-bay-overdue? zerg-evo-reserve? second-bay-reserve?) 'T1-core 'T2-macro))
          (define breq
            (ledger-request bay-sym
                            'infra
                            b-tier
                            'build
                            (sc2-tech-node-min-cost bnode)
                            (sc2-tech-node-gas-cost bnode)
                            0
                            'worker
                            0.0
                            1
                            #f
                            'upgrade-bay-scaling))
          (unless (ledger-try-commit! ledger breq)
            (when (and (or first-bay-overdue?
                           second-bay-reserve?
                           (and zerg-evo-reserve?
                                (>= (resource-ledger-avail-min ledger)
                                    (if zerg-combat-evo-due? 0 40)) ; physics: >= 40M peaceful avoids 45s escrow; 0M ok after 25M Baneling morphs
                                (>= r-m 6.0))) ; physics: >= 6.0 M/s funds 75M Evo in <= 12.5s
                       (not (eq? posture 'defend-worker-rush))
                       (<= (length (resource-ledger-reservations ledger))
                           (cond [zerg-combat-evo-due? 2]
                                 [first-bay-overdue? 2] ; governor-param: <= 2 prior reservations allows destroyed/overdue 0-bay T1-core rebuild
                                 [(and second-bay-reserve? unbreached-upgrade-cadence-ok?) 2] ; governor-param: <= 2 prior reservations keeps parallel 2nd bay live
                                 [armory-mech-air-t1? 1] ; governor-param: <= 1 prior reservation allows Mech/Air Armory escrow
                                 [else 0]))) ; governor-param: 0 active reservations in peaceful macro prevents >45s escrow starvation
              (ledger-reserve! ledger (struct-copy ledger-request breq [tier 'T1-core]))))))))

  ;; 4b. Singleton Cybernetics Core Deduplication (#5190963 7-CyberCore opening fix):
  ;;     Ensure Protoss never commits or reserves a duplicate `cybernetics-core` when >= 1
  ;;     is already completed, under construction, or carried by an in-flight builder Probe.
  (when (eq? race 'Protoss)
    (define existing-cybers (count-equivalent-structures tot 'cybernetics-core))
    (define kept-cyber-seen? (> existing-cybers 0))
    (define rev-ords-c (reverse (resource-ledger-committed-orders ledger)))
    (define dedup-ords-c
      (for/fold ([acc '()]) ([rq (in-list rev-ords-c)])
        (cond
          [(eq? (ledger-request-id rq) 'cybernetics-core)
           (cond
             [kept-cyber-seen?
              (refund-ledger-pruned-build! ledger rq)
              acc]
             [else
              (set! kept-cyber-seen? #t)
              (if (> (ledger-request-count rq) 1)
                  (let ([extra (sub1 (ledger-request-count rq))])
                    (refund-ledger-pruned-build!
                     ledger
                     (struct-copy ledger-request rq
                                  [min-cost (* extra 150)] ; sc2-constant: 150M per extra Cybernetics Core
                                  [count extra]))
                    (cons (struct-copy ledger-request rq [min-cost 150] [count 1]) acc))
                  (cons rq acc))])]
          [else (cons rq acc)])))
    (set-resource-ledger-committed-orders! ledger dedup-ords-c)
    (define dedup-rs-c
      (for/fold ([acc '()]) ([rv (in-list (resource-ledger-reservations ledger))])
        (define rq (ledger-reservation-req rv))
        (cond
          [(eq? (ledger-request-id rq) 'cybernetics-core)
           (if kept-cyber-seen?
               acc
               (begin
                 (set! kept-cyber-seen? #t)
                 (cons rv acc)))]
          [else (cons rv acc)])))
    (when (< (length dedup-rs-c) (length (resource-ledger-reservations ledger)))
      (rebuild-ledger-reservations! ledger (reverse dedup-rs-c))))

  ;; 5. W65-P0-2 Midgame Per-Base Anti-Drop & Anti-Banshee Mineral-Line Static Defense
  ;;    Runs AFTER Stage 3 production facilities & Stage 4 upgrade bays (and BEFORE non-urgent redundant
  ;;    cluster Pylons) so outer-base Cannons/Batteries/Turrets/Spores are never starved by extra Pylons!
  (schedule-per-base-anti-harass-static-def!
   ledger input fp owm sum rdy tot units r-upgs race r-bases t-bases workers posture frame
   #:urgent-only? #f
   #:reaper-rush-hold? (or terran-reaper-rush-inf? protoss-reaper-rush-inf?)
   #:home-drop-pressure? (or (eq? posture 'defend-rush)
                             (and (frame-perception? fp) (fp-enemy-near-th-26? fp)))
   #:controller 'infra)

  ;; 5b. Protoss Production-Cluster Redundant Power Pylon Coverage (#5191537, #5191547, #5191548):
  ;;     When >= 4 Gateways/tech facilities exist and economy is >= 38 Probes with healthy minerals,
  ;;     ensure >= 3-facility (or >= 2-facility core Robo/Stargate/Tech) 9.0t clusters maintain
  ;;     >= 2 powering Pylons within 6.45t (even at 200 max supply where supply-governor pauses).
  (when (and (eq? race 'Protoss)
             (frame-perception? fp)
             (>= workers 38) ; pro-data: >= 38 Probes 2-base saturated economy funds redundant cluster power Pylon
             (not (memq posture '(defend-worker-rush cheese-commit))))
    (define cluster-power-syms
      '(gateway warp-gate robotics-facility stargate cybernetics-core
        twilight-council robotics-bay templar-archive fleet-beacon dark-shrine forge))
    (define prod-tech-tot
      (for/sum ([cs (in-list '(gateway robotics-facility stargate cybernetics-core
                               twilight-council robotics-bay templar-archive fleet-beacon dark-shrine forge))])
        (count-equivalent-structures tot cs)))
    (define same-step-pylons
      (+ (for/sum ([r (in-list (ledger-committed-requests ledger))]
                   #:when (eq? (ledger-request-id r) 'pylon))
           (ledger-request-count r))
         (for/sum ([rv (in-list (resource-ledger-reservations ledger))]
                   #:when (eq? (ledger-request-id (ledger-reservation-req rv)) 'pylon))
           (ledger-request-count (ledger-reservation-req rv)))))
    (when (and (>= prod-tech-tot 4) ; pro-data: >= 4 Gateways/tech facilities justifies redundant cluster Pylon matrix
               (<= same-step-pylons 1) ; physics: allow 1 urgent repower Pylon even if Stage 5 queued an outer anti-harass Pylon
               (>= (resource-ledger-avail-min ledger) 100)) ; sc2-constant: 100M Pylon mineral cost
      (define pylon-cadence-key
        (or owm bo-front (and (hash? (macro-step-input-anchors-xy input))
                              (macro-step-input-anchors-xy input))))
      (define any-wip-pylon?
        (let ([in-etas (macro-step-input-in-progress-etas-sec input)])
          (or (> (count-equivalent-structures tot 'pylon)
                 (count-equivalent-structures rdy 'pylon))
              (and (hash? in-etas) (hash-has-key? in-etas 'pylon))
              (for/or ([pb (in-list (frame-perception-ally-in-prog-bldgs fp))])
                (and (hash? pb)
                     (eq? (or (hash-ref pb 'type #f) (hash-ref pb 'unit-type #f)) 'pylon))))))
      (define urgent-walk-debounced?
        (and pylon-cadence-key
             (let ([last-f (hash-ref *redundant-pylon-cadence-table* pylon-cadence-key #f)])
               (and last-f (>= frame last-f) (< (- frame last-f) 160))))) ; physics: 160f (~7.1s) Probe walk-to-place repower debounce
      (define non-urgent-ok?
        (and (= same-step-pylons 0)
             (not any-wip-pylon?) ; physics: pace non-urgent redundant Pylons 1-at-a-time while 0 Pylons warp in
             (not (redundant-pylon-cooldown-active? pylon-cadence-key frame))
             (<= (count-equivalent-structures tot 'pylon)
                 (min 18 (+ 4 (* 2 (max 1 r-bases)) (quotient prod-tech-tot 2)))) ; physics: <= 18 bounded redundant Pylon matrix cap
             (>= (resource-ledger-avail-min ledger) 250))) ; physics: >= 250M surplus after Stage 5 static defense funds redundant Pylon
      (define agrid (frame-perception-ally-all-grid fp))
      (define egrid (frame-perception-enemy-all-grid fp))
      (define non-shooter-syms
        '(observer observer-siege-mode overseer overseer-siege-mode
          overlord overlord-transport warp-prism warp-prism-phasing medivac))
      (define cluster-bldgs
        (for*/list ([bl (in-list (list (frame-perception-ally-prod-bldgs fp)
                                       (frame-perception-ally-tech-bldgs fp)))]
                    [uh (in-list bl)]
                    #:when (and (hash? uh)
                                (let ([es (or (hash-ref uh 'type #f) (hash-ref uh 'unit-type #f))])
                                  (and (symbol? es)
                                       (memq es cluster-power-syms)
                                       (real? (hash-ref uh 'x #f))
                                       (real? (hash-ref uh 'y #f))))))
          uh))
      (define any-unpowered-cluster?
        (for/or ([uh (in-list cluster-bldgs)])
          (define bp-raw (hash-ref uh 'build-progress (hash-ref uh 'build_progress 1.0)))
          (and (or (not (real? bp-raw)) (>= (exact->inexact bp-raw) SC2-BUILD-COMPLETE-PROGRESS))
               (eq? (hash-ref uh 'powered? (hash-ref uh 'is-powered (hash-ref uh 'is_powered #t))) #f))))
      (define pylon-entries
        (if (or non-urgent-ok? any-unpowered-cluster?)
            (let ([entries-vec (spatial-grid-entries agrid)]
                  [n-ent (spatial-grid-count agrid)])
              (for/fold ([acc '()]) ([i (in-range n-ent)])
                (define pe (vector-ref entries-vec i))
                (if (eq? (fp-entry-sym pe) 'pylon)
                    (let* ([puh (fp-entry-unit pe)]
                           [pbp (if (hash? puh)
                                    (hash-ref puh 'build-progress (hash-ref puh 'build_progress 1.0))
                                    1.0)]
                           [wip? (and (real? pbp) (< (exact->inexact pbp) SC2-BUILD-COMPLETE-PROGRESS))])
                      (cons (vector (fp-entry-x pe) (fp-entry-y pe) wip?) acc))
                    acc)))
            '()))
      (define best-x #f)
      (define best-y #f)
      (define best-score -1)
      (define best-urgent? #f)
      (when (or non-urgent-ok? any-unpowered-cluster?)
        (for ([uh (in-list cluster-bldgs)])
          (define esym (or (hash-ref uh 'type #f) (hash-ref uh 'unit-type #f)))
          (define bp-raw (hash-ref uh 'build-progress (hash-ref uh 'build_progress 1.0)))
          (define completed?
            (or (not (real? bp-raw)) (>= (exact->inexact bp-raw) SC2-BUILD-COMPLETE-PROGRESS)))
          (define unpowered?
            (and completed?
                 (eq? (hash-ref uh 'powered?
                                (hash-ref uh 'is-powered
                                          (hash-ref uh 'is_powered #t)))
                      #f)))
          (when (or unpowered? non-urgent-ok?)
            (define ux (exact->inexact (hash-ref uh 'x 0.0)))
            (define uy (exact->inexact (hash-ref uh 'y 0.0)))
            (define safe-zone?
              (not (fp-grid-ormap-within
                    egrid ux uy 11.0 ; physics: 0 enemy shooters within 11.0t prevents incomplete Pylon snipe loop
                    (lambda (pe _d2)
                      (define ps (fp-entry-sym pe))
                      (or (and (fp-entry-combat? pe)
                               (not (fp-entry-bldg? pe))
                               (not (memq ps non-shooter-syms)))
                          (memq ps '(photon-cannon bunker planetary-fortress spine-crawler auto-turret))))
                    #:include-bldgs? #t)))
            (when safe-zone?
              (define cov-pylons 0)
              (define wip-pylons-near 0)
              (for ([pv (in-list pylon-entries)])
                (define dx (- (vector-ref pv 0) ux))
                (define dy (- (vector-ref pv 1) uy))
                (define d2 (+ (* dx dx) (* dy dy)))
                (when (<= d2 100.0) ; physics: 10.0t^2 WIP Pylon dedup radius
                  (when (vector-ref pv 2)
                    (set! wip-pylons-near (add1 wip-pylons-near)))
                  (when (<= d2 (* 6.45 6.45)) ; physics: 6.45t SC2 Pylon power matrix radius
                    (set! cov-pylons (add1 cov-pylons)))))
              (define cluster-sz
                (for/sum ([oh (in-list cluster-bldgs)])
                  (define dx (- (exact->inexact (hash-ref oh 'x 0.0)) ux))
                  (define dy (- (exact->inexact (hash-ref oh 'y 0.0)) uy))
                  (if (<= (+ (* dx dx) (* dy dy)) 81.0) 1 0))) ; physics: 9.0t^2 production cluster radius
              (define high-value-tech?
                (memq esym '(robotics-facility stargate robotics-bay templar-archive fleet-beacon)))
              (define urgent-here? (or unpowered? (= cov-pylons 0)))
              (define cluster-qualifies?
                (and (= wip-pylons-near 0)
                     (or urgent-here?
                         (and non-urgent-ok?
                              (< cov-pylons 2)
                              (or (>= cluster-sz 3)
                                  (and (>= cluster-sz 2) high-value-tech?))))))
              (when cluster-qualifies?
                (define sc (+ (* (if urgent-here? 100 0) 1)
                              (* 10 cluster-sz)
                              (if high-value-tech? 3 0)))
                (when (> sc best-score)
                  (set! best-score sc)
                  (set! best-x ux)
                  (set! best-y uy)
                  (set! best-urgent? urgent-here?)))))))
      (when (and best-x best-y
                 (or (and best-urgent? (not urgent-walk-debounced?))
                     non-urgent-ok?))
        (define committed-red-pyl
          (ledger-try-commit!
           ledger
           (ledger-request 'pylon
                           'infra
                           (if best-urgent? 'T1-core 'T2-macro)
                           'build
                           100 ; sc2-constant: 100M Pylon cost
                           0
                           0
                           'worker
                           0.0
                           1
                           (cons best-x best-y)
                           'redundant-cluster-power-pylon)))
        (when committed-red-pyl
          (record-redundant-pylon-dispatch! pylon-cadence-key frame)))))

  terran-addons-out)
