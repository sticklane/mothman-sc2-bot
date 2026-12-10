#lang racket/base

;; =============================================================================
;; Stage 4 Controller: Continuous Physics Counter-Comp & Defense Solver
;; (`lib/macro/counter-comp-solver.rkt`)
;;
;; Replaces matchup boolean ladders with continuous combat-exchange physics:
;;   1. Unifies live `frame-perception` + fog-retained `owm-calibrated-unit-counts`
;;      + unaccounted-resource clade priors into believed enemy distribution E.
;;   2. Scores candidate race units by `(D_out * EHP_eff) / C_eff` using exact
;;      LotV weapon DPS (`compute-exact-weapon-dps-vs-target`), AoE clump packing,
;;      range/kiting advantage, spell capabilities, and Lagrangian resource/supply
;;      shadow prices (`endgame-supply-cycling.rkt`).
;;   3. Advances `bo-handoff-spec-tech-chain`, unlocks high-weight counter tech,
;;      trains/morphs batched deficit combat units, sizes detectors & per-base
;;      static defense, and schedules high-ROI / handoff upgrades.
;; =============================================================================

(require racket/list
         racket/math
         "../../builds/schema.rkt"
         "../sc2-game-constants.rkt"
         "../sc2-combat-eval.rkt"
         "../perception/frame-perception.rkt"
         "../opponent-world-model.rkt"
         "../plan/pro-curves.rkt"
         "../plan/endgame-supply-cycling.rkt"
         "../neural/goal-cortex.rkt"
         "macro-types.rkt"
         "tech-dag.rkt"
         "resource-ledger.rkt"
         (only-in "bo-executor.rkt" fp-home-threat-values fp-inner-home-threat-values)
         "worker-and-expand-governor.rkt"
         (only-in "infra-scaler.rkt"
                  plan-terran-addons!
                  detect-early-tvp-3gate-chargelot-rush?))

(provide (struct-out counter-comp-outcome)
         build-believed-enemy-distribution
         compute-funding-wait-horizon
         compute-active-spatial-fronts
         compute-mobile-detector-role-cap
         compute-marginal-detector-net-value
         compute-terran-aa-parity-metrics
         score-candidate-combat-units
         score-candidate-upgrades
         compute-target-comp-mix
         compute-cloak-threat-posterior
         reset-detector-cooldown-state!
         ally-mobile-flyer-aa-supply
         suspect-terran-corner-float?
         idle-core-tech-unit-min-headroom
         detect-early-tvp-3gate-chargelot-rush?
         ALL-SOLVER-UPGRADES
         run-counter-comp-solver!)

(define CC-UNACCOUNTED-PRIOR-MIN-VAL  300.0) ; physics: >= 300 unaccounted M+1.5G seeds hidden-clade prior
(define CC-PRIOR-BLEND-PIVOT-VAL      600.0) ; governor-param: V_E / (V_E + 600) prior-to-observed blend
(define CC-SWITCH-AMORTIZE-BATCH      6.0)   ; physics: amortize unbuilt tech structure cost over 6-unit batch
(define CC-TOP-K-COMP-UNITS           5)     ; governor-param: top-5 positive units form active composition mix
(define CC-SOFTMAX-TEMP               0.38)  ; governor-param: normalized softmax temperature for comp weights
(define CC-CASTER-MAX-WEIGHT          0.26)  ; physics: cap pure support/spellcaster weight so core army holds front
(define CC-WIDOW-MINE-MAX-WEIGHT      0.15)  ; physics: <= 0.15 max composition share for support Widow Mines
(define CC-BANELING-MIXED-MAX-WEIGHT  0.18)  ; governor-param: <= 0.18 max Baneling share when enemy is < 50% Light ground
(define CC-BANELING-ARMORED-MAX-WEIGHT 0.04) ; governor-param: <= 0.04 max Baneling share when enemy is >= 55% Armored ground
(define CC-COUNTER-TECH-WEIGHT-MIN    0.14)  ; governor-param: >= 0.14 comp share justifies unlocking tech prereq
(define CC-T3-TECH-MIN-WORKERS        52)    ; pro-data: >= 52 workers on >= 3 bases unlocks T3 unit tech
(define CC-DETECTOR-CLOAK-LO          0.45)  ; governor-param: >= 0.45 cloak risk promotes detector priority tier
(define CC-DETECTOR-URGENT-THRESH     0.75)  ; governor-param: >= 0.75 cloak risk promotes urgent detector/static-AA
(define CC-DETECTOR-REBUILD-CD-FRAMES 1008)  ; governor-param: 45.0s (1008f @ 22.4fps) detector rebuild cooldown
(define CC-PRISM-REBUILD-CD-FRAMES    1344)  ; governor-param: 60.0s (1344f @ 22.4fps) Warp Prism loss rebuild cooldown
(define CC-STATIC-AA-CLOAK-THRESH     0.65)  ; governor-param: >= 0.65 cloak risk adds 1 Turret/Cannon/Spore per base
(define CC-STEP6-MIN-RESERVE-GAS      150)   ; physics: >= 150G surplus triggers Step-6 mineral headroom reservation
(define CC-STEP6-MIN-RESERVE-SEC      12.0)  ; governor-param: <= 12.0s mineral headroom save horizon
(define CC-UPGRADE-MIN-COMP-SHARE     0.14)  ; governor-param: >= 0.14 unit comp weight enables matching upgrades
(define CC-GOAL-TECH-UNLOCK-FLOOR     0.42)  ; governor-param: >= 0.42 neural tech activation unlocks T2 tech
(define CC-GOAL-UPG-CORE-FLOOR        0.62)  ; governor-param: >= 0.62 neural upgrade activation promotes upgrades to T1-core
(define CC-GOAL-UPG-SCHED-FLOOR       0.38)  ; governor-param: >= 0.38 neural upgrade activation schedules upgrades
(define CC-GOAL-UPG-RESERVE-FLOOR     0.52)  ; governor-param: >= 0.52 neural upgrade activation reserves gas-gated upgrades
(define CC-GOAL-INFRA-SCALE-FLOOR     0.45)  ; governor-param: >= 0.45 neural infra activation runs pre-filler facility scaling
(define CC-FUND-HORIZON-MIN-SEC       8.0)   ; physics: 8.0s funding discount horizon under acute home/midmap threat
(define CC-FUND-HORIZON-MAX-SEC       32.0)  ; physics: 32.0s funding discount horizon in peaceful macro states
(define CC-FUND-RES-DISCOUNT-FLOOR    0.3679); physics: exp(-1.0) e-folding horizon floor for Step-6 resource escrow
(define CC-DET-BASE-EXPOSURE-VAL      220.0) ; physics: baseline army/mineral-line exposure to undetected stealth
(define CC-DET-ARMY-EXPOSURE-SPAN     480.0) ; physics: max additional army+base value exposed to stealth per front
(define CC-DET-EXPOSURE-PIVOT-VAL     2800.0); physics: 2800 army+base value saturation scale for stealth exposure
(define CC-PRISM-BASE-RAID-VAL        290.0) ; physics: baseline Warp Prism mobile warp-in + Immortal/HT drop utility
(define CC-SPLASH-CLUMP-MIN-BODIES    4.0)   ; physics: > 4 clumped enemy ground bodies activates first-splash synergy
(define CC-ECON-LEAD-NET-WORKERS      6)     ; pro-data: >= 6 net enemy workers killed marks economic lead
(define CC-ECON-LEAD-NET-RES-DIFF     500.0) ; physics: > 500 net resources lost advantage confirms economic lead
(define CC-ATTRITION-BLEED-LOST-VAL   750.0) ; physics: >= 750 own resources lost in rolling 60s marks heavy bleed
(define CC-ATTRITION-BLEED-MAX-RATIO  0.55)  ; governor-param: < 0.55x rolling-60s trade ratio triggers equalizer pivot
(define CC-WORKER-LOSS-RECOVERY-MIN   6)     ; physics: >= 6 own workers lost boosts worker replacement priority
(define CC-ANTI-TURTLE-BC-MIN-SHARE   0.18)  ; governor-param: >= 0.18 Battlecruiser share pinned against Top-K eviction vs turtle
(define CC-ANTI-TURTLE-LIB-MIN-SHARE  0.12)  ; governor-param: >= 0.12 Liberator share pinned against Top-K eviction vs turtle
(define CC-ANTI-ZEALOT-SCREEN-MIN-SH  0.25)  ; governor-param: >= 0.25 WidowMine + Hellbat screen share vs >= 0.45 Chargelots
(define CC-HIGH-BANK-CAPITAL-GAS-MIN  400)   ; physics: >= 400G Vespene reserve unlocks >100G siege-breaker/capital bank flush
(define CC-SIEGE-BREAKER-CAPITAL-SYMS
  '(battlecruiser thor liberator brood-lord carrier tempest colossus))

;; Per-engine-state detector/transport loss cooldown & stalemate trackers
(define *detector-loss-cooldown-table* (make-weak-hasheq))
(define *prism-loss-cooldown-table* (make-weak-hasheq))
(define *zero-enemy-struct-since-table* (make-weak-hasheq))

(define (reset-detector-cooldown-state! key)
  (when key
    (hash-remove! *detector-loss-cooldown-table* key)
    (hash-remove! *prism-loss-cooldown-table* key)
    (hash-remove! *zero-enemy-struct-since-table* key)))

(struct counter-comp-outcome
  (comp-mix             ;; Immutable-HashTable: Symbol -> Flonum
   cloak-risk           ;; Flonum in [0.0, 1.0]
   promoted-tech        ;; (Listof Symbol)
   scheduled-upgrades   ;; (Listof Symbol)
   desired-addons)      ;; Immutable-HashTable: Symbol -> Exact-Nonnegative-Integer
  #:transparent)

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

(define (clamp-fl v lo hi)
  (max lo (min hi (exact->inexact v))))

;; W50-P1-5 (#5186020/#5185987): Archon merges 2 existing Templars at 0M / 0G / 0 supply delta
;; even when live SC2 UnitTypeData reports Archon's composite 175M/275G/4-supply value.
(define (step-cmd-min-cost sym node)
  (if (eq? sym 'archon) 0 (sc2-tech-node-min-cost node)))

(define (step-cmd-gas-cost sym node)
  (if (eq? sym 'archon) 0 (sc2-tech-node-gas-cost node)))

(define (step-cmd-supply-cost sym node)
  (if (eq? sym 'archon) 0 (sc2-tech-node-supply-cost node)))

(define (resolve-owm-summary owm)
  (cond
    [(opponent-world-summary? owm) owm]
    [(opponent-world-model? owm) (opponent-world-model-last-summary owm)]
    [else #f]))

(define WEAPONLESS-SUPPORT-FLYER-SYMS
  (hasheq 'observer #t 'observer-siege-mode #t
          'overseer #t 'overseer-siege-mode #t 'overseer-cocoon #t
          'overlord #t 'overlord-transport #t 'dropperlord #t
          'overlord-cocoon #t 'transport-overlord-cocoon #t
          'warp-prism #t 'warp-prism-phasing #t
          'medivac #t 'raven #t))

(define EXCLUDED-ENEMY-DIST-SYMS
  (hasheq 'scv #t 'probe #t 'drone #t 'drone-burrowed #t 'mule #t
          'larva #t 'egg #t 'cocoon #t 'overlord #t 'overlord-cocoon #t
          'overlord-transport #t 'dropperlord #t 'transport-overlord-cocoon #t
          'overseer #t 'overseer-siege-mode #t 'overseer-cocoon #t
          'observer #t 'observer-siege-mode #t
          'creep-tumor #t 'creep-tumor-burrowed #t 'creep-tumor-queen #t
          'locust #t 'locust-flying #t 'broodling #t 'interceptor #t
          'changeling #t 'changeling-zealot #t 'changeling-marine #t
          'changeling-marine-shield #t 'changeling-zergling #t 'changeling-zergling-wings #t
          'oracle-stasis-trap #t 'stasis-ward #t 'point-defense-drone #t 'auto-turret #t))

(define (enemy-anti-muta-saturation? enemy-dist bio-tank-confirmed?)
  (and (hash? enemy-dist)
       (let ([wm-cnt (+ (ht-fl enemy-dist 'widow-mine 0.0)
                        (ht-fl enemy-dist 'widow-mine-burrowed 0.0))]
             [vik-cnt (+ (ht-fl enemy-dist 'viking-fighter 0.0)
                         (ht-fl enemy-dist 'viking 0.0)
                         (ht-fl enemy-dist 'viking-assault 0.0))]
             [bc-cnt (ht-fl enemy-dist 'battlecruiser 0.0)]
             [thor-cnt (+ (ht-fl enemy-dist 'thor 0.0)
                          (ht-fl enemy-dist 'thor-ap 0.0))]
             [lib-cnt (+ (ht-fl enemy-dist 'liberator 0.0)
                         (ht-fl enemy-dist 'liberator-ag 0.0))]
             [arch-cnt (ht-fl enemy-dist 'archon 0.0)]
             [phx-cnt (ht-fl enemy-dist 'phoenix 0.0)]
             [stk-cnt (ht-fl enemy-dist 'stalker 0.0)]
             [static-aa-cnt (+ (ht-fl enemy-dist 'spore-crawler 0.0)
                               (ht-fl enemy-dist 'missile-turret 0.0)
                               (ht-fl enemy-dist 'photon-cannon 0.0))])
         (or bio-tank-confirmed?
             (>= (* 2.0 phx-cnt) 6.0) ; physics: >= 6.0 Phoenix supply (3+ Phoenixes) hard-counters 0-armor Mutalisks
             (>= (ht-fl enemy-dist 'marine 0.0) 12.0) ; physics: >= 12.0 Marine supply shreds clumped 120-HP Mutalisks
             (>= stk-cnt 10.0) ; physics: W59-P0-2A >= 10 Stalkers (20 supply) 6t Blink focus-fire shreds 0-armor Mutalisks (#5185751)
             (>= wm-cnt 6.0) ; physics: >= 6 Widow Mines AoE Sentinel Missiles one-shot clumped Mutalisk flocks
             (>= vik-cnt 8.0) ; physics: >= 8 Vikings ranged air superiority locks out 3t Mutalisks
             (>= bc-cnt 2.0) ; physics: >= 2 Battlecruisers moving-shot 3-armor air superiority crushes Mutalisks
             (>= (+ (* 6.0 thor-cnt)
                    (* 3.0 lib-cnt)
                    (* 4.0 arch-cnt)
                    (* 2.0 phx-cnt)
                    (* 1.5 wm-cnt)
                    (* 1.25 vik-cnt)
                    (* 0.80 stk-cnt) ; physics: W59-P0-2A Blink Stalkers contribute to combined Protoss AA saturation
                    (* 1.25 static-aa-cnt))
                 8.0))))) ; physics: >= 8.0 combined AoE/ranged anti-air saturation supply

(define (enemy-terran-cvw-mech-supply enemy-dist)
  (if (hash? enemy-dist)
      (+ (* 3.0 (ht-fl enemy-dist 'cyclone 0.0)) ; sc2-constant: 3.0 supply per Cyclone
         (* 2.0 (+ (ht-fl enemy-dist 'viking-fighter 0.0)
                   (ht-fl enemy-dist 'viking 0.0)
                   (ht-fl enemy-dist 'viking-assault 0.0))) ; sc2-constant: 2.0 supply per Viking
         (* 2.0 (+ (ht-fl enemy-dist 'widow-mine 0.0)
                   (ht-fl enemy-dist 'widow-mine-burrowed 0.0)))) ; sc2-constant: 2.0 supply per Widow Mine
      0.0))

;; W57-P1-4 + W59-P0-2D (#5185275/#5185284): Suppress 250M/150G Armored Void Rays to 0.0 in PvT whenever
;; Terran fields heavy AA/Mech (>= 3 Thors OR >= 8 Vikings OR >= 14.0 supply Cyclone/Viking/Mine, even with BCs)
;; OR >= 8.0 supply Cyclone/Viking/Mine with < 2 BCs; preserve Void Rays only vs pure early BC rushes.
(define (pvt-void-ray-suppressed-by-terran-aa? enemy-dist e-bc-cnt)
  (and (hash? enemy-dist)
       (let ([thor-cnt (+ (ht-fl enemy-dist 'thor 0.0)
                          (ht-fl enemy-dist 'thor-ap 0.0))]
             [vik-cnt (+ (ht-fl enemy-dist 'viking-fighter 0.0)
                         (ht-fl enemy-dist 'viking 0.0)
                         (ht-fl enemy-dist 'viking-assault 0.0))]
             [cvw-sup (enemy-terran-cvw-mech-supply enemy-dist)])
         (or (>= thor-cnt 3.0) ; physics: W59-P0-2D >= 3 Thors Javelin/HIP AA shreds Void Rays even alongside BCs (#5185284)
             (>= vik-cnt 8.0) ; physics: >= 8 Vikings 9t Armored-bonus volleys vaporize Void Rays even alongside BCs
             (>= cvw-sup 14.0) ; physics: >= 14.0 supply Cyclone/Viking/Mine shreds Void Rays even alongside BCs
             (and (< e-bc-cnt 2.0) ; physics: W57-P1-4 < 2 BCs with >= 8.0 supply CVW Mech suppresses Void Rays (#5185275)
                  (>= cvw-sup 8.0))))))

;; W48-OPEN-2: Distinguishes low-share harass air (`air_share < 0.25`, 0 capital air, >= 70% ground)
;; from genuine air armies (`>= 0.25` air share, capital air, or mass VoidRay/Muta/Liberator),
;; so Zerg covers harass with Queens + Hydralisks + Spores without pivoting into Spire/Corruptor spam.
(define (enemy-low-share-air-harass-only? enemy-dist #:known-bldgs [kb (hasheq)] #:fp [fp #f])
  (and (hash? enemy-dist)
       (let ()
         (define (kb-cnt s)
           (max (ht-int kb s 0)
                (if (frame-perception? fp) (fp-enemy-count fp s) 0)))
         (define-values (tot-v air-v gnd-v cap-air-sup)
           (for/fold ([tv 0.0] [av 0.0] [gv 0.0] [cas 0.0]) ([(e cnt) (in-hash enemy-dist)])
             (cond
               [(or (<= cnt 0.0) (hash-ref WEAPONLESS-SUPPORT-FLYER-SYMS e #f))
                (values tv av gv cas)]
               [else
                (define v (* cnt (exact->inexact (max 25 (enemy-combat-unit-value e)))))
                (define fly? (or (unit-stat-bool e 'flying?) (sc2-unit-is-flying-sym? e)))
                (define cap-sup
                  (case e
                    [(battlecruiser carrier) (* 6.0 cnt)] ; sc2-constant: 6.0 supply per BC/Carrier
                    [(tempest brood-lord)    (* 4.0 cnt)] ; sc2-constant: 4.0 supply per Tempest/BroodLord
                    [(mothership)            (* 8.0 cnt)] ; sc2-constant: 8.0 supply per Mothership
                    [else                    0.0]))
                (values (+ tv v)
                        (if fly? (+ av v) av)
                        (if fly? gv (+ gv v))
                        (+ cas cap-sup))])))
         (define air-sh (if (> tot-v 0.0) (/ air-v tot-v) 0.0))
         (define gnd-sh (if (> tot-v 0.0) (/ gnd-v tot-v) 0.0))
         (define vr-sup (* 4.0 (ht-fl enemy-dist 'void-ray 0.0))) ; sc2-constant: 4.0 supply per Void Ray
         (define muta-sup (* 2.0 (ht-fl enemy-dist 'mutalisk 0.0))) ; sc2-constant: 2.0 supply per Mutalisk
         (define lib-sup (* 3.0 (+ (ht-fl enemy-dist 'liberator 0.0)
                                   (ht-fl enemy-dist 'liberator-ag 0.0)))) ; sc2-constant: 3.0 supply per Liberator
         (define cap-tech-cnt
           (+ (kb-cnt 'fleet-beacon) (kb-cnt 'fusion-core) (kb-cnt 'greater-spire)))
         (and (>= tot-v 400.0) ; physics: >= 400 confirmed enemy ground+air value
              (< air-sh 0.25) ; physics: < 25% air share marks harass/support air rather than air army
              (<= cap-air-sup 0.05) ; physics: zero capital air ships
              (= cap-tech-cnt 0)
              (>= gnd-sh 0.70) ; physics: >= 70% ground army value dominates engagement
              (< vr-sup 16.0) ; physics: < 16.0 Void Ray supply (< 4 mass Void Rays)
              (< muta-sup 8.0) ; physics: < 8.0 Mutalisk supply (< 4 Mutalisk raiding flock)
              (< lib-sup 12.0))))) ; physics: < 12.0 Liberator supply (< 4 Liberator fleet)

;; W48-OPEN-4: Confirmed enemy Battlecruiser count across believed distribution, OWM, and perception.
(define (confirmed-enemy-bc-count input enemy-dist)
  (define owm (macro-step-input-owm input))
  (define sum (resolve-owm-summary owm))
  (define fp (macro-step-input-perception input))
  (define cal-u (owm-calibrated-unit-counts owm))
  (define sum-u (if sum (opponent-world-summary-known-unit-counts sum) (hasheq)))
  (max (if (hash? enemy-dist) (ht-fl enemy-dist 'battlecruiser 0.0) 0.0)
       (if (hash? cal-u) (ht-fl cal-u 'battlecruiser 0.0) 0.0)
       (ht-fl sum-u 'battlecruiser 0.0)
       (if (frame-perception? fp) (exact->inexact (fp-enemy-count fp 'battlecruiser)) 0.0)))

;; W52-P0-1 (#5186383): Protoss enemy detection & Feedback / anti-Massive / Blink-AA threat supply.
;; High Templars (Feedback/Storm), Void Rays (+6 vs Armored), Tempests (+22 vs Massive),
;; and Stalkers (Blink focus-fire vs Armored air) shred unescorted 700-res Battlecruisers.
(define (enemy-protoss-anti-bc-threat-sup enemy-dist)
  (if (not (hash? enemy-dist))
      0.0
      (+ (* 3.5 (ht-fl enemy-dist 'high-templar 0.0)) ; physics: 10t Feedback + Psi Storm shreds Battlecruisers
         (* 4.0 (ht-fl enemy-dist 'void-ray 0.0))     ; sc2-constant: 4.0 supply Prismatic Alignment anti-Armored flyer
         (* 4.0 (ht-fl enemy-dist 'tempest 0.0))      ; sc2-constant: 4.0 supply 14t +22 vs Massive sniper
         (* 1.5 (ht-fl enemy-dist 'stalker 0.0)))))   ; physics: Blink Armored-bonus ground AA focus fire

(define (enemy-is-protoss-from-dist? enemy-dist [enemy-race #f])
  (or (eq? enemy-race 'Protoss)
      (and (hash? enemy-dist)
           (for/or ([ps (in-list '(zealot stalker adept sentry immortal colossus disruptor
                                   high-templar dark-templar archon phoenix void-ray oracle
                                   tempest carrier mothership photon-cannon shield-battery))])
             (> (ht-fl enemy-dist ps 0.0) 0.0)))))

(define (enemy-combat-unit-value sym)
  (case sym
    [(queen)              175] ; physics: LotV Queen costs 175M
    [(photon-cannon)      150] ; physics: 150M Photon Cannon static fortification
    [(shield-battery)     100] ; physics: 100M Shield Battery static sustain anchor
    [(planetary-fortress) 550] ; physics: 550M+G Planetary Fortress heavy ground fortification
    [(bunker)             250] ; physics: 100M Bunker + garrisoned bio fortification value
    [(spine-crawler)      150] ; physics: 100M + 50M Drone Spine Crawler static fortification
    [(spore-crawler)      125] ; physics: 75M + 50M Drone Spore Crawler static AA
    [(missile-turret)     100] ; physics: 100M Missile Turret static AA
    [else (sc2-combat-unit-resource-value sym)]))

(define (normalize-enemy-combat-sym sym)
  (case sym
    [(siege-tank-sieged)                         'siege-tank]
    [(liberator-ag)                              'liberator]
    [(lurker-mp lurker-burrowed lurker-mp-burrowed) 'lurker]
    [(widow-mine-burrowed)                       'widow-mine]
    [(viking viking-assault)                     'viking-fighter]
    [(hellion-tank hellbat)                      'hellion]
    [(thor-ap)                                   'thor]
    [(voidray)                                   'void-ray]
    [(broodlord)                                 'brood-lord]
    [(warp-prism-phasing)                        'warp-prism]
    [(zergling-burrowed)                         'zergling]
    [(baneling-burrowed)                         'baneling]
    [(roach-burrowed)                            'roach]
    [(hydralisk-burrowed)                        'hydralisk]
    [(ravager-burrowed)                          'ravager]
    [(infestor-burrowed)                         'infestor]
    [(ultralisk-burrowed)                        'ultralisk]
    [(swarm-host-burrowed swarm-host-mp)         'swarm-host]
    [else sym]))

;; Builds unified believed enemy unit counts `sym -> flonum-count` from L1 + L1.5 + unaccounted prior.
(define (build-believed-enemy-distribution input)
  (define fp (macro-step-input-perception input))
  (define owm (macro-step-input-owm input))
  (define sum (resolve-owm-summary owm))
  (define sig (if (owm-control-signals? owm) owm (owm-build-control-signals owm)))
  (define enemy-race (macro-step-input-enemy-race input))
  (define anchors-ht (macro-step-input-anchors-xy input))
  (define merged (make-hasheq))

  (define (canonicalize-source-ht src-ht require-pos-val?)
    (define out (make-hasheq))
    (when (hash? src-ht)
      (for ([(k v) (in-hash src-ht)]
            #:when (and (symbol? k) (real? v) (> v 0)
                        (not (hash-ref EXCLUDED-ENEMY-DIST-SYMS k #f))))
        (define nk (normalize-enemy-combat-sym k))
        (when (or (not require-pos-val?) (> (enemy-combat-unit-value nk) 0))
          (hash-set! out nk (+ (hash-ref out nk 0.0) (exact->inexact v))))))
    out)

  ;; 1. OWM fog-retained calibrated combat counts + raw summary counts (mode-pair canonicalized per source)
  (for ([src-canon (in-list (list (canonicalize-source-ht (owm-calibrated-unit-counts owm) #t)
                                  (canonicalize-source-ht (and sum (opponent-world-summary-known-unit-counts sum)) #t)
                                  (canonicalize-source-ht (and (frame-perception? fp) (frame-perception-enemy-counts fp)) #t)))])
    (for ([(nk v) (in-hash src-canon)])
      (hash-set! merged nk (max (hash-ref merged nk 0.0) v))))

  ;; 2. Enemy static fortifications (`photon-cannon`, `shield-battery`, `planetary-fortress`,
  ;;    `bunker`, `spine-crawler`, `spore-crawler`) from `known-bldg-counts` + visible perception
  (define eb-known-dist (if sum (opponent-world-summary-known-bldg-counts sum) (hasheq)))
  (define eb-fp-dist (if (and (frame-perception? fp) (hash? (frame-perception-enemy-counts fp)))
                         (frame-perception-enemy-counts fp)
                         (hasheq)))
  (for ([sb (in-list '(photon-cannon shield-battery planetary-fortress bunker spine-crawler spore-crawler))])
    (define cnt-b (max (ht-int eb-known-dist sb 0) (ht-int eb-fp-dist sb 0)))
    (when (> cnt-b 0)
      (hash-set! merged sb (max (hash-ref merged sb 0.0) (exact->inexact cnt-b)))))

  ;; 3. Unaccounted-resource tech-clade prior (Dim 4 + Dim 5)
  (define unacc-m
    (exact->inexact
     (max (owm-control-signals-unaccounted-minerals sig)
          (if sum (opponent-world-summary-unaccounted-minerals sum) 0))))
  (define unacc-g
    (exact->inexact
     (max (owm-control-signals-unaccounted-gas sig)
          (if sum (opponent-world-summary-unaccounted-gas sum) 0))))
  (define enemy-min-rate (owm-estimated-min-rate owm))
  (define enemy-gas-rate (owm-estimated-gas-rate owm))
  (define enemy-prod-cnt
    (max (owm-control-signals-production-facility-count sig)
         (if sum (opponent-world-summary-production-facility-count sum) 0)))
  (void enemy-min-rate enemy-gas-rate enemy-prod-cnt)

  (define unacc-val (+ unacc-m (* 1.5 unacc-g)))
  (when (>= unacc-val CC-UNACCOUNTED-PRIOR-MIN-VAL)
    (define bldgs (if sum (opponent-world-summary-known-bldg-counts sum) (hasheq)))
    (define hidden-gas?
      (or (owm-control-signals-hidden-gas-tech-risk? sig)
          (and sum (opponent-world-summary-hidden-gas-tech-risk? sum))))
    (define prior-budget (* 0.45 unacc-val))
    (define enemy-hatches
      (+ (ht-int bldgs 'hatchery) (ht-int bldgs 'lair) (ht-int bldgs 'hive)))
    (define enemy-gases
      (max (owm-estimated-enemy-gases owm)
           (if sum (opponent-world-summary-confirmed-geysers sum) 0)))
    (define clade-specs
      (case enemy-race
        [(Protoss)
         (cond
           [(> (ht-int bldgs 'fleet-beacon) 0)
            '((tempest . 425.0) (carrier . 600.0) (void-ray . 400.0))]
           [(>= (ht-int bldgs 'stargate) 2)
            '((void-ray . 400.0) (oracle . 300.0) (tempest . 425.0))]
           [(> (ht-int bldgs 'stargate) 0)
            '((oracle . 300.0) (void-ray . 400.0))]
           [(> (ht-int bldgs 'dark-shrine) 0)
            '((dark-templar . 250.0) (zealot . 100.0))]
           [(> (ht-int bldgs 'robotics-bay) 0)
            '((colossus . 500.0) (immortal . 350.0) (stalker . 175.0) (zealot . 100.0))]
           [(> (ht-int bldgs 'templar-archive) 0)
            '((archon . 450.0) (zealot . 100.0) (immortal . 350.0))]
           [(and (> (ht-int bldgs 'robotics-facility) 0)
                 (> (ht-int bldgs 'twilight-council) 0))
            '((immortal . 350.0) (zealot . 100.0) (stalker . 175.0))]
           [hidden-gas?
            '((stalker . 175.0) (oracle . 300.0) (dark-templar . 250.0))]
           [else
            '((stalker . 175.0) (zealot . 100.0) (immortal . 350.0))])]
        [(Zerg)
         (cond
           [(> (ht-int bldgs 'greater-spire) 0)
            '((brood-lord . 550.0) (corruptor . 250.0))]
           [(> (ht-int bldgs 'spire) 0)
            '((mutalisk . 200.0) (corruptor . 250.0))]
           [(and (> (ht-int bldgs 'lair) 0)
                 (>= enemy-gases 2) ; pro-data: >= 2 Zerg Extractors + fast Lair without Roach/Hydra tech signals Spire
                 (<= (macro-step-input-frame input) 7392) ; pro-data: <= 5:30 (7392f) fast 2-gas Lair->Spire timing window
                 (= (+ (ht-int bldgs 'roach-warren)
                       (ht-int bldgs 'hydralisk-den)
                       (ht-int bldgs 'lurker-den))
                    0))
            '((mutalisk . 200.0) (zergling . 25.0))]
           [(> (ht-int bldgs 'lurker-den) 0)
            '((lurker-burrowed . 300.0) (hydralisk . 150.0))]
           [(or (>= (ht-fl merged 'queen 0.0) 6.0) ; pro-data: >= 6 Queens observed marks mass-Queen doctrine
                (and (>= enemy-hatches 6) (<= enemy-gases 2) (< unacc-g 250.0))) ; physics: >= 6 Hatcheries + low gas = mass Queens
            '((queen . 175.0) (queen . 175.0) (zergling . 25.0))]
           [(> (+ (ht-int bldgs 'nydus-network)
                  (ht-int bldgs 'nydus-canal)
                  (ht-int bldgs 'nydus-worm))
               0)
            '((queen . 175.0) (roach . 100.0) (zergling . 25.0))]
           [hidden-gas?
            '((roach . 100.0) (mutalisk . 200.0) (ravager . 200.0))]
           [else
            '((zergling . 25.0) (roach . 100.0) (hydralisk . 150.0))])]
        [else
         (define enemy-bio-ground-seen?
           (or (>= (ht-int bldgs 'barracks) 3) ; pro-data: >= 3 Barracks marks Bio/Bio-Tank core
               (>= (+ (ht-fl merged 'marine 0.0) (* 2.0 (ht-fl merged 'marauder 0.0))) 8.0))) ; physics: >= 8 supply observed Bio
         (define enemy-bio-gas-backed?
           (or (>= enemy-gases 2) ; physics: >= 2 Refineries required to fund Marauder + Siege Tank Vespene drain
               (>= unacc-g 100.0) ; physics: >= 100 unaccounted gas confirms Vespene-funded tech/Marauder/Tank clade
               (> (ht-int bldgs 'factory-techlab) 0)))
         (define enemy-pure-marine-flood-seen?
           (and (not enemy-bio-gas-backed?)
                (< (ht-fl merged 'reaper 0.0) 2.0) ; physics: >= 2 Reapers marks Vespene Reaper harass, not pure Marine flood
                (or (>= (ht-fl merged 'marine 0.0) 8.0) ; physics: >= 8 observed Marines confirms Marine-flood output
                    (>= (ht-int bldgs 'barracks) 5)))) ; pro-data: >= 5 Barracks on 0..1 Refinery confirms mineral-only Marine flood
         (cond
           [(> (ht-int bldgs 'fusion-core) 0)
            '((battlecruiser . 700.0) (battlecruiser . 700.0) (viking . 225.0))]
           [(and (>= (ht-int bldgs 'starport) 2)
                 (or (not enemy-bio-ground-seen?)
                     (>= (ht-int bldgs 'starport-techlab) 2))) ; pro-data: 2 Starports in 3+ Rax Bio is Medivac/Viking unless >=2 TechLabs
            '((battlecruiser . 700.0) (banshee . 250.0) (viking . 225.0))]
           [enemy-bio-ground-seen?
            (if enemy-pure-marine-flood-seen?
                '((marine . 50.0)) ; physics: 0..1-Refinery confirmed Marine flood trains pure Light Marines
                '((marine . 50.0) (marauder . 125.0) (siege-tank-sieged . 275.0) (medivac . 200.0)))]
           [(> (ht-int bldgs 'starport-techlab) 0)
            '((banshee . 250.0) (marine . 50.0))]
           [(> (ht-int bldgs 'factory-techlab) 0)
            '((siege-tank-sieged . 275.0) (marine . 50.0))]
           [hidden-gas?
            '((marine . 50.0) (siege-tank-sieged . 275.0) (banshee . 250.0))]
           [else
            '((marine . 50.0) (marauder . 125.0) (siege-tank-sieged . 275.0))])]))
    (define per-clade (/ prior-budget (exact->inexact (max 1 (length clade-specs)))))
    (for ([cs (in-list clade-specs)])
      (define usym (normalize-enemy-combat-sym (car cs)))
      (define uval (cdr cs))
      (hash-set! merged usym (+ (hash-ref merged usym 0.0) (/ per-clade uval)))))

  ;; 4. Live runtime capital-air count floor from `anchors-xy` (if tracked outside summary)
  (define anchor-cap-cnt
    (if (hash? anchors-ht) (ht-fl anchors-ht 'enemy-capital-air-count 0.0) 0.0))
  (when (> anchor-cap-cnt 0.0)
    (define cur-cap-cnt
      (for/sum ([cs (in-list '(battlecruiser carrier tempest brood-lord mothership))])
        (hash-ref merged cs 0.0)))
    (when (> anchor-cap-cnt cur-cap-cnt)
      (define cap-sym
        (case enemy-race
          [(Zerg)    'brood-lord]
          [(Protoss) 'carrier]
          [else      'battlecruiser]))
      (hash-set! merged cap-sym
                 (+ (hash-ref merged cap-sym 0.0) (- anchor-cap-cnt cur-cap-cnt)))))

  ;; 4b. Confirmed Zerg Spire or fast 2-gas Lair (without Roach/Hydra tech) seeds 3-Larva Mutalisk wave prior
  (when (eq? enemy-race 'Zerg)
    (define zb (if sum (opponent-world-summary-known-bldg-counts sum) (hasheq)))
    (define z-gases
      (max (owm-estimated-enemy-gases owm)
           (if sum (opponent-world-summary-confirmed-geysers sum) 0)
           (ht-int zb 'extractor)))
    (define z-fast-spire-prior?
      (or (> (ht-int zb 'spire) 0)
          (and (> (ht-int zb 'lair) 0)
               (>= z-gases 2) ; pro-data: >= 2 Extractors + fast Lair without Roach/Hydra tech signals Spire
               (<= (macro-step-input-frame input) 7392) ; pro-data: <= 5:30 (7392f) fast 2-gas Lair->Spire window
               (= (+ (ht-int zb 'roach-warren)
                     (ht-int zb 'hydralisk-den)
                     (ht-int zb 'lurker-den))
                  0))))
    (when (and z-fast-spire-prior?
               (<= (+ (hash-ref merged 'mutalisk 0.0)
                      (hash-ref merged 'corruptor 0.0)
                      (hash-ref merged 'brood-lord 0.0))
                   0.05))
      (hash-set! merged 'mutalisk 3.0))) ; physics: 3-Larva initial Spire Mutalisk morph wave (600 value)

  (for/hasheq ([(k v) (in-hash merged)] #:when (> v 0.05))
    (values k v)))

(define FLYING-ENEMY-STRUCT-SYMS-TOP
  '(command-center-flying orbital-command-flying barracks-flying factory-flying starport-flying))

(define (mobile-air-hunter-unit? u)
  (not (not (memq u '(mutalisk corruptor viking-fighter viking phoenix void-ray tempest carrier battlecruiser liberator)))))

(define (ally-mobile-flyer-aa-supply race units)
  (case race
    [(Zerg)
     (* 2.0 (exact->inexact (+ (count-equivalent-units units 'mutalisk)
                               (count-equivalent-units units 'corruptor))))] ; physics: 2.0 supply per Muta/Corruptor
    [(Terran)
     (+ (* 2.0 (exact->inexact (count-equivalent-units units 'viking-fighter))) ; physics: 2.0 supply per Viking
        (* 3.0 (exact->inexact (count-equivalent-units units 'liberator)))      ; physics: 3.0 supply per Liberator
        (* 6.0 (exact->inexact (count-equivalent-units units 'battlecruiser))))] ; physics: 6.0 supply per BC
    [else
     (+ (* 2.0 (exact->inexact (count-equivalent-units units 'phoenix)))  ; physics: 2.0 supply per Phoenix
        (* 4.0 (exact->inexact (count-equivalent-units units 'void-ray))) ; physics: 4.0 supply per Void Ray
        (* 4.0 (exact->inexact (count-equivalent-units units 'tempest)))  ; physics: 4.0 supply per Tempest
        (* 6.0 (exact->inexact (count-equivalent-units units 'carrier))))])) ; physics: 6.0 supply per Carrier

;; Continuous supply-proportional Terran AA parity metrics (W47-OPEN-2b + W48-OPEN-3):
;; Scales Viking air-superiority demand strictly against enemy air-combat + Colossus threat supply,
;; discounting pure utility flyers (`WEAPONLESS-SUPPORT-FLYER-SYMS`) and saturating pure harass
;; Oracles once mobile AA / turrets cover them, while crediting allied Marine/Cyclone/Thor/BC AA share.
;; In TvT Tank-line air wars (`siege-tank >= 2` paired with air-control flyers `viking`/`liberator`/
;; `banshee`/`battlecruiser`/`medivac`/`raven`), discounts ground-locked Marine/Cyclone AA credit
;; because short-range infantry cannot contest flying Tank-vision across 13t Sieged Tank arcs!
(define (compute-terran-aa-parity-metrics enemy-dist units rdy
                                          #:extra-air-sup [extra-air-sup 0.0]
                                          #:ignore-ground-aa? [ignore-ground-aa? #f])
  (define have-turrets (count-equivalent-structures rdy 'missile-turret))
  (define ally-viking-sup
    (* 2.0 (exact->inexact (count-equivalent-units units 'viking-fighter)))) ; sc2-constant: 2.0 supply per Viking
  (define ally-marine-aa-base
    (* 0.35 (exact->inexact (count-equivalent-units units 'marine)))) ; physics: 0.35 AA weight for dual-role 1-sup Marine
  (define ally-cyclone-aa-base
    (* 0.55 (* 3.0 (exact->inexact (count-equivalent-units units 'cyclone))))) ; physics: 0.55 AA weight for 3-sup Lock-On Cyclone
  (define ally-thor-aa-base
    (* 0.85 (* 6.0 (exact->inexact (count-equivalent-units units 'thor))))) ; physics: 0.85 AA weight for 6-sup Javelin/HIP Thor
  (define ally-bc-aa-base
    (* 0.65 (* 6.0 (exact->inexact (count-equivalent-units units 'battlecruiser))))) ; physics: 0.65 AA weight for 6-sup Battlecruiser
  (define raw-non-viking-aa-sup-base
    (+ (if ignore-ground-aa?
           0.0
           (+ ally-marine-aa-base ally-cyclone-aa-base ally-thor-aa-base))
       ally-bc-aa-base))
  (define harass-covered?
    (or (>= have-turrets 1)
        (>= (+ ally-viking-sup raw-non-viking-aa-sup-base) 4.0))) ; physics: >= 1 Turret or >= 4.0 AA supply covers pure-harass Oracles
  (define enemy-tank-cnt
    (+ (ht-fl enemy-dist 'siege-tank 0.0) (ht-fl enemy-dist 'siege-tank-sieged 0.0)))
  (define enemy-terran-air-combat-sup
    (+ (* 2.0 (+ (ht-fl enemy-dist 'viking-fighter 0.0) (ht-fl enemy-dist 'viking 0.0))) ; sc2-constant: 2.0 supply per Viking
       (* 3.0 (+ (ht-fl enemy-dist 'liberator 0.0)
                 (ht-fl enemy-dist 'liberator-ag 0.0)
                 (ht-fl enemy-dist 'banshee 0.0))) ; sc2-constant: 3.0 supply per Liberator/Banshee
       (* 6.0 (ht-fl enemy-dist 'battlecruiser 0.0)))) ; sc2-constant: 6.0 supply per Battlecruiser
  ;; W55-P1-4 (#5185274): Discount pure transport Medivacs to 0.0 when enemy has 0 combat flyers
  ;; (`viking`/`liberator`/`banshee`/`battlecruiser`) so Terran never builds 48 Vikings against 5 Medivacs,
  ;; while preserving full TvT Tank-vision Medivac parity whenever real enemy combat flyers contest air!
  (define tvt-support-air-ctrl-sup
    (if (or (>= enemy-tank-cnt 2.0) ; physics: >= 2 enemy Siege Tanks turns escorted Medivac/Raven into high-ground Tank vision flyers
            (>= enemy-terran-air-combat-sup 4.0)) ; physics: >= 4.0 enemy Terran air-combat supply engages air-control contest
        (+ (if (> enemy-terran-air-combat-sup 0.1) ; physics: credit Medivac vision weight ONLY alongside real enemy combat flyers
               (* 1.0 (ht-fl enemy-dist 'medivac 0.0)) ; physics: 0.5x vision-control weight for 2-sup Medivac in Tank air wars
               0.0)
           (* 2.0 (ht-fl enemy-dist 'raven 0.0))) ; physics: 2.0 supply air-control weight for Interference Matrix Raven
        0.0))
  (define raw-enemy-air-combat-sup
    (+ tvt-support-air-ctrl-sup
       (for/fold ([as 0.0]) ([(e cnt) (in-hash enemy-dist)])
         (cond
           [(or (<= cnt 0.0)
                (not (or (unit-stat-bool e 'flying?) (sc2-unit-is-flying-sym? e)))
                (hash-ref WEAPONLESS-SUPPORT-FLYER-SYMS e #f))
            as]
           [(eq? e 'oracle)
            ;; Pure ground-harass flyer (0 air-to-air DPS): saturates smoothly once covered by turrets/AA
            (+ as (if harass-covered?
                      (* 1.05 (/ cnt (+ 1.0 (* 0.35 cnt)))) ; physics: saturated Oracle harass supply demand
                      (* 1.50 (/ cnt (+ 1.0 (* 0.25 cnt))))))] ; physics: uncovered Oracle prompts initial mobile AA
           [(eq? e 'phoenix)
            ;; W54-P0-4B (#5186373): Light anti-Light Phoenixes are countered by Marines/Mines/Thors;
            ;; saturate Viking demand sub-linearly once ground/static AA covers Phoenix flocks (prevents 100-Viking overbuild!).
            (+ as (if (or (>= have-turrets 1)
                          (>= (+ ally-marine-aa-base ally-thor-aa-base) 4.0)) ; physics: >= 4.0 Marine/Thor AA or Turret covers Light Phoenixes
                      (* 1.20 (/ cnt (+ 1.0 (* 0.12 cnt)))) ; physics: sub-linear saturated Viking demand vs Light Phoenix flock
                      (* 1.60 (/ cnt (+ 1.0 (* 0.08 cnt))))))] ; physics: uncovered Phoenix flock prompts bounded Viking escort
           [else
            (define-values (_em _eg esup)
              (unit-cumulative-cost-supply (if (eq? e 'viking-fighter) 'viking e)))
            (+ as (* cnt (max 1.0 esup)))]))))
  (define enemy-air-combat-sup (max raw-enemy-air-combat-sup (max 0.0 (exact->inexact extra-air-sup))))
  (define enemy-colossus-sup (* 6.0 (ht-fl enemy-dist 'colossus 0.0))) ; sc2-constant: 6.0 supply per Colossus (air-targetable)
  (define eff-enemy-viking-threat-sup (+ enemy-air-combat-sup enemy-colossus-sup))
  ;; W48-OPEN-3 + W57-P0-1 (#5185742/#5185744/#5185276): Across a Siege Tank line (`siege-tank >= 2`
  ;; + real Viking/Liberator/Banshee air-control), short-range ground Marines/Cyclones cannot contest
  ;; flying Tank vision. Against heavy capital air (`tempest + carrier + battlecruiser + brood-lord >= 12`
  ;; supply), scale total AA parity smoothly from 1.25x to 1.80x, discount short-range Marine/Cyclone AA
  ;; credit against 10-14t / 3-armor capital hulls while retaining full 11t Thor HIP credit, and cap
  ;; non-Viking credit at 50% so multi-Starport Vikings surge to >= 12 muster parity alongside Thors!
  (define enemy-bc-cnt-aa (ht-fl enemy-dist 'battlecruiser 0.0))
  (define enemy-cap-air-sup-aa
    (+ (* 4.0 (ht-fl enemy-dist 'tempest 0.0)) ; sc2-constant: 4.0 supply per Tempest
       (* 6.0 (ht-fl enemy-dist 'carrier 0.0)) ; sc2-constant: 6.0 supply per Carrier
       (* 6.0 enemy-bc-cnt-aa) ; sc2-constant: 6.0 supply per Battlecruiser
       (* 4.0 (+ (ht-fl enemy-dist 'brood-lord 0.0) (ht-fl enemy-dist 'broodlord 0.0))) ; sc2-constant: 4.0 supply per Brood Lord
       (* 8.0 (ht-fl enemy-dist 'mothership 0.0)))) ; sc2-constant: 8.0 supply per Mothership
  (define heavy-cap-air-aa?
    (>= enemy-cap-air-sup-aa 12.0)) ; physics: W57-P0-1 >= 12 supply capital air demands 1.39x..1.80x Thor+Viking AA parity
  (define aa-parity-target-aa
    (if heavy-cap-air-aa?
        (+ 1.25 (* 0.55 (clamp-fl (/ (- enemy-cap-air-sup-aa 8.0) 16.0) 0.0 1.0))) ; physics: smooth ramp 1.39x at 12 sup -> 1.80x at >= 24 cap-air sup
        1.25)) ; physics: 1.25x baseline proportional AA parity target
  (define tank-line-air-war?
    (and (>= enemy-tank-cnt 2.0) ; physics: >= 2 Siege Tanks form 13t ground-denial splash zone
         (>= enemy-air-combat-sup 4.0) ; physics: >= 4.0 enemy air-control supply contests Tank-line vision
         (< enemy-bc-cnt-aa 4.0))) ; physics: >= 4 mass Battlecruisers requires full Thor HIP + Viking balance
  (define tank-line-gnd-aa-mult
    (if tank-line-air-war?
        (/ 1.0 (+ 1.0 (* 0.65 enemy-tank-cnt))) ; physics: continuous Siege Tank ground-AA lockout decay
        1.0))
  (define cap-air-short-gnd-aa-mult
    (if heavy-cap-air-aa? 0.35 1.0)) ; physics: 5t Marines/Cyclones discounted vs 10-14t / 3-armor capital air fleets
  (define raw-non-viking-aa-sup
    (+ (if ignore-ground-aa?
           0.0
           (+ (* tank-line-gnd-aa-mult cap-air-short-gnd-aa-mult (+ ally-marine-aa-base ally-cyclone-aa-base))
              (* (if (and tank-line-air-war? (not heavy-cap-air-aa?)) 0.55 1.0) ally-thor-aa-base))) ; physics: full 11t Thor HIP AA credit vs capital air
       ally-bc-aa-base))
  ;; Non-Viking AA credits up to 65% normally, <= 50% vs >= 12 supply capital air (preserving Viking muster mass
  ;; alongside Thors), <= 20% in Tank-line air-superiority wars, 0% for Colossus.
  (define non-viking-aa-cap-frac
    (cond
      [(and tank-line-air-war? (>= enemy-air-combat-sup 6.0))
       0.20] ; physics: flying Viking air-control required to hold Tank-line vision parity
      [heavy-cap-air-aa?
       0.50] ; physics: W57-P0-1 reserve >= 50%+ of capital-air AA parity for flying Viking surge alongside Thors
      [else
       0.65])) ; physics: continuous ground+BC AA share against flying targets
  (define non-viking-aa-credit-sup
    (min (* non-viking-aa-cap-frac enemy-air-combat-sup) raw-non-viking-aa-sup))
  (define ally-total-aa-eff-sup (+ ally-viking-sup non-viking-aa-credit-sup))
  (define aa-parity-ratio
    (if (> eff-enemy-viking-threat-sup 1e-6)
        (/ ally-total-aa-eff-sup eff-enemy-viking-threat-sup)
        (if (> ally-total-aa-eff-sup 0.0) 10.0 0.0)))
  (define hard-viking-sup-ceiling
    (* 2.5 eff-enemy-viking-threat-sup)) ; physics: W54-P0-4B strict <= 2.5x enemy capital-air + Colossus + air-combat supply ceiling
  (define viking-target-sup-cap
    (min hard-viking-sup-ceiling
         (max 0.0 (- (* aa-parity-target-aa eff-enemy-viking-threat-sup) non-viking-aa-credit-sup)))) ; physics: proportional AA parity target minus non-Viking AA share, strictly <= 2.5x threat supply
  (values eff-enemy-viking-threat-sup
          enemy-air-combat-sup
          enemy-colossus-sup
          ally-viking-sup
          non-viking-aa-credit-sup
          aa-parity-ratio
          viking-target-sup-cap))

;; W49-OPEN-4: Continuous high-value enemy spellcaster / armored-bio-psionic threat supply
;; scaling Ghost EMP / Steady Targeting share smoothly without freezing mineral Bio/Tank/Viking spend.
(define (enemy-ghost-high-value-threat-sup enemy-dist)
  (if (not (hash? enemy-dist))
      0.0
      (+ (* 2.0 (ht-fl enemy-dist 'high-templar 0.0)) ; sc2-constant: 2.0 supply per High Templar
         (* 2.0 (ht-fl enemy-dist 'infestor 0.0)) ; sc2-constant: 2.0 supply per Infestor
         (* 3.0 (ht-fl enemy-dist 'viper 0.0)) ; sc2-constant: 3.0 supply per Viper
         (* 3.0 (+ (ht-fl enemy-dist 'lurker 0.0)
                   (ht-fl enemy-dist 'lurker-mp 0.0)
                   (ht-fl enemy-dist 'lurker-burrowed 0.0)
                   (ht-fl enemy-dist 'lurker-mp-burrowed 0.0))) ; sc2-constant: 3.0 supply per Lurker
         (* 6.0 (ht-fl enemy-dist 'ultralisk 0.0)) ; sc2-constant: 6.0 supply per Ultralisk
         (* 4.0 (ht-fl enemy-dist 'archon 0.0)) ; sc2-constant: 4.0 supply per Archon
         (* 4.0 (ht-fl enemy-dist 'brood-lord 0.0))))) ; sc2-constant: 4.0 supply per Brood Lord

;; W60-P0-2B (#5188742/#5188638/#5188716): Continuous Protoss shield-ball supply (Stalker/Immortal/Carrier)
;; and TvP Ghost EMP trigger (no TemplarArchive sighting or < 50% air-share requirement).
(define (tvp-emp-shield-ball-supply enemy-dist)
  (if (not (hash? enemy-dist))
      0.0
      (+ (* 2.0 (ht-fl enemy-dist 'stalker 0.0))  ; sc2-constant: 2.0 supply per Stalker
         (* 4.0 (ht-fl enemy-dist 'immortal 0.0)) ; sc2-constant: 4.0 supply per Immortal
         (* 6.0 (ht-fl enemy-dist 'carrier 0.0))))) ; sc2-constant: 6.0 supply per Carrier

(define (tvp-ghost-emp-urgent-trigger? input enemy-dist r-bases)
  (and (eq? (macro-step-input-race input) 'Terran)
       (eq? (macro-step-input-enemy-race input) 'Protoss)
       (or (>= r-bases 3) ; pro-data: >= 3 bases funds Ghost Academy + 4..8 EMP Ghost complement
           (>= (macro-step-input-frame input) 10752)) ; pro-data: >= 8:00 (10752f @ 22.4fps) mid/late TvP Ghost EMP window
       (let* ([owm (macro-step-input-owm input)]
              [sum (cond [(opponent-world-summary? owm) owm]
                         [(opponent-world-model? owm) (opponent-world-model-last-summary owm)]
                         [else #f])]
              [fp (macro-step-input-perception input)]
              [sb-cnt
               (max (ht-fl enemy-dist 'shield-battery 0.0)
                    (exact->inexact (if sum (ht-int (opponent-world-summary-known-bldg-counts sum) 'shield-battery 0) 0))
                    (exact->inexact (if (frame-perception? fp) (fp-enemy-count fp 'shield-battery) 0)))])
         (or (>= (ht-fl enemy-dist 'high-templar 0.0) 2.0) ; physics: >= 2 High Templars demand EMP energy drain before Storm
             (>= (ht-fl enemy-dist 'archon 0.0) 2.0)       ; physics: >= 2 Archons lose 100/350 shields per EMP
             (>= sb-cnt 4.0)                               ; physics: >= 4 Shield Batteries lose 100 energy per EMP
             (>= (ht-fl enemy-dist 'carrier 0.0) 2.0)))))  ; physics: >= 2 Carriers lose 150 shields per EMP

(define (tvp-ghost-emp-trigger? input enemy-dist r-bases)
  (and (eq? (macro-step-input-race input) 'Terran)
       (eq? (macro-step-input-enemy-race input) 'Protoss)
       (or (>= r-bases 3) ; pro-data: >= 3 bases funds Ghost Academy + 4..8 EMP Ghost complement
           (>= (macro-step-input-frame input) 10752)) ; pro-data: >= 8:00 (10752f @ 22.4fps) mid/late TvP Ghost EMP window
       (or (tvp-ghost-emp-urgent-trigger? input enemy-dist r-bases)
           (>= (tvp-emp-shield-ball-supply enemy-dist) 24.0)))) ; physics: >= 24.0 supply Stalker/Immortal/Carrier shield ball

;; W62-P0-2D (#5189896) + W63-P0-2 (#5190006): `detect-early-tvp-3gate-chargelot-rush?` is imported
;; from `infra-scaler.rkt` and re-exported so both stages share one canonical detector.

;; W62-P0-2A (#5188648/#5188744): Circuit breaker for repeatedly committed upgrades that fail to
;; enter `researched-upgrades` or `pending-upgrades` (prevents blocked Armory upgrades starving T1-core units).
(define *stalled-upg-tracker* (make-weak-hasheq))
(define CC-UPG-STALL-MIN-FRAMES   112) ; physics: 5.0s (112f @ 22.4fps) repeated commit without pending confirms blocked upgrade
(define CC-UPG-STALL-MIN-RETRIES  3)   ; governor-param: >= 3 consecutive unexecuted commits triggers cooldown
(define CC-UPG-STALL-RESET-GAP    168) ; physics: 7.5s (168f @ 22.4fps) gap resets retry window
(define CC-UPG-STALL-COOLDOWN-FR  672) ; physics: 30.0s (672f @ 22.4fps) backoff prevents sched starvation

(define (upg-stalled-on-cooldown? st up frame r-upgs p-upgs)
  (define tbl (and st (hash-ref *stalled-upg-tracker* st #f)))
  (cond
    [(or (not tbl) (memq up r-upgs) (memq up p-upgs))
     (when tbl (hash-remove! tbl up))
     #f]
    [else
     (define rec (hash-ref tbl up #f))
     (and (vector? rec) (> (vector-ref rec 3) frame))]))

(define (record-upg-commit! st up frame)
  (when st
    (define tbl (hash-ref! *stalled-upg-tracker* st (lambda () (make-hasheq))))
    (define prev (hash-ref tbl up #f))
    (cond
      [(or (not (vector? prev))
           (< frame (vector-ref prev 0))
           (> (- frame (vector-ref prev 1)) CC-UPG-STALL-RESET-GAP))
       (hash-set! tbl up (vector frame frame 1 0))]
      [else
       (define cnt (add1 (vector-ref prev 2)))
       (define span (- frame (vector-ref prev 0)))
       (define cd-until
         (if (and (>= cnt CC-UPG-STALL-MIN-RETRIES) (>= span CC-UPG-STALL-MIN-FRAMES))
             (+ frame CC-UPG-STALL-COOLDOWN-FR)
             0))
       (hash-set! tbl up (vector (vector-ref prev 0) frame cnt cd-until))])))

;; W60-P0-2E (#5187484): Confirmed enemy mobile cloak/burrow threats (excluding stationary Widow Mines).
(define (confirmed-mobile-cloak-threat-cnt enemy-dist fp)
  (define (cnt . syms)
    (max (for/fold ([c 0.0]) ([s (in-list syms)]) (+ c (ht-fl enemy-dist s 0.0)))
         (if (frame-perception? fp)
             (exact->inexact (for/sum ([s (in-list syms)]) (fp-enemy-count fp s)))
             0.0)))
  (+ (cnt 'ghost)
     (cnt 'dark-templar)
     (cnt 'banshee)
     (cnt 'lurker 'lurker-mp 'lurker-burrowed 'lurker-mp-burrowed)))

;; Counts ready Terran parent production buildings (`barracks`/`factory`/`starport`) in `fp`
;; that already have an attached addon (via `addon-tag` or spatial proximity at `(x+2.5, y-0.5)`).
(define (count-fp-terran-attached-parents fp pfac)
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
          (define atag (hash-ref b 'addon-tag 0))
          (define has-addon?
            (or (and (real? atag) (> atag 0))
                (and (real? (hash-ref b 'x #f))
                     (real? (hash-ref b 'y #f))
                     (let ([exp-ax (+ (exact->inexact (hash-ref b 'x)) 2.5)] ; sc2-constant: Terran addon X offset +2.5t
                           [exp-ay (- (exact->inexact (hash-ref b 'y)) 0.5)]) ; sc2-constant: Terran addon Y offset -0.5t
                       (for/or ([ap (in-list all-addons)])
                         (<= (+ (sqr (- (car ap) exp-ax)) (sqr (- (cdr ap) exp-ay))) 2.56)))))) ; physics: <= 1.6t^2 addon attachment radius
          (if has-addon? (add1 attached) attached)))))

(define (enemy-bio-tank-confirmed-from-input? input enemy-dist)
  (define enemy-race (macro-step-input-enemy-race input))
  (and (eq? enemy-race 'Terran)
       (let* ([fp (macro-step-input-perception input)]
              [owm (macro-step-input-owm input)]
              [sum (resolve-owm-summary owm)]
              [sig (if (owm-control-signals? owm) owm (owm-build-control-signals owm))]
              [owm-kb (if sum (opponent-world-summary-known-bldg-counts sum) (hasheq))]
              [fp-ec (if (and (frame-perception? fp) (hash? (frame-perception-enemy-counts fp)))
                         (frame-perception-enemy-counts fp)
                         (hasheq))]
              [ts (and (frame-perception? fp) (frame-perception-threat-summary fp))]
              [eb (lambda (s) (max (ht-int owm-kb s 0) (ht-int fp-ec s 0)))]
              [lib-sup (* 3.0 (+ (ht-fl enemy-dist 'liberator 0.0) (ht-fl enemy-dist 'liberator-ag 0.0)))]
              [tank-cnt (+ (ht-fl enemy-dist 'siege-tank 0.0) (ht-fl enemy-dist 'siege-tank-sieged 0.0))]
              [bio-sup (+ (ht-fl enemy-dist 'marine 0.0) (* 2.0 (ht-fl enemy-dist 'marauder 0.0)))]
              [mech-sup (+ (* 3.0 tank-cnt)
                           (* 6.0 (ht-fl enemy-dist 'thor 0.0))
                           (* 2.0 (+ (ht-fl enemy-dist 'hellion 0.0)
                                     (ht-fl enemy-dist 'hellbat 0.0)
                                     (ht-fl enemy-dist 'cyclone 0.0))))])
         (and (= (eb 'fusion-core) 0)
              (not (and ts (threat-summary-capital-air? ts)))
              (<= (ht-fl enemy-dist 'battlecruiser 0.0) 0.05) ; physics: 0 Battlecruisers
              (< lib-sup 12.0) ; physics: < 12.0 Liberator supply (< 4 Liberators)
              (< (owm-signals-capital-air-share sig) 0.10) ; physics: < 10% capital-air belief
              (or (and (>= (eb 'barracks) 3) ; pro-data: >= 3 Barracks without Fusion Core confirms Bio-Tank unless pure Mech army observed
                       (or (>= bio-sup 6.0) (< mech-sup 12.0))) ; physics: >= 6.0 Bio supply required once >= 12.0 Mech supply is seen
                  (and (>= bio-sup 6.0) ; physics: >= 6.0 real Bio supply required so 0-Bio Mech avoids 0.18x Corruptor penalty
                       (>= (+ bio-sup (* 3.0 tank-cnt)) 10.0))))))) ; physics: >= 10.0 Bio-Tank ground supply confirmed

(define (suspect-terran-corner-float? st input #:update-stalemate? [update-stalemate? #f])
  (define enemy-race (macro-step-input-enemy-race input))
  (define frame (macro-step-input-frame input))
  (define fp (macro-step-input-perception input))
  (define owm (macro-step-input-owm input))
  (define sum (resolve-owm-summary owm))
  (define owm-kb (if sum (opponent-world-summary-known-bldg-counts sum) (hasheq)))
  (define fp-ec
    (if (and (frame-perception? fp) (hash? (frame-perception-enemy-counts fp)))
        (frame-perception-enemy-counts fp)
        (hasheq)))
  (define-values (grid-fly-cnt vis-gnd-bldg-cnt vis-army-cnt)
    (if (not (frame-perception? fp))
        (values 0 0 0)
        (let* ([grid (frame-perception-enemy-all-grid fp)]
               [entries (spatial-grid-entries grid)]
               [n (spatial-grid-count grid)])
          (for/fold ([fc 0] [gbc 0] [ac 0]) ([i (in-range n)])
            (define e (vector-ref entries i))
            (cond
              [(or (memq (fp-entry-sym e) FLYING-ENEMY-STRUCT-SYMS-TOP)
                   (and (fp-entry-bldg? e) (fp-entry-air? e)))
               (values (add1 fc) gbc ac)]
              [(fp-entry-bldg? e)  (values fc (add1 gbc) ac)]
              [(fp-entry-combat? e) (values fc gbc (add1 ac))]
              [else                (values fc gbc ac)])))))
  (define flying-bldg?
    (or (> grid-fly-cnt 0)
        (for/or ([fs (in-list FLYING-ENEMY-STRUCT-SYMS-TOP)])
          (> (max (ht-int owm-kb fs 0) (ht-int fp-ec fs 0)) 0))
        (and (opponent-world-model? owm)
             (for/or ([rec (in-hash-values (opponent-world-model-known-bldgs owm))])
               (and (tracked-enemy-bldg-active? rec)
                    (memq (tracked-enemy-bldg-type rec) FLYING-ENEMY-STRUCT-SYMS-TOP))))))
  (define enemy-ths
    (if (frame-perception? fp)
        (filter (lambda (th)
                  (not (and (hash? th)
                            (or (hash-ref th 'flying? #f)
                                (hash-ref th 'is-flying #f)
                                (memq (or (hash-ref th 'type #f) (hash-ref th 'unit-type #f))
                                      FLYING-ENEMY-STRUCT-SYMS-TOP)))))
                (frame-perception-enemy-ths fp))
        '()))
  (define owm-ground-cleared?
    (if (opponent-world-model? owm)
        (null? (owm-confirmed-enemy-base-pts owm))
        (and sum (<= (opponent-world-summary-confirmed-bases sum) 0))))
  (define zero-vis-struct-now?
    (and (frame-perception? fp)
         (null? enemy-ths)
         (= vis-gnd-bldg-cnt 0)
         (= grid-fly-cnt 0)
         (= vis-army-cnt 0)
         owm-ground-cleared?))
  (define since-f0 (and st (hash-ref *zero-enemy-struct-since-table* st #f)))
  (define since-f
    (cond
      [(not zero-vis-struct-now?)
       (when (and update-stalemate? st since-f0) (hash-remove! *zero-enemy-struct-since-table* st))
       #f]
      [(and since-f0 (<= since-f0 frame)) since-f0]
      [else
       (when (and update-stalemate? st) (hash-set! *zero-enemy-struct-since-table* st frame))
       frame]))
  (define island-stalemate-90s?
    (and since-f (>= frame 8064) (>= (- frame since-f) 2016))) ; physics: >= 90.0s (2016f @ 22.4fps) zero-structure stalemate
  (define active-terran-gnd-empire?
    (and (not owm-ground-cleared?)
         (or (pair? enemy-ths)
             (> (+ (ht-int owm-kb 'command-center 0)
                   (ht-int owm-kb 'orbital-command 0)
                   (ht-int owm-kb 'planetary-fortress 0))
                0)
             (and sum (>= (opponent-world-summary-confirmed-bases sum) 2)))
         (or (>= vis-army-cnt 8)
             (and sum (>= (exact->inexact (opponent-world-summary-believed-total-army-value sum)) 800.0))))) ; physics: >= 800 ground army on active bases is addon-swap, not corner-float
  (or (and flying-bldg? (not active-terran-gnd-empire?))
      island-stalemate-90s?
      (and (frame-perception? fp)
           (eq? enemy-race 'Terran)
           (>= frame 8064) ; pro-data: >= 6:00 (8064f) post-opening window for lifted corner check
           (null? enemy-ths)
           (= vis-gnd-bldg-cnt 0)
           (= vis-army-cnt 0)
           owm-ground-cleared?)))

(define (unit-stat-fl sym key default)
  (cond
    [(and (eq? sym 'widow-mine) (memq key '(ground-dps air-dps)))
     4.31] ; physics: LotV Sentinel Missile 125 dmg / 29.0s = 4.31 ground & air DPS
    [else
     (define st (sc2-unit-combat-stats sym))
     (if (hash? st)
         (let ([v (hash-ref st key default)])
           (if (real? v) (exact->inexact v) default))
         default)]))

(define (unit-stat-bool sym key)
  (define st (sc2-unit-combat-stats sym))
  (and (hash? st) (eq? (hash-ref st key #f) #t)))

(define (solver-candidate-unit-syms race)
  (define base (race-combat-unit-syms race))
  (cond
    [(and (eq? race 'Terran) (not (memq 'raven base)))
     (append base '(raven))]
    [(and (eq? race 'Protoss) (not (memq 'warp-prism base)))
     (append base '(warp-prism))]
    [else base]))

;; Effective weapon range of `atk` against `tgt`, accounting for modal siege/payload units
;; and tall Cliff-Walk Colossus air targetability.
(define *eff-eng-range-cache* (make-hasheq))
(define (effective-engagement-range atk tgt)
  (define inner (hash-ref! *eff-eng-range-cache* atk (lambda () (make-hasheq))))
  (hash-ref!
   inner
   tgt
   (lambda ()
     (define tgt-fly? (or (unit-stat-bool tgt 'flying?) (sc2-unit-is-flying-sym? tgt)))
     (define tgt-tall-colossus? (eq? tgt 'colossus))
     (case atk
       [(siege-tank)      (if tgt-fly? 0.0 13.0)] ; physics: Sieged Crucio cannon 13.0t ground range
       [(thor)            (if tgt-fly? 11.0 7.0)] ; physics: 11.0t High Impact Payload air, 7.0t Thor Hammer ground
       [(liberator)       (if tgt-fly? 5.0 10.0)] ; physics: Defender Mode 10.0t ground, 5.0t Lexuga air
       [(lurker)          (if tgt-fly? 0.0 9.0)]  ; physics: Burrowed Lurker 8-10t spines
       [(disruptor)       (if tgt-fly? 0.0 13.5)] ; physics: Purification Nova 13.5t cast reach
       [(viper)           9.0]                    ; physics: Abduct 9.0t / Blinding Cloud 11.0t
       [(infestor)        10.0]                   ; physics: Fungal Growth 10.0t
       [(high-templar)    (if tgt-fly? 9.0 9.0)]  ; physics: Psi Storm 9.0t / Feedback 10.0t
       [(raven)           10.0]                   ; physics: 9t Interference Matrix / 10t Anti-Armor Missile
       [(ghost)           (if tgt-fly? 6.0 10.0)] ; physics: EMP / Steady Targeting 10.0t
       [(ravager)         (if tgt-fly? 0.0 8.0)]  ; physics: 6.0t attack + 9.0t Corrosive Bile
       [else
        (define canon (if (eq? atk 'viking-fighter) 'viking atk))
        (define gr (unit-stat-fl canon 'ground-range 0.0))
        (define ar (unit-stat-fl canon 'air-range 0.0))
        (cond
          [tgt-fly? ar]
          [tgt-tall-colossus? (max gr ar)]
          [else gr])]))))

(define (effective-splash-radius atk)
  (case atk
    [(siege-tank)   1.25] ; physics: Sieged Tank 1.25t splash
    [(lurker)       1.50] ; physics: Lurker linear spine splash
    [(widow-mine)   1.75] ; physics: Sentinel Missile 1.75t splash
    [else
     (define canon (if (eq? atk 'viking-fighter) 'viking atk))
     (unit-stat-fl canon 'splash-radius 0.0)]))

(define *eff-weapon-dps-cache* (make-hasheq))
(define (effective-weapon-dps atk tgt atk-lvl tgt-arm-lvl tgt-sh-lvl)
  (define inner1 (hash-ref! *eff-weapon-dps-cache* atk (lambda () (make-hasheq))))
  (define inner2 (hash-ref! inner1 tgt (lambda () (make-hasheqv))))
  (define lkey (bitwise-ior atk-lvl
                            (arithmetic-shift tgt-arm-lvl 4) ; governor-param: 4-bit upgrade level packing
                            (arithmetic-shift tgt-sh-lvl 8))) ; governor-param: 8-bit shield upgrade packing
  (hash-ref!
   inner2
   lkey
   (lambda ()
     (case atk
       [(siege-tank)
        (+ (* 0.30 (compute-exact-weapon-dps-vs-target 'siege-tank tgt
                                                       #:attacker-upgrades atk-lvl
                                                       #:target-armor-upg tgt-arm-lvl
                                                       #:target-shield-upg tgt-sh-lvl))
           (* 0.70 (compute-exact-weapon-dps-vs-target 'siege-tank-sieged tgt
                                                       #:attacker-upgrades atk-lvl
                                                       #:target-armor-upg tgt-arm-lvl
                                                       #:target-shield-upg tgt-sh-lvl)))]
       [(thor)
        (max (compute-exact-weapon-dps-vs-target 'thor tgt
                                                 #:attacker-upgrades atk-lvl
                                                 #:target-armor-upg tgt-arm-lvl
                                                 #:target-shield-upg tgt-sh-lvl)
             (compute-exact-weapon-dps-vs-target 'thor-ap tgt
                                                 #:attacker-upgrades atk-lvl
                                                 #:target-armor-upg tgt-arm-lvl
                                                 #:target-shield-upg tgt-sh-lvl))]
       [(liberator)
        (+ (* 0.68 (compute-exact-weapon-dps-vs-target 'liberator tgt
                                                       #:attacker-upgrades atk-lvl
                                                       #:target-armor-upg tgt-arm-lvl
                                                       #:target-shield-upg tgt-sh-lvl))
           (* 0.32 (compute-exact-weapon-dps-vs-target 'liberator-ag tgt ; physics: 0.32 stationary Defender circle uptime
                                                       #:attacker-upgrades atk-lvl
                                                       #:target-armor-upg tgt-arm-lvl
                                                       #:target-shield-upg tgt-sh-lvl)))]
       [(widow-mine)
        (min 4.31 ; physics: LotV 29s Sentinel Missile cycle = 125 / 29.0s = 4.31 DPS
             (compute-exact-weapon-dps-vs-target 'widow-mine-burrowed tgt
                                                 #:attacker-upgrades atk-lvl
                                                 #:target-armor-upg tgt-arm-lvl
                                                 #:target-shield-upg tgt-sh-lvl))]
       [(lurker)
        (compute-exact-weapon-dps-vs-target 'lurker-burrowed tgt
                                            #:attacker-upgrades atk-lvl
                                            #:target-armor-upg tgt-arm-lvl
                                            #:target-shield-upg tgt-sh-lvl)]
       [(viking-fighter)
        (compute-exact-weapon-dps-vs-target 'viking tgt
                                            #:attacker-upgrades atk-lvl
                                            #:target-armor-upg tgt-arm-lvl
                                            #:target-shield-upg tgt-sh-lvl)]
       [(void-ray)
        (define base-vr
          (compute-exact-weapon-dps-vs-target 'void-ray tgt
                                              #:attacker-upgrades atk-lvl
                                              #:target-armor-upg tgt-arm-lvl
                                              #:target-shield-upg tgt-sh-lvl))
        (define armored-air-tgt?
          (memq tgt '(battlecruiser tempest carrier void-ray brood-lord viking viking-fighter corruptor
                      liberator liberator-ag)))
        (if armored-air-tgt?
            (+ base-vr 9.0) ; physics: Prismatic Alignment +6 vs Armored air / 0.36s (~55% active duty cycle)
            base-vr)]
       [else
        (compute-exact-weapon-dps-vs-target atk tgt
                                            #:attacker-upgrades atk-lvl
                                            #:target-armor-upg tgt-arm-lvl
                                            #:target-shield-upg tgt-sh-lvl)]))))

(define *upg-substr-rx-cache* (make-hash))
(define (upgrade-level-from-syms upgs substr)
  (define rx
    (hash-ref! *upg-substr-rx-cache* substr (lambda () (regexp (regexp-quote substr)))))
  (for/fold ([best 0]) ([u (in-list (if (list? upgs) upgs '()))] #:when (symbol? u))
    (define s (symbol->string u))
    (define len (string-length s))
    (if (and (> len 0) (regexp-match? rx s))
        (case (string-ref s (sub1 len))
          [(#\3) (max best 3)]
          [(#\2) (max best 2)]
          [(#\1) (max best 1)]
          [else best])
        best)))

;; Computes sum of mineral + lambda_G * gas across unstarted prerequisites of `u`.
(define (unbuilt-prereq-cost u ready-bldgs total-bldgs units r-upgs p-upgs lam-g)
  (define visited (make-hasheq))
  (define (sum-missing sym depth)
    (cond
      [(or (> depth 4) (hash-ref visited sym #f)) 0.0]
      [else
       (hash-set! visited sym #t)
       (define node (lookup-sc2-tech-node sym))
       (if (not node)
           0.0
           (for/fold ([acc 0.0]) ([p (in-list (sc2-tech-node-prereqs node))])
             (if (tech-satisfied? p ready-bldgs total-bldgs units r-upgs p-upgs 1)
                 acc
                 (let ([pn (lookup-sc2-tech-node p)])
                   (+ acc
                      (if pn
                          (+ (exact->inexact (sc2-tech-node-min-cost pn))
                             (* lam-g (exact->inexact (sc2-tech-node-gas-cost pn))))
                          0.0)
                      (sum-missing p (add1 depth)))))))]))
  (sum-missing u 0))

;; Computes total construction time (Faster seconds) across unstarted prerequisites of `u`.
(define (unbuilt-prereq-build-sec u ready-bldgs total-bldgs units r-upgs p-upgs)
  (define visited (make-hasheq))
  (define (sum-sec sym depth)
    (cond
      [(or (> depth 4) (hash-ref visited sym #f)) 0.0]
      [else
       (hash-set! visited sym #t)
       (define node (lookup-sc2-tech-node sym))
       (if (not node)
           0.0
           (for/fold ([acc 0.0]) ([p (in-list (sc2-tech-node-prereqs node))])
             (if (tech-satisfied? p ready-bldgs total-bldgs units r-upgs p-upgs 1)
                 acc
                 (let ([pn (lookup-sc2-tech-node p)])
                   (+ acc
                      (if pn (/ (exact->inexact (sc2-tech-node-build-frames pn)) SC2-FASTER-FPS) 0.0)
                      (sum-sec p (add1 depth)))))))]))
  (sum-sec u 0))

;; Computes total Vespene cost across unstarted prerequisites of `u`.
(define (unbuilt-prereq-gas u ready-bldgs total-bldgs units r-upgs p-upgs)
  (define visited (make-hasheq))
  (define (sum-gas sym depth)
    (cond
      [(or (> depth 4) (hash-ref visited sym #f)) 0.0]
      [else
       (hash-set! visited sym #t)
       (define node (lookup-sc2-tech-node sym))
       (if (not node)
           0.0
           (for/fold ([acc 0.0]) ([p (in-list (sc2-tech-node-prereqs node))])
             (if (tech-satisfied? p ready-bldgs total-bldgs units r-upgs p-upgs 1)
                 acc
                 (let ([pn (lookup-sc2-tech-node p)])
                   (+ acc
                      (if pn (exact->inexact (sc2-tech-node-gas-cost pn)) 0.0)
                      (sum-gas p (add1 depth)))))))]))
  (sum-gas u 0))

;; Computes `(values avail-m avail-g net-m-rate net-g-rate tau-horizon lam-m lam-g)`:
;;   - `net-g-rate` subtracts already-reserved/committed Vespene drain (`>= 0.5 G/s` floor);
;;   - `tau-horizon` scales continuously from `8.0s` under active home/midmap threat up to `32.0s` in peaceful states;
;;   - `lam-m`, `lam-g` represent shadow prices of minerals and Vespene.
(define (compute-funding-wait-horizon input
                                      #:ledger [ledger #f]
                                      #:we-plan [we-plan #f]
                                      #:m-rate-sec [m-rate-sec 10.0]
                                      #:g-rate-sec [g-rate-sec 3.0])
  (define rdy (macro-step-input-ready-bldg-counts input))
  (define fp (macro-step-input-perception input))
  (define owm (macro-step-input-owm input))
  (define sum (resolve-owm-summary owm))
  (define sig (if (owm-control-signals? owm) owm (owm-build-control-signals owm)))
  (define avail-m
    (exact->inexact
     (max 0 (if ledger (resource-ledger-avail-min ledger) (macro-step-input-minerals input)))))
  (define avail-g
    (exact->inexact
     (max 0 (if ledger (resource-ledger-avail-gas ledger) (macro-step-input-gas input)))))
  (define eff-m-rate (if ledger (resource-ledger-m-rate-sec ledger) m-rate-sec))
  (define eff-g-rate (if ledger (resource-ledger-g-rate-sec ledger) g-rate-sec))
  (define-values (res-m-drain res-g-drain)
    (if ledger
        (for/fold ([md 0.0] [gd 0.0]) ([r (in-list (resource-ledger-reservations ledger))])
          (define rq (ledger-reservation-req r))
          (define eta (max 8.0 (ledger-reservation-eta-fund-sec r))) ; physics: >= 8.0s reservation amortization window
          (values (+ md (/ (exact->inexact (max 0 (ledger-request-min-cost rq))) eta))
                  (+ gd (/ (exact->inexact (max 0 (ledger-request-gas-cost rq))) eta))))
        (values 0.0 0.0)))
  (define busy-gas-slots
    (if ledger
        (let ([rdy-tech (+ (ht-int rdy 'factory-techlab)
                           (ht-int rdy 'starport-techlab)
                           (ht-int rdy 'starport-reactor)
                           (ht-int rdy 'robotics-facility)
                           (ht-int rdy 'stargate))]
              [open-tech (+ (ledger-open-slot-count ledger 'factory-techlab)
                            (ledger-open-slot-count ledger 'starport-techlab)
                            (ledger-open-slot-count ledger 'starport-reactor)
                            (ledger-open-slot-count ledger 'robotics-facility)
                            (ledger-open-slot-count ledger 'stargate))])
          (max 0 (- rdy-tech open-tech)))
        0))
  (define busy-g-drain
    (if (< avail-g 150.0) ; physics: < 150G tight Vespene pool accounts for active tech-slot rollover drain
        (* 0.85 (exact->inexact busy-gas-slots)) ; physics: ~0.85 G/s residual rollover commitment per busy tech slot
        0.0))
  (define net-m-rate (max 1.0 (- eff-m-rate res-m-drain))) ; physics: >= 1.0 M/s floor
  (define net-g-rate (max 0.5 (- eff-g-rate res-g-drain busy-g-drain))) ; physics: >= 0.5 G/s floor

  (define workers
    (+ (macro-step-input-mineral-harvesters input)
       (macro-step-input-gas-harvesters input)))
  (define ally-sup
    (cond
      [(worker-expand-plan? we-plan) (worker-expand-plan-ally-army-supply we-plan)]
      [(and (frame-perception? fp) (> (fp-ally-army-supply fp) 0.0))
       (exact->inexact (fp-ally-army-supply fp))]
      [else (max 0.0 (exact->inexact (- (macro-step-input-supply-used input) workers)))]))
  (define imm-home
    (cond
      [(worker-expand-plan? we-plan) (worker-expand-plan-imminent-home-threat we-plan)]
      [else
       (define-values (hv34 _hv18 _hs34 real-ht?)
         (fp-inner-home-threat-values fp (macro-step-input-anchors-xy input)))
       (if real-ht?
           (tanh (/ hv34 (max 200.0 (+ (* 52.5 ally-sup) 150.0)))) ; physics: normalized home threat
           0.0)]))
  (define imm-enemy-sup
    (exact->inexact
     (max (owm-control-signals-imminent-reachable-supply sig)
          (if sum (opponent-world-summary-imminent-reachable-supply sum) 0))))
  (define midmap-thr
    (tanh (/ imm-enemy-sup (max 8.0 (+ ally-sup 4.0))))) ; physics: normalized midmap reachable supply threat
  (define safety-gap
    (if (and (worker-expand-plan? we-plan)
             (> (worker-expand-plan-army-safety-floor we-plan) 0.0))
        (clamp-fl (/ (- (worker-expand-plan-army-safety-floor we-plan) ally-sup)
                     (max 8.0 (worker-expand-plan-army-safety-floor we-plan)))
                  0.0 1.0)
        0.0))
  (define theta-thr
    (clamp-fl (max imm-home (* 0.70 midmap-thr) (* 0.60 safety-gap)) 0.0 1.0)) ; governor-param: combined threat [0..1]
  (define tau-horizon
    (+ CC-FUND-HORIZON-MIN-SEC
       (* (- CC-FUND-HORIZON-MAX-SEC CC-FUND-HORIZON-MIN-SEC)
          (- 1.0 theta-thr))))

  (define-values (active-rdy-g _pend-g _occ-g)
    (active-geyser-counts-for-input input))
  (define potential-g-rate
    (max eff-g-rate
         (* MACRO-GAS-RATE-PER-WORKER-SEC (exact->inexact (* 2 (min 2 active-rdy-g)))))) ; physics: potential inflow on active geysers
  (define raw-lam-g
    (compute-dynamic-gas-shadow-price (inexact->exact (floor avail-m))
                                      (inexact->exact (floor avail-g))
                                      #:mineral-rate eff-m-rate
                                      #:gas-rate potential-g-rate))
  (define lam-g
    (if (and (>= active-rdy-g 2)
             (or (>= avail-g 60.0) (< avail-m 600.0))) ; physics: < 60G with >= 600M surplus reflects real gas bottleneck
        (min 2.35 raw-lam-g) ; physics: active geysers prevent permanent 4.0x gas shadow freeze in balanced macro
        (min 3.10 raw-lam-g))) ; physics: allow elevated gas shadow price when gas-starved under high mineral bank
  (define lam-m
    (/ 1.0 (+ 1.0 (/ (max 0.0 (- avail-m 800.0)) 1600.0)))) ; physics: mineral shadow price decays smoothly only above 800M bank surplus

  (values avail-m avail-g net-m-rate net-g-rate tau-horizon lam-m lam-g))

(define (funding-wait-sec cmd-m cmd-g avail-m avail-g net-m-rate net-g-rate)
  (max (/ (max 0.0 (- (exact->inexact cmd-m) avail-m)) (max 1.0 net-m-rate))
       (/ (max 0.0 (- (exact->inexact cmd-g) avail-g)) (max 0.5 net-g-rate))))

(define (funding-discount-weight dt-fund tau-horizon)
  (define dt-eff (max 0.0 (- (exact->inexact dt-fund) 4.0))) ; physics: 4.0s single worker harvest trip deadband avoids sub-cycle jitter
  (exp (- (/ dt-eff (max 1.0 tau-horizon)))))

(define (acute-home-siege-active? input we-plan)
  (define fp (macro-step-input-perception input))
  (define-values (_hv34 _hv18 _hs34 real-ht?)
    (fp-inner-home-threat-values fp (macro-step-input-anchors-xy input)))
  (define posture (if (worker-expand-plan? we-plan) (worker-expand-plan-posture we-plan) 'macro))
  (define s-safe (if (worker-expand-plan? we-plan) (worker-expand-plan-army-safety-floor we-plan) 0.0))
  (define workers
    (+ (macro-step-input-mineral-harvesters input)
       (macro-step-input-gas-harvesters input)))
  (define ally-sup
    (if (worker-expand-plan? we-plan)
        (worker-expand-plan-ally-army-supply we-plan)
        (max 0.0 (exact->inexact (- (macro-step-input-supply-used input) workers)))))
  (define imm-h
    (if (worker-expand-plan? we-plan)
        (worker-expand-plan-imminent-home-threat we-plan)
        (if real-ht? 0.50 0.0))) ; governor-param: 0.50 active home-siege threat when invaders are inside perimeter
  (and (or real-ht?
           (> imm-h 0.20) ; governor-param: > 0.20 normalized imminent home threat
           (memq posture '(defend-worker-rush defend-rush)))
       (> s-safe 0.0)
       (< ally-sup (* 0.80 (max 6.0 s-safe))))) ; governor-param: < 0.80 * s_safe marks acute under-army home siege

(define (siege-build-time-penalty-sec input we-plan u rdy tot units r-upgs p-upgs)
  (if (not (acute-home-siege-active? input we-plan))
      0.0
      (let* ([node (lookup-sc2-tech-node u)]
             [build-sec (if node (/ (exact->inexact (sc2-tech-node-build-frames node)) SC2-FASTER-FPS) 0.0)]
             [reactor-u? (memq u '(marine reaper hellion widow-mine medivac viking-fighter liberator))]
             [eff-bsec (if reactor-u? (* 0.55 build-sec) build-sec)] ; physics: Reactor halves effective per-defender build delay
             [prereq-sec (unbuilt-prereq-build-sec u rdy tot units r-upgs p-upgs)]
             [imm-h (if (worker-expand-plan? we-plan)
                        (clamp-fl (worker-expand-plan-imminent-home-threat we-plan) 0.35 1.0) ; governor-param: [0.35..1.0] siege urgency
                        0.65)]) ; governor-param: 0.65 default siege urgency
        (* (+ 0.50 (* 0.50 imm-h))
           (max 0.0 (- (+ eff-bsec prereq-sec) 22.0)))))) ; physics: > 22.0s lead time discounted exponentially under active home siege

(define PURE-SUPPORT-OR-CASTER-SYMS
  (hasheq 'medivac #t 'raven #t 'ghost #t
          'sentry #t 'high-templar #t 'disruptor #t 'warp-prism #t 'oracle #t
          'viper #t 'infestor #t))

(define SIEGE-TARGET-SYMS
  (hasheq 'siege-tank #t 'siege-tank-sieged #t 'liberator #t 'liberator-ag #t
          'colossus #t 'tempest #t 'carrier #t 'battlecruiser #t 'disruptor #t
          'immortal #t 'archon #t
          'lurker #t 'lurker-burrowed #t 'brood-lord #t
          'planetary-fortress #t 'photon-cannon #t 'shield-battery #t 'bunker #t 'spine-crawler #t))

(define CASTER-OR-SHIELDED-TARGET-SYMS
  (hasheq 'queen #t 'infestor #t 'viper #t 'high-templar #t 'archon #t
          'sentry #t 'oracle #t 'ghost #t 'raven #t 'stalker #t 'immortal #t
          'colossus #t 'tempest #t 'carrier #t 'void-ray #t 'zealot #t 'adept #t))

;; Returns hash `unit-sym -> raw-physics-score` across all combat units of `race`.
(define (score-candidate-combat-units input enemy-dist
                                      #:m-rate-sec [m-rate-sec 10.0]
                                      #:g-rate-sec [g-rate-sec 3.0]
                                      #:goals [goals #f]
                                      #:ledger [ledger #f]
                                      #:we-plan [we-plan #f])
  (define race (macro-step-input-race input))
  (define rdy (macro-step-input-ready-bldg-counts input))
  (define tot (macro-step-input-total-bldg-counts input))
  (define units (macro-step-input-unit-counts input))
  (define r-upgs (macro-step-input-researched-upgrades input))
  (define p-upgs (macro-step-input-pending-upgrades input))
  (define owm (macro-step-input-owm input))
  (define anchors-ht (macro-step-input-anchors-xy input))
  (define e-upgs
    (remove-duplicates
     (append (owm-calibrated-upgrades owm)
             (if (and (hash? owm) (list? (hash-ref owm 'upgrades #f)))
                 (hash-ref owm 'upgrades)
                 '())
             (if (and (hash? anchors-ht) (list? (hash-ref anchors-ht 'enemy-upgrades #f)))
                 (hash-ref anchors-ht 'enemy-upgrades)
                 '()))))

  (define ally-atk-lvl
    (max (upgrade-level-from-syms r-upgs "weapon")
         (upgrade-level-from-syms r-upgs "attack")))
  (define ally-arm-lvl
    (max (upgrade-level-from-syms r-upgs "armor")
         (upgrade-level-from-syms r-upgs "plating")))
  (define ally-sh-lvl (upgrade-level-from-syms r-upgs "shield"))
  (define t-inf-atk-lvl (upgrade-level-from-syms r-upgs "infantry-weapons"))
  (define t-inf-arm-lvl (upgrade-level-from-syms r-upgs "infantry-armor"))
  (define t-veh-atk-lvl (upgrade-level-from-syms r-upgs "vehicle-weapons"))
  (define t-shp-atk-lvl (upgrade-level-from-syms r-upgs "ship-weapons"))
  (define t-mech-arm-lvl (upgrade-level-from-syms r-upgs "vehicle-and-ship-plating"))
  (define eff-bldgs-sc (if (and (hash? tot) (> (hash-count tot) 0)) tot rdy))
  (define n-rax-sc (count-equivalent-structures eff-bldgs-sc 'barracks))
  (define n-fac-sc (count-equivalent-structures eff-bldgs-sc 'factory))
  (define all-ally-upgs-sc (append (if (list? r-upgs) r-upgs '()) (if (list? p-upgs) p-upgs '())))
  (define inf-upg-cnt-sc
    (for/sum ([up (in-list '(stimpack combat-shield concussive-shells personal-cloaking
                             terran-infantry-weapons-1 terran-infantry-weapons-2 terran-infantry-weapons-3
                             terran-infantry-armor-1 terran-infantry-armor-2 terran-infantry-armor-3))])
      (if (memq up all-ally-upgs-sc) 1 0)))
  (define veh-upg-cnt-sc
    (for/sum ([up (in-list '(infernal-pre-igniter drilling-claws
                             terran-vehicle-weapons-1 terran-vehicle-weapons-2 terran-vehicle-weapons-3
                             terran-vehicle-and-ship-plating-1 terran-vehicle-and-ship-plating-2 terran-vehicle-and-ship-plating-3))])
      (if (memq up all-ally-upgs-sc) 1 0)))
  (define terran-bio-backbone-sc?
    (and (eq? race 'Terran)
         (>= n-rax-sc 3) ; pro-data: >= 3 Barracks marks committed Bio production infrastructure
         (or (> n-rax-sc (* 2 (max 1 n-fac-sc))) ; physics: > 2:1 Barracks-to-Factory throughput ratio
             (>= (- inf-upg-cnt-sc veh-upg-cnt-sc) 2)))) ; pro-data: >= 2 net Infantry upgrades ahead of Vehicle upgrades
  (define enemy-atk-lvl
    (max (upgrade-level-from-syms e-upgs "weapon")
         (upgrade-level-from-syms e-upgs "attack")
         (if (hash? anchors-ht) (ht-int anchors-ht 'enemy-max-atk-upg 0) 0)))
  (define enemy-arm-lvl
    (max (upgrade-level-from-syms e-upgs "armor")
         (upgrade-level-from-syms e-upgs "plating")
         (if (hash? anchors-ht) (ht-int anchors-ht 'enemy-max-arm-upg 0) 0)))
  (define enemy-sh-lvl
    (max (upgrade-level-from-syms e-upgs "shield")
         (if (hash? anchors-ht) (ht-int anchors-ht 'enemy-max-shd-upg 0) 0)))

  (define-values (avail-m avail-g net-m-rate net-g-rate tau-horizon lam-m lam-g)
    (compute-funding-wait-horizon input
                                  #:ledger ledger
                                  #:we-plan we-plan
                                  #:m-rate-sec m-rate-sec
                                  #:g-rate-sec g-rate-sec))
  (define pinch-mult
    (compute-supply-pinch-multiplier (macro-step-input-supply-used input)))
  (define lam-s (* 32.0 pinch-mult)) ; physics: 0 below 172 supply, up to 32 cost/supply at maxout
  (define bilat-sc (extract-bilateral-attrition input))
  (define sc-own-60s-lost (ht-fl bilat-sc 'own-recent-60s-lost-val 0.0))
  (define sc-roll-60s-ratio (ht-fl bilat-sc 'rolling-60s-trade-ratio 1.0))
  (define sc-attrition-equalizer?
    (and (>= sc-own-60s-lost CC-ATTRITION-BLEED-LOST-VAL)
         (< sc-roll-60s-ratio CC-ATTRITION-BLEED-MAX-RATIO)))
  (define sc-bleed-severity
    (if sc-attrition-equalizer?
        (* (clamp-fl (/ sc-own-60s-lost 1000.0) 0.75 1.60) ; physics: 750..1600 rolling-60s lost resource severity
           (clamp-fl (/ (- CC-ATTRITION-BLEED-MAX-RATIO sc-roll-60s-ratio) 0.45) 0.25 1.0)) ; governor-param: <0.55x trade deficit severity
        0.0))

  ;; Enemy cost-weighted shares & structural feature shares (excluding 0-weapon detectors & transports)
  (define armed-e-val
    (for/fold ([acc 0.0]) ([(e cnt) (in-hash enemy-dist)])
      (if (hash-ref WEAPONLESS-SUPPORT-FLYER-SYMS e #f)
          acc
          (+ acc (* cnt (exact->inexact (max 25 (enemy-combat-unit-value e))))))))
  (define tot-e-val armed-e-val)

  (cond
    [(<= armed-e-val 1e-6)
     ;; Zero armed enemy units (e.g. only Observers/Prisms/Medivacs): let `base-comp` prior govern cleanly
     (hasheq)]
    [else
     (define deathball-siege-mass?
       (or (>= (+ (ht-fl enemy-dist 'immortal 0.0) (ht-fl enemy-dist 'archon 0.0)) 3.0) ; pro-data: >= 3 Immortal/Archon anchors form siege front
           (and (>= (+ (ht-fl enemy-dist 'immortal 0.0) (ht-fl enemy-dist 'archon 0.0)) 1.0)
                (or (>= tot-e-val 1400.0) ; physics: >= 1400 enemy army value marks ranged/splash deathball
                    (> (+ (ht-fl enemy-dist 'colossus 0.0)
                          (ht-fl enemy-dist 'high-templar 0.0)
                          (ht-fl enemy-dist 'disruptor 0.0)
                          (ht-fl enemy-dist 'tempest 0.0)
                          (ht-fl enemy-dist 'carrier 0.0))
                       0.0)
                    (>= (ht-fl enemy-dist 'stalker 0.0) 6.0))))) ; pro-data: >= 6 Stalkers + Immortal/Archon forms deathball
     (define-values (clump-cnt siege-val gnd-siege-val cap-air-val caster-sh-val bio-heavy-val queen-val aa-val air-val ground-val ravager-bile-val colossus-val emp-sh-val tvp-bio-psi-val)
       (for/fold ([cc 0.0] [sv 0.0] [gsv 0.0] [cav 0.0] [csv 0.0] [bhv 0.0] [qv 0.0] [aav 0.0] [av 0.0] [gv 0.0] [rbv 0.0] [colv 0.0] [esv 0.0] [tbv 0.0])
                 ([(e cnt) (in-hash enemy-dist)])
         (define weaponless-flyer? (hash-ref WEAPONLESS-SUPPORT-FLYER-SYMS e #f))
         (define v (* cnt (exact->inexact (max 25 (enemy-combat-unit-value e)))))
         (define rad (unit-stat-fl e 'radius 0.625))
         (define fly? (or (unit-stat-bool e 'flying?) (sc2-unit-is-flying-sym? e)))
         (define is-siege?
           (and (hash-ref SIEGE-TARGET-SYMS e #f)
                (or (not (memq e '(immortal archon)))
                    deathball-siege-mass?)))
         (define is-cap-air? (memq e '(tempest carrier battlecruiser brood-lord mothership)))
         (define can-aa? (> (unit-stat-fl e 'air-dps 0.0) 0.0))
         (define is-bile-tgt?
           (memq e '(immortal sentry siege-tank siege-tank-sieged colossus archon lurker lurker-burrowed
                     liberator liberator-ag photon-cannon shield-battery planetary-fortress bunker spine-crawler)))
         (define is-bio-heavy?
           (and (or (memq e '(infestor viper lurker lurker-burrowed ultralisk brood-lord))
                    (and (eq? e 'queen) (>= (ht-fl enemy-dist 'queen 0.0) 5.0))) ; pro-data: >= 5 Queens marks mass-Queen Snipe target vs routine inject Queens
                (>= (unit-stat-fl e 'max-hp 0.0) 90.0))) ; physics: >= 90 HP Biological Steady Targeting target
         (define emp-sh-mult
           (cond
             [weaponless-flyer? 0.0]
             [(eq? e 'archon) 1.65] ; physics: 350-shield Archon loses ~97% EHP to AoE EMP Rounds
             [(memq e '(high-templar sentry)) 1.50] ; physics: instant 100-energy caster + shield strip
             [(eq? e 'immortal) 1.25] ; physics: 100-shield strip before Immortal Barrier triggers
             [(memq e '(zealot stalker adept dark-templar disruptor colossus)) 1.00] ; physics: clumped Protoss shield mass
             [(> (unit-stat-fl e 'max-shield 0.0) 0.0) 0.75]
             [else 0.0]))
         (define tvp-bio-psi-mult
           (case e
             [(high-templar) 1.00] ; physics: Biological + Psionic Steady Targeting one-shot
             [(archon)       0.85] ; physics: Psionic high-value anchor
             [(zealot)       0.65] ; physics: Biological + Light C-10 & Snipe charger target
             [(adept)        0.55] ; physics: Biological + Light target
             [else           0.0]))
         (define med-type-pack
           (if (and (not fly?)
                    (<= rad 0.90)
                    (not (hash-ref PURE-SUPPORT-OR-CASTER-SYMS e #f))
                    (> cnt 5.0)) ; physics: > 5 frontline medium bodies begin clumping in AoE
               (* cnt (clamp-fl (/ (- cnt 4.0) 8.0) 0.25 0.75)) ; physics: smooth ramp 5->12 bodies up to 0.75
               0.0))
         (values (+ cc (if (and (not weaponless-flyer?) (<= rad 0.625)) cnt med-type-pack)) ; physics: <= 0.625t swarm + frontline medium clump
                 (+ sv (if is-siege? v 0.0))
                 (+ gsv (if (and is-siege? (not fly?)) v 0.0))
                 (+ cav (if is-cap-air? v 0.0))
                 (+ csv (if (and (not weaponless-flyer?) (hash-ref CASTER-OR-SHIELDED-TARGET-SYMS e #f)) v 0.0))
                 (+ bhv (if is-bio-heavy? v 0.0))
                 (+ qv (if (eq? e 'queen) v 0.0))
                 (+ aav (if can-aa? v 0.0))
                 (+ av (if (and fly? (not weaponless-flyer?)) v 0.0))
                 (+ gv (if (or fly? weaponless-flyer?) 0.0 v))
                 (+ rbv (if is-bile-tgt? v 0.0))
                 (+ colv (if (eq? e 'colossus) v 0.0))
                 (+ esv (* v emp-sh-mult))
                 (+ tbv (* v tvp-bio-psi-mult)))))

     (define siege-share (/ siege-val tot-e-val))
     (define gnd-siege-share (/ gnd-siege-val tot-e-val))
     (define air-or-tall-siege-share (/ (+ (- siege-val gnd-siege-val) colossus-val) tot-e-val))
     (define emp-shield-share (/ emp-sh-val tot-e-val))
     (define tvp-bio-psi-share (/ tvp-bio-psi-val tot-e-val))
     (define cap-air-val-share (/ cap-air-val tot-e-val))
     (define caster-sh-share (/ caster-sh-val tot-e-val))
     (define bio-heavy-share (/ bio-heavy-val tot-e-val))
     (define queen-sustain-share
       (if (>= (ht-fl enemy-dist 'queen 0.0) 5.0) ; pro-data: >= 5 Queens exceeds 1-per-base Inject duty -> mass Transfuse Queen comp
           (/ queen-val tot-e-val)
           0.0))
     (define enemy-aa-share (/ aa-val tot-e-val))
     (define ravager-bile-share (/ ravager-bile-val tot-e-val))
     (define ht-storm-ready-mult
       (cond
         [(or (memq 'psi-storm r-upgs) (memq 'psistorm-tech r-upgs)) 1.00] ; physics: Psi Storm researched gives 100% AoE capability
         [(or (memq 'psi-storm p-upgs) (memq 'psistorm-tech p-upgs)) 0.50] ; physics: Psi Storm researching allows pre-warp energy banking
         [(>= queen-sustain-share 0.25) 0.75] ; physics: Feedback + Storm pipeline directly counters Transfuse Queen balls
         [else 0.05])) ; physics: unresearched High Templar lacks Storm until researched or merged into Archon
     (define enemy-ranged-aa-dps
       (for/fold ([aad 0.0]) ([(e cnt) (in-hash enemy-dist)])
         (define ad (unit-stat-fl e 'air-dps 0.0))
         (if (> ad 0.0)
             (let ([rate-mult
                    (cond
                      [(and (eq? e 'marine)
                            (or (memq 'stimpack e-upgs)
                                (>= enemy-atk-lvl 1)
                                (>= cnt 16.0))) ; physics: >= 16 Marine ball or upgraded Bio fires at Stimpack rate
                       1.40] ; physics: Stimpack +50% attack rate with combat shield uptime
                      [(eq? e 'thor)   1.30] ; physics: Javelin / High Impact anti-air splash & range concentration
                      [(eq? e 'archon) 1.25] ; physics: Psionic Shockwave air splash vs clumped flyers
                      [else            1.00])])
               (+ aad (* cnt ad rate-mult)))
             aad)))
     (define enemy-aa-dps-per-res (/ enemy-ranged-aa-dps (max 200.0 tot-e-val))) ; physics: >= 200.0 resource denominator floor
     (define e-tempest-cnt-sc (ht-fl enemy-dist 'tempest 0.0))
     (define armored-cap-aa-dps-sc
       (+ (* e-tempest-cnt-sc (unit-stat-fl 'tempest 'air-dps 0.0))
          (* (ht-fl enemy-dist 'battlecruiser 0.0) (unit-stat-fl 'battlecruiser 'air-dps 0.0))))
     (define armored-cap-aa-share-sc
       (if (> enemy-ranged-aa-dps 1e-6)
           (clamp-fl (/ armored-cap-aa-dps-sc enemy-ranged-aa-dps) 0.0 1.0)
           0.0)) ; physics: share of enemy AA from slow Armored capital ships (Tempest/BC) vs hitscan Marine/Hydra
     (define non-cap-ground-aa-share
       (max 0.0 (- 1.0 (* 0.90 cap-air-val-share)))) ; physics: air-to-air parity holds vs capital fleets, ground AA focus-fires short flyers
     (define aa-density-excess (max 0.0 (- enemy-aa-dps-per-res 0.035))) ; physics: <= 0.035 AA DPS/res (e.g. unescorted Tanks) deals negligible AA
     (define aa-volley-saturation
       (clamp-fl (/ (max 0.0 (- enemy-ranged-aa-dps 140.0)) 260.0) 0.0 2.50)) ; physics: > 140 ranged AA DPS concentrates instant focus volleys
     (define flyer-aa-focus-load
       (* non-cap-ground-aa-share
          (+ (* 12.0 aa-density-excess)
             (* 0.85 aa-volley-saturation)))) ; physics: continuous Lanchester ranged-AA focus concentration
     (define light-gnd-val-sc
       (for/fold ([lv 0.0]) ([(e cnt) (in-hash enemy-dist)])
         (if (memq e '(zergling marine zealot adept reaper hellion hydralisk baneling sentry high-templar dark-templar))
             (+ lv (* cnt (exact->inexact (max 25 (enemy-combat-unit-value e)))))
             lv)))
     (define light-gnd-share-sc (/ light-gnd-val-sc (max 1.0 ground-val)))
     (define clump-factor (clamp-fl (/ clump-cnt 14.0) 0.0 2.40)) ; physics: packed swarm AoE target count
     (define clump-share (clamp-fl (/ clump-cnt 18.0) 0.0 1.0))
     (define g-zone-mod
       (if (and (goal-activations? goals) (>= tot-e-val 900.0)) ; physics: >= 900 enemy army value engages midgame zone modulation
           (+ 0.95 (* 0.15 (max (goal-activations-army goals) (goal-activations-hold goals)))) ; governor-param: neural zone-control modulation
           1.0))

     ;; Allied bio supply, frontline/splash mass & current unit shares for diminishing coverage
     (define cand-syms (solver-candidate-unit-syms race))
     (define bio-sup
       (+ (* 1.0 (ht-int units 'marine))
          (* 2.0 (ht-int units 'marauder))
          (* 2.0 (ht-int units 'ghost))))
     (define live-medivacs (ht-int units 'medivac))
     (define live-ravens (count-equivalent-units units 'raven))
     (define live-prisms (count-equivalent-units units 'warp-prism))
     (define ally-frontline-val
       (for/fold ([fv 0.0]) ([fu (in-list '(zealot stalker adept sentry immortal
                                            marine marauder hellbat
                                            zergling roach ravager hydralisk))])
         (+ fv (* (exact->inexact (count-equivalent-units units fu))
                  (exact->inexact (max 25 (sc2-combat-unit-resource-value fu))))))) ; physics: >= 25 combat value floor
     (define ally-splash-val
       (for/fold ([sv0 0.0]) ([su (in-list '(colossus high-templar archon disruptor
                                             siege-tank lurker baneling))])
         (+ sv0 (* (exact->inexact (count-equivalent-units units su))
                   (exact->inexact (max 75 (sc2-combat-unit-resource-value su))))))) ; physics: >= 75 splash value floor
     (define target-splash-val
       (max 500.0 (* 0.35 (+ ally-frontline-val (* 65.0 clump-cnt))))) ; physics: target AoE splash ~35% of frontline+clump mass
     (define splash-unsat
       (exp (- (/ ally-splash-val target-splash-val))))
     (define splash-clump-demand
       (clamp-fl (/ (- clump-cnt CC-SPLASH-CLUMP-MIN-BODIES) 16.0) 0.0 1.35)) ; physics: smooth ramp 4->25 enemy bodies
     (define splash-frontline-mult
       (+ 1.0 (* 0.65 (tanh (/ ally-frontline-val 900.0))))) ; physics: frontline buffer multiplies backline AoE survival
     (define core-robo-ready?
       (>= (+ (count-equivalent-units units 'immortal)
              (count-equivalent-units units 'colossus)
              (count-equivalent-units units 'disruptor)
              (count-equivalent-units units 'archon)
              (count-equivalent-units units 'tempest))
           2)) ; physics: >= 2 core anchors established before Warp Prism support
     (define n-warpgates (count-equivalent-structures rdy 'gateway))
     (define r-bases-est
       (max 1
            (case race
              [(Zerg)    (count-equivalent-structures rdy 'hatchery)]
              [(Protoss) (count-equivalent-structures rdy 'nexus)]
              [else      (count-equivalent-structures rdy 'command-center)])))
     (define tot-ally-sup
       (max 4.0
            (for/fold ([s 0.0]) ([u (in-list cand-syms)])
              (define-values (_cm _cg usup)
                (unit-cumulative-cost-supply (if (eq? u 'viking-fighter) 'viking u)))
              (+ s (* usup (exact->inexact (count-equivalent-units units u)))))))
     (define ally-non-caster-combat-sup
       (for/fold ([s 0.0]) ([au (in-list cand-syms)]
                            #:when (not (hash-ref PURE-SUPPORT-OR-CASTER-SYMS au #f)))
         (define-values (_cm _cg usup)
           (unit-cumulative-cost-supply (if (eq? au 'viking-fighter) 'viking au)))
         (+ s (* (max 0.5 usup) (exact->inexact (count-equivalent-units units au))))))
     (define enemy-gnd-aa-val-sc
       (for/fold ([v 0.0]) ([(e cnt) (in-hash enemy-dist)])
         (if (memq e '(stalker marine hydralisk queen archon ghost cyclone thor))
             (+ v (* cnt (exact->inexact (max 25 (enemy-combat-unit-value e)))))
             v)))
     (define enemy-gnd-aa-share-sc (/ enemy-gnd-aa-val-sc (max 1.0 tot-e-val)))
     (define posture-sc (and (worker-expand-plan? we-plan) (worker-expand-plan-posture we-plan)))
     (define defend-rush-sc? (memq posture-sc '(defend-rush defend-worker-rush)))
     (define sentry-sup-sc (* 2.0 (exact->inexact (count-equivalent-units units 'sentry)))) ; sc2-constant: 2.0 supply per Sentry
     (define sentry-target-ratio-sc
       (if defend-rush-sc?
           (* 0.08 (clamp-fl (/ ally-non-caster-combat-sup 24.0) 0.15 1.0)) ; physics: stricter Sentry support ratio under defend-rush until DPS frontline exists
           0.13)) ; physics: GuardianShield + ForceField support proportion ~12-15% of allied non-caster combat supply
     (define-values (t-vik-threat-sup _t-air-csup _t-col-sup _t-vik-sup _t-nonvik-aa t-aa-parity-ratio _t-vik-cap)
       (if (eq? race 'Terran)
           (compute-terran-aa-parity-metrics enemy-dist units rdy)
           (values 0.0 0.0 0.0 0.0 0.0 0.0 0.0)))

     ;; Mean enemy baseline DPS for normalized incoming threat in EHP_eff
     (define mean-e-dps
       (max 8.0
            (for/fold ([acc 0.0]) ([(e cnt) (in-hash enemy-dist)])
              (define theta (/ (* cnt (exact->inexact (max 25 (enemy-combat-unit-value e)))) tot-e-val))
              (define gd (unit-stat-fl e 'ground-dps 10.0))
              (define ad (unit-stat-fl e 'air-dps 0.0))
              (+ acc (* theta (max gd ad))))))

     ;; W49-OPEN-1 / W49-OPEN-2 / W49-OPEN-4 loop-invariant tactical context
     (define fp-sc-pre (macro-step-input-perception input))
     (define sum-sc-pre (resolve-owm-summary owm))
     (define eb-sc-pre (if sum-sc-pre (opponent-world-summary-known-bldg-counts sum-sc-pre) (hasheq)))
     (define e-pf-cnt-sc
       (max (ht-fl enemy-dist 'planetary-fortress 0.0)
            (exact->inexact (ht-int eb-sc-pre 'planetary-fortress 0))
            (if (frame-perception? fp-sc-pre)
                (exact->inexact (fp-enemy-count fp-sc-pre 'planetary-fortress))
                0.0)))
     (define pf-repair-scv-cnt-sc
       (if (and (>= e-pf-cnt-sc 1.0) (frame-perception? fp-sc-pre))
           (let* ([egrid-pf (frame-perception-enemy-all-grid fp-sc-pre)]
                  [entries-pf (spatial-grid-entries egrid-pf)]
                  [n-pf (spatial-grid-count egrid-pf)]
                  [pf-pts
                   (for/fold ([pts '()]) ([i (in-range n-pf)])
                     (define ep (vector-ref entries-pf i))
                     (if (eq? (fp-entry-sym ep) 'planetary-fortress)
                         (cons (cons (fp-entry-x ep) (fp-entry-y ep)) pts)
                         pts))])
             (if (null? pf-pts)
                 0.0
                 (for/fold ([rc 0.0]) ([i (in-range n-pf)])
                   (define ep (vector-ref entries-pf i))
                   (if (and (eq? (fp-entry-sym ep) 'scv)
                            (for/or ([pt (in-list pf-pts)])
                              (<= (+ (sqr (- (fp-entry-x ep) (car pt)))
                                     (sqr (- (fp-entry-y ep) (cdr pt))))
                                  49.0))) ; physics: <= 7.0t^2 SCV repair perimeter around Planetary Fortress
                       (+ rc 1.0)
                       rc))))
           0.0))
     (define pf-repair-mult-sc
       (+ 1.0 (clamp-fl (* 0.08 pf-repair-scv-cnt-sc) 0.0 0.48))) ; physics: repairing SCVs amplify Planetary Fortress sustain
     (define enemy-pvp-gnd-sup-sc
       (if (eq? (macro-step-input-enemy-race input) 'Protoss)
           (+ (* 2.0 (ht-fl enemy-dist 'stalker 0.0)) ; sc2-constant: 2.0 supply per Stalker
              (* 2.0 (ht-fl enemy-dist 'zealot 0.0)) ; sc2-constant: 2.0 supply per Zealot
              (* 2.0 (ht-fl enemy-dist 'adept 0.0)) ; sc2-constant: 2.0 supply per Adept
              (* 4.0 (ht-fl enemy-dist 'immortal 0.0)) ; sc2-constant: 4.0 supply per Immortal
              (* 4.0 (ht-fl enemy-dist 'archon 0.0)) ; sc2-constant: 4.0 supply per Archon
              (* 6.0 (ht-fl enemy-dist 'colossus 0.0)) ; sc2-constant: 6.0 supply per Colossus
              (* 3.0 (ht-fl enemy-dist 'disruptor 0.0))) ; sc2-constant: 3.0 supply per Disruptor
           0.0))
     (define enemy-pvp-heavy-archon-air-sup-sc
       (if (eq? (macro-step-input-enemy-race input) 'Protoss)
           (+ (* 4.0 (ht-fl enemy-dist 'archon 0.0)) ; sc2-constant: 4.0 supply per Archon
              (* 2.0 (ht-fl enemy-dist 'phoenix 0.0)) ; sc2-constant: 2.0 supply per Phoenix
              (* 4.0 (ht-fl enemy-dist 'void-ray 0.0))) ; sc2-constant: 4.0 supply per Void Ray
           0.0))
     (define e-static-fort-pre-sc
       (+ (max (ht-fl enemy-dist 'photon-cannon 0.0) (exact->inexact (ht-int eb-sc-pre 'photon-cannon 0))
               (if (frame-perception? fp-sc-pre) (exact->inexact (fp-enemy-count fp-sc-pre 'photon-cannon)) 0.0))
          (max (ht-fl enemy-dist 'shield-battery 0.0) (exact->inexact (ht-int eb-sc-pre 'shield-battery 0))
               (if (frame-perception? fp-sc-pre) (exact->inexact (fp-enemy-count fp-sc-pre 'shield-battery)) 0.0))
          e-pf-cnt-sc
          (max (ht-fl enemy-dist 'bunker 0.0) (exact->inexact (ht-int eb-sc-pre 'bunker 0))
               (if (frame-perception? fp-sc-pre) (exact->inexact (fp-enemy-count fp-sc-pre 'bunker)) 0.0))
          (max (ht-fl enemy-dist 'spine-crawler 0.0) (exact->inexact (ht-int eb-sc-pre 'spine-crawler 0))
               (if (frame-perception? fp-sc-pre) (exact->inexact (fp-enemy-count fp-sc-pre 'spine-crawler)) 0.0))))
     (define pvp-robo-splash-active-sc?
       (and (eq? race 'Protoss)
            (eq? (macro-step-input-enemy-race input) 'Protoss)
            (>= (macro-step-input-frame input) 6720) ; pro-data: >= 5:00 (6720f @ 22.4fps) PvP midgame Robo splash window
            (> (count-equivalent-structures rdy 'robotics-facility) 0)
            (< e-static-fort-pre-sc 6.0) ; physics: >= 6 static forts keeps Tempest air-siege dominant over ground Robo splash
            (< (/ air-val (max 1.0 tot-e-val)) 0.25) ; physics: < 25% enemy air share marks ground-dominant PvP
            (>= enemy-pvp-gnd-sup-sc 14.0))) ; physics: >= 14.0 Protoss ground supply demands real Colossus/Disruptor splash
     ;; W50-P1-5 (#5187141): In PvP midgame (< 10:00) vs Stalker/Immortal/Zealot/Colossus ground armies,
     ;; prioritize Charge/Blink + Robo (Immortal/Colossus/Disruptor) ahead of fragile pre-Storm HTs.
     (define pvp-midgame-robo-twilight-prio-sc?
       (and (eq? race 'Protoss)
            (eq? (macro-step-input-enemy-race input) 'Protoss)
            (< (macro-step-input-frame input) 13440) ; pro-data: < 10:00 (13440f @ 22.4fps) PvP midgame Charge/Blink+Robo window
            (< e-static-fort-pre-sc 6.0) ; physics: < 6 static forts keeps ground Robo/Twilight dominant
            (< (/ air-val (max 1.0 tot-e-val)) 0.25) ; physics: < 25% enemy air share marks ground-dominant PvP
            (< enemy-pvp-heavy-archon-air-sup-sc 8.0) ; physics: < 8.0 enemy Archon/Phoenix/VoidRay supply
            (>= enemy-pvp-gnd-sup-sc 8.0))) ; physics: >= 8.0 Protoss ground army supply
     (define ghost-hv-sup-sc (enemy-ghost-high-value-threat-sup enemy-dist))
     (define tvp-emp-trig-sc? (tvp-ghost-emp-trigger? input enemy-dist r-bases-est))
     (define e-sb-cnt-sc
       (if (eq? (macro-step-input-enemy-race input) 'Protoss)
           (max (ht-fl enemy-dist 'shield-battery 0.0)
                (exact->inexact (ht-int eb-sc-pre 'shield-battery 0))
                (if (frame-perception? fp-sc-pre) (exact->inexact (fp-enemy-count fp-sc-pre 'shield-battery)) 0.0))
           0.0))
     (define tvp-shield-sup-sc
       (if (eq? (macro-step-input-enemy-race input) 'Protoss)
           (+ (* 2.0 (ht-fl enemy-dist 'zealot 0.0)) ; sc2-constant: 2.0 supply per Zealot
              (* 2.0 (ht-fl enemy-dist 'stalker 0.0)) ; sc2-constant: 2.0 supply per Stalker
              (* 4.0 (ht-fl enemy-dist 'immortal 0.0)) ; sc2-constant: 4.0 supply per Immortal
              (* 6.0 (ht-fl enemy-dist 'carrier 0.0)) ; sc2-constant: 6.0 supply per Carrier
              (* 2.0 (ht-fl enemy-dist 'sentry 0.0)) ; sc2-constant: 2.0 supply per Sentry
              (* 2.0 e-sb-cnt-sc)) ; physics: Shield Battery energy drain EMP value equivalent
           0.0))
     (define ghost-queen-sup-sc
       (if (>= queen-sustain-share 0.25) (* 2.0 (ht-fl enemy-dist 'queen 0.0)) 0.0)) ; sc2-constant: 2.0 supply per mass Transfuse Queen
     (define ghost-target-sup-sc
       (max (if tvp-emp-trig-sc? 8.0 0.0) ; physics: W60-P0-2B >= 4 Ghosts (8.0 sup floor, scaling to 4..8 Ghosts) vs TvP HT/Archon/Battery/Shield-Ball
            (+ (* 0.55 ghost-hv-sup-sc) ; physics: continuous Ghost supply vs HT/Infestor/Viper/Lurker/Ultra/Archon/BL
               (* 0.22 tvp-shield-sup-sc) ; physics: continuous TvP EMP shield-strip complement
               (* 0.22 ghost-queen-sup-sc)))) ; physics: continuous mass-Queen Steady Targeting complement
     (define live-ghost-sup-sc
       (* 2.0 (exact->inexact (count-equivalent-units units 'ghost)))) ; sc2-constant: 2.0 supply per Ghost

     (for/hasheq ([u (in-list cand-syms)])
       (define node (lookup-sc2-tech-node u))
       (define canon-u (if (eq? u 'viking-fighter) 'viking u))
       (define spawn-k (exact->inexact (sc2-unit-spawn-count u)))
       (define cap-prof (lookup-unit-capability-profile u))
       (define splash-r (effective-splash-radius u))
       (define stim-researched? (and (memq u '(marine marauder)) (memq 'stimpack r-upgs)))
       (define u-spd (* (if stim-researched? 1.35 1.0) (unit-stat-fl canon-u 'speed 3.15))) ; physics: Stimpack +50% burst move speed
       (define u-atk-lvl
         (if (eq? race 'Terran)
             (cond
               [(memq u '(marine marauder ghost reaper)) t-inf-atk-lvl]
               [(memq u '(hellion hellbat widow-mine cyclone siege-tank thor)) t-veh-atk-lvl]
               [else t-shp-atk-lvl])
             ally-atk-lvl))
       (define u-arm-lvl
         (if (eq? race 'Terran)
             (if (memq u '(marine marauder ghost reaper)) t-inf-arm-lvl t-mech-arm-lvl)
             ally-arm-lvl))

       ;; 1. Offensive Exchange Output `D_out(u | E)`
       (define cs-bonus-hp (if (and (eq? u 'marine) (memq 'combat-shield r-upgs)) 10.0 0.0)) ; physics: Combat Shield +10 HP (45->55)
       (define base-hp (* spawn-k (+ (unit-stat-fl canon-u 'max-hp 80.0) cs-bonus-hp)))
       (define base-sh (* spawn-k (unit-stat-fl canon-u 'max-shield 0.0)))
       (define chassis-ehp (+ (unit-stat-fl canon-u 'max-hp 80.0) cs-bonus-hp (unit-stat-fl canon-u 'max-shield 0.0)))
       (define u-fly? (or (unit-stat-bool canon-u 'flying?) (sc2-unit-is-flying-sym? canon-u)))
       (define u-period (max 0.35 (unit-stat-fl canon-u 'weapon-period 1.0)))
       (define lib-exposure-mult
         (if (eq? u 'liberator)
             (- 1.0 (* 0.62 enemy-aa-share)) ; physics: stationary Defender Mode exposed to enemy anti-air
             1.0))
       (define zone-mod
         (if (memq u '(siege-tank colossus lurker)) g-zone-mod 1.0))
       (define stim-dps-mult (if stim-researched? 1.32 1.0)) ; physics: Stimpack +50% fire rate adjusted for HP cost
       (define weapon-term
         (for/fold ([d-acc 0.0]) ([(e cnt) (in-hash enemy-dist)])
           (define theta (/ (* cnt (exact->inexact (max 25 (enemy-combat-unit-value e)))) tot-e-val))
           (define raw-dps0 (* spawn-k stim-dps-mult lib-exposure-mult zone-mod
                               (effective-weapon-dps u e u-atk-lvl enemy-arm-lvl enemy-sh-lvl)))
           ;; Exact single-target overkill cap vs low-HP swarm bodies (`splash-radius == 0`)
           (define e-ehp (+ (unit-stat-fl e 'max-hp 60.0) (unit-stat-fl e 'max-shield 0.0)))
           (define raw-dps
             (if (and (<= splash-r 0.05) (<= e-ehp 65.0) (> u-period 0.60)) ; physics: slow single-target overkill cap
                 (min raw-dps0 (* spawn-k (/ e-ehp u-period)))
                 raw-dps0))
           (cond
             [(<= raw-dps 0.0) d-acc]
             [else
              (define e-rad (unit-stat-fl e 'radius 0.625))
              (define e-fly? (or (unit-stat-bool e 'flying?) (sc2-unit-is-flying-sym? e)))
              (define e-pack
                (cond
                  [(<= e-rad 0.625) clump-factor]
                  [(and (not e-fly?)
                        (<= e-rad 0.90)
                        (not (hash-ref PURE-SUPPORT-OR-CASTER-SYMS e #f))
                        (> cnt 5.0)) ; physics: > 5 frontline medium bodies pack into AoE
                   (* (clamp-fl (/ (- cnt 4.0) 8.0) 0.25 0.70) clump-factor)] ; physics: smooth ramp 5->12 bodies up to 0.70
                  [else (* 0.20 clump-factor)]))
              (define mu-aoe (+ 1.0 (* 1.65 e-pack splash-r splash-r))) ; physics: ~pi/2 * r^2 splash circle hits
              (define r-u (effective-engagement-range u e))
              (define r-e (effective-engagement-range e canon-u))
              (define e-spd (unit-stat-fl e 'speed 3.15))
              (define kite-bonus (if (and (> r-u 1.0) (> u-spd e-spd)) 0.08 0.0))
              ;; Melee / short-flame closing attrition against ranged lines (`r_u < 2.5` vs `r_e >= 5.0`)
              (define melee-close-mult (if (and (< r-u 2.5) (>= r-e 5.0)) 0.58 1.0)) ; physics: closing attrition + choke surface cap
              ;; Short-range fragile ground (`< 6.0t`, `< 140 EHP`, e.g. 5t Marine) suffers cliff/dead-space
              ;; kiting & moving-shot focus attrition against flying capital ships (`BC`/`Carrier`/`Tempest`/`BL`).
              (define cap-air-short-gnd-mult
                (if (and (memq e '(battlecruiser carrier tempest brood-lord))
                         (not u-fly?)
                         (< r-u 6.0)
                         (< chassis-ehp 140.0)) ; physics: <140 EHP short-range infantry vs cliff-ignoring capital ship
                    0.42
                    1.0))
              ;; Cliff-jumping Combat Drugs raiders (`reaper`) kite slow melee (`< 2.5t, u_spd < 3.60`
              ;; without Charge) and escape fragile slow infantry (`< 75 EHP`), while Armored/outranging
              ;; or fast-pursuit units (`marauder`, `hellion`, `siege-tank`, `roach`, `stalker`, `adept`) lock them down!
              (define slow-unupgraded-melee?
                (and (< r-u 2.5)
                     (< u-spd 3.60)
                     (not (and (eq? u 'zealot) (memq 'charge r-upgs)))))
              (define cliff-raider-mult
                (cond
                  [(eq? e 'reaper)
                   (cond
                     [slow-unupgraded-melee? 0.34] ; physics: 2.75-spd melee kited indefinitely across cliffs by 3.75-spd Reaper
                     [(eq? u 'sentry) 0.28] ; physics: fragile low-DPS Sentry overwhelmed by cliff-jumping Reapers
                     [(eq? u 'immortal) 0.25] ; physics: slow 3.15-spd anti-Armored walker cannot chase Light cliff-jumping Reapers
                     [(eq? u 'zergling) 0.54] ; physics: cliff-jumping + KD8 knockback kites Zerglings across cliffs
                     [(and (< chassis-ehp 75.0) (< r-u 6.0) (< u-spd 3.60)) 0.48] ; physics: Reaper cliff-jump + regen escapes slow light infantry
                     [(memq u '(marauder hellion siege-tank roach stalker adept queen)) 1.45] ; physics: Armored/outrange/fast-pursuit anti-Reaper lockdown
                     [else 1.0])]
                  [(eq? e 'marauder)
                   (cond
                     [slow-unupgraded-melee? 0.34] ; physics: Concussive Shells kites unupgraded slow melee to zero contact
                     [(eq? u 'sentry) 0.38] ; physics: Armored Marauder bonus shreds fragile Sentry
                     [(memq u '(immortal stalker siege-tank marauder lurker ravager)) 1.35] ; physics: Armored-breaker / ranged parity vs Marauder
                     [else 1.0])]
                  [(and (eq? u 'marauder)
                        (memq e '(stalker immortal roach siege-tank siege-tank-sieged colossus thor lurker lurker-burrowed)))
                   1.45] ; physics: Marauder 20 Armored damage + 125 HP hull counters Armored ground & Tank lines
                  [else 1.0]))
              (define kappa-range
                (* melee-close-mult
                   cap-air-short-gnd-mult
                   cliff-raider-mult
                   (clamp-fl (+ 1.0 (* 0.11 (- r-u r-e)) kite-bonus) 0.35 2.25)))
              (+ d-acc (* theta raw-dps mu-aoe kappa-range))])))

       ;; Non-weapon capability utility `U_ability(u | A, E)`:
       ;; 1) W50-P1-4 (#5185646): Continuous Bio-support Medivac healing coverage (ZERO arbitrary integer caps!).
       ;;    Tracks `medivac-sup / max(8.0, ally-bio-sup)` (~1 Medivac per 10-12 Bio supply -> ~0.185 ratio),
       ;;    saturating steeply once Medivac healing covers the standing Bio force.
       (define ally-medivac-sup-sc (* 2.0 (exact->inexact live-medivacs))) ; sc2-constant: 2.0 supply per Medivac
       (define medivac-bio-ratio-sc (/ ally-medivac-sup-sc (max 8.0 bio-sup))) ; physics: Medivac-to-Bio supply coverage ratio
       (define medivac-excess-ratio-sc (max 0.0 (- medivac-bio-ratio-sc 0.20))) ; physics: ~1 Medivac (2 sup) per 10 Bio supply (4-6 Medivacs for 40-60 Bio)
       (define target-medivac-cnt (max 1.0 (/ bio-sup 10.0))) ; physics: 1 Medivac heals ~10 supply of Stimmed Bio
       (define medivac-synergy-dps
         (if (and (> (unit-capability-profile-bio-heal-per-sec cap-prof) 0.0)
                  (>= bio-sup 4.0)) ; physics: >= 4 bio supply utilizes Medivac healing & Stim sustain
             (* 38.0
                (clamp-fl (/ bio-sup 14.0) 0.30 1.85)
                (exp (- (/ (exact->inexact live-medivacs) target-medivac-cnt))) ; physics: diminishing heal saturation
                (exp (- (* 18.0 medivac-excess-ratio-sc)))) ; physics: steep saturation decay past Bio healing ratio
             0.0))
       ;; 2) Warp Prism diminishing marginal raid/warp-in coverage with loss-rate damping (W51-P1-3 #5186972)
       (define mp-cohorts
         (clamp-fl (+ 0.85
                      (* 0.30 (exact->inexact (max 0 (- r-bases-est 2))))
                      (if (goal-activations? goals)
                          (* 0.45 (max (goal-activations-push goals) (goal-activations-sweep goals)))
                          0.20))
                   1.0 2.4)) ; governor-param: 1.0..2.4 active multi-prong cohorts
       (define prod-prisms-sc
         (max live-prisms (ht-int (macro-step-input-produced-unit-counts input) 'warp-prism 0)))
       (define lost-prisms-sc (max 0 (- prod-prisms-sc live-prisms)))
       (define prism-loss-damp-sc
         (/ 1.0 (+ 1.0 (* 1.35 (exact->inexact lost-prisms-sc))))) ; physics: smooth loss-rate damping stops feeding replacement Warp Prisms
       (define prism-role-unsat
         (max 0.0 (- 1.0 (exact->inexact live-prisms)))) ; physics: 1 active Warp Prism saturates Phasing warp-in + pickup role
       (define prism-synergy-dps
         (if (and (eq? u 'warp-prism)
                  (> prism-role-unsat 0.0)
                  core-robo-ready?
                  (>= n-warpgates 4) ; pro-data: >= 4 Warp Gates powers mobile Phasing warp-in round
                  (< (/ air-val (max 1.0 tot-e-val)) 0.75)) ; physics: ground warp-ins viable unless vs pure air
             (* 24.0
                prism-role-unsat
                prism-loss-damp-sc
                (tanh (/ (exact->inexact n-warpgates) 6.0))
                (+ 1.0 (* 0.50 (clamp-fl (/ (- avail-m 400.0) 900.0) 0.0 1.0))) ; physics: 0G mineral-sink bonus on float
                (exp (- (/ (exact->inexact live-prisms) mp-cohorts))))
             0.0))
       (define ground-frac (/ ground-val (max 1.0 tot-e-val)))
       (define aoe-domain-mult
         (if (memq u '(disruptor baneling lurker ravager siege-tank colossus))
             ground-frac
             1.0))
       ;; 3) First-Splash Synergy Multiplier (`#5175397` fix): `exp(- current_splash_val / target_splash_val)`
       (define splash-tech-sym
         (case u
           [(colossus disruptor)  'robotics-bay]
           [(high-templar archon) 'templar-archive]
           [(ghost)               'ghost-academy]
           [(siege-tank)          'factory-techlab]
           [(lurker)              'lurker-den]
           [(baneling)            'baneling-nest]
           [else                  #f]))
       (define splash-tech-boost
         (cond
           [(and splash-tech-sym (> (count-equivalent-structures rdy splash-tech-sym) 0))
            1.35] ; physics: ready splash tech gives immediate zero-prereq force multiplication
           [(and splash-tech-sym (> (count-equivalent-structures tot splash-tech-sym) 0))
            0.85] ; physics: in-progress splash tech prepares immediate Splash #1 production
           [(and pvp-robo-splash-active-sc? (memq u '(colossus disruptor)))
            0.80] ; physics: ready Robo facing >= 14 supply PvP ground ball pulls RoboticsBay -> Colossus/Disruptor
           [(< (/ air-val (max 1.0 tot-e-val)) 0.35)
            0.30] ; physics: gentle tech-unlock pull vs ground clumps, zero pull under dominant air
           [else
            0.0]))
       (define eff-splash-gnd-share
         (max light-gnd-share-sc (* 0.75 queen-sustain-share))) ; physics: clumped ground Queens take full linear/radial splash
       (define base-first-splash-dps
         (case u
           [(siege-tank lurker)    22.0] ; physics: long-range Armored-bonus AoE force multiplier
           [(colossus)             (* 22.0 (+ 0.10 (* 0.90 eff-splash-gnd-share)))] ; physics: 9t Thermal Lances outrange infantry & Queens
           [(high-templar)         (* 18.0 ht-storm-ready-mult)] ; physics: High Templar AoE depends on Psi Storm research state
           [(archon disruptor)     18.0] ; physics: Shockwave / Purification Nova immediate AoE multiplier
           [(ghost)                (* 20.0 (clamp-fl emp-shield-share 0.0 1.35))] ; physics: 1.5t AoE EMP strips clumped Protoss shields
           [(baneling)             (* 12.0 (+ 0.15 (* 0.85 eff-splash-gnd-share)))] ; physics: Volatile Burst AoE vs Light & clumped bio
           [else                   0.0]))
       (define first-splash-synergy-dps
         (if (and (> base-first-splash-dps 0.0) (> splash-clump-demand 0.0))
             (* ground-frac
                splash-clump-demand
                splash-frontline-mult
                splash-unsat
                splash-tech-boost
                base-first-splash-dps)
             0.0))
       ;; Ground-only siege breakers scale with ground siege; air-only Vikings scale with flying/Colossus siege;
       ;; Corruptors scale with all siege once Hive/GreaterSpire or enemy air is active for Brood Lord staging.
       (define corruptor-bl-stage-sc?
         (or (> air-val 0.0)
             (> (count-equivalent-structures eff-bldgs-sc 'greater-spire) 0)
             (> (count-equivalent-structures rdy 'hive) 0)))
       (define eff-siege-share
         (cond
           [(memq u '(viking-fighter viking)) air-or-tall-siege-share]
           [(eq? u 'corruptor) (if corruptor-bl-stage-sc? siege-share air-or-tall-siege-share)]
           [(memq u '(tempest viper raven battlecruiser)) siege-share]
           [else (* lib-exposure-mult gnd-siege-share)]))
       (define emp-mass-scale
         (clamp-fl (/ tot-e-val 1200.0) 0.25 1.0)) ; physics: AoE EMP value ramps smoothly to full clump density at >= 1200 enemy value
       (define emp-shield-term
         (if (and (eq? u 'ghost) (> emp-shield-share 0.0))
             (* emp-mass-scale
                (+ 34.0 (* 24.0 clump-share)) ; physics: 100-dmg 1.5t AoE EMP shield strip vs Archon/Immortal/Chargelot/HT/Stalker
                emp-shield-share)
             0.0))
       (define snipe-term
         (if (eq? u 'ghost)
             (+ (* 58.0 bio-heavy-share) ; physics: 10t Steady Targeting 170 ignore-armor dmg vs Zerg heavy Bio
                (* 34.0 emp-mass-scale tvp-bio-psi-share)) ; physics: TvP biological/psionic Snipe + C-10 Light/Psionic burst
             0.0))
       ;; Anti-capital-air & Corrosive Bile spell terms scale continuously with target shares
       (define raven-cov-scale
         (max 1.2 (* 3.6 (+ cap-air-val-share siege-share)))) ; physics: Raven Interference/AAM coverage scale
       (define raven-cov-mult
         (if (eq? u 'raven)
             (exp (- (/ (exact->inexact live-ravens) raven-cov-scale))) ; physics: diminishing Raven spell coverage
             1.0))
       (define cap-air-spell-term
         (cond
           [(eq? u 'raven)         (* 28.0 cap-air-val-share)] ; physics: Interference Matrix disables BCs/Carriers/Tempests + Anti-Armor -2
           [(eq? u 'viper)         (* 18.0 cap-air-val-share)] ; physics: Parasitic Bomb + 9t Abduct vs stacked capital air
           [(eq? u 'battlecruiser) (* 24.0 (+ (* 0.80 cap-air-val-share) (* 0.30 siege-share)))] ; physics: 240-dmg Yamato Cannon + Tactical Jump
           [(eq? u 'high-templar)  (* (+ 10.0 (* 8.0 ht-storm-ready-mult)) cap-air-val-share)] ; physics: 10t Feedback + Storm/Archon merge vs capital fleets
           [(eq? u 'ravager)       (* 16.0 ravager-bile-share)] ; physics: 9t Corrosive Bile 60 ignore-barrier/armor dmg + Force Field break
           [else 0.0]))
       ;; Law C: Widow Mine already gets `mu-aoe` splash on `weapon-term`; never double-count AoE ability term!
       (define eff-anti-clump-dps
         (if (eq? u 'high-templar)
             (* ht-storm-ready-mult (unit-capability-profile-anti-clump-aoe-dps cap-prof))
             (unit-capability-profile-anti-clump-aoe-dps cap-prof)))
       (define spell-aoe-term
         (if (eq? u 'widow-mine)
             0.0
             (* aoe-domain-mult eff-anti-clump-dps clump-share)))
       ;; Rolling Attrition Equalizer Pivot: when bleeding >= 750 resources in 60s at < 0.55x trade ratio,
       ;; boost force-multiplier AoE splash & zone-breaker counter-tech (`Colossus/HT/Tank/Lurker/Viper`)!
       (define equalizer-pivot-dps
         (if (> sc-bleed-severity 0.0)
             (case u
               [(colossus siege-tank lurker disruptor)
                (* 28.0 ground-frac sc-bleed-severity)] ; physics: long-range ground AoE force-multiplier comeback value
               [(high-templar)
                (* 26.0 ht-storm-ready-mult sc-bleed-severity)] ; physics: Psi Storm comeback value gated by Storm readiness
               [(archon viper infestor)
                (* 26.0 sc-bleed-severity)] ; physics: Shockwave / Abduct-ParaBomb / Fungal comeback value
               [(ghost)
                (* 22.0 (+ 0.35 (* 0.65 (+ caster-sh-share bio-heavy-share))) sc-bleed-severity)] ; physics: EMP / Snipe equalizer value
               [else 0.0])
             0.0))
       (define anti-queen-sustain-dps
         (if (>= queen-sustain-share 0.25) ; pro-data: >= 25% enemy value in Transfuse Queens requires burst/outrange/anti-energy
             (* queen-sustain-share
                (case u
                  [(ghost)        38.0] ; physics: EMP drains Transfuse energy + 170 Steady Targeting one-shots Biological Queens
                  [(high-templar) 34.0] ; physics: 10t Feedback drains Transfuse energy + Psi Storm AoE melts clumped Queens
                  [(disruptor)    34.0] ; physics: 145 instant Purification Nova burst bypasses Transfuse reaction
                  [(lurker)       34.0] ; physics: 9-10t linear spine AoE outranges 5t Queen balls
                  [(viper)        32.0] ; physics: Blinding Cloud shuts down 5t Queen ball + 9t Abduct isolates Queens
                  [(immortal)     30.0] ; physics: 20-alpha + 100-HP Barrier wins sustained trades vs Queens
                  [(siege-tank)   30.0] ; physics: 13t sieged artillery outranges 5t Queens
                  [(archon)       28.0] ; physics: 35-dmg Biological bonus splash overwhelms Transfuse
                  [(colossus)     26.0] ; physics: 9t Thermal Lance outranges 5t Queens
                  [(ravager)      26.0] ; physics: 9t Corrosive Bile forces Queen movement or deals 60 burst
                  [(baneling)     26.0] ; physics: simultaneous volatile burst strips clumped Queen HP faster than Transfuse
                  [(marauder)     22.0] ; physics: Stim Marauder focus fire out-trades Queens vs Marines/Zealots
                  [else           0.0]))
             0.0))
       (define raw-ability-term
         (+ (* (unit-capability-profile-anti-energy-dps-equiv cap-prof) caster-sh-share)
            spell-aoe-term
            (* (if (and (eq? u 'warp-prism) (>= live-prisms 1)) ; physics: >= 1 active Warp Prism saturates Phasing warp-in role
                   0.0
                   (unit-capability-profile-anti-siege-break-score cap-prof))
               eff-siege-share)
            medivac-synergy-dps
            prism-synergy-dps
            first-splash-synergy-dps
            equalizer-pivot-dps
            emp-shield-term
            snipe-term
            cap-air-spell-term
            anti-queen-sustain-dps))
       (define ability-term (* raven-cov-mult raw-ability-term))

       (define build-sec (/ (exact->inexact (sc2-tech-node-build-frames node)) SC2-FASTER-FPS))
       (define prereq-sec (unbuilt-prereq-build-sec u rdy tot units r-upgs p-upgs))
       (define eff-lead-sec (+ build-sec (* 0.80 prereq-sec))) ; physics: unit build time + unstarted prereq time-to-field
       (define lead-time-mult (/ 1.0 (+ 1.0 (* 0.015 (max 0.0 (- eff-lead-sec 30.0)))))) ; physics: capital build-time lockup
       ;; Queen Transfuse sustain dampens short-range (< 6.5t) low-alpha non-caster units
       ;; while EMP/Feedback casters, Immortals/Archons/Marauders, and >= 7.5t siege/splash burst through Transfuse!
       (define max-u-rng
         (max (effective-engagement-range u 'queen)
              (unit-stat-fl canon-u 'ground-range 0.0)))
       (define exempt-from-transfuse-pen?
         (not (not (memq u '(immortal disruptor colossus archon high-templar ghost siege-tank marauder lurker ravager baneling viper)))))
       (define transfuse-pen
         (if (and (> queen-sustain-share 0.25)
                  (not exempt-from-transfuse-pen?)
                  (< max-u-rng 6.5) ; physics: < 6.5t engages inside 5t Queen + Transfuse ball
                  (<= (unit-capability-profile-anti-energy-dps-equiv cap-prof) 0.0)
                  (< (unit-stat-fl canon-u 'ground-dps 0.0) 28.0)) ; physics: low burst healed by Transfuse
             (- 1.0 (* 0.72 queen-sustain-share)) ; physics: Transfuse heals 125 HP over 7s against low-alpha melee/light
             1.0))
       (define d-out (* lead-time-mult transfuse-pen (+ weapon-term ability-term)))

       ;; 2. Effective Survivability `EHP_eff(u | E)`
       (define barrier-hp (if (eq? u 'immortal) 100.0 0.0)) ; physics: Immortal Barrier absorbs 100 dmg
       (define incoming-norm
         (for/fold ([in-acc 0.0]) ([(e cnt) (in-hash enemy-dist)])
           (define theta (/ (* cnt (exact->inexact (max 25 (enemy-combat-unit-value e)))) tot-e-val))
           (define e-wpn-dps (effective-weapon-dps e canon-u enemy-atk-lvl u-arm-lvl ally-sh-lvl))
           ;; Enemy spellcasters, Battlecruiser Yamato, & KD8 cliff raiders deal non-weapon spell threat
           (define u-val (exact->inexact (sc2-combat-unit-resource-value canon-u)))
           (define neural-hazard
             (if (and (not u-fly?) (>= u-val 450.0) (<= u-spd 3.15)) ; physics: 8t Neural Parasite flips >=450-cost Massive chassis
                 42.0
                 0.0))
           (define e-spell-dps
             (case e
               [(infestor infestor-burrowed) (+ 26.0 neural-hazard)] ; physics: Fungal Growth + Neural Parasite
               [(high-templar)               28.0] ; physics: Psi Storm AoE
               [(disruptor)                  (if u-fly? 0.0 30.0)] ; physics: Purification Nova ground AoE
               [(viper)                      (if u-fly? 24.0 (+ 10.0 (* 0.5 neural-hazard)))] ; physics: ParaBomb / 9t Abduct
               [(battlecruiser)              (if (>= u-val 250.0) 12.0 8.0)] ; physics: 10t Yamato Cannon + moving-shot focus
               [(reaper)                     (if (and (not u-fly?) (< chassis-ehp 75.0)) 12.0 2.0)] ; physics: KD8 Charge AoE knockback shreds fragile clumps
               [(phoenix)
                (if (and (>= (ht-fl enemy-dist 'phoenix 0.0) 4.0) ; physics: >= 4 Phoenixes chain-cast GravitonBeam lifts
                         (not u-fly?)
                         (not (memq canon-u '(thor ultralisk archon colossus)))) ; physics: Massive units are immune to GravitonBeam
                    (if (sc2-unit-can-attack-air? canon-u) 8.0 24.0) ; physics: 0-AA non-Massive ground lifted helplessly
                    0.0)]
               [else                         0.0]))
           (define r-u (effective-engagement-range u e))
           (define r-e (effective-engagement-range e canon-u))
           (define outrange-shield
             (clamp-fl (- 1.0 (* 0.11 (max 0.0 (- r-u r-e)))) 0.35 1.0)) ; physics: long-range units take less return fire
           (define e-dps (* outrange-shield (+ e-wpn-dps e-spell-dps)))
           (define e-splash (effective-splash-radius e))
           ;; Small-radius units suffer incoming enemy AoE splash amplification
           (define u-rad (unit-stat-fl canon-u 'radius 0.625))
           (define splash-vuln
             (if (and (> e-splash 0.5) (<= u-rad 0.55))
                 (+ 1.0 (* 0.70 e-splash e-splash))
                 1.0))
           (+ in-acc (* theta (/ (* e-dps splash-vuln) mean-e-dps)))))
       (define flyer-aa-exposure
         (case u
           [(mutalisk)      1.15] ; physics: 3t Glave Wurm range enters full enemy ranged-AA firing arc with 0 armor
           [(phoenix)       0.95] ; physics: 5t Ion Cannons 0-armor Light flyer melts in ranged ground AA volleys
           [(oracle)        0.90] ; physics: 4t Pulsar Beam fragile 160-EHP hull exposed to ranged-AA volleys
           [(void-ray)      (* 0.85 (- 1.0 (* 0.85 armored-cap-aa-share-sc)))] ; physics: non-Massive Void Ray discounted when AA is Armored capital air vs hitscan Marine/Hydra
           [(banshee)       0.65] ; physics: 6t 140-HP flyer exposed to ranged-AA focus fire
           [(battlecruiser) 0.38] ; physics: 6t flyer with 3 base armor still takes concentrated mass-AA attrition
           [else            0.0]))
       (define tempest-massive-exposure
         (if (and (> e-tempest-cnt-sc 0.5) ; physics: enemy Tempest +22 bonus vs Massive at 14.0t range
                  (memq u '(carrier battlecruiser brood-lord)))
             (let* ([u-arm-t (unit-stat-fl canon-u 'armor 0.0)]
                    [shot-dmg (max 1.0 (- 52.0 u-arm-t))] ; sc2-constant: 30+22=52 Tempest Kinetic Overload air dmg vs Massive minus armor
                    [volley-frac (/ (* e-tempest-cnt-sc shot-dmg) (max 100.0 (+ base-hp base-sh)))] ; physics: single-volley EHP kill fraction
                    [u-air-rng (cond
                                 [(eq? u 'battlecruiser) 10.0] ; physics: 10.0t Yamato + Tactical Jump closes 14t Tempest gap
                                 [(sc2-unit-can-attack-air? canon-u) (effective-engagement-range u 'tempest)]
                                 [else 0.0])]
                    [outrange-t (max 0.0 (- 14.0 u-air-rng))] ; physics: 14.0t Tempest air range minus defender effective range
                    [onset-frac (if (eq? u 'battlecruiser) 0.72 0.35)] ; physics: Tactical Jump BC tolerates sub-1-shot volleys; Carrier/BL kite-trapped
                    [excess-v (clamp-fl (- volley-frac onset-frac) 0.0 3.5)])
               (* excess-v (+ 1.40 (* 0.22 outrange-t))))
             0.0))
       (define flyer-aa-attrition-div
         (+ 1.0
            (* flyer-aa-exposure flyer-aa-focus-load)
            tempest-massive-exposure)) ; physics: Lanchester simultaneous ranged-AA focus + Tempest 14t anti-Massive volley divisor
       (define ehp-eff
         (/ (+ base-hp base-sh barrier-hp)
            (* flyer-aa-attrition-div
               (max 0.25 incoming-norm)))) ; physics: 0.25 floor -> 4.0x ceiling when enemy cannot shoot back

       ;; 3. Shadow-Priced Opportunity Cost `c_M * lam_M + c_G * lam_G + t_slot * lam_fac + c_S * lam_S + switch_c`
       ;;    and Funding-Wait Exponential Discount `exp(- Delta_t_fund / tau_horizon)`
       (define-values (cum-m cum-g cum-s) (unit-cumulative-cost-supply canon-u))
       (define eff-m (if (> cum-m 0.0) (* spawn-k cum-m) (exact->inexact (sc2-tech-node-min-cost node))))
       (define eff-g (if (or (> cum-m 0.0) (> cum-g 0.0))
                         (* spawn-k cum-g)
                         (exact->inexact (sc2-tech-node-gas-cost node))))
       (define eff-s (if (> cum-s 0.0) (* spawn-k cum-s) (exact->inexact (sc2-tech-node-supply-cost node))))
       (define switch-c
         (/ (unbuilt-prereq-cost u rdy tot units r-upgs p-upgs lam-g)
            CC-SWITCH-AMORTIZE-BATCH))
       (define slot-sym (sc2-tech-node-producer-slot node))
       (define reactor-unit?
         (memq u '(marine reaper hellion widow-mine medivac viking-fighter liberator)))
       (define eff-t-slot
         (cond
           [(eq? slot-sym 'larva) 3.0] ; physics: Larva morph does not lock a facility queue
           [reactor-unit? (* 0.55 (tech-node-slot-duration-sec node))] ; physics: Reactor halves per-unit facility lock
           [else (tech-node-slot-duration-sec node)]))
       (define lam-fac 0.38) ; physics: baseline facility-slot opportunity shadow cost per second
       (define c-eff
         (max 25.0
              (+ (* lam-m eff-m)
                 (* lam-g eff-g)
                 (* eff-t-slot lam-fac)
                 (* lam-s eff-s)
                 switch-c)))

       (define prereq-g (unbuilt-prereq-gas u rdy tot units r-upgs p-upgs))
       (define-values (step-cmd-m step-cmd-g)
         (cond
           [(eq? u 'archon)
            (if (>= (+ (count-equivalent-units units 'high-templar)
                       (count-equivalent-units units 'dark-templar))
                    2) ; physics: 2 High/Dark Templars merge immediately at zero incremental cost
                (values 0.0 0.0)
                (values 50.0 (+ 150.0 (* 0.50 prereq-g))))] ; physics: 50M/150G next High Templar morph parent
           [else
            (values (exact->inexact (sc2-tech-node-min-cost node))
                    (+ (exact->inexact (sc2-tech-node-gas-cost node))
                       (* 0.50 prereq-g)))])) ; physics: immediate unit gas + amortized unstarted tech gas
       (define dt-fund
         (funding-wait-sec step-cmd-m step-cmd-g avail-m avail-g net-m-rate net-g-rate))
       (define dt-siege-build
         (siege-build-time-penalty-sec input we-plan u rdy tot units r-upgs p-upgs))
       (define w-fund (funding-discount-weight (+ dt-fund dt-siege-build) tau-horizon))

       ;; Smooth caster saturation dampener so pure casters complement rather than replace core units
       (define cur-u-sup (* eff-s (exact->inexact (count-equivalent-units units u))))
       (define cur-share (/ cur-u-sup tot-ally-sup))
       (define caster-damp
         (if (hash-ref PURE-SUPPORT-OR-CASTER-SYMS u #f)
             (/ 1.0 (+ 1.0 (* 4.0 (max 0.0 (- cur-share 0.15)))))
             1.0))

       ;; Role-specific tactical physics modifiers:
       ;; 1) Reaper opening scout attenuation past 250 enemy value
       ;; 2) Unupgraded Zealot / excess Sentry suppression vs Concussive Marauders (>= 25% share)
       ;; 3) Zerg Spire Corruptor Vespene priority vs >= 600 Armored capital air (0.25x Hydralisk)
       ;; 4) ZvP/ZvT Anti-Storm / Hive T3 transition (attenuate Ling+Hydra into Storm/Lance; boost Lurker/Ultra/Viper)
       (define e-marauder-sh
         (/ (* (ht-fl enemy-dist 'marauder 0.0) 125.0) tot-e-val)) ; physics: 125 resource Marauder share
       (define e-reaper-sh
         (/ (* (ht-fl enemy-dist 'reaper 0.0) 100.0) tot-e-val)) ; physics: 100 resource cliff-raider Reaper share
       (define armored-cap-air-val-sc
         (+ (* (ht-fl enemy-dist 'tempest 0.0) 425.0)       ; physics: 250M/175G Tempest
            (* (ht-fl enemy-dist 'carrier 0.0) 600.0)       ; physics: 350M/250G + Interceptors Carrier
            (* (ht-fl enemy-dist 'battlecruiser 0.0) 700.0) ; physics: 400M/300G Battlecruiser
            (* (ht-fl enemy-dist 'brood-lord 0.0) 550.0)))  ; physics: 300M/250G Brood Lord
       (define e-storm-cnt-sc
         (+ (ht-fl enemy-dist 'high-templar 0.0)
            (ht-fl enemy-dist 'archon 0.0)
            (ht-fl enemy-dist 'colossus 0.0)))
       (define e-storm-sh-sc
         (/ (+ (* 200.0 (ht-fl enemy-dist 'high-templar 0.0))
               (* 400.0 (ht-fl enemy-dist 'archon 0.0))
               (* 500.0 (ht-fl enemy-dist 'colossus 0.0)))
            tot-e-val)) ; physics: Psionic Storm / Shockwave / Thermal Lance AoE share
       (define sc-workers
         (+ (macro-step-input-mineral-harvesters input)
            (macro-step-input-gas-harvesters input)))
       (define bio-tank-confirmed-sc?
         (enemy-bio-tank-confirmed-from-input? input enemy-dist))
       (define e-tank-cnt-sc
         (+ (ht-fl enemy-dist 'siege-tank 0.0) (ht-fl enemy-dist 'siege-tank-sieged 0.0)))
       (define e-heavy-siege-cnt-sc
         (+ e-tank-cnt-sc
            e-storm-cnt-sc
            (ht-fl enemy-dist 'immortal 0.0)
            (ht-fl enemy-dist 'disruptor 0.0)
            e-pf-cnt-sc))
       (define enemy-gnd-siege-val-sc
         (for/fold ([sv 0.0])
                   ([es (in-list '(siege-tank siege-tank-sieged thor thor-ap immortal colossus disruptor
                                   archon high-templar lurker lurker-mp lurker-burrowed lurker-mp-burrowed
                                   planetary-fortress bunker photon-cannon spine-crawler))])
           (+ sv (* (ht-fl enemy-dist es 0.0)
                    (exact->inexact (max 75 (enemy-combat-unit-value es))))))) ; physics: >= 75 heavy ground siege anchor value
       (define enemy-air-sup-sc
         (for/fold ([as 0.0]) ([(e cnt) (in-hash enemy-dist)])
           (if (and (or (unit-stat-bool e 'flying?) (sc2-unit-is-flying-sym? e))
                    (not (hash-ref WEAPONLESS-SUPPORT-FLYER-SYMS e #f)))
               (let-values ([(_em _eg esup)
                             (unit-cumulative-cost-supply (if (eq? e 'viking-fighter) 'viking e))])
                 (+ as (* cnt (max 1.0 esup))))
               as)))
       (define ally-aa-sup-sc
         (for/fold ([as 0.0]) ([au (in-list cand-syms)])
           (define canon-au (if (eq? au 'viking-fighter) 'viking au))
           (if (or (eq? au 'queen) (sc2-unit-can-attack-air? canon-au))
               (let-values ([(_am _ag asup) (unit-cumulative-cost-supply canon-au)])
                 (define cnt-au (count-equivalent-units units au))
                 (define eff-cnt-au
                   (if (eq? au 'queen) (max 0 (- cnt-au r-bases-est)) cnt-au)) ; physics: subtract 1 inject Queen/base
                 (+ as (* (exact->inexact eff-cnt-au) (max 1.0 asup))))
               as)))
       (define aa-covers-air-sc?
         (or (<= enemy-air-sup-sc 1e-6)
             (>= ally-aa-sup-sc (* 0.85 enemy-air-sup-sc)))) ; physics: allied AA supply covers >= 0.85x enemy air supply
       (define zerg-anti-storm-or-hive?
         (and (eq? race 'Zerg)
              (or bio-tank-confirmed-sc? (< (/ air-val tot-e-val) 0.65)) ; physics: ground/mixed engagement
              (or (>= e-storm-cnt-sc 2.0) ; pro-data: >= 2 High Templar / Archon / Colossus splash anchors
                  (>= e-storm-sh-sc 0.15) ; pro-data: >= 15% enemy splash value
                  (and (>= e-heavy-siege-cnt-sc 3.0) ; physics: >= 3 Siege Tanks / Immortals / Disruptors / Splash demand Lurker/Viper/BL
                       (> (+ (count-equivalent-structures rdy 'lurker-den)
                             (count-equivalent-structures rdy 'hive))
                          0))
                  (and (memq (macro-step-input-enemy-race input) '(Protoss Terran))
                       (>= r-bases-est 4)
                       (>= sc-workers 50) ; pro-data: >= 4 bases & >= 50 Drones with Hive transitions to T3 siegebreakers
                       (> (count-equivalent-structures rdy 'hive) 0)))))
       (define n-sg-sc (count-equivalent-structures tot 'stargate))
       (define fp-sc-all (macro-step-input-perception input))
       (define owm-sc-all (macro-step-input-owm input))
       (define sum-sc-all (resolve-owm-summary owm-sc-all))
       (define eb-sc-all (if sum-sc-all (opponent-world-summary-known-bldg-counts sum-sc-all) (hasheq)))
       (define (eb-cnt-sc bs)
         (max (ht-int eb-sc-all bs 0)
              (if (frame-perception? fp-sc-all) (fp-enemy-count fp-sc-all bs) 0)))
       (define e-bc-confirmed-sc (confirmed-enemy-bc-count input enemy-dist))
       (define zerg-harass-air-only-sc?
         (and (eq? race 'Zerg)
              (enemy-low-share-air-harass-only? enemy-dist #:known-bldgs eb-sc-all #:fp fp-sc-all)
              (not (suspect-terran-corner-float? #f input #:update-stalemate? #f))))
       (define pvzt-1sg-zero-air-void-suppress?
         (and (eq? race 'Protoss)
              (eq? u 'void-ray)
              (memq (macro-step-input-enemy-race input) '(Zerg Terran))
              (<= n-sg-sc 1)
              (<= air-val 1e-6) ; physics: 0 enemy air combat units
              (<= cap-air-val 1e-6)
              (< e-bc-confirmed-sc 0.5) ; physics: confirmed Battlecruiser lifts VoidRay suppression
              (not (suspect-terran-corner-float? #f input #:update-stalemate? #f))
              (= (+ (eb-cnt-sc 'spire)
                    (eb-cnt-sc 'greater-spire)
                    (eb-cnt-sc 'fusion-core)
                    (eb-cnt-sc 'fleet-beacon))
                 0)))
       (define enemy-gnd-aa-vs-1sg-void?
         (let ([eb-has? (lambda (bs) (> (eb-cnt-sc bs) 0))])
           (and (not (or (eb-has? 'lurker-den)
                         (eb-has? 'lurker-den-mp)
                         (eb-has? 'fleet-beacon)
                         (eb-has? 'greater-spire)
                         (eb-has? 'fusion-core)))
                (or (> (+ (ht-fl enemy-dist 'hydralisk 0.0)
                          (ht-fl enemy-dist 'marine 0.0)
                          (ht-fl enemy-dist 'stalker 0.0))
                       0.05)
                    (eb-has? 'hydralisk-den)))))
       (define pvp-pure-gnd-void-suppress?
         (and (eq? race 'Protoss)
              (eq? u 'void-ray)
              (<= air-val 1e-6) ; physics: 0 enemy air units
              (<= cap-air-val 1e-6)
              (< e-bc-confirmed-sc 0.5) ; physics: confirmed Battlecruiser lifts VoidRay suppression
              (<= (+ (ht-fl enemy-dist 'colossus 0.0)
                     (ht-fl enemy-dist 'lurker 0.0)
                     (ht-fl enemy-dist 'lurker-burrowed 0.0))
                  0.05) ; physics: 0 Colossus / 0 Lurker pure ground engagement
              (or (= n-sg-sc 0)
                  (and (= n-sg-sc 1) enemy-gnd-aa-vs-1sg-void?))))
       (define zvp-cap-col-floor-sc?
         (and (eq? race 'Zerg)
              (eq? (macro-step-input-enemy-race input) 'Protoss)
              (or (>= (ht-fl enemy-dist 'colossus 0.0) 3.0) ; physics: >= 3 Colossi warrant 1.5x Corruptor AA floor
                  (>= (+ (ht-fl enemy-dist 'tempest 0.0)
                         (ht-fl enemy-dist 'void-ray 0.0)
                         (ht-fl enemy-dist 'carrier 0.0))
                      3.0) ; physics: >= 3 Tempest/VoidRay/Carrier air ships warrant 1.5x Corruptor AA floor
                  (>= (+ (ht-fl enemy-dist 'colossus 0.0)
                         (ht-fl enemy-dist 'tempest 0.0)
                         (ht-fl enemy-dist 'carrier 0.0))
                      3.0)))) ; physics: >= 3 Colossus+Tempest+Carrier T3 anchors (excludes 1-Colossus + 2-VoidRay harass)
       (define zvp-cap-col-sup-sc
         (+ (* 6.0 (ht-fl enemy-dist 'colossus 0.0)) ; sc2-constant: 6.0 supply per Colossus (air-targetable)
            (* 4.0 (ht-fl enemy-dist 'tempest 0.0))  ; sc2-constant: 4.0 supply per Tempest
            (* 4.0 (ht-fl enemy-dist 'void-ray 0.0)) ; sc2-constant: 4.0 supply per Void Ray
            (* 6.0 (ht-fl enemy-dist 'carrier 0.0)))) ; sc2-constant: 6.0 supply per Carrier
       (define zvt-heavy-tank-late-sc?
         (and (eq? race 'Zerg)
              (eq? (macro-step-input-enemy-race input) 'Terran)
              (>= (macro-step-input-frame input) 12096) ; pro-data: >= 9:00 (12096f @ 22.4fps) ZvT heavy-Tank BroodLord+Viper escalation window
              (>= e-tank-cnt-sc 6.0) ; physics: >= 6 Siege Tanks form overlapping 13t splash walls requiring BroodLord+Viper
              (< (/ air-val (max 1.0 tot-e-val)) 0.55))) ; physics: ground/mixed Tank army (never override pure air emergency)
       (define e-reaper-cnt-sc
         (max (ht-fl enemy-dist 'reaper 0.0)
              (if (frame-perception? fp-sc-all)
                  (exact->inexact (fp-enemy-count fp-sc-all 'reaper))
                  0.0)))
       (define early-mass-reaper-sc?
         (and (< (macro-step-input-frame input) 8064) ; pro-data: W57-P0-3 < 6:00 (8064f @ 22.4fps) early mass-Reaper response window (#5185191)
              (>= e-reaper-cnt-sc 3.0))) ; physics: >= 3 confirmed Reapers demand immediate ranged/fast anti-Reaper defense
       (define enemy-cap-air-sup-sc
         (+ (* 4.0 (ht-fl enemy-dist 'tempest 0.0)) ; sc2-constant: 4.0 supply per Tempest
            (* 6.0 (ht-fl enemy-dist 'carrier 0.0)) ; sc2-constant: 6.0 supply per Carrier
            (* 6.0 (ht-fl enemy-dist 'battlecruiser 0.0)) ; sc2-constant: 6.0 supply per Battlecruiser
            (* 4.0 (+ (ht-fl enemy-dist 'brood-lord 0.0) (ht-fl enemy-dist 'broodlord 0.0))) ; sc2-constant: 4.0 supply per Brood Lord
            (* 8.0 (ht-fl enemy-dist 'mothership 0.0)))) ; sc2-constant: 8.0 supply per Mothership
       (define role-mult
         (cond
           [(and (eq? u 'reaper) (> tot-e-val 250.0) (not early-mass-reaper-sc?)) 0.20] ; pro-data: Reaper scout role past opening (lifted vs early mass Reapers)
           [pvzt-1sg-zero-air-void-suppress? 0.0] ; physics: unconditionally suppress 1-Stargate VoidRay vs 0-air Zerg/Terran
           [pvp-pure-gnd-void-suppress?
            (if (= n-sg-sc 1) 0.05 0.28)] ; physics: suppress lone 1-Stargate Void Ray into Hydralisk/Marine/Stalker AA
           [(and zerg-harass-air-only-sc?
                 (eq? u 'corruptor)
                 (not zvp-cap-col-floor-sc?) ; physics: W55-P0-1C >= 3 Colossus/Tempest/VoidRay/Carrier demands 1.5x Corruptor floor
                 (= (count-equivalent-structures eff-bldgs-sc 'greater-spire) 0))
            (* 0.12 (clamp-fl (/ (/ air-val (max 1.0 tot-e-val)) 0.25) 0.10 1.0))] ; physics: continuous harass-air attenuation avoids Spire/Corruptor spam
           [(and zerg-harass-air-only-sc?
                 (eq? u 'mutalisk)
                 (or (>= enemy-gnd-aa-share-sc 0.15) ; physics: >= 15% ground AA (Stalker/Marine/Hydra/Archon) shreds 0-armor Mutalisks
                     (>= (ht-fl enemy-dist 'stalker 0.0) 3.0)
                     (>= (ht-fl enemy-dist 'archon 0.0) 1.0)
                     (>= (ht-fl enemy-dist 'marine 0.0) 6.0)
                     (>= (ht-fl enemy-dist 'hydralisk 0.0) 3.0)))
            0.08] ; physics: keep gas in ground Roach/Ravager/Hydra/Lurker instead of Mutalisks vs dominant ground + AA
           [(and zerg-harass-air-only-sc? (eq? u 'hydralisk) (> air-val 0.0))
            1.18] ; physics: dual-role Hydralisk covers low-share air harass while fighting >= 70% ground army
           [(and (eq? race 'Zerg)
                 (eq? u 'mutalisk)
                 (enemy-anti-muta-saturation? enemy-dist bio-tank-confirmed-sc?))
            0.03] ; physics: WidowMine/Viking/BC/Phoenix/Marine/Thor/Archon AA saturation shreds 0-armor Mutalisks
           [(and (eq? race 'Zerg)
                 bio-tank-confirmed-sc?
                 (eq? u 'corruptor)
                 (not (and zvt-heavy-tank-late-sc?
                           (> (+ (count-equivalent-structures eff-bldgs-sc 'hive)
                                 (count-equivalent-structures eff-bldgs-sc 'spire)
                                 (count-equivalent-structures eff-bldgs-sc 'greater-spire))
                              0)))) ; physics: W55-P0-1C allow Corruptor morph-parent staging for Brood Lords vs >= 6 Siege Tanks past 9:00
            0.18] ; physics: Bio-Tank Marine+Viking+Medivac counters pure Corruptor without capital air or BL morph path
           [(and (eq? race 'Protoss) (>= e-marauder-sh 0.25) (not (memq 'charge r-upgs))) ; pro-data: >= 25% Marauder share pre-Charge
            (case u
              [(zealot)   0.05] ; physics: 2.25-spd Zealot kited by Concussive Shells
              [(sentry)   (max 0.0 (- 0.45 (* 0.45 (exact->inexact (count-equivalent-units units 'sentry)))))] ; physics: 1 Guardian Shield aura saturates
              [(immortal) 1.45] ; physics: 50 Armored damage + Barrier crushes Marauders
              [(stalker)  1.30] ; physics: 6t 4.13-spd Armored damage kites/focuses Marauders
              [else       1.0])]
           [(and (eq? race 'Protoss) (>= e-reaper-sh 0.35)) ; pro-data: >= 35% cliff-jumping Reaper share demands fast ranged Gateway pursuit
            (case u
              [(zealot)   (if (memq 'charge r-upgs) 0.55 0.05)] ; physics: uncharged melee kited indefinitely across cliffs
              [(sentry)   (max 0.0 (- 0.35 (* 0.35 (exact->inexact (count-equivalent-units units 'sentry)))))] ; physics: <= 1 Sentry vs cliff Reapers
              [(immortal) 0.05] ; physics: slow 3.15-spd 275M Robo walker cannot chase Light Reapers across cliffs
              [(oracle void-ray phoenix tempest carrier colossus disruptor) 0.08] ; physics: 500G Stargate/Robo switch starves Stalkers vs Reaper flood
              [(stalker)  1.50] ; physics: 6t 4.13-spd Stalker locks down cliff-jumping Reapers
              [(adept)    1.30] ; physics: ranged Light bonus + Shade contests Reaper raids
              [else       1.0])]
           [(and (memq u '(hydralisk mutalisk))
                 (> (count-equivalent-structures rdy 'spire) 0)
                 (>= armored-cap-air-val-sc 600.0)) ; physics: >= 600 Armored capital air shifts Vespene to Spire Corruptors
            (if (eq? u 'mutalisk) 0.15 0.25)]
           [(and (eq? race 'Zerg)
                 (>= r-bases-est 3) ; pro-data: >= 3 Zerg bases unlocks Hydra/Lurker/Speedling vs mass Stalkers
                 (>= tot-e-val 400.0) ; physics: >= 400 confirmed enemy army value
                 (>= (/ (* (ht-fl enemy-dist 'stalker 0.0)
                           (exact->inexact (max 25 (enemy-combat-unit-value 'stalker))))
                        tot-e-val)
                     0.65) ; pro-data: >= 0.65 Stalker value share
                 (< (/ (for/fold ([sv 0.0])
                                 ([es (in-list '(archon high-templar colossus disruptor disruptor-phased
                                                 hellbat siege-tank siege-tank-sieged widow-mine widow-mine-burrowed
                                                 baneling baneling-burrowed lurker lurker-mp lurker-burrowed lurker-mp-burrowed))])
                         (+ sv (* (ht-fl enemy-dist es 0.0)
                                  (exact->inexact (max 25 (enemy-combat-unit-value es))))))
                       tot-e-val)
                    0.15)) ; physics: < 0.15 low AoE splash share
            (case u
              [(lurker)    1.80] ; physics: 9-10t Armored-bonus linear spines zone Blink Stalkers
              [(hydralisk) 1.50] ; physics: high-DPS ranged fire + Lurker morph parents out-trade Stalkers
              [(zergling)  (if (memq 'metabolic-boost r-upgs) 1.32 1.08)] ; physics: Speedling wrap pins Blink Stalkers
              [(roach)     (if (memq 'glial-reconstitution r-upgs) 0.68 0.35)] ; physics: slow Armored Roach kited by Blink Stalkers
              [(ravager)   0.75] ; physics: Blink dodges Corrosive Bile; shift gas to Hydralisk/Lurker
              [else        1.0])]
           [zerg-anti-storm-or-hive?
            (case u
              [(zergling)   0.38] ; physics: 35-HP Light Zerglings evaporate inside Storm / Siege Tank splash
              [(hydralisk)  (if (> (+ (count-equivalent-structures rdy 'lurker-den)
                                      (count-equivalent-structures rdy 'ultralisk-cavern))
                                   0)
                                0.45 ; physics: shift Hydralisk gas into Lurker morphs & Ultralisk/Viper
                                0.70)] ; physics: retain minimal Hydra parent pool until Lurker Den completes
              [(lurker)     1.65] ; physics: 9-10t burrowed spines outrange Gateway/Bio balls & contest Tanks
              [(ultralisk)  1.65] ; physics: 500-HP Chitinous Frenzy tanks Storm & crushes frontline arcs
              [(viper)      1.65] ; physics: 9t Abduct / Blinding Cloud neutralizes Siege Tanks, Colossi & Immortals
              [(brood-lord)
               (let* ([air-sh-bl (/ air-val (max 1.0 tot-e-val))]
                      [siege-sh-bl (/ enemy-gnd-siege-val-sc (max 1.0 tot-e-val))]
                      [aa-cov-w (if aa-covers-air-sc?
                                    1.0
                                    (clamp-fl (/ (- 0.50 air-sh-bl) 0.25) 0.0 1.0))] ; physics: smooth air-coverage gate (replaces 0.35 cliff)
                      [siege-w (clamp-fl (* 2.25 siege-sh-bl) 0.0 1.0)]) ; physics: smooth ground-siege value share scaling
                 (+ 1.0 (* 0.75 aa-cov-w (max siege-w (clamp-fl (/ (- 0.35 air-sh-bl) 0.20) 0.0 1.0)))))] ; physics: 10t Broodling siege breaks ground Tank/Immortal/Archon turtles
              [else         1.0])]
           [else 1.0]))
       (define zealot-val-share-sc
         (if (> tot-e-val 0.0)
             (/ (* (ht-fl enemy-dist 'zealot 0.0)
                   (exact->inexact (max 25 (enemy-combat-unit-value 'zealot))))
                tot-e-val)
             0.0))
       (define bio-infra-mult
         (if (not terran-bio-backbone-sc?)
             1.0
             (let ([rax-ex (clamp-fl (- (exact->inexact n-rax-sc) (* 2.0 (exact->inexact (max 1 n-fac-sc)))) 0.0 4.0)] ; physics: active multi-Barracks throughput lead
                   [upg-ex (exact->inexact (max 0 (min 5 (- inf-upg-cnt-sc veh-upg-cnt-sc))))] ; pro-data: researched Infantry upgrade lead over Vehicle track
                   [pure-light-gnd-flood?
                    (and (>= light-gnd-share-sc 0.65)
                         (< (/ (max 0.0 (- ground-val light-gnd-val-sc)) (max 1.0 tot-e-val)) 0.20)
                         (< e-reaper-sh 0.15))]) ; physics: >= 65% pure Light ground with < 20% Armored/non-Light ground
               (cond
                 [(memq u '(marine marauder ghost))
                  (if (and (eq? u 'marauder) pure-light-gnd-flood?)
                      0.55 ; physics: un-bonused single-target Marauder yields gas to Hellbat/Mine/Tank vs pure Light flood
                      (+ 1.0 (* 0.12 rax-ex) (* 0.09 upg-ex)))] ; physics: active multi-Barracks + Infantry-upgrade infrastructure affinity
                 [(and (memq u '(hellbat hellion thor cyclone))
                       (<= n-fac-sc 1) ; physics: 1 un-upgraded Factory supports Tanks/Mines, not bulk Mech main army
                       (= veh-upg-cnt-sc 0)
                       (or (not (memq u '(hellbat hellion)))
                           (and (< zealot-val-share-sc 0.45)
                                (< light-gnd-share-sc 0.65)
                                (not early-mass-reaper-sc?))) ; physics: >= 65% Light ground / >= 45% Zealot / <6:00 mass Reapers lifts 0.38x damper
                       (or (not (eq? u 'cyclone))
                           (not early-mass-reaper-sc?)) ; physics: W57-P0-3 early mass Reapers lifts Cyclone Lock-On damper
                       (or (not (eq? u 'thor))
                           (and (< cap-air-val-share 0.20)
                                (< enemy-cap-air-sup-sc 12.0)))) ; physics: W57-P0-1 >= 12 supply capital air lifts 0.38x Thor damper
                  0.38] ; governor-param: prevent 1 un-upgraded Factory from evicting 3..8 Barracks Bio + Ghost
                 [else 1.0]))))

       (define e-static-fort-cnt-sc
         (+ (max (ht-fl enemy-dist 'photon-cannon 0.0) (exact->inexact (eb-cnt-sc 'photon-cannon)))
            (max (ht-fl enemy-dist 'shield-battery 0.0) (exact->inexact (eb-cnt-sc 'shield-battery)))
            (max (ht-fl enemy-dist 'planetary-fortress 0.0) (exact->inexact (eb-cnt-sc 'planetary-fortress)))
            (max (ht-fl enemy-dist 'bunker 0.0) (exact->inexact (eb-cnt-sc 'bunker)))
            (max (ht-fl enemy-dist 'spine-crawler 0.0) (exact->inexact (eb-cnt-sc 'spine-crawler)))))
       (define zerg-fort-cap-air-endgame-sc?
         (and (eq? race 'Zerg)
              (>= e-static-fort-cnt-sc 6.0) ; pro-data: >= 6 Cannons/Turrets/PFs/Bunkers/Spines static fortification wall
              (> cap-air-val 1e-6) ; physics: paired with capital air (Tempest/Carrier/BC)
              (> (macro-step-input-frame input) 10752))) ; pro-data: > 8:00 (10752f) post-midgame Cannon+Tempest endgame
       (define e-light-air-cnt-sc
         (+ (ht-fl enemy-dist 'mutalisk 0.0)
            (ht-fl enemy-dist 'phoenix 0.0)
            (ht-fl enemy-dist 'banshee 0.0)
            (ht-fl enemy-dist 'oracle 0.0)))
       (define enemy-protoss-sc?
         (enemy-is-protoss-from-dist? enemy-dist (macro-step-input-enemy-race input)))
       (define fort-wall-mult
         (cond
           [zerg-fort-cap-air-endgame-sc?
            (case u
              [(zergling)
               (/ 1.0 (+ 1.0
                         (* 1.25 e-static-fort-cnt-sc)
                         (* 1.80 cap-air-val-share e-static-fort-cnt-sc)))] ; physics: steep continuous decay stops melee Ling feed into Cannon walls
              [(brood-lord) 2.40] ; physics: 10t Broodling volleys dismantle Cannon/Turret/PF fortifications out of range
              [(viper)      1.85] ; physics: 9t Abduct + Parasitic Bomb punishes stacked capital air behind static walls
              [(corruptor)  1.65] ; physics: Armored-bonus flyer counters Tempests/Carriers/BCs and morphs Brood Lords
              [(ravager)    1.30] ; physics: 9t Corrosive Bile snipes 7t static defense
              [else         1.0])]
           [(>= e-static-fort-cnt-sc 6.0) ; pro-data: >= 6 Cannons/Batteries/PFs/Bunkers/Spines demands long-range siegebreakers
            (case u
              [(tempest)       2.45] ; physics: 10-14t Kinetic Overload outranges 7t Photon Cannons & Shield Battery walls
              [(brood-lord)    2.15] ; physics: 10t Broodling volleys outrange ground static walls
              [(battlecruiser) (if enemy-protoss-sc?
                                   1.0 ; physics: W52-P0-1 Protoss Cannon+HT+Stalker walls punish unescorted Battlecruisers
                                   (if (>= cap-air-val-share 0.25) 1.85 1.35))] ; physics: 550-HP 3-armor hull + Yamato breaks TvT/TvZ fort walls
              [(disruptor)     1.65] ; physics: 13.5t 145-dmg Purification Nova bypasses Shield Battery heal rate
              [(siege-tank)    (if enemy-protoss-sc? 1.60 1.45)] ; physics: 13t Sieged Crucio artillery outranges 7t Cannons/Spines & 6t PFs
              [(ravager)       1.40] ; physics: 9t Corrosive Bile snipes 7t Cannons/Batteries/Bunkers without return fire
              [(liberator)     (if enemy-protoss-sc? 1.55 1.35)] ; physics: 10t Defender Mode zones entrenched fortification lines
              [(ghost)         (if enemy-protoss-sc? 1.35 1.0)] ; physics: 10t EMP strips Photon Cannon/Battery/HT shields
              [(colossus)      1.28] ; physics: 9t Extended Thermal Lance outranges 7t static defense
              [else            1.0])]
           [else 1.0]))
       (define enemy-stalker-cnt-sc (ht-fl enemy-dist 'stalker 0.0))
       (define enemy-stalker-val-sc (* 175.0 enemy-stalker-cnt-sc)) ; sc2-constant: 175 resource value per Stalker
       (define enemy-stalker-share-sc (/ enemy-stalker-val-sc (max 1.0 tot-e-val)))
       (define protoss-overprod-clamp-mult
         (cond
           [(and (eq? u 'warp-prism) (>= live-prisms 1))
            0.0] ; physics: 1 active Warp Prism saturates Phasing warp-in + pickup utility
           [(eq? u 'oracle)
            (define live-oracles-sc (count-equivalent-units units 'oracle))
            (define prod-oracles-sc
              (max live-oracles-sc (ht-int (macro-step-input-produced-unit-counts input) 'oracle 0)))
            (define lost-oracles-sc (max 0 (- prod-oracles-sc live-oracles-sc)))
            (define oracle-sup-sc (* 3.0 (exact->inexact live-oracles-sc))) ; sc2-constant: 3.0 supply per Oracle
            (define oracle-sup-ratio-sc (/ oracle-sup-sc (max 6.0 ally-non-caster-combat-sup)))
            ;; W47-OPEN-4c + W54-P0-2 (#5185655): Continuous diminishing returns by 1/(1 + oracle_sup_ratio),
            ;; enemy ground AA share, AND steep PvP Stalker-mass saturation past 1-2 live/built Oracles!
            (define gnd-aa-pen-sc
              (if (and (= live-oracles-sc 0) (= lost-oracles-sc 0) (< enemy-ranged-aa-dps 90.0))
                  1.0 ; physics: 1st opening/revelation Oracle stays viable before heavy AA volley mass forms
                  (/ 1.0 (+ 1.0
                            (* 3.5 enemy-gnd-aa-share-sc
                               (+ 0.50 (* 0.50 (exact->inexact (+ live-oracles-sc lost-oracles-sc))))))))) ; physics: smooth ranged ground-AA focus penalty
            (define sup-dim-sc
              (/ 1.0 (+ 1.0 (* 4.0 oracle-sup-ratio-sc) (* 2.5 (sqr oracle-sup-ratio-sc))))) ; physics: continuous 1/(1+oracle_sup_ratio) diminishing returns
            (define extra-oracle-dim-sc
              (if (>= live-oracles-sc 1)
                  (/ 1.0 (+ 1.0 (* 3.0 (exact->inexact live-oracles-sc)))) ; physics: 1st Revelation/harass Oracle covers utility role
                  (/ 1.0 (+ 1.0 (* 1.5 (exact->inexact lost-oracles-sc) enemy-gnd-aa-share-sc))))) ; physics: lost Oracles into ground AA curb re-buy
            (define pvp-stalker-oracle-dim-sc
              (if (and (eq? race 'Protoss)
                       enemy-protoss-sc?
                       (>= enemy-stalker-share-sc 0.30)) ; physics: >= 30% PvP Stalker share 3-volleys 4t 160-EHP Oracles
                  (let ([built-oracles-fl (exact->inexact (max 0 (+ live-oracles-sc lost-oracles-sc)))])
                    (/ 1.0 (+ 1.0
                              (* 4.5 enemy-stalker-share-sc built-oracles-fl)
                              (* 3.0 (sqr built-oracles-fl))))) ; physics: steep PvP Stalker diminishing returns past 1st Oracle
                  1.0))
            (* sup-dim-sc gnd-aa-pen-sc extra-oracle-dim-sc pvp-stalker-oracle-dim-sc)]
           [(eq? u 'phoenix)
            (define live-phoenix-sc (count-equivalent-units units 'phoenix))
            (cond
              [(and (< (/ air-val (max 1.0 tot-e-val)) 0.22) ; physics: < 22% enemy air gives 0-ground-weapon Phoenix little targets
                    (< e-light-air-cnt-sc 2.0)) ; physics: < 2 enemy Light air units
               0.10]
              [(and (>= live-phoenix-sc 4) ; pro-data: <= 4 Graviton Lift Phoenixes without enemy Light air flock
                    (< e-light-air-cnt-sc 3.0))
               0.08]
              [else 1.0])]
           [(and (eq? u 'immortal)
                 (>= light-gnd-share-sc 0.45) ; physics: >= 45% Light ground flood (Chargelots/Marines/Zerglings)
                 (>= (count-equivalent-units units 'immortal) 4) ; pro-data: >= 4 Immortals saturates anti-Armored anchor vs Light flood
                 (< (/ (- ground-val light-gnd-val-sc) (max 1.0 tot-e-val)) 0.45))
            0.45]
           [else 1.0]))

       ;; Generalized Lanchester ranged/mixed combat efficiency (`exponent ~ 1.7` -> `0.59` power,
       ;; rising smoothly toward `0.66` against stacked capital-air fleets where high-EHP / high-alpha
       ;; capital counters avoid surface-area/cliff/armor collapse!), discounted by `exp(-dt_fund / tau_horizon)`.
       (define e-phoenix-cnt-sc (ht-fl enemy-dist 'phoenix 0.0))
       (define e-muta-cnt-sc (ht-fl enemy-dist 'mutalisk 0.0))
       (define early-tvp-3gate-chargelot-sc?
         (detect-early-tvp-3gate-chargelot-rush? input enemy-dist))
       (define terran-anti-zealot-mult
         (if (and (eq? race 'Terran)
                  (or (>= zealot-val-share-sc 0.45) ; pro-data: >= 45% Chargelot flood demands Mine + Hellbat screen
                      early-tvp-3gate-chargelot-sc?)) ; physics: W62-P0-2D < 5:00 3-Gate Chargelot surge (#5189896)
             (case u
               [(hellbat)    1.85] ; physics: 135-HP bio-healed Infernal flame cone screens Chargelot surrounds
               [(widow-mine) (if early-tvp-3gate-chargelot-sc? 1.90 1.65)] ; physics: 125+35 shield Sentinel Missile AoE vaporizes Chargelots without Tank friendly fire
               [(marauder)   (if early-tvp-3gate-chargelot-sc? 1.35 1.0)] ; physics: Concussive Marauders kite/tank early Chargelot rush
               [(hellion)    1.25] ; physics: linear Light flame kiting before Armory finishes
               [(siege-tank) 0.72] ; physics: Chargelot melee contact causes Sieged Tank friendly-fire splash
               [else         1.0])
             1.0))
       (define terran-anti-phoenix-mult
         (if (and (eq? race 'Terran) (>= e-phoenix-cnt-sc 4.0)) ; physics: >= 4 Phoenixes reach GravitonBeam lift saturation
             (case u
               [(marine)               1.55] ; physics: 1-supply hitscan Gauss Rifle swarm overwhelms GravitonBeam energy
               [(widow-mine thor)      1.65] ; physics: Shield-bonus Sentinel splash & Massive Graviton-immune Javelin AA
               [(viking viking-fighter) 1.10] ; physics: W54-P0-4B Marines/Mines/Thors counter Light Phoenixes without overbuilding Armored Vikings
               [(marauder siege-tank)
                (clamp-fl (- 0.52 (* 0.025 (- e-phoenix-cnt-sc 4.0))) 0.24 0.52)] ; physics: 0-AA non-Massive ground lifted freely
               [else                   1.0])
             1.0))
       (define terran-anti-muta-mult
         (if (and (eq? race 'Terran) (>= e-muta-cnt-sc 3.0)) ; physics: >= 3 Mutalisks requires dense hitscan + splash AA
             (let ([gnd-sh-muta (/ ground-val (max 1.0 tot-e-val))]
                   [heavy-muta-flock? (or (>= e-muta-cnt-sc 8.0) (< (/ ground-val (max 1.0 tot-e-val)) 0.40))]) ; physics: >= 8 Mutas or <40% ground
               (case u
                 [(thor)                  1.80] ; physics: 10t Javelin Light-bonus AoE splash shreds clumped 0-armor Mutalisks
                 [(widow-mine)            1.55] ; physics: 1.75t 40-splash Sentinel Missile punishes 3t Glave Wurm clumps
                 [(marine)                (if heavy-muta-flock? 1.40 1.08)] ; physics: surge Marines vs Muta flock; preserve Bio-Tank balance vs Ling-Bane
                 [(viking viking-fighter) 1.30] ; physics: 9t ranged air escort chases retreating Mutalisks
                 [(marauder)              (if heavy-muta-flock? 0.38 0.80)] ; physics: damp 0-AA Marauders vs Mutalisk flock
                 [(siege-tank)            (if (< gnd-sh-muta 0.35) 0.42 1.0)] ; physics: keep Tanks vs >=35% Ling-Bane; damp vs pure Muta flock
                 [else                    1.0]))
             1.0))
       ;; W61-P0-2E (#5189894): Protoss PvZ Emergency Anti-Mutalisk AA Surge.
       ;; Triggered the instant >= 1 Spire/GreaterSpire or >= 3 Mutalisks are observed/tracked.
       (define pvz-anti-muta-emerg-sc?
         (and (eq? race 'Protoss)
              (eq? (macro-step-input-enemy-race input) 'Zerg)
              (or (>= e-muta-cnt-sc 3.0) ; physics: >= 3 Mutalisks shreds mineral lines & non-AA ground
                  (>= (+ (eb-cnt-sc 'spire) (eb-cnt-sc 'greater-spire)) 1)))) ; physics: >= 1 Spire predicts imminent Mutalisk flock
       (define protoss-anti-muta-mult
         (if pvz-anti-muta-emerg-sc?
             (let ([muta-ramp (clamp-fl (* 0.14 (max 0.0 (- e-muta-cnt-sc 2.0))) 0.0 0.85)]) ; physics: continuous Mutalisk flock intensity
               (case u
                 [(phoenix)      (+ 2.35 muta-ramp)] ; physics: 5.95-spd +5 vs Light Phoenix hard-counters Mutalisks
                 [(stalker)      (+ 1.95 (* 0.75 muta-ramp))] ; physics: immediate Gateway/WarpGate ranged AA protects mineral lines
                 [(archon)       (if (> (count-equivalent-structures rdy 'templar-archive) 0)
                                     1.40 ; physics: ready Archive Archon splash punishes clumped Mutalisks
                                     0.40)] ; physics: do not detour into TemplarArchive ahead of Stargate->Phoenix
                 [(void-ray)     0.55] ; physics: slow Void Ray kited by Mutalisks; route Stargate slots to Phoenix
                 [(high-templar) (if (> (count-equivalent-structures rdy 'templar-archive) 0) 1.0 0.20)]
                 [(zealot adept immortal colossus disruptor dark-templar)
                  0.18] ; physics: 0-AA ground units cannot shoot Mutalisks; shift budget to Stalker + Phoenix
                 [else           1.0]))
             1.0))
       (define lanch-exp
         (if (and (> e-tempest-cnt-sc 3.0) ; physics: >= 4 Tempests 14t +22 vs Massive denies capital-air Lanchester boost
                  (or (memq u '(carrier brood-lord))
                      (and (eq? u 'battlecruiser) (>= e-tempest-cnt-sc 10.0)))) ; physics: >= 10 Tempests volley-1-shot even Tactical Jump BCs
             0.59 ; physics: base Lanchester exponent for Massive capitals outranged by Tempests
             (+ 0.59 (* 0.07 cap-air-val-share)))) ; physics: 0.59..0.66 Lanchester exponent vs capital air
       (define terran-aa-parity-tgt-sc
         (if (>= enemy-cap-air-sup-sc 12.0)
             (+ 1.25 (* 0.55 (clamp-fl (/ (- enemy-cap-air-sup-sc 8.0) 16.0) 0.0 1.0))) ; physics: W57-P0-1 scales AA parity target smoothly from 1.39x to 1.80x vs heavy capital air
             1.25)) ; physics: baseline 1.25x proportional AA parity target
       (define terran-viking-parity-mult
         (if (and (eq? race 'Terran) (memq u '(viking viking-fighter)))
             (cond
               [(<= t-vik-threat-sup 0.1)
                0.05] ; physics: zero enemy air-combat + Colossus threat decays air-only Viking
               [(> t-aa-parity-ratio terran-aa-parity-tgt-sc)
                (exp (- (* 4.5 (- t-aa-parity-ratio terran-aa-parity-tgt-sc))))] ; physics: smooth exponential decay once allied AA >= proportional parity target
               [(>= enemy-cap-air-sup-sc 12.0) ; physics: W57-P0-1 heavy capital air boosts Viking muster surge smoothly below parity
                (let ([cap-def (clamp-fl (/ (- terran-aa-parity-tgt-sc t-aa-parity-ratio) terran-aa-parity-tgt-sc) 0.0 1.0)]
                      [cap-load (clamp-fl (/ (- enemy-cap-air-sup-sc 8.0) 16.0) 0.25 1.80)]) ; physics: continuous capital-air fleet intensity
                  (+ 1.0 (* 1.10 cap-def (+ 0.55 (* 0.45 cap-load)))))]
               [(and (>= t-vik-threat-sup 4.0) ; physics: real air-combat/air-control threat below parity boosts Viking air superiority
                     (< (ht-fl enemy-dist 'battlecruiser 0.0) 4.0) ; physics: mass BCs (>= 4) keep Thor HIP parity alongside Vikings
                     (or (>= e-tank-cnt-sc 2.0) (>= t-vik-threat-sup 6.0)))
                (let ([air-ctrl-def (clamp-fl (/ (- 1.25 t-aa-parity-ratio) 1.25) 0.0 1.0)]
                      [tank-vis-w (clamp-fl (/ e-tank-cnt-sc 4.0) 0.0 1.0)]) ; physics: Siege Tank lines amplify flying vision priority
                  (+ 1.0 (* 1.35 air-ctrl-def (+ 0.45 (* 0.85 tank-vis-w)))))]
               [else 1.0])
             1.0))
       ;; W57-P0-1 (#5185742/#5185744/#5185276): Terran Anti-Capital-Air Thor High-Impact Payload (11t vs Massive)
       ;; + Viking Surge. Against >= 12 supply Tempests/BCs/Carriers/BroodLords, scales Thor target supply
       ;; smoothly to ~36-60 supply (6-10 Thors at >= 24 cap-air supply) with continuous exponential saturation
       ;; above proportional target, while keeping Battlecruisers from starving Thors!
       (define terran-anti-cap-air-mult
         (if (and (eq? race 'Terran) (>= enemy-cap-air-sup-sc 12.0)) ; physics: >= 12 supply capital air activates Thor HIP + Viking surge
             (let* ([cap-load-t (clamp-fl (/ (- enemy-cap-air-sup-sc 8.0) 16.0) 0.25 2.25)] ; physics: continuous capital-air intensity (1.0 at 24 sup)
                    [thor-tgt-sup-sc (clamp-fl (* 1.50 enemy-cap-air-sup-sc) 18.0 60.0)] ; physics: continuous supply-proportional Thor target (~36-60 sup at >= 24 cap-air)
                    [live-thor-sup-sc (* 6.0 (exact->inexact (count-equivalent-units units 'thor)))] ; sc2-constant: 6.0 supply per Thor
                    [thor-sat-decay
                     (exp (- (* 2.2 (max 0.0 (/ (- live-thor-sup-sc thor-tgt-sup-sc)
                                                (max 18.0 thor-tgt-sup-sc))))))] ; physics: smooth saturation above proportional Thor supply
                    [thor-underbuilt? (< live-thor-sup-sc (* 0.65 thor-tgt-sup-sc))])
               (case u
                 [(thor)
                  (* (+ 1.85 (* 0.90 cap-load-t)) thor-sat-decay)] ; physics: 11t High-Impact Payload +25 vs Massive crushes Tempests/BCs/Carriers/BLs
                 [(battlecruiser)
                  (if (or (>= e-tempest-cnt-sc 3.0)
                          (and (not (eq? (macro-step-input-enemy-race input) 'Terran)) thor-underbuilt?))
                      0.55 ; physics: do not starve 11t HIP Thors into 14t anti-Massive Tempests or non-TvT capital air before Thor core forms
                      1.0)]
                 [else 1.0]))
             1.0))
       (define pvt-vr-suppressed-bc-sc?
         (and (eq? race 'Protoss)
              (eq? (macro-step-input-enemy-race input) 'Terran)
              (pvt-void-ray-suppressed-by-terran-aa? enemy-dist e-bc-confirmed-sc)))
       (define protoss-anti-bc-mult
         (if (and (eq? race 'Protoss) (>= e-bc-confirmed-sc 1.0)) ; physics: >= 1 confirmed Battlecruiser prioritizes anti-BC core
             (case u
               [(void-ray) (if pvt-vr-suppressed-bc-sc?
                               0.0 ; physics: W59-P0-2D zero Void Rays vs BC + >= 3 Thors / >= 8 Vikings / >= 14 CVW Mech (#5185284)
                               (+ 1.55 (clamp-fl (* 0.12 e-bc-confirmed-sc) 0.0 0.65)))] ; physics: Prismatic Alignment +6 vs Armored shreds pure early BCs
               [(tempest)  (+ (if pvt-vr-suppressed-bc-sc? 2.05 1.65)
                              (clamp-fl (* 0.15 e-bc-confirmed-sc) 0.0 0.75))] ; physics: 14t +22 vs Massive forces BC Tactical Jump & dominates Mech AA
               [(stalker)  (+ (if pvt-vr-suppressed-bc-sc? 1.50 1.35)
                              (if (memq 'blink r-upgs) 0.25 0.10))] ; physics: Blink Stalkers intercept Tactical Jump & focus low-HP BCs
               [(sentry)   0.20] ; physics: 5-dmg beam is negated by 3-armor Battlecruiser hull
               [(archon)   (if pvt-vr-suppressed-bc-sc? 1.15 0.55)] ; physics: non-Armored 350-shield Archons tank Thors/Vikings/Mines alongside Tempests
               [(high-templar) (if pvt-vr-suppressed-bc-sc? 1.25 1.0)] ; physics: Feedback + Storm punishes BCs & Thor/Viking clumps
               [(zealot immortal colossus disruptor)
                (if (>= cap-air-val-share 0.30) 0.35 0.65)] ; physics: 0-AA ground shifts gas to Stargate/Blink counters vs BCs
               [else       1.0])
             1.0))
       (define e-factory-cnt-sc
         (max (+ (eb-cnt-sc 'factory) (eb-cnt-sc 'factory-flying))
              (eb-cnt-sc 'factory-techlab))) ; physics: deduplicate Factory + attached TechLab add-on
       (define pvt-has-sg-sc?
         (> (count-equivalent-structures eff-bldgs-sc 'stargate) 0))
       (define pvt-late-heavy-tank-sc?
         (and (eq? race 'Protoss)
              (eq? (macro-step-input-enemy-race input) 'Terran)
              (< e-bc-confirmed-sc 1.0)
              (or (and (>= (macro-step-input-frame input) 11424) ; pro-data: W61-P0-2D >= 8:30 (11424f @ 22.4fps) PvT anti-Tank Skytoss wing window (#5187711)
                       (>= r-bases-est 3) ; pro-data: >= 3 bases sustains Stargate -> Fleet Beacon -> Tempest transition
                       (or (>= e-tank-cnt-sc 5.0) ; physics: >= 5 Siege Tanks form overlapping 13t ground-denial splash walls
                           (and (>= e-factory-cnt-sc 2) (>= e-tank-cnt-sc 3.0)))) ; physics: >= 2 Factories + >= 3 Tanks predicts 15..30 Tank wall escalation
                  (and (>= (macro-step-input-frame input) 8736) ; pro-data: W63-P0-2 >= 6:30 (8736f @ 22.4fps) early PvT anti-Tank FleetBeacon/Tempest window (#5187702)
                       (or (and (>= r-bases-est 3) ; pro-data: >= 3 bases with >= 6 Siege Tanks pivots to Tempests before 9:00
                                (>= e-tank-cnt-sc 6.0)) ; physics: >= 6 Siege Tanks establish overlapping 13t splash lock
                           (and (>= r-bases-est 2) ; pro-data: >= 2 bases with existing Stargate upgrades straight to FleetBeacon
                                pvt-has-sg-sc?
                                (or (>= e-tank-cnt-sc 5.0)
                                    (and (>= e-factory-cnt-sc 2) (>= e-tank-cnt-sc 4.0)))))))))
       (define protoss-anti-tank-mult
         (if (and (eq? race 'Protoss)
                  (or (>= e-tank-cnt-sc 4.0) ; physics: >= 4 Sieged Tanks shred 3t Archons across 13t splash arc
                      pvt-late-heavy-tank-sc?)
                  (< e-bc-confirmed-sc 1.0))
             (let* ([heavy-tank-load
                     (if pvt-late-heavy-tank-sc?
                         (clamp-fl (/ (- e-tank-cnt-sc 3.0) 8.0) 0.35 1.80) ; physics: continuous Siege Tank wall intensity past 8:30
                         0.0)]
                    [ally-cap-wing-sup-sc
                     (+ (* 4.0 (exact->inexact (count-equivalent-units units 'tempest))) ; sc2-constant: 4.0 supply per Tempest
                        (* 6.0 (exact->inexact (count-equivalent-units units 'carrier))))] ; sc2-constant: 6.0 supply per Carrier
                    [cap-wing-tgt-sup-sc
                     (clamp-fl (* 0.24 (max 80.0 tot-ally-sup)) 18.0 34.0)] ; physics: supply-scaled ~4-6 Tempest/Carrier wing (~18-34 supply)
                    [cap-wing-sat-sc
                     (exp (- (* 2.5 (max 0.0 (/ (- ally-cap-wing-sup-sc cap-wing-tgt-sup-sc)
                                                (max 12.0 cap-wing-tgt-sup-sc))))))]) ; physics: smooth saturation past ~4-6 capital wing supply
               (case u
                 [(archon)
                  (/ 1.0 (+ 1.0 (* 0.35 (- e-tank-cnt-sc 2.0))))] ; physics: continuous 3t-vs-13t range-attrition decay for short-range Archons
                 [(immortal)     1.38] ; physics: 50 Armored dmg + 100-HP Barrier absorbs Siege Tank volleys
                 [(disruptor)    1.48] ; physics: 13.5t Purification Nova outranges & deletes Sieged Tanks
                 [(tempest)
                  (if pvt-late-heavy-tank-sc?
                      (* (+ 1.65 (* 0.85 heavy-tank-load)) cap-wing-sat-sc) ; physics: W55-P0-1B 10-14t air siege breaks >= 8 Tank walls (#5185902)
                      (if (or (>= e-tank-cnt-sc 6.0) (>= r-bases-est 3)) 1.42 1.15))] ; physics: 10-14t air siege breaks Tank lines
                 [(carrier)
                  (if pvt-late-heavy-tank-sc?
                      (* (+ 1.50 (* 0.75 heavy-tank-load)) cap-wing-sat-sc) ; physics: W55-P0-1B Carrier Interceptors break Tank walls without taking ground splash
                      1.0)]
                 [(zealot)       (if (or (memq 'charge r-upgs) (>= r-bases-est 3)) 1.24 1.0)] ; physics: Chargelot contact triggers Tank friendly fire
                 [(high-templar)
                  (if (or (memq 'psi-storm r-upgs) (memq 'psistorm-tech r-upgs)
                          (memq 'psi-storm p-upgs) (memq 'psistorm-tech p-upgs))
                      1.35 ; physics: 9t Psi Storm punishes Bio+Tank clumps without merging away Storm Templars
                      1.12)]
                 [else           1.0]))
             1.0))
       (define sentry-dps-floor-mult
         (if (eq? u 'sentry)
             (let* ([eff-ratio (/ (+ sentry-sup-sc (if defend-rush-sc? 2.0 0.5))
                                  (max 4.0 ally-non-caster-combat-sup))] ; physics: Sentry support-to-DPS supply ratio
                    [excess (max 0.0 (- eff-ratio sentry-target-ratio-sc))])
               (exp (- (* (if defend-rush-sc? 14.0 10.0) excess)))) ; physics: smooth decay above support proportion
             1.0))
       ;; W49-OPEN-1: Smooth Anti-Planetary-Fortress Comp Discipline (#5186380)
       ;; Decays melee splash-feeders (Zergling/Baneling/Zealot) and boosts siege/anti-armor/anti-repair counters
       ;; whenever >= 1 enemy Planetary Fortress is confirmed (amplified by nearby repairing SCVs).
       (define anti-pf-mult
         (if (and (>= e-pf-cnt-sc 1.0)
                  (< (/ air-val (max 1.0 tot-e-val)) 0.55)) ; physics: ground/mixed engagement (do not override pure air emergency)
             (let ([pf-load (* pf-repair-mult-sc
                               (clamp-fl (+ 0.85 (* 0.45 (- e-pf-cnt-sc 1.0))) 0.85 2.25))]) ; physics: continuous PF + repair intensity
               (case race
                 [(Zerg)
                  (case u
                    [(zergling)   (/ 1.0 (+ 1.0 (* 2.60 pf-load)))] ; physics: 35-HP melee melts to 40-dmg 1.25t splash + 3-armor PF
                    [(baneling)   (/ 1.0 (+ 1.0 (* 3.00 pf-load)))] ; physics: 30-HP kamikaze splashes off 1500-HP Armored PF
                    [(ravager)    (if (>= e-tank-cnt-sc 8.0) ; physics: W61-P0-2A >= 8 Siege Tanks behind PF routes anti-Tank budget to Lurker/Viper/BL (#5188636)
                                      1.0
                                      (+ 1.0 (* 1.05 pf-load)))] ; physics: 9t Corrosive Bile ignores 3..5 armor and kills repairing SCVs
                    [(roach)      (if (>= e-tank-cnt-sc 8.0) ; physics: W59-P0-2C >= 8 Siege Tanks behind PF shreds 4t Armored Roaches (#5188704)
                                      1.0
                                      (+ 1.0 (* 0.55 pf-load)))] ; physics: 145-HP Armored ranged parent survives PF splash & morphs Ravagers
                    [(lurker)     (+ 1.0 (* 0.78 pf-load))] ; physics: 9-10t Armored-bonus linear spines outrange PF & cleave repairing SCVs
                    [(brood-lord) (+ 1.0 (* 0.90 pf-load))] ; physics: 10t Broodling artillery dismantles PF with zero return fire
                    [(viper)      (+ 1.0 (* 0.35 pf-load))] ; physics: Blinding Cloud / siege support vs PF+Tank lines
                    [else         1.0])]
                 [(Protoss)
                  (case u
                    [(zealot)     (/ 1.0 (+ 1.0 (* 1.25 pf-load)))] ; physics: melee Zealot takes full 1.25t PF splash
                    [(immortal)   (+ 1.0 (* 0.70 pf-load))] ; physics: 50 Armored dmg + Barrier bursts through 3-armor PF & SCV repair
                    [(tempest)    (+ 1.0 (* 0.90 pf-load))] ; physics: 10-14t air siege dismantles PF out of range
                    [(disruptor)  (+ 1.0 (* 0.75 pf-load))] ; physics: 13.5t 145-dmg Purification Nova wipes repairing SCVs & chunks PF
                    [else         1.0])]
                 [else
                  (case u
                    [(marine)        (/ 1.0 (+ 1.0 (* 0.45 pf-load)))] ; physics: 0-armor infantry takes PF splash vs 3-armor hull
                    [(siege-tank)    (+ 1.0 (* 0.80 pf-load))] ; physics: 13t 70-Armored siege artillery outranges 6t PF & splashes SCVs
                    [(liberator)     (+ 1.0 (* 0.72 pf-load))] ; physics: 10t Defender Mode zones repairing SCVs & chunks PF
                    [(battlecruiser) (+ 1.0 (* 0.85 pf-load))] ; physics: 10t 240-dmg Yamato Cannon ignores PF armor
                    [else            1.0])]))
             1.0))
       ;; W49-OPEN-2 + W50-P1-5 + W54-P0-2 (#5185648/#5187141/#5185655): PvP Midgame Charge/Blink + Robo-Splash
       ;; Commitment Before HT, AND Blink Stalker + Immortal + Archon/Colossus Core over Fragile Disruptors
       ;; whenever enemy Stalker share >= 30% and enemy Stalkers outnumber allied Stalkers!
       (define ally-stalker-cnt-sc (exact->inexact (count-equivalent-units units 'stalker)))
       (define pvp-stalker-outnum-sc?
         (and (eq? race 'Protoss)
              enemy-protoss-sc?
              (< (/ air-val (max 1.0 tot-e-val)) 0.35) ; physics: ground-dominant PvP Stalker/Immortal clash
              (>= enemy-stalker-share-sc 0.30) ; physics: >= 30% enemy Stalker share
              (> enemy-stalker-cnt-sc ally-stalker-cnt-sc))) ; physics: enemy Stalkers outnumber allied Stalkers
       (define pvp-stalker-press-sc
         (if pvp-stalker-outnum-sc?
             (clamp-fl (* enemy-stalker-share-sc
                          (- (/ enemy-stalker-cnt-sc (max 4.0 ally-stalker-cnt-sc)) 1.0))
                       0.15 2.0) ; physics: continuous Stalker outnumbering pressure ratio
             0.0))
       (define pvp-robo-splash-mult
         (let* ([base-splash
                 (if pvp-robo-splash-active-sc?
                     (let ([pvp-ball-scale (clamp-fl (/ (- enemy-pvp-gnd-sup-sc 10.0) 16.0) 0.25 1.45)]) ; physics: continuous PvP ground supply ramp
                       (case u
                         [(disruptor) (if pvp-stalker-outnum-sc?
                                          1.0 ; physics: W54-P0-2 do not boost fragile Disruptor when outnumbered by Blink Stalkers
                                          (+ 1.0 (* 1.35 pvp-ball-scale)))] ; physics: 13.5t 145-dmg Purification Nova deletes clumped Stalker/Immortal/Archon balls
                         [(colossus)  (+ 1.0 (* 1.15 pvp-ball-scale (+ 0.65 (* 0.35 light-gnd-share-sc))))] ; physics: 9t Extended Thermal Lance sweeps PvP lines
                         [(immortal)  1.18] ; physics: 50 Armored dmg + Barrier anchors PvP Stalker/Immortal frontline
                         [else        1.0]))
                     1.0)]
                [pvp-ht-defer?
                 (and pvp-midgame-robo-twilight-prio-sc?
                      (or (= (count-equivalent-structures rdy 'templar-archive) 0)
                          (= (count-equivalent-structures tot 'robotics-bay) 0)
                          (not (or (memq 'blink r-upgs) (memq 'blink p-upgs)
                                   (memq 'charge r-upgs) (memq 'charge p-upgs)))))]
                [ht-defer-mult
                 (if pvp-ht-defer?
                     (case u
                       [(high-templar) 0.25] ; physics: fragile 80-EHP pre-Storm HT outclassed by Charge/Blink + Robo before 10:00
                       [(archon)       (if (and pvp-stalker-outnum-sc?
                                                (> (count-equivalent-structures rdy 'templar-archive) 0))
                                           1.0 ; physics: ready Templar Archive Archon resists Stalker/Immortal Armored-bonus damage
                                           0.42)] ; physics: 3t Archon kited/focused before Blink/Charge + Immortal/Colossus anchor
                       [(immortal)     1.12] ; physics: Robo Immortal anchor precedes Templar transition in midgame PvP
                       [else           1.0])
                     1.0)]
                [pvp-stalker-core-mult
                 (if pvp-stalker-outnum-sc?
                     (case u
                       [(stalker)   (+ 1.0 (* 0.65 pvp-stalker-press-sc) (if (memq 'blink r-upgs) 0.28 0.15))] ; physics: Blink Stalkers contest Stalker mobility & focus fire
                       [(immortal)  (+ 1.0 (* 0.55 pvp-stalker-press-sc))] ; physics: 50 Armored dmg + Barrier dominates Stalker/Immortal trades
                       [(archon)    (+ 1.0 (* 0.35 pvp-stalker-press-sc))] ; physics: non-Armored 350-shield Archon negates Stalker/Immortal Armored bonus
                       [(colossus)  (+ 1.0 (* 0.28 pvp-stalker-press-sc))] ; physics: sustained 9t Colossus DPS behind Stalker/Immortal core
                       [(disruptor) (/ 1.0 (+ 1.0 (* 2.20 pvp-stalker-press-sc)))] ; physics: Blink Stalkers blink out of Nova & snipe fragile Disruptors
                       [(high-templar)
                        ;; W63-P0-2 (#5189677): Smooth continuous HT suppression vs >= 40% mass Blink Stalkers
                        ;; past a small HT/army baseline so gas flows into Stalkers/Immortals/Archons/Colossi.
                        (if (>= enemy-stalker-share-sc 0.40) ; physics: >= 40% mass Blink Stalkers focus-fires fragile 80-EHP HTs
                            (let* ([ally-ht-sup-sc (* 2.0 (exact->inexact (count-equivalent-units units 'high-templar)))] ; sc2-constant: 2.0 supply per High Templar
                                   [ht-base-sup (clamp-fl (* 0.05 tot-ally-sup) 2.0 4.0)] ; physics: <= 5% combat supply (1..2 HT) fragile caster baseline
                                   [ht-excess (max 0.0 (- (/ ally-ht-sup-sc ht-base-sup) 0.5))]) ; physics: smooth continuous HT/army excess ratio
                              (clamp-fl (/ 1.0 (+ 1.0 (* (+ 1.50 pvp-stalker-press-sc) ht-excess 2.0))) 0.25 1.0)) ; physics: continuous suppression past baseline HTs
                            1.0)]
                       [else        1.0])
                     1.0)])
           (* base-splash ht-defer-mult pvp-stalker-core-mult)))
       ;; W50-P1-4 (#5185646): Smooth Medivac Bio-Support Saturation (ZERO arbitrary integer caps!)
       (define medivac-bio-sat-mult
         (if (and (eq? race 'Terran) (eq? u 'medivac))
             (if (< bio-sup 4.0)
                 0.05 ; physics: < 4 Bio supply has no Medivac healing demand
                 (exp (- (* 18.0 medivac-excess-ratio-sc)))) ; physics: steep saturation decay past ~1 Medivac per 10-12 Bio supply
             1.0))
       ;; W49-OPEN-4: Smooth Ghost Target-Share Scaling by High-Value Spellcaster / Bio-Psionic Threat Supply (#5185023)
       (define ghost-threat-parity-mult
         (if (and (eq? race 'Terran) (eq? u 'ghost))
             (let* ([demand-ramp (clamp-fl (/ ghost-target-sup-sc 8.0) 0.08 1.0)] ; physics: decays cleanly to 0.08x when 0 HV spellcaster/bio-psi threats exist
                    [excess-ratio (max 0.0 (/ (- (+ live-ghost-sup-sc 2.0) (max 2.0 ghost-target-sup-sc))
                                              (max 4.0 ghost-target-sup-sc)))]
                    [sat-decay (exp (- (* 2.2 excess-ratio)))]) ; physics: smooth exponential saturation above threat-proportional Ghost supply
               (* demand-ramp sat-decay))
             1.0))
       ;; W51-P0-2 + W53-P0-3 (#5185904/#5186374): Smooth Zerg Anti-Siege-Tank Comp Discipline
       ;; 13t Sieged Tank splash vaporizes 30-HP Banelings before melee contact and 70-Armored shells shred
       ;; pure Roach-Hydra spam; boost Ravager/Viper/BroodLord strongly and allow modest flanking Zerglings
       ;; against heavy Marine screens while keeping Banelings Tank-decayed!
       (define e-tank-sieged-sc (ht-fl enemy-dist 'siege-tank-sieged 0.0))
       (define e-tank-sieged-share-sc
         (/ e-tank-sieged-sc (max 1.0 e-tank-cnt-sc)))
       (define e-marine-cnt-sc (ht-fl enemy-dist 'marine 0.0))
       (define enemy-race-sc (macro-step-input-enemy-race input))
       (define bio-tank-marine-screen-sc?
         (and (eq? enemy-race-sc 'Terran)
              (>= e-marine-cnt-sc 12.0))) ; physics: >= 12 Marines form a Bio screen around Siege Tanks
       (define zerg-anti-tank-tech-unlocked-sc?
         (or (> (count-equivalent-structures eff-bldgs-sc 'hive) 0)
             (> (count-equivalent-structures eff-bldgs-sc 'greater-spire) 0)
             (> (count-equivalent-structures eff-bldgs-sc 'spire) 0)
             (> (count-equivalent-structures eff-bldgs-sc 'lurker-den) 0)
             (> (count-equivalent-structures eff-bldgs-sc 'hydralisk-den) 0)
             (> (count-equivalent-structures eff-bldgs-sc 'infestation-pit) 0)
             (> (count-equivalent-structures eff-bldgs-sc 'lair) 0))) ; physics: W59-P0-2C higher anti-Tank tech unlocked (preserves Hatch-tech early Roach defense)
       (define zerg-anti-tank-mult
         (if (and (eq? race 'Zerg)
                  (>= e-tank-cnt-sc 4.0) ; physics: >= 4 Siege Tanks reach overlapping 13t splash kill-zone density
                  (or (< (/ air-val (max 1.0 tot-e-val)) 0.55) ; physics: ground/mixed engagement (never override pure air emergency)
                      (and (>= e-tank-cnt-sc 12.0) ; physics: W58-P0-3B >= 12 Siege Tanks still shreds Hydras even alongside air escorts (#5185283)
                           (< (/ air-val (max 1.0 tot-e-val)) 0.78)))) ; physics: never override pure air (>78%) emergency
             (let ([tank-splash-load
                    (* (clamp-fl (/ (- e-tank-cnt-sc 3.0) 5.0) 0.20 2.40) ; physics: continuous Siege Tank splash-line intensity
                       (+ 1.0 (* 0.60 e-tank-sieged-share-sc)))]) ; physics: sieged Tanks amplify overlapping splash lethality
               (case u
                 [(baneling)   (/ 1.0 (+ 1.0 (* 3.20 tank-splash-load)))] ; physics: 30-HP Banelings vaporize to 13t Tank splash before contact
                 [(zergling)   (if bio-tank-marine-screen-sc?
                                   (+ 1.0 (* 0.22 (clamp-fl (/ e-marine-cnt-sc 24.0) 0.20 1.0))) ; physics: modest flanking Zerglings wrap Bio-Tank Marine screen
                                   (/ 1.0 (+ 1.0 (* 0.35 tank-splash-load))))] ; physics: pure Mech Tanks shred Zerglings
                 [(ravager)    (if (and (>= e-tank-cnt-sc 8.0) ; physics: W61-P0-2A cap Ravager weight vs >= 8 Tanks once higher tech online (#5188636)
                                        zerg-anti-tank-tech-unlocked-sc?)
                                   (/ 1.35 (+ 1.0 (* 0.14 (max 0.0 (- e-tank-cnt-sc 8.0))))) ; physics: smooth cap 1.35x @ 8 Tanks -> 0.38x @ 26 Tanks (down from 4.46x)
                                   (+ 1.0 (* 0.90 tank-splash-load)))] ; physics: 9t Corrosive Bile forces Tank unsiege or kills < 8 Sieged Tanks
                 [(roach)      (if (and (>= e-tank-cnt-sc 8.0) ; physics: W59-P0-2C >= 8 Siege Tanks vaporize 4t Armored Roaches -> ~0.40x decay (#5188704)
                                        zerg-anti-tank-tech-unlocked-sc?)
                                   (/ 1.0 (+ 1.0 (* 0.85 (clamp-fl (/ (- e-tank-cnt-sc 4.0) 4.0) 1.0 2.20))
                                                 (* 0.55 e-tank-sieged-share-sc))) ; physics: steep continuous decay (~0.42x at 8 sieged Tanks -> ~0.30x at 16+ Tanks)
                                   (/ 1.0 (+ 1.0 (* 0.14 (max 0.0 (- tank-splash-load 0.40))))))] ; physics: preserve early Roach defense < 8 Tanks or Hatch-tech only
                 [(hydralisk)  (if (>= e-tank-cnt-sc 12.0) ; physics: W58-P0-3B >= 12 Siege Tanks vaporize 90-HP Hydras -> decay ~0.55x (#5185283)
                                   (/ 1.0 (+ 1.0 (* 0.82 (clamp-fl (/ (- e-tank-cnt-sc 6.0) 6.0) 0.50 1.25))))
                                   1.0)] ; physics: neutral Hydralisk weight below 12 Tanks
                 [(corruptor)  (if (and (>= e-tank-cnt-sc 12.0) ; physics: W58-P0-3B favor Corruptor AA + Brood Lord morph parents over Hydras vs >= 12 Tanks
                                        (or (> air-val 0.0) (> (count-equivalent-structures eff-bldgs-sc 'greater-spire) 0)))
                                   (+ 1.0 (* 0.25 tank-splash-load))
                                   1.0)]
                 [(lurker)     (if (and (>= e-tank-cnt-sc 8.0) zerg-anti-tank-tech-unlocked-sc?)
                                   (+ 1.15 (* 0.65 tank-splash-load)) ; physics: W61-P0-2A route mid/late anti-Tank budget directly to Lurker + Viper + BL
                                   (+ 1.0 (* 0.35 tank-splash-load)))] ; physics: 9-10t spines assist Bio-Tank trades without displacing Ravager/Viper/BL
                 [(viper)      (if zvt-heavy-tank-late-sc?
                                   (+ 1.35 (* 1.30 tank-splash-load)) ; physics: W55-P0-1C >= 6 Tanks past 9:00 demands 3-4 Vipers (Abduct+BlindingCloud)
                                   (+ 1.0 (* 1.05 tank-splash-load)))] ; physics: 9t Abduct + Blinding Cloud dismantle Sieged Tank lines
                 [(brood-lord) (if zvt-heavy-tank-late-sc?
                                   (+ 1.35 (* 1.45 tank-splash-load)) ; physics: W55-P0-1C >= 6 Tanks past 9:00 demands 6-8 Brood Lord siegebreaker core
                                   (+ 1.0 (* 1.15 tank-splash-load)))] ; physics: 10t Broodling volleys trigger Tank friendly-fire splash
                 [else         1.0]))
             1.0))
       ;; W53-P0-3 (#5186378/#5186382): Continuous ZvP/ZvZ Baneling Ground-Supply Saturation Decay
       ;; Volatile 0.5-supply kamikaze Banelings have diminishing marginal value past ~16-20% of ground combat supply.
       (define zerg-baneling-ratio-sat-mult
         (if (and (eq? race 'Zerg)
                  (eq? u 'baneling)
                  (not (eq? enemy-race-sc 'Terran)))
             (let* ([live-bane-sup (* 0.5 (exact->inexact (count-equivalent-units units 'baneling)))] ; sc2-constant: 0.5 supply per Baneling
                    [live-gnd-sup
                     (max 16.0
                          (+ (* 0.5 (exact->inexact (count-equivalent-units units 'zergling))) ; sc2-constant: 0.5 supply per Zergling
                             live-bane-sup
                             (* 2.0 (exact->inexact (count-equivalent-units units 'roach))) ; sc2-constant: 2.0 supply per Roach
                             (* 3.0 (exact->inexact (count-equivalent-units units 'ravager))) ; sc2-constant: 3.0 supply per Ravager
                             (* 2.0 (exact->inexact (count-equivalent-units units 'hydralisk))) ; sc2-constant: 2.0 supply per Hydralisk
                             (* 3.0 (exact->inexact (count-equivalent-units units 'lurker))) ; sc2-constant: 3.0 supply per Lurker
                             (* 6.0 (exact->inexact (count-equivalent-units units 'ultralisk)))))] ; sc2-constant: 6.0 supply per Ultralisk
                    [bane-sup-share (/ live-bane-sup live-gnd-sup)]
                    [excess-share (max 0.0 (- bane-sup-share 0.14))]) ; physics: decay volatile Baneling score steeply above 14% ground supply
               (exp (* -6.5 excess-share))) ; physics: continuous exponential saturation bounds ZvP/ZvZ Banelings smoothly
             1.0))
       ;; W61-P0-2B (#5188649/#5188712): ZvP Anti-Immortal/Archon/Colossus Roach & Zergling Decay.
       ;; Once HydraliskDen/LurkerDen/Spire is online, steeply decay Roaches vs >= 4 Immortals and
       ;; Zerglings vs >= 3 Archons / >= 2 Colossi / >= 4 Immortals+Archons, routing budget to Hydra+Lurker+BL.
       (define e-immortal-cnt-sc (ht-fl enemy-dist 'immortal 0.0))
       (define e-archon-cnt-sc (ht-fl enemy-dist 'archon 0.0))
       (define e-colossus-cnt-sc (ht-fl enemy-dist 'colossus 0.0))
       (define zvp-higher-gnd-tech-sc?
         (or (> (count-equivalent-structures eff-bldgs-sc 'hydralisk-den) 0)
             (> (count-equivalent-structures eff-bldgs-sc 'lurker-den) 0)
             (> (count-equivalent-structures eff-bldgs-sc 'spire) 0)
             (> (count-equivalent-structures eff-bldgs-sc 'greater-spire) 0)))
       (define zvp-anti-immortal-archon-mult
         (if (and (eq? race 'Zerg)
                  enemy-protoss-sc?
                  zvp-higher-gnd-tech-sc?
                  (< (/ air-val (max 1.0 tot-e-val)) 0.55)) ; physics: ground/mixed ZvP (never override pure air emergency)
             (let* ([imm-heavy? (>= e-immortal-cnt-sc 4.0)] ; physics: >= 4 Immortals deal 50 Armored dmg shredding 4t Roaches
                    [ling-shred? (or (>= e-archon-cnt-sc 3.0) ; physics: >= 3 Archons vaporize 35-HP Bio Zerglings
                                     (>= e-colossus-cnt-sc 2.0) ; physics: >= 2 Colossi sweep Light Zerglings
                                     (>= (+ e-immortal-cnt-sc e-archon-cnt-sc) 4.0))] ; physics: >= 4 Immortals+Archons melt Ling/Roach spam
                    [imm-load (if imm-heavy? (clamp-fl (/ (- e-immortal-cnt-sc 2.0) 4.0) 0.50 2.50) 0.0)]
                    [splash-load (if ling-shred?
                                     (clamp-fl (/ (+ (* 1.25 e-archon-cnt-sc) (* 1.60 e-colossus-cnt-sc) (* 0.50 e-immortal-cnt-sc)) 5.0) 0.50 2.60)
                                     0.0)]
                    [promo-load (max imm-load splash-load)])
               (if (> promo-load 0.0)
                   (case u
                     [(roach)      (if imm-heavy?
                                       (/ 1.0 (+ 1.0 (* 1.45 imm-load))) ; physics: steep continuous decay (~0.58x at 4 Immortals -> ~0.22x at 12+)
                                       1.0)]
                     [(ravager)    (if (>= e-immortal-cnt-sc 6.0)
                                       (/ 1.0 (+ 1.0 (* 0.45 (- imm-load 0.50)))) ; physics: curb Roach->Ravager drain vs >= 6 Immortals
                                       1.0)]
                     [(zergling)   (if ling-shred?
                                       (/ 1.0 (+ 1.0 (* 1.75 splash-load))) ; physics: steep continuous decay vs Archon/Colossus/Immortal splash
                                       1.0)]
                     [(baneling)   (if (and (or imm-heavy? ling-shred?)
                                            (< (ht-fl enemy-dist 'zealot 0.0) 8.0)) ; physics: 30-HP Banelings never displace Hydra/Lurker vs Armored Immortals/Archons
                                       (/ 1.0 (+ 1.0 (* 1.35 promo-load)))
                                       1.0)]
                     [(hydralisk)  (+ 1.0 (* 0.50 promo-load))] ; physics: non-Armored high-DPS Hydralisks shred Immortals & Archons
                     [(lurker)     (+ 1.0 (* 0.70 promo-load))] ; physics: 9-10t spines outrange Immortals/Archons & hold ground
                     [(brood-lord) (if (or (> (count-equivalent-structures eff-bldgs-sc 'spire) 0)
                                           (> (count-equivalent-structures eff-bldgs-sc 'greater-spire) 0)
                                           (and (>= (+ e-immortal-cnt-sc e-archon-cnt-sc e-colossus-cnt-sc) 8.0) ; physics: >= 8 heavy Protoss ground anchors justify Spire->BroodLord
                                                (< (ht-fl enemy-dist 'stalker 0.0) 20.0))) ; physics: < 20 Blink Stalkers avoids rushing Spire into mass Stalkers ahead of Lurker upgs
                                       (+ 1.0 (* 0.75 promo-load)) ; physics: 10t Broodling volleys neutralize Immortals, Archons & Colossi
                                       1.0)]
                     [else         1.0])
                   1.0))
             1.0))
       ;; W53-P0-1 (#5185884): PvZ Anti-Lurker Splash & Skytoss Transition
       ;; Against >= 4 confirmed Lurkers, boost Immortal + Colossus + HT Storm + Carrier/Tempest/Oracle
       ;; while decaying fragile Disruptors & melee Zealots into burrowed 9-10t spines!
       (define e-lurker-cnt-sc
         (+ (ht-fl enemy-dist 'lurker 0.0)
            (ht-fl enemy-dist 'lurker-mp 0.0)
            (ht-fl enemy-dist 'lurker-burrowed 0.0)
            (ht-fl enemy-dist 'lurker-mp-burrowed 0.0)))
       (define pvz-anti-lurker-mult
         (if (and (eq? race 'Protoss)
                  (>= e-lurker-cnt-sc 4.0) ; physics: >= 4 burrowed/live Lurkers establish overlapping 9-10t spine kill zone
                  (< (/ air-val (max 1.0 tot-e-val)) 0.55)) ; physics: ground-dominant Lurker siege
             (let ([lurker-load (clamp-fl (/ (- e-lurker-cnt-sc 3.0) 6.0) 0.25 2.50)]) ; physics: continuous Lurker density ramp
               (case u
                 [(disruptor)    (/ 1.0 (+ 1.0 (* 3.80 lurker-load)))] ; physics: fragile Disruptor dies to burrowed Lurker spines & misses spread Lurkers
                 [(zealot)       (/ 1.0 (+ 1.0 (* 1.15 lurker-load)))] ; physics: melee Zealot melts crossing 9-10t Lurker spine zones
                 [(immortal)     (+ 1.0 (* 0.55 lurker-load))] ; physics: 50 Armored dmg + Barrier absorbs burrowed Lurker spines
                 [(colossus)     (+ 1.0 (* 0.55 lurker-load))] ; physics: 9t Extended Thermal Lance cleaves Hydra+Lurker lines safely
                 [(high-templar) (+ 1.0 (* 0.70 lurker-load))] ; physics: 9t Psi Storm melts burrowed Lurkers & Hydra screens
                 [(carrier)      (+ 1.0 (* 0.75 lurker-load))] ; physics: Skytoss Carriers ignore ground Lurker spines
                 [(tempest)      (+ 1.0 (* 0.70 lurker-load))] ; physics: 10-14t air siege snipes burrowed Lurkers with Revelation/Observer
                 [(oracle)       (+ 1.0 (* 0.35 lurker-load))] ; physics: Revelation grants mobile 12t detection over burrowed Lurker lines
                 [else           1.0]))
             1.0))
       ;; W52-P0-1 (#5186383): Steeply decay Battlecruiser utility against Protoss Feedback /
       ;; anti-Massive / Stalker + Cannon fortification armies so Terran breaks Protoss turtles
       ;; with Siege Tank + Liberator + Bio + Medivac + Ghost (EMP) instead of BC suicide feeds.
       (define protoss-anti-bc-sup-sc
         (if enemy-protoss-sc?
             (+ (enemy-protoss-anti-bc-threat-sup enemy-dist)
                (* 0.85 (max (ht-fl enemy-dist 'photon-cannon 0.0)
                             (exact->inexact (eb-cnt-sc 'photon-cannon))))) ; physics: static Photon Cannon AA focus
             0.0))
       (define terran-tvp-anti-bc-mult
         (if (and (eq? race 'Terran) enemy-protoss-sc? (eq? u 'battlecruiser))
             (if (> protoss-anti-bc-sup-sc 0.0)
                 (/ 1.0 (+ 1.0 (* 0.35 protoss-anti-bc-sup-sc))) ; physics: steep continuous decay vs HT Feedback / Stalker / VoidRay / Tempest / Cannon
                 0.60) ; physics: Protoss Warp-in Stalker/HT/Stargate access discourages unescorted BC pivots
             1.0))
       ;; W54-P1-5 (#5185032): ZvZ Anti-Roach Baneling Decay & Anti-Mutalisk Hydra/Corruptor Fast-Track.
       ;; Volatile Burst Banelings deal light-bonus splash wasted on 145-HP Armored Roaches; against >= 24
       ;; Roach/Ravager supply (>= 12 Roaches) decay Banelings smoothly and redirect gas into Roach/Ravager/Hydra/Lurker.
       ;; Against confirmed >= 4 Mutalisks in ZvZ, fast-track Hydralisk + ready-Spire Corruptor while curbing Banelings.
       (define enemy-zvz-roach-rav-sup-sc
         (if (and (eq? race 'Zerg) (eq? enemy-race-sc 'Zerg))
             (+ (* 2.0 (ht-fl enemy-dist 'roach 0.0)) ; sc2-constant: 2.0 supply per Roach
                (* 3.0 (ht-fl enemy-dist 'ravager 0.0))) ; sc2-constant: 3.0 supply per Ravager
             0.0))
       (define enemy-zvz-roach-hydra-cnt-sc
         (if (and (eq? race 'Zerg) (eq? enemy-race-sc 'Zerg))
             (+ (ht-fl enemy-dist 'roach 0.0)
                (ht-fl enemy-dist 'ravager 0.0)
                (ht-fl enemy-dist 'hydralisk 0.0))
             0.0))
       (define zvz-ranged-tech-online-sc?
         (and (eq? race 'Zerg)
              (eq? enemy-race-sc 'Zerg)
              (> (+ (count-equivalent-structures rdy 'roach-warren)
                    (count-equivalent-structures rdy 'hydralisk-den)
                    (count-equivalent-structures rdy 'lurker-den))
                 0))) ; physics: W60-P0-2D preserve < 5:00 Ling/Bane defense before RoachWarren/HydraDen/LurkerDen ready
       (define zvz-roach-muta-mult
         (if (and (eq? race 'Zerg) (eq? enemy-race-sc 'Zerg))
             (let ([roach-m
                    (if (>= enemy-zvz-roach-rav-sup-sc 24.0) ; physics: >= 24 Roach+Ravager supply (>= 12 Roaches) punishes Light-splash Banelings
                        (let ([rl (clamp-fl (/ (- enemy-zvz-roach-rav-sup-sc 20.0) 20.0) 0.20 2.50)]) ; physics: continuous Armored Roach-line load
                          (case u
                            [(baneling)  (/ 1.0 (+ 1.0 (* 3.60 rl)))] ; physics: 16-dmg vs Armored Roaches wastes Vespene
                            [(roach)     (+ 1.0 (* 0.35 rl))] ; physics: Armored frontline matches Roach/Ravager core
                            [(ravager)   (+ 1.0 (* 0.55 rl))] ; physics: 9t Corrosive Bile + non-Armored DPS breaks Roach lines
                            [(hydralisk) (+ 1.0 (* 0.45 rl))] ; physics: high ranged DPS behind Roach frontline + AA cover
                            [(lurker)    (+ 1.0 (* 0.60 rl))] ; physics: Armored-bonus linear spines shred Roach/Ravager balls
                            [else        1.0]))
                        1.0)]
                   [ling-rhl-m
                    (if (and (eq? u 'zergling)
                             zvz-ranged-tech-online-sc?
                             (or (>= enemy-zvz-roach-hydra-cnt-sc 8.0) ; physics: W60-P0-2D >= 8 Roaches+Ravagers+Hydras shred 35-HP Zerglings (#5188432)
                                 (>= e-lurker-cnt-sc 2.0))) ; physics: >= 2 burrowed Lurkers vaporize melee Zerglings in overlapping spine lines
                        (let ([rhl-load (clamp-fl (max (/ enemy-zvz-roach-hydra-cnt-sc 8.0)
                                                       (/ e-lurker-cnt-sc 2.0))
                                                  1.0 2.50)]) ; physics: continuous ZvZ Roach+Hydra+Lurker anti-Ling lethality ramp
                          (/ 1.0 (+ 1.0 (* 1.95 rhl-load)))) ; physics: steep ~0.34x at 8 Roach/Hydra or 2 Lurkers down to ~0.17x vs mass Roach+Hydra+Lurker
                        1.0)]
                   [muta-m
                    (if (>= e-muta-cnt-sc 4.0) ; physics: >= 4 Mutalisks forms raiding flock demanding Hydra+Corruptor AA
                        (let ([ml (clamp-fl (/ (- e-muta-cnt-sc 3.0) 5.0) 0.20 2.40)] ; physics: continuous Mutalisk flock intensity
                              [spire-rdy-sc? (> (+ (count-equivalent-structures rdy 'spire)
                                                   (count-equivalent-structures rdy 'greater-spire))
                                                0)])
                          (case u
                            [(hydralisk) (+ 1.0 (* 0.95 ml))] ; physics: fast Lair ranged AA DPS protects bases & army
                            [(corruptor) (if spire-rdy-sc?
                                             (+ 1.0 (* 1.25 ml)) ; physics: 2-armor Spire flyer hard-counters Glave Wurm Mutalisks
                                             (+ 1.0 (* 0.65 ml)))]
                            [(baneling)  (/ 1.0 (+ 1.0 (* 2.40 ml)))] ; physics: 0-AA Banelings starve gas needed for Hydras/Corruptors
                            [(zergling)  (/ 1.0 (+ 1.0 (* 0.35 ml)))] ; physics: 0-AA ground kited freely by Mutalisk flocks
                            [else        1.0]))
                        1.0)])
               (* roach-m ling-rhl-m muta-m))
             1.0))
       ;; W55-P0-1B (#5186458/#5185902): PvT Bio Core Discipline (Charge Zealot + Colossus + Storm/Archon).
       ;; Smoothly decays Armored Stalker over-allocation past anti-drop/anti-Medivac coverage and suppresses
       ;; Void Rays (0 vs pure Bio without capital air/BC) because Stim Marines & Marauders shred Void Rays
       ;; and Armored Stalkers while Charge Zealots + Colossi + Storm + Archons dominate Bio engagements!
       (define enemy-terran-bio-sup-sc
         (if (eq? enemy-race-sc 'Terran)
             (+ (* 1.0 (ht-fl enemy-dist 'marine 0.0)) ; sc2-constant: 1.0 supply per Marine
                (* 2.0 (ht-fl enemy-dist 'marauder 0.0))) ; sc2-constant: 2.0 supply per Marauder
             0.0))
       (define enemy-terran-bio-val-sc
         (if (eq? enemy-race-sc 'Terran)
             (+ (* 50.0 (ht-fl enemy-dist 'marine 0.0)) ; sc2-constant: 50M per Marine
                (* 125.0 (ht-fl enemy-dist 'marauder 0.0))) ; sc2-constant: 100M/25G per Marauder
             0.0))
       (define enemy-terran-bio-share-sc (/ enemy-terran-bio-val-sc (max 1.0 tot-e-val)))
       (define pvt-bio-dominant-sc?
         (and (eq? race 'Protoss)
              (eq? enemy-race-sc 'Terran)
              (< e-bc-confirmed-sc 0.5) ; physics: confirmed Battlecruiser requires VoidRay/Stalker AA
              (<= cap-air-val 1e-6) ; physics: zero enemy capital air
              (< (/ air-val (max 1.0 tot-e-val)) 0.30) ; physics: ground Bio-dominant Terran
              (>= enemy-terran-bio-sup-sc 16.0) ; physics: >= 16 Terran Bio supply
              (>= enemy-terran-bio-share-sc 0.35))) ; physics: >= 35% Terran Bio value share
       (define pvt-bio-core-mult
         (if pvt-bio-dominant-sc?
             (let* ([bio-load (clamp-fl (/ (- enemy-terran-bio-sup-sc 12.0) 24.0) 0.25 1.50)] ; physics: continuous Bio army mass ramp
                    [live-stalker-sup-sc (* 2.0 ally-stalker-cnt-sc)] ; sc2-constant: 2.0 supply per Stalker
                    [enemy-med-drop-sup-sc
                     (+ (* 2.0 (ht-fl enemy-dist 'medivac 0.0)) ; sc2-constant: 2.0 supply per Medivac
                        (* 2.0 (+ (ht-fl enemy-dist 'viking-fighter 0.0) (ht-fl enemy-dist 'viking 0.0))) ; sc2-constant: 2.0 supply per Viking
                        (* 3.0 (+ (ht-fl enemy-dist 'liberator 0.0) (ht-fl enemy-dist 'liberator-ag 0.0) (ht-fl enemy-dist 'banshee 0.0))))] ; sc2-constant: 3.0 supply per Liberator/Banshee
                    [stalker-cov-tgt-sup
                     (max (* 0.16 (max 24.0 tot-ally-sup)) ; physics: ~16% anti-drop mobile Stalker screen floor
                          (+ 8.0 (* 0.90 enemy-med-drop-sup-sc)))] ; physics: anti-Medivac/drop coverage target
                    [stalker-bio-excess
                     (max 0.0 (/ (- live-stalker-sup-sc stalker-cov-tgt-sup)
                                 (max 8.0 stalker-cov-tgt-sup)))] ; physics: continuous excess above anti-drop Stalker coverage
                    [charge-or-tc-sc?
                     (or (memq 'charge r-upgs)
                         (memq 'charge p-upgs)
                         (> (count-equivalent-structures rdy 'twilight-council) 0))])
               (case u
                 [(void-ray)     0.0] ; physics: W55-P0-1B zero Void Rays vs pure Terran Bio (Stim Marines shred 250M/150G Void Rays)
                 [(stalker)      (* (if (>= enemy-terran-bio-sup-sc 24.0) 0.72 0.85) ; physics: Marauder Armored bonus punishes Stalker mass vs Bio
                                    (exp (- (* 2.4 stalker-bio-excess))))] ; physics: smooth decay past anti-drop/anti-Medivac coverage
                 [(zealot)       (if charge-or-tc-sc?
                                     (+ 1.0 (* 0.48 bio-load)) ; physics: Chargelots absorb Marauder hits & collapse Stim Bio
                                     (if (< e-marauder-sh 0.25) 1.10 1.0))] ; physics: preserve pre-Charge anti-Marauder guard
                 [(colossus)     (+ 1.0 (* 0.58 bio-load))] ; physics: 9t Extended Thermal Lance cleaves Light Marine+Marauder Bio balls
                 [(high-templar) (+ 1.0 (* 0.52 bio-load))] ; physics: 80-dmg Psi Storm melts Stimmed Bio clumps
                 [(archon)       (if (< e-tank-cnt-sc 4.0)
                                     (+ 1.0 (* 0.42 bio-load)) ; physics: non-Armored 350-shield Archon splash shreds Bio
                                     1.0)] ; physics: >= 4 Siege Tanks governed by protoss-anti-tank-mult
                 [else           1.0]))
             1.0))
       ;; W55-P0-1C (#5185745): ZvP >= 3 Colossus/Tempest/VoidRay/Carrier 1.5x Corruptor AA Supply Floor Boost.
       (define zvp-corruptor-floor-mult
         (if (and zvp-cap-col-floor-sc?
                  (eq? u 'corruptor)) ; physics: >= 3 Colossus/Tempest/VoidRay/Carrier demands 1.5x Corruptor supply floor
             (let* ([ally-cor-sup-sc (* 2.0 (exact->inexact (count-equivalent-units units 'corruptor)))] ; sc2-constant: 2.0 supply per Corruptor
                    [floor-sup-sc (* 1.50 zvp-cap-col-sup-sc)] ; physics: 1.5x Corruptor AA supply floor vs Protoss capital-air + Colossus
                    [cor-def-sc (max 0.0 (- floor-sup-sc ally-cor-sup-sc))])
               (if (> cor-def-sc 0.5)
                   (+ 1.25 (clamp-fl (/ cor-def-sc 12.0) 0.0 1.40)) ; physics: smooth ramp proportional to 1.5x Corruptor floor deficit
                   1.0))
             1.0))
       ;; W57-P1-4 (#5185275): PvT Zero-Void-Ray Discipline vs Terran Cyclone/Viking/WidowMine Mech.
       ;; Lock-On Cyclones + 9t Armored-bonus Vikings + Widow Mine AoE splash annihilate 250M/150G Armored Void Rays;
       ;; suppress Void Rays to 0 whenever Cyclone+Viking+WidowMine >= 8 supply with < 2 Battlecruisers and favor
       ;; Immortal + Blink Stalker + Disruptor + Archon/Colossus instead!
       (define enemy-terran-vik-cnt-sc
         (+ (ht-fl enemy-dist 'viking-fighter 0.0)
            (ht-fl enemy-dist 'viking 0.0)
            (ht-fl enemy-dist 'viking-assault 0.0)))
       (define enemy-terran-cvw-mech-sup-sc
         (if (eq? enemy-race-sc 'Terran)
             (enemy-terran-cvw-mech-supply enemy-dist)
             0.0))
       (define pvt-cvw-mech-active-sc?
         (and (eq? race 'Protoss)
              (eq? enemy-race-sc 'Terran)
              (pvt-void-ray-suppressed-by-terran-aa? enemy-dist e-bc-confirmed-sc)))
       (define pvt-cvw-mech-mult
         (if pvt-cvw-mech-active-sc?
             (let* ([thor-sup-sc (* 6.0 (+ (ht-fl enemy-dist 'thor 0.0) (ht-fl enemy-dist 'thor-ap 0.0)))] ; sc2-constant: 6.0 supply per Thor
                    [mech-sup-sc (max enemy-terran-cvw-mech-sup-sc thor-sup-sc)]
                    [mech-load (clamp-fl (/ (- mech-sup-sc 6.0) 20.0) 0.25 1.80)] ; physics: continuous Mech AA threat intensity
                    [bc-present? (>= e-bc-confirmed-sc 2.0)])
               (case u
                 [(void-ray)     0.0] ; physics: W57-P1-4 + W59-P0-2D zero Void Rays vs Thor/Viking/CVW Mech even alongside BCs (#5185275/#5185284)
                 [(tempest)      (if bc-present? (+ 1.0 (* 0.55 mech-load)) 1.0)] ; physics: 14t Tempests route anti-BC Stargate output safely over Thors/Vikings/Mines
                 [(immortal)     (if bc-present? 1.0 (+ 1.0 (* 0.65 mech-load)))] ; physics: 50 Armored dmg + 100-HP Barrier crushes Cyclones & Mech ground
                 [(stalker)      (+ 1.0 (* 0.55 mech-load) (if (memq 'blink r-upgs) 0.25 0.12))] ; physics: Blink cancels Lock-On, outranges Mines & kills Vikings
                 [(disruptor)    (if bc-present? 1.0 (+ 1.0 (* 0.60 mech-load)))] ; physics: 13.5t Purification Nova deletes Cyclones + burrowed Widow Mines safely
                 [(archon)       (+ 1.0 (* 0.35 mech-load))] ; physics: non-Armored 350-shield splash tanks Widow Mine bursts & Thor/Viking AA
                 [(high-templar) (if bc-present? (+ 1.0 (* 0.30 mech-load)) 1.0)] ; physics: Feedback + Storm supports Tempest+Stalker vs BC+Mech
                 [(colossus)     (if (or bc-present? (>= enemy-terran-vik-cnt-sc 10.0)) ; physics: >= 10 Vikings or BCs air-snipe tall Colossi
                                     1.0
                                     (+ 1.0 (* 0.35 mech-load)))] ; physics: 9t Thermal Lance clears Mines & light Mech support
                 [else           1.0]))
             1.0))
       ;; W58-P0-3C(iii) (#5185752): PvP Zero-Void-Ray Discipline vs >= 4 Tempests OR >= 12 Stalkers.
       ;; 14t anti-Massive Tempests and Blink Stalker focus-fire vaporize 250M/150G Armored Void Rays;
       ;; suppress Void Rays to 0.0 and favor Tempest + Blink Stalker + Archon + Immortal instead!
       (define pvp-zero-void-ray-active-sc?
         (and (eq? race 'Protoss)
              (eq? enemy-race-sc 'Protoss)
              (or (>= (ht-fl enemy-dist 'tempest 0.0) 4.0) ; physics: W58-P0-3C >= 4 enemy Tempests outrange & volley Void Rays (#5185752)
                  (>= (ht-fl enemy-dist 'stalker 0.0) 12.0)))) ; physics: >= 12 Stalkers focus-fire Armored Void Rays
       (define pvp-zero-void-ray-mult
         (if pvp-zero-void-ray-active-sc?
             (let ([pvp-vr-load (clamp-fl (max (/ (ht-fl enemy-dist 'tempest 0.0) 6.0)
                                               (/ (ht-fl enemy-dist 'stalker 0.0) 18.0))
                                          0.35 1.80)]) ; physics: continuous Tempest/Stalker anti-VoidRay intensity
               (case u
                 [(void-ray) 0.0] ; physics: W58-P0-3C zero Void Rays in PvP vs >= 4 Tempests or >= 12 Stalkers (#5185752)
                 [(tempest)  (+ 1.0 (* 0.70 pvp-vr-load))] ; physics: 14t Tempests contest enemy Tempests safely
                 [(stalker)  (+ 1.0 (* 0.55 pvp-vr-load) (if (memq 'blink r-upgs) 0.25 0.12))] ; physics: Blink Stalkers snipe Tempests & contest Stalkers
                 [(archon)   (+ 1.0 (* 0.45 pvp-vr-load))] ; physics: non-Armored 350-shield Archons absorb Stalker/Tempest fire
                 [(immortal) (+ 1.0 (* 0.45 pvp-vr-load))] ; physics: 50 Armored dmg + Barrier dominates enemy Stalkers
                 [else       1.0]))
             1.0))
       ;; W58-P0-3C(i) (#5187316): Early (< 8:00) Terran Anti-Cannon-Rush Siege Tank Fast-Track.
       (define terran-early-cannon-rush-mult
         (if (and (eq? race 'Terran)
                  (eq? u 'siege-tank)
                  (< (macro-step-input-frame input) 10752) ; pro-data: < 8:00 early/midgame proxy Photon Cannon siege window (#5187316)
                  (<= (count-equivalent-structures rdy 'command-center) 2)
                  (>= (max (ht-fl enemy-dist 'photon-cannon 0.0)
                           (exact->inexact (eb-cnt-sc 'photon-cannon)))
                      1.0)) ; physics: >= 1 enemy Photon Cannon demands 13t Siege Tank outrange (vs 7t Cannon)
             2.20 ; physics: 13t Sieged Tank clears 7t Photon Cannons with zero HP loss
             1.0))
       ;; W57-P0-3 (#5185191): Early (< 6:00 / 8064f) Anti-Mass-Reaper Response (>= 3 Confirmed Reapers).
       ;; Cliff-jumping 5.25-speed Combat Drugs Reapers shred workers and slow/greedy tech; prioritize immediate
       ;; ranged/mobile home defenders across all three races (Protoss Stalker; Terran Hellion/Cyclone/Marauder/Reaper;
       ;; Zerg Queen + Speedling/Roach) ahead of greedy T2/T3 tech!
       (define early-mass-reaper-mult
         (if early-mass-reaper-sc?
             (let ([reaper-ramp (clamp-fl (* 0.12 (- e-reaper-cnt-sc 3.0)) 0.0 0.65)]) ; physics: continuous mass-Reaper pressure ramp
               (case race
                 [(Protoss)
                  (case u
                    [(stalker) (+ 1.65 reaper-ramp)] ; physics: 6t 4.13-spd Stalker shuts down cliff-jumping Reapers
                    [(adept)   1.20] ; physics: ranged Light bonus secondary anti-Reaper cover
                    [(zealot)  0.05] ; physics: slow 2.25-spd melee Zealot kited indefinitely across cliffs
                    [(sentry)  0.10] ; physics: low-DPS Sentry fails against mass Reaper bursts
                    [(immortal) 0.05] ; physics: slow 3.15-spd Armored walker kited by Light Reapers
                    [(oracle void-ray phoenix tempest carrier colossus disruptor high-templar dark-templar archon)
                     0.05] ; physics: greedy Stargate/Robo/Templar tech starves Stalkers during < 6:00 Reaper flood
                    [else      1.0])]
                 [(Terran)
                  (case u
                    [(hellion)  (+ 1.70 reaper-ramp)] ; physics: 5.95-spd +6 vs Light linear flame intercepts & melts Reapers
                    [(cyclone)  (+ 1.55 reaper-ramp)] ; physics: 4.72-spd 7t Lock-On chases cliff-jumping Reapers
                    [(marauder) (+ 1.45 (* 0.60 reaper-ramp))] ; physics: Armored hull + Concussive Shells stops Reaper dives
                    [(reaper)   (if (or (> (count-equivalent-structures tot 'factory) 0)
                                        (>= (macro-step-input-gas input) 150)) ; physics: do not burn 50G on home Reaper before 100G Factory starts
                                    1.35
                                    0.75)] ; physics: preserve Vespene for Factory Hellions/Cyclones while naked Barracks trains 0G Marines
                    [(widow-mine banshee liberator raven battlecruiser thor)
                     0.25] ; physics: slow/greedy tech starves fast anti-Reaper home defense (keep ready Siege Tank intact)
                    [else       1.0])]
                 [(Zerg)
                  (case u
                    [(queen)    (+ 1.65 reaper-ramp)] ; physics: 5t ranged anti-Reaper + Transfuse + 0-Larva creep defense
                    [(zergling) (if (or (memq 'metabolic-boost r-upgs) (memq 'metabolic-boost p-upgs))
                                    (+ 1.55 reaper-ramp) ; physics: Metabolic Boost Speedlings surround & kill Reapers
                                    1.20)]
                    [(roach)    (+ 1.50 reaper-ramp)] ; physics: 145-HP 1-armor ranged hull shrugs off 4x2 Reaper pistols
                    [(baneling mutalisk lurker hydralisk corruptor infestor swarm-host)
                     0.20] ; physics: greedy tech starves Queen + Speedling/Roach home defense
                    [else       1.0])]
                 [else 1.0]))
             1.0))
       (define lanchester-eff
         (/ (* w-fund (expt (max 0.0 (* (max 0.0 d-out) ehp-eff)) lanch-exp)) c-eff))
       (values u (* lanchester-eff caster-damp role-mult bio-infra-mult fort-wall-mult
                    protoss-overprod-clamp-mult terran-anti-zealot-mult
                    terran-anti-phoenix-mult terran-anti-muta-mult protoss-anti-muta-mult
                    terran-viking-parity-mult terran-anti-cap-air-mult
                    protoss-anti-bc-mult
                    protoss-anti-tank-mult sentry-dps-floor-mult
                    anti-pf-mult zerg-anti-tank-mult zerg-baneling-ratio-sat-mult
                    zvp-anti-immortal-archon-mult
                    zvz-roach-muta-mult
                    pvz-anti-lurker-mult pvp-robo-splash-mult
                    medivac-bio-sat-mult ghost-threat-parity-mult
                    terran-tvp-anti-bc-mult
                    pvt-bio-core-mult pvt-cvw-mech-mult pvp-zero-void-ray-mult
                    terran-early-cannon-rush-mult
                    early-mass-reaper-mult zvp-corruptor-floor-mult)))]))

(define (default-race-prior race)
  (case race
    [(Zerg)    (hasheq 'zergling 0.30 'roach 0.40 'hydralisk 0.30)]
    [(Protoss) (hasheq 'zealot 0.35 'stalker 0.35 'immortal 0.30)]
    [else      (hasheq 'marine 0.55 'marauder 0.20 'siege-tank 0.15 'medivac 0.10)]))

(define (enforce-comp-share-floors ht floor-alist)
  (define active-floors
    (filter (lambda (kv) (and (symbol? (car kv)) (real? (cdr kv)) (> (cdr kv) 0.0)))
            floor-alist))
  (if (null? active-floors)
      ht
      (let* ([pinned-pairs
              (for/list ([kv (in-list active-floors)])
                (cons (car kv) (max (ht-fl ht (car kv) 0.0) (exact->inexact (cdr kv)))))]
             [pinned-keys (map car pinned-pairs)]
             [pinned-sum (for/fold ([s 0.0]) ([kv (in-list pinned-pairs)]) (+ s (cdr kv)))]
             [other-sum
              (for/fold ([s 0.0]) ([(k v) (in-hash ht)] #:unless (memq k pinned-keys))
                (+ s v))])
        (cond
          [(or (>= pinned-sum 0.98) (<= other-sum 1e-6))
           (define tot-p (max 1e-6 (+ pinned-sum other-sum)))
           (define base-h
             (for/hasheq ([(k v) (in-hash ht)] #:unless (memq k pinned-keys))
               (values k (/ v tot-p))))
           (for/fold ([acc base-h]) ([kv (in-list pinned-pairs)])
             (hash-set acc (car kv) (/ (cdr kv) tot-p)))]
          [else
           (define scale0 (/ (- 1.0 pinned-sum) other-sum))
           (define kept-others
             (for/list ([(k v) (in-hash ht)]
                        #:when (and (not (memq k pinned-keys)) (> (* v scale0) 0.015)))
               (cons k v)))
           (define kept-other-sum
             (for/fold ([s 0.0]) ([kv (in-list kept-others)]) (+ s (cdr kv))))
           (define scale (if (> kept-other-sum 1e-6) (/ (- 1.0 pinned-sum) kept-other-sum) 0.0))
           (define scaled-h
             (for/hasheq ([kv (in-list kept-others)])
               (values (car kv) (* (cdr kv) scale))))
           (for/fold ([acc scaled-h]) ([kv (in-list pinned-pairs)])
             (hash-set acc (car kv) (cdr kv)))]))))

;; Normalizes top-K physics scores via temperature softmax and blends with `base-comp` prior.
(define (compute-target-comp-mix race raw-scores enemy-dist base-comp
                                 #:bio-tank-confirmed? [bio-tank-confirmed? #f]
                                 #:ready-bldgs [ready-bldgs #f]
                                 #:posture [posture #f]
                                 #:enemy-static-fort-cnt [enemy-static-fort-cnt 0]
                                 #:avail-min [avail-min 0]
                                 #:avail-gas [avail-gas 0]
                                 #:frame [frame 0]
                                 #:enemy-factory-cnt [enemy-factory-cnt 0]
                                 #:enemy-spire-cnt [enemy-spire-cnt 0]
                                 #:live-viking-sup [live-viking-sup 0.0]
                                 #:early-tvp-3gate-zealot? [early-tvp-3gate-zealot? #f])
  (compute-target-comp-mix/internal race raw-scores enemy-dist base-comp bio-tank-confirmed?
                                    ready-bldgs posture enemy-static-fort-cnt avail-min avail-gas frame
                                    enemy-factory-cnt enemy-spire-cnt live-viking-sup early-tvp-3gate-zealot?))

(define (compute-target-comp-mix/internal race raw-scores enemy-dist base-comp bio-tank-confirmed?
                                          ready-bldgs [posture #f] [enemy-static-fort-cnt 0]
                                          [avail-min 0] [avail-gas 0] [frame 0]
                                          [enemy-factory-cnt 0] [enemy-spire-cnt 0]
                                          [live-viking-sup 0.0] [early-tvp-3gate-zealot? #f])
  (define explicit-empty-prior?
    (and (hash? base-comp) (= (hash-count base-comp) 0)))
  (define prior
    (cond
      [explicit-empty-prior? (hasheq)]
      [(and (hash? base-comp) (> (hash-count base-comp) 0)) base-comp]
      [else (default-race-prior race)]))
  (define v-e
    (for/fold ([acc 0.0]) ([(e cnt) (in-hash enemy-dist)])
      (if (hash-ref WEAPONLESS-SUPPORT-FLYER-SYMS e #f)
          acc
          (+ acc (* cnt (exact->inexact (max 25 (enemy-combat-unit-value e))))))))
  (define v-air
    (for/fold ([acc 0.0]) ([(e cnt) (in-hash enemy-dist)])
      (if (and (or (unit-stat-bool e 'flying?) (sc2-unit-is-flying-sym? e))
               (not (hash-ref WEAPONLESS-SUPPORT-FLYER-SYMS e #f))) ; physics: 0-weapon detectors/transports never trigger flyer pivot
          (+ acc (* cnt (exact->inexact (max 25 (enemy-combat-unit-value e)))))
          acc)))
  (define v-light-gnd
    (for/fold ([acc 0.0]) ([(e cnt) (in-hash enemy-dist)])
      (if (memq e '(zergling marine zealot adept reaper hellion hydralisk baneling sentry high-templar dark-templar))
          (+ acc (* cnt (exact->inexact (max 25 (enemy-combat-unit-value e)))))
          acc)))
  (define air-share (if (> v-e 0.0) (/ v-air v-e) 0.0))
  (define light-gnd-share (if (> v-e 0.0) (/ v-light-gnd v-e) 0.0))
  (define pos-pairs
    (let ([sorted-raw
           (sort (for/list ([(u sc) (in-hash raw-scores)] #:when (> sc 0.01))
                   (cons u sc))
                 (lambda (a b)
                   (if (= (cdr a) (cdr b))
                       (symbol<? (car a) (car b))
                       (> (cdr a) (cdr b)))))]
          [seen-hell-chassis? #f])
      ;; Deduplicate `hellion` / `hellbat` shared Factory flame chassis so they never consume 2 top-K slots
      (for/list ([p (in-list sorted-raw)]
                 #:when (if (memq (car p) '(hellion hellbat))
                            (if seen-hell-chassis? #f (begin (set! seen-hell-chassis? #t) #t))
                            #t))
        p)))

  (define NON-COMBAT-TOP-K-SUPPORT-SYMS
    (hasheq 'warp-prism #t 'warp-prism-phasing #t 'medivac #t
            'overseer #t 'overseer-siege-mode #t
            'observer #t 'observer-siege-mode #t))
  (define combat-pos-pairs
    (filter (lambda (p) (not (hash-ref NON-COMBAT-TOP-K-SUPPORT-SYMS (car p) #f)))
            pos-pairs))

  (cond
    [(or (<= v-e 1e-6) (null? combat-pos-pairs))
     (if (> (hash-count prior) 0) prior (default-race-prior race))]
    [else
     (define base-top-k (take combat-pos-pairs (min CC-TOP-K-COMP-UNITS (length combat-pos-pairs))))
     ;; When >= 22% of enemy value is flying (e.g. Tempests/Carriers/BCs + ground), guarantee
     ;; the top dedicated air-to-air / anti-air counter is never crowded out of top-K by
     ;; ground-only units that have 0 anti-air output!
     (define zerg-harass-air-only-cm?
       (and (eq? race 'Zerg)
            (enemy-low-share-air-harass-only? enemy-dist)))
     (define top-aa-air-pair
       (and (>= air-share 0.22) ; physics: >= 22% flying enemy value requires dedicated anti-air slot
            (not (and (eq? race 'Zerg) bio-tank-confirmed?)) ; physics: Zerg stays on Hydra/Lurker/Viper vs Bio-Tank
            (not zerg-harass-air-only-cm?) ; physics: < 25% harass air handled by Queens/Hydralisks/Spores, not Spire flyers
            (findf (lambda (p)
                     (define cu (if (eq? (car p) 'viking-fighter) 'viking (car p)))
                     (and (sc2-unit-can-attack-air? cu)
                          (or (unit-stat-bool cu 'flying?) (sc2-unit-is-flying-sym? cu))))
                   combat-pos-pairs)))
     (define top-aa-any-pair
       (and (>= air-share 0.22)
            (findf (lambda (p)
                     (sc2-unit-can-attack-air? (if (eq? (car p) 'viking-fighter) 'viking (car p))))
                   combat-pos-pairs)))
     (define v-armored-gnd
       (for/fold ([acc 0.0]) ([(e cnt) (in-hash enemy-dist)])
         (if (memq e '(marauder stalker immortal roach siege-tank siege-tank-sieged thor colossus ultralisk lurker lurker-burrowed))
             (+ acc (* cnt (exact->inexact (max 25 (enemy-combat-unit-value e)))))
             acc)))
     (define armored-gnd-share (if (> v-e 0.0) (/ v-armored-gnd v-e) 0.0))
     (define e-phoenix-cnt-cm (ht-fl enemy-dist 'phoenix 0.0))
     (define e-tank-cnt-cm
       (+ (ht-fl enemy-dist 'siege-tank 0.0) (ht-fl enemy-dist 'siege-tank-sieged 0.0)))
     (define e-bc-cnt-cm (ht-fl enemy-dist 'battlecruiser 0.0))
     (define v-cap-air-cm
       (for/fold ([acc 0.0]) ([ce (in-list '(tempest carrier battlecruiser brood-lord mothership))])
         (+ acc (* (ht-fl enemy-dist ce 0.0)
                   (exact->inexact (max 250 (enemy-combat-unit-value ce))))))) ; physics: capital air value
     ;; W55-P1-4 (#5185274): Discount pure transport Medivacs to 0.0 when enemy has 0 combat flyers
     ;; (`viking`/`liberator`/`banshee`/`battlecruiser`) so transport-only Medivacs never inflate Viking share!
     (define enemy-tvt-combat-air-sup-cm
       (+ (* 2.0 (+ (ht-fl enemy-dist 'viking-fighter 0.0) (ht-fl enemy-dist 'viking 0.0))) ; sc2-constant: 2.0 supply per Viking
          (* 3.0 (+ (ht-fl enemy-dist 'liberator 0.0)
                    (ht-fl enemy-dist 'liberator-ag 0.0)
                    (ht-fl enemy-dist 'banshee 0.0))) ; sc2-constant: 3.0 supply per Liberator/Banshee
          (* 6.0 (ht-fl enemy-dist 'battlecruiser 0.0)))) ; sc2-constant: 6.0 supply per Battlecruiser
     (define enemy-tvt-air-ctrl-sup-cm
       (+ enemy-tvt-combat-air-sup-cm
          (if (>= e-tank-cnt-cm 2.0) ; physics: >= 2 Siege Tanks turns escorted Medivac/Raven into Tank vision flyers
              (+ (if (> enemy-tvt-combat-air-sup-cm 0.1) ; physics: credit Medivac vision weight ONLY alongside real enemy combat flyers
                     (* 1.0 (ht-fl enemy-dist 'medivac 0.0)) ; physics: 0.5x vision-control weight for 2-sup Medivac
                     0.0)
                 (* 2.0 (ht-fl enemy-dist 'raven 0.0))) ; physics: 2.0 supply air-control weight for Interference Matrix Raven
              0.0)))
     (define terran-tvt-air-ctrl-pair
       (and (eq? race 'Terran)
            (>= e-tank-cnt-cm 2.0) ; physics: >= 2 Siege Tanks requires Viking air-vision parity
            (< e-bc-cnt-cm 4.0) ; physics: >= 4 mass Battlecruisers keeps Thor HIP core un-starved
            (>= enemy-tvt-air-ctrl-sup-cm 4.0) ; physics: >= 4.0 enemy Viking/Liberator/Banshee/vision air-control supply
            (let ([vp (assq 'viking-fighter combat-pos-pairs)])
              (and vp (> (cdr vp) 0.15) vp)))) ; physics: skip parity-decayed Vikings once AA parity is met
     (define enemy-cap-air-sup-cm
       (+ (* 4.0 (ht-fl enemy-dist 'tempest 0.0)) ; sc2-constant: 4.0 supply per Tempest
          (* 6.0 (ht-fl enemy-dist 'carrier 0.0)) ; sc2-constant: 6.0 supply per Carrier
          (* 6.0 e-bc-cnt-cm) ; sc2-constant: 6.0 supply per Battlecruiser
          (* 4.0 (+ (ht-fl enemy-dist 'brood-lord 0.0) (ht-fl enemy-dist 'broodlord 0.0))) ; sc2-constant: 4.0 supply per Brood Lord
          (* 8.0 (ht-fl enemy-dist 'mothership 0.0)))) ; sc2-constant: 8.0 supply per Mothership
     (define terran-heavy-cap-air-pin-cm?
       (and (eq? race 'Terran)
            (>= enemy-cap-air-sup-cm 12.0))) ; physics: W57-P0-1 >= 12 supply capital air pins Thor HIP + Viking surge
     (define enemy-phoenix-sup-cm (* 2.0 e-phoenix-cnt-cm)) ; sc2-constant: 2.0 supply per Phoenix
     (define terran-cap-air-vik-parity-sup-cm
       (+ (* 1.35 enemy-cap-air-sup-cm) ; physics: W62-P0-2B 1.35x capital-air live Viking parity bound (#5188648)
          (* 0.50 enemy-phoenix-sup-cm))) ; physics: 0.50x Phoenix escort Viking parity allowance
     (define terran-heavy-cap-air-vik-pin-cm?
       (and terran-heavy-cap-air-pin-cm?
            (< live-viking-sup terran-cap-air-vik-parity-sup-cm))) ; physics: W62-P0-2B release Viking pin once live Viking parity met so Starports resume Medivacs & Tanks
     (define enemy-terran-cvw-mech-sup-cm
       (enemy-terran-cvw-mech-supply enemy-dist))
     (define pvt-vr-suppressed-cm?
       (and (eq? race 'Protoss)
            (pvt-void-ray-suppressed-by-terran-aa? enemy-dist e-bc-cnt-cm)))
     (define pvt-cvw-mech-cm?
       (and (eq? race 'Protoss)
            (< e-bc-cnt-cm 2.0) ; physics: W57-P1-4 < 2 BCs with Cyclone+Viking+Mine Mech suppresses Void Rays
            (>= enemy-terran-cvw-mech-sup-cm 8.0))) ; physics: >= 8 supply Cyclone+Viking+WidowMine Mech
     (define protoss-anti-bc-pin-cm?
       (and (eq? race 'Protoss)
            (>= e-bc-cnt-cm 1.0)
            (not pvt-cvw-mech-cm?))) ; physics: >= 1 Battlecruiser pins anti-BC core (drops VoidRay when Terran Thor/Viking/CVW Mech active)
     (define protoss-has-sg-cm?
       (and (hash? ready-bldgs)
            (> (count-equivalent-structures ready-bldgs 'stargate) 0)))
     (define protoss-late-anti-tank-wing-cm?
       (and (eq? race 'Protoss)
            (< e-bc-cnt-cm 1.0)
            (or (and (or (>= e-tank-cnt-cm 5.0) ; physics: W61-P0-2D >= 5 Siege Tanks past 8:30 pins Tempest/Carrier wing (#5187711)
                         (and (>= enemy-factory-cnt 2) (>= e-tank-cnt-cm 3.0))) ; physics: >= 2 Factories + >= 3 Tanks predicts Tank wall escalation
                     (or (not (hash? ready-bldgs))
                         (>= (count-equivalent-structures ready-bldgs 'nexus) 3)) ; pro-data: >= 3 bases sustains Stargate->FleetBeacon wing
                     (or (= frame 0) (>= frame 11424))) ; pro-data: >= 8:30 (11424f @ 22.4fps) PvT anti-Tank air-wing window
                (and (or (= frame 0) (>= frame 8736)) ; pro-data: W63-P0-2 >= 6:30 (8736f @ 22.4fps) early PvT anti-Tank Tempest pivot (#5187702)
                     (or (and (>= e-tank-cnt-cm 6.0) ; physics: >= 6 Siege Tanks on >= 3 bases pins Tempest before 9:00
                              (or (not (hash? ready-bldgs))
                                  (>= (count-equivalent-structures ready-bldgs 'nexus) 3)))
                         (and protoss-has-sg-cm?
                              (>= (count-equivalent-structures ready-bldgs 'nexus) 2) ; pro-data: >= 2 bases with ready Stargate upgrades straight to FleetBeacon
                              (or (>= e-tank-cnt-cm 5.0)
                                  (and (>= enemy-factory-cnt 2) (>= e-tank-cnt-cm 4.0)))))))))
     (define protoss-anti-muta-pin-cm?
       (and (eq? race 'Protoss)
            (or (>= (ht-fl enemy-dist 'mutalisk 0.0) 3.0) ; physics: W61-P0-2E >= 3 Mutalisks pins Phoenix + Stalker AA (#5189894)
                (>= enemy-spire-cnt 1)))) ; physics: >= 1 scouted Spire/GreaterSpire pins Phoenix + Stalker before Mutas hatch
     (define zvt-heavy-tank-bl-cm?
       (and (eq? race 'Zerg)
            (>= e-tank-cnt-cm 6.0) ; physics: W55-P0-1C >= 6 Siege Tanks past 9:00 pins BroodLord+Viper+Corruptor (#5186613)
            (< air-share 0.55) ; physics: ground/mixed Tank army
            (or (= frame 0) (>= frame 12096)))) ; pro-data: >= 9:00 (12096f @ 22.4fps) ZvT heavy-Tank Hive escalation window
     (define zvp-corruptor-floor-cm?
       (and (eq? race 'Zerg)
            (or (>= (ht-fl enemy-dist 'colossus 0.0) 3.0) ; physics: W55-P0-1C >= 3 Colossi pin 1.5x Corruptor AA floor (#5185745)
                (>= (+ (ht-fl enemy-dist 'tempest 0.0)
                       (ht-fl enemy-dist 'void-ray 0.0)
                       (ht-fl enemy-dist 'carrier 0.0))
                    3.0) ; physics: >= 3 Tempest/VoidRay/Carrier air ships pin 1.5x Corruptor AA floor
                (>= (+ (ht-fl enemy-dist 'colossus 0.0)
                       (ht-fl enemy-dist 'tempest 0.0)
                       (ht-fl enemy-dist 'carrier 0.0))
                    3.0)))) ; physics: >= 3 Colossus+Tempest+Carrier T3 anchors (excludes 1-Colossus + 2-VoidRay harass)
     (define zealot-share-cm
       (if (> v-e 0.0)
           (/ (* (ht-fl enemy-dist 'zealot 0.0)
                 (exact->inexact (max 25 (enemy-combat-unit-value 'zealot))))
              v-e)
           0.0))
     (define dist-static-fort-cm
       (+ (ht-fl enemy-dist 'photon-cannon 0.0)
          (ht-fl enemy-dist 'shield-battery 0.0)
          (ht-fl enemy-dist 'planetary-fortress 0.0)
          (ht-fl enemy-dist 'bunker 0.0)
          (ht-fl enemy-dist 'spine-crawler 0.0)))
     (define eff-static-fort-cm
       (max (exact->inexact enemy-static-fort-cnt) dist-static-fort-cm))
     (define zerg-fort-cap-air-cm?
       (and (eq? race 'Zerg)
            (>= eff-static-fort-cm 6.0) ; pro-data: >= 6 static fortifications + capital air
            (> v-cap-air-cm 0.0)))
     (define enemy-protoss-cm?
       (enemy-is-protoss-from-dist? enemy-dist))
     (define terran-anti-turtle-pin-cm?
       (and (eq? race 'Terran)
            (or (eq? posture 'anti-turtle)
                (>= eff-static-fort-cm 6.0) ; pro-data: >= 6 static fortifications pins siegebreakers vs Top-K eviction
                (and (not enemy-protoss-cm?)
                     (hash? ready-bldgs)
                     (> (count-equivalent-structures ready-bldgs 'fusion-core) 0)
                     (>= avail-min 1200) ; physics: >= 1200M bank with ready FusionCore pins BC + Liberator in TvT/TvZ
                     (>= avail-gas 600))))) ; physics: >= 600G bank funds 2x Battlecruisers
     (define terran-anti-turtle-bc-pin-cm?
       (and terran-anti-turtle-pin-cm?
            (not enemy-protoss-cm?))) ; physics: W52-P0-1 never trigger anti-turtle BC pivot vs Protoss Cannon/HT/Stalker
     (define terran-anti-turtle-tvp-pin-cm?
       (and terran-anti-turtle-pin-cm?
            enemy-protoss-cm?)) ; physics: W52-P0-1 break Protoss walls with Siege Tank + Liberator + Bio + Medivac + Ghost
     (define terran-anti-zealot-pin-cm?
       (and (eq? race 'Terran)
            (or (>= zealot-share-cm 0.45) ; pro-data: >= 45% Chargelot share pins WidowMine + Hellbat screen
                early-tvp-3gate-zealot?))) ; physics: W62-P0-2D < 5:00 3-Gate Chargelot pins WidowMine + Hellbat + Marauder (#5189896)
     (define marauder-pair
       (and (eq? race 'Terran)
            (< air-share 0.65) ; physics: ground/mixed engagement
            (< e-phoenix-cnt-cm 4.0) ; physics: >= 4 Phoenixes lift ground-only Marauders via GravitonBeam
            (or (>= armored-gnd-share 0.30) ; pro-data: >= 30% Armored ground requires Marauder Armored-breakers
                (>= (ht-fl enemy-dist 'reaper 0.0) 2.0)) ; pro-data: >= 2 Reapers countered by Armored Marauders
            (assq 'marauder pos-pairs)))
     (define medivac-pair
       (and (eq? race 'Terran)
            (< air-share 0.65) ; physics: ground/mixed Bio engagement benefits from Medivac sustain
            (assq 'medivac pos-pairs)))
     (define v-siege-or-shield-db
       (for/fold ([acc 0.0]) ([(e cnt) (in-hash enemy-dist)])
         (if (or (hash-ref SIEGE-TARGET-SYMS e #f)
                 (memq e '(high-templar archon immortal zealot stalker queen infestor
                           marine marauder hydralisk roach ravager)))
             (+ acc (* cnt (exact->inexact (max 25 (enemy-combat-unit-value e)))))
             acc)))
     (define siege-or-deathball-active?
       (and (>= v-e 900.0) ; physics: >= 900 enemy army value marks real siege/clumped engagement
            (>= (/ v-siege-or-shield-db v-e) 0.30))) ; pro-data: >= 30% siege/caster/bio-clump mass
     (define reserved-caster-pair
       (and siege-or-deathball-active?
            (case race
              [(Zerg)
               (cond
                 [(and (or (not (hash? ready-bldgs))
                           (> (count-equivalent-structures ready-bldgs 'hive) 0))
                       (let ([vp (assq 'viper combat-pos-pairs)])
                         (and vp (> (cdr vp) 0.05) vp)))]
                 [(and (hash? ready-bldgs)
                       (> (count-equivalent-structures ready-bldgs 'infestation-pit) 0)
                       (let ([ip (assq 'infestor combat-pos-pairs)])
                         (and ip (> (cdr ip) 0.05) ip)))]
                 [else #f])]
              [(Terran)
               (define v-protoss-emp
                 (for/fold ([acc 0.0]) ([(e cnt) (in-hash enemy-dist)])
                   (if (memq e '(archon high-templar immortal zealot stalker sentry adept carrier))
                       (+ acc (* cnt (exact->inexact (max 25 (enemy-combat-unit-value e)))))
                       acc)))
               (define ghost-hv-sup-rc (enemy-ghost-high-value-threat-sup enemy-dist))
               (and (or (>= ghost-hv-sup-rc 4.0) ; physics: >= 4.0 high-value spellcaster/armored-bio-psi supply warrants Ghost complement
                        (>= (tvp-emp-shield-ball-supply enemy-dist) 24.0) ; physics: W60-P0-2B >= 24.0 supply Stalker/Immortal/Carrier shield ball reserves Ghost EMP slot
                        (>= (/ v-protoss-emp v-e) 0.50)) ; pro-data: >= 50% Protoss shield/psionic mass reserves Ghost EMP slot
                    (let ([gp (assq 'ghost combat-pos-pairs)])
                      (and gp (> (cdr gp) 0.05) gp)))]
              [(Protoss)
               (define e-lurker-cnt-cm
                 (+ (ht-fl enemy-dist 'lurker 0.0)
                    (ht-fl enemy-dist 'lurker-mp 0.0)
                    (ht-fl enemy-dist 'lurker-burrowed 0.0)
                    (ht-fl enemy-dist 'lurker-mp-burrowed 0.0)))
               (define v-ht-storm-or-fb
                 (for/fold ([acc 0.0]) ([(e cnt) (in-hash enemy-dist)])
                   (if (memq e '(marine marauder ghost raven zergling baneling hydralisk lurker lurker-burrowed
                                 queen infestor viper zealot adept sentry high-templar archon))
                       (+ acc (* cnt (exact->inexact (max 25 (enemy-combat-unit-value e)))))
                       acc)))
               (and (< air-share 0.65) ; physics: ground/mixed engagement where Storm / Nova lands
                    (hash? ready-bldgs)
                    (cond
                      [(and (> (count-equivalent-structures ready-bldgs 'templar-archive) 0)
                            (or (>= e-lurker-cnt-cm 4.0) ; physics: >= 4 Lurkers pins HT Psi Storm slot immediately
                                (>= (/ v-ht-storm-or-fb (max 1.0 v-e)) 0.22)) ; physics: >= 22% Bio/Light clump or caster targets for Storm/Feedback
                            (let ([htp (assq 'high-templar combat-pos-pairs)])
                              (and htp (> (cdr htp) 0.12) htp)))] ; physics: Psi Storm / Feedback High Templar slot
                      [(and (< e-lurker-cnt-cm 4.0) ; physics: W53-P0-1 do not pin fragile Disruptor into >= 4 burrowed Lurkers
                            (not (and (>= (/ (* 175.0 (ht-fl enemy-dist 'stalker 0.0)) (max 1.0 v-e)) 0.30) ; physics: W54-P0-2 >= 30% PvP Stalker mass prefers Colossus/Archon/Immortal over fragile Disruptor
                                      (let ([cp (assq 'colossus combat-pos-pairs)]
                                            [dp (assq 'disruptor combat-pos-pairs)])
                                        (and cp dp (> (cdr cp) (cdr dp))))))
                            (> (count-equivalent-structures ready-bldgs 'robotics-bay) 0)
                            (let ([dp (assq 'disruptor combat-pos-pairs)])
                              (and dp (> (cdr dp) 0.15) dp)))] ; physics: Purification Nova Disruptor slot
                      [(and (< e-tank-cnt-cm 4.0) ; physics: >= 4 Sieged Tanks prefers HT/Disruptor/Immortal over 3t Archon
                            (> (count-equivalent-structures ready-bldgs 'templar-archive) 0)
                            (let ([ap (assq 'archon combat-pos-pairs)])
                              (and ap (> (cdr ap) 0.15) ap)))]
                      [else #f]))]
              [else #f])))
     (define v-gnd-siege-cm
       (for/fold ([acc 0.0]) ([(e cnt) (in-hash enemy-dist)])
         (if (and (hash-ref SIEGE-TARGET-SYMS e #f)
                  (not (or (unit-stat-bool e 'flying?) (sc2-unit-is-flying-sym? e))))
             (+ acc (* cnt (exact->inexact (max 25 (enemy-combat-unit-value e)))))
             acc)))
     (define zerg-gnd-siege-bl-anchor?
       (and (eq? race 'Zerg)
            (or zerg-fort-cap-air-cm? ; physics: >= 6 static forts + capital air unlocks Brood Lord alongside Corruptor+Viper
                zvt-heavy-tank-bl-cm? ; physics: W55-P0-1C >= 6 Siege Tanks past 9:00 unlocks Brood Lord+Viper core (#5186613)
                (and (>= v-e 1200.0) ; physics: >= 1200 enemy army value marks entrenched siege/deathball
                     (< air-share 0.60) ; physics: < 60% enemy air keeps Brood Lord ground-siege role active
                     (>= (/ v-gnd-siege-cm v-e) 0.25))) ; pro-data: >= 25% ground siege/Immortal/Archon/Tank/Colossus mass
            (or (not (hash? ready-bldgs))
                (> (count-equivalent-structures ready-bldgs 'hive) 0))))
     (define bl-corruptor-escort-pair
       (and zerg-gnd-siege-bl-anchor?
            (or (not bio-tank-confirmed?) zvt-heavy-tank-bl-cm?) ; physics: W55-P0-1C stage Corruptor morph parents vs >= 6 Tanks past 9:00
            (let ([cp (assq 'corruptor pos-pairs)])
              (and cp (> (cdr cp) 0.05) cp))))
     (define top-k
       (let* ([l0 base-top-k]
              [l1 (if (and top-aa-air-pair (not (assq (car top-aa-air-pair) l0)))
                      (append (take l0 (max 1 (sub1 (length l0)))) (list top-aa-air-pair))
                      l0)]
              [l2 (if (and top-aa-any-pair (not (assq (car top-aa-any-pair) l1)))
                      (append (take l1 (max 1 (sub1 (length l1)))) (list top-aa-any-pair))
                      l1)]
              [l2v (if (and terran-tvt-air-ctrl-pair (not (assq 'viking-fighter l2)))
                       (append l2 (list terran-tvt-air-ctrl-pair)) ; physics: pin TvT Tank-line air-control Viking
                       l2)]
              [l2m (if (and marauder-pair (not (assq 'marauder l2v)))
                       (append l2v (list marauder-pair)) ; physics: append Marauder without evicting Siege Tank / AA from top-K
                       l2v)]
              [has-bio? (or (assq 'marine l2m)
                            (assq 'marauder l2m)
                            (>= (+ (ht-fl prior 'marine 0.0) (ht-fl prior 'marauder 0.0)) 0.30))]
              [l3 (if (and medivac-pair
                           (> (cdr medivac-pair) (* 0.15 (cdar combat-pos-pairs))) ; physics: skip saturated Medivac once Bio healing ratio is covered
                           has-bio?
                           (not (assq 'medivac l2m)))
                      (append l2m (list medivac-pair))
                      l2m)]
              [l4 (if (and reserved-caster-pair (not (assq (car reserved-caster-pair) l3)))
                      (append l3 (list reserved-caster-pair)) ; physics: 0-weapon-DPS caster never evicted by 5 weapon-DPS units
                      l3)]
              [bl-pin-p (and (or zerg-fort-cap-air-cm? zvt-heavy-tank-bl-cm?)
                             (assq 'brood-lord combat-pos-pairs))]
              [l4b (if (and bl-pin-p (not (assq 'brood-lord l4)))
                       (append l4 (list bl-pin-p)) ; physics: pin Brood Lord vs Cannon+Tempest or >= 6 Siege Tanks
                       l4)]
              [vp-tank-pin-p (and zvt-heavy-tank-bl-cm?
                                  (or (not (hash? ready-bldgs))
                                      (> (count-equivalent-structures ready-bldgs 'hive) 0))
                                  (assq 'viper combat-pos-pairs))]
              [l4v (if (and vp-tank-pin-p (not (assq 'viper l4b)))
                       (append l4b (list vp-tank-pin-p)) ; physics: W55-P0-1C pin Viper alongside Brood Lords vs >= 6 Siege Tanks
                       l4b)]
              [l5 (if (and bl-corruptor-escort-pair
                           (assq 'brood-lord l4v)
                           (not (assq 'corruptor l4v)))
                      (append l4v (list bl-corruptor-escort-pair)) ; physics: stage Corruptor morph-parents & escorts alongside Brood Lords
                      l4v)]
              [bc-pin-p (and terran-anti-turtle-bc-pin-cm?
                             (or (assq 'battlecruiser combat-pos-pairs)
                                 (and (> (ht-fl raw-scores 'battlecruiser 0.0) 0.0)
                                      (cons 'battlecruiser (ht-fl raw-scores 'battlecruiser 0.05)))))]
              [lib-pin-p (and terran-anti-turtle-pin-cm?
                              (or (assq 'liberator combat-pos-pairs)
                                  (and (> (ht-fl raw-scores 'liberator 0.0) 0.0)
                                       (cons 'liberator (ht-fl raw-scores 'liberator 0.05)))))]
              [tank-tvp-pin-p (and terran-anti-turtle-tvp-pin-cm?
                                   (< air-share 0.55) ; physics: ground/mixed Protoss turtle broken by 13t Sieged Tank + Liberator
                                   (or (assq 'siege-tank combat-pos-pairs)
                                       (and (> (ht-fl raw-scores 'siege-tank 0.0) 0.0)
                                            (cons 'siege-tank (ht-fl raw-scores 'siege-tank 0.05)))))]
              [l6 (if (and bc-pin-p (not (assq 'battlecruiser l5)))
                      (append l5 (list bc-pin-p)) ; physics: pin Battlecruiser against Top-K eviction vs TvT/TvZ turtle
                      l5)]
              [l6t (if (and tank-tvp-pin-p (not (assq 'siege-tank l6)))
                       (append l6 (list tank-tvp-pin-p)) ; physics: pin Siege Tank against Top-K eviction vs Protoss turtle
                       l6)]
              [l7 (if (and lib-pin-p (not (assq 'liberator l6t)))
                      (append l6t (list lib-pin-p)) ; physics: pin Liberator against Top-K eviction vs fortified turtle
                      l6t)]
              [wm-pin-p (and terran-anti-zealot-pin-cm? (assq 'widow-mine combat-pos-pairs))]
              [hb-pin-p (and terran-anti-zealot-pin-cm?
                             (or (assq 'hellbat combat-pos-pairs)
                                 (and (> (ht-fl raw-scores 'hellbat 0.0) 0.01)
                                      (cons 'hellbat (ht-fl raw-scores 'hellbat 0.05)))
                                 (assq 'hellion combat-pos-pairs)))]
              [l8 (if (and wm-pin-p (not (assq 'widow-mine l7)))
                      (append l7 (list wm-pin-p))
                      l7)]
              [l9 (if (and hb-pin-p (not (assq (car hb-pin-p) l8)))
                      (append l8 (list hb-pin-p))
                      l8)]
              [pbc-vr (and protoss-anti-bc-pin-cm?
                           (not pvt-vr-suppressed-cm?) ; physics: W59-P0-2D drop void-ray from anti-BC pin vs >= 3 Thors / >= 8 Vikings / >= 14 CVW Mech (#5185284)
                           (assq 'void-ray combat-pos-pairs))]
              [pbc-tp (and protoss-anti-bc-pin-cm? (assq 'tempest combat-pos-pairs))]
              [pbc-st (and protoss-anti-bc-pin-cm? (assq 'stalker combat-pos-pairs))]
              [pbc-ar (and protoss-anti-bc-pin-cm?
                           pvt-vr-suppressed-cm?
                           (or (assq 'archon combat-pos-pairs)
                               (assq 'high-templar combat-pos-pairs)))]
              [l10 (if (and pbc-vr (not (assq 'void-ray l9))) (append l9 (list pbc-vr)) l9)]
              [l11 (if (and pbc-tp (not (assq 'tempest l10))) (append l10 (list pbc-tp)) l10)]
              [l11a (if (and pbc-st (not (assq 'stalker l11))) (append l11 (list pbc-st)) l11)]
              [l12 (if (and pbc-ar (not (assq (car pbc-ar) l11a))) (append l11a (list pbc-ar)) l11a)]
              [pvp-gnd-sup-cm
               (+ (* 2.0 (ht-fl enemy-dist 'stalker 0.0)) ; sc2-constant: 2.0 supply per Stalker
                  (* 2.0 (ht-fl enemy-dist 'zealot 0.0)) ; sc2-constant: 2.0 supply per Zealot
                  (* 2.0 (ht-fl enemy-dist 'adept 0.0)) ; sc2-constant: 2.0 supply per Adept
                  (* 4.0 (ht-fl enemy-dist 'immortal 0.0)) ; sc2-constant: 4.0 supply per Immortal
                  (* 4.0 (ht-fl enemy-dist 'archon 0.0)) ; sc2-constant: 4.0 supply per Archon
                  (* 6.0 (ht-fl enemy-dist 'colossus 0.0)) ; sc2-constant: 6.0 supply per Colossus
                  (* 3.0 (ht-fl enemy-dist 'disruptor 0.0)))] ; sc2-constant: 3.0 supply per Disruptor
              [pvp-splash-pin-p
               (and (eq? race 'Protoss)
                    (< air-share 0.25) ; physics: ground-dominant PvP (< 25% enemy air)
                    (< eff-static-fort-cm 6.0) ; physics: >= 6 static forts keeps Tempest siege uncrowded
                    (hash? ready-bldgs)
                    (> (count-equivalent-structures ready-bldgs 'robotics-facility) 0)
                    (>= pvp-gnd-sup-cm 14.0) ; physics: >= 14.0 Protoss ground supply commits Robo splash
                    (let* ([cp (assq 'colossus combat-pos-pairs)]
                           [dp (assq 'disruptor combat-pos-pairs)]
                           [best (cond
                                   [(and cp dp) (if (>= (cdr cp) (cdr dp)) cp dp)]
                                   [cp cp]
                                   [else dp])])
                      (and best (>= (cdr best) (* 0.30 (cdar combat-pos-pairs))) best)))] ; physics: >= 30% of top score confirms post-5:30 PvP splash boost
              [l13 (if (and pvp-splash-pin-p (not (assq (car pvp-splash-pin-p) l12)))
                       (append l12 (list pvp-splash-pin-p)) ; physics: pin Colossus/Disruptor against Top-K eviction in midgame PvP
                       l12)]
              [zvz-muta-cnt-cm (if (eq? race 'Zerg) (ht-fl enemy-dist 'mutalisk 0.0) 0.0)]
              [zvz-muta-flock-cm? (and (eq? race 'Zerg) (>= zvz-muta-cnt-cm 4.0))] ; physics: >= 4 enemy Mutalisks demands Hydra+Corruptor AA pin
              [zvz-muta-hy-p (and zvz-muta-flock-cm? (assq 'hydralisk combat-pos-pairs))]
              [zvz-muta-cor-p
               (and zvz-muta-flock-cm?
                    (hash? ready-bldgs)
                    (> (+ (count-equivalent-structures ready-bldgs 'spire)
                          (count-equivalent-structures ready-bldgs 'greater-spire))
                       0)
                    (assq 'corruptor combat-pos-pairs))]
              [l14 (if (and zvz-muta-hy-p (not (assq 'hydralisk l13)))
                       (append l13 (list zvz-muta-hy-p)) ; physics: pin Hydralisk AA against >= 4 Mutalisks
                       l13)]
              [l15 (if (and zvz-muta-cor-p (not (assq 'corruptor l14)))
                       (append l14 (list zvz-muta-cor-p)) ; physics: pin ready-Spire Corruptor against >= 4 Mutalisks
                       l14)]
              [zvp-cor-pin-p (and zvp-corruptor-floor-cm? (assq 'corruptor combat-pos-pairs))]
              [l16 (if (and zvp-cor-pin-p (not (assq 'corruptor l15)))
                       (append l15 (list zvp-cor-pin-p)) ; physics: W55-P0-1C pin Corruptor against >= 3 Colossus/Tempest/VoidRay/Carrier
                       l15)]
              [ptk-tp-p (and protoss-late-anti-tank-wing-cm?
                             (let ([tp (assq 'tempest combat-pos-pairs)])
                               (and tp (>= (cdr tp) (* 0.22 (cdar combat-pos-pairs))) tp)))] ; physics: >= 22% top score pins anti-Tank Tempest wing
              [ptk-cr-p (and protoss-late-anti-tank-wing-cm?
                             (let ([cr (assq 'carrier combat-pos-pairs)])
                               (and cr (>= (cdr cr) (* 0.22 (cdar combat-pos-pairs))) cr)))] ; physics: >= 22% top score pins anti-Tank Carrier wing
              [l17 (if (and ptk-tp-p (not (assq 'tempest l16)))
                       (append l16 (list ptk-tp-p)) ; physics: W55-P0-1B pin Tempest wing against >= 8 Siege Tanks past 10:00
                       l16)]
              [l18 (if (and ptk-cr-p (not (assq 'carrier l17)))
                       (append l17 (list ptk-cr-p)) ; physics: W55-P0-1B pin Carrier wing against >= 8 Siege Tanks past 10:00
                       l17)]
              [tcap-thor-p (and terran-heavy-cap-air-pin-cm?
                                (let ([thp (assq 'thor combat-pos-pairs)])
                                  (and thp (> (cdr thp) 0.05) thp)))] ; physics: W57-P0-1 pin 11t HIP Thor against >= 12 supply capital air
              [tcap-vik-p (and terran-heavy-cap-air-vik-pin-cm?
                               (let ([vp (assq 'viking-fighter combat-pos-pairs)])
                                 (and vp (> (cdr vp) 0.15) vp)))] ; physics: W62-P0-2B pin Viking surge only below 1.35x cap-air + 0.50x Phoenix parity
              [l19 (if (and tcap-thor-p (not (assq 'thor l18)))
                       (append l18 (list tcap-thor-p))
                       l18)]
              [l20 (if (and tcap-vik-p (not (assq 'viking-fighter l19)))
                       (append l19 (list tcap-vik-p))
                       l19)]
              [pmuta-phx-p (and protoss-anti-muta-pin-cm? (assq 'phoenix combat-pos-pairs))]
              [pmuta-stk-p (and protoss-anti-muta-pin-cm? (assq 'stalker combat-pos-pairs))]
              [l21 (if (and pmuta-phx-p (not (assq 'phoenix l20)))
                       (append l20 (list pmuta-phx-p)) ; physics: W61-P0-2E pin Phoenix AA against >= 3 Mutalisks / Spire
                       l20)]
              [l22 (if (and pmuta-stk-p (not (assq 'stalker l21)))
                       (append l21 (list pmuta-stk-p)) ; physics: W61-P0-2E pin Stalker AA against >= 3 Mutalisks / Spire
                       l21)])
         l22))
     (define max-sc (cdar top-k))
     (define ghost-hv-sup-cm (enemy-ghost-high-value-threat-sup enemy-dist))
     (define v-protoss-emp-cm
       (for/fold ([acc 0.0]) ([(e cnt) (in-hash enemy-dist)])
         (if (memq e '(archon high-templar immortal zealot stalker sentry adept carrier))
             (+ acc (* cnt (exact->inexact (max 25 (enemy-combat-unit-value e)))))
             acc)))
     (define e-pf-cnt-cm (ht-fl enemy-dist 'planetary-fortress 0.0))
     (define pvp-gnd-sup-anchor-cm
       (+ (* 2.0 (ht-fl enemy-dist 'stalker 0.0)) ; sc2-constant: 2.0 supply per Stalker
          (* 2.0 (ht-fl enemy-dist 'zealot 0.0)) ; sc2-constant: 2.0 supply per Zealot
          (* 2.0 (ht-fl enemy-dist 'adept 0.0)) ; sc2-constant: 2.0 supply per Adept
          (* 4.0 (ht-fl enemy-dist 'immortal 0.0)) ; sc2-constant: 4.0 supply per Immortal
          (* 4.0 (ht-fl enemy-dist 'archon 0.0)) ; sc2-constant: 4.0 supply per Archon
          (* 6.0 (ht-fl enemy-dist 'colossus 0.0)) ; sc2-constant: 6.0 supply per Colossus
          (* 3.0 (ht-fl enemy-dist 'disruptor 0.0)))) ; sc2-constant: 3.0 supply per Disruptor
     (define pvp-splash-anchor-sym
       (and (eq? race 'Protoss)
            (< air-share 0.25) ; physics: ground-dominant PvP (< 25% air)
            (< eff-static-fort-cm 6.0) ; physics: >= 6 static forts keeps Tempest siege uncrowded
            (hash? ready-bldgs)
            (> (count-equivalent-structures ready-bldgs 'robotics-facility) 0)
            (>= pvp-gnd-sup-anchor-cm 14.0) ; physics: >= 14.0 Protoss ground supply anchors Robo splash
            (let ([cp (assq 'colossus combat-pos-pairs)]
                  [dp (assq 'disruptor combat-pos-pairs)])
              (cond
                [(and cp dp) (if (>= (cdr cp) (cdr dp)) 'colossus 'disruptor)]
                [cp 'colossus]
                [dp 'disruptor]
                [else #f]))))
     (define exp-pairs
       (for/list ([p (in-list top-k)])
         (define u (car p))
         (define cu (if (eq? u 'viking-fighter) 'viking u))
         (define raw-norm (/ (cdr p) (max 1e-6 max-sc)))
         (define norm
           (cond
             [(and terran-heavy-cap-air-pin-cm? (eq? u 'thor))
              (max raw-norm (clamp-fl (+ 0.86 (* 0.004 (- enemy-cap-air-sup-cm 12.0))) 0.86 0.96))] ; physics: W57-P0-1 scale 11t HIP Thor share smoothly (~36-60 sup at >= 24 cap-air)
             [(and terran-heavy-cap-air-vik-pin-cm? (eq? u 'viking-fighter) (>= raw-norm 0.18))
              (max raw-norm (clamp-fl (+ 0.84 (* 0.004 (- enemy-cap-air-sup-cm 12.0))) 0.84 0.94))] ; physics: W62-P0-2B surge Vikings only below 1.35x cap-air + 0.50x Phoenix live parity
             [(and top-aa-air-pair (eq? u (car top-aa-air-pair))
                   (not (and (eq? u 'viking-fighter) terran-heavy-cap-air-pin-cm? (not terran-heavy-cap-air-vik-pin-cm?))))
              (max raw-norm (* 0.85 (min 1.0 (* 1.6 air-share))))] ; physics: anchor air-superiority counter vs mixed capital air (releases Vikings past live parity)
             [(and terran-tvt-air-ctrl-pair (eq? u 'viking-fighter) (>= raw-norm 0.25))
              (max raw-norm (clamp-fl (+ 0.58 (* 0.012 enemy-tvt-air-ctrl-sup-cm)) 0.62 0.92))] ; physics: anchor TvT Tank-line Viking air-control share
             [(and protoss-anti-bc-pin-cm?
                   (or (memq u '(tempest stalker))
                       (and (eq? u 'void-ray) (not pvt-vr-suppressed-cm?))
                       (and pvt-vr-suppressed-cm? (memq u '(archon high-templar)))))
              (max raw-norm (case u [(void-ray) 0.86] [(tempest) (if pvt-vr-suppressed-cm? 0.90 0.84)] [(stalker) 0.82] [else 0.74]))] ; physics: anchor Tempest+Stalker(+Archon/HT) vs BC+Mech; VoidRay only vs pure early BCs
             [(and protoss-anti-muta-pin-cm? (memq u '(phoenix stalker)))
              (max raw-norm (if (eq? u 'phoenix) 0.92 0.88))] ; physics: W61-P0-2E pin Phoenix + Stalker AA surge vs >= 3 Mutalisks / Spire
             [(and protoss-late-anti-tank-wing-cm? (memq u '(tempest carrier)) (>= raw-norm 0.22))
              (max raw-norm (if (eq? u 'tempest) 0.84 0.80))] ; physics: W55-P0-1B/W61-P0-2D anchor ~4-6 Tempest/Carrier wing vs Tank walls
             [(and marauder-pair (eq? u 'marauder))
              (max raw-norm 0.84)] ; physics: anchor Marauder Armored-breaker share vs Siege Tank / Stalker / Immortal lines
             [(and zerg-gnd-siege-bl-anchor? (eq? u 'brood-lord))
              (max raw-norm (cond [zvt-heavy-tank-bl-cm? 0.94] ; governor-param: W55-P0-1C anchor ~24-32 supply Brood Lord core vs >= 6 Tanks
                                  [(< air-share 0.35) 0.88]
                                  [else 0.82]))] ; governor-param: >= 0.16 Brood Lord siegebreaker share vs ground siege/deathballs
             [(and zvp-corruptor-floor-cm? (eq? u 'corruptor))
              (max raw-norm 0.86)] ; physics: W55-P0-1C anchor 1.5x Corruptor AA floor vs >= 3 Colossus/Tempest/VoidRay/Carrier
             [(and bl-corruptor-escort-pair (eq? u 'corruptor))
              (max raw-norm 0.56)] ; governor-param: Corruptor morph-parent & escort staging floor above 0.02 prune threshold
             [(and pvp-splash-anchor-sym
                   (eq? u pvp-splash-anchor-sym)
                   (>= raw-norm 0.30)) ; physics: >= 0.30 raw-norm confirms post-5:30 PvP splash boost
              (max raw-norm 0.82)] ; governor-param: anchor top PvP Robo splash unit above CC-COUNTER-TECH-WEIGHT-MIN without crowding Immortal core
             [(and reserved-caster-pair (eq? u (car reserved-caster-pair)))
              (max raw-norm
                   (if (eq? u 'ghost)
                       (clamp-fl (+ 0.56 (* 0.012 (max ghost-hv-sup-cm (if (>= (/ v-protoss-emp-cm (max 1.0 v-e)) 0.50) 14.0 0.0))))
                                 0.56 0.78) ; governor-param: scale Ghost anchor smoothly with HV spellcaster/bio-psi supply
                       0.68))] ; governor-param: anchor reserved siege/EMP caster above 0.02 prune floor
             [else raw-norm]))
         (define aa-mult
           (cond
             [(and (>= air-share 0.22)
                   (or (sc2-unit-can-attack-air? cu)
                       (memq u '(raven viper high-templar archon))))
              (+ 1.0 (* 0.85 air-share))] ; physics: boost anti-air weight proportionally to enemy air value share
             [(>= air-share 0.65)
              (* 0.12 (max 0.05 (- 1.0 air-share)))] ; physics: penalize 0-air-DPS ground units when enemy air >= 65%
             [else 1.0]))
         (define w (* aa-mult (exp (/ (- norm 1.0) CC-SOFTMAX-TEMP))))
         (cons u w)))
     (define exp-sum (for/fold ([s 0.0]) ([p (in-list exp-pairs)]) (+ s (cdr p))))
     (define e-tank-sieged-cm (ht-fl enemy-dist 'siege-tank-sieged 0.0))
     (define e-tank-tot-cm (+ (ht-fl enemy-dist 'siege-tank 0.0) e-tank-sieged-cm))
     (define e-tank-sieged-sh-cm (/ e-tank-sieged-cm (max 1.0 e-tank-tot-cm)))
     (define tank-heavy-bane-cm? (>= e-tank-tot-cm 4.0)) ; physics: >= 4 Siege Tanks vaporize Baneling lines
     (define enemy-zvz-roach-rav-sup-cm
       (if (eq? race 'Zerg)
           (+ (* 2.0 (ht-fl enemy-dist 'roach 0.0)) ; sc2-constant: 2.0 supply per Roach
              (* 3.0 (ht-fl enemy-dist 'ravager 0.0))) ; sc2-constant: 3.0 supply per Ravager
           0.0))
     (define enemy-zvz-muta-cnt-cm (if (eq? race 'Zerg) (ht-fl enemy-dist 'mutalisk 0.0) 0.0))
     (define zvz-roach-heavy-bane-cm?
       (and (eq? race 'Zerg) (>= enemy-zvz-roach-rav-sup-cm 24.0))) ; physics: W54-P1-5 >= 24 Roach+Ravager supply (>= 12 Roaches) decays Banelings
     (define zvz-muta-heavy-bane-cm?
       (and (eq? race 'Zerg) (>= enemy-zvz-muta-cnt-cm 4.0))) ; physics: W54-P1-5 >= 4 Mutalisks redirects Baneling gas into Hydra/Corruptor
     (define tank-bane-max-w
       (if tank-heavy-bane-cm?
           (/ CC-BANELING-MIXED-MAX-WEIGHT
              (+ 1.0 (* 0.42 (- e-tank-tot-cm 3.0) (+ 1.0 (* 0.50 e-tank-sieged-sh-cm))))) ; physics: continuous Siege Tank splash share decay
           1.0))
     (define zvz-roach-bane-max-w
       (if zvz-roach-heavy-bane-cm?
           (/ CC-BANELING-MIXED-MAX-WEIGHT
              (+ 1.0 (* 0.14 (- enemy-zvz-roach-rav-sup-cm 20.0)))) ; physics: continuous ZvZ anti-Roach Baneling share decay
           1.0))
     (define zvz-muta-bane-max-w
       (if zvz-muta-heavy-bane-cm?
           (/ CC-BANELING-MIXED-MAX-WEIGHT
              (+ 1.0 (* 0.45 (- enemy-zvz-muta-cnt-cm 3.0)))) ; physics: continuous ZvZ anti-Mutalisk Baneling share decay
           1.0))
     (define eff-bane-max-w
       (min tank-bane-max-w
            zvz-roach-bane-max-w
            zvz-muta-bane-max-w
            (if (or (and (>= armored-gnd-share 0.55) (< light-gnd-share 0.20)) ; pro-data: >= 55% Armored with < 20% Light ground suppresses Banelings
                    (and (>= e-pf-cnt-cm 1.0) (< light-gnd-share 0.50))) ; physics: Planetary Fortress 3-armor 1.25t splash suppresses Baneling feeds
                CC-BANELING-ARMORED-MAX-WEIGHT
                CC-BANELING-MIXED-MAX-WEIGHT)))
     (define enemy-zvz-roach-hydra-cnt-cm
       (if (eq? race 'Zerg)
           (+ (ht-fl enemy-dist 'roach 0.0)
              (ht-fl enemy-dist 'ravager 0.0)
              (ht-fl enemy-dist 'hydralisk 0.0))
           0.0))
     (define zvz-rhl-ling-cap-cm?
       (and (eq? race 'Zerg)
            (hash? ready-bldgs)
            (> (+ (count-equivalent-structures ready-bldgs 'roach-warren)
                  (count-equivalent-structures ready-bldgs 'hydralisk-den)
                  (count-equivalent-structures ready-bldgs 'lurker-den))
               0) ; physics: W62-P0-2C require RoachWarren/HydraDen/LurkerDen ready before hard-capping ZvZ Lings (#5189241)
            (>= enemy-zvz-roach-hydra-cnt-cm 8.0))) ; physics: >= 8 enemy Roaches+Ravagers+Hydras shred 35-HP Zerglings
     (define eff-zvz-ling-max-w
       (if zvz-rhl-ling-cap-cm?
           (/ 0.08 (+ 1.0 (* 0.08 (max 0.0 (- enemy-zvz-roach-hydra-cnt-cm 8.0))))) ; physics: W62-P0-2C hard <= 0.08 ZvZ Zergling cap decaying smoothly vs mass Roach/Hydra
           1.0))
     (define phys-ht
       (for/hasheq ([p (in-list exp-pairs)])
         (define u (car p))
         (define raw-w0 (/ (cdr p) (max 1e-6 exp-sum)))
         (define raw-w1
           (cond
             [(eq? u 'widow-mine) (min CC-WIDOW-MINE-MAX-WEIGHT raw-w0)]
             [(and (eq? u 'zergling) zvz-rhl-ling-cap-cm?) (min eff-zvz-ling-max-w raw-w0)]
             [else raw-w0]))
         (define raw-w
           (if (and (eq? u 'baneling)
                    (or (>= armored-gnd-share 0.55) (< light-gnd-share 0.50)
                        (>= e-pf-cnt-cm 1.0) tank-heavy-bane-cm?
                        zvz-roach-heavy-bane-cm? zvz-muta-heavy-bane-cm?)) ; physics: kamikaze Banelings capped vs Armored/PF/Tank/Roach/Muta
               (min eff-bane-max-w raw-w1)
               raw-w1))
         (values u (if (hash-ref PURE-SUPPORT-OR-CASTER-SYMS u #f)
                       (min CC-CASTER-MAX-WEIGHT raw-w)
                       raw-w))))
     (define alpha-obs
       (if explicit-empty-prior?
           1.0
           (/ v-e (+ v-e CC-PRIOR-BLEND-PIVOT-VAL))))
     (define bio-can-engage?
       (or (> (ht-fl raw-scores 'marine 0.0) 0.01)
           (> (ht-fl raw-scores 'marauder 0.0) 0.01)))
     (define all-keys
       (filter (lambda (k)
                 (not (memq k '(warp-prism warp-prism-phasing overseer overseer-siege-mode
                                observer observer-siege-mode))))
               (remove-duplicates (append (hash-keys prior) (hash-keys phys-ht)))))
     (define blended-raw
       (for/hasheq ([u (in-list all-keys)])
         (define u-canon (if (eq? u 'viking) 'viking-fighter u))
         (define wp0 (ht-fl prior u (ht-fl prior (if (eq? u 'viking-fighter) 'viking u) 0.0)))
         ;; Zero out prior weight for 0-output ground-only units when enemy force is known,
         ;; while keeping Medivac support prior alive whenever Bio can engage (< 65% enemy air).
         (define can-engage?
           (and (or (< air-share 0.65) ; physics: >= 65% enemy air zeroes 0-AA ground base-comp prior
                    (sc2-unit-can-attack-air? u-canon)
                    (memq u-canon '(raven viper high-templar archon)))
                (not (and (memq u-canon '(zealot immortal zergling))
                          (<= (ht-fl raw-scores u-canon 0.0) (* 0.12 max-sc)))) ; physics: zero Zealot/Immortal/Zergling prior when hard-countered
                (or (> (ht-fl raw-scores u-canon 0.0) 0.01)
                    (and (eq? u-canon 'medivac)
                         bio-can-engage?
                         (< air-share 0.65)
                         (> (ht-fl raw-scores 'medivac 0.0) (* 0.10 max-sc)))))) ; physics: decay Medivac prior once Bio healing is saturated
         (define pf-prior-decay
           (cond
             [(and (eq? race 'Zerg)
                   (>= e-pf-cnt-cm 1.0)
                   (< air-share 0.55)
                   (memq u-canon '(zergling baneling)))
              (/ 1.0 (+ 1.0 (* 2.60 e-pf-cnt-cm)))] ; physics: decay Zergling/Baneling opening prior vs confirmed Planetary Fortress
             [(and (eq? race 'Zerg)
                   tank-heavy-bane-cm?
                   (< air-share 0.55)
                   (eq? u-canon 'baneling))
              (/ 1.0 (+ 1.0 (* 0.85 (- e-tank-tot-cm 3.0) (+ 1.0 (* 0.50 e-tank-sieged-sh-cm)))))] ; physics: decay Baneling opening prior vs Siege Tank line
             [(and (eq? race 'Zerg)
                   (or zvz-roach-heavy-bane-cm? zvz-muta-heavy-bane-cm?)
                   (eq? u-canon 'baneling))
              (/ 1.0 (+ 1.0
                        (if zvz-roach-heavy-bane-cm? (* 0.25 (- enemy-zvz-roach-rav-sup-cm 20.0)) 0.0)
                        (if zvz-muta-heavy-bane-cm? (* 0.65 (- enemy-zvz-muta-cnt-cm 3.0)) 0.0)))] ; physics: W54-P1-5 decay ZvZ Baneling prior vs Armored Roaches/Mutas
             [(and zvz-rhl-ling-cap-cm? (eq? u-canon 'zergling))
              (/ 1.0 (+ 1.0 (* 0.45 enemy-zvz-roach-hydra-cnt-cm)))] ; physics: W62-P0-2C decay ZvZ Zergling opening prior vs >= 8 Roach/Hydra (#5189241)
             [else 1.0]))
         (define wp (if (and (> v-e 0.0) (not can-engage?)) 0.0 (* wp0 pf-prior-decay)))
         (define wo (ht-fl phys-ht u-canon 0.0))
         (values u-canon (+ (* (- 1.0 alpha-obs) wp) (* alpha-obs wo)))))
     (define b-sum (for/fold ([s 0.0]) ([v (in-hash-values blended-raw)]) (+ s v)))
     (if (> b-sum 1e-6)
         (let* ([norm-ht0
                 (for/hasheq ([(k v) (in-hash blended-raw)] #:when (> (/ v b-sum) 0.02))
                   (values k (/ v b-sum)))]
                [wm-w (ht-fl norm-ht0 'widow-mine 0.0)]
                ;; Law C: cap `'widow-mine` share at <= 0.15 whenever another combat unit is active
                [norm-ht1
                 (if (and (> wm-w CC-WIDOW-MINE-MAX-WEIGHT) (> (hash-count norm-ht0) 1))
                     (let* ([other-sum (max 1e-6 (- 1.0 wm-w))]
                            [scale (/ (- 1.0 CC-WIDOW-MINE-MAX-WEIGHT) other-sum)])
                       (for/hasheq ([(k v) (in-hash norm-ht0)])
                         (values k (if (eq? k 'widow-mine) CC-WIDOW-MINE-MAX-WEIGHT (* v scale)))))
                     norm-ht0)]
                [bn-w (ht-fl norm-ht1 'baneling 0.0)]
                ;; Cap `'baneling` share against Armored/PF/Tank-heavy/ZvZ-Roach/Muta pushes
                [norm-ht2a
                 (if (and (or (>= armored-gnd-share 0.55) (< light-gnd-share 0.50)
                              (>= e-pf-cnt-cm 1.0) tank-heavy-bane-cm?
                              zvz-roach-heavy-bane-cm? zvz-muta-heavy-bane-cm?)
                          (> bn-w eff-bane-max-w)
                          (> (hash-count norm-ht1) 1))
                     (let* ([other-sum (max 1e-6 (- 1.0 bn-w))]
                            [scale (/ (- 1.0 eff-bane-max-w) other-sum)])
                       (for/hasheq ([(k v) (in-hash norm-ht1)])
                         (values k (if (eq? k 'baneling) eff-bane-max-w (* v scale)))))
                     norm-ht1)]
                [zl-w (ht-fl norm-ht2a 'zergling 0.0)]
                ;; W62-P0-2C (#5189241): Hard-cap ZvZ Zergling share <= eff-zvz-ling-max-w (<= 0.08) vs >= 8 Roach/Hydra
                [norm-ht2
                 (if (and zvz-rhl-ling-cap-cm?
                          (> zl-w eff-zvz-ling-max-w)
                          (> (hash-count norm-ht2a) 1))
                     (let* ([other-sum (max 1e-6 (- 1.0 zl-w))]
                            [scale (/ (- 1.0 eff-zvz-ling-max-w) other-sum)])
                       (for/hasheq ([(k v) (in-hash norm-ht2a)])
                         (values k (if (eq? k 'zergling) eff-zvz-ling-max-w (* v scale)))))
                     norm-ht2a)]
                [over-caster
                 (findf (lambda (kv)
                          (and (hash-ref PURE-SUPPORT-OR-CASTER-SYMS (car kv) #f)
                               (> (cdr kv) CC-CASTER-MAX-WEIGHT)))
                        (hash->list norm-ht2))]
                [norm-ht3
                 (if (and over-caster (> (hash-count norm-ht2) 1))
                     (let* ([ck (car over-caster)]
                            [cw (cdr over-caster)]
                            [other-sum (max 1e-6 (- 1.0 cw))]
                            [scale (/ (- 1.0 CC-CASTER-MAX-WEIGHT) other-sum)])
                       (for/hasheq ([(k v) (in-hash norm-ht2)])
                         (values k (if (eq? k ck) CC-CASTER-MAX-WEIGHT (* v scale)))))
                     norm-ht2)]
                [norm-ht4
                 (if (and (eq? race 'Zerg)
                          (enemy-anti-muta-saturation? enemy-dist bio-tank-confirmed?)
                          (> (ht-fl norm-ht3 'mutalisk 0.0) 0.0)
                          (> (hash-count norm-ht3) 1))
                     (let* ([mw (ht-fl norm-ht3 'mutalisk 0.0)]
                            [rem-s (max 1e-6 (- 1.0 mw))])
                       (for/hasheq ([(k v) (in-hash norm-ht3)] #:unless (eq? k 'mutalisk))
                         (values k (/ v rem-s))))
                     norm-ht3)]
                [terran-pin-floors
                 (append
                  (if terran-anti-turtle-pin-cm?
                      (append (if (and terran-anti-turtle-bc-pin-cm?
                                       (or (> (ht-fl raw-scores 'battlecruiser 0.0) 0.0)
                                           (and (hash? ready-bldgs)
                                                (> (count-equivalent-structures ready-bldgs 'fusion-core) 0))))
                                  (list (cons 'battlecruiser CC-ANTI-TURTLE-BC-MIN-SHARE))
                                  '())
                              (if (and terran-anti-turtle-tvp-pin-cm?
                                       (< air-share 0.55)
                                       (or (> (ht-fl raw-scores 'siege-tank 0.0) 0.0)
                                           (and (hash? ready-bldgs)
                                                (> (count-equivalent-structures ready-bldgs 'factory) 0))))
                                  (list (cons 'siege-tank CC-ANTI-TURTLE-LIB-MIN-SHARE))
                                  '())
                              (if (or (> (ht-fl raw-scores 'liberator 0.0) 0.0)
                                      (and (hash? ready-bldgs)
                                           (> (count-equivalent-structures ready-bldgs 'starport) 0)))
                                  (list (cons 'liberator CC-ANTI-TURTLE-LIB-MIN-SHARE))
                                  '()))
                      '())
                  (if terran-anti-zealot-pin-cm?
                      (let* ([hb-sym (if (> (ht-fl raw-scores 'hellbat 0.0) 0.01) 'hellbat 'hellion)]
                             [cur-wm (ht-fl norm-ht4 'widow-mine 0.0)]
                             [cur-hb (ht-fl norm-ht4 hb-sym 0.0)])
                        (if (< (+ cur-wm cur-hb) CC-ANTI-ZEALOT-SCREEN-MIN-SH)
                            (let* ([tgt-wm (min CC-WIDOW-MINE-MAX-WEIGHT (max cur-wm 0.13))] ; physics: <= 0.15 WidowMine cap
                                   [tgt-hb (max cur-hb (- (+ CC-ANTI-ZEALOT-SCREEN-MIN-SH 0.01) tgt-wm))])
                              (list (cons 'widow-mine tgt-wm) (cons hb-sym tgt-hb)))
                            '()))
                      '()))]
                [norm-ht5 (enforce-comp-share-floors norm-ht4 terran-pin-floors)]
                [protoss-3b-wg-buf?
                 (and (eq? race 'Protoss)
                      (hash? ready-bldgs)
                      (>= (count-equivalent-structures ready-bldgs 'nexus) 3) ; pro-data: >= 3-base Protoss WarpGate frontline mineral sink
                      (< air-share 0.55) ; physics: ground/mixed engagement requires Chargelot+Stalker buffer
                      (< (+ (ht-fl norm-ht5 'zealot 0.0) (ht-fl norm-ht5 'stalker 0.0)) 0.25) ; governor-param: >= 0.24..0.25 Zealot+Stalker frontline floor
                      (> (+ (ht-fl raw-scores 'zealot 0.0) (ht-fl raw-scores 'stalker 0.0)) 0.05))])
           (if protoss-3b-wg-buf?
               (let* ([z-sc0 (ht-fl raw-scores 'zealot 0.0)]
                      [s-sc0 (ht-fl raw-scores 'stalker 0.0)]
                      [z-sc (if (>= air-share 0.40) (* 0.20 z-sc0) z-sc0)] ; physics: weight Stalker AA when enemy air >= 40%
                      [zs-tot (max 1e-6 (+ z-sc s-sc0))]
                      [tgt-zs 0.25] ; governor-param: 0.25 WarpGate frontline share (>= 0.24 floor)
                      [z-tgt0 (* tgt-zs (/ z-sc zs-tot))]
                      [z-tgt (if (< z-tgt0 0.03) 0.0 z-tgt0)] ; governor-param: avoid sub-3% dust share
                      [s-tgt (- tgt-zs z-tgt)]
                      [non-zs-sum (for/fold ([s 0.0]) ([(k v) (in-hash norm-ht5)]
                                                       #:unless (memq k '(zealot stalker)))
                                    (+ s v))]
                      [scale (if (> non-zs-sum 1e-6) (/ (- 1.0 tgt-zs) non-zs-sum) 0.0)]
                      [h0 (for/hasheq ([(k v) (in-hash norm-ht5)]
                                       #:unless (memq k '(zealot stalker)))
                            (values k (* v scale)))]
                      [h1 (if (> z-tgt 0.0) (hash-set h0 'zealot z-tgt) h0)])
                 (if (> s-tgt 0.0) (hash-set h1 'stalker s-tgt) h1))
               norm-ht5))
         (default-race-prior race))]))

;; Computes `P_cloak` in `[0.0, 1.0]`, explicitly ignoring enemy Creep Tumors (`w2-p0-2b`!).
(define (compute-cloak-threat-posterior input)
  (define fp (macro-step-input-perception input))
  (define owm (macro-step-input-owm input))
  (define sum (resolve-owm-summary owm))
  (define sig (if (owm-control-signals? owm) owm (owm-build-control-signals owm)))
  (define ts (and (frame-perception? fp) (frame-perception-threat-summary fp)))
  (define bldgs (if sum (opponent-world-summary-known-bldg-counts sum) (hasheq)))
  (define e-units (if sum (opponent-world-summary-known-unit-counts sum) (hasheq)))

  (define active-cloak-unit?
    (or (and ts (> (threat-summary-cloak-unit-cnt ts) 0))
        (owm-control-signals-requires-detection? sig)
        (and sum (opponent-world-summary-requires-detection? sum))
        (> (+ (ht-int e-units 'dark-templar)
              (ht-int e-units 'banshee)
              (ht-int e-units 'ghost)
              (ht-int e-units 'lurker)
              (ht-int e-units 'lurker-mp)
              (ht-int e-units 'lurker-burrowed)
              (ht-int e-units 'lurker-mp-burrowed)
              (ht-int e-units 'widow-mine)
              (ht-int e-units 'widow-mine-burrowed))
           0)))
  (define cloak-tech-bldg?
    (or (and ts (> (threat-summary-cloak-bldg-cnt ts) 0))
        (> (+ (ht-int bldgs 'dark-shrine)
              (ht-int bldgs 'ghost-academy)
              (ht-int bldgs 'lurker-den)
              (ht-int bldgs 'lurker-den-mp)
              (ht-int bldgs 'starport-techlab))
           0)))
  (define hidden-gas?
    (or (owm-control-signals-hidden-gas-tech-risk? sig)
        (and sum (opponent-world-summary-hidden-gas-tech-risk? sum))
        (owm-enemy-1base-double-gas? owm)))
  (define entropy (owm-tech-posterior-entropy owm))

  (clamp-fl
   (max (if active-cloak-unit? 0.95 0.0)
        (if cloak-tech-bldg? 0.80 0.0)
        (if (and hidden-gas? (>= entropy 1.15)) 0.55 0.0)
        (min 0.55 (* 0.22 entropy))) ; governor-param: cap unverified fog entropy prior at 0.55 (< 0.65 static-AA threshold)
   0.0
   1.0))

(define UNIT-MATCHING-UPGRADES
  (hasheq
   'zergling       '(metabolic-boost zerg-melee-weapons-1 zerg-ground-armor-1 zerg-melee-weapons-2 zerg-ground-armor-2 zergling-attackspeed zerg-melee-weapons-3 zerg-ground-armor-3)
   'baneling       '(centrifical-hooks zerg-melee-weapons-1 zerg-ground-armor-1 zerg-melee-weapons-2 zerg-ground-armor-2 zerg-melee-weapons-3 zerg-ground-armor-3)
   'roach          '(glial-reconstitution zerg-missile-weapons-1 zerg-ground-armor-1 zerg-missile-weapons-2 zerg-ground-armor-2 tunneling-claws zerg-missile-weapons-3 zerg-ground-armor-3)
   'ravager        '(zerg-missile-weapons-1 zerg-ground-armor-1 zerg-missile-weapons-2 zerg-ground-armor-2 zerg-missile-weapons-3 zerg-ground-armor-3)
   'hydralisk      '(grooved-spines muscular-augments zerg-missile-weapons-1 zerg-ground-armor-1 zerg-missile-weapons-2 zerg-ground-armor-2 zerg-missile-weapons-3 zerg-ground-armor-3)
   'lurker         '(adaptive-talons seismic-spines zerg-missile-weapons-1 zerg-ground-armor-1 zerg-missile-weapons-2 zerg-ground-armor-2 zerg-missile-weapons-3 zerg-ground-armor-3)
   'mutalisk       '(zerg-flyer-weapons-1 zerg-flyer-armor-1 zerg-flyer-weapons-2 zerg-flyer-armor-2 zerg-flyer-weapons-3 zerg-flyer-armor-3)
   'corruptor      '(zerg-flyer-weapons-1 zerg-flyer-armor-1 zerg-flyer-weapons-2 zerg-flyer-armor-2 zerg-flyer-weapons-3 zerg-flyer-armor-3)
   'brood-lord     '(zerg-flyer-weapons-1 zerg-flyer-armor-1 zerg-flyer-weapons-2 zerg-flyer-armor-2 zerg-melee-weapons-2 zerg-flyer-weapons-3 zerg-flyer-armor-3 zerg-melee-weapons-3)
   'infestor       '(neural-parasite)
   'ultralisk      '(chitinous-plating anabolic-synthesis zerg-melee-weapons-2 zerg-ground-armor-2 zerg-melee-weapons-3 zerg-ground-armor-3)
   'marine         '(stimpack combat-shield terran-infantry-weapons-1 terran-infantry-armor-1 terran-infantry-weapons-2 terran-infantry-armor-2 terran-infantry-weapons-3 terran-infantry-armor-3)
   'marauder       '(stimpack concussive-shells terran-infantry-weapons-1 terran-infantry-armor-1 terran-infantry-weapons-2 terran-infantry-armor-2 terran-infantry-weapons-3 terran-infantry-armor-3)
   'ghost          '(personal-cloaking terran-infantry-weapons-1 terran-infantry-armor-1 terran-infantry-weapons-2 terran-infantry-armor-2)
   'hellion        '(infernal-pre-igniter terran-vehicle-weapons-1 terran-vehicle-weapons-2)
   'hellbat        '(infernal-pre-igniter terran-vehicle-weapons-1 terran-vehicle-and-ship-plating-1 terran-vehicle-weapons-2 terran-vehicle-and-ship-plating-2 terran-vehicle-and-ship-plating-3)
   'widow-mine     '(drilling-claws)
   'siege-tank     '(terran-vehicle-weapons-1 terran-vehicle-and-ship-plating-1 terran-vehicle-weapons-2 terran-vehicle-and-ship-plating-2 terran-vehicle-weapons-3 terran-vehicle-and-ship-plating-3)
   'thor           '(terran-vehicle-weapons-1 terran-vehicle-and-ship-plating-1 terran-vehicle-weapons-2 terran-vehicle-and-ship-plating-2 terran-vehicle-weapons-3 terran-vehicle-and-ship-plating-3)
   'viking-fighter '(terran-ship-weapons-1 terran-vehicle-and-ship-plating-1 terran-ship-weapons-2 terran-vehicle-and-ship-plating-2 terran-ship-weapons-3 terran-vehicle-and-ship-plating-3)
   'liberator      '(advanced-ballistics terran-ship-weapons-1 terran-ship-weapons-2 terran-ship-weapons-3)
   'banshee        '(banshee-cloak hyperflight-rotors terran-ship-weapons-1 terran-ship-weapons-2)
   'raven          '(interference-matrix terran-vehicle-and-ship-plating-1 terran-vehicle-and-ship-plating-2 terran-vehicle-and-ship-plating-3)
   'battlecruiser  '(weapon-refit terran-ship-weapons-1 terran-vehicle-and-ship-plating-1 terran-ship-weapons-2 terran-vehicle-and-ship-plating-2 terran-ship-weapons-3 terran-vehicle-and-ship-plating-3)
   'zealot         '(warp-gate-research charge protoss-ground-weapons-1 protoss-ground-armor-1 protoss-ground-weapons-2 protoss-ground-armor-2 protoss-shields-1 protoss-ground-weapons-3 protoss-ground-armor-3)
   'stalker        '(warp-gate-research blink protoss-ground-weapons-1 protoss-ground-armor-1 protoss-ground-weapons-2 protoss-ground-armor-2 protoss-ground-weapons-3 protoss-ground-armor-3)
   'adept          '(warp-gate-research resonating-glaives protoss-ground-weapons-1 protoss-ground-weapons-2)
   'high-templar   '(psi-storm protoss-ground-armor-1 protoss-shields-1 protoss-shields-2)
   'dark-templar   '(shadow-strike protoss-ground-weapons-1 protoss-ground-weapons-2 protoss-ground-weapons-3)
   'archon         '(protoss-ground-weapons-1 protoss-shields-1 protoss-ground-weapons-2 protoss-shields-2 protoss-ground-weapons-3 protoss-shields-3)
   'immortal       '(protoss-ground-weapons-1 protoss-ground-armor-1 protoss-ground-weapons-2 protoss-ground-armor-2 protoss-ground-weapons-3 protoss-ground-armor-3)
   'colossus       '(extended-thermal-lance protoss-ground-weapons-1 protoss-ground-weapons-2 protoss-ground-weapons-3)
   'void-ray       '(flux-vanes protoss-air-weapons-1 protoss-air-armor-1 protoss-air-weapons-2 protoss-air-armor-2 protoss-air-weapons-3 protoss-air-armor-3)
   'phoenix        '(anion-pulse-crystals protoss-air-weapons-1 protoss-air-weapons-2)
   'carrier        '(protoss-air-weapons-1 protoss-air-armor-1 protoss-air-weapons-2 protoss-air-armor-2 protoss-air-weapons-3 protoss-air-armor-3 protoss-shields-1)
   'tempest        '(protoss-air-weapons-1 protoss-air-armor-1 protoss-air-weapons-2 protoss-air-armor-2 protoss-air-weapons-3 protoss-air-armor-3)))

(define ALL-SOLVER-UPGRADES
  (remove-duplicates
   (append '(burrow pneumatized-carapace interference-matrix)
           (apply append (hash-values UNIT-MATCHING-UPGRADES)))))

(define AIR-ONLY-SCALING-UPGRADES
  '(zerg-flyer-weapons-1 zerg-flyer-weapons-2 zerg-flyer-weapons-3
    zerg-flyer-armor-1 zerg-flyer-armor-2 zerg-flyer-armor-3
    protoss-air-weapons-1 protoss-air-weapons-2 protoss-air-weapons-3
    protoss-air-armor-1 protoss-air-armor-2 protoss-air-armor-3
    flux-vanes anion-pulse-crystals
    terran-ship-weapons-1 terran-ship-weapons-2 terran-ship-weapons-3
    hyperflight-rotors banshee-cloak advanced-ballistics))

(define (ally-air-combat-supply race units)
  (exact->inexact
   (case race
     [(Zerg)
      (+ (* 2 (count-equivalent-units units 'mutalisk))
         (* 2 (count-equivalent-units units 'corruptor))
         (* 4 (count-equivalent-units units 'brood-lord))
         (* 3 (count-equivalent-units units 'viper)))]
     [(Protoss)
      (+ (* 2 (count-equivalent-units units 'phoenix))
         (* 3 (count-equivalent-units units 'oracle))
         (* 4 (count-equivalent-units units 'void-ray))
         (* 4 (count-equivalent-units units 'tempest))
         (* 6 (count-equivalent-units units 'carrier))
         (* 8 (count-equivalent-units units 'mothership)))]
     [else
      (+ (* 2 (count-equivalent-units units 'viking-fighter))
         (* 3 (count-equivalent-units units 'liberator))
         (* 3 (count-equivalent-units units 'banshee))
         (* 6 (count-equivalent-units units 'battlecruiser)))])))

(define SEQUENTIAL-UPGRADE-PREV
  (hasheq
   'zerg-melee-weapons-2 'zerg-melee-weapons-1
   'zerg-melee-weapons-3 'zerg-melee-weapons-2
   'zerg-missile-weapons-2 'zerg-missile-weapons-1
   'zerg-missile-weapons-3 'zerg-missile-weapons-2
   'zerg-ground-armor-2 'zerg-ground-armor-1
   'zerg-ground-armor-3 'zerg-ground-armor-2
   'zerg-flyer-weapons-2 'zerg-flyer-weapons-1
   'zerg-flyer-weapons-3 'zerg-flyer-weapons-2
   'zerg-flyer-armor-2 'zerg-flyer-armor-1
   'zerg-flyer-armor-3 'zerg-flyer-armor-2
   'terran-infantry-weapons-2 'terran-infantry-weapons-1
   'terran-infantry-weapons-3 'terran-infantry-weapons-2
   'terran-infantry-armor-2 'terran-infantry-armor-1
   'terran-infantry-armor-3 'terran-infantry-armor-2
   'terran-vehicle-weapons-2 'terran-vehicle-weapons-1
   'terran-vehicle-weapons-3 'terran-vehicle-weapons-2
   'terran-ship-weapons-2 'terran-ship-weapons-1
   'terran-ship-weapons-3 'terran-ship-weapons-2
   'terran-vehicle-and-ship-plating-2 'terran-vehicle-and-ship-plating-1
   'terran-vehicle-and-ship-plating-3 'terran-vehicle-and-ship-plating-2
   'protoss-ground-weapons-2 'protoss-ground-weapons-1
   'protoss-ground-weapons-3 'protoss-ground-weapons-2
   'protoss-ground-armor-2 'protoss-ground-armor-1
   'protoss-ground-armor-3 'protoss-ground-armor-2
   'protoss-shields-2 'protoss-shields-1
   'protoss-shields-3 'protoss-shields-2
   'protoss-air-weapons-2 'protoss-air-weapons-1
   'protoss-air-weapons-3 'protoss-air-weapons-2
   'protoss-air-armor-2 'protoss-air-armor-1
   'protoss-air-armor-3 'protoss-air-armor-2))

(define SEQUENTIAL-UPGRADE-NEXT
  (for/hasheq ([(nxt prv) (in-hash SEQUENTIAL-UPGRADE-PREV)])
    (values prv nxt)))

(define (upgrade-superseded-by-higher? up r-upgs p-upgs)
  (let loop ([cur (hash-ref SEQUENTIAL-UPGRADE-NEXT up #f)])
    (cond
      [(not cur) #f]
      [(or (memq cur r-upgs) (memq cur p-upgs)) #t]
      [else (loop (hash-ref SEQUENTIAL-UPGRADE-NEXT cur #f))])))

;; Computes continuous active spatial fronts `N_active_fronts(z)` >= 1.0 from distinct
;; allied combat army prongs (`>= 26.0t` separation), exposed outer expansions (`> 2` bases),
;; and dispersed stealth/burrow harassment pressure.
(define (compute-active-spatial-fronts input #:enemy-dist [enemy-dist-opt #f])
  (define race (macro-step-input-race input))
  (define rdy (macro-step-input-ready-bldg-counts input))
  (define fp (macro-step-input-perception input))
  (define enemy-dist (or enemy-dist-opt (build-believed-enemy-distribution input)))
  (define r-bases
    (max 1
         (case race
           [(Zerg)    (count-equivalent-structures rdy 'hatchery)]
           [(Protoss) (count-equivalent-structures rdy 'nexus)]
           [else      (count-equivalent-structures rdy 'command-center)])))
  (define workers
    (+ (macro-step-input-mineral-harvesters input)
       (macro-step-input-gas-harvesters input)))
  (define ally-sup
    (max 0.0 (exact->inexact (- (macro-step-input-supply-used input) workers))))

  (define spatial-prongs
    (if (frame-perception? fp)
        (let* ([grid (frame-perception-ally-all-grid fp)]
               [entries (spatial-grid-entries grid)]
               [n (spatial-grid-count grid)]
               [centers
                (for/fold ([cs '()]) ([i (in-range n)])
                  (define e (vector-ref entries i))
                  (if (and (fp-entry-combat? e) (not (fp-entry-bldg? e)))
                      (let ([ex (fp-entry-x e)]
                            [ey (fp-entry-y e)])
                        (if (ormap (lambda (c)
                                     (let ([dx (- ex (car c))]
                                           [dy (- ey (cdr c))])
                                       (<= (+ (* dx dx) (* dy dy)) 676.0))) ; physics: 26.0^2 tile cluster radius
                                   cs)
                            cs
                            (cons (cons ex ey) cs)))
                      cs))])
          (clamp-fl (max 1.0 (exact->inexact (length centers))) 1.0 3.5)) ; physics: 1.0..3.5 distinct army prongs
        (+ 1.0 (clamp-fl (/ (- ally-sup 42.0) 50.0) 0.0 1.4)))) ; physics: headless multi-prong scaling with army mass

  (define exposed-outer-bases
    (clamp-fl (* 0.38 (max 0.0 (- (exact->inexact r-bases) 2.0))) 0.0 1.6)) ; physics: outer bases beyond main+natural

  (define stealth-cnt
    (+ (ht-fl enemy-dist 'ghost 0.0)
       (ht-fl enemy-dist 'widow-mine 0.0)
       (ht-fl enemy-dist 'widow-mine-burrowed 0.0)
       (ht-fl enemy-dist 'dark-templar 0.0)
       (ht-fl enemy-dist 'banshee 0.0)
       (ht-fl enemy-dist 'lurker 0.0)
       (ht-fl enemy-dist 'lurker-mp 0.0)
       (ht-fl enemy-dist 'lurker-burrowed 0.0)
       (ht-fl enemy-dist 'lurker-mp-burrowed 0.0)))
  (define stealth-spread
    (if (>= r-bases 3) ; physics: 3+ base map split amplifies multi-vector stealth/mine spread
        (clamp-fl (* 0.16 stealth-cnt) 0.0 1.35) ; physics: up to +1.35 front demand under heavy stealth dispersion
        (clamp-fl (* 0.06 stealth-cnt) 0.0 0.35))) ; physics: compact 1-2 base defense shares 1-2 detectors

  (clamp-fl (+ spatial-prongs exposed-outer-bases stealth-spread) 1.0 5.0)) ; physics: continuous [1.0..5.0] active fronts

(define (compute-mobile-detector-role-cap input cloak-risk [enemy-dist-opt #f])
  (define race (macro-step-input-race input))
  (define rdy (macro-step-input-ready-bldg-counts input))
  (define fp (macro-step-input-perception input))
  (define enemy-dist (or enemy-dist-opt (build-believed-enemy-distribution input)))
  (define r-bases
    (max 1
         (case race
           [(Zerg)    (count-equivalent-structures rdy 'hatchery)]
           [(Protoss) (count-equivalent-structures rdy 'nexus)]
           [else      (count-equivalent-structures rdy 'command-center)])))
  (define (stealth-u-cnt . syms)
    (max (for/fold ([c 0.0]) ([s (in-list syms)]) (+ c (ht-fl enemy-dist s 0.0)))
         (if (frame-perception? fp)
             (exact->inexact (for/sum ([s (in-list syms)]) (fp-enemy-count fp s)))
             0.0)))
  (define mobile-cloak-stealth-val
    (+ (* 275.0 (stealth-u-cnt 'ghost)) ; physics: 150M+125G Ghost stealth/nuke value
       (* 250.0 (stealth-u-cnt 'banshee)) ; physics: 150M+100G Banshee cloak value
       (* 250.0 (stealth-u-cnt 'dark-templar)) ; physics: 125M+125G Dark Templar cloak value
       (* 300.0 (stealth-u-cnt 'lurker 'lurker-mp 'lurker-burrowed 'lurker-mp-burrowed)))) ; physics: 150M+150G Lurker burrow value
  (define mine-stealth-val
    (* 100.0 (stealth-u-cnt 'widow-mine 'widow-mine-burrowed))) ; physics: 75M+25G stationary ambush Widow Mine value
  (define stealth-val (+ mobile-cloak-stealth-val mine-stealth-val))
  (define owm-det (macro-step-input-owm input))
  (define sum-det (resolve-owm-summary owm-det))
  (define eb-det (if sum-det (opponent-world-summary-known-bldg-counts sum-det) (hasheq)))
  (define ghost-cnt-det (stealth-u-cnt 'ghost))
  (define dt-cnt-det (stealth-u-cnt 'dark-templar))
  (define banshee-cnt-det (stealth-u-cnt 'banshee))
  (define ghost-acad-det?
    (> (max (ht-int eb-det 'ghost-academy 0)
            (if (frame-perception? fp) (fp-enemy-count fp 'ghost-academy) 0))
       0))
  (define protoss-heavy-mobile-cloak-3b?
    (and (eq? race 'Protoss)
         (>= r-bases 3) ; pro-data: W62-P1-4A >= 3 bases needs 1 army + 2 outer-base Observers vs mobile cloak (#5187477)
         (or (>= ghost-cnt-det 3.0) ; physics: >= 3 Ghosts threatens multi-base cloak snipes
             (and ghost-acad-det? (>= ghost-cnt-det 1.0)) ; physics: GhostAcademy + Ghosts confirms cloaked Ghost raids
             (>= (+ dt-cnt-det banshee-cnt-det) 2.0)))) ; physics: >= 2 DTs/Banshees threatens multi-base mineral lines
  (define det-active-cloak?
    (or (>= cloak-risk 0.90) (>= stealth-val 400.0) protoss-heavy-mobile-cloak-3b?)) ; physics: >= 0.90 cloak posterior or >= 400 stealth/burrow value
  (define workers-det-cap
    (+ (macro-step-input-mineral-harvesters input)
       (macro-step-input-gas-harvesters input)))
  (define active-bases-det
    (min (exact->inexact r-bases)
         (max 1.0 (/ (exact->inexact (max workers-det-cap 12))
                     (exact->inexact SC2-IDEAL-WORKERS-PER-MINERAL-LINE))))) ; physics: active mineral-saturated base equivalents
  (define frontier-det-scale
    (sqrt (if (eq? race 'Zerg)
              (exact->inexact r-bases) ; physics: 0-slot Overlord-morph Overseers scale by sqrt(r_bases)
              active-bases-det))) ; physics: W54-P0-4A sub-linear 2D active-frontier Observer/Raven scaling (no linear r_bases leak!)
  (define heavy-stealth-ratio
    (/ stealth-val (+ stealth-val 1200.0))) ; physics: smooth Michaelis-Menten stealth density saturation [0..1)
  (cond
    [(not det-active-cloak?) 2.0] ; physics: main + flank non-stealth vision roles saturate at 2.0 detectors
    [(and (eq? race 'Protoss) (< mobile-cloak-stealth-val 100.0))
     2.0] ; physics: W57-P1-4 stationary Widow-Mine-only / light-stealth Terran (0 Ghosts/Banshees/DTs/Lurkers) saturates at <= 2 live Observers (#5185275)
    [(eq? race 'Zerg)
     (max 2.0
          (+ 1.40
             (* 1.00 frontier-det-scale heavy-stealth-ratio)
             (* 4.40 (sqr heavy-stealth-ratio))))] ; physics: sub-linear frontier + quadratic mass-stealth Overseer scaling
    [else
     (max (if protoss-heavy-mobile-cloak-3b? 3.0 2.0) ; physics: W62-P1-4A maintain >= 3 live Observers (1 army + 2 outer-base) vs heavy mobile cloak on >= 3 bases (#5187477)
          (+ 1.40
             (* 0.65 frontier-det-scale heavy-stealth-ratio)
             (* 5.90 (expt heavy-stealth-ratio 3))))])) ; physics: W54-P0-4A saturates <= 3 Observers at 7-8 Nexuses under moderate stealth, scales up to 5 under mass 4-front stealth

;; Continuous Marginal Net-Value for mobile detectors (`observer`, `overseer`, `raven`) with ZERO integer caps:
;;   NetValue(det | N_det) = exp(-dt_fund / tau_horizon) * V_army+bases * p_cloak_or_fog * exp(-N_det / N_active_fronts)
;;                           - (c_M * lam_M + c_G * lam_G + t_slot * lam_fac)
(define (compute-marginal-detector-net-value input
                                             #:n-det [n-det-opt #f]
                                             #:cloak-risk [cloak-risk-opt #f]
                                             #:comp-mix [comp-mix (hasheq)]
                                             #:enemy-dist [enemy-dist-opt #f]
                                             #:ledger [ledger #f]
                                             #:we-plan [we-plan #f]
                                             #:imminent-home-danger? [imm-danger? #f])
  (define race (macro-step-input-race input))
  (define rdy (macro-step-input-ready-bldg-counts input))
  (define units (macro-step-input-unit-counts input))
  (define fp (macro-step-input-perception input))
  (define det-sym (race-detector-sym race))
  (define dnode (lookup-sc2-tech-node det-sym))
  (cond
    [(not dnode) -1000.0]
    [else
     (define have-det
       (if n-det-opt
           (exact->inexact n-det-opt)
           (exact->inexact (count-equivalent-units units det-sym))))
     (define cloak-risk (or cloak-risk-opt (compute-cloak-threat-posterior input)))
     (define sup-used (exact->inexact (macro-step-input-supply-used input)))
     (define workers-det
       (+ (macro-step-input-mineral-harvesters input)
          (macro-step-input-gas-harvesters input)))
     (define r-bases
       (max 1
            (case race
              [(Zerg)    (count-equivalent-structures rdy 'hatchery)]
              [(Protoss) (count-equivalent-structures rdy 'nexus)]
              [else      (count-equivalent-structures rdy 'command-center)])))
     (define ally-combat-val
       (for/fold ([av 0.0]) ([u (in-list (solver-candidate-unit-syms race))])
         (define canon-u (if (eq? u 'viking-fighter) 'viking u))
         (+ av (* (exact->inexact (count-equivalent-units units u))
                  (exact->inexact (max 25 (sc2-combat-unit-resource-value canon-u)))))))
     (define raw-ab-val (+ ally-combat-val (* 180.0 (exact->inexact r-bases)))) ; physics: standing army + exposed mineral-line value
     (define v-army-bases
       (+ 260.0
          (* 580.0 (/ raw-ab-val (+ raw-ab-val 2100.0))))) ; physics: smooth [260..840] stealth/fog exposure value
     (define det-enemy-dist (or enemy-dist-opt (build-believed-enemy-distribution input)))
     (define det-role-cap
       (compute-mobile-detector-role-cap input cloak-risk det-enemy-dist))
     (define fog-role-unsat
       (max 0.0 (- 1.0 (* 0.50 have-det)))) ; physics: main + flank non-stealth vision roles saturate at 2 detectors
     (define p-fog
       (cond
         [imm-danger? 0.0] ; physics: active rush/raid defense spends gas on fighters unless real cloak risk exists
         [(>= have-det det-role-cap) 0.0] ; physics: fleet detector role slots already saturated
         [(eq? race 'Terran)
          (* 0.25 fog-role-unsat (clamp-fl (/ (- sup-used 70.0) 50.0) 0.0 1.0))] ; physics: Orbital Scans cover routine Terran fog vision
         [else
          (* 0.50 fog-role-unsat (clamp-fl (/ (- sup-used 46.0) 22.0) 0.0 1.0))])) ; physics: >= 68 supply reaches 0.50 vision value up to 2 detectors
     (define eff-cloak-for-det
       (if (>= have-det det-role-cap) ; physics: dynamic base + stealth-density cap saturates mobile detection
           0.0
           (max cloak-risk (if (> det-role-cap 2.0) 0.92 0.0)))) ; physics: confirmed high stealth/burrow density sustains detector ROI
     (define p-cloak-or-fog (max eff-cloak-for-det p-fog))
     (define n-fronts (compute-active-spatial-fronts input #:enemy-dist det-enemy-dist))
     ;; W48-OPEN-2: Smooth Overseer marginal coverage-parity decay by `overseers / max(1.0, active-army-cohorts + enemy-cloak-pressure)`
     (define (det-stealth-cnt . syms)
       (max (for/fold ([c 0.0]) ([s (in-list syms)]) (+ c (ht-fl det-enemy-dist s 0.0)))
            (if (frame-perception? fp)
                (exact->inexact (for/sum ([s (in-list syms)]) (fp-enemy-count fp s)))
                0.0)))
     (define mobile-cloak-val-det
       (+ (* 275.0 (det-stealth-cnt 'ghost)) ; physics: 150M+125G Ghost stealth value
          (* 250.0 (det-stealth-cnt 'banshee)) ; physics: 150M+100G Banshee cloak value
          (* 250.0 (det-stealth-cnt 'dark-templar)) ; physics: 125M+125G Dark Templar cloak value
          (* 300.0 (det-stealth-cnt 'lurker 'lurker-mp 'lurker-burrowed 'lurker-mp-burrowed)))) ; physics: 150M+150G Lurker burrow value
     (define enemy-stealth-val-det
       (+ mobile-cloak-val-det
          (* 100.0 (det-stealth-cnt 'widow-mine 'widow-mine-burrowed)))) ; physics: 75M+25G Widow Mine burrow value
     (define ally-combat-sup-det (max 0.0 (- sup-used (exact->inexact workers-det))))
     (define active-army-cohorts-det (clamp-fl (/ ally-combat-sup-det 36.0) 0.75 2.75)) ; physics: ~1 mobile detection cohort per 36 combat supply
     (define enemy-cloak-pressure-det
       (+ (clamp-fl (/ enemy-stealth-val-det 700.0) 0.0 3.25) ; physics: confirmed lethal stealth/burrow pressure
          (if (and (>= cloak-risk 0.75) (< enemy-stealth-val-det 200.0)) 0.45 0.0))) ; physics: modest unconfirmed/Observer fog vigilance
     (define overseer-cov-ratio
       (/ have-det (max 1.0 (+ active-army-cohorts-det enemy-cloak-pressure-det))))
     (define overseer-parity-decay
       (if (eq? det-sym 'overseer)
           (exp (- (* 3.2 (max 0.0 (- overseer-cov-ratio 0.90))))) ; physics: smooth coverage-parity decay prevents 11-Overseer over-morph
           1.0))
     ;; W51-P1-3 (#5186972) + W57-P1-4 (#5185275): Smooth Observer loss-rate damping when Observers are repeatedly sniped
     (define prod-obs-det
       (if (eq? det-sym 'observer)
           (ht-int (macro-step-input-produced-unit-counts input) 'observer 0)
           0))
     (define lost-obs-det (max 0 (- prod-obs-det (inexact->exact (floor have-det)))))
     (define obs-loss-damp
       (cond
         [(not (eq? det-sym 'observer)) 1.0]
         [(<= lost-obs-det 0) 1.0]
         [(and (< enemy-stealth-val-det 200.0) (< cloak-risk 0.75))
          (/ 1.0 (+ 1.0 (* 0.85 (exact->inexact lost-obs-det))))] ; physics: strong loss-rate damping curbs Observer spam without confirmed cloak
         [(and (>= have-det 1.0) (< mobile-cloak-val-det 100.0))
          (/ 1.0 (+ 1.0 (* 0.55 (exact->inexact lost-obs-det))))] ; physics: W57-P1-4 Widow-Mine-only (0 Ghosts/Banshees/DTs) damps 2nd+ Observer re-buy losses while keeping 1st live Observer
         [(and (>= det-role-cap 3.0) (< have-det 3.0))
          (/ 1.0 (+ 1.0 (* 0.08 (exact->inexact lost-obs-det))))] ; physics: W62-P1-4A rebuild back to 3 active Observers (1 army + 2 outer-base) vs confirmed heavy mobile cloak (#5187477)
         [(>= have-det 1.0)
          (/ 1.0 (+ 1.0 (* 0.28 (exact->inexact lost-obs-det))))] ; physics: preserve 1st Observer under real cloak while damping excess replacements
         [else 1.0]))
     (define eff-n-fronts-det
       (if (and (eq? det-sym 'observer) (>= det-role-cap 3.0) (< have-det 3.0))
           (max n-fronts 3.0) ; physics: W62-P1-4A 1 army + 2 outer-base Observer fronts under heavy mobile cloak (#5187477)
           n-fronts))
     (define delta-phi
       (* v-army-bases p-cloak-or-fog overseer-parity-decay obs-loss-damp (exp (- (/ have-det (max 1.0 eff-n-fronts-det))))))

     (define-values (avail-m avail-g net-m net-g tau-h lam-m lam-g)
       (compute-funding-wait-horizon input #:ledger ledger #:we-plan we-plan))
     (define cm (exact->inexact (sc2-tech-node-min-cost dnode)))
     (define cg (exact->inexact (sc2-tech-node-gas-cost dnode)))
     (define t-slot (tech-node-slot-duration-sec dnode))
     (define dt-fund (funding-wait-sec cm cg avail-m avail-g net-m net-g))
     (define w-fund (funding-discount-weight dt-fund tau-h))

     (define robo-combat-share
       (+ (ht-fl comp-mix 'immortal 0.0)
          (ht-fl comp-mix 'colossus 0.0)
          (ht-fl comp-mix 'disruptor 0.0)))
     (define sp-combat-share
       (+ (ht-fl comp-mix 'medivac 0.0)
          (ht-fl comp-mix 'viking-fighter 0.0)
          (ht-fl comp-mix 'liberator 0.0)
          (ht-fl comp-mix 'banshee 0.0)
          (ht-fl comp-mix 'battlecruiser 0.0)))
     (define open-robos
       (if ledger
           (ledger-open-slot-count ledger 'robotics-facility)
           (ht-int rdy 'robotics-facility 0)))
     (define robo-scarcity
       (if (>= open-robos 3) 0.0 (* 0.85 (- 1.0 (/ (exact->inexact open-robos) 3.0))))) ; physics: multiple open Robos lower slot opportunity cost
     (define enemy-mech-siege-cnt
       (+ (ht-fl det-enemy-dist 'cyclone 0.0)
          (ht-fl det-enemy-dist 'siege-tank 0.0)
          (ht-fl det-enemy-dist 'siege-tank-sieged 0.0)))
     (define live-robo-heavy
       (+ (count-equivalent-units units 'immortal)
          (count-equivalent-units units 'colossus)
          (count-equivalent-units units 'disruptor)))
     (define live-robo-combat-sup
       (+ (* 4.0 (exact->inexact (count-equivalent-units units 'immortal))) ; sc2-constant: 4.0 supply per Immortal
          (* 6.0 (exact->inexact (count-equivalent-units units 'colossus))) ; sc2-constant: 6.0 supply per Colossus
          (* 3.0 (exact->inexact (count-equivalent-units units 'disruptor))))) ; sc2-constant: 3.0 supply per Disruptor
     (define est-army-tgt-det
       (max 24.0
            (if (worker-expand-plan? we-plan)
                (max (worker-expand-plan-army-safety-floor we-plan)
                     (+ (worker-expand-plan-ally-army-supply we-plan) 12.0))
                (+ ally-combat-sup-det 12.0)))) ; physics: active army supply horizon for Robo combat demand
     (define target-robo-heavy
       (max 4.0 (* 0.55 enemy-mech-siege-cnt))) ; physics: continuous Immortal/Colossus/Disruptor counter mass vs Cyclones/Siege Tanks
     (define target-robo-combat-sup
       (max (if (>= enemy-mech-siege-cnt 4.0) (* 4.0 target-robo-heavy) 0.0)
            (* robo-combat-share est-army-tgt-det)))
     (define robo-heavy-deficit-ratio
       (clamp-fl (/ (max 0.0 (- target-robo-combat-sup live-robo-combat-sup))
                    (max 8.0 target-robo-combat-sup))
                 0.0 1.0))
     (define zero-cloak-threat-det?
       (and (< enemy-stealth-val-det 100.0) ; physics: 0 confirmed stealth/burrow combat units
            (< cloak-risk 0.45))) ; governor-param: < 0.45 cloak posterior marks 0 active cloak threat
     (define observer-robo-opp-surge
       (if (eq? det-sym 'observer)
           (+ (if (and zero-cloak-threat-det?
                       (>= have-det 1.0) ; physics: 1 Observer covers recon when enemy has 0 cloak threats
                       (> robo-heavy-deficit-ratio 0.20)
                       (<= open-robos 2))
                  (* 18.0 robo-heavy-deficit-ratio (max 1.0 have-det)) ; physics: Robo slot displacement cost vs needed Immortals/Colossi/Disruptors
                  0.0)
              (if (and (or zero-cloak-threat-det? (< mobile-cloak-val-det 100.0)) (>= have-det 2.0))
                  (+ 24.0 (* 16.0 (- have-det 1.0))) ; physics: W57-P1-4 >= 2 Observers with 0 Ghosts/Banshees/DTs/Lurkers saturates mine/recon detection (#5185275)
                  0.0)
              (if (and (>= have-det 2.0) ; physics: >= 2 live Observers cover main+flank before #3+ competes with Robo combat units
                       (> robo-heavy-deficit-ratio 0.25) ; physics: active Immortal/Colossus/Disruptor deficit raises Robo shadow price
                       (<= open-robos 2)) ; physics: <= 2 open Robos cannot spare slots ahead of core Robo combat units
                  (* 28.0
                     robo-heavy-deficit-ratio
                     (+ 1.0 (* 0.50 (max 0.0 (- have-det 2.0))))
                     (max (if (< enemy-stealth-val-det 400.0) 1.5 1.0)
                          (clamp-fl (/ enemy-mech-siege-cnt 4.0) 1.0 3.0))) ; physics: universal Robo combat displacement shadow price/sec
                  0.0))
           0.0))
     (define lam-fac
       (case det-sym
         [(overseer) 1.75] ; physics: Overlord morph uses zero production structure slots
         [(observer) (+ 2.55 (* 1.90 robo-combat-share) robo-scarcity observer-robo-opp-surge)] ; physics: Robo combat displacement cost/sec
         [else       (+ 3.10 (* 2.20 sp-combat-share))])) ; physics: Starport-TechLab displacement cost/sec
     (define opp-cost (+ (* cm lam-m) (* cg lam-g) (* t-slot lam-fac)))
     (- (* w-fund delta-phi) opp-cost)]))

(define (weapon-scaling-upgrade? up)
  (not (not (memq up '(protoss-ground-weapons-1 protoss-ground-weapons-2 protoss-ground-weapons-3
                       protoss-air-weapons-1 protoss-air-weapons-2 protoss-air-weapons-3
                       terran-infantry-weapons-1 terran-infantry-weapons-2 terran-infantry-weapons-3
                       terran-vehicle-weapons-1 terran-vehicle-weapons-2 terran-vehicle-weapons-3
                       terran-ship-weapons-1 terran-ship-weapons-2 terran-ship-weapons-3
                       zerg-melee-weapons-1 zerg-melee-weapons-2 zerg-melee-weapons-3
                       zerg-missile-weapons-1 zerg-missile-weapons-2 zerg-missile-weapons-3
                       zerg-flyer-weapons-1 zerg-flyer-weapons-2 zerg-flyer-weapons-3)))))

(define (upgrade-relative-combat-gain up unit-sym)
  (case up
    [(stimpack)
     (if (memq unit-sym '(marine marauder)) 0.48 0.0)] ; physics: +50% attack & move speed force multiplier
    [(combat-shield)
     (if (eq? unit-sym 'marine) 0.32 0.0)] ; physics: 45->55 HP (+28.6% post-Stim EHP + Baneling splash survival)
    [(concussive-shells)
     (if (eq? unit-sym 'marauder) 0.22 0.0)] ; physics: 50% slow kiting retention
    [(warp-gate-research)
     (if (memq unit-sym '(zealot stalker adept high-templar dark-templar)) 0.32 0.0)] ; physics: frontline warp-in + shorter cycle
    [(charge)
     (if (eq? unit-sym 'zealot) 0.38 0.0)] ; physics: 2.25->4.13 speed + 8 impact damage
    [(blink)
     (if (eq? unit-sym 'stalker) 0.30 0.0)] ; physics: 8t teleport focus/shield-regen micro
    [(extended-thermal-lance)
     (if (eq? unit-sym 'colossus) 0.34 0.0)] ; physics: 7->9 range (+28.6% splash reach)
    [(psi-storm)
     (if (eq? unit-sym 'high-templar) 0.55 0.0)] ; physics: unlocks 80-damage AoE Psi Storm
    [(metabolic-boost)
     (if (eq? unit-sym 'zergling) 0.40 0.0)] ; physics: +60% surround speed
    [(centrifical-hooks)
     (if (eq? unit-sym 'baneling) 0.32 0.0)] ; physics: +22% speed + +5 HP
    [(glial-reconstitution)
     (if (eq? unit-sym 'roach) 0.26 0.0)] ; physics: 3.15->4.20 Roach speed
    [(grooved-spines muscular-augments)
     (if (eq? unit-sym 'hydralisk) 0.22 0.0)] ; physics: +1 range / +25% speed
    [(adaptive-talons seismic-spines)
     (if (eq? unit-sym 'lurker) 0.30 0.0)] ; physics: rapid burrow / 8->10 spine range
    [(neural-parasite)
     (if (eq? unit-sym 'infestor) 0.42 0.0)] ; physics: Neural Parasite hijacks high-value capital/massive units
    [(chitinous-plating anabolic-synthesis)
     (if (eq? unit-sym 'ultralisk) 0.28 0.0)] ; physics: +2 armor / +20% speed
    [(infernal-pre-igniter)
     (if (memq unit-sym '(hellion hellbat)) 0.24 0.0)] ; physics: +5/+12 Light splash bonus
    [(drilling-claws)
     (if (eq? unit-sym 'widow-mine) 0.24 0.0)] ; physics: fast burrow + cloak retention
    [(banshee-cloak hyperflight-rotors)
     (if (eq? unit-sym 'banshee) 0.24 0.0)] ; physics: cloak survivability / speed
    [(advanced-ballistics)
     (if (eq? unit-sym 'liberator) 0.24 0.0)] ; physics: +3 Defender Mode siege range
    [(weapon-refit)
     (if (eq? unit-sym 'battlecruiser) 0.24 0.0)] ; physics: 240-damage Yamato Cannon unlock
    [(resonating-glaives)
     (if (eq? unit-sym 'adept) 0.24 0.0)] ; physics: +45% attack speed
    [(flux-vanes)
     (if (eq? unit-sym 'void-ray) 0.22 0.0)] ; physics: Void Ray speed boost
    [(anion-pulse-crystals)
     (if (eq? unit-sym 'phoenix) 0.24 0.0)] ; physics: +2 Phoenix air kiting range
    [(zergling-attackspeed)
     (if (eq? unit-sym 'zergling) 0.28 0.0)] ; physics: +40% Adrenal Glands DPS
    [else
     (if (memq up (hash-ref UNIT-MATCHING-UPGRADES unit-sym '()))
         (if (weapon-scaling-upgrade? up)
             (if (memq unit-sym '(marine zergling zealot hydralisk mutalisk carrier))
                 0.21 ; physics: high attack-rate weapons shift shots-to-kill breakpoints across all engaged units
                 0.15) ; physics: baseline offensive focus-fire DPS weapon scaling per tier
             (if (memq unit-sym '(marine zergling zealot hydralisk mutalisk carrier))
                 0.17 ; physics: high attack-rate armor mitigates frontline hits (0 vs spells)
                 0.12)) ; physics: baseline armor/shield mitigation per tier
         0.0)]))

;; W58-P0-3C(iv) (#5185242): Require >= 1 live or in-progress Battlecruiser before researching Yamato (weapon-refit).
(define (has-live-or-building-battlecruiser? input units [ledger #f])
  (define etas (macro-step-input-in-progress-etas-sec input))
  (or (> (count-equivalent-units units 'battlecruiser) 0)
      (and (hash? etas)
           (let ([v (hash-ref etas 'battlecruiser #f)])
             (and (real? v) (> v 0.0))))
      (and ledger
           (for/or ([rq (in-list (ledger-committed-requests ledger))])
             (eq? (ledger-request-id rq) 'battlecruiser)))))

;; W58-P0-3C(v) (#5187318): Live Zerg Missile (Roach/Ravager/Hydralisk/Lurker) vs Melee (Zergling/Baneling/Ultralisk) supply.
(define (zerg-live-missile-vs-melee-supply units)
  (define missile-sup
    (+ (* 2.0 (exact->inexact (count-equivalent-units units 'roach)))     ; sc2-constant: 2.0 supply per Roach
       (* 3.0 (exact->inexact (count-equivalent-units units 'ravager)))   ; sc2-constant: 3.0 supply per Ravager
       (* 2.0 (exact->inexact (count-equivalent-units units 'hydralisk))) ; sc2-constant: 2.0 supply per Hydralisk
       (* 3.0 (exact->inexact (count-equivalent-units units 'lurker)))))  ; sc2-constant: 3.0 supply per Lurker
  (define melee-sup
    (+ (* 0.5 (exact->inexact (count-equivalent-units units 'zergling)))  ; sc2-constant: 0.5 supply per Zergling
       (* 0.5 (exact->inexact (count-equivalent-units units 'baneling)))  ; sc2-constant: 0.5 supply per Baneling
       (* 6.0 (exact->inexact (count-equivalent-units units 'ultralisk))))) ; sc2-constant: 6.0 supply per Ultralisk
  (values missile-sup melee-sup))

;; W60-P0-2C (#5187484/#5188705/#5188706): Prevent < 7:00 opening defensive Zerglings from latching
;; Roach/Ravager/Hydra armies onto Melee +1 -> +2 while keeping pure Ling/Bane/Ultra comps on Melee.
(define (zerg-missile-track-preferred? input comp-mix)
  (if (not (eq? (macro-step-input-race input) 'Zerg))
      #f
      (let* ([rdy (macro-step-input-ready-bldg-counts input)]
             [units (macro-step-input-unit-counts input)]
             [pu (or (macro-step-input-produced-unit-counts input) (hasheq))]
             [frame (macro-step-input-frame input)]
             [z-mis-sh (+ (ht-fl comp-mix 'roach 0.0)
                          (ht-fl comp-mix 'ravager 0.0)
                          (ht-fl comp-mix 'hydralisk 0.0)
                          (ht-fl comp-mix 'lurker 0.0))]
             [z-mis-tech? (> (+ (count-equivalent-structures rdy 'roach-warren)
                                (count-equivalent-structures rdy 'hydralisk-den))
                             0)]
             [z-prod-mis (+ (max (count-equivalent-units units 'roach) (ht-int pu 'roach 0))
                            (max (count-equivalent-units units 'ravager) (ht-int pu 'ravager 0))
                            (max (count-equivalent-units units 'hydralisk) (ht-int pu 'hydralisk 0))
                            (max (count-equivalent-units units 'lurker) (ht-int pu 'lurker 0)))]
             [bane-ultra-sup (+ (* 0.5 (exact->inexact (count-equivalent-units units 'baneling))) ; sc2-constant: 0.5 supply per Baneling
                                (* 6.0 (exact->inexact (count-equivalent-units units 'ultralisk))))]) ; sc2-constant: 6.0 supply per Ultralisk
        (define-values (live-mis live-mel) (zerg-live-missile-vs-melee-supply units))
        (define melee-core-committed?
          (or (>= bane-ultra-sup 4.0) ; physics: >= 8 Banelings or >= 1 Ultralisk confirms committed Melee core
              (and (> (count-equivalent-structures rdy 'baneling-nest) 0)
                   (>= (ht-fl comp-mix 'baneling 0.0) 0.15)) ; pro-data: ready BanelingNest + >= 15% Baneling share commits to Melee
              (and (>= frame 9408) ; pro-data: >= 7:00 (9408f @ 22.4fps) past early opening-Ling defense window
                   (> live-mel (* 1.5 (max 4.0 live-mis))) ; physics: live Melee supply strictly dominates Missile by > 1.5x
                   (< z-mis-sh 0.55)))) ; physics: non-Missile-dominant target comp
        (or (> live-mis live-mel) ; physics: W58-P0-3C(v) live Missile supply strictly exceeds live Melee supply
            (and z-mis-tech?
                 (not melee-core-committed?)
                 (or (>= z-mis-sh 0.40) ; pro-data: W60-P0-2C >= 40% Missile target share with ready Warren/HydraDen
                     (>= z-prod-mis 4)) ; physics: >= 4 produced Roaches/Ravagers/Hydras/Lurkers commits to Missile track
                 (or (< frame 9408) ; pro-data: < 7:00 opening defensive Zerglings never latch Melee +1/+2
                     (>= z-mis-sh 0.40)
                     (>= live-mis (* 0.50 live-mel))))))))

;; Affected-Mass Upgrade ROI (`#5174561` continuous upgrade valuation without magic % cutoffs):
;;   Delta_Phi(u) = (sum_{v in live_army + pipeline_flow} V_v * rel_combat_gain(u, v))
;;                  * exp(-dt_fund(u) / tau_horizon) - (c_M * lam_M + c_G * lam_G)
(define (score-candidate-upgrades input comp-mix
                                  #:ledger [ledger #f]
                                  #:we-plan [we-plan #f]
                                  #:enemy-dist [enemy-dist #f]
                                  #:m-rate-sec [m-rate-sec 10.0]
                                  #:g-rate-sec [g-rate-sec 3.0])
  (define race (macro-step-input-race input))
  (define rdy (macro-step-input-ready-bldg-counts input))
  (define units (macro-step-input-unit-counts input))
  (define r-upgs (macro-step-input-researched-upgrades input))
  (define p-upgs (macro-step-input-pending-upgrades input))
  (define workers
    (+ (macro-step-input-mineral-harvesters input)
       (macro-step-input-gas-harvesters input)))
  (define enemy-dist-upg
    (if (hash? enemy-dist) enemy-dist (build-believed-enemy-distribution input)))
  (define enemy-gnd-army-val-upg
    (for/fold ([gv 0.0]) ([(e cnt) (in-hash enemy-dist-upg)])
      (if (and (> cnt 0.0)
               (not (or (unit-stat-bool e 'flying?) (sc2-unit-is-flying-sym? e)))
               (not (hash-ref WEAPONLESS-SUPPORT-FLYER-SYMS e #f)))
          (+ gv (* cnt (exact->inexact (max 25 (enemy-combat-unit-value e)))))
          gv)))
  (define enemy-terran-bio-sup-upg
    (if (eq? (macro-step-input-enemy-race input) 'Terran)
        (+ (* 1.0 (ht-fl enemy-dist-upg 'marine 0.0)) ; sc2-constant: 1.0 supply per Marine
           (* 2.0 (ht-fl enemy-dist-upg 'marauder 0.0))) ; sc2-constant: 2.0 supply per Marauder
        0.0))
  (define-values (avail-m avail-g net-m net-g tau-h lam-m lam-g)
    (compute-funding-wait-horizon input
                                  #:ledger ledger
                                  #:we-plan we-plan
                                  #:m-rate-sec m-rate-sec
                                  #:g-rate-sec g-rate-sec))
  (define eff-m-in (if ledger (resource-ledger-m-rate-sec ledger) m-rate-sec))
  (define eff-g-in (if ledger (resource-ledger-g-rate-sec ledger) g-rate-sec))
  (define flow-window-val
    (clamp-fl (* 0.65 60.0 (+ eff-m-in (* 1.5 eff-g-in))) 250.0 2400.0)) ; physics: 60s permanent upgrade combat flow horizon

  (define unit-syms (solver-candidate-unit-syms race))
  (define w-ht-upg (ht-fl comp-mix 'high-templar 0.0))
  (define w-archon-upg (ht-fl comp-mix 'archon 0.0))
  (define live-hts-upg (count-equivalent-units units 'high-templar))
  (define live-archons-upg (count-equivalent-units units 'archon))
  (define live-ht-archon-val
    (+ (* 200.0 (exact->inexact live-hts-upg)) ; physics: 50M/150G High Templar resource value
       (* 400.0 (exact->inexact live-archons-upg)))) ; physics: 100M/300G Archon resource value
  (define ta-ready-upg? (> (count-equivalent-structures rdy 'templar-archive) 0))
  ;; W55-P0-1A (#5185902/#5186458): Break 5-minute TemplarArchive -> PsiStormTech circular deadlock!
  ;; Score Psi Storm unconditionally as soon as TemplarArchive is READY against any non-empty ground army
  ;; with zero dependence on already owning High Templars or Archons.
  (define ta-ready-gnd-storm-upg?
    (and (eq? race 'Protoss)
         ta-ready-upg?
         (not (memq 'psi-storm r-upgs))
         (not (memq 'psistorm-tech r-upgs))
         (not (memq 'psi-storm p-upgs))
         (not (memq 'psistorm-tech p-upgs))
         (or (> enemy-gnd-army-val-upg 0.0) ; physics: non-empty ground/Bio/Hydra/Roach/Gateway army unlocks Storm immediately
             (>= (+ w-ht-upg w-archon-upg) 0.10)
             (>= (+ live-hts-upg live-archons-upg) 1))))
  (define bn-lair-ready-upg?
    (and (> (count-equivalent-structures rdy 'baneling-nest) 0)
         (> (count-equivalent-structures rdy 'lair) 0)))
  (define live-banes-upg (count-equivalent-units units 'baneling))
  (define w-bane-upg (ht-fl comp-mix 'baneling 0.0))
  (define affected-mass-ht
    (for/hasheq ([v (in-list unit-syms)])
      (define canon-v (if (eq? v 'viking-fighter) 'viking v))
      (define live-cnt (count-equivalent-units units v))
      (define u-val (exact->inexact (max 50 (sc2-combat-unit-resource-value canon-v))))
      (define live-val (* (exact->inexact live-cnt) u-val))
      (define w-v (ht-fl comp-mix v 0.0))
      (define flow-active?
        (or (>= live-cnt 1)
            (tech-prereqs-ready? v rdy units r-upgs)
            (>= workers 36))) ; pro-data: >= 36w 2-3 base economy credits incoming tech-switch flow (e.g. Stargate -> Tempest)
      (define flow-val (if flow-active? (* 0.50 w-v flow-window-val) 0.0))
      (define base-mass (+ live-val flow-val))
      (define eff-mass
        (cond
          [(and (eq? v 'high-templar)
                ta-ready-gnd-storm-upg?)
           (max base-mass
                (* 0.65 (+ live-ht-archon-val
                           (* (max 0.18 (+ w-ht-upg w-archon-upg)) flow-window-val))))] ; physics: W55-P0-1A ready TemplarArchive credits incoming Storm HT wave
          [(and (eq? v 'baneling)
                bn-lair-ready-upg?
                (or (>= live-banes-upg 4) (>= w-bane-upg 0.08)))
           (max base-mass
                (+ live-val (* (max 0.18 w-bane-upg) flow-window-val)))] ; physics: continuous Baneling wave flow once Nest + Lair ready
          [else base-mass]))
      (values v eff-mass)))

  (define pu-upg (macro-step-input-produced-unit-counts input))
  (define-values (cum-ling-sup-upg tot-cum-sup-upg live-ling-sup-upg tot-live-sup-upg)
    (if (eq? race 'Zerg)
        (for/fold ([cls 0.0] [tcs 0.0] [lls 0.0] [tls 0.0]) ([v (in-list unit-syms)])
          (define-values (_um _ug us) (unit-cumulative-cost-supply v))
          (define eff-us (max 0.5 us))
          (define l-cnt (count-equivalent-units units v))
          (define c-cnt
            (if (eq? v 'zergling)
                (max l-cnt (- (ht-int pu-upg 'zergling 0) (ht-int pu-upg 'baneling 0)))
                (max l-cnt (ht-int pu-upg v 0))))
          (define l-sup (* eff-us (exact->inexact l-cnt)))
          (define c-sup (* eff-us (exact->inexact c-cnt)))
          (values (if (eq? v 'zergling) (+ cls c-sup) cls)
                  (+ tcs c-sup)
                  (if (eq? v 'zergling) (+ lls l-sup) lls)
                  (+ tls l-sup)))
        (values 0.0 0.0 0.0 0.0)))
  (define cum-zergling-share-upg
    (max (ht-fl comp-mix 'zergling 0.0)
         (if (>= tot-cum-sup-upg 8.0) (/ cum-ling-sup-upg tot-cum-sup-upg) 0.0)
         (if (>= tot-live-sup-upg 8.0) (/ live-ling-sup-upg tot-live-sup-upg) 0.0)))
  (define-values (z-live-missile-sup-upg z-live-melee-sup-upg)
    (if (eq? race 'Zerg)
        (zerg-live-missile-vs-melee-supply units)
        (values 0.0 0.0)))
  ;; W58-P0-3C(v) + W60-P0-2C (#5187318/#5187484): Select Zerg Missile upgrades ahead of Melee
  ;; whenever live Missile supply exceeds Melee OR ready RoachWarren/HydraDen + (>= 40% Missile share
  ;; or >= 4 produced Roaches/Ravagers/Hydras) prevents < 7:00 opening Lings from latching Melee +1/+2!
  (define z-missile-dominant-live-upg?
    (zerg-missile-track-preferred? input comp-mix))
  (define affected-mass-ht2
    (if (and (eq? race 'Zerg)
             (not z-missile-dominant-live-upg?)
             (> cum-zergling-share-upg 0.25))
        (hash-set affected-mass-ht 'zergling
                  (max (ht-fl affected-mass-ht 'zergling 0.0)
                       (* cum-zergling-share-upg flow-window-val)))
        affected-mass-ht))
  (define z-melee-mass
    (+ (ht-fl affected-mass-ht2 'zergling 0.0) (ht-fl affected-mass-ht2 'baneling 0.0)
       (ht-fl affected-mass-ht2 'ultralisk 0.0) (ht-fl affected-mass-ht2 'brood-lord 0.0)))
  (define z-missile-mass
    (+ (ht-fl affected-mass-ht2 'roach 0.0) (ht-fl affected-mass-ht2 'ravager 0.0)
       (ht-fl affected-mass-ht2 'hydralisk 0.0) (ht-fl affected-mass-ht2 'lurker 0.0)))
  (define z-flyer-sh-upg
    (+ (ht-fl comp-mix 'mutalisk 0.0) (ht-fl comp-mix 'corruptor 0.0) (ht-fl comp-mix 'brood-lord 0.0)))
  (define z-missile-comp-sh-upg
    (+ (ht-fl comp-mix 'roach 0.0) (ht-fl comp-mix 'ravager 0.0)
       (ht-fl comp-mix 'hydralisk 0.0) (ht-fl comp-mix 'lurker 0.0)))
  (define z-use-melee-track?
    (cond
      [z-missile-dominant-live-upg? #f] ; physics: W58-P0-3C(v) live Missile supply > Melee supply strictly selects Missile track
      [(and (or (memq 'zerg-melee-weapons-1 r-upgs) (memq 'zerg-melee-weapons-1 p-upgs))
            (not (memq 'zerg-missile-weapons-1 r-upgs))) #t]
      [(and (or (memq 'zerg-missile-weapons-1 r-upgs) (memq 'zerg-missile-weapons-1 p-upgs))
            (not (memq 'zerg-melee-weapons-1 r-upgs))) #f]
      [(and (> cum-zergling-share-upg 0.25)
            (or (>= cum-zergling-share-upg 0.35)
                (> cum-zergling-share-upg z-missile-comp-sh-upg))) #t] ; governor-param: > 0.25 cumulative Zergling share selects Melee +1 when Missile does not exceed Melee
      [else (>= z-melee-mass z-missile-mass)]))
  (define p-air-sh-upg
    (+ (ht-fl comp-mix 'tempest 0.0) (ht-fl comp-mix 'carrier 0.0)
       (ht-fl comp-mix 'void-ray 0.0) (ht-fl comp-mix 'phoenix 0.0) (ht-fl comp-mix 'oracle 0.0)))
  (define t-live-bio-sup-upg
    (if (eq? race 'Terran)
        (+ (exact->inexact (count-equivalent-units units 'marine))
           (* 2.0 (exact->inexact (count-equivalent-units units 'marauder)))
           (* 2.0 (exact->inexact (count-equivalent-units units 'ghost))))
        0.0))
  (define t-tot-live-sup-upg
    (if (eq? race 'Terran)
        (for/fold ([ts 0.0]) ([v (in-list unit-syms)])
          (define-values (_um _ug us)
            (unit-cumulative-cost-supply (if (eq? v 'viking-fighter) 'viking v)))
          (+ ts (* (max 0.5 us) (exact->inexact (count-equivalent-units units v)))))
        0.0))
  (define t-bio-sh-upg
    (max (+ (ht-fl comp-mix 'marine 0.0) (ht-fl comp-mix 'marauder 0.0) (ht-fl comp-mix 'ghost 0.0))
         (if (>= t-tot-live-sup-upg 6.0) (/ t-live-bio-sup-upg t-tot-live-sup-upg) 0.0))) ; physics: credit standing Bio fleet even during Tank/Viking shifts
  (define primary-paired-track-set
    (case race
      [(Zerg)
       (define z-flyer-cnt-upg
         (+ (count-equivalent-units units 'mutalisk)
            (count-equivalent-units units 'corruptor)
            (count-equivalent-units units 'brood-lord)))
       (define z-spire-ready-upg?
         (> (+ (count-equivalent-structures rdy 'spire)
               (count-equivalent-structures rdy 'greater-spire))
            0))
       (define z-allow-secondary-melee1?
         (and (not z-missile-dominant-live-upg?) ; physics: W58-P0-3C(v) never sneak +1 Melee ahead of Missile when Missile supply > Melee
              (> cum-zergling-share-upg 0.25) ; governor-param: > 0.25 cumulative Zergling share unlocks +1 Melee
              (or (not (or (memq 'zerg-missile-weapons-1 r-upgs)
                           (memq 'zerg-missile-weapons-1 p-upgs)))
                  (or (memq 'zerg-ground-armor-2 r-upgs)
                      (memq 'zerg-ground-armor-2 p-upgs))))) ; physics: pair active Missile +2 & Ground Armor +2 before adding 2nd weapon track
       (define z-hive-ready-upg? (> (count-equivalent-structures rdy 'hive) 0))
       (define z-ground-tracks
         (remove-duplicates
          (append (if z-allow-secondary-melee1? '(zerg-melee-weapons-1) '())
                  (if z-use-melee-track?
                      '(zerg-melee-weapons-1 zerg-melee-weapons-2 zerg-melee-weapons-3)
                      '(zerg-missile-weapons-1 zerg-missile-weapons-2 zerg-missile-weapons-3))
                  ;; W55-P0-1C (#5186613): Keep completed +2 Melee/Missile tracks chaining continuously into +3 on Hive!
                  (if (and z-hive-ready-upg? (memq 'zerg-melee-weapons-2 r-upgs)) '(zerg-melee-weapons-3) '())
                  (if (and z-hive-ready-upg? (memq 'zerg-missile-weapons-2 r-upgs)) '(zerg-missile-weapons-3) '())
                  '(zerg-ground-armor-1 zerg-ground-armor-2 zerg-ground-armor-3))))
       (define z-flyer-tracks
         '(zerg-flyer-weapons-1 zerg-flyer-weapons-2 zerg-flyer-weapons-3
           zerg-flyer-armor-1 zerg-flyer-armor-2 zerg-flyer-armor-3))
       (cond
         [(>= z-flyer-sh-upg 0.70) ; physics: >= 70% pure flyer comp focuses Spire Flyer +1/+2/+3
          z-flyer-tracks]
         [(or (>= z-flyer-sh-upg 0.45)
              (and z-spire-ready-upg?
                   (>= z-flyer-cnt-upg 6))) ; physics: >= 6 active flyers justifies parallel Spire Flyer +1/+2/+3
          (append z-ground-tracks z-flyer-tracks)]
         [else z-ground-tracks])]
      [(Protoss)
       (define e-bc-upg-track (confirmed-enemy-bc-count input (hasheq)))
       (append (if (or (>= p-air-sh-upg 0.20) (>= e-bc-upg-track 1.0) (memq 'protoss-air-weapons-1 r-upgs)) ; pro-data: >= 20% Stargate share or confirmed BC unlocks Air +1/+2/+3
                   '(protoss-air-weapons-1 protoss-air-weapons-2 protoss-air-weapons-3
                     protoss-air-armor-1 protoss-air-armor-2 protoss-air-armor-3)
                   '())
               (if (< p-air-sh-upg 0.65)
                   '(protoss-ground-weapons-1 protoss-ground-weapons-2 protoss-ground-weapons-3
                     protoss-ground-armor-1 protoss-ground-armor-2 protoss-ground-armor-3)
                   '()))]
      [else
       (append (if (>= t-bio-sh-upg 0.25)
                   '(terran-infantry-weapons-1 terran-infantry-weapons-2 terran-infantry-weapons-3
                     terran-infantry-armor-1 terran-infantry-armor-2 terran-infantry-armor-3)
                   '())
               '(terran-vehicle-weapons-1 terran-vehicle-weapons-2 terran-vehicle-weapons-3
                 terran-ship-weapons-1 terran-ship-weapons-2 terran-ship-weapons-3
                 terran-vehicle-and-ship-plating-1 terran-vehicle-and-ship-plating-2 terran-vehicle-and-ship-plating-3))]))
  (define roach-mainline-upg?
    (or (>= (ht-fl comp-mix 'roach 0.0) 0.25) ; pro-data: >= 25% Roach share justifies Roach side-upgrades
        (>= (count-equivalent-units units 'roach) 6))) ; physics: >= 6 standing Roaches benefit from speed/claws
  (define neural-high-val-cnt-upg
    (if (eq? race 'Zerg)
        (let* ([owm-u (macro-step-input-owm input)]
               [sum-u (cond [(opponent-world-summary? owm-u) owm-u]
                            [(opponent-world-model? owm-u) (opponent-world-model-last-summary owm-u)]
                            [else #f])]
               [ku-u (if sum-u (opponent-world-summary-known-unit-counts sum-u) (hasheq))]
               [cal-u (owm-calibrated-unit-counts owm-u)]
               [fp-u (macro-step-input-perception input)]
               [hv-syms '(thor thor-ap carrier battlecruiser colossus immortal mothership)])
          (for/sum ([hs (in-list hv-syms)])
            (max (ht-int ku-u hs 0)
                 (if (hash? cal-u) (inexact->exact (floor (ht-fl cal-u hs 0.0))) 0)
                 (if (frame-perception? fp-u) (fp-enemy-count fp-u hs) 0))))
        0))

  (define all-race-upgs
    (remove-duplicates
     (append (case race
               [(Zerg)   '(burrow pneumatized-carapace)]
               [(Terran) '(interference-matrix)]
               [else     '()])
             (apply append
                    (for/list ([v (in-list unit-syms)])
                      (hash-ref UNIT-MATCHING-UPGRADES v '()))))))

  (define e-bc-confirmed-upg (confirmed-enemy-bc-count input (hasheq)))
  (define suppress-flux-vanes-upg?
    (and (eq? race 'Protoss)
         (or (and (eq? (macro-step-input-enemy-race input) 'Protoss)
                  (or (>= (ht-fl enemy-dist-upg 'tempest 0.0) 4.0) ; physics: W58-P0-3C(iii) >= 4 Tempests suppresses Void Ray & Flux Vanes (#5185752)
                      (>= (ht-fl enemy-dist-upg 'stalker 0.0) 12.0))) ; physics: >= 12 Stalkers suppresses Void Ray & Flux Vanes
             (and (eq? (macro-step-input-enemy-race input) 'Terran)
                  (pvt-void-ray-suppressed-by-terran-aa? enemy-dist-upg e-bc-confirmed-upg)))))
  (for/hasheq ([up (in-list all-race-upgs)]
               #:when (let ([prev-up (hash-ref SEQUENTIAL-UPGRADE-PREV up #f)])
                        (and (not (memq up r-upgs))
                             (not (memq up p-upgs))
                             (not (upgrade-superseded-by-higher? up r-upgs p-upgs))
                             (or (not prev-up) (memq prev-up r-upgs)))))
    (define unode (lookup-sc2-tech-node up))
    (if (or (not unode)
            (and (eq? up 'weapon-refit)
                 (not (has-live-or-building-battlecruiser? input units ledger))) ; physics: W58-P0-3C(iv) never research Yamato with 0 live/building BCs (#5185242)
            (and (eq? up 'personal-cloaking)
                 (< (count-equivalent-units units 'ghost) 1)) ; physics: W60-P0-2B train >= 1 live Ghost before sinking 150M/150G into Personal Cloaking
            (and (eq? up 'flux-vanes) suppress-flux-vanes-upg?) ; physics: W58-P0-3C(iii) suppress Void Ray speed upgrade whenever Void Rays are zeroed (#5185752)
            (and (eq? up 'blink)
                 (< e-bc-confirmed-upg 1.0) ; physics: confirmed Battlecruiser unlocks Blink Stalker intercept priority
                 (< (count-equivalent-units units 'stalker) 3) ; physics: < 3 Stalkers has zero Blink fleet ROI
                 (< (ht-fl comp-mix 'stalker 0.0) 0.12)) ; governor-param: < 0.12 Stalker share skips 150G Blink sink
            (and (eq? up 'neural-parasite)
                 (or (< neural-high-val-cnt-upg 1) ; physics: requires >= 1 high-value capital/massive enemy target
                     (and (< (count-equivalent-units units 'infestor) 1)
                          (< (ht-fl comp-mix 'infestor 0.0) 0.04))))) ; governor-param: requires active Infestor or >= 4% mix share
        (values up -1000.0)
        (let* ([prod-banes-upg (ht-int (macro-step-input-produced-unit-counts input) 'baneling 0)]
               [prod-hydras-upg (ht-int (macro-step-input-produced-unit-counts input) 'hydralisk 0)]
               [cap-unlock-gain
                (case up
                  [(warp-gate-research) 180.0] ; physics: intrinsic Warp-Gate reinforce-anywhere mobility value
                  [(stimpack)
                   (if (and (eq? race 'Terran)
                            (> (count-equivalent-structures rdy 'barracks-techlab) 0)
                            (or (>= (+ (count-equivalent-units units 'marine)
                                       (count-equivalent-units units 'marauder))
                                    4) ; physics: >= 4 Bio troopers immediately leverage +50% Stimpack fire & move speed
                                (>= t-bio-sh-upg 0.15))) ; governor-param: >= 15% Bio share unlocks Stimpack on ready BarracksTechLab
                       580.0 ; physics: W60-P0-2A explicit Stimpack cap-unlock fallback on ready BarracksTechLab
                       0.0)]
                  [(combat-shield)
                   (if (and (eq? race 'Terran)
                            (> (count-equivalent-structures rdy 'barracks-techlab) 0)
                            (or (>= (count-equivalent-units units 'marine) 4) ; physics: >= 4 Marines gain +22% EHP (45->55 HP)
                                (>= (ht-fl comp-mix 'marine 0.0) 0.15))) ; governor-param: >= 15% Marine share unlocks Combat Shield
                       540.0 ; physics: W60-P0-2A 45->55 HP Marine survival breakpoint on ready BarracksTechLab (#5188638)
                       0.0)]
                  [(concussive-shells)
                   (if (and (eq? race 'Terran)
                            (> (count-equivalent-structures rdy 'barracks-techlab) 0)
                            (or (>= (count-equivalent-units units 'marauder) 2) ; physics: >= 2 Marauders leverage 50% slow kiting/catch
                                (>= (ht-fl comp-mix 'marauder 0.0) 0.10))) ; governor-param: >= 10% Marauder share unlocks Concussive Shells
                       480.0 ; physics: W60-P0-2A 50% movement slow locks down Stalkers/Zealots/Roaches (#5188638)
                       0.0)]
                  [(charge)
                   (cond
                     [(and (> (count-equivalent-structures rdy 'twilight-council) 0)
                           (eq? (macro-step-input-enemy-race input) 'Protoss)
                           (< (macro-step-input-frame input) 13440) ; pro-data: < 10:00 PvP midgame Charge/Blink timing window
                           (< p-air-sh-upg 0.35) ; physics: ground-dominant PvP unlocks Charge promptly on ready Twilight
                           (or (>= (count-equivalent-units units 'zealot) 2)
                               (>= (ht-fl comp-mix 'zealot 0.0) 0.12)))
                      560.0] ; physics: PvP Chargelots close on Stalker/Immortal lines before Templar tech
                     [(and (> (count-equivalent-structures rdy 'twilight-council) 0)
                           (or (>= (count-equivalent-units units 'zealot) 3)
                               (>= (ht-fl comp-mix 'zealot 0.0) 0.12)
                               (and (eq? (macro-step-input-enemy-race input) 'Terran)
                                    (>= enemy-terran-bio-sup-upg 16.0) ; physics: W55-P0-1B >= 16 Terran Bio supply unlocks Charge promptly on ready Twilight
                                    (< p-air-sh-upg 0.45)) ; physics: ground-focused PvT researches Charge promptly vs Bio
                               (and (eq? (macro-step-input-enemy-race input) 'Zerg)
                                    (>= (macro-step-input-frame input) 6048) ; pro-data: >= 4:30 (6048f) PvZ midgame Charge timing window
                                    (< p-air-sh-upg 0.45)))) ; physics: ground-focused PvZ researches Charge promptly on ready Twilight
                      480.0] ; physics: 2.25->4.13 Charge speed + 8 impact damage unlocks Zealot melee contact
                     [else 0.0])]
                  [(blink)
                   (cond
                     [(and (> (count-equivalent-structures rdy 'twilight-council) 0)
                           (>= e-bc-confirmed-upg 1.0)
                           (or (>= (count-equivalent-units units 'stalker) 2)
                               (>= (ht-fl comp-mix 'stalker 0.0) 0.10)))
                      720.0] ; physics: Blink Stalkers intercept BC Tactical Jump & focus-fire before Jump cools down
                     [(and (> (count-equivalent-structures rdy 'twilight-council) 0)
                           (eq? (macro-step-input-enemy-race input) 'Protoss)
                           (< (macro-step-input-frame input) 13440) ; pro-data: < 10:00 PvP midgame Blink/Charge timing window
                           (< p-air-sh-upg 0.35) ; physics: ground-dominant PvP unlocks Blink immediately on ready Twilight
                           (or (>= (count-equivalent-units units 'stalker) 2)
                               (>= (ht-fl comp-mix 'stalker 0.0) 0.12)))
                      560.0] ; physics: PvP Blink focus-fire & shield-regen retention ahead of Templar tech
                     [(and (> (count-equivalent-structures rdy 'twilight-council) 0)
                           (or (>= (count-equivalent-units units 'stalker) 4)
                               (>= (ht-fl comp-mix 'stalker 0.0) 0.15)))
                      480.0] ; physics: 8t Blink teleport unlocks Stalker focus-fire & shield-regen retention
                     [else 0.0])]
                  [(psi-storm)
                   (if ta-ready-gnd-storm-upg?
                       840.0 ; physics: W55-P0-1A sunk ready TemplarArchive unconditionally unlocks 80-dmg AoE Storm vs any ground army
                       0.0)]
                  [(centrifical-hooks)
                   (if (and bn-lair-ready-upg?
                            (or (>= live-banes-upg 4) ; physics: >= 4 standing Banelings immediately leverage Centrifugal Hooks
                                (>= prod-banes-upg 6) ; physics: >= 6 morphed Banelings confirms continuous Baneling waves
                                (and (>= w-bane-upg 0.08)
                                     (>= workers 50)))) ; pro-data: >= 50w post-3-base Drone ramp pre-researches Hooks
                       540.0 ; physics: +0.92 speed & +5 HP unlocks non-kited volatile splash contact
                       0.0)]
                  [(extended-thermal-lance)
                   (if (and (> (count-equivalent-structures rdy 'robotics-bay) 0)
                            (or (>= (count-equivalent-units units 'colossus) 1)
                                (>= (ht-fl comp-mix 'colossus 0.0) 0.08)))
                       480.0 ; physics: 7->9 range keeps Colossi outside infantry/Hydra focus arc
                       0.0)]
                  [(grooved-spines muscular-augments)
                   (if (and (> (count-equivalent-structures rdy 'hydralisk-den) 0)
                            (or (>= (count-equivalent-units units 'hydralisk) 2) ; physics: W61-P0-2C >= 2 live Hydralisks promote range/speed to T1-core
                                (>= prod-hydras-upg 4) ; physics: >= 4 produced Hydralisks preserves Hydra upgrades through midgame attrition
                                (and (>= (ht-fl comp-mix 'hydralisk 0.0) 0.08) ; governor-param: >= 8% Hydra share pre-researches Hydra upgrades
                                     (>= workers 50)))) ; pro-data: >= 50w post-3-base Drone ramp pre-researches Hydra upgrades before Hydras spawn
                       (if (eq? up 'grooved-spines) 760.0 730.0) ; physics: W61-P0-2C net ROI >= 600 T1-core priority (+1 range 760 > +25% speed 730)
                       0.0)]
                  [(adaptive-talons seismic-spines)
                   (if (and (> (count-equivalent-structures rdy 'lurker-den) 0)
                            (> (count-equivalent-structures rdy 'hive) 0)
                            (or (>= (count-equivalent-units units 'lurker) 2) ; physics: W59-P0-2B >= 2 standing Lurkers unlock Hive Lurker upgrades (#5187910)
                                (>= (ht-fl comp-mix 'lurker 0.0) 0.08))) ; governor-param: >= 8% Lurker mix share unlocks Seismic/Talons
                       (if (eq? up 'seismic-spines) 620.0 560.0) ; physics: 8->10 spine range (620) & 0.7s rapid burrow (560) T1-core priority
                       0.0)]
                  [(glial-reconstitution)
                   (if (and (> (count-equivalent-structures rdy 'roach-warren) 0)
                            (> (count-equivalent-structures rdy 'lair) 0)
                            (or roach-mainline-upg?
                                (>= (owm-inferred-proxy-rush-floor (macro-step-input-owm input)) 0.78))) ; pro-data: >= 25% Roach share or active Reaper/proxy rush
                       360.0 ; physics: 3.15->4.20 Roach speed locks down Reapers and Gateway/Bio pokes
                       0.0)]
                  [(zergling-attackspeed)
                   (if (and (> (count-equivalent-structures rdy 'spawning-pool) 0)
                            (> (count-equivalent-structures rdy 'hive) 0)
                            (or (>= (count-equivalent-units units 'zergling) 6)
                                (>= (ht-fl comp-mix 'zergling 0.0) 0.12)))
                       440.0 ; physics: +40% Adrenal Glands melee DPS spike on Hive completion
                       0.0)]
                  [(pneumatized-carapace)
                   (if (and (eq? race 'Zerg)
                            (> (count-equivalent-structures rdy 'lair) 0)
                            (>= workers 48) ; pro-data: >= 48w on Lair vs P/T unlocks fast Overlord/Overseer vision
                            (memq (macro-step-input-enemy-race input) '(Protoss Terran)))
                       320.0 ; physics: +1.73 Overlord/Overseer speed unlocks mobile detection & scout persistence
                       0.0)]
                  [(burrow)
                   (if (and (eq? race 'Zerg)
                            (> (count-equivalent-structures rdy 'lair) 0)
                            (>= workers 48) ; pro-data: >= 48w on Lair unlocks Burrow stealth/regen
                            (or (>= (count-equivalent-units units 'roach) 6)
                                (>= (count-equivalent-units units 'lurker) 1)
                                (>= (count-equivalent-units units 'infestor) 1)
                                (>= workers 56))) ; pro-data: >= 56w mature Zerg unlocks Burrow base denial & Drone dodge
                       260.0 ; physics: Burrow enables Roach/Infestor stealth & Drone/Ling base denial
                       0.0)]
                  [(neural-parasite)
                   (if (and (eq? race 'Zerg)
                            (> (count-equivalent-structures rdy 'infestation-pit) 0)
                            (>= neural-high-val-cnt-upg 1) ; physics: >= 1 enemy Thor/Carrier/BC/Colossus/Immortal/Mothership
                            (or (>= (count-equivalent-units units 'infestor) 1)
                                (>= (ht-fl comp-mix 'infestor 0.0) 0.04))) ; governor-param: live Infestor or >= 4% Infestor mix share
                       460.0 ; physics: Neural Parasite hijacks 300-600+ resource capital/massive units
                       0.0)]
                  [(interference-matrix)
                   (if (and (eq? race 'Terran)
                            (> (count-equivalent-structures rdy 'starport-techlab) 0)
                            (or (>= (count-equivalent-units units 'raven) 1)
                                (>= (ht-fl comp-mix 'raven 0.0) 0.06)))
                       420.0 ; physics: Interference Matrix disables Battlecruiser/Tank/Colossus weapons & abilities
                       0.0)]
                  [(weapon-refit)
                   (if (and (eq? race 'Terran)
                            (> (count-equivalent-structures rdy 'fusion-core) 0)
                            (has-live-or-building-battlecruiser? input units ledger)) ; physics: W58-P0-3C(iv) strictly require >= 1 live/building BC before Yamato (#5185242)
                       580.0 ; physics: 240-damage Yamato Cannon snipes Tempests/Carriers/Tanks from 10t
                       0.0)]
                  [(terran-vehicle-weapons-1 terran-vehicle-weapons-2 terran-vehicle-weapons-3)
                   (if (and (eq? race 'Terran)
                            (eq? (macro-step-input-enemy-race input) 'Terran)
                            (>= (macro-step-input-frame input) 6720) ; pro-data: >= 5:00 (6720f) TvT Tank-war Vehicle Weapons timing window
                            (> (count-equivalent-structures rdy 'armory) 0)
                            (or (>= (count-equivalent-units units 'siege-tank) 1)
                                (>= (ht-fl comp-mix 'siege-tank 0.0) 0.10)))
                       220.0 ; physics: TvT +1/+2/+3 Vehicle Weapons (+5 vs Armored) shifts Siege Tank shots-to-kill breakpoints
                       0.0)]
                  [(terran-infantry-weapons-1 terran-infantry-armor-1)
                   (if (and (eq? race 'Terran)
                            (eq? (macro-step-input-enemy-race input) 'Terran)
                            (>= (macro-step-input-frame input) 6720) ; pro-data: >= 5:00 (6720f) TvT Bio +1/+1 schedule window
                            (> (count-equivalent-structures rdy 'engineering-bay) 0)
                            (>= t-bio-sh-upg 0.20)) ; physics: >= 20% Bio share breaks 5-vs-6 Marine & Tank-splash breakpoints
                       200.0 ; physics: TvT +1/+1 Bio Lanchester exchange advantage on schedule
                       0.0)]
                  [else 0.0])]
               [zerg-bane-detonated-upg?
                (let ([pu (macro-step-input-produced-unit-counts input)])
                  (or (> (ht-int pu 'baneling 0) (count-equivalent-units units 'baneling))
                      (> (ht-int pu 'queen 0) (count-equivalent-units units 'queen))
                      (>= (ht-int pu 'baneling 0) 8)))] ; physics: combat casualty or >= 8 morphed Banelings confirms active ground war
               [terran-tvt-lvl1-upg?
                (and (eq? race 'Terran)
                     (eq? (macro-step-input-enemy-race input) 'Terran)
                     (>= (macro-step-input-frame input) 6720) ; pro-data: >= 5:00 (6720f) TvT +1/+1 schedule window
                     (memq up '(terran-infantry-weapons-1 terran-infantry-armor-1
                                terran-vehicle-weapons-1 terran-vehicle-and-ship-plating-1)))]
               [upg-bay-ready-for-pair?
                (case race
                  [(Zerg)    (> (count-equivalent-structures rdy 'evolution-chamber) 0)]
                  [(Protoss) (> (count-equivalent-structures rdy 'forge) 0)]
                  [else      (or (> (count-equivalent-structures rdy 'engineering-bay) 0)
                                 (> (count-equivalent-structures rdy 'armory) 0))])]
               [lvl1-weapons-upg?
                (not (not (memq up '(protoss-ground-weapons-1
                                     terran-infantry-weapons-1
                                     terran-vehicle-weapons-1
                                     zerg-melee-weapons-1
                                     zerg-missile-weapons-1))))]
               [universal-midgame-upg-window?
                (and (>= (macro-step-input-frame input) 6048) ; pro-data: >= 4:30 (6048f) universal midgame +1/+1 schedule
                     (or upg-bay-ready-for-pair?
                         (>= workers 34)))] ; pro-data: >= 34w 2-base economy starts +1 Attack on schedule across all 3 races
               [primary-pair-gain
                (if (and (memq up primary-paired-track-set)
                         (>= workers (cond
                                       ;; W53-P0-2 (#5186469): Ready Forge/Evo/EBay/Armory starts +1 Weapons at >= 26w so early bay never sits idle!
                                       [(and upg-bay-ready-for-pair? lvl1-weapons-upg?) 26] ; pro-data: >= 26w ready bay immediately starts +1 Weapons
                                       [(eq? race 'Zerg)
                                        (cond
                                          [(or (> (count-equivalent-structures rdy 'evolution-chamber) 0)
                                               universal-midgame-upg-window?)
                                           34] ; pro-data: >= 34w once Evo ready or >= 4:30 schedules +1/+1 -> +2/+2 -> +3/+3
                                          [(and (> (macro-step-input-frame input) 8176) ; pro-data: > 6:05 (8176f) post-opening window
                                                (or (> (ht-fl (extract-bilateral-attrition input) 'own-total-resources-lost 0.0) 0.0)
                                                    zerg-bane-detonated-upg?
                                                    (> (length (if (opponent-world-model? (macro-step-input-owm input))
                                                                   (owm-calibrated-upgrades (macro-step-input-owm input))
                                                                   '()))
                                                       (length r-upgs))
                                                    (>= (ht-int (macro-step-input-produced-unit-counts input) 'baneling 0) 16))) ; pro-data: >= 16 morphed Banelings confirms active ground war
                                           36] ; pro-data: >= 36w post-6:05 active combat attrition sustains dual-Evo +2/+2
                                          [else 44])] ; pro-data: >= 44w pre-4:30 peaceful Zerg Drone/army curve
                                       [terran-tvt-lvl1-upg? 32] ; pro-data: >= 32w 2-base TvT schedules +1/+1 Infantry & Vehicle upgrades
                                       [(or upg-bay-ready-for-pair? universal-midgame-upg-window?)
                                        34] ; pro-data: >= 34w ready Forge/EBay/Armory or >= 4:30 prioritizes unbroken +1->+2->+3 across P/T
                                       [else 38]))) ; pro-data: >= 38w pre-4:30 P/T baseline
                    680.0 ; physics: compound Lanchester DPS*EHP scaling outranks side-upgrades even on 150G/200G +2/+3 tiers
                    0.0)]
               ;; W51-P0-1: Offensive focus-fire shots-to-kill breakpoint advantage guarantees +1 Weapons/Attack
               ;; ALWAYS scores strictly higher than +1 Armor when both are unresearched across all 3 races!
               [upg-unstarted?
                (lambda (u-sym)
                  (and (not (memq u-sym r-upgs)) (not (memq u-sym p-upgs))))]
               [t-veh-mass-upg
                (if (eq? race 'Terran)
                    (+ (ht-fl affected-mass-ht2 'hellion 0.0) (ht-fl affected-mass-ht2 'hellbat 0.0)
                       (ht-fl affected-mass-ht2 'widow-mine 0.0) (ht-fl affected-mass-ht2 'cyclone 0.0)
                       (ht-fl affected-mass-ht2 'siege-tank 0.0) (ht-fl affected-mass-ht2 'thor 0.0))
                    0.0)]
               [t-ship-mass-upg
                (if (eq? race 'Terran)
                    (+ (ht-fl affected-mass-ht2 'viking-fighter 0.0) (ht-fl affected-mass-ht2 'viking 0.0)
                       (ht-fl affected-mass-ht2 'medivac 0.0) (ht-fl affected-mass-ht2 'liberator 0.0)
                       (ht-fl affected-mass-ht2 'banshee 0.0) (ht-fl affected-mass-ht2 'raven 0.0)
                       (ht-fl affected-mass-ht2 'battlecruiser 0.0))
                    0.0)]
               [z-other-branch-mass-upg
                (if (eq? race 'Zerg)
                    (if z-use-melee-track? z-missile-mass z-melee-mass)
                    0.0)]
               [weapons-first-gain
                (case up
                  [(protoss-ground-weapons-1)
                   (if (upg-unstarted? 'protoss-ground-armor-1) 160.0 0.0)] ; physics: +1 Ground Weapons crosses Zealot/Stalker/Immortal STK breakpoints ahead of +1 Armor
                  [(protoss-ground-weapons-2 protoss-ground-weapons-3)
                   (if (upg-unstarted? (if (eq? up 'protoss-ground-weapons-2) 'protoss-ground-armor-2 'protoss-ground-armor-3)) 90.0 0.0)] ; physics: +2/+3 Weapons lead Armor
                  [(protoss-air-weapons-1)
                   (if (upg-unstarted? 'protoss-air-armor-1) 160.0 0.0)] ; physics: +1 Air Weapons leads +1 Air Armor
                  [(protoss-air-weapons-2 protoss-air-weapons-3)
                   (if (upg-unstarted? (if (eq? up 'protoss-air-weapons-2) 'protoss-air-armor-2 'protoss-air-armor-3)) 90.0 0.0)] ; physics: +2/+3 Air Weapons lead Air Armor
                  [(terran-infantry-weapons-1)
                   (if (upg-unstarted? 'terran-infantry-armor-1) 160.0 0.0)] ; physics: +1 Infantry Weapons crosses Marine/Marauder STK breakpoints ahead of +1 Armor
                  [(terran-infantry-weapons-2 terran-infantry-weapons-3)
                   (if (upg-unstarted? (if (eq? up 'terran-infantry-weapons-2) 'terran-infantry-armor-2 'terran-infantry-armor-3)) 90.0 0.0)] ; physics: +2/+3 Infantry Weapons lead Armor
                  [(terran-vehicle-weapons-1)
                   (if (and (upg-unstarted? 'terran-vehicle-and-ship-plating-1)
                            (or (> t-veh-mass-upg 0.0) (>= t-veh-mass-upg t-ship-mass-upg)))
                       (+ 160.0 (* 0.16 t-ship-mass-upg)) ; physics: +1 Vehicle Weapons (+5 Tank Armored alpha) strictly leads +1 Plating when mech active
                       0.0)]
                  [(terran-vehicle-weapons-2 terran-vehicle-weapons-3)
                   (if (and (upg-unstarted? (if (eq? up 'terran-vehicle-weapons-2) 'terran-vehicle-and-ship-plating-2 'terran-vehicle-and-ship-plating-3))
                            (> t-veh-mass-upg 0.0))
                       (+ 90.0 (* 0.14 t-ship-mass-upg)) ; physics: +2/+3 Vehicle Weapons lead Plating
                       0.0)]
                  [(terran-ship-weapons-1)
                   (if (and (upg-unstarted? 'terran-vehicle-and-ship-plating-1)
                            (> t-ship-mass-upg t-veh-mass-upg))
                       (+ 160.0 (* 0.16 t-veh-mass-upg)) ; physics: +1 Ship Weapons leads +1 Plating for air-dominant Terran
                       0.0)]
                  [(zerg-melee-weapons-1)
                   (if (and z-use-melee-track? (upg-unstarted? 'zerg-ground-armor-1))
                       (+ 160.0 (* 0.18 z-other-branch-mass-upg)) ; physics: primary +1 Melee Weapons strictly leads +1 Ground Armor even on mixed Zerg armies
                       0.0)]
                  [(zerg-missile-weapons-1)
                   (if (and (not z-use-melee-track?) (upg-unstarted? 'zerg-ground-armor-1))
                       (+ 160.0 (* 0.18 z-other-branch-mass-upg)) ; physics: primary +1 Missile Weapons strictly leads +1 Ground Armor even on mixed Zerg armies
                       0.0)]
                  [(zerg-melee-weapons-2 zerg-melee-weapons-3)
                   (if (and z-use-melee-track?
                            (upg-unstarted? (if (eq? up 'zerg-melee-weapons-2) 'zerg-ground-armor-2 'zerg-ground-armor-3)))
                       (+ 90.0 (* 0.14 z-other-branch-mass-upg)) ; physics: primary +2/+3 Melee Weapons lead Ground Armor
                       0.0)]
                  [(zerg-missile-weapons-2 zerg-missile-weapons-3)
                   (if (and (not z-use-melee-track?)
                            (upg-unstarted? (if (eq? up 'zerg-missile-weapons-2) 'zerg-ground-armor-2 'zerg-ground-armor-3)))
                       (+ 90.0 (* 0.14 z-other-branch-mass-upg)) ; physics: primary +2/+3 Missile Weapons lead Ground Armor
                       0.0)]
                  [(zerg-flyer-weapons-1)
                   (if (upg-unstarted? 'zerg-flyer-armor-1) 160.0 0.0)] ; physics: +1 Flyer Weapons leads +1 Flyer Carapace
                  [else 0.0])]
               [off-comp-mult
                (cond
                  [(and (memq up AIR-ONLY-SCALING-UPGRADES)
                        (< (ally-air-combat-supply race units) 4.0)) ; physics: < 4.0 allied air combat supply suppresses empty-fleet air upgrades
                   0.0]
                  [(and (eq? up 'tunneling-claws) (not roach-mainline-upg?)) 0.10] ; physics: skip off-comp Roach burrow claws when Roach < 25%
                  [(and (eq? up 'glial-reconstitution)
                        (not roach-mainline-upg?)
                        (< (owm-inferred-proxy-rush-floor (macro-step-input-owm input)) 0.78))
                   0.10] ; physics: skip off-comp Roach speed when Roach < 25% and no Reaper rush
                  [(and (eq? up 'resonating-glaives)
                        (< (ht-fl comp-mix 'adept 0.0) 0.15)
                        (< (* 2.0 (exact->inexact (count-equivalent-units units 'adept))) 12.0)) ; physics: < 12 Adept supply
                   0.05] ; physics: skip off-comp Resonating Glaives when < 15% Adept share and < 12 Adept supply
                  [(and (eq? up 'charge)
                        (< (count-equivalent-units units 'zealot) 4) ; physics: < 4 live Zealots
                        (< (ht-fl comp-mix 'zealot 0.0) 0.15)
                        (>= p-air-sh-upg 0.45)) ; physics: skip Charge only when transitioning to Stargate fleet with < 4 Zealots
                   0.15]
                  [else 1.0])]
               [gross-gain
                (* off-comp-mult
                   (+ cap-unlock-gain
                      primary-pair-gain
                      weapons-first-gain
                      (for/fold ([g 0.0]) ([(v mval) (in-hash affected-mass-ht2)])
                        (+ g (* mval (upgrade-relative-combat-gain up v))))))]
               [cm (exact->inexact (sc2-tech-node-min-cost unode))]
               [cg (exact->inexact (sc2-tech-node-gas-cost unode))]
               [dt-f (funding-wait-sec cm cg avail-m avail-g net-m net-g)]
               [wf (funding-discount-weight dt-f tau-h)]
               [cost (+ (* cm lam-m) (* cg lam-g))])
          (values up (- (* wf gross-gain) cost))))))

(define CORE-TECH-HEADROOM-UNIT-SYMS
  '(colossus immortal disruptor siege-tank thor raven banshee))

;; Returns mineral headroom (up to 275M) whenever an idle ready RoboticsFacility,
;; Factory (with TechLab), or Starport wants a core tech unit and `avail-gas >= 100`.
(define (idle-core-tech-unit-min-headroom ledger input we-plan comp-mix
                                          #:suppressed-units [suppressed-units '()])
  (define avail-g (resource-ledger-avail-gas ledger))
  (if (or (< avail-g 100) (not (hash? comp-mix))) ; physics: >= 100G Vespene floor for core tech unit
      0
      (let* ([race (macro-step-input-race input)]
             [enemy-race (macro-step-input-enemy-race input)]
             [frame (macro-step-input-frame input)]
             [rdy (macro-step-input-ready-bldg-counts input)]
             [units (macro-step-input-unit-counts input)]
             [r-upgs (macro-step-input-researched-upgrades input)]
             [s-safe (if (worker-expand-plan? we-plan) (worker-expand-plan-army-safety-floor we-plan) 0.0)]
             [ally-sup (if (worker-expand-plan? we-plan) (worker-expand-plan-ally-army-supply we-plan) 0.0)]
             [pro-sup (pro-target-army-supply-at race enemy-race frame)]
             [s-target (max 12.0 s-safe pro-sup (+ ally-sup 16.0))]) ; physics: positive reinforce horizon
        (for/fold ([best 0]) ([u (in-list CORE-TECH-HEADROOM-UNIT-SYMS)])
          (define w (ht-fl comp-mix u 0.0))
          (define node (and (> w 0.05) ; governor-param: > 0.05 active composition share
                            (not (memq u suppressed-units))
                            (tech-prereqs-ready? u rdy units r-upgs)
                            (lookup-sc2-tech-node u)))
          (if (not node)
              best
              (let* ([slot (resolve-producer-slot-for-node ledger u)]
                     [u-min (sc2-tech-node-min-cost node)]
                     [u-gas (sc2-tech-node-gas-cost node)]
                     [u-sup (sc2-tech-node-supply-cost node)]
                     [have-cnt (count-equivalent-units units u)]
                     [eff-sup (max 0.5 (exact->inexact u-sup))]
                     [def-sup (- (* w s-target) (* eff-sup (exact->inexact have-cnt)))])
                (if (and (memq slot '(robotics-facility factory-techlab starport-techlab starport))
                         (> (ledger-open-slot-count ledger slot) 0)
                         (> def-sup 0.5) ; physics: > 0.5 supply deficit on idle tech queue
                         (not (and (eq? u 'raven) (>= have-cnt 4))) ; physics: caster saturation guard
                         (or (>= (resource-ledger-avail-supply ledger) u-sup)
                             (> (macro-step-input-pending-supply input) 0))
                         (or (>= avail-g u-gas)
                             (and (= have-cnt 0) (>= (resource-ledger-g-rate-sec ledger) 1.5)))) ; physics: gas-ready
                    (max best (min 300 u-min)) ; physics: <= 300M core tech-unit mineral headroom (Immortal 275M, Colossus 300M)
                    best)))))))

(define (run-counter-comp-solver! st ledger input bo-front we-plan
                                  #:suppressed-units [suppressed-units '()]
                                  #:worker-train-thunk [worker-train-thunk #f]
                                  #:safe-infra-proc [safe-infra-proc #f]
                                  #:comp-memo-box [comp-memo-box #f])
  (define race (macro-step-input-race input))
  (define enemy-race (macro-step-input-enemy-race input))
  (define frame (macro-step-input-frame input))
  (define rdy (macro-step-input-ready-bldg-counts input))
  (define tot (macro-step-input-total-bldg-counts input))
  (define units (macro-step-input-unit-counts input))
  (define r-upgs (macro-step-input-researched-upgrades input))
  (define p-upgs (macro-step-input-pending-upgrades input))
  (define fp (macro-step-input-perception input))
  (define owm (macro-step-input-owm input))
  (define sum (resolve-owm-summary owm))
  (define owm-enemy-upgs
    (if (opponent-world-model? owm) (owm-calibrated-upgrades owm) '()))
  (define raw-enemy-upg-adv
    (- (length owm-enemy-upgs) (length r-upgs)))
  (define sig
    (if (owm-control-signals? owm)
        owm
        (owm-build-control-signals owm
                                   #:enemy-upgrade-advantage raw-enemy-upg-adv)))

  (define posture (worker-expand-plan-posture we-plan))
  (define s-safe (worker-expand-plan-army-safety-floor we-plan))
  (define ally-sup (worker-expand-plan-ally-army-supply we-plan))
  (define workers (+ (macro-step-input-mineral-harvesters input)
                     (macro-step-input-gas-harvesters input)))
  (define r-bases
    (max 1
         (case race
           [(Zerg)    (count-equivalent-structures rdy 'hatchery)]
           [(Protoss) (count-equivalent-structures rdy 'nexus)]
           [else      (count-equivalent-structures rdy 'command-center)])))
  (define t-bases
    (max r-bases
         (case race
           [(Zerg)    (count-equivalent-structures tot 'hatchery)]
           [(Protoss) (count-equivalent-structures tot 'nexus)]
           [else      (count-equivalent-structures tot 'command-center)])))

  (define handoff (and (bo-front-result? bo-front) (bo-front-result-handoff bo-front)))
  (define handoff-active?
    (or (not (bo-front-result? bo-front))
        (bo-front-result-handoff-active? bo-front)))
  (define base-comp (and handoff (bo-handoff-spec-base-comp handoff)))

  ;; 1. Believed enemy force & marginal Lanchester unit scores (with optional 4-frame memoization)
  (define memo-hit-vec
    (and (box? comp-memo-box)
         (vector? (unbox comp-memo-box))
         (unbox comp-memo-box)))
  (define enemy-dist
    (if memo-hit-vec
        (vector-ref memo-hit-vec 0)
        (build-believed-enemy-distribution input)))
  (define bio-tank-pre? (enemy-bio-tank-confirmed-from-input? input enemy-dist))
  (define enemy-tot-val
    (for/fold ([acc 0.0]) ([(e cnt) (in-hash enemy-dist)])
      (if (hash-ref WEAPONLESS-SUPPORT-FLYER-SYMS e #f)
          acc
          (+ acc (* cnt (exact->inexact (max 25 (enemy-combat-unit-value e))))))))
  (define enemy-air-val
    (for/fold ([acc 0.0]) ([(e cnt) (in-hash enemy-dist)])
      (if (and (or (unit-stat-bool e 'flying?) (sc2-unit-is-flying-sym? e))
               (not (hash-ref WEAPONLESS-SUPPORT-FLYER-SYMS e #f))) ; physics: 0-weapon detectors & transports never inflate air share
          (+ acc (* cnt (exact->inexact (max 25 (enemy-combat-unit-value e)))))
          acc)))
  (define dist-air-share
    (if (> enemy-tot-val 0.0) (/ enemy-air-val enemy-tot-val) 0.0))
  (define owm-air-share (owm-signals-enemy-air-share sig))
  (define owm-cap-air-share (owm-signals-capital-air-share sig))
  (define sum-has-real-air-tech?
    (and sum
         (for/or ([bs (in-list '(stargate spire greater-spire fusion-core fleet-beacon))])
           (> (ht-int (opponent-world-summary-known-bldg-counts sum) bs 0) 0))))
  (define air-share
    (if (or bio-tank-pre?
            (and (> enemy-tot-val 0.0)
                 (<= enemy-air-val 1e-6)
                 (not sum-has-real-air-tech?)))
        dist-air-share
        (max dist-air-share owm-air-share)))
  (define suspect-corner-float?
    (suspect-terran-corner-float? st input #:update-stalemate? #t))
  (define ally-flyer-aa-sup
    (ally-mobile-flyer-aa-supply race units))

  (define bilat (extract-bilateral-attrition input))
  (define own-w-lost (ht-int bilat 'own-workers-lost 0))
  (define net-w-diff (inexact->exact (round (ht-fl bilat 'net-workers-killed-diff 0.0))))
  (define net-res-diff (ht-fl bilat 'net-resources-lost-diff 0.0))
  (define own-60s-lost (ht-fl bilat 'own-recent-60s-lost-val 0.0))
  (define roll-60s-ratio (ht-fl bilat 'rolling-60s-trade-ratio 1.0))
  (define econ-lead-consolidating?
    (and (>= net-w-diff CC-ECON-LEAD-NET-WORKERS)
         (> net-res-diff CC-ECON-LEAD-NET-RES-DIFF)))
  (define attrition-equalizer-active?
    (and (>= own-60s-lost CC-ATTRITION-BLEED-LOST-VAL)
         (< roll-60s-ratio CC-ATTRITION-BLEED-MAX-RATIO)))

  (define goals (worker-expand-plan-goals we-plan))
  (define g-tech0
    (if (goal-activations? goals) (goal-activations-tech goals) 0.45)) ; governor-param: default 0.45 tech activation
  (define g-upgrades0
    (if (goal-activations? goals) (goal-activations-upgrades goals) 0.45)) ; governor-param: default 0.45 upgrade activation
  (define g-tech
    (min 1.0 (+ g-tech0
                (if econ-lead-consolidating? 0.22 0.0) ; governor-param: convert economic lead into tech advantage
                (if attrition-equalizer-active? 0.25 0.0)))) ; governor-param: accelerate equalizer tech under heavy bleed
  (define g-upgrades
    (min 1.0 (+ g-upgrades0
                (if econ-lead-consolidating? 0.22 0.0)))) ; governor-param: convert economic lead into upgrade lead
  (define g-infra
    (if (goal-activations? goals) (goal-activations-infra goals) 0.50)) ; governor-param: default 0.50 infra activation
  (define g-workers
    (max (if (>= own-w-lost CC-WORKER-LOSS-RECOVERY-MIN) 0.65 0.0) ; governor-param: >= 0.65 worker replacement floor
         (if (goal-activations? goals) (goal-activations-workers goals) 0.75))) ; governor-param: default 0.75 worker activation

  (define raw-scores
    (if memo-hit-vec
        (vector-ref memo-hit-vec 1)
        (score-candidate-combat-units input enemy-dist
                                      #:m-rate-sec (resource-ledger-m-rate-sec ledger)
                                      #:g-rate-sec (resource-ledger-g-rate-sec ledger)
                                      #:goals goals
                                      #:ledger ledger
                                      #:we-plan we-plan)))
  (define enemy-static-fort-pre
    (let ([fort-cnt (lambda (s)
                      (max (ht-int (if sum (opponent-world-summary-known-bldg-counts sum) (hasheq)) s 0)
                           (if (frame-perception? fp) (fp-enemy-count fp s) 0)
                           (inexact->exact (floor (ht-fl enemy-dist s 0.0)))))])
      (+ (fort-cnt 'photon-cannon)
         (fort-cnt 'shield-battery)
         (fort-cnt 'planetary-fortress)
         (fort-cnt 'bunker)
         (fort-cnt 'spine-crawler))))
  (define terran-anti-turtle-pin-main?
    (and (eq? race 'Terran)
         (or (eq? posture 'anti-turtle)
             (>= enemy-static-fort-pre 6) ; pro-data: >= 6 enemy static fortifications marks fortified turtle
             (and (not (eq? enemy-race 'Protoss))
                  (> (count-equivalent-structures rdy 'fusion-core) 0)
                  (>= (resource-ledger-avail-min ledger) 1200) ; physics: >= 1200M bank with ready FusionCore
                  (>= (resource-ledger-avail-gas ledger) 600))))) ; physics: >= 600G bank funds 2x Battlecruisers
  (define e-factory-cnt-pre
    (let ([eb-pre (if sum (opponent-world-summary-known-bldg-counts sum) (hasheq))]
          [fp-pre (if (and (frame-perception? fp) (hash? (frame-perception-enemy-counts fp)))
                      (frame-perception-enemy-counts fp)
                      (hasheq))])
      (max (+ (ht-int eb-pre 'factory 0) (ht-int eb-pre 'factory-flying 0))
           (ht-int eb-pre 'factory-techlab 0)
           (+ (ht-int fp-pre 'factory 0) (ht-int fp-pre 'factory-flying 0))
           (ht-int fp-pre 'factory-techlab 0)))) ; physics: deduplicate Factory + attached TechLab add-on across OWM + L1 perception
  (define e-spire-cnt-pre
    (let ([eb-pre (if sum (opponent-world-summary-known-bldg-counts sum) (hasheq))]
          [fp-pre (if (and (frame-perception? fp) (hash? (frame-perception-enemy-counts fp)))
                      (frame-perception-enemy-counts fp)
                      (hasheq))])
      (max (+ (ht-int eb-pre 'spire 0) (ht-int eb-pre 'greater-spire 0))
           (+ (ht-int fp-pre 'spire 0) (ht-int fp-pre 'greater-spire 0)))))
  (define early-tvp-3gate-chargelot-main?
    (detect-early-tvp-3gate-chargelot-rush? input enemy-dist))
  (define live-viking-sup-pre
    (if (eq? race 'Terran)
        (* 2.0 (exact->inexact (count-equivalent-units units 'viking-fighter))) ; sc2-constant: 2.0 supply per Viking
        0.0))
  (define base-mix
    (if memo-hit-vec
        (vector-ref memo-hit-vec 2)
        (compute-target-comp-mix/internal race raw-scores enemy-dist base-comp bio-tank-pre?
                                          rdy posture enemy-static-fort-pre
                                          (resource-ledger-avail-min ledger)
                                          (resource-ledger-avail-gas ledger)
                                          frame
                                          e-factory-cnt-pre
                                          e-spire-cnt-pre
                                          live-viking-sup-pre
                                          early-tvp-3gate-chargelot-main?)))

  ;; Orthogonal T3 counter boost when opponent heavily over-stacks one counter axis
  ;; Law C: forbid `'orthogonal-ground-t3` (`ultralisk`/`immortal`/`thor`) when `enemy_air_share >= 0.20`!
  (define raw-ortho-rec (owm-anti-counter-t3-recommendation owm race))
  (define ortho-rec
    (if (and (eq? raw-ortho-rec 'orthogonal-ground-t3)
             (>= air-share 0.20)) ; physics: >= 20% flying enemy value forbids ground-only T3 inversion
        #f
        raw-ortho-rec))
  (define anti-muta-sat-main?
    (and (eq? race 'Zerg)
         (enemy-anti-muta-saturation? enemy-dist bio-tank-pre?)))
  (define enemy-pf-cnt-pre
    (max (ht-fl enemy-dist 'planetary-fortress 0.0)
         (exact->inexact (if sum (ht-int (opponent-world-summary-known-bldg-counts sum) 'planetary-fortress 0) 0))
         (exact->inexact (if (frame-perception? fp) (fp-enemy-count fp 'planetary-fortress) 0))))
  (define entrenched-gnd-siege-anchors-cnt
    (+ (ht-fl enemy-dist 'immortal 0.0)
       (ht-fl enemy-dist 'archon 0.0)
       (ht-fl enemy-dist 'colossus 0.0)
       (ht-fl enemy-dist 'disruptor 0.0)
       (ht-fl enemy-dist 'siege-tank 0.0)
       (ht-fl enemy-dist 'siege-tank-sieged 0.0)
       (ht-fl enemy-dist 'thor 0.0)
       (ht-fl enemy-dist 'thor-ap 0.0)
       (ht-fl enemy-dist 'lurker 0.0)
       (ht-fl enemy-dist 'lurker-mp 0.0)
       (ht-fl enemy-dist 'lurker-burrowed 0.0)
       (ht-fl enemy-dist 'lurker-mp-burrowed 0.0)
       enemy-pf-cnt-pre))
  (define entrenched-fort-siege-mass-val
    (+ (* 275.0 (+ (ht-fl enemy-dist 'siege-tank 0.0)
                   (ht-fl enemy-dist 'siege-tank-sieged 0.0)
                   (ht-fl enemy-dist 'ghost 0.0))) ; physics: 275 M+G per Siege Tank / Ghost
       (* 100.0 (+ (ht-fl enemy-dist 'widow-mine 0.0)
                   (ht-fl enemy-dist 'widow-mine-burrowed 0.0))) ; physics: 100 M+G per Widow Mine
       (* 500.0 (+ (ht-fl enemy-dist 'thor 0.0) (ht-fl enemy-dist 'thor-ap 0.0))) ; physics: 500 M+G per Thor
       (* 550.0 enemy-pf-cnt-pre))) ; physics: 550 M+G per Planetary Fortress
  (define entrenched-fort-siege-line?
    (or (>= (+ (ht-fl enemy-dist 'siege-tank 0.0) (ht-fl enemy-dist 'siege-tank-sieged 0.0)) 4.0) ; physics: >= 4 Siege Tanks
        (>= enemy-pf-cnt-pre 2.0) ; pro-data: >= 2 Planetary Fortresses demands 10t Brood Lord siege
        (>= (+ (ht-fl enemy-dist 'ghost 0.0)
               (* 0.5 (+ (ht-fl enemy-dist 'widow-mine 0.0) (ht-fl enemy-dist 'widow-mine-burrowed 0.0))))
            6.0) ; physics: >= 6 Ghost/Mine line equivalents (e.g. 6 Ghosts or 12 Drilling-Claws Mines)
        (>= entrenched-fort-siege-mass-val 1200.0))) ; physics: >= 1200 entrenched Tank+PF+Ghost+Mine+Thor mass
  (define entrenched-gnd-armored-val
    (for/fold ([v 0.0]) ([s (in-list '(immortal archon colossus disruptor siege-tank siege-tank-sieged
                                       thor lurker lurker-burrowed stalker marauder roach ravager ultralisk))])
      (+ v (* (ht-fl enemy-dist s 0.0) (exact->inexact (max 75 (enemy-combat-unit-value s)))))))
  (define entrenched-gnd-share
    (if (> enemy-tot-val 0.0) (/ entrenched-gnd-armored-val enemy-tot-val) 0.0))
  (define entrenched-siege-turtle-pre?
    (and (>= r-bases 3)
         (or entrenched-fort-siege-line?
             (>= entrenched-gnd-siege-anchors-cnt 4.0) ; physics: >= 4 SiegeTanks/Immortals/Colossi/Disruptors/Lurkers
             (>= (owm-control-signals-enemy-siege-or-turtle-count sig) 3) ; pro-data: >= 3 OWM siege/turtle anchors
             (and sum (>= (opponent-world-summary-enemy-siege-or-turtle-count sum) 3)))))
  (define zerg-fort-cap-air-endgame-pre?
    (and (eq? race 'Zerg)
         (>= enemy-static-fort-pre 6) ; pro-data: >= 6 Cannons/Turrets/PFs/Bunkers/Spines static wall
         (> frame 10752) ; pro-data: > 8:00 (10752f) post-midgame Cannon+Tempest endgame
         (> (+ (ht-fl enemy-dist 'tempest 0.0)
               (ht-fl enemy-dist 'carrier 0.0)
               (ht-fl enemy-dist 'battlecruiser 0.0)
               (ht-fl enemy-dist 'mothership 0.0))
            0.4)))
  (define e-tank-cnt-pre
    (+ (ht-fl enemy-dist 'siege-tank 0.0) (ht-fl enemy-dist 'siege-tank-sieged 0.0)))
  (define zvt-heavy-tank-hive-escalation?
    (and (eq? race 'Zerg)
         (eq? enemy-race 'Terran)
         (>= frame 12096) ; pro-data: >= 9:00 (12096f @ 22.4fps) ZvT heavy-Tank Hive BroodLord+Viper escalation window (#5186613)
         (>= e-tank-cnt-pre 6.0) ; physics: >= 6 Siege Tanks form overlapping 13t splash walls requiring BroodLord+Viper
         (< air-share 0.55) ; physics: ground/mixed Tank army (never override pure air emergency)
         (>= r-bases 3)
         (>= workers 44))) ; pro-data: >= 44w on 3+ bases sustains InfestationPit -> Hive -> Spire -> GreaterSpire
  (define zvp-cap-col-cnt-pre
    (+ (ht-fl enemy-dist 'colossus 0.0)
       (ht-fl enemy-dist 'tempest 0.0)
       (ht-fl enemy-dist 'void-ray 0.0)
       (ht-fl enemy-dist 'carrier 0.0)))
  (define zvp-cap-col-sup-pre
    (+ (* 6.0 (ht-fl enemy-dist 'colossus 0.0)) ; sc2-constant: 6.0 supply per Colossus (air-targetable)
       (* 4.0 (ht-fl enemy-dist 'tempest 0.0))  ; sc2-constant: 4.0 supply per Tempest
       (* 4.0 (ht-fl enemy-dist 'void-ray 0.0)) ; sc2-constant: 4.0 supply per Void Ray
       (* 6.0 (ht-fl enemy-dist 'carrier 0.0)))) ; sc2-constant: 6.0 supply per Carrier
  (define zvp-corruptor-floor-active?
    (and (eq? race 'Zerg)
         (eq? enemy-race 'Protoss)
         (or (>= (ht-fl enemy-dist 'colossus 0.0) 3.0) ; physics: W55-P0-1C >= 3 Colossi demand 1.5x Corruptor AA floor (#5185745)
             (>= (+ (ht-fl enemy-dist 'tempest 0.0)
                    (ht-fl enemy-dist 'void-ray 0.0)
                    (ht-fl enemy-dist 'carrier 0.0))
                 3.0) ; physics: >= 3 Tempest/VoidRay/Carrier air ships demand 1.5x Corruptor AA floor
             (>= (+ (ht-fl enemy-dist 'colossus 0.0)
                    (ht-fl enemy-dist 'tempest 0.0)
                    (ht-fl enemy-dist 'carrier 0.0))
                 3.0)))) ; physics: >= 3 Colossus+Tempest+Carrier T3 anchors (excludes 1-Colossus + 2-VoidRay harass)
  (define zvp-corruptor-floor-sup
    (if zvp-corruptor-floor-active?
        (* 1.50 zvp-cap-col-sup-pre) ; physics: smooth 1.5x Corruptor AA supply floor vs enemy capital-air + Colossus supply
        0.0))
  (define pvt-has-sg-main?
    (> (count-equivalent-structures tot 'stargate) 0))
  (define pvt-late-heavy-tank-main?
    (and (eq? race 'Protoss)
         (eq? enemy-race 'Terran)
         (< (confirmed-enemy-bc-count input enemy-dist) 1.0)
         (or (and (>= frame 11424) ; pro-data: W61-P0-2D >= 8:30 (11424f @ 22.4fps) PvT anti-Tank Tempest/Carrier wing window (#5187711)
                  (>= r-bases 3) ; pro-data: >= 3 bases sustains Stargate -> Fleet Beacon -> Tempest transition
                  (or (>= e-tank-cnt-pre 5.0) ; physics: >= 5 Siege Tanks form overlapping 13t ground-denial splash walls
                      (and (>= e-factory-cnt-pre 2) (>= e-tank-cnt-pre 3.0)))) ; physics: >= 2 Factories + >= 3 Tanks predicts 15..30 Tank wall escalation
             (and (>= frame 8736) ; pro-data: W63-P0-2 >= 6:30 (8736f @ 22.4fps) early PvT anti-Tank FleetBeacon/Tempest window (#5187702)
                  (or (and (>= r-bases 3) ; pro-data: >= 3 bases with >= 6 Siege Tanks pivots to Tempests before 9:00
                           (>= e-tank-cnt-pre 6.0)) ; physics: >= 6 Siege Tanks establish overlapping 13t splash lock
                      (and (>= r-bases 2) ; pro-data: >= 2 bases with existing Stargate upgrades straight to FleetBeacon
                           pvt-has-sg-main?
                           (or (>= e-tank-cnt-pre 5.0)
                               (and (>= e-factory-cnt-pre 2) (>= e-tank-cnt-pre 4.0)))))))))
  (define zerg-hive-broodlord-escalation?
    (and (eq? race 'Zerg)
         (> (count-equivalent-structures rdy 'hive) 0)
         (or (and zvt-heavy-tank-hive-escalation? (>= workers 44)) ; pro-data: W55-P0-1C >= 6 Siege Tanks past 9:00 with ready Hive escalates to 6-8 Brood Lords
             (and (>= workers 50) ; pro-data: >= 50w Hive economy funds Brood Lord morphs even under 52w timing clamp
                  (or (and zerg-fort-cap-air-endgame-pre?
                           (>= (count-equivalent-units units 'corruptor) 6)) ; physics: >= 6 Corruptors ready to escort Brood Lords vs Cannon+Tempest
                      (and (or (>= r-bases 4) entrenched-siege-turtle-pre?) ; pro-data: >= 4 bases or entrenched siege turtle triggers Greater Spire
                           (< air-share 0.25) ; physics: < 25% enemy air share marks entrenched ground army
                           (or entrenched-fort-siege-line?
                               (and (>= enemy-tot-val 600.0) ; physics: >= 600 confirmed enemy ground army value
                                    (>= entrenched-gnd-siege-anchors-cnt 1.0) ; physics: >= 1 ground siege/heavy anchor present
                                    (>= entrenched-gnd-share 0.55))))))))) ; pro-data: >= 55% entrenched ground siege/Armored share
  (define tvp-ghost-emp-triggered?
    (tvp-ghost-emp-trigger? input enemy-dist r-bases))
  (define tvp-templar-or-ghost-ready?
    (or tvp-ghost-emp-triggered? ; physics: W60-P0-2B TvP >= 2 HT / >= 2 Archon / >= 4 Batteries / >= 24 sup Stalker+Immortal+Carrier on >= 3b or >= 8:00
        (and (eq? race 'Terran)
             (eq? enemy-race 'Protoss)
             (< air-share 0.50) ; physics: ground/mixed TvP engagement
             (or (and sum (> (ht-int (opponent-world-summary-known-bldg-counts sum) 'templar-archive 0) 0))
                 (and (> (count-equivalent-structures rdy 'ghost-academy) 0)
                      (or (not sum)
                          (> (+ (ht-int (opponent-world-summary-known-bldg-counts sum) 'twilight-council 0)
                                (ht-int (opponent-world-summary-known-bldg-counts sum) 'templar-archive 0)
                                (ht-int (opponent-world-summary-known-bldg-counts sum) 'dark-shrine 0))
                             0)))))))
  (define comp-mix0
    (cond
      [(and suspect-corner-float? (< ally-flyer-aa-sup 8.0)) ; physics: prioritize mobile air hunter until >= 8.0 supply
       (define hunter-u
         (case race
           [(Zerg)    (cond
                        [(tech-prereqs-ready? 'corruptor rdy units r-upgs) 'corruptor]
                        [(and anti-muta-sat-main? (tech-prereqs-ready? 'hydralisk rdy units r-upgs)) 'hydralisk]
                        [anti-muta-sat-main? 'corruptor]
                        [else 'mutalisk])]
           [(Protoss) (if (tech-prereqs-ready? 'void-ray rdy units r-upgs) 'void-ray 'phoenix)]
           [else      'viking-fighter]))
       (define boosted (hash-set base-mix hunter-u (+ 0.55 (ht-fl base-mix hunter-u 0.0))))
       (define bsum (for/fold ([s 0.0]) ([v (in-hash-values boosted)]) (+ s v)))
       (for/hasheq ([(k v) (in-hash boosted)]) (values k (/ v bsum)))]
      [(and zvt-heavy-tank-hive-escalation?
            (> (count-equivalent-structures tot 'hive) 0))
       ;; W55-P0-1C (#5186613): Continuously scale Brood Lord (~24-32 supply = 6-8 BLs) & Viper (~9-12 supply = 3-4 Vipers)
       ;; target shares against >= 6 Siege Tanks past 9:00 so Zerg never stops at 1 Brood Lord!
       (define bl-tank-sh (clamp-fl (+ 0.24 (* 0.014 (- e-tank-cnt-pre 6.0))) 0.24 0.32)) ; physics: ~24-32% Brood Lord supply share
       (define vp-tank-sh (clamp-fl (+ 0.09 (* 0.005 (- e-tank-cnt-pre 6.0))) 0.09 0.13)) ; physics: ~9-13% Viper supply share (3-4 Vipers)
       (enforce-comp-share-floors base-mix (list (cons 'brood-lord bl-tank-sh) (cons 'viper vp-tank-sh)))]
      [zerg-hive-broodlord-escalation?
       (define boosted (hash-set base-mix 'brood-lord (max 0.20 (+ 0.16 (ht-fl base-mix 'brood-lord 0.0))))) ; governor-param: >= 0.16 Brood Lord siegebreaker share
       (define bsum (for/fold ([s 0.0]) ([v (in-hash-values boosted)]) (+ s v)))
       (for/hasheq ([(k v) (in-hash boosted)]) (values k (/ v bsum)))]
      [(and tvp-templar-or-ghost-ready? (< (ht-fl base-mix 'ghost 0.0) 0.16))
       (define boosted (hash-set base-mix 'ghost 0.18)) ; governor-param: >= 0.14 normalized TvP EMP Ghost share when Templar/GhostAcademy active
       (define bsum (for/fold ([s 0.0]) ([v (in-hash-values boosted)]) (+ s v)))
       (for/hasheq ([(k v) (in-hash boosted)]) (values k (/ v bsum)))]
      [(and ortho-rec (>= (macro-step-input-supply-used input) 130)) ; pro-data: >= 130 supply late-game tech pivot
       (define boost-u
         (case race
           [(Zerg)    (if (eq? ortho-rec 'orthogonal-ground-t3) 'ultralisk 'brood-lord)]
           [(Protoss) (if (eq? ortho-rec 'orthogonal-ground-t3) 'immortal 'tempest)]
           [else      (if (eq? ortho-rec 'orthogonal-ground-t3) 'thor 'liberator)]))
       (define boosted (hash-set base-mix boost-u (+ 0.22 (ht-fl base-mix boost-u 0.0))))
       (define bsum (for/fold ([s 0.0]) ([v (in-hash-values boosted)]) (+ s v)))
       (for/hasheq ([(k v) (in-hash boosted)]) (values k (/ v bsum)))]
      [else base-mix]))
  (define live-bio-sup-cm
    (if (eq? race 'Terran)
        (+ (count-equivalent-units units 'marine)
           (* 2 (count-equivalent-units units 'marauder))
           (* 2 (count-equivalent-units units 'ghost)))
        0))
  (define comp-mix-pre
    (cond
      [(and (eq? race 'Terran)
            (not (and suspect-corner-float? (< ally-flyer-aa-sup 8.0))) ; physics: mobile air hunter takes priority under corner float
            (>= live-bio-sup-cm 16) ; pro-data: >= 16 Bio supply requires minimum Medivac heal support share
            (< air-share 0.80)) ; physics: ground/mixed Bio engagement
       (let* ([bio-sh (max (+ (ht-fl comp-mix0 'marine 0.0)
                              (ht-fl comp-mix0 'marauder 0.0)
                              (ht-fl comp-mix0 'ghost 0.0))
                           (/ (exact->inexact live-bio-sup-cm) (max 16.0 ally-sup)))]
              [min-med-sh (min 0.16 (max 0.08 (* 0.20 bio-sh)))] ; pro-data: W55-P1-4 8..16% Medivac share (~0.20x Bio supply -> 6-8 Medivacs for 60-80 Bio)
              [cur-med-sh (ht-fl comp-mix0 'medivac 0.0)])
         (let* ([med-norm
                 (if (>= cur-med-sh min-med-sh)
                     comp-mix0
                     (let* ([m1 (hash-set comp-mix0 'medivac min-med-sh)]
                            [ms (for/fold ([s 0.0]) ([v (in-hash-values m1)]) (+ s v))])
                       (for/hasheq ([(k v) (in-hash m1)]) (values k (/ v (max 1e-6 ms))))))]
                [zealot-sh-main
                 (if (> enemy-tot-val 0.0)
                     (/ (* (ht-fl enemy-dist 'zealot 0.0)
                           (exact->inexact (max 25 (enemy-combat-unit-value 'zealot))))
                        enemy-tot-val)
                     0.0)]
                [hb-sym-main (if (> (ht-fl raw-scores 'hellbat 0.0) 0.01) 'hellbat 'hellion)]
                [post-med-floors
                 (if (>= zealot-sh-main 0.45)
                     (let* ([c-wm (ht-fl med-norm 'widow-mine 0.0)]
                            [c-hb (ht-fl med-norm hb-sym-main 0.0)])
                       (if (< (+ c-wm c-hb) CC-ANTI-ZEALOT-SCREEN-MIN-SH)
                           (let ([t-wm (min CC-WIDOW-MINE-MAX-WEIGHT (max c-wm 0.13))])
                             (list (cons 'widow-mine t-wm)
                                   (cons hb-sym-main (max c-hb (- (+ CC-ANTI-ZEALOT-SCREEN-MIN-SH 0.01) t-wm)))))
                           '()))
                     '())])
           (enforce-comp-share-floors med-norm post-med-floors)))]
      [(and (eq? race 'Protoss)
            (>= r-bases 3) ; pro-data: >= 3-base Protoss WarpGate frontline mineral sink
            (not (and suspect-corner-float? (< ally-flyer-aa-sup 8.0)))
            (< air-share 0.55) ; physics: ground/mixed engagement requires Chargelot+Stalker buffer
            (< (+ (ht-fl comp-mix0 'zealot 0.0) (ht-fl comp-mix0 'stalker 0.0)) 0.25) ; governor-param: >= 0.24..0.25 frontline floor
            (> (+ (ht-fl raw-scores 'zealot 0.0) (ht-fl raw-scores 'stalker 0.0)) 0.05))
       (let* ([z-sc0 (ht-fl raw-scores 'zealot 0.0)]
              [s-sc0 (ht-fl raw-scores 'stalker 0.0)]
              [z-sc (if (>= air-share 0.40) (* 0.20 z-sc0) z-sc0)] ; physics: weight Stalker AA when enemy air >= 40%
              [zs-tot (max 1e-6 (+ z-sc s-sc0))]
              [tgt-zs 0.25] ; governor-param: 0.25 WarpGate frontline share (>= 0.24 floor)
              [z-tgt0 (* tgt-zs (/ z-sc zs-tot))]
              [z-tgt (if (< z-tgt0 0.03) 0.0 z-tgt0)] ; governor-param: avoid sub-3% dust share
              [s-tgt (- tgt-zs z-tgt)]
              [non-zs-sum (for/fold ([s 0.0]) ([(k v) (in-hash comp-mix0)]
                                               #:unless (memq k '(zealot stalker)))
                            (+ s v))]
              [scale (if (> non-zs-sum 1e-6) (/ (- 1.0 tgt-zs) non-zs-sum) 0.0)]
              [h0 (for/hasheq ([(k v) (in-hash comp-mix0)]
                               #:unless (memq k '(zealot stalker)))
                    (values k (* v scale)))]
              [h1 (if (> z-tgt 0.0) (hash-set h0 'zealot z-tgt) h0)])
         (if (> s-tgt 0.0) (hash-set h1 'stalker s-tgt) h1))]
      [(and (eq? race 'Zerg)
            (>= t-bases 3) ; pro-data: >= 3 Zerg bases vs mass Blink Stalkers shifts into Hydra/Lurker/Speedling
            (>= enemy-tot-val 400.0)
            (>= (/ (* (ht-fl enemy-dist 'stalker 0.0)
                      (exact->inexact (max 25 (enemy-combat-unit-value 'stalker))))
                   enemy-tot-val)
                0.65)
            (< (/ (for/fold ([sv 0.0])
                            ([es (in-list '(archon high-templar colossus disruptor disruptor-phased
                                            hellbat siege-tank siege-tank-sieged widow-mine widow-mine-burrowed
                                            baneling baneling-burrowed lurker lurker-mp lurker-burrowed lurker-mp-burrowed))])
                    (+ sv (* (ht-fl enemy-dist es 0.0)
                             (exact->inexact (max 25 (enemy-combat-unit-value es))))))
                  enemy-tot-val)
               0.15))
       (let* ([glial? (memq 'glial-reconstitution r-upgs)]
              [t3-syms '(brood-lord viper ultralisk corruptor)]
              [keep-t3-sum (for/fold ([ks 0.0]) ([ts (in-list t3-syms)])
                             (+ ks (ht-fl comp-mix0 ts 0.0)))]
              [gnd-budget (max 0.0 (- 1.0 keep-t3-sum))]
              [adj0 (if glial?
                        comp-mix0
                        (hash-set comp-mix0 'roach (min (* 0.12 gnd-budget) (ht-fl comp-mix0 'roach 0.0))))] ; physics: damp slow un-upgraded Roach trickle
              [adj1 (hash-set (hash-set (hash-set adj0 'hydralisk (max (* 0.34 gnd-budget) (ht-fl adj0 'hydralisk 0.0)))
                                        'lurker (max (* 0.24 gnd-budget) (ht-fl adj0 'lurker 0.0)))
                              'zergling (max (* 0.24 gnd-budget) (ht-fl adj0 'zergling 0.0)))]
              [gnd-sum (for/fold ([s 0.0]) ([(k v) (in-hash adj1)] #:unless (memq k t3-syms)) (+ s v))])
         (for/hasheq ([(k v) (in-hash adj1)])
           (if (memq k t3-syms)
               (values k v) ; physics: preserve Hive BroodLord/Viper/Ultralisk/Corruptor escalation share untouched
               (values k (if (> gnd-sum 1e-6) (* gnd-budget (/ v gnd-sum)) 0.0)))))]
      [else comp-mix0]))
  (define comp-mix
    (cond
      [(and terran-anti-turtle-pin-main?
            (not (and suspect-corner-float? (< ally-flyer-aa-sup 8.0)))) ; physics: hoist siegebreaker anti-turtle floor
       (if (eq? enemy-race 'Protoss)
           ;; W52-P0-1 (#5186383) + W60-P0-2B: Never trigger an anti-turtle Battlecruiser pivot vs Protoss;
           ;; break Protoss Cannon+HT+Stalker walls with Siege Tank + Liberator + Ghost + Bio + Medivac!
           (enforce-comp-share-floors
            comp-mix-pre
            (append (if (< air-share 0.55) ; physics: ground/mixed Protoss turtle broken by 13t Siege Tanks
                        (list (cons 'siege-tank CC-ANTI-TURTLE-LIB-MIN-SHARE))
                        '())
                    (list (cons 'liberator CC-ANTI-TURTLE-LIB-MIN-SHARE))
                    (if tvp-ghost-emp-triggered?
                        (list (cons 'ghost 0.15)) ; governor-param: W60-P0-2B co-enforce >= 15% Ghost EMP floor alongside SiegeTank+Liberator
                        '())))
           (enforce-comp-share-floors
            comp-mix-pre
            (list (cons 'battlecruiser CC-ANTI-TURTLE-BC-MIN-SHARE)
                  (cons 'liberator CC-ANTI-TURTLE-LIB-MIN-SHARE))))]
      [(and tvp-ghost-emp-triggered?
            (not (and suspect-corner-float? (< ally-flyer-aa-sup 8.0)))
            (< (ht-fl comp-mix-pre 'ghost 0.0) 0.15)) ; governor-param: W60-P0-2B preserve >= 15% TvP Ghost EMP share
       (enforce-comp-share-floors comp-mix-pre (list (cons 'ghost 0.15)))]
      [else comp-mix-pre]))
  (set-macro-engine-state-last-comp-mix! st comp-mix)
  (define upg-roi-ht
    (if memo-hit-vec
        (vector-ref memo-hit-vec 3)
        (score-candidate-upgrades input comp-mix
                                  #:ledger ledger
                                  #:we-plan we-plan
                                  #:enemy-dist enemy-dist
                                  #:m-rate-sec (resource-ledger-m-rate-sec ledger)
                                  #:g-rate-sec (resource-ledger-g-rate-sec ledger))))
  (when (and (box? comp-memo-box) (not memo-hit-vec))
    (set-box! comp-memo-box (vector enemy-dist raw-scores base-mix upg-roi-ht enemy-air-val)))

  ;; Continuous OWM mobile-raider pressure (`reaper`, `hellion`, `adept`, `baneling`, `zergling`)
  ;; modulated by neural `g_hold` so unanswered raider packs pause greedy tech/infra and place 1 anchor!
  (define raider-pressure-val
    (for/fold ([rv 0.0]) ([(e cnt) (in-hash enemy-dist)])
      (define e-val (exact->inexact (max 25 (enemy-combat-unit-value e))))
      (define raid-mult
        (case e
          [(reaper)   1.00] ; physics: cliff-jumping Combat Drugs mineral-line raider
          [(hellion)  0.65] ; physics: 4.25-speed linear worker-line roaster
          [(adept)    0.60] ; physics: Psionic Transfer mineral-line shade raider
          [(baneling) 0.60] ; physics: volatile worker-line/wall buster
          [(zergling) 0.35] ; physics: fast runby swarm
          [else       0.0]))
      (+ rv (* cnt e-val raid-mult))))
  (define g-hold-anchor
    (if (goal-activations? goals) (goal-activations-hold goals) 0.50)) ; governor-param: neutral 0.50 hold activation
  (define eff-raid-anchor-urg
    (* raider-pressure-val (+ 0.75 (* 0.50 g-hold-anchor)))) ; governor-param: continuous OWM*cortex anchor urgency
  (define unanswered-raider-danger?
    (and (>= eff-raid-anchor-urg 450.0) ; physics: >= 450 mobile-raider urgency requires defender parity first
         (< ally-sup (* 0.85 s-safe)))) ; governor-param: < 0.85x safety parity holds greedy tech/infra

  (define-values (_hth-val34 hth-val18 hth-sup34 home-under-attack?)
    (fp-inner-home-threat-values fp (macro-step-input-anchors-xy input)))
  (define imminent-home-danger?
    (or (memq posture '(defend-worker-rush defend-rush))
        unanswered-raider-danger?
        (and home-under-attack? (< ally-sup s-safe))))
  (define acute-home-siege?
    (acute-home-siege-active? input we-plan))
  (define early-inner-breach?
    (and (frame-perception? fp)
         (if (or (> r-bases 3) (>= frame 13440)) ; pro-data: > 3 bases or >= 10:00 scopes inner breach to inner <=38t bases
             (>= hth-val18 100.0) ; physics: >= 100 inner-18t combat value at inner home bases
             (fp-enemy-near-th-26? fp))
         home-under-attack?
         (< ally-sup (* 0.85 (max 6.0 s-safe))))) ; governor-param: < 0.85 parity inside 26t suppresses fragile naked addon builds

  ;; 1a. W53-P0-2 (#5186469): Ready Idle Upgrade-Bay +1 Weapons Fast-Start
  ;; Whenever a Forge / Engineering Bay / Armory / Evolution Chamber is ALREADY ready and idle
  ;; with >= 26 workers and >= 100M / 100G (not under acute Main breach), immediately commit +1 Weapons
  ;; before Step 1b addons or Step 4 speculative tech can steal the 100M/100G and leave the bay idle!
  (define live-workers-1a
    (max workers
         (count-equivalent-units
          units
          (case race
            [(Zerg)    'drone]
            [(Protoss) 'probe]
            [else      'scv]))))
  (define foundational-unlock-pending-1a?
    (case race
      [(Protoss)
       (and (not (tech-satisfied? 'warp-gate-research rdy tot units r-upgs p-upgs 1))
            (tech-prereqs-ready? 'warp-gate-research rdy units r-upgs)
            (> (ledger-open-slot-count ledger 'cybernetics-core) 0))]
      [(Terran)
       (and (not (tech-satisfied? 'stimpack rdy tot units r-upgs p-upgs 1))
            (tech-prereqs-ready? 'stimpack rdy units r-upgs)
            (> (ledger-open-slot-count ledger 'barracks-techlab) 0)
            (> (ht-fl upg-roi-ht 'stimpack -1000.0) 0.0))]
      [(Zerg)
       (and (not (tech-satisfied? 'metabolic-boost rdy tot units r-upgs p-upgs 1))
            (tech-prereqs-ready? 'metabolic-boost rdy units r-upgs)
            (> (ledger-open-slot-count ledger 'spawning-pool) 0)
            (> (ht-fl upg-roi-ht 'metabolic-boost -1000.0) 0.0))]
      [else #f]))
  (when (and handoff-active?
             (not (eq? posture 'defend-worker-rush))
             (not early-tvp-3gate-chargelot-main?) ; physics: W62-P0-2D suppress early EBay/upgrades during < 5:00 3-Gate Chargelot rush (#5189896)
             (not (and early-inner-breach? (< ally-sup 12.0))) ; physics: < 12.0 combat supply under Main breach holds upgrades
             (not foundational-unlock-pending-1a?)
             (= (count-equivalent-structures rdy 'hive) 0) ; physics: Hive late-game defers to Step 5 Ultralisk/Viper gas guards
             (or (< live-workers-1a 34) (< frame 6048)) ; pro-data: covers early/midgame 26..33w or pre-4:30 idle ready bay before Step 5 schedule
             (>= live-workers-1a 26) ; pro-data: >= 26w starts +1 Weapons immediately on any ready idle upgrade bay
             (>= (resource-ledger-avail-min ledger) 100) ; sc2-constant: 100M +1 Weapons mineral cost
             (>= (resource-ledger-avail-gas ledger) 100)) ; sc2-constant: 100G +1 Weapons Vespene cost
    (define lvl1-wep-cands-1a
      (case race
        [(Protoss) '(protoss-ground-weapons-1)]
        [(Terran)  '(terran-infantry-weapons-1 terran-vehicle-weapons-1)]
        [(Zerg)    (if (or (tech-satisfied? 'zerg-missile-weapons-1 rdy tot units r-upgs p-upgs 1)
                           (tech-satisfied? 'zerg-melee-weapons-1 rdy tot units r-upgs p-upgs 1))
                       '() ; physics: already have +1 Ground Weapons; pair +1 Ground Armor next, never dual-weapons
                       (if (zerg-missile-track-preferred? input comp-mix) ; physics: W58-P0-3C(v) + W60-P0-2C Missile dominance / ready Warren+HydraDen selects +1 Missile first
                           '(zerg-missile-weapons-1)
                           '(zerg-melee-weapons-1 zerg-missile-weapons-1)))]
        [else      '()]))
    (define-values (best-lvl1-1a _best-roi-1a)
      (for/fold ([best #f] [best-roi 0.0]) ([up (in-list lvl1-wep-cands-1a)])
        (define unode (lookup-sc2-tech-node up))
        (define uslot (and unode (resolve-producer-slot-for-node ledger up)))
        (define u-roi (ht-fl upg-roi-ht up -1000.0))
        (if (and unode
                 uslot
                 (> u-roi best-roi)
                 (> (ledger-open-slot-count ledger uslot) 0)
                 (not (tech-satisfied? up rdy tot units r-upgs p-upgs 1))
                 (not (upgrade-superseded-by-higher? up r-upgs p-upgs))
                 (tech-prereqs-ready? up rdy units r-upgs))
            (values (list up unode uslot) u-roi)
            (values best best-roi))))
    (when best-lvl1-1a
      (define up (car best-lvl1-1a))
      (define unode (cadr best-lvl1-1a))
      (define uslot (caddr best-lvl1-1a))
      (ledger-try-commit!
       ledger
       (ledger-request up 'counter-comp 'T1-core 'research
                       (sc2-tech-node-min-cost unode)
                       (sc2-tech-node-gas-cost unode)
                       0 uslot (tech-node-slot-duration-sec unode) 1 #f
                       'idle-bay-lvl1-weapons))))

  ;; 1b. Addon-Before-Filler Facility Law (`TVT_ZERO_TANK` + TvZ midgame `defend-rush` Tank continuity):
  ;; Compute `desired-addons` from `comp-mix` BEFORE Stage 6 unit filler, committing or
  ;; reserving missing TechLabs/Reactors at `'T1-core` on bare Terran facilities so naked
  ;; filler units (`widow-mine` / `hellion`) never lock out required addons.
  (define mature-terran-addons?
    (or handoff-active?
        (and (>= r-bases 2) (>= workers 24)))) ; pro-data: >= 2 bases & >= 24w attaches missing TechLabs/Reactors before filler
  (define multi-rax-addon-backlog?
    (and (eq? race 'Terran)
         (>= r-bases 2)
         (>= (count-equivalent-structures rdy 'barracks) 3) ; pro-data: >= 3 ready Barracks attaches/reserves Reactors/TechLabs on bare Rax #3+
         (> (ledger-open-slot-count ledger 'barracks-bare) 0)))
  (define pressure-addons-allowed?
    (and mature-terran-addons?
         (not (eq? posture 'defend-worker-rush))
         (or multi-rax-addon-backlog?
             (and (not early-inner-breach?)
                  (or (not imminent-home-danger?)
                      (and (>= r-bases 2) ; pro-data: >= 2 bases midgame defense attaches Factory/Starport TechLab/Reactor
                           (>= (resource-ledger-avail-min ledger) 150))))))) ; physics: >= 150M leaves defender mineral liquidity
  (define early-desired-addons
    (if (eq? race 'Terran)
        (let* ([open-ht-ea (resource-ledger-open-slots ledger)]
               [saved-sp-bare (and (not handoff-active?)
                                   (< (count-equivalent-structures tot 'starport) 2)
                                   (hash-ref open-ht-ea 'starport-bare #f))])
          (when (and saved-sp-bare (> saved-sp-bare 0))
            (hash-set! open-ht-ea 'starport-bare 0)) ; physics: never attach unsolicited Starport addon pre-handoff
          (define res-ea
            (plan-terran-addons! ledger
                                 input
                                 comp-mix
                                 pressure-addons-allowed?
                                 #:allow-reserve? (or (not imminent-home-danger?) multi-rax-addon-backlog?)))
          (when (and saved-sp-bare (> saved-sp-bare 0))
            (hash-set! open-ht-ea 'starport-bare saved-sp-bare))
          res-ea)
        (hasheq)))

  ;; Detect enemy lifted/flying Terran structures (`VC #1` `FactoryFlying` / `StarportFlying`)
  ;; across both live `frame-perception` spatial grid/counts and `owm` known buildings!
  (define FLYING-ENEMY-STRUCT-SYMS
    '(command-center-flying orbital-command-flying barracks-flying factory-flying starport-flying))
  (define owm-known-bldgs
    (if sum (opponent-world-summary-known-bldg-counts sum) (hasheq)))
  (define fp-enemy-cnts
    (if (and (frame-perception? fp) (hash? (frame-perception-enemy-counts fp)))
        (frame-perception-enemy-counts fp)
        (hasheq)))
  (define (enemy-bldg-cnt sym)
    (max (ht-int owm-known-bldgs sym 0)
         (ht-int fp-enemy-cnts sym 0)))
  (define-values (raw-fp-vis-air-val fp-vis-gnd-val grid-flying-bldg-cnt fp-vis-gnd-combat-cnt vis-enemy-ground-bldg-cnt)
    (if (not (frame-perception? fp))
        (values 0.0 0.0 0 0 0)
        (let* ([grid (frame-perception-enemy-all-grid fp)]
               [entries (spatial-grid-entries grid)]
               [n (spatial-grid-count grid)])
          (for/fold ([av 0.0] [gv 0.0] [fbc 0] [gcc 0] [gbc 0]) ([i (in-range n)])
            (define e (vector-ref entries i))
            (cond
              [(or (memq (fp-entry-sym e) FLYING-ENEMY-STRUCT-SYMS)
                   (and (fp-entry-bldg? e) (fp-entry-air? e)))
               (values (+ av (max 350.0 (fp-entry-val e))) gv (add1 fbc) gcc gbc)] ; physics: >= 350.0 air-counter demand per lifted bldg
              [(fp-entry-bldg? e)
               (values av gv fbc gcc (add1 gbc))]
              [(hash-ref WEAPONLESS-SUPPORT-FLYER-SYMS (fp-entry-sym e) #f)
               (values av gv fbc gcc gbc)] ; physics: exclude 0-weapon detectors & transports from visible air value
              [(not (fp-entry-combat? e)) (values av gv fbc gcc gbc)]
              [(fp-entry-air? e)          (values (+ av (fp-entry-val e)) gv fbc gcc gbc)]
              [else                       (values av (+ gv (fp-entry-val e)) fbc (add1 gcc) gbc)])))))
  (define flying-enemy-bldg?
    (or (> grid-flying-bldg-cnt 0)
        (for/or ([fs (in-list FLYING-ENEMY-STRUCT-SYMS)])
          (> (enemy-bldg-cnt fs) 0))
        (and (opponent-world-model? owm)
             (for/or ([rec (in-hash-values (opponent-world-model-known-bldgs owm))])
               (and (tracked-enemy-bldg-active? rec)
                    (memq (tracked-enemy-bldg-type rec) FLYING-ENEMY-STRUCT-SYMS))))))
  (define enemy-ths-gnd
    (if (frame-perception? fp)
        (filter (lambda (th)
                  (not (and (hash? th)
                            (or (hash-ref th 'flying? #f)
                                (hash-ref th 'is-flying #f)
                                (memq (or (hash-ref th 'type #f) (hash-ref th 'unit-type #f))
                                      FLYING-ENEMY-STRUCT-SYMS)))))
                (frame-perception-enemy-ths fp))
        '()))
  (define owm-ground-bases-cleared?
    (if (opponent-world-model? owm)
        (null? (owm-confirmed-enemy-base-pts owm))
        (and sum (<= (opponent-world-summary-confirmed-bases sum) 0))))
  (define enemy-ths-cleared?
    (and (frame-perception? fp)
         (>= frame 8064) ; pro-data: >= 6:00 post-opening cleared-TownHall check
         (null? enemy-ths-gnd)
         (= vis-enemy-ground-bldg-cnt 0)
         owm-ground-bases-cleared?))
  (define reserve-air-hunter-supply?
    (and (or enemy-ths-cleared? suspect-corner-float?)
         (< ally-flyer-aa-sup 8.0))) ; physics: 8.0 supply reserved strictly for mobile air hunters
  (define fp-vis-air-val
    (if (or flying-enemy-bldg? suspect-corner-float?)
        (max raw-fp-vis-air-val 450.0) ; physics: >= 450.0 air value triggers Spire/Stargate/Starport & flyer hunters
        raw-fp-vis-air-val))

  ;; Law C: Proactive Capital-Air & Heavy-Air Detection decoupled from `imminent-home-danger?`,
  ;; while grounding pure 3+ Rax Bio-Tank (`#5175427`: 2 Starports for Medivacs with 0 Fusion Core / 0 BCs
  ;; is Bio-Tank support, NOT capital air!).
  (define ts (and (frame-perception? fp) (frame-perception-threat-summary fp)))
  (define enemy-starport-cnt
    (+ (enemy-bldg-cnt 'starport) (enemy-bldg-cnt 'starport-flying)))
  (define enemy-stargate-cnt
    (enemy-bldg-cnt 'stargate))
  (define confirmed-bc-cnt-main (confirmed-enemy-bc-count input enemy-dist))
  (define cap-air-now?
    (or (and ts (threat-summary-capital-air? ts))
        (>= confirmed-bc-cnt-main 1.0) ; physics: >= 1 confirmed Battlecruiser immediately activates anti-capital air
        (> (+ (ht-fl enemy-dist 'tempest 0.0)
              (ht-fl enemy-dist 'carrier 0.0)
              (ht-fl enemy-dist 'battlecruiser 0.0)
              (ht-fl enemy-dist 'brood-lord 0.0)
              (ht-fl enemy-dist 'mothership 0.0))
           0.4)))
  (define zerg-low-share-air-harass-main?
    (and (eq? race 'Zerg)
         (enemy-low-share-air-harass-only? enemy-dist #:known-bldgs owm-known-bldgs #:fp fp)
         (not cap-air-now?)
         (not suspect-corner-float?)
         (not flying-enemy-bldg?)
         (not zerg-hive-broodlord-escalation?)))
  (define enemy-bio-tank-confirmed? bio-tank-pre?)
  (define enemy-gnd-siege-mass-cc
    (+ (* 275.0 (+ (ht-fl enemy-dist 'siege-tank 0.0) (ht-fl enemy-dist 'siege-tank-sieged 0.0))) ; physics: 275 M+G Siege Tank mass
       (* 300.0 (+ (ht-fl enemy-dist 'lurker 0.0) (ht-fl enemy-dist 'lurker-mp 0.0)
                   (ht-fl enemy-dist 'lurker-burrowed 0.0) (ht-fl enemy-dist 'lurker-mp-burrowed 0.0))) ; physics: 300 M+G Lurker mass
       (* 500.0 (+ (ht-fl enemy-dist 'colossus 0.0) (ht-fl enemy-dist 'thor 0.0) (ht-fl enemy-dist 'thor-ap 0.0))) ; physics: 500 M+G Colossus/Thor mass
       (* 450.0 (ht-fl enemy-dist 'disruptor 0.0)) ; physics: 450 M+G Disruptor mass
       (* 375.0 (ht-fl enemy-dist 'immortal 0.0)) ; physics: 375 M+G Immortal mass
       (* 550.0 (exact->inexact (enemy-bldg-cnt 'planetary-fortress))))) ; physics: 550 M+G Planetary Fortress mass
  (define unconfirmed-cap-air-ok-cc?
    (or cap-air-now?
        (>= (+ (enemy-bldg-cnt 'starport-techlab) enemy-stargate-cnt) 2) ; pro-data: >= 2 StarportTechLab/Stargate confirms heavy air
        (< enemy-gnd-siege-mass-cc 1100.0))) ; physics: < 1100 ground siege mass (< 4 Siege Tanks) permits proactive air pivot
  (define capital-air-tech-or-units?
    (or cap-air-now?
        (and unconfirmed-cap-air-ok-cc?
             (or (>= owm-cap-air-share 0.10) ; physics: >= 10% believed capital-air share triggers AA when not heavy ground siege
                 (> (enemy-bldg-cnt 'fusion-core) 0)))
        (> (enemy-bldg-cnt 'fleet-beacon) 0)
        (and (>= enemy-starport-cnt 2) ; pro-data: >= 2 Starports signals multi-port air / FastBC unless Bio-Tank/Siege confirmed
             (or (and (not enemy-bio-tank-confirmed?) (< enemy-gnd-siege-mass-cc 1100.0))
                 (>= (enemy-bldg-cnt 'starport-techlab) 2)))
        (and (>= enemy-stargate-cnt 2) ; pro-data: >= 2 Stargates signals Skytoss unless dominant >= 70% ground + < 25% harass air
             (not zerg-low-share-air-harass-main?)
             (or (< enemy-tot-val 1200.0)
                 (>= dist-air-share 0.25)
                 (< (/ (max 0.0 (- enemy-tot-val enemy-air-val)) (max 1.0 enemy-tot-val)) 0.70)))))
  (define eff-vis-air-unlatch-val
    (if (or suspect-corner-float? enemy-ths-cleared?) fp-vis-air-val raw-fp-vis-air-val))
  (cond
    [capital-air-tech-or-units?
     (set-macro-engine-state-cap-air-latched?! st #t)]
    [(and (macro-engine-state-cap-air-latched? st)
          (or zerg-low-share-air-harass-main?
              (and (>= enemy-tot-val 400.0) ; physics: >= 400 confirmed enemy force with < 300 air value unlatches stale capital-air flag
                   (< enemy-air-val 300.0)
                   (< eff-vis-air-unlatch-val 300.0))
              (and (>= enemy-tot-val 1200.0) ; physics: >= 1200 confirmed ground force with < 18% air unlatches stale capital-air flag
                   (< air-share 0.18))))
     (set-macro-engine-state-cap-air-latched?! st #f)])

  (define stale-air-tech-only-decayed?
    (and (>= enemy-tot-val 400.0) ; physics: >= 400 confirmed ground force with < 300 believed/visible air value
         (< enemy-air-val 300.0)
         (< fp-vis-air-val 300.0)
         (not cap-air-now?)
         (not flying-enemy-bldg?)
         (not suspect-corner-float?)
         (>= ally-flyer-aa-sup 12.0))) ; physics: >= 12.0 allied flyer AA supply (>= 6 Corruptors/Vikings) decays empty-tech latch
  (define capital-or-heavy-air-active?
    (and (not (and enemy-bio-tank-confirmed? (not suspect-corner-float?)))
         (not zerg-low-share-air-harass-main?) ; physics: < 25% harass air alongside >= 70% ground does not trigger Spire/Corruptor emergency
         (not stale-air-tech-only-decayed?)
         (or (macro-engine-state-cap-air-latched? st)
             capital-air-tech-or-units?
             (>= air-share 0.25) ; physics: >= 25% enemy army value is flying
             (and (>= fp-vis-air-val 350.0) ; physics: >= 350.0 visible air dominating ground
                  (> fp-vis-air-val fp-vis-gnd-val)))))
  (define sig-air-threat?
    (or capital-or-heavy-air-active?
        suspect-corner-float?
        (>= fp-vis-air-val 300.0) ; physics: >= 300.0 visible enemy air combat / lifted structure value
        flying-enemy-bldg?))

  (define enemy-conf-geysers-cc
    (max (owm-control-signals-confirmed-geysers sig)
         (if sum (opponent-world-summary-confirmed-geysers sum) 0)
         (enemy-bldg-cnt 'extractor)))
  (define enemy-unacc-gas-cc
    (max (owm-control-signals-unaccounted-gas sig)
         (if sum (opponent-world-summary-unaccounted-gas sum) 0)))
  (define scouted-zerg-fast-lair-or-spire?
    (and (eq? enemy-race 'Zerg)
         (>= workers 18) ; pro-data: >= 18w post-Barracks/Natural economy funds proactive EBay + Turret
         (or (> (+ (enemy-bldg-cnt 'spire) (enemy-bldg-cnt 'greater-spire)) 0)
             (> (ht-int fp-enemy-cnts 'mutalisk 0) 0)
             (> (ht-int (if sum (opponent-world-summary-known-unit-counts sum) (hasheq)) 'mutalisk 0) 0)
             (and (>= enemy-conf-geysers-cc 2) ; pro-data: >= 2 Zerg Extractors + fast Lair signals Spire/Mutalisk tech
                  (or (> (enemy-bldg-cnt 'lair) 0)
                      (and (<= frame 6048) ; pro-data: <= 4:30 (6048f) 2-gas Zerg with >= 200 unaccounted gas
                           (>= enemy-unacc-gas-cc 200))) ; physics: >= 200G hidden Vespene matches Lair + Spire
                  (<= frame 7392) ; pro-data: <= 5:30 (7392f) fast 2-gas Lair->Spire window
                  (< enemy-gnd-siege-mass-cc 550.0))))) ; physics: excludes confirmed Roach/Lurker ground all-in
  (define enemy-t1-bio-gw-val
    (for/fold ([v 0.0]) ([s (in-list '(marine marauder reaper zealot stalker adept sentry))])
      (+ v (* (ht-fl enemy-dist s 0.0)
              (exact->inexact (max 25 (enemy-combat-unit-value s)))))))
  (define enemy-t1-bio-gw-share
    (if (> enemy-tot-val 0.0) (/ enemy-t1-bio-gw-val enemy-tot-val) 0.0))
  (define zerg-mobile-combat-sup
    (max 0.0 (- ally-sup (* 2.0 (exact->inexact (min r-bases (count-equivalent-units units 'queen))))))) ; physics: 1 inject Queen/base is stationary
  (define zerg-t1-pressure-deficit?
    (and (eq? race 'Zerg)
         (< frame 12096) ; pro-data: < 9:00 (12096f) early/mid T1 pressure window (past 9:00 Zerg requires Lurker/Hive AoE)
         (< workers 56) ; pro-data: < 56 Drones under-saturated defense (at >= 56 Drones Zerg funds Den/Pit/Hive equalizer)
         (or (< ally-sup (* 0.75 s-safe))
             (and (>= enemy-tot-val 900.0) ; physics: >= 900 confirmed enemy push excludes stationary inject Queens
                  (< zerg-mobile-combat-sup (* 0.75 s-safe))))
         (or (>= enemy-t1-bio-gw-share 0.70) ; pro-data: >= 70% T1 Bio/Gateway flood holds Den/Pit for standing defenders
             (and enemy-bio-tank-confirmed? (>= enemy-t1-bio-gw-share 0.55))))) ; pro-data: 2-base Bio-Tank push holds Den/Pit under deficit

  (define enemy-aoe-splash-val-main
    (for/fold ([sv 0.0])
              ([es (in-list '(archon high-templar colossus disruptor disruptor-phased
                              hellbat siege-tank siege-tank-sieged widow-mine widow-mine-burrowed
                              baneling baneling-burrowed lurker lurker-mp lurker-burrowed lurker-mp-burrowed
                              planetary-fortress))])
      (+ sv (* (ht-fl enemy-dist es 0.0)
               (exact->inexact (max 25 (enemy-combat-unit-value es)))))))
  (define theta-splash
    (clamp-fl (/ enemy-aoe-splash-val-main (max 400.0 enemy-tot-val)) 0.0 1.0)) ; physics: continuous enemy AoE/anti-light splash share
  (define e-stalker-share-main
    (if (> enemy-tot-val 0.0)
        (/ (* (ht-fl enemy-dist 'stalker 0.0)
              (exact->inexact (max 25 (enemy-combat-unit-value 'stalker))))
           enemy-tot-val)
        0.0))
  (define zerg-anti-mass-stalker-main?
    (and (eq? race 'Zerg)
         (>= t-bases 3)
         (>= enemy-tot-val 400.0)
         (or (and (>= e-stalker-share-main 0.65)
                  (< theta-splash 0.15))
             (and (eq? enemy-race 'Protoss)
                  (>= (ht-fl enemy-dist 'stalker 0.0) 12.0) ; physics: W59-P0-2A >= 12 Blink Stalkers with Colossus splash still demands Lurker+Hive+Viper (#5185751)
                  (>= e-stalker-share-main 0.35))))) ; physics: >= 35% Stalker core alongside Colossi/Immortals

  (define cal-obs-units-pre (owm-calibrated-unit-counts owm))
  (define sum-obs-units-pre (if sum (opponent-world-summary-known-unit-counts sum) (hasheq)))
  (define (obs-enemy-unit-cnt-pre s)
    (max (if (hash? cal-obs-units-pre) (ht-fl cal-obs-units-pre s 0.0) 0.0)
         (ht-fl sum-obs-units-pre s 0.0)
         (ht-fl fp-enemy-cnts s 0.0)))
  (define fp-graviton-seen?
    (and (frame-perception? fp)
         (let* ([ag (frame-perception-ally-all-grid fp)]
                [av (spatial-grid-entries ag)])
           (for/or ([i (in-range (spatial-grid-count ag))])
             (define uh (fp-entry-unit (vector-ref av i)))
             (and (hash? uh)
                  (pair? (hash-ref uh 'buffs '()))
                  (for/or ([bf (in-list (hash-ref uh 'buffs '()))])
                    (or (memq bf '(graviton-beam gravitonbeam)) (equal? bf 28)))))))) ; sc2-constant: BuffId 28 GravitonBeam
  (define lone-unverified-phoenix-discount?
    (and (eq? enemy-race 'Protoss)
         (= (enemy-bldg-cnt 'stargate) 0)
         (= (enemy-bldg-cnt 'fleet-beacon) 0)
         (<= (obs-enemy-unit-cnt-pre 'phoenix) 1.05)
         (<= (+ (obs-enemy-unit-cnt-pre 'oracle) (obs-enemy-unit-cnt-pre 'void-ray)
                (obs-enemy-unit-cnt-pre 'voidray) (obs-enemy-unit-cnt-pre 'carrier)
                (obs-enemy-unit-cnt-pre 'tempest) (obs-enemy-unit-cnt-pre 'mothership))
             0.05)
         (> (+ (obs-enemy-unit-cnt-pre 'sentry) (obs-enemy-unit-cnt-pre 'stalker)
               (ht-fl enemy-dist 'sentry 0.0) (ht-fl enemy-dist 'stalker 0.0))
            0.0)
         (not (owm-real-phoenix-verified? owm))
         (not fp-graviton-seen?)))

  (define req-aa?
    (and (not (and lone-unverified-phoenix-discount?
                   (not capital-or-heavy-air-active?)
                   (not suspect-corner-float?)
                   (not flying-enemy-bldg?)
                   (<= (- enemy-air-val (* (ht-fl enemy-dist 'phoenix 0.0) 250.0)) 1e-6))) ; physics: 250 Phoenix value
         (or capital-or-heavy-air-active?
             suspect-corner-float?
             flying-enemy-bldg?
             scouted-zerg-fast-lair-or-spire?
             (and (not enemy-bio-tank-confirmed?)
                  (or (owm-control-signals-requires-anti-air? sig)
                      (and sum (opponent-world-summary-requires-anti-air? sum))))
             (and ts (> (threat-summary-air-combat-cnt ts) 0)))))

  (define enemy-reaper-cnt-main
    (max (ht-fl enemy-dist 'reaper 0.0) (obs-enemy-unit-cnt-pre 'reaper)))
  (define early-mass-reaper-threat?
    (and (< frame 8064) ; pro-data: W57-P0-3 < 6:00 (8064f @ 22.4fps) early mass-Reaper pressure window (#5185191)
         (>= enemy-reaper-cnt-main 3.0))) ; physics: >= 3 confirmed Reapers require immediate home CyberCore/Battery/Stalker or Hellion/Cyclone or Queen/Ling/Roach
  (define enemy-tempest-cnt-main
    (max (ht-fl enemy-dist 'tempest 0.0) (obs-enemy-unit-cnt-pre 'tempest)))
  (define enemy-cap-air-sup-main
    (+ (* 4.0 enemy-tempest-cnt-main) ; sc2-constant: 4.0 supply per Tempest
       (* 6.0 (max (ht-fl enemy-dist 'carrier 0.0) (obs-enemy-unit-cnt-pre 'carrier))) ; sc2-constant: 6.0 supply per Carrier
       (* 6.0 confirmed-bc-cnt-main) ; sc2-constant: 6.0 supply per Battlecruiser
       (* 4.0 (max (+ (ht-fl enemy-dist 'brood-lord 0.0) (ht-fl enemy-dist 'broodlord 0.0))
                   (+ (obs-enemy-unit-cnt-pre 'brood-lord) (obs-enemy-unit-cnt-pre 'broodlord)))) ; sc2-constant: 4.0 supply per Brood Lord
       (* 8.0 (max (ht-fl enemy-dist 'mothership 0.0) (obs-enemy-unit-cnt-pre 'mothership))))) ; sc2-constant: 8.0 supply per Mothership
  (define terran-heavy-cap-air-main?
    (and (eq? race 'Terran)
         (>= enemy-cap-air-sup-main 12.0))) ; physics: W57-P0-1 >= 12 supply capital air activates Thor HIP + multi-Starport Viking surge
  (define thor-target-sup-main
    (if terran-heavy-cap-air-main?
        (clamp-fl (* 1.50 enemy-cap-air-sup-main) 18.0 60.0) ; physics: smooth supply-proportional Thor target (~36-60 sup / 6-10 Thors at >= 24 cap-air sup)
        0.0))
  (define enemy-terran-cvw-mech-sup-main
    (if (eq? enemy-race 'Terran)
        (+ (* 3.0 (max (ht-fl enemy-dist 'cyclone 0.0) (obs-enemy-unit-cnt-pre 'cyclone))) ; sc2-constant: 3.0 supply per Cyclone
           (* 2.0 (max (+ (ht-fl enemy-dist 'viking-fighter 0.0) (ht-fl enemy-dist 'viking 0.0) (ht-fl enemy-dist 'viking-assault 0.0))
                       (+ (obs-enemy-unit-cnt-pre 'viking-fighter) (obs-enemy-unit-cnt-pre 'viking) (obs-enemy-unit-cnt-pre 'viking-assault)))) ; sc2-constant: 2.0 supply per Viking
           (* 2.0 (max (+ (ht-fl enemy-dist 'widow-mine 0.0) (ht-fl enemy-dist 'widow-mine-burrowed 0.0))
                       (+ (obs-enemy-unit-cnt-pre 'widow-mine) (obs-enemy-unit-cnt-pre 'widow-mine-burrowed))))) ; sc2-constant: 2.0 supply per Widow Mine
        0.0))
  (define enemy-terran-thor-cnt-main
    (if (eq? enemy-race 'Terran)
        (max (+ (ht-fl enemy-dist 'thor 0.0) (ht-fl enemy-dist 'thor-ap 0.0))
             (+ (obs-enemy-unit-cnt-pre 'thor) (obs-enemy-unit-cnt-pre 'thor-ap)))
        0.0))
  (define enemy-terran-vik-cnt-main
    (if (eq? enemy-race 'Terran)
        (max (+ (ht-fl enemy-dist 'viking-fighter 0.0) (ht-fl enemy-dist 'viking 0.0) (ht-fl enemy-dist 'viking-assault 0.0))
             (+ (obs-enemy-unit-cnt-pre 'viking-fighter) (obs-enemy-unit-cnt-pre 'viking) (obs-enemy-unit-cnt-pre 'viking-assault)))
        0.0))
  (define pvt-cvw-mech-main?
    (and (eq? race 'Protoss)
         (eq? enemy-race 'Terran)
         (or (>= enemy-terran-thor-cnt-main 3.0) ; physics: W59-P0-2D >= 3 Thors shreds Void Rays even with BCs (#5185284)
             (>= enemy-terran-vik-cnt-main 8.0) ; physics: >= 8 Vikings shreds Void Rays even with BCs
             (>= enemy-terran-cvw-mech-sup-main 14.0) ; physics: >= 14.0 supply Cyclone/Viking/Mine shreds Void Rays even with BCs
             (and (< confirmed-bc-cnt-main 2.0) ; physics: W57-P1-4 < 2 BCs with Cyclone+Viking+Mine Mech suppresses Void Rays (#5185275)
                  (>= enemy-terran-cvw-mech-sup-main 8.0))))) ; physics: >= 8 supply Cyclone+Viking+WidowMine Mech
  (define enemy-stalker-cnt-main
    (max (ht-fl enemy-dist 'stalker 0.0) (obs-enemy-unit-cnt-pre 'stalker)))
  (define pvp-zero-void-ray-main?
    (and (eq? race 'Protoss)
         (eq? enemy-race 'Protoss)
         (or (>= enemy-tempest-cnt-main 4.0) ; physics: W58-P0-3C(iii) >= 4 Tempests zeroes Void Rays in PvP (#5185752)
             (>= enemy-stalker-cnt-main 12.0)))) ; physics: >= 12 Stalkers zeroes Void Rays in PvP
  (define protoss-early-reaper-or-breach-block?
    (and (eq? race 'Protoss)
         (< frame 8064) ; pro-data: W58-P0-3C(i) < 6:00 (8064f) early mass-Reaper / home-breach escrow block (#5187322/#5185198)
         (or early-mass-reaper-threat?
             (and early-inner-breach?
                  (eq? posture 'defend-rush)
                  (< ally-sup (* 0.65 (max 6.0 s-safe))))) ; governor-param: < 0.65x defender parity under < 6:00 inner rush breach
         (< (count-equivalent-units units 'stalker)
            (max 4 (inexact->exact (ceiling (* 0.65 (max 3.0 enemy-reaper-cnt-main)))))))) ; physics: hold Robo/Nexus escrow until Stalkers cover Reapers
  (define enemy-cannon-near-home?
    (and (eq? race 'Terran)
         (< frame 10752) ; pro-data: W58-P0-3C(i) < 8:00 early/midgame proxy Photon Cannon fast-track (#5187316)
         (<= r-bases 2)
         (or (and (frame-perception? fp)
                  (let ([egrid (frame-perception-enemy-all-grid fp)]
                        [ths (frame-perception-ally-ths fp)])
                    (for/or ([th (in-list ths)]
                             #:when (and (hash? th) (real? (hash-ref th 'x #f)) (real? (hash-ref th 'y #f))))
                      (fp-grid-ormap-within
                       egrid
                       (exact->inexact (hash-ref th 'x))
                       (exact->inexact (hash-ref th 'y))
                       32.0 ; physics: <= 32.0t in-base/near-base proxy Photon Cannon radius
                       (lambda (e _d2) (eq? (fp-entry-sym e) 'photon-cannon))
                       #:include-bldgs? #t))))
             (and (not (frame-perception? fp))
                  (or (eq? posture 'defend-rush) (< frame 6048)) ; pro-data: headless < 4:30 or defend-rush with confirmed Photon Cannon
                  (>= (max (ht-fl enemy-dist 'photon-cannon 0.0)
                           (exact->inexact (enemy-bldg-cnt 'photon-cannon)))
                      1.0))))) ; physics: >= 1 proxy Photon Cannon triggers Factory -> SiegeTank fast-track

  (define cloak-risk (compute-cloak-threat-posterior input))
  (define promoted-tech-rev '())
  (define STRICT-SINGLETON-TECH-BLDG-SET
    (hasheq 'spawning-pool #t 'roach-warren #t 'baneling-nest #t 'hydralisk-den #t
            'lurker-den #t 'infestation-pit #t 'ultralisk-cavern #t
            'lair #t 'hive #t 'spire #t 'greater-spire #t 'nydus-network #t
            'cybernetics-core #t 'twilight-council #t 'templar-archive #t 'dark-shrine #t
            'robotics-bay #t 'fleet-beacon #t
            'ghost-academy #t 'fusion-core #t))
  (define live-total-bldg-counts-base
    (let ([m (make-hasheq)])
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
        (for ([bl (in-list (list (frame-perception-ally-tech-bldgs fp)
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
          (hash-set! m k (max (hash-ref m k 0) (+ (ht-int rdy k 0) cnt)))))
      (define in-prog-etas-lt (macro-step-input-in-progress-etas-sec input))
      (when (hash? in-prog-etas-lt)
        (for ([(k eta-v) (in-hash in-prog-etas-lt)])
          (when (and (symbol? k) (real? eta-v) (>= eta-v 0.0))
            (define nd (lookup-sc2-tech-node k))
            (when (and nd (memq (sc2-tech-node-kind nd) '(build morph-bldg addon expand)))
              (hash-set! m k (max (hash-ref m k 0) (+ (ht-int rdy k 0) 1)))))))
      m))
  (define (live-total-bldg-counts)
    (define m (hash-copy live-total-bldg-counts-base))
    (for ([req (in-list (ledger-committed-requests ledger))])
      (when (memq (ledger-request-action-kind req) '(build morph-bldg addon expand))
        (define id (ledger-request-id req))
        (hash-set! m id (+ (hash-ref m id 0) (ledger-request-count req)))))
    (for ([rv (in-list (resource-ledger-reservations ledger))])
      (define req (ledger-reservation-req rv))
      (when (memq (ledger-request-action-kind req) '(build morph-bldg addon expand))
        (define id (ledger-request-id req))
        (hash-set! m id (+ (hash-ref m id 0) (ledger-request-count req)))))
    m)

  (define zerg-overseer-in-cd?
    (and (eq? race 'Zerg)
         (let* ([have-ov (count-equivalent-units units 'overseer)]
                [etas-ov (macro-step-input-in-progress-etas-sec input)]
                [ov-in-prog (if (and (hash? etas-ov) (real? (hash-ref etas-ov 'overseer #f))) 1 0)]
                [pr (hash-ref *detector-loss-cooldown-table* st (vector 0 0 0))]
                [pc (if (vector? pr) (vector-ref pr 0) (car pr))]
                [plf0 (if (vector? pr) (vector-ref pr 1) (cdr pr))]
                [pcl0 (if (vector? pr) (vector-ref pr 2) 0)]
                [plf (if (< frame plf0) 0 plf0)]
                [pcl (if (< frame plf0) 0 pcl0)]
                [sdl (max 0 (- pc have-ov))]
                [llf (if (> sdl 0) frame plf)]
                [td (max (+ pcl sdl)
                         (max 0 (- (ht-int (macro-step-input-produced-unit-counts input) 'overseer 0) have-ov)))]
                [ov-clk-cnt (confirmed-mobile-cloak-threat-cnt enemy-dist fp)]
                [zero-ov-cloak-emerg?
                 (and (= (+ have-ov ov-in-prog) 0) ; physics: W60-P0-2E zero live/in-progress Overseers bypasses cooldown vs cloak army
                      (or (>= ov-clk-cnt 3.0) ; physics: >= 3 confirmed Ghosts/DTs/Banshees/Lurkers overrides multi-death backoff (#5187484)
                          (and (>= ov-clk-cnt 2.0) (< td 2))))] ; physics: >= 2 confirmed cloak threats overrides single-death cooldown (preserves 2+ death backoff on 2-unit harass)
                [act-clk? (or (and ts (> (threat-summary-cloak-unit-cnt ts) 0))
                              (and (frame-perception? fp)
                                   (pair? (frame-perception-enemy-cloaked-or-burrowed fp))))])
           (and (not zero-ov-cloak-emerg?)
                (> llf 0)
                (<= llf frame)
                (< (- frame llf) CC-DETECTOR-REBUILD-CD-FRAMES)
                (or (>= td 2) (not act-clk?))))))

  ;; W54-P0-4B (#5186466/#5186373): Single-Authority Universal Escrow Legality Predicates
  ;; Hoisted before `try-promote-tech!` so Step 4 (`try-promote-tech!`), Step 5 upgrades, Step 6,
  ;; and `deferred-gas-res-req` ALL enforce the exact same legality gates with ZERO residual leaks!
  (define live-bio-sup-med-cc
    (+ (count-equivalent-units units 'marine)
       (* 2 (count-equivalent-units units 'marauder))
       (* 2 (count-equivalent-units units 'ghost))))
  ;; W50-P1-4 + W52-P0-1 (#5185646/#5186383): Continuous Bio-support Medivac supply parity (ZERO arbitrary integer caps!)
  ;; ~1 Medivac (2 supply) per 10 Bio supply (`0.20 * ally_bio_sup` -> 4-6 Medivacs for 40-60 Bio), saturating cleanly past ratio.
  (define medivac-target-sup-main
    (if (< live-bio-sup-med-cc 4) ; physics: < 4 Bio supply needs no Medivac healing fleet
        0.0
        (max (if (and (memq 'stimpack r-upgs) (>= live-bio-sup-med-cc 10)) 4.0 2.0) ; physics: 1-2 Medivacs anchor initial Stim Bio
             (* 0.20 (exact->inexact live-bio-sup-med-cc))))) ; physics: ~1 Medivac (2 sup) per 10 Bio supply
  (define ally-medivac-sup-main
    (* 2.0 (exact->inexact (count-equivalent-units units 'medivac)))) ; sc2-constant: 2.0 supply per Medivac
  ;; W49-OPEN-4: Continuous threat-proportional Terran Ghost supply target (#5185023)
  (define enemy-ghost-hv-sup-main (enemy-ghost-high-value-threat-sup enemy-dist))
  (define enemy-sb-cnt-main
    (if (eq? enemy-race 'Protoss)
        (max (ht-fl enemy-dist 'shield-battery 0.0)
             (exact->inexact (if sum (ht-int (opponent-world-summary-known-bldg-counts sum) 'shield-battery 0) 0))
             (exact->inexact (if (frame-perception? fp) (fp-enemy-count fp 'shield-battery) 0)))
        0.0))
  (define tvp-ghost-emp-sup-main
    (if (eq? enemy-race 'Protoss)
        (+ (* 2.0 (ht-fl enemy-dist 'zealot 0.0)) ; sc2-constant: 2.0 supply per Zealot
           (* 2.0 (ht-fl enemy-dist 'stalker 0.0)) ; sc2-constant: 2.0 supply per Stalker
           (* 4.0 (ht-fl enemy-dist 'immortal 0.0)) ; sc2-constant: 4.0 supply per Immortal
           (* 6.0 (ht-fl enemy-dist 'carrier 0.0)) ; sc2-constant: 6.0 supply per Carrier
           (* 2.0 (ht-fl enemy-dist 'sentry 0.0)) ; sc2-constant: 2.0 supply per Sentry
           (* 2.0 enemy-sb-cnt-main)) ; physics: Shield Battery EMP energy-drain equivalent
        0.0))
  (define mass-queen-ghost-sup-main
    (if (>= (ht-fl enemy-dist 'queen 0.0) 5.0) (* 2.0 (ht-fl enemy-dist 'queen 0.0)) 0.0)) ; sc2-constant: 2.0 supply per mass Transfuse Queen
  (define ghost-target-sup-main
    (max (if tvp-ghost-emp-triggered? 8.0 0.0) ; physics: W60-P0-2B >= 4 Ghosts (8.0 sup floor, scaling to 4..8 Ghosts) vs TvP EMP targets
         (+ (* 0.55 enemy-ghost-hv-sup-main) ; physics: proportional Ghost supply vs HT/Infestor/Viper/Lurker/Ultra/Archon/BL
            (* 0.22 tvp-ghost-emp-sup-main) ; physics: TvP EMP shield-strip complement
            (* 0.22 mass-queen-ghost-sup-main) ; physics: mass-Queen Steady Targeting complement
            (if tvp-templar-or-ghost-ready? 4.0 0.0)))) ; physics: 2-Ghost EMP opener when TemplarArchive/GhostAcademy active in TvP
  (define ally-ghost-sup-main
    (* 2.0 (exact->inexact (count-equivalent-units units 'ghost)))) ; sc2-constant: 2.0 supply per Ghost
  ;; W52-P0-1 (#5186383/#5186448): Battlecruiser escrow legality (eliminates 36..62-tick sav=battlecruiser lock).
  (define enemy-protoss-anti-bc-sup-main
    (if (eq? enemy-race 'Protoss)
        (enemy-protoss-anti-bc-threat-sup enemy-dist)
        0.0))
  (define protoss-anti-bc-heavy?
    (and (eq? enemy-race 'Protoss)
         (>= enemy-protoss-anti-bc-sup-main 10.0))) ; physics: >= 10.0 weighted HT/VoidRay/Tempest/Stalker anti-BC threat
  (define (battlecruiser-escrow-legal?)
    (and (eq? race 'Terran)
         (not protoss-anti-bc-heavy?)
         (not (and (eq? enemy-race 'Protoss) (eq? posture 'anti-turtle))) ; physics: never anti-turtle BC escrow vs Protoss
         (tech-prereqs-ready? 'battlecruiser rdy units r-upgs) ; physics: all BC tech prereqs must be READY
         (> (count-equivalent-structures rdy 'fusion-core) 0) ; physics: ready Fusion Core required
         (> (count-equivalent-structures rdy 'starport-techlab) 0) ; physics: ready Starport TechLab required
         (> (ledger-open-slot-count ledger 'starport-techlab) 0) ; physics: open idle Starport TechLab slot required
         (>= (resource-ledger-avail-supply ledger) 6) ; sc2-constant: 6 supply required for Battlecruiser
         (>= (resource-ledger-avail-gas ledger) 225) ; physics: >= 225G (>= 75% of 300G BC) prevents 36-62 tick gas-starve lock
         (not (and (>= live-bio-sup-med-cc 40)
                   (< ally-medivac-sup-main (* 0.70 medivac-target-sup-main)))))) ; physics: protect Bio Medivac heal floor
  ;; W49-OPEN-4 + W51-P1-5 + W54-P0-4B (#5186373): Close residual 95-tick sav=ghost leak strictly to 0!
  (define (ghost-escrow-legal?)
    (and (eq? race 'Terran)
         (or (>= enemy-ghost-hv-sup-main 10.0) ; physics: >= 10.0 enemy HV spellcaster/Armored-psionic supply required before Ghost escrow
             tvp-ghost-emp-triggered?) ; physics: W60-P0-2B TvP HT/Archon/Battery/Shield-Ball EMP trigger allows ready-bank Ghost priority (zero gas-wait!)
         (tech-prereqs-ready? 'ghost rdy units r-upgs) ; physics: all Ghost tech prereqs must be READY
         (> (count-equivalent-structures rdy 'ghost-academy) 0) ; physics: ready Ghost Academy required
         (> (count-equivalent-structures rdy 'barracks-techlab) 0) ; physics: ready Barracks TechLab required
         (> (ledger-open-slot-count ledger 'barracks-techlab) 0) ; physics: open idle Barracks TechLab slot required
         (>= (resource-ledger-avail-supply ledger) 2) ; sc2-constant: 2 supply required for Ghost
         (> (- ghost-target-sup-main ally-ghost-sup-main) 0.5) ; physics: positive threat-proportional Ghost supply deficit
         (>= (resource-ledger-avail-gas ledger) 125))) ; sc2-constant: >= 125G Ghost Vespene ALREADY in bank (zero waiting on gas!)
  ;; W54-P0-4B (#5186466): Universal Upgrade-Escrow Legality Gate.
  ;; NEVER emit `sav=<upgrade>` unless owning upgrade structure is READY with open idle slot (> 0),
  ;; all upgrade prerequisites are READY, AND avail-gas >= 0.65 * upg_gas_cost!
  (define (upgrade-escrow-legal? up-sym u-slot u-node)
    (define upg-gas (if u-node (step-cmd-gas-cost up-sym u-node) 0))
    (define zerg-3base-evo-pair-gas-ok?
      (and (eq? race 'Zerg)
           (eq? u-slot 'evolution-chamber)
           (eq? up-sym 'zerg-ground-armor-2) ; physics: 225G +2 Carapace pairing active +2 Weapons needs lower than 146G (65%) threshold under combat drain
           (or (memq 'zerg-missile-weapons-2 r-upgs) (memq 'zerg-missile-weapons-2 p-upgs)
               (memq 'zerg-melee-weapons-2 r-upgs) (memq 'zerg-melee-weapons-2 p-upgs))
           (>= r-bases 3) ; pro-data: >= 3 ready bases with active gas mining sustains open-Evo +2 Carapace pairing
           (>= workers 38) ; pro-data: >= 38w 3-base Zerg economy avoids gas-starve lock
           (>= (resource-ledger-g-rate-sec ledger) 5.0) ; physics: >= 5.0 G/s funds 225G in <= 30s
           (>= (resource-ledger-avail-gas ledger)
               (inexact->exact (ceiling (* 0.35 (exact->inexact upg-gas))))))) ; physics: >= 35% (79G) prevents Step-6 drain starving paired +2 Carapace without <=65G deadlock
    (define gas-65-ok?
      (or (<= upg-gas 0)
          zerg-3base-evo-pair-gas-ok?
          (>= (resource-ledger-avail-gas ledger)
              (inexact->exact (ceiling (* 0.65 (exact->inexact upg-gas))))))) ; physics: >= 65% of upgrade gas cost prevents 111-tick gas-starve lock
    (and u-node
         (eq? (tech-node-action-kind u-node) 'research)
         (> (ledger-open-slot-count ledger u-slot) 0) ; physics: owning upgrade structure must be READY with an open idle slot (> 0)
         (tech-prereqs-ready? up-sym rdy units r-upgs) ; physics: all upgrade prerequisites must be READY
         gas-65-ok?))

  (define (try-promote-tech! target-sym tier reason)
    (define eff-tot (live-total-bldg-counts))
    (unless (tech-satisfied? target-sym rdy eff-tot units r-upgs p-upgs 1)
      (define-values (raw-act-sym _missing)
        (resolve-prereq-chain target-sym rdy eff-tot units r-upgs p-upgs))
      (define reactor-lock-pfac? #f)
      ;; Reactor-Lock Expansion Law: when `raw-act-sym` is a TechLab (`factory-techlab`,
      ;; `barracks-techlab`, `starport-techlab`) and EVERY existing parent facility already
      ;; carries a Reactor (`tot_fac <= tot_rx + tot_tl` with `tot_tl == 0`), `'*-bare` has 0
      ;; slots forever until a 2nd parent facility is built! Promote the parent facility (`<= 3`).
      (define defer-ftl-reaper-cc?
        (or (and early-tvp-3gate-chargelot-main?
                 (eq? raw-act-sym 'engineering-bay)) ; physics: W62-P0-2D suppress EngineeringBay during < 5:00 3-Gate Chargelot rush (#5189896)
            (and (eq? raw-act-sym 'factory-techlab)
                 (<= frame 9408) ; pro-data: <= 7:00 anti-Reaper Hellion stabilization window
                 (>= (ht-fl enemy-dist 'reaper 0.0) 2.0) ; pro-data: >= 2 Reapers require Hellions before Factory TechLab
                 (< (+ (count-equivalent-units units 'hellion)
                       (count-equivalent-units units 'hellbat)
                       (count-equivalent-units units 'siege-tank))
                    3)) ; physics: >= 3 Factory defenders before locking lone Factory on TechLab
            (and (eq? race 'Protoss)
                 (eq? enemy-race 'Terran)
                 (< (count-equivalent-structures eff-tot 'gateway) 2) ; pro-data: < 2 Gateways in PvT forbids simultaneous Twilight + Robo
                 (or (and (eq? raw-act-sym 'twilight-council)
                          (> (count-equivalent-structures eff-tot 'robotics-facility) 0))
                     (and (eq? raw-act-sym 'robotics-facility)
                          (> (count-equivalent-structures eff-tot 'twilight-council) 0)
                          (< cloak-risk CC-DETECTOR-URGENT-THRESH)))) ; physics: urgent >= 0.75 cloak threat allows Robo for Observer
            (and (eq? race 'Protoss)
                 (eq? raw-act-sym 'twilight-council)
                 (> (count-equivalent-structures rdy 'robotics-facility) 0)
                 (= (count-equivalent-units units 'immortal) 0) ; physics: fund Immortal #1 before 100G Twilight vs Marauders
                 (< (resource-ledger-avail-gas ledger) 225)
                 (> enemy-tot-val 0.0)
                 (>= (/ (* (ht-fl enemy-dist 'marauder 0.0) 125.0) enemy-tot-val) 0.25))
            (and (eq? race 'Zerg)
                 (memq raw-act-sym '(infestation-pit hive greater-spire))
                 (> (count-equivalent-structures rdy 'spire) 0)
                 (< (count-equivalent-units units 'corruptor) 6) ; physics: first 6 Corruptors from ready Spire before 100M/100G Pit/Hive
                 (or (< (resource-ledger-avail-gas ledger) 350) ; physics: < 350G preserves 200G Corruptor pair + 100-150G Pit/Hive
                     (< (resource-ledger-avail-min ledger) 450)) ; physics: < 450M preserves 300M Corruptor pair + 100-150M Pit/Hive
                 (>= (+ (ht-fl enemy-dist 'tempest 0.0)
                        (ht-fl enemy-dist 'carrier 0.0)
                        (ht-fl enemy-dist 'battlecruiser 0.0)
                        (ht-fl enemy-dist 'brood-lord 0.0))
                     2.0))
            (and (eq? race 'Zerg)
                 (not (eq? enemy-race 'Zerg))
                 (not (and zerg-anti-mass-stalker-main? (memq raw-act-sym '(lurker-den infestation-pit hive)))) ; physics: W59-P0-2A keep ZvP Lurker+Hive active vs Blink Stalker+Colossus (#5185751)
                 (not (and zvt-heavy-tank-hive-escalation? (memq raw-act-sym '(infestation-pit hive)))) ; physics: W55-P0-1C >= 6 Siege Tanks past 9:00 never defers Hive behind +2 Evo
                 (memq raw-act-sym '(lurker-den ultralisk-cavern infestation-pit hive))
                 (or (> (ledger-open-slot-count ledger 'evolution-chamber) 0) ; physics: >= 1 idle Evolution Chamber waiting for +2
                     (>= (count-equivalent-structures rdy 'evolution-chamber) 2)) ; physics: dual-Evo +2/+2 stagger handoff
                 (> (count-equivalent-structures rdy 'lair) 0)
                 (>= r-bases 3) ; pro-data: >= 3 bases Zerg starts +2 pair on Evolution Chambers before 150G Hive/Den
                 (< air-share 0.35) ; physics: < 35% enemy air share
                 (< (resource-ledger-avail-gas ledger) 375) ; physics: 375G = 225G Lair +2 upgrade + 150G Hive/Den
                 (let ([any-w1? (or (memq 'zerg-melee-weapons-1 r-upgs) (memq 'zerg-missile-weapons-1 r-upgs))]
                       [any-w2? (or (memq 'zerg-melee-weapons-2 r-upgs) (memq 'zerg-melee-weapons-2 p-upgs)
                                    (memq 'zerg-missile-weapons-2 r-upgs) (memq 'zerg-missile-weapons-2 p-upgs))]
                       [arm1? (or (memq 'zerg-ground-armor-1 r-upgs) (memq 'zerg-ground-armor-1 p-upgs))]
                       [arm2? (or (memq 'zerg-ground-armor-2 r-upgs) (memq 'zerg-ground-armor-2 p-upgs))])
                   (if (> (ledger-open-slot-count ledger 'evolution-chamber) 0)
                       (or (and any-w1? (not any-w2?))
                           (and (memq 'zerg-ground-armor-1 r-upgs) (not arm2?)))
                       (and (or any-w2? arm2?)
                            (or (and any-w1? (not any-w2?))
                                (and arm1? (not arm2?)))))))))
      (define (terran-addon-parent-status addon-sym)
        (define pfac
          (case addon-sym
            [(factory-techlab factory-reactor)   'factory]
            [(barracks-techlab barracks-reactor) 'barracks]
            [(starport-techlab starport-reactor) 'starport]
            [else #f]))
        (if (not pfac)
            (values #f 0 0 0 0 #f)
            (let* ([tl-sym (string->symbol (string-append (symbol->string pfac) "-techlab"))]
                   [rx-sym (string->symbol (string-append (symbol->string pfac) "-reactor"))]
                   [bare-slot (string->symbol (string-append (symbol->string pfac) "-bare"))]
                   [open-ht (resource-ledger-open-slots ledger)]
                   [rdy-pfac (count-equivalent-structures rdy pfac)]
                   [tot-pfac (count-equivalent-structures eff-tot pfac)]
                   [tot-tl (count-equivalent-structures eff-tot tl-sym)]
                   [tot-rx (ht-int eff-tot rx-sym 0)]
                   [slot-implied-tl (ht-int open-ht tl-sym 0)]
                   [slot-implied-rx (inexact->exact (ceiling (/ (exact->inexact (ht-int open-ht rx-sym 0)) 2.0)))]
                   [fp-attached (count-fp-terran-attached-parents fp pfac)]
                   [eff-attached (max (+ tot-tl tot-rx) (+ slot-implied-tl slot-implied-rx) fp-attached)]
                   [bare-open (if (hash-has-key? open-ht bare-slot) (ht-int open-ht bare-slot 0) -1)]
                   [rdy-free-bare (if (>= bare-open 0) bare-open (max 0 (- rdy-pfac eff-attached)))]
                   [free-addonless (max (max 0 bare-open) (max 0 (- tot-pfac eff-attached)))]
                   [swap-donor?
                    (for/or ([r (in-list (ledger-committed-requests ledger))])
                      (and (eq? (ledger-request-action-kind r) 'swap-addon)
                           (eq? (ledger-request-id r) addon-sym)))])
              (values pfac tot-pfac rdy-pfac rdy-free-bare free-addonless swap-donor?))))
      (define act-sym
        (if defer-ftl-reaper-cc?
            #f
            (case raw-act-sym
              [(factory-techlab factory-reactor barracks-techlab barracks-reactor starport-techlab starport-reactor)
               (define-values (pfac tot-pfac _rdy-pfac _rdy-free free-addonless swap-donor?)
                 (terran-addon-parent-status raw-act-sym))
               (define have-wanted-addon (count-equivalent-structures eff-tot raw-act-sym))
               (cond
                 [(and (> tot-pfac 0) (= free-addonless 0) swap-donor?)
                  #f] ; physics: legal swap-addon already committed; do not escrow deadlocked bare-slot addon
                 [(and (> tot-pfac 0) (= free-addonless 0)
                       (= have-wanted-addon 0)
                       (< tot-pfac 3) ; physics: unlock missing addon via new parent facility while < 3 facilities in family
                       (or handoff-active? (>= r-bases 2) (>= workers 20))) ; pro-data: >= 20w or >= 2 bases redirects addon-locked parent to new parent facility
                  (set! reactor-lock-pfac? #t)
                  pfac]
                 [(and (> tot-pfac 0) (= free-addonless 0))
                  #f] ; physics: 0 ready/constructing addon-less parents exist; never escrow deadlocked addon
                 [else raw-act-sym])]
              [else raw-act-sym])))
      ;; Single-T3 Focus (`#5181120` & `#5181122`): never simultaneously start BOTH `ultralisk-cavern`
      ;; AND `greater-spire` (600M/650G dual-T3 sink with 0 T3 units) until the first T3 branch has
      ;; fielded >= 3 T3 units (`ultralisk` or `brood-lord`) or `avail-gas >= 700`.
      (define prod-u-t3 (macro-step-input-produced-unit-counts input))
      (define fielded-ultras-t3
        (max (count-equivalent-units units 'ultralisk) (ht-int prod-u-t3 'ultralisk 0)))
      (define fielded-bls-t3
        (max (count-equivalent-units units 'brood-lord) (ht-int prod-u-t3 'brood-lord 0)))
      (define have-ucav-t3? (> (count-equivalent-structures eff-tot 'ultralisk-cavern) 0))
      (define have-gspire-t3? (> (count-equivalent-structures eff-tot 'greater-spire) 0))
      (define prefer-bl-first-t3?
        (and zerg-hive-broodlord-escalation?
             (or entrenched-fort-siege-line?
                 (>= entrenched-gnd-siege-anchors-cnt 4.0) ; physics: >= 4 SiegeTanks/Colossi/Disruptors/Immortals demand BroodLord first
                 (>= (ht-fl comp-mix 'brood-lord 0.0) (ht-fl comp-mix 'ultralisk 0.0)))))
      (define zerg-primary-gnd-caster-active?
        (or (>= (count-equivalent-units units 'lurker) 3) ; physics: >= 3 active Lurkers (9 supply) establishes Lair ground siege
            (>= (count-equivalent-units units 'ultralisk) 2) ; physics: >= 2 active Ultralisks (12 supply) establishes Hive ground anchor
            (>= (count-equivalent-units units 'viper) 2))) ; physics: >= 2 active Vipers establishes Hive caster control
      (define enemy-liberator-fleet-t3?
        (>= (+ (ht-fl enemy-dist 'liberator 0.0) (ht-fl enemy-dist 'liberator-ag 0.0)) 3.0)) ; physics: >= 3 Liberators forms combat air fleet
      (define zerg-low-air-spire-deferred?
        (and (eq? race 'Zerg)
             (eq? act-sym 'spire)
             (not zerg-hive-broodlord-escalation?)
             (not zvt-heavy-tank-hive-escalation?) ; physics: W55-P0-1C >= 6 Siege Tanks past 9:00 requires Spire -> Greater Spire
             (not zvp-corruptor-floor-active?) ; physics: W55-P0-1C >= 3 Colossus/Tempest/VoidRay/Carrier requires Spire for 1.5x Corruptor floor
             (or zerg-low-share-air-harass-main? ; physics: < 25% harass air + >= 70% ground relies on Queens/Hydras/Spores, not Spire
                 (and (< air-share 0.15) ; physics: < 15% enemy combat air share defers Spire gas fragmentation
                      (>= enemy-tot-val 300.0) ; physics: >= 300 confirmed enemy ground army value
                      (not cap-air-now?)
                      (not enemy-liberator-fleet-t3?)
                      (not suspect-corner-float?)
                      (not enemy-ths-cleared?)
                      (< (resource-ledger-avail-gas ledger) 500) ; physics: < 500G preserves Vespene for Lurker/Viper/Ultralisk branch
                      (not zerg-primary-gnd-caster-active?)))))
      (define zerg-dual-t3-focus-blocked?
        (and (eq? race 'Zerg)
             (< (resource-ledger-avail-gas ledger) 700) ; physics: >= 700G surplus allows dual-T3 transition
             (cond
               [(eq? act-sym 'ultralisk-cavern)
                (or (and have-gspire-t3? (< fielded-bls-t3 3)) ; physics: field >= 3 Brood Lords before starting Ultralisk Cavern
                    (and (not have-ucav-t3?) (not have-gspire-t3?) prefer-bl-first-t3?))]
               [(or (eq? act-sym 'greater-spire)
                    (and (eq? act-sym 'spire)
                         (memq target-sym '(greater-spire brood-lord))
                         (not req-aa?)
                         (not sig-air-threat?)))
                (and have-ucav-t3?
                     (< fielded-ultras-t3 3)
                     (not (and zerg-hive-broodlord-escalation?
                               entrenched-fort-siege-line?
                               (> (count-equivalent-structures rdy 'spire) 0))))] ; physics: ready Spire morphs GreaterSpire vs heavy Tank/PF fort line
               [else #f])))
      (define have-hden-aa? (> (count-equivalent-structures eff-tot 'hydralisk-den) 0))
      (define have-spire-aa?
        (> (+ (count-equivalent-structures eff-tot 'spire)
              (count-equivalent-structures eff-tot 'greater-spire))
           0))
      (define fielded-zerg-aa-cnt
        (+ (count-equivalent-units units 'hydralisk)
           (count-equivalent-units units 'mutalisk)
           (count-equivalent-units units 'corruptor)))
      (define low-econ-zerg-aa?
        (< workers (+ (* 2 SC2-IDEAL-WORKERS-PER-MINERAL-LINE) SC2-IDEAL-WORKERS-PER-GEYSER))) ; physics: < 35w 2-line + 1-geyser economy
      (define home-air-or-cloak-pressure?
        (and (or home-under-attack? imminent-home-danger?)
             (or req-aa? (>= cloak-risk CC-DETECTOR-URGENT-THRESH))))
      (define zerg-single-aa-focus-blocked?
        (and (eq? race 'Zerg)
             (< (resource-ledger-avail-gas ledger) 350) ; physics: < 350G serializes single primary AA structure
             (cond
               [(eq? act-sym 'spire)
                (or (and have-hden-aa? (or low-econ-zerg-aa? (= fielded-zerg-aa-cnt 0)))
                    (and (not have-spire-aa?)
                         low-econ-zerg-aa?
                         home-air-or-cloak-pressure?
                         (not cap-air-now?)
                         (not flying-enemy-bldg?)
                         (not suspect-corner-float?)))] ; physics: under low-econ home air/cloak attack unlock HydraDen instead of 200M/200G Spire
               [(eq? act-sym 'hydralisk-den)
                (and have-spire-aa? (or low-econ-zerg-aa? (= fielded-zerg-aa-cnt 0)))]
               [else #f])))
      (when (and act-sym
                 (not zerg-single-aa-focus-blocked?)
                 (not zerg-dual-t3-focus-blocked?)
                 (not zerg-low-air-spire-deferred?))
        (define node (lookup-sc2-tech-node act-sym))
        (define bldg-action?
          (and node (memq (tech-node-action-kind node) '(build morph-bldg addon))))
        (define overseer-first-starved-by-bldg?
          (and (eq? race 'Zerg)
               bldg-action?
               (not (memq act-sym '(lair spawning-pool spore-crawler)))
               (> (count-equivalent-structures rdy 'lair) 0)
               (= (count-equivalent-units units 'overseer) 0)
               (not zerg-overseer-in-cd?)
               (not (for/or ([rq (in-list (ledger-committed-requests ledger))])
                      (eq? (ledger-request-id rq) 'overseer)))
               (or (>= cloak-risk CC-DETECTOR-URGENT-THRESH)
                   (and (or home-under-attack? imminent-home-danger?)
                        (>= cloak-risk CC-DETECTOR-CLOAK-LO)))
               (or (< (resource-ledger-avail-gas ledger) (+ (sc2-tech-node-gas-cost node) 50)) ; physics: 50G Overseer #1 detection reserve
                   (< (resource-ledger-avail-min ledger) (+ (sc2-tech-node-min-cost node) 50))))) ; physics: 50M Overseer #1 detection reserve
        (define already-have-act?
          (cond
            [(and node (hash-ref STRICT-SINGLETON-TECH-BLDG-SET act-sym #f))
             (> (count-equivalent-structures eff-tot act-sym) 0)] ; physics: <= 1 singleton tech building
            [(and bldg-action? (not reactor-lock-pfac?))
             (> (count-equivalent-structures eff-tot act-sym) 0)] ; physics: tech prereq unlock needs <= 1; infra-scaler scales 2+
            [(and node (tech-node-true-singleton? node))
             (tech-satisfied? act-sym rdy eff-tot units r-upgs p-upgs 1)]
            [else #f]))
        (define hive-anchor-starved-by-bldg?
          (and (eq? race 'Zerg)
               (not (eq? act-sym 'greater-spire))
               (> (count-equivalent-structures rdy 'hive) 0)
               (> (ledger-open-slot-count ledger 'larva) 0)
               (or (and (> (count-equivalent-structures rdy 'ultralisk-cavern) 0)
                        (>= (ht-fl comp-mix 'ultralisk 0.0) 0.08)
                        (< (count-equivalent-units units 'ultralisk) 2)
                        (or (< (resource-ledger-avail-gas ledger) (+ (sc2-tech-node-gas-cost node) 200)) ; physics: 200G Ultralisk #1-2 reserve
                            (< (resource-ledger-avail-min ledger) (+ (sc2-tech-node-min-cost node) 300)))) ; physics: 300M Ultralisk #1-2 reserve
                   (and (> (count-equivalent-structures rdy 'infestation-pit) 0)
                        (>= (ht-fl comp-mix 'viper 0.0) 0.06)
                        (< (count-equivalent-units units 'viper) 2)
                        (< (resource-ledger-avail-gas ledger) (+ (sc2-tech-node-gas-cost node) 200)))))) ; physics: 200G Viper #1-2 reserve
        (define non-crisis-tech-starves-core-slot?
          (and bldg-action?
               (not reactor-lock-pfac?)
               (memq reason '(overdue-core-t2 handoff-tech-chain counter-unit-tech
                              upgrade-tier-enabler anti-storm-lurker-tech anti-stalker-lurker-tech
                              anti-storm-hive-tech anti-storm-ultra-tech))
               (not req-aa?)
               (not (and capital-or-heavy-air-active? (>= r-bases 3))) ; pro-data: >= 3 bases vs capital air unlocks 2nd Armory
               (or hive-anchor-starved-by-bldg?
                   (let ([hm (idle-core-tech-unit-min-headroom ledger input we-plan comp-mix
                                                               #:suppressed-units suppressed-units)])
                     (and (> hm 0)
                          (< (resource-ledger-avail-min ledger)
                             (+ hm (sc2-tech-node-min-cost node))))))))
        (define defer-step4-unit-for-gas-rich-bl?
          (and (eq? race 'Zerg)
               (not bldg-action?)
               (not (memq act-sym '(brood-lord corruptor)))
               (>= (resource-ledger-avail-gas ledger) 400) ; physics: >= 400G Vespene bank ready for gas-dense Brood Lord morph
               (< (resource-ledger-avail-min ledger) 200) ; physics: < 200M tight mineral bank on depleted patches
               (< (resource-ledger-m-rate-sec ledger) 8.0) ; physics: < 8.0 M/s depressed mineral rate
               (> (count-equivalent-structures rdy 'greater-spire) 0)
               (> (ledger-open-slot-count ledger 'corruptor) 0))) ; physics: live Corruptors ready to morph into Brood Lords in Step 6
        (when (and node
                   (not overseer-first-starved-by-bldg?)
                   (not non-crisis-tech-starves-core-slot?)
                   (not defer-step4-unit-for-gas-rich-bl?)
                   (not (memq act-sym promoted-tech-rev))
                   (not already-have-act?))
          (define slot (resolve-producer-slot-for-node ledger act-sym))
          (define addon-slot-legal?
            (if (eq? (tech-node-action-kind node) 'addon)
                (let-values ([(_pf _tp _rp rdy-free free-all swap-d?)
                              (terran-addon-parent-status act-sym)])
                  (and (> free-all 0)
                       (not swap-d?)
                       (or (> rdy-free 0)
                           (> (ledger-open-slot-count ledger slot) 0)))) ; physics: wait for constructing parent to finish before escrowing addon
                #t))
          (define act-kind (tech-node-action-kind node))
          (define unit-act? (memq act-kind '(train morph)))
          (when (and addon-slot-legal?
                     (or (not (eq? act-kind 'research))
                         (and (tech-prereqs-ready? act-sym rdy units r-upgs)
                              (> (ledger-open-slot-count ledger slot) 0)))
                     (or (not unit-act?)
                         (tech-prereqs-ready? act-sym rdy units r-upgs))) ; physics: W54-P0-4B never commit/reserve unit whose prereq is still constructing
            (define req-m (step-cmd-min-cost act-sym node))
            (define req-g (step-cmd-gas-cost act-sym node))
            (define req-s (step-cmd-supply-cost act-sym node))
            (define req
              (ledger-request act-sym
                              'counter-comp
                              tier
                              act-kind
                              req-m
                              req-g
                              req-s
                              slot
                              (tech-node-slot-duration-sec node)
                              1
                              #f
                              reason))
            (define reserve-legal-tpt?
              (and (not (eq? act-sym 'archon)) ; physics: 0M/0G Archon morph never locks resource escrow
                   (or (not (eq? act-kind 'research))
                       (upgrade-escrow-legal? act-sym slot node)) ; physics: W54-P0-4B universal upgrade escrow legality
                   (or (not (eq? act-sym 'ghost))
                       (ghost-escrow-legal?)) ; physics: W54-P0-4B close residual sav=ghost leak
                   (or (not (eq? act-sym 'battlecruiser))
                       (battlecruiser-escrow-legal?)) ; physics: W54-P0-4B close residual sav=battlecruiser leak
                   (or (not unit-act?)
                       (and (> (ledger-open-slot-count ledger slot) 0)
                            (>= (resource-ledger-avail-supply ledger) req-s))) ; physics: never reserve unit with busy slot or insufficient supply
                   (not (and (memq act-sym '(viking viking-fighter)) ; physics: never lock sav=viking-fighter when Starport busy, low gas, or AA parity >= 1.15x
                             (or (= (ledger-open-slot-count ledger slot) 0)
                                 (< (resource-ledger-avail-gas ledger) 50) ; physics: >= 50G (>= 65% of 75G Viking) prevents low-gas lock
                                 (let-values ([(_ts _ac _cs _vs _naa aa-rat _vc)
                                               (compute-terran-aa-parity-metrics enemy-dist units rdy)])
                                   (>= aa-rat 1.15)))))
                   (or (> req-m 0)
                       (> req-g 0))))
            (when (or (ledger-try-commit! ledger req)
                      (and reserve-legal-tpt?
                           (ledger-reserve! ledger req)))
              (set! promoted-tech-rev (cons act-sym promoted-tech-rev))))))))

  ;; 1c. Law C: Unconditional `'T1-core` Root Prerequisites (`spawning-pool`, `cybernetics-core`,
  ;; `warp-gate-research`, `barracks`, `orbital-command #1`, `barracks-techlab #1 + stimpack/combat-shield`)
  ;; driven continuously by affected-mass Bio upgrade ROI (`#5174561`, including post-cheese followups
  ;; once `frame >= 5376` or `workers >= 26` even before followup steps finish!).
  (define pb-cc (and (bo-front-result? bo-front) (bo-front-result-active-playbook bo-front)))
  (define cm-cc (and (bo-playbook? pb-cc) (bo-playbook-cheese-meta pb-cc)))
  (define post-opening-or-handoff?
    (or handoff-active?
        (and cm-cc
             (> (bo-cheese-meta-fallback-macro-sec cm-cc) 0.0)
             (>= (/ (exact->inexact frame) SC2-FASTER-FPS)
                 (bo-cheese-meta-fallback-macro-sec cm-cc))))) ; pro-data: post-cheese graduation unlocks root upgrades
  ;; W58-P0-3C(i) (#5187322/#5185198): Block `robotics-facility` and 2nd/3rd `nexus` escrow (pruning any
  ;; Stage 2/3 reservations or uncommitted expand locks) during < 6:00 mass-Reaper (>= 3) or inner breach.
  (when (and protoss-early-reaper-or-breach-block?
             (not (eq? posture 'defend-worker-rush)))
    (define block-syms (if (>= r-bases 1) '(robotics-facility nexus) '(robotics-facility)))
    (define kept-rs
      (filter (lambda (rv) (not (memq (ledger-request-id (ledger-reservation-req rv)) block-syms)))
              (resource-ledger-reservations ledger)))
    (when (< (length kept-rs) (length (resource-ledger-reservations ledger)))
      (define-values (_cm _cg rebuilt)
        (for/fold ([cm 0.0] [cg 0.0] [acc '()]) ([rv (in-list kept-rs)])
          (define rq (ledger-reservation-req rv))
          (define ncm (+ cm (exact->inexact (ledger-request-min-cost rq))))
          (define ncg (+ cg (exact->inexact (ledger-request-gas-cost rq))))
          (values ncm ncg (cons (ledger-reservation rq ncm ncg 0.0 (ledger-reservation-locks-slot? rv)) acc))))
      (set-resource-ledger-reservations! ledger (reverse rebuilt)))
    (when early-mass-reaper-threat?
      (define rev-ords (reverse (resource-ledger-committed-orders ledger)))
      (define kept-ords
        (for/fold ([acc '()]) ([rq (in-list rev-ords)])
          (cond
            [(and (memq (ledger-request-id rq) block-syms)
                  (memq (ledger-request-action-kind rq) '(expand build)))
             (set-resource-ledger-avail-min! ledger (+ (resource-ledger-avail-min ledger) (ledger-request-min-cost rq)))
             (set-resource-ledger-avail-gas! ledger (+ (resource-ledger-avail-gas ledger) (ledger-request-gas-cost rq)))
             acc]
            [else (cons rq acc)])))
      (set-resource-ledger-committed-orders! ledger kept-ords)))

  ;; W57-P0-3 + W58-P0-3C(i) (#5185191/#5187322): Unconditional < 6:00 Anti-Mass-Reaper Response (>= 3 Reapers).
  (when (and early-mass-reaper-threat?
             (not (eq? posture 'defend-worker-rush)))
    (define eff-tot-mr (live-total-bldg-counts))
    (define anc-mr (macro-step-input-anchors-xy input))
    (define minline-xy
      (and (hash? anc-mr)
           (or (hash-ref anc-mr 'main #f) (hash-ref anc-mr 'base #f))))
    (case race
      [(Protoss)
       (define have-gw-mr (count-equivalent-structures eff-tot-mr 'gateway))
       (define target-gw-mr (if (>= enemy-reaper-cnt-main 5.0) 3 2)) ; pro-data: W58-P0-3C(i) 2nd/3rd Gateway for nonstop anti-Reaper Stalkers
       (cond
         [(= have-gw-mr 0)
          (try-promote-tech! 'gateway 'T0-survival 'anti-mass-reaper-gateway)]
         [(= (count-equivalent-structures eff-tot-mr 'cybernetics-core) 0)
          (try-promote-tech! 'cybernetics-core 'T0-survival 'anti-mass-reaper-cybercore)]
         [(and (> (count-equivalent-structures rdy 'cybernetics-core) 0)
               (= (count-equivalent-structures eff-tot-mr 'shield-battery) 0)
               (tech-prereqs-ready? 'shield-battery rdy units r-upgs))
          (define sb-node (lookup-sc2-tech-node 'shield-battery))
          (when sb-node
            (define sb-req
              (ledger-request 'shield-battery 'counter-comp 'T0-survival 'build
                              (sc2-tech-node-min-cost sb-node) 0 0 'worker 0.0 1
                              minline-xy 'anti-mass-reaper-mineral-battery))
            (unless (ledger-try-commit! ledger sb-req)
              (ledger-reserve! ledger sb-req)))])
       (when (and (< have-gw-mr target-gw-mr)
                  (> (count-equivalent-structures eff-tot-mr 'cybernetics-core) 0)
                  (or (= (count-equivalent-structures rdy 'cybernetics-core) 0)
                      (> (count-equivalent-structures (live-total-bldg-counts) 'shield-battery) 0))
                  (or (= (ledger-open-slot-count ledger 'gateway) 0)
                      (= (count-equivalent-structures rdy 'cybernetics-core) 0)
                      (>= (resource-ledger-avail-min ledger) 275))) ; physics: 150M Gateway + 125M Stalker avoids delaying active Stalker
         (define gw-node (lookup-sc2-tech-node 'gateway))
         (when gw-node
           (define gw-req
             (ledger-request 'gateway 'counter-comp 'T0-survival 'build
                             (sc2-tech-node-min-cost gw-node) 0 0 'worker 0.0 1
                             #f 'anti-mass-reaper-gateway-surge))
           (unless (ledger-try-commit! ledger gw-req)
             (when (= have-gw-mr 1) (ledger-reserve! ledger gw-req)))))]
      [(Terran)
       (when (and (> (count-equivalent-structures rdy 'barracks) 0)
                  (= (count-equivalent-structures eff-tot-mr 'factory) 0)
                  (or (>= r-bases 2)
                      (and (>= (resource-ledger-avail-min ledger) 150) ; sc2-constant: 150M Factory cost
                           (>= (resource-ledger-avail-gas ledger) 100)))) ; sc2-constant: 100G Factory cost
         (try-promote-tech! 'factory 'T1-core 'anti-mass-reaper-factory))]
      [(Zerg)
       (define z-reaper-cheese-skip?
         (and (eq? posture 'cheese-commit)
              (< frame 5376) ; physics: offensive < 4:00 cheese-commit with unbreached Main skips defensive Spine/Warren
              (not early-inner-breach?)))
       (define z-reaper-mob-def-sup
         (+ (* 2.0 (exact->inexact (count-equivalent-units units 'queen))) ; sc2-constant: 2.0 supply per Queen
            (* 2.0 (exact->inexact (count-equivalent-units units 'roach))) ; sc2-constant: 2.0 supply per Roach
            (* 0.5 (exact->inexact (count-equivalent-units units 'zergling))))) ; sc2-constant: 0.5 supply per Zergling
       (when (and (> (count-equivalent-structures rdy 'spawning-pool) 0)
                  (not z-reaper-cheese-skip?))
         (when (and (not (tech-satisfied? 'metabolic-boost rdy tot units r-upgs p-upgs 1))
                    (tech-prereqs-ready? 'metabolic-boost rdy units r-upgs))
           (try-promote-tech! 'metabolic-boost 'T0-survival 'anti-mass-reaper-ling-speed))
         (when (and (= (count-equivalent-structures (live-total-bldg-counts) 'roach-warren) 0)
                    (>= workers 16)) ; pro-data: W58-P0-3C(i) >= 16 Drones unlocks Roach Warren vs < 6:00 mass Reapers
           (try-promote-tech! 'roach-warren 'T0-survival 'anti-mass-reaper-roach-warren))
         (when (and (= (count-equivalent-structures (live-total-bldg-counts) 'spine-crawler) 0)
                    (tech-prereqs-ready? 'spine-crawler rdy units r-upgs)
                    (>= (resource-ledger-avail-min ledger) 100) ; sc2-constant: 100M Spine Crawler mineral-line anchor
                    (or (>= (resource-ledger-avail-min ledger) 250) ; physics: >= 250M leaves >= 150M for mobile Queen/Roach/Ling defenders
                        (>= z-reaper-mob-def-sup 6.0)) ; physics: >= 6.0 mobile defender supply avoids starving mobile defense
                    (or (> (count-equivalent-structures (live-total-bldg-counts) 'roach-warren) 0)
                        (>= enemy-reaper-cnt-main 4.0)
                        (>= (resource-ledger-avail-min ledger) 200))) ; physics: 200M funds Spine without delaying Roach Warren
           (define sp-node (lookup-sc2-tech-node 'spine-crawler))
           (when sp-node
             (ledger-try-commit!
              ledger
              (ledger-request 'spine-crawler 'counter-comp 'T0-survival 'build
                              (sc2-tech-node-min-cost sp-node) 0 0 'worker 0.0 1
                              minline-xy 'anti-mass-reaper-mineral-spine)))))]))

  ;; W58-P0-3C(i) (#5187316): Terran Anti-Cannon-Rush Factory -> FactoryTechLab -> SiegeTank Fast-Track.
  (when (and enemy-cannon-near-home?
             (not (eq? posture 'defend-worker-rush)))
    (define eff-tot-cr (live-total-bldg-counts))
    (cond
      [(= (count-equivalent-structures eff-tot-cr 'barracks) 0)
       (try-promote-tech! 'barracks 'T0-survival 'anti-cannon-rush-barracks)]
      [(and (= (count-equivalent-structures eff-tot-cr 'refinery) 0)
            (< (resource-ledger-avail-gas ledger) 100)) ; sc2-constant: 100G Factory gas requirement
       (define rnode-cr (lookup-sc2-tech-node 'refinery))
       (when rnode-cr
         (define rreq-cr
           (ledger-request 'refinery 'counter-comp 'T0-survival 'build
                           (sc2-tech-node-min-cost rnode-cr) 0 0 'worker 0.0 1 #f 'anti-cannon-rush-refinery))
         (or (ledger-try-commit! ledger rreq-cr) (ledger-reserve! ledger rreq-cr)))]
      [(and (> (count-equivalent-structures rdy 'barracks) 0)
            (= (count-equivalent-structures eff-tot-cr 'factory) 0))
       (try-promote-tech! 'factory 'T0-survival 'anti-cannon-rush-factory)]
      [(and (> (count-equivalent-structures rdy 'factory) 0)
            (= (count-equivalent-structures eff-tot-cr 'factory-techlab) 0))
       (try-promote-tech! 'factory-techlab 'T0-survival 'anti-cannon-rush-factory-techlab)]
      [(and (> (count-equivalent-structures rdy 'factory-techlab) 0)
            (< (count-equivalent-units units 'siege-tank) 3) ; physics: 1..3 Sieged Tanks outrange & clear proxy Photon Cannons
            (> (ledger-open-slot-count ledger 'factory-techlab) 0))
       (try-promote-tech! 'siege-tank 'T0-survival 'anti-cannon-rush-siege-tank)]))

  ;; W61-P0-2E (#5189894): PvZ Protoss Emergency Anti-Mutalisk AA Surge.
  ;; The instant >= 1 Spire/GreaterSpire or >= 3 Mutalisks are observed/tracked, prune greedy
  ;; 3rd/4th Nexus expansion & non-AA ground tech (`robotics-bay`, `templar-archive`) and promote
  ;; `stalker` + `stargate -> phoenix` + mineral-line `photon-cannon`/`shield-battery` at T0-survival/T1-core.
  (define pvz-muta-cnt-main
    (if (and (eq? race 'Protoss) (eq? enemy-race 'Zerg))
        (max (ht-fl enemy-dist 'mutalisk 0.0)
             (ht-fl (if sum (opponent-world-summary-known-unit-counts sum) (hasheq)) 'mutalisk 0.0)
             (ht-fl fp-enemy-cnts 'mutalisk 0.0))
        0.0))
  (define pvz-anti-muta-emerg-main?
    (and (eq? race 'Protoss)
         (eq? enemy-race 'Zerg)
         (or (>= pvz-muta-cnt-main 3.0) ; physics: >= 3 Mutalisks shreds Probes & non-AA ground
             (>= (+ (enemy-bldg-cnt 'spire) (enemy-bldg-cnt 'greater-spire)) 1)))) ; physics: >= 1 Spire predicts imminent Mutalisk flock
  (define pvz-muta-aa-sup-main
    (if pvz-anti-muta-emerg-main?
        (+ (* 2.0 (exact->inexact (count-equivalent-units units 'stalker))) ; sc2-constant: 2.0 supply per Stalker
           (* 2.0 (exact->inexact (count-equivalent-units units 'phoenix))) ; sc2-constant: 2.0 supply per Phoenix
           (* 4.0 (exact->inexact (count-equivalent-units units 'archon))) ; sc2-constant: 4.0 supply per Archon
           (* 4.0 (exact->inexact (count-equivalent-units units 'void-ray)))) ; sc2-constant: 4.0 supply per Void Ray
        0.0))
  (define pvz-muta-req-aa-sup-main
    (if pvz-anti-muta-emerg-main?
        (max 14.0 (* 1.65 (* 2.0 (max 4.0 pvz-muta-cnt-main)))) ; physics: continuous 1.65x Mutalisk AA supply parity floor (>= 14 sup)
        0.0))
  (define pvz-anti-muta-aa-deficit-main?
    (and pvz-anti-muta-emerg-main?
         (or (< pvz-muta-aa-sup-main pvz-muta-req-aa-sup-main)
             (= (count-equivalent-structures (live-total-bldg-counts) 'stargate) 0))))
  (when (and pvz-anti-muta-aa-deficit-main?
             (not (eq? posture 'defend-worker-rush)))
    (define block-muta-syms
      (if (>= t-bases 2) '(robotics-bay templar-archive nexus) '(robotics-bay templar-archive))) ; physics: hold greedy 3rd/4th expansion & non-AA ground tech until AA parity
    (define kept-rs-pm
      (filter (lambda (rv) (not (memq (ledger-request-id (ledger-reservation-req rv)) block-muta-syms)))
              (resource-ledger-reservations ledger)))
    (when (< (length kept-rs-pm) (length (resource-ledger-reservations ledger)))
      (define-values (_cm _cg rebuilt-pm)
        (for/fold ([cm 0.0] [cg 0.0] [acc '()]) ([rv (in-list kept-rs-pm)])
          (define rq (ledger-reservation-req rv))
          (define ncm (+ cm (exact->inexact (ledger-request-min-cost rq))))
          (define ncg (+ cg (exact->inexact (ledger-request-gas-cost rq))))
          (values ncm ncg (cons (ledger-reservation rq ncm ncg 0.0 (ledger-reservation-locks-slot? rv)) acc))))
      (set-resource-ledger-reservations! ledger (reverse rebuilt-pm)))
    (define rev-ords-pm (reverse (resource-ledger-committed-orders ledger)))
    (define kept-ords-pm
      (for/fold ([acc '()]) ([rq (in-list rev-ords-pm)])
        (cond
          [(and (memq (ledger-request-id rq) block-muta-syms)
                (memq (ledger-request-action-kind rq) '(expand build)))
           (set-resource-ledger-avail-min! ledger (+ (resource-ledger-avail-min ledger) (ledger-request-min-cost rq)))
           (set-resource-ledger-avail-gas! ledger (+ (resource-ledger-avail-gas ledger) (ledger-request-gas-cost rq)))
           acc]
          [else (cons rq acc)])))
    (set-resource-ledger-committed-orders! ledger kept-ords-pm)
    (define eff-tot-pm (live-total-bldg-counts))
    (cond
      [(= (count-equivalent-structures eff-tot-pm 'gateway) 0)
       (try-promote-tech! 'gateway 'T0-survival 'pvz-anti-muta-gateway)]
      [(= (count-equivalent-structures eff-tot-pm 'cybernetics-core) 0)
       (try-promote-tech! 'cybernetics-core 'T0-survival 'pvz-anti-muta-cybercore)]
      [(= (count-equivalent-structures eff-tot-pm 'stargate) 0)
       (try-promote-tech! 'stargate 'T0-survival 'pvz-anti-muta-stargate)]
      [(and (= (count-equivalent-structures eff-tot-pm 'stargate) 1)
            (>= r-bases 2)
            (>= pvz-muta-cnt-main 6.0) ; physics: >= 6 Mutalisks warrants 2nd Stargate for continuous Phoenix production
            (> (count-equivalent-structures rdy 'cybernetics-core) 0))
       (try-promote-tech! 'stargate 'T1-core 'pvz-anti-muta-stargate2)])
    (when (and (> (count-equivalent-structures rdy 'stargate) 0)
               (> (ledger-open-slot-count ledger 'stargate) 0))
      (define phx-nd (lookup-sc2-tech-node 'phoenix))
      (when phx-nd
        (define phx-req
          (ledger-request 'phoenix 'counter-comp 'T0-survival 'train
                          (sc2-tech-node-min-cost phx-nd) (sc2-tech-node-gas-cost phx-nd)
                          (sc2-tech-node-supply-cost phx-nd) 'stargate
                          (tech-node-slot-duration-sec phx-nd) 1 #f 'pvz-anti-muta-phoenix))
        (unless (ledger-try-commit! ledger phx-req)
          (when (<= (length (resource-ledger-reservations ledger)) 1)
            (ledger-reserve! ledger phx-req)))))
    (when (and (> (count-equivalent-structures rdy 'cybernetics-core) 0)
               (< pvz-muta-aa-sup-main pvz-muta-req-aa-sup-main))
      (define stk-slot (resolve-producer-slot-for-node ledger 'stalker))
      (define stk-nd (lookup-sc2-tech-node 'stalker))
      (when (and stk-nd (> (ledger-open-slot-count ledger stk-slot) 0))
        (define stk-req
          (ledger-request 'stalker 'counter-comp 'T0-survival (tech-node-action-kind stk-nd)
                          (sc2-tech-node-min-cost stk-nd) (sc2-tech-node-gas-cost stk-nd)
                          (sc2-tech-node-supply-cost stk-nd) stk-slot
                          (tech-node-slot-duration-sec stk-nd) 1 #f 'pvz-anti-muta-stalker))
        (unless (ledger-try-commit! ledger stk-req)
          (when (<= (length (resource-ledger-reservations ledger)) 1)
            (ledger-reserve! ledger stk-req))))))

  ;; W63-P0-2 (#5190006): Defer greedy 3rd CC during early < 5:45 TvP 3-Gate Chargelot rush until
  ;; Terran meets defensive Barracks (>= 3), Factory (>= 1), and Bunker (>= 1) floor.
  (when (and early-tvp-3gate-chargelot-main?
             (not (eq? posture 'defend-worker-rush))
             (>= t-bases 2)) ; pro-data: never block Natural 2nd CC; defer greedy 3rd+ CC only
    (define eff-tot-chg (live-total-bldg-counts))
    (define tvp-3gate-def-floor-met?
      (and (>= (count-equivalent-structures eff-tot-chg 'barracks) 3) ; pro-data: >= 3 Barracks Bio backbone
           (>= (count-equivalent-structures eff-tot-chg 'factory) 1) ; pro-data: >= 1 Factory for Widow Mines
           (>= (count-equivalent-structures eff-tot-chg 'bunker) 1))) ; physics: >= 1 front Bunker anchors Natural choke
    (unless tvp-3gate-def-floor-met?
      (define kept-rs-chg
        (filter (lambda (rv)
                  (define rq (ledger-reservation-req rv))
                  (not (and (eq? (ledger-request-id rq) 'command-center)
                            (eq? (ledger-request-action-kind rq) 'expand))))
                (resource-ledger-reservations ledger)))
      (when (< (length kept-rs-chg) (length (resource-ledger-reservations ledger)))
        (define-values (_cm _cg rebuilt-chg)
          (for/fold ([cm 0.0] [cg 0.0] [acc '()]) ([rv (in-list kept-rs-chg)])
            (define rq (ledger-reservation-req rv))
            (define ncm (+ cm (exact->inexact (ledger-request-min-cost rq))))
            (define ncg (+ cg (exact->inexact (ledger-request-gas-cost rq))))
            (values ncm ncg (cons (ledger-reservation rq ncm ncg 0.0 (ledger-reservation-locks-slot? rv)) acc))))
        (set-resource-ledger-reservations! ledger (reverse rebuilt-chg)))
      (define rev-ords-chg (reverse (resource-ledger-committed-orders ledger)))
      (define kept-ords-chg
        (for/fold ([acc '()]) ([rq (in-list rev-ords-chg)])
          (cond
            [(and (eq? (ledger-request-id rq) 'command-center)
                  (eq? (ledger-request-action-kind rq) 'expand))
             (set-resource-ledger-avail-min! ledger (+ (resource-ledger-avail-min ledger) (ledger-request-min-cost rq)))
             (set-resource-ledger-avail-gas! ledger (+ (resource-ledger-avail-gas ledger) (ledger-request-gas-cost rq)))
             acc]
            [else (cons rq acc)])))
      (set-resource-ledger-committed-orders! ledger kept-ords-chg)
      (when (and (= (count-equivalent-structures eff-tot-chg 'factory) 0)
                 (> (count-equivalent-structures rdy 'barracks) 0))
        (try-promote-tech! 'factory 'T1-core 'tvp-3gate-chargelot-factory))))

  ;; Unconditional `'T1-core` Warp Gate research as soon as CyberneticsCore is ready (even pre-handoff, `#5183558`),
  ;; and `'T1-core` WeaponRefit (Yamato Cannon) strictly when >= 1 Battlecruiser is live/building (`W58-P0-3C(iv)` `#5185242`).
  (when (and (eq? race 'Protoss)
             (not (eq? posture 'defend-worker-rush))
             (not (tech-satisfied? 'warp-gate-research rdy tot units r-upgs p-upgs 1))
             (tech-prereqs-ready? 'warp-gate-research rdy units r-upgs))
    (try-promote-tech! 'warp-gate-research 'T1-core 'core-root-prereq))
  (when (and (eq? race 'Terran)
             (not (eq? posture 'defend-worker-rush))
             (> (count-equivalent-structures rdy 'fusion-core) 0)
             (has-live-or-building-battlecruiser? input units ledger) ; physics: W58-P0-3C(iv) strictly require >= 1 live/building BC before Yamato (#5185242)
             (not (tech-satisfied? 'weapon-refit rdy tot units r-upgs p-upgs 1))
             (tech-prereqs-ready? 'weapon-refit rdy units r-upgs))
    (try-promote-tech! 'weapon-refit 'T1-core 'core-root-prereq))
  ;; W58-P0-3B (#5185283): Ready Greater Spire + >= 1 live open Corruptor vs >= 8 Siege Tanks /
  ;; >= 6 static forts / >= 2000 heavy siege value commits Brood Lord morphs (or places short 150M/150G
  ;; T1-core gas reservation) BEFORE T2 Overseer, optional side-tech, upgrades, or Hydra/Corruptor spam!
  (when (and (eq? race 'Zerg)
             (> (count-equivalent-structures rdy 'greater-spire) 0)
             (> (count-equivalent-units units 'corruptor) 0)
             (> (ledger-open-slot-count ledger 'corruptor) 0))
    (define e-tank-bl-e
      (+ (ht-fl enemy-dist 'siege-tank 0.0) (ht-fl enemy-dist 'siege-tank-sieged 0.0)))
    (define e-fort-bl-e
      (+ (enemy-bldg-cnt 'photon-cannon) (enemy-bldg-cnt 'shield-battery)
         (enemy-bldg-cnt 'bunker) (enemy-bldg-cnt 'missile-turret) (enemy-bldg-cnt 'planetary-fortress)
         (enemy-bldg-cnt 'spine-crawler) (enemy-bldg-cnt 'spore-crawler)))
    (define e-siege-val-bl-e
      (+ (* 275.0 e-tank-bl-e) ; sc2-constant: 150M+125G Siege Tank value
         (* 500.0 (ht-fl enemy-dist 'thor 0.0)) ; sc2-constant: 300M+200G Thor value
         (* 300.0 (+ (ht-fl enemy-dist 'lurker 0.0) (ht-fl enemy-dist 'lurker-burrowed 0.0))) ; sc2-constant: 300 total Lurker value
         (* 375.0 (ht-fl enemy-dist 'immortal 0.0)) ; sc2-constant: 275M+100G Immortal value
         (* 500.0 (ht-fl enemy-dist 'colossus 0.0)) ; sc2-constant: 300M+200G Colossus value
         (* 300.0 (ht-fl enemy-dist 'disruptor 0.0)))) ; sc2-constant: 150M+150G Disruptor value
    (define bl-tgt-e
      (min 8 (max 6 (inexact->exact (round (+ 6.0 (* 0.35 (max 0.0 (- e-tank-bl-e 6.0))))))))) ; physics: 6..8 Brood Lords vs heavy Tanks/fort
    (define live-bl-e (count-equivalent-units units 'brood-lord))
    (define bl-nd-e (lookup-sc2-tech-node 'brood-lord))
    (when (and bl-nd-e
               (< live-bl-e bl-tgt-e)
               (or (>= e-tank-bl-e 8.0) ; physics: >= 8 Siege Tanks demand immediate Brood Lord morphs
                   (>= e-fort-bl-e 6) ; physics: >= 6 static fortifications demand Brood Lord siegebreakers
                   (>= e-siege-val-bl-e 2000.0))) ; physics: >= 2000 heavy immobile mech/siege anchor value
      (define bm (sc2-tech-node-min-cost bl-nd-e))
      (define bg (sc2-tech-node-gas-cost bl-nd-e))
      (define bs (sc2-tech-node-supply-cost bl-nd-e))
      (define open-corr-e (ledger-open-slot-count ledger 'corruptor))
      (define aff-bl-e
        (min 2 ; physics: morph <= 2 Brood Lords in early pass so parallel Spire/Evo upgrades keep gas, Step 6 morphs the rest
             open-corr-e
             (- bl-tgt-e live-bl-e)
             (if (> bm 0) (quotient (resource-ledger-avail-min ledger) bm) open-corr-e)
             (if (> bg 0) (quotient (resource-ledger-avail-gas ledger) bg) open-corr-e)
             (if (> bs 0) (quotient (resource-ledger-avail-supply ledger) bs) open-corr-e)))
      (cond
        [(> aff-bl-e 0)
         (ledger-try-commit!
          ledger
          (ledger-request 'brood-lord 'counter-comp 'T1-core (tech-node-action-kind bl-nd-e)
                          (* aff-bl-e bm) (* aff-bl-e bg) (* aff-bl-e bs)
                          'corruptor (tech-node-slot-duration-sec bl-nd-e) aff-bl-e #f
                          'gspire-heavy-tank-bl-morph))]
        [(and (>= (resource-ledger-avail-supply ledger) bs)
              (>= (resource-ledger-avail-gas ledger) 98) ; physics: >= 65% of 150G triggers short Brood Lord morph reservation
              (>= (resource-ledger-avail-min ledger) 75) ; physics: >= 50% of 150M unlocks short Brood Lord morph reservation
              (not (slot-has-active-reservation? ledger 'corruptor))
              (<= (length (resource-ledger-reservations ledger)) 2))
         (ledger-reserve!
          ledger
          (ledger-request 'brood-lord 'counter-comp 'T1-core (tech-node-action-kind bl-nd-e)
                          bm bg bs 'corruptor (tech-node-slot-duration-sec bl-nd-e) 1 #f
                          'gspire-heavy-tank-bl-morph))])))
  (when post-opening-or-handoff?
    (case race
      [(Zerg)
       (try-promote-tech! 'spawning-pool 'T1-core 'core-root-prereq)]
      [(Protoss)
       (try-promote-tech! 'gateway 'T1-core 'core-root-prereq)
       (try-promote-tech! 'cybernetics-core 'T1-core 'core-root-prereq)
       (when (not (tech-satisfied? 'warp-gate-research rdy tot units r-upgs p-upgs 1))
         (define eff-tot-wg (live-total-bldg-counts))
         (when (and (= (count-equivalent-structures eff-tot-wg 'assimilator) 0)
                    (< (resource-ledger-avail-gas ledger) 50)) ; physics: 50G required for Warp Gate research
           (define anode (lookup-sc2-tech-node 'assimilator))
           (when anode
             (define areq
               (ledger-request 'assimilator 'counter-comp 'T1-core 'build
                               (sc2-tech-node-min-cost anode) 0 0 'worker 0.0 1 #f 'core-root-prereq))
             (or (ledger-try-commit! ledger areq) (ledger-reserve! ledger areq))))
         (when (tech-prereqs-ready? 'warp-gate-research rdy units r-upgs)
           (try-promote-tech! 'warp-gate-research 'T1-core 'core-root-prereq)))]
      [(Terran)
       (try-promote-tech! 'barracks 'T1-core 'core-root-prereq)
       (when (and (= (count-equivalent-structures (live-total-bldg-counts) 'orbital-command) 0)
                  (> (ht-int rdy 'command-center 0) 0)
                  (> (count-equivalent-structures rdy 'barracks) 0))
         (try-promote-tech! 'orbital-command 'T1-core 'core-root-prereq))
       (define bio-upg-positive-roi?
         (or (> (ht-fl upg-roi-ht 'stimpack -1.0) 0.0)
             (> (ht-fl upg-roi-ht 'combat-shield -1.0) 0.0)
             (>= (+ (ht-fl comp-mix 'marine 0.0) (ht-fl comp-mix 'marauder 0.0)) 0.25))) ; physics: positive affected-mass Bio ROI unlocks TechLab + Stim/Shield
       (define live-bio-cnt-root
         (+ (count-equivalent-units units 'marine)
            (count-equivalent-units units 'marauder)
            (count-equivalent-units units 'ghost)))
       (define defer-stim-defend-rush-root?
         (and (eq? posture 'defend-rush)
              (< live-bio-cnt-root 6))) ; physics: < 6 Bio units under defend-rush trains mobile defenders before 100M/100G Stimpack
       (when bio-upg-positive-roi?
         (define eff-tot-t (live-total-bldg-counts))
         (when (and (= (count-equivalent-structures eff-tot-t 'refinery) 0)
                    (< (resource-ledger-avail-gas ledger) 125)) ; physics: 25G TechLab + 100G Stimpack
           (define rnode (lookup-sc2-tech-node 'refinery))
           (when rnode
             (define rreq
               (ledger-request 'refinery 'counter-comp 'T1-core 'build
                               (sc2-tech-node-min-cost rnode) 0 0 'worker 0.0 1 #f 'core-root-prereq))
             (or (ledger-try-commit! ledger rreq) (ledger-reserve! ledger rreq))))
         (when (and (= (count-equivalent-structures eff-tot-t 'barracks-techlab) 0)
                    (> (count-equivalent-structures rdy 'barracks) 0))
           (try-promote-tech! 'barracks-techlab 'T1-core 'core-root-prereq))
         (cond
           [(and (not defer-stim-defend-rush-root?)
                 (not (tech-satisfied? 'stimpack rdy tot units r-upgs p-upgs 1))
                 (tech-prereqs-ready? 'stimpack rdy units r-upgs))
            (try-promote-tech! 'stimpack 'T1-core 'core-root-prereq)]
           [(and (tech-satisfied? 'stimpack rdy tot units r-upgs p-upgs 1)
                 (> (ht-fl upg-roi-ht 'combat-shield -1.0) 0.0)
                 (not (tech-satisfied? 'combat-shield rdy tot units r-upgs p-upgs 1))
                 (tech-prereqs-ready? 'combat-shield rdy units r-upgs))
            (try-promote-tech! 'combat-shield 'T1-core 'core-root-prereq)]))]))

  ;; Mature 2+ base economy (`>= 32w`, `>= 200M`, `>= 6` army supply) never locks out core T1.5/T2 tech
  ;; (`lair`, `roach-warren`, `hydralisk-den`, `spire`, `robotics-facility`, `twilight-council`,
  ;; `factory`, `starport`) behind `imminent-home-danger?` perimeter pokes (`Canary #2` 20m 0-Lair fix)!
  (define mature-econ-tech-override?
    (and (>= r-bases 2)
         (>= workers 32) ; pro-data: >= 32w on >= 2 bases unlocks core T2 tech despite perimeter pressure
         (>= (resource-ledger-avail-min ledger) 200) ; physics: >= 200M mineral liquidity buffer
         (>= ally-sup 6.0))) ; physics: >= 6 standing army supply active
  (define CORE-PRESSURE-SAFE-TECH-SYMS
    (cond
      [(>= r-bases 3) ; pro-data: >= 3 bases allows upgrade bays & T3 counters alongside core T2 tech under perimeter pressure
       '(lair roach-warren baneling-nest hydralisk-den lurker-den spire infestation-pit hive ultralisk-cavern evolution-chamber
         robotics-facility robotics-bay twilight-council templar-archive stargate fleet-beacon forge
         factory factory-techlab starport ghost-academy engineering-bay armory)]
      [(>= workers 42) ; pro-data: >= 2 bases & >= 42w unlocks upgrade bay rebuilds alongside splash counters
       (if (and (frame-perception? fp) home-under-attack? (fp-enemy-near-th-26? fp)) ; physics: <= 26t inner rush feeds combat queues before Step 4 bays
           '(lair roach-warren baneling-nest hydralisk-den lurker-den spire
             robotics-facility robotics-bay twilight-council templar-archive stargate
             factory factory-techlab starport ghost-academy)
           '(lair roach-warren baneling-nest hydralisk-den lurker-den spire evolution-chamber
             robotics-facility robotics-bay twilight-council templar-archive stargate forge
             factory factory-techlab starport ghost-academy engineering-bay))]
      [(>= workers 34) ; pro-data: >= 2 bases & >= 34w unlocks anti-Queen / splash counters under perimeter pressure
       '(lair roach-warren baneling-nest hydralisk-den lurker-den spire
         robotics-facility robotics-bay twilight-council templar-archive stargate
         factory factory-techlab starport ghost-academy)]
      [else
       '(lair roach-warren baneling-nest hydralisk-den spire
         robotics-facility twilight-council stargate
         factory factory-techlab starport)]))

  ;; Active 200/200 Zerg Deadlock Breaker & Anti-Lift Flyer Tech Unlock (`#5180759` fix):
  ;; When `enemy-ths-cleared?` or `suspect-corner-float?` holds at >= 197/200 supply with < 4.0 flyer-AA
  ;; supply and >= 400M, morph 2..4 surplus Drones into Spore/Spine Crawlers at `'T0-survival` to free supply!
  (when (and (eq? race 'Zerg) (or enemy-ths-cleared? suspect-corner-float?))
    (define refusals-al (macro-step-input-physical-refusals input))
    (define crawler-syms
      (compute-zerg-antilift-crawler-morphs
       #:race race
       #:supply-used (macro-step-input-supply-used input)
       #:ally-flyer-aa-supply ally-flyer-aa-sup
       #:minerals (resource-ledger-avail-min ledger)
       #:workers workers
       #:spawning-pool-ready? (> (count-equivalent-structures rdy 'spawning-pool) 0)
       #:refusing-spore? (refusal-active? refusals-al 'spore-crawler frame)
       #:refusing-spine? (refusal-active? refusals-al 'spine-crawler frame)))
    (for ([csym (in-list crawler-syms)])
      (define cnd (lookup-sc2-tech-node csym))
      (when cnd
        (ledger-try-commit!
         ledger
         (ledger-request csym 'counter-comp 'T0-survival 'build
                         (sc2-tech-node-min-cost cnd) 0 0 'worker 0.0 1 #f 'antilift-supply-free)))))
  (when (and suspect-corner-float? (< ally-flyer-aa-sup 8.0)) ; physics: force flyer tech until >= 8.0 air-hunter supply
    (define al-tier (if (< ally-flyer-aa-sup 4.0) 'T0-survival 'T1-core)) ; physics: < 4.0 flyer supply unlocks at T0-survival
    (case race
      [(Zerg)    (try-promote-tech! 'lair al-tier 'antilift-flyer-tech)
                 (try-promote-tech! 'spire al-tier 'antilift-flyer-tech)]
      [(Protoss) (try-promote-tech! 'cybernetics-core al-tier 'antilift-flyer-tech)
                 (try-promote-tech! 'stargate al-tier 'antilift-flyer-tech)]
      [(Terran)  (try-promote-tech! 'factory al-tier 'antilift-flyer-tech)
                 (try-promote-tech! 'starport al-tier 'antilift-flyer-tech)]))

  ;; 2. Urgent Zerg Lair / AA Tech, Banked Unlocks & Overdue Core T2 / Counter-Air Tech (`T1-core`)
  (when (and (eq? race 'Zerg)
             (not (tech-satisfied? 'lair rdy tot units r-upgs p-upgs 1))
             (or req-aa?
                 sig-air-threat?
                 (>= cloak-risk CC-DETECTOR-CLOAK-LO)
                 (and handoff-active?
                      (or (not imminent-home-danger?) mature-econ-tech-override?)
                      (>= r-bases 2)
                      (>= workers 32)) ; pro-data: >= 32w on >= 2 bases unlocks Lair at T1-core
                 (and (>= r-bases 3) (>= (macro-step-input-minerals input) 600) ; pro-data: >= 3 bases + bank morphs Lair
                      (>= (macro-step-input-gas input) 100))))
    (try-promote-tech! 'lair
                       (if (or (and (or req-aa? (>= cloak-risk CC-DETECTOR-URGENT-THRESH))
                                    (not sig-air-threat?))
                               (and (= (count-equivalent-units units 'overseer) 0)
                                    (>= cloak-risk CC-DETECTOR-URGENT-THRESH)
                                    (or home-under-attack? imminent-home-danger?)))
                           'T0-survival
                           'T1-core)
                       'urgent-lair-tech))
  (define active-cloaked-air-pressure?
    (> (+ (obs-enemy-unit-cnt-pre 'banshee)
          (obs-enemy-unit-cnt-pre 'oracle)
          (obs-enemy-unit-cnt-pre 'wraith)
          (ht-fl enemy-dist 'banshee 0.0)
          (ht-fl enemy-dist 'oracle 0.0)
          (ht-fl enemy-dist 'wraith 0.0))
       0.0))
  (when (and (eq? race 'Zerg)
             (= (count-equivalent-units units 'overseer) 0)
             (not zerg-overseer-in-cd?)
             (or (>= cloak-risk CC-DETECTOR-URGENT-THRESH)
                 (and (or home-under-attack? imminent-home-danger?)
                      (>= cloak-risk CC-DETECTOR-CLOAK-LO)))
             (tech-prereqs-ready? 'overseer rdy units r-upgs))
    (define ovs-node (lookup-sc2-tech-node 'overseer))
    (define ovs-slot (and ovs-node (resolve-producer-slot-for-node ledger 'overseer)))
    (when (and ovs-node ovs-slot (> (ledger-open-slot-count ledger ovs-slot) 0))
      (define ovs-req
        (ledger-request 'overseer 'counter-comp 'T0-survival
                        (tech-node-action-kind ovs-node)
                        (sc2-tech-node-min-cost ovs-node)
                        (sc2-tech-node-gas-cost ovs-node)
                        (sc2-tech-node-supply-cost ovs-node)
                        ovs-slot
                        (tech-node-slot-duration-sec ovs-node)
                        1 #f 'mobile-detector))
      (or (ledger-try-commit! ledger ovs-req)
          (ledger-reserve! ledger ovs-req))))
  (when (and (eq? race 'Zerg)
             (> (count-equivalent-structures rdy 'lair) 0)
             (or home-under-attack? imminent-home-danger?)
             (or req-aa?
                 (and (>= cloak-risk CC-DETECTOR-URGENT-THRESH) active-cloaked-air-pressure?))
             (not cap-air-now?)
             (not flying-enemy-bldg?)
             (not suspect-corner-float?))
    (try-promote-tech! 'hydralisk-den 'T1-core 'urgent-aa-hydra-den))

  ;; W46-OPEN-2 (#5184803): Early Terran Oracle/Stargate (<=300s) with ready Factory immediately
  ;; prioritizes 1 defensive Widow Mine (75M/25G) or Cyclone ahead of Starport/EBay/Turret escrow!
  (define terran-early-oracle-or-sg?
    (and (eq? race 'Terran)
         (<= frame 6720) ; pro-data: <= 300.0s (6720f @ 22.4 fps) early Proxy Stargate / Oracle window
         (or (>= (obs-enemy-unit-cnt-pre 'oracle) 1.0) ; physics: >= 1 observed Oracle
             (> (ht-int (if sum (opponent-world-summary-known-bldg-counts sum) (hasheq)) 'stargate 0) 0)
             (> (ht-fl fp-enemy-cnts 'stargate 0.0) 0.0))))
  (define terran-early-oracle-fac-pending?
    (and terran-early-oracle-or-sg?
         (> (count-equivalent-structures rdy 'factory) 0)
         (= (+ (count-equivalent-units units 'widow-mine)
               (count-equivalent-units units 'cyclone))
            0)))
  (define terran-early-oracle-fac-ordered? #f)
  (when (and terran-early-oracle-fac-pending?
             (> (ledger-open-slot-count ledger 'factory) 0))
    (define cyc-n (lookup-sc2-tech-node 'cyclone))
    (define wm-n (lookup-sc2-tech-node 'widow-mine))
    (define cyc-slot (and cyc-n (tech-prereqs-ready? 'cyclone rdy units r-upgs)
                          (resolve-producer-slot-for-node ledger 'cyclone)))
    (define wm-slot (and wm-n (tech-prereqs-ready? 'widow-mine rdy units r-upgs)
                         (resolve-producer-slot-for-node ledger 'widow-mine)))
    (define pref-sym
      (cond
        [(and cyc-slot (> (ledger-open-slot-count ledger cyc-slot) 0)
              (>= (resource-ledger-avail-gas ledger) (sc2-tech-node-gas-cost cyc-n)))
         'cyclone]
        [(and wm-slot (> (ledger-open-slot-count ledger wm-slot) 0))
         'widow-mine]
        [else #f]))
    (when pref-sym
      (define pnode (if (eq? pref-sym 'cyclone) cyc-n wm-n))
      (define pslot (if (eq? pref-sym 'cyclone) cyc-slot wm-slot))
      (define preq
        (ledger-request pref-sym 'counter-comp 'T1-core 'train
                        (sc2-tech-node-min-cost pnode) (sc2-tech-node-gas-cost pnode)
                        (sc2-tech-node-supply-cost pnode) pslot
                        (tech-node-slot-duration-sec pnode) 1 #f 'early-oracle-mobile-aa))
      (cond
        [(ledger-try-commit! ledger preq)
         (set! terran-early-oracle-fac-ordered? #t)]
        [(or (>= (resource-ledger-avail-gas ledger) (sc2-tech-node-gas-cost pnode))
             (> (resource-ledger-g-rate-sec ledger) 0.20)) ; physics: reserve 75M/25G WidowMine or Cyclone ahead of Starport/EBay/Turret
         (ledger-reserve! ledger preq)])))

  ;; Keep core anti-air & capital-ship counter tech (`lair`, `hydralisk-den`, `spire`, `hive`,
  ;; `cybernetics-core`, `stargate`, `fleet-beacon`, `factory`, `starport`, `armory`, `fusion-core`)
  ;; unlocked at `'T1-core` whenever `sig-air-threat?` (`capital-or-heavy-air-active?`)!
  (define cap-air-committed?
    (or (macro-engine-state-cap-air-latched? st)
        capital-air-tech-or-units?))
  (when (and (or handoff-active? (and capital-air-tech-or-units? (>= r-bases 2)))
             sig-air-threat?)
    (case race
      [(Zerg)
       (try-promote-tech! 'lair 'T1-core 'urgent-aa-lair)
       (when (and (not zerg-low-share-air-harass-main?) ; physics: < 25% air harass + >= 70% ground uses Queens/Hydras/Spores, not Spire
                  (or cap-air-committed?
                      flying-enemy-bldg?
                      (>= fp-vis-air-val 400.0) ; physics: >= 400.0 capital/mass air unlocks Spire counter
                      (> (+ (ht-fl comp-mix 'corruptor 0.0)
                            (ht-fl comp-mix 'mutalisk 0.0)
                            (ht-fl comp-mix 'brood-lord 0.0))
                         0.08)
                      (tech-satisfied? 'hydralisk-den rdy tot units r-upgs p-upgs 1)))
         (try-promote-tech! 'spire 'T1-core 'urgent-aa-spire))
       (when (or (not cap-air-committed?)
                 flying-enemy-bldg?
                 (tech-satisfied? 'spire rdy tot units r-upgs p-upgs 1)
                 (>= workers 34)) ; pro-data: >= 34w unlocks Hydralisk Den alongside Spire
         (try-promote-tech! 'hydralisk-den 'T1-core 'urgent-aa-hydra-den))
       (when (and cap-air-committed?
                  (>= r-bases 3)
                  (>= workers 46) ; pro-data: >= 46w on 3+ bases unlocks Infestation Pit -> Hive for Viper/+3
                  (> (count-equivalent-structures rdy 'lair) 0)
                  (tech-satisfied? 'spire rdy tot units r-upgs p-upgs 1)
                  (> (+ (ht-fl comp-mix 'viper 0.0) (ht-fl comp-mix 'brood-lord 0.0)) 0.08))
         (try-promote-tech! 'hive 'T1-core 'urgent-aa-hive))]
      [(Protoss)
       (try-promote-tech! 'cybernetics-core 'T1-core 'urgent-aa-cyber)
       (when (or cap-air-committed?
                 flying-enemy-bldg?
                 (>= fp-vis-air-val 400.0) ; physics: >= 400.0 enemy air unlocks Stargate counter
                 (> (+ (ht-fl comp-mix 'phoenix 0.0)
                       (ht-fl comp-mix 'void-ray 0.0)
                       (ht-fl comp-mix 'tempest 0.0)
                       (ht-fl comp-mix 'carrier 0.0))
                    0.10))
         (try-promote-tech! 'stargate 'T1-core 'urgent-aa-stargate))
       (when (and cap-air-committed?
                  (> (count-equivalent-structures rdy 'stargate) 0)
                  (or (>= r-bases 3)
                      (and (>= r-bases 2) (>= workers 40)))) ; pro-data: >= 3 bases or >= 40w unlocks Fleet Beacon
         (try-promote-tech! 'fleet-beacon 'T1-core 'urgent-aa-fleet-beacon))]
      [(Terran)
       (define sp1-reactor-locked-need-raven?
         (and (>= (count-equivalent-structures (live-total-bldg-counts) 'starport) 1)
              (>= (ht-int (live-total-bldg-counts) 'starport-reactor 0) 1)
              (= (count-equivalent-structures (live-total-bldg-counts) 'starport-techlab) 0)
              (= (count-equivalent-units units 'raven) 0)
              (or (>= cloak-risk CC-DETECTOR-CLOAK-LO)
                  (owm-control-signals-requires-detection? sig)
                  (and sum (opponent-world-summary-requires-detection? sum)))))
       (try-promote-tech! 'factory 'T1-core 'urgent-aa-factory)
       (try-promote-tech! 'starport 'T1-core 'urgent-aa-starport)
       (when (and sp1-reactor-locked-need-raven? (>= workers 34)) ; pro-data: >= 34w prioritizes 2nd Starport for Raven ahead of Armory
         (try-promote-tech! 'raven
                            (if (>= cloak-risk CC-DETECTOR-URGENT-THRESH) 'T0-survival 'T1-core)
                            'detector-prereq))
       (when (and cap-air-committed?
                  (>= r-bases 2)
                  (>= workers 34) ; pro-data: >= 34w on 2+ bases unlocks Armory for Thor + Ship/Vehicle upgrades
                  (> (count-equivalent-structures rdy 'factory) 0)
                  (or (= (count-equivalent-structures rdy 'starport) 0)
                      (and (not sp1-reactor-locked-need-raven?)
                           (>= (+ (count-equivalent-units units 'viking-fighter)
                                  (count-equivalent-units units 'thor))
                               2)) ; physics: start first 2 Vikings + 2nd Starport before 89s Armory->Thor gas lock
                      (>= (resource-ledger-avail-gas ledger) 300))) ; physics: >= 300G funds Armory alongside Viking + Starport #2
         (when (= (count-equivalent-structures (live-total-bldg-counts) 'factory-techlab) 0)
           (try-promote-tech! 'factory-techlab 'T1-core 'urgent-aa-factory-techlab))
         (try-promote-tech! 'armory 'T1-core 'urgent-aa-armory))
       (when (and cap-air-committed?
                  (not acute-home-siege?) ; physics: never start 46s Fusion Core + 64s BC lock under active home siege
                  (not (and (eq? enemy-race 'Protoss)
                            (>= (enemy-protoss-anti-bc-threat-sup enemy-dist) 10.0))) ; physics: W52-P0-1 never promote Fusion Core BC pivot into Protoss Feedback/Stalker/Tempest/VoidRay
                  (>= r-bases 3)
                  (>= workers 44) ; pro-data: >= 44w on 3+ bases (TvT pro curve) unlocks Starport TechLab + Fusion Core
                  (> (count-equivalent-structures rdy 'starport) 0))
         (when (= (count-equivalent-structures tot 'starport-techlab) 0)
           (try-promote-tech! 'starport-techlab 'T1-core 'urgent-aa-starport-techlab))
         (try-promote-tech! 'fusion-core 'T1-core 'urgent-aa-fusion-core))]))

  ;; On scouted Zerg fast Lair/Spire, promote Lair -> HydraliskDen/Spire ahead of RoachWarren
  ;; while Lair + AA tech is incomplete and enemy ground siege pressure is absent (< 200).
  (define zerg-fast-air-aa-incomplete?
    (and (eq? race 'Zerg)
         scouted-zerg-fast-lair-or-spire?
         (< enemy-gnd-siege-mass-cc 200.0) ; physics: < 200 enemy ground siege mass prioritizes AA tech over RoachWarren
         (or (= (count-equivalent-structures rdy 'lair) 0)
             (= (+ (count-equivalent-structures (live-total-bldg-counts) 'hydralisk-den)
                   (count-equivalent-structures (live-total-bldg-counts) 'spire))
                0))))
  (when (and zerg-fast-air-aa-incomplete?
             (not (eq? posture 'defend-worker-rush))
             (> (count-equivalent-structures rdy 'spawning-pool) 0))
    (try-promote-tech! 'lair 'T1-core 'urgent-aa-lair)
    (when (> (count-equivalent-structures rdy 'lair) 0)
      (try-promote-tech! 'hydralisk-den 'T1-core 'urgent-aa-hydra-den)
      (when (or (tech-satisfied? 'hydralisk-den rdy tot units r-upgs p-upgs 1)
                (> (enemy-bldg-cnt 'spire) 0))
        (try-promote-tech! 'spire 'T1-core 'urgent-aa-spire))))

  ;; Unlock Zerg T1.5 Spawning-Pool tech ('roach-warren / 'baneling-nest) at workers >= 19
  ;; even before 32w or under defend-rush once Spawning Pool is ready!
  (when (and (eq? race 'Zerg)
             handoff-active?
             (not suspect-corner-float?)
             (not (eq? posture 'defend-worker-rush))
             (> (count-equivalent-structures rdy 'spawning-pool) 0)
             (>= workers 19) ; pro-data: >= 19w unlocks T1.5 Spawning-Pool Roach Warren / Baneling Nest
             (or (not early-inner-breach?)
                 (>= (resource-ledger-avail-min ledger) 150))) ; physics: >= 150M funds Roach Warren without starving inner defense
    (when (and (not zerg-fast-air-aa-incomplete?)
               (> (+ (ht-fl comp-mix 'roach 0.0) (ht-fl comp-mix 'ravager 0.0)) 0.10)) ; governor-param: > 0.10 Roach/Ravager share
      (try-promote-tech! 'roach-warren 'T1-core 'overdue-core-t2))
    (when (and (not zerg-fast-air-aa-incomplete?)
               (> (ht-fl comp-mix 'baneling 0.0) 0.08)) ; governor-param: > 0.08 Baneling share unlocks Baneling Nest
      (try-promote-tech! 'baneling-nest 'T1-core 'overdue-core-t2)))

  (when (and handoff-active?
             (or (not imminent-home-danger?) mature-econ-tech-override?)
             (>= r-bases 2))
    (case race
      [(Zerg)
       (when (and (not suspect-corner-float?)
                  (not zerg-fast-air-aa-incomplete?)
                  (>= workers 19) ; pro-data: >= 19w unlocks Roach Warren at T1-core
                  (> (+ (ht-fl comp-mix 'roach 0.0) (ht-fl comp-mix 'ravager 0.0)) 0.10)) ; governor-param: > 0.10 Roach/Ravager share
         (try-promote-tech! 'roach-warren 'T1-core 'overdue-core-t2))
       (when (and (not suspect-corner-float?)
                  (>= workers 19) ; pro-data: >= 19w unlocks Baneling Nest vs Chargelot/Marine waves
                  (> (ht-fl comp-mix 'baneling 0.0) 0.08)) ; governor-param: > 0.08 Baneling share unlocks Baneling Nest
         (try-promote-tech! 'baneling-nest 'T1-core 'overdue-core-t2))
       (define want-spire?
         (and (not zerg-low-share-air-harass-main?) ; physics: < 25% air harass + >= 70% ground keeps gas in ground army
              (or suspect-corner-float? (not enemy-bio-tank-confirmed?)) ; physics: avoid Muta/Corruptor Spire pivot vs Bio-Tank
              (or suspect-corner-float?
                  (macro-engine-state-cap-air-latched? st)
                  (> (+ (ht-fl comp-mix 'corruptor 0.0)
                        (ht-fl comp-mix 'mutalisk 0.0)
                        (ht-fl comp-mix 'brood-lord 0.0))
                     (if req-aa? 0.10 0.18)) ; governor-param: 0.10 AA Spire threshold vs 0.18 offensive air switch
                  (and req-aa?
                       (tech-satisfied? 'hydralisk-den rdy tot units r-upgs p-upgs 1)
                       (>= workers 42))))) ; pro-data: >= 42w or capital-air unlocks Spire counter
       (when (and want-spire? (or req-aa? (>= workers 42))) ; pro-data: >= 42w or anti-air Spire unlock
         (try-promote-tech! 'spire 'T1-core 'counter-air-spire))
       (when (or (and req-aa? (not (macro-engine-state-cap-air-latched? st)))
                 (if (eq? enemy-race 'Zerg)
                     (and (>= r-bases 3) (>= workers 44)) ; pro-data: ZvZ holds Hydralisk Den until >= 44w on >= 3 bases
                     (>= workers 42))) ; pro-data: >= 42w unlocks Hydralisk Den at T1-core
         (try-promote-tech! 'hydralisk-den 'T1-core 'overdue-core-t2))]
      [(Protoss)
       (when (and (not protoss-early-reaper-or-breach-block?) ; physics: W58-P0-3C(i) block Stargate/Robo/Twilight during < 6:00 mass-Reaper / breach
                  req-aa?
                  (> (+ (ht-fl comp-mix 'phoenix 0.0)
                        (ht-fl comp-mix 'tempest 0.0)
                        (ht-fl comp-mix 'carrier 0.0)
                        (ht-fl comp-mix 'void-ray 0.0))
                     0.12))
         (try-promote-tech! 'stargate 'T1-core 'counter-air-stargate))
       (when (and (not protoss-early-reaper-or-breach-block?)
                  (>= workers 32)) ; pro-data: >= 32w unlocks core Protoss T2 tech at T1-core
         (define chain-syms (if handoff (bo-handoff-spec-tech-chain handoff) '()))
         (define pvt-sub2gw-has-t2?
           (lambda ()
             (define lt (live-total-bldg-counts))
             (and (eq? enemy-race 'Terran)
                  (< (count-equivalent-structures lt 'gateway) 2) ; pro-data: < 2 Gateways in PvT serializes 1st T2 before Gate #2
                  (> (+ (count-equivalent-structures lt 'robotics-facility)
                        (count-equivalent-structures lt 'twilight-council))
                     0))))
         (when (and (not (and (pvt-sub2gw-has-t2?) (< cloak-risk CC-DETECTOR-URGENT-THRESH)))
                    (or (memq 'robotics-facility chain-syms)
                        (> (+ (ht-fl comp-mix 'immortal 0.0)
                              (ht-fl comp-mix 'colossus 0.0)
                              (ht-fl comp-mix 'disruptor 0.0))
                           0.10)))
           (try-promote-tech! 'robotics-facility 'T1-core 'overdue-core-t2))
         (when (and (not (pvt-sub2gw-has-t2?))
                    (or (memq 'twilight-council chain-syms)
                        (> (+ (ht-fl comp-mix 'zealot 0.0)
                              (ht-fl comp-mix 'stalker 0.0)
                              (ht-fl comp-mix 'archon 0.0))
                           0.20)))
           (try-promote-tech! 'twilight-council 'T1-core 'overdue-core-t2)))]
      [(Terran)
       (when (or req-aa? (>= workers 32)) ; pro-data: >= 32w unlocks Factory at T1-core
         (try-promote-tech! 'factory 'T1-core 'overdue-core-t2))
       (when (or req-aa? (>= workers 36)) ; pro-data: >= 36w or anti-air unlocks Starport at T1-core
         (try-promote-tech! 'starport 'T1-core 'overdue-core-t2))]))

  ;; 3. Continuous Diminishing Marginal Coverage for Mobile Detectors (ZERO hardcoded count caps!)
  ;; Prices `Observer` / `Overseer` / `Raven` strictly by `NetValue(det | N_det) > 0`
  ;; (`#5175580`: stops at 1..2 Observers in 1-front games and scales naturally to 4+ in 4-front split-map stealth!)
  (define det-sym (race-detector-sym race))
  (define raw-have-det (count-equivalent-units units det-sym))
  (define same-step-det
    (for/sum ([rq (in-list (ledger-committed-requests ledger))]
              #:when (eq? (ledger-request-id rq) det-sym))
      (ledger-request-count rq)))
  (define have-det (+ raw-have-det same-step-det))
  (define prev-det-rec (hash-ref *detector-loss-cooldown-table* st (vector 0 0 0)))
  (define prev-det-cnt (if (vector? prev-det-rec) (vector-ref prev-det-rec 0) (car prev-det-rec)))
  (define prev-loss-frame0 (if (vector? prev-det-rec) (vector-ref prev-det-rec 1) (cdr prev-det-rec)))
  (define prev-cum-losses0 (if (vector? prev-det-rec) (vector-ref prev-det-rec 2) 0))
  (define prev-loss-frame (if (< frame prev-loss-frame0) 0 prev-loss-frame0))
  (define prev-cum-losses (if (< frame prev-loss-frame0) 0 prev-cum-losses0))
  (define step-det-losses (max 0 (- prev-det-cnt raw-have-det)))
  (define last-loss-frame
    (if (> step-det-losses 0) frame prev-loss-frame))
  (define cum-det-losses (+ prev-cum-losses step-det-losses))
  (hash-set! *detector-loss-cooldown-table* st (vector raw-have-det last-loss-frame cum-det-losses))
  (define produced-det (ht-int (macro-step-input-produced-unit-counts input) det-sym 0))
  (define total-det-deaths (max cum-det-losses (max 0 (- produced-det raw-have-det))))
  (define active-cloaked-enemy-seen?
    (or (and ts (> (threat-summary-cloak-unit-cnt ts) 0))
        (and (frame-perception? fp)
             (pair? (frame-perception-enemy-cloaked-or-burrowed fp)))))
  (define confirmed-cloak-threat-cnt-det
    (confirmed-mobile-cloak-threat-cnt enemy-dist fp))
  (define det-in-prog-cnt
    (let ([etas-det (macro-step-input-in-progress-etas-sec input)])
      (if (and (hash? etas-det) (real? (hash-ref etas-det det-sym #f))) 1 0)))
  (define zero-det-cloak-emerg?
    (and (= (+ have-det det-in-prog-cnt) 0) ; physics: W60-P0-2E zero live or in-progress mobile detectors
         (or (>= confirmed-cloak-threat-cnt-det 3.0) ; physics: >= 3 confirmed Ghosts/DTs/Banshees/Lurkers overrides multi-death backoff (#5187484)
             (and (>= confirmed-cloak-threat-cnt-det 2.0) (< total-det-deaths 2))))) ; physics: >= 2 confirmed cloak threats overrides single-death cooldown
  (define in-det-multi-death-backoff?
    (and (not zero-det-cloak-emerg?) ; physics: W60-P0-2E never throttle at 0 detectors vs >= 2 confirmed cloak threats
         (>= total-det-deaths 2) ; physics: >= 2 Observer/Overseer/Raven deaths triggers 1008f (45.0s) backoff
         (> last-loss-frame 0)
         (<= last-loss-frame frame)
         (< (- frame last-loss-frame) CC-DETECTOR-REBUILD-CD-FRAMES))) ; governor-param: 1008f (45.0s) detector multi-death backoff
  (define dyn-det-role-cap-int
    (inexact->exact
     (round (compute-mobile-detector-role-cap
             input
             (if (or active-cloaked-enemy-seen? zero-det-cloak-emerg?) (max cloak-risk 0.95) cloak-risk)
             enemy-dist))))
  (define det-live-cap
    (if (>= total-det-deaths 2) ; physics: >= 2 mobile detector deaths tightens active fleet exposure during backoff
        (if (or active-cloaked-enemy-seen? zero-det-cloak-emerg? (>= cloak-risk 0.90))
            (if (and (>= r-bases 4) (not in-det-multi-death-backoff?))
                (max 2 (sub1 dyn-det-role-cap-int)) ; physics: >= 4-base cloak wars recover 4..5 detectors after 45s backoff
                2)
            1)
        dyn-det-role-cap-int))
  (define in-det-rebuild-cooldown?
    (and (not zero-det-cloak-emerg?) ; physics: W60-P0-2E zero-cd emergency detector rebuild when have-det == 0 vs >= 2 confirmed cloak threats
         (or in-det-multi-death-backoff?
             (and (> last-loss-frame 0)
                  (<= last-loss-frame frame)
                  (< (- frame last-loss-frame) CC-DETECTOR-REBUILD-CD-FRAMES)
                  (not active-cloaked-enemy-seen?)))))
  (define det-net-val0
    (compute-marginal-detector-net-value input
                                         #:n-det have-det
                                         #:cloak-risk cloak-risk
                                         #:comp-mix comp-mix
                                         #:enemy-dist enemy-dist
                                         #:ledger ledger
                                         #:we-plan we-plan
                                         #:imminent-home-danger? imminent-home-danger?))
  (define hold-4th-det-for-hive-anchor?
    (and (eq? race 'Zerg)
         (>= have-det 3) ; physics: >= 3 Overseers already cover main/flank/home before 4th..6th outer Overseer
         (> (count-equivalent-structures rdy 'hive) 0)
         (> (ledger-open-slot-count ledger 'larva) 0)
         (< (resource-ledger-avail-gas ledger) 250) ; physics: < 250G preserves 200G for Ultralisk/Viper #1-2 ahead of 4th..6th Overseer
         (or (and (> (count-equivalent-structures rdy 'ultralisk-cavern) 0)
                  (>= (ht-fl comp-mix 'ultralisk 0.0) 0.08)
                  (< (count-equivalent-units units 'ultralisk) 2))
             (and (> (count-equivalent-structures rdy 'infestation-pit) 0)
                  (>= (ht-fl comp-mix 'viper 0.0) 0.06)
                  (< (count-equivalent-units units 'viper) 2)))))
  (when (and (< have-det det-live-cap)
             (> det-net-val0 0.0)
             (not hold-4th-det-for-hive-anchor?)
             (not in-det-rebuild-cooldown?))
    (define det-tier
      (cond
        [(>= have-det 3) 'T2-macro] ; physics: 4th..6th outer-prong detectors scale at T2-macro after core T1 reservations
        [(or zero-det-cloak-emerg? ; physics: W60-P0-2E emergency T0-survival rebuild at 0 detectors vs >= 2 confirmed cloak threats
             active-cloaked-enemy-seen?
             (and (= last-loss-frame 0) (>= cloak-risk CC-DETECTOR-URGENT-THRESH)))
         'T0-survival]
        [(>= cloak-risk CC-DETECTOR-CLOAK-LO)
         'T1-core]
        [else
         'T2-macro]))
    (cond
      [(tech-prereqs-ready? det-sym rdy units r-upgs)
       (define dnode (lookup-sc2-tech-node det-sym))
       (define dslot (resolve-producer-slot-for-node ledger det-sym))
       (let loop-det ([cur-n have-det])
         (define cur-nv
           (if (>= cur-n det-live-cap)
               -1000.0 ; physics: mobile detector roles saturated at det-live-cap across Observer/Overseer/Raven
               (compute-marginal-detector-net-value input
                                                    #:n-det cur-n
                                                    #:cloak-risk cloak-risk
                                                    #:comp-mix comp-mix
                                                    #:enemy-dist enemy-dist
                                                    #:ledger ledger
                                                    #:we-plan we-plan
                                                    #:imminent-home-danger? imminent-home-danger?)))
         (when (> cur-nv 0.0)
           (define dreq
             (ledger-request det-sym
                             'counter-comp
                             det-tier
                             (tech-node-action-kind dnode)
                             (sc2-tech-node-min-cost dnode)
                             (sc2-tech-node-gas-cost dnode)
                             (sc2-tech-node-supply-cost dnode)
                             dslot
                             (tech-node-slot-duration-sec dnode)
                             1
                             #f
                             'mobile-detector))
           (cond
             [(ledger-try-commit! ledger dreq)
              (when (and (>= cloak-risk CC-DETECTOR-URGENT-THRESH)
                         (< (add1 cur-n) det-live-cap)
                         (< total-det-deaths 2) ; physics: never batch multiple detectors after >= 2 deaths
                         (> (ledger-open-slot-count ledger dslot) 0))
                (loop-det (add1 cur-n)))]
             [(and (= cur-n have-det) (or zero-det-cloak-emerg? (>= cloak-risk CC-DETECTOR-CLOAK-LO)))
              (ledger-reserve! ledger dreq)])))]
      [(or zero-det-cloak-emerg? (>= cloak-risk CC-DETECTOR-CLOAK-LO))
       (try-promote-tech! det-sym det-tier 'detector-prereq)]))

  ;; Per-base mineral-line static AA/detection (`spore-crawler` / `photon-cannon` / `missile-turret`)
  ;; Law C: exclude unarmed transports (`medivac`, `warp-prism`) and synthetic unaccounted-gas priors
  ;; so ground-only Gateway/Bio timings with 0 air / 0 cloak never trigger blind Spore/Turret/Cannon spam!
  (define cal-obs-units (owm-calibrated-unit-counts owm))
  (define sum-obs-units (if sum (opponent-world-summary-known-unit-counts sum) (hasheq)))
  (define (obs-enemy-unit-cnt s)
    (max (if (hash? cal-obs-units) (ht-fl cal-obs-units s 0.0) 0.0)
         (ht-fl sum-obs-units s 0.0)
         (ht-fl fp-enemy-cnts s 0.0)))
  (define sum-obs-bldgs (if sum (opponent-world-summary-known-bldg-counts sum) (hasheq)))
  (define scouted-early-stargate?
    (and (>= frame 4704) ; pro-data: >= 3:30 Drone base established before proactive Spore
         (<= frame 8736) ; pro-data: <= 6:30 early Stargate Oracle/VoidRay/Phoenix timing window
         (>= workers 22) ; pro-data: >= 22w 2-base economy supports mineral-line Spore/Turret
         (> (ht-int sum-obs-bldgs 'stargate 0) 0)))
  (define scouted-cap-air-tech-aa?
    (and (>= frame 5376) ; pro-data: >= 4:00 (5376f) scouted Fusion Core triggers immediate anti-BC static AA
         (> (enemy-bldg-cnt 'fusion-core) 0)))
  (define obs-air-harass-val
    (+ (if scouted-early-stargate? 150.0 0.0) ; physics: 150.0 scouted early Stargate triggers mineral-line Spore before 6:30
       (if scouted-zerg-fast-lair-or-spire? 250.0 0.0) ; physics: 250.0 fast 2-gas Lair/Spire triggers proactive EBay + Turrets
       (if scouted-cap-air-tech-aa? 400.0 0.0) ; physics: 400.0 scouted Fusion Core triggers immediate mineral-line Turret/Spore
       (for/fold ([v 0.0]) ([s (in-list '(oracle void-ray voidray phoenix banshee mutalisk liberator liberator-ag battlecruiser))])
         (define phx-mult
           (if (and (eq? s 'phoenix) lone-unverified-phoenix-discount?)
               0.25 ; physics: Bayesian 0.25x discount on lone unverified Protoss Phoenix with 0 Stargates & Sentry/Stalker present
               1.0))
         (+ v (* phx-mult
                 (obs-enemy-unit-cnt s)
                 (exact->inexact (max 100 (sc2-combat-unit-resource-value (if (eq? s 'voidray) 'void-ray s))))))))) ; physics: >= 100 air raider floor
  (define cap-air-cnt-dist
    (+ (ht-fl enemy-dist 'battlecruiser 0.0)
       (ht-fl enemy-dist 'carrier 0.0)
       (ht-fl enemy-dist 'tempest 0.0)
       (ht-fl enemy-dist 'brood-lord 0.0)))
  (define confirmed-bc-static-aa?
    (or scouted-cap-air-tech-aa?
        (>= (obs-enemy-unit-cnt 'battlecruiser) 1.0)
        (>= (ht-fl enemy-dist 'battlecruiser 0.0) 0.8))) ; physics: Tactical Jump Battlecruiser / Fusion Core requires immediate mineral-line + Starport AA
  (define static-aa-sym (race-static-aa-sym race))
  (define have-static-aa (count-equivalent-structures (live-total-bldg-counts) static-aa-sym))
  (define urgent-first-cap-aa?
    (and confirmed-bc-static-aa? (< have-static-aa 2))) ; physics: first 2 Turrets/Spores build immediately without >=450M bank gate
  (define ready-landed-th-pts
    (if (frame-perception? fp)
        (reverse
         (for/fold ([acc '()]) ([th (in-list (frame-perception-ally-ths fp))])
           (if (and (hash? th)
                    (not (eq? (hash-ref th 'flying? #f) #t))
                    (not (eq? (hash-ref th 'is-flying #f) #t))
                    (>= (exact->inexact (hash-ref th 'build-progress 1.0)) SC2-BUILD-COMPLETE-PROGRESS)
                    (real? (hash-ref th 'x #f)) (real? (hash-ref th 'y #f)))
               (let ([tx (exact->inexact (hash-ref th 'x))]
                     [ty (exact->inexact (hash-ref th 'y))])
                 (if (for/or ([p (in-list acc)])
                       (<= (+ (sqr (- tx (car p))) (sqr (- ty (cdr p)))) 196.0)) ; physics: 14.0t^2 distinct base pad
                     acc
                     (cons (cons tx ty) acc)))
               acc)))
        '()))
  (define drop-transport-confirmed?
    (and (frame-perception? fp)
         (pair? ready-landed-th-pts)
         (let ([egrid-md (frame-perception-enemy-all-grid fp)])
           (for/or ([bp (in-list ready-landed-th-pts)])
             (define bx-dt (car bp))
             (define by-dt (cdr bp))
             (or (fp-grid-ormap-within
                  egrid-md bx-dt by-dt 24.0 ; physics: 24.0t base perimeter confirms Warp Prism drop harass vs midmap transport
                  (lambda (e _d2) (not (not (memq (fp-entry-sym e) '(warp-prism warp-prism-phasing)))))
                  #:include-bldgs? #f)
                 ;; W49-OPEN-2 (#5185910): Weaponless Medivacs healing a frontal Bio/Hellion/Tank ground push
                 ;; must NOT trigger blind midgame Spore/Turret spam; only flag an isolated backline Medivac drop
                 ;; (<= 2 accompanying ground combat units, 0 Tanks/Hellions/Thors, and non-Zerg since Spores cannot stop Bio drops).
                 (and (not (eq? race 'Zerg))
                      (not enemy-bio-tank-confirmed?)
                      (fp-grid-ormap-within
                       egrid-md bx-dt by-dt 18.0 ; physics: 18.0t mineral-line perimeter for isolated Medivac drop
                       (lambda (e _d2) (eq? (fp-entry-sym e) 'medivac))
                       #:include-bldgs? #f)
                      (let ([gnd-cnt 0] [heavy-front? #f])
                        (fp-grid-for-each-within
                         egrid-md bx-dt by-dt 28.0 ; physics: 28.0t frontal push exclusion radius
                         (lambda (e _d2)
                           (define es (fp-entry-sym e))
                           (when (and (fp-entry-combat? e) (not (fp-entry-air? e)))
                             (set! gnd-cnt (add1 gnd-cnt))
                             (when (memq es '(siege-tank siege-tank-sieged hellion hellbat thor))
                               (set! heavy-front? #t))))
                         #:include-bldgs? #f)
                        (and (not heavy-front?) (<= gnd-cnt 2))))))))) ; physics: isolated drop has <= 2 ground combat units and 0 heavy siege/Hellion front
  (define direct-air-harass-seen?
    (or drop-transport-confirmed?
        (for/or ([hs (in-list '(oracle banshee mutalisk liberator liberator-ag warp-prism-phasing))])
          (>= (obs-enemy-unit-cnt hs) 1.0)))) ; physics: >= 1 confirmed air-harass raider or Phasing/base-perimeter drop transport
  (define confirmed-air-harass?
    (or scouted-early-stargate?
        scouted-zerg-fast-lair-or-spire?
        direct-air-harass-seen?
        (and req-aa?
             (not confirmed-bc-static-aa?)
             (>= obs-air-harass-val 150.0)))) ; physics: scouted <6:30 Stargate/Spire or >=150.0 observed mobile flyer harass
  (define past-early-mobile-aa-crisis?
    (and (> frame 6720) ; pro-data: > 300.0s (6720f @ 22.4fps) past early mobile-AA crisis window (preserves W46-OPEN-2)
         (>= ally-sup 8.0))) ; physics: >= 8.0 standing combat supply before midgame per-base static AA coverage
  (define eff-midgame-static-aa-sym
    (if (and (eq? race 'Protoss)
             (not (tech-prereqs-ready? 'photon-cannon rdy units r-upgs))
             (tech-prereqs-ready? 'shield-battery rdy units r-upgs))
        'shield-battery
        static-aa-sym))
  (define-values (uncovered-base-aa-cnt uncovered-base-aa-hint-xy)
    (cond
      [(and (frame-perception? fp) (pair? ready-landed-th-pts))
       (define agrid-aa (frame-perception-ally-all-grid fp))
       (define cov-syms
         (case eff-midgame-static-aa-sym
           [(spore-crawler)  '(spore-crawler spore-crawler-uprooted)]
           [(shield-battery) '(photon-cannon shield-battery)]
           [else             (list eff-midgame-static-aa-sym)]))
       (define-values (u-cnt best-xy _best-score)
         (for/fold ([uc 0] [bxy #f] [bsc -1.0]) ([bp (in-list ready-landed-th-pts)] [bidx (in-naturals 0)])
           (define bx (car bp))
           (define by (cdr bp))
           (define has-local-aa?
             (or (fp-grid-ormap-within
                  agrid-aa bx by 16.0 ; physics: 16.0t mineral-line static AA coverage pocket
                  (lambda (e _d2) (not (not (memq (fp-entry-sym e) cov-syms))))
                  #:include-bldgs? #t)
                 (for/or ([rq (in-list (ledger-committed-requests ledger))])
                   (define hxy (ledger-request-hint-xy rq))
                   (and (memq (ledger-request-id rq) cov-syms)
                        (pair? hxy) (real? (car hxy)) (real? (cdr hxy))
                        (<= (+ (sqr (- (exact->inexact (car hxy)) bx))
                               (sqr (- (exact->inexact (cdr hxy)) by)))
                            256.0))))) ; physics: <= 16.0t^2 same-step committed static AA
           (if has-local-aa?
               (values uc bxy bsc)
               (let ([local-workers 0])
                 (fp-grid-for-each-within
                  agrid-aa bx by 14.0 ; physics: 14.0t mineral-line worker count
                  (lambda (e _d2)
                    (when (memq (fp-entry-sym e) '(scv probe drone))
                      (set! local-workers (add1 local-workers))))
                  #:include-bldgs? #f)
                 (define base-prio (+ (* 2.0 (exact->inexact local-workers)) (* 0.5 (exact->inexact bidx))))
                 (if (> base-prio bsc)
                     (values (add1 uc) bp base-prio)
                     (values (add1 uc) bxy bsc))))))
        (define placed-aa-on-map
          (for/fold ([pc 0]) ([bl (in-list (list (frame-perception-ally-static-def fp)
                                                 (frame-perception-ally-in-prog-bldgs fp)))]
                              #:when (list? bl))
            (for/fold ([acc pc]) ([b (in-list bl)] #:when (hash? b))
              (define bs (or (hash-ref b 'type #f) (hash-ref b 'unit-type #f)))
              (if (and (symbol? bs) (memq bs cov-syms)) (add1 acc) acc))))
        (define in-flight-static-aa
          (let ([have-cov-tot
                 (if (eq? eff-midgame-static-aa-sym 'shield-battery)
                     (+ have-static-aa (count-equivalent-structures (live-total-bldg-counts) 'shield-battery))
                     have-static-aa)])
            (max 0 (- have-cov-tot placed-aa-on-map))))
        (values (max 0 (- u-cnt in-flight-static-aa)) best-xy)]
      [else
       (define have-cov-headless
         (if (eq? eff-midgame-static-aa-sym 'shield-battery)
             (+ have-static-aa (count-equivalent-structures (live-total-bldg-counts) 'shield-battery))
             have-static-aa))
       (values (max 0 (- r-bases have-cov-headless)) #f)]))
  (define-values (geyser-span-extra-aa uncovered-geyser-hint-xy)
    (if (and (frame-perception? fp)
             (>= cloak-risk CC-DETECTOR-URGENT-THRESH)
             active-cloaked-air-pressure?)
        (let* ([agrid-gs (frame-perception-ally-all-grid fp)]
               [aa-syms (if (eq? static-aa-sym 'spore-crawler)
                            '(spore-crawler spore-crawler-uprooted)
                            (list static-aa-sym))])
          (for/fold ([extra 0] [hint #f]) ([bp (in-list ready-landed-th-pts)])
            (define local-aa '())
            (define local-gas '())
            (fp-grid-for-each-within
             agrid-gs (car bp) (cdr bp) 16.0 ; physics: 16.0t base mineral+geyser defense pocket
             (lambda (e d2)
               (cond
                 [(memq (fp-entry-sym e) aa-syms)
                  (set! local-aa (cons (cons (fp-entry-x e) (fp-entry-y e)) local-aa))]
                 [(and (<= d2 225.0) ; physics: <= 15.0t^2 base geyser radius
                       (memq (fp-entry-sym e) '(extractor extractor-rich assimilator assimilator-rich refinery refinery-rich))
                       (let ([uh (fp-entry-unit e)])
                         (or (not (hash? uh))
                             (> (exact->inexact (or (hash-ref uh 'vespene-contents #f)
                                                    (hash-ref uh 'vespene_contents #f) 1500))
                                0.0))))
                  (set! local-gas (cons (cons (fp-entry-x e) (fp-entry-y e)) local-gas))]))
             #:include-bldgs? #t)
            (define wide-gp
              (and (pair? local-aa)
                   (findf (lambda (gp)
                            (for/or ([ap (in-list local-aa)])
                              (> (+ (sqr (- (car gp) (car ap))) (sqr (- (cdr gp) (cdr ap)))) 121.0))) ; physics: > 11.0t^2 detection span
                          local-gas)))
            (define uncov-gp
              (and wide-gp
                   (findf (lambda (gp)
                            (for/and ([ap (in-list local-aa)])
                              (> (+ (sqr (- (car gp) (car ap))) (sqr (- (cdr gp) (cdr ap)))) 121.0))) ; physics: > 11.0t^2 uncovered geyser
                          local-gas)))
            (values (if wide-gp (add1 extra) extra)
                    (or hint uncov-gp))))
        (values 0 #f)))
  ;; W51-P1-4 + W53-P0-1 + W54-P0-4A (#5186450): Sub-linear 2D active-frontier Protoss static-defense
  ;; budget (ZERO hardcoded arbitrary integer caps!).
  ;; In 2D territory geometry, exposed frontier perimeter scales as sqrt(active_bases) with smooth
  ;; saturation (naturally saturating <= 4 Shield Batteries & <= 5-6 Photon Cannons across 7-8+ Nexuses!).
  (define (protoss-static-def-budgets)
    (define lt-pb (live-total-bldg-counts))
    (define n-pgw (count-equivalent-structures lt-pb 'gateway))
    (define n-pprod
      (+ n-pgw
         (count-equivalent-structures lt-pb 'robotics-facility)
         (count-equivalent-structures lt-pb 'stargate)))
    (define have-pb (count-equivalent-structures lt-pb 'shield-battery))
    (define have-pc (count-equivalent-structures lt-pb 'photon-cannon))
    (define prod-ratio
      (clamp-fl (/ (exact->inexact n-pprod) (max 2.0 (* 2.0 (exact->inexact r-bases)))) 0.25 1.0)) ; physics: total Protoss production-per-base saturation ratio (GW+Robo+SG)
    (define active-bases-fl
      (min (exact->inexact r-bases)
           (max 1.0 (/ (exact->inexact (max workers 12))
                       (exact->inexact SC2-IDEAL-WORKERS-PER-MINERAL-LINE))))) ; physics: active mineral-saturated base equivalents
    (define active-frontier-bases
      (/ (sqrt active-bases-fl)
         (+ 1.0 (* 0.04 (max 0.0 (- active-bases-fl 2.0)))))) ; physics: W54-P0-4A sub-linear 2D perimeter-to-area frontier scaling
    (define ally-army-val-sd
      (for/fold ([av 0.0]) ([au (in-list (solver-candidate-unit-syms race))])
        (+ av (* (exact->inexact (count-equivalent-units units au))
                 (exact->inexact (max 25 (sc2-combat-unit-resource-value au)))))))
    (define ally-econ-val-sd
      (+ (* 50.0 (exact->inexact workers)) ; sc2-constant: 50M per Probe
         (* 400.0 active-frontier-bases))) ; sc2-constant: 400M per active frontier Nexus
    (define max-sd-min
      (* 0.13 (max 2500.0 (+ ally-army-val-sd ally-econ-val-sd)))) ; physics: <= 13% static-defense share of army+frontier-econ value
    (define cur-sd-min
      (+ (* 100.0 (exact->inexact have-pb)) ; sc2-constant: 100M per Shield Battery
         (* 150.0 (exact->inexact have-pc)))) ; sc2-constant: 150M per Photon Cannon
    (define threatened-p?
      (or imminent-home-danger?
          (>= eff-raid-anchor-urg 450.0)
          confirmed-air-harass?
          (and req-aa? (>= cap-air-cnt-dist 2.0)) ; physics: >= 2 enemy capital ships warrants frontier static coverage
          (>= cloak-risk CC-DETECTOR-CLOAK-LO)))
    (define batt-frontier-rate
      (if (< prod-ratio 0.75) ; physics: starved Gateway backbone tightens Battery density smoothly by prod-ratio
          (* 1.25 prod-ratio)
          (if threatened-p? 1.85 1.70))) ; physics: sub-linear frontier Battery saturation (~1..4 across 1..8+ Nexuses)
    (define cann-frontier-rate
      (if (< prod-ratio 0.75)
          (* 1.45 prod-ratio)
          (if (or threatened-p? (>= cloak-risk CC-DETECTOR-URGENT-THRESH)) 2.30 2.00))) ; physics: sub-linear frontier Cannon saturation (~1..5 across 1..8+ Nexuses)
    (define max-pb
      (max 1 (inexact->exact (floor (* active-frontier-bases batt-frontier-rate)))))
    (define max-pc
      (max 1 (inexact->exact (floor (* active-frontier-bases cann-frontier-rate)))))
    (values have-pb have-pc (+ have-pb have-pc) prod-ratio max-pb max-pc cur-sd-min max-sd-min ally-army-val-sd))

  (define zvz-muta-cnt-main
    (if (and (eq? race 'Zerg) (eq? enemy-race 'Zerg))
        (max (ht-fl enemy-dist 'mutalisk 0.0) (obs-enemy-unit-cnt 'mutalisk))
        0.0))
  (define zvz-muta-flock-main?
    (and (eq? race 'Zerg)
         (eq? enemy-race 'Zerg)
         (>= zvz-muta-cnt-main 4.0))) ; physics: W54-P1-5 >= 4 ZvZ Mutalisks fast-tracks Hydra+Corruptor+Spore per saturated mineral line
  (define zvz-enemy-roach-rav-active-main?
    (and (eq? race 'Zerg)
         (eq? enemy-race 'Zerg)
         (or (>= (+ (ht-fl enemy-dist 'roach 0.0)
                    (ht-fl enemy-dist 'ravager 0.0)
                    (ht-fl enemy-dist 'hydralisk 0.0))
                 2.0) ; physics: W62-P0-2C >= 2 enemy Roaches/Ravagers/Hydras escalates ZvZ Lair->HydraliskDen (#5189241)
             (> (enemy-bldg-cnt 'roach-warren) 0)))) ; physics: scouted RoachWarren triggers ZvZ Lair/HydraDen ramp
  (define zvz-sat-mineral-lines
    (min r-bases
         (max 1 (inexact->exact (ceiling (/ (exact->inexact (max workers 12))
                                            (exact->inexact SC2-IDEAL-WORKERS-PER-MINERAL-LINE))))))) ; physics: saturated mineral-line count
  (define eff-have-static-aa
    (if (and (eq? race 'Protoss) (eq? eff-midgame-static-aa-sym 'shield-battery))
        (+ have-static-aa (count-equivalent-structures (live-total-bldg-counts) 'shield-battery))
        have-static-aa))
  (define midgame-air-harass-base-deficit?
    (and (or confirmed-air-harass? pvz-anti-muta-emerg-main?)
         (or past-early-mobile-aa-crisis? zvz-muta-flock-main? pvz-anti-muta-emerg-main?) ; physics: >= 4 ZvZ Mutas or PvZ Spire/Muta bypasses early-mobile delay
         (>= r-bases (if pvz-anti-muta-emerg-main? 1 2)) ; physics: W61-P0-2E even 1-base Protoss protects mineral line vs Mutalisks
         (or pvz-anti-muta-emerg-main? (>= workers 24)) ; pro-data: >= 24w saturated 2+ base mineral lines warrant 1 static AA per uncovered base
         (> uncovered-base-aa-cnt 0)
         (< eff-have-static-aa (+ r-bases geyser-span-extra-aa 1)))) ; physics: bound midgame static AA <= r_bases + 1 across Cannons+Batteries
  ;; W61-P0-2B (#5188649): Post-6m Zerg Spore Crawler cap (<= 1 per active Hatchery/Lair/Hive
  ;; unless >= 4 enemy air-harass/flyer/cloak threats are tracked).
  (define zerg-post6m-air-cloak-threat-cnt
    (if (eq? race 'Zerg)
        (for/fold ([tc 0.0])
                  ([ts (in-list '(oracle banshee mutalisk void-ray voidray phoenix
                                  dark-templar ghost liberator liberator-ag battlecruiser))])
          (+ tc (max (ht-fl enemy-dist ts 0.0) (obs-enemy-unit-cnt ts))))
        0.0))
  (define zerg-post6m-spore-cap-active?
    (and (eq? race 'Zerg)
         (>= frame 8064) ; pro-data: >= 6:00 (8064f @ 22.4fps) post-opening Spore Crawler discipline (#5188649)
         (< zerg-post6m-air-cloak-threat-cnt 4.0))) ; physics: < 4 tracked air-harass/flyer/cloak threats caps Spores at <= 1/base
  (define raw-desired-static-aa
    (max (if zvz-muta-flock-main? zvz-sat-mineral-lines 0) ; physics: 1 Spore Crawler per saturated mineral line vs >= 4 ZvZ Mutalisks
         (if pvz-anti-muta-emerg-main? r-bases 0) ; physics: W61-P0-2E 1 mineral-line Cannon/Battery per base vs Spire/Mutalisks (#5189894)
         (if midgame-air-harass-base-deficit?
             (min (+ r-bases geyser-span-extra-aa 1)
                  (+ eff-have-static-aa uncovered-base-aa-cnt))
             0)
         (cond
           [(and (eq? race 'Terran)
                 confirmed-bc-static-aa?
                 (< cloak-risk CC-STATIC-AA-CLOAK-THRESH))
            (min 4 (+ r-bases 1))] ; physics: 1 Missile Turret per mineral line + 1 protecting Starport/Factory (capped <= 4 unless cloak active)
           [(and confirmed-bc-static-aa?
                 (< cloak-risk CC-STATIC-AA-CLOAK-THRESH))
            (min 4 r-bases)]
           [(or (>= cloak-risk CC-STATIC-AA-CLOAK-THRESH)
                confirmed-air-harass?)
            (+ r-bases geyser-span-extra-aa)]
           [(and req-aa? (>= cap-air-cnt-dist 2.0) (>= r-bases 3) (>= workers 42)) ; pro-data: Spore/Turret/Cannon protection vs >= 2 capital ships
            (min 4 r-bases)] ; pro-data: cap non-cloak anti-capital static AA at <= 4 unless cloak/harass active
           [else 0])))
  (define desired-static-aa
    (if zerg-post6m-spore-cap-active?
        (min raw-desired-static-aa (max 1 r-bases)) ; physics: W61-P0-2B cap post-6m Spores <= 1 per active Hatchery/Lair/Hive
        raw-desired-static-aa))
  (define terran-idle-mobile-defend-rush?
    (and (eq? race 'Terran)
         (eq? posture 'defend-rush)
         (< ally-sup 8.0) ; physics: < 8.0 live combat supply under active defend-rush fills idle Rax/Fac before static AA escrow
         (or (and (> (count-equivalent-structures rdy 'barracks) 0)
                  (> (ledger-open-slot-count ledger 'barracks) 0))
             (and (> (count-equivalent-structures rdy 'factory) 0)
                  (> (ledger-open-slot-count ledger 'factory) 0)))))
  (define hold-static-aa-for-terran-mobile?
    (and (eq? race 'Terran)
         (< (resource-ledger-avail-min ledger) 300) ; physics: < 300M preserves mobile Marine/Mine/Cyclone liquidity ahead of EBay/Turret
         (or terran-idle-mobile-defend-rush?
             (and terran-early-oracle-fac-pending? (not terran-early-oracle-fac-ordered?)))))
  (define hold-static-aa-for-open-stargate?
    (and (eq? race 'Protoss)
         (< cloak-risk CC-DETECTOR-CLOAK-LO)
         (> (ledger-open-slot-count ledger 'stargate) 0)
         (>= (resource-ledger-avail-gas ledger) 150) ; physics: >= 150G ready for VoidRay/Tempest
         (< (resource-ledger-avail-min ledger) 400))) ; physics: < 400M preserves 250M for open Stargate before 150M Forge/Cannon
  (define allow-next-static-aa?
    (and (not hold-static-aa-for-open-stargate?)
         (not hold-static-aa-for-terran-mobile?)
         (or (>= cloak-risk CC-STATIC-AA-CLOAK-THRESH)
             confirmed-air-harass?
             midgame-air-harass-base-deficit?
             pvz-anti-muta-emerg-main? ; physics: W61-P0-2E allow 1 Cannon/Battery per base vs Spire/Mutalisks (#5189894)
             urgent-first-cap-aa?
             (< have-static-aa 2) ; physics: build first 2 mineral-line Spores/Turrets/Cannons promptly once desired > 0
             (>= (resource-ledger-avail-min ledger) 450)))) ; physics: >= 450M keeps 350-400M free for Thor/Battlecruiser/Tempest
  (define-values (p-have-batt-aa p-have-cann-aa p-have-comb-aa p-prod-ratio-aa p-max-batt-aa p-max-cann-aa p-cur-sd-min-aa p-max-sd-min-aa p-ally-val-aa)
    (if (eq? race 'Protoss)
        (protoss-static-def-budgets)
        (values 0 0 0 1.0 99 99 0.0 99999.0 0.0)))
  (define req-static-sym-pre
    (if (and (or midgame-air-harass-base-deficit? pvz-anti-muta-emerg-main?)
             (eq? eff-midgame-static-aa-sym 'shield-battery)
             (not (tech-prereqs-ready? static-aa-sym rdy units r-upgs)))
        'shield-battery
        static-aa-sym))
  (define have-for-req-aa
    (if (and (eq? race 'Protoss) (eq? req-static-sym-pre 'shield-battery))
        eff-have-static-aa
        have-static-aa))
  (define protoss-static-aa-next-cost
    (if (eq? req-static-sym-pre 'shield-battery) 100.0 150.0)) ; sc2-constant: 100M Battery / 150M Cannon
  (define protoss-static-aa-budget-ok?
    (or (not (eq? race 'Protoss))
        (and pvz-anti-muta-emerg-main? (< eff-have-static-aa r-bases)) ; physics: W61-P0-2E allow 1 Cannon/Battery per base vs Spire/Mutalisks regardless of small army value
        (and (if (eq? req-static-sym-pre 'shield-battery)
                 (< p-have-batt-aa p-max-batt-aa)
                 (< p-have-cann-aa p-max-cann-aa))
             (or (and (>= cloak-risk CC-DETECTOR-URGENT-THRESH)
                      (= p-have-cann-aa 0)) ; physics: 1st emergency Cannon vs confirmed cloak overrides share cap
                 (<= (+ p-cur-sd-min-aa protoss-static-aa-next-cost) p-max-sd-min-aa)) ; physics: W53-P0-1 <= 14% static-defense mineral share
             (or (>= p-prod-ratio-aa 0.75) ; physics: healthy Gateway backbone builds mineral-line static def normally
                 (>= cloak-risk CC-DETECTOR-URGENT-THRESH) ; physics: urgent cloak detection overrides Gateway ratio
                 (< p-have-comb-aa r-bases))))) ; physics: starved Gateway backbone caps non-cloak static def at <= 1/base
  (when (and (< have-for-req-aa desired-static-aa)
             allow-next-static-aa?
             protoss-static-aa-budget-ok?)
    (define urgent-first-aa?
      (and (or confirmed-air-harass? confirmed-bc-static-aa? pvz-anti-muta-emerg-main?)
           (< have-for-req-aa (if (or scouted-zerg-fast-lair-or-spire? pvz-anti-muta-emerg-main?) (min 2 r-bases) 1)))) ; physics: cover Main+Nat mineral lines vs Spire/Muta
    (define req-static-sym req-static-sym-pre)
    (define aa-tier
      (cond
        [(and imminent-home-danger? (>= cloak-risk CC-DETECTOR-URGENT-THRESH)) 'T0-survival]
        [(or zvz-muta-flock-main?
             pvz-anti-muta-emerg-main?
             (and midgame-air-harass-base-deficit? direct-air-harass-seen?))
         'T0-survival] ; physics: confirmed active air-harass raider or Spire/Mutas protects uncovered mineral line ahead of expand escrow
        [(or (>= cloak-risk CC-DETECTOR-URGENT-THRESH)
             urgent-first-aa?
             midgame-air-harass-base-deficit?) ; physics: uncovered saturated base vs confirmed air harass builds at T1-core
         'T1-core]
        [else 'T2-macro]))
    (if (tech-prereqs-ready? req-static-sym rdy units r-upgs)
        (let* ([snode (lookup-sc2-tech-node req-static-sym)]
               [aa-hint-xy
                (cond
                  [(and midgame-air-harass-base-deficit? uncovered-base-aa-hint-xy)
                   uncovered-base-aa-hint-xy]
                  [(and uncovered-geyser-hint-xy (>= have-static-aa r-bases))
                   uncovered-geyser-hint-xy]
                  [else #f])]
               [sreq (ledger-request req-static-sym
                                     'counter-comp
                                     aa-tier
                                     'build
                                     (sc2-tech-node-min-cost snode)
                                     0
                                     0
                                     'worker
                                     0.0
                                     1
                                     aa-hint-xy
                                     'mineral-line-aa-cloak)])
          (unless (ledger-try-commit! ledger sreq)
            (when (and (or (not (eq? race 'Protoss))
                           (and pvz-anti-muta-emerg-main? (< eff-have-static-aa r-bases)) ; physics: W61-P0-2E reserve mineral-line Cannon/Battery vs Spire/Mutalisks
                           (and (or (>= p-ally-val-aa (* 0.95 enemy-tot-val)) ; physics: W53-P0-1 never lock sav=photon-cannon when army is outnumbered
                                    (and (>= cloak-risk CC-DETECTOR-URGENT-THRESH)
                                         (= p-have-cann-aa 0))) ; physics: 1st emergency DT Cannon still allowed
                                (or (>= p-prod-ratio-aa 0.75)
                                    (>= cloak-risk CC-DETECTOR-URGENT-THRESH)
                                    (= p-have-comb-aa 0)))) ; physics: Gateway-starved Protoss never locks sav=shield-battery/cannon once >= 1 exists
                       (or (>= cloak-risk CC-DETECTOR-URGENT-THRESH)
                           urgent-first-aa?
                           (and midgame-air-harass-base-deficit?
                                (<= (length (resource-ledger-reservations ledger)) 1)))) ; governor-param: reserve 100M/75M/150M for uncovered mineral line without crowding core escrow
              (ledger-reserve! ledger sreq))))
        (when (or (>= cloak-risk CC-DETECTOR-CLOAK-LO)
                  urgent-first-aa?
                  (and midgame-air-harass-base-deficit?
                       (eq? race 'Terran)
                       (>= ally-sup 12.0))) ; physics: >= 12.0 combat supply on >= 2 bases unlocks EBay for midgame mineral-line Turrets
          (try-promote-tech! static-aa-sym aa-tier 'static-aa-prereq))))

  ;; Choke / mineral-line static anchor (`shield-battery` / `bunker` / `spine-crawler`):
  ;; Driven continuously by `eff-raid-anchor-urg` (`OWM` mobile-raider pressure * neural `g_hold`),
  ;; `'defend-rush`, and 4+ base frontiers!
  (define anti-marauder-no-charge-cc?
    (and (eq? race 'Protoss)
         (not (memq 'charge r-upgs))
         (> enemy-tot-val 0.0)
         (>= (/ (* (ht-fl enemy-dist 'marauder 0.0) 125.0) enemy-tot-val) 0.25))) ; pro-data: >= 25% Marauder share pre-Charge
  (define fp-enemy-prod-cc
    (if ts (threat-summary-enemy-prod-bldg-cnt ts) 0))
  (define enemy-est-bases-cc
    (cond
      [owm
       (max 1
            (owm-estimated-enemy-bases owm)
            (owm-control-signals-estimated-bases sig)
            (if sum (opponent-world-summary-confirmed-bases sum) 1))]
      [(>= fp-enemy-prod-cc 3)
       (max 1 (if (frame-perception? fp) (length (frame-perception-enemy-ths fp)) 1))]
      [else 2])) ; governor-param: default 2-base assumption when OWM is absent
  (define sec-cc (/ (exact->inexact frame) SC2-FASTER-FPS))
  (define believed-enemy-prod-cc
    (max fp-enemy-prod-cc
         (owm-control-signals-production-facility-count sig)
         (if sum (opponent-world-summary-production-facility-count sum) 0)))
  (define proactive-1base-allin-anchor?
    (and (or owm (>= believed-enemy-prod-cc 3))
         (memq race '(Protoss Terran))
         (not (memq posture '(defend-worker-rush cheese-commit)))
         (not suspect-corner-float?)
         (not enemy-ths-cleared?)
         (or (>= r-bases 2) (>= believed-enemy-prod-cc 3)) ; pro-data: 1b defender vs >= 3 1b enemy prod anchors front
         (<= enemy-est-bases-cc 1) ; pro-data: <= 1 enemy base confirms 1-base pressure
         (>= sec-cc 210.0))) ; pro-data: >= 210s (3:30) past standard natural window confirms 1-base pressure
  (define enemy-roach-rav-cnt-cc
    (+ (ht-fl enemy-dist 'roach 0.0) (ht-fl enemy-dist 'ravager 0.0)))
  (define ally-stargate-unit-cnt-cc
    (+ (count-equivalent-units units 'oracle)
       (count-equivalent-units units 'void-ray)
       (count-equivalent-units units 'phoenix)
       (count-equivalent-units units 'tempest)
       (count-equivalent-units units 'carrier)))
  (define pvz-2b-roach-rush-robo-prio?
    (and (eq? race 'Protoss)
         (<= r-bases 2)
         (eq? posture 'defend-rush)
         (not capital-or-heavy-air-active?)
         (>= enemy-roach-rav-cnt-cc 5.0) ; pro-data: >= 5 Roaches/Ravagers under 2b defend-rush demands Robo + Battery
         (>= ally-stargate-unit-cnt-cc 1))) ; pro-data: once >= 1 Stargate unit exists, prioritize Robo + Battery over VoidRay
  (define (try-build-choke-static-anchor!)
    (define static-gnd-sym (race-static-ground-sym race))
    (define have-static-gnd (count-equivalent-structures (live-total-bldg-counts) static-gnd-sym))
    (define desired-static-gnd
      (cond
        [(and (eq? static-gnd-sym 'spine-crawler)
              (or capital-or-heavy-air-active?
                  ;; W47-OPEN-5: Suppress defensive home SpineCrawler during offensive Zerg cheese-commit
                  ;; (< 240s, e.g. 12-Pool) unless enemy combat supply is actively threatening Main/Natural!
                  (and (eq? posture 'cheese-commit)
                       (< sec-cc 240.0) ; pro-data: < 240.0s offensive Zerg cheese-commit preserves Drones & Lings
                       (<= hth-sup34 0.0) ; physics: 0 enemy combat supply actively threatening Main/Natural
                       (not home-under-attack?))))
         0]
        [(and (eq? static-gnd-sym 'bunker)
              (or scouted-zerg-fast-lair-or-spire?
                  (and capital-or-heavy-air-active? (>= air-share 0.45)))
              (or (< have-static-aa r-bases)
                  (< (resource-ledger-avail-min ledger) 450))) ; physics: prioritize EBay + Turrets + AA units over Bunkers vs Spire/Mutalisk
         0]
        [(or pvz-2b-roach-rush-robo-prio?
             (and anti-marauder-no-charge-cc?
                  (or (eq? posture 'defend-rush) (>= (ht-fl enemy-dist 'marauder 0.0) 2.0)))) ; physics: >= 2 Shield Batteries sustain front vs Roach/Marauder rush
         2]
        [proactive-1base-allin-anchor?
         (if (or (>= sec-cc 270.0) ; pro-data: >= 4:30 1-base all-in adds 2nd front Battery/Bunker
                 (>= enemy-tot-val 600.0) ; physics: >= 600 1-base army value warrants 2 front anchors
                 (>= believed-enemy-prod-cc 3) ; pro-data: >= 3 1-base enemy facilities warrants 2 anchors
                 (eq? posture 'defend-rush)
                 (owm-control-signals-stopped-expanding? sig)
                 (and sum (opponent-world-summary-stopped-expanding? sum)))
             2
             1)]
        [(and (>= eff-raid-anchor-urg 1200.0) (>= r-bases 2)) 2] ; physics: >= 1200 mobile-raider value warrants main+nat anchors
        [(or (eq? posture 'defend-rush)
             (>= eff-raid-anchor-urg 450.0)) ; physics: >= 450 mobile-raider value warrants 1 defensive anchor
         1]
        [(and (>= r-bases 4) (>= workers 66)) 2] ; pro-data: 4+ base 66w saturated frontier anchor
        [else 0]))
    (define-values (p-hb-ch _p-hc-ch _p-hcomb-ch _p-pr-ch p-maxb-ch _p-maxc-ch p-cur-sd-ch p-max-sd-ch _p-av-ch)
      (if (eq? race 'Protoss)
          (protoss-static-def-budgets)
          (values 0 0 0 1.0 99 99 0.0 99999.0 0.0)))
    (define eff-desired-static-gnd
      (if (eq? race 'Protoss)
          (if (and (> p-hb-ch 0)
                   (> (+ p-cur-sd-ch 100.0) p-max-sd-ch)) ; sc2-constant: 100M Shield Battery static-defense mineral budget check
              0 ; physics: Protoss static-defense mineral share budget already reached
              (min desired-static-gnd p-maxb-ch))
          desired-static-gnd))
    (when (and (< have-static-gnd eff-desired-static-gnd)
               (tech-prereqs-ready? static-gnd-sym rdy units r-upgs))
      (define gnode (lookup-sc2-tech-node static-gnd-sym))
      (define anchors (macro-step-input-anchors-xy input))
      (define wall-xy
        (and (hash? anchors)
             (or (hash-ref anchors 'wall #f) (hash-ref anchors 'natural #f))))
      (define greq
        (ledger-request static-gnd-sym
                        'counter-comp
                        (cond
                          [(or (eq? posture 'defend-rush) (>= eff-raid-anchor-urg 550.0)) 'T0-survival]
                          [proactive-1base-allin-anchor? 'T1-core]
                          [else 'T2-macro])
                        'build
                        (sc2-tech-node-min-cost gnode)
                        0
                        0
                        'worker
                        0.0
                        1
                        wall-xy
                        'choke-static-anchor))
      (ledger-try-commit! ledger greq)))

  ;; Outer-Base Static Defense Anchors (`>= 480s` & `r-bases >= 3`):
  ;; Runs AFTER Step 5 upgrades & Step 6 active combat queues/Larvae so static defense never
  ;; starves `+1/+2/+3` upgrade reservations or idle Larva waves, while still fortifying 4th+
  ;; outer bases (and 3rd base when harassed or floating >= 500M) with exact `hint-xy = (bx . by)`.
  (define (try-build-outer-base-static-anchors!)
    (when (and (>= frame (if (eq? race 'Zerg) 10752 9408)) ; pro-data: >= 480s Zerg (preserves Drones), >= 420s P/T outer static window
               (>= r-bases 3)   ; pro-data: >= 3 ready bases unlocks outer-base static anchors
               (not (eq? posture 'defend-worker-rush))
               (>= (resource-ledger-avail-min ledger)
                   (if (or (>= eff-raid-anchor-urg 400.0)
                           (and (eq? race 'Protoss) req-aa?))
                       150
                       175))) ; physics: preserve >= 150..175M liquidity (Slack guards T1-core)
      (define anchors-ob (macro-step-input-anchors-xy input))
      (define raw-th-entries
        (if (frame-perception? fp)
            (filter-map
             (lambda (th)
               (and (hash? th)
                    (not (eq? (hash-ref th 'flying? #f) #t))
                    (not (eq? (hash-ref th 'is-flying #f) #t))
                    (>= (exact->inexact (hash-ref th 'build-progress 1.0)) SC2-BUILD-COMPLETE-PROGRESS)
                    (real? (hash-ref th 'x #f))
                    (real? (hash-ref th 'y #f))
                    (vector (exact->inexact (hash-ref th 'x))
                            (exact->inexact (hash-ref th 'y))
                            (let ([t (or (hash-ref th 'type #f) (hash-ref th 'unit-type #f))])
                              (if (symbol? t) t 'unknown)))))
             (frame-perception-ally-ths fp))
            '()))
      (define dedup-th-entries
        (reverse
         (for/fold ([acc '()]) ([tv (in-list raw-th-entries)])
           (if (for/or ([ex (in-list acc)])
                 (define dx (- (vector-ref tv 0) (vector-ref ex 0)))
                 (define dy (- (vector-ref tv 1) (vector-ref ex 1)))
                 (<= (+ (* dx dx) (* dy dy)) 196.0)) ; physics: 14.0t^2 distinct expansion pad separation
               acc
               (cons tv acc)))))
      (define main-anchor-pt
        (or (and (hash? anchors-ob)
                 (let ([m (or (hash-ref anchors-ob 'main #f) (hash-ref anchors-ob 'base #f))])
                   (and (pair? m) (real? (car m)) (real? (cdr m))
                        (cons (exact->inexact (car m)) (exact->inexact (cdr m))))))
            (and (pair? dedup-th-entries)
                 (cons (vector-ref (car dedup-th-entries) 0)
                       (vector-ref (car dedup-th-entries) 1)))))
      (define ordered-outer-vecs
        (cond
          [(and (>= (length dedup-th-entries) 3) main-anchor-pt)
           (define sorted-ths
             (sort dedup-th-entries
                   <
                   #:key (lambda (tv)
                           (define dx (- (vector-ref tv 0) (car main-anchor-pt)))
                           (define dy (- (vector-ref tv 1) (cdr main-anchor-pt)))
                           (+ (* dx dx) (* dy dy)))))
           (reverse (drop sorted-ths 2))] ; prioritize furthest (>44t 4th+) outer Nexuses/CCs/Hatcheries first!
          [(hash? anchors-ob)
           (define key-pts
             (filter-map
              (lambda (k)
                (define p (hash-ref anchors-ob k #f))
                (and (pair? p) (real? (car p)) (real? (cdr p))
                     (vector (exact->inexact (car p)) (exact->inexact (cdr p)) 'unknown)))
              (take '(third fourth fifth sixth) (min 4 (max 0 (- r-bases 2))))))
           (define list-pts
             (let ([obs (hash-ref anchors-ob 'outer-bases #f)])
               (if (list? obs)
                   (filter-map
                    (lambda (p)
                      (and (pair? p) (real? (car p)) (real? (cdr p))
                           (vector (exact->inexact (car p)) (exact->inexact (cdr p)) 'unknown)))
                    obs)
                   '())))
           (if (pair? key-pts) key-pts list-pts)]
          [else '()]))
      (define agrid-ob (and (frame-perception? fp) (frame-perception-ally-all-grid fp)))
      (define egrid-ob (and (frame-perception? fp) (frame-perception-enemy-all-grid fp)))
      (define (local-ally-struct? bx by syms rad)
        (or (and agrid-ob
                 (fp-grid-ormap-within
                  agrid-ob bx by rad
                  (lambda (e _d2) (not (not (memq (fp-entry-sym e) syms))))
                  #:include-bldgs? #t))
            (for/or ([req (in-list (ledger-committed-requests ledger))])
              (define hxy (ledger-request-hint-xy req))
              (and (memq (ledger-request-id req) syms)
                   (pair? hxy) (real? (car hxy)) (real? (cdr hxy))
                   (let ([dx (- (exact->inexact (car hxy)) bx)]
                         [dy (- (exact->inexact (cdr hxy)) by)])
                     (<= (+ (* dx dx) (* dy dy)) (* rad rad)))))))
      (define (local-ready-pylon? bx by)
        (and agrid-ob
             (fp-grid-ormap-within
              agrid-ob bx by 7.5 ; physics: <= 6.5t Psionic Matrix + footprint placement clearance
              (lambda (e _d2)
                (and (memq (fp-entry-sym e) '(pylon warp-prism-phasing))
                     (let ([uh (fp-entry-unit e)])
                       (or (not (hash? uh))
                           (>= (exact->inexact (hash-ref uh 'build-progress 1.0)) SC2-BUILD-COMPLETE-PROGRESS)))))
              #:include-bldgs? #t)))
      (define outer-commits-this-step 0)
      (define (try-commit-outer-struct! bsym slot-s hxy)
        (when (and (< outer-commits-this-step 2) ; governor-param: <= 2 outer static structures per macro step
                   (tech-prereqs-ready? bsym rdy units r-upgs))
          (define bnd (lookup-sc2-tech-node bsym))
          (define min-buf-ob
            (if (eq? slot-s 'townhall-bare) 50 100)) ; physics: 50M buffer on bare-CC PF morph, 100M buffer on worker-built static def
          (when (and bnd
                     (>= (resource-ledger-avail-min ledger)
                         (+ (sc2-tech-node-min-cost bnd) min-buf-ob)))
            (define req-ob
              (ledger-request bsym
                              'counter-comp
                              'T2-macro
                              (tech-node-action-kind bnd)
                              (sc2-tech-node-min-cost bnd)
                              (sc2-tech-node-gas-cost bnd)
                              0
                              slot-s
                              (tech-node-slot-duration-sec bnd)
                              1
                              hxy
                              'outer-base-static-anchor))
            (when (ledger-try-commit! ledger req-ob)
              (set! outer-commits-this-step (add1 outer-commits-this-step))))))

      (for ([ovec (in-list ordered-outer-vecs)]
            [oidx (in-naturals 0)]
            #:when (< outer-commits-this-step 2))
        (define bx (vector-ref ovec 0))
        (define by (vector-ref ovec 1))
        (define th-sym (vector-ref ovec 2))
        (define hxy (cons bx by))
        (define local-harass?
          (or (>= eff-raid-anchor-urg 250.0) ; physics: >= 250 mobile-raider pressure threatens outer mineral line
              (>= cloak-risk CC-DETECTOR-CLOAK-LO)
              confirmed-air-harass?
              (and egrid-ob
                   (fp-grid-ormap-within
                    egrid-ob bx by 28.0 ; physics: 28.0t outer-base perimeter threat check
                    (lambda (e _d2) (and (fp-entry-combat? e) (> (fp-entry-val e) 0.0)))
                    #:include-bldgs? #f))))
        (define far-outer-gt44?
          (and main-anchor-pt
               (> (+ (sqr (- bx (car main-anchor-pt)))
                     (sqr (- by (cdr main-anchor-pt))))
                  1936.0))) ; physics: 44.0t^2 outer expansion threshold from Main
        (define outer-under-direct-fire?
          (and egrid-ob
               (fp-grid-ormap-within
                egrid-ob bx by 11.0 ; physics: 11.0t active enemy weapon-fire perimeter prevents feeding incomplete anchors
                (lambda (e _d2)
                  (define es (fp-entry-sym e))
                  (if (fp-entry-bldg? e)
                      (not (not (memq es '(photon-cannon bunker planetary-fortress spine-crawler auto-turret))))
                      (and (fp-entry-combat? e)
                           (not (hash-ref WEAPONLESS-SUPPORT-FLYER-SYMS es #f)))))
                #:include-bldgs? #t)))
        (define eligible-outer?
          (and (not outer-under-direct-fire?)
               (or far-outer-gt44?
                   (>= (length ordered-outer-vecs) 2) ; physics: >= 4 ready bases fortifies outer bases
                   local-harass?
                   (>= (resource-ledger-avail-min ledger) 500)))) ; physics: >= 500M bank fortifies 3rd base proactively
        (when eligible-outer?
          (define eff-tot-ob (live-total-bldg-counts))
          (define max-outer-count (max 1 (length ordered-outer-vecs))) ; physics: anchor budget when non-spatial
          (define non-spatial-cap (+ 2 (* 2 max-outer-count))) ; physics: Main+Nat + 2 per outer base non-spatial fallback
          ;; W49-OPEN-2 (#5185910): Pure anti-air static structures (`spore-crawler` / `missile-turret`)
          ;; require confirmed enemy air-combat/harass units, air/cloak tech building, or cloak/burrow risk.
          (define outer-aa-or-cloak-warranted?
            (or (>= cloak-risk CC-DETECTOR-CLOAK-LO)
                confirmed-air-harass?
                confirmed-bc-static-aa?
                capital-or-heavy-air-active?
                (> obs-air-harass-val 0.0)
                (> (+ (enemy-bldg-cnt 'stargate)
                      (enemy-bldg-cnt 'fleet-beacon)
                      (enemy-bldg-cnt 'spire)
                      (enemy-bldg-cnt 'greater-spire)
                      (enemy-bldg-cnt 'fusion-core)
                      (enemy-bldg-cnt 'starport-techlab)
                      (enemy-bldg-cnt 'dark-shrine)
                      (enemy-bldg-cnt 'lurker-den)
                      (enemy-bldg-cnt 'ghost-academy))
                   0)
                (and (> enemy-starport-cnt 0)
                     (not enemy-bio-tank-confirmed?)
                     (> enemy-air-val 0.0))))
          (case race
            [(Protoss)
             (define-values (p-hb-ob p-hc-ob _p-hcomb-ob p-pr-ob p-maxb-ob p-maxc-ob p-cur-sd-ob p-max-sd-ob _p-av-ob)
               (protoss-static-def-budgets))
             (define protoss-outer-batt-budget-ok?
               (and (< p-hb-ob p-maxb-ob)
                    (<= (+ p-cur-sd-ob 100.0) p-max-sd-ob))) ; sc2-constant: 100M Shield Battery fits within 14% static-def share
             (define protoss-outer-cann-budget-ok?
               (and (< p-hc-ob p-maxc-ob)
                    (<= (+ p-cur-sd-ob 150.0) p-max-sd-ob))) ; sc2-constant: 150M Photon Cannon fits within 14% static-def share
             (define protoss-outer-static-allowed?
               (and (or protoss-outer-batt-budget-ok? protoss-outer-cann-budget-ok?)
                    (or (>= p-pr-ob 0.75) ; physics: healthy Gateway-per-base backbone allows outer static anchors
                        (>= (resource-ledger-avail-min ledger) 450)))) ; physics: Gateway-starved Protoss defers outer static anchors unless >= 450M surplus
             (define non-spatial-pylon-cap?
               (>= (count-equivalent-structures eff-tot-ob 'pylon) (+ 4 (* 2 r-bases)))) ; physics: > 2 Pylons/base + 4 guards synthetic sim layouts
             (define pylon-near?
               (or (and agrid-ob (local-ally-struct? bx by '(pylon warp-prism-phasing) 10.0)) ; physics: 10.0t outer-base Pylon radius
                   (and (not agrid-ob) (> (count-equivalent-structures eff-tot-ob 'pylon) (+ 2 r-bases)))
                   non-spatial-pylon-cap?))
             (define pylon-powered?
               (or (and agrid-ob (local-ready-pylon? bx by))
                   (and (or (not agrid-ob) non-spatial-pylon-cap?)
                        (> (count-equivalent-structures rdy 'pylon) 0))))
             (define forge-ready-ob? (tech-prereqs-ready? 'photon-cannon rdy units r-upgs))
             (when protoss-outer-static-allowed?
               (cond
                 [(not pylon-near?)
                  (try-commit-outer-struct! 'pylon 'worker hxy)]
                 [pylon-powered?
                  (unless (or (not protoss-outer-batt-budget-ok?)
                              (and agrid-ob (local-ally-struct? bx by '(shield-battery) 15.0)) ; physics: 15.0t outer Nexus defense radius
                              (and (not agrid-ob) (>= (count-equivalent-structures eff-tot-ob 'shield-battery) non-spatial-cap)))
                    (try-commit-outer-struct! 'shield-battery 'worker hxy))
                  (let-values ([(p-hb2 p-hc2 _p-hcomb2 _p-pr2 p-maxb2 p-maxc2 p-cur-sd2 p-max-sd2 _p-av2)
                                (protoss-static-def-budgets)])
                    (cond
                      [(and forge-ready-ob?
                            (< p-hc2 p-maxc2)
                            (<= (+ p-cur-sd2 150.0) p-max-sd2)) ; sc2-constant: 150M Photon Cannon within continuous active-base & 14% share cap
                       (unless (or (and agrid-ob (local-ally-struct? bx by '(photon-cannon) 15.0)) ; physics: 15.0t outer Nexus defense radius
                                   (and (not agrid-ob) (>= (count-equivalent-structures eff-tot-ob 'photon-cannon) non-spatial-cap)))
                         (try-commit-outer-struct! 'photon-cannon 'worker hxy))]
                      [(and (not forge-ready-ob?)
                            far-outer-gt44? agrid-ob
                            (< p-hb2 p-maxb2)
                            (<= (+ p-cur-sd2 100.0) p-max-sd2) ; sc2-constant: 100M Shield Battery within continuous active-base & 14% share cap
                            (< (let ([cnt 0])
                                 (fp-grid-for-each-within
                                  agrid-ob bx by 15.0 ; physics: 15.0t outer Nexus radius
                                  (lambda (e _d2) (when (eq? (fp-entry-sym e) 'shield-battery) (set! cnt (add1 cnt))))
                                  #:include-bldgs? #t)
                                 cnt)
                               2)) ; physics: 2nd Shield Battery anchors >44t outer Nexus while Forge completes
                       (try-commit-outer-struct! 'shield-battery 'worker hxy)]))]))]
            [(Zerg)
             (unless (or (and agrid-ob (local-ally-struct? bx by '(spine-crawler spine-crawler-uprooted) 15.0)) ; physics: 15.0t outer Hatch radius
                         (and (not agrid-ob) (>= (count-equivalent-structures eff-tot-ob 'spine-crawler) max-outer-count)))
               (try-commit-outer-struct! 'spine-crawler 'worker hxy))
             (when outer-aa-or-cloak-warranted?
               (unless (or (and zerg-post6m-spore-cap-active?
                                (>= (count-equivalent-structures eff-tot-ob 'spore-crawler) (max 1 r-bases))) ; physics: W61-P0-2B cap post-6m Spores <= 1/base when < 4 air/cloak threats
                           (and agrid-ob (local-ally-struct? bx by '(spore-crawler spore-crawler-uprooted) 15.0)) ; physics: 15.0t outer Hatch radius
                           (and (not agrid-ob) (>= (count-equivalent-structures eff-tot-ob 'spore-crawler) max-outer-count)))
                 (try-commit-outer-struct! 'spore-crawler 'worker hxy)))]
            [(Terran)
             (when (and (eq? th-sym 'command-center)
                        (or far-outer-gt44? (>= (length ordered-outer-vecs) 2)) ; pro-data: 4th+ bare CC morphs into Planetary Fortress
                        (> (ledger-open-slot-count ledger 'townhall-bare) 0)
                        (not (local-ally-struct? bx by '(planetary-fortress) 6.0)))
               (try-commit-outer-struct! 'planetary-fortress 'townhall-bare hxy))
             (when (and (eq? th-sym 'orbital-command)
                        (or far-outer-gt44? (>= (length ordered-outer-vecs) 2))
                        (>= (resource-ledger-avail-min ledger) 450) ; physics: >= 450M adds Bunker beside outer Orbital
                        (not (local-ally-struct? bx by '(planetary-fortress bunker) 15.0)))
               (try-commit-outer-struct! 'bunker 'worker hxy))
             (when outer-aa-or-cloak-warranted?
               (unless (or (and (eq? posture 'defend-rush)
                                (< ally-sup 8.0) ; physics: < 8.0 combat supply under defend-rush fills idle Rax/Fac before outer Turret
                                (or (> (ledger-open-slot-count ledger 'barracks) 0)
                                    (> (ledger-open-slot-count ledger 'factory) 0)))
                           (and agrid-ob (local-ally-struct? bx by '(missile-turret) 15.0)) ; physics: 15.0t outer CC Turret radius
                           (and (not agrid-ob) (>= (count-equivalent-structures eff-tot-ob 'missile-turret) non-spatial-cap)))
                 (try-commit-outer-struct! 'missile-turret 'worker hxy)))])))))

  ;; First-splash realization check (`#5175397`): when a primary splash tech building is already READY
  ;; (`robotics-bay` with 0 Colossi, `templar-archive` with 0 HT/Archons, `lurker-den` with 0 Lurkers)
  ;; and gas is `< 400G`, do not siphon 150..200G into a 2nd unstarted T3 branch before training Splash #1!
  (define enemy-queen-cnt (ht-fl enemy-dist 'queen 0.0))
  (define queen-sustain-share-main
    (if (and (> enemy-tot-val 0.0)
             (>= enemy-queen-cnt 5.0)) ; pro-data: >= 5 Queens exceeds 1-per-base Inject duty -> mass Transfuse Queen comp
        (/ (* enemy-queen-cnt (exact->inexact (max 25 (enemy-combat-unit-value 'queen)))) enemy-tot-val)
        0.0))
  (define e-storm-cnt-main
    (+ (ht-fl enemy-dist 'high-templar 0.0)
       (ht-fl enemy-dist 'archon 0.0)
       (ht-fl enemy-dist 'colossus 0.0)))
  (define e-storm-share-main
    (if (> enemy-tot-val 0.0)
        (/ (+ (* 200.0 (ht-fl enemy-dist 'high-templar 0.0))
              (* 400.0 (ht-fl enemy-dist 'archon 0.0))
              (* 500.0 (ht-fl enemy-dist 'colossus 0.0)))
           enemy-tot-val)
        0.0))
  (define e-tank-cnt-main
    (+ (ht-fl enemy-dist 'siege-tank 0.0) (ht-fl enemy-dist 'siege-tank-sieged 0.0)))
  (define zerg-anti-storm-tech-main?
    (and (eq? race 'Zerg)
         (not suspect-corner-float?)
         (or enemy-bio-tank-confirmed? (< air-share 0.65))
         (or (>= e-storm-cnt-main 2.0) ; pro-data: >= 2 High Templar / Archon / Colossus unlocks Lurker/Ultra/Viper
             (>= e-storm-share-main 0.15) ; pro-data: >= 15% enemy splash share unlocks Lurker/Ultra/Viper
             (and enemy-bio-tank-confirmed? (>= e-tank-cnt-main 3.0)) ; physics: >= 3 Siege Tanks demand Lurker + Viper
             (and (memq enemy-race '(Protoss Terran))
                  (>= r-bases 4)
                  (>= workers 64) ; pro-data: >= 4 ready bases & >= 64 Drones with Hive unlocks T3
                  (> (count-equivalent-structures rdy 'hive) 0)))))
  (when (and zerg-anti-storm-tech-main?
             (not zerg-t1-pressure-deficit?)
             (>= t-bases 3)
             (>= workers 42)) ; pro-data: >= 42w on 3+ bases promotes Lurker Den / Hive vs Storm or Tank lines
    (try-promote-tech! 'lair 'T1-core 'anti-storm-lurker-tech)
    (try-promote-tech! 'hydralisk-den 'T1-core 'anti-storm-lurker-tech)
    (try-promote-tech! 'lurker-den 'T1-core 'anti-storm-lurker-tech)
    (when (or (and (>= r-bases 4) (>= workers 60)) ; pro-data: >= 4 bases & >= 60w chains Hive -> Ultralisk Cavern
              (and enemy-bio-tank-confirmed? (>= e-tank-cnt-main 3.0) (>= r-bases 3) (>= workers 52)) ; pro-data: >= 52w unlocks Viper + Seismic Spines vs Tank lines
              (and (eq? enemy-race 'Protoss)
                   (>= t-bases 3)
                   (>= workers 42) ; pro-data: W59-P0-2A >= 42w on 3+ bases chains InfestationPit -> Hive for Lurker range + Viper Abduct vs Colossus/Storm/Stalker (#5185751)
                   (or (and (> (count-equivalent-structures rdy 'lurker-den) 0)
                            (or (>= (count-equivalent-units units 'lurker) 2) ; physics: >= 2 Lurkers justify Hive for Seismic Spines + Viper without starving initial defense
                                (>= (ht-fl enemy-dist 'colossus 0.0) 2.0) ; physics: >= 2 Colossi demand Viper Abduct once Lurker Den is ready
                                (>= e-storm-cnt-main 2.0) ; physics: >= 2 High Templars demand 10t Seismic Spines + Viper
                                zerg-anti-mass-stalker-main?)) ; physics: >= 12 Blink Stalkers (+ Colossus) chains Hive once Lurker Den is ready
                       (and (>= (ht-fl enemy-dist 'colossus 0.0) 2.0)
                            (>= workers 50))))) ; pro-data: >= 50w vs >= 2 Colossi chains InfestationPit -> Hive for Viper Abduct directly
      (try-promote-tech! 'infestation-pit 'T1-core 'anti-storm-hive-tech)
      (when (> (count-equivalent-structures rdy 'infestation-pit) 0)
        (try-promote-tech! 'hive 'T1-core 'anti-storm-hive-tech))
      (define hive-lurker-den-ready-active?
        (and (> (count-equivalent-structures rdy 'lurker-den) 0)
             (> (count-equivalent-structures rdy 'hive) 0)
             (or (>= (* 3.0 (exact->inexact (count-equivalent-units units 'lurker))) 6.0)
                 (>= (ht-fl comp-mix 'lurker 0.0) 0.12))))
      (define hold-ultra-for-seismic?
        (and hive-lurker-den-ready-active?
             (or (and (not (memq 'seismic-spines r-upgs))
                      (not (memq 'seismic-spines p-upgs)))
                 (and (= (count-equivalent-units units 'lurker) 0)
                      (> (count-equivalent-units units 'hydralisk) 0))
                 zerg-hive-broodlord-escalation?)
             (< (resource-ledger-avail-gas ledger) 500))) ; physics: < 500G funds 150G Seismic Spines + Lurker/GreaterSpire before Ultra Cavern
      (when (and (not hold-ultra-for-seismic?)
                 (>= r-bases 4)
                 (>= workers 60) ; pro-data: >= 4 bases & >= 60w unlocks Ultralisk Cavern
                 (> (count-equivalent-structures rdy 'hive) 0))
        (try-promote-tech! 'ultralisk-cavern 'T1-core 'anti-storm-ultra-tech))))
  (when (and zerg-anti-mass-stalker-main?
             (>= workers (+ (* 2 SC2-IDEAL-WORKERS-PER-MINERAL-LINE) 2))) ; pro-data: >= 34w on 3+ bases unlocks Hydra -> Lurker vs mass Stalkers
    (try-promote-tech! 'lair 'T1-core 'anti-stalker-lurker-tech)
    (try-promote-tech! 'hydralisk-den 'T1-core 'anti-stalker-lurker-tech)
    (when (and (> (count-equivalent-structures rdy 'hydralisk-den) 0)
               (>= workers (+ (* 2 SC2-IDEAL-WORKERS-PER-MINERAL-LINE) 4))) ; pro-data: >= 36w morphs Lurker Den once Hydralisk Den is ready
      (try-promote-tech! 'lurker-den 'T1-core 'anti-stalker-lurker-tech))
    (when (and (> (count-equivalent-structures rdy 'lurker-den) 0)
               (>= workers 42)) ; pro-data: W59-P0-2A >= 42w with ready Lurker Den chains InfestationPit -> Hive for Seismic Spines + Viper (#5185751)
      (try-promote-tech! 'infestation-pit 'T1-core 'anti-storm-hive-tech)
      (when (> (count-equivalent-structures rdy 'infestation-pit) 0)
        (try-promote-tech! 'hive 'T1-core 'anti-storm-hive-tech))))
  (define hold-broodlord-tech-for-seismic-or-lurker1?
    (and (> (count-equivalent-structures rdy 'lurker-den) 0)
         (> (count-equivalent-structures rdy 'hive) 0)
         (>= (ht-fl comp-mix 'lurker 0.0) 0.12)
         (or (and (not (memq 'seismic-spines r-upgs))
                  (not (memq 'seismic-spines p-upgs))
                  (< (resource-ledger-avail-gas ledger) 400)) ; physics: < 400G starts 150G Seismic Spines before 200G Spire
             (and (= (count-equivalent-units units 'lurker) 0)
                  (> (count-equivalent-units units 'hydralisk) 0)
                  (< (resource-ledger-avail-gas ledger) 350))))) ; physics: < 350G morphs 1st Lurker before Greater Spire locks gas
  (when (and zerg-hive-broodlord-escalation?
             (or zvt-heavy-tank-hive-escalation? ; physics: W55-P0-1C >= 6 Siege Tanks past 9:00 never stalls Greater Spire behind Seismic Spines
                 (not (and (not (memq 'seismic-spines r-upgs))
                           (not (memq 'seismic-spines p-upgs))
                           (> (count-equivalent-structures rdy 'lurker-den) 0)
                           (< (resource-ledger-avail-gas ledger) 400)))))
    (define bl-esc-tier
      (if (and hold-broodlord-tech-for-seismic-or-lurker1?
               (not zvt-heavy-tank-hive-escalation?))
          'T2-macro
          'T1-core))
    (try-promote-tech! 'spire bl-esc-tier 'hive-broodlord-escalation)
    (when (> (count-equivalent-structures rdy 'spire) 0)
      (try-promote-tech! 'greater-spire bl-esc-tier 'hive-broodlord-escalation)))
  ;; W55-P0-1C (#5186613): >= 6 Siege Tanks past 9:00 promotes full InfestationPit -> Hive -> Spire -> GreaterSpire chain at T1-core!
  (when (and zvt-heavy-tank-hive-escalation?
             (not zerg-t1-pressure-deficit?))
    (try-promote-tech! 'lair 'T1-core 'zvt-heavy-tank-hive-bl)
    (when (> (count-equivalent-structures rdy 'lair) 0)
      (try-promote-tech! 'infestation-pit 'T1-core 'zvt-heavy-tank-hive-bl)
      (try-promote-tech! 'spire 'T1-core 'zvt-heavy-tank-hive-bl))
    (when (> (count-equivalent-structures rdy 'infestation-pit) 0)
      (try-promote-tech! 'hive 'T1-core 'zvt-heavy-tank-hive-bl))
    (when (and (> (count-equivalent-structures rdy 'hive) 0)
               (> (count-equivalent-structures rdy 'spire) 0))
      (try-promote-tech! 'greater-spire 'T1-core 'zvt-heavy-tank-hive-bl)))
  ;; W55-P0-1C (#5185745): ZvP >= 3 Colossus/Tempest/VoidRay/Carrier promotes Lair -> Spire at T1-core for 1.5x Corruptor floor!
  (when (and zvp-corruptor-floor-active?
             (>= r-bases 2)
             (>= workers 34) ; pro-data: >= 34w on 2+ bases funds Spire for anti-Colossus/Skytoss Corruptors
             (= (+ (count-equivalent-structures (live-total-bldg-counts) 'spire)
                   (count-equivalent-structures (live-total-bldg-counts) 'greater-spire))
                0))
    (try-promote-tech! 'lair 'T1-core 'zvp-anti-colossus-skytoss-spire)
    (when (> (count-equivalent-structures rdy 'lair) 0)
      (try-promote-tech! 'spire 'T1-core 'zvp-anti-colossus-skytoss-spire)))
  ;; W57-P0-1 (#5185742/#5185744/#5185276): Against >= 12 supply capital air (Tempest/BC/Carrier/BL),
  ;; promote Factory -> Armory + Factory TechLab at T1-core so 11t HIP Thors unlock promptly alongside Vikings!
  (when (and terran-heavy-cap-air-main?
             (not (eq? posture 'defend-worker-rush))
             (>= r-bases 2)) ; pro-data: >= 2 bases unlocks Armory + FactoryTechLab for anti-capital Thors
    (define eff-tot-tcap (live-total-bldg-counts))
    (when (= (count-equivalent-structures eff-tot-tcap 'factory) 0)
      (try-promote-tech! 'factory 'T1-core 'terran-anti-cap-air-thor))
    (when (> (count-equivalent-structures rdy 'factory) 0)
      (when (= (count-equivalent-structures eff-tot-tcap 'armory) 0)
        (try-promote-tech! 'armory 'T1-core 'terran-anti-cap-air-thor))
      (when (= (count-equivalent-structures eff-tot-tcap 'factory-techlab) 0)
        (try-promote-tech! 'factory-techlab 'T1-core 'terran-anti-cap-air-thor))))
  (define enemy-clump-gnd-cnt
    (for/fold ([bc 0.0]) ([(e cnt) (in-hash enemy-dist)])
      (if (and (not (or (unit-stat-bool e 'flying?) (sc2-unit-is-flying-sym? e)))
               (or (<= (unit-stat-fl e 'radius 0.625) 0.75) ; physics: <= 0.75t clumping ground body
                   (and (eq? e 'queen) (>= cnt 5.0)))) ; physics: >= 5 clumped ground Queens take full AoE splash
          (+ bc cnt)
          bc)))
  (define enemy-light-clump-cnt
    (for/fold ([lc 0.0]) ([(e cnt) (in-hash enemy-dist)])
      (if (memq e '(zergling marine zealot adept reaper hellion hydralisk baneling sentry high-templar dark-templar))
          (+ lc cnt)
          lc)))
  (define unfulfilled-ready-splash-tech?
    (or (and (> (count-equivalent-structures rdy 'lurker-den) 0)
             (> (count-equivalent-structures rdy 'hive) 0)
             (or (>= (* 3.0 (exact->inexact (count-equivalent-units units 'lurker))) 6.0)
                 (>= (ht-fl comp-mix 'lurker 0.0) 0.12))
             (not (memq 'seismic-spines r-upgs))
             (not (memq 'seismic-spines p-upgs))
             (< (resource-ledger-avail-gas ledger) 500)) ; physics: < 500G funds Seismic Spines + Lurker/Viper before 2nd T3
        (and (> enemy-clump-gnd-cnt CC-SPLASH-CLUMP-MIN-BODIES)
             (< (resource-ledger-avail-gas ledger) 400) ; physics: < 400G cannot fund both 200G Splash #1 and 200G 2nd T3 structure
             (or (and (> enemy-light-clump-cnt CC-SPLASH-CLUMP-MIN-BODIES)
                      (> (count-equivalent-structures rdy 'robotics-bay) 0)
                      (> (ledger-open-slot-count ledger 'robotics-facility) 0)
                      (= (count-equivalent-units units 'colossus) 0)
                      (> (ht-fl comp-mix 'colossus 0.0) 0.08))
                 (and (> (count-equivalent-structures rdy 'templar-archive) 0)
                      (= (+ (count-equivalent-units units 'high-templar)
                            (count-equivalent-units units 'archon))
                         0)
                      (> (+ (ht-fl comp-mix 'high-templar 0.0) (ht-fl comp-mix 'archon 0.0)) 0.08))
                 (and (> (count-equivalent-structures rdy 'lurker-den) 0)
                      (= (count-equivalent-units units 'lurker) 0)
                      (> (ht-fl comp-mix 'lurker 0.0) 0.08))))
        (and (eq? race 'Zerg)
             (> (count-equivalent-structures rdy 'hive) 0)
             (< (resource-ledger-avail-gas ledger) 400) ; physics: < 400G morphs Ultralisk/Viper #1-2 before extra T3 tech structures
             (or (and (> (count-equivalent-structures rdy 'ultralisk-cavern) 0)
                      (>= (ht-fl comp-mix 'ultralisk 0.0) 0.08)
                      (< (count-equivalent-units units 'ultralisk) 2))
                 (and (> (count-equivalent-structures rdy 'infestation-pit) 0)
                      (>= (ht-fl comp-mix 'viper 0.0) 0.06)
                      (< (count-equivalent-units units 'viper) 2)
                      (not (and (> (count-equivalent-structures (live-total-bldg-counts) 'greater-spire) 0)
                                (< (count-equivalent-units units 'corruptor) 2))))))))

  ;; 4. Advance Handoff `tech-chain` & Unlock High-Weight Counter Tech Branches
  ;; Pace T2 vs Mid-T3 vs Capital/Hive tech buildings by worker saturation so 3rd-base
  ;; Drone/Probe saturation and 6m-8m standing army value are never choked by premature
  ;; double-T3 or Hive chains before 3-base saturation.
  (define T3-MID-TECH-SYMS
    '(lurker-den templar-archive robotics-bay dark-shrine ghost-academy))
  (define T3-CAPITAL-HIVE-SYMS
    '(infestation-pit hive ultralisk-cavern greater-spire fleet-beacon fusion-core))
  (define existing-mid-t3
    (let ([eff-tot-t3 (live-total-bldg-counts)])
      (for/sum ([s (in-list T3-MID-TECH-SYMS)])
        (if (> (count-equivalent-structures eff-tot-t3 s) 0) 1 0))))
  (define protoss-gw-backbone-floor
    (if (>= r-bases 2) (+ 1 (* 2 (sub1 r-bases))) 1)) ; pro-data: 3 on 2b, 5 on 3b, 7 on 4b, 9 on 5b
  (define enemy-static-fort-cnt-main
    (+ (enemy-bldg-cnt 'photon-cannon)
       (enemy-bldg-cnt 'shield-battery)
       (enemy-bldg-cnt 'planetary-fortress)
       (enemy-bldg-cnt 'bunker)
       (enemy-bldg-cnt 'spine-crawler)))
  (define pure-enemy-ground-no-sg-col-lurk?
    (and (not req-aa?)
         (not suspect-corner-float?)
         (not pvt-late-heavy-tank-main?) ; physics: W55-P0-1B >= 8 Siege Tanks past 10:00 unlocks Stargate->FleetBeacon Tempest/Carrier wing
         (< enemy-static-fort-cnt-main 6) ; pro-data: >= 6 static fortifications unlocks Stargate/FleetBeacon Tempest siege
         (= enemy-stargate-cnt 0)
         (= (enemy-bldg-cnt 'fleet-beacon) 0)
         (= (enemy-bldg-cnt 'spire) 0)
         (= (enemy-bldg-cnt 'greater-spire) 0)
         (= (enemy-bldg-cnt 'fusion-core) 0)
         (<= enemy-air-val 1e-6) ; physics: 0 enemy air value
         (<= (+ (ht-fl enemy-dist 'colossus 0.0)
                (ht-fl enemy-dist 'lurker 0.0)
                (ht-fl enemy-dist 'lurker-burrowed 0.0))
             0.05))) ; physics: 0 enemy Colossus / Lurker
  (define tvp-real-emp-targets?
    (or tvp-ghost-emp-triggered? ; physics: W60-P0-2B >= 2 HT / >= 2 Archon / >= 4 Batteries / >= 24 sup Stalker+Immortal+Carrier on >= 3b or >= 8:00
        (>= (+ (ht-fl enemy-dist 'archon 0.0) (ht-fl enemy-dist 'high-templar 0.0)) 1.0) ; physics: >= 1 Archon/HT demands EMP
        (>= (ht-fl enemy-dist 'zealot 0.0) 8.0) ; pro-data: >= 8 Chargelots demands AoE EMP shield strip
        (and sum (> (ht-int (opponent-world-summary-known-bldg-counts sum) 'templar-archive 0) 0))
        (>= (macro-step-input-supply-used input) 130))) ; pro-data: >= 130 supply late-game TvP Ghost transition
  (define tvp-ghost-emp-due?
    (and (eq? race 'Terran)
         (eq? enemy-race 'Protoss)
         (or tvp-templar-or-ghost-ready?
             (>= (+ (ht-fl enemy-dist 'archon 0.0) (ht-fl enemy-dist 'high-templar 0.0)) 1.0) ; physics: >= 1 Archon/HT demands EMP
             (>= (ht-fl enemy-dist 'zealot 0.0) 8.0) ; pro-data: >= 8 Chargelots demands AoE EMP shield strip
             (>= (ht-fl comp-mix 'ghost 0.0) CC-COUNTER-TECH-WEIGHT-MIN))))
  (define tvp-ghost-emp-urgent?
    (tvp-ghost-emp-urgent-trigger? input enemy-dist r-bases))
  (define tvp-ghost-emp-econ-ok?
    (and tvp-ghost-emp-due?
         tvp-real-emp-targets?
         (>= (count-equivalent-structures (live-total-bldg-counts) 'barracks)
             (if tvp-ghost-emp-urgent? 3 5)) ; pro-data: W60-P0-2B >= 3 Rax for urgent HT/Archon/Battery/Carrier EMP, >= 5 Rax backbone for pure Stalker/Immortal shield-ball
         (or (and (>= r-bases 3) (>= workers 38)) ; pro-data: >= 3 bases unlocks TvP GhostAcademy
             (and tvp-ghost-emp-triggered? (>= frame 10752) (>= workers 38) (>= (resource-ledger-avail-gas ledger) 100)) ; pro-data: >= 8:00 pinned TvP unlocks GhostAcademy
             (and (>= r-bases 2)
                  (>= workers 44) ; pro-data: >= 44w 2-base pinned TvP economy unlocks GhostAcademy
                  (>= (resource-ledger-avail-gas ledger) 150))))) ; physics: >= 150G funds GhostAcademy + Ghost gas without starving Bio
  (define (protoss-templar-gas-float-waiver? sym)
    (and (eq? race 'Protoss)
         (memq sym '(templar-archive high-templar archon))
         (not (pvp-defer-templar-archive-now? (live-total-bldg-counts))) ; physics: PvP Charge/Blink + Robo precede Templar Archive < 10:00
         (not (protoss-midgame-hold-3rd-branch-ta? (live-total-bldg-counts))) ; physics: W58-P0-3C(ii) hold 3rd-branch TA when army < 0.65x during 4:00..7:30
         (>= (resource-ledger-avail-gas ledger) 400) ; physics: >= 400G Vespene float dumps into Templar Archive -> Archon/HT
         (>= (count-equivalent-structures (live-total-bldg-counts) 'gateway) 4))) ; pro-data: >= 4 Gateways active before 400G Templar unlock
  (define enemy-roach-hydra-cnt-main
    (+ (ht-fl enemy-dist 'roach 0.0)
       (ht-fl enemy-dist 'ravager 0.0)
       (ht-fl enemy-dist 'hydralisk 0.0)))
  (define enemy-zerg-ranged-armored-sup-main
    (+ (* 2.0 (ht-fl enemy-dist 'roach 0.0))      ; sc2-constant: 2.0 supply per Roach
       (* 3.0 (ht-fl enemy-dist 'ravager 0.0))    ; sc2-constant: 3.0 supply per Ravager
       (* 2.0 (ht-fl enemy-dist 'hydralisk 0.0)))) ; sc2-constant: 2.0 supply per Hydralisk
  (define pvz-roach-hydra-timing-due?
    (and (eq? race 'Protoss)
         (eq? enemy-race 'Zerg)
         (>= frame 6048) ; pro-data: >= 4:30 (6048f @ 22.4fps) PvZ midgame Charge + Splash timing window
         (not capital-or-heavy-air-active?)
         (< air-share 0.25) ; physics: ground-dominant Zerg engagement
         (>= r-bases 2) ; pro-data: >= 2 ready Protoss bases funds Twilight/Charge + Splash
         (>= workers 28) ; pro-data: >= 28 Probes sustains Twilight/Charge + Splash transition
         (>= enemy-zerg-ranged-armored-sup-main 10.0))) ; physics: >= 10.0 Roach/Ravager/Hydralisk supply demands Charge + Splash
  (define protoss-3b-roach-hydra-splash-due?
    (and (eq? race 'Protoss)
         (= existing-mid-t3 0)
         (or (>= r-bases 3)
             (and (>= t-bases 3) (>= workers 38)) ; pro-data: 3-base Protoss economy unlocks 1st splash vs >= 8 Roach/Hydra
             (and pvz-roach-hydra-timing-due? (>= frame 7392))) ; pro-data: >= 5:30 (7392f) guarantees Splash before 7:30
         (>= workers (if pvz-roach-hydra-timing-due? 28 36)) ; pro-data: >= 28w PvZ Roach/Hydra or >= 36w general
         (>= (count-equivalent-structures (live-total-bldg-counts) 'gateway) 3) ; pro-data: >= 3 Gateways active before 1st splash tech
         (or (>= enemy-roach-hydra-cnt-main 8.0) ; physics: >= 8 clumped Roaches/Ravagers/Hydralisks demand Colossus or Archon/Storm AoE
             pvz-roach-hydra-timing-due?)))
  (define (protoss-3b-splash-waiver? sym)
    (and protoss-3b-roach-hydra-splash-due?
         (memq sym '(robotics-bay colossus templar-archive high-templar archon))
         (not (and (memq sym '(templar-archive high-templar archon))
                   (protoss-midgame-hold-3rd-branch-ta? (live-total-bldg-counts)))))) ; physics: W58-P0-3C(ii) hold 3rd-branch TA when army < 0.65x during 4:00..7:30
  ;; W53-P0-1 (#5185884): Heavy Zerg Lurkers (>= 4) accelerate TemplarArchive / RoboticsBay / Skytoss tech!
  (define enemy-lurker-cnt-main
    (+ (ht-fl enemy-dist 'lurker 0.0)
       (ht-fl enemy-dist 'lurker-mp 0.0)
       (ht-fl enemy-dist 'lurker-burrowed 0.0)
       (ht-fl enemy-dist 'lurker-mp-burrowed 0.0)))
  (define pvz-anti-lurker-tech-due?
    (and (eq? race 'Protoss)
         (>= enemy-lurker-cnt-main 4.0) ; physics: >= 4 confirmed Lurkers demand Colossus / HT Storm / Skytoss tech
         (>= r-bases 2) ; pro-data: >= 2 ready bases funds anti-Lurker splash tech
         (>= workers 28))) ; pro-data: >= 28w economy sustains anti-Lurker TemplarArchive / RoboticsBay / Stargate
  (define (protoss-anti-lurker-tech-waiver? sym)
    (and pvz-anti-lurker-tech-due?
         (memq sym '(templar-archive robotics-bay twilight-council robotics-facility stargate fleet-beacon
                     high-templar colossus immortal carrier tempest oracle))))
  ;; W49-OPEN-2 + W50-P1-5 (#5185648/#5187141): PvP midgame Charge/Blink + Robo-splash before HT
  (define enemy-pvp-gnd-sup-main
    (if (eq? enemy-race 'Protoss)
        (+ (* 2.0 (ht-fl enemy-dist 'stalker 0.0)) ; sc2-constant: 2.0 supply per Stalker
           (* 2.0 (ht-fl enemy-dist 'zealot 0.0)) ; sc2-constant: 2.0 supply per Zealot
           (* 2.0 (ht-fl enemy-dist 'adept 0.0)) ; sc2-constant: 2.0 supply per Adept
           (* 4.0 (ht-fl enemy-dist 'immortal 0.0)) ; sc2-constant: 4.0 supply per Immortal
           (* 4.0 (ht-fl enemy-dist 'archon 0.0)) ; sc2-constant: 4.0 supply per Archon
           (* 6.0 (ht-fl enemy-dist 'colossus 0.0)) ; sc2-constant: 6.0 supply per Colossus
           (* 3.0 (ht-fl enemy-dist 'disruptor 0.0))) ; sc2-constant: 3.0 supply per Disruptor
        0.0))
  (define enemy-pvp-heavy-archon-air-sup-main
    (if (eq? enemy-race 'Protoss)
        (+ (* 4.0 (ht-fl enemy-dist 'archon 0.0)) ; sc2-constant: 4.0 supply per Archon
           (* 2.0 (ht-fl enemy-dist 'phoenix 0.0)) ; sc2-constant: 2.0 supply per Phoenix
           (* 4.0 (ht-fl enemy-dist 'void-ray 0.0))) ; sc2-constant: 4.0 supply per Void Ray
        0.0))
  (define pvp-midgame-gnd-before-ht-window?
    (and (eq? race 'Protoss)
         (eq? enemy-race 'Protoss)
         (< frame 13440) ; pro-data: < 10:00 (13440f @ 22.4fps) PvP midgame Charge/Blink + Robo before HT window
         (not capital-or-heavy-air-active?)
         (< air-share 0.25) ; physics: ground-dominant PvP (< 25% enemy air)
         (< enemy-static-fort-cnt-main 6) ; physics: < 6 static fortifications
         (< enemy-pvp-heavy-archon-air-sup-main 8.0))) ; physics: < 8.0 enemy Archon/Phoenix/VoidRay supply
  (define (pvp-defer-templar-archive-now? eff-tot-ht)
    (and pvp-midgame-gnd-before-ht-window?
         (< (resource-ledger-avail-gas ledger) 650) ; physics: < 650G keeps gas focused on Charge/Blink + Robo before HT
         (or (= (count-equivalent-structures eff-tot-ht 'robotics-facility) 0)
             (= (count-equivalent-structures eff-tot-ht 'robotics-bay) 0)
             (and (> (count-equivalent-structures eff-tot-ht 'twilight-council) 0)
                  (not (or (memq 'blink r-upgs) (memq 'blink p-upgs)
                           (memq 'charge r-upgs) (memq 'charge p-upgs)))))))
  ;; W58-P0-3C(ii) (#5187317): Gate 3rd Protoss tech branch (TemplarArchive) on >= 0.65x army parity during 4:00..7:30.
  (define protoss-our-army-val-ta
    (if (eq? race 'Protoss)
        (if (and (frame-perception? fp) (> (fp-ally-army-val fp) 0.0))
            (exact->inexact (fp-ally-army-val fp))
            (for/fold ([av 0.0]) ([au (in-list (solver-candidate-unit-syms 'Protoss))])
              (+ av (* (exact->inexact (count-equivalent-units units au))
                       (exact->inexact (max 25 (sc2-combat-unit-resource-value au)))))))
        0.0))
  (define protoss-enemy-army-val-ta
    (max enemy-tot-val
         (exact->inexact (owm-control-signals-believed-army-value sig))
         (if sum (exact->inexact (opponent-world-summary-believed-total-army-value sum)) 0.0)))
  (define (protoss-midgame-hold-3rd-branch-ta? eff-tot-ht)
    (and (eq? race 'Protoss)
         (>= frame 5376) ; pro-data: >= 4:00 (5376f @ 22.4fps) midgame 3rd-branch tech gate (#5187317)
         (<= frame 10080) ; pro-data: <= 7:30 (10080f @ 22.4fps) midgame 3rd-branch tech gate
         (= (count-equivalent-structures rdy 'templar-archive) 0) ; physics: preserve W55 ready-TA -> PsiStorm once TA is built
         (< enemy-lurker-cnt-main 4.0) ; physics: preserve anti-Lurker splash waiver when >= 4 Lurkers confirmed
         (>= (+ (if (> (+ (count-equivalent-structures eff-tot-ht 'robotics-facility)
                          (count-equivalent-structures eff-tot-ht 'robotics-bay))
                       0)
                    1 0)
                (if (> (+ (count-equivalent-structures eff-tot-ht 'stargate)
                          (count-equivalent-structures eff-tot-ht 'fleet-beacon))
                       0)
                    1 0)
                (if (> (+ (count-equivalent-structures eff-tot-ht 'twilight-council)
                          (count-equivalent-structures eff-tot-ht 'dark-shrine))
                       0)
                    1 0))
             2) ; pro-data: >= 2 existing tech branches (e.g. Stargate/Robo + Twilight) before opening TemplarArchive
         (>= protoss-enemy-army-val-ta 600.0) ; physics: >= 600 confirmed/believed enemy army value
         (< protoss-our-army-val-ta (* 0.65 protoss-enemy-army-val-ta)))) ; governor-param: hold TemplarArchive until army parity >= 0.65x
  (define pvp-midgame-robo-splash-due?
    (and (eq? race 'Protoss)
         (eq? enemy-race 'Protoss)
         (>= frame 6720) ; pro-data: >= 5:00 (6720f @ 22.4fps) PvP midgame Robo splash window
         (not capital-or-heavy-air-active?)
         (< enemy-static-fort-cnt-main 6) ; physics: >= 6 static forts prioritizes Tempest siege over ground Robo splash
         (< air-share 0.25) ; physics: ground-dominant PvP (< 25% enemy air)
         (> (count-equivalent-structures rdy 'robotics-facility) 0)
         (>= r-bases 2) ; pro-data: >= 2 ready bases sustains RoboticsBay -> Colossus/Disruptor
         (>= workers 34) ; pro-data: >= 34 Probes sustains RoboticsBay without halting army production
         (>= (count-equivalent-structures (live-total-bldg-counts) 'gateway) 3) ; pro-data: >= 3 Gateways before RoboticsBay
         (>= enemy-pvp-gnd-sup-main 14.0))) ; physics: >= 14.0 Protoss ground supply demands real Robo splash
  (define (protoss-pvp-robo-splash-waiver? sym)
    (and pvp-midgame-robo-splash-due?
         (memq sym '(robotics-bay colossus disruptor))))
  (define t2-min-workers 33) ; pro-data: >= 33w on >= 2 bases unlocks T2 tech chain without starving 3rd-base units
  (define (tech-stage-econ-ready? tsym)
    (cond
      [(and (eq? tsym 'fleet-beacon)
            pvt-late-heavy-tank-main?
            (or (and (>= r-bases 3) (>= workers 44)) ; pro-data: W55-P0-1B/W63-P0-2 >= 44w on 3+ bases unlocks FleetBeacon Tempest wing vs heavy Tanks
                (and (>= r-bases 2)
                     (> (count-equivalent-structures (live-total-bldg-counts) 'stargate) 0)
                     (>= workers 36)))) ; pro-data: W63-P0-2 >= 36w on 2+ bases with existing Stargate upgrades straight to FleetBeacon (#5187702)
       #t]
      [(and unfulfilled-ready-splash-tech?
            (or (memq tsym T3-MID-TECH-SYMS) (memq tsym T3-CAPITAL-HIVE-SYMS)))
       #f]
      [(and (eq? tsym 'fleet-beacon)
            (or (and cap-air-committed?
                     (>= r-bases 2)
                     (>= workers 40)) ; pro-data: >= 40w unlocks Fleet Beacon Tempest response vs enemy capital air
                (and pvz-anti-lurker-tech-due?
                     (> (count-equivalent-structures rdy 'stargate) 0)
                     (>= r-bases 3)
                     (>= workers 42)) ; pro-data: >= 42w on 3+ bases unlocks Skytoss Carrier/Tempest vs >= 4 Lurkers
                (and (>= enemy-static-fort-cnt-main 6) ; pro-data: >= 6 static fortifications unlocks Fleet Beacon Tempest siege
                     (>= r-bases 3)
                     (>= workers 50)))) ; pro-data: >= 50w on 3+ bases funds Stargate -> Fleet Beacon Tempest siege
       #t]
      [(and cap-air-committed?
            (memq tsym '(fusion-core infestation-pit hive greater-spire))
            (>= r-bases 3)
            (>= workers 44)) ; pro-data: >= 44w on 3+ bases unlocks Fusion Core / Hive / Greater Spire vs capital air
       #t]
      [(memq tsym '(lurker lurker-den lurker-den-mp))
       (or (and zerg-anti-mass-stalker-main?
                (>= t-bases 3)
                (>= workers (+ (* 2 SC2-IDEAL-WORKERS-PER-MINERAL-LINE) 4))) ; pro-data: >= 36w on 3+ bases unlocks Lurker Den vs mass Stalkers
           (and (not zerg-t1-pressure-deficit?)
                (if (eq? enemy-race 'Zerg) (>= r-bases 3) (>= t-bases 3))
                (>= workers (if (>= existing-mid-t3 1) 56 (if (eq? enemy-race 'Zerg) 44 42))) ; pro-data: >= 44w ZvZ, >= 42w standard
                (or (>= (count-equivalent-units units 'drone) 50) ; pro-data: >= 50 Drones leaves >= 49 Drones after Lurker Den morph
                    (>= (count-equivalent-units units 'hydralisk) 2) ; physics: >= 2 Hydralisks ready to morph Lurkers
                    (>= queen-sustain-share-main 0.25))))] ; pro-data: >= 25% Queen sustain prioritizes Lurkers
      [(memq tsym T3-CAPITAL-HIVE-SYMS)
       (define zerg-peaceful-pre8m-hold?
         (and (eq? race 'Zerg)
              (< frame 10800) ; pro-data: < 8:02 (10800f) holds Hive-tier buildings until 8m army benchmark is met
              (>= workers 56) ; pro-data: >= 56w high-saturation ZvT/ZvP Drone push holds InfestationPit until 8:02
              (not imminent-home-danger?)
              (< (owm-control-signals-enemy-upgrade-advantage sig) 1)
              (<= (ht-fl bilat 'own-total-resources-lost 0.0) 0.0)))
       (and (not zerg-peaceful-pre8m-hold?)
            (not (and zerg-t1-pressure-deficit? (memq tsym '(infestation-pit hive))))
            (or (not (eq? race 'Protoss))
                (>= (count-equivalent-structures (live-total-bldg-counts) 'gateway)
                    protoss-gw-backbone-floor)) ; pro-data: finish Gateway backbone before non-emergency Fleet Beacon
            (or (and attrition-equalizer-active?
                     (not zerg-t1-pressure-deficit?)
                     (memq tsym '(infestation-pit hive))
                     (>= r-bases 3)
                     (>= workers 42)) ; pro-data: >= 42w unlocks Viper Hive equalizer when not under <0.75*s_safe T1 flood
                (and (eq? tsym 'infestation-pit)
                     (>= r-bases 3)
                     (>= workers 52) ; pro-data: >= 52w on 3+ bases unlocks InfestationPit after +1 or during +2
                     (or (and (>= frame 10800) ; pro-data: >= 8:02 post-8m checkpoint InfestationPit unlock once +1 done
                              (ormap (lambda (u1) (memq u1 r-upgs))
                                     '(zerg-melee-weapons-1 zerg-missile-weapons-1 zerg-ground-armor-1)))
                         (ormap (lambda (u2) (or (memq u2 r-upgs) (memq u2 p-upgs)))
                                '(zerg-melee-weapons-2 zerg-missile-weapons-2 zerg-ground-armor-2))))
                (and (eq? tsym 'hive)
                     (>= r-bases 3)
                     (>= workers 54) ; pro-data: >= 54w morphs Hive once +2 is underway or researched
                     (ormap (lambda (u2) (or (memq u2 r-upgs) (memq u2 p-upgs)))
                            '(zerg-melee-weapons-2 zerg-missile-weapons-2 zerg-ground-armor-2
                              zerg-flyer-weapons-2 zerg-flyer-armor-2)))
                (and (>= r-bases 3) (>= workers 62))))] ; pro-data: >= 3 bases & >= 62w unlocks Capital tech
      [(memq tsym T3-MID-TECH-SYMS)
       (and (not (and zerg-t1-pressure-deficit? (eq? tsym 'lurker-den)))
            (or (not (eq? race 'Protoss))
                (protoss-templar-gas-float-waiver? tsym)
                (protoss-3b-splash-waiver? tsym)
                (protoss-anti-lurker-tech-waiver? tsym)
                (protoss-pvp-robo-splash-waiver? tsym)
                (>= (count-equivalent-structures (live-total-bldg-counts) 'gateway)
                    protoss-gw-backbone-floor)) ; pro-data: finish Gateway backbone before 1st/2nd Protoss T3 branch
            (or (protoss-pvp-robo-splash-waiver? tsym)
                (protoss-anti-lurker-tech-waiver? tsym)
                (and (or econ-lead-consolidating?
                         attrition-equalizer-active?
                         (protoss-3b-splash-waiver? tsym)
                         (>= queen-sustain-share-main 0.30)) ; pro-data: >= 30% mass-Queen sustain unlocks Ghost/RoboBay/LurkerDen
                     (= existing-mid-t3 0)
                     (>= r-bases 2)
                     (>= workers 36)) ; pro-data: >= 36w on 2+ bases unlocks 1st splash/equalizer tech on lead/bleed/Roach-Hydra/Queens
                (and (protoss-templar-gas-float-waiver? tsym)
                     (>= r-bases 2)
                     (>= workers 36)) ; pro-data: >= 400G float on >= 4 Gateways & >= 36w unlocks Templar Archive
                (and (eq? tsym 'ghost-academy) tvp-ghost-emp-econ-ok?) ; pro-data: 3b or 2b+44w+150G unlocks GhostAcademy vs Chargelot/Archon/HT
                (and (>= r-bases 3)
                     (>= workers (if (>= existing-mid-t3 1) 62 52)))))] ; pro-data: 1st T3 at 52w, 2nd T3 branch at 62w
      [(and (or req-aa? (>= cloak-risk CC-DETECTOR-CLOAK-LO))
            (memq tsym '(lair hydralisk-den spire greater-spire
                         stargate fleet-beacon robotics-facility twilight-council
                         engineering-bay forge factory starport starport-techlab
                         armory fusion-core cybernetics-core)))
       #t]
      [(eq? tsym 'hydralisk-den)
       (if (eq? enemy-race 'Zerg)
           (if zvz-enemy-roach-rav-active-main?
               (and (>= t-bases 3) (or (>= workers 42) (>= frame 8736))) ; pro-data: W62-P0-2C ZvZ vs Roach/Ravager unlocks HydraDen at >= 42w or >= 6:30 on 3+ Hatcheries (#5189241)
               (and (>= r-bases 3) (>= workers 44))) ; pro-data: ZvZ holds Hydralisk Den until >= 44w on >= 3 bases
           (and (>= r-bases 2)
                (or (>= workers 33) ; pro-data: >= 2 bases & >= 33w unlocks Hydralisk Den in ZvT/ZvP
                    (and (>= g-tech CC-GOAL-TECH-UNLOCK-FLOOR) (>= workers t2-min-workers)))))]
      [(memq tsym '(roach-warren baneling-nest))
       (and (> (count-equivalent-structures rdy 'spawning-pool) 0)
            (>= workers 19))] ; pro-data: >= 19w unlocks T1.5 Spawning-Pool buildings (Roach Warren / Baneling Nest)
      [else
       (define cheese-rec-backbone?
         (and (bo-front-result? bo-front)
              (memq (bo-front-result-branched-reason bo-front)
                    '(cheese-fallback-followup cheese-deflected-followup cheese-rush-defend))
              (memq tsym '(engineering-bay evolution-chamber lair robotics-facility forge twilight-council factory starport))
              (>= workers 26))) ; pro-data: >= 26w on >= 2 bases unlocks post-4:00 cheese-recovery T1.5/T2 backbone
       (and (>= r-bases 2)
            (or cheese-rec-backbone?
                (>= workers 33) ; pro-data: >= 2 bases & >= 33w unlocks T2 tech chain
                (and (>= g-tech CC-GOAL-TECH-UNLOCK-FLOOR) (>= workers t2-min-workers))))]))

  (define CORE-T2-CHAIN-SYMS
    '(lair roach-warren hydralisk-den spire baneling-nest evolution-chamber
      robotics-facility twilight-council stargate forge
      factory starport engineering-bay barracks-techlab barracks-reactor))

  (define zerg-t15-pool-tech-override?
    (and (eq? race 'Zerg)
         (not (eq? posture 'defend-worker-rush))
         (> (count-equivalent-structures rdy 'spawning-pool) 0)
         (>= workers 19) ; pro-data: >= 19w T1.5 Spawning-Pool tech unlock even under pressure
         (or (not early-inner-breach?)
             (>= (resource-ledger-avail-min ledger) 150)))) ; physics: >= 150M funds Roach Warren without starving inner defense

  (define etas-enab (macro-step-input-in-progress-etas-sec input))
  (define nfree-enab (macro-step-input-slot-next-free-sec input))
  (define (any-upg-progress>=? upg-syms min-prog)
    (for/or ([us (in-list upg-syms)])
      (cond
        [(memq us r-upgs) #t]
        [else
         (define nd (lookup-sc2-tech-node us))
         (define dur-s
           (if nd (/ (exact->inexact (max 1 (sc2-tech-node-build-frames nd))) SC2-FASTER-FPS) 114.0)) ; physics: LotV +1 duration
         (define slot-s (and nd (sc2-tech-node-producer-slot nd)))
         (define rslot-s
           (and slot-s (string->symbol (string-append (symbol->string slot-s) "-research"))))
         (define rem-eta
           (or (and (hash? etas-enab) (hash-ref etas-enab us #f))
               (and (memq us p-upgs) rslot-s (hash? nfree-enab) (hash-ref nfree-enab rslot-s #f))
               (and (memq us p-upgs) slot-s (hash? nfree-enab) (hash-ref nfree-enab slot-s #f))))
         (cond
           [(and (real? rem-eta) (>= rem-eta 0.0))
            (>= (- 1.0 (/ (exact->inexact rem-eta) dur-s)) (- min-prog 1e-6))]
           [(and (memq us p-upgs) (>= frame 8064)) ; pro-data: >= 6:00 pending +1 without explicit ETA treated as >=55%
            (<= min-prog 0.55)]
           [else #f])])))

  ;; Unconditional T0 core tech-prerequisite rebuild (e.g. destroyed CyberneticsCore / SpawningPool / Barracks)
  ;; even under `imminent-home-danger?` on 1 base, so WarpGates/Larvae never lock out Stalker/Adept/Ling/Marine!
  (when handoff-active?
    (define eff-tot-recov (live-total-bldg-counts))
    (define core-t1-sym
      (case race
        [(Protoss) (and (= (count-equivalent-structures eff-tot-recov 'cybernetics-core) 0)
                        (> (count-equivalent-structures eff-tot-recov 'gateway) 0)
                        'cybernetics-core)]
        [(Zerg)    (and (= (count-equivalent-structures eff-tot-recov 'spawning-pool) 0) 'spawning-pool)]
        [else      (and (= (count-equivalent-structures eff-tot-recov 'barracks) 0)
                        (> (count-equivalent-structures eff-tot-recov 'supply-depot) 0)
                        'barracks)]))
    (when core-t1-sym
      (try-promote-tech! core-t1-sym 'T0-survival 'destroyed-core-t1-recovery))
    (define destroyed-or-overdue-bay-sym
      (and (>= r-bases 3) ; pro-data: >= 3 bases never stays at 0 primary upgrade bays
           (>= workers 36) ; pro-data: >= 36w 3-base economy sustains primary upgrade bay rebuild
           (not early-inner-breach?)
           (case race
             [(Protoss)
              (and (= (count-equivalent-structures eff-tot-recov 'forge) 0)
                   (>= (count-equivalent-structures eff-tot-recov 'gateway) 3) ; pro-data: >= 3 Gateways before Forge rebuild
                   (or (>= frame 9408) ; pro-data: >= 7:00 overdue 3-base Forge recovery
                       (ormap (lambda (up) (memq up r-upgs))
                              '(protoss-ground-weapons-1 protoss-ground-armor-1 protoss-shields-1)))
                   'forge)]
             [(Terran)
              (and (= (count-equivalent-structures eff-tot-recov 'engineering-bay) 0)
                   (or (>= frame 9408) ; pro-data: >= 7:00 overdue 3-base Engineering Bay recovery
                       (ormap (lambda (up) (memq up r-upgs))
                              '(terran-infantry-weapons-1 terran-infantry-armor-1 hisec-auto-tracking)))
                   'engineering-bay)]
             [else
              (and (= (count-equivalent-structures eff-tot-recov 'evolution-chamber) 0)
                   (or (>= frame 9408) ; pro-data: >= 7:00 overdue 3-base Evolution Chamber recovery
                       (ormap (lambda (up) (memq up r-upgs))
                              '(zerg-melee-weapons-1 zerg-missile-weapons-1 zerg-ground-armor-1)))
                   'evolution-chamber)])))
    (when (and destroyed-or-overdue-bay-sym
               (or (not imminent-home-danger?)
                   (>= (resource-ledger-avail-min ledger) 150))) ; physics: >= 150M funds bay rebuild without starving immediate defender
      (try-promote-tech! destroyed-or-overdue-bay-sym 'T1-core 'destroyed-upgrade-bay-recovery)))

  ;; W53-P0-1 (#5185884): Against >= 4 confirmed Lurkers, immediately accelerate missing TemplarArchive
  ;; or RoboticsBay at T1-core (even during non-critical defend-rush) so Protoss never waits until 14:14!
  (when (and pvz-anti-lurker-tech-due?
             (not (eq? posture 'defend-worker-rush))
             (>= (resource-ledger-avail-min ledger) 150) ; sc2-constant: >= 150M funds TemplarArchive / RoboticsBay / TwilightCouncil
             (>= (resource-ledger-avail-gas ledger) 100)) ; sc2-constant: >= 100G funds TwilightCouncil / RoboticsBay / TemplarArchive
    (define eff-tot-lk (live-total-bldg-counts))
    (cond
      [(and (= (count-equivalent-structures eff-tot-lk 'robotics-bay) 0)
            (> (count-equivalent-structures rdy 'robotics-facility) 0))
       (try-promote-tech! 'robotics-bay 'T1-core 'pvz-anti-lurker-splash)]
      [(= (count-equivalent-structures eff-tot-lk 'templar-archive) 0)
       (try-promote-tech! 'templar-archive 'T1-core 'pvz-anti-lurker-splash)]))

  ;; W62-P0-2C (#5189241): ZvZ enemy Roach/Ravager escalates Lair (<= 5:30 / >= 38w) +
  ;; HydraliskDen (<= 6:30 / >= 42w) at T1-core strictly ahead of handoff-tech-chain / 4th Hatch / Queens!
  (when (and handoff-active?
             zvz-enemy-roach-rav-active-main?
             (not (eq? posture 'defend-worker-rush))
             (>= t-bases 3) ; pro-data: >= 3 Hatcheries ZvZ macro backbone
             (> (count-equivalent-structures rdy 'spawning-pool) 0))
    (define lt-zvz-rh (live-total-bldg-counts))
    (when (and (= (count-equivalent-structures lt-zvz-rh 'lair) 0)
               (or (>= workers 38) (>= frame 7392))) ; pro-data: <= 5:30 (7392f) / >= 38w fast ZvZ Lair
      (try-promote-tech! 'lair 'T1-core 'zvz-roach-fast-lair))
    (when (and (> (count-equivalent-structures rdy 'lair) 0)
               (= (count-equivalent-structures lt-zvz-rh 'hydralisk-den) 0)
               (or (>= workers 42) (>= frame 8736))) ; pro-data: <= 6:30 (8736f) / >= 42w fast ZvZ HydraliskDen
      (try-promote-tech! 'hydralisk-den 'T1-core 'zvz-roach-fast-hydra-den)))

  (when (and (or handoff-active?
                 (and (>= r-bases 2) (>= workers 42) (>= frame 8064))) ; pro-data: >= 6:00 2-base >= 42w pinned defense unlocks bay/tier enablers
             (or (not imminent-home-danger?) mature-econ-tech-override? zerg-t15-pool-tech-override?))
    (when (and handoff
               (not (and suspect-corner-float? (< ally-flyer-aa-sup 8.0))) ; physics: hold non-flyer tech-chain while building air hunters
               (pair? (bo-handoff-spec-tech-chain handoff))
               (or (not (eq? race 'Protoss))
                   req-aa?
                   (>= cloak-risk CC-DETECTOR-CLOAK-LO)
                   (and (protoss-templar-gas-float-waiver? 'templar-archive)
                        (memq 'templar-archive (bo-handoff-spec-tech-chain handoff)))
                   (>= (count-equivalent-structures (live-total-bldg-counts) 'gateway)
                       protoss-gw-backbone-floor)) ; pro-data: finish Gateway backbone before non-emergency Protoss handoff-tech-chain
               (or (>= r-bases 2) zerg-t15-pool-tech-override?))
      (define eff-tot-hc (live-total-bldg-counts))
      (define templar-only-hc-waiver?
        (and (eq? race 'Protoss)
             (not req-aa?)
             (< cloak-risk CC-DETECTOR-CLOAK-LO)
             (< (count-equivalent-structures eff-tot-hc 'gateway) protoss-gw-backbone-floor)))
      (define GND-ONLY-TECH-CHAIN-SYMS
        '(baneling-nest lurker-den roach-warren evolution-chamber ultralisk-cavern robotics-bay dark-shrine))
      (define next-tech
        (findf (lambda (tsym)
                 (and (or (not templar-only-hc-waiver?)
                          (memq tsym '(twilight-council templar-archive)))
                      (not (and (eq? tsym 'templar-archive)
                                (or (pvp-defer-templar-archive-now? eff-tot-hc)
                                    (protoss-midgame-hold-3rd-branch-ta? eff-tot-hc)))) ; physics: PvP/midgame < 0.65x army parity defers Templar Archive
                      (not (tech-satisfied? tsym rdy eff-tot-hc units r-upgs p-upgs 1))
                      (not (and (eq? tsym 'starport-reactor)
                                (or (not handoff-active?) ; physics: never attach StarportReactor via tech-chain pre-handoff
                                    (and (>= cloak-risk 0.40) ; governor-param: >= 0.40 cloak risk reserves lone Starport for Raven TechLab
                                         (= (count-equivalent-units units 'raven) 0)
                                         (< (count-equivalent-structures eff-tot-hc 'starport) 2)))))
                      (not (and (memq tsym GND-ONLY-TECH-CHAIN-SYMS)
                                (or (and capital-or-heavy-air-active?
                                         (or (>= air-share 0.75) ; physics: >= 75% enemy air skips ground-only tech-chain buildings
                                             (and imminent-home-danger? (< (resource-ledger-avail-min ledger) 450)))) ; physics: < 450M under air siege feeds AA
                                    (and zvz-muta-flock-main?
                                         (< (+ (* 2.0 (exact->inexact (count-equivalent-units units 'hydralisk))) ; sc2-constant: 2.0 supply per Hydralisk
                                               (* 2.0 (exact->inexact (count-equivalent-units units 'corruptor)))) ; sc2-constant: 2.0 supply per Corruptor
                                            (* 2.0 zvz-muta-cnt-main)))))))) ; sc2-constant: 2.0 supply per Mutalisk -> defer ground-only T3 until AA covers flock
               (bo-handoff-spec-tech-chain handoff)))
      (define protoss-reaper-hold-greedy-tech?
        (or protoss-early-reaper-or-breach-block? ; physics: W58-P0-3C(i) block Robo/Stargate/Twilight/Forge during < 6:00 mass-Reaper or breach
            (and (eq? race 'Protoss)
                 early-mass-reaper-threat?
                 (< (count-equivalent-units units 'stalker)
                    (max 4 (inexact->exact (ceiling (* 0.65 enemy-reaper-cnt-main)))))))) ; physics: W57-P0-3 defer greedy tech until Stalker defense covers Reapers
      (when (and next-tech
                 (not (and protoss-reaper-hold-greedy-tech?
                           (memq next-tech '(stargate robotics-facility twilight-council forge
                                             fleet-beacon robotics-bay templar-archive dark-shrine))))
                 (tech-stage-econ-ready? next-tech)
                 (or (not imminent-home-danger?)
                     (let-values ([(act-s _m) (resolve-prereq-chain next-tech rdy eff-tot-hc units r-upgs p-upgs)])
                       (memq (or act-s next-tech) CORE-PRESSURE-SAFE-TECH-SYMS))))
        (define chain-tier
          (if (or (memq next-tech CORE-T2-CHAIN-SYMS)
                  (and (eq? next-tech 'ghost-academy) tvp-ghost-emp-econ-ok?) ; pro-data: 3b or 2b+44w+150G TvP GhostAcademy at T1-core
                  (and (>= g-tech 0.65) (>= workers 48))) ; pro-data: >= 48w + neural tech promotes T2.5/T3 chain to T1-core
              'T1-core
              'T2-macro))
        (try-promote-tech! next-tech chain-tier 'handoff-tech-chain)))

    (for ([kv (in-list (sort (hash->list comp-mix)
                             (lambda (a b)
                               (if (= (cdr a) (cdr b))
                                   (symbol<? (car b) (car a))
                                   (> (cdr a) (cdr b))))))]
          #:when (>= (cdr kv) CC-COUNTER-TECH-WEIGHT-MIN))
      (define u (car kv))
      (unless (tech-prereqs-ready? u rdy units r-upgs)
        (define is-t3?
          (memq u '(ultralisk brood-lord viper lurker battlecruiser thor ghost carrier tempest colossus high-templar archon disruptor)))
        (define-values (prereq-act-s _prereq-m)
          (resolve-prereq-chain u rdy (live-total-bldg-counts) units r-upgs p-upgs))
        (define missing-core-t1-tech?
          (and prereq-act-s
               (memq prereq-act-s '(cybernetics-core spawning-pool barracks gateway))
               #t))
        (define missing-pool-bldg?
          (and prereq-act-s (memq prereq-act-s '(roach-warren baneling-nest)) #t))
        (define have-gw-ct
          (if (eq? race 'Protoss) (count-equivalent-structures (live-total-bldg-counts) 'gateway) 0))
        (define block-pure-gnd-stargate?
          (and (eq? race 'Protoss)
               (memq u '(void-ray phoenix oracle tempest carrier))
               pure-enemy-ground-no-sg-col-lurk?
               (< have-gw-ct protoss-gw-backbone-floor))) ; pro-data: finish Gateway backbone before Stargate vs pure ground
        (define block-zvz-early-hydra-lurker?
          (and (eq? race 'Zerg)
               (eq? enemy-race 'Zerg)
               (or (and (not req-aa?)
                        (not zvz-muta-flock-main?) ; physics: W54-P1-5 >= 4 ZvZ Mutalisks immediately unlocks Hydralisk Den
                        (memq u '(hydralisk lurker))
                        (if (and (eq? u 'hydralisk) zvz-enemy-roach-rav-active-main?)
                            (or (< t-bases 3) (and (< workers 42) (< frame 8736))) ; pro-data: W62-P0-2C unlock ZvZ HydraDen at >= 42w or >= 6:30 on 3+ bases vs Roaches
                            (or (< r-bases 3) (< workers 44)))) ; pro-data: ZvZ holds Hydra/Lurker Den until >= 44w on >= 3 bases
                   (and zvz-muta-flock-main?
                        (eq? u 'lurker) ; physics: W54-P1-5 defer 150G ground-only LurkerDen until mobile AA covers ZvZ Mutalisk flock
                        (< (+ (* 2.0 (exact->inexact (count-equivalent-units units 'hydralisk))) ; sc2-constant: 2.0 supply per Hydralisk
                              (* 2.0 (exact->inexact (count-equivalent-units units 'corruptor)))) ; sc2-constant: 2.0 supply per Corruptor
                           (* 2.0 zvz-muta-cnt-main)))))) ; sc2-constant: 2.0 supply per Mutalisk
        (define block-protoss-t3-before-gw?
          (and (eq? race 'Protoss)
               (or is-t3? (eq? u 'dark-templar))
               (not (and (memq u '(tempest carrier)) cap-air-committed?))
               (not (protoss-3b-splash-waiver? u))
               (not (protoss-pvp-robo-splash-waiver? u))
               (not (and (memq u '(high-templar archon))
                         (memq prereq-act-s '(twilight-council templar-archive))
                         (protoss-templar-gas-float-waiver? 'templar-archive)))
               (< have-gw-ct protoss-gw-backbone-floor))) ; pro-data: finish Gateway backbone before 1st/2nd Protoss T3 branch
        (define block-zerg-deficit-t3?
          (and zerg-t1-pressure-deficit?
               (not (and zerg-anti-mass-stalker-main?
                         (or (memq u '(lurker viper))
                             (memq prereq-act-s '(lurker-den lurker-den-mp infestation-pit hive)))))
               (or (memq u '(lurker viper infestor ultralisk brood-lord))
                   (memq prereq-act-s '(lurker-den lurker-den-mp infestation-pit hive)))))
        (define hold-thor-armory-before-viking1?
          (and (eq? race 'Terran)
               (not terran-heavy-cap-air-main?) ; physics: W57-P0-1 >= 12 supply capital air never delays Armory/FactoryTechLab for Thors
               (memq u '(thor raven battlecruiser))
               (> (count-equivalent-structures rdy 'starport) 0)
               (= (+ (count-equivalent-units units 'viking-fighter)
                     (count-equivalent-units units 'thor))
                  0)
               (or (< (resource-ledger-avail-min ledger) 450) ; physics: < 450M starts Viking #1 + 2nd Starport before Armory/TechLab
                   (< (resource-ledger-avail-gas ledger) 225)))) ; physics: < 225G preserves 75G Viking #1 + 100G Starport #2
        (define block-protoss-reaper-greedy-tech?
          (and (eq? race 'Protoss)
               (or protoss-early-reaper-or-breach-block?
                   (and early-mass-reaper-threat?
                        (< (count-equivalent-units units 'stalker)
                           (max 4 (inexact->exact (ceiling (* 0.65 enemy-reaper-cnt-main))))))) ; physics: W57-P0-3 + W58-P0-3C keep gas/minerals in Stalkers until Reaper flood covered
               (or (memq u '(void-ray oracle phoenix tempest carrier immortal colossus disruptor high-templar dark-templar archon))
                   (and prereq-act-s
                        (memq prereq-act-s '(stargate robotics-facility twilight-council forge
                                             fleet-beacon robotics-bay templar-archive dark-shrine))))))
        (define block-protoss-pvp-early-ht?
          (and (eq? race 'Protoss)
               (or (memq u '(high-templar archon))
                   (eq? prereq-act-s 'templar-archive))
               (or (pvp-defer-templar-archive-now? (live-total-bldg-counts))
                   (protoss-midgame-hold-3rd-branch-ta? (live-total-bldg-counts)))))
        (define econ-allows?
          (or missing-core-t1-tech? ; physics: always rebuild destroyed CyberneticsCore/SpawningPool/Barracks/Gateway on 1 base under attack
              (and (not block-pure-gnd-stargate?)
                   (not block-zvz-early-hydra-lurker?)
                   (not block-protoss-t3-before-gw?)
                   (not block-protoss-reaper-greedy-tech?)
                   (not block-protoss-pvp-early-ht?)
                   (not block-zerg-deficit-t3?)
                   (not hold-thor-armory-before-viking1?)
                   (not (and is-t3? unfulfilled-ready-splash-tech?))
                   (or (not imminent-home-danger?)
                       mature-econ-tech-override?
                       (and zerg-t15-pool-tech-override? missing-pool-bldg?))
                   (or (not imminent-home-danger?)
                       (and prereq-act-s (memq prereq-act-s CORE-PRESSURE-SAFE-TECH-SYMS)))
                   (or (and req-aa? (sc2-unit-can-attack-air? (if (eq? u 'viking-fighter) 'viking u)))
                       (and missing-pool-bldg?
                            (> (count-equivalent-structures rdy 'spawning-pool) 0)
                            (>= workers 19)) ; pro-data: >= 19w unlocks Roach Warren / Baneling Nest buildings
                       (and capital-or-heavy-air-active?
                            (memq u '(raven viper high-templar archon))
                            (>= r-bases 3)
                            (>= workers 44)) ; pro-data: >= 44w on 3+ bases unlocks anti-capital caster tech
                       (and (eq? u 'lurker)
                            (if (eq? enemy-race 'Zerg) (>= r-bases 3) (>= t-bases 3))
                            (or (and zerg-anti-mass-stalker-main?
                                     (>= workers (+ (* 2 SC2-IDEAL-WORKERS-PER-MINERAL-LINE) 4))) ; pro-data: >= 36w on 3+ bases unlocks Lurker vs mass Stalkers
                                (>= (count-equivalent-units units 'drone) (if (>= existing-mid-t3 1) 56 50)) ; pro-data: >= 50 Drones leaves >= 49 Drones after Lurker Den morph
                                (and (>= workers (if (eq? enemy-race 'Zerg) 44 42)) ; pro-data: >= 44w ZvZ, >= 42w standard
                                     (or (>= (count-equivalent-units units 'hydralisk) 2)
                                         (>= queen-sustain-share-main 0.25)))))
                       (and (not is-t3?)
                            (>= r-bases 2)
                            (or (>= workers 32) ; pro-data: >= 32w unlocks T2 unit tech
                                (and (>= g-tech CC-GOAL-TECH-UNLOCK-FLOOR) (>= workers t2-min-workers))))
                       (and is-t3?
                            (not (eq? u 'lurker)) ; physics: Lurker Den consumes a Drone -> governed by dedicated >=50w / >=2 Hydra clause above
                            (or (and (or econ-lead-consolidating?
                                         attrition-equalizer-active?
                                         (protoss-3b-splash-waiver? u)
                                         (>= queen-sustain-share-main 0.30)) ; pro-data: >= 30% mass-Queen sustain unlocks T3 counters
                                     (= existing-mid-t3 0)
                                     (memq u '(colossus high-templar archon disruptor viper ghost))
                                     (>= r-bases 2)
                                     (>= workers 36)) ; pro-data: >= 36w unlocks 1st splash/equalizer unit tech
                                (and (eq? u 'ghost) tvp-ghost-emp-econ-ok?) ; pro-data: 3b or 2b+44w+150G unlocks TvP GhostAcademy
                                (and (eq? u 'brood-lord)
                                     (or zerg-hive-broodlord-escalation?
                                         zvt-heavy-tank-hive-escalation?
                                         (> (count-equivalent-structures rdy 'greater-spire) 0))
                                     (>= workers (if zvt-heavy-tank-hive-escalation? 44 50))) ; pro-data: >= 44w vs >=6 Tanks / >= 50w general unlocks GreaterSpire->BroodLord
                                (and (memq u '(tempest carrier))
                                     (or (and pvt-late-heavy-tank-main?
                                              (or (and (>= r-bases 3) (>= workers 44)) ; pro-data: W55-P0-1B/W63-P0-2 >= 44w on 3+ bases unlocks Tempest/Carrier wing vs heavy Tanks
                                                  (and (>= r-bases 2)
                                                       (> (count-equivalent-structures (live-total-bldg-counts) 'stargate) 0)
                                                       (>= workers 36)))) ; pro-data: W63-P0-2 >= 36w on 2+b with existing Stargate upgrades to FleetBeacon/Tempest
                                         (and (eq? u 'tempest)
                                              (>= enemy-static-fort-cnt-main 6) ; pro-data: >= 6 static fortifications unlocks Tempest siege
                                              (>= r-bases 3)
                                              (>= workers 50)))) ; pro-data: >= 50w on 3+ bases unlocks Stargate -> FleetBeacon Tempest
                                (and (protoss-templar-gas-float-waiver? u)
                                     (>= r-bases 2)
                                     (>= workers 36)) ; pro-data: >= 400G float on >= 4 Gateways & >= 36w unlocks Templar Archive
                                (protoss-pvp-robo-splash-waiver? u) ; pro-data: PvP >= 14 supply ground past 5:30 with Robo ready unlocks RoboticsBay
                                (and (>= r-bases 3)
                                     (>= workers (if (>= existing-mid-t3 1) 62 CC-T3-TECH-MIN-WORKERS))))))))) ; pro-data: 62w before 2nd T3 branch
        (when (and econ-allows?
                   (not (and pvz-anti-muta-aa-deficit-main?
                             (memq u '(immortal colossus disruptor high-templar archon dark-templar))))) ; physics: W61-P0-2E defer non-AA Robo/RoboBay/Archive/Shrine until anti-Muta AA parity
          (try-promote-tech! u
                             (cond
                               [missing-core-t1-tech? 'T0-survival]
                               [(or req-aa?
                                    (not is-t3?)
                                    attrition-equalizer-active?
                                    (protoss-3b-splash-waiver? u)
                                    (protoss-pvp-robo-splash-waiver? u)
                                    (>= queen-sustain-share-main 0.30)
                                    (and (memq u '(tempest carrier))
                                         pvt-late-heavy-tank-main?
                                         (or (and (>= r-bases 3) (>= workers 44))
                                             (and (>= r-bases 2)
                                                  (> (count-equivalent-structures (live-total-bldg-counts) 'stargate) 0)
                                                  (>= workers 36)))) ; pro-data: W55-P0-1B/W63-P0-2 anti-Tank Tempest wing at T1-core
                                    (and (eq? u 'tempest) (>= enemy-static-fort-cnt-main 6) (>= r-bases 3) (>= workers 50))
                                    (and (eq? u 'ghost) tvp-ghost-emp-econ-ok?)
                                    (and (eq? u 'brood-lord)
                                         (or zerg-hive-broodlord-escalation?
                                             zvt-heavy-tank-hive-escalation?
                                             (and (> (count-equivalent-structures rdy 'greater-spire) 0)
                                                  (< (count-equivalent-units units 'brood-lord) 4))))
                                    (and (>= g-tech 0.65) (>= workers 52))) ; pro-data: >= 52w T3 core unlock
                                'T1-core]
                               [else 'T2-macro])
                             'counter-unit-tech))))
    ;; W60-P0-2B (#5188742/#5188638/#5188716): Promote Ghost Academy at T1-core on TvP EMP triggers
    (when (and tvp-ghost-emp-triggered?
               tvp-ghost-emp-econ-ok?
               (> (count-equivalent-structures rdy 'barracks) 0)
               (= (count-equivalent-structures (live-total-bldg-counts) 'ghost-academy) 0))
      (try-promote-tech! 'ghost-academy 'T1-core 'tvp-ghost-emp-academy))
    ;; W55-P0-1B (#5185902) + W63-P0-2 (#5187702): Against heavy Siege Tanks, promote Stargate -> Fleet Beacon at T1-core!
    (when (and pvt-late-heavy-tank-main?
               (or (and (>= r-bases 3) (>= workers 44)) ; pro-data: >= 44w on 3+ bases sustains anti-Tank Stargate -> FleetBeacon wing
                   (and (>= r-bases 2)
                        (> (count-equivalent-structures (live-total-bldg-counts) 'stargate) 0)
                        (>= workers 36))) ; pro-data: >= 36w on 2+ bases with existing Stargate upgrades straight to FleetBeacon
               (or (not unfulfilled-ready-splash-tech?)
                   (>= e-tank-cnt-pre 5.0))) ; physics: W63-P0-2 >= 5 Tanks never blocks FleetBeacon behind ground splash tech
      (try-promote-tech! 'stargate 'T1-core 'pvt-anti-tank-skytoss-wing)
      (when (> (count-equivalent-structures rdy 'stargate) 0)
        (try-promote-tech! 'fleet-beacon 'T1-core 'pvt-anti-tank-skytoss-wing)))
    ;; W54-P1-5 (#5185032): Confirmed >= 4 ZvZ Mutalisks immediately fast-tracks Hydralisk Den at T1-core
    (when (and zvz-muta-flock-main?
               (> (count-equivalent-structures rdy 'lair) 0)
               (= (count-equivalent-structures (live-total-bldg-counts) 'hydralisk-den) 0))
      (try-promote-tech! 'hydralisk-den 'T1-core 'zvz-anti-muta-hydra-den))
    (when (and protoss-3b-roach-hydra-splash-due?
               (not pvz-anti-muta-aa-deficit-main?) ; physics: W61-P0-2E defer RoboticsBay/TemplarArchive until anti-Muta AA parity
               (not unfulfilled-ready-splash-tech?)
               (or (not imminent-home-danger?) mature-econ-tech-override?)
               (= (for/sum ([s (in-list T3-MID-TECH-SYMS)])
                    (if (> (count-equivalent-structures (live-total-bldg-counts) s) 0) 1 0))
                  0))
      (define lt-p3 (live-total-bldg-counts))
      (define splash-p3-sym
        (cond
          [(and (> (count-equivalent-structures lt-p3 'robotics-facility) 0)
                (> (count-equivalent-structures lt-p3 'twilight-council) 0))
           (if (and (not (protoss-midgame-hold-3rd-branch-ta? lt-p3))
                    (>= (+ (ht-fl comp-mix 'high-templar 0.0) (ht-fl comp-mix 'archon 0.0))
                        (ht-fl comp-mix 'colossus 0.0)))
               'templar-archive
               'robotics-bay)]
          [(> (count-equivalent-structures lt-p3 'robotics-facility) 0) 'robotics-bay]
          [(and (> (count-equivalent-structures lt-p3 'twilight-council) 0)
                (not (protoss-midgame-hold-3rd-branch-ta? lt-p3)))
           'templar-archive]
          [else 'robotics-bay]))
      (unless (and (eq? splash-p3-sym 'templar-archive)
                   (protoss-midgame-hold-3rd-branch-ta? lt-p3))
        (try-promote-tech! splash-p3-sym 'T1-core 'protoss-3b-anti-roach-hydra-splash)))
    ;; W50-P1-5 (#5187141): In PvP midgame (< 10:00) vs Stalker/Immortal/Zealot/Colossus ground armies,
    ;; promote RoboticsFacility + Twilight Charge/Blink + RoboticsBay ahead of Templar Archive/HT.
    (when (and pvp-midgame-gnd-before-ht-window?
               (not early-inner-breach?)
               (or (not imminent-home-danger?) mature-econ-tech-override?)
               (>= r-bases 2) ; pro-data: >= 2 ready Protoss bases funds PvP Robo + Twilight timing
               (>= workers 28) ; pro-data: >= 28 Probes sustains PvP Robo + Blink/Charge
               (> (count-equivalent-structures rdy 'cybernetics-core) 0))
      (define lt-pvp-p (live-total-bldg-counts))
      (when (= (count-equivalent-structures lt-pvp-p 'robotics-facility) 0)
        (try-promote-tech! 'robotics-facility 'T1-core 'pvp-midgame-robo-priority))
      (when (and (> (count-equivalent-structures rdy 'twilight-council) 0)
                 (not (or (memq 'blink r-upgs) (memq 'blink p-upgs)
                          (memq 'charge r-upgs) (memq 'charge p-upgs))))
        (define stalker-mass-pvp
          (+ (* 2.0 (exact->inexact (count-equivalent-units units 'stalker))) ; sc2-constant: 2.0 supply per Stalker
             (* 20.0 (ht-fl comp-mix 'stalker 0.0))))
        (define zealot-mass-pvp
          (+ (* 2.0 (exact->inexact (count-equivalent-units units 'zealot))) ; sc2-constant: 2.0 supply per Zealot
             (* 20.0 (ht-fl comp-mix 'zealot 0.0))))
        (define pvp-tw-upg (if (>= stalker-mass-pvp zealot-mass-pvp) 'blink 'charge))
        (define pvp-tw-slot (resolve-producer-slot-for-node ledger pvp-tw-upg))
        (when (> (ledger-open-slot-count ledger pvp-tw-slot) 0)
          (try-promote-tech! pvp-tw-upg 'T1-core 'pvp-midgame-twilight-priority))))
    (when (and pvp-midgame-robo-splash-due?
               (not unfulfilled-ready-splash-tech?)
               (or (not imminent-home-danger?) mature-econ-tech-override?)
               (= (count-equivalent-structures (live-total-bldg-counts) 'robotics-bay) 0))
      (try-promote-tech! 'robotics-bay 'T1-core 'pvp-midgame-robo-splash))

    ;; W51-P0-1: Shared worker-fleet, defender-supply & acute-Main-breach predicates for Step 4 & Step 5
    (define live-worker-fleet
      (max workers
           (count-equivalent-units
            units
            (case race
              [(Zerg) 'drone]
              [(Protoss) 'probe]
              [else 'scv]))))
    (define eff-ally-def-sup
      (+ ally-sup
         (case race
           [(Zerg)
            (* 2.0 (exact->inexact (max 0 (- (count-equivalent-units units 'queen) r-bases))))] ; physics: 2.0 supply per creep/defense Queen beyond 1 inject Queen/base
           [(Terran)
            (* 3.0 (exact->inexact (min 2 (count-equivalent-structures rdy 'bunker))))] ; physics: garrisoned Bunker bio omitted from raw_data.units
           [else 0.0])))
    (define contested-inner-breach?
      (and (frame-perception? fp)
           home-under-attack?
           (if (>= r-bases 3)
               (and (or (and (<= r-bases 3) (< frame 13440) (fp-enemy-near-th-14? fp)) ; pro-data: <= 3b & < 10:00 allows 14t check
                        (>= hth-val18 150.0)) ; physics: >= 150 inner-18t enemy value at inner <=38t home bases marks real breach
                    (< eff-ally-def-sup (* 0.85 (max 6.0 hth-sup34)))) ; governor-param: < 0.85 local defender parity
               (and (fp-enemy-near-th-26? fp) ; physics: <= 26t 1-2 base natural/ramp defense
                    (< eff-ally-def-sup (* 0.85 (max 6.0 s-safe))))))) ; governor-param: < 0.85 rush safety parity
    (define acute-main-breach-upg?
      (and contested-inner-breach? (< eff-ally-def-sup 12.0))) ; physics: < 12.0 combat+Queen+Bunker supply under Main breach defers upgrades

    ;; Proactive +1 -> +2 -> +3 upgrade-enabling structures (W51-P0-1 universal 4:30..5:15 schedule across P/Z/T,
    ;; dual upgrade bays for parallel +1/+1 -> +2/+2 -> +3/+3, `armory` & `twilight-council`, `lair` -> `hive`)!
    (define step4-bay-hm
      (idle-core-tech-unit-min-headroom ledger input we-plan comp-mix
                                        #:suppressed-units suppressed-units))
    (define static-aa-needs-bay?
      (or req-aa? sig-air-threat? (>= cloak-risk 0.45))) ; physics: MissileTurret / PhotonCannon AA & detection requires EBay / Forge
    (define universal-upg-bay-sched-due?
      (and (not (memq posture '(defend-worker-rush cheese-commit)))
           (not acute-main-breach-upg?)
           (not (and suspect-corner-float? (< ally-flyer-aa-sup 8.0)))
           (>= r-bases 2) ; pro-data: >= 2 ready bases sustains on-schedule 4:30..5:15 +1/+1 upgrade bay
           (>= live-worker-fleet 34) ; pro-data: >= 34w economy starts Forge/EBay/Evo on schedule for ~7:15 +1 completion
           (>= frame 6048))) ; pro-data: >= 4:30 (6048f @ 22.4fps) universal midgame +1/+1 schedule
    (define terran-tvt-ebay-sched-due?
      (and (eq? race 'Terran)
           (eq? enemy-race 'Terran)
           (>= r-bases 2) ; pro-data: >= 2 ready Terran bases sustains 5:00 TvT Engineering Bay
           (>= workers 34) ; pro-data: >= 34w 2-base TvT schedules +1/+1 Infantry/Vehicle upgrades on time
           (>= frame 6720))) ; pro-data: >= 5:00 (6720f @ 22.4fps) TvT upgrade bay schedule
    (when (and (>= r-bases 2)
               (or (>= workers 42) universal-upg-bay-sched-due? terran-tvt-ebay-sched-due?) ; pro-data: universal >= 34w 4:30 schedule or >= 42w promotes 1st upgrade bay
               (or (not imminent-home-danger?)
                   (not acute-main-breach-upg?)
                   (and (not early-inner-breach?)
                        (>= (resource-ledger-avail-min ledger) (+ 250 step4-bay-hm))) ; physics: >= 250M + core tech-unit headroom
                   (>= (resource-ledger-avail-min ledger) 500))) ; physics: >= 500M post-Step-3 funds bay + Tank/Medivac under inner siege
      (case race
        [(Terran)
         (define live-bio-s0
           (+ (* 1.0 (count-equivalent-units units 'marine))
              (* 2.0 (count-equivalent-units units 'marauder))
              (* 2.0 (count-equivalent-units units 'ghost))))
         (define bio-w0
           (max (+ (ht-fl comp-mix 'marine 0.0) (ht-fl comp-mix 'marauder 0.0) (ht-fl comp-mix 'ghost 0.0))
                (if (> ally-sup 4.0) (/ live-bio-s0 (max 1.0 ally-sup)) 0.0)))
         (define t-gnd-w0
           (+ bio-w0 (ht-fl comp-mix 'reaper 0.0)
              (ht-fl comp-mix 'hellion 0.0) (ht-fl comp-mix 'hellbat 0.0)
              (ht-fl comp-mix 'widow-mine 0.0) (ht-fl comp-mix 'cyclone 0.0)
              (ht-fl comp-mix 'siege-tank 0.0) (ht-fl comp-mix 'thor 0.0)))
         (when (and (if capital-or-heavy-air-active?
                        (or (>= t-gnd-w0 0.25) static-aa-needs-bay?) ; pro-data: >= 0.25 ground share or static AA keeps EBay T1-core active
                        (>= bio-w0 0.18))
                    (= (count-equivalent-structures (live-total-bldg-counts) 'engineering-bay) 0)
                    (or (and (or universal-upg-bay-sched-due? terran-tvt-ebay-sched-due?)
                             (not imminent-home-danger?))
                        (>= (resource-ledger-avail-min ledger)
                            (if imminent-home-danger? (max 250 (+ 125 step4-bay-hm)) 125)))) ; physics: 125M EBay + defender buffer
           (try-promote-tech! 'engineering-bay 'T1-core 'upgrade-tier-enabler))
         ;; W50-P1-4 (#5186369): 2-base TvT Tank-Bio/Mech wars (>= 6:00, >= 38w) start Armory #1 on schedule
         ;; for +1 Vehicle Weapons & +2/+2 Bio without waiting for 3rd Orbital completion!
         (when (and terran-tvt-ebay-sched-due?
                    (>= workers 38) ; pro-data: >= 38w 2-base TvT starts Armory for +1 Vehicle Weapons / +2 Bio
                    (>= frame 8064) ; pro-data: >= 6:00 (8064f) TvT Armory schedule
                    (> (count-equivalent-structures rdy 'factory) 0)
                    (= (count-equivalent-structures (live-total-bldg-counts) 'armory) 0)
                    (or (>= (count-equivalent-units units 'siege-tank) 1)
                        (>= (ht-fl comp-mix 'siege-tank 0.0) 0.12))
                    (>= (resource-ledger-avail-min ledger) 150) ; sc2-constant: 150M Armory cost
                    (>= (resource-ledger-avail-gas ledger) 100)) ; sc2-constant: 100G Armory cost
           (try-promote-tech! 'armory 'T1-core 'tvt-upgrade-armory-enabler))
         ;; W50-P1-4 + W51-P0-1: Parallel 2nd Engineering Bay for unbroken +1/+1 -> +2/+2 -> +3/+3 Bio cadence across all matchups
         (when (and (not imminent-home-danger?)
                    (>= bio-w0 0.28) ; pro-data: >= 28% Bio share justifies dual-EBay +1/+1 -> +2/+2
                    (> (count-equivalent-structures rdy 'engineering-bay) 0)
                    (< (count-equivalent-structures (live-total-bldg-counts) 'engineering-bay) 2) ; physics: 2nd EBay enables parallel Weapons + Armor
                    (or (and (>= r-bases 3) (>= workers 42)) ; pro-data: >= 3 bases & >= 42w sustains dual-EBay Bio upgrades
                        (and (>= r-bases 2) (>= live-worker-fleet 40) (>= frame 7392))) ; pro-data: 2-base >= 5:30 >= 40w dual-EBay across all matchups
                    (>= (resource-ledger-avail-min ledger) (+ 125 step4-bay-hm))) ; physics: 125M EBay + core tech-unit headroom
           (define eb2-nd (lookup-sc2-tech-node 'engineering-bay))
           (when eb2-nd
             (define eb2-req
               (ledger-request 'engineering-bay 'counter-comp 'T1-core 'build
                               (sc2-tech-node-min-cost eb2-nd) 0 0 'worker 0.0 1 #f 'dual-ebay-enabler))
             (unless (ledger-try-commit! ledger eb2-req)
               (when (<= (length (resource-ledger-reservations ledger)) 2) ; governor-param: <= 2 prior reservations allows 2nd EBay escrow
                 (ledger-reserve! ledger eb2-req)))))]
        [(Protoss)
         (define p-gnd-w0
           (+ (ht-fl comp-mix 'zealot 0.0) (ht-fl comp-mix 'stalker 0.0)
              (ht-fl comp-mix 'adept 0.0) (ht-fl comp-mix 'sentry 0.0)
              (ht-fl comp-mix 'immortal 0.0) (ht-fl comp-mix 'colossus 0.0)
              (ht-fl comp-mix 'disruptor 0.0) (ht-fl comp-mix 'high-templar 0.0)
              (ht-fl comp-mix 'dark-templar 0.0) (ht-fl comp-mix 'archon 0.0)))
         (define open-sg-air-hm
           (if (and capital-or-heavy-air-active?
                    (> (ledger-open-slot-count ledger 'stargate) 0)
                    (>= (resource-ledger-avail-gas ledger) 150)) ; physics: >= 150G ready for VoidRay/Tempest on open Stargate
               (* 250 (min 2 (ledger-open-slot-count ledger 'stargate))) ; physics: 250M per open Stargate slot
               0))
         (when (and (if capital-or-heavy-air-active?
                        (or (>= p-gnd-w0 0.25) static-aa-needs-bay?) ; pro-data: >= 0.25 ground share or static AA keeps Forge T1-core active
                        (>= p-gnd-w0 0.18))
                    (>= (count-equivalent-structures (live-total-bldg-counts) 'gateway)
                        protoss-gw-backbone-floor) ; pro-data: finish Gateway backbone before Step 4 Forge
                    (= (count-equivalent-structures (live-total-bldg-counts) 'forge) 0)
                    (>= (resource-ledger-avail-min ledger)
                        (+ 150 (if (and universal-upg-bay-sched-due? (not imminent-home-danger?))
                                   open-sg-air-hm ; physics: on-schedule 4:30 Forge #1 needs 150M without waiting behind 275M Immortal headroom
                                   (max step4-bay-hm open-sg-air-hm))))) ; physics: 150M Forge + core/Stargate headroom
           (try-promote-tech! 'forge 'T1-core 'upgrade-tier-enabler))
         ;; W51-P0-1: Parallel 2nd Forge on >= 3 bases & >= 48w (after Gateway backbone!) for continuous +1/+1 -> +2/+2 -> +3/+3 ground cadence
         (when (and (not imminent-home-danger?)
                    (>= r-bases 3) ; pro-data: >= 3 bases sustains dual-Forge Weapons + Armor
                    (>= live-worker-fleet 48) ; pro-data: >= 48w Protoss sustains dual-Forge
                    (>= frame 9408) ; pro-data: >= 7:00 (9408f) dual-Forge cadence window
                    (>= p-gnd-w0 0.35) ; pro-data: >= 35% ground share justifies 2nd Forge
                    (>= (count-equivalent-structures (live-total-bldg-counts) 'gateway)
                        protoss-gw-backbone-floor) ; pro-data: finish Gateway backbone (>= 5 on 3b) before 2nd Forge
                    (> (count-equivalent-structures rdy 'forge) 0)
                    (< (count-equivalent-structures (live-total-bldg-counts) 'forge) 2) ; physics: 2nd Forge enables parallel Weapons + Armor
                    (>= (resource-ledger-avail-min ledger) (+ 150 step4-bay-hm))) ; physics: 150M 2nd Forge + core tech headroom
           (define fg2-nd (lookup-sc2-tech-node 'forge))
           (when fg2-nd
             (define fg2-req
               (ledger-request 'forge 'counter-comp 'T1-core 'build
                               (sc2-tech-node-min-cost fg2-nd) 0 0 'worker 0.0 1 #f 'dual-forge-enabler))
             (unless (ledger-try-commit! ledger fg2-req)
               (when (<= (length (resource-ledger-reservations ledger)) 2) ; governor-param: <= 2 prior reservations allows 2nd Forge escrow
                 (ledger-reserve! ledger fg2-req)))))]
        [(Zerg)
         (when (and universal-upg-bay-sched-due?
                    (< air-share 0.45) ; physics: < 45% enemy air keeps ground Evolution Chamber #1 on schedule
                    (= (count-equivalent-structures (live-total-bldg-counts) 'evolution-chamber) 0)
                    (>= (resource-ledger-avail-min ledger) 75)) ; sc2-constant: 75M Evolution Chamber cost
           (try-promote-tech! 'evolution-chamber 'T1-core 'upgrade-tier-enabler))]))
    (define zerg-bane-detonated-evo2?
      (let ([pu (macro-step-input-produced-unit-counts input)])
        (or (> (ht-int pu 'baneling 0) (count-equivalent-units units 'baneling))
            (> (ht-int pu 'queen 0) (count-equivalent-units units 'queen))
            (>= (ht-int pu 'baneling 0) 8)))) ; physics: combat casualty or >= 8 morphed Banelings confirms active ground war
    (define zerg-ground-war-evo2?
      (or imminent-home-danger?
          (>= (owm-control-signals-enemy-upgrade-advantage sig) 1)
          (>= fp-vis-gnd-combat-cnt 12) ; physics: >= 12 visible enemy ground combat units confirms active ground push
          zerg-bane-detonated-evo2?
          (>= (ht-int (macro-step-input-produced-unit-counts input) 'baneling 0) 16) ; pro-data: >= 16 morphed Banelings confirms active ground war
          (> (ht-fl bilat 'own-total-resources-lost 0.0) 0.0)))
    (when (and (eq? race 'Zerg)
               (not (and suspect-corner-float? (< ally-flyer-aa-sup 8.0)))
               (> (count-equivalent-structures rdy 'evolution-chamber) 0)
               (< (count-equivalent-structures tot 'evolution-chamber) 2) ; physics: 2nd parallel Evolution Chamber for <11m +2/+2
               (>= t-bases (if (and zerg-ground-war-evo2? (not (eq? enemy-race 'Zerg))) 2 3)) ; pro-data: >= 2 bases under ZvT/ZvP war or >= 3 Hatcheries sustains dual Evos
               (>= workers (cond
                             [(and zerg-ground-war-evo2? (not (eq? enemy-race 'Zerg))) 24] ; pro-data: >= 24w 3-base ZvT/ZvP active ground war unlocks 2nd Evo
                             [zerg-ground-war-evo2? 35] ; pro-data: >= 35w ZvZ active combat unlocks 2nd Evo after Roach backbone
                             [(and (not (eq? enemy-race 'Zerg))
                                   (>= t-bases 3)
                                   (or (memq 'zerg-missile-weapons-1 p-upgs)
                                       (memq 'zerg-melee-weapons-1 p-upgs)))
                              40] ; pro-data: >= 40w 3-base ZvT/ZvP with +1 Weapons researching starts 2nd Evo for parallel +1/+1 -> +2/+2
                             [else 50])) ; pro-data: >= 50w peaceful Zerg preserves 6m-8m army/Drone curve
               (< air-share 0.35) ; physics: < 35% enemy air share marks ground-dominant matchup
               (or zerg-ground-war-evo2?
                   (and (not (eq? enemy-race 'Zerg))
                        (>= t-bases 3)
                        (or (memq 'zerg-missile-weapons-1 p-upgs)
                            (memq 'zerg-melee-weapons-1 p-upgs)))
                   (> frame 8176))) ; pro-data: > 6:05 post-benchmark dual Evo unlock preserves 6m Drone & 4th-base curve
      (define evo2-nd (lookup-sc2-tech-node 'evolution-chamber))
      (define evo2-req
        (ledger-request 'evolution-chamber 'counter-comp 'T1-core 'build
                        (sc2-tech-node-min-cost evo2-nd) 0 0 'worker 0.0 1 #f 'dual-evo-enabler))
      (unless (ledger-try-commit! ledger evo2-req)
        (when (<= (length (resource-ledger-reservations ledger)) 2) ; governor-param: <= 2 active reservations
          (ledger-reserve! ledger evo2-req))))
    (when (and (not (and suspect-corner-float? (< ally-flyer-aa-sup 8.0)))
               (>= r-bases 3) ; pro-data: >= 3 bases supports unbroken +1->+2->+3 upgrade chain
               (>= workers (if (>= frame 10800) 36 46))) ; pro-data: >= 46w early or >= 36w post-8:02 attrition starts +2/+3 enablers
      (case race
        [(Zerg)
         (when (or (and (not (and (not imminent-home-danger?) (<= frame 8176))) ; pro-data: <= 6:05 (8176f) peaceful opening window
                        (> enemy-tot-val 400.0)) ; physics: active attack or post-6:05 unlocks immediate Evolution Chamber #1
                   (and (>= workers 50) ; pro-data: >= 50w peaceful Zerg 6m Drone benchmark guard
                        (>= (resource-ledger-avail-min ledger) 45) ; physics: >= 45M funds 75M Evo without >45s escrow
                        (null? (resource-ledger-reservations ledger))))
           (try-promote-tech! 'evolution-chamber 'T1-core 'upgrade-tier-enabler))
         (when (any-upg-progress>=? '(zerg-melee-weapons-1 zerg-missile-weapons-1 zerg-ground-armor-1 zerg-flyer-weapons-1) 0.40)
           (try-promote-tech! 'lair 'T1-core 'upgrade-tier-enabler))
         (define zerg-hive-w-min (if (>= frame 10800) 36 52)) ; pro-data: >= 52w early or >= 36w post-8:02 sustained attrition unlocks InfestationPit + Hive
         (define zerg-lair-plus2-waiting-on-open-evo?
           (and (> (count-equivalent-structures rdy 'lair) 0)
                (< (resource-ledger-avail-gas ledger) 350) ; physics: < 350G cannot fund both 100-150G Hive tech and 225G +2 Armor
                (let ([any-w1? (or (memq 'zerg-melee-weapons-1 r-upgs) (memq 'zerg-missile-weapons-1 r-upgs))]
                      [any-w2? (or (memq 'zerg-melee-weapons-2 r-upgs) (memq 'zerg-melee-weapons-2 p-upgs)
                                   (memq 'zerg-missile-weapons-2 r-upgs) (memq 'zerg-missile-weapons-2 p-upgs))]
                      [arm1? (or (memq 'zerg-ground-armor-1 r-upgs) (memq 'zerg-ground-armor-1 p-upgs))]
                      [arm2? (or (memq 'zerg-ground-armor-2 r-upgs) (memq 'zerg-ground-armor-2 p-upgs))])
                  (or (and (> (ledger-open-slot-count ledger 'evolution-chamber) 0)
                           (or (and any-w1? (not any-w2?))
                               (and (memq 'zerg-ground-armor-1 r-upgs) (not arm2?))))
                      (and (>= (count-equivalent-structures rdy 'evolution-chamber) 2)
                           (or any-w2? arm2?)
                           (or (and any-w1? (not any-w2?))
                               (and arm1? (not arm2?))))))))
         (when (and (not zerg-t1-pressure-deficit?)
                    (>= workers zerg-hive-w-min)
                    (>= frame 10800) ; pro-data: >= 8:02 (482s) starts InfestationPit after 8m army benchmark
                    (> (count-equivalent-structures rdy 'lair) 0)
                    (not zerg-lair-plus2-waiting-on-open-evo?) ; physics: start Lair +2 on idle Evolution Chamber before +3 Hive enabler
                    (or (any-upg-progress>=? '(zerg-melee-weapons-2 zerg-missile-weapons-2 zerg-ground-armor-2 zerg-flyer-weapons-2) 0.20)
                        (and (>= frame 10800) ; pro-data: >= 8:02 fallback InfestationPit unlock once +1 finishes
                             (any-upg-progress>=? '(zerg-melee-weapons-1 zerg-missile-weapons-1 zerg-ground-armor-1 zerg-flyer-weapons-1) 0.90))))
           (try-promote-tech! 'infestation-pit 'T1-core 'upgrade-tier-enabler))
         (when (and (not zerg-t1-pressure-deficit?)
                    (>= workers zerg-hive-w-min)
                    (> (count-equivalent-structures rdy 'infestation-pit) 0)
                    (not zerg-lair-plus2-waiting-on-open-evo?) ; physics: start Lair +2 on idle Evolution Chamber before 150G Hive morph
                    (or (any-upg-progress>=? '(zerg-melee-weapons-2 zerg-missile-weapons-2 zerg-ground-armor-2 zerg-flyer-weapons-2) 0.35)
                        (and (>= frame 12096) ; pro-data: >= 9:00 (540s) fallback Hive unlock on 3+ bases
                             (ormap (lambda (u1) (memq u1 r-upgs))
                                    '(zerg-melee-weapons-1 zerg-missile-weapons-1 zerg-ground-armor-1)))))
           (try-promote-tech! 'hive 'T1-core 'upgrade-tier-enabler))]
        [(Terran)
         (define live-bio-sup-enab
           (+ (* 1.0 (count-equivalent-units units 'marine))
              (* 2.0 (count-equivalent-units units 'marauder))
              (* 2.0 (count-equivalent-units units 'ghost))))
         (define bio-enab-w
           (max (+ (ht-fl comp-mix 'marine 0.0) (ht-fl comp-mix 'marauder 0.0) (ht-fl comp-mix 'ghost 0.0))
                (if (> ally-sup 4.0) (/ live-bio-sup-enab (max 1.0 ally-sup)) 0.0)))
         (define mech-air-enab-w
           (+ (ht-fl comp-mix 'hellion 0.0) (ht-fl comp-mix 'hellbat 0.0)
              (ht-fl comp-mix 'widow-mine 0.0) (ht-fl comp-mix 'cyclone 0.0)
              (ht-fl comp-mix 'siege-tank 0.0) (ht-fl comp-mix 'thor 0.0)
              (ht-fl comp-mix 'viking-fighter 0.0) (ht-fl comp-mix 'viking 0.0)
              (ht-fl comp-mix 'banshee 0.0) (ht-fl comp-mix 'raven 0.0)
              (ht-fl comp-mix 'liberator 0.0) (ht-fl comp-mix 'battlecruiser 0.0)))
         (define mech-air-armory-enab?
           (and (> (count-equivalent-structures rdy 'factory) 0)
                (or (>= mech-air-enab-w 0.32) ; pro-data: >= 0.32 Factory+Starport combat weight unlocks T1-core Armory #1/#2
                    capital-or-heavy-air-active?)))
         (when (and (>= (resource-ledger-avail-min ledger) 60) ; physics: >= 60M avoids 45s mineral-starved Armory escrow at 0M
                    (or mech-air-armory-enab?
                        (and (>= bio-enab-w 0.35) ; pro-data: >= 35% Bio share starts Armory #1 at >= 55% +1 progress
                             (any-upg-progress>=? '(terran-infantry-weapons-1 terran-infantry-armor-1) 0.55))))
           (try-promote-tech! 'armory 'T1-core 'upgrade-tier-enabler))
         (when (and mech-air-armory-enab?
                    (> (count-equivalent-structures rdy 'armory) 0)
                    (< (count-equivalent-structures (live-total-bldg-counts) 'armory) 2) ; physics: 2nd Armory for parallel Vehicle/Ship Weap+Plating
                    (>= workers 44) ; pro-data: >= 44w on >= 3 bases sustains dual Armory upgrades
                    (>= (resource-ledger-avail-min ledger) 75)) ; physics: >= 75M funds 150M/100G 2nd Armory escrow promptly
           (define arm2-nd (lookup-sc2-tech-node 'armory))
           (define arm2-req
             (ledger-request 'armory 'counter-comp 'T1-core 'build
                             (sc2-tech-node-min-cost arm2-nd) (sc2-tech-node-gas-cost arm2-nd) 0 'worker 0.0 1 #f 'dual-armory-enabler))
           (unless (ledger-try-commit! ledger arm2-req)
             (when (<= (length (resource-ledger-reservations ledger)) 2) ; governor-param: <= 2 prior reservations allows 2nd Armory escrow
               (ledger-reserve! ledger arm2-req))))]
        [(Protoss)
         (define p-gnd-enab-w
           (+ (ht-fl comp-mix 'zealot 0.0) (ht-fl comp-mix 'stalker 0.0)
              (ht-fl comp-mix 'adept 0.0) (ht-fl comp-mix 'immortal 0.0) (ht-fl comp-mix 'archon 0.0)))
         (when (and (>= p-gnd-enab-w 0.35) ; pro-data: >= 35% ground share starts TwilightCouncil at >= 55% +1 progress
                    (>= (resource-ledger-avail-min ledger) 60) ; physics: >= 60M avoids mineral-starved TwilightCouncil escrow
                    (any-upg-progress>=? '(protoss-ground-weapons-1 protoss-ground-armor-1) 0.55))
           (try-promote-tech! 'twilight-council 'T1-core 'upgrade-tier-enabler))])))

  ;; W47-OPEN-4b: PvZ Roach/Hydra (>= 10 supply, past 4:30 / 6048f) prioritizes Twilight -> Charge
  ;; AND 1st Splash tech (`robotics-bay` -> `colossus` OR `templar-archive` -> `high-templar`/`psi-storm`)
  ;; ahead of extra Stargate units or greedy 4th tech so Protoss has Charge + Splash before 7:30!
  (when (and pvz-roach-hydra-timing-due?
             (not early-inner-breach?)
             (or (not pvz-2b-roach-rush-robo-prio?)
                 (> (count-equivalent-structures (live-total-bldg-counts) 'robotics-facility) 0))
             (>= (count-equivalent-structures (live-total-bldg-counts) 'gateway) 3)
             (> (count-equivalent-structures rdy 'cybernetics-core) 0))
    (define lt-pvz-t (live-total-bldg-counts))
    (when (= (count-equivalent-structures lt-pvz-t 'twilight-council) 0)
      (try-promote-tech! 'twilight-council 'T1-core 'pvz-roach-hydra-charge-timing))
    (when (and (> (count-equivalent-structures rdy 'twilight-council) 0)
               (not (tech-satisfied? 'charge rdy lt-pvz-t units r-upgs p-upgs 1)))
      (define chg-slot (resolve-producer-slot-for-node ledger 'charge))
      (when (> (ledger-open-slot-count ledger chg-slot) 0)
        (try-promote-tech! 'charge 'T1-core 'pvz-roach-hydra-charge-timing)))
    (when (and (= (for/sum ([s (in-list T3-MID-TECH-SYMS)])
                    (if (> (count-equivalent-structures (live-total-bldg-counts) s) 0) 1 0))
                  0)
               (not unfulfilled-ready-splash-tech?)
               (or (>= r-bases 3)
                   (>= t-bases 3)
                   (>= frame 7392))) ; pro-data: >= 5:30 (7392f) or 3rd Nexus started locks in Splash before 7:30
      (define lt-pvz-s (live-total-bldg-counts))
      (define hold-ta-pvz-s? (protoss-midgame-hold-3rd-branch-ta? lt-pvz-s))
      (define pvz-splash-sym
        (cond
          [(and (> (count-equivalent-structures lt-pvz-s 'robotics-facility) 0)
                (> (count-equivalent-structures lt-pvz-s 'twilight-council) 0))
           (if (and (not hold-ta-pvz-s?)
                    (>= (+ (ht-fl comp-mix 'high-templar 0.0) (ht-fl comp-mix 'archon 0.0))
                        (ht-fl comp-mix 'colossus 0.0)))
               'templar-archive
               'robotics-bay)]
          [(> (count-equivalent-structures lt-pvz-s 'robotics-facility) 0) 'robotics-bay]
          [(and (> (count-equivalent-structures lt-pvz-s 'twilight-council) 0)
                (not hold-ta-pvz-s?))
           'templar-archive]
          [else 'robotics-bay]))
      (unless (and (eq? pvz-splash-sym 'templar-archive) hold-ta-pvz-s?)
        (try-promote-tech! pvz-splash-sym 'T1-core 'pvz-roach-hydra-splash-timing))))

  ;; 5. Upgrade ROI & Handoff Upgrade Chain Scheduler (`g_upgrades` + Dim 7 `enemy-upgrade-advantage` wired!)
  ;; Runs before filler unit batch-training whenever neural `g_upgrades`, safety, or >= 34 workers hold
  ;; so idle upgrade bays are never starved by Warp-Gate / Reactor / Larva cycles (`econ-23`).
  (define PRIMARY-SCALING-UPGRADES
    '(zerg-melee-weapons-1 zerg-melee-weapons-2 zerg-melee-weapons-3
      zerg-missile-weapons-1 zerg-missile-weapons-2 zerg-missile-weapons-3
      zerg-ground-armor-1 zerg-ground-armor-2 zerg-ground-armor-3
      zerg-flyer-weapons-1 zerg-flyer-weapons-2 zerg-flyer-weapons-3
      zerg-flyer-armor-1 zerg-flyer-armor-2 zerg-flyer-armor-3
      terran-infantry-weapons-1 terran-infantry-weapons-2 terran-infantry-weapons-3
      terran-infantry-armor-1 terran-infantry-armor-2 terran-infantry-armor-3
      terran-vehicle-weapons-1 terran-vehicle-weapons-2 terran-vehicle-weapons-3
      terran-ship-weapons-1 terran-ship-weapons-2 terran-ship-weapons-3
      terran-vehicle-and-ship-plating-1 terran-vehicle-and-ship-plating-2 terran-vehicle-and-ship-plating-3
      protoss-ground-weapons-1 protoss-ground-weapons-2 protoss-ground-weapons-3
      protoss-ground-armor-1 protoss-ground-armor-2 protoss-ground-armor-3
      protoss-shields-1 protoss-shields-2 protoss-shields-3
      protoss-air-weapons-1 protoss-air-weapons-2 protoss-air-weapons-3
      protoss-air-armor-1 protoss-air-armor-2 protoss-air-armor-3
      stimpack combat-shield concussive-shells warp-gate-research charge blink metabolic-boost
      glial-reconstitution zergling-attackspeed seismic-spines neural-parasite
      psi-storm extended-thermal-lance centrifical-hooks grooved-spines muscular-augments adaptive-talons))
  (define live-worker-fleet
    (max workers
         (count-equivalent-units
          units
          (case race
            [(Zerg) 'drone]
            [(Protoss) 'probe]
            [else 'scv]))))
  (define eff-ally-def-sup
    (+ ally-sup
       (case race
         [(Zerg)
          (* 2.0 (exact->inexact (max 0 (- (count-equivalent-units units 'queen) r-bases))))] ; physics: 2.0 supply per creep/defense Queen beyond 1 inject Queen/base
         [(Terran)
          (* 3.0 (exact->inexact (min 2 (count-equivalent-structures rdy 'bunker))))] ; physics: garrisoned Bunker bio omitted from raw_data.units
         [else 0.0])))
  (define contested-inner-breach?
    (and (frame-perception? fp)
         home-under-attack?
         (if (>= r-bases 3)
             (and (or (and (<= r-bases 3) (< frame 13440) (fp-enemy-near-th-14? fp)) ; pro-data: <= 3b & < 10:00 allows 14t check
                      (>= hth-val18 150.0)) ; physics: >= 150 inner-18t enemy value at inner <=38t home bases marks real breach
                  (< eff-ally-def-sup (* 0.85 (max 6.0 hth-sup34)))) ; governor-param: < 0.85 local defender parity
             (and (fp-enemy-near-th-26? fp) ; physics: <= 26t 1-2 base natural/ramp defense
                  (< eff-ally-def-sup (* 0.85 (max 6.0 s-safe))))))) ; governor-param: < 0.85 rush safety parity
  (define acute-main-breach-upg?
    (and contested-inner-breach? (< eff-ally-def-sup 12.0))) ; physics: < 12.0 combat+Queen+Bunker supply under Main breach defers upgrades
  ;; W53-P0-2 (#5186469): Whenever a ready Forge/Evo/EBay/Armory already exists and is idle with >= 26w
  ;; and >= 100M/100G (not under acute Main breach), immediately start +1 Weapons so an early bay never sits idle!
  (define (idle-ready-bay-lvl1-weapons-sym? up-sym)
    (not (not (memq up-sym '(protoss-ground-weapons-1
                             terran-infantry-weapons-1
                             terran-vehicle-weapons-1
                             zerg-melee-weapons-1
                             zerg-missile-weapons-1)))))
  (define (upg-not-started-or-higher? up-sym)
    (and (not (memq up-sym r-upgs))
         (not (memq up-sym p-upgs))
         (not (upgrade-superseded-by-higher? up-sym r-upgs p-upgs))))
  (define idle-ready-bay-lvl1-start?
    (and (not (eq? posture 'defend-worker-rush))
         (not acute-main-breach-upg?)
         (>= live-worker-fleet 26) ; pro-data: >= 26w immediately starts +1 Weapons on any idle ready Forge/Evo/EBay/Armory
         (>= (resource-ledger-avail-min ledger) 100) ; sc2-constant: 100M +1 Weapons mineral cost
         (>= (resource-ledger-avail-gas ledger) 100) ; sc2-constant: 100G +1 Weapons Vespene cost
         (or (and (eq? race 'Protoss)
                  (> (count-equivalent-structures rdy 'forge) 0)
                  (> (ledger-open-slot-count ledger 'forge) 0)
                  (upg-not-started-or-higher? 'protoss-ground-weapons-1))
             (and (eq? race 'Terran)
                  (or (and (> (count-equivalent-structures rdy 'engineering-bay) 0)
                           (> (ledger-open-slot-count ledger 'engineering-bay) 0)
                           (upg-not-started-or-higher? 'terran-infantry-weapons-1))
                      (and (> (count-equivalent-structures rdy 'armory) 0)
                           (> (ledger-open-slot-count ledger 'armory) 0)
                           (upg-not-started-or-higher? 'terran-vehicle-weapons-1))))
             (and (eq? race 'Zerg)
                  (> (count-equivalent-structures rdy 'evolution-chamber) 0)
                  (> (ledger-open-slot-count ledger 'evolution-chamber) 0)
                  (or (upg-not-started-or-higher? 'zerg-melee-weapons-1)
                      (upg-not-started-or-higher? 'zerg-missile-weapons-1))))))
  (define universal-midgame-on-schedule-upg?
    (and (not (eq? posture 'defend-worker-rush))
         (not acute-main-breach-upg?)
         (>= r-bases 2) ; pro-data: >= 2 ready bases sustains universal midgame +1/+1 -> +2/+2 -> +3/+3 cadence
         (>= live-worker-fleet 34) ; pro-data: >= 34w economy runs +1 Attack on schedule (~4:45 start -> ~7:15 finish)
         (>= frame 6048) ; pro-data: >= 4:30 (6048f @ 22.4fps) universal midgame upgrade cadence window
         (or (> (count-equivalent-structures rdy 'forge) 0)
             (> (count-equivalent-structures rdy 'engineering-bay) 0)
             (> (count-equivalent-structures rdy 'evolution-chamber) 0)
             (> (count-equivalent-structures rdy 'armory) 0))))
  (define terran-tvt-on-schedule-upg?
    (and (eq? race 'Terran)
         (eq? enemy-race 'Terran)
         (not contested-inner-breach?)
         (>= r-bases 2) ; pro-data: >= 2 ready Terran bases sustains 5:00-8:00 TvT +1/+1 schedule
         (>= live-worker-fleet 34) ; pro-data: >= 34w 2-base TvT schedules +1/+1 on time
         (>= frame 6720))) ; pro-data: >= 5:00 (6720f @ 22.4fps) TvT upgrade cadence window
  (define mature-2base-pt-z-upg?
    (and (>= r-bases 2)
         (or universal-midgame-on-schedule-upg?
             terran-tvt-on-schedule-upg?
             (and (>= live-worker-fleet 44) ; pro-data: >= 44w 2-base worker fleet sustains Armory/EBay/Twilight upgrades
                  (or (>= (resource-ledger-avail-gas ledger) 250) ; physics: >= 250G surplus funds scaling upgrades
                      (> (count-equivalent-structures rdy 'armory) 0)
                      (> (count-equivalent-structures rdy 'twilight-council) 0))))))
  (define mature-econ-upg-override?
    (and (not (eq? posture 'defend-worker-rush))
         (or (not contested-inner-breach?)
             (not acute-main-breach-upg?)
             (and (eq? race 'Zerg)
                  (>= (count-equivalent-structures rdy 'evolution-chamber) 2) ; physics: 2 ready Evos sustain +1/+2 scaling
                  (>= live-worker-fleet 38) ; pro-data: >= 38w Zerg dual-Evo economy
                  (>= eff-ally-def-sup 8.0)) ; physics: >= 8.0 standing combat + Queen defender supply
             (and (memq race '(Protoss Terran))
                  (or (>= r-bases 3) mature-2base-pt-z-upg?) ; pro-data: >= 3b or >= 44w 2b Armory/Twilight sustains upgrades during siege
                  (>= live-worker-fleet 44) ; pro-data: >= 44w worker backbone
                  (>= eff-ally-def-sup 12.0))) ; physics: >= 12.0 non-emergency standing army + Bunker defender supply
         (or (>= r-bases 3) ; pro-data: >= 3 bases mature economy sustains +1/+2/+3 upgrades during standoffs
             mature-2base-pt-z-upg?
             (>= (count-equivalent-structures rdy 'evolution-chamber) 2) ; physics: 2 ready Evos sustain parallel +1/+2
             (and (eq? race 'Protoss)
                  capital-or-heavy-air-active?
                  (>= (+ (count-equivalent-structures rdy 'forge)
                         (count-equivalent-structures rdy 'cybernetics-core))
                      2))) ; physics: Forge + CyberCore sustain +2 Weapons vs capital air
         (>= live-worker-fleet
             (cond [universal-midgame-on-schedule-upg? 34] ; pro-data: >= 34w on-schedule midgame +1/+1 across all 3 races
                   [(eq? race 'Zerg) 36]
                   [(and (eq? race 'Protoss) capital-or-heavy-air-active?) 38] ; pro-data: >= 38w vs capital air
                   [else 44])) ; pro-data: >= 36w Zerg harass attrition, >= 44w P/T worker backbone
         (or (>= (resource-ledger-g-rate-sec ledger) 1.5) ; physics: >= 1.5 G/s active gas income funds upgrade escrow
             (>= (resource-ledger-avail-gas ledger) 200)) ; physics: >= 200G banked Vespene funds upgrade immediately
         (>= eff-ally-def-sup 4.0))) ; physics: >= 4.0 standing combat + defense-Queen supply active
  (define enemy-upg-adv (owm-control-signals-enemy-upgrade-advantage sig))
  (define zerg-bane-detonated-war?
    (let ([pu (macro-step-input-produced-unit-counts input)])
      (or (> (ht-int pu 'baneling 0) (count-equivalent-units units 'baneling))
          (> (ht-int pu 'queen 0) (count-equivalent-units units 'queen))
          (>= (ht-int pu 'baneling 0) 8)))) ; physics: combat casualty or >= 8 morphed Banelings confirms active ground war
  (define zerg-active-ground-war?
    (and (eq? race 'Zerg)
         (or imminent-home-danger?
             (>= enemy-upg-adv 1)
             (>= fp-vis-gnd-combat-cnt 12) ; physics: >= 12 visible enemy ground combat units confirms active war
             zerg-bane-detonated-war?
             (>= (ht-int (macro-step-input-produced-unit-counts input) 'baneling 0) 16) ; pro-data: >= 16 morphed Banelings confirms active ground war
             (> (ht-fl bilat 'own-total-resources-lost 0.0) 0.0)))) ; physics: combat losses or enemy upgrade lead marks active war
  (define zerg-evo-ready?
    (> (count-equivalent-structures rdy 'evolution-chamber) 0))
  (define zerg-peaceful-upg-w-floor
    (if (and zerg-evo-ready?
             (or (eq? enemy-race 'Zerg) (> frame 8176) universal-midgame-on-schedule-upg?)) ; pro-data: >= 34w on-schedule ready Evo, >= 38w ZvZ/post-6:05, >= 49w early unbuilt Evo
        (if universal-midgame-on-schedule-upg? 34 38)
        49))
  (define zerg-peaceful-6m-opening?
    (and (eq? race 'Zerg)
         (not imminent-home-danger?)
         (or (<= frame 8176) ; pro-data: <= 6:05 (8176f) unattacked Zerg opening Drone benchmark window
             (not zerg-active-ground-war?)))) ; pro-data: unattacked 0-Baneling Zerg holds 38w/49w army-first pro curve
  (define scaling-upg-worker-floor
    (cond
      [universal-midgame-on-schedule-upg? 34] ; pro-data: >= 34w on-schedule midgame +1/+1 -> +2/+2 -> +3/+3 across all 3 races
      [zerg-peaceful-6m-opening? zerg-peaceful-upg-w-floor]
      [(eq? race 'Zerg) 36] ; pro-data: >= 36w active 3-base Zerg sustains +1/+2/+3 through harass
      [(and (eq? race 'Protoss) capital-or-heavy-air-active?) 38] ; pro-data: >= 38w Protoss vs capital air sustains +2 Weapons
      [terran-tvt-on-schedule-upg? 34] ; pro-data: >= 34w 2-base TvT schedules +1/+1 Infantry/Vehicle upgrades at 5:00-8:00
      [else 44])) ; pro-data: >= 44w standard P/T scaling upgrade floor
  (define base-upg-tier
    (if (and (or (not imminent-home-danger?) mature-econ-upg-override?)
             (or (>= enemy-upg-adv 1)
                 (and (or (>= r-bases 3) mature-2base-pt-z-upg?)
                      (>= live-worker-fleet scaling-upg-worker-floor))
                 (and econ-lead-consolidating? (>= workers 34)) ; pro-data: >= 34w converts economic lead into T1-core upgrades
                 (and (>= live-worker-fleet 40) (null? r-upgs) (null? p-upgs)))) ; pro-data: >= 40w with 0 upgrades gets T1-core priority
        'T1-core
        'T2-macro))
  (define AA-CAPABLE-COMBAT-UNIT-SYMS
    (hasheq 'corruptor #t 'hydralisk #t 'queen #t 'mutalisk #t 'viper #t
            'marine #t 'viking-fighter #t 'viking #t 'cyclone #t 'thor #t 'ghost #t 'raven #t 'battlecruiser #t
            'stalker #t 'phoenix #t 'void-ray #t 'archon #t 'high-templar #t 'tempest #t 'carrier #t 'sentry #t))
  (define (aa-capable-combat-unit? u)
    (not (not (hash-ref AA-CAPABLE-COMBAT-UNIT-SYMS u #f))))
  (define (weapon-aa-combat-unit? u)
    (or (eq? u 'queen)
        (sc2-unit-can-attack-air? (if (eq? u 'viking-fighter) 'viking u))))

  (define scheduled-upgs-rev '())
  (define enemy-reaper-dist-cnt-main (ht-fl enemy-dist 'reaper 0.0))
  (define reaper-share-main
    (if (> enemy-tot-val 0.0)
        (/ (* enemy-reaper-dist-cnt-main (exact->inexact (max 25 (enemy-combat-unit-value 'reaper)))) enemy-tot-val)
        0.0))
  (define FOUNDATIONAL-COMBAT-UPGS
    '(stimpack combat-shield concussive-shells interference-matrix weapon-refit
      warp-gate-research charge blink metabolic-boost
      zergling-attackspeed glial-reconstitution seismic-spines neural-parasite
      psi-storm extended-thermal-lance centrifical-hooks grooved-spines muscular-augments adaptive-talons))
  (define best-foundational-upg-roi
    (for/fold ([best -1000.0]) ([up (in-list FOUNDATIONAL-COMBAT-UPGS)])
      (define u-roi (ht-fl upg-roi-ht up -1000.0))
      (define skip-peaceful-prehandoff-glial?
        (and (eq? up 'glial-reconstitution)
             (not handoff-active?)
             (not imminent-home-danger?)
             (not (eq? posture 'defend-rush))
             (< reaper-share-main 0.20))) ; physics: let peaceful Zerg finish BO steps before pre-handoff Glial
      (if (and (not skip-peaceful-prehandoff-glial?)
               (> u-roi best)
               (tech-prereqs-ready? up rdy units r-upgs))
          u-roi
          best)))
  (define foundational-pressure-ready?
    (and (not contested-inner-breach?)
         (> best-foundational-upg-roi 20.0) ; physics: > 20.0 net ROI on ready-bay combat capability unlock
         (or (>= workers 32) ; pro-data: >= 32w 2-base worker backbone sustains T1-core combat upgrade
             (and (eq? race 'Zerg)
                  (>= workers 19) ; pro-data: >= 19w Zerg Roach/Speedling defense researches Glial on gas float
                  (>= (resource-ledger-avail-gas ledger) 150))) ; physics: >= 150G surplus gas funds 100G Glial/Hooks
         (>= ally-sup 8.0))) ; physics: >= 8.0 standing army supply active

  (define CC-UPG-HANDOFF-BUSY-MAX-SEC 22.0) ; physics: 22.0s pre-banks 225G across final 20% of +1/+2 research
  (define (slot-busy-wait-sec ldg slot-sym)
    (if (> (ledger-open-slot-count ldg slot-sym) 0)
        0.0
        (ht-fl (resource-ledger-slot-next-free-sec ldg) slot-sym 0.0)))

  (define step5-zerg-evo-push-ok?
    (and (eq? race 'Zerg)
         (>= r-bases 2)
         (>= live-worker-fleet 34) ; pro-data: >= 34w live Drone fleet on 2+ ready bases keeps open Evolution Chambers active under push
         (or (> (ledger-open-slot-count ledger 'evolution-chamber) 0)
             (and (> (slot-busy-wait-sec ledger 'evolution-chamber) 0.0)
                  (<= (slot-busy-wait-sec ledger 'evolution-chamber) CC-UPG-HANDOFF-BUSY-MAX-SEC)))))
  ;; W55-P0-1A (#5185902/#5186458): Unconditional ready TemplarArchive -> PsiStormTech at T1-core!
  ;; Breaks the 5-minute circular deadlock where PsiStorm waited on HTs while HTs waited on PsiStorm.
  (define ready-ta-psi-storm-uncond?
    (and (eq? race 'Protoss)
         (not (eq? posture 'defend-worker-rush))
         (not acute-main-breach-upg?)
         (> (count-equivalent-structures rdy 'templar-archive) 0)
         (> (ledger-open-slot-count ledger 'templar-archive) 0)
         (not (memq 'psi-storm r-upgs))
         (not (memq 'psistorm-tech r-upgs))
         (not (memq 'psi-storm p-upgs))
         (not (memq 'psistorm-tech p-upgs))
         (> (- enemy-tot-val enemy-air-val) 0.0))) ; physics: non-empty enemy ground army schedules Psi Storm immediately on ready TemplarArchive
  ;; W59-P0-2B (#5187910): Hive + LurkerDen ready with >= 2 live Lurkers unconditionally promotes
  ;; Seismic Spines & Adaptive Talons to T1-core regardless of low worker count in defensive Lurker holds!
  (define ready-hive-lurker-upg-uncond?
    (and (eq? race 'Zerg)
         (not (eq? posture 'defend-worker-rush))
         (not acute-main-breach-upg?)
         (> (count-equivalent-structures rdy 'hive) 0)
         (> (count-equivalent-structures rdy 'lurker-den) 0)
         (> (ledger-open-slot-count ledger 'lurker-den) 0)
         (>= (count-equivalent-units units 'lurker) 2) ; physics: >= 2 standing Lurkers unlock Seismic Spines & Adaptive Talons at T1-core
         (or (upg-not-started-or-higher? 'seismic-spines)
             (upg-not-started-or-higher? 'adaptive-talons))))
  ;; W61-P0-2C (#5187474/#5188636/#5188712): Promote Grooved Spines & Muscular Augments cleanly to T1-core
  ;; once Hydralisk Den is ready with >= 2 live / >= 4 produced Hydras (or >= 50w & >= 8% Hydra share),
  ;; while strictly deferring to open Evo +1/+2 when gas < ug-cost + 150G.
  (define ready-hydra-upg-core?
    (and (eq? race 'Zerg)
         (not (eq? posture 'defend-worker-rush))
         (not acute-main-breach-upg?)
         (> (count-equivalent-structures rdy 'hydralisk-den) 0)
         (> (ledger-open-slot-count ledger 'hydralisk-den) 0)
         (or (>= (count-equivalent-units units 'hydralisk) 2) ; physics: >= 2 live Hydralisks immediately benefit from range/speed
             (>= (ht-int (macro-step-input-produced-unit-counts input) 'hydralisk 0) 4) ; physics: >= 4 produced Hydras survives attrition
             (and (>= workers 50) ; pro-data: >= 50w mature economy pre-researches Hydra upgrades
                  (>= (ht-fl comp-mix 'hydralisk 0.0) 0.08))) ; governor-param: >= 8% Hydralisk target share
         (or (upg-not-started-or-higher? 'grooved-spines)
             (upg-not-started-or-higher? 'muscular-augments))))
  ;; W60-P0-2A (#5188638/#5187909): Once Stimpack is done/in-progress and BarracksTechLab is ready & open,
  ;; exempt Combat Shield from E-Bay starvation & concurrent-upgrade caps so Marines hit 55 HP on time!
  (define ready-terran-combat-shield-uncond?
    (and (eq? race 'Terran)
         (not (eq? posture 'defend-worker-rush))
         (not acute-main-breach-upg?)
         (tech-satisfied? 'stimpack rdy tot units r-upgs p-upgs 1)
         (not (tech-satisfied? 'combat-shield rdy tot units r-upgs p-upgs 1))
         (> (count-equivalent-structures rdy 'barracks-techlab) 0)
         (> (ledger-open-slot-count ledger 'barracks-techlab) 0)
         (> (ht-fl upg-roi-ht 'combat-shield -1000.0) 0.0)))
  (define step5-idle-bay-only-under-pressure?
    (and idle-ready-bay-lvl1-start?
         imminent-home-danger?
         (not mature-econ-upg-override?)
         (not foundational-pressure-ready?)
         (not ready-ta-psi-storm-uncond?)
         (not ready-hive-lurker-upg-uncond?)
         (not ready-hydra-upg-core?)
         (not ready-terran-combat-shield-uncond?)
         (not step5-zerg-evo-push-ok?)))
  (when (and (not (and suspect-corner-float?
                       (< ally-flyer-aa-sup 8.0)
                       (< (resource-ledger-avail-min ledger) 450))) ; physics: preserve <450M for air hunters under corner-float
             (or handoff-active?
                 mature-econ-upg-override?
                 idle-ready-bay-lvl1-start?
                 ready-ta-psi-storm-uncond?
                 ready-hive-lurker-upg-uncond?
                 ready-hydra-upg-core?
                 ready-terran-combat-shield-uncond?
                 (and post-opening-or-handoff? (> best-foundational-upg-roi 0.0)))
             (or (not imminent-home-danger?)
                 mature-econ-upg-override?
                 foundational-pressure-ready?
                 ready-ta-psi-storm-uncond?
                 ready-hive-lurker-upg-uncond?
                 ready-hydra-upg-core?
                 ready-terran-combat-shield-uncond?
                 step5-zerg-evo-push-ok?
                 idle-ready-bay-lvl1-start?)
             (or (> best-foundational-upg-roi 0.0) ; physics: positive ROI on Stimpack/Shield/Charge/Storm/Hooks schedules immediately!
                 ready-ta-psi-storm-uncond?
                 ready-hive-lurker-upg-uncond?
                 ready-hydra-upg-core?
                 ready-terran-combat-shield-uncond?
                 (>= ally-sup s-safe)
                 (>= workers 34) ; pro-data: >= 34w unlocks +1/+2 & secondary unit upgrades when home is safe
                 step5-zerg-evo-push-ok?
                 idle-ready-bay-lvl1-start?
                 (and (>= g-upgrades CC-GOAL-UPG-SCHED-FLOOR)
                      (>= (resource-ledger-avail-min ledger) 450)))) ; physics: < 34w & < s-safe requires >= 450M liquidity for secondary upgs
    (define chain-upgs (if handoff (bo-handoff-spec-upgrade-chain handoff) '()))
    (define sorted-comp-entries
      (sort (hash->list comp-mix)
            (lambda (a b)
              (if (= (cdr a) (cdr b))
                  (symbol<? (car b) (car a))
                  (> (cdr a) (cdr b))))))
    ;; Only pull `comp-upgs` for units that are either already present (`>= 2` live) or once `>= 48` workers,
    ;; so hypothetical clade-prior units (`0` Hellions -> `infernal-pre-igniter`) never starve core Siege Tanks!
    (define protoss-multi-air-tech?
      (and (eq? race 'Protoss)
           (or capital-or-heavy-air-active?
               (>= (+ (count-equivalent-structures tot 'stargate)
                      (count-equivalent-structures tot 'fleet-beacon))
                   2)))) ; physics: >= 2 Stargate/FleetBeacon air-tech structures pre-research Air +1/+2
    (define comp-upgs
      (apply append
             (for/list ([kv (in-list sorted-comp-entries)]
                        #:when (and (>= (cdr kv) CC-UPGRADE-MIN-COMP-SHARE)
                                    (or (>= (count-equivalent-units units (car kv)) 2) ; physics: >= 2 live units benefit immediately
                                        (>= workers 48) ; pro-data: >= 48w mature economy pre-researches composition upgrades
                                        (and protoss-multi-air-tech?
                                             (memq (car kv) '(void-ray tempest carrier phoenix oracle))
                                             (>= workers 36))))) ; pro-data: >= 36w Skytoss pre-researches Air +1/+2
               (hash-ref UNIT-MATCHING-UPGRADES (car kv) '()))))
    (define live-army-upgs
      (apply append
             (for/list ([u (in-list (solver-candidate-unit-syms race))]
                        #:when (and (>= (count-equivalent-units units u) 3) ; physics: >= 3 standing units justify upgrade track
                                    (or (not capital-or-heavy-air-active?)
                                        (>= (ht-fl comp-mix u 0.0) 0.05)))) ; governor-param: skip <5%-share leftover tracks vs capital air
               (hash-ref UNIT-MATCHING-UPGRADES u '()))))
    (define pos-roi-upgs
      (sort (for/list ([(up u-roi) (in-hash upg-roi-ht)]
                       #:when (> u-roi 0.0))
              up)
            symbol<?))
    (define filtered-chain-upgs
      (if capital-or-heavy-air-active?
          (filter (lambda (up)
                    (or (memq up comp-upgs)
                        (memq up '(warp-gate-research metabolic-boost stimpack combat-shield weapon-refit
                                   psi-storm grooved-spines muscular-augments))))
                  chain-upgs)
          chain-upgs))
    (define resonating-glaives-allowed?
      (or (>= (ht-fl comp-mix 'adept 0.0) 0.15) ; pro-data: >= 15% Adept composition share unlocks Glaives
          (>= (* 2.0 (exact->inexact (count-equivalent-units units 'adept))) 12.0))) ; physics: >= 12.0 Adept supply (6 Adepts)
    (define blink-allowed?
      (or (>= (count-equivalent-units units 'stalker) 3) ; physics: >= 3 live Stalkers immediately leverage Blink
          (>= (ht-fl comp-mix 'stalker 0.0) 0.12))) ; governor-param: >= 0.12 Stalker share unlocks Blink research
    (define pu-step5 (macro-step-input-produced-unit-counts input))
    (define-values (cum-ling-s5 tot-cum-s5 live-ling-s5 tot-live-s5)
      (if (eq? race 'Zerg)
          (for/fold ([cls 0.0] [tcs 0.0] [lls 0.0] [tls 0.0]) ([v (in-list (solver-candidate-unit-syms race))])
            (define-values (_um _ug us) (unit-cumulative-cost-supply v))
            (define eff-us (max 0.5 us))
            (define l-cnt (count-equivalent-units units v))
            (define c-cnt
              (if (eq? v 'zergling)
                  (max l-cnt (- (ht-int pu-step5 'zergling 0) (ht-int pu-step5 'baneling 0)))
                  (max l-cnt (ht-int pu-step5 v 0))))
            (define l-sup (* eff-us (exact->inexact l-cnt)))
            (define c-sup (* eff-us (exact->inexact c-cnt)))
            (values (if (eq? v 'zergling) (+ cls c-sup) cls) (+ tcs c-sup)
                    (if (eq? v 'zergling) (+ lls l-sup) lls) (+ tls l-sup)))
          (values 0.0 0.0 0.0 0.0)))
    (define cum-zergling-share-main
      (max (ht-fl comp-mix 'zergling 0.0)
           (if (>= tot-cum-s5 8.0) (/ cum-ling-s5 tot-cum-s5) 0.0)
           (if (>= tot-live-s5 8.0) (/ live-ling-s5 tot-live-s5) 0.0)))
    (define-values (z-live-missile-s5 z-live-melee-s5)
      (if (eq? race 'Zerg)
          (zerg-live-missile-vs-melee-supply units)
          (values 0.0 0.0)))
    (define z-missile-dominant-s5?
      (zerg-missile-track-preferred? input comp-mix)) ; physics: W58-P0-3C(v) + W60-P0-2C Missile dominance / ready Warren+HydraDen prefers Missile track (#5187318/#5187484)
    (define zerg-melee1-extra-upgs
      (if (eq? race 'Zerg)
          (append
           (if (and (not z-missile-dominant-s5?)
                    (> cum-zergling-share-main 0.25) ; governor-param: > 0.25 cumulative Zergling share pairs +1 Melee with Ground Armor
                    (or (not (or (memq 'zerg-missile-weapons-1 r-upgs)
                                 (memq 'zerg-missile-weapons-1 p-upgs)))
                        (or (memq 'zerg-ground-armor-2 r-upgs)
                            (memq 'zerg-ground-armor-2 p-upgs))))
               '(zerg-melee-weapons-1)
               '())
           (if (or (> cum-zergling-share-main 0.25)
                   z-missile-dominant-s5?
                   (>= (count-equivalent-structures tot 'evolution-chamber) 2)) ; physics: Ground Carapace benefits both Melee and Missile Zerg ground armies
               '(zerg-ground-armor-1 zerg-ground-armor-2)
               '()))
          '()))
    (define defer-stim-defend-rush-s5?
      (and (eq? race 'Terran)
           (eq? posture 'defend-rush)
           (< (+ (count-equivalent-units units 'marine)
                 (count-equivalent-units units 'marauder)
                 (count-equivalent-units units 'ghost))
              6))) ; physics: < 6 Bio units under defend-rush trains mobile defenders before 100M/100G Stimpack
    (define raw-candidate-upgs
      (filter (lambda (up)
                (and (or (not (eq? up 'resonating-glaives)) resonating-glaives-allowed?)
                     (or (not (eq? up 'blink)) blink-allowed?)
                     (or (not (eq? up 'stimpack)) (not defer-stim-defend-rush-s5?))
                     (or (not (eq? up 'weapon-refit)) (has-live-or-building-battlecruiser? input units ledger)) ; physics: W58-P0-3C(iv) never research Yamato with 0 live/building BCs
                     (or (not (eq? up 'personal-cloaking)) (>= (count-equivalent-units units 'ghost) 1)) ; physics: W60-P0-2B never research Personal Cloaking with 0 live Ghosts
                     (or (not (eq? up 'concussive-shells)) (not capital-or-heavy-air-active?) (>= (resource-ledger-avail-gas ledger) 250)) ; physics: W60-P0-2A ground Marauder slow never drains <250G AA gas vs capital/heavy air
                     (or (not (eq? up 'flux-vanes)) (not (or pvt-cvw-mech-main? pvp-zero-void-ray-main?))))) ; physics: W58-P0-3C(iii) suppress VoidRay speed upgrade when VoidRays zeroed
              (remove-duplicates
               (append (if ready-ta-psi-storm-uncond? '(psi-storm) '())
                       (if ready-hive-lurker-upg-uncond? '(seismic-spines adaptive-talons) '())
                       (if ready-hydra-upg-core? '(grooved-spines muscular-augments) '())
                       (if ready-terran-combat-shield-uncond? '(combat-shield) '())
                       (if capital-or-heavy-air-active?
                           (append pos-roi-upgs comp-upgs live-army-upgs filtered-chain-upgs)
                           (append zerg-melee1-extra-upgs pos-roi-upgs live-army-upgs comp-upgs chain-upgs))))))
    ;; Sort candidate upgrades by continuous Affected-Mass ROI `Delta_Phi(u)`, with a modest
    ;; chain-priority bonus so planned upgrade sequences stay ordered when ROIs are comparable.
    (define zerg-open-evo-slots
      (if (eq? race 'Zerg) (ledger-open-slot-count ledger 'evolution-chamber) 0)) ; physics: open Evolution Chamber research slots
    (define zerg-any-wep1-started?
      (or (memq 'zerg-melee-weapons-1 r-upgs) (memq 'zerg-melee-weapons-1 p-upgs)
          (memq 'zerg-missile-weapons-1 r-upgs) (memq 'zerg-missile-weapons-1 p-upgs)))
    (define zerg-any-wep2-started?
      (or (memq 'zerg-melee-weapons-2 r-upgs) (memq 'zerg-melee-weapons-2 p-upgs)
          (memq 'zerg-missile-weapons-2 r-upgs) (memq 'zerg-missile-weapons-2 p-upgs)))
    (define zerg-arm1-started?
      (or (memq 'zerg-ground-armor-1 r-upgs) (memq 'zerg-ground-armor-1 p-upgs)))
    (define zerg-arm2-started?
      (or (memq 'zerg-ground-armor-2 r-upgs) (memq 'zerg-ground-armor-2 p-upgs)))
    (define zerg-plus12-pair-unstarted?
      (and (eq? race 'Zerg)
           (not (eq? enemy-race 'Zerg))
           (< air-share 0.35) ; physics: < 35% enemy air share
           (or (and (>= t-bases 3)
                    (or (> zerg-open-evo-slots 0)
                        (>= (count-equivalent-structures tot 'evolution-chamber) 2))
                    (or (not zerg-any-wep1-started?) (not zerg-arm1-started?)))
               (and (> (count-equivalent-structures tot 'lair) 0)
                    (or (and zerg-any-wep1-started? (not zerg-any-wep2-started?))
                        (and zerg-arm1-started? (not zerg-arm2-started?)))))))
    (define ally-air-sup-s5 (if (eq? race 'Zerg) (ally-air-combat-supply race units) 0.0))
    (define (zerg-evo-scaling-bonus up)
      (+ (cond
           [(and (eq? up 'seismic-spines)
                 enemy-bio-tank-confirmed?
                 (>= e-tank-cnt-main 3.0)) ; physics: 10-range Seismic Spines ranks #1 vs >= 3 Siege Tanks
            2350.0]
           [(and (memq up '(seismic-spines adaptive-talons))
                 (> (count-equivalent-structures rdy 'lurker-den) 0)
                 (> (count-equivalent-structures rdy 'hive) 0)
                 (or (>= (* 3.0 (exact->inexact (count-equivalent-units units 'lurker))) 6.0)
                     (and (>= (ht-fl comp-mix 'lurker 0.0) 0.08)
                          (or (not (and (> zerg-open-evo-slots 0) zerg-plus12-pair-unstarted?))
                              (>= (resource-ledger-avail-gas ledger) 375))))) ; physics: standing Lurkers or funded +2 ranks Seismic/Talons #1
            (cond
              [(eq? up 'seismic-spines) 2250.0] ; physics: Range 10 Seismic Spines ranks #1 on ready Hive+LurkerDen
              [(and (>= workers 42) ; pro-data: finish open-Evo +2/+2 alongside Seismic Spines before Adaptive Talons on >=42w macro
                    (> zerg-open-evo-slots 0)
                    zerg-plus12-pair-unstarted?
                    (< (resource-ledger-avail-gas ledger) 375)) ; physics: < 375G (225G +2 Armor + 150G Talons) starts open Evo +2 first
               0.0]
              [else 2050.0])]
           [(and ready-hydra-upg-core?
                 (memq up '(grooved-spines muscular-augments)))
            (let* ([hnd (lookup-sc2-tech-node up)]
                   [h-gcost (if hnd (sc2-tech-node-gas-cost hnd) 100)]) ; sc2-constant: 100G GroovedSpines / MuscularAugments
              (if (and (> zerg-open-evo-slots 0)
                       zerg-plus12-pair-unstarted?
                       (< (resource-ledger-avail-gas ledger) (+ h-gcost 150))) ; physics: W61-P0-2C start open Evo +1/+2 first when gas < ug-cost + 150G
                  0.0
                  (if (eq? up 'grooved-spines) 1150.0 1050.0)))] ; physics: W61-P0-2C T1-core Hydra Range > Speed priority (yields to open Evo +1/+2 at 1400..1650)
           [else 0.0])
         (if (and (or (> zerg-open-evo-slots 0) ; physics: >= 1 open Evolution Chamber slot
                      (and (> (slot-busy-wait-sec ledger 'evolution-chamber) 0.0)
                           (<= (slot-busy-wait-sec ledger 'evolution-chamber) CC-UPG-HANDOFF-BUSY-MAX-SEC))) ; physics: <= 25s +1->+2 handoff window
                  (memq up '(zerg-melee-weapons-1 zerg-melee-weapons-2 zerg-melee-weapons-3
                             zerg-missile-weapons-1 zerg-missile-weapons-2 zerg-missile-weapons-3
                             zerg-ground-armor-1 zerg-ground-armor-2 zerg-ground-armor-3)))
             (cond
               [(and (> (count-equivalent-structures rdy 'hive) 0) ; physics: W55-P0-1C completed +2 on ready Hive chains +3 immediately
                     (or (and (eq? up 'zerg-melee-weapons-3) (memq 'zerg-melee-weapons-2 r-upgs))
                         (and (eq? up 'zerg-missile-weapons-3) (memq 'zerg-missile-weapons-2 r-upgs))
                         (and (eq? up 'zerg-ground-armor-3) (memq 'zerg-ground-armor-2 r-upgs))))
                (if (>= air-share 0.35) 140.0 2150.0)] ; governor-param: finish active +2 -> +3 Hive track before starting brand-new +1 track
               [(and (or z-missile-dominant-s5?
                         (and (or (memq 'zerg-missile-weapons-1 r-upgs)
                                  (memq 'zerg-missile-weapons-1 p-upgs))
                              (not zerg-arm2-started?))) ; physics: W58-P0-3C(v) finish active Missile +2 & Armor +2 before starting 2nd Melee track (#5187318)
                     (memq up '(zerg-melee-weapons-1 zerg-melee-weapons-2 zerg-melee-weapons-3)))
                0.0]
               [(and (not z-missile-dominant-s5?)
                     (or (memq 'zerg-melee-weapons-1 r-upgs)
                         (memq 'zerg-melee-weapons-1 p-upgs))
                     (not zerg-arm2-started?)
                     (memq up '(zerg-missile-weapons-1 zerg-missile-weapons-2 zerg-missile-weapons-3)))
                0.0] ; physics: finish active Melee +2 & Armor +2 before starting 2nd Missile track
               [(and z-missile-dominant-s5?
                     (memq up '(zerg-missile-weapons-1 zerg-missile-weapons-2 zerg-missile-weapons-3)))
                (if (>= air-share 0.35) 120.0 1650.0)] ; governor-param: rank Zerg Missile weapons strictly #1 when Missile supply dominates
               [else
                (if (>= air-share 0.35) 45.0 1400.0)]) ; governor-param: keep open/handoff Evolution Chambers #1 in candidate-upgs across all ground matchups
             0.0)
         (if (and (eq? race 'Zerg)
                  (> (+ (ledger-open-slot-count ledger 'spire)
                        (ledger-open-slot-count ledger 'greater-spire))
                     0) ; physics: >= 1 open Spire / Greater Spire research slot
                  (memq up '(zerg-flyer-weapons-1 zerg-flyer-weapons-2 zerg-flyer-weapons-3
                             zerg-flyer-armor-1 zerg-flyer-armor-2 zerg-flyer-armor-3))
                  (>= ally-air-sup-s5 8.0)) ; physics: >= 8.0 allied flyer supply justifies parallel Spire upgrades
             420.0 ; governor-param: keep open Spire researching Flyer +1/+2/+3 in parallel with Evolution Chambers
             0.0)
         (if (and (eq? race 'Zerg)
                  (eq? up 'neural-parasite)
                  (> (ledger-open-slot-count ledger 'infestation-pit) 0) ; physics: parallel InfestationPit research slot
                  (> (ht-fl upg-roi-ht 'neural-parasite -1000.0) 0.0))
             420.0 ; governor-param: keep idle InfestationPit researching Neural Parasite vs capital/massive units
             0.0)
         (if (and ready-ta-psi-storm-uncond? (eq? up 'psi-storm))
             1800.0 ; physics: W55-P0-1A ready TemplarArchive starts Psi Storm ahead of filler upgrades
             0.0)
         (if (and ready-terran-combat-shield-uncond? (eq? up 'combat-shield))
             1200.0 ; physics: W60-P0-2A ready BarracksTechLab starts Combat Shield ahead of E-Bay starvation once Stimpack done/in-progress
             0.0)
         (if (and (eq? race 'Terran)
                  (eq? up 'concussive-shells)
                  (not idle-ready-bay-lvl1-start?) ; physics: keep E-Bay +1 Weapons on schedule ahead of Concussive Shells
                  (not capital-or-heavy-air-active?) ; physics: ground Marauder slow never preempts anti-air upgrades
                  (> (ledger-open-slot-count ledger 'barracks-techlab) 0)
                  (> (ht-fl upg-roi-ht 'concussive-shells -1000.0) 0.0))
             420.0 ; physics: W60-P0-2A keep open BarracksTechLab researching 50M/50G Concussive Shells for Marauders once +1 Weapons started
             0.0)
         (if (and (memq up '(protoss-ground-weapons-2 protoss-ground-weapons-3
                             protoss-air-weapons-2 protoss-air-weapons-3))
                  (tech-prereqs-ready? up rdy units r-upgs))
             (if (and (memq up '(protoss-ground-weapons-2 protoss-ground-weapons-3))
                      (> (ledger-open-slot-count ledger 'forge) 0)
                      (> (ht-fl upg-roi-ht up -100.0) 0.0))
                 420.0 ; governor-param: start unlocked +2/+3 Ground Weapons on idle Forge ahead of filler/side upgrades
                 95.0) ; governor-param: prioritize +2/+3 weapons ahead of +1 armor on single-Forge/CyberCore once unlocked
             0.0)
         (if (or (and idle-ready-bay-lvl1-start?
                      (idle-ready-bay-lvl1-weapons-sym? up))
                 (and universal-midgame-on-schedule-upg?
                      (or (and (eq? race 'Protoss)
                               (> (ledger-open-slot-count ledger 'forge) 0)
                               (memq up '(protoss-ground-weapons-1 protoss-ground-weapons-2 protoss-ground-weapons-3
                                          protoss-ground-armor-1 protoss-ground-armor-2 protoss-ground-armor-3)))
                          (and (eq? race 'Terran)
                               (> (ledger-open-slot-count ledger 'engineering-bay) 0)
                               (memq up '(terran-infantry-weapons-1 terran-infantry-weapons-2 terran-infantry-weapons-3
                                          terran-infantry-armor-1 terran-infantry-armor-2 terran-infantry-armor-3)))
                          (and (eq? race 'Terran)
                               (> (ledger-open-slot-count ledger 'armory) 0)
                               (memq up '(terran-vehicle-weapons-1 terran-vehicle-weapons-2 terran-vehicle-weapons-3
                                          terran-ship-weapons-1 terran-ship-weapons-2 terran-ship-weapons-3
                                          terran-vehicle-and-ship-plating-1 terran-vehicle-and-ship-plating-2 terran-vehicle-and-ship-plating-3))))))
             140.0 ; governor-param: keep idle Forge/EBay/Armory scaling upgrades active on schedule (preserves Weapons > Armor order)
             0.0)))
    (define candidate-upgs
      (sort raw-candidate-upgs >
            #:key (lambda (a)
                    (+ (ht-fl upg-roi-ht a -250.0)
                       (if (memq a filtered-chain-upgs) 25.0 0.0)
                       (zerg-evo-scaling-bonus a)))
            #:cache-keys? #t))

    (define max-concurrent-upgs0
      (cond
        [(and (eq? race 'Protoss)
              (< workers 42) ; pro-data: < 42w 2-base Protoss ramp
              (< (count-equivalent-structures tot 'gateway) 3)) ; pro-data: finish 3-Gate backbone before 2nd concurrent upg
         1]
        [(and (>= r-bases 3)
              (>= live-worker-fleet 34) ; pro-data: >= 34w 3-base scaling floor
              (or (> zerg-open-evo-slots 0)
                  (and (eq? race 'Zerg)
                       (> (slot-busy-wait-sec ledger 'evolution-chamber) 0.0)
                       (<= (slot-busy-wait-sec ledger 'evolution-chamber) CC-UPG-HANDOFF-BUSY-MAX-SEC))))
         4] ; pro-data: never leave an open or <=25s-handoff 3-base Evolution Chamber idle waiting behind side upgrades
        [(and zerg-peaceful-6m-opening?
              (>= workers 56) ; pro-data: >= 56w high-saturation peaceful Drone push caps non-Evo upgrades at 2 before 8:02
              (< frame 10800)) ; pro-data: < 8:02 (10800f) peaceful Zerg caps non-Evo upgrades at 2 to hit 8m army target
         2]
        [(and (>= r-bases 3)
              (>= workers 36) ; pro-data: >= 36w 3-base scaling floor
              (>= (resource-ledger-avail-min ledger) 500)) ; physics: >= 500M bank preserves Larva liquidity
         4]
        [(< workers 42) 2] ; pro-data: <= 2 concurrent upgrades below 42w preserves 6m army/worker curve
        [else 3])) ; pro-data: <= 3 concurrent upgrades at >= 42w on 2 bases
    (define max-concurrent-upgs
      (if (or ready-ta-psi-storm-uncond?
              ready-hive-lurker-upg-uncond?
              ready-terran-combat-shield-uncond?
              (and ready-hydra-upg-core?
                   (or (= zerg-open-evo-slots 0)
                       (not zerg-plus12-pair-unstarted?)
                       (>= (resource-ledger-avail-gas ledger) 250)))) ; physics: W61-P0-2C ready HydraDen never stalls behind dual-Evo concurrent cap
          (max max-concurrent-upgs0 (add1 (length p-upgs))) ; physics: W55-P0-1A + W59-P0-2B + W60-P0-2A + W61-P0-2C
          max-concurrent-upgs0))
    (define open-cap-aa-slots-step5
      (+ (ledger-open-slot-count ledger 'stargate)
         (ledger-open-slot-count ledger 'starport-techlab)
         (ledger-open-slot-count ledger 'factory-techlab)))
    (define zerg-parallel-spire-open?
      (and (eq? race 'Zerg)
           (> zerg-open-evo-slots 0)
           (> (+ (ledger-open-slot-count ledger 'spire)
                 (ledger-open-slot-count ledger 'greater-spire))
              0)
           (>= (ally-air-combat-supply race units) 8.0) ; physics: >= 8.0 allied flyer supply
           (>= (resource-ledger-avail-gas ledger) 350))) ; physics: >= 350G funds parallel Evo + Spire starts
    (define max-starts-this-step
      (cond
        [(or (and (eq? race 'Zerg)
                  (>= (ledger-open-slot-count ledger 'larva) 8) ; physics: >= 8 banked Larvae need mineral liquidity
                  (< (resource-ledger-avail-min ledger) 1200)) ; physics: < 1200M leaves minerals for Larva wave
             (and capital-or-heavy-air-active?
                  (or (< ally-sup (* 0.75 s-safe)) ; governor-param: < 0.75x AA parity caps upgrades at 1/step unless high bank
                      (> open-cap-aa-slots-step5 0)) ; physics: open Stargate/TechLab queue needs gas/mineral liquidity for AA unit
                  (or (< (resource-ledger-avail-min ledger) 1200) ; physics: < 1200M preserves liquidity for infra + Thor/BC/Tempest
                      (< (resource-ledger-avail-gas ledger) 800)))) ; physics: < 800G preserves 175-300G for Stargate/Starport AA unit
         1]
        [zerg-parallel-spire-open? 3] ; pro-data: <= 3 parallel upgrade starts when dual Evolution Chambers + Spire are open
        [else 2])) ; pro-data: <= 2 upgrade starts on a single step
    (for ([up (in-list candidate-upgs)]
          #:when (and (< (length scheduled-upgs-rev) max-starts-this-step)
                      (< (+ (length p-upgs) (length scheduled-upgs-rev)) max-concurrent-upgs)
                      (not (upg-stalled-on-cooldown? st up frame r-upgs p-upgs)) ; physics: W62-P0-2A back off unexecutable upgrades starving T1-core units (#5188648)
                      (not (and early-tvp-3gate-chargelot-main?
                                (< ally-sup 16.0) ; physics: W62-P0-2D < 16.0 supply vs 3-Gate Chargelot suppresses extra upgrades (#5189896)
                                (not (and (eq? up 'concussive-shells)
                                          (>= ally-sup 10.0)
                                          (>= (count-equivalent-units units 'marauder) 2)
                                          (>= (resource-ledger-avail-min ledger) 100)
                                          (>= (resource-ledger-avail-gas ledger) 100)))))))
      (define prev-up (hash-ref SEQUENTIAL-UPGRADE-PREV up #f))
      (define prev-done?
        (or (not prev-up) (memq prev-up r-upgs)))
      (define prev-finishing-soon?
        (and (not prev-done?)
             prev-up
             (memq prev-up p-upgs)
             (memq up PRIMARY-SCALING-UPGRADES)
             (any-upg-progress>=? (list prev-up) 0.78))) ; physics: >= 78% +1/+2 progress (<= 25s left) pre-banks successor escrow
      (when (and (or prev-done? prev-finishing-soon?)
                 (or (not step5-idle-bay-only-under-pressure?)
                     (idle-ready-bay-lvl1-weapons-sym? up)
                     (and ready-ta-psi-storm-uncond? (eq? up 'psi-storm))
                     (and ready-hive-lurker-upg-uncond? (memq up '(seismic-spines adaptive-talons)))
                     (and ready-hydra-upg-core? (memq up '(grooved-spines muscular-augments)))
                     (and ready-terran-combat-shield-uncond? (eq? up 'combat-shield))) ; physics: under pressure, fast-track +1 Weapons / Psi Storm / Hive Lurker / Hydra / Combat Shield
                 (or (null? scheduled-upgs-rev)
                     (>= (resource-ledger-avail-min ledger) 200)) ; physics: keep mineral liquidity for army after 1st upg
                 (not (tech-satisfied? up rdy tot units r-upgs p-upgs 1))
                 (not (upgrade-superseded-by-higher? up r-upgs p-upgs))
                 (tech-prereqs-ready? up rdy units (if prev-finishing-soon? (cons prev-up r-upgs) r-upgs)))
        (define unode (lookup-sc2-tech-node up))
        (when unode
          (define uslot (resolve-producer-slot-for-node ledger up))
          (define u-roi (ht-fl upg-roi-ht up -100.0))
          (define foundational-combat-upg?
            (not (not (memq up FOUNDATIONAL-COMBAT-UPGS))))
          (define idle-ready-bay-lvl1-this-upg?
            (and idle-ready-bay-lvl1-start?
                 (idle-ready-bay-lvl1-weapons-sym? up)
                 (> (ledger-open-slot-count ledger uslot) 0)))
          (define early-larva-starve?
            (and (eq? race 'Zerg)
                 (not idle-ready-bay-lvl1-this-upg?) ; physics: W53-P0-2 idle ready Evo starts +1 Weapons at >= 26w
                 (or (and (not foundational-combat-upg?)
                          (< workers 34) ; pro-data: < 34w Zerg feeds Drone/Roach Larva split before secondary T2 upgrades
                          (>= (ledger-open-slot-count ledger 'larva) 3)
                          (< (resource-ledger-avail-min ledger) 450)) ; physics: < 450M cannot fund upgrade + Drone + Queen + Larva wave
                     (and (not foundational-combat-upg?)
                          (not (memq up PRIMARY-SCALING-UPGRADES)) ; physics: never starve +1/+2/+3 Evolution Chamber or foundational combat upgrades
                          (not (memq up '(pneumatized-carapace burrow)))
                          (>= (+ (length r-upgs) (length p-upgs) (length scheduled-upgs-rev)) 5) ; physics: >= 5 upgrades already banked/active
                          (< enemy-upg-adv 1)
                          (>= (ledger-open-slot-count ledger 'larva) 1)
                          (< (resource-ledger-avail-min ledger) (+ (sc2-tech-node-min-cost unode) 150)))))) ; physics: keep 150M Larva liquidity before 6th+ secondary upgrade
          (define zerg-evo-ground-scaling-upg?
            (not (not (memq up '(zerg-melee-weapons-1 zerg-melee-weapons-2 zerg-melee-weapons-3
                                 zerg-missile-weapons-1 zerg-missile-weapons-2 zerg-missile-weapons-3
                                 zerg-ground-armor-1 zerg-ground-armor-2 zerg-ground-armor-3)))))
          (define ready-ta-psi-storm-this-upg?
            (and ready-ta-psi-storm-uncond? (eq? up 'psi-storm)))
          (define ready-hive-lurker-this-upg?
            (and ready-hive-lurker-upg-uncond? (memq up '(seismic-spines adaptive-talons))))
          (define ready-hydra-upg-this-upg?
            (and ready-hydra-upg-core?
                 (memq up '(grooved-spines muscular-augments))
                 (not (and (> zerg-open-evo-slots 0)
                           zerg-plus12-pair-unstarted?
                           (< (resource-ledger-avail-gas ledger) (+ (sc2-tech-node-gas-cost unode) 150)))))) ; physics: W61-P0-2C defer to open Evo +1/+2 when gas < ug-cost + 150G
          (define ready-terran-combat-shield-this-upg?
            (and ready-terran-combat-shield-uncond? (eq? up 'combat-shield)))
          (define zerg-hive-plus3-chain?
            (and (eq? race 'Zerg)
                 (> (count-equivalent-structures rdy 'hive) 0)
                 (memq up '(zerg-melee-weapons-3 zerg-missile-weapons-3 zerg-ground-armor-3))
                 (or (> zerg-open-evo-slots 0) prev-finishing-soon?) ; physics: W55-P0-1C chain +3/+3 immediately on Hive completion
                 (>= r-bases 2)
                 (>= live-worker-fleet 36))) ; pro-data: >= 36w Hive economy sustains +3/+3 melee/missile/carapace chaining
          (define zerg-dual-evo-open-slot-save?
            (or zerg-hive-plus3-chain?
                (and (eq? race 'Zerg)
                     zerg-evo-ground-scaling-upg?
                     (or (> zerg-open-evo-slots 0) prev-finishing-soon?) ; physics: >= 1 open Evo slot or <= 25s +1->+2 handoff window
                     (>= (count-equivalent-structures rdy 'evolution-chamber) 2) ; physics: 2 ready Evolution Chambers built for parallel +1/+2
                     (>= r-bases 2) ; pro-data: >= 2 ready bases sustains dual-Evo gas escrow
                     (>= live-worker-fleet 30) ; pro-data: >= 30w live Drone fleet sustains dual-Evo +1/+2 through defense leases
                     (>= frame 8000) ; pro-data: >= 5:57 (8000f) post-opening Drone benchmark window
                     (or (not zerg-peaceful-6m-opening?)
                         (> (count-equivalent-structures rdy 'baneling-nest) 0) ; physics: ready Baneling Nest needs escrow protection vs Step 6 morph drain
                         (memq posture '(defend-rush defend-harass))))))
          (define bay-scaling-upg?
            (not (not (memq up '(zerg-melee-weapons-1 zerg-melee-weapons-2 zerg-melee-weapons-3
                                 zerg-missile-weapons-1 zerg-missile-weapons-2 zerg-missile-weapons-3
                                 zerg-ground-armor-1 zerg-ground-armor-2 zerg-ground-armor-3
                                 terran-infantry-weapons-1 terran-infantry-weapons-2 terran-infantry-weapons-3
                                 terran-infantry-armor-1 terran-infantry-armor-2 terran-infantry-armor-3
                                 terran-vehicle-weapons-1 terran-vehicle-weapons-2 terran-vehicle-weapons-3
                                 terran-ship-weapons-1 terran-ship-weapons-2 terran-ship-weapons-3
                                 terran-vehicle-and-ship-plating-1 terran-vehicle-and-ship-plating-2 terran-vehicle-and-ship-plating-3
                                 protoss-ground-weapons-1 protoss-ground-weapons-2 protoss-ground-weapons-3
                                 protoss-ground-armor-1 protoss-ground-armor-2 protoss-ground-armor-3)))))
          (define on-schedule-bay-scaling-upg?
            (and (or universal-midgame-on-schedule-upg?
                     idle-ready-bay-lvl1-this-upg?)
                 bay-scaling-upg?
                 (> u-roi 0.0)
                 (or (> (ledger-open-slot-count ledger uslot) 0) prev-finishing-soon?)))
          (define zerg-peaceful-6m-guard?
            (and zerg-peaceful-6m-opening?
                 (not zerg-dual-evo-open-slot-save?)
                 (not (and on-schedule-bay-scaling-upg? zerg-evo-ground-scaling-upg?))))
          (define zerg-peaceful-drone-ramp-guard?
            (and zerg-peaceful-6m-guard?
                 (not (eq? up 'metabolic-boost))
                 (< workers zerg-peaceful-upg-w-floor)
                 (or (eq? up 'glial-reconstitution)
                     (< (count-equivalent-units units 'baneling) 4)) ; physics: >= 4 Banelings only override guard for Hooks/+1
                 (< (resource-ledger-avail-min ledger) 350))) ; physics: >= 350M surplus funds both T2 upgrade and Drone wave
          (define upg-tier
            (if (or ready-ta-psi-storm-this-upg? ; physics: W55-P0-1A unconditional T1-core Psi Storm on ready TemplarArchive
                    ready-hive-lurker-this-upg? ; physics: W59-P0-2B unconditional T1-core Seismic Spines / Adaptive Talons on ready Hive+LurkerDen (#5187910)
                    ready-hydra-upg-this-upg? ; physics: W61-P0-2C T1-core Grooved Spines / Muscular Augments on ready HydraDen (defers to open Evo +1/+2)
                    ready-terran-combat-shield-this-upg? ; physics: W60-P0-2A unconditional T1-core Combat Shield once Stimpack done/in-progress (#5188638)
                    zerg-dual-evo-open-slot-save?
                    on-schedule-bay-scaling-upg?
                    (and (not zerg-peaceful-drone-ramp-guard?)
                         (or (not imminent-home-danger?)
                             mature-econ-upg-override?
                             (and foundational-combat-upg? foundational-pressure-ready?)
                             (and (eq? race 'Zerg)
                                  (>= r-bases 2)
                                  (>= workers 34) ; pro-data: >= 34w on 2+ ready bases promotes open Evo +1/+2 to T1-core
                                  (> zerg-open-evo-slots 0)))
                         (or (and foundational-combat-upg? (> u-roi 20.0)) ; physics: high-ROI Stimpack/Shield/Charge/Storm/Hooks/Glial promotes to T1-core
                             (and (memq up PRIMARY-SCALING-UPGRADES)
                                  (or (> u-roi (if (and zerg-peaceful-6m-guard? (< workers zerg-peaceful-upg-w-floor)) 40.0 0.0)) ; pro-data: peaceful Zerg 6m Drone guard
                                      (>= g-upgrades CC-GOAL-UPG-CORE-FLOOR))
                                  (or (>= workers scaling-upg-worker-floor)
                                      (and mature-2base-pt-z-upg? (>= live-worker-fleet scaling-upg-worker-floor))
                                      (and (eq? race 'Zerg)
                                           (> zerg-open-evo-slots 0)
                                           (or (>= r-bases 3)
                                               (and (>= r-bases 2)
                                                    (or (>= t-bases 3)
                                                        (and zerg-active-ground-war? (not (eq? enemy-race 'Zerg)))))) ; pro-data: >= 2 bases under ZvT/ZvP war or >= 3 total bases promotes +1/+2 to T1-core
                                           (or (>= (count-equivalent-units units 'baneling) 4) ; physics: >= 4 live Banelings justifies T1-core +1/+2
                                               (>= (count-equivalent-units units 'roach) 4) ; physics: >= 4 live Roaches justifies T1-core +1/+2
                                               (and (or (not zerg-peaceful-6m-guard?) (>= workers zerg-peaceful-upg-w-floor))
                                                    (> (+ (count-equivalent-structures rdy 'baneling-nest)
                                                          (count-equivalent-structures rdy 'roach-warren))
                                                       0)))
                                           (>= workers (if (or zerg-peaceful-6m-guard? (eq? enemy-race 'Zerg)) 38 24)))))))) ; pro-data: >= 38w peaceful/ZvZ or >= 24w active ZvT/ZvP +1/+2 floor
                'T1-core
                base-upg-tier))
          (define ug-cost (sc2-tech-node-gas-cost unode))
          (define avail-g-now (resource-ledger-avail-gas ledger))
          (define have-core-tech-unit?
            (> (+ (count-equivalent-units units 'siege-tank)
                  (count-equivalent-units units 'thor)
                  (count-equivalent-units units 'immortal)
                  (count-equivalent-units units 'colossus))
               0))
          (define step5-core-hm
            (if (or ready-ta-psi-storm-this-upg? ; physics: W55-P0-1A ready TemplarArchive schedules Psi Storm ahead of Robo/Stargate filler
                    ready-hive-lurker-this-upg? ; physics: W59-P0-2B ready Hive+LurkerDen schedules Seismic Spines / Adaptive Talons at T1-core (#5187910)
                    ready-hydra-upg-this-upg? ; physics: W61-P0-2C ready HydraDen schedules Grooved Spines / Muscular Augments at T1-core
                    ready-terran-combat-shield-this-upg? ; physics: W60-P0-2A ready BarracksTechLab schedules Combat Shield exempt from E-Bay/headroom starvation
                    (and capital-or-heavy-air-active?
                         (not (memq up '(concussive-shells personal-cloaking))) ; physics: ground side-upgrades never starve open FactoryTechLab Thor / Starport AA
                         (>= ally-sup (* 0.75 s-safe)) ; governor-param: >= 0.75x AA parity unlocks dual-Armory ship/vehicle upgrades
                         (>= r-bases 3)) ; pro-data: >= 3 bases anti-capital upgrade scaling
                    on-schedule-bay-scaling-upg? ; physics: W51-P0-1 idle Forge/EBay/Evo/Armory +1/+2/+3 scaling does not stall behind 275-300M headroom
                    (and terran-tvt-on-schedule-upg?
                         (memq up '(terran-infantry-weapons-1 terran-infantry-armor-1
                                    terran-vehicle-weapons-1 terran-vehicle-and-ship-plating-1))
                         have-core-tech-unit?) ; physics: >= 1 Siege Tank out unlocks 5:00-8:00 TvT +1/+1 without idle-Factory lock
                    (and (memq up PRIMARY-SCALING-UPGRADES)
                         (>= live-worker-fleet 44) ; pro-data: >= 44w mature economy does not starve Armory/EBay/Twilight upgrades behind extra TechLab unit
                         have-core-tech-unit?
                         (or (>= avail-g-now 250) ; physics: >= 250G surplus funds scaling upgrades
                             (> (count-equivalent-structures rdy 'armory) 0)
                             (> (count-equivalent-structures rdy 'twilight-council) 0))))
                0
                (idle-core-tech-unit-min-headroom ledger input we-plan comp-mix
                                                  #:suppressed-units suppressed-units)))
          (define starving-open-first-splash-slot?
            (and (not ready-ta-psi-storm-this-upg?) ; physics: W55-P0-1A ready TemplarArchive never stalls Psi Storm behind Robo/Gateway filler
                 (not ready-hive-lurker-this-upg?) ; physics: W59-P0-2B ready Hive+LurkerDen never stalls Seismic/Talons behind Evo/Viper reserves (#5187910)
                 (not ready-hydra-upg-this-upg?) ; physics: W61-P0-2C ready HydraDen schedules Grooved Spines / Muscular Augments once Evo +1/+2 funded/started
                 (not ready-terran-combat-shield-this-upg?) ; physics: W60-P0-2A ready BarracksTechLab never stalls Combat Shield behind E-Bay/Tank reserves (#5188638)
                 (or (and (> step5-core-hm 0)
                          (not (memq up '(warp-gate-research charge psi-storm stimpack combat-shield metabolic-boost)))
                          (< (resource-ledger-avail-min ledger)
                             (+ step5-core-hm (sc2-tech-node-min-cost unode))))
                     (and (> ug-cost 0)
                          (or (and (or (< workers 34) (= (count-equivalent-units units 'siege-tank) 0)) ; pro-data: never starve 1st Tank or <34w ramp
                                   (< avail-g-now (+ ug-cost 125)) ; physics: 125G Siege Tank reserve
                                   (> (ledger-open-slot-count ledger 'factory-techlab) 0)
                                   (> (ht-fl comp-mix 'siege-tank 0.0) 0.12)
                                   (< (count-equivalent-units units 'siege-tank) 2))
                          (and (= (count-equivalent-units units 'colossus) 0) ; physics: never let ETL/upgs starve Colossus #1
                               (not (eq? up 'psi-storm))
                               (> (count-equivalent-structures rdy 'robotics-bay) 0)
                               (> (ledger-open-slot-count ledger 'robotics-facility) 0)
                               (> (ht-fl comp-mix 'colossus 0.0) 0.08)
                               (< avail-g-now (+ ug-cost 200))) ; physics: 200G Colossus #1 reserve
                          (and (= (+ (count-equivalent-units units 'high-templar)
                                     (count-equivalent-units units 'archon))
                                  0)
                               (not (eq? up 'psi-storm))
                               (not (and (eq? up 'charge)
                                         (or (>= (count-equivalent-units units 'zealot) 1)
                                             (>= (ht-fl comp-mix 'zealot 0.0) CC-UPGRADE-MIN-COMP-SHARE)))) ; physics: active Zealots unlock Charge ahead of 0-HT reserve
                               (> (count-equivalent-structures rdy 'templar-archive) 0)
                               (> (ht-fl comp-mix 'archon 0.0) 0.08)
                               (< avail-g-now (+ ug-cost 150))) ; physics: 150G High Templar #1 reserve
                          (and capital-or-heavy-air-active?
                               (= (+ (count-equivalent-units units 'tempest)
                                     (count-equivalent-units units 'void-ray)
                                     (count-equivalent-units units 'carrier)
                                     (ht-int (macro-step-input-produced-unit-counts input) 'tempest 0)
                                     (ht-int (macro-step-input-produced-unit-counts input) 'void-ray 0)
                                     (ht-int (macro-step-input-produced-unit-counts input) 'carrier 0))
                                  0) ; physics: never let ground/Storm upgrades starve 1st Stargate AA unit vs capital air
                               (not (memq up '(protoss-air-weapons-1 protoss-air-weapons-2 protoss-air-weapons-3
                                               protoss-air-armor-1 protoss-air-armor-2 protoss-air-armor-3)))
                               (not (and (eq? up 'protoss-ground-weapons-2)
                                         (>= (count-equivalent-units units 'stalker) 4))) ; physics: anti-Tempest Blink Stalker backbone keeps +2 Weapons unlocked on idle Forge
                               (> (count-equivalent-structures rdy 'fleet-beacon) 0)
                               (> (ledger-open-slot-count ledger 'stargate) 0)
                               (or (< (resource-ledger-avail-min ledger)
                                      (+ (sc2-tech-node-min-cost unode) 850)) ; physics: 850M reserves Stargate/infra + 250M Tempest #1
                                   (< avail-g-now (+ ug-cost 475)))) ; physics: 475G reserves 150G air upg + 150G Stargate + 175G Tempest #1
                          (and (eq? race 'Terran)
                               tvp-ghost-emp-triggered?
                               (not (memq up '(stimpack combat-shield concussive-shells))) ; physics: W62-P0-2A Armory/EBay upgrades never steal gas from first 4 TvP EMP Ghosts (#5188648)
                               (> (count-equivalent-structures rdy 'ghost-academy) 0)
                               (> (ledger-open-slot-count ledger 'barracks-techlab) 0)
                               (< (count-equivalent-units units 'ghost) 4) ; pro-data: first 4 TvP EMP Ghosts take gas priority over Armory upgrades
                               (< avail-g-now (+ ug-cost 125))) ; sc2-constant: 125G Ghost gas reserve
                          (and (eq? race 'Terran)
                               capital-or-heavy-air-active?
                               (= (+ (count-equivalent-units units 'viking-fighter)
                                     (count-equivalent-units units 'thor))
                                  0) ; physics: never let Bio/ground upgrades starve 1st Viking + 2nd Starport vs capital air
                               (> (count-equivalent-structures rdy 'starport) 0)
                               (or (< (resource-ledger-avail-min ledger)
                                      (+ (sc2-tech-node-min-cost unode) 300)) ; physics: 300M reserves 150M Viking #1 + 150M Starport #2
                                   (< avail-g-now (+ ug-cost 175)))) ; physics: 175G reserves 75G Viking #1 + 100G Starport #2
                          (and (= (count-equivalent-units units 'lurker) 0)
                               (> (count-equivalent-structures rdy 'lurker-den) 0)
                               (> (count-equivalent-units units 'hydralisk) 0)
                               (> (ht-fl comp-mix 'lurker 0.0) 0.08)
                               (< avail-g-now (+ ug-cost 100))) ; physics: 100G Lurker #1 morph reserve
                          (and (eq? race 'Zerg)
                               (not capital-or-heavy-air-active?)
                               (not (eq? up 'seismic-spines))
                               (not (and zerg-hive-plus3-chain?
                                         (null? scheduled-upgs-rev)
                                         (>= avail-g-now (+ ug-cost 100)))) ; physics: W55-P0-1C commit Hive +3/+3 at ug+100G (leaves >=100G for Step-6 morphs without 450-500G Viper/Ultra stall)
                               (not (and (memq up '(zerg-flyer-weapons-1 zerg-flyer-weapons-2 zerg-flyer-weapons-3
                                                    zerg-flyer-armor-1 zerg-flyer-armor-2 zerg-flyer-armor-3))
                                         (>= (ally-air-combat-supply race units) 8.0))) ; physics: >= 8.0 flyer supply runs parallel Spire +1/+2/+3
                               (> (count-equivalent-structures rdy 'hive) 0)
                               (> (ledger-open-slot-count ledger 'larva) 0)
                               (or (and (> (count-equivalent-structures rdy 'ultralisk-cavern) 0)
                                        (>= (ht-fl comp-mix 'ultralisk 0.0) 0.08)
                                        (< (count-equivalent-units units 'ultralisk) 2)
                                        (or (< avail-g-now (+ ug-cost 200)) ; physics: 200G Ultralisk #1-2 gas reserve
                                            (< (resource-ledger-avail-min ledger)
                                               (+ (sc2-tech-node-min-cost unode) 300)))) ; physics: 300M Ultralisk #1-2 mineral reserve
                                   (and (> (count-equivalent-structures rdy 'infestation-pit) 0)
                                        (>= (ht-fl comp-mix 'viper 0.0) 0.06)
                                        (< (count-equivalent-units units 'viper) 2)
                                        (< avail-g-now (+ ug-cost 200))))) ; physics: 200G Viper #1-2 gas reserve
                     (and (eq? race 'Zerg)
                          (< (count-equivalent-units units 'corruptor) 4) ; physics: first 4 Corruptors before Spire upgrade drains gas
                          (> (count-equivalent-structures rdy 'spire) 0)
                          (> (ledger-open-slot-count ledger 'larva) 0)
                          (>= (+ (ht-fl enemy-dist 'tempest 0.0)
                                 (ht-fl enemy-dist 'carrier 0.0)
                                 (ht-fl enemy-dist 'battlecruiser 0.0)
                                 (ht-fl enemy-dist 'brood-lord 0.0))
                              2.0) ; physics: >= 2 enemy capital ships demand immediate Corruptor wave
                          (< avail-g-now (+ ug-cost 100))) ; physics: 100G Corruptor reserve
                     (and (eq? race 'Protoss)
                          (eq? up 'protoss-air-armor-1)
                          (memq 'protoss-air-weapons-1 r-upgs)
                          (not (memq 'protoss-air-weapons-2 r-upgs))
                          (> (count-equivalent-structures tot 'fleet-beacon) 0)) ; physics: keep CyberCore free for Air Weapons +2 once FleetBeacon is building
                     (and (eq? race 'Protoss)
                          (eq? up 'protoss-ground-armor-1)
                          (memq 'protoss-ground-weapons-1 r-upgs)
                          (not (memq 'protoss-ground-weapons-2 r-upgs))
                          (not (memq 'protoss-ground-weapons-2 p-upgs))
                          (> (count-equivalent-structures tot 'twilight-council) 0)) ; physics: keep Forge free for Ground Weapons +2 once Twilight is building
                     (and (memq up AIR-ONLY-SCALING-UPGRADES)
                          (< (ally-air-combat-supply race units) 4.0)) ; physics: < 4.0 allied air combat supply blocks empty-fleet air upgrades across all 3 races
                     (and (eq? race 'Zerg)
                          (memq up '(burrow pneumatized-carapace))
                          (<= (count-equivalent-structures rdy 'hive) 0)
                          (< (ledger-open-slot-count ledger 'townhall) 2)) ; physics: keep >= 1 TownHall slot free for Lair -> Hive morph
                     (and (eq? race 'Zerg)
                          (eq? up 'zerg-missile-weapons-1)
                          (not z-missile-dominant-s5?) ; physics: W60-P0-2C never lock Missile+1 behind early-Ling Melee+1/+2 once Missile track preferred
                          (or (memq 'zerg-melee-weapons-1 r-upgs)
                              (memq 'zerg-melee-weapons-1 p-upgs))
                          (or (and (not (memq 'zerg-ground-armor-1 r-upgs))
                                   (not (memq 'zerg-ground-armor-1 p-upgs)))
                              (and (> (count-equivalent-structures rdy 'lair) 0)
                                   (or (and (not (memq 'zerg-ground-armor-2 r-upgs))
                                            (not (memq 'zerg-ground-armor-2 p-upgs)))
                                       (and (not (memq 'zerg-melee-weapons-2 r-upgs))
                                            (not (memq 'zerg-melee-weapons-2 p-upgs))))))
                          (or (< avail-g-now 325) ; physics: < 325G (100G +1 Missile + 225G +2 Melee/Armor)
                              (<= (ledger-open-slot-count ledger 'evolution-chamber) 1))) ; physics: <= 1 open Evo finishes active Melee+Armor +2 track first
                     (and (eq? race 'Zerg)
                          (eq? up 'zerg-melee-weapons-1)
                          (or (memq 'zerg-missile-weapons-1 r-upgs)
                              (memq 'zerg-missile-weapons-1 p-upgs))
                          (or (and (not (memq 'zerg-ground-armor-1 r-upgs))
                                   (not (memq 'zerg-ground-armor-1 p-upgs)))
                              (and (> (count-equivalent-structures rdy 'lair) 0)
                                   (or (and (not (memq 'zerg-ground-armor-2 r-upgs))
                                            (not (memq 'zerg-ground-armor-2 p-upgs)))
                                       (and (not (memq 'zerg-missile-weapons-2 r-upgs))
                                            (not (memq 'zerg-missile-weapons-2 p-upgs))))))) ; physics: finish active Missile+Armor +2/+2 pair before cross-track Melee +1
                     (and (eq? race 'Zerg)
                          (let* ([cur-open-evo-slots (ledger-open-slot-count ledger 'evolution-chamber)]
                                 [total-rdy-evos-lp (count-equivalent-structures rdy 'evolution-chamber)]
                                 [busy-evos-lp (max 0 (- total-rdy-evos-lp cur-open-evo-slots))]
                                 [gas-or-busy-evo-ok?
                                  (or (>= avail-g-now (+ ug-cost 75)) ; physics: >= 75G Vespene buffer beyond upgrade cost
                                      (>= busy-evos-lp 1))] ; physics: >= 1 Evolution Chamber already researching
                                 [plus2-safe-or-funded?
                                  (and gas-or-busy-evo-ok?
                                       (not zerg-plus12-pair-unstarted?))] ; physics: defer non-Evo exemptions to +1/+2 escrow until pair queued
                                 [bane-cnt-lp (max (count-equivalent-units units 'baneling)
                                                   (ht-int (macro-step-input-produced-unit-counts input) 'baneling 0))]
                                 [bane-sup-lp (* 0.5 (exact->inexact bane-cnt-lp))]
                                 [hydra-sup-lp (* 2.0 (exact->inexact (count-equivalent-units units 'hydralisk)))]
                                 [lurker-sup-lp (* 3.0 (exact->inexact (count-equivalent-units units 'lurker)))]
                                 [roach-cnt-lp (count-equivalent-units units 'roach)]
                                 [enemy-tank-cnt-lp
                                  (+ (ht-fl enemy-dist 'siege-tank 0.0)
                                     (ht-fl enemy-dist 'siege-tank-sieged 0.0))]
                                 [exempt-hooks-or-glial?
                                  (or (and (eq? up 'seismic-spines)
                                           (>= enemy-tank-cnt-lp 2.0)) ; physics: >= 2 Siege Tanks exempts 10-range Seismic Spines
                                      (and (eq? up 'glial-reconstitution)
                                           (>= roach-cnt-lp 6) ; physics: >= 6 standing Roaches (12.0 supply) exempts Glial
                                           (or (not zerg-plus12-pair-unstarted?)
                                               (= cur-open-evo-slots 0)
                                               (>= avail-g-now 325))) ; physics: 225G +2 Armor + 100G Glial starts open Evo +2 before Glial
                                      (and (eq? up 'centrifical-hooks)
                                           (eq? enemy-race 'Zerg)
                                           (>= bane-cnt-lp 6)) ; physics: >= 6 Banelings in ZvZ exempts Hooks
                                      (and gas-or-busy-evo-ok?
                                           (memq up '(adaptive-talons seismic-spines))
                                           (>= lurker-sup-lp 6.0)) ; physics: >= 6.0 standing Lurker supply exempts Hive Lurker upgrades
                                      (and gas-or-busy-evo-ok?
                                           (memq up '(grooved-spines muscular-augments))
                                           (or (not zerg-plus12-pair-unstarted?)
                                               (= cur-open-evo-slots 0)
                                               (>= avail-g-now (+ ug-cost 150))) ; physics: start open Evo +1/+2 first unless gas funds both
                                           (or (>= hydra-sup-lp 4.0) ; physics: W59-P0-2B >= 2 live Hydralisks (4.0 supply) exempts Range/Speed (#5185751)
                                               (>= (ht-int (macro-step-input-produced-unit-counts input) 'hydralisk 0) 4) ; physics: >= 4 produced Hydras survives attrition
                                               (and (>= (ht-fl comp-mix 'hydralisk 0.0) 0.08)
                                                    (>= workers 50)))) ; pro-data: >= 50w post-3-base Drone ramp pre-researches Hydra upgrades before Hydras spawn
                                      (and gas-or-busy-evo-ok?
                                           (memq up '(zerg-flyer-weapons-1 zerg-flyer-weapons-2 zerg-flyer-weapons-3
                                                      zerg-flyer-armor-1 zerg-flyer-armor-2 zerg-flyer-armor-3))
                                           (>= (ally-air-combat-supply race units) 8.0)) ; physics: >= 8.0 flyer supply exempts parallel Spire Flyer +1/+2/+3
                                      (and plus2-safe-or-funded?
                                           (or (and (eq? up 'centrifical-hooks)
                                                    (>= bane-sup-lp 6.0)) ; physics: >= 6.0 Baneling supply exempts Hooks once +2 safe
                                               (and (memq up '(grooved-spines muscular-augments))
                                                    (>= hydra-sup-lp 8.0)) ; physics: >= 8.0 Hydralisk supply exempts Hydra upgrades
                                               (and (memq up '(adaptive-talons seismic-spines))
                                                    (>= (ht-fl comp-mix 'lurker 0.0) 0.08)) ; physics: >= 0.08 Lurker target share exempts once +2 safe
                                               (and (memq up '(zerg-flyer-weapons-1 zerg-flyer-weapons-2 zerg-flyer-weapons-3
                                                               zerg-flyer-armor-1 zerg-flyer-armor-2 zerg-flyer-armor-3))
                                                    (>= (ally-air-combat-supply race units) 8.0)) ; physics: >= 8.0 flyer supply exempts Spire Flyer +1/+2/+3 once +2 safe
                                               (eq? up 'zergling-attackspeed)
                                               (eq? up 'burrow)
                                               (and (eq? up 'pneumatized-carapace)
                                                    (> (count-equivalent-structures rdy 'lair) 0)
                                                    (>= workers 48) ; pro-data: >= 48w on Lair vs P/T exempts Overlord speed
                                                    (memq enemy-race '(Protoss Terran))))))])
                            (and (not exempt-hooks-or-glial?)
                                 (or (> cur-open-evo-slots 0) ; physics: >= 1 open Evolution Chamber slot waiting for +1/+2/+3
                                     (and (>= (count-equivalent-structures tot 'evolution-chamber) 2)
                                          (> (count-equivalent-structures tot 'evolution-chamber)
                                             (count-equivalent-structures rdy 'evolution-chamber))
                                          (not (memq 'zerg-ground-armor-1 r-upgs))
                                          (not (memq 'zerg-ground-armor-1 p-upgs))) ; physics: 2nd Evo building (<25s ETA) reserves 150G for +1 Armor
                                     (and (or zerg-active-ground-war?
                                              (and (not (eq? enemy-race 'Zerg))
                                                   (>= r-bases 3) (< air-share 0.35))) ; pro-data: 3-base ZvT/ZvP vs ground pre-banks 225G for +2
                                          (> (count-equivalent-structures tot 'lair) 0)
                                          (or zerg-any-wep1-started? zerg-arm1-started?)
                                          (or (not zerg-any-wep2-started?) (not zerg-arm2-started?)))) ; physics: pre-bank +2 reserve while Lair/Evo #2 finishes
                                 (or (>= enemy-upg-adv 1)
                                     zerg-active-ground-war?
                                     (and (>= r-bases 3) (< air-share 0.35))) ; pro-data: 3-base Zerg vs ground keeps open Evolution Chambers fed
                                 (not (memq up '(metabolic-boost
                                                 zerg-melee-weapons-1 zerg-melee-weapons-2 zerg-melee-weapons-3
                                                 zerg-missile-weapons-1 zerg-missile-weapons-2 zerg-missile-weapons-3
                                                 zerg-ground-armor-1 zerg-ground-armor-2 zerg-ground-armor-3)))
                                 (or (not (eq? up 'centrifical-hooks))
                                     (and (> cur-open-evo-slots 0)
                                          (>= r-bases 3) ; pro-data: >= 3 bases starts +1 on open Evo before 150G Hooks
                                          (>= workers 38) ; pro-data: >= 38w 3-base Zerg +1 floor
                                          (not zerg-any-wep1-started?))
                                     (and (or zerg-active-ground-war?
                                              (and (eq? enemy-race 'Terran)
                                                   (>= t-bases 3) ; pro-data: >= 3 total bases ZvT starts +1 Armor on Evo #2 before Hooks
                                                   (< air-share 0.35))) ; physics: < 35% enemy air share
                                          (or (> cur-open-evo-slots 0)
                                              (>= (count-equivalent-structures tot 'evolution-chamber) 2)) ; physics: 2nd Evo ready or <25s from completion
                                          (not zerg-arm1-started?)) ; physics: start +1 Ground Armor on Evo #2 before 150G Hooks
                                     (and (> (count-equivalent-structures tot 'lair) 0)
                                          (or (and zerg-any-wep1-started? (not zerg-any-wep2-started?))
                                              (and zerg-arm1-started? (not zerg-arm2-started?))))) ; physics: keep Lair +2 reserve across morph/handoff before Hooks drains 150G
                                 (let* ([lair-otw? (> (count-equivalent-structures tot 'lair) 0)]
                                        [stagger-p2?
                                         (and lair-otw?
                                              (>= (count-equivalent-structures tot 'evolution-chamber) 2) ; physics: dual-Evo +2/+2 pair handoff
                                              (or zerg-any-wep2-started? zerg-arm2-started?)
                                              (or (not zerg-any-wep2-started?) (not zerg-arm2-started?)))]
                                        [evo-res (cond
                                                   [(>= cur-open-evo-slots 2) (if lair-otw? 375 250)] ; physics: 2 open Evos = 150+225=375 Lair +2 pair or 100+150=250 +1 pair
                                                   [stagger-p2? 300] ; physics: 225G +2 Armor + 75G Baneling-morph buffer during Evo #1/#2 stagger
                                                   [else (if lair-otw? 225 150)])]) ; physics: 1 open Evo = 225 Lair +2 Armor or 150 +1 Armor reserve
                                   (or (and (or zerg-active-ground-war? (not (eq? enemy-race 'Zerg)))
                                            (< (resource-ledger-avail-min ledger) (+ (sc2-tech-node-min-cost unode) evo-res)))
                                       (< avail-g-now (+ ug-cost evo-res))))))))))))
          (define open-uslot-cnt (ledger-open-slot-count ledger uslot))
          (when (and prev-done?
                     (> open-uslot-cnt 0)
                     (not early-larva-starve?)
                     (not starving-open-first-splash-slot?))
            (define ureq
              (ledger-request up
                              'counter-comp
                              upg-tier
                              'research
                              (sc2-tech-node-min-cost unode)
                              ug-cost
                              0
                              uslot
                              (tech-node-slot-duration-sec unode)
                              1
                              #f
                              (if (>= enemy-upg-adv 1) 'upgrade-catchup 'upgrade-roi)))
            (if (ledger-try-commit! ledger ureq)
                (begin
                  (record-upg-commit! st up frame)
                  (set! scheduled-upgs-rev (cons up scheduled-upgs-rev)))
                ;; Reserve top ready-bay upgrade when gas-gated with positive affected-mass ROI,
                ;; ONLY when universal `upgrade-escrow-legal?` holds (open slot > 0, prereqs READY, >= 65% gas!).
                (when (upgrade-escrow-legal? up uslot unode)
                (let* ([w-def (- (worker-expand-plan-worker-target we-plan) workers)]
                       [known-upgs (append r-upgs p-upgs scheduled-upgs-rev)]
                       [upg-av-m (exact->inexact (resource-ledger-avail-min ledger))]
                       [upg-av-g (exact->inexact (resource-ledger-avail-gas ledger))]
                       [dt-upg-fund-and-wf
                        (let-values ([(_am _ag nm ng th _lm _lg)
                                      (compute-funding-wait-horizon input #:ledger ledger #:we-plan we-plan)])
                          (define dtf
                            (funding-wait-sec (exact->inexact (sc2-tech-node-min-cost unode))
                                              (exact->inexact ug-cost)
                                              upg-av-m upg-av-g nm ng))
                          (cons dtf (funding-discount-weight dtf th)))]
                       [dt-upg-fund (car dt-upg-fund-and-wf)]
                       [upg-w-fund (cdr dt-upg-fund-and-wf)]
                       [gross-dt-upg-fund
                        (funding-wait-sec (exact->inexact (sc2-tech-node-min-cost unode))
                                          (exact->inexact ug-cost)
                                          upg-av-m
                                          upg-av-g
                                          (max 1.0 (resource-ledger-m-rate-sec ledger)) ; physics: gross mineral rate before Step 6
                                          (max 0.5 (resource-ledger-g-rate-sec ledger)))] ; physics: gross gas rate before Step 6 combat drain
                       [zerg-peaceful-resv-w-floor
                        (if (and zerg-evo-ready?
                                 (or (not zerg-peaceful-6m-guard?)
                                     (>= frame 10800) ; pro-data: >= 8:02 post-benchmark unlocks <50w peaceful +2 escrow
                                     (null? known-upgs))) ; physics: 0 upgrades started always unlocks >=38w escrow
                            38
                            50)]
                       [mature-scaling-save-ok?
                        (and (memq up PRIMARY-SCALING-UPGRADES)
                             (or zerg-dual-evo-open-slot-save?
                                 on-schedule-bay-scaling-upg?
                                 (and (or (>= r-bases 3) ; pro-data: >= 3 bases protects +1->+2->+3 gas escrow up to 68s
                                          mature-2base-pt-z-upg?
                                          (>= (count-equivalent-structures rdy 'evolution-chamber) 2) ; physics: 2 ready Evos sustain parallel +1/+2 escrow
                                          (and (eq? race 'Protoss)
                                               capital-or-heavy-air-active?
                                               (>= (+ (count-equivalent-structures rdy 'forge)
                                                      (count-equivalent-structures rdy 'cybernetics-core))
                                                   2))) ; physics: Forge + CyberCore sustain +2 Weapons escrow vs capital air
                                      (>= (if (eq? race 'Zerg) workers live-worker-fleet)
                                          (cond [universal-midgame-on-schedule-upg? 34] ; pro-data: >= 34w universal midgame +1/+1 -> +2/+2 -> +3/+3 escrow
                                                [zerg-peaceful-6m-guard? zerg-peaceful-resv-w-floor]
                                                [(eq? race 'Zerg) (if (and zerg-active-ground-war? (not (eq? enemy-race 'Zerg))) 24 36)] ; pro-data: >= 24w ZvT/ZvP war or >= 36w ZvZ/standard
                                                [(and (eq? race 'Protoss) capital-or-heavy-air-active?) 38] ; pro-data: >= 38w Protoss vs capital air
                                                [terran-tvt-on-schedule-upg? 34] ; pro-data: >= 34w 2-base TvT reserves +1/+1 on schedule
                                                [else 44])))) ; pro-data: >= 36w active Zerg, >= 44w P/T
                             (<= gross-dt-upg-fund 68.0))] ; governor-param: <= 68.0s gross funding horizon reserves 225..300G +2/+3 upgs at <30G
                       [has-level1-upg?
                        (ormap (lambda (u1) (memq u1 known-upgs))
                               '(zerg-melee-weapons-1 zerg-missile-weapons-1 zerg-ground-armor-1
                                 zerg-flyer-weapons-1 zerg-flyer-armor-1
                                 terran-infantry-weapons-1 terran-infantry-armor-1
                                 terran-vehicle-weapons-1 terran-ship-weapons-1
                                 terran-vehicle-and-ship-plating-1
                                 protoss-ground-weapons-1 protoss-ground-armor-1
                                 protoss-shields-1 protoss-air-weapons-1 protoss-air-armor-1))])
                  (define existing-upg-resvs
                    (for/sum ([rv (in-list (resource-ledger-reservations ledger))]
                              #:when (eq? (ledger-request-action-kind (ledger-reservation-req rv)) 'research))
                      1))
                  (define zerg-24w-evo-ok?
                    (and zerg-active-ground-war? (not (eq? enemy-race 'Zerg))))
                  (define dual-upg-w
                    (cond
                      [zerg-dual-evo-open-slot-save? 30] ; pro-data: >= 30w active dual-Evo Zerg keeps both Evolution Chambers funded
                      [(and (eq? race 'Zerg)
                            (or zerg-active-ground-war?
                                (and (not zerg-peaceful-6m-opening?)
                                     (>= (count-equivalent-structures rdy 'evolution-chamber) 2))) ; physics: 2 ready Evos sustain dual +1/+2 escrow
                            (>= frame 7504)) ; pro-data: >= 5:35 (7504f) post-opening dual-Evo window
                       (if zerg-24w-evo-ok? 24 36)] ; pro-data: >= 24w ZvT/ZvP ground war or >= 36w dual-Evo Zerg post-5:35
                      [(>= r-bases 3) 46] ; pro-data: >= 46w on 3+ bases unlocks +2 weapon escrow alongside expand/tech
                      [else 52])) ; pro-data: >= 52w on 2 bases preserves 3rd Nexus/CC before dual upgrade escrow
                  (define max-upg-resvs
                    (if (>= (if zerg-dual-evo-open-slot-save? live-worker-fleet workers) dual-upg-w) 2 1)) ; pro-data: <= 1 upgrade escrow early; <= 2 on dual upgrade bays
                  (define max-tot-resvs
                    (if (or zerg-dual-evo-open-slot-save?
                            (and (not zerg-peaceful-6m-opening?)
                                 (> zerg-open-evo-slots 0)
                                 (memq up PRIMARY-SCALING-UPGRADES)
                                 (>= workers (if zerg-24w-evo-ok? 24 36)))) ; pro-data: >= 24w ZvT/ZvP ground war or >= 36w open Evo slot
                        4 ; governor-param: <= 4 total escrows keeps idle Evolution Chamber funded alongside Hive/T3 tech
                        (if (>= workers dual-upg-w) 3 1))) ; governor-param: <= 1 total escrow early; <= 3 on mature economy
                  (when (and (not (slot-has-active-reservation? ledger uslot))
                             (or ready-ta-psi-storm-this-upg?
                                 ready-hive-lurker-this-upg?
                                 ready-terran-combat-shield-this-upg?
                                 (and (< existing-upg-resvs max-upg-resvs)
                                      (<= (length (resource-ledger-reservations ledger)) max-tot-resvs)))
                             (not (and (eq? race 'Zerg)
                                       (or (not foundational-combat-upg?)
                                           (and (eq? up 'glial-reconstitution)
                                                (< (ht-int units 'roach 0) 4))) ; physics: < 4 live Roaches feeds Larvae before 2nd upgrade mineral lock
                                       (not zerg-dual-evo-open-slot-save?)
                                       (not (and (memq up PRIMARY-SCALING-UPGRADES)
                                                 (or (>= r-bases 3) ; pro-data: >= 3 bases protects +1/+2/+3 Evo escrow
                                                     (>= (count-equivalent-structures rdy 'evolution-chamber) 2)) ; physics: 2 ready Evos protect parallel +1/+2 escrow
                                                 (>= workers (if (<= frame 8176) 44 (if zerg-24w-evo-ok? 24 36))))) ; pro-data: never starve post-6:05 3-base +1/+2/+3 Evo escrow
                                       (>= (+ (length p-upgs) (length scheduled-upgs-rev)) 1) ; physics: >= 1 upgrade already active
                                       (< (resource-ledger-avail-min ledger) (sc2-tech-node-min-cost unode))
                                       (>= (resource-ledger-avail-gas ledger) 250))) ; physics: >= 250G gas float feeds Larva units instead of locking minerals
                             (or ready-ta-psi-storm-this-upg?
                                 ready-hive-lurker-this-upg?
                                 ready-terran-combat-shield-this-upg?
                                 mature-scaling-save-ok?
                                 (>= upg-w-fund CC-FUND-RES-DISCOUNT-FLOOR))
                             (or ready-ta-psi-storm-this-upg?
                                 ready-hive-lurker-this-upg?
                                 ready-terran-combat-shield-this-upg?
                                 foundational-combat-upg?
                                 mature-scaling-save-ok?
                                 (< eff-raid-anchor-urg 450.0)) ; physics: protect early <3b gas vs mobile raiders
                             (or ready-ta-psi-storm-this-upg?
                                 ready-hive-lurker-this-upg?
                                 ready-terran-combat-shield-this-upg?
                                 (and foundational-combat-upg? (> u-roi 0.0))
                                 mature-scaling-save-ok?
                                 (and (>= g-upgrades CC-GOAL-UPG-RESERVE-FLOOR)
                                      (memq up PRIMARY-SCALING-UPGRADES)
                                      (or (<= w-def 5)
                                          (>= workers (if (and (eq? race 'Zerg) (not imminent-home-danger?))
                                                          zerg-peaceful-resv-w-floor
                                                          46)))) ; pro-data: saturate within 5w or >= 38w/50w peaceful Zerg / >= 46w P/T
                                 (and (>= workers 36) (<= w-def 5)) ; pro-data: >= 36w & <= 5w deficit reserves upgrades
                                 (>= workers (if zerg-peaceful-6m-guard? zerg-peaceful-resv-w-floor 46)) ; pro-data: >= 38w/50w peaceful Zerg / >= 46w P/T reserves +1/+2/+3 continuously
                                 (and (>= workers 34) (>= frame 8176) (not has-level1-upg?)) ; pro-data: >= 6:05 overdue +1 catchup
                                 (memq up '(stimpack combat-shield concussive-shells warp-gate-research blink metabolic-boost))
                                 (and (eq? up 'charge)
                                      (>= (ht-fl comp-mix 'zealot 0.0) 0.15) ; pro-data: >= 15% Zealot share before forcing Charge
                                      (< air-share 0.50)))) ; physics: skip forced Charge vs >= 50% flying enemy
                    (ledger-reserve! ledger ureq))))))))))

  ;; 5b. Continuous Neural Larva Split (Zerg) & Safe Infrastructure Scaling (`g_infra`)
  ;; - Zerg allocates `drone-larva-quota = round(open_larva * zerg_worker_frac)` Larvae to
  ;;   Drones up to `W*` BEFORE Step 6 combat unit filler, leaving remaining Larvae for army!
  ;; - Terran & Protoss already ran disjoint TownHall worker training at `'T1-core` in Stage 3;
  ;;   run fallback here only if not yet committed and `g_workers >= 0.35`.
  (define fp-dedicated-air-tech?
    (and (frame-perception? fp)
         (> (+ (fp-enemy-count fp 'stargate)
               (fp-enemy-count fp 'fleet-beacon)
               (fp-enemy-count fp 'spire))
            0))) ; physics: fog-remembered enemy air tech triggers T1-core AA Queen surge
  (define zvz-muta-aa-deficit-main?
    (and zvz-muta-flock-main?
         (> (ledger-open-slot-count ledger 'larva) 0)
         (>= (resource-ledger-avail-gas ledger) 50) ; sc2-constant: 50G funds Hydralisk mobile AA
         (or (> (count-equivalent-structures rdy 'hydralisk-den) 0)
             (> (count-equivalent-structures rdy 'spire) 0))
         (< (+ (* 2.0 (exact->inexact (count-equivalent-units units 'hydralisk))) ; sc2-constant: 2.0 supply per Hydralisk
               (* 2.0 (exact->inexact (count-equivalent-units units 'corruptor)))) ; sc2-constant: 2.0 supply per Corruptor
            (* 2.0 zvz-muta-cnt-main)))) ; sc2-constant: 2.0 supply per Mutalisk -> mobile AA precedes extra Queens/Drones
  (define zerg-core-queen-due?
    (and (eq? race 'Zerg)
         (not reserve-air-hunter-supply?)
         (not suspect-corner-float?)
         (not contested-inner-breach?)
         (not (and zvz-muta-aa-deficit-main?
                   (>= (count-equivalent-units units 'queen) r-bases))) ; physics: W54-P1-5 mobile Hydra/Corruptor precedes extra Queens beyond 1/base
         (< (count-equivalent-units units 'queen) 6) ; pro-data: first 6 Queens secure inject + creep + AA
         (>= workers 24) ; pro-data: >= 24w 2-base Drone floor
         (> (count-equivalent-structures rdy 'spawning-pool) 0)
         (> (ledger-open-slot-count ledger 'townhall-any) 0)
         (or fp-dedicated-air-tech?
             (and (>= (resource-ledger-avail-min ledger) 150) ; physics: 150M Queen immediately fundable without starving Larvae
                  (or (and req-aa? (> frame 8176)) ; pro-data: > 6:05 (8176f) anti-air Queen surge
                      (and (>= r-bases 3)
                           (>= workers (if zerg-active-ground-war? 38 55)) ; pro-data: >= 38w active war, >= 55w peaceful ZvT/ZvP Queen #5/#6
                           (> frame (if zerg-active-ground-war? 8176 8960)))))))) ; pro-data: > 6:05 active war, > 6:40 peaceful 5th/6th Queen
  (define pre-drone-infra-ran? #f)
  (when (and (procedure? safe-infra-proc) zerg-core-queen-due?)
    (set! pre-drone-infra-ran? #t)
    (safe-infra-proc comp-mix))
  (define reserve-hive-siegebreaker-supply?
    (and (eq? race 'Zerg)
         (> (count-equivalent-structures rdy 'hive) 0)
         (or (> (count-equivalent-structures (live-total-bldg-counts) 'greater-spire) 0)
             capital-or-heavy-air-active?
             zerg-hive-broodlord-escalation?
             (>= entrenched-gnd-siege-anchors-cnt 3.0) ; physics: >= 3 SiegeTanks/Colossi/Immortals/Archons/Lurkers/Disruptors
             (>= (owm-control-signals-enemy-siege-or-turtle-count sig) 2) ; pro-data: >= 2 OWM siege/turtle anchors
             (and sum (>= (opponent-world-summary-enemy-siege-or-turtle-count sum) 2)))
         (or (< (count-equivalent-units units 'viper) 2) ; physics: < 2 Vipers needs 3-supply Viper headroom
             (and (or (> (count-equivalent-structures (live-total-bldg-counts) 'greater-spire) 0)
                      zerg-hive-broodlord-escalation?
                      (> (ht-fl comp-mix 'brood-lord 0.0) 0.04)) ; physics: reserve BroodLord morph headroom only when GreaterSpire/BroodLord path is active
                  (< (count-equivalent-units units 'brood-lord) 4))))) ; physics: < 4 Brood Lords needs +2-supply morph headroom
  (define ground-supply-reserve-cnt
    (cond
      [reserve-hive-siegebreaker-supply? 10] ; physics: 190/200 ground cap reserves 10 supply for Vipers & BroodLord morphs
      [reserve-air-hunter-supply? 8]         ; sc2-constant: 192/200 ground cap reserves 8 supply for air hunters
      [else 0]))
  (define (exempt-from-ground-supply-cap? u-sym)
    (or (and reserve-air-hunter-supply?
             (mobile-air-hunter-unit? u-sym))
        (and reserve-hive-siegebreaker-supply?
             (not reserve-air-hunter-supply?)
             (or (memq u-sym '(viper brood-lord))
                 (and (eq? u-sym 'corruptor)
                      (< (count-equivalent-units units 'corruptor) 6)))))) ; physics: >= 6 Corruptors respects 190/200 cap so +2-supply BroodLord morph fits
  (define (ground-cap-rem-supply)
    (if (<= ground-supply-reserve-cnt 0)
        (resource-ledger-avail-supply ledger)
        (let ([committed-sup
               (for/sum ([rq (in-list (ledger-committed-requests ledger))])
                 (ledger-request-supply-cost rq))])
          (max 0
               (min (resource-ledger-avail-supply ledger)
                    (- (- SC2-MAX-SUPPLY ground-supply-reserve-cnt)
                       (+ (inexact->exact (ceiling (macro-step-input-supply-used input)))
                          committed-sup)))))))
  ;; W50-P0-1: Zerg < 5:30 (7392f) unpressured early-macro harmony (5m 1,358 vs 783 over-army fix).
  ;; When home is unbreached, no rush/cheese/air-threat is detected, and Drones < 44, keep a modest
  ;; defensive Queen + ~6-8 Ling (~4 supply) safety floor instead of Larva-flushing excess army
  ;; so `worker-and-expand-governor.rkt` saturates 2-3 bases straight to 42-48 Drones by 5:00!
  (define zerg-unpressured-early-drone-phase?
    (and (eq? race 'Zerg)
         (< frame 7392) ; pro-data: < 5:30 (7392f @ 22.4fps) early 2-3 base Drone saturation window
         (< workers 44) ; pro-data: < 44 Drones saturates 2-3 bases before army surge
         (< workers (worker-expand-plan-worker-target we-plan)) ; physics: still below W* worker target
         (not home-under-attack?)
         (not imminent-home-danger?)
         (not early-mass-reaper-threat?) ; physics: W57-P0-3 < 6:00 >= 3 Reapers demands Queen/Speedling/Roach home defense
         (not contested-inner-breach?)
         (not (memq posture '(defend-rush defend-worker-rush cheese-commit)))
         (not capital-or-heavy-air-active?)
         (not sig-air-threat?)
         (not req-aa?)
         (< (owm-inferred-proxy-rush-floor owm) 0.55) ; physics: no OWM-inferred proxy/rush threat
         (<= s-safe 14.0))) ; physics: modest safety floor confirms unpressured macro state
  (define zerg-early-safety-sup-floor
    (max 4.0 s-safe)) ; physics: ~6-8 Zerglings (3-4 supply) or s-safe floor alongside defensive Queens
  (define zerg-early-have-def-sup eff-ally-def-sup)
  (cond
    [(eq? race 'Zerg)
     (define open-larva (ledger-open-slot-count ledger 'larva))
     (define zerg-w-frac (worker-expand-plan-zerg-worker-frac we-plan))
     (define zerg-aa-ready?
       (for/or ([au (in-list '(corruptor mutalisk hydralisk))])
         (and (not (memq au suppressed-units))
              (tech-prereqs-ready? au rdy units r-upgs))))
     (define have-mobile-aa
       (+ (count-equivalent-units units 'corruptor)
          (count-equivalent-units units 'mutalisk)
          (count-equivalent-units units 'hydralisk)))
     (define raw-quota
       (inexact->exact (floor (+ 0.5 (* (exact->inexact open-larva) zerg-w-frac))))) ; physics: half-up Larva quota rounding
     (define base-quota
       (if (and (>= open-larva 2) (>= zerg-w-frac 0.30)) ; governor-param: >= 0.30 worker share with >= 2 Larvae grants >= 1 Drone
           (max 1 raw-quota)
           raw-quota))
     ;; When `flying-enemy-bldg?`, `sig-air-threat?`, or `capital-or-heavy-air-active?` requires mobile AA
     ;; and Zerg already has `>= 36` Drones while AA is under-built, hold >= 50% of open Larvae for AA!
     (define bel-enemy-sup-est
       (max (/ enemy-tot-val 75.0) s-safe)) ; physics: ~75 resource value per enemy supply
     (define hold-drones-for-aa-queen?
       (and fp-dedicated-air-tech?
            (< (count-equivalent-units units 'queen) 6) ; pro-data: secure 6 AA Queens vs scouted Stargate/Spire
            (>= workers 34) ; pro-data: >= 34w 2-base Drone floor already established
            (> (ledger-open-slot-count ledger 'townhall-any) 0)
            (< (resource-ledger-avail-min ledger) 150))) ; physics: hold 1 step so 150M Queen commits without escrow starvation
     (define drone-larva-quota0
       (cond
         [hold-drones-for-aa-queen? 0]
         [(and zvz-muta-aa-deficit-main?
               (>= workers 52)) ; pro-data: >= 52w mature ZvZ economy routes Larvae to Hydras/Corruptors before extra Drones vs >= 4 Mutas
          0]
         [(and (> ground-supply-reserve-cnt 0) (<= (ground-cap-rem-supply) 0)) 0]
         [zerg-unpressured-early-drone-phase?
          (if (>= zerg-early-have-def-sup zerg-early-safety-sup-floor)
              open-larva ; physics: defensive floor covered -> send 100% of open Larvae to Drones up to W*
              (let ([need-safety-lv
                     (min 4 (max 1 (inexact->exact (ceiling (- zerg-early-safety-sup-floor zerg-early-have-def-sup)))))]) ; physics: 1 Larva = 1.0 sup Ling pair
                (max base-quota (max 0 (- open-larva need-safety-lv)))))]
         [(and (or flying-enemy-bldg? sig-air-threat? capital-or-heavy-air-active?)
               zerg-aa-ready?
               (>= workers 36) ; pro-data: >= 36w mature 2+ base economy shares Larvae with urgent AA
               (or (< have-mobile-aa 6) ; physics: < 6 mobile AA units -> reserve >= 50% Larvae for AA squad
                   (and capital-or-heavy-air-active?
                        (< ally-sup (* 0.85 bel-enemy-sup-est)))) ; governor-param: < 0.85x enemy air fleet parity shares Larvae
               (>= open-larva 2))
          (min base-quota (quotient open-larva 2))]
         [else base-quota]))
     (define drone-splash-sup-reserve
       (if (and (>= workers 56) ; pro-data: >=56w saturated 3.5-4 base Zerg respects high-tech splash supply headroom
                (or (>= (resource-ledger-avail-gas ledger) 75) ; physics: >=75G bank, >=1.2 G/s flow, or >=2 ready Extractors
                    (>= (resource-ledger-g-rate-sec ledger) 1.2)
                    (>= (count-equivalent-structures rdy 'extractor) 2))
                (> theta-splash 0.0)
                (for/or ([ts (in-list '(lair hive hydralisk-den lurker-den spire greater-spire infestation-pit ultralisk-cavern))])
                  (> (count-equivalent-structures (live-total-bldg-counts) ts) 0)))
           (inexact->exact
            (round (clamp-fl (* theta-splash 0.18 (exact->inexact SC2-MAX-SUPPLY))
                             0.0
                             (* 0.14 (exact->inexact SC2-MAX-SUPPLY)))))
           0))
     (define eff-drone-sup-reserve (max ground-supply-reserve-cnt drone-splash-sup-reserve))
     (define drone-cap-rem-sup
       (if (<= eff-drone-sup-reserve 0)
           (resource-ledger-avail-supply ledger)
           (let ([committed-sup
                  (for/sum ([rq (in-list (ledger-committed-requests ledger))])
                    (ledger-request-supply-cost rq))])
             (max 0
                  (min (resource-ledger-avail-supply ledger)
                       (- (- SC2-MAX-SUPPLY eff-drone-sup-reserve)
                          (+ (inexact->exact (ceiling (macro-step-input-supply-used input)))
                             committed-sup)))))))
     (define drone-larva-quota
       (if (> eff-drone-sup-reserve 0)
           (min drone-larva-quota0 drone-cap-rem-sup)
           drone-larva-quota0))
     (define expand-res-active?
       (for/or ([r (in-list (resource-ledger-reservations ledger))])
         (eq? (ledger-request-action-kind (ledger-reservation-req r)) 'expand)))
     (when (> drone-larva-quota 0)
       (run-worker-training! ledger input we-plan
                             #:max-larva-quota drone-larva-quota
                             #:tier (if (and expand-res-active?
                                             (>= workers (* SC2-IDEAL-WORKERS-PER-MINERAL-LINE r-bases)))
                                        'T2-macro
                                        'T1-core)))]
    [(and (procedure? worker-train-thunk)
          (not (worker-expand-plan-pt-workers-committed? we-plan))
          (>= g-workers 0.35) ; governor-param: >= 0.35 neural worker activation floor
          (let ([core-hm-pre-w (idle-core-tech-unit-min-headroom ledger input we-plan comp-mix
                                                                 #:suppressed-units suppressed-units)])
            (or (= core-hm-pre-w 0)
                (< (resource-ledger-avail-min ledger) core-hm-pre-w)
                (>= (- (resource-ledger-avail-min ledger) 50) core-hm-pre-w)))) ; physics: 50M deferred worker never starves ready Robo/TechLab unit
     (worker-train-thunk)]
    [else (void)])

  (define open-aa-fac-slots
    (+ (ledger-open-slot-count ledger 'starport-reactor)
       (ledger-open-slot-count ledger 'starport-techlab)
       (ledger-open-slot-count ledger 'factory-techlab)
       (ledger-open-slot-count ledger 'stargate)))
  (define can-scale-infra?
    (and (procedure? safe-infra-proc)
         (not pre-drone-infra-ran?)
         (not (and suspect-corner-float?
                   (< ally-flyer-aa-sup 8.0)
                   (< (resource-ledger-avail-min ledger) 600))) ; physics: preserve <600M for Step 6 air hunters
         (or (not imminent-home-danger?)
             (and (not (eq? posture 'defend-worker-rush))
                  (>= (resource-ledger-avail-min ledger) 1800) ; physics: >= 1800M bank surge converts float into facilities
                  (< (macro-step-input-supply-used input) SC2-MAX-SUPPLY))) ; sc2-constant: < 200 max supply
         (or (>= g-infra CC-GOAL-INFRA-SCALE-FLOOR)
             (>= ally-sup (* 0.50 s-safe)) ; governor-param: >= 0.50x safety floor permits pre-filler infra scaling
             (>= (macro-step-input-minerals input) 350) ; physics: >= 350M step bank scales infra even after expand/workers
             (>= (resource-ledger-avail-min ledger) 250)))) ; physics: >= 250M post-worker float builds Rax/Gate/Bay
  (define defer-infra-behind-open-aa?
    (and can-scale-infra?
         capital-or-heavy-air-active?
         (or (< ally-sup (* 0.75 s-safe)) ; governor-param: fill idle AA facilities before adding empty ones under parity
             (< (resource-ledger-avail-min ledger) 300)) ; physics: < 300M fills idle Starport/Stargate before adding 150M facility
         (> open-aa-fac-slots 0)
         (< (resource-ledger-avail-min ledger) 550))) ; physics: < 550M cannot fund both 150M facility and 300-400M Thor/BC
  (define step5b-core-hm
    (if (and capital-or-heavy-air-active?
             (>= ally-sup (* 0.75 s-safe)) ; governor-param: >= 0.75x AA parity unlocks multi-Starport/Armory scaling vs capital air
             (>= r-bases 3)) ; pro-data: >= 3 bases anti-capital fleet scaling
        0
        (idle-core-tech-unit-min-headroom ledger input we-plan comp-mix
                                          #:suppressed-units suppressed-units)))
  (define defer-infra-behind-open-splash?
    (and can-scale-infra?
         (or unfulfilled-ready-splash-tech?
             (and (> step5b-core-hm 0)
                  (< (resource-ledger-avail-min ledger) (+ step5b-core-hm 150))) ; physics: 150M Gate/Rax + <=275M core tech headroom
             (and (eq? race 'Zerg)
                  (>= (ledger-open-slot-count ledger 'larva) 2) ; physics: >= 2 post-Drone Larvae reserved for combat split
                  (< (resource-ledger-avail-min ledger) 450)) ; physics: < 450M morphs army Larvae before Queen/Evo infra
             (and (memq race '(Terran Protoss))
                  (>= (+ (ledger-open-slot-count ledger 'barracks)
                         (ledger-open-slot-count ledger 'gateway))
                      3) ; physics: >= 3 idle Rax/Gate slots fill standing army before building extra facilities
                  (< (resource-ledger-avail-min ledger) 450)) ; physics: < 450M fills idle queues before adding facilities
             (and (> enemy-clump-gnd-cnt CC-SPLASH-CLUMP-MIN-BODIES)
                  (< (resource-ledger-avail-min ledger) 600) ; physics: fund 1st/2nd Siege Tank/Colossus before adding extra facilities
                  (> (ledger-open-slot-count ledger 'factory-techlab) 0)
                  (< (count-equivalent-units units 'siege-tank) 2)
                  (> (ht-fl comp-mix 'siege-tank 0.0) 0.12)))))
  (when (and can-scale-infra?
             (not defer-infra-behind-open-aa?)
             (not defer-infra-behind-open-splash?))
    (safe-infra-proc comp-mix))

  ;; 6. Rank Ready Combat Units by Supply Deficit & Batch-Train/Morph Across Open Slots
  (define pro-army-sup
    (pro-target-army-supply-at race enemy-race frame))
  (define s-army-target
    (if zerg-unpressured-early-drone-phase?
        zerg-early-safety-sup-floor ; physics: < 5:30 unpressured Zerg holds modest safety floor instead of +16 reinforce inflation
        (max 12.0 s-safe pro-army-sup (+ ally-sup 16.0)))) ; physics: maintain positive reinforce horizon

  (define eff-tot-step6 (live-total-bldg-counts))
  (define rdy-with-morphing-spire
    (if (and (eq? race 'Zerg)
             (= (count-equivalent-structures rdy 'spire) 0)
             (> (count-equivalent-structures eff-tot-step6 'greater-spire) 0))
        (hash-set (if (hash? rdy) rdy (hasheq)) 'spire 1) ; physics: morphing Greater Spire retains completed Spire TechAlias
        rdy))
  (define greater-spire-morph-progress
    (cond
      [(> (count-equivalent-structures rdy 'greater-spire) 0) 1.0]
      [(= (count-equivalent-structures eff-tot-step6 'greater-spire) 0) 0.0]
      [else
       (define fp-gs-prog
         (and (frame-perception? fp)
              (for/fold ([best #f]) ([bl (in-list (list (frame-perception-ally-tech-bldgs fp)
                                                        (frame-perception-ally-in-prog-bldgs fp)))]
                                     #:when (list? bl))
                (for/fold ([b-acc best]) ([b (in-list bl)] #:when (hash? b))
                  (define bsym (or (hash-ref b 'type #f) (hash-ref b 'unit-type #f)))
                  (define bp (or (hash-ref b 'build-progress #f) (hash-ref b 'build_progress #f)))
                  (if (and (eq? bsym 'greater-spire) (real? bp))
                      (max (or b-acc 0.0) (exact->inexact bp))
                      b-acc)))))
       (define gs-nd (lookup-sc2-tech-node 'greater-spire))
       (define gs-dur (if gs-nd (/ (exact->inexact (max 1 (sc2-tech-node-build-frames gs-nd))) SC2-FASTER-FPS) 71.4)) ; physics: LotV Greater Spire morph time
       (define gs-eta (and (hash? etas-enab) (hash-ref etas-enab 'greater-spire #f)))
       (cond
         [(real? fp-gs-prog) fp-gs-prog]
         [(and (real? gs-eta) (>= gs-eta 0.0)) (clamp-fl (- 1.0 (/ (exact->inexact gs-eta) gs-dur)) 0.0 1.0)]
         [(> (ht-int tot 'greater-spire 0) 0) 0.50] ; governor-param: headless total-bldgs morphing Greater Spire treated as >= 0.35
         [else 0.0])]))
  (define gspire-corruptor-stage-ready?
    (and (eq? race 'Zerg)
         (= (count-equivalent-structures rdy 'greater-spire) 0)
         (>= greater-spire-morph-progress 0.35) ; physics: >= 0.35 morph progress (<=46s left) matches 29s Corruptor build time
         (< (count-equivalent-units units 'corruptor) (if zvt-heavy-tank-hive-escalation? 8 6)))) ; physics: W55-P0-1C stage up to 8 Corruptors vs >= 6 Tanks (6 default)

  ;; True when `u` can either be trained/morphed directly OR its tech building is ready and its
  ;; morph-parent unit (`roach`, `hydralisk`, `zergling`, `high-templar`/`dark-templar`, `corruptor`) can be trained!
  (define (unit-or-morph-parent-ready? u)
    (or (tech-prereqs-ready? u rdy units r-upgs)
        (and (memq u '(brood-lord corruptor))
             gspire-corruptor-stage-ready?
             (tech-prereqs-ready? 'corruptor rdy-with-morphing-spire units r-upgs))
        (and (eq? u 'archon)
             (or (and (> (count-equivalent-structures rdy 'templar-archive) 0)
                      (tech-prereqs-ready? 'high-templar rdy units r-upgs))
                 (and (> (count-equivalent-structures rdy 'dark-shrine) 0)
                      (tech-prereqs-ready? 'dark-templar rdy units r-upgs))))
        (let-values ([(mp _mpc) (tech-node-morph-parent u units)])
          (and mp
               (memq mp '(roach hydralisk zergling high-templar dark-templar corruptor))
               (tech-prereqs-ready? mp rdy-with-morphing-spire units r-upgs)
               (let ([unode (lookup-sc2-tech-node u)])
                 (and unode
                      (for/and ([p (in-list (sc2-tech-node-prereqs unode))]
                                #:when (not (eq? p mp)))
                        (or (> (count-equivalent-structures rdy p) 0)
                            (memq p r-upgs)))))))))

  ;; Under 2-base PvZ `defend-rush` vs heavy Roach mass (`>= 5` Roaches/Ravagers) with >= 1 Stargate unit out,
  ;; place front ShieldBattery + RoboticsFacility ahead of extra VoidRays (`#5182248`)!
  (when (and pvz-2b-roach-rush-robo-prio?
             (> (count-equivalent-structures rdy 'cybernetics-core) 0)
             (= (count-equivalent-structures (live-total-bldg-counts) 'robotics-facility) 0))
    (try-promote-tech! 'robotics-facility 'T1-core 'anti-roach-rush-robo))
  ;; When mobile cliff/shade raiders (`eff-raid-anchor-urg >= 550`), a 1-base all-in (`proactive-1base-allin-anchor?`),
  ;; or 2-base Roach rush (`pvz-2b-roach-rush-robo-prio?`) threaten our bases, place front Battery/Bunker before Step 6!
  (define have-static-pre-step6
    (count-equivalent-structures (live-total-bldg-counts) (race-static-ground-sym race)))
  (when (or (and pvz-2b-roach-rush-robo-prio?
                 (< have-static-pre-step6 2)
                 (>= (resource-ledger-avail-min ledger) 100)) ; physics: 100M front Shield Battery vs Roach rush
            (and (>= eff-raid-anchor-urg 550.0) ; physics: >= 550 mobile-raider urgency warrants immediate T0 anchor
                 (< have-static-pre-step6 1)
                 (>= (resource-ledger-avail-min ledger) 250)) ; physics: >= 250M leaves >= 150M for counter-units after 100M anchor
            (and proactive-1base-allin-anchor?
                 (< have-static-pre-step6 2)
                 (>= (resource-ledger-avail-min ledger)
                     (+ (if (= have-static-pre-step6 0) 150 250) step5b-core-hm)))) ; physics: preserve idle Robo/TechLab headroom
    (try-build-choke-static-anchor!))
  ;; Fortify unprotected >44t outer Protoss Nexuses when >= 250M is available before Step 6
  ;; drains 100% of minerals into Gateway filler (`pvp_26_tempest` outer_static_gt_44t fix)!
  (define open-stargate-aa-hm
    (if (and capital-or-heavy-air-active?
             (= (count-equivalent-units units 'tempest) 0) ; physics: hold 100M headroom until 1st Tempest starts on ready Fleet Beacon
             (> (count-equivalent-structures rdy 'fleet-beacon) 0)
             (> (ledger-open-slot-count ledger 'stargate) 0)
             (>= (resource-ledger-avail-gas ledger) 150)) ; physics: >= 150G ready for Tempest/VoidRay
        100 ; physics: keep >= 350M before 100M outer Battery/Cannon so >= 250M remains for Tempest #1
        0))
  (define protoss-open-combat-slots-pre6
    (if (eq? race 'Protoss)
        (+ (ledger-open-slot-count ledger 'warp-gate)
           (ledger-open-slot-count ledger 'gateway)
           (ledger-open-slot-count ledger 'robotics-facility)
           (ledger-open-slot-count ledger 'stargate))
        0))
  (when (and (eq? race 'Protoss)
             (>= frame 9408) ; pro-data: >= 420s outer-base static anchor window
             (>= r-bases 3)
             (not (and (>= (resource-ledger-avail-min ledger) 800) ; physics: W54-P0-4A >= 800M flush spends open combat slots ahead of outer static def
                       (< (macro-step-input-supply-used input) 194) ; physics: < 194 supply leaves combat flush headroom
                       (> protoss-open-combat-slots-pre6 0)))
             (>= (resource-ledger-avail-min ledger) (+ 250 (max step5b-core-hm open-stargate-aa-hm)))) ; physics: >= 250M + core/Stargate headroom
    (try-build-outer-base-static-anchors!))

  (define bio-stim-need-medivac?
    (and (eq? race 'Terran)
         (>= live-bio-sup-med-cc 10) ; physics: >= 10 Bio supply utilizes Stim Medivac sustain
         (not (and suspect-corner-float? (< ally-flyer-aa-sup 8.0))) ; physics: mobile air hunter takes priority under corner float
         (< ally-medivac-sup-main (- medivac-target-sup-main 1.0)))) ; physics: W55-P1-4 keep Bio Medivac heal floor funded up to full 0.20 * ally_bio_sup target

  (define known-uc-cc
    (if sum (opponent-world-summary-known-unit-counts sum) (hasheq)))
  (define obs-armored-gnd-cnt-cc
    (for/fold ([c 0]) ([s (in-list '(stalker immortal marauder roach ravager siege-tank siege-tank-sieged thor colossus lurker lurker-mp-burrowed ultralisk))])
      (+ c (max (if (frame-perception? fp) (fp-enemy-count fp s) 0)
                (ht-int known-uc-cc s 0)))))
  (define enemy-armored-gnd-val-cc
    (for/fold ([v 0.0]) ([s (in-list '(stalker immortal marauder roach ravager siege-tank siege-tank-sieged thor colossus lurker lurker-mp-burrowed ultralisk))])
      (+ v (* (ht-fl enemy-dist s 0.0) (exact->inexact (max 75 (enemy-combat-unit-value s)))))))
  (define enemy-armored-gnd-share-cc
    (if (> enemy-tot-val 0.0) (/ enemy-armored-gnd-val-cc enemy-tot-val) 0.0))
  (define techlab-prio-active-cc?
    (or handoff-active?
        (>= workers 28) ; pro-data: >= 28w post-opening economy reserves TechLab slots
        imminent-home-danger?
        (>= (ht-fl enemy-dist 'reaper 0.0) 2.0) ; pro-data: >= 2 Reapers unlocks continuous Marauder/Tank on 1 base
        (< (count-equivalent-units units 'marauder) 1))) ; physics: guarantee 1st Marauder on 1st TechLab even pre-handoff

  (define eff-vis-air-val-for-sup
    (if (or suspect-corner-float? enemy-ths-cleared?) fp-vis-air-val raw-fp-vis-air-val))
  (define enemy-air-sup-main
    (max (/ eff-vis-air-val-for-sup 112.5) ; physics: ~112.5 resource value per air supply fallback
         (for/fold ([as 0.0]) ([(e cnt) (in-hash enemy-dist)])
           (if (and (or (unit-stat-bool e 'flying?) (sc2-unit-is-flying-sym? e))
                    (not (hash-ref WEAPONLESS-SUPPORT-FLYER-SYMS e #f)))
               (let-values ([(_em _eg esup)
                             (unit-cumulative-cost-supply (if (eq? e 'viking-fighter) 'viking e))])
                 (+ as (* cnt (max 1.0 esup))))
               as))))
  (define enemy-viking-target-sup-main
    (+ enemy-air-sup-main
       (* 6.0 (ht-fl enemy-dist 'colossus 0.0)))) ; sc2-constant: 6.0 supply per Colossus (targetable by Viking AA)
  (define ally-aa-sup-main
    (for/fold ([as 0.0]) ([au (in-list (solver-candidate-unit-syms race))])
      (if (weapon-aa-combat-unit? au)
          (let-values ([(_am _ag asup)
                        (unit-cumulative-cost-supply (if (eq? au 'viking-fighter) 'viking au))])
            (define cnt-au (count-equivalent-units units au))
            (define eff-cnt-au
              (if (eq? au 'queen) (max 0 (- cnt-au r-bases)) cnt-au)) ; physics: subtract 1 inject Queen/base from mobile AA supply
            (+ as (* (exact->inexact eff-cnt-au) (max 1.0 asup))))
          as)))
  (define enemy-gnd-siege-val-main
    (max (* 150.0 (exact->inexact enemy-static-fort-pre)) ; physics: 150M static fortification wall counts toward Brood Lord siege threshold
         (for/fold ([sv 0.0])
                   ([es (in-list '(siege-tank siege-tank-sieged thor thor-ap immortal colossus disruptor
                                   archon high-templar lurker lurker-mp lurker-burrowed lurker-mp-burrowed
                                   planetary-fortress bunker photon-cannon spine-crawler))])
           (+ sv (* (ht-fl enemy-dist es 0.0)
                    (exact->inexact (max 75 (enemy-combat-unit-value es)))))))) ; physics: >= 75 heavy ground siege anchor value
  (define gspire-bl-aa-covered-ready?
    (and (eq? race 'Zerg)
         (> (count-equivalent-structures rdy 'greater-spire) 0)
         (>= ally-aa-sup-main (* 0.85 enemy-air-sup-main)) ; physics: allied AA supply covers >= 0.85x enemy air supply
         (>= enemy-gnd-siege-val-main 800.0))) ; physics: >= 800 enemy ground siege value warrants Brood Lord morphs
  ;; W47-OPEN-2b + W48-OPEN-3: Continuous supply-proportional Terran Viking parity (ZERO hardcoded integer caps!)
  (define-values (terran-vik-threat-sup-main tv-air-csup-main _tv-col-sup ally-viking-sup-main _tv-nonvik-aa
                  terran-aa-parity-ratio-main viking-target-sup-cap-main)
    (if (eq? race 'Terran)
        (compute-terran-aa-parity-metrics
         enemy-dist units rdy
         #:extra-air-sup (if (or suspect-corner-float? flying-enemy-bldg?)
                             (max 8.0 (/ eff-vis-air-val-for-sup 112.5)) ; physics: >= 8.0 supply mobile air hunters for lifted structures
                             0.0)
         #:ignore-ground-aa? (or suspect-corner-float? flying-enemy-bldg?))
        (values 0.0 0.0 0.0 0.0 0.0 0.0 0.0)))
  (define terran-aa-parity-target-main
    (if terran-heavy-cap-air-main?
        (+ 1.25 (* 0.55 (clamp-fl (/ (- enemy-cap-air-sup-main 8.0) 16.0) 0.0 1.0))) ; physics: W57-P0-1 scales AA parity target smoothly from 1.39x to 1.80x vs heavy capital air
        1.25)) ; physics: 1.25x baseline proportional AA parity target
  (define terran-cap-air-vik-parity-sup-main
    (+ (* 1.35 enemy-cap-air-sup-main) ; physics: W62-P0-2B 1.35x capital-air live Viking parity bound (#5188648)
       (* 0.50 (* 2.0 (ht-fl enemy-dist 'phoenix 0.0))) ; physics: 0.50x Phoenix escort Viking parity allowance
       (* 1.25 _tv-col-sup))) ; physics: 1.25x Colossus air-targetable allowance
  (define terran-cap-air-vik-parity-met-main?
    (and (eq? race 'Terran)
         terran-heavy-cap-air-main?
         (<= (- tv-air-csup-main enemy-cap-air-sup-main (* 2.0 (ht-fl enemy-dist 'phoenix 0.0))) 4.0) ; physics: no separate large non-capital air fleet
         (>= ally-viking-sup-main terran-cap-air-vik-parity-sup-main)))
  (define terran-aa-parity-met?
    (and (eq? race 'Terran)
         (>= terran-aa-parity-ratio-main terran-aa-parity-target-main) ; physics: proportional allied AA parity vs enemy air-combat + Colossus supply
         (not (and (or suspect-corner-float? flying-enemy-bldg?) (< ally-flyer-aa-sup 8.0)))))
  (define ally-thor-sup-main
    (if (eq? race 'Terran)
        (* 6.0 (exact->inexact (count-equivalent-units units 'thor))) ; sc2-constant: 6.0 supply per Thor
        0.0))
  (define thor-needs-open-fac-tl?
    (and terran-heavy-cap-air-main?
         (not (memq 'thor suppressed-units))
         (not (and (eq? enemy-race 'Terran)
                   (<= (resource-ledger-avail-supply ledger) 6) ; sc2-constant: final 6-supply 194/200 Battlecruiser slot in TvT
                   (> (count-equivalent-structures rdy 'fusion-core) 0)
                   (> (ledger-open-slot-count ledger 'starport-techlab) 0)
                   (>= (ht-fl comp-mix 'battlecruiser 0.0) 0.08))) ; physics: yield final 194/200 6-supply TvT BC slot when FusionCore+StarportTechLab ready
         (tech-prereqs-ready? 'thor rdy units r-upgs)
         (> (ledger-open-slot-count ledger 'factory-techlab) 0)
         (< ally-thor-sup-main thor-target-sup-main))) ; physics: W57-P0-1 open FactoryTechLab + Armory keeps 11t HIP Thors building nonstop vs heavy capital air
  (define enemy-tank-cnt-main
    (+ (ht-fl enemy-dist 'siege-tank 0.0) (ht-fl enemy-dist 'siege-tank-sieged 0.0)))
  (define terran-tvt-air-ctrl-deficit?
    (and (eq? race 'Terran)
         (not terran-aa-parity-met?)
         (< confirmed-bc-cnt-main 4.0) ; physics: >= 4 mass Battlecruisers balances Thor HIP + Viking rather than pure Viking override
         (>= terran-vik-threat-sup-main 6.0) ; physics: >= 6.0 real enemy air-control supply
         (< ally-viking-sup-main (- viking-target-sup-cap-main 1.5))
         (or (>= enemy-tank-cnt-main 2.0) ; physics: >= 2 Siege Tanks requires air-superiority Viking vision
             (>= tv-air-csup-main 10.0)))) ; physics: >= 10.0 enemy air-combat supply demands active Viking parity
  ;; W47-OPEN-4a: Continuous Protoss Sentry support-to-DPS supply ceiling
  (define ally-non-caster-combat-sup-main
    (for/fold ([s 0.0]) ([au (in-list (solver-candidate-unit-syms race))]
                         #:when (not (hash-ref PURE-SUPPORT-OR-CASTER-SYMS au #f)))
      (define-values (_am _ag asup)
        (unit-cumulative-cost-supply (if (eq? au 'viking-fighter) 'viking au)))
      (+ s (* (max 0.5 asup) (exact->inexact (count-equivalent-units units au))))))
  (define defend-rush-main? (memq posture '(defend-rush defend-worker-rush)))
  (define sentry-target-ratio-main
    (if defend-rush-main?
        (* 0.08 (clamp-fl (/ ally-non-caster-combat-sup-main 24.0) 0.15 1.0)) ; physics: stricter Sentry support ratio under defend-rush
        0.13)) ; physics: ~12-15% Sentry support-to-DPS supply proportion
  (define sentry-target-sup-main
    (* sentry-target-ratio-main (max 4.0 ally-non-caster-combat-sup-main)))
  (define ally-robo-splash-sup-main
    (+ (* 6.0 (exact->inexact (count-equivalent-units units 'colossus))) ; sc2-constant: 6.0 supply per Colossus
       (* 3.0 (exact->inexact (count-equivalent-units units 'disruptor))))) ; sc2-constant: 3.0 supply per Disruptor
  (define ally-immortal-sup-main
    (* 4.0 (exact->inexact (count-equivalent-units units 'immortal)))) ; sc2-constant: 4.0 supply per Immortal
  (define pvp-robo-splash-frontline-ready?
    (>= ally-immortal-sup-main (* 0.14 (max 24.0 s-army-target)))) ; physics: >= 14% Immortal frontline supply before Robo splash preempts Immortal slots
  ;; W47-OPEN-4c + W54-P0-2 (#5185655): Continuous Protoss Oracle diminishing supply target vs enemy ground AA & PvP Stalkers
  (define enemy-gnd-aa-val-main
    (for/fold ([v 0.0]) ([(e cnt) (in-hash enemy-dist)])
      (if (memq e '(stalker marine hydralisk queen archon ghost cyclone thor))
          (+ v (* cnt (exact->inexact (max 25 (enemy-combat-unit-value e)))))
          v)))
  (define enemy-gnd-aa-share-main (/ enemy-gnd-aa-val-main (max 1.0 enemy-tot-val)))
  (define enemy-stalker-share-main
    (/ (* 175.0 (ht-fl enemy-dist 'stalker 0.0)) (max 1.0 enemy-tot-val))) ; sc2-constant: 175 resource value per Stalker
  (define live-oracles-main (count-equivalent-units units 'oracle))
  (define prod-oracles-main
    (max live-oracles-main (ht-int (macro-step-input-produced-unit-counts input) 'oracle 0)))
  (define lost-oracles-main (max 0 (- prod-oracles-main live-oracles-main)))
  (define pvp-stalker-oracle-pen-main
    (if (and (eq? race 'Protoss)
             (eq? enemy-race 'Protoss)
             (>= enemy-stalker-share-main 0.30)) ; physics: >= 30% PvP Stalker share punishes excess Oracles past 1st
        (+ (* 3.5 enemy-stalker-share-main (exact->inexact (+ live-oracles-main lost-oracles-main)))
           (* 2.5 (exact->inexact lost-oracles-main))) ; physics: steep PvP Stalker penalty curbs 3..6 Oracle bleed
        0.0))
  (define oracle-target-sup-main
    (if (and (= live-oracles-main 0)
             (= lost-oracles-main 0)
             (< enemy-gnd-aa-val-main 1000.0)) ; physics: < 1000 ground AA value keeps 1st opening/revelation Oracle viable
        3.0 ; sc2-constant: 3.0 supply for 1st opening/revelation Oracle
        (* 3.0 (/ 1.0 (+ 1.0
                         (* 2.5 enemy-gnd-aa-share-main)
                         (* 1.5 (exact->inexact lost-oracles-main) enemy-gnd-aa-share-main)
                         pvp-stalker-oracle-pen-main))))) ; physics: smooth diminishing Oracle supply vs ranged ground AA & PvP Stalkers
  ;; W58-P0-3B (#5185283): Ready Greater Spire vs >= 8 Siege Tanks or heavy immobile mech/static fort
  ;; immediately promotes Brood Lord morphs (corruptor -> brood-lord) to T1-core with short gas reservation!
  (define gspire-heavy-tank-fort-target-active?
    (and (eq? race 'Zerg)
         (> (count-equivalent-structures rdy 'greater-spire) 0)
         (or (>= e-tank-cnt-pre 8.0) ; physics: >= 8 Siege Tanks demand immediate Brood Lord morphs on ready Greater Spire (#5185283)
             (>= enemy-static-fort-pre 6) ; physics: >= 6 static fortifications demand Brood Lord siegebreakers
             (>= enemy-gnd-siege-val-main 2000.0)))) ; physics: >= 2000 heavy immobile mech/siege anchor value
  (define bl-core-target-cnt
    (if (or zvt-heavy-tank-hive-escalation? gspire-heavy-tank-fort-target-active?)
        (min 8 (max 6 (inexact->exact (round (+ 6.0 (* 0.35 (max 0.0 (- e-tank-cnt-pre 6.0)))))))) ; physics: W55-P0-1C + W58-P0-3B 6..8 Brood Lords vs >= 6-8 Tanks / heavy fort
        4)) ; physics: default 4-Brood Lord siegebreaker core
  (define gspire-heavy-tank-bl-morph-prio?
    (and gspire-heavy-tank-fort-target-active?
         (< (count-equivalent-units units 'brood-lord) bl-core-target-cnt)
         (> (count-equivalent-units units 'corruptor) 0) ; physics: >= 1 live Corruptor ready to morph into Brood Lord
         (> (ledger-open-slot-count ledger 'corruptor) 0)))
  (define viper-anchor-target-cnt
    (if zvt-heavy-tank-hive-escalation?
        (min 4 (max 3 (inexact->exact (round (+ 3.0 (* 0.25 (- e-tank-cnt-pre 6.0))))))) ; physics: W55-P0-1C 3..4 Vipers (~9-12 supply) vs >= 6 Siege Tanks past 9:00 (#5186613)
        2)) ; physics: default 2-Viper Abduct / Blinding Cloud core
  (define pending-bl-parents
    (if (and (eq? race 'Zerg)
             (or (> (count-equivalent-structures eff-tot-step6 'greater-spire) 0)
                 zvt-heavy-tank-hive-escalation?
                 (> (ht-fl comp-mix 'brood-lord 0.0) 0.04)))
        (let* ([bl-tgt (inexact->exact
                        (ceiling (/ (* (ht-fl comp-mix 'brood-lord 0.0) s-army-target) 4.0)))] ; physics: 4.0 supply per Brood Lord
               [bl-def (max 0 (- (max bl-core-target-cnt bl-tgt) (count-equivalent-units units 'brood-lord)))])
          (min (if zvt-heavy-tank-hive-escalation? 8 6) bl-def)) ; physics: stage <= 8 Corruptor morph parents under ZvT heavy-Tank escalation (<= 6 default)
        0))
  ;; W48-OPEN-2 + W54-P1-5 + W55-P0-1C: Continuous supply-proportional Corruptor demand + ZvP 1.5x Colossus/Capital-Air AA floor!
  (define corruptor-threat-sup-main
    (cond
      [zvz-muta-flock-main?
       enemy-air-sup-main] ; physics: W54-P1-5 >= 4 ZvZ Mutalisks fast-tracks Corruptors on ready Spire
      [zvp-corruptor-floor-active?
       (max enemy-air-sup-main zvp-cap-col-sup-pre)] ; physics: W55-P0-1C >= 3 Colossus/Tempest/VoidRay/Carrier drives 1.5x Corruptor AA floor (#5185745)
      [(and zerg-low-share-air-harass-main?
            (< (ht-fl enemy-dist 'colossus 0.0) 3.0)) ; physics: < 25% harass air + < 3 Colossi covered by Queens/Hydras/Spores
       0.0]
      [else
       enemy-air-sup-main]))
  (define corruptor-max-cnt
    (+ (cond
         [zvp-corruptor-floor-active?
          (inexact->exact (ceiling (/ (max (* 1.25 enemy-air-sup-main) zvp-corruptor-floor-sup) 2.0)))] ; physics: W55-P0-1C 1.50x Corruptor AA supply floor (2.0 sup/Corruptor)
         [(> corruptor-threat-sup-main 0.1)
          (inexact->exact (ceiling (* 1.25 (/ corruptor-threat-sup-main 2.0))))] ; physics: continuous 1.25x proportional Corruptor supply parity
         [else 0])
       pending-bl-parents))
  ;; W52-P1-5 (#5186386/#5186053): Ground-army balance & Corruptor/Viper gas-escrow legality.
  ;; Breaks 226..492-tick sav=corruptor / sav=viper gas-escrow locks when tech/Larva/gas are not near-ready
  ;; or when Zerg ground army is heavily outnumbered (< 0.70x) with low enemy air share (< 0.35).
  (define enemy-gnd-val-main
    (max 0.0 (- enemy-tot-val enemy-air-val)))
  (define ally-gnd-val-main
    (for/fold ([gv 0.0]) ([au (in-list (solver-candidate-unit-syms race))])
      (if (not (or (unit-stat-bool au 'flying?) (sc2-unit-is-flying-sym? au)))
          (let* ([cnt-au (count-equivalent-units units au)]
                 [eff-cnt-au (if (eq? au 'queen) (max 0 (- cnt-au r-bases)) cnt-au)]) ; physics: subtract stationary 1 inject Queen/base
            (+ gv (* (exact->inexact eff-cnt-au)
                     (exact->inexact (max 25 (sc2-combat-unit-resource-value au))))))
          gv)))
  (define zerg-gnd-outnumbered?
    (and (eq? race 'Zerg)
         (>= enemy-gnd-val-main 600.0) ; physics: >= 600 confirmed enemy ground army value
         (< ally-gnd-val-main (* 0.70 enemy-gnd-val-main)))) ; physics: < 0.70x allied-to-enemy ground value
  (define zerg-ground-outnumbered-low-air?
    (and zerg-gnd-outnumbered?
         (< air-share 0.35) ; physics: < 35% enemy air share means ground army is the lethal threat
         (not cap-air-now?))) ; physics: keep capital-air (Carrier/Tempest/BC) emergency response active
  (define zerg-aa-covered?
    (and (eq? race 'Zerg)
         (> enemy-air-sup-main 0.0)
         (>= ally-aa-sup-main (* 0.90 enemy-air-sup-main)))) ; physics: allied Hydra/Queen/Corruptor AA covers >= 0.90x enemy air supply
  (define (corruptor-escrow-legal? #:for-bl-morph? [for-bl-morph? #f])
    (define spire-rdy?
      (> (+ (count-equivalent-structures rdy 'spire)
            (count-equivalent-structures rdy 'greater-spire))
         0))
    (define larva-open? (> (ledger-open-slot-count ledger 'larva) 0))
    (define gas-near-ready? (>= (resource-ledger-avail-gas ledger) 75)) ; physics: >= 75G (>= 75% of 100G Corruptor) prevents 200+ tick low-gas lock
    (define air-threat-genuine?
      (or for-bl-morph?
          zvz-muta-flock-main? ; physics: W54-P1-5 >= 4 ZvZ Mutalisks fast-tracks Corruptor escrow when Spire ready
          zvp-corruptor-floor-active? ; physics: W55-P0-1C >= 3 Colossus/Tempest/VoidRay/Carrier enables Corruptor escrow when Spire+Larva+>=75G ready
          (and (not zerg-low-share-air-harass-main?)
               (or cap-air-now?
                   suspect-corner-float?
                   flying-enemy-bldg?
                   (>= enemy-air-sup-main 12.0))))) ; physics: >= 12.0 enemy air-combat supply or capital air
    (define blocked-by-ground-crisis?
      (and (not for-bl-morph?)
           (< (ht-fl enemy-dist 'colossus 0.0) 3.0) ; physics: W55-P0-1C >= 3 Colossi melt Zerg ground (0 air share) so Corruptor AA is the ground-survival counter
           (or zerg-ground-outnumbered-low-air?
               (and zerg-gnd-outnumbered?
                    zerg-aa-covered?)))) ; physics: never lock Corruptor escrow while ground < 0.70x and air < 35% or AA-covered
    (and (eq? race 'Zerg)
         spire-rdy?
         larva-open?
         gas-near-ready?
         air-threat-genuine?
         (not blocked-by-ground-crisis?)
         (< (count-equivalent-units units 'corruptor) corruptor-max-cnt)))
  (define (viper-escrow-legal?)
    (and (eq? race 'Zerg)
         (> (count-equivalent-structures rdy 'hive) 0) ; physics: ready Hive required before Viper escrow
         (> (ledger-open-slot-count ledger 'larva) 0) ; physics: open Larva required before Viper escrow
         (>= (resource-ledger-avail-gas ledger) 150) ; physics: >= 150G (>= 75% of 200G Viper) breaks 71..172-tick low-gas sav=viper lock
         (or (not zerg-ground-outnumbered-low-air?)
             (>= enemy-tank-cnt-main 4.0)) ; physics: never starve < 0.70x ground army vs non-Tank comp for Viper escrow
         (< (count-equivalent-units units 'viper) 4))) ; physics: match energy-caster saturation cap
  (define hive-ultra-anchor-ready?
    (and (eq? race 'Zerg)
         (> (count-equivalent-structures rdy 'hive) 0)
         (> (count-equivalent-structures rdy 'ultralisk-cavern) 0)
         (>= (ht-fl comp-mix 'ultralisk 0.0) 0.08) ; governor-param: >= 0.08 Ultralisk Hive anchor share
         (< (count-equivalent-units units 'ultralisk) 2))) ; physics: first 2 Ultralisks break T1/T2 ground deadlock
  (define hive-viper-anchor-ready?
    (and (eq? race 'Zerg)
         (> (count-equivalent-structures rdy 'hive) 0)
         (> (count-equivalent-structures rdy 'infestation-pit) 0)
         (>= (ht-fl comp-mix 'viper 0.0) 0.06) ; governor-param: >= 0.06 Viper Hive caster anchor share
         (< (count-equivalent-units units 'viper) viper-anchor-target-cnt))) ; physics: W55-P0-1C 3-4 Vipers vs >= 6 Tanks past 9:00 (2 default)
  (define hive-200g-anchor-active?
    (or (and (not capital-or-heavy-air-active?)
             (or hive-ultra-anchor-ready? hive-viper-anchor-ready?))
        (and zerg-fort-cap-air-endgame-pre? hive-viper-anchor-ready?))) ; physics: Viper Abduct/ParaBomb stays prioritized in Cannon+Tempest endgame
  (define (zerg-gas-rich-min-starved?)
    (and (eq? race 'Zerg)
         (>= (resource-ledger-avail-gas ledger) 400) ; physics: >= 400G Vespene bank ready for gas-dense morphs
         (< (resource-ledger-avail-min ledger) 200) ; physics: < 200M mineral bank cannot fund 300M Ultralisk
         (< (resource-ledger-m-rate-sec ledger) 8.0))) ; physics: < 8.0 M/s depressed mineral rate on depleted bases
  (define (zerg-gas-dense-morph-ready-sym)
    (cond
      [(and (tech-prereqs-ready? 'brood-lord rdy units r-upgs)
            (> (ledger-open-slot-count ledger 'corruptor) 0))
       'brood-lord]
      [(and hive-viper-anchor-ready?
            (> (ledger-open-slot-count ledger 'larva) 0))
       'viper]
      [(and (tech-prereqs-ready? 'lurker rdy units r-upgs)
            (> (ledger-open-slot-count ledger 'hydralisk) 0))
       'lurker]
      [(and (tech-prereqs-ready? 'ravager rdy units r-upgs)
            (> (ledger-open-slot-count ledger 'roach) 0))
       'ravager]
      [else #f]))

  ;; W53-P0-3 (#5186374): Continuous Zerg Queen Supply/Base Proportionality (ZERO arbitrary integer caps!).
  ;; Smoothly bounds Zerg Queens by active_bases + creep_assist_factor + early_air_harass_share
  ;; (naturally ~1.5-2.0 Queens/active-base, ~8-12 across 5-7 bases, NEVER 42 Queens!).
  (define zerg-queen-target-cnt-main
    (if (eq? race 'Zerg)
        (let* ([active-bases-q
                (min (exact->inexact r-bases)
                     (max 1.0 (/ (exact->inexact (max workers 14)) 14.0)))] ; physics: active Hatchery equivalents scaled by worker fleet
               [tank-damp-q
                (if (and (>= e-tank-cnt-main 4.0) (< air-share 0.35))
                    0.50 ; physics: 13t Sieged Tanks shred off-creep Queens -> trim excess creep/transfuse Queens
                    1.0)]
               [creep-assist-q
                (* tank-damp-q
                   (/ (* 0.85 active-bases-q) (+ 1.0 (* 0.12 active-bases-q))))] ; physics: diminishing creep-spread/transfuse Queen assist
               [z-gas-aa-rdy-q?
                (> (+ (count-equivalent-structures rdy 'spire)
                      (count-equivalent-structures rdy 'greater-spire)
                      (count-equivalent-structures rdy 'hydralisk-den))
                   0)]
               [air-harass-share-q
                (* (if z-gas-aa-rdy-q? 1.50 3.00) ; physics: mobile Hydra/Spire AA cuts extra AA Queen demand in half
                   (max (clamp-fl (/ obs-air-harass-val 450.0) 0.0 1.0) ; physics: continuous air-harass value ramp
                        (if (or confirmed-air-harass? confirmed-bc-static-aa?)
                            0.75 ; physics: confirmed air harass/BC adds defensive AA Queens
                            (if req-aa? 0.40 0.0))))])
          (max 1 (inexact->exact (round (+ active-bases-q creep-assist-q air-harass-share-q)))))
        0))

  (define deficit-ranked
    (sort
     (for/list ([(u w) (in-hash comp-mix)]
                #:when (and (> w 0.02)
                            (not (memq u suppressed-units))
                            (unit-or-morph-parent-ready? u)))
       (define canon-u (if (eq? u 'viking-fighter) 'viking u))
       (define-values (_cm _cg u-sup) (unit-cumulative-cost-supply canon-u))
       (define eff-sup (max 0.5 u-sup))
       (define have-cnt (count-equivalent-units units u))
       (define have-sup (* eff-sup (exact->inexact have-cnt)))
       (define raw-def0 (- (* w s-army-target) have-sup))
       (define raw-def
         (cond
           [(eq? u 'queen)
            (min raw-def0 (- (* 2.0 (exact->inexact zerg-queen-target-cnt-main)) have-sup))] ; physics: W53-P0-3 continuous active-base+creep+air Queen cap
           [(eq? u 'corruptor)
            (let ([cap-def (- (* 2.0 (exact->inexact corruptor-max-cnt)) have-sup)])
              (if zvp-corruptor-floor-active?
                  (max raw-def0 (min cap-def (- zvp-corruptor-floor-sup have-sup))) ; physics: W55-P0-1C enforce 1.5x Corruptor AA supply floor deficit
                  (min raw-def0 cap-def)))] ; physics: cap Corruptor deficit to enemy air + BL parents
           [(memq u '(viking viking-fighter))
            (min raw-def0 (- viking-target-sup-cap-main have-sup))] ; physics: continuous supply-proportional Viking deficit cap
           [(eq? u 'sentry)
            (min raw-def0 (- sentry-target-sup-main have-sup))] ; physics: Sentry support supply scales strictly with live allied non-caster DPS supply
           [(eq? u 'oracle)
            (min raw-def0 (- oracle-target-sup-main have-sup))] ; physics: continuous diminishing Oracle supply target vs ground AA
           [(eq? u 'ghost)
            (min raw-def0 (- ghost-target-sup-main have-sup))] ; physics: continuous threat-proportional Ghost supply target
           [(eq? u 'medivac)
            (if bio-stim-need-medivac?
                (- medivac-target-sup-main have-sup) ; physics: W55-P1-4 enforce 0.20 * ally_bio_sup Medivac floor (6-8 Medivacs for 60-80 Bio)
                (min raw-def0 (- medivac-target-sup-main have-sup)))] ; physics: continuous Bio-support Medivac supply target
           [else raw-def0]))
       (define yield-to-first-bc?
         (and (eq? u 'raven)
              (not protoss-anti-bc-heavy?)
              (not (and (eq? enemy-race 'Protoss) (eq? posture 'anti-turtle)))
              (>= have-cnt 2) ; pro-data: after 2 Ravens, let ready Fusion Core start 1st Battlecruiser on TechLab
              (tech-prereqs-ready? 'battlecruiser rdy units r-upgs)
              (>= (ht-fl comp-mix 'battlecruiser 0.0) 0.08) ; governor-param: >= 0.08 BC mix share
              (= (count-equivalent-units units 'battlecruiser) 0)))
       (define open-first-splash-u?
         (or (and (eq? u 'ghost)
                  (or tvp-ghost-emp-due? tvp-ghost-emp-triggered?)
                  (> w (if tvp-ghost-emp-triggered? 0.02 0.10)) ; governor-param: W62-P0-2A active TvP EMP trigger prioritizes first 4 Ghosts even alongside Carrier AA weights
                  (< have-cnt (if tvp-ghost-emp-triggered? 4 3))) ; pro-data: W60-P0-2B first 4 TvP EMP Ghosts (3 default) take BarracksTechLab priority ahead of extra Marauders
             (and pvp-midgame-robo-splash-due?
                  pvp-robo-splash-frontline-ready?
                  (memq u '(colossus disruptor))
                  (> w 0.08) ; governor-param: > 0.08 active PvP Robo splash share
                  (< ally-robo-splash-sup-main (* 0.18 s-army-target))) ; physics: supply-proportional PvP Robo splash floor
             (and (> enemy-clump-gnd-cnt CC-SPLASH-CLUMP-MIN-BODIES)
                  (> w 0.10) ; governor-param: > 0.10 active splash share
                  (or (and (eq? u 'colossus)
                           (or (> enemy-light-clump-cnt CC-SPLASH-CLUMP-MIN-BODIES)
                               (>= enemy-lurker-cnt-main 4.0)) ; physics: >= 4 Lurkers prioritizes Colossus splash anchor
                           (< have-cnt 2))
                      (and (eq? u 'disruptor)
                           (< enemy-lurker-cnt-main 4.0) ; physics: W53-P0-1 do not fast-track fragile Disruptors into >= 4 burrowed Lurkers
                           pvp-robo-splash-frontline-ready?
                           (< ally-robo-splash-sup-main (* 0.14 s-army-target))) ; physics: supply-proportional Disruptor splash floor
                      (and (memq u '(high-templar archon))
                           (< (+ (count-equivalent-units units 'high-templar)
                                 (count-equivalent-units units 'archon))
                              2))
                      (and (eq? u 'lurker) (< have-cnt 2))))))
       (define u-node-dr (lookup-sc2-tech-node u))
       (define u-slot-dr (and u-node-dr (resolve-producer-slot-for-node ledger u)))
       (define u-gas-dr (if u-node-dr (step-cmd-gas-cost u u-node-dr) 0))
       (define idle-gas-tech-queue-u?
         (and (> u-gas-dr 0)
              (> w 0.08) ; governor-param: > 0.08 active tech/Robo/TechLab combat share
              (not (and (eq? u 'oracle)
                        (or (>= live-oracles-main 1)
                            (>= lost-oracles-main 1)
                            (>= enemy-gnd-aa-val-main 1000.0)))) ; physics: never boost excess/re-buy Oracle on idle Stargate vs ground AA
              u-slot-dr
              (memq u-slot-dr '(robotics-facility barracks-techlab factory-techlab starport-techlab stargate))
              (> (ledger-open-slot-count ledger u-slot-dr) 0)
              (or (and (= have-cnt 0)
                       (> raw-def 0.5)
                       (or (not (eq? u-slot-dr 'barracks-techlab))
                           techlab-prio-active-cc?)) ; physics: 0 produced units on ready Robo/TechLab/Stargate gets mineral priority
                  (and (> raw-def 0.5)
                       (>= (resource-ledger-avail-gas ledger)
                           (cond
                             [(and (eq? u-slot-dr 'barracks-techlab) techlab-prio-active-cc?) u-gas-dr]
                             [(memq u CORE-TECH-HEADROOM-UNIT-SYMS) (max 100 u-gas-dr)] ; physics: >=100G feeds core Robo/TechLab/Starport unit
                             [else 150])))))) ; physics: >=150G claims open Stargate/TechLab queue
       (define first-bc-ready-u?
         (and (eq? u 'battlecruiser)
              (not protoss-anti-bc-heavy?)
              (not (and terran-heavy-cap-air-main?
                        (or (>= enemy-tempest-cnt-main 3.0) ; physics: W57-P0-1 >= 3 Tempests outrange/volley BCs; never starve 11t HIP Thors
                            (and (not (eq? enemy-race 'Terran))
                                 (< ally-thor-sup-main (* 0.50 thor-target-sup-main)))))) ; physics: build Thor HIP core before BC vs non-TvT capital air
              (not (and (eq? enemy-race 'Protoss) (eq? posture 'anti-turtle)))
              (>= w 0.08) ; governor-param: >= 0.08 BC mix share
              (tech-prereqs-ready? 'battlecruiser rdy units r-upgs)
              (> (ledger-open-slot-count ledger 'starport-techlab) 0)
              (or (and (= have-cnt 0)
                       (>= (+ (count-equivalent-units units 'viking-fighter)
                              (count-equivalent-units units 'thor))
                           4)) ; physics: >= 4 standing Vikings/Thors unlocked -> start 1st Battlecruiser on ready Fusion Core
                  (and (eq? enemy-race 'Terran)
                       (<= (resource-ledger-avail-supply ledger) 6) ; sc2-constant: final 6-supply 194/200 Battlecruiser slot in TvT
                       (>= raw-def 6.0) ; sc2-constant: >= 6.0 supply BC deficit
                       (>= (resource-ledger-avail-min ledger) 400) ; sc2-constant: 400M Battlecruiser cost
                       (>= (resource-ledger-avail-gas ledger) 300))))) ; sc2-constant: 300G Battlecruiser cost
       (define thor-cap-air-interleave-u?
         (and (eq? u 'thor)
              thor-needs-open-fac-tl?
              (<= ally-thor-sup-main (* 1.25 ally-viking-sup-main)))) ; physics: W57-P0-1 interleave 11t HIP Thors ahead of Viking drain on open FactoryTechLab
       (define early-reaper-core-def-u?
         (and early-mass-reaper-threat?
              (case race
                [(Protoss) (eq? u 'stalker)]
                [(Terran)  (or (memq u '(hellion cyclone marauder))
                               (and (eq? u 'reaper)
                                    (or (> (count-equivalent-structures tot 'factory) 0)
                                        (>= (resource-ledger-avail-gas ledger) 150))))] ; physics: preserve 100G Factory gas before home Reaper
                [(Zerg)    (memq u '(queen zergling roach))]
                [else      #f])))
       (define first-4-bl-u?
         (and (eq? u 'brood-lord)
              (< have-cnt bl-core-target-cnt) ; physics: W55-P0-1C + W58-P0-3B first 6-8 Brood Lords vs >= 6-8 Tanks (4 default) break siege lines ahead of ground filler
              (or gspire-heavy-tank-bl-morph-prio?
                  (>= w 0.12)) ; governor-param: >= 0.12 Brood Lord siegebreaker share (or ready Greater Spire vs >= 8 Tanks)
              (or (> (count-equivalent-structures rdy 'greater-spire) 0)
                  gspire-corruptor-stage-ready?)))
       (define anti-cannon-tank-u?
         (and (eq? u 'siege-tank)
              enemy-cannon-near-home?
              (< have-cnt 3))) ; physics: W58-P0-3C(i) prioritize first 3 Siege Tanks to clear in-base Photon Cannon rush (#5187316)
       (define hive-anchor-u?
         (or (and (eq? u 'ultralisk) hive-ultra-anchor-ready?)
             (and (eq? u 'viper) hive-viper-anchor-ready?)))
       (define first-lurker-morph-ready-u?
         (and (eq? u 'lurker)
              (= have-cnt 0)
              (> w 0.08)
              (> (count-equivalent-structures rdy 'lurker-den) 0)
              (> (count-equivalent-units units 'hydralisk) 0)))
       (define early-tvp-chargelot-def-u?
         (and early-tvp-3gate-chargelot-main?
              (or (and (eq? u 'widow-mine) (< have-cnt 3)) ; physics: W62-P0-2D first 3 Widow Mines vaporize 3-Gate Chargelot waves (#5189896)
                  (memq u '(hellbat marauder))))) ; physics: Hellbat + Concussive Marauder frontline holds Chargelot all-ins
       (define def-sup
         (cond
           [early-reaper-core-def-u?
            (max raw-def (+ 9.0 (* 0.36 s-army-target)))] ; physics: W57-P0-3 prioritize core anti-Reaper defenders ahead of greedy tech/filler
           [early-tvp-chargelot-def-u?
            (max raw-def (+ 9.0 (* 0.36 s-army-target)))] ; physics: W62-P0-2D prioritize WidowMine + Hellbat + Marauder vs < 5:00 3-Gate Chargelots (#5189896)
           [anti-cannon-tank-u?
            (max raw-def (+ 9.0 (* 0.36 s-army-target)))] ; physics: W58-P0-3C(i) prioritize 13t Siege Tanks ahead of Marines vs proxy Photon Cannons
           [thor-cap-air-interleave-u?
            (max raw-def (- thor-target-sup-main ally-thor-sup-main) (+ 7.5 (* 0.33 s-army-target)))] ; physics: W57-P0-1 nonstop 11t HIP Thor production vs capital air
           [yield-to-first-bc?
            (min raw-def 1.5)] ; physics: yield starport-techlab ahead of 6.0-supply 1st Battlecruiser
           [first-bc-ready-u?
            (max raw-def (+ 8.0 (* 0.35 s-army-target)))] ; physics: claim open StarportTechLab for 1st Battlecruiser once Fusion Core completes
           [first-4-bl-u?
            (max raw-def (+ 7.0 (* 0.32 s-army-target)))] ; physics: stage/morph first 4 Brood Lords ahead of ground attrition filler
           [first-lurker-morph-ready-u?
            (max raw-def (+ 6.5 (* 0.30 s-army-target)))] ; physics: morph 1st Lurker on ready Hydralisk before 200G Hive caster batch
           [hive-anchor-u?
            (max raw-def (+ 6.0 (* 0.28 s-army-target)))] ; physics: morph first 2 Ultralisks / 2-4 Vipers ahead of Hydra/Roach gas drain
           [(and zvp-corruptor-floor-active?
                 (eq? u 'corruptor)
                 (< have-sup zvp-corruptor-floor-sup)
                 (corruptor-escrow-legal?))
            (max raw-def (+ 5.5 (* 0.26 s-army-target)))] ; physics: W55-P0-1C prioritize 1.5x Corruptor AA floor when Spire+Larva+>=75G ready
           [(and terran-tvt-air-ctrl-deficit? (memq u '(viking viking-fighter)))
            (max raw-def (min (max 0.0 (- viking-target-sup-cap-main have-sup))
                              (+ 5.0 (* 0.25 s-army-target))))] ; physics: TvT Tank-line air-control Viking parity ahead of excess Medivac/Liberator
           [(and (eq? u 'ghost) open-first-splash-u?)
            (max raw-def (+ 4.5 (* 0.24 s-army-target)))] ; physics: W60-P0-2B EMP Ghosts stay prioritized on BarracksTechLab even alongside Carrier air
           [(and (or capital-or-heavy-air-active? flying-enemy-bldg? suspect-corner-float?)
                 (aa-capable-combat-unit? u)
                 (or imminent-home-danger? (not (eq? u 'queen))))
            (cond
              [(hash-ref PURE-SUPPORT-OR-CASTER-SYMS u #f)
               raw-def] ; physics: 0-DPS support/casters obey continuous diminishing-coverage share without floor inflation
              [(and (eq? u 'corruptor) (>= have-cnt corruptor-max-cnt))
               raw-def] ; physics: saturated Corruptor count yields Larva/supply to BroodLord/ground
              [(and (memq u '(viking viking-fighter))
                    (or terran-aa-parity-met? (>= have-sup viking-target-sup-cap-main)))
               raw-def] ; physics: AA supply parity reached -> Viking yields Starport/supply to Marauder/SiegeTank/Bio
              [else
               (max raw-def (* 3.0 w))])] ; physics: true deficit ranks under-built weapon AA ahead of over-built AA
           [open-first-splash-u?
            (max raw-def (+ 4.5 (* 0.24 s-army-target)))] ; physics: first 2 Colossi / Storm-Archons / Lurkers anchor anti-clump splash
           [(and (eq? u 'siege-tank) (< have-cnt 4) (> w 0.08))
            (max raw-def (+ 4.4 (* 0.23 s-army-target)))] ; physics: first 4 Siege Tanks anchor splash/13t zone ahead of 2nd Medivac / Widow Mine
           [(and bio-stim-need-medivac? (eq? u 'medivac) (< have-sup (* 0.55 medivac-target-sup-main)))
            (max raw-def (+ 4.3 (* 0.225 s-army-target)))] ; physics: < 55% Bio Medivac heal floor claims Starport gas ahead of Tank #5+ drain
           [idle-gas-tech-queue-u?
            (max raw-def (+ 4.2 (* 0.22 s-army-target)))] ; physics: ready open Robo/TechLab/Stargate claims minerals before Marine/Zealot dump
           [(and bio-stim-need-medivac? (eq? u 'medivac))
            (max raw-def (+ 3.5 (* 0.19 s-army-target)))] ; physics: keep Bio Medivac heal floor funded behind core SiegeTank/TechLab anchors & ahead of filler
           [(and (eq? u 'marauder) (not techlab-prio-active-cc?))
            (* 0.20 raw-def)] ; pro-data: peaceful pre-handoff <28w opening preserves gas for Factory/Starport & fast Marine cycle
           [else raw-def]))
       (vector u w eff-sup def-sup))
     (lambda (a b)
       (cond
         [(not (= (vector-ref a 3) (vector-ref b 3)))
          (> (vector-ref a 3) (vector-ref b 3))]
         [(not (= (vector-ref a 1) (vector-ref b 1)))
          (> (vector-ref a 1) (vector-ref b 1))]
         [else
          (symbol<? (vector-ref b 0) (vector-ref a 0))]))))

  ;; Law C: Under `capital-or-heavy-air-active?` or `flying-enemy-bldg?`, guarantee ready racial AA
  ;; counters are ordered strictly ahead of ground-only units, ranking Armored-air counters
  ;; (`corruptor`, `viking-fighter`, `thor`, `tempest`/`void-ray`) ahead of Light-only `'phoenix`!
  (define enemy-armored-air-val
    (for/fold ([v 0.0]) ([s (in-list '(battlecruiser tempest carrier void-ray brood-lord viking viking-fighter corruptor liberator liberator-ag))])
      (+ v (* (ht-fl enemy-dist s 0.0) (exact->inexact (max 100 (enemy-combat-unit-value s)))))))
  (define enemy-light-air-val
    (for/fold ([v 0.0]) ([s (in-list '(mutalisk phoenix banshee oracle))])
      (+ v (* (ht-fl enemy-dist s 0.0) (exact->inexact (max 100 (enemy-combat-unit-value s)))))))
  (define prefer-armored-aa?
    (or capital-air-tech-or-units?
        (macro-engine-state-cap-air-latched? st)
        (>= enemy-armored-air-val enemy-light-air-val)))
  (define heavy-armored-capital-air?
    (>= enemy-armored-air-val 600.0)) ; physics: >= 600 Armored/Capital air value (Tempests/Carriers/BCs/BLs)
  (define ready-gas-aa?
    (ormap (lambda (gu)
             (and (not (memq gu suppressed-units))
                  (tech-prereqs-ready? gu rdy units r-upgs)))
           (if heavy-armored-capital-air?
               (case race
                 [(Zerg)    '(corruptor)]
                 [(Protoss) (if (or pvt-cvw-mech-main? pvp-zero-void-ray-main?)
                                '(tempest carrier) ; physics: W59-P0-2D suppressed VoidRay does not satisfy armored anti-BC AA -> chains FleetBeacon for Tempest (#5185284)
                                '(tempest void-ray carrier))]
                 [else      '(viking-fighter thor battlecruiser)])
               (case race
                 [(Zerg)    '(corruptor hydralisk mutalisk)]
                 [(Protoss) (if (or pvt-cvw-mech-main? pvp-zero-void-ray-main?)
                                '(stalker phoenix tempest carrier) ; physics: W59-P0-2D exclude suppressed VoidRay from ready AA check
                                '(stalker phoenix void-ray tempest carrier))]
                 [else      '(viking-fighter thor battlecruiser cyclone ghost)]))))
  ;; Step 4b Anti-Capital-Air Tech Escrow (`#382` Rank 3.3): when `enemy-armored-air-val >= 800`
  ;; and dedicated anti-capital air (`corruptor` / `void-ray`+`tempest` / `viking-fighter`) is NOT yet ready,
  ;; place a `'T1-core` reservation for `'spire` / `'stargate`->`'fleet-beacon` / `'starport` BEFORE Step 6!
  (when (and heavy-armored-capital-air?
             (not zerg-low-share-air-harass-main?) ; physics: < 25% harass air + >= 70% ground does not escrow Spire
             (not ready-gas-aa?)
             (>= r-bases 2)) ; pro-data: >= 2 bases funds Spire/Stargate/Starport anti-capital tech
    (case race
      [(Zerg)
       (try-promote-tech! 'lair 'T1-core 'anti-capital-air-escrow)
       (try-promote-tech! 'spire 'T1-core 'anti-capital-air-escrow)]
      [(Protoss)
       (try-promote-tech! 'cybernetics-core 'T1-core 'anti-capital-air-escrow)
       (try-promote-tech! 'stargate 'T1-core 'anti-capital-air-escrow)
       (when (and (> (count-equivalent-structures rdy 'stargate) 0)
                  (or (>= r-bases 3) (>= workers 40))) ; pro-data: >= 3b or >= 40w chains FleetBeacon for Tempest
         (try-promote-tech! 'fleet-beacon 'T1-core 'anti-capital-air-escrow))]
      [(Terran)
       (try-promote-tech! 'factory 'T1-core 'anti-capital-air-escrow)
       (try-promote-tech! 'starport 'T1-core 'anti-capital-air-escrow)]))
  (define emergency-aa-order
    (if (and suspect-corner-float? (< ally-flyer-aa-sup 8.0)) ; physics: prioritize mobile air hunters until >= 8.0 supply
        (case race
          [(Zerg)    (if anti-muta-sat-main?
                         '(corruptor hydralisk queen)
                         '(corruptor mutalisk hydralisk queen))]
          [(Protoss) (if (or pvt-cvw-mech-main? pvp-zero-void-ray-main?)
                         '(tempest phoenix carrier stalker archon) ; physics: W59-P0-2D do not build suppressed VoidRays even for corner-float sweep
                         '(void-ray phoenix tempest carrier stalker archon))]
          [else      '(viking-fighter liberator battlecruiser thor marine)])
        (case race
          [(Zerg)    (cond
                       [anti-muta-sat-main?
                        (if (or imminent-home-danger? (not ready-gas-aa?))
                            '(corruptor hydralisk queen)
                            '(corruptor hydralisk))]
                       [(or imminent-home-danger? (not ready-gas-aa?))
                        '(corruptor hydralisk mutalisk queen)]
                       [else
                        '(corruptor hydralisk mutalisk)])]
          [(Protoss) (cond
                       [pvp-zero-void-ray-main?
                        '(tempest stalker archon carrier)] ; physics: W58-P0-3C(iii) zero Void Rays in PvP vs >= 4 Tempests or >= 12 Stalkers (#5185752)
                       [pvt-cvw-mech-main?
                        (if (>= confirmed-bc-cnt-main 1.0)
                            '(tempest stalker archon high-templar carrier) ; physics: W59-P0-2D anti-BC vs Thor/Viking/CVW Mech routes Stargate strictly to Tempest (#5185284)
                            '(stalker archon tempest carrier))] ; physics: W57-P1-4 zero Void Rays vs Cyclone+Viking+WidowMine Mech (#5185275)
                       [(>= confirmed-bc-cnt-main 1.0)
                        '(void-ray tempest stalker carrier archon)] ; physics: pure early Battlecruiser prioritizes VoidRay+Tempest+BlinkStalker
                       [prefer-armored-aa?
                        (if (<= enemy-light-air-val (* 0.25 (max 1.0 enemy-armored-air-val))) ; physics: omit Light-only Phoenix vs pure Armored air
                            '(tempest void-ray stalker archon carrier)
                            '(tempest void-ray stalker archon carrier phoenix))]
                       [else
                        '(phoenix void-ray tempest stalker archon carrier)])]
          [else      (cond
                       [(and (eq? enemy-race 'Terran)
                             (<= (resource-ledger-avail-supply ledger) 6) ; sc2-constant: final 6-supply 194/200 Battlecruiser slot in TvT
                             (> (count-equivalent-structures rdy 'fusion-core) 0)
                             (> (ledger-open-slot-count ledger 'starport-techlab) 0)
                             (>= (ht-fl comp-mix 'battlecruiser 0.0) 0.08)
                             (>= (resource-ledger-avail-min ledger) 400) ; sc2-constant: 400M Battlecruiser cost
                             (>= (resource-ledger-avail-gas ledger) 300)) ; sc2-constant: 300G Battlecruiser cost
                        '(battlecruiser viking-fighter thor raven marine)]
                       [(and thor-needs-open-fac-tl? (<= ally-thor-sup-main (* 1.25 ally-viking-sup-main)))
                        '(thor viking-fighter raven marine battlecruiser)] ; physics: W57-P0-1 keep 11t HIP Thors interleaved ahead of Viking drain on open FactoryTechLab
                       [prefer-armored-aa?
                        '(viking-fighter thor battlecruiser raven marine)]
                       [else
                        '(viking-fighter thor marine cyclone raven battlecruiser)])])))
  (define interleave-medivac-ahead-of-vikings?
    (and bio-stim-need-medivac?
         (not (and suspect-corner-float? (< ally-flyer-aa-sup 8.0)))
         (not (and terran-tvt-air-ctrl-deficit?
                   (>= (count-equivalent-units units 'medivac) 2) ; physics: minimum 2 Medivacs
                   (>= ally-medivac-sup-main (* 0.50 medivac-target-sup-main)) ; physics: W55-P1-4 keep >= 50% Bio Medivac floor even during TvT air-control war
                   (< (count-equivalent-units units 'viking-fighter)
                      (max 4 (* 2 (count-equivalent-units units 'medivac)))))) ; pro-data: once Vikings >= 2x Medivacs, interleave Bio Medivacs back to 0.20x Bio floor
         (or (< ally-medivac-sup-main (* 0.70 medivac-target-sup-main)) ; physics: severely under-healed Bio (< 70% Medivac heal parity) interleaves on open Starports
             (>= (count-equivalent-units units 'viking-fighter)
                 (max 2 (* 2 (count-equivalent-units units 'medivac))))))) ; pro-data: once Vikings >= max(2, 2*Medivacs), fill Bio Medivac floor
  ;; W52-P0-1 (#5186383): Keep Medivac heal floor present in deficit-ranked when >= 10 Bio supply is under-healed
  ;; even if comp-mix temporarily pruned Medivac weight below 0.02, sorted behind core SiegeTank/TechLab anchors!
  (define deficit-ranked-with-med0
    (if (and bio-stim-need-medivac?
             (< air-share 0.65) ; physics: ground/mixed Bio engagement utilizes Medivac healing
             (not (memq 'medivac suppressed-units))
             (tech-prereqs-ready? 'medivac rdy units r-upgs)
             (not (ormap (lambda (v) (eq? (vector-ref v 0) 'medivac)) deficit-ranked)))
        (let ([med-vec (vector 'medivac 0.12 2.0
                               (max (- medivac-target-sup-main ally-medivac-sup-main)
                                    (+ 3.5 (* 0.19 s-army-target))))])
          (sort (cons med-vec deficit-ranked)
                (lambda (a b)
                  (cond
                    [(not (= (vector-ref a 3) (vector-ref b 3)))
                     (> (vector-ref a 3) (vector-ref b 3))]
                    [(not (= (vector-ref a 1) (vector-ref b 1)))
                     (> (vector-ref a 1) (vector-ref b 1))]
                    [else
                     (symbol<? (vector-ref b 0) (vector-ref a 0))]))))
        deficit-ranked))
  ;; W58-P0-3B (#5185283): Ensure Brood Lord morph candidate is present & ranked first when Greater Spire
  ;; + >= 1 live Corruptor are ready vs >= 8 Siege Tanks or heavy immobile mech/static fort!
  (define deficit-ranked-with-med
    (if (and gspire-heavy-tank-bl-morph-prio?
             (not (memq 'brood-lord suppressed-units))
             (tech-prereqs-ready? 'brood-lord rdy units r-upgs))
        (let* ([bl-def-s (max (* 4.0 (exact->inexact (- bl-core-target-cnt (count-equivalent-units units 'brood-lord))))
                              (+ 8.0 (* 0.35 s-army-target)))] ; sc2-constant: 4.0 supply per Brood Lord
               [bl-vec (or (findf (lambda (v) (eq? (vector-ref v 0) 'brood-lord)) deficit-ranked-with-med0)
                           (vector 'brood-lord 0.25 4.0 bl-def-s))])
          (cons bl-vec (filter (lambda (v) (not (eq? (vector-ref v 0) 'brood-lord))) deficit-ranked-with-med0)))
        deficit-ranked-with-med0))
  ;; W62-P0-2A (#5188648/#5188744): Once GhostAcademy is ready in TvP and EMP trigger is active,
  ;; hoist the first 4 EMP Ghosts strictly ahead of Vikings/Marauders when >= 125G & open BarracksTechLab exist!
  (define tvp-ghost-emp-ready-slot-prio?
    (and (eq? race 'Terran)
         tvp-ghost-emp-triggered?
         (> (count-equivalent-structures rdy 'ghost-academy) 0)
         (> (ledger-open-slot-count ledger 'barracks-techlab) 0)
         (not (memq 'ghost suppressed-units))
         (tech-prereqs-ready? 'ghost rdy units r-upgs)
         (< (count-equivalent-units units 'ghost) 4) ; pro-data: W62-P0-2A first 4 TvP EMP Ghosts take strict T1-core priority ahead of Vikings/Marauders
         (>= (resource-ledger-avail-gas ledger) 125) ; sc2-constant: >= 125G Ghost gas already banked (zero sav=ghost gas-wait deadlock)
         (>= (resource-ledger-avail-supply ledger) 2))) ; sc2-constant: 2 supply per Ghost
  (define candidate-vec-list0
    (cond
      [(or capital-or-heavy-air-active? terran-tvt-air-ctrl-deficit? flying-enemy-bldg? suspect-corner-float?)
       (define drop-light-phoenix?
         (and (eq? race 'Protoss)
              prefer-armored-aa?
              (<= enemy-light-air-val (* 0.25 (max 1.0 enemy-armored-air-val))) ; physics: <= 25% Light air -> use VoidRay/Tempest
              (or (tech-prereqs-ready? 'tempest rdy units r-upgs)
                  (and (not (or pvt-cvw-mech-main? pvp-zero-void-ray-main?))
                       (tech-prereqs-ready? 'void-ray rdy units r-upgs)))))
       (define drop-fragile-muta?
         (and (eq? race 'Zerg)
              (or anti-muta-sat-main?
                  (and heavy-armored-capital-air?
                       (tech-prereqs-ready? 'corruptor rdy units r-upgs))))) ; physics: drop fragile 0-armor Mutalisk vs Phoenix/Marine/Thor/Archon/BCs
       (define existing-aa
         (filter (lambda (v)
                   (and (aa-capable-combat-unit? (vector-ref v 0))
                        (not (and drop-light-phoenix? (eq? (vector-ref v 0) 'phoenix)))
                        (not (and drop-fragile-muta? (eq? (vector-ref v 0) 'mutalisk)))))
                 deficit-ranked-with-med))
       (define extra-aa
         (filter-map
          (lambda (u)
            (and (not (memq u suppressed-units))
                 (not (and (eq? u 'battlecruiser)
                           (or protoss-anti-bc-heavy?
                               (and (eq? enemy-race 'Protoss) (eq? posture 'anti-turtle))))) ; physics: W52-P0-1 never fallback-train BCs vs Protoss HT/Stalker/VoidRay/Tempest
                 (not (and acute-home-siege?
                           (eq? u 'battlecruiser)
                           (< (resource-ledger-avail-gas ledger) 450))) ; physics: skip 64s Battlecruiser fallback under acute home siege
                 (not (ormap (lambda (v) (eq? (vector-ref v 0) u)) existing-aa))
                 (tech-prereqs-ready? u rdy units r-upgs)
                 (let* ([have-cnt (count-equivalent-units units u)]
                        [queen-cap zerg-queen-target-cnt-main] ; physics: W53-P0-3 continuous active-base+creep+air Queen cap
                        [canon-u (if (eq? u 'viking-fighter) 'viking u)]
                        [eff-sup (if (eq? u 'queen)
                                     2.0 ; physics: Queen costs 2 supply
                                     (let-values ([(_m _g us) (unit-cumulative-cost-supply canon-u)])
                                       (max 0.5 us)))]
                        [have-sup (* eff-sup (exact->inexact have-cnt))])
                   (and (or (not (eq? u 'queen)) (< have-cnt queen-cap))
                        (or (not (eq? u 'corruptor)) (< have-cnt corruptor-max-cnt))
                        (or (not (memq u '(viking viking-fighter)))
                            (and (not terran-aa-parity-met?)
                                 (not terran-cap-air-vik-parity-met-main?) ; physics: W62-P0-2B stop flooding Vikings past 1.35x cap-air + 0.50x Phoenix parity
                                 (< have-sup (- viking-target-sup-cap-main 0.5)))) ; physics: continuous supply-ratio parity cap
                        (not (and (eq? u 'mutalisk) anti-muta-sat-main?))
                        (or (not (hash-ref PURE-SUPPORT-OR-CASTER-SYMS u #f)) (= have-cnt 0)) ; physics: 0-DPS support fallback seeds at most 1 when absent from comp-mix
                        (or capital-or-heavy-air-active? (< have-sup 16.0)) ; physics: 16 supply mobile AA hunting squad vs lifted bldgs
                        (let ([def-s (cond
                                       [(eq? u 'queen)
                                        (* 2.0 (exact->inexact (- queen-cap have-cnt)))]
                                       [(eq? u 'corruptor)
                                        (min 8.0 (* 2.0 (exact->inexact (- corruptor-max-cnt have-cnt))))] ; physics: bounded Corruptor AA reinforce block
                                       [(memq u '(viking viking-fighter))
                                        (min 8.0 (max 0.0 (- viking-target-sup-cap-main have-sup)))] ; physics: bounded proportional Viking AA reinforce block
                                       [(hash-ref PURE-SUPPORT-OR-CASTER-SYMS u #f)
                                        eff-sup]
                                       [capital-or-heavy-air-active?
                                        8.0] ; physics: >= 8 supply proactive AA reinforce block
                                       [else
                                        (max 4.0 (- 16.0 have-sup))])]) ; physics: 4..16 supply mobile AA target
                          (vector u 0.30 eff-sup def-s))))))
          emergency-aa-order))
       (define all-aa (append existing-aa extra-aa))
       (define ordered-aa
         (cond
           [(and suspect-corner-float? (< ally-flyer-aa-sup 8.0)) ; physics: mobile air hunters first until >= 8.0 supply
            (append (filter (lambda (v) (mobile-air-hunter-unit? (vector-ref v 0))) all-aa)
                    (filter (lambda (v) (not (mobile-air-hunter-unit? (vector-ref v 0)))) all-aa))]
           [(and (eq? race 'Terran)
                 (eq? enemy-race 'Terran)
                 (<= (resource-ledger-avail-supply ledger) 6) ; sc2-constant: final 6-supply 194/200 TvT Battlecruiser slot
                 (> (count-equivalent-structures rdy 'fusion-core) 0)
                 (> (ledger-open-slot-count ledger 'starport-techlab) 0)
                 (>= (resource-ledger-avail-min ledger) 400) ; sc2-constant: 400M Battlecruiser cost
                 (>= (resource-ledger-avail-gas ledger) 300)) ; sc2-constant: 300G Battlecruiser cost
            (append (filter (lambda (v) (eq? (vector-ref v 0) 'battlecruiser)) all-aa)
                    (filter (lambda (v) (not (eq? (vector-ref v 0) 'battlecruiser))) all-aa))]
           [(and thor-needs-open-fac-tl? (<= ally-thor-sup-main (* 1.25 ally-viking-sup-main)))
            (append (filter (lambda (v) (eq? (vector-ref v 0) 'thor)) all-aa)
                    (filter (lambda (v) (not (eq? (vector-ref v 0) 'thor))) all-aa))] ; physics: W57-P0-1 keep 11t HIP Thor ahead of Ghost/Viking when Thor comes from extra-aa
           [else all-aa]))
       (define existing-gnd
         (filter (lambda (v) (not (aa-capable-combat-unit? (vector-ref v 0)))) deficit-ranked-with-med))
       (define interleave-bl-ahead-of-aa?
         (and (or gspire-bl-aa-covered-ready? gspire-heavy-tank-bl-morph-prio?) ; physics: W58-P0-3B ready GreaterSpire + Corruptor morphs Brood Lords ahead of Hydra/Corruptor spam
              (> (count-equivalent-units units 'corruptor) 0)
              (< (count-equivalent-units units 'brood-lord) bl-core-target-cnt))) ; physics: W55-P0-1C + W58-P0-3B first 6-8 Brood Lords vs >= 6-8 Tanks
       (define terran-gnd-ahead-of-sat-aa?
         (and terran-aa-parity-met?
              (< air-share 0.45))) ; physics: once AA parity >= 1.25x against ground-majority army, fund Marauder/SiegeTank/Bio first
       (cond
         [gspire-heavy-tank-bl-morph-prio?
          (append (filter (lambda (v) (eq? (vector-ref v 0) 'brood-lord)) existing-gnd)
                  ordered-aa
                  (filter (lambda (v) (not (eq? (vector-ref v 0) 'brood-lord))) existing-gnd))]
         [terran-gnd-ahead-of-sat-aa?
          (append existing-gnd ordered-aa)]
         [zerg-ground-outnumbered-low-air?
          ;; W52-P1-5 (#5186386): When Zerg ground army is < 0.70x enemy ground and air share < 0.35,
          ;; fund Hydralisk/Roach/Ravager/Zergling ahead of Corruptor so open Larvae defend ground!
          (let* ([gnd-core (filter (lambda (v) (memq (vector-ref v 0) '(hydralisk roach ravager zergling)))
                                   deficit-ranked-with-med)]
                 [rest-u (filter (lambda (v) (not (memq (vector-ref v 0) '(hydralisk roach ravager zergling))))
                                 (append ordered-aa existing-gnd))])
            (append gnd-core rest-u))]
         [interleave-medivac-ahead-of-vikings?
          (append (filter (lambda (v) (eq? (vector-ref v 0) 'medivac)) existing-gnd)
                  ordered-aa
                  (filter (lambda (v) (not (eq? (vector-ref v 0) 'medivac))) existing-gnd))]
         [interleave-bl-ahead-of-aa?
          (append (filter (lambda (v) (eq? (vector-ref v 0) 'brood-lord)) existing-gnd)
                  ordered-aa
                  (filter (lambda (v) (not (eq? (vector-ref v 0) 'brood-lord))) existing-gnd))]
         [else
          (append ordered-aa existing-gnd)])]
      [else
       ;; Standard ground `'defend-rush` + Zerg home air/cloak harassment AA Queen defense
       (define zerg-home-aa-queen-target zerg-queen-target-cnt-main) ; physics: W53-P0-3 continuous active-base+creep+air Queen cap
       (define have-q-step6 (count-equivalent-units units 'queen))
       (define prepend-home-aa-queen?
         (and (eq? race 'Zerg)
              (not (memq 'queen suppressed-units))
              (< have-q-step6 zerg-home-aa-queen-target)
              (or confirmed-air-harass?
                  (and (or home-under-attack? imminent-home-danger?)
                       (or req-aa?
                           (and (>= cloak-risk CC-DETECTOR-URGENT-THRESH)
                                active-cloaked-air-pressure?))))
              (tech-prereqs-ready? 'queen rdy units r-upgs)
              (> (ledger-open-slot-count ledger 'townhall-any) 0)
              (>= (resource-ledger-avail-min ledger)
                  (sc2-tech-node-min-cost (lookup-sc2-tech-node 'queen))) ; physics: >= 150M post-escrow avoids preempting Lair/HydraDen
              (not (ormap (lambda (v) (eq? (vector-ref v 0) 'queen)) deficit-ranked-with-med))))
       (define base-gnd-ranked
         (if prepend-home-aa-queen?
             (cons (vector 'queen 0.30 2.0 (* 2.0 (exact->inexact (- zerg-home-aa-queen-target have-q-step6))))
                   deficit-ranked-with-med)
             deficit-ranked-with-med))
       (define fallback-def-sym
         (case race
           [(Zerg)    (if (and (or (>= enemy-pf-cnt-pre 1.0)
                                   (and (eq? enemy-race 'Zerg)
                                        (>= (+ (ht-fl enemy-dist 'roach 0.0)
                                               (ht-fl enemy-dist 'ravager 0.0)
                                               (ht-fl enemy-dist 'hydralisk 0.0))
                                            8.0))) ; physics: W62-P0-2C ZvZ Roach+Hydra or PF routes fallback to Roach instead of feeding Zerglings
                               (tech-prereqs-ready? 'roach rdy units r-upgs))
                          'roach ; physics: Roach/Ravager breaks Planetary Fortress / ZvZ Roach-Hydra instead of feeding Zerglings
                          'zergling)]
           [(Protoss) (if (and anti-marauder-no-charge-cc? (tech-prereqs-ready? 'stalker rdy units r-upgs))
                          'stalker
                          'zealot)]
           [else      'marine]))
       (if (and (memq posture '(defend-rush defend-worker-rush))
                (tech-prereqs-ready? fallback-def-sym rdy units r-upgs)
                (not (ormap (lambda (v) (eq? (vector-ref v 0) fallback-def-sym)) base-gnd-ranked)))
           (append base-gnd-ranked (list (vector fallback-def-sym 0.25 1.0 6.0)))
           base-gnd-ranked)]))
  (define candidate-vec-list
    (if tvp-ghost-emp-ready-slot-prio?
        (let* ([g-def-hoist (max 2.0 (* 2.0 (exact->inexact (- 4 (count-equivalent-units units 'ghost)))))] ; sc2-constant: 2.0 supply per Ghost up to 4 EMP Ghosts
               [g-vec (or (findf (lambda (v) (eq? (vector-ref v 0) 'ghost)) candidate-vec-list0)
                          (vector 'ghost (max 0.12 (ht-fl comp-mix 'ghost 0.0)) 2.0 g-def-hoist))]
               [rest-no-g (filter (lambda (v) (not (eq? (vector-ref v 0) 'ghost))) candidate-vec-list0)]
               [keep-front-aa?
                (or (and capital-or-heavy-air-active?
                         (= (+ (count-equivalent-units units 'viking-fighter)
                               (count-equivalent-units units 'thor))
                            0)) ; physics: keep 1st AA defender ahead if 0 Vikings+Thors vs live capital air
                    (and thor-needs-open-fac-tl?
                         (< ally-thor-sup-main (* 0.50 thor-target-sup-main))
                         (pair? rest-no-g)
                         (eq? (vector-ref (car rest-no-g) 0) 'thor)))]) ; physics: W57-P0-1 keep open-FactoryTechLab Thor #1 ahead vs heavy capital air while hoisting Ghost ahead of Vikings/Marauders
          (if (and keep-front-aa? (pair? rest-no-g))
              (cons (car rest-no-g) (cons g-vec (cdr rest-no-g)))
              (cons g-vec rest-no-g))) ; physics: W62-P0-2A hoist first 4 TvP EMP Ghosts strictly ahead of Vikings/Marauders (#5188648)
        candidate-vec-list0))

  (define pure-or-dom-air?
    (and capital-or-heavy-air-active?
         (or (>= air-share 0.75) ; physics: >= 75% enemy value is flying
             (and (>= fp-vis-air-val 350.0) ; physics: >= 350.0 visible air vs <= 100.0 ground
                  (<= fp-vis-gnd-val 100.0)))))

  ;; Track TechLab slots actively demanded by a TechLab-requiring unit (`siege-tank`, `marauder`,
  ;; `banshee`, `raven`, etc.) without a 2-base/24w disable, storing `(vector min-m min-g any-aa?)`
  ;; so 0-gas filler (`marine`, `hellion`, `viking-fighter`) never hijacks an affordable TechLab slot!
  (define techlab-demanded-slots
    (if (and (eq? race 'Terran)
             techlab-prio-active-cc?
             (or (> (resource-ledger-g-rate-sec ledger) 0.20) ; physics: active Vespene income feeds TechLab unit
                 (>= (resource-ledger-avail-gas ledger) 25)))  ; physics: >= 25G funds Marauder on BarracksTechLab
        (for/fold ([acc (hasheq)]) ([v (in-list candidate-vec-list)])
          (define u (vector-ref v 0))
          (define def-s (vector-ref v 3))
          (define n (lookup-sc2-tech-node u))
          (if (and n
                   (> def-s 0.5)
                   (not (and (eq? u 'battlecruiser)
                             (or protoss-anti-bc-heavy?
                                 (and (eq? enemy-race 'Protoss) (eq? posture 'anti-turtle))
                                 (and (not (macro-engine-state-cap-air-latched? st))
                                      (< (resource-ledger-avail-gas ledger) 225)))))) ; physics: countered/low-gas BC never locks StarportTechLab away from Medivac/Liberator
              (let* ([reqs (sc2-tech-node-prereqs n)]
                     [tl-s (cond
                             [(memq 'factory-techlab reqs)  'factory-techlab]
                             [(memq 'barracks-techlab reqs) 'barracks-techlab]
                             [(memq 'starport-techlab reqs) 'starport-techlab]
                             [else #f])])
                (if tl-s
                    (let ([prev (hash-ref acc tl-s #f)]
                          [um (sc2-tech-node-min-cost n)]
                          [ug (sc2-tech-node-gas-cost n)]
                          [uaa? (aa-capable-combat-unit? u)])
                      (if prev
                          (hash-set acc tl-s (vector (min um (vector-ref prev 0))
                                                     (min ug (vector-ref prev 1))
                                                     (or uaa? (vector-ref prev 2))))
                          (hash-set acc tl-s (vector um ug uaa?))))
                    acc))
              acc))
        (hasheq)))

  (define deferred-gas-res-req #f)
  (define deferred-gas-res-score 0.0)
  (define step6-min-headroom-reserved? #f)
  (define step6-zero-gas-min-floor 0)
  (define bc-demands-starport-tl?
    (and (eq? race 'Terran)
         (not protoss-anti-bc-heavy?)
         (not (and (eq? enemy-race 'Protoss) (eq? posture 'anti-turtle)))
         (or (macro-engine-state-cap-air-latched? st) ; physics: active cap-air latch protects StarportTechLab from Viking hijack
             (>= (resource-ledger-avail-gas ledger) 225)) ; physics: >= 225G near-ready gas avoids locking StarportTechLab from Medivac/Liberator
         (> (count-equivalent-structures rdy 'fusion-core) 0)
         (ormap (lambda (cv)
                  (and (eq? (vector-ref cv 0) 'battlecruiser)
                       (> (vector-ref cv 3) 0.5)))
                candidate-vec-list)))
  (define raven-det-demands-starport-tl?
    (and (eq? race 'Terran)
         (= (count-equivalent-units units 'raven) 0)
         (or (>= cloak-risk 0.50) ; governor-param: >= 0.50 cloak posterior demands Raven #1 on StarportTechLab
             (owm-control-signals-requires-detection? sig)
             (and sum (opponent-world-summary-requires-detection? sum)))
         (ormap (lambda (cv)
                  (and (eq? (vector-ref cv 0) 'raven)
                       (> (vector-ref cv 3) 0.5)))
                candidate-vec-list)))
  ;; W50-P1-4 + W54-P0-4B (#5186369/#5186443/#5186373): Break residual sav=viking-fighter lock (198x in #5186373).
  ;; Viking NEVER locks mineral/gas escrow when Starport slots are full/busy, when gas < 50G (< 65% of 75G),
  ;; when allied AA already meets >= 1.15x enemy air-control parity, when allied Viking supply >= 2.5x threat,
  ;; when floating >= 500M waiting on gas, or when enemy air share is low (< 0.25) and Tanks/Bio are deficit!
  (define ally-tank-bio-sup-main
    (if (eq? race 'Terran)
        (+ (* 3.0 (exact->inexact (count-equivalent-units units 'siege-tank))) ; sc2-constant: 3.0 supply per Siege Tank
           (* 1.0 (exact->inexact (count-equivalent-units units 'marine))) ; sc2-constant: 1.0 supply per Marine
           (* 2.0 (exact->inexact (count-equivalent-units units 'marauder)))) ; sc2-constant: 2.0 supply per Marauder
        0.0))
  (define tank-bio-target-sup-main
    (if (eq? race 'Terran)
        (* (+ (ht-fl comp-mix 'siege-tank 0.0)
              (ht-fl comp-mix 'marine 0.0)
              (ht-fl comp-mix 'marauder 0.0))
           s-army-target)
        0.0))
  (define terran-tanks-bio-severely-deficit?
    (and (eq? race 'Terran)
         (> tank-bio-target-sup-main 8.0) ; physics: meaningful ground Tank/Bio target share
         (< ally-tank-bio-sup-main (* 0.65 tank-bio-target-sup-main)))) ; physics: < 65% Tank/Bio target marks severe ground deficit
  (define (viking-escrow-legal? vslot)
    (define corner-float-hunt?
      (and (or suspect-corner-float? flying-enemy-bldg?)
           (< ally-flyer-aa-sup 8.0))) ; physics: < 8.0 mobile air-hunter supply vs corner float
    (define open-sp-now?
      (and (> (count-equivalent-structures rdy 'starport) 0)
           (> (ledger-open-slot-count ledger vslot) 0))) ; physics: never lock escrow when Starport slots are full/busy
    (define low-air-ground-crisis?
      (and (< air-share 0.25) ; physics: < 25% enemy air share
           (not cap-air-now?)
           (not corner-float-hunt?)
           terran-tanks-bio-severely-deficit?)) ; physics: severe Tank/Bio ground deficit forbids Viking escrow lock
    (define high-bank-gas-wait?
      (and (>= (resource-ledger-avail-min ledger) 500) ; physics: >= 500M mineral bank spends into Barracks/Factory instead of Viking gas lock
           (< (resource-ledger-avail-gas ledger) 75))) ; sc2-constant: 75G Viking gas cost
    (define yield-viking-escrow-to-thor?
      (and thor-needs-open-fac-tl?
           (<= ally-thor-sup-main (* 1.25 ally-viking-sup-main))
           (>= (resource-ledger-avail-gas ledger) 130))) ; physics: W57-P0-1 >= 130G (65% of 200G Thor) stops sav=viking-fighter from starving ready open FactoryTechLab Thor
    (and (eq? race 'Terran)
         open-sp-now?
         (>= (resource-ledger-avail-gas ledger) 50) ; physics: W54-P0-4B >= 50G (>= 65% of 75G Viking) prevents low-gas sav=viking-fighter lock
         (not low-air-ground-crisis?)
         (not high-bank-gas-wait?)
         (not yield-viking-escrow-to-thor?)
         (or corner-float-hunt?
             (and (not terran-aa-parity-met?)
                  (not terran-cap-air-vik-parity-met-main?) ; physics: W62-P0-2B never hold Viking escrow past live 1.35x cap-air + 0.50x Phoenix parity
                  (< terran-aa-parity-ratio-main (max 1.15 (- terran-aa-parity-target-main 0.10))) ; physics: parity release scales smoothly with heavy capital-air target
                  (< ally-viking-sup-main (* 2.5 terran-vik-threat-sup-main)) ; physics: strict <= 2.5x enemy air+Colossus supply bound
                  (< ally-viking-sup-main (- viking-target-sup-cap-main 0.5))))))
  (define ghost-demands-rax-tl?
    (and (eq? race 'Terran)
         (tech-prereqs-ready? 'ghost rdy units r-upgs)
         (ghost-escrow-legal?)
         (ormap (lambda (cv)
                  (and (eq? (vector-ref cv 0) 'ghost)
                       (> (vector-ref cv 3) 0.5)))
                candidate-vec-list)))
  (define (gas-flow-meaningful?)
    (or (>= (resource-ledger-avail-gas ledger) 75) ; physics: >= 75G bank funds gas units
        (>= (resource-ledger-g-rate-sec ledger) 1.2))) ; physics: >= 1.2 G/s meaningful Vespene flow
  (define (gas-starved-mineral-flush?)
    (and (< (resource-ledger-avail-gas ledger) 50) ; physics: < 50G depleted Vespene bank
         (< (resource-ledger-g-rate-sec ledger) 1.2))) ; physics: < 1.2 G/s depleted geyser trickle

  (define (step6-funding-discount cmd-min cmd-gas [u-sym #f])
    (define-values (cur-av-m cur-av-g cur-net-m cur-net-g cur-tau _lm _lg)
      (compute-funding-wait-horizon input #:ledger ledger #:we-plan we-plan))
    (define dt-f
      (funding-wait-sec (exact->inexact cmd-min) (exact->inexact cmd-gas)
                        cur-av-m cur-av-g cur-net-m cur-net-g))
    (define dt-sb
      (if u-sym
          (siege-build-time-penalty-sec input we-plan u-sym rdy tot units r-upgs p-upgs)
          0.0))
    (funding-discount-weight (+ dt-f dt-sb) cur-tau))
  (define psi-storm-75-ready?
    (any-upg-progress>=? '(psi-storm) 0.75)) ; pro-data: >= 75% Storm progress (~20s left) unlocks solo HT warp-in
  ;; W53-P0-3 (#5185512/#5186374/#5186469): Universal High-Gas Tech Unit Escrow Legality Gate.
  ;; Generalizes W51/W52 ghost/battlecruiser/corruptor/viper guards to ALL high-gas tech units
  ;; (thor, lurker, brood-lord, tempest, high-templar): NEVER hold resource escrow unless
  ;; (a) required tech structure + open production slot (or live morph parent) is READY, AND
  ;; (b) avail-gas >= 0.65 * unit_gas_cost (eliminates 46..104-tick gas-starve deadlocks!).
  (define (high-gas-escrow-legal? u-sym u-slot u-node #:cmd-cnt [cmd-cnt 1] #:for-bl-morph? [for-bl-morph? #f])
    (define cmd-gas (* (max 1 cmd-cnt) (if u-node (step-cmd-gas-cost u-sym u-node) 0)))
    (define gas-65-ok?
      (or (<= cmd-gas 0)
          (>= (resource-ledger-avail-gas ledger)
              (inexact->exact (ceiling (* 0.65 (exact->inexact cmd-gas))))))) ; physics: >= 65% of high-gas unit cost in bank prevents 50-100 tick gas-starve lock
    (case u-sym
      [(archon) #f] ; physics: 0M/0G Archon morph NEVER locks resource escrow
      [(ghost) (ghost-escrow-legal?)]
      [(battlecruiser) (battlecruiser-escrow-legal?)]
      [(corruptor) (corruptor-escrow-legal? #:for-bl-morph? for-bl-morph?)]
      [(viper) (viper-escrow-legal?)]
      [(viking viking-fighter) (viking-escrow-legal? u-slot)]
      [(thor)
       (and (eq? race 'Terran)
            (> (count-equivalent-structures rdy 'armory) 0) ; physics: ready Armory required for Thor escrow
            (> (count-equivalent-structures rdy 'factory-techlab) 0) ; physics: ready FactoryTechLab required
            (> (ledger-open-slot-count ledger 'factory-techlab) 0) ; physics: open idle FactoryTechLab required
            gas-65-ok?)]
      [(lurker)
       (and (eq? race 'Zerg)
            (> (count-equivalent-structures rdy 'lurker-den) 0) ; physics: ready LurkerDen required
            (> (count-equivalent-units units 'hydralisk) 0) ; physics: live Hydralisk morph parent required
            (> (ledger-open-slot-count ledger 'hydralisk) 0) ; physics: open Hydralisk morph slot required
            gas-65-ok?)]
      [(brood-lord)
       (and (eq? race 'Zerg)
            (> (count-equivalent-structures rdy 'greater-spire) 0) ; physics: ready GreaterSpire required
            (> (count-equivalent-units units 'corruptor) 0) ; physics: live Corruptor morph parent required
            (> (ledger-open-slot-count ledger 'corruptor) 0) ; physics: open Corruptor morph slot required
            gas-65-ok?)]
      [(mutalisk)
       (and (eq? race 'Zerg)
            (> (+ (count-equivalent-structures rdy 'spire)
                  (count-equivalent-structures rdy 'greater-spire)) 0) ; physics: ready Spire/GreaterSpire required
            (> (ledger-open-slot-count ledger 'larva) 0) ; physics: open Larva slot required
            (< (macro-step-input-supply-used input) 196) ; physics: never lock Mutalisk gas escrow at near-200 maxout
            gas-65-ok?)]
      [(tempest)
       (and (eq? race 'Protoss)
            (> (count-equivalent-structures rdy 'fleet-beacon) 0) ; physics: ready FleetBeacon required
            (> (count-equivalent-structures rdy 'stargate) 0) ; physics: ready Stargate required
            (> (ledger-open-slot-count ledger 'stargate) 0) ; physics: open idle Stargate slot required
            gas-65-ok?)]
      [(high-templar)
       (and (eq? race 'Protoss)
            (> (count-equivalent-structures rdy 'templar-archive) 0) ; physics: ready TemplarArchive required
            (> (ledger-open-slot-count ledger u-slot) 0) ; physics: open WarpGate/Gateway slot required
            (or psi-storm-75-ready? (>= (ht-fl comp-mix 'archon 0.0) 0.04)) ; physics: Storm >= 75% or active Archon merge demand
            gas-65-ok?)]
      [else #t]))
  (define bc-node-step6 (lookup-sc2-tech-node 'battlecruiser))
  (define bc-sup-cost-step6 (if bc-node-step6 (sc2-tech-node-supply-cost bc-node-step6) 6)) ; sc2-constant: LotV Battlecruiser supply cost
  (define bc-raw-def-step6
    (- (* (ht-fl comp-mix 'battlecruiser 0.0) s-army-target)
       (* (exact->inexact bc-sup-cost-step6)
          (exact->inexact (count-equivalent-units units 'battlecruiser)))))
  (define reserve-bc-cap-supply?
    (and (eq? race 'Terran)
         (not protoss-anti-bc-heavy?)
         (not (and terran-heavy-cap-air-main?
                   (or (>= enemy-tempest-cnt-main 3.0) ; physics: W57-P0-1 >= 3 Tempests outrange/volley BCs; reserve supply for Thors+Vikings
                       (and (not (eq? enemy-race 'Terran))
                            (< ally-thor-sup-main (* 0.50 thor-target-sup-main)))))) ; physics: never reserve BC supply ahead of Thor HIP core vs non-TvT capital air
         (not (and (eq? enemy-race 'Protoss) (eq? posture 'anti-turtle)))
         (not (memq 'battlecruiser suppressed-units))
         (> (count-equivalent-structures rdy 'fusion-core) 0)
         (> (count-equivalent-structures rdy 'starport-techlab) 0)
         (or (>= bc-raw-def-step6 (exact->inexact bc-sup-cost-step6))
             (for/or ([cv (in-list candidate-vec-list)])
               (and (eq? (vector-ref cv 0) 'battlecruiser)
                    (>= (vector-ref cv 3) (exact->inexact bc-sup-cost-step6)))))))
  (define (bc-filler-cap-rem-supply)
    (let ([committed-sup
           (for/sum ([rq (in-list (ledger-committed-requests ledger))])
             (ledger-request-supply-cost rq))])
      (max 0
           (min (resource-ledger-avail-supply ledger)
                (- (- SC2-MAX-SUPPLY bc-sup-cost-step6)
                   (+ (inexact->exact (ceiling (macro-step-input-supply-used input)))
                      committed-sup))))))

  ;; W61-P0-2A (#5188636/#5187474) & W61-P0-2B (#5188649/#5188712): Zerg Step-6 anti-Tank
  ;; & ZvP anti-Immortal/Archon/Colossus Ravager parent-Roach and Larva/High-Bank flush guards.
  (define zerg-anti-tank-tech-unlocked-main?
    (and (eq? race 'Zerg)
         (> (+ (count-equivalent-structures rdy 'lair)
               (count-equivalent-structures rdy 'hydralisk-den)
               (count-equivalent-structures rdy 'lurker-den)
               (count-equivalent-structures rdy 'spire)
               (count-equivalent-structures rdy 'greater-spire)
               (count-equivalent-structures rdy 'infestation-pit)
               (count-equivalent-structures rdy 'hive))
            0))) ; physics: preserves Hatch-tech early Roach defense before Lair/T2-T3 tech completes
  (define zvt-heavy-tank-roach-cap-main?
    (and zerg-anti-tank-tech-unlocked-main?
         (>= e-tank-cnt-pre 8.0) ; physics: W61-P0-2A >= 8 Siege Tanks vaporize 4t Roaches (#5188636/#5187474)
         (< air-share 0.55)))
  (define zvp-higher-gnd-tech-ready-main?
    (and (eq? race 'Zerg)
         (eq? enemy-race 'Protoss)
         (< air-share 0.55) ; physics: ground/mixed ZvP (never override pure air emergency)
         (> (+ (count-equivalent-structures rdy 'hydralisk-den)
               (count-equivalent-structures rdy 'lurker-den)
               (count-equivalent-structures rdy 'spire)
               (count-equivalent-structures rdy 'greater-spire))
            0)))
  (define zvp-immortal-cnt-main (ht-fl enemy-dist 'immortal 0.0))
  (define zvp-archon-cnt-main (ht-fl enemy-dist 'archon 0.0))
  (define zvp-colossus-cnt-main (ht-fl enemy-dist 'colossus 0.0))
  (define zvp-anti-immortal-roach-block-main?
    (and zvp-higher-gnd-tech-ready-main?
         (>= zvp-immortal-cnt-main 4.0))) ; physics: W61-P0-2B >= 4 Immortals shred 4t Armored Roaches (#5188649)
  (define zvp-anti-immortal-ravager-cap-main?
    (and zvp-higher-gnd-tech-ready-main?
         (>= zvp-immortal-cnt-main 6.0))) ; physics: W61-P0-2B >= 6 Immortals curb Ravager parent-Roach feed
  (define zvp-anti-splash-ling-block-main?
    (and zvp-higher-gnd-tech-ready-main?
         (or (>= zvp-archon-cnt-main 3.0) ; physics: >= 3 Archons vaporize 35-HP Zerglings (#5188712)
             (>= zvp-colossus-cnt-main 2.0) ; physics: >= 2 Colossi sweep Light Zerglings
             (>= (+ zvp-immortal-cnt-main zvp-archon-cnt-main) 4.0)))) ; physics: >= 4 Immortals+Archons melt Zergling spam

  (for ([v (in-list candidate-vec-list)])
    (define u (vector-ref v 0))
    (define eff-sup (vector-ref v 2))
    (define def-sup (vector-ref v 3))
    (define aa-u? (aa-capable-combat-unit? u))
    (define first-splash-prio?
      (or (and (eq? u 'ghost)
               (or tvp-ghost-emp-due? tvp-ghost-emp-triggered?)
               (ghost-escrow-legal?)
               (< (count-equivalent-units units 'ghost) (if tvp-ghost-emp-triggered? 4 3))) ; pro-data: W60-P0-2B first 4 TvP EMP Ghosts (3 default) train at T1-core on ready GhostAcademy
          (and pvp-midgame-robo-splash-due?
               pvp-robo-splash-frontline-ready?
               (memq u '(colossus disruptor))
               (< ally-robo-splash-sup-main (* 0.18 s-army-target))) ; physics: supply-proportional PvP Robo splash floor
          (and (> enemy-clump-gnd-cnt CC-SPLASH-CLUMP-MIN-BODIES)
               (or (and (eq? u 'colossus) (< (count-equivalent-units units 'colossus) 2))
                   (and (eq? u 'disruptor)
                        (< enemy-lurker-cnt-main 4.0) ; physics: W53-P0-1 do not fast-track Disruptors into >= 4 burrowed Lurkers
                        pvp-robo-splash-frontline-ready?
                        (< ally-robo-splash-sup-main (* 0.14 s-army-target))) ; physics: supply-proportional Disruptor splash floor
                   (and (memq u '(high-templar archon))
                        (< (+ (count-equivalent-units units 'high-templar)
                              (count-equivalent-units units 'archon))
                           2))
                   (and (eq? u 'lurker) (< (count-equivalent-units units 'lurker) 2))
                   (and (eq? u 'siege-tank) (< (count-equivalent-units units 'siege-tank) 2))))))
    (define has-t1-tech-or-upg-resv?
      (or (pair? promoted-tech-rev)
          (for/or ([rv (in-list (resource-ledger-reservations ledger))])
            (define rreq (ledger-reservation-req rv))
            (and (eq? (ledger-request-tier rreq) 'T1-core)
                 (memq (ledger-request-action-kind rreq) '(build morph-bldg addon research))))))
    (define gspire-bl-core-prio?
      (and (eq? u 'brood-lord)
           (or (> (count-equivalent-structures rdy 'greater-spire) 0)
               gspire-corruptor-stage-ready?)
           (< (count-equivalent-units units 'brood-lord) bl-core-target-cnt))) ; physics: W55-P0-1C first 6-8 Brood Lords vs >= 6 Tanks (4 default) run at T1-core
    (define gspire-bl-aa-covered-exempt?
      (and gspire-bl-core-prio? (or gspire-bl-aa-covered-ready? gspire-heavy-tank-bl-morph-prio?)))
    (define bl-morph-short-resv-prio?
      (and (eq? u 'brood-lord) gspire-heavy-tank-bl-morph-prio?))
    (define anti-cannon-tank-t0-prio?
      (and (eq? u 'siege-tank) enemy-cannon-near-home? (< (count-equivalent-units units 'siege-tank) 3)))
    (define hive-anchor-core-prio?
      (or (and (eq? u 'ultralisk) hive-ultra-anchor-ready?)
          (and (eq? u 'viper) hive-viper-anchor-ready?)))
    (define zvp-corruptor-floor-prio?
      (and zvp-corruptor-floor-active?
           (eq? u 'corruptor)
           (< (* 2.0 (exact->inexact (count-equivalent-units units 'corruptor))) zvp-corruptor-floor-sup) ; sc2-constant: 2.0 supply per Corruptor
           (corruptor-escrow-legal?)))
    (define thor-cap-air-core-prio?
      (and (eq? u 'thor) thor-needs-open-fac-tl?)) ; physics: W57-P0-1 nonstop 11t HIP Thors at T1-core vs >= 12 supply capital air
    (define early-reaper-t0-prio?
      (and early-mass-reaper-threat?
           (case race
             [(Protoss) (eq? u 'stalker)]
             [(Terran)  (or (memq u '(hellion cyclone marauder))
                            (and (eq? u 'reaper)
                                 (or (> (count-equivalent-structures tot 'factory) 0)
                                     (>= (resource-ledger-avail-gas ledger) 150))))] ; physics: preserve 100G Factory gas before home Reaper
             [(Zerg)    (memq u '(queen zergling roach))]
             [else      #f])))
    (define early-tvp-chargelot-t0-prio?
      (and early-tvp-3gate-chargelot-main?
           (or (and (eq? u 'widow-mine) (< (count-equivalent-units units 'widow-mine) 3)) ; physics: W62-P0-2D WidowMine + Hellbat + Marauder defense vs 3-Gate Chargelots (#5189896)
               (memq u '(hellbat marauder)))))
    (define tvp-ghost-t1-prio?
      (and (eq? u 'ghost) tvp-ghost-emp-ready-slot-prio?))
    (define u-tier
      (cond
        [(or early-reaper-t0-prio? anti-cannon-tank-t0-prio?
             (and early-tvp-chargelot-t0-prio? (< ally-sup 16.0)))
         'T0-survival] ; physics: W57-P0-3 + W58-P0-3C(i) + W62-P0-2D prioritize anti-Reaper / anti-Cannon / anti-Chargelot home defenders ahead of greedy tech/expand
        [early-tvp-chargelot-t0-prio?
         'T1-core] ; physics: W62-P0-2D keep WidowMine/Hellbat/Marauder at T1-core once >= 16 supply stabilized
        [tvp-ghost-t1-prio?
         'T1-core] ; physics: W62-P0-2A first 4 TvP EMP Ghosts train at T1-core on ready GhostAcademy + BarracksTechLab (#5188648)
        [(and imminent-home-danger? capital-or-heavy-air-active? aa-u?)
         ;; Respect `'T1-core` AA tech/upgrade reservations while saving for Spire/Starport/Stargate/+1..+3,
         ;; otherwise commit emergency AA defenders at `'T0-survival`!
         (if has-t1-tech-or-upg-resv? 'T1-core 'T0-survival)]
        [gspire-bl-aa-covered-exempt?
         'T1-core]
        [(and imminent-home-danger? capital-or-heavy-air-active? (not aa-u?))
         'T2-macro]
        [imminent-home-danger?
         (if (and (or has-t1-tech-or-upg-resv? hive-anchor-core-prio?)
                  (or (>= r-bases 3)
                      (and (eq? race 'Zerg)
                           (>= r-bases 2)
                           (>= (count-equivalent-structures rdy 'evolution-chamber) 2) ; physics: 2 ready Evolution Chambers protect active +1/+2 escrow
                           (>= live-worker-fleet 30))) ; pro-data: >= 30w live Drone fleet protects dual-Evo escrow when home not breached
                  (not contested-inner-breach?)) ; pro-data: >= 3b or unbreached dual-Evo standoff protects T1-core escrow
             'T1-core
             'T0-survival)]
        [(or first-splash-prio? gspire-bl-core-prio? hive-anchor-core-prio? zvp-corruptor-floor-prio? thor-cap-air-core-prio?)
         'T1-core]
        [(or handoff-active? (>= r-bases 2))
         'T2-macro]
        [else
         'T3-scaling]))
    ;; Under `capital-or-heavy-air-active?`, never let ground-only units drain minerals/Larva/supply
    ;; needed by ready gas-funded AA counters or flood 0-AA units underneath pure/dominant air!
    (define pure-lifted-cleanup?
      (and (or flying-enemy-bldg? suspect-corner-float?)
           (<= enemy-tot-val 1e-6))) ; physics: 0 enemy combat units, only lifted structures remain
    (define raw-node-u (lookup-sc2-tech-node u))
    (define raw-sup-u (if raw-node-u (step-cmd-supply-cost u raw-node-u) 0))
    (define bc-filler-capped-u?
      (and reserve-bc-cap-supply?
           raw-node-u
           (> raw-sup-u 0)
           (<= raw-sup-u 2) ; physics: 1..2-supply Reactor filler leaves 194..200 6-supply slot for Battlecruiser
           (> (+ (count-equivalent-units units 'marine)
                 (count-equivalent-units units 'viking-fighter)
                 (count-equivalent-units units 'thor)
                 (count-equivalent-units units 'battlecruiser))
              0)))
    (define base-rem-sup-for-u
      (if (exempt-from-ground-supply-cap? u)
          (resource-ledger-avail-supply ledger)
          (ground-cap-rem-supply)))
    (define rem-sup-for-u
      (if bc-filler-capped-u?
          (min base-rem-sup-for-u (bc-filler-cap-rem-supply))
          base-rem-sup-for-u))
    (define suppress-gnd-for-aa?
      (or (and (or (> ground-supply-reserve-cnt 0) bc-filler-capped-u?)
               raw-node-u
               (or bc-filler-capped-u? (not (exempt-from-ground-supply-cap? u)))
               (> raw-sup-u 0)
               (or (<= rem-sup-for-u 0)
                   (< rem-sup-for-u raw-sup-u))) ; physics: 190/200, 192/200, or 194/200 capital headroom cap
          (and pure-lifted-cleanup?
               (not (if suspect-corner-float?
                        (mobile-air-hunter-unit? u)
                        (weapon-aa-combat-unit? u)))
               (or (< (resource-ledger-avail-min ledger) 400) ; physics: < 400M holds minerals for Lair/Spire/Hydra/Corruptor
                   (< (resource-ledger-avail-supply ledger) 16))) ; physics: < 16 free supply keeps cap open for weapon AA
          (and (not aa-u?)
               (not zerg-ground-outnumbered-low-air?) ; physics: W52-P1-5 < 0.70x Zerg ground with < 35% enemy air spends freely on ground units
               (not gspire-bl-aa-covered-exempt?)
               (not (and terran-aa-parity-met? (< air-share 0.45))) ; physics: once Terran AA >= 1.25x parity vs ground-majority army, fund Marauder/Tank/Bio
               (not (and (eq? u 'medivac) interleave-medivac-ahead-of-vikings? (not pure-or-dom-air?)))
               capital-or-heavy-air-active?
               (or (and ready-gas-aa?
                        (>= (resource-ledger-avail-gas ledger) 50) ; physics: >= 50G funds Hydra/Stalker/Corruptor/Viking
                        (< (resource-ledger-avail-min ledger) 300)) ; physics: < 300M holds mineral liquidity for AA unit
                   (and pure-or-dom-air?
                        (or (< (resource-ledger-avail-min ledger) 500) ; physics: < 500M saves minerals for AA/Queens/Spores
                            (< (resource-ledger-avail-supply ledger) 12))))))) ; physics: < 12 free supply preserves cap for AA
    (define node (and (not suppress-gnd-for-aa?) raw-node-u))
    (when node
      (define slot (resolve-producer-slot-for-node ledger u))
      (define allow-early-hellion-vs-reapers?
        (and (eq? u 'hellion)
             (>= (ht-fl enemy-dist 'reaper 0.0) 2.0) ; pro-data: >= 2 Reapers unlocks immediate Hellion response
             (< (count-equivalent-units units 'hellion) 2))) ; physics: first 2 Hellions pop before waiting for Siege Tank
      (define tl-demand-info (hash-ref techlab-demanded-slots slot #f))
      (define zero-aa-crisis-override?
        (and capital-or-heavy-air-active?
             tl-demand-info
             (not (vector-ref tl-demand-info 2))
             (aa-capable-combat-unit? u)
             (= (+ (count-equivalent-units units 'marine)
                   (count-equivalent-units units 'viking-fighter)
                   (count-equivalent-units units 'thor))
                0))) ; physics: 0 standing Terran AA allows emergency Marine/Viking on TechLab
      (define allow-starport-combat-on-tl?
        (and (eq? slot 'starport-techlab)
             (memq u '(liberator viking-fighter medivac))
             (not (and tl-demand-info bc-demands-starport-tl?)) ; physics: ready FusionCore Battlecruiser owns StarportTechLab
             (not (and tl-demand-info raven-det-demands-starport-tl?)) ; physics: 0-Raven detection demand owns StarportTechLab
             (or (>= (count-equivalent-units units 'raven) 1) ; physics: >= 1 Raven detector already active
                 (< cloak-risk 0.50)))) ; physics: < 0.50 cloak posterior allows Starport combat units on TechLab
      (define active-t1-ghost-rax-tl-resv?
        (for/or ([rv (in-list (resource-ledger-reservations ledger))])
          (define rreq (ledger-reservation-req rv))
          (and (eq? (ledger-request-id rreq) 'ghost)
               (eq? (ledger-request-tier rreq) 'T1-core)
               (eq? (ledger-request-producer-slot rreq) 'barracks-techlab))))
      (define hold-lower-cost-rax-tl-for-ghost?
        (and (eq? slot 'barracks-techlab)
             (not (eq? u 'ghost))
             (< (sc2-tech-node-min-cost node) 150) ; physics: lower-cost BarracksTechLab unit (100M Marauder vs 150M Ghost)
             (or active-t1-ghost-rax-tl-resv?
                 (and ghost-demands-rax-tl?
                      (>= (resource-ledger-avail-gas ledger) 125) ; physics: >= 125G Ghost gas ready right now
                      (< (resource-ledger-avail-min ledger) 150) ; physics: < 150M holds minerals so Marauder cannot Zeno-steal Ghost
                      (or (< (count-equivalent-units units 'ghost) (if tvp-ghost-emp-triggered? 4 3)) ; pro-data: W60-P0-2B protect first 4 EMP Ghosts (3 default)
                          (<= (ledger-open-slot-count ledger 'barracks-techlab) 1))))))
      (define filler-on-demanded-techlab?
        (and (not allow-early-hellion-vs-reapers?)
             (not (and early-tvp-3gate-chargelot-main?
                       (eq? u 'widow-mine)
                       (< (count-equivalent-units units 'widow-mine) 2))) ; physics: W62-P0-2D train first 2 Widow Mines on open Factory ahead of Tank vs 3-Gate Chargelots (#5189896)
             (not allow-starport-combat-on-tl?)
             (not zero-aa-crisis-override?)
             tl-demand-info
             (not (memq slot (sc2-tech-node-prereqs node)))
             (or (> (sc2-tech-node-gas-cost node) 0) ; physics: > 0G filler (Widow Mine) bleeds TechLab gas
                 (and (>= (resource-ledger-avail-min ledger) (vector-ref tl-demand-info 0))
                      (>= (resource-ledger-avail-gas ledger) (vector-ref tl-demand-info 1))) ; physics: TechLab unit affordable now
                 (and (>= (resource-ledger-avail-gas ledger) 65) ; physics: >= 65G means Siege Tank / Starport unit funds quickly
                      (>= (resource-ledger-avail-min ledger) 100)))))
      (define hold-hydra-for-corruptor?
        (and (eq? race 'Zerg)
             (eq? u 'hydralisk)
             (not zerg-ground-outnumbered-low-air?) ; physics: W52-P1-5 never starve Hydralisks when ground < 0.70x & air < 35%
             (corruptor-escrow-legal?) ; physics: only hold Hydra gas when Spire+Larva+>=75G Corruptor is genuinely near-ready
             (> (count-equivalent-structures rdy 'spire) 0)
             (>= enemy-armored-air-val 600.0) ; physics: >= 600 Armored air reserves Vespene for Spire Corruptors
             (< (resource-ledger-avail-gas ledger) 250) ; physics: < 250G cannot fund both Corruptor wave and Hydra
             (ormap (lambda (cv) (and (eq? (vector-ref cv 0) 'corruptor) (> (vector-ref cv 3) 1.0)))
                    candidate-vec-list)))
      (define suppress-anti-marauder-unit?
        (and (or anti-marauder-no-charge-cc?
                 (and (eq? race 'Protoss) early-mass-reaper-threat?)) ; physics: W57-P0-3 suppress slow Zealots/excess Sentries for continuous Stalkers vs < 6:00 mass Reapers
             (or (and (eq? u 'sentry)
                      (or (>= (count-equivalent-units units 'sentry) 1) ; physics: 1 Guardian Shield aura saturates
                          (and (eq? race 'Protoss) early-mass-reaper-threat?))) ; physics: skip Sentries completely vs mass Reapers
                 (and (eq? u 'zealot)
                      (tech-prereqs-ready? 'stalker rdy units r-upgs)
                      (or (>= (resource-ledger-avail-gas ledger) 50) ; physics: >= 50G trains Stalker/Immortal immediately
                          (> (resource-ledger-g-rate-sec ledger) 0.5) ; physics: active gas income saves Gateway cooldown for Stalker
                          (< (resource-ledger-avail-min ledger) 450)))))) ; physics: < 450M reserves minerals for Stalker/Immortal/Battery
      ;; Credit available Dark Templars into `'high-templar` morph pool when `'archon` morphs
      ;; and Dark Templars are not a primary cloak prong (`w_dt < 0.08`).
      (when (and (eq? u 'archon)
                 (eq? slot 'high-templar)
                 (> (count-equivalent-units units 'dark-templar) 0)
                 (< (ht-fl comp-mix 'dark-templar 0.0) 0.08)) ; governor-param: < 0.08 DT share merges surplus DTs into Archons
        (define cur-ht-slots (ledger-open-slot-count ledger 'high-templar))
        (define tot-templar-slots
          (+ (count-equivalent-units units 'high-templar)
             (count-equivalent-units units 'dark-templar)))
        (when (< cur-ht-slots tot-templar-slots)
          (hash-set! (resource-ledger-open-slots ledger) 'high-templar tot-templar-slots)))
      (define hold-voidray-for-robo-battery?
        (and (eq? u 'void-ray)
             (or (and (or pvt-cvw-mech-main? pvp-zero-void-ray-main?)
                      (not suspect-corner-float?)
                      (not flying-enemy-bldg?)) ; physics: W57-P1-4 + W58-P0-3C(iii) zero Void Rays vs Terran CVW Mech or PvP >= 4 Tempests / >= 12 Stalkers
                 (and (< confirmed-bc-cnt-main 1.0) ; physics: confirmed Battlecruiser never suppresses VoidRay production
                      (or (and (memq enemy-race '(Zerg Terran))
                               (not suspect-corner-float?)
                               (not flying-enemy-bldg?)
                               (<= (count-equivalent-structures (live-total-bldg-counts) 'stargate) 1)
                               (<= enemy-air-val 1e-6)
                               (<= fp-vis-air-val 1e-6)
                               (= (+ (enemy-bldg-cnt 'spire)
                                     (enemy-bldg-cnt 'greater-spire)
                                     (enemy-bldg-cnt 'fusion-core)
                                     (enemy-bldg-cnt 'fleet-beacon))
                                  0))
                          (and (eq? race 'Protoss)
                               (eq? enemy-race 'Terran)
                               (not suspect-corner-float?)
                               (not flying-enemy-bldg?)
                               (not cap-air-now?)
                               (< air-share 0.30) ; physics: W55-P0-1B pure Terran Bio (+ Medivacs, 0 capital air/BC) suppresses Void Rays to 0 (#5186458)
                               (>= (+ (* 1.0 (ht-fl enemy-dist 'marine 0.0)) ; sc2-constant: 1.0 supply per Marine
                                      (* 2.0 (ht-fl enemy-dist 'marauder 0.0))) ; sc2-constant: 2.0 supply per Marauder
                                   16.0) ; physics: >= 16 Terran Bio supply shreds Void Rays
                               (= (enemy-bldg-cnt 'fusion-core) 0)
                               (< (ht-fl enemy-dist 'liberator 0.0) 3.0) ; physics: < 3 Liberators (Bio + Medivacs, not mass air)
                               (< (ht-fl enemy-dist 'banshee 0.0) 3.0)) ; physics: < 3 Banshees
                          (and pvz-2b-roach-rush-robo-prio?
                               (or (= (count-equivalent-structures (live-total-bldg-counts) 'robotics-facility) 0)
                                   (< (count-equivalent-structures (live-total-bldg-counts) 'shield-battery) 1)
                                   (and (< (count-equivalent-units units 'immortal) 3) ; physics: < 3 Immortals keeps Robo funded even while busy training Immortal #1-#2
                                        (or (< (resource-ledger-avail-min ledger) 525) ; physics: 275M Immortal + 250M VoidRay
                                            (< (resource-ledger-avail-gas ledger) 250)))))))))) ; physics: 100G Immortal + 150G VoidRay
      (define hold-stargate-for-pvz-charge-splash?
        (and pvz-roach-hydra-timing-due?
             (< confirmed-bc-cnt-main 1.0) ; physics: confirmed Battlecruiser never holds Stargate output
             (memq u '(oracle void-ray phoenix))
             (>= ally-stargate-unit-cnt-cc 1)
             (or (= (count-equivalent-structures (live-total-bldg-counts) 'twilight-council) 0)
                 (and (= existing-mid-t3 0)
                      (or (>= t-bases 3) (>= frame 7392)))) ; pro-data: hold extra Stargate units while Twilight or Splash tech is missing
             (or (< (resource-ledger-avail-min ledger) 400) ; physics: preserve minerals for Twilight/Charge/Splash tech
                 (< (resource-ledger-avail-gas ledger) 250)))) ; physics: preserve gas for Twilight/Charge/Splash tech
      (define raw-open-cnt
        (if (or filler-on-demanded-techlab?
                hold-lower-cost-rax-tl-for-ghost?
                hold-hydra-for-corruptor?
                suppress-anti-marauder-unit?
                hold-voidray-for-robo-battery?
                hold-stargate-for-pvz-charge-splash?)
            0
            (ledger-open-slot-count ledger slot)))
      (define corruptor-sup-cc
        (* 2.0 (exact->inexact (count-equivalent-units units 'corruptor))))
      (define queen-aa-sup-cc
        (* 2.0 (exact->inexact (max 0 (- (count-equivalent-units units 'queen) r-bases))))) ; physics: extra AA Queens beyond 1 inject Queen/base
      (define open-cnt
        (cond
          [(and (eq? u 'lurker)
                (or suspect-corner-float? (>= air-share 0.25)) ; physics: only hold Hydralisks when enemy air >= 25% or corner-float active
                (< (+ corruptor-sup-cc queen-aa-sup-cc) 6.0)) ; physics: < 6.0 Corruptor + extra-Queen AA supply
           (max 0 (min (- raw-open-cnt 4)
                       (- (count-equivalent-units units 'hydralisk) 4)))] ; physics: preserve 4 Hydralisks when AA < 6.0 and air >= 25%
          [(and (eq? u 'archon)
                (eq? slot 'high-templar)
                (or psi-storm-75-ready? (>= enemy-tank-cnt-main 4.0))) ; physics: preserve Psi Storm High Templars against premature Archon merge
           (let* ([ht-tgt-cnt (max (if psi-storm-75-ready? 2 0)
                                   (inexact->exact (floor (/ (* (ht-fl comp-mix 'high-templar 0.0) s-army-target) 2.0))))] ; physics: 2.0 supply per HT
                  [live-ht-cnt (count-equivalent-units units 'high-templar)]
                  [ht-preserve (min live-ht-cnt ht-tgt-cnt)])
             (max 0 (- raw-open-cnt ht-preserve)))]
          [else raw-open-cnt]))
      (define units-per-cmd
        (if (and (eq? u 'archon) (eq? slot 'high-templar)) 2 1))
      (define enemy-swarm-cnt
        (for/fold ([sc 0.0]) ([(e ec) (in-hash enemy-dist)])
          (if (<= (unit-stat-fl e 'radius 0.625) 0.55) (+ sc ec) sc)))
      (define enemy-light-or-bio-cnt
        (for/fold ([lc 0.0]) ([(e ec) (in-hash enemy-dist)])
          (if (memq e '(zergling marine zealot adept reaper hellion hydralisk baneling sentry high-templar dark-templar ghost))
              (+ lc ec)
              lc)))
      (define enemy-light-gnd-val-cc
        (for/fold ([lv 0.0]) ([(e ec) (in-hash enemy-dist)])
          (if (memq e '(zergling marine zealot adept reaper hellion hydralisk baneling sentry high-templar dark-templar))
              (+ lv (* ec (exact->inexact (max 25 (enemy-combat-unit-value e)))))
              lv)))
      (define enemy-light-gnd-share-cc
        (if (> enemy-tot-val 0.0) (/ enemy-light-gnd-val-cc enemy-tot-val) 0.0))
      (define viking-rem-cap-cmds
        (if (or terran-aa-parity-met? terran-cap-air-vik-parity-met-main? (<= viking-target-sup-cap-main 0.0))
            0
            (max 0 (inexact->exact (ceiling (/ (max 0.0 (- viking-target-sup-cap-main ally-viking-sup-main)) 2.0)))))) ; physics: continuous supply-proportional Viking slots
      (define oracle-rem-cap-cmds
        (let ([cur-o-sup (* 3.0 (exact->inexact live-oracles-main))]) ; sc2-constant: 3.0 supply per Oracle
          (if (< (- oracle-target-sup-main cur-o-sup) 1.5)
              0
              (max 0 (inexact->exact (floor (/ (max 0.0 (- oracle-target-sup-main cur-o-sup)) 3.0))))))) ; physics: continuous diminishing Oracle slots
      (define ghost-rem-cap-cmds
        (if (< (- ghost-target-sup-main ally-ghost-sup-main) 1.0) ; physics: < 1.0 remaining Ghost supply deficit
            0
            (max 0 (inexact->exact (ceiling (/ (max 0.0 (- ghost-target-sup-main ally-ghost-sup-main)) 2.0)))))) ; sc2-constant: 2.0 supply per Ghost
      (define medivac-rem-cap-cmds
        (if (< (- medivac-target-sup-main ally-medivac-sup-main) 1.0) ; physics: < 1.0 remaining Medivac Bio-support deficit
            0
            (max 0 (inexact->exact (ceiling (/ (max 0.0 (- medivac-target-sup-main ally-medivac-sup-main)) 2.0)))))) ; sc2-constant: 2.0 supply per Medivac
      (define caster-max-cnt
        (case u
          [(viper)                 4] ; physics: energy-caster support saturation (non-utility spellcasters)
          [(infestor)              4] ; physics: energy-caster support saturation
          [(high-templar)          8] ; physics: standing High Templars merge excess into Archons
          [(warp-prism)            1] ; physics: 1 active Warp Prism saturates Phasing warp-in + pickup role (W51-P1-3)
          [(corruptor)             corruptor-max-cnt]
          [else                    999]))
      (define hooks-done-cc?
        (or (memq 'centrifical-hooks r-upgs) (memq 'centrifugal-hooks r-upgs)))
      (define e-tank-sieged-main
        (max (ht-fl enemy-dist 'siege-tank-sieged 0.0)
             (if (frame-perception? fp)
                 (exact->inexact (fp-enemy-count fp 'siege-tank-sieged))
                 0.0)))
      (define e-tank-sieged-share-main (clamp-fl (/ e-tank-sieged-main (max 1.0 e-tank-cnt-main)) 0.0 1.0))
      (define bane-cap-slots
        (cond
          [(eq? u 'baneling)
           (cond
             [(and (>= enemy-pf-cnt-pre 1.0)
                   (< enemy-light-gnd-share-cc 0.45) ; physics: Planetary Fortress 3-armor splash punishes Baneling feeds when Light share < 45%
                   (> (+ (count-equivalent-structures rdy 'roach-warren)
                         (count-equivalent-structures rdy 'lurker-den))
                      0))
              0] ; physics: channel gas into Ravager/Roach/Lurker instead of Banelings vs Planetary Fortress
             [(and (>= e-tank-cnt-main 4.0) ; physics: W51-P0-2 >= 4 Siege Tanks vaporize Banelings before contact
                   (> (+ (count-equivalent-structures rdy 'roach-warren)
                         (count-equivalent-structures rdy 'hydralisk-den)
                         (count-equivalent-structures rdy 'lurker-den))
                      0))
              (let* ([tank-bane-decay
                      (/ 1.0 (+ 1.0 (* 0.80 (- e-tank-cnt-main 3.0) (+ 1.0 (* 0.85 e-tank-sieged-share-main)))))] ; physics: smooth Sieged Tank splash decay
                     [base-bane-budget (if (>= enemy-swarm-cnt 18.0) 32.0 9.0)] ; physics: swarm-scaled baseline Baneling wave
                     [decayed-tgt-cnt
                      (min (inexact->exact (floor (* base-bane-budget tank-bane-decay)))
                           (inexact->exact (floor (/ (max 0.0 (* (ht-fl comp-mix 'baneling 0.0) s-army-target)) 0.5))))]) ; physics: proportional comp-mix share budget
                (max 0 (min (quotient open-cnt 2)
                            (- decayed-tgt-cnt (count-equivalent-units units 'baneling)))))]
             [(and (eq? race 'Zerg)
                   (eq? enemy-race 'Zerg)
                   (or (>= (+ (* 2.0 (ht-fl enemy-dist 'roach 0.0)) ; sc2-constant: 2.0 supply per Roach
                              (* 3.0 (ht-fl enemy-dist 'ravager 0.0))) ; sc2-constant: 3.0 supply per Ravager
                           24.0) ; physics: W54-P1-5 >= 24 Roach+Ravager supply (>= 12 Roaches) wastes Baneling Light splash
                       zvz-muta-flock-main?) ; physics: W54-P1-5 >= 4 ZvZ Mutalisks redirects Baneling gas into Hydras/Corruptors
                   (> (+ (count-equivalent-structures rdy 'roach-warren)
                         (count-equivalent-structures rdy 'hydralisk-den)
                         (count-equivalent-structures rdy 'lurker-den)
                         (count-equivalent-structures rdy 'spire))
                      0))
              (let* ([rr-sup-b (+ (* 2.0 (ht-fl enemy-dist 'roach 0.0))
                                  (* 3.0 (ht-fl enemy-dist 'ravager 0.0)))]
                     [roach-bane-decay
                      (if (>= rr-sup-b 24.0)
                          (/ 1.0 (+ 1.0 (* 0.18 (- rr-sup-b 20.0)))) ; physics: continuous Baneling decay vs Armored Roach/Ravager supply
                          1.0)]
                     [muta-bane-decay
                      (if zvz-muta-flock-main?
                          (/ 1.0 (+ 1.0 (* 0.55 zvz-muta-cnt-main))) ; physics: continuous Baneling decay vs ZvZ Mutalisk flock
                          1.0)]
                     [light-screen-mult
                      (clamp-fl (/ enemy-light-gnd-share-cc 0.45) 0.15 1.0)] ; physics: scale remaining Banelings by enemy Light share
                     [sat-gnd-sup-r
                      (max 16.0
                           (+ (* 0.5 (exact->inexact (count-equivalent-units units 'zergling))) ; sc2-constant: 0.5 supply per Zergling
                              (* 0.5 (exact->inexact (count-equivalent-units units 'baneling))) ; sc2-constant: 0.5 supply per Baneling
                              (* 2.0 (exact->inexact (count-equivalent-units units 'roach))) ; sc2-constant: 2.0 supply per Roach
                              (* 3.0 (exact->inexact (count-equivalent-units units 'ravager))) ; sc2-constant: 3.0 supply per Ravager
                              (* 2.0 (exact->inexact (count-equivalent-units units 'hydralisk))) ; sc2-constant: 2.0 supply per Hydralisk
                              (* 3.0 (exact->inexact (count-equivalent-units units 'lurker)))))] ; sc2-constant: 3.0 supply per Lurker
                     [decayed-tgt-cnt
                      (inexact->exact
                       (floor (* (/ (* sat-gnd-sup-r 0.14) 0.5)
                                 roach-bane-decay
                                 muta-bane-decay
                                 light-screen-mult)))]) ; physics: smooth diminishing ZvZ Baneling budget vs Armored Roaches/Mutas
                (max 0 (min (quotient open-cnt 2)
                            (- decayed-tgt-cnt (count-equivalent-units units 'baneling)))))]
             [(and (or scouted-zerg-fast-lair-or-spire? req-aa?)
                   (< enemy-light-gnd-val-cc 200.0) ; physics: < 200 enemy Light ground value prevents Baneling gas burn vs air tech
                   (or (= (count-equivalent-structures rdy 'lair) 0)
                       (= (+ (count-equivalent-structures (live-total-bldg-counts) 'hydralisk-den)
                             (count-equivalent-structures (live-total-bldg-counts) 'spire))
                          0)))
              0] ; physics: hold 25G Baneling morphs until Lair + HydraliskDen/Spire AA tech is secured
             [(and (>= enemy-tot-val 200.0) ; physics: >= 200 confirmed enemy army value
                   (>= enemy-armored-gnd-share-cc 0.55) ; pro-data: >= 55% Armored ground
                   (< enemy-light-gnd-share-cc 0.20)) ; physics: < 20% Light ground stops Baneling suicide
              (if hooks-done-cc?
                  (max 0 (min (quotient open-cnt 2)
                              (- 4 (count-equivalent-units units 'baneling)))) ; physics: <= 4 post-Hooks Banelings vs >= 55% Armored ground
                  0)] ; physics: 0 pre-Hooks Banelings vs >= 55% Armored ground
             [(and (or imminent-home-danger?
                       (> (+ (count-equivalent-structures rdy 'roach-warren)
                             (count-equivalent-structures rdy 'hydralisk-den))
                          0)) ; physics: ready RoachWarren/HydraDen spends gas on ranged Armored counters, not Banelings
                   (>= enemy-tot-val 200.0) ; physics: >= 200 confirmed enemy army value
                   (< enemy-light-or-bio-cnt 2.0)) ; physics: 0 Baneling morphs vs pure Armored army
              0]
             [(and (not (eq? enemy-race 'Zerg))
                   (not hooks-done-cc?)
                   (>= enemy-tot-val 600.0) ; physics: >= 600 confirmed enemy army value (never block unscouted 0-obs mix)
                   (> (+ (count-equivalent-structures rdy 'hydralisk-den)
                         (count-equivalent-structures rdy 'lurker-den))
                      0) ; physics: Hydra/Lurker tech active without Centrifugal Hooks
                   (< enemy-light-gnd-val-cc 600.0)) ; physics: < 600 Light ground value avoids 0-Hooks slow Baneling gas waste
              0]
             [else
              ;; W53-P0-3 (#5186378/#5186382): Continuous ground-supply proportionality cap for Banelings
              ;; (<= ~16-22% of saturated ground supply so ZvP/ZvZ stays proportional instead of 31 Banes!).
              (let* ([zerg-gnd-sup-b
                      (max 20.0
                           (+ (* 0.5 (exact->inexact (count-equivalent-units units 'zergling))) ; sc2-constant: 0.5 supply per Zergling
                              (* 0.5 (exact->inexact (count-equivalent-units units 'baneling))) ; sc2-constant: 0.5 supply per Baneling
                              (* 2.0 (exact->inexact (count-equivalent-units units 'roach))) ; sc2-constant: 2.0 supply per Roach
                              (* 3.0 (exact->inexact (count-equivalent-units units 'ravager))) ; sc2-constant: 3.0 supply per Ravager
                              (* 2.0 (exact->inexact (count-equivalent-units units 'hydralisk))) ; sc2-constant: 2.0 supply per Hydralisk
                              (* 3.0 (exact->inexact (count-equivalent-units units 'lurker))) ; sc2-constant: 3.0 supply per Lurker
                              (* 6.0 (exact->inexact (count-equivalent-units units 'ultralisk)))))] ; sc2-constant: 6.0 supply per Ultralisk
                     [sat-gnd-sup (/ zerg-gnd-sup-b (+ 1.0 (* 0.008 zerg-gnd-sup-b)))] ; physics: diminishing marginal Baneling return at high supply
                     [bane-share-cap
                      (if (eq? enemy-race 'Terran)
                          (* 0.22 (clamp-fl (/ enemy-light-gnd-share-cc 0.50) 0.60 1.20)) ; physics: ZvT Bio-Marine screen scales Baneling share
                          (* 0.16 (clamp-fl (/ enemy-light-gnd-share-cc 0.50) 0.55 1.15)))] ; physics: ZvP/ZvZ caps Baneling share ~9-18% of saturated ground supply
                     [prop-bane-tgt
                      (max 4 (inexact->exact (floor (/ (* sat-gnd-sup bane-share-cap) 0.5))))]) ; sc2-constant: 0.5 supply per Baneling
                (max 0 (min (quotient open-cnt 2) ; physics: retain >= 50% standing Zergling wrap screen
                            (- prop-bane-tgt (count-equivalent-units units 'baneling)))))])]
          [(eq? u 'queen)
           (max 0 (min (quotient open-cnt units-per-cmd)
                       (- zerg-queen-target-cnt-main (count-equivalent-units units 'queen))))] ; physics: W53-P0-3 continuous active-base+creep+air Queen cap
          [(memq u '(viking viking-fighter))
           (min (quotient open-cnt units-per-cmd) viking-rem-cap-cmds)]
          [(eq? u 'oracle)
           (min (quotient open-cnt units-per-cmd) oracle-rem-cap-cmds)]
          [(eq? u 'ghost)
           (min (quotient open-cnt units-per-cmd) ghost-rem-cap-cmds)]
          [(eq? u 'medivac)
           (min (quotient open-cnt units-per-cmd) medivac-rem-cap-cmds)]
          [(< caster-max-cnt 999)
           (max 0 (min (quotient open-cnt units-per-cmd)
                       (- caster-max-cnt (count-equivalent-units units u))))]
          [else
           (quotient open-cnt units-per-cmd)]))
      (define max-by-slot bane-cap-slots)
      (define u-min (step-cmd-min-cost u node))
      (define u-gas (step-cmd-gas-cost u node))
      (define u-sup (step-cmd-supply-cost u node))
      ;; Law B: Symmetric Step-6 Mineral Headroom Reservation (`T1-core`, <= 12.0s horizon)
      ;; whenever a deficit gas unit (`u_gas > 0`) has a READY open producer/Larva right now,
      ;; `avail_gas >= max(150, 2 * u_gas)`, and `avail_min < u_min`: always locks out 0-gas
      ;; filler (`step6-zero-gas-min-floor`), and places `'T1-core` `ledger-reserve!` (`sav=u*`)
      ;; unless P/T has `>= 450G` overflow where disjoint Warp-Gates/Starports should spend gas!
      (define (try-reserve-step6-min-headroom! rem-def-sup)
        (define avail-m (resource-ledger-avail-min ledger))
        (define avail-g (resource-ledger-avail-gas ledger))
        (define min-shortfall (max 0 (- u-min avail-m)))
        (define min-eta-sec
          (/ (exact->inexact min-shortfall)
             (max 4.0 (resource-ledger-m-rate-sec ledger))))
        (define larva-rush-roach-res?
          (and (eq? slot 'larva)
               (>= avail-g 100) ; physics: >= 100G gas bank reserves 75M Roach ahead of 50M Zergling Zeno drain
               (or imminent-home-danger?
                   (eq? posture 'defend-rush)))) ; physics: active rush/danger locks Larva mineral headroom for Roaches
        (define req-gas-for-min-res
          (if (or first-splash-prio?
                  (>= u-gas 125) ; physics: >= 125G capital/splash unit (Colossus/Tank/HT/Thor) reserves minerals at 1x gas
                  (and larva-rush-roach-res? (<= u-min 75)) ; physics: >= 100G reserves 75M Roach at 1x gas under rush
                  (and (memq slot '(robotics-facility barracks-techlab factory-techlab starport-techlab))
                       (or (>= u-gas 100) ; physics: >= 100G Robo/TechLab/Starport unit reserves minerals at 1x gas
                           (>= avail-g 150) ; physics: >= 150G bank feeds idle Robo/TechLab immediately
                           (= (count-equivalent-units units u) 0)))) ; physics: 0 produced units on idle Robo/TechLab claims mineral headroom
              u-gas
              (max CC-STEP6-MIN-RESERVE-GAS (* 2 u-gas))))
        (define eligible?
          (and (or handoff-active? (>= r-bases 2))
               (high-gas-escrow-legal? u slot node) ; physics: W53-P0-3 universal high-gas tech escrow legality (ready tech+slot & >=65% gas)
               (not (and (eq? u 'ghost)
                         (< enemy-ghost-hv-sup-main 10.0)
                         (not tvp-ghost-emp-urgent?))) ; physics: preserve W51-P1-5b zero sav=ghost when HV caster supply < 10 & non-urgent
               (not (and zerg-unpressured-early-drone-phase?
                         (>= zerg-early-have-def-sup zerg-early-safety-sup-floor))) ; physics: never lock early Zerg army escrow ahead of Drones
               (not (and (eq? u 'ultralisk)
                         (zerg-gas-rich-min-starved?)
                         (zerg-gas-dense-morph-ready-sym))) ; physics: yield 300M Ultralisk headroom to gas-dense morphs
               (> rem-def-sup 0.5)
               (> u-gas 0)
               (> open-cnt 0)
               (< avail-m u-min)
               (>= avail-g req-gas-for-min-res)
               (>= (resource-ledger-avail-supply ledger) u-sup)
               (<= min-eta-sec CC-STEP6-MIN-RESERVE-SEC)
               (or (not imminent-home-danger?)
                   aa-u?
                   bl-morph-short-resv-prio? ; physics: W58-P0-3B reserve 150M/150G Brood Lord morph headroom vs >= 8 Tanks/static fort
                   (and (eq? slot 'larva) (>= avail-g 100)) ; physics: >= 100G gas bank reserves Larva Roach/Hydra under rush
                   (memq slot '(robotics-facility barracks-techlab factory-techlab starport-techlab))))) ; physics: keep Robo/TechLab/Starport fed under rush
        (when eligible?
          (set! step6-zero-gas-min-floor (max step6-zero-gas-min-floor u-min)))
        (define max-step6-resvs
          (if (or hive-anchor-core-prio?
                  bl-morph-short-resv-prio?
                  (memq slot '(robotics-facility factory-techlab starport-techlab)))
              2
              1)) ; governor-param: allow Hive anchor, BL morph, or Robo/TechLab/Starport headroom alongside 1 expand/upg escrow
        (and eligible?
             (not step6-min-headroom-reserved?)
             (not (slot-has-active-reservation? ledger slot))
             (<= (length (resource-ledger-reservations ledger)) max-step6-resvs)
             (let ([req-min-1
                    (ledger-request u
                                    'counter-comp
                                    'T1-core
                                    (tech-node-action-kind node)
                                    u-min
                                    u-gas
                                    u-sup
                                    slot
                                    (tech-node-slot-duration-sec node)
                                    1
                                    #f
                                    'step6-min-headroom)])
               (and (ledger-reserve! ledger req-min-1)
                    (begin (set! step6-min-headroom-reserved? #t) #t)))))
      ;; Never let an already-overbuilt 0-gas unit (`def-sup <= 0`), saturated 0-DPS support/caster,
      ;; or ANY 0-gas filler below `step6-zero-gas-min-floor` / Zerg gas-sink floor Zeno-drain minerals!
      (define zerg-gas-larva-ready?
        (and (eq? race 'Zerg)
             (ormap (lambda (gu)
                      (and (not (memq gu suppressed-units))
                           (tech-prereqs-ready? gu rdy units r-upgs)))
                    '(corruptor hydralisk roach mutalisk))))
      (define overbuilt-zero-gas-zeno?
        (or (and (<= def-sup 0.0)
                 (hash-ref PURE-SUPPORT-OR-CASTER-SYMS u #f)) ; physics: saturated diminishing-coverage support stops at def <= 0
            (and (= u-gas 0)
                 (or (< (resource-ledger-avail-min ledger) step6-zero-gas-min-floor)
                     (and (<= def-sup 0.0)
                          (>= (resource-ledger-avail-gas ledger) 100) ; physics: >= 100G gas bank waiting to fund gas units
                          (< (resource-ledger-avail-min ledger) 400)) ; physics: < 400M holds minerals from overbuilt 0G filler
                     (and zerg-gas-larva-ready?
                          (or (and (>= (resource-ledger-avail-gas ledger) 100) ; physics: >= 100G gas bank holds <75M for 75M/25G Roach
                                   (< (resource-ledger-avail-min ledger) 75)) ; physics: 75M Roach mineral threshold
                              (and (>= (resource-ledger-avail-gas ledger) CC-STEP6-MIN-RESERVE-GAS)
                                   (< (resource-ledger-avail-min ledger) 200)))))))) ; physics: < 200M holds minerals for Roach/Hydra/Corruptor
      (define want-cmds
        (if (or overbuilt-zero-gas-zeno?
                (and zerg-unpressured-early-drone-phase?
                     (or (<= def-sup 0.0)
                         (>= zerg-early-have-def-sup zerg-early-safety-sup-floor)))) ; physics: unpressured <5:30 Zerg stops draining Larvae once safety floor met
            0
            (max 1
                 (inexact->exact
                  (ceiling (/ (max eff-sup def-sup)
                              (* eff-sup (exact->inexact (sc2-unit-spawn-count u)))))))))
      (define-values (mp mp-cnt) (tech-node-morph-parent u))
      (define raw-batch (min want-cmds (max 0 max-by-slot)))
      (define cur-unmerged-templar-cnt
        (+ (count-equivalent-units units 'high-templar)
           (if (< (ht-fl comp-mix 'dark-templar 0.0) 0.08)
               (count-equivalent-units units 'dark-templar)
               0)
           (for/sum ([rq (in-list (ledger-committed-requests ledger))])
             (cond
               [(eq? (ledger-request-id rq) 'high-templar) (ledger-request-count rq)]
               [(and (eq? (ledger-request-id rq) 'archon)
                     (eq? (ledger-request-producer-slot rq) 'high-templar))
                (* -2 (ledger-request-count rq))]
               [else 0]))))
      (define ht-pre-storm-even-only?
        (and (not psi-storm-75-ready?)
             (even? (max 0 cur-unmerged-templar-cnt)))) ; physics: pre-Storm HT warps only in even pairs (>= 2) for Archon merge
      ;; Clamp multi-unit batch to currently affordable minerals/gas/supply (`>= 1`), enforcing
      ;; 192/200 ground cap (`rem-sup-for-u`) and pre-Storm even-pair HT gate!
      (define same-step-u-cnt
        (lambda (sym)
          (for/sum ([rq (in-list (ledger-committed-requests ledger))]
                    #:when (eq? (ledger-request-id rq) sym))
            (ledger-request-count rq))))
      (define bl-morph-guard-active?
        (and gspire-heavy-tank-bl-morph-prio?
             (not (eq? u 'brood-lord))
             (= (same-step-u-cnt 'brood-lord) 0) ; physics: W58-P0-3B hold 150M/150G for live Brood Lord morph before Hydra/Corruptor spam
             (>= (resource-ledger-avail-gas ledger) 98) ; physics: >= 65% of 150G Brood Lord morph cost triggers short gas guard
             (or (> (macro-step-input-gas-harvesters input) 0)
                 (> (resource-ledger-g-rate-sec ledger) 0.10)
                 (>= (resource-ledger-avail-gas ledger) 150)))) ; physics: active gas income or >= 150G bank
      (define hive-step6-guard-sym0
        (cond
          [bl-morph-guard-active? 'brood-lord]
          [(and (not capital-or-heavy-air-active?)
                (not hive-anchor-core-prio?)
                (not gspire-bl-core-prio?)
                (or (> (macro-step-input-gas-harvesters input) 0)
                    (> (resource-ledger-g-rate-sec ledger) 0.10)
                    (>= (resource-ledger-avail-gas ledger) 200))) ; physics: active gas harvesting or >= 200G bank
           (cond
             [(and (zerg-gas-rich-min-starved?) (zerg-gas-dense-morph-ready-sym))
              (zerg-gas-dense-morph-ready-sym)] ; physics: yield 300M Ultralisk guard to funding-ready gas-dense morph
             [(and hive-ultra-anchor-ready?
                   (not (zerg-gas-rich-min-starved?))
                   (< (+ (count-equivalent-units units 'ultralisk) (same-step-u-cnt 'ultralisk)) 2))
              'ultralisk]
             [(and hive-viper-anchor-ready?
                   (viper-escrow-legal?)
                   (< (+ (count-equivalent-units units 'viper) (same-step-u-cnt 'viper)) viper-anchor-target-cnt))
              'viper]
             [else #f])]
          [else #f]))
      (define hive-step6-guard-sym
        (and hive-step6-guard-sym0
             (not (eq? u hive-step6-guard-sym0))
             hive-step6-guard-sym0))
      (define hive-step6-guard-nd
        (and hive-step6-guard-sym (lookup-sc2-tech-node hive-step6-guard-sym)))
      (define hive-step6-guard-slot-ready?
        (if (eq? hive-step6-guard-sym 'brood-lord)
            (> (ledger-open-slot-count ledger 'corruptor) 0) ; physics: Brood Lord morph consumes an open live Corruptor, not a Larva
            (> (ledger-open-slot-count ledger 'larva) 0)))
      (define hive-step6-gas-guard
        (if (and hive-step6-guard-nd
                 (or (memq u '(baneling roach hydralisk corruptor mutalisk))
                     (and (eq? u 'ravager) (>= (count-equivalent-units units 'ravager) 1)) ; physics: after 1st Ravager bile, hold 200G for Ultralisk/Viper #1-2
                     (and (eq? u 'lurker) (>= (count-equivalent-units units 'lurker) 2))) ; physics: after 2 Lurkers, hold 200G for Ultralisk/Viper #1-2
                 (> u-gas 0)
                 hive-step6-guard-slot-ready?)
            (sc2-tech-node-gas-cost hive-step6-guard-nd) ; physics: exact T3 Vespene quantum (150G Brood Lord, 200G Ultralisk/Viper)
            0))
      (define hive-step6-parity-active?
        (and hive-step6-guard-nd
             (>= (resource-ledger-avail-gas ledger) (if (eq? hive-step6-guard-sym 'brood-lord) 98 100)) ; physics: >= 65% gas staged reserves mineral/supply quantum
             hive-step6-guard-slot-ready?))
      (define hive-step6-min-guard
        (if hive-step6-parity-active?
            (sc2-tech-node-min-cost hive-step6-guard-nd) ; physics: exact T3 mineral quantum (150M Brood Lord, 300M Ultralisk, 100M Viper)
            0))
      (define hive-step6-sup-guard
        (if hive-step6-parity-active?
            (sc2-tech-node-supply-cost hive-step6-guard-nd) ; physics: exact T3 supply quantum (2 Brood Lord, 6 Ultralisk, 3 Viper)
            0))
      (define hive-step6-larva-guard
        (if (and hive-step6-parity-active? (not (eq? hive-step6-guard-sym 'brood-lord)) (eq? slot 'larva)) 1 0)) ; physics: 1 Larva reserved for Larva-born T3 morph
      (define eff-rem-sup-for-u
        (if (> hive-step6-sup-guard 0)
            (let ([com-sup (for/sum ([rq (in-list (ledger-committed-requests ledger))])
                             (ledger-request-supply-cost rq))])
              (max 0 (min rem-sup-for-u
                          (- (- SC2-MAX-SUPPLY hive-step6-sup-guard)
                             (+ (inexact->exact (ceiling (macro-step-input-supply-used input))) com-sup)))))
            rem-sup-for-u))
      (define eff-raw-batch
        (if (> hive-step6-larva-guard 0)
            (min raw-batch (max 0 (- (ledger-open-slot-count ledger 'larva) hive-step6-larva-guard)))
            raw-batch))
      (define batch
        (cond
          [(<= eff-raw-batch 0) 0]
          [(and (> hive-step6-gas-guard 0)
                (< (resource-ledger-avail-gas ledger) (+ u-gas hive-step6-gas-guard)))
           0]
          [(and (> hive-step6-min-guard 0)
                (< (resource-ledger-avail-min ledger) (+ u-min hive-step6-min-guard)))
           0]
          [(not (tech-prereqs-ready? u rdy units r-upgs)) 0] ; physics: stage morph parent while tech building finishes morphing
          [(and (eq? u 'high-templar) (not psi-storm-75-ready?))
           (if (< (ht-fl comp-mix 'archon 0.0) 0.04)
               0 ; governor-param: do not warp solo unmerged HT before Storm >= 0.75 without Archon demand
               (let* ([aff-m (if (> u-min 0) (quotient (resource-ledger-avail-min ledger) u-min) eff-raw-batch)]
                      [aff-g (if (> u-gas 0) (quotient (resource-ledger-avail-gas ledger) u-gas) eff-raw-batch)]
                      [aff-s (if (> u-sup 0) (quotient eff-rem-sup-for-u u-sup) eff-raw-batch)]
                      [aff-max (min eff-raw-batch aff-m aff-g aff-s)])
                 (if ht-pre-storm-even-only?
                     (* 2 (quotient aff-max 2))
                     aff-max)))]
          [(<= eff-raw-batch 1)
           (if (and (> u-sup 0) (< eff-rem-sup-for-u u-sup)) 0 eff-raw-batch)]
          [else
           (let ([aff-m (if (> u-min 0)
                            (quotient (max 0 (- (resource-ledger-avail-min ledger) hive-step6-min-guard)) u-min)
                            eff-raw-batch)]
                 [aff-g (if (> u-gas 0)
                            (quotient (max 0 (- (resource-ledger-avail-gas ledger) hive-step6-gas-guard)) u-gas)
                            eff-raw-batch)]
                 [aff-s (if (> u-sup 0) (quotient eff-rem-sup-for-u u-sup) eff-raw-batch)])
             (if (or (> hive-step6-sup-guard 0)
                     (> hive-step6-min-guard 0)
                     (> hive-step6-gas-guard 0)
                     (and (or bc-filler-capped-u?
                              (and (> ground-supply-reserve-cnt 0)
                                   (not (exempt-from-ground-supply-cap? u))))
                          (<= aff-s 0)))
                 (min eff-raw-batch aff-m aff-g aff-s)
                 (max 1 (min eff-raw-batch aff-m aff-g aff-s))))]))
      (cond
        [(> batch 0)
         (define req
           (ledger-request u
                           'counter-comp
                           u-tier
                           (tech-node-action-kind node)
                           (* batch u-min)
                           (* batch u-gas)
                           (* batch u-sup)
                           slot
                           (tech-node-slot-duration-sec node)
                           batch
                           #f
                           'counter-comp-train))
         (define committed-batch? (ledger-try-commit! ledger req))
         (define committed-single?
           (and (not committed-batch?)
                (> batch 1)
                (not (and (eq? u 'high-templar) ht-pre-storm-even-only?))
                (or (and (not bc-filler-capped-u?) (exempt-from-ground-supply-cap? u))
                    (>= rem-sup-for-u u-sup))
                (ledger-try-commit!
                 ledger
                 (ledger-request u
                                 'counter-comp
                                 u-tier
                                 (tech-node-action-kind node)
                                 u-min
                                 u-gas
                                 u-sup
                                 slot
                                 (tech-node-slot-duration-sec node)
                                 1
                                 #f
                                 'counter-comp-train))))
         (define committed-cnt
           (cond [committed-batch? batch]
                 [committed-single? 1]
                 [else 0]))
         (when (= committed-cnt 0)
           ;; Failed to commit even 1 unit: apply Funding-Wait + Siege Build-Time Exponential Discount `w_fund`!
           (define w-fund-u (step6-funding-discount u-min u-gas u))
           (define disc-def-score (* w-fund-u (max 0.0 def-sup)))
           (unless (try-reserve-step6-min-headroom! def-sup)
             (cond
               [(and (or capital-or-heavy-air-active? terran-tvt-air-ctrl-deficit? pure-lifted-cleanup?)
                     aa-u?
                     (not (eq? u 'ghost)) ; physics: 150M/125G Ghost never hijacks T1-core AA escrow ahead of Bio/Viking/Thor
                     (not (and (eq? u 'corruptor) zerg-low-share-air-harass-main?)) ; physics: low-share harass never locks sav=corruptor
                     (high-gas-escrow-legal? u slot node) ; physics: W53-P0-3 universal high-gas tech escrow legality (ready tech+slot & >=65% gas)
                     (> def-sup 0.5) ; physics: never reserve AA unit with <= 0.5 supply deficit
                     (> max-by-slot 0)
                     (not (and (eq? u 'mutalisk) anti-muta-sat-main?))
                     (>= rem-sup-for-u u-sup)
                     (>= (resource-ledger-avail-supply ledger) u-sup)
                     (or (> u-min 0) (> u-gas 0))
                     (>= w-fund-u CC-FUND-RES-DISCOUNT-FLOOR)
                     (not (slot-has-active-reservation? ledger slot))
                     (<= (length (resource-ledger-reservations ledger)) 1))
                (define req-aa-1
                  (ledger-request u
                                  'counter-comp
                                  'T1-core
                                  (tech-node-action-kind node)
                                  u-min
                                  u-gas
                                  u-sup
                                  slot
                                  (tech-node-slot-duration-sec node)
                                  1
                                  #f
                                  'counter-comp-train))
                (ledger-reserve! ledger req-aa-1)]
               [(and tvp-ghost-emp-ready-slot-prio?
                     (or (>= enemy-ghost-hv-sup-main 10.0) tvp-ghost-emp-urgent?) ; physics: preserve W51-P1-5b zero sav=ghost when HV caster supply < 10 & non-urgent
                     (eq? u 'ghost)
                     (> max-by-slot 0)
                     (>= rem-sup-for-u u-sup)
                     (>= (resource-ledger-avail-supply ledger) u-sup)
                     (>= (resource-ledger-avail-gas ledger) u-gas) ; sc2-constant: >= 125G ALREADY banked (zero sav=ghost gas-wait deadlock!)
                     (>= (resource-ledger-avail-min ledger) 75) ; physics: >= 75M (50% of 150M) short bounded mineral escrow (~3-4s) so Vikings/Marauders cannot steal Ghost gas/slot
                     (not (slot-has-active-reservation? ledger slot))
                     (<= (length (resource-ledger-reservations ledger)) 2))
                (ledger-reserve!
                 ledger
                 (ledger-request u 'counter-comp 'T1-core (tech-node-action-kind node)
                                 u-min u-gas u-sup slot (tech-node-slot-duration-sec node)
                                 1 #f 'tvp-ghost-emp-priority))]
               [(and (or handoff-active? bl-morph-short-resv-prio?)
                     (high-gas-escrow-legal? u slot node) ; physics: W53-P0-3 universal high-gas tech escrow legality (ready tech+slot & >=65% gas)
                     (not (and zerg-unpressured-early-drone-phase?
                               (>= zerg-early-have-def-sup zerg-early-safety-sup-floor))) ; physics: never lock early Zerg army escrow ahead of Drones
                     (not (gas-starved-mineral-flush?)) ; physics: < 50G & < 1.2 G/s suppresses stale gas mineral locks
                     (not (eq? u 'ghost)) ; physics: W51-P1-5 Ghost NEVER locks a gas-wait escrow (requires >= 125G already in bank!)
                     (> max-by-slot 0)
                     (not (and (eq? u 'mutalisk) anti-muta-sat-main?))
                     (>= rem-sup-for-u u-sup)
                     (>= (resource-ledger-avail-supply ledger) u-sup)
                     (>= (resource-ledger-avail-min ledger)
                         (cond [bl-morph-short-resv-prio? (min u-min 75)] ; physics: >= 75M (50% of 150M) unlocks short Brood Lord morph escrow
                               [hive-anchor-core-prio? (min u-min 150)] ; physics: >= 150M unlocks Ultralisk/Viper 200G escrow
                               [else u-min]))
                     (or (< (resource-ledger-avail-gas ledger) u-gas)
                         (and bl-morph-short-resv-prio? (< (resource-ledger-avail-min ledger) u-min)))
                     (>= u-gas 75) ; physics: >= 75G tech/morph unit (Ravager/Lurker/Hydra/Tank/Colossus/BC/Ultralisk/Viper/BroodLord)
                     (> def-sup (if bl-morph-short-resv-prio? 0.5 1.5))
                     (or hive-anchor-core-prio? bl-morph-short-resv-prio? (>= w-fund-u CC-FUND-RES-DISCOUNT-FLOOR))
                     (or hive-anchor-core-prio? bl-morph-short-resv-prio? (> disc-def-score deferred-gas-res-score)))
                (when (and (or hive-anchor-core-prio? bl-morph-short-resv-prio?)
                           (>= (resource-ledger-avail-gas ledger) (if bl-morph-short-resv-prio? 98 CC-STEP6-MIN-RESERVE-GAS))) ; physics: >= 65% gas holds mineral floor
                  (set! step6-zero-gas-min-floor (max step6-zero-gas-min-floor u-min)))
                (define gas-res-req
                  (ledger-request u
                                  'counter-comp
                                  u-tier
                                  (tech-node-action-kind node)
                                  u-min
                                  u-gas
                                  u-sup
                                  slot
                                  (tech-node-slot-duration-sec node)
                                  1
                                  #f
                                  'counter-comp-train))
                (if (and (or hive-anchor-core-prio? bl-morph-short-resv-prio?)
                         (not (slot-has-active-reservation? ledger slot))
                         (<= (length (resource-ledger-reservations ledger)) 2))
                    (ledger-reserve! ledger gas-res-req)
                    (begin
                      (set! deferred-gas-res-score
                            (max deferred-gas-res-score
                                 (if (or hive-anchor-core-prio? bl-morph-short-resv-prio?) (+ 100.0 def-sup) disc-def-score)))
                      (set! deferred-gas-res-req gas-res-req)))]
               [else (void)])))]
        ;; Auto-train morph parent (`high-templar` for `archon`, `hydralisk` for `lurker`,
        ;; `roach` for `ravager`, `zergling` for `baneling`, `corruptor` for `brood-lord`)
        ;; when morph deficit > 0 and parent pool is empty (`#5175397` affordable batch clamp + HT gas reserve)!
        [(and (> def-sup 0.5)
              (not (and (eq? u 'lurker) suspect-corner-float? (< ally-flyer-aa-sup 8.0))) ; physics: skip Lurker parent feed while reserving for air hunters
              (not (and (eq? u 'ravager)
                        (or zvp-anti-immortal-ravager-cap-main? ; physics: W61-P0-2B curb Ravager parent-Roach feed vs >= 6 Immortals once Hydra/Lurker/Spire ready
                            (and zvt-heavy-tank-roach-cap-main? ; physics: W61-P0-2A bound parent Roaches <= 2 (total Roach+Ravager <= 10) vs >= 8 Tanks once Lair+ online
                                 (or (>= (+ (count-equivalent-units units 'roach) (same-step-u-cnt 'roach)) 2)
                                     (>= (+ (count-equivalent-units units 'roach)
                                            (same-step-u-cnt 'roach)
                                            (count-equivalent-units units 'ravager)
                                            (same-step-u-cnt 'ravager))
                                         10))))))
              (or (not (eq? u 'baneling))
                  (and (not (and (>= e-tank-cnt-main 4.0) (<= max-by-slot 0))) ; physics: W51-P0-2 stop feeding Baneling Zergling parents vs >= 4 Siege Tanks
                       (< (count-equivalent-units units 'zergling) 12) ; physics: < 12 Zerglings seeds bounded Baneling morph pool
                       (not (and zerg-gas-larva-ready?
                                 (> (+ (ht-fl comp-mix 'roach 0.0) (ht-fl comp-mix 'ravager 0.0)) 0.20) ; governor-param: >20% Roach+Ravager share
                                 (< (resource-ledger-avail-min ledger) 75) ; physics: < 75M holds minerals for 75M/25G Roach
                                 (>= (resource-ledger-avail-gas ledger) 100))))) ; physics: >= 100G gas bank prioritizes Roach over 50M Ling
              mp)
           (define mp-node (lookup-sc2-tech-node mp))
           (when (and mp-node (tech-prereqs-ready? mp rdy-with-morphing-spire units r-upgs))
             (define mp-slot (resolve-producer-slot-for-node ledger mp))
             (define mp-open (ledger-open-slot-count ledger mp-slot))
             (define raw-mp-batch0 (min mp-open (* (max 1 mp-cnt) want-cmds)))
             (define raw-mp-batch
               (cond
                 [(eq? u 'baneling)
                  (min 4 raw-mp-batch0)] ; physics: <= 4 Larvae (8 Zerglings) per step for Baneling parent feed
                 [(and (eq? u 'ravager) zvt-heavy-tank-roach-cap-main?)
                  (max 0 (min raw-mp-batch0
                              (- 2 (+ (count-equivalent-units units 'roach) (same-step-u-cnt 'roach)))
                              (- 10 (+ (count-equivalent-units units 'roach)
                                       (same-step-u-cnt 'roach)
                                       (count-equivalent-units units 'ravager)
                                       (same-step-u-cnt 'ravager)))))] ; physics: W61-P0-2A cap Ravager parent-Roach wave at <= 2 live Roaches / <= 10 total vs >= 8 Tanks
                 [(and (eq? u 'brood-lord) gspire-corruptor-stage-ready?)
                  (max 0 (min raw-mp-batch0 (- (min (if zvt-heavy-tank-hive-escalation? 8 6) want-cmds) (count-equivalent-units units 'corruptor))))] ; physics: W55-P0-1C stage <= 8 Corruptors vs >= 6 Tanks (<= 6 default) during Greater Spire morph
                 [else raw-mp-batch0]))
             (define mp-min (sc2-tech-node-min-cost mp-node))
             (define mp-gas (sc2-tech-node-gas-cost mp-node))
             (define mp-sup (sc2-tech-node-supply-cost mp-node))
             (define rem-sup-mp
               (if (exempt-from-ground-supply-cap? mp)
                   (resource-ledger-avail-supply ledger)
                   (ground-cap-rem-supply)))
             (define mp-even-ht-only?
               (and (eq? mp 'high-templar) ht-pre-storm-even-only?))
             (define mp-tier (if gspire-bl-core-prio? 'T1-core u-tier))
      (define hive-mp-gas-guard
        (if (and hive-200g-anchor-active?
                 (or hive-ultra-anchor-ready? (viper-escrow-legal?)) ; physics: W52-P1-5 Viper guard active only when >= 150G near-ready
                 (not gspire-bl-core-prio?)
                 (memq mp '(roach hydralisk))
                 (not (and (eq? u 'lurker) (< (count-equivalent-units units 'lurker) 2)))
                 (> mp-gas 0)
                 (> (ledger-open-slot-count ledger 'larva) 0))
            200 ; physics: 200G Ultralisk/Viper #1-2 reserve blocks Roach/Hydra parent gas drain below 225..250G
            0))
      (define hive-mp-min-guard
        (max (if (= mp-gas 0) step6-zero-gas-min-floor 0)
             (if (and hive-ultra-anchor-ready?
                      (not (zerg-gas-rich-min-starved?))
                      (not gspire-bl-core-prio?)
                      (>= (resource-ledger-avail-gas ledger) CC-STEP6-MIN-RESERVE-GAS)
                      (> (ledger-open-slot-count ledger 'larva) 0))
                 300 ; physics: 300M Ultralisk #1-2 mineral guard blocks Baneling-parent Zergling drain
                 0)))
             (define mp-batch
               (cond
                 [(<= raw-mp-batch 0) 0]
                 [(and (> hive-mp-gas-guard 0)
                       (< (resource-ledger-avail-gas ledger) (+ mp-gas hive-mp-gas-guard)))
                  0]
                 [(and (> hive-mp-min-guard 0)
                       (< (resource-ledger-avail-min ledger) (+ mp-min hive-mp-min-guard)))
                  0]
                 [mp-even-ht-only?
                  (let* ([aff-m (if (> mp-min 0) (quotient (resource-ledger-avail-min ledger) mp-min) raw-mp-batch)]
                         [aff-g (if (> mp-gas 0) (quotient (resource-ledger-avail-gas ledger) mp-gas) raw-mp-batch)]
                         [aff-s (if (> mp-sup 0) (quotient rem-sup-mp mp-sup) raw-mp-batch)])
                    (* 2 (quotient (min raw-mp-batch aff-m aff-g aff-s) 2)))]
                 [(<= raw-mp-batch 1)
                  (if (and (> mp-sup 0) (< rem-sup-mp mp-sup)) 0 raw-mp-batch)]
                 [else
                  (let ([aff-m (if (> mp-min 0)
                                   (quotient (max 0 (- (resource-ledger-avail-min ledger) hive-mp-min-guard)) mp-min)
                                   raw-mp-batch)]
                        [aff-g (if (> mp-gas 0)
                                   (quotient (max 0 (- (resource-ledger-avail-gas ledger) hive-mp-gas-guard)) mp-gas)
                                   raw-mp-batch)]
                        [aff-s (if (> mp-sup 0) (quotient rem-sup-mp mp-sup) raw-mp-batch)])
                    (if (or (and (> ground-supply-reserve-cnt 0) (not (exempt-from-ground-supply-cap? mp)))
                            (> hive-mp-gas-guard 0)
                            (> hive-mp-min-guard 0))
                        (min raw-mp-batch aff-m aff-g aff-s)
                        (max 1 (min raw-mp-batch aff-m aff-g aff-s))))]))
             (define mp-ok?
               (and (> mp-batch 0)
                    (let ([mp-req
                           (ledger-request mp
                                           'counter-comp
                                           mp-tier
                                           (tech-node-action-kind mp-node)
                                           (* mp-batch mp-min)
                                           (* mp-batch mp-gas)
                                           (* mp-batch mp-sup)
                                           mp-slot
                                           (tech-node-slot-duration-sec mp-node)
                                           mp-batch
                                           #f
                                           'morph-parent-feed)])
                      (or (ledger-try-commit! ledger mp-req)
                          (and (> mp-batch 1)
                               (not mp-even-ht-only?)
                               (>= rem-sup-mp mp-sup)
                               (ledger-try-commit!
                                ledger
                                (ledger-request mp
                                                'counter-comp
                                                mp-tier
                                                (tech-node-action-kind mp-node)
                                                mp-min
                                                mp-gas
                                                mp-sup
                                                mp-slot
                                                (tech-node-slot-duration-sec mp-node)
                                                1
                                                #f
                                                'morph-parent-feed)))))))
             (define res-cnt-mp (if mp-even-ht-only? 2 1))
             (when (and (not mp-ok?)
                        gspire-bl-core-prio?
                        (high-gas-escrow-legal? mp mp-slot mp-node #:cmd-cnt res-cnt-mp #:for-bl-morph? #t) ; physics: W53-P0-3 universal morph-parent escrow gate
                        (>= raw-mp-batch res-cnt-mp)
                        (>= rem-sup-mp (* res-cnt-mp mp-sup))
                        handoff-active?
                        (< (resource-ledger-avail-min ledger) (* res-cnt-mp mp-min))
                        (>= (resource-ledger-avail-gas ledger) (* res-cnt-mp mp-gas)))
               (set! step6-zero-gas-min-floor (max step6-zero-gas-min-floor (* res-cnt-mp mp-min)))
               (when (and (not step6-min-headroom-reserved?)
                          (not (slot-has-active-reservation? ledger mp-slot))
                          (<= (length (resource-ledger-reservations ledger)) 2))
                 (when (ledger-reserve!
                        ledger
                        (ledger-request mp 'counter-comp 'T1-core (tech-node-action-kind mp-node)
                                        (* res-cnt-mp mp-min) (* res-cnt-mp mp-gas) (* res-cnt-mp mp-sup)
                                        mp-slot (tech-node-slot-duration-sec mp-node) res-cnt-mp #f
                                        'morph-parent-feed))
                   (set! step6-min-headroom-reserved? #t))))
             (when (and (not mp-ok?)
                        (high-gas-escrow-legal? mp mp-slot mp-node #:cmd-cnt res-cnt-mp #:for-bl-morph? gspire-bl-core-prio?) ; physics: W53-P0-3 universal morph-parent escrow gate
                        (not (and (eq? u 'archon)
                                  (or (>= enemy-tank-cnt-main 4.0) ; physics: never lock HT-pair gas escrow for short-range Archons vs >= 4 Tanks
                                      (> (ht-fl comp-mix 'high-templar 0.0) 0.04)))) ; physics: high-templar funds itself directly without Archon escrow
                        (>= raw-mp-batch res-cnt-mp)
                        (>= rem-sup-mp (* res-cnt-mp mp-sup))
                        handoff-active?
                        (>= (resource-ledger-avail-min ledger) (* res-cnt-mp mp-min))
                        (< (resource-ledger-avail-gas ledger) (* res-cnt-mp mp-gas))
                        (>= mp-gas 75)) ; physics: reserve 300G HT-pair / 150G HT / 100G Corruptor morph parent!
               (define w-fund-mp (step6-funding-discount (* res-cnt-mp mp-min) (* res-cnt-mp mp-gas) mp))
               (define mp-disc-score
                 (+ (* w-fund-mp (max 0.0 def-sup))
                    (if gspire-bl-core-prio? 100.0 0.0))) ; governor-param: T1-core Corruptor parent feed outranks T2-macro reservations
               (when (and (or gspire-bl-core-prio? (>= w-fund-mp CC-FUND-RES-DISCOUNT-FLOOR))
                          (> mp-disc-score deferred-gas-res-score))
                 (set! deferred-gas-res-score mp-disc-score)
                 (set! deferred-gas-res-req
                       (ledger-request mp
                                       'counter-comp
                                       mp-tier
                                       (tech-node-action-kind mp-node)
                                       (* res-cnt-mp mp-min)
                                       (* res-cnt-mp mp-gas)
                                       (* res-cnt-mp mp-sup)
                                       mp-slot
                                       (tech-node-slot-duration-sec mp-node)
                                       res-cnt-mp
                                       #f
                                       'morph-parent-feed)))))])))

  (when (and deferred-gas-res-req
             (let* ([d-id (ledger-request-id deferred-gas-res-req)]
                    [d-slot (ledger-request-producer-slot deferred-gas-res-req)]
                    [d-cnt (ledger-request-count deferred-gas-res-req)]
                    [d-nd (lookup-sc2-tech-node d-id)])
               (and (not (eq? d-id 'ghost)) ; physics: W51-P1-5 Ghost NEVER locks deferred gas-wait escrow
                    (high-gas-escrow-legal? d-id d-slot d-nd
                                            #:cmd-cnt d-cnt
                                            #:for-bl-morph? (eq? (ledger-request-reason deferred-gas-res-req) 'morph-parent-feed))))
             (not (gas-starved-mineral-flush?)) ; physics: never lock minerals when Vespene bank & flow are depleted
             (not (slot-has-active-reservation? ledger (ledger-request-producer-slot deferred-gas-res-req)))
             (<= (length (resource-ledger-reservations ledger))
                 (if (eq? (ledger-request-tier deferred-gas-res-req) 'T1-core) 2 1)))
    (ledger-reserve! ledger deferred-gas-res-req))

  ;; Continuous Diminishing Marginal Net-Value for `Warp Prism` (`250M / 0G`, W51-P1-3 #5186972):
  ;; Never queues a 2nd/3rd Warp Prism while >= 1 is alive, applies smooth Robo combat-deficit
  ;; opportunity-cost damping (Immortals/Colossi/Disruptors) + loss-rate damping + 60s loss cooldown!
  (when (eq? race 'Protoss)
    (define live-prism-now (count-equivalent-units units 'warp-prism))
    (define prev-pr-rec (hash-ref *prism-loss-cooldown-table* st (vector 0 0 0)))
    (define prev-pr-cnt (vector-ref prev-pr-rec 0))
    (define prev-pr-lf0 (vector-ref prev-pr-rec 1))
    (define prev-pr-cl0 (vector-ref prev-pr-rec 2))
    (define prev-pr-lf (if (< frame prev-pr-lf0) 0 prev-pr-lf0))
    (define prev-pr-cl (if (< frame prev-pr-lf0) 0 prev-pr-cl0))
    (define step-pr-loss (max 0 (- prev-pr-cnt live-prism-now)))
    (define last-pr-loss-frame (if (> step-pr-loss 0) frame prev-pr-lf))
    (define cum-pr-losses (+ prev-pr-cl step-pr-loss))
    (hash-set! *prism-loss-cooldown-table* st (vector live-prism-now last-pr-loss-frame cum-pr-losses))
    (define prod-prisms-now (max live-prism-now (ht-int (macro-step-input-produced-unit-counts input) 'warp-prism 0)))
    (define total-pr-deaths (max cum-pr-losses (max 0 (- prod-prisms-now live-prism-now))))
    (define in-prism-rebuild-cd?
      (and (> last-pr-loss-frame 0)
           (<= last-pr-loss-frame frame)
           (< (- frame last-pr-loss-frame) CC-PRISM-REBUILD-CD-FRAMES)))
    (when (and handoff-active?
               (not imminent-home-danger?)
               (not in-prism-rebuild-cd?)
               (not (memq 'warp-prism suppressed-units))
               (tech-prereqs-ready? 'warp-prism rdy units r-upgs)
               (> (ledger-open-slot-count ledger 'robotics-facility) 0))
      (define core-protoss-anchors
        (+ (count-equivalent-units units 'immortal)
           (count-equivalent-units units 'colossus)
           (count-equivalent-units units 'disruptor)
           (count-equivalent-units units 'archon)
           (count-equivalent-units units 'high-templar)))
      (define n-wg-tot
        (+ (count-equivalent-structures rdy 'warp-gate)
           (count-equivalent-structures rdy 'gateway)))
      (define wp-node (lookup-sc2-tech-node 'warp-prism))
      (define same-step-prisms
        (for/sum ([rq (in-list (ledger-committed-requests ledger))]
                  #:when (eq? (ledger-request-id rq) 'warp-prism))
          (ledger-request-count rq)))
      (define n-prism
        (exact->inexact (+ live-prism-now same-step-prisms)))
      (when (and wp-node
                 (< n-prism 1.0) ; physics: 1 active Warp Prism saturates Phasing warp-in + pickup role (never queue 2nd/3rd)
                 (>= core-protoss-anchors 2)
                 (>= n-wg-tot 4)
                 (memq 'warp-gate-research r-upgs))
        (define g-harass
          (if (goal-activations? goals)
              (max (goal-activations-push goals) (goal-activations-sweep goals))
              0.45)) ; governor-param: default 0.45 multiprong/sweep activation
        (define multiprong-cohorts
          (clamp-fl (+ 0.85
                       (* 0.30 (max 0.0 (- (exact->inexact r-bases) 2.0)))
                       (* 0.50 g-harass))
                    1.0
                    2.4)) ; physics: 1.0..2.4 concurrent warp-in harass cohorts
        (define robo-combat-share-wp
          (+ (ht-fl comp-mix 'immortal 0.0)
             (ht-fl comp-mix 'colossus 0.0)
             (ht-fl comp-mix 'disruptor 0.0)))
        (define robo-combat-tgt-sup-wp (* robo-combat-share-wp s-army-target))
        (define robo-combat-live-sup-wp
          (+ (* 4.0 (exact->inexact (count-equivalent-units units 'immortal))) ; sc2-constant: 4.0 supply per Immortal
             (* 6.0 (exact->inexact (count-equivalent-units units 'colossus))) ; sc2-constant: 6.0 supply per Colossus
             (* 3.0 (exact->inexact (count-equivalent-units units 'disruptor))))) ; sc2-constant: 3.0 supply per Disruptor
        (define robo-combat-def-sup-wp (max 0.0 (- robo-combat-tgt-sup-wp robo-combat-live-sup-wp)))
        (define robo-combat-def-ratio-wp
          (clamp-fl (/ robo-combat-def-sup-wp (max 8.0 robo-combat-tgt-sup-wp)) 0.0 1.0)) ; physics: active Immortal/Colossus/Disruptor deficit share
        (define open-robos-wp (ledger-open-slot-count ledger 'robotics-facility))
        (define robo-combat-opp-rate-wp
          (if (and (>= robo-combat-def-sup-wp 4.0) ; physics: >= 1 Immortal/Colossus/Disruptor combat deficit competes for Robo slot
                   (<= open-robos-wp 2) ; physics: <= 2 open Robos cannot displace core combat output
                   (or (>= (resource-ledger-avail-gas ledger) 75) ; physics: gas available or flowing for Robo combat units
                       (>= (resource-ledger-g-rate-sec ledger) 1.5)))
              (* 14.0 robo-combat-def-ratio-wp) ; physics: Robo combat displacement shadow price/sec
              0.0))
        (define prism-loss-damp-wp
          (/ 1.0 (+ 1.0 (* 1.35 (exact->inexact total-pr-deaths))))) ; physics: smooth loss-rate damping stops 9-Warp-Prism feeds
        (define raid-demand
          (* prism-loss-damp-wp
             (+ 365.0 (* 28.0 (min 8.0 (exact->inexact (max 0 (- n-wg-tot 3)))))))) ; physics: scales with ready Warp-Gate reinforce power
        (define-values (wp-av-m wp-av-g wp-net-m wp-net-g wp-tau wp-lam-m _wp-lam-g)
          (compute-funding-wait-horizon input #:ledger ledger #:we-plan we-plan))
        (define wp-min (sc2-tech-node-min-cost wp-node))
        (define wp-sup (sc2-tech-node-supply-cost wp-node))
        (define wp-slot-sec (tech-node-slot-duration-sec wp-node))
        (define wp-w-fund
          (funding-discount-weight
           (funding-wait-sec (exact->inexact wp-min) 0.0 wp-av-m wp-av-g wp-net-m wp-net-g)
           wp-tau))
        (define wp-net-val
          (- (* wp-w-fund raid-demand (exp (- (/ n-prism multiprong-cohorts))))
             (+ (* (exact->inexact wp-min) wp-lam-m)
                (* wp-slot-sec (+ 2.55 robo-combat-opp-rate-wp))))) ; physics: 250M * lam_M + 35.7s * (base + combat-deficit) Robo opportunity cost
        (when (and (> wp-net-val 0.0)
                   (>= (ground-cap-rem-supply) wp-sup))
          (ledger-try-commit!
           ledger
           (ledger-request 'warp-prism
                           'counter-comp
                           'T2-macro
                           'train
                           wp-min
                           0
                           wp-sup
                           'robotics-facility
                           wp-slot-sec
                           1
                           #f
                           'warp-prism-marginal-coverage))))))

  (when (and (or defer-infra-behind-open-aa? defer-infra-behind-open-splash?)
             (>= (resource-ledger-avail-min ledger) 150)) ; physics: >= 150M leftover after filling AA/splash slots funds next facility
    (safe-infra-proc comp-mix))

  ;; Law B: Zerg surplus Larva/gas/mineral liquidity flush (`flush-min-reserve = 0` whenever
  ;; `avail_gas >= 150`!). Spend banked gas into `corruptor`/`hydralisk`/`roach` BEFORE `zergling`,
  ;; and never bleed `< 200M` into 0-gas Zerglings while `avail_gas >= 150` and a gas sink is ready!
  (define zerg-still-droning?
    (< workers (- (worker-expand-plan-worker-target we-plan) 2))) ; pro-data: retain 100M Drone buffer while below w*
  (define flush-min-reserve
    (if (and zerg-still-droning?
             (< (resource-ledger-avail-gas ledger) CC-STEP6-MIN-RESERVE-GAS))
        100 ; physics: 2-Drone mineral liquidity reserve only when gas is not banked
        0))
  (define pure-lifted-only?
    (and (or flying-enemy-bldg? suspect-corner-float?)
         (<= enemy-tot-val 1e-6))) ; physics: 0 enemy combat units, only lifted structures remain
  (define ready-gas-larva-sink?
    (ormap (lambda (gu)
             (and (not (memq gu suppressed-units))
                  (tech-prereqs-ready? gu rdy units r-upgs)))
           '(corruptor hydralisk roach mutalisk)))
  (define hold-gas-for-ravager-morph?
    (and (eq? race 'Zerg)
         (>= (ht-fl comp-mix 'ravager 0.0) 0.10) ; governor-param: >= 0.10 Ravager share holds 75G morph gas
         (>= (count-equivalent-units units 'roach) 2) ; physics: >= 2 live Roaches ready to morph into Ravagers
         (< (count-equivalent-units units 'ravager)
            (max 2 (quotient (count-equivalent-units units 'roach) 2)))
         (< (resource-ledger-avail-gas ledger) 75))) ; physics: 75G required to morph 1 Roach -> Ravager
  (define allow-larva-flush?
    (and (not zerg-unpressured-early-drone-phase?) ; physics: < 5:30 unpressured Zerg saturates Drones to 44+ before Larva-flushing army
         (not (and capital-or-heavy-air-active?
                   (not zerg-ground-outnumbered-low-air?) ; physics: W52-P1-5 < 0.70x Zerg ground with < 35% enemy air flushes Larvae freely
                   (or (and ready-gas-aa?
                            (>= (resource-ledger-avail-gas ledger) 50) ; physics: >= 50G funds Hydra/Corruptor/Muta
                            (< (resource-ledger-avail-min ledger) 300)) ; physics: < 300M saves minerals for AA morph
                       (and pure-or-dom-air?
                            (or (< (resource-ledger-avail-min ledger) 500) ; physics: < 500M avoids wasting Larva vs pure air
                                (< (resource-ledger-avail-supply ledger) 12)))))))) ; physics: < 12 free supply preserves cap for AA
  (define larva-flush-min-slots
    (if (>= (resource-ledger-avail-gas ledger) CC-STEP6-MIN-RESERVE-GAS) 1 4)) ; physics: >= 150G gas bank flushes into Hydra/Roach/Corruptor on >= 1 Larva
  (define flush-candidates
    (cond
      [suspect-corner-float?
       (if anti-muta-sat-main?
           '(corruptor hydralisk roach zergling)
           '(corruptor mutalisk hydralisk roach zergling))]
      [(and (not enemy-bio-tank-confirmed?)
            (not zerg-ground-outnumbered-low-air?) ; physics: W52-P1-5 < 0.70x Zerg ground with < 35% air spends Larvae on Hydra/Roach/Ling
            (or capital-or-heavy-air-active? (>= air-share 0.20))) ; physics: >= 20% non-Medivac enemy air prioritizes Corruptor
       '(corruptor hydralisk roach zergling)]
      [else
       '(hydralisk roach zergling)]))
  (define active-gas-harvesting-flush?
    (gas-flow-meaningful?)) ; physics: >= 75G bank or >= 1.2 G/s flow (ignores depleted geyser trickle)
  (define has-t23-tech-flush?
    (let ([lt-fl (live-total-bldg-counts)])
      (for/or ([ts (in-list (case race
                              [(Zerg)    '(lair hive hydralisk-den lurker-den spire greater-spire infestation-pit ultralisk-cavern)]
                              [(Protoss) '(robotics-facility robotics-bay stargate fleet-beacon twilight-council templar-archive dark-shrine)]
                              [else      '(factory starport armory ghost-academy fusion-core)]))])
        (> (count-equivalent-structures lt-fl ts) 0))))
  (define splash-filler-supply-reserve
    (if (and active-gas-harvesting-flush?
             (not (gas-starved-mineral-flush?))
             has-t23-tech-flush?
             (not (and suspect-corner-float? (< ally-flyer-aa-sup 8.0)))
             (> theta-splash 0.0))
        (inexact->exact
         (round (clamp-fl (* theta-splash 0.18 (exact->inexact SC2-MAX-SUPPLY))
                          0.0
                          (* 0.14 (exact->inexact SC2-MAX-SUPPLY))))) ; physics: splash-proportional supply headroom below SC2-MAX-SUPPLY
        0))
  (define (splash-larva-headroom-for open-lv)
    (if (> splash-filler-supply-reserve 0)
        (min open-lv
             (max 1 (inexact->exact
                     (ceiling (* (clamp-fl (* 0.65 theta-splash) 0.0 0.55)
                                 (exact->inexact open-lv)))))) ; physics: keep splash-proportional Larva fraction for gas units
        0))
  (define (active-hive-t3-guard-sym)
    (define (com-cnt sym)
      (for/sum ([rq (in-list (ledger-committed-requests ledger))] #:when (eq? (ledger-request-id rq) sym))
        (ledger-request-count rq)))
    (define (resv-sym? sym)
      (for/or ([rv (in-list (resource-ledger-reservations ledger))])
        (eq? (ledger-request-id (ledger-reservation-req rv)) sym)))
    (and (eq? race 'Zerg)
         (or (not capital-or-heavy-air-active?) zerg-fort-cap-air-endgame-pre?) ; physics: Cannon+Tempest endgame keeps Viper & GreaterSpire guards active
         (or active-gas-harvesting-flush? (>= (resource-ledger-avail-gas ledger) CC-STEP6-MIN-RESERVE-GAS))
         (cond
           [(and (zerg-gas-rich-min-starved?) (zerg-gas-dense-morph-ready-sym))
            (define dm (zerg-gas-dense-morph-ready-sym))
            (and (not (resv-sym? dm)) dm)] ; physics: yield 300M Ultralisk guard to funding-ready gas-dense morph
           [(and (not zerg-fort-cap-air-endgame-pre?)
                 hive-ultra-anchor-ready?
                 (not (zerg-gas-rich-min-starved?))
                 (< (+ (count-equivalent-units units 'ultralisk) (com-cnt 'ultralisk)) 2)
                 (not (resv-sym? 'ultralisk)))
            'ultralisk]
           [(and hive-viper-anchor-ready?
                 (viper-escrow-legal?)
                 (< (+ (count-equivalent-units units 'viper) (com-cnt 'viper)) 2)
                 (not (resv-sym? 'viper)))
            'viper]
           [(and (> (count-equivalent-structures rdy 'hive) 0)
                 (> (count-equivalent-structures rdy 'spire) 0)
                 (= (count-equivalent-structures (live-total-bldg-counts) 'greater-spire) 0)
                 (not (resv-sym? 'greater-spire))
                 (or zerg-hive-broodlord-escalation? (>= (ht-fl comp-mix 'brood-lord 0.0) 0.12)))
            'greater-spire]
           [else #f])))
  (define (above-target-zero-gas-filler-status u-sym u-node)
    (define filler-0g?
      (and u-node (= (sc2-tech-node-gas-cost u-node) 0) (memq u-sym '(zergling zealot marine hellion))))
    (cond
      [(not filler-0g?) (values #f #f 0)]
      [else
       (define-values (tot-cs u-cs)
         (for/fold ([tcs 0.0] [ucs 0.0]) ([cs (in-list (solver-candidate-unit-syms race))])
           (define-values (_m _g us) (unit-cumulative-cost-supply (if (eq? cs 'viking-fighter) 'viking cs)))
           (define eff-us (max 0.5 us))
           (define c-cnt
             (+ (count-equivalent-units units cs)
                (for/sum ([rq (in-list (ledger-committed-requests ledger))] #:when (eq? (ledger-request-id rq) cs))
                  (* (ledger-request-count rq) (sc2-unit-spawn-count cs)))))
           (define c-sup (* eff-us (exact->inexact c-cnt)))
           (values (+ tcs c-sup) (if (eq? cs u-sym) (+ ucs c-sup) ucs))))
       (define w-tgt (ht-fl comp-mix u-sym 0.0))
       (define cur-sh (if (> tot-cs 1e-6) (/ u-cs tot-cs) 0.0))
       (define above? (>= cur-sh (- w-tgt 1e-6)))
       (define tgt-sup (* w-tgt (max tot-cs s-army-target)))
       (define cmd-sup (max 1.0 (exact->inexact (sc2-tech-node-supply-cost u-node))))
       (define to-tgt
         (if above? 0 (max 0 (inexact->exact (floor (/ (max 0.0 (- tgt-sup u-cs)) cmd-sup))))))
       (values #t above? to-tgt)]))
  (define (flush-rem-supply-with-reserve u-sym extra-sup-resv)
    (define eff-resv (max ground-supply-reserve-cnt extra-sup-resv))
    (cond
      [(and (<= extra-sup-resv 0) (exempt-from-ground-supply-cap? u-sym))
       (resource-ledger-avail-supply ledger)]
      [(<= eff-resv 0)
       (resource-ledger-avail-supply ledger)]
      [else
       (let ([com-sup (for/sum ([rq (in-list (ledger-committed-requests ledger))])
                        (ledger-request-supply-cost rq))])
         (max 0 (min (resource-ledger-avail-supply ledger)
                     (- (- SC2-MAX-SUPPLY eff-resv)
                        (+ (inexact->exact (ceiling (macro-step-input-supply-used input))) com-sup)))))]))
  ;; W60-P0-2D (#5188432): In ZvZ once Roach/Hydra/Lurker tech is online and enemy fields
  ;; >= 8 Roaches+Ravagers+Hydras or >= 2 Lurkers, block Larva/high-bank Zergling dumps while gas flows.
  (define zvz-enemy-rhl-anti-ling-main?
    (and (eq? race 'Zerg)
         (eq? enemy-race 'Zerg)
         (> (+ (count-equivalent-structures rdy 'roach-warren)
               (count-equivalent-structures rdy 'hydralisk-den)
               (count-equivalent-structures rdy 'lurker-den))
            0) ; physics: preserve < 5:00 Ling/Bane defense before RoachWarren/HydraDen/LurkerDen ready
         (or (>= enemy-roach-hydra-cnt-main 8.0) ; physics: >= 8 Roaches+Ravagers+Hydras shred 35-HP Zerglings (#5188432)
             (>= enemy-lurker-cnt-main 2.0)))) ; physics: >= 2 burrowed Lurkers vaporize melee Zerglings
  (when (and (eq? race 'Zerg)
             handoff-active?
             allow-larva-flush?
             (>= (ledger-open-slot-count ledger 'larva) larva-flush-min-slots))
    (for ([flush-u (in-list flush-candidates)]
          #:when (and (not (memq flush-u suppressed-units))
                      (not (and (eq? flush-u 'mutalisk) anti-muta-sat-main?))
                      (not (and (eq? flush-u 'roach)
                                (or zvt-heavy-tank-roach-cap-main? ; physics: W61-P0-2A stop Larva-flushing Roaches into >= 8 Siege Tanks once Lair+ online (#5188636)
                                    zvp-anti-immortal-roach-block-main?))) ; physics: W61-P0-2B stop Larva-flushing Roaches into >= 4 Immortals once Hydra/Lurker/Spire ready (#5188649)
                      (not (and (eq? flush-u 'zergling)
                                (or (and zerg-fort-cap-air-endgame-pre?
                                         (< (ht-fl comp-mix 'zergling 0.0) 0.05)) ; physics: stop feeding Zerglings into >= 6 Cannons + capital air past 8:00
                                    (and zvp-anti-splash-ling-block-main?
                                         ready-gas-larva-sink?
                                         (or (< (resource-ledger-avail-min ledger) 900) ; physics: W61-P0-2B < 900M avoids dumping Larvae into Zerglings vs ZvP Archon/Colossus/Immortal (#5188712)
                                             (>= (resource-ledger-avail-gas ledger) 50))) ; physics: >= 50G routes Larvae to Hydralisks/Lurkers/Corruptors
                                    (and zvz-enemy-rhl-anti-ling-main?
                                         ready-gas-larva-sink?
                                         (not (and (< (resource-ledger-g-rate-sec ledger) 0.5) ; physics: W62-P0-2C block ZvZ Larva Zergling flushes whenever gas flows (#5189241)
                                                   (>= (resource-ledger-avail-min ledger) 1500)))) ; physics: only permit mineral overflow if 0 gas income & >= 1500M bank
                                    (and (>= enemy-pf-cnt-pre 1.0)
                                         ready-gas-larva-sink?
                                         (or (< (resource-ledger-avail-min ledger) 900) ; physics: <900M avoids dumping Larvae into Zerglings vs PF while Roach/Hydra ready
                                             (>= (resource-ledger-avail-gas ledger) 75)) ; physics: >=900M with <75G gas-starved overflow drains excess minerals cleanly
                                         (< (ht-fl comp-mix 'zergling 0.0) 0.08))))) ; physics: stop dumping Larvae into Zerglings vs Planetary Fortress when Roach/Hydra ready
                      (or (not (eq? flush-u 'corruptor))
                          (< (count-equivalent-units units 'corruptor) corruptor-max-cnt))
                      (or (not pure-lifted-only?)
                          (if suspect-corner-float?
                              (mobile-air-hunter-unit? flush-u)
                              (weapon-aa-combat-unit? flush-u)))
                      (not (and hold-gas-for-ravager-morph?
                                (> (sc2-tech-node-gas-cost (lookup-sc2-tech-node flush-u)) 0)))
                      (not (and (eq? flush-u 'zergling)
                                (or ready-gas-larva-sink? hive-ultra-anchor-ready?)
                                (>= (resource-ledger-avail-gas ledger) CC-STEP6-MIN-RESERVE-GAS)
                                (< (resource-ledger-avail-min ledger)
                                   (if hive-ultra-anchor-ready? 300 200)))) ; physics: < 300M holds Ultralisk minerals (or < 200M for Larva gas sinks)
                      (tech-prereqs-ready? flush-u rdy units r-upgs)))
      (define fn (lookup-sc2-tech-node flush-u))
      (define g-sym-lf (active-hive-t3-guard-sym))
      (define g-nd-lf (and g-sym-lf (not (eq? flush-u g-sym-lf)) (lookup-sc2-tech-node g-sym-lf)))
      (define hive-gas-guard (if g-nd-lf (sc2-tech-node-gas-cost g-nd-lf) 0))
      (define hive-min-guard (if g-nd-lf (sc2-tech-node-min-cost g-nd-lf) 0))
      (define hive-sup-guard (if g-nd-lf (sc2-tech-node-supply-cost g-nd-lf) 0))
      (define hive-lv-guard
        (if (and g-nd-lf (eq? (sc2-tech-node-producer-slot g-nd-lf) 'larva)) 1 0))
      (define-values (fl-0g? fl-above? fl-to-tgt)
        (above-target-zero-gas-filler-status flush-u fn))
      (define lv-open0 (ledger-open-slot-count ledger 'larva))
      (define lv-base
        (max 0 (- (if (eq? flush-u 'corruptor)
                      (min lv-open0 (max 0 (- corruptor-max-cnt (count-equivalent-units units 'corruptor))))
                      lv-open0)
                  hive-lv-guard)))
      (define splash-min-hold
        (if (and fl-0g? fl-above? (> splash-filler-supply-reserve 0) ready-gas-larva-sink?)
            (inexact->exact (round (* theta-splash 550.0))) ; physics: splash-proportional mineral buffer avoids sub-600M 0G Ling bleed
            0))
      (define eff-avail-m
        (max 0 (- (resource-ledger-avail-min ledger)
                  (max flush-min-reserve (+ hive-min-guard splash-min-hold)))))
      (define max-m0 (quotient eff-avail-m (max 1 (sc2-tech-node-min-cost fn))))
      (define max-m
        (if (and (eq? flush-u 'hydralisk)
                 (not pure-lifted-only?)
                 (>= lv-base 6) ; physics: >= 6 banked Larvae with tight minerals shares budget with Roach/Ling
                 (< eff-avail-m (* 60 lv-base)) ; physics: < 60M per Larva cannot fill wave on 100M Hydras alone
                 (< (resource-ledger-avail-gas ledger) 350)) ; physics: >= 350G overflow spends 100% into Hydralisk
            (quotient max-m0 2)
            max-m0))
      (define max-g (if (> (sc2-tech-node-gas-cost fn) 0)
                        (quotient (max 0 (- (resource-ledger-avail-gas ledger) hive-gas-guard))
                                  (sc2-tech-node-gas-cost fn))
                        lv-base))
      (define f-sup-cost (sc2-tech-node-supply-cost fn))
      (define base-max-s
        (if (> f-sup-cost 0)
            (quotient (flush-rem-supply-with-reserve flush-u hive-sup-guard) f-sup-cost)
            lv-base))
      (define fb
        (if (and fl-0g? (> splash-filler-supply-reserve 0))
            (let* ([below-b (min lv-base max-m max-g base-max-s fl-to-tgt)]
                   [above-lv (max 0 (- lv-open0 (max hive-lv-guard (splash-larva-headroom-for lv-open0))))]
                   [above-s (if (> f-sup-cost 0)
                                (quotient (flush-rem-supply-with-reserve flush-u (max hive-sup-guard splash-filler-supply-reserve))
                                          f-sup-cost)
                                above-lv)])
              (max below-b (min above-lv max-m max-g above-s)))
            (min lv-base max-m max-g base-max-s)))
      (when (> fb 0)
        (define freq
          (ledger-request flush-u
                          'counter-comp
                          'T3-scaling
                          'train
                          (* fb (sc2-tech-node-min-cost fn))
                          (* fb (sc2-tech-node-gas-cost fn))
                          (* fb (sc2-tech-node-supply-cost fn))
                          'larva
                          (tech-node-slot-duration-sec fn)
                          fb
                          #f
                          'zerg-larva-flush))
        (ledger-try-commit! ledger freq))))

  ;; Pro Scouting Parity: Terran Sensor Tower (1 at natural/3rd flank once >= 3 bases + EngineeringBay + >= 420s
  ;; with comfortable bank; up to 2 at >= 5 bases) providing 30t passive radar coverage with 0 APM.
  (when (and (eq? race 'Terran)
             handoff-active?
             (not (eq? posture 'defend-worker-rush))
             (not imminent-home-danger?)
             (>= r-bases 3) ; pro-data: >= 3 ready Terran bases unlocks Sensor Tower flank radar
             (>= frame 9408) ; pro-data: >= 420.0s (7:00) midgame Sensor Tower window
             (> (count-equivalent-structures rdy 'engineering-bay) 0)
             (>= (resource-ledger-avail-min ledger) 250) ; physics: 100M Sensor Tower + 150M combat buffer
             (>= (resource-ledger-avail-gas ledger) 100) ; physics: 50G Sensor Tower + 50G tech buffer
             (tech-prereqs-ready? 'sensor-tower rdy units r-upgs))
    (define same-step-st
      (for/sum ([rq (in-list (ledger-committed-requests ledger))]
                #:when (eq? (ledger-request-id rq) 'sensor-tower))
        (ledger-request-count rq)))
    (define have-st (+ (count-equivalent-structures (live-total-bldg-counts) 'sensor-tower) same-step-st))
    (define desired-st
      (if (and (>= r-bases 5)
               (>= (resource-ledger-avail-min ledger) 600) ; physics: >= 600M bank supports 2nd flank Sensor Tower
               (>= (resource-ledger-avail-gas ledger) 250)) ; physics: >= 250G bank supports 2nd flank Sensor Tower
          2 1)) ; pro-data: 1 Sensor Tower at 3-4 bases, up to 2 at >= 5 bases
    (when (< have-st desired-st)
      (define st-node (lookup-sc2-tech-node 'sensor-tower))
      (define anchors-st (macro-step-input-anchors-xy input))
      (define st-hint-xy
        (and (hash? anchors-st)
             (or (hash-ref anchors-st 'third #f)
                 (hash-ref anchors-st 'natural #f)
                 (hash-ref anchors-st 'wall #f))))
      (when st-node
        (ledger-try-commit!
         ledger
         (ledger-request 'sensor-tower
                         'counter-comp
                         'T2-macro
                         'build
                         (sc2-tech-node-min-cost st-node)
                         (sc2-tech-node-gas-cost st-node)
                         0
                         'worker
                         0.0
                         1
                         st-hint-xy
                         'terran-sensor-tower-radar)))))

  ;; All-Race High-Bank Siege-Breaker & Zero-Idle-Bank Flush (`>= 800M` Protoss / `>= 1200M` T/Z, `< 194` supply):
  ;; Eliminates `PROD_IDLE_BANK_FREEZE` when `cap-air-latched?` is active at `0G` (#5172450), breaks
  ;; Protoss 71s bank-freeze at 800..1405M (#5186469) by flushing open Gateways/WarpGates/Robo/Stargate,
  ;; and converts late-game `1.8k..10kM` mineral banks (#5173103) into maxed siege-breaker armies!
  (define protoss-800m-flush-active?
    (and (eq? race 'Protoss)
         (>= (resource-ledger-avail-min ledger) 800))) ; physics: W53-P0-1 >= 800M Protoss surplus flushes open Gateway/WarpGate/Robo/Stargate slots
  (when (and handoff-active?
             (or (not pure-lifted-only?) suspect-corner-float?)
             (< (macro-step-input-supply-used input)
                (if (or (and suspect-corner-float? (< ally-flyer-aa-sup 8.0))
                        hive-ultra-anchor-ready?)
                    SC2-MAX-SUPPLY
                    194)) ; physics: < 194 supply leaves maxout cycling headroom (or < 200 for air hunters / Ultralisk anchor)
             (or protoss-800m-flush-active?
                 (>= (resource-ledger-avail-min ledger) 1200))) ; physics: >= 1200M post-Step-6 surplus flushes open queues
    (define base-bank-flush-units
      (case race
        [(Protoss) '(tempest carrier colossus immortal high-templar archon void-ray stalker zealot)]
        [(Terran)  '(battlecruiser thor siege-tank liberator viking-fighter marauder marine hellion)]
        [else      '(ultralisk brood-lord corruptor mutalisk hydralisk roach zergling)]))
    (define flush-capital-gas-ok?
      (>= (resource-ledger-avail-gas ledger) CC-HIGH-BANK-CAPITAL-GAS-MIN))
    (define (bank-flush-prio u)
      (+ (ht-fl comp-mix u 0.0)
         (if (and flush-capital-gas-ok? (memq u CC-SIEGE-BREAKER-CAPITAL-SYMS))
             0.45 ; physics: >= 400G prioritizes unlocked siege-breaker/capital slots ahead of 0G T1 filler
             0.0)))
    (define bank-flush-units
      (sort base-bank-flush-units
            (lambda (a b)
              (> (bank-flush-prio a) (bank-flush-prio b)))))
    (define has-expand-resv-hb?
      (for/or ([rv (in-list (resource-ledger-reservations ledger))])
        (eq? (ledger-request-action-kind (ledger-reservation-req rv)) 'expand)))
    (for ([bu (in-list bank-flush-units)]
          #:when (and (not (memq bu suppressed-units))
                      (not (and (eq? bu 'high-templar)
                                (or (not psi-storm-75-ready?)
                                    (>= (count-equivalent-units units 'high-templar) 8)))) ; physics: flush HT only when Storm >= 75% & below standing Archon merge cap
                      (not (and (eq? bu 'void-ray) (or pvt-cvw-mech-main? pvp-zero-void-ray-main?))) ; physics: W57-P1-4 + W58-P0-3C(iii) never flush Void Rays vs CVW Mech or PvP Tempests/Stalkers
                      (not (and (eq? bu 'battlecruiser)
                                (or protoss-anti-bc-heavy?
                                    (and terran-heavy-cap-air-main? (>= enemy-tempest-cnt-main 3.0)) ; physics: W57-P0-1 never flush BCs into >= 3 anti-Massive Tempests
                                    (and (eq? enemy-race 'Protoss) (eq? posture 'anti-turtle))))) ; physics: W52-P0-1 never flush BCs into Protoss Feedback/Stalker/Tempest/VoidRay
                      (not (and (eq? bu 'mutalisk) anti-muta-sat-main?))
                      (not (and (eq? bu 'roach)
                                (or zvt-heavy-tank-roach-cap-main? ; physics: W61-P0-2A stop high-bank flushing Roaches into >= 8 Siege Tanks once Lair+ online (#5188636)
                                    zvp-anti-immortal-roach-block-main?))) ; physics: W61-P0-2B stop high-bank flushing Roaches into >= 4 Immortals once Hydra/Lurker/Spire ready (#5188649)
                      (not (and (eq? bu 'zergling)
                                (or (and zerg-fort-cap-air-endgame-pre?
                                         (< (ht-fl comp-mix 'zergling 0.0) 0.05)) ; physics: stop dumping banked minerals into Zerglings vs Cannon+Tempest walls
                                    (and zvp-anti-splash-ling-block-main?
                                         ready-gas-larva-sink?
                                         (>= (resource-ledger-avail-gas ledger) 50)) ; physics: W61-P0-2B >= 50G avoids dumping Zerglings into ZvP Archon/Colossus/Immortal (#5188712)
                                    (and zvz-enemy-rhl-anti-ling-main?
                                         ready-gas-larva-sink?
                                         (not (and (< (resource-ledger-g-rate-sec ledger) 0.5) ; physics: W62-P0-2C block ZvZ mineral-dump Zergling flushes whenever gas flows (#5189241)
                                                   (>= (resource-ledger-avail-min ledger) 1500)))) ; physics: only permit mineral overflow if 0 gas income & >= 1500M bank
                                    (and (>= enemy-pf-cnt-pre 1.0)
                                         ready-gas-larva-sink?
                                         (< (ht-fl comp-mix 'zergling 0.0) 0.08))))) ; physics: stop dumping banked minerals into Zerglings vs Planetary Fortress
                      (or (not (eq? bu 'corruptor))
                          (< (count-equivalent-units units 'corruptor) corruptor-max-cnt))
                      (or (not (memq bu '(viking viking-fighter)))
                          (and (not terran-aa-parity-met?)
                               (not terran-cap-air-vik-parity-met-main?) ; physics: W62-P0-2B cap live Vikings at 1.35x cap-air + 0.50x Phoenix parity
                               (< ally-viking-sup-main (- viking-target-sup-cap-main 0.5)))) ; physics: continuous supply-proportional Viking cap
                      (or (not (eq? bu 'oracle))
                          (< (* 3.0 (exact->inexact live-oracles-main)) (- oracle-target-sup-main 1.5))) ; physics: continuous diminishing Oracle cap
                      (or (not pure-lifted-only?) (mobile-air-hunter-unit? bu))
                      (>= (resource-ledger-avail-min ledger)
                          (if (and protoss-800m-flush-active? (not has-expand-resv-hb?)) 250 400)) ; physics: retain >= 250..400M expansion/infra floor
                      (> (if (exempt-from-ground-supply-cap? bu)
                             (resource-ledger-avail-supply ledger)
                             (ground-cap-rem-supply))
                         0)
                      (tech-prereqs-ready? bu rdy units r-upgs)))
      (define bn (lookup-sc2-tech-node bu))
      (when (and bn
                 (or (<= (step-cmd-gas-cost bu bn) 100) ; physics: <= 100G mineral-flush units always eligible
                     (and protoss-800m-flush-active?
                          (eq? bu 'high-templar)
                          (>= (resource-ledger-avail-gas ledger) 150)) ; sc2-constant: 150G High Templar flush on >= 800M bank
                     (>= (ht-fl comp-mix bu 0.0) 0.02) ; governor-param: > 100G capital units with active comp-mix demand
                     (and (memq bu CC-SIEGE-BREAKER-CAPITAL-SYMS)
                          (>= (resource-ledger-avail-gas ledger) CC-HIGH-BANK-CAPITAL-GAS-MIN)))) ; physics: >= 400G unlocks >100G siege-breaker/capital flush
        (define bslot (resolve-producer-slot-for-node ledger bu))
        (define b-open0
          (if (and (hash-ref techlab-demanded-slots bslot #f)
                   (not (memq bslot (sc2-tech-node-prereqs bn))))
              0
              (ledger-open-slot-count ledger bslot)))
        (define b-open
          (if (and (eq? bu 'archon)
                   (eq? bslot 'high-templar)
                   (or psi-storm-75-ready? (>= enemy-tank-cnt-main 4.0)))
              (let* ([ht-keep (max (if psi-storm-75-ready? 2 0)
                                   (inexact->exact (floor (/ (* (ht-fl comp-mix 'high-templar 0.0) s-army-target) 2.0))))]
                     [live-ht (count-equivalent-units units 'high-templar)])
                (max 0 (- b-open0 (min live-ht ht-keep))))
              b-open0))
        (define u-per-cmd (if (and (eq? bu 'archon) (eq? bslot 'high-templar)) 2 1))
        (define max-s-cmds0 (quotient b-open u-per-cmd))
        (define max-s-cmds
          (cond
            [(eq? bu 'corruptor)
             (min max-s-cmds0 (max 0 (- corruptor-max-cnt (count-equivalent-units units 'corruptor))))]
            [(memq bu '(viking viking-fighter))
             (min max-s-cmds0
                  (if (or terran-aa-parity-met? terran-cap-air-vik-parity-met-main?)
                      0
                      (max 0 (inexact->exact (ceiling (/ (max 0.0 (- viking-target-sup-cap-main ally-viking-sup-main)) 2.0))))))]
            [else max-s-cmds0]))
        (when (> max-s-cmds 0)
          (define bm (step-cmd-min-cost bu bn))
          (define bg (step-cmd-gas-cost bu bn))
          (define bs (step-cmd-supply-cost bu bn))
          (define g-sym-hb (active-hive-t3-guard-sym))
          (define g-nd-hb (and g-sym-hb (not (eq? bu g-sym-hb)) (lookup-sc2-tech-node g-sym-hb)))
          (define hb-gas-guard (if g-nd-hb (sc2-tech-node-gas-cost g-nd-hb) 0))
          (define hb-min-guard (if g-nd-hb (sc2-tech-node-min-cost g-nd-hb) 0))
          (define hb-sup-guard (if g-nd-hb (sc2-tech-node-supply-cost g-nd-hb) 0))
          (define hb-lv-guard
            (if (and g-nd-hb (eq? bslot 'larva) (eq? (sc2-tech-node-producer-slot g-nd-hb) 'larva)) 1 0))
          (define-values (hb-0g? _hb-above? hb-to-tgt)
            (above-target-zero-gas-filler-status bu bn))
          (define base-s-cmds (max 0 (- max-s-cmds hb-lv-guard)))
          (define eff-min-floor-hb
            (cond
              [(and g-sym-hb (eq? bu g-sym-hb)) 0]
              [(and protoss-800m-flush-active? (not has-expand-resv-hb?)) 200] ; physics: W53-P0-1 Protoss >=800M flushes excess minerals down to 200M buffer
              [else (max 300 hb-min-guard)]))
          (define aff-m
            (if (> bm 0)
                (quotient (max 0 (- (resource-ledger-avail-min ledger) eff-min-floor-hb)) bm)
                base-s-cmds))
          (define aff-g
            (if (> bg 0)
                (quotient (max 0 (- (resource-ledger-avail-gas ledger) hb-gas-guard)) bg)
                base-s-cmds))
          (define base-aff-s
            (if (> bs 0)
                (quotient (flush-rem-supply-with-reserve bu hb-sup-guard) bs)
                base-s-cmds))
          (define protoss-low-gas-min-flush?
            (and protoss-800m-flush-active?
                 (eq? bu 'zealot)
                 (< (resource-ledger-avail-gas ledger) 150))) ; physics: low-gas >=800M Protoss bank flushes idle WarpGates into Zealots
          (define bcnt
            (if (and hb-0g? (> splash-filler-supply-reserve 0) (not protoss-low-gas-min-flush?))
                (let* ([below-hb (min base-s-cmds aff-m aff-g base-aff-s hb-to-tgt)]
                       [above-cmds
                        (if (eq? bslot 'larva)
                            (max 0 (- max-s-cmds (max hb-lv-guard (splash-larva-headroom-for b-open))))
                            base-s-cmds)]
                       [above-hb-s
                        (if (> bs 0)
                            (quotient (flush-rem-supply-with-reserve bu (max hb-sup-guard splash-filler-supply-reserve))
                                      bs)
                            above-cmds)])
                  (max below-hb (min above-cmds aff-m aff-g above-hb-s)))
                (min base-s-cmds aff-m aff-g base-aff-s)))
          (when (> bcnt 0)
            (define breq
              (ledger-request bu
                              'counter-comp
                              'T3-scaling
                              (tech-node-action-kind bn)
                              (* bcnt bm)
                              (* bcnt bg)
                              (* bcnt bs)
                              bslot
                              (tech-node-slot-duration-sec bn)
                              bcnt
                              #f
                              'high-bank-army-flush))
            (ledger-try-commit! ledger breq))))))

  ;; Frontier / choke / outer-base static anchor builds AFTER active combat unit queues/Larvae AND
  ;; high-bank army flushes are fed (`W54-P0-4A`: protoss-800m-flush-active? NEVER dumps minerals into static def!).
  (try-build-outer-base-static-anchors!)
  (try-build-choke-static-anchor!)

  ;; If P/T deferred worker training during an acute in-base rush, spend any post-defender/Bunker
  ;; mineral surplus (`>= 100M`) on disjoint TownHall worker training now!
  (when (and (memq race '(Terran Protoss))
             (procedure? worker-train-thunk)
             (not (worker-expand-plan-pt-workers-committed? we-plan))
             (>= (resource-ledger-avail-min ledger) 100)) ; physics: >= 100M post-defender surplus funds SCV/Probe
    (worker-train-thunk))

  (counter-comp-outcome
   comp-mix
   cloak-risk
   (reverse promoted-tech-rev)
   (reverse scheduled-upgs-rev)
   early-desired-addons))
