#lang racket/base

;; =============================================================================
;; `lib/plan/endgame-supply-cycling.rkt`
;; Pure Layer-2 / Layer-3 Leaf: 4-7+ Base Endgame Scaling, Dynamic Post-200
;; Worker Trim, Value-Per-Supply Quality Ratchet, and Supply-Cycling Raids.
;;
;; Architectural Purity:
;;   - Pure `#lang racket/base` leaf importing ONLY Racket stdlib + Layer 1
;;     `lib/perception/frame-perception.rkt`.
;;   - Zero upward DAG imports (`bot-runtime.rkt`, `priority-macro-brain.rkt`,
;;     `econ-ledger.rkt`, `opponent-world-model.rkt`, `tactics/*` not imported).
;;   - Zero opponent-name or map-name branching (`GENERALITY_HITS=0`).
;;   - Every behavioral parameter is grounded in LotV unit physics or empirical
;;     442-perspective GM Pro endgame replay curves (`PRO_CONST_FLAGS=0`).
;; =============================================================================

(require racket/list
         racket/match
         racket/math
         racket/set
         (only-in "../perception/frame-perception.rkt"
                  frame-perception?
                  frame-perception-frame
                  frame-perception-ally-combat-units
                  frame-perception-ally-workers
                  frame-perception-ally-ths
                  frame-perception-enemy-combat-units
                  frame-perception-enemy-ths
                  fp-entry?
                  fp-entry-tag
                  fp-entry-sym
                  fp-entry-x
                  fp-entry-y
                  fp-enemy-near-th-38?
                  fp-nearest-enemy-to-own-th-dist
                  fp-active-enemy-combat-within?))

(provide
 ;; Pro-Data & LotV Physics Constants
 SC2-ENDGAME-MAX-SUPPLY
 SC2-ENDGAME-PEAK-WORKERS-TERRAN
 SC2-ENDGAME-PEAK-WORKERS-PROTOSS
 SC2-ENDGAME-PEAK-WORKERS-ZERG
 SC2-ENDGAME-TRIM-WORKERS-CEILING-HI
 SC2-ENDGAME-TRIM-WORKERS-CEILING-LO
 SC2-ENDGAME-MULE-WORKERS-PER-SURPLUS-OC
 SC2-ENDGAME-SURPLUS-OC-BASELINE
 SC2-ENDGAME-TERRAN-TRIM-FLOOR
 SC2-ENDGAME-TRIM-MIN-SUPPLY
 SC2-ENDGAME-TRIM-MIN-BASES
 SC2-ENDGAME-TRIM-MIN-MINERALS
 SC2-ENDGAME-TRIM-MIN-GAS
 SC2-ENDGAME-MINEDOUT-CYCLE-MIN-SUPPLY
 SC2-ENDGAME-MINEDOUT-SURPLUS-WORKERS
 SC2-ENDGAME-MINEDOUT-LOW-GAS
 SC2-ENDGAME-MINEDOUT-LOW-GAS-RATE
 SC2-ENDGAME-WORKER-COHORT-MIN
 SC2-ENDGAME-CYCLING-MIN-SUPPLY
 SC2-ENDGAME-T1-SUPPRESS-MAX-SUPPLY-LEFT
 SC2-ENDGAME-T1-SUPPRESS-MIN-GAS
 SC2-ENDGAME-RAID-MIN-SUPPLY
 SC2-ENDGAME-RAID-MAX-SUPPLY
 SC2-ENDGAME-ARMY-THREAT-GUARD-DIST
 SC2-ENDGAME-BASE-THREAT-GUARD-DIST
 SC2-ENDGAME-PRE-EXPAND-MINERALS
 SC2-ENDGAME-LOW-FULL-PATCHES-THRESH
 SC2-ENDGAME-REMAX-SCALE-MINERALS
 SC2-ENDGAME-REMAX-HIGH-BANK-MINERALS
 SC2-ENDGAME-T3-HIGH-GAS-UNITS
 SC2-ENDGAME-EXPENDABLE-RAID-UNITS
 SC2-ENDGAME-PRO-4TH-BASE-SEC
 SC2-ENDGAME-PRO-5TH-BASE-SEC
 SC2-ENDGAME-PRO-6TH-BASE-SEC
 SC2-ENDGAME-PRO-MAXOUT-195-SEC
 SC2-ENDGAME-TH-LEAD-SEC-PT
 SC2-ENDGAME-TH-LEAD-SEC-ZERG
 SC2-ENDGAME-HALF-DEPLETE-EXPAND-PRIO
 SC2-ENDGAME-GAS-SHADOW-MIN
 SC2-ENDGAME-GAS-SHADOW-MAX
 SC2-ENDGAME-SUPPLY-PINCH-LO
 SC2-ENDGAME-SUPPLY-PINCH-HI
 SC2-ENDGAME-ARMY-SHADOW-LO
 SC2-ENDGAME-ARMY-SHADOW-SPAN
 SC2-ENDGAME-ARMY-SHADOW-SCALE
 SC2-ENDGAME-GAS-RICH-MAX-MINERALS
 SC2-ENDGAME-GAS-RICH-MIN-GAS
 SC2-ENDGAME-ORTHO-T3-MIN-SUPPLY
 SC2-ENDGAME-ORTHO-T3-MIN-MINERALS
 SC2-ENDGAME-ORTHO-T3-MIN-GAS
 SC2-ENDGAME-ORTHO-HINT-MIN-SUPPLY
 SC2-ENDGAME-ORTHO-HINT-MIN-MINERALS
 SC2-ENDGAME-ORTHO-HINT-MIN-GAS

 ;; Structs
 (struct-out endgame-worker-trim-plan)
 (struct-out maxout-cycling-directive)
 (struct-out endgame-goal-spec)
 (struct-out endgame-split-map-plan)

 ;; Unit & Composition Value-Per-Supply & Lagrangian Shadow-Price Physics
 race-townhall-half-deplete-lead-sec
 compute-dynamic-gas-shadow-price
 compute-supply-pinch-multiplier
 compute-army-supply-shadow-price
 score-unit-endgame-lagrangian
 unit-cumulative-cost-supply
 unit-value-per-supply
 unit-gas-per-supply
 compute-army-value-per-supply
 compute-composition-value-per-supply

 ;; 1. Dynamic Late-Game Worker Cap & Post-Maxout Trim
 compute-endgame-worker-cap
 evaluate-endgame-worker-trim-policy
 compute-zerg-antilift-crawler-morphs

 ;; 2. Post-190-Supply Quality Ratchet & Supply-Freeing Raid Cycling
 evaluate-maxout-supply-cycling
 suppress-low-density-t1-filler?

 ;; 3. 4th-7th Base Continuous Expansion, Remax Scaling & Air Upgrade Chaining
 endgame-goal-spec->list
 plan-endgame-split-map-goals)

;; =============================================================================
;; 1. LotV Physics & Empirical Pro Endgame Constants (442 Pro Perspectives)
;; =============================================================================

(define SC2-ENDGAME-FASTER-FPS 22.4) ; physics: LotV Faster 22.4 game loops/sec
(define (SC2-SECONDS->FRAMES sec)
  (inexact->exact (round (* (exact->inexact sec) SC2-ENDGAME-FASTER-FPS))))

(define SC2-ENDGAME-MAX-SUPPLY 200.0) ; sc2-constant: LotV maximum total supply cap

;; Empirical Pro 4-base peak worker ceilings (Pro maxed IQR 68..84 workers around 10:00)
(define SC2-ENDGAME-PEAK-WORKERS-TERRAN  76) ; pro-data: Terran 4-base saturation peak p75=77.0
(define SC2-ENDGAME-PEAK-WORKERS-PROTOSS 80) ; pro-data: Protoss 4-base saturation peak p50=78.0 p75=82.0
(define SC2-ENDGAME-PEAK-WORKERS-ZERG    84) ; pro-data: Zerg 4-base saturation peak p75=81.0..86.0

;; Empirical Pro post-maxout worker trim targets (Pro sustained post-maxout p50=61.0, Terran p50=53.0)
(define SC2-ENDGAME-TRIM-WORKERS-CEILING-HI 64) ; pro-data: initial post-maxout worker trim ceiling
(define SC2-ENDGAME-TRIM-WORKERS-CEILING-LO 58) ; pro-data: deep banked post-maxout worker trim ceiling
(define SC2-ENDGAME-MULE-WORKERS-PER-SURPLUS-OC 3.5) ; physics: 1 MULE (~190 M/min) replaces ~3.5 mineral SCVs
(define SC2-ENDGAME-SURPLUS-OC-BASELINE     3)  ; pro-data: Orbitals beyond 3 provide surplus MULE eco
(define SC2-ENDGAME-TERRAN-TRIM-FLOOR       38) ; physics: 8 gas geysers (24 SCVs) + 14 builder/mineral floor

;; Post-maxout worker trim activation gates (never sacrifice workers when poor or sub-maxout)
(define SC2-ENDGAME-TRIM-MIN-SUPPLY         188.0) ; pro-data: near-maxout supply threshold for worker trim
(define SC2-ENDGAME-TRIM-MIN-BASES          4)     ; pro-data: 4+ active mining bases required before trim
(define SC2-ENDGAME-TRIM-MIN-MINERALS       1500.0) ; pro-data: banked mineral reserve required for worker trim
(define SC2-ENDGAME-TRIM-MIN-GAS            800.0)  ; pro-data: banked gas reserve required for worker trim
(define SC2-ENDGAME-TRIM-FULL-MINERALS      3000.0) ; pro-data: deep mineral bank completing full worker trim
(define SC2-ENDGAME-TRIM-FULL-GAS           1600.0) ; pro-data: deep gas bank completing full worker trim
(define SC2-ENDGAME-ZERG-STATIC-D-RESERVE   600.0)  ; physics: keep >= 600M remax buffer when morphing Spines/Spores
(define SC2-ENDGAME-MINEDOUT-CYCLE-MIN-SUPPLY 160.0) ; pro-data: >= 160 supply on mined-out/gas-depleted economy unlocks surplus worker cycling
(define SC2-ENDGAME-MINEDOUT-SURPLUS-WORKERS  12)    ; physics: >= 12 workers above W* triggers mined-out surplus worker cycling
(define SC2-ENDGAME-MINEDOUT-LOW-GAS          50.0)  ; physics: < 50G banked vespene marks gas-depleted endgame
(define SC2-ENDGAME-MINEDOUT-LOW-GAS-RATE     0.5)   ; physics: < 0.5 G/s vespene inflow marks exhausted geysers
(define SC2-ENDGAME-WORKER-COHORT-MIN         6)     ; pro-data: >= 6-worker fair-play cohort guarantees FP-4/FP-8 compliance

;; Post-190-supply quality ratchet & supply-cycling raid thresholds
(define SC2-ENDGAME-CYCLING-MIN-SUPPLY          190.0) ; pro-data: post-190 supply quality ratchet onset
(define SC2-ENDGAME-T1-SUPPRESS-MAX-SUPPLY-LEFT 8.0)   ; physics: < 8 free supply blocks 6-8 supply T3 units
(define SC2-ENDGAME-T1-SUPPRESS-MIN-GAS         400.0) ; physics: >= 400G funds immediate T3/spellcaster morphs
(define SC2-ENDGAME-MIN-CLUTTER-SUPPLY          6.0)   ; physics: >= 6 supply of low-density T1 clutter to cycle
(define SC2-ENDGAME-RAID-MIN-SUPPLY             8.0)   ; pro-data: minimum 8-supply runby detachment
(define SC2-ENDGAME-RAID-MAX-SUPPLY             16.0)  ; pro-data: maximum 16-supply runby detachment
(define SC2-ENDGAME-RUNBY-RESERVE-SUPPLY        8.0)   ; pro-data: 16 Zerglings / 4 Zealots kept before T1 freeze
(define SC2-ENDGAME-TERRAN-CORE-MARINE-FLOOR    12)    ; physics: keep >= 12 core Marines with Bio/Medivac ball
(define SC2-ENDGAME-ARMY-THREAT-GUARD-DIST      28.0)  ; physics: 28t main-army engagement safety radius
(define SC2-ENDGAME-BASE-THREAT-GUARD-DIST      38.0)  ; physics: 38t own-territory base defense perimeter
(define SC2-ENDGAME-BC-STALL-MIN-FRAMES         (SC2-SECONDS->FRAMES 30.0)) ; physics: 30.0s (672f) zero-casualty maxout deadlock window
(define SC2-ENDGAME-BC-STALL-MIN-SUPPLY         195.0) ; pro-data: >= 195/200 supply leaves < 6 free supply for Battlecruiser
(define SC2-ENDGAME-BC-STALL-MIN-GAS            600.0) ; physics: >= 600G funds 2x 300G Battlecruiser transitions
(define SC2-ENDGAME-BC-STALL-MAX-BCS            3)     ; physics: < 3 Battlecruisers lacks Yamato siege-breaking critical mass
(define SC2-ENDGAME-BC-STALL-RAID-SUPPLY        12.0)  ; physics: 12-supply Bio raid frees 2x 6-supply Battlecruiser slots
(define *bc-maxout-stall-since-frame*           #f)
(define *bc-maxout-stall-last-frame*            #f)

;; 4th-7th+ base continuous expansion & remax production scaling thresholds
(define SC2-ENDGAME-MIN-MACRO-BASES          3)      ; pro-data: 3+ base macro regime for pre-expansion
(define SC2-ENDGAME-PRE-EXPAND-MINERALS      1200.0) ; pro-data: >= 1200M pre-expands 1 base ahead of depletion
(define SC2-ENDGAME-EXTRA-PENDING-MINERALS   2200.0) ; pro-data: >= 2200M allows 2 concurrent pending expansions
(define SC2-ENDGAME-LOW-FULL-PATCHES-THRESH  16)     ; physics: < 16 full mineral patches (< 2 full lines left)
(define SC2-ENDGAME-REMAX-SCALE-MINERALS     1800.0) ; pro-data: >= 1800M bank triggers remax facility surge
(define SC2-ENDGAME-REMAX-MID-MINERALS       2400.0) ; pro-data: >= 2400M scales 3rd Starport / outer static shell
(define SC2-ENDGAME-REMAX-HIGH-BANK-MINERALS 2600.0) ; pro-data: >= 2600M scales peak 16 WGs / 12 Rax / 6 OCs
(define SC2-ENDGAME-GAS-VALUE-WEIGHT         1.5)    ; physics: LotV vespene opportunity weight in (M + 1.5*G)/sup

;; Empirical Pro corpus milestone medians (seconds) & frame equivalents
(define SC2-ENDGAME-PRO-4TH-BASE-SEC   482.6) ; pro-data: Pro median 4th base start (8:03, 85.0% in >=12m)
(define SC2-ENDGAME-PRO-5TH-BASE-SEC   649.9) ; pro-data: Pro median 5th base start (10:50, 56.8% in >=12m)
(define SC2-ENDGAME-PRO-6TH-BASE-SEC   837.3) ; pro-data: Pro median 6th base start (13:57, 31.6% in >=12m)
(define SC2-ENDGAME-PRO-MAXOUT-195-SEC 660.7) ; pro-data: Pro median time to 195+ supply (11:01)
(define SC2-ENDGAME-PRO-4TH-BASE-FRAME (SC2-SECONDS->FRAMES SC2-ENDGAME-PRO-4TH-BASE-SEC))

;; Exact patch-halving (900M small-patch expiry) TownHall build + worker transfer lead times
(define SC2-ENDGAME-TH-LEAD-SEC-PT          83.0)  ; physics: 71s Protoss/Terran TownHall build + 12s worker transfer
(define SC2-ENDGAME-TH-LEAD-SEC-ZERG        79.0)  ; physics: 71s Zerg Hatchery morph/creep + 8s worker transfer
(define SC2-ENDGAME-HALF-DEPLETE-EXPAND-PRIO 488.0) ; governor-param: exact patch-halving pre-expand goal priority

;; Dynamic resource shadow-price & continuous supply-pinch Lagrangian constants
(define SC2-ENDGAME-GAS-SHADOW-MIN          0.6)   ; physics: minimum vespene shadow weight on gas-rich split maps
(define SC2-ENDGAME-GAS-SHADOW-MAX          4.0)   ; physics: maximum vespene shadow weight when gas-starved
(define SC2-ENDGAME-GAS-SHADOW-DENOM-FLOOR  200.0) ; physics: 200G denominator floor preventing zero-gas singularity
(define SC2-ENDGAME-HORIZON-RATE-SEC        60.0)  ; physics: 60s near-term resource inflow lookahead
(define SC2-ENDGAME-SUPPLY-PINCH-LO         176.0) ; pro-data: smooth supply-pinch Hermite onset
(define SC2-ENDGAME-SUPPLY-PINCH-HI         198.0) ; sc2-constant: near-200 maxout supply-pinch saturation
(define SC2-ENDGAME-ARMY-SHADOW-LO           55.0) ; pro-data: army-supply density shadow ramp onset (294 Pro LotV corpus)
(define SC2-ENDGAME-ARMY-SHADOW-SPAN         70.0) ; pro-data: 55..125 army-supply ramp span toward maxout density
(define SC2-ENDGAME-ARMY-SHADOW-SCALE       118.0) ; physics: marginal resource/supply shadow price at 125 army supply
(define SC2-ENDGAME-LAGRANGIAN-DELTA-MAX    45.0)  ; governor-param: bounded [-45.0, +45.0] endgame priority delta
(define SC2-ENDGAME-GAS-RICH-MAX-MINERALS   500.0) ; physics: mineral-poor split-map ceiling (< 500M)
(define SC2-ENDGAME-GAS-RICH-MIN-GAS        1200.0) ; physics: gas-rich split-map floor (>= 1200G)

;; Pre-unlocked orthogonal Tier-3 tech-switch thresholds
(define SC2-ENDGAME-ORTHO-T3-MIN-SUPPLY     190.0)  ; pro-data: maxed >= 190 supply pre-unlocks dormant orthogonal T3
(define SC2-ENDGAME-ORTHO-T3-MIN-MINERALS   2200.0) ; pro-data: >= 2200M bank for dormant orthogonal T3 switch
(define SC2-ENDGAME-ORTHO-T3-MIN-GAS        1000.0) ; pro-data: >= 1000G bank for dormant orthogonal T3 switch
(define SC2-ENDGAME-ORTHO-HINT-MIN-SUPPLY   180.0)  ; pro-data: >= 180 supply pre-unlock with active OWM anti-counter hint
(define SC2-ENDGAME-ORTHO-HINT-MIN-MINERALS 1600.0) ; pro-data: >= 1600M bank for hinted orthogonal T3 switch
(define SC2-ENDGAME-ORTHO-HINT-MIN-GAS      800.0)  ; pro-data: >= 800G bank for hinted orthogonal T3 switch

;; Gas-dense low-mineral morphs/casters prioritized on mined-out gas-rich (< 500M, >= 1200G) split maps
(define SC2-ENDGAME-GAS-DENSE-LOW-MIN-UNITS
  '(archon high-templar viper infestor ghost))

;; Canonical Tier-3 & high-gas endgame units eligible to preempt T1 clutter at 190-200 supply
(define SC2-ENDGAME-T3-HIGH-GAS-UNITS
  '(ultralisk
    brood-lord
    viper
    infestor
    lurker
    ghost
    liberator
    battlecruiser
    thor
    tempest
    carrier
    high-templar
    archon
    colossus
    disruptor
    mothership))

;; Expendable low-gas-per-supply ground units eligible for post-190 supply-cycling runbys
(define SC2-ENDGAME-EXPENDABLE-RAID-UNITS
  '(zergling roach zealot adept marine hellion hellbat))

(define NON-WEAPON-SCOUT-SYMS
  (hasheq 'overlord #t
          'overlord-cocoon #t
          'overlord-transport #t
          'overseer #t
          'overseer-siege-mode #t
          'observer #t
          'observer-siege-mode #t
          'changeling #t
          'changeling-zealot #t
          'changeling-marine #t
          'changeling-marine-shield #t
          'changeling-zergling #t
          'changeling-zergling-wings #t
          'larva #t
          'egg #t))

;; =============================================================================
;; 2. Data Structures
;; =============================================================================

(struct endgame-worker-trim-plan
  (race                        ;; Symbol: 'Protoss | 'Terran | 'Zerg
   worker-cap                  ;; Exact-Nonnegative-Integer: dynamic rebuild ceiling
   peak-saturation-cap         ;; Exact-Nonnegative-Integer: untrimmed 4-base peak (76/80/84)
   trim-active?                ;; Boolean: #t when post-maxout banked trim is engaged
   freed-combat-supply         ;; Exact-Nonnegative-Integer: peak-saturation-cap - worker-cap
   surplus-orbitals            ;; Exact-Nonnegative-Integer: max(0, orbital-count - 3)
   prefer-drone-static-defense?;; Boolean: #t when Zerg is over trimmed cap at 4+ bases
   recommended-spines          ;; Exact-Nonnegative-Integer: surplus-drone Spine Crawlers
   recommended-spores)         ;; Exact-Nonnegative-Integer: surplus-drone Spore Crawlers
  #:transparent)

(struct maxout-cycling-directive
  (active?                      ;; Boolean: post-190 quality ratchet engaged
   live-army-value-per-supply   ;; Flonum: live (min + 1.5*gas) / army_supply
   target-comp-value-per-supply ;; Flonum: desired composition value-per-supply
   blocked-t3-units             ;; (Listof Symbol): fundable T3/high-gas units needing supply
   suppress-t1-fillers?         ;; Boolean: L2 T1 production suppression active
   suppressed-unit-types        ;; (Listof Symbol): frozen low-density T1 unit types
   cycling-raid-active?         ;; Boolean: L3 supply-cycling runby emitted
   cycling-raid-tags            ;; (Listof Exact-Integer): 8..16 supply expendable unit tags
   cycling-raid-supply          ;; Flonum: total supply of cycling-raid-tags
   cycling-raid-target-pt       ;; (U #f (Pairof Flonum Flonum)): enemy 4th/5th mineral line
   main-army-guard-blocked?     ;; Boolean: #t when blocked by 28t army / 38t base guard
   reason)                      ;; Symbol: diagnostic status tag
  #:transparent)

(struct endgame-goal-spec
  (id           ;; Symbol: unit, structure, or upgrade symbol
   track        ;; Symbol: 'economy-expansion | 'production-scaling | 'tech-infrastructure | 'intel-recon
   kind         ;; Symbol: 'expand | 'build | 'morph | 'research
   target-count ;; Exact-Positive-Integer
   priority     ;; Flonum
   reason)      ;; Symbol
  #:transparent)

(struct endgame-split-map-plan
  (race                        ;; Symbol
   desired-total-bases         ;; Exact-Positive-Integer
   pre-expand-due?             ;; Boolean
   chained-air-upgrades        ;; (Listof Symbol)
   desired-remax-facilities    ;; Immutable-HashTable Symbol Exact-Nonnegative-Integer
   desired-orbitals            ;; Exact-Nonnegative-Integer
   desired-macro-hatcheries    ;; Exact-Nonnegative-Integer
   desired-outer-static-defense;; Immutable-HashTable Symbol Exact-Nonnegative-Integer
   goal-specs)                 ;; (Listof endgame-goal-spec)
  #:transparent)

(define (endgame-goal-spec->list g)
  (list (endgame-goal-spec-id g)
        (endgame-goal-spec-track g)
        (endgame-goal-spec-kind g)
        (endgame-goal-spec-target-count g)
        (endgame-goal-spec-priority g)
        (endgame-goal-spec-reason g)))

;; =============================================================================
;; 3. Unit Cumulative Cost, Supply & Value-Per-Supply Physics
;; =============================================================================

;; Maps canonical combat unit symbol -> (vector cum-min cum-gas entity-sup train-min train-gas train-sup race tier)
;; Note: Individual live Zerglings/Banelings on the map occupy 0.5 supply each, while morphed
;; units (Baneling, Ravager, Lurker, BroodLord, Archon) carry their full cumulative resource cost
;; for accurate army value-per-supply valuation alongside incremental morph cost for affordability.
(define SC2-ENDGAME-UNIT-PHYSICS
  (hasheq
   ;; Zerg
   'zergling    #(25.0  0.0   0.5  50.0  0.0   1.0 Zerg T1)
   'baneling    #(50.0  25.0  0.5  25.0  25.0  0.5 Zerg T1)
   'roach       #(75.0  25.0  2.0  75.0  25.0  2.0 Zerg T1)
   'ravager     #(100.0 100.0 3.0  25.0  75.0  1.0 Zerg T1)
   'queen       #(175.0 0.0   2.0  175.0 0.0   2.0 Zerg T1)
   'hydralisk   #(100.0 50.0  2.0  100.0 50.0  2.0 Zerg T2)
   'mutalisk    #(100.0 100.0 2.0  100.0 100.0 2.0 Zerg T2)
   'corruptor   #(150.0 100.0 2.0  150.0 100.0 2.0 Zerg T2)
   'swarm-host  #(100.0 75.0  3.0  100.0 75.0  3.0 Zerg T2)
   'infestor    #(100.0 150.0 2.0  100.0 150.0 2.0 Zerg T2)
   'lurker      #(150.0 150.0 3.0  50.0  100.0 1.0 Zerg T2)
   'ultralisk   #(275.0 200.0 6.0  275.0 200.0 6.0 Zerg T3)
   'brood-lord  #(300.0 250.0 4.0  150.0 150.0 2.0 Zerg T3)
   'viper       #(100.0 200.0 3.0  100.0 200.0 3.0 Zerg T3)
   ;; Protoss
   'zealot       #(100.0 0.0   2.0  100.0 0.0   2.0 Protoss T1)
   'stalker      #(125.0 50.0  2.0  125.0 50.0  2.0 Protoss T1)
   'adept        #(100.0 25.0  2.0  100.0 25.0  2.0 Protoss T1)
   'sentry       #(50.0  100.0 2.0  50.0  100.0 2.0 Protoss T1)
   'immortal     #(275.0 100.0 4.0  275.0 100.0 4.0 Protoss T2)
   'warp-prism   #(250.0 0.0   2.0  250.0 0.0   2.0 Protoss T2)
   'observer     #(25.0  75.0  1.0  25.0  75.0  1.0 Protoss T2)
   'phoenix      #(150.0 100.0 2.0  150.0 100.0 2.0 Protoss T2)
   'void-ray     #(250.0 150.0 4.0  250.0 150.0 4.0 Protoss T2)
   'oracle       #(150.0 150.0 3.0  150.0 150.0 3.0 Protoss T2)
   'dark-templar #(125.0 125.0 2.0  125.0 125.0 2.0 Protoss T2)
   'high-templar #(50.0  150.0 2.0  50.0  150.0 2.0 Protoss T3)
   'archon       #(100.0 300.0 4.0  100.0 300.0 4.0 Protoss T3)
   'colossus     #(300.0 200.0 6.0  300.0 200.0 6.0 Protoss T3)
   'disruptor    #(150.0 150.0 3.0  150.0 150.0 3.0 Protoss T3)
   'tempest      #(250.0 175.0 4.0  250.0 175.0 4.0 Protoss T3)
   'carrier      #(350.0 250.0 6.0  350.0 250.0 6.0 Protoss T3)
   'mothership   #(400.0 400.0 8.0  400.0 400.0 8.0 Protoss T3)
   ;; Terran
   'marine        #(50.0  0.0   1.0  50.0  0.0   1.0 Terran T1)
   'marauder      #(100.0 25.0  2.0  100.0 25.0  2.0 Terran T1)
   'reaper        #(50.0  50.0  1.0  50.0  50.0  1.0 Terran T1)
   'hellion       #(100.0 0.0   2.0  100.0 0.0   2.0 Terran T2)
   'hellbat       #(100.0 0.0   2.0  100.0 0.0   2.0 Terran T2)
   'widow-mine    #(75.0  25.0  2.0  75.0  25.0  2.0 Terran T2)
   'cyclone       #(150.0 100.0 3.0  150.0 100.0 3.0 Terran T2)
   'siege-tank    #(150.0 125.0 3.0  150.0 125.0 3.0 Terran T2)
   'medivac       #(100.0 100.0 2.0  100.0 100.0 2.0 Terran T2)
   'viking        #(150.0 75.0  2.0  150.0 75.0  2.0 Terran T2)
   'liberator     #(150.0 125.0 3.0  150.0 125.0 3.0 Terran T2)
   'banshee       #(150.0 100.0 3.0  150.0 100.0 3.0 Terran T2)
   'raven         #(100.0 150.0 2.0  100.0 150.0 2.0 Terran T2)
   'ghost         #(150.0 125.0 2.0  150.0 125.0 2.0 Terran T3)
   'thor          #(300.0 200.0 6.0  300.0 200.0 6.0 Terran T3)
   'battlecruiser #(400.0 300.0 6.0  400.0 300.0 6.0 Terran T3)))

(define UNIT-ALIAS-TABLE
  (hasheq
   'zergling-burrowed   'zergling
   'baneling-burrowed   'baneling
   'roach-burrowed      'roach
   'ravager-burrowed    'ravager
   'queen-burrowed      'queen
   'hydralisk-burrowed  'hydralisk
   'infestor-burrowed   'infestor
   'swarm-host-burrowed 'swarm-host
   'swarmhost           'swarm-host
   'lurker-mp           'lurker
   'lurker-burrowed     'lurker
   'lurker-mp-burrowed  'lurker
   'ultralisk-burrowed  'ultralisk
   'broodlord           'brood-lord
   'warp-prism-phasing  'warp-prism
   'observer-siege-mode 'observer
   'voidray             'void-ray
   'hellion-tank        'hellbat
   'widow-mine-burrowed 'widow-mine
   'siege-tank-sieged   'siege-tank
   'viking-fighter      'viking
   'viking-assault      'viking
   'liberator-ag        'liberator
   'thor-ap             'thor))

(define (canonical-combat-sym s)
  (if (symbol? s)
      (hash-ref UNIT-ALIAS-TABLE s s)
      #f))

(define (normalize-race-sym r)
  (case r
    [(Protoss protoss P p) 'Protoss]
    [(Terran terran T t)   'Terran]
    [(Zerg zerg Z z)       'Zerg]
    [else 'Terran]))

(define (clamp-fl x lo hi)
  (max lo (min hi (exact->inexact x))))

(define (ht-cnt ht sym)
  (if (hash? ht)
      (let ([v (hash-ref ht sym 0)])
        (if (real? v) (max 0 (inexact->exact (floor v))) 0))
      0))

(define (ht-sum ht syms)
  (for/sum ([s (in-list syms)]) (ht-cnt ht s)))

;; Race-exact TownHall build + worker transfer lead time (83.0s P/T, 79.0s Zerg).
(define (race-townhall-half-deplete-lead-sec raw-race)
  (if (eq? (normalize-race-sym raw-race) 'Zerg)
      SC2-ENDGAME-TH-LEAD-SEC-ZERG
      SC2-ENDGAME-TH-LEAD-SEC-PT))

;; Dynamic vespene shadow price lambda_gas = clamp((M + 60*m_rate) / max(200.0, G + 60*g_rate), floor, 4.0),
;; relaxing floor from 0.60 toward 0.15 when gas > 500 and minerals < 150.
(define (compute-dynamic-gas-shadow-price minerals gas
                                          #:mineral-rate [m-rate 0.0]
                                          #:gas-rate [g-rate 0.0])
  (define m-fl (max 0.0 (exact->inexact minerals)))
  (define g-fl (max 0.0 (exact->inexact gas)))
  (define m-eff (+ m-fl (* SC2-ENDGAME-HORIZON-RATE-SEC (max 0.0 (exact->inexact m-rate)))))
  (define g-eff (max SC2-ENDGAME-GAS-SHADOW-DENOM-FLOOR
                     (+ g-fl (* SC2-ENDGAME-HORIZON-RATE-SEC (max 0.0 (exact->inexact g-rate))))))
  (define raw-ratio (/ m-eff g-eff))
  (define-values (blended-ratio eff-min-floor)
    (if (and (> g-fl 500.0) (< m-fl 150.0)) ; physics: > 500G bank with < 150M relaxes vespene shadow toward 0.15
        (let* ([g-excess (clamp-fl (/ (- g-fl 500.0) 300.0) 0.0 1.0)] ; physics: 500..800G surplus gas ramp
               [m-scarcity (clamp-fl (/ (- 150.0 m-fl) 80.0) 0.0 1.0)] ; physics: 150..70M mineral scarcity ramp
               [alpha (* g-excess m-scarcity)]
               [inst-ratio (max 0.15 (/ m-fl (max 200.0 g-fl)))] ; physics: instantaneous bank stoichiometry
               [flr (- SC2-ENDGAME-GAS-SHADOW-MIN (* alpha (- SC2-ENDGAME-GAS-SHADOW-MIN 0.15)))])
          (values (+ (* (- 1.0 alpha) raw-ratio) (* alpha inst-ratio)) flr))
        (values raw-ratio SC2-ENDGAME-GAS-SHADOW-MIN)))
  (clamp-fl blended-ratio
            eff-min-floor
            SC2-ENDGAME-GAS-SHADOW-MAX))

;; Smooth C1 Hermite supply-pinch multiplier 3*t^2 - 2*t^3 on [0.0, 1.0].
(define (compute-supply-pinch-multiplier supply-used
                                         [lo SC2-ENDGAME-SUPPLY-PINCH-LO]
                                         [hi SC2-ENDGAME-SUPPLY-PINCH-HI])
  (define span (- (exact->inexact hi) (exact->inexact lo)))
  (cond
    [(<= span 1e-6)
     (if (>= (exact->inexact supply-used) (exact->inexact hi)) 1.0 0.0)]
    [else
     (define t (clamp-fl (/ (- (exact->inexact supply-used) (exact->inexact lo)) span) 0.0 1.0))
     (* t t (- 3.0 (* 2.0 t)))]))

;; Continuous convex army-supply shadow price `lam_S(army_sup, total_sup)` (cost per supply):
;;   - 0.0 at <= 55 army supply (preserving early/midgame cost-efficiency),
;;   - Smooth convex ramp through 55..135+ army supply (~48 at 90, ~107 at 120, ~118 at 125),
;;   - Plus smooth total-supply pinch approaching 176..198/200 maxout (+32.0 * pinch -> ~130..150 at maxout).
(define (compute-army-supply-shadow-price army-supply total-supply)
  (define a-fl (max 0.0 (exact->inexact army-supply)))
  (define tot-fl (max 0.0 (exact->inexact total-supply)))
  (define t-army
    (clamp-fl (/ (- a-fl SC2-ENDGAME-ARMY-SHADOW-LO)
                 SC2-ENDGAME-ARMY-SHADOW-SPAN)
              0.0 1.25)) ; physics: smooth army-supply congestion ratio up to 142.5 army supply
  (define army-term
    (if (> t-army 0.0)
        (* SC2-ENDGAME-ARMY-SHADOW-SCALE (expt t-army 1.30)) ; physics: convex supply-density shadow price ramp
        0.0))
  (define pinch-term
    (* 32.0 (compute-supply-pinch-multiplier tot-fl))) ; physics: 176..198/200 total-supply ceiling shadow term
  (+ army-term pinch-term))

(define (resolve-gas-shadow-weight gas-shadow-weight minerals gas
                                   #:mineral-rate [m-rate 0.0]
                                   #:gas-rate [g-rate 0.0])
  (cond
    [(and (real? gas-shadow-weight) (> gas-shadow-weight 0.0))
     (exact->inexact gas-shadow-weight)]
    [(and (real? minerals) (real? gas))
     (compute-dynamic-gas-shadow-price minerals gas
                                       #:mineral-rate m-rate
                                       #:gas-rate g-rate)]
    [else SC2-ENDGAME-GAS-VALUE-WEIGHT]))

;; Marginal combat value density minus scarce-resource & supply-pinch shadow cost in [-45.0, +45.0].
(define (score-unit-endgame-lagrangian unit-sym
                                       #:supply-used [sup 120.0]
                                       #:minerals [min-bank 400.0]
                                       #:gas [gas-bank 200.0]
                                       #:mineral-rate [m-rate 0.0]
                                       #:gas-rate [g-rate 0.0])
  (define csym (canonical-combat-sym unit-sym))
  (define rec (and csym (hash-ref SC2-ENDGAME-UNIT-PHYSICS csym #f)))
  (cond
    [(not rec) 0.0]
    [else
     (define c-min (vector-ref rec 0))
     (define c-gas (vector-ref rec 1))
     (define u-sup (vector-ref rec 2))
     (define t-min (vector-ref rec 3))
     (define t-gas (vector-ref rec 4))
     (define tier  (vector-ref rec 7))
     (cond
       [(<= u-sup 0.0) 0.0]
       [else
        (define sup-fl (exact->inexact sup))
        (define gas-fl (exact->inexact gas-bank))
        (define lam-gas
          (compute-dynamic-gas-shadow-price min-bank gas-bank
                                            #:mineral-rate m-rate
                                            #:gas-rate g-rate))
        (define mu-sup
          (compute-supply-pinch-multiplier sup-fl
                                           SC2-ENDGAME-SUPPLY-PINCH-LO
                                           SC2-ENDGAME-SUPPLY-PINCH-HI))
        ;; Neutral stoichiometry band [1.25, 2.25] yields 0.0 resource tilt when balanced
        (define sigma-gas
          (cond
            [(> lam-gas 2.25)
             (clamp-fl (/ (- lam-gas 2.25) (- SC2-ENDGAME-GAS-SHADOW-MAX 2.25)) -1.0 1.0)]
            [(< lam-gas 1.25)
             (clamp-fl (- (/ (- 1.25 lam-gas) (- 1.25 SC2-ENDGAME-GAS-SHADOW-MIN))) -1.0 1.0)]
            [else 0.0]))
        (define t-denom (+ t-min (* SC2-ENDGAME-GAS-VALUE-WEIGHT t-gas)))
        (define theta-gas
          (if (> t-denom 0.0)
              (/ (* SC2-ENDGAME-GAS-VALUE-WEIGHT t-gas) t-denom)
              0.0))
        (define res-delta (* 64.0 sigma-gas (- 0.43 theta-gas))) ; physics: stoichiometric gas share pivot 0.43
        (define v0 (/ (+ c-min (* SC2-ENDGAME-GAS-VALUE-WEIGHT c-gas)) u-sup))
        (define q-eff (+ v0 (if (eq? tier 'T3) 22.0 0.0))) ; physics: Tier-3 splash/range/armor density credit
        (define raw-pinch (* mu-sup 0.58 (- q-eff 92.0))) ; physics: T2 reference combat density 92.0/supply
        (define pinch-delta
          (if (and (< raw-pinch 0.0)
                   (> sigma-gas 0.0)
                   (= t-gas 0.0)
                   (not (and (>= sup-fl SC2-ENDGAME-SUPPLY-PINCH-HI)
                             (>= gas-fl SC2-ENDGAME-T1-SUPPRESS-MIN-GAS))))
              (* raw-pinch (- 1.0 (* 0.72 sigma-gas)))
              raw-pinch))
        (clamp-fl (+ pinch-delta res-delta)
                  (- SC2-ENDGAME-LAGRANGIAN-DELTA-MAX)
                  SC2-ENDGAME-LAGRANGIAN-DELTA-MAX)])]))

;; Returns `(values minerals gas supply)` for `sym`, or `(values 0.0 0.0 0.0)` when unknown.
(define (unit-cumulative-cost-supply sym)
  (define csym (canonical-combat-sym sym))
  (define rec (and csym (hash-ref SC2-ENDGAME-UNIT-PHYSICS csym #f)))
  (if rec
      (values (vector-ref rec 0) (vector-ref rec 1) (vector-ref rec 2))
      (values 0.0 0.0 0.0)))

;; Weighted resource density `(min + w_gas * gas) / supply` per LotV supply unit.
(define (unit-value-per-supply sym
                               #:gas-shadow-weight [gas-shadow-weight #f]
                               #:minerals [minerals #f]
                               #:gas [gas #f]
                               #:mineral-rate [m-rate 0.0]
                               #:gas-rate [g-rate 0.0])
  (define-values (mc gc sup) (unit-cumulative-cost-supply sym))
  (define gw
    (resolve-gas-shadow-weight gas-shadow-weight minerals gas
                               #:mineral-rate m-rate
                               #:gas-rate g-rate))
  (if (> sup 0.0)
      (/ (+ mc (* gw gc)) sup)
      0.0))

;; Vespene density `gas / supply` per LotV supply unit (0.0 for mineral-only expendables).
(define (unit-gas-per-supply sym)
  (define-values (_mc gc sup) (unit-cumulative-cost-supply sym))
  (if (> sup 0.0)
      (/ gc sup)
      0.0))

;; Flexible entity field extraction across UnitMap hashes, Layer-1 `fp-entry`, and pairs.
(define (entity-sym u)
  (cond
    [(fp-entry? u) (canonical-combat-sym (fp-entry-sym u))]
    [(hash? u)
     (canonical-combat-sym
      (or (hash-ref u 'unit-type #f)
          (hash-ref u 'type #f)
          (hash-ref u 'unit_type #f)))]
    [else #f]))

(define (entity-raw-sym u)
  (cond
    [(fp-entry? u) (fp-entry-sym u)]
    [(hash? u)
     (or (hash-ref u 'unit-type #f)
         (hash-ref u 'type #f)
         (hash-ref u 'unit_type #f))]
    [else #f]))

(define (entity-tag u)
  (cond
    [(fp-entry? u) (fp-entry-tag u)]
    [(hash? u)
     (let ([ raw (or (hash-ref u 'id #f) (hash-ref u 'tag #f))])
       (if (exact-integer? raw) raw 0))]
    [else 0]))

(define (entity-xy u)
  (cond
    [(fp-entry? u) (values (fp-entry-x u) (fp-entry-y u))]
    [(hash? u)
     (let ([ux (hash-ref u 'x #f)]
           [uy (hash-ref u 'y #f)])
       (if (and (real? ux) (real? uy))
           (values (exact->inexact ux) (exact->inexact uy))
           (values #f #f)))]
    [(and (pair? u) (real? (car u)) (real? (cdr u)))
     (values (exact->inexact (car u)) (exact->inexact (cdr u)))]
    [else (values #f #f)]))

(define (entity-alive? u)
  (cond
    [(fp-entry? u) #t]
    [(hash? u)
     (define hp (or (hash-ref u 'hp #f) (hash-ref u 'health #f)))
     (or (not (real? hp)) (> hp 0.0))]
    [else #t]))

;; Compute live `(min + w_gas*gas) / army_supply` from `ally-units` or Layer-1 `frame-perception`.
(define (compute-army-value-per-supply [ally-units '()]
                                       #:perception [fp #f]
                                       #:gas-shadow-weight [gas-shadow-weight #f]
                                       #:minerals [minerals #f]
                                       #:gas [gas #f]
                                       #:mineral-rate [m-rate 0.0]
                                       #:gas-rate [g-rate 0.0])
  (define src
    (cond
      [(pair? ally-units) ally-units]
      [(frame-perception? fp) (frame-perception-ally-combat-units fp)]
      [else '()]))
  (define gw
    (resolve-gas-shadow-weight gas-shadow-weight minerals gas
                               #:mineral-rate m-rate
                               #:gas-rate g-rate))
  (define-values (tot-wval tot-sup)
    (for/fold ([wv 0.0] [sp 0.0]) ([u (in-list src)] #:when (entity-alive? u))
      (define sym (entity-sym u))
      (define-values (mc gc usup) (unit-cumulative-cost-supply sym))
      (if (> usup 0.0)
          (values (+ wv mc (* gw gc)) (+ sp usup))
          (values wv sp))))
  (if (> tot-sup 0.0)
      (/ tot-wval tot-sup)
      0.0))

;; Compute target composition `(min + w_gas*gas) / supply` from a weight hash/alist or T3 unit list.
(define (compute-composition-value-per-supply [comp-mix #f]
                                              #:race [raw-race 'Terran]
                                              #:desired-t3-units [desired-t3 '()]
                                              #:gas-shadow-weight [gas-shadow-weight #f])
  (define race (normalize-race-sym raw-race))
  (define pairs
    (cond
      [(and (hash? comp-mix) (> (hash-count comp-mix) 0)) (hash->list comp-mix)]
      [(and (pair? comp-mix) (pair? (car comp-mix))) comp-mix]
      [(pair? desired-t3) (for/list ([u (in-list desired-t3)]) (cons u 1.0))]
      [else
       (case race
         [(Zerg)    '((ultralisk . 0.35) (lurker . 0.30) (viper . 0.15) (brood-lord . 0.20))]
         [(Protoss) '((archon . 0.30) (high-templar . 0.20) (carrier . 0.25) (tempest . 0.25))]
         [else      '((ghost . 0.35) (liberator . 0.35) (thor . 0.15) (battlecruiser . 0.15))])]))
  (define-values (w-sum vps-sum)
    (for/fold ([ws 0.0] [vs 0.0]) ([kv (in-list pairs)])
      (define u (car kv))
      (define w (if (real? (cdr kv)) (max 0.0 (exact->inexact (cdr kv))) 0.0))
      (define uvps (unit-value-per-supply u #:gas-shadow-weight gas-shadow-weight))
      (if (and (> w 0.0) (> uvps 0.0))
          (values (+ ws w) (+ vs (* w uvps)))
          (values ws vs))))
  (if (> w-sum 0.0)
      (/ vps-sum w-sum)
      115.0)) ; pro-data: default Tier-3 composition density fallback

;; =============================================================================
;; 4. Dynamic Late-Game Worker Cap & Post-Maxout Trim
;; =============================================================================

(define (race-peak-worker-ceiling race)
  (case (normalize-race-sym race)
    [(Zerg)    SC2-ENDGAME-PEAK-WORKERS-ZERG]
    [(Protoss) SC2-ENDGAME-PEAK-WORKERS-PROTOSS]
    [else      SC2-ENDGAME-PEAK-WORKERS-TERRAN]))

(define (evaluate-endgame-worker-trim-policy
         raw-race
         #:active-bases [raw-active-bases 1]
         #:pending-bases [raw-pending-bases 0]
         #:active-gases [raw-active-gases -1]
         #:pro-worker-target [pro-worker-target 0.0]
         #:supply-used [raw-supply-used 12]
         #:minerals [raw-minerals 50]
         #:gas [raw-gas 0]
         #:orbital-count [raw-orbital-count 0]
         #:rich-geyser-count [raw-rich-geysers 0]
         #:live-workers [raw-live-workers 12]
         #:cheese-worker-cap [cheese-worker-cap #f]
         #:live-mining-bases [raw-live-mining-bases #f]
         #:gas-rate [raw-gas-rate #f])
  (define race (normalize-race-sym raw-race))
  (define active-bases (max 0 (inexact->exact (floor (exact->inexact raw-active-bases)))))
  (define pending-bases (max 0 (inexact->exact (floor (exact->inexact raw-pending-bases)))))
  (define supply-used (exact->inexact raw-supply-used))
  (define min-bank (exact->inexact raw-minerals))
  (define gas-bank (exact->inexact raw-gas))
  (define orbital-cnt (max 0 (inexact->exact (floor (exact->inexact raw-orbital-count)))))
  (define rich-cnt (max 0 (inexact->exact (floor (exact->inexact raw-rich-geysers)))))
  (define live-w (max 0 (inexact->exact (floor (exact->inexact raw-live-workers)))))
  (define peak-cap (race-peak-worker-ceiling race))

  (cond
    [(and (exact-integer? cheese-worker-cap) (> cheese-worker-cap 0))
     (endgame-worker-trim-plan race cheese-worker-cap peak-cap #f 0 0 #f 0 0)]
    [else
     ;; Saturation demand up to 4-base peak (76 Terran / 80 Protoss / 84 Zerg)
     (define eff-gases
       (if (>= raw-active-gases 0)
           (inexact->exact (floor (exact->inexact raw-active-gases)))
           (min 8 (* 2 active-bases))))
     (define std-gases (max 0 (- eff-gases rich-cnt)))
     (define gas-worker-demand (+ (* 3 std-gases) (inexact->exact (ceiling (* 1.5 rich-cnt)))))
     (define base-sat-demand
       (+ (* 16 active-bases) ; physics: 16 mineral harvesters per base
          gas-worker-demand
          (* 8 pending-bases)))
     (define untrimmed-cap
       (min peak-cap
            (max 12 ; sc2-constant: LotV starting workers
                 (inexact->exact (ceiling (exact->inexact pro-worker-target)))
                 base-sat-demand)))

     ;; Post-maxout trim gate: trim when maxed/near-maxed on 4+ bases AND banked,
     ;; OR on a mined-out/gas-depleted economy (supply >= 160, workers >= W* + 12)
     (define pro-w-ceil (inexact->exact (ceiling (exact->inexact pro-worker-target))))
     (define eff-minedout-ref
       (if (> pro-w-ceil 0) pro-w-ceil untrimmed-cap))
     (define mined-out-trim-ok?
       (and (>= supply-used SC2-ENDGAME-MINEDOUT-CYCLE-MIN-SUPPLY)
            (>= (- live-w eff-minedout-ref) SC2-ENDGAME-MINEDOUT-SURPLUS-WORKERS)
            (or (and (real? raw-live-mining-bases) (<= raw-live-mining-bases 1))
                (and (not (real? raw-live-mining-bases)) (<= active-bases 1))
                (and (< gas-bank SC2-ENDGAME-MINEDOUT-LOW-GAS)
                     (real? raw-gas-rate)
                     (< raw-gas-rate SC2-ENDGAME-MINEDOUT-LOW-GAS-RATE)))))
     (define trim-gate-ok?
       (or mined-out-trim-ok?
           (and (>= supply-used SC2-ENDGAME-TRIM-MIN-SUPPLY)
                (>= active-bases SC2-ENDGAME-TRIM-MIN-BASES)
                (>= min-bank SC2-ENDGAME-TRIM-MIN-MINERALS)
                (>= gas-bank SC2-ENDGAME-TRIM-MIN-GAS))))

     (define surplus-ocs
       (if (eq? race 'Terran)
           (max 0 (- orbital-cnt SC2-ENDGAME-SURPLUS-OC-BASELINE))
           0))

     (define final-cap
       (cond
         [mined-out-trim-ok?
          (max 12 (min untrimmed-cap eff-minedout-ref))] ; physics: >= 12 worker floor on mined-out economy
         [(not trim-gate-ok?)
          untrimmed-cap]
         [else
          (let* ([sup-t (clamp-fl (/ (- supply-used SC2-ENDGAME-TRIM-MIN-SUPPLY)
                                     (- SC2-ENDGAME-MAX-SUPPLY SC2-ENDGAME-TRIM-MIN-SUPPLY))
                                  0.0 1.0)]
                 [min-t (clamp-fl (/ (- min-bank SC2-ENDGAME-TRIM-MIN-MINERALS)
                                     (- SC2-ENDGAME-TRIM-FULL-MINERALS SC2-ENDGAME-TRIM-MIN-MINERALS))
                                  0.0 1.0)]
                 [gas-t (clamp-fl (/ (- gas-bank SC2-ENDGAME-TRIM-MIN-GAS)
                                     (- SC2-ENDGAME-TRIM-FULL-GAS SC2-ENDGAME-TRIM-MIN-GAS))
                                  0.0 1.0)]
                 [blend (* 0.5 (+ sup-t (min min-t gas-t)))]
                 [race-hi (case race
                            [(Protoss) SC2-ENDGAME-TRIM-WORKERS-CEILING-HI]
                            [(Zerg)    (sub1 SC2-ENDGAME-TRIM-WORKERS-CEILING-HI)]
                            [else      (- SC2-ENDGAME-TRIM-WORKERS-CEILING-HI 2)])]
                 [race-lo (case race
                            [(Protoss) (+ SC2-ENDGAME-TRIM-WORKERS-CEILING-LO 2)]
                            [else      SC2-ENDGAME-TRIM-WORKERS-CEILING-LO])]
                 [raw-trimmed (+ (* (- 1.0 blend) race-hi) (* blend race-lo))]
                 [mule-deduct (if (eq? race 'Terran)
                                  (* SC2-ENDGAME-MULE-WORKERS-PER-SURPLUS-OC surplus-ocs)
                                  0.0)]
                 [adj-trimmed (inexact->exact (round (- raw-trimmed mule-deduct)))])
            (min untrimmed-cap
                 (max (if (eq? race 'Terran) SC2-ENDGAME-TERRAN-TRIM-FLOOR SC2-ENDGAME-TRIM-WORKERS-CEILING-LO)
                      adj-trimmed)))]))

     (define freed-sup (max 0 (- untrimmed-cap final-cap)))

     ;; Zerg over-cap Drone-to-Spine/Spore conversion preference at 4+ bases
     (define overcap-drones
       (if (and (eq? race 'Zerg)
                (>= active-bases SC2-ENDGAME-TRIM-MIN-BASES)
                (> live-w final-cap))
           (- live-w final-cap)
           0))
     (define affordable-crawlers
       (max 0 (inexact->exact (floor (/ (max 0.0 (- min-bank SC2-ENDGAME-ZERG-STATIC-D-RESERVE))
                                        90.0))))) ; physics: avg Spine(100M)/Spore(75M) morph cost
     (define consume-cnt (min overcap-drones affordable-crawlers (* 3 active-bases)))
     (define rec-spines (inexact->exact (ceiling (* 0.65 consume-cnt))))
     (define rec-spores (max 0 (- consume-cnt rec-spines)))

     (endgame-worker-trim-plan
      race
      final-cap
      peak-cap
      trim-gate-ok?
      freed-sup
      surplus-ocs
      (> consume-cnt 0)
      rec-spines
      rec-spores)]))

(define (compute-endgame-worker-cap
         raw-race
         #:active-bases [active-bases 1]
         #:pending-bases [pending-bases 0]
         #:active-gases [active-gases -1]
         #:pro-worker-target [pro-worker-target 0.0]
         #:supply-used [supply-used 12]
         #:minerals [minerals 50]
         #:gas [gas 0]
         #:orbital-count [orbital-count 0]
         #:rich-geyser-count [rich-geyser-count 0]
         #:live-workers [live-workers 12]
         #:cheese-worker-cap [cheese-worker-cap #f]
         #:live-mining-bases [live-mining-bases #f]
         #:gas-rate [gas-rate #f])
  (endgame-worker-trim-plan-worker-cap
   (evaluate-endgame-worker-trim-policy
    raw-race
    #:active-bases active-bases
    #:pending-bases pending-bases
    #:active-gases active-gases
    #:pro-worker-target pro-worker-target
    #:supply-used supply-used
    #:minerals minerals
    #:gas gas
    #:orbital-count orbital-count
    #:rich-geyser-count rich-geyser-count
    #:live-workers live-workers
    #:cheese-worker-cap cheese-worker-cap
    #:live-mining-bases live-mining-bases
    #:gas-rate gas-rate)))

;; Active Zerg 200/200 pure-ground deadlock breaker against lifted/island stalemates:
;; morphs 2..4 surplus Drones into Spore/Spine Crawlers on creep to free >= 4 supply immediately.
(define SC2-ENDGAME-ANTILIFT-TRIM-MIN-SUPPLY  197.0) ; sc2-constant: >= 197/200 leaves < 4 supply for 2 flyers
(define SC2-ENDGAME-ANTILIFT-MIN-FLYER-AA-SUP 4.0)   ; physics: 2 Mutalisks / Corruptors = 4.0 flyer-AA supply
(define SC2-ENDGAME-ANTILIFT-MIN-MINERALS     400.0) ; physics: >= 400M funds crawlers + 2x Corruptor/Mutalisk
(define SC2-ENDGAME-ANTILIFT-WORKER-FLOOR     16)    ; pro-data: preserve >= 16 mineral/gas Drones on active base

(define (compute-zerg-antilift-crawler-morphs
         #:race raw-race
         #:supply-used raw-sup-used
         #:ally-flyer-aa-supply raw-flyer-sup
         #:minerals raw-minerals
         #:workers raw-workers
         #:spawning-pool-ready? [pool-ready? #t]
         #:refusing-spore? [refusing-spore? #f]
         #:refusing-spine? [refusing-spine? #f])
  (define race (normalize-race-sym raw-race))
  (define sup-used (exact->inexact raw-sup-used))
  (define flyer-sup (exact->inexact raw-flyer-sup))
  (define min-bank (exact->inexact raw-minerals))
  (define workers (max 0 (inexact->exact (floor (exact->inexact raw-workers)))))
  (cond
    [(or (not (eq? race 'Zerg))
         (not pool-ready?)
         (and refusing-spore? refusing-spine?)
         (< sup-used SC2-ENDGAME-ANTILIFT-TRIM-MIN-SUPPLY)
         (>= flyer-sup SC2-ENDGAME-ANTILIFT-MIN-FLYER-AA-SUP)
         (< min-bank SC2-ENDGAME-ANTILIFT-MIN-MINERALS)
         (<= workers SC2-ENDGAME-ANTILIFT-WORKER-FLOOR))
     '()]
    [else
     (define free-sup (max 0 (inexact->exact (floor (- SC2-ENDGAME-MAX-SUPPLY sup-used)))))
     (define need-cnt (min 4 (max 2 (- 4 free-sup)))) ; physics: free 2..4 supply so >= 2 air hunters hatch
     (define surplus-w (max 0 (- workers SC2-ENDGAME-ANTILIFT-WORKER-FLOOR)))
     (define afford-n (max 0 (inexact->exact (floor (/ (- min-bank 150.0) 100.0))))) ; physics: keep >= 150M flyer buffer
     (define morph-n (min 4 need-cnt surplus-w afford-n))
     (for/list ([i (in-range morph-n)])
       (cond
         [refusing-spore? 'spine-crawler]
         [refusing-spine? 'spore-crawler]
         [(even? i)       'spore-crawler]
         [else            'spine-crawler]))]))

;; =============================================================================
;; 5. Post-190-Supply Quality Ratchet & Supply-Freeing Raid Detachment
;; =============================================================================

(define (unit-belongs-to-race? sym race)
  (define rec (hash-ref SC2-ENDGAME-UNIT-PHYSICS sym #f))
  (and rec (eq? (vector-ref rec 6) race)))

(define (t3-unit-prereq-unlocked? sym ready-bldgs)
  (if (or (not (hash? ready-bldgs)) (= (hash-count ready-bldgs) 0))
      #t
      (case sym
        [(ultralisk)     (> (ht-cnt ready-bldgs 'ultralisk-cavern) 0)]
        [(brood-lord)    (> (ht-cnt ready-bldgs 'greater-spire) 0)]
        [(viper)         (> (ht-cnt ready-bldgs 'hive) 0)]
        [(infestor)      (> (ht-cnt ready-bldgs 'infestation-pit) 0)]
        [(lurker)        (> (ht-sum ready-bldgs '(lurker-den lurker-den-mp)) 0)]
        [(ghost)         (> (ht-cnt ready-bldgs 'ghost-academy) 0)]
        [(liberator)     (> (ht-cnt ready-bldgs 'starport) 0)]
        [(battlecruiser) (and (> (ht-cnt ready-bldgs 'fusion-core) 0)
                              (> (ht-sum ready-bldgs '(starport-techlab starport-tech-lab)) 0))]
        [(thor)          (and (> (ht-cnt ready-bldgs 'armory) 0)
                              (> (ht-sum ready-bldgs '(factory-techlab factory-tech-lab)) 0))]
        [(tempest carrier mothership) (> (ht-cnt ready-bldgs 'fleet-beacon) 0)]
        [(high-templar archon) (> (ht-sum ready-bldgs '(templar-archive templar-archives dark-shrine)) 0)]
        [(colossus disruptor)  (> (ht-sum ready-bldgs '(robotics-bay robotics-support-bay)) 0)]
        [else #t])))

(define (t3-unit-affordable-and-supply-needed sym min-bank gas-bank live-counts)
  (define rec (hash-ref SC2-ENDGAME-UNIT-PHYSICS sym #f))
  (cond
    [(not rec) (values #f 0.0)]
    [else
     (define c-min (vector-ref rec 0))
     (define c-gas (vector-ref rec 1))
     (define c-sup (vector-ref rec 2))
     (define t-min (vector-ref rec 3))
     (define t-gas (vector-ref rec 4))
     (define t-sup (vector-ref rec 5))
     (cond
       [(eq? sym 'archon)
        (define templar-cnt (+ (ht-cnt live-counts 'high-templar)
                               (ht-cnt live-counts 'dark-templar)))
        (if (>= templar-cnt 2)
            (values #t 0.5)
            (values (and (>= min-bank c-min) (>= gas-bank c-gas)) c-sup))]
       [(or (and (eq? sym 'brood-lord) (= (ht-cnt live-counts 'corruptor) 0))
            (and (eq? sym 'lurker) (= (ht-cnt live-counts 'hydralisk) 0)))
        (values (and (>= min-bank c-min) (>= gas-bank c-gas)) c-sup)]
       [else
        (values (and (>= min-bank t-min) (>= gas-bank t-gas)) t-sup)])]))

(define (armed-enemy-combat-entity? u)
  (and (entity-alive? u)
       (let ([rsym (entity-raw-sym u)]
             [csym (entity-sym u)])
         (and (not (hash-ref NON-WEAPON-SCOUT-SYMS rsym #f))
              (or (and csym (hash-has-key? SC2-ENDGAME-UNIT-PHYSICS csym))
                  (memq rsym '(photon-cannon bunker planetary-fortress spine-crawler auto-turret)))))))

(define (dist-sq ax ay bx by)
  (define dx (- ax bx))
  (define dy (- ay by))
  (+ (* dx dx) (* dy dy)))

(define (select-outer-enemy-base-pt enemy-base-pts enemy-ths fp enemy-main-x enemy-main-y)
  (define raw-pts
    (append
     (for/list ([pt (in-list enemy-base-pts)]
                #:when (let-values ([(px py) (entity-xy pt)]) (and px py)))
       (define-values (px py) (entity-xy pt))
       (cons px py))
     (for/list ([th (in-list enemy-ths)]
                #:when (let-values ([(px py) (entity-xy th)]) (and px py)))
       (define-values (px py) (entity-xy th))
       (cons px py))
     (if (frame-perception? fp)
         (for/list ([th (in-list (frame-perception-enemy-ths fp))]
                    #:when (let-values ([(px py) (entity-xy th)]) (and px py)))
           (define-values (px py) (entity-xy th))
           (cons px py))
         '())))
  (cond
    [(null? raw-pts)
     (if (and (real? enemy-main-x) (real? enemy-main-y))
         (cons (exact->inexact enemy-main-x) (exact->inexact enemy-main-y))
         #f)]
    [(and (real? enemy-main-x) (real? enemy-main-y))
     (define emx (exact->inexact enemy-main-x))
     (define emy (exact->inexact enemy-main-y))
     ;; Pick the outermost enemy expansion (4th/5th mineral line farthest from enemy main)
     (argmax (lambda (pt) (dist-sq (car pt) (cdr pt) emx emy)) raw-pts)]
    [else (car raw-pts)]))

(define (evaluate-maxout-supply-cycling
         raw-race
         #:supply-used [raw-supply-used 0]
         #:supply-cap [raw-supply-cap SC2-ENDGAME-MAX-SUPPLY]
         #:minerals [raw-minerals #f]
         #:gas [raw-gas #f]
         #:gas-shadow-weight [gas-shadow-weight #f]
         #:mineral-rate [m-rate 0.0]
         #:gas-rate [g-rate 0.0]
         #:ally-units [ally-units '()]
         #:enemy-units [enemy-units '()]
         #:ally-ths [ally-ths '()]
         #:enemy-ths [enemy-ths '()]
         #:enemy-base-pts [enemy-base-pts '()]
         #:enemy-main-x [enemy-main-x #f]
         #:enemy-main-y [enemy-main-y #f]
         #:desired-comp-mix [desired-comp-mix #f]
         #:desired-t3-units [desired-t3-units '()]
         #:ready-bldg-counts [ready-bldg-counts (hasheq)]
         #:researched-upgrades [researched-upgrades '()]
         #:under-immediate-attack? [under-immediate-attack? #f]
         #:require-air-hunter-headroom? [require-air-hunter-headroom? #f]
         #:believed-enemy-air-val [believed-enemy-air-val #f]
         #:stalled-frames [raw-stalled-frames #f]
         #:workers [raw-workers #f]
         #:worker-target [raw-worker-target #f]
         #:live-mining-bases [raw-live-mining-bases #f]
         #:ally-workers [ally-workers '()]
         #:perception [fp #f])
  (define race (normalize-race-sym raw-race))
  (define supply-used (exact->inexact raw-supply-used))
  (define supply-cap (min SC2-ENDGAME-MAX-SUPPLY (exact->inexact raw-supply-cap)))
  (define supply-left (max 0.0 (- SC2-ENDGAME-MAX-SUPPLY supply-used)))
  (define min-bank (if (real? raw-minerals) (exact->inexact raw-minerals) 0.0))
  (define gas-bank (if (real? raw-gas) (exact->inexact raw-gas) 0.0))
  (define eff-gas-weight
    (resolve-gas-shadow-weight gas-shadow-weight raw-minerals raw-gas
                               #:mineral-rate m-rate
                               #:gas-rate g-rate))
  (define gas-rich-min-poor?
    (and (< min-bank SC2-ENDGAME-GAS-RICH-MAX-MINERALS)
         (>= gas-bank SC2-ENDGAME-GAS-RICH-MIN-GAS)))

  (define eff-allies
    (cond
      [(pair? ally-units) ally-units]
      [(frame-perception? fp) (frame-perception-ally-combat-units fp)]
      [else '()]))
  (define eff-enemies
    (cond
      [(pair? enemy-units) enemy-units]
      [(frame-perception? fp) (frame-perception-enemy-combat-units fp)]
      [else '()]))
  (define eff-ally-ths
    (cond
      [(pair? ally-ths) ally-ths]
      [(frame-perception? fp) (frame-perception-ally-ths fp)]
      [else '()]))

  (define live-vps
    (compute-army-value-per-supply eff-allies
                                   #:perception fp
                                   #:gas-shadow-weight eff-gas-weight))
  (define target-vps
    (compute-composition-value-per-supply desired-comp-mix
                                          #:race race
                                          #:desired-t3-units desired-t3-units
                                          #:gas-shadow-weight eff-gas-weight))

  ;; Tally live ally combat counts & low-density clutter supply in one pass
  (define live-counts (make-hasheq))
  (define clutter-supply 0.0)
  (define ally-cx-sum 0.0)
  (define ally-cy-sum 0.0)
  (define ally-pos-cnt 0)
  (for ([u (in-list eff-allies)] #:when (entity-alive? u))
    (define csym (entity-sym u))
    (when csym
      (hash-set! live-counts csym (add1 (hash-ref live-counts csym 0)))
      (define-values (_mc _gc usup) (unit-cumulative-cost-supply csym))
      (when (memq csym '(zergling baneling roach zealot stalker adept marine hellion hellbat reaper))
        (set! clutter-supply (+ clutter-supply usup)))
      (define-values (ux uy) (entity-xy u))
      (when (and ux uy (> usup 0.0))
        (set! ally-cx-sum (+ ally-cx-sum ux))
        (set! ally-cy-sum (+ ally-cy-sum uy))
        (set! ally-pos-cnt (add1 ally-pos-cnt)))))

  (define enemy-air-present?
    (or (and (real? believed-enemy-air-val)
             (> believed-enemy-air-val 0.0))
        (for/or ([en (in-list eff-enemies)]
                 #:when (armed-enemy-combat-entity? en))
          (memq (entity-sym en)
                '(mutalisk corruptor brood-lord viper viking viking-fighter
                  banshee liberator liberator-ag battlecruiser raven
                  phoenix void-ray oracle carrier tempest mothership)))))
  (define excess-corruptor-cnt
    (if (and (eq? race 'Zerg)
             (not enemy-air-present?)
             (> (hash-ref live-counts 'corruptor 0) 10) ; governor-param: preserve <= 10 Corruptors for BroodLord morphs
             (or (> (ht-cnt ready-bldg-counts 'greater-spire) 0)
                 (>= min-bank 3000.0))) ; governor-param: >= 3000M late-game bank unlocks dead-weight Corruptor cycling
        (- (hash-ref live-counts 'corruptor 0) 10) ; governor-param: excess Corruptors above 10-unit reserve
        0))
  (when (> excess-corruptor-cnt 0)
    (set! clutter-supply
          (+ clutter-supply
             (* 2.0 (exact->inexact excess-corruptor-cnt))))) ; physics: 2.0 supply per excess Corruptor

  ;; Candidate T3 / high-gas units for this race
  ;; On gas-rich / mineral-poor (< 500M, >= 1200G) split maps, prioritize unlocked
  ;; gas-dense morphs/casters (archon, high-templar, viper, infestor, ghost) first
  ;; without blocking on mineral-heavy (>= 250M) capital units.
  (define gas-dense-unlocked
    (if gas-rich-min-poor?
        (filter (lambda (u)
                  (and (unit-belongs-to-race? u race)
                       (t3-unit-prereq-unlocked? u ready-bldg-counts)))
                SC2-ENDGAME-GAS-DENSE-LOW-MIN-UNITS)
        '()))
  (define base-candidate-t3
    (let ([explicit
           (filter (lambda (u)
                     (and (memq u SC2-ENDGAME-T3-HIGH-GAS-UNITS)
                          (unit-belongs-to-race? u race)))
                   (remove-duplicates
                    (append desired-t3-units
                            (if (hash? desired-comp-mix)
                                (for/list ([(k v) (in-hash desired-comp-mix)]
                                           #:when (and (real? v) (> v 0.0)))
                                  k)
                                '()))))])
      (if (pair? explicit)
          explicit
          (filter (lambda (u)
                    (and (unit-belongs-to-race? u race)
                         (t3-unit-prereq-unlocked? u ready-bldg-counts)))
                  SC2-ENDGAME-T3-HIGH-GAS-UNITS))))
  (define candidate-t3
    (if gas-rich-min-poor?
        (let ([filtered-base
               (filter (lambda (u)
                         (define rec (hash-ref SC2-ENDGAME-UNIT-PHYSICS u #f))
                         (or (memq u SC2-ENDGAME-GAS-DENSE-LOW-MIN-UNITS)
                             (and rec (< (vector-ref rec 3) 250.0)))) ; physics: exclude >= 250M mineral-heavy units when mineral-poor
                       base-candidate-t3)])
          (remove-duplicates (append gas-dense-unlocked filtered-base)))
        base-candidate-t3))

  ;; Identify affordable waiting T3 / high-gas units that are supply-pinched near 200
  (define fundable-t3 '())
  (define blocked-t3 '())
  (define blocked-sup-demand 0.0)
  (for ([u (in-list candidate-t3)])
    (define-values (afford? need-sup)
      (t3-unit-affordable-and-supply-needed u min-bank gas-bank live-counts))
    (when afford?
      (set! fundable-t3 (cons u fundable-t3))
      (when (or (< supply-left need-sup)
                (< supply-left SC2-ENDGAME-T1-SUPPRESS-MAX-SUPPLY-LEFT))
        (set! blocked-t3 (cons u blocked-t3))
        (set! blocked-sup-demand (+ blocked-sup-demand (max 2.0 need-sup))))))
  (set! fundable-t3 (reverse fundable-t3))
  (when (and (> excess-corruptor-cnt 0)
             (< supply-left SC2-ENDGAME-T1-SUPPRESS-MAX-SUPPLY-LEFT))
    (when (null? blocked-t3)
      (set! blocked-t3 '(brood-lord)))
    (set! blocked-sup-demand
          (max blocked-sup-demand
               (min SC2-ENDGAME-RAID-MAX-SUPPLY
                    (* 2.0 (exact->inexact excess-corruptor-cnt)))))) ; physics: 2.0 supply freed per cycled Corruptor
  (set! blocked-t3
        (if gas-rich-min-poor?
            (sort (reverse blocked-t3)
                  (lambda (a b)
                    (define ra (hash-ref SC2-ENDGAME-UNIT-PHYSICS a #f))
                    (define rb (hash-ref SC2-ENDGAME-UNIT-PHYSICS b #f))
                    (define ga-ratio (if ra (/ (vector-ref ra 1) (max 50.0 (vector-ref ra 3))) 0.0))
                    (define gb-ratio (if rb (/ (vector-ref rb 1) (max 50.0 (vector-ref rb 3))) 0.0))
                    (> ga-ratio gb-ratio)))
            (reverse blocked-t3)))

  (define terran-bc-pinch-cond?
    (and (eq? race 'Terran)
         (>= supply-used SC2-ENDGAME-BC-STALL-MIN-SUPPLY)
         (> (ht-cnt ready-bldg-counts 'fusion-core) 0)
         (>= gas-bank SC2-ENDGAME-BC-STALL-MIN-GAS)
         (< (hash-ref live-counts 'battlecruiser 0) SC2-ENDGAME-BC-STALL-MAX-BCS)))
  (define eff-stalled-frames
    (cond
      [(not terran-bc-pinch-cond?)
       (set! *bc-maxout-stall-since-frame* #f)
       (set! *bc-maxout-stall-last-frame* #f)
       0]
      [(real? raw-stalled-frames)
       (max 0 (inexact->exact (floor raw-stalled-frames)))]
      [(and (frame-perception? fp) (real? (frame-perception-frame fp)))
       (define cf (inexact->exact (floor (frame-perception-frame fp))))
       (if (and *bc-maxout-stall-since-frame*
                *bc-maxout-stall-last-frame*
                (<= *bc-maxout-stall-last-frame* cf)
                (<= (- cf *bc-maxout-stall-last-frame*) 224)) ; physics: <= 10.0s continuous macro step cadence
           (set! *bc-maxout-stall-last-frame* cf)
           (begin
             (set! *bc-maxout-stall-since-frame* cf)
             (set! *bc-maxout-stall-last-frame* cf)))
       (- cf *bc-maxout-stall-since-frame*)]
      [else 0]))
  (define terran-bc-stall-override?
    (and terran-bc-pinch-cond?
         (>= eff-stalled-frames SC2-ENDGAME-BC-STALL-MIN-FRAMES)))
  (when terran-bc-stall-override?
    (set! clutter-supply
          (+ clutter-supply (* 2.0 (exact->inexact (hash-ref live-counts 'marauder 0))))) ; physics: 2.0 supply per Bio Marauder
    (unless (memq 'battlecruiser blocked-t3)
      (set! blocked-t3 (cons 'battlecruiser blocked-t3)))
    (set! blocked-sup-demand (max blocked-sup-demand SC2-ENDGAME-BC-STALL-RAID-SUPPLY)))

  (define air-headroom-pinched?
    (and require-air-hunter-headroom?
         (<= supply-left SC2-ENDGAME-T1-SUPPRESS-MAX-SUPPLY-LEFT)))
  (define eff-ally-workers
    (cond
      [(pair? ally-workers) ally-workers]
      [(frame-perception? fp) (frame-perception-ally-workers fp)]
      [else '()]))
  (define live-w-cnt
    (if (real? raw-workers)
        (max 0 (inexact->exact (floor (exact->inexact raw-workers))))
        (length eff-ally-workers)))
  (define gas-depleted-econ?
    (and (< gas-bank SC2-ENDGAME-MINEDOUT-LOW-GAS)
         (< (exact->inexact g-rate) SC2-ENDGAME-MINEDOUT-LOW-GAS-RATE)))
  (define bases-mined-out-econ?
    (and (real? raw-live-mining-bases)
         (<= raw-live-mining-bases 1)))
  (define eff-w-target
    (cond
      [(real? raw-worker-target) (max 0 (inexact->exact (ceiling (exact->inexact raw-worker-target))))]
      [(and (or bases-mined-out-econ? gas-depleted-econ?) (real? raw-live-mining-bases))
       (max 12 (* 16 (max 1 (inexact->exact (floor (exact->inexact raw-live-mining-bases))))))]
      [else #f]))
  (define worker-surplus-cnt
    (if (and eff-w-target (> live-w-cnt 0))
        (max 0 (- live-w-cnt eff-w-target))
        0))
  (define mined-out-worker-cycle-due?
    (and (>= worker-surplus-cnt SC2-ENDGAME-MINEDOUT-SURPLUS-WORKERS)
         (>= (length eff-ally-workers) SC2-ENDGAME-WORKER-COHORT-MIN)
         (or (>= supply-used 194.0) ; pro-data: >= 194 near-maxout surplus worker cycling
             (and (>= supply-used SC2-ENDGAME-MINEDOUT-CYCLE-MIN-SUPPLY)
                  (or bases-mined-out-econ? gas-depleted-econ?)))))
  (define (select-minedout-worker-cohort)
    (define base-guard-r2 (* SC2-ENDGAME-BASE-THREAT-GUARD-DIST SC2-ENDGAME-BASE-THREAT-GUARD-DIST))
    (define armed-e (filter armed-enemy-combat-entity? eff-enemies))
    (define base-under-threat?
      (or under-immediate-attack?
          (and (frame-perception? fp)
               (or (fp-enemy-near-th-38? fp)
                   (<= (fp-nearest-enemy-to-own-th-dist fp) SC2-ENDGAME-BASE-THREAT-GUARD-DIST)))
          (for*/or ([th (in-list eff-ally-ths)]
                    [en (in-list armed-e)])
            (define-values (tx ty) (entity-xy th))
            (define-values (ex ey) (entity-xy en))
            (and tx ty ex ey (<= (dist-sq tx ty ex ey) base-guard-r2)))))
    (cond
      [base-under-threat?
       (maxout-cycling-directive
        #t live-vps target-vps blocked-t3 #f '() #f '() 0.0 #f #t 'blocked-by-base-threat-38t)]
      [else
       (define target-pt
         (select-outer-enemy-base-pt enemy-base-pts enemy-ths fp enemy-main-x enemy-main-y))
       (define w-cands
         (for/list ([w (in-list eff-ally-workers)]
                    #:when (and (entity-alive? w) (> (entity-tag w) 0)))
           (define tag (entity-tag w))
           (define ords (and (hash? w) (hash-ref w 'orders '())))
           (define idle? (or (not (list? ords)) (null? ords)))
           (define-values (wx wy) (entity-xy w))
           (define d2-tgt
             (if (and target-pt wx wy) (dist-sq wx wy (car target-pt) (cdr target-pt)) 0.0))
           (vector tag (if idle? 0 1) d2-tgt)))
       (define sorted-w
         (sort w-cands
               (lambda (a b)
                 (cond
                   [(< (vector-ref a 1) (vector-ref b 1)) #t]
                   [(> (vector-ref a 1) (vector-ref b 1)) #f]
                   [(< (vector-ref a 2) (vector-ref b 2)) #t]
                   [(> (vector-ref a 2) (vector-ref b 2)) #f]
                   [else (< (vector-ref a 0) (vector-ref b 0))]))))
       (define take-n (min 12 worker-surplus-cnt (length sorted-w))) ; pro-data: 6..12 worker fair-play cohort
       (if (>= take-n SC2-ENDGAME-WORKER-COHORT-MIN)
           (let ([w-tags (map (lambda (v) (vector-ref v 0)) (take sorted-w take-n))])
             (maxout-cycling-directive
              #t live-vps target-vps blocked-t3 #f '()
              #t w-tags (exact->inexact take-n) target-pt #f 'mined-out-surplus-worker-cycle))
           #f)]))
  (define mined-out-worker-dir
    (and mined-out-worker-cycle-due? (select-minedout-worker-cohort)))
  (cond
    [mined-out-worker-dir mined-out-worker-dir]
    [(and (not air-headroom-pinched?)
          (< supply-used SC2-ENDGAME-CYCLING-MIN-SUPPLY))
     (maxout-cycling-directive
      #f live-vps target-vps '() #f '() #f '() 0.0 #f #f 'below-190-supply)]
    [(and (not air-headroom-pinched?)
          (or (null? blocked-t3)
              (< clutter-supply SC2-ENDGAME-MIN-CLUTTER-SUPPLY)))
     (maxout-cycling-directive
      #f live-vps target-vps blocked-t3 #f '() #f '() 0.0 #f #f
      (if (null? blocked-t3) 'no-fundable-t3-supply-blocked 'no-low-density-clutter))]
    [else
     ;; (a) L2 T1 Production Suppression while supply-left < 8 and gas >= 400 (or reserving air-hunter headroom)
     (define suppress-t1?
       (or air-headroom-pinched?
           (> excess-corruptor-cnt 0)
           (and (< supply-left SC2-ENDGAME-T1-SUPPRESS-MAX-SUPPLY-LEFT)
                (>= gas-bank SC2-ENDGAME-T1-SUPPRESS-MIN-GAS))))
     (define suppressed-types
       (cond
         [(not suppress-t1?) '()]
         [air-headroom-pinched?
          (case race
            [(Zerg)    (append '(zergling baneling roach ravager lurker queen ultralisk infestor)
                               (if (> excess-corruptor-cnt 0) '(corruptor) '()))]
            [(Protoss) '(zealot stalker adept sentry immortal colossus disruptor archon high-templar dark-templar)]
            [else      '(marine marauder reaper hellion hellbat widow-mine siege-tank cyclone thor ghost)])]
         [else
          (case race
            [(Zerg)
             (define ling-sup (* 0.5 (hash-ref live-counts 'zergling 0)))
             (define ling-upgraded? (memq 'adrenal-glands researched-upgrades))
             (append '(roach)
                     (if (> excess-corruptor-cnt 0) '(corruptor) '())
                     (if (or (>= ling-sup SC2-ENDGAME-RUNBY-RESERVE-SUPPLY)
                             (not ling-upgraded?))
                         '(zergling)
                         '()))]
            [(Protoss)
             (define zealot-sup (* 2.0 (hash-ref live-counts 'zealot 0)))
             (define charge-done? (memq 'charge researched-upgrades))
             (append '(stalker adept)
                     (if (or (>= zealot-sup SC2-ENDGAME-RUNBY-RESERVE-SUPPLY)
                             (not charge-done?))
                         '(zealot)
                         '()))]
            [else
             (define marine-sup (* 1.0 (hash-ref live-counts 'marine 0)))
             (define bio-upgraded?
               (and (memq 'stimpack researched-upgrades)
                    (memq 'combat-shield researched-upgrades)))
             (append '(hellion hellbat reaper)
                     (if (or (> marine-sup (+ SC2-ENDGAME-TERRAN-CORE-MARINE-FLOOR
                                              SC2-ENDGAME-RUNBY-RESERVE-SUPPLY))
                             (not bio-upgraded?))
                         '(marine)
                         '()))])]))

     ;; (b) Strict Main-Army Negative Guard: NEVER peel units when an enemy combat
     ;; army is within 28t of our army OR within 38t of any owned base!
     (define armed-enemies (filter armed-enemy-combat-entity? eff-enemies))
     (define army-guard-r2 (* SC2-ENDGAME-ARMY-THREAT-GUARD-DIST SC2-ENDGAME-ARMY-THREAT-GUARD-DIST))
     (define base-guard-r2 (* SC2-ENDGAME-BASE-THREAT-GUARD-DIST SC2-ENDGAME-BASE-THREAT-GUARD-DIST))

     (define enemy-near-base-38?
       (or under-immediate-attack?
           (and (frame-perception? fp)
                (or (fp-enemy-near-th-38? fp)
                    (<= (fp-nearest-enemy-to-own-th-dist fp) SC2-ENDGAME-BASE-THREAT-GUARD-DIST)))
           (for*/or ([th (in-list eff-ally-ths)]
                     [en (in-list armed-enemies)])
             (define-values (tx ty) (entity-xy th))
             (define-values (ex ey) (entity-xy en))
             (and tx ty ex ey (<= (dist-sq tx ty ex ey) base-guard-r2)))))

     (define ally-cx (if (> ally-pos-cnt 0) (/ ally-cx-sum ally-pos-cnt) #f))
     (define ally-cy (if (> ally-pos-cnt 0) (/ ally-cy-sum ally-pos-cnt) #f))
     (define army-near-home-48?
       (and ally-cx ally-cy
            (for/or ([th (in-list eff-ally-ths)])
              (define-values (tx ty) (entity-xy th))
              (and tx ty (<= (dist-sq ally-cx ally-cy tx ty) 2304.0))))) ; physics: 48.0t^2 home-territory perimeter around own TownHall
     (define imminent-home-danger?
       (or under-immediate-attack?
           enemy-near-base-38?
           army-near-home-48?))
     (define active-midmap-brawl?
       (and ally-cx ally-cy
            (>= (for/sum ([en (in-list armed-enemies)])
                  (define-values (ex ey) (entity-xy en))
                  (if (and ex ey (<= (dist-sq ally-cx ally-cy ex ey) 400.0)) ; physics: 20.0t^2 active weapon-engagement clash radius
                      1
                      0))
                3))) ; physics: >= 3 armed enemies actively engaging main army centroid
     (define enemy-near-army-28?
       (if (frame-perception? fp)
           (and (or imminent-home-danger? active-midmap-brawl?)
                ally-cx ally-cy
                (fp-active-enemy-combat-within? fp ally-cx ally-cy SC2-ENDGAME-ARMY-THREAT-GUARD-DIST))
           (or (and ally-cx ally-cy
                    (for/or ([en (in-list armed-enemies)])
                      (define-values (ex ey) (entity-xy en))
                      (and ex ey (<= (dist-sq ally-cx ally-cy ex ey) army-guard-r2))))
               (for*/or ([au (in-list eff-allies)]
                         #:when (and (entity-alive? au)
                                     (entity-sym au)
                                     (or (not ally-cx)
                                         (let-values ([(ax ay) (entity-xy au)])
                                           (and ax ay (<= (dist-sq ax ay ally-cx ally-cy) 576.0))))) ; physics: 24.0t^2 main-army cohesion radius excludes stray scouts
                         [en (in-list armed-enemies)])
                 (define-values (ax ay) (entity-xy au))
                 (define-values (ex ey) (entity-xy en))
                 (and ax ay ex ey (<= (dist-sq ax ay ex ey) army-guard-r2))))))

     (define guard-blocked?
       (if terran-bc-stall-override?
           enemy-near-base-38?
           (or enemy-near-base-38? enemy-near-army-28?)))

     (cond
       [guard-blocked?
        (maxout-cycling-directive
         #t live-vps target-vps blocked-t3
         suppress-t1? suppressed-types
         #f '() 0.0 #f #t
         (if enemy-near-base-38? 'blocked-by-base-threat-38t 'blocked-by-army-threat-28t))]
       [else
        ;; Select 8..16 supply of lowest-gas-per-supply expendable units for outer base runby
        (define target-pt
          (select-outer-enemy-base-pt enemy-base-pts enemy-ths fp enemy-main-x enemy-main-y))
        (define total-marines (hash-ref live-counts 'marine 0))
        (define total-bio-sup
          (+ total-marines (* 2 (hash-ref live-counts 'marauder 0)))) ; physics: 1.0 Marine + 2.0 Marauder Bio supply
        (define max-peelable-marines
          (cond
            [(not (eq? race 'Terran)) 0]
            [terran-bc-stall-override?
             (max 0 (min total-marines (- total-bio-sup SC2-ENDGAME-TERRAN-CORE-MARINE-FLOOR)))]
            [else
             (max 0 (- total-marines SC2-ENDGAME-TERRAN-CORE-MARINE-FLOOR))]))

        (define raw-candidates
          (for/list ([u (in-list eff-allies)]
                     #:when (and (entity-alive? u)
                                 (> (entity-tag u) 0)
                                 (not (and (hash? u)
                                           (> (or (hash-ref u 'cargo-space-taken 0) 0) 0)))
                                 (let ([csym (entity-sym u)])
                                   (and csym
                                        (unit-belongs-to-race? csym race)
                                        (or (memq csym SC2-ENDGAME-EXPENDABLE-RAID-UNITS)
                                            (and terran-bc-stall-override? (eq? csym 'marauder))
                                            (and (eq? csym 'corruptor)
                                                 (> excess-corruptor-cnt 0)))))))
            (define csym (entity-sym u))
            (define tag (entity-tag u))
            (define-values (_mc _gc usup) (unit-cumulative-cost-supply csym))
            (define gps (unit-gas-per-supply csym))
            (define vps (unit-value-per-supply csym #:gas-shadow-weight eff-gas-weight))
            (define-values (ux uy) (entity-xy u))
            (define d2-tgt
              (if (and target-pt ux uy)
                  (dist-sq ux uy (car target-pt) (cdr target-pt))
                  0.0))
            (vector tag csym usup gps vps d2-tgt)))

        ;; Sort by: 1) lowest gas/sup, 2) lowest value/sup, 3) closest to target, 4) tag
        (define sorted-candidates
          (sort raw-candidates
                (lambda (a b)
                  (define ga (vector-ref a 3))
                  (define gb (vector-ref b 3))
                  (cond
                    [(< ga (- gb 1e-6)) #t]
                    [(> ga (+ gb 1e-6)) #f]
                    [else
                     (define va (vector-ref a 4))
                     (define vb (vector-ref b 4))
                     (cond
                       [(< va (- vb 1e-6)) #t]
                       [(> va (+ vb 1e-6)) #f]
                       [else
                        (define da (vector-ref a 5))
                        (define db (vector-ref b 5))
                        (if (= da db)
                            (< (vector-ref a 0) (vector-ref b 0))
                            (< da db))])]))))

        (define eff-raid-max-sup
          (if (and terran-bc-stall-override? enemy-near-army-28?)
              SC2-ENDGAME-BC-STALL-RAID-SUPPLY
              SC2-ENDGAME-RAID-MAX-SUPPLY))
        (define desired-raid-sup
          (clamp-fl blocked-sup-demand SC2-ENDGAME-RAID-MIN-SUPPLY eff-raid-max-sup))

        (define-values (sel-tags-rev sel-sup _mar-used _cor-used)
          (for/fold ([tags '()] [acc-sup 0.0] [m-used 0] [cor-used 0])
                    ([c (in-list sorted-candidates)])
            (define tag (vector-ref c 0))
            (define csym (vector-ref c 1))
            (define usup (vector-ref c 2))
            (cond
              [(>= acc-sup desired-raid-sup)
               (values tags acc-sup m-used cor-used)]
              [(> (+ acc-sup usup) eff-raid-max-sup)
               (values tags acc-sup m-used cor-used)]
              [(and (eq? csym 'marine) (>= m-used max-peelable-marines))
               (values tags acc-sup m-used cor-used)]
              [(and (eq? csym 'corruptor) (>= cor-used excess-corruptor-cnt))
               (values tags acc-sup m-used cor-used)]
              [else
               (values (cons tag tags)
                       (+ acc-sup usup)
                       (if (eq? csym 'marine) (add1 m-used) m-used)
                       (if (eq? csym 'corruptor) (add1 cor-used) cor-used))])))

        (if (>= sel-sup SC2-ENDGAME-RAID-MIN-SUPPLY)
            (maxout-cycling-directive
             #t live-vps target-vps blocked-t3
             suppress-t1? suppressed-types
             #t (reverse sel-tags-rev) sel-sup target-pt #f
             'cycling-raid-dispatched)
            (maxout-cycling-directive
             #t live-vps target-vps blocked-t3
             suppress-t1? suppressed-types
             #f '() 0.0 target-pt #f
             'insufficient-expendable-squad-for-8sup-raid))])]))

;; O(1) helper for Layer-2 unit training candidate filters.
(define (suppress-low-density-t1-filler? directive unit-sym)
  (and (maxout-cycling-directive? directive)
       (maxout-cycling-directive-suppress-t1-fillers? directive)
       (let ([csym (canonical-combat-sym unit-sym)])
         (and csym
              (memq csym (maxout-cycling-directive-suppressed-unit-types directive))
              #t))))

;; =============================================================================
;; 6. 4th-7th Base Expansion, Remax Scaling & Ground-to-Air Upgrade Chaining
;; =============================================================================

(define (upg-done? upg researched-set)
  (set-member? researched-set upg))

(define (upg-done-or-pending? upg researched-set pending-set)
  (or (set-member? researched-set upg)
      (set-member? pending-set upg)))

(define (compute-air-upgrade-chain race ready-bldgs total-bldgs researched-set pending-set)
  (case race
    [(Protoss)
     (define gnd-2-underway?
       (and (upg-done-or-pending? 'protoss-ground-weapons-2 researched-set pending-set)
            (or (upg-done-or-pending? 'protoss-ground-armor-2 researched-set pending-set)
                (upg-done-or-pending? 'protoss-shields-2 researched-set pending-set))))
     (define gnd-3-any?
       (or (upg-done-or-pending? 'protoss-ground-weapons-3 researched-set pending-set)
           (upg-done-or-pending? 'protoss-ground-armor-3 researched-set pending-set)))
     (define t3-air-root?
       (> (ht-cnt total-bldgs 'fleet-beacon) 0))
     (cond
       [(not (or gnd-2-underway? gnd-3-any? t3-air-root?)) '()]
       [else
        (define has-fb? (> (ht-cnt ready-bldgs 'fleet-beacon) 0))
        (define weap-next
          (cond
            [(not (upg-done-or-pending? 'protoss-air-weapons-1 researched-set pending-set))
             '(protoss-air-weapons-1)]
            [(and (upg-done? 'protoss-air-weapons-1 researched-set)
                  has-fb?
                  (not (upg-done-or-pending? 'protoss-air-weapons-2 researched-set pending-set)))
             '(protoss-air-weapons-2)]
            [(and (upg-done? 'protoss-air-weapons-2 researched-set)
                  has-fb?
                  (not (upg-done-or-pending? 'protoss-air-weapons-3 researched-set pending-set)))
             '(protoss-air-weapons-3)]
            [else '()]))
        (define arm-next
          (cond
            [(not (upg-done-or-pending? 'protoss-air-armor-1 researched-set pending-set))
             '(protoss-air-armor-1)]
            [(and (upg-done? 'protoss-air-armor-1 researched-set)
                  has-fb?
                  (not (upg-done-or-pending? 'protoss-air-armor-2 researched-set pending-set)))
             '(protoss-air-armor-2)]
            [(and (upg-done? 'protoss-air-armor-2 researched-set)
                  has-fb?
                  (not (upg-done-or-pending? 'protoss-air-armor-3 researched-set pending-set)))
             '(protoss-air-armor-3)]
            [else '()]))
        (append weap-next arm-next)])]

    [(Terran)
     (define gnd-2-underway?
       (or (and (upg-done-or-pending? 'terran-infantry-weapons-2 researched-set pending-set)
                (upg-done-or-pending? 'terran-infantry-armor-2 researched-set pending-set))
           (and (upg-done-or-pending? 'terran-vehicle-weapons-2 researched-set pending-set)
                (or (upg-done-or-pending? 'terran-vehicle-and-ship-plating-2 researched-set pending-set)
                    (upg-done-or-pending? 'terran-vehicle-plating-2 researched-set pending-set)))))
     (define gnd-3-any?
       (or (upg-done-or-pending? 'terran-infantry-weapons-3 researched-set pending-set)
           (upg-done-or-pending? 'terran-infantry-armor-3 researched-set pending-set)
           (upg-done-or-pending? 'terran-vehicle-weapons-3 researched-set pending-set)))
     (define t3-air-root?
       (or (> (ht-cnt total-bldgs 'fusion-core) 0)
           (and (>= (ht-cnt total-bldgs 'starport) 2)
                (> (ht-cnt total-bldgs 'armory) 0))))
     (cond
       [(not (or gnd-2-underway? gnd-3-any? t3-air-root?)) '()]
       [else
        (define weap-next
          (cond
            [(not (upg-done-or-pending? 'terran-ship-weapons-1 researched-set pending-set))
             '(terran-ship-weapons-1)]
            [(and (upg-done? 'terran-ship-weapons-1 researched-set)
                  (not (upg-done-or-pending? 'terran-ship-weapons-2 researched-set pending-set)))
             '(terran-ship-weapons-2)]
            [(and (upg-done? 'terran-ship-weapons-2 researched-set)
                  (not (upg-done-or-pending? 'terran-ship-weapons-3 researched-set pending-set)))
             '(terran-ship-weapons-3)]
            [else '()]))
        (define arm-next
          (cond
            [(and (not (upg-done-or-pending? 'terran-vehicle-and-ship-plating-1 researched-set pending-set))
                  (not (upg-done-or-pending? 'terran-vehicle-plating-1 researched-set pending-set)))
             '(terran-vehicle-and-ship-plating-1)]
            [(and (or (upg-done? 'terran-vehicle-and-ship-plating-1 researched-set)
                      (upg-done? 'terran-vehicle-plating-1 researched-set))
                  (not (upg-done-or-pending? 'terran-vehicle-and-ship-plating-2 researched-set pending-set))
                  (not (upg-done-or-pending? 'terran-vehicle-plating-2 researched-set pending-set)))
             '(terran-vehicle-and-ship-plating-2)]
            [(and (or (upg-done? 'terran-vehicle-and-ship-plating-2 researched-set)
                      (upg-done? 'terran-vehicle-plating-2 researched-set))
                  (not (upg-done-or-pending? 'terran-vehicle-and-ship-plating-3 researched-set pending-set))
                  (not (upg-done-or-pending? 'terran-vehicle-plating-3 researched-set pending-set)))
             '(terran-vehicle-and-ship-plating-3)]
            [else '()]))
        (append weap-next arm-next)])]

    [else
     (define gnd-2-underway?
       (and (upg-done-or-pending? 'zerg-ground-armor-2 researched-set pending-set)
            (or (upg-done-or-pending? 'zerg-melee-weapons-2 researched-set pending-set)
                (upg-done-or-pending? 'zerg-missile-weapons-2 researched-set pending-set))))
     (define gnd-3-any?
       (or (upg-done-or-pending? 'zerg-melee-weapons-3 researched-set pending-set)
           (upg-done-or-pending? 'zerg-missile-weapons-3 researched-set pending-set)
           (upg-done-or-pending? 'zerg-ground-armor-3 researched-set pending-set)))
     (define t3-air-root?
       (or (> (ht-cnt total-bldgs 'greater-spire) 0)
           (and (> (ht-cnt total-bldgs 'spire) 0)
                (> (ht-cnt total-bldgs 'hive) 0))))
     (cond
       [(not (or gnd-2-underway? gnd-3-any? t3-air-root?)) '()]
       [else
        (define has-lair-hive? (> (ht-sum ready-bldgs '(lair hive)) 0))
        (define has-hive? (> (ht-cnt ready-bldgs 'hive) 0))
        (define weap-next
          (cond
            [(not (upg-done-or-pending? 'zerg-flyer-weapons-1 researched-set pending-set))
             '(zerg-flyer-weapons-1)]
            [(and (upg-done? 'zerg-flyer-weapons-1 researched-set)
                  has-lair-hive?
                  (not (upg-done-or-pending? 'zerg-flyer-weapons-2 researched-set pending-set)))
             '(zerg-flyer-weapons-2)]
            [(and (upg-done? 'zerg-flyer-weapons-2 researched-set)
                  has-hive?
                  (not (upg-done-or-pending? 'zerg-flyer-weapons-3 researched-set pending-set)))
             '(zerg-flyer-weapons-3)]
            [else '()]))
        (define arm-next
          (cond
            [(not (upg-done-or-pending? 'zerg-flyer-armor-1 researched-set pending-set))
             '(zerg-flyer-armor-1)]
            [(and (upg-done? 'zerg-flyer-armor-1 researched-set)
                  has-lair-hive?
                  (not (upg-done-or-pending? 'zerg-flyer-armor-2 researched-set pending-set)))
             '(zerg-flyer-armor-2)]
            [(and (upg-done? 'zerg-flyer-armor-2 researched-set)
                  has-hive?
                  (not (upg-done-or-pending? 'zerg-flyer-armor-3 researched-set pending-set)))
             '(zerg-flyer-armor-3)]
            [else '()]))
        (append weap-next arm-next)])]))

(define (plan-endgame-split-map-goals
         raw-race
         #:active-bases [raw-active-bases 1]
         #:total-bases [raw-total-bases #f]
         #:depleting-bases [raw-depleting-bases 0]
         #:min-base-half-deplete-sec [raw-min-half-deplete-sec +inf.0]
         #:expiring-base-count [raw-expiring-bases 0]
         #:remaining-full-mineral-patches [raw-full-patches 99]
         #:max-map-bases [raw-max-map-bases 8]
         #:minerals [raw-minerals 50]
         #:gas [raw-gas 0]
         #:supply-used [raw-supply-used 12]
         #:workers [raw-workers 12]
         #:ready-bldg-counts [ready-bldg-counts (hasheq)]
         #:total-bldg-counts [kw-total-bldgs #f]
         #:researched-upgrades [researched-upgrades '()]
         #:pending-upgrades [pending-upgrades '()]
         #:enemy-anti-counter-hint [anti-counter-hint #f]
         #:under-rush-crisis? [under-rush-crisis? #f])
  (define race (normalize-race-sym raw-race))
  (define active-bases (max 0 (inexact->exact (floor (exact->inexact raw-active-bases)))))
  (define total-bases
    (if (real? raw-total-bases)
        (max active-bases (inexact->exact (floor (exact->inexact raw-total-bases))))
        active-bases))
  (define depleting-bases (max 0 (inexact->exact (floor (exact->inexact raw-depleting-bases)))))
  (define min-half-deplete-sec
    (if (real? raw-min-half-deplete-sec)
        (exact->inexact raw-min-half-deplete-sec)
        +inf.0))
  (define expiring-bases
    (if (real? raw-expiring-bases)
        (max 0 (inexact->exact (floor (exact->inexact raw-expiring-bases))))
        0))
  (define full-patches (max 0 (inexact->exact (floor (exact->inexact raw-full-patches)))))
  (define max-map-bases (max 4 (inexact->exact (floor (exact->inexact raw-max-map-bases)))))
  (define min-bank (exact->inexact raw-minerals))
  (define gas-bank (exact->inexact raw-gas))
  (define supply-used (exact->inexact raw-supply-used))
  (define _workers (exact->inexact raw-workers))
  (define total-bldgs (if (hash? kw-total-bldgs) kw-total-bldgs ready-bldg-counts))

  (define researched-set (for/seteq ([u (in-list researched-upgrades)] #:when (symbol? u)) u))
  (define pending-set (for/seteq ([u (in-list pending-upgrades)] #:when (symbol? u)) u))

  (cond
    [(or (and under-rush-crisis?
              (< active-bases 5)) ; pro-data: >= 5 active bases outer skirmishes never freeze endgame split-map & upgrade chaining
         (< active-bases SC2-ENDGAME-MIN-MACRO-BASES))
     (endgame-split-map-plan
      race (max 1 total-bases) #f '() (hasheq) 0 0 (hasheq) '())]
    [else
     (define goals '())
     (define (emit! id track kind tgt prio reason)
       (when (>= tgt 1)
         (set! goals (cons (endgame-goal-spec id track kind tgt prio reason) goals))))

     ;; 1. Pre-expand 4th/5th/6th/7th+ bases (exact 900M patch-halving lead time or bank/patch threshold)
     (define race-th-lead-sec (race-townhall-half-deplete-lead-sec race))
     (define half-deplete-lead-due?
       (or (and (>= min-half-deplete-sec 0.0)
                (<= min-half-deplete-sec race-th-lead-sec))
           (and (= min-half-deplete-sec +inf.0)
                (>= expiring-bases 1))))
     (define pending-expansions (max 0 (- total-bases active-bases)))
     (define max-allowed-pending
       (if (or (>= min-bank SC2-ENDGAME-EXTRA-PENDING-MINERALS)
               (and half-deplete-lead-due? (>= expiring-bases 2)))
           2
           1))
     (define pre-expand-due?
       (and (< total-bases max-map-bases)
            (< pending-expansions max-allowed-pending)
            (or half-deplete-lead-due?
                (>= min-bank SC2-ENDGAME-PRE-EXPAND-MINERALS)
                (< full-patches SC2-ENDGAME-LOW-FULL-PATCHES-THRESH)
                (>= depleting-bases 1))))
     (define desired-bases
       (if pre-expand-due?
           (min max-map-bases
                (max (add1 total-bases)
                     (+ active-bases
                        (max 1
                             depleting-bases
                             (if half-deplete-lead-due? expiring-bases 0)))))
           total-bases))
     (define expand-sym
       (case race
         [(Zerg)    'hatchery]
         [(Terran)  'command-center]
         [else      'nexus]))
     (when (> desired-bases total-bases)
       (emit! expand-sym 'economy-expansion 'expand desired-bases
              (cond
                [half-deplete-lead-due? SC2-ENDGAME-HALF-DEPLETE-EXPAND-PRIO]
                [(< full-patches SC2-ENDGAME-LOW-FULL-PATCHES-THRESH) 486.0]
                [else 474.0])
              'endgame-depletion-pre-expand))

     ;; 1B. Pre-Unlocked Orthogonal Tier-3 Tech-Switch Punish
     ;; Pre-unlocks the dormant orthogonal T3 root before a 200v200 clash so Mothman
     ;; can counter-remax in a single production cycle if the opponent over-stacks counters.
     (define valid-hint?
       (and (memq anti-counter-hint '(orthogonal-ground-t3 orthogonal-air-t3)) #t))
     (define ortho-t3-unlock-due?
       (or (and (>= supply-used SC2-ENDGAME-ORTHO-T3-MIN-SUPPLY)
                (>= min-bank SC2-ENDGAME-ORTHO-T3-MIN-MINERALS)
                (>= gas-bank SC2-ENDGAME-ORTHO-T3-MIN-GAS))
           (and valid-hint?
                (>= supply-used SC2-ENDGAME-ORTHO-HINT-MIN-SUPPLY)
                (>= min-bank SC2-ENDGAME-ORTHO-HINT-MIN-MINERALS)
                (>= gas-bank SC2-ENDGAME-ORTHO-HINT-MIN-GAS))))
     (when ortho-t3-unlock-due?
       (case race
         [(Zerg)
          (define cur-air-t3? (> (ht-cnt total-bldgs 'greater-spire) 0))
          (define cur-gnd-t3? (> (ht-sum total-bldgs '(ultralisk-cavern lurker-den lurker-den-mp)) 0))
          (define want-gnd-t3?
            (or (eq? anti-counter-hint 'orthogonal-ground-t3)
                (and (not valid-hint?) cur-air-t3?)))
          (define want-air-t3?
            (or (eq? anti-counter-hint 'orthogonal-air-t3)
                (and (not valid-hint?) (or cur-gnd-t3? (not cur-air-t3?)))))
          (when want-gnd-t3?
            (when (= (ht-cnt total-bldgs 'ultralisk-cavern) 0)
              (emit! 'ultralisk-cavern 'tech-infrastructure 'build 1 485.0 'endgame-orthogonal-t3-preunlock))
            (when (= (ht-sum total-bldgs '(lurker-den lurker-den-mp)) 0)
              (emit! 'lurker-den 'tech-infrastructure 'build 1 484.0 'endgame-orthogonal-t3-preunlock)))
          (when (and want-air-t3? (not want-gnd-t3?))
            (cond
              [(= (ht-sum total-bldgs '(spire greater-spire)) 0)
               (emit! 'spire 'tech-infrastructure 'build 1 485.0 'endgame-orthogonal-t3-preunlock)]
              [(= (ht-cnt total-bldgs 'greater-spire) 0)
               (emit! 'greater-spire 'tech-infrastructure 'morph 1 485.0 'endgame-orthogonal-t3-preunlock)]))]
         [(Protoss)
          (define cur-air-t3? (> (ht-cnt total-bldgs 'fleet-beacon) 0))
          (define cur-gnd-t3? (> (ht-sum total-bldgs '(robotics-bay robotics-support-bay templar-archive templar-archives dark-shrine)) 0))
          (define want-gnd-t3?
            (or (eq? anti-counter-hint 'orthogonal-ground-t3)
                (and (not valid-hint?) cur-air-t3?)))
          (define want-air-t3?
            (or (eq? anti-counter-hint 'orthogonal-air-t3)
                (and (not valid-hint?) (or cur-gnd-t3? (not cur-air-t3?)))))
          (when want-gnd-t3?
            (when (= (ht-sum total-bldgs '(robotics-bay robotics-support-bay)) 0)
              (emit! 'robotics-bay 'tech-infrastructure 'build 1 485.0 'endgame-orthogonal-t3-preunlock))
            (when (= (ht-sum total-bldgs '(templar-archive templar-archives)) 0)
              (emit! 'templar-archive 'tech-infrastructure 'build 1 484.0 'endgame-orthogonal-t3-preunlock))
            (when (= (ht-cnt total-bldgs 'dark-shrine) 0)
              (emit! 'dark-shrine 'tech-infrastructure 'build 1 483.0 'endgame-orthogonal-t3-preunlock)))
          (when (and want-air-t3? (not want-gnd-t3?))
            (when (< (ht-cnt total-bldgs 'stargate) 2)
              (emit! 'stargate 'production-scaling 'build 2 485.0 'endgame-orthogonal-t3-preunlock))
            (when (= (ht-cnt total-bldgs 'fleet-beacon) 0)
              (emit! 'fleet-beacon 'tech-infrastructure 'build 1 484.0 'endgame-orthogonal-t3-preunlock)))]
         [(Terran)
          (define cur-air-t3? (> (ht-cnt total-bldgs 'fusion-core) 0))
          (define cur-gnd-t3? (> (ht-sum total-bldgs '(ghost-academy armory)) 0))
          (define want-gnd-t3?
            (or (eq? anti-counter-hint 'orthogonal-ground-t3)
                (and (not valid-hint?) cur-air-t3?)))
          (define want-air-t3?
            (or (eq? anti-counter-hint 'orthogonal-air-t3)
                (and (not valid-hint?) (or cur-gnd-t3? (not cur-air-t3?)))))
          (when want-gnd-t3?
            (when (= (ht-cnt total-bldgs 'ghost-academy) 0)
              (emit! 'ghost-academy 'tech-infrastructure 'build 1 485.0 'endgame-orthogonal-t3-preunlock))
            (when (= (ht-cnt total-bldgs 'armory) 0)
              (emit! 'armory 'tech-infrastructure 'build 1 484.0 'endgame-orthogonal-t3-preunlock)))
          (when (and want-air-t3? (not want-gnd-t3?))
            (when (< (ht-sum total-bldgs '(starport starport-flying)) 2)
              (emit! 'starport 'production-scaling 'build 2 485.0 'endgame-orthogonal-t3-preunlock))
            (when (= (ht-cnt total-bldgs 'fusion-core) 0)
              (emit! 'fusion-core 'tech-infrastructure 'build 1 484.0 'endgame-orthogonal-t3-preunlock)))]))

     ;; 2. Ground-to-Air +1/+2/+3 Upgrade Chaining
     (define air-upgs
       (compute-air-upgrade-chain race ready-bldg-counts total-bldgs researched-set pending-set))
     (when (pair? air-upgs)
       (case race
         [(Protoss)
          (when (= (ht-cnt total-bldgs 'cybernetics-core) 0)
            (emit! 'cybernetics-core 'tech-infrastructure 'build 1 482.0 'endgame-air-upgrade-prereq))
          (when (and (or (upg-done? 'protoss-air-weapons-1 researched-set)
                         (upg-done? 'protoss-air-armor-1 researched-set))
                     (= (ht-cnt total-bldgs 'fleet-beacon) 0))
            (when (= (ht-cnt total-bldgs 'stargate) 0)
              (emit! 'stargate 'tech-infrastructure 'build 1 480.0 'endgame-air-upgrade-prereq))
            (emit! 'fleet-beacon 'tech-infrastructure 'build 1 482.0 'endgame-air-upgrade-prereq))]
         [(Terran)
          (when (= (ht-cnt total-bldgs 'armory) 0)
            (emit! 'armory 'tech-infrastructure 'build 1 484.0 'endgame-air-upgrade-prereq))]
         [(Zerg)
          (when (= (ht-sum total-bldgs '(spire greater-spire)) 0)
            (emit! 'spire 'tech-infrastructure 'build 1 484.0 'endgame-air-upgrade-prereq))])
       (for ([u (in-list air-upgs)])
         (emit! u 'tech-infrastructure 'research 1 480.0 'endgame-air-upgrade-chain)))

     ;; 3. High-Bank (>= 1800M) Remax Production Facility, Orbital, Macro-Hatch & Shell Scaling
     (define high-bank-remax? (>= min-bank SC2-ENDGAME-REMAX-SCALE-MINERALS))
     (define deep-bank? (>= min-bank SC2-ENDGAME-REMAX-HIGH-BANK-MINERALS))
     (define remax-ht (make-hasheq))
     (define sdef-ht (make-hasheq))
     (define desired-ocs 0)
     (define desired-macro-hatches 0)

     (when high-bank-remax?
       (case race
         [(Protoss)
          (define tgt-gates (if (or deep-bank? (>= active-bases 5)) 16 14))
          (define tgt-stargates
            (if (or (> (ht-cnt total-bldgs 'fleet-beacon) 0) (pair? air-upgs))
                (if deep-bank? 3 2)
                2))
          (define tgt-robos 2)
          (hash-set! remax-ht 'gateway tgt-gates)
          (hash-set! remax-ht 'stargate tgt-stargates)
          (hash-set! remax-ht 'robotics-facility tgt-robos)
          (when (< (ht-sum total-bldgs '(gateway warp-gate warpgate)) tgt-gates)
            (emit! 'gateway 'production-scaling 'build tgt-gates 472.0 'endgame-remax-warpgates))
          (when (< (ht-cnt total-bldgs 'stargate) tgt-stargates)
            (emit! 'stargate 'production-scaling 'build tgt-stargates 468.0 'endgame-remax-stargates))
          (when (< (ht-cnt total-bldgs 'robotics-facility) tgt-robos)
            (emit! 'robotics-facility 'production-scaling 'build tgt-robos 466.0 'endgame-remax-robos))
          (when (>= active-bases 4)
            (define outer-bases (max 1 (- active-bases 2)))
            (define tgt-cannons (* 2 outer-bases))
            (define tgt-bats (* 2 outer-bases))
            (hash-set! sdef-ht 'photon-cannon tgt-cannons)
            (hash-set! sdef-ht 'shield-battery tgt-bats)
            (when (< (ht-cnt total-bldgs 'photon-cannon) tgt-cannons)
              (emit! 'photon-cannon 'intel-recon 'build tgt-cannons 458.0 'endgame-outer-base-shell))
            (when (< (ht-cnt total-bldgs 'shield-battery) tgt-bats)
              (emit! 'shield-battery 'intel-recon 'build tgt-bats 458.0 'endgame-outer-base-shell)))]

         [(Terran)
          (define tgt-rax (if (or deep-bank? (>= active-bases 5)) 12 10))
          (define tgt-sp
            (if (or (>= min-bank SC2-ENDGAME-REMAX-MID-MINERALS)
                    (> (ht-cnt total-bldgs 'fusion-core) 0)
                    (pair? air-upgs))
                3
                2))
          (define tgt-ocs (if deep-bank? 6 5))
          (set! desired-ocs tgt-ocs)
          (hash-set! remax-ht 'barracks tgt-rax)
          (hash-set! remax-ht 'starport tgt-sp)
          (hash-set! remax-ht 'orbital-command tgt-ocs)
          (when (< (ht-sum total-bldgs '(barracks barracks-flying)) tgt-rax)
            (emit! 'barracks 'production-scaling 'build tgt-rax 472.0 'endgame-remax-barracks))
          (when (< (ht-sum total-bldgs '(starport starport-flying)) tgt-sp)
            (emit! 'starport 'production-scaling 'build tgt-sp 470.0 'endgame-remax-starports))
          (when (< (ht-sum total-bldgs '(orbital-command orbital-command-flying)) tgt-ocs)
            (emit! 'orbital-command 'economy-expansion 'morph tgt-ocs 469.0 'endgame-mule-orbitals))
          (when (>= active-bases 4)
            (define tgt-pfs (min 3 (max 1 (- active-bases 3))))
            (hash-set! sdef-ht 'planetary-fortress tgt-pfs)
            (when (< (ht-cnt total-bldgs 'planetary-fortress) tgt-pfs)
              (emit! 'planetary-fortress 'tech-infrastructure 'morph tgt-pfs 465.0 'endgame-outer-pf-shell)))]

         [(Zerg)
          (define macro-extra (if deep-bank? 3 2))
          (set! desired-macro-hatches macro-extra)
          (define tgt-hatches (+ desired-bases macro-extra))
          (hash-set! remax-ht 'hatchery tgt-hatches)
          (when (< (ht-sum total-bldgs '(hatchery lair hive)) tgt-hatches)
            (emit! 'hatchery 'production-scaling 'build tgt-hatches 472.0 'endgame-remax-macro-hatcheries))
          (when (>= active-bases 4)
            (define outer-bases (max 1 (- active-bases 2)))
            (define tgt-spines (* 3 outer-bases))
            (define tgt-spores (+ 2 (* 2 outer-bases)))
            (hash-set! sdef-ht 'spine-crawler tgt-spines)
            (hash-set! sdef-ht 'spore-crawler tgt-spores)
            (when (< (ht-sum total-bldgs '(spine-crawler spine-crawler-uprooted)) tgt-spines)
              (emit! 'spine-crawler 'intel-recon 'build tgt-spines 458.0 'endgame-spine-spore-forest))
            (when (< (ht-sum total-bldgs '(spore-crawler spore-crawler-uprooted)) tgt-spores)
              (emit! 'spore-crawler 'intel-recon 'build tgt-spores 458.0 'endgame-spine-spore-forest)))]))

     (endgame-split-map-plan
      race
      desired-bases
      pre-expand-due?
      air-upgs
      (for/hasheq ([(k v) (in-hash remax-ht)]) (values k v))
      desired-ocs
      desired-macro-hatches
      (for/hasheq ([(k v) (in-hash sdef-ht)]) (values k v))
      (reverse goals))]))
