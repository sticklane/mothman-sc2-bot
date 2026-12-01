#lang racket/base

;; =============================================================================
;; `lib/tactics/operation-controller.rkt`
;; Layer 4 Unified Tactical Operation Controller
;;
;; Single general per-step operational decision-maker replacing scattered ad-hoc
;; runtime hold/suppress booleans. Consumes all 7 calibrated OWM dimensions via
;; `owm-control-signals` plus local cohesive combat cluster value (`<= 18t`),
;; terrain elevation (`delta-z`) and choke geometry, upgrade advantage, and
;; active timing-spike ETA (`<= 25s`), producing one canonical `tactical-op-plan`:
;;
;;   op-mode: 'defend-home | 'regroup-stage | 'pre-arc-hold
;;            | 'commit-push | 'flank-rotate | 'retreat-regroup
;;
;; Also decouples bounded (`<= 15%`) mobile delay harass (`delay-harass-allowed?`)
;; from main-army `'regroup-stage` / `'pre-arc-hold` holds while preserving
;; `active-home-defense-engaged?` so live home defense fights are never split.
;; =============================================================================

(require racket/flonum
         racket/list
         racket/math
         racket/set
         (only-in "../perception/frame-perception.rkt"
                  frame-perception?
                  frame-perception-ally-combat-units
                  frame-perception-ally-transports
                  frame-perception-ally-ths
                  frame-perception-ally-in-prog-counts
                  frame-perception-ally-all-grid
                  frame-perception-enemy-combat-units
                  frame-perception-enemy-ths
                  frame-perception-enemy-all-grid
                  frame-perception-enemy-near-th-26?
                  frame-perception-enemy-near-th-38?
                  frame-perception-enemy-near-th-40?
                  frame-perception-enemies-within-38-of-th
                  fp-ally-count
                  fp-ally-total-count
                  fp-ally-unit-by-tag
                  fp-enemy-count
                  fp-grid-count-within)
         (only-in "../sc2-game-constants.rkt"
                  SC2-MAX-SUPPLY
                  SC2-SECONDS->FRAMES
                  SC2-BUILD-COMPLETE-PROGRESS
                  sc2-canonical-unit-sym
                  sc2-canonical-structure-sym
                  sc2-non-combat-or-summon-sym?
                  sc2-unit-is-flying-sym?
                  sc2-supply-cost
                  sc2-min-cost
                  sc2-gas-cost)
         (only-in "../opponent-world-model.rkt"
                  opponent-world-summary?
                  opponent-world-model?
                  opponent-world-model-last-summary
                  opponent-world-summary-believed-total-army-value
                  opponent-world-summary-locust-wave-active?
                  opponent-world-summary-confirmed-bases
                  opponent-world-summary-confirmed-early-greed?
                  opponent-world-summary-known-unit-counts
                  free-summon-unit-sym?
                  owm-control-signals
                  owm-control-signals?
                  owm-build-control-signals
                  owm-control-signals-confirmed-bases
                  owm-control-signals-estimated-bases
                  owm-control-signals-happy-expected-bases
                  owm-control-signals-stopped-expanding?
                  owm-control-signals-unscouted-expansion-ambiguity?
                  owm-control-signals-confirmed-early-greed?
                  owm-control-signals-urgent-scout-pad
                  owm-control-signals-confirmed-geysers
                  owm-control-signals-estimated-geysers
                  owm-control-signals-est-min-rate
                  owm-control-signals-est-gas-rate
                  owm-control-signals-cum-minerals-mined
                  owm-control-signals-cum-gas-mined
                  owm-control-signals-estimated-workers
                  owm-control-signals-workers-killed
                  owm-control-signals-production-facility-count
                  owm-control-signals-home-prod-count
                  owm-control-signals-imminent-reachable-supply
                  owm-control-signals-unaccounted-minerals
                  owm-control-signals-unaccounted-gas
                  owm-control-signals-hidden-gas-tech-risk?
                  owm-control-signals-enemy-1base-double-gas?
                  owm-control-signals-early-pool-latched?
                  owm-control-signals-inferred-proxy-rush-floor
                  owm-control-signals-requires-anti-air?
                  owm-control-signals-requires-detection?
                  owm-control-signals-known-army-supply
                  owm-control-signals-known-army-value
                  owm-control-signals-believed-army-supply
                  owm-control-signals-believed-army-value
                  owm-control-signals-enemy-siege-or-turtle-count
                  owm-control-signals-locust-wave-active?
                  owm-control-signals-swarm-host-cooldown-window?
                  owm-control-signals-active-summon-count
                  owm-control-signals-destroyed-min
                  owm-control-signals-destroyed-gas
                  owm-control-signals-enemy-upgrade-advantage
                  owm-control-signals-enemy-posture)
         (only-in "../sc2-combat-eval.rkt"
                  predict-engagement-outcome)
         (only-in "staging-groups.rkt"
                  compute-active-mining-spine-anchor))

(provide
 (struct-out tactical-op-plan)
 (struct-out tactical-op-state)
 make-tactical-op-state
 reset-tactical-op-state!
 tactical-op-state-defensive-muster-active?
 compute-local-combat-clusters
 compute-clash-elevation-and-choke
 evaluate-tactical-operation
 OP-POWER-SPIKE-UPGRADE-SET
 OP-T3-TECH-ROOT-DURATION-HT
 compute-in-progress-upgrade-spike-eta-sec
 compute-t3-convergence-eta-sec
 (struct-out home-contact-signals)
 evaluate-home-and-contact-signals
 (struct-out locust-wave-posture)
 evaluate-locust-wave-posture
 compute-locust-kite-retreat-pt
 (struct-out op-context-signals)
 evaluate-operational-context-signals
 resolve-runtime-fap-posture
 compute-staging-enemy-air-and-aa-counts
 compute-staging-in-prod-counts
 select-pre-arc-candidates
 plan-liberator-home-aa-peel
 filter-harass-pack-for-staging
 evaluate-worker-rush-counterattack
 compute-mass-stage-rally-plan)

;; =============================================================================
;; Constants (Pure SC2 Geometry & Physics)
;; =============================================================================

(define OP-CLUSTER-RADIUS 18.0)
(define OP-LOCAL-CLASH-RADIUS 22.0)
(define OP-HOME-THREAT-RADIUS 26.0)
(define OP-HOME-BREACH-STRUCTURE-RADIUS 32.0) ; physics: <= 32t of owned TH catches emerging Nydus Worm, phasing Warp Prism, or proxy static defense
(define OP-HOME-BREACH-IMMEDIATE-SYMS '(nydus-canal nydus-worm warp-prism-phasing))
(define OP-HOME-BREACH-PROXY-DEF-SYMS '(photon-cannon bunker spine-crawler spore-crawler))
(define OP-OWN-TERRITORY-CLASH-RADIUS 38.0)
(define OP-HOME-APPROACH-RADIUS 40.0)
(define OP-HOME-ENGAGED-RADIUS 12.0)
(define OP-SPIKE-WINDOW-SEC 25.0)
(define OP-UPGRADE-SPIKE-HOLD-SEC 20.0) ; pro-data: stage <= 20s for completing power-spike upgrades
(define OP-ATTRITION-WINDOW-FRAMES (SC2-SECONDS->FRAMES 6.0)) ;; 6.0s rolling cost-loss window
(define OP-ATTRITION-LATCH-FRAMES (SC2-SECONDS->FRAMES 6.0))  ;; 6.0s regroup latch on > 2.0x bleed
(define OP-ATTRITION-REFRACTORY-FRAMES (SC2-SECONDS->FRAMES 9.0)) ; physics: >= 180f post-latch refractory prevents fleeing-loss re-latch spiral
(define OP-ATTRITION-MIN-LOSS-VAL 350.0) ; physics: >= 350 resource loss floor (~2 Stalkers / 7 Marines)
(define OP-ATTRITION-LOSS-RATIO 2.0)     ; physics: > 2.0x cost-loss circuit-breaker threshold
(define OP-ATTRITION-MAX-POWER-RATIO 1.05) ; physics: never trip attrition retreat during winning pushes (>= 1.05x power unless unanswered siege wall)
(define OP-ATTRITION-CARGO-UNIT-VAL 100.0) ; physics: resource value per untagged transport cargo space (~1.5 Marines / 0.5 Stalker)
(define OP-POWER-SPIKE-DWELL-FRAMES (SC2-SECONDS->FRAMES 20.0)) ;; 20.0s upgrade power-spike window
(define OP-HYSTERESIS-DWELL-FRAMES 67)   ;; ~3.0s anti-flicker dwell
(define OP-HOME-THREAT-HOLDOVER-FRAMES (SC2-SECONDS->FRAMES 5.0)) ;; 5.0s recent home-threat holdover vs fast harass flickers
(define OP-DEF-MUSTER-MIN-FRAME (SC2-SECONDS->FRAMES 210.0))
(define OP-DEF-MUSTER-TIMEOUT-FRAMES (SC2-SECONDS->FRAMES 10.0))
(define OP-DEF-MUSTER-COOLDOWN-FRAMES (SC2-SECONDS->FRAMES 7.5))
(define OP-POWER-SPIKE-WINDOW-FRAMES (SC2-SECONDS->FRAMES 60.0))
(define OP-CAP-AIR-MEMORY-FRAMES (SC2-SECONDS->FRAMES 60.0))
(define OP-WORKER-RUSH-EARLY-CUTOFF-FRAMES (SC2-SECONDS->FRAMES 200.9))
(define OP-WORKER-RUSH-COUNTER-END-FRAMES (SC2-SECONDS->FRAMES 300.0))
(define OP-MIN-TIMING-COMBAT-SUPPLY (fl* 0.09 (exact->inexact SC2-MAX-SUPPLY))) ;; 18.0 supply (9% of max supply)
(define OP-WARP-GATE-MIN-COST (sc2-min-cost 'zealot 100))
(define OP-T3-CONVERGENCE-WINDOW-SEC 30.0)   ; pro-data: <=30s T3 tech-root convergence window
(define OP-T3-CONVERGENCE-MIN-SUPPLY 135.0)  ; pro-data: pre-200 135-190 supply T3 valley floor
(define OP-T3-CONVERGENCE-MAX-SUPPLY 190.0)  ; pro-data: pre-200 135-190 supply T3 valley ceiling
(define OP-T3-CONVERGENCE-CRUSH-RATIO 1.45)  ; pro-data: >=1.45x EHP crush override
(define OP-SPLIT-MAP-MIN-FRAME (SC2-SECONDS->FRAMES 600.0)) ; pro-data: 10:00 split-map endgame horizon
(define OP-SPLIT-MAP-MIN-BASES 4)            ; pro-data: >=4 active bases split-map horizon
(define OP-ECO-LEAD-HORIZON-RATIO 1.25)      ; pro-data: >=1.25x map-resource lead threshold
(define OP-ECO-LEAD-COMMIT-SURCHARGE 0.18)   ; pro-data: split-map resource-leader choke discipline
(define OP-ECO-LEAD-SUPERIORITY-RATIO 1.35)  ; pro-data: >=1.35x decisive army superiority override
(define OP-ECO-BEHIND-HORIZON-RATIO 0.82)    ; pro-data: <=0.82x map-resource deficit threshold
(define OP-ECO-BEHIND-MIN-SUPPLY 180.0)      ; pro-data: >=180 supply anti-starvation floor
(define OP-ECO-BEHIND-COMMIT-RATIO 0.92)     ; pro-data: >=0.92x EHP outer-base pressure threshold
(define OP-VANGUARD-MIN-DIST-TO-TARGET 32.0) ; physics: >32t mid-map transit distance outside enemy base
(define OP-VANGUARD-MIN-ALLY-SUPPLY 36.0)    ; pro-data: >=36 supply midgame army convergence floor
(define OP-VANGUARD-COHESION-FLOOR 0.58)     ; pro-data: 58% vanguard cohesion floor before mid-map commit
(define OP-VANGUARD-COHESION-RELEASE 0.66)   ; governor-param: 66% Schmitt-trigger release band preventing flip oscillation
(define OP-VANGUARD-ENEMY-SCAN-RADIUS 26.0)  ; pro-data: 26t enemy contact horizon ahead of vanguard
(define OP-VANGUARD-MIN-ENEMY-VAL 400.0)     ; pro-data: >=400 resource armed enemy force ahead of vanguard
(define OP-VANGUARD-LOCAL-PARITY-CAP 0.85)   ; pro-data: <0.85x vanguard local deficit triggers convergence hold
(define OP-VANGUARD-LOCAL-RELEASE-CAP 0.92)  ; governor-param: >=0.92x vanguard local parity releases convergence hold
(define OP-VANGUARD-COMMIT-REFRACTORY-FRAMES (SC2-SECONDS->FRAMES 4.0)) ; governor-param: 4.0s post-release commit dwell (<=3 flips/15s)
(define OP-VANGUARD-SAFE-STANDOFF 28.0)      ; physics: 28t safe mid-map convergence standoff outside enemy vanguard

;; LotV Faster-speed build/morph durations (seconds) for Tier-3 tech roots and power morphs.
(define OP-T3-TECH-ROOT-DURATION-HT
  (hasheq
   'hive                 71.0 ; physics: LotV Faster Lair->Hive morph duration
   'ultralisk-cavern     46.0 ; physics: LotV Faster Ultralisk Cavern build duration
   'lurker-den           57.0 ; physics: LotV Faster Lurker Den build duration
   'lurker-den-mp        57.0 ; physics: LotV Faster Lurker Den MP build duration
   'greater-spire        71.0 ; physics: LotV Faster Spire->Greater Spire morph duration
   'fleet-beacon         43.0 ; physics: LotV Faster Fleet Beacon build duration
   'robotics-bay         46.0 ; physics: LotV Faster Robotics Bay build duration
   'robotics-support-bay 46.0 ; physics: LotV Faster Robotics Bay alias duration
   'templar-archive      36.0 ; physics: LotV Faster Templar Archive build duration
   'templar-archives     36.0 ; physics: LotV Faster Templar Archive alias duration
   'ghost-academy        29.0 ; physics: LotV Faster Ghost Academy build duration
   'fusion-core          46.0)) ; physics: LotV Faster Fusion Core build duration

(define TOWNHALL-SYMS
  '(hatchery lair hive nexus command-center orbital-command planetary-fortress))

(define TOWNHALL-OR-FLYING-SYMS
  '(hatchery lair hive nexus command-center orbital-command planetary-fortress
    command-center-flying orbital-command-flying))

(define TUMOR-SYMS
  '(creep-tumor creep-tumor-burrowed creep-tumor-queen))

(define ENEMY-STATIC-DEF-SYMS
  '(photon-cannon spine-crawler spore-crawler bunker planetary-fortress missile-turret))

(define HOME-PERIMETER-IGNORE-SYMS
  '(larva egg overlord overlord-cocoon overseer observer
    changeling changeling-zealot changeling-zergling
    changeling-zergling-wings changeling-marine
    changeling-marine-shield
    creep-tumor creep-tumor-burrowed creep-tumor-queen))

(define SIEGE-CLIFF-CAPABLE-SYMS
  '(tempest siege-tank-sieged carrier brood-lord broodlord
    liberator-ag lurker-burrowed lurker-mp-burrowed colossus))

(define CAPITAL-AIR-SHELLER-SYMS
  '(tempest carrier brood-lord broodlord battlecruiser))

(define STAGING-CAP-AIR-SYMS
  '(tempest carrier battlecruiser mothership))

(define STAGING-AA-CONTEST-SYMS
  '(viking viking-fighter corruptor phoenix void-ray voidray mutalisk
    battlecruiser carrier tempest hydralisk thor stalker marine cyclone))

(define OP-LOCUST-SET
  (hasheq 'locust #t 'locust-mp #t 'locustmp #t 'locust-flying #t 'locust-mp-flying #t
          'locust-precursor #t 'locustmpprecursor #t))

(define OP-LOCUST-FLYING-SET
  (hasheq 'locust-flying #t 'locust-mp-flying #t))

(define OP-SWARM-HOST-SET
  (hasheq 'swarm-host #t 'swarm-host-mp #t 'swarm-host-burrowed #t 'swarm-host-burrowed-mp #t))

(define ENEMY-SUSTAIN-CASTER-SYMS
  '(queen queen-burrowed infestor infestor-burrowed viper))

(define SUSTAIN-BREAKER-SYMS
  '(siege-tank siege-tank-sieged ghost liberator liberator-ag
    colossus disruptor high-templar archon
    lurker lurker-mp lurker-burrowed viper ultralisk))

(define OP-POWER-SPIKE-UPGRADE-SET
  (hasheq 'stimpack #t 'combat-shield #t 'combat-shields #t 'shieldwall #t
          'concussive-shells #t
          'blink #t 'blink-tech #t 'charge #t
          'glaives #t 'resonating-glaives #t 'adept-piercing-attack #t
          'extended-thermal-lance #t 'psi-storm #t 'psistorm #t
          'glial-reconstitution #t 'roach-speed #t
          'centrifical-hooks #t 'centrifugal-hooks #t 'grooved-spines #t
          'muscular-augments #t 'adaptive-talons #t 'seismic-spines #t 'lurker-range #t
          'terran-infantry-weapons-1 #t 'terran-infantry-weapons-level1 #t
          'terran-infantry-armor-1 #t 'terran-infantry-armors-1 #t 'terran-infantry-armors-level1 #t
          'terran-infantry-weapons-2 #t 'terran-infantry-weapons-level2 #t
          'terran-infantry-armor-2 #t 'terran-infantry-armors-2 #t
          'protoss-ground-weapons-1 #t 'protoss-ground-weapons-level1 #t
          'protoss-ground-armor-1 #t 'protoss-ground-armors-1 #t 'protoss-ground-armors-level1 #t
          'protoss-ground-weapons-2 #t 'protoss-ground-weapons-level2 #t
          'zerg-missile-weapons-1 #t 'zerg-missile-weapons-level1 #t
          'zerg-melee-weapons-1 #t 'zerg-melee-weapons-level1 #t
          'zerg-ground-armor-1 #t 'zerg-ground-armors-1 #t 'zerg-ground-armors-level1 #t
          'zerg-missile-weapons-2 #t 'zerg-melee-weapons-2 #t))

;; Exact SC2 LotV Faster-speed research durations (seconds) & ability IDs for
;; `OP-POWER-SPIKE-UPGRADE-SET` so in-progress upgrades <= 20s hold `'pre-arc-hold`
;; and launch a synchronized `'commit-push` on completion.
(define OP-RESEARCH-ABILITY-DURATION-HT
  (hasheqv
   730  100.0 ;; research-stimpack
   731   79.0 ;; research-combat-shield
   732   43.0 ;; research-concussive-shells
   1592 100.0 ;; research-charge
   1593 121.0 ;; research-blink
   1594 100.0 ;; research-resonating-glaives
   1097 100.0 ;; research-extended-thermal-lance
   1126  79.0 ;; research-psi-storm
   216   79.0 ;; research-glial-reconstitution
   1482  79.0 ;; research-centrifugal-hooks
   1282  50.0 ;; research-grooved-spines
   1283  64.0 ;; research-muscular-augments
   3709  54.0 ;; research-adaptive-talons
   3710  57.0 ;; research-seismic-spines
   652  114.0 ;; terran-infantry-weapons-1
   653  136.0 ;; terran-infantry-weapons-2
   656  114.0 ;; terran-infantry-armor-1
   657  136.0 ;; terran-infantry-armor-2
   1062 121.0 ;; protoss-ground-weapons-1
   1063 145.0 ;; protoss-ground-weapons-2
   1065 121.0 ;; protoss-ground-armor-1
   1186 114.0 ;; zerg-melee-weapons-1
   1187 136.0 ;; zerg-melee-weapons-2
   1192 114.0 ;; zerg-missile-weapons-1
   1193 136.0 ;; zerg-missile-weapons-2
   1189 114.0)) ;; zerg-ground-armor-1

(define OP-UPGRADE-SYM-DURATION-HT
  (hasheq
   'stimpack 100.0 'research-stimpack 100.0
   'combat-shield 79.0 'combat-shields 79.0 'research-combat-shield 79.0 'research-combat-shields 79.0
   'concussive-shells 43.0 'research-concussive-shells 43.0
   'charge 100.0 'research-charge 100.0
   'blink 121.0 'blink-tech 121.0 'research-blink 121.0
   'glaives 100.0 'resonating-glaives 100.0 'research-resonating-glaives 100.0
   'extended-thermal-lance 100.0 'research-extended-thermal-lance 100.0
   'psi-storm 79.0 'psistorm 79.0 'research-psi-storm 79.0
   'glial-reconstitution 79.0 'roach-speed 79.0 'research-glial-reconstitution 79.0
   'centrifical-hooks 79.0 'centrifugal-hooks 79.0 'research-centrifugal-hooks 79.0 'research-centrifical-hooks 79.0
   'grooved-spines 50.0 'research-grooved-spines 50.0
   'muscular-augments 64.0 'research-muscular-augments 64.0
   'adaptive-talons 54.0 'research-adaptive-talons 54.0
   'seismic-spines 57.0 'lurker-range 57.0 'research-seismic-spines 57.0 'research-lurker-range 57.0
   'terran-infantry-weapons-1 114.0 'research-terran-infantry-weapons-1 114.0
   'terran-infantry-armor-1 114.0 'research-terran-infantry-armor-1 114.0
   'terran-infantry-weapons-2 136.0 'research-terran-infantry-weapons-2 136.0
   'terran-infantry-armor-2 136.0 'research-terran-infantry-armor-2 136.0
   'protoss-ground-weapons-1 121.0 'research-protoss-ground-weapons-1 121.0
   'protoss-ground-armor-1 121.0 'research-protoss-ground-armor-1 121.0
   'protoss-ground-weapons-2 145.0 'research-protoss-ground-weapons-2 145.0
   'zerg-missile-weapons-1 114.0 'research-zerg-missile-weapons-1 114.0
   'zerg-melee-weapons-1 114.0 'research-zerg-melee-weapons-1 114.0
   'zerg-ground-armor-1 114.0 'research-zerg-ground-armor-1 114.0
   'zerg-missile-weapons-2 136.0 'research-zerg-missile-weapons-2 136.0
   'zerg-melee-weapons-2 136.0 'research-zerg-melee-weapons-2 136.0))

(define WORKER-OR-NONCOMBAT-SYMS
  '(scv probe drone mule larva egg overlord overlord-cocoon
    observer observer-siege-mode overseer overseer-siege-mode
    changeling creep-tumor creep-tumor-burrowed))

;; Base-bound macro/defense combat units (e.g. inject/creep Queens near owned THs)
;; are excluded from offensive cross-map cohesion clustering when not defending home.
(define BASE-BOUND-MACRO-COMBAT-SYMS
  '(queen))

(define GROUND-SIEGE-BREAKER-SYMS
  '(colossus disruptor tempest carrier immortal
    siege-tank siege-tank-sieged liberator liberator-ag battlecruiser
    ravager lurker lurker-burrowed lurker-mp-burrowed brood-lord broodlord viper
    swarm-host swarm-host-mp))

(define AIR-SIEGE-BREAKER-SYMS
  '(corruptor viking viking-fighter void-ray carrier tempest viper
    thor thor-ap))

(define ENEMY-AIR-SIEGE-WALL-SYMS
  '(tempest brood-lord broodlord))

(define ENEMY-GROUND-SIEGE-WALL-SYMS
  '(siege-tank siege-tank-sieged lurker lurker-burrowed lurker-mp-burrowed
    liberator-ag colossus))

(define ENEMY-DEPLOYED-GROUND-SIEGE-SYMS
  '(siege-tank-sieged lurker-burrowed lurker-mp-burrowed liberator-ag))

;; Physics standoff outside Siege Tank 13.0t / Tempest 14.0t arcs (>= 16.5t non-commit staging clearance).
(define OP-GROUND-SIEGE-CONTAIN-STANDOFF 16.5) ; physics: >= 16.5t non-commit standoff outside 13-14t siege arcs
(define OP-GROUND-SIEGE-CONTAIN-MIN-SAFE 16.5) ; physics: >= 16.5t minimum safe clearance from 13-14t siege arcs
(define OP-SIEGE-ARC-STANDOFF-CLEARANCE 16.5)  ; physics: 14.0t Tempest / 13.0t Tank range + >= 2.5t staging clearance
(define OP-SIEGE-ARC-HOME-GUARD-RADIUS 28.0)   ; physics: 28.0t own-TH defense perimeter
;; Physics: 43s Spawn Locusts cooldown - 18s Locust lifespan = 25s (560f) vulnerable punish window.
(define OP-SH-COOLDOWN-PUNISH-FRAMES 560)

;; True heavy ground-siege-wall breaker weights (excludes short-range 6t Ravagers alone):
;; Viper Blinding Cloud/Abduct neutralizes ~3 Tanks per Viper; long-range capitals/Brood Lords
;; outrange Tanks; Disruptors/Swarm Hosts chip safely; Tanks/Immortals/Colossi/Lurkers trade 1:1.
(define (heavy-ground-siege-breaker-weight sym)
  (case sym
    [(viper) 3.0]
    [(brood-lord broodlord tempest carrier battlecruiser) 2.0]
    [(disruptor swarm-host swarm-host-mp) 1.5]
    [(siege-tank siege-tank-sieged immortal colossus liberator liberator-ag
      lurker lurker-burrowed lurker-mp-burrowed) 1.0]
    [else 0.0]))

(define SLOW-FOG-COMMIT-SYMS
  '(siege-tank siege-tank-sieged thor thor-ap immortal colossus disruptor
    roach lurker lurker-burrowed lurker-mp-burrowed brood-lord broodlord ultralisk))

;; Untyped memo caches to avoid repeated Typed-Racket contract crossings in hot loops.
(define OP-CANON-UNIT-CACHE (make-hasheq))
(define OP-CANON-STRUCT-CACHE (make-hasheq))
(define OP-FLYING-SYM-CACHE (make-hasheq))
(define OP-COMBAT-EXCLUDED-CACHE (make-hasheq))
(define OP-RES-COST-50-CACHE (make-hasheq))

(define (op-canon-unit-sym sym)
  (define cached (hash-ref OP-CANON-UNIT-CACHE sym #f))
  (if cached
      cached
      (let ([c (sc2-canonical-unit-sym sym)])
        (hash-set! OP-CANON-UNIT-CACHE sym c)
        c)))

(define (op-canon-struct-sym sym)
  (define cached (hash-ref OP-CANON-STRUCT-CACHE sym #f))
  (if cached
      cached
      (let ([c (sc2-canonical-structure-sym sym)])
        (hash-set! OP-CANON-STRUCT-CACHE sym c)
        c)))

(define (op-flying-sym? sym)
  (define cached (hash-ref OP-FLYING-SYM-CACHE sym 'miss))
  (if (eq? cached 'miss)
      (let ([v (and (sc2-unit-is-flying-sym? sym) #t)])
        (hash-set! OP-FLYING-SYM-CACHE sym v)
        v)
      cached))

(define (op-combat-excluded-sym? sym)
  (define cached (hash-ref OP-COMBAT-EXCLUDED-CACHE sym 'miss))
  (if (eq? cached 'miss)
      (let ([v (and (sc2-non-combat-or-summon-sym? sym) #t)])
        (hash-set! OP-COMBAT-EXCLUDED-CACHE sym v)
        v)
      cached))

(define (op-res-cost-50 sym)
  (define cached (hash-ref OP-RES-COST-50-CACHE sym #f))
  (if cached
      cached
      (let* ([m (max 0 (sc2-min-cost sym 50))]
             [g (max 0 (sc2-gas-cost sym 0))]
             [v (max 50 (+ m (exact-round (* 1.5 g))))])
        (hash-set! OP-RES-COST-50-CACHE sym v)
        v)))

;; Weak side-table on `tactical-op-state` tracking newly completed ally upgrades
;; (zero struct ABI change) so upgrade power-spike timing windows fire automatically.
(define op-state-upgrade-table (make-weak-hasheq))
;; Weak side-table on `tactical-op-state` tracking the last frame of home/own-territory
;; threat (`<= 38t` of owned TH, zero struct ABI change) for 112f (5s) anti-flicker holdover.
(define op-state-home-threat-table (make-weak-hasheq))
;; Weak side-table on `tactical-op-state` tracking outer-base defensive-muster hysteresis
;; (`#(active? start-frame cd-until)`, zero struct ABI change).
(define op-state-def-muster-table (make-weak-hasheq))
;; Weak side-table on `tactical-op-state` tracking Swarm Host count & last live Locust frame
;; (`#(peak-sh-cnt last-locust-frame)`, zero struct ABI change) for 43s cooldown counter-push.
(define op-state-sh-cooldown-table (make-weak-hasheq))
;; Weak side-table on `tactical-op-state` tracking rolling 6s cost-loss attrition
;; (`#(samples prev-ally-tags prev-owm-dest latch-until prev-frame)`, zero struct ABI change).
(define op-state-attrition-table (make-weak-hasheq))
;; Weak side-table on `tactical-op-state` tracking mid-map vanguard convergence hysteresis
;; (`#(latched? commit-refractory-until)`, zero struct ABI change).
(define op-state-vanguard-conv-table (make-weak-hasheq))

;; =============================================================================
;; Structs
;; =============================================================================

(struct tactical-op-plan
  (op-mode                      ;; 'defend-home | 'regroup-stage | 'pre-arc-hold
                                ;; | 'commit-push | 'flank-rotate | 'retreat-regroup
   delay-harass-allowed?        ;; boolean: decoupled <= 15% mobile delay harass
   suppress-main-attack?        ;; boolean: main army holds/stages/retreats
   should-engage-local?         ;; boolean: engage immediate local threats
   regroup-pt                   ;; (cons x y) or #f
   pre-arc-anchor-pt            ;; (cons x y) or #f
   pre-arc-facing-pt            ;; (cons x y) or #f
   redirect-target-pt           ;; (cons x y) or #f
   scout-ambiguous-pad          ;; (cons x y) or #f
   reserve-home-detector?       ;; boolean
   spike-eta-sec                ;; flonum
   local-cohesion-ratio         ;; flonum in [0.0 .. 1.0]
   local-cluster-val            ;; flonum
   eff-enemy-threat-val         ;; flonum
   eff-power-ratio              ;; flonum
   uphill-brake-active?         ;; boolean
   active-home-defense-engaged? ;; boolean
   rationale)                   ;; symbol
  #:transparent)

(struct tactical-op-state
  (last-frame
   last-mode
   mode-entered-frame)
  #:mutable
  #:transparent)

(define (make-tactical-op-state)
  (tactical-op-state -1 'commit-push 0))

(define (reset-tactical-op-state! st)
  (when (tactical-op-state? st)
    (set-tactical-op-state-last-frame! st -1)
    (set-tactical-op-state-last-mode! st 'commit-push)
    (set-tactical-op-state-mode-entered-frame! st 0)
    (hash-remove! op-state-upgrade-table st)
    (hash-remove! op-state-home-threat-table st)
    (hash-remove! op-state-def-muster-table st)
    (hash-remove! op-state-sh-cooldown-table st)
    (hash-remove! op-state-attrition-table st)
    (hash-remove! op-state-vanguard-conv-table st)))

(define (tactical-op-state-defensive-muster-active? st)
  (and (tactical-op-state? st)
       (let ([rec (hash-ref op-state-def-muster-table st #f)])
         (and (vector? rec) (vector-ref rec 0) #t))))

;; =============================================================================
;; Pure Record & Geometry Helpers
;; =============================================================================

(define (fl->safe v fallback)
  (if (and (real? v) (not (nan? v)) (not (infinite? v)))
      (exact->inexact v)
      (exact->inexact fallback)))

(define (dist2d-fl x1 y1 x2 y2)
  (define dx (fl- x1 x2))
  (define dy (fl- y1 y2))
  (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))

(define (rec-xy? u)
  (and (hash? u)
       (real? (hash-ref u 'x #f))
       (real? (hash-ref u 'y #f))))

(define (rec-x u [fb 0.0]) (fl->safe (and (hash? u) (hash-ref u 'x fb)) fb))
(define (rec-y u [fb 0.0]) (fl->safe (and (hash? u) (hash-ref u 'y fb)) fb))

(define (rec-z u)
  (and (hash? u)
       (let ([v (hash-ref u 'z (hash-ref u 'pos-z #f))])
         (and (real? v) (not (nan? v)) (exact->inexact v)))))

(define (rec-snapshot? u)
  (and (hash? u)
       (or (eq? (hash-ref u 'snapshot? #f) #t)
           (eqv? (hash-ref u 'display-type 1) 2))))

(define (rec-raw-sym u)
  (if (hash? u)
      (let ([t (hash-ref u 'type (hash-ref u 'unit-type (hash-ref u 'unit_type 'unknown)))])
        (cond [(symbol? t) t]
              [(string? t) (string->symbol (string-downcase t))]
              [else 'unknown]))
      'unknown))

(define (rec-canon-sym u)
  (op-canon-unit-sym (rec-raw-sym u)))

(define (rec-live-combat-record? u)
  (and (hash? u)
       (let ([t (rec-raw-sym u)])
         (and (not (op-combat-excluded-sym? t))
              (not (eq? (hash-ref u 'is-hallucination #f) #t))
              (not (eq? (hash-ref u 'hallucination #f) #t))
              (not (eq? (hash-ref u 'hallucination? #f) #t))))))

(define (rec-vis-live? u)
  (and (hash? u)
       (not (rec-snapshot? u))
       (eqv? (hash-ref u 'display-type 1) 1)
       (rec-xy? u)))

(define (rec-combat-unit? u)
  (and (hash? u)
       (rec-xy? u)
       (not (rec-snapshot? u))
       (let ([sym (rec-canon-sym u)])
         (and (not (eq? sym 'unknown))
              (not (memq sym WORKER-OR-NONCOMBAT-SYMS))
              (not (free-summon-unit-sym? (rec-raw-sym u)))
              (not (free-summon-unit-sym? sym))))))

(define (unit-res-val u)
  (define sym (rec-canon-sym u))
  (define m (exact->inexact (max 0 (sc2-min-cost sym 50))))
  (define g (exact->inexact (max 0 (sc2-gas-cost sym 0))))
  (flmax 50.0 (fl+ m (fl* 1.5 g))))

(define (unit-sup-val u)
  (flmax 0.5 (exact->inexact (sc2-supply-cost (rec-canon-sym u) 1))))

(define (extract-owned-th-pts bldgs fallback-x fallback-y)
  (for/list ([b (in-list (if (list? bldgs) bldgs '()))]
             #:when (and (rec-xy? b)
                         (memq (sc2-canonical-structure-sym (rec-raw-sym b)) TOWNHALL-SYMS)))
    (cons (rec-x b fallback-x) (rec-y b fallback-y))))

;; =============================================================================
;; 1. Local Cohesive Combat Clustering (`<= 18t`)
;; =============================================================================
;; Finds the primary cohesive fighting cluster among `combat-units` (optionally
;; biased toward `focus-pt` when a clash anchor is known).
;; Returns `(values cluster-units cx cy cluster-val total-val cohesion-ratio)`.

(define (compute-local-combat-clusters combat-units
                                       #:radius [radius OP-CLUSTER-RADIUS]
                                       #:focus-pt [focus-pt #f])
  (define rad (flmax 4.0 (fl->safe radius OP-CLUSTER-RADIUS)))
  (define units
    (for/list ([u (in-list (if (list? combat-units) combat-units '()))]
               #:when (rec-combat-unit? u))
      (vector u (rec-x u 0.0) (rec-y u 0.0) (unit-res-val u))))
  (cond
    [(null? units)
     (values '() 0.0 0.0 0.0 0.0 1.0)]
    [else
     (define total-val
       (for/fold ([tv 0.0]) ([uv (in-list units)])
         (fl+ tv (vector-ref uv 3))))
     ;; Greedy seed clustering at `rad`
     (define raw-clusters
       (for/fold ([cls '()]) ([uv (in-list units)])
         (define ux (vector-ref uv 1))
         (define uy (vector-ref uv 2))
         (define uval (vector-ref uv 3))
         (let loop ([rem cls] [acc '()] [merged? #f])
           (cond
             [(null? rem)
              (if merged?
                  (reverse acc)
                  (reverse (cons (vector (fl* ux uval) (fl* uy uval) uval (list uv)) acc)))]
             [(not merged?)
              (define cl (car rem))
              (define cw (flmax 1.0 (vector-ref cl 2)))
              (define cx (fl/ (vector-ref cl 0) cw))
              (define cy (fl/ (vector-ref cl 1) cw))
              (if (fl<= (dist2d-fl ux uy cx cy) rad)
                  (loop (cdr rem)
                        (cons (vector (fl+ (vector-ref cl 0) (fl* ux uval))
                                      (fl+ (vector-ref cl 1) (fl* uy uval))
                                      (fl+ cw uval)
                                      (cons uv (vector-ref cl 3)))
                              acc)
                        #t)
                  (loop (cdr rem) (cons cl acc) #f))]
             [else
              (loop (cdr rem) (cons (car rem) acc) #t)]))))
     ;; Score clusters by total resource value (slight tie-break toward focus-pt if supplied)
     (define best-cl
       (for/fold ([best #f] [best-sc -1.0] #:result best) ([cl (in-list raw-clusters)])
         (define cw (vector-ref cl 2))
         (define cx (fl/ (vector-ref cl 0) (flmax 1.0 cw)))
         (define cy (fl/ (vector-ref cl 1) (flmax 1.0 cw)))
         (define focus-bonus
           (if (and (pair? focus-pt) (real? (car focus-pt)) (real? (cdr focus-pt)))
               (fl/ 1.0 (fl+ 1.0 (fl/ (dist2d-fl cx cy (fl->safe (car focus-pt) cx)
                                                 (fl->safe (cdr focus-pt) cy))
                                      60.0)))
               1.0))
         (define sc (fl* cw (fl+ 0.75 (fl* 0.25 focus-bonus))))
         (if (fl> sc best-sc) (values cl sc) (values best best-sc))))
     (define best-w (flmax 1.0 (vector-ref best-cl 2)))
     (define best-cx (fl/ (vector-ref best-cl 0) best-w))
     (define best-cy (fl/ (vector-ref best-cl 1) best-w))
     ;; Final exact membership pass within `rad` of the winning centroid
     (define-values (members m-val)
       (for/fold ([ms '()] [mv 0.0]) ([uv (in-list units)])
         (if (fl<= (dist2d-fl (vector-ref uv 1) (vector-ref uv 2) best-cx best-cy) rad)
             (values (cons (vector-ref uv 0) ms) (fl+ mv (vector-ref uv 3)))
             (values ms mv))))
     (define coh (if (fl> total-val 0.0) (flmin 1.0 (fl/ m-val total-val)) 1.0))
     (values members best-cx best-cy m-val total-val coh)]))

;; =============================================================================
;; 2. Clash Elevation Delta (`ally_z - enemy_z`) & Choke Width Estimation
;; =============================================================================
;; Returns `(values elev-delta choke-width)` where:
;;   - `elev-delta` is `avg(ally_z) - avg(enemy_z)` (`<= -1.5` = uphill disadvantage)
;;   - `choke-width` is estimated walkable tile span perpendicular to midpoint (`#f` if
;;     no `#:pathable-fn` predicate is provided).

(define (compute-clash-elevation-and-choke ally-cluster enemy-cluster
                                           #:pathable-fn [pathable-fn #f])
  (define-values (az-cnt az-sum ax-sum ay-sum)
    (for/fold ([c 0] [zs 0.0] [xs 0.0] [ys 0.0]) ([u (in-list (or ally-cluster '()))])
      (define uz (rec-z u))
      (if uz
          (values (add1 c) (fl+ zs uz) (fl+ xs (rec-x u 0.0)) (fl+ ys (rec-y u 0.0)))
          (values c zs xs ys))))
  (define-values (ez-cnt ez-sum ex-sum ey-sum)
    (for/fold ([c 0] [zs 0.0] [xs 0.0] [ys 0.0]) ([e (in-list (or enemy-cluster '()))])
      (define ez (rec-z e))
      (if ez
          (values (add1 c) (fl+ zs ez) (fl+ xs (rec-x e 0.0)) (fl+ ys (rec-y e 0.0)))
          (values c zs xs ys))))
  (define elev-delta
    (if (and (> az-cnt 0) (> ez-cnt 0))
        (fl- (fl/ az-sum (exact->inexact az-cnt))
             (fl/ ez-sum (exact->inexact ez-cnt)))
        0.0))
  (define choke-w
    (if (and (procedure? pathable-fn)
             (pair? ally-cluster)
             (pair? enemy-cluster))
        (let* ([acx (if (> az-cnt 0)
                        (fl/ ax-sum (exact->inexact az-cnt))
                        (rec-x (car ally-cluster) 0.0))]
               [acy (if (> az-cnt 0)
                        (fl/ ay-sum (exact->inexact az-cnt))
                        (rec-y (car ally-cluster) 0.0))]
               [ecx (if (> ez-cnt 0)
                        (fl/ ex-sum (exact->inexact ez-cnt))
                        (rec-x (car enemy-cluster) 0.0))]
               [ecy (if (> ez-cnt 0)
                        (fl/ ey-sum (exact->inexact ez-cnt))
                        (rec-y (car enemy-cluster) 0.0))]
               [mx (fl* 0.5 (fl+ acx ecx))]
               [my (fl* 0.5 (fl+ acy ecy))]
               [dx (fl- ecx acx)]
               [dy (fl- ecy acy)]
               [dn (flmax 0.1 (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))]
               [pux (fl- (fl/ dy dn))]
               [puy (fl/ dx dn)])
          (define (scan-side sign)
            (let loop ([step 1] [open 0.0])
              (if (> step 8)
                  open
                  (let ([sx (fl+ mx (fl* (fl* sign (exact->inexact step)) pux))]
                        [sy (fl+ my (fl* (fl* sign (exact->inexact step)) puy))])
                    (if (pathable-fn sx sy)
                        (loop (add1 step) (fl+ open 1.0))
                        open)))))
          (fl+ 1.0 (fl+ (scan-side 1.0) (scan-side -1.0))))
        #f))
  (values elev-delta choke-w))

;; =============================================================================
;; 3. Unified Per-Step Tactical Operation Evaluator
;; =============================================================================

;; Compute minimum remaining seconds (`(0.0 .. OP-UPGRADE-SPIKE-HOLD-SEC]`, or `0.0`
;; if none) across all in-progress `OP-POWER-SPIKE-UPGRADE-SET` upgrades on completed
;; friendly structures (`orders`, `order-ability-id`, `order-ability-sym`, or `research-upgrade`).
(define (compute-in-progress-upgrade-spike-eta-sec ally-bldgs)
  (define (order-eta ab-id ab-sym prog)
    (define p (fl->safe prog -1.0))
    (cond
      [(or (fl<= p 0.0) (fl>= p SC2-BUILD-COMPLETE-PROGRESS)) 0.0]
      [else
       (define dur
         (or (and (exact-integer? ab-id)
                  (hash-ref OP-RESEARCH-ABILITY-DURATION-HT ab-id #f))
             (and (symbol? ab-sym)
                  (or (hash-ref OP-UPGRADE-SYM-DURATION-HT ab-sym #f)
                      (and (hash-has-key? OP-POWER-SPIKE-UPGRADE-SET ab-sym) 90.0)))
             #f))
       (if (and dur (fl> dur 0.0))
           (let ([eta (fl* (fl- 1.0 p) dur)])
             (if (and (fl> eta 0.0) (fl<= eta OP-UPGRADE-SPIKE-HOLD-SEC)) eta 0.0))
           0.0)]))
  (for/fold ([best 0.0]) ([b (in-list (or ally-bldgs '()))] #:when (hash? b))
    (define bp (fl->safe (hash-ref b 'build-progress 1.0) 1.0))
    (if (fl< bp SC2-BUILD-COMPLETE-PROGRESS)
        best
        (let* ([explicit-eta (fl->safe (hash-ref b 'upgrade-eta-sec 0.0) 0.0)]
               [e0 (if (and (fl> explicit-eta 0.0) (fl<= explicit-eta OP-UPGRADE-SPIKE-HOLD-SEC))
                       explicit-eta
                       0.0)]
               [ab-id (hash-ref b 'order-ability-id 0)]
               [ab-sym (or (hash-ref b 'research-upgrade #f)
                           (hash-ref b 'order-ability-sym #f))]
               [prog0 (hash-ref b 'research-progress
                                (hash-ref b 'order-progress -1.0))]
               [e1 (order-eta ab-id ab-sym prog0)]
               [ords (let ([os (hash-ref b 'orders '())]) (if (list? os) os '()))]
               [e2 (for/fold ([bo 0.0]) ([o (in-list ords)] #:when (hash? o))
                     (define oe (order-eta (hash-ref o 'ability-id 0)
                                           (hash-ref o 'ability-sym ab-sym)
                                           (hash-ref o 'progress -1.0)))
                     (if (and (fl> oe 0.0) (or (fl<= bo 0.0) (fl< oe bo))) oe bo))])
          (for/fold ([cur best]) ([cand (in-list (list e0 e1 e2))])
            (if (and (fl> cand 0.0) (or (fl<= cur 0.0) (fl< cand cur))) cand cur))))))

;; Compute minimum positive remaining seconds across in-progress Tier-3 tech roots
;; and morphs (`hive`, `ultralisk-cavern`, `lurker-den`, `greater-spire`,
;; `fleet-beacon`, `robotics-bay`, `templar-archive`, `ghost-academy`, `fusion-core`).
;; Returns `+inf.0` when no Tier-3 tech root is currently in progress.
(define (compute-t3-convergence-eta-sec ally-in-prog-bldgs #:frame [frame 0])
  (define _unused-frame frame)
  (define (morph-order-dur ab-id ab-sym)
    (cond
      [(or (eqv? ab-id 1218)
           (memq ab-sym '(hive morph-hive upgrade-to-hive)))
       71.0]
      [(or (eqv? ab-id 1220)
           (memq ab-sym '(greater-spire morph-greater-spire upgrade-to-greater-spire)))
       71.0]
      [else #f]))
  (for/fold ([best +inf.0]) ([b (in-list (if (list? ally-in-prog-bldgs) ally-in-prog-bldgs '()))]
                             #:when (hash? b))
    (define raw-sym (rec-raw-sym b))
    (define csym (op-canon-struct-sym raw-sym))
    (define dur (or (hash-ref OP-T3-TECH-ROOT-DURATION-HT raw-sym #f)
                    (hash-ref OP-T3-TECH-ROOT-DURATION-HT csym #f)))
    (define explicit-eta
      (let ([ev (or (hash-ref b 't3-eta-sec #f)
                    (hash-ref b 'eta-sec #f))])
        (and (real? ev) (not (nan? ev)) (not (infinite? ev))
             (let ([ef (exact->inexact ev)])
               (and (fl> ef 0.0) ef)))))
    (define bp (fl->safe (hash-ref b 'build-progress 1.0) 1.0))
    (define bp-eta
      (and dur
           (fl> bp 0.0)
           (fl< bp SC2-BUILD-COMPLETE-PROGRESS)
           (fl* (fl- 1.0 bp) dur)))
    (define morph-eta
      (let* ([ab-id (hash-ref b 'order-ability-id 0)]
             [ab-sym (hash-ref b 'order-ability-sym #f)]
             [prog0 (fl->safe (hash-ref b 'order-progress -1.0) -1.0)]
             [md0 (morph-order-dur ab-id ab-sym)]
             [e0 (if (and md0 (fl> prog0 0.0) (fl< prog0 SC2-BUILD-COMPLETE-PROGRESS))
                     (fl* (fl- 1.0 prog0) md0)
                     +inf.0)]
             [ords (let ([os (hash-ref b 'orders '())]) (if (list? os) os '()))])
        (for/fold ([mb e0]) ([o (in-list ords)] #:when (hash? o))
          (define md (morph-order-dur (hash-ref o 'ability-id 0)
                                      (hash-ref o 'ability-sym ab-sym)))
          (define op (fl->safe (hash-ref o 'progress -1.0) -1.0))
          (if (and md (fl> op 0.0) (fl< op SC2-BUILD-COMPLETE-PROGRESS))
              (flmin mb (fl* (fl- 1.0 op) md))
              mb))))
    (for/fold ([cur best]) ([c (in-list (list explicit-eta bp-eta morph-eta))]
                            #:when (and c (real? c) (fl> c 0.0) (fl< c +inf.0)))
      (flmin cur c))))

;; Selects the softest/least-fortified outer enemy expansion (`> 16t` from enemy main)
;; from `enemy-buildings` when no explicit `choke-redirect-xy` was provided.
(define (pick-softest-outer-enemy-expansion enemy-buildings vis-enemy-combat ex0 ey0)
  (define bldgs (if (list? enemy-buildings) enemy-buildings '()))
  (define outer-ths
    (for/list ([eb (in-list bldgs)]
               #:when (and (rec-xy? eb)
                           (memq (op-canon-struct-sym (rec-raw-sym eb)) TOWNHALL-SYMS)
                           (fl> (dist2d-fl (rec-x eb ex0) (rec-y eb ey0) ex0 ey0) 16.0)))
      eb))
  (if (null? outer-ths)
      #f
      (let-values ([(best-pt _best-sc)
                    (for/fold ([bpt #f] [bsc +inf.0]) ([th (in-list outer-ths)])
                      (define tx (rec-x th ex0))
                      (define ty (rec-y th ey0))
                      (define bldg-fort
                        (for/fold ([s 0.0]) ([eb (in-list bldgs)] #:when (rec-xy? eb))
                          (define csym (op-canon-struct-sym (rec-raw-sym eb)))
                          (if (and (memq csym ENEMY-STATIC-DEF-SYMS)
                                   (fl<= (dist2d-fl tx ty (rec-x eb 9999.0) (rec-y eb 9999.0)) 20.0))
                              (fl+ s (if (eq? csym 'planetary-fortress) 550.0 220.0))
                              s)))
                      (define siege-fort
                        (for/fold ([s 0.0]) ([e (in-list (or vis-enemy-combat '()))])
                          (define esym (rec-canon-sym e))
                          (if (and (or (memq esym ENEMY-GROUND-SIEGE-WALL-SYMS)
                                       (memq esym ENEMY-AIR-SIEGE-WALL-SYMS))
                                   (fl<= (dist2d-fl tx ty (rec-x e 9999.0) (rec-y e 9999.0)) 20.0))
                              (fl+ s 280.0)
                              s)))
                      (define exposure-bonus
                        (fl* -0.5 (dist2d-fl tx ty ex0 ey0)))
                      (define sc (fl+ (fl+ bldg-fort siege-fort) exposure-bonus))
                      (if (fl< sc bsc) (values (cons tx ty) sc) (values bpt bsc)))])
        best-pt)))

(define (normalize-owm-signals raw upg-adv-override)
  (define sig
    (cond
      [(owm-control-signals? raw) raw]
      [(or (opponent-world-summary? raw) (opponent-world-model? raw))
       (owm-build-control-signals raw
                                  #:enemy-upgrade-advantage (or upg-adv-override 0))]
      [else
       (owm-build-control-signals #f
                                  #:enemy-upgrade-advantage (or upg-adv-override 0))]))
  (if (and (real? upg-adv-override)
           (= (owm-control-signals-enemy-upgrade-advantage sig) 0)
           (not (= upg-adv-override 0)))
      (struct-copy owm-control-signals sig
                   [enemy-upgrade-advantage (inexact->exact (round upg-adv-override))])
      sig))

(define (evaluate-tactical-operation
         #:frame [frame 0]
         #:race [race 'Unknown]
         #:live-obs? [live-obs? #t]
         #:combat-units [combat-units '()]
         #:enemy-units [enemy-units '()]
         #:ally-buildings [ally-buildings '()]
         #:enemy-buildings [enemy-buildings '()]
         #:owm-signals [raw-owm-signals #f]
         #:base-x [base-x 32.5]
         #:base-y [base-y 32.5]
         #:nat-x [nat-x #f]
         #:nat-y [nat-y #f]
         #:enemy-x [enemy-x 160.5]
         #:enemy-y [enemy-y 160.5]
         #:ally-upgrades [ally-upgrades '()]
         #:enemy-upgrades [enemy-upgrades '()]
         #:enemy-upgrade-advantage [enemy-upg-adv #f]
         #:our-workers [our-workers #f]
         #:our-bases [our-bases #f]
         #:spike-eta-sec [raw-spike-eta 0.0]
         #:power-spike-active? [power-spike-arg? #f]
         #:choke-hold-active? [choke-hold-active? #f]
         #:choke-redirect-xy [choke-redirect-xy #f]
         #:enemy-turtle-posterior [raw-turtle-post 0.0]
         #:under-home-attack? [under-home-attack? #f]
         #:enemy-near-main? [enemy-near-main? #f]
         #:enemy-main-cleared? [enemy-main-cleared? #f]
         #:decisive-victory? [decisive-victory? #f]
         #:cheese-committed? [cheese-committed? #f]
         #:skip-build-order? [skip-build-order? #f]
         #:has-home-economy-base? [has-home-base? #t]
         #:pullback-active? [pullback-active? #f]
         #:supply-used [supply-used 0]
         #:combat-pred-ht [combat-pred-ht #f]
         #:locust-kite-override? [locust-kite-override? #f]
         #:locust-stand-and-clear? [locust-stand-and-clear? #f]
         #:enemy-within-22-of-any-combat? [enemy-within-22-of-any-combat? #f]
         #:pathable-fn [pathable-fn #f]
         #:fallback-pt [fallback-pt #f]
         #:mining-frontier-anchor [mining-frontier-anchor #f]
         #:ally-ths [ally-ths '()]
         #:mineral-patches [mineral-patches '()]
         #:t3-convergence-eta-sec [t3-eta-sec +inf.0]
         #:eco-horizon-ratio [eco-horizon-ratio 1.0]
         #:active-bases [active-bases 2]
         #:perception [fp #f]
         #:state [op-state #f])
  (define cur-frame (if (exact-integer? frame) frame 0))
  (when (and (tactical-op-state? op-state)
             (>= (tactical-op-state-last-frame op-state) 0)
             (or (< cur-frame (tactical-op-state-last-frame op-state))
                 (> (- cur-frame (tactical-op-state-last-frame op-state)) 1200)))
    (reset-tactical-op-state! op-state))

  ;; ---------------------------------------------------------------------------
  ;; A. Read ALL 7 Calibrated OWM Dimensions
  ;; ---------------------------------------------------------------------------
  (define owm (normalize-owm-signals raw-owm-signals enemy-upg-adv))
  ;; Dim 1: Bases & Map Control
  (define owm-conf-bases (owm-control-signals-confirmed-bases owm))
  (define owm-est-bases (max owm-conf-bases (owm-control-signals-estimated-bases owm)))
  (define owm-happy-bases (owm-control-signals-happy-expected-bases owm))
  (define owm-stopped-exp? (owm-control-signals-stopped-expanding? owm))
  (define owm-unscouted-ambig? (owm-control-signals-unscouted-expansion-ambiguity? owm))
  (define owm-early-greed? (owm-control-signals-confirmed-early-greed? owm))
  (define owm-urgent-pad (owm-control-signals-urgent-scout-pad owm))
  ;; Dim 2: Geysers & Resource Income
  (define owm-est-gases (max (owm-control-signals-confirmed-geysers owm)
                             (owm-control-signals-estimated-geysers owm)))
  (define owm-min-rate (fl->safe (owm-control-signals-est-min-rate owm) 0.0))
  (define owm-gas-rate (fl->safe (owm-control-signals-est-gas-rate owm) 0.0))
  (define owm-cum-min (fl->safe (owm-control-signals-cum-minerals-mined owm) 0.0))
  (define owm-cum-gas (fl->safe (owm-control-signals-cum-gas-mined owm) 0.0))
  ;; Dim 3: Workers & Eco Attrition
  (define owm-est-workers (owm-control-signals-estimated-workers owm))
  (define owm-workers-killed (owm-control-signals-workers-killed owm))
  ;; Dim 4: Production Throughput & Imminent Reachable Supply
  (define owm-prod-facs (max (owm-control-signals-production-facility-count owm)
                             (owm-control-signals-home-prod-count owm)))
  (define owm-imminent-sup (fl->safe (owm-control-signals-imminent-reachable-supply owm) 0.0))
  ;; Dim 5: Hidden Tech & Unaccounted Bank
  (define owm-unacc-min (fl->safe (owm-control-signals-unaccounted-minerals owm) 0.0))
  (define owm-unacc-gas (fl->safe (owm-control-signals-unaccounted-gas owm) 0.0))
  (define owm-hidden-gas-tech? (owm-control-signals-hidden-gas-tech-risk? owm))
  (define owm-1base-2gas? (owm-control-signals-enemy-1base-double-gas? owm))
  (define owm-early-pool? (owm-control-signals-early-pool-latched? owm))
  (define owm-proxy-floor (fl->safe (owm-control-signals-inferred-proxy-rush-floor owm) 0.0))
  (define owm-req-aa? (owm-control-signals-requires-anti-air? owm))
  (define owm-req-det? (owm-control-signals-requires-detection? owm))
  ;; Dim 6: Standing Army, Siege/Turtle & Free-Summon Split
  (define owm-known-sup (fl->safe (owm-control-signals-known-army-supply owm) 0.0))
  (define owm-known-val (fl->safe (owm-control-signals-known-army-value owm) 0.0))
  (define owm-bel-sup (fl->safe (owm-control-signals-believed-army-supply owm) 0.0))
  (define owm-bel-val (fl->safe (owm-control-signals-believed-army-value owm) 0.0))
  (define owm-siege-cnt (owm-control-signals-enemy-siege-or-turtle-count owm))
  (define owm-locust-wave? (owm-control-signals-locust-wave-active? owm))
  (define owm-sh-cooldown? (owm-control-signals-swarm-host-cooldown-window? owm))
  (define owm-summon-cnt (owm-control-signals-active-summon-count owm))
  (define owm-destroyed-val
    (fl+ (fl->safe (owm-control-signals-destroyed-min owm) 0.0)
         (fl* 1.5 (fl->safe (owm-control-signals-destroyed-gas owm) 0.0))))
  ;; Dim 7: Upgrades & Posture
  (define enemy-upg-adv-int (owm-control-signals-enemy-upgrade-advantage owm))
  (define ally-upg-delta (- enemy-upg-adv-int)) ;; positive = we are ahead on upgrades
  (define owm-enemy-posture (owm-control-signals-enemy-posture owm))

  ;; ---------------------------------------------------------------------------
  ;; B. Spatial Anchors, Local Cohesive Force & Home Defense Engagement Check
  ;; ---------------------------------------------------------------------------
  (define bx (fl->safe base-x 32.5))
  (define by (fl->safe base-y 32.5))
  (define nx (if (real? nat-x) (exact->inexact nat-x) bx))
  (define ny (if (real? nat-y) (exact->inexact nat-y) by))
  (define ex0 (fl->safe enemy-x 160.5))
  (define ey0 (fl->safe enemy-y 160.5))
  (define fp-ok? (frame-perception? fp))
  (define eff-ally-th-recs
    (cond
      [(and (list? ally-ths) (pair? ally-ths)) ally-ths]
      [fp-ok? (frame-perception-ally-ths fp)]
      [else
       (for/list ([b (in-list (if (list? ally-buildings) ally-buildings '()))]
                  #:when (and (rec-xy? b)
                              (memq (sc2-canonical-structure-sym (rec-raw-sym b)) TOWNHALL-SYMS)))
         b)]))
  (define own-th-pts
    (let ([src (cond
                 [fp-ok? (frame-perception-ally-ths fp)]
                 [(and (list? ally-buildings) (pair? ally-buildings)) ally-buildings]
                 [else eff-ally-th-recs])])
      (extract-owned-th-pts src bx by)))
  (define spine-anchor-pt
    (compute-active-mining-spine-anchor
     eff-ally-th-recs ex0 ey0
     #:mineral-patches mineral-patches
     #:explicit-anchor mining-frontier-anchor
     #:fallback-pt #f))
  (define eff-our-bases
    (if (and (exact-integer? our-bases) (> our-bases 0))
        our-bases
        (max 1 (length own-th-pts))))

  (define enemy-src
    (cond
      [(and (list? enemy-units) (pair? enemy-units)) enemy-units]
      [fp-ok? (frame-perception-enemy-combat-units fp)]
      [else '()]))
  (define ally-src
    (cond
      [(and (list? combat-units) (pair? combat-units)) combat-units]
      [fp-ok? (frame-perception-ally-combat-units fp)]
      [else '()]))
  (define vis-enemy-combat
    (for/list ([e (in-list enemy-src)]
               #:when (rec-combat-unit? e))
      e))
  (define vis-ally-combat
    (for/list ([u (in-list ally-src)]
               #:when (rec-combat-unit? u))
      u))
  (define total-ally-sup
    (for/fold ([s 0.0]) ([u (in-list vis-ally-combat)])
      (fl+ s (unit-sup-val u))))
  (define-values (our-ground-siege-breaker-cnt our-air-siege-breaker-cnt our-heavy-ground-breaker-wt our-sustain-breaker-cnt)
    (for/fold ([gc 0] [ac 0] [hwt 0.0] [sbc 0]) ([u (in-list vis-ally-combat)])
      (define raw-sym (rec-raw-sym u))
      (define sym (rec-canon-sym u))
      (values (if (memq sym GROUND-SIEGE-BREAKER-SYMS) (add1 gc) gc)
              (if (memq sym AIR-SIEGE-BREAKER-SYMS) (add1 ac) ac)
              (fl+ hwt (heavy-ground-siege-breaker-weight sym))
              (if (or (memq sym SUSTAIN-BREAKER-SYMS) (memq raw-sym SUSTAIN-BREAKER-SYMS))
                  (add1 sbc)
                  sbc))))

  ;; Owned-base defense perimeter (`<= 26t` immediate TH threat, `<= 38t` own-territory
  ;; clash guard, `<= 40t` home-approach Queen retention; strictly requires `(pair? own-th-pts)`
  ;; so 0-TH arenas & mid-map skirmishes never misfire!)
  (define (pt-within-owned-th-radius? px py rad)
    (and (pair? own-th-pts)
         (for/or ([tp (in-list own-th-pts)])
           (fl<= (dist2d-fl px py (car tp) (cdr tp)) rad))))
  (define (pt-near-owned-th? px py)
    (pt-within-owned-th-radius? px py OP-HOME-THREAT-RADIUS))

  ;; Loop 89P: When Layer 1 `frame-perception` is provided, short-circuit TH perimeter
  ;; scans in O(1) via precomputed 26t / 38t / 40t signals & `enemies-within-38-of-th`.
  (define th-perimeter-enemies
    (cond
      [fp-ok?
       (if (and (pair? own-th-pts) (frame-perception-enemy-near-th-26? fp))
           (for/list ([e (in-list (frame-perception-enemies-within-38-of-th fp))]
                      #:when (and (rec-combat-unit? e)
                                  (pt-near-owned-th? (rec-x e 9999.0) (rec-y e 9999.0))))
             e)
           '())]
      [else
       (for/list ([e (in-list vis-enemy-combat)]
                  #:when (pt-near-owned-th? (rec-x e 9999.0) (rec-y e 9999.0)))
         e)]))
  (define own-territory-enemies
    (cond
      [fp-ok?
       (if (and (pair? own-th-pts) (frame-perception-enemy-near-th-38? fp))
           (for/list ([e (in-list (frame-perception-enemies-within-38-of-th fp))]
                      #:when (rec-combat-unit? e))
             e)
           '())]
      [else
       (for/list ([e (in-list vis-enemy-combat)]
                  #:when (pt-within-owned-th-radius? (rec-x e 9999.0) (rec-y e 9999.0)
                                                     OP-OWN-TERRITORY-CLASH-RADIUS))
         e)]))
  (define enemy-near-home-approach?
    (cond
      [fp-ok?
       (and (pair? own-th-pts)
            (frame-perception-enemy-near-th-40? fp)
            (or (pair? own-territory-enemies)
                (for/or ([e (in-list vis-enemy-combat)])
                  (pt-within-owned-th-radius? (rec-x e 9999.0) (rec-y e 9999.0)
                                              OP-HOME-APPROACH-RADIUS))))]
      [else
       (for/or ([e (in-list vis-enemy-combat)])
         (pt-within-owned-th-radius? (rec-x e 9999.0) (rec-y e 9999.0)
                                     OP-HOME-APPROACH-RADIUS))]))
  (define any-local-clash-now?
    (and (pair? vis-enemy-combat)
         (if fp-ok?
             (let ([e-grid (frame-perception-enemy-all-grid fp)])
               (for/or ([u (in-list vis-ally-combat)])
                 (let ([ux (rec-x u 0.0)] [uy (rec-y u 0.0)])
                   (and (> (fp-grid-count-within e-grid ux uy OP-LOCAL-CLASH-RADIUS #:include-bldgs? #f) 0)
                        (for/or ([e (in-list vis-enemy-combat)])
                          (fl<= (dist2d-fl ux uy (rec-x e 9999.0) (rec-y e 9999.0))
                                OP-LOCAL-CLASH-RADIUS))))))
             (for/or ([u (in-list vis-ally-combat)])
               (let ([ux (rec-x u 0.0)] [uy (rec-y u 0.0)])
                 (for/or ([e (in-list vis-enemy-combat)])
                   (fl<= (dist2d-fl ux uy (rec-x e 9999.0) (rec-y e 9999.0))
                         OP-LOCAL-CLASH-RADIUS)))))))
  ;; Immediate home-breach threat scan (<= 32t of any owned TH): emerging Nydus Worm /
  ;; Nydus Canal, phasing Warp Prism, or hostile proxy static defense (strictly closer to
  ;; our own TH than to enemy main) triggers immediate `defend-home` recall even before
  ;; combat units unload!
  (define home-breach-threats
    (if (and (pair? own-th-pts) has-home-base? (not skip-build-order?))
        (let ([seen-ids (make-hasheqv)]
              [out '()])
          (define (check-breach-rec! rec)
            (when (and (hash? rec) (not (rec-snapshot? rec)) (rec-xy? rec))
              (define rid (hash-ref rec 'id (hash-ref rec 'tag 0)))
              (define raw (rec-raw-sym rec))
              (define canon (rec-canon-sym rec))
              (define s-canon (sc2-canonical-structure-sym raw))
              (define immediate?
                (or (memq raw OP-HOME-BREACH-IMMEDIATE-SYMS)
                    (memq canon OP-HOME-BREACH-IMMEDIATE-SYMS)
                    (memq s-canon OP-HOME-BREACH-IMMEDIATE-SYMS)))
              (define proxy-def?
                (and (not immediate?)
                     (or (memq raw OP-HOME-BREACH-PROXY-DEF-SYMS)
                         (memq canon OP-HOME-BREACH-PROXY-DEF-SYMS)
                         (memq s-canon OP-HOME-BREACH-PROXY-DEF-SYMS))))
              (when (or immediate? proxy-def?)
                (define rx (rec-x rec 9999.0))
                (define ry (rec-y rec 9999.0))
                (define d-own
                  (for/fold ([md +inf.0]) ([tp (in-list own-th-pts)])
                    (flmin md (dist2d-fl rx ry (car tp) (cdr tp)))))
                (when (and (fl<= d-own OP-HOME-BREACH-STRUCTURE-RADIUS)
                           (or immediate?
                               (fl< d-own (dist2d-fl rx ry ex0 ey0)))
                           (or (not (exact-integer? rid))
                               (<= rid 0)
                               (not (hash-has-key? seen-ids rid))))
                  (when (and (exact-integer? rid) (> rid 0))
                    (hash-set! seen-ids rid #t))
                  (set! out (cons rec out))))))
          (for ([b (in-list enemy-buildings)]) (check-breach-rec! b))
          (for ([e (in-list enemy-src)]) (check-breach-rec! e))
          (reverse out))
        '()))
  (define home-breach-detected? (pair? home-breach-threats))
  (define eff-enemy-near-main? (or enemy-near-main? home-breach-detected?))
  (define home-enemy-units
    (if home-breach-detected?
        (append home-breach-threats th-perimeter-enemies)
        th-perimeter-enemies))
  (define th-threat-active?
    (or eff-enemy-near-main? under-home-attack? (pair? home-enemy-units)))
  (define home-threat-active? th-threat-active?)

  ;; Keep base-bound macro/defense units (e.g. Queens) in `main-cluster` / `local-cluster-val`
  ;; whenever defending home, any visible enemy is `<= 40t` of an owned TH, OR any local clash
  ;; is active; ONLY exclude home Queens from cross-map `local-cohesion` clustering in pure fog!
  (define mobile-ally-combat
    (if (or home-threat-active? enemy-near-home-approach? any-local-clash-now?)
        vis-ally-combat
        (let ([mob (for/list ([u (in-list vis-ally-combat)]
                              #:unless (and (memq (rec-canon-sym u) BASE-BOUND-MACRO-COMBAT-SYMS)
                                            (pt-near-owned-th? (rec-x u 0.0) (rec-y u 0.0))))
                     u)])
          (if (pair? mob) mob vis-ally-combat))))

  ;; Local cohesive combat cluster (`<= 18t`)
  (define focus-pt
    (cond
      [(pair? th-perimeter-enemies)
       (cons (rec-x (car th-perimeter-enemies) nx) (rec-y (car th-perimeter-enemies) ny))]
      [(pair? vis-enemy-combat)
       (cons (rec-x (car vis-enemy-combat) ex0) (rec-y (car vis-enemy-combat) ey0))]
      [else #f]))
  (define-values (main-cluster main-cx main-cy local-cluster-val total-ally-val local-cohesion)
    (compute-local-combat-clusters mobile-ally-combat
                                   #:radius OP-CLUSTER-RADIUS
                                   #:focus-pt focus-pt))

  ;; Local visible enemy cluster near our main fighting cluster (`<= 22t`)
  (define local-enemy-cluster
    (if (pair? main-cluster)
        (for/list ([e (in-list vis-enemy-combat)]
                   #:when (fl<= (dist2d-fl (rec-x e 9999.0) (rec-y e 9999.0) main-cx main-cy)
                                OP-LOCAL-CLASH-RADIUS))
          e)
        '()))
  (define local-enemy-val
    (for/fold ([v 0.0]) ([e (in-list local-enemy-cluster)])
      (fl+ v (unit-res-val e))))
  ;; Include all visible enemy combat units (splitting ground-siege, deployed sieged ground-wall, Colossi, vs air-siege)
  (define-values (total-vis-enemy-val vis-enemy-ground-siege-cnt vis-enemy-air-siege-cnt vis-enemy-sieged-ground-units vis-enemy-colossus-cnt)
    (for/fold ([tv 0.0] [gsc 0] [asc 0] [sgu '()] [colc 0]) ([e (in-list vis-enemy-combat)])
      (define raw-sym (rec-raw-sym e))
      (define sym (rec-canon-sym e))
      (define deployed-ground-siege?
        (or (memq raw-sym ENEMY-DEPLOYED-GROUND-SIEGE-SYMS)
            (and (eq? sym 'siege-tank) (eq? (hash-ref e 'sieged #f) #t))))
      (values (fl+ tv (unit-res-val e))
              (if (or deployed-ground-siege? (memq sym ENEMY-GROUND-SIEGE-WALL-SYMS)) (add1 gsc) gsc)
              (if (memq sym ENEMY-AIR-SIEGE-WALL-SYMS) (add1 asc) asc)
              (if deployed-ground-siege? (cons e sgu) sgu)
              (if (eq? sym 'colossus) (add1 colc) colc))))
  (define vis-enemy-sieged-ground-wall-cnt (length vis-enemy-sieged-ground-units))
  (define vis-enemy-siege-cnt (+ vis-enemy-ground-siege-cnt vis-enemy-air-siege-cnt))
  ;; Track visible Swarm Hosts & live Locusts across `enemy-src` (including free-summon Locusts
  ;; excluded from `vis-enemy-combat`) plus OWM known counts / stateful wave drop-to-zero tracking
  ;; on `op-state` for immediate 43s Locust-cooldown counter-pushing!
  (define-values (vis-sh-cnt vis-locust-cnt)
    (for/fold ([shc 0] [lc 0]) ([e (in-list enemy-src)])
      (if (and (hash? e) (not (rec-snapshot? e)))
          (let ([raw (rec-raw-sym e)])
            (cond
              [(hash-has-key? OP-SWARM-HOST-SET raw) (values (add1 shc) lc)]
              [(hash-has-key? OP-LOCUST-SET raw) (values shc (add1 lc))]
              [else (values shc lc)]))
          (values shc lc))))
  (define owm-raw-summary
    (cond
      [(opponent-world-summary? raw-owm-signals) raw-owm-signals]
      [(opponent-world-model? raw-owm-signals) (opponent-world-model-last-summary raw-owm-signals)]
      [else #f]))
  (define owm-known-sh-cnt
    (cond
      [(opponent-world-summary? owm-raw-summary)
       (define kc (opponent-world-summary-known-unit-counts owm-raw-summary))
       (if (hash? kc)
           (+ (hash-ref kc 'swarm-host 0)
              (hash-ref kc 'swarm-host-burrowed 0)
              (hash-ref kc 'swarm-host-mp 0)
              (hash-ref kc 'swarm-host-burrowed-mp 0))
           0)]
      [(and (or owm-sh-cooldown? owm-locust-wave?)
            (= vis-enemy-sieged-ground-wall-cnt 0)
            (= vis-enemy-air-siege-cnt 0))
       owm-siege-cnt]
      [else 0]))
  (define any-live-locust-now?
    (or (> vis-locust-cnt 0)
        owm-locust-wave?
        (> owm-summon-cnt 0)
        locust-kite-override?))
  (define-values (state-sh-cnt recent-locust-drop-to-zero?)
    (let ([inferred-wave-sh (quotient (max vis-locust-cnt owm-summon-cnt) 2)])
      (if (tactical-op-state? op-state)
          (let* ([prev (hash-ref op-state-sh-cooldown-table op-state #f)]
                 [prev-sh (if (vector? prev) (vector-ref prev 0) 0)]
                 [prev-lf (if (vector? prev) (vector-ref prev 1) -1)]
                 [next-sh (max prev-sh vis-sh-cnt owm-known-sh-cnt inferred-wave-sh)]
                 [next-lf (if any-live-locust-now? cur-frame prev-lf)]
                 [dropped? (and (not any-live-locust-now?)
                                (>= next-lf 0)
                                (> cur-frame next-lf)
                                (<= (- cur-frame next-lf) OP-SH-COOLDOWN-PUNISH-FRAMES))])
            (hash-set! op-state-sh-cooldown-table op-state (vector next-sh next-lf))
            (values next-sh dropped?))
          (values (max vis-sh-cnt owm-known-sh-cnt inferred-wave-sh) #f))))
  (define eff-known-sh-cnt (max state-sh-cnt vis-sh-cnt owm-known-sh-cnt))
  (define slow-nonretreatable-army?
    (for/or ([u (in-list vis-ally-combat)])
      (and (memq (rec-canon-sym u) SLOW-FOG-COMMIT-SYMS) #t)))

  ;; Automatic upgrade-completion power-spike detection on `op-state`
  (define auto-upgrade-spike?
    (cond
      [(not (tactical-op-state? op-state)) #f]
      [else
       (define cur-u-set
         (for/seteq ([u (in-list (if (list? ally-upgrades) ally-upgrades '()))]
                     #:when (symbol? u))
           u))
       (define rec (hash-ref op-state-upgrade-table op-state #f))
       (cond
         [(not (pair? rec))
          (hash-set! op-state-upgrade-table op-state (cons cur-u-set -1))
          #f]
         [else
          (define prev-set (car rec))
          (define prev-until (cdr rec))
          (define new-upg? (> (set-count (set-subtract cur-u-set prev-set)) 0))
          (define next-until
            (if new-upg?
                (+ cur-frame OP-POWER-SPIKE-DWELL-FRAMES)
                prev-until))
          (hash-set! op-state-upgrade-table op-state (cons cur-u-set next-until))
          (and (> next-until 0) (<= cur-frame next-until))])]))
  (define eff-power-spike? (or power-spike-arg? auto-upgrade-spike?))

  (define vis-enemy-sustain-caster-cnt
    (for/fold ([sc 0]) ([e (in-list vis-enemy-combat)])
      (if (or (memq (rec-canon-sym e) ENEMY-SUSTAIN-CASTER-SYMS)
              (memq (rec-raw-sym e) ENEMY-SUSTAIN-CASTER-SYMS))
          (add1 sc)
          sc)))
  (define owm-known-sustain-caster-cnt
    (if (opponent-world-summary? owm-raw-summary)
        (let ([kc (opponent-world-summary-known-unit-counts owm-raw-summary)])
          (if (hash? kc)
              (for/sum ([s (in-list ENEMY-SUSTAIN-CASTER-SYMS)])
                (hash-ref kc s 0))
              0))
        0))
  (define eff-enemy-sustain-caster-cnt
    (max vis-enemy-sustain-caster-cnt owm-known-sustain-caster-cnt))
  ;; Detect exposed outer enemy expansion: only early greed or live under-construction
  ;; outer Town Hall (> 32t from enemy main, excluding completed standard Naturals/3rds).
  (define exposed-enemy-expand?
    (or owm-early-greed?
        (for/or ([eb (in-list (if (list? enemy-buildings) enemy-buildings '()))])
          (and (rec-xy? eb)
               (not (rec-snapshot? eb))
               (memq (sc2-canonical-structure-sym (rec-raw-sym eb)) TOWNHALL-SYMS)
               (let ([bp (hash-ref eb 'build-progress 1.0)]) ; governor-param: default complete 1.0
                 (and (real? bp) (< (exact->inexact bp) 0.99))) ; physics: incomplete Town Hall under construction
               (fl> (dist2d-fl (rec-x eb ex0) (rec-y eb ey0) ex0 ey0) 32.0))))) ; physics: >32t outer pad beyond standard natural

  ;; Detect contested-frontline enemy structure within `<= 26t` of our main cluster
  ;; on our half / midline (not deep enemy territory -> zero deep-fog surcharge!)
  (define frontline-contest-target?
    (and (pair? main-cluster)
         (for/or ([eb (in-list (if (list? enemy-buildings) enemy-buildings '()))])
           (and (rec-xy? eb)
                (not (rec-snapshot? eb))
                (let* ([ebx (rec-x eb ex0)]
                       [eby (rec-y eb ey0)]
                       [d-cl (dist2d-fl ebx eby main-cx main-cy)]
                       [d-our (dist2d-fl ebx eby bx by)]
                       [d-en (dist2d-fl ebx eby ex0 ey0)])
                  (and (fl<= d-cl 26.0)
                       (fl<= d-our (fl+ d-en 12.0))))))))

  ;; Clash elevation & choke geometry
  (define-values (elev-delta choke-width)
    (compute-clash-elevation-and-choke main-cluster local-enemy-cluster
                                       #:pathable-fn pathable-fn))
  (define uphill-disadv? (fl<= elev-delta -1.5))

  ;; Resolve Loop 87C `active-home-defense-engaged?` & own-territory clash guard
  (define home-enemy-val
    (for/fold ([v 0.0]) ([e (in-list home-enemy-units)])
      (fl+ v (unit-res-val e))))
  (define-values (home-eng-cnt home-eng-sup)
    (if (pair? home-enemy-units)
        (for/fold ([c 0] [s 0.0]) ([u (in-list vis-ally-combat)])
          (define ux (rec-x u 0.0))
          (define uy (rec-y u 0.0))
          (if (for/or ([e (in-list home-enemy-units)])
                (fl<= (dist2d-fl ux uy (rec-x e 9999.0) (rec-y e 9999.0)) OP-HOME-ENGAGED-RADIUS))
              (values (add1 c) (fl+ s (unit-sup-val u)))
              (values c s)))
        (values 0 0.0)))
  (define active-home-defense-engaged?
    (or (>= home-eng-cnt 3) (fl>= home-eng-sup 6.0)))
  ;; Any live clash inside a real owned TownHall perimeter (`<= 38t` of any owned TH)
  ;; MUST NEVER fall through to `'retreat-regroup` (prevents own-territory retreat loops
  ;; across the 26..38t home-approach band while preserving mid-map & 0-TH arena micro!).
  (define own-territory-clash?
    (and (pair? own-th-pts)
         (pair? main-cluster)
         (pair? local-enemy-cluster)
         (or (pt-within-owned-th-radius? main-cx main-cy OP-OWN-TERRITORY-CLASH-RADIUS)
             (pair? own-territory-enemies))))
  ;; Loop 89P (`#3110` Item 3): 112f (5s) recent-home-threat holdover on `tactical-op-state`
  ;; prevents fast harass (e.g. Phoenix/Zealot darting across 38t or breaking vision for 1f)
  ;; from flickering `'retreat-regroup` mid-raid; strictly clears on 0-TH Arena / frame rewind.
  (define recent-home-threat-holdover?
    (cond
      [(or (null? own-th-pts) (not has-home-base?) skip-build-order?)
       (when (tactical-op-state? op-state)
         (hash-remove! op-state-home-threat-table op-state))
       #f]
      [(not (tactical-op-state? op-state)) #f]
      [(or home-threat-active? own-territory-clash? (pair? own-territory-enemies))
       (hash-set! op-state-home-threat-table op-state cur-frame)
       #t]
      [else
       (define last-home-f (hash-ref op-state-home-threat-table op-state -1))
       (and (>= last-home-f 0)
            (>= cur-frame last-home-f)
            (< (- cur-frame last-home-f) OP-HOME-THREAT-HOLDOVER-FRAMES))]))
  (define own-territory-or-recent-home?
    (or own-territory-clash? recent-home-threat-holdover?))

  ;; ---------------------------------------------------------------------------
  ;; C. Combine All 7 OWM Dimensions + Local Cohesive Lanchester Physics
  ;; ---------------------------------------------------------------------------
  ;; Dim 4: Imminent reachable enemy reinforcements (~75 res/supply average)
  (define imminent-val (fl* 75.0 owm-imminent-sup))
  ;; Dim 5: Hidden tech / unaccounted bank buffer (bounded when army unseen)
  (define unacc-fog-buffer
    (if (and (null? local-enemy-cluster)
             (or owm-hidden-gas-tech? owm-1base-2gas? (fl>= owm-proxy-floor 0.50)))
        (flmin 900.0 (fl* 0.35 (fl+ owm-unacc-min (fl* 1.5 owm-unacc-gas))))
        0.0))
  ;; Effective threat value seen (local OR distant) + believed vs (known + imminent wave)
  (define standing-enemy-val
    (flmax total-vis-enemy-val local-enemy-val home-enemy-val owm-known-val owm-bel-val))
  (define eff-enemy-threat-val
    (if home-threat-active?
        (flmax home-enemy-val local-enemy-val)
        (fl+ (flmax standing-enemy-val (fl+ owm-known-val imminent-val))
             unacc-fog-buffer)))

  ;; Run Lanchester + terrain + choke + upgrade evaluation on already-clustered `main-cluster`
  ;; (pass `#:ally-cohesion 1.0` because `main-cluster` ALREADY excludes dispersed units > 18t!)
  (define local-pred-ht
    (cond
      [(and (pair? main-cluster) (pair? local-enemy-cluster))
       (predict-engagement-outcome
        main-cluster local-enemy-cluster
        #:ally-upgrades ally-upgrades
        #:enemy-upgrades enemy-upgrades
        #:defending-home? home-threat-active?
        #:ally-cohesion 1.0
        #:elevation-delta elev-delta
        #:choke-width choke-width
        #:upgrade-delta ally-upg-delta)]
      [(and home-threat-active? (hash? combat-pred-ht)) combat-pred-ht]
      [else #f]))

  (define upg-ratio-factor
    (expt 1.12 (flmax -3.0 (flmin 3.0 (exact->inexact ally-upg-delta)))))
  ;; `local-cluster-val` ALREADY excludes rear stragglers/rallies outside `<= 18t`;
  ;; do NOT multiply again by `(local-cohesion)^1.35` (eliminates double cohesion penalty!).
  (define fog-ratio
    (if (fl> eff-enemy-threat-val 1.0)
        (fl* (fl/ local-cluster-val eff-enemy-threat-val)
             upg-ratio-factor)
        (if (pair? main-cluster) 2.5 0.0)))
  (define eff-power-ratio
    (cond
      [(and (hash? local-pred-ht)
            (real? (hash-ref local-pred-ht 'predicted-lanchester-ratio #f)))
       (exact->inexact (hash-ref local-pred-ht 'predicted-lanchester-ratio 1.0))]
      [else fog-ratio]))

  ;; Dynamic commit threshold shaped continuously by OWM Dims 1-7
  (define high-gas-tech-opp?
    (or (and (fl> owm-min-rate 1.0) (fl>= (fl/ owm-gas-rate owm-min-rate) 0.35))
        (and (fl> owm-cum-min 1.0) (fl>= (fl/ owm-cum-gas owm-cum-min) 0.35))
        (>= owm-est-gases 4)))
  (define worker-delta
    (if (and (exact-integer? our-workers) (> owm-est-workers 0))
        (- our-workers owm-est-workers)
        0))
  (define owm-initialized?
    (or (fl> owm-cum-min 0.0) (> owm-est-workers 0) (fl> owm-bel-val 0.0)))
  (define eco-lead?
    (and owm-initialized?
         (or (>= worker-delta 8)
             (> eff-our-bases owm-est-bases)
             (and (>= owm-workers-killed 8) (fl> owm-destroyed-val 600.0)))))
  ;; Confirm economic deficit from confirmed enemy bases (never blind 1-base fog priors)
  (define eco-behind?
    (or (>= (- owm-conf-bases eff-our-bases) 2)
        (and (>= eff-our-bases 2) (<= worker-delta -16))))
  (define enemy-stopped-behind-happy?
    (or owm-stopped-exp? (< owm-est-bases owm-happy-bases)))
  (define enemy-aggressive-posture?
    (memq owm-enemy-posture '(AllIn Rush Cheese Aggressive TimingPush)))
  (define turtle-post (fl->safe raw-turtle-post 0.0))
  (define eff-enemy-siege-cnt (max owm-siege-cnt vis-enemy-siege-cnt))
  (define critical-mass-army?
    (fl>= total-ally-sup (fl* 0.30 (exact->inexact SC2-MAX-SUPPLY))))
  (define enemy-fortified?
    (or (>= eff-enemy-siege-cnt 3)
        (fl>= turtle-post 0.45)
        choke-hold-active?))
  (define prod-surge-pressure?
    (or (>= owm-prod-facs 5)
        (fl>= owm-imminent-sup 10.0)
        owm-early-pool?))

  ;; Match air-siege breakers (Corruptor/Viking/VoidRay/Carrier/Tempest/Viper/Thor)
  ;; strictly against air-siege walls (Tempest/BroodLord) and ground-siege breakers
  ;; against ground-siege walls (Tanks/Lurkers/Liberator-AG). Ground-only units and
  ;; 6-range Hydralisks never count toward anti-air-siege parity.
  (define air-siege-dominant?
    (or (and (> vis-enemy-air-siege-cnt 0) (= vis-enemy-ground-siege-cnt 0))
        (and (= vis-enemy-siege-cnt 0) owm-req-aa?)))
  ;; Tall Colossi are targetable by anti-air siege breakers (`Viking`/`Corruptor`/`VoidRay`/`Tempest`)
  (define eff-ground-breaker-cnt
    (if (> vis-enemy-colossus-cnt 0)
        (+ our-ground-siege-breaker-cnt our-air-siege-breaker-cnt)
        our-ground-siege-breaker-cnt))
  (define eff-heavy-ground-breaker-wt
    (if (> vis-enemy-colossus-cnt 0)
        (fl+ our-heavy-ground-breaker-wt
             (fl* 1.25 (exact->inexact our-air-siege-breaker-cnt))) ; physics: air-to-air weapons outrange/snipe tall Colossi
        our-heavy-ground-breaker-wt))
  (define our-siege-breaker-cnt
    (cond
      [(and (> vis-enemy-air-siege-cnt 0) (> vis-enemy-ground-siege-cnt 0))
       (+ our-ground-siege-breaker-cnt our-air-siege-breaker-cnt)]
      [air-siege-dominant?
       our-air-siege-breaker-cnt]
      [else
       eff-ground-breaker-cnt]))
  (define eff-air-siege-cnt
    (if air-siege-dominant? eff-enemy-siege-cnt vis-enemy-air-siege-cnt))
  (define air-siege-parity-met?
    (and (>= our-air-siege-breaker-cnt 3)
         (>= our-air-siege-breaker-cnt
             (inexact->exact (ceiling (fl* 0.65 (exact->inexact eff-air-siege-cnt)))))))
  (define siege-parity-met?
    (cond
      [(and (> vis-enemy-air-siege-cnt 0) (> vis-enemy-ground-siege-cnt 0))
       (and (>= eff-ground-breaker-cnt
                (inexact->exact (ceiling (fl* 0.65 (exact->inexact vis-enemy-ground-siege-cnt)))))
            (>= our-air-siege-breaker-cnt
                (inexact->exact (ceiling (fl* 0.65 (exact->inexact vis-enemy-air-siege-cnt))))))]
      [air-siege-dominant?
       air-siege-parity-met?]
      [else
       (and (>= our-siege-breaker-cnt 3)
            (>= our-siege-breaker-cnt
                (inexact->exact (ceiling (fl* 0.65 (exact->inexact eff-enemy-siege-cnt))))))]))
  ;; Air-siege walls (`>= 3` Tempests/Brood Lords without true air-siege breaker parity)
  ;; always hold/rotate to stage a massed anti-air volley instead of trickling ground units
  ;; into 14-range cliff fire; deployed ground siege-walls (`>= 4` live `siege-tank-sieged`/
  ;; `lurker-burrowed`/`liberator-ag`, `>= 4` at low win prob `< 0.45`, or `>= 8` known siege)
  ;; hold/contain outside Tank `13t` range unless heavy siege-breaker parity is met or our
  ;; force holds an overwhelming `>= 2.20x` advantage!
  (define combat-win-prob
    (and (hash? combat-pred-ht)
         (real? (hash-ref combat-pred-ht 'win-prob #f))
         (exact->inexact (hash-ref combat-pred-ht 'win-prob 1.0))))
  (define low-win-prob-siege?
    (and (flonum? combat-win-prob) (fl< combat-win-prob 0.45)))
  (define eff-ground-siege-cnt
    (if air-siege-dominant?
        vis-enemy-ground-siege-cnt
        (max vis-enemy-sieged-ground-wall-cnt eff-enemy-siege-cnt)))
  (define ground-siege-parity-met?
    (and (fl>= eff-heavy-ground-breaker-wt 3.0)
         (fl>= eff-heavy-ground-breaker-wt
               (fl* 0.65 (exact->inexact (max 1 eff-ground-siege-cnt))))))
  (define unanswered-air-siege-wall?
    (and (>= eff-air-siege-cnt 3)
         (not air-siege-parity-met?)))
  ;; Locust-cooldown counter-push (`>= 4` known Swarm Hosts, live enemy Locusts dropped to `0`
  ;; during the 43s Spawn Locusts cooldown window): trigger immediate counter-push or flanking
  ;; strike while Swarm Hosts have 0 DPS rather than holding passively at home!
  (define sh-cooldown-counter-push?
    (and live-obs?
         (>= eff-known-sh-cnt 4)
         (not any-live-locust-now?)
         (or owm-sh-cooldown?
             recent-locust-drop-to-zero?
             (>= vis-sh-cnt 4))
         (pair? main-cluster)
         (fl>= total-ally-sup 12.0)
         (not home-threat-active?)
         (not unanswered-air-siege-wall?)
         (< vis-enemy-sieged-ground-wall-cnt 4)
         (fl>= eff-power-ratio 0.45)))
  (define unanswered-ground-siege-wall?
    (and (not air-siege-dominant?)
         (not ground-siege-parity-met?)
         (or (>= vis-enemy-sieged-ground-wall-cnt 4)
             (and (not sh-cooldown-counter-push?)
                  (or (and (>= eff-ground-siege-cnt 4) low-win-prob-siege?)
                      (and (>= eff-ground-siege-cnt 8) (fl< eff-power-ratio 1.18)))))))
  (define heavy-unanswered-siege?
    (or unanswered-air-siege-wall?
        unanswered-ground-siege-wall?
        (and (>= eff-enemy-siege-cnt 6)
             (not siege-parity-met?))))
  (define critical-mass-fortified-bypass?
    (and critical-mass-army?
         (cond
           [unanswered-air-siege-wall?
            (and (> our-air-siege-breaker-cnt 0)
                 (fl>= total-ally-sup (fl* 0.525 (exact->inexact SC2-MAX-SUPPLY))))]
           [unanswered-ground-siege-wall?
            ;; Never frontal-charge `>= 4` unanswered sieged Tanks on raw supply or `1.18x` alone;
            ;; require overwhelming `>= 2.20x` advantage!
            (fl>= eff-power-ratio 2.20)]
           [else
            (or (not heavy-unanswered-siege?)
                (fl>= total-ally-sup (fl* 0.525 (exact->inexact SC2-MAX-SUPPLY)))
                (fl>= eff-power-ratio 1.18))])))

  (define home-38t-under-attack?
    (or home-threat-active?
        own-territory-or-recent-home?
        (pair? own-territory-enemies)))

  (define (unit-ehp-val u)
    (define raw-hp (and (hash? u) (hash-ref u 'hp (hash-ref u 'health #f))))
    (if (and (real? raw-hp) (not (nan? raw-hp)) (not (infinite? raw-hp)))
        (let ([sh (fl->safe (hash-ref u 'shields (hash-ref u 'shield 0.0)) 0.0)])
          (flmax 1.0 (fl+ (exact->inexact raw-hp) (flmax 0.0 sh))))
        (unit-res-val u)))

  (define total-ally-ehp
    (for/fold ([s 0.0]) ([u (in-list vis-ally-combat)])
      (fl+ s (unit-ehp-val u))))
  (define vis-enemy-ehp
    (for/fold ([s 0.0]) ([e (in-list vis-enemy-combat)])
      (fl+ s (unit-ehp-val e))))
  (define ally-enemy-ehp-ratio
    (cond
      [(and (pair? vis-enemy-combat)
            (fl> vis-enemy-ehp 0.0)
            (fl<= eff-enemy-threat-val (fl* 1.25 (flmax 1.0 total-vis-enemy-val))))
       (fl* (fl/ total-ally-ehp vis-enemy-ehp) upg-ratio-factor)]
      [(fl> eff-enemy-threat-val 1.0)
       (fl* (fl/ total-ally-val eff-enemy-threat-val) upg-ratio-factor)]
      [(and (hash? combat-pred-ht)
            (real? (hash-ref combat-pred-ht 'ally-ehp #f))
            (real? (hash-ref combat-pred-ht 'enemy-ehp #f))
            (fl> (fl->safe (hash-ref combat-pred-ht 'enemy-ehp 0.0) 0.0) 0.0))
       (fl/ (fl->safe (hash-ref combat-pred-ht 'ally-ehp 1.0) 1.0)
            (fl->safe (hash-ref combat-pred-ht 'enemy-ehp 1.0) 1.0))]
      [(pair? vis-ally-combat) 2.5]
      [else 0.0]))

  (define raw-sup-fl (fl->safe supply-used 0.0))
  (define est-worker-sup
    (if (and (real? our-workers) (fl> (fl->safe our-workers 0.0) 0.0))
        (fl->safe our-workers 0.0)
        0.0))
  (define eff-ally-supply
    (if (fl> raw-sup-fl 0.0)
        raw-sup-fl
        (fl+ total-ally-sup est-worker-sup)))

  (define eff-t3-eta-sec
    (cond
      [(not t3-eta-sec) +inf.0]
      [(and (real? t3-eta-sec) (not (nan? t3-eta-sec)) (not (infinite? t3-eta-sec)))
       (exact->inexact t3-eta-sec)]
      [else
       (compute-t3-convergence-eta-sec ally-buildings #:frame cur-frame)]))

  (define t3-convergence-hold?
    (and live-obs?
         (not skip-build-order?)
         (not cheese-committed?)
         has-home-base?
         (not enemy-main-cleared?)
         (not decisive-victory?)
         (fl>= eff-ally-supply OP-T3-CONVERGENCE-MIN-SUPPLY) ; pro-data: 135-190 supply T3 valley
         (fl<= eff-ally-supply OP-T3-CONVERGENCE-MAX-SUPPLY) ; pro-data: 135-190 supply T3 valley
         (fl> eff-t3-eta-sec 0.0)
         (fl<= eff-t3-eta-sec OP-T3-CONVERGENCE-WINDOW-SEC) ; pro-data: <=30s T3 tech-root convergence window
         (not home-38t-under-attack?)
         (fl< ally-enemy-ehp-ratio OP-T3-CONVERGENCE-CRUSH-RATIO)))

  (define eff-eco-ratio (fl->safe eco-horizon-ratio 1.0))
  (define eff-active-bases
    (max 0 (inexact->exact (round (fl->safe active-bases 2.0)))))
  (define split-map-endgame?
    (and live-obs?
         (not skip-build-order?)
         (not cheese-committed?)
         has-home-base?
         (not enemy-main-cleared?)
         (not decisive-victory?)
         (or (>= eff-active-bases OP-SPLIT-MAP-MIN-BASES)
             (>= cur-frame OP-SPLIT-MAP-MIN-FRAME)))) ; pro-data: >=4 bases or >=10:00 split-map
  (define split-map-eco-ahead?
    (and split-map-endgame?
         (fl>= eff-eco-ratio OP-ECO-LEAD-HORIZON-RATIO)))
  (define split-map-eco-lead-hold?
    (and split-map-eco-ahead?
         (not home-38t-under-attack?)
         (or (pair? vis-enemy-combat) (fl> eff-enemy-threat-val 200.0))
         (fl< ally-enemy-ehp-ratio OP-ECO-LEAD-SUPERIORITY-RATIO)))
  (define split-map-eco-behind?
    (and split-map-endgame?
         (fl<= eff-eco-ratio OP-ECO-BEHIND-HORIZON-RATIO)
         (fl>= eff-ally-supply OP-ECO-BEHIND-MIN-SUPPLY)))
  (define split-map-anti-starvation-commit?
    (and split-map-eco-behind?
         (not home-38t-under-attack?)
         (not t3-convergence-hold?)
         (fl>= ally-enemy-ehp-ratio OP-ECO-BEHIND-COMMIT-RATIO)))

  (define enemy-high-sustain-ball?
    (and (>= eff-enemy-sustain-caster-cnt 8) ; pro-data: >=8 Queens/Infestors/Vipers mass sustain ball
         (< vis-enemy-air-siege-cnt 2) ; physics: ground sustain ball rather than capital-air fleet
         (< our-sustain-breaker-cnt 3))) ; physics: <3 splash/EMP/burst breakers to out-DPS Transfuse

  (define base-commit-thresh
    (let* ([t0 0.95]
           ;; Dim 1: Stopped expanding -> expect all-in; greed/exposed/frontline -> contest
           [t1 (cond [exposed-enemy-expand? (fl- t0 0.12)]
                     [frontline-contest-target? (fl- t0 0.15)]
                     [enemy-stopped-behind-happy? (fl+ t0 0.08)]
                     [else t0])]
           ;; Dim 2 & 3: High-gas tech / eco lead (only when behind in army < 1.0!) -> play solid;
           ;;            confirmed eco behind -> force tempo; never hesitate when ahead in army!
           [t2 (fl+ t1
                    (fl+ (if high-gas-tech-opp? 0.05 0.0)
                         (cond [(and eco-lead? (fl< eff-power-ratio 1.0)) 0.08]
                               [eco-behind? -0.14]
                               [else 0.0])))]
           ;; Dim 4 & 5: Heavy production / hidden tech / slow sub-parity blind-fog risk
           [t3 (fl+ t2
                    (fl+ (if prod-surge-pressure? 0.05 0.0)
                         (fl+ (if (or owm-hidden-gas-tech? owm-req-aa?) 0.06 0.0)
                              (if (and (null? vis-enemy-combat)
                                       slow-nonretreatable-army?
                                       (fl< eff-power-ratio 1.05)
                                       (not eff-power-spike?)
                                       (not frontline-contest-target?))
                                  0.08
                                  0.0))))]
           ;; Dim 6: Siege/turtle or high-sustain caster ball requires breaker parity or critical mass;
           ;;        SH cooldown opens punish
           [t4 (fl+ t3
                    (fl+ (if enemy-high-sustain-ball? 0.18 0.0) ; physics: +0.18 Transfuse/sustain heal surcharge without splash/EMP
                         (cond [owm-sh-cooldown? -0.20]
                               [critical-mass-fortified-bypass? 0.0]
                               [(and enemy-fortified? siege-parity-met?) 0.0]
                               [(and enemy-fortified? (< our-siege-breaker-cnt 2)) 0.18]
                               [enemy-fortified? 0.06]
                               [else 0.0])))]
           ;; Dim 7: Upgrade timing / active power spike & aggressive enemy posture
           [t5 (fl+ t4
                    (fl+ (cond [eff-power-spike? -0.14]
                               [(>= ally-upg-delta 1) -0.12]
                               [(<= ally-upg-delta -1) 0.12]
                               [else 0.0])
                         (if enemy-aggressive-posture? 0.06 0.0)))]
           ;; Split-map economic-horizon asymmetry adjustment
           [t6 (cond
                 [split-map-eco-ahead?
                  (fl+ t5 OP-ECO-LEAD-COMMIT-SURCHARGE)] ; pro-data: split-map resource-leader choke discipline
                 [split-map-eco-behind?
                  (flmin t5 OP-ECO-BEHIND-COMMIT-RATIO)]
                 [else t5])]
           ;; Prevent penalty stacking from locking midgame armies in passive hold:
           ;; non-fortified capped at 1.12; fortified or unanswered high-sustain ball at 1.22;
           ;; split-map resource leader raises ceiling to 1.35.
           [raw-max-thresh (if (or enemy-high-sustain-ball?
                                   (and enemy-fortified?
                                        (not critical-mass-fortified-bypass?)
                                        (not siege-parity-met?)))
                               1.22
                               1.12)]
           [max-thresh (if split-map-eco-ahead?
                           (flmax raw-max-thresh OP-ECO-LEAD-SUPERIORITY-RATIO)
                           raw-max-thresh)]
           ;; Prevent negative discount stacking from suiciding sub-parity armies into >=1200 standing forces
           [min-commit-floor
            (if (and (fl>= standing-enemy-val 1200.0) ; pro-data: >=1200 midgame standing enemy army floor
                     (not owm-sh-cooldown?)
                     (not sh-cooldown-counter-push?)
                     (not split-map-anti-starvation-commit?)
                     (not frontline-contest-target?))
                (if eff-power-spike? 0.84 0.90) ; physics: Lanchester parity floor (0.84 active spike / 0.90 standard)
                0.65)]) ; governor-param: baseline empty/small-skirmish commit floor
      (flmax min-commit-floor (flmin max-thresh t6))))

  ;; Cap retreat threshold cleanly at 0.78 so even/winning fights never trigger `'retreat-regroup`
  (define retreat-thresh (flmax 0.50 (flmin 0.78 (fl- base-commit-thresh 0.25))))
  (define bldg-upg-spike-eta (compute-in-progress-upgrade-spike-eta-sec ally-buildings))
  (define raw-eta-fl (flmax 0.0 (fl->safe raw-spike-eta 0.0)))
  (define spike-eta
    (cond
      [(and (fl> raw-eta-fl 0.0) (fl> bldg-upg-spike-eta 0.0))
       (flmin raw-eta-fl bldg-upg-spike-eta)]
      [(fl> raw-eta-fl 0.0) raw-eta-fl]
      [else bldg-upg-spike-eta]))
  (define upgrade-spike-imminent?
    (and (fl> bldg-upg-spike-eta 0.0)
         (fl<= bldg-upg-spike-eta OP-UPGRADE-SPIKE-HOLD-SEC)))
  ;; Only small early 2-base flagship tech timings (`< 12%` max supply, empty local map)
  ;; wait above parity on building addons; completing `OP-POWER-SPIKE-UPGRADE-SET` upgrades
  ;; (`<= 20s` remaining on Stim/Shield/Charge/Blink/Lance/+1) stage cleanly in `'pre-arc-hold`
  ;; below 1.35x before launching a synchronized `'commit-push` on completion!
  (define early-flagship-spike-wait?
    (and (null? local-enemy-cluster)
         (<= eff-our-bases 2)
         (fl< total-ally-sup (fl* 0.12 (exact->inexact SC2-MAX-SUPPLY)))))
  (define waiting-for-spike?
    (and (fl> spike-eta 0.0)
         (fl<= spike-eta OP-SPIKE-WINDOW-SEC)
         (not home-threat-active?)
         (not owm-sh-cooldown?)
         (or (and upgrade-spike-imminent?
                  (null? local-enemy-cluster)
                  (fl< eff-power-ratio 1.35))
             (fl< eff-power-ratio (if early-flagship-spike-wait? 2.50 1.05)))))
  (define uphill-brake-active?
    (and uphill-disadv?
         (not th-threat-active?)
         (fl< eff-power-ratio 1.50)))
  ;; Relax `dispersed-army?` whenever our main cohesive cluster ALREADY beats the enemy
  ;; threat (or holds critical mass), so multi-base rallies never stall a winning push!
  (define main-cluster-beats-threat?
    (or critical-mass-fortified-bypass?
        (and (fl> eff-enemy-threat-val 200.0)
             (fl>= local-cluster-val (fl* eff-enemy-threat-val base-commit-thresh)))))
  (define dispersed-army?
    (and (>= (length mobile-ally-combat) 4)
         (fl< local-cohesion 0.65)
         (null? local-enemy-cluster)
         (not main-cluster-beats-threat?)))
  ;; Never trigger `'retreat-regroup` for Locust waves inside our `38t` owned-TH perimeter
  ;; (fixes Protoss `ownRet` vs Swarm Host Locusts diving into our Natural/3rd while preserving
  ;; mid-map & 0-TH arena Locust kiting!).
  (define main-in-own-territory?
    (and (pair? own-th-pts)
         (pair? main-cluster)
         (pt-within-owned-th-radius? main-cx main-cy OP-OWN-TERRITORY-CLASH-RADIUS)))
  ;; Rolling 6s (`134f`) > 2.0x cost-loss `'retreat-regroup` circuit-breaker:
  ;; Halts single-file mid-map drip-feed attrition when losing >= 350 value at > 2.0x
  ;; enemy losses over 6.0s. Strictly NEVER fires on winning pushes (`>= 1.05x` unless
  ;; bleeding into an unanswered siege wall), never re-latches on fleeing losses
  ;; (`not already-latched?` + 9.0s post-latch refractory), excludes morphing cocoons /
  ;; burrowed units / loaded transport cargo from `raw-ally-died`, and never fires on
  ;; own-territory (`<= 38t`) defense, home threats, routed enemies, or 0-TH arenas!
  (define attrition-circuit-breaker-active?
    (and (tactical-op-state? op-state)
         live-obs?
         (not skip-build-order?)
         (not cheese-committed?)
         has-home-base?
         (pair? own-th-pts)
         (let* ([cur-ally-tags
                 (for/hasheqv ([u (in-list vis-ally-combat)]
                               #:when (and (hash? u)
                                           (exact-integer? (hash-ref u 'id #f))
                                           (> (hash-ref u 'id) 0)
                                           (not (free-summon-unit-sym? (rec-canon-sym u)))))
                   (values (hash-ref u 'id) (unit-res-val u)))]
                ;; Collect all living ally IDs (incl. morphing cocoons, burrowed units, buildings,
                ;; and explicit loaded transport passengers) plus untagged transport cargo space
                ;; so morphs (`ravager-cocoon`, `baneling-cocoon`, `lurker-egg`) and Medivac/Prism
                ;; pickups are NEVER miscounted as combat deaths!
                [all-live-ally-ids (make-hasheqv)]
                [seen-transport-ids (make-hasheqv)]
                [cur-untagged-cargo-space 0.0]
                [_scan-live
                 (let ([record-transport-cargo!
                        (lambda (u)
                          (when (hash? u)
                            (define tid (hash-ref u 'id (hash-ref u 'tag 0)))
                            (when (and (exact-integer? tid) (> tid 0))
                              (hash-set! all-live-ally-ids tid #t))
                            (define raw-pax (or (hash-ref u 'passengers #f) (hash-ref u 'cargo-tags #f)))
                            (define tagged-pax-cnt 0)
                            (when (list? raw-pax)
                              (for ([p (in-list raw-pax)])
                                (define pid
                                  (cond
                                    [(exact-integer? p) p]
                                    [(hash? p) (hash-ref p 'id (hash-ref p 'tag 0))]
                                    [else 0]))
                                (when (and (exact-integer? pid) (> pid 0))
                                  (hash-set! all-live-ally-ids pid #t)
                                  (set! tagged-pax-cnt (add1 tagged-pax-cnt)))))
                            (define cspace (fl->safe (hash-ref u 'cargo-space-taken 0.0) 0.0))
                            (when (and (fl> cspace 0.0)
                                       (= tagged-pax-cnt 0)
                                       (or (not (exact-integer? tid))
                                           (<= tid 0)
                                           (not (hash-has-key? seen-transport-ids tid))))
                              (when (and (exact-integer? tid) (> tid 0))
                                (hash-set! seen-transport-ids tid #t))
                              (set! cur-untagged-cargo-space (fl+ cur-untagged-cargo-space cspace)))))])
                   (for ([u (in-list ally-src)]) (record-transport-cargo! u))
                   (for ([b (in-list ally-buildings)]) (record-transport-cargo! b))
                   (when fp-ok?
                     (for ([tr (in-list (frame-perception-ally-transports fp))])
                       (record-transport-cargo! tr))))]
                [prev-rec (hash-ref op-state-attrition-table op-state #f)]
                [prev-samples (if (vector? prev-rec) (vector-ref prev-rec 0) '())]
                [prev-tags (if (vector? prev-rec) (vector-ref prev-rec 1) #f)]
                [prev-dest (if (vector? prev-rec) (vector-ref prev-rec 2) owm-destroyed-val)]
                [prev-latch (if (vector? prev-rec) (vector-ref prev-rec 3) -99999)]
                [prev-f (if (vector? prev-rec) (vector-ref prev-rec 4) -1)]
                [prev-refractory
                 (if (and (vector? prev-rec) (>= (vector-length prev-rec) 6))
                     (vector-ref prev-rec 5)
                     -99999)]
                [prev-untagged-cargo
                 (if (and (vector? prev-rec) (>= (vector-length prev-rec) 7))
                     (vector-ref prev-rec 6)
                     cur-untagged-cargo-space)]
                [already-latched? (< cur-frame prev-latch)]
                [in-refractory? (< cur-frame prev-refractory)]
                [step-valid? (and (hash? prev-tags)
                                  (>= prev-f 0)
                                  (> cur-frame prev-f)
                                  (<= (- cur-frame prev-f) OP-ATTRITION-WINDOW-FRAMES))]
                [cargo-val-delta
                 (if step-valid?
                     (fl* OP-ATTRITION-CARGO-UNIT-VAL
                          (flmax 0.0 (fl- cur-untagged-cargo-space prev-untagged-cargo)))
                     0.0)]
                [raw-ally-died
                 (if (and step-valid? (not already-latched?))
                     (flmax 0.0
                            (fl- (for/fold ([s 0.0]) ([(tid tval) (in-hash prev-tags)])
                                   (if (or (hash-has-key? cur-ally-tags tid)
                                           (hash-has-key? all-live-ally-ids tid)
                                           (and fp-ok? (fp-ally-unit-by-tag fp tid)))
                                       s
                                       (fl+ s tval)))
                                 cargo-val-delta))
                     0.0)]
                [enemy-died
                 (if step-valid?
                     (flmax 0.0 (fl- owm-destroyed-val prev-dest))
                     0.0)]
                [pruned
                 (if already-latched?
                     '()
                     (for/list ([smp (in-list prev-samples)]
                                #:when (and (vector? smp)
                                            (<= (- cur-frame (vector-ref smp 0)) OP-ATTRITION-WINDOW-FRAMES)))
                       smp))]
                [samples
                 (if (and (not already-latched?)
                          (or (fl> raw-ally-died 0.0) (fl> enemy-died 0.0)))
                     (cons (vector cur-frame raw-ally-died enemy-died) pruned)
                     pruned)]
                [win-ally-lost
                 (for/fold ([s 0.0]) ([smp (in-list samples)]) (fl+ s (vector-ref smp 1)))]
                [win-enemy-lost
                 (for/fold ([s 0.0]) ([smp (in-list samples)]) (fl+ s (vector-ref smp 2)))]
                [trip-now?
                 (and (not already-latched?)
                      (not in-refractory?)
                      (pair? local-enemy-cluster)
                      (fl>= local-enemy-val 200.0)
                      (or (fl< eff-power-ratio OP-ATTRITION-MAX-POWER-RATIO)
                          unanswered-ground-siege-wall?
                          unanswered-air-siege-wall?)
                      (fl>= win-ally-lost OP-ATTRITION-MIN-LOSS-VAL)
                      (fl> win-ally-lost (fl* OP-ATTRITION-LOSS-RATIO (flmax 50.0 win-enemy-lost))))]
                [next-latch
                 (if trip-now?
                     (+ cur-frame OP-ATTRITION-LATCH-FRAMES)
                     prev-latch)]
                [next-refractory
                 (if trip-now?
                     (+ cur-frame OP-ATTRITION-LATCH-FRAMES OP-ATTRITION-REFRACTORY-FRAMES)
                     prev-refractory)]
                [stored-samples (if trip-now? '() samples)])
           (hash-set! op-state-attrition-table op-state
                      (vector stored-samples cur-ally-tags owm-destroyed-val next-latch cur-frame
                              next-refractory cur-untagged-cargo-space))
           (and (< cur-frame next-latch)
                (pair? local-enemy-cluster)
                (fl>= local-enemy-val 200.0)
                (not enemy-near-main?)
                (not home-threat-active?)
                (not own-territory-or-recent-home?)
                (not main-in-own-territory?)))))
  (define locust-kite-now?
    (and owm-locust-wave?
         (>= owm-summon-cnt 6)
         (not locust-stand-and-clear?)
         (not enemy-near-main?)
         (not home-threat-active?)
         (not own-territory-or-recent-home?)
         (not main-in-own-territory?)))
  (define valid-redirect-pt
    (and (pair? choke-redirect-xy)
         (real? (car choke-redirect-xy))
         (real? (cdr choke-redirect-xy))
         (cons (exact->inexact (car choke-redirect-xy))
               (exact->inexact (cdr choke-redirect-xy)))))

  ;; Mid-Map Vanguard Convergence signals: measure 22t mobile combat value cohesion around
  ;; the ally combat centroid, forward vanguard 22t force, and visible enemies within 26t.
  (define-values (mob-wx mob-wy mob-tot-val)
    (for/fold ([wx 0.0] [wy 0.0] [tv 0.0]) ([u (in-list mobile-ally-combat)])
      (define v (unit-res-val u))
      (values (fl+ wx (fl* v (rec-x u bx)))
              (fl+ wy (fl* v (rec-y u by)))
              (fl+ tv v))))
  (define ally-combat-cx
    (if (fl> mob-tot-val 0.0) (fl/ mob-wx mob-tot-val) main-cx))
  (define ally-combat-cy
    (if (fl> mob-tot-val 0.0) (fl/ mob-wy mob-tot-val) main-cy))
  (define centroid-22t-val
    (if (fl> mob-tot-val 0.0)
        (for/fold ([s 0.0]) ([u (in-list mobile-ally-combat)])
          (if (fl<= (dist2d-fl (rec-x u 0.0) (rec-y u 0.0) ally-combat-cx ally-combat-cy)
                    OP-LOCAL-CLASH-RADIUS) ; pro-data: 22t local clash force radius
              (fl+ s (unit-res-val u))
              s))
        0.0))
  (define main-cluster-22t-val
    (if (and (pair? main-cluster) (fl> mob-tot-val 0.0))
        (for/fold ([s 0.0]) ([u (in-list mobile-ally-combat)])
          (if (fl<= (dist2d-fl (rec-x u 0.0) (rec-y u 0.0) main-cx main-cy)
                    OP-LOCAL-CLASH-RADIUS)
              (fl+ s (unit-res-val u))
              s))
        centroid-22t-val))
  (define vanguard-cohesion-22t-ratio
    (if (fl> mob-tot-val 0.0)
        (flmin (fl/ centroid-22t-val mob-tot-val)
               (fl/ main-cluster-22t-val mob-tot-val))
        1.0))
  (define push-target-x (if valid-redirect-pt (car valid-redirect-pt) ex0))
  (define push-target-y (if valid-redirect-pt (cdr valid-redirect-pt) ey0))
  (define dist-to-push-target
    (dist2d-fl ally-combat-cx ally-combat-cy push-target-x push-target-y))
  (define-values (vanguard-cx vanguard-cy vanguard-22t-val nearby-vanguard-enemies nearby-vanguard-enemy-val)
    (if (and (pair? mobile-ally-combat) (pair? vis-enemy-combat))
        (let* ([lead-u
                (argmin (lambda (u)
                          (define ux0 (rec-x u bx))
                          (define uy0 (rec-y u by))
                          (for/fold ([md (dist2d-fl ux0 uy0 push-target-x push-target-y)])
                                    ([e (in-list vis-enemy-combat)])
                            (flmin md (dist2d-fl ux0 uy0 (rec-x e ex0) (rec-y e ey0)))))
                        mobile-ally-combat)]
               [lx (rec-x lead-u ally-combat-cx)]
               [ly (rec-y lead-u ally-combat-cy)]
               [vg-seed
                (let-values ([(swx swy sw)
                              (for/fold ([wx 0.0] [wy 0.0] [tw 0.0]) ([u (in-list mobile-ally-combat)])
                                (define ux0 (rec-x u lx))
                                (define uy0 (rec-y u ly))
                                (if (fl<= (dist2d-fl ux0 uy0 lx ly) 14.0)
                                    (let ([v (unit-res-val u)])
                                      (values (fl+ wx (fl* v ux0)) (fl+ wy (fl* v uy0)) (fl+ tw v)))
                                    (values wx wy tw)))])
                  (if (fl> sw 0.0)
                      (cons (fl/ swx sw) (fl/ swy sw))
                      (cons lx ly)))]
               [vcx (car vg-seed)]
               [vcy (cdr vg-seed)]
               [vg-val
                (for/fold ([s 0.0]) ([u (in-list mobile-ally-combat)])
                  (if (fl<= (dist2d-fl (rec-x u 0.0) (rec-y u 0.0) vcx vcy)
                            OP-LOCAL-CLASH-RADIUS)
                      (fl+ s (unit-res-val u))
                      s))]
               [near-es
                (for/list ([e (in-list vis-enemy-combat)]
                           #:when (fl<= (dist2d-fl (rec-x e 9999.0) (rec-y e 9999.0) vcx vcy)
                                        OP-VANGUARD-ENEMY-SCAN-RADIUS))
                  e)]
               [near-eval
                (for/fold ([s 0.0]) ([e (in-list near-es)])
                  (fl+ s (unit-res-val e)))])
          (values vcx vcy vg-val near-es near-eval))
        (values ally-combat-cx ally-combat-cy mob-tot-val '() 0.0)))
  (define total-army-val-ratio
    (if (fl> eff-enemy-threat-val 1.0)
        (fl* (fl/ mob-tot-val eff-enemy-threat-val) upg-ratio-factor)
        2.5))
  (define non-crush-total-ratio?
    (fl< (flmin ally-enemy-ehp-ratio total-army-val-ratio)
         OP-T3-CONVERGENCE-CRUSH-RATIO))
  (define total-army-would-commit?
    (or critical-mass-fortified-bypass?
        (fl<= eff-enemy-threat-val 200.0)
        (fl>= total-army-val-ratio base-commit-thresh)))
  (define vanguard-conv-eligible?
    (and live-obs?
         (not skip-build-order?)
         (not cheese-committed?)
         has-home-base?
         (not enemy-main-cleared?)
         (not decisive-victory?)
         (not home-38t-under-attack?)
         (not pullback-active?)
         (not sh-cooldown-counter-push?)
         (not t3-convergence-hold?)
         (not split-map-anti-starvation-commit?)
         (not split-map-eco-lead-hold?)
         (not choke-hold-active?)
         (not uphill-brake-active?)
         (not waiting-for-spike?)
         (not (and unanswered-air-siege-wall? (not critical-mass-fortified-bypass?)))
         (not (and unanswered-ground-siege-wall?
                   (not critical-mass-fortified-bypass?)
                   (fl< eff-power-ratio 2.20)))
         total-army-would-commit?
         non-crush-total-ratio?
         (fl> dist-to-push-target OP-VANGUARD-MIN-DIST-TO-TARGET)
         (fl>= eff-ally-supply OP-VANGUARD-MIN-ALLY-SUPPLY)
         (fl>= nearby-vanguard-enemy-val OP-VANGUARD-MIN-ENEMY-VAL)))
  (define vanguard-cohesion-converge?
    (cond
      [(not (tactical-op-state? op-state))
       (and vanguard-conv-eligible?
            (fl< vanguard-cohesion-22t-ratio OP-VANGUARD-COHESION-FLOOR) ; pro-data: 58% vanguard cohesion floor before mid-map commit
            (fl< vanguard-22t-val (fl* OP-VANGUARD-LOCAL-PARITY-CAP nearby-vanguard-enemy-val)))]
      [else
       (define prev-vc (hash-ref op-state-vanguard-conv-table op-state #f))
       (define prev-latched? (and (vector? prev-vc) (vector-ref prev-vc 0)))
       (define prev-refrac-until (if (vector? prev-vc) (vector-ref prev-vc 1) -99999))
       (define in-commit-refrac? (< cur-frame prev-refrac-until))
       (define hold-now?
         (and vanguard-conv-eligible?
              (if prev-latched?
                  (and (fl< vanguard-cohesion-22t-ratio OP-VANGUARD-COHESION-RELEASE)
                       (fl< vanguard-22t-val
                            (fl* OP-VANGUARD-LOCAL-RELEASE-CAP nearby-vanguard-enemy-val)))
                  (and (not in-commit-refrac?)
                       (fl< vanguard-cohesion-22t-ratio OP-VANGUARD-COHESION-FLOOR)
                       (fl< vanguard-22t-val
                            (fl* OP-VANGUARD-LOCAL-PARITY-CAP nearby-vanguard-enemy-val))))))
       (define next-refrac
         (if (and prev-latched? (not hold-now?))
             (+ cur-frame OP-VANGUARD-COMMIT-REFRACTORY-FRAMES)
             prev-refrac-until))
       (hash-set! op-state-vanguard-conv-table op-state (vector hold-now? next-refrac))
       hold-now?]))

  ;; Safe regroup / pre-arc anchor points (prefer active-mining spine anchor when older home bases mine out)
  (define default-regroup-pt
    (cond
      [home-breach-detected?
       (cons (rec-x (car home-breach-threats) bx)
             (rec-y (car home-breach-threats) by))]
      [(and spine-anchor-pt
            (not eff-enemy-near-main?)
            (or (pair? mining-frontier-anchor)
                (not (and (pair? fallback-pt) (real? (car fallback-pt)) (real? (cdr fallback-pt))))
                (not home-threat-active?)))
       spine-anchor-pt]
      [(and (pair? fallback-pt) (real? (car fallback-pt)) (real? (cdr fallback-pt)))
       (cons (exact->inexact (car fallback-pt)) (exact->inexact (cdr fallback-pt)))]
      [(and home-threat-active? (pair? home-enemy-units) (pair? own-th-pts))
       (let* ([hx (rec-x (car home-enemy-units) nx)]
              [hy (rec-y (car home-enemy-units) ny)]
              [near-th
               (for/fold ([bt (car own-th-pts)]
                          [bd (dist2d-fl (caar own-th-pts) (cdar own-th-pts) hx hy)]
                          #:result bt)
                         ([tp (in-list (cdr own-th-pts))])
                 (define d (dist2d-fl (car tp) (cdr tp) hx hy))
                 (if (fl< d bd) (values tp d) (values bt bd)))])
         near-th)]
      [(>= eff-our-bases 2)
       (cons nx ny)]
      [else
       (cons bx by)]))
  (define facing-pt
    (cond
      [home-breach-detected?
       (cons (rec-x (car home-breach-threats) bx)
             (rec-y (car home-breach-threats) by))]
      [(pair? local-enemy-cluster)
       (cons (rec-x (car local-enemy-cluster) ex0) (rec-y (car local-enemy-cluster) ey0))]
      [(pair? home-enemy-units)
       (cons (rec-x (car home-enemy-units) ex0) (rec-y (car home-enemy-units) ey0))]
      [else
       (cons ex0 ey0)]))

  ;; Once already in `'commit-push` and actively inside `<= 22t` local combat contact
  ;; (`(pair? local-enemy-cluster)`) against a non-siege-walled, non-mass-sustain force,
  ;; maintain commit down to `retreat-thresh` so the `>22t` linear-fog to `<=22t` Lanchester
  ;; boundary never snaps an engaged army backward into `'pre-arc-hold` (`zero_fire_retreat`).
  (define already-committed-local-clash?
    (and (tactical-op-state? op-state)
         (eq? (tactical-op-state-last-mode op-state) 'commit-push)
         (pair? local-enemy-cluster)
         (not enemy-fortified?)
         (not unanswered-air-siege-wall?)
         (not unanswered-ground-siege-wall?)
         (not enemy-high-sustain-ball?)
         (fl>= eff-power-ratio retreat-thresh)))

  ;; ---------------------------------------------------------------------------
  ;; D. Resolve Single Canonical `op-mode`
  ;; ---------------------------------------------------------------------------
  (define raw-mode-and-reason
    (cond
      ;; 0. Live Locust-wave kite override (mid-map + 0-TH arena -> `'retreat-regroup`;
      ;;    inside own 38t perimeter -> `'pre-arc-hold` `'locust-wave-kite-home` so telemetry
      ;;    never logs `'retreat` in owned territory!)
      [(and locust-kite-override? (not cheese-committed?) (not eff-enemy-near-main?))
       (if (or own-territory-or-recent-home? main-in-own-territory?)
           (cons 'pre-arc-hold 'locust-wave-kite-home)
           (cons 'retreat-regroup 'locust-wave-kite))]
      ;; 1. Unconditional commit bypasses (arena, cheese, endgame, decisive lead, maxed)
      [(or (not live-obs?)
           skip-build-order?
           cheese-committed?
           (not has-home-base?)
           enemy-main-cleared?
           decisive-victory?
           (and (>= supply-used (inexact->exact (floor (* 0.90 SC2-MAX-SUPPLY))))
                (not home-threat-active?)
                (not t3-convergence-hold?)
                (not split-map-eco-lead-hold?)
                (not split-map-eco-behind?)))
       (cons 'commit-push 'all-in-or-endgame)]
      ;; 2. Home defense: NEVER split an active home fight (`active-home-defense-engaged?`)
      [home-threat-active?
       (define local-home-ok?
         (or (fl<= home-enemy-val 0.0)
             (fl>= local-cluster-val (fl* 0.72 home-enemy-val))
             (fl>= total-ally-val (fl* 0.72 home-enemy-val))
             (fl>= eff-power-ratio 1.15)))
       (if (or eff-enemy-near-main? active-home-defense-engaged? local-home-ok?)
           (cons 'defend-home 'home-defense-commit)
           (cons 'pre-arc-hold 'home-outer-base-pre-arc))]
      ;; 3. Free-summon anti-bait, rolling 6s > 2.0x attrition circuit-breaker, or genuinely outgunned mid-map fight
      ;;    (NEVER triggers `'retreat-regroup` inside our own 38t TH perimeter, during the 112f
      ;;     post-home-contact holdover, on 0-TH Arenas, or on stale pullback!)
      [(or locust-kite-now?
           attrition-circuit-breaker-active?
           (and (not own-territory-or-recent-home?)
                (pair? local-enemy-cluster)
                (not split-map-anti-starvation-commit?)
                (not vanguard-cohesion-converge?)
                (fl< eff-power-ratio retreat-thresh)))
       (cons 'retreat-regroup
             (cond
               [locust-kite-now? 'locust-wave-kite]
               [attrition-circuit-breaker-active? 'attrition-circuit-breaker]
               [else 'outgunned-retreat]))]
      ;; 3a. Locust-cooldown counter-push (`>= 4` known Swarm Hosts, 0 live Locusts -> 43s CD):
      ;;     Immediately counter-push or flank-strike while Swarm Hosts are defenseless rather
      ;;     than holding passively at home (pullback / dispersion / choke / inflated OWM value).
      [sh-cooldown-counter-push?
       (if (and valid-redirect-pt (or choke-hold-active? uphill-brake-active?))
           (cons 'flank-rotate 'swarm-host-cooldown-flank)
           (cons 'commit-push 'swarm-host-cooldown-counter-push))]
      ;; 3b. Wave-loss rebuild stages cleanly in `'regroup-stage` (not when winning a live clash)
      [(and pullback-active?
            (not own-territory-clash?)
            (not split-map-anti-starvation-commit?)
            (not (and (pair? local-enemy-cluster)
                      (fl>= eff-power-ratio base-commit-thresh))))
       (cons 'regroup-stage 'wave-loss-regroup-stage)]
      ;; 3c. Pre-200 Tier-3 convergence hold (135..190 supply, <= 30s T3 ETA, clear 38t, < 1.45x EHP)
      [t3-convergence-hold?
       (cons 'pre-arc-hold 't3-convergence-hold)]
      ;; 3d. Split-map anti-starvation pressure (eco-horizon-ratio <= 0.82, >= 180 supply, >= 0.92x EHP)
      [split-map-anti-starvation-commit?
       (cons 'commit-push 'split-map-anti-starvation-push)]
      ;; 3e. Split-map resource-leader choke discipline (eco-horizon-ratio >= 1.25, < 1.35x EHP)
      [split-map-eco-lead-hold?
       (cons 'pre-arc-hold 'split-map-eco-lead-contain)]
      ;; 4. Flank / soft-outer-base rotation around fortified chokes, uphill sieges,
      ;;    unanswered air-siege walls, or unanswered ground siege-walls (`>= 4` sieged Tanks)
      [(and valid-redirect-pt
            (or choke-hold-active?
                uphill-brake-active?
                (and unanswered-air-siege-wall? (not critical-mass-fortified-bypass?))
                (and unanswered-ground-siege-wall?
                     (not critical-mass-fortified-bypass?)
                     (fl< eff-power-ratio 2.20))
                (and enemy-fortified?
                     (not critical-mass-fortified-bypass?)
                     (not siege-parity-met?)
                     (fl< eff-power-ratio base-commit-thresh))))
       (cons 'flank-rotate 'soft-base-flank-redirect)]
      ;; 5. All-race uphill ramp brake (hold pre-arc at ramp bottom while vision arrives)
      [uphill-brake-active?
       (cons 'pre-arc-hold 'all-race-uphill-brake)]
      ;; 6. Imminent upgrade/tech timing spike (`<= 25s`)
      [waiting-for-spike?
       (cons 'pre-arc-hold 'timing-spike-hold)]
      ;; 6b. Mid-map vanguard convergence gate (< 58% within 22t of ally combat centroid
      ;;     while visible enemies >= 400 val lie within 26t of an under-strength vanguard)
      [vanguard-cohesion-converge?
       (cons 'regroup-stage 'vanguard-cohesion-converge)]
      ;; 7. Dispersed army link-up before crossing the map
      [dispersed-army?
       (cons 'regroup-stage 'cohesion-link-up)]
      ;; 8. Insufficient local cohesive force vs believed/imminent enemy threat,
      ;;    fortified choke, unanswered air-siege wall (`>= 3` Tempests/Brood Lords),
      ;;    or unanswered ground siege-wall (`>= 4` sieged Tanks)
      [(or choke-hold-active?
           (and unanswered-air-siege-wall? (not critical-mass-fortified-bypass?))
           (and unanswered-ground-siege-wall?
                (not critical-mass-fortified-bypass?)
                (fl< eff-power-ratio 2.20))
           (and (not critical-mass-fortified-bypass?)
                (not already-committed-local-clash?)
                (fl> eff-enemy-threat-val 200.0)
                (fl< eff-power-ratio base-commit-thresh)))
       (cons (if (or enemy-fortified? unanswered-air-siege-wall? unanswered-ground-siege-wall?
                     (pair? local-enemy-cluster) enemy-stopped-behind-happy?)
                 'pre-arc-hold
                 'regroup-stage)
             (cond
               [choke-hold-active? 'choke-attrition-hold]
               [unanswered-air-siege-wall? 'unanswered-air-siege-wall]
               [unanswered-ground-siege-wall? 'unanswered-ground-siege-wall]
               [else 'below-commit-threshold]))]
      ;; 9. Ready to commit!
      [else
       (cons 'commit-push 'favorable-commit)]))

  ;; Anti-flicker hysteresis on non-emergency offensive transitions when `op-state` supplied
  (define-values (final-mode final-rationale)
    (let ([cand-mode (car raw-mode-and-reason)]
          [cand-rat (cdr raw-mode-and-reason)])
      (cond
        [(not (tactical-op-state? op-state))
         (values cand-mode cand-rat)]
        [else
         (define prev-mode (tactical-op-state-last-mode op-state))
         (define entered-f (tactical-op-state-mode-entered-frame op-state))
         (define dwell-active? (< (- cur-frame entered-f) OP-HYSTERESIS-DWELL-FRAMES))
         (define emergency-override?
           (or (eq? cand-mode 'defend-home)
               (eq? cand-mode 'retreat-regroup)
               eff-enemy-near-main?
               active-home-defense-engaged?
               home-38t-under-attack?
               owm-sh-cooldown?
               sh-cooldown-counter-push?
               eff-power-spike?
               split-map-anti-starvation-commit?
               (fl>= ally-enemy-ehp-ratio OP-T3-CONVERGENCE-CRUSH-RATIO)
               (fl>= eff-power-ratio (fl+ base-commit-thresh 0.20))))
         (define eff-mode
           (if (and dwell-active?
                    (not emergency-override?)
                    (memq prev-mode '(regroup-stage pre-arc-hold))
                    (eq? cand-mode 'commit-push))
               prev-mode
               cand-mode))
         (unless (eq? eff-mode prev-mode)
           (set-tactical-op-state-last-mode! op-state eff-mode)
           (set-tactical-op-state-mode-entered-frame! op-state cur-frame))
         (set-tactical-op-state-last-frame! op-state cur-frame)
         (values eff-mode (if (eq? eff-mode cand-mode) cand-rat 'hysteresis-hold))])))

  ;; ---------------------------------------------------------------------------
  ;; E. Decoupled Delay Harass, Detector Reserve & Unscouted Pad Signal
  ;; ---------------------------------------------------------------------------
  (define home-defense-deficit?
    (and home-threat-active?
         (fl> home-enemy-val 0.0)
         (fl< total-ally-val (fl* 0.90 home-enemy-val))))
  ;; Bounded (`<= 15%`) mobile delay harass stays ENABLED during `'regroup-stage`,
  ;; `'pre-arc-hold`, `'commit-push`, `'flank-rotate`, and even mid-map `'retreat-regroup`,
  ;; blocked ONLY under active main breach, losing home defense, active home battle,
  ;; tiny army (`< 12` supply), or all-in cheese!
  (define delay-harass-allowed?
    (and live-obs?
         (not cheese-committed?)
         (not skip-build-order?)
         (not eff-enemy-near-main?)
         (not home-defense-deficit?)
         (not active-home-defense-engaged?)
         (>= eff-our-bases 2)
         (fl>= total-ally-sup 12.0)))

  ;; Update outer-base defensive-muster hysteresis (`224f` hard timeout + `168f` cooldown)
  ;; directly on `tactical-op-state` so `operation-controller.rkt` is the sole authority.
  (when (tactical-op-state? op-state)
    (define dm-raw?
      (and live-obs?
           (>= cur-frame OP-DEF-MUSTER-MIN-FRAME)
           (not cheese-committed?)
           (not active-home-defense-engaged?)
           (not eff-enemy-near-main?)
           (eq? final-mode 'pre-arc-hold)
           (eq? final-rationale 'home-outer-base-pre-arc)))
    (define dm-prev (hash-ref op-state-def-muster-table op-state #f))
    (define prev-active? (and (vector? dm-prev) (vector-ref dm-prev 0)))
    (define start-f (if (and prev-active? (vector? dm-prev)) (vector-ref dm-prev 1) cur-frame))
    (define cd-until (if (vector? dm-prev) (vector-ref dm-prev 2) -99999))
    (define timeout? (and prev-active? (>= (- cur-frame start-f) OP-DEF-MUSTER-TIMEOUT-FRAMES)))
    (define active-now?
      (and dm-raw?
           (not timeout?)
           (or prev-active? (>= cur-frame cd-until))))
    (define next-start-f
      (cond
        [(and active-now? (not prev-active?)) cur-frame]
        [active-now? start-f]
        [else cur-frame]))
    (define next-cd-until
      (if (and timeout? (not active-now?))
          (+ cur-frame OP-DEF-MUSTER-COOLDOWN-FRAMES)
          cd-until))
    (hash-set! op-state-def-muster-table op-state
               (vector active-now? next-start-f next-cd-until)))

  (define pred-engage?
    (if (hash? combat-pred-ht)
        (hash-ref combat-pred-ht 'should-engage? #t)
        #t))
  (define locust-kite-any?
    (or (eq? final-rationale 'locust-wave-kite)
        (eq? final-rationale 'locust-wave-kite-home)))
  (define suppress-main-attack?
    (and (not cheese-committed?)
         (or (memq final-mode '(regroup-stage pre-arc-hold retreat-regroup))
             (and (not pred-engage?)
                  (not sh-cooldown-counter-push?)
                  (not under-home-attack?)
                  (not (eq? final-mode 'defend-home))))
         #t))
  (define unanswered-ground-siege-hold?
    (and (eq? final-mode 'pre-arc-hold)
         (eq? final-rationale 'unanswered-ground-siege-wall)
         (not home-threat-active?)))
  ;; Compute safe contain anchor `>= 15.0t` outside every visible deployed ground siege unit
  ;; (`siege-tank-sieged`/`lurker-burrowed`/`liberator-ag`) along the axis toward our base.
  (define ground-siege-contain-pt
    (if (and unanswered-ground-siege-hold? (pair? vis-enemy-sieged-ground-units))
        (let* ([rgx (car default-regroup-pt)]
               [rgy (cdr default-regroup-pt)]
               [nearest-sg
                (argmin (lambda (e)
                          (dist2d-fl rgx rgy (rec-x e ex0) (rec-y e ey0)))
                        vis-enemy-sieged-ground-units)]
               [sgx (rec-x nearest-sg ex0)]
               [sgy (rec-y nearest-sg ey0)]
               [vx (fl- rgx sgx)]
               [vy (fl- rgy sgy)]
               [vd (flmax 1.0 (dist2d-fl rgx rgy sgx sgy))]
               [ux (fl/ vx vd)]
               [uy (fl/ vy vd)]
               [cand-x (if (fl> vd OP-GROUND-SIEGE-CONTAIN-STANDOFF)
                           (fl+ sgx (fl* OP-GROUND-SIEGE-CONTAIN-STANDOFF ux))
                           rgx)]
               [cand-y (if (fl> vd OP-GROUND-SIEGE-CONTAIN-STANDOFF)
                           (fl+ sgy (fl* OP-GROUND-SIEGE-CONTAIN-STANDOFF uy))
                           rgy)]
               ;; Verify `>= 14.5t` standoff from ALL visible deployed siege units (pull back if needed)
               [safe-pt
                (let loop ([ax cand-x] [ay cand-y] [step 0])
                  (define min-d
                    (for/fold ([md +inf.0]) ([e (in-list vis-enemy-sieged-ground-units)])
                      (flmin md (dist2d-fl ax ay (rec-x e ex0) (rec-y e ey0)))))
                  (cond
                    [(or (fl>= min-d OP-GROUND-SIEGE-CONTAIN-MIN-SAFE) (>= step 4))
                     (cons ax ay)]
                    [else
                     (define push (fl+ (fl- OP-GROUND-SIEGE-CONTAIN-STANDOFF min-d) 0.5))
                     (loop (fl+ ax (fl* push ux)) (fl+ ay (fl* push uy)) (add1 step))]))]
               [sx (car safe-pt)]
               [sy (cdr safe-pt)])
          (if (or (not (procedure? pathable-fn))
                  (pathable-fn sx sy))
              safe-pt
              default-regroup-pt))
        default-regroup-pt))
  (define vanguard-converge-anchor-pt
    (if (and (eq? final-mode 'regroup-stage)
             (eq? final-rationale 'vanguard-cohesion-converge)
             (pair? nearby-vanguard-enemies))
        (let* ([rgx (car default-regroup-pt)]
               [rgy (cdr default-regroup-pt)]
               [en-cnt (exact->inexact (length nearby-vanguard-enemies))]
               [ecx (fl/ (for/fold ([s 0.0]) ([e (in-list nearby-vanguard-enemies)])
                           (fl+ s (rec-x e ex0)))
                         en-cnt)]
               [ecy (fl/ (for/fold ([s 0.0]) ([e (in-list nearby-vanguard-enemies)])
                           (fl+ s (rec-y e ey0)))
                         en-cnt)]
               [vx (fl- rgx ecx)]
               [vy (fl- rgy ecy)]
               [vd (flmax 1.0 (dist2d-fl rgx rgy ecx ecy))]
               [ux (fl/ vx vd)]
               [uy (fl/ vy vd)]
               [safe-pt
                (let loop ([ax ally-combat-cx] [ay ally-combat-cy] [step 0])
                  (define min-d
                    (for/fold ([md +inf.0]) ([e (in-list nearby-vanguard-enemies)])
                      (flmin md (dist2d-fl ax ay (rec-x e ex0) (rec-y e ey0)))))
                  (cond
                    [(or (fl>= min-d OP-VANGUARD-SAFE-STANDOFF) (>= step 4))
                     (cons ax ay)]
                    [else
                     (define push (fl+ (fl- OP-VANGUARD-SAFE-STANDOFF min-d) 1.0))
                     (loop (fl+ ax (fl* push ux)) (fl+ ay (fl* push uy)) (add1 step))]))]
               [sx (car safe-pt)]
               [sy (cdr safe-pt)])
          (if (or (not (procedure? pathable-fn))
                  (pathable-fn sx sy))
              safe-pt
              default-regroup-pt))
        default-regroup-pt))
  (define base-pre-arc-anchor-pt
    (cond
      [unanswered-ground-siege-hold? ground-siege-contain-pt]
      [(and (eq? final-mode 'regroup-stage)
            (eq? final-rationale 'vanguard-cohesion-converge))
       vanguard-converge-anchor-pt]
      [else default-regroup-pt]))
  (define eff-pre-arc-anchor-pt
    (if (and (memq final-mode '(regroup-stage pre-arc-hold retreat-regroup))
             (not home-threat-active?))
        (enforce-staging-siege-arc-clearance
         (car base-pre-arc-anchor-pt)
         (cdr base-pre-arc-anchor-pt)
         vis-enemy-combat
         own-th-pts
         bx by
         #:pathable-fn pathable-fn)
        base-pre-arc-anchor-pt))
  (define should-engage-local?
    (or cheese-committed?
        (and (not locust-kite-any?)
             (not unanswered-ground-siege-hold?)
             (or pred-engage? sh-cooldown-counter-push? (eq? final-mode 'defend-home))
             (or (memq final-mode '(defend-home commit-push flank-rotate))
                 (and (eq? final-mode 'pre-arc-hold) (pair? local-enemy-cluster))
                 (and enemy-within-22-of-any-combat?
                      (not (eq? final-mode 'retreat-regroup))))
             #t)))
  (define scout-ambiguous-pad
    (and owm-unscouted-ambig?
         (pair? owm-urgent-pad)
         owm-urgent-pad))
  (define reserve-home-detector?
    (and (or owm-req-det? owm-hidden-gas-tech? owm-1base-2gas?) #t))

  (define eff-spike-eta-out
    (if (and (fl> eff-t3-eta-sec 0.0) (fl<= eff-t3-eta-sec OP-T3-CONVERGENCE-WINDOW-SEC))
        (if (fl> spike-eta 0.0) (flmin spike-eta eff-t3-eta-sec) eff-t3-eta-sec)
        spike-eta))
  (define eff-redirect-target-pt
    (cond
      [(eq? final-mode 'flank-rotate) valid-redirect-pt]
      [(eq? final-rationale 'split-map-anti-starvation-push)
       (or valid-redirect-pt
           (pick-softest-outer-enemy-expansion enemy-buildings vis-enemy-combat ex0 ey0))]
      [else #f]))

  (tactical-op-plan
   final-mode
   delay-harass-allowed?
   suppress-main-attack?
   should-engage-local?
   eff-pre-arc-anchor-pt
   (if (memq final-mode '(pre-arc-hold regroup-stage)) eff-pre-arc-anchor-pt #f)
   (if (memq final-mode '(pre-arc-hold regroup-stage)) facing-pt #f)
   eff-redirect-target-pt
   scout-ambiguous-pad
   reserve-home-detector?
   eff-spike-eta-out
   local-cohesion
   local-cluster-val
   eff-enemy-threat-val
   eff-power-ratio
   uphill-brake-active?
   active-home-defense-engaged?
   final-rationale))

;; =============================================================================
;; 4. Home-Perimeter, Contact & Push-Threat Signals (FramePerception-Backed)
;; =============================================================================

(struct home-contact-signals
  (enemy-def-bldgs
   th-coords
   home-anchor-ths
   home-bldg-coords
   enemy-within-14-of-th?
   enemy-within-14-of-main?
   vis-enemy-combat-recs
   enemy-within-22-of-any-combat?
   local-push-val
   threat-cx
   threat-cy
   enemy-tempest-cnt
   active-combat-contact?
   army-at-home?)
  #:transparent)

(define (evaluate-home-and-contact-signals
         #:live-obs? [live-obs? #t]
         #:combat-units [combat-units '()]
         #:enemy-units [enemy-units '()]
         #:ally-buildings [ally-bldgs '()]
         #:enemy-buildings [enemy-bldgs '()]
         #:base-x [base-x 32.5]
         #:base-y [base-y 32.5]
         #:enemy-x [enemy-x 160.5]
         #:enemy-y [enemy-y 160.5]
         #:army-cx [army-cx base-x]
         #:army-cy [army-cy base-y]
         #:has-dual-bfs? [has-dual-bfs? #f]
         #:territory-details-fn [territory-details-fn #f]
         #:point-in-owned-territory-fn [point-in-owned-territory-fn #f]
         #:perception [fp #f])
  (define fp-ok? (frame-perception? fp))
  (define fbx (fl->safe base-x 32.5))
  (define fby (fl->safe base-y 32.5))
  (define fex (fl->safe enemy-x 160.5))
  (define fey (fl->safe enemy-y 160.5))
  (define facx (fl->safe army-cx fbx))
  (define facy (fl->safe army-cy fby))

  (define enemy-def-bldgs
    (for/list ([eb (in-list (or enemy-bldgs '()))]
               #:when (and (hash? eb)
                           (memq (rec-raw-sym eb) ENEMY-STATIC-DEF-SYMS)
                           (fl>= (fl->safe (hash-ref eb 'build-progress 1.0) 1.0)
                                 SC2-BUILD-COMPLETE-PROGRESS)))
      eb))

  (define live-th-recs
    (if fp-ok?
        (frame-perception-ally-ths fp)
        (for/list ([b (in-list (or ally-bldgs '()))]
                   #:when (and (hash? b)
                               (memq (op-canon-struct-sym (rec-raw-sym b)) TOWNHALL-SYMS)))
          b)))
  (define th-coords
    (for/list ([b (in-list live-th-recs)])
      (cons (rec-x b 0.0) (rec-y b 0.0))))
  (define home-anchor-ths
    (cond
      [(pair? th-coords) th-coords]
      [(pair? ally-bldgs) (list (cons fbx fby))]
      [else '()]))

  (define home-bldg-coords
    (if (null? home-anchor-ths)
        '()
        (for/list ([b (in-list (or ally-bldgs '()))]
                   #:when (and (hash? b)
                               (let ([bt (rec-raw-sym b)])
                                 (and (not (memq bt TOWNHALL-OR-FLYING-SYMS))
                                      (not (memq bt TUMOR-SYMS))))
                               (rec-xy? b)
                               (let ([bx0 (rec-x b 0.0)]
                                     [by0 (rec-y b 0.0)])
                                 (for/or ([tc (in-list home-anchor-ths)])
                                   (define dx (fl- bx0 (car tc)))
                                   (define dy (fl- by0 (cdr tc)))
                                   (fl<= (fl+ (fl* dx dx) (fl* dy dy)) 1444.0)))))
          (cons (rec-x b 0.0) (rec-y b 0.0)))))

  (define (threat-within-home-perimeter? e)
    (and (rec-xy? e)
         (let* ([esym (rec-canon-sym e)]
                [e-flying? (or (eq? (hash-ref e 'flying #f) #t)
                               (eq? (hash-ref e 'flying? #f) #t)
                               (eq? (hash-ref e 'is-flying #f) #t)
                               (op-flying-sym? esym))]
                [siege-cap? (memq esym SIEGE-CLIFF-CAPABLE-SYMS)]
                [ex0 (rec-x e 0.0)]
                [ey0 (rec-y e 0.0)])
           (define (near-th-or-bldg?)
             (or (for/or ([tc (in-list home-anchor-ths)])
                   (define dx (fl- ex0 (car tc)))
                   (define dy (fl- ey0 (cdr tc)))
                   (fl<= (fl+ (fl* dx dx) (fl* dy dy)) 1024.0))
                 (for/or ([bc (in-list home-bldg-coords)])
                   (define dx (fl- ex0 (car bc)))
                   (define dy (fl- ey0 (cdr bc)))
                   (fl<= (fl+ (fl* dx dx) (fl* dy dy)) 576.0))))
           (cond
             [(and has-dual-bfs? (procedure? territory-details-fn) (not e-flying?))
              (define-values (gm d-o cb?) (territory-details-fn ex0 ey0 #f))
              (cond
                [(and cb? (not siege-cap?)) #f]
                [(and (not cb?)
                      (or (fl<= d-o 24.0)
                          (and (fl>= gm 18.0) (fl<= d-o 44.0))))
                 #t]
                [else (near-th-or-bldg?)])]
             [else (near-th-or-bldg?)]))))

  (define enemy-within-14-of-th?
    (and (or (pair? th-coords) (pair? home-bldg-coords))
         (or (for/or ([e (in-list (or enemy-units '()))])
               (and (hash? e)
                    (not (memq (rec-raw-sym e) HOME-PERIMETER-IGNORE-SYMS))
                    (threat-within-home-perimeter? e)))
             (for/or ([eb (in-list enemy-def-bldgs)])
               (threat-within-home-perimeter? eb)))))

  (define enemy-combat-src
    (if fp-ok?
        (frame-perception-enemy-combat-units fp)
        (or enemy-units '())))
  (define vis-enemy-combat-recs
    (for/list ([e (in-list enemy-combat-src)]
               #:when (and (rec-vis-live? e)
                           (rec-live-combat-record? e)))
      e))

  (define enemy-within-14-of-main?
    (for/or ([e (in-list (or enemy-units '()))])
      (and (rec-vis-live? e)
           (rec-live-combat-record? e)
           (let ([esym (rec-canon-sym e)])
             (fl<= (dist2d-fl (rec-x e 9999.0) (rec-y e 9999.0) fbx fby)
                   (if (memq esym CAPITAL-AIR-SHELLER-SYMS) 20.0 14.0))))))

  (define vis-enemy-def-recs
    (for/list ([eb (in-list enemy-def-bldgs)]
               #:when (rec-vis-live? eb))
      eb))

  ;; O(A) spatial-grid prefiltered proximity check (`<= 22t`) replacing O(A*E) inner scans.
  (define enemy-within-22-of-any-combat?
    (and (pair? combat-units)
         (or (pair? vis-enemy-combat-recs) (pair? vis-enemy-def-recs))
         (let ([e-grid (and fp-ok? (frame-perception-enemy-all-grid fp))])
           (for/or ([u (in-list combat-units)])
             (and (rec-xy? u)
                  (let ([ux (rec-x u 0.0)] [uy (rec-y u 0.0)])
                    (and (or (not e-grid)
                             (> (fp-grid-count-within e-grid ux uy OP-LOCAL-CLASH-RADIUS #:include-bldgs? #t) 0))
                         (or (for/or ([e (in-list vis-enemy-combat-recs)])
                               (define dx (fl- ux (rec-x e 9999.0)))
                               (define dy (fl- uy (rec-y e 9999.0)))
                               (fl<= (fl+ (fl* dx dx) (fl* dy dy)) 484.0))
                             (for/or ([eb (in-list vis-enemy-def-recs)])
                               (define dx (fl- ux (rec-x eb 9999.0)))
                               (define dy (fl- uy (rec-y eb 9999.0)))
                               (fl<= (fl+ (fl* dx dx) (fl* dy dy)) 484.0))))))))))

  (define-values (local-push-val push-cx push-cy)
    (if (and live-obs? (pair? live-th-recs) (pair? vis-enemy-combat-recs))
        (for/fold ([best-pv 0] [best-cx #f] [best-cy #f]) ([th (in-list live-th-recs)])
          (define thx (rec-x th fbx))
          (define thy (rec-y th fby))
          (define-values (pv sx sy ec)
            (for/fold ([v 0] [x0 0.0] [y0 0.0] [c 0]) ([e (in-list vis-enemy-combat-recs)])
              (define ex0 (rec-x e 9999.0))
              (define ey0 (rec-y e 9999.0))
              (if (fl<= (dist2d-fl ex0 ey0 thx thy) 28.0)
                  (values (+ v (op-res-cost-50 (rec-canon-sym e)))
                          (fl+ x0 ex0) (fl+ y0 ey0) (add1 c))
                  (values v x0 y0 c))))
          (if (> pv best-pv)
              (values pv
                      (if (> ec 0) (fl/ sx (exact->inexact ec)) thx)
                      (if (> ec 0) (fl/ sy (exact->inexact ec)) thy))
              (values best-pv best-cx best-cy)))
        (values 0 #f #f)))

  (define-values (threat-cx threat-cy)
    (cond
      [(and push-cx push-cy) (values push-cx push-cy)]
      [(pair? vis-enemy-combat-recs)
       (let ([n (exact->inexact (length vis-enemy-combat-recs))])
         (for/fold ([sx 0.0] [sy 0.0] #:result (values (fl/ sx n) (fl/ sy n)))
                   ([e (in-list vis-enemy-combat-recs)])
           (values (fl+ sx (rec-x e 0.0)) (fl+ sy (rec-y e 0.0)))))]
      [else (values fex fey)]))

  (define enemy-tempest-cnt
    (for/sum ([e (in-list vis-enemy-combat-recs)]
              #:when (eq? (rec-canon-sym e) 'tempest))
      1))

  ;; Genuine active combat contact (`<= 9.0t` close combat OR `weapon-cooldown > 0` within `<= 12.0t`).
  (define active-combat-contact?
    (and live-obs?
         (pair? combat-units)
         (pair? vis-enemy-combat-recs)
         (let ([e-grid (and fp-ok? (frame-perception-enemy-all-grid fp))])
           (for/or ([u (in-list combat-units)])
             (and (rec-xy? u)
                  (let* ([ux (rec-x u 0.0)]
                         [uy (rec-y u 0.0)]
                         [raw-wcd (hash-ref u 'weapon-cooldown (hash-ref u 'weapon_cooldown 0.0))]
                         [firing-now? (and (real? raw-wcd) (fl> (fl->safe raw-wcd 0.0) 0.0))]
                         [rad (if firing-now? 12.0 9.0)]
                         [lim2 (if firing-now? 144.0 81.0)])
                    (and (or (not e-grid)
                             (> (fp-grid-count-within e-grid ux uy rad #:include-bldgs? #f) 0))
                         (for/or ([e (in-list vis-enemy-combat-recs)])
                           (define dx (fl- ux (rec-x e 9999.0)))
                           (define dy (fl- uy (rec-y e 9999.0)))
                           (fl<= (fl+ (fl* dx dx) (fl* dy dy)) lim2)))))))))

  (define within-home-38?
    (and (or (pair? home-anchor-ths) (pair? home-bldg-coords))
         (or (and fp-ok?
                  (frame-perception-enemy-near-th-38? fp)
                  (for/or ([e (in-list (frame-perception-enemies-within-38-of-th fp))])
                    (and (rec-vis-live? e) (rec-live-combat-record? e))))
             (for/or ([tc (in-list home-anchor-ths)])
               (define dx (fl- facx (car tc)))
               (define dy (fl- facy (cdr tc)))
               (fl<= (fl+ (fl* dx dx) (fl* dy dy)) 1444.0))
             (for/or ([bc (in-list home-bldg-coords)])
               (define dx (fl- facx (car bc)))
               (define dy (fl- facy (cdr bc)))
               (fl<= (fl+ (fl* dx dx) (fl* dy dy)) 576.0))
             (for/or ([e (in-list vis-enemy-combat-recs)])
               (let ([ex0 (rec-x e 9999.0)] [ey0 (rec-y e 9999.0)])
                 (or (and (null? live-th-recs)
                          (for/or ([tc (in-list home-anchor-ths)])
                            (define dx (fl- ex0 (car tc)))
                            (define dy (fl- ey0 (cdr tc)))
                            (fl<= (fl+ (fl* dx dx) (fl* dy dy)) 1444.0)))
                     (for/or ([bc (in-list home-bldg-coords)])
                       (define dx (fl- ex0 (car bc)))
                       (define dy (fl- ey0 (cdr bc)))
                       (fl<= (fl+ (fl* dx dx) (fl* dy dy)) 576.0))))))))

  (define army-at-home?
    (or enemy-within-14-of-th?
        within-home-38?
        (null? combat-units)
        (and (procedure? point-in-owned-territory-fn)
             (point-in-owned-territory-fn facx facy))))

  (home-contact-signals
   enemy-def-bldgs
   th-coords
   home-anchor-ths
   home-bldg-coords
   enemy-within-14-of-th?
   enemy-within-14-of-main?
   vis-enemy-combat-recs
   enemy-within-22-of-any-combat?
   local-push-val
   threat-cx
   threat-cy
   enemy-tempest-cnt
   active-combat-contact?
   army-at-home?))

;; =============================================================================
;; 5. Unified Locust-Wave Operational Posture & Radial Kite Geometry
;; =============================================================================

(struct locust-wave-posture
  (active-wave?
   live-locusts
   flying-locusts
   live-swarm-hosts
   uncloaked-swarm-hosts
   exposed-sh?
   exposed-uncloaked-sh?
   perm-enemy-within-14-of-th?
   locust-near-owned-th-12?
   splash-score
   stand-and-clear?
   kite-retreat?
   locust-cx
   locust-cy)
  #:transparent)

(define (default-locust-splash-score combat-units)
  (for/fold ([sc 0.0]) ([u (in-list (or combat-units '()))] #:when (hash? u))
    (define raw (rec-raw-sym u))
    (define canon (op-canon-unit-sym raw))
    (define w
      (cond
        [(eq? canon 'colossus) 0.55]
        [(eq? canon 'high-templar)
         (if (fl>= (fl->safe (hash-ref u 'energy 0.0) 0.0) 70.0) 0.50 0.0)]
        [(eq? canon 'disruptor) 0.50]
        [(eq? canon 'archon) 0.35]
        [(or (memq raw '(siege-tank siege-tank-sieged)) (eq? canon 'siege-tank)) 0.35]
        [(or (memq raw '(lurker lurker-burrowed lurker-mp lurker-mp-burrowed))
             (memq canon '(lurker lurker-mp))) 0.35]
        [(or (memq raw '(hellbat hellion-tank hellion)) (memq canon '(hellbat hellion))) 0.26]
        [(eq? canon 'baneling) 0.18]
        [else 0.0]))
    (fl+ sc w)))

(define (evaluate-locust-wave-posture
         #:owm-locust-wave? [owm-locust-wave? #f]
         #:combat-units [combat-units '()]
         #:enemy-units [enemy-units '()]
         #:th-coords [th-coords '()]
         #:enemy-within-14-of-th? [enemy-within-14-of-th? #f]
         #:army-cx [army-cx 0.0]
         #:army-cy [army-cy 0.0]
         #:enemy-x [enemy-x 160.5]
         #:enemy-y [enemy-y 160.5]
         #:splash-score-fn [splash-score-fn #f]
         #:perception [fp #f])
  (define fp-ok? (frame-perception? fp))
  (define ally-grid (and fp-ok? (frame-perception-ally-all-grid fp)))
  (define facx (fl->safe army-cx 0.0))
  (define facy (fl->safe army-cy 0.0))

  ;; Single pass extracting live Locusts, flying Locusts, and visible Swarm Hosts.
  (define-values (live-locusts flying-locusts live-sh uncloaked-sh loc-sx loc-sy loc-cnt)
    (for/fold ([locs '()] [flocs '()] [shs '()] [ushs '()] [sx 0.0] [sy 0.0] [cnt 0])
              ([e (in-list (or enemy-units '()))])
      (cond
        [(and (hash? e) (not (rec-snapshot? e)))
         (define raw (rec-raw-sym e))
         (define has-xy? (rec-xy? e))
         (cond
           [(hash-has-key? OP-LOCUST-SET raw)
            (define fl? (hash-has-key? OP-LOCUST-FLYING-SET raw))
            (if has-xy?
                (values (cons e locs)
                        (if fl? (cons e flocs) flocs)
                        shs ushs
                        (fl+ sx (rec-x e 0.0)) (fl+ sy (rec-y e 0.0)) (add1 cnt))
                (values locs (if fl? (cons e flocs) flocs) shs ushs sx sy cnt))]
           [(and has-xy? (hash-has-key? OP-SWARM-HOST-SET raw))
            (define cv (hash-ref e 'cloak #f))
            (define cloaked? (or (eqv? cv 1) (eq? cv 'cloaked)))
            (values locs flocs (cons e shs) (if cloaked? ushs (cons e ushs)) sx sy cnt)]
           [else (values locs flocs shs ushs sx sy cnt)])]
        [else (values locs flocs shs ushs sx sy cnt)])))

  (define vis-locust-wave? (pair? live-locusts))
  (define active-wave? (or (and owm-locust-wave? #t) vis-locust-wave?))
  (define loc-cx (if (> loc-cnt 0) (fl/ loc-sx (exact->inexact loc-cnt)) (fl->safe enemy-x 160.5)))
  (define loc-cy (if (> loc-cnt 0) (fl/ loc-sy (exact->inexact loc-cnt)) (fl->safe enemy-y 160.5)))

  (define (within-r-of-combat-army? px py rad)
    (and (pair? combat-units)
         (or (fl<= (dist2d-fl facx facy px py) rad)
             (and (or (not ally-grid)
                      (> (fp-grid-count-within ally-grid px py rad #:include-bldgs? #f) 0))
                  (for/or ([u (in-list combat-units)])
                    (and (rec-xy? u)
                         (fl<= (dist2d-fl (rec-x u 9999.0) (rec-y u 9999.0) px py) rad)))))))

  (define locust-wall-within-9?
    (and active-wave?
         (pair? combat-units)
         (pair? live-locusts)
         (for/or ([loc (in-list live-locusts)])
           (within-r-of-combat-army? (rec-x loc 9999.0) (rec-y loc 9999.0) 9.0))))

  (define (any-exposed-sh? sh-list)
    (and active-wave?
         (pair? combat-units)
         (pair? sh-list)
         (let ([small-rem? (and (<= (length live-locusts) 6) (<= (length sh-list) 4))])
           (for/or ([e (in-list sh-list)])
             (define d-sh (dist2d-fl facx facy (rec-x e 9999.0) (rec-y e 9999.0)))
             (or (fl<= d-sh 8.0)
                 (and (fl<= d-sh 12.0) (not locust-wall-within-9?))
                 (and small-rem? (fl<= d-sh 14.5)))))))

  (define exposed-sh? (any-exposed-sh? live-sh))
  (define exposed-uncloaked-sh? (any-exposed-sh? uncloaked-sh))

  (define perm-enemy-within-14-of-th?
    (and enemy-within-14-of-th?
         (pair? th-coords)
         (for/or ([e (in-list (or enemy-units '()))])
           (and (rec-live-combat-record? e)
                (not (rec-snapshot? e))
                (not (hash-has-key? OP-LOCUST-SET (rec-raw-sym e)))
                (rec-xy? e)
                (let ([ex0 (rec-x e 9999.0)] [ey0 (rec-y e 9999.0)])
                  (for/or ([tc (in-list th-coords)])
                    (fl<= (dist2d-fl ex0 ey0 (car tc) (cdr tc)) 14.0)))))))

  (define locust-near-owned-th-12?
    (and active-wave?
         (pair? th-coords)
         (for/or ([loc (in-list live-locusts)])
           (let ([lx (rec-x loc 9999.0)] [ly (rec-y loc 9999.0)])
             (for/or ([tc (in-list th-coords)])
               (fl<= (dist2d-fl lx ly (car tc) (cdr tc)) 12.0))))))

  (define splash-score
    (if active-wave?
        (fl->safe (if (procedure? splash-score-fn)
                      (splash-score-fn combat-units)
                      (default-locust-splash-score combat-units))
                  0.0)
        0.0))

  (define close-vis-locust-cnt
    (if (and vis-locust-wave? (pair? combat-units))
        (for/sum ([loc (in-list live-locusts)]
                  #:when (within-r-of-combat-army? (rec-x loc 9999.0) (rec-y loc 9999.0) 16.0))
          1)
        0))
  (define close-perm-non-sh-cnt
    (if (>= close-vis-locust-cnt 4)
        (for/sum ([e (in-list (or enemy-units '()))]
                  #:when (and (rec-live-combat-record? e)
                              (not (rec-snapshot? e))
                              (not (hash-has-key? OP-LOCUST-SET (rec-raw-sym e)))
                              (not (hash-has-key? OP-SWARM-HOST-SET (rec-raw-sym e)))
                              (rec-xy? e)
                              (within-r-of-combat-army? (rec-x e 9999.0) (rec-y e 9999.0) 16.0)))
          1)
        0))
  (define mixed-perm-enemy-near?
    (let ([tot (+ close-vis-locust-cnt close-perm-non-sh-cnt)])
      (and (>= close-perm-non-sh-cnt 4)
           (> tot 0)
           (>= (* 100 close-perm-non-sh-cnt) (* 35 tot)))))

  (define stand-and-clear?
    (and active-wave?
         (or (fl>= splash-score 1.0)
             locust-near-owned-th-12?)))
  (define kite-retreat?
    (and (>= close-vis-locust-cnt 4)
         (not mixed-perm-enemy-near?)
         (not stand-and-clear?)
         (not locust-near-owned-th-12?)
         (not exposed-sh?)
         (not perm-enemy-within-14-of-th?)))

  (locust-wave-posture
   active-wave?
   live-locusts
   flying-locusts
   live-sh
   uncloaked-sh
   exposed-sh?
   exposed-uncloaked-sh?
   perm-enemy-within-14-of-th?
   locust-near-owned-th-12?
   splash-score
   stand-and-clear?
   kite-retreat?
   loc-cx
   loc-cy))

;; Pure radial retreat `6.5t` away from visible Locust centroid with perpendicular
;; edge-slide fallback when clamped near arena/map borders.
(define (compute-locust-kite-retreat-pt ux uy loc-cx loc-cy map-w map-h)
  (define fux (fl->safe ux 0.0))
  (define fuy (fl->safe uy 0.0))
  (define flx (fl->safe loc-cx fux))
  (define fly (fl->safe loc-cy fuy))
  (define mw (flmax 64.0 (fl->safe map-w 200.0)))
  (define mh (flmax 64.0 (fl->safe map-h 200.0)))
  (define dx (fl- fux flx))
  (define dy (fl- fuy fly))
  (define dn (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))
  (define-values (vx vy)
    (if (fl> dn 0.05)
        (values (fl/ dx dn) (fl/ dy dn))
        (values -1.0 0.0)))
  (define lo-x 8.0)
  (define hi-x (flmax 16.0 (fl- mw 8.0)))
  (define lo-y 8.0)
  (define hi-y (flmax 16.0 (fl- mh 8.0)))
  (define rx0 (flmax lo-x (flmin hi-x (fl+ fux (fl* 6.5 vx)))))
  (define ry0 (flmax lo-y (flmin hi-y (fl+ fuy (fl* 6.5 vy)))))
  (if (fl>= (dist2d-fl fux fuy rx0 ry0) 4.0)
      (values rx0 ry0)
      (let* ([p1x (flmax lo-x (flmin hi-x (fl+ fux (fl* 6.5 (fl- 0.0 vy)))))]
             [p1y (flmax lo-y (flmin hi-y (fl+ fuy (fl* 6.5 vx))))]
             [p2x (flmax lo-x (flmin hi-x (fl+ fux (fl* 6.5 vy))))]
             [p2y (flmax lo-y (flmin hi-y (fl+ fuy (fl* 6.5 (fl- 0.0 vx)))))]
             [d1 (dist2d-fl p1x p1y flx fly)]
             [d2 (dist2d-fl p2x p2y flx fly)])
        (if (fl>= d1 d2) (values p1x p1y) (values p2x p2y)))))

;; =============================================================================
;; 6. Operational Context Signals & Single-Authority Telemetry Posture
;; =============================================================================

(struct op-context-signals
  (our-combat-val
   our-combat-sup
   army-mobility
   all-mobile-retreatable?
   upgrade-power-spike-active?
   observed-enemy-ths
   our-bases
   enemy-bases
   exposed-enemy-expand-denial?
   behind-in-eco-desperation?
   forward-timing-window?
   frontline-strength-ok?
   vis-enemy-val
   eff-enemy-val
   strength-ratio
   active-spike-eta-sec)
  #:transparent)

(define (evaluate-operational-context-signals
         #:frame [frame 0]
         #:live-obs? [live-obs? #t]
         #:combat-units [combat-units '()]
         #:ally-buildings [ally-bldgs '()]
         #:vis-enemy-combat [vis-enemy-combat '()]
         #:th-coords [th-coords '()]
         #:enemy-x [enemy-x 160.5]
         #:enemy-y [enemy-y 160.5]
         #:researched-upgrades [researched-upgs '()]
         #:owm-summary [owm-tactics #f]
         #:upgrade-spike-state [spike-st #f]
         #:recent-power-spike-obs? [recent-spike-obs? #f]
         #:mobile-unit-fn [mobile-unit-fn #f]
         #:has-upgrade-fn [has-upgrade-fn #f]
         #:perception [fp #f])
  (define fp-ok? (frame-perception? fp))
  (define cur-frame (if (exact-integer? frame) frame 0))
  (define fex (fl->safe enemy-x 160.5))
  (define fey (fl->safe enemy-y 160.5))
  (define (has-upg? sym)
    (if (procedure? has-upgrade-fn)
        (has-upgrade-fn sym)
        (and (memq sym (or researched-upgs '())) #t)))

  (define-values (our-combat-val our-combat-sup army-mobility-sum)
    (if (or owm-tactics live-obs?)
        (for/fold ([v 0] [sup 0.0] [mob-w 0.0]) ([u (in-list (or combat-units '()))])
          (define ut (rec-canon-sym u))
          (if (free-summon-unit-sym? ut)
              (values v sup mob-w)
              (let* ([usup (flmax 0.5 (exact->inexact (sc2-supply-cost ut 1)))]
                     [u-mob
                      (cond
                        [(and (procedure? mobile-unit-fn) (mobile-unit-fn u)) 1.0]
                        [(or (eq? ut 'zergling)
                             (eq? ut 'stalker)
                             (eq? ut 'hydralisk)
                             (eq? ut 'viking-fighter)
                             (eq? ut 'corruptor)
                             (eq? ut 'void-ray)
                             (and (memq ut '(marine marauder)) (has-upg? 'stimpack))
                             (and (eq? ut 'roach)
                                  (or (has-upg? 'glial-reconstitution)
                                      (memq 'roach-speed (or researched-upgs '())))))
                         0.65]
                        [else 0.15])])
                (values (+ v
                           (max 0 (sc2-min-cost ut 0))
                           (exact-round (* 1.5 (max 0 (sc2-gas-cost ut 0)))))
                        (fl+ sup usup)
                        (fl+ mob-w (fl* usup u-mob))))))
        (values 0 0.0 0.0)))
  (define army-mobility
    (if (fl> our-combat-sup 0.0) (fl/ army-mobility-sum our-combat-sup) 0.5))
  (define all-mobile-retreatable?
    (and (pair? combat-units) (fl>= army-mobility 0.95)))
  (define owm-believed-val
    (if (opponent-world-summary? owm-tactics)
        (opponent-world-summary-believed-total-army-value owm-tactics)
        0))

  (when (hash? spike-st)
    (when (<= cur-frame 4) (hash-clear! spike-st))
    (for ([u (in-list (or researched-upgs '()))])
      (when (and (symbol? u)
                 (hash-has-key? OP-POWER-SPIKE-UPGRADE-SET u)
                 (not (hash-has-key? spike-st u)))
        (hash-set! spike-st u (if (<= cur-frame 4) -99999 cur-frame)))))
  (define upgrade-power-spike-active?
    (and (or (and recent-spike-obs? #t)
             (and (hash? spike-st)
                  (for/or ([(_u cf) (in-hash spike-st)])
                    (and (>= cf 0) (<= (- cur-frame cf) OP-POWER-SPIKE-WINDOW-FRAMES)))))
         (fl>= our-combat-sup OP-MIN-TIMING-COMBAT-SUPPLY)
         (>= our-combat-val (* 0.85 owm-believed-val))))

  (define observed-enemy-ths
    (for/list ([eb (in-list (if fp-ok? (frame-perception-enemy-ths fp) '()))]
               #:when (rec-xy? eb))
      eb))
  (define observed-nonmain-enemy-ths
    (for/list ([eb (in-list observed-enemy-ths)]
               #:when (fl> (dist2d-fl (rec-x eb fex) (rec-y eb fey) fex fey) 10.0))
      eb))
  (define our-bases (max 1 (length (or th-coords '()))))
  (define enemy-bases
    (max (if (opponent-world-summary? owm-tactics)
             (opponent-world-summary-confirmed-bases owm-tactics)
             1)
         (length observed-enemy-ths)))
  (define exposed-enemy-expand-denial?
    (and (pair? observed-nonmain-enemy-ths)
         (fl>= our-combat-sup OP-MIN-TIMING-COMBAT-SUPPLY)
         (>= our-combat-val (* 0.90 owm-believed-val))
         (or (> enemy-bases our-bases)
             (and (opponent-world-summary? owm-tactics)
                  (opponent-world-summary-confirmed-early-greed? owm-tactics))
             (for/or ([eb (in-list observed-nonmain-enemy-ths)])
               (fl> (dist2d-fl (rec-x eb fex) (rec-y eb fey) fex fey) 26.0)))))
  (define behind-in-eco-desperation?
    (and (>= (- enemy-bases our-bases) 2)
         (fl>= our-combat-sup OP-MIN-TIMING-COMBAT-SUPPLY)
         (>= (length (or combat-units '())) 5)
         (>= our-combat-val (* 0.85 owm-believed-val))))
  (define forward-timing-window?
    (or upgrade-power-spike-active?
        exposed-enemy-expand-denial?
        behind-in-eco-desperation?))
  (define frontline-strength-ok?
    (or (not owm-tactics)
        (<= owm-believed-val 550)
        (>= our-combat-val (* 0.85 owm-believed-val))))

  (define vis-enemy-val
    (for/fold ([v 0]) ([e (in-list (or vis-enemy-combat '()))])
      (define et (rec-canon-sym e))
      (if (or (free-summon-unit-sym? et)
              (memq et '(drone probe scv overlord overseer observer larva egg)))
          v
          (+ v (op-res-cost-50 et)))))
  (define eff-enemy-val (max vis-enemy-val owm-believed-val))
  (define strength-ratio
    (if (> eff-enemy-val 0)
        (fl/ (exact->inexact our-combat-val) (exact->inexact eff-enemy-val))
        1.0))

  (define active-spike-eta-sec
    (let* ([has-col? (and fp-ok? (> (fp-ally-count fp 'colossus) 0))]
           [has-robo? (and fp-ok? (> (fp-ally-total-count fp 'robotics-facility) 0))]
           [upg-eta (compute-in-progress-upgrade-spike-eta-sec ally-bldgs)]
           [bldg-eta
            (if (and fp-ok?
                     (zero? (hash-count (frame-perception-ally-in-prog-counts fp)))
                     (or (not has-robo?) has-col?))
                0.0
                (for/fold ([best 0.0]) ([b (in-list (or ally-bldgs '()))] #:when (hash? b))
                  (define bp (fl->safe (hash-ref b 'build-progress 1.0) 1.0))
                  (define cs (op-canon-struct-sym (rec-raw-sym b)))
                  (cond
                    [(and (fl< bp SC2-BUILD-COMPLETE-PROGRESS)
                          (memq cs '(robotics-bay spire factory-techlab starport-techlab templar-archive)))
                     (let ([eta (fl* (fl- 1.0 bp) 36.0)])
                       (if (and (fl> eta 0.0) (or (fl<= best 0.0) (fl< eta best))) eta best))]
                    [(and (eq? cs 'robotics-bay)
                          (fl>= bp SC2-BUILD-COMPLETE-PROGRESS)
                          has-robo?
                          (not has-col?))
                     (if (or (fl<= best 0.0) (fl< 15.0 best)) 15.0 best)]
                    [else best])))])
      (cond
        [(and (fl> upg-eta 0.0) (fl> bldg-eta 0.0)) (flmin upg-eta bldg-eta)]
        [(fl> upg-eta 0.0) upg-eta]
        [else bldg-eta])))

  (op-context-signals
   our-combat-val
   our-combat-sup
   army-mobility
   all-mobile-retreatable?
   upgrade-power-spike-active?
   observed-enemy-ths
   our-bases
   enemy-bases
   exposed-enemy-expand-denial?
   behind-in-eco-desperation?
   forward-timing-window?
   frontline-strength-ok?
   vis-enemy-val
   eff-enemy-val
   strength-ratio
   active-spike-eta-sec))

;; Single-authority telemetry posture mapping from canonical Layer 3 `op-mode`.
(define (resolve-runtime-fap-posture
         #:op-mode [op-mode #f]
         #:defending-home? [defending-home? #f]
         #:army-at-home? [army-at-home? #f]
         #:mass-staging? [mass-staging? #f]
         #:any-combat-fight? [any-combat-fight? #f]
         #:fallback-posture-thunk [fallback-thunk (lambda () 'hold)])
  (case op-mode
    [(defend-home commit-push flank-rotate)
     (if any-combat-fight? 'attack 'hold)]
    [(regroup-stage pre-arc-hold)
     'hold]
    [(retreat-regroup)
     (if (or defending-home? army-at-home?)
         (if any-combat-fight? 'attack 'hold)
         'retreat)]
    [else
     (define raw-pos (fallback-thunk))
     (cond
       [(and (eq? raw-pos 'retreat) (or defending-home? army-at-home?))
        (if any-combat-fight? 'attack 'hold)]
       [(and mass-staging? (not defending-home?)) 'hold]
       [else raw-pos])]))

;; =============================================================================
;; 7. Staging, In-Production, Pre-Arc, AA Peel & Rally Operational Helpers
;; =============================================================================

;; Computes effective enemy capital-air and contested anti-air counts for staging
;; (preserving `door-state` 60s capital-air memory keys shared with combat micro).
(define (compute-staging-enemy-air-and-aa-counts
         #:frame [frame 0]
         #:enemy-units [enemy-units '()]
         #:owm-known-counts [owm-kc #f]
         #:door-state [ds #f]
         #:perception [fp #f])
  (define cur-frame (if (exact-integer? frame) frame 0))
  (define fp-ok? (frame-perception? fp))
  (define vis-cap
    (if fp-ok?
        (for/sum ([s (in-list STAGING-CAP-AIR-SYMS)]) (fp-enemy-count fp s))
        (for/sum ([e (in-list (or enemy-units '()))]
                  #:when (and (rec-vis-live? e) (memq (rec-canon-sym e) STAGING-CAP-AIR-SYMS)))
          1)))
  (define owm-cap
    (if (hash? owm-kc)
        (for/sum ([s (in-list STAGING-CAP-AIR-SYMS)]) (hash-ref owm-kc s 0))
        0))
  (define rt-cap
    (if (hash? ds)
        (let ([pf (hash-ref ds 'l33-last-cap-air-frame -99999)]
              [pc (hash-ref ds 'l33-last-cap-air-cnt 0)])
          (cond
            [(>= vis-cap 3)
             (define mx (max vis-cap owm-cap))
             (hash-set! ds 'l33-last-cap-air-frame cur-frame)
             (hash-set! ds 'l33-last-cap-air-cnt mx)
             mx]
            [(and (>= cur-frame pf)
                  (<= (- cur-frame pf) OP-CAP-AIR-MEMORY-FRAMES)
                  (>= pc 3))
             pc]
            [else 0]))
        0))
  (define vis-aa
    (for/sum ([e (in-list (or enemy-units '()))]
              #:when (and (rec-vis-live? e) (memq (rec-canon-sym e) STAGING-AA-CONTEST-SYMS)))
      1))
  (define owm-aa
    (if (hash? owm-kc)
        (for/sum ([s (in-list STAGING-AA-CONTEST-SYMS)]) (hash-ref owm-kc s 0))
        0))
  (values (max vis-cap owm-cap rt-cap) (max vis-aa owm-aa)))

;; Computes in-production combat unit counts from active production building orders,
;; Zerg eggs, and Protoss warping-in Gateway units / ready affordable Warp Gates.
;; Returns `(values in-prod-ht ready-warp-gates)`.
(define (compute-staging-in-prod-counts
         #:race [race 'Unknown]
         #:ally-buildings [ally-bldgs '()]
         #:ally-units [ally-units '()]
         #:minerals [minerals 0]
         #:supply-left [supply-left 0])
  (define in-prod-ht (make-hasheq))
  (for ([b (in-list (or ally-bldgs '()))] #:when (hash? b))
    (define psym
      (case (hash-ref b 'order-ability-id 0)
        [(560 562) 'marine]
        [(563) 'marauder]
        [(561) 'reaper]
        [(595) 'hellion]
        [(621) 'banshee]
        [(624) 'viking-fighter]
        [(916) 'zealot]
        [(917) 'stalker]
        [(921) 'sentry]
        [(922) 'adept]
        [(919) 'high-templar]
        [(920) 'dark-templar]
        [(946) 'phoenix]
        [(950) 'void-ray]
        [(954) 'oracle]
        [(948) 'carrier]
        [(955) 'tempest]
        [(979) 'immortal]
        [(978) 'colossus]
        [(994) 'disruptor]
        [else #f]))
    (when psym
      (hash-set! in-prod-ht psym (add1 (hash-ref in-prod-ht psym 0)))))
  (for ([au (in-list (or ally-units '()))] #:when (and (hash? au) (eq? (rec-raw-sym au) 'egg)))
    (define psym
      (case (hash-ref au 'order-ability-id 0)
        [(1343) 'zergling]
        [(1351) 'roach]
        [(1345) 'hydralisk]
        [(1346) 'mutalisk]
        [(1353) 'corruptor]
        [else 'combat-egg]))
    (hash-set! in-prod-ht psym (add1 (hash-ref in-prod-ht psym 0))))
  (define ready-wgs
    (if (eq? race 'Protoss)
        (for/list ([b (in-list (or ally-bldgs '()))]
                   #:when (and (hash? b)
                               (eq? (op-canon-struct-sym (rec-raw-sym b)) 'warp-gate)
                               (fl>= (fl->safe (hash-ref b 'build-progress 1.0) 1.0)
                                     SC2-BUILD-COMPLETE-PROGRESS)
                               (<= (hash-ref b 'order-count 0) 0)
                               (not (eq? (hash-ref b 'warp-ready? #t) #f))
                               (not (memq 'warp-gate-cooldown (hash-ref b 'buffs '())))))
          b)
        '()))
  (when (eq? race 'Protoss)
    (for ([au (in-list (or ally-units '()))] #:when (hash? au))
      (define ut (rec-canon-sym au))
      (when (and (memq ut '(zealot stalker sentry adept high-templar dark-templar))
                 (fl< (fl->safe (hash-ref au 'build-progress 1.0) 1.0)
                      SC2-BUILD-COMPLETE-PROGRESS))
        (hash-set! in-prod-ht ut (add1 (hash-ref in-prod-ht ut 0)))))
    (define min-bank (inexact->exact (max 0 (floor (fl->safe minerals 0.0)))))
    (define sup-left (inexact->exact (max 0 (floor (fl->safe supply-left 0.0)))))
    (when (and (>= min-bank OP-WARP-GATE-MIN-COST) (>= sup-left 2))
      (define wg-afford (min (length ready-wgs)
                             (quotient min-bank OP-WARP-GATE-MIN-COST)
                             (quotient sup-left 2)))
      (when (> wg-afford 0)
        (hash-set! in-prod-ht 'warp-gate-ready
                   (+ (hash-ref in-prod-ht 'warp-gate-ready 0) wg-afford)))))
  (values in-prod-ht ready-wgs))

;; Selects non-engaged combat candidates eligible for `'pre-arc-hold` crescent formation
;; using O(A) spatial-grid prefiltering when `FramePerception` is available.
(define (select-pre-arc-candidates
         #:combat-units [combat-units '()]
         #:enemy-units [enemy-units '()]
         #:handled-tags [handled-tags (seteqv)]
         #:skip-tags [skip-tags (seteqv)]
         #:perception [fp #f])
  (define fp-ok? (frame-perception? fp))
  (define e-grid (and fp-ok? (frame-perception-enemy-all-grid fp)))
  (define live-ec
    (for/list ([e (in-list (if fp-ok? (frame-perception-enemy-combat-units fp) (or enemy-units '())))]
               #:when (and (rec-live-combat-record? e) (not (rec-snapshot? e)) (rec-xy? e)))
      e))
  (for/list ([u (in-list (or combat-units '()))]
             #:when (and (hash? u)
                         (let ([uid (hash-ref u 'id -1)]
                               [ux (rec-x u 0.0)]
                               [uy (rec-y u 0.0)])
                           (and (exact-integer? uid) (> uid 0)
                                (not (set-member? handled-tags uid))
                                (not (set-member? skip-tags uid))
                                (not (memq (rec-raw-sym u)
                                           '(overlord overseer overseer-siege-mode observer
                                             observer-siege-mode raven medivac
                                             warp-prism warp-prism-phasing)))
                                (not (and (pair? live-ec)
                                          (or (not e-grid)
                                              (> (fp-grid-count-within e-grid ux uy 14.0 #:include-bldgs? #f) 0))
                                          (for/or ([e (in-list live-ec)])
                                            (fl<= (dist2d-fl ux uy (rec-x e 9999.0) (rec-y e 9999.0)) 14.0))))))))
    u))

;; Operational force-split peeling minimal local AA against harassing enemy Liberators
;; (`<= 18t` of owned TH) without pulling the main army (`>= 25t` away) off an active fight.
;; Returns `(values actions peeled-ids harass-ids harass-ths)`.
(define (plan-liberator-home-aa-peel
         #:live-obs? [live-obs? #t]
         #:ally-units [ally-units '()]
         #:combat-units [combat-units '()]
         #:enemy-units [enemy-units '()]
         #:base-x [base-x 32.5]
         #:base-y [base-y 32.5]
         #:combat-should-engage? [combat-should-engage? #f]
         #:handled-tags [handled-tags (seteqv)]
         #:skip-tags [skip-tags (seteqv)]
         #:can-attack-air-fn [can-attack-air-fn #f]
         #:select-peel-fn [select-peel-fn #f]
         #:perception [fp #f])
  (define harass-ids (mutable-seteqv))
  (define harass-ths '())
  (define peeled-ids (mutable-seteqv))
  (define actions-rev '())
  (define fp-ok? (frame-perception? fp))
  (define fbx (fl->safe base-x 32.5))
  (define fby (fl->safe base-y 32.5))
  (when (and live-obs?
             (pair? combat-units)
             (procedure? select-peel-fn)
             (procedure? can-attack-air-fn)
             (or (not fp-ok?)
                 (> (+ (fp-enemy-count fp 'liberator)
                       (fp-enemy-count fp 'liberator-ag)
                       (fp-enemy-count fp 'oracle)
                       (fp-enemy-count fp 'banshee))
                    0))) ; physics: O(1) perception guard for mineral-line air raiders
    (define th-pts
      (for/list ([b (in-list (if fp-ok? (frame-perception-ally-ths fp) '()))]
                 #:when (rec-xy? b))
        (cons (rec-x b fbx) (rec-y b fby))))
    (when (pair? th-pts)
      (define harassing-elibs
        (for/list ([e (in-list (or enemy-units '()))]
                   #:when (and (hash? e)
                               (not (rec-snapshot? e))
                               (memq (rec-canon-sym e) '(liberator liberator-ag oracle banshee))
                               (exact-integer? (hash-ref e 'id #f)) (> (hash-ref e 'id 0) 0)
                               (rec-xy? e)
                               (let ([ex0 (rec-x e 9999.0)] [ey0 (rec-y e 9999.0)])
                                 (for/or ([tp (in-list th-pts)])
                                   (fl<= (dist2d-fl ex0 ey0 (car tp) (cdr tp)) 18.0)))))
          e))
      (when (pair? harassing-elibs)
        (define tot-csup
          (for/sum ([cu (in-list combat-units)] #:when (hash? cu))
            (unit-sup-val cu)))
        (define e-grid (and fp-ok? (frame-perception-enemy-all-grid fp)))
        (for ([elib (in-list harassing-elibs)])
          (define elib-id (hash-ref elib 'id -1))
          (define elx (rec-x elib fbx))
          (define ely (rec-y elib fby))
          (define near-th
            (for/fold ([bt #f] [bd 18.5] #:result bt) ([tp (in-list th-pts)])
              (define d (dist2d-fl elx ely (car tp) (cdr tp)))
              (if (fl< d bd) (values tp d) (values bt bd))))
          (when near-th
            (define distant-allies
              (for/list ([cu (in-list combat-units)]
                         #:when (and (rec-xy? cu)
                                     (fl>= (dist2d-fl (rec-x cu fbx) (rec-y cu fby)
                                                      (car near-th) (cdr near-th))
                                           25.0)))
                cu))
            (define main-army-fighting?
              (and (>= (length distant-allies) 4)
                   (or (for/or ([da (in-list distant-allies)])
                         (let ([dax (rec-x da 0.0)] [day (rec-y da 0.0)])
                           (and (or (not e-grid)
                                    (> (fp-grid-count-within e-grid dax day OP-LOCAL-CLASH-RADIUS #:include-bldgs? #f) 0))
                                (for/or ([e2 (in-list (or enemy-units '()))])
                                  (and (rec-live-combat-record? e2)
                                       (not (rec-snapshot? e2))
                                       (not (eqv? (hash-ref e2 'id -2) elib-id))
                                       (rec-xy? e2)
                                       (fl<= (dist2d-fl dax day (rec-x e2 9999.0) (rec-y e2 9999.0))
                                             OP-LOCAL-CLASH-RADIUS))))))
                       (and (>= (length distant-allies) 6) combat-should-engage?))))
            (define aa-cands
              (for/list ([u (in-list (or ally-units '()))]
                         #:when (and (rec-xy? u)
                                     (let ([uid (hash-ref u 'id -1)]
                                           [ut (rec-raw-sym u)])
                                       (and (exact-integer? uid) (> uid 0)
                                            (can-attack-air-fn ut)
                                            (not (memq ut '(scv probe drone mule)))
                                            (not (memq ut '(siege-tank-sieged liberator-ag lurker-burrowed
                                                            widow-mine-burrowed medivac warp-prism
                                                            warp-prism-phasing observer overseer
                                                            overseer-siege-mode)))
                                            (not (set-member? handled-tags uid))
                                            (not (set-member? skip-tags uid))
                                            (not (set-member? peeled-ids uid))))))
                u))
            (define peeled-aa (select-peel-fn aa-cands elx ely main-army-fighting? tot-csup))
            (for ([pu (in-list peeled-aa)])
              (define pid (hash-ref pu 'id -1))
              (when (and (exact-integer? pid) (> pid 0))
                (set-add! peeled-ids pid)
                (set! actions-rev (cons (list 'attack-unit pid elib-id) actions-rev))))
            (when (and main-army-fighting? (pair? peeled-aa))
              (set-add! harass-ids elib-id)
              (set! harass-ths (cons near-th harass-ths))))))))
  (values (reverse actions-rev) peeled-ids harass-ids harass-ths))

;; Filters home-side dedicated harass trickles when staging is active while preserving
;; already-forward raiders (`> 36t` from Main) and solo air/reaper harassers.
(define (filter-harass-pack-for-staging raw-units staging-active? base-x base-y)
  (if (and staging-active? (pair? raw-units))
      (let ([fbx (fl->safe base-x 32.5)]
            [fby (fl->safe base-y 32.5)]
            [type-cnts
             (for/fold ([ht (hasheq)]) ([u (in-list raw-units)])
               (define c (rec-canon-sym u))
               (hash-set ht c (add1 (hash-ref ht c 0))))])
        (filter (lambda (u)
                  (define c (rec-canon-sym u))
                  (define forward? (fl> (dist2d-fl (rec-x u fbx) (rec-y u fby) fbx fby) 36.0))
                  (or forward?
                      (case c
                        [(zergling) (>= (hash-ref type-cnts 'zergling 0) 6)]
                        [(hellion)  (>= (hash-ref type-cnts 'hellion 0) 4)]
                        [(mutalisk) (>= (hash-ref type-cnts 'mutalisk 0) 6)]
                        [(adept)    (>= (hash-ref type-cnts 'adept 0) 2)]
                        [else #t])))
                raw-units))
      raw-units))

;; Post-fight counter-attack latch after surviving an early heavy worker rush.
;; Mutates `rush-st` tracking keys and returns list of counter-attack unit IDs.
(define (evaluate-worker-rush-counterattack
         #:rush-state [rush-st #f]
         #:frame [frame 0]
         #:combat-units [combat-units '()]
         #:enemy-units [enemy-units '()]
         #:base-x [base-x 32.5]
         #:base-y [base-y 32.5]
         #:excluded-tag-sets [excluded-sets '()])
  (define cur-frame (if (exact-integer? frame) frame 0))
  (define fbx (fl->safe base-x 32.5))
  (define fby (fl->safe base-y 32.5))
  (if (not (hash? rush-st))
      '()
      (let ()
        (define-values (home-ew-cnt home-ec-cnt)
          (for/fold ([wc 0] [cc 0]) ([e (in-list (or enemy-units '()))])
            (if (and (rec-xy? e)
                     (fl<= (dist2d-fl fbx fby (rec-x e 9999.0) (rec-y e 9999.0)) 32.0))
                (if (memq (rec-canon-sym e) '(probe scv drone))
                    (values (add1 wc) cc)
                    (if (rec-live-combat-record? e)
                        (values wc (add1 cc))
                        (values wc cc)))
                (values wc cc))))
        (when (and (< cur-frame OP-WORKER-RUSH-EARLY-CUTOFF-FRAMES)
                   (= home-ec-cnt 0) (>= home-ew-cnt 8))
          (hash-set! rush-st 'saw-heavy-worker-rush? #t))
        (when (and (eq? (hash-ref rush-st 'saw-heavy-worker-rush? #f) #t)
                   (< home-ew-cnt 4) (= home-ec-cnt 0))
          (hash-set! rush-st 'survived-heavy-worker-rush? #t))
        (when (or (>= cur-frame OP-WORKER-RUSH-COUNTER-END-FRAMES) (>= home-ec-cnt 3))
          (hash-set! rush-st 'survived-heavy-worker-rush? #f))
        (if (and (eq? (hash-ref rush-st 'survived-heavy-worker-rush? #f) #t)
                 (< cur-frame OP-WORKER-RUSH-COUNTER-END-FRAMES)
                 (< home-ew-cnt 4)
                 (= home-ec-cnt 0)
                 (pair? combat-units))
            (let-values ([(zlt-c lng-c mar-c)
                          (for/fold ([z 0] [l 0] [m 0]) ([u (in-list combat-units)])
                            (case (rec-canon-sym u)
                              [(zealot) (values (add1 z) l m)]
                              [(zergling) (values z (add1 l) m)]
                              [(marine) (values z l (add1 m))]
                              [else (values z l m)]))])
              (if (or (>= zlt-c 2) (>= lng-c 6) (>= mar-c 2))
                  (for/list ([u (in-list combat-units)]
                             #:when (let ([uid (hash-ref u 'id -1)]
                                          [ut (rec-canon-sym u)])
                                      (and (exact-integer? uid) (> uid 0)
                                           (memq ut '(zealot zergling marine stalker adept roach reaper))
                                           (not (for/or ([st (in-list excluded-sets)])
                                                  (set-member? st uid))))))
                    (hash-ref u 'id -1))
                  '()))
            '()))))

;; Pushes a non-commit staging / pre-arc / vanguard-convergence anchor cleanly out to >= 16.5t
;; from any visible enemy `tempest` or `siege-tank-sieged` when the anchor lies outside 28.0t
;; of owned Town Halls, preventing staging balls from parking inside 13-14t siege arcs.
(define (enforce-staging-siege-arc-clearance
         ax0 ay0 vis-enemies own-th-pts home-x home-y
         #:pathable-fn [pathable-fn #f])
  (define fax0 (fl->safe ax0 home-x))
  (define fay0 (fl->safe ay0 home-y))
  (define fhx (fl->safe home-x fax0))
  (define fhy (fl->safe home-y fay0))
  (define near-own-th?
    (and (pair? own-th-pts)
         (for/or ([tp (in-list own-th-pts)])
           (fl<= (dist2d-fl fax0 fay0 (car tp) (cdr tp))
                 OP-SIEGE-ARC-HOME-GUARD-RADIUS))))
  (define siege-threats
    (if near-own-th?
        '()
        (for/list ([e (in-list (or vis-enemies '()))]
                   #:when (and (hash? e)
                               (not (rec-snapshot? e))
                               (rec-xy? e)
                               (let ([raw (rec-raw-sym e)]
                                     [cs (rec-canon-sym e)])
                                 (or (eq? cs 'tempest)
                                     (eq? raw 'siege-tank-sieged)
                                     (and (eq? cs 'siege-tank)
                                          (eq? (hash-ref e 'sieged #f) #t))))))
          (cons (rec-x e 9999.0) (rec-y e 9999.0))))) ; physics: off-map sentinel coord
  (define (min-siege-dist px py)
    (for/fold ([md +inf.0]) ([sp (in-list siege-threats)])
      (flmin md (dist2d-fl px py (car sp) (cdr sp)))))
  (cond
    [(or near-own-th?
         (null? siege-threats)
         (fl>= (min-siege-dist fax0 fay0) OP-SIEGE-ARC-STANDOFF-CLEARANCE))
     (cons fax0 fay0)]
    [else
     (define target-r (fl+ OP-SIEGE-ARC-STANDOFF-CLEARANCE 0.05)) ; physics: +0.05t IEEE safety margin above 16.5t
     (define (push-out start-x start-y home-wt)
       (let loop ([cx start-x] [cy start-y] [step 0])
         (if (>= step 8) ; governor-param: max 8 multi-siege clearance iterations
             (cons cx cy)
             (let ([viol
                    (for/fold ([bsp #f] [bd OP-SIEGE-ARC-STANDOFF-CLEARANCE] #:result bsp)
                              ([sp (in-list siege-threats)])
                      (define d (dist2d-fl cx cy (car sp) (cdr sp)))
                      (if (fl< d bd) (values sp d) (values bsp bd)))])
               (if (not viol)
                   (cons cx cy)
                   (let* ([sx (car viol)]
                          [sy (cdr viol)]
                          [udx (fl- cx sx)]
                          [udy (fl- cy sy)]
                          [ud (flsqrt (fl+ (fl* udx udx) (fl* udy udy)))]
                          [hdx (fl- fhx sx)]
                          [hdy (fl- fhy sy)]
                          [hd (flsqrt (fl+ (fl* hdx hdx) (fl* hdy hdy)))]
                          [urx (if (fl> ud 1e-4) (fl/ udx ud) (if (fl> hd 1e-4) (fl/ hdx hd) -1.0))]
                          [ury (if (fl> ud 1e-4) (fl/ udy ud) (if (fl> hd 1e-4) (fl/ hdy hd) 0.0))]
                          [hrx (if (fl> hd 1e-4) (fl/ hdx hd) urx)]
                          [hry (if (fl> hd 1e-4) (fl/ hdy hd) ury)]
                          [dot-uh (fl+ (fl* urx hrx) (fl* ury hry))]
                          [w-u (fl- 1.0 home-wt)]
                          [bx (if (fl>= dot-uh -0.15) ; governor-param: forward-hemisphere blend threshold
                                  (fl+ (fl* w-u urx) (fl* home-wt hrx))
                                  hrx)]
                          [by (if (fl>= dot-uh -0.15) ; governor-param: forward-hemisphere blend threshold
                                  (fl+ (fl* w-u ury) (fl* home-wt hry))
                                  hry)]
                          [bn (flsqrt (fl+ (fl* bx bx) (fl* by by)))]
                          [rx (if (fl> bn 1e-4) (fl/ bx bn) hrx)]
                          [ry (if (fl> bn 1e-4) (fl/ by bn) hry)]
                          [nx0 (flmax 4.0 (fl+ sx (fl* target-r rx)))] ; physics: >= 4.0t playable map border margin
                          [ny0 (flmax 4.0 (fl+ sy (fl* target-r ry)))]) ; physics: >= 4.0t playable map border margin
                     (loop nx0 ny0 (add1 step))))))))
     (define cand1 (push-out fax0 fay0 0.40)) ; governor-param: 60% radial-away + 40% homeward blend
     (cond
       [(and (fl>= (min-siege-dist (car cand1) (cdr cand1)) OP-SIEGE-ARC-STANDOFF-CLEARANCE)
             (or (not (procedure? pathable-fn))
                 (pathable-fn (car cand1) (cdr cand1))))
        cand1]
       [else
        (define cand2 (push-out fax0 fay0 1.0)) ; governor-param: 100% homeward axis fallback
        (if (and (fl>= (min-siege-dist (car cand2) (cdr cand2)) OP-SIEGE-ARC-STANDOFF-CLEARANCE)
                 (or (not (procedure? pathable-fn))
                     (pathable-fn (car cand2) (cdr cand2))))
            cand2
            (cons fhx fhy))])]))

;; Computes cohesive rally point, command (`'move` vs `'attack-pos`), and eligible
;; staging reinforcements using `FramePerception` spatial prefiltering.
;; Returns `(values stage-x stage-y stg-cmd stage-cands)`.
(define (compute-mass-stage-rally-plan
         #:combat-units [combat-units '()]
         #:enemy-units [enemy-units '()]
         #:enemy-within-14-of-th? [enemy-within-14-of-th? #f]
         #:live-owned-townhalls [live-ths 1]
         #:base-x [base-x 32.5]
         #:base-y [base-y 32.5]
         #:nat-x [nat-x base-x]
         #:nat-y [nat-y base-y]
         #:third-x [third-x nat-x]
         #:third-y [third-y nat-y]
         #:enemy-x [enemy-x 160.5]
         #:enemy-y [enemy-y 160.5]
         #:mining-frontier-anchor [mining-frontier-anchor #f]
         #:ally-ths [ally-ths '()]
         #:mineral-patches [mineral-patches '()]
         #:excluded-tag-sets [excluded-sets '()]
         #:solo-harass-exempt-fn [solo-exempt-fn #f]
         #:perception [fp #f])
  (define fbx (fl->safe base-x 32.5))
  (define fby (fl->safe base-y 32.5))
  (define fnx (fl->safe nat-x fbx))
  (define fny (fl->safe nat-y fby))
  (define fex (fl->safe enemy-x 160.5))
  (define fey (fl->safe enemy-y 160.5))
  (define fp-ok? (frame-perception? fp))
  (define eff-ths
    (cond
      [(and (list? ally-ths) (pair? ally-ths)) ally-ths]
      [fp-ok? (frame-perception-ally-ths fp)]
      [else '()]))
  (define vis-ec
    (for/list ([e (in-list (if fp-ok? (frame-perception-enemy-combat-units fp) (or enemy-units '())))]
               #:when (and (rec-vis-live? e) (rec-live-combat-record? e)))
      e))
  (define spine-pt
    (compute-active-mining-spine-anchor
     eff-ths fex fey
     #:mineral-patches mineral-patches
     #:explicit-anchor mining-frontier-anchor
     #:fallback-pt #f))
  (define enemy-at-main?
    (for/or ([e (in-list vis-ec)])
      (fl<= (dist2d-fl (rec-x e 9999.0) (rec-y e 9999.0) fbx fby) 20.0)))
  (define-values (stage-x stage-y)
    (cond
      [enemy-within-14-of-th?
       (cond
         [(and spine-pt (not enemy-at-main?))
          (if (and (pair? vis-ec) (pair? eff-ths))
              (let* ([ex-1 (rec-x (car vis-ec) (car spine-pt))]
                     [ey-1 (rec-y (car vis-ec) (cdr spine-pt))]
                     [best-th
                      (for/fold ([bt #f] [bd +inf.0] #:result bt)
                                ([th (in-list eff-ths)] #:when (rec-xy? th))
                        (define thx (rec-x th fbx))
                        (define thy (rec-y th fby))
                        (define d (dist2d-fl thx thy ex-1 ey-1))
                        (if (fl< d bd) (values (cons thx thy) d) (values bt bd)))])
                (if best-th
                    (values (car best-th) (cdr best-th))
                    (values (car spine-pt) (cdr spine-pt))))
              (values (car spine-pt) (cdr spine-pt)))]
         [else
          (let* ([dx (fl- fnx fbx)]
                 [dy (fl- fny fby)]
                 [d (flmax 1.0 (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))]
                 [step (flmin 5.0 (fl* 0.35 d))])
            (values (fl+ fbx (fl* step (fl/ dx d)))
                    (fl+ fby (fl* step (fl/ dy d)))))])]
      [spine-pt
       (values (car spine-pt) (cdr spine-pt))]
      [(>= (or live-ths 1) 3)
       (values (fl->safe third-x fnx) (fl->safe third-y fny))]
      [else
       (values fnx fny)]))
  (define stage-th-pts
    (for/list ([th (in-list eff-ths)] #:when (rec-xy? th))
      (cons (rec-x th fbx) (rec-y th fby))))
  (define cleared-stage-pt
    (if enemy-within-14-of-th?
        (cons stage-x stage-y)
        (enforce-staging-siege-arc-clearance
         stage-x stage-y vis-ec stage-th-pts fbx fby)))
  (define eff-stage-x (car cleared-stage-pt))
  (define eff-stage-y (cdr cleared-stage-pt))
  (define e-grid (and fp-ok? (frame-perception-enemy-all-grid fp)))
  (define stage-cands
    (for/list ([u (in-list (or combat-units '()))]
               #:when (let* ([uid (hash-ref u 'id -1)]
                             [ut (rec-raw-sym u)]
                             [ux (rec-x u fbx)]
                             [uy (rec-y u fby)]
                             [dx (fl- ux eff-stage-x)]
                             [dy (fl- uy eff-stage-y)])
                        (and (exact-integer? uid) (> uid 0)
                             (not (for/or ([st (in-list excluded-sets)]) (set-member? st uid)))
                             (not (and (procedure? solo-exempt-fn) (solo-exempt-fn u)))
                             (not (memq ut '(overlord overseer observer warp-prism warp-prism-phasing
                                             medivac queen carrier swarm-host swarm-host-mp
                                             siege-tank-sieged widow-mine-burrowed lurker-burrowed
                                             liberator liberator-ag)))
                             (not (and (pair? vis-ec)
                                       (or (not e-grid)
                                           (> (fp-grid-count-within e-grid ux uy 14.0 #:include-bldgs? #f) 0))
                                       (for/or ([e (in-list vis-ec)])
                                         (fl<= (dist2d-fl ux uy (rec-x e 9999.0) (rec-y e 9999.0)) 14.0))))
                             (fl> (fl+ (fl* dx dx) (fl* dy dy)) 100.0))))
      u))
  (values eff-stage-x eff-stage-y (if (null? vis-ec) 'move 'attack-pos) stage-cands))
