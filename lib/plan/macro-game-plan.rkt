#lang racket/base

;; =============================================================================
;; Declarative Pro-Backed Macro Game Plan (Loop 88A)
;;
;; Pure declarative layer: states WHAT we want given Pro-corpus matchup curves
;; (`lib/plan/pro-curves.rkt`), all 7 calibrated Opponent World Model dimensions
;; (`lib/opponent-world-model.rkt`), live threat/scouting, and optional Version C
;; cheese specification (`lib/build-orders/cheese.rkt`).
;;
;; Contains ZERO escrow floors, ZERO bank cutoffs, and ZERO `ignores-escrow`
;; workarounds: those decisions belong strictly to `lib/econ/escrow-engine.rkt`.
;; =============================================================================

(require racket/list
         racket/match
         racket/math
         "pro-curves.rkt"
         "situational-counter.rkt"
         (only-in "endgame-supply-cycling.rkt"
                  SC2-ENDGAME-TRIM-MIN-SUPPLY
                  SC2-ENDGAME-TRIM-MIN-BASES
                  SC2-ENDGAME-PRE-EXPAND-MINERALS
                  SC2-ENDGAME-CYCLING-MIN-SUPPLY
                  SC2-ENDGAME-HALF-DEPLETE-EXPAND-PRIO
                  SC2-ENDGAME-ORTHO-HINT-MIN-SUPPLY
                  race-townhall-half-deplete-lead-sec
                  compute-endgame-worker-cap
                  plan-endgame-split-map-goals
                  endgame-split-map-plan-goal-specs
                  endgame-goal-spec-id
                  endgame-goal-spec-track
                  endgame-goal-spec-kind
                  endgame-goal-spec-target-count
                  endgame-goal-spec-priority
                  endgame-goal-spec-reason
                  evaluate-maxout-supply-cycling
                  suppress-low-density-t1-filler?)
         "../sc2-common.rkt"
         "../sc2-game-constants.rkt"
         "../build-orders.rkt"
         "../build-orders/cheese.rkt"
         "../econ-ledger.rkt"
         "../opponent-world-model.rkt")

(provide (struct-out macro-game-plan)
         build-macro-game-plan
         compute-target-comp-mix
         comp-mix->tech-roots
         compute-owm-arrival-safety-floor
         post-pressure-third-base-rebound-ready?
         scenario-weights-has-defensive-lock?
         derive-post-pressure-third-base-rebound?
         extract-third-base-progress
         third-base-vespene-ramp-ready?
         third-base-vespene-ramp-target-geysers
         macro-game-plan-desired-addons
         macro-game-plan-comp-weight
         macro-game-plan-tier-for-category
         (struct-out plan-goal-node)
         (struct-out dynamic-macro-plan)
         enemy-wall-assessment-static-defense-count
         enemy-wall-assessment->open?
         protoss-unwalled-adept-target
         reproject-sw-build-action-symmetric
         tech-node->action
         counts-ht->obs-pairs
         (struct-out plan-synth-ops)
         (struct-out plan-synth-input)
         synthesize-plan-goal-specs
         (rename-out [*brain-sym-norm-ht* SC2-BRAIN-SYM-NORM-HT]
                     [pro-min-workers-for-next-gas-bldg mgp-pro-min-workers-gas]
                     [min-workers-for-next-gas-bldg mgp-min-workers-gas])
         normalize-cheese-bo-sym
         cheese-spec-allowed-sym-hash
         mineral-starved-extra-geyser-suppressed?
         zerg-anti-tank-ravager-target
         terran-anti-mass-reaper-deficit?
         counter-role-exempt-from-suppression?
         enemy-surplus-queen-combat-cnt
         enemy-psionic-or-sustain-caster-cnt
         enemy-sustained-bio-caster-ground?
         enemy-high-sustain-ground-mass?
         terran-anti-sustain-ghost-target
         protoss-anti-armored-rush-robo-ready?
         enemy-pure-outranging-kiter-air?
         one-base-oversaturated-hold-release?
         two-base-oversaturated-third-due?)

(struct macro-game-plan
  (race                        ;; 'Protoss | 'Terran | 'Zerg
   enemy-race                  ;; 'Protoss | 'Terran | 'Zerg | 'Random | 'Unknown
   frame                       ;; exact-nonnegative-integer
   posture                     ;; 'defend-rush | 'counter-timing | 'macro-expand | 'anti-turtle | 'cheese-commit
   worker-target-cap           ;; exact-nonnegative-integer
   pro-worker-target           ;; flonum (interpolated from pro-curves.rkt)
   target-bases                ;; exact-positive-integer
   target-gas-geysers          ;; exact-nonnegative-integer
   army-parity-floor           ;; flonum (applies to ALL 3 races)
   army-deficit?               ;; boolean
   upgrade-catchup-urgent?     ;; boolean (driven by OWM/mirror upgrade delta)
   tech-defense-urgent?        ;; boolean (driven by OWM hidden-gas-tech-risk? / unaccounted-gas)
   expand-urgency              ;; flonum in [0.0, 2.0]
   comp-mix                    ;; immutable hasheq: unit-sym -> weight (sum ~ 1.0)
   desired-factory-techlab?    ;; boolean (goal-driven Terran addon target)
   desired-starport-techlab?   ;; boolean (goal-driven Terran addon target)
   desired-factory-techlab-cnt ;; exact-nonnegative-integer
   desired-starport-techlab-cnt;; exact-nonnegative-integer
   desired-tech-roots          ;; list of prerequisite/tech symbols required by comp-mix
   owm-signals-used            ;; immutable hasheq summarizing all 7 OWM dimensions read
   cheese-active?)             ;; boolean
  #:transparent)

(define *brain-sym-norm-ht*
  (hasheq
   'shield-wall                      'combat-shield
   'punisher-grenades                'concussive-shells
   'blink-tech                       'blink
   'adept-piercing-attack            'resonating-glaives
   'observer-gravitic-booster        'gravitic-booster
   'gravitic-boosters                'gravitic-booster
   'high-capacity-barrels            'infernal-pre-igniter
   'infernal-preigniter              'infernal-pre-igniter
   'drill-claws                      'drilling-claws
   'zerg-ling-metabolic-boost        'metabolic-boost
   'protoss-air-weapons-level-1      'protoss-air-weapons-1
   'protoss-air-weapons-level-2      'protoss-air-weapons-2
   'protoss-air-weapons-level-3      'protoss-air-weapons-3
   'protoss-air-armor-level-1        'protoss-air-armor-1
   'protoss-air-armor-level-2        'protoss-air-armor-2
   'protoss-air-armor-level-3        'protoss-air-armor-3
   'protoss-air-armors-1             'protoss-air-armor-1
   'protoss-air-armors-2             'protoss-air-armor-2
   'protoss-air-armors-3             'protoss-air-armor-3
   'cyclone-lock-on-damage-upgrade   'cyclone-lock-on-damage
   'mag-field-accelerator            'cyclone-lock-on-damage
   'viking                           'viking-fighter
   'viking-assault                   'viking-fighter
   'siege-tank-sieged                'siege-tank
   'widow-mine-burrowed              'widow-mine
   'thor-ap                          'thor
   'liberator-ag                     'liberator
   'broodlord                        'brood-lord
   'voidray                          'void-ray
   'lurker-mp                        'lurker
   'lurker-burrowed                  'lurker
   'lurker-mp-burrowed               'lurker
   'overseer-siege-mode              'overseer
   'overlord-cocoon                  'overseer
   'transport-overlord-cocoon        'overlord-transport
   'lurker-den-mp                    'lurker-den
   'robotics-support-bay             'robotics-bay
   'templar-archives                 'templar-archive
   'barracks-tech-lab                'barracks-techlab
   'factory-tech-lab                 'factory-techlab
   'starport-tech-lab                'starport-techlab
   'zergling-movementspeed           'metabolic-boost
   'centrifugal-hooks                'centrifical-hooks
   'cloaking-field                   'banshee-cloak
   'research-interference-matrix     'interference-matrix
   'adrenal-glands                   'zergling-attackspeed
   'warpgate-research                'warp-gate-research
   'melee-attacks-1                  'zerg-melee-weapons-1
   'melee-attacks-2                  'zerg-melee-weapons-2
   'melee-attacks-3                  'zerg-melee-weapons-3
   'missile-attacks-1                'zerg-missile-weapons-1
   'missile-attacks-2                'zerg-missile-weapons-2
   'missile-attacks-3                'zerg-missile-weapons-3
   'ground-carapace-1                'zerg-ground-armor-1
   'ground-carapace-2                'zerg-ground-armor-2
   'ground-carapace-3                'zerg-ground-armor-3
   'infantry-weapons-1               'terran-infantry-weapons-1
   'infantry-weapons-2               'terran-infantry-weapons-2
   'infantry-weapons-3               'terran-infantry-weapons-3
   'infantry-armor-1                 'terran-infantry-armor-1
   'infantry-armor-2                 'terran-infantry-armor-2
   'infantry-armor-3                 'terran-infantry-armor-3
   'ground-weapons-1                 'protoss-ground-weapons-1
   'ground-weapons-2                 'protoss-ground-weapons-2
   'ground-weapons-3                 'protoss-ground-weapons-3
   'ground-armor-1                   'protoss-ground-armor-1
   'ground-armor-2                   'protoss-ground-armor-2
   'ground-armor-3                   'protoss-ground-armor-3
   'shields-1                        'protoss-shields-1
   'shields-2                        'protoss-shields-2
   'shields-3                        'protoss-shields-3
   'zerg-flyer-armors-1              'zerg-flyer-armor-1
   'zerg-flyer-armors-2              'zerg-flyer-armor-2
   'zerg-flyer-armors-3              'zerg-flyer-armor-3
   'zerg-flyer-carapace-1            'zerg-flyer-armor-1
   'zerg-flyer-carapace-2            'zerg-flyer-armor-2
   'zerg-flyer-carapace-3            'zerg-flyer-armor-3
   'terran-vehicle-and-ship-armors-1 'terran-vehicle-and-ship-plating-1
   'terran-vehicle-and-ship-armors-2 'terran-vehicle-and-ship-plating-2
   'terran-vehicle-and-ship-armors-3 'terran-vehicle-and-ship-plating-3
   'vehicle-weapons-1                'terran-vehicle-weapons-1
   'vehicle-weapons-2                'terran-vehicle-weapons-2
   'vehicle-weapons-3                'terran-vehicle-weapons-3
   'psionic-storm                    'psi-storm
   'shadow-stride                    'shadow-strike
   'overlord-speed                   'pneumatized-carapace
   'lurker-range                     'seismic-spines
   'hellion-tank                     'hellbat
   'creeping-queen                   'queen))

(define (normalize-brain-sym sym)
  (hash-ref *brain-sym-norm-ht* sym sym))

(define (same-brain-sym? a b)
  (and (symbol? a)
       (symbol? b)
       (eq? (hash-ref *brain-sym-norm-ht* a a)
            (hash-ref *brain-sym-norm-ht* b b))))

(define SC2-EXTRA-GEYSER-SUPPRESS-MIN-GEYSERS 2)    ; pro-data: 2-geyser baseline before mineral-starved geyser cap
(define SC2-EXTRA-GEYSER-SUPPRESS-MINERALS    135)  ; pro-data: <135M mineral-starved extra-geyser gate
(define SC2-EXTRA-GEYSER-SUPPRESS-GAS         260)  ; pro-data: >=260G surplus gas extra-geyser gate
(define SC2-ANTI-MASS-REAPER-MAX-FRAME        9000) ; pro-data: <9000f (~6:42) early/mid TvT mass-Reaper window
(define SC2-ANTI-MASS-REAPER-MIN-ENEMY        4)    ; pro-data: >=4 enemy Reapers mass-Reaper threshold
(define SC2-ANTI-MASS-REAPER-COUNTER-RATIO    0.65) ; physics: (hellion + marauder + 2*tank) < 0.65 * reapers deficit

(define (mineral-starved-extra-geyser-suppressed? cur-geysers minerals gas)
  (and (real? cur-geysers) (>= cur-geysers SC2-EXTRA-GEYSER-SUPPRESS-MIN-GEYSERS) ; pro-data: suppress geysers beyond 2
       (real? minerals) (< minerals SC2-EXTRA-GEYSER-SUPPRESS-MINERALS) ; pro-data: <135M mineral-starved
       (real? gas) (>= gas SC2-EXTRA-GEYSER-SUPPRESS-GAS))) ; pro-data: >=260G gas surplus

(define (zerg-anti-tank-ravager-target enemy-tanks)
  (if (and (real? enemy-tanks) (>= enemy-tanks 2)) ; pro-data: >=2 enemy Siege Tanks trigger Corrosive Bile Ravagers
      (min 7 (max 3 (+ (inexact->exact (floor enemy-tanks)) 1))) ; physics: 3..7 Ravagers (3 Biles 1-cycle sieged Tank at 9t range)
      0)) ; governor-param: 0 forced Ravager floor below 2 Tanks

(define (terran-anti-mass-reaper-deficit-raw? race frame enemy-reapers hellions marauders siege-tanks)
  (and (eq? race 'Terran)
       (< frame SC2-ANTI-MASS-REAPER-MAX-FRAME) ; pro-data: <9000f mass-Reaper window
       (>= enemy-reapers SC2-ANTI-MASS-REAPER-MIN-ENEMY) ; pro-data: >=4 enemy Reapers
       (< (exact->inexact (+ hellions marauders (* 2 siege-tanks))) ; physics: Siege Tank = 2x Reaper counter weight
          (* SC2-ANTI-MASS-REAPER-COUNTER-RATIO (exact->inexact enemy-reapers))))) ; physics: 0.65x Reaper counter floor

(define (safe-ht-count ht sym)
  (if (hash? ht)
      (let ([v (hash-ref ht sym 0)])
        (if (real? v) (max 0 (inexact->exact (floor v))) 0))
      0))

(define (safe-ht-sum ht syms)
  (if (hash? ht)
      (for/sum ([s (in-list syms)]) (safe-ht-count ht s))
      0))

(define (safe-sig-real ht key default)
  (if (hash? ht)
      (let ([v (hash-ref ht key default)])
        (if (real? v) (exact->inexact v) default))
      default))

(define (safe-sig-bool ht key default)
  (if (hash? ht)
      (eq? (hash-ref ht key default) #t)
      default))

(define (enemy-surplus-queen-combat-cnt enemy-u-counts)
  (max 0 (- (safe-ht-sum enemy-u-counts '(queen queen-burrowed creeping-queen)) 3))) ; pro-data: >3 enemy Queens exceed macro Hatchery injectors

(define (enemy-psionic-or-sustain-caster-cnt enemy-u-counts)
  (safe-ht-sum enemy-u-counts '(queen queen-burrowed creeping-queen infestor high-templar archon viper ghost sentry)))

(define (enemy-sustain-and-total-ground-supply enemy-u-counts)
  (define sustain-sup
    (+ (* 2.0 (safe-ht-sum enemy-u-counts '(queen queen-burrowed creeping-queen infestor high-templar))) ; physics: 2-supply sustain/psionic casters
       (* 3.0 (safe-ht-count enemy-u-counts 'viper)) ; physics: 3-supply Viper
       (* 4.0 (safe-ht-count enemy-u-counts 'archon)))) ; physics: 4-supply Archon
  (define other-gnd-sup
    (+ (* 0.5 (safe-ht-sum enemy-u-counts '(zergling baneling))) ; physics: 0.5-supply light swarm
       (* 1.0 (safe-ht-sum enemy-u-counts '(marine reaper))) ; physics: 1-supply Terran infantry
       (* 2.0 (safe-ht-sum enemy-u-counts '(roach marauder zealot stalker adept hydralisk sentry
                                            hellion hellbat widow-mine widow-mine-burrowed cyclone lurker-mp))) ; physics: 2-supply core ground
       (* 3.0 (safe-ht-sum enemy-u-counts '(ravager siege-tank siege-tank-sieged lurker lurker-burrowed))) ; physics: 3-supply siege/bile ground
       (* 4.0 (safe-ht-count enemy-u-counts 'immortal)) ; physics: 4-supply Immortal
       (* 6.0 (safe-ht-sum enemy-u-counts '(colossus ultralisk thor thor-ap))))) ; physics: 6-supply heavy ground
  (values sustain-sup (+ sustain-sup other-gnd-sup)))

(define (enemy-sustained-bio-caster-ground? enemy-u-counts)
  (define sustain-casters
    (safe-ht-sum enemy-u-counts '(queen queen-burrowed creeping-queen infestor high-templar viper archon)))
  (define casters (enemy-psionic-or-sustain-caster-cnt enemy-u-counts))
  (define-values (sustain-sup tot-gnd-sup) (enemy-sustain-and-total-ground-supply enemy-u-counts))
  (or (>= sustain-casters 10) ; pro-data: >=10 Queens/casters mass sustain army
      (and (>= sustain-casters 6) ; pro-data: >=6 Queens/casters with >=50% caster ground supply share
           (>= sustain-sup (* 0.50 (max 1.0 tot-gnd-sup)))) ; physics: >=50% sustain supply share separates mass Queens from Ling/Roach macro
      (and (>= (safe-ht-sum enemy-u-counts '(infestor high-templar viper ghost sentry)) 4) ; pro-data: >=4 dedicated spellcasters
           (>= (+ casters (safe-ht-sum enemy-u-counts '(ravager roach marauder))) 8)))) ; pro-data: >=8 spellcasters + heavy ground

(define (enemy-high-sustain-ground-mass? enemy-u-counts)
  (define sustain-casters
    (safe-ht-sum enemy-u-counts '(queen queen-burrowed creeping-queen infestor high-templar viper archon)))
  (define-values (sustain-sup tot-gnd-sup) (enemy-sustain-and-total-ground-supply enemy-u-counts))
  (or (>= sustain-casters 10) ; pro-data: >=10 Queens/casters out-transfuse trickle & require splash/EMP
      (and (>= sustain-casters 8) ; pro-data: >=8 Queens/casters with >=60% caster ground supply dominance
           (>= sustain-sup (* 0.60 (max 1.0 tot-gnd-sup)))))) ; physics: >=60% sustain supply excludes standard 8-Queen Ling/Roach ZvT

(define (terran-anti-sustain-ghost-target enemy-u-counts [base-desired-ghosts 0]) ; governor-param: default 0 base Ghost cap
  (if (enemy-high-sustain-ground-mass? enemy-u-counts)
      (max base-desired-ghosts
           (min 10 ; governor-param: <=10 Ghost ceiling vs sustain ground
                (max 4 ; physics: >=4 Ghosts EMP 100 energy/shield in 1.5t AoE across clumped casters
                     (quotient (+ (enemy-psionic-or-sustain-caster-cnt enemy-u-counts) 2) 3)))) ; physics: ~1 Ghost per 3 sustain casters
      base-desired-ghosts))

(define (counter-role-exempt-from-suppression?
         race unit-sym enemy-u-counts
         #:opp-cap-air-override? [opp-cap-air-override? #f]
         #:total-bldg-counts [total-bldg-counts (hasheq)]
         #:minerals [minerals 0] ; governor-param: default 0 minerals
         #:gas [gas 0]) ; governor-param: default 0 gas
  (define nsym (normalize-brain-sym unit-sym))
  (define aa-root-safe?
    (or (not opp-cap-air-override?)
        (case race
          [(Zerg) (or (> (safe-ht-sum total-bldg-counts '(spire greater-spire)) 0) ; physics: Spire/GreaterSpire AA root started
                      (and (>= minerals 225) (>= gas 275)))] ; physics: 200M/200G Spire + 25M/75G morph floor
          [(Terran) (or (> (safe-ht-sum total-bldg-counts '(starport starport-flying)) 0) ; physics: Starport AA root started
                        (and (>= minerals 250) (>= gas 225)))] ; physics: 150M/100G Starport + counter unit floor
          [else (or (> (safe-ht-count total-bldg-counts 'stargate) 0) ; physics: Stargate AA root started
                    (and (>= minerals 275) (>= gas 275)))]))) ; physics: 150M/150G Stargate + counter unit floor
  (and aa-root-safe?
       (let ([light-gnd (safe-ht-sum enemy-u-counts '(marine zergling zealot adept hydralisk baneling reaper))]
             [tanks (safe-ht-sum enemy-u-counts '(siege-tank siege-tank-sieged))]
             [armored-gnd (safe-ht-sum enemy-u-counts
                                       '(marauder stalker immortal colossus roach ravager
                                         siege-tank siege-tank-sieged thor thor-ap lurker lurker-mp lurker-burrowed ultralisk))]
             [sustain-casters (safe-ht-sum enemy-u-counts
                                           '(queen queen-burrowed creeping-queen infestor high-templar archon viper ghost sentry medivac))])
         (or (and (>= light-gnd 8) ; pro-data: >=8 Light ground units exempt AoE anti-Light splash
                  (memq nsym '(baneling hellbat colossus archon high-templar)))
             (and (or (>= armored-gnd 4) (>= tanks 2)) ; pro-data: >=4 Armored ground or >=2 Siege Tanks exempt anti-Armored/bile/spines
                  (memq nsym '(immortal marauder siege-tank roach ravager lurker)))
             (and (>= sustain-casters 4) ; pro-data: >=4 Psionic/Bio sustain casters/Queens exempt anti-energy + long-range splash
                  (memq nsym '(ghost high-templar archon lurker colossus siege-tank)))))))

(define (protoss-anti-armored-rush-robo-ready? ready-bldg-counts total-bldg-counts unit-counts)
  (and (> (safe-ht-count ready-bldg-counts 'cybernetics-core) 0) ; physics: Cybernetics Core tech prerequisite for Robotics Facility
       (or (>= (safe-ht-sum unit-counts '(stalker zealot adept sentry)) 2) ; pro-data: >=2 gateway units screen Robotics Facility warp-in
           (>= (safe-ht-count total-bldg-counts 'shield-battery) 1)))) ; physics: >=1 Shield Battery anchors defensive hold for Robo

(define (enemy-pure-outranging-kiter-air? enemy-u-counts [min-tempests 1]) ; physics: >=1 Tempest minimum kiter check
  (and (>= (safe-ht-count enemy-u-counts 'tempest) min-tempests)
       (= (safe-ht-sum enemy-u-counts '(carrier battlecruiser brood-lord broodlord)) 0))) ; physics: zero slow capital fleet escorts

(define (one-base-oversaturated-hold-release?
         #:active-bases active-bases
         #:total-bases total-bases
         #:workers workers
         #:army-supply army-supply
         #:enemy-threat-supply [enemy-threat-supply 0] ; governor-param: default 0 threat supply
         #:under-attack? [under-attack? #f]
         #:min-workers [min-workers 24] ; pro-data: >=24 workers exceeds 1-base saturation (16M+6G=22w)
         #:min-army-supply [min-army-supply 12]) ; physics: >=12 army supply defended 1-base breakout floor
  (and (<= active-bases 1) ; physics: single active Town Hall
       (<= total-bases 1) ; physics: zero pending natural expansion
       (not under-attack?)
       (>= workers min-workers)
       (>= army-supply min-army-supply)
       (>= (exact->inexact army-supply) (* 0.90 (exact->inexact (max 0 enemy-threat-supply)))))) ; physics: >=0.9x threat coverage

(define (two-base-oversaturated-third-due?
         race
         #:active-bases active-bases
         #:total-bases total-bases
         #:workers workers
         #:army-supply army-supply
         #:enemy-threat-supply [enemy-threat-supply 0] ; governor-param: default 0 threat supply
         #:under-attack? [under-attack? #f]
         #:cheese-active? [cheese-active? #f])
  (and (= active-bases 2) ; physics: 2 active canonical Town Halls
       (= total-bases 2) ; physics: zero pending 3rd Town Hall
       (not cheese-active?)
       (not under-attack?)
       (>= workers (if (eq? race 'Zerg) 36 44)) ; physics: >=36Z (>32M + Larva) / >=44P-T (100% of 32M+12G 2-base slots)
       (>= army-supply (if (eq? race 'Zerg) 14 16)) ; pro-data: defended 2-base midgame army floor
       (>= (exact->inexact army-supply)
           (* 0.85 (exact->inexact (max 0 enemy-threat-supply)))))) ; physics: >=0.85x local threat coverage

;; Extract all 7 calibrated OWM dimensions cleanly from `owm-summary` struct (if
;; present) with graceful fallback to `mirror-signals` hash for unit tests.
(define (extract-7dim-owm-signals owm-summary mirror-signals frame race enemy-race)
  (define has-owm? (opponent-world-summary? owm-summary))
  ;; Dim 1: Economy (estimated workers, live mineral/gas rates, workers killed)
  (define est-workers
    (if has-owm?
        (exact->inexact (opponent-world-summary-estimated-workers owm-summary))
        (safe-sig-real mirror-signals 'enemy-workers
                       (pro-target-workers-at enemy-race race frame))))
  (define est-min-rate
    (if has-owm?
        (exact->inexact (owm-estimated-min-rate owm-summary))
        (safe-sig-real mirror-signals 'owm-estimated-min-rate 0.0)))
  (define est-gas-rate
    (if has-owm?
        (exact->inexact (owm-estimated-gas-rate owm-summary))
        (safe-sig-real mirror-signals 'owm-estimated-gas-rate 0.0)))
  (define workers-killed
    (if has-owm?
        (opponent-world-summary-workers-killed owm-summary)
        (inexact->exact (floor (safe-sig-real mirror-signals 'workers-killed 0.0)))))

  ;; Dim 2: Expansion / Map Control
  (define est-bases
    (if has-owm?
        (max 1
             (opponent-world-summary-confirmed-bases owm-summary)
             (owm-estimated-enemy-bases owm-summary))
        (max 1 (inexact->exact (floor (safe-sig-real mirror-signals 'enemy-bases 1.0))))))
  (define happy-bases
    (if has-owm?
        (max 1 (opponent-world-summary-happy-expected-bases owm-summary))
        est-bases))
  (define stopped-expanding?
    (if has-owm?
        (and (opponent-world-summary-stopped-expanding? owm-summary) #t)
        (safe-sig-bool mirror-signals 'opp-stopped-expanding? #f)))
  (define exp-ambiguity?
    (if has-owm?
        (and (opponent-world-summary-unscouted-expansion-ambiguity? owm-summary) #t)
        (safe-sig-bool mirror-signals 'unscouted-expansion-ambiguity? #f)))

  ;; Dim 3: Gas & Tech Trajectory
  (define est-geysers
    (if has-owm?
        (max 0
             (opponent-world-summary-confirmed-geysers owm-summary)
             (owm-estimated-enemy-gases owm-summary))
        (max 0 (inexact->exact (floor (safe-sig-real mirror-signals 'enemy-geysers 0.0))))))
  (define hidden-gas-tech?
    (if has-owm?
        (and (opponent-world-summary-hidden-gas-tech-risk? owm-summary) #t)
        (safe-sig-bool mirror-signals 'hidden-gas-tech-risk? #f)))
  (define unseen-min
    (if has-owm?
        (max 0.0 (exact->inexact (opponent-world-summary-unaccounted-minerals owm-summary)))
        (max 0.0 (safe-sig-real mirror-signals 'unaccounted-minerals 0.0))))
  (define unseen-gas
    (if has-owm?
        (max 0.0 (exact->inexact (opponent-world-summary-unaccounted-gas owm-summary)))
        (max 0.0 (safe-sig-real mirror-signals 'unaccounted-gas 0.0))))

  ;; Dim 4: Production Capacity
  (define enemy-prod-cnt
    (if has-owm?
        (max (opponent-world-summary-production-facility-count owm-summary)
             (owm-home-prod-count owm-summary))
        (max 0 (inexact->exact (floor (safe-sig-real mirror-signals 'enemy-prod-count 0.0))))))

  ;; Dim 5: Army Composition & Believed Army Value/Supply
  (define believed-army-sup
    (max (if has-owm?
             (exact->inexact (opponent-world-summary-believed-total-army-supply owm-summary))
             0.0)
         (safe-sig-real mirror-signals 'believed-enemy-army-supply 0.0)))
  (define believed-army-val
    (max (if has-owm?
             (exact->inexact (opponent-world-summary-believed-total-army-value owm-summary))
             0.0)
         (safe-sig-real mirror-signals 'believed-enemy-army-value 0.0)))
  (define enemy-siege-cnt
    (if has-owm?
        (opponent-world-summary-enemy-siege-or-turtle-count owm-summary)
        (max 0 (inexact->exact (floor (safe-sig-real mirror-signals 'enemy-siege-count 0.0))))))

  ;; Dim 6: Upgrade Delta
  (define enemy-upg-adv
    (safe-sig-real mirror-signals 'mirror-enemy-upgrade-advantage 0.0))

  ;; Dim 7: Posture / Aggression
  (define rush-prob (safe-sig-real mirror-signals 'rush-prob 0.0))
  (define proxy-prob (safe-sig-real mirror-signals 'proxy-all-in-posterior 0.0))
  (define turtle-prob (safe-sig-real mirror-signals 'enemy-turtle-posterior 0.0))

  (hasheq 'has-owm? has-owm?
          'estimated-workers est-workers
          'estimated-min-rate est-min-rate
          'estimated-gas-rate est-gas-rate
          'workers-killed workers-killed
          'estimated-bases est-bases
          'happy-expected-bases happy-bases
          'stopped-expanding? stopped-expanding?
          'unscouted-expansion-ambiguity? exp-ambiguity?
          'estimated-geysers est-geysers
          'hidden-gas-tech-risk? hidden-gas-tech?
          'unaccounted-minerals unseen-min
          'unaccounted-gas unseen-gas
          'enemy-prod-count enemy-prod-cnt
          'believed-army-supply believed-army-sup
          'believed-army-value believed-army-val
          'enemy-siege-count enemy-siege-cnt
          'enemy-upgrade-advantage enemy-upg-adv
          'rush-prob rush-prob
          'proxy-prob proxy-prob
          'turtle-prob turtle-prob))

(define (normalize-weights pairs)
  (define total (for/sum ([p (in-list pairs)]) (max 0.0 (exact->inexact (cdr p)))))
  (if (<= total 0.0)
      (hasheq)
      (for/fold ([ht (hasheq)]) ([p (in-list pairs)])
        (define w (/ (max 0.0 (exact->inexact (cdr p))) total))
        (if (> w 0.0)
            (hash-set ht (car p) (+ (hash-ref ht (car p) 0.0) w))
            ht))))

;; Classify active counter situation for PRO-SITUATION-OVERRIDES lookup (`#f` when standard macro).
(define (infer-plan-counter-situation enemy-race enemy-u-counts enemy-b-counts owm-ht
                                      enemy-cap-air enemy-tanks enemy-liberators
                                      enemy-bio-light enemy-cloak)
  (define rush-p (hash-ref owm-ht 'rush-prob 0.0))
  (define proxy-p (hash-ref owm-ht 'proxy-prob 0.0))
  (define turtle-p (hash-ref owm-ht 'turtle-prob 0.0))
  (define stopped-exp? (hash-ref owm-ht 'stopped-expanding? #f))
  (define enemy-lurkers
    (+ (safe-ht-sum enemy-u-counts '(lurker lurker-mp lurker-burrowed swarm-host))
       (safe-ht-count enemy-b-counts 'lurker-den)))
  (define enemy-roach-rav
    (safe-ht-sum enemy-u-counts '(roach ravager)))
  (cond
    [(>= proxy-p 0.65) 'cannon-rush-proxy]
    [(or (>= rush-p 0.65) (and stopped-exp? (<= (hash-ref owm-ht 'estimated-bases 1) 1)))
     '1base-all-in-hold]
    [(or (>= enemy-cap-air 1) (> (safe-ht-count enemy-b-counts 'fleet-beacon) 0))
     'skytoss-air-transition]
    [(>= enemy-lurkers 2) 'lurker-swarm-host-siege]
    [(or (>= (+ enemy-tanks enemy-liberators) 4)
         (and (eq? enemy-race 'Terran) (>= turtle-p 0.55) (>= enemy-tanks 2)))
     'mech-siege-line]
    [(and (eq? enemy-race 'Terran) (>= enemy-bio-light 6))
     'bio-mine-tank-tempo]
    [(and (eq? enemy-race 'Zerg) (>= enemy-roach-rav 6))
     'roach-ravager-ling-flood]
    [(>= enemy-cloak 2) 'cloaked-burrowed-threat]
    [else #f]))

(define SC2-REMAX-ORTHO-SWITCH-MAX-SUPPLY 165.0) ; pro-data: post-clash < 165 supply counter-remax window

;; Declarative target composition weights derived from `PRO-PHASE-COUNTER-TABLE`,
;; `PRO-SITUATION-OVERRIDES`, observed enemy army, OWM signals, and Version C playbooks.
(define (compute-target-comp-mix race enemy-race enemy-u-counts enemy-b-counts
                                 owm-ht cheese-spec cheese-active?
                                 #:frame [frame 0]
                                 #:supply-used [supply-used 120.0]
                                 #:ready-bldg-counts [ready-bldg-counts (hasheq)]
                                 #:enemy-anti-counter-hint [enemy-anti-counter-hint #f])
  (cond
    [(and cheese-active? (cheese-build-spec? cheese-spec)
          (pair? (cheese-build-spec-army-comp cheese-spec)))
     (define cs (cheese-build-spec-army-comp cheese-spec))
     (define n (length cs))
     (normalize-weights
      (for/list ([sym (in-list cs)] [i (in-naturals)])
        (cons sym (exact->inexact (max 1 (- n i))))))]
    [else
     (define enemy-cap-air
       (safe-ht-sum enemy-u-counts '(tempest carrier battlecruiser mothership brood-lord)))
     (define enemy-air
       (+ enemy-cap-air
          (safe-ht-sum enemy-u-counts '(void-ray phoenix banshee mutalisk liberator liberator-ag viking-fighter corruptor oracle))))
     (define enemy-armored
       (safe-ht-sum enemy-u-counts '(stalker immortal colossus roach ravager marauder siege-tank siege-tank-sieged thor ultralisk)))
     (define enemy-bio-light
       (safe-ht-sum enemy-u-counts '(marine zergling zealot adept hydralisk baneling)))
     (define enemy-tanks
       (safe-ht-sum enemy-u-counts '(siege-tank siege-tank-sieged)))
     (define enemy-liberators
       (safe-ht-sum enemy-u-counts '(liberator liberator-ag)))
     (define enemy-vikings
       (safe-ht-sum enemy-u-counts '(viking-fighter viking)))
     (define enemy-siege-or-cap
       (+ enemy-cap-air enemy-tanks enemy-liberators
          (safe-ht-sum enemy-u-counts '(colossus disruptor lurker lurker-mp lurker-burrowed thor thor-ap))))
     (define enemy-tempests
       (safe-ht-count enemy-u-counts 'tempest))
     (define enemy-tempest-threat?
       (or (>= enemy-tempests 2)
           (> (safe-ht-count enemy-b-counts 'fleet-beacon) 0)))
     (define enemy-ht-cnt
       (safe-ht-count enemy-u-counts 'high-templar))
     (define enemy-gw-or-ht
       (+ enemy-ht-cnt
          (safe-ht-sum enemy-u-counts '(zealot stalker adept archon))))
     (define enemy-colossi
       (safe-ht-count enemy-u-counts 'colossus))
     (define enemy-cloak
       (+ (safe-ht-sum enemy-u-counts '(banshee dark-templar lurker lurker-burrowed ghost widow-mine-burrowed))
          (safe-ht-sum enemy-b-counts '(dark-shrine lurker-den))))
     (define hidden-gas? (hash-ref owm-ht 'hidden-gas-tech-risk? #f))
     (define turtle? (>= (hash-ref owm-ht 'turtle-prob 0.0) 0.45)) ; pro-data: >=0.45 OWM turtle posterior
     (define sustain-gnd? (enemy-sustained-bio-caster-ground? enemy-u-counts))
     (define high-sustain-gnd? (enemy-high-sustain-ground-mass? enemy-u-counts))
     (define pure-tempest3? (enemy-pure-outranging-kiter-air? enemy-u-counts 3)) ; pro-data: >=3 pure Tempests shred Void Rays

     ;; Query empirical Pro phase matrix + situation override from `situational-counter.rkt`
     (define phase (loop->game-phase frame))
     (define active-sit
       (infer-plan-counter-situation enemy-race enemy-u-counts enemy-b-counts owm-ht
                                     enemy-cap-air enemy-tanks enemy-liberators
                                     enemy-bio-light enemy-cloak))
     (define phase-ent (lookup-phase-matrix-entry race enemy-race phase))
     (define sit-ent (and active-sit (hash-ref PRO-SITUATION-OVERRIDES (cons race active-sit) #f)))
     (define eff-primary (if sit-ent (phase-matrix-entry-primary sit-ent) (phase-matrix-entry-primary phase-ent)))
     (define eff-secondary (if sit-ent (phase-matrix-entry-secondary sit-ent) (phase-matrix-entry-secondary phase-ent)))
     (define eff-traps (if sit-ent (phase-matrix-entry-traps sit-ent) (phase-matrix-entry-traps phase-ent)))
     (define (apply-matrix-prior sym base-w)
       (define w0
         (cond
           [(memq sym eff-primary) (+ base-w 0.10)]
           [(memq sym eff-secondary) (+ base-w 0.05)]
           [else base-w]))
       (if (and (memq sym eff-traps) (> w0 0.0))
           (* w0 0.30)
           w0))

     (define ortho-remax-gnd?
       (and (eq? enemy-anti-counter-hint 'orthogonal-ground-t3)
            (< (exact->inexact supply-used) SC2-REMAX-ORTHO-SWITCH-MAX-SUPPLY)))
     (define ortho-remax-air?
       (and (eq? enemy-anti-counter-hint 'orthogonal-air-t3)
            (< (exact->inexact supply-used) SC2-REMAX-ORTHO-SWITCH-MAX-SUPPLY)))

     (case race
       [(Terran)
        (define ga-ready?  (> (safe-ht-count ready-bldg-counts 'ghost-academy) 0))
        (define arm-ready? (> (safe-ht-count ready-bldg-counts 'armory) 0))
        (define fc-ready?  (> (safe-ht-count ready-bldg-counts 'fusion-core) 0))
        (define sp-ready?  (> (safe-ht-sum ready-bldg-counts '(starport starport-flying)) 0))
        (define enemy-reapers (safe-ht-count enemy-u-counts 'reaper))
        (define tvt-mass-reaper-window?
          (and (< frame SC2-ANTI-MASS-REAPER-MAX-FRAME) ; pro-data: <9000f mass-Reaper window
               (>= enemy-reapers SC2-ANTI-MASS-REAPER-MIN-ENEMY))) ; pro-data: >=4 enemy Reapers
        (define w-hellion   (if tvt-mass-reaper-window? 0.24 0.0)) ; pro-data: Hellion anti-Reaper mobile pack share
        (define w-marine    (apply-matrix-prior 'marine (if (>= enemy-air 3) 0.32 0.36))) ; pro-data: Marine core share
        (define w-marauder  (apply-matrix-prior 'marauder
                                                (cond
                                                  [tvt-mass-reaper-window? 0.22] ; pro-data: Marauder anti-Reaper share
                                                  [(or (eq? enemy-race 'Protoss) (>= enemy-armored 4)) 0.20] ; pro-data: anti-armored Marauder share
                                                  [else 0.12]))) ; pro-data: baseline Marauder share
        (define w-tank0     (max (if (>= enemy-armored 3) 0.16 0.0) ; pro-data: anti-armored Tank floor
                                 (if tvt-mass-reaper-window? 0.28 0.0) ; pro-data: Siege Tank anti-Reaper anchor share
                                 (if sustain-gnd? 0.24 0.0) ; physics: 13t Siege Tank splash outranges 5t sustain ground
                                 (apply-matrix-prior 'siege-tank
                                                     (cond
                                                       [(eq? enemy-race 'Terran) 0.26] ; pro-data: TvT Siege Tank share
                                                       [(>= enemy-armored 3) 0.20] ; pro-data: anti-armored Tank share
                                                       [(>= enemy-tanks 1) 0.24] ; pro-data: counter-Tank share
                                                       [else 0.14])))) ; pro-data: baseline Tank share
        (define w-tank      (cond
                              [(and (>= enemy-cap-air 4) (< enemy-armored 3)) (* w-tank0 0.40)] ; physics: Siege Tanks cannot hit air vs mass capital fleet
                              [(and (>= enemy-colossi 3) (< enemy-tanks 2)) (* w-tank0 0.65)] ; pro-data: shift gas from Siege Tanks to Vikings vs >=3 Colossi
                              [(and ortho-remax-air? (or fc-ready? sp-ready?)) (* w-tank0 0.45)] ; governor-param: air-remax Tank decay
                              [else w-tank0]))
        (define w-medivac   0.13) ; pro-data: Medivac bio support share
        (define w-viking    (cond
                              [(>= enemy-cap-air 3) 0.38] ; pro-data: >=3 enemy capital air scales 9t Viking anti-armored air share
                              [(>= enemy-colossi 3) 0.34] ; physics: 9t Vikings deal 28 anti-Armored air volleys to >=3 Colossi with zero return fire
                              [(or (>= enemy-cap-air 1) (>= enemy-colossi 1)) 0.24] ; pro-data: anti-capital/Colossus Viking share preserving ground bio/tank core
                              [(>= enemy-air 2) 0.18] ; pro-data: anti-air Viking share
                              [(eq? enemy-race 'Terran) 0.08] ; pro-data: TvT air control Viking share
                              [else 0.0])) ; governor-param: zero baseline Viking share
        (define w-ghost0    (cond
                              [high-sustain-gnd? 0.20] ; physics: Ghost EMP strips 100 energy across clumped Transfuse/casters
                              [sustain-gnd? 0.12] ; physics: Ghost EMP/Snipe vs sustained bio-caster ground
                              [(or (and (memq enemy-race '(Protoss Zerg))
                                        (memq phase '(mid-game late-game))
                                        (or (memq 'ghost eff-primary) (memq 'ghost eff-secondary)))
                                   (>= enemy-ht-cnt 2)) ; pro-data: >=2 High Templar Ghost counter trigger
                               0.10] ; pro-data: mid/late Ghost counter share
                              [else 0.0])) ; governor-param: zero baseline Ghost share
        (define w-ghost     (+ w-ghost0 (if (and ortho-remax-gnd? ga-ready?) 0.30 0.0)))
        (define w-thor      (if (and ortho-remax-gnd? arm-ready?) 0.30 0.0))
        (define w-raven     (if (or (> enemy-cloak 0) hidden-gas? turtle?) 0.07 0.0))
        (define w-lib0      (if (or turtle? (>= enemy-armored 6) (memq 'liberator eff-primary)) 0.08 0.0))
        (define w-liberator (cond
                              [(and ortho-remax-air? sp-ready?) (+ w-lib0 0.24)]
                              [(and ortho-remax-gnd? (or ga-ready? arm-ready?)) (* w-lib0 0.35)]
                              [else w-lib0]))
        (define w-bc        (if (and ortho-remax-air? fc-ready?) 0.36 0.0))
        (normalize-weights
         (list (cons 'hellion w-hellion)
               (cons 'marine w-marine)
               (cons 'marauder w-marauder)
               (cons 'siege-tank w-tank)
               (cons 'medivac w-medivac)
               (cons 'viking-fighter w-viking)
               (cons 'ghost w-ghost)
               (cons 'thor w-thor)
               (cons 'raven w-raven)
               (cons 'liberator w-liberator)
               (cons 'battlecruiser w-bc)))]
       [(Protoss)
        (define rbay-ready? (> (safe-ht-sum ready-bldg-counts '(robotics-bay robotics-support-bay)) 0))
        (define ta-ready?   (> (safe-ht-sum ready-bldg-counts '(templar-archive templar-archives)) 0))
        (define ds-ready?   (> (safe-ht-count ready-bldg-counts 'dark-shrine) 0))
        (define fb-ready?   (> (safe-ht-count ready-bldg-counts 'fleet-beacon) 0))
        (define sg-ready?   (> (safe-ht-count ready-bldg-counts 'stargate) 0))
        (define gnd-t3-rdy? (or rbay-ready? ta-ready? ds-ready?))
        (define air-t3-rdy? (or fb-ready? sg-ready?))
        (define w-stalker   (apply-matrix-prior 'stalker
                                                (cond
                                                  [(or pure-tempest3? (>= enemy-cap-air 4)) 0.48] ; physics: Blink Stalkers gap-close under 10t Tempest/capital air range
                                                  [(>= enemy-air 2) 0.40] ; pro-data: anti-air Stalker share
                                                  [(eq? enemy-race 'Protoss) 0.30] ; pro-data: PvP Stalker core share
                                                  [else 0.26]))) ; pro-data: baseline Stalker share
        (define w-zealot    (cond
                              [high-sustain-gnd? 0.03] ; physics: melee Zealots kited on creep & out-healed by sustain casters
                              [(>= enemy-colossi 2) 0.04] ; physics: 9t Colossus anti-Light linear splash vaporizes melee Zealots
                              [else (apply-matrix-prior 'zealot (if (>= enemy-air 4) 0.05 0.22))])) ; pro-data: Zealot share (decayed vs mass air)
        (define w-immortal  (cond
                              [(and (>= enemy-cap-air 3) (< enemy-armored 4)) 0.05] ; physics: ground-only Immortals cannot hit mass Skytoss/capital air
                              [(>= enemy-colossi 2) (apply-matrix-prior 'immortal 0.28)] ; physics: Immortal 50 anti-Armored DPS + Barrier counters Stalker/Colossus
                              [else (apply-matrix-prior 'immortal
                                                        (if (or sustain-gnd? (>= enemy-armored 3) (eq? enemy-race 'Protoss) (eq? enemy-race 'Zerg)) ; pro-data: anti-armored/sustain Immortal trigger
                                                            0.22 ; pro-data: Immortal ranged anchor share
                                                            0.12))])) ; pro-data: baseline Immortal share
        ;; Decay Colossus weight heavily when >= 5 enemy Vikings or >= 3 capital air are on the field
        (define w-colossus0
          (cond
            [(>= enemy-cap-air 3) 0.0] ; physics: Colossi cannot hit air and get sniped by Tempests/Carriers
            [(>= enemy-vikings 5) 0.02] ; physics: >=5 Vikings snipe Colossi from 9t air range
            [(and high-sustain-gnd? (<= enemy-cap-air 0)) 0.24] ; physics: 9t Extended Thermal Lance splash outranges 5t Queens
            [(and (>= enemy-colossi 2) (<= enemy-cap-air 0)) 0.22] ; physics: match 9t Extended Thermal Lance range vs enemy Colossi
            [(and (>= enemy-bio-light 6) (<= enemy-cap-air 0)) 0.16] ; pro-data: anti-light-bio Colossus share
            [(memq 'colossus eff-primary) 0.12] ; pro-data: primary Colossus share
            [else 0.04])) ; governor-param: baseline Colossus share
        (define w-colossus
          (cond
            [(and ortho-remax-gnd? rbay-ready?) (+ w-colossus0 0.26)] ; governor-param: ground-remax Colossus boost
            [(and ortho-remax-air? air-t3-rdy?) (* w-colossus0 0.35)] ; governor-param: air-remax Colossus decay
            [else w-colossus0]))
        (define w-disruptor0
          (cond
            [(and (>= enemy-cap-air 3) (< enemy-armored 4)) 0.0] ; physics: Purification Nova hits ground units only
            [(>= enemy-colossi 2) 0.20] ; physics: 13.5t Purification Nova outranges 9t Colossus/Stalker ball
            [(and (eq? enemy-race 'Protoss) (memq phase '(mid-game late-game))) 0.16] ; pro-data: PvP mid/late Disruptor share
            [(or (>= enemy-vikings 5) (memq 'disruptor eff-primary)) 0.12] ; pro-data: anti-Viking/primary Disruptor share
            [(memq 'disruptor eff-secondary) 0.06] ; pro-data: secondary Disruptor share
            [else 0.0])) ; governor-param: zero baseline Disruptor share
        (define w-disruptor
          (cond
            [(and ortho-remax-gnd? rbay-ready?) (+ w-disruptor0 0.22)] ; governor-param: ground-remax Disruptor boost
            [(and ortho-remax-air? air-t3-rdy?) (* w-disruptor0 0.35)] ; governor-param: air-remax Disruptor decay
            [else w-disruptor0]))
        (define w-ht0
          (cond
            [(and high-sustain-gnd? (<= enemy-cap-air 0)) 0.18] ; physics: High Templar Feedback + Storm vs sustain casters
            [(or (memq 'high-templar eff-primary)
                 (and (>= enemy-bio-light 8) (memq phase '(mid-game late-game)))) ; pro-data: >=8 bio-light Storm trigger
             0.12] ; pro-data: primary High Templar share
            [(memq 'high-templar eff-secondary) 0.07] ; pro-data: secondary High Templar share
            [else 0.0])) ; governor-param: zero baseline High Templar share
        (define w-ht (+ w-ht0 (if (and ortho-remax-gnd? ta-ready?) 0.18 0.0))) ; governor-param: ground-remax HT boost
        (define w-dt (if (and ortho-remax-gnd? ds-ready?) 0.16 0.0)) ; governor-param: ground-remax DT boost
        (define w-vr0 (cond
                        [pure-tempest3? 0.0] ; physics: Tempests deal 52 anti-Massive air dmg at 14t and shred Void Rays
                        [enemy-tempest-threat? 0.05] ; pro-data: capped Void Ray share vs <3 Tempests
                        [(>= enemy-cap-air 1) 0.22] ; pro-data: anti-capital-air Void Ray share
                        [else 0.0])) ; governor-param: zero baseline Void Ray share
        (define w-void-ray
          (cond
            [(and pure-tempest3? (not ortho-remax-air?)) 0.0] ; physics: zero Void Ray weight vs >=3 pure Tempests
            [(and ortho-remax-air? sg-ready? (not fb-ready?)) (+ w-vr0 0.26)] ; governor-param: pre-FB air-remax Void Ray boost
            [(and ortho-remax-gnd? gnd-t3-rdy?) (* w-vr0 0.35)] ; governor-param: ground-remax Void Ray decay
            [else w-vr0]))
        (define w-car0      (if (or enemy-tempest-threat? (memq 'carrier eff-primary)) 0.20 0.0))
        (define w-carrier   (cond
                              [(and ortho-remax-air? fb-ready?) (+ w-car0 0.32)]
                              [(and ortho-remax-gnd? gnd-t3-rdy?) (* w-car0 0.35)]
                              [else w-car0]))
        (define w-tmp0      (cond
                              [(or pure-tempest3? (>= enemy-cap-air 4)) 0.24] ; pro-data: counter-Tempest share vs >=3 Tempests / mass capital fleet
                              [(>= enemy-colossi 3) 0.18] ; physics: 14t Tempest air weapon snipes tall Colossi outside Stalker range
                              [(or enemy-tempest-threat? (>= enemy-cap-air 2) (memq 'tempest eff-primary)) 0.14] ; pro-data: baseline Tempest share
                              [else 0.0])) ; governor-param: zero baseline Tempest share
        (define w-tempest   (cond
                              [(and ortho-remax-air? fb-ready?) (+ w-tmp0 0.26)]
                              [(and ortho-remax-gnd? gnd-t3-rdy?) (* w-tmp0 0.35)]
                              [else w-tmp0]))
        (define w-mothership
          (if (and (eq? phase 'late-game)
                   (or (memq 'mothership eff-secondary) enemy-tempest-threat? (>= enemy-cap-air 1)))
              0.04
              0.0))
        (define w-archon0   (if (and (not enemy-tempest-threat?)
                                     (or high-sustain-gnd?
                                         (memq 'archon eff-primary)
                                         (>= enemy-ht-cnt 2) ; pro-data: >=2 High Templar Archon counter trigger
                                         (and (eq? enemy-race 'Protoss) (>= enemy-gw-or-ht 8)) ; pro-data: >=8 PvP Gateway/HT Archon trigger
                                         (and (eq? enemy-race 'Protoss) (>= frame (SC2-SECONDS->FRAMES 360.0))))) ; pro-data: >=6:00 PvP Archon window
                                (if high-sustain-gnd? 0.16 0.12) ; physics: Archon 35 biological splash vs Queens/casters
                                0.0)) ; governor-param: zero baseline Archon share
        (define w-archon    (+ w-archon0 (if (and ortho-remax-gnd? (or ta-ready? ds-ready?)) 0.24 0.0)))
        (define w-observer  (if (or (> enemy-cloak 0) hidden-gas?) 0.06 0.03))
        (define w-prism     0.04)
        (normalize-weights
         (list (cons 'stalker w-stalker)
               (cons 'zealot w-zealot)
               (cons 'immortal w-immortal)
               (cons 'colossus w-colossus)
               (cons 'disruptor w-disruptor)
               (cons 'high-templar w-ht)
               (cons 'dark-templar w-dt)
               (cons 'void-ray w-void-ray)
               (cons 'carrier w-carrier)
               (cons 'tempest w-tempest)
               (cons 'mothership w-mothership)
               (cons 'archon w-archon)
               (cons 'observer w-observer)
               (cons 'warp-prism w-prism)))]
       [(Zerg)
        (define uc-ready?   (> (safe-ht-count ready-bldg-counts 'ultralisk-cavern) 0))
        (define ld-ready?   (> (safe-ht-sum ready-bldg-counts '(lurker-den lurker-den-mp)) 0))
        (define gs-ready?   (> (safe-ht-count ready-bldg-counts 'greater-spire) 0))
        (define sp-ready?   (> (safe-ht-count ready-bldg-counts 'spire) 0))
        (define gnd-t3-rdy? (or uc-ready? ld-ready?))
        (define air-t3-rdy? (or gs-ready? sp-ready?))
        (define zerg-anti-siege-t3?
          (or (>= enemy-siege-or-cap 4)
              (>= enemy-tanks 3)
              (>= enemy-liberators 2)
              (and turtle? (>= frame (SC2-SECONDS->FRAMES 360.0)))))
        (define w-corr0     (cond
                              [(>= enemy-cap-air 4) 0.48] ; pro-data: >=4 enemy capital air scales Corruptor share
                              [(>= enemy-cap-air 1) 0.38] ; pro-data: anti-capital-air Corruptor share
                              [(>= enemy-air 4) 0.22] ; pro-data: anti-air Corruptor share
                              [(memq 'corruptor eff-primary) 0.16] ; pro-data: primary Corruptor share
                              [else 0.0])) ; governor-param: zero baseline Corruptor share
        (define w-corruptor (cond
                              [(and ortho-remax-air? air-t3-rdy?) (+ w-corr0 0.22)]
                              [(and ortho-remax-gnd? gnd-t3-rdy?) (* w-corr0 0.35)]
                              [else w-corr0]))
        (define w-muta      (if (and ortho-remax-air? sp-ready? (not gs-ready?)) 0.28 0.0))
        (define hd-ready?   (> (safe-ht-count ready-bldg-counts 'hydralisk-den) 0)) ; physics: ready Hydralisk Den check
        (define w-hydra     (max (if (and ortho-remax-gnd? ld-ready?) 0.14 0.0) ; governor-param: ground-remax Hydra floor
                                 (if sustain-gnd? (if high-sustain-gnd? 0.34 0.28) 0.0) ; physics: 6t Hydralisk high-DPS ranged core + Lurker feedstock
                                 (apply-matrix-prior 'hydralisk
                                                     (cond
                                                       [(>= enemy-air 2) 0.30] ; pro-data: anti-air Hydralisk share
                                                       [(eq? enemy-race 'Protoss) 0.22] ; pro-data: ZvP Hydralisk share
                                                       [(memq phase '(mid-game late-game)) 0.16] ; pro-data: mid/late Hydralisk share
                                                       [else 0.08])))) ; pro-data: baseline Hydralisk share
        ;; General Roach weight derived from Pro phase/situation tables (eliminates blind 0.28 Roach in ZvT vs Bio!)
        (define w-roach
          (cond
            [(>= enemy-cap-air 2) 0.0] ; physics: Roaches cannot shoot air
            [(and high-sustain-gnd? hd-ready?) 0.0] ; pro-data: stop Roach trickle once HydraDen ready vs >=8 Queens/casters
            [high-sustain-gnd? 0.05] ; governor-param: minimal early Roach buffer before HydraDen vs high-sustain ground
            [(memq 'roach eff-traps) 0.0] ; pro-data: situational trap suppression
            [(memq 'roach eff-primary) 0.22] ; pro-data: primary Roach share
            [(or (memq 'roach eff-secondary) (>= enemy-tanks 2)) 0.12] ; pro-data: secondary/anti-Tank Roach share
            [else 0.0])) ; governor-param: zero baseline Roach share
        (define w-ravager0
          (cond
            [(or (>= enemy-tanks 2) sustain-gnd? turtle? (memq 'ravager eff-primary)) 0.18] ; pro-data: Ravager Corrosive Bile primary share
            [(memq 'ravager eff-secondary) 0.10] ; pro-data: Ravager secondary share
            [else 0.0])) ; governor-param: zero baseline Ravager share
        (define w-zergling
          (apply-matrix-prior 'zergling (if (or (>= enemy-cap-air 2) high-sustain-gnd?) 0.06 0.24))) ; pro-data: Zergling share
        (define w-baneling
          (cond
            [(and (>= enemy-bio-light 6) (<= enemy-cap-air 0)) 0.18] ; pro-data: >=6 Light bio Baneling share
            [(memq 'baneling eff-primary) 0.14] ; pro-data: primary Baneling share
            [(memq 'baneling eff-secondary) 0.08] ; pro-data: secondary Baneling share
            [else 0.0])) ; governor-param: zero baseline Baneling share
        (define w-lurker0
          (cond
            [(>= enemy-cap-air 2) 0.0] ; physics: Lurkers cannot shoot air
            [(and sustain-gnd? (< enemy-cap-air 2)) (if high-sustain-gnd? 0.28 0.20)] ; physics: 9-10t 20-dmg linear AoE spines outrange 5t Queens
            [(or (memq 'lurker eff-primary)
                 (and (memq phase '(mid-game late-game)) (>= enemy-armored 4) (not (eq? enemy-race 'Terran)))) ; pro-data: >=4 armored mid/late Lurker trigger
             0.16] ; pro-data: primary Lurker share
            [(or (memq 'lurker eff-secondary)
                 (and zerg-anti-siege-t3? (<= enemy-cap-air 0))) ; pro-data: anti-siege Lurker trigger
             0.10] ; pro-data: secondary Lurker share
            [else 0.0])) ; governor-param: zero baseline Lurker share
        (define w-lurker
          (cond
            [(and ortho-remax-gnd? ld-ready?) (+ w-lurker0 0.28)]
            [(and ortho-remax-air? air-t3-rdy?) (* w-lurker0 0.35)]
            [else w-lurker0]))
        (define w-ultra0
          (if (and (eq? phase 'late-game)
                   (<= enemy-cap-air 0)
                   (or (memq 'ultralisk eff-primary)
                       (and (eq? enemy-race 'Terran) (>= enemy-bio-light 8))))
              0.14
              0.0))
        (define w-ultralisk
          (cond
            [(and ortho-remax-gnd? uc-ready?) (+ w-ultra0 0.34)]
            [(and ortho-remax-air? air-t3-rdy?) (* w-ultra0 0.35)]
            [else w-ultra0]))
        (define w-viper
          (cond
            [(>= enemy-tanks 4) 0.15] ; pro-data: >=4 enemy Siege Tanks Viper Blinding Cloud/Abduct share
            [(>= enemy-siege-or-cap 4) 0.12] ; pro-data: >=4 siege/capital units Viper share
            [(or zerg-anti-siege-t3? (memq 'viper eff-primary)) 0.09] ; pro-data: anti-siege Viper share
            [else 0.0])) ; governor-param: zero baseline Viper share
        (define w-bl0
          (cond
            [(and (>= enemy-tanks 4) (<= enemy-cap-air 0)) 0.15] ; pro-data: >=4 enemy Siege Tanks Brood Lord share
            [(and zerg-anti-siege-t3? (<= enemy-cap-air 0)) 0.10] ; pro-data: anti-siege Brood Lord share
            [else 0.0])) ; governor-param: zero baseline Brood Lord share
        (define w-brood-lord
          (cond
            [(and ortho-remax-air? gs-ready?) (+ w-bl0 0.34)]
            [(and ortho-remax-gnd? gnd-t3-rdy?) (* w-bl0 0.35)]
            [else w-bl0]))
        (define w-overseer  (if (or (> enemy-cloak 0) hidden-gas?) 0.04 0.02)) ; pro-data: Overseer detection share
        (define other-zerg-w-sum
          (+ w-corruptor w-muta w-hydra w-roach w-zergling w-baneling
             w-lurker w-ultralisk w-viper w-brood-lord w-overseer))
        (define w-ravager
          (if (>= enemy-tanks 2) ; pro-data: >=2 enemy Siege Tanks force >=0.24 normalized Ravager share
              (max w-ravager0 (* 0.35 (max 0.80 other-zerg-w-sum))) ; governor-param: 0.35/(1+0.35)=0.259 >= 0.24 share
              w-ravager0))
        (normalize-weights
         (list (cons 'corruptor w-corruptor)
               (cons 'mutalisk w-muta)
               (cons 'hydralisk w-hydra)
               (cons 'roach w-roach)
               (cons 'ravager w-ravager)
               (cons 'zergling w-zergling)
               (cons 'baneling w-baneling)
               (cons 'lurker w-lurker)
               (cons 'ultralisk w-ultralisk)
               (cons 'viper w-viper)
               (cons 'brood-lord w-brood-lord)
               (cons 'overseer w-overseer)))]
       [else (hasheq)])]))

;; Derive desired tech roots directly from `comp-mix` so the Escrow Engine's DAG
;; root promoter guarantees required tech buildings are never starved.
(define (comp-mix->tech-roots race comp-mix)
  (define (want? sym thresh) (>= (hash-ref comp-mix sym 0.0) thresh))
  (case race
    [(Terran)
     (append
      (if (or (want? 'siege-tank 0.10) (want? 'cyclone 0.10) (want? 'thor 0.05))
          '(factory factory-techlab)
          '())
      (if (want? 'thor 0.05) '(armory) '())
      (if (or (want? 'medivac 0.08) (want? 'viking-fighter 0.08) (want? 'liberator 0.05) (want? 'raven 0.04) (want? 'battlecruiser 0.05))
          '(starport)
          '())
      (if (or (want? 'raven 0.04) (want? 'banshee 0.05) (want? 'battlecruiser 0.05))
          '(starport-techlab)
          '())
      (if (want? 'battlecruiser 0.05) '(fusion-core) '())
      (if (want? 'ghost 0.06)
          '(barracks-techlab ghost-academy)
          '()))]
    [(Protoss)
     (append
      (if (or (want? 'immortal 0.10) (want? 'observer 0.03) (want? 'warp-prism 0.03)
              (want? 'colossus 0.05) (want? 'disruptor 0.06))
          '(robotics-facility)
          '())
      (if (or (want? 'colossus 0.08) (want? 'disruptor 0.06)) '(robotics-bay) '())
      (if (or (want? 'void-ray 0.05) (want? 'phoenix 0.08) (want? 'tempest 0.05)
              (want? 'carrier 0.05) (want? 'mothership 0.02))
          '(stargate)
          '())
      (if (or (want? 'carrier 0.08) (want? 'tempest 0.08) (want? 'mothership 0.02))
          '(fleet-beacon)
          '())
      (if (and (want? 'stalker 0.30) (or (want? 'tempest 0.08) (want? 'carrier 0.08))) ; pro-data: Blink Stalker gap-close root vs capital/kiter air
          '(twilight-council)
          '())
      (if (or (want? 'archon 0.08) (want? 'high-templar 0.06)) ; pro-data: Templar splash tech root threshold
          '(twilight-council templar-archive)
          '())
      (if (want? 'dark-templar 0.06)
          '(twilight-council dark-shrine)
          '()))]
    [(Zerg)
     (append
      (if (or (want? 'roach 0.10) (want? 'ravager 0.08)) '(roach-warren) '())
      (if (want? 'baneling 0.08) '(baneling-nest) '())
      (if (or (want? 'hydralisk 0.10) (want? 'lurker 0.06) (want? 'corruptor 0.10)
              (want? 'mutalisk 0.08) (want? 'overseer 0.02) (want? 'viper 0.05)
              (want? 'ultralisk 0.06) (want? 'brood-lord 0.05))
          '(lair)
          '())
      (if (or (want? 'hydralisk 0.10) (want? 'lurker 0.06)) '(hydralisk-den) '())
      (if (want? 'lurker 0.06) '(lurker-den) '())
      (if (or (want? 'viper 0.05) (want? 'ultralisk 0.06) (want? 'brood-lord 0.05))
          '(infestation-pit hive)
          '())
      (if (want? 'ultralisk 0.06) '(ultralisk-cavern) '())
      (if (or (want? 'corruptor 0.12) (want? 'mutalisk 0.08) (want? 'brood-lord 0.05)) '(spire) '())
      (if (want? 'brood-lord 0.06) '(greater-spire) '()))]
    [else '()]))

;; Continuous OWM arrival-weighted safety floor across all 3 races:
;; Replaces static timer/worker army brakes with `max(16.0, k * owm_enemy_army * p_arrival)`
;; whenever enemy threat / OWM believed army / rush arrival probability is active.
(define (compute-owm-arrival-safety-floor
         #:race race
         #:enemy-race enemy-race
         #:frame frame
         #:nat-frame [nat-f 0]
         #:workers workers
         #:believed-army-supply believed-army-sup
         #:enemy-threat-supply [enemy-threat-supply 0]
         #:under-attack? [under-attack? #f]
         #:stopped-expanding? [stopped-exp? #f]
         #:rush-prob [rush-prob 0.0]
         #:proxy-prob [proxy-prob 0.0]
         #:k [k 0.90]) ; governor-param: parity safety coupling factor
  (define eff-enemy-army
    (max (exact->inexact (max 0 enemy-threat-supply))
         (exact->inexact believed-army-sup)))
  (cond
    [(or (< frame nat-f) (<= eff-enemy-army 0.0)) 0.0]
    [else
     (define sat-arrival
       (cond
         [under-attack? 1.0]
         [(and stopped-exp? (>= workers 16)) 0.95] ; physics: 1 saturated mineral line (16w)
         [(>= workers PRO-INFRA-WORKERS-KNOT-2) 0.92]
         [(>= workers PRO-INFRA-WORKERS-KNOT-1) 0.88]
         [(>= workers 32) 0.85] ; physics: 2 saturated mineral lines (2 * 16w)
         [else 0.0]))
     (define p-arrival
       (min 1.0 (max sat-arrival (exact->inexact rush-prob) (exact->inexact proxy-prob))))
     (if (<= p-arrival 0.0)
         0.0
         (max 16.0 (* k eff-enemy-army p-arrival)))]))

(define NON-COMBAT-EHP-EXCLUDED-SYMS
  '(drone drone-burrowed probe scv mule larva egg cocoon
    overlord overlord-cocoon overlord-transport transport-overlord-cocoon dropperlord
    overseer overseer-siege-mode observer observer-siege-mode
    warp-prism warp-prism-phasing medivac
    changeling changeling-zealot changeling-marine changeling-marine-shield
    changeling-zergling changeling-zergling-wings
    creep-tumor creep-tumor-burrowed creep-tumor-queen point-defense-drone))

(define (compute-unit-counts-combat-ehp u-counts [fallback-army-supply 0.0])
  (define raw-ehp
    (if (hash? u-counts)
        (for/fold ([acc 0.0]) ([(sym cnt) (in-hash u-counts)])
          (if (or (not (symbol? sym))
                  (not (real? cnt))
                  (<= cnt 0)
                  (memq sym NON-COMBAT-EHP-EXCLUDED-SYMS))
              acc
              (let* ([st (sc2-unit-combat-stats sym)]
                     [hp (hash-ref st 'max-hp 80)]
                     [sh (hash-ref st 'max-shield 0)]
                     [u-ehp (+ (exact->inexact (if (real? hp) hp 80))
                               (exact->inexact (if (real? sh) sh 0)))])
                (+ acc (* (exact->inexact cnt) u-ehp)))))
        0.0))
  (if (> raw-ehp 0.0)
      raw-ehp
      (* 55.0 (max 0.0 (exact->inexact fallback-army-supply))))) ; physics: ~55 EHP per LotV army supply

(define (post-pressure-third-base-rebound-ready?
         race
         #:frame [frame 0]
         #:active-bases [active-bases 1]
         #:total-bases [total-bases 1]
         #:workers [workers 12]
         #:ally-army-ehp [ally-ehp 0.0]
         #:imminent-enemy-ehp [imm-ehp 0.0]
         #:defender-bonus [def-bonus 150.0]
         #:under-immediate-attack? [under-atk? #f]
         #:early-crisis? [crisis? #f]
         #:enemy-one-base-allin? [one-base-allin? #f])
  (and (= active-bases 2)
       (= total-bases 2)
       (not under-atk?)
       (not crisis?)
       (not one-base-allin?)
       (>= frame (SC2-SECONDS->FRAMES (if (eq? race 'Zerg) 175.0 245.0))) ; pro-data: Zerg 2:55 / P-T 4:05 post-hold 3rd-base window
       (>= workers (if (eq? race 'Zerg) 28 34)) ; pro-data: ~0.68 2-base saturation rebound threshold
       (>= (+ (exact->inexact ally-ehp) (exact->inexact def-bonus))
           (* 1.05 (max 0.0 (exact->inexact imm-ehp)))))) ; physics: defender EHP covers imminent OWM arrival wave with 5% margin

(define (scenario-weights-has-defensive-lock? scenario-weights [mirror-signals #f])
  (define sw
    (cond
      [(and (list? scenario-weights) (pair? scenario-weights)) scenario-weights]
      [(and (hash? mirror-signals) (pair? (hash-ref mirror-signals 'scenario-weights #f)))
       (hash-ref mirror-signals 'scenario-weights)]
      [else #f]))
  (and (list? sw)
       (ormap (lambda (p)
                (and (pair? p)
                     (memq (car p) '(defensive-anti-allin two-base-timing one-base-allin))
                     (real? (cdr p))
                     (>= (cdr p) 0.20))) ; governor-param: >=20% anti-allin or 2-base scenario weight
              sw)))

(define (derive-post-pressure-third-base-rebound?
         race
         #:frame [frame 0]
         #:active-bases [active-bases 1]
         #:total-bases [total-bases 1]
         #:workers [workers 12]
         #:army-supply [army-supply 0]
         #:enemy-threat-supply [enemy-threat-supply 0]
         #:under-attack? [under-atk? #f]
         #:early-crisis? [crisis? #f]
         #:unit-counts [unit-counts (hasheq)]
         #:ready-bldg-counts [ready-bldg-counts (hasheq)]
         #:enemy-unit-counts [enemy-u-counts (hasheq)]
         #:enemy-building-counts [enemy-b-counts (hasheq)]
         #:owm-summary [owm-summary #f]
         #:mirror-signals [mirror-signals #f]
         #:scenario-weights [scenario-weights #f])
  (define has-owm? (opponent-world-summary? owm-summary))
  (define ally-ehp
    (if (and (hash? mirror-signals) (real? (hash-ref mirror-signals 'ally-army-ehp #f)))
        (exact->inexact (hash-ref mirror-signals 'ally-army-ehp 0.0))
        (compute-unit-counts-combat-ehp unit-counts army-supply)))
  (define ready-def-cnt
    (safe-ht-sum ready-bldg-counts '(bunker shield-battery photon-cannon spine-crawler planetary-fortress)))
  (define def-bonus
    (if (and (hash? mirror-signals) (real? (hash-ref mirror-signals 'defender-bonus #f)))
        (exact->inexact (hash-ref mirror-signals 'defender-bonus 150.0))
        (+ 150.0 (* 100.0 (exact->inexact (min 3 ready-def-cnt)))))) ; physics: ramp/wall + static defense EHP bonus
  (define rush-prob (safe-sig-real mirror-signals 'rush-prob 0.0))
  (define proxy-prob (safe-sig-real mirror-signals 'proxy-all-in-posterior 0.0))
  (define stopped-exp?
    (if has-owm?
        (and (opponent-world-summary-stopped-expanding? owm-summary) #t)
        (safe-sig-bool mirror-signals 'opp-stopped-expanding? #f)))
  (define p-arr
    (if (> enemy-threat-supply 0)
        1.0
        (min 0.90 (+ 0.45 (* 0.35 (max rush-prob proxy-prob)) (if stopped-exp? 0.15 0.0)))))
  (define believed-sup
    (max (if has-owm? (exact->inexact (opponent-world-summary-believed-total-army-supply owm-summary)) 0.0)
         (safe-sig-real mirror-signals 'believed-enemy-army-supply 0.0)))
  (define vis-enemy-ehp (compute-unit-counts-combat-ehp enemy-u-counts 0.0))
  (define threat-ehp (* 55.0 (max 0.0 (exact->inexact enemy-threat-supply)))) ; physics: ~55 EHP per threat supply
  (define imm-ehp
    (if (and (hash? mirror-signals) (real? (hash-ref mirror-signals 'imminent-enemy-ehp #f)))
        (exact->inexact (hash-ref mirror-signals 'imminent-enemy-ehp 0.0))
        (max threat-ehp (* p-arr vis-enemy-ehp) (* 55.0 believed-sup p-arr)))) ; physics: arrival-weighted enemy wave EHP
  (define has-pressure-context?
    (or (> ready-def-cnt 0)
        (> vis-enemy-ehp 0.0)
        (> believed-sup 0.0)
        (> enemy-threat-supply 0)
        (> rush-prob 0.05) ; governor-param: non-zero early rush posterior
        (> proxy-prob 0.05) ; governor-param: non-zero proxy posterior
        stopped-exp?
        (scenario-weights-has-defensive-lock? scenario-weights mirror-signals)
        (and (hash? mirror-signals)
             (or (real? (hash-ref mirror-signals 'imminent-enemy-ehp #f))
                 (real? (hash-ref mirror-signals 'ally-army-ehp #f))))))
  (define enemy-th-cnt
    (safe-ht-sum enemy-b-counts
                 '(hatchery lair hive nexus command-center command-center-flying
                   orbital-command orbital-command-flying planetary-fortress)))
  (define est-enemy-bases
    (max enemy-th-cnt
         (if has-owm?
             (max (opponent-world-summary-confirmed-bases owm-summary)
                  (owm-estimated-enemy-bases owm-summary))
             (inexact->exact (floor (max (safe-sig-real mirror-signals 'enemy-bases 0.0)
                                         (safe-sig-real mirror-signals 'enemy-estimated-bases 0.0)))))))
  (define explicit-1b-allin
    (and (hash? mirror-signals)
         (boolean? (hash-ref mirror-signals 'enemy-one-base-allin? 'unset))
         (hash-ref mirror-signals 'enemy-one-base-allin? #f)))
  (define inferred-1b-allin?
    (and (<= est-enemy-bases 1)
         (< frame (SC2-SECONDS->FRAMES 330.0)) ; pro-data: 1-base all-in window (< 5:30)
         (< (+ ally-ehp def-bonus) (+ (* 1.35 (max imm-ehp vis-enemy-ehp)) 250.0)) ; physics: uncrushed 1-base wave
         (or (>= proxy-prob 0.50)
             (safe-sig-bool mirror-signals 'enemy-missing-main-prod? #f)
             (>= (safe-ht-count enemy-b-counts 'photon-cannon) 1)
             (and (safe-sig-bool mirror-signals 'enemy-1base-double-gas? #f)
                  (>= rush-prob 0.45))
             (and (or (safe-sig-bool mirror-signals 'enemy-early-pool? #f)
                      (>= rush-prob 0.55))
                  (or (>= (safe-ht-count enemy-u-counts 'zergling) 8)
                      (>= (safe-ht-count enemy-u-counts 'baneling) 2)
                      (>= (safe-ht-count enemy-u-counts 'roach) 5)
                      (>= (safe-ht-count enemy-u-counts 'marauder) 3)
                      (>= (safe-ht-count enemy-u-counts 'zealot) 4))))))
  (define one-base-allin?
    (if (and (hash? mirror-signals) (boolean? (hash-ref mirror-signals 'enemy-one-base-allin? 'unset)))
        explicit-1b-allin
        inferred-1b-allin?))
  (and has-pressure-context?
       (post-pressure-third-base-rebound-ready?
        race
        #:frame frame
        #:active-bases active-bases
        #:total-bases total-bases
        #:workers workers
        #:ally-army-ehp ally-ehp
        #:imminent-enemy-ehp imm-ehp
        #:defender-bonus def-bonus
        #:under-immediate-attack? under-atk?
        #:early-crisis? crisis?
        #:enemy-one-base-allin? one-base-allin?)))

(define (extract-third-base-progress mirror-signals [in-progress-tech-etas #f] [race 'Terran])
  (define sig-bp (safe-sig-real mirror-signals 'third-base-progress -1.0))
  (cond
    [(>= sig-bp 0.0) sig-bp]
    [(hash? in-progress-tech-etas)
     (define th-sym (case race [(Zerg) 'hatchery] [(Terran) 'command-center] [else 'nexus]))
     (define eta (hash-ref in-progress-tech-etas th-sym #f))
     (define build-sec (case race [(Zerg) 71.0] [(Terran) 71.0] [else 71.0]))
     (if (and (real? eta) (>= eta 0.0))
         (max 0.0 (min 1.0 (- 1.0 (/ (exact->inexact eta) build-sec))))
         0.0)]
    [else 0.0]))

(define (third-base-vespene-ramp-ready?
         race
         #:active-bases [active-bases 1]
         #:total-bases [total-bases 1]
         #:third-base-progress [third-bp 0.0]
         #:workers [workers 12]
         #:minerals [minerals 50]
         #:gas [gas 0]
         #:under-immediate-attack? [under-atk? #f]
         #:early-crisis? [crisis? #f])
  (and (>= total-bases 3)
       (or (>= active-bases 3)
           (>= (exact->inexact third-bp) 0.65)) ; pro-data: 3rd Town Hall completed or >=65% progress
       (not under-atk?)
       (not crisis?)
       (>= workers (if (eq? race 'Zerg) 40 42)) ; pro-data: 3-base 5th-6th gas worker ramp (40Z / 42P-T)
       (>= minerals 150) ; physics: 2x geyser mineral floor (150M)
       (< gas 350))) ; governor-param: suppress 5th-6th gas ramp when floating >=350G

(define (third-base-vespene-ramp-target-geysers
         race
         #:active-bases [active-bases 1]
         #:total-bases [total-bases 1]
         #:third-base-progress [third-bp 0.0]
         #:workers [workers 12]
         #:minerals [minerals 50]
         #:gas [gas 0]
         #:under-immediate-attack? [under-atk? #f]
         #:early-crisis? [crisis? #f])
  (if (third-base-vespene-ramp-ready?
       race
       #:active-bases active-bases
       #:total-bases total-bases
       #:third-base-progress third-bp
       #:workers workers
       #:minerals minerals
       #:gas gas
       #:under-immediate-attack? under-atk?
       #:early-crisis? crisis?)
      6
      0))

(define (build-macro-game-plan
         #:race race
         #:enemy-race enemy-race
         #:frame frame
         #:workers workers
         #:active-bases active-bases
         #:total-bases total-bases
         #:army-supply army-supply
         #:enemy-threat-supply enemy-threat-supply
         #:under-attack? under-attack?
         #:enemy-unit-counts [enemy-u-counts (hasheq)]
         #:enemy-building-counts [enemy-b-counts (hasheq)]
         #:ready-bldg-counts [ready-bldg-counts (hasheq)]
         #:total-bldg-counts [total-bldg-counts (hasheq)]
         #:unit-counts [unit-counts (hasheq)]
         #:owm-summary [owm-summary #f]
         #:mirror-signals [mirror-signals #f]
         #:cheese-spec [cheese-spec #f]
         #:cheese-phase [cheese-phase #f]
         #:supply-used [supply-used 12]
         #:minerals [minerals 50]
         #:gas [gas 0]
         #:min-base-half-deplete-sec [min-base-half-deplete-sec #f]
         #:expiring-base-count [expiring-base-count #f]
         #:enemy-anti-counter-hint [enemy-anti-counter-hint #f]
         #:scenario-weights [scenario-weights #f]
         #:threat-covered? [threat-covered? 'unset])
  (define eff-scenario-weights
    (cond
      [(and (list? scenario-weights) (pair? scenario-weights)) scenario-weights]
      [(and (hash? mirror-signals) (pair? (hash-ref mirror-signals 'scenario-weights #f)))
       (hash-ref mirror-signals 'scenario-weights)]
      [else #f]))
  (define eff-threat-covered?
    (cond
      [(boolean? threat-covered?) threat-covered?]
      [(and (hash? mirror-signals) (boolean? (hash-ref mirror-signals 'threat-covered? 'unset)))
       (hash-ref mirror-signals 'threat-covered?)]
      [else #t]))
  (define eff-min-half-deplete-sec
    (cond
      [(real? min-base-half-deplete-sec) (exact->inexact min-base-half-deplete-sec)]
      [(hash? mirror-signals) (safe-sig-real mirror-signals 'min-base-half-deplete-sec +inf.0)]
      [else +inf.0]))
  (define eff-expiring-bases
    (cond
      [(real? expiring-base-count) (max 0 (inexact->exact (floor (exact->inexact expiring-base-count))))]
      [(hash? mirror-signals) (max 0 (inexact->exact (floor (safe-sig-real mirror-signals 'expiring-base-count 0.0))))]
      [else 0]))
  (define eff-anti-counter-hint
    (or enemy-anti-counter-hint
        (and (hash? mirror-signals) (hash-ref mirror-signals 'enemy-anti-counter-hint #f))))
  (define race-th-lead-sec (race-townhall-half-deplete-lead-sec race))
  (define half-deplete-lead-due?
    (or (and (>= eff-min-half-deplete-sec 0.0)
             (<= eff-min-half-deplete-sec race-th-lead-sec))
        (and (= eff-min-half-deplete-sec +inf.0)
             (> eff-expiring-bases 0))))
  (define cheese-active?
    (and (cheese-build-spec? cheese-spec)
         (not (memq cheese-phase '(fallback follow-up done)))))
  (define curve (lookup-pro-matchup-curve race enemy-race))
  (define owm-ht (extract-7dim-owm-signals owm-summary mirror-signals frame race enemy-race))

  (define pro-w (pro-target-workers-at race enemy-race frame
                                       #:scenario-weights eff-scenario-weights))
  (define pro-bases (pro-target-bases-at race enemy-race frame
                                         #:scenario-weights eff-scenario-weights
                                         #:threat-covered? eff-threat-covered?))
  (define pro-army-sup (pro-target-army-supply-at race enemy-race frame
                                                  #:scenario-weights eff-scenario-weights))
  (define nat-f (pro-natural-frame race enemy-race
                                   #:scenario-weights eff-scenario-weights))
  (define third-f (pro-third-frame race enemy-race
                                   #:scenario-weights eff-scenario-weights
                                   #:threat-covered? eff-threat-covered?))
  (void third-f)

  (define enemy-bases (hash-ref owm-ht 'estimated-bases 1))
  (define enemy-workers (hash-ref owm-ht 'estimated-workers 12.0))
  (define enemy-geysers (hash-ref owm-ht 'estimated-geysers 0))
  (define stopped-exp? (hash-ref owm-ht 'stopped-expanding? #f))
  (define hidden-gas? (hash-ref owm-ht 'hidden-gas-tech-risk? #f))
  (define unseen-gas (hash-ref owm-ht 'unaccounted-gas 0.0))
  (define believed-army-sup (hash-ref owm-ht 'believed-army-supply 0.0))
  (define enemy-upg-adv (hash-ref owm-ht 'enemy-upgrade-advantage 0.0))
  (define rush-prob (hash-ref owm-ht 'rush-prob 0.0))
  (define proxy-prob (hash-ref owm-ht 'proxy-prob 0.0))
  (define turtle-prob (hash-ref owm-ht 'turtle-prob 0.0))
  (define enemy-siege-cnt (hash-ref owm-ht 'enemy-siege-count 0))

  ;; Posture classification from live threat + 7-dim OWM
  (define posture
    (cond
      [cheese-active? 'cheese-commit]
      [(or (and under-attack? (< army-supply (* 1.15 (max 4.0 enemy-threat-supply))))
           (>= rush-prob 0.55)
           (>= proxy-prob 0.55))
       'defend-rush]
      [(or stopped-exp?
           (and (> believed-army-sup 0.0)
                (< army-supply (* 0.70 believed-army-sup))))
       'counter-timing]
      [(or (>= turtle-prob 0.45) (>= enemy-siege-cnt 3))
       'anti-turtle]
      [else 'macro-expand]))

  ;; Target bases: Pro-curve + OWM enemy-base lead (Zerg +1 base lead; anti-turtle +1)
  (define post-pressure-rebound-3rd?
    (and (not cheese-active?)
         (derive-post-pressure-third-base-rebound?
          race
          #:frame frame
          #:active-bases active-bases
          #:total-bases total-bases
          #:workers workers
          #:army-supply army-supply
          #:enemy-threat-supply enemy-threat-supply
          #:under-attack? under-attack?
          #:early-crisis? (and (eq? posture 'defend-rush) under-attack?)
          #:unit-counts unit-counts
          #:ready-bldg-counts ready-bldg-counts
          #:enemy-unit-counts enemy-u-counts
          #:enemy-building-counts enemy-b-counts
          #:owm-summary owm-summary
          #:mirror-signals mirror-signals
          #:scenario-weights eff-scenario-weights)))
  (define two-base-oversat-3rd?
    (two-base-oversaturated-third-due?
     race
     #:active-bases active-bases
     #:total-bases total-bases
     #:workers workers
     #:army-supply army-supply
     #:enemy-threat-supply enemy-threat-supply
     #:under-attack? under-attack?
     #:cheese-active? cheese-active?))
  (define matchup-base-lead (if (eq? race 'Zerg) 1 0))
  (define raw-target-bases
    (if cheese-active?
        (cheese-build-spec-max-bases cheese-spec)
        (let* ([base-tgt
                (min 6
                     (max pro-bases
                          (if (or post-pressure-rebound-3rd? two-base-oversat-3rd?) 3 0) ; physics: 3rd base target on 2-base oversaturation or post-hold rebound
                          (+ enemy-bases matchup-base-lead
                             (if (eq? posture 'anti-turtle) 1 0))))])
          (if (and half-deplete-lead-due? (not (eq? posture 'defend-rush)))
              (min 7 (max base-tgt (add1 total-bases)))
              base-tgt))))

  ;; Worker target cap: Pro-backed max saturation per active/pending base, adjusted
  ;; by Version C cap when active and dynamic 4+ base / post-maxout trim in endgame.
  (define race-macro-cap (case race [(Zerg) 76] [(Protoss) 70] [else 66]))
  (define pending-bases (max 0 (- total-bases active-bases)))
  (define worker-target-cap
    (cond
      [cheese-active?
       (cheese-build-spec-worker-cap cheese-spec)]
      [(or (>= active-bases SC2-ENDGAME-TRIM-MIN-BASES)
           (>= supply-used SC2-ENDGAME-TRIM-MIN-SUPPLY)) ; pro-data: 4+ base / 188+ supply endgame cap
       (compute-endgame-worker-cap
        race
        #:active-bases active-bases
        #:pending-bases pending-bases
        #:pro-worker-target pro-w
        #:supply-used supply-used
        #:minerals minerals
        #:gas gas
        #:orbital-count (safe-ht-count total-bldg-counts 'orbital-command)
        #:live-workers workers)]
      [else
       (min race-macro-cap
            (max (inexact->exact (ceiling pro-w))
                 (+ (* 22 active-bases) (* 10 pending-bases))))]))

  ;; Continuous OWM arrival-weighted army safety floor across ALL 3 races:
  ;; Replaces static timer/worker army brakes with `max(16.0, k * owm_enemy_army * p_arrival)`.
  (define army-parity-floor
    (compute-owm-arrival-safety-floor
     #:race race
     #:enemy-race enemy-race
     #:frame frame
     #:nat-frame nat-f
     #:workers workers
     #:believed-army-supply believed-army-sup
     #:enemy-threat-supply enemy-threat-supply
     #:under-attack? under-attack?
     #:stopped-expanding? stopped-exp?
     #:rush-prob rush-prob
     #:proxy-prob proxy-prob))
  (define army-deficit?
    (and (> army-parity-floor 0.0)
         (< (exact->inexact army-supply) army-parity-floor)))

  ;; Upgrade catch-up urgency from Dim 6 (OWM/Mirror upgrade delta)
  (define upgrade-catchup-urgent?
    (and (>= enemy-upg-adv 1.0)
         (not (eq? posture 'defend-rush))
         (>= active-bases 2)))

  ;; Tech/cloak defense urgency from Dim 3 (OWM hidden gas tech + unaccounted gas)
  (define tech-defense-urgent?
    (or hidden-gas?
        (and (>= enemy-geysers 2) (>= unseen-gas 150.0))))

  ;; Continuous expansion urgency [0.0, 2.0]
  (define worker-sat-ratio
    (/ (exact->inexact (max 0 workers))
       (exact->inexact (max 1 (* 16 (max 1 active-bases))))))
  (define expand-urgency0
    (cond
      [cheese-active? (if (< total-bases raw-target-bases) 0.8 0.0)]
      [(eq? posture 'defend-rush) 0.0]
      [(>= total-bases raw-target-bases)
       (if (>= worker-sat-ratio 0.95) 0.7 0.0)]
      [else
       (min 2.0
            (+ (if (> raw-target-bases total-bases) 0.8 0.0)
               (if (>= worker-sat-ratio 0.85) 0.6 0.0)
               (if (> enemy-workers (+ workers 6)) 0.3 0.0)
               (if (eq? posture 'anti-turtle) 0.4 0.0)
               (if army-deficit? -0.5 0.0)))]))
  (define expand-urgency
    (cond
      [two-base-oversat-3rd?
       (min 2.0 (max expand-urgency0 1.45))] ; physics: urgent 3rd base when 2-base worker saturation >=95%
      [(and half-deplete-lead-due?
            (not cheese-active?)
            (not (eq? posture 'defend-rush)))
       (min 2.0 (max expand-urgency0 1.35))]
      [post-pressure-rebound-3rd?
       (min 2.0 (max expand-urgency0 1.25))]
      [else expand-urgency0]))

  ;; Target composition & derived Terran addon goals (fixes Reactor-locked Factory!)
  (define comp-mix
    (compute-target-comp-mix race enemy-race enemy-u-counts enemy-b-counts
                             owm-ht cheese-spec cheese-active?
                             #:frame frame
                             #:supply-used supply-used
                             #:ready-bldg-counts ready-bldg-counts
                             #:enemy-anti-counter-hint eff-anti-counter-hint))
  (define raw-desired-tech-roots (comp-mix->tech-roots race comp-mix))
  (define desired-tech-roots
    (if (and (eq? race 'Zerg)
             (>= (safe-ht-sum enemy-u-counts '(siege-tank siege-tank-sieged)) 4) ; pro-data: >=4 enemy Siege Tanks T3 unlock
             (>= active-bases 3) ; pro-data: >=3 active bases Zerg T3 economy
             (> (safe-ht-sum ready-bldg-counts '(lair hive)) 0)) ; physics: ready Lair/Hive tech prereq
        (remove-duplicates
         (append raw-desired-tech-roots
                 '(infestation-pit hive)
                 (if (<= (safe-ht-sum enemy-u-counts '(tempest carrier battlecruiser mothership brood-lord)) 0) ; physics: Brood Lord branch when not pure capital air
                     '(spire greater-spire)
                     '()))
         eq?)
        raw-desired-tech-roots))

  (define fac-cnt (max 1 (safe-ht-count total-bldg-counts 'factory)))
  (define sp-cnt  (max 1 (safe-ht-count total-bldg-counts 'starport)))
  (define need-fac-tl?
    (and (eq? race 'Terran)
         (or (>= (hash-ref comp-mix 'siege-tank 0.0) 0.08)
             (>= (hash-ref comp-mix 'cyclone 0.0) 0.08)
             (>= (hash-ref comp-mix 'thor 0.0) 0.05))))
  (define need-sp-tl?
    (and (eq? race 'Terran)
         (or (>= (hash-ref comp-mix 'raven 0.0) 0.04)
             (>= (hash-ref comp-mix 'banshee 0.0) 0.05)
             (>= (hash-ref comp-mix 'battlecruiser 0.0) 0.05))))
  (define desired-fac-tl-cnt (if need-fac-tl? fac-cnt 0))
  (define desired-sp-tl-cnt  (if need-sp-tl? (min 1 sp-cnt) 0))

  ;; Target geysers from Pro worker thresholds + gas-heavy comp tilt + 3rd-base 5th-6th gas ramp
  (define g-thresh (pro-matchup-curve-gas-worker-thresholds curve))
  (define base-geysers
    (for/sum ([wt (in-list g-thresh)])
      (if (>= workers wt) 1 0)))
  (define plan-third-bp
    (extract-third-base-progress
     mirror-signals
     (and (hash? mirror-signals) (hash-ref mirror-signals 'in-progress-tech-etas #f))
     race))
  (define ramp-5th-6th-geysers
    (third-base-vespene-ramp-target-geysers
     race
     #:active-bases active-bases
     #:total-bases total-bases
     #:third-base-progress plan-third-bp
     #:workers workers
     #:minerals minerals
     #:gas gas
     #:under-immediate-attack? under-attack?
     #:early-crisis? (and (eq? posture 'defend-rush) under-attack?)))
  (define raw-target-gas-geysers
    (min (* 2 (max 1 total-bases))
         (max base-geysers
              ramp-5th-6th-geysers
              (if (or need-fac-tl?
                      (>= (hash-ref comp-mix 'corruptor 0.0) 0.15)
                      (>= (hash-ref comp-mix 'colossus 0.0) 0.10))
                  (min (* 2 (max 1 active-bases)) 2)
                  0))))
  (define target-gas-geysers
    (cond
      [(mineral-starved-extra-geyser-suppressed? raw-target-gas-geysers minerals gas)
       (min raw-target-gas-geysers SC2-EXTRA-GEYSER-SUPPRESS-MIN-GEYSERS)] ; pro-data: cap <=2 geysers when <135M & >=260G
      [(and (>= gas SC2-GAS-FLOAT-PULL-THRESHOLD)
            (< active-bases 4)) ; pro-data: <4 bases high-gas float cap
       (min raw-target-gas-geysers 4)] ; governor-param: <=4 geysers when >=600G
      [else raw-target-gas-geysers]))

  (macro-game-plan
   race enemy-race frame posture
   worker-target-cap pro-w raw-target-bases target-gas-geysers
   army-parity-floor army-deficit? upgrade-catchup-urgent? tech-defense-urgent?
   expand-urgency comp-mix
   need-fac-tl? need-sp-tl? desired-fac-tl-cnt desired-sp-tl-cnt
   desired-tech-roots owm-ht cheese-active?))

(define (macro-game-plan-desired-addons plan)
  (if (macro-game-plan? plan)
      (hasheq 'factory-techlab? (macro-game-plan-desired-factory-techlab? plan)
              'starport-techlab? (macro-game-plan-desired-starport-techlab? plan)
              'factory-techlab-count (macro-game-plan-desired-factory-techlab-cnt plan)
              'starport-techlab-count (macro-game-plan-desired-starport-techlab-cnt plan))
      (hasheq 'factory-techlab? #f
              'starport-techlab? #f
              'factory-techlab-count 0
              'starport-techlab-count 0)))

(define (macro-game-plan-comp-weight plan sym)
  (if (macro-game-plan? plan)
      (hash-ref (macro-game-plan-comp-mix plan) sym 0.0)
      0.0))

(define (macro-game-plan-tier-for-category cat urgent?)
  (cond
    [(or (eq? cat 'supply) urgent?) 'T0]
    [(memq cat '(counter-tech expansion)) 'T1]
    [(memq cat '(combat-unit worker)) 'T2]
    [(memq cat '(production-scaling tech-upgrade)) 'T3]
    [else 'T4]))

;; =============================================================================
;; Declarative Dynamic Goal-Spec Synthesis (Loop 90 Wave 3)
;; Extracted from `lib/priority-macro-brain.rkt` into cohesive Layer-2 track
;; planners (`Tracks 1..7`) with explicit tech-graph operations & inputs.
;; =============================================================================

(struct plan-synth-ops
  (sc2-tech-node-race
   sc2-tech-node-kind
   sc2-tech-node-category
   sc2-tech-node-prereqs
   normalize-brain-sym
   same-brain-sym?
   lookup-sc2-tech-node
   bldg-count-equivalent
   unit-count-equivalent
   addon-parent-facility
   addon-parent-slot-state
   facility-addon-slot-occupied?
   is-aa-or-detection-answer?
   morph-source-unit-count
   unit-count-for-goal
   sc2-tech-prereqs-ready?
   sc2-tech-already-satisfied?
   resolve-missing-prereq-chain
   speculative-late-tech-unit-deferred?
   T3-TECH-STRUCT-SYMS
   T3-CANONICAL-STRUCT-SYMS
   t3-explicit-rush-intent-matches?
   t3-tech-authorized?
   post-t3-tech-expand-due?
   enemy-wall-assessment-static-defense-count
   protoss-unwalled-adept-target
   slice15-choke-static-def-syms
   slice15-race-counter-list-from-opp
   pro-min-workers-for-next-gas-bldg
   terran-effective-desired-factories
   zerg-t3-obsolete-unbuilt?
   depletion-or-mirror-expand-due?
   pvt-immortal-robo-bay-due?
   early-worker-rush-suppressed-sym?
   protoss-air-upgrade-gate-ok?
   bug5-gated-upgrade-prereq-spec)
  #:transparent)

(struct plan-synth-input
  (race
   enemy-race
   frame
   minerals
   gas
   supply-used
   workers
   active-bases
   ready-bldg-counts
   total-bldg-counts
   unit-counts
   researched-upgrades
   pending-upgrades
   open-facility-slots
   army-supply
   enemy-threat-supply
   under-attack?
   requires-detection?
   enemy-u-counts
   enemy-b-counts
   ws-enemy-wall-assessment
   ws-enemy-wall-open?
   ws-total-adepts-produced
   ws-total-zerglings-produced
   effective-phase-supply
   all-upgs
   raw-mirror-signals
   ws-depleting-bases
   ws-natural-blocked?
   eff-req-aa?
   eff-req-det?
   opp-cap-air-override?
   opp-rec-counters
   loss-recovery-ht
   loss-recovery-mode
   post-bo-goals
   post-bo-deviated?
   suppress-opening-harass?
   sg-unit-caps
   sg-rec-units
   sg-rec-upgs
   sg-desired-bases
   sg-upg-escalation?
   sg-upg-mult
   sg-desired-upg-bays
   sg-desired-upg-bay-sym
   sg-high-bank-inject?
   sg-macro-inject-structs
   sg-mirror-min-bases
   sg-unit-allowed?
   benchmark-targets
   has-ready-armory?
   enemy-cap-air?
   enemy-cap-air-ground-aa?
   desired-thors
   ship-weap-due?
   zvp-stargate-threat?
   keep-spire-aa?
   aa-effective?
   pvt-fast-kiter-threat?
   tvp-cannon-contain?
   desired-spores
   has-lair-or-hive-ready?
   desired-overseers
   desired-droppers
   total-gas-bldgs
   suppress-tvp-extra-rax?
   crisis-defer?
   severe-crisis-static-def?
   enemy-air-combat-cnt-plan
   defer-stargate?
   live-slots?
   peaceful?
   early-zero-army-attack?
   root-combat-facility-ready?
   early-enemy-combat-arrived?
   early-worker-rush-active?
   under-early-rush-crisis?
   plan-supply-sym
   plan-cur-supply-cnt
   plan-total-townhalls
   plan-zero-townhall-rebuild?
   supply-lockout-active?
   steps-so-far
   elapsed-sec
   due-upgs
   due-units
   plan-believed-opp-army
   zerg-t3-on?
   repaired-prereqs
   terran-medivac-bio-cap-plan)
  #:transparent)

(define (synthesize-plan-goal-specs
         ops in
         #:min-base-half-deplete-sec [kw-min-half-deplete-sec #f]
         #:expiring-base-count [kw-expiring-bases #f]
         #:enemy-anti-counter-hint [kw-anti-counter-hint #f])
  (match-define (plan-synth-ops
    sc2-tech-node-race
    sc2-tech-node-kind
    sc2-tech-node-category
    sc2-tech-node-prereqs
    normalize-brain-sym
    same-brain-sym?
    lookup-sc2-tech-node
    bldg-count-equivalent
    unit-count-equivalent
    addon-parent-facility
    addon-parent-slot-state
    facility-addon-slot-occupied?
    is-aa-or-detection-answer?
    morph-source-unit-count
    unit-count-for-goal
    sc2-tech-prereqs-ready?
    sc2-tech-already-satisfied?
    resolve-missing-prereq-chain
    speculative-late-tech-unit-deferred?
    T3-TECH-STRUCT-SYMS
    T3-CANONICAL-STRUCT-SYMS
    t3-explicit-rush-intent-matches?
    t3-tech-authorized?
    post-t3-tech-expand-due?
    enemy-wall-assessment-static-defense-count
    protoss-unwalled-adept-target
    slice15-choke-static-def-syms
    slice15-race-counter-list-from-opp
    pro-min-workers-for-next-gas-bldg
    terran-effective-desired-factories
    zerg-t3-obsolete-unbuilt?
    depletion-or-mirror-expand-due?
    pvt-immortal-robo-bay-due?
    early-worker-rush-suppressed-sym?
    protoss-air-upgrade-gate-ok?
    bug5-gated-upgrade-prereq-spec)
    ops)
  (match-define (plan-synth-input
    race
    enemy-race
    frame
    minerals
    gas
    supply-used
    workers
    active-bases
    ready-bldg-counts
    total-bldg-counts
    unit-counts
    researched-upgrades
    pending-upgrades
    open-facility-slots
    army-supply
    enemy-threat-supply
    under-attack?
    requires-detection?
    enemy-u-counts
    enemy-b-counts
    ws-enemy-wall-assessment
    ws-enemy-wall-open?
    ws-total-adepts-produced
    ws-total-zerglings-produced
    effective-phase-supply
    all-upgs
    raw-mirror-signals
    ws-depleting-bases
    ws-natural-blocked?
    eff-req-aa?
    eff-req-det?
    opp-cap-air-override?
    opp-rec-counters
    loss-recovery-ht
    loss-recovery-mode
    post-bo-goals
    post-bo-deviated?
    suppress-opening-harass?
    sg-unit-caps
    sg-rec-units
    sg-rec-upgs
    sg-desired-bases
    sg-upg-escalation?
    sg-upg-mult
    sg-desired-upg-bays
    sg-desired-upg-bay-sym
    sg-high-bank-inject?
    sg-macro-inject-structs
    sg-mirror-min-bases
    sg-unit-allowed?
    benchmark-targets
    has-ready-armory?
    enemy-cap-air?
    enemy-cap-air-ground-aa?
    desired-thors
    ship-weap-due?
    zvp-stargate-threat?
    keep-spire-aa?
    aa-effective?
    pvt-fast-kiter-threat?
    tvp-cannon-contain?
    desired-spores
    has-lair-or-hive-ready?
    desired-overseers
    desired-droppers
    total-gas-bldgs
    suppress-tvp-extra-rax?
    crisis-defer?
    severe-crisis-static-def?
    enemy-air-combat-cnt-plan
    defer-stargate?
    live-slots?
    peaceful?
    early-zero-army-attack?
    root-combat-facility-ready?
    early-enemy-combat-arrived?
    early-worker-rush-active?
    under-early-rush-crisis?
    plan-supply-sym
    plan-cur-supply-cnt
    plan-total-townhalls
    plan-zero-townhall-rebuild?
    supply-lockout-active?
    steps-so-far
    elapsed-sec
    due-upgs
    due-units
    plan-believed-opp-army
    zerg-t3-on?
    repaired-prereqs
    terran-medivac-bio-cap-plan)
    in)
  (define endgame-cycling-dir
    (if (>= supply-used SC2-ENDGAME-CYCLING-MIN-SUPPLY) ; pro-data: post-190 supply quality ratchet
        (evaluate-maxout-supply-cycling
         race
         #:supply-used supply-used
         #:minerals minerals
         #:gas gas
         #:ally-units
         (if (hash? unit-counts)
             (for*/list ([(usym ucnt) (in-hash unit-counts)]
                         #:when (and (symbol? usym) (exact-integer? ucnt) (> ucnt 0))
                         [_i (in-range (min ucnt 60))])
               (hasheq 'type-sym usym))
             '())
         #:ready-bldg-counts ready-bldg-counts
         #:researched-upgrades researched-upgrades
         #:under-immediate-attack? (or under-attack? (> enemy-threat-supply 0)))
        #f))
  (define plan-enemy-reaper-cnt (unit-count-equivalent enemy-u-counts 'reaper))
  (define plan-terran-anti-mass-reaper?
    (terran-anti-mass-reaper-deficit-raw?
     race frame plan-enemy-reaper-cnt
     (unit-count-equivalent unit-counts 'hellion)
     (unit-count-equivalent unit-counts 'marauder)
     (unit-count-equivalent unit-counts 'siege-tank)))
  (define raw-goal-specs '())
  (define (add-goal-spec! id track kind target-count weight reason)
    (define nsym (normalize-brain-sym id))
    (define geyser-cap-active?
      (and (eq? kind 'build)
           (memq nsym '(extractor assimilator refinery))
           (mineral-starved-extra-geyser-suppressed?
            SC2-EXTRA-GEYSER-SUPPRESS-MIN-GEYSERS minerals gas)))
    (define eff-target-count
      (cond
        [(and (eq? race 'Terran) (eq? nsym 'medivac) (eq? kind 'train))
         (min target-count terran-medivac-bio-cap-plan)]
        [geyser-cap-active?
         (min target-count SC2-EXTRA-GEYSER-SUPPRESS-MIN-GEYSERS)] ; pro-data: cap <=2 geysers when <135M & >=260G
        [(and plan-terran-anti-mass-reaper?
              (< minerals 600) ; physics: 600M surplus bank floor before naked 3rd Barracks
              (eq? nsym 'barracks)
              (eq? kind 'build)
              (> target-count 2)) ; pro-data: <=2 Barracks before Reaper counter parity
         2] ; pro-data: cap Barracks <=2 while anti-Reaper counters are under-built
        [else target-count]))
    (define extra-geyser-blocked?
      (and geyser-cap-active?
           (mineral-starved-extra-geyser-suppressed?
            (bldg-count-equivalent total-bldg-counts nsym) minerals gas)))
    (define anti-reaper-naked-rax3-blocked?
      (and plan-terran-anti-mass-reaper?
           (< minerals 600) ; physics: 600M surplus bank floor before naked 3rd Barracks
           (eq? nsym 'barracks)
           (eq? kind 'build)
           (>= (bldg-count-equivalent total-bldg-counts 'barracks) 2))) ; pro-data: block 3rd+ Barracks under mass Reapers
    (define eff-weight
      (if (and plan-terran-anti-mass-reaper?
               (< minerals 600) ; physics: 600M surplus bank floor before unescorted CommandCenter
               (eq? nsym 'command-center)
               (memq kind '(build expand))
               (>= plan-total-townhalls 1) ; physics: preserve 0-TownHall emergency rebuild
               (> eff-target-count 1)) ; physics: demote unescorted 2nd/3rd CC below Reaper counters
          (min weight 360.0) ; governor-param: keep unescorted CC strictly below anti-Reaper counter priority
          weight))
    (define medivac-cap-ok?
      (or (not (and (eq? race 'Terran) (eq? nsym 'medivac) (eq? kind 'train)))
          (and (> eff-target-count 0)
               (< (unit-count-equivalent unit-counts 'medivac) eff-target-count))))
    (define not-crisis-def?
      (not (crisis-deferred-sym? nsym crisis-defer?
                                 #:defer-stargate? defer-stargate?
                                 #:keep-ship-weapons? ship-weap-due?
                                 #:keep-spire-aa? keep-spire-aa?)))
    (define upg-gate-ok?
      (or (not (eq? kind 'research))
          (and (upgrade-allowed-by-unit-and-order-gates?
                race nsym frame workers
                ready-bldg-counts total-bldg-counts unit-counts
                researched-upgrades pending-upgrades)
               (protoss-air-upgrade-gate-ok? nsym total-bldg-counts unit-counts))))
    (define endgame-t1-ok?
      (or (not (eq? kind 'train))
          (eq? track 'survival-supply)
          (not (suppress-low-density-t1-filler? endgame-cycling-dir nsym))))
    (cond
      [(and (lookup-sc2-tech-node id)
            (not extra-geyser-blocked?)
            (not anti-reaper-naked-rax3-blocked?)
            upg-gate-ok?
            not-crisis-def?
            medivac-cap-ok?
            endgame-t1-ok?)
       (set! raw-goal-specs
             (cons (list id track kind eff-target-count eff-weight reason)
                   raw-goal-specs))]
      [(and (eq? kind 'research)
            (not upg-gate-ok?)
            not-crisis-def?
            (memq reason '(macro-tech-plan timing-upgrade-plan))
            (sc2-tech-prereqs-ready? nsym ready-bldg-counts unit-counts))
       (define sub
         (bug5-gated-upgrade-prereq-spec
          race nsym ready-bldg-counts researched-upgrades pending-upgrades))
       (when (and sub (lookup-sc2-tech-node (second sub)))
         (define p-kind (first sub))
         (define p-sym (second sub))
         (define p-tgt (third sub))
         (define p-track (if (eq? p-kind 'research) 'tech-infrastructure 'army-production))
         (set! raw-goal-specs
               (cons (list p-sym p-track p-kind p-tgt (max weight 488.0) 'bug5-upgrade-prereq)
                     raw-goal-specs)))]))


  (define (emit-track1-survival-goals!)
    ;; Track 1: Survival, Zero-TownHall Rebuild, Hard Supply-Lockout Unblock, Worker-Rush Override & Broken Prereq Repair
    (when plan-zero-townhall-rebuild?
      (add-goal-spec! (case race [(Zerg) 'hatchery] [(Terran) 'command-center] [else 'nexus])
                      'survival-supply
                      'build
                      1
                      2500.0
                      'zero-townhall-rebuild))
    (when supply-lockout-active?
      (add-goal-spec! plan-supply-sym
                      'survival-supply
                      (if (eq? race 'Zerg) 'train 'build)
                      (add1 plan-cur-supply-cnt)
                      980.0
                      'emergency-supply-unblock))

    (when (and (<= plan-total-townhalls 1)
               (natural-expansion-window-active?
                race frame workers plan-total-townhalls
                ready-bldg-counts total-bldg-counts
                under-attack? enemy-threat-supply
                (or under-early-rush-crisis?
                    early-enemy-combat-arrived?
                    (and (> enemy-threat-supply 0)
                         (< army-supply (+ enemy-threat-supply 2))))
                #:enemy-race enemy-race))
      ;; W4-P0-1c + W5-P0-2-belief: 620.0 in early opening (< 5400f & < 36 supply);
      ;; keep 1-base natural expansion at 560.0 up to 7200f (5:20) when not under-attack
      ;; so PvP 1-base Nexus never stalls forever behind Twilight/Forge/Robo, then 484.0 after.
      (add-goal-spec! (case race [(Zerg) 'hatchery] [(Terran) 'command-center] [else 'nexus])
                      'economy-expansion 'build 2
                      (cond
                        [(and (eq? race 'Protoss) (eq? enemy-race 'Protoss)
                              (>= frame (SC2-SECONDS->FRAMES 150.0)) (< frame (SC2-SECONDS->FRAMES 321.43)) ; pro-data: 2:30-5:20 peaceful PvP natural expand
                              (or (and (not under-attack?) (<= enemy-threat-supply 0))
                                  (and (< enemy-threat-supply 4.0)
                                       (not enemy-cap-air?)
                                       (= (bldg-count-equivalent enemy-b-counts 'dark-shrine) 0))))
                         740.0]
                        [(and (< frame (SC2-SECONDS->FRAMES 241.07)) (< supply-used 36)) 620.0]
                        [(and (< frame (SC2-SECONDS->FRAMES 321.43)) (not under-attack?)) 560.0]
                        [else 484.0])
                      'pro-benchmark-natural-expand))

    (when under-early-rush-crisis?
      (cond
        [(not root-combat-facility-ready?)
         (case race
           [(Zerg)
            (when (= (bldg-count-equivalent total-bldg-counts 'spawning-pool) 0)
              (add-goal-spec! 'spawning-pool 'survival-supply 'build 1 590.0 'emergency-rush-defense))]
           [(Terran)
            (when (= (bldg-count-equivalent total-bldg-counts 'supply-depot) 0)
              (add-goal-spec! 'supply-depot 'survival-supply 'build 1 595.0 'emergency-rush-defense))
            (add-goal-spec! 'barracks 'survival-supply 'build 1 590.0 'emergency-rush-defense)]
           [else
            (when (= (bldg-count-equivalent total-bldg-counts 'pylon) 0)
              (add-goal-spec! 'pylon 'survival-supply 'build 1 595.0 'emergency-rush-defense))
            (add-goal-spec! 'gateway 'survival-supply 'build 1 590.0 'emergency-rush-defense)])]
        [(< army-supply (max 8 (+ enemy-threat-supply 4)))
         (case race
           [(Zerg)
            (define zerg-wr-lings-first?
              (and early-worker-rush-active?
                   (< (unit-count-equivalent unit-counts 'zergling) 6)))
            (add-goal-spec! 'zergling 'survival-supply 'train 8
                            (if zerg-wr-lings-first? 680.0 (if early-worker-rush-active? 660.0 540.0))
                            'emergency-rush-defense)
            (add-goal-spec! 'spine-crawler 'survival-supply 'build 1
                            (if (and early-worker-rush-active?
                                     (not zerg-wr-lings-first?)
                                     (= (bldg-count-equivalent total-bldg-counts 'spine-crawler) 0))
                                680.0
                                515.0)
                            'emergency-rush-defense)]
           [(Terran)
            (add-goal-spec! 'marine 'survival-supply 'train 6 (if early-worker-rush-active? 660.0 540.0) 'emergency-rush-defense)
            (unless early-worker-rush-active?
              (add-goal-spec! 'bunker 'survival-supply 'build 1 515.0 'emergency-rush-defense))]
           [else
            (define pvz-early-ling-flood-rush?
              (and (eq? enemy-race 'Zerg)
                   (not early-worker-rush-active?)
                   (< frame (SC2-SECONDS->FRAMES 187.5))
                   (not pvt-fast-kiter-threat?)
                   (or (and (< frame (SC2-SECONDS->FRAMES 85.0))
                            (> (bldg-count-equivalent enemy-b-counts 'spawning-pool) 0))
                       (and (< frame (SC2-SECONDS->FRAMES 120.0))
                            (> (bldg-count-equivalent enemy-b-counts 'spawning-pool) 0)
                            (> enemy-threat-supply 0))
                       (>= (unit-count-equivalent enemy-u-counts 'zergling) 6)
                       (and (>= (unit-count-equivalent enemy-u-counts 'zergling) 4)
                            (or (> enemy-threat-supply 0) (< frame (SC2-SECONDS->FRAMES 120.0))))
                       (and early-enemy-combat-arrived?
                            (or under-attack? (>= enemy-threat-supply 2.0)))
                       under-early-rush-crisis?)))
            (cond
              [(and early-worker-rush-active?
                    (< (unit-count-equivalent unit-counts 'zealot) 2))
               (add-goal-spec! 'zealot 'survival-supply 'train 2 660.0 'early-worker-rush-defense)]
              [(and pvz-early-ling-flood-rush?
                    (< (unit-count-equivalent unit-counts 'zealot) 4))
               (add-goal-spec! 'zealot 'survival-supply 'train 4 660.0 'pvz-ling-flood-zealots)]
              [(> (bldg-count-equivalent ready-bldg-counts 'cybernetics-core) 0)
               (add-goal-spec! 'stalker 'survival-supply 'train 4 555.0 'emergency-rush-defense)
               (add-goal-spec! 'adept 'survival-supply 'train 2 545.0 'emergency-rush-defense)
               (unless pvt-fast-kiter-threat?
                 (add-goal-spec! 'zealot 'survival-supply 'train 2 530.0 'emergency-rush-defense))
               (add-goal-spec! 'shield-battery 'survival-supply 'build 1 520.0 'emergency-rush-defense)]
              [else
               (when (= (bldg-count-equivalent total-bldg-counts 'cybernetics-core) 0)
                 (add-goal-spec! 'cybernetics-core 'survival-supply 'build 1 552.0 'emergency-rush-defense))
               (add-goal-spec! 'zealot 'survival-supply 'train 2 540.0 'emergency-rush-defense)])])]))

    (for ([rep-sym (in-list repaired-prereqs)]
          [idx (in-naturals 0)])
      (define node (lookup-sc2-tech-node rep-sym))
      (when node
        (define root-repair?
          (or (not live-slots?)
              peaceful?
              (not root-combat-facility-ready?)
              (memq rep-sym '(spawning-pool barracks gateway pylon supply-depot overlord))))
        (define w (if root-repair? (- 560.0 (* 4.0 idx)) 160.0))
        (add-goal-spec! rep-sym 'survival-supply (sc2-tech-node-kind node) 1 w 'prereq-repair)))

    (void))

  (define (emit-track2-milestone-and-timing-goals!)
    ;; Track 2 & 3 & 4: Evaluate ALL eligible Matchup Plan Milestones concurrently (not a FIFO queue!)
    (define zerg-hatch-first-opening?
      (and (eq? race 'Zerg)
           (< plan-total-townhalls 2)
           (not under-attack?)
           (not under-early-rush-crisis?)
           (<= enemy-threat-supply 1.5)
           (<= frame (SC2-SECONDS->FRAMES 107.14))
           (not (not (findf (lambda (g)
                              (match g
                                [(pro-bo-goal kind sym _ _ _ _)
                                 (and (eq? kind 'expand) (eq? sym 'hatchery))]
                                [_ #f]))
                            steps-so-far)))))
    (define macro-step-rank 0)
    (define seen-step-keys (make-hash))
    (for ([g (in-list steps-so-far)])
      (match-define (pro-bo-goal kind sym tgt-cnt min-sup _ _tgt-sec) g)
      (hash-set! seen-step-keys (cons kind (normalize-brain-sym sym)) #t)
      (define redundant-scaling-fac-with-idle-slots?
        (and live-slots?
             (or (and (eq? sym 'barracks)
                      (< minerals 225) ; physics: resource bank plan threshold
                      (let ([cur-rax (bldg-count-equivalent total-bldg-counts 'barracks)]
                            [open-rax (hash-ref open-facility-slots 'barracks 0)])
                        (and (>= cur-rax 1)
                             (or (>= open-rax 2)
                                 (and (>= cur-rax 2) (>= open-rax 1))))))
                 (and (eq? sym 'gateway)
                      (< minerals 275) ; physics: resource bank plan threshold
                      (let ([cur-gw (bldg-count-equivalent total-bldg-counts 'gateway)]
                            [open-gw (+ (hash-ref open-facility-slots 'gateway 0)
                                        (hash-ref open-facility-slots 'warp-gate 0))])
                        (and (>= cur-gw 1)
                             (or (>= cur-gw 2)
                                 (> (bldg-count-equivalent ready-bldg-counts 'cybernetics-core) 0))
                             (or (>= open-gw 2)
                                 (and (>= cur-gw 2) (>= open-gw 1)))))))))
      (define protoss-1base-2nd-gas-capped?
        (and (eq? race 'Protoss)
             (eq? sym 'assimilator)
             (<= active-bases 1)
             (< plan-total-townhalls 2)
             (>= (bldg-count-equivalent total-bldg-counts 'assimilator) 1)
             (or (not (memq enemy-race '(Protoss Random)))
                 (and (< (bldg-count-equivalent total-bldg-counts 'gateway) 2)
                      (< workers 17))) ; pro-data: matchup worker/supply milestone
             (not under-early-rush-crisis?)))
      (define extra-geyser-deferred-by-gas-bank?
        (and (memq sym '(extractor refinery assimilator))
             (let* ([cur-gb (bldg-count-equivalent total-bldg-counts sym)]
                    [synth-third-bp (extract-third-base-progress raw-mirror-signals #f race)]
                    [vespene-ramp-5-6?
                     (and (< cur-gb 6)
                          (third-base-vespene-ramp-ready?
                           race
                           #:active-bases active-bases
                           #:total-bases plan-total-townhalls
                           #:third-base-progress synth-third-bp
                           #:workers workers
                           #:minerals minerals
                           #:gas gas
                           #:under-immediate-attack? under-attack?
                           #:early-crisis? under-early-rush-crisis?))]
                    [zerg-cap-air-gas-needed?
                     (and (eq? race 'Zerg)
                          (eq? sym 'extractor)
                          (or enemy-cap-air? opp-cap-air-override?)
                          (< gas 200) ; physics: resource bank plan threshold
                          (< cur-gb 4)
                          (>= workers 14))]) ; pro-data: minimum 1-base gas worker floor
               (or (and (not vespene-ramp-5-6?)
                        (not (gas-building-cap-ok? cur-gb active-bases)))
                   (and (not zerg-cap-air-gas-needed?)
                        (not vespene-ramp-5-6?)
                        (< workers (pro-min-workers-for-next-gas-bldg race enemy-race cur-gb)))
                   early-zero-army-attack?
                   (and supply-lockout-active?
                        (< minerals (+ (sc2-min-cost plan-supply-sym 100) (sc2-min-cost sym 75))))
                   protoss-1base-2nd-gas-capped?
                   ;; L22-P0-2 (`#36/#6 PvZ`): Strictly gate Protoss Assimilator #1 behind Gateway #1
                   ;; (Pro 14-Pylon -> 16-Gateway -> 17-Assimilator) across ALL Protoss openings!
                   (and (eq? race 'Protoss)
                        (eq? sym 'assimilator)
                        (< (bldg-count-equivalent total-bldg-counts 'gateway) 1))
                   ;; L22-P0-2 (`#35 TvZ`): Defer Refinery #1 until wall SupplyDepot #2 starts!
                   (and (eq? race 'Terran)
                        (eq? enemy-race 'Zerg)
                        (eq? sym 'refinery)
                        (= (bldg-count-equivalent total-bldg-counts 'supply-depot) 1)
                        (>= (bldg-count-equivalent total-bldg-counts 'barracks) 1)
                        (>= supply-used 16) ; pro-data: matchup worker/supply milestone
                        (< minerals 400) ; physics: resource bank plan threshold
                        (not under-early-rush-crisis?))
                   (mineral-starved-extra-geyser-suppressed? cur-gb minerals gas)
                   (and (> cur-gb 0)
                        (>= gas (cond
                                  [vespene-ramp-5-6? 350]
                                  [(>= active-bases 4) SC2-GAS-FLOAT-PULL-THRESHOLD]
                                  [(and (>= cur-gb 2) (>= workers 42)) 450] ; pro-data: matchup worker/supply milestone
                                  [else 250])))))))
      (define late-tech-deferred-by-low-army?
        (and live-slots?
             (or (and (eq? sym 'armory)
                      (< army-supply 18)
                      (not (>= active-bases 3))
                      (not (and (eq? race 'Terran) enemy-cap-air?))
                      (not (ormap (lambda (r) (same-brain-sym? sym r)) repaired-prereqs)))
                 (and (memq sym T3-TECH-STRUCT-SYMS)
                      (not (t3-tech-authorized?
                            sym
                            #:race race #:enemy-race enemy-race
                            #:active-bases active-bases #:workers workers
                            #:army-supply army-supply #:gas gas
                            #:total-gas-bldgs total-gas-bldgs
                            #:believed-opp-army plan-believed-opp-army
                            #:ready-bldg-counts ready-bldg-counts
                            #:total-bldg-counts total-bldg-counts
                            #:enemy-unit-counts enemy-u-counts
                            #:steps-so-far steps-so-far
                            #:post-bo-goals post-bo-goals
                            #:mirror-signals raw-mirror-signals
                            #:effective-phase-supply effective-phase-supply
                            #:under-attack? under-attack?
                            #:enemy-threat-supply enemy-threat-supply
                            #:under-early-rush-crisis? under-early-rush-crisis?
                            #:crisis-defer? crisis-defer?
                            #:enemy-cap-air? enemy-cap-air?
                            #:opp-cap-air-override? opp-cap-air-override?
                            #:repaired-prereq? (and (ormap (lambda (r) (same-brain-sym? sym r)) repaired-prereqs) #t)))))))
      (define zerg-hatch-first-defer?
        (and zerg-hatch-first-opening?
             (memq sym '(extractor spawning-pool))
             (< minerals 450) ; physics: resource bank plan threshold
             (not (ormap (lambda (r) (same-brain-sym? sym r)) repaired-prereqs))))
      (define suppressed-extra-tvp-rax?
        (and suppress-tvp-extra-rax?
             (eq? sym 'barracks)
             (>= (bldg-count-equivalent total-bldg-counts 'barracks) 1)))
      (define suppressed-kiter-zealot?
        (and pvt-fast-kiter-threat?
             (eq? sym 'zealot)
             (> (bldg-count-equivalent ready-bldg-counts 'cybernetics-core) 0)))
      (define nsym (normalize-brain-sym sym))
      (define suppressed-by-post-bo?
        (and (eq? kind 'train)
             (not (sg-unit-allowed? nsym))))
      (define eff-tgt-cnt
        (if (and (eq? kind 'train) (hash-has-key? sg-unit-caps nsym))
            (min tgt-cnt (hash-ref sg-unit-caps nsym tgt-cnt))
            tgt-cnt))
      (unless (or redundant-scaling-fac-with-idle-slots?
                  extra-geyser-deferred-by-gas-bank?
                  late-tech-deferred-by-low-army?
                  (and early-worker-rush-active?
                       (early-worker-rush-suppressed-sym? race sym unit-counts army-supply total-bldg-counts))
                  (and zerg-t3-on? (zerg-t3-obsolete-unbuilt? sym total-bldg-counts))
                  zerg-hatch-first-defer?
                  suppressed-extra-tvp-rax?
                  suppressed-kiter-zealot?
                  suppressed-by-post-bo?
                  (< eff-tgt-cnt 1))
        (cond
          [(eq? kind 'expand)
           (define exp-w
             (cond
               [(and supply-lockout-active?
                     (< minerals (+ (sc2-min-cost plan-supply-sym 100) (sc2-min-cost sym 300))))
                25.0]
               [(or peaceful? zerg-hatch-first-opening?)
                (max 466.0 (- 476.0 (* 2.0 macro-step-rank)))]
               [else 42.0]))
           (set! macro-step-rank (add1 macro-step-rank))
           (add-goal-spec! sym 'economy-expansion 'expand eff-tgt-cnt exp-w 'expansion-plan)]
          [(memq kind '(build morph research addon))
           (define non-defensive-tech-under-attack?
             (and live-slots?
                  (not peaceful?)
                  root-combat-facility-ready?
                  (not (is-aa-or-detection-answer?
                        sym
                        (or aa-effective?
                            (and (eq? race 'Protoss) (protoss-enemy-capital-air? enemy-u-counts)))
                        eff-req-det?))
                  (or (and (eq? kind 'research)
                           (or under-attack? (< army-supply (+ enemy-threat-supply 6))))
                      (memq sym '(lair hive spire greater-spire infestation-pit ultralisk-cavern evolution-chamber
                                  engineering-bay armory ghost-academy fusion-core
                                  twilight-council forge robotics-bay fleet-beacon templar-archive dark-shrine)))))
           (define addon-ready-free?
             (and (addon-parent-facility sym)
                  peaceful?
                  (>= workers 20) ; pro-data: matchup worker/supply milestone
                  (not non-defensive-tech-under-attack?)
                  (eq? (addon-parent-slot-state sym ready-bldg-counts total-bldg-counts)
                       'ready-slot-free)))
           (define tech-w
             (cond
               [non-defensive-tech-under-attack? 140.0]
               [addon-ready-free? (max 478.0 (- 476.0 (* 3.5 macro-step-rank)))]
               [else (max 442.0 (- 476.0 (* 3.5 macro-step-rank)))]))
           (set! macro-step-rank (add1 macro-step-rank))
           (add-goal-spec! sym 'tech-infrastructure kind eff-tgt-cnt tech-w 'macro-tech-plan)]
          [(eq? kind 'train)
           (define cur-queens (unit-count-equivalent unit-counts 'queen))
           (define queen-defer?
             (and (eq? sym 'queen)
                  (or under-attack? (> enemy-threat-supply 2))
                  (< army-supply 4)))
           (define queen-sat-defer?
             (and (eq? sym 'queen)
                  (not (or zvp-stargate-threat? enemy-cap-air?))
                  (< workers (min 42 (* 14 active-bases)))
                  (>= cur-queens active-bases)))
           (define gas-locked-0g?
             (and live-slots?
                  peaceful?
                  (>= gas 80)
                  (>= army-supply 4)
                  (memq sym '(zergling marine zealot hellion))))
           (define past-opening-window?
             (and (> effective-phase-supply (+ min-sup 6))
                  (or (memq sym '(overlord zergling marine zealot hellion))
                      (> (unit-count-equivalent unit-counts sym) 0))))
           (define unfulfilled-unique-bo-train?
             (and peaceful?
                  (not (memq sym '(overlord zergling marine zealot hellion)))
                  (= (unit-count-equivalent unit-counts sym) 0)
                  (sc2-tech-prereqs-ready? sym ready-bldg-counts unit-counts)))
           ;; L63B (`#1752` Bug #3A): During peaceful <4:30 Zerg opening (<34 workers), keep
           ;; Zerglings beyond 4 (6 ZvZ) strictly below `drone@488.0` so Larvae fuel Drones!
           (define peaceful-zerg-excess-ling?
             (and (eq? race 'Zerg)
                  peaceful?
                  (< frame (SC2-SECONDS->FRAMES 270.0))
                  (< workers 34) ; pro-data: matchup worker/supply milestone
                  (eq? sym 'zergling)
                  (>= (unit-count-equivalent unit-counts 'zergling)
                      (if (eq? enemy-race 'Zerg) 6 4))))
           (define train-w
             (cond
               [queen-defer? 80.0]
               [queen-sat-defer? 120.0]
               [peaceful-zerg-excess-ling? 380.0]
               [(or gas-locked-0g? past-opening-window?) 390.0]
               [unfulfilled-unique-bo-train? 494.0]
               [peaceful? 466.0]
               [else 420.0]))
           (add-goal-spec! sym 'army-production 'train eff-tgt-cnt train-w 'army-milestone-plan)])))

    ;; Track 2d (W15-P0-1 Tier A): Explicit Strategic T3 Tech-Rush Goal Injection & Post-T3 Expand Coupling
    (for ([t3-sym (in-list T3-CANONICAL-STRUCT-SYMS)])
      (define t3-nd (lookup-sc2-tech-node t3-sym))
      (when (and t3-nd
                 (eq? (sc2-tech-node-race t3-nd) race)
                 (= (bldg-count-equivalent total-bldg-counts t3-sym) 0)
                 (not under-early-rush-crisis?)
                 (not crisis-defer?)
                 (not (and under-attack? (< army-supply (+ enemy-threat-supply 4))))
                 (t3-explicit-rush-intent-matches?
                  t3-sym steps-so-far post-bo-goals raw-mirror-signals
                  effective-phase-supply workers active-bases))
        (add-goal-spec! t3-sym 'tech-infrastructure (sc2-tech-node-kind t3-nd) 1 575.0 'explicit-t3-tech-plan)))
    (when (post-t3-tech-expand-due?
           race active-bases plan-total-townhalls workers
           army-supply enemy-threat-supply total-bldg-counts
           #:under-attack? under-attack?
           #:under-early-rush-crisis? under-early-rush-crisis?
           #:crisis-defer? crisis-defer?
           #:natural-blocked? ws-natural-blocked?)
      (define plan-expand-sym
        (case race [(Zerg) 'hatchery] [(Terran) 'command-center] [else 'nexus]))
      (add-goal-spec! plan-expand-sym 'economy-expansion 'expand (add1 active-bases) 565.0 'post-t3-tech-expand))

    ;; Track 2c: Empirical Pro Upgrade & Unit Clock Timings (`frame > 0`)
    (define under-sat-econ?
      (and peaceful?
           (< workers (min 36 (* 16 active-bases)))))
    (define (timing-goal-needs-extra-occupied-parent? sym)
      (define prereqs-ready? (sc2-tech-prereqs-ready? sym ready-bldg-counts unit-counts))
      (and (not prereqs-ready?)
           (not (and eff-req-det? (eq? (normalize-brain-sym sym) 'raven)))
           (let ([chain (resolve-missing-prereq-chain sym ready-bldg-counts total-bldg-counts)])
             (and (pair? chain)
                  (let ([first-m (first chain)])
                    (and (memq first-m '(barracks factory starport))
                         (> (bldg-count-equivalent total-bldg-counts first-m) 0)
                         (let* ([nd (lookup-sc2-tech-node sym)]
                                [ps (if nd (sc2-tech-node-prereqs nd) '())])
                           (not (ormap (lambda (psym)
                                         (define npsym (normalize-brain-sym psym))
                                         (or (hash-has-key? seen-step-keys (cons 'build npsym))
                                             (hash-has-key? seen-step-keys (cons 'addon npsym))))
                                       ps)))))))))
    (when (> frame 0)
      (for ([up (in-list due-upgs)])
        (define sym (pro-upgrade-timing-upgrade-sym up))
        (define ssec (exact->inexact (pro-upgrade-timing-start-sec up)))
        (unless (or (hash-has-key? seen-step-keys (cons 'research (normalize-brain-sym sym)))
                    (sc2-tech-already-satisfied? sym total-bldg-counts researched-upgrades pending-upgrades 1)
                    (timing-goal-needs-extra-occupied-parent? sym))
          (define timing-prereqs-ready? (sc2-tech-prereqs-ready? sym ready-bldg-counts unit-counts))
          (define non-defensive-under-attack?
            (and live-slots?
                 (not peaceful?)
                 root-combat-facility-ready?
                 (not (is-aa-or-detection-answer? sym aa-effective? eff-req-det?))
                 (or under-attack? (< army-supply (+ enemy-threat-supply 6)))))
          (define upg-w
            (cond
              [non-defensive-under-attack? 140.0]
              [(not timing-prereqs-ready?) (if under-sat-econ? 422.0 430.0)]
              [(>= elapsed-sec ssec) (if under-sat-econ? 428.0 510.0)]
              [else (if under-sat-econ? 422.0 438.0)]))
          (add-goal-spec! sym 'tech-infrastructure 'research 1 upg-w 'timing-upgrade-plan)))
      (for ([ut (in-list due-units)])
        (define sym (pro-unit-timing-unit-sym ut))
        (define nsym (normalize-brain-sym sym))
        (define raw-tgt-cnt (pro-unit-timing-target-count ut))
        (define tgt-cnt
          (if (hash-has-key? sg-unit-caps nsym)
              (min raw-tgt-cnt (hash-ref sg-unit-caps nsym raw-tgt-cnt))
              raw-tgt-cnt))
        (define min-sup (pro-unit-timing-min-supply ut))
        (define tsec (exact->inexact (pro-unit-timing-target-sec ut)))
        (define cur-cnt (unit-count-equivalent unit-counts sym))
        (unless (or (< tgt-cnt 1)
                    (>= cur-cnt tgt-cnt)
                    (not (sg-unit-allowed? nsym cur-cnt))
                    (hash-has-key? seen-step-keys (cons 'train nsym))
                    (timing-goal-needs-extra-occupied-parent? sym)
                    (and pvt-fast-kiter-threat?
                         (eq? sym 'zealot)
                         (> (bldg-count-equivalent ready-bldg-counts 'cybernetics-core) 0))
                    (and (eq? sym 'overlord) (> effective-phase-supply (+ min-sup 12))))
          (define timing-prereqs-ready? (sc2-tech-prereqs-ready? sym ready-bldg-counts unit-counts))
          (define queen-defer?
            (and (eq? sym 'queen)
                 (or under-attack? (> enemy-threat-supply 2))
                 (< army-supply 4)))
          (define queen-sat-defer?
            (and (eq? sym 'queen)
                 (not (or zvp-stargate-threat? enemy-cap-air?))
                 (< workers (min 42 (* 14 active-bases)))
                 (>= (unit-count-equivalent unit-counts 'queen) active-bases)))
          (define past-unit-window?
            (and (> effective-phase-supply (+ min-sup 12))
                 (or (>= cur-cnt 1)
                     (memq sym '(reaper adept)))))
          (unless past-unit-window?
            (define unit-w
              (cond
                [queen-defer? 80.0]
                [queen-sat-defer? 120.0]
                [(not peaceful?) 420.0]
                [(not timing-prereqs-ready?) (if under-sat-econ? 422.0 430.0)]
                [(and (>= elapsed-sec tsec) (not under-sat-econ?)) 436.0]
                [else 424.0]))
            (add-goal-spec! sym 'army-production 'train tgt-cnt unit-w 'timing-unit-plan)))))

    seen-step-keys)

  (define (emit-track2b-and-3b-opening-goals!)
    ;; Track 2b: Zerg Per-Base + Creep/Defense Queen Engine (W8-P0-2-belief: hard-capped at min(8, bases + 3, SC2-MAX-QUEENS-CAP),
    ;; L37-P0-1 `#25/#73`: surged to >= 7 Queens vs confirmed Banshee / >= 2 StarportTechLabs until >= 6 Hydras+Corruptors!)
    (define cur-queens (unit-count-equivalent unit-counts 'queen))
    (define early-aggro? (or under-attack? (> enemy-threat-supply 0)))
    (define zerg-mass-banshee-plan?
      (and (eq? race 'Zerg)
           (or (>= (unit-count-equivalent enemy-u-counts 'banshee) 3)
               (and (>= (unit-count-equivalent enemy-u-counts 'banshee) 2)
                    (or (>= (bldg-count-equivalent enemy-b-counts 'starport) 2)
                        (>= (bldg-count-equivalent enemy-b-counts 'starport-techlab) 2))))))
    (define zerg-anti-muta-plan?
      (and (eq? race 'Zerg)
           (or (>= (unit-count-equivalent enemy-u-counts 'mutalisk) 2)
               (and (or (> (bldg-count-equivalent enemy-b-counts 'spire) 0)
                        (> (bldg-count-equivalent enemy-b-counts 'greater-spire) 0))
                    (>= frame (SC2-SECONDS->FRAMES 240.0))))))
    (define zerg-banshee-queen-surge-plan?
      (and (eq? race 'Zerg)
           (or (>= (unit-count-equivalent enemy-u-counts 'banshee) 1)
               (>= (bldg-count-equivalent enemy-b-counts 'starport-techlab) 2)
               zerg-anti-muta-plan?)
           (or (= (+ (bldg-count-equivalent total-bldg-counts 'hydralisk-den)
                     (bldg-count-equivalent total-bldg-counts 'spire)
                     (bldg-count-equivalent total-bldg-counts 'greater-spire))
                  0)
               (< (+ (unit-count-equivalent unit-counts 'hydralisk)
                     (unit-count-equivalent unit-counts 'corruptor))
                  (if zerg-mass-banshee-plan? 12 (if zerg-anti-muta-plan? 8 6))))))
    (define zerg-void-ray-heavy-plan?
      (and (eq? race 'Zerg)
           (or (>= (+ (unit-count-equivalent enemy-u-counts 'void-ray)
                      (unit-count-equivalent enemy-u-counts 'voidray))
                   3)
               enemy-cap-air?
               (and zvp-stargate-threat?
                    (>= (+ (unit-count-equivalent enemy-u-counts 'void-ray)
                           (unit-count-equivalent enemy-u-counts 'voidray)
                           (unit-count-equivalent enemy-u-counts 'phoenix)
                           (unit-count-equivalent enemy-u-counts 'oracle)
                           (unit-count-equivalent enemy-u-counts 'carrier)
                           (unit-count-equivalent enemy-u-counts 'tempest)
                           (unit-count-equivalent enemy-u-counts 'banshee)
                           (unit-count-equivalent enemy-u-counts 'mutalisk))
                        4)))))
    (define zerg-queen-hard-cap
      (if zerg-void-ray-heavy-plan?
          (min 10 (max 8 (+ (max 1 active-bases) 6)))
          (min (if zerg-mass-banshee-plan? 8 8) SC2-MAX-QUEENS-CAP
               (max (cond [zerg-mass-banshee-plan? 8]
                          [zerg-banshee-queen-surge-plan? 7]
                          [else 0])
                    (+ (max 1 active-bases) 3)))))
    (define desired-queens
      (min zerg-queen-hard-cap
           (cond
             [zerg-void-ray-heavy-plan? 10]
             [(and (eq? race 'Zerg) enemy-cap-air?) SC2-MAX-QUEENS-CAP]
             [zerg-mass-banshee-plan? 8]
             [zerg-banshee-queen-surge-plan? 7]
             [else (desired-zerg-queen-count active-bases zvp-stargate-threat? early-aggro?)])))
    (when (and (eq? race 'Zerg)
               (> (bldg-count-equivalent ready-bldg-counts 'spawning-pool) 0)
               (< cur-queens desired-queens))
      ;; L49-W1B (`#1155`/`#1157`): Scale peaceful Zerg Queens to 2->3->4 on Pro pace
      ;; (`Queen #2 @ 2:05-2:31`, `Queen #3 @ 2:53-3:34`, `Queen #4 @ 3:36-4:24`), strictly non-blocking under attack!
      (define plan-unwalled-speedling-punish?
        (and ws-enemy-wall-open?
             (memq enemy-race '(Protoss Terran))
             (>= frame (SC2-SECONDS->FRAMES 120.0))
             (<= frame (SC2-SECONDS->FRAMES 255.0))
             (not under-attack?)
             (<= enemy-threat-supply 0)
             (not under-early-rush-crisis?)
             (not eff-req-aa?)
             (not eff-req-det?)
             (not enemy-cap-air?)
             (= (enemy-wall-assessment-static-defense-count ws-enemy-wall-assessment) 0)
             (= (bldg-count-equivalent enemy-b-counts 'photon-cannon) 0)
             (= (bldg-count-equivalent enemy-b-counts 'bunker) 0)
             (>= plan-total-townhalls 2)
             (>= workers 19) ; pro-data: matchup worker/supply milestone
             (> (bldg-count-equivalent ready-bldg-counts 'spawning-pool) 0)
             (or (has-upgrade-sym? 'metabolic-boost all-upgs)
                 (memq 'metabolic-boost researched-upgrades)
                 (memq 'metabolic-boost pending-upgrades)
                 (memq 'zergling-movementspeed researched-upgrades)
                 (memq 'zergling-movementspeed pending-upgrades)
                 (memq 'zerg-ling-metabolic-boost researched-upgrades)
                 (memq 'zerg-ling-metabolic-boost pending-upgrades))
             (< (max (unit-count-equivalent unit-counts 'zergling)
                     (if (exact-nonnegative-integer? ws-total-zerglings-produced)
                         ws-total-zerglings-produced
                         0))
                16)))
      (define zerg-pro-early-queen-target
        (cond
          [(< plan-total-townhalls 2) 2]
          [plan-unwalled-speedling-punish? 2]
          [(>= plan-total-townhalls 3) 4]
          [(or (> (+ (bldg-count-equivalent total-bldg-counts 'roach-warren)
                     (bldg-count-equivalent total-bldg-counts 'baneling-nest)) 0)
               (and (< gas 100) ; physics: resource bank plan threshold
                    (or (>= workers 22) (>= frame (SC2-SECONDS->FRAMES 160.0)))))
           3]
          [else 2]))
      (define zerg-pro-early-queen?
        (and live-slots?
             peaceful?
             (>= workers 16) ; pro-data: matchup worker/supply milestone
             (< cur-queens zerg-pro-early-queen-target)))
      (define queen-drone-sat-defer?
        (and (not zerg-pro-early-queen?)
             (not (or zvp-stargate-threat? enemy-cap-air?))
             (< workers (min 42 (* 14 active-bases)))
             (>= cur-queens active-bases)))
      (add-goal-spec! 'queen 'economy-expansion 'train desired-queens
                      (cond
                        [(and (not (or zvp-stargate-threat? enemy-cap-air? eff-req-aa?))
                              (or under-attack? (> enemy-threat-supply army-supply)))
                         80.0]
                        [(and (or under-attack? (> enemy-threat-supply 2)) (< army-supply 4)) 80.0]
                        [(or zvp-stargate-threat? enemy-cap-air?) 495.0]
                        [zerg-pro-early-queen? 518.0]
                        [queen-drone-sat-defer? 120.0]
                        [(and live-slots? peaceful? (< cur-queens active-bases)) 445.0]
                        [(and live-slots? peaceful?) 432.0]
                        [else 230.0])
                      'larva-inject-engine))

    ;; W5-P0-3-belief (PvZ): On 1 base vs Zerg with ready Gateway & 0 combat units, train Zealot #1
    ;; immediately (580.0 > CyberCore 565.0) so the PvZ wall door is NEVER left empty (`#36`).
    ;; W5-P0-3-belief + W6-P0-4-belief + Loop 85: PvZ 1-base Zealot #1 ahead of CyberCore, AND under
    ;; early Pool/Ling flood (including latched mirror early-pool/rush signal) pump continuous Zealots (>= 4)!
    (define plan-mirror-rush-prob
      (if (hash? raw-mirror-signals)
          (max (let ([v (or (hash-ref raw-mirror-signals 'rush-prob #f)
                            (hash-ref raw-mirror-signals 'bayesian-rush #f)
                            0.0)])
                 (if (real? v) (exact->inexact v) 0.0))
               (let ([p (hash-ref raw-mirror-signals 'proxy-all-in-posterior 0.0)])
                 (if (real? p) (exact->inexact p) 0.0)))
          0.0))
    (define plan-mirror-enemy-early-pool?
      (and (hash? raw-mirror-signals)
           (not (not (hash-ref raw-mirror-signals 'enemy-early-pool? #f)))))
    (define plan-mirror-1base-2gas?
      (and (hash? raw-mirror-signals)
           (not (not (hash-ref raw-mirror-signals 'enemy-1base-double-gas? #f)))))
    (define plan-mirror-missing-main-prod?
      (and (hash? raw-mirror-signals)
           (not (not (hash-ref raw-mirror-signals 'enemy-missing-main-prod? #f)))))
    (define plan-l85-proxy-or-1base-aggro?
      (and (< frame (SC2-SECONDS->FRAMES 330.0))
           (not early-worker-rush-active?)
           (or (>= plan-mirror-rush-prob 0.55)
               plan-mirror-1base-2gas?
               plan-mirror-missing-main-prod?)))
    (define pvz-early-ling-flood-plan?
      (and (eq? race 'Protoss)
           (eq? enemy-race 'Zerg)
           (< frame (SC2-SECONDS->FRAMES 187.5))
           (not pvt-fast-kiter-threat?)
           (or (and (< frame (SC2-SECONDS->FRAMES 160.71))
                    (or plan-mirror-enemy-early-pool?
                        (>= plan-mirror-rush-prob 0.55)))
               (and (< frame (SC2-SECONDS->FRAMES 85.0))
                    (> (bldg-count-equivalent enemy-b-counts 'spawning-pool) 0))
               (and (< frame (SC2-SECONDS->FRAMES 120.0))
                    (> (bldg-count-equivalent enemy-b-counts 'spawning-pool) 0)
                    (> enemy-threat-supply 0))
               (>= (unit-count-equivalent enemy-u-counts 'zergling) 6)
               (and (>= (unit-count-equivalent enemy-u-counts 'zergling) 4)
                    (or (> enemy-threat-supply 0) (< frame (SC2-SECONDS->FRAMES 120.0))))
               (and early-enemy-combat-arrived?
                    (< frame (SC2-SECONDS->FRAMES 160.71))
                    (or under-attack? (>= enemy-threat-supply 2.0)))
               under-early-rush-crisis?)))
    (when (and pvz-early-ling-flood-plan?
               (> (+ (bldg-count-equivalent ready-bldg-counts 'gateway)
                     (bldg-count-equivalent ready-bldg-counts 'warp-gate))
                  0)
               (< (unit-count-equivalent unit-counts 'zealot) 4))
      (add-goal-spec! 'zealot 'survival-supply 'train 4 660.0 'pvz-ling-flood-zealots))
    (when (and (eq? race 'Protoss)
               (eq? enemy-race 'Zerg)
               (<= active-bases 1)
               (> (+ (bldg-count-equivalent ready-bldg-counts 'gateway)
                     (bldg-count-equivalent ready-bldg-counts 'warp-gate))
                  0)
               (< army-supply 2)
               (= (unit-count-equivalent unit-counts 'zealot) 0)
               (not pvt-fast-kiter-threat?))
      (add-goal-spec! 'zealot 'survival-supply 'train 1 580.0 'pvz-wall-door-zealot))

    ;; W4-P0-1b + W6-P0-4-belief: Unconditional Protoss root-tech CyberneticsCore priority once Gateway #1 is ready
    ;; (yielding to PvZ continuous Zealot defense under early Pool/Ling flood until >= 4 Zealots)
    (when (and (eq? race 'Protoss)
               (> (+ (bldg-count-equivalent ready-bldg-counts 'gateway)
                     (bldg-count-equivalent ready-bldg-counts 'warp-gate))
                  0)
               (> (bldg-count-equivalent ready-bldg-counts 'pylon) 0)
               (= (bldg-count-equivalent total-bldg-counts 'cybernetics-core) 0)
               (not (and pvz-early-ling-flood-plan?
                         (< (unit-count-equivalent unit-counts 'zealot) 4)))
               (not (and under-early-rush-crisis?
                         (< (unit-count-equivalent unit-counts 'zealot) 1))))
      (add-goal-spec! 'cybernetics-core 'tech-infrastructure 'build 1 565.0 'root-tech-cyber-priority))

    ;; Scale Protoss Robo #1 & Gateways toward Pro multi-base curves.
    ;; In PvZ, yield `protoss-2base-robo-timing` until `275s` while Stargate Oracle opener is active
    ;; (unless Roach/Ravager/Lurker pressure is scouted).
    (define pvz-roach-or-lurker-scouted?
      (or (>= (unit-count-equivalent enemy-u-counts 'roach) 1)
          (>= (unit-count-equivalent enemy-u-counts 'ravager) 1)
          (>= (unit-count-equivalent enemy-u-counts 'lurker) 1)
          (> (bldg-count-equivalent enemy-b-counts 'roach-warren) 0)
          (> (bldg-count-equivalent enemy-b-counts 'lurker-den) 0)))
    (define pvz-stargate-opener-yield?
      (and (eq? enemy-race 'Zerg)
           (< frame (SC2-SECONDS->FRAMES 275.0))
           (not pvz-roach-or-lurker-scouted?)
           (or (> (bldg-count-equivalent total-bldg-counts 'stargate) 0)
               (ormap (lambda (g)
                        (and (pro-bo-goal? g)
                             (eq? (normalize-brain-sym (pro-bo-goal-target-sym g)) 'stargate)))
                      steps-so-far))))
    (when (and (eq? race 'Protoss)
               (or (>= active-bases 2)
                   (>= workers 28) ; pro-data: matchup worker/supply milestone
                   (and (eq? enemy-race 'Zerg)
                        (or pvz-roach-or-lurker-scouted?
                            (>= frame (SC2-SECONDS->FRAMES 275.0)))))
               (> (bldg-count-equivalent ready-bldg-counts 'cybernetics-core) 0)
               (= (bldg-count-equivalent total-bldg-counts 'robotics-facility) 0)
               (not pvz-stargate-opener-yield?)
               (or (= (bldg-count-equivalent total-bldg-counts 'stargate) 0)
                   (>= frame (SC2-SECONDS->FRAMES 275.0))
                   pvz-roach-or-lurker-scouted?)
               (>= gas 75) ; physics: resource bank plan threshold
               (not under-early-rush-crisis?)
               (or peaceful?
                   (and (>= army-supply 6) (>= gas 100)) ; physics: resource bank plan threshold
                   (and (eq? enemy-race 'Zerg) (>= army-supply 4) (>= gas 100)))) ; physics: resource bank plan threshold
      (add-goal-spec! 'robotics-facility 'tech-infrastructure 'build 1
                      (if (eq? enemy-race 'Zerg) 550.0 505.0)
                      'protoss-2base-robo-timing))
    (when (and (eq? race 'Protoss)
               (>= active-bases 2)
               (> (bldg-count-equivalent ready-bldg-counts 'cybernetics-core) 0)
               (not under-early-rush-crisis?)
               (>= workers 22)) ; pro-data: matchup worker/supply milestone
      (define cur-gw-plan
        (bldg-count-equivalent total-bldg-counts 'gateway))
      (define protoss-pro-target-gates
        (pro-protoss-target-gateways active-bases workers elapsed-sec))
      (when (< cur-gw-plan protoss-pro-target-gates)
        (define yield-gw-for-aa-sg?
          (and eff-req-aa?
               (>= enemy-air-combat-cnt-plan 3)
               (= (bldg-count-equivalent total-bldg-counts 'stargate) 0)
               (< minerals 300))) ; physics: resource bank plan threshold
        (add-goal-spec! 'gateway 'production-scaling 'build protoss-pro-target-gates
                        (cond
                          [(and under-attack? (> enemy-threat-supply army-supply)) 420.0]
                          [yield-gw-for-aa-sg? 520.0]
                          [(and (>= workers 28) (< cur-gw-plan 4) (>= minerals 150)) 585.0] ; pro-data: matchup economy/bank plan threshold
                          [(and (>= workers 28) (< cur-gw-plan 6) (>= minerals 150)) 540.0] ; pro-data: matchup economy/bank plan threshold
                          [(or (>= workers 44) (>= minerals 250)) 492.0] ; pro-data: matchup economy/bank plan threshold
                          [else 485.0])
                        'protoss-midgame-gateway-scaling)))

    ;; W7-P0-3-belief (#12/#33): Protoss Anti-Air vs Sky-Toss / Air Swarms once CyberneticsCore is ready
    (when (and (eq? race 'Protoss)
               eff-req-aa?
               (> (bldg-count-equivalent ready-bldg-counts 'cybernetics-core) 0))
      (add-goal-spec! 'stalker 'army-production 'train
                      (max 8 (+ (unit-count-equivalent unit-counts 'stalker) 2))
                      530.0 'protoss-aa-response)
      (when (>= enemy-air-combat-cnt-plan 3)
        (define want-aa-sg (if (and (>= active-bases 2) (>= enemy-air-combat-cnt-plan 6)) 2 1))
        (when (< (bldg-count-equivalent total-bldg-counts 'stargate) want-aa-sg)
          (add-goal-spec! 'stargate 'production-scaling 'build want-aa-sg 605.0 'protoss-aa-response))
        (when (> (bldg-count-equivalent ready-bldg-counts 'stargate) 0)
          (define armored-air?
            (or enemy-cap-air?
                (> (+ (unit-count-equivalent enemy-u-counts 'void-ray)
                      (unit-count-equivalent enemy-u-counts 'voidray)
                      (unit-count-equivalent enemy-u-counts 'carrier)
                      (unit-count-equivalent enemy-u-counts 'tempest)
                      (unit-count-equivalent enemy-u-counts 'battlecruiser)
                      (unit-count-equivalent enemy-u-counts 'corruptor))
                   0)))
          (if armored-air?
              (cond
                [(and enemy-cap-air?
                      (> (bldg-count-equivalent ready-bldg-counts 'fleet-beacon) 0) ; physics: ready Fleet Beacon for Tempests
                      (or (>= (unit-count-equivalent unit-counts 'void-ray) 3) ; pro-data: >=3 Void Rays transition to Tempests
                          (enemy-pure-outranging-kiter-air? enemy-u-counts 2))) ; physics: skip Void Rays directly to Tempests vs pure Tempests
                 (add-goal-spec! 'tempest 'army-production 'train 8 545.0 'protoss-aa-response)] ; pro-data: 8 Tempests counter-fleet target
                [(not (enemy-pure-outranging-kiter-air? enemy-u-counts 3)) ; physics: >=3 pure Tempests shred Massive Void Rays at 14t
                 (add-goal-spec! 'void-ray 'army-production 'train 8 540.0 'protoss-aa-response)]) ; pro-data: 8 Void Rays vs armored air
              (add-goal-spec! 'phoenix 'army-production 'train 6 540.0 'protoss-aa-response))))) ; pro-data: 6 Phoenixes vs light air

    ;; Post-hold 3rd-base rebound + Zerg Pro 3rd Hatchery timing
    (define synth-post-hold-3rd?
      (derive-post-pressure-third-base-rebound?
       race
       #:frame frame
       #:active-bases active-bases
       #:total-bases plan-total-townhalls
       #:workers workers
       #:army-supply army-supply
       #:enemy-threat-supply enemy-threat-supply
       #:under-attack? under-attack?
       #:early-crisis? under-early-rush-crisis?
       #:unit-counts unit-counts
       #:ready-bldg-counts ready-bldg-counts
       #:enemy-unit-counts enemy-u-counts
       #:enemy-building-counts enemy-b-counts
       #:owm-summary (and (hash? raw-mirror-signals) (hash-ref raw-mirror-signals 'owm-summary #f))
       #:mirror-signals raw-mirror-signals))
    (when (and synth-post-hold-3rd?
               (or (not eff-req-aa?) (<= enemy-threat-supply 0) (>= minerals 400))) ; physics: avoid <400M expansion escrow lock while AA counter drains bank
      (case race
        [(Zerg)
         (when (> (bldg-count-equivalent total-bldg-counts 'spawning-pool) 0)
           (add-goal-spec! 'hatchery 'economy-expansion 'build 3 565.0 'post-pressure-3rd-rebound))]
        [(Protoss)
         (define robo-bay-colossus-yield?
           (and (> (bldg-count-equivalent ready-bldg-counts 'robotics-facility) 0)
                (>= gas 150) ; physics: RoboBay 150G / Colossus 200G escrow window
                (or (and (> (bldg-count-equivalent ready-bldg-counts 'robotics-bay) 0)
                         (< (unit-count-equivalent unit-counts 'colossus) 2)
                         (< minerals 700)) ; physics: Nexus(400M)+Colossus(300M) core-2 yield
                    (and (memq enemy-race '(Protoss Terran))
                         (= (bldg-count-equivalent total-bldg-counts 'robotics-bay) 0)
                         (< minerals 300))))) ; physics: RoboBay(150M)+GW/Probe floor yield
         (when (and (> (bldg-count-equivalent total-bldg-counts 'gateway) 0)
                    (not robo-bay-colossus-yield?))
           (add-goal-spec! 'nexus 'economy-expansion 'build 3 565.0 'post-pressure-3rd-rebound))]
        [(Terran)
         (define terran-5m-scv-first?
           (and (>= frame (SC2-SECONDS->FRAMES 300.0)) ; pro-data: 5:00 peaceful 3rd CC window
                (< frame (SC2-SECONDS->FRAMES 390.0)) ; pro-data: 6:30 peaceful 3rd CC ceiling
                (>= workers 36) ; pro-data: 36w 2-base Terran saturation
                (< workers 42) ; pro-data: 42w 2-base Terran full saturation
                (< minerals 400) ; physics: 400M CC cash-ready threshold
                (not (scenario-weights-has-defensive-lock? #f raw-mirror-signals))))
         (when (> (bldg-count-equivalent total-bldg-counts 'barracks) 0)
           (add-goal-spec! 'command-center 'economy-expansion 'expand 3
                           (if terran-5m-scv-first? 560.0 565.0)
                           'post-pressure-3rd-rebound))]))
    (define synth-3rd-bp (extract-third-base-progress raw-mirror-signals #f race))
    (when (third-base-vespene-ramp-ready?
           race
           #:active-bases active-bases
           #:total-bases plan-total-townhalls
           #:third-base-progress synth-3rd-bp
           #:workers workers
           #:minerals minerals
           #:gas gas
           #:under-immediate-attack? under-attack?
           #:early-crisis? (or under-early-rush-crisis? crisis-defer?))
      (define ramp-gb-sym (case race [(Zerg) 'extractor] [(Terran) 'refinery] [else 'assimilator]))
      (define yield-to-zerg-4th-hatch?
        (and (eq? race 'Zerg)
             (= active-bases 3)
             (= plan-total-townhalls 3)
             (>= workers 44) ; pro-data: 3-base Zerg 4th Hatchery saturation threshold
             (>= army-supply 20) ; pro-data: >=20 army supply 4th Hatchery unlock
             (>= minerals 275))) ; physics: 275M Hatchery cash-ready threshold
      (define spire-floor-hold?
        (and (eq? race 'Zerg)
             enemy-cap-air?
             (= (bldg-count-equivalent total-bldg-counts 'spire) 0)
             (= (bldg-count-equivalent total-bldg-counts 'greater-spire) 0)
             (>= (bldg-count-equivalent total-bldg-counts 'extractor) 4)
             (>= gas 140) ; physics: Spire 200G escrow window
             (< minerals 225))) ; physics: Spire(200M)+Extractor(25M)=225M
      (when (and (< (bldg-count-equivalent total-bldg-counts ramp-gb-sym) 6)
                 (not spire-floor-hold?))
        (add-goal-spec! ramp-gb-sym 'production-scaling 'build 6
                        (if yield-to-zerg-4th-hatch? 464.0 538.0)
                        'third-base-vespene-ramp)))

    ;; W7-P0-4-belief: Zerg Pro 3rd Hatchery timing (~28-32W / ~190-220s) ahead of secondary 2-base tech
    (when (and (eq? race 'Zerg)
               (= active-bases 2)
               (= plan-total-townhalls 2)
               (not under-attack?)
               (not under-early-rush-crisis?)
               (not early-enemy-combat-arrived?)
               (<= enemy-threat-supply (* 1.25 (max 6 army-supply)))
               (> (bldg-count-equivalent total-bldg-counts 'spawning-pool) 0)
               (or (>= workers 28) ; pro-data: matchup worker/supply milestone
                   (and (>= frame (SC2-SECONDS->FRAMES 190.0)) (>= workers 24))))
      (add-goal-spec! 'hatchery 'economy-expansion 'build 3 505.0 'zerg-pro-3rd-hatch))

    ;; W7-P0-4-belief + W8-P0-3-belief + Loop 85: Terran Starport #1 (including fast anti-proxy TvP Starport
    ;; waiving workers/attack/crisis gates!), midgame Barracks scaling (2 @ 4m, 3 @ 6m, 5 @ 8m), & 3rd CC (#23)
    (define plan-tvp-proxy-starport?
      (and (eq? race 'Terran)
           (eq? enemy-race 'Protoss)
           plan-l85-proxy-or-1base-aggro?
           (= (bldg-count-equivalent total-bldg-counts 'starport) 0)
           (> (bldg-count-equivalent ready-bldg-counts 'factory) 0)
           (>= gas 50)))
    (when (and (eq? race 'Terran)
               (= (bldg-count-equivalent total-bldg-counts 'starport) 0)
               (> (bldg-count-equivalent ready-bldg-counts 'factory) 0)
               (or plan-tvp-proxy-starport?
                   (and (>= workers 22) ; pro-data: matchup worker/supply milestone
                        (>= gas 75)
                        (not under-attack?)
                        (not under-early-rush-crisis?))))
      (add-goal-spec! 'starport 'tech-infrastructure 'build 1
                      (if plan-tvp-proxy-starport? 665.0 520.0)
                      'terran-first-starport-timing))
    (when (and (eq? race 'Terran)
               (>= plan-total-townhalls 2)
               (>= (bldg-count-equivalent total-bldg-counts 'supply-depot) 2)
               (> (bldg-count-equivalent total-bldg-counts 'factory) 0)
               (not under-early-rush-crisis?)
               (>= workers 20)) ; pro-data: matchup worker/supply milestone
      (define terran-pro-target-rax
        (pro-terran-target-barracks active-bases workers elapsed-sec))
      (define terran-pro-open-rax
        (if (hash? open-facility-slots)
            (hash-ref open-facility-slots 'barracks 0)
            0))
      (when (< (bldg-count-equivalent total-bldg-counts 'barracks) terran-pro-target-rax)
        (add-goal-spec! 'barracks 'production-scaling 'build terran-pro-target-rax
                        (cond
                          [(and (> terran-pro-open-rax 0) (< minerals 700)) 435.0] ; physics: resource bank plan threshold
                          [(or (>= workers 44) (>= minerals 250)) 492.0] ; pro-data: matchup economy/bank plan threshold
                          [else 485.0])
                        'terran-midgame-rax-scaling)))
    (when (and (eq? race 'Terran)
               (= active-bases 2)
               (= plan-total-townhalls 2)
               (not under-attack?)
               (not under-early-rush-crisis?)
               (>= workers 34) ; pro-data: matchup worker/supply milestone
               (>= frame (SC2-SECONDS->FRAMES 270.0))
               (>= army-supply 10)
               (or (>= (bldg-count-equivalent total-bldg-counts 'barracks) 2)
                   (>= frame (SC2-SECONDS->FRAMES 360.0))
                   (>= workers 40) ; pro-data: matchup worker/supply milestone
                   (>= minerals 400)) ; physics: resource bank plan threshold
               (<= enemy-threat-supply (* 1.35 (max 10 army-supply))))
      (add-goal-spec! 'command-center 'economy-expansion 'expand 3 505.0 'terran-pro-3rd-cc))

    ;; W4-P0-3a: Post-16-Hatch Zerg SpawningPool timing (16-Hatch -> 18-Gas -> 17-Pool @ ~58-65s)
    (when (and (eq? race 'Zerg)
               (>= plan-total-townhalls 2)
               (= (bldg-count-equivalent total-bldg-counts 'spawning-pool) 0)
               (or (> (bldg-count-equivalent total-bldg-counts 'extractor) 0)
                   (>= supply-used 18))) ; pro-data: matchup worker/supply milestone
      (add-goal-spec! 'spawning-pool 'production-scaling 'build 1 545.0 'post-16hatch-pool-timing))

    ;; W5-P0-1b-belief: Mandatory Zerg Lair transition on >=2 bases (>=32W or >=4480f) + 2nd/3rd Extractors
    (when (and (eq? race 'Zerg)
               (>= active-bases 2)
               (or (>= workers 32) (>= frame (SC2-SECONDS->FRAMES 200.0)))
               (> (bldg-count-equivalent ready-bldg-counts 'spawning-pool) 0)
               (> (bldg-count-equivalent ready-bldg-counts 'hatchery) 0)
               (= (bldg-count-equivalent total-bldg-counts 'lair) 0)
               (= (bldg-count-equivalent total-bldg-counts 'hive) 0)
               (not under-attack?)
               (not crisis-defer?))
      (add-goal-spec! 'lair 'tech-infrastructure 'morph 1 585.0 'mandatory-zerg-lair-transition))
    (when (and (eq? race 'Zerg)
               (>= active-bases 2)
               (not under-attack?)
               (not crisis-defer?)
               (< gas 250) ; physics: resource bank plan threshold
               (let ([cur-ext (bldg-count-equivalent total-bldg-counts 'extractor)])
                 (and (gas-building-cap-ok? cur-ext active-bases)
                      (or (and (< cur-ext 2) (>= workers 30)) ; pro-data: matchup worker/supply milestone
                          (and (< cur-ext 3) (>= workers 40)))))) ; pro-data: matchup worker/supply milestone
      (add-goal-spec! 'extractor 'production-scaling 'build
                      (min (if (>= workers 40) 3 2) (* 2 active-bases))
                      505.0 'zerg-midgame-gas-scaling))

    ;; W5-P0-4-belief + W6-P0-3-belief (#8): Unlock Terran Factory #1 strictly above Barracks #2+/Bunker #2+/EBay/Marauder once gas >= 100
    (when (and (eq? race 'Terran)
               (= (bldg-count-equivalent total-bldg-counts 'factory) 0)
               (> (bldg-count-equivalent ready-bldg-counts 'barracks) 0)
               (or (>= gas 100) ; physics: resource bank plan threshold
                   (and (> (bldg-count-equivalent total-bldg-counts 'refinery) 0)
                        (>= workers 18) ; pro-data: matchup worker/supply milestone
                        (>= gas 80)
                        (not under-attack?)))
               (not (and under-early-rush-crisis? (< army-supply 4))))
      (add-goal-spec! 'factory 'tech-infrastructure 'build 1
                      (if (>= gas 100) 545.0 505.0) ; physics: resource bank plan threshold
                      'terran-first-factory-timing))

    ;; W4-P0-3b: Zerg vs Capital Air with <200G & <4 Extractors -> boost Extractor to break gas paralysis
    (when (and (eq? race 'Zerg)
               (or enemy-cap-air? opp-cap-air-override?)
               (< gas 200) ; physics: resource bank plan threshold
               (< (bldg-count-equivalent total-bldg-counts 'extractor) 4)
               (gas-building-cap-ok? (bldg-count-equivalent total-bldg-counts 'extractor) active-bases))
      (add-goal-spec! 'extractor 'production-scaling 'build
                      (min 4 (* 2 (max 1 active-bases)))
                      525.0 'anti-cap-air-gas-scaling))

    ;; Track 3b: Dynamic Gas-Unlock & Zerg T2/T3 Macro Tech Escalator (active whenever not in crisis-defer!)
    (when (and (not crisis-defer?) (>= gas 80))
      (case race
        [(Zerg)
         (define zvt-mech-or-hellbat-seen?
           (or (>= (unit-count-equivalent enemy-u-counts 'hellion) 3)
               (>= (unit-count-equivalent enemy-u-counts 'hellbat) 2)
               (>= (unit-count-equivalent enemy-u-counts 'siege-tank) 2)
               (>= (unit-count-equivalent enemy-u-counts 'siege-tank-sieged) 2)
               (> (bldg-count-equivalent enemy-b-counts 'armory) 0)))
         (when (and (> (bldg-count-equivalent ready-bldg-counts 'spawning-pool) 0)
                    (= (bldg-count-equivalent total-bldg-counts 'roach-warren) 0)
                    (not (or zerg-mass-banshee-plan? enemy-cap-air?))
                    (or (not (eq? enemy-race 'Terran)) zvt-mech-or-hellbat-seen?)
                    (or (>= active-bases 3)
                        (= (bldg-count-equivalent total-bldg-counts 'baneling-nest) 0))
                    (= (bldg-count-equivalent total-bldg-counts 'lair) 0)
                    (= (bldg-count-equivalent total-bldg-counts 'hive) 0)
                    (>= workers 22)) ; pro-data: matchup worker/supply milestone
           (add-goal-spec! 'roach-warren 'tech-infrastructure 'build 1 456.0 'gas-unlock-tech))
         (when (and (>= gas 100) ; physics: resource bank plan threshold
                    (> (bldg-count-equivalent ready-bldg-counts 'spawning-pool) 0)
                    (or (>= workers 28) ; pro-data: matchup worker/supply milestone
                        (> (bldg-count-equivalent total-bldg-counts 'roach-warren) 0))
                    (= (bldg-count-equivalent total-bldg-counts 'lair) 0)
                    (= (bldg-count-equivalent total-bldg-counts 'hive) 0))
           (add-goal-spec! 'lair 'tech-infrastructure 'morph 1 472.0 'gas-unlock-tech))
         (when (and has-lair-or-hive-ready?
                    (>= gas 100) ; physics: resource bank plan threshold
                    (>= workers 34) ; pro-data: matchup worker/supply milestone
                    (= (bldg-count-equivalent total-bldg-counts 'hydralisk-den) 0)
                    (= (bldg-count-equivalent total-bldg-counts 'spire) 0)
                    (= (bldg-count-equivalent total-bldg-counts 'greater-spire) 0))
           (if keep-spire-aa?
               (add-goal-spec! 'spire 'tech-infrastructure 'build 1 470.0 'gas-unlock-tech)
               (add-goal-spec! 'hydralisk-den 'tech-infrastructure 'build 1 468.0 'gas-unlock-tech)))
         (when (and (> (bldg-count-equivalent ready-bldg-counts 'hydralisk-den) 0)
                    (>= gas 100) ; physics: resource bank plan threshold
                    (>= workers 44) ; pro-data: matchup worker/supply milestone
                    (= (bldg-count-equivalent total-bldg-counts 'lurker-den) 0))
           (add-goal-spec! 'lurker-den 'tech-infrastructure 'morph 1 468.0 'gas-unlock-tech))
         (when (and has-lair-or-hive-ready?
                    (>= gas 100) ; physics: resource bank plan threshold
                    (>= workers 52) ; pro-data: matchup worker/supply milestone
                    (>= army-supply 60)
                    (= (bldg-count-equivalent total-bldg-counts 'infestation-pit) 0)
                    (= (bldg-count-equivalent total-bldg-counts 'hive) 0))
           (add-goal-spec! 'infestation-pit 'tech-infrastructure 'build 1 466.0 'gas-unlock-tech))
         (when (and (> (bldg-count-equivalent ready-bldg-counts 'infestation-pit) 0)
                    (>= gas 150) ; physics: resource bank plan threshold
                    (>= workers 54) ; pro-data: matchup worker/supply milestone
                    (= (bldg-count-equivalent total-bldg-counts 'hive) 0))
           (add-goal-spec! 'hive 'tech-infrastructure 'morph 1 474.0 'gas-unlock-tech))]
        [(Protoss)
         (when (and live-slots? peaceful? (= (bldg-count-equivalent total-bldg-counts 'cybernetics-core) 0))
           (add-goal-spec! 'cybernetics-core 'tech-infrastructure 'build 1 455.0 'gas-unlock-tech))
         (when (and live-slots? peaceful? (>= gas 100) ; physics: resource bank plan threshold
                    (> (bldg-count-equivalent ready-bldg-counts 'cybernetics-core) 0)
                    (= (bldg-count-equivalent total-bldg-counts 'robotics-facility) 0))
           (add-goal-spec! 'robotics-facility 'tech-infrastructure 'build 1 450.0 'gas-unlock-tech))]
        [(Terran)
         (when (and live-slots? peaceful? (>= gas 100) ; physics: resource bank plan threshold
                    (= (bldg-count-equivalent total-bldg-counts 'factory) 0))
           (add-goal-spec! 'factory 'tech-infrastructure 'build 1 455.0 'gas-unlock-tech))
         (when (and live-slots? peaceful? (>= gas 100) ; physics: resource bank plan threshold
                    (> (bldg-count-equivalent ready-bldg-counts 'factory) 0)
                    (= (bldg-count-equivalent total-bldg-counts 'starport) 0))
           (add-goal-spec! 'starport 'tech-infrastructure 'build 1 450.0 'gas-unlock-tech))]))

    (values cur-queens zerg-queen-hard-cap desired-queens))

  (define (emit-track5-counter-tech-goals! cur-queens zerg-queen-hard-cap desired-queens)
    ;; Track 5: Dynamic Counter-Tech & Proactive Intel/Detection/Harass Goals
    (when (and (eq? race 'Zerg) has-lair-or-hive-ready?)
      (define cur-overseers (unit-count-equivalent unit-counts 'overseer))
      (when (and (> desired-overseers 0) (< cur-overseers desired-overseers))
        (add-goal-spec! 'overseer 'intel-recon 'morph desired-overseers
                        (cond
                          [(= cur-overseers 0) 488.0]
                          [requires-detection? 478.0]
                          [else 456.0])
                        'proactive-overseer-detection))
      (define cur-droppers (unit-count-for-goal unit-counts 'overlord-transport))
      (when (and (> desired-droppers 0)
                 (< cur-droppers desired-droppers)
                 (> (morph-source-unit-count unit-counts 'overlord) 0))
        (add-goal-spec! 'overlord-transport 'army-production 'morph desired-droppers
                        454.0 'proactive-dropperlord-harass)))

    (define enemy-ground-army?
      (if (and (hash? enemy-u-counts) (> (hash-count enemy-u-counts) 0))
          (let ([ground-cnt
                 (for/sum ([(utype cnt) (in-hash enemy-u-counts)]
                           #:when (and (> (if (exact-integer? cnt) cnt 0) 0)
                                       (not (memq utype
                                                  '(drone scv probe larva egg cocoon
                                                    overlord overlord-transport overseer overseer-siege-mode
                                                    observer observer-siege-mode medivac warp-prism warp-prism-phasing
                                                    mutalisk corruptor brood-lord broodlord viper
                                                    viking viking-fighter liberator banshee raven battlecruiser
                                                    phoenix oracle void-ray voidray carrier tempest mothership interceptor)))))
                   cnt)]
                [air-combat-cnt
                 (for/sum ([(utype cnt) (in-hash enemy-u-counts)]
                           #:when (memq utype '(mutalisk corruptor brood-lord broodlord viper
                                                 viking viking-fighter liberator banshee raven battlecruiser
                                                 phoenix oracle void-ray voidray carrier tempest mothership)))
                   (if (exact-integer? cnt) cnt 0))])
            (or (> ground-cnt 0)
                (and (not eff-req-aa?) (= air-combat-cnt 0))))
          (not eff-req-aa?)))

    (define plan-sustain-gnd? (enemy-sustained-bio-caster-ground? enemy-u-counts))
    (define plan-high-sustain-gnd? (enemy-high-sustain-ground-mass? enemy-u-counts))
    (define terran-need-ghost? (or (terran-enemy-needs-ghost? enemy-u-counts) plan-high-sustain-gnd?))
    (define terran-need-lib? (terran-enemy-needs-liberator? enemy-u-counts))
    (define desired-rax-tl
      (max (if plan-high-sustain-gnd? 1 0) ; physics: >=1 Barracks TechLab required to train EMP Ghosts
           (terran-desired-barracks-techlabs race enemy-race (bldg-count-equivalent total-bldg-counts 'barracks))))
    (define desired-factories
      (terran-effective-desired-factories
       race enemy-race active-bases effective-phase-supply ready-bldg-counts enemy-u-counts gas))
    (define desired-ghosts
      (terran-anti-sustain-ghost-target
       enemy-u-counts
       (terran-desired-ghost-cap active-bases supply-used enemy-race enemy-u-counts)))
    (define desired-libs
      (terran-desired-liberator-cap active-bases enemy-u-counts))

    (when (eq? race 'Zerg)
      (define cur-zerglings (unit-count-equivalent unit-counts 'zergling))
      (define total-lings-produced
        (max cur-zerglings
             (if (exact-nonnegative-integer? ws-total-zerglings-produced)
                 ws-total-zerglings-produced
                 0)))
      (define plan-speed-started-or-ready?
        (or (has-upgrade-sym? 'metabolic-boost all-upgs)
            (memq 'metabolic-boost researched-upgrades)
            (memq 'metabolic-boost pending-upgrades)
            (memq 'zergling-movementspeed researched-upgrades)
            (memq 'zergling-movementspeed pending-upgrades)
            (memq 'zerg-ling-metabolic-boost researched-upgrades)
            (memq 'zerg-ling-metabolic-boost pending-upgrades)))
      (when (and ws-enemy-wall-open?
                 (memq enemy-race '(Protoss Terran))
                 (>= frame (SC2-SECONDS->FRAMES 120.0))
                 (<= frame (SC2-SECONDS->FRAMES 255.0))
                 (not under-attack?)
                 (<= enemy-threat-supply 0)
                 (not under-early-rush-crisis?)
                 (not eff-req-aa?)
                 (not eff-req-det?)
                 (not enemy-cap-air?)
                 (= (enemy-wall-assessment-static-defense-count ws-enemy-wall-assessment) 0)
                 (= (bldg-count-equivalent enemy-b-counts 'photon-cannon) 0)
                 (= (bldg-count-equivalent enemy-b-counts 'bunker) 0)
                 (>= plan-total-townhalls 2)
                 (>= workers 19) ; pro-data: matchup worker/supply milestone
                 (> (bldg-count-equivalent ready-bldg-counts 'spawning-pool) 0)
                 plan-speed-started-or-ready?
                 (< total-lings-produced 16))
        (add-goal-spec! 'zergling 'army-production 'train 16 490.0 'unwalled-speedling-punish))
      (define cur-banelings (unit-count-equivalent unit-counts 'baneling))
      (define baneling-light-bio-rec? (> (hash-ref sg-rec-units 'baneling 0.0) 0.0))
      (define min-lings-for-bane (if baneling-light-bio-rec? 2 8))
      (define baneling-cap
        (if baneling-light-bio-rec?
            (min 18 (max 8 cur-zerglings))
            (min 12 (max 4 (quotient cur-zerglings 2)))))
      (when (and (> (bldg-count-equivalent ready-bldg-counts 'baneling-nest) 0)
                 (>= cur-zerglings min-lings-for-bane)
                 (or baneling-light-bio-rec? enemy-ground-army?)
                 (< cur-banelings baneling-cap))
        (add-goal-spec! 'baneling 'army-production 'morph baneling-cap
                        (cond
                          [(and baneling-light-bio-rec? (< cur-banelings 6)) 486.0]
                          [baneling-light-bio-rec? 474.0]
                          [(< cur-banelings 4) 472.0]
                          [else 448.0])
                        'proactive-baneling-morph))
      (define cur-hydras (unit-count-equivalent unit-counts 'hydralisk))
      (define cur-lurkers (unit-count-equivalent unit-counts 'lurker))
      (when (and (> (bldg-count-equivalent ready-bldg-counts 'lurker-den) 0) ; physics: ready Lurker Den morph prereq
                 (>= cur-hydras 2) ; pro-data: >=2 Hydralisks morph feedstock
                 (< cur-lurkers 10)) ; pro-data: 10-Lurker mid/late pack cap
        (add-goal-spec! 'lurker 'army-production 'morph 10 ; pro-data: 10-Lurker target
                        (if (< cur-lurkers 4) 476.0 456.0) ; governor-param: first-4 Lurker morph boost
                        'proactive-lurker-morph))
      (when (and plan-sustain-gnd? (not enemy-cap-air?))
        (when (and (>= active-bases 2) ; pro-data: >=2 bases before Lair escalation
                   (> (bldg-count-equivalent ready-bldg-counts 'spawning-pool) 0) ; physics: Spawning Pool Lair prereq
                   (= (bldg-count-equivalent total-bldg-counts 'lair) 0) ; physics: unstarted Lair
                   (= (bldg-count-equivalent total-bldg-counts 'hive) 0)) ; physics: unstarted Hive
          (add-goal-spec! 'lair 'tech-infrastructure 'morph 1 524.0 'anti-sustain-ground)) ; governor-param: Lair unlock vs sustain ground
        (when has-lair-or-hive-ready?
          (when (= (bldg-count-equivalent total-bldg-counts 'hydralisk-den) 0) ; physics: singleton Hydralisk Den check
            (add-goal-spec! 'hydralisk-den 'tech-infrastructure 'build 1 528.0 'anti-sustain-ground)) ; governor-param: HydraDen unlock vs sustain ground
          (when (> (bldg-count-equivalent ready-bldg-counts 'hydralisk-den) 0) ; physics: ready Hydralisk Den check
            (add-goal-spec! 'hydralisk 'army-production 'train 16 522.0 'anti-sustain-ground) ; pro-data: 16 Hydralisks ranged DPS + Lurker feedstock
            (when (= (bldg-count-equivalent total-bldg-counts 'lurker-den) 0) ; physics: singleton Lurker Den check
              (add-goal-spec! 'lurker-den 'tech-infrastructure 'build 1 532.0 'anti-sustain-ground))) ; governor-param: LurkerDen 9-10t spine unlock
          (when (and (> (bldg-count-equivalent ready-bldg-counts 'lurker-den) 0) (>= cur-hydras 1)) ; physics: >=1 Hydralisk morph source
            (add-goal-spec! 'lurker 'army-production 'morph 10 538.0 'anti-sustain-ground))) ; physics: 9-10t 20-dmg linear AoE spines outrange 5t Queens
        (when (and (> (bldg-count-equivalent ready-bldg-counts 'roach-warren) 0) ; physics: ready Roach Warren check
                   (>= (unit-count-equivalent unit-counts 'roach) 2)) ; pro-data: >=2 Roaches morph source
          (add-goal-spec! 'ravager 'army-production 'morph 6 520.0 'anti-sustain-ground))) ; physics: Corrosive Bile breaks clumped Transfuse ground
      ;; Proactive Zerg burrow (delayed per Loop 64 A3 Graph 14 past 7:00/Glial unless Lurker/Infestor),
      ;; tunneling-claws, and centrifical-hooks timings.
      (define has-t3-hive-tech?
        (and (> (bldg-count-equivalent ready-bldg-counts 'hive) 0)
             (or (> (bldg-count-equivalent ready-bldg-counts 'ultralisk-cavern) 0)
                 (> (bldg-count-equivalent ready-bldg-counts 'greater-spire) 0))))
      (define has-burrow-play-unit?
        (or (>= (unit-count-equivalent unit-counts 'infestor) 1)
            (>= (unit-count-equivalent unit-counts 'lurker) 1)
            (> (bldg-count-equivalent ready-bldg-counts 'lurker-den) 0)))
      (when (and (not crisis-defer?)
                 peaceful?
                 (> (bldg-count-equivalent ready-bldg-counts 'spawning-pool) 0)
                 (or has-burrow-play-unit?
                     (and has-lair-or-hive-ready?
                          (>= (unit-count-equivalent unit-counts 'roach) 8)
                          (has-upgrade-sym? 'glial-reconstitution all-upgs)
                          (>= frame (SC2-SECONDS->FRAMES 420.0))))
                 (not (sc2-tech-already-satisfied? 'burrow total-bldg-counts researched-upgrades pending-upgrades 1)))
        (add-goal-spec! 'burrow 'tech-infrastructure 'research 1 462.0 'proactive-burrow-tech))
      (when (and (not crisis-defer?)
                 has-lair-or-hive-ready?
                 (> (bldg-count-equivalent ready-bldg-counts 'roach-warren) 0)
                 (>= (unit-count-equivalent unit-counts 'roach) 4)
                 (not (sc2-tech-already-satisfied? 'tunneling-claws total-bldg-counts researched-upgrades pending-upgrades 1)))
        (add-goal-spec! 'tunneling-claws 'tech-infrastructure 'research 1 464.0 'roach-burrow-micro-tech))
      (when (and has-lair-or-hive-ready?
                 (> (bldg-count-equivalent ready-bldg-counts 'baneling-nest) 0)
                 (>= (+ cur-zerglings cur-banelings) 6)
                 (not (sc2-tech-already-satisfied? 'centrifical-hooks total-bldg-counts researched-upgrades pending-upgrades 1)))
        (add-goal-spec! 'centrifical-hooks 'tech-infrastructure 'research 1 468.0 'baneling-speed-timing))
      ;; [ISSUE-R5-3] ZvP Stargate / Phoenix / Oracle -> 1 Spore Crawler per base + Hydralisk/Queen AA.
      (when (and (> desired-spores 0)
                 (> (bldg-count-equivalent ready-bldg-counts 'spawning-pool) 0)
                 (< (bldg-count-equivalent total-bldg-counts 'spore-crawler) desired-spores))
        (add-goal-spec! 'spore-crawler 'intel-recon 'build desired-spores
                        (if (or zvp-stargate-threat? enemy-cap-air?) 496.0 490.0)
                        'stargate-mineral-line-spore))
      (when zvp-stargate-threat?
        (when (< cur-queens desired-queens)
          (add-goal-spec! 'queen 'survival-supply 'train desired-queens 496.0 'zvp-stargate-aa-response))
        (when (and has-lair-or-hive-ready?
                   (= (bldg-count-equivalent total-bldg-counts 'hydralisk-den) 0))
          (add-goal-spec! 'hydralisk-den 'tech-infrastructure 'build 1 488.0 'zvp-stargate-aa-response))
        (when (> (bldg-count-equivalent ready-bldg-counts 'hydralisk-den) 0)
          (add-goal-spec! 'hydralisk 'army-production 'train 8 492.0 'zvp-stargate-aa-response)))
      ;; Anti-Capital-Air (`battlecruiser`, `carrier`, `tempest`, `brood-lord`): ramp Queens to 8,
      ;; unlock Lair -> Spire -> Corruptors (14..20) + Flyer Armor, and backup Hydralisks (#156 G1).
      (when enemy-cap-air?
        (define zerg-cap-air-corruptors
          (zerg-enemy-capital-air-corruptor-cap enemy-u-counts eff-req-aa? enemy-race))
        (when (< cur-queens desired-queens)
          (add-goal-spec! 'queen 'survival-supply 'train desired-queens 497.0 'anti-capital-air))
        (when (and (> (bldg-count-equivalent ready-bldg-counts 'spawning-pool) 0)
                   (= (bldg-count-equivalent total-bldg-counts 'spire) 0)
                   (= (bldg-count-equivalent total-bldg-counts 'greater-spire) 0))
          (add-goal-spec! 'spire 'tech-infrastructure 'build 1 495.0 'anti-capital-air))
        (when (and (or (> (bldg-count-equivalent ready-bldg-counts 'spire) 0)
                       (> (bldg-count-equivalent ready-bldg-counts 'greater-spire) 0))
                   (< (unit-count-equivalent unit-counts 'corruptor) zerg-cap-air-corruptors))
          (add-goal-spec! 'corruptor 'army-production 'train zerg-cap-air-corruptors 494.0 'anti-capital-air))
        (when (and (or (> (bldg-count-equivalent ready-bldg-counts 'spire) 0)
                       (> (bldg-count-equivalent ready-bldg-counts 'greater-spire) 0))
                   (not (sc2-tech-already-satisfied? 'zerg-flyer-armor-1 total-bldg-counts researched-upgrades pending-upgrades 1)))
          (add-goal-spec! 'zerg-flyer-armor-1 'tech-infrastructure 'research 1 490.0 'anti-capital-air))
        (when (> (bldg-count-equivalent ready-bldg-counts 'hydralisk-den) 0)
          (add-goal-spec! 'hydralisk 'army-production 'train 12 486.0 'anti-capital-air)))
      ;; General Zerg mineral-dump policy (`zergling` + `queen` + macro `hatchery` vs Bio/Skytoss,
      ;; avoiding gas-draining Roach spam unless ZvZ/Mech Roach core is active; preserves 300M
      ;; expansion bank whenever a planned TownHall expansion is still owed below 650M).
      (when (and (>= minerals 350) ; physics: resource bank plan threshold
                 (> (bldg-count-equivalent ready-bldg-counts 'spawning-pool) 0))
        (define owed-expand-goal?
          (or (< plan-total-townhalls (max sg-desired-bases (pro-target-bases-at race enemy-race frame)))
              (for/or ([gs (in-list raw-goal-specs)])
                (and (eq? (first gs) 'hatchery)
                     (eq? (third gs) 'expand)
                     (< plan-total-townhalls (fourth gs))))))
        (define dump-expansion-satisfied?
          (or (>= minerals 650) ; physics: 350M dump + 300M Hatchery reserve
              (not owed-expand-goal?)))
        (when (and dump-expansion-satisfied?
                   (< cur-queens (min SC2-MAX-QUEENS-CAP (+ active-bases 3))))
          (add-goal-spec! 'queen 'army-production 'train (min SC2-MAX-QUEENS-CAP (+ active-bases 3))
                          458.0 'zerg-mineral-dump))
        (when (and dump-expansion-satisfied?
                   (sg-unit-allowed? 'zergling)
                   (not enemy-cap-air?)
                   (< cur-zerglings (if (>= active-bases 4) 44 28)))
          (add-goal-spec! 'zergling 'army-production 'train (if (>= active-bases 4) 44 28)
                          456.0 'zerg-mineral-dump))
        (when (and (>= minerals 700) ; physics: macro-hatchery mineral bank threshold
                   (>= active-bases 3)
                   (< plan-total-townhalls (min 6 (+ active-bases 2))))
          (add-goal-spec! 'hatchery 'production-scaling 'expand (add1 plan-total-townhalls)
                          464.0 'zerg-mineral-dump)))
      ;; Hive Hydralisk Frenzy (`4109`) strictly gated on live SC2 patch availability (`5.0.14` vs `4.10`).
      (when (and (> (bldg-count-equivalent ready-bldg-counts 'hive) 0)
                 (> (bldg-count-equivalent ready-bldg-counts 'hydralisk-den) 0)
                 (>= cur-hydras 4)
                 (sc2-upgrade-live-available? 'hydralisk-frenzy)
                 (not (sc2-tech-already-satisfied? 'hydralisk-frenzy total-bldg-counts researched-upgrades pending-upgrades 1)))
        (add-goal-spec! 'hydralisk-frenzy 'tech-infrastructure 'research 1 484.0 'hive-hydralisk-frenzy))
      ;; Scale Vipers to 3-4 whenever >= 4 enemy siege/capital units are fielded.
      (define enemy-siege-or-cap-cnt-plan
        (for/sum ([u (in-list '(siege-tank siege-tank-sieged liberator liberator-ag
                                colossus disruptor lurker lurker-mp lurker-burrowed
                                tempest carrier battlecruiser mothership brood-lord thor thor-ap))])
          (unit-count-equivalent enemy-u-counts u)))
      (when (and (>= enemy-siege-or-cap-cnt-plan 4)
                 (> (bldg-count-equivalent ready-bldg-counts 'hive) 0))
        (define desired-vipers-vs-siege (if (>= enemy-siege-or-cap-cnt-plan 6) 4 3))
        (when (< (unit-count-equivalent unit-counts 'viper) desired-vipers-vs-siege)
          (add-goal-spec! 'viper 'army-production 'train desired-vipers-vs-siege 520.0 'zerg-anti-siege-viper)))
      ;; ZvT Siege Tank Counter Comp (>= 2 observed Tanks) + 3-Base T3 Hive/Viper & GreaterSpire/BroodLord Escalation
      (define enemy-tank-cnt-plan
        (+ (unit-count-equivalent enemy-u-counts 'siege-tank)
           (unit-count-equivalent enemy-u-counts 'siege-tank-sieged)))
      (define enemy-liberator-cnt-plan
        (+ (unit-count-equivalent enemy-u-counts 'liberator)
           (unit-count-equivalent enemy-u-counts 'liberator-ag)))
      (define zerg-anti-tank-ravager-tgt
        (zerg-anti-tank-ravager-target enemy-tank-cnt-plan))
      (define zerg-ravager-hold-for-lair?
        (and (>= active-bases 2) ; pro-data: >=2-base Lair window
             (> (bldg-count-equivalent ready-bldg-counts 'spawning-pool) 0) ; physics: Spawning Pool Lair prereq
             (= (bldg-count-equivalent total-bldg-counts 'lair) 0)
             (= (bldg-count-equivalent total-bldg-counts 'hive) 0)
             (< gas 175))) ; physics: 100G Lair + 75G Ravager non-starvation floor
      (define zerg-ravager-hold-for-cap-air-spire?
        (and (or enemy-cap-air? opp-cap-air-override?)
             (= (+ (bldg-count-equivalent total-bldg-counts 'spire)
                   (bldg-count-equivalent total-bldg-counts 'greater-spire))
                0)
             (< gas 275))) ; physics: 200G Spire + 75G Ravager non-starvation floor
      (when (and (>= enemy-tank-cnt-plan 2) ; pro-data: >=2 enemy Siege Tanks Ravager morph trigger
                 (> (bldg-count-equivalent ready-bldg-counts 'roach-warren) 0)
                 (>= (unit-count-equivalent unit-counts 'roach) 2) ; pro-data: >=2 Roaches morph source floor
                 (< (unit-count-equivalent unit-counts 'ravager) zerg-anti-tank-ravager-tgt)
                 (>= gas 75) ; physics: 75G Ravager morph cost
                 (not zerg-ravager-hold-for-lair?)
                 (not zerg-ravager-hold-for-cap-air-spire?))
        (add-goal-spec! 'ravager 'army-production 'morph zerg-anti-tank-ravager-tgt
                        532.0 'zerg-anti-tank-ravager)) ; governor-param: outrank Roach/Baneling filler without starving Lair/Spire
      (define zerg-anti-tank-siege-due?
        (and (or (>= enemy-tank-cnt-plan 2) ; pro-data: >=2 enemy Siege Tanks anti-tank comp
                 (>= (+ enemy-tank-cnt-plan enemy-liberator-cnt-plan) 4)) ; pro-data: >=4 combined Tank+Liberator siege line
             (not enemy-cap-air?)))
      (when zerg-anti-tank-siege-due?
        (when (and (> (bldg-count-equivalent ready-bldg-counts 'spawning-pool) 0)
                   (= (bldg-count-equivalent total-bldg-counts 'roach-warren) 0))
          (add-goal-spec! 'roach-warren 'tech-infrastructure 'build 1 498.0 'zerg-anti-tank-comp)) ; governor-param: Roach Warren unlock vs >=2 Tanks
        (when (> (bldg-count-equivalent ready-bldg-counts 'roach-warren) 0)
          (when (< (unit-count-equivalent unit-counts 'roach) 10) ; pro-data: 10-Roach front-line + morph pool
            (add-goal-spec! 'roach 'army-production 'train 10 490.0 'zerg-anti-tank-comp)) ; governor-param: Roach morph feedstock
          (add-goal-spec! 'ravager 'army-production 'morph
                          (max zerg-anti-tank-ravager-tgt
                               (if (>= enemy-tank-cnt-plan 5) ; pro-data: >=5 enemy Tanks extended Ravager cap
                                   (min 10 (+ 2 enemy-tank-cnt-plan)) ; pro-data: <=10 Ravagers vs heavy Tank line
                                   0))
                          516.0 'zerg-anti-tank-comp)) ; governor-param: baseline Ravager anti-tank priority
        (when (and (> (bldg-count-equivalent ready-bldg-counts 'baneling-nest) 0)
                   (>= cur-zerglings 2))
          (add-goal-spec! 'baneling 'army-production 'morph 14 512.0 'zerg-anti-tank-comp))
        (when (> (bldg-count-equivalent ready-bldg-counts 'hydralisk-den) 0)
          (add-goal-spec! 'hydralisk 'army-production 'train 12 504.0 'zerg-anti-tank-comp))
        ;; Schedule Hive -> Viper and Spire -> GreaterSpire -> BroodLord AHEAD of LurkerDen (492.0) on >=3 bases!
        (when (and (>= active-bases 3) has-lair-or-hive-ready?)
          (when (and (= (bldg-count-equivalent total-bldg-counts 'infestation-pit) 0)
                     (= (bldg-count-equivalent total-bldg-counts 'hive) 0))
            (add-goal-spec! 'infestation-pit 'tech-infrastructure 'build 1 506.0 'zerg-anti-tank-comp))
          (when (and (> (bldg-count-equivalent ready-bldg-counts 'infestation-pit) 0)
                     (= (bldg-count-equivalent total-bldg-counts 'hive) 0))
            (add-goal-spec! 'hive 'tech-infrastructure 'morph 1 512.0 'zerg-anti-tank-comp))
          (when (and (= (bldg-count-equivalent total-bldg-counts 'spire) 0)
                     (= (bldg-count-equivalent total-bldg-counts 'greater-spire) 0))
            (add-goal-spec! 'spire 'tech-infrastructure 'build 1 504.0 'zerg-anti-tank-comp))
          (when (and (> (bldg-count-equivalent ready-bldg-counts 'hive) 0)
                     (> (bldg-count-equivalent ready-bldg-counts 'spire) 0)
                     (= (bldg-count-equivalent total-bldg-counts 'greater-spire) 0))
            (add-goal-spec! 'greater-spire 'tech-infrastructure 'morph 1 514.0 'zerg-anti-tank-comp)))
        (when (> (bldg-count-equivalent ready-bldg-counts 'hive) 0)
          (add-goal-spec! 'viper 'army-production 'train 3 518.0 'zerg-anti-tank-comp))
        (when (> (bldg-count-equivalent ready-bldg-counts 'greater-spire) 0)
          (when (< (unit-count-equivalent unit-counts 'corruptor) 3)
            (add-goal-spec! 'corruptor 'army-production 'train 4 515.0 'zerg-anti-tank-comp))
          (when (> (unit-count-equivalent unit-counts 'corruptor) 0)
            (add-goal-spec! 'brood-lord 'army-production 'morph 6 520.0 'zerg-anti-tank-comp))))
      ;; Explicit >=4 Siege-Tank 3-base T3 Hive -> Viper (>=2..4) & Spire -> GreaterSpire -> BroodLord unlock
      ;; (remains active even when enemy also fields capital air so Hive -> Viper is never skipped!).
      (when (and (>= enemy-tank-cnt-plan 4) ; pro-data: >=4 enemy Siege Tanks 3-base T3 escalation
                 (>= active-bases 3) ; pro-data: >=3 active bases Zerg T3 economy
                 has-lair-or-hive-ready?)
        (when (and (= (bldg-count-equivalent total-bldg-counts 'infestation-pit) 0)
                   (= (bldg-count-equivalent total-bldg-counts 'hive) 0))
          (add-goal-spec! 'infestation-pit 'tech-infrastructure 'build 1 516.0 'zerg-anti-mass-tank-t3)) ; governor-param: Infestation Pit unlock vs >=4 Tanks
        (when (and (> (bldg-count-equivalent ready-bldg-counts 'infestation-pit) 0)
                   (= (bldg-count-equivalent total-bldg-counts 'hive) 0))
          (add-goal-spec! 'hive 'tech-infrastructure 'morph 1 520.0 'zerg-anti-mass-tank-t3)) ; governor-param: Hive morph vs >=4 Tanks
        (when (> (bldg-count-equivalent ready-bldg-counts 'hive) 0)
          (add-goal-spec! 'viper 'army-production 'train
                          (if (>= enemy-tank-cnt-plan 6) 4 3) ; pro-data: 3..4 Vipers (>=2 floor) vs mass Siege Tanks
                          524.0 'zerg-anti-mass-tank-t3)) ; governor-param: Viper Blinding Cloud/Abduct priority
        (when (not enemy-cap-air?)
          (when (and (= (bldg-count-equivalent total-bldg-counts 'spire) 0)
                     (= (bldg-count-equivalent total-bldg-counts 'greater-spire) 0))
            (add-goal-spec! 'spire 'tech-infrastructure 'build 1 510.0 'zerg-anti-mass-tank-t3)) ; governor-param: Spire unlock for Greater Spire
          (when (and (> (bldg-count-equivalent ready-bldg-counts 'hive) 0)
                     (> (bldg-count-equivalent ready-bldg-counts 'spire) 0)
                     (= (bldg-count-equivalent total-bldg-counts 'greater-spire) 0))
            (add-goal-spec! 'greater-spire 'tech-infrastructure 'morph 1 518.0 'zerg-anti-mass-tank-t3)) ; governor-param: Greater Spire morph vs >=4 Tanks
          (when (> (bldg-count-equivalent ready-bldg-counts 'greater-spire) 0)
            (when (< (unit-count-equivalent unit-counts 'corruptor) 3) ; pro-data: >=3 Corruptors for Brood Lord morphs
              (add-goal-spec! 'corruptor 'army-production 'train 4 516.0 'zerg-anti-mass-tank-t3)) ; governor-param: Corruptor morph feedstock
            (when (> (unit-count-equivalent unit-counts 'corruptor) 0)
              (add-goal-spec! 'brood-lord 'army-production 'morph 6 522.0 'zerg-anti-mass-tank-t3))))) ; governor-param: Brood Lord siege-line breaker
      ;; Boost ready-tech Ultralisk & Brood Lord whenever Ultralisk Cavern / Greater Spire are ready,
      ;; AND proactively escalate to Lurkers / Brood Lords / Vipers past 54 Drones vs Bunkers/Planetaries/Siege!
      (define zerg-siege-breaker-needed?
        (and (>= active-bases 3)
             (>= workers 52) ; pro-data: matchup worker/supply milestone
             (or (> (bldg-count-equivalent enemy-b-counts 'bunker) 0)
                 (> (bldg-count-equivalent enemy-b-counts 'planetary-fortress) 0)
                 (> (bldg-count-equivalent enemy-b-counts 'photon-cannon) 1)
                 (> (unit-count-equivalent enemy-u-counts 'siege-tank) 0)
                 (> (unit-count-equivalent enemy-u-counts 'colossus) 0)
                 (and (hash? raw-mirror-signals)
                      (> (safe-exact-int (hash-ref raw-mirror-signals 'enemy-siege-or-turtle-count 0) 0) 0)))))
      (when zerg-siege-breaker-needed?
        (when (and has-lair-or-hive-ready?
                   (= (bldg-count-equivalent total-bldg-counts 'hydralisk-den) 0))
          (add-goal-spec! 'hydralisk-den 'tech-infrastructure 'build 1 488.0 'zerg-siege-breaker))
        (when (and (> (bldg-count-equivalent ready-bldg-counts 'hydralisk-den) 0)
                   (= (bldg-count-equivalent total-bldg-counts 'lurker-den) 0))
          (add-goal-spec! 'lurker-den 'tech-infrastructure 'morph 1 492.0 'zerg-siege-breaker))
        (when (> (bldg-count-equivalent ready-bldg-counts 'lurker-den) 0)
          (when (< (unit-count-equivalent unit-counts 'hydralisk) 4)
            (add-goal-spec! 'hydralisk 'army-production 'train 6 493.0 'zerg-siege-breaker))
          (add-goal-spec! 'lurker 'army-production 'morph 8 496.0 'zerg-siege-breaker))
        (when (and has-lair-or-hive-ready?
                   (>= army-supply 36) ; pro-data: 3-base midgame siege-breaker Hive timing
                   (= (bldg-count-equivalent total-bldg-counts 'infestation-pit) 0)
                   (= (bldg-count-equivalent total-bldg-counts 'hive) 0))
          (add-goal-spec! 'infestation-pit 'tech-infrastructure 'build 1 486.0 'zerg-siege-breaker))
        (when (and (> (bldg-count-equivalent ready-bldg-counts 'infestation-pit) 0)
                   (= (bldg-count-equivalent total-bldg-counts 'hive) 0))
          (add-goal-spec! 'hive 'tech-infrastructure 'morph 1 490.0 'zerg-siege-breaker))
        (when (> (bldg-count-equivalent ready-bldg-counts 'hive) 0)
          (add-goal-spec! 'viper 'army-production 'train 2 495.0 'zerg-siege-breaker)
          (when (and (= (bldg-count-equivalent total-bldg-counts 'spire) 0)
                     (= (bldg-count-equivalent total-bldg-counts 'greater-spire) 0))
            (add-goal-spec! 'spire 'tech-infrastructure 'build 1 488.0 'zerg-siege-breaker))
          (when (and (> (bldg-count-equivalent ready-bldg-counts 'spire) 0)
                     (= (bldg-count-equivalent total-bldg-counts 'greater-spire) 0))
            (add-goal-spec! 'greater-spire 'tech-infrastructure 'morph 1 492.0 'zerg-siege-breaker))))
      (when (> (bldg-count-equivalent ready-bldg-counts 'ultralisk-cavern) 0)
        (add-goal-spec! 'chitinous-plating 'tech-infrastructure 'research 1 462.0 't3-endgame-tech)
        (add-goal-spec! 'anabolic-synthesis 'tech-infrastructure 'research 1 458.0 't3-endgame-tech)
        (add-goal-spec! 'ultralisk 'army-production 'train (if (>= active-bases 4) 6 4) 470.0 'ready-tech-ultralisk))
      (when (> (bldg-count-equivalent ready-bldg-counts 'greater-spire) 0)
        (when (< (unit-count-equivalent unit-counts 'corruptor) 2)
          (add-goal-spec! 'corruptor 'army-production 'train 4 (if zerg-siege-breaker-needed? 494.0 466.0) 'ready-tech-brood-lord))
        (add-goal-spec! 'brood-lord 'army-production 'morph (if (>= active-bases 4) 6 4) (if zerg-siege-breaker-needed? 497.0 474.0) 'ready-tech-brood-lord))
      ;; Loop 87D: Zerg vs lifted Terran buildings close-out (auto-queue Lair -> Spire -> Mutalisk/Corruptor)
      (define plan-enemy-lifted-t-cnt
        (if (hash? enemy-b-counts)
            (for/sum ([sym (in-list '(command-center-flying orbital-command-flying
                                      barracks-flying factory-flying starport-flying))])
              (let ([v (hash-ref enemy-b-counts sym 0)])
                (if (exact-integer? v) v 0)))
            0))
      (define plan-enemy-lifted-t-cc?
        (and (hash? enemy-b-counts)
             (> (+ (let ([v (hash-ref enemy-b-counts 'command-center-flying 0)]) (if (exact-integer? v) v 0))
                   (let ([v (hash-ref enemy-b-counts 'orbital-command-flying 0)]) (if (exact-integer? v) v 0)))
                0)))
      (define plan-mirror-lifted?
        (and (hash? raw-mirror-signals)
             (eq? (hash-ref raw-mirror-signals 'enemy-has-lifted-bldg? #f) #t)))
      (when (and (eq? enemy-race 'Terran)
                 (>= frame (SC2-SECONDS->FRAMES 180.0))
                 (or (> plan-enemy-lifted-t-cnt 0) plan-mirror-lifted?)
                 (or (>= frame (SC2-SECONDS->FRAMES 240.0))
                     plan-enemy-lifted-t-cc?
                     (>= (exact->inexact army-supply) (* 1.5 (max 8.0 (exact->inexact enemy-threat-supply))))))
        (when (and (= (bldg-count-equivalent total-bldg-counts 'lair) 0)
                   (= (bldg-count-equivalent total-bldg-counts 'hive) 0)
                   (> (bldg-count-equivalent ready-bldg-counts 'spawning-pool) 0))
          (add-goal-spec! 'lair 'tech-infrastructure 'morph 1 512.0 'zerg-lifted-terran-closeout))
        (when (and has-lair-or-hive-ready?
                   (= (bldg-count-equivalent total-bldg-counts 'spire) 0)
                   (= (bldg-count-equivalent total-bldg-counts 'greater-spire) 0))
          (add-goal-spec! 'spire 'tech-infrastructure 'build 1 516.0 'zerg-lifted-terran-closeout))
        (when (and (or (> (bldg-count-equivalent ready-bldg-counts 'spire) 0)
                       (> (bldg-count-equivalent ready-bldg-counts 'greater-spire) 0))
                   (< (+ (unit-count-equivalent unit-counts 'mutalisk)
                         (unit-count-equivalent unit-counts 'corruptor))
                      4))
          (add-goal-spec! 'mutalisk 'army-production 'train 4 518.0 'zerg-lifted-terran-closeout))))

    ;; TvT scaling (`barracks-techlab`, 2nd `factory`, `marauder`, `siege-tank`, `medivac`, `viking-fighter`)
    ;; and ready-tech / enemy-triggered Ghost & Liberator counters (`#5123417`, `#5123667`, `#5123937`).
    (when (eq? race 'Terran)
      ;; TvT Anti-Mass-Reaper (>=4 Reapers, <9000f, counter deficit < 0.65 * Reapers):
      ;; Prioritize Hellion / Marauder / Siege Tank (and 1 defensive Bunker if bunkers==0 & under-attack?)
      ;; ahead of naked 3rd Barracks and unescorted CommandCenter.
      (when plan-terran-anti-mass-reaper?
        (define reaper-counter-need
          (max 3 ; physics: >=3 mobile/armored Reaper counters minimum
               (inexact->exact (ceiling (* SC2-ANTI-MASS-REAPER-COUNTER-RATIO plan-enemy-reaper-cnt)))))
        (when (and (= (bldg-count-equivalent total-bldg-counts 'factory) 0)
                   (> (bldg-count-equivalent ready-bldg-counts 'barracks) 0)
                   (>= gas 75)) ; physics: near-cash 100G Factory unlock vs mass Reapers
          (add-goal-spec! 'factory 'survival-supply 'build 1 615.0 'tvt-anti-mass-reaper)) ; governor-param: Factory #1 anti-Reaper unlock
        (when (> (bldg-count-equivalent ready-bldg-counts 'factory) 0)
          (if (and (= (bldg-count-equivalent total-bldg-counts 'factory-techlab) 0)
                   (>= (unit-count-equivalent unit-counts 'hellion) 2) ; pro-data: attach TechLab after 2 Hellions for SiegeTank #1
                   (>= gas 50)) ; physics: 25G TechLab + 25G buffer
              (add-goal-spec! 'factory-techlab 'survival-supply 'addon 1 638.0 'tvt-anti-mass-reaper) ; governor-param: TechLab #1 anti-Reaper unlock
              (add-goal-spec! 'hellion 'survival-supply 'train
                              (min 8 (max 4 reaper-counter-need)) ; pro-data: 4..8 Hellions to match Reaper speed
                              625.0 'tvt-anti-mass-reaper))) ; governor-param: Hellion anti-Reaper priority
        (when (> (bldg-count-equivalent ready-bldg-counts 'factory-techlab) 0)
          (add-goal-spec! 'siege-tank 'survival-supply 'train
                          (max 2 (quotient (add1 reaper-counter-need) 2)) ; physics: 1 Tank = 2x Reaper counter weight
                          635.0 'tvt-anti-mass-reaper)) ; governor-param: Siege Tank anti-Reaper anchor priority
        (when (> (bldg-count-equivalent ready-bldg-counts 'barracks-techlab) 0)
          (add-goal-spec! 'marauder 'survival-supply 'train
                          (min 8 (max 3 reaper-counter-need)) ; pro-data: 3..8 Marauders armored anti-Reaper wall
                          618.0 'tvt-anti-mass-reaper)) ; governor-param: Marauder anti-Reaper priority
        (when (and under-attack?
                   (= (bldg-count-equivalent total-bldg-counts 'bunker) 0)
                   (> (bldg-count-equivalent ready-bldg-counts 'barracks) 0)
                   (>= (+ (unit-count-equivalent unit-counts 'marine)
                          (unit-count-equivalent unit-counts 'marauder))
                       1)) ; physics: >=1 bio occupant so Bunker is never empty
          (add-goal-spec! 'bunker 'survival-supply 'build 1 628.0 'tvt-anti-mass-reaper))) ; governor-param: 1st defensive Bunker under Reaper attack
      ;; [ISSUE-R5-1] TvP Cannon Contain Break & Early Factory/Tank Progression
      (when (or tvp-cannon-contain?
                (and (eq? enemy-race 'Protoss)
                     (> (bldg-count-equivalent total-bldg-counts 'barracks) 0)
                     (or (> total-gas-bldgs 0) (>= gas 50) (>= frame (SC2-SECONDS->FRAMES 80.36)))))
        (when (= (bldg-count-equivalent total-bldg-counts 'factory) 0)
          (add-goal-spec! 'factory 'tech-infrastructure 'build 1
                          (if tvp-cannon-contain? 495.0 476.0)
                          'tvp-cannon-contain-break))
        (when (and (> (bldg-count-equivalent ready-bldg-counts 'factory) 0)
                   (= (bldg-count-equivalent total-bldg-counts 'factory-techlab) 0)
                   (not (facility-addon-slot-occupied? 'factory-techlab ready-bldg-counts total-bldg-counts #:min-ready-floor 1)))
          (add-goal-spec! 'factory-techlab 'tech-infrastructure 'addon 1
                          (if tvp-cannon-contain? 494.0 475.0)
                          'tvp-cannon-contain-break))
        (when (and (> (bldg-count-equivalent ready-bldg-counts 'factory-techlab) 0)
                   (< (unit-count-equivalent unit-counts 'siege-tank) (if tvp-cannon-contain? 3 2)))
          (add-goal-spec! 'siege-tank 'army-production 'train (if tvp-cannon-contain? 3 2)
                          (if tvp-cannon-contain? 496.0 474.0)
                          'tvp-cannon-contain-break))
        (when (and tvp-cannon-contain?
                   (> (bldg-count-equivalent ready-bldg-counts 'barracks-techlab) 0)
                   (not (sc2-tech-already-satisfied? 'concussive-shells total-bldg-counts researched-upgrades pending-upgrades 1)))
          (add-goal-spec! 'concussive-shells 'tech-infrastructure 'research 1 478.0 'tvp-cannon-contain-break)))
      ;; W9-P0-1-belief (#17): Always schedule Factory TechLab + Siege Tanks cleanly alongside Bio across ALL Terran matchups
      ;; (fixes 39 Widow Mines / 0 Siege Tanks in TvT and TvX!)
      (when (and (> (bldg-count-equivalent ready-bldg-counts 'factory) 0)
                 (= (bldg-count-equivalent total-bldg-counts 'factory-techlab) 0)
                 (not (facility-addon-slot-occupied? 'factory-techlab ready-bldg-counts total-bldg-counts #:min-ready-floor 1))
                 (>= workers 22) ; pro-data: matchup worker/supply milestone
                 (not under-early-rush-crisis?))
        (add-goal-spec! 'factory-techlab 'tech-infrastructure 'addon 1 496.0 'terran-bio-tank-core))
      (when (and (> (bldg-count-equivalent ready-bldg-counts 'factory-techlab) 0)
                 (not (and (not (eq? enemy-race 'Terran))
                           (> (bldg-count-equivalent ready-bldg-counts 'starport) 0)
                           (= (unit-count-equivalent unit-counts 'medivac) 0)
                           (>= (+ (unit-count-equivalent unit-counts 'marine)
                                  (unit-count-equivalent unit-counts 'marauder)) 6)
                           (< gas 225))) ; physics: resource bank plan threshold
                 (< (unit-count-equivalent unit-counts 'siege-tank) (if (>= active-bases 2) 8 3)))
        (add-goal-spec! 'siege-tank 'army-production 'train (if (>= active-bases 2) 8 3)
                        (cond
                          [(and (eq? enemy-race 'Terran)
                                (< (unit-count-equivalent unit-counts 'siege-tank)
                                   (if (>= active-bases 2) 6 4)))
                           515.0]
                          [(< (unit-count-equivalent unit-counts 'siege-tank) 4) 505.0]
                          [else 492.0])
                        'terran-bio-tank-core))
      (when (and (memq enemy-race '(Terran Protoss))
                 (< (bldg-count-equivalent total-bldg-counts 'barracks-techlab) desired-rax-tl)
                 (not (facility-addon-slot-occupied? 'barracks-techlab ready-bldg-counts total-bldg-counts #:min-ready-floor 1)))
        (add-goal-spec! 'barracks-techlab 'tech-infrastructure 'addon desired-rax-tl 466.0 'tvt-rax-techlab-scaling))
      (when (and (or (eq? enemy-race 'Terran)
                     (>= (unit-count-equivalent enemy-u-counts 'siege-tank) 2))
                 (>= desired-factories 2))
        (when (< (bldg-count-equivalent total-bldg-counts 'factory) desired-factories)
          (add-goal-spec! 'factory 'tech-infrastructure 'build desired-factories 478.0 'tvt-mech-scaling))
        (when (and (>= (bldg-count-equivalent ready-bldg-counts 'factory) 2)
                   (< (bldg-count-equivalent total-bldg-counts 'factory-techlab) desired-factories)
                   (not (facility-addon-slot-occupied? 'factory-techlab ready-bldg-counts total-bldg-counts #:min-ready-floor 1)))
          (add-goal-spec! 'factory-techlab 'tech-infrastructure 'addon desired-factories 496.0 'tvt-mech-scaling)))
      (when (and (eq? enemy-race 'Terran) (>= effective-phase-supply 26))
        (when (> (bldg-count-equivalent ready-bldg-counts 'barracks-techlab) 0)
          (add-goal-spec! 'marauder 'army-production 'train (if (>= active-bases 2) 10 4) 462.0 'tvt-bio-tank))
        (when (> (bldg-count-equivalent ready-bldg-counts 'factory-techlab) 0)
          (add-goal-spec! 'siege-tank 'army-production 'train (if (>= active-bases 2) 8 3)
                          (if (< (unit-count-equivalent unit-counts 'siege-tank)
                                 (if (>= active-bases 2) 6 4))
                              515.0
                              502.0)
                          'tvt-bio-tank))
        (when (> (bldg-count-equivalent ready-bldg-counts 'starport) 0)
          (add-goal-spec! 'medivac 'army-production 'train 4 464.0 'tvt-bio-tank)
          (add-goal-spec! 'viking-fighter 'army-production 'train
                          (if (or (> enemy-air-combat-cnt-plan 0)
                                  (and (eq? enemy-race 'Terran)
                                       (or (>= (unit-count-equivalent enemy-u-counts 'siege-tank) 1)
                                           (>= (unit-count-equivalent enemy-u-counts 'siege-tank-sieged) 1)
                                           (>= (bldg-count-equivalent enemy-b-counts 'factory) 1)
                                           (>= (unit-count-equivalent enemy-u-counts 'viking-fighter) 1))))
                              6
                              4)
                          465.0 'tvt-bio-tank)))
      (define dyn-enemy-ht-archon-cnt
        (+ (unit-count-equivalent enemy-u-counts 'high-templar)
           (unit-count-equivalent enemy-u-counts 'archon)))
      (define dyn-scouted-ht-archon-or-ta?
        (or (> dyn-enemy-ht-archon-cnt 0)
            (> (bldg-count-equivalent enemy-b-counts 'templar-archive) 0)))
      (define dyn-ht-archon-ghost-need?
        (or plan-high-sustain-gnd?
            (>= dyn-enemy-ht-archon-cnt 4) ; pro-data: >=4 HT/Archon urgent Ghost EMP trigger
            (and (>= (unit-count-equivalent enemy-u-counts 'high-templar) 2) ; pro-data: >=2 High Templar + TA trigger
                 (> (bldg-count-equivalent enemy-b-counts 'templar-archive) 0)))) ; physics: scouted Templar Archive
      (define dyn-tvz-late-ghost-target?
        (and (eq? enemy-race 'Zerg)
             (or plan-high-sustain-gnd?
                 (and (>= frame (SC2-SECONDS->FRAMES PRO-TVZ-GHOST-ACADEMY-SEC))
                      (or (>= active-bases 3) (>= army-supply 34)) ; pro-data: 3-base or 34-army late TvZ Ghost floor
                      (or (> plan-believed-opp-army 24.0) ; pro-data: >24 enemy army supply late TvZ check
                          (> (bldg-count-equivalent enemy-b-counts 'hive) 0) ; physics: Hive tech
                          (> (bldg-count-equivalent enemy-b-counts 'infestation-pit) 0) ; physics: Infestation Pit tech
                          (> (bldg-count-equivalent enemy-b-counts 'lurker-den) 0) ; physics: Lurker Den tech
                          (> (unit-count-equivalent enemy-u-counts 'lurker) 0) ; physics: Lurker unit
                          (> (unit-count-equivalent enemy-u-counts 'infestor) 0) ; physics: Infestor caster
                          (> (unit-count-equivalent enemy-u-counts 'viper) 0) ; physics: Viper caster
                          (> (unit-count-equivalent enemy-u-counts 'ultralisk) 0) ; physics: Ultralisk T3
                          (> (unit-count-equivalent enemy-u-counts 'brood-lord) 0)))))) ; physics: Brood Lord T3
      (when (if (eq? enemy-race 'Zerg)
                dyn-tvz-late-ghost-target?
                (and (or (>= active-bases 3) ; pro-data: 3-base Ghost Academy window
                         plan-high-sustain-gnd?
                         (>= frame (SC2-SECONDS->FRAMES 420.0)) ; pro-data: 7:00 Ghost Academy fallback
                         dyn-scouted-ht-archon-or-ta?)
                     (or terran-need-ghost? dyn-ht-archon-ghost-need?)))
        (add-goal-spec! 'ghost-academy 'tech-infrastructure 'build 1 ; physics: singleton Ghost Academy
                        (cond
                          [dyn-ht-archon-ghost-need? 524.0] ; governor-param: urgent Ghost Academy EMP unlock
                          [(>= active-bases 2) 478.0] ; governor-param: 2+ base Ghost Academy priority
                          [else 474.0]) ; governor-param: 1-base Ghost Academy fallback
                        't3-ghost-counter))
      (when (and plan-high-sustain-gnd?
                 (> (bldg-count-equivalent ready-bldg-counts 'barracks) 0) ; physics: ready Barracks addon parent
                 (= (bldg-count-equivalent total-bldg-counts 'barracks-techlab) 0) ; physics: missing Barracks TechLab for Ghosts
                 (not (facility-addon-slot-occupied? 'barracks-techlab ready-bldg-counts total-bldg-counts #:min-ready-floor 1))) ; physics: open addon slot
        (add-goal-spec! 'barracks-techlab 'tech-infrastructure 'addon 1 518.0 't3-ghost-counter)) ; governor-param: TechLab unlock for EMP Ghosts
      (when (and plan-high-sustain-gnd? (> (bldg-count-equivalent ready-bldg-counts 'factory-techlab) 0)) ; physics: ready Factory TechLab for Tanks
        (add-goal-spec! 'siege-tank 'army-production 'train 8 526.0 'anti-sustain-ground)) ; physics: 13t Siege Tank splash outranges 5t Queens
      (define eff-desired-ghosts
        (if dyn-ht-archon-ghost-need?
            (max desired-ghosts (min 10 (max 4 (inexact->exact (ceiling (* 0.5 dyn-enemy-ht-archon-cnt)))))) ; pro-data: 4..10 Ghosts vs psionic/sustain casters
            desired-ghosts))
      (when (and (> (bldg-count-equivalent ready-bldg-counts 'ghost-academy) 0) ; physics: ready Ghost Academy prereq
                 (< (unit-count-equivalent unit-counts 'ghost) eff-desired-ghosts))
        (add-goal-spec! 'ghost 'army-production 'train eff-desired-ghosts
                        (cond
                          [dyn-ht-archon-ghost-need? 522.0] ; governor-param: urgent Ghost EMP priority
                          [terran-need-ghost? 480.0] ; governor-param: standard Ghost counter priority
                          [else 465.0]) ; governor-param: proactive Ghost priority
                        't3-ghost-counter))
      (when (and (>= active-bases 3)
                 terran-need-lib?
                 (> (bldg-count-equivalent ready-bldg-counts 'starport) 0))
        (add-goal-spec! 'liberator 'army-production 'train desired-libs 474.0 't3-liberator-counter))
      ;; Proactive Widow Mine, Raven, and Viking multi-task/control production when facilities are ready
      ;; (W9-P0-1-belief: cap Widow Mines <= 2 when Factory TechLab exists and Siege Tanks < 4 so Tanks train first!)
      ;; (L20-P0-2 `#17/#32 TvT`: never clog the sole bare Factory with Widow Mines while Factory TechLab is still unbuilt!)
      ;; (L36-P0-2 `#5138233 TvP`: hard-cap early TvP Widow Mines <= 2 [< 5:00 or < 3 bases], <= 3 midgame!)
      (define dyn-wm-cap
        (if (eq? enemy-race 'Protoss)
            (if (or (< frame (SC2-SECONDS->FRAMES 300.0)) (< active-bases 3)) 2 3)
            (if (>= active-bases 2) 3 1)))
      (when (and (> (bldg-count-equivalent ready-bldg-counts 'factory) 0)
                 (not (and (= (bldg-count-equivalent total-bldg-counts 'factory-techlab) 0)
                           (<= (bldg-count-equivalent ready-bldg-counts 'factory) 1)
                           (>= workers 22))) ; pro-data: matchup worker/supply milestone
                 (or (memq enemy-race '(Protoss Zerg)) (>= active-bases 2))
                 (not (and (> (bldg-count-equivalent ready-bldg-counts 'factory-techlab) 0)
                           (< (unit-count-equivalent unit-counts 'siege-tank) 4)
                           (>= (unit-count-equivalent unit-counts 'widow-mine) 2)))
                 (< (unit-count-equivalent unit-counts 'widow-mine) dyn-wm-cap))
        (add-goal-spec! 'widow-mine 'army-production 'train dyn-wm-cap
                        462.0 'proactive-widow-mine-harass))
      (when (and (> (bldg-count-equivalent ready-bldg-counts 'starport) 0)
                 (> (bldg-count-equivalent ready-bldg-counts 'starport-techlab) 0)
                 (< (unit-count-equivalent unit-counts 'raven) (if (or eff-req-det? (>= active-bases 2)) 2 1)))
        (add-goal-spec! 'raven 'intel-recon 'train (if (or eff-req-det? (>= active-bases 2)) 2 1)
                        (if eff-req-det? 496.0 462.0)
                        'proactive-raven-intel))
      (when (and (> (bldg-count-equivalent ready-bldg-counts 'starport) 0)
                 (< (unit-count-equivalent unit-counts 'medivac) 2)
                 (>= (+ (unit-count-equivalent unit-counts 'marine)
                        (unit-count-equivalent unit-counts 'marauder))
                     6))
        (add-goal-spec! 'medivac 'army-production 'train 2 464.0 'proactive-bio-medivac))
      (define dyn-anti-colossus-vikings
        (min 12 (max (if (> (bldg-count-equivalent enemy-b-counts 'robotics-bay) 0) 3 0)
                     (* 3 (unit-count-equivalent enemy-u-counts 'colossus)))))
      ;; L43-P0-2a (`TvT` 141-tick Viking leak & `H2H #02 TvT` Viking parity):
      ;; Strictly gate Terran Viking demand behind real enemy air combat, TvT, scouted Stargate/Spire/Starport,
      ;; Colossus/RoboBay, or capital-air override -- NEVER trigger Vikings against pure Overlord/ground Zerg armies!
      (define plan-enemy-air-combat-cnt
        (for/sum ([u (in-list '(mutalisk corruptor brood-lord viper
                                phoenix oracle void-ray carrier tempest mothership
                                banshee liberator viking-fighter battlecruiser))])
          (unit-count-equivalent enemy-u-counts u)))
      (define plan-enemy-air-tech-scouted?
        (or (> (bldg-count-equivalent enemy-b-counts 'stargate) 0)
            (> (bldg-count-equivalent enemy-b-counts 'fleet-beacon) 0)
            (> (bldg-count-equivalent enemy-b-counts 'spire) 0)
            (> (bldg-count-equivalent enemy-b-counts 'greater-spire) 0)
            (> (bldg-count-equivalent enemy-b-counts 'starport) 0)
            (> (bldg-count-equivalent enemy-b-counts 'starport-techlab) 0)
            (> (bldg-count-equivalent enemy-b-counts 'fusion-core) 0)))
      (define plan-terran-viking-allowed?
        (or (>= plan-enemy-air-combat-cnt 1)
            (eq? enemy-race 'Terran)
            plan-enemy-air-tech-scouted?
            (> dyn-anti-colossus-vikings 0)
            enemy-cap-air?
            opp-cap-air-override?
            (and eff-req-aa?
                 (= (hash-count enemy-u-counts) 0)
                 (= (hash-count enemy-b-counts) 0))))
      (define plan-tvt-mech-or-viking-seen?
        (and (eq? enemy-race 'Terran)
             (or (>= (unit-count-equivalent enemy-u-counts 'siege-tank) 1)
                 (>= (unit-count-equivalent enemy-u-counts 'siege-tank-sieged) 1)
                 (>= (bldg-count-equivalent enemy-b-counts 'factory) 1)
                 (>= (unit-count-equivalent enemy-u-counts 'viking-fighter) 1))))
      (define plan-enemy-colossus-cnt (unit-count-equivalent enemy-u-counts 'colossus))
      (define plan-viking-obs-air-or-colossus
        (+ plan-enemy-air-combat-cnt plan-enemy-colossus-cnt))
      (define plan-viking-mass-air-unlock?
        (or enemy-cap-air?
            opp-cap-air-override?
            (>= plan-enemy-air-combat-cnt 8)
            (>= plan-enemy-colossus-cnt 3)))
      (define plan-tvt-healthy-tank-vision?
        (and (eq? enemy-race 'Terran)
             (>= (+ (unit-count-equivalent enemy-u-counts 'siege-tank)
                    (unit-count-equivalent enemy-u-counts 'siege-tank-sieged))
                 3)
             (>= (unit-count-equivalent unit-counts 'siege-tank) 5)
             (>= (unit-count-equivalent unit-counts 'medivac) 3)
             (>= army-supply 48)
             (>= (exact->inexact army-supply) (* 1.25 (exact->inexact enemy-threat-supply)))))
      (define plan-viking-no-air-combat-cap?
        (and (= plan-enemy-air-combat-cnt 0)
             (= dyn-anti-colossus-vikings 0)
             (= (bldg-count-equivalent enemy-b-counts 'robotics-bay) 0)
             (not plan-tvt-mech-or-viking-seen?)
             (not plan-tvt-healthy-tank-vision?)
             (not enemy-cap-air?)
             (not opp-cap-air-override?)))
      (define plan-viking-unscouted-tvt?
        (and (eq? enemy-race 'Terran)
             (or (not (hash? enemy-u-counts)) (= (hash-count enemy-u-counts) 0))
             (or (not (hash? enemy-b-counts)) (= (hash-count enemy-b-counts) 0))))
      (define plan-viking-ratio-cap
        (cond
          [plan-viking-no-air-combat-cap?
           (if plan-viking-unscouted-tvt? 1 0)]
          [plan-viking-mass-air-unlock?
           (min 24 (max 10 (inexact->exact
                            (ceiling (max (* 1.5 plan-enemy-air-combat-cnt)
                                          (* 3 plan-enemy-colossus-cnt)
                                          (if enemy-cap-air? 20.0 0.0))))))]
          [else
           (min 8 (max (if plan-tvt-healthy-tank-vision? 6 4)
                       (inexact->exact (ceiling (* 1.25 plan-viking-obs-air-or-colossus)))
                       (if (>= (unit-count-equivalent enemy-u-counts 'banshee) 2)
                           (* 2 (unit-count-equivalent enemy-u-counts 'banshee))
                           0)
                       (* 3 plan-enemy-colossus-cnt)))]))
      (define plan-tvt-viking-parity
        (if (eq? enemy-race 'Terran)
            (if (or (> plan-enemy-air-combat-cnt 0)
                    plan-tvt-mech-or-viking-seen?)
                (min plan-viking-ratio-cap
                     (max (if plan-tvt-healthy-tank-vision? 6 4)
                          (+ (unit-count-equivalent enemy-u-counts 'viking-fighter) 2)))
                4)
            0))
      (define dyn-viking-target
        (let ([raw-tgt (max dyn-anti-colossus-vikings
                            plan-tvt-viking-parity
                            (cond
                              [enemy-cap-air? 20]
                              [eff-req-aa? 6]
                              [else 2]))])
          (min plan-viking-ratio-cap raw-tgt)))
      (when (and (> (bldg-count-equivalent ready-bldg-counts 'starport) 0)
                 plan-terran-viking-allowed?
                 (< (unit-count-equivalent unit-counts 'viking-fighter) dyn-viking-target))
        (add-goal-spec! 'viking-fighter 'army-production 'train
                        dyn-viking-target
                        (cond
                          [enemy-cap-air? 496.0]
                          [(> dyn-anti-colossus-vikings 0) 494.0]
                          [eff-req-aa? 492.0]
                          [else 458.0])
                        (cond
                          [enemy-cap-air? 'anti-capital-air]
                          [(> dyn-anti-colossus-vikings 0) 'anti-colossus-viking]
                          [else 'proactive-viking-control])))
      ;; [BUG-4] Multi-Starport + StarportReactor scaling vs enemy capital air (`FastBC`, `Tempest`, `Carrier`, `BroodLord`)
      (when enemy-cap-air?
        (define want-cap-air-starports (if (>= active-bases 3) 3 2))
        (define want-cap-air-reactors (if (>= active-bases 3) 2 1))
        (when (and (> (bldg-count-equivalent ready-bldg-counts 'factory) 0)
                   (< (bldg-count-equivalent total-bldg-counts 'starport) want-cap-air-starports))
          (add-goal-spec! 'starport 'tech-infrastructure 'build want-cap-air-starports 488.0 'anti-capital-air))
        (when (and (> (bldg-count-equivalent ready-bldg-counts 'starport) 0)
                   (< (bldg-count-equivalent total-bldg-counts 'starport-reactor) want-cap-air-reactors)
                   (not (facility-addon-slot-occupied? 'starport-reactor ready-bldg-counts total-bldg-counts #:min-ready-floor 1))
                   (or (> (bldg-count-equivalent total-bldg-counts 'starport-techlab) 0)
                       (>= (bldg-count-equivalent total-bldg-counts 'starport) 2)
                       (not requires-detection?)))
          (add-goal-spec! 'starport-reactor 'tech-infrastructure 'addon want-cap-air-reactors 486.0 'anti-capital-air)))
      ;; [NOTE-R4-B] Anti-Capital-Air (`tempest`, `carrier`, `battlecruiser`, `brood-lord`):
      ;; boost Armory + Thors (< 5-6) alongside Viking-Fighter, plus `+1` Ship Weapons when air fleet >= 4.
      (when (and enemy-cap-air?
                 (or enemy-cap-air-ground-aa?
                     (> (bldg-count-equivalent total-bldg-counts 'factory-techlab) 0)))
        (when (and (> (bldg-count-equivalent ready-bldg-counts 'factory) 0)
                   (= (bldg-count-equivalent total-bldg-counts 'armory) 0))
          (add-goal-spec! 'armory 'tech-infrastructure 'build 1
                          (if enemy-cap-air-ground-aa? 494.0 486.0)
                          'anti-capital-air))
        (when (and (> (bldg-count-equivalent ready-bldg-counts 'starport) 0)
                   (< (unit-count-equivalent unit-counts 'viking-fighter) 20))
          (add-goal-spec! 'viking-fighter 'army-production 'train 20 496.0 'anti-capital-air)))
      (when (and enemy-cap-air?
                 (> (bldg-count-equivalent ready-bldg-counts 'factory-techlab) 0)
                 (> (bldg-count-equivalent ready-bldg-counts 'armory) 0)
                 (< (unit-count-equivalent unit-counts 'thor) desired-thors))
        (add-goal-spec! 'thor 'army-production 'train desired-thors
                        (if enemy-cap-air-ground-aa? 495.0 494.0)
                        'anti-capital-air))
      (when ship-weap-due?
        (add-goal-spec! 'terran-ship-weapons-1 'tech-infrastructure 'research 1 492.5 'anti-capital-air))
      ;; Dual Starports on 4+ bases vs enemy Robo-Bay/Colossus or Hive/Viper/BroodLord/Ultralisk
      (when (and (>= active-bases 4)
                 (> (bldg-count-equivalent ready-bldg-counts 'factory) 0)
                 (or (> (bldg-count-equivalent enemy-b-counts 'robotics-bay) 0)
                     (> (unit-count-equivalent enemy-u-counts 'colossus) 0)
                     (> (bldg-count-equivalent enemy-b-counts 'hive) 0)
                     (> (unit-count-equivalent enemy-u-counts 'viper) 0)
                     (> (unit-count-equivalent enemy-u-counts 'brood-lord) 0)
                     (> (unit-count-equivalent enemy-u-counts 'ultralisk) 0))
                 (< (bldg-count-equivalent total-bldg-counts 'starport) 2))
        (add-goal-spec! 'starport 'production-scaling 'build 2 486.0 'terran-4base-dual-starport))
      ;; Declarative Layer-2 4th+-base Planetary Fortress & 1-2 Perimeter Sensor Towers
      (when (and (>= active-bases 4)
                 (> (bldg-count-equivalent ready-bldg-counts 'engineering-bay) 0))
        (define desired-pfs (max 1 (- active-bases 3)))
        (when (< (bldg-count-equivalent total-bldg-counts 'planetary-fortress) desired-pfs)
          (add-goal-spec! 'planetary-fortress 'survival-supply 'morph desired-pfs
                          488.0 'terran-4base-planetary-fortress)))
      (when (and (>= active-bases 3)
                 (or (>= active-bases 4) (>= workers PRO-INFRA-WORKERS-KNOT-2))
                 (> (bldg-count-equivalent ready-bldg-counts 'engineering-bay) 0)
                 (not crisis-defer?))
        (define desired-sensor-towers (if (>= active-bases 4) 2 1))
        (when (< (bldg-count-equivalent total-bldg-counts 'sensor-tower) desired-sensor-towers)
          (add-goal-spec! 'sensor-tower 'intel-recon 'build desired-sensor-towers
                          464.0 'terran-perimeter-sensor-tower)))
      ;; [BUG-5] Terran contained on <= 3 CCs with >= 1500M bank: queue breakout Orbital/CCs
      (when (and (<= active-bases 3)
                 (<= plan-total-townhalls 3)
                 (>= minerals 1500) ; physics: resource bank plan threshold
                 (>= workers 18)) ; pro-data: matchup worker/supply milestone
        (add-goal-spec! 'command-center 'economy-expansion 'expand (add1 active-bases) 478.0 'terran-breakout-cc)))

    ;; [NOTE-R4-A] Base-Defense Crisis: focus all resources/larva/production on immediate defenders.
    (when crisis-defer?
      (case race
        [(Zerg)
         (when (> (bldg-count-equivalent ready-bldg-counts 'spawning-pool) 0)
           (add-goal-spec! 'queen 'army-production 'train (min zerg-queen-hard-cap (+ active-bases 2)) 468.0 'crisis-defense)
           (when (and severe-crisis-static-def? (< (bldg-count-equivalent total-bldg-counts 'spine-crawler) 2))
             (add-goal-spec! 'spine-crawler 'survival-supply 'build 2 470.0 'crisis-defense)))
         (when (> (bldg-count-equivalent ready-bldg-counts 'roach-warren) 0)
           (add-goal-spec! 'roach 'army-production 'train 16 471.0 'crisis-defense)
           (when (> (unit-count-equivalent unit-counts 'roach) 0)
             (add-goal-spec! 'ravager 'army-production 'morph (min 6 (unit-count-equivalent unit-counts 'roach)) 469.0 'crisis-defense)))]
        [(Protoss)
         (when (> (bldg-count-equivalent ready-bldg-counts 'cybernetics-core) 0)
           (add-goal-spec! 'stalker 'army-production 'train 14 471.0 'crisis-defense)
           (when (and severe-crisis-static-def? (< (bldg-count-equivalent total-bldg-counts 'shield-battery) 2))
             (add-goal-spec! 'shield-battery 'survival-supply 'build 2 469.0 'crisis-defense)))
         (when (> (bldg-count-equivalent ready-bldg-counts 'robotics-facility) 0)
           (add-goal-spec! 'immortal 'army-production 'train 6 472.0 'crisis-defense))
         (when (> (+ (bldg-count-equivalent ready-bldg-counts 'gateway)
                     (bldg-count-equivalent ready-bldg-counts 'warp-gate)) 0)
           (add-goal-spec! 'zealot 'army-production 'train 12 466.0 'crisis-defense))]
        [(Terran)
         (when (> (bldg-count-equivalent ready-bldg-counts 'factory-techlab) 0)
           (add-goal-spec! 'siege-tank 'army-production 'train 8 471.0 'crisis-defense))
         (when (> (bldg-count-equivalent ready-bldg-counts 'barracks-techlab) 0)
           (add-goal-spec! 'marauder 'army-production 'train 10 469.0 'crisis-defense))
         (when (and severe-crisis-static-def?
                    (> (bldg-count-equivalent ready-bldg-counts 'barracks) 0)
                    (< (bldg-count-equivalent total-bldg-counts 'bunker)
                       (if (or (< frame (SC2-SECONDS->FRAMES 178.57)) under-early-rush-crisis?) 1 2)))
           (add-goal-spec! 'bunker 'survival-supply 'build
                           (if (or (< frame (SC2-SECONDS->FRAMES 178.57)) under-early-rush-crisis?) 1 2)
                           468.0 'crisis-defense))]))

    ;; Protoss Anti-Capital-Air (`tempest`, `carrier`, `battlecruiser`, `brood-lord`),
    ;; [ISSUE-R5-2] PvT fast-kiter counter, proactive Adept/Oracle harass, & 4th Nexus.
    (when (eq? race 'Protoss)
      (when (and pvt-fast-kiter-threat?
                 (> (bldg-count-equivalent ready-bldg-counts 'cybernetics-core) 0))
        (define mass-reapers? (>= (unit-count-equivalent enemy-u-counts 'reaper) 2))
        (define cur-gw-cnt (+ (bldg-count-equivalent total-bldg-counts 'gateway)
                              (bldg-count-equivalent total-bldg-counts 'warp-gate)))
        (define cur-st-cnt (unit-count-equivalent unit-counts 'stalker))
        (define cur-sb-cnt (bldg-count-equivalent total-bldg-counts 'shield-battery))
        ;; L57-B2 (`L54-1C` strictly under `mass-reapers?` >= 2 Reapers): Rank Gateway #2 (504.0)
        ;; strictly above Shield Battery (cap qty=1 until gateways >= 2 && stalkers >= 2; 496.0 for #1, 484.0 for #2)!
        (define sb-target (if (and mass-reapers? (or (< cur-gw-cnt 2) (< cur-st-cnt 2))) 1 2))
        (add-goal-spec! 'stalker 'army-production 'train 8 (if mass-reapers? 512.0 492.0) 'pvt-fast-kiter-counter)
        (unless mass-reapers?
          (add-goal-spec! 'adept 'army-production 'train 4 486.0 'pvt-fast-kiter-counter))
        (when (and mass-reapers? (< cur-gw-cnt 2))
          (add-goal-spec! 'gateway 'production-scaling 'build 2 504.0 'pvt-fast-kiter-counter))
        (add-goal-spec! 'shield-battery 'survival-supply 'build sb-target
                        (if (and mass-reapers? (= cur-sb-cnt 0)) 496.0 484.0)
                        'pvt-fast-kiter-counter))
      (let* ([adept-punish-tgt (protoss-unwalled-adept-target enemy-race)]
             [total-adepts-produced
              (max (unit-count-equivalent unit-counts 'adept)
                   (if (exact-nonnegative-integer? ws-total-adepts-produced)
                       ws-total-adepts-produced
                       0))])
        (when (and ws-enemy-wall-open?
                   (>= frame (SC2-SECONDS->FRAMES 105.0))
                   (<= frame (SC2-SECONDS->FRAMES 270.0))
                   (not under-attack?)
                   (<= enemy-threat-supply 0)
                   (not under-early-rush-crisis?)
                   (not pvt-fast-kiter-threat?)
                   (not suppress-opening-harass?)
                   (not eff-req-aa?)
                   (not eff-req-det?)
                   (not enemy-cap-air?)
                   (sg-unit-allowed? 'adept)
                   (> (bldg-count-equivalent ready-bldg-counts 'cybernetics-core) 0)
                   (< total-adepts-produced adept-punish-tgt))
          (add-goal-spec! 'adept 'army-production 'train adept-punish-tgt 492.0 'proactive-adept-harass)))
      (when (and (> (bldg-count-equivalent ready-bldg-counts 'stargate) 0)
                 (not enemy-cap-air?)
                 (not suppress-opening-harass?)
                 (not eff-req-aa?)
                 (sg-unit-allowed? 'oracle)
                 (< (unit-count-equivalent unit-counts 'oracle) 1))
        (add-goal-spec! 'oracle 'army-production 'train 1
                        466.0 'proactive-oracle-harass))
      (when (and plan-high-sustain-gnd? (not enemy-cap-air?) (> (bldg-count-equivalent ready-bldg-counts 'cybernetics-core) 0)) ; physics: CyberCore prereq
        (when (= (bldg-count-equivalent total-bldg-counts 'robotics-facility) 0) ; physics: singleton first Robo check
          (add-goal-spec! 'robotics-facility 'tech-infrastructure 'build 1 522.0 'anti-sustain-ground)) ; governor-param: Robo unlock vs sustain ground
        (when (> (bldg-count-equivalent ready-bldg-counts 'robotics-facility) 0) ; physics: ready Robotics Facility check
          (add-goal-spec! 'immortal 'army-production 'train 6 520.0 'anti-sustain-ground) ; pro-data: 6 Immortals ranged DPS vs Queens/Roaches
          (when (= (bldg-count-equivalent total-bldg-counts 'robotics-bay) 0) ; physics: singleton Robotics Bay check
            (add-goal-spec! 'robotics-bay 'tech-infrastructure 'build 1 528.0 'anti-sustain-ground))) ; governor-param: RoboBay unlock for 9t Colossi
        (when (> (bldg-count-equivalent ready-bldg-counts 'robotics-bay) 0) ; physics: ready Robotics Bay check
          (add-goal-spec! 'colossus 'army-production 'train 4 534.0 'anti-sustain-ground) ; physics: 4 Colossi 9t splash > 5t Queens
          (when (>= (unit-count-equivalent unit-counts 'colossus) 1) ; physics: >=1 Colossus on field for range upgrade
            (add-goal-spec! 'extended-thermal-lance 'tech-infrastructure 'research 1 536.0 'anti-sustain-ground))) ; physics: +2t range -> 9t Colossus splash
        (when (= (bldg-count-equivalent total-bldg-counts 'twilight-council) 0) ; physics: singleton Twilight Council check
          (add-goal-spec! 'twilight-council 'tech-infrastructure 'build 1 518.0 'anti-sustain-ground)) ; governor-param: Twilight unlock for Templar Archive
        (when (and (> (bldg-count-equivalent ready-bldg-counts 'twilight-council) 0) ; physics: ready Twilight Council check
                   (= (bldg-count-equivalent total-bldg-counts 'templar-archive) 0)) ; physics: singleton Templar Archive check
          (add-goal-spec! 'templar-archive 'tech-infrastructure 'build 1 524.0 'anti-sustain-ground)) ; governor-param: Templar Archive Feedback+Archon unlock
        (when (> (bldg-count-equivalent ready-bldg-counts 'templar-archive) 0) ; physics: ready Templar Archive check
          (add-goal-spec! 'high-templar 'army-production 'train 6 526.0 'anti-sustain-ground) ; physics: Feedback strips Transfuse energy
          (when (>= (unit-count-equivalent unit-counts 'high-templar) 2) ; physics: 2 High Templar morph into 1 Archon
            (add-goal-spec! 'archon 'army-production 'morph 4 530.0 'anti-sustain-ground)))) ; physics: Archon 35 biological splash
      (when enemy-cap-air?
        (define pure-tempest-kiter? (enemy-pure-outranging-kiter-air? enemy-u-counts 1)) ; physics: pure Tempest kiter air check
        (define pure-tempest3-plan? (enemy-pure-outranging-kiter-air? enemy-u-counts 3)) ; pro-data: >=3 pure Tempests shred Void Rays
        (add-goal-spec! 'stalker 'army-production 'train (if pure-tempest-kiter? 16 12) 494.0 'anti-capital-air) ; pro-data: Blink Stalker target vs cap air
        (when (and pure-tempest-kiter?
                   (> (bldg-count-equivalent total-bldg-counts 'stargate) 0) ; physics: Stargate #1 started before Twilight Council
                   (= (bldg-count-equivalent total-bldg-counts 'twilight-council) 0)) ; physics: unstarted Twilight Council
          (add-goal-spec! 'twilight-council 'tech-infrastructure 'build 1 502.0 'anti-capital-air)) ; governor-param: Blink prereq vs pure Tempests
        (add-goal-spec! 'stargate 'tech-infrastructure 'build (if (>= active-bases 2) 2 1) 495.0 'anti-capital-air) ; pro-data: 1-2 Stargate anti-cap-air scaling
        (when (> (bldg-count-equivalent ready-bldg-counts 'stargate) 0) ; physics: ready Stargate check
          (unless pure-tempest3-plan?
            (add-goal-spec! 'void-ray 'army-production 'train 8 495.0 'anti-capital-air)) ; pro-data: 8 Void Rays vs non-Tempest capital air
          (when (or (not pure-tempest-kiter?)
                    (and (>= active-bases 3) (>= (unit-count-equivalent unit-counts 'stalker) 12))) ; pro-data: 3b + 12 Stalkers before FleetBeacon vs pure Tempests
            (add-goal-spec! 'fleet-beacon 'tech-infrastructure 'build 1 496.0 'anti-capital-air))) ; governor-param: Fleet Beacon unlock
        (when (> (bldg-count-equivalent ready-bldg-counts 'fleet-beacon) 0) ; physics: ready Fleet Beacon check
          (add-goal-spec! 'tempest 'army-production 'train 10 498.0 'anti-capital-air))) ; pro-data: 10 Tempests counter-fleet target
      (define plan-has-protoss-mid-tech?
        (or (> (bldg-count-equivalent total-bldg-counts 'robotics-facility) 0)
            (> (bldg-count-equivalent total-bldg-counts 'twilight-council) 0)
            (> (bldg-count-equivalent total-bldg-counts 'stargate) 0)))
      (define protoss-3rd-army-ok?
        (or (>= army-supply 14)
            (and plan-has-protoss-mid-tech? (>= workers 40) (>= army-supply 10)))) ; pro-data: matchup worker/supply milestone
      (when (and (= active-bases 2)
                 (= plan-total-townhalls 2)
                 (not under-attack?)
                 (not under-early-rush-crisis?)
                 (<= enemy-threat-supply (* 1.35 (max 10 army-supply)))
                 (or plan-has-protoss-mid-tech? (>= minerals 600)) ; physics: resource bank plan threshold
                 protoss-3rd-army-ok?
                 (or (>= workers 38) ; pro-data: matchup worker/supply milestone
                     (and (>= frame (SC2-SECONDS->FRAMES 240.0)) (>= workers 34) (or (>= minerals 250) (>= army-supply 14)))))
        (add-goal-spec! 'nexus 'economy-expansion 'expand 3
                        (if (or (>= workers 40) (>= minerals 240)) 495.0 484.0) ; pro-data: matchup economy/bank plan threshold
                        'protoss-3rd-nexus-scaling))
      (when (protoss-4th-nexus-due? race active-bases workers army-supply minerals enemy-cap-air?
                                    #:has-tech? plan-has-protoss-mid-tech?)
        (add-goal-spec! 'nexus 'economy-expansion 'expand 4
                        (if peaceful? 472.0 432.0)
                        'protoss-4th-nexus-scaling))
      ;; 3-base Warp Prism Gravitic Drive speed research when Robotics Bay + Prism are active
      (when (and (>= active-bases 3)
                 (> (bldg-count-equivalent ready-bldg-counts 'robotics-bay) 0)
                 (>= (+ (unit-count-equivalent unit-counts 'warp-prism)
                        (unit-count-equivalent unit-counts 'warp-prism-phasing))
                     1)
                 (not crisis-defer?)
                 (not (sc2-tech-already-satisfied? 'gravitic-drive total-bldg-counts researched-upgrades pending-upgrades 1)))
        (add-goal-spec! 'gravitic-drive 'tech-infrastructure 'research 1 482.0 'protoss-3base-prism-speed)))

    (when eff-req-aa?
      (case race
        [(Zerg)
         ;; W3-P0-3c: Survival counter-tech priority for Lair whenever Zerg faces enemy air at Hatchery tech
         (when (and (= (bldg-count-equivalent total-bldg-counts 'lair) 0)
                    (= (bldg-count-equivalent total-bldg-counts 'hive) 0))
           (add-goal-spec! 'lair 'survival-supply 'morph 1 920.0 'anti-air-lair-survival)
           (when (and (< gas 100) ; physics: resource bank plan threshold
                      (= (bldg-count-equivalent total-bldg-counts 'extractor) 0))
             (add-goal-spec! 'extractor 'survival-supply 'build 1 496.0 'anti-air-lair-survival)))
         (add-goal-spec! 'queen 'survival-supply 'train (desired-zerg-queen-count active-bases #t) 495.0 'anti-air-response)
         (add-goal-spec! 'hydralisk 'army-production 'train 4 490.0 'anti-air-response)]
        [(Terran)
         (add-goal-spec! 'marine 'army-production 'train 6 495.0 'anti-air-response)
         (define aa-enemy-air-combat-cnt
           (for/sum ([u (in-list '(mutalisk corruptor brood-lord broodlord viper
                                   phoenix oracle void-ray voidray carrier tempest mothership
                                   banshee liberator liberator-ag viking viking-fighter battlecruiser))])
             (unit-count-equivalent enemy-u-counts u)))
         (define aa-enemy-air-tech?
           (or (> (bldg-count-equivalent enemy-b-counts 'stargate) 0)
               (> (bldg-count-equivalent enemy-b-counts 'fleet-beacon) 0)
               (> (bldg-count-equivalent enemy-b-counts 'spire) 0)
               (> (bldg-count-equivalent enemy-b-counts 'greater-spire) 0)
               (> (bldg-count-equivalent enemy-b-counts 'starport) 0)
               (> (bldg-count-equivalent enemy-b-counts 'starport-techlab) 0)
               (> (bldg-count-equivalent enemy-b-counts 'fusion-core) 0)
               (> (bldg-count-equivalent enemy-b-counts 'robotics-bay) 0)
               (> (unit-count-equivalent enemy-u-counts 'colossus) 0)))
         (when (or (>= aa-enemy-air-combat-cnt 1)
                   (eq? enemy-race 'Terran)
                   aa-enemy-air-tech?
                   enemy-cap-air?
                   opp-cap-air-override?
                   (and (= (hash-count enemy-u-counts) 0)
                        (= (hash-count enemy-b-counts) 0)))
           (add-goal-spec! 'viking-fighter 'army-production 'train 2 490.0 'anti-air-response))]
        [(Protoss)
         (add-goal-spec! 'stalker 'army-production 'train 6 495.0 'anti-air-response)
         (add-goal-spec! 'blink 'tech-infrastructure 'research 1 492.0 'anti-air-response)
         (add-goal-spec! 'stargate 'tech-infrastructure 'build 1 488.0 'anti-air-response)
         (define enemy-banshee-or-air-terran?
           (and (eq? enemy-race 'Terran)
                (or eff-req-det?
                    (>= (unit-count-equivalent enemy-u-counts 'banshee) 1)
                    (>= (unit-count-equivalent enemy-u-counts 'liberator) 2))))
         (unless (or enemy-cap-air?
                     (and (eq? enemy-race 'Terran) (not enemy-banshee-or-air-terran?))
                     (not (sg-unit-allowed? 'phoenix)))
           (add-goal-spec! 'phoenix 'army-production 'train 10 491.0 'anti-air-response))]))

    (when eff-req-det?
      (case race
        [(Zerg)
         (add-goal-spec! 'spore-crawler 'intel-recon 'build (min (max 1 active-bases) (max 1 desired-spores)) 495.0 'detection-response)
         (when has-lair-or-hive-ready?
           (add-goal-spec! 'overseer 'intel-recon 'morph (min 2 (max 1 desired-overseers)) 492.0 'detection-response))]
        [(Terran)
         (when (= (bldg-count-equivalent total-bldg-counts 'engineering-bay) 0)
           (add-goal-spec! 'engineering-bay 'intel-recon 'build 1 498.0 'detection-response))
         (add-goal-spec! 'missile-turret 'intel-recon 'build (min 3 (max 1 active-bases)) 495.0 'detection-response)
         (when (and (> (bldg-count-equivalent ready-bldg-counts 'starport) 0)
                    (> (bldg-count-equivalent ready-bldg-counts 'starport-techlab) 0)
                    (= (unit-count-equivalent unit-counts 'raven) 0))
           (add-goal-spec! 'raven 'intel-recon 'train 1 496.0 'detection-response))]
        [(Protoss)
         (add-goal-spec! 'observer 'intel-recon 'train 1 495.0 'detection-response)
         (when (and (< (bldg-count-equivalent total-bldg-counts 'photon-cannon) (min 3 (max 1 active-bases)))
                    (or (> (bldg-count-equivalent ready-bldg-counts 'forge) 0)
                        (and (= (unit-count-equivalent unit-counts 'observer) 0)
                             (= (bldg-count-equivalent total-bldg-counts 'robotics-facility) 0))))
           (add-goal-spec! 'photon-cannon 'intel-recon 'build (min 3 (max 1 active-bases)) 490.0 'detection-response))]))

    (values desired-rax-tl desired-ghosts desired-libs))

  (define (emit-track6-endgame-and-postbo-goals! desired-queens desired-rax-tl desired-ghosts desired-libs)
    ;; Track 6: Cross-Race T3 Endgame Tech & Capital Army Progression (3+ bases & >=50 workers or >=90 supply)
    (define zerg-pit-spire-army-ok?
      (and (>= active-bases 3) (>= army-supply 28)))
    (define corruptor-cap
      (zerg-enemy-capital-air-corruptor-cap enemy-u-counts eff-req-aa? enemy-race))
    ;; Loop 64B Lane A (`#1811`/`#1812`): Gate PvZ Templar Archive on COMPLETED 3 bases + >= 32 army
    ;; so 2-base Protoss never dumps gas/minerals into TA before 3rd base + Robo stabilize!
    (define pvz-early-ta-window?
      (and (eq? race 'Protoss)
           (eq? enemy-race 'Zerg)
           (not crisis-defer?)
           (>= active-bases 3)
           (>= army-supply 32)
           (or peaceful? (>= army-supply (+ enemy-threat-supply 4)))))
    (define t3-endgame-window?
      (and (>= active-bases 3)
           (or (>= workers 50) (>= effective-phase-supply 90)) ; pro-data: matchup worker/supply milestone
           (or peaceful? (>= army-supply (+ enemy-threat-supply 4)))))
    (when pvz-early-ta-window?
      (add-goal-spec! 'twilight-council 'tech-infrastructure 'build 1 474.0 't3-endgame-tech)
      (when (> (bldg-count-equivalent ready-bldg-counts 'twilight-council) 0)
        (add-goal-spec! 'templar-archive 'tech-infrastructure 'build 1 484.0 't3-endgame-tech))
      (when (> (bldg-count-equivalent ready-bldg-counts 'templar-archive) 0)
        (add-goal-spec! 'psi-storm 'tech-infrastructure 'research 1 494.0 't3-endgame-tech)
        (add-goal-spec! 'high-templar 'army-production 'train 4 488.0 't3-endgame-army)
        (when (>= (unit-count-equivalent unit-counts 'high-templar) 2)
          (add-goal-spec! 'archon 'army-production 'morph (if (>= supply-used 140) 3 2) 490.0 't3-endgame-army)))) ; pro-data: matchup worker/supply milestone
    (when t3-endgame-window?
      ;; Loop 75 A1: Cash-near ready-prereq +2/+3 & Armor/Carapace utility boost strictly inside
      ;; `t3-endgame-window?` (>=3 bases, peaceful/ahead, >=150M/150G -> zero early 2-base greed!).
      (define cash-near-upg? (and (>= minerals 150) (>= gas 150))) ; physics: resource bank plan threshold
      (define (upg-t6-util base-u ready-prereq? boosted-u)
        (if (and cash-near-upg? ready-prereq?) boosted-u base-u))
      (case race
        [(Zerg)
         ;; Loop 64 A3 (Graphs 13-14): Lower Infestation Pit gate (60 -> 44 army or 56w @ 8:00),
         ;; prioritize Carapace/Glial/+2/+2, and unlock Hive Adrenal/Chitinous/+3/+3/Ultra/Viper/BL!
         (when (or (and (>= active-bases 3)
                        (or (>= army-supply 44)
                            (and (>= workers 56) (>= frame (SC2-SECONDS->FRAMES 480.0)))))
                   eff-req-aa?
                   eff-req-det?)
           (add-goal-spec! 'infestation-pit 'tech-infrastructure 'build 1 474.0 't3-endgame-tech))
         (when (and (> (bldg-count-equivalent ready-bldg-counts 'evolution-chamber) 0)
                    (or (not zerg-t3-on?) (> (bldg-count-equivalent total-bldg-counts 'evolution-chamber) 0)))
           (add-goal-spec! 'zerg-ground-armor-1 'tech-infrastructure 'research 1
                           (upg-t6-util 472.0 #t 522.0) 't3-endgame-tech)
           (when has-lair-or-hive-ready?
             (add-goal-spec! 'zerg-missile-weapons-2 'tech-infrastructure 'research 1
                             (upg-t6-util 468.0 (has-upgrade-sym? 'zerg-missile-weapons-1 all-upgs) 526.0) 't3-endgame-tech)
             (add-goal-spec! 'zerg-ground-armor-2 'tech-infrastructure 'research 1
                             (upg-t6-util 468.0 (has-upgrade-sym? 'zerg-ground-armor-1 all-upgs) 520.0) 't3-endgame-tech)))
         (when (and has-lair-or-hive-ready?
                    (> (bldg-count-equivalent ready-bldg-counts 'roach-warren) 0)
                    (>= (unit-count-equivalent unit-counts 'roach) 4))
           (add-goal-spec! 'glial-reconstitution 'tech-infrastructure 'research 1 476.0 't3-endgame-tech))
         (add-goal-spec! 'hive 'tech-infrastructure 'morph 1 476.0 't3-endgame-tech)
         (when (> (bldg-count-equivalent ready-bldg-counts 'hive) 0)
           (when (> (bldg-count-equivalent ready-bldg-counts 'spawning-pool) 0)
             (add-goal-spec! 'zergling-attackspeed 'tech-infrastructure 'research 1 486.0 't3-endgame-tech))
           (when (> (bldg-count-equivalent ready-bldg-counts 'ultralisk-cavern) 0)
             (add-goal-spec! 'chitinous-plating 'tech-infrastructure 'research 1 480.0 't3-endgame-tech)
             (add-goal-spec! 'ultralisk 'army-production 'train 4 495.0 't3-endgame-army))
           (when (and (> (bldg-count-equivalent ready-bldg-counts 'greater-spire) 0)
                      (> (unit-count-equivalent unit-counts 'corruptor) 0))
             (add-goal-spec! 'brood-lord 'army-production 'morph 4 494.0 't3-endgame-army))
           (add-goal-spec! 'viper 'army-production 'train (if (>= supply-used 130) 2 1) (if zerg-t3-on? 493.0 474.0) 't3-endgame-army) ; pro-data: matchup worker/supply milestone
           (add-goal-spec! 'ultralisk-cavern 'tech-infrastructure 'build 1 472.0 't3-endgame-tech)
           (when (or (not zerg-t3-on?) (> (bldg-count-equivalent total-bldg-counts 'evolution-chamber) 0))
             (define zerg-evo-ready-t6? (> (bldg-count-equivalent ready-bldg-counts 'evolution-chamber) 0))
             (add-goal-spec! 'zerg-missile-weapons-3 'tech-infrastructure 'research 1
                             (upg-t6-util 468.0 (and zerg-evo-ready-t6? (has-upgrade-sym? 'zerg-missile-weapons-2 all-upgs)) 524.0) 't3-endgame-tech)
             (add-goal-spec! 'zerg-ground-armor-3 'tech-infrastructure 'research 1
                             (upg-t6-util 468.0 (and zerg-evo-ready-t6? (has-upgrade-sym? 'zerg-ground-armor-2 all-upgs)) 518.0) 't3-endgame-tech)))
         (when (> (bldg-count-equivalent ready-bldg-counts 'infestation-pit) 0)
           (add-goal-spec! 'infestor 'army-production 'train (if (>= supply-used 140) 2 1) (if zerg-t3-on? 488.0 448.0) 't3-endgame-army)) ; pro-data: matchup worker/supply milestone
         (when (or (and zerg-pit-spire-army-ok? (or (>= workers 56) (>= effective-phase-supply 110))) ; pro-data: matchup worker/supply milestone
                   eff-req-aa?
                   enemy-cap-air?)
           (when (= (+ (bldg-count-equivalent total-bldg-counts 'spire)
                       (bldg-count-equivalent total-bldg-counts 'greater-spire))
                    0)
             (add-goal-spec! 'spire 'tech-infrastructure 'build 1 464.0 't3-endgame-tech))
           (when (and (> (bldg-count-equivalent ready-bldg-counts 'spire) 0)
                      (> corruptor-cap 0))
             (add-goal-spec! 'corruptor 'army-production 'train corruptor-cap 454.0 't3-endgame-army)
             (when (> (bldg-count-equivalent ready-bldg-counts 'hive) 0)
               (add-goal-spec! 'greater-spire 'tech-infrastructure 'morph 1 468.0 't3-endgame-tech))))]
        [(Terran)
         ;; Loop 64 A3 (Graphs 13-14 & 18): Add Terran +3/+3, TvP Ghost + Personal Cloaking,
         ;; 3-base Thor @ 470.0, AND cap Track 6 Medivacs proportionally (`<= floor(bio_sup / 5)`, max 6)!
         (define terran-bio-sup-t6
           (+ (unit-count-equivalent unit-counts 'marine)
              (* 2 (unit-count-equivalent unit-counts 'marauder))
              (* 2 (unit-count-equivalent unit-counts 'ghost))
              (unit-count-equivalent unit-counts 'reaper)))
         (define t6-medivac-cap
           (let ([raw (min 6 (max (if (>= terran-bio-sup-t6 6) 1 0)
                                  (quotient terran-bio-sup-t6 5)))])
             (if (< terran-bio-sup-t6 14) (min 2 raw) raw)))
         (add-goal-spec! 'armory 'tech-infrastructure 'build 1
                         (if (and (>= frame (SC2-SECONDS->FRAMES 450.0))
                                  (has-upgrade-sym? 'terran-infantry-weapons-1 all-upgs)
                                  (>= minerals 150) ; physics: resource bank plan threshold
                                  (>= gas 100)) ; physics: resource bank plan threshold
                             516.0
                             468.0)
                         't3-endgame-tech)
         (when (and (not (eq? enemy-race 'Zerg))
                    (or (>= active-bases 3) (>= frame (SC2-SECONDS->FRAMES 420.0))))
           (add-goal-spec! 'ghost-academy 'tech-infrastructure 'build 1 (if (eq? enemy-race 'Protoss) 468.0 462.0) 't3-endgame-tech))
         (when (> (bldg-count-equivalent ready-bldg-counts 'ghost-academy) 0)
           (when (or (eq? enemy-race 'Protoss) (> desired-ghosts 0))
             (add-goal-spec! 'ghost 'army-production 'train (if (eq? enemy-race 'Protoss) (max 6 desired-ghosts) desired-ghosts) 472.0 't3-endgame-army))
           (add-goal-spec! 'personal-cloaking 'tech-infrastructure 'research 1 460.0 't3-endgame-tech))
         (add-goal-spec! 'starport 'tech-infrastructure 'build 1 466.0 't3-endgame-tech)
         (when (> (bldg-count-equivalent ready-bldg-counts 'starport) 0)
           (when (> t6-medivac-cap 0)
             (add-goal-spec! 'medivac 'army-production 'train t6-medivac-cap 466.0 't3-endgame-army))
           (add-goal-spec! 'liberator 'army-production 'train desired-libs 464.0 't3-endgame-army)
           (define bo-needs-starport-reactor?
             (ormap (lambda (g)
                      (and (pro-bo-goal? g)
                           (eq? (normalize-brain-sym (pro-bo-goal-target-sym g)) 'starport-reactor)
                           (< (bldg-count-equivalent total-bldg-counts 'starport-reactor)
                              (max 1 (pro-bo-goal-target-count g)))))
                    steps-so-far))
           (unless bo-needs-starport-reactor?
             (add-goal-spec! 'starport-techlab 'tech-infrastructure 'addon 1 462.0 't3-endgame-tech))
           (add-goal-spec! 'fusion-core 'tech-infrastructure 'build 1 464.0 't3-endgame-tech))
         (when (> (bldg-count-equivalent ready-bldg-counts 'armory) 0)
           (define terran-ebay-ready-t6? (> (bldg-count-equivalent ready-bldg-counts 'engineering-bay) 0))
           (add-goal-spec! 'thor 'army-production 'train (max desired-thors (if (>= active-bases 4) 4 2))
                           (if (>= active-bases 3) 470.0 462.0) 't3-endgame-army)
           (add-goal-spec! 'terran-infantry-weapons-2 'tech-infrastructure 'research 1
                           (upg-t6-util 466.0 (and terran-ebay-ready-t6? (has-upgrade-sym? 'terran-infantry-weapons-1 all-upgs)) 526.0)
                           't3-endgame-tech)
           (add-goal-spec! 'terran-infantry-armor-2 'tech-infrastructure 'research 1
                           (upg-t6-util 464.0 (and terran-ebay-ready-t6? (has-upgrade-sym? 'terran-infantry-armor-1 all-upgs)) 522.0)
                           't3-endgame-tech)
           (add-goal-spec! 'terran-infantry-weapons-3 'tech-infrastructure 'research 1
                           (upg-t6-util 464.0 (and terran-ebay-ready-t6? (has-upgrade-sym? 'terran-infantry-weapons-2 all-upgs)) 524.0)
                           't3-endgame-tech)
           (add-goal-spec! 'terran-infantry-armor-3 'tech-infrastructure 'research 1
                           (upg-t6-util 462.0 (and terran-ebay-ready-t6? (has-upgrade-sym? 'terran-infantry-armor-2 all-upgs)) 518.0)
                           't3-endgame-tech))
         (when (> (bldg-count-equivalent ready-bldg-counts 'fusion-core) 0)
           (add-goal-spec! 'advanced-ballistics 'tech-infrastructure 'research 1 458.0 't3-endgame-tech)
           (when (>= active-bases 4)
             (add-goal-spec! 'weapon-refit 'tech-infrastructure 'research 1 456.0 't3-endgame-tech)
             (add-goal-spec! 'battlecruiser 'army-production 'train (if (>= supply-used 150) 5 3) 468.0 't3-endgame-army)))] ; pro-data: matchup worker/supply milestone
        [else ;; Protoss
         ;; Loop 64 A3 (Graphs 13-14 & 18): Forge +1 Weapons strictly ahead of +1 Armor (+2/+3 chain),
         ;; boosted Templar Archive / Psi Storm / HT / Archon T3 progression!
         (when (> (bldg-count-equivalent ready-bldg-counts 'forge) 0)
           (define protoss-twilight-ready-t6? (> (bldg-count-equivalent ready-bldg-counts 'twilight-council) 0))
           (add-goal-spec! 'protoss-ground-weapons-1 'tech-infrastructure 'research 1 478.0 't3-endgame-tech)
           (add-goal-spec! 'protoss-ground-weapons-2 'tech-infrastructure 'research 1
                           (upg-t6-util 474.0 (and protoss-twilight-ready-t6? (has-upgrade-sym? 'protoss-ground-weapons-1 all-upgs)) 526.0)
                           't3-endgame-tech)
           (when (or (has-upgrade-sym? 'protoss-ground-weapons-1 all-upgs)
                     (>= (bldg-count-equivalent ready-bldg-counts 'forge) 2))
             (add-goal-spec! 'protoss-ground-armor-1 'tech-infrastructure 'research 1
                             (upg-t6-util 470.0 #t 520.0) 't3-endgame-tech))
           (add-goal-spec! 'protoss-ground-weapons-3 'tech-infrastructure 'research 1
                           (upg-t6-util 468.0 (and protoss-twilight-ready-t6? (has-upgrade-sym? 'protoss-ground-weapons-2 all-upgs)) 524.0)
                           't3-endgame-tech)
           (add-goal-spec! 'protoss-ground-armor-2 'tech-infrastructure 'research 1
                           (upg-t6-util 466.0 (and protoss-twilight-ready-t6? (has-upgrade-sym? 'protoss-ground-armor-1 all-upgs)) 518.0)
                           't3-endgame-tech))
         (add-goal-spec! 'robotics-facility 'tech-infrastructure 'build
                         (if (and (>= active-bases 3)
                                  (or (>= frame (SC2-SECONDS->FRAMES 450.0))
                                      (and (> (bldg-count-equivalent total-bldg-counts 'robotics-bay) 0)
                                           (>= (bldg-count-equivalent total-bldg-counts 'gateway) 7))))
                             2
                             1)
                         468.0 't3-endgame-tech)
         (add-goal-spec! 'robotics-bay 'tech-infrastructure 'build 1
                         (if (and (>= active-bases 2)
                                  (memq enemy-race '(Terran Zerg))
                                  (> (bldg-count-equivalent ready-bldg-counts 'robotics-facility) 0)
                                  (or (>= army-supply 14) (>= minerals 400))) ; physics: resource bank plan threshold
                             520.0
                             468.0)
                         't3-endgame-tech)
         (add-goal-spec! 'twilight-council 'tech-infrastructure 'build 1 468.0 't3-endgame-tech)
         (add-goal-spec! 'templar-archive 'tech-infrastructure 'build 1 484.0 't3-endgame-tech)
         (define t6-enemy-vikings
           (+ (unit-count-equivalent enemy-u-counts 'viking-fighter)
              (unit-count-equivalent enemy-u-counts 'viking)))
         (define t6-colossus-cap
           (if (>= t6-enemy-vikings 5)
               1
               (if (>= supply-used 140) 4 3))) ; pro-data: matchup worker/supply milestone
         (define t6-disruptor-cap
           (cond
             [(eq? enemy-race 'Protoss) (if (>= active-bases 4) 4 3)]
             [(>= t6-enemy-vikings 5) 3]
             [(>= supply-used 135) 2] ; pro-data: matchup worker/supply milestone
             [else 1]))
         (when (> (bldg-count-equivalent ready-bldg-counts 'robotics-bay) 0)
           (when (>= (unit-count-equivalent unit-counts 'colossus) 1)
             (add-goal-spec! 'extended-thermal-lance 'tech-infrastructure 'research 1 528.0 't3-endgame-tech))
           (when (< (unit-count-equivalent unit-counts 'colossus) t6-colossus-cap)
             (add-goal-spec! 'colossus 'army-production 'train t6-colossus-cap
                             (if (< (unit-count-equivalent unit-counts 'colossus) (min 2 t6-colossus-cap)) 525.0 468.0)
                             't3-endgame-army))
           (add-goal-spec! 'disruptor 'army-production 'train t6-disruptor-cap
                           (if (or (eq? enemy-race 'Protoss) (>= t6-enemy-vikings 5)) 488.0 456.0)
                           't3-endgame-army))
         (when (> (bldg-count-equivalent ready-bldg-counts 'templar-archive) 0)
           (add-goal-spec! 'psi-storm 'tech-infrastructure 'research 1 494.0 't3-endgame-tech)
           (add-goal-spec! 'high-templar 'army-production 'train 4 488.0 't3-endgame-army)
           (when (>= (unit-count-equivalent unit-counts 'high-templar) 2)
             (add-goal-spec! 'archon 'army-production 'morph (if (>= supply-used 140) 3 2) 490.0 't3-endgame-army))) ; pro-data: matchup worker/supply milestone
         (when (and (or enemy-cap-air? (>= active-bases 4) (>= workers 60) (>= effective-phase-supply 120)) ; pro-data: matchup worker/supply milestone
                    (or enemy-cap-air?
                        (not (and (<= active-bases 2)
                                  (not eff-req-aa?)
                                  (not eff-req-det?)
                                  (> (bldg-count-equivalent total-bldg-counts 'robotics-facility) 0)
                                  (> (bldg-count-equivalent total-bldg-counts 'twilight-council) 0)))))
           (add-goal-spec! 'stargate 'tech-infrastructure 'build 1 460.0 't3-endgame-tech)
           (add-goal-spec! 'fleet-beacon 'tech-infrastructure 'build 1 464.0 't3-endgame-tech)
           (when (> (bldg-count-equivalent ready-bldg-counts 'fleet-beacon) 0)
             (add-goal-spec! 'tempest 'army-production 'train (if (>= active-bases 4) 3 2) 464.0 't3-endgame-army)
             (when (>= active-bases 4)
               (when (< (unit-count-equivalent unit-counts 'mothership) 1)
                 (add-goal-spec! 'mothership 'army-production 'train 1 476.0 't3-endgame-army))
               (add-goal-spec! 'carrier 'army-production 'train (if (>= supply-used 150) 5 3) 468.0 't3-endgame-army))))])) ; pro-data: matchup worker/supply milestone

    (when (and (or (>= army-supply 14) (>= minerals 400)) ; physics: resource bank plan threshold
               (or (>= plan-total-townhalls 3)
                   (>= (bldg-count-equivalent total-bldg-counts 'robotics-facility) 2)
                   (>= frame (SC2-SECONDS->FRAMES 360.0))
                   (let ([bio-cnt (+ (unit-count-equivalent enemy-u-counts 'marine)
                                     (unit-count-equivalent enemy-u-counts 'marauder))])
                     (or (>= bio-cnt 16)
                         (and (>= bio-cnt 12)
                              (>= (unit-count-equivalent enemy-u-counts 'medivac) 2)))))
               (pvt-immortal-robo-bay-due? race enemy-race effective-phase-supply
                                           ready-bldg-counts total-bldg-counts unit-counts))
      (add-goal-spec! 'robotics-bay 'tech-infrastructure 'build 1 565.0 'pvt-immortal-robo-bay))

    ;; Track 6B: Closed-Loop 4-Pillar Post-BO & Mirror-Brain Strategic Goals Integration
    (define sg-attrs (hash-ref post-bo-goals 'enemy-comp-attrs (hasheq)))
    (define sg-enemy-sup (exact->inexact (hash-ref sg-attrs 'total-supply 0.0)))
    (define sg-mirror-pre (hash-ref post-bo-goals 'mirror-preemptive-unit #f))
    (define sg-counter-inject-active?
      (or post-bo-deviated?
          (> sg-enemy-sup 0.0)
          (>= active-bases 2)
          (>= workers 24) ; pro-data: matchup worker/supply milestone
          (and (symbol? sg-mirror-pre) (>= workers 16)))) ; pro-data: matchup worker/supply milestone

    ;; Pillar 1: Base depletion replacement, Mirror min bases, and >=1000M macro injection
    (define sg-expand-sym (case race [(Zerg) 'hatchery] [(Terran) 'command-center] [else 'nexus]))
    (when (and (> sg-desired-bases plan-total-townhalls)
               (depletion-or-mirror-expand-due?
                race active-bases workers ws-depleting-bases
                sg-mirror-min-bases under-attack? army-supply minerals))
      (add-goal-spec! sg-expand-sym 'economy-expansion 'expand sg-desired-bases
                      (if (> ws-depleting-bases 0) 476.0 468.0)
                      'post-bo-expansion))
    (when (and sg-high-bank-inject?
               (>= workers 20) ; pro-data: matchup worker/supply milestone
               (not under-attack?))
      (for ([st (in-list sg-macro-inject-structs)])
        (define nd (lookup-sc2-tech-node st))
        (when (and nd (eq? (sc2-tech-node-race nd) race))
          (define st-kind (sc2-tech-node-kind nd))
          (define cur-st (bldg-count-equivalent total-bldg-counts st))
          (define cap-st
            (case st
              [(hatchery nexus command-center) 6]
              [(gateway) 14]
              [(barracks) 8]
              [else 3]))
          (when (< cur-st cap-st)
            (add-goal-spec! st
                            (if (eq? st-kind 'expand) 'economy-expansion 'tech-infrastructure)
                            st-kind
                            (add1 cur-st)
                            (if (eq? st-kind 'expand) 470.0 462.0)
                            'high-bank-macro-inject)))))

    ;; Pillar 2: Dual upgrade bays (2 E-Bays/Forges/Evos on 3+ bases) + continuous +1/+2/+3 upgrade escalation
    (define eff-upg-bay-sym
      (or (and (symbol? sg-desired-upg-bay-sym) sg-desired-upg-bay-sym)
          (case race
            [(Terran) 'engineering-bay]
            [(Protoss) 'forge]
            [(Zerg) 'evolution-chamber]
            [else #f])))
    (define synth-scenario-weights
      (and (hash? raw-mirror-signals)
           (let ([sw (hash-ref raw-mirror-signals 'scenario-weights #f)])
             (and (pair? sw) sw))))
    (define synth-threat-covered?
      (if (and (hash? raw-mirror-signals)
               (boolean? (hash-ref raw-mirror-signals 'threat-covered? 'unset)))
          (hash-ref raw-mirror-signals 'threat-covered?)
          #t))
    (define eff-desired-upg-bays
      (max sg-desired-upg-bays
           (pro-desired-upgrade-bays race active-bases workers
                                     #:scenario-weights synth-scenario-weights
                                     #:threat-covered? synth-threat-covered?)))
    (when (and (or sg-upg-escalation? (>= active-bases 3))
               (not crisis-defer?)
               (symbol? eff-upg-bay-sym)
               (not (and zerg-t3-on? (zerg-t3-obsolete-unbuilt? eff-upg-bay-sym total-bldg-counts)))
               (< (bldg-count-equivalent total-bldg-counts eff-upg-bay-sym) eff-desired-upg-bays)
               (or (= (bldg-count-equivalent total-bldg-counts eff-upg-bay-sym) 0)
                   (not live-slots?)
                   (>= army-supply 12)
                   (>= active-bases 3)
                   (>= minerals 300))) ; physics: resource bank plan threshold
      (add-goal-spec! eff-upg-bay-sym 'tech-infrastructure 'build eff-desired-upg-bays
                      (if (= (bldg-count-equivalent total-bldg-counts eff-upg-bay-sym) 0) 463.0 459.0)
                      'post-bo-upgrade-escalation))
    (when (and sg-counter-inject-active? (not crisis-defer?))
      (let loop ([rest sg-rec-upgs] [emitted 0])
        (when (and (pair? rest) (< emitted 3))
          (define usym (car rest))
          (define und (lookup-sc2-tech-node usym))
          (cond
            [(and und
                  (eq? (sc2-tech-node-race und) race)
                  (upgrade-allowed-by-unit-and-order-gates?
                   race (normalize-brain-sym usym) frame workers
                   ready-bldg-counts total-bldg-counts unit-counts
                   researched-upgrades pending-upgrades)
                  (protoss-air-upgrade-gate-ok? usym total-bldg-counts unit-counts)
                  (not (and zerg-t3-on? (zerg-t3-obsolete-unbuilt? usym total-bldg-counts)))
                  (not (sc2-tech-already-satisfied? usym total-bldg-counts researched-upgrades pending-upgrades 1))
                  (or sg-upg-escalation?
                      (sc2-tech-prereqs-ready? usym ready-bldg-counts unit-counts)))
             (add-goal-spec! usym 'tech-infrastructure 'research 1
                             (min 492.0 (+ 458.0 (* 12.0 sg-upg-mult)))
                             'post-bo-upgrade-escalation)
             (loop (cdr rest) (add1 emitted))]
            [else (loop (cdr rest) emitted)]))))

    ;; Pillar 3: Attribute-counter & 9-matchup strategic unit/tech goals
    (when sg-counter-inject-active?
      (define (post-bo-unit-target-count sym)
        (case sym
          [(baneling) (min 18 (max 8 (unit-count-equivalent unit-counts 'zergling)))]
          [(lurker) 8]
          [(ravager)
           (max 6 ; pro-data: baseline post-BO Ravager target
                (zerg-anti-tank-ravager-target
                 (+ (unit-count-equivalent enemy-u-counts 'siege-tank)
                    (unit-count-equivalent enemy-u-counts 'siege-tank-sieged))))]
          [(archon) 4]
          [(brood-lord) 4]
          [(hellbat) 8]
          [(ghost) (max 4 desired-ghosts)]
          [(raven) 2]
          [(viking-fighter)
           (let ([ec-air (for/sum ([u (in-list '(mutalisk corruptor brood-lord broodlord viper
                                                 phoenix oracle void-ray voidray carrier tempest mothership
                                                 banshee liberator liberator-ag viking viking-fighter battlecruiser))])
                           (unit-count-equivalent enemy-u-counts u))]
                 [et-air (or (> (bldg-count-equivalent enemy-b-counts 'stargate) 0)
                             (> (bldg-count-equivalent enemy-b-counts 'fleet-beacon) 0)
                             (> (bldg-count-equivalent enemy-b-counts 'spire) 0)
                             (> (bldg-count-equivalent enemy-b-counts 'greater-spire) 0)
                             (> (bldg-count-equivalent enemy-b-counts 'starport) 0)
                             (> (bldg-count-equivalent enemy-b-counts 'starport-techlab) 0)
                             (> (bldg-count-equivalent enemy-b-counts 'fusion-core) 0)
                             (> (bldg-count-equivalent enemy-b-counts 'robotics-bay) 0)
                             (> (unit-count-equivalent enemy-u-counts 'colossus) 0))])
             (cond
               [enemy-cap-air? 18]
               [(eq? enemy-race 'Terran)
                (if (or (> ec-air 0)
                        (>= (unit-count-equivalent enemy-u-counts 'siege-tank) 1)
                        (>= (unit-count-equivalent enemy-u-counts 'siege-tank-sieged) 1)
                        (>= (bldg-count-equivalent enemy-b-counts 'factory) 1)
                        (>= (unit-count-equivalent enemy-u-counts 'viking-fighter) 1))
                    (min 20 (max 6 (+ (unit-count-equivalent enemy-u-counts 'viking-fighter) 2)))
                    4)]
               [(or (>= ec-air 1) opp-cap-air-override?
                    (> (bldg-count-equivalent enemy-b-counts 'robotics-bay) 0)
                    (> (unit-count-equivalent enemy-u-counts 'colossus) 0))
                6]
               [(or et-air
                    (and eff-req-aa? (= (hash-count enemy-u-counts) 0) (= (hash-count enemy-b-counts) 0)))
                4]
               [else 0]))]
          [(thor) (max 2 desired-thors)]
          [(liberator) (max 3 desired-libs)]
          [(immortal) 5]
          [(colossus)
           (if (>= (+ (unit-count-equivalent enemy-u-counts 'viking-fighter)
                      (unit-count-equivalent enemy-u-counts 'viking))
                   5)
               1
               3)]
          [(disruptor) (if (eq? enemy-race 'Protoss) 4 2)]
          [(mothership) (if (>= active-bases 4) 1 0)]
          [(high-templar) 4]
          [(void-ray) 6]
          [(tempest) 6]
          [(corruptor) (max 8 corruptor-cap)]
          [(hydralisk) 10]
          [(ultralisk) 4]
          [(viper)
           (if (>= (for/sum ([u (in-list '(siege-tank siege-tank-sieged liberator liberator-ag
                                           colossus disruptor lurker lurker-mp lurker-burrowed
                                           tempest carrier battlecruiser mothership brood-lord thor thor-ap))])
                     (unit-count-equivalent enemy-u-counts u))
                   4)
               4
               2)]
          [(marauder) 10]
          [(siege-tank) 6]
          [(zealot) 8]
          [(stalker) 10]
          [(marine) 12]
          [(queen) (max 4 desired-queens)]
          [(roach) 10]
          [(medivac) 4]
          [(spore-crawler) (max 1 desired-spores)]
          [(barracks-techlab) (max 1 desired-rax-tl)]
          [else 1]))
      (define defer-blind-late-tech-rec?
        (and live-slots?
             (<= sg-enemy-sup 0.0)
             (<= enemy-threat-supply 0)
             (< army-supply 18)
             (< active-bases 3)
             (not enemy-cap-air?)
             (not eff-req-det?)))
      (for ([kv (in-list (sort (hash->list sg-rec-units)
                               >
                               #:key cdr))])
        (define rsym (normalize-brain-sym (car kv)))
        (define bonus (exact->inexact (cdr kv)))
        (define node (lookup-sc2-tech-node rsym))
        (when (and node
                   (eq? (sc2-tech-node-race node) race)
                   (> bonus 0.0)
                   (not (and zerg-t3-on? (zerg-t3-obsolete-unbuilt? rsym total-bldg-counts)))
                   (sg-unit-allowed? rsym)
                   (not (and defer-blind-late-tech-rec?
                             (speculative-late-tech-unit-deferred? rsym ready-bldg-counts total-bldg-counts)))
                   (or post-bo-deviated?
                       (> sg-enemy-sup 0.0)
                       (>= active-bases 2)
                       (>= workers 24) ; pro-data: matchup worker/supply milestone
                       (and (eq? rsym sg-mirror-pre) (>= workers 16)) ; pro-data: matchup worker/supply milestone
                       (sc2-tech-prereqs-ready? rsym ready-bldg-counts unit-counts)))
          (define rkind (sc2-tech-node-kind node))
          (define rcat (sc2-tech-node-category node))
          (define raw-tgt (post-bo-unit-target-count rsym))
          (define tgt-cnt
            (if (and (memq rkind '(train morph)) (hash-has-key? sg-unit-caps rsym))
                (min raw-tgt (hash-ref sg-unit-caps rsym raw-tgt))
                raw-tgt))
          (when (>= tgt-cnt 1)
            (define track
              (cond
                [(eq? rkind 'expand) 'economy-expansion]
                [(eq? rcat 'intel-recon) 'intel-recon]
                [(memq rkind '(build research addon)) 'tech-infrastructure]
                [else 'army-production]))
            (define sg-w (min 494.0 (+ 455.0 (* 0.55 bonus))))
            (add-goal-spec! rsym track rkind tgt-cnt sg-w 'post-bo-strategic-goal)))))

    ;; Endgame Split-Map Scaling: 4th-7th+ base pre-expansion (incl. exact 83s/79s patch-halving lead),
    ;; dormant orthogonal T3 pre-unlock, ground->air +1/+2/+3 upgrade chaining, and >=1800M remax scaling.
    (define synth-min-half-deplete-sec
      (cond
        [(real? kw-min-half-deplete-sec) (exact->inexact kw-min-half-deplete-sec)]
        [(hash? raw-mirror-signals) (safe-sig-real raw-mirror-signals 'min-base-half-deplete-sec +inf.0)]
        [else +inf.0]))
    (define synth-expiring-bases
      (cond
        [(real? kw-expiring-bases) (max 0 (inexact->exact (floor (exact->inexact kw-expiring-bases))))]
        [(hash? raw-mirror-signals) (max 0 (inexact->exact (floor (safe-sig-real raw-mirror-signals 'expiring-base-count 0.0))))]
        [else 0]))
    (define synth-anti-counter-hint
      (or kw-anti-counter-hint
          (and (hash? raw-mirror-signals) (hash-ref raw-mirror-signals 'enemy-anti-counter-hint #f))))
    (define synth-th-lead-sec (race-townhall-half-deplete-lead-sec race))
    (define synth-half-deplete-due?
      (or (and (>= synth-min-half-deplete-sec 0.0)
               (<= synth-min-half-deplete-sec synth-th-lead-sec))
          (and (= synth-min-half-deplete-sec +inf.0)
               (>= synth-expiring-bases 1))))
    (when (and (= active-bases 2)
               (= plan-total-townhalls 2)
               synth-half-deplete-due?
               (not under-early-rush-crisis?)
               (not under-attack?))
      (add-goal-spec! (case race [(Zerg) 'hatchery] [(Terran) 'command-center] [else 'nexus])
                      'economy-expansion 'expand 3
                      SC2-ENDGAME-HALF-DEPLETE-EXPAND-PRIO
                      'endgame-depletion-pre-expand))
    (when (and (>= active-bases 3)
               (or (>= minerals SC2-ENDGAME-PRE-EXPAND-MINERALS)
                   (>= supply-used SC2-ENDGAME-TRIM-MIN-SUPPLY)
                   synth-half-deplete-due?
                   (and (memq synth-anti-counter-hint '(orthogonal-ground-t3 orthogonal-air-t3))
                        (>= supply-used SC2-ENDGAME-ORTHO-HINT-MIN-SUPPLY))
                   (>= (if (exact-integer? ws-depleting-bases) ws-depleting-bases 0) 1))) ; pro-data: endgame pre-expand & remax scaling
      (define split-plan
        (plan-endgame-split-map-goals
         race
         #:active-bases active-bases
         #:total-bases plan-total-townhalls
         #:depleting-bases (if (exact-integer? ws-depleting-bases) ws-depleting-bases 0)
         #:min-base-half-deplete-sec synth-min-half-deplete-sec
         #:expiring-base-count synth-expiring-bases
         #:minerals minerals
         #:gas gas
         #:supply-used supply-used
         #:workers workers
         #:ready-bldg-counts ready-bldg-counts
         #:total-bldg-counts total-bldg-counts
         #:researched-upgrades researched-upgrades
         #:pending-upgrades pending-upgrades
         #:enemy-anti-counter-hint synth-anti-counter-hint
         #:under-rush-crisis? (or under-early-rush-crisis? under-attack?)))
      (for ([eg (in-list (endgame-split-map-plan-goal-specs split-plan))])
        (add-goal-spec! (endgame-goal-spec-id eg)
                        (endgame-goal-spec-track eg)
                        (endgame-goal-spec-kind eg)
                        (endgame-goal-spec-target-count eg)
                        (endgame-goal-spec-priority eg)
                        (endgame-goal-spec-reason eg))))
    ;; Orthogonal Tier-3 Counter-Remax Unit Surge (< 165 supply with ready orthogonal T3 structure)
    (when (and (memq synth-anti-counter-hint '(orthogonal-ground-t3 orthogonal-air-t3))
               (< supply-used SC2-REMAX-ORTHO-SWITCH-MAX-SUPPLY)
               (not under-early-rush-crisis?))
      (case race
        [(Zerg)
         (when (eq? synth-anti-counter-hint 'orthogonal-ground-t3)
           (when (> (bldg-count-equivalent ready-bldg-counts 'ultralisk-cavern) 0)
             (add-goal-spec! 'ultralisk 'army-production 'train 6 518.0 'orthogonal-t3-remax))
           (when (> (bldg-count-equivalent ready-bldg-counts 'lurker-den) 0)
             (when (< (unit-count-equivalent unit-counts 'hydralisk) 4)
               (add-goal-spec! 'hydralisk 'army-production 'train 6 514.0 'orthogonal-t3-remax))
             (add-goal-spec! 'lurker 'army-production 'morph 8 518.0 'orthogonal-t3-remax)))
         (when (eq? synth-anti-counter-hint 'orthogonal-air-t3)
           (cond
             [(> (bldg-count-equivalent ready-bldg-counts 'greater-spire) 0)
              (when (< (unit-count-equivalent unit-counts 'corruptor) 4)
                (add-goal-spec! 'corruptor 'army-production 'train 6 515.0 'orthogonal-t3-remax))
              (add-goal-spec! 'brood-lord 'army-production 'morph 6 518.0 'orthogonal-t3-remax)]
             [(> (bldg-count-equivalent ready-bldg-counts 'spire) 0)
              (add-goal-spec! 'mutalisk 'army-production 'train 10 516.0 'orthogonal-t3-remax)]))]
        [(Protoss)
         (when (eq? synth-anti-counter-hint 'orthogonal-ground-t3)
           (when (> (bldg-count-equivalent ready-bldg-counts 'robotics-bay) 0)
             (add-goal-spec! 'colossus 'army-production 'train 4 518.0 'orthogonal-t3-remax)
             (add-goal-spec! 'disruptor 'army-production 'train 3 514.0 'orthogonal-t3-remax))
           (when (> (bldg-count-equivalent ready-bldg-counts 'templar-archive) 0)
             (add-goal-spec! 'high-templar 'army-production 'train 6 516.0 'orthogonal-t3-remax)
             (when (>= (unit-count-equivalent unit-counts 'high-templar) 2)
               (add-goal-spec! 'archon 'army-production 'morph 4 518.0 'orthogonal-t3-remax)))
           (when (> (bldg-count-equivalent ready-bldg-counts 'dark-shrine) 0)
             (add-goal-spec! 'dark-templar 'army-production 'train 6 514.0 'orthogonal-t3-remax)))
         (when (eq? synth-anti-counter-hint 'orthogonal-air-t3)
           (cond
             [(> (bldg-count-equivalent ready-bldg-counts 'fleet-beacon) 0)
              (add-goal-spec! 'carrier 'army-production 'train 6 518.0 'orthogonal-t3-remax)
              (add-goal-spec! 'tempest 'army-production 'train 5 516.0 'orthogonal-t3-remax)]
             [(> (bldg-count-equivalent ready-bldg-counts 'stargate) 0)
              (add-goal-spec! 'void-ray 'army-production 'train 6 515.0 'orthogonal-t3-remax)]))]
        [(Terran)
         (when (eq? synth-anti-counter-hint 'orthogonal-ground-t3)
           (when (> (bldg-count-equivalent ready-bldg-counts 'ghost-academy) 0)
             (add-goal-spec! 'ghost 'army-production 'train 8 518.0 'orthogonal-t3-remax))
           (when (and (> (bldg-count-equivalent ready-bldg-counts 'armory) 0)
                      (> (bldg-count-equivalent ready-bldg-counts 'factory-techlab) 0))
             (add-goal-spec! 'thor 'army-production 'train 5 518.0 'orthogonal-t3-remax)))
         (when (eq? synth-anti-counter-hint 'orthogonal-air-t3)
           (when (and (> (bldg-count-equivalent ready-bldg-counts 'fusion-core) 0)
                      (> (bldg-count-equivalent ready-bldg-counts 'starport-techlab) 0))
             (add-goal-spec! 'battlecruiser 'army-production 'train 5 518.0 'orthogonal-t3-remax))
           (when (> (bldg-count-equivalent ready-bldg-counts 'starport) 0)
             (add-goal-spec! 'liberator 'army-production 'train 6 515.0 'orthogonal-t3-remax)))]))

    ;; Slice 1.5A: Opportunity-Cost Capital-Air Override & Loss-Recovery Strategic Goals
    (define slice15-defense-stabilized?
      (and (not under-attack?)
           (or (<= enemy-threat-supply 0)
               (>= army-supply (* 0.75 enemy-threat-supply)))
           (>= workers (if (eq? race 'Zerg) 12 14))))
    (when opp-cap-air-override?
      (case race
        [(Zerg)
         (define zerg-corruptors-ready? (>= (unit-count-equivalent unit-counts 'corruptor) 6))
         (define zerg-lair-or-hive-ready?
           (or (> (bldg-count-equivalent ready-bldg-counts 'lair) 0)
               (> (bldg-count-equivalent ready-bldg-counts 'hive) 0)))
         (when (> (bldg-count-equivalent ready-bldg-counts 'spawning-pool) 0)
           (when (< (unit-count-equivalent unit-counts 'queen) desired-queens)
             (add-goal-spec! 'queen 'army-production 'train desired-queens 502.0 'opp-cap-air-override))
           (when (< (bldg-count-equivalent total-bldg-counts 'spore-crawler) (max 1 active-bases))
             (add-goal-spec! 'spore-crawler 'intel-recon 'build (max 1 active-bases) 496.0 'opp-cap-air-override))
           (when (= (+ (bldg-count-equivalent total-bldg-counts 'spire)
                       (bldg-count-equivalent total-bldg-counts 'greater-spire))
                    0)
             (add-goal-spec! 'spire 'tech-infrastructure 'build 1 510.0 'opp-cap-air-override)))
         (when (or (> (bldg-count-equivalent ready-bldg-counts 'spire) 0)
                   (> (bldg-count-equivalent ready-bldg-counts 'greater-spire) 0))
           (add-goal-spec! 'corruptor 'army-production 'train (max 12 corruptor-cap) 514.0 'opp-cap-air-override)
           (unless (sc2-tech-already-satisfied? 'zerg-flyer-armor-1 total-bldg-counts researched-upgrades pending-upgrades 1)
             (add-goal-spec! 'zerg-flyer-armor-1 'tech-infrastructure 'research 1
                             (if zerg-corruptors-ready? 520.0 488.0) 'opp-cap-air-override))
           (when (and zerg-corruptors-ready?
                      zerg-lair-or-hive-ready?
                      (memq 'zerg-flyer-armor-1 researched-upgrades)
                      (not (sc2-tech-already-satisfied? 'zerg-flyer-armor-2 total-bldg-counts researched-upgrades pending-upgrades 1)))
             (add-goal-spec! 'zerg-flyer-armor-2 'tech-infrastructure 'research 1 520.0 'opp-cap-air-override)))
         (when (and enemy-cap-air?
                    zerg-corruptors-ready?
                    zerg-lair-or-hive-ready?
                    (= (bldg-count-equivalent total-bldg-counts 'hive) 0))
           (when (= (max (bldg-count-equivalent total-bldg-counts 'infestation-pit)
                         (bldg-count-equivalent ready-bldg-counts 'infestation-pit)) 0)
             (add-goal-spec! 'infestation-pit 'tech-infrastructure 'build 1 518.0 'opp-cap-air-override))
           (when (> (bldg-count-equivalent ready-bldg-counts 'infestation-pit) 0)
             (add-goal-spec! 'hive 'tech-infrastructure 'morph 1 518.0 'opp-cap-air-override)))
         (when (and enemy-cap-air?
                    zerg-corruptors-ready?
                    (> (bldg-count-equivalent ready-bldg-counts 'hive) 0))
           (add-goal-spec! 'viper 'army-production 'train 3 518.0 'opp-cap-air-override))]
        [(Terran)
         (when (> (bldg-count-equivalent ready-bldg-counts 'factory) 0)
           (add-goal-spec! 'starport 'tech-infrastructure 'build (if (>= active-bases 3) 3 2) 510.0 'opp-cap-air-override))
         (when (> (bldg-count-equivalent ready-bldg-counts 'starport) 0)
           (add-goal-spec! 'viking-fighter 'army-production 'train 20 514.0 'opp-cap-air-override) ; governor-param: anti-cap-air Viking cap
           (when (> (bldg-count-equivalent ready-bldg-counts 'starport-techlab) 0)
             (add-goal-spec! 'raven 'army-production 'train 2 490.0 'opp-cap-air-override)))
         (when (and (> (bldg-count-equivalent ready-bldg-counts 'factory-techlab) 0)
                    has-ready-armory?)
           (add-goal-spec! 'thor 'army-production 'train (max 2 desired-thors) 502.0 'opp-cap-air-override))
         (when (and (> (bldg-count-equivalent ready-bldg-counts 'factory) 0)
                    (or (not (sc2-unit-requires-techlab? 'cyclone))
                        (> (bldg-count-equivalent ready-bldg-counts 'factory-techlab) 0)))
           (add-goal-spec! 'cyclone 'army-production 'train 4 496.0 'opp-cap-air-override))
         (when (> (bldg-count-equivalent ready-bldg-counts 'engineering-bay) 0)
           (add-goal-spec! 'missile-turret 'intel-recon 'build (max 1 active-bases) 495.0 'opp-cap-air-override))]
        [else
         (define protoss-stalkers-ready? (>= (unit-count-equivalent unit-counts 'stalker) 6)) ; pro-data: >=6 Stalkers anti-air core floor
         (define opp-pure-tempest? (enemy-pure-outranging-kiter-air? enemy-u-counts 1)) ; physics: pure Tempest kiter check
         (define opp-pure-tempest3? (enemy-pure-outranging-kiter-air? enemy-u-counts 3)) ; pro-data: >=3 pure Tempests shred Void Rays
         (when (> (bldg-count-equivalent ready-bldg-counts 'cybernetics-core) 0) ; physics: ready Cybernetics Core check
           (add-goal-spec! 'stargate 'tech-infrastructure 'build (if (>= active-bases 2) 2 1) 504.0 'opp-cap-air-override) ; pro-data: 1-2 Stargates vs cap air
           (add-goal-spec! 'stalker 'army-production 'train 14 498.0 'opp-cap-air-override) ; pro-data: 14 Stalkers vs cap air
           (add-goal-spec! 'shield-battery 'survival-supply 'build (min 4 (max 1 active-bases)) 492.0 'opp-cap-air-override)) ; pro-data: 1..4 Batteries
         (when (and (or protoss-stalkers-ready? opp-pure-tempest?)
                    (> (bldg-count-equivalent ready-bldg-counts 'twilight-council) 0) ; physics: ready Twilight Council check
                    (> (bldg-count-equivalent total-bldg-counts 'stargate) 0) ; physics: Stargate #1 started before Blink
                    (not (sc2-tech-already-satisfied? 'blink total-bldg-counts researched-upgrades pending-upgrades 1))) ; physics: singleton Blink upgrade
           (add-goal-spec! 'blink 'tech-infrastructure 'research 1 516.0 'opp-cap-air-override)) ; governor-param: Blink priority above FleetBeacon
         (when (> (bldg-count-equivalent ready-bldg-counts 'stargate) 0) ; physics: ready Stargate check
           (unless opp-pure-tempest3?
             (add-goal-spec! 'void-ray 'army-production 'train 8 508.0 'opp-cap-air-override)) ; pro-data: 8 Void Rays vs non-Tempest cap air
           (when (or (not opp-pure-tempest?)
                     (and (>= active-bases 3) (>= (unit-count-equivalent unit-counts 'stalker) 12))) ; pro-data: 3b + 12 Stalkers before FleetBeacon vs pure Tempests
             (add-goal-spec! 'fleet-beacon 'tech-infrastructure 'build 1 ; physics: singleton Fleet Beacon
                             (if protoss-stalkers-ready? 510.0 506.0) 'opp-cap-air-override))) ; governor-param: FleetBeacon priority
         (when (> (bldg-count-equivalent ready-bldg-counts 'fleet-beacon) 0)
           (add-goal-spec! 'carrier 'army-production 'train 6 516.0 'opp-cap-air-override)
           (add-goal-spec! 'tempest 'army-production 'train 10 514.0 'opp-cap-air-override))
         (when (> (bldg-count-equivalent ready-bldg-counts 'templar-archive) 0)
           (add-goal-spec! 'high-templar 'army-production 'train 4 488.0 'opp-cap-air-override)
           (when (>= (unit-count-equivalent unit-counts 'high-templar) 2)
             (add-goal-spec! 'archon 'army-production 'morph 4 494.0 'opp-cap-air-override)))
         (when (> (bldg-count-equivalent ready-bldg-counts 'forge) 0)
           (add-goal-spec! 'photon-cannon 'intel-recon 'build (max 1 active-bases) 490.0 'opp-cap-air-override))]))
    (case loss-recovery-mode
      [(worker-loss-recovery)
       (define w-sym (case race [(Zerg) 'drone] [(Terran) 'scv] [else 'probe]))
       (add-goal-spec! w-sym 'economy-expansion 'train (min 70 (* 22 active-bases)) 498.0 'worker-loss-recovery)
       (when (and (eq? race 'Zerg)
                  (> (bldg-count-equivalent ready-bldg-counts 'spawning-pool) 0)
                  (< (unit-count-equivalent unit-counts 'queen) desired-queens))
         (add-goal-spec! 'queen 'economy-expansion 'train desired-queens 498.0 'worker-loss-recovery))
       (when (and (eq? race 'Terran)
                  (> (bldg-count-equivalent ready-bldg-counts 'barracks) 0)
                  (< (bldg-count-equivalent total-bldg-counts 'orbital-command) active-bases))
         (add-goal-spec! 'orbital-command 'economy-expansion 'morph active-bases 498.0 'worker-loss-recovery))
       (when (eq? (hash-ref loss-recovery-ht 'boost-static-defense? #f) #t)
         (case race
           [(Zerg)
            (when (and (or eff-req-aa? eff-req-det?)
                       (> (bldg-count-equivalent ready-bldg-counts 'spawning-pool) 0))
              (add-goal-spec! 'spore-crawler 'intel-recon 'build (max 1 active-bases) 496.0 'worker-loss-recovery))]
           [(Terran)
            (when (and (or eff-req-aa? eff-req-det?)
                       (> (bldg-count-equivalent ready-bldg-counts 'engineering-bay) 0))
              (add-goal-spec! 'missile-turret 'intel-recon 'build (max 1 active-bases) 496.0 'worker-loss-recovery))]
           [else
            (cond
              [(and (or eff-req-aa? eff-req-det?)
                    (> (bldg-count-equivalent ready-bldg-counts 'forge) 0))
               (add-goal-spec! 'photon-cannon 'intel-recon 'build (max 1 active-bases) 496.0 'worker-loss-recovery)]
              [(> (bldg-count-equivalent ready-bldg-counts 'cybernetics-core) 0)
               (add-goal-spec! 'shield-battery 'survival-supply 'build (min 4 (max 1 active-bases)) 495.0 'worker-loss-recovery)])]))]
      [(base-loss-recovery)
       (define th-sym (case race [(Zerg) 'hatchery] [(Terran) 'command-center] [else 'nexus]))
       (if slice15-defense-stabilized?
           (add-goal-spec! th-sym 'economy-expansion 'expand (add1 active-bases) 492.0 'base-loss-recovery)
           (when (eq? (hash-ref loss-recovery-ht 'boost-static-defense? #f) #t)
             (for ([sd (in-list (slice15-choke-static-def-syms race))])
               (when (and (or (not (memq sd '(spore-crawler missile-turret)))
                              eff-req-aa?
                              eff-req-det?)
                          (sc2-tech-prereqs-ready? sd ready-bldg-counts unit-counts))
                 (add-goal-spec! sd 'survival-supply 'build (max 2 active-bases) 494.0 'base-loss-recovery)))))]
      [(army-wipe-counter-pivot-recovery)
       (for ([sd (in-list (slice15-choke-static-def-syms race))])
         (when (and (or (not (memq sd '(spore-crawler missile-turret)))
                        eff-req-aa?
                        eff-req-det?)
                    (sc2-tech-prereqs-ready? sd ready-bldg-counts unit-counts))
           (add-goal-spec! sd 'survival-supply 'build (max 2 active-bases) 494.0 'army-wipe-counter-pivot)))
       (unless opp-cap-air-override?
         (define pivot-ht
           (slice15-race-counter-list-from-opp race opp-rec-counters ready-bldg-counts unit-counts))
         (for ([(csym cu) (in-hash pivot-ht)])
           (define cnd (lookup-sc2-tech-node csym))
           (when (and cnd (sc2-tech-prereqs-ready? csym ready-bldg-counts unit-counts))
             (add-goal-spec! csym 'army-production (sc2-tech-node-kind cnd) 12 cu 'army-wipe-counter-pivot))))]
      [else (void)])

    slice15-defense-stabilized?)

  (define (emit-track7-pro-benchmark-goals! seen-step-keys)
    ;; Track 7: Pro Replay Unit Composition Benchmarks (`build-orders.rkt` cumulative median counts)
    (when (> frame 0)
      (define sat-econ-lagging?
        (and peaceful? (< workers (min 36 (* 16 active-bases)))))
      (for ([kv (in-list (sort (hash->list benchmark-targets)
                               string<?
                               #:key (lambda (p) (symbol->string (car p)))))])
        (define sym (normalize-brain-sym (car kv)))
        (define raw-tgt-cnt (cdr kv))
        (define tgt-cnt
          (if (hash-has-key? sg-unit-caps sym)
              (min raw-tgt-cnt (hash-ref sg-unit-caps sym raw-tgt-cnt))
              raw-tgt-cnt))
        (define node (lookup-sc2-tech-node sym))
        (when (and node
                   (eq? (sc2-tech-node-race node) race)
                   (> tgt-cnt 0)
                   (sg-unit-allowed? sym)
                   (not (memq sym '(overlord overseer overlord-transport drone scv probe)))
                   (not (and pvt-fast-kiter-threat?
                             (eq? sym 'zealot)
                             (> (bldg-count-equivalent ready-bldg-counts 'cybernetics-core) 0)))
                   (not (hash-has-key? seen-step-keys (cons (sc2-tech-node-kind node) sym)))
                   (< (unit-count-for-goal unit-counts sym) tgt-cnt)
                   (sc2-tech-prereqs-ready? sym ready-bldg-counts unit-counts))
          (define def-ratio (compute-benchmark-deficit-ratio sym benchmark-targets unit-counts))
          (when (> def-ratio 0.0)
            (define bench-w
              (cond
                [crisis-defer? 466.0]
                [sat-econ-lagging? (+ 405.0 (* 10.0 def-ratio))]
                [else (+ 422.0 (* 16.0 def-ratio))]))
            (add-goal-spec! sym 'army-production (sc2-tech-node-kind node) tgt-cnt bench-w 'benchmark-unit-plan)))))

    (void))

  (emit-track1-survival-goals!)
  (define seen-step-keys (emit-track2-milestone-and-timing-goals!))
  (define-values (cur-queens zerg-queen-hard-cap desired-queens)
    (emit-track2b-and-3b-opening-goals!))
  (define-values (desired-rax-tl desired-ghosts desired-libs)
    (emit-track5-counter-tech-goals! cur-queens zerg-queen-hard-cap desired-queens))
  (define slice15-defense-stabilized?
    (emit-track6-endgame-and-postbo-goals! desired-queens desired-rax-tl desired-ghosts desired-libs))
  (emit-track7-pro-benchmark-goals! seen-step-keys)
  (values raw-goal-specs slice15-defense-stabilized?))

;; Pure Dynamic Multi-Track Goal-Plan Structs & Spawn-Symmetric / Wall Decoders

(struct plan-goal-node
  (id              ;; symbol: target goal
   track           ;; symbol: 'survival-supply | 'economy-expansion | 'tech-infrastructure | 'army-production | 'intel-recon
   kind            ;; symbol: 'build | 'expand | 'morph | 'research | 'train | 'addon
   target-count    ;; exact positive integer
   current-ready   ;; exact nonnegative integer
   current-total   ;; exact nonnegative integer
   status          ;; symbol: 'satisfied | 'in-progress | 'waiting-on-in-progress-prereq | 'needs-prereq | 'actionable-now
   next-action-sym ;; symbol or #f
   priority-weight ;; flonum
   reason)         ;; symbol
  #:transparent)

(struct dynamic-macro-plan
  (race                    ;; 'Zerg | 'Terran | 'Protoss
   frame                   ;; exact nonnegative integer
   phase-supply            ;; exact nonnegative integer
   all-goals               ;; list of plan-goal-node
   active-goals            ;; list of unsatisfied plan-goal-node
   actionable-goals        ;; list of plan-goal-node sorted by descending weight
   translated-next-actions ;; immutable hash: next-action-sym -> plan-goal-node
   in-progress-syms)       ;; list of symbols currently in-progress or waiting
  #:transparent)

(define (enemy-wall-assessment-static-defense-count assess)
  (cond
    [(hash? assess)
     (define v (hash-ref assess 'static-defense-count 0))
     (if (real? v) (max 0 (inexact->exact (floor v))) 0)]
    [(struct? assess)
     (define vec (struct->vector assess))
     (if (and (>= (vector-length vec) 7)
              (eq? (vector-ref vec 0) 'struct:EnemyWallAssessment)
              (real? (vector-ref vec 6)))
         (max 0 (inexact->exact (floor (vector-ref vec 6))))
         0)]
    [else 0]))

(define (enemy-wall-assessment->open? assess #:reject-static-defense? [reject-static-def? #f])
  (cond
    [(eq? assess #t) #t]
    [(or (eq? assess #f) (eq? assess 'unset)) #f]
    [(symbol? assess)
     (not (not (memq assess '(no-wall gapped-wall open-depot-door))))]
    [(hash? assess)
     (cond
       [(and (hash-has-key? assess 'scouted?)
             (eq? (hash-ref assess 'scouted?) #f))
        #f]
       [(and reject-static-def?
             (> (enemy-wall-assessment-static-defense-count assess) 0))
        #f]
       [(hash-has-key? assess 'enemy-wall-open?)
        (eq? (hash-ref assess 'enemy-wall-open?) #t)]
       [else
        (define wstate (hash-ref assess 'wall-state 'unknown-unscouted))
        (define post (hash-ref assess 'unwalled-posterior #f))
        (and (not (not (memq wstate '(no-wall gapped-wall open-depot-door))))
             (or (eq? wstate 'open-depot-door)
                 (not (real? post))
                 (>= post 0.50)))])]
    [(struct? assess)
     (define vec (struct->vector assess))
     (if (and (>= (vector-length vec) 7)
              (eq? (vector-ref vec 0) 'struct:EnemyWallAssessment))
         (let ([wstate (vector-ref vec 1)]
               [post (vector-ref vec 2)]
               [static-cnt (vector-ref vec 6)])
           (and (not (not (memq wstate '(no-wall gapped-wall open-depot-door))))
                (or (not reject-static-def?)
                    (not (real? static-cnt))
                    (<= static-cnt 0))
                (or (eq? wstate 'open-depot-door)
                    (not (real? post))
                    (>= post 0.50))))
         #f)]
    [else #f]))

;; 2 Adepts (2 x 22 = 44 >= 40 HP) 1-volley Drones/Probes; 3 Adepts (3 x 22 = 66 >= 45 HP) 1-volley SCVs.
(define (protoss-unwalled-adept-target enemy-race)
  (case enemy-race
    [(Terran terran "Terran" "terran") 3]
    [else 2]))

(define (reproject-sw-build-action-symmetric act base-x base-y nat-x nat-y)
  (if (and (list? act)
           (eq? (car act) 'build)
           (= (length act) 4)
           (real? (third act))
           (real? (fourth act)))
      (let* ([bx (exact->inexact base-x)]
             [by (exact->inexact base-y)]
             [dx0 (- (exact->inexact (third act)) bx)]
             [dy0 (- (exact->inexact (fourth act)) by)]
             [d2 (+ (* dx0 dx0) (* dy0 dy0))])
        (if (and (> d2 0.01) (<= d2 169.0)) ; physics: <= 13-tile local main-base radius squared
            (let* ([nx (- (exact->inexact nat-x) bx)]
                   [ny (- (exact->inexact nat-y) by)]
                   [nd (sqrt (+ (* nx nx) (* ny ny)))]
                   [inv-s2 0.7071067811865475]
                   [f (* inv-s2 (+ dx0 dy0))]
                   [p (* inv-s2 (- dy0 dx0))])
              (let-values ([(ux uy)
                            (if (>= nd 2.0)
                                (values (/ nx nd) (/ ny nd))
                                (let* ([cx (- 100.0 bx)] ; physics: 200x200 canonical map center
                                       [cy (- 100.0 by)] ; physics: 200x200 canonical map center
                                       [cd (sqrt (+ (* cx cx) (* cy cy)))])
                                  (if (>= cd 1.0)
                                      (values (/ cx cd) (/ cy cd))
                                      (values inv-s2 inv-s2))))])
                (define rx (+ bx (* f ux) (* p (- uy))))
                (define ry (+ by (* f uy) (* p ux)))
                (list 'build (second act)
                      (/ (round (* 100.0 (max 4.0 (min 196.0 rx)))) 100.0) ; physics: 0.01-tile rounding within [4, 196] playable bounds
                      (/ (round (* 100.0 (max 4.0 (min 196.0 ry)))) 100.0)))) ; physics: 0.01-tile rounding within [4, 196] playable bounds
            act))
      act))

(define (tech-node->action sym kind base-x base-y nat-x nat-y third-x third-y active-bases)
  (define (interior-xy dist [perp-dist 0.0])
    (define dx0 (- (exact->inexact nat-x) (exact->inexact base-x)))
    (define dy0 (- (exact->inexact nat-y) (exact->inexact base-y)))
    (define d0 (sqrt (+ (* dx0 dx0) (* dy0 dy0))))
    (define-values (ux uy)
      (if (>= d0 2.0)
          (values (/ dx0 d0) (/ dy0 d0))
          (let* ([cx (- 100.0 (exact->inexact base-x))] ; physics: 200x200 canonical map center
                 [cy (- 100.0 (exact->inexact base-y))] ; physics: 200x200 canonical map center
                 [cd (sqrt (+ (* cx cx) (* cy cy)))])
            (if (>= cd 1.0)
                (values (/ cx cd) (/ cy cd))
                (values 0.7071 0.7071)))))
    (define rx (+ (exact->inexact base-x) (* dist ux) (* perp-dist (- uy))))
    (define ry (+ (exact->inexact base-y) (* dist uy) (* perp-dist ux)))
    (values (/ (round (* 100.0 (max 4.0 (min 196.0 rx)))) 100.0) ; physics: 0.01-tile rounding within [4, 196] playable bounds
            (/ (round (* 100.0 (max 4.0 (min 196.0 ry)))) 100.0))) ; physics: 0.01-tile rounding within [4, 196] playable bounds
  (case kind
    [(expand)
     (if (>= active-bases 2)
         (list 'expand third-x third-y)
         (list 'expand nat-x nat-y))]
    [(train)
     (list 'train sym)]
    [(morph)
     (list 'morph sym)]
    [(research)
     (list 'research sym)]
    [(addon)
     (let-values ([(ax ay) (interior-xy 6.5 -2.0)])
       (list 'build sym ax ay))]
    [(build)
     (case sym
       [(photon-cannon spine-crawler)
        (list 'build sym nat-x nat-y)]
       [else
        (let-values ([(bx2 by2) (interior-xy 5.5 0.0)])
          (list 'build sym bx2 by2))])]
    [else
     (let-values ([(bx2 by2) (interior-xy 5.5 0.0)])
       (list 'build sym bx2 by2))]))

(define (counts-ht->obs-pairs ht)
  (if (hash? ht)
      (for/list ([(k v) (in-hash ht)]
                 #:when (and (symbol? k) (real? v) (> v 0)))
        (cons k (max 1 (inexact->exact (round v)))))
      '()))

(define (terran-anti-mass-reaper-deficit?
         race
         #:frame frame
         #:enemy-reapers enemy-reapers
         #:hellions [hellions 0]
         #:marauders [marauders 0]
         #:siege-tanks [siege-tanks 0])
  (and (eq? race 'Terran)
       (real? enemy-reapers) (>= enemy-reapers SC2-ANTI-MASS-REAPER-MIN-ENEMY) ; pro-data: >=4 enemy Reapers fast-path
       (real? frame) (< frame SC2-ANTI-MASS-REAPER-MAX-FRAME) ; pro-data: <9000f mass-Reaper window
       (terran-anti-mass-reaper-deficit-raw?
        race
        (max 0 (inexact->exact (floor frame))) ; physics: non-negative frame
        (max 0 (inexact->exact (floor enemy-reapers))) ; physics: non-negative enemy Reaper count
        (if (and (real? hellions) (> hellions 0)) (inexact->exact (floor hellions)) 0) ; physics: non-negative Hellion count
        (if (and (real? marauders) (> marauders 0)) (inexact->exact (floor marauders)) 0) ; physics: non-negative Marauder count
        (if (and (real? siege-tanks) (> siege-tanks 0)) (inexact->exact (floor siege-tanks)) 0)))) ; physics: non-negative Tank count

(define (pro-min-workers-for-next-gas-bldg race enemy-race cur-gas-bldgs)
  (case race
    [(Zerg)
     (cond
       [(= cur-gas-bldgs 0) 14] ; pro-data: Zerg 1st Extractor worker floor
       [(= cur-gas-bldgs 1) 28] ; pro-data: Zerg 2nd Extractor worker floor
       [(= cur-gas-bldgs 2) 38] ; pro-data: Zerg 3rd Extractor worker floor
       [(= cur-gas-bldgs 3) 46] ; pro-data: Zerg 4th Extractor worker floor
       [(= cur-gas-bldgs 4) 54] ; pro-data: Zerg 5th Extractor worker floor
       [(= cur-gas-bldgs 5) 54] ; pro-data: Zerg 6th Extractor worker floor
       [(= cur-gas-bldgs 6) 58] ; pro-data: Zerg 7th Extractor worker floor
       [(= cur-gas-bldgs 7) 62] ; pro-data: Zerg 8th Extractor worker floor
       [else 66])] ; pro-data: Zerg 9th+ Extractor worker floor
    [(Terran)
     (cond
       [(= cur-gas-bldgs 0) 14] ; pro-data: Terran 1st Refinery worker floor
       [(= cur-gas-bldgs 1) (if (eq? enemy-race 'Terran) 17 20)] ; pro-data: Terran 2nd Refinery worker floor
       [(= cur-gas-bldgs 2) 34] ; pro-data: Terran 3rd Refinery worker floor
       [(= cur-gas-bldgs 3) 40] ; pro-data: Terran 4th Refinery worker floor
       [(= cur-gas-bldgs 4) 48] ; pro-data: Terran 5th Refinery worker floor
       [(= cur-gas-bldgs 5) 52] ; pro-data: Terran 6th Refinery worker floor
       [(= cur-gas-bldgs 6) 56] ; pro-data: Terran 7th Refinery worker floor
       [(= cur-gas-bldgs 7) 60] ; pro-data: Terran 8th Refinery worker floor
       [else 64])] ; pro-data: Terran 9th+ Refinery worker floor
    [else
     (cond
       [(= cur-gas-bldgs 0) 15] ; pro-data: Protoss 1st Assimilator worker floor
       [(= cur-gas-bldgs 1) (if (memq enemy-race '(Protoss Random)) 17 20)] ; pro-data: Protoss 2nd Assimilator worker floor
       [(= cur-gas-bldgs 2) 34] ; pro-data: Protoss 3rd Assimilator worker floor
       [(= cur-gas-bldgs 3) 39] ; pro-data: Protoss 4th Assimilator worker floor
       [(= cur-gas-bldgs 4) 48] ; pro-data: Protoss 5th Assimilator worker floor
       [(= cur-gas-bldgs 5) 52] ; pro-data: Protoss 6th Assimilator worker floor
       [(= cur-gas-bldgs 6) 56] ; pro-data: Protoss 7th Assimilator worker floor
       [(= cur-gas-bldgs 7) 60] ; pro-data: Protoss 8th Assimilator worker floor
       [else 64])])) ; pro-data: Protoss 9th+ Assimilator worker floor

(define (min-workers-for-next-gas-bldg cur-gas-bldgs [race 'Terran] [enemy-race 'Unknown])
  (pro-min-workers-for-next-gas-bldg race enemy-race cur-gas-bldgs))

(define (normalize-cheese-bo-sym sym)
  (case sym
    [(barracks-tech-lab) 'barracks-techlab]
    [(factory-tech-lab) 'factory-techlab]
    [(starport-tech-lab) 'starport-techlab]
    [else sym]))

(define (cheese-spec-allowed-sym-hash cspec [cheese-phase 'build])
  (define ht (make-hasheq))
  (define (add-sym! s)
    (when (symbol? s)
      (define ns (normalize-brain-sym (normalize-cheese-bo-sym s)))
      (hash-set! ht ns #t)
      (hash-set! ht s #t)))
  (for ([s (in-list '(overlord pylon supply-depot drone probe scv))])
    (add-sym! s))
  (define bo-spec (cheese-build-spec-bo-spec cspec))
  (for ([g (in-list (build-order-spec-steps bo-spec))])
    (add-sym! (pro-bo-goal-target-sym g))
    (when (pro-bo-goal-prereq-ready-sym g)
      (add-sym! (pro-bo-goal-prereq-ready-sym g))))
  (for ([s (in-list (cheese-build-spec-proxy-buildings cspec))])
    (add-sym! s))
  (for ([s (in-list (cheese-build-spec-army-comp cspec))])
    (add-sym! s))
  (for ([s (in-list (cheese-build-spec-key-upgrades cspec))])
    (add-sym! s))
  (when (eq? cheese-phase 'follow-up)
    (define orig (lookup-cheese-build-spec (cheese-build-spec-id cspec)))
    (when (cheese-build-spec? orig)
      (for ([s (in-list (cheese-build-spec-army-comp orig))])
        (add-sym! s))
      (for ([s (in-list (cheese-build-spec-key-upgrades orig))])
        (add-sym! s)))
    (define fu (cheese-followup-plan cspec))
    (when (hash? fu)
      (for ([g (in-list (hash-ref fu 'bo-steps '()))])
        (when (pro-bo-goal? g)
          (add-sym! (pro-bo-goal-target-sym g))
          (when (pro-bo-goal-prereq-ready-sym g)
            (add-sym! (pro-bo-goal-prereq-ready-sym g)))))
      (for ([s (in-list (hash-ref fu 'army-comp '()))])
        (add-sym! s))
      (for ([s (in-list (hash-ref fu 'tech-upgrades '()))])
        (add-sym! s))))
  ht)
