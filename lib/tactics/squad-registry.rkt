#lang racket/base

;; =============================================================================
;; `lib/tactics/squad-registry.rkt`
;; Single-Owner Squad Partition, Convoy Merge Law & 4-State Schmitt-Trigger FSM
;;
;; Enforces bijective unit-tag ownership across bounded canonical squads:
;;   - 'home-defense      (CG 2)
;;   - 'main-army         (CG 1)
;;   - 'reinforce-staging (CG 3)
;;   - 'harass-prong-a    (CG 4)
;;   - 'harass-prong-b    (CG 5)
;;   - 'detectors-support (tethered to 'main-army or 'home-defense)
;; =============================================================================

(require (for-syntax racket/base)
         racket/promise
         racket/flonum
         racket/list
         racket/math
         racket/set
         "../sc2-game-constants.rkt"
         (only-in "../sc2-pathing.rkt" balanced-ground-point grid-cell-positive?)
         "../perception/frame-perception.rkt"
         (only-in "../sc2-common.rkt" unit-in-stasis?)
         "../opponent-world-model.rkt"
         "../neural/goal-cortex.rkt"
         "tactics-types.rkt"
         "reaper-height.rkt"
         "battery-rally.rkt"
         "rally-point.rkt"
         "../plan/opening-muster.rkt"
         (only-in "retreat-route.rkt" withdrawal-step walkable-segment?
                  quantize-minimap OFFSCREEN-MINIMAP-GRID-TILES)
         "combat-sim.rkt"
         (only-in "detector-cover.rkt" exposing-detector? live-weapon-contact?)
         (only-in "transport-drop-micro.rkt"
                  COUNTER-DROP-DEFENSE-POWER-MULT
                  COUNTER-DROP-MAX-ARMY-PULL-FRACTION)
         (only-in "concave-positioning.rkt"
                  STAGE-SPINE-ACTIVE-HARVESTERS
                  compute-active-mining-spine-anchor))

(provide
 add-force-member
 excess-interceptor-value
 raider-in-worker-range?
 SQUAD-TENURE-MIN-FRAMES
 HOME-CLEAR-MERGE-FRAMES
 SQUAD-STAGE-DWELL-FRAMES
 SQUAD-COMMIT-DWELL-FRAMES
 SQUAD-RETREAT-DWELL-FRAMES
 OWN-TERRITORY-RADIUS-TILES
 CONVOY-LINK-DIST-TILES
 CONVOY-MIN-SUPPLY
 HARASS-RETREAT-ENTER-DIST
 HARASS-RETREAT-EXIT-DIST
 CASTER-RETREAT-ENTER-DIST
 CASTER-RETREAT-EXIT-DIST
 HARASS-MODE-MIN-DWELL-FRAMES
 MULTIPRONG-CORTEX-DRIVE-MIN
 MULTIPRONG-MIN-SUPPLY-USED
 MULTIPRONG-MAX-COHORT-SUPPLY
 MULTIPRONG-ENEMY-ARMY-CLEAR-DIST
 PRO-SNOWBALL-FINISHER-START-FRAME
 PRO-SNOWBALL-FINISHER-MIN-WIN-PROB
 PRO-SNOWBALL-FINISHER-MIN-SUPPLY
 PRO-SNOWBALL-FINISHER-MIN-ARMY-MULT
 PRO-SNOWBALL-FINISHER-MIN-INCOME-MULT
 NEG-SLOPE-WINDOW-FRAMES
 NEG-SLOPE-LOSS-RATIO
 NEG-SLOPE-MAX-PARITY
 HARASS-WORKER-FOCUS-DEFENDER-MAX
 raid-aa-tower?
 raid-detector-sensitive?
 HARASS-RAIDER-RETREAT-DEFENDER-MIN
 COHORT-RETREAT-TEMPEST-CLEAR-DIST
 TEMPEST-MUSTER-MIN-COHESION-FRAC
 ONBASE-TANK-SYNC-MIN-TANKS
 ONBASE-TANK-SYNC-MAX-WAIT-FRAMES
 OUTER-RUNBY-GARRISON-MIN-BASES
 current-tactical-goal-directive
 (struct-out squad-record)
 (struct-out squad-registry)
 (struct-out owm-tactical-context)
 make-squad-registry
 reset-squad-registry!
 extract-owm-tactical-context
 extract-tactical-bilateral-attrition
 select-exposed-outer-enemy-expansion
 compute-behind-mineral-line-harass-xy
 compute-air-corner-sweep-ring
 squad-registry-owner-of
 squad-registry-drop-objective
 squad-registry-raiding?
 squad-registry-tags-for
 squad-registry-dispatch-counts
 confirmed-natural-door
 occupied-wall-guard
 ling-at-damaged-building?
 sweep-pad-status
 sweep-pad-cleared?
 squad-registry-sweep-target
 squad-registry-observer-patrols
 OBSERVER-CLOAK-STANDOFF-TILES
 verify-squad-partition-disjoint!
 detect-imminent-power-spike-eta
 step-squad-registry!)

(define current-tactical-goal-directive (make-parameter #f))

(define-syntax (sq-owm-bilateral-attrition-if-bound stx)
  (syntax-case stx ()
    [(_ expr)
     (if (identifier-binding #'owm-bilateral-attrition)
         #'(owm-bilateral-attrition expr)
         #'#f)]))

;; -----------------------------------------------------------------------------
;; 1. Constants (Physics & Governor Parameters)
;; -----------------------------------------------------------------------------

(define SQUAD-TENURE-MIN-FRAMES 68)        ; governor-param: 3.0s anti-thrash squad assignment lockout
(define HOME-CLEAR-MERGE-FRAMES 64)        ; governor-param: 2.86s clear dwell before merging HomeDefense
(define WAVE-CONTACT-SPAN (SC2-SECONDS->FRAMES 15.0)) ; governor-param: require pressure across multiple short skirmishes
(define WAVE-CLEAR-LIMIT (SC2-SECONDS->FRAMES 45.0)) ; governor-param: allow a production cycle and reinforcement travel
(define SQUAD-STAGE-DWELL-FRAMES 18)       ; governor-param: 0.80s minimum dwell in Stage before Commit
(define SQUAD-COMMIT-DWELL-FRAMES 45)      ; governor-param: 2.01s minimum dwell in Commit before Retreat
(define SQUAD-RETREAT-DWELL-FRAMES 56)     ; governor-param: 2.50s minimum dwell in Retreat before Regroup
(define OWN-TERRITORY-RADIUS-TILES 38.0)   ; physics: 38.0t own-base defense perimeter (non-retreat zone)
(define CONVOY-LINK-DIST-TILES 14.0)       ; physics: 14.0t proximity at which ReinforceStaging merges
(define CONVOY-POCKET-RADIUS 9.0) ; physics: arrival radius around the rear staging point
(define CONVOY-REAR-STAGING-OFFSET-TILES 23.0) ; physics: 23.0t safe convoy staging pocket (20..26t behind vanguard)
(define ESCORT-PRISM-MIN-MAIN-SUPPLY 26.0) ; pro-data: >=26.0 combat supply unlocks 1st WarpPrism main-army escort
(define COMMIT-PRISM-GROUND-SUPPLY 8.0) ; governor-param: two 4-supply cheese waves can cover a reinforcement Prism
(define CONVOY-INTERDICT-RADIUS 18.0)      ; physics: 18.0t corridor enemy interdiction scan radius
(define CONVOY-MIN-SUPPLY 6.0)             ; governor-param: minimum quantum supply for cross-map convoy
(define CONVOY-MAIN-FRAC 0.25)             ; governor-param: convoy supply fraction relative to MainArmy
(define CONVOY-CORRIDOR-RATIO 1.35)        ; governor-param: trade-ratio floor to march convoy past enemies
(define HARASS-MAX-SUPPLY-FRAC 0.20)       ; governor-param: max fraction of combat supply in HarassProngs
(define COHERE-BASE-RADIUS 4.5)            ; physics: base squad gathering radius in tiles
(define COHERE-PER-UNIT-SLOPE 0.16)        ; physics: gathering radius growth per squad member
(define COHERE-MIN-RADIUS 5.0)             ; physics: minimum p80 cohesion radius in tiles
(define COHERE-MAX-RADIUS 10.5)            ; physics: maximum p80 cohesion radius in tiles
(define HARASS-RETREAT-ENTER-DIST 16.0)    ; physics: 16.0t Schmitt enter horizon for harasser/Oracle AA threat
(define HARASS-RETREAT-EXIT-DIST 24.0)     ; physics: 24.0t Schmitt exit horizon clears AA pursuit before re-commit
(define CASTER-RETREAT-ENTER-DIST 11.0)    ; physics: 11.0t Schmitt enter horizon for weaponless caster / stealth pullback
(define CASTER-RETREAT-EXIT-DIST 16.0)     ; physics: 16.0t Schmitt exit horizon for weaponless caster / stealth pullback
(define HARASS-MODE-MIN-DWELL-FRAMES 64)   ; governor-param: 2.86s minimum mode dwell eliminates 1..2s reversal thrashing
(define MULTIPRONG-CORTEX-DRIVE-MIN 0.58)  ; governor-param: >=0.58 Cortex push/sweep unlocks multi-prong outer-base pressure
(define MULTIPRONG-CORTEX-HOLD-MIN 0.48)   ; governor-param: 0.48 Schmitt hold floor preserves active multi-prong cohort
(define MULTIPRONG-MIN-SUPPLY-USED 64)     ; pro-data: >=64 supply midgame multi-prong drop/raider threshold
(define MULTIPRONG-MAX-COHORT-SUPPLY 16.0) ; pro-data: <=16 supply bounded multi-prong raid/flank sub-cohort
(define MULTIPRONG-MIN-COHORT-SUPPLY 6.0)  ; pro-data: >=6 supply minimum ground multi-prong cohort prevents trickle
(define MULTIPRONG-ENEMY-ARMY-CLEAR-DIST 22.0) ; physics: >=22.0t separation from main enemy army centroid
(define PRE-SPIKE-HOLD-MAX-ETA-SEC 18.0)   ; physics: <=18.0s remaining completion ETA holds push for power spike
(define PRE-SPIKE-HOLD-MIN-PROGRESS 0.75)  ; physics: >=75% completion threshold for imminent power-spike staging hold
(define PRE-SPIKE-HOLD-MAX-HOME-THR 0.20)  ; governor-param: <0.20 imminent home threat enables peaceful pre-spike hold
(define ECON-LEAD-CONSOLIDATE-WORKERS 6.0) ; pro-data: >=6 net enemy workers killed marks significant economic lead
(define ECON-LEAD-CONSOLIDATE-RES-DIFF 500.0) ; physics: >500 net resources lost advantage confirms economic lead
(define ECON-LEAD-MIN-DIVE-TRADE-RATIO 1.25) ; governor-param: >=1.25x trade ratio required to dive when holding econ lead
(define ATTRITION-BREAKER-LOST-VAL 750.0)  ; physics: >=750 own resources lost in rolling 60s marks heavy bleed
(define ATTRITION-BREAKER-MAX-RATIO 0.55)  ; governor-param: <0.55x rolling-60s trade ratio trips circuit-breaker
(define ATTRITION-BREAKER-RELEASE-RATIO 1.35) ; governor-param: >=1.35x overwhelming trade ratio overrides circuit-breaker
(define POST-RETREAT-RALLY-HOLD-FRAMES 336) ; pro-data: 15.0s (336f) post-retreat/wipe rally-hold lock eliminates trickle-rally deaths
(define BASE-SWITCH-STALL-ROTATE-FRAMES 224) ; pro-data: 10.0s (224f) cohesive Pro base-switch rotation outside fortified choke
(define ARMY-GROWTH-STAGNATION-FRAMES 672) ; physics: 30.0s (672f) zero-growth window decays static can-reinforce-army?
(define BATTERY-LEASH-MAX-DIST-TILES 10.0) ; physics: <=10.0t front ShieldBattery/Bunker leash for low-escort anti-armor cores
(define OFFENSIVE-RALLY-FWD-ENTER-DIST 26.0) ; physics: >26.0t forward main-army activates offensive rally muster guard
(define OFFENSIVE-RALLY-FWD-EXIT-DIST 22.0)  ; physics: <=22.0t main-army fallback releases offensive rally muster guard
(define MIDGAME-RUNBY-START-FRAME 7392)      ; pro-data: 5:30 (7392f) midgame outer-base runby window start
(define MIDGAME-RUNBY-END-FRAME 15456)       ; pro-data: 11:30 (15456f) early-midgame runby window end
(define MIDGAME-RUNBY-MIN-ARMY-SUP 34.0)     ; pro-data: >=34.0 allied combat supply unlocks midgame runby prong
(define MIDGAME-RUNBY-MIN-COHORT-SUP 4.0)    ; pro-data: >=4.0 supply minimum runby cohort (8 Lings or 4 Hellions/Adepts/Zealots)
(define MIDGAME-RUNBY-MAX-COHORT-SUP 8.0)    ; pro-data: <=8.0 supply bounded midgame runby prong preserves main-army core
(define MIDGAME-RUNBY-MIN-RETAIN-SUP 24.0)   ; pro-data: >=24.0 supply retained in main-army after detaching runby prong
(define MIDGAME-RUNBY-RETREAT-PARITY 0.50)   ; governor-param: <0.50x local combat parity triggers runby retreat
;; W55-P0-3: Mid & Late-Game (>=8:00, no 11:30 cutoff) Low-Commitment 6-8 Supply Counter-Harass Prong
(define LATE-COUNTER-HARASS-START-FRAME 10752)   ; pro-data: 8:00 (10752f) mid/late counter-harass start (active through endgame)
(define LATE-COUNTER-HARASS-MIN-ARMY-SUP 44.0)   ; pro-data: >=44.0 allied combat supply unlocks late counter-harass prong
(define LATE-COUNTER-HARASS-MIN-COHORT-SUP 6.0)  ; pro-data: >=6.0 supply bounded counter-harass floor
(define LATE-COUNTER-HARASS-MAX-COHORT-SUP 8.0)  ; pro-data: <=8.0 supply bounded counter-harass ceiling
(define LATE-COUNTER-HARASS-MIN-RETAIN-SUP 36.0) ; pro-data: >=36.0 supply retained in main-army after detaching counter-harass
(define LATE-COUNTER-HARASS-MIN-UNITS 4)         ; pro-data: >=4 batched units preserves FP-8b cohort discipline
;; W50-P1-5, W54-P0-2 & W55-P0-2: Early-Wipe 6s Tactical Disengage, Outnumbered Defensive Retreat,
;; Own-Base Retreat Dwell Clamp, Upgrade-Deficit Commit Margin, Late-Game TvT Closeout, & All-Race Pre-Contact Cohesion
(define EARLY-WIPE-WINDOW-FRAMES 134)         ; physics: 6.0s (134f at 22.4 fps) rolling local combat loss window
(define EARLY-WIPE-LOSS-FRAC 0.25)            ; governor-param: >=25% local squad value lost in 6s triggers hard-disengage
(define EARLY-WIPE-MAX-EXCHANGE 0.60)         ; governor-param: <0.60x local kill/loss exchange ratio confirms losing wipe
(define EARLY-WIPE-DISENGAGE-HYST-FRAMES 112) ; governor-param: 5.0s (112f) hard-disengage retreat hysteresis
(define EARLY-WIPE-MIN-START-VAL 400.0)       ; physics: >=400 resource value floor prevents 1-unit skirmish false disengage
(define EARLY-WIPE-CORE-TH-BREACH-DIST 10.0)  ; physics: <=10.0t critically breached final TH forbids wipe disengage
(define EARLY-WIPE-CORE-TH-HP-FRAC 0.45)      ; physics: <45% Main TownHall HP+shield critical breach threshold
(define DEFEND-OUTNUMBERED-ENTER-PARITY 0.68) ; governor-param: <0.68x local parity in home-defense/defend-rush retreats behind intact inner base
(define DEFEND-MULTIBASE-CORE-RETREAT-PARITY 0.55) ; governor-param: <0.55x multi-base defense near Main TH allows 6-10s inner-muster retreat
(define DEFEND-OUTNUMBERED-EXIT-PARITY 0.72)  ; governor-param: >=0.72x pooled parity restores engagement after outnumbered defensive retreat
(define OWN-BASE-RETREAT-MAX-DWELL-FRAMES 180) ; governor-param: 8.0s (180f) max own-base retreat dwell prevents 468f retreat oscillation
(define UPGRADE-DEFICIT-PARITY-MARGIN-PER-2 0.15) ; governor-param: +0.15x extra commit parity margin per -2 net combat upgrade deficit
(define TVT-LATE-CLOSEOUT-START-FRAME 29568)  ; pro-data: 22:00 (1320s * 22.4fps = 29568f) late-game TvT closeout push horizon
(define TVT-LATE-CLOSEOUT-MIN-PARITY 1.35)    ; governor-param: >=1.35x army value advantage triggers TvT siege-leapfrog closeout push
(define TVT-LATE-CLOSEOUT-MIN-SUPPLY 60.0)    ; pro-data: >=60.0 combat supply floor for decisive late-game TvT closeout push
(define UNIVERSAL-STALEMATE-CLOSEOUT-START-FRAME 33600) ; pro-data: 25:00 (1500s * 22.4fps = 33600f) universal stalemate closeout horizon
(define UNIVERSAL-STALEMATE-CLOSEOUT-MIN-SUPPLY 60.0)   ; pro-data: >=60.0 allied combat supply stalemate closeout floor
(define UNIVERSAL-STALEMATE-CLOSEOUT-MIN-PARITY 1.80)   ; governor-param: >=1.80x armed parity triggers universal stalemate closeout
(define UNIVERSAL-STALEMATE-CLOSEOUT-MIN-WIN-PROB 0.85) ; governor-param: >=0.85 win probability triggers universal stalemate closeout
(define UNIVERSAL-STALEMATE-STAGE-STALL-FRAMES 2688)    ; governor-param: 120s (2688f) main-army 'stage stall without major engagement
(define UNIVERSAL-STALEMATE-LATCH-FRAMES 1344)          ; governor-param: 60s (1344f) stalemate closeout commit latch
(define PRECONTACT-COHESION-MIN-DIST 14.0)      ; physics: >14.0t pre-contact approach band outside immediate weapon fire
(define PRECONTACT-COHESION-TARGET-MIN-DIST 14.0) ; physics: >=14.0t target approach horizon for rally/counter-attack cohesion hold
(define PRECONTACT-COHESION-MAX-DIST 28.0)      ; physics: <=28.0t pre-contact / rally-to-front cohesion staging horizon
(define PRECONTACT-COHESION-MAX-P80-RADIUS 9.0) ; physics: <=9.0t p80 radius (<=18.0t combat diameter) around cohort median
(define PRECONTACT-COHESION-MIN-SUPPLY 16.0)    ; pro-data: >=16.0 supply real combat army (never delays early 1..4 unit skirmish)
(define PRECONTACT-COHESION-MAX-WAIT-FRAMES 112) ; governor-param: 5.0s (112f) max pre-contact muster timeout prevents permanent freeze
(define PRECONTACT-COHESION-RELEASE-COOLDOWN-FRAMES 134) ; governor-param: 6.0s (134f) post-timeout release window before re-gating
(define OFFBASE-DRIP-FEED-MIN-LOCAL-FRAC 0.75) ; governor-param: <0.75 local front mobile supply ratio triggers off-base muster hold
(define OFFBASE-DRIP-FEED-LOCAL-RADIUS 12.0) ; physics: 12.0t tight local front combat cluster radius
(define OFFBASE-DRIP-FEED-TRAIL-DIST 12.0) ; physics: >12.0t trailing reinforcement separation triggers muster regroup
(define OFFBASE-REINF-MERGE-RADIUS 12.0) ; physics: 12.0t tight off-base forward muster merge radius
(define OFFBASE-DRIP-FEED-MIN-ENEMY-SUP 6.0) ; pro-data: >=6.0 nearby visible enemy combat supply activates off-base drip-feed guard
(define OFFBASE-DRIP-FEED-MIN-MOBILE-SUP 10.0) ; pro-data: >=10.0 mobile combat supply activates off-base drip-feed cohesion guard
(define OFFBASE-MUSTER-ENEMY-CLEAR-DIST 14.0) ; physics: <=14.0t enemy weapon range kept clear of off-base reinforcement muster anchor
(define OFFBASE-MUSTER-SAFE-STANDOFF 15.5) ; physics: 15.5t safe forward muster standoff outside 14.0t enemy weapon range
(define OFFBASE-DRIP-FEED-MAX-WAIT-FRAMES 134) ; governor-param: 6.0s (134f) max off-base drip-feed muster timeout prevents stall
(define OFFBASE-DRIP-FEED-COOLDOWN-FRAMES 112) ; governor-param: 5.0s (112f) post-timeout release window before re-gating
(define WAVE-MUSTER-LOCAL-PARITY-MIN 0.72)     ; governor-param: >=72% pooled local supply vs enemy local threat releases universal wave muster
(define WAVE-MUSTER-COHESION-FRAC-MIN 0.70)    ; governor-param: >=70% mobile army grouped within 10.0t releases universal wave muster
(define WAVE-MUSTER-COHESION-RADIUS 10.0)      ; physics: 10.0t tight universal wave-muster grouping radius
(define WAVE-MUSTER-MAX-WAIT-FRAMES 134)       ; governor-param: 6.0s (134f) anti-stall timeout on universal wave-muster hold
(define WAVE-MUSTER-COOLDOWN-FRAMES 112)       ; governor-param: 5.0s (112f) post-timeout release window before re-gating wave muster
(define WAVE-MUSTER-MIN-ENEMY-SUP 6.0)         ; pro-data: >=6.0-supply enemy combat group activates universal wave-muster & pre-contact regroup
(define COHORT-RETREAT-SIEGE-TRADE-MAX 0.65)   ; governor-param: <0.65x losing frontal trade vs entrenched Tanks/Lurkers/Liberators latches cohort retreat
(define COHORT-RETREAT-PARITY-COLLAPSE 0.62)   ; governor-param: <0.62x local parity collapse latches clean cohort retreat
(define COHORT-RETREAT-MIN-DWELL-FRAMES 112)   ; governor-param: 5.0s (112f) minimum clean cohort retreat dwell prevents stop-and-turn suicides
(define COHORT-RETREAT-MAX-DWELL-FRAMES 180)   ; governor-param: 8.0s (180f) max retreat walk dwell before parity-gated inner regroup stage hold
(define INNER-REGROUP-PARITY-HOLD-MAX-FRAMES 403) ; pro-data: 18.0s (403f @ 22.4fps) max parity-gated inner regroup hold before timeout release
(define INNER-REGROUP-RELEASE-PARITY 0.82)     ; pro-data: >=0.82x pooled army parity required to unlatch inner regroup stage hold
(define CASTER-EXCURSION-MAX-FRAMES 78)        ; pro-data: 3.5s (78f @ 22.4fps) bounded forward cast-and-peel excursion for standoff casters
(define CASTER-EXCURSION-PEEL-CD-FRAMES 45)    ; pro-data: 2.0s (45f) post-excursion peel breather behind frontline
(define COHORT-RETREAT-TANK-CLEAR-DIST 15.5)   ; physics: >=15.5t safe clearance outside 13.0t Siege Tank fire ring
(define COHORT-RETREAT-LURKER-CLEAR-DIST 12.5) ; physics: >=12.5t safe clearance outside 10.0t Lurker/Liberator fire ring
(define COHORT-RETREAT-TEMPEST-CLEAR-DIST SIM-LONG-RANGE-STANDOFF-TILES) ; physics: >=16.5t safe muster clearance outside 14.0t Tempest Kinetic Overload range
(define TEMPEST-MUSTER-MIN-COHESION-FRAC 0.80) ; pro-data: >=80% cohort cohesion required before diving 14.0t Tempest formations
(define ONBASE-TANK-SYNC-MIN-TANKS 4)          ; pro-data: >=4..5 sieged enemy Tanks entrenched on-base trigger synchronized break
(define ONBASE-TANK-SYNC-TH-SAVE-FRAC 0.45)    ; physics: <45% TownHall HP+shield triggers immediate emergency save bypass
(define ONBASE-TANK-SYNC-PARITY-MIN 0.75)      ; governor-param: <0.75x immediate local vanguard parity waits for cohort sync
(define ONBASE-TANK-SYNC-COHESION-MIN 0.75)    ; governor-param: >=75% cohort cohesion releases synchronized 2-wing concave
(define ONBASE-TANK-SYNC-MAX-WAIT-FRAMES 90)   ; physics: 4.0s (90f at 22.4 fps, inside 3.0..5.0s window) max on-base Tank muster wait
(define OUTER-RUNBY-GARRISON-MIN-BASES 4)      ; pro-data: >=4 active owned bases unlocks compact outer mineral-line anti-runby garrison
(define OUTER-RUNBY-GARRISON-LIGHT-SHARE 0.65) ; pro-data: >=65% hyper-mobile light enemy clade triggers outer anti-runby garrison
(define OUTER-RUNBY-GARRISON-MIN-SUP 4.0)      ; governor-param: 4.0..6.0 supply compact outer-base garrison floor
(define OUTER-RUNBY-GARRISON-MAX-SUP 6.0)      ; governor-param: 4.0..6.0 supply compact outer-base garrison ceiling
(define ARBITER-SCHMITT-HYSTERESIS-BIAS 0.08)  ; governor-param: +0.08 Schmitt hysteresis bias on current mode in Twin-IQL + CVaR arbiter
(define SIEGE-REGROUP-COHESION-RADIUS 10.0)    ; physics: 10.0t cohesion clustering radius around vanguard/centroid
(define SIEGE-REGROUP-MIN-COHESION-FRAC 0.65)  ; governor-param: >=65% main-army mobile combat supply within 10.0t before crossing into combat/siege fire
(define SIEGE-REGROUP-MAX-WAIT-FRAMES 78)      ; governor-param: 3.5s (78f at 22.4 fps) max pre-contact/siege staging hold before release
(define SIEGE-REGROUP-COOLDOWN-FRAMES 90)      ; governor-param: 4.0s (90f) post-timeout release window before re-gating
(define SIEGE-REGROUP-SCAN-RADIUS 28.0)        ; physics: 28.0t confirmed Siege/Lurker/combat-group scan radius
(define SIEGE-REGROUP-SAFE-STANDOFF 15.5)      ; physics: 15.5t safe staging rally outside Tank (13t) / Cyclone (15t) / Lurker (10t) range
(define ZERG-FLANK-MIN-ARMY-SUP 36.0) ; pro-data: >=36.0 main combat army supply unlocks Zerg non-Mutalisk cg2 flank pack
(define ZERG-FLANK-MIN-COHORT-SUP 6.0) ; pro-data: >=6.0 supply minimum Zerg mobile Ling/Roach/Baneling flank cohort
(define PROTOSS-FLANK-MIN-ARMY-SUP 36.0) ; pro-data: >=36.0 pooled combat supply unlocks Protoss midgame cg2 flank prong
(define PROTOSS-FLANK-MIN-COHORT-SUP 8.0) ; pro-data: >=8.0 supply (>=4 mobile gateway units) Protoss flank floor
(define PROTOSS-FLANK-MAX-COHORT-SUP 12.0) ; pro-data: <=12.0 supply bounded Protoss flank ceiling preserves main core
(define TERRAN-FLANK-MIN-ARMY-SUP 40.0) ; pro-data: >=40.0 pooled combat supply unlocks Terran midgame cg2 flank prong
(define TERRAN-FLANK-MIN-COHORT-SUP 6.0) ; pro-data: >=6.0 supply minimum Terran mobile Bio/Hellion/Reaper flank cohort
(define TERRAN-FLANK-MAX-COHORT-SUP 12.0) ; pro-data: <=12.0 supply bounded Terran flank ceiling preserves main core
(define TERRAN-FLANK-MIN-BIO-UNITS 6) ; pro-data: >=6 Stim Marine/Marauder units form a durable Terran flank pack
(define TERRAN-FLANK-MAX-UNITS 12) ; pro-data: <=12 units cap Terran Bio/Hellion flank pack to preserve main army core
(define OBSERVER-CLOAK-STANDOFF-TILES 8.5)     ; physics: >=8.5t Observer standoff behind frontline outside Ghost/Viking AA inside 11t detect
(define DOMINANT-ARMY-NO-RETREAT-PARITY 2.50) ; governor-param: >=2.50x global believed parity suppresses false retreat/stall latch
(define DEATHBALL-HOLD-MIN-PARITY 0.75)       ; governor-param: <0.75x local parity holds ground army outside splash deathball
(define DEATHBALL-COHESION-RADIUS 10.0)       ; physics: 10.0t cohesion clustering radius around squad centroid
(define DEATHBALL-MIN-COHESION-FRAC 0.55)     ; governor-param: >=55% squad combat supply clustered within 10t before engaging deathball
(define DEATHBALL-SAFE-STANDOFF-TILES 15.0)   ; physics: >=15.0t safe staging standoff outside deathball splash range
(define DEATHBALL-TECH-SUP-MIN 6.0)           ; pro-data: >=6.0 supply of splash/high-tech core units marks deathball
(define DEATHBALL-TOTAL-ENEMY-SUP-MIN 14.0)   ; pro-data: >=14.0 total local enemy combat supply confirms deathball army
(define PRO-SNOWBALL-FINISHER-START-FRAME 12096) ; pro-data: 9:00 (540s * 22.4fps = 12096f) Pro snowball closeout horizon
(define PRO-SNOWBALL-FINISHER-MIN-WIN-PROB 0.78) ; pro-data: >=0.78 estimated win probability for snowball closeout
(define PRO-SNOWBALL-FINISHER-MIN-SUPPLY 55.0)   ; pro-data: >=55.0 allied combat supply snowball closeout floor
(define PRO-SNOWBALL-FINISHER-MIN-ARMY-MULT 1.60) ; pro-data: >=1.60x allied/enemy P50 army value snowball threshold
(define PRO-SNOWBALL-FINISHER-MIN-INCOME-MULT 1.25) ; pro-data: >=1.25x allied/enemy income rate snowball threshold
(define NEG-SLOPE-WINDOW-FRAMES 90)           ; physics: 4.0s (90f at 22.4 fps) rolling off-base negative-slope loss window
(define NEG-SLOPE-LOSS-RATIO 1.55)            ; pro-data: >1.55x allied/enemy value lost over 4.0s triggers early breakoff
(define NEG-SLOPE-MAX-PARITY 0.80)            ; pro-data: <0.80x local parity breakoff threshold
(define HARASS-WORKER-FOCUS-DEFENDER-MAX 0.85) ; pro-data: <0.85x local combat defender power prioritizes mineral-line workers
(define HARASS-RAIDER-RETREAT-DEFENDER-MIN 1.15) ; pro-data: >=1.15x local combat defender power immediately pulls raiders out

(define DEATHBALL-SPLASH-TECH-SYMS
  (hasheq 'colossus #t 'immortal #t 'archon #t 'high-templar #t 'disruptor #t
          'siege-tank #t 'siege-tank-sieged #t
          'lurker #t 'lurker-mp #t 'lurker-burrowed #t 'lurker-mp-burrowed #t))

;; W53-P0-3: Only true long-range (>=9t) / anti-siege siege-breakers count toward breaking
;; an entrenched >=3 Sieged Tank wall or SCV-repaired Planetary Fortress.
;; Short-range ground units (Roach 4t, Hydra 6t, Queen 5t, Ling/Bane/Bio/Zealot/Stalker) and
;; air-only/support flyers (Overlord, Overseer, Corruptor, Viking, Medivac, Phoenix) never count!
(define TRUE-TANK-SIEGE-BREAKER-SYMS
  (hasheq 'ravager #t 'lurker #t 'lurker-mp #t 'lurker-burrowed #t 'lurker-mp-burrowed #t
          'brood-lord #t 'broodlord #t 'viper #t 'tempest #t 'colossus #t
          'disruptor #t 'disruptor-phased #t 'carrier #t 'battlecruiser #t
          'liberator #t 'liberator-ag #t 'banshee #t 'void-ray #t
          'swarm-host #t 'swarm-host-mp #t))

(define TRUE-PF-SIEGE-BREAKER-SYMS
  (hasheq 'ravager #t 'lurker #t 'lurker-mp #t 'lurker-burrowed #t 'lurker-mp-burrowed #t
          'brood-lord #t 'broodlord #t 'viper #t 'siege-tank #t 'siege-tank-sieged #t
          'tempest #t 'colossus #t 'disruptor #t 'disruptor-phased #t 'immortal #t
          'carrier #t 'battlecruiser #t 'liberator #t 'liberator-ag #t
          'banshee #t 'void-ray #t 'swarm-host #t 'swarm-host-mp #t))

(define CHANGELING-SYMS
  (hasheq 'changeling #t 'changeling-zealot #t 'changeling-marine #t
          'changeling-marine-shield #t 'changeling-zergling #t 'changeling-zergling-wings #t))

(define SQUAD-EXCLUDED-SYMS
  (hasheq 'larva #t 'egg #t 'cocoon #t 'overlord-cocoon #t 'baneling-cocoon #t
          'ravager-cocoon #t 'lurker-egg #t 'brood-lord-cocoon #t
          'transport-overlord-cocoon #t 'overseer-cocoon #t
          'creep-tumor #t 'creep-tumor-burrowed #t 'creep-tumor-queen #t
          'oracle-stasis-trap #t 'stasis-ward #t 'adept-phase-shift #t
          'disruptor-phased #t 'force-field #t 'kd8-charge #t
          'parasitic-bomb-dummy #t 'interceptor #t 'broodling #t
          'locust #t 'locust-flying #t 'auto-turret #t 'point-defense-drone #t
          'mule #t))

(define DETECTOR-OR-SUPPORT-SYMS
  (hasheq 'observer #t 'observer-siege-mode #t
          'overseer #t 'overseer-siege-mode #t
          'overlord #t 'raven #t))

(define HARASS-CANDIDATE-SYMS
  (hasheq 'oracle #t 'banshee #t 'reaper #t 'mutalisk #t 'phoenix #t))

(define SLOW-NON-RETREATABLE-SYMS
  (hasheq 'siege-tank #t 'siege-tank-sieged #t 'immortal #t 'colossus #t
          'roach #t 'ravager #t 'thor #t 'thor-ap #t 'lurker #t 'lurker-burrowed #t
          'hydralisk #t 'high-templar #t 'sentry #t 'disruptor #t 'infestor #t 'brood-lord #t))

(define SLOW-SIEGE-NO-PEEL-SYMS
  (hasheq 'siege-tank #t 'siege-tank-sieged #t
          'lurker #t 'lurker-mp #t 'lurker-burrowed #t 'lurker-mp-burrowed #t
          'colossus #t
          'brood-lord #t 'broodlord #t
          'thor #t 'thor-ap #t))

(define POWER-SPIKE-UPGRADE-SYMS
  (hasheq 'stimpack #t 'combat-shield #t 'combat-shields #t 'concussive-shells #t
          'blink #t 'blink-tech #t 'charge #t 'extended-thermal-lance #t 'psi-storm #t
          'resonating-glaives #t 'glial-reconstitution #t
          'grooved-spines #t 'muscular-augments #t 'centrifugal-hooks #t
          'terran-infantry-weapons-1 #t 'terran-infantry-weapons-2 #t 'terran-infantry-weapons-3 #t
          'terran-infantry-armor-1 #t 'terran-infantry-armor-2 #t
          'terran-vehicle-weapons-1 #t 'terran-vehicle-weapons-2 #t
          'protoss-ground-weapons-1 #t 'protoss-ground-weapons-2 #t 'protoss-ground-weapons-3 #t
          'protoss-ground-armor-1 #t 'protoss-ground-armor-2 #t
          'zerg-missile-weapons-1 #t 'zerg-missile-weapons-2 #t 'zerg-melee-weapons-1 #t
          'zerg-melee-weapons-2 #t 'zerg-ground-armor-1 #t 'zerg-ground-armor-2 #t))

(define PRE-SPIKE-HOLD-UPGRADE-SYMS
  (hasheq 'stimpack #t 'combat-shield #t 'combat-shields #t
          'charge #t 'blink #t 'blink-tech #t
          'extended-thermal-lance #t 'psi-storm #t
          'terran-infantry-weapons-1 #t 'terran-infantry-armor-1 #t
          'terran-infantry-weapons-2 #t 'terran-infantry-armor-2 #t
          'terran-vehicle-weapons-1 #t 'terran-vehicle-weapons-2 #t
          'protoss-ground-weapons-1 #t 'protoss-ground-armor-1 #t
          'protoss-ground-weapons-2 #t 'protoss-ground-armor-2 #t
          'zerg-melee-weapons-1 #t 'zerg-melee-weapons-2 #t
          'zerg-missile-weapons-1 #t 'zerg-missile-weapons-2 #t
          'zerg-ground-armor-1 #t 'zerg-ground-armor-2 #t))

(define ENDGAME-NOISE-SYMS
  (hasheq 'creep-tumor #t 'creep-tumor-burrowed #t 'creep-tumor-queen #t
          'overlord #t 'overseer #t 'overseer-siege-mode #t
          'observer #t 'observer-siege-mode #t 'changeling #t
          'changeling-zealot #t 'changeling-marine #t 'changeling-marine-shield #t
          'changeling-zergling #t 'changeling-zergling-wings #t
          'larva #t 'egg #t))

;; -----------------------------------------------------------------------------
;; 2. Registry & Per-Squad Mutable State Structs (Instance-Scoped)
;; -----------------------------------------------------------------------------

(struct squad-record
  (id
   state
   state-entered-frame
   anchor-x
   anchor-y
   objective-x
   objective-y
   last-offscreen-frame
   last-offscreen-x
   last-offscreen-y
   last-micro-frame
   verdict)
  #:mutable
  #:transparent)

(struct squad-registry
  (tag-owner           ;; hasheqv: unit-tag -> squad-id
   tag-assigned-frame  ;; hasheqv: unit-tag -> frame
   tether-map          ;; hasheqv: unit-tag -> parent-squad-id
   squads              ;; hasheq: squad-id -> squad-record
   visited-sweep-pads  ;; hash: (cons qx qy) -> visited-frame
   last-home-threat-frame
   seen-upgrades       ;; mutable-seteq: previously observed ally upgrades
   prev-step-frame     ;; exact-integer: previous tactical step frame
   power-spike-until)  ;; exact-integer: frame until fresh upgrade timing push stays active
  #:mutable
  #:transparent)

(struct owm-tactical-context
  (confirmed-bases
   confirmed-geysers
   estimated-workers
   unaccounted-bank
   hidden-cloak-risk?
   imminent-supply
   believed-army-val
   siege-count
   requires-detection?
   requires-anti-air?
   enemy-upgrades
   urgent-scout-xy)
  #:transparent)

(define REGISTRY-SQUAD-IDS
  (append CANONICAL-SQUAD-IDS '(recon-scout)))

(define (make-fresh-squad-record id)
  (squad-record id 'regroup 0
                SC2-DEFAULT-NATURAL-X SC2-DEFAULT-NATURAL-Y
                SC2-DEFAULT-ENEMY-BASE-X SC2-DEFAULT-ENEMY-BASE-Y
                -9999 -999.0 -999.0 -9999 #f))

(define (make-squad-registry)
  (define sq-ht (make-hasheq))
  (for ([id (in-list REGISTRY-SQUAD-IDS)])
    (hash-set! sq-ht id (make-fresh-squad-record id)))
  (squad-registry (make-hasheqv) (make-hasheqv) (make-hasheqv) sq-ht (make-hash)
                  -9999 (mutable-seteq) 0 -9999))

(define *squad-dispatch-telemetry-ht* (make-weak-hasheq))

(define (squad-registry-dispatch-counts reg)
  (define vec (and (squad-registry? reg) (hash-ref *squad-dispatch-telemetry-ht* reg #f)))
  (if (vector? vec)
      (hasheq 'cg2-runby-dispatches (vector-ref vec 0)
              'cg9-recon-dispatches (vector-ref vec 1))
      (hasheq 'cg2-runby-dispatches 0
              'cg9-recon-dispatches 0)))

(define (bump-squad-dispatch-telemetry! reg cg2? cg9?)
  (define vec (hash-ref! *squad-dispatch-telemetry-ht* reg (lambda () (vector 0 0))))
  (when cg2? (vector-set! vec 0 (+ (vector-ref vec 0) 1)))
  (when cg9? (vector-set! vec 1 (+ (vector-ref vec 1) 1)))
  vec)

(define *snowball-tgt-memo-ht* (make-weak-hasheq))
(define *harass-pad-memo-ht* (make-weak-hasheq))
(define *squad-sim-verdict-memo-ht* (make-weak-hasheq))

(define (reset-squad-registry! reg)
  (hash-clear! (squad-registry-tag-owner reg))
  (hash-clear! (squad-registry-tag-assigned-frame reg))
  (hash-clear! (squad-registry-tether-map reg))
  (hash-clear! (squad-registry-visited-sweep-pads reg))
  (hash-remove! *squad-dispatch-telemetry-ht* reg)
  (hash-remove! *snowball-tgt-memo-ht* reg)
  (hash-remove! *harass-pad-memo-ht* reg)
  (hash-remove! *squad-sim-verdict-memo-ht* reg)
  (for ([id (in-list REGISTRY-SQUAD-IDS)])
    (hash-set! (squad-registry-squads reg) id (make-fresh-squad-record id)))
  (set-squad-registry-last-home-threat-frame! reg -9999)
  (set-clear! (squad-registry-seen-upgrades reg))
  (set-squad-registry-prev-step-frame! reg 0)
  (set-squad-registry-power-spike-until! reg -9999))

;; -----------------------------------------------------------------------------
;; 3. 7-Dimension OWM Tactical Context Extraction
;; -----------------------------------------------------------------------------

(define (to-fl v fallback)
  (cond
    [(flonum? v) (if (or (nan? v) (infinite? v)) fallback v)]
    [(real? v)
     (define f (exact->inexact v))
     (if (or (nan? f) (infinite? f)) fallback f)]
    [else fallback]))

(define (clamp-fl v lo hi)
  (flmax lo (flmin hi v)))

(define (dist2d x1 y1 x2 y2)
  (define dx (fl- x1 x2))
  (define dy (fl- y1 y2))
  (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))

(define (rec-x r [def 0.0])
  (cond
    [(fp-entry? r) (fp-entry-x r)]
    [(hash? r) (to-fl (hash-ref r 'x def) def)]
    [else def]))

(define (rec-y r [def 0.0])
  (cond
    [(fp-entry? r) (fp-entry-y r)]
    [(hash? r) (to-fl (hash-ref r 'y def) def)]
    [else def]))

(define (rec-sym r)
  (cond
    [(fp-entry? r) (fp-entry-sym r)]
    [(hash? r)
     (define raw (or (hash-ref r 'type #f) (hash-ref r 'unit-type 'unknown)))
     (if (symbol? raw) (sc2-canonical-unit-sym raw) 'unknown)]
    [else 'unknown]))

(define (rec-hash r)
  (if (fp-entry? r) (fp-entry-unit r) r))

(define (extract-owm-tactical-context owm [frame 0])
  (cond
    [(opponent-world-summary? owm)
     (define cb (opponent-world-summary-confirmed-bases owm))
     (define cg (opponent-world-summary-confirmed-geysers owm))
     (define ew (opponent-world-summary-estimated-workers owm))
     (define um (to-fl (opponent-world-summary-unaccounted-minerals owm) 0.0))
     (define ug (to-fl (opponent-world-summary-unaccounted-gas owm) 0.0))
     (define hrisk? (eq? (opponent-world-summary-hidden-gas-tech-risk? owm) #t))
     (define ims (to-fl (opponent-world-summary-imminent-reachable-supply owm) 0.0))
     (define bav (to-fl (opponent-world-summary-believed-total-army-value owm) 0.0))
     (define scnt (opponent-world-summary-enemy-siege-or-turtle-count owm))
     (define rdet? (eq? (opponent-world-summary-requires-detection? owm) #t))
     (define raa? (eq? (opponent-world-summary-requires-anti-air? owm) #t))
     (define pad (opponent-world-summary-urgent-scout-pad owm))
     (owm-tactical-context cb cg ew (fl+ um (fl* 1.5 ug)) hrisk? ims bav scnt rdet? raa? '() pad)]
    [(opponent-world-model? owm)
     (define sum (opponent-world-model-last-summary owm))
     (define upg-set (opponent-world-model-observed-upgrades-set owm))
     (define upgs (if (set-mutable? upg-set) (for/list ([u (in-set upg-set)]) u) '()))
     (cond
       [(opponent-world-summary? sum)
        (define base-ctx (extract-owm-tactical-context sum frame))
        (struct-copy owm-tactical-context base-ctx [enemy-upgrades upgs])]
       [else
        (define cb (owm-estimated-enemy-bases owm))
        (define cg (owm-estimated-enemy-gases owm))
        (define mrate (to-fl (owm-estimated-min-rate owm) 0.0))
        (define hprod (owm-home-prod-count owm))
        (define rdet? (owm-enemy-1base-double-gas? owm))
        (void mrate hprod)
        (owm-tactical-context cb cg 16 0.0 rdet? 0.0 0.0 0 rdet? #f upgs (owm-next-stale-ring-pad owm frame))])]
    [else
     (owm-tactical-context 1 0 12 0.0 #f 0.0 0.0 0 #f #f '() #f)]))

(define (extract-tactical-bilateral-attrition owm [explicit-attrition #f])
  (define sum
    (cond
      [(opponent-world-summary? owm) owm]
      [(opponent-world-model? owm) (opponent-world-model-last-summary owm)]
      [else #f]))
  (define raw-ht
    (or (and (hash? explicit-attrition)
             (let ([sub (hash-ref explicit-attrition 'bilateral-attrition #f)])
               (if (hash? sub) sub explicit-attrition)))
        (and (hash? owm)
             (let ([sub (hash-ref owm 'bilateral-attrition #f)])
               (if (hash? sub) sub owm)))
        (and owm
             (let ([res (sq-owm-bilateral-attrition-if-bound owm)])
               (and (hash? res) res)))))
  (define (r-nonneg k [alt #f] [def 0.0])
    (define v
      (if (hash? raw-ht)
          (hash-ref raw-ht k (if alt (hash-ref raw-ht alt def) def))
          def))
    (flmax 0.0 (to-fl v def)))
  (define (r-signed k [def 0.0])
    (to-fl (if (hash? raw-ht) (hash-ref raw-ht k def) def) def))
  (define own-w-lost (r-nonneg 'own-workers-lost #f 0.0))
  (define enemy-w-killed
    (flmax (r-nonneg 'enemy-workers-killed 'workers-killed 0.0)
           (if sum (to-fl (opponent-world-summary-workers-killed sum) 0.0) 0.0)))
  (define own-army-lost (r-nonneg 'own-army-val-lost 'own-army-lost 0.0))
  (define own-struct-lost (r-nonneg 'own-struct-val-lost #f 0.0))
  (define own-tot-lost
    (if (and (hash? raw-ht)
             (or (hash-has-key? raw-ht 'own-total-resources-lost)
                 (hash-has-key? raw-ht 'own-resources-lost)))
        (r-nonneg 'own-total-resources-lost 'own-resources-lost 0.0)
        (fl+ own-army-lost (fl+ own-struct-lost (fl* 50.0 own-w-lost))))) ; physics: 50M cost per lost worker
  (define enemy-army-killed (r-nonneg 'enemy-army-val-killed 'enemy-army-killed 0.0))
  (define enemy-struct-dest (r-nonneg 'enemy-struct-val-destroyed #f 0.0))
  (define sum-dest
    (if sum
        (fl+ (to-fl (opponent-world-summary-destroyed-min sum) 0.0)
             (to-fl (opponent-world-summary-destroyed-gas sum) 0.0))
        0.0))
  (define enemy-tot-lost
    (flmax sum-dest
           (if (and (hash? raw-ht)
                    (or (hash-has-key? raw-ht 'enemy-total-resources-lost)
                        (hash-has-key? raw-ht 'enemy-resources-lost)))
               (r-nonneg 'enemy-total-resources-lost 'enemy-resources-lost 0.0)
               (fl+ enemy-army-killed (fl+ enemy-struct-dest (fl* 50.0 enemy-w-killed)))))) ; physics: 50M per enemy worker
  (define own-60s-lost (r-nonneg 'own-recent-60s-lost-val 'own-recent-60s-lost 0.0))
  (define enemy-60s-killed (r-nonneg 'enemy-recent-60s-killed-val 'enemy-recent-60s-killed 0.0))
  (define net-w-diff
    (if (and (hash? raw-ht) (hash-has-key? raw-ht 'net-workers-killed-diff))
        (r-signed 'net-workers-killed-diff 0.0)
        (fl- enemy-w-killed own-w-lost)))
  (define net-army-diff
    (if (and (hash? raw-ht) (hash-has-key? raw-ht 'net-army-trade-diff))
        (r-signed 'net-army-trade-diff 0.0)
        (fl- enemy-army-killed own-army-lost)))
  (define net-res-diff
    (if (and (hash? raw-ht) (hash-has-key? raw-ht 'net-resources-lost-diff))
        (r-signed 'net-resources-lost-diff 0.0)
        (fl- enemy-tot-lost own-tot-lost)))
  (define roll-60s-ratio
    (if (and (hash? raw-ht) (hash-has-key? raw-ht 'rolling-60s-trade-ratio))
        (r-nonneg 'rolling-60s-trade-ratio #f 1.0)
        (if (fl> own-60s-lost 0.0)
            (fl/ (fl+ enemy-60s-killed 50.0) (fl+ own-60s-lost 50.0)) ; physics: 50.0 single-worker smoothing prior
            1.0)))
  (hasheq 'own-workers-lost own-w-lost
          'own-army-val-lost own-army-lost
          'own-struct-val-lost own-struct-lost
          'own-total-resources-lost own-tot-lost
          'own-recent-60s-lost-val own-60s-lost
          'enemy-workers-killed enemy-w-killed
          'enemy-army-val-killed enemy-army-killed
          'enemy-struct-val-destroyed enemy-struct-dest
          'enemy-total-resources-lost enemy-tot-lost
          'enemy-recent-60s-killed-val enemy-60s-killed
          'net-workers-killed-diff net-w-diff
          'net-army-trade-diff net-army-diff
          'net-resources-lost-diff net-res-diff
          'rolling-60s-trade-ratio roll-60s-ratio))

;; -----------------------------------------------------------------------------
;; 4. Bijective Unit-Tag Partition & Reassignment
;; -----------------------------------------------------------------------------

(define (squad-registry-owner-of reg tag)
  (hash-ref (squad-registry-tag-owner reg) tag #f))

(define (squad-registry-raiding? reg tag)
  (case (squad-registry-owner-of reg tag)
    [(harass-prong-a harass-prong-b) #t]
    [else #f]))

;; A transport can enter vision before its raid squad has formed. Only
;; recover a destination for a detached ship on the enemy side of the map
;; with an observed town hall and no ground force to support. Never borrow
;; a different prong's destination or a guessed map corner.
(define (squad-registry-drop-objective reg fp u hx hy)
  (define tag (or (hash-ref u 'id #f) (hash-ref u 'tag 0)))
  (define sid (squad-registry-owner-of reg tag))
  (define sq (hash-ref (squad-registry-squads reg) sid #f))
  (and sq (unit-has-cargo? u)
       (not (memq (squad-record-state sq) '(retreat regroup)))
       (case sid
         [(harass-prong-a harass-prong-b)
          (and (eq? (squad-record-state sq) 'commit)
               (cons (squad-record-objective-x sq) (squad-record-objective-y sq)))]
         [(detectors-support)
          (define x (to-fl (hash-ref u 'x #f) hx))
          (define y (to-fl (hash-ref u 'y #f) hy))
          (define halls (filter-not enemy-rec-flying? (frame-perception-enemy-ths fp)))
          (and (pair? halls)
               (not (fp-grid-ormap-within
                     (frame-perception-ally-ground-grid fp) x y 20.0 ; physics: combat pickup perimeter
                     (lambda (a _d2) (not (fp-entry-bldg? a)))))
               (let* ([distance (lambda (e) (dist2d x y (rec-x e hx) (rec-y e hy)))]
                      [hall (argmin distance halls)])
                 (and (fl< (distance hall) (dist2d x y hx hy))
                      (cons (rec-x hall hx) (rec-y hall hy)))))]
         [else #f])))

(define (remember-forward-cargo! reg fp home-xy home-breach? previous-cargo)
  (define v-sweep-ht (squad-registry-visited-sweep-pads reg))
  ;; Once the first passenger lands, the ship is no longer detached.
  ;; Retain its mission only for passengers continuously aboard that ship.
  (cond
    [(or home-breach? (null? (frame-perception-ally-transports fp)))
     (hash-remove! v-sweep-ht 'forward-cargo)]
    [else
     (define cargo (make-hasheqv))
     (for ([u (in-list (frame-perception-ally-transports fp))]
           #:when (pair? (hash-ref u 'passengers '())))
       (define tag (or (hash-ref u 'id #f) (hash-ref u 'tag 0)))
       (when (eq? (squad-registry-owner-of reg tag) 'detectors-support)
         (define outbound? (squad-registry-drop-objective reg fp u (car home-xy) (cdr home-xy)))
         (for ([passenger (in-list (hash-ref u 'passengers))] #:when (hash? passenger))
           (define t (or (hash-ref passenger 'id #f) (hash-ref passenger 'tag 0)))
           (when (and (exact-positive-integer? t)
                      (or outbound? (equal? tag (hash-ref previous-cargo t #f))))
             (hash-set! cargo t tag)))))
     (hash-set! v-sweep-ht 'forward-cargo cargo)]))

(define (squad-registry-tags-for reg squad-id)
  (sort
   (for/list ([(t sid) (in-hash (squad-registry-tag-owner reg))]
              #:when (eq? sid squad-id))
     t)
   <))

(define (assign-tag! reg tag squad-id frame [tether-id #f])
  (define owner-ht (squad-registry-tag-owner reg))
  (define prev (hash-ref owner-ht tag #f))
  (unless (eq? prev squad-id)
    (hash-set! owner-ht tag squad-id)
    (hash-set! (squad-registry-tag-assigned-frame reg) tag frame))
  (if tether-id
      (hash-set! (squad-registry-tether-map reg) tag tether-id)
      (hash-remove! (squad-registry-tether-map reg) tag)))

(define (tenure-unlocked? reg tag frame)
  (define af (hash-ref (squad-registry-tag-assigned-frame reg) tag -9999))
  (>= (- frame af) SQUAD-TENURE-MIN-FRAMES))

(define (unit-has-cargo? u-hash)
  (and (hash? u-hash)
       (or (> (to-fl (or (hash-ref u-hash 'cargo-space-taken #f)
                         (hash-ref u-hash 'cargo_space_taken #f)
                         0)
                     0.0)
              0.0)
           (let ([ps (hash-ref u-hash 'passengers #f)])
             (and (pair? ps) #t)))))

(define WEAPONLESS-TRANSPORT-SYMS
  (hasheq 'medivac #t 'warp-prism #t 'warp-prism-phasing #t
          'overlord-transport #t 'dropperlord #t))

(define WEAPONLESS-DETECTOR-SYMS
  (hasheq 'overlord #t 'observer #t 'observer-siege-mode #t
          'overseer #t 'overseer-siege-mode #t))

(define (entry-transport-cargo-space ee)
  (define uh (fp-entry-unit ee))
  (if (not (hash? uh))
      0.0
      (let* ([c0 (to-fl (or (hash-ref uh 'cargo-space-taken #f)
                            (hash-ref uh 'cargo_space_taken #f)
                            0)
                        0.0)]
             [ps (hash-ref uh 'passengers #f)]
             [pn (if (list? ps) (exact->inexact (length ps)) 0.0)])
        (flmax 0.0 (flmax c0 pn)))))

(define (entry-unloaded-weaponless-transport-or-detector? ee)
  (define esym (fp-entry-sym ee))
  (or (hash-ref WEAPONLESS-DETECTOR-SYMS esym #f)
      (and (hash-ref WEAPONLESS-TRANSPORT-SYMS esym #f)
           (not (unit-has-cargo? (fp-entry-unit ee))))))

(define (extract-cycling-raid-tags raid)
  (cond
    [(not raid) '()]
    [(hash? raid)
     (define ts (hash-ref raid 'unit-tags (hash-ref raid 'tags '())))
     (if (list? ts) (filter exact-positive-integer? ts) '())]
    [(list? raid) (filter exact-positive-integer? raid)]
    [else '()]))

;; A Carrier already contributes one weapon hit per Interceptor. Track the
;; difference in each engagement so fighters seen without their ship still
;; count. Apply the floor only after the scan, regardless of sighting order.
(define (add-force-member value balance profile)
  (case (sim-unit-profile-sym profile)
    [(interceptor) (values value (add1 balance))]
    [(carrier) (values (fl+ value (sim-unit-profile-value profile))
                       (- balance (sim-unit-profile-air-hits profile)))]
    [else (values (fl+ value (sim-unit-profile-value profile)) balance)]))

(define (excess-interceptor-value balance)
  (if (positive? balance)
      (fl* (exact->inexact balance)
           (sim-unit-profile-value (lookup-sim-unit-profile 'interceptor)))
      0.0))

(define (entry-is-hallucination? ee)
  (fp-entry-hallucination? ee))

(define (recon-only-entry? ee)
  (or (entry-is-hallucination? ee)
      (hash-ref CHANGELING-SYMS (fp-entry-sym ee) #f)))

(define (collect-eligible-ally-entries fp leased-worker-set home-breach?
                                       #:release-queens-for-air-sweep? [release-queens-for-air-sweep? #f]
                                       #:raid-worker-set [raid-worker-set #f])
  (define seen (make-hasheqv))
  (define out '())
  (define ths (frame-perception-ally-ths fp))
  (define all-grid (frame-perception-ally-all-grid fp))
  (define all-vec (spatial-grid-entries all-grid))
  (define total-queens
    (for/sum ([i (in-range (spatial-grid-count all-grid))])
      (if (eq? (fp-entry-sym (vector-ref all-vec i)) 'queen) 1 0)))
  (define kept-home-queens 0)
  (define max-home-queens-during-air-sweep
    (if (> total-queens 1) 1 0)) ; governor-param: keep at most 1 inject Queen when sweeping flying structures
  (for ([i (in-range (spatial-grid-count all-grid))])
    (define ee (vector-ref all-vec i))
    (define tag (fp-entry-tag ee))
    (when (and (> tag 0) (not (fp-entry-bldg? ee)) (not (hash-has-key? seen tag)))
      (define sym (fp-entry-sym ee))
      (define is-worker? (memq sym '(scv probe drone drone-burrowed)))
      (define hallu? (entry-is-hallucination? ee))
      ;; Frozen units still own supply, but cannot contribute to a fight,
      ;; anchor a formation or spend this frame's command budget.
      (unless (or (hash-ref SQUAD-EXCLUDED-SYMS sym #f)
                  (unit-in-stasis? (fp-entry-unit ee))
                  (and is-worker?
                       (or hallu?
                           (and (not (hash-has-key? leased-worker-set tag))
                                (not (and raid-worker-set (hash-has-key? raid-worker-set tag)))))))
        (define near-own-th?
          (and (eq? sym 'queen)
               (not hallu?)
               (for/or ([th (in-list ths)])
                 (fl<= (dist2d (fp-entry-x ee) (fp-entry-y ee) (rec-x th) (rec-y th))
                       10.0)))) ; physics: 10.0t Queen inject tether radius around Hatchery
        (define skip-inject-queen?
          (and (not home-breach?)
               near-own-th?
               (or (not release-queens-for-air-sweep?)
                   (< kept-home-queens max-home-queens-during-air-sweep))))
        (if skip-inject-queen?
            (set! kept-home-queens (+ kept-home-queens 1))
            (begin
              (hash-set! seen tag #t)
              (set! out (cons ee out)))))))
  (reverse out))

(define (wall-bldg-half-size sym)
  (case sym
    [(nexus hatchery lair hive command-center orbital-command planetary-fortress) 2.5] ; physics: 5x5 TownHall half-width
    [(pylon photon-cannon shield-battery spine-crawler spore-crawler supply-depot) 1.0] ; physics: 2x2 wall pylon/defense half-width
    [(gateway warp-gate cybernetics-core forge twilight-council robotics-facility stargate
      templar-archives dark-shrine evolution-chamber roach-warren baneling-nest
      spawning-pool hydralisk-den lurker-den infestation-pit spire barracks factory) 1.5] ; physics: 3x3 wall tech/prod half-width
    [else #f]))

(define (open-wall-point? ag pt)
  (not (fp-grid-ormap-within
        ag (car pt) (cdr pt) 4.0 ; physics: encloses a 5x5 structure's corners
        (lambda (e _d2)
          (define r (and (fp-entry-bldg? e) (wall-bldg-half-size (fp-entry-sym e))))
          (and r (< (abs (- (fp-entry-x e) (car pt))) r)
               (< (abs (- (fp-entry-y e) (cdr pt))) r))))))

;; Guard a solved wall as soon as every footprint has a live foundation.
;; The first Zealot can arrive well before the Core is half warped in.
;; A planned order alone, a cancellation or a misplaced building leaves it open.
(define (confirmed-natural-door fp wall)
  (and wall (eq? (frame-perception-race fp) 'Protoss)
       (let ([ag (frame-perception-ally-all-grid fp)]
             [door (hash-ref wall 'door #f)])
         (and door
              (for/and ([key (in-list (if (hash-ref wall 'slot-3 #f)
                                         '(slot-1 slot-2 slot-3) '(slot-1 slot-2)))])
                (define pt (hash-ref wall key #f))
                (and pt
                     (fp-grid-ormap-within
                      ag (car pt) (cdr pt) 0.25 ; physics: less than half a placement tile
                      (lambda (e _d2)
                        (and (fp-entry-bldg? e)
                             (memq (fp-entry-sym e) '(gateway warp-gate cybernetics-core forge))
                             (positive? (hash-ref (fp-entry-unit e) 'build-progress 1.0)))))))
              (open-wall-point? ag door)
              door))))

(define (production-contact fp px py wave)
  (define allies (frame-perception-ally-all-grid fp))
  (define (distance e) (dist2d px py (rec-x e) (rec-y e)))
  (define (target e)
    (define profile (lookup-sim-unit-profile (fp-entry-sym e)))
    (define reach (+ (sim-unit-profile-radius profile) (sim-unit-profile-gnd-range profile)))
    (and (not (entry-is-fog-snapshot? e))
         (not (entry-is-hallucination? e))
         (fp-grid-nearest
          allies (rec-x e) (rec-y e) 3.0 ; physics: melee reach around 3x3 footprint
          #:pred
          (lambda (b)
            (define u (fp-entry-unit b))
            (define half (wall-bldg-half-size (fp-entry-sym b)))
            (and (fp-entry-bldg? b)
                 (memq (fp-entry-sym b) '(gateway cybernetics-core forge))
                 (<= (distance b) 6.5) ; physics: Pylon power radius
                 (< (unit-ehp-fraction u) (hash-ref u 'build-progress 1.0))
                 (<= (dist2d 0.0 0.0
                             (max 0.0 (- (abs (- (rec-x b) (rec-x e))) half))
                             (max 0.0 (- (abs (- (rec-y b) (rec-y e))) half)))
                     reach))))))
  ;; Keep immediate Pylon cover. Attribute pressure to the actual local
  ;; footprint so separate attacks do not inflate the damage estimate.
  (and (for/and ([e (in-list wave)]) (> (distance e) 3.0)) ; physics: adjacent melee
       (let ([pressure (make-hasheqv)] [fighter (lookup-sim-unit-profile 'zealot)])
         (for ([e (in-list wave)] #:do [(define b (target e))] #:when b)
           (define attack (lookup-sim-unit-profile (fp-entry-sym e)))
           (define dps (/ (* (sim-unit-profile-gnd-hits attack) (sim-unit-profile-gnd-base attack))
                          (sim-unit-profile-gnd-period attack)))
           (define prior (hash-ref pressure (fp-entry-tag b) #f))
           (define nearest (if (and prior (< (distance (cadr prior)) (distance e))) (cadr prior) e))
           (hash-set! pressure (fp-entry-tag b) (list b nearest (+ dps (if prior (caddr prior) 0.0)))))
         (define urgent
           (for/fold ([best #f]) ([group (in-hash-values pressure)])
             (define lifetime (/ (fp-unit-total-hp (fp-entry-unit (car group))) (caddr group)))
             ;; Allow for travel from the far side of the Pylon and two
             ;; swings. Use a fixed origin so the guard can finish the trip.
             (define advance (+ (/ (+ (distance (cadr group)) (wall-bldg-half-size 'pylon))
                                   (sim-unit-profile-speed fighter))
                                (* 2.0 (sim-unit-profile-gnd-period fighter)))) ; physics: two attack cycles
             (if (and (<= lifetime advance) (or (not best) (< lifetime (car best))))
                 (cons lifetime (cadr group)) best)))
         (and urgent (cons (rec-x (cdr urgent)) (rec-y (cdr urgent)))))))

(define (gateway-screen-point fp power gate home guard rush? adjacent?)
  (define px (rec-x power))
  (define py (rec-y power))
  (define dx (- (rec-x gate) px))
  (define dy (- (rec-y gate) py))
  (define across? (> (abs dx) (abs dy)))
  (define span (if across? dx dy))
  (define edge (wall-bldg-half-size 'pylon))
  (define half (wall-bldg-half-size 'gateway))
  (define gap (- (abs span) half edge))
  (define bx (rec-x home))
  (define by (rec-y home))
  (and (<= 1.0 gap 2.0) ; physics: one or two tiles between facing edges
       (<= (abs (if across? dy dx)) half)
       (not (fp-active-enemy-combat-within? fp bx by EARLY-WIPE-CORE-TH-BREACH-DIST))
       (let ([wave (fp-grid-query-radius (frame-perception-enemy-ground-grid fp)
                                         px py SIM-ENGAGE-HORIZON-TILES #:include-bldgs? #f)])
         (and (pair? wave)
              (for/and ([e (in-list wave)]) (memq (fp-entry-sym e) '(zergling zealot)))
              (let ()
                ;; Face the opening until runners turn the far corner.
                ;; Meet them on the side of the Pylon closest to home.
                (define front (argmin (lambda (e) (dist2d px py (rec-x e) (rec-y e))) wave))
                (define direction (if (positive? span) 1.0 -1.0))
                (define approach (if across? (- (rec-x front) px) (- (rec-y front) py)))
                (define around? (< (* direction approach) (- edge)))
                (define step (* direction (if around? (- edge) (+ edge (* 0.5 gap)))))
                (define toward-home (if across? (- by py) (- bx px)))
                (define side
                  (if around?
                      (* (if (positive? toward-home) 1.0 -1.0)
                         (+ edge (sim-unit-profile-radius (lookup-sim-unit-profile 'zealot))))
                      0.0))
                (define x (+ px (if across? step side)))
                (define y (+ py (if across? side step)))
                (define inside (- (dist2d x y bx by) 1.0)) ; physics: a runner one tile past the post
                (define walk (frame-perception-pathing-ref fp))
                ;; A melee attacker rounding the Pylon can be nearer to home
                ;; than the guard without having broken through the wall.
                (define (visible? e)
                  (and (not (entry-is-fog-snapshot? e))
                       (not (entry-is-hallucination? e))))
                (define (at-pylon? e)
                  (define profile (lookup-sim-unit-profile (fp-entry-sym e)))
                  (and (visible? e)
                       (<= (dist2d 0.0 0.0
                                   (max 0.0 (- (abs (- (rec-x e) px)) edge))
                                   (max 0.0 (- (abs (- (rec-y e) py)) edge)))
                           (+ (sim-unit-profile-radius profile) (sim-unit-profile-gnd-range profile)))))
                (define fighter (lookup-sim-unit-profile 'zealot))
                (define reach (+ (sim-unit-profile-radius fighter) (sim-unit-profile-gnd-range fighter)))
                (define (at-guard? e queued?)
                  (define radius (sim-unit-profile-radius (lookup-sim-unit-profile (fp-entry-sym e))))
                  ;; Count one extra body behind a confirmed melee contact.
                  (and (visible? e)
                       (<= (dist2d (rec-x guard) (rec-y guard) (rec-x e) (rec-y e))
                           (+ reach radius (if queued? (* 2.0 radius) 0.0))))) ; physics: unit diameter
                (define in-combat? (for/or ([e (in-list wave)]) (at-guard? e #f)))
                (and (or rush? in-combat? (ormap at-pylon? wave))
                     (for/and ([e (in-list wave)])
                       (or (> (dist2d (rec-x e) (rec-y e) bx by) inside)
                           (at-pylon? e)
                           (and in-combat? (at-guard? e #t))))
                     (or (not walk) (grid-cell-positive? (walk (exact-floor x) (exact-floor y))))
                     (open-wall-point? (frame-perception-ally-all-grid fp) (cons x y))
                     (or (and (> (fp-unit-total-hp (rec-hash guard) 0.0)
                                 (* 2.0 ; physics: one volley on approach and one while leaving
                                    (for/sum ([e (in-list wave)])
                                      (define profile (lookup-sim-unit-profile (fp-entry-sym e)))
                                      (* (sim-unit-profile-gnd-hits profile)
                                         (sim-unit-profile-gnd-base profile)))))
                              (let ([attacker (production-contact fp px py wave)])
                                (and attacker
                                     ;; Lure melee back to cover. Return to the
                                     ;; exposed building when contact breaks.
                                     (if in-combat? (cons x y) attacker))))
                         (and adjacent?
                              (if in-combat?
                                  (cons (rec-x guard) (rec-y guard))
                                  (cons x y))))))))))


;; A newly trained Zealot can use its producer and Pylon as cover
;; before a complete wall exists. Never assume the entrance is sealed.
(define (gateway-guard fp rush?)
  (define grid (frame-perception-ally-all-grid fp))
  (define (ready-nearby sym x y radius)
    (fp-grid-nearest grid x y radius
                     #:pred (lambda (e)
                              (and (eq? (fp-entry-sym e) sym)
                                   (>= (hash-ref (fp-entry-unit e) 'build-progress 1.0) 1.0)))))
  (define halls (frame-perception-ally-ths fp))
  (and (= (length halls) 1) (= (fp-ally-count fp 'zealot) 1)
       (for/or ([u (in-list (frame-perception-ally-combat-units fp))]
                #:when (eq? (rec-sym u) 'zealot))
         (define tag (hash-ref (rec-hash u) 'id #f))
         (define p (ready-nearby 'pylon (rec-x u) (rec-y u) 6.5)) ; physics: Pylon power radius
         (define adjacent? (and p (<= (dist2d (rec-x u) (rec-y u) (rec-x p) (rec-y p)) 3.0))) ; physics: adjacent to the power source
         (define g (and p (ready-nearby 'gateway (rec-x p) (rec-y p) 5.0))) ; physics: facing 2x2 and 3x3 sides
         (define post (and g (gateway-screen-point fp p g (car halls) u rush? adjacent?)))
         (and tag post (cons tag post)))))

;; Find a single tile between a production building and terrain. Both
;; approaches must be open. Only move into an unoccupied post.
(define (cliff-guard fp)
  (define walk (frame-perception-pathing-ref fp))
  (define halls (frame-perception-ally-ths fp))
  (define grid (frame-perception-ally-all-grid fp))
  (define (pass? x y)
    (and (grid-cell-positive? (walk (exact-floor x) (exact-floor y)))
         (open-wall-point? grid (cons x y))))
  (define (side? e)
    (and (fp-entry-bldg? e)
         (memq (fp-entry-sym e) '(gateway warp-gate cybernetics-core forge))
         (>= (hash-ref (fp-entry-unit e) 'build-progress 1.0) 1.0)))
  (define (posts unit)
    (define ux (rec-x unit))
    (define uy (rec-y unit))
    (define buildings
      (filter side? (fp-grid-query-radius grid ux uy 6.5 #:include-bldgs? #t))) ; physics: power radius
    (for*/list ([b (in-list buildings)]
                [axis (in-list '((1 . 0) (-1 . 0) (0 . 1) (0 . -1)))]
                [shift (in-range -1 2)] ; physics: each tile on a 3x3 side
                #:do [(define dx (car axis))
                      (define dy (cdr axis))
                      (define x (+ (rec-x b) (* 2 dx) (* shift dy)))
                      (define y (+ (rec-y b) (* 2 dy) (* shift dx)))
                      (define distance (dist2d x y ux uy))]
                #:when (and (<= distance 3.5) ; physics: a Gateway width and half a tile
                            (or (< distance 0.5) (pair? (cdr buildings)))
                            (not (grid-cell-positive? (walk (exact-floor (+ x dx)) (exact-floor (+ y dy)))))
                            (pass? x y)
                            (pass? (+ x dy) (+ y dx))
                            (pass? (- x dy) (- y dx))))
      (cons x y)))
  (define army (frame-perception-ally-combat-units fp))
  (define opening? (and (= (length halls) 1) (= (length army) 1)))
  (define (available? tag x y)
    ;; Two fighters cannot occupy the same tile. Preserve the existing
    ;; formation if another ally overlaps a centered Zealot's footprint.
    (not (fp-grid-ormap-within (frame-perception-ally-ground-grid fp) x y 2.0 ; physics: local collision search
                               (lambda (other d2)
                                 (and (not (equal? tag (fp-entry-tag other)))
                                      (fp-entry-combat? other)
                                      (let ([r (+ 0.5 (sim-unit-profile-radius ; physics: Zealot radius
                                                       (lookup-sim-unit-profile (fp-entry-sym other))))])
                                        (< d2 (* r r)))))
                               #:include-bldgs? #f)))
  ;; Once support arrives keep a Zealot already blocking the gap against
  ;; melee pressure. Do not send it across the formation to retake a post.
  (and walk (pair? halls) (= (fp-ally-count fp 'zealot) 1)
       (or opening? (positive? (fp-enemy-count fp 'zergling)) (positive? (fp-enemy-count fp 'zealot)))
       (for/or ([unit (in-list army)] #:when (eq? (rec-sym unit) 'zealot))
         (define tag (hash-ref (rec-hash unit) 'id #f))
         (define options (posts unit))
         (and tag (not (hash-ref (rec-hash unit) 'is-hallucination #f))
              (pair? options) (null? (cdr options))
              (let* ([x (caar options)] [y (cdar options)]
                     [hall (fp-grid-nearest grid x y 16.0 ; physics: home perimeter
                                            #:pred (lambda (e) (eq? (fp-entry-sym e) 'nexus)))])
                (and hall
                     (or opening?
                         ;; Hold in place if the Zealot already covers the
                         ;; center. Only a move needs clearance from support.
                         (let ([distance (dist2d (rec-x unit) (rec-y unit) x y)])
                           (or (< distance (sim-unit-profile-radius (lookup-sim-unit-profile 'zealot)))
                               (and (<= distance 1.5) ; physics: door or adjacent tile
                                    (available? tag x y)))))
                     (let* ([hx (rec-x hall)] [hy (rec-y hall)] [line (dist2d x y hx hy)]
                            [near (filter fp-entry-combat?
                                          (fp-grid-query-radius (frame-perception-enemy-all-grid fp)
                                                                x y SIM-ENGAGE-HORIZON-TILES
                                                                #:include-bldgs? #f))])
                       (and (or opening? (pair? near))
                            (for/and ([e (in-list near)])
                              (and (memq (rec-sym e) '(zergling zealot))
                                   (>= (dist2d (rec-x e) (rec-y e) hx hy) (- line 1.0))))
                            (cons tag (car options))))))))))

;; The front rank and the two rows behind it can surround a building.
;; Do not treat the whole pack as pursuers while they are still there.
(define (ling-at-damaged-building? fp e [protected? #f] #:contact? [contact? #f])
  (define x (fp-entry-x e))
  (define y (fp-entry-y e))
  (define profile (lookup-sim-unit-profile 'zergling))
  (define r (sim-unit-profile-radius profile))
  (define reach
    (if contact? (+ r (sim-unit-profile-gnd-range profile))
        (* 5.0 r))) ; physics: one radius plus two diameters
  (and (eq? (fp-entry-sym e) 'zergling)
       (not (entry-is-hallucination? e))
       (eqv? (hash-ref (fp-entry-unit e) 'display-type 1) 1)
       (fp-grid-ormap-within
        (frame-perception-ally-all-grid fp) x y 6.0 ; physics: town hall diagonal and three ranks
        (lambda (b _)
          (define u (fp-entry-unit b))
          (define h (wall-bldg-half-size (fp-entry-sym b)))
          (and h (fp-entry-bldg? b) (not (fp-entry-air? b)) (fp-entry-ready-ally? b)
               (< 0.0 (fp-unit-total-hp u) (fp-unit-max-total-hp u))
               (or (not protected?) (protected? b))
               (<= (dist2d 0.0 0.0 (max 0.0 (- (abs (- x (fp-entry-x b))) h))
                                   (max 0.0 (- (abs (- y (fp-entry-y b))) h)))
                   reach))))))

;; The production line may have a defender between two finished buildings
;; even without a planned natural. Preserve only an occupied position.
(define (occupied-wall-guard fp [rush? #f])
  (define ag (frame-perception-ally-all-grid fp))
  (define eg (frame-perception-enemy-ground-grid fp))
  (define (side? e)
    (and (fp-entry-bldg? e)
         (memq (fp-entry-sym e) '(gateway warp-gate cybernetics-core forge))
         (>= (hash-ref (fp-entry-unit e) 'build-progress 1.0) 1.0)))
  (define (flanked? x y sym)
    ;; The guard need not be centered. Check whether a Zergling could
    ;; squeeze between its collision circle and either building footprint.
    (define clearance
      (+ (sim-unit-profile-radius (lookup-sim-unit-profile sym))
         (* 2.0 (sim-unit-profile-radius (lookup-sim-unit-profile 'zergling)))))
    (define half (wall-bldg-half-size 'gateway)) ; all eligible sides are 3x3
    (define span (+ half half))
    (define search (+ (dist2d 0.0 0.0 half half) clearance))
    (define (blocks? e)
      (and (side? e)
           (< (dist2d 0.0 0.0
                      (max 0.0 (- (abs (- x (rec-x e))) half))
                      (max 0.0 (- (abs (- y (rec-y e))) half)))
              clearance)))
    (define a (fp-grid-nearest ag x y search #:pred blocks?))
    (and a
         (fp-grid-ormap-within
          ag x y search
          (lambda (b _)
            (and (blocks? b)
                 ;; Opposite sides of the defender, with an open gap or
                 ;; diagonal corners. A shared straight edge needs no guard.
                 (<= (+ (* (- (rec-x a) x) (- (rec-x b) x))
                        (* (- (rec-y a) y) (- (rec-y b) y))) 0.0)
                 (<= (dist2d (rec-x a) (rec-y a) (rec-x b) (rec-y b)) 4.5) ; physics: at most 1.5t between 3x3 structures
                 (let ([dx (abs (- (rec-x a) (rec-x b)))]
                       [dy (abs (- (rec-y a) (rec-y b)))])
                   (or (> (max dx dy) span) (>= (min dx dy) span))))))))
  ;; A Probe can be on the other side of the mineral line. If a
  ;; raider hits a structure behind an uncontested post, use
  ;; the defended hall to resolve which side is inside.
  (define (behind? x y wave)
    (define hall (fp-grid-nearest ag x y 12.0 #:pred (lambda (a) (eq? (fp-entry-sym a) 'nexus)))) ; physics: local base
    (and hall
         (let ([dx (- (rec-x hall) x)] [dy (- (rec-y hall) y)])
           (define (inside? a)
             (> (+ (* dx (- (rec-x a) x)) (* dy (- (rec-y a) y)))
                (dist2d x y (rec-x hall) (rec-y hall)))) ; physics: past the post by a tile
           (and (for/and ([a (in-list wave)]) (> (dist2d x y (rec-x a) (rec-y a)) 1.5)) ; physics: no melee contact
                (for/or ([e (in-list wave)])
                  (and (inside? e) (ling-at-damaged-building? fp e inside? #:contact? #t)))))))
  (define (screening? x y)
    (define worker
      (fp-grid-nearest ag x y 12.0 #:pred (lambda (e) (eq? (fp-entry-sym e) 'probe)))) ; physics: nearby mineral line
    (and worker
         (let* ([wx (rec-x worker)] [wy (rec-y worker)]
                [line (dist2d x y wx wy)]
                [attackers (fp-grid-query-radius eg x y 11.0 #:include-bldgs? #f)]) ; physics: wall planner runby radius
           (and (pair? attackers)
                (not (behind? x y attackers))
                (for/and ([e (in-list attackers)])
                  (and (memq (fp-entry-sym e) '(zergling zealot))
                       ;; Release as soon as one runner crosses a tile
                       ;; behind the defender toward the mineral line.
                       (< (+ (* (- wx x) (- (rec-x e) x))
                             (* (- wy y) (- (rec-y e) y))) line)))))))
  (and (eq? (frame-perception-race fp) 'Protoss)
       (pair? (frame-perception-ally-workers fp))
       (or (positive? (fp-ally-count fp 'adept)) (positive? (fp-ally-count fp 'zealot)))
       (or (cliff-guard fp)
           (and (or (positive? (fp-enemy-count fp 'zergling)) (positive? (fp-enemy-count fp 'zealot)))
                (or (for/or ([u (in-list (frame-perception-ally-combat-units fp))]
                             #:when (memq (rec-sym u) '(adept zealot)))
                      (define x (rec-x u))
                      (define y (rec-y u))
                      (define tag (hash-ref (rec-hash u) 'id #f))
                      (and tag (flanked? x y (rec-sym u)) (screening? x y) (cons tag (cons x y))))
                    (gateway-guard fp rush?))))))

(define (find-narrow-choke-wall-door fp home-xy nat-xy enemy-x enemy-y)
  (define ag (frame-perception-ally-all-grid fp))
  (define av (spatial-grid-entries ag))
  (define bldgs
    (for/fold ([acc '()]) ([i (in-range (spatial-grid-count ag))])
      (define ae (vector-ref av i))
      (define hs (and (fp-entry-bldg? ae) (wall-bldg-half-size (fp-entry-sym ae))))
      (define uh (fp-entry-unit ae))
      (define prog (if (hash? uh) (to-fl (hash-ref uh 'build-progress 1.0) 1.0) 1.0))
      (define bx (fp-entry-x ae))
      (define by (fp-entry-y ae))
      (if (and hs (fl>= prog 0.50) ; physics: >=50% solid wall footprint active on grid
               (or (fl<= (dist2d bx by (car home-xy) (cdr home-xy)) 28.0) ; physics: 28.0t Main ramp/wall scan
                   (fl<= (dist2d bx by (car nat-xy) (cdr nat-xy)) 24.0))) ; physics: 24.0t Natural choke wall scan
          (cons (vector (fp-entry-tag ae) bx by hs (fl< hs 2.4)) acc)
          acc)))
  (for/fold ([best-xy #f] [best-d 1e9] #:result best-xy)
            ([b1 (in-list bldgs)] [idx (in-naturals)])
    (for/fold ([bxy best-xy] [bd best-d]) ([b2 (in-list (drop bldgs (+ idx 1)))])
      (cond
        [(not (or (vector-ref b1 4) (vector-ref b2 4))) (values bxy bd)]
        [else
         (define x1 (vector-ref b1 1)) (define y1 (vector-ref b1 2)) (define h1 (vector-ref b1 3))
         (define x2 (vector-ref b2 1)) (define y2 (vector-ref b2 2)) (define h2 (vector-ref b2 3))
         (define gx (flmax 0.0 (fl- (flabs (fl- x1 x2)) (fl+ h1 h2))))
         (define gy (flmax 0.0 (fl- (flabs (fl- y1 y2)) (fl+ h1 h2))))
         (define gap (flsqrt (fl+ (fl* gx gx) (fl* gy gy))))
         (if (not (and (fl>= gap 1.0) (fl<= gap 2.2))) ; physics: 1.0..2.2t narrow single-unit choke door gap
             (values bxy bd)
             (let* ([dx (fl- x2 x1)] [dy (fl- y2 y1)]
                    [d (flmax 0.01 (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))]
                    [ux (fl/ dx d)] [uy (fl/ dy d)]
                    [mx (fl* 0.5 (fl+ (fl+ x1 (fl* h1 ux)) (fl- x2 (fl* h2 ux))))]
                    [my (fl* 0.5 (fl+ (fl+ y1 (fl* h1 uy)) (fl- y2 (fl* h2 uy))))]
                    [blocked? (for/or ([b3 (in-list bldgs)])
                                (and (not (= (vector-ref b3 0) (vector-ref b1 0)))
                                     (not (= (vector-ref b3 0) (vector-ref b2 0)))
                                     (fl< (flabs (fl- mx (vector-ref b3 1))) (fl+ (vector-ref b3 3) 0.35))
                                     (fl< (flabs (fl- my (vector-ref b3 2))) (fl+ (vector-ref b3 3) 0.35))))]
                    [de (dist2d mx my enemy-x enemy-y)])
               (if (and (not blocked?) (fl< de bd))
                   (values (cons mx my) de)
                   (values bxy bd))))]))))

;; W54-P0-2B: Count net combat upgrades (weapon/armor/shield tracks by max level + key combat tech upgrades)
(define (count-combat-upgrades upgs)
  (cond
    [(not (pair? upgs)) 0]
    [else
     (define tracks (make-hasheq))
     (define techs (make-hasheq))
     (define (bump-track! k lvl)
       (when (> lvl (hash-ref tracks k 0))
         (hash-set! tracks k lvl)))
     (for ([u (in-list upgs)] #:when (symbol? u))
       (case u
         [(terran-infantry-weapons-1 infantry-weapons-1) (bump-track! 'tiw 1)]
         [(terran-infantry-weapons-2 infantry-weapons-2) (bump-track! 'tiw 2)]
         [(terran-infantry-weapons-3 infantry-weapons-3) (bump-track! 'tiw 3)]
         [(terran-infantry-armor-1 terran-infantry-armors-1 infantry-armor-1) (bump-track! 'tia 1)]
         [(terran-infantry-armor-2 terran-infantry-armors-2 infantry-armor-2) (bump-track! 'tia 2)]
         [(terran-infantry-armor-3 terran-infantry-armors-3 infantry-armor-3) (bump-track! 'tia 3)]
         [(terran-vehicle-weapons-1 vehicle-weapons-1) (bump-track! 'tvw 1)]
         [(terran-vehicle-weapons-2 vehicle-weapons-2) (bump-track! 'tvw 2)]
         [(terran-vehicle-weapons-3 vehicle-weapons-3) (bump-track! 'tvw 3)]
         [(terran-ship-weapons-1 ship-weapons-1) (bump-track! 'tsw 1)]
         [(terran-ship-weapons-2 ship-weapons-2) (bump-track! 'tsw 2)]
         [(terran-ship-weapons-3 ship-weapons-3) (bump-track! 'tsw 3)]
         [(terran-vehicle-and-ship-plating-1 terran-vehicle-plating-1 terran-ship-plating-1) (bump-track! 'tvp 1)]
         [(terran-vehicle-and-ship-plating-2 terran-vehicle-plating-2 terran-ship-plating-2) (bump-track! 'tvp 2)]
         [(terran-vehicle-and-ship-plating-3 terran-vehicle-plating-3 terran-ship-plating-3) (bump-track! 'tvp 3)]
         [(protoss-ground-weapons-1 ground-weapons-1) (bump-track! 'pgw 1)]
         [(protoss-ground-weapons-2 ground-weapons-2) (bump-track! 'pgw 2)]
         [(protoss-ground-weapons-3 ground-weapons-3) (bump-track! 'pgw 3)]
         [(protoss-ground-armor-1 ground-armor-1) (bump-track! 'pga 1)]
         [(protoss-ground-armor-2 ground-armor-2) (bump-track! 'pga 2)]
         [(protoss-ground-armor-3 ground-armor-3) (bump-track! 'pga 3)]
         [(protoss-shields-1 shields-1) (bump-track! 'psh 1)]
         [(protoss-shields-2 shields-2) (bump-track! 'psh 2)]
         [(protoss-shields-3 shields-3) (bump-track! 'psh 3)]
         [(protoss-air-weapons-1 air-weapons-1) (bump-track! 'paw 1)]
         [(protoss-air-weapons-2 air-weapons-2) (bump-track! 'paw 2)]
         [(protoss-air-weapons-3 air-weapons-3) (bump-track! 'paw 3)]
         [(protoss-air-armor-1 air-armor-1) (bump-track! 'paa 1)]
         [(protoss-air-armor-2 air-armor-2) (bump-track! 'paa 2)]
         [(protoss-air-armor-3 air-armor-3) (bump-track! 'paa 3)]
         [(zerg-melee-weapons-1 melee-attacks-1) (bump-track! 'zmw 1)]
         [(zerg-melee-weapons-2 melee-attacks-2) (bump-track! 'zmw 2)]
         [(zerg-melee-weapons-3 melee-attacks-3) (bump-track! 'zmw 3)]
         [(zerg-missile-weapons-1 missile-attacks-1) (bump-track! 'zrw 1)]
         [(zerg-missile-weapons-2 missile-attacks-2) (bump-track! 'zrw 2)]
         [(zerg-missile-weapons-3 missile-attacks-3) (bump-track! 'zrw 3)]
         [(zerg-ground-carapace-1 zerg-ground-armor-1 ground-carapace-1) (bump-track! 'zga 1)]
         [(zerg-ground-carapace-2 zerg-ground-armor-2 ground-carapace-2) (bump-track! 'zga 2)]
         [(zerg-ground-carapace-3 zerg-ground-armor-3 ground-carapace-3) (bump-track! 'zga 3)]
         [(zerg-flyer-weapons-1 flyer-attacks-1) (bump-track! 'zfw 1)]
         [(zerg-flyer-weapons-2 flyer-attacks-2) (bump-track! 'zfw 2)]
         [(zerg-flyer-weapons-3 flyer-attacks-3) (bump-track! 'zfw 3)]
         [(zerg-flyer-carapace-1 zerg-flyer-armor-1) (bump-track! 'zfa 1)]
         [(zerg-flyer-carapace-2 zerg-flyer-armor-2) (bump-track! 'zfa 2)]
         [(zerg-flyer-carapace-3 zerg-flyer-armor-3) (bump-track! 'zfa 3)]
         [(stimpack stim) (hash-set! techs 'stimpack #t)]
         [(combat-shield combat-shields shield-wall) (hash-set! techs 'combat-shield #t)]
         [(concussive-shells punisher-grenades) (hash-set! techs 'concussive-shells #t)]
         [(charge) (hash-set! techs 'charge #t)]
         [(blink blink-tech) (hash-set! techs 'blink #t)]
         [(psi-storm psi-storm-tech) (hash-set! techs 'psi-storm #t)]
         [(extended-thermal-lance) (hash-set! techs 'extended-thermal-lance #t)]
         [(resonating-glaives) (hash-set! techs 'resonating-glaives #t)]
         [(metabolic-boost zerglingmovementspeed) (hash-set! techs 'metabolic-boost #t)]
         [(adrenal-glands) (hash-set! techs 'adrenal-glands #t)]
         [(centrifugal-hooks) (hash-set! techs 'centrifugal-hooks #t)]
         [(glial-reconstitution) (hash-set! techs 'glial-reconstitution #t)]
         [(muscular-augments) (hash-set! techs 'muscular-augments #t)]
         [(grooved-spines) (hash-set! techs 'grooved-spines #t)]
         [(chitinous-plating) (hash-set! techs 'chitinous-plating #t)]
         [(seismic-spines) (hash-set! techs 'seismic-spines #t)]
         [(adaptive-talons) (hash-set! techs 'adaptive-talons #t)]
         [(smart-servos) (hash-set! techs 'smart-servos #t)]
         [(infernal-pre-igniter) (hash-set! techs 'infernal-pre-igniter #t)]
         [(mag-field-accelerator) (hash-set! techs 'mag-field-accelerator #t)]
         [(drilling-claws) (hash-set! techs 'drilling-claws #t)]
         [(advanced-ballistics) (hash-set! techs 'advanced-ballistics #t)]
         [(personal-cloaking) (hash-set! techs 'personal-cloaking #t)]
         [(enhanced-shockwaves) (hash-set! techs 'enhanced-shockwaves #t)]
         [(anion-pulse-crystals) (hash-set! techs 'anion-pulse-crystals #t)]
         [(flux-vanes) (hash-set! techs 'flux-vanes #t)]
         [else (void)]))
     (+ (for/sum ([v (in-hash-values tracks)]) v)
        (hash-count techs))]))

;; -----------------------------------------------------------------------------
;; 5. Spatial Metrics, Anchors & Schmitt-Trigger Transitions
;; -----------------------------------------------------------------------------

(define (convoy-following-pocket? entries rx ry)
  (define following
    (for/sum ([e (in-list entries)])
      (define u (fp-entry-unit e))
      (define x (hash-ref u 'order-target-x #f))
      (define y (hash-ref u 'order-target-y #f))
      (if (and (eqv? (hash-ref u 'order-ability-id #f) 16)
               (real? x) (real? y)
               (fl<= (dist2d (exact->inexact x) (exact->inexact y) rx ry) CONVOY-POCKET-RADIUS))
          1 0)))
  (> following (quotient (length entries) 2)))

(define (entries-centroid-and-supply entries fallback-x fallback-y)
  (cond
    [(null? entries) (values fallback-x fallback-y 0.0 0.0)]
    [else
     (define n (exact->inexact (length entries)))
     (define-values (sx sy sup)
       (for/fold ([sx 0.0] [sy 0.0] [sup 0.0]) ([ee (in-list entries)])
         (values (fl+ sx (fp-entry-x ee))
                 (fl+ sy (fp-entry-y ee))
                 (fl+ sup (flmax 0.5 (fp-entry-sup ee))))))
     (define cx (fl/ sx n))
     (define cy (fl/ sy n))
     (define dists
       (sort (for/list ([ee (in-list entries)])
               (dist2d (fp-entry-x ee) (fp-entry-y ee) cx cy))
             fl<))
     (define idx80 (min (sub1 (length dists))
                        (exact-floor (* 0.80 (exact->inexact (length dists)))))) ; physics: p80 cohesion quantile
     (values cx cy sup (list-ref dists idx80))]))

(define ARMY-SUPPORT-NON-COMBAT-SYMS
  (hasheq 'medivac #t 'warp-prism #t 'warp-prism-phasing #t 'overlord-transport #t
          'observer #t 'observer-siege-mode #t 'overseer #t 'overseer-siege-mode #t
          'overlord #t))

(define (compute-vanguard-locus-and-supply entries target-x target-y fallback-x fallback-y
                                           [radius 22.0]) ; physics: normal convoy grouping radius in tiles
  (define combat-ents
    (filter (lambda (ee) (not (hash-ref ARMY-SUPPORT-NON-COMBAT-SYMS (fp-entry-sym ee) #f)))
            entries))
  (cond
    [(null? combat-ents)
     (define-values (cx cy _sup _sp) (entries-centroid-and-supply entries fallback-x fallback-y))
     (values cx cy 0.0)]
    [else
     (define sorted-ents
       (sort combat-ents fl<
             #:key (lambda (ee) (dist2d (fp-entry-x ee) (fp-entry-y ee) target-x target-y))))
     (define k (min 4 (length sorted-ents))) ; pro-data: 4-unit forward FP8 vanguard seed
     (define kf (exact->inexact k))
     (define-values (fsx fsy)
       (for/fold ([sx 0.0] [sy 0.0]) ([ee (in-list (take sorted-ents k))])
         (values (fl+ sx (fp-entry-x ee)) (fl+ sy (fp-entry-y ee)))))
     (define seed-x (fl/ fsx kf))
     (define seed-y (fl/ fsy kf))
     (define tot-csup
       (for/fold ([ts 0.0]) ([ee (in-list combat-ents)])
         (fl+ ts (flmax 0.5 (fp-entry-sup ee))))) ; physics: >=0.5 minimum unit supply quantum
     (define (cluster-around rx ry)
       (define-values (csx csy csup cnt)
         (for/fold ([sx 0.0] [sy 0.0] [sp 0.0] [n 0]) ([ee (in-list combat-ents)])
           (if (fl<= (dist2d (fp-entry-x ee) (fp-entry-y ee) rx ry) radius)
               (values (fl+ sx (fp-entry-x ee)) (fl+ sy (fp-entry-y ee))
                       (fl+ sp (flmax 0.5 (fp-entry-sup ee))) (+ n 1))
               (values sx sy sp n))))
       (if (> cnt 0)
           (values (fl/ csx (exact->inexact cnt)) (fl/ csy (exact->inexact cnt)) csup)
           (values rx ry 0.0)))
     (define-values (vgx vgy vg-sup) (cluster-around seed-x seed-y))
     (if (and (fl< vg-sup CONVOY-MIN-SUPPLY) (fl>= tot-csup 18.0)) ; pro-data: ignore 1..2 stray scouts ahead of >=18.0 sup body
         (let-values ([(mcx mcy _msup _msp) (entries-centroid-and-supply combat-ents fallback-x fallback-y)])
           (cluster-around mcx mcy))
         (values vgx vgy vg-sup))]))

(define (point-territory-voronoi-margin x y base-pts enemy-x enemy-y)
  (define d-ours
    (if (null? base-pts)
        (dist2d x y SC2-DEFAULT-HOME-BASE-X SC2-DEFAULT-HOME-BASE-Y)
        (for/fold ([md 9999.0]) ([pt (in-list base-pts)])
          (flmin md (dist2d x y (car pt) (cdr pt))))))
  (define d-enemy (dist2d x y enemy-x enemy-y))
  (values (fl- d-enemy d-ours) d-ours))

(define (point-in-own-territory? x y base-pts [enemy-x SC2-DEFAULT-ENEMY-BASE-X] [enemy-y SC2-DEFAULT-ENEMY-BASE-Y])
  (or (for/or ([pt (in-list base-pts)])
        (fl<= (dist2d x y (car pt) (cdr pt)) OWN-TERRITORY-RADIUS-TILES))
      (let-values ([(margin d-ours) (point-territory-voronoi-margin x y base-pts enemy-x enemy-y)])
        (and (fl<= d-ours 48.0) (fl> margin 40.0))))) ; physics: <=48t Voronoi pocket with >40t base-distance advantage

(define (grounded-ally-th? th)
  (define uh (rec-hash th))
  (and (not (memq (rec-sym th) '(command-center-flying orbital-command-flying)))
       (not (and (hash? uh) (or (eq? (hash-ref uh 'flying? #f) #t) (eq? (hash-ref uh 'is-flying #f) #t))))))

(define (resolve-base-anchors fp intent)
  (define intent-pts (macro-tactical-intent-defend-bases-xy intent))
  (define fp-pts
    (for/list ([th (in-list (frame-perception-ally-ths fp))] #:when (grounded-ally-th? th))
      (cons (rec-x th) (rec-y th))))
  (if (pair? fp-pts) fp-pts intent-pts))

(define (resolve-home-xy fp base-pts #:visited-ht [v-ht #f] #:intent [intent #f])
  (define gnd-ths (filter grounded-ally-th? (frame-perception-ally-ths fp)))
  (define frame (frame-perception-frame fp))
  (define born-ht (and (hash? v-ht) (hash-ref! v-ht 'th-first-seen-ht (lambda () (make-hasheqv)))))
  (when born-ht
    (for ([th (in-list gnd-ths)])
      (define uh (rec-hash th))
      (define tid (if (fp-entry? th) (fp-entry-tag th) (if (hash? uh) (or (hash-ref uh 'id #f) (hash-ref uh 'tag 0)) 0)))
      (when (and (exact-integer? tid) (> tid 0) (not (hash-has-key? born-ht tid)))
        (hash-set! born-ht tid frame))))
  (define th-pts
    (for/list ([th (in-list gnd-ths)])
      (cons (rec-x th SC2-DEFAULT-HOME-BASE-X) (rec-y th SC2-DEFAULT-HOME-BASE-Y))))
  (define cands (if (pair? th-pts) th-pts base-pts))
  (define all-start-cands (append cands (if intent (macro-tactical-intent-defend-bases-xy intent) '())))
  (define start-xy
    (or (and (hash? v-ht) (hash-ref v-ht 'starting-main-xy #f))
        (and (pair? all-start-cands)
             (let ([sxy (argmax (lambda (pt) (dist2d (car pt) (cdr pt) 98.0 98.0)) all-start-cands)]) ; physics: 98,98 arena center
               (when (hash? v-ht) (hash-set! v-ht 'starting-main-xy sxy))
               sxy))))
  (define start-alive?
    (and (pair? start-xy)
         (or (for/or ([pt (in-list th-pts)])
               (fl<= (dist2d (car pt) (cdr pt) (car start-xy) (cdr start-xy)) 18.0)) ; physics: 18.0t living Main TownHall check
             (for/or ([pb (in-list (append (frame-perception-ally-prod-bldgs fp)
                                           (frame-perception-ally-tech-bldgs fp)))])
               (fl<= (dist2d (rec-x pb -999.0) (rec-y pb -999.0) (car start-xy) (cdr start-xy)) 18.0))))) ; physics: 18.0t living Main prod check
  (cond
    [(null? cands) (or start-xy (cons SC2-DEFAULT-HOME-BASE-X SC2-DEFAULT-HOME-BASE-Y))]
    [(and (not start-alive?) (pair? gnd-ths))
     (define oldest-th
       (car (sort gnd-ths
                  (lambda (a b)
                    (define ua (rec-hash a)) (define ub (rec-hash b))
                    (define ta (if (fp-entry? a) (fp-entry-tag a) (if (hash? ua) (or (hash-ref ua 'id #f) (hash-ref ua 'tag 0)) 0)))
                    (define tb (if (fp-entry? b) (fp-entry-tag b) (if (hash? ub) (or (hash-ref ub 'id #f) (hash-ref ub 'tag 0)) 0)))
                    (define fa (if (and born-ht (> ta 0)) (hash-ref born-ht ta frame) frame))
                    (define fb (if (and born-ht (> tb 0)) (hash-ref born-ht tb frame) frame))
                    (if (= fa fb) (< ta tb) (< fa fb))))))
     (cons (rec-x oldest-th SC2-DEFAULT-HOME-BASE-X) (rec-y oldest-th SC2-DEFAULT-HOME-BASE-Y))]
    [(pair? start-xy)
     (or (findf (lambda (pt) (fl<= (dist2d (car pt) (cdr pt) (car start-xy) (cdr start-xy)) 18.0)) cands) start-xy)]
    [(= (length cands) 1) (car cands)]
    [else (argmax (lambda (pt) (dist2d (car pt) (cdr pt) 98.0 98.0)) cands)]))

(define (sort-bases-from-home base-pts home-xy)
  (define hx (car home-xy))
  (define hy (cdr home-xy))
  (sort base-pts fl< #:key (lambda (pt) (dist2d (car pt) (cdr pt) hx hy))))

;; Cache only terrain in this game's registry. Recheck mining and threats.
(define (cached-mining-stage memo walk a b)
  (define key (list walk a b))
  (define cached (hash-ref memo 'mining-line-stage #f))
  (cond
    [(and cached (equal? key (car cached))) (cdr cached)]
    [else
     (define pt (balanced-ground-point walk (car a) (cdr a) (car b) (cdr b)
                                       26)) ; physics: home intercept perimeter
     (hash-set! memo 'mining-line-stage (cons key pt))
     pt]))

;; Cover a third base while it builds. A walking builder cannot establish
;; a new defense site. Once finished, the usual staffing check applies.
(define (third-foundation fp)
  (define halls (frame-perception-ally-ths fp))
  (and (= (length halls) 3)
       (for/or ([th (in-list halls)])
         (define b (rec-hash th))
         (and (memq (rec-sym th) '(nexus hatchery command-center))
              (grounded-ally-th? th)
              (not (hash-ref b 'in-transit? #f))
              (< 0.0 (to-fl (hash-ref b 'build-progress 0.0) 0.0) SC2-BUILD-COMPLETE-PROGRESS)
              (not (memq th (fp-dying-in-progress-bldgs fp)))
              (cons (rec-x th) (rec-y th))))))

;; Keep a resting army within a short ground march of both nearby
;; expansions. A cliff can separate adjacent mineral lines.
(define (mining-line-stage fp home-xy memo)
  (define walk (frame-perception-pathing-ref fp))
  (define halls (frame-perception-ally-completed-ths fp))
  (and walk (>= (length halls) 2)
       (let* ([staffed
               (sort-bases-from-home
                (for/list ([th (in-list halls)]
                           #:when (and (grounded-ally-th? th)
                                       (>= (or (hash-ref (rec-hash th) 'assigned-harvesters #f) 0)
                                           STAGE-SPINE-ACTIVE-HARVESTERS)))
                  (cons (rec-x th) (rec-y th)))
                home-xy)]
              [outer (cond [(>= (length staffed) 3) (third staffed)]
                           [(and (= (length staffed) 2) (= (length halls) 2))
                            (third-foundation fp)]
                           [else #f])])
         (and outer
              (let* ([a (second staffed)] [b outer]
                     [ax (car a)] [ay (cdr a)] [bx (car b)] [by (cdr b)]
                     [outer-distance (dist2d bx by (car home-xy) (cdr home-xy))])
                (and (fl<= (dist2d (caar staffed) (cdar staffed) (car home-xy) (cdr home-xy))
                           4.0) ; physics: active starting town hall
                     (fl> outer-distance 18.0) ; physics: separate from the main
                     (fl<= outer-distance OWN-TERRITORY-RADIUS-TILES)
                     (fl<= (dist2d ax ay (car home-xy) (cdr home-xy))
                           OWN-TERRITORY-RADIUS-TILES)
                     (fl> (dist2d ax ay bx by) 18.0) ; physics: distinct local defense zones
                     (let ([pt (cached-mining-stage memo walk a b)])
                       (and pt
                            (not (fp-pad-contested? fp (car pt) (cdr pt) OFFBASE-MUSTER-ENEMY-CLEAR-DIST))
                            (not (fp-grid-ormap-within
                                  (frame-perception-ally-all-grid fp) (car pt) (cdr pt)
                                  3.5 ; physics: room for a squad beside a building
                                  (lambda (e _) (fp-entry-bldg? e))))
                            pt))))))))

(define (compute-safe-staging-anchor fp base-pts enemy-x enemy-y
                                     #:home-xy [home-xy-arg #f]
                                     #:under-siege-xy [under-siege-xy #f])
  (define home-xy (or home-xy-arg (resolve-home-xy fp base-pts)))
  (define hx (car home-xy))
  (define hy (cdr home-xy))
  (define sorted-pts (sort-bases-from-home base-pts home-xy))
  (define raw-th-hashes
    (for/list ([th (in-list (frame-perception-ally-completed-ths fp))])
      (rec-hash th)))
  ;; During an outnumbered outer-base siege, restrict staging anchor to rearward Main/Nat bases
  ;; (>= 16.0t clear of the sieged outer base, always keeping Main as ultimate fallback).
  (define safe-pts
    (if (and (pair? under-siege-xy) (> (length sorted-pts) 1))
        (let ([sx (car under-siege-xy)]
              [sy (cdr under-siege-xy)])
          (define clear
            (filter (lambda (pt)
                      (or (fl<= (dist2d (car pt) (cdr pt) hx hy) 4.0) ; physics: Main TownHall itself
                          (fl> (dist2d (car pt) (cdr pt) sx sy) 16.0))) ; physics: >16.0t clear of outer siege locus
                    sorted-pts))
          (if (pair? clear) clear (list (car sorted-pts))))
        sorted-pts))
  (define safe-th-hashes
    (if (and (pair? under-siege-xy) (> (length raw-th-hashes) 1))
        (let ([sx (car under-siege-xy)]
              [sy (cdr under-siege-xy)])
          (filter (lambda (th)
                    (and (hash? th)
                         (let ([bx (rec-x th hx)]
                               [by (rec-y th hy)])
                           (or (fl<= (dist2d bx by hx hy) 4.0) ; physics: Main TownHall itself
                               (fl> (dist2d bx by sx sy) 16.0))))) ; physics: >16.0t clear of outer siege locus
                  raw-th-hashes))
        raw-th-hashes))
  ;; Fallback anchor: NEVER pick the base closest to the enemy! Use rearward Main/Nat spine closest to home-xy.
  (define default-fb
    (cond
      [(null? safe-pts) (cons SC2-DEFAULT-NATURAL-X SC2-DEFAULT-NATURAL-Y)]
      [(= (length safe-pts) 1)
       (define bx (caar safe-pts))
       (define by (cdar safe-pts))
       (define dx (fl- enemy-x bx))
       (define dy (fl- enemy-y by))
       (define d (flmax 1.0 (flsqrt (fl+ (fl* dx dx) (fl* dy dy)))))
       (define pocket-off (if (pair? under-siege-xy) 4.5 7.0)) ; physics: 4.5t ramp hold during siege vs 7.0t peacetime pocket
       (cons (fl+ bx (fl* pocket-off (fl/ dx d)))
             (fl+ by (fl* pocket-off (fl/ dy d))))]
      [else
       (define p-main (first safe-pts))
       (define p-nat (second safe-pts))
       (if (fl<= (dist2d (car p-main) (cdr p-main) (car p-nat) (cdr p-nat)) 34.0) ; physics: <=34.0t Main-to-Natural ramp spine
           (let* ([nx (car p-nat)]
                  [ny (cdr p-nat)]
                  [dx (fl- enemy-x nx)]
                  [dy (fl- enemy-y ny)]
                  [d (flmax 1.0 (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))])
             (cons (fl+ nx (fl* 3.5 (fl/ dx d))) ; physics: 3.5t natural choke staging pocket
                   (fl+ ny (fl* 3.5 (fl/ dy d)))))
           (let* ([bx (car p-main)]
                  [by (cdr p-main)]
                  [dx (fl- enemy-x bx)]
                  [dy (fl- enemy-y by)]
                  [d (flmax 1.0 (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))])
             (cons (fl+ bx (fl* 7.0 (fl/ dx d))) ; physics: 7.0t forward pocket off Main closest to home-xy
                   (fl+ by (fl* 7.0 (fl/ dy d))))))]))
  (if (pair? under-siege-xy)
      ;; During an outnumbered outer siege, anchor strictly at the safe rearward Main/Nat pocket
      default-fb
      (or (compute-active-mining-spine-anchor safe-th-hashes enemy-x enemy-y
                                              #:home-x hx
                                              #:home-y hy
                                              #:fallback-pt default-fb)
          default-fb)))

(define SWEEP-VISIT-TTL-FRAMES 2688) ; physics: 120.0s (2688f) pad sight-clearance TTL before re-sweeping
(define SWEEP-WAYPOINT-TIMEOUT-FRAMES 672) ; physics: 30.0s (672f) stuck sweep waypoint timeout before marking visited
(define SWEEP-CLEAR-RADIUS-TILES 9.0) ; physics: 9.0t ground-unit sight clearance radius
(define WINNING-SWEEP-ZERO-VIS-FRAMES 448) ; physics: 20.0s (448f) zero-visible-enemy duration activates winning endgame sweep
(define WINNING-SWEEP-DWELL-FRAMES 448)    ; physics: 20.0s (448f) zero-sighting dwell advances winning endgame sweep waypoint
(define WINNING-SWEEP-ARRIVAL-RADIUS 14.0) ; physics: avoid nearby waypoints when restarting a full map pass
(define WINNING-SWEEP-MIN-ARMY-SUP 80.0)   ; pro-data: >=80.0 allied combat supply decisive winning-endgame sweep floor
(define WINNING-SWEEP-MIN-WIN-PROB 0.85)   ; governor-param: >=0.85 win probability decisive winning-endgame sweep floor
(define GOAL-SCHMITT-HYSTERESIS 0.08) ; governor-param: 0.08 Schmitt-trigger hysteresis on neural goal activations

(define (pad-bucket-key x y)
  (cons (exact-round (fl/ x 6.0)) (exact-round (fl/ y 6.0)))) ; physics: 6.0t spatial hash bucket for expansion pads

(define (sweep-pad-cleared? v-ht px py frame)
  (and (hash? v-ht)
       (let ([cf (hash-ref v-ht (cons 'cleared (pad-bucket-key px py)) #f)])
         (cond
           [(exact-integer? cf) (<= (- frame cf) SWEEP-VISIT-TTL-FRAMES)]
           [(eq? cf #t) #t]
           [else #f]))))

(define (estimate-believed-enemy-army-supply fp owm [silence-decay 1.0])
  (define eg (frame-perception-enemy-all-grid fp))
  (define ev (spatial-grid-entries eg))
  (define vis-sup
    (for/fold ([es 0.0]) ([i (in-range (spatial-grid-count eg))])
      (define ee (vector-ref ev i))
      (define esym (fp-entry-sym ee))
      (cond
        [(or (hash-ref ENDGAME-NOISE-SYMS esym #f)
             (hash-ref SQUAD-EXCLUDED-SYMS esym #f)
             (entry-is-hallucination? ee)
             (memq esym '(scv probe drone drone-burrowed overlord observer)))
         es]
        [(or (fp-entry-bldg? ee) (entry-is-real-enemy-bldg? ee))
         (fl+ es (case esym
                   [(planetary-fortress) 8.0] ; physics: PF combat supply equivalent
                   [(bunker) 7.0]             ; physics: Bunker combat supply equivalent
                   [(photon-cannon spine-crawler pylon-overcharged) 2.5] ; physics: static ground defense equivalent
                   [else 0.0]))]
        [else (fl+ es (flmax 0.5 (fp-entry-sup ee)))]))) ; physics: >=0.5 minimum unit supply quantum
  (define sum
    (cond [(opponent-world-summary? owm) owm]
          [(opponent-world-model? owm) (opponent-world-model-last-summary owm)]
          [else #f]))
  (define owm-sup
    (if (opponent-world-summary? sum)
        (fl* silence-decay (to-fl (opponent-world-summary-believed-total-army-supply sum) 0.0))
        0.0))
  (flmax vis-sup owm-sup))

(define (endgame-zero-army-cleanup-ready? fp owm v-ht frame
                                          #:intent [intent #f]
                                          #:enemy-main-x [emx-arg #f]
                                          #:enemy-main-y [emy-arg #f]
                                          #:silence-decay [silence-decay 1.0]
                                          #:prolonged-mined-out-silence? [prolonged-mined-out-silence? #f])
  (define exp-xy (and intent (macro-tactical-intent-primary-objective-xy intent)))
  (define-values (emx emy)
    (cond
      [(and (real? emx-arg) (real? emy-arg))
       (values (to-fl emx-arg SC2-DEFAULT-ENEMY-BASE-X)
               (to-fl emy-arg SC2-DEFAULT-ENEMY-BASE-Y))]
      [(and (opponent-world-model? owm) (pair? (opponent-world-model-pads owm)))
       (define p0 (car (opponent-world-model-pads owm)))
       (values (to-fl (pad-belief-entry-x p0) SC2-DEFAULT-ENEMY-BASE-X)
               (to-fl (pad-belief-entry-y p0) SC2-DEFAULT-ENEMY-BASE-Y))]
      [(and (pair? exp-xy) (real? (car exp-xy)) (real? (cdr exp-xy)))
       (values (to-fl (car exp-xy) SC2-DEFAULT-ENEMY-BASE-X)
               (to-fl (cdr exp-xy) SC2-DEFAULT-ENEMY-BASE-Y))]
      [else (values SC2-DEFAULT-ENEMY-BASE-X SC2-DEFAULT-ENEMY-BASE-Y)]))
  (define enemy-bases-wiped?
    (or (> frame 26880) ; pro-data: >=20:00 late-game 0-enemy-TH cleanup horizon
        (sweep-pad-cleared? v-ht emx emy frame)
        (cond
          [(opponent-world-model? owm)
           (and (opponent-world-model-pads-initialized? owm)
                (not (for/or ([p (in-list (opponent-world-model-pads owm))])
                       (eq? (pad-belief-entry-state p) 'confirmed-base))))]
          [(opponent-world-summary? owm)
           (<= (opponent-world-summary-confirmed-bases owm) 0)] ; physics: 0 confirmed enemy bases remain
          [else #f])))
  (or (and prolonged-mined-out-silence?
           (fl> (fp-ally-army-supply fp) 0.0)) ; physics: >=90s combat silence on mined-out economy unlocks sweep
      (and (null? (fp-all-enemy-townhall-entries fp))
           enemy-bases-wiped?
           (fl>= (fp-ally-army-supply fp) 40.0) ; pro-data: >=40.0 allied army supply endgame cleanup floor
           (fl< (estimate-believed-enemy-army-supply fp owm silence-decay) 6.0)))) ; pro-data: <6.0 believed enemy army supply

(define (terrain-ground-playable? fp gnd-pad-pts x y [u-hash #f])
  (cond
    [(and (hash? u-hash)
          (or (eq? (hash-ref u-hash 'ground-playable? #t) #f)
              (eq? (hash-ref u-hash 'pathable? #t) #f)))
     #f]
    [(or (fl< x (fl+ SC2-MAP-PLAYABLE-MIN-COORD 4.0)) ; physics: 4.0t outer dead-air border margin
         (fl< y (fl+ SC2-MAP-PLAYABLE-MIN-COORD 4.0))
         (fl> x (fl- SC2-MAP-PLAYABLE-MAX-COORD 4.0))
         (fl> y (fl- SC2-MAP-PLAYABLE-MAX-COORD 4.0)))
     #f]
    [(< (length gnd-pad-pts) 2) #t]
    [else
     (define-values (px0 py0 px1 py1)
       (for/fold ([mnx 999.0] [mny 999.0] [mxx -999.0] [mxy -999.0]) ([pt (in-list gnd-pad-pts)])
         (define fx (to-fl (car pt) 98.0)) (define fy (to-fl (cdr pt) 98.0))
         (values (flmin mnx fx) (flmin mny fy) (flmax mxx fx) (flmax mxy fy))))
     (or (and (fl< (fl- px1 px0) 36.0) (fl< (fl- py1 py0) 36.0)) ; physics: <36.0t partial pad span fallback
         (and (fl>= x (fl- px0 6.5)) (fl<= x (fl+ px1 6.5)) ; physics: 6.5t playable terrain shelf past outer pads
              (fl>= y (fl- py0 6.5)) (fl<= y (fl+ py1 6.5)))
         (for/or ([pt (in-list gnd-pad-pts)])
           (fl<= (dist2d x y (to-fl (car pt) 98.0) (to-fl (cdr pt) 98.0)) 14.0)) ; physics: 14.0t base/mineral plateau
         (fp-grid-ormap-within (frame-perception-ally-all-grid fp) x y 4.5 ; physics: 4.5t live ground unit proof
                               (lambda (ae _d2) (not (fp-entry-air? ae))))
         (fp-grid-ormap-within (frame-perception-enemy-all-grid fp) x y 4.5 ; physics: 4.5t live enemy ground proof
                               (lambda (ee _d2) (not (enemy-rec-flying? ee)))))]))

(define REAL-ENEMY-BLDG-EXTRA-SYMS
  (hasheq 'supply-depot #t 'supply-depot-lowered #t
          'barracks #t 'barracks-flying #t
          'factory #t 'factory-flying #t
          'starport #t 'starport-flying #t
          'command-center-flying #t 'orbital-command-flying #t
          'spine-crawler-uprooted #t 'spore-crawler-uprooted #t
          'nydus-canal #t 'nydus-worm #t 'nydus-network #t
          'pylon #t 'pylon-overcharged #t))

(define (entry-is-real-enemy-bldg? ee)
  (define sym (fp-entry-sym ee))
  (and (not (hash-ref ENDGAME-NOISE-SYMS sym #f))
       (or (fp-entry-bldg? ee)
           (hash-ref REAL-ENEMY-BLDG-EXTRA-SYMS sym #f))))

(define (entry-is-flying-enemy-bldg? ee)
  (define u (fp-entry-unit ee))
  (define raw-sym
    (and (hash? u) (or (hash-ref u 'type #f) (hash-ref u 'unit-type #f))))
  (or (not (not (memq raw-sym '(command-center-flying orbital-command-flying
                                barracks-flying factory-flying starport-flying))))
      (and (entry-is-real-enemy-bldg? ee)
           (fp-entry-air? ee))))

;; True when enemy record `r` (`fp-entry` or raw unit `hash`) occupies the air domain
;; and is therefore unreachable by ground-only weapons (`0` anti-air DPS).
(define (enemy-rec-flying? r)
  (define u (rec-hash r))
  (define raw-sym
    (and (hash? u) (or (hash-ref u 'type #f) (hash-ref u 'unit-type #f))))
  (define canon-s (rec-sym r))
  (cond
    [(and (hash? u)
          (or (eq? (hash-ref u 'flying? #f) #t)
              (eq? (hash-ref u 'is-flying #f) #t)
              (eq? (hash-ref u 'flying #f) #t)))
     #t]
    [(and (hash? u)
          (or (eq? (hash-ref u 'flying? 'unset) #f)
              (eq? (hash-ref u 'is-flying 'unset) #f)))
     #f]
    [(memq raw-sym '(overlord overlord-transport overseer overseer-siege-mode
                     observer observer-siege-mode warp-prism warp-prism-phasing medivac
                     command-center-flying orbital-command-flying
                     barracks-flying factory-flying starport-flying
                     viking-fighter locust-flying locust-mp-flying))
     #t]
    [(fp-entry? r)
     (or (fp-entry-air? r) (entry-is-flying-enemy-bldg? r))]
    [else
     (sim-unit-profile-flying? (lookup-sim-unit-profile canon-s))]))

;; True when allied entry `ee` has positive anti-air weapon DPS in its current mode.
(define (ally-entry-has-aa-dps? ee)
  (and (fp-entry? ee)
       (not (fp-entry-bldg? ee))
       (let* ([u (fp-entry-unit ee)]
              [raw-s (and (hash? u) (or (hash-ref u 'type #f) (hash-ref u 'unit-type #f)))]
              [landed-viking?
               (and (or (eq? raw-s 'viking-assault)
                        (and (memq (fp-entry-sym ee) '(viking viking-assault))
                             (hash? u)
                             (or (eq? (hash-ref u 'flying? 'unset) #f)
                                 (eq? (hash-ref u 'is-flying 'unset) #f)))))])
         (and (not landed-viking?)
              (or (fp-entry-anti-air? ee)
                  (let ([p (lookup-sim-unit-profile (fp-entry-sym ee))])
                    (and (> (sim-unit-profile-air-hits p) 0)
                         (fl> (sim-unit-profile-air-range p) 0.0))))))))

;; True when allied entry `ee` can damage or disrupt ground targets (excludes air-only Corruptor/Phoenix/VikingFighter).
(define (ally-entry-has-gnd-dps? ee)
  (and (fp-entry? ee)
       (not (fp-entry-bldg? ee))
       (let* ([sym (fp-entry-sym ee)]
              [u (fp-entry-unit ee)]
              [raw-s (and (hash? u) (or (hash-ref u 'type #f) (hash-ref u 'unit-type #f)))]
              [flying-viking?
               (or (eq? raw-s 'viking-fighter)
                   (and (eq? sym 'viking)
                        (hash? u)
                        (or (eq? (hash-ref u 'flying? #f) #t)
                            (eq? (hash-ref u 'is-flying #f) #t))))])
         (and (not flying-viking?)
              (or (memq sym '(oracle disruptor high-templar sentry infestor viper widow-mine widow-mine-burrowed))
                  (> (sim-unit-profile-gnd-hits (lookup-sim-unit-profile sym)) 0))))))

;; Fast mobile raider / dropper / flanker eligibility based on LotV unit speed + upgrades.
(define (multiprong-fast-raider-entry? ee ally-upgrades)
  (and (fp-entry? ee)
       (not (fp-entry-bldg? ee))
       (let* ([sym (fp-entry-sym ee)]
              [u (fp-entry-unit ee)]
              [p (lookup-sim-unit-profile sym)])
         (cond
           [(or (hash-ref DETECTOR-OR-SUPPORT-SYMS sym #f)
                (hash-ref SLOW-NON-RETREATABLE-SYMS sym #f)
                (memq sym '(scv probe drone drone-burrowed queen queen-burrowed)))
            #f]
           [(memq sym '(medivac warp-prism overlord-transport))
            (unit-has-cargo? u)]
           [(eq? sym 'oracle) #t]
           [(<= (sim-unit-profile-gnd-hits p) 0) #f]
           [else
            (define base-spd (sim-unit-profile-speed p))
            (define eff-spd
              (cond
                [(and (eq? sym 'zergling) (memq 'metabolic-boost ally-upgrades)) 6.58] ; physics: Metabolic Boost Zergling 6.58 t/s
                [(and (eq? sym 'baneling) (memq 'centrifugal-hooks ally-upgrades)) 4.13] ; physics: Centrifugal Hooks Baneling 4.13 t/s
                [(and (eq? sym 'roach) (memq 'glial-reconstitution ally-upgrades)) 4.20] ; physics: Glial Reconstitution Roach 4.20 t/s
                [(and (eq? sym 'zealot) (memq 'charge ally-upgrades)) 4.13] ; physics: Charge Zealot 4.13 t/s
                [(and (eq? sym 'stalker) (or (memq 'blink ally-upgrades) (memq 'blink-tech ally-upgrades))) 4.13] ; physics: Blink Stalker mobility
                [(and (memq sym '(marine marauder)) (or (memq 'stimpack ally-upgrades) (memq 'stim ally-upgrades))) 4.72] ; physics: Stim bio 4.72 t/s
                [else base-spd]))
            (fl>= eff-spd 3.50)])))) ; physics: >=3.50 t/s fast mobile flank/raider floor

;; W57-P1-5: Static defense symbols avoided by CG 2 outer-base counter-harass runbys
(define RUNBY-STATIC-DEF-SYMS
  '(photon-cannon planetary-fortress spine-crawler bunker missile-turret spore-crawler))

(define (raid-aa-tower? sym)
  (memq sym '(missile-turret spore-crawler)))

(define (raid-detector-sensitive? sym u)
  (or (memq sym '(banshee ghost dark-templar lurker-burrowed lurker-mp-burrowed mothership))
      (hash-ref u 'burrowed #f)
      (hash-ref u 'is-burrowed #f)))

(define (pad-known-static-def-count fp owm px py [r 13.0] #:ground-raid? [ground? #f] #:air-raid? [air? #f])
  (define (relevant? sym)
    (and (memq sym RUNBY-STATIC-DEF-SYMS)
         (not (and air? (memq sym '(spine-crawler planetary-fortress))))
         (not (and ground? (raid-aa-tower? sym)))))
  (define seen-tags (make-hasheqv))
  (define seen-pts '())
  (define cnt 0)
  (define (record! tag sx sy)
    (cond
      [(and (exact-positive-integer? tag) (hash-has-key? seen-tags tag)) (void)]
      [(for/or ([p (in-list seen-pts)]) (fl<= (dist2d (car p) (cdr p) sx sy) 1.5)) (void)] ; physics: 1.5t static defense dedup
      [else
       (when (exact-positive-integer? tag) (hash-set! seen-tags tag #t))
       (set! seen-pts (cons (cons sx sy) seen-pts))
       (set! cnt (+ cnt 1))]))
  (when (frame-perception? fp)
    (for ([ee (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp) px py r))])
      (when (relevant? (fp-entry-sym ee))
        (record! (fp-entry-tag ee) (fp-entry-x ee) (fp-entry-y ee)))))
  (when (opponent-world-model? owm)
    (for ([rec (in-hash-values (opponent-world-model-known-bldgs owm))])
      (when (and (relevant? (tracked-enemy-bldg-canon-type rec))
                 (fl<= (dist2d (tracked-enemy-bldg-x rec) (tracked-enemy-bldg-y rec) px py) r))
        (record! (tracked-enemy-bldg-tag rec) (tracked-enemy-bldg-x rec) (tracked-enemy-bldg-y rec)))))
  cnt)

;; Prefer observed workers. The world model assumes an occupied main
;; even without a scout, so check the natural before that fallback.
;; The retreat latch still owns the flight out when anti-air appears.
(define (oracle-raid-destination fp owm halls home cx cy visited frame)
  (define grid (frame-perception-enemy-all-grid fp))
  (define bases
    (for/list ([th (in-list halls)] #:unless (fp-entry-air? th))
      (cons (fp-entry-x th) (fp-entry-y th))))
  (define known
    (if (or (opponent-world-model? owm) (opponent-world-summary? owm))
        (owm-confirmed-enemy-base-pts owm) '()))
  (define natural
    (and (opponent-world-model? owm)
         (for/first ([p (in-list (opponent-world-model-pads owm))]
                     #:when (and (eq? (pad-belief-entry-label p) 'enemy-natural)
                                 (eq? (pad-belief-entry-state p) 'unscouted)))
           (cons (pad-belief-entry-x p) (pad-belief-entry-y p)))))
  (define (open? pt)
    (define x (car pt))
    (define y (cdr pt))
    (and (not (sweep-pad-cleared? visited x y frame))
         (zero? (pad-known-static-def-count fp owm x y HARASS-RETREAT-ENTER-DIST #:air-raid? #t))
         (not (fp-grid-ormap-within grid x y HARASS-RETREAT-ENTER-DIST
                                    (lambda (e _) (fp-entry-anti-air? e))))))
  (define (mining? pt)
    (fp-grid-ormap-within grid (car pt) (cdr pt) 12.0 ; physics: mineral line radius
                          (lambda (e _) (memq (fp-entry-sym e) '(probe scv drone)))))
  (define exposed (filter open? (remove-duplicates (append bases known))))
  (define workers (filter mining? exposed))
  (define target
    (cond
      [(pair? workers) (argmin (lambda (p) (dist2d cx cy (car p) (cdr p))) workers)]
      [(and natural (open? natural)) natural]
      [(pair? exposed) (argmin (lambda (p) (dist2d cx cy (car p) (cdr p))) exposed)]
      [else #f]))
  (and target (compute-behind-mineral-line-harass-xy fp target home target)))

;; Computes the behind-mineral-line pocket offset for an enemy expansion pad `pad-xy`:
;; snaps directly onto the live visible enemy worker cluster centroid within 12.0t when
;; workers are in vision, or offsets +5.5t behind the TownHall away from the front approach
;; corridor so raiders slide around front buildings/defenders into the mineral line.
(define (compute-behind-mineral-line-harass-xy fp pad-xy home-xy enemy-main-xy)
  (cond
    [(not (and (pair? pad-xy) (real? (car pad-xy)) (real? (cdr pad-xy)))) #f]
    [else
     (define px (to-fl (car pad-xy) SC2-DEFAULT-ENEMY-BASE-X))
     (define py (to-fl (cdr pad-xy) SC2-DEFAULT-ENEMY-BASE-Y))
     (define hx (if (and (pair? home-xy) (real? (car home-xy))) (to-fl (car home-xy) SC2-DEFAULT-HOME-BASE-X) SC2-DEFAULT-HOME-BASE-X))
     (define hy (if (and (pair? home-xy) (real? (cdr home-xy))) (to-fl (cdr home-xy) SC2-DEFAULT-HOME-BASE-Y) SC2-DEFAULT-HOME-BASE-Y))
     (define ex (if (and (pair? enemy-main-xy) (real? (car enemy-main-xy))) (to-fl (car enemy-main-xy) SC2-DEFAULT-ENEMY-BASE-X) SC2-DEFAULT-ENEMY-BASE-X))
     (define ey (if (and (pair? enemy-main-xy) (real? (cdr enemy-main-xy))) (to-fl (cdr enemy-main-xy) SC2-DEFAULT-ENEMY-BASE-Y) SC2-DEFAULT-ENEMY-BASE-Y))
     (define-values (wsx wsy wcnt)
       (if (frame-perception? fp)
           (for/fold ([sx 0.0] [sy 0.0] [n 0])
                     ([ee (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp) px py 12.0))]) ; physics: 12.0t mineral-line worker cluster radius
             (if (memq (fp-entry-sym ee) '(scv probe drone drone-burrowed))
                 (values (fl+ sx (fp-entry-x ee)) (fl+ sy (fp-entry-y ee)) (+ n 1))
                 (values sx sy n)))
           (values 0.0 0.0 0)))
     (cond
       [(> wcnt 0)
        (define wcx (fl/ wsx (exact->inexact wcnt)))
        (define wcy (fl/ wsy (exact->inexact wcnt)))
        (define wdx (fl- wcx px))
        (define wdy (fl- wcy py))
        (define wd (flsqrt (fl+ (fl* wdx wdx) (fl* wdy wdy))))
        (if (fl>= wd 1.0)
            (cons (clamp-fl (fl+ wcx (fl* 1.25 (fl/ wdx wd))) 10.0 190.0) ; physics: 1.25t pocket inside worker mineral line
                  (clamp-fl (fl+ wcy (fl* 1.25 (fl/ wdy wd))) 10.0 190.0))
            (cons (clamp-fl wcx 10.0 190.0)
                  (clamp-fl wcy 10.0 190.0)))]
       [else
        ;; Offset +5.5t behind the TownHall away from the front approach midpoint
        (define fx (fl* 0.5 (fl+ hx ex)))
        (define fy (fl* 0.5 (fl+ hy ey)))
        (define rx0 (fl- px fx))
        (define ry0 (fl- py fy))
        (define rd0 (flsqrt (fl+ (fl* rx0 rx0) (fl* ry0 ry0))))
        (define-values (vx vy)
          (if (fl>= rd0 1.0)
              (values (fl/ rx0 rd0) (fl/ ry0 rd0))
              (let* ([dx1 (fl- px hx)]
                     [dy1 (fl- py hy)]
                     [d1 (flmax 1.0 (flsqrt (fl+ (fl* dx1 dx1) (fl* dy1 dy1))))])
                (values (fl/ dx1 d1) (fl/ dy1 d1)))))
        (cons (clamp-fl (fl+ px (fl* 5.5 vx)) 10.0 190.0) ; physics: 5.5t behind-mineral-line pocket offset
              (clamp-fl (fl+ py (fl* 5.5 vy)) 10.0 190.0))])]))

;; Selects an exposed outer enemy expansion (`>= 22.0t` from main enemy army centroid)
;; for Cortex-driven multi-prong / base-rotation pressure.
(define (select-exposed-outer-enemy-expansion fp owm base-pts enemy-main-x enemy-main-y main-obj-x main-obj-y
                                              #:visited-ht [v-ht #f]
                                              #:exclude-xy [exclude-xy #f])
  (define e-combat (frame-perception-enemy-combat-units fp))
  (define-values (esx esy ewsum)
    (for/fold ([sx 0.0] [sy 0.0] [ws 0.0]) ([eu (in-list e-combat)])
      (define esym (rec-sym eu))
      (if (hash-ref ENDGAME-NOISE-SYMS esym #f)
          (values sx sy ws)
          (let ([w (flmax 1.0 (sim-unit-profile-value (lookup-sim-unit-profile esym)))])
            (values (fl+ sx (fl* w (rec-x eu main-obj-x)))
                    (fl+ sy (fl* w (rec-y eu main-obj-y)))
                    (fl+ ws w))))))
  (define e-army-cx (if (fl> ewsum 0.0) (fl/ esx ewsum) main-obj-x))
  (define e-army-cy (if (fl> ewsum 0.0) (fl/ esy ewsum) main-obj-y))

  (define frame (frame-perception-frame fp))
  (define zero-army-cleanup?
    (endgame-zero-army-cleanup-ready? fp owm v-ht frame
                                      #:enemy-main-x enemy-main-x
                                      #:enemy-main-y enemy-main-y))
  (define min-em-d (if zero-army-cleanup? 0.0 14.0)) ; physics: >=14.0t outer pad normally, 0.0t allows enemy-main in cleanup
  (define home-xy (resolve-home-xy fp base-pts #:visited-ht v-ht))
  (define (pad-cleared? px py)
    (sweep-pad-cleared? v-ht px py frame))
  (define (near-own? px py)
    (for/or ([bp (in-list base-pts)])
      (fl<= (dist2d px py (car bp) (cdr bp)) (if zero-army-cleanup? 16.0 28.0)))) ; physics: 16.0t cleanup vs 28.0t normal exclusion

  (define eths (fp-all-enemy-townhall-entries fp))
  (define vis-outer-cands
    (for/fold ([acc '()]) ([eth (in-list eths)])
      (define px (rec-x eth enemy-main-x))
      (define py (rec-y eth enemy-main-y))
      (if (fl>= (dist2d px py enemy-main-x enemy-main-y) min-em-d)
          (cons (cons 500.0 (cons px py)) acc) ; governor-param: visible outer enemy TownHall top priority
          acc)))
  (define owm-confirmed-cands
    (if (or (opponent-world-model? owm) (opponent-world-summary? owm))
        (let ([raw-conf
               (append
                (if (opponent-world-model? owm)
                    (for/list ([p (in-list (opponent-world-model-pads owm))]
                               #:when (eq? (pad-belief-entry-state p) 'confirmed-base))
                      (cons (pad-belief-entry-x p) (pad-belief-entry-y p)))
                    '())
                (owm-confirmed-enemy-base-pts owm))])
          (for/fold ([acc '()]) ([pt (in-list raw-conf)])
            (define px (to-fl (car pt) enemy-main-x))
            (define py (to-fl (cdr pt) enemy-main-y))
            (if (and (fl>= (dist2d px py enemy-main-x enemy-main-y) min-em-d)
                     (not (pad-cleared? px py)))
                (cons (cons 420.0 (cons px py)) acc) ; governor-param: confirmed OWM outer enemy base priority
                acc)))
        '()))
  (define emain-cleanup-cands
    (if (and zero-army-cleanup? (not (pad-cleared? enemy-main-x enemy-main-y)))
        (list (cons 380.0 (cons enemy-main-x enemy-main-y))) ; governor-param: enemy-main sweep priority once cleared TTL expires
        '()))
  (define soft-hint (frame-perception-softest-enemy-base-hint fp))
  (define soft-cands
    (if (and (pair? soft-hint) (real? (car soft-hint)) (real? (cdr soft-hint))
             (fl>= (dist2d (to-fl (car soft-hint) enemy-main-x)
                           (to-fl (cdr soft-hint) enemy-main-y)
                           enemy-main-x enemy-main-y)
                   min-em-d))
        (list (cons 360.0 (cons (to-fl (car soft-hint) enemy-main-x)
                                (to-fl (cdr soft-hint) enemy-main-y)))) ; governor-param: softest enemy base hint bonus
        '()))
  (define owm-ring-cands
    (if (or (opponent-world-model? owm) (opponent-world-summary? owm))
        (for/fold ([acc '()]) ([re (in-list (owm-expansion-ring-pad-entries owm))])
          (define px (to-fl (vector-ref re 0) enemy-main-x))
          (define py (to-fl (vector-ref re 1) enemy-main-y))
          (define d-em (dist2d px py enemy-main-x enemy-main-y))
          (define d-hm (dist2d px py (car home-xy) (cdr home-xy)))
          (if (and (fl>= d-em min-em-d)
                   (or zero-army-cleanup? (and (fl<= d-em 64.0) (fl< d-em d-hm))) ; physics: <=64.0t enemy expansion ring
                   (not (pad-cleared? px py)))
              (cons (cons 160.0 (cons px py)) acc) ; governor-param: uncleared enemy-half expansion pad priority
              acc))
        '()))

  (define cleanup-extra-cands
    (if (not zero-army-cleanup?)
        '()
        (append
         (if (opponent-world-model? owm)
             (for/list ([p (in-list (opponent-world-model-pads owm))]
                        #:when (let ([px (to-fl (pad-belief-entry-x p) enemy-main-x)]
                                     [py (to-fl (pad-belief-entry-y p) enemy-main-y)])
                                 (not (pad-cleared? px py))))
               (cons 175.0 (cons (to-fl (pad-belief-entry-x p) enemy-main-x)
                                 (to-fl (pad-belief-entry-y p) enemy-main-y)))) ; governor-param: uncleared OWM pad sweep bonus
             '())
         (if (hash? v-ht)
             (for/list ([pt (in-list (hash-ref v-ht 'all-sweep-pad-cands '()))]
                        #:when (not (pad-cleared? (to-fl (car pt) enemy-main-x) (to-fl (cdr pt) enemy-main-y))))
               (cons 140.0 (cons (to-fl (car pt) enemy-main-x) (to-fl (cdr pt) enemy-main-y)))) ; governor-param: sweep pad fallback
             '()))))
  (define eg (frame-perception-enemy-all-grid fp))
  (define best-pt #f)
  (define best-sc -1e9)
  (for ([cand (in-list (append vis-outer-cands owm-confirmed-cands emain-cleanup-cands
                               soft-cands owm-ring-cands cleanup-extra-cands))])
    (define base-bonus (car cand))
    (define px (cadr cand))
    (define py (cddr cand))
    (define d-earmy (dist2d px py e-army-cx e-army-cy))
    (define d-main-obj (dist2d px py main-obj-x main-obj-y))
    (when (and (not (near-own? px py))
               (or zero-army-cleanup? (fl>= d-earmy MULTIPRONG-ENEMY-ARMY-CLEAR-DIST))
               (or (and (fl> ewsum 0.0) (not zero-army-cleanup?))
                   (fl>= d-main-obj 18.0)) ; physics: >=18.0t distinct two-front separation from main objective
               (or (not (pair? exclude-xy))
                   (fl>= (dist2d px py (car exclude-xy) (cdr exclude-xy)) 18.0))) ; physics: >=18.0t separation between Prong A and B
      (define local-def-val
        (for/fold ([dv 0.0]) ([ee (in-list (fp-grid-query-radius eg px py 14.0))]) ; physics: 14.0t expansion garrison scan
          (define es (fp-entry-sym ee))
          (if (or (hash-ref ENDGAME-NOISE-SYMS es #f)
                  (memq es '(scv probe drone drone-burrowed nexus command-center orbital-command hatchery lair hive
                             pylon supply-depot supply-depot-lowered assimilator refinery extractor)))
              dv
              (fl+ dv (sim-unit-profile-value (lookup-sim-unit-profile es))))))
      (define local-sd-cnt (pad-known-static-def-count fp owm px py 13.0)) ; physics: 13.0t known static defense scan
      (when (fl<= local-def-val 450.0) ; pro-data: <=450 defender value marks exposed outer expansion
        (define sd-bonus (if (= local-sd-cnt 0) 220.0 (fl* -280.0 (exact->inexact local-sd-cnt)))) ; governor-param: strongly prefer 0 static defense
        (define sc (fl+ sd-bonus (fl- (fl+ base-bonus (fl* 0.35 d-earmy)) (fl* 0.50 local-def-val))))
        (when (fl> sc best-sc)
          (set! best-sc sc)
          (set! best-pt (cons px py))))))
  best-pt)

(define (enemy-grid-has-real-buildings? fp)
  (define g (frame-perception-enemy-all-grid fp))
  (define vec (spatial-grid-entries g))
  (for/or ([i (in-range (spatial-grid-count g))])
    (entry-is-real-enemy-bldg? (vector-ref vec i))))

(define (enemy-grid-has-real-combat-or-buildings? fp)
  (define g (frame-perception-enemy-all-grid fp))
  (define vec (spatial-grid-entries g))
  (for/or ([i (in-range (spatial-grid-count g))])
    (define ee (vector-ref vec i))
    (define sym (fp-entry-sym ee))
    (and (not (hash-ref ENDGAME-NOISE-SYMS sym #f))
         (or (entry-is-real-enemy-bldg? ee)
             (not (memq sym '(scv probe drone drone-burrowed)))))))

(define (enemy-grid-has-real-targets? fp)
  (define g (frame-perception-enemy-all-grid fp))
  (define vec (spatial-grid-entries g))
  (for/or ([i (in-range (spatial-grid-count g))])
    (define ee (vector-ref vec i))
    (not (hash-ref ENDGAME-NOISE-SYMS (fp-entry-sym ee) #f))))

(define GAS-GEYSER-BLDG-SYMS
  (hasheq 'extractor #t 'extractor-rich #t
          'assimilator #t 'assimilator-rich #t
          'refinery #t 'refinery-rich #t))

(define CORE-TECH-OR-PROD-BLDG-SYMS
  (hasheq 'hatchery #t 'lair #t 'hive #t
          'command-center #t 'command-center-flying #t
          'orbital-command #t 'orbital-command-flying #t 'planetary-fortress #t
          'nexus #t 'spawning-pool #t 'gateway #t 'warp-gate #t
          'barracks #t 'barracks-flying #t 'factory #t 'factory-flying #t
          'starport #t 'starport-flying #t 'robotics-facility #t 'stargate #t
          'cybernetics-core #t 'twilight-council #t 'roach-warren #t 'hydralisk-den #t
          'baneling-nest #t 'spire #t 'greater-spire #t 'infestation-pit #t
          'lurker-den #t 'lurker-den-mp #t 'ultralisk-cavern #t))

(define (unit-ehp-fraction uh)
  (define total (fp-unit-total-hp uh 1.0))
  (fl/ total (flmax 1.0 (flmax total (fp-unit-max-total-hp uh)))))

(define (mobile-opening-raiders? ents)
  (for/and ([ee (in-list ents)])
    (memq (fp-entry-sym ee) '(hellion adept reaper))))

;; A raiding group can see the town hall before it sees a single miner.
;; Approach only until the far side should be visible to a member of the
;; group. Known defenses and local defender strength still govern the raid.
(define (opening-raid-site fp owm th ents cx cy home prior mobile?)
  (define bx (rec-x th -999.0))
  (define by (rec-y th -999.0))
  (define base (cons bx by))
  (and (fl<= (dist2d cx cy bx by) HARASS-RETREAT-ENTER-DIST)
       (not (enemy-rec-flying? th))
       ;; The mobile opening group is ground only. Hidden Templars
       ;; still need a clear approach and a detector-free mineral line.
       (zero? (pad-known-static-def-count fp owm bx by #:ground-raid? mobile?))
       (let ([workers
              (filter fp-entry-true-worker?
                      (fp-grid-query-radius (frame-perception-enemy-ground-grid fp)
                                            bx by 12.0))]) ; physics: mineral line radius
         (define miners
           (filter (lambda (e) (not (or (entry-is-fog-snapshot? e)
                                         (entry-is-hallucination? e))))
                   workers))
         (define visible (length miners))
         (cond
           ;; On approach, miners come into vision one at a time. Keep an
           ;; existing raid at this base through partial reveals.
           [(or (>= visible 4) ; governor-param: established worker cluster
                (and (positive? visible) prior
                     (fl<= (dist2d bx by (squad-record-objective-x prior)
                                         (squad-record-objective-y prior))
                           12.0))) ; physics: same mineral line
            base]
           [(and (or (null? workers)
                     (>= visible 2)) ; governor-param: a lone builder is insufficient evidence
                 (pair? ents) (pair? (cdr ents))
                 (not (hash-ref th 'snapshot? #f))
                 (eqv? (hash-ref th 'display-type 1) 1)
                 (>= (hash-ref th 'build-progress 1.0) SC2-BUILD-COMPLETE-PROGRESS))
            (define pocket (compute-behind-mineral-line-harass-xy #f base home base))
            ;; Seeing the first miners should not turn an approach into
            ;; a retreat. Require a pair on the mineral side of the hall
            ;; while the rest of the mineral line is still out of sight.
            (define (mineral-side? w)
              (define x (fp-entry-x w))
              (define y (fp-entry-y w))
              (fl< (dist2d x y (car pocket) (cdr pocket)) (dist2d x y bx by)))
            (and (or (null? workers) (>= (count mineral-side? miners) 2))
                 (for/and ([ee (in-list ents)])
                   (define sr (hash-ref (fp-entry-unit ee) 'sight-range #f))
                   (define sight
                     (if (and (real? sr) (positive? sr)) (exact->inexact sr)
                         (if (eq? (fp-entry-sym ee) 'adept) 8.0 9.0))) ; physics: ground sight defaults from OWM
                   (fl> (dist2d (fp-entry-x ee) (fp-entry-y ee) (car pocket) (cdr pocket)) sight))
                 (if (null? workers) pocket base))]
           [else #f]))))

(define (raider-in-worker-range? fp sym x y bx by)
  (define p (lookup-sim-unit-profile sym))
  (fp-grid-ormap-within
   (frame-perception-enemy-ground-grid fp) x y
   ;; The grid measures center distances. SCVs, Drones and Probes
   ;; share a collision radius, and weapons measure edge to edge.
   (fl+ (fl+ (sim-unit-profile-gnd-range p) (sim-unit-profile-radius p))
        (sim-unit-profile-radius (lookup-sim-unit-profile 'probe)))
   (lambda (w _d2)
     (and (fp-entry-true-worker? w)
          (not (or (entry-is-fog-snapshot? w) (entry-is-hallucination? w)))
          (fl<= (dist2d bx by (fp-entry-x w) (fp-entry-y w))
                12.0))))) ; physics: mineral line radius

;; Do not relax the entry condition for a new base or a chase. Once a
;; raider has a visible miner in range, use the existing retreat boundary.
(define (opening-raid-in-range? fp ents base prior)
  (and prior
       (fl<= (dist2d (car base) (cdr base)
                     (squad-record-objective-x prior) (squad-record-objective-y prior))
             12.0) ; physics: same mineral line
       (for/or ([e (in-list ents)])
         (raider-in-worker-range? fp (fp-entry-sym e) (fp-entry-x e) (fp-entry-y e)
                                  (car base) (cdr base)))))

(define (entry-is-fog-snapshot? ee)
  (define u (fp-entry-unit ee))
  (and (hash? u)
       (or (eq? (hash-ref u 'snapshot? #f) #t)
           (eqv? (hash-ref u 'display-type 1) 2)))) ; physics: 2 = DisplayType.Snapshot

(define (fog-bldg-stall-key x y)
  (cons (exact-round (fl/ x 2.0)) (exact-round (fl/ y 2.0)))) ; physics: 2.0t per-structure stall bucket

(define LIVE-OBJ-STALL-ROTATE-FRAMES 672) ; physics: 30.0s (672f) stalled live-visible ramp/turtle objective timeout
(define LIVE-OBJ-STALL-RADIUS-TILES 20.0) ; physics: 20.0t ramp/turtle base cluster deprioritization radius

(define (fog-bldg-stall-deprioritized? v-ht x y frame)
  (and (hash? v-ht)
       (let ([st-ht (hash-ref v-ht 'fog-bldg-stall-until-ht #f)])
         (and (hash? st-ht)
              (< frame (hash-ref st-ht (fog-bldg-stall-key x y) -9999))))))

(define (live-obj-stall-deprioritized? v-ht x y frame)
  (and (hash? v-ht)
       (for/or ([zv (in-list (hash-ref v-ht 'live-stall-zones '()))])
         (and (vector? zv)
              (< frame (vector-ref zv 2))
              (fl<= (dist2d x y (vector-ref zv 0) (vector-ref zv 1))
                    LIVE-OBJ-STALL-RADIUS-TILES)))))

(define (snap-geyser-objective-inward gx gy center-cands [enemy-g #f])
  (define best-c
    (for/fold ([bc #f] [bd 20.0] #:result bc) ([pt (in-list center-cands)]) ; physics: <=20.0t base-to-geyser radius
      (if (and (pair? pt) (real? (car pt)) (real? (cdr pt)))
          (let* ([cx0 (to-fl (car pt) gx)] [cy0 (to-fl (cdr pt) gy)] [d (dist2d gx gy cx0 cy0)])
            (if (and (fl>= d 1.5) (fl< d bd)) (values (cons cx0 cy0) d) (values bc bd)))
          (values bc bd))))
  (define fb-c
    (or best-c
        (and enemy-g
             (let-values ([(sx sy cnt)
                           (for/fold ([ax 0.0] [ay 0.0] [n 0])
                                     ([ee (in-list (fp-grid-query-radius enemy-g gx gy 16.0))]) ; physics: 16.0t sibling structures
                             (if (and (entry-is-real-enemy-bldg? ee)
                                      (not (hash-ref GAS-GEYSER-BLDG-SYMS (fp-entry-sym ee) #f))
                                      (fl>= (dist2d gx gy (fp-entry-x ee) (fp-entry-y ee)) 2.0))
                                 (values (fl+ ax (fp-entry-x ee)) (fl+ ay (fp-entry-y ee)) (+ n 1))
                                 (values ax ay n)))])
               (and (> cnt 0) (cons (fl/ sx (exact->inexact cnt)) (fl/ sy (exact->inexact cnt))))))
        (cons 98.0 98.0))) ; physics: arena interior fallback off outer cliff rim
  (define dx (fl- (car fb-c) gx))
  (define dy (fl- (cdr fb-c) gy))
  (define d (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))
  (if (fl< d 1.5)
      (cons gx gy)
      (let ([pull (flmin (clamp-fl (fl* 0.45 d) 3.0 4.0) (flmax 0.0 (fl- d 1.0)))]) ; physics: 3.0..4.0t inward snap off 3x3 geyser
        (cons (fl+ gx (fl* pull (fl/ dx d))) (fl+ gy (fl* pull (fl/ dy d)))))))

;; A sighting can win both strategic scoring and the squad's local override.
;; Match this frame's unit record so other Phoenix remain valid targets.
(define (skip-objective? e home-scout)
  (or (entry-is-hallucination? e)
      (and home-scout (eq? home-scout (fp-entry-unit e)))
      (hash-ref ENDGAME-NOISE-SYMS (fp-entry-sym e) #f)))

(define (nearest-real-enemy-entry fp cx cy radius
                                  #:home-scout [home-scout #f]
                                  #:building-hunt-only? [bldg-hunt? #f]
                                  #:ally-has-aa? [ally-has-aa? #t]
                                  #:ground-squad? [ground-squad? #f]
                                  #:squad-aa-sup [squad-aa-sup 99.0]
                                  #:gnd-pad-pts [gnd-pad-pts '()]
                                  #:visited-ht [v-ht #f]
                                  #:frame [frame 0])
  (define cands (fp-grid-query-radius (frame-perception-enemy-all-grid fp) cx cy radius))
  (for/fold ([best #f] [bd 1e9] #:result best) ([ee (in-list cands)])
    (define sym (fp-entry-sym ee))
    (define ex (fp-entry-x ee))
    (define ey (fp-entry-y ee))
    (define raw-d (dist2d cx cy ex ey))
    (cond
      [(skip-objective? ee home-scout) (values best bd)]
      [(and (enemy-rec-flying? ee)
            (or (not ally-has-aa?)
                (and ground-squad?
                     (or (fl< squad-aa-sup 4.0) ; pro-data: <4.0 AA supply ground squad skips flying distractions
                         (not (terrain-ground-playable? fp gnd-pad-pts ex ey (fp-entry-unit ee)))))))
       (values best bd)]
      [(and v-ht
            (or (and (entry-is-real-enemy-bldg? ee)
                     (entry-is-fog-snapshot? ee)
                     (fog-bldg-stall-deprioritized? v-ht ex ey frame))
                (and (live-obj-stall-deprioritized? v-ht ex ey frame)
                     (or (entry-is-real-enemy-bldg? ee)
                         (fl> raw-d 11.0))))) ; physics: >11.0t ramp garrison yields to stall-rotated outer base
       (values best bd)]
      [(and bldg-hunt?
            (not (entry-is-real-enemy-bldg? ee))
            (memq sym '(scv probe drone drone-burrowed)))
       (values best bd)]
      [else
       (define eff-d
         (if (hash-ref GAS-GEYSER-BLDG-SYMS sym #f)
             (fl+ raw-d 16.0) ; governor-param: rank TownHall/tech/prod ahead of cliff-rim gas geysers
             raw-d))
       (if (fl< eff-d bd) (values ee eff-d) (values best bd))])))

(define ARMED-ENEMY-FORT-SYMS
  (hasheq 'photon-cannon #t 'shield-battery #t 'bunker #t 'planetary-fortress #t
          'spine-crawler #t 'spore-crawler #t 'missile-turret #t 'auto-turret #t
          'pylon-overcharged #t 'nydus-canal #t 'nydus-worm #t))

(define (entry-is-armed-or-fortification? ee)
  (define esym (fp-entry-sym ee))
  (and (not (hash-ref ENDGAME-NOISE-SYMS esym #f))
       (not (hash-ref SQUAD-EXCLUDED-SYMS esym #f))
       (not (entry-is-hallucination? ee))
       (not (memq esym '(scv probe drone drone-burrowed)))
       (if (or (entry-is-real-enemy-bldg? ee) (entry-is-flying-enemy-bldg? ee))
           (hash-ref ARMED-ENEMY-FORT-SYMS esym #f)
           (if (memq esym '(medivac warp-prism warp-prism-phasing overlord-transport))
               (unit-has-cargo? (fp-entry-unit ee))
               #t))))

(define (resolve-armed-cluster-eval-xy fp cx cy near-e squad-has-aa?
                                       #:base-centers [base-centers '()])
  (define nx (fp-entry-x near-e))
  (define ny (fp-entry-y near-e))
  (define eg (frame-perception-enemy-all-grid fp))
  (define raw-34
    (fp-grid-query-radius eg nx ny 34.0)) ; physics: 34.0t backline siege/static-defense lookahead
  (define armed-cands
    (filter (lambda (ee)
              (and (entry-is-armed-or-fortification? ee)
                   (or squad-has-aa?
                       (not (enemy-rec-flying? ee))
                       (> (sim-unit-profile-gnd-hits (lookup-sim-unit-profile (fp-entry-sym ee))) 0) ; physics: >0 air-to-ground threat
                       (memq (fp-entry-sym ee) '(carrier battlecruiser brood-lord tempest void-ray banshee oracle mutalisk)))))
            raw-34))
  (cond
    [(null? armed-cands)
     (if (hash-ref GAS-GEYSER-BLDG-SYMS (fp-entry-sym near-e) #f)
         (let ([pt (snap-geyser-objective-inward nx ny base-centers eg)])
           (values (car pt) (cdr pt) #f))
         (values nx ny #f))]
    [else
     (define seed-e
       (argmin (lambda (ee) (dist2d cx cy (fp-entry-x ee) (fp-entry-y ee))) armed-cands))
     (define sx0 (fp-entry-x seed-e))
     (define sy0 (fp-entry-y seed-e))
     (define-values (wsx wsy wsum)
       (for/fold ([ax 0.0] [ay 0.0] [ws 0.0]) ([ae (in-list armed-cands)])
         (if (fl<= (dist2d (fp-entry-x ae) (fp-entry-y ae) sx0 sy0) 18.0) ; physics: 18.0t connected siege/fortification cluster radius
             (let ([w (flmax 50.0 (sim-unit-profile-value (lookup-sim-unit-profile (fp-entry-sym ae))))]) ; physics: >=50.0 value weight
               (values (fl+ ax (fl* w (fp-entry-x ae))) (fl+ ay (fl* w (fp-entry-y ae))) (fl+ ws w)))
             (values ax ay ws))))
     (define acx (if (fl> wsum 0.0) (fl/ wsx wsum) sx0))
     (define acy (if (fl> wsum 0.0) (fl/ wsy wsum) sy0))
     (if (entry-is-armed-or-fortification? near-e)
         (let* ([dx (fl- acx nx)] [dy (fl- acy ny)] [d (flsqrt (fl+ (fl* dx dx) (fl* dy dy)))])
           (if (fl<= d 20.0) ; physics: <=20.0t shift keeps armed front unit inside 26.0t sim horizon
               (values acx acy seed-e)
               (values (fl+ nx (fl* 20.0 (fl/ dx d))) (fl+ ny (fl* 20.0 (fl/ dy d))) seed-e))) ; physics: 20.0t clamped cluster shift
         (values acx acy seed-e))]))

(define (find-nearest-real-enemy-target-xy fp ref-x ref-y #:ally-has-aa? [ally-has-aa? #t])
  (define g (frame-perception-enemy-all-grid fp))
  (define vec (spatial-grid-entries g))
  (define cnt (spatial-grid-count g))
  (define (best-matching pred)
    (for/fold ([best-pt #f] [bd 1e9] #:result best-pt) ([i (in-range cnt)])
      (define ee (vector-ref vec i))
      (define sym (fp-entry-sym ee))
      (if (and (not (hash-ref ENDGAME-NOISE-SYMS sym #f))
               (or ally-has-aa? (not (enemy-rec-flying? ee)))
               (pred ee sym))
          (let ([d (dist2d ref-x ref-y (fp-entry-x ee) (fp-entry-y ee))])
            (if (fl< d bd)
                (values (cons (fp-entry-x ee) (fp-entry-y ee)) d)
                (values best-pt bd)))
          (values best-pt bd))))
  (or (best-matching (lambda (ee sym)
                       (or (entry-is-real-enemy-bldg? ee)
                           (not (memq sym '(scv probe drone drone-burrowed))))))
      (best-matching (lambda (_ee _sym) #t))))

(define (dedup-sweep-pts pts)
  (for/fold ([acc '()] #:result (reverse acc)) ([pt (in-list pts)])
    (if (and (pair? pt) (real? (car pt)) (real? (cdr pt)))
        (let ([px (to-fl (car pt) SC2-DEFAULT-ENEMY-BASE-X)]
              [py (to-fl (cdr pt) SC2-DEFAULT-ENEMY-BASE-Y)])
          (if (for/or ([q (in-list acc)])
                (fl<= (dist2d px py (car q) (cdr q)) 4.0)) ; physics: 4.0t sweep candidate dedup radius
              acc
              (cons (cons px py) acc)))
        acc)))

;; A remembered building can still be behind a cliff even when a scout is close.
(define (sweep-pad-status fp px py)
  (define vis (frame-perception-visibility-ref fp))
  (cond
    [(fp-grid-ormap-within (frame-perception-enemy-all-grid fp) px py 14.0 ; physics: enemy presence around a base
                           (lambda (ee _d2)
                             (not (hash-ref ENDGAME-NOISE-SYMS (fp-entry-sym ee) #f))))
     'occupied]
    [(if vis
         (eqv? (vis (exact-floor px) (exact-floor py)) 2) ; physics: MapState.visibility = Visible
         (fp-grid-ormap-within (frame-perception-ally-all-grid fp) px py SWEEP-CLEAR-RADIUS-TILES
                               (lambda (_ae _d2) #t)))
     'empty]
    [else 'unknown]))

(define (squad-registry-observer-patrols reg)
  (hash-ref (hash-ref (squad-registry-tether-map reg) 0 (hasheq)) 'outer-base-observer-patrols '()))

(define (squad-registry-sweep-target reg)
  (hash-ref (hash-ref (squad-registry-tether-map reg) 0 (hasheq)) 'winning-sweep-pt #f))

(define (mark-currently-visible-pads-cleared! reg fp candidate-pts frame)
  (define v-ht (squad-registry-visited-sweep-pads reg))
  (for ([pt (in-list candidate-pts)]
        #:when (and (pair? pt) (real? (car pt)) (real? (cdr pt))))
    (define px (to-fl (car pt) SC2-DEFAULT-ENEMY-BASE-X))
    (define py (to-fl (cdr pt) SC2-DEFAULT-ENEMY-BASE-Y))
    (define bk (pad-bucket-key px py))
    (case (sweep-pad-status fp px py)
      [(occupied)
       ;; A new sighting invalidates a previous clear, including the current sweep pass.
       ;; Leave the rotation timer alone for targets that were never cleared.
       (define pass (hash-ref v-ht 'winning-sweep-visited-ht #f))
       (when (and pass (hash-has-key? v-ht (cons 'cleared bk)))
         (hash-remove! pass bk))
       (hash-remove! v-ht (cons 'cleared bk))]
      [(empty)
       (hash-set! v-ht bk frame)
       (hash-set! v-ht (cons 'cleared bk) frame)])))

(define AIR-FLYING-BLDG-SYMS
  (hasheq 'command-center-flying #t 'orbital-command-flying #t
          'barracks-flying #t 'factory-flying #t 'starport-flying #t))

(define AIR-CORNER-HUNTER-SYMS
  (hasheq 'mutalisk #t 'corruptor #t 'viking #t 'viking-fighter #t
          'phoenix #t 'void-ray #t 'liberator #t 'battlecruiser #t
          'carrier #t 'tempest #t))

(define (compute-air-corner-sweep-ring bx0 by0 bx1 by1)
  (define x0 (to-fl bx0 4.0))
  (define y0 (to-fl by0 4.0))
  (define x1 (flmax (fl+ x0 48.0) (to-fl bx1 196.0)))
  (define y1 (flmax (fl+ y0 48.0) (to-fl by1 196.0)))
  (define xm (fl* 0.5 (fl+ x0 x1)))
  (define ym (fl* 0.5 (fl+ y0 y1)))
  (list
   ;; 4 dead-air outer corners: (min+6, min+6), (max-6, min+6), (min+6, max-6), (max-6, max-6)
   (cons (fl+ x0 6.0) (fl+ y0 6.0))
   (cons (fl- x1 6.0) (fl+ y0 6.0))
   (cons (fl+ x0 6.0) (fl- y1 6.0))
   (cons (fl- x1 6.0) (fl- y1 6.0))
   ;; 4 border-edge midpoints
   (cons xm (fl+ y0 6.0))
   (cons xm (fl- y1 6.0))
   (cons (fl+ x0 6.0) ym)
   (cons (fl- x1 6.0) ym)
   ;; 4 quarter-corner dead-air pockets
   (cons (fl+ x0 18.0) (fl+ y0 18.0))
   (cons (fl- x1 18.0) (fl+ y0 18.0))
   (cons (fl+ x0 18.0) (fl- y1 18.0))
   (cons (fl- x1 18.0) (fl- y1 18.0))))

(define FOG-BLDG-STALL-ROTATE-FRAMES 448) ; physics: 20.0s (448f) stalled fog-snapshot structure timeout
(define FOG-BLDG-STALL-DEPRIO-FRAMES 672) ; physics: 30.0s (672f) deprioritization window after stall rotation
(define FOG-SPOTTER-STALL-FRAMES 160)     ; physics: 7.14s (160f) blind high-ground stall triggers flying spotter
(define FOG-SPOTTER-MAX-DIST-TILES 15.5)  ; physics: <15.5t low-ground stall below fog-snapshot structure

(define (visible-enemy-ground-structure-exists? fp [v-ht #f] [frame 0])
  (define eg (frame-perception-enemy-all-grid fp))
  (define ev (spatial-grid-entries eg))
  (for/or ([i (in-range (spatial-grid-count eg))])
    (define ee (vector-ref ev i))
    (and (entry-is-real-enemy-bldg? ee)
         (not (fp-entry-air? ee))
         (not (entry-is-flying-enemy-bldg? ee))
         (not (hash-has-key? AIR-FLYING-BLDG-SYMS (fp-entry-sym ee)))
         (not (and v-ht
                   (entry-is-fog-snapshot? ee)
                   (fog-bldg-stall-deprioritized? v-ht (fp-entry-x ee) (fp-entry-y ee) frame))))))

(define (enemy-static-aa-detection-confirmed? reg fp owm)
  (define v-ht (squad-registry-visited-sweep-pads reg))
  (define eg (frame-perception-enemy-all-grid fp))
  (define ev (spatial-grid-entries eg))
  (define vis-aa-det?
    (for/or ([i (in-range (spatial-grid-count eg))])
      (memq (fp-entry-sym (vector-ref ev i))
            '(missile-turret spore-crawler spore-crawler-uprooted photon-cannon))))
  (define owm-aa-det?
    (cond
      [(opponent-world-model? owm)
       (for/or ([rec (in-hash-values (opponent-world-model-known-bldgs owm))])
         (memq (tracked-enemy-bldg-canon-type rec)
               '(missile-turret spore-crawler photon-cannon)))]
      [(opponent-world-summary? owm)
       (define kb (opponent-world-summary-known-bldg-counts owm))
       (> (+ (hash-ref kb 'missile-turret 0)
             (hash-ref kb 'spore-crawler 0)
             (hash-ref kb 'photon-cannon 0))
          0)]
      [else #f]))
  (when (or vis-aa-det? owm-aa-det?)
    (hash-set! v-ht 'enemy-static-aa-det-confirmed? #t))
  (eq? (hash-ref v-ht 'enemy-static-aa-det-confirmed? #f) #t))

(define (endgame-air-corner-sweep-active? reg fp intent owm base-pts frame)
  (define v-ht (squad-registry-visited-sweep-pads reg))
  (define zero-army-cleanup?
    (endgame-zero-army-cleanup-ready? fp owm v-ht frame #:intent intent))
  (cond
    [(< frame 8064) #f] ; pro-data: >=6:00 (8064f) lifted-structure dead-air sweep horizon
    [zero-army-cleanup? #t]
    [(visible-enemy-ground-structure-exists? fp v-ht frame)
     #f]
    [else
     (define enemy-g (frame-perception-enemy-all-grid fp))
     (define enemy-v (spatial-grid-entries enemy-g))
     (define enemy-n (spatial-grid-count enemy-g))
     (define (pad-cleared-now? px py)
       (or (sweep-pad-cleared? v-ht px py frame)
           (eq? (sweep-pad-status fp px py) 'empty)))
     (define exp-xy (macro-tactical-intent-primary-objective-xy intent))
     (define-values (emx emy)
       (cond
         [(and (opponent-world-model? owm) (pair? (opponent-world-model-pads owm)))
          (define p0 (car (opponent-world-model-pads owm)))
          (values (to-fl (pad-belief-entry-x p0) SC2-DEFAULT-ENEMY-BASE-X)
                  (to-fl (pad-belief-entry-y p0) SC2-DEFAULT-ENEMY-BASE-Y))]
         [(and (pair? exp-xy) (real? (car exp-xy)) (real? (cdr exp-xy)))
          (values (to-fl (car exp-xy) SC2-DEFAULT-ENEMY-BASE-X)
                  (to-fl (cdr exp-xy) SC2-DEFAULT-ENEMY-BASE-Y))]
         [else (values SC2-DEFAULT-ENEMY-BASE-X SC2-DEFAULT-ENEMY-BASE-Y)]))
     (void base-pts)
     (define main-cleared? (pad-cleared-now? emx emy))
     (define active?
       (cond
         [(opponent-world-model? owm)
          (define unc-pads?
            (for/or ([p (in-list (opponent-world-model-pads owm))])
              (and (eq? (pad-belief-entry-state p) 'confirmed-base)
                   (not (pad-cleared-now? (to-fl (pad-belief-entry-x p) emx)
                                          (to-fl (pad-belief-entry-y p) emy))))))
          (define unc-gnd-bldgs?
            (for/or ([rec (in-hash-values (opponent-world-model-known-bldgs owm))])
              (define bt (tracked-enemy-bldg-canon-type rec))
              (define raw-bt (tracked-enemy-bldg-type rec))
              (and (not (hash-has-key? AIR-FLYING-BLDG-SYMS bt))
                   (not (hash-has-key? AIR-FLYING-BLDG-SYMS raw-bt))
                   (not (hash-ref ENDGAME-NOISE-SYMS bt #f))
                   (not (fog-bldg-stall-deprioritized? v-ht (tracked-enemy-bldg-x rec) (tracked-enemy-bldg-y rec) frame))
                   (not (pad-cleared-now? (tracked-enemy-bldg-x rec) (tracked-enemy-bldg-y rec))))))
          (and (not unc-pads?)
               (not unc-gnd-bldgs?)
               (or main-cleared? (opponent-world-model-pads-initialized? owm)))]
         [(opponent-world-summary? owm)
          (or main-cleared? (= (opponent-world-summary-confirmed-bases owm) 0))]
         [else
          (or main-cleared?
              (for/and ([i (in-range enemy-n)])
                (define ee (vector-ref enemy-v i))
                (or (fp-entry-air? ee)
                    (entry-is-flying-enemy-bldg? ee)
                    (hash-has-key? AIR-FLYING-BLDG-SYMS (fp-entry-sym ee))
                    (hash-ref ENDGAME-NOISE-SYMS (fp-entry-sym ee) #f))))]))
     active?]))

(define (resolve-stalled-fog-bldg-spotter-xy reg fp eligible-entries base-pts intent frame)
  (define v-ht (squad-registry-visited-sweep-pads reg))
  (define eg (frame-perception-enemy-all-grid fp))
  (define ev (spatial-grid-entries eg))
  (define en (spatial-grid-count eg))
  (define any-live-vis-enemy?
    (for/or ([i (in-range en)])
      (define ee (vector-ref ev i))
      (and (not (entry-is-fog-snapshot? ee))
           (not (hash-ref ENDGAME-NOISE-SYMS (fp-entry-sym ee) #f)))))
  (define main-ents
    (let ([ms (filter (lambda (ee) (eq? (squad-registry-owner-of reg (fp-entry-tag ee)) 'main-army))
                      eligible-entries)])
      (if (pair? ms)
          ms
          (filter (lambda (ee)
                    (and (not (recon-only-entry? ee))
                         (not (hash-ref DETECTOR-OR-SUPPORT-SYMS (fp-entry-sym ee) #f))
                         (not (hash-ref ARMY-SUPPORT-NON-COMBAT-SYMS (fp-entry-sym ee) #f))))
                  eligible-entries))))
  (define-values (spot-ee min-d)
    (if (or any-live-vis-enemy? (null? main-ents))
        (values #f 999.0)
        (for/fold ([best #f] [bd 999.0]) ([i (in-range en)])
          (define ee (vector-ref ev i))
          (if (and (entry-is-real-enemy-bldg? ee) (entry-is-fog-snapshot? ee))
              (let ([d (for/fold ([md 999.0]) ([ae (in-list main-ents)])
                         (flmin md (dist2d (fp-entry-x ae) (fp-entry-y ae) (fp-entry-x ee) (fp-entry-y ee))))])
                (if (fl< d bd) (values ee d) (values best bd)))
              (values best bd)))))
  (cond
    [(and spot-ee (fl< min-d FOG-SPOTTER-MAX-DIST-TILES))
     (define-values (mcx mcy _msup _msp) (entries-centroid-and-supply main-ents 98.0 98.0))
     (define prev-pos (hash-ref v-ht 'hg-fog-spot-pos #f))
     (define prev-since (hash-ref v-ht 'hg-fog-spot-since #f))
     (when (or (not prev-since) (not (pair? prev-pos))
               (fl>= (dist2d mcx mcy (car prev-pos) (cdr prev-pos)) 2.5)) ; physics: <2.5t vanguard stall threshold
       (hash-set! v-ht 'hg-fog-spot-since frame)
       (hash-set! v-ht 'hg-fog-spot-pos (cons mcx mcy)))
     (if (>= (- frame (hash-ref v-ht 'hg-fog-spot-since frame)) FOG-SPOTTER-STALL-FRAMES)
         (let* ([exp-xy (macro-tactical-intent-primary-objective-xy intent)]
                [cands (append (if (and (pair? exp-xy) (real? (car exp-xy)) (real? (cdr exp-xy))) (list exp-xy) '())
                               (hash-ref v-ht 'base-center-cands '()) base-pts)]
                [tgt (if (hash-ref GAS-GEYSER-BLDG-SYMS (fp-entry-sym spot-ee) #f)
                         (snap-geyser-objective-inward (fp-entry-x spot-ee) (fp-entry-y spot-ee) cands eg)
                         (cons (fp-entry-x spot-ee) (fp-entry-y spot-ee)))])
           (hash-set! v-ht 'hg-fog-spot-target tgt)
           (hash-set! v-ht 'hg-fog-spot-hold-until (+ frame FOG-SPOTTER-STALL-FRAMES))
           tgt)
         #f)]
    [(< frame (hash-ref v-ht 'hg-fog-spot-hold-until -9999))
     (hash-ref v-ht 'hg-fog-spot-target #f)]
    [else
     (for ([k (in-list '(hg-fog-spot-since hg-fog-spot-pos hg-fog-spot-target hg-fog-spot-tag))])
       (hash-remove! v-ht k))
     #f]))

(define (fp-all-enemy-townhall-entries fp)
  (define g (frame-perception-enemy-all-grid fp))
  (define vec (spatial-grid-entries g))
  (for/fold ([acc '()]) ([i (in-range (spatial-grid-count g))])
    (define ee (vector-ref vec i))
    (if (memq (fp-entry-sym ee)
              '(nexus command-center command-center-flying
                orbital-command orbital-command-flying planetary-fortress
                hatchery lair hive))
        (cons ee acc)
        acc)))

;; Unified continuous spatial objective scorer across:
;;   (1) Enemies threatening own territory (<=28t of owned bases or <=16t of owned structures)
;;   (2) Visible enemy combat units & structures
;;   (3) Known uncleared OWM enemy bases & structures
;;   (4) All map expansion pads + dynamic 9-point interior grid scored by (staleness_sec - 0.30 * dist_from_squad)
(define (resolve-primary-objective reg fp intent owm owm-ctx base-pts stage-pt army-ref-x army-ref-y frame
                                   #:home-scout [home-scout #f]
                                   #:winning-sweep-active? [winning-sweep-active? #f]
                                   #:proportional-home-peel? [proportional-home-peel? #f])
  (void stage-pt)
  (define v-ht (squad-registry-visited-sweep-pads reg))
  (define main-sq-rec (hash-ref (squad-registry-squads reg) 'main-army #f))
  (define main-actively-committing?
    (and main-sq-rec (eq? (squad-record-state main-sq-rec) 'commit)))

  ;; 1. Expire visited & cleared pad marks older than 120s (2688f) so rebuilt hidden bases re-age and get re-swept
  (for ([k (in-list (hash-keys v-ht))])
    (when (and (pair? k)
               (or (exact-integer? (car k))
                   (eq? (car k) 'air-corner-f)
                   (eq? (car k) 'cleared))
               (> (- frame (hash-ref v-ht k -9999)) SWEEP-VISIT-TTL-FRAMES))
      (hash-remove! v-ht k)))
  (hash-set! v-ht 'live-stall-zones
             (filter (lambda (zv) (and (vector? zv) (> (vector-ref zv 2) frame)))
                     (hash-ref v-ht 'live-stall-zones '())))

  ;; Rotate stuck active ground sweep waypoint (>672f = 30s in 'commit without <=9.0t sight clearance);
  ;; NEVER mark an unpathable dead-air corner waypoint visited on 672f ground-stuck timeout!
  (define prev-target (hash-ref v-ht 'active-sweep-pt #f))
  (define prev-since  (hash-ref v-ht 'active-sweep-since -9999))
  (cond
    [(not main-actively-committing?)
     (when (pair? prev-target)
       (hash-set! v-ht 'active-sweep-since frame))]
    [(and (pair? prev-target)
          (not (hash-ref v-ht 'active-sweep-is-air-corner? #f))
          (> (- frame prev-since) SWEEP-WAYPOINT-TIMEOUT-FRAMES))
     (hash-set! v-ht (pad-bucket-key (car prev-target) (cdr prev-target)) frame)
     (hash-remove! v-ht 'active-sweep-pt)
     (set! prev-target #f)]
    [else (void)])

  (define ally-g (frame-perception-ally-all-grid fp))
  (define ally-v (spatial-grid-entries ally-g))
  (define ally-n (spatial-grid-count ally-g))
  (define enemy-g (frame-perception-enemy-all-grid fp))
  (define enemy-v (spatial-grid-entries enemy-g))
  (define enemy-n (spatial-grid-count enemy-g))

  (define stall-until-ht (hash-ref! v-ht 'fog-bldg-stall-until-ht (lambda () (make-hash))))
  (for ([fk (in-list (hash-keys stall-until-ht))])
    (when (<= (hash-ref stall-until-ht fk -9999) frame)
      (hash-remove! stall-until-ht fk)))
  (define-values (cur-ebldg-cnt cur-vis-ecnt cur-total-ecnt cur-ehp-sum)
    (for/fold ([bc 0] [vc 0] [tc 0] [hs 0.0]) ([i (in-range enemy-n)])
      (define ee (vector-ref enemy-v i))
      (if (skip-objective? ee home-scout)
          (values bc vc tc hs)
          (let* ([uh (fp-entry-unit ee)]
                 [hp0 (if (hash? uh) (to-fl (or (hash-ref uh 'hp #f) (hash-ref uh 'health 0.0)) 0.0) 0.0)]
                 [sh0 (if (hash? uh) (to-fl (hash-ref uh 'shield 0.0) 0.0) 0.0)])
            (values (if (entry-is-real-enemy-bldg? ee) (+ bc 1) bc)
                    (if (entry-is-fog-snapshot? ee) vc (+ vc 1))
                    (+ tc 1)
                    (fl+ hs (fl+ (flmax 0.0 hp0) (flmax 0.0 sh0))))))))
  (define has-owm-dest? (or (opponent-world-summary? owm) (opponent-world-model? owm)))
  (define cur-dest-val
    (let ([s (cond [(opponent-world-summary? owm) owm]
                   [(opponent-world-model? owm) (opponent-world-model-last-summary owm)]
                   [else #f])])
      (if (opponent-world-summary? s)
          (fl+ (to-fl (opponent-world-summary-destroyed-min s) 0.0)
               (to-fl (opponent-world-summary-destroyed-gas s) 0.0))
          0.0)))
  (define enemy-dmg-or-kill?
    (and (hash-has-key? v-ht 'fog-prev-ebldg-cnt)
         (or (fl> cur-dest-val (fl+ (hash-ref v-ht 'fog-prev-dest-val 0.0) 0.5)) ; physics: >0.5 enemy res destroyed
             (< cur-ebldg-cnt (hash-ref v-ht 'fog-prev-ebldg-cnt 0))
             (and (not has-owm-dest?) (< cur-total-ecnt (hash-ref v-ht 'fog-prev-total-ecnt 0)))
             (and (= cur-ebldg-cnt (hash-ref v-ht 'fog-prev-ebldg-cnt 0))
                  (= cur-vis-ecnt (hash-ref v-ht 'fog-prev-vis-ecnt 0))
                  (fl< cur-ehp-sum (fl- (hash-ref v-ht 'fog-prev-ehp-sum 0.0) 0.5)))))) ; physics: >0.5 HP/shield damage
  (hash-set! v-ht 'fog-prev-ebldg-cnt cur-ebldg-cnt)
  (hash-set! v-ht 'fog-prev-vis-ecnt cur-vis-ecnt)
  (hash-set! v-ht 'fog-prev-total-ecnt cur-total-ecnt)
  (hash-set! v-ht 'fog-prev-ehp-sum cur-ehp-sum)
  (hash-set! v-ht 'fog-prev-dest-val cur-dest-val)
  (define main-ents-obj
    (let ([ms (for/fold ([acc '()]) ([i (in-range ally-n)])
                (define ae (vector-ref ally-v i))
                (if (and (not (fp-entry-bldg? ae))
                         (eq? (squad-registry-owner-of reg (fp-entry-tag ae)) 'main-army))
                    (cons ae acc)
                    acc))])
      (if (pair? ms)
          ms
          (for/fold ([acc '()]) ([i (in-range ally-n)])
            (define ae (vector-ref ally-v i))
            (define asym (fp-entry-sym ae))
            (if (and (not (fp-entry-bldg? ae))
                     (not (memq asym '(scv probe drone drone-burrowed)))
                     (not (hash-ref SQUAD-EXCLUDED-SYMS asym #f))
                     (not (hash-ref DETECTOR-OR-SUPPORT-SYMS asym #f))
                     (not (hash-ref ARMY-SUPPORT-NON-COMBAT-SYMS asym #f))
                     (not (recon-only-entry? ae)))
                (cons ae acc)
                acc)))))
  (define (fog-vanguard-xy tx ty)
    (if (pair? main-ents-obj)
        (let-values ([(mcx mcy _ms _msp) (entries-centroid-and-supply main-ents-obj army-ref-x army-ref-y)])
          (let-values ([(vx vy _vs) (compute-vanguard-locus-and-supply main-ents-obj tx ty mcx mcy)])
            (cons vx vy)))
        (cons army-ref-x army-ref-y)))
  (define prev-fpt (hash-ref v-ht 'active-fog-bldg-pt #f))
  (define cur-vg-pt
    (if (pair? prev-fpt) (fog-vanguard-xy (car prev-fpt) (cdr prev-fpt)) (cons army-ref-x army-ref-y)))
  (define cur-vgx (car cur-vg-pt))
  (define cur-vgy (cdr cur-vg-pt))
  (define prev-fk (hash-ref v-ht 'active-fog-bldg-key #f))
  (when prev-fk
    (define prev-fvg (hash-ref v-ht 'active-fog-bldg-vg #f))
    (define prev-fsince (hash-ref v-ht 'active-fog-bldg-since frame))
    (cond
      [(or enemy-dmg-or-kill?
           (not (pair? prev-fvg))
           (and main-sq-rec (eq? (squad-record-state main-sq-rec) 'retreat))
           (fl>= (dist2d cur-vgx cur-vgy (car prev-fvg) (cdr prev-fvg)) 2.5)) ; physics: >=2.5t vanguard movement resets stall
       (hash-set! v-ht 'active-fog-bldg-since frame)
       (hash-set! v-ht 'active-fog-bldg-vg (cons cur-vgx cur-vgy))]
      [(>= (- frame prev-fsince) FOG-BLDG-STALL-ROTATE-FRAMES)
       (hash-set! stall-until-ht prev-fk (+ frame FOG-BLDG-STALL-DEPRIO-FRAMES))
       (hash-remove! v-ht 'near-e-fog-lock?)
       (hash-remove! v-ht 'active-fog-bldg-key)]))

  (define prev-lpt (hash-ref v-ht 'active-live-stall-pt #f))
  (define sub-crit-turtle-prev? (eq? (hash-ref v-ht 'sub-critical-turtle-active? #f) #t))
  (when (and (pair? prev-lpt) (pair? main-ents-obj))
    (define lvg-pt (fog-vanguard-xy (car prev-lpt) (cdr prev-lpt)))
    (define lvgx (car lvg-pt))
    (define lvgy (cdr lvg-pt))
    (define prev-lvg (hash-ref v-ht 'active-live-stall-vg #f))
    (define prev-lsince (hash-ref v-ht 'active-live-stall-since frame))
    (define lpt-own-terr?
      (for/or ([bp (in-list base-pts)])
        (fl<= (dist2d (car prev-lpt) (cdr prev-lpt) (car bp) (cdr bp)) 28.0))) ; physics: 28.0t own-base defense perimeter
    (define emain-pt (hash-ref v-ht 'enemy-main-pt #f))
    (define has-alt-live-or-owm-target?
      (if sub-crit-turtle-prev?
          (or (for/or ([eth (in-list (fp-all-enemy-townhall-entries fp))])
                (and (fl> (dist2d (fp-entry-x eth) (fp-entry-y eth) (car prev-lpt) (cdr prev-lpt))
                          LIVE-OBJ-STALL-RADIUS-TILES)
                     (or (not (pair? emain-pt))
                         (fl>= (dist2d (fp-entry-x eth) (fp-entry-y eth) (car emain-pt) (cdr emain-pt)) 24.0)))) ; physics: >=24.0t alt outer TH
              (and (opponent-world-model? owm)
                   (for/or ([rec (in-hash-values (opponent-world-model-known-bldgs owm))])
                     (and (memq (tracked-enemy-bldg-canon-type rec)
                                '(command-center orbital-command planetary-fortress nexus hatchery lair hive))
                          (fl> (dist2d (tracked-enemy-bldg-x rec) (tracked-enemy-bldg-y rec) (car prev-lpt) (cdr prev-lpt))
                               LIVE-OBJ-STALL-RADIUS-TILES)
                          (or (not (pair? emain-pt))
                              (fl>= (dist2d (tracked-enemy-bldg-x rec) (tracked-enemy-bldg-y rec) (car emain-pt) (cdr emain-pt)) 24.0)))))) ; physics: >=24.0t OWM outer TH
          (or (for/or ([i (in-range enemy-n)])
                (define ee (vector-ref enemy-v i))
                (and (entry-is-real-enemy-bldg? ee)
                     (fl> (dist2d (fp-entry-x ee) (fp-entry-y ee) (car prev-lpt) (cdr prev-lpt))
                          LIVE-OBJ-STALL-RADIUS-TILES)))
              (and (opponent-world-model? owm)
                   (for/or ([rec (in-hash-values (opponent-world-model-known-bldgs owm))])
                     (fl> (dist2d (tracked-enemy-bldg-x rec) (tracked-enemy-bldg-y rec) (car prev-lpt) (cdr prev-lpt))
                          LIVE-OBJ-STALL-RADIUS-TILES))))))
    (define live-stall-eligible?
      (and (not lpt-own-terr?)
           has-alt-live-or-owm-target?
           (or (> cur-vis-ecnt 0) sub-crit-turtle-prev?)
           (or main-actively-committing?
               sub-crit-turtle-prev?
               (fl<= (dist2d lvgx lvgy (car prev-lpt) (cdr prev-lpt)) 36.0)))) ; physics: <=36.0t ramp/choke standoff horizon
    ;; Cohesive Pro Base-Switch Rotation (`>= 10.0s` = 224f stall outside heavily fortified choke with exposed alt expansion)
    (define prev-sim-tr (to-fl (hash-ref v-ht 'last-main-sim-trade-ratio 1.0) 1.0))
    (define prev-lpt-fort
      (for/fold ([feq 0.0]) ([ee (in-list (fp-grid-query-radius enemy-g (car prev-lpt) (cdr prev-lpt) 15.0))]) ; physics: 15.0t choke fort ring
        (fl+ feq (case (fp-entry-sym ee)
                   [(planetary-fortress) 2.2] [(siege-tank-sieged) 1.3] [(lurker-burrowed lurker-mp-burrowed) 1.2]
                   [(liberator-ag bunker) 1.0] [(photon-cannon) 0.9] [(siege-tank spine-crawler) 0.75]
                   [(shield-battery) 0.65] [else 0.0]))))
    (define fortified-choke-stall?
      (and (fl>= prev-lpt-fort 2.0) ; pro-data: >=2.0 choke fortifications triggers faster 10s Pro base-switch
           (fl< prev-sim-tr 1.05))) ; governor-param: <1.05x stall outside fortified choke
    (define eff-stall-rotate-f
      (if fortified-choke-stall? BASE-SWITCH-STALL-ROTATE-FRAMES LIVE-OBJ-STALL-ROTATE-FRAMES))
    (cond
      [(or (not live-stall-eligible?)
           enemy-dmg-or-kill?
           (not (pair? prev-lvg))
           (and main-sq-rec (eq? (squad-record-state main-sq-rec) 'retreat))
           (fl>= (dist2d lvgx lvgy (car prev-lvg) (cdr prev-lvg)) 2.5)) ; physics: >=2.5t vanguard movement resets stall
       (hash-set! v-ht 'active-live-stall-since frame)
       (hash-set! v-ht 'active-live-stall-vg lvg-pt)]
      [(>= (- frame prev-lsince) eff-stall-rotate-f)
       (define eval-pt0 (hash-ref v-ht 'last-main-eval-pt #f))
       (define extra-zones
         (if (and (pair? eval-pt0)
                  (fl> (dist2d (car eval-pt0) (cdr eval-pt0) (car prev-lpt) (cdr prev-lpt)) 6.0)) ; physics: >6.0t distinct ramp eval locus
             (list (vector (car eval-pt0) (cdr eval-pt0) (+ frame LIVE-OBJ-STALL-ROTATE-FRAMES)))
             '()))
       (hash-set! v-ht 'live-stall-zones
                  (append (cons (vector (car prev-lpt) (cdr prev-lpt) (+ frame LIVE-OBJ-STALL-ROTATE-FRAMES))
                                extra-zones)
                          (hash-ref v-ht 'live-stall-zones '())))
       (when fortified-choke-stall?
         (define alt-exp-pts
           (filter (lambda (pt)
                     (and (fl> (dist2d (car pt) (cdr pt) (car prev-lpt) (cdr prev-lpt)) LIVE-OBJ-STALL-RADIUS-TILES)
                          (fl< (for/fold ([f0 0.0]) ([ee (in-list (fp-grid-query-radius enemy-g (car pt) (cdr pt) 15.0))])
                                 (fl+ f0 (case (fp-entry-sym ee)
                                           [(planetary-fortress) 2.2] [(siege-tank-sieged) 1.3] [(bunker) 1.0]
                                           [(photon-cannon) 0.9] [(spine-crawler) 0.75] [else 0.0])))
                               2.0)))
                   (append (for/list ([eth (in-list (fp-all-enemy-townhall-entries fp))])
                             (cons (fp-entry-x eth) (fp-entry-y eth)))
                           (if (opponent-world-model? owm)
                               (for/list ([p (in-list (opponent-world-model-pads owm))]
                                          #:when (eq? (pad-belief-entry-state p) 'confirmed-base))
                                 (cons (to-fl (pad-belief-entry-x p) 0.0) (to-fl (pad-belief-entry-y p) 0.0)))
                               '())
                           (if (or (opponent-world-model? owm) (opponent-world-summary? owm))
                               (owm-confirmed-enemy-base-pts owm)
                               '()))))
         (when (pair? alt-exp-pts)
           (define best-alt
             (argmax (lambda (pt)
                       (fl- (dist2d (car pt) (cdr pt) (car prev-lpt) (cdr prev-lpt))
                            (fl* 0.50 (dist2d (car pt) (cdr pt) lvgx lvgy)))) ; pro-data: dist_from_enemy_choke - 0.5 * travel_dist
                     alt-exp-pts))
           (hash-set! v-ht 'base-switch-target (vector (car best-alt) (cdr best-alt) (+ frame 448))))) ; pro-data: 20s cohesive rotation lock
       (hash-remove! v-ht 'active-live-stall-pt)]))

  (define no-vis-enemy-ths? (null? (fp-all-enemy-townhall-entries fp)))
  (define main-flying-aa-sup
    (if (pair? main-ents-obj)
        (for/fold ([fas 0.0]) ([ae (in-list main-ents-obj)])
          (if (and (fp-entry-air? ae) (ally-entry-has-aa-dps? ae))
              (fl+ fas (flmax 0.5 (fp-entry-sup ae))) ; physics: >=0.5 supply quantum
              fas))
        (for/fold ([fas 0.0]) ([i (in-range ally-n)])
          (define ae (vector-ref ally-v i))
          (if (and (not (fp-entry-bldg? ae)) (fp-entry-air? ae) (ally-entry-has-aa-dps? ae))
              (fl+ fas (flmax 0.5 (fp-entry-sup ae)))
              fas))))
  (define main-is-ground-sq? (fl< main-flying-aa-sup 2.0)) ; physics: <2.0 flying AA supply cannot pursue air over void terrain
  (define main-aa-sup
    (if (pair? main-ents-obj)
        (for/fold ([as 0.0]) ([ae (in-list main-ents-obj)])
          (if (ally-entry-has-aa-dps? ae) (fl+ as (flmax 0.5 (fp-entry-sup ae))) as)) ; physics: >=0.5 supply quantum
        (for/fold ([as 0.0]) ([i (in-range ally-n)])
          (define ae (vector-ref ally-v i))
          (if (and (ally-entry-has-aa-dps? ae)
                   (or (not (eq? (fp-entry-sym ae) 'queen))
                       no-vis-enemy-ths?
                       (not (for/or ([bp (in-list base-pts)])
                              (fl<= (dist2d (fp-entry-x ae) (fp-entry-y ae) (car bp) (cdr bp)) 10.0))))) ; physics: 10.0t Queen tether
              (fl+ as (flmax 0.5 (fp-entry-sup ae)))
              as))))
  (define ally-has-aa?
    (for/or ([i (in-range ally-n)])
      (define ae (vector-ref ally-v i))
      (and (not (fp-entry-bldg? ae))
           (fp-entry-anti-air? ae)
           (or (not (eq? (fp-entry-sym ae) 'queen))
               no-vis-enemy-ths?
               (not (for/or ([bp (in-list base-pts)])
                      (fl<= (dist2d (fp-entry-x ae) (fp-entry-y ae) (car bp) (cdr bp))
                            10.0))))))) ; physics: 10.0t home-tethered Queen exclusion unless enemy THs cleared

  (define (ally-clears-pad? px py)
    (eq? (sweep-pad-status fp px py) 'empty))

  (define (near-own-base? px py [rad 14.0]) ; physics: 14.0t owned TownHall pad exclusion radius
    (for/or ([bp (in-list base-pts)])
      (fl<= (dist2d px py (car bp) (cdr bp)) rad)))

  (define explicit (macro-tactical-intent-primary-objective-xy intent))
  (define explicit-cands
    (if (and (pair? explicit) (real? (car explicit)) (real? (cdr explicit)))
        (dedup-sweep-pts (list explicit))
        '()))

  (define owm-pads
    (if (opponent-world-model? owm) (opponent-world-model-pads owm) '()))
  (define ring-entries
    (if (or (opponent-world-model? owm) (opponent-world-summary? owm))
        (owm-expansion-ring-pad-entries owm)
        '()))
  (define pad-owm-age-ht (make-hash))
  (for ([p (in-list owm-pads)])
    (define bk (pad-bucket-key (to-fl (pad-belief-entry-x p) 0.0)
                               (to-fl (pad-belief-entry-y p) 0.0)))
    (hash-set! pad-owm-age-ht bk
               (max (hash-ref pad-owm-age-ht bk -9999)
                    (pad-belief-entry-last-seen-frame p)
                    (pad-belief-entry-last-cleared-frame p))))
  (for ([re (in-list ring-entries)])
    (define px (to-fl (vector-ref re 0) 0.0))
    (define py (to-fl (vector-ref re 1) 0.0))
    (define lv (vector-ref re 2))
    (define bk (pad-bucket-key px py))
    (when (exact-integer? lv)
      (hash-set! pad-owm-age-ht bk (max (hash-ref pad-owm-age-ht bk -9999) lv))))

  (define confirmed-owm-cands
    (dedup-sweep-pts
     (append
      (for/list ([p (in-list owm-pads)]
                 #:when (eq? (pad-belief-entry-state p) 'confirmed-base))
        (cons (pad-belief-entry-x p) (pad-belief-entry-y p)))
      (if (or (opponent-world-model? owm) (opponent-world-summary? owm))
          (owm-confirmed-enemy-base-pts owm)
          '()))))

  (define (owm-bldg-prio bsym)
    (cond
      [(memq bsym '(hatchery lair hive command-center command-center-flying
                    orbital-command orbital-command-flying planetary-fortress nexus)) 3]
      [(hash-ref GAS-GEYSER-BLDG-SYMS bsym #f) 0]
      [(hash-ref CORE-TECH-OR-PROD-BLDG-SYMS bsym #f) 2]
      [else 1]))
  (define owm-known-bldg-recs
    (if (not (opponent-world-model? owm))
        '()
        (let ([sorted-raw
               (sort (for/list ([rec (in-hash-values (opponent-world-model-known-bldgs owm))]
                                #:when (not (hash-ref ENDGAME-NOISE-SYMS (tracked-enemy-bldg-canon-type rec) #f)))
                       (vector (to-fl (tracked-enemy-bldg-x rec) SC2-DEFAULT-ENEMY-BASE-X)
                               (to-fl (tracked-enemy-bldg-y rec) SC2-DEFAULT-ENEMY-BASE-Y)
                               (tracked-enemy-bldg-canon-type rec)))
                     > #:key (lambda (v) (owm-bldg-prio (vector-ref v 2))))])
          (for/fold ([acc '()] #:result (reverse acc)) ([v (in-list sorted-raw)])
            (if (for/or ([q (in-list acc)])
                  (fl<= (dist2d (vector-ref v 0) (vector-ref v 1) (vector-ref q 0) (vector-ref q 1)) 2.0)) ; physics: 2.0t building footprint dedup
                acc
                (cons v acc))))))
  (define owm-known-bldg-cands
    (dedup-sweep-pts
     (map (lambda (v) (cons (vector-ref v 0) (vector-ref v 1))) owm-known-bldg-recs)))

  (define other-owm-cands
    (dedup-sweep-pts
     (append
      (for/list ([p (in-list owm-pads)]
                 #:when (not (eq? (pad-belief-entry-state p) 'confirmed-base)))
        (cons (pad-belief-entry-x p) (pad-belief-entry-y p)))
      (for/list ([re (in-list ring-entries)])
        (cons (vector-ref re 0) (vector-ref re 1)))
      (let ([up (owm-tactical-context-urgent-scout-xy owm-ctx)])
        (if (and (pair? up) (real? (car up)) (real? (cdr up)))
            (list up)
            '())))))

  ;; Derive dynamic playable bounds & 4x4 edge/corner-inclusive sweep grid (0.10, 0.37, 0.63, 0.90)
  (define-values (min-obs-x min-obs-y max-obs-x max-obs-y
                  pad-min-x pad-min-y pad-max-x pad-max-y)
    (let* ([upd (lambda (px py minx miny maxx maxy)
                  (define fx (if (real? px) (to-fl px 32.0) 32.0))
                  (define fy (if (real? py) (to-fl py 32.0) 32.0))
                  (values (if (and (fl> fx 1.0) (fl< fx minx)) fx minx)
                          (if (and (fl> fy 1.0) (fl< fy miny)) fy miny)
                          (if (fl> fx maxx) fx maxx)
                          (if (fl> fy maxy) fy maxy)))])
      (define-values (pmnx1 pmny1 pmxx1 pmxy1)
        (for/fold ([mnx 32.0] [mny 32.0] [mxx 0.0] [mxy 0.0])
                  ([bp (in-list (append base-pts explicit-cands confirmed-owm-cands other-owm-cands))])
          (upd (car bp) (cdr bp) mnx mny mxx mxy)))
      (define-values (mnx1 mny1 mxx1 mxy1)
        (for/fold ([mnx pmnx1] [mny pmny1] [mxx pmxx1] [mxy pmxy1])
                  ([bp (in-list owm-known-bldg-cands)])
          (upd (car bp) (cdr bp) mnx mny mxx mxy)))
      (define-values (mnx2 mny2 mxx2 mxy2)
        (for/fold ([mnx mnx1] [mny mny1] [mxx mxx1] [mxy mxy1]) ([i (in-range ally-n)])
          (define ae (vector-ref ally-v i))
          (if (fp-entry-air? ae) (values mnx mny mxx mxy) (upd (fp-entry-x ae) (fp-entry-y ae) mnx mny mxx mxy))))
      (define-values (mnx3 mny3 mxx3 mxy3)
        (for/fold ([mnx mnx2] [mny mny2] [mxx mxx2] [mxy mxy2]) ([i (in-range enemy-n)])
          (define ee (vector-ref enemy-v i))
          (if (enemy-rec-flying? ee) (values mnx mny mxx mxy) (upd (fp-entry-x ee) (fp-entry-y ee) mnx mny mxx mxy))))
      (values mnx3 mny3 mxx3 mxy3 pmnx1 pmny1 (flmax 140.0 pmxx1) (flmax 140.0 pmxy1))))
  (define gnd-pad-pts
    (dedup-sweep-pts (append base-pts explicit-cands confirmed-owm-cands other-owm-cands)))
  (hash-set! v-ht 'gnd-pad-pts gnd-pad-pts)
  (define play-x0 (clamp-fl (fl- min-obs-x 16.0) 14.0 24.0)) ; physics: inferred playable X lower bound
  (define play-y0 (clamp-fl (fl- min-obs-y 16.0) 14.0 24.0)) ; physics: inferred playable Y lower bound
  (define play-x1 (flmax 148.0 (flmin 224.0 (fl+ max-obs-x 16.0)))) ; physics: inferred playable X upper bound
  (define play-y1 (flmax 148.0 (flmin 224.0 (fl+ max-obs-y 16.0)))) ; physics: inferred playable Y upper bound
  (define border-x0 (clamp-fl (fl- pad-min-x 29.5) 3.0 10.0)) ; physics: static expansion-pad outer dead-air X min border
  (define border-y0 (clamp-fl (fl- pad-min-y 29.5) 3.0 10.0)) ; physics: static expansion-pad outer dead-air Y min border
  (define border-x1 (clamp-fl (fl+ pad-max-x 29.5) 148.0 232.0)) ; physics: static expansion-pad outer dead-air X max border
  (define border-y1 (clamp-fl (fl+ pad-max-y 29.5) 148.0 232.0)) ; physics: static expansion-pad outer dead-air Y max border
  (define air-corner-ring-pts
    (compute-air-corner-sweep-ring border-x0 border-y0 border-x1 border-y1))
  (hash-set! v-ht 'air-corner-ring-pts air-corner-ring-pts)
  ;; Mark dead-air corner waypoints visited ONLY when a flying ally arrives within <=7.5t (ensuring >=10t sight covers true corner)!
  (for ([cp (in-list air-corner-ring-pts)])
    (define cpx (car cp))
    (define cpy (cdr cp))
    (when (and (not (fp-grid-ormap-within enemy-g cpx cpy 14.0 ; physics: 14.0t non-noise enemy blocks air-corner clearance
                                          (lambda (ee _d2)
                                            (not (hash-ref ENDGAME-NOISE-SYMS (fp-entry-sym ee) #f)))))
               (for/or ([ae-i (in-range ally-n)])
                 (define ae (vector-ref ally-v ae-i))
                 (and (fp-entry-air? ae)
                      (fl<= (dist2d (fp-entry-x ae) (fp-entry-y ae) cpx cpy)
                            7.5)))) ; physics: <=7.5t flyer arrival guarantees 10.0t sight covers outer corner pocket
      (hash-set! v-ht (cons 'air-corner-f (pad-bucket-key cpx cpy)) frame)))
  (define fallback-grid-cands
    (for*/list ([fx (in-list '(0.10 0.37 0.63 0.90))] ; physics: 4x4 edge/corner-inclusive X sweep quantiles
                [fy (in-list '(0.10 0.37 0.63 0.90))]) ; physics: 4x4 edge/corner-inclusive Y sweep quantiles
      (cons (fl+ play-x0 (fl* fx (fl- play-x1 play-x0)))
            (fl+ play-y0 (fl* fy (fl- play-y1 play-y0))))))

  (define all-pad-cands
    (dedup-sweep-pts
     (append explicit-cands confirmed-owm-cands owm-known-bldg-cands other-owm-cands fallback-grid-cands)))
  (hash-set! v-ht 'all-sweep-pad-cands all-pad-cands)

  ;; Stamp own bases and pads observed empty this frame.
  (for ([bp (in-list base-pts)])
    (hash-set! v-ht (pad-bucket-key (car bp) (cdr bp)) frame))
  (mark-currently-visible-pads-cleared! reg fp all-pad-cands frame)

  ;; Track maximum unscouted/stale pad age (seconds) for Goal-Activation Cortex feature 23
  (define max-pad-stale-sec
    (for/fold ([ms 0.0]) ([pt (in-list all-pad-cands)]
                          #:when (not (near-own-base? (car pt) (cdr pt))))
      (define bk (pad-bucket-key (car pt) (cdr pt)))
      (define lv (or (hash-ref v-ht bk #f) (hash-ref pad-owm-age-ht bk -9999)))
      (define age-s (if (< lv 0) 120.0 (fl/ (exact->inexact (max 0 (- frame lv))) SC2-FASTER-FPS))) ; physics: 120s max staleness cap
      (flmax ms (clamp-fl age-s 0.0 120.0))))
  (hash-set! v-ht 'max-pad-stale-sec max-pad-stale-sec)

  (define best-pt #f)
  (define best-sc -1e9)
  (define best-is-sweep? #f)
  (define best-fog-key #f)
  (define (consider! px py sc sweep-cand? [fog-key #f])
    (when (fl> sc best-sc)
      (set! best-sc sc)
      (set! best-pt (cons px py))
      (set! best-is-sweep? sweep-cand?)
      (set! best-fog-key fog-key)))

  (define hd-empty? (null? (squad-registry-tags-for reg 'home-defense)))
  (define army-near-home?
    (or hd-empty? (point-in-own-territory? army-ref-x army-ref-y base-pts)))
  (define ally-bldg-pts (reg-own-bldg-pts-no-tumor fp))
  (define th-18t-obj-leash?
    (and (pair? ally-bldg-pts)
         (reg-threatened-th-18t-leash? fp)
         (for/or ([abp (in-list ally-bldg-pts)])
           (for/or ([ee0 (in-list (fp-grid-query-radius enemy-g (car abp) (cdr abp) 18.0))]) ; physics: <=18.0t structure threat check
             (not (hash-ref ENDGAME-NOISE-SYMS (fp-entry-sym ee0) #f))))))
  (define bldg-hunt-sup? (fl>= (fp-ally-army-supply fp) 24.0)) ; pro-data: >=24 supply prioritizes structures/pads over lone workers
  (define sup-used-obj (frame-perception-supply-used fp))
  (define late-maxout-flank? (>= sup-used-obj 180)) ; pro-data: >=180 supply rewards exposed outer 4th/5th enemy bases
  (define ally-combat-val-obj
    (for/fold ([av 0.0] [balance 0]
               #:result (fl+ av (excess-interceptor-value balance)))
              ([i (in-range ally-n)])
      (define ae (vector-ref ally-v i))
      (define asym (fp-entry-sym ae))
      (if (or (fp-entry-bldg? ae) (memq asym '(scv probe drone drone-burrowed mule overlord larva egg)))
          (values av balance)
          (add-force-member av balance (lookup-sim-unit-profile asym)))))
  (define vis-enemy-combat-val-obj
    (for/fold ([ev 0.0] [balance 0]
               #:result (fl+ ev (excess-interceptor-value balance)))
              ([i (in-range enemy-n)])
      (define ee (vector-ref enemy-v i))
      (define esym (fp-entry-sym ee))
      (if (or (hash-ref ENDGAME-NOISE-SYMS esym #f)
              (entry-is-hallucination? ee)
              (memq esym '(scv probe drone drone-burrowed))
              (and (entry-is-real-enemy-bldg? ee)
                   (not (memq esym '(planetary-fortress bunker photon-cannon shield-battery
                                     spine-crawler spore-crawler missile-turret)))))
          (values ev balance)
          (add-force-member ev balance (lookup-sim-unit-profile esym)))))
  (define est-enemy-val-obj
    (flmax vis-enemy-combat-val-obj
           (if owm-ctx (owm-tactical-context-believed-army-val owm-ctx) 0.0)))
  (define overwhelming-army-adv?
    (and (fl> ally-combat-val-obj 0.0)
         (fl>= ally-combat-val-obj (fl* 1.60 (flmax 1.0 est-enemy-val-obj))))) ; governor-param: >=1.6x army advantage crushes fortified chokes
  (define obj-eths (fp-all-enemy-townhall-entries fp))
  (define-values (obj-emain-x obj-emain-y)
    (cond
      [(pair? explicit-cands)
       (values (to-fl (caar explicit-cands) SC2-DEFAULT-ENEMY-BASE-X)
               (to-fl (cdar explicit-cands) SC2-DEFAULT-ENEMY-BASE-Y))]
      [(pair? obj-eths)
       (define best-eth
         (argmax (lambda (eth)
                   (define ex0 (rec-x eth SC2-DEFAULT-ENEMY-BASE-X))
                   (define ey0 (rec-y eth SC2-DEFAULT-ENEMY-BASE-Y))
                   (if (null? base-pts)
                       0.0
                       (apply min (map (lambda (bp) (dist2d ex0 ey0 (car bp) (cdr bp))) base-pts))))
                 obj-eths))
       (values (rec-x best-eth SC2-DEFAULT-ENEMY-BASE-X)
               (rec-y best-eth SC2-DEFAULT-ENEMY-BASE-Y))]
      [(pair? owm-pads)
       (values (to-fl (pad-belief-entry-x (car owm-pads)) SC2-DEFAULT-ENEMY-BASE-X)
               (to-fl (pad-belief-entry-y (car owm-pads)) SC2-DEFAULT-ENEMY-BASE-Y))]
      [else
       (values SC2-DEFAULT-ENEMY-BASE-X SC2-DEFAULT-ENEMY-BASE-Y)]))
  (define base-center-cands
    (dedup-sweep-pts
     (append (for/list ([eth (in-list obj-eths)])
               (cons (rec-x eth SC2-DEFAULT-ENEMY-BASE-X) (rec-y eth SC2-DEFAULT-ENEMY-BASE-Y)))
             confirmed-owm-cands
             explicit-cands
             other-owm-cands
             base-pts)))
  (hash-set! v-ht 'base-center-cands base-center-cands)

  ;; W53-P1-4: Pre-extract visible + non-visible OWM fortifications once into flat flvectors
  ;; so `fortification-equiv-near` runs in O(|forts|) with zero grid/hash allocations per enemy.
  (define-values (fort-x-fv fort-y-fv fort-w-fv fort-n)
    (let ()
      (define fx-rev '())
      (define fy-rev '())
      (define fw-rev '())
      (for ([i (in-range enemy-n)])
        (define ee (vector-ref enemy-v i))
        (define w
          (case (fp-entry-sym ee)
            [(planetary-fortress) 2.2] ; governor-param: Planetary Fortress choke weight
            [(siege-tank-sieged) 1.3]  ; governor-param: Sieged Tank choke weight
            [(lurker-burrowed lurker-mp-burrowed) 1.2]
            [(liberator-ag) 1.0]
            [(bunker) 1.0]
            [(photon-cannon) 0.9]
            [(siege-tank) 0.75]
            [(spine-crawler) 0.75]
            [(shield-battery) 0.65]
            [else 0.0]))
        (when (fl> w 0.0)
          (set! fx-rev (cons (fp-entry-x ee) fx-rev))
          (set! fy-rev (cons (fp-entry-y ee) fy-rev))
          (set! fw-rev (cons w fw-rev))))
      (when (opponent-world-model? owm)
        (for ([rec (in-hash-values (opponent-world-model-known-bldgs owm))])
          (define bsym (tracked-enemy-bldg-canon-type rec))
          (define w
            (case bsym
              [(planetary-fortress) 2.2]
              [(bunker) 1.0]
              [(photon-cannon) 0.9]
              [(spine-crawler) 0.75]
              [(shield-battery) 0.65]
              [else 0.0]))
          (when (fl> w 0.0)
            (define bx (tracked-enemy-bldg-x rec))
            (define by (tracked-enemy-bldg-y rec))
            (unless (fp-grid-ormap-within enemy-g bx by 2.0
                                          (lambda (ve _d2) (eq? (fp-entry-sym ve) bsym)))
              (set! fx-rev (cons bx fx-rev))
              (set! fy-rev (cons by fy-rev))
              (set! fw-rev (cons w fw-rev))))))
      (define n (length fx-rev))
      (define fxs (make-flvector n 0.0))
      (define fys (make-flvector n 0.0))
      (define fws (make-flvector n 0.0))
      (for ([idx (in-range n)] [x (in-list fx-rev)] [y (in-list fy-rev)] [w (in-list fw-rev)])
        (flvector-set! fxs idx x)
        (flvector-set! fys idx y)
        (flvector-set! fws idx w))
      (values fxs fys fws n)))

  (define (fortification-equiv-near px py)
    (for/fold ([feq 0.0]) ([i (in-range fort-n)])
      (define dx (fl- px (flvector-ref fort-x-fv i)))
      (if (fl<= (flabs dx) 15.0) ; physics: 15.0t Siege Tank / PF / Cannon choke radius
          (let ([dy (fl- py (flvector-ref fort-y-fv i))])
            (if (and (fl<= (flabs dy) 15.0)
                     (fl<= (fl+ (fl* dx dx) (fl* dy dy)) 225.0)) ; physics: 15.0^2 = 225.0
                (fl+ feq (flvector-ref fort-w-fv i))
                feq))
          feq)))

  (define ab-n (length ally-bldg-pts))
  (define ab-x-fv (make-flvector ab-n 0.0))
  (define ab-y-fv (make-flvector ab-n 0.0))
  (for ([i (in-range ab-n)] [abp (in-list ally-bldg-pts)])
    (flvector-set! ab-x-fv i (car abp))
    (flvector-set! ab-y-fv i (cdr abp)))
  (define (point-near-ally-bldg? ex ey rad rad2)
    (for/or ([i (in-range ab-n)])
      (define dx (fl- ex (flvector-ref ab-x-fv i)))
      (and (fl<= (flabs dx) rad)
           (let ([dy (fl- ey (flvector-ref ab-y-fv i))])
             (and (fl<= (flabs dy) rad)
                  (fl<= (fl+ (fl* dx dx) (fl* dy dy)) rad2))))))

  (define max-vis-th-fort
    (for/fold ([mf 0.0]) ([eth (in-list obj-eths)])
      (flmax mf (fortification-equiv-near (rec-x eth obj-emain-x) (rec-y eth obj-emain-y)))))

  (define outer-turtle-bypass-active?
    (or late-maxout-flank?
        (and (or sub-crit-turtle-prev? (fl>= max-vis-th-fort 3.2)) ; governor-param: >=3.2 choke fortification
             (fl>= (fp-ally-army-supply fp) 44.0)))) ; pro-data: >=44.0 army supply outer-base turtle bypass
  (define min-outer-flank-d (if sub-crit-turtle-prev? 24.0 34.0)) ; physics: >=24.0t outer bypass vs >=34.0t 4th/5th

  (define (objective-tactical-bias px py outer-owm-cand?)
    (if overwhelming-army-adv?
        0.0
        (let* ([fort (fortification-equiv-near px py)]
               [fort-pen (flmin 1350.0 (fl* 115.0 fort))] ; governor-param: choke fortification penalty
               [d-emain (dist2d px py obj-emain-x obj-emain-y)]
               [outer-4th-5th? (fl>= d-emain min-outer-flank-d)]
               [outer-bonus
                (if (and outer-turtle-bypass-active? outer-4th-5th? (fl< fort 2.2)) ; governor-param: <2.2 lightly defended outer base
                    (fl+ 340.0 ; governor-param: outer 4th/5th base flank reward
                         (flmin 160.0 (fl* 2.5 (fl- d-emain min-outer-flank-d)))
                         (if (and (or outer-owm-cand? sub-crit-turtle-prev?) (fl>= max-vis-th-fort 3.2))
                             820.0 ; governor-param: elevate lightly defended outer base above fortified turtle choke
                             0.0))
                    0.0)])
          (fl- outer-bonus fort-pen))))

  (define active-bsw-vec
    (let ([v0 (hash-ref v-ht 'base-switch-target #f)])
      (if (and (vector? v0) (>= (vector-length v0) 3) (<= frame (vector-ref v0 2)))
          v0
          (begin (hash-remove! v-ht 'base-switch-target) #f))))
  (when active-bsw-vec
    (define bsx (vector-ref active-bsw-vec 0))
    (define bsy (vector-ref active-bsw-vec 1))
    (if (or (ally-clears-pad? bsx bsy) (sweep-pad-cleared? v-ht bsx bsy frame))
        (hash-remove! v-ht 'base-switch-target)
        (consider! bsx bsy (fl- 2650.0 (fl* 0.40 (dist2d army-ref-x army-ref-y bsx bsy))) #f))) ; governor-param: cohesive Pro base-switch priority

  ;; Band (1) & (2): Score all visible weapon-reachable real enemy units and structures continuously
  ;; The objective picker only needs the side of the cutoff. Stop as
  ;; soon as nearby mobile supply, including loaded cargo, crosses it.
  (define (large-mobile-force? px py)
    (define supply 0.0)
    (fp-grid-ormap-within
     enemy-g px py 18.0 ; physics: isolated raider cluster radius
     (lambda (e _d2)
       (define sym (fp-entry-sym e))
       (and (not (or (hash-ref ENDGAME-NOISE-SYMS sym #f)
                     (entry-is-hallucination? e)
                     (entry-is-real-enemy-bldg? e)
                     (entry-is-flying-enemy-bldg? e)))
            (let* ([u (fp-entry-unit e)]
                   [cargo (if (memq sym '(medivac warp-prism warp-prism-phasing overlord-transport))
                              (to-fl (and (hash? u) (hash-ref u 'cargo-space-taken 0)) 0.0)
                              0.0)])
              (set! supply (fl+ supply (fl+ (flmax 0.5 (fp-entry-sup e)) cargo))) ; physics: minimum unit supply
              (fl> supply 10.0)))) ; pro-data: outer pokes up to ten supply stay with home defense
     #:include-bldgs? #f))
  (define has-non-poke-primary-target?
    (or (pair? obj-eths)
        (pair? confirmed-owm-cands)
        (for/or ([j (in-range enemy-n)])
          (define ej (vector-ref enemy-v j))
          (and (not (skip-objective? ej home-scout))
               (or (entry-is-real-enemy-bldg? ej)
                   (entry-is-flying-enemy-bldg? ej)
                   (fl<= (dist2d army-ref-x army-ref-y (fp-entry-x ej) (fp-entry-y ej)) 26.0) ; physics: <=26.0t near main-army
                   (large-mobile-force? (fp-entry-x ej) (fp-entry-y ej))))))) ; pro-data: >10.0-sup enemy force
  (for ([i (in-range enemy-n)])
    (define ee (vector-ref enemy-v i))
    (define sym (fp-entry-sym ee))
    (unless (skip-objective? ee home-scout)
      (define ex (fp-entry-x ee))
      (define ey (fp-entry-y ee))
      (define air-reachable-for-main?
        (or (not (enemy-rec-flying? ee))
            (and ally-has-aa?
                 (if main-is-ground-sq?
                     (and (fl>= main-aa-sup 4.0) ; pro-data: >=4.0 anti-air supply floor for ground squad air chase
                          (terrain-ground-playable? fp gnd-pad-pts ex ey (fp-entry-unit ee)))
                     (fl> main-aa-sup 0.0)))))
      (when air-reachable-for-main?
        (define d-squad (dist2d army-ref-x army-ref-y ex ey))
        (define d-own-base
          (if (null? base-pts)
              999.0
              (for/fold ([md 999.0]) ([bp (in-list base-pts)])
                (flmin md (dist2d ex ey (car bp) (cdr bp))))))
        (define is-bldg? (or (entry-is-real-enemy-bldg? ee) (entry-is-flying-enemy-bldg? ee)))
        (define is-nydus?
          (not (not (memq sym '(nydus-canal nydus-worm)))))
        (define isolated-small-poke-10sup?
          (and (not is-bldg?)
               (not is-nydus?)
               has-non-poke-primary-target?
               (fl>= (fp-ally-army-supply fp) 8.0) ; pro-data: >=8.0 combat supply reserves main-army for main front
               (or (fl> d-squad 22.0) ; physics: >22.0t distant poke from main-army centroid
                   (and main-sq-rec
                        (fl> (dist2d (squad-record-anchor-x main-sq-rec)
                                     (squad-record-anchor-y main-sq-rec)
                                     ex ey)
                             24.0))) ; physics: >24.0t distant poke from main-army anchor
               (pair? base-pts)
               (fl<= d-own-base 56.0) ; physics: <=56.0t own-half / outer-expansion raider poke
               (not (large-mobile-force? ex ey)))) ; pro-data: <=10.0-sup outer poke handled by home-defense
        (unless (or isolated-small-poke-10sup?
                    (and proportional-home-peel? (pair? base-pts) (fl<= d-own-base 26.0))) ; physics: own-base drop/runby handled by 'home-defense
        (define threatens-own-terr?
          (and (pair? base-pts)
               army-near-home?
               (not proportional-home-peel?)
               (if th-18t-obj-leash?
                   (point-near-ally-bldg? ex ey 18.0 324.0) ; physics: <=18.0t owned structure combat leash
                   (or (fl<= d-own-base 28.0) ; physics: <=28.0t owned-base threat perimeter
                       (point-near-ally-bldg? ex ey 16.0 256.0))))) ; physics: 16.0t owned structure threat perimeter
        (define is-worker? (not (not (memq sym '(scv probe drone drone-burrowed)))))
        (define is-th?
          (not (not (memq sym '(nexus command-center command-center-flying
                                orbital-command orbital-command-flying planetary-fortress
                                hatchery lair hive)))))
        (define in-prog-th?
          (and is-th?
               (fl< (to-fl (hash-ref (fp-entry-unit ee) 'build-progress 1.0) 1.0) 1.0))) ; physics: <1.0 unfinished expansion
        (define cliff-raider?
          (not (not (memq sym '(reaper adept banshee oracle dark-templar mutalisk hellion)))))
        (define tac-bias
          (if (or is-th? is-bldg?)
              (objective-tactical-bias ex ey #f)
              (if overwhelming-army-adv?
                  0.0
                  (fl- 0.0 (flmin 900.0 (fl* 90.0 (fortification-equiv-near ex ey)))))))
        (cond
          [(and threatens-own-terr? army-near-home?)
           (define sc
             (fl+ 4000.0 ; governor-param: Band 1 own-territory defense priority
                  (cond [is-nydus? 300.0] [cliff-raider? 150.0] [is-worker? -120.0] [else 40.0]) ; governor-param: Nydus Worm top emergency priority
                  (fl- 0.0 d-own-base)))
           (consider! ex ey sc #f)]
          [is-nydus?
           (consider! ex ey (fl- 2420.0 d-squad) #f)] ; governor-param: Band 2 emerging Nydus Worm priority
          [in-prog-th?
           (define fog-b? (entry-is-fog-snapshot? ee))
           (define spen
             (fl+ (if (and fog-b? (fog-bldg-stall-deprioritized? v-ht ex ey frame)) -2450.0 0.0) ; governor-param: stalled fog penalty
                  (if (live-obj-stall-deprioritized? v-ht ex ey frame) -2600.0 0.0))) ; governor-param: 672f live stall rotation penalty
           (consider! ex ey (fl+ (fl+ (fl- 2380.0 d-squad) tac-bias) spen) #f (and fog-b? (fog-bldg-stall-key ex ey)))] ; governor-param: Band 2a unfinished TH
          [is-th?
           (define fog-b? (entry-is-fog-snapshot? ee))
           (define spen
             (if winning-sweep-active?
                 0.0
                 (fl+ (if (and fog-b? (fog-bldg-stall-deprioritized? v-ht ex ey frame)) -2350.0 0.0) ; governor-param: stalled fog penalty
                      (if (live-obj-stall-deprioritized? v-ht ex ey frame) -2600.0 0.0)))) ; governor-param: 672f live stall rotation penalty
           (consider! ex ey (fl+ (fl+ (fl- 2260.0 d-squad) (if winning-sweep-active? 0.0 tac-bias)) spen)
                      #f (and fog-b? (fog-bldg-stall-key ex ey)))] ; governor-param: Band 2b visible TH
          [(or is-bldg? (not is-worker?))
           (define is-gas? (hash-ref GAS-GEYSER-BLDG-SYMS sym #f))
           (define is-prod? (not (not (hash-ref CORE-TECH-OR-PROD-BLDG-SYMS sym #f))))
           (define fog-b? (and is-bldg? (entry-is-fog-snapshot? ee)))
           (define b2c-base
             (cond
               [(not is-bldg?) 2120.0] ; governor-param: Band 2c live visible enemy combat unit
               [is-gas? 2085.0] ; governor-param: Band 2c gas geysers strictly below TownHall & core tech/prod
               [is-prod? 2155.0] ; governor-param: core tech/prod ahead of generic structures
               [else 2120.0])) ; governor-param: Band 2c standard enemy structure
           (define spen
             (if (and winning-sweep-active? is-prod?)
                 0.0
                 (fl+ (if (and fog-b? (fog-bldg-stall-deprioritized? v-ht ex ey frame)) -2250.0 0.0) ; governor-param: 672f fog stall deprioritization
                      (if (live-obj-stall-deprioritized? v-ht ex ey frame) -2500.0 0.0)))) ; governor-param: 672f live ramp/turtle rotation
           (define tgt-pt (if is-gas? (snap-geyser-objective-inward ex ey base-center-cands enemy-g) (cons ex ey)))
           (consider! (car tgt-pt) (cdr tgt-pt)
                      (fl+ (fl+ (fl- b2c-base d-squad) (if (and winning-sweep-active? is-prod?) 0.0 tac-bias)) spen)
                      #f (and fog-b? (fog-bldg-stall-key ex ey)))]
          [else
           (consider! ex ey
                      (if bldg-hunt-sup?
                          (fl- 35.0 (fl* 0.30 d-squad)) ; governor-param: lone worker below unvisited sweep pads
                          (fl- 1950.0 d-squad))
                      #f)])))))

  ;; Softest enemy base hint bonus inside Band 2 when enemy TownHalls are visible
  (define soft-hint (frame-perception-softest-enemy-base-hint fp))
  (when (and (pair? soft-hint) (real? (car soft-hint)) (real? (cdr soft-hint))
             (pair? (frame-perception-enemy-ths fp)))
    (define sx (to-fl (car soft-hint) SC2-DEFAULT-ENEMY-BASE-X))
    (define sy (to-fl (cdr soft-hint) SC2-DEFAULT-ENEMY-BASE-Y))
    (unless (or (fog-bldg-stall-deprioritized? v-ht sx sy frame)
                (live-obj-stall-deprioritized? v-ht sx sy frame))
      (consider! sx sy
                 (fl+ (fl- 2320.0 (fl* 0.80 (dist2d army-ref-x army-ref-y sx sy)))
                      (objective-tactical-bias sx sy #f))
                 #f))) ; governor-param: Band 2 softest base hint

  ;; Band (3): Known uncleared OWM enemy bases, known OWM structures, & uncleared explicit start objective
  (define (pad-uncleared? px py)
    (and (not (near-own-base? px py))
         (not (sweep-pad-cleared? v-ht px py frame))
         (not (ally-clears-pad? px py))))

  (for ([pt (in-list confirmed-owm-cands)])
    (when (pad-uncleared? (car pt) (cdr pt))
      (define d (dist2d army-ref-x army-ref-y (car pt) (cdr pt)))
      (define bias (objective-tactical-bias (car pt) (cdr pt) #t))
      (define lspen (if (live-obj-stall-deprioritized? v-ht (car pt) (cdr pt) frame) -1400.0 0.0)) ; governor-param: 672f stall rotation
      (consider! (car pt) (cdr pt) (fl+ (fl+ (fl- 1120.0 (fl* 0.50 d)) bias) lspen) #f))) ; governor-param: Band 3a confirmed OWM enemy base
  (for ([pt (in-list explicit-cands)])
    (when (pad-uncleared? (car pt) (cdr pt))
      (define d (dist2d army-ref-x army-ref-y (car pt) (cdr pt)))
      (define bias (objective-tactical-bias (car pt) (cdr pt) #f))
      (define lspen (if (live-obj-stall-deprioritized? v-ht (car pt) (cdr pt) frame) -1400.0 0.0)) ; governor-param: 672f stall rotation
      (consider! (car pt) (cdr pt) (fl+ (fl+ (fl- 1090.0 (fl* 0.50 d)) bias) lspen) #f))) ; governor-param: Band 3b uncleared enemy main objective
  (for ([brec (in-list owm-known-bldg-recs)])
    (define bx (vector-ref brec 0))
    (define by (vector-ref brec 1))
    (define bsym (vector-ref brec 2))
    (when (pad-uncleared? bx by)
      (define is-gas? (hash-ref GAS-GEYSER-BLDG-SYMS bsym #f))
      (define owm-fog?
        (not (fp-grid-ormap-within enemy-g bx by 2.5 ; physics: 2.5t live-visible building footprint match
                                   (lambda (ve _d2)
                                     (and (entry-is-real-enemy-bldg? ve) (not (entry-is-fog-snapshot? ve)))))))
      (define b3c-base
        (cond
          [(memq bsym '(hatchery lair hive command-center command-center-flying
                        orbital-command orbital-command-flying planetary-fortress nexus)) 1135.0] ; governor-param: Band 3c OWM TownHall
          [is-gas? 940.0] ; governor-param: Band 3c OWM gas geyser strictly below TownHall/tech/pads
          [(hash-ref CORE-TECH-OR-PROD-BLDG-SYMS bsym #f) 1085.0] ; governor-param: Band 3c OWM core tech/prod
          [else 1060.0])) ; governor-param: Band 3c standard OWM structure
      (define spen
        (fl+ (if (and owm-fog? (fog-bldg-stall-deprioritized? v-ht bx by frame)) -1200.0 0.0) ; governor-param: 672f fog stall deprioritization
             (if (live-obj-stall-deprioritized? v-ht bx by frame) -1400.0 0.0))) ; governor-param: 672f live stall rotation
      (define tgt-pt (if is-gas? (snap-geyser-objective-inward bx by base-center-cands enemy-g) (cons bx by)))
      (define d (dist2d army-ref-x army-ref-y bx by))
      (define bias (objective-tactical-bias bx by #f))
      (consider! (car tgt-pt) (cdr tgt-pt) (fl+ (fl+ (fl- b3c-base (fl* 0.50 d)) bias) spen)
                 #f (and owm-fog? (fog-bldg-stall-key bx by)))))

  ;; Band (4): All map expansion pads + 9-point interior grid scored by (staleness_sec - 0.30 * dist_from_squad)
  (for ([pt (in-list all-pad-cands)])
    (define px (car pt))
    (define py (cdr pt))
    (when (and (not (near-own-base? px py))
               (not (ally-clears-pad? px py)))
      (define bk (pad-bucket-key px py))
      (define lv (or (hash-ref v-ht bk #f) (hash-ref pad-owm-age-ht bk -9999)))
      (define staleness-sec
        (if (< lv 0)
            180.0 ; physics: never-visited pad ceiling age (180s)
            (clamp-fl (fl/ (exact->inexact (max 0 (- frame lv))) SC2-FASTER-FPS) 0.0 180.0)))
      (define sticky-bonus
        (if (and (pair? prev-target)
                 (not (hash-has-key? v-ht bk))
                 (fl<= (dist2d px py (car prev-target) (cdr prev-target)) 4.0)) ; physics: 4.0t active sweep lock
            15.0 ; governor-param: anti-jitter hysteresis on active sweep waypoint
            0.0))
      (define d (dist2d army-ref-x army-ref-y px py))
      (define sc (fl- (fl+ staleness-sec sticky-bonus) (fl* 0.30 d))) ; physics: staleness_sec - 0.30 * dist_from_squad
      (consider! px py sc #t)))

  ;; W49-OPEN-3: Deterministic guaranteed-progress winning-endgame sweep (#5186446)
  ;; Cycles through unvisited expansion pads -> 4 playable map corners -> unvisited fog sectors,
  ;; Only sight can clear a base. A dwell timeout skips it for this pass.
  (define winning-sweep-chosen
    (cond
      [(or (not winning-sweep-active?) (> cur-vis-ecnt 0))
       (hash-remove! v-ht 'winning-sweep-cur-pt)
       (hash-remove! v-ht 'winning-sweep-cur-since)
       #f]
      [else
       (define wsv-ht (hash-ref! v-ht 'winning-sweep-visited-ht (lambda () (make-hash))))
       (define (wsv-visited? pt)
         (hash-has-key? wsv-ht (pad-bucket-key (car pt) (cdr pt))))
       (define (pt-within-8t-of-list? pt lst)
         (for/or ([q (in-list lst)])
           (fl<= (dist2d (car pt) (cdr pt) (car q) (cdr q)) 8.0))) ; physics: 8.0t stage dedup radius
       (define stage0-known-th-prod
         (if (>= frame 26880) ; pro-data: >=20:00 (26880f) late-game closeout prioritizes known enemy TH/prod before empty pads (#5188634)
             (filter (lambda (pt)
                       (and (not (near-own-base? (car pt) (cdr pt)))
                            (not (sweep-pad-cleared? v-ht (car pt) (cdr pt) frame))))
                     (dedup-sweep-pts
                      (append
                       confirmed-owm-cands
                       (for/list ([brec (in-list owm-known-bldg-recs)]
                                  #:when (>= (owm-bldg-prio (vector-ref brec 2)) 2)) ; pro-data: prioritize known enemy TownHalls (3) & prod/tech (2)
                         (cons (vector-ref brec 0) (vector-ref brec 1))))))
             '()))
       (define stage1-pads
         (filter (lambda (pt)
                   (and (not (near-own-base? (car pt) (cdr pt)))
                        (not (pt-within-8t-of-list? pt stage0-known-th-prod))))
                 (dedup-sweep-pts
                  (append confirmed-owm-cands owm-known-bldg-cands other-owm-cands explicit-cands))))
       (define stage01 (append stage0-known-th-prod stage1-pads))
       (define raw-4-corners
         (list (cons (fl+ play-x0 8.0) (fl+ play-y0 8.0)) ; physics: 8.0t inset SW playable corner
               (cons (fl- play-x1 8.0) (fl+ play-y0 8.0)) ; physics: 8.0t inset SE playable corner
               (cons (fl+ play-x0 8.0) (fl- play-y1 8.0)) ; physics: 8.0t inset NW playable corner
               (cons (fl- play-x1 8.0) (fl- play-y1 8.0)))) ; physics: 8.0t inset NE playable corner
       (define stage2-corners
         (filter (lambda (pt)
                   (and (not (near-own-base? (car pt) (cdr pt)))
                        (not (pt-within-8t-of-list? pt stage01))))
                 raw-4-corners))
       (define stage12 (append stage01 stage2-corners))
       (define stage3-sectors
         (filter (lambda (pt)
                   (and (not (near-own-base? (car pt) (cdr pt)))
                        (not (pt-within-8t-of-list? pt stage12))))
                 fallback-grid-cands))
       (define all-ws-pts (append stage0-known-th-prod stage1-pads stage2-corners stage3-sectors))
       (for ([pt (in-list all-ws-pts)])
         (when (sweep-pad-cleared? v-ht (car pt) (cdr pt) frame)
           (hash-set! wsv-ht (pad-bucket-key (car pt) (cdr pt)) frame)))
       (define cur-wpt (hash-ref v-ht 'winning-sweep-cur-pt #f))
       (define cur-since (hash-ref v-ht 'winning-sweep-cur-since frame))
       (define cur-expired?
         (and (pair? cur-wpt)
              (or (wsv-visited? cur-wpt)
                  (ally-clears-pad? (car cur-wpt) (cdr cur-wpt))
                  (>= (- frame cur-since) WINNING-SWEEP-DWELL-FRAMES))))
       (when (and (pair? cur-wpt) cur-expired?)
         (define bk (pad-bucket-key (car cur-wpt) (cdr cur-wpt)))
         (hash-set! wsv-ht bk frame)
         (hash-remove! v-ht 'winning-sweep-cur-pt)
         (set! cur-wpt #f))
       (define (pick-next-stage-pt)
         (define u0 (filter (lambda (p) (not (wsv-visited? p))) stage0-known-th-prod))
         (define u1 (filter (lambda (p) (not (wsv-visited? p))) stage1-pads))
         (define u2 (filter (lambda (p) (not (wsv-visited? p))) stage2-corners))
         (define u3 (filter (lambda (p) (not (wsv-visited? p))) stage3-sectors))
         (define pool (cond [(pair? u0) u0] [(pair? u1) u1] [(pair? u2) u2] [(pair? u3) u3] [else '()]))
         (and (pair? pool)
              (argmin (lambda (p) (dist2d army-ref-x army-ref-y (car p) (cdr p))) pool)))
       (define picked
         (cond
           [(and (pair? cur-wpt) (not (wsv-visited? cur-wpt))) cur-wpt]
           [else
            (define nxt (pick-next-stage-pt))
            (cond
              [nxt nxt]
              [(pair? all-ws-pts)
               ;; Full map pass complete -> reset visited table and start fresh sweep pass away from current army
               (hash-clear! wsv-ht)
               (define far-pts
                 (filter (lambda (p) (fl> (dist2d army-ref-x army-ref-y (car p) (cdr p)) WINNING-SWEEP-ARRIVAL-RADIUS))
                         all-ws-pts))
               (define pool (if (pair? far-pts) far-pts all-ws-pts))
               (argmin (lambda (p) (dist2d army-ref-x army-ref-y (car p) (cdr p))) pool)]
              [else #f])]))
       (when (and (pair? picked)
                  (or (not (pair? cur-wpt))
                      (fl> (dist2d (car picked) (cdr picked) (car cur-wpt) (cdr cur-wpt)) 4.0))) ; physics: 4.0t new waypoint stamp
         (hash-set! v-ht 'winning-sweep-cur-pt picked)
         (hash-set! v-ht 'winning-sweep-cur-since frame)
         (hash-set! v-ht 'winning-sweep-epoch (+ 1 (hash-ref v-ht 'winning-sweep-epoch 0))))
       picked]))

  (define chosen
    (or winning-sweep-chosen
        best-pt
        (if (pair? explicit-cands)
            (car explicit-cands)
            (cons SC2-DEFAULT-ENEMY-BASE-X SC2-DEFAULT-ENEMY-BASE-Y))))

  (define eff-best-is-sweep? (or (not (not winning-sweep-chosen)) best-is-sweep?))
  (unless (hash-ref v-ht 'near-e-fog-lock? #f)
    (if (and best-fog-key (not winning-sweep-chosen))
        (begin
          (hash-set! v-ht 'active-fog-bldg-pt chosen)
          (unless (equal? best-fog-key (hash-ref v-ht 'active-fog-bldg-key #f))
            (hash-set! v-ht 'active-fog-bldg-key best-fog-key)
            (hash-set! v-ht 'active-fog-bldg-since frame)
            (hash-set! v-ht 'active-fog-bldg-vg (fog-vanguard-xy (car chosen) (cdr chosen)))))
        (for ([k (in-list '(active-fog-bldg-key active-fog-bldg-pt active-fog-bldg-since active-fog-bldg-vg))])
          (hash-remove! v-ht k))))
  (if (not eff-best-is-sweep?)
      (let ([prev-lp0 (hash-ref v-ht 'active-live-stall-pt #f)])
        (hash-set! v-ht 'active-live-stall-pt chosen)
        (when (or (not (pair? prev-lp0))
                  (fl> (dist2d (car chosen) (cdr chosen) (car prev-lp0) (cdr prev-lp0)) 12.0)) ; physics: >12.0t new objective resets stall timer
          (hash-set! v-ht 'active-live-stall-since frame)
          (hash-set! v-ht 'active-live-stall-vg (fog-vanguard-xy (car chosen) (cdr chosen)))))
      (for ([k (in-list '(active-live-stall-pt active-live-stall-since active-live-stall-vg))])
        (hash-remove! v-ht k)))
  (hash-set! v-ht 'active-sweep-is-air-corner? #f)
  (when (and eff-best-is-sweep?
             (or (not (pair? prev-target))
                 (fl> (dist2d (car chosen) (cdr chosen) (car prev-target) (cdr prev-target)) 4.0))) ; physics: 4.0t new waypoint reset
    (hash-set! v-ht 'active-sweep-pt chosen)
    (hash-set! v-ht 'active-sweep-since frame))
  chosen)

(define (reg-own-bldg-pts-no-tumor fp)
  (if (not (frame-perception? fp))
      '()
      (let* ([ag (frame-perception-ally-all-grid fp)]
             [av (spatial-grid-entries ag)])
        (for/fold ([acc '()]) ([i (in-range (spatial-grid-count ag))])
          (define ae (vector-ref av i))
          (if (and (fp-entry-bldg? ae)
                   (not (memq (fp-entry-sym ae) '(creep-tumor creep-tumor-burrowed creep-tumor-queen))))
              (cons (cons (fp-entry-x ae) (fp-entry-y ae)) acc)
              acc)))))

(define (reg-threatened-th-18t-leash? fp)
  (and (frame-perception? fp)
       (let ([ally-ths (frame-perception-ally-ths fp)]
             [eg (frame-perception-enemy-all-grid fp)])
         (and (pair? ally-ths)
              (or (<= (length ally-ths) 1) ; physics: <=1 surviving allied TownHall enforces <=18.0t base leash
                  (for/or ([th (in-list ally-ths)])
                    (define bh (if (fp-entry? th) (fp-entry-unit th) th))
                    (and (hash? bh)
                         (let ([tx0 (rec-x bh 0.0)] [ty0 (rec-y bh 0.0)])
                           (>= (for/sum ([ee (in-list (fp-grid-query-radius eg tx0 ty0 12.0))]) ; physics: <=12.0t TownHall breach
                                 (if (and (not (fp-entry-bldg? ee))
                                          (not (hash-ref ENDGAME-NOISE-SYMS (fp-entry-sym ee) #f)))
                                     1 0))
                               3))))))))) ; pro-data: >=3 enemy units within 12.0t of an allied TownHall

(define (reg-queen-spore-home-pt fp own-bldg-pts home-xy ref-x ref-y)
  (and (frame-perception? fp)
       (not (for/or ([du (in-list (frame-perception-ally-detectors fp))])
              (define uh (if (fp-entry? du) (fp-entry-unit du) du))
              (and (hash? uh)
                   (memq (rec-sym uh) '(overseer overseer-siege-mode observer observer-siege-mode raven)))))
       (let* ([ag (frame-perception-ally-all-grid fp)]
              [av (spatial-grid-entries ag)]
              [spore-pts
               (for/fold ([acc '()]) ([i (in-range (spatial-grid-count ag))])
                 (define ae (vector-ref av i))
                 (define bh (fp-entry-unit ae))
                 (if (and (eq? (fp-entry-sym ae) 'spore-crawler)
                          (or (not (hash? bh))
                              (fl>= (to-fl (hash-ref bh 'build-progress 1.0) 1.0) 0.999))) ; physics: >=99.9% active SporeCrawler
                     (cons (cons (fp-entry-x ae) (fp-entry-y ae)) acc)
                     acc))]
              [eg (frame-perception-enemy-all-grid fp)]
              [ev (spatial-grid-entries eg)]
              [ref-pts (if (pair? own-bldg-pts) own-bldg-pts (list home-xy))]
              [cloak-air-xy
               (and (pair? spore-pts)
                    (for/or ([i (in-range (spatial-grid-count eg))])
                      (define ee (vector-ref ev i))
                      (define es (fp-entry-sym ee))
                      (define uh (fp-entry-unit ee))
                      (define cs (and (hash? uh) (hash-ref uh 'cloak 0)))
                      (and (memq es '(banshee oracle wraith mothership))
                           (or (eqv? cs 1)
                               (eq? (and (hash? uh) (hash-ref uh 'cloaked #f)) #t)
                               (and (memq es '(banshee wraith mothership)) (eqv? cs 2)))
                           (for/or ([p (in-list ref-pts)])
                             (fl<= (dist2d (fp-entry-x ee) (fp-entry-y ee) (car p) (cdr p)) 36.0)) ; physics: <=36.0t home air harass
                           (cons (fp-entry-x ee) (fp-entry-y ee)))))])
         (and cloak-air-xy
              (let* ([nsp (argmin (lambda (p) (dist2d ref-x ref-y (car p) (cdr p))) spore-pts)]
                     [spx (car nsp)] [spy (cdr nsp)]
                     [dx (fl- (car cloak-air-xy) spx)] [dy (fl- (cdr cloak-air-xy) spy)]
                     [d (flmax 1.0 (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))])
                (cons (fl+ spx (fl* (flmin d 7.5) (fl/ dx d))) ; physics: 7.5t (<=9.5t) Spore detection pocket
                      (fl+ spy (fl* (flmin d 7.5) (fl/ dy d)))))))))

(define (verify-squad-partition-disjoint! reg squad-views)
  (define seen (make-hasheqv))
  (for ([sv (in-list squad-views)])
    (define sid (squad-view-id sv))
    (for ([t (in-list (squad-view-unit-tags sv))])
      (when (hash-has-key? seen t)
        (error 'verify-squad-partition-disjoint!
               "unit tag ~a appears in both ~a and ~a"
               t (hash-ref seen t) sid))
      (define reg-sid (squad-registry-owner-of reg t))
      (unless (eq? reg-sid sid)
        (error 'verify-squad-partition-disjoint!
               "unit tag ~a owned by ~a in registry but listed in ~a"
               t reg-sid sid))
      (hash-set! seen t sid)))
  #t)

;; -----------------------------------------------------------------------------
;; 6. Main Per-Step Squad Registry Reconciliation & State Transition
;; -----------------------------------------------------------------------------

(define (spike-nominal-duration-sec sym)
  (case sym
    [(stimpack charge blink blink-tech extended-thermal-lance) 100.0] ; physics: 2240f / 22.4fps LotV duration
    [(combat-shield combat-shields psi-storm)                  78.6]  ; physics: 1760f / 22.4fps LotV duration
    [(colossus)                                                53.6]  ; physics: 1200f / 22.4fps LotV duration
    [(siege-tank)                                              32.1]  ; physics: 720f / 22.4fps LotV duration
    [(lurker lurker-egg)                                       18.0]  ; physics: 403f / 22.4fps LotV duration
    [else
     (if (and (symbol? sym) (regexp-match? #rx"-2$" (symbol->string sym)))
         135.7 ; physics: 3040f / 22.4fps LotV +2 upgrade duration
         114.3)])) ; physics: 2560f / 22.4fps LotV +1 upgrade duration

;; Detects an impactful in-progress upgrade (`Stimpack`, `Combat Shield`, `Charge`, `Blink`,
;; `Extended Thermal Lance`, `Psi Storm`, `+1/+2`) or 1st splash unit (`Colossus`, `Siege Tank`,
;; `Lurker` when `0` completed currently exist) with `0.0 < tau_spike <= 18.0s` (`>= 75%` complete).
;; Returns minimum remaining `tau_spike` (`Flonum`) or `#f`.
(define (detect-imminent-power-spike-eta fp ally-upgrades
                                         #:in-progress-etas-sec [in-progress-etas-sec #f])
  (define ag (frame-perception-ally-all-grid fp))
  (define av (spatial-grid-entries ag))
  (define n-ag (spatial-grid-count ag))
  (define-values (live-colossus live-tank live-lurker)
    (for/fold ([nc 0] [nt 0] [nl 0]) ([i (in-range n-ag)])
      (define ae (vector-ref av i))
      (case (fp-entry-sym ae)
        [(colossus)
         (define uh (fp-entry-unit ae))
         (if (and (hash? uh) (fl< (to-fl (hash-ref uh 'build-progress 1.0) 1.0) 0.999))
             (values nc nt nl)
             (values (+ nc 1) nt nl))]
        [(siege-tank siege-tank-sieged)
         (define uh (fp-entry-unit ae))
         (if (and (hash? uh) (fl< (to-fl (hash-ref uh 'build-progress 1.0) 1.0) 0.999))
             (values nc nt nl)
             (values nc (+ nt 1) nl))]
        [(lurker lurker-mp lurker-burrowed lurker-mp-burrowed)
         (define uh (fp-entry-unit ae))
         (if (and (hash? uh) (fl< (to-fl (hash-ref uh 'build-progress 1.0) 1.0) 0.999))
             (values nc nt nl)
             (values nc nt (+ nl 1)))]
        [else (values nc nt nl)])))
  (define (eligible-first-splash? sym)
    (or (and (eq? sym 'colossus) (zero? live-colossus))
        (and (eq? sym 'siege-tank) (zero? live-tank))
        (and (memq sym '(lurker lurker-egg)) (zero? live-lurker))))
  (define (eligible-spike-sym? sym)
    (and (symbol? sym)
         (or (and (hash-ref PRE-SPIKE-HOLD-UPGRADE-SYMS sym #f)
                  (not (memq sym ally-upgrades))
                  (not (and (eq? sym 'combat-shield) (memq 'combat-shields ally-upgrades)))
                  (not (and (eq? sym 'combat-shields) (memq 'combat-shield ally-upgrades)))
                  (not (and (eq? sym 'blink) (memq 'blink-tech ally-upgrades)))
                  (not (and (eq? sym 'blink-tech) (memq 'blink ally-upgrades))))
             (eligible-first-splash? sym))))

  (define best-eta #f)
  (define (record-eta! sym eta-raw prog-opt)
    (when (real? eta-raw)
      (define ev (to-fl eta-raw 999.0))
      (when (and (fl> ev 0.0) (fl<= ev PRE-SPIKE-HOLD-MAX-ETA-SEC))
        (define dur (spike-nominal-duration-sec sym))
        (define prog
          (if (real? prog-opt)
              (to-fl prog-opt 0.0)
              (fl- 1.0 (fl/ ev (flmax 1.0 dur)))))
        (when (fl>= prog (fl- PRE-SPIKE-HOLD-MIN-PROGRESS 1e-6))
          (when (or (not best-eta) (fl< ev best-eta))
            (set! best-eta ev))))))

  (when (hash? in-progress-etas-sec)
    (for ([(sym eta-v) (in-hash in-progress-etas-sec)])
      (when (eligible-spike-sym? sym)
        (record-eta! sym eta-v #f))))

  (for ([i (in-range n-ag)])
    (define ae (vector-ref av i))
    (define asym (fp-entry-sym ae))
    (unless (memq asym '(creep-tumor creep-tumor-burrowed creep-tumor-queen drone scv probe larva overlord
                         supply-depot supply-depot-lowered pylon))
      (define uh (fp-entry-unit ae))
      (when (hash? uh)
        (when (eligible-first-splash? asym)
          (define bp (to-fl (hash-ref uh 'build-progress 1.0) 1.0))
          (when (and (fl>= bp PRE-SPIKE-HOLD-MIN-PROGRESS)
                     (fl< bp 0.999)) ; physics: >=75% and <100% under-construction 1st splash unit
            (define dur (spike-nominal-duration-sec asym))
            (record-eta! asym (fl* (fl- 1.0 bp) dur) bp)))
        (define ords (hash-ref uh 'orders '()))
        (when (and (list? ords) (pair? ords))
          (for ([ord (in-list ords)] #:when (hash? ord))
            (define osym
              (or (hash-ref ord 'ability-sym #f)
                  (hash-ref ord 'sym #f)
                  (hash-ref ord 'upgrade #f)
                  (hash-ref ord 'unit #f)
                  (case asym
                    [(barracks-techlab barracks-tech-lab)
                     (if (not (memq 'stimpack ally-upgrades)) 'stimpack 'combat-shield)]
                    [(twilight-council)
                     (if (not (memq 'charge ally-upgrades)) 'charge 'blink)]
                    [(robotics-bay robotics-support-bay) 'extended-thermal-lance]
                    [(templar-archive templar-archives)  'psi-storm]
                    [(engineering-bay)                   'terran-infantry-weapons-1]
                    [(forge)                             'protoss-ground-weapons-1]
                    [(evolution-chamber)                 'zerg-missile-weapons-1]
                    [else #f])))
            (when (eligible-spike-sym? osym)
              (define p0 (or (hash-ref ord 'progress #f) (hash-ref uh 'order-progress #f)))
              (define e0 (hash-ref ord 'eta-sec #f))
              (cond
                [(real? e0)
                 (record-eta! osym e0 (if (real? p0) p0 #f))]
                [(and (real? p0)
                      (fl>= (to-fl p0 0.0) PRE-SPIKE-HOLD-MIN-PROGRESS)
                      (fl< (to-fl p0 0.0) 1.0))
                 (define pf (to-fl p0 0.0))
                 (define dur (spike-nominal-duration-sec osym))
                 (record-eta! osym (fl* (fl- 1.0 pf) dur) pf)])))))))
  best-eta)

(struct home-breach-cluster
  (base-xy
   cx
   cy
   enemies
   threat-val
   air-threat-val
   flying-only?
   dual-target-val
   in-mineral-line?
   exposed-workers
   worker-prio)
  #:transparent)

;; A pause between waves at the last mining base is a poor time to send
;; the last few defenders across the map. Only close ground groups refresh
;; the timer. Scouts and air units still use the normal clear delay.
(struct ground-pressure (base first last) #:transparent)
(define (near-guard-base? base entry)
  (and base (not (fp-entry-air? entry))
       (fl<= (dist2d (fp-entry-x entry) (fp-entry-y entry) (car base) (cdr base))
             20.0))) ; physics: same radius as the home breach cluster

(define (update-ground-pressure! memory frame base count [key 'ground-pressure])
  (define prev (hash-ref memory key #f))
  (define recent
    (and base prev (equal? base (ground-pressure-base prev))
         (<= 0 (- frame (ground-pressure-last prev)) WAVE-CLEAR-LIMIT)
         prev))
  (define next
    (if (and base (>= count 4)) ; governor-param: four ground attackers at the base
        (ground-pressure base (if recent (ground-pressure-first recent) frame) frame)
        recent))
  (unless (eq? prev next)
    (if next (hash-set! memory key next) (hash-remove! memory key)))
  (and next (>= (- (ground-pressure-last next) (ground-pressure-first next)) WAVE-CONTACT-SPAN)))

(define (home-enemy-threat-val he)
  (define es (rec-sym he))
  (define uh (rec-hash he))
  (if (memq es '(scv probe drone drone-burrowed))
      50.0 ; physics: 50.0 worker rush unit value
      (let* ([base-v (flmax 25.0 (sim-unit-profile-value (lookup-sim-unit-profile es)))] ; physics: 25.0 min threat value
             [cargo-slots
              (if (memq es '(medivac warp-prism warp-prism-phasing overlord-transport))
                  (to-fl (and (hash? uh) (hash-ref uh 'cargo-space-taken 0)) 0.0)
                  0.0)]
             [cargo-v (fl* 50.0 cargo-slots)]) ; physics: ~50 res/cargo slot loaded drop threat
        (fl+ base-v cargo-v))))

;; An area spell can reach a whole line even if the caster's weapon
;; only fires at one unit. Derive this set once from the spell catalog.
(define area-damage-casters
  (for/seteq ([spec (in-hash-values SC2-SPELL-SPEC-TABLE)]
              #:when (and (positive? (sc2-spell-spec-effect-radius spec))
                          (positive? (sc2-spell-spec-base-damage spec))))
    (sc2-spell-spec-caster-sym spec)))

(define (cluster-home-base-breaches enemies base-anchors ally-workers home-xy)
  (if (null? enemies)
      '()
      (let* ([anchors (if (pair? base-anchors) base-anchors (list home-xy))]
             [base-buckets (make-hasheqv)]
             [outer-buckets '()])
        (for ([he (in-list enemies)])
          (define ex (rec-x he (car home-xy)))
          (define ey (rec-y he (cdr home-xy)))
          (define-values (best-idx best-d)
            (for/fold ([bi -1] [bd 9999.0]) ([bp (in-list anchors)] [idx (in-naturals)])
              (define d (dist2d ex ey (car bp) (cdr bp)))
              (if (fl< d bd) (values idx d) (values bi bd))))
          (cond
            [(and (>= best-idx 0) (fl<= best-d 20.0)) ; physics: <=20.0t per-base spatial breach clustering radius
             (hash-set! base-buckets best-idx (cons he (hash-ref base-buckets best-idx '())))]
            [else
             (define matched
               (for/or ([ob (in-list outer-buckets)])
                 (and (fl<= (dist2d ex ey (vector-ref ob 0) (vector-ref ob 1)) 20.0) ; physics: <=20.0t outer breach cluster radius
                      ob)))
             (if matched
                 (let* ([n0 (vector-ref matched 2)]
                        [n1 (+ n0 1)]
                        [nf0 (exact->inexact n0)]
                        [nf1 (exact->inexact n1)])
                   (vector-set! matched 0 (fl/ (fl+ (fl* (vector-ref matched 0) nf0) ex) nf1))
                   (vector-set! matched 1 (fl/ (fl+ (fl* (vector-ref matched 1) nf0) ey) nf1))
                   (vector-set! matched 2 n1)
                   (vector-set! matched 3 (cons he (vector-ref matched 3))))
                 (set! outer-buckets (cons (vector ex ey 1 (list he)) outer-buckets)))]))
        (define (build-cluster bxy es)
          (define n (exact->inexact (max 1 (length es))))
          (define-values (sx sy tv av dual-val all-fly? min-db has-drop? splash?)
            (for/fold ([x0 0.0] [y0 0.0] [t0 0.0] [a0 0.0] [dual 0.0] [af? #t] [md 9999.0] [hd? #f] [aoe? #f])
                      ([he (in-list es)])
              (define ex (rec-x he (car home-xy)))
              (define ey (rec-y he (cdr home-xy)))
              (define ev (home-enemy-threat-val he))
              (define fly? (enemy-rec-flying? he))
              (define db
                (if bxy
                    (dist2d ex ey (car bxy) (cdr bxy))
                    (for/fold ([m 9999.0]) ([bp (in-list anchors)])
                      (flmin m (dist2d ex ey (car bp) (cdr bp))))))
              (define esym (rec-sym he))
              (define uh (rec-hash he))
              (define ld?
                (and (memq esym '(medivac warp-prism warp-prism-phasing overlord-transport))
                     (hash? uh)
                     (fl> (to-fl (hash-ref uh 'cargo-space-taken 0) 0.0) 0.0)))
              (values (fl+ x0 ex) (fl+ y0 ey) (fl+ t0 ev)
                      (if fly? (fl+ a0 ev) a0)
                      (if (eq? esym 'colossus) (fl+ dual ev) dual)
                      (and af? fly?)
                      (flmin md db)
                      (or hd? ld?)
                      (or aoe? (set-member? area-damage-casters esym)
                          (positive? (sim-unit-profile-splash-radius (lookup-sim-unit-profile esym)))))))
          (define cx (fl/ sx n))
          (define cy (fl/ sy n))
          (define near-w
            (for/sum ([w (in-list ally-workers)])
              (define wx (rec-x w -999.0))
              (define wy (rec-y w -999.0))
              (if (or (fl<= (dist2d wx wy cx cy) 10.0) ; physics: <=10.0t active mineral-line worker threat radius
                      (and bxy (fl<= (dist2d wx wy (car bxy) (cdr bxy)) 10.0) (fl<= min-db 12.0))) ; physics: <=12.0t raiders inside mined base
                  1 0)))
          (define in-ml?
            (or (and bxy (fl<= min-db 11.0)) ; physics: <=11.0t TownHall/mineral-line breach zone
                (> near-w 0)))
          ;; A single-target attacker exposes one miner at a time. An
          ;; evacuated base still needs its intercept while the wave lasts.
          (define exposed
            (if (or has-drop? splash?) near-w (min near-w n)))
          (define prio
            (fl+ (if in-ml? 10000.0 (if bxy 5000.0 0.0)) ; governor-param: mineral-line raiders > breached base > perimeter
                 (fl+ (fl* 100.0 (exact->inexact exposed)) ; governor-param: prioritize actively raided worker lines
                      (fl+ (if has-drop? 500.0 0.0) ; governor-param: loaded drop transport intercept bonus
                           (fl- tv (fl* 10.0 min-db)))))) ; physics: higher threat & closer to base first
          (home-breach-cluster bxy cx cy es tv av all-fly? dual-val in-ml? exposed prio))
        (define clusters
          (append
           (for/list ([(bidx es) (in-hash base-buckets)])
             (build-cluster (list-ref anchors bidx) es))
           (for/list ([ob (in-list outer-buckets)])
             (build-cluster #f (vector-ref ob 3)))))
        (sort clusters fl> #:key home-breach-cluster-worker-prio))))

(define (mobile-defense-eta ee hx hy)
  (define prof (lookup-sim-unit-profile (fp-entry-sym ee)))
  (define spd (flmax 1.5 (sim-unit-profile-speed prof))) ; physics: 1.5 min unit movement speed
  (fl+ (fl/ (dist2d (fp-entry-x ee) (fp-entry-y ee) hx hy) spd)
       (if (hash-ref SLOW-NON-RETREATABLE-SYMS (fp-entry-sym ee) #f) 6.0 0.0))) ; governor-param: prefer fastest mobile edge units

(define (peel-proportional-home-defenders!
         reg frame hx hy invading-val invading-fly-val
         hd-now reinf-now main-now
         #:eligible? domain-ok? #:credit! credit!
         #:defense-value cur-hd-val #:anti-air-value cur-aa-val
         #:peeled-main-ht [peeled-main-ht #f]
         #:max-total-def-sup [max-total-def-sup +inf.0])
  (define (uval ee)
    (flmax 25.0 (sim-unit-profile-value (lookup-sim-unit-profile (fp-entry-sym ee))))) ; physics: 25.0 min combat unit value
  (define (usup ee)
    (flmax 0.5 (fp-entry-sup ee))) ; physics: >=0.5 minimum unit supply quantum
  (define cur-hd-sup (for/fold ([s 0.0]) ([ee (in-list hd-now)]) (fl+ s (usup ee))))
  (define already-peeled-mval
    (if (hash? peeled-main-ht)
        (for/fold ([s 0.0]) ([ee (in-list hd-now)])
          (if (hash-has-key? peeled-main-ht (fp-entry-tag ee)) (fl+ s (uval ee)) s))
        0.0))
  (define already-peeled-msup
    (if (hash? peeled-main-ht)
        (for/fold ([s 0.0]) ([ee (in-list hd-now)])
          (if (hash-has-key? peeled-main-ht (fp-entry-tag ee)) (fl+ s (usup ee)) s))
        0.0))
  (define reinf-val (for/fold ([s 0.0]) ([ee (in-list reinf-now)]) (fl+ s (uval ee))))
  (define main-val (for/fold ([s 0.0]) ([ee (in-list main-now)]) (fl+ s (uval ee))))
  (define main-sup (for/fold ([s 0.0]) ([ee (in-list main-now)]) (fl+ s (usup ee))))
  (define eff-main-tot-val (fl+ main-val already-peeled-mval))
  (define eff-main-tot-sup (fl+ main-sup already-peeled-msup))
  (define max-main-peel-val (fl* COUNTER-DROP-MAX-ARMY-PULL-FRACTION eff-main-tot-val))
  (define max-main-peel-sup (fl* COUNTER-DROP-MAX-ARMY-PULL-FRACTION eff-main-tot-sup))
  (define tot-val (fl+ cur-hd-val (fl+ reinf-val main-val)))
  (define tot-cnt (+ (length hd-now) (length reinf-now) (length main-now)))
  (define req-hd-val (fl* COUNTER-DROP-DEFENSE-POWER-MULT invading-val))
  (define req-aa-val
    (if (fl> invading-fly-val 0.0) (fl* COUNTER-DROP-DEFENSE-POWER-MULT invading-fly-val) 0.0))
  (define min-fp8-cnt (if (>= tot-cnt 8) 4 1)) ; pro-data: >=4 FP8 defender cohort when live-combat>=8
  (define min-main-keep (if (>= (length main-now) 8) 4 1)) ; pro-data: keep >=4 forward cohort in main-army
  ;; Priority (b): nearest 'reinforce-staging / fresh warp-in / rally units (prefer mobile over slow siege)
  (define reinf-sorted
    (sort (filter domain-ok? reinf-now)
          fl<
          #:key (lambda (ee)
                  (fl+ (dist2d (fp-entry-x ee) (fp-entry-y ee) hx hy)
                       (if (hash-ref SLOW-SIEGE-NO-PEEL-SYMS (fp-entry-sym ee) #f) 50.0 0.0))))) ; governor-param: prefer mobile staging units first
  ;; Priority (c): fastest mobile edge units of 'main-army (STRICTLY excluding slow siege units!)
  (define main-sorted
    (sort (filter (lambda (ee)
                    (and (domain-ok? ee)
                         (not (hash-ref SLOW-SIEGE-NO-PEEL-SYMS (fp-entry-sym ee) #f))))
                  main-now)
          fl< #:key (lambda (ee) (mobile-defense-eta ee hx hy))))
  (define picked (make-hasheqv))
  (define (can-peel-main? v sp pmv pms mrem)
    (and (> mrem min-main-keep)
         (fl<= (fl+ pmv v) max-main-peel-val)
         (fl<= (fl+ pms sp) max-main-peel-sup)))
  ;; Pass 1: AA coverage (staging AA first, then fastest mobile main-army AA edge)
  (define-values (av1 aav1 hsup1 cnt1 pmv1 pms1 mrem1)
    (for/fold ([av cur-hd-val] [aav cur-aa-val] [hsup cur-hd-sup] [cnt (length hd-now)]
               [pmv already-peeled-mval] [pms already-peeled-msup] [mrem (length main-now)])
              ([ee (in-list reinf-sorted)] #:when (ally-entry-has-aa-dps? ee))
      (define v (uval ee))
      (define sp (usup ee))
      (define t (fp-entry-tag ee))
      (if (and (fl< aav req-aa-val) (fl<= (fl+ hsup sp) max-total-def-sup))
          (begin (hash-set! picked t #t)
                 (assign-tag! reg t 'home-defense frame)
                 (values (fl+ av (credit! ee v)) (fl+ aav v) (fl+ hsup sp) (+ cnt 1) pmv pms mrem))
          (values av aav hsup cnt pmv pms mrem))))
  (define-values (av2 _aav2 hsup2 cnt2 pmv2 pms2 mrem2)
    (for/fold ([av av1] [aav aav1] [hsup hsup1] [cnt cnt1] [pmv pmv1] [pms pms1] [mrem mrem1])
              ([ee (in-list main-sorted)] #:when (ally-entry-has-aa-dps? ee))
      (define v (uval ee))
      (define sp (usup ee))
      (define t (fp-entry-tag ee))
      (if (and (fl< aav req-aa-val)
               (fl<= (fl+ hsup sp) max-total-def-sup)
               (can-peel-main? v sp pmv pms mrem))
          (begin (hash-set! picked t #t)
                 (assign-tag! reg t 'home-defense frame)
                 (when (hash? peeled-main-ht) (hash-set! peeled-main-ht t #t))
                 (values (fl+ av (credit! ee v)) (fl+ aav v) (fl+ hsup sp) (+ cnt 1) (fl+ pmv v) (fl+ pms sp) (- mrem 1)))
          (values av aav hsup cnt pmv pms mrem))))
  ;; Pass 2: Total 1.30x threat budget & >=4 FP8 batch floor (staging first, then fast mobile main-army edge)
  (define-values (av3 hsup3 cnt3 pmv3 pms3 mrem3)
    (for/fold ([av av2] [hsup hsup2] [cnt cnt2] [pmv pmv2] [pms pms2] [mrem mrem2])
              ([ee (in-list reinf-sorted)] #:when (not (hash-has-key? picked (fp-entry-tag ee))))
      (define v (uval ee))
      (define sp (usup ee))
      (define t (fp-entry-tag ee))
      (if (and (or (fl< av req-hd-val) (< cnt min-fp8-cnt))
               (domain-ok? ee)
               (or (< cnt min-fp8-cnt) (fl<= (fl+ hsup sp) max-total-def-sup)))
          (begin (hash-set! picked t #t)
                 (assign-tag! reg t 'home-defense frame)
                 (values (fl+ av (credit! ee v)) (fl+ hsup sp) (+ cnt 1) pmv pms mrem))
          (values av hsup cnt pmv pms mrem))))
  (define-values (av4 _hsup4 cnt4 _pmv4 _pms4 _mrem4)
    (for/fold ([av av3] [hsup hsup3] [cnt cnt3] [pmv pmv3] [pms pms3] [mrem mrem3])
              ([ee (in-list main-sorted)] #:when (not (hash-has-key? picked (fp-entry-tag ee))))
      (define v (uval ee))
      (define sp (usup ee))
      (define t (fp-entry-tag ee))
      (if (and (or (fl< av req-hd-val) (< cnt min-fp8-cnt))
               (domain-ok? ee)
               (or (< cnt min-fp8-cnt) (fl<= (fl+ hsup sp) max-total-def-sup))
               (can-peel-main? v sp pmv pms mrem))
          (begin (hash-set! picked t #t)
                 (assign-tag! reg t 'home-defense frame)
                 (when (hash? peeled-main-ht) (hash-set! peeled-main-ht t #t))
                 (values (fl+ av (credit! ee v)) (fl+ hsup sp) (+ cnt 1) (fl+ pmv v) (fl+ pms sp) (- mrem 1)))
          (values av hsup cnt pmv pms mrem))))
  (void tot-val av4 cnt4))

;; A mobile Observer produced across the map can check the enemy natural
;; before joining the army. Never detach an existing escort for this trip.
(define (forward-observer-target reg fp owm home entry frame prior)
  (define tag (fp-entry-tag entry))
  (define x (fp-entry-x entry))
  (define y (fp-entry-y entry))
  (define (pad label)
    (findf (lambda (p) (eq? (pad-belief-entry-label p) label))
           (opponent-world-model-pads owm)))
  (define nat (pad 'enemy-natural))
  (and nat (eq? (pad-belief-entry-state nat) 'unscouted)
       (eq? (fp-entry-sym entry) 'observer)
       (if prior
           (and (= tag (car prior))
                (eq? (squad-registry-owner-of reg tag) 'recon-scout)
                (<= 0 (- frame (cdr prior)) (SC2-SECONDS->FRAMES 25.0))) ; governor-param: one short scouting pass
           (and (not (squad-registry-owner-of reg tag))
                (let ([main (pad 'enemy-main)])
                  (and main
                       (fl< (dist2d x y (pad-belief-entry-x main) (pad-belief-entry-y main))
                            (dist2d x y (car home) (cdr home)))))
                (fp-grid-ormap-within
                 (frame-perception-ally-all-grid fp) x y 6.0 ; physics: freshly produced beside the Robo
                 (lambda (u _d2) (eq? (fp-entry-sym u) 'robotics-facility)))))
       (let* ([tx (pad-belief-entry-x nat)] [ty (pad-belief-entry-y nat)]
              [d (dist2d x y tx ty)])
         (and (fl< 9.0 d) ; physics: match the recon pad vision radius
              (fl<= d 60.0) ; physics: within a 25s trip at base Observer speed
              (cons tx ty)))))

;; One selection can contain multiple fights. A forecast at the vanguard
;; cannot tell us whether a distant wing should break off its own exchange.
;; Defer local rollouts until a minimap order could interrupt a shot.
(define (field-exchanges fp entries forecast main #:reinforcements? [reinforcements? #f])
  (define local (make-hasheqv))
  (define (contact? e)
    (fp-grid-ormap-within
     (frame-perception-enemy-all-grid fp) (fp-entry-x e) (fp-entry-y e) OFFBASE-DRIP-FEED-LOCAL-RADIUS
     (lambda (ee _) (and (fp-entry-combat? ee) (live-weapon-contact? ee)))))
  (when (and (pair? entries) (pair? (cdr entries)))
    (define first (car entries))
    (define (far? a b)
      (fl> (dist2d (fp-entry-x a) (fp-entry-y a) (fp-entry-x b) (fp-entry-y b))
           SIM-ENGAGE-HORIZON-TILES))
    ;; For a separate reinforcement squad, require the whole wave to be at
    ;; one fight. Leave dispersed waves to the existing per-site checks.
    (define separate?
      (and (pair? main)
           (andmap (lambda (e)
                     (fl<= (dist2d (fp-entry-x first) (fp-entry-y first)
                                   (fp-entry-x e) (fp-entry-y e))
                           OFFBASE-DRIP-FEED-LOCAL-RADIUS))
                   (cdr entries))
           (contact? first)
           (for/or ([other (in-list main)]) (and (far? first other) (contact? other)))))
    (when (or separate? (ormap (lambda (e) (far? first e)) (cdr entries)))
      (define pending
        (for/hasheqv ([e (in-list entries)]) (values (fp-entry-tag e) e)))
      (define sites '())
      (define rally-groups '())
      (for ([e (in-list (sort entries < #:key fp-entry-tag))]
            #:when (hash-has-key? pending (fp-entry-tag e)))
        (define x (fp-entry-x e))
        (define y (fp-entry-y e))
        (define tags '())
        (fp-grid-for-each-within
         (frame-perception-ally-all-grid fp) x y OFFBASE-DRIP-FEED-LOCAL-RADIUS
         (lambda (ae _)
           (define t (fp-entry-tag ae))
           (when (hash-has-key? pending t)
             (set! pending (hash-remove pending t))
             (set! tags (cons t tags)))))
        (cond
          [(and (pair? tags) (contact? e))
           (set! sites (cons (cons e tags) sites))]
          ;; A pair of survivors can still pull another fight home on
          ;; the shared key. A lone straggler is not a rally group.
          [(and reinforcements? (pair? tags) (pair? (cdr tags)))
           (set! rally-groups (cons e rally-groups))]))
      (for ([site (in-list sites)])
        (define anchor (car site))
        ;; The last reinforcement group still in combat may share its
        ;; rally key with distant groups that have finished fighting.
        (define last-contact?
          (and (null? (cdr sites))
               (for/or ([other (in-list rally-groups)]) (far? anchor other))))
        (when (or last-contact? (and separate? (= (length (cdr site)) (length entries)))
                  (for/or ([other (in-list sites)]) (far? anchor (car other))))
          (define keep?
            (delay
              (define v (forecast (cdr site) (fp-entry-x anchor) (fp-entry-y anchor)))
              (and (eq? (sim-verdict-recommended-action v) 'commit)
                   (or (not (or separate? last-contact?)) (fl> (sim-verdict-commit-net-delta v) 0.0))
                   (not (sim-verdict-blocked-by-stealth? v))
                   (fl> (sim-verdict-commit-net-delta v) (sim-verdict-retreat-net-delta v)))))
          (for ([tag (in-list (cdr site))]) (hash-set! local tag keep?))))))
  local)

;; Attribute the same observed exchange to both sides. Use live maximum
;; health for upgrades such as Combat Shield. A new Stim consumes health
;; even when enemy hits land during the very same observation interval.
(struct contact-health (value fraction maximum stim-cost local?))
(define (observe-contact-health entry [local? #t])
  (define sym (fp-entry-sym entry))
  (define u (fp-entry-unit entry))
  (define profile (lookup-sim-unit-profile sym))
  (define hull (sim-unit-profile-max-hp profile))
  (define shield (sim-unit-profile-max-shield profile))
  (define maximum (flmax 1.0 (fp-unit-max-total-hp u hull shield)))
  (define fraction (clamp-fl (fl/ (fp-unit-total-hp u hull shield) maximum) 0.0 1.0))
  (define cost
    (cond [(not (memq sym '(marine marauder))) 0.0]
          [(not (fp-stim-active? u)) 0.0]
          [(eq? sym 'marine) 10.0] ; physics: Marine Stim health cost
          [else 20.0])) ; physics: Marauder Stim health cost
  (contact-health (sim-unit-profile-value profile) fraction maximum cost local?))

(define (tracked-fighter? entry)
  (define sym (fp-entry-sym entry))
  (not (or (hash-ref DETECTOR-OR-SUPPORT-SYMS sym #f)
           (hash-ref ARMY-SUPPORT-NON-COMBAT-SYMS sym #f))))

;; Both loss windows count the whole squad. A dispersed squad can have
;; several fights and nothing at its midpoint. Scan each occupied area
;; once. A tag inside several observation circles still earns one kill.
(define (squad-contacts fp entries cx cy)
  (define contacts (make-hasheqv))
  (define (observe x y)
    (fp-grid-for-each-within
     (frame-perception-enemy-all-grid fp) x y 26.0 ; physics: local combat observation radius
     (lambda (e d2)
       (when (and (not (fp-entry-bldg? e)) (fp-entry-combat? e)
                  (eqv? (hash-ref (fp-entry-unit e) 'display-type 1) 1) ; physics: visible
                  (not (entry-is-hallucination? e)))
         (define close? (fl<= d2 (fl* 24.0 24.0))) ; physics: visible kill attribution radius
         (define prev (hash-ref contacts (fp-entry-tag e) #f))
         (when (or (not prev) (and close? (not (contact-health-local? prev))))
           (hash-set! contacts (fp-entry-tag e) (observe-contact-health e close?)))))))
  (cond
    [(null? entries) (void)]
    [(for/and ([e (in-list entries)])
       (fl<= (dist2d cx cy (fp-entry-x e) (fp-entry-y e)) OFFBASE-DRIP-FEED-LOCAL-RADIUS))
     (observe cx cy)]
    [else
     (define seen (make-hasheqv))
     (for ([e (in-list (sort entries < #:key fp-entry-tag))]
           #:unless (hash-has-key? seen (fp-entry-tag e)))
       (define x (fp-entry-x e))
       (define y (fp-entry-y e))
       (observe x y)
       (fp-grid-for-each-within
        (frame-perception-ally-all-grid fp) x y OFFBASE-DRIP-FEED-LOCAL-RADIUS
        (lambda (a _) (hash-set! seen (fp-entry-tag a) #t))))])
  contacts)

(define (contact-damage before after)
  (define drop (flmax 0.0 (fl- (contact-health-fraction before) (contact-health-fraction after))))
  (define cost (if (fl= (contact-health-stim-cost before) 0.0)
                   (contact-health-stim-cost after) 0.0))
  (define combat-drop (flmax 0.0 (fl- drop (fl/ cost (contact-health-maximum after)))))
  (values (fl* (contact-health-value before) drop)
          (fl* (contact-health-value before) combat-drop)))

(define (step-squad-registry! reg fp owm intent
                              #:ally-upgrades [ally-upgrades '()]
                              #:chokes [chokes '()]
                              #:confirmed-door [confirmed-door #f]
                              #:occupied-guard [occupied-guard #f]
                              #:in-progress-etas-sec [in-progress-etas-sec #f]
                              #:bilateral-attrition [bilateral-attrition #f]
                              #:goal-directive [goal-directive #f]
                              #:effects [effects #f])
  (define frame (frame-perception-frame fp))
  (define owm-ctx (extract-owm-tactical-context owm frame))
  ;; The global kill total includes battles elsewhere. Only a reported
  ;; death of a local enemy belongs in this squad's exchange.
  (define (local-kill? tag)
    (and (owm-reported-death? owm frame tag)
         (not (fp-enemy-unit-by-tag fp tag))))
  (define bilat-ht (extract-tactical-bilateral-attrition owm bilateral-attrition))
  (define bilat-own-w-lost (to-fl (hash-ref bilat-ht 'own-workers-lost 0.0) 0.0))
  (define bilat-enemy-w-killed (to-fl (hash-ref bilat-ht 'enemy-workers-killed 0.0) 0.0))
  (define bilat-own-army-lost (to-fl (hash-ref bilat-ht 'own-army-val-lost 0.0) 0.0))
  (define bilat-enemy-army-killed (to-fl (hash-ref bilat-ht 'enemy-army-val-killed 0.0) 0.0))
  (define bilat-own-tot-lost (to-fl (hash-ref bilat-ht 'own-total-resources-lost 0.0) 0.0))
  (define bilat-enemy-tot-lost (to-fl (hash-ref bilat-ht 'enemy-total-resources-lost 0.0) 0.0))
  (define bilat-net-w-diff (to-fl (hash-ref bilat-ht 'net-workers-killed-diff 0.0) 0.0))
  (define bilat-net-res-diff (to-fl (hash-ref bilat-ht 'net-resources-lost-diff 0.0) 0.0))
  (define bilat-own-60s-lost (to-fl (hash-ref bilat-ht 'own-recent-60s-lost-val 0.0) 0.0))
  (define bilat-roll-60s-ratio (to-fl (hash-ref bilat-ht 'rolling-60s-trade-ratio 1.0) 1.0))
  (define bilat-present?
    (or (fl> bilat-own-tot-lost 0.0)
        (fl> bilat-enemy-tot-lost 0.0)
        (fl> bilat-own-60s-lost 0.0)
        (not (fl= bilat-net-w-diff 0.0))
        (not (fl= bilat-net-res-diff 0.0))))
  (define enemy-upgs (owm-tactical-context-enemy-upgrades owm-ctx))
  (define base-pts (resolve-base-anchors fp intent))
  (define skirmish-mode? (and (null? base-pts) (not (fp-has-home-economy-base? fp))))

  ;; Weapon-domain reachability check across mobile defenders (including Queens):
  ;; when we have 0 anti-air weapon DPS, exclude unreachable flying enemies from home-defense / chase!
  (define ally-has-any-mobile-aa?
    (let ([ag (frame-perception-ally-all-grid fp)])
      (define av (spatial-grid-entries ag))
      (for/or ([i (in-range (spatial-grid-count ag))])
        (ally-entry-has-aa-dps? (vector-ref av i)))))
  (define (reachable-home-enemy? e)
    (define s (rec-sym e))
    (and (not (hash-ref ENDGAME-NOISE-SYMS s #f))
         (or ally-has-any-mobile-aa?
             (not (enemy-rec-flying? e)))))
  (define raw-home-enemies
    (filter reachable-home-enemy?
            (frame-perception-enemies-within-38-of-th fp)))
  ;; Include cliff-jumping Reapers/Adepts or raiders within 26.0t of any defended base/mineral-line anchor
  ;; A new base can sit beside the remains of an enemy expansion. Leave
  ;; passive structures available as attack targets without recalling the
  ;; army to defend against them. Lifted production cannot train units.
  (define (home-intercept-target? ee)
    (define sym (fp-entry-sym ee))
    (and (reachable-home-enemy? ee)
         (or (not (entry-is-real-enemy-bldg? ee))
             (and (not (entry-is-flying-enemy-bldg? ee))
                  (or (hash-ref ARMED-ENEMY-FORT-SYMS sym #f)
                      (hash-ref CORE-TECH-OR-PROD-BLDG-SYMS sym #f)
                      (memq sym '(pylon forge nydus-network spine-crawler-uprooted spore-crawler-uprooted)))))))
  (define extra-base-raiders
    (if (null? base-pts)
        '()
        (let ([seen-he (make-hasheqv)]
              [eg (frame-perception-enemy-all-grid fp)])
          (for ([he (in-list raw-home-enemies)])
            (define ht (if (fp-entry? he) (fp-entry-tag he) (if (hash? he) (hash-ref he 'id 0) 0)))
            (when (exact-positive-integer? ht) (hash-set! seen-he ht #t)))
          (for*/fold ([acc '()])
                     ([bp (in-list base-pts)]
                      [ee (in-list (fp-grid-query-radius eg (car bp) (cdr bp) 26.0))]) ; physics: 26.0t owned-base + mineral-line intercept radius
            (define et (fp-entry-tag ee))
            (if (or (hash-has-key? seen-he et)
                    (fp-entry-hallucination? ee)
                    (not (home-intercept-target? ee)))
                acc
                (begin
                  (when (> et 0) (hash-set! seen-he et #t))
                  (cons ee acc)))))))
  (define (min-dist-to-own-bases x y)
    (if (null? base-pts)
        (dist2d x y SC2-DEFAULT-HOME-BASE-X SC2-DEFAULT-HOME-BASE-Y)
        (for/fold ([md 9999.0]) ([bp (in-list base-pts)])
          (flmin md (dist2d x y (car bp) (cdr bp))))))
  (define (home-threat-sort-key he)
    (define s (rec-sym he))
    (define d (min-dist-to-own-bases (rec-x he SC2-DEFAULT-HOME-BASE-X)
                                     (rec-y he SC2-DEFAULT-HOME-BASE-Y)))
    (cond
      [(and (memq s '(reaper adept banshee oracle dark-templar mutalisk hellion))
            (fl<= d 26.0)) ; physics: 26.0t cliff-jumping Reaper/Adept mineral-line priority
       (fl- d 200.0)] ; governor-param: top intercept priority for cliff/mineral-line raiders
      [(not (or (hash-ref ENDGAME-NOISE-SYMS s #f)
                (memq s '(scv probe drone drone-burrowed))))
       (fl- d 100.0)] ; governor-param: real combat invaders ahead of scouting workers
      [else d]))
  (define own-bldg-pts-reg (reg-own-bldg-pts-no-tumor fp))
  (define th-18t-leash-reg?
    (and (not skirmish-mode?)
         (pair? own-bldg-pts-reg)
         (reg-threatened-th-18t-leash? fp)))
  (define unfiltered-home-enemies
    (sort (append raw-home-enemies (reverse extra-base-raiders))
          fl<
          #:key home-threat-sort-key))
  ;; A single Phoenix cannot shoot ground units or fire while lifting one.
  ;; Keep an attack moving unless another raider can help or a friendly
  ;; flyer is within reach. Nearby units can still target the scout.
  (define home-scout
    (and (pair? unfiltered-home-enemies) (null? (cdr unfiltered-home-enemies))
         (eq? (rec-sym (car unfiltered-home-enemies)) 'phoenix)
         (or (eq? (macro-tactical-intent-posture intent) 'cheese-commit)
             (macro-tactical-intent-timing-attack-ready? intent))
         (let ([scout (car unfiltered-home-enemies)])
           (and (not (fp-grid-ormap-within
                      (frame-perception-ally-all-grid fp)
                      (rec-x scout SC2-DEFAULT-HOME-BASE-X) (rec-y scout SC2-DEFAULT-HOME-BASE-Y)
                      14.0 ; physics: inner base perimeter around the flyer
                      (lambda (e _d2) (and (fp-entry-air? e) (not (fp-entry-hallucination? e))))))
                (if (fp-entry? scout) (fp-entry-unit scout) scout)))))
  (define home-enemies
    (cond
      [home-scout '()]
      [th-18t-leash-reg?
        (filter (lambda (he)
                  (define hx0 (rec-x he SC2-DEFAULT-HOME-BASE-X))
                  (define hy0 (rec-y he SC2-DEFAULT-HOME-BASE-Y))
                  (for/or ([p (in-list own-bldg-pts-reg)])
                    (fl<= (dist2d hx0 hy0 (car p) (cdr p)) 18.0))) ; physics: <=18.0t threatened-TownHall structure leash
                unfiltered-home-enemies)]
      [else unfiltered-home-enemies]))
  (define use-perimeter?
    (and (not home-scout) (not th-18t-leash-reg?) ally-has-any-mobile-aa?))
  (define home-raider-within-26?
    (or (and use-perimeter? (fp-enemy-near-th-26? fp))
        (for/or ([he (in-list home-enemies)])
          (define s (rec-sym he))
          (and (not (hash-ref ENDGAME-NOISE-SYMS s #f))
               (not (memq s '(scv probe drone drone-burrowed)))
               (fl<= (min-dist-to-own-bases (rec-x he SC2-DEFAULT-HOME-BASE-X)
                                            (rec-y he SC2-DEFAULT-HOME-BASE-Y))
                     26.0))))) ; physics: 26.0t owned-base + mineral-line intercept perimeter
  (define home-breach?
    (or (and use-perimeter? (fp-enemy-near-th-38? fp))
        home-raider-within-26?
        (pair? home-enemies)
        (and ally-has-any-mobile-aa?
             (let ([ts (fp-threat-summary fp)])
               (and (threat-summary? ts) (threat-summary-ally-bldg-under-attack? ts))))))
  (when home-breach?
    (set-squad-registry-last-home-threat-frame! reg frame))
  (define home-recently-threatened?
    (<= (- frame (squad-registry-last-home-threat-frame reg)) HOME-CLEAR-MERGE-FRAMES))

  (define leased-set (make-hasheqv))
  (for ([wt (in-list (macro-tactical-intent-leased-worker-tags intent))])
    (when (exact-positive-integer? wt)
      (hash-set! leased-set wt #t)))

  (define raid-set (make-hasheqv))
  (for ([rt (in-list (extract-cycling-raid-tags (macro-tactical-intent-cycling-raid intent)))])
    (hash-set! raid-set rt #t))

  (define release-queens-for-air-sweep?
    (and (> frame 6720) ; pro-data: >=5:00 post-opening air-structure cleanup horizon
         (null? (fp-all-enemy-townhall-entries fp))
         (let ([eg (frame-perception-enemy-all-grid fp)])
           (define ev (spatial-grid-entries eg))
           (for/or ([i (in-range (spatial-grid-count eg))])
             (define ee (vector-ref ev i))
             (and (not (hash-ref ENDGAME-NOISE-SYMS (fp-entry-sym ee) #f))
                  (or (fp-entry-air? ee) (entry-is-flying-enemy-bldg? ee)))))
         (let ([ag (frame-perception-ally-all-grid fp)])
           (define av (spatial-grid-entries ag))
           (not (for/or ([i (in-range (spatial-grid-count ag))])
                  (define ae (vector-ref av i))
                  (and (not (fp-entry-bldg? ae))
                       (fp-entry-anti-air? ae)
                       (not (eq? (fp-entry-sym ae) 'queen))))))))
  (define eligible-entries
    (collect-eligible-ally-entries fp leased-set home-breach?
                                   #:release-queens-for-air-sweep? release-queens-for-air-sweep?
                                   #:raid-worker-set raid-set))
  (define alive-map (make-hasheqv))
  (for ([ee (in-list eligible-entries)])
    (hash-set! alive-map (fp-entry-tag ee) ee))

  ;; 1. Prune dead or released tags (preserving pre-morph squad owner across live Zerg cocoons)
  ;; W62-P1-4C: Snapshot pre-step CG 2 (harass-prong-a/b) & CG 9 (recon-scout) membership before reassignment
  (define prev-cg2-set (make-hasheqv))
  (define prev-cg9-set (make-hasheqv))
  (for ([(t sid) (in-hash (squad-registry-tag-owner reg))])
    (cond
      [(memq sid '(harass-prong-a harass-prong-b)) (hash-set! prev-cg2-set t #t)]
      [(eq? sid 'recon-scout) (hash-set! prev-cg9-set t #t)]))
  (define v-sweep-ht (squad-registry-visited-sweep-pads reg))
  (define cocoon-owners
    (hash-ref! v-sweep-ht 'cocoon-owners (lambda () (make-hasheqv))))
  (define raw-by-tag (frame-perception-ally-by-tag fp))
  (for ([ct (in-list (hash-keys cocoon-owners))])
    (unless (and (hash? raw-by-tag) (hash-has-key? raw-by-tag ct))
      (hash-remove! cocoon-owners ct)))
  (for ([t (in-list (hash-keys (squad-registry-tag-owner reg)))])
    (unless (hash-has-key? alive-map t)
      (define prev-s (hash-ref (squad-registry-tag-owner reg) t #f))
      (define raw-u (and (hash? raw-by-tag) (hash-ref raw-by-tag t #f)))
      ;; Like a morph, Stasis temporarily removes a live tag. Remember
      ;; its assignment, but recompute the squad verdict when it returns.
      (when (and prev-s raw-u
                 (or (unit-in-stasis? raw-u)
                     (memq (rec-sym raw-u)
                           '(queen queen-burrowed
                             baneling-cocoon ravager-cocoon lurker-egg lurker-mp-egg brood-lord-cocoon))))
        (hash-set! cocoon-owners t prev-s))
      (hash-remove! (squad-registry-tag-owner reg) t)
      (hash-remove! (squad-registry-tag-assigned-frame reg) t)
      (hash-remove! (squad-registry-tether-map reg) t)))

  ;; 2. Track fresh upgrade power-spike windows (30s = 672f timing push when major combat tech finishes)
  (define seen-upgs (squad-registry-seen-upgrades reg))
  (define prev-f (squad-registry-prev-step-frame reg))
  (for ([u (in-list ally-upgrades)] #:when (symbol? u))
    (unless (set-member? seen-upgs u)
      (set-add! seen-upgs u)
      (when (and (> prev-f 0) (> frame 100) (hash-ref POWER-SPIKE-UPGRADE-SYMS u #f))
        (hash-set! v-sweep-ht 'last-power-spike-upg u)
        (set-squad-registry-power-spike-until! reg (+ frame 672))))) ; pro-data: 30.0s (672f) upgrade timing push window
  (set-squad-registry-prev-step-frame! reg frame)
  (define raw-power-spike? (<= frame (squad-registry-power-spike-until reg)))
  (define spike-upg-sym (hash-ref v-sweep-ht 'last-power-spike-upg #f))
  (define imminent-spike-eta
    (detect-imminent-power-spike-eta fp ally-upgrades
                                     #:in-progress-etas-sec in-progress-etas-sec))
  (define medivac-cnt
    (for/sum ([ee (in-list eligible-entries)])
      (if (eq? (fp-entry-sym ee) 'medivac) 1 0)))

  ;; 2a. Law 1: Defensible-Anchor Parity Regroup vs True Last-Stand (<14t of Main TH / core production)
  (define home-xy (resolve-home-xy fp base-pts #:visited-ht v-sweep-ht #:intent intent))
  (define core-prod-pts
    (for/fold ([acc '()])
              ([b (in-list (append (frame-perception-ally-prod-bldgs fp)
                                   (frame-perception-ally-tech-bldgs fp)))])
      (define bx (rec-x b (car home-xy)))
      (define by (rec-y b (cdr home-xy)))
      (if (fl<= (dist2d bx by (car home-xy) (cdr home-xy)) 28.0) ; physics: 28.0t Main core production cluster radius
          (cons (cons bx by) acc)
          acc)))
  (define real-home-combat-enemies
    (filter (lambda (he)
              (define s (rec-sym he))
              (and (not (hash-ref ENDGAME-NOISE-SYMS s #f))
                   (not (memq s '(scv probe drone drone-burrowed)))))
            home-enemies))
  (define (th-hp-shield-frac th)
    (define bh (if (fp-entry? th) (fp-entry-unit th) th))
    (define bsym (if (fp-entry? th) (fp-entry-sym th) (rec-sym th)))
    (if (not (hash? bh))
        1.0
        (let* ([base-mhp (case bsym
                           [(nexus) 1000.0] ; physics: SC2 Nexus max HP
                           [(lair) 2000.0]  ; physics: SC2 Lair max HP
                           [(hive) 2500.0]  ; physics: SC2 Hive max HP
                           [else 1500.0])]  ; physics: SC2 Hatchery/CC/OC/PF max HP
               [base-msh (if (eq? bsym 'nexus) 1000.0 0.0)] ; physics: SC2 Nexus max shield
               [max-total (flmax (fl+ base-mhp base-msh)
                                 (fp-unit-max-total-hp bh base-mhp base-msh))])
          (fl/ (fp-unit-total-hp bh 1500.0) max-total)))) ; physics: default town hall HP
  (define grounded-ally-ths-pre
    (filter grounded-ally-th? (frame-perception-ally-ths fp)))
  (define grounded-th-cnt (length grounded-ally-ths-pre))
  (define live-th-pts
    (for/list ([th (in-list grounded-ally-ths-pre)])
      (cons (rec-x th (car home-xy)) (rec-y th (cdr home-xy)))))
  (define main-th-rec-pre
    (and (pair? grounded-ally-ths-pre)
         (argmin (lambda (th) (dist2d (rec-x th (car home-xy)) (rec-y th (cdr home-xy)) (car home-xy) (cdr home-xy)))
                 grounded-ally-ths-pre)))
  (define main-th-hp-frac-pre
    (if main-th-rec-pre (th-hp-shield-frac main-th-rec-pre) 1.0))
  ;; W55-P0-2A (#5186458): True last-TownHall existential breach (<=1 grounded TH AND enemy <=10.0t of final TH).
  ;; Multi-base (>=2 THs) raids near Main TH with <0.55x parity allow clean 6-10s inner-muster retreat instead of 5 straight 100% wipes.
  (define last-th-existential-breach?
    (and home-breach?
         (pair? real-home-combat-enemies)
         (<= grounded-th-cnt 1)
         (let ([final-th-xy
                (if main-th-rec-pre
                    (cons (rec-x main-th-rec-pre (car home-xy))
                          (rec-y main-th-rec-pre (cdr home-xy)))
                    home-xy)])
           (for/or ([he (in-list real-home-combat-enemies)])
             (fl<= (dist2d (rec-x he (car final-th-xy)) (rec-y he (cdr final-th-xy))
                           (car final-th-xy) (cdr final-th-xy))
                   EARLY-WIPE-CORE-TH-BREACH-DIST)))))
  (define core-th-critically-breached?
    (and home-breach?
         (pair? real-home-combat-enemies)
         (for/or ([he (in-list real-home-combat-enemies)])
           (define ex0 (rec-x he (car home-xy)))
           (define ey0 (rec-y he (cdr home-xy)))
           (define d-main (dist2d ex0 ey0 (car home-xy) (cdr home-xy)))
           (or (fl<= d-main 8.0) ; physics: <=8.0t enemy directly inside Main TownHall core (no safe rear muster behind Main)
               (and (fl<= d-main 14.0) ; physics: <=14.0t Main TownHall siege perimeter
                    (or (fl< main-th-hp-frac-pre 0.60) ; physics: <60% Main TownHall HP+shield critical breach
                        (<= grounded-th-cnt 1))))))) ; physics: final grounded TownHall under direct breach
  ;; W52-P0-3: Core Main TH <=10.0t breach indicator (note: W55-P0-2A gates full retreat suppression strictly on
  ;; last-th-existential-breach?, while multi-base >=2 THs still allow <0.55x inner-muster retreat!).
  (define core-main-th-breached-10t?
    (and home-breach?
         (pair? real-home-combat-enemies)
         (for/or ([he (in-list real-home-combat-enemies)])
           (define d-main (dist2d (rec-x he (car home-xy)) (rec-y he (cdr home-xy))
                                  (car home-xy) (cdr home-xy)))
           (and (fl<= d-main EARLY-WIPE-CORE-TH-BREACH-DIST)
                (or (fl<= d-main 8.0) ; physics: <=8.0t enemy directly on core Main TownHall
                    (<= grounded-th-cnt 1) ; physics: final grounded TownHall under <=10t breach
                    (fl< main-th-hp-frac-pre EARLY-WIPE-CORE-TH-HP-FRAC))))))
  (define last-stand-breach?
    (and home-breach?
         (for/or ([he (in-list real-home-combat-enemies)])
           (define ex0 (rec-x he (car home-xy)))
           (define ey0 (rec-y he (cdr home-xy)))
           (or (fl< (dist2d ex0 ey0 (car home-xy) (cdr home-xy)) 14.0) ; physics: <14.0t final Main TownHall breach
               (for/or ([cp (in-list core-prod-pts)])
                 (fl< (dist2d ex0 ey0 (car cp) (cdr cp)) 14.0)))))) ; physics: <14.0t core production breach
  (define breach-base-anchors
    (if (pair? live-th-pts)
        live-th-pts
        (if (pair? base-pts) (dedup-sweep-pts base-pts) (list home-xy))))
  (define breach-clusters
    (if home-breach?
        (cluster-home-base-breaches
         (if (pair? real-home-combat-enemies) real-home-combat-enemies home-enemies)
         breach-base-anchors
         (frame-perception-ally-workers fp)
         home-xy)
        '()))
  (define primary-breach-cluster (and (pair? breach-clusters) (car breach-clusters)))
  ;; The same raid must drive the force estimate and the intercept.
  ;; Anchor the simulation on an actual member, even for a spread wave.
  (define siege-locus-xy
    (and (pair? real-home-combat-enemies)
         (let ([he (if (and primary-breach-cluster (pair? (cdr breach-clusters)))
                       (argmin (lambda (e)
                                 (dist2d (rec-x e (car home-xy)) (rec-y e (cdr home-xy))
                                         (home-breach-cluster-cx primary-breach-cluster)
                                         (home-breach-cluster-cy primary-breach-cluster)))
                               (home-breach-cluster-enemies primary-breach-cluster))
                       (car real-home-combat-enemies))])
           (cons (rec-x he (car home-xy)) (rec-y he (cdr home-xy))))))
  ;; Use the same observed backup for raid sizing, muster and combat.
  ;; Without a visible breach, the memory alone cannot summon defenders.
  (define hidden-contacts (owm-recent-hidden-contacts owm frame))
  (define (contacts-near x y)
    (for/list ([u (in-list hidden-contacts)]
               #:when (and (not (fp-enemy-unit-by-tag fp (hash-ref u 'id)))
                           (fl<= (dist2d x y (rec-x u -999.0) (rec-y u -999.0))
                                 SIM-ENGAGE-HORIZON-TILES)))
      u))
  (define (contact-value contacts)
    (for/fold ([v 0.0]) ([u (in-list contacts)])
      (fl+ v (sim-unit-profile-value (lookup-sim-unit-profile (rec-sym u))))))
  (define breach-support
    (if siege-locus-xy (contacts-near (car siege-locus-xy) (cdr siege-locus-xy)) '()))
  (define support-value (contact-value breach-support))
  (define support-supply
    (for/fold ([s 0.0]) ([u (in-list breach-support)])
      (fl+ s (to-fl (sc2-unit-on-field-supply (rec-sym u)) 0.0))))
  (define sup-used-pre (frame-perception-supply-used fp))
  (define pre-reinf-sup
    (for/fold ([rs 0.0]) ([ee (in-list eligible-entries)])
      (define s (fp-entry-sym ee))
      (define sid0 (squad-registry-owner-of reg (fp-entry-tag ee)))
      (if (and (or (not sid0) (eq? sid0 'reinforce-staging))
               (not (recon-only-entry? ee))
               (not (hash-ref DETECTOR-OR-SUPPORT-SYMS s #f))
               (not (hash-has-key? leased-set (fp-entry-tag ee))))
          (fl+ rs (flmax 0.5 (fp-entry-sup ee)))
          rs)))
  (define guard-base
    (and (= grounded-th-cnt 1)
         (fl< (fp-ally-army-supply fp) 12.0) ; governor-param: release once a small army has formed
         (pair? (frame-perception-ally-workers fp))
         (car live-th-pts)))
  (define-values (local-enemy-siege-sup local-heavy-anchor-cnt close-ground-count)
    (if (not (pair? siege-locus-xy))
        (values 0.0 0 0)
        (for/fold ([es support-supply] [hc 0] [ground 0])
                  ([se (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp)
                                                      (car siege-locus-xy) (cdr siege-locus-xy) 34.0))]) ; physics: 34.0t outer siege horizon
          (define esym (fp-entry-sym se))
          (define hinc
            (if (memq esym '(immortal archon lurker-burrowed lurker-mp-burrowed
                             siege-tank siege-tank-sieged colossus liberator-ag
                             planetary-fortress bunker photon-cannon spine-crawler))
                1 0))
          (cond
            [(or (hash-ref ENDGAME-NOISE-SYMS esym #f)
                 (hash-ref SQUAD-EXCLUDED-SYMS esym #f)
                 (entry-is-hallucination? se)
                 (memq esym '(scv probe drone drone-burrowed)))
             (values es hc ground)]
            [(fp-entry-bldg? se)
             (values (fl+ es (case esym
                               [(planetary-fortress) 8.0] ; physics: PF combat supply equivalent
                               [(bunker) 7.0]             ; physics: loaded Bunker supply equivalent
                               [(photon-cannon spine-crawler pylon-overcharged) 2.5] ; physics: static fort supply equivalent
                               [(shield-battery) 1.5]     ; physics: Battery sustain supply equivalent
                               [else 0.0]))
                     (+ hc hinc) ground)]
            [else
             (values (fl+ es (flmax 0.5 (fp-entry-sup se))) (+ hc hinc) ; physics: minimum half-supply unit
                     (if (and (near-guard-base? guard-base se) (fp-entry-combat? se))
                         (add1 ground) ground))]))))
  (define non-raid-def-val
    (for/fold ([av 0.0]) ([ee (in-list eligible-entries)])
      (define s (fp-entry-sym ee))
      (define sid0 (squad-registry-owner-of reg (fp-entry-tag ee)))
      (if (and (not (recon-only-entry? ee))
               (not (hash-ref DETECTOR-OR-SUPPORT-SYMS s #f))
               (not (hash-ref ARMY-SUPPORT-NON-COMBAT-SYMS s #f))
               (not (memq sid0 '(harass-prong-a harass-prong-b recon-scout))))
          (fl+ av (flmax 25.0 (sim-unit-profile-value (lookup-sim-unit-profile s))))
          av)))
  ;; W69-P0-1: Per-base spatial breach clustering (<=20.0t per owned base) & bounded-raid detection
  (when (< frame prev-f)
    (hash-remove! v-sweep-ht 'home-peel-from-main-tags)
    (hash-remove! v-sweep-ht 'home-peel-lock-until)
    (hash-remove! v-sweep-ht 'home-peel-locked-threat-val))
  (define peeled-main-ht
    (hash-ref! v-sweep-ht 'home-peel-from-main-tags (lambda () (make-hasheqv))))
  (for ([pt (in-list (hash-keys peeled-main-ht))])
    (unless (and (hash-has-key? alive-map pt)
                 (eq? (squad-registry-owner-of reg pt) 'home-defense))
      (hash-remove! peeled-main-ht pt)))
  (define largest-breach-val
    (for/fold ([mv 0.0]) ([cl (in-list breach-clusters)])
      (flmax mv (home-breach-cluster-threat-val cl))))
  (define combined-breach-val
    (for/fold ([sv 0.0]) ([cl (in-list breach-clusters)])
      (fl+ sv (home-breach-cluster-threat-val cl))))
  (define supported-breach-val (fl+ combined-breach-val support-value))
  (define strongest-breach-val
    (if primary-breach-cluster
        (flmax largest-breach-val (fl+ (home-breach-cluster-threat-val primary-breach-cluster) support-value))
        largest-breach-val))
  (define combined-breach-fly-val
    (for/fold ([fv 0.0]) ([cl (in-list breach-clusters)])
      (fl+ fv (home-breach-cluster-air-threat-val cl))))
  (define breached-th-cnt
    (for/sum ([cl (in-list breach-clusters)])
      (define bxy (home-breach-cluster-base-xy cl))
      (if (and bxy
               (for/or ([th (in-list grounded-ally-ths-pre)])
                 (fl<= (dist2d (car bxy) (cdr bxy) (rec-x th (car home-xy)) (rec-y th (cdr home-xy))) 2.0))) ; physics: exact breached grounded TownHall match
          1 0)))
  (define unbreached-th-cnt (max 0 (- grounded-th-cnt breached-th-cnt)))
  (define-values (pre-main-val pre-peeled-main-val)
    (if (not home-breach?)
        (values 0.0 0.0)
        (for/fold ([mv 0.0] [pmv 0.0]) ([ee (in-list eligible-entries)])
          (define s (fp-entry-sym ee))
          (define t (fp-entry-tag ee))
          (define sid0 (squad-registry-owner-of reg t))
          (if (and (not (memq s '(scv probe drone drone-burrowed)))
                   (not (recon-only-entry? ee))
                   (not (hash-ref DETECTOR-OR-SUPPORT-SYMS s #f))
                   (not (hash-ref ARMY-SUPPORT-NON-COMBAT-SYMS s #f)))
              (let ([v (flmax 25.0 (sim-unit-profile-value (lookup-sim-unit-profile s)))]) ; physics: 25.0 min combat unit value
                (cond
                  [(eq? sid0 'main-army) (values (fl+ mv v) pmv)]
                  [(and (eq? sid0 'home-defense) (hash-has-key? peeled-main-ht t))
                   (values mv (fl+ pmv v))]
                  [else (values mv pmv)]))
              (values mv pmv)))))
  (define eff-pre-main-val (fl+ pre-main-val pre-peeled-main-val))
  (define breached-th-crit-hp?
    (and home-breach?
         (for/or ([th (in-list grounded-ally-ths-pre)])
           (define tx0 (rec-x th (car home-xy)))
           (define ty0 (rec-y th (cdr home-xy)))
           (and (fl< (th-hp-shield-frac th) 0.65) ; physics: <65% TownHall HP+shield under active destruction
                (for/or ([he (in-list real-home-combat-enemies)])
                  (fl<= (dist2d tx0 ty0 (rec-x he tx0) (rec-y he ty0)) 20.0)))))) ; physics: <=20.0t breached TownHall radius
  (define threatens-last-2-ths?
    (and home-breach?
         (> grounded-th-cnt 0)
         (> breached-th-cnt 0)
         (or (and (>= grounded-th-cnt 2)
                  (= unbreached-th-cnt 0) ; physics: all >=2 owned TownHalls simultaneously breached
                  (fl>= combined-breach-val 400.0)) ; pro-data: >=400v real multi-base threat
             (and (<= grounded-th-cnt 2) ; physics: <=2 total grounded TownHalls remaining
                  (or breached-th-crit-hp? ; physics: one of last 2 TownHalls <65% HP under active attack
                      (and (fl>= combined-breach-val 700.0) ; pro-data: >=700v serious push (excludes small 4-Ling / 1-Medivac drop)
                           (fl> combined-breach-val (fl* 0.28 (flmax 1.0 eff-pre-main-val))))))))) ; governor-param: >0.28x main-army push on last 2 bases
  (define enemy-home-poke-sup-pre
    (if (not home-breach?)
        0.0
        (if (null? real-home-combat-enemies)
            (exact->inexact (length home-enemies))
            (for/fold ([es support-supply]) ([he (in-list real-home-combat-enemies)])
              (define esym (rec-sym he))
              (define uh (rec-hash he))
              (define base-s
                (if (fp-entry? he)
                    (flmax 0.5 (fp-entry-sup he)) ; physics: >=0.5 min unit supply
                    (flmax 0.5 (to-fl (sc2-supply-cost esym 1) 1.0)))) ; physics: >=0.5 min unit supply
              (define cargo-s
                (if (memq esym '(medivac warp-prism warp-prism-phasing overlord-transport))
                    (to-fl (and (hash? uh) (hash-ref uh 'cargo-space-taken 0)) 0.0) ; physics: loaded drop cargo supply
                    0.0))
              (fl+ es (fl+ base-s cargo-s))))))
  (define small-outer-home-poke-10sup?
    (and home-breach?
         (not skirmish-mode?)
         (not last-th-existential-breach?)
         (not core-th-critically-breached?)
         (not core-main-th-breached-10t?)
         (not threatens-last-2-ths?)
         (fl> enemy-home-poke-sup-pre 0.0)
         (fl<= enemy-home-poke-sup-pre 10.0))) ; pro-data: <=10.0 enemy supply outer poke (<=5 Zealots / <=12 Lings / 1 Medivac)
  (define bounded-local-raid?
    (or small-outer-home-poke-10sup?
        (and home-breach?
             (pair? breach-clusters)
             (not threatens-last-2-ths?)
             (fl<= strongest-breach-val (fl* 0.45 (flmax 1.0 non-raid-def-val))) ; governor-param: <=0.45x total mobile combat value bounded raid
             (or (fl<= eff-pre-main-val 0.0)
                 (fl<= supported-breach-val (fl* 0.45 (flmax 1.0 eff-pre-main-val))))))) ; governor-param: <=0.45x main-army bounded multi-prong raid
  ;; A raid assignment can predate a push by just one observation. Count
  ;; nearby fighters in the defense before evaluating how much help to send.
  ;; Keep the same eligibility rule when choosing a new raiding group below.
  (define ground-defense-base
    (and primary-breach-cluster
         (not bounded-local-raid?)
         (not (eq? (macro-tactical-intent-posture intent) 'cheese-commit))
         (not (home-breach-cluster-flying-only? primary-breach-cluster))
         (home-breach-cluster-base-xy primary-breach-cluster)))
  (define (needed-at-breach? ee)
    (and ground-defense-base
         (not (fp-entry-air? ee))
         (ally-entry-has-gnd-dps? ee)
         (fl<= (dist2d (fp-entry-x ee) (fp-entry-y ee)
                       (car ground-defense-base) (cdr ground-defense-base))
               OWN-TERRITORY-RADIUS-TILES)))
  (define (available-raider? sid ee)
    (and (eq? sid 'harass-prong-a) (needed-at-breach? ee)))
  (define-values (pre-def-main-sup pooled-def-val-pre)
    (for/fold ([ms 0.0] [value non-raid-def-val]) ([ee (in-list eligible-entries)])
      (define s (fp-entry-sym ee))
      (define sid0 (squad-registry-owner-of reg (fp-entry-tag ee)))
      (define available? (available-raider? sid0 ee))
      (if (and (or available? (memq sid0 '(main-army home-defense)))
               (not (recon-only-entry? ee))
               (not (hash-ref DETECTOR-OR-SUPPORT-SYMS s #f))
               (not (hash-ref ARMY-SUPPORT-NON-COMBAT-SYMS s #f))
               (not (hash-has-key? leased-set (fp-entry-tag ee))))
          (values (fl+ ms (flmax 0.5 (fp-entry-sup ee)))
                  (if available?
                      (fl+ value (sim-unit-profile-value (lookup-sim-unit-profile s)))
                      value))
          (values ms value))))
  (define local-enemy-siege-val-pre
    (if (not (pair? siege-locus-xy))
        0.0
        (for/fold ([ev support-value])
                  ([se (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp)
                                                      (car siege-locus-xy) (cdr siege-locus-xy) 28.0))]) ; physics: 28.0t siege threat value radius
          (if (and (not (fp-entry-bldg? se)) (fp-entry-combat? se) (not (entry-is-hallucination? se)))
              (fl+ ev (flmax 25.0 (sim-unit-profile-value (lookup-sim-unit-profile (fp-entry-sym se)))))
              ev))))
  (define pooled-home-val-parity
    (if (fl> local-enemy-siege-val-pre 0.0)
        (fl/ (flmax 1.0 pooled-def-val-pre) local-enemy-siege-val-pre)
        9.9)) ; physics: 9.9 sentinel when 0 local enemy siege combat value visible
  ;; W55-P0-2A (#5186458): Suppress latched muster retreat ONLY on true last-TH existential breach (<=1 TH)
  ;; OR when multi-base Main-TH defense already has >=0.55x pooled value parity to hold Main!
  (define core-breach-blocks-retreat-latch?
    (or last-th-existential-breach?
        (and core-main-th-breached-10t?
             (fl>= pooled-home-val-parity DEFEND-MULTIBASE-CORE-RETREAT-PARITY))))
  (define pooled-siege-parity
    (cond
      [(not (and home-breach? (not skirmish-mode?) (not last-th-existential-breach?) (pair? siege-locus-xy)))
       9.9]
      [else
       (define sx0 (car siege-locus-xy))
       (define sy0 (cdr siege-locus-xy))
       (define vdx (fl- (car home-xy) sx0))
       (define vdy (fl- (cdr home-xy) sy0))
       (define vd (flmax 1.0 (flsqrt (fl+ (fl* vdx vdx) (fl* vdy vdy)))))
       (define form-x (fl+ sx0 (fl* 8.0 (fl/ vdx vd)))) ; physics: 8.0t cohesive pooled engagement line
       (define form-y (fl+ sy0 (fl* 8.0 (fl/ vdy vd))))
       (define pooled-allies
         (for/fold ([acc '()]) ([ee (in-list eligible-entries)])
           (define s (fp-entry-sym ee))
           (define sid0 (squad-registry-owner-of reg (fp-entry-tag ee)))
           (define uh (fp-entry-unit ee))
           (define is-mob-det? (memq s '(observer observer-siege-mode overseer overseer-siege-mode raven)))
           (if (and (hash? uh)
                    (not (recon-only-entry? ee))
                    (or is-mob-det? (not (hash-ref DETECTOR-OR-SUPPORT-SYMS s #f)))
                    (or (available-raider? sid0 ee)
                        (not (memq sid0 '(harass-prong-a harass-prong-b recon-scout)))))
               (cons (hash-set (hash-set uh 'x form-x) 'y form-y) acc)
               acc)))
       (define siege-ees
         (fp-grid-query-radius (frame-perception-enemy-all-grid fp) sx0 sy0 SIM-ENGAGE-HORIZON-TILES))
       (define siege-e-units
         (for/list ([se (in-list siege-ees)] #:when (not (fp-entry-bldg? se)))
           (fp-entry-unit se)))
       (define siege-e-bldgs
         (for/list ([se (in-list siege-ees)] #:when (fp-entry-bldg? se))
           (fp-entry-unit se)))
       (if (null? pooled-allies)
           0.0
           (sim-verdict-trade-ratio
            (simulate-squad-engagement pooled-allies (append breach-support siege-e-units)
                                       #:revealed-tags (frame-perception-revealed-tags fp)
                                       #:ally-buildings (frame-perception-ally-static-def fp)
                                       #:enemy-buildings siege-e-bldgs
                                       #:ally-upgrades ally-upgrades
                                       #:enemy-upgrades enemy-upgs
                                       #:posture 'defend-rush
                                       #:eval-x sx0
                                       #:eval-y sy0)))]))
  (define nat-spine-xy
    (let ([other-bases
           (filter (lambda (bp)
                     (fl> (dist2d (car bp) (cdr bp) (car home-xy) (cdr home-xy)) 6.0)) ; physics: >6.0t distinct owned base from Main
                   base-pts)])
      (if (null? other-bases)
          home-xy
          (argmin (lambda (bp) (dist2d (car bp) (cdr bp) (car home-xy) (cdr home-xy)))
                  other-bases))))
  (define prev-outer-regroup? (eq? (hash-ref v-sweep-ht 'outer-siege-regroup? #f) #t))
  (define outer-parity-thresh
    (if prev-outer-regroup? 0.80 0.78)) ; governor-param: 0.78x enter / 0.80x exit Lanchester parity Schmitt trigger
  (define has-distinct-nat?
    (and (>= (length base-pts) 2)
         (fl> (dist2d (car nat-spine-xy) (cdr nat-spine-xy) (car home-xy) (cdr home-xy)) 6.0))) ; physics: >=2 distinct Main/Nat bases
  (define main-unbreached-30?
    (not (for/or ([he (in-list real-home-combat-enemies)])
           (fl<= (dist2d (rec-x he (car home-xy)) (rec-y he (cdr home-xy)) (car home-xy) (cdr home-xy)) 30.0)))) ; physics: >30.0t clear of Main
  (define main-unbreached-22?
    (not (for/or ([he (in-list real-home-combat-enemies)])
           (fl<= (dist2d (rec-x he (car home-xy)) (rec-y he (cdr home-xy)) (car home-xy) (cdr home-xy)) 22.0)))) ; physics: >22.0t clear of Main
  (define safe-owned-base-cnt
    (for/sum ([bp (in-list (dedup-sweep-pts base-pts))])
      (if (for/or ([he (in-list real-home-combat-enemies)])
            (fl<= (dist2d (rec-x he (car bp)) (rec-y he (cdr bp)) (car bp) (cdr bp)) 18.0)) ; physics: 18.0t uncamped base perimeter
          0 1)))
  (define min-enemy-dist-to-nat
    (for/fold ([md 999.0]) ([he (in-list real-home-combat-enemies)])
      (flmin md (dist2d (rec-x he (car nat-spine-xy)) (rec-y he (cdr nat-spine-xy))
                        (car nat-spine-xy) (cdr nat-spine-xy)))))
  (define safe-main-nat-unbreached?
    (or (and has-distinct-nat?
             main-unbreached-30?
             (if (>= (length base-pts) 3)
                 (fl> min-enemy-dist-to-nat 16.0)   ; physics: >=3 bases with Main (>30t) and Nat (>16t) unbreached
                 (fl> min-enemy-dist-to-nat 26.0))) ; physics: 2 safe Main/Nat bases clear of >26.0t outer siege
        (and (>= (length base-pts) 3)
             (>= safe-owned-base-cnt 2) ; pro-data: >=2 safe bases remaining during outer/3rd-base camp
             main-unbreached-22?)))
  ;; W68-P0-2: Existential Main/Natural core breach predicate (bypasses universal wave-muster gate cleanly,
  ;; while outer 3rd/4th-base fights remain governed by wave-muster cohesion instead of drip-feeding!).
  (define main-nat-core-breach?
    (and home-breach?
         (or last-th-existential-breach?
             core-th-critically-breached?
             core-main-th-breached-10t?
             last-stand-breach?
             (and (pair? real-home-combat-enemies)
                  (or (not main-unbreached-22?) ; physics: <=22.0t enemy breaching Main base core
                      (and has-distinct-nat?
                           (fl<= min-enemy-dist-to-nat 16.0))))))) ; physics: <=16.0t enemy breaching Natural base core
  (define eff-outer-parity-thresh
    (if (>= local-heavy-anchor-cnt 4) 1.15 outer-parity-thresh)) ; governor-param: >=4 heavy ground/siege anchors require 56-sup ball or >=1.15x
  (define outer-siege-ball-sup-floor
    (flmax 56.0 (fl* 0.75 local-enemy-siege-sup))) ; governor-param: >=56.0 floor and >=0.75x enemy siege supply ball threshold
  (define outer-siege-regroup?
    (and home-breach?
         (not skirmish-mode?)
         (not last-stand-breach?)
         safe-main-nat-unbreached?
         (pair? siege-locus-xy)
         (fl>= local-enemy-siege-sup 12.0) ; pro-data: >=12.0 enemy siege supply (ignores 2..3-Banshee harass raids)
         (not (or (fl>= pooled-siege-parity eff-outer-parity-thresh)
                  (>= sup-used-pre 188) ; pro-data: >=188 near-maxout supply releases outer-siege regroup
                  (fl>= (fl+ pre-def-main-sup pre-reinf-sup) outer-siege-ball-sup-floor)))))
  (define home-camp-wave-floor
    (clamp-fl (fl* 0.45 local-enemy-siege-sup) 18.0 24.0)) ; pro-data: 18..24 supply counter-wave batch vs outer-base camp
  (define home-camp-counter-wave-hold?
    (and home-breach?
         (not skirmish-mode?)
         (not last-stand-breach?)
         (not outer-siege-regroup?)
         (>= safe-owned-base-cnt 2) ; pro-data: >=2 safe bases remaining
         main-unbreached-22?
         (pair? siege-locus-xy)
         (< sup-used-pre 186) ; pro-data: <186 supply room for 18..24-supply counter-wave
         (fl>= local-enemy-siege-sup 18.0) ; pro-data: >=18.0 enemy camp supply triggers counter-wave staging
         (fl< pre-reinf-sup home-camp-wave-floor)))
  ;; W47-OPEN-6: Continuous supply-ratio defensive muster guard (eliminates 1-by-1 trickle-deaths into >=2x enemy army!)
  (define prev-def-muster-hold? (eq? (hash-ref v-sweep-ht 'home-def-trickle-muster-hold? #f) #t))
  (define hd-has-leased-workers?
    (for/or ([t (in-list (squad-registry-tags-for reg 'home-defense))])
      (hash-has-key? leased-set t)))
  (define can-produce-def-cohort?
    (or (pair? (frame-perception-ally-prod-bldgs fp))
        (pair? grounded-ally-ths-pre)
        (fl>= (to-fl (frame-perception-minerals fp) 0.0) 100.0) ; physics: >=100M active production headroom
        (fl> pre-reinf-sup 0.0)))
  (define pooled-def-cohort-sup (fl+ pre-def-main-sup pre-reinf-sup))
  (define def-muster-sup-frac (if prev-def-muster-hold? 0.65 0.55)) ; governor-param: 0.55x enter / 0.65x exit cohort parity Schmitt ratio
  (define def-muster-parity-exit (if prev-def-muster-hold? 0.85 0.72)) ; governor-param: 0.72x enter / 0.85x exit sim parity
  (define home-def-trickle-muster-hold?
    (and home-breach?
         (not skirmish-mode?)
         (not bounded-local-raid?) ; W69-P0-1: never block bounded <=0.45x drop/runby interceptors behind trickle muster
         (not (eq? (macro-tactical-intent-posture intent) 'cheese-commit))
         (not (or last-th-existential-breach?
                  (and core-th-critically-breached?
                       (or (fl>= pooled-home-val-parity DEFEND-MULTIBASE-CORE-RETREAT-PARITY)
                           (and (<= grounded-th-cnt 2)
                                (fl< pooled-def-val-pre EARLY-WIPE-MIN-START-VAL))))))
         (not hd-has-leased-workers?)
         (pair? siege-locus-xy)
         (fl>= local-enemy-siege-sup 8.0) ; pro-data: >=8.0 enemy combat army threat (never delays 1..2 unit raid intercept)
         can-produce-def-cohort?
         (< sup-used-pre 186) ; pro-data: <186 supply headroom for defensive cohort pooling
         (fl< pooled-siege-parity def-muster-parity-exit)
         (fl< pooled-def-cohort-sup (fl* def-muster-sup-frac local-enemy-siege-sup))))
  (hash-set! v-sweep-ht 'outer-siege-regroup? outer-siege-regroup?)
  (hash-set! v-sweep-ht 'home-def-trickle-muster-hold? home-def-trickle-muster-hold?)
  (define ally-medivac-cnt-pre
    (for/sum ([ee (in-list eligible-entries)])
      (if (eq? (fp-entry-sym ee) 'medivac) 1 0))) ; physics: total live Medivac count
  (define pre10m-bypass-raider-window?
    (and (< frame 13440) ; pro-data: <10:00 (600s * 22.4fps = 13440f) pre-10m bypass raider window
         (not skirmish-mode?)
         (not last-stand-breach?)
         (not main-nat-core-breach?)
         (or (not home-breach?) safe-main-nat-unbreached? small-outer-home-poke-10sup?)
         (fl>= (fp-ally-army-supply fp) 18.0))) ; pro-data: >=18.0 total combat supply keeps 4..8-sup cg2 bypass raider active

  ;; Centroid and P80 spread can hide an isolated straggler. Check each
  ;; arrival at a breach and when forming or joining a vanguard.
  (define (combat-supply group)
    (for/fold ([s 0.0]) ([ee (in-list group)]
                         #:unless (hash-ref ARMY-SUPPORT-NON-COMBAT-SYMS (fp-entry-sym ee) #f))
      (fl+ s (flmax 0.5 (fp-entry-sup ee))))) ; physics: minimum unit supply quantum
  (define (arrived? ee x y [radius CONVOY-ACTIVE-COMMIT-MERGE-DIST])
    (fl<= (dist2d (fp-entry-x ee) (fp-entry-y ee) x y) radius))

  ;; W68-P0-2: Universal Outer-Base Wave-Muster Cohesion Gate (closes own-terr? <= 24t blind spot for 3rd/4th-base fights).
  ;; Hold newly produced & trailing reinforcement streams at rear-muster-anchor (outside enemy 14t range)
  ;; until EITHER supply at the breach reaches >=72% of local enemy threat OR >=70% of mobile army is grouped
  ;; within 10.0t (bounded by anti-stall timeout, bypassed ONLY on Main/Natural core breach, cheese-commit,
  ;; skirmish-mode, near-maxout >=188, or >=25m stalemate closeout).
  (when (or (< frame prev-f) (zero? prev-f))
    (hash-remove! v-sweep-ht 'outer-wave-muster-hold-since)
    (hash-remove! v-sweep-ht 'outer-wave-muster-timeout-until))
  (define outer-base-wave-muster-eligible?
    (and home-breach?
         (not skirmish-mode?)
         (not bounded-local-raid?) ; W69-P0-1: never deadlock bounded <=0.45x drop/runby interceptors behind outer-base muster
         (not main-nat-core-breach?)
         (not (memq (macro-tactical-intent-posture intent) '(cheese-build cheese-commit)))
         (not hd-has-leased-workers?)
         (not (and (>= frame UNIVERSAL-STALEMATE-CLOSEOUT-START-FRAME)
                   (fl>= (fp-ally-army-supply fp) UNIVERSAL-STALEMATE-CLOSEOUT-MIN-SUPPLY)))
         (< sup-used-pre 188) ; governor-param: <188/200 supply universal wave-muster gate
         (pair? siege-locus-xy)
         (fl>= local-enemy-siege-sup WAVE-MUSTER-MIN-ENEMY-SUP)))
  (define-values (outer-base-wave-muster-hold? outer-local-front-parity outer-grouped-10t-frac)
    (if (not outer-base-wave-muster-eligible?)
        (begin
          (hash-remove! v-sweep-ht 'outer-wave-muster-hold-since)
          (values #f 1.0 1.0))
        (let* ([outer-mob-ents
                (filter (lambda (ee)
                          (define s (fp-entry-sym ee))
                          (define sid0 (squad-registry-owner-of reg (fp-entry-tag ee)))
                          (and (or (not sid0) (memq sid0 '(main-army home-defense reinforce-staging)))
                               (not (recon-only-entry? ee))
                               (not (hash-ref DETECTOR-OR-SUPPORT-SYMS s #f))
                               (not (hash-ref ARMY-SUPPORT-NON-COMBAT-SYMS s #f))
                               (not (hash-has-key? leased-set (fp-entry-tag ee)))
                               (not (memq s '(scv probe drone drone-burrowed
                                              siege-tank-sieged lurker-burrowed lurker-mp-burrowed liberator-ag)))))
                        eligible-entries)]
               [outer-mob-sup
                (for/fold ([ms 0.0]) ([ee (in-list outer-mob-ents)])
                  (fl+ ms (flmax 0.5 (fp-entry-sup ee))))]) ; physics: >=0.5 minimum unit supply quantum
          (if (fl< outer-mob-sup 4.0) ; pro-data: <4.0 mobile combat supply defers to home-def-trickle-muster-hold?
              (begin
                (hash-remove! v-sweep-ht 'outer-wave-muster-hold-since)
                (values #f 0.0 1.0))
              (let*-values ([(omcx omcy _osup _osp)
                             (entries-centroid-and-supply outer-mob-ents (car home-xy) (cdr home-xy))]
                            [(ovgx ovgy _ovsup)
                             (compute-vanguard-locus-and-supply outer-mob-ents
                                                                (car siege-locus-xy) (cdr siege-locus-xy)
                                                                omcx omcy WAVE-MUSTER-COHESION-RADIUS)]
                            [(grouped-sup arrived-sup)
                             (for/fold ([grouped 0.0] [ready 0.0]) ([ae (in-list outer-mob-ents)])
                               (define usup (flmax 0.5 (fp-entry-sup ae)))
                               ;; Count the same fighters at the center and front.
                               (values (if (and (arrived? ae omcx omcy WAVE-MUSTER-COHESION-RADIUS)
                                                (arrived? ae ovgx ovgy WAVE-MUSTER-COHESION-RADIUS))
                                           (fl+ grouped usup) grouped)
                                       (if (arrived? ae (car siege-locus-xy) (cdr siege-locus-xy)
                                                     WAVE-MUSTER-COHESION-RADIUS)
                                           (fl+ ready usup) ready)))])
                (define grp-frac (fl/ grouped-sup outer-mob-sup))
                ;; Grouping permits a joint approach. Only members near
                ;; the attack can justify an early release on strength.
                (define loc-parity
                  (fl/ arrived-sup (flmax 1.0 local-enemy-siege-sup)))
                (define raw-hold?
                  (and (fl< loc-parity WAVE-MUSTER-LOCAL-PARITY-MIN)
                       (fl< grp-frac WAVE-MUSTER-COHESION-FRAC-MIN)))
                (define to-until (hash-ref v-sweep-ht 'outer-wave-muster-timeout-until -9999))
                (define h-since (hash-ref v-sweep-ht 'outer-wave-muster-hold-since #f))
                (cond
                  [(not raw-hold?)
                   (hash-remove! v-sweep-ht 'outer-wave-muster-hold-since)
                   (values #f loc-parity grp-frac)]
                  [(<= frame to-until)
                   (values #f loc-parity grp-frac)]
                  [else
                   (define eff-since
                     (if (and (exact-integer? h-since) (<= h-since frame) (<= (- frame h-since) 180)) ; governor-param: 180f stale-timer reset guard
                         h-since
                         (begin
                           (hash-set! v-sweep-ht 'outer-wave-muster-hold-since frame)
                           frame)))
                   (if (>= (- frame eff-since) WAVE-MUSTER-MAX-WAIT-FRAMES)
                       (begin
                         (hash-remove! v-sweep-ht 'outer-wave-muster-hold-since)
                         (hash-set! v-sweep-ht 'outer-wave-muster-timeout-until
                                    (+ frame WAVE-MUSTER-COOLDOWN-FRAMES))
                         (values #f loc-parity grp-frac))
                       (values #t loc-parity grp-frac))]))))))
  (void outer-grouped-10t-frac)
  (hash-set! v-sweep-ht 'outer-base-wave-muster-hold? outer-base-wave-muster-hold?)

  ;; On-Base (own-terr? = #t) >=4..5-Siege-Tank Synchronized Break:
  ;; Extend rear-muster cohort wait (bounded by 4.0s / 90f max timeout) to on-base sieges (including Natural approach
  ;; when TownHall HP >= 45%) when >=4..5 sieged enemy Tanks are entrenched and immediate local vanguard parity < 0.75x,
  ;; eliminating single-file trickles and engaging in a synchronized 2-wing concave!
  (when (or (< frame prev-f) (zero? prev-f))
    (hash-remove! v-sweep-ht 'onbase-tank-sync-hold-since)
    (hash-remove! v-sweep-ht 'onbase-tank-sync-timeout-until))
  (define onbase-sieged-tank-cnt
    (if (not (and home-breach? (pair? siege-locus-xy)))
        0
        (let ([seen-tk (make-hasheqv)]
              [sx0 (car siege-locus-xy)]
              [sy0 (cdr siege-locus-xy)])
          (for/fold ([cnt 0])
                    ([ee (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp) sx0 sy0 26.0))]) ; physics: 26.0t entrenched Tank-siege cluster scan
            (define et (fp-entry-tag ee))
            (if (and (eq? (fp-entry-sym ee) 'siege-tank-sieged)
                     (not (entry-is-hallucination? ee))
                     (not (and (> et 0) (hash-has-key? seen-tk et))))
                (begin
                  (when (> et 0) (hash-set! seen-tk et #t))
                  (+ cnt 1))
                cnt)))))
  (define threatened-th-min-hp-frac
    (if (not (and home-breach? (pair? grounded-ally-ths-pre)))
        1.0
        (for/fold ([min-f 1.0]) ([th (in-list grounded-ally-ths-pre)])
          (define bh (if (fp-entry? th) (fp-entry-unit th) th))
          (if (not (hash? bh))
              min-f
              (let ([bx (rec-x bh -999.0)]
                    [by (rec-y bh -999.0)])
                (define threatened-18?
                  (or (and (pair? siege-locus-xy)
                           (fl<= (dist2d bx by (car siege-locus-xy) (cdr siege-locus-xy)) 18.0)) ; physics: <=18.0t TownHall under Tank siege
                      (for/or ([he (in-list real-home-combat-enemies)])
                        (fl<= (dist2d bx by (rec-x he -999.0) (rec-y he -999.0)) 18.0)))) ; physics: <=18.0t enemy combat unit near TownHall
                (if (not threatened-18?)
                    min-f
                    (flmin min-f (th-hp-shield-frac th))))))))
  (define onbase-tank-sync-muster-eligible?
    (and home-breach?
         (not skirmish-mode?)
         (not last-th-existential-breach?)
         (not core-main-th-breached-10t?)
         (>= onbase-sieged-tank-cnt ONBASE-TANK-SYNC-MIN-TANKS)
         (fl>= threatened-th-min-hp-frac ONBASE-TANK-SYNC-TH-SAVE-FRAC)
         (not (memq (macro-tactical-intent-posture intent) '(cheese-build cheese-commit)))
         (not hd-has-leased-workers?)
         (< sup-used-pre 188) ; governor-param: <188/200 supply on-base Tank wave-muster gate
         (pair? siege-locus-xy)))
  (define-values (onbase-tank-sync-muster-hold? onbase-tank-vg-parity)
    (if (not onbase-tank-sync-muster-eligible?)
        (begin
          (hash-remove! v-sweep-ht 'onbase-tank-sync-hold-since)
          (values #f 1.0))
        (let* ([sx0 (car siege-locus-xy)]
               [sy0 (cdr siege-locus-xy)]
               [local-tk-e-val
                (for/fold ([ev 0.0])
                          ([ee (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp) sx0 sy0 26.0))]) ; physics: 26.0t Tank-siege enemy value scan
                  (if (and (not (fp-entry-bldg? ee))
                           (fp-entry-combat? ee)
                           (not (entry-is-hallucination? ee)))
                      (fl+ ev (sim-unit-profile-value (lookup-sim-unit-profile (fp-entry-sym ee))))
                      ev))]
               [def-mob-ents
                (filter (lambda (ee)
                          (define s (fp-entry-sym ee))
                          (define sid0 (squad-registry-owner-of reg (fp-entry-tag ee)))
                          (and (or (not sid0) (memq sid0 '(main-army home-defense reinforce-staging)))
                               (not (recon-only-entry? ee))
                               (not (hash-ref DETECTOR-OR-SUPPORT-SYMS s #f))
                               (not (hash-ref ARMY-SUPPORT-NON-COMBAT-SYMS s #f))
                               (not (hash-has-key? leased-set (fp-entry-tag ee)))
                               (not (memq s '(scv probe drone drone-burrowed)))))
                        eligible-entries)]
               [def-mob-sup
                (for/fold ([ms 0.0]) ([ee (in-list def-mob-ents)])
                  (fl+ ms (flmax 0.5 (fp-entry-sup ee))))]) ; physics: >=0.5 minimum unit supply quantum
          (if (null? def-mob-ents)
              (begin
                (hash-remove! v-sweep-ht 'onbase-tank-sync-hold-since)
                (values #f 0.0))
              (let*-values ([(dmcx dmcy _dsup _dsp)
                             (entries-centroid-and-supply def-mob-ents (car home-xy) (cdr home-xy))]
                            [(dvgx dvgy _dvsup)
                             ;; Locate and price the front over the same radius. A second
                             ;; group behind the front must not drag the center back to itself.
                             (compute-vanguard-locus-and-supply def-mob-ents sx0 sy0 dmcx dmcy
                                                                WAVE-MUSTER-COHESION-RADIUS)]
                            [(vg10-val in10-cx-sup in10-vg-sup)
                             (for/fold ([vv 0.0] [cs 0.0] [vs 0.0]) ([ae (in-list def-mob-ents)])
                               (define usup (flmax 0.5 (fp-entry-sup ae)))
                               (define uval (sim-unit-profile-value (lookup-sim-unit-profile (fp-entry-sym ae))))
                               (define ax0 (fp-entry-x ae))
                               (define ay0 (fp-entry-y ae))
                               (define in-vg? (fl<= (dist2d ax0 ay0 dvgx dvgy) WAVE-MUSTER-COHESION-RADIUS))
                               (define in-cx? (fl<= (dist2d ax0 ay0 dmcx dmcy) WAVE-MUSTER-COHESION-RADIUS))
                               (values (if in-vg? (fl+ vv uval) vv)
                                       (if in-cx? (fl+ cs usup) cs)
                                       (if in-vg? (fl+ vs usup) vs)))])
                (define vg-parity (fl/ vg10-val (flmax 1.0 local-tk-e-val)))
                (define grp-frac
                  (flmin (fl/ in10-cx-sup (flmax 1.0 def-mob-sup))
                         (fl/ in10-vg-sup (flmax 1.0 def-mob-sup))))
                (define raw-tk-hold?
                  (and (fl< vg-parity ONBASE-TANK-SYNC-PARITY-MIN)
                       (or (fl< grp-frac ONBASE-TANK-SYNC-COHESION-MIN)
                           (fl< def-mob-sup 10.0) ; pro-data: <10.0 mobile supply waits up to 4.0s for next production cycle
                           (fl> pre-reinf-sup 0.0))))
                (define tk-to-until (hash-ref v-sweep-ht 'onbase-tank-sync-timeout-until -9999))
                (define tk-since (hash-ref v-sweep-ht 'onbase-tank-sync-hold-since #f))
                (cond
                  [(not raw-tk-hold?)
                   (hash-remove! v-sweep-ht 'onbase-tank-sync-hold-since)
                   (values #f vg-parity)]
                  [(<= frame tk-to-until)
                   (values #f vg-parity)]
                  [else
                   (define eff-since
                     (if (and (exact-integer? tk-since) (<= tk-since frame) (<= (- frame tk-since) 180)) ; governor-param: 180f stale-timer reset guard
                         tk-since
                         (begin
                           (hash-set! v-sweep-ht 'onbase-tank-sync-hold-since frame)
                           frame)))
                   (if (>= (- frame eff-since) ONBASE-TANK-SYNC-MAX-WAIT-FRAMES)
                       (begin
                         (hash-remove! v-sweep-ht 'onbase-tank-sync-hold-since)
                         (hash-set! v-sweep-ht 'onbase-tank-sync-timeout-until
                                    (+ frame SIEGE-REGROUP-COOLDOWN-FRAMES))
                         (values #f vg-parity))
                       (values #t vg-parity))]))))))
  (define onbase-tank-sync-concave?
    (and home-breach?
         (>= onbase-sieged-tank-cnt ONBASE-TANK-SYNC-MIN-TANKS)
         (not onbase-tank-sync-muster-hold?)))
  (hash-set! v-sweep-ht 'onbase-tank-sync-muster-hold? onbase-tank-sync-muster-hold?)
  (hash-set! v-sweep-ht 'onbase-tank-sync-concave? onbase-tank-sync-concave?)

  ;; 2b. Assign new or role-constrained units
  (define total-combat-sup (flmax 1.0 (fp-ally-army-supply fp)))
  (define has-non-harass-core?
    (for/or ([ee (in-list eligible-entries)])
      (define s (fp-entry-sym ee))
      (and (not (recon-only-entry? ee))
           (not (hash-ref DETECTOR-OR-SUPPORT-SYMS s #f))
           (not (hash-ref HARASS-CANDIDATE-SYMS s #f))
           (not (memq s '(scv probe drone medivac warp-prism warp-prism-phasing overlord-transport))))))
  (define total-harass-cand-cnt
    (for/sum ([ee (in-list eligible-entries)])
      (if (and (not (recon-only-entry? ee)) (hash-ref HARASS-CANDIDATE-SYMS (fp-entry-sym ee) #f)) 1 0)))
  (define cur-harass-sup 0.0)
  (define raid-member #f)
  (for ([(t sid) (in-hash (squad-registry-tag-owner reg))])
    (when (or (eq? sid 'harass-prong-a) (eq? sid 'harass-prong-b))
      (define ee (hash-ref alive-map t #f))
      (when (and ee (eq? sid 'harass-prong-a)
                 (or (not raid-member) (< t (fp-entry-tag raid-member))))
        (set! raid-member ee))
      (when ee (set! cur-harass-sup (fl+ cur-harass-sup (fp-entry-sup ee))))))

  (define home-has-stealth-threat?
    (for/or ([he (in-list home-enemies)])
      (define s (rec-sym he))
      (memq s '(ghost dark-templar banshee lurker lurker-burrowed widow-mine-burrowed roach-burrowed observer))))
  ;; W62-P1-4A (#5187477): Detect confirmed mobile cloak (GhostAcademy / PersonalCloaking / >=3 Ghosts / >=2 DTs or Banshees)
  (define confirmed-mobile-cloak?
    (and (memq (frame-perception-race fp) '(Protoss protoss))
         (let* ([sum-mc (cond [(opponent-world-summary? owm) owm]
                              [(opponent-world-model? owm) (opponent-world-model-last-summary owm)]
                              [else #f])]
                [kb-mc (if sum-mc (opponent-world-summary-known-bldg-counts sum-mc) (hasheq))]
                [ku-mc (if sum-mc (opponent-world-summary-known-unit-counts sum-mc) (hasheq))]
                [cal-mc (if owm (owm-calibrated-unit-counts owm) (hasheq))]
                [eg-mc (frame-perception-enemy-all-grid fp)]
                [ev-mc (spatial-grid-entries eg-mc)])
           (define-values (vis-gh vis-dt vis-bn vis-ga?)
             (for/fold ([gh 0] [dt 0] [bn 0] [ga? #f]) ([i (in-range (spatial-grid-count eg-mc))])
               (case (fp-entry-sym (vector-ref ev-mc i))
                 [(ghost) (values (+ gh 1) dt bn ga?)]
                 [(dark-templar) (values gh (+ dt 1) bn ga?)]
                 [(banshee) (values gh dt (+ bn 1) ga?)]
                 [(ghost-academy) (values gh dt bn #t)]
                 [else (values gh dt bn ga?)])))
           (define owm-ga?
             (or (> (hash-ref kb-mc 'ghost-academy 0) 0)
                 (and (opponent-world-model? owm)
                      (for/or ([rec (in-hash-values (opponent-world-model-known-bldgs owm))])
                        (eq? (tracked-enemy-bldg-canon-type rec) 'ghost-academy)))))
           (define gh-cnt (max vis-gh (hash-ref ku-mc 'ghost 0) (hash-ref cal-mc 'ghost 0)))
           (define dt-cnt (max vis-dt (hash-ref ku-mc 'dark-templar 0) (hash-ref cal-mc 'dark-templar 0)))
           (define bn-cnt (max vis-bn (hash-ref ku-mc 'banshee 0) (hash-ref cal-mc 'banshee 0)))
           (or vis-ga? owm-ga?
               (and (memq 'personal-cloaking enemy-upgs) #t)
               (>= gh-cnt 3) ; pro-data: >=3 enemy Ghosts confirms mobile Ghost cloak harassment
               (>= dt-cnt 2) ; pro-data: >=2 enemy Dark Templars confirms multi-prong DT cloak harassment
               (>= bn-cnt 2))))) ; pro-data: >=2 enemy Banshees confirms multi-base cloak harass
  (define assigned-home-det? #f)
  (define keep-det-cnt (if (and home-breach? home-has-stealth-threat?) 2 1)) ; governor-param: keep #1 behind main-army (+1 home stealth)
  (define (det-sort-key t)
    (if (eq? (squad-registry-owner-of reg t) 'detectors-support) (- t 1000000000) t))
  (define obs-tags-sorted
    (sort (for/list ([ee (in-list eligible-entries)]
                     #:when (and (not (recon-only-entry? ee))
                                 (memq (fp-entry-sym ee) '(observer observer-siege-mode))))
            (fp-entry-tag ee))
          < #:key det-sort-key))
  (define ovsr-tags-sorted
    (sort (for/list ([ee (in-list eligible-entries)]
                     #:when (and (not (recon-only-entry? ee))
                                 (memq (fp-entry-sym ee) '(overseer overseer-siege-mode))))
            (fp-entry-tag ee))
          < #:key det-sort-key))
  (define reaper-tags-sorted
    (sort (for/list ([ee (in-list eligible-entries)]
                     #:when (and (not (recon-only-entry? ee)) (eq? (fp-entry-sym ee) 'reaper)))
            (fp-entry-tag ee))
          <))
  ;; W49-OPEN-3 & W57-P1-5: Track continuous zero-visible-real-enemy AND >=5.0x overwhelming-army (<12 vis enemy sup) duration
  (when (< frame prev-f)
    (hash-remove! *squad-dispatch-telemetry-ht* reg)
    (for ([k (in-list '(zero-vis-enemy-since overwhelming-sweep-since winning-sweep-cur-pt winning-sweep-cur-since
                        winning-sweep-visited-ht winning-sweep-epoch offensive-rally-muster-hold?
                        offbase-drip-hold-since offbase-drip-timeout-until
                        main-stage-stall-since stalemate-closeout-active-until))])
      (hash-remove! v-sweep-ht k)))
  (define any-vis-real-enemy?
    (let* ([eg0 (frame-perception-enemy-all-grid fp)]
           [ev0 (spatial-grid-entries eg0)])
      (for/or ([i (in-range (spatial-grid-count eg0))])
        (define ee (vector-ref ev0 i))
        (and (not (hash-ref ENDGAME-NOISE-SYMS (fp-entry-sym ee) #f))
             (not (entry-is-fog-snapshot? ee))))))
  ;; Include support casters even if a detector is assigned to another squad.
  (define caster-key
    (for/fold ([key '()]) ([u (in-list (frame-perception-ally-spellcasters fp))])
      (add-caster-energy-key key u)))
  (define-values (vis-enemy-combat-sup vis-enemy-combat-val vis-enemy-mobile-sup vis-enemy-mobile-val)
    (let* ([eg0 (frame-perception-enemy-all-grid fp)]
           [ev0 (spatial-grid-entries eg0)])
      (for/fold ([esup 0.0] [eval0 0.0] [msup 0.0] [mval 0.0] [balance 0]
                 #:result
                 (let ([v (excess-interceptor-value balance)]
                       [sup (fl* 0.5 (exact->inexact (max 0 balance)))]) ; physics: minimum threat supply
                   (values (fl+ esup sup) (fl+ eval0 v) (fl+ msup sup) (fl+ mval v))))
                ([i (in-range (spatial-grid-count eg0))])
        (define ee (vector-ref ev0 i))
        (define esym (fp-entry-sym ee))
        (define bldg? (fp-entry-bldg? ee))
        (set! caster-key (add-caster-energy-key caster-key ee))
        (if (and (not (hash-ref ENDGAME-NOISE-SYMS esym #f))
                 (not (entry-is-fog-snapshot? ee))
                 (not (entry-is-hallucination? ee))
                 (not (memq esym '(scv probe drone drone-burrowed)))
                 (not (entry-unloaded-weaponless-transport-or-detector? ee))
                 (or (not bldg?)
                     (memq esym '(bunker planetary-fortress photon-cannon spine-crawler
                                  spore-crawler missile-turret auto-turret))))
            (let ()
              (define-values (base next) (add-force-member 0.0 balance (lookup-sim-unit-profile esym)))
              (define cargo
                (if (and (not bldg?) (hash-ref WEAPONLESS-TRANSPORT-SYMS esym #f))
                    (entry-transport-cargo-space ee)
                    0.0))
              (define usup
                (cond
                  [(eq? esym 'interceptor) 0.0]
                  [bldg? 2.0] ; physics: static defense supply equivalent
                  [else (flmax cargo (flmax 0.5 (fp-entry-sup ee)))])) ; physics: minimum threat supply
              (define uval (fl+ base (fl* 50.0 cargo))) ; physics: value per loaded cargo slot
              (values (fl+ esup usup) (fl+ eval0 uval)
                      (if bldg? msup (fl+ msup usup))
                      (if bldg? mval (fl+ mval uval))
                      next))
            (values esup eval0 msup mval balance)))))
  (define zero-vis-enemy-frames
    (cond
      [(or any-vis-real-enemy? home-breach? skirmish-mode?)
       (hash-remove! v-sweep-ht 'zero-vis-enemy-since)
       0]
      [else
       (unless (hash-has-key? v-sweep-ht 'zero-vis-enemy-since)
         (hash-set! v-sweep-ht 'zero-vis-enemy-since frame))
       (max 0 (- frame (hash-ref v-sweep-ht 'zero-vis-enemy-since frame)))]))
  (define ally-army-sup-sweep
    (flmax total-combat-sup (fp-ally-army-supply fp)))
  (define ally-army-val-sweep
    (flmax (fl* ally-army-sup-sweep 62.5) (fp-ally-army-val fp))) ; physics: 62.5 res/supply army value floor
  (define enemy-active-bases-sweep
    (let* ([vis-ths (filter (lambda (ee) (not (entry-is-fog-snapshot? ee)))
                            (fp-all-enemy-townhall-entries fp))]
           [vis-cnt (length vis-ths)]
           [th-syms '(nexus command-center command-center-flying orbital-command orbital-command-flying
                      planetary-fortress hatchery lair hive)]
           [owm-cnt
            (cond
              [(opponent-world-model? owm)
               (define b-cnt
                 (for/sum ([rec (in-hash-values (opponent-world-model-known-bldgs owm))])
                   (if (and (memq (tracked-enemy-bldg-canon-type rec) th-syms)
                            (not (sweep-pad-cleared? v-sweep-ht (tracked-enemy-bldg-x rec) (tracked-enemy-bldg-y rec) frame)))
                       1 0)))
               (define p-cnt
                 (for/sum ([p (in-list (opponent-world-model-pads owm))])
                   (if (and (eq? (pad-belief-entry-state p) 'confirmed-base)
                            (not (sweep-pad-cleared? v-sweep-ht (pad-belief-entry-x p) (pad-belief-entry-y p) frame)))
                       1 0)))
               (define strict-cnt (max b-cnt p-cnt))
               (if (or (> strict-cnt 0) (opponent-world-model-pads-initialized? owm))
                   strict-cnt
                   (owm-tactical-context-confirmed-bases owm-ctx))]
              [(opponent-world-summary? owm)
               (opponent-world-summary-confirmed-bases owm)]
              [else 0])])
      (max vis-cnt owm-cnt)))
  ;; W59-P0-1C: Past 20:00 (26880f) vs <=1 active enemy base, lower closeout sweep ratio from 5.0x to 3.0x
  ;; W60-P1-4A (#5189593): Past 28:00 (37632f), unlock 3.0x multi-base closeout sweep regardless of enemy
  ;; base count whenever enemy mobile combat force is exhausted (<12.0 mobile sup OR <=1500.0 mobile val).
  (define late-1base-closeout-sweep?
    (and (>= frame 26880) ; pro-data: >=20:00 (26880f) late-game 1-base closeout sweep horizon
         (<= enemy-active-bases-sweep 1))) ; pro-data: <=1 active enemy base remaining
  (define late-multibase-closeout-sweep?
    (and (>= frame 37632) ; pro-data: >=28:00 (37632f) late-game multi-base closeout sweep horizon (#5189593)
         (or (fl< vis-enemy-mobile-sup 12.0) ; pro-data: <12.0 visible mobile enemy combat supply (mined-out Cannon turtle)
             (fl<= vis-enemy-mobile-val 1500.0)))) ; pro-data: <=1500.0 visible mobile enemy combat value
  (define eff-overwhelming-ratio
    (if (or late-1base-closeout-sweep? late-multibase-closeout-sweep?) 3.0 5.0)) ; governor-param: >=3.0x past 20:00 vs <=1-base or >=28:00 multi-base turtle, else >=5.0x
  ;; W63-P1-3 (#5188634): Static defense structures (MissileTurret/PhotonCannon/SpineCrawler/SporeCrawler/empty Bunker)
  ;; when vis-enemy-mobile-sup < 6.0 must NEVER reset overwhelming-sweep-frames or stall winning closeout!
  (define static-only-enemy-vis?
    (and (>= frame 26880) ; pro-data: >=20:00 (26880f) late-game closeout horizon prevents premature early/midgame sweep
         (fl< vis-enemy-mobile-sup 6.0) ; pro-data: <6.0 visible mobile enemy combat supply (static structures/Turrets only)
         (not (let* ([eg-sb (frame-perception-enemy-all-grid fp)]
                     [ev-sb (spatial-grid-entries eg-sb)])
                (for/or ([i (in-range (spatial-grid-count eg-sb))])
                  (define ee (vector-ref ev-sb i))
                  (define uh (fp-entry-unit ee))
                  (and (eq? (fp-entry-sym ee) 'bunker)
                       (not (entry-is-fog-snapshot? ee))
                       (hash? uh)
                       (fl> (to-fl (hash-ref uh 'cargo-space-taken 0) 0.0) 0.0))))))) ; physics: loaded Bunker holds mobile garrison
  (define eff-sweep-enemy-val
    (if static-only-enemy-vis?
        (flmax 100.0 vis-enemy-mobile-val) ; physics: static turrets/structures excluded from mobile army ratio when mobile sup < 6.0
        (flmax 100.0 vis-enemy-combat-val))) ; physics: weaponless-transport-excluded armed visible combat value
  (define overwhelming-no-major-engage-now?
    (and (not skirmish-mode?)
         (not home-breach?)
         (or (fl>= ally-army-sup-sweep WINNING-SWEEP-MIN-ARMY-SUP) ; pro-data: >=80.0 allied combat supply
             (and (>= frame 37632) ; pro-data: >=28:00 late-game closeout floor
                  static-only-enemy-vis?
                  (fl>= ally-army-sup-sweep 60.0))) ; pro-data: >=60.0 allied combat supply vs 0 mobile enemy army
         (or (fl< vis-enemy-combat-sup 12.0) ; pro-data: <12.0 visible enemy combat supply ignores stray unit
             static-only-enemy-vis? ; pro-data: <6.0 visible mobile enemy supply (static structures/Turrets only)
             late-1base-closeout-sweep? ; pro-data: <=1-base enemy turtled past 20:00 unlocks 3.0x closeout sweep
             late-multibase-closeout-sweep?) ; pro-data: >=28:00 multi-base turtle (<12 mobile sup or <=1500 mobile val) unlocks 3.0x sweep
         (fl>= ally-army-val-sweep
               (fl* eff-overwhelming-ratio eff-sweep-enemy-val)))) ; governor-param: >=3.0x/5.0x overwhelming army ratio
  (define overwhelming-sweep-frames
    (cond
      [overwhelming-no-major-engage-now?
       (unless (hash-has-key? v-sweep-ht 'overwhelming-sweep-since)
         (hash-set! v-sweep-ht 'overwhelming-sweep-since frame))
       (max 0 (- frame (hash-ref v-sweep-ht 'overwhelming-sweep-since frame)))]
      [(and (not skirmish-mode?)
            (not home-breach?)
            static-only-enemy-vis?
            (fl>= ally-army-sup-sweep 60.0) ; pro-data: >=60.0 supply preserves sweep counter when only static structures visible
            (hash-has-key? v-sweep-ht 'overwhelming-sweep-since))
       (max 0 (- frame (hash-ref v-sweep-ht 'overwhelming-sweep-since frame)))]
      [else
       (hash-remove! v-sweep-ht 'overwhelming-sweep-since)
       0]))
  (define est-win-prob-sweep
    (let* ([av ally-army-val-sweep]
           [ev (flmax (if static-only-enemy-vis? vis-enemy-mobile-val vis-enemy-combat-val)
                      (owm-tactical-context-believed-army-val owm-ctx))])
      (fl/ av (flmax 1.0 (fl+ av (flmax 150.0 ev)))))) ; physics: win-prob proxy av / (av + max(150, ev))
  (define late-zero-mobile-closeout?
    (and (not skirmish-mode?)
         (not home-breach?)
         (>= frame 37632) ; pro-data: >=28:00 (37632f) late-game decisive closeout horizon (#5188634)
         (fl>= ally-army-sup-sweep 60.0) ; pro-data: >=60.0 allied combat supply decisive closeout floor
         static-only-enemy-vis?
         (fl>= est-win-prob-sweep 0.90))) ; governor-param: >=0.90 win probability unlocks direct structure closeout
  (define winning-endgame-ahead?
    (or (fl>= ally-army-sup-sweep WINNING-SWEEP-MIN-ARMY-SUP)
        (and (fl>= ally-army-sup-sweep 36.0) ; pro-data: >=36.0 army supply floor for win-prob sweep
             (fl>= est-win-prob-sweep WINNING-SWEEP-MIN-WIN-PROB))))
  (define winning-endgame-sweep-active?
    (and (not skirmish-mode?)
         (not home-breach?)
         (or (and (not any-vis-real-enemy?)
                  winning-endgame-ahead?
                  (>= zero-vis-enemy-frames WINNING-SWEEP-ZERO-VIS-FRAMES))
             (and overwhelming-no-major-engage-now?
                  (>= overwhelming-sweep-frames WINNING-SWEEP-ZERO-VIS-FRAMES))
             (and late-zero-mobile-closeout?
                  (>= overwhelming-sweep-frames WINNING-SWEEP-ZERO-VIS-FRAMES)))))
  (define erace
    (cond
      [(opponent-world-model? owm)
       (define r (opponent-world-model-enemy-race owm))
       (if (memq r '(Zerg Terran Protoss)) r 'Unknown)]
      [(opponent-world-summary? owm)
       (define r (opponent-world-summary-enemy-race owm))
       (if (memq r '(Zerg Terran Protoss)) r 'Unknown)]
      [else 'Unknown]))

  (define sweep-ready?
    (or winning-endgame-sweep-active?
        (endgame-air-corner-sweep-active? reg fp intent owm base-pts frame)))
  (define vis-fly-bldg-xy
    (and sweep-ready?
         (let* ([grid (frame-perception-enemy-all-grid fp)]
                [entries (spatial-grid-entries grid)])
           (for/or ([i (in-range (spatial-grid-count grid))])
             (define ee (vector-ref entries i))
             (and (or (entry-is-flying-enemy-bldg? ee)
                      (hash-has-key? AIR-FLYING-BLDG-SYMS (fp-entry-sym ee)))
                  (cons (fp-entry-x ee) (fp-entry-y ee)))))))
  ;; Only Terran buildings can lift. Keep the fleet on the ground objectives
  ;; against Zerg and Protoss, but trust a sighting over a stale race estimate.
  (define air-corner-sweep-active?
    (and sweep-ready?
         (or (not (memq erace '(Zerg Protoss))) (pair? vis-fly-bldg-xy))))
  (when (and air-corner-sweep-active? (not winning-endgame-sweep-active?))
    (hash-remove! v-sweep-ht 'enemy-static-aa-det-confirmed?))
  (define static-aa-det-confirmed?
    (and (not air-corner-sweep-active?)
         (enemy-static-aa-detection-confirmed? reg fp owm)))
  (define (reg-owm-bldgs-staleness-sec owm0 f0)
    (define s0 (if owm0 (to-fl (owm-enemy-production-staleness-sec owm0 f0) 0.0) 0.0))
    (cond
      [(fl> s0 0.0) s0]
      [(and (opponent-world-model? owm0) (> (hash-count (opponent-world-model-known-bldgs owm0)) 0))
       (define last-b
         (for/fold ([best -9999]) ([rec (in-hash-values (opponent-world-model-known-bldgs owm0))])
           (max best (tracked-enemy-bldg-last-seen-frame rec))))
       (if (>= last-b 0)
           (fl/ (exact->inexact (max 0 (- f0 last-b))) 22.4) ; physics: 22.4 Faster loops/sec
           0.0)]
      [else 0.0]))
  (define owm-stale-sec-for-recon
    (flmax (to-fl (hash-ref v-sweep-ht 'max-pad-stale-sec 0.0) 0.0)
           (reg-owm-bldgs-staleness-sec owm frame)
           (if (and (or (opponent-world-model? owm) (opponent-world-summary? owm))
                    (> (owm-stale-ring-pad-count owm frame #:min-stale-frames 1681) 0)) ; pro-data: >75.0s (1681f) stale pad
               76.0 ; pro-data: >75.0s stale ring pad sentinel
               0.0)))
  (define outer-recon-stale-75s?
    (fl> owm-stale-sec-for-recon 75.0)) ; pro-data: >75.0s OWM enemy staleness enables outer 3rd/4th pad recon
  (define extra-recon-set (make-hasheqv))
  (define active-cloaked-contact?
    (pair? (frame-perception-enemy-cloaked-or-burrowed fp)))
  ;; Release Observer #2+ / Overseer #2+ to outer-path / map-spread watch positions (Pro 62% spread)
  ;; without blocking solely because enemy combat units exist (guard only active unaddressed cloak!)
  (define outer-map-watch-ok?
    (and (not active-cloaked-contact?)
         (or outer-recon-stale-75s?
             (and owm (fl>= owm-stale-sec-for-recon 25.0)) ; pro-data: >=25.0s OWM age dispatches Obs/Ovsr #2+ to outer watch paths
             (and owm (>= frame 5376))))) ; pro-data: >=4:00 (5376f) midgame OWM map-spread watch
  (define (det-tag-clear-of-local-aa? t)
    (define ee0 (hash-ref alive-map t #f))
    (or (not ee0)
        (let ([aa-rad (if (memq (fp-entry-sym ee0) '(observer observer-siege-mode))
                          14.0 ; physics: 14.0t actual air-AA/Tempest threat envelope for permanently cloaked Observer
                          24.0)]) ; physics: 24.0t air-AA/Mine threat screen for uncloaked Overseer
          (not (fp-grid-ormap-within
                (frame-perception-enemy-all-grid fp) (fp-entry-x ee0) (fp-entry-y ee0) aa-rad
                (lambda (en _d2)
                  (memq (fp-entry-sym en)
                        '(viking-fighter viking phoenix corruptor mutalisk widow-mine-burrowed widow-mine tempest carrier)))
                #:include-bldgs? #f)))))
  ;; A single detector gets one look only while neither front needs it.
  (define prior-pass (hash-ref v-sweep-ht 'forward-observer #f))
  (define forward-target
    (and (pair? obs-tags-sorted) (null? (cdr obs-tags-sorted))
         (opponent-world-model? owm)
         (not skirmish-mode?) (not sweep-ready?)
         (not home-recently-threatened?) (not home-has-stealth-threat?)
         (not active-cloaked-contact?) (not confirmed-mobile-cloak?)
         (not (owm-tactical-context-requires-detection? owm-ctx))
         (not (owm-tactical-context-hidden-cloak-risk? owm-ctx))
         (not static-aa-det-confirmed?) (null? (frame-perception-enemy-detectors fp))
         (det-tag-clear-of-local-aa? (car obs-tags-sorted))
         (let ([pt (forward-observer-target reg fp owm home-xy
                                            (hash-ref alive-map (car obs-tags-sorted)) frame prior-pass)])
           (and pt (not (ormap recon-only-entry? eligible-entries)) pt))))
  (cond
    [forward-target
     (define tag (car obs-tags-sorted))
     (hash-set! extra-recon-set tag #t)
     (unless prior-pass (hash-set! v-sweep-ht 'forward-observer (cons tag frame)))]
    [prior-pass (hash-remove! v-sweep-ht 'forward-observer)])
  ;; W62-P1-4A (#5187477): With >=2 Protoss Observers vs confirmed mobile cloak, pin Obs #1 to
  ;; 'detectors-support (>=8.5t behind frontline) and route Obs #2/#3 to exposed outer mineral lines!
  (define protoss-multi-obs-cloak-defense?
    (and (memq (frame-perception-race fp) '(Protoss protoss))
         (>= (length obs-tags-sorted) 2) ; pro-data: >=2 live Observers splits frontline + outer-base coverage
         confirmed-mobile-cloak?
         (not air-corner-sweep-active?)
         (not skirmish-mode?)))
  (define outer-base-obs-map (make-hasheqv))
  (when protoss-multi-obs-cloak-defense?
    (define sorted-own-bases (sort-bases-from-home (dedup-sweep-pts base-pts) home-xy))
    (define raw-outer
      (cond
        [(>= (length sorted-own-bases) 3) (reverse (drop sorted-own-bases 2))] ; physics: exposed 3rd..6th outer bases first
        [(>= (length sorted-own-bases) 2) (list (second sorted-own-bases))]
        [(pair? sorted-own-bases) sorted-own-bases]
        [else (list home-xy)]))
    (define ag-obs (frame-perception-ally-all-grid fp))
    (define (base-has-cannon-11t? pt)
      (fp-grid-ormap-within ag-obs (car pt) (cdr pt) 11.0 ; physics: 11.0t Photon Cannon detection radius
                            (lambda (ae _d2) (eq? (fp-entry-sym ae) 'photon-cannon))
                            #:include-bldgs? #t))
    (define prio-outer
      (append (filter (lambda (pt) (not (base-has-cannon-11t? pt))) raw-outer)
              (filter base-has-cannon-11t? raw-outer)))
    ;; Keep one with the army. Prefer existing patrols among the rest,
    ;; otherwise a spare support unit displaces a patrol every frame.
    (define previous (if (< frame prev-f) null (squad-registry-observer-patrols reg)))
    (define-values (assigned free)
      (partition (lambda (t) (assv t previous)) (cdr obs-tags-sorted)))
    (define extra-obs (append assigned free))
    (define patrol-obs (take extra-obs (min 2 (length extra-obs)))) ; pro-data: patrol up to two exposed mineral lines
    (define available (take prio-outer (min (length patrol-obs) (length prio-outer))))
    (for ([ot (in-list patrol-obs)])
      (define old (assv ot previous))
      (when (and old (member (cdr old) available))
        (hash-set! outer-base-obs-map ot (cdr old))
        (set! available (remove (cdr old) available))))
    (for ([ot (in-list patrol-obs)] #:unless (hash-has-key? outer-base-obs-map ot))
      (hash-set! outer-base-obs-map ot (if (pair? available) (car available) (car prio-outer)))
      (when (pair? available) (set! available (cdr available)))))
  (when (or air-corner-sweep-active?
            (not static-aa-det-confirmed?)
            outer-map-watch-ok?)
    (for ([t (in-list (if (> (length obs-tags-sorted) keep-det-cnt) (drop obs-tags-sorted keep-det-cnt) '()))]
          #:when (and (not (hash-has-key? outer-base-obs-map t))
                      (or air-corner-sweep-active? (det-tag-clear-of-local-aa? t))))
      (hash-set! extra-recon-set t #t))
    (for ([t (in-list (if (> (length ovsr-tags-sorted) keep-det-cnt) (drop ovsr-tags-sorted keep-det-cnt) '()))]
          #:when (or air-corner-sweep-active? (det-tag-clear-of-local-aa? t)))
      (hash-set! extra-recon-set t #t)))
  ;; Track continuous enemy combat silence + mined-out economy (>=90s / 2016f decays stale unseen belief & unlocks sweep)
  (define any-vis-enemy-combat?
    (let ([eg (frame-perception-enemy-all-grid fp)])
      (define ev (spatial-grid-entries eg))
      (for/or ([i (in-range (spatial-grid-count eg))])
        (define ee (vector-ref ev i))
        (define esym (fp-entry-sym ee))
        (and (not (hash-ref ENDGAME-NOISE-SYMS esym #f))
             (not (memq esym '(scv probe drone drone-burrowed)))
             (or (not (entry-is-real-enemy-bldg? ee))
                 (memq esym '(bunker planetary-fortress photon-cannon spine-crawler
                              spore-crawler missile-turret auto-turret
                              nydus-canal nydus-worm pylon-overcharged)))))))
  (define mined-out-econ?
    (let ([cths (frame-perception-ally-completed-ths fp)])
      (or (null? cths)
          (let ([tot-ideal
                 (for/sum ([th (in-list cths)])
                   (define uh (if (fp-entry? th) (fp-entry-unit th) th))
                   (cond
                     [(not (hash? uh)) 16] ; physics: default 16 ideal mineral workers per base when field omitted
                     [(or (eq? (hash-ref uh 'mined-out #f) #t)
                          (eq? (hash-ref uh 'mined-out? #f) #t))
                      0]
                     [(hash-has-key? uh 'ideal-harvesters)
                      (max 0 (inexact->exact (floor (to-fl (hash-ref uh 'ideal-harvesters 16) 16.0))))]
                     [else 16]))])
            (or (= tot-ideal 0)
                (and (>= frame 26880) ; pro-data: >=20:00 late-game depleted mineral horizon
                     (<= tot-ideal 4) ; physics: <=2 remaining mineral patches across all owned bases
                     (< (frame-perception-minerals fp) 400))))))) ; physics: <400M cannot expand or remax
  (define prev-sil-f (hash-ref v-sweep-ht 'silence-prev-frame #f))
  (define dt-sil
    (if (exact-integer? prev-sil-f)
        (min 224 (max 0 (- frame prev-sil-f))) ; physics: 10.0s (224f) per-step clamp prevents synthetic jump artifacts
        0))
  (hash-set! v-sweep-ht 'silence-prev-frame frame)
  (define silence-frames
    (cond
      [(or any-vis-enemy-combat? home-breach?) 0]
      [(or (fl>= total-combat-sup 24.0) ; pro-data: >=24 army supply holds active map control during silence
           (and mined-out-econ? (fl> (fp-ally-army-supply fp) 0.0))) ; physics: mined-out surviving strike force tracks silence
       (+ (hash-ref v-sweep-ht 'silence-frames 0) dt-sil)]
      [else (hash-ref v-sweep-ht 'silence-frames 0)]))
  (hash-set! v-sweep-ht 'silence-frames silence-frames)
  (define silence-sec (fl/ (exact->inexact silence-frames) SC2-FASTER-FPS))
  (define prolonged-mined-out-silence?
    (and mined-out-econ?
         (not any-vis-enemy-combat?)
         (not home-breach?)
         (>= silence-frames 2016))) ; physics: >=90.0s (2016f) enemy combat silence on mined-out economy
  (define silence-decay
    (cond
      [prolonged-mined-out-silence?
       (flmax 0.0 (fl* 0.04 (flexp (fl* -0.05 (fl- silence-sec 90.0)))))] ; governor-param: smooth decay toward 0.0 on mined-out silence
      [(fl> silence-sec 90.0) ; pro-data: >90.0s continuous combat silence decays stale unseen belief
       (flmax 0.08 (flexp (fl* -0.025 (fl- silence-sec 90.0))))] ; governor-param: smooth exponential fog decay floor 0.08
      [else 1.0]))
  (define zero-army-endgame-cleanup?
    (and (not home-breach?)
         (not skirmish-mode?)
         (or winning-endgame-sweep-active?
             late-zero-mobile-closeout?
             (endgame-zero-army-cleanup-ready? fp owm v-sweep-ht frame
                                               #:intent intent
                                               #:silence-decay silence-decay
                                               #:prolonged-mined-out-silence? prolonged-mined-out-silence?))))
  ;; During endgame 12-point dead-air corner sweep, ensure >=1 flying scout enters recon-scout
  (when (and air-corner-sweep-active? (not home-breach?))
    (define has-flying-recon?
      (or (> (hash-count extra-recon-set) 0)
          (for/or ([ee (in-list eligible-entries)])
            (and (recon-only-entry? ee) (fp-entry-air? ee)))))
    (unless has-flying-recon?
      (define ovl-cand
        (for/or ([ee (in-list eligible-entries)])
          (and (eq? (fp-entry-sym ee) 'overlord) (fp-entry-tag ee))))
      (define det-cand
        (and (not ovl-cand)
             (null? (frame-perception-enemy-cloaked-or-burrowed fp))
             (or (and (pair? ovsr-tags-sorted) (car ovsr-tags-sorted))
                 (and (pair? obs-tags-sorted) (car obs-tags-sorted)))))
      (define fly-cleanup-cand
        (and (not ovl-cand)
             (not det-cand)
             zero-army-endgame-cleanup?
             (for/or ([ee (in-list eligible-entries)])
               (define s (fp-entry-sym ee))
               (and (fp-entry-air? ee)
                    (or (memq s '(viking viking-fighter phoenix))
                        (and (eq? s 'medivac) (not (unit-has-cargo? (fp-entry-unit ee)))))
                    (fp-entry-tag ee)))))
      (when (or ovl-cand det-cand fly-cleanup-cand)
        (hash-set! extra-recon-set (or ovl-cand det-cand fly-cleanup-cand) #t))))
  ;; When main-army stalls <15.5t from a fog-snapshot enemy structure with 0 live visible enemies for >=160f,
  ;; assign 1 flying spotter (unloaded Medivac / Viking / Observer / Overseer) to spot high-ground vision!
  (define hg-fog-spot-xy
    (and (not home-breach?)
         (resolve-stalled-fog-bldg-spotter-xy reg fp eligible-entries base-pts intent frame)))
  (when hg-fog-spot-xy
    (define has-fly-recon?
      (or (for/or ([t (in-hash-keys extra-recon-set)])
            (define e (hash-ref alive-map t #f))
            (and e (fp-entry-air? e)))
          (for/or ([ee (in-list eligible-entries)])
            (and (recon-only-entry? ee) (fp-entry-air? ee)))))
    (unless has-fly-recon?
      (define (spotter-rank ee)
        (define s (fp-entry-sym ee))
        (cond
          [(not (fp-entry-air? ee)) 0]
          [(and (eq? s 'medivac) (not (unit-has-cargo? (fp-entry-unit ee)))) 4]
          [(memq s '(viking viking-fighter)) 3]
          [(memq s '(observer observer-siege-mode overseer overseer-siege-mode)) 2]
          [(eq? s 'overlord) 1]
          [else 0]))
      (define prev-st (hash-ref v-sweep-ht 'hg-fog-spot-tag #f))
      (define prev-se (and prev-st (hash-ref alive-map prev-st #f)))
      (define chosen-se
        (if (and prev-se (> (spotter-rank prev-se) 0))
            prev-se
            (let ([cands (filter (lambda (ee) (> (spotter-rank ee) 0)) eligible-entries)])
              (and (pair? cands)
                   (argmax (lambda (ee)
                             (fl- (fl* 1000.0 (exact->inexact (spotter-rank ee)))
                                  (dist2d (fp-entry-x ee) (fp-entry-y ee) (car hg-fog-spot-xy) (cdr hg-fog-spot-xy))))
                           cands)))))
      (when chosen-se
        (hash-set! v-sweep-ht 'hg-fog-spot-tag (fp-entry-tag chosen-se))
        (hash-set! extra-recon-set (fp-entry-tag chosen-se) #t))))
  (define step-posture (macro-tactical-intent-posture intent))
  (define has-proxy-rax?
    (for/or ([pe (in-list (frame-perception-ally-prod-bldgs fp))])
      (define psym (if (fp-entry? pe) (fp-entry-sym pe) (rec-sym pe)))
      (define px (if (fp-entry? pe) (fp-entry-x pe) (rec-x pe (car home-xy))))
      (define py (if (fp-entry? pe) (fp-entry-y pe) (rec-y pe (cdr home-xy))))
      (and (eq? psym 'barracks)
           (fl> (min-dist-to-own-bases px py) 38.0)))) ; physics: >38.0t forward proxy Barracks
  (define opening-or-proxy-reaper-harass?
    (and (not skirmish-mode?)
         (not home-breach?)
         (not air-corner-sweep-active?)
         (pair? reaper-tags-sorted)
         (or (eq? step-posture 'cheese-commit)
             has-proxy-rax?
             (and (macro-tactical-intent-harass-enabled? intent)
                  (< frame 6720))))) ; pro-data: <5:00 (6720f) opening/proxy Reaper harass window
  ;; W59-P0-1B: Terran active CG 9 recon scout (Reaper <6:00, or Hellion / 2nd+ Viking-Fighter >=6:00)
  (define terran-has-active-recon?
    (or (> (hash-count extra-recon-set) 0)
        (for/or ([ee (in-list eligible-entries)]) (recon-only-entry? ee))))
  (define terran-ring-pad-needs-recon?
    (or (and (or (opponent-world-model? owm) (opponent-world-summary? owm))
             (> (owm-stale-ring-pad-count owm frame #:own-base-pts base-pts #:min-stale-frames 1008) 0)) ; pro-data: >45.0s (1008f) stale enemy expansion ring pad
        (and (opponent-world-model? owm)
             (for/or ([p (in-list (opponent-world-model-pads owm))])
               (define lf (max (pad-belief-entry-last-seen-frame p) (pad-belief-entry-last-cleared-frame p)))
               (or (< lf 0) (>= (- frame lf) 1008)))))) ; pro-data: >=45.0s (1008f) stale OWM expansion pad
  (define terran-recon-needed?
    (and (memq (frame-perception-race fp) '(Terran terran))
         (not skirmish-mode?)
         (not home-breach?)
         (not (eq? step-posture 'cheese-commit))
         (not has-proxy-rax?)
         owm
         (or (fl>= owm-stale-sec-for-recon 25.0) ; pro-data: >=25.0s OWM staleness triggers Terran CG 9 recon
             terran-ring-pad-needs-recon?
             (and (owm-tactical-context-urgent-scout-xy owm-ctx) #t))))
  (when (and terran-recon-needed? (not terran-has-active-recon?))
    (define terran-combat-cnt
      (for/sum ([ee (in-list eligible-entries)])
        (define s (fp-entry-sym ee))
        (if (and (not (recon-only-entry? ee)) (not (hash-ref DETECTOR-OR-SUPPORT-SYMS s #f))
                 (not (hash-ref ARMY-SUPPORT-NON-COMBAT-SYMS s #f))
                 (not (memq s '(scv probe drone medivac warp-prism warp-prism-phasing overlord-transport))))
            1 0)))
    (when (>= terran-combat-cnt 2) ; physics: never pull sole early combat unit into recon-scout
      (define (t-recon-free? ee)
        (define t (fp-entry-tag ee))
        (define sid0 (squad-registry-owner-of reg t))
        (and (not (recon-only-entry? ee)) (not (hash-has-key? leased-set t))
             (or (not (memq sid0 '(harass-prong-a harass-prong-b)))
                 (< (length (squad-registry-tags-for reg sid0)) 3)) ; pro-data: preserve >=3-unit active harass cohort
             (not (fp-active-enemy-combat-within? fp (fp-entry-x ee) (fp-entry-y ee) 14.0)))) ; physics: 14.0t active combat guard
      (define (t-pref-recon? first? a b)
        (define ar? (eq? (squad-registry-owner-of reg a) 'recon-scout))
        (define br? (eq? (squad-registry-owner-of reg b) 'recon-scout))
        (if (eq? ar? br?) (< a b) (if first? ar? br?)))
      (define t-reapers (sort (for/list ([ee (in-list eligible-entries)] #:when (and (eq? (fp-entry-sym ee) 'reaper) (t-recon-free? ee))) (fp-entry-tag ee))
                              (lambda (a b) (t-pref-recon? #t a b))))
      (define t-hellions (sort (for/list ([ee (in-list eligible-entries)] #:when (and (eq? (fp-entry-sym ee) 'hellion) (t-recon-free? ee))) (fp-entry-tag ee))
                               (lambda (a b) (t-pref-recon? #t a b))))
      (define t-vikings (sort (for/list ([ee (in-list eligible-entries)] #:when (and (not (recon-only-entry? ee)) (memq (fp-entry-sym ee) '(viking-fighter viking)))) (fp-entry-tag ee))
                              (lambda (a b) (t-pref-recon? #f a b))))
      (define t-vik-extra
        (if (> (length t-vikings) 1)
            (filter (lambda (t) (define ee (hash-ref alive-map t #f)) (and ee (t-recon-free? ee) (or air-corner-sweep-active? (det-tag-clear-of-local-aa? t)))) (cdr t-vikings))
            '()))
      ;; W61-P1-3D: Post-6m Terran Bio-Tank CG 9 recon fallback (unloaded 3rd+ Medivac or spare Marine when >=10 Marines, 0 Hellions, <=1 Viking)
      (define acute-def-now?
        (or home-breach?
            (eq? step-posture 'defend-rush)
            home-def-trickle-muster-hold?
            outer-siege-regroup?))
      (define raid-tr-ht0 (hash-ref v-sweep-ht 'raid-transport-tags #f))
      (define t-medivacs
        (sort (for/list ([ee (in-list eligible-entries)]
                         #:when (and (not (recon-only-entry? ee))
                                     (eq? (fp-entry-sym ee) 'medivac)))
                (fp-entry-tag ee))
              (lambda (a b) (t-pref-recon? #f a b))))
      (define t-medivac-extra
        (if (and (>= (length t-medivacs) 3) ; pro-data: >=3 Medivacs alive preserves >=2 Bio healers
                 (not acute-def-now?)
                 (fl>= owm-stale-sec-for-recon 25.0)) ; pro-data: >=25.0s OWM staleness
            (filter (lambda (t)
                      (define ee (hash-ref alive-map t #f))
                      (and ee
                           (not (unit-has-cargo? (fp-entry-unit ee)))
                           (not (and (hash? raid-tr-ht0) (hash-has-key? raid-tr-ht0 t)))
                           (not (hash-has-key? raid-set t))
                           (t-recon-free? ee)
                           (or air-corner-sweep-active? (det-tag-clear-of-local-aa? t))))
                    (cddr t-medivacs))
            '()))
      (define t-marines-all
        (for/list ([ee (in-list eligible-entries)]
                   #:when (and (not (recon-only-entry? ee))
                               (eq? (fp-entry-sym ee) 'marine)))
          ee))
      (define t-marine-fallback
        (if (and (>= (length t-marines-all) 10) ; pro-data: >=10 Marines alive spares 1 recon Marine
                 (null? t-hellions)
                 (<= (length t-vikings) 1) ; pro-data: 0 Hellions and <=1 Viking Bio-Tank fallback
                 (not acute-def-now?)
                 (fl>= owm-stale-sec-for-recon 25.0)) ; pro-data: >=25.0s OWM staleness
            (sort (for/list ([ee (in-list t-marines-all)] #:when (t-recon-free? ee)) (fp-entry-tag ee))
                  (lambda (a b) (t-pref-recon? #t a b)))
            '()))
      (define chosen-tr-tag
        (if (< frame 8064) ; pro-data: <6:00 (8064f) early Terran recon uses Reaper
            (and (pair? t-reapers) (car t-reapers))
            (or (and (pair? t-hellions) (car t-hellions))
                (and (pair? t-vik-extra) (car t-vik-extra))
                (and (pair? t-reapers) (car t-reapers))
                (and (pair? t-medivac-extra) (car t-medivac-extra))
                (and (pair? t-marine-fallback) (car t-marine-fallback)))))
      (when chosen-tr-tag (hash-set! extra-recon-set chosen-tr-tag #t))))
  (define has-safe-consume-bldg?
    (let ([ag0 (frame-perception-ally-all-grid fp)])
      (define av0 (spatial-grid-entries ag0))
      (for/or ([i (in-range (spatial-grid-count ag0))])
        (define ae0 (vector-ref av0 i))
        (define bh0 (fp-entry-unit ae0))
        (and (fp-entry-bldg? ae0)
             (hash? bh0)
             (fl>= (to-fl (hash-ref bh0 'build-progress 1.0) 1.0) 0.999)
             (fl> (to-fl (or (hash-ref bh0 'hp #f) (hash-ref bh0 'health 0.0)) 0.0) 500.0) ; physics: >500 HP safe Zerg building for ViperConsume
             (not (fp-active-enemy-combat-within? fp (fp-entry-x ae0) (fp-entry-y ae0) 12.0)))))) ; physics: 12.0t enemy-free Consume zone
  (define viper-consume-ht
    (hash-ref! v-sweep-ht 'viper-consume-return-tags (lambda () (make-hasheqv))))
  (for ([vt (in-list (hash-keys viper-consume-ht))])
    (unless (hash-has-key? alive-map vt)
      (hash-remove! viper-consume-ht vt)))
  ;; A detached delivery can have a destination before its crew has a
  ;; raid squad. Follow actual passenger tags through a staggered unload.
  (define previous-cargo (hash-ref v-sweep-ht 'forward-cargo #hasheqv()))
  (define (landed-raider? ee)
    (define carrier (hash-ref previous-cargo (fp-entry-tag ee) #f))
    (define ship (and carrier (hash-ref alive-map carrier #f)))
    (and ship (not home-breach?)
         (eq? (squad-registry-owner-of reg carrier) 'detectors-support)
         (fl<= (dist2d (fp-entry-x ee) (fp-entry-y ee)
                       (fp-entry-x ship) (fp-entry-y ship)) 12.0) ; physics: drop radius
         (for/or ([hall (in-list (frame-perception-enemy-ths fp))])
           (and (not (enemy-rec-flying? hall))
                (fl<= (dist2d (fp-entry-x ee) (fp-entry-y ee)
                              (rec-x hall) (rec-y hall)) 22.0))))) ; physics: raid perimeter
  (define raid-tr-ht
    (hash-ref! v-sweep-ht 'raid-transport-tags (lambda () (make-hasheqv))))
  (for ([kt (in-list (hash-keys raid-tr-ht))])
    (when (or (not (hash-has-key? alive-map kt)) last-stand-breach?)
      (hash-remove! raid-tr-ht kt)))
  ;; A committed warp-in opening needs its first Prism in position before
  ;; reinforcements arrive. Count the ground escort separately from air units.
  (define warp-gates-ready?
    (or (memq 'warp-gate-research ally-upgrades)
        (memq 'warpgate ally-upgrades)
        (memq 'warp-gate ally-upgrades)))
  (define (escort-supply entries owned-only?)
    (for/fold ([army 0.0] [ground 0.0] [available-ground 0.0])
              ([ee (in-list entries)]
               #:when (and (not (recon-only-entry? ee))
                           (not (hash-ref ARMY-SUPPORT-NON-COMBAT-SYMS (fp-entry-sym ee) #f))))
      (define sup (flmax 0.5 (fp-entry-sup ee))) ; physics: minimum combat supply quantum
      (define ground-sup (if (fp-entry-air? ee) 0.0 sup))
      (define available (fl+ available-ground ground-sup))
      (if (or (not owned-only?) (eq? (squad-registry-owner-of reg (fp-entry-tag ee)) 'main-army))
          (values (fl+ army sup) (fl+ ground ground-sup) available)
          (values army ground available))))
  (define all-prism-entries
    (filter (lambda (ee)
              (and (not (recon-only-entry? ee))
                   (memq (fp-entry-sym ee) '(warp-prism warp-prism-phasing))))
            eligible-entries))
  (define-values (owned-main-combat-sup owned-ground-sup available-ground-sup)
    (if (pair? all-prism-entries)
        (escort-supply eligible-entries #t)
        (values 0.0 0.0 0.0)))
  ;; A Prism can finish after the opening hands off to a timing attack.
  ;; Let the Prism approach from the rear staging area. The ability
  ;; planner still checks escort distance and anti-air before phasing.
  (define (covered-forward-prism? prism)
    (define x (fp-entry-x prism))
    (define y (fp-entry-y prism))
    (and (not (unit-has-cargo? (fp-entry-unit prism)))
         (not (hash-has-key? raid-set (fp-entry-tag prism)))
         (fl> (min-dist-to-own-bases x y) OWN-TERRITORY-RADIUS-TILES)
         (let-values ([(_army ground _available)
                       (escort-supply
                        (fp-grid-query-radius (frame-perception-ally-ground-grid fp)
                                              x y CONVOY-REAR-STAGING-OFFSET-TILES
                                              #:include-bldgs? #f)
                        #t)])
           (fl>= ground COMMIT-PRISM-GROUND-SUPPLY))))
  (define current-escort
    (findf (lambda (ee) (eq? (squad-registry-owner-of reg (fp-entry-tag ee)) 'main-army))
           all-prism-entries))
  (define follow-up-prism
    (and (pair? all-prism-entries)
         warp-gates-ready?
         (eq? step-posture 'counter-timing)
         (not (eq? (squad-record-state (hash-ref (squad-registry-squads reg) 'main-army)) 'retreat))
         (fl>= owned-ground-sup COMMIT-PRISM-GROUND-SUPPLY)
         (fl< owned-main-combat-sup ESCORT-PRISM-MIN-MAIN-SUPPLY)
         (if current-escort
             (and (covered-forward-prism? current-escort) current-escort)
             (findf covered-forward-prism? all-prism-entries))))
  (define (escort-ready? army ground)
    (or (fl>= army ESCORT-PRISM-MIN-MAIN-SUPPLY)
        (and warp-gates-ready?
             (or (eq? step-posture 'cheese-commit) follow-up-prism)
             (fl>= ground COMMIT-PRISM-GROUND-SUPPLY))))
  (define escort-prism-entry
    (and (not skirmish-mode?)
         (not last-stand-breach?)
         (not home-breach?)
         (pair? all-prism-entries)
         (escort-ready? (flmax owned-main-combat-sup total-combat-sup) available-ground-sup)
         (or current-escort
             follow-up-prism
             (findf (lambda (ee)
                      (define t (fp-entry-tag ee))
                      (and (not (hash-has-key? raid-set t))
                           (not (hash-has-key? raid-tr-ht t))
                           (not (unit-has-cargo? (fp-entry-unit ee)))))
                    all-prism-entries)
             (findf (lambda (ee)
                      (and (not (hash-has-key? raid-set (fp-entry-tag ee)))
                           (not (unit-has-cargo? (fp-entry-unit ee)))))
                    all-prism-entries))))
  (define escort-prism-tag (and escort-prism-entry (fp-entry-tag escort-prism-entry)))
  (when escort-prism-tag
    (hash-remove! raid-tr-ht escort-prism-tag))
  (define storm-researched-now?
    (not (not (or (memq 'psi-storm ally-upgrades)
                  (memq 'psi-storm-tech ally-upgrades)))))
  (define has-templar-archive-now?
    (for/or ([tb (in-list (append (frame-perception-ally-tech-bldgs fp)
                                  (frame-perception-ally-in-prog-bldgs fp)))])
      (memq (rec-sym tb) '(templar-archive templar-archives))))
  (define has-combat-sub50-ht-partner?
    (for/or ([ae (in-list eligible-entries)])
      (define uh (fp-entry-unit ae))
      (and (eq? (fp-entry-sym ae) 'high-templar)
           (hash? uh)
           (fl< (to-fl (hash-ref uh 'energy 0.0) 0.0) 50.0) ; physics: <50.0e EMP'd/spent HT needs Archon merge
           (fp-active-enemy-combat-within? fp (fp-entry-x ae) (fp-entry-y ae) 16.0)))) ; physics: 16.0t active combat radius
  (define ht-storm-charge-tech-ok?
    (and (not skirmish-mode?)
         (not last-stand-breach?)
         (or storm-researched-now?
             (and has-templar-archive-now? (not has-combat-sub50-ht-partner?)))))
  (define (ht-energy-charge-hold? ee)
    (and ht-storm-charge-tech-ok?
         (eq? (fp-entry-sym ee) 'high-templar)
         (let ([uh (fp-entry-unit ee)])
           (and (hash? uh)
                (let ([en (to-fl (hash-ref uh 'energy 0.0) 0.0)])
                  (and (fl>= en 50.0) ; physics: >=50.0e freshly warped HighTemplar spawn energy
                       (fl< en 72.0))))))) ; physics: <72.0e holds in rear staging to finish charging 75e PsiStorm
  (define (infestor-energy-charge-hold? ee)
    (and (not skirmish-mode?)
         (not last-stand-breach?)
         (memq (fp-entry-sym ee) '(infestor infestor-burrowed))
         (let ([uh (fp-entry-unit ee)])
           (and (hash? uh) (fl< (to-fl (hash-ref uh 'energy 0.0) 0.0) 75.0))))) ; physics: <75.0e Infestor lacks FungalGrowth
  (define (viper-no-consume-hold? ee)
    (and (not skirmish-mode?)
         (not last-stand-breach?)
         (eq? (fp-entry-sym ee) 'viper)
         (let ([uh (fp-entry-unit ee)])
           (and (hash? uh) (fl< (to-fl (hash-ref uh 'energy 0.0) 0.0) 75.0))))) ; physics: <75.0e Viper holds out of main-army even w/ Consume bldg
  (define greater-spire-ready-or-half?
    (or (and (hash? in-progress-etas-sec)
             (real? (hash-ref in-progress-etas-sec 'greater-spire #f))
             (fl<= (to-fl (hash-ref in-progress-etas-sec 'greater-spire 999.0) 999.0) 35.7)) ; physics: <=35.7s of 71.4s morph
        (let ([ag-gs (frame-perception-ally-all-grid fp)])
          (define av-gs (spatial-grid-entries ag-gs))
          (for/or ([i (in-range (spatial-grid-count ag-gs))])
            (define ae0 (vector-ref av-gs i))
            (define bh0 (fp-entry-unit ae0))
            (define bsym (fp-entry-sym ae0))
            (and (fp-entry-bldg? ae0)
                 (hash? bh0)
                 (or (and (eq? bsym 'greater-spire)
                          (fl>= (to-fl (hash-ref bh0 'build-progress 1.0) 1.0) 0.50)) ; physics: >=50% morphing GreaterSpire
                     (and (eq? bsym 'spire)
                          (for/or ([o (in-list (let ([v (hash-ref bh0 'orders '())]) (if (list? v) v '())))])
                            (and (hash? o)
                                 (or (eqv? (hash-ref o 'ability-id 0) 1220) ; physics: 1220 = MORPH_GREATERSPIRE
                                     (memq (or (hash-ref o 'ability-sym #f) (hash-ref o 'sym #f) (hash-ref o 'unit #f))
                                           '(greater-spire morph-greater-spire)))
                                 (fl>= (to-fl (or (hash-ref o 'progress #f) (hash-ref bh0 'order-progress 0.50)) 0.50) 0.50))))))))))
  (define live-or-cocoon-bl-cnt
    (if greater-spire-ready-or-half?
        (+ (fp-ally-count fp 'brood-lord)
           (fp-ally-count fp 'brood-lord-cocoon))
        0))
  (define step-enemy-air-share
    (let* ([eg-as (frame-perception-enemy-all-grid fp)]
           [ev-as (spatial-grid-entries eg-as)])
      (define-values (tot-ev air-ev)
        (for/fold ([tv 0.0] [av 0.0]) ([i (in-range (spatial-grid-count eg-as))])
          (define ee0 (vector-ref ev-as i))
          (define es0 (fp-entry-sym ee0))
          (if (or (hash-ref ENDGAME-NOISE-SYMS es0 #f)
                  (memq es0 '(scv probe drone drone-burrowed))
                  (and (entry-is-real-enemy-bldg? ee0) (not (hash-ref ARMED-ENEMY-FORT-SYMS es0 #f))))
              (values tv av)
              (let ([v0 (sim-unit-profile-value (lookup-sim-unit-profile es0))])
                (values (fl+ tv v0) (if (enemy-rec-flying? ee0) (fl+ av v0) av))))))
      (flmax (to-fl (owm-signals-enemy-air-share owm) 0.0)
             (if (fl> tot-ev 0.0) (clamp-fl (fl/ air-ev tot-ev) 0.0 1.0) 0.0))))
  (define total-live-corruptor-cnt
    (for/sum ([ee0 (in-list eligible-entries)])
      (if (and (not (recon-only-entry? ee0)) (eq? (fp-entry-sym ee0) 'corruptor)) 1 0)))
  (define pre-morph-corruptor-set (make-hasheqv))
  (when (and (not skirmish-mode?)
             (not last-stand-breach?)
             greater-spire-ready-or-half?
             (or (fl< step-enemy-air-share 0.25) ; pro-data: <0.25 enemy air share reserves Corruptors for BroodLord morph
                 (< total-live-corruptor-cnt 4)) ; pro-data: <4 live Corruptors preserves morph parents even when air share >= 0.25
             (< live-or-cocoon-bl-cnt 4))        ; pro-data: stage up to 4 morph-parent Corruptors while BroodLords < 4
    (define corr-quota (- 4 live-or-cocoon-bl-cnt))
    (define corr-cands
      (sort (filter (lambda (ee0)
                      (and (not (recon-only-entry? ee0))
                           (eq? (fp-entry-sym ee0) 'corruptor)
                           (or (not (eq? (squad-registry-owner-of reg (fp-entry-tag ee0)) 'main-army))
                               (not (fp-active-enemy-combat-within? fp (fp-entry-x ee0) (fp-entry-y ee0) 12.0))))) ; physics: 12.0t dogfight guard
                    eligible-entries)
            fl<
            #:key (lambda (ee0)
                    (define sid0 (squad-registry-owner-of reg (fp-entry-tag ee0)))
                    (fl+ (dist2d (fp-entry-x ee0) (fp-entry-y ee0) (car home-xy) (cdr home-xy))
                         (if (or (not sid0) (eq? sid0 'reinforce-staging)) -500.0 0.0))))) ; governor-param: sticky staging priority
    (for ([ce (in-list (take corr-cands (min corr-quota (length corr-cands))))])
      (hash-set! pre-morph-corruptor-set (fp-entry-tag ce) #t)))
  (define (caster-energy-charge-hold? ee)
    (or (ht-energy-charge-hold? ee)
        (viper-no-consume-hold? ee)
        (infestor-energy-charge-hold? ee)))
  ;; Keep 'reinforce-staging strictly for combat rally waves (and pre-morph Corruptors), never charging casters!
  (define (unit-staging-hold? ee)
    (hash-has-key? pre-morph-corruptor-set (fp-entry-tag ee)))
  (define charging-caster-ht
    (hash-ref! v-sweep-ht 'charging-caster-tags (lambda () (make-hasheqv))))
  (for ([ct (in-list (hash-keys charging-caster-ht))])
    (unless (hash-has-key? alive-map ct)
      (hash-remove! charging-caster-ht ct)))

  ;; Outer-Base Anti-Runby Anchor vs Hyper-Mobile Mass-Marine / Speedling Floods:
  ;; When >=4 owned bases are active and enemy clade is >=65% high-count mobile light (Marine >= 24 or Zergling >= 32),
  ;; station a sticky compact 4.0..6.0-supply garrison in 'home-defense anchored at the outer mining mineral-line
  ;; ShieldBattery / Bunker / SpineCrawler (or outer mineral-line pocket) instead of pulling 100% of defenders to mid-map.
  (define-values (outer-runby-garrison-active? outer-runby-garrison-anchor-xy outer-runby-garrison-set)
    (let* ([active-owned-base-pts (dedup-sweep-pts base-pts)]
           [owned-base-cnt-gar (max grounded-th-cnt (length active-owned-base-pts))]
           [gar-sum (cond [(opponent-world-summary? owm) owm]
                          [(opponent-world-model? owm) (opponent-world-model-last-summary owm)]
                          [else #f])]
           [owm-uc1 (if (and gar-sum (hash? (opponent-world-summary-known-unit-counts gar-sum)))
                        (opponent-world-summary-known-unit-counts gar-sum)
                        (hasheq))]
           [owm-uc2 (let ([cu (if owm (owm-calibrated-unit-counts owm) #f)])
                        (if (hash? cu) cu (hasheq)))]
           [vis-uc (make-hasheq)])
      (for ([eu (in-list (frame-perception-enemy-combat-units fp))])
        (define es (rec-sym eu))
        (when (and (not (eq? es 'unknown))
                   (not (hash-ref ENDGAME-NOISE-SYMS es #f))
                   (not (hash-ref SQUAD-EXCLUDED-SYMS es #f))
                   (not (memq es '(scv probe drone drone-burrowed overlord))))
          (hash-set! vis-uc es (+ (hash-ref vis-uc es 0) 1))))
      (define all-e-syms
        (remove-duplicates (append (hash-keys vis-uc) (hash-keys owm-uc1) (hash-keys owm-uc2)) eq?))
      (define (e-sym-cnt s)
        (define v0 (exact->inexact (hash-ref vis-uc s 0)))
        (define v1 (to-fl (hash-ref owm-uc1 s 0) 0.0))
        (define v2 (to-fl (hash-ref owm-uc2 s 0) 0.0))
        (flmax v0 (flmax v1 v2)))
      (define e-marine-cnt (e-sym-cnt 'marine))
      (define e-zergling-cnt (fl+ (e-sym-cnt 'zergling) (e-sym-cnt 'zergling-burrowed)))
      (define-values (mobile-light-sup tot-e-clade-sup)
        (for/fold ([mls 0.0] [ts 0.0]) ([s (in-list all-e-syms)])
          (if (or (hash-ref ENDGAME-NOISE-SYMS s #f)
                  (hash-ref SQUAD-EXCLUDED-SYMS s #f)
                  (memq s '(scv probe drone drone-burrowed overlord overlord-transport observer overseer)))
              (values mls ts)
              (let* ([cnt (e-sym-cnt s)]
                     [p (lookup-sim-unit-profile s)]
                     [usup (cond
                             [(memq s '(zergling zergling-burrowed baneling baneling-burrowed)) 0.5] ; physics: 0.5 supply Zergling/Baneling
                             [(eq? s 'marine) 1.0] ; physics: 1.0 supply Marine
                             [(fl> (sim-unit-profile-value p) 0.0)
                              (clamp-fl (fl/ (sim-unit-profile-value p) 50.0) 1.0 6.0)] ; physics: value-to-supply combat proxy
                             [else 1.0])]
                     [ss (fl* cnt usup)]
                     [is-light? (memq s '(marine zergling zergling-burrowed baneling baneling-burrowed reaper hellion adept))])
                (values (if is-light? (fl+ mls ss) mls)
                        (fl+ ts ss))))))
      (define hyper-mobile-light-clade?
        (and (or (fl>= e-marine-cnt 24.0)   ; pro-data: >=24 Marines mass-bio runby flood threshold
                 (fl>= e-zergling-cnt 32.0)) ; pro-data: >=32 Zerglings speedling runby flood threshold
             (fl>= mobile-light-sup (fl* OUTER-RUNBY-GARRISON-LIGHT-SHARE (flmax 1.0 tot-e-clade-sup)))))
      (if (not (and (>= owned-base-cnt-gar OUTER-RUNBY-GARRISON-MIN-BASES)
                    hyper-mobile-light-clade?
                    (not skirmish-mode?)
                    (not last-th-existential-breach?)
                    (not (memq (macro-tactical-intent-posture intent) '(cheese-build cheese-commit)))
                    (fl>= total-combat-sup 16.0) ; pro-data: >=16.0 combat supply preserves main army core while stationing 4..6 sup
                    (pair? active-owned-base-pts)))
          (begin
            (hash-remove! v-sweep-ht 'outer-runby-garrison-tags)
            (values #f #f (make-hasheqv)))
          (let* ([ag-gar (frame-perception-ally-all-grid fp)]
                 [mining-outer-cands
                  (filter (lambda (bp)
                            (and (fl> (dist2d (car bp) (cdr bp) (car home-xy) (cdr home-xy)) 18.0) ; physics: >18.0t outer expansion beyond Main
                                 (for/or ([ae (in-list (fp-grid-query-radius ag-gar (car bp) (cdr bp) 12.0))]) ; physics: 12.0t active mineral-line workers
                                   (memq (fp-entry-sym ae) '(scv probe drone drone-burrowed)))))
                          active-owned-base-pts)]
                 [outer-base-xy
                  (argmax (lambda (bp) (dist2d (car bp) (cdr bp) (car home-xy) (cdr home-xy)))
                          (if (pair? mining-outer-cands) mining-outer-cands active-owned-base-pts))]
                 [obx (car outer-base-xy)]
                 [oby (cdr outer-base-xy)]
                 [sdef-cands
                  (for/fold ([acc '()]) ([sd (in-list (frame-perception-ally-static-def fp))])
                    (define sh (if (fp-entry? sd) (fp-entry-unit sd) sd))
                    (define ssym (if (fp-entry? sd) (fp-entry-sym sd) (rec-sym sd)))
                    (define prog (if (hash? sh) (to-fl (or (hash-ref sh 'build-progress #f) (hash-ref sh 'progress 1.0)) 1.0) 1.0))
                    (define sx (rec-x sd -999.0))
                    (define sy (rec-y sd -999.0))
                    (if (and (memq ssym '(shield-battery bunker spine-crawler photon-cannon))
                             (fl>= prog 0.999)
                             (fl<= (dist2d sx sy obx oby) 15.0)) ; physics: <=15.0t outer mineral-line Battery/Bunker/Spine
                        (cons (cons (if (memq ssym '(shield-battery bunker spine-crawler)) 0 1)
                                    (cons sx sy))
                              acc)
                        acc))]
                 [anchor-xy
                  (cond
                    [(pair? sdef-cands)
                     (cdr (argmin (lambda (pr)
                                    (fl+ (fl* 20.0 (exact->inexact (car pr)))
                                         (dist2d (cadr pr) (cddr pr) obx oby)))
                                  sdef-cands))]
                    [else
                     (define near-ws
                       (filter (lambda (ae) (memq (fp-entry-sym ae) '(scv probe drone drone-burrowed)))
                               (fp-grid-query-radius ag-gar obx oby 11.0))) ; physics: 11.0t outer mineral-line worker cluster
                     (if (pair? near-ws)
                         (let* ([wn (exact->inexact (length near-ws))]
                                [wcx (fl/ (for/fold ([s 0.0]) ([w (in-list near-ws)]) (fl+ s (fp-entry-x w))) wn)]
                                [wcy (fl/ (for/fold ([s 0.0]) ([w (in-list near-ws)]) (fl+ s (fp-entry-y w))) wn)])
                           (cons (fl* 0.5 (fl+ obx wcx)) (fl* 0.5 (fl+ oby wcy))))
                         outer-base-xy)])]
                 [prev-gar-list (let ([v (hash-ref v-sweep-ht 'outer-runby-garrison-tags '())]) (if (list? v) v '()))]
                 [prev-gar-ht (make-hasheqv)]
                 [_ (for ([pt (in-list prev-gar-list)]) (hash-set! prev-gar-ht pt #t))]
                 [gar-cands
                  (sort
                   (filter
                    (lambda (ee0)
                      (define t0 (fp-entry-tag ee0))
                      (define s0 (fp-entry-sym ee0))
                      (and (not (recon-only-entry? ee0))
                           (not (hash-has-key? leased-set t0))
                           (not (hash-has-key? extra-recon-set t0))
                           (not (hash-has-key? pre-morph-corruptor-set t0))
                           (not (equal? t0 escort-prism-tag))
                           (not (caster-energy-charge-hold? ee0))
                           (not (hash-ref DETECTOR-OR-SUPPORT-SYMS s0 #f))
                           (not (hash-ref ARMY-SUPPORT-NON-COMBAT-SYMS s0 #f))
                           (memq s0 '(zealot stalker adept widow-mine widow-mine-burrowed hellbat
                                      marine marauder hellion roach zergling baneling hydralisk))
                           (or (hash-has-key? prev-gar-ht t0)
                               (not (fp-active-enemy-combat-within? fp (fp-entry-x ee0) (fp-entry-y ee0) 14.0))))) ; physics: 14.0t mid-fight peel guard
                    eligible-entries)
                   fl<
                   #:key (lambda (ee0)
                           (define t0 (fp-entry-tag ee0))
                           (define s0 (fp-entry-sym ee0))
                           (define sticky-b (if (hash-has-key? prev-gar-ht t0) -1000.0 0.0)) ; governor-param: sticky garrison anti-churn priority
                           (define tier-b
                             (if (memq s0 '(zealot stalker widow-mine widow-mine-burrowed hellbat roach baneling))
                                 -60.0 ; pro-data: prefer Chargelot/Stalker/WidowMine/Hellbat/Roach/Baneling anti-light anchors
                                 0.0))
                           (fl+ sticky-b (fl+ tier-b (dist2d (fp-entry-x ee0) (fp-entry-y ee0) (car anchor-xy) (cdr anchor-xy))))))]
                 [chosen-ht (make-hasheqv)]
                 [chosen-sup
                  (for/fold ([gs 0.0]) ([ce (in-list gar-cands)])
                    (define us (flmax 0.5 (fp-entry-sup ce))) ; physics: >=0.5 minimum unit supply quantum
                    (if (and (fl< gs OUTER-RUNBY-GARRISON-MIN-SUP)
                             (fl<= (fl+ gs us) (fl+ OUTER-RUNBY-GARRISON-MAX-SUP 0.01)))
                        (begin
                          (hash-set! chosen-ht (fp-entry-tag ce) #t)
                          (fl+ gs us))
                        (if (and (fl< gs OUTER-RUNBY-GARRISON-MAX-SUP)
                                 (fl<= (fl+ gs us) (fl+ OUTER-RUNBY-GARRISON-MAX-SUP 0.01)))
                            (begin
                              (hash-set! chosen-ht (fp-entry-tag ce) #t)
                              (fl+ gs us))
                            gs)))])
            (if (fl>= chosen-sup 2.0) ; physics: >=2.0 supply valid compact garrison stationed
                (begin
                  (hash-set! v-sweep-ht 'outer-runby-garrison-tags (hash-keys chosen-ht))
                  (values #t anchor-xy chosen-ht))
                (begin
                  (hash-remove! v-sweep-ht 'outer-runby-garrison-tags)
                  (values #f #f (make-hasheqv))))))))

  (for ([ee (in-list eligible-entries)])
    (define tag (fp-entry-tag ee))
    (define sym (fp-entry-sym ee))
    (define u-hash (fp-entry-unit ee))
    (define cur-sid (squad-registry-owner-of reg tag))
    (define is-tr? (memq sym '(medivac warp-prism warp-prism-phasing overlord-transport)))
    (when (and is-tr?
               (not (equal? tag escort-prism-tag))
               (memq cur-sid '(harass-prong-a harass-prong-b))
               (not last-stand-breach?))
      (hash-set! raid-tr-ht tag cur-sid))
    ;; Release Observer/Overseer #2+ out of 'recon-scout once window/threat changes
    (when (and (eq? cur-sid 'recon-scout)
               (not (recon-only-entry? ee))
               (not (hash-has-key? extra-recon-set tag)))
      (set! cur-sid #f))
    (define viper-en
      (if (and (eq? sym 'viper) (hash? u-hash))
          (to-fl (hash-ref u-hash 'energy 0.0) 0.0)
          999.0))
    (when (and (eq? sym 'viper)
               (not skirmish-mode?)
               (not last-stand-breach?)
               has-safe-consume-bldg?
               (fl< viper-en 75.0)) ; physics: <75.0e Viper lacks Abduct (75e) and BlindingCloud (100e)
      (hash-set! viper-consume-ht tag #t))
    (define viper-recharging?
      (and (eq? sym 'viper)
           (hash-has-key? viper-consume-ht tag)
           (cond
             [last-stand-breach?
              (hash-remove! viper-consume-ht tag)
              (when (eq? cur-sid 'detectors-support) (set! cur-sid #f))
              #f]
             [(or (fl>= viper-en 100.0) ; physics: >=100.0e BlindingCloud hysteresis release
                  (and (not has-safe-consume-bldg?) (fl>= viper-en 75.0))) ; physics: >=75.0e Abduct ready without Consume bldg
              (hash-remove! viper-consume-ht tag)
              (when (eq? cur-sid 'detectors-support)
                (assign-tag! reg tag 'main-army frame)
                (set! cur-sid 'main-army))
              #f]
             [(not has-safe-consume-bldg?)
              (hash-remove! viper-consume-ht tag)
              #f]
             [else #t])))
    ;; Release charged HT/Infestor/Viper from 'detectors-support back to 'main-army once charged (or on last-stand breach)
    (when (and (hash-has-key? charging-caster-ht tag)
               (or last-stand-breach?
                   (and (not (caster-energy-charge-hold? ee))
                        (not viper-recharging?))))
      (hash-remove! charging-caster-ht tag)
      (when (eq? cur-sid 'detectors-support)
        (define rel-sid (if last-stand-breach? 'home-defense 'main-army))
        (assign-tag! reg tag rel-sid frame)
        (set! cur-sid rel-sid)))
    (cond
      ;; Leased workers strictly stay in 'home-defense
      [(hash-has-key? leased-set tag)
       (assign-tag! reg tag 'home-defense frame)]
      ;; Hallucinations, Changelings, Observer/Overseer #2+, and Terran CG 9 recon scout -> 'recon-scout (CG 9)
      [(or (recon-only-entry? ee)
           (hash-has-key? extra-recon-set tag))
       (assign-tag! reg tag 'recon-scout frame)]
      ;; <75e recharging Vipers route to 'detectors-support (Consume at safe >500 HP Zerg structure) until >=100e
      [viper-recharging?
       (assign-tag! reg tag 'detectors-support frame 'home-defense)]
      ;; Charging HT (50..71e), <75e Infestor, and <75e Viper (without Consume bldg) route to 'detectors-support
      ;; so 'reinforce-staging combat rally waves stay 100% clean (zero passive-MOVE downgrade!)
      [(caster-energy-charge-hold? ee)
       (hash-set! charging-caster-ht tag #t)
       (assign-tag! reg tag 'detectors-support frame 'home-defense)]
      ;; <=4 pre-morph Corruptors stage safely in 'reinforce-staging
      [(hash-has-key? pre-morph-corruptor-set tag)
       (assign-tag! reg tag 'reinforce-staging frame)]
      ;; Opening/proxy Reapers (>=1 Reaper, even <3 Reapers or after Marine #1 spawns) route directly to 'harass-prong-a
      [(and (eq? sym 'reaper)
            opening-or-proxy-reaper-harass?
            (or (eq? cur-sid 'harass-prong-a)
                (not (fp-active-enemy-combat-within? fp (fp-entry-x ee) (fp-entry-y ee) 14.0)))) ; physics: 14.0t local fight guard
       (set! cur-harass-sup (fl+ cur-harass-sup (fp-entry-sup ee)))
       (assign-tag! reg tag 'harass-prong-a frame)]
      ;; Recheck the actual escort before assigning the first Prism.
      [(and escort-prism-tag
            (equal? tag escort-prism-tag)
            (escort-ready? owned-main-combat-sup owned-ground-sup))
       (assign-tag! reg tag 'main-army frame)]
      ;; Persistent raid transports (2nd+ WarpPrism, drop Medivac/OverlordTransport, or loaded drop) stay in 'harass-prong-a
      [(and is-tr?
            (not (equal? tag escort-prism-tag))
            (not last-stand-breach?)
            (or (hash-has-key? raid-tr-ht tag)
                (hash-has-key? raid-set tag)
                (and (macro-tactical-intent-harass-enabled? intent)
                     (or (not home-breach?) pre10m-bypass-raider-window?)
                     (not (fp-active-enemy-combat-within? fp (fp-entry-x ee) (fp-entry-y ee) 20.0)) ; physics: 20t local combat juggle/pickup guard
                     (or (unit-has-cargo? u-hash)
                         (and (not skirmish-mode?)
                              (or (memq sym '(warp-prism warp-prism-phasing overlord-transport))
                                  (and (eq? sym 'medivac)
                                       pre10m-bypass-raider-window?
                                       (>= ally-medivac-cnt-pre 2))) ; pro-data: >=2 Medivacs allows 1 dedicated pre-10m drop Medivac
                              (< (hash-count raid-tr-ht) 2)))))) ; pro-data: <=2 dedicated raid transports
       ;; Route single harass role strictly to 'harass-prong-a (eliminating CG 0 eviction!)
       (define target-prong 'harass-prong-a)
       (hash-set! raid-tr-ht tag target-prong)
       (assign-tag! reg tag target-prong frame)]
      ;; W62-P1-4A (#5187477): 2nd/3rd Protoss Observers vs confirmed mobile cloak patrol exposed outer bases in 'home-defense
      [(hash-has-key? outer-base-obs-map tag)
       (assign-tag! reg tag 'home-defense frame 'home-defense)]
      ;; Compact 4..6-supply outer-base anti-runby garrison anchored at outer Battery/Bunker/Spine vs mass-Marine/Speedling floods
      [(hash-has-key? outer-runby-garrison-set tag)
       (assign-tag! reg tag 'home-defense frame)]
      ;; Mobile detectors, Overlords & unarmed support escorts -> 'detectors-support
      [(or (hash-ref DETECTOR-OR-SUPPORT-SYMS sym #f) is-tr?)
       (define tether-target
         (if (and (not protoss-multi-obs-cloak-defense?)
                  home-breach? home-has-stealth-threat? (not assigned-home-det?)
                  (not (eq? sym 'overlord)))
             (begin (set! assigned-home-det? #t) 'home-defense)
             'main-army))
       (assign-tag! reg tag 'detectors-support frame tether-target)]
      ;; Maxout cycling raid -> 'harass-prong-a (single harass role, zero CG 0 collision!)
      [(and (macro-tactical-intent-harass-enabled? intent)
            (not home-breach?)
            (hash-has-key? raid-set tag))
       (assign-tag! reg tag 'harass-prong-a frame)]
      ;; Newly spawned or newly hatched combat units (no current owner)
      [(not cur-sid)
       (define hatched-prev-sid (hash-ref cocoon-owners tag #f))
       (when hatched-prev-sid (hash-remove! cocoon-owners tag))
       (define near-main-escort-prism?
         (and escort-prism-entry
              (not outer-siege-regroup?)
              (not home-breach?)
              (eq? (squad-registry-owner-of reg escort-prism-tag) 'main-army)
              (fl<= (dist2d (fp-entry-x ee) (fp-entry-y ee)
                            (fp-entry-x escort-prism-entry) (fp-entry-y escort-prism-entry))
                    14.0))) ; physics: <=14.0t WarpPrism power-field + formation warp-in radius
       (define near-raid-prong
         (and (not skirmish-mode?)
              (not near-main-escort-prism?)
              (pair? base-pts)
              (fl> (min-dist-to-own-bases (fp-entry-x ee) (fp-entry-y ee)) 32.0) ; physics: >32.0t forward drop/flank warp zone
              (or (and (landed-raider? ee)
                       ;; Do not merge separate landings across the map.
                       (or (not raid-member)
                           (fl<= (dist2d (fp-entry-x ee) (fp-entry-y ee)
                                         (fp-entry-x raid-member) (fp-entry-y raid-member))
                                 CONVOY-LINK-DIST-TILES))
                       'harass-prong-a)
                  (for/or ([(tr-t tr-sid) (in-hash raid-tr-ht)])
                    (define tr-e (hash-ref alive-map tr-t #f))
                    (and tr-e (fl<= (dist2d (fp-entry-x ee) (fp-entry-y ee) (fp-entry-x tr-e) (fp-entry-y tr-e)) 12.0) ; physics: 12.0t drop/prism radius
                         tr-sid)))))
       (cond
         [(unit-staging-hold? ee)
          (assign-tag! reg tag 'reinforce-staging frame)]
         [hatched-prev-sid
          (assign-tag! reg tag hatched-prev-sid frame)]
         [(or skirmish-mode? near-main-escort-prism?)
          (assign-tag! reg tag 'main-army frame)]
         [near-raid-prong
          (when (and (not raid-member) (eq? near-raid-prong 'harass-prong-a))
            (set! raid-member ee))
          (assign-tag! reg tag near-raid-prong frame)]
         [(and pre10m-bypass-raider-window?
               (macro-tactical-intent-harass-enabled? intent)
               (eq? sym 'oracle)
               (fl<= (fl+ cur-harass-sup (fp-entry-sup ee)) 8.0) ; pro-data: <=8.0 supply pre-10m Oracle bypass raider cap
               (not (fp-active-enemy-combat-within? fp (fp-entry-x ee) (fp-entry-y ee) 16.0))) ; physics: 16.0t local AA fight guard
          (set! cur-harass-sup (fl+ cur-harass-sup (fp-entry-sup ee)))
          (assign-tag! reg tag 'harass-prong-a frame)]
         [(or outer-siege-regroup?
              home-def-trickle-muster-hold?
              outer-base-wave-muster-hold?
              onbase-tank-sync-muster-hold?
              (and home-camp-counter-wave-hold?
                   (pair? siege-locus-xy)
                   (fl> (dist2d (fp-entry-x ee) (fp-entry-y ee) (car siege-locus-xy) (cdr siege-locus-xy)) 16.0))) ; physics: >16.0t rear spawn batches counter-wave
          (assign-tag! reg tag 'reinforce-staging frame)]
         [home-breach?
          (assign-tag! reg tag 'home-defense frame)]
         [(and (macro-tactical-intent-harass-enabled? intent)
               (hash-ref HARASS-CANDIDATE-SYMS sym #f)
               (not (fp-active-enemy-combat-within? fp (fp-entry-x ee) (fp-entry-y ee) 20.0)) ; physics: never split units in active local combat
               (or (not (memq sym '(reaper hellion)))
                   (>= total-combat-sup 24.0) ; pro-data: keep early <24 supply ground armies cohesive against lone 1-2 unit peel
                   (>= total-harass-cand-cnt 3)) ; pro-data: >=3 dedicated harassers form a full harass squad
               (or has-non-harass-core?
                   (and (fl< (fl+ cur-harass-sup (fp-entry-sup ee))
                             (fl* HARASS-MAX-SUPPLY-FRAC total-combat-sup))
                        (>= total-combat-sup 24.0)))) ; pro-data: split mobile harassers when ground core exists or >=24 sup
          (set! cur-harass-sup (fl+ cur-harass-sup (fp-entry-sup ee)))
          (assign-tag! reg tag 'harass-prong-a frame)]
         [else
          (assign-tag! reg tag 'reinforce-staging frame)])]
      [else (void)]))

  ;; 3. Emergency Home-Defense Escalation & Post-Threat Re-Merge
  (define (entries-for sid)
    (for/fold ([acc '()]) ([t (in-list (squad-registry-tags-for reg sid))])
      (define ee (hash-ref alive-map t #f))
      (if ee (cons ee acc) acc)))

  ;; Only pull weapon-domain-reachable defenders when home breach consists solely of flying enemies!
  (define home-breach-flying-only?
    (and home-breach?
         (pair? home-enemies)
         (for/and ([he (in-list home-enemies)])
           (enemy-rec-flying? he))))

  ;; W56-P0-2B (#5185188): Prevent winning late-game closeout 'main-army home-recall yo-yo on tiny perimeter pokes.
  ;; When >=1.50x global army value, >=60 supply, >=3 grounded THs (>=2 unbreached), and home poke <=12.0 sup
  ;; (<0.25x main-army sup), route fresh 'reinforce-staging / 'home-defense spawns to clear the poke while
  ;; 'main-army stays committed on finishing the opponent!
  (define decisive-closeout-small-home-poke?
    (and home-breach?
         (not skirmish-mode?)
         (not last-th-existential-breach?)
         (not core-th-critically-breached?)
         (>= grounded-th-cnt 3) ; pro-data: >=3 grounded TownHalls ensures >=2 safe bases during perimeter poke
         (let* ([main-dcp (filter (lambda (ee) (not (memq (fp-entry-sym ee) '(scv probe drone drone-burrowed))))
                                  (entries-for 'main-army))]
                [msup-dcp (for/fold ([ms 0.0]) ([ee (in-list main-dcp)]) (fl+ ms (flmax 0.5 (fp-entry-sup ee))))]
                [enemy-home-poke-sup enemy-home-poke-sup-pre]
                [unbreached-th-cnt-dcp
                 (for/sum ([th (in-list grounded-ally-ths-pre)])
                   (define tx0 (rec-x th (car home-xy)))
                   (define ty0 (rec-y th (cdr home-xy)))
                   (if (for/or ([he (in-list real-home-combat-enemies)])
                         (fl<= (dist2d tx0 ty0 (rec-x he tx0) (rec-y he ty0)) 16.0)) ; physics: <=16.0t TownHall breach radius
                       0 1))]
                [ally-val-dcp (flmax (fp-ally-army-val fp) (fl* total-combat-sup 62.5))] ; physics: 62.5 res/supply army value floor
                [enemy-val-dcp (flmax 150.0 (flmax vis-enemy-combat-val
                                                   (flmax 0.0 (owm-tactical-context-believed-army-val owm-ctx))))]
                [global-parity-dcp (fl/ ally-val-dcp enemy-val-dcp)])
           (and (pair? main-dcp)
                (>= unbreached-th-cnt-dcp 2) ; physics: >=2 unbreached TownHalls (not threatening last 2 THs)
                (fl>= (flmax msup-dcp total-combat-sup) TVT-LATE-CLOSEOUT-MIN-SUPPLY) ; pro-data: >=60.0 combat supply
                (fl>= global-parity-dcp 1.50) ; governor-param: >=1.50x global army value decisive closeout lead
                (fl<= enemy-home-poke-sup 12.0) ; pro-data: <=12.0 enemy supply small perimeter poke
                (fl< enemy-home-poke-sup (fl* 0.25 (flmax 1.0 msup-dcp))))))) ; governor-param: <0.25x main-army supply

  (define proportional-home-peel-active? #f)
  (define home-peel-hyst-locked? #f)

  ;; Keep the counterattack if even the full local army has to regroup.
  (define recall-ground-raiders?
    (and ground-defense-base (not outer-siege-regroup?) (not decisive-closeout-small-home-poke?)))
  (when recall-ground-raiders?
    (for ([ee (in-list (entries-for 'harass-prong-a))] #:when (needed-at-breach? ee))
      (assign-tag! reg (fp-entry-tag ee) 'home-defense frame)))

  (when home-breach?
    (define (non-worker-def-entry? ee)
      (not (memq (fp-entry-sym ee) '(scv probe drone drone-burrowed))))
    (define (entry-def-val ee)
      (flmax 25.0 (sim-unit-profile-value (lookup-sim-unit-profile (fp-entry-sym ee))))) ; physics: 25.0 min combat unit value
    ;; Ground and air weapons can both defend against a Colossus.
    ;; Only actual flyers require AA. Limit the credit for air-only
    ;; defenders so they cannot cover the Colossus's ground escorts.
    (define dual-val
      (if primary-breach-cluster
          (home-breach-cluster-dual-target-val primary-breach-cluster)
          0.0))
    (define air-only-room
      (fl* COUNTER-DROP-DEFENSE-POWER-MULT (fl+ dual-val combined-breach-fly-val)))
    (define hd-enemy-x
      (if primary-breach-cluster
          (home-breach-cluster-cx primary-breach-cluster)
          (if (pair? home-enemies) (rec-x (car home-enemies) SC2-DEFAULT-HOME-BASE-X) SC2-DEFAULT-HOME-BASE-X)))
    (define hd-enemy-y
      (if primary-breach-cluster
          (home-breach-cluster-cy primary-breach-cluster)
          (if (pair? home-enemies) (rec-y (car home-enemies) SC2-DEFAULT-HOME-BASE-Y) SC2-DEFAULT-HOME-BASE-Y)))
    ;; Keep a local wing together while a detector exposes defenders.
    ;; Micro picks ready shooters. These escorts cannot cover ground damage.
    (define exposed-defense?
      (and (pair? (frame-perception-enemy-detectors fp))
           (fp-grid-ormap-within
            (frame-perception-enemy-all-grid fp) hd-enemy-x hd-enemy-y SIM-DETECTOR-RADIUS
            (lambda (e _d2) (exposing-detector? fp e)) #:include-bldgs? #f)))
    (define (covers-defenders? ee)
      (and exposed-defense? (ally-entry-has-aa-dps? ee)
           (fl<= (dist2d (fp-entry-x ee) (fp-entry-y ee) hd-enemy-x hd-enemy-y)
                 SIM-DETECTOR-RADIUS)))
    (define (defense-credit! ee value)
      (cond
        [(and (fl<= dual-val 0.0) (fl<= combined-breach-fly-val 0.0)
              (not (ally-entry-has-gnd-dps? ee)) (covers-defenders? ee)) 0.0]
        [(or (fl<= dual-val 0.0) (ally-entry-has-gnd-dps? ee)) value]
        [(ally-entry-has-aa-dps? ee)
         (define used (flmin air-only-room value))
         (set! air-only-room (fl- air-only-room used))
         used]
        [else 0.0]))
    (define (can-defend? ee)
      (cond
        [home-breach-flying-only? (ally-entry-has-aa-dps? ee)]
        [(fl> dual-val 0.0)
         (or (ally-entry-has-gnd-dps? ee)
             (and (fl> air-only-room 0.0) (ally-entry-has-aa-dps? ee)))]
        [else (or (fl<= combined-breach-val 0.0)
                  (fl> combined-breach-fly-val 0.0)
                  (ally-entry-has-gnd-dps? ee)
                  (covers-defenders? ee))]))
    ;; Return fighters whose last legal target left the breach before
    ;; measuring the defenders already present. Keep support assignments.
    (define-values (released hd-pre0)
      (partition (lambda (ee)
                   (and (not (can-defend? ee))
                        (ally-entry-has-aa-dps? ee)
                        (not (ally-entry-has-gnd-dps? ee))))
                 (filter non-worker-def-entry? (entries-for 'home-defense))))
    (for ([ee (in-list released)])
      (define tag (fp-entry-tag ee))
      (hash-remove! peeled-main-ht tag)
      (assign-tag! reg tag (if (unit-staging-hold? ee) 'reinforce-staging 'main-army) frame))
    (define reinf-pre0
      (filter (lambda (ee) (and (non-worker-def-entry? ee) (not (unit-staging-hold? ee))))
              (entries-for 'reinforce-staging)))
    (define main-pre0 (filter non-worker-def-entry? (entries-for 'main-army)))
    (define-values (mcx-pre0 mcy-pre0 _msup-pre0 _msp-pre0)
      (entries-centroid-and-supply main-pre0 (car home-xy) (cdr home-xy)))
    (define-values (cur-hd-val-pre0 cur-hd-aa-val-pre0)
      (for/fold ([hv 0.0] [av 0.0]) ([ee (in-list hd-pre0)])
        (define v (entry-def-val ee))
        (values (fl+ hv (defense-credit! ee v))
                (if (ally-entry-has-aa-dps? ee) (fl+ av v) av))))
    (define already-peeled-mval-pre0
      (for/fold ([pmv 0.0]) ([ee (in-list hd-pre0)])
        (if (hash-has-key? peeled-main-ht (fp-entry-tag ee)) (fl+ pmv (entry-def-val ee)) pmv)))
    (define reinf-val-pre0
      (for/fold ([rv 0.0]) ([ee (in-list reinf-pre0)]) (fl+ rv (entry-def-val ee))))
    (define main-val-pre0
      (for/fold ([mv 0.0]) ([ee (in-list main-pre0)]) (fl+ mv (entry-def-val ee))))
    (define tot-mobile-val-pre0 (fl+ cur-hd-val-pre0 (fl+ reinf-val-pre0 main-val-pre0)))
    (define eff-main-val-pre0 (fl+ main-val-pre0 already-peeled-mval-pre0))
    (define primary-base-xy
      (or (and primary-breach-cluster (home-breach-cluster-base-xy primary-breach-cluster))
          (and (pair? breach-base-anchors)
               (argmin (lambda (bp) (dist2d hd-enemy-x hd-enemy-y (car bp) (cdr bp)))
                       breach-base-anchors))
          (cons hd-enemy-x hd-enemy-y)))
    (define main-dist-to-breach
      (dist2d mcx-pre0 mcy-pre0 (car primary-base-xy) (cdr primary-base-xy)))
    (define small-outer-poke-local-carve?
      (and small-outer-home-poke-10sup?
           (pair? main-pre0)
           (pair? breach-clusters)
           (fl>= total-combat-sup 16.0) ; pro-data: >=16.0 total combat supply supports local 1.3..1.6x poke carve without main hijack
           (fl> main-dist-to-breach 18.0))) ; physics: >18.0t separation forbids yanking staging/mid-map main-army onto <=10-sup outer poke
    (define proportional-home-peel?
      (or small-outer-poke-local-carve?
          (and (pair? main-pre0)
               (pair? breach-clusters)
               (not threatens-last-2-ths?)
               (fl<= strongest-breach-val (fl* 0.45 (flmax 1.0 tot-mobile-val-pre0))) ; governor-param: <=0.45x total mobile combat value bounded breach
               (fl<= supported-breach-val (fl* 0.45 (flmax 1.0 eff-main-val-pre0))) ; governor-param: <=0.45x main-army combined breach
               (fl> main-dist-to-breach 22.0) ; physics: >22.0t main-army distance from breached base
               (fl> (min-dist-to-own-bases mcx-pre0 mcy-pre0) 22.0)))) ; physics: >22.0t forward outside all owned bases (never idle at Natural)
    (set! proportional-home-peel-active? proportional-home-peel?)
    (define hd-early-wipe-latched-pre?
      (and (not core-breach-blocks-retreat-latch?)
           (<= frame (hash-ref v-sweep-ht '(early-wipe-disengage-until . home-defense) -9999))))
    (define hd-def-outnumbered-latched-pre?
      (and (not core-breach-blocks-retreat-latch?)
           (eq? (hash-ref v-sweep-ht '(defend-outnumbered-retreat . home-defense) #f) #t)
           (fl< pooled-siege-parity DEFEND-OUTNUMBERED-EXIT-PARITY)))
    (define hd-cohort-retreat-latched-pre?
      (and (not core-breach-blocks-retreat-latch?)
           (let ([cr (hash-ref v-sweep-ht '(cohort-retreat-latch . home-defense) #f)])
             (and (vector? cr) (>= (vector-length cr) 3) (<= frame (vector-ref cr 2))))))
    (cond
      ;; W56-P0-2B: Decisive winning closeout keeps 'main-army committed; only home 'reinforce-staging clears small poke
      [decisive-closeout-small-home-poke?
       (unless (or outer-siege-regroup? home-camp-counter-wave-hold?
                   hd-early-wipe-latched-pre? hd-def-outnumbered-latched-pre?
                   hd-cohort-retreat-latched-pre?)
         (for ([ee (in-list reinf-pre0)]
               #:when (and (can-defend? ee)
                           (or (fl<= (min-dist-to-own-bases (fp-entry-x ee) (fp-entry-y ee)) OWN-TERRITORY-RADIUS-TILES)
                               (fl> (dist2d (fp-entry-x ee) (fp-entry-y ee) mcx-pre0 mcy-pre0) 22.0)))) ; physics: 22.0t forward link radius
           (assign-tag! reg (fp-entry-tag ee) 'home-defense frame)))]
      ;; W69-P0-1: Proportional 1.30x local intercept carving with In-Transit Hysteresis Lock (zero mid-map main-army yo-yo!)
      [proportional-home-peel?
       (define req-hd-val (fl* COUNTER-DROP-DEFENSE-POWER-MULT combined-breach-val))
       (define req-aa-val
         (if (fl> combined-breach-fly-val 0.0) (fl* COUNTER-DROP-DEFENSE-POWER-MULT combined-breach-fly-val) 0.0))
       (define tot-cnt-pre0 (+ (length hd-pre0) (length reinf-pre0) (length main-pre0)))
       (define min-fp8-cnt-pre0 (if (>= tot-cnt-pre0 8) 4 1)) ; pro-data: >=4 FP8 defender cohort when live-combat>=8
       (define hd-in-transit?
         (for/or ([ee (in-list hd-pre0)])
           (fl> (dist2d (fp-entry-x ee) (fp-entry-y ee) hd-enemy-x hd-enemy-y) 12.0))) ; physics: >12.0t interceptors en route to breach
       (define hd-budget-covered?
         (and (fl>= cur-hd-val-pre0 req-hd-val)
              (fl>= cur-hd-aa-val-pre0 req-aa-val)
              (>= (length hd-pre0) min-fp8-cnt-pre0)))
       (define lock-until (hash-ref v-sweep-ht 'home-peel-lock-until -9999))
       (define locked-thr (to-fl (hash-ref v-sweep-ht 'home-peel-locked-threat-val 0.0) 0.0))
       (define in-transit-hyst-locked?
         (or hd-budget-covered?
             (and hd-in-transit?
                  (<= frame lock-until)
                  (fl>= cur-hd-val-pre0 (fl* 0.85 req-hd-val)) ; governor-param: 0.85x in-transit hysteresis budget floor
                  (fl>= cur-hd-aa-val-pre0 (fl* 0.85 req-aa-val)) ; governor-param: 0.85x in-transit AA hysteresis floor
                  (>= (length hd-pre0) min-fp8-cnt-pre0)
                  (fl<= combined-breach-val (fl* 1.25 (flmax 1.0 locked-thr)))))) ; governor-param: >1.25x threat escalation breaks lock
       (set! home-peel-hyst-locked? in-transit-hyst-locked?)
       (when (and (not in-transit-hyst-locked?)
                  (not (eq? (macro-tactical-intent-posture intent) 'cheese-commit)))
         (define max-poke-def-sup
           (if small-outer-poke-local-carve?
               (flmax 6.0 (fl* 1.60 enemy-home-poke-sup-pre)) ; pro-data: 1.3..1.6x threat-supply local carve ceiling (>=6.0 FP8 floor)
               +inf.0))
         (peel-proportional-home-defenders!
          reg frame hd-enemy-x hd-enemy-y combined-breach-val combined-breach-fly-val
          hd-pre0 reinf-pre0 main-pre0
          #:eligible? can-defend? #:credit! defense-credit!
          #:defense-value cur-hd-val-pre0 #:anti-air-value cur-hd-aa-val-pre0
          #:peeled-main-ht peeled-main-ht
          #:max-total-def-sup max-poke-def-sup)
         (when (pair? (filter non-worker-def-entry? (entries-for 'home-defense)))
           (hash-set! v-sweep-ht 'home-peel-lock-until (+ frame 112)) ; governor-param: 5.0s (112f) in-transit peel hysteresis lock
           (hash-set! v-sweep-ht 'home-peel-locked-threat-val combined-breach-val)))]
      ;; Full-army / existential breach (>0.45x combined threat, last-2-THs threat, or main-army right on breached base <=22t)
      [else
       (unless (or outer-siege-regroup? home-camp-counter-wave-hold?
                   (and (not bounded-local-raid?) (or home-def-trickle-muster-hold? outer-base-wave-muster-hold?))
                   hd-early-wipe-latched-pre? hd-def-outnumbered-latched-pre?
                   hd-cohort-retreat-latched-pre?)
         (for ([ee (in-list reinf-pre0)]
               #:when (can-defend? ee))
           (assign-tag! reg (fp-entry-tag ee) 'home-defense frame)))
       ;; A lone guard can survive an air raid without stopping the
       ;; attacker from killing workers. Pair it with the fastest mobile
       ;; reinforcement before simulating the defense. Judge the attack
       ;; at the staffed line independently of other perimeter contacts.
       (when (and primary-breach-cluster
                  (home-breach-cluster-flying-only? primary-breach-cluster)
                  (positive? (home-breach-cluster-exposed-workers primary-breach-cluster))
                  (not (eq? (macro-tactical-intent-posture intent) 'cheese-commit))
                  (for/or ([enemy (in-list (home-breach-cluster-enemies primary-breach-cluster))])
                    (positive? (sim-unit-profile-gnd-hits (lookup-sim-unit-profile (rec-sym enemy))))))
         (define guards (filter ally-entry-has-aa-dps? (entries-for 'home-defense)))
         (when (and (pair? guards) (null? (cdr guards))
                    (fl< (entry-def-val (car guards))
                         (fl* COUNTER-DROP-DEFENSE-POWER-MULT
                              (home-breach-cluster-air-threat-val primary-breach-cluster))))
           (define candidates
             (for/list ([ee (in-list main-pre0)]
                        #:when (and (ally-entry-has-aa-dps? ee)
                                    (not (hash-ref SLOW-SIEGE-NO-PEEL-SYMS (fp-entry-sym ee) #f))))
               ee))
           (when (pair? candidates)
             (define partner (argmin (lambda (ee) (mobile-defense-eta ee hd-enemy-x hd-enemy-y))
                                     candidates))
             (assign-tag! reg (fp-entry-tag partner) 'home-defense frame))))
       (define hd-tags (squad-registry-tags-for reg 'home-defense))
       (define hd-verdict
         (evaluate-perception-engagement fp hd-tags hd-enemy-x hd-enemy-y
                                         #:ally-upgrades ally-upgrades
                                         #:enemy-upgrades enemy-upgs
                                         #:chokes chokes
                                         #:allow-orbital-scan? (macro-tactical-intent-allow-orbital-scan? intent)
                                         #:posture 'defend-rush))
       (when (and (not (eq? (macro-tactical-intent-posture intent) 'cheese-commit))
                  (or (null? hd-tags)
                      (fl< (sim-verdict-trade-ratio hd-verdict) 1.0) ; governor-param: 1.0x parity floor
                      (fl< (sim-verdict-surviving-value-frac hd-verdict) 0.35))) ; governor-param: home defense emergency threshold
         (for ([ee (in-list (entries-for 'main-army))]
               #:when (can-defend? ee))
           (assign-tag! reg (fp-entry-tag ee) 'home-defense frame)))]))

  (define prev-door-tag (hash-ref v-sweep-ht 'choke-door-tag #f))
  (define guard-between-waves?
    (update-ground-pressure! v-sweep-ht frame guard-base close-ground-count))
  ;; A one-base wall can be well outside the mining line's defense radius.
  ;; Track melee pressure there separately, so a scout at either location
  ;; cannot extend the other location's garrison.
  (define wall-site (and guard-base confirmed-door))
  (define wall-radius 11.0) ; physics: same runby radius as occupied-wall-guard
  (define wall-attackers
    (if wall-site
        (for/sum ([e (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp)
                                                    (car wall-site) (cdr wall-site) wall-radius
                                                    #:include-bldgs? #f))]
                  #:when (and (memq (fp-entry-sym e) '(zergling zealot))
                              (not (entry-is-hallucination? e))))
          1)
        0))
  (define wall-pressure?
    (update-ground-pressure! v-sweep-ht frame wall-site wall-attackers 'wall-pressure))
  (define back-up-door?
    (and wall-pressure? (not guard-between-waves?) (not home-breach?)
         (not outer-siege-regroup?) (not (macro-tactical-intent-timing-attack-ready? intent))))
  (define (wall-support? ee)
    (and back-up-door? (memq (fp-entry-sym ee) '(zealot adept stalker))
         (fl<= (dist2d (fp-entry-x ee) (fp-entry-y ee) (car wall-site) (cdr wall-site))
               wall-radius)))
  (define (local-guard? ee)
    (or (wall-support? ee)
        (and guard-between-waves?
             (near-guard-base? guard-base ee)
             (ally-entry-has-gnd-dps? ee))))
  (when (and (or guard-between-waves? back-up-door?) (not home-breach?))
    (for ([ee (in-list (entries-for 'main-army))] #:when (local-guard? ee))
      (assign-tag! reg (fp-entry-tag ee) 'home-defense frame)))
  (when (and (not home-breach?) (not home-recently-threatened?))
    (hash-clear! peeled-main-ht)
    (hash-remove! v-sweep-ht 'home-peel-lock-until)
    (hash-remove! v-sweep-ht 'home-peel-locked-threat-val)
    (for ([ee (in-list (entries-for 'home-defense))])
      (define t (fp-entry-tag ee))
      (when (and (not (hash-has-key? leased-set t))
                 (not (local-guard? ee))
                 (not (hash-has-key? outer-base-obs-map t))
                 (not (hash-has-key? outer-runby-garrison-set t))
                 (not (equal? t prev-door-tag))
                 (tenure-unlocked? reg t frame))
        (assign-tag! reg t (if (unit-staging-hold? ee) 'reinforce-staging 'main-army) frame))))

  ;; 4. Convoy Merge Law ('reinforce-staging -> 'main-army, eliminating DRIP_FEED_COLLAPSE)
  (define hd-early-wipe-latched?
    (and (not skirmish-mode?)
         (not core-breach-blocks-retreat-latch?)
         (<= frame (hash-ref v-sweep-ht '(early-wipe-disengage-until . home-defense) -9999))))
  (define main-early-wipe-latched?
    (and (not skirmish-mode?)
         (not core-breach-blocks-retreat-latch?)
         (<= frame (hash-ref v-sweep-ht '(early-wipe-disengage-until . main-army) -9999))))
  (define hd-def-outnumbered-latched?
    (and (not skirmish-mode?)
         (not core-breach-blocks-retreat-latch?)
         (eq? (hash-ref v-sweep-ht '(defend-outnumbered-retreat . home-defense) #f) #t)
         (fl< pooled-siege-parity DEFEND-OUTNUMBERED-EXIT-PARITY)))
  (define main-def-outnumbered-latched?
    (and (not skirmish-mode?)
         (not core-breach-blocks-retreat-latch?)
         (eq? (hash-ref v-sweep-ht '(defend-outnumbered-retreat . main-army) #f) #t)
         (or (not (and home-breach? (pair? siege-locus-xy)))
             (fl< pooled-siege-parity DEFEND-OUTNUMBERED-EXIT-PARITY))))
  (define hd-cohort-retreat-latched?
    (and (not skirmish-mode?)
         (not core-breach-blocks-retreat-latch?)
         (let ([cr (hash-ref v-sweep-ht '(cohort-retreat-latch . home-defense) #f)])
           (and (vector? cr) (>= (vector-length cr) 3) (<= frame (vector-ref cr 2))))))
  (define main-cohort-retreat-latched?
    (and (not skirmish-mode?)
         (not core-breach-blocks-retreat-latch?)
         (let ([cr (hash-ref v-sweep-ht '(cohort-retreat-latch . main-army) #f)])
           (and (vector? cr) (>= (vector-length cr) 3) (<= frame (vector-ref cr 2))))))
  (define active-siege-xy
    (and (or outer-siege-regroup? home-camp-counter-wave-hold? home-def-trickle-muster-hold?
             outer-base-wave-muster-hold? onbase-tank-sync-muster-hold?
             hd-early-wipe-latched? main-early-wipe-latched?
             hd-def-outnumbered-latched? main-def-outnumbered-latched?
             hd-cohort-retreat-latched? main-cohort-retreat-latched?)
         siege-locus-xy))
  (define stage-anchor0
    (compute-safe-staging-anchor fp base-pts SC2-DEFAULT-ENEMY-BASE-X SC2-DEFAULT-ENEMY-BASE-Y
                                 #:home-xy home-xy
                                 #:under-siege-xy active-siege-xy))
  (define non-recon-eligible
    (filter (lambda (ee) (not (recon-only-entry? ee))) eligible-entries))
  (define-values (all-cx0 all-cy0 _all-sup0 _all-sp0)
    (entries-centroid-and-supply non-recon-eligible (car stage-anchor0) (cdr stage-anchor0)))
  (define obj-xy
    (resolve-primary-objective reg fp intent owm owm-ctx base-pts stage-anchor0 all-cx0 all-cy0 frame
                               #:home-scout home-scout
                               #:winning-sweep-active? (or winning-endgame-sweep-active? late-zero-mobile-closeout?)
                               #:proportional-home-peel? proportional-home-peel-active?))
  (define stage-anchor
    (or (and (not home-breach?) (not home-recently-threatened?)
             (not active-siege-xy)
             (eq? (macro-tactical-intent-posture intent) 'macro-expand)
             (not (macro-tactical-intent-timing-attack-ready? intent))
             (mining-line-stage fp home-xy v-sweep-ht))
        (compute-safe-staging-anchor fp base-pts (car obj-xy) (cdr obj-xy)
                                     #:home-xy home-xy
                                     #:under-siege-xy active-siege-xy)))
  ;; W64-P1-4 & W68-P0-2: Clamp any outer-base / off-base reinforcement or regroup muster anchor strictly outside <=14.0t enemy weapon range
  (define (clamp-muster-outside-enemy-14t cand-xy fallback-xy)
    (define px (car cand-xy))
    (define py (cdr cand-xy))
    (if (not (fp-active-enemy-combat-within? fp px py OFFBASE-MUSTER-ENEMY-CLEAR-DIST))
        cand-xy
        (let* ([near-ec
                (for/fold ([best #f] [bd 16.0] #:result best) ; physics: 16.0t nearest active enemy combat scan
                          ([ee (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp) px py 16.0))])
                  (if (and (not (fp-entry-bldg? ee))
                           (fp-entry-combat? ee)
                           (not (entry-is-hallucination? ee)))
                      (let ([d0 (dist2d px py (fp-entry-x ee) (fp-entry-y ee))])
                        (if (fl< d0 bd) (values ee d0) (values best bd)))
                      (values best bd)))])
          (if (not near-ec)
              fallback-xy
              (let* ([ex0 (fp-entry-x near-ec)]
                     [ey0 (fp-entry-y near-ec)]
                     [dx (fl- (car fallback-xy) ex0)]
                     [dy (fl- (cdr fallback-xy) ey0)]
                     [dd (flmax 1.0 (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))]
                     [sx (clamp-fl (fl+ ex0 (fl* OFFBASE-MUSTER-SAFE-STANDOFF (fl/ dx dd))) 8.0 248.0)]
                     [sy (clamp-fl (fl+ ey0 (fl* OFFBASE-MUSTER-SAFE-STANDOFF (fl/ dy dd))) 8.0 248.0)])
                (if (fp-active-enemy-combat-within? fp sx sy OFFBASE-MUSTER-ENEMY-CLEAR-DIST)
                    fallback-xy
                    (cons sx sy)))))))
  ;; Clamp clean cohort retreat & siege muster anchor strictly outside Tempest 14t (16.5t), Tank 13t (15.5t), & Lurker/Liberator 10t (12.5t) fire rings!
  (define (clamp-retreat-outside-siege-rings cand-xy fallback-xy)
    (define c1 (clamp-muster-outside-enemy-14t cand-xy fallback-xy))
    (define px (car c1))
    (define py (cdr c1))
    (let-values ([(hit-e hit-r)
                  (for/fold ([best-e #f] [best-r 0.0])
                            ([ee (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp) px py 19.5))]) ; physics: 19.5t Tempest/Tank/Lurker/Liberator fire-ring scan
                    (define es (fp-entry-sym ee))
                    (define req-r
                      (cond
                        [(entry-is-hallucination? ee) 0.0]
                        [(eq? es 'tempest) COHORT-RETREAT-TEMPEST-CLEAR-DIST]
                        [(eq? es 'siege-tank-sieged) COHORT-RETREAT-TANK-CLEAR-DIST]
                        [(memq es '(lurker-burrowed lurker-mp-burrowed liberator-ag)) COHORT-RETREAT-LURKER-CLEAR-DIST]
                        [else 0.0]))
                    (if (and (fl> req-r 0.0)
                             (fl< (dist2d px py (fp-entry-x ee) (fp-entry-y ee)) req-r)
                             (fl>= req-r best-r))
                        (values ee req-r)
                        (values best-e best-r)))])
      (if (not hit-e)
          c1
          (let* ([ex0 (fp-entry-x hit-e)]
                 [ey0 (fp-entry-y hit-e)]
                 [dx (fl- (car fallback-xy) ex0)]
                 [dy (fl- (cdr fallback-xy) ey0)]
                 [dd (flmax 1.0 (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))]
                 [sx (clamp-fl (fl+ ex0 (fl* (fl+ hit-r 1.0) (fl/ dx dd))) 8.0 248.0)] ; physics: +1.0t clearance buffer outside Tempest/Tank/Lurker ring
                 [sy (clamp-fl (fl+ ey0 (fl* (fl+ hit-r 1.0) (fl/ dy dd))) 8.0 248.0)])
            (cons sx sy)))))
  ;; Safe rear-of-base muster anchor behind safest owned TownHall away from siege-locus-xy (W47-OPEN-6, W52-P0-3 & W68-P0-2)
  (define (compute-rear-muster-behind-intact-base threat-xy)
    (if (not (pair? threat-xy))
        stage-anchor
        (let* ([sx0 (car threat-xy)]
               [sy0 (cdr threat-xy)]
               [d-stage-siege (dist2d (car stage-anchor) (cdr stage-anchor) sx0 sy0)]
               [d-home-siege (dist2d (car home-xy) (cdr home-xy) sx0 sy0)]
               [raw-pt
                (if (and safe-main-nat-unbreached?
                         (fl>= d-stage-siege 18.0) ; physics: >=18.0t safe spine clearance
                         (fl>= d-stage-siege d-home-siege))
                    stage-anchor
                    (let* ([cand-ths (if (pair? live-th-pts) live-th-pts base-pts)]
                           [safe-th
                            (if (or (null? cand-ths) (fl>= d-home-siege 14.0)) ; physics: prefer Main TH when >=14.0t clear of outer breach
                                home-xy
                                (argmax (lambda (bp) (dist2d (car bp) (cdr bp) sx0 sy0)) cand-ths))]
                           [bx (car safe-th)]
                           [by (cdr safe-th)]
                           [vx (fl- bx sx0)]
                           [vy (fl- by sy0)]
                           [vd (flmax 1.0 (flsqrt (fl+ (fl* vx vx) (fl* vy vy))))])
                      (cons (clamp-fl (fl+ bx (fl* 5.0 (fl/ vx vd))) 8.0 248.0) ; physics: 5.0t rear-of-base muster pocket
                            (clamp-fl (fl+ by (fl* 5.0 (fl/ vy vd))) 8.0 248.0))))])
          (clamp-muster-outside-enemy-14t raw-pt home-xy))))
  (define shared-rear-muster-anchor
    (if (and (or home-def-trickle-muster-hold? outer-base-wave-muster-hold?
                 hd-early-wipe-latched? main-early-wipe-latched?
                 hd-def-outnumbered-latched? main-def-outnumbered-latched?
                 hd-cohort-retreat-latched? main-cohort-retreat-latched?)
             (pair? siege-locus-xy))
        (compute-rear-muster-behind-intact-base siege-locus-xy)
        stage-anchor))

  (define (corridor-interdicted-3pt? rx ry mx my [radius CONVOY-INTERDICT-RADIUS])
    (and (fl> (dist2d rx ry mx my) CONVOY-LINK-DIST-TILES)
         (for/or ([frac (in-list '(0.25 0.50 0.75))]) ; physics: 25%, 50%, 75% convoy corridor checkpoints
           (define sx (fl+ rx (fl* frac (fl- mx rx))))
           (define sy (fl+ ry (fl* frac (fl- my ry))))
           (fp-active-enemy-combat-within? fp sx sy radius))))

  ;; Keep the home retreat anchor separate. Never send the escort to a
  ;; planned coordinate when the actual producer is missing or unsafe.
  (define opening-rally
    (and (muster-intent? intent)
         (not (or home-breach? skirmish-mode? active-siege-xy))
         (pair? base-pts)
         (not home-recently-threatened?)
         (for/or ([e (in-vector (spatial-grid-entries (frame-perception-ally-all-grid fp)))]
                  #:when (and (eq? (fp-entry-sym e) (muster-intent-producer intent))
                              (fp-entry-bldg? e) (not (fp-entry-air? e))))
           (define b (fp-entry-unit e))
           (define x (fp-entry-x e))
           (define y (fp-entry-y e))
           (and (hash-ref b 'powered? (hash-ref b 'is-powered #t))
                (fl> (min-dist-to-own-bases x y) 38.0) ; physics: outside home defense
                (not (fp-active-enemy-combat-within? fp x y OFFBASE-MUSTER-ENEMY-CLEAR-DIST))
                (not (corridor-interdicted-3pt? (car home-xy) (cdr home-xy) x y))
                (rally-point fp x y (car home-xy) (cdr home-xy))))))

  ;; W47-OPEN-6: Demote isolated rear main-army stragglers (>14.0t behind cluster vanguard, <6.0 local ally sup)
  ;; walking through contested territory or >24.0t trailing at home back into 'reinforce-staging convoy!
  (let* ([raw-main-es (entries-for 'main-army)])
    (when (and (not skirmish-mode?)
               (not home-breach?)
               (not (eq? (macro-tactical-intent-posture intent) 'cheese-commit))
               (pair? base-pts)
               (pair? raw-main-es))
      (define-values (rmcx rmcy rmsup _rmsp)
        (entries-centroid-and-supply raw-main-es (car stage-anchor) (cdr stage-anchor)))
      (when (fl>= rmsup 12.0) ; pro-data: >=12.0-sup main-army activates isolated rear straggler re-staging
        (define-values (rmvx rmvy _rmvsup)
          (compute-vanguard-locus-and-supply raw-main-es (car obj-xy) (cdr obj-xy) rmcx rmcy))
        (define d-vg-home (min-dist-to-own-bases rmvx rmvy))
        (for ([ee (in-list raw-main-es)])
          (define t (fp-entry-tag ee))
          (define esym (fp-entry-sym ee))
          (define ux (fp-entry-x ee))
          (define uy (fp-entry-y ee))
          (define d-vg (dist2d ux uy rmvx rmvy))
          (define d-u-home (min-dist-to-own-bases ux uy))
          (when (and (not (equal? t escort-prism-tag))
                     (not (memq esym '(siege-tank-sieged lurker-burrowed lurker-mp-burrowed)))
                     (not (hash-ref DETECTOR-OR-SUPPORT-SYMS esym #f))
                     (not (memq esym '(viper infestor infestor-burrowed high-templar raven oracle)))
                     (fl> d-vg 14.0) ; physics: >14.0t behind cluster vanguard median
                     (fl< d-u-home (fl- d-vg-home 10.0)) ; physics: >10.0t closer to own bases than forward vanguard
                     (fl<= d-u-home OWN-TERRITORY-RADIUS-TILES)
                     (not (fp-active-enemy-combat-within? fp ux uy 10.0)) ; physics: >10.0t clear of active close fight
                     (or (fl> d-vg 24.0) ; physics: >24.0t deep rear home straggler
                         (corridor-interdicted-3pt? ux uy rmvx rmvy)))
            (define local-ally-sup-8t
              (for/fold ([ls 0.0]) ([oe (in-list raw-main-es)])
                (if (fl<= (dist2d ux uy (fp-entry-x oe) (fp-entry-y oe)) 8.0) ; physics: 8.0t local cohort density radius
                    (fl+ ls (flmax 0.5 (fp-entry-sup oe)))
                    ls)))
            (when (fl< local-ally-sup-8t CONVOY-MIN-SUPPLY)
              (assign-tag! reg t 'reinforce-staging frame)))))))

  (define main-entries0 (entries-for 'main-army))
  (define reinf-entries0
    (filter (lambda (ee) (not (unit-staging-hold? ee)))
            (entries-for 'reinforce-staging)))
  (define-values (mcx0 mcy0 msup0 mspread0)
    (entries-centroid-and-supply main-entries0 (car stage-anchor) (cdr stage-anchor)))
  (define-values (mvx0 mvy0 mvsup0)
    (compute-vanguard-locus-and-supply main-entries0 (car obj-xy) (cdr obj-xy) mcx0 mcy0))
  (define-values (rcx0 rcy0 rsup0 rspread0)
    (entries-centroid-and-supply reinf-entries0 (car stage-anchor) (cdr stage-anchor)))
  (void mspread0 mvsup0)

  ;; W49-OPEN-5: Offensive Rally Muster Guard (extends W47-OPEN-6 muster principle to forward main-army rally waves)
  ;; When 'main-army is forward (>26.0t from stage-anchor; exit <=22.0t), hold <6.0-sup fresh spawns at 'reinforce-staging
  ;; instead of trickling solo across contested map space (preserving W48 'cheese-commit 4.0-sup launch)!
  (define prev-off-muster-hold?
    (eq? (hash-ref v-sweep-ht 'offensive-rally-muster-hold? #f) #t))
  (define main-dist-from-stage-0
    (if (pair? main-entries0)
        (dist2d mvx0 mvy0 (car stage-anchor) (cdr stage-anchor))
        0.0))
  (define main-fwd-muster-thresh
    (if prev-off-muster-hold? OFFENSIVE-RALLY-FWD-EXIT-DIST OFFENSIVE-RALLY-FWD-ENTER-DIST))
  (define offensive-rally-muster-hold?
    (and (not skirmish-mode?)
         (not home-breach?)
         (not (eq? (macro-tactical-intent-posture intent) 'cheese-commit))
         (pair? main-entries0)
         (pair? reinf-entries0)
         (fl> main-dist-from-stage-0 main-fwd-muster-thresh)
         (fl> (dist2d rcx0 rcy0 mvx0 mvy0) CONVOY-LINK-DIST-TILES)
         (fl< rsup0 CONVOY-MIN-SUPPLY)))
  (hash-set! v-sweep-ht 'offensive-rally-muster-hold? offensive-rally-muster-hold?)

  (define reinf-cohere-r
    (clamp-fl (fl+ COHERE-BASE-RADIUS (fl* COHERE-PER-UNIT-SLOPE (exact->inexact (length reinf-entries0))))
              COHERE-MIN-RADIUS COHERE-MAX-RADIUS))
  (define corridor-blocked?
    (corridor-interdicted-3pt? rcx0 rcy0 mvx0 mvy0))
  (define vis-enemy-front-sup
    (let ([eg0 (frame-perception-enemy-all-grid fp)])
      (define ev0 (spatial-grid-entries eg0))
      (for/fold ([es 0.0]) ([i (in-range (spatial-grid-count eg0))])
        (define ee (vector-ref ev0 i))
        (define esym (fp-entry-sym ee))
        (if (or (fp-entry-bldg? ee)
                (hash-ref ENDGAME-NOISE-SYMS esym #f)
                (hash-ref SQUAD-EXCLUDED-SYMS esym #f)
                (entry-is-hallucination? ee)
                (memq esym '(scv probe drone drone-burrowed overlord observer)))
            es
            (fl+ es (flmax 0.5 (fp-entry-sup ee))))))) ; physics: >=0.5 minimum unit supply quantum
  (define owm-believed-front-sup
    (fl/ (flmax 0.0 (owm-tactical-context-believed-army-val owm-ctx)) 70.0)) ; physics: ~70.0 res/supply army conversion
  (define believed-enemy-front-sup (flmax vis-enemy-front-sup owm-believed-front-sup))
  (define worker-cnt-0 (exact->inexact (length (frame-perception-ally-workers fp))))
  (define sup-used-0 (frame-perception-supply-used fp))
  (define maxout-deathball-parity?
    (and (not home-breach?)
         (fl>= worker-cnt-0 60.0) ; pro-data: >=60 workers (5..8 base macro economy)
         (fl>= believed-enemy-front-sup 100.0))) ; pro-data: >=100.0 enemy army supply (~170..200/200 deathball)
  (define macro-regroup-cap
    (if maxout-deathball-parity?
        (flmin 116.0 ; pro-data: 116.0 max-supply army regroup ceiling (~186..196/200 total supply)
               (flmax 84.0 (fl- 188.0 worker-cnt-0))) ; physics: 188.0 near-maxout supply minus worker fleet
        (flmin (flmax 24.0 (fl- 176.0 worker-cnt-0)) ; physics: 200 supply cap headroom minus worker fleet
               (fl+ 72.0 ; pro-data: 72.0..84.0 late-game cohesive deathball regroup ceiling
                    (fl* 12.0 (clamp-fl (fl/ (fl- worker-cnt-0 44.0) 22.0) 0.0 1.0)))))) ; pro-data: 44..66 worker macro ramp
  (define parity-sup-mult
    (if maxout-deathball-parity? 0.82 0.68)) ; governor-param: 0.82x vs >=100-sup deathball, 0.68x midgame parity
  (define base-regroup-sup-floor
    (cond
      [(>= sup-used-0 184) ; pro-data: >=184 near-maxout supply releases regroup immediately
       CONVOY-MIN-SUPPLY]
      [(fl< believed-enemy-front-sup 24.0) ; pro-data: <24.0 enemy supply permits early cohesive push
       (flmin 24.0 (flmax 10.0 (fl* 0.68 believed-enemy-front-sup)))] ; governor-param: 0.68x enemy front supply parity
      [(and (not home-breach?) (fl>= worker-cnt-0 44.0)) ; pro-data: >=44 workers (3..8 base macro) scales regroup floor
       (flmin macro-regroup-cap
              (flmax 24.0 (fl* parity-sup-mult believed-enemy-front-sup)))] ; governor-param: 0.68..0.82x enemy front supply up to 72..116
      [else
       (flmin 24.0 (flmax 10.0 (fl* 0.68 believed-enemy-front-sup)))])) ; pro-data: [10.0, 24.0] early-game regroup floor
  (define main-prev-order
    (squad-record-state (hash-ref (squad-registry-squads reg) 'main-army)))
  (define main-engaged-22t?
    (for/or ([ee (in-list main-entries0)])
      (fp-active-enemy-combat-within? fp (fp-entry-x ee) (fp-entry-y ee) 22.0))) ; physics: 22.0t active enemy engagement horizon
  (define main-commit-or-engaged?
    (or (memq main-prev-order '(commit retreat))
        main-engaged-22t?))

  ;; Enemy capital-air, multi-siege & non-siege heavy-ground threat breakdown (OWM belief + live visible grid)
  (define owm-cap-siege (owm-capital-and-siege-breakdown owm))
  (define-values (vis-cap-ships vis-siege-cnt vis-wm-cnt vis-heavy-gnd-cnt)
    (let ([eg (frame-perception-enemy-all-grid fp)])
      (define ev (spatial-grid-entries eg))
      (for/fold ([cc 0.0] [sc 0.0] [wc 0.0] [hc 0.0]) ([i (in-range (spatial-grid-count eg))])
        (define ee (vector-ref ev i))
        (define esym (fp-entry-sym ee))
        (values (if (memq esym '(tempest carrier battlecruiser brood-lord mothership))
                    (fl+ cc 1.0) cc)
                (if (memq esym '(siege-tank-sieged planetary-fortress photon-cannon spine-crawler
                                 lurker-burrowed lurker-mp-burrowed colossus liberator-ag))
                    (fl+ sc 1.0) sc)
                (if (memq esym '(widow-mine widow-mine-burrowed))
                    (fl+ wc 1.0) wc)
                (if (memq esym '(immortal archon lurker-burrowed lurker-mp-burrowed
                                 siege-tank-sieged colossus planetary-fortress cyclone))
                    (fl+ hc 1.0) hc)))))
  (define enemy-cap-ships
    (flmax vis-cap-ships (to-fl (hash-ref owm-cap-siege 'capital-air-count 0.0) 0.0)))
  (define enemy-siege-cnt
    (flmax vis-siege-cnt (to-fl (hash-ref owm-cap-siege 'siege-count 0.0) 0.0)))
  (define enemy-wm-cnt
    (flmax vis-wm-cnt (to-fl (hash-ref owm-cap-siege 'widow-mine-count 0.0) 0.0)))
  (void enemy-wm-cnt)
  (define owm-heavy-gnd-cnt
    (let* ([sum0 (cond [(opponent-world-summary? owm) owm]
                       [(opponent-world-model? owm) (opponent-world-model-last-summary owm)]
                       [else #f])]
           [uht (if (opponent-world-summary? sum0) (opponent-world-summary-known-unit-counts sum0) (hasheq))]
           [cal-uht (if owm (owm-calibrated-unit-counts owm) (hasheq))]
           [sum-hc (for/fold ([hc 0.0]) ([hs (in-list '(immortal archon lurker-burrowed lurker-mp-burrowed
                                                        siege-tank-sieged colossus cyclone))])
                     (fl+ hc (flmax (to-fl (hash-ref uht hs 0) 0.0)
                                    (to-fl (hash-ref cal-uht hs 0) 0.0))))]
           [ku-hc (if (opponent-world-model? owm)
                      (for/fold ([hc 0.0]) ([rec (in-hash-values (opponent-world-model-known-units owm))])
                        (if (memq (tracked-enemy-unit-type rec)
                                  '(immortal archon lurker-burrowed lurker-mp-burrowed siege-tank-sieged colossus cyclone))
                            (fl+ hc 1.0) hc))
                      0.0)])
      (flmax sum-hc ku-hc)))
  (define enemy-heavy-gnd-cnt (flmax vis-heavy-gnd-cnt owm-heavy-gnd-cnt))
  (define regroup-sup-floor
    (cond
      [prolonged-mined-out-silence? 0.0] ; physics: mined-out >=90s silence releases surviving strike force immediately
      [(eq? (macro-tactical-intent-posture intent) 'cheese-commit)
       4.0] ; pro-data: >=4.0 combat supply early cheese-commit floor (unblocks 12-Pool Ling flood promotion)
      [(and (< sup-used-0 184) ; pro-data: >=184 near-maxout supply releases regroup immediately
            (not home-breach?)
            (fl>= enemy-heavy-gnd-cnt 4.0) ; pro-data: >=4 Immortal/Archon/Lurker/Siege heavy ground anchors
            (fl>= believed-enemy-front-sup 26.0)) ; pro-data: >=26.0 enemy front supply heavy-ground ball
       (flmax base-regroup-sup-floor
              (flmin (flmax 40.0 (fl- 176.0 worker-cnt-0)) ; physics: 200 supply cap headroom minus worker fleet
                     56.0))] ; pro-data: >=56.0 army supply regroup floor vs >=4 heavy-ground anchors
      [else base-regroup-sup-floor]))
  (define mass-cap-or-siege-front?
    (and (not prolonged-mined-out-silence?)
         (or (fl>= enemy-cap-ships 4.0) ; pro-data: >=4 enemy capital ships require cohesive all-army merge
             (fl>= enemy-siege-cnt 4.0)))) ; pro-data: >=4 enemy siege units/structures require cohesive merge

  (define econ-lead-global?
    (and (fl>= bilat-net-w-diff ECON-LEAD-CONSOLIDATE-WORKERS)
         (fl> bilat-net-res-diff ECON-LEAD-CONSOLIDATE-RES-DIFF)
         (not home-breach?)
         (not skirmish-mode?)))
  (define attrition-bleeding-global?
    (and (fl>= bilat-own-60s-lost ATTRITION-BREAKER-LOST-VAL)
         (fl< bilat-roll-60s-ratio ATTRITION-BREAKER-MAX-RATIO)
         (not home-breach?)
         (not skirmish-mode?)))

  (define enemy-believed-val-0
    (flmax vis-enemy-combat-val
           (fl* silence-decay (owm-tactical-context-believed-army-val owm-ctx))))
  (define (long-dist-wave-batch-floor rx ry mx my rsup)
    (if (and (not home-breach?)
             (not skirmish-mode?)
             (fl> (dist2d rx ry mx my) 22.0) ; physics: >22.0t cross-map reinforcement march distance
             (fl>= enemy-believed-val-0 2200.0)) ; pro-data: >=2200 enemy combat value requires >=14-sup wave batch
        (flmin 14.0 ; pro-data: >=14.0-supply long-distance reinforcement wave batch threshold
               (flmax CONVOY-MIN-SUPPLY
                      (fl- 196.0 (fl- (exact->inexact sup-used-0) rsup)))) ; physics: supply-cap ceiling guard near 200/200
        CONVOY-MIN-SUPPLY))
  (define (all-at-main? [radius CONVOY-ACTIVE-COMMIT-MERGE-DIST])
    (for/and ([ee (in-list reinf-entries0)])
      (arrived? ee mvx0 mvy0 radius)))
  ;; The proxy wave can already be beside its escort while the rest of
  ;; the staging squad is at home. Count only arrivals at the vanguard.
  (define cheese-wave-floor 4.0) ; pro-data: early cheese release size, one Immortal or two Stalkers
  (define (forward-wave-arrived? arrived supply)
    (and (eq? (macro-tactical-intent-posture intent) 'cheese-commit)
         (fl>= supply cheese-wave-floor)
         (pair? base-pts)
         (fl> (min-dist-to-own-bases mvx0 mvy0) 38.0) ; physics: outside home defense
         (not (fp-active-enemy-combat-within? fp mvx0 mvy0 OFFBASE-MUSTER-ENEMY-CLEAR-DIST))
         (for/and ([e (in-list arrived)])
           (and (arrived? e mvx0 mvy0)
                (not (fp-active-enemy-combat-within? fp (fp-entry-x e) (fp-entry-y e)
                                                     OFFBASE-MUSTER-ENEMY-CLEAR-DIST))))))
  (define reinf-wave-floor-0
    (if (pair? main-entries0)
        (long-dist-wave-batch-floor rcx0 rcy0 mcx0 mcy0 rsup0)
        CONVOY-MIN-SUPPLY))

  ;; 15s (336f) post-retreat/wipe rally-hold lock on 'reinforce-staging at stage-anchor (cuts 4.0x trickle deaths!)
  (define prev-ms-sup (to-fl (hash-ref v-sweep-ht 'prev-main-sup 0.0) 0.0))
  (define prev-ms-own? (eq? (hash-ref v-sweep-ht 'prev-main-own-terr? #t) #t))
  (define main-now-own? (point-in-own-territory? mcx0 mcy0 base-pts))
  (define global-army-dom-pre?
    (and (fl>= total-combat-sup 40.0) ; pro-data: >=40.0 standing combat supply dominant macro army
         (fl>= (fl/ (flmax (fp-ally-army-val fp) (fl* total-combat-sup 62.5)) ; physics: 62.5 res/supply army value floor
                    (flmax 150.0 enemy-believed-val-0))
               DOMINANT-ARMY-NO-RETREAT-PARITY)))
  (when (or (< frame prev-f) (zero? prev-f))
    (hash-remove! v-sweep-ht 'main-retreat-wipe-lock-until)
    (hash-remove! v-sweep-ht 'army-sup-history)
    (hash-remove! v-sweep-ht 'precontact-coh-hold-since)
    (hash-remove! v-sweep-ht 'precontact-coh-timeout-until)
    (for ([k (in-list (hash-keys v-sweep-ht))])
      (when (and (pair? k) (memq (car k) '(combat-loss-6s early-wipe-disengage-until defend-outnumbered-retreat cohort-retreat-latch)))
        (hash-remove! v-sweep-ht k))))
  (when (and (not skirmish-mode?)
             (not home-breach?)
             (not global-army-dom-pre?) ; W52-P0-3 (#5186444): >=2.5x dominant army must never re-arm rally-hold deadlock!
             (< sup-used-0 184) ; pro-data: near-maxout army does not re-arm rally-hold lockout
             (or (and (eq? main-prev-order 'retreat) (not main-now-own?))
                 (and (fl>= prev-ms-sup CONVOY-MIN-SUPPLY)
                      (fl< msup0 CONVOY-MIN-SUPPLY)
                      (not prev-ms-own?)))) ; physics: forward main-army collapse/wipe triggers 15s rally-hold
    (hash-set! v-sweep-ht 'main-retreat-wipe-lock-until (+ frame POST-RETREAT-RALLY-HOLD-FRAMES)))
  (hash-set! v-sweep-ht 'prev-main-sup msup0)
  (hash-set! v-sweep-ht 'prev-main-own-terr? main-now-own?)
  (define post-retreat-rally-hold?
    (and (not home-breach?)
         (not skirmish-mode?)
         (not global-army-dom-pre?)
         (< sup-used-0 184) ; pro-data: near-maxout releases rally-hold immediately
         (<= frame (hash-ref v-sweep-ht 'main-retreat-wipe-lock-until -9999))))

  ;; During outer-siege-regroup?, home-camp-counter-wave-hold?, home-def-trickle-muster-hold?, hd-early-wipe-latched?, or offensive-rally-muster-hold?, hold ReinforceStaging pooled!
  ;; During 15s post-retreat/wipe rally-hold, block promotion/trickle-advance EXCEPT physical <=14t cohesive link-up!
  (define main-sq-pre (hash-ref (squad-registry-squads reg) 'main-army))
  (define main-retreat-dwell-pre
    (if (eq? main-prev-order 'retreat)
        (max 0 (- frame (squad-record-state-entered-frame main-sq-pre)))
        0))
  (define main-offbase-pre?
    (and (pair? main-entries0)
         (not home-breach?)
         (not skirmish-mode?)
         (not (eq? (macro-tactical-intent-posture intent) 'cheese-commit))
         (not (point-in-own-territory? mvx0 mvy0 base-pts))))
  (define offbase-main-under-fire-14t?
    (and main-offbase-pre?
         (fp-active-enemy-combat-within? fp mvx0 mvy0 OFFBASE-MUSTER-ENEMY-CLEAR-DIST)))
  ;; W74: Per-entry detector for orphaned post-cheese proxy units (e.g. VoidRay/Immortal >28t from own bases
  ;; beside an active grounded proxy producer) so mixed home+proxy reinforce-staging never deadlocks on spread.
  (define (orphaned-proxy-reinf-entry? ee)
    (and (not home-breach?)
         (not (eq? (macro-tactical-intent-posture intent) 'cheese-commit))
         (pair? base-pts)
         (let ([ex (fp-entry-x ee)]
               [ey (fp-entry-y ee)])
           (and (fl> (min-dist-to-own-bases ex ey) 28.0) ; physics: >28.0t forward orphaned proxy unit
                (for/or ([pe (in-list (frame-perception-ally-prod-bldgs fp))])
                  (define psym (if (fp-entry? pe) (fp-entry-sym pe) (rec-sym pe)))
                  (define pfly? (if (fp-entry? pe) (fp-entry-air? pe) (and (hash? pe) (hash-ref pe 'flying? #f))))
                  (and (not pfly?)
                       (not (memq psym '(barracks-flying factory-flying starport-flying command-center-flying orbital-command-flying)))
                       (fl<= (dist2d ex ey (rec-x pe -999.0) (rec-y pe -999.0)) 18.0))))))) ; physics: <=18.0t active grounded proxy producer
  (cond
    [(or outer-siege-regroup? home-camp-counter-wave-hold? home-def-trickle-muster-hold?
         outer-base-wave-muster-hold?
         hd-early-wipe-latched? hd-def-outnumbered-latched?
         hd-cohort-retreat-latched?
         offensive-rally-muster-hold?)
     (void)]
    [(and (or post-retreat-rally-hold? main-cohort-retreat-latched?)
          (not (and (null? main-entries0)
                    (pair? reinf-entries0)
                    (or (fl>= rsup0 CONVOY-MIN-SUPPLY) (>= (length reinf-entries0) 4))
                    (fl<= rspread0 reinf-cohere-r)
                    (pair? base-pts)
                    (fl> (min-dist-to-own-bases rcx0 rcy0) 30.0))) ; physics: already-forward cohesive squad >30t from home bypasses home rally-hold
          (not (and (pair? main-entries0)
                    (pair? reinf-entries0)
                    (not corridor-blocked?)
                    (fl<= (dist2d rcx0 rcy0 mvx0 mvy0) CONVOY-LINK-DIST-TILES)
                    (fl<= rspread0 (fl+ reinf-cohere-r 6.0))
                    (all-at-main?))))
     (void)]
    [(and home-breach?
          (pair? reinf-entries0)
          (fl>= rsup0 (cond
                        [last-stand-breach? 2.0] ; pro-data: last-stand immediate release
                        [(and (not main-nat-core-breach?)
                              (not decisive-closeout-small-home-poke?)
                              (fl>= local-enemy-siege-sup WAVE-MUSTER-MIN-ENEMY-SUP)
                              (fl< outer-local-front-parity WAVE-MUSTER-LOCAL-PARITY-MIN))
                         CONVOY-MIN-SUPPLY] ; pro-data: >=6.0-sup cohesive wave required for outer-base defense (no 4-sup trickle!)
                        [else 4.0]))) ; pro-data: core Main/Nat defense counter-wave release
     (define release-sid
       (if (or decisive-closeout-small-home-poke? (pair? (entries-for 'home-defense))) 'home-defense 'main-army))
     (for ([ee (in-list reinf-entries0)])
       (assign-tag! reg (fp-entry-tag ee) release-sid frame))]
    [(fl< msup0 CONVOY-MIN-SUPPLY)
     ;; Hold units in 'reinforce-staging until cohesive (>=4 units or >=6.0 sup) AND regroup-sup-floor;
     ;; if a forward vanguard cluster (>30.0t from own bases) is split >16.0t ahead of rear spawns,
     ;; promote ONLY the forward vanguard cluster so >16.0t rear reinforcements stay in 'reinforce-staging!
     (define n-reinf0 (length reinf-entries0))
     (define-values (rvgx0 rvgy0 rvgsup0)
       (compute-vanguard-locus-and-supply reinf-entries0 (car obj-xy) (cdr obj-xy) rcx0 rcy0))
     (define split-forward-vanguard-only?
       (and (pair? reinf-entries0)
            (not home-breach?)
            (fl>= rvgsup0 CONVOY-MIN-SUPPLY)
            (pair? base-pts)
            (fl> (min-dist-to-own-bases rvgx0 rvgy0) 30.0) ; physics: >30.0t forward vanguard already across map
            (for/or ([ee (in-list reinf-entries0)])
              (not (arrived? ee rvgx0 rvgy0)))))
     (define has-grounded-proxy-prod-0?
       (or (eq? (macro-tactical-intent-posture intent) 'cheese-commit)
           (for/or ([pe (in-list (frame-perception-ally-prod-bldgs fp))])
             (define psym (if (fp-entry? pe) (fp-entry-sym pe) (rec-sym pe)))
             (define pfly? (if (fp-entry? pe) (fp-entry-air? pe) (and (hash? pe) (hash-ref pe 'flying? #f))))
             (and (not pfly?)
                  (not (memq psym '(barracks-flying factory-flying starport-flying command-center-flying orbital-command-flying)))
                  (fl<= (dist2d rcx0 rcy0 (rec-x pe -999.0) (rec-y pe -999.0)) 18.0))))) ; physics: <=18.0t active grounded proxy producer
     (define already-forward-army?
       (and (null? main-entries0)
            (or (fl>= rsup0 CONVOY-MIN-SUPPLY)
                (>= n-reinf0 4)
                has-grounded-proxy-prod-0?) ; pro-data: orphaned <4-unit/<6-sup proxy remnants (0 grounded producers) must NOT promote to main-army
            (fl<= rspread0 reinf-cohere-r)
            (pair? base-pts)
            (fl> (min-dist-to-own-bases rcx0 rcy0) 30.0))) ; physics: >30.0t cohesive forward squad already on map
     ;; The convoy minimum keeps fresh units from crossing the map alone.
     ;; A mobile group already together at an exposed enemy base has no
     ;; crossing left. Give the regular raid controller the whole group.
     (define (arrived-raid?)
       (and (null? main-entries0)
            (not home-breach?)
            (> n-reinf0 1)
            (fl<= rsup0 MIDGAME-RUNBY-MAX-COHORT-SUP)
            (fl<= rspread0 reinf-cohere-r)
            (or (null? base-pts)
                (fl> (min-dist-to-own-bases rcx0 rcy0) OWN-TERRITORY-RADIUS-TILES))
            (mobile-opening-raiders? reinf-entries0)
            (for/or ([th (in-list (frame-perception-enemy-ths fp))])
              (and (for/and ([ee (in-list reinf-entries0)])
                     (arrived? ee (rec-x th) (rec-y th) HARASS-RETREAT-ENTER-DIST))
                   (opening-raid-site fp owm th reinf-entries0 rcx0 rcy0 home-xy #f #t)))))
     (cond
       [split-forward-vanguard-only?
        ;; Only the units that can join count toward a viable wave.
        (define ready (filter (lambda (ee) (arrived? ee rvgx0 rvgy0)) reinf-entries0))
        (define ready-sup (combat-supply ready))
        (when (fl>= ready-sup CONVOY-MIN-SUPPLY)
          (for ([ee (in-list ready)])
            (assign-tag! reg (fp-entry-tag ee) 'main-army frame)))]
       [(and (pair? reinf-entries0)
             (or already-forward-army?
                 (arrived-raid?)
                 (and opening-rally (null? main-entries0)
                      (not corridor-blocked?)
                      (fl>= rsup0 CONVOY-MIN-SUPPLY)
                      (fl<= rspread0 reinf-cohere-r))
                 (and home-breach? (fl>= rsup0 4.0)) ; pro-data: >=4.0 sup emergency home-breach promotion
                 (and (eq? (macro-tactical-intent-posture intent) 'cheese-commit)
                      main-unbreached-22?
                      (not home-breach?)
                      (or (null? main-entries0)
                          (fl<= (dist2d rcx0 rcy0 mvx0 mvy0) 24.0)) ; physics: <=24.0t cohesive early cheese wave link-up
                      (fl>= (fl+ msup0 rsup0) 4.0)) ; pro-data: >=4.0 combat supply launches cheese-commit into main-army
                 (and (or (and (fl>= rsup0 CONVOY-MIN-SUPPLY)
                               (or skirmish-mode?
                                   (>= sup-used-0 184) ; pro-data: near-maxout releases regroup immediately
                                   (fl<= believed-enemy-front-sup 0.0) ; physics: 0 enemy threat promotes forward army cleanly
                                   (and (pair? base-pts)
                                        (fl> (min-dist-to-own-bases rcx0 rcy0) 30.0)) ; physics: >30t forward army hands off to main-army convoy pacing
                                   (fl<= rspread0 (fl+ reinf-cohere-r 4.0)))) ; physics: regroup scattered newly hatched home waves before promoting
                          (and (>= n-reinf0 4) (fl<= rspread0 reinf-cohere-r))) ; pro-data: >=4 units required for spread promotion
                      (not home-breach?)
                      (or (>= sup-used-0 184) ; pro-data: >=184 near-maxout supply releases regroup immediately
                          (fl>= (fl+ msup0 rsup0) regroup-sup-floor)))))
        (for ([ee (in-list reinf-entries0)])
          (assign-tag! reg (fp-entry-tag ee) 'main-army frame))]
       [(and (pair? reinf-entries0)
             (ormap orphaned-proxy-reinf-entry? reinf-entries0))
        (for ([ee (in-list reinf-entries0)] #:when (orphaned-proxy-reinf-entry? ee))
          (assign-tag! reg (fp-entry-tag ee) 'main-army frame))]
       [else (void)])]
    [(and (pair? reinf-entries0)
          (not home-breach?)
          (not corridor-blocked?)
          (fl<= (dist2d rcx0 rcy0 mvx0 mvy0)
                (if offbase-main-under-fire-14t? OFFBASE-REINF-MERGE-RADIUS CONVOY-LINK-DIST-TILES))
          (or (not offbase-main-under-fire-14t?)
              (and (fl>= rsup0 CONVOY-MIN-SUPPLY) ; pro-data: require >=6.0 sup cohesive wave before merging into <=14t enemy fire
                   (fl<= rspread0 (flmin reinf-cohere-r OFFBASE-REINF-MERGE-RADIUS))))
          (fl<= rspread0 (fl+ reinf-cohere-r 6.0)) ; physics: <=14.0t cohesive physical rendezvous links up even from retreat
          (all-at-main?))
     (for ([ee (in-list reinf-entries0)])
       (assign-tag! reg (fp-entry-tag ee) 'main-army frame))]
    ;; W74: Pull orphaned forward proxy remnants (>28t from own bases, beside a grounded proxy producer)
    ;; into home-staging main-army so a post-cheese VoidRay/Immortal never sits AFK at a proxy for 2+ minutes.
    [(and (pair? reinf-entries0)
          (not main-commit-or-engaged?)
          (ormap orphaned-proxy-reinf-entry? reinf-entries0))
     (for ([ee (in-list reinf-entries0)] #:when (orphaned-proxy-reinf-entry? ee))
       (assign-tag! reg (fp-entry-tag ee) 'main-army frame))]
    ;; W52-P0-3 (#5186444): Break 'reinforce-staging vs 'retreat main-army deadlock when a dominant (>=2.5x)
    ;; macro army sits waiting at home while a small/stalled main-army remnant has been in 'retreat >=112f (5s).
    [(and (eq? main-prev-order 'retreat)
          (not main-early-wipe-latched?)
          (not home-breach?)
          (not skirmish-mode?)
          (not corridor-blocked?)
          (pair? reinf-entries0)
          global-army-dom-pre?
          (>= main-retreat-dwell-pre EARLY-WIPE-DISENGAGE-HYST-FRAMES)
          (or (fl>= rsup0 (flmax 24.0 (fl* 2.0 (flmax 1.0 msup0)))) ; pro-data: >=24 sup & >=2x remnant waiting at home
              (and (>= sup-used-0 184) (fl>= rsup0 CONVOY-MIN-SUPPLY)))) ; pro-data: near-maxout army breaks retreat-stall
     (for ([ee (in-list reinf-entries0)])
       (assign-tag! reg (fp-entry-tag ee) 'main-army frame))]
    [(and main-commit-or-engaged?
          (pair? reinf-entries0)
          (not home-breach?)
          (not corridor-blocked?)
          (not (eq? main-prev-order 'retreat)))
     ;; During active commit/engagement, NEVER merge reinforcements >16.0t behind vanguard locus into CG 1
     ;; (and tighten partial/scattered off-base merges under <=14t enemy fire to <=12.0t to stop drip-feed trickle)!
     (define full-cohesive-wave-16?
       (and (fl>= rsup0 reinf-wave-floor-0)
            (fl<= rspread0 (flmin OFFBASE-REINF-MERGE-RADIUS (fl+ reinf-cohere-r 2.0))) ; physics: <=12t tight cohesive wave spread
            (all-at-main?)))
     (define active-merge-r
       (if (and offbase-main-under-fire-14t? (not full-cohesive-wave-16?))
           OFFBASE-REINF-MERGE-RADIUS
           CONVOY-ACTIVE-COMMIT-MERGE-DIST))
     (define arrived-16
       (filter (lambda (ee) (arrived? ee mvx0 mvy0 active-merge-r))
               reinf-entries0))
     (define arrived-sup
       (for/fold ([as 0.0]) ([ee (in-list arrived-16)])
         (fl+ as (flmax 0.5 (fp-entry-sup ee))))) ; physics: >=0.5 minimum unit supply quantum
     (when (and (pair? arrived-16)
                (or (forward-wave-arrived? arrived-16 arrived-sup)
                    (and (= (length arrived-16) (length reinf-entries0))
                         (fl>= rsup0 reinf-wave-floor-0)
                         (or (not offbase-main-under-fire-14t?)
                             (fl<= rspread0 (flmin OFFBASE-REINF-MERGE-RADIUS (fl+ reinf-cohere-r 2.0))))) ; physics: <=12t tight cohesive wave arrival
                    (and (not offbase-main-under-fire-14t?)
                         (fl<= reinf-wave-floor-0 CONVOY-MIN-SUPPLY)
                         (>= (length arrived-16) 4) ; pro-data: >=4-unit FP8 arrival batch prevents single-file trickle
                         (or (eq? (macro-tactical-intent-posture intent) 'cheese-commit)
                             (fl>= arrived-sup CONVOY-MIN-SUPPLY))) ; pro-data: >=6.0 sup convoy floor blocks 4-Ling (2.0 sup) trickle
                    (and (fl>= arrived-sup reinf-wave-floor-0)
                         (or (not offbase-main-under-fire-14t?)
                             (fl>= arrived-sup CONVOY-MIN-SUPPLY)))))
       (for ([ee (in-list arrived-16)])
         (assign-tag! reg (fp-entry-tag ee) 'main-army frame)))]
    [(and (not main-commit-or-engaged?)
          (pair? reinf-entries0)
          (not home-breach?)
          (not corridor-blocked?)
          (not offbase-main-under-fire-14t?) ; physics: never merge distant ungrouped wave directly into <=14t enemy fire
          (or (not main-offbase-pre?)
              (fl<= rspread0 (flmin OFFBASE-REINF-MERGE-RADIUS (fl+ reinf-cohere-r 2.0)))) ; physics: <=12t off-base merge cohesion
          (fl>= rsup0 reinf-wave-floor-0)
          (all-at-main?
           (cond
             [(point-in-own-territory? mcx0 mcy0 base-pts) 30.0] ; physics: 30.0t own-base link-up
             [(and main-offbase-pre? (not winning-endgame-sweep-active?) (not late-zero-mobile-closeout?))
              OFFBASE-REINF-MERGE-RADIUS] ; physics: 12.0t tight off-base forward muster merge
             [else 24.0]))) ; physics: 24.0t out-of-combat endgame sweep link-up
     (for ([ee (in-list reinf-entries0)])
       (assign-tag! reg (fp-entry-tag ee) 'main-army frame))]
    [(and (not main-commit-or-engaged?)
          (pair? reinf-entries0)
          (pair? main-entries0)
          (not home-breach?)
          (not corridor-blocked?)
          (not offbase-main-under-fire-14t?)
          (fl>= rsup0 reinf-wave-floor-0))
     (define link-r
       (cond
         [(point-in-own-territory? mcx0 mcy0 base-pts) 26.0] ; physics: 26.0t own-base arrival
         [(and main-offbase-pre? (not winning-endgame-sweep-active?) (not late-zero-mobile-closeout?))
          OFFBASE-REINF-MERGE-RADIUS] ; physics: 12.0t tight off-base arrival merge
         [else 20.0])) ; physics: 20.0t endgame out-of-combat arrival
     (define arrived-ne
       (filter (lambda (ee) (arrived? ee mvx0 mvy0 link-r))
               reinf-entries0))
     (define arrived-sup-ne
       (for/fold ([as 0.0]) ([ee (in-list arrived-ne)])
         (fl+ as (flmax 0.5 (fp-entry-sup ee))))) ; physics: >=0.5 minimum unit supply quantum
     (when (and (pair? arrived-ne)
                (or (= (length arrived-ne) (length reinf-entries0))
                    (fl>= arrived-sup-ne CONVOY-MIN-SUPPLY)
                    (forward-wave-arrived? arrived-ne arrived-sup-ne)))
       (for ([ee (in-list arrived-ne)])
         (assign-tag! reg (fp-entry-tag ee) 'main-army frame)))]
    [else (void)])

  ;; Recheck after the registry has promoted this frame's reinforcements.
  (when escort-prism-tag
    (define-values (post-main-csup post-ground-sup _available)
      (escort-supply (entries-for 'main-army) #f))
    (cond
      [(escort-ready? post-main-csup post-ground-sup)
       (assign-tag! reg escort-prism-tag 'main-army frame)]
      [(and (fl< post-main-csup CONVOY-MIN-SUPPLY)
            (eq? (squad-registry-owner-of reg escort-prism-tag) 'main-army))
       (assign-tag! reg escort-prism-tag 'detectors-support frame 'main-army)]
      [else (void)]))

  ;; 5. Update Per-Squad FSM, Belief-Augmented Sim & Neural Goal-Activation Cortex
  (define posture (macro-tactical-intent-posture intent))

  (define (fl-tanh x)
    (define e2 (flexp (fl* -2.0 (clamp-fl x -15.0 15.0)))) ; physics: float overflow clamp
    (fl/ (fl- 1.0 e2) (fl+ 1.0 e2)))

  (define my-race (frame-perception-race fp))
  (define is-z-fl (if (memq my-race '(Zerg zerg)) 1.0 0.0))
  (define is-p-fl (if (memq my-race '(Protoss protoss)) 1.0 0.0))
  (define worker-cnt-fl (exact->inexact (length (frame-perception-ally-workers fp))))
  (define th-done-cnt (max 1 (length (frame-perception-ally-completed-ths fp))))
  (define gas-done-cnt (length (frame-perception-ally-gas-bldgs fp)))
  (define ideal-w-fl
    (flmax 1.0 (fl+ (fl* 16.0 (exact->inexact th-done-cnt)) ; physics: 16 mineral workers per TownHall
                    (fl* 3.0 (exact->inexact gas-done-cnt))))) ; physics: 3 gas workers per geyser
  (define sat-ratio-fl (clamp-fl (fl/ worker-cnt-fl ideal-w-fl) 0.0 1.5))
  (define race-w-cap-fl
    (cond [(fl> is-z-fl 0.5) 80.0] [(fl> is-p-fl 0.5) 74.0] [else 72.0])) ; pro-data: race worker macro caps
  (define worker-cap-frac-fl (clamp-fl (fl/ worker-cnt-fl race-w-cap-fl) 0.0 1.2))
  (define m-rate-sec-fl
    (flmax 3.5 (fl* 0.94 (flmin worker-cnt-fl (fl* 16.0 (exact->inexact th-done-cnt)))))) ; physics: ~0.94 M/s per worker
  (define g-rate-sec-fl
    (flmax 1.0 (fl* 0.87 (flmin (flmax 0.0 (fl- worker-cnt-fl 12.0))
                                (fl* 3.0 (exact->inexact gas-done-cnt)))))) ; physics: ~0.87 G/s per gas worker
  (define prod-cnt-fl (exact->inexact (max 1 (length (frame-perception-ally-prod-bldgs fp)))))
  (define fac-drain-fl
    (fl-tanh (fl/ (fl* prod-cnt-fl 4.0) (flmax 5.0 (fl+ m-rate-sec-fl g-rate-sec-fl))))) ; governor-param: drain ratio
  (define t2-ready-fl
    (if (or (pair? (frame-perception-ally-tech-bldgs fp))
            (pair? ally-upgrades)
            (for/or ([pe (in-list (frame-perception-ally-prod-bldgs fp))])
              (define psym (if (fp-entry? pe) (fp-entry-sym pe) (rec-sym pe)))
              (memq psym '(factory starport robotics-facility stargate lair hive)))
            (for/or ([ee (in-list non-recon-eligible)])
              (memq (fp-entry-sym ee)
                    '(siege-tank siege-tank-sieged medivac viking liberator liberator-ag thor thor-ap
                      battlecruiser raven banshee cyclone
                      immortal colossus disruptor phoenix void-ray oracle carrier tempest
                      high-templar dark-templar archon warp-prism
                      hydralisk lurker lurker-burrowed mutalisk corruptor brood-lord
                      infestor viper swarm-host ultralisk))))
        1.0
        0.0))
  (define sup-used-int (frame-perception-supply-used fp))
  (define t3-ready-fl (if (>= sup-used-int 130) 1.0 0.0)) ; pro-data: >=130 supply late-game tech tier proxy
  (define cheese-rem-fl
    (if (eq? posture 'cheese-commit)
        (clamp-fl (fl- 1.0 (fl/ (exact->inexact frame) 8064.0)) 0.20 1.0) ; pro-data: 6:00 (8064f) cheese horizon
        0.0))
  (define home-e-val
    (for/fold ([hv 0.0]) ([he (in-list home-enemies)])
      (fl+ hv (sim-unit-profile-value (lookup-sim-unit-profile (rec-sym he))))))
  (define max-stale-sec-fl (to-fl (hash-ref v-sweep-ht 'max-pad-stale-sec 60.0) 60.0))
  (define fog-stale-fl (clamp-fl (fl/ max-stale-sec-fl 120.0) 0.0 1.0)) ; physics: 120s staleness normalization
  (define sup-sat-fl
    (clamp-fl (fl/ (fl- (to-fl sup-used-int 0.0) 150.0) 40.0) 0.0 1.0)) ; physics: 150..190 supply ceiling saturation
  (define supply-cap-fog-mult (fl- 1.0 (fl* 0.85 sup-sat-fl))) ; governor-param: maxed supply discounts un-witnessed OWM bank
  (define owm-air-share-fl (to-fl (owm-signals-enemy-air-share owm) 0.0))
  (define _owm-cap-air-share-fl (to-fl (owm-signals-capital-air-share owm) 0.0))
  (void _owm-cap-air-share-fl)

  ;; Resolve global enemy main, enemy natural & enemy 3rd anchors and publish to `tether-map[0]`
  ;; so `step-detector-support-tether!` (`squad-abilities.rkt`) wires live map coordinates into Overlord Vision.
  (define global-eths (fp-all-enemy-townhall-entries fp))
  (define-values (global-enemy-main-x global-enemy-main-y)
    (cond
      [(pair? global-eths)
       (define best-eth
         (argmax (lambda (eth)
                   (define ex0 (rec-x eth SC2-DEFAULT-ENEMY-BASE-X))
                   (define ey0 (rec-y eth SC2-DEFAULT-ENEMY-BASE-Y))
                   (if (null? base-pts)
                       (dist2d ex0 ey0 (car home-xy) (cdr home-xy))
                       (apply min (map (lambda (bp) (dist2d ex0 ey0 (car bp) (cdr bp))) base-pts))))
                 global-eths))
       (values (rec-x best-eth SC2-DEFAULT-ENEMY-BASE-X)
               (rec-y best-eth SC2-DEFAULT-ENEMY-BASE-Y))]
      [(and (opponent-world-model? owm)
            (pair? (opponent-world-model-pads owm)))
       (define p0 (car (opponent-world-model-pads owm)))
       (values (to-fl (pad-belief-entry-x p0) SC2-DEFAULT-ENEMY-BASE-X)
               (to-fl (pad-belief-entry-y p0) SC2-DEFAULT-ENEMY-BASE-Y))]
      [else
       (define exp-xy (macro-tactical-intent-primary-objective-xy intent))
       (if (and (pair? exp-xy) (real? (car exp-xy)) (real? (cdr exp-xy)))
           (values (to-fl (car exp-xy) SC2-DEFAULT-ENEMY-BASE-X)
                   (to-fl (cdr exp-xy) SC2-DEFAULT-ENEMY-BASE-Y))
           (values SC2-DEFAULT-ENEMY-BASE-X SC2-DEFAULT-ENEMY-BASE-Y))]))
  (define sorted-enemy-ring-pads
    (if (or (opponent-world-model? owm) (opponent-world-summary? owm))
        (sort
         (for/fold ([acc '()]) ([re (in-list (owm-expansion-ring-pad-entries owm))])
           (define px (to-fl (vector-ref re 0) global-enemy-main-x))
           (define py (to-fl (vector-ref re 1) global-enemy-main-y))
           (define d-em (dist2d px py global-enemy-main-x global-enemy-main-y))
           (if (fl>= d-em 12.0) ; physics: >=12.0t distinct expansion pad outside enemy Main
               (cons (cons d-em (cons px py)) acc)
               acc))
         fl<
         #:key car)
        '()))
  (define nav-enemy-nat-xy
    (if (pair? sorted-enemy-ring-pads)
        (cdar sorted-enemy-ring-pads)
        (let* ([dx (fl- (car home-xy) global-enemy-main-x)]
               [dy (fl- (cdr home-xy) global-enemy-main-y)]
               [d (flmax 1.0 (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))])
          (cons (fl+ global-enemy-main-x (fl* 20.0 (fl/ dx d))) ; physics: 20.0t nominal enemy natural vector
                (fl+ global-enemy-main-y (fl* 20.0 (fl/ dy d)))))))
  (define nav-enemy-third-xy
    (if (>= (length sorted-enemy-ring-pads) 2)
        (cdadr sorted-enemy-ring-pads)
        (let* ([dx (fl- (car home-xy) global-enemy-main-x)]
               [dy (fl- (cdr home-xy) global-enemy-main-y)]
               [d (flmax 1.0 (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))]
               [px (fl- 0.0 (fl/ dy d))]
               [py (fl/ dx d)])
          (cons (clamp-fl (fl+ global-enemy-main-x (fl* 28.0 px)) 16.0 184.0) ; physics: 28.0t lateral 3rd pad fallback
                (clamp-fl (fl+ global-enemy-main-y (fl* 28.0 py)) 16.0 184.0)))))
  (define nav-enemy-fourth-xy
    (if (>= (length sorted-enemy-ring-pads) 3)
        (cdaddr sorted-enemy-ring-pads)
        (let* ([dx (fl- (car home-xy) global-enemy-main-x)]
               [dy (fl- (cdr home-xy) global-enemy-main-y)]
               [d (flmax 1.0 (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))]
               [px (fl- 0.0 (fl/ dy d))]
               [py (fl/ dx d)])
          (cons (clamp-fl (fl- global-enemy-main-x (fl* 28.0 px)) 16.0 184.0) ; physics: 28.0t opposite lateral 4th pad fallback
                (clamp-fl (fl- global-enemy-main-y (fl* 28.0 py)) 16.0 184.0)))))
  (define nav-enemy-fifth-xy
    (and (>= (length sorted-enemy-ring-pads) 4)
         (cdr (list-ref sorted-enemy-ring-pads 3))))
  (define air-corner-ring-pts
    (or (hash-ref v-sweep-ht 'air-corner-ring-pts #f)
        (compute-air-corner-sweep-ring 4.0 4.0 196.0 196.0)))
  (define (air-corner-visited? cp)
    (define lf (hash-ref v-sweep-ht (cons 'air-corner-f (pad-bucket-key (car cp) (cdr cp))) -9999))
    (and (>= lf 0) (<= (- frame lf) SWEEP-VISIT-TTL-FRAMES)))
  (define recon-flyer-ents
    (filter fp-entry-air? (entries-for 'recon-scout)))
  (define recon-air-corner-mode?
    (and air-corner-sweep-active? (pair? recon-flyer-ents)))
  (define recon-ring-pts
    (cond
      ;; The offscreen controller queues other ring points after the first move.
      [forward-target (list forward-target)]
      [recon-air-corner-mode?
       air-corner-ring-pts]
      [static-aa-det-confirmed?
       (let* ([mx0 (fl* 0.5 (fl+ (car home-xy) (car nav-enemy-nat-xy)))]
              [my0 (fl* 0.5 (fl+ (cdr home-xy) (cdr nav-enemy-nat-xy)))]
              [dx0 (fl- (car nav-enemy-nat-xy) (car home-xy))]
              [dy0 (fl- (cdr nav-enemy-nat-xy) (cdr home-xy))]
              [dd0 (flmax 1.0 (flsqrt (fl+ (fl* dx0 dx0) (fl* dy0 dy0))))]
              [path-watch (cons (clamp-fl (fl+ mx0 (fl* 14.0 (fl- 0.0 (fl/ dy0 dd0)))) 12.0 188.0) ; physics: 14t outer attack-path watch
                                (clamp-fl (fl+ my0 (fl* 14.0 (fl/ dx0 dd0))) 12.0 188.0))])
         (list nav-enemy-third-xy nav-enemy-fourth-xy path-watch))]
      [else
       (list (cons global-enemy-main-x global-enemy-main-y)
             nav-enemy-nat-xy
             nav-enemy-third-xy
             nav-enemy-fourth-xy)]))
  (unless recon-air-corner-mode?
    (for ([rp (in-list recon-ring-pts)])
      (when (for/or ([ee (in-list eligible-entries)])
              (fl<= (dist2d (fp-entry-x ee) (fp-entry-y ee) (car rp) (cdr rp)) 9.0)) ; physics: 9.0t pad vision arrival
        (hash-set! v-sweep-ht (cons 'recon-pad-f (pad-bucket-key (car rp) (cdr rp))) frame))))
  (define recon-target-xy
    (if (and hg-fog-spot-xy (pair? recon-flyer-ents))
        hg-fog-spot-xy
        (if recon-air-corner-mode?
        (let* ([prev-rc (hash-ref v-sweep-ht 'active-recon-air-corner #f)]
               [prev-hc0 (hash-ref v-sweep-ht 'active-hunter-air-corner #f)]
               [unvis0 (filter (lambda (cp) (not (air-corner-visited? cp))) air-corner-ring-pts)]
               [unvis-sep (if (pair? prev-hc0)
                              (filter (lambda (cp) (fl> (dist2d (car cp) (cdr cp) (car prev-hc0) (cdr prev-hc0)) 6.0)) unvis0) ; physics: >6.0t away from active armed air-hunter waypoint
                              unvis0)]
               [unvis (if (pair? unvis-sep) unvis-sep unvis0)]
               [rcx (fp-entry-x (car recon-flyer-ents))]
               [rcy (fp-entry-y (car recon-flyer-ents))]
               [picked
                (cond
                  [(and (pair? prev-rc)
                        (not (air-corner-visited? prev-rc))
                        (member prev-rc air-corner-ring-pts)
                        (or (not (pair? prev-hc0))
                            (fl> (dist2d (car prev-rc) (cdr prev-rc) (car prev-hc0) (cdr prev-hc0)) 6.0))) ; physics: yield shared corner to armed air-hunter
                   prev-rc]
                  [(pair? unvis)
                   (argmin (lambda (cp) (dist2d rcx rcy (car cp) (cdr cp))) unvis)]
                  [else
                   (argmin (lambda (cp)
                             (hash-ref v-sweep-ht (cons 'air-corner-f (pad-bucket-key (car cp) (cdr cp))) -9999))
                           air-corner-ring-pts)])])
          (hash-set! v-sweep-ht 'active-recon-air-corner picked)
          picked)
        (begin
          (hash-remove! v-sweep-ht 'active-recon-air-corner)
          (or (for/or ([rp (in-list recon-ring-pts)])
                (define lf (hash-ref v-sweep-ht (cons 'recon-pad-f (pad-bucket-key (car rp) (cdr rp))) -9999))
                (and (> (- frame lf) 1008) rp)) ; pro-data: >45.0s (1008f) stale enemy expansion ring pad
              (argmin (lambda (rp)
                        (hash-ref v-sweep-ht (cons 'recon-pad-f (pad-bucket-key (car rp) (cdr rp))) -9999))
                      recon-ring-pts))))))
  ;; Choke-door HOLD_POSITION guard on narrow (1.0..2.2t) Protoss/Zerg wall gap when main-army is not pushing out
  (define main-pushing-out-now?
    (let ([msq (hash-ref (squad-registry-squads reg) 'main-army)])
      (and (pair? (entries-for 'main-army))
           (eq? (squad-record-state msq) 'commit)
           (not (point-in-own-territory? (squad-record-objective-x msq) (squad-record-objective-y msq)
                                         base-pts global-enemy-main-x global-enemy-main-y)))))
  ;; A rush can reach production from outside a completed wall. Keep the
  ;; verified door staffed until an attacker crosses toward the main.
  (define guard-confirmed-door?
    (and confirmed-door
         (let ([inside (- (dist2d (car confirmed-door) (cdr confirmed-door)
                                  (car home-xy) (cdr home-xy))
                          2.5)]) ; physics: same breach margin as the on-screen door guard
           (for/and ([he (in-list real-home-combat-enemies)])
             (or (enemy-rec-flying? he)
                 (> (dist2d (rec-x he (car home-xy)) (rec-y he (cdr home-xy))
                            (car home-xy) (cdr home-xy)) inside))))))
  (define raw-door-xy
    (or (and occupied-guard (cdr occupied-guard))
        (and (not skirmish-mode?)
             (if confirmed-door guard-confirmed-door? (not last-stand-breach?))
             (not main-pushing-out-now?)
             (or confirmed-door (not opening-rally))
             (memq my-race '(Protoss protoss Zerg zerg))
             (or confirmed-door
                 (find-narrow-choke-wall-door fp home-xy nat-spine-xy global-enemy-main-x global-enemy-main-y)))))
  (define choke-door-tag
    (if (not raw-door-xy)
        (begin (hash-remove! v-sweep-ht 'choke-door-tag) #f)
        (let* ([dx0 (car raw-door-xy)] [dy0 (cdr raw-door-xy)]
               [door-rank (lambda (s)
                            (if (memq my-race '(Protoss protoss))
                                (case s [(zealot) 3] [(adept) 2] [(stalker) 1] [else 0])
                                (case s [(queen) 2] [(roach) 1] [else 0])))]
               [prev-e (and prev-door-tag (hash-ref alive-map prev-door-tag #f))]
               [chosen-e
                (cond
                  [occupied-guard (hash-ref alive-map (car occupied-guard) #f)]
                  [(and prev-e (> (door-rank (fp-entry-sym prev-e)) 0)
                        (fl<= (dist2d (fp-entry-x prev-e) (fp-entry-y prev-e) dx0 dy0) 24.0)) ; physics: 24.0t sticky door leash
                   prev-e]
                  [else
                    (let ([cands (filter (lambda (ee)
                                           (and (> (door-rank (fp-entry-sym ee)) 0)
                                                (not (recon-only-entry? ee))
                                                (fl<= (dist2d (fp-entry-x ee) (fp-entry-y ee) dx0 dy0) 24.0)))
                                         non-recon-eligible)])
                      (and (pair? cands)
                           (or confirmed-door (> (length non-recon-eligible) 1))
                           (argmax (lambda (ee)
                                     (fl- (fl* 100.0 (exact->inexact (door-rank (fp-entry-sym ee))))
                                          (dist2d (fp-entry-x ee) (fp-entry-y ee) dx0 dy0)))
                                   cands)))])])
          (if chosen-e
              (let ([dt (fp-entry-tag chosen-e)])
                (hash-set! v-sweep-ht 'choke-door-tag dt)
                (assign-tag! reg dt 'home-defense frame)
                dt)
              (begin (hash-remove! v-sweep-ht 'choke-door-tag) #f)))))
  ;; Use a defender's actual position on the inside of the wall. Keep
  ;; that point fixed through the lull, even if an old order takes the
  ;; defender away. A new foundation can invalidate the standing room.
  (define wall-reserve
    (and back-up-door? choke-door-tag (null? home-enemies)
         (let ([depth (dist2d (car wall-site) (cdr wall-site) (car home-xy) (cdr home-xy))]
               [post (hash-ref v-sweep-ht 'wall-reserve #f)])
           (or (and post (open-wall-point? (frame-perception-ally-all-grid fp) post) post)
               (for/first ([ee (in-list (entries-for 'home-defense))]
                           #:when (and (not (= (fp-entry-tag ee) choke-door-tag))
                                       (wall-support? ee)
                                       (fl< (dist2d (fp-entry-x ee) (fp-entry-y ee)
                                                    (car home-xy) (cdr home-xy)) depth)))
                 (cons (fp-entry-x ee) (fp-entry-y ee)))))))
  (if wall-reserve
      (hash-set! v-sweep-ht 'wall-reserve wall-reserve)
      (hash-remove! v-sweep-ht 'wall-reserve))
  (define nav-owm-entropy
    (if owm
        (fl* 2.0 (owm-epistemic-fog-uncertainty owm #:fog-staleness fog-stale-fl)) ; governor-param: OWM epistemic tech entropy proxy
        0.0))
  (define nav-owm-enemy-staleness-sec
    (cond
      [(not owm) -1.0]
      [(or (opponent-world-model? owm)
           (hash? owm)
           (fl> (to-fl (owm-enemy-production-staleness-sec owm frame) 0.0) 0.0))
       (to-fl (owm-enemy-production-staleness-sec owm frame) -1.0)]
      [else -1.0]))
  (define (pad-has-visible-pf? px py)
    (fp-grid-ormap-within (frame-perception-enemy-all-grid fp) px py 12.0 ; physics: 12.0t PF splash exclusion
                          (lambda (ee _d2) (eq? (fp-entry-sym ee) 'planetary-fortress))))
  (define harass-pad-memo-sig
    (vector home-breach?
            skirmish-mode?
            (length base-pts)
            (length global-eths)
            (hash-count v-sweep-ht)
            (inexact->exact (round (/ (car obj-xy) 2.0))) ; physics: 2.0t objective bucket
            (inexact->exact (round (/ (cdr obj-xy) 2.0)))
            (length (frame-perception-enemy-combat-units fp))
            (if (opponent-world-model? owm) (hash-count (opponent-world-model-known-bldgs owm)) 0)))
  (define prev-harass-pad-rec (hash-ref *harass-pad-memo-ht* reg #f))
  (define-values (outer-exp-1 outer-exp-2 midgame-runby-target-xy)
    (if (and (vector? prev-harass-pad-rec)
             (<= 1 (- frame (vector-ref prev-harass-pad-rec 0)) 12) ; governor-param: <=12f (0.53s) outer harass pad memo window
             (equal? harass-pad-memo-sig (vector-ref prev-harass-pad-rec 1)))
        (values (vector-ref prev-harass-pad-rec 2)
                (vector-ref prev-harass-pad-rec 3)
                (vector-ref prev-harass-pad-rec 4))
        (let* ([oe1 (and (or (not home-breach?) pre10m-bypass-raider-window?)
                         (not skirmish-mode?)
                         (select-exposed-outer-enemy-expansion
                          fp owm base-pts global-enemy-main-x global-enemy-main-y (car obj-xy) (cdr obj-xy)
                          #:visited-ht v-sweep-ht))]
               [oe2 (and oe1
                         (select-exposed-outer-enemy-expansion
                          fp owm base-pts global-enemy-main-x global-enemy-main-y (car obj-xy) (cdr obj-xy)
                          #:visited-ht v-sweep-ht
                          #:exclude-xy oe1))]
               [rb-xy
                (let* ([e-comb (frame-perception-enemy-combat-units fp)]
                       [eg-rb (frame-perception-enemy-all-grid fp)])
      (define-values (esx esy ewsum)
        (for/fold ([sx 0.0] [sy 0.0] [ws 0.0]) ([eu (in-list e-comb)])
          (define esym (rec-sym eu))
          (if (or (hash-ref ENDGAME-NOISE-SYMS esym #f)
                  (memq esym '(scv probe drone drone-burrowed)))
              (values sx sy ws)
              (let ([w (flmax 1.0 (sim-unit-profile-value (lookup-sim-unit-profile esym)))])
                (values (fl+ sx (fl* w (rec-x eu (car obj-xy))))
                        (fl+ sy (fl* w (rec-y eu (cdr obj-xy))))
                        (fl+ ws w))))))
      (define has-earmy? (fl> ewsum 0.0))
      (define earmy-cx (if has-earmy? (fl/ esx ewsum) global-enemy-main-x))
      (define earmy-cy (if has-earmy? (fl/ esy ewsum) global-enemy-main-y))
      (define vis-outer-th-pts
        (for/fold ([acc '()]) ([eth (in-list (fp-all-enemy-townhall-entries fp))])
          (define tx0 (rec-x eth global-enemy-main-x))
          (define ty0 (rec-y eth global-enemy-main-y))
          (if (fl>= (dist2d tx0 ty0 global-enemy-main-x global-enemy-main-y) 14.0) ; physics: >=14.0t outer enemy expansion
              (cons (cons tx0 ty0) acc)
              acc)))
      (define owm-outer-th-pts
        (if (or (opponent-world-model? owm) (opponent-world-summary? owm))
            (for/fold ([acc '()]) ([pt (in-list (owm-confirmed-enemy-base-pts owm))])
              (define tx0 (to-fl (car pt) global-enemy-main-x))
              (define ty0 (to-fl (cdr pt) global-enemy-main-y))
              (if (fl>= (dist2d tx0 ty0 global-enemy-main-x global-enemy-main-y) 14.0) ; physics: >=14.0t outer OWM base
                  (cons (cons tx0 ty0) acc)
                  acc))
            '()))
      (define raw-cands
        (filter pair?
                (append (list oe1 oe2
                              nav-enemy-third-xy nav-enemy-fourth-xy nav-enemy-fifth-xy)
                        vis-outer-th-pts
                        owm-outer-th-pts
                        (list nav-enemy-nat-xy))))
      (define dedup-cands
        (for/fold ([acc '()] #:result (reverse acc)) ([pt (in-list raw-cands)])
          (define px (to-fl (car pt) global-enemy-main-x))
          (define py (to-fl (cdr pt) global-enemy-main-y))
          (if (or (for/or ([bp (in-list base-pts)])
                    (fl<= (dist2d px py (car bp) (cdr bp)) 28.0)) ; physics: >28.0t clear of own bases
                  (pad-has-visible-pf? px py)
                  (sweep-pad-cleared? v-sweep-ht px py frame)
                  (for/or ([ep (in-list acc)])
                    (fl<= (dist2d px py (car ep) (cdr ep)) 8.0))) ; physics: 8.0t base-pad dedup
              acc
              (cons (cons px py) acc))))
      (for/fold ([best-pt #f] [best-sc -1e9] #:result best-pt) ([pt (in-list dedup-cands)])
        (define px (car pt))
        (define py (cdr pt))
        (define sd-cnt (pad-known-static-def-count fp owm px py 13.0)) ; physics: 13.0t known static defense radius
        (define d-earmy (dist2d px py earmy-cx earmy-cy))
        (define d-emain (dist2d px py global-enemy-main-x global-enemy-main-y))
        (define confirmed-outer-pt?
          (or (for/or ([tp (in-list vis-outer-th-pts)]) (fl<= (dist2d px py (car tp) (cdr tp)) 8.0))
              (for/or ([tp (in-list owm-outer-th-pts)]) (fl<= (dist2d px py (car tp) (cdr tp)) 8.0))))
        (define has-base-or-workers?
          (or confirmed-outer-pt?
              (fp-grid-ormap-within eg-rb px py 10.0 ; physics: 10.0t mineral line worker presence check
                                    (lambda (ee _d2) (memq (fp-entry-sym ee) '(scv probe drone drone-burrowed))))))
        (define zero-sd-score
          (if (= sd-cnt 0) 600.0 (fl* -320.0 (exact->inexact sd-cnt)))) ; governor-param: strongly prefer 0 known static defense
        (define army-clear-score
          (if (or (not has-earmy?) (fl>= d-earmy 18.0)) ; physics: >=18.0t away from main enemy army centroid
              400.0 ; governor-param: clear of main enemy army bonus
              -500.0)) ; governor-param: avoid enemy main army garrison
        (define outer-bonus
          (if (fl>= d-emain 24.0) 120.0 0.0)) ; pro-data: prefer 3rd/4th/5th outer mineral lines over Natural
        (define confirmed-bonus
          (if has-base-or-workers? 180.0 0.0)) ; governor-param: prefer confirmed/active outer mineral line
        (define dist-tiebreak
          (if has-earmy?
              (fl* 1.5 (flmin d-earmy 80.0)) ; physics: prefer farther from visible main enemy army
              0.0)) ; physics: when 0 enemy army visible, preserve canonical 3rd/4th/5th order (never chase own-half pads)
        (define sc
          (fl+ zero-sd-score
               (fl+ army-clear-score
                    (fl+ outer-bonus
                         (fl+ confirmed-bonus dist-tiebreak)))))
        (if (fl> sc best-sc)
            (values pt sc)
            (values best-pt best-sc))))])
          (hash-set! *harass-pad-memo-ht* reg (vector frame harass-pad-memo-sig oe1 oe2 rb-xy))
          (values oe1 oe2 rb-xy))))
  (define midgame-runby-flank-xy
    (and (pair? midgame-runby-target-xy)
         (let* ([hx0 (car home-xy)]
                [hy0 (cdr home-xy)]
                [tx0 (car midgame-runby-target-xy)]
                [ty0 (cdr midgame-runby-target-xy)]
                [mx0 (fl* 0.5 (fl+ hx0 tx0))]
                [my0 (fl* 0.5 (fl+ hy0 ty0))]
                [dx0 (fl- tx0 hx0)]
                [dy0 (fl- ty0 hy0)]
                [d0 (flmax 1.0 (flsqrt (fl+ (fl* dx0 dx0) (fl* dy0 dy0))))]
                [px0 (fl- 0.0 (fl/ dy0 d0))]
                [py0 (fl/ dx0 d0)]
                [c1 (cons (clamp-fl (fl+ mx0 (fl* 16.0 px0)) 12.0 188.0) ; physics: 16.0t outer-flank lateral offset
                          (clamp-fl (fl+ my0 (fl* 16.0 py0)) 12.0 188.0))]
                [c2 (cons (clamp-fl (fl- mx0 (fl* 16.0 px0)) 12.0 188.0) ; physics: 16.0t opposite lateral offset
                          (clamp-fl (fl- my0 (fl* 16.0 py0)) 12.0 188.0))])
           (if (fl>= (dist2d (car c1) (cdr c1) global-enemy-main-x global-enemy-main-y)
                     (dist2d (car c2) (cdr c2) global-enemy-main-x global-enemy-main-y))
               c1 c2))))
  ;; 1:11 Pro Snowball Finisher (>=9:00, win_prob >= 0.78, sup >= 55, >=1.60x OWM P50 army, >=1.25x income, no losing slope):
  ;; Drives main-army onto newest enemy mining expansion -> natural -> production core while harass-prong-a clamps the opposite outer mineral line.
  (define our-total-inc-sec (fl+ m-rate-sec-fl g-rate-sec-fl))
  (define enemy-owm-inc-sec
    (let* ([owm-m-min (if owm (to-fl (owm-estimated-min-rate owm) 0.0) 0.0)]
           [owm-g-min (if owm (to-fl (owm-estimated-gas-rate owm) 0.0) 0.0)]
           [owm-tot-min (fl+ owm-m-min owm-g-min)])
      (if (fl> owm-tot-min 0.0)
          (fl/ owm-tot-min 60.0) ; physics: convert OWM per-minute rate to per-second rate
          (let* ([ew-fl (flmax 0.0 (to-fl (owm-tactical-context-estimated-workers owm-ctx) 0.0))]
                 [eb-cnt (max (length global-eths)
                              (owm-tactical-context-confirmed-bases owm-ctx)
                              (if owm (owm-estimated-enemy-bases owm) 0))]
                 [eg-cnt (max (owm-tactical-context-confirmed-geysers owm-ctx)
                              (if owm (owm-estimated-enemy-gases owm) 0))]
                 [em-s (if (and (= eb-cnt 0) (fl<= ew-fl 0.0))
                           1.0
                           (flmax 1.0 (fl* 0.94 (flmin ew-fl (fl* 16.0 (exact->inexact (max 1 eb-cnt)))))))] ; physics: ~0.94 M/s per mineral worker
                 [eg-s (if (or (= eg-cnt 0) (fl<= ew-fl 12.0))
                           0.0
                           (fl* 0.87 (flmin (flmax 0.0 (fl- ew-fl 12.0))
                                            (fl* 3.0 (exact->inexact eg-cnt)))))]) ; physics: ~0.87 G/s per gas worker
            (fl+ em-s eg-s)))))
  (define snowball-enemy-p50-val
    (flmax 150.0
           (flmax vis-enemy-combat-val
                  (fl* silence-decay (owm-tactical-context-believed-army-val owm-ctx)))))
  (define snowball-army-ratio (fl/ ally-army-val-sweep snowball-enemy-p50-val))
  (define snowball-income-ratio (fl/ our-total-inc-sec (flmax 1.0 enemy-owm-inc-sec)))
  (define snowball-est-win-prob
    (let* ([ln-army (fllog (clamp-fl snowball-army-ratio 0.10 20.0))]
           [ln-inc  (fllog (clamp-fl snowball-income-ratio 0.25 10.0))]
           [logit   (fl+ (fl* 2.20 ln-army) (fl* 1.15 ln-inc))]) ; physics: Lanchester square-law + economic flow log-odds
      (flmax est-win-prob-sweep
             (fl/ 1.0 (fl+ 1.0 (flexp (fl- 0.0 logit)))))))
  (define pro-snowball-finisher-base?
    (and owm
         (>= frame PRO-SNOWBALL-FINISHER-START-FRAME)
         (not skirmish-mode?)
         (or (not home-breach?) decisive-closeout-small-home-poke?)
         (not attrition-bleeding-global?)
         (not (and bilat-present?
                   (fl>= bilat-own-60s-lost 450.0) ; physics: >=450 own resources lost in active trade
                   (fl< bilat-roll-60s-ratio 0.80))) ; pro-data: <0.80x active losing trade slope blocks snowball override
         (fl>= snowball-est-win-prob PRO-SNOWBALL-FINISHER-MIN-WIN-PROB)
         (fl>= ally-army-sup-sweep PRO-SNOWBALL-FINISHER-MIN-SUPPLY)
         (fl>= snowball-army-ratio PRO-SNOWBALL-FINISHER-MIN-ARMY-MULT)
         (fl>= snowball-income-ratio PRO-SNOWBALL-FINISHER-MIN-INCOME-MULT)))
  (define snowball-memo-sig
    (and pro-snowball-finisher-base?
         (vector (length global-eths)
                 (length base-pts)
                 (hash-count v-sweep-ht)
                 (if (opponent-world-model? owm) (hash-count (opponent-world-model-known-bldgs owm)) 0))))
  (define snowball-memo-rec
    (and snowball-memo-sig (hash-ref *snowball-tgt-memo-ht* reg #f)))
  (define-values (snowball-main-target-xy snowball-harass-opposite-xy)
    (cond
      [(not pro-snowball-finisher-base?)
       (values #f #f)]
      [(and (vector? snowball-memo-rec)
            (<= 0 (- frame (vector-ref snowball-memo-rec 0)) 16) ; governor-param: <=16f (0.71s) snowball pad selection memo window
            (equal? snowball-memo-sig (vector-ref snowball-memo-rec 1)))
       (values (vector-ref snowball-memo-rec 2) (vector-ref snowball-memo-rec 3))]
      [else
        (let* ([eg-sb (frame-perception-enemy-all-grid fp)]
               [pad-valid-enemy?
                (lambda (px py)
                  (and (not (sweep-pad-cleared? v-sweep-ht px py frame))
                       (not (for/or ([bp (in-list base-pts)])
                              (fl<= (dist2d px py (car bp) (cdr bp)) 28.0)))))] ; physics: >28.0t clear of own bases
               [pad-has-workers?
                (lambda (px py)
                  (fp-grid-ormap-within eg-sb px py 11.0 ; physics: 11.0t active mining worker check
                                        (lambda (ee _d2) (memq (fp-entry-sym ee) '(scv probe drone drone-burrowed)))))]
               [pad-recency-frame
                (lambda (px py)
                  (if (not (opponent-world-model? owm))
                      0.0
                      (for/fold ([best-f 0.0]) ([rec (in-hash-values (opponent-world-model-known-bldgs owm))])
                        (if (fl<= (dist2d (tracked-enemy-bldg-x rec) (tracked-enemy-bldg-y rec) px py) 8.0) ; physics: 8.0t base-pad match radius
                            (flmax best-f
                                   (exact->inexact
                                    (max (or (tracked-enemy-bldg-start-frame rec) 0)
                                         (or (tracked-enemy-bldg-ready-frame rec) 0)
                                         (or (tracked-enemy-bldg-last-seen-frame rec) 0))))
                            best-f))))]
               [raw-th-pts
                (append
                 (for/list ([eth (in-list global-eths)])
                   (cons (rec-x eth global-enemy-main-x) (rec-y eth global-enemy-main-y)))
                 (if (or (opponent-world-model? owm) (opponent-world-summary? owm))
                     (owm-confirmed-enemy-base-pts owm)
                     '())
                 (if (opponent-world-model? owm)
                     (append
                      (for/fold ([acc '()]) ([p (in-list (opponent-world-model-pads owm))])
                        (if (eq? (pad-belief-entry-state p) 'confirmed-base)
                            (cons (cons (to-fl (pad-belief-entry-x p) global-enemy-main-x)
                                        (to-fl (pad-belief-entry-y p) global-enemy-main-y))
                                  acc)
                            acc))
                      (for/fold ([acc '()]) ([rec (in-hash-values (opponent-world-model-known-bldgs owm))])
                        (if (memq (tracked-enemy-bldg-canon-type rec)
                                  '(nexus command-center command-center-flying orbital-command orbital-command-flying
                                    planetary-fortress hatchery lair hive))
                            (cons (cons (to-fl (tracked-enemy-bldg-x rec) global-enemy-main-x)
                                        (to-fl (tracked-enemy-bldg-y rec) global-enemy-main-y))
                                  acc)
                            acc)))
                     '()))]
               [dedup-th-pts
                (for/fold ([acc '()] #:result (reverse acc)) ([pt (in-list raw-th-pts)])
                  (define px (to-fl (car pt) global-enemy-main-x))
                  (define py (to-fl (cdr pt) global-enemy-main-y))
                  (if (or (not (pad-valid-enemy? px py))
                          (for/or ([ep (in-list acc)]) (fl<= (dist2d px py (car ep) (cdr ep)) 8.0))) ; physics: 8.0t base-pad dedup
                      acc
                      (cons (cons px py) acc)))]
               [outer-mining-exps
                (filter (lambda (pt)
                          (fl>= (dist2d (car pt) (cdr pt) global-enemy-main-x global-enemy-main-y) 23.0)) ; physics: >=23.0t outer 3rd/4th/5th expansion
                        dedup-th-pts)]
               [nat-exps
                (filter (lambda (pt)
                          (let ([dm (dist2d (car pt) (cdr pt) global-enemy-main-x global-enemy-main-y)])
                            (and (fl>= dm 12.0) (fl< dm 23.0)))) ; physics: 12..23t enemy Natural band
                        dedup-th-pts)]
               [est-e-bases
                (max (length global-eths)
                     (owm-tactical-context-confirmed-bases owm-ctx)
                     (if owm (owm-estimated-enemy-bases owm) 0))]
               [prod-core-pts
                (let ([ev-sb (spatial-grid-entries eg-sb)]
                      [en-sb (spatial-grid-count eg-sb)]
                      [ps-syms '(barracks factory starport gateway warp-gate robotics-facility stargate
                                 spawning-pool roach-warren hydralisk-den spire greater-spire ultralisk-cavern
                                 infestation-pit lurker-den-mp lurker-den)])
                  (append
                   (for/fold ([acc '()]) ([i (in-range en-sb)])
                     (define ee (vector-ref ev-sb i))
                     (if (and (entry-is-real-enemy-bldg? ee)
                              (memq (fp-entry-sym ee) ps-syms)
                              (pad-valid-enemy? (fp-entry-x ee) (fp-entry-y ee)))
                         (cons (cons (fp-entry-x ee) (fp-entry-y ee)) acc)
                         acc))
                   (if (opponent-world-model? owm)
                       (for/fold ([acc '()]) ([rec (in-hash-values (opponent-world-model-known-bldgs owm))])
                         (define bx (tracked-enemy-bldg-x rec))
                         (define by (tracked-enemy-bldg-y rec))
                         (if (and (memq (tracked-enemy-bldg-canon-type rec) ps-syms)
                                  (pad-valid-enemy? bx by))
                             (cons (cons bx by) acc)
                             acc))
                       '())))]
               [main-tgt
                (cond
                  [(pair? outer-mining-exps)
                   (argmax (lambda (pt)
                             (fl+ (if (pad-has-workers? (car pt) (cdr pt)) 40.0 0.0) ; governor-param: active mining expansion bonus
                                  (fl+ (dist2d (car pt) (cdr pt) global-enemy-main-x global-enemy-main-y)
                                       (fl* 0.01 (pad-recency-frame (car pt) (cdr pt)))))) ; governor-param: newest expansion recency priority
                           outer-mining-exps)]
                  [(pair? nat-exps)
                   (car nat-exps)]
                  [(and (>= est-e-bases 2)
                        (pad-valid-enemy? (car nav-enemy-nat-xy) (cdr nav-enemy-nat-xy)))
                   nav-enemy-nat-xy]
                  [(pair? prod-core-pts)
                   (argmin (lambda (pt) (dist2d (car home-xy) (cdr home-xy) (car pt) (cdr pt))) prod-core-pts)]
                  [(pad-valid-enemy? global-enemy-main-x global-enemy-main-y)
                   (cons global-enemy-main-x global-enemy-main-y)]
                  [else #f])]
               [harass-pool
                (filter pair?
                        (append outer-mining-exps
                                nat-exps
                                (list midgame-runby-target-xy outer-exp-1 outer-exp-2
                                      nav-enemy-third-xy nav-enemy-fourth-xy nav-enemy-fifth-xy
                                      nav-enemy-nat-xy
                                      (cons global-enemy-main-x global-enemy-main-y))))]
               [opp-tgt
                (and (pair? main-tgt)
                     (for/fold ([best #f] [bsc -1e9] #:result best) ([pt (in-list harass-pool)])
                       (define px (to-fl (car pt) global-enemy-main-x))
                       (define py (to-fl (cdr pt) global-enemy-main-y))
                       (define sep (dist2d px py (car main-tgt) (cdr main-tgt)))
                       (if (or (not (pad-valid-enemy? px py))
                               (pad-has-visible-pf? px py)
                               (fl< sep 16.0)) ; physics: >=16.0t opposite mineral-line separation from main-army target
                           (values best bsc)
                           (let* ([sd-c (pad-known-static-def-count fp owm px py 13.0)]
                                  [conf? (or (pad-has-workers? px py)
                                             (for/or ([tp (in-list dedup-th-pts)])
                                               (fl<= (dist2d px py (car tp) (cdr tp)) 8.0)))]
                                  [sc (fl+ (if conf? 160.0 0.0)
                                           (fl+ (if (= sd-c 0) 140.0 (fl* -100.0 (exact->inexact sd-c)))
                                                (fl* 2.0 sep)))]) ; governor-param: maximize separation onto opposite outer mineral line
                             (if (fl> sc bsc)
                                 (values (cons px py) sc)
                                 (values best bsc))))))])
          (when snowball-memo-sig
            (hash-set! *snowball-tgt-memo-ht* reg (vector frame snowball-memo-sig main-tgt opp-tgt)))
          (values main-tgt opp-tgt))]))
  (define eff-harass-pad-xy
    (or snowball-harass-opposite-xy midgame-runby-target-xy outer-exp-1))
  (define harass-behind-mineral-xy
    (and (pair? eff-harass-pad-xy)
         (compute-behind-mineral-line-harass-xy
          fp eff-harass-pad-xy home-xy (cons global-enemy-main-x global-enemy-main-y))))
  (define eff-harass-flank-xy
    (and (pair? eff-harass-pad-xy)
         (let* ([hx0 (car home-xy)]
                [hy0 (cdr home-xy)]
                [tx0 (car (or harass-behind-mineral-xy eff-harass-pad-xy))]
                [ty0 (cdr (or harass-behind-mineral-xy eff-harass-pad-xy))]
                [mx0 (fl* 0.5 (fl+ hx0 tx0))]
                [my0 (fl* 0.5 (fl+ hy0 ty0))]
                [dx0 (fl- tx0 hx0)]
                [dy0 (fl- ty0 hy0)]
                [d0 (flmax 1.0 (flsqrt (fl+ (fl* dx0 dx0) (fl* dy0 dy0))))]
                [px0 (fl- 0.0 (fl/ dy0 d0))]
                [py0 (fl/ dx0 d0)]
                [c1 (cons (clamp-fl (fl+ mx0 (fl* 18.0 px0)) 12.0 188.0) ; physics: 18.0t outer-flank lateral arc around front defenders
                          (clamp-fl (fl+ my0 (fl* 18.0 py0)) 12.0 188.0))]
                [c2 (cons (clamp-fl (fl- mx0 (fl* 18.0 px0)) 12.0 188.0) ; physics: 18.0t opposite outer-flank lateral arc
                          (clamp-fl (fl- my0 (fl* 18.0 py0)) 12.0 188.0))])
           (if (fl>= (dist2d (car c1) (cdr c1) global-enemy-main-x global-enemy-main-y)
                     (dist2d (car c2) (cdr c2) global-enemy-main-x global-enemy-main-y))
               c1 c2))))
  ;; W64-P1-4: Extract OWM enemy unit counts (including calibrated OWM unit counts) for all-race mode & AA guards
  (define owm-enemy-unit-counts
    (let* ([sum0 (cond [(opponent-world-summary? owm) owm]
                       [(opponent-world-model? owm) (opponent-world-model-last-summary owm)]
                       [else #f])]
           [uht (if (opponent-world-summary? sum0)
                    (opponent-world-summary-known-unit-counts sum0)
                    (hasheq))]
           [cal-uht (if owm (owm-calibrated-unit-counts owm) (hasheq))]
           [ku (and (opponent-world-model? owm)
                    (opponent-world-model-known-units owm))])
      (cond
        [(and (or (not (hash? uht)) (zero? (hash-count uht)))
              (or (not (hash? cal-uht)) (zero? (hash-count cal-uht)))
              (or (not (hash? ku)) (zero? (hash-count ku))))
         (hasheq)]
        [(and (hash? uht)
              (or (not (hash? cal-uht)) (zero? (hash-count cal-uht)))
              (or (not (hash? ku)) (zero? (hash-count ku))))
         uht]
        [else
         (define acc (make-hasheq))
         (when (hash? uht)
           (for ([(k v) (in-hash uht)])
             (when (and (symbol? k) (real? v) (> v 0))
               (hash-set! acc k (inexact->exact (truncate v))))))
         (when (hash? cal-uht)
           (for ([(k v) (in-hash cal-uht)])
             (when (and (symbol? k) (real? v) (> v 0))
               (hash-set! acc k (max (inexact->exact (round v)) (hash-ref acc k 0))))))
         (when (hash? ku)
           (define ku-cnts (make-hasheq))
           (for ([rec (in-hash-values ku)])
             (define ts (tracked-enemy-unit-type rec))
             (when (symbol? ts)
               (hash-set! ku-cnts ts (+ (hash-ref ku-cnts ts 0) 1))))
           (for ([(k v) (in-hash ku-cnts)])
             (hash-set! acc k (max v (hash-ref acc k 0)))))
         acc])))
  (define prior-raids
    (hash-ref (hash-ref (squad-registry-tether-map reg) 0 (hasheq)) 'harass-worker-priority-sids '()))
  (hash-set! (squad-registry-tether-map reg) 0
             (hasheq 'base-x (car home-xy)
                     'base-y (cdr home-xy)
                     'nat-x (car nat-spine-xy)
                     'nat-y (cdr nat-spine-xy)
                     'enemy-x global-enemy-main-x
                     'enemy-y global-enemy-main-y
                     'enemy-nat-x (car nav-enemy-nat-xy)
                     'enemy-nat-y (cdr nav-enemy-nat-xy)
                     'enemy-third-x (and nav-enemy-third-xy (car nav-enemy-third-xy))
                     'enemy-third-y (and nav-enemy-third-xy (cdr nav-enemy-third-xy))
                     'choke-door-tag choke-door-tag
                     'choke-door-xy (and choke-door-tag raw-door-xy)
                     'confirmed-enemy-geysers (owm-tactical-context-confirmed-geysers owm-ctx)
                     'cloak-risk? (or (owm-tactical-context-requires-detection? owm-ctx)
                                      (owm-tactical-context-hidden-cloak-risk? owm-ctx))
                     'owm-tech-entropy nav-owm-entropy
                     'owm-enemy-staleness-sec nav-owm-enemy-staleness-sec
                     'owm-enemy-unit-counts owm-enemy-unit-counts
                     'believed-enemy-army-supply (estimate-believed-enemy-army-supply fp owm silence-decay)
                     'est-win-prob est-win-prob-sweep
                     'vis-enemy-mobile-sup vis-enemy-mobile-sup
                     'zero-army-endgame-cleanup? zero-army-endgame-cleanup?
                     'winning-endgame-sweep-active? winning-endgame-sweep-active?
                     'winning-sweep-pt (and winning-endgame-sweep-active? obj-xy)
                     'winning-sweep-epoch (hash-ref v-sweep-ht 'winning-sweep-epoch 0)
                     'pro-snowball-finisher? pro-snowball-finisher-base?
                     'pro-snowball-target-xy snowball-main-target-xy
                     'pro-snowball-harass-xy snowball-harass-opposite-xy
                     'snowball-army-ratio snowball-army-ratio
                     'snowball-income-ratio snowball-income-ratio
                     'harass-flank-wp (or eff-harass-flank-xy midgame-runby-flank-xy)
                     'harass-behind-mineral-xy harass-behind-mineral-xy
                     'recon-ring-pts recon-ring-pts
                     'harass-alt-pts (filter values (list nav-enemy-third-xy nav-enemy-fourth-xy nav-enemy-fifth-xy nav-enemy-nat-xy))
                     'outer-base-wave-muster-hold? outer-base-wave-muster-hold?
                     'onbase-tank-sync-muster-hold? onbase-tank-sync-muster-hold?
                     'onbase-tank-sync-concave? onbase-tank-sync-concave?
                     'onbase-tank-vg-parity onbase-tank-vg-parity
                     'onbase-sieged-tank-cnt onbase-sieged-tank-cnt
                     'outer-runby-garrison-active? outer-runby-garrison-active?
                     'outer-runby-garrison-anchor-xy outer-runby-garrison-anchor-xy
                     'outer-runby-garrison-tags (if outer-runby-garrison-active?
                                                    (hash-keys outer-runby-garrison-set)
                                                    '())))

  ;; 4b. Cortex-Driven Multi-Prong / Outer-Base Pressure (`#301` Sec 5):
  ;;     When `goal-activations-sweep` or `push >= 0.58` with `supply >= 105` and linked main army,
  ;;     allow a bounded fast mobile raider/dropper/flank sub-cohort (`<= 16` supply, `>= 4` units or drop/flyer)
  ;;     to target an exposed outer enemy expansion (`>= 22.0t` from main enemy army centroid) without solo-trickling!

  ;; Anti-solo-trickle cleanup: merge depleted 1..2-unit ground-only harass remnants back into MainArmy
  ;; (skipping active P0-4.2 standoff caster excursion units in 'harass-prong-b)
  (define active-excursion-pre-ht (hash-ref v-sweep-ht 'caster-excursion-state-ht #f))
  (for ([hsid (in-list '(harass-prong-a harass-prong-b))])
    (define hents (entries-for hsid))
    (when (and (pair? hents)
               (< (length hents) 3) ; pro-data: <3 ground units cannot sustain standalone flank without trickling
               (for/and ([ee (in-list hents)])
                 (define t (fp-entry-tag ee))
                 (define s (fp-entry-sym ee))
                 (define ex-v (and (eq? hsid 'harass-prong-b) (hash? active-excursion-pre-ht) (hash-ref active-excursion-pre-ht t #f)))
                 (define ex-now? (and (vector? ex-v) (>= (vector-length ex-v) 6) (<= frame (vector-ref ex-v 1)))) ; governor-param: 6-slot excursion state
                 (and (not ex-now?)
                      (not (fp-entry-air? ee))
                      (not (hash-ref HARASS-CANDIDATE-SYMS s #f))
                      (not (hash-has-key? raid-set t))
                      (not (unit-has-cargo? (fp-entry-unit ee)))
                      (tenure-unlocked? reg t frame))))
      (for ([ee (in-list hents)])
        (assign-tag! reg (fp-entry-tag ee) 'main-army frame))))

  (let ([mp-main-ents (entries-for 'main-army)]
        [mp-reinf-ents (entries-for 'reinforce-staging)])
    (define-values (mp-mcx mp-mcy mp-msup mp-msp80)
      (entries-centroid-and-supply mp-main-ents (car stage-anchor) (cdr stage-anchor)))
    (define-values (_mp-rcx _mp-rcy mp-rsup _mp-rsp80)
      (entries-centroid-and-supply mp-reinf-ents (car stage-anchor) (cdr stage-anchor)))
    (define mp-cohere-r
      (clamp-fl (fl+ COHERE-BASE-RADIUS (fl* COHERE-PER-UNIT-SLOPE (exact->inexact (length mp-main-ents))))
                COHERE-MIN-RADIUS COHERE-MAX-RADIUS))
    (define main-safe-contain?
      (or (memq (squad-record-state (hash-ref (squad-registry-squads reg) 'main-army)) '(stage regroup))
          (point-in-own-territory? mp-mcx mp-mcy base-pts)))
    (define has-dedicated-raider-or-tr?
      (for/or ([ee (in-list mp-main-ents)])
        (or (hash-ref HARASS-CANDIDATE-SYMS (fp-entry-sym ee) #f)
            (memq (fp-entry-sym ee) '(adept hellion medivac warp-prism warp-prism-phasing overlord-transport)))))
    (define min-mp-msup
      (if (and (< sup-used-int 105) ; pro-data: 64..104 supply midgame multi-prong window
               (or main-safe-contain? has-dedicated-raider-or-tr?))
          20.0 ; pro-data: >=20 combat supply safe contain / raider core
          36.0)) ; pro-data: >=36 combat supply linked main army core
    (define main-army-linked?
      (and (not (eq? (squad-record-state (hash-ref (squad-registry-squads reg) 'main-army)) 'retreat))
           (fl>= mp-msup min-mp-msup)
           (fl< mp-rsup 12.0)  ; pro-data: <12 unmerged reinforcement supply confirms convoy link-up
           (fl<= mp-msp80 (fl+ mp-cohere-r 6.0)))) ; physics: cohesive main ball spread bound
    (when (and (macro-tactical-intent-harass-enabled? intent)
               (not home-breach?)
               (not outer-siege-regroup?)
               (not attrition-bleeding-global?)
               (not skirmish-mode?)
               (>= sup-used-int MULTIPRONG-MIN-SUPPLY-USED)
               main-army-linked?
               outer-exp-1)
      (define mp-ally-val (flmax (fl* mp-msup 62.5) (fp-ally-army-val fp)))
      (define mp-vis-val vis-enemy-combat-val)
      (define mp-bel-val
        (flmax mp-vis-val
               (fl* silence-decay (owm-tactical-context-believed-army-val owm-ctx))))
      (define mp-sigma
        (if owm (owm-epistemic-fog-uncertainty owm #:fog-staleness fog-stale-fl) (fl* 0.25 fog-stale-fl)))
      (define mp-feats
        (make-belief-consistent-goal-features
         #:race my-race
         #:workers worker-cnt-fl
         #:ready-bases th-done-cnt
         #:ready-geysers gas-done-cnt
         #:sat-ratio sat-ratio-fl
         #:worker-cap-frac worker-cap-frac-fl
         #:avail-min (to-fl (frame-perception-minerals fp) 0.0)
         #:avail-gas (to-fl (frame-perception-vespene fp) 0.0)
         #:min-rate-sec m-rate-sec-fl
         #:gas-rate-sec g-rate-sec-fl
         #:facility-drain-ratio fac-drain-fl
         #:open-slot-frac 0.25 ; governor-param: neutral open-slot prior
         #:our-bases (max 1 (length base-pts))
         #:enemy-estimated-bases (max 1
                                      (length global-eths)
                                      (owm-tactical-context-confirmed-bases owm-ctx)
                                      (if owm (owm-estimated-enemy-bases owm) 0))
         #:cheese-window-rem cheese-rem-fl
         #:t2-ready t2-ready-fl
         #:t3-ready t3-ready-fl
         #:our-upgrade-count (length ally-upgrades)
         #:enemy-upgrade-count (length enemy-upgs)
         #:enemy-air-share owm-air-share-fl
         #:ally-aa-share (if ally-has-any-mobile-aa? 0.50 0.0) ; governor-param: macro AA availability prior
         #:requires-anti-air? (owm-tactical-context-requires-anti-air? owm-ctx)
         #:ally-army-supply (flmax mp-msup total-combat-sup)
         #:supply-used sup-used-int
         #:ally-army-val mp-ally-val
         #:visible-enemy-val mp-vis-val
         #:believed-enemy-val mp-bel-val
         #:home-enemy-val home-e-val
         #:imminent-enemy-supply (owm-tactical-context-imminent-supply owm-ctx)
         #:own-workers-lost (and bilat-present? bilat-own-w-lost)
         #:enemy-workers-killed (and bilat-present? bilat-enemy-w-killed)
         #:own-army-lost (and bilat-present? bilat-own-army-lost)
         #:enemy-army-killed (and bilat-present? bilat-enemy-army-killed)
         #:own-resources-lost (and bilat-present? bilat-own-tot-lost)
         #:enemy-resources-lost (and bilat-present? bilat-enemy-tot-lost)
         #:rolling-60s-trade-ratio (and bilat-present? bilat-roll-60s-ratio)
         #:power-spike-active (if raw-power-spike? 1.0 0.0)
         #:fog-staleness fog-stale-fl
         #:fog-sigma mp-sigma
         #:frame frame))
      (define mp-goals (evaluate-goal-cortex mp-feats))
      (define mp-push (goal-activations-push mp-goals))
      (define mp-swp (goal-activations-sweep mp-goals))
      (define prev-mp-active? (eq? (hash-ref v-sweep-ht 'multiprong-cortex-active? #f) #t))
      (define mp-drive?
        (or (fl>= mp-push MULTIPRONG-CORTEX-DRIVE-MIN)
            (fl>= mp-swp MULTIPRONG-CORTEX-DRIVE-MIN)
            (and prev-mp-active?
                 (or (fl>= mp-push MULTIPRONG-CORTEX-HOLD-MIN)
                     (fl>= mp-swp MULTIPRONG-CORTEX-HOLD-MIN)))))
      (hash-set! v-sweep-ht 'multiprong-cortex-active? mp-drive?)
      (when mp-drive?
        (define ha-ents (entries-for 'harass-prong-a))
        (define hb-ents (entries-for 'harass-prong-b))
        (define existing-hsup
          (for/fold ([hs 0.0]) ([ee (in-list (append ha-ents hb-ents))])
            (fl+ hs (flmax 0.5 (fp-entry-sup ee)))))
        (define target-prong
          (if (null? ha-ents) 'harass-prong-a #f))
        (when (and target-prong (fl< existing-hsup 20.0)) ; pro-data: <=20 total supply in single harass-prong-a (no CG 0 eviction!)
          (define tgt-exp outer-exp-1)
          (define fast-cands
            (sort
             (filter (lambda (ee)
                       (define t (fp-entry-tag ee))
                       (and (not (equal? t escort-prism-tag))
                            (multiprong-fast-raider-entry? ee ally-upgrades)
                            (tenure-unlocked? reg t frame)
                            (not (fp-active-enemy-combat-within? fp (fp-entry-x ee) (fp-entry-y ee) 18.0)))) ; physics: never peel from active 18t combat
                     mp-main-ents)
             fl<
             #:key (lambda (ee)
                     (dist2d (fp-entry-x ee) (fp-entry-y ee) (car tgt-exp) (cdr tgt-exp)))))
          (when (pair? fast-cands)
            (define seed-e (car fast-cands))
            (define local-fast
              (filter (lambda (ee)
                        (fl<= (dist2d (fp-entry-x ee) (fp-entry-y ee)
                                      (fp-entry-x seed-e) (fp-entry-y seed-e))
                              14.0)) ; physics: 14.0t cohesive wing peel radius
                      fast-cands))
            (define keep-main-sup
              (if (< sup-used-int 105) 14.0 28.0)) ; pro-data: preserve >=14 sup at 64..104, >=28 sup at 105+
            (define max-peel-sup
              (flmin MULTIPRONG-MAX-COHORT-SUPPLY
                     (flmax 0.0 (fl- mp-msup keep-main-sup))))
            (define-values (chosen-rev chosen-sup)
              (for/fold ([acc '()] [csup 0.0]) ([ee (in-list local-fast)])
                (define usup (flmax 0.5 (fp-entry-sup ee)))
                (if (fl<= (fl+ csup usup) max-peel-sup)
                    (values (cons ee acc) (fl+ csup usup))
                    (values acc csup))))
            (define chosen (reverse chosen-rev))
            (define has-drop-or-flyer?
              (for/or ([ee (in-list chosen)])
                (or (fp-entry-air? ee)
                    (unit-has-cargo? (fp-entry-unit ee)))))
            (when (and (pair? chosen)
                       (or has-drop-or-flyer?
                           (and (>= (length chosen) 4) ; pro-data: >=4 ground units preserves FP-8b batching & prevents trickle
                                (fl>= chosen-sup MULTIPRONG-MIN-COHORT-SUPPLY))))
              (for ([ee (in-list chosen)])
                (assign-tag! reg (fp-entry-tag ee) target-prong frame)))))))
    ;; W49-OPEN-5, W55-P0-3, W61-P1-3D, W64-P1-4, W67-P1-4 & Pre-10m / Snowball Prongs:
    ;; Pre-10m (<13440f) dedicated raider/drop packs (4+ Hellions, 4+ Adepts, 8+ Speedlings, loaded drops),
    ;; Midgame (5:30-11:30, >=34 sup), Mid/Late-Game (>=8:00, >=44 sup), Snowball opposite-line clamp,
    ;; + Symmetric Cross-Race Unbreached 2+ Base Pooled main+staging CG 2 Flank Prongs (Zerg >=36, Protoss >=36, Terran >=40)
    (let* ([eff-army-sup (flmax mp-msup total-combat-sup)]
           [has-ling-speed?
            (not (not (or (memq 'metabolic-boost ally-upgrades)
                          (memq 'zerglingmovementspeed ally-upgrades)
                          (memq 'zergling-movement-speed ally-upgrades))))]
           [midgame-2base-unbreached?
            (and (>= (length base-pts) 2) ; pro-data: >=2 bases midgame economy unlocks pooled main+staging flank prong
                 (not home-breach?))]
           [zerg-midgame-unbreached?
            (and (memq my-race '(Zerg zerg)) midgame-2base-unbreached?)]
           [protoss-midgame-unbreached?
            (and (memq my-race '(Protoss protoss)) midgame-2base-unbreached?)]
           [terran-midgame-unbreached?
            (and (memq my-race '(Terran terran)) midgame-2base-unbreached?)]
           [pooled-runby-reinf-ents
            (if (or midgame-2base-unbreached? pro-snowball-finisher-base? (< frame 13440)) ; pro-data: <10:00 (13440f) pre-10m raider pool
                (filter (lambda (ee) (not (unit-staging-hold? ee))) mp-reinf-ents)
                '())]
           [pooled-combat-sup (fl+ mp-msup mp-rsup)]
           [main-cur-st (squad-record-state (hash-ref (squad-registry-squads reg) 'main-army))]
           [main-frag-or-retreating?
            (or (eq? main-cur-st 'retreat)
                (fl> mp-msp80 (fl+ mp-cohere-r 6.0)))] ; physics: never peel flank pack from a fragmented or retreating main-army
           [pre10m-genuine-econ-window?
            (and (<= (length base-pts) 3) ; pro-data: <=3 bases marks genuine pre-10m midgame (excludes 4-5b late-game fixtures)
                 (fl< pooled-combat-sup 80.0) ; pro-data: <80.0 combat supply pre-10m window
                 (or (pair? outer-exp-1)
                     (pair? midgame-runby-target-xy)
                     (pair? global-eths)))]
           [pre10m-bypass-raider-ok?
            (and pre10m-bypass-raider-window?
                 pre10m-genuine-econ-window?
                 (or outer-siege-regroup? (not main-frag-or-retreating?))
                 (fl>= (flmax pooled-combat-sup total-combat-sup) 18.0))] ; pro-data: >=18.0 total combat supply unlocks 4..8-sup pre-10m bypass raider
           [pre10m-raider-pack-ok?
            (or pre10m-bypass-raider-ok?
                (and (< frame 13440) ; pro-data: <10:00 (600s * 22.4fps = 13440f) pre-10m offensive worker-harass window
                     pre10m-genuine-econ-window?
                     (not home-breach?)
                     (not attrition-bleeding-global?)
                     (not main-frag-or-retreating?)
                     (fl>= pooled-combat-sup 20.0)))] ; pro-data: >=20.0 pooled combat supply retains >=12.0 core while sending 4..8-sup raider pack
           [snowball-opposite-prong-ok?
            (and pro-snowball-finisher-base?
                 (pair? snowball-harass-opposite-xy)
                 (not (eq? main-cur-st 'retreat))
                 (fl>= pooled-combat-sup PRO-SNOWBALL-FINISHER-MIN-SUPPLY))]
           [zerg-3base-runby-ok?
            (and zerg-midgame-unbreached?
                 (not main-frag-or-retreating?)
                 (fl>= eff-army-sup ZERG-FLANK-MIN-ARMY-SUP) ; pro-data: >=36.0 main combat army unlocks non-Mutalisk cg2 flank
                 (fl>= pooled-combat-sup ZERG-FLANK-MIN-ARMY-SUP))] ; pro-data: >=36.0 pooled supply retains core army after 6+ sup flank
           [protoss-midgame-runby-ok?
            (and protoss-midgame-unbreached?
                 (not main-frag-or-retreating?)
                 (fl>= eff-army-sup PROTOSS-FLANK-MIN-ARMY-SUP) ; pro-data: >=36.0 combat army unlocks Protoss pooled cg2 flank
                 (fl>= pooled-combat-sup PROTOSS-FLANK-MIN-ARMY-SUP))] ; pro-data: >=36.0 pooled main+staging supply retains >=72% core
           [terran-midgame-runby-ok?
            (and terran-midgame-unbreached?
                 (not main-frag-or-retreating?)
                 (fl>= eff-army-sup TERRAN-FLANK-MIN-ARMY-SUP) ; pro-data: >=40.0 combat army unlocks Terran pooled cg2 flank
                 (fl>= pooled-combat-sup TERRAN-FLANK-MIN-ARMY-SUP))] ; pro-data: >=40.0 pooled main+staging supply retains >=75% core
           [midgame-runby-ok?
            (and (>= frame MIDGAME-RUNBY-START-FRAME)
                 (<= frame MIDGAME-RUNBY-END-FRAME)
                 (not attrition-bleeding-global?)
                 (fl>= eff-army-sup MIDGAME-RUNBY-MIN-ARMY-SUP)
                 (fl>= mp-msup (fl+ MIDGAME-RUNBY-MIN-RETAIN-SUP MIDGAME-RUNBY-MIN-COHORT-SUP)))]
           [late-counter-harass-ok?
            (and (>= frame LATE-COUNTER-HARASS-START-FRAME)
                 (fl>= eff-army-sup LATE-COUNTER-HARASS-MIN-ARMY-SUP)
                 (fl>= mp-msup (fl+ LATE-COUNTER-HARASS-MIN-RETAIN-SUP LATE-COUNTER-HARASS-MIN-COHORT-SUP)))])
      (when (and (macro-tactical-intent-harass-enabled? intent)
                 (or pre10m-raider-pack-ok? snowball-opposite-prong-ok?
                     zerg-3base-runby-ok? protoss-midgame-runby-ok? terran-midgame-runby-ok?
                     midgame-runby-ok? late-counter-harass-ok?)
                 (or (not home-breach?) pre10m-bypass-raider-ok?)
                 (or snowball-opposite-prong-ok? pre10m-bypass-raider-ok? (not main-frag-or-retreating?))
                 (or (not outer-siege-regroup?) pre10m-bypass-raider-ok?)
                 (or (not home-def-trickle-muster-hold?) pre10m-bypass-raider-ok?)
                 (not zero-army-endgame-cleanup?)
                 (not winning-endgame-sweep-active?)
                 (not skirmish-mode?)
                 (not (eq? posture 'cheese-commit))
                 (null? (entries-for 'harass-prong-a))
                 (or snowball-harass-opposite-xy midgame-runby-target-xy outer-exp-1))
        (define r-tgt (or snowball-harass-opposite-xy midgame-runby-target-xy outer-exp-1))
        (define has-charge? (not (not (memq 'charge ally-upgrades))))
        (define has-blink?
          (not (not (or (memq 'blink ally-upgrades) (memq 'blink-tech ally-upgrades)))))
        (define has-stim?
          (not (not (or (memq 'stimpack ally-upgrades) (memq 'stim ally-upgrades)))))
        (define (local-enemy-combat-val-at px py rad)
          (for/fold ([ev 0.0])
                    ([ee (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp) px py rad))])
            (define esym (fp-entry-sym ee))
            (if (or (hash-ref ENDGAME-NOISE-SYMS esym #f)
                    (entry-unloaded-weaponless-transport-or-detector? ee)
                    (memq esym '(scv probe drone drone-burrowed))
                    (and (entry-is-real-enemy-bldg? ee)
                         (not (memq esym '(bunker planetary-fortress photon-cannon spine-crawler)))))
                ev
                (fl+ ev (sim-unit-profile-value (lookup-sim-unit-profile esym))))))
        (define (pick-runby-group sym-list min-cnt min-sup max-sup min-retain
                                  #:pool [cand-pool mp-main-ents]
                                  #:pool-sup [pool-sup mp-msup]
                                  #:prefer-light? [prefer-light? #f]
                                  #:ignore-tenure? [ignore-tenure? #f]
                                  #:combat-guard-dist [combat-guard-dist 18.0]
                                  #:max-local-enemy-val [max-local-enemy-val #f]
                                  #:max-cnt [max-cnt #f])
          (define raw
            (sort
             (filter (lambda (ee)
                       (define t (fp-entry-tag ee))
                       (define in-reinf? (eq? (squad-registry-owner-of reg t) 'reinforce-staging))
                       (and (not (equal? t escort-prism-tag))
                            (memq (fp-entry-sym ee) sym-list)
                            (or ignore-tenure? in-reinf? (tenure-unlocked? reg t frame))
                            (or (not (fp-active-enemy-combat-within? fp (fp-entry-x ee) (fp-entry-y ee) combat-guard-dist))
                                (and (real? max-local-enemy-val)
                                     (fl> (dist2d (fp-entry-x ee) (fp-entry-y ee) mp-mcx mp-mcy) 18.0) ; physics: >18.0t forward of main core
                                     (fl< (local-enemy-combat-val-at (fp-entry-x ee) (fp-entry-y ee) combat-guard-dist)
                                          max-local-enemy-val))))) ; physics: combat guard radius
                     cand-pool)
             fl<
             #:key (lambda (ee) (dist2d (fp-entry-x ee) (fp-entry-y ee) (car r-tgt) (cdr r-tgt)))))
          (and (>= (length raw) min-cnt)
               (let ([max-peel (flmin max-sup
                                      (flmax 0.0 (fl- pool-sup min-retain)))])
                 (and (fl>= max-peel min-sup)
                      ;; W63-P1-3: Scan up to 6 spatially-distinct candidate seeds in distance-to-target order
                      ;; so 1 forward scout never starves cluster selection while keeping O(N) per-frame latency!
                      (let seed-loop ([rem raw] [tested '()] [n-tested 0])
                        (cond
                          [(or (null? rem) (>= n-tested 6)) #f] ; governor-param: <=6 distinct cluster seeds caps scan at O(N)
                          [else
                           (define seed-e (car rem))
                           (define sx (fp-entry-x seed-e))
                           (define sy (fp-entry-y seed-e))
                           (if (for/or ([pt (in-list tested)])
                                 (fl<= (dist2d sx sy (car pt) (cdr pt)) 8.0)) ; physics: 8.0t spatial seed deduplication
                               (seed-loop (cdr rem) tested n-tested)
                               (let* ([local-g0
                                       (filter (lambda (ee)
                                                 (fl<= (dist2d (fp-entry-x ee) (fp-entry-y ee) sx sy)
                                                       16.0)) ; physics: 16.0t cohesive runby cluster radius
                                               raw)]
                                      [hit
                                       (and (>= (length local-g0) min-cnt)
                                            (let ([local-g
                                                   (if prefer-light?
                                                       (sort local-g0 fl< #:key (lambda (ee) (flmax 0.5 (fp-entry-sup ee))))
                                                       local-g0)])
                                              (define-values (c-rev c-sup _c-cnt)
                                                (for/fold ([acc '()] [cs 0.0] [cc 0]) ([ee (in-list local-g)])
                                                  (define us (flmax 0.5 (fp-entry-sup ee)))
                                                  (if (and (fl<= (fl+ cs us) max-peel)
                                                           (or (not max-cnt) (< cc max-cnt)))
                                                      (values (cons ee acc) (fl+ cs us) (add1 cc))
                                                      (values acc cs cc))))
                                              (define c-lst (reverse c-rev))
                                              (and (>= (length c-lst) min-cnt)
                                                   (fl>= c-sup min-sup)
                                                   c-lst)))])
                                 (or hit (seed-loop (cdr rem) (cons (cons sx sy) tested) (add1 n-tested)))))]))))))
        (define zerg-3base-chosen
          (and zerg-3base-runby-ok?
               (let* ([z-pool (append pooled-runby-reinf-ents mp-main-ents)]
                      [z-fast-sup
                       (for/fold ([fs 0.0]) ([ee (in-list z-pool)])
                         (if (memq (fp-entry-sym ee) '(zergling baneling roach))
                             (fl+ fs (flmax 0.5 (fp-entry-sup ee))) ; physics: >=0.5 minimum unit supply quantum
                             fs))]
                      ;; W63-P1-3 & W64-P1-4: Proportional 10..15% fast mobile Ling/Roach/Baneling flank allocation
                      [z-prop-max-sup
                       (flmax 8.0 ; pro-data: >=8.0 sup floor fits >=6.0-sup Ling/Bane/Roach or 4-Roach flank pack at 36+ supply
                              (flmin (fl* 0.15 (flmax z-fast-sup eff-army-sup)) ; governor-param: 15% proportional fast mobile supply
                                     (fl* 0.25 pooled-combat-sup)))] ; governor-param: <=25% of pooled combat supply preserves core army
                      [z-min-retain
                       (flmin 28.0 (fl* 0.72 pooled-combat-sup))]) ; governor-param: retain >=72% (up to 28+ sup) in main army
                 (or (pick-runby-group '(zergling) 12 ZERG-FLANK-MIN-COHORT-SUP z-prop-max-sup z-min-retain ; pro-data: >=12 Lings (6.0+ sup) CG 2 flank
                                       #:pool z-pool #:pool-sup pooled-combat-sup
                                       #:ignore-tenure? #t #:combat-guard-dist 14.0) ; physics: 14.0t non-engaged peel guard
                     (pick-runby-group '(zergling baneling) 8 ZERG-FLANK-MIN-COHORT-SUP z-prop-max-sup z-min-retain ; pro-data: >=8 Ling/Bane (6.0+ sup) CG 2 flank
                                       #:pool z-pool #:pool-sup pooled-combat-sup #:prefer-light? #t
                                       #:ignore-tenure? #t #:combat-guard-dist 14.0)
                     (pick-runby-group '(zergling baneling roach) LATE-COUNTER-HARASS-MIN-UNITS
                                       ZERG-FLANK-MIN-COHORT-SUP z-prop-max-sup z-min-retain ; pro-data: >=4 mixed Ling/Bane/Roach (6.0+ sup) CG 2 flank
                                       #:pool z-pool #:pool-sup pooled-combat-sup #:prefer-light? #t
                                       #:ignore-tenure? #t #:combat-guard-dist 14.0)
                     (pick-runby-group '(roach) LATE-COUNTER-HARASS-MIN-UNITS
                                       8.0 z-prop-max-sup z-min-retain ; pro-data: >=4 Roaches (8.0+ sup) CG 2 flank
                                       #:pool z-pool #:pool-sup pooled-combat-sup
                                       #:ignore-tenure? #t #:combat-guard-dist 14.0)
                     (pick-runby-group '(zergling) 6 3.0 z-prop-max-sup z-min-retain ; pro-data: fallback >=6 Lings (3.0+ sup) when <12 Lings clustered
                                       #:pool z-pool #:pool-sup pooled-combat-sup
                                       #:ignore-tenure? #t #:combat-guard-dist 14.0)
                     (pick-runby-group '(zergling baneling) 6 3.0 z-prop-max-sup z-min-retain ; pro-data: fallback >=6 Ling/Bane (3.0+ sup)
                                       #:pool z-pool #:pool-sup pooled-combat-sup #:prefer-light? #t
                                       #:ignore-tenure? #t #:combat-guard-dist 14.0)))))
        ;; W67-P1-4: Symmetric Protoss pooled main+staging midgame flank prong (PvZ/PvT/PvP)
        ;; Pools Charge Zealots, Adepts, Dark Templar, and Blink Stalkers (>=4 units = 8..12 sup, retaining >=72% core)
        (define protoss-midgame-chosen
          (and protoss-midgame-runby-ok?
               (let* ([p-pool (append pooled-runby-reinf-ents mp-main-ents)]
                      [p-melee-raider-syms
                       (append '(dark-templar adept) (if has-charge? '(zealot) '()))]
                      [p-all-raider-syms
                       (if has-blink? (append p-melee-raider-syms '(stalker)) p-melee-raider-syms)]
                      [p-fast-sup
                       (for/fold ([fs 0.0]) ([ee (in-list p-pool)])
                         (if (memq (fp-entry-sym ee) p-all-raider-syms)
                             (fl+ fs (flmax 0.5 (fp-entry-sup ee))) ; physics: >=0.5 minimum unit supply quantum
                             fs))]
                      [p-prop-max-sup
                       (flmax PROTOSS-FLANK-MIN-COHORT-SUP
                              (flmin PROTOSS-FLANK-MAX-COHORT-SUP
                                     (flmin (fl* 0.15 (flmax p-fast-sup eff-army-sup)) ; governor-param: 15% proportional mobile raider supply
                                            (fl* 0.28 pooled-combat-sup))))] ; governor-param: <=28% pooled supply retains >=72% core army
                      [p-min-retain (fl* 0.72 pooled-combat-sup)]) ; governor-param: retain >=72% pooled combat supply in main core
                 (or (pick-runby-group p-melee-raider-syms LATE-COUNTER-HARASS-MIN-UNITS
                                       PROTOSS-FLANK-MIN-COHORT-SUP p-prop-max-sup p-min-retain
                                       #:pool p-pool #:pool-sup pooled-combat-sup
                                       #:ignore-tenure? #t #:combat-guard-dist 14.0) ; physics: 14.0t non-engaged peel guard
                     (and has-blink?
                          (pick-runby-group p-all-raider-syms LATE-COUNTER-HARASS-MIN-UNITS
                                            PROTOSS-FLANK-MIN-COHORT-SUP p-prop-max-sup p-min-retain
                                            #:pool p-pool #:pool-sup pooled-combat-sup
                                            #:ignore-tenure? #t #:combat-guard-dist 14.0)))))) ; physics: 14.0t non-engaged peel guard
        ;; W67-P1-4: Symmetric Terran pooled main+staging midgame flank prong (TvZ/TvP/TvT)
        ;; Pools Hellions, Reapers, or Stim Marine/Marauder packs (6..12 Bio or >=4 Hellion/Reaper, >=40 sup, retaining >=75% core)
        (define terran-midgame-chosen
          (and terran-midgame-runby-ok?
               (let* ([t-pool (append pooled-runby-reinf-ents mp-main-ents)]
                      [t-all-raider-syms
                       (if has-stim? '(hellion reaper marine marauder) '(hellion reaper))]
                      [t-fast-sup
                       (for/fold ([fs 0.0]) ([ee (in-list t-pool)])
                         (if (memq (fp-entry-sym ee) t-all-raider-syms)
                             (fl+ fs (flmax 0.5 (fp-entry-sup ee))) ; physics: >=0.5 minimum unit supply quantum
                             fs))]
                      [t-prop-max-sup
                       (flmax 8.0 ; pro-data: >=8.0 sup floor fits 4-Hellion or 6..8-Bio flank pack at 40+ pooled supply
                              (flmin TERRAN-FLANK-MAX-COHORT-SUP
                                     (flmin (fl* 0.15 (flmax t-fast-sup eff-army-sup)) ; governor-param: 15% proportional mobile raider supply
                                            (fl* 0.25 pooled-combat-sup))))] ; governor-param: <=25% pooled supply retains >=75% core army
                      [t-min-retain (fl* 0.75 pooled-combat-sup)]) ; governor-param: retain >=75% pooled combat supply in main core
                 (or (pick-runby-group '(hellion) LATE-COUNTER-HARASS-MIN-UNITS
                                       8.0 t-prop-max-sup t-min-retain ; pro-data: >=4 Hellions (8.0+ sup) mobile outer runby
                                       #:pool t-pool #:pool-sup pooled-combat-sup
                                       #:ignore-tenure? #t #:combat-guard-dist 14.0 ; physics: 14.0t non-engaged peel guard
                                       #:max-cnt TERRAN-FLANK-MAX-UNITS)
                     (pick-runby-group '(hellion reaper) LATE-COUNTER-HARASS-MIN-UNITS
                                       TERRAN-FLANK-MIN-COHORT-SUP t-prop-max-sup t-min-retain
                                       #:pool t-pool #:pool-sup pooled-combat-sup #:prefer-light? #t
                                       #:ignore-tenure? #t #:combat-guard-dist 14.0 ; physics: 14.0t non-engaged peel guard
                                       #:max-cnt TERRAN-FLANK-MAX-UNITS)
                     (and has-stim?
                          (pick-runby-group '(marine marauder) TERRAN-FLANK-MIN-BIO-UNITS
                                            TERRAN-FLANK-MIN-COHORT-SUP t-prop-max-sup t-min-retain
                                            #:pool t-pool #:pool-sup pooled-combat-sup #:prefer-light? #t
                                            #:ignore-tenure? #t #:combat-guard-dist 14.0 ; physics: 14.0t non-engaged peel guard
                                            #:max-cnt TERRAN-FLANK-MAX-UNITS))))))
        (define pooled-midgame-chosen
          (or zerg-3base-chosen protoss-midgame-chosen terran-midgame-chosen))
        (define late-chosen
          (and (not pooled-midgame-chosen)
               late-counter-harass-ok?
               (or (pick-runby-group '(zergling) LATE-COUNTER-HARASS-MIN-UNITS
                                     LATE-COUNTER-HARASS-MIN-COHORT-SUP LATE-COUNTER-HARASS-MAX-COHORT-SUP LATE-COUNTER-HARASS-MIN-RETAIN-SUP)
                   ;; W59-P0-1A: Unlock Zerg Roach/Ling & Roach outer-base CG 2 runbys (4 Roaches = 8 sup or Roach+Ling mix)
                   (pick-runby-group '(zergling roach) LATE-COUNTER-HARASS-MIN-UNITS
                                     LATE-COUNTER-HARASS-MIN-COHORT-SUP LATE-COUNTER-HARASS-MAX-COHORT-SUP LATE-COUNTER-HARASS-MIN-RETAIN-SUP
                                     #:prefer-light? #t)
                   (pick-runby-group '(roach) LATE-COUNTER-HARASS-MIN-UNITS
                                     LATE-COUNTER-HARASS-MIN-COHORT-SUP LATE-COUNTER-HARASS-MAX-COHORT-SUP LATE-COUNTER-HARASS-MIN-RETAIN-SUP)
                   (pick-runby-group '(hellion) LATE-COUNTER-HARASS-MIN-UNITS
                                     LATE-COUNTER-HARASS-MIN-COHORT-SUP LATE-COUNTER-HARASS-MAX-COHORT-SUP LATE-COUNTER-HARASS-MIN-RETAIN-SUP)
                   (pick-runby-group '(hellion marine) LATE-COUNTER-HARASS-MIN-UNITS
                                     LATE-COUNTER-HARASS-MIN-COHORT-SUP LATE-COUNTER-HARASS-MAX-COHORT-SUP LATE-COUNTER-HARASS-MIN-RETAIN-SUP)
                   (pick-runby-group '(dark-templar zealot adept) LATE-COUNTER-HARASS-MIN-UNITS
                                     LATE-COUNTER-HARASS-MIN-COHORT-SUP LATE-COUNTER-HARASS-MAX-COHORT-SUP LATE-COUNTER-HARASS-MIN-RETAIN-SUP))))
        (define midgame-chosen
          (and (not pooled-midgame-chosen)
               (not late-chosen)
               midgame-runby-ok?
               (or (pick-runby-group '(zergling) LATE-COUNTER-HARASS-MIN-UNITS
                                     MIDGAME-RUNBY-MIN-COHORT-SUP MIDGAME-RUNBY-MAX-COHORT-SUP MIDGAME-RUNBY-MIN-RETAIN-SUP)
                   ;; W59-P0-1A: Unlock midgame Zerg Roach/Ling & Roach outer-base CG 2 runbys
                   (pick-runby-group '(zergling roach) LATE-COUNTER-HARASS-MIN-UNITS
                                     MIDGAME-RUNBY-MIN-COHORT-SUP MIDGAME-RUNBY-MAX-COHORT-SUP MIDGAME-RUNBY-MIN-RETAIN-SUP
                                     #:prefer-light? #t)
                   (pick-runby-group '(roach) LATE-COUNTER-HARASS-MIN-UNITS
                                     MIDGAME-RUNBY-MIN-COHORT-SUP MIDGAME-RUNBY-MAX-COHORT-SUP MIDGAME-RUNBY-MIN-RETAIN-SUP)
                   (pick-runby-group '(hellion) LATE-COUNTER-HARASS-MIN-UNITS
                                     MIDGAME-RUNBY-MIN-COHORT-SUP MIDGAME-RUNBY-MAX-COHORT-SUP MIDGAME-RUNBY-MIN-RETAIN-SUP)
                   (pick-runby-group '(adept) LATE-COUNTER-HARASS-MIN-UNITS
                                     MIDGAME-RUNBY-MIN-COHORT-SUP MIDGAME-RUNBY-MAX-COHORT-SUP MIDGAME-RUNBY-MIN-RETAIN-SUP)
                   (and has-charge?
                        (pick-runby-group '(zealot) LATE-COUNTER-HARASS-MIN-UNITS
                                          MIDGAME-RUNBY-MIN-COHORT-SUP MIDGAME-RUNBY-MAX-COHORT-SUP MIDGAME-RUNBY-MIN-RETAIN-SUP)))))
        (define pre10m-chosen
          (and (not pooled-midgame-chosen)
               (not late-chosen)
               (not midgame-chosen)
               pre10m-raider-pack-ok?
               (let* ([p10-hd-pool
                       (if (and pre10m-bypass-raider-ok? outer-siege-regroup?)
                           (filter (lambda (ee)
                                     (and (not (hash-has-key? leased-set (fp-entry-tag ee)))
                                          (not (memq (fp-entry-sym ee) '(scv probe drone drone-burrowed)))))
                                   (entries-for 'home-defense))
                           '())]
                      [p10-candidates
                       (append (if (and pre10m-bypass-raider-ok? (null? pooled-runby-reinf-ents))
                                   (filter (lambda (ee) (not (unit-staging-hold? ee))) mp-reinf-ents)
                                   pooled-runby-reinf-ents)
                               mp-main-ents
                               p10-hd-pool)]
                      [p10-pool (if recall-ground-raiders?
                                    (filter-not needed-at-breach? p10-candidates)
                                    p10-candidates)]
                      [p10-pool-sup
                       (for/fold ([ps 0.0]) ([ee (in-list p10-pool)])
                         (fl+ ps (flmax 0.5 (fp-entry-sup ee))))] ; physics: >=0.5 minimum unit supply
                      [bypass-only? (or outer-siege-regroup? home-breach?)]
                      [r-tgt-unwalled-3rd?
                       (let ([eg-rt (frame-perception-enemy-all-grid fp)])
                         (< (for/sum ([ee (in-list (fp-grid-query-radius eg-rt (car r-tgt) (cdr r-tgt) 13.0))]) ; physics: 13.0t outer-3rd wall/static-def scan
                              (if (memq (fp-entry-sym ee)
                                        '(bunker planetary-fortress photon-cannon spine-crawler siege-tank-sieged))
                                  2 ; pro-data: static-defense/sieged anchor weight
                                  (if (and (entry-is-real-enemy-bldg? ee)
                                           (memq (fp-entry-sym ee) '(supply-depot supply-depot-lowered barracks gateway pylon evolution-chamber)))
                                      1 0))) ; physics: wall structure count
                            2))] ; pro-data: <2 wall/static-def score marks unwalled outer 3rd for Speedling bypass
                      [loaded-or-bypass-air
                       (filter (lambda (ee)
                                 (define t (fp-entry-tag ee))
                                 (define es (fp-entry-sym ee))
                                 (and (not (equal? t escort-prism-tag))
                                      (or (eq? es 'oracle)
                                          (and (not bypass-only?) (eq? es 'banshee))
                                          (and (memq es '(medivac warp-prism warp-prism-phasing overlord-transport))
                                               (unit-has-cargo? (fp-entry-unit ee)))) ; physics: never detach empty unloaded transport solo as cg2 raider
                                      (not (fp-active-enemy-combat-within? fp (fp-entry-x ee) (fp-entry-y ee) 14.0)))) ; physics: 14.0t non-engaged peel guard
                               p10-pool)])
                 (or (and (pair? loaded-or-bypass-air)
                          (take loaded-or-bypass-air (min 2 (length loaded-or-bypass-air)))) ; pro-data: <=2 air/drop bypass raiders (4..8 sup)
                     (and (not bypass-only?)
                          (or (pick-runby-group '(hellion) LATE-COUNTER-HARASS-MIN-UNITS
                                                6.0 10.0 12.0 ; pro-data: >=4 Hellions (8 sup) retaining >=12 sup core pre-10m
                                                #:pool p10-pool #:pool-sup p10-pool-sup
                                                #:ignore-tenure? #t #:combat-guard-dist 14.0
                                                #:max-local-enemy-val (fl* HARASS-WORKER-FOCUS-DEFENDER-MAX
                                                                           (fl* 4.0 (sim-unit-profile-value (lookup-sim-unit-profile 'hellion))))) ; physics: <0.85x 4-Hellion value
                              (pick-runby-group '(adept) LATE-COUNTER-HARASS-MIN-UNITS
                                                6.0 10.0 12.0 ; pro-data: >=4 Adepts (8 sup) retaining >=12 sup core pre-10m
                                                #:pool p10-pool #:pool-sup p10-pool-sup
                                                #:ignore-tenure? #t #:combat-guard-dist 14.0
                                                #:max-local-enemy-val (fl* HARASS-WORKER-FOCUS-DEFENDER-MAX
                                                                           (fl* 4.0 (sim-unit-profile-value (lookup-sim-unit-profile 'adept))))) ; physics: <0.85x 4-Adept value
                              (and has-charge?
                                   (pick-runby-group '(zealot) LATE-COUNTER-HARASS-MIN-UNITS
                                                     8.0 10.0 16.0 ; pro-data: >=4 Chargelots (8 sup) retaining >=16 sup core pre-10m
                                                     #:pool p10-pool #:pool-sup p10-pool-sup
                                                     #:ignore-tenure? #t #:combat-guard-dist 14.0
                                                     #:max-local-enemy-val (fl* HARASS-WORKER-FOCUS-DEFENDER-MAX
                                                                                (fl* 4.0 (sim-unit-profile-value (lookup-sim-unit-profile 'zealot)))))) ; physics: <0.85x 4-Zealot value
                              (and has-blink?
                                   (pick-runby-group '(stalker) LATE-COUNTER-HARASS-MIN-UNITS
                                                     8.0 10.0 16.0 ; pro-data: >=4 Blink Stalkers (8 sup) retaining >=16 sup core pre-10m
                                                     #:pool p10-pool #:pool-sup p10-pool-sup
                                                     #:ignore-tenure? #t #:combat-guard-dist 14.0
                                                     #:max-local-enemy-val (fl* HARASS-WORKER-FOCUS-DEFENDER-MAX
                                                                                (fl* 4.0 (sim-unit-profile-value (lookup-sim-unit-profile 'stalker)))))))) ; physics: <0.85x 4-Stalker value
                     (and has-ling-speed?
                          (or (not bypass-only?) r-tgt-unwalled-3rd?)
                          (pick-runby-group '(zergling) 8
                                            4.0 6.0 12.0 ; pro-data: 8..12 Speedlings (4..6 sup) retaining >=12 sup core at >=18 total supply
                                            #:pool p10-pool #:pool-sup p10-pool-sup
                                            #:ignore-tenure? #t #:combat-guard-dist 14.0
                                            #:max-cnt 12 ; pro-data: 8..12 Speedlings pre-10m unwalled-3rd raider pack
                                            #:max-local-enemy-val (fl* HARASS-WORKER-FOCUS-DEFENDER-MAX
                                                                       (fl* 8.0 (sim-unit-profile-value (lookup-sim-unit-profile 'zergling)))))))))) ; physics: <0.85x 8-Speedling value
        (define snowball-chosen
          (and (not pooled-midgame-chosen)
               (not late-chosen)
               (not midgame-chosen)
               (not pre10m-chosen)
               snowball-opposite-prong-ok?
               (let ([sb-pool (append pooled-runby-reinf-ents mp-main-ents)])
                 (pick-runby-group '(zergling baneling roach hellion reaper adept dark-templar zealot stalker marine marauder)
                                   LATE-COUNTER-HARASS-MIN-UNITS
                                   6.0 12.0 42.0 ; pro-data: 6..12 sup snowball opposite-line clamp retaining >=42 sup main push
                                   #:pool sb-pool #:pool-sup pooled-combat-sup #:prefer-light? #t
                                   #:ignore-tenure? #t #:combat-guard-dist 14.0))))
        (define runby-chosen
          (or pooled-midgame-chosen late-chosen midgame-chosen pre10m-chosen snowball-chosen))
        (when (pair? runby-chosen)
          (for ([ee (in-list runby-chosen)])
            (assign-tag! reg (fp-entry-tag ee) 'harass-prong-a frame)))))
    ;; Zero-army endgame cleanup: lift <=20-sup prong cap and split fast ground/air across 2..3 sweep prongs!
    (when (and zero-army-endgame-cleanup?
               (not outer-siege-regroup?)
               outer-exp-1)
      (define cleanup-air-hunters?
        (for/or ([ee (in-list non-recon-eligible)])
          (and (fp-entry-air? ee)
               (not (unit-staging-hold? ee))
               (hash-has-key? AIR-CORNER-HUNTER-SYMS (fp-entry-sym ee)))))
      (define prong-plan
        (if cleanup-air-hunters?
            '()
            (list (cons 'harass-prong-a outer-exp-1))))
      (define max-tot-hsup (flmin 56.0 (fl* 0.65 total-combat-sup))) ; governor-param: <=56 sup (65% army) across cleanup prongs
      (for ([pp (in-list prong-plan)])
        (define psid (car pp))
        (define pexp (cdr pp))
        (when (and pexp (null? (entries-for psid)))
          (define cur-main (entries-for 'main-army))
          (define-values (_cmcx _cmcy cur-msup _cmsp)
            (entries-centroid-and-supply cur-main (car stage-anchor) (cdr stage-anchor)))
          (define cur-hsup
            (for/fold ([hs 0.0]) ([ee (in-list (append (entries-for 'harass-prong-a) (entries-for 'harass-prong-b)))])
              (fl+ hs (flmax 0.5 (fp-entry-sup ee)))))
          (define avail-peel
            (flmin 26.0 ; pro-data: <=26.0 supply per endgame cleanup sweep prong
                   (flmax 0.0 (fl- max-tot-hsup cur-hsup))
                   (flmax 0.0 (fl- cur-msup 16.0)))) ; pro-data: preserve >=16.0 supply in main-army prong
          (define swp-cands
            (sort
             (filter (lambda (ee)
                       (define t (fp-entry-tag ee))
                       (define s (fp-entry-sym ee))
                       (define p (lookup-sim-unit-profile s))
                       (and (not (equal? t escort-prism-tag))
                            (tenure-unlocked? reg t frame)
                            (not (and cleanup-air-hunters? (fp-entry-air? ee) (hash-has-key? AIR-CORNER-HUNTER-SYMS s)))
                            (not (hash-ref DETECTOR-OR-SUPPORT-SYMS s #f))
                            (not (hash-ref SLOW-NON-RETREATABLE-SYMS s #f))
                            (not (memq s '(siege-tank siege-tank-sieged thor thor-ap colossus queen queen-burrowed
                                           lurker lurker-mp lurker-burrowed lurker-mp-burrowed)))
                            (> (sim-unit-profile-gnd-hits p) 0)
                            (fl>= (sim-unit-profile-speed p) 3.00) ; physics: >=3.00 t/s mobile ground/air expansion sweeper
                            (not (fp-active-enemy-combat-within? fp (fp-entry-x ee) (fp-entry-y ee) 18.0))))
                     cur-main)
             fl<
             #:key (lambda (ee) (dist2d (fp-entry-x ee) (fp-entry-y ee) (car pexp) (cdr pexp)))))
          (define-values (swp-rev swp-sup)
            (for/fold ([acc '()] [cs 0.0]) ([ee (in-list swp-cands)])
              (define us (flmax 0.5 (fp-entry-sup ee)))
              (if (fl<= (fl+ cs us) avail-peel) (values (cons ee acc) (fl+ cs us)) (values acc cs))))
          (when (and (pair? swp-rev) (or (>= (length swp-rev) 3) (fl>= swp-sup 6.0))) ; pro-data: >=3 units or >=6 sup sweep prong
            (for ([ee (in-list swp-rev)])
              (assign-tag! reg (fp-entry-tag ee) psid frame)))))))

  ;; 4c. Endgame 12-Point Dead-Air Corner Sweep Routing (EXCLUSIVELY flying hunters; ground units stay on pathable pads)
  (define-values (air-hunter-prong-target-xy pure-flyer-main-air-target-xy)
    (cond
      [(not (and air-corner-sweep-active? (not home-breach?)))
       ;; Clearing the destination alone leaves the old hunters in the raid
       ;; squad. Recall them when scouting rules out a lifted building.
       (when (and sweep-ready? (not home-breach?)
                  (hash-ref v-sweep-ht 'active-hunter-air-corner #f))
         (for ([ee (in-list (entries-for 'harass-prong-a))]
               #:when (and (fp-entry-air? ee)
                           (hash-has-key? AIR-CORNER-HUNTER-SYMS (fp-entry-sym ee))))
           (assign-tag! reg (fp-entry-tag ee) 'main-army frame)))
       (hash-remove! v-sweep-ht 'active-hunter-air-corner)
       (hash-remove! v-sweep-ht 'active-hunter-air-corner-since)
       (values #f #f)]
      [else
       (define air-hunter-ents
         (filter (lambda (ee)
                   (and (fp-entry-air? ee)
                        (not (unit-staging-hold? ee))
                        (hash-has-key? AIR-CORNER-HUNTER-SYMS (fp-entry-sym ee))))
                 non-recon-eligible))
       (define has-known-gnd-target? (enemy-grid-has-real-combat-or-buildings? fp))
       (cond
         [(or (null? air-hunter-ents)
              (and (not vis-fly-bldg-xy)
                   (not zero-army-endgame-cleanup?)
                   has-known-gnd-target?))
          (values #f #f)]
         [else
          (define hcx (fp-entry-x (car air-hunter-ents)))
          (define hcy (fp-entry-y (car air-hunter-ents)))
          (define prev-hc0 (hash-ref v-sweep-ht 'active-hunter-air-corner #f))
          (define prev-hc-since (hash-ref v-sweep-ht 'active-hunter-air-corner-since frame))
          (when (and winning-endgame-sweep-active?
                     (pair? prev-hc0)
                     (or (>= (- frame prev-hc-since) 1008) ; physics: 45s full-map cross-corner flyer transit timeout
                         (for/or ([ae (in-list air-hunter-ents)])
                           (fl<= (dist2d (fp-entry-x ae) (fp-entry-y ae) (car prev-hc0) (cdr prev-hc0))
                                 5.5)))) ; physics: 5.5t flyer arrival clearance so 9.0t-sight flyers reveal dead-air corner
            (hash-set! v-sweep-ht (cons 'air-corner-f (pad-bucket-key (car prev-hc0) (cdr prev-hc0))) frame)
            (hash-remove! v-sweep-ht 'active-hunter-air-corner)
            (set! prev-hc0 #f))
          (define unvis-all (filter (lambda (cp) (not (air-corner-visited? cp))) air-corner-ring-pts))
          (define unvis-distinct
            (filter (lambda (cp) (fl> (dist2d (car cp) (cdr cp) (car recon-target-xy) (cdr recon-target-xy)) 6.0))
                    unvis-all))
          (define near-all (and (pair? unvis-all) (argmin (lambda (cp) (dist2d hcx hcy (car cp) (cdr cp))) unvis-all)))
          (define near-dist (and (pair? unvis-distinct) (argmin (lambda (cp) (dist2d hcx hcy (car cp) (cdr cp))) unvis-distinct)))
          (define prefer-distinct?
            (and near-dist
                 (or (not near-all)
                     (fl<= (fl- (dist2d hcx hcy (car near-dist) (cdr near-dist))
                                (dist2d hcx hcy (car near-all) (cdr near-all)))
                           60.0)))) ; physics: never detour >60t across the map just to avoid recon's corner
          (define cand-pool (if prefer-distinct? unvis-distinct (if (pair? unvis-all) unvis-all air-corner-ring-pts)))
          (define prev-hc prev-hc0)
          (define h-tgt
            (or vis-fly-bldg-xy
                (and (pair? prev-hc) (not (air-corner-visited? prev-hc)) (member prev-hc air-corner-ring-pts) prev-hc)
                (argmin (lambda (cp) (dist2d hcx hcy (car cp) (cdr cp))) cand-pool)))
          (unless (equal? h-tgt prev-hc0)
            (hash-set! v-sweep-ht 'active-hunter-air-corner-since frame))
          (hash-set! v-sweep-ht 'active-hunter-air-corner h-tgt)
          (define has-gnd-combat?
            (for/or ([ee (in-list non-recon-eligible)])
              (and (not (fp-entry-air? ee))
                   (not (hash-ref DETECTOR-OR-SUPPORT-SYMS (fp-entry-sym ee) #f)))))
          (cond
            [has-gnd-combat?
             (for ([ee (in-list (entries-for 'harass-prong-a))])
               (unless (fp-entry-air? ee)
                 (assign-tag! reg (fp-entry-tag ee) 'main-army frame)))
             (for ([ee (in-list air-hunter-ents)])
               (assign-tag! reg (fp-entry-tag ee) 'harass-prong-a frame))
             (values h-tgt #f)]
            [(and has-known-gnd-target? (not vis-fly-bldg-xy))
             (for ([ee (in-list (take air-hunter-ents (min (length air-hunter-ents) (max 1 (quotient (length air-hunter-ents) 3)))))])
               (assign-tag! reg (fp-entry-tag ee) 'harass-prong-a frame))
             (values h-tgt #f)]
            [else
             (hash-set! v-sweep-ht 'active-sweep-is-air-corner? #t)
             (values #f h-tgt)])])]))

  ;; W72-P0-4.2: Standoff 3.5s (78f) Forward Spell-Excursion for Casters ('harass-prong-b / CG 6)
  ;; & >=2 Disabled-Siege/Capital-Anchor Commit Bonus Tracker
  (define-values (caster-excursion-squad-active? caster-excursion-obj-xy caster-excursion-standoff-r disabled-siege-anchor-cnt-global)
    (let* ([cex-ht (hash-ref! v-sweep-ht 'caster-excursion-state-ht (lambda () (make-hasheqv)))]
           [e-prev-ht (hash-ref! v-sweep-ht 'enemy-siege-anchor-prev-xy-ht (lambda () (make-hasheqv)))]
           [e-abd-ht (hash-ref! v-sweep-ht 'enemy-siege-abducted-until-ht (lambda () (make-hasheqv)))]
           [main-sq-ex (hash-ref (squad-registry-squads reg) 'main-army)]
           [raw-main-ents-ex (entries-for 'main-army)]
           [hd-sq-ex (hash-ref (squad-registry-squads reg) 'home-defense)]
           [hd-ents-ex (entries-for 'home-defense)]
           [use-hd-ex? (> (length hd-ents-ex) (length raw-main-ents-ex))]
           [front-sq-ex (if use-hd-ex? hd-sq-ex main-sq-ex)]
           [main-st-ex (squad-record-state front-sq-ex)]
           [main-ents-ex (if use-hd-ex? hd-ents-ex raw-main-ents-ex)]
           [eg-ex (frame-perception-enemy-all-grid fp)]
           [effs-ex (or effects (hash-ref v-sweep-ht 'active-effects '()))])
      (when (< frame prev-f) ; governor-param: rewind-safe state clear
        (hash-clear! cex-ht)
        (hash-clear! e-prev-ht)
        (hash-clear! e-abd-ht))
      (define-values (ex-mcx ex-mcy _ex-msup _ex-msp)
        (entries-centroid-and-supply main-ents-ex (car stage-anchor) (cdr stage-anchor)))
      (define cloud-eff-pts
        (if (list? effs-ex)
            (for/fold ([acc '()]) ([ef (in-list effs-ex)] #:when (hash? ef))
              (define etp (or (hash-ref ef 'type #f) (hash-ref ef 'sym #f) (hash-ref ef 'effect-id #f)))
              (if (or (memq etp '(blinding-cloud)) (memv etp '(10 2063))) ; sc2-constant: 10 BlindingCloud effect, 2063 ability
                  (cons (cons (to-fl (hash-ref ef 'x -999.0) -999.0) ; physics: -999 sentinel
                              (to-fl (hash-ref ef 'y -999.0) -999.0)) ; physics: -999 sentinel
                        acc)
                  acc))
            '()))
      (define (siege-or-capital-anchor-sym? es)
        (not (not (memq es '(siege-tank-sieged siege-tank lurker-burrowed lurker-mp-burrowed lurker lurker-mp
                             colossus disruptor tempest carrier mothership brood-lord thor thor-ap battlecruiser
                             liberator-ag liberator immortal archon high-templar viper infestor)))))
      (define (buff-list-has-any? bs targets)
        (and (list? bs)
             (for/or ([b (in-list bs)])
               (member b targets))))
      (define near-28t-enemies
        (if (null? main-ents-ex)
            '()
            (fp-grid-query-radius eg-ex ex-mcx ex-mcy 38.0))) ; physics: 38.0t siege/capital standoff scan around main-army centroid (16..26t vanguard)
      (define seen-e-ex (make-hasheqv))
      (define-values (disabled-cnt active-siege-targets)
        (for/fold ([dc 0] [tgts '()]) ([ee (in-list near-28t-enemies)])
          (define etag (fp-entry-tag ee))
          (define esym (fp-entry-sym ee))
          (cond
            [(or (and (> etag 0) (hash-has-key? seen-e-ex etag)) ; physics: >0 positive tag dedup
                 (entry-is-hallucination? ee)
                 (not (siege-or-capital-anchor-sym? esym)))
             (values dc tgts)]
            [else
             (when (> etag 0) (hash-set! seen-e-ex etag #t)) ; physics: >0 positive tag dedup
             (define ex0 (fp-entry-x ee))
             (define ey0 (fp-entry-y ee))
             (define d-main (dist2d ex0 ey0 ex-mcx ex-mcy))
             (define eu (fp-entry-unit ee))
             (define ebuffs (if (hash? eu) (hash-ref eu 'buffs '()) '()))
             (define esh (if (hash? eu) (to-fl (hash-ref eu 'shield (hash-ref eu 'shields 0.0)) 0.0) 0.0))
             (define emax-sh
               (if (hash? eu)
                   (to-fl (hash-ref eu 'max-shield (hash-ref eu 'shield-max 0.0)) 0.0)
                   0.0))
             (define een (if (hash? eu) (to-fl (hash-ref eu 'energy 999.0) 999.0) 999.0)) ; physics: 999 non-caster sentinel
             (define prev-ev (and (> etag 0) (hash-ref e-prev-ht etag #f))) ; physics: >0 positive tag
             (when (and (vector? prev-ev)
                        (<= (- frame (vector-ref prev-ev 3)) 20) ; physics: <=20f recent position sample
                        (fl>= (fl- (dist2d (vector-ref prev-ev 0) (vector-ref prev-ev 1) ex-mcx ex-mcy) d-main) 4.0) ; physics: >=4.0t sudden inward displacement = Abduct
                        (fl<= d-main 15.0)) ; physics: <=15.0t pulled into main-army engagement ring
               (hash-set! e-abd-ht etag (+ frame 90))) ; pro-data: 4.0s (90f) Abduct isolation commit window
             (define emp-drained?
               (or (buff-list-has-any? ebuffs '(emp-round emp))
                   (and (memq esym '(archon immortal colossus disruptor tempest carrier mothership))
                        (or (and (fl>= emax-sh 80.0) (fl<= esh 15.0)) ; physics: >=80 max-shield stripped to <=15 by EMP
                            (and (vector? prev-ev)
                                 (<= (- frame (vector-ref prev-ev 3)) 16) ; physics: <=16f sudden shield strip
                                 (fl>= (fl- (vector-ref prev-ev 2) esh) 60.0)))) ; physics: >=60 shield stripped instantaneously
                   (and (memq esym '(high-templar viper infestor))
                        (fl<= een 25.0)))) ; physics: <=25e caster energy drained by EMP/Feedback
             (when (> etag 0) ; physics: >0 positive tag
               (hash-set! e-prev-ht etag (vector ex0 ey0 esh frame)))
             (define clouded?
               (or (buff-list-has-any? ebuffs '(blinding-cloud 83)) ; sc2-constant: buff 83 BlindingCloud
                   (for/or ([cp (in-list cloud-eff-pts)])
                     (fl<= (dist2d ex0 ey0 (car cp) (cdr cp)) 2.6)))) ; sc2-constant: 2.0t BlindingCloud radius + 0.6t hull
             (define matrixed?
               (buff-list-has-any? ebuffs '(interference-matrix interference-matrix-carrier 277 300 267 285))) ; sc2-constant: Interference Matrix buff IDs
             (define abducted?
               (or (and (hash? eu) (eq? (hash-ref eu 'abducted? #f) #t))
                   (buff-list-has-any? ebuffs '(abduct 2067)) ; sc2-constant: 2067 Abduct
                   (and (> etag 0) (<= frame (hash-ref e-abd-ht etag -9999))))) ; physics: active Abduct latch
             (define is-disabled? (or clouded? matrixed? abducted? emp-drained?))
             (values (if (and is-disabled? (fl<= d-main 36.0)) (+ dc 1) dc) ; physics: <=36.0t standoff horizon from main-army centroid
                     (if (and (not clouded?) (not matrixed?) (fl>= d-main 12.5) (fl<= d-main 37.5)) ; pro-data: 12.5..37.5t centroid standoff band (covers 16..26t vanguard)
                         (cons ee tgts)
                         tgts))])))
      (define main-in-standoff-for-excursion?
        (and (pair? main-ents-ex)
             (not skirmish-mode?)
             (not last-stand-breach?)
             (not core-main-th-breached-10t?)
             (or (memq main-st-ex '(stage regroup))
                 (and use-hd-ex? (not (eq? main-st-ex 'retreat))))
             (pair? active-siege-targets)))
      (define (point-pd-exposure px py flyer?)
        (for/fold ([pen 0.0]) ([te (in-list (fp-grid-query-radius eg-ex px py 13.5))]) ; physics: 13.5t point-defense & AA threat scan
          (define ts (fp-entry-sym te))
          (define td (dist2d px py (fp-entry-x te) (fp-entry-y te)))
          (cond
            [(and (memq ts '(missile-turret spore-crawler)) flyer? (fl<= td 11.0)) ; sc2-constant: 7.0t AA turret + 4.0t avoidance gradient
             (fl+ pen (fl+ 140.0 (fl* 180.0 (flmax 0.0 (fl- 1.0 (fl/ td 11.0))))))] ; governor-param: continuous distance penalty away from AA turret
            [(and (memq ts '(photon-cannon bunker planetary-fortress)) (fl<= td 10.5)) ; sc2-constant: 7.0t static defense + 3.5t avoidance gradient
             (fl+ pen (fl+ 120.0 (fl* 160.0 (flmax 0.0 (fl- 1.0 (fl/ td 10.5))))))] ; governor-param: continuous static PD avoidance penalty
            [(and flyer? (memq ts '(thor thor-ap viking-fighter viking)) (fl<= td 12.0)) ; sc2-constant: 10..11t heavy AA range + margin
             (fl+ pen (fl+ 90.0 (fl* 120.0 (flmax 0.0 (fl- 1.0 (fl/ td 12.0))))))] ; governor-param: continuous heavy mobile AA avoidance
            [(and (not flyer?) (eq? ts 'siege-tank-sieged) (fl<= td 13.2)) ; sc2-constant: 13.0t Sieged Tank splash range
             (fl+ pen 45.0)] ; governor-param: ground Tank overlap cost
            [else pen])))
      (define (pick-excursion-target-for-caster csym cen cx0 cy0)
        (define flyer? (not (not (memq csym '(viper raven)))))
        (define matching
          (filter (lambda (te)
                    (define ts (fp-entry-sym te))
                    (case csym
                      [(viper)
                       (or (and (fl>= cen 100.0) (not (fp-entry-air? te))) ; sc2-constant: 100e BlindingCloud on ground siege
                           (and (fl>= cen 75.0) (not (eq? ts 'mothership))))] ; sc2-constant: 75e Abduct (non-heroic)
                      [(infestor)
                       (and (memq 'neural-parasite ally-upgrades)
                            (fl>= cen 100.0) ; sc2-constant: 100e Neural Parasite
                            (memq ts '(siege-tank-sieged siege-tank thor thor-ap colossus disruptor
                                       immortal archon tempest carrier battlecruiser brood-lord)))]
                      [(raven)
                       (memq ts '(siege-tank-sieged siege-tank colossus disruptor tempest carrier mothership
                                  thor thor-ap battlecruiser immortal liberator-ag high-templar viper infestor))]
                      [(ghost)
                       (memq ts '(high-templar archon immortal colossus disruptor tempest carrier mothership
                                  viper infestor lurker-burrowed lurker-mp-burrowed brood-lord))]
                      [(high-templar) #t]
                      [else #f]))
                  active-siege-targets))
        (and (pair? matching)
             (let* ([best-te (argmin (lambda (te) (dist2d ex-mcx ex-mcy (fp-entry-x te) (fp-entry-y te))) matching)]
                    [etx (fp-entry-x best-te)]
                    [ety (fp-entry-y best-te)]
                    [ets (fp-entry-sym best-te)]
                    [gnd-clump-cnt
                     (if (and (eq? csym 'viper) (fl>= cen 100.0) (not (fp-entry-air? best-te))) ; sc2-constant: 100e BlindingCloud clump check
                         (for/sum ([ne (in-list (fp-grid-query-radius eg-ex etx ety 3.0))]) ; sc2-constant: 2.0t Cloud radius + margin
                           (if (and (not (fp-entry-bldg? ne)) (not (fp-entry-air? ne)) (fp-entry-combat? ne)) 1 0))
                         0)]
                    [cast-r
                     (case csym
                       [(viper)
                        (if (and (fl>= cen 100.0) (not (fp-entry-air? best-te)) (or (>= gnd-clump-cnt 2) (eq? ets 'siege-tank-sieged)))
                            10.5 ; sc2-constant: 11.0t BlindingCloud - 0.5t = 10.5t
                            8.8)] ; sc2-constant: 9.3t Abduct - 0.5t = 8.8t
                       [(infestor) 8.6] ; sc2-constant: 9.0t Neural Parasite - 0.4t = 8.6t
                       [(ghost) 9.8] ; sc2-constant: 10.3t EMP - 0.5t = 9.8t
                       [(high-templar) 8.8] ; sc2-constant: 9.3t Psi Storm - 0.5t = 8.8t
                       [(raven) 8.8] ; sc2-constant: 9.3t Interference Matrix - 0.5t = 8.8t
                       [else 8.8])]
                    [base-ang (atan (fl- ex-mcy ety) (fl- ex-mcx etx))]
                    [best-pt-info
                     (for/fold ([bpt #f] [bpen +inf.0] #:result bpt)
                               ([da (in-list '(0.0 0.42 -0.42 0.84 -0.84 1.25 -1.25))]) ; physics: 0 / +-24deg / +-48deg / +-72deg lateral PD-avoidance rays
                       (define ang (fl+ base-ang da))
                       (define px (clamp-fl (fl+ etx (fl* cast-r (cos ang))) 8.0 248.0)) ; physics: playable map bounds
                       (define py (clamp-fl (fl+ ety (fl* cast-r (sin ang))) 8.0 248.0)) ; physics: playable map bounds
                       (define inf-3tank-lethal?
                         (and (eq? csym 'infestor)
                              (>= (for/sum ([st (in-list active-siege-targets)])
                                    (if (and (eq? (fp-entry-sym st) 'siege-tank-sieged)
                                             (fl<= (dist2d px py (fp-entry-x st) (fp-entry-y st)) 13.2)) ; sc2-constant: 13.0t Sieged Tank splash at landing point (3*40=120 > 90 HP)
                                        1
                                        0))
                                  3))) ; physics: <3 unclouded overlapping Sieged Tanks at landing spot prevents 90-HP Infestor one-shot
                       (if (or inf-3tank-lethal?
                               (and (not flyer?) (not (terrain-ground-playable? fp (hash-ref v-sweep-ht 'gnd-pad-pts base-pts) px py))))
                           (values bpt bpen)
                           (let ([pen (fl+ (point-pd-exposure px py flyer?)
                                           (fl* 0.6 (dist2d cx0 cy0 px py)))]) ; governor-param: prefer shortest safe lateral step
                             (if (fl< pen bpen)
                                 (values (vector px py cast-r) pen)
                                 (values bpt bpen)))))])
               best-pt-info)))
      (define active-ex-pts '())
      (define min-ex-standoff 10.5) ; sc2-constant: 10.5t default Cloud excursion standoff
      (when (or (pair? (frame-perception-ally-spellcasters fp))
                (> (hash-count cex-ht) 0)) ; governor-param: O(1) skip when 0 live or latched excursion casters
        (for ([ee (in-list eligible-entries)])
          (define tag (fp-entry-tag ee))
          (define csym (fp-entry-sym ee))
          (when (memq csym '(viper infestor ghost high-templar raven))
            (define uh (fp-entry-unit ee))
            (define req-en (cond [(eq? csym 'raven) 50.0] [(eq? csym 'infestor) 100.0] [else 75.0])) ; sc2-constant: 50e Matrix, 100e Neural, 75e Cloud/Abduct/EMP/Storm
            (define cen (if (hash? uh) (to-fl (hash-ref uh 'energy 0.0) 0.0) 0.0))
            (define ehp (unit-ehp-fraction uh))
            (define cur-owner (squad-registry-owner-of reg tag))
            (define near-main? (fl<= (dist2d (fp-entry-x ee) (fp-entry-y ee) ex-mcx ex-mcy) 34.0)) ; physics: <=34.0t tethered to main-army centroid during 37.5t standoff excursion
            (define prev-ex (hash-ref cex-ht tag #f))
            (define prev-active?
              (and (vector? prev-ex) (>= (vector-length prev-ex) 6) (<= 0 (vector-ref prev-ex 1)))) ; governor-param: active excursion marker
            (define peel-until (if (and (vector? prev-ex) (>= (vector-length prev-ex) 6)) (vector-ref prev-ex 2) -9999))
            (cond
              [prev-active?
               (define start-f (vector-ref prev-ex 0))
               (define exp-f (vector-ref prev-ex 1))
               (define tgt-info
                 (and main-in-standoff-for-excursion?
                      (or (<= frame exp-f)
                          (and (eq? csym 'viper) (fl>= cen 125.0))) ; sc2-constant: >=125e loaded Viper stays on excursion target until cast rather than backward-leashing
                      (fl>= cen req-en)
                      (fl>= ehp 0.60) ; pro-data: >=60% HP+shields floor for caster excursion survival
                      near-main?
                      (pick-excursion-target-for-caster csym cen (fp-entry-x ee) (fp-entry-y ee))))
               (if tgt-info
                   (let ([tx (vector-ref tgt-info 0)]
                         [ty (vector-ref tgt-info 1)]
                         [cr (vector-ref tgt-info 2)])
                     (hash-set! cex-ht tag (vector start-f exp-f -9999 tx ty cr))
                     (assign-tag! reg tag 'harass-prong-b frame)
                     (set! active-ex-pts (cons (cons tx ty) active-ex-pts))
                     (set! min-ex-standoff (flmin min-ex-standoff cr)))
                   (begin
                     (hash-set! cex-ht tag (vector start-f -1 (+ frame CASTER-EXCURSION-PEEL-CD-FRAMES) 0.0 0.0 10.5))
                     (when (eq? cur-owner 'harass-prong-b)
                       (define ret-sid
                         (if (or (eq? csym 'raven)
                                 (and (eq? csym 'viper) has-safe-consume-bldg? (fl< cen 75.0))) ; sc2-constant: <75e Viper returns to Consume support
                             'detectors-support
                             (if use-hd-ex? 'home-defense 'main-army)))
                       (assign-tag! reg tag ret-sid frame))))]
              [(and main-in-standoff-for-excursion?
                    (> frame peel-until)
                    (memq cur-owner '(main-army home-defense detectors-support reinforce-staging harass-prong-b))
                    (fl>= cen req-en)
                    (fl>= ehp 0.60) ; pro-data: >=60% HP+shields floor for caster excursion entry
                    near-main?)
               (define tgt-info (pick-excursion-target-for-caster csym cen (fp-entry-x ee) (fp-entry-y ee)))
               (when tgt-info
                 (define tx (vector-ref tgt-info 0))
                 (define ty (vector-ref tgt-info 1))
                 (define cr (vector-ref tgt-info 2))
                 (hash-set! cex-ht tag (vector frame (+ frame CASTER-EXCURSION-MAX-FRAMES) -9999 tx ty cr))
                 (assign-tag! reg tag 'harass-prong-b frame)
                 (set! active-ex-pts (cons (cons tx ty) active-ex-pts))
                 (set! min-ex-standoff (flmin min-ex-standoff cr)))]
              [(eq? cur-owner 'harass-prong-b)
               (define ret-sid (if (eq? csym 'raven) 'detectors-support (if use-hd-ex? 'home-defense 'main-army)))
               (assign-tag! reg tag ret-sid frame)]))))
      (if (pair? active-ex-pts)
          (values #t (car active-ex-pts) min-ex-standoff disabled-cnt)
          (values #f #f 10.5 disabled-cnt))))

  ;; W53-P1-4: Partition tags/entries once and pre-extract real & active-combat enemy flvectors
  ;; before the per-squad evaluation loop to eliminate repeated O(N) hash scans and O(N*M) grid queries.
  (define final-tags-by-sid (make-hasheq))
  (for ([(t sid0) (in-hash (squad-registry-tag-owner reg))])
    (hash-set! final-tags-by-sid sid0 (cons t (hash-ref final-tags-by-sid sid0 '()))))
  (define final-ents-by-sid (make-hasheq))
  (for ([sid0 (in-list REGISTRY-SQUAD-IDS)])
    (define stags (sort (hash-ref final-tags-by-sid sid0 '()) <))
    (hash-set! final-tags-by-sid sid0 stags)
    (hash-set! final-ents-by-sid sid0
               (for/fold ([acc '()]) ([t (in-list stags)])
                 (define ee (hash-ref alive-map t #f))
                 (if ee (cons ee acc) acc))))

  (define-values (re-x-fv re-y-fv re-wkr-vec re-geyser-vec re-n re-any-geyser? ac-x-fv ac-y-fv ac-n)
    (let* ([eg0 (frame-perception-enemy-all-grid fp)]
           [ev0 (spatial-grid-entries eg0)]
           [en0 (spatial-grid-count eg0)])
      (define rxs '()) (define rys '()) (define rwks '()) (define rgys '())
      (define any-g? #f)
      (define axs '()) (define ays '())
      (for ([i (in-range en0)])
        (define ee (vector-ref ev0 i))
        (define sym (fp-entry-sym ee))
        (define ex (fp-entry-x ee))
        (define ey (fp-entry-y ee))
        (unless (hash-ref ENDGAME-NOISE-SYMS sym #f)
          (define is-g? (and (hash-ref GAS-GEYSER-BLDG-SYMS sym #f) #t))
          (define is-nwkr?
            (and (not (entry-is-real-enemy-bldg? ee))
                 (not (not (memq sym '(scv probe drone drone-burrowed))))))
          (when is-g? (set! any-g? #t))
          (set! rxs (cons ex rxs))
          (set! rys (cons ey rys))
          (set! rwks (cons is-nwkr? rwks))
          (set! rgys (cons is-g? rgys)))
        (when (and (not (fp-entry-bldg? ee))
                   (fp-entry-combat? ee)
                   (not (entry-is-hallucination? ee)))
          (set! axs (cons ex axs))
          (set! ays (cons ey ays))))
      (define rn (length rxs))
      (define rxfv (make-flvector rn 0.0))
      (define ryfv (make-flvector rn 0.0))
      (define rwv (make-vector rn #f))
      (define rgv (make-vector rn #f))
      (for ([i (in-range rn)] [x (in-list rxs)] [y (in-list rys)] [w (in-list rwks)] [g (in-list rgys)])
        (flvector-set! rxfv i x)
        (flvector-set! ryfv i y)
        (vector-set! rwv i w)
        (vector-set! rgv i g))
      (define an (length axs))
      (define axfv (make-flvector an 0.0))
      (define ayfv (make-flvector an 0.0))
      (for ([i (in-range an)] [x (in-list axs)] [y (in-list ays)])
        (flvector-set! axfv i x)
        (flvector-set! ayfv i y))
      (values rxfv ryfv rwv rgv rn any-g? axfv ayfv an)))

  (define (entries-have-active-combat-within? es rad)
    (if (or (null? es) (= ac-n 0))
        #f
        (let ()
          (define rad2 (fl* rad rad))
          (define-values (min-x max-x min-y max-y)
            (for/fold ([mnx 1e9] [mxx -1e9] [mny 1e9] [mxy -1e9]) ([ee (in-list es)])
              (define x (fp-entry-x ee)) (define y (fp-entry-y ee))
              (values (flmin mnx x) (flmax mxx x) (flmin mny y) (flmax mxy y))))
          (define bx0 (fl- min-x rad)) (define bx1 (fl+ max-x rad))
          (define by0 (fl- min-y rad)) (define by1 (fl+ max-y rad))
          (define cands-x '()) (define cands-y '())
          (for ([i (in-range ac-n)])
            (define ex (flvector-ref ac-x-fv i))
            (define ey (flvector-ref ac-y-fv i))
            (when (and (fl>= ex bx0) (fl<= ex bx1) (fl>= ey by0) (fl<= ey by1))
              (set! cands-x (cons ex cands-x))
              (set! cands-y (cons ey cands-y))))
          (define cn (length cands-x))
          (if (= cn 0)
              #f
              (let ([cxfv (make-flvector cn 0.0)]
                    [cyfv (make-flvector cn 0.0)])
                (for ([i (in-range cn)] [x (in-list cands-x)] [y (in-list cands-y)])
                  (flvector-set! cxfv i x)
                  (flvector-set! cyfv i y))
                (for/or ([ee (in-list es)])
                  (define ux (fp-entry-x ee))
                  (define uy (fp-entry-y ee))
                  (for/or ([i (in-range cn)])
                    (define dx (fl- ux (flvector-ref cxfv i)))
                    (and (fl<= (flabs dx) rad)
                         (let ([dy (fl- uy (flvector-ref cyfv i))])
                           (and (fl<= (flabs dy) rad)
                                (fl<= (fl+ (fl* dx dx) (fl* dy dy)) rad2)))))))))))

  ;; Hoist main-army / reinforce-staging invariants once outside the per-squad loop
  (define main-ents-now (hash-ref final-ents-by-sid 'main-army '()))
  (define-values (mx my msup _ms)
    (entries-centroid-and-supply main-ents-now (car stage-anchor) (cdr stage-anchor)))
  (define-values (mvx mvy mvsup)
    (compute-vanguard-locus-and-supply main-ents-now (car obj-xy) (cdr obj-xy) mx my))
  (define reinf-ents-now (hash-ref final-ents-by-sid 'reinforce-staging '()))
  (define-values (rcx-now rcy-now reinf-pending-sup _rsp-now)
    (entries-centroid-and-supply reinf-ents-now (car stage-anchor) (cdr stage-anchor)))
  (define main-engaged-now?
    (entries-have-active-combat-within? main-ents-now 22.0)) ; physics: 22.0t active enemy engagement horizon
  (define convoy-rear-stage-xy
    (let* ([sdx (fl- (car stage-anchor) mvx)]
           [sdy (fl- (cdr stage-anchor) mvy)]
           [sd (flsqrt (fl+ (fl* sdx sdx) (fl* sdy sdy)))]
           [cand-xy
            (if (fl<= sd CONVOY-REAR-STAGING-OFFSET-TILES)
                stage-anchor
                (cons (fl+ mvx (fl* CONVOY-REAR-STAGING-OFFSET-TILES (fl/ sdx sd)))
                      (fl+ mvy (fl* CONVOY-REAR-STAGING-OFFSET-TILES (fl/ sdy sd)))))])
      (if (fp-active-enemy-combat-within? fp (car cand-xy) (cdr cand-xy) 18.0) ; physics: 18.0t flank ambush fallback to safe stage-anchor
          (clamp-muster-outside-enemy-14t stage-anchor home-xy)
          (clamp-muster-outside-enemy-14t cand-xy stage-anchor))))

  ;; W62-P1-4A & W62-P1-4C: Compute >=8.5t Protoss Observer anti-cloak standoff & record CG 2 / CG 9 dispatches
  (define obs-cloak-standoff-xy
    (and (memq (frame-perception-race fp) '(Protoss protoss))
         confirmed-mobile-cloak?
         (let* ([near-aa-g
                 (for/fold ([best #f] [bd 24.0] #:result best) ; physics: 24.0t Ghost/Viking AA threat scan
                           ([ee (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp) mvx mvy 24.0))])
                   (if (memq (fp-entry-sym ee) '(ghost viking-fighter viking missile-turret cyclone stalker phoenix))
                       (let ([d0 (dist2d mvx mvy (fp-entry-x ee) (fp-entry-y ee))])
                         (if (fl< d0 bd) (values ee d0) (values best bd)))
                       (values best bd)))]
                [tx (if near-aa-g (fp-entry-x near-aa-g) (car obj-xy))]
                [ty (if near-aa-g (fp-entry-y near-aa-g) (cdr obj-xy))]
                [dx (fl- tx mvx)]
                [dy (fl- ty mvy)]
                [d (flmax 1.0 (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))])
           (cons (clamp-fl (fl- mvx (fl* OBSERVER-CLOAK-STANDOFF-TILES (fl/ dx d))) 10.0 190.0)
                 (clamp-fl (fl- mvy (fl* OBSERVER-CLOAK-STANDOFF-TILES (fl/ dy d))) 10.0 190.0)))))
  (define outer-obs-patrol-alist
    (for/list ([ot (in-list (sort (hash-keys outer-base-obs-map) <))])
      (cons ot (hash-ref outer-base-obs-map ot))))
  (define cur-cg2-tags
    (append (hash-ref final-tags-by-sid 'harass-prong-a '())
            (hash-ref final-tags-by-sid 'harass-prong-b '())))
  (define cur-cg9-tags (hash-ref final-tags-by-sid 'recon-scout '()))
  (define new-cg2-dispatch?
    (and (pair? cur-cg2-tags)
         (for/or ([t (in-list cur-cg2-tags)]) (not (hash-has-key? prev-cg2-set t)))))
  (define new-cg9-dispatch?
    (and (pair? cur-cg9-tags)
         (for/or ([t (in-list cur-cg9-tags)]) (not (hash-has-key? prev-cg9-set t)))))
  (define (local-forecast tags x y)
    (evaluate-perception-engagement fp tags x y
                                    #:recent-contacts (contacts-near x y)
                                    #:ally-upgrades ally-upgrades #:enemy-upgrades enemy-upgs
                                    #:chokes chokes #:owm owm #:enemy-race erace))
  ;; A favorable stationary exchange can depend on guns that cannot
  ;; accompany a rally. Evaluate only the units leaving this contact.
  (define (unsafe-crossing? tags x y)
    (define v (local-forecast tags x y))
    (and (fl< (sim-verdict-commit-net-delta v) 0.0)
         (fl< (sim-verdict-commit-net-delta v) (sim-verdict-retreat-net-delta v))))
  (define field-fights
    (and (not core-main-th-breached-10t?)
         (for/hasheq ([sid '(main-army reinforce-staging)])
           (define main
             (if (eq? sid 'reinforce-staging) (hash-ref final-ents-by-sid 'main-army '()) '()))
           (values sid (delay (field-exchanges fp (hash-ref final-ents-by-sid sid '()) local-forecast main
                                               #:reinforcements? (eq? sid 'reinforce-staging)))))))
  (define disp-vec (bump-squad-dispatch-telemetry! reg new-cg2-dispatch? new-cg9-dispatch?))
  (let ([tm0 (hash-ref (squad-registry-tether-map reg) 0 #f)])
    (when (hash? tm0)
      (hash-set! (squad-registry-tether-map reg) 0
                 (hash-set* tm0
                            'cg2-runby-dispatches (vector-ref disp-vec 0)
                            'cg9-recon-dispatches (vector-ref disp-vec 1)
                            'observer-cloak-standoff-tiles (and obs-cloak-standoff-xy OBSERVER-CLOAK-STANDOFF-TILES)
                            'observer-standoff-xy obs-cloak-standoff-xy
                            'outer-base-observer-patrols outer-obs-patrol-alist
                            'proportional-home-peel? proportional-home-peel-active?
                            'home-breach-cluster-count (length breach-clusters)
                            'reinforcement-link #f
                            'field-fights field-fights
                            'local-kill? local-kill?
                            'unsafe-crossing? unsafe-crossing?
                            'breached-mineral-lines
                            (for/list ([cl (in-list breach-clusters)]
                                       #:when (and (home-breach-cluster-base-xy cl)
                                                   (home-breach-cluster-in-mineral-line? cl)))
                              (home-breach-cluster-base-xy cl))
                            'home-peel-hyst-locked? home-peel-hyst-locked?))))

  (define views-rev '())
  (for ([sid (in-list REGISTRY-SQUAD-IDS)])
    (define sq (hash-ref (squad-registry-squads reg) sid))
    (define tags (hash-ref final-tags-by-sid sid '()))
    (define ents (hash-ref final-ents-by-sid sid '()))
    (cond
      [(null? ents)
       (set-squad-record-state! sq 'regroup)
       (set-squad-record-verdict! sq #f)]
      [(eq? sid 'recon-scout)
       (define-values (cx cy _sup _sp) (entries-centroid-and-supply ents (car stage-anchor) (cdr stage-anchor)))
       (define rx (car recon-target-xy))
       (define ry (cdr recon-target-xy))
       (set-squad-record-state! sq 'stage)
       (set-squad-record-anchor-x! sq rx)
       (set-squad-record-anchor-y! sq ry)
       (set-squad-record-objective-x! sq rx)
       (set-squad-record-objective-y! sq ry)
       (set! views-rev (cons (squad-view sid 'stage tags #f cx cy 0.0 #f) views-rev))]
      [(eq? sid 'detectors-support)
       (define-values (cx cy sup _sp) (entries-centroid-and-supply ents (car stage-anchor) (cdr stage-anchor)))
       (set-squad-record-state! sq 'stage)
       (set-squad-record-anchor-x! sq cx)
       (set-squad-record-anchor-y! sq cy)
       (when obs-cloak-standoff-xy
         (set-squad-record-objective-x! sq (car obs-cloak-standoff-xy))
         (set-squad-record-objective-y! sq (cdr obs-cloak-standoff-xy)))
       (set! views-rev (cons (squad-view sid 'stage tags 'main-army cx cy sup #f) views-rev))]
      [else
       (define-values (cx cy sup sp80) (entries-centroid-and-supply ents (car stage-anchor) (cdr stage-anchor)))
       (define cohere-r
         (clamp-fl (fl+ COHERE-BASE-RADIUS (fl* COHERE-PER-UNIT-SLOPE (exact->inexact (length ents))))
                   COHERE-MIN-RADIUS COHERE-MAX-RADIUS))
       (define main-cur-order
         (squad-record-state (hash-ref (squad-registry-squads reg) 'main-army)))
       (define main-active-front?
         (or (memq main-cur-order '(commit retreat)) main-engaged-now?))
       (define convoy-staged-at-rear-pocket?
         (and (fl<= sp80 cohere-r)
              (fl<= (dist2d cx cy (car convoy-rear-stage-xy) (cdr convoy-rear-stage-xy)) CONVOY-POCKET-RADIUS)))
       (define main-inner-home-def?
         (and (pair? base-pts) (fl<= (min-dist-to-own-bases mx my) 20.0))) ; physics: <=20.0t inner home defense perimeter
       (define convoy-corridor-blocked?
         (corridor-interdicted-3pt? cx cy mvx mvy))
       (define releasable-sup
         (if (eq? sid 'reinforce-staging)
             (for/fold ([rs 0.0]) ([ee (in-list ents)])
               (if (unit-staging-hold? ee) rs (fl+ rs (flmax 0.5 (fp-entry-sup ee))))) ; physics: >=0.5 supply quantum
             sup))
       (define sq-wave-min-sup
         (cond
           [(not (eq? sid 'reinforce-staging)) CONVOY-MIN-SUPPLY]
           [(eq? posture 'cheese-commit) cheese-wave-floor]
           [else (long-dist-wave-batch-floor cx cy mx my releasable-sup)]))
       (define main-cohort-retreat-now?
         (or main-cohort-retreat-latched?
             (and (not skirmish-mode?)
                  (not core-breach-blocks-retreat-latch?)
                  (let ([cr (hash-ref v-sweep-ht '(cohort-retreat-latch . main-army) #f)])
                    (and (vector? cr) (>= (vector-length cr) 3) (<= frame (vector-ref cr 2)))))))
       (define convoy-ready?
         (and (pair? main-ents-now)
              (not (or outer-siege-regroup? home-camp-counter-wave-hold? home-def-trickle-muster-hold?
                       outer-base-wave-muster-hold? hd-cohort-retreat-latched? main-cohort-retreat-now?))
              (not (eq? main-cur-order 'retreat))
              (fl>= releasable-sup (flmax sq-wave-min-sup (fl* CONVOY-MAIN-FRAC mvsup)))
              (or main-inner-home-def?
                  (fl>= (fl+ mvsup releasable-sup) (fl* 0.72 believed-enemy-front-sup))) ; governor-param: >=0.72x front supply parity
              (not convoy-corridor-blocked?)))
       (define pocket-x (car convoy-rear-stage-xy))
       (define pocket-y (cdr convoy-rear-stage-xy))
       (define clear-pocket-route?
         (and (eq? sid 'reinforce-staging)
              (eq? main-cur-order 'commit)
              (pair? main-ents-now)
              (not (or home-breach? skirmish-mode? main-inner-home-def?))
              (fl>= releasable-sup (flmax sq-wave-min-sup CONVOY-MIN-SUPPLY))
              (not (fp-active-enemy-combat-within? fp cx cy CONVOY-INTERDICT-RADIUS))
              (not (corridor-interdicted-3pt? cx cy pocket-x pocket-y))
              (not (fp-active-enemy-combat-within? fp pocket-x pocket-y CONVOY-INTERDICT-RADIUS))))
       ;; A column can stretch past its launch radius while rounding a
       ;; corner. Keep it moving to the pocket while most orders agree and
       ;; the spread stays within merge distance. Arrival still needs cohesion.
       (define convoy-formed?
         (or (fl<= sp80 cohere-r)
             (and clear-pocket-route?
                  (eq? (squad-record-state sq) 'stage)
                  (fl<= sp80 CONVOY-ACTIVE-COMMIT-MERGE-DIST)
                  (convoy-following-pocket? ents pocket-x pocket-y))))
       ;; A fight at the vanguard can block the last leg without making
       ;; the rear staging point unsafe.
       (define clear-rear-approach?
         (and convoy-formed? clear-pocket-route?
              (fl>= (dist2d mvx mvy pocket-x pocket-y) CONVOY-ACTIVE-COMMIT-MERGE-DIST)
              (not (point-in-own-territory? pocket-x pocket-y base-pts))))
       (define can-stage? (or clear-rear-approach? (not convoy-corridor-blocked?)))
       ;; A wave produced ahead of the advancing army would cross it
       ;; twice on the way to the rear pocket. Meet on the near side
       ;; while both groups and the approach are clear.
       (define forward-approach?
         (and (eq? sid 'reinforce-staging)
              (eq? main-cur-order 'commit) (pair? main-ents-now)
              (not (or home-breach? skirmish-mode? main-inner-home-def?
                       main-engaged-now? main-cohort-retreat-now? convoy-corridor-blocked?))
              (fl>= releasable-sup sq-wave-min-sup)
              (fl<= sp80 cohere-r)
              (fl< (dist2d cx cy (car obj-xy) (cdr obj-xy))
                   (dist2d mvx mvy (car obj-xy) (cdr obj-xy)))
              (not (fp-active-enemy-combat-within? fp cx cy CONVOY-INTERDICT-RADIUS))))
       (define (near-side x y)
         (define d (flmax OFFBASE-REINF-MERGE-RADIUS (dist2d x y mvx mvy)))
         (define scale (fl/ OFFBASE-REINF-MERGE-RADIUS d))
         (define lx (fl+ mvx (fl* scale (fl- x mvx))))
         (define ly (fl+ mvy (fl* scale (fl- y mvy))))
         (and (not (corridor-interdicted-3pt? x y lx ly))
              (not (fp-active-enemy-combat-within? fp lx ly CONVOY-INTERDICT-RADIUS))
              (cons lx ly)))
       (define convoy-link-xy
         (and (or forward-approach?
                  (and clear-rear-approach? convoy-staged-at-rear-pocket?
                       (eq? (squad-record-state sq) 'stage)
                       (fl<= (dist2d cx cy mvx mvy)
                             (fl+ CONVOY-REAR-STAGING-OFFSET-TILES 3.0)))) ; physics: one minimap cell around the staging point
              (near-side cx cy)))
       (define is-caster-excursion-squad?
         (and (eq? sid 'harass-prong-b)
              caster-excursion-squad-active?
              (pair? caster-excursion-obj-xy)))
       ;; The opening raiders may be the entire army. Let them use the same
       ;; defender checks and worker targeting as a detached raid while they
       ;; are together at a populated enemy base. Keep normal squad ownership.
       (define prior-raid
         (and (memq sid prior-raids) (eq? (squad-record-state sq) 'commit) sq))
       ;; A small cloaked group can bypass the defenders to reach miners.
       ;; Require the whole group to be hidden. Check both the approach and
       ;; the intended mineral line for detection before committing.
       (define (hidden-templars?)
         (for/and ([ee (in-list ents)])
           (define u (fp-entry-unit ee))
           (and (eq? (fp-entry-sym ee) 'dark-templar)
                (memv (hash-ref u 'cloak #f) '(1 4)) ; sc2-constant: Cloaked or CloakedAllied
                (not (eqv? (hash-ref u 'order-ability-id #f) 2700)) ; physics: Shadow Stride in flight
                (not (hash-ref u 'detected? #f)))))
       (define raid-base
         (and (eq? sid 'main-army)
              (not home-breach?)
              (fl<= sup MIDGAME-RUNBY-MAX-COHORT-SUP)
              (fl<= sp80 cohere-r)
              (or (null? base-pts) (fl> (min-dist-to-own-bases cx cy) 38.0)) ; physics: home defense perimeter
              (let ()
                (define mobile? (mobile-opening-raiders? ents))
                ;; After clearing ground defenders, a Liberator group still
                ;; needs to close on the mineral line to deploy again. Keep
                ;; the same objective across both modes and check air towers.
                (define liberators?
                  (and (pair? ents)
                       (for/and ([e (in-list ents)])
                         (memq (fp-entry-sym e) '(liberator liberator-ag)))))
                (define detectors
                  (and (not mobile?) (hidden-templars?)
                       (for/hasheqv ([d (in-list (frame-perception-enemy-detectors fp))])
                         (values (hash-ref d 'id 0) #t))))
                (define (clear? x y)
                  (or mobile? liberators?
                      (and detectors
                           (not (fp-grid-ormap-within
                                 (frame-perception-enemy-all-grid fp) x y HARASS-RETREAT-ENTER-DIST
                                 (lambda (e _) (hash-ref detectors (fp-entry-tag e) #f)))))))
                (and (clear? cx cy)
                     (for/or ([th (in-list (frame-perception-enemy-ths fp))])
                       (and (clear? (rec-x th) (rec-y th))
                            (opening-raid-site fp owm th ents cx cy home-xy prior-raid mobile?)))))))
       (define is-harass-prong?
         (or (pair? raid-base)
             (and (not is-caster-excursion-squad?)
                  (not (not (memq sid '(harass-prong-a harass-prong-b)))))))
       (define-values (squad-aa-sup squad-flying-aa-sup)
         (for/fold ([as 0.0] [fas 0.0]) ([ee (in-list ents)])
           (if (ally-entry-has-aa-dps? ee)
               (let ([us (flmax 0.5 (fp-entry-sup ee))])
                 (values (fl+ as us) (if (fp-entry-air? ee) (fl+ fas us) fas)))
               (values as fas))))
       (define squad-is-ground? (fl< squad-flying-aa-sup 2.0)) ; physics: <2.0 flying AA supply cannot pursue air over void terrain
       (define gnd-pad-pts (hash-ref v-sweep-ht 'gnd-pad-pts base-pts))
       (define squad-has-aa?
         (and (fl> squad-aa-sup 0.0)
              (or (not squad-is-ground?)
                  (and (eq? sid 'home-defense) (fl>= squad-aa-sup 2.0)) ; physics: >=2.0 AA supply (1 Stalker/Queen/Hydra, 2 Marines) defends home bases vs air raiders (Oracle/Banshee)
                  (fl>= squad-aa-sup 4.0)))) ; pro-data: >=4.0 AA supply required for off-base ground squad air chase
       (define squad-home-enemies
         (filter (lambda (he)
                   (or (not (enemy-rec-flying? he))
                       (and squad-has-aa?
                            (or (not squad-is-ground?)
                                (terrain-ground-playable? fp
                                                          gnd-pad-pts
                                                          (rec-x he (car stage-anchor))
                                                          (rec-y he (cdr stage-anchor))
                                                          (if (fp-entry? he) (fp-entry-unit he) he))))))
                 home-enemies))
       (define squad-home-raider-26?
         (and (pair? squad-home-enemies)
              (for/or ([he (in-list squad-home-enemies)])
                (define s (rec-sym he))
                (and (not (hash-ref ENDGAME-NOISE-SYMS s #f))
                     (not (memq s '(scv probe drone drone-burrowed)))
                     (fl<= (min-dist-to-own-bases (rec-x he SC2-DEFAULT-HOME-BASE-X)
                                                  (rec-y he SC2-DEFAULT-HOME-BASE-Y))
                           26.0))))) ; physics: 26.0t weapon-reachable base raider perimeter
       (define squad-in-own-terr?
         (or (eq? sid 'home-defense)
             (and (not skirmish-mode?) (point-in-own-territory? cx cy base-pts))))
       (define own-terr? squad-in-own-terr?)
       (define queen-spore-home-pt
         (and (eq? sid 'home-defense)
              (for/or ([ee0 (in-list ents)]) (eq? (fp-entry-sym ee0) 'queen))
              (reg-queen-spore-home-pt fp own-bldg-pts-reg home-xy cx cy)))
       ;; A partial wave from forward Barracks can cover a Bunker while
       ;; it finishes. Stage on its near side and leave loading to micro.
       (define bunker-stage
         (and (eq? sid 'reinforce-staging)
              (eq? posture 'cheese-commit)
              has-proxy-rax?
              (not (or home-breach? skirmish-mode? main-cohort-retreat-now?))
              (fl< releasable-sup sq-wave-min-sup)
              (for/and ([e (in-list ents)])
                (and (eq? (fp-entry-sym e) 'marine)
                     (fl> (min-dist-to-own-bases (fp-entry-x e) (fp-entry-y e)) 30.0))) ; physics: outside base defense perimeter
              (let ([b (fp-grid-nearest
                        (frame-perception-ally-all-grid fp) cx cy 32.0 ; physics: about 10s of Marine travel
                        #:pred (lambda (e)
                                 (and (eq? (fp-entry-sym e) 'bunker)
                                      (fl> (min-dist-to-own-bases (fp-entry-x e) (fp-entry-y e)) 30.0) ; physics: forward perimeter
                                      (fl<= (fl+ (entry-transport-cargo-space e) sup) 4.0))))]) ; physics: four Marine seats
                (and b
                     (let* ([bx (fp-entry-x b)] [by (fp-entry-y b)]
                            [dx (fl- (car home-xy) bx)] [dy (fl- (cdr home-xy) by)]
                            [scale (fl/ 3.0 (flmax 3.0 (dist2d bx by (car home-xy) (cdr home-xy))))] ; physics: clear Bunker footprint
                            [sx (fl+ bx (fl* scale dx))]
                            [sy (fl+ by (fl* scale dy))])
                       ;; The normal convoy scan reaches past the Bunker into
                       ;; the enemy base. Check the actual approach and landing.
                       (define radius 8.0) ; physics: Marine range plus 3 tiles of approach space
                       (and (not (corridor-interdicted-3pt? cx cy sx sy radius))
                            (not (fp-active-enemy-combat-within? fp sx sy radius))
                            (cons sx sy)))))))
       ;; A partial wave born at a proxy should not cross the map twice
       ;; just because the next forward structure has not started. Use a
       ;; tile occupied by the squad, clear of the producer's footprint.
       (define proxy-stage
         (or bunker-stage
             (and opening-rally (eq? sid 'reinforce-staging)
                  (not (or corridor-blocked? main-cohort-retreat-now?))
                  (fl>= releasable-sup CONVOY-MIN-SUPPLY)
                  (fl<= sp80 reinf-cohere-r)
                  opening-rally)
             (and (eq? sid 'reinforce-staging)
                  (eq? posture 'cheese-commit)
                  (not (or home-breach? skirmish-mode? main-cohort-retreat-now?
                           (memq main-cur-order '(retreat regroup))))
                  (fl< releasable-sup sq-wave-min-sup)
                  (pair? base-pts)
                  (pair? ents)
                  (for/and ([e (in-list ents)])
                    (and (not (fp-entry-air? e))
                         (not (unit-staging-hold? e))
                         (fl<= (dist2d cx cy (fp-entry-x e) (fp-entry-y e)) cohere-r)
                         (fl> (min-dist-to-own-bases (fp-entry-x e) (fp-entry-y e)) 38.0) ; physics: outside home defense
                         (not (fp-active-enemy-combat-within? fp (fp-entry-x e) (fp-entry-y e)
                                                              OFFBASE-MUSTER-ENEMY-CLEAR-DIST))))
                  (fp-grid-nearest
                   (frame-perception-ally-all-grid fp) cx cy 18.0 ; physics: same local producer radius as proxy recall
                   #:pred (lambda (e)
                            (define b (fp-entry-unit e))
                            (and (memq (fp-entry-sym e) '(barracks factory gateway warp-gate robotics-facility))
                                 (not (fp-entry-air? e))
                                 ;; Frame perception normalizes lifted production to its ground type.
                                 (not (memq (hash-ref b 'type (hash-ref b 'unit-type #f))
                                            '(barracks-flying factory-flying)))
                                 (fl> (min-dist-to-own-bases (fp-entry-x e) (fp-entry-y e)) 38.0)
                                 (fl>= (to-fl (hash-ref b 'build-progress 1.0) 1.0) 0.999)))) ; physics: completed producer
                  (let ([e (argmin (lambda (u) (dist2d cx cy (fp-entry-x u) (fp-entry-y u))) ents)])
                    (cons (fp-entry-x e) (fp-entry-y e))))))
       (define covered-natural
         (and (eq? sid 'home-defense) has-distinct-nat? main-unbreached-22?
              (not skirmish-mode?) (not last-stand-breach?) (not hd-has-leased-workers?)
              (battery-rally fp nat-spine-xy ents)))
       (define covered-rear
         (and covered-natural safe-main-nat-unbreached?
              (not (fp-active-enemy-combat-within? fp (car covered-natural) (cdr covered-natural) 18.0)) ; physics: rear muster clearance
              covered-natural))
       (define rear-muster-anchor (or covered-rear shared-rear-muster-anchor))
       (define assigned-intercept? #f)
       (define defended-line #f)
       (define secondary-raiders #hasheqv())
       (define oracle-site
         (and (eq? sid 'harass-prong-a) (not air-hunter-prong-target-xy)
              (pair? ents)
              (for/and ([e (in-list ents)]) (eq? (fp-entry-sym e) 'oracle))
              (oracle-raid-destination fp owm global-eths home-xy cx cy v-sweep-ht frame)))
       (define squad-obj
         (cond
           [raid-base raid-base]
           [is-caster-excursion-squad?
            caster-excursion-obj-xy]
           [(and (eq? sid 'home-defense) queen-spore-home-pt)
            queen-spore-home-pt]
           [(eq? sid 'home-defense)
            (cond
              [(and (not bounded-local-raid?)
                    (or home-def-trickle-muster-hold? outer-base-wave-muster-hold?))
               rear-muster-anchor]
              [(and (pair? squad-home-enemies) (not outer-siege-regroup?))
               ;; The registry already ranks breaches by exposed workers,
               ;; threat and drop cargo. Filter that ranking by reachability.
               (define reachable (list->seteq squad-home-enemies))
               (define best-cl
                 (for/first ([cl (in-list breach-clusters)]
                             #:when (for/or ([he (in-list (home-breach-cluster-enemies cl))])
                                      (set-member? reachable he)))
                   cl))
               (cond
                 [best-cl
                  (set! assigned-intercept? #t)
                  (when (home-breach-cluster-in-mineral-line? best-cl)
                    (set! defended-line (home-breach-cluster-base-xy best-cl)))
                  ;; Carry this frame's assignment through both command paths.
                  ;; Perimeter skirmishes can also pull a guard away from miners.
                  ;; Micro can still engage a secondary contact in weapon reach.
                  (when (and defended-line (pair? (cdr breach-clusters)))
                    (set! secondary-raiders
                          (for*/hasheqv ([cl (in-list breach-clusters)]
                                         #:unless (eq? cl best-cl)
                                         [he (in-list (home-breach-cluster-enemies cl))]
                                         [tag (in-value (if (fp-entry? he) (fp-entry-tag he)
                                                            (hash-ref he 'id 0)))]
                                         #:when (exact-positive-integer? tag))
                            ;; A guard can close a short gap to protect miners.
                            ;; Keep the tag after evacuation for intercept filtering.
                            (values tag (if (positive? (home-breach-cluster-exposed-workers cl))
                                            'workers-exposed 'perimeter))))
                    (hash-update! (squad-registry-tether-map reg) 0
                                  (lambda (meta) (hash-set meta 'secondary-raiders secondary-raiders))))
                  (cons (home-breach-cluster-cx best-cl)
                        (home-breach-cluster-cy best-cl))]
                 [else
                  (let ([breach-he
                         (or (for/or ([he (in-list squad-home-enemies)])
                               (define hx0 (rec-x he (car stage-anchor)))
                               (define hy0 (rec-y he (cdr stage-anchor)))
                               (and (fl<= (min-dist-to-own-bases hx0 hy0) 9.0) ; physics: <=9.0t mineral-line/TH breach target
                                    he))
                             (car squad-home-enemies))])
                    (cons (rec-x breach-he (car stage-anchor))
                          (rec-y breach-he (cdr stage-anchor))))])]
              [else stage-anchor])]
           [(eq? sid 'reinforce-staging)
            (define main-offbase-under-fire?
              (and (pair? main-ents-now)
                   (not home-breach?)
                   (not skirmish-mode?)
                   (not (eq? posture 'cheese-commit))
                   (not zero-army-endgame-cleanup?)
                   (not winning-endgame-sweep-active?)
                   (not (point-in-own-territory? mvx mvy base-pts))
                   (fp-active-enemy-combat-within? fp mvx mvy OFFBASE-MUSTER-ENEMY-CLEAR-DIST)))
            (cond
              [(or home-def-trickle-muster-hold? outer-base-wave-muster-hold?
                   hd-early-wipe-latched? hd-def-outnumbered-latched?
                   hd-cohort-retreat-latched? main-cohort-retreat-now?)
               rear-muster-anchor]
              [(or post-retreat-rally-hold? offensive-rally-muster-hold?) stage-anchor]
              [proxy-stage proxy-stage]
              [main-offbase-under-fire?
               (if (and (not (or outer-siege-regroup? home-camp-counter-wave-hold?))
                        (not (memq main-cur-order '(retreat regroup)))
                        can-stage?
                        convoy-formed?
                        (fl>= releasable-sup sq-wave-min-sup))
                   (or convoy-link-xy convoy-rear-stage-xy)
                   stage-anchor)]
              [(and convoy-ready?
                    (not main-active-front?))
               (if (and (not home-breach?) (not skirmish-mode?) (not (eq? posture 'cheese-commit)))
                   (clamp-muster-outside-enemy-14t (cons mvx mvy) convoy-rear-stage-xy)
                   (cons mvx mvy))]
              [(and (pair? main-ents-now)
                    (not (or outer-siege-regroup? home-camp-counter-wave-hold?))
                    (not (memq main-cur-order '(retreat regroup)))
                    can-stage?
                    convoy-formed?
                    (fl>= releasable-sup sq-wave-min-sup))
               (or convoy-link-xy convoy-rear-stage-xy)]
              [else stage-anchor])]
           [(and (eq? sid 'harass-prong-a) air-hunter-prong-target-xy)
            air-hunter-prong-target-xy]
           [oracle-site oracle-site]
           [(and (eq? sid 'harass-prong-b)
                 (if air-hunter-prong-target-xy (or outer-exp-1 outer-exp-2) outer-exp-2))
            (define hb-raw (if air-hunter-prong-target-xy (or outer-exp-1 outer-exp-2) outer-exp-2))
            (if (fl<= (dist2d cx cy (car hb-raw) (cdr hb-raw)) 26.0) ; physics: <=26.0t terminal approach slides behind mineral line
                (or (compute-behind-mineral-line-harass-xy fp hb-raw home-xy (cons global-enemy-main-x global-enemy-main-y))
                    hb-raw)
                hb-raw)]
           [(and (eq? sid 'harass-prong-a)
                 (or snowball-harass-opposite-xy midgame-runby-target-xy outer-exp-1))
            (define ha-raw (or snowball-harass-opposite-xy midgame-runby-target-xy outer-exp-1))
            (if (fl<= (dist2d cx cy (car ha-raw) (cdr ha-raw)) 26.0) ; physics: <=26.0t terminal approach slides behind mineral line
                (or harass-behind-mineral-xy ha-raw)
                ha-raw)]
           [(and is-harass-prong? (or midgame-runby-target-xy outer-exp-1))
            (define h-raw (or midgame-runby-target-xy outer-exp-1))
            (if (fl<= (dist2d cx cy (car h-raw) (cdr h-raw)) 26.0) ; physics: <=26.0t terminal approach slides behind mineral line
                (or (compute-behind-mineral-line-harass-xy fp h-raw home-xy (cons global-enemy-main-x global-enemy-main-y))
                    h-raw)
                h-raw)]
           [(and is-harass-prong?
                 (owm-tactical-context-urgent-scout-xy owm-ctx))
            (owm-tactical-context-urgent-scout-xy owm-ctx)]
           [(and (eq? sid 'main-army) outer-siege-regroup?)
            stage-anchor]
           [(and (eq? sid 'main-army)
                 (not decisive-closeout-small-home-poke?)
                 (not proportional-home-peel-active?) ; W69-P0-1: never hijack mid-map main-army on bounded drops/runbys
                 squad-in-own-terr?
                 squad-home-raider-26?
                 (pair? squad-home-enemies))
            (if primary-breach-cluster
                (cons (home-breach-cluster-cx primary-breach-cluster)
                      (home-breach-cluster-cy primary-breach-cluster))
                (cons (rec-x (car squad-home-enemies) (car stage-anchor))
                      (rec-y (car squad-home-enemies) (cdr stage-anchor))))]
           [(and (eq? sid 'main-army) pure-flyer-main-air-target-xy)
            pure-flyer-main-air-target-xy]
           [(and (eq? sid 'main-army)
                 pro-snowball-finisher-base?
                 (not winning-endgame-sweep-active?)
                 (not zero-army-endgame-cleanup?)
                 snowball-main-target-xy)
            snowball-main-target-xy]
           [else obj-xy]))

       ;; Compute exact mineral+gas squad combat value and anti-air share early for harass defender parity
       (define-values (raw-squad-val raw-squad-aa-val)
         (for/fold ([vsum 0.0] [aasum 0.0]) ([ee (in-list ents)])
           (define v0 (sim-unit-profile-value (lookup-sim-unit-profile (fp-entry-sym ee))))
           (values (fl+ vsum v0)
                   (if (ally-entry-has-aa-dps? ee) (fl+ aasum v0) aasum))))
       (define squad-est-val
         (flmax (fl* sup 62.5) raw-squad-val)) ; physics: 62.5 fallback floor per supply
       (define ally-aa-share-fl
         (clamp-fl (fl/ raw-squad-aa-val (flmax 1.0 raw-squad-val)) 0.0 1.0))

       (define bldg-hunt-mode?
         (and (not is-harass-prong?)
              (not (enemy-grid-has-real-combat-or-buildings? fp))
              (fl>= (flmax sup total-combat-sup) 24.0))) ; pro-data: >=24 total army supply endgame building hunt ignores lone workers
       (define skip-worker-distraction?
         (or bldg-hunt-mode?
             (and squad-home-raider-26?
                  (memq sid '(home-defense main-army)))))
       (define ignored-scout (and (eq? sid 'main-army) home-scout))
       (define nearest-contact
         (nearest-real-enemy-entry fp cx cy SIM-ENGAGE-HORIZON-TILES
                                   #:home-scout ignored-scout
                                   #:building-hunt-only? skip-worker-distraction?
                                   #:ally-has-aa? squad-has-aa?
                                   #:visited-ht v-sweep-ht
                                   #:frame frame
                                   #:ground-squad? squad-is-ground?
                                   #:squad-aa-sup squad-aa-sup
                                   #:gnd-pad-pts gnd-pad-pts))
       ;; Reinforcements can still be fighting far from a raided base.
       ;; Their centroid must not send the local guard back to that fight.
       (define raw-near-e
         (and nearest-contact
              ;; Returning defenders can pass a remembered enemy structure.
              ;; Only live local contacts can interrupt their intercept.
              (not (and assigned-intercept? (entry-is-fog-snapshot? nearest-contact)))
              (not (hash-ref secondary-raiders (fp-entry-tag nearest-contact) #f))
              (or (not defended-line)
                  (fl<= (dist2d (fp-entry-x nearest-contact) (fp-entry-y nearest-contact)
                                (car defended-line) (cdr defended-line))
                        26.0)) ; physics: use the same raider perimeter as the base intercept
              nearest-contact))
       (define (handled-distant-home-poke-enemy? te)
         (and (eq? sid 'main-army)
              (or proportional-home-peel-active? decisive-closeout-small-home-poke?)
              (pair? base-pts)
              (fl<= (min-dist-to-own-bases (fp-entry-x te) (fp-entry-y te)) 26.0) ; physics: <=26.0t own-base poke zone already owned by 'home-defense
              (fl> (dist2d cx cy (fp-entry-x te) (fp-entry-y te)) 18.0))) ; physics: >18.0t outside main-army immediate weapon engagement zone
       (define near-e
         (if (and raw-near-e (handled-distant-home-poke-enemy? raw-near-e))
             (for/fold ([best #f] [bd SIM-ENGAGE-HORIZON-TILES] #:result best)
                       ([te (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp) cx cy SIM-ENGAGE-HORIZON-TILES))])
               (define tsym (fp-entry-sym te))
               (define td (dist2d cx cy (fp-entry-x te) (fp-entry-y te)))
               (if (and (fl< td bd)
                        (not (skip-objective? te ignored-scout))
                        (not (entry-unloaded-weaponless-transport-or-detector? te))
                        (not (and skip-worker-distraction? (memq tsym '(scv probe drone drone-burrowed))))
                        (not (handled-distant-home-poke-enemy? te))
                        (or (not (or (fp-entry-air? te) (entry-is-flying-enemy-bldg? te)))
                            (and squad-has-aa?
                                 (or (not squad-is-ground?)
                                     (terrain-ground-playable? fp gnd-pad-pts (fp-entry-x te) (fp-entry-y te) (fp-entry-unit te))))))
                   (values te td)
                   (values best bd)))
             raw-near-e))
       ;; Anti-air towers cannot shoot a ground runby. Keep their value for
       ;; aircraft, mixed squads and units whose safety depends on detection.
       (define raid-has-air? (and is-harass-prong? (ormap fp-entry-air? ents)))
       (define ground-raid?
         (and is-harass-prong? (not raid-has-air?)
              (not (for/or ([e (in-list ents)])
                     (or (eq? (fp-entry-sym e) 'colossus)
                         (raid-detector-sensitive? (fp-entry-sym e) (fp-entry-unit e)))))))
       ;; For harass prongs, detect visible enemy mineral-line workers and local combat defender value
       (define-values (harass-vis-worker-xy harass-pre-def-val)
         (if (not is-harass-prong?)
             (values #f 0.0)
             (let* ([eg-hw (frame-perception-enemy-all-grid fp)]
                    [seen-hw (make-hasheqv)]
                    [near-ents
                     (append (fp-grid-query-radius eg-hw cx cy 22.0) ; physics: 22.0t local raider scan radius
                             (if (fl<= (dist2d cx cy (car squad-obj) (cdr squad-obj)) 20.0)
                                 (fp-grid-query-radius eg-hw (car squad-obj) (cdr squad-obj) 12.0) ; physics: 12.0t mineral-line scan
                                 '()))])
               (define-values (wsx wsy wcnt dval)
                 (for/fold ([sx 0.0] [sy 0.0] [wn 0] [dv 0.0]) ([te (in-list near-ents)])
                   (define ttag (fp-entry-tag te))
                   (if (and (> ttag 0) (hash-has-key? seen-hw ttag))
                       (values sx sy wn dv)
                       (let ([tsym (fp-entry-sym te)])
                         (when (> ttag 0) (hash-set! seen-hw ttag #t))
                         (cond
                           [(memq tsym '(scv probe drone drone-burrowed))
                            (values (fl+ sx (fp-entry-x te)) (fl+ sy (fp-entry-y te)) (+ wn 1) dv)]
                           [(or (hash-ref ENDGAME-NOISE-SYMS tsym #f)
                                (entry-is-hallucination? te)
                                (entry-unloaded-weaponless-transport-or-detector? te)
                                (and ground-raid? (raid-aa-tower? tsym)))
                            (values sx sy wn dv)]
                           [(or (and (not (fp-entry-bldg? te)) (fp-entry-combat? te))
                                (memq tsym '(bunker planetary-fortress photon-cannon spine-crawler
                                             spore-crawler missile-turret auto-turret)))
                            (define d-min
                              (for/fold ([md (dist2d cx cy (fp-entry-x te) (fp-entry-y te))]) ([he (in-list ents)])
                                (flmin md (dist2d (fp-entry-x he) (fp-entry-y he) (fp-entry-x te) (fp-entry-y te)))))
                            (if (fl<= d-min HARASS-RETREAT-ENTER-DIST)
                                (values sx sy wn (fl+ dv (sim-unit-profile-value (lookup-sim-unit-profile tsym))))
                                (values sx sy wn dv))]
                           [else (values sx sy wn dv)])))))
               (values (and (> wcnt 0)
                            (cons (fl/ wsx (exact->inexact wcnt))
                                  (fl/ wsy (exact->inexact wcnt))))
                       dval))))
       ;; A compact opening raid can cross a lightly guarded mineral line
       ;; at local value parity. Discount wounded raiders by remaining HP
       ;; and shields. Detached prongs keep their normal safety margin.
       (define worker-focus-limit
         (if raid-base
             (let ([healthy-value
                    (for/fold ([total 0.0]) ([e (in-list ents)])
                      (define val (sim-unit-profile-value (lookup-sim-unit-profile (fp-entry-sym e))))
                      (fl+ total (fl* val (unit-ehp-fraction (fp-entry-unit e)))))])
               (fl* (fl/ healthy-value (flmax 1.0 squad-est-val))
                    (if (opening-raid-in-range? fp ents raid-base prior-raid)
                        HARASS-RAIDER-RETREAT-DEFENDER-MIN
                        1.0)))
             HARASS-WORKER-FOCUS-DEFENDER-MAX))
       ;; Match the approach and final targeting decisions at exact parity.
       ;; Wounded groups and detached prongs retain their strict limits.
       (define (within-worker-focus-limit? ratio)
         (or (fl< ratio worker-focus-limit)
             (and raid-base (fl= worker-focus-limit 1.0) (fl= ratio 1.0))))
       (define harass-pre-worker-focus?
         (and is-harass-prong?
              (within-worker-focus-limit? (fl/ harass-pre-def-val (flmax 1.0 squad-est-val)))))
       (define raw-best-clus
         (and (not assigned-intercept?)
              (not is-harass-prong?)
              (not (eq? sid 'reinforce-staging))
              (not near-e)
              (not bldg-hunt-mode?)
              (enemy-grid-has-real-targets? fp)
              (fp-best-enemy-cluster fp cx cy 256.0 8.0))) ; physics: full-map 256t scan with 8t AoE kernel (never hijacks harass prongs)
       (define best-clus
         (and raw-best-clus
              (let ([bx0 (to-fl (vector-ref raw-best-clus 0) (car squad-obj))]
                    [by0 (to-fl (vector-ref raw-best-clus 1) (cdr squad-obj))])
                (and (not (live-obj-stall-deprioritized? v-sweep-ht bx0 by0 frame))
                     (or (and squad-has-aa?
                              (or (not squad-is-ground?)
                                  (terrain-ground-playable? fp gnd-pad-pts bx0 by0)))
                         (pair? (fp-grid-query-radius (frame-perception-enemy-ground-grid fp) bx0 by0 10.0))) ; physics: 10t ground-reachable cluster check
                     (fp-grid-ormap-within (frame-perception-enemy-all-grid fp) bx0 by0 8.5 ; physics: 8.5t cluster kernel excludes stall-rotated bldgs
                                           (lambda (ce _d2)
                                             (and (not (skip-objective? ce ignored-scout))
                                                  (not (live-obj-stall-deprioritized? v-sweep-ht (fp-entry-x ce) (fp-entry-y ce) frame))
                                                  (or (not (or (fp-entry-air? ce) (entry-is-flying-enemy-bldg? ce)))
                                                      (and squad-has-aa?
                                                           (or (not squad-is-ground?)
                                                               (terrain-ground-playable? fp gnd-pad-pts (fp-entry-x ce) (fp-entry-y ce) (fp-entry-unit ce)))))
                                                  (not (and (entry-is-real-enemy-bldg? ce)
                                                            (entry-is-fog-snapshot? ce)
                                                            (fog-bldg-stall-deprioritized? v-sweep-ht (fp-entry-x ce) (fp-entry-y ce) frame))))))))
              raw-best-clus))
       (define-values (eval-x eval-y near-armed-e)
         (cond
           ;; A tower at another base can be the nearest contact. It
           ;; should trigger avoidance without becoming the destination.
           [(and oracle-site near-e (fp-entry-bldg? near-e)
                 (fl> (dist2d (fp-entry-x near-e) (fp-entry-y near-e)
                              (car oracle-site) (cdr oracle-site))
                      HARASS-RETREAT-ENTER-DIST))
            (values (car oracle-site) (cdr oracle-site) #f)]
           [(and harass-pre-worker-focus? harass-vis-worker-xy)
            (values (car harass-vis-worker-xy) (cdr harass-vis-worker-xy) #f)]
           [(and harass-pre-worker-focus? raid-base)
            (values (car raid-base) (cdr raid-base) #f)]
           [(and harass-pre-worker-focus?
                 near-e
                 (entry-is-real-enemy-bldg? near-e)
                 (not (memq (fp-entry-sym near-e)
                            '(bunker planetary-fortress photon-cannon spine-crawler
                              spore-crawler missile-turret auto-turret)))
                 (fl> (dist2d (fp-entry-x near-e) (fp-entry-y near-e)
                              (car squad-obj) (cdr squad-obj))
                      6.0)) ; physics: >6.0t front structure ignored so raiders slide into behind-mineral-line pocket
            (values (car squad-obj) (cdr squad-obj) #f)]
           [near-e
            (resolve-armed-cluster-eval-xy fp cx cy near-e squad-has-aa?
                                           #:base-centers (hash-ref v-sweep-ht 'base-center-cands base-pts))]
           [(and best-clus
                 (let ([bx (to-fl (vector-ref best-clus 0) (car squad-obj))]
                       [by (to-fl (vector-ref best-clus 1) (cdr squad-obj))])
                   (and (not (and (eq? sid 'main-army)
                                  (or proportional-home-peel-active? decisive-closeout-small-home-poke?)
                                  (fl<= (min-dist-to-own-bases bx by) 26.0))) ; physics: ignore own-base drop already handled by 'home-defense
                        (fl<= (dist2d cx cy bx by)
                              (fl+ 12.0 (dist2d cx cy (car squad-obj) (cdr squad-obj))))))) ; physics: blocking enemy force
            (values (to-fl (vector-ref best-clus 0) (car squad-obj))
                    (to-fl (vector-ref best-clus 1) (cdr squad-obj))
                    #f)]
           [else
            (values (car squad-obj) (cdr squad-obj) #f)]))
       (define-values (sq-vx sq-vy local-vanguard-sup)
         (compute-vanguard-locus-and-supply ents eval-x eval-y cx cy))
       (when (eq? sid 'main-army)
         (hash-set! v-sweep-ht 'last-main-eval-pt (cons eval-x eval-y))
         (if (and near-e (entry-is-real-enemy-bldg? near-e) (entry-is-fog-snapshot? near-e) (not near-armed-e))
             (let ([nfk (fog-bldg-stall-key (fp-entry-x near-e) (fp-entry-y near-e))])
               (hash-set! v-sweep-ht 'near-e-fog-lock? #t)
               (hash-set! v-sweep-ht 'active-fog-bldg-pt (cons eval-x eval-y))
               (unless (equal? nfk (hash-ref v-sweep-ht 'active-fog-bldg-key #f))
                 (hash-set! v-sweep-ht 'active-fog-bldg-key nfk)
                 (hash-set! v-sweep-ht 'active-fog-bldg-since frame)
                 (hash-set! v-sweep-ht 'active-fog-bldg-vg (cons sq-vx sq-vy))))
             (hash-remove! v-sweep-ht 'near-e-fog-lock?)))
       (void msup sq-vx sq-vy)
       ;; W53-P1-4: Bbox-filtered shrinking-d2 scan over pre-extracted real enemy flvectors (eliminates 14k+ grid queries/tick)
       (define vanguard-enemy-dist
         (if (or (null? ents) (= re-n 0))
             999.0
             (let ()
               (define-values (mnx mxx mny mxy)
                 (for/fold ([a 1e9] [b -1e9] [c 1e9] [d -1e9]) ([ee (in-list ents)])
                   (define x (fp-entry-x ee)) (define y (fp-entry-y ee))
                   (values (flmin a x) (flmax b x) (flmin c y) (flmax d y))))
               (define bx0 (fl- mnx 26.0)) (define bx1 (fl+ mxx 26.0)) ; physics: 26.0t vanguard proximity scan
               (define by0 (fl- mny 26.0)) (define by1 (fl+ mxy 26.0))
               (define cxs '()) (define cys '()) (define cgys '())
               (define has-g? #f)
               (for ([i (in-range re-n)])
                 (define ex (flvector-ref re-x-fv i))
                 (define ey (flvector-ref re-y-fv i))
                 (when (and (fl>= ex bx0) (fl<= ex bx1)
                            (fl>= ey by0) (fl<= ey by1)
                            (not (and bldg-hunt-mode? (vector-ref re-wkr-vec i))))
                   (define g? (and re-any-geyser? (vector-ref re-geyser-vec i)))
                   (when g? (set! has-g? #t))
                   (set! cxs (cons ex cxs))
                   (set! cys (cons ey cys))
                   (when re-any-geyser? (set! cgys (cons g? cgys)))))
               (define cn (length cxs))
               (cond
                 [(= cn 0) 999.0]
                 [(not has-g?)
                  (define cxfv (make-flvector cn 0.0))
                  (define cyfv (make-flvector cn 0.0))
                  (for ([i (in-range cn)] [x (in-list cxs)] [y (in-list cys)])
                    (flvector-set! cxfv i x)
                    (flvector-set! cyfv i y))
                  (define-values (best-d best-d2)
                    (for/fold ([md 26.0001] [md2 676.0052]) ([ee (in-list ents)])
                      (define ax (fp-entry-x ee))
                      (define ay (fp-entry-y ee))
                      (for/fold ([d1 md] [d12 md2]) ([i (in-range cn)])
                        (define dx (fl- ax (flvector-ref cxfv i)))
                        (if (fl< (flabs dx) d1)
                            (let ([dy (fl- ay (flvector-ref cyfv i))])
                              (if (fl< (flabs dy) d1)
                                  (let ([d2 (fl+ (fl* dx dx) (fl* dy dy))])
                                    (if (fl< d2 d12)
                                        (values (flsqrt d2) d2)
                                        (values d1 d12)))
                                  (values d1 d12)))
                            (values d1 d12)))))
                  (if (fl<= best-d 26.0) best-d 999.0)]
                 [else
                  (define cxfv (make-flvector cn 0.0))
                  (define cyfv (make-flvector cn 0.0))
                  (define cgv (make-vector cn #f))
                  (for ([i (in-range cn)] [x (in-list cxs)] [y (in-list cys)] [g (in-list cgys)])
                    (flvector-set! cxfv i x)
                    (flvector-set! cyfv i y)
                    (vector-set! cgv i g))
                  (for/fold ([md 999.0]) ([ee (in-list ents)])
                    (define ax (fp-entry-x ee))
                    (define ay (fp-entry-y ee))
                    (define-values (beff braw)
                      (for/fold ([be 1e9] [br 999.0]) ([i (in-range cn)])
                        (define dx (fl- ax (flvector-ref cxfv i)))
                        (if (fl<= (flabs dx) 26.0)
                            (let ([dy (fl- ay (flvector-ref cyfv i))])
                              (if (fl<= (flabs dy) 26.0)
                                  (let ([d2 (fl+ (fl* dx dx) (fl* dy dy))])
                                    (if (fl<= d2 676.0) ; physics: 26.0^2 = 676.0
                                        (let* ([rd (flsqrt d2)]
                                               [ed (if (vector-ref cgv i) (fl+ rd 16.0) rd)])
                                          (if (fl< ed be) (values ed rd) (values be br)))
                                        (values be br)))
                                  (values be br)))
                            (values be br))))
                    (if (fl< beff 1e8) (flmin md braw) md))]))))
       (define active-combat-contact?
         (entries-have-active-combat-within? ents 18.0)) ; physics: 18.0t active combat / Tempest shell contact

       ;; Harass Prong Dual-Threshold Schmitt Hysteresis (`enter <= 16.0t`, `exit >= 24.0t`) + `>= 64f` Mode Dwell
       ;; Prioritizes mineral-line workers when local combat defenders < 0.85x raider power, and immediately
       ;; pulls raiders out when >= 1.15x defenders arrive so raiders survive for repeat passes.
       (define-values (harass-threat-outranges-or-outguns?
                       harass-min-threat-dist
                       harass-latch-frame
                       harass-defender-ratio
                       harass-overwhelmed-115?
                       harass-worker-focus-mode?)
         (if (not is-harass-prong?)
             (values #f 999.0 -9999 0.0 #f #f)
             (let* ([has-oracle? (for/or ([ee (in-list ents)]) (eq? (fp-entry-sym ee) 'oracle))]
                    [harass-tot-ehp
                     (for/fold ([hsum 0.0]) ([ee (in-list ents)])
                       (define uh (fp-entry-unit ee))
                       (define p (lookup-sim-unit-profile (fp-entry-sym ee)))
                       (define total (fp-unit-total-hp uh (sim-unit-profile-max-hp p)
                                                       (sim-unit-profile-max-shield p)))
                       (fl+ hsum (flmax 10.0 total)))]
                    [max-h-rng
                     (for/fold ([mr 0.0]) ([ee (in-list ents)])
                       (define s (fp-entry-sym ee))
                       (define p (lookup-sim-unit-profile s))
                       (flmax mr (if (eq? s 'oracle)
                                     4.0 ; physics: SC2 Oracle Pulsar Beam 4.0t range
                                     (flmax (sim-unit-profile-gnd-range p) (sim-unit-profile-air-range p)))))]
                    [near-threats
                     (fp-grid-query-radius (frame-perception-enemy-all-grid fp) cx cy
                                           (fl+ HARASS-RETREAT-EXIT-DIST 4.0))]) ; physics: 28.0t outer query covers 24.0t exit ring
               (define-values (t-val-16 t-dps-16 t-dps-11 max-e-rng-16 min-td)
                 (for/fold ([tv16 0.0] [td16 0.0] [td11 0.0] [mer16 0.0] [mtd 999.0]) ([te (in-list near-threats)])
                   (define tsym (fp-entry-sym te))
                   (define ep (lookup-sim-unit-profile tsym))
                   (define d-te
                     (for/fold ([md (dist2d cx cy (fp-entry-x te) (fp-entry-y te))]) ([he (in-list ents)])
                       (flmin md (dist2d (fp-entry-x he) (fp-entry-y he) (fp-entry-x te) (fp-entry-y te)))))
                   (cond
                     [raid-has-air?
                      (define a-rng
                        (case tsym
                          [(spore-crawler photon-cannon missile-turret) 7.0] ; physics: 7.0t static AA range
                          [(bunker auto-turret) 6.0] ; physics: 6.0t Terran static AA range
                          [(widow-mine-burrowed) 5.0] ; physics: 5.0t Widow Mine Sentinel Missile range
                          [else (sim-unit-profile-air-range ep)]))
                      (define a-dps
                        (case tsym
                          [(spore-crawler) 24.6] ; physics: LotV Spore 24.6 AA DPS
                          [(missile-turret) 39.3] ; physics: LotV Turret 39.3 AA DPS
                          [(photon-cannon) 22.4] ; physics: LotV Cannon 22.4 AA DPS
                          [(bunker) 19.6] ; physics: nominal 2-Marine Bunker AA DPS
                          [(auto-turret) 31.5] ; physics: LotV Auto-Turret AA DPS
                          [(widow-mine-burrowed) 50.0] ; physics: Sentinel Missile burst threat
                          [else
                           (if (fl> (sim-unit-profile-air-period ep) 0.0)
                               (fl/ (fl* (exact->inexact (sim-unit-profile-air-hits ep))
                                         (fl+ (sim-unit-profile-air-base ep) (sim-unit-profile-air-bonus ep)))
                                    (sim-unit-profile-air-period ep))
                               0.0)]))
                      (if (fl> a-dps 0.0)
                          (values (if (fl<= d-te HARASS-RETREAT-ENTER-DIST) (fl+ tv16 (sim-unit-profile-value ep)) tv16)
                                  (if (fl<= d-te HARASS-RETREAT-ENTER-DIST) (fl+ td16 a-dps) td16)
                                  (if (fl<= d-te CASTER-RETREAT-ENTER-DIST) (fl+ td11 a-dps) td11)
                                  (if (fl<= d-te HARASS-RETREAT-ENTER-DIST) (flmax mer16 a-rng) mer16)
                                  (flmin mtd d-te))
                          (values tv16 td16 td11 mer16 mtd))]
                     [else
                      (define g-rng (sim-unit-profile-gnd-range ep))
                      (define g-dps
                        (if (and (not (memq tsym '(scv probe drone drone-burrowed)))
                                 (fl> (sim-unit-profile-gnd-period ep) 0.0))
                            (fl/ (fl* (exact->inexact (sim-unit-profile-gnd-hits ep))
                                      (fl+ (sim-unit-profile-gnd-base ep) (sim-unit-profile-gnd-bonus ep)))
                                 (sim-unit-profile-gnd-period ep))
                            0.0))
                      (if (fl> g-dps 0.0)
                          (values (if (fl<= d-te HARASS-RETREAT-ENTER-DIST) (fl+ tv16 (sim-unit-profile-value ep)) tv16)
                                  (if (fl<= d-te HARASS-RETREAT-ENTER-DIST) (fl+ td16 g-dps) td16)
                                  (if (fl<= d-te CASTER-RETREAT-ENTER-DIST) (fl+ td11 g-dps) td11)
                                  (if (fl<= d-te HARASS-RETREAT-ENTER-DIST) (flmax mer16 g-rng) mer16)
                                  (flmin mtd d-te))
                          (values tv16 td16 td11 mer16 mtd))])))
               (define def-ratio (fl/ (flmax t-val-16 harass-pre-def-val) (flmax 1.0 squad-est-val)))
               (define overwhelmed-115?
                 (and (fl<= min-td HARASS-RETREAT-ENTER-DIST)
                      (fl>= def-ratio HARASS-RAIDER-RETREAT-DEFENDER-MIN)))
               ;; Let a healthy pair finish a shared worker on approach.
               ;; Recheck the weaker ship every frame, including on the way
               ;; out. A lone Oracle cannot finish a fresh Drone in one shot.
               (define paired-shot?
                 (and has-oracle? (= (length ents) 2) harass-vis-worker-xy
                      (within-worker-focus-limit? def-ratio)
                      (for/and ([he (in-list ents)])
                        (define u (fp-entry-unit he))
                        (and (eq? (fp-entry-sym he) 'oracle)
                             (fl>= (to-fl (hash-ref u 'shield 0.0) 0.0)
                                   (flmax 45.0 (fl* t-dps-16 2.0))) ; physics: shields cover approach and exit
                             (fl>= (to-fl (hash-ref u 'energy 0.0) 0.0) 35.0))) ; physics: beam activation and attack
                      (not (for/or ([te (in-list near-threats)])
                             (and (fp-entry-bldg? te) (fp-entry-anti-air? te))))
                      (fp-grid-ormap-within
                       (frame-perception-enemy-ground-grid fp) cx cy 9.0 ; physics: beam approach
                       (lambda (w _d2)
                         (and (fp-entry-true-worker? w)
                              (eqv? (hash-ref (fp-entry-unit w) 'display-type 1) 1)
                              (for/and ([he (in-list ents)])
                                (fl<= (dist2d (fp-entry-x he) (fp-entry-y he)
                                              (fp-entry-x w) (fp-entry-y w))
                                      9.0))))))) ; physics: each ship can close in one beam cycle
               (define enter-trig?
                 (and (fl<= min-td HARASS-RETREAT-ENTER-DIST)
                      (or overwhelmed-115?
                          (and has-oracle?
                               (fl> max-e-rng-16 (fl+ max-h-rng 0.5)) ; physics: AA outranges 4.0t Oracle beam
                               (fl>= (fl* t-dps-16 2.5) ; physics: approach and withdrawal
                                      (fl* 0.5 (sim-unit-profile-max-shield
                                                (lookup-sim-unit-profile 'oracle))))
                               (not paired-shot?))
                          (and (fl> max-e-rng-16 (fl+ max-h-rng 0.5))
                               (fl>= (fl* t-dps-11 2.5) (fl* 0.55 harass-tot-ehp)))))) ; physics: 2.5s incoming DPS >= 55% harasser EHP
               (define exit-clear?
                 (fl>= min-td HARASS-RETREAT-EXIT-DIST))
               (define latch-k (cons 'harass-retreat-latch sid))
               (define frame-k (cons 'harass-latch-frame sid))
               (define prev-latched? (eq? (hash-ref v-sweep-ht latch-k #f) #t))
               (define prev-lf (hash-ref v-sweep-ht frame-k -9999))
               (define new-latched?
                 (cond
                   [prev-latched?
                    ;; During a staggered landing the first fighter can be
                    ;; outmatched. Reassess when the rest arrive in person.
                    ;; Keep the ordinary dwell and every active threat veto.
                    (not (and (>= (- frame prev-lf) HARASS-MODE-MIN-DWELL-FRAMES)
                              (or exit-clear?
                                  (and (not enter-trig?)
                                       (within-worker-focus-limit? def-ratio)
                                       (ormap landed-raider? ents)))))]
                   [else
                    ;; Enter retreat immediately when >=1.15x defenders arrive or <=11.0t lethal danger!
                    (and enter-trig?
                         (or overwhelmed-115?
                             (fl<= min-td CASTER-RETREAT-ENTER-DIST)
                             (>= (- frame prev-lf) HARASS-MODE-MIN-DWELL-FRAMES)))]))
               (define eff-lf
                 (if (not (eq? new-latched? prev-latched?))
                     (begin
                       (hash-set! v-sweep-ht latch-k new-latched?)
                       (hash-set! v-sweep-ht frame-k frame)
                       frame)
                     prev-lf))
               (define worker-focus?
                 (and (not new-latched?)
                      (within-worker-focus-limit? def-ratio)))
               (values new-latched? min-td eff-lf def-ratio overwhelmed-115? worker-focus?))))
       (when is-harass-prong?
         (define tm-hw (hash-ref (squad-registry-tether-map reg) 0 #f))
         (when (hash? tm-hw)
           (define prev-hw-sids
             (let ([s0 (hash-ref tm-hw 'harass-worker-priority-sids '())])
               (if (list? s0) (filter (lambda (x) (not (eq? x sid))) s0) '())))
           (define next-hw-sids
             (if harass-worker-focus-mode? (cons sid prev-hw-sids) prev-hw-sids))
           (hash-set! (squad-registry-tether-map reg) 0
                      (hash-set* tm-hw
                                 'harass-worker-priority-sids next-hw-sids
                                 'harass-defender-ratio harass-defender-ratio))))

       ;; Resolve enemy main & estimated OWM bases, decaying unseen belief when bases/production are cleared
       (define eths (fp-all-enemy-townhall-entries fp))
       (define-values (enemy-main-x enemy-main-y)
         (cond
           [(pair? eths)
            (define best-eth
              (argmax (lambda (eth)
                        (define ex0 (rec-x eth SC2-DEFAULT-ENEMY-BASE-X))
                        (define ey0 (rec-y eth SC2-DEFAULT-ENEMY-BASE-Y))
                        (if (null? base-pts)
                            (dist2d ex0 ey0 SC2-DEFAULT-HOME-BASE-X SC2-DEFAULT-HOME-BASE-Y)
                            (apply min (map (lambda (bp) (dist2d ex0 ey0 (car bp) (cdr bp))) base-pts))))
                      eths))
            (values (rec-x best-eth SC2-DEFAULT-ENEMY-BASE-X)
                    (rec-y best-eth SC2-DEFAULT-ENEMY-BASE-Y))]
           [(and (opponent-world-model? owm)
                 (pair? (opponent-world-model-pads owm)))
            (define p0 (car (opponent-world-model-pads owm)))
            (values (to-fl (pad-belief-entry-x p0) SC2-DEFAULT-ENEMY-BASE-X)
                    (to-fl (pad-belief-entry-y p0) SC2-DEFAULT-ENEMY-BASE-Y))]
           [else
            (define exp-xy (macro-tactical-intent-primary-objective-xy intent))
            (if (and (pair? exp-xy) (real? (car exp-xy)) (real? (cdr exp-xy)))
                (values (to-fl (car exp-xy) SC2-DEFAULT-ENEMY-BASE-X)
                        (to-fl (cdr exp-xy) SC2-DEFAULT-ENEMY-BASE-Y))
                (values SC2-DEFAULT-ENEMY-BASE-X SC2-DEFAULT-ENEMY-BASE-Y))]))
       (define owm-confirmed-th-pts
         (if (opponent-world-model? owm)
             (dedup-sweep-pts
              (append
               (for/list ([p (in-list (opponent-world-model-pads owm))]
                          #:when (eq? (pad-belief-entry-state p) 'confirmed-base))
                 (cons (pad-belief-entry-x p) (pad-belief-entry-y p)))
               (owm-confirmed-enemy-base-pts owm)))
             '()))
       (mark-currently-visible-pads-cleared!
        reg fp (cons (cons enemy-main-x enemy-main-y) owm-confirmed-th-pts) frame)
       (define (pad-cleared-in-reg? px py)
         (sweep-pad-cleared? v-sweep-ht px py frame))

       (define th-canon-syms
         '(nexus command-center command-center-flying orbital-command orbital-command-flying
           planetary-fortress hatchery lair hive))
       (define prod-canon-syms
         '(barracks barracks-flying factory factory-flying starport starport-flying
           gateway warp-gate robotics-facility stargate spawning-pool roach-warren
           hydralisk-den spire greater-spire ultralisk-cavern infestation-pit
           lurker-den-mp lurker-den))
       (define-values (owm-th-cnt owm-prod-cnt)
         (cond
           [(opponent-world-model? owm)
            (define th-b
              (for/sum ([rec (in-hash-values (opponent-world-model-known-bldgs owm))])
                (if (and (memq (tracked-enemy-bldg-canon-type rec) th-canon-syms)
                         (not (pad-cleared-in-reg? (tracked-enemy-bldg-x rec) (tracked-enemy-bldg-y rec))))
                    1 0)))
            (define th-p
              (for/sum ([pt (in-list owm-confirmed-th-pts)])
                (if (pad-cleared-in-reg? (car pt) (cdr pt)) 0 1)))
            (define pr-b
              (for/sum ([rec (in-hash-values (opponent-world-model-known-bldgs owm))])
                (if (and (memq (tracked-enemy-bldg-canon-type rec) prod-canon-syms)
                         (not (pad-cleared-in-reg? (tracked-enemy-bldg-x rec) (tracked-enemy-bldg-y rec))))
                    1 0)))
            (values (+ th-b th-p) pr-b)]
           [(opponent-world-summary? owm)
            (define kb (opponent-world-summary-known-bldg-counts owm))
            (define th-c
              (if (pad-cleared-in-reg? enemy-main-x enemy-main-y)
                  0
                  (opponent-world-summary-confirmed-bases owm)))
            (define pr-c
              (for/sum ([ps (in-list prod-canon-syms)]) (hash-ref kb ps 0)))
            (values th-c pr-c)]
           [else (values 0 0)]))
       (define enemy-main-cleared?
         (or (pad-cleared-in-reg? enemy-main-x enemy-main-y)
             (and (opponent-world-model? owm)
                  (opponent-world-model-pads-initialized? owm)
                  (= owm-th-cnt 0))))
       (define enemy-ths-cleared?
         (and (null? eths) (= owm-th-cnt 0) enemy-main-cleared?))
       (define bank-weight
         (if enemy-ths-cleared?
             (if (= owm-prod-cnt 0) 0.0 0.15) ; governor-param: stranded mineral/gas bank cannot spawn units without production
             0.55)) ; governor-param: discounted unseen bank threat when enemy bases/production exist
       (define base-prod-decay
         (if enemy-ths-cleared?
             (if (= owm-prod-cnt 0) 0.12 0.28) ; governor-param: unseen army decays toward 0 once TownHalls + production cleared
             1.0))
       (define unscouted-macro-floor
         (if (and owm
                  (not enemy-ths-cleared?)
                  (not skirmish-mode?)
                  (not (eq? posture 'cheese-commit))
                  (fl<= silence-sec 90.0) ; pro-data: <=90.0s before combat-silence decay
                  (not any-vis-enemy-combat?))
             (clamp-fl (fl* 8.5 (fl- (fl/ (exact->inexact frame) SC2-FASTER-FPS) 150.0))
                       0.0 2000.0) ; pro-data: 2:30..6:25 unscouted macro defender growth floor
             0.0))
       (define our-base-cnt (max 1 (length base-pts)))
       ;; Law 1: Use estimated enemy bases rather than confirmed-only bases
       (define enemy-base-cnt
         (if enemy-ths-cleared?
             0
             (max (length eths)
                  (owm-tactical-context-confirmed-bases owm-ctx)
                  (if owm (owm-estimated-enemy-bases owm) 0))))
       ;; Bound phantom neural army belief when enemy base is scouted on <=2 bases with zero units ever observed
       (define raw-owm-believed-val
         (let ([bv (owm-tactical-context-believed-army-val owm-ctx)])
           (if (and (pair? eths)
                    (not any-vis-enemy-combat?)
                    (opponent-world-model? owm)
                    (zero? (hash-count (opponent-world-model-known-units owm)))
                    (> enemy-base-cnt 0)
                    (<= enemy-base-cnt 2))
               (flmin bv (fl+ 800.0 (fl* 1100.0 (exact->inexact enemy-base-cnt)))) ; physics: <=2-base zero-unit economy ceiling
               bv)))
       (define floored-believed-val
         (if (fl< raw-owm-believed-val unscouted-macro-floor)
             unscouted-macro-floor
             raw-owm-believed-val))
       (define raw-fog-val
         (flmax floored-believed-val
                (fl* bank-weight (owm-tactical-context-unaccounted-bank owm-ctx))))
       (define eff-believed-enemy-val
         (fl* raw-fog-val (fl* base-prod-decay silence-decay)))

       (define local-vanguard-commit-mass?
         (or (fl>= local-vanguard-sup (flmax 84.0 regroup-sup-floor)) ; pro-data: >=84.0..116.0 local cohesive vanguard combat supply
             (and (>= sup-used-int 192) ; pro-data: >=192 actual maxout global supply ceiling
                  (fl>= local-vanguard-sup 64.0)))) ; pro-data: >=64.0 local vanguard combat supply at maxout
       (define local-vanguard-siege-breaker-mass?
         (or (fl>= local-vanguard-sup (flmax 92.0 regroup-sup-floor)) ; pro-data: >=92.0..116.0 local cohesive vanguard siege-breaker supply
             (and (>= sup-used-int 192) ; pro-data: >=192 actual maxout global supply ceiling
                  (fl>= local-vanguard-sup 64.0)))) ; pro-data: >=64.0 local vanguard combat supply at maxout
       (define sq-has-air-units?
         (for/or ([ae (in-list ents)]) (fp-entry-air? ae)))
       (define local-vis-enemy-threat-sup
         (for/fold ([ts 0.0])
                   ([ee (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp)
                                                       eval-x eval-y 34.0))]) ; physics: 34.0t local enemy front + siege backline horizon
           (define esym (fp-entry-sym ee))
           (cond
             [(or (hash-ref ENDGAME-NOISE-SYMS esym #f)
                  (hash-ref SQUAD-EXCLUDED-SYMS esym #f)
                  (entry-is-hallucination? ee)
                  (entry-unloaded-weaponless-transport-or-detector? ee)
                  (memq esym '(scv probe drone drone-burrowed)))
              ts]
             [(or (entry-is-real-enemy-bldg? ee) (entry-is-flying-enemy-bldg? ee))
              (define uh (fp-entry-unit ee))
              (fl+ ts
                   (case esym
                     [(planetary-fortress) 8.0] ; physics: PF 1500 HP + AoE splash ~= 8 combat supply
                     [(bunker) (fl+ 3.0 (to-fl (and (hash? uh) (hash-ref uh 'cargo-space-taken 4)) 4.0))] ; physics: Bunker hull + loaded bio
                     [(photon-cannon spine-crawler pylon-overcharged) 2.5] ; physics: static defense supply equivalent
                     [(spore-crawler missile-turret auto-turret) (if sq-has-air-units? 2.0 0.0)] ; physics: static AA supply equivalent vs air
                     [(shield-battery) 1.5] ; physics: Shield Battery sustain supply equivalent
                     [else 0.0]))]
             [else
              (define tr-c (if (hash-ref WEAPONLESS-TRANSPORT-SYMS esym #f) (entry-transport-cargo-space ee) 0.0))
              (fl+ ts (flmax tr-c (flmax 0.5 (fp-entry-sup ee))))]))) ; physics: >=0.5 minimum unit supply quantum
       (define-values (local-vis-enemy-val local-vis-air-val)
         (for/fold ([vv 0.0] [av 0.0] [balance 0]
                    #:result (let ([v (excess-interceptor-value balance)])
                              (values (fl+ vv v) (fl+ av v))))
                   ([ee (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp)
                                                       eval-x eval-y SIM-ENGAGE-HORIZON-TILES))])
           (define esym (fp-entry-sym ee))
           (if (or (hash-ref ENDGAME-NOISE-SYMS esym #f)
                   (entry-is-hallucination? ee)
                   (entry-unloaded-weaponless-transport-or-detector? ee)
                   (memq esym '(scv probe drone drone-burrowed))
                   (and (entry-is-real-enemy-bldg? ee)
                        (not (memq esym '(bunker planetary-fortress photon-cannon spine-crawler
                                          spore-crawler missile-turret auto-turret
                                          nydus-canal nydus-worm pylon-overcharged)))))
               (values vv av balance)
               (let ()
                 (define-values (base next) (add-force-member 0.0 balance (lookup-sim-unit-profile esym)))
                 (define cargo
                   (if (and (not (fp-entry-bldg? ee)) (hash-ref WEAPONLESS-TRANSPORT-SYMS esym #f))
                       (entry-transport-cargo-space ee)
                       0.0))
                 (define v0 (fl+ base (fl* 50.0 cargo))) ; physics: value per loaded cargo slot
                 (values (fl+ vv v0) (if (fp-entry-air? ee) (fl+ av v0) av) next)))))
       ;; Observed fighters who just crossed the sight boundary count
       ;; toward the local forecast, never toward target selection.
       (define recent-contacts (contacts-near eval-x eval-y))
       (define recent-val (contact-value recent-contacts))
       (define local-contact-val (fl+ local-vis-enemy-val recent-val))
       ;; Subtract these tags from the unseen reserve before extrapolating it.
       (define vis-val (fl+ recent-val (flmax vis-enemy-combat-val local-vis-enemy-val)))
       (define vis-air-share
         (if (fl> local-vis-enemy-val 0.0)
             (clamp-fl (fl/ local-vis-air-val local-vis-enemy-val) 0.0 1.0)
             0.0))
       (define enemy-air-share-fl (flmax owm-air-share-fl vis-air-share))

       ;; Localized unseen fog defender value at (eval-x, eval-y) for belief-augmented combat-sim
       (define obj-in-own-terr?
         (or (eq? sid 'home-defense)
             (and (not skirmish-mode?)
                  (point-in-own-territory? eval-x eval-y base-pts enemy-main-x enemy-main-y))))
       (define d-emain
         (for/fold ([md (dist2d eval-x eval-y enemy-main-x enemy-main-y)])
                   ([eth (in-list eths)])
           (flmin md (dist2d eval-x eval-y (rec-x eth enemy-main-x) (rec-y eth enemy-main-y)))))
       (define-values (eff-fog-reserve p80-loc-discount)
         (cond
           [(or (not owm)
                obj-in-own-terr?
                skirmish-mode?
                (and is-harass-prong?
                     (not active-combat-contact?)))
            (values 0.0 0.0)]
           [active-combat-contact?
            ;; Over the 8s combat-sim horizon, unseen reserves within the multi-base reinforcement cone can join
            (define eff-d-emain
              (flmax 0.0 (fl- d-emain (fl* 12.0 (exact->inexact (max 0 (sub1 enemy-base-cnt))))))) ; physics: 12.0t per expansion front shift
            (define contact-cone
              (clamp-fl (fl/ (fl- 46.0 eff-d-emain) 28.0) 0.0 0.65)) ; physics: 8s * 3.8t/s + sight edge reinforcement cone
            (define unseen-rem (fl* supply-cap-fog-mult (flmax 0.0 (fl- eff-believed-enemy-val vis-val))))
            (values (fl* contact-cone unseen-rem) contact-cone)]
           [else
            (define d-from-main (dist2d eval-x eval-y enemy-main-x enemy-main-y))
            (define alpha-dist
              (clamp-fl (fl- 1.00 (fl* 0.0075 (flmax 0.0 (fl- d-from-main 26.0)))) ; physics: 26.0t main+nat defensive pocket
                        0.55 1.00))
            (define extra-bases (max 0 (- enemy-base-cnt our-base-cnt)))
            (define stretch-mult
              (fl/ 1.0 (fl+ 1.0 (fl* 0.22 (exact->inexact extra-bases))))) ; physics: multi-base defender dispersion
            ;; Law 1: Never cut eff-fog-reserve posture multiplier below 0.80x
            (define posture-mult
              (cond
                [(eq? posture 'cheese-commit) 0.80] ; governor-param: 0.80x minimum fog-reserve floor
                [raw-power-spike? 0.80]             ; governor-param: 0.80x minimum fog-reserve floor on upgrade spike
                [else 1.00]))
            (define discount (fl* alpha-dist (fl* stretch-mult posture-mult)))
            (define unseen-rem (fl* supply-cap-fog-mult (flmax 0.0 (fl- eff-believed-enemy-val vis-val))))
            (define d-march (dist2d cx cy eval-x eval-y))
            (define r-march-scale
              (clamp-fl (fl- 1.0 (fl/ eff-believed-enemy-val 3600.0)) 0.0 1.0)) ; governor-param: tapers march production as standing army approaches cap
            (define r-march
              (if (and (not enemy-ths-cleared?)
                       (not raw-power-spike?)
                       (not (eq? posture 'cheese-commit))
                       (not local-vanguard-siege-breaker-mass?)
                       (fl> raw-fog-val 0.0)
                       (fl> d-march 24.0)) ; physics: >24.0t cross-map march horizon
                  (fl* (clamp-fl (fl* (fl- d-march 24.0) 3.2) 0.0 320.0) ; physics: defender production accrued during march
                       (fl* r-march-scale (fl* alpha-dist stretch-mult)))
                  0.0))
            (values (fl+ (fl* discount unseen-rem) r-march) discount)]))

       (define contested-believed-val (fl+ vis-val eff-fog-reserve))
       (define local-enemy-threat-sup
         (if (or (fl> local-vis-enemy-threat-sup 0.0) (fl<= d-emain 30.0)) ; physics: <=30.0t enemy base defense radius
             (flmax local-vis-enemy-threat-sup (fl/ contested-believed-val 75.0)) ; physics: ~75.0 res/supply contested enemy threat floor
             0.0))
       (define ally-tot-val (flmax squad-est-val (fp-ally-army-val fp)))
       (define believed-parity-ratio
         (fl/ squad-est-val (flmax 150.0 contested-believed-val))) ; physics: squad combat value vs believed enemy value
       (define global-believed-parity
         (fl/ ally-tot-val (flmax 150.0 (flmax vis-val eff-believed-enemy-val)))) ; physics: total standing army vs believed enemy army
       (define pre-decisive-lead?
         (and (>= sup-used-int 110) ; pro-data: >=110 total supply macro army lead threshold
              (fl>= local-vanguard-sup (flmax 24.0 regroup-sup-floor)) ; pro-data: >=24.0 local vanguard & regroup floor
              (fl>= believed-parity-ratio 1.50))) ; governor-param: >=1.50x believed parity lead

       ;; Epistemic fog uncertainty `sigma_fog` from OWM + pre-sim neural risk-aversion prior `lambda_risk(d)`
       (define sigma-fog
         (if owm
             (owm-epistemic-fog-uncertainty owm #:fog-staleness fog-stale-fl)
             (fl* 0.25 fog-stale-fl))) ; governor-param: minimal staleness-only uncertainty without OWM
       (define eff-vis-for-feats
         (if (and (not active-combat-contact?)
                  (not enemy-ths-cleared?)
                  (fl> eff-fog-reserve vis-val))
             contested-believed-val
             vis-val))
       (define avail-min-fl (to-fl (frame-perception-minerals fp) 0.0))
       (define avail-gas-fl (to-fl (frame-perception-vespene fp) 0.0))
       (define home-thr-est
         (if (fl<= home-e-val 0.0)
             0.0
             (clamp-fl (fl-tanh (fl/ home-e-val (flmax 200.0 (fl+ (fl* 0.70 squad-est-val) 150.0))))
                       0.0 1.0))) ; physics: normalized home threat ratio
       (define pre-g-feats
         (make-belief-consistent-goal-features
          #:race my-race
          #:workers worker-cnt-fl
          #:ready-bases th-done-cnt
          #:ready-geysers gas-done-cnt
          #:sat-ratio sat-ratio-fl
          #:worker-cap-frac worker-cap-frac-fl
          #:avail-min avail-min-fl
          #:avail-gas avail-gas-fl
          #:min-rate-sec m-rate-sec-fl
          #:gas-rate-sec g-rate-sec-fl
          #:facility-drain-ratio fac-drain-fl
          #:open-slot-frac 0.25 ; governor-param: neutral open-slot prior in tactical squad evaluation
          #:our-bases our-base-cnt
          #:enemy-estimated-bases enemy-base-cnt
          #:cheese-window-rem cheese-rem-fl
          #:t2-ready t2-ready-fl
          #:t3-ready t3-ready-fl
          #:our-upgrade-count (length ally-upgrades)
          #:enemy-upgrade-count (length enemy-upgs)
          #:enemy-air-share enemy-air-share-fl
          #:ally-aa-share ally-aa-share-fl
          #:requires-anti-air? (owm-tactical-context-requires-anti-air? owm-ctx)
          #:ally-army-supply (flmax sup total-combat-sup)
          #:supply-used sup-used-int
          #:ally-army-val squad-est-val
          #:visible-enemy-val eff-vis-for-feats
          #:believed-enemy-val contested-believed-val
          #:home-enemy-val home-e-val
          #:imminent-enemy-supply (owm-tactical-context-imminent-supply owm-ctx)
          #:own-workers-lost (and bilat-present? bilat-own-w-lost)
          #:enemy-workers-killed (and bilat-present? bilat-enemy-w-killed)
          #:own-army-lost (and bilat-present? bilat-own-army-lost)
          #:enemy-army-killed (and bilat-present? bilat-enemy-army-killed)
          #:own-resources-lost (and bilat-present? bilat-own-tot-lost)
          #:enemy-resources-lost (and bilat-present? bilat-enemy-tot-lost)
          #:rolling-60s-trade-ratio (and bilat-present? bilat-roll-60s-ratio)
          #:power-spike-active (if raw-power-spike? 1.0 0.0)
          #:fog-staleness fog-stale-fl
          #:fog-sigma sigma-fog
          #:frame frame))
       (define pre-goals (evaluate-goal-cortex pre-g-feats))
       (define raw-pre-lam-risk (goal-tactical-risk-weight pre-goals))
       (define econ-lead-squad-scope?
         (and econ-lead-global?
              (eq? sid 'main-army)
              (not obj-in-own-terr?)
              (not (eq? posture 'cheese-commit))
              (not enemy-ths-cleared?)
              (< sup-used-int 175))) ; pro-data: <175 supply consolidates economic lead rather than uphill coinflip
       (define pre-lam-risk
         (if econ-lead-squad-scope?
             (flmin 1.0 (fl+ raw-pre-lam-risk 0.25)) ; governor-param: +0.25 risk aversion when holding >=6 worker lead
             raw-pre-lam-risk))

       ;; Heavy capital-air (>=5 ships) or entrenched siege/turtle (believed_val >= 2500 & >=4 cap+siege) check
       (define heavy-capital-or-siege-turtle?
         (and (not enemy-ths-cleared?)
              (not prolonged-mined-out-silence?)
              (not obj-in-own-terr?)
              (or (fl>= enemy-cap-ships 5.0) ; pro-data: >=5 Tempests/Carriers/BCs/BroodLords require critical mass
                  (and (fl>= (fl+ enemy-cap-ships enemy-siege-cnt) 4.0) ; pro-data: >=4 entrenched siege/capital units
                       (fl>= (flmax vis-val eff-believed-enemy-val) 2500.0))))) ; pro-data: >=2500 enemy army/turtle value

       ;; O3: Continuous OWM enemy-greed-index (expansion greed OR pre-9:00 capital-air tech greed with light ground army)
       (define (confirmed-enemy-bldg-count bsym)
         (define owm-c
           (cond
             [(opponent-world-model? owm)
              (for/sum ([rec (in-hash-values (opponent-world-model-known-bldgs owm))])
                (if (eq? (tracked-enemy-bldg-canon-type rec) bsym) 1 0))]
             [(opponent-world-summary? owm)
              (hash-ref (opponent-world-summary-known-bldg-counts owm) bsym 0)]
             [else 0]))
         (define vis-c
           (let ([eg (frame-perception-enemy-all-grid fp)])
             (define ev (spatial-grid-entries eg))
             (for/sum ([i (in-range (spatial-grid-count eg))])
               (define ee (vector-ref ev i))
               (if (and (fp-entry-bldg? ee) (eq? (fp-entry-sym ee) bsym)) 1 0))))
         (max owm-c vis-c))
       (define confirmed-enemy-bases-strict
         (cond
           [enemy-ths-cleared? 0]
           [(opponent-world-model? owm)
            (define th-b
              (for/sum ([rec (in-hash-values (opponent-world-model-known-bldgs owm))])
                (if (and (memq (tracked-enemy-bldg-canon-type rec) th-canon-syms)
                         (not (pad-cleared-in-reg? (tracked-enemy-bldg-x rec) (tracked-enemy-bldg-y rec))))
                    1 0)))
            (define th-p
              (for/sum ([pt (in-list owm-confirmed-th-pts)])
                (if (pad-cleared-in-reg? (car pt) (cdr pt)) 0 1)))
            (define strict-m (max (length eths) th-b th-p))
            (if (> strict-m 0) strict-m (owm-tactical-context-confirmed-bases owm-ctx))]
           [(opponent-world-summary? owm)
            (max (length eths) (opponent-world-summary-confirmed-bases owm))]
           [else (length eths)]))
       (define vis-enemy-gnd-val
         (for/fold ([gv 0.0]) ([ee (in-list (frame-perception-enemy-ground-combat fp))])
           (define es (if (fp-entry? ee) (fp-entry-sym ee) (rec-sym ee)))
           (define hallu?
             (if (fp-entry? ee)
                 (entry-is-hallucination? ee)
                 (and (hash? ee) (eq? (hash-ref ee 'is-hallucination #f) #t))))
           (if (or (hash-ref ENDGAME-NOISE-SYMS es #f)
                   hallu?
                   (memq es '(scv probe drone drone-burrowed)))
               gv
               (fl+ gv (sim-unit-profile-value (lookup-sim-unit-profile es))))))
       (define greedy-cap-tech-confirmed?
         (and (< frame 12096) ; physics: pre-9:00 (540s = 12096f) capital-air tech punish window
              (or (>= (confirmed-enemy-bldg-count 'fleet-beacon) 1)
                  (>= (confirmed-enemy-bldg-count 'stargate) 2)
                  (>= (confirmed-enemy-bldg-count 'fusion-core) 1)
                  (>= (confirmed-enemy-bldg-count 'greater-spire) 1))
              (fl< vis-enemy-gnd-val (fl* 0.75 ally-tot-val)))) ; physics: visible enemy ground army < 0.75 * our_army
       (define enemy-greed-index
         (flmin 1.0
                (fl+ (if (> confirmed-enemy-bases-strict our-base-cnt)
                         (flmin 1.0 (fl* 0.50 (exact->inexact (- confirmed-enemy-bases-strict our-base-cnt)))) ; physics: expansion greed delta
                         0.0)
                     (if greedy-cap-tech-confirmed? 0.75 0.0)))) ; governor-param: pre-9:00 capital-air tech greed signal
       (when (eq? sid 'main-army)
         (hash-set! v-sweep-ht 'last-enemy-greed-index enemy-greed-index))
       (define cohesive-greed-punish?
         (and (eq? sid 'main-army)
              (not skirmish-mode?)
              (not heavy-capital-or-siege-turtle?)
              (fl> enemy-greed-index 0.0) ; physics: active OWM enemy greed index
              (fl>= local-vanguard-sup 32.0) ; pro-data: >=32.0 cohesive combat supply timing punish floor
              (fl<= sp80 cohere-r) ; physics: spread <= cohere-r confirms cohesive standing ball
              (fl< home-thr-est 0.25))) ; governor-param: low home threat allows timing push

       ;; Midgame Timing / Anti-Greedy-Macro Window:
       ;; >=44 combat supply with T2 enablers, home threat < 0.25, and (>=1.10x parity OR
       ;; greedy opponent enemy_bases >= our_bases + 1 on >=3 bases at >=0.95x parity OR >=165 supply near maxout)
       (define cohesive-midgame-timing?
         (and (not heavy-capital-or-siege-turtle?)
              (fl>= local-vanguard-sup (flmax 44.0 regroup-sup-floor)) ; pro-data: >=44.0 local vanguard & regroup floor
              (fl>= t2-ready-fl 0.5) ; physics: core T2 tech/unit enablers online
              (fl< home-thr-est 0.25) ; governor-param: <0.25 low home threat permits map pressure
              (or (fl>= believed-parity-ratio 1.10) ; pro-data: >=1.10x local squad vs believed enemy parity timing
                  (and (>= enemy-base-cnt (+ our-base-cnt 1))
                       (>= our-base-cnt 3) ; pro-data: >=3 bases vs greedy 4th/5th+ base macro opponent
                       (fl>= believed-parity-ratio 0.95)) ; pro-data: >=0.95x local parity punishes greedy expansion investment
                  local-vanguard-commit-mass?)))

       (define enemy-prod-stale-sec
         (if owm
             (let ([ps (reg-owm-bldgs-staleness-sec owm frame)])
               (if (fl> ps 0.0)
                   ps
                   (if (and (opponent-world-summary? owm) (fl> max-stale-sec-fl 90.0)) ; pro-data: >90.0s summary pad staleness fallback
                       max-stale-sec-fl
                       0.0)))
             0.0))
       (define has-t3-or-lurker-siege-ready?
         (for/or ([t (in-list tags)])
           (define u0 (fp-ally-unit-by-tag fp t))
           (and (hash? u0)
                (memq (rec-sym u0)
                      '(lurker lurker-burrowed brood-lord ultralisk viper
                        colossus carrier tempest mothership battlecruiser)))))
       (define midgame-blind-push-caution?
         (and (eq? sid 'main-army)
              (not skirmish-mode?)
              (not obj-in-own-terr?)
              (not (eq? posture 'cheese-commit))
              (not enemy-ths-cleared?)
              (not prolonged-mined-out-silence?)
              (not cohesive-greed-punish?) ; physics: cohesive >=32-sup army bypasses blind caution to punish OWM greed
              (not has-t3-or-lurker-siege-ready?)
              (not any-vis-enemy-combat?) ; physics: 0 visible enemy combat units = genuinely blind push
              (< frame 11424) ; pro-data: <8:30 (510s = 11424f) midgame blind cross-map push caution horizon
              (>= enemy-base-cnt 2) ; pro-data: >=2-base enemy hides unscouted production/tech
              (fl> enemy-prod-stale-sec 90.0) ; pro-data: >90.0s enemy production staleness requires >=44 supply
              (fl< local-vanguard-sup 44.0))) ; pro-data: >=44.0 combat supply required before blind midgame commit
       ;; OWM P80 fog overhang (weighted by fog staleness) for off-base / enemy-territory push initiation
       (define prev-state-init (squad-record-state sq))
       (define off-base-push-init?
         (and (eq? sid 'main-army)
              owm
              (not obj-in-own-terr?)
              (not home-breach?)
              (not skirmish-mode?)
              (not (eq? posture 'cheese-commit))
              (not enemy-ths-cleared?)
              (not prolonged-mined-out-silence?)
              (not pro-snowball-finisher-base?)
              (not winning-endgame-sweep-active?)
              (not late-zero-mobile-closeout?)
              (< sup-used-int 184) ; pro-data: <184 supply gates fog-blind push initiation before maxout
              (or (not (eq? prev-state-init 'commit))
                  (not active-combat-contact?)))) ; physics: push initiation (not already mid-brawl)
       (define p80-fog-stale-fl
         (clamp-fl (flmax fog-stale-fl (fl/ enemy-prod-stale-sec 120.0)) 0.0 1.0)) ; physics: 120s pad+production fog staleness normalization
       (define p80-sigma-fog
         (if owm
             (flmax sigma-fog
                    (owm-epistemic-fog-uncertainty owm #:fog-staleness p80-fog-stale-fl))
             sigma-fog))
       (define raw-owm-p80-total
         (if owm
             (to-fl (owm-upper-quantile-fog-army-value owm
                                                       #:sigma-fog p80-sigma-fog
                                                       #:risk-weight (flmax 0.50 pre-lam-risk) ; governor-param: >=0.50 neutral P80 quantile floor on blind off-base push initiation
                                                       #:fog-staleness p80-fog-stale-fl)
                    0.0)
             0.0))
       (define owm-believed-base-val
         (owm-tactical-context-believed-army-val owm-ctx))
       (define raw-owm-p80-spread
         (flmax 0.0 (fl- raw-owm-p80-total owm-believed-base-val)))
       (define p80-decay-mult (fl* base-prod-decay silence-decay))
       (define eff-p80-enemy-val
         (flmax (fl* raw-owm-p80-total p80-decay-mult)
                (fl+ eff-believed-enemy-val
                     (fl* (if (fl> eff-believed-enemy-val (fl* owm-believed-base-val p80-decay-mult))
                              0.50 ; governor-param: 0.50x unseen-army epistemic tail when bank/macro floor already lifted P50
                              1.00)
                          (fl* raw-owm-p80-spread p80-decay-mult)))))
       (define p80-extra-overhang
         (fl* supply-cap-fog-mult
              (flmax 0.0 (fl- eff-p80-enemy-val eff-believed-enemy-val))))
       (define eff-p80-init-discount
         (if (not active-combat-contact?)
             (flmax 0.80 p80-loc-discount) ; governor-param: >=0.80x defender convergence before cross-map push initiation
             p80-loc-discount))
       (define eff-p80-fog-reserve
         (if off-base-push-init?
             (fl+ eff-fog-reserve (fl* eff-p80-init-discount p80-extra-overhang))
             eff-fog-reserve))
       (define contested-p80-val (fl+ vis-val eff-p80-fog-reserve))
       (define p80-believed-parity
         (fl/ squad-est-val (flmax 150.0 contested-p80-val)))

       (define loss-roster (delay (filter tracked-fighter? ents)))
       (define contacts-at-fights (delay (squad-contacts fp (force loss-roster) cx cy)))
       ;; Rolling 4.0s (90f) off-base telescoping EHP+death loss tracker for early negative-slope disengage
       (define-values (squad-total-lost-4s squad-ally-lost-4s squad-dead-4s squad-enemy-lost-4s)
         (if (not (and (eq? sid 'main-army) (not skirmish-mode?)))
             (values 0.0 0.0 0 0.0)
             (let* ([trk4-k (cons 'combat-loss-4s sid)]
                    [prev4 (hash-ref v-sweep-ht trk4-k #f)]
                    [prev4-ally (if (vector? prev4) (vector-ref prev4 0) #f)]
                    [prev4-enemy (if (vector? prev4) (vector-ref prev4 1) #f)]
                    [prev4-events (if (vector? prev4) (vector-ref prev4 2) '())]
                    [prev4-contact? (and (vector? prev4) (>= (vector-length prev4) 4) (eq? (vector-ref prev4 3) #t))]
                    [cur4-ally (make-hasheqv)]
                    [cur4-enemy (force contacts-at-fights)])
               (for ([ae (in-list (force loss-roster))])
                 (hash-set! cur4-ally (fp-entry-tag ae) (observe-contact-health ae)))
               (define in-contact-4s?
                 (and (not own-terr?)
                      (not home-breach?)
                      (or active-combat-contact?
                          (fl<= vanguard-enemy-dist 18.0)))) ; physics: 18.0t off-base combat contact attribution band
               (define-values (step-al step-nsl step-dc step-el)
                 (if (and (hash? prev4-ally) prev4-contact? (not own-terr?) (not home-breach?))
                     (let ()
                       (define-values (al0 nsl0 dc0)
                         (for/fold ([al 0.0] [ns 0.0] [dc 0]) ([(utag pvec) (in-hash prev4-ally)])
                           (define cvec (hash-ref cur4-ally utag #f))
                           (cond
                             [cvec
                              (define-values (dv combat) (contact-damage pvec cvec))
                              (values (fl+ al dv) (fl+ ns combat) dc)]
                             [(not (fp-ally-unit-by-tag fp utag))
                              (define dv (fl* (contact-health-value pvec) (contact-health-fraction pvec)))
                              (values (fl+ al dv) (fl+ ns dv) (+ dc 1))]
                             [else (values al ns dc)])))
                       (define-values (tag-dead-el surv-dmg-el)
                         (if (hash? prev4-enemy)
                             (for/fold ([de 0.0] [se 0.0]) ([(etag erec) (in-hash prev4-enemy)])
                               (define cvec (hash-ref cur4-enemy etag #f))
                               (cond
                                 [cvec
                                  (define-values (_total combat) (contact-damage erec cvec))
                                  (values de (fl+ se combat))]
                                 [(and (contact-health-local? erec) (local-kill? etag))
                                  (values (fl+ de (fl* (contact-health-value erec) (contact-health-fraction erec))) se)]
                                 [else (values de se)]))
                             (values 0.0 0.0)))
                       (values al0 nsl0 dc0 (fl+ surv-dmg-el tag-dead-el)))
                     (values 0.0 0.0 0 0.0)))
               (define ev4-next
                 (filter (lambda (ev)
                           (define dt (- frame (vector-ref ev 0)))
                           (and (>= dt 0) (<= dt NEG-SLOPE-WINDOW-FRAMES)))
                         (if (or (fl> step-al 0.0) (fl> step-el 0.0) (> step-dc 0))
                             (cons (vector frame step-al step-nsl step-dc step-el) prev4-events)
                             prev4-events)))
               ;; Damage before Shroud took effect does not predict the
               ;; exchange under cover. Keep the complete history so it
               ;; applies again immediately when protection is lost.
               (define covered-since
                 (and (pair? (frame-perception-shrouded-tags fp))
                      (fl> local-vis-air-val (fl* 0.5 local-vis-enemy-val)) ; physics: majority air threat
                      (> (* 2 (for/sum ([tag (in-list (frame-perception-shrouded-tags fp))]
                                        #:when (hash-has-key? cur4-ally tag)) 1))
                         (hash-count cur4-ally))
                      (or (and (vector? prev4) (> (vector-length prev4) 4)
                               prev4-contact? (vector-ref prev4 4))
                          frame)))
               (hash-set! v-sweep-ht trk4-k
                          (vector cur4-ally cur4-enemy ev4-next in-contact-4s? covered-since))
               (for/fold ([sal 0.0] [sns 0.0] [sdc 0] [sel 0.0])
                         ([ev (in-list ev4-next)]
                          #:when (or (not covered-since) (> (vector-ref ev 0) covered-since)))
                 (values (fl+ sal (vector-ref ev 1))
                         (fl+ sns (vector-ref ev 2))
                         (+ sdc (vector-ref ev 3))
                         (fl+ sel (vector-ref ev 4)))))))

       (define pre-timing-commit?
         (and (not midgame-blind-push-caution?)
              (or pre-decisive-lead?
                  cohesive-greed-punish?
                  (and (eq? sid 'main-army) prolonged-mined-out-silence?)
                  cohesive-midgame-timing?
                  local-vanguard-commit-mass?
                  (and (or raw-power-spike?
                           (macro-tactical-intent-timing-attack-ready? intent))
                       (or (and raw-power-spike?
                                (or (not (eq? spike-upg-sym 'stimpack))
                                    (>= medivac-cnt 1))) ; pro-data: >=1 Medivac enabler for Stimpack timing
                           (fl<= eff-fog-reserve 50.0)))))) ; governor-param: require >=1.0x trade against non-trivial unscouted fog
       (define sim-memo-by-sid
         (hash-ref! *squad-sim-verdict-memo-ht* reg (lambda () (make-hasheq))))
       (define sim-memo-sig
         (vector tags caster-key recent-contacts
                 (frame-perception-prismatic-alignment-tags fp)
                 (frame-perception-shrouded-tags fp)
                 (frame-perception-revealed-tags fp)
                 (inexact->exact (round (* 2.0 cx))) ; physics: 0.5t squad centroid resolution
                 (inexact->exact (round (* 2.0 cy)))
                 (inexact->exact (round (* 2.0 eval-x))) ; physics: 0.5t eval target resolution
                 (inexact->exact (round (* 2.0 eval-y)))
                 (frame-perception-enemy-counts fp)
                 (inexact->exact (round (fp-enemy-visible-army-val fp)))
                 ally-upgrades
                 enemy-upgs
                 posture
                 pre-timing-commit?
                 raw-power-spike?
                 spike-upg-sym
                 medivac-cnt
                 (inexact->exact (round (/ eff-fog-reserve 50.0))) ; physics: 50v fog reserve bucket
                 (and off-base-push-init? (inexact->exact (round (/ eff-p80-fog-reserve 50.0))))
                 pro-snowball-finisher-base?
                 (inexact->exact (round (/ squad-ally-lost-4s 25.0))) ; physics: 25v rolling 4s loss bucket
                 (inexact->exact (round (/ squad-enemy-lost-4s 25.0)))))
       (define prev-sim-rec (hash-ref sim-memo-by-sid sid #f))
       (define sim-cache-hit
         (and (vector? prev-sim-rec)
              (<= 1 (- frame (vector-ref prev-sim-rec 0)) 8) ; governor-param: <=8f (0.36s) zero-movement/zero-damage combat-sim reuse
              (< (vector-ref prev-sim-rec 1) 2) ; governor-param: <=2 cached hits before mandatory fresh simulation
              ;; The worker cluster can disperse without changing unit counts.
              (not (and (>= (fp-ally-count fp 'baneling) 2)
                        (pair? (frame-perception-enemy-workers fp))
                        (for/or ([e (in-list ents)]) (eq? (fp-entry-sym e) 'baneling))))
              (equal? sim-memo-sig (vector-ref prev-sim-rec 2))
              prev-sim-rec))
       (define-values (pre-verdict0 verdict0 active-power-spike?)
         (if sim-cache-hit
             (begin
               (hash-set! sim-memo-by-sid sid
                          (vector (vector-ref sim-cache-hit 0)
                                  (add1 (vector-ref sim-cache-hit 1))
                                  sim-memo-sig
                                  (vector-ref sim-cache-hit 3)
                                  (vector-ref sim-cache-hit 4)
                                  (vector-ref sim-cache-hit 5)))
               (values (vector-ref sim-cache-hit 3)
                       (vector-ref sim-cache-hit 4)
                       (vector-ref sim-cache-hit 5)))
             (let* ([pv0 (evaluate-perception-engagement fp tags eval-x eval-y
                                                         #:recent-contacts recent-contacts
                                                         #:ally-upgrades ally-upgrades
                                                         #:enemy-upgrades enemy-upgs
                                                         #:chokes chokes
                                                         #:allow-orbital-scan? (macro-tactical-intent-allow-orbital-scan? intent)
                                                         #:posture posture
                                                         #:timing-commit? pre-timing-commit?
                                                         #:fog-reserve-val eff-fog-reserve
                                                         #:fog-upper-reserve-val (and off-base-push-init? eff-p80-fog-reserve)
                                                         #:fog-staleness fog-stale-fl
                                                         #:owm owm
                                                         #:off-base-push? off-base-push-init?
                                                         #:snowball-closeout? pro-snowball-finisher-base?
                                                         #:recent-ally-lost-4s squad-ally-lost-4s
                                                         #:recent-enemy-lost-4s squad-enemy-lost-4s
                                                         #:fog-sigma sigma-fog
                                                         #:neural-risk-weight pre-lam-risk
                                                         #:enemy-race erace)]
                    [pre-tr (sim-verdict-trade-ratio pv0)]
                    [sp-ok? (cond
                              [(eq? spike-upg-sym 'stimpack)
                               (or (>= medivac-cnt 1) (fl>= pre-tr 1.30))] ; pro-data: >=1 Medivac or >=1.30x parity for Stimpack
                              [else (fl>= pre-tr 0.90)])] ; governor-param: >=0.90x parity gate for upgrade timing push
                    [aps? (and raw-power-spike? sp-ok?)]
                    [v0 (if (and aps? (not pre-timing-commit?))
                            (evaluate-perception-engagement fp tags eval-x eval-y
                                                            #:recent-contacts recent-contacts
                                                            #:ally-upgrades ally-upgrades
                                                            #:enemy-upgrades enemy-upgs
                                                            #:chokes chokes
                                                            #:allow-orbital-scan? (macro-tactical-intent-allow-orbital-scan? intent)
                                                            #:posture posture
                                                            #:timing-commit? #t
                                                            #:fog-reserve-val eff-fog-reserve
                                                            #:fog-upper-reserve-val (and off-base-push-init? eff-p80-fog-reserve)
                                                            #:fog-staleness fog-stale-fl
                                                            #:owm owm
                                                            #:off-base-push? off-base-push-init?
                                                            #:snowball-closeout? pro-snowball-finisher-base?
                                                            #:recent-ally-lost-4s squad-ally-lost-4s
                                                            #:recent-enemy-lost-4s squad-enemy-lost-4s
                                                            #:fog-sigma sigma-fog
                                                            #:neural-risk-weight pre-lam-risk
                                                            #:enemy-race erace)
                            pv0)])
               (hash-set! sim-memo-by-sid sid (vector frame 0 sim-memo-sig pv0 v0 aps?))
               (values pv0 v0 aps?))))
       (define pre-sim-trade-ratio (sim-verdict-trade-ratio pre-verdict0))
       (define sim-trade-ratio (sim-verdict-trade-ratio verdict0))
       (define p80-fog-push-block?
         (and off-base-push-init?
              (fl>= eff-p80-fog-reserve 150.0) ; governor-param: >=150.0 unseen P80 fog reserve required to gate push initiation
              (fl> p80-extra-overhang 50.0) ; physics: genuine P80 fog/bank overhang above P50 belief
              (or (fl< p80-believed-parity 0.85) ; pro-data: <0.85x OWM P80 fog parity blocks blind off-base push initiation
                  (fl< (sim-verdict-cvar-trade-ratio verdict0) 0.85)))) ; pro-data: <0.85x P80 CVaR trade ratio block
       ;; W65-P0-1 (#5188633): Never let un-backed WidowMineBurrowed stealth flags freeze a >=100-supply
       ;; detector/Scan-backed army (preserve full stealth gating for DT/Banshee/Ghost/Lurker or 0-det armies).
       (define ally-has-det-or-scan-backing?
         (or (macro-tactical-intent-allow-orbital-scan? intent)
             (for/or ([de (in-list (frame-perception-ally-detectors fp))])
               (define ds (if (fp-entry? de) (fp-entry-sym de) (rec-sym de)))
               (memq ds '(observer observer-siege-mode overseer overseer-siege-mode raven)))
             (for/or ([th (in-list (append (frame-perception-ally-completed-ths fp)
                                           (frame-perception-ally-ths fp)))])
               (define ths (if (fp-entry? th) (fp-entry-sym th) (rec-sym th)))
               (define thh (if (fp-entry? th) (fp-entry-unit th) th))
               (and (eq? ths 'orbital-command)
                    (or (not (hash? thh))
                        (fl>= (to-fl (or (hash-ref thh 'build-progress #f) (hash-ref thh 'progress 1.0)) 1.0) 0.999)))))) ; physics: >=99.9% completed Orbital Command
       (define only-widow-mine-stealth-near?
         (and (sim-verdict-blocked-by-stealth? verdict0)
              (let ([eg-st (frame-perception-enemy-all-grid fp)])
                (define-values (wm-found? non-wm-stealth?)
                  (for/fold ([wm? #f] [other? #f])
                            ([ee (in-list (append (fp-grid-query-radius eg-st eval-x eval-y SIM-ATTACK-RAY-HORIZON-TILES)
                                                  (fp-grid-query-radius eg-st cx cy SIM-ENGAGE-HORIZON-TILES)))])
                    (define es (fp-entry-sym ee))
                    (define uh (fp-entry-unit ee))
                    (define is-wm?
                      (or (eq? es 'widow-mine-burrowed)
                          (and (eq? es 'widow-mine)
                               (hash? uh)
                               (or (eq? (hash-ref uh 'burrowed #f) #t)
                                   (eq? (hash-ref uh 'is-burrowed #f) #t)))))
                    (define is-other-stealth?
                      (and (not is-wm?)
                           (not (hash-ref ENDGAME-NOISE-SYMS es #f))
                           (or (memq es '(dark-templar banshee ghost mothership
                                          lurker-burrowed lurker-mp-burrowed
                                          roach-burrowed infestor-burrowed))
                               (and (hash? uh)
                                    (or (eqv? (hash-ref uh 'cloak 0) 1)
                                        (eq? (hash-ref uh 'cloaked #f) #t)
                                        (eq? (hash-ref uh 'burrowed #f) #t)
                                        (eq? (hash-ref uh 'is-burrowed #f) #t))))))
                    (values (or wm? is-wm?) (or other? is-other-stealth?))))
                (and wm-found? (not non-wm-stealth?)))))
       (define eff-stealth-blocked?
         (and (sim-verdict-blocked-by-stealth? verdict0)
              (not (and ally-has-det-or-scan-backing?
                        (fl>= (flmax sup total-combat-sup) 100.0) ; pro-data: >=100-sup detector/Scan-backed army bypasses un-backed WidowMineBurrowed freeze
                        only-widow-mine-stealth-near?))))
       (define decisive-believed-lead?
         (and pre-decisive-lead?
              (fl>= sim-trade-ratio 1.15))) ; physics: combat-sim confirms >=1.15x favorable trade on lead push
       (define timing-go?
         (or (eq? posture 'cheese-commit)
             (and (not midgame-blind-push-caution?)
                  (not p80-fog-push-block?)
                  (or active-power-spike?
                      decisive-believed-lead?
                      cohesive-greed-punish?
                      (and (eq? sid 'main-army) prolonged-mined-out-silence?)
                      cohesive-midgame-timing?
                      (macro-tactical-intent-timing-attack-ready? intent)
                      local-vanguard-commit-mass?))))

       ;; Hoist unit-hash + OWM upgrade telemetry so 28-D Goal/IQL features z[12] and CVaR arbiter see true upgrade parity
       (define vis-ally-upg-sum
         (for/fold ([mu 0]) ([ae (in-list ents)])
           (define uh (fp-entry-unit ae))
           (if (hash? uh)
               (let ([a (hash-ref uh 'attack-upgrade-level 0)]
                     [d (hash-ref uh 'armor-upgrade-level 0)]
                     [s (hash-ref uh 'shield-upgrade-level 0)])
                 (max mu (+ (if (exact-integer? a) a 0)
                            (if (exact-integer? d) d 0)
                            (if (exact-integer? s) s 0))))
               mu)))
       (define vis-enemy-upg-sum
         (for/fold ([mu 0])
                   ([ee (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp) eval-x eval-y 28.0))]) ; physics: 28.0t engagement upgrade inspection ring
           (define uh (fp-entry-unit ee))
           (if (and (not (fp-entry-bldg? ee)) (fp-entry-combat? ee) (hash? uh))
               (let ([a (or (hash-ref uh 'attack-upgrade-level #f) (hash-ref uh 'atk-upg 0))]
                     [d (or (hash-ref uh 'armor-upgrade-level #f) (hash-ref uh 'arm-upg 0))]
                     [s (hash-ref uh 'shield-upgrade-level 0)])
                 (max mu (+ (if (exact-integer? a) a 0)
                            (if (exact-integer? d) d 0)
                            (if (exact-integer? s) s 0))))
               mu)))
       (define ally-combat-upg-cnt (max (count-combat-upgrades ally-upgrades) vis-ally-upg-sum))
       (define enemy-combat-upg-cnt (max (count-combat-upgrades enemy-upgs) vis-enemy-upg-sum))
       (define net-upg-deficit (max 0 (- enemy-combat-upg-cnt ally-combat-upg-cnt)))
       (define upg-deficit-parity-margin
         (if (>= net-upg-deficit 2) ; pro-data: >=2 net combat upgrade deficit shifts continuous CVaR breakeven margin
             (flmin 0.60 ; governor-param: cap upgrade-deficit parity surcharge at +0.60x
                    (fl* UPGRADE-DEFICIT-PARITY-MARGIN-PER-2 (fl* 0.5 (exact->inexact net-upg-deficit))))
             0.0))

       ;; Fixed-point Stochastic -> Neural evaluation incorporating two-point expected & CVaR combat-sim moments
       (define g-feats
         (make-belief-consistent-goal-features
          #:race my-race
          #:workers worker-cnt-fl
          #:ready-bases th-done-cnt
          #:ready-geysers gas-done-cnt
          #:sat-ratio sat-ratio-fl
          #:worker-cap-frac worker-cap-frac-fl
          #:avail-min avail-min-fl
          #:avail-gas avail-gas-fl
          #:min-rate-sec m-rate-sec-fl
          #:gas-rate-sec g-rate-sec-fl
          #:facility-drain-ratio fac-drain-fl
          #:open-slot-frac 0.25 ; governor-param: neutral open-slot prior in tactical squad evaluation
          #:our-bases our-base-cnt
          #:enemy-estimated-bases enemy-base-cnt
          #:cheese-window-rem cheese-rem-fl
          #:t2-ready t2-ready-fl
          #:t3-ready t3-ready-fl
          #:our-upgrade-count ally-combat-upg-cnt
          #:enemy-upgrade-count enemy-combat-upg-cnt
          #:enemy-air-share enemy-air-share-fl
          #:ally-aa-share ally-aa-share-fl
          #:requires-anti-air? (owm-tactical-context-requires-anti-air? owm-ctx)
          #:ally-army-supply (flmax sup total-combat-sup)
          #:supply-used sup-used-int
          #:ally-army-val squad-est-val
          #:visible-enemy-val eff-vis-for-feats
          #:believed-enemy-val contested-believed-val
          #:home-enemy-val home-e-val
          #:imminent-enemy-supply (owm-tactical-context-imminent-supply owm-ctx)
          #:own-workers-lost (and bilat-present? bilat-own-w-lost)
          #:enemy-workers-killed (and bilat-present? bilat-enemy-w-killed)
          #:own-army-lost (and bilat-present? bilat-own-army-lost)
          #:enemy-army-killed (and bilat-present? bilat-enemy-army-killed)
          #:own-resources-lost (and bilat-present? bilat-own-tot-lost)
          #:enemy-resources-lost (and bilat-present? bilat-enemy-tot-lost)
          #:rolling-60s-trade-ratio (and bilat-present? bilat-roll-60s-ratio)
          #:sim-commit-net-delta (sim-verdict-commit-net-delta verdict0)
          #:sim-retreat-net-delta (sim-verdict-retreat-net-delta verdict0)
          #:sim-cvar-net-delta (sim-verdict-cvar-net-delta verdict0)
          #:sim-survive-frac (sim-verdict-surviving-value-frac verdict0)
          #:sim-cvar-survive-frac (sim-verdict-cvar-survive-frac verdict0)
          #:sim-pre-shot-loss-frac (sim-verdict-first-contact-loss-frac verdict0)
          #:power-spike-active (if active-power-spike? 1.0 0.0)
          #:fog-staleness fog-stale-fl
          #:fog-sigma sigma-fog
          #:frame frame))
       (define goals (evaluate-goal-cortex g-feats))
       (define eff-goal-dir (or goal-directive (current-tactical-goal-directive)))
       (define iql-adv-vec
         (if (or skirmish-mode? (eq? sid 'recon-scout) is-harass-prong?)
             (flvector 0.0 0.0 0.0 0.0 0.0 0.0 0.0)
             (let ([gd-adv (and (eq? sid 'main-army)
                                (goal-directive? eff-goal-dir)
                                (goal-directive-iql-tactical-advantages eff-goal-dir))])
               (if (and (flvector? gd-adv) (= (flvector-length gd-adv) 7))
                   gd-adv
                   (evaluate-iql-tactical-advantages g-feats goals)))))
       (define g-push (goal-activations-push goals))
       (define g-hold (goal-activations-hold goals))
       (define g-ret  (goal-activations-retreat goals))
       (define g-swp  (goal-activations-sweep goals))
       (define tac-pi (goal-tactical-policy-probs goals))
       (define pi-push (flvector-ref tac-pi 0))
       (define pi-hold (flvector-ref tac-pi 1))
       (define pi-ret  (flvector-ref tac-pi 2))
       (define pi-swp  (flvector-ref tac-pi 3))
       (define pi-atk
         (if enemy-ths-cleared?
             (fl+ pi-push pi-swp)
             (fl+ pi-push (fl* 0.50 pi-swp))))
       (define lam-risk (goal-tactical-risk-weight goals))
       (define g-atk
         (if enemy-ths-cleared?
             (flmax g-push g-swp)
             (flmax g-push (fl* 0.50 g-swp)))) ; governor-param: sweep head activates fully once known enemy THs cleared
       (when (eq? sid 'main-army)
         (define tm-pi (hash-ref (squad-registry-tether-map reg) 0 #f))
         (when (hash? tm-pi)
           (hash-set! (squad-registry-tether-map reg) 0
                      (hash-set* tm-pi
                                 'tactical-policy-probs tac-pi
                                 'p80-fog-push-block? p80-fog-push-block?
                                 'p80-believed-parity p80-believed-parity))))

       ;; Continuous Critical-Mass Expedition Law vs Heavy Capital-Air / Entrenched Siege:
       ;; Scales required army supply smoothly over [80..145] with capital-ship count, mineral bank,
       ;; and neural risk weight `lambda_risk(d)` (capped by supply room `186 - workers`),
       ;; UNLESS risk-adjusted combat-sim already confirms >= 1.15x trade or total supply >= 170!
       (define critical-mass-army-sup
         (if heavy-capital-or-siege-turtle?
             (let* ([cap-scale (clamp-fl (fl/ (fl- enemy-cap-ships 5.0) 7.0) 0.0 1.0)] ; pro-data: 5..12 capital ships ramp
                    [bank-scale (clamp-fl (fl/ (fl- avail-min-fl 800.0) 1200.0) 0.0 1.0)] ; pro-data: 800..2000M mineral bank ramp
                    [risk-scale (fl+ 0.72 (fl* 0.28 lam-risk))] ; governor-param: neural drive modulates mass patience
                    [raw-crit (fl* (fl+ 80.0 (fl* 65.0 (flmax cap-scale bank-scale))) risk-scale)] ; pro-data: 80..145 army supply critical mass
                    [sup-ceiling (flmax 76.0 (fl- 186.0 worker-cnt-fl))]) ; physics: 200 max supply minus worker fleet
               (flmin sup-ceiling raw-crit))
             0.0))
       ;; Bellman reinforcement capacity check: holding standoff for critical mass is strictly valid when
       ;; combat production/tech, >=3 bases, >=600 bank, or in-flight reinforcements can grow the army (dN/dt > 0).
       ;; Decay to #f if ally-combat-sup fails to grow by >=2.0 supply over 672f (30s) OR on uncontested air superiority!
       (define cur-ally-combat-sup-t1 (flmax sup total-combat-sup))
       (define army-sup-stagnant-672f?
         (if (not (eq? sid 'main-army))
             #f
             (let* ([raw-hist (hash-ref v-sweep-ht 'army-sup-history '())]
                    [pruned (filter (lambda (p) (and (<= (car p) frame) (<= (- frame (car p)) 896))) raw-hist)]
                    [updated (cons (cons frame cur-ally-combat-sup-t1) pruned)])
               (hash-set! v-sweep-ht 'army-sup-history updated)
               (define ref-sample
                 (for/fold ([best #f]) ([p (in-list updated)])
                   (if (>= (- frame (car p)) ARMY-GROWTH-STAGNATION-FRAMES)
                       (if (or (not best) (> (car p) (car best))) p best)
                       best)))
               (and ref-sample
                    (fl< (fl- cur-ally-combat-sup-t1 (cdr ref-sample)) 2.0))))) ; physics: <2.0 supply growth over 672f (30s)
       (define-values (ally-air-ground-dps has-outranging-ag-air?)
         (for/fold ([adps 0.0] [outr? #f]) ([ae (in-list ents)])
           (if (not (fp-entry-air? ae))
               (values adps outr?)
               (let* ([asym (fp-entry-sym ae)]
                      [ap (lookup-sim-unit-profile asym)]
                      [gp (sim-unit-profile-gnd-period ap)]
                      [gd (cond
                            [(memq asym '(liberator liberator-ag)) 65.8] ; physics: Liberator AG Defender Mode 75/1.14 DPS
                            [(and (> (sim-unit-profile-gnd-hits ap) 0) (fl> gp 0.0))
                             (fl/ (fl* (exact->inexact (sim-unit-profile-gnd-hits ap))
                                       (fl+ (sim-unit-profile-gnd-base ap) (sim-unit-profile-gnd-bonus ap)))
                                  gp)]
                            [else 0.0])])
                 (values (fl+ adps gd)
                         (or outr? (memq asym '(liberator liberator-ag tempest brood-lord broodlord battlecruiser))))))))
       (define-values (vis-enemy-mob-aa-val vis-enemy-stat-aa-val)
         (let* ([eg-aa (frame-perception-enemy-all-grid fp)]
                [ev-aa (spatial-grid-entries eg-aa)])
           (for/fold ([mv 0.0] [sv 0.0]) ([i (in-range (spatial-grid-count eg-aa))])
             (define ee (vector-ref ev-aa i))
             (define es (fp-entry-sym ee))
             (define ep (lookup-sim-unit-profile es))
             (cond
               [(memq es '(missile-turret spore-crawler photon-cannon))
                (values mv (fl+ sv (flmax 75.0 (sim-unit-profile-value ep))))]
               [(and (eq? es 'bunker) (> (to-fl (and (hash? (fp-entry-unit ee)) (hash-ref (fp-entry-unit ee) 'cargo-space-taken 0)) 0.0) 0.0))
                (values (fl+ mv 150.0) sv)]
               [(and (not (fp-entry-bldg? ee)) (> (sim-unit-profile-air-hits ep) 0))
                (values (fl+ mv (flmax 50.0 (sim-unit-profile-value ep))) sv)]
               [else (values mv sv)]))))
       (define owm-enemy-mob-aa-val
         (if (opponent-world-model? owm)
             (for/fold ([mv 0.0]) ([rec (in-hash-values (opponent-world-model-known-units owm))])
               (define ep (lookup-sim-unit-profile (tracked-enemy-unit-type rec)))
               (if (> (sim-unit-profile-air-hits ep) 0)
                   (fl+ mv (flmax 50.0 (sim-unit-profile-value ep)))
                   mv))
             0.0))
       (define enemy-aa-val-t1
         (fl+ (flmax vis-enemy-mob-aa-val owm-enemy-mob-aa-val)
              (if has-outranging-ag-air? 0.0 vis-enemy-stat-aa-val)))
       (define uncontested-air-superiority?
         (and (eq? sid 'main-army)
              (fl>= cur-ally-combat-sup-t1 (fl* 2.0 (flmax 1.0 believed-enemy-front-sup))) ; pro-data: >=2.0x army supply over enemy
              (fl<= enemy-aa-val-t1 0.0) ; physics: 0 effective enemy anti-air value
              (fl> ally-air-ground-dps 0.0))) ; physics: positive allied air-to-ground DPS
       (define raw-can-reinforce-army?
         (or (pair? (frame-perception-ally-tech-bldgs fp))
             (pair? reinf-ents-now)
             (for/or ([pe (in-list (frame-perception-ally-prod-bldgs fp))])
               (define psym (if (fp-entry? pe) (fp-entry-sym pe) (rec-sym pe)))
               (not (memq psym '(command-center orbital-command planetary-fortress
                                 nexus hatchery lair hive unknown))))
             (>= our-base-cnt 3) ; pro-data: >=3 bases active macro economy
             (fl>= (fl+ avail-min-fl (fl* 2.0 avail-gas-fl)) 600.0))) ; pro-data: >=600 weighted bank
       (define can-reinforce-army?
         (and raw-can-reinforce-army?
              (not army-sup-stagnant-672f?)
              (not uncontested-air-superiority?)))
       (define prev-state (squad-record-state sq))
       (define turtle-schmitt-thresh
         (if (eq? prev-state 'commit) 1.08 1.18)) ; governor-param: 1.08 lower hold band vs 1.18 upper re-entry band
       (define local-vis-turtle-cnt
         (for/fold ([tc 0.0])
                   ([ee (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp)
                                                       eval-x eval-y 26.0))]) ; physics: 26.0t local outer-base defense ring
           (if (memq (fp-entry-sym ee)
                     '(siege-tank-sieged planetary-fortress photon-cannon spine-crawler bunker
                       shield-battery lurker-burrowed lurker-mp-burrowed colossus liberator-ag
                       tempest carrier battlecruiser brood-lord mothership))
               (fl+ tc 1.0)
               tc)))
       (define local-owm-turtle-cnt
         (if (not (opponent-world-model? owm))
             0.0
             (for/fold ([tc 0.0]) ([rec (in-hash-values (opponent-world-model-known-bldgs owm))])
               (if (and (memq (tracked-enemy-bldg-canon-type rec)
                              '(planetary-fortress photon-cannon spine-crawler bunker shield-battery))
                        (fl<= (dist2d (tracked-enemy-bldg-x rec) (tracked-enemy-bldg-y rec) eval-x eval-y) 26.0)) ; physics: 26.0t OWM fort ring
                   (fl+ tc 1.0)
                   tc))))
       (define local-eval-turtle-cnt (flmax local-vis-turtle-cnt local-owm-turtle-cnt))
       (define eval-has-outer-enemy-th?
         (or (for/or ([eth (in-list (frame-perception-enemy-ths fp))])
               (fl<= (dist2d (rec-x eth -999.0) (rec-y eth -999.0) eval-x eval-y) 12.0)) ; physics: <=12.0t actual outer enemy TownHall
             (and (opponent-world-model? owm)
                  (for/or ([rec (in-hash-values (opponent-world-model-known-bldgs owm))])
                    (and (memq (tracked-enemy-bldg-canon-type rec)
                               '(command-center orbital-command planetary-fortress nexus hatchery lair hive))
                         (fl<= (dist2d (tracked-enemy-bldg-x rec) (tracked-enemy-bldg-y rec) eval-x eval-y) 12.0)))))) ; physics: <=12.0t OWM outer TH
       (define raw-sub-critical-turtle?
         (and heavy-capital-or-siege-turtle?
              can-reinforce-army?
              (eq? sid 'main-army)
              (not local-vanguard-siege-breaker-mass?)
              (fl< local-vanguard-sup critical-mass-army-sup)))
       (when (eq? sid 'main-army)
         (hash-set! v-sweep-ht 'last-main-sim-trade-ratio sim-trade-ratio)
         (hash-set! v-sweep-ht 'sub-critical-turtle-active? raw-sub-critical-turtle?)
         (hash-set! v-sweep-ht 'enemy-main-pt (cons enemy-main-x enemy-main-y)))
       (define turtle-outer-base-bypass?
         (and raw-sub-critical-turtle?
              (not obj-in-own-terr?)
              eval-has-outer-enemy-th?
              (fl>= (dist2d eval-x eval-y enemy-main-x enemy-main-y) 24.0) ; physics: >=24.0t outer expansion outside enemy Main
              (fl< local-eval-turtle-cnt 3.0) ; pro-data: <3 local cannons/batteries/siege = lightly defended outer base
              (fl>= sim-trade-ratio 0.98) ; governor-param: >=0.98x local parity prevents suicide into capital fleet
              (fl>= local-vanguard-sup (flmax 36.0 (fl* 0.65 regroup-sup-floor))))) ; pro-data: >=36-sup vanguard punishes exposed outer base
       (define sub-critical-vs-heavy-turtle?
         (and raw-sub-critical-turtle?
              (not turtle-outer-base-bypass?)
              (fl< sim-trade-ratio turtle-schmitt-thresh)))

       (define dwell (- frame (squad-record-state-entered-frame sq)))
       (define standoff-r (sim-verdict-standoff-radius verdict0))
       (define raw-rec
         (if (and (eq? (sim-verdict-recommended-action verdict0) 'await-detector)
                  (not eff-stealth-blocked?))
             (if (fl>= sim-trade-ratio 0.85) 'commit 'standoff) ; governor-param: >=100-sup detector/Scan-backed army bypasses un-backed mine await-detector freeze
             (sim-verdict-recommended-action verdict0)))

       (define schmitt-atk-bias
         (cond
           [(eq? prev-state 'commit) GOAL-SCHMITT-HYSTERESIS]
           [(eq? prev-state 'retreat) (fl- 0.0 GOAL-SCHMITT-HYSTERESIS)]
           [else 0.0]))
       (define schmitt-ret-bias
         (if (eq? prev-state 'retreat) GOAL-SCHMITT-HYSTERESIS 0.0))

       ;; Law 1: Allow retreat inside own-terr? during outnumbered outer-base siege, outnumbered defend-rush,
       ;; or AA-outgunned harass; NEVER when a genuinely winning/equal combat army defends near an own TH (<=18t)!
       (define enemy-dist
         (flmin vanguard-enemy-dist
                (if near-e
                    (dist2d cx cy (fp-entry-x near-e) (fp-entry-y near-e))
                    (dist2d cx cy eval-x eval-y))))
       (define def-local-val-parity
         (if (fl> local-contact-val 0.0)
             (fl/ (flmax 1.0 raw-squad-val) local-contact-val)
             9.9)) ; physics: 9.9 sentinel when 0 local enemy value
       (define dist-to-stage-anchor
         (dist2d cx cy (car stage-anchor) (cdr stage-anchor)))
       (define pure-weaponless-caster-squad?
         (and (pair? ents)
              (for/and ([ee (in-list ents)])
                (define s (fp-entry-sym ee))
                (define p (lookup-sim-unit-profile s))
                (define uh (fp-entry-unit ee))
                (or (and (zero? (sim-unit-profile-gnd-hits p))
                         (zero? (sim-unit-profile-air-hits p)))
                    (and (eq? s 'high-templar)
                         (fl< (if (hash? uh) (to-fl (hash-ref uh 'energy 0.0) 0.0) 0.0) 75.0)))))) ; physics: <75e spent HT lacks Psi Storm
       ;; W59-P0-1C: Pooled 28.0t allied combat value parity suppresses 'main-army OWN_TERR_RETREAT oscillation
       ;; when nearby home-defense / reinforce-staging allies already achieve >=0.85x vs local contacts.
       (define (ally-combat-val-within-28t px py)
         (for/fold ([av 0.0])
                   ([ae (in-list (fp-grid-query-radius (frame-perception-ally-all-grid fp) px py 28.0))]) ; physics: 28.0t pooled allied combat support radius
           (define asym (fp-entry-sym ae))
           (cond
             [(or (recon-only-entry? ae)
                  (hash-ref SQUAD-EXCLUDED-SYMS asym #f)
                  (hash-ref DETECTOR-OR-SUPPORT-SYMS asym #f)
                  (hash-ref ARMY-SUPPORT-NON-COMBAT-SYMS asym #f)
                  (memq asym '(scv probe drone drone-burrowed)))
              av]
             [(fp-entry-bldg? ae)
              (if (memq asym '(planetary-fortress photon-cannon spine-crawler bunker))
                  (fl+ av (sim-unit-profile-value (lookup-sim-unit-profile asym)))
                  av)]
             [(fp-entry-combat? ae)
              (fl+ av (sim-unit-profile-value (lookup-sim-unit-profile asym)))]
             [else av])))
       (define pooled-ally-val-28t
         (if (and (eq? sid 'main-army) own-terr? (fl> local-contact-val 0.0))
             (flmax raw-squad-val
                    (ally-combat-val-within-28t eval-x eval-y)
                    (if (fl<= (dist2d cx cy eval-x eval-y) 28.0) ; physics: <=28.0t combat locus includes nearby squad allies
                        (ally-combat-val-within-28t cx cy)
                        0.0))
             raw-squad-val))
       (define pooled-28t-val-parity
         (if (fl> local-contact-val 0.0)
             (fl/ (flmax 1.0 pooled-ally-val-28t) local-contact-val)
             9.9)) ; physics: 9.9 sentinel when 0 local enemy value
       ;; W72-P0-3.1A: Outer-Expansion Abandon & Regroup on friendly outer bases (grounded-th-cnt >= 3,
       ;; >26.0t from Main/Natural core, local parity < 0.72, 4s loss ratio > 1.55x, >= 40% surviving army).
       (define outer-base-negative-slope-breakoff?
         (and (memq sid '(main-army home-defense))
              (not skirmish-mode?)
              (not (memq posture '(cheese-build cheese-commit)))
              (not last-th-existential-breach?)
              (not core-main-th-breached-10t?)
              (not core-th-critically-breached?)
              (not last-stand-breach?)
              (not main-nat-core-breach?)
              (>= grounded-th-cnt 3) ; pro-data: >=3 grounded TownHalls permits abandoning besieged outer 3rd/4th base
              (or own-terr? obj-in-own-terr? home-breach?)
              (fl> (dist2d eval-x eval-y (car home-xy) (cdr home-xy)) 26.0) ; pro-data: >26.0t outside Main core
              (fl> (dist2d eval-x eval-y (car nat-spine-xy) (cdr nat-spine-xy)) 26.0) ; pro-data: >26.0t outside Natural core
              (>= (length ents) 3) ; pro-data: >=3 combat units required for cohesive cohort breakoff
              (fl>= (fl/ (flmax 1.0 raw-squad-val)
                         (flmax 1.0 (fl+ raw-squad-val squad-total-lost-4s)))
                    0.40) ; pro-data: >=40% army still alive required for outer-base breakoff save
              (fl< (flmin def-local-val-parity sim-trade-ratio) 0.72) ; pro-data: <0.72x local parity on losing outer base
              (fl>= squad-ally-lost-4s 150.0) ; physics: >=150v real 4s combat loss floor
              (fl> squad-ally-lost-4s (fl* 1.55 (flmax 1.0 squad-enemy-lost-4s))))) ; pro-data: >1.55x 4s allied-to-enemy loss ratio
       (define core-main-nat-th-hp-below-50pct?
         (and home-breach?
              (for/or ([th (in-list grounded-ally-ths-pre)])
                (define tx0 (rec-x th (car home-xy)))
                (define ty0 (rec-y th (cdr home-xy)))
                (define uh (rec-hash th))
                (and (or (fl<= (dist2d tx0 ty0 (car home-xy) (cdr home-xy)) 24.0) ; physics: <=24.0t Main base TownHall core
                         (fl<= (dist2d tx0 ty0 (car nat-spine-xy) (cdr nat-spine-xy)) 20.0)) ; physics: <=20.0t Natural base TownHall core
                     (hash? uh)
                     (fl< (th-hp-shield-frac th) 0.50) ; pro-data: <50% core town hall emergency
                     (fp-active-enemy-combat-within? fp tx0 ty0 18.0))))) ; physics: <=18.0t active enemy attacking core TownHall
       (define main-own-terr-pooled-winning?
         (and (eq? sid 'main-army)
              own-terr?
              (not outer-base-negative-slope-breakoff?)
              (not skirmish-mode?)
              (not pure-weaponless-caster-squad?)
              (not eff-stealth-blocked?)
              (fl> local-vis-enemy-val 0.0)
              (fl>= pooled-28t-val-parity 0.85))) ; governor-param: >=0.85x pooled 28.0t allied combat value suppresses OWN_TERR_RETREAT oscillation
       (define near-own-active-th-18t?
         (and (not skirmish-mode?)
              (not is-harass-prong?)
              (pair? base-pts)
              (fl<= (min-dist-to-own-bases cx cy) 18.0))) ; physics: <=18.0t own active TownHall defense/rally perimeter
       (define own-base-winning-or-equal?
         (and near-own-active-th-18t?
              (not outer-base-negative-slope-breakoff?)
              (not pure-weaponless-caster-squad?)
              (not eff-stealth-blocked?)
              (or (fl<= local-vis-enemy-threat-sup 0.0) ; physics: 0 visible local combat threat (rallying near own base)
                  (and (fl>= sim-trade-ratio 0.85) ; governor-param: >=0.85x equal/winning trade near own active base
                       (fl>= (flmax sup local-vanguard-sup)
                             (fl* 0.80 local-vis-enemy-threat-sup))) ; physics: >=0.80x local supply parity near own active base
                  (and home-breach?
                       (not outer-siege-regroup?)
                       (not home-def-trickle-muster-hold?)
                       (or (and (not (eq? sid 'home-defense))
                                (not (eq? posture 'defend-rush))) ; preserve W47-1e split AA peel for non-defend-rush main-army
                           (and (fl>= sim-trade-ratio DEFEND-OUTNUMBERED-ENTER-PARITY) ; W54-P0-2A: never block retreat when outnumbered <0.68x
                                (fl>= def-local-val-parity DEFEND-OUTNUMBERED-ENTER-PARITY)))
                       (fl>= pooled-siege-parity 0.85))))) ; governor-param: >=0.85x pooled allied base defense wins split AA peel
       (define global-army-dom-base?
         (and (eq? sid 'main-army)
              (not skirmish-mode?)
              (not pure-weaponless-caster-squad?)
              (not eff-stealth-blocked?)
              (fl>= total-combat-sup 40.0) ; pro-data: >=40.0 standing combat supply dominant macro army
              (fl>= global-believed-parity DOMINANT-ARMY-NO-RETREAT-PARITY)))
       (define can-retreat-here?
         (or outer-base-negative-slope-breakoff?
             (and (not own-base-winning-or-equal?)
                  (not main-own-terr-pooled-winning?)
                  (not (and global-army-dom-base?
                            (or own-terr?
                                (fl>= local-vanguard-sup (flmax 32.0 (fl* 1.50 local-vis-enemy-threat-sup)))))) ; W52-P0-3 (#5186444): suppress false retreat when >=2.5x dominant
                  (or (not own-terr?)
                      (and (not last-th-existential-breach?)
                           (> grounded-th-cnt 1) ; physics: multi-base retreat behind an intact inner base requires >=2 grounded THs
                           (memq sid '(home-defense main-army))
                           (fl< (flmin sim-trade-ratio def-local-val-parity)
                                (if (or core-main-th-breached-10t?
                                        last-stand-breach?
                                        (not (or (eq? sid 'home-defense) (eq? posture 'defend-rush))))
                                    DEFEND-MULTIBASE-CORE-RETREAT-PARITY
                                    DEFEND-OUTNUMBERED-ENTER-PARITY))) ; W54/W55/W57-P0-2: universal <0.55x multi-base main-army disengage regardless of posture
                      (and outer-siege-regroup?
                           (not last-stand-breach?)
                           (fl> dist-to-stage-anchor 11.0)) ; physics: >11.0t forward of rearward Main/Nat staging pocket
                      (and is-harass-prong? harass-threat-outranges-or-outguns?)))))

       (define energized-oracle-harass?
         (and is-harass-prong?
              pure-weaponless-caster-squad?
              (not harass-threat-outranges-or-outguns?)
              (for/or ([ee (in-list ents)])
                (define uh (fp-entry-unit ee))
                (and (eq? (fp-entry-sym ee) 'oracle)
                     (fl>= (if (hash? uh) (to-fl (hash-ref uh 'energy 0.0) 0.0) 0.0) 35.0))))) ; physics: >=35e Pulsar Beam raid energy

       (define winning-sweep-force-commit?
         (and (or winning-endgame-sweep-active? late-zero-mobile-closeout?)
              (memq sid '(main-army harass-prong-a harass-prong-b))
              (not home-breach?)
              (not pure-weaponless-caster-squad?)))

       ;; Weaponless Caster & Await-Detector Dual-Threshold Schmitt Hysteresis (`enter <= 11.0t`, `exit >= 16.0t`, `>= 64f` dwell)
       (define caster-or-stealth-gated?
         (and (not energized-oracle-harass?)
              (or pure-weaponless-caster-squad?
                  (eq? raw-rec 'await-detector))))
       (define caster-retreat-latched?
         (if (not caster-or-stealth-gated?)
             #f
             (let* ([ck (cons 'caster-retreat-latch sid)]
                    [cfk (cons 'caster-latch-frame sid)]
                    [prev-cl? (eq? (hash-ref v-sweep-ht ck #f) #t)]
                    [prev-clf (hash-ref v-sweep-ht cfk -9999)]
                    [next-cl?
                     (if prev-cl?
                         (not (and (fl>= vanguard-enemy-dist CASTER-RETREAT-EXIT-DIST)
                                   (>= (- frame prev-clf) HARASS-MODE-MIN-DWELL-FRAMES)))
                         (fl<= vanguard-enemy-dist CASTER-RETREAT-ENTER-DIST))])
               (unless (eq? next-cl? prev-cl?)
                 (hash-set! v-sweep-ht ck next-cl?)
                 (hash-set! v-sweep-ht cfk frame))
               next-cl?)))

       (define pre-spike-window?
         (and (eq? sid 'main-army)
              imminent-spike-eta
              (fl> imminent-spike-eta 0.0)
              (fl<= imminent-spike-eta PRE-SPIKE-HOLD-MAX-ETA-SEC)
              (fl< home-thr-est PRE-SPIKE-HOLD-MAX-HOME-THR)
              (not home-breach?)
              (not obj-in-own-terr?)
              (not skirmish-mode?)
              (not (eq? posture 'cheese-commit))
              (not enemy-ths-cleared?)
              (not active-combat-contact?)
              (< sup-used-int 180))) ; pro-data: <180 supply Bellman pre-spike option window (<=18s ETA)

       ;; Rolling Attrition Circuit-Breaker: when bleeding >=750 own resources in 60s at <0.55x trade ratio
       ;; without home breach, halt forward drip-feed commits into 'retreat/'stage regroup unless >=1.35x!
       (define attrition-circuit-breaker?
         (and attrition-bleeding-global?
              (memq sid '(main-army harass-prong-a harass-prong-b))
              (not obj-in-own-terr?)
              (not (eq? posture 'cheese-commit))
              (not enemy-ths-cleared?)
              (< sup-used-int 185) ; pro-data: <185 supply regroups bleeding army instead of drip-feeding
              (fl< sim-trade-ratio ATTRITION-BREAKER-RELEASE-RATIO)))

       (define air-corner-hunter-commit?
         (and (or (and (eq? sid 'harass-prong-a) air-hunter-prong-target-xy)
                  (and (eq? sid 'main-army) pure-flyer-main-air-target-xy))
              (not harass-threat-outranges-or-outguns?)
              (for/and ([ee (in-list ents)]) (fp-entry-air? ee))))

       ;; Shared squad cohesion & ground-ratio metrics (reused by Anti-Tank, Anti-PF, and Anti-Deathball guards)
       (define-values (db-coh-10t-sup db-tot-combat-sup db-gnd-combat-sup)
         (for/fold ([in10 0.0] [tot 0.0] [gnd 0.0]) ([ae (in-list ents)])
           (define asym (fp-entry-sym ae))
           (if (or (hash-ref DETECTOR-OR-SUPPORT-SYMS asym #f)
                   (hash-ref ARMY-SUPPORT-NON-COMBAT-SYMS asym #f))
               (values in10 tot gnd)
               (let ([usup (flmax 0.5 (fp-entry-sup ae))]
                     [d-c (dist2d (fp-entry-x ae) (fp-entry-y ae) cx cy)])
                 (values (if (fl<= d-c DEATHBALL-COHESION-RADIUS) (fl+ in10 usup) in10)
                         (fl+ tot usup)
                         (if (fp-entry-air? ae) gnd (fl+ gnd usup)))))))
       (define sq-cohesion-10t-frac
         (if (fl> db-tot-combat-sup 0.0) (fl/ db-coh-10t-sup db-tot-combat-sup) 1.0))
       (define sq-ground-army?
         (and (fl> db-tot-combat-sup 0.0)
              (fl>= db-gnd-combat-sup (fl* 0.50 db-tot-combat-sup)))) ; physics: >=50% ground combat supply
       (define sq-cohesive-surround?
         (and (fl>= sq-cohesion-10t-frac DEATHBALL-MIN-COHESION-FRAC) ; governor-param: >=55% supply clustered within 10t
              (fl<= sp80 (flmax cohere-r 12.0)))) ; physics: <=max(cohere-r, 12.0t) concave surround, never single-file trickle

       ;; W48-OPEN-4B, W48-OPEN-2, W51-P0-2 & W53-P0-3: Anti-Tank-Line (#5185911/#5185904/#5186374) & Anti-Cannon-Wall Suicide Guards
       (define eval-vis-sieged-tanks
         (let* ([eg-st (frame-perception-enemy-all-grid fp)]
                [ev-st (spatial-grid-entries eg-st)]
                [en-st (spatial-grid-count eg-st)])
           (define-values (c-obj c-cx c-vg)
             (for/fold ([co 0] [cc 0] [cv 0]) ([i (in-range en-st)])
               (define ee (vector-ref ev-st i))
               (if (eq? (fp-entry-sym ee) 'siege-tank-sieged)
                   (let ([ex (fp-entry-x ee)] [ey (fp-entry-y ee)])
                     (define d-obj (let ([dx (fl- ex eval-x)] [dy (fl- ey eval-y)]) (fl+ (fl* dx dx) (fl* dy dy))))
                     (define d-cx  (let ([dx (fl- ex cx)] [dy (fl- ey cy)]) (fl+ (fl* dx dx) (fl* dy dy))))
                     (define d-vg  (let ([dx (fl- ex sq-vx)] [dy (fl- ey sq-vy)]) (fl+ (fl* dx dx) (fl* dy dy))))
                     (values (if (fl<= d-obj 256.0) (+ co 1) co) ; physics: 16.0^2 entrenched Tank-line radius at eval-xy
                             (if (fl<= d-cx 324.0) (+ cc 1) cc)  ; physics: 18.0^2 Tank-line approach radius at squad centroid
                             (if (fl<= d-vg 256.0) (+ cv 1) cv))) ; physics: 16.0^2 Tank-line approach radius at vanguard
                   (values co cc cv))))
           (max c-obj c-cx c-vg)))
       (define-values (sq-true-tank-sb-val sq-own-tank-val sq-energized-viper-cnt)
         (for/fold ([sbv 0.0] [tv 0.0] [evc 0]) ([ae (in-list ents)])
           (define asym (fp-entry-sym ae))
           (define uh (fp-entry-unit ae))
           (define is-sb? (hash-ref TRUE-TANK-SIEGE-BREAKER-SYMS asym #f))
           (define is-tk? (not (not (memq asym '(siege-tank siege-tank-sieged)))))
           (define is-ev?
             (and (eq? asym 'viper)
                  (or (not (hash? uh))
                      (not (hash-has-key? uh 'energy))
                      (fl>= (to-fl (hash-ref uh 'energy 0.0) 0.0) 75.0)))) ; physics: >=75.0e Viper Abduct/BlindingCloud ready
           (if (or is-sb? is-tk? is-ev?)
               (let ([uv (sim-unit-profile-value (lookup-sim-unit-profile asym))])
                 (values (if is-sb? (fl+ sbv uv) sbv)
                         (if is-tk? (fl+ tv uv) tv)
                         (if is-ev? (+ evc 1) evc)))
               (values sbv tv evc))))
       ;; W50-P1-4: Identify Tank-backed squads so TvT Tank lines hold 'stage at 14.5t pre-siege line
       ;; instead of snapping into 'retreat at <=13.5t and unsieging/churning (#5186369).
       (define sq-own-tank-backed?
         (and (fl> sq-own-tank-val 0.0)
              (fl>= sq-own-tank-val (fl* 0.12 (flmax 1.0 raw-squad-val))))) ; governor-param: >=12% Siege Tank value marks Tank-backed line
       (define sq-has-air-or-siege-breaker-dom?
         (fl>= sq-true-tank-sb-val (fl* 0.45 (flmax 1.0 raw-squad-val)))) ; governor-param: >=45% true >=9t siege-breaker dominance
       ;; W53-P0-3: Only true >=9t siege-breakers (>=25% value) or cast-ready Vipers break >=3 Sieged Tanks;
       ;; short-range Roach/Hydra/Queen/Ling/Bane cohorts must hold >=15.5t / redirect or wait for >=1.45x cohesive surround!
       (define sq-has-true-tank-sb?
         (or (fl>= sq-true-tank-sb-val (fl* 0.25 (flmax 1.0 raw-squad-val))) ; governor-param: >=25% true >=9t siege-breaker share
             (>= sq-energized-viper-cnt 1))) ; pro-data: >=1 cast-ready Viper (Abduct/BlindingCloud) unlocks anti-Tank engage
       (define sq-overwhelming-tank-surround?
         (and sq-cohesive-surround?
              (or (fl>= sim-trade-ratio 1.45) ; governor-param: >=1.45x sim trade-ratio cohesive concave surround
                  (and (eq? raw-rec 'commit)
                       (fl>= (sim-verdict-surviving-value-frac verdict0) 0.55) ; physics: >=55% surviving value after wiping Tank line
                       (fl>= raw-squad-val (fl* 1.85 (flmax 1.0 local-vis-enemy-val))))))) ; governor-param: >=1.85x local value surround crushes unsupported Tanks
       (define-values (sq-own-tank-min-enemy-dist sq-own-tank-vis-sieged-18t sq-own-tank-vis-enemy-val-18t)
         (if (not sq-own-tank-backed?)
             (values 999.0 0 0.0)
             (let ()
               (define txs '()) (define tys '())
               (define mnx 1e9) (define mxx -1e9) (define mny 1e9) (define mxy -1e9)
               (for ([ae (in-list ents)]
                     #:when (memq (fp-entry-sym ae) '(siege-tank siege-tank-sieged)))
                 (define tx (fp-entry-x ae)) (define ty (fp-entry-y ae))
                 (set! txs (cons tx txs)) (set! tys (cons ty tys))
                 (when (fl< tx mnx) (set! mnx tx)) (when (fl> tx mxx) (set! mxx tx))
                 (when (fl< ty mny) (set! mny ty)) (when (fl> ty mxy) (set! mxy ty)))
               (define tn (length txs))
               (if (= tn 0)
                   (values 999.0 0 0.0)
                   (let ([txfv (make-flvector tn 0.0)]
                         [tyfv (make-flvector tn 0.0)]
                         [eg-tk (frame-perception-enemy-all-grid fp)])
                     (for ([i (in-range tn)] [x (in-list txs)] [y (in-list tys)])
                       (flvector-set! txfv i x)
                       (flvector-set! tyfv i y))
                     (define ev-tk (spatial-grid-entries eg-tk))
                     (define en-tk (spatial-grid-count eg-tk))
                     (define bx0 (fl- mnx 18.0)) (define bx1 (fl+ mxx 18.0)) ; physics: 18.0t Tank threat check
                     (define by0 (fl- mny 18.0)) (define by1 (fl+ mxy 18.0))
                     (for/fold ([md 999.0] [st-cnt 0] [eval-sum 0.0]) ([i (in-range en-tk)])
                       (define ee (vector-ref ev-tk i))
                       (if (and (not (fp-entry-bldg? ee)) (fp-entry-combat? ee))
                           (let ([ex (fp-entry-x ee)] [ey (fp-entry-y ee)])
                             (if (and (fl>= ex bx0) (fl<= ex bx1) (fl>= ey by0) (fl<= ey by1))
                                 (let ([min-d2
                                        (for/fold ([d2m 999999.0]) ([ti (in-range tn)])
                                          (define dx (fl- ex (flvector-ref txfv ti)))
                                          (if (fl<= (flabs dx) 18.0)
                                              (let ([dy (fl- ey (flvector-ref tyfv ti))])
                                                (if (fl<= (flabs dy) 18.0)
                                                    (flmin d2m (fl+ (fl* dx dx) (fl* dy dy)))
                                                    d2m))
                                              d2m))])
                                   (if (fl<= min-d2 324.0) ; physics: 18.0^2 = 324.0
                                       (values (flmin md (flsqrt min-d2))
                                               (if (eq? (fp-entry-sym ee) 'siege-tank-sieged) (+ st-cnt 1) st-cnt)
                                               (fl+ eval-sum (sim-unit-profile-value (lookup-sim-unit-profile (fp-entry-sym ee)))))
                                       (values md st-cnt eval-sum)))
                                 (values md st-cnt eval-sum)))
                           (values md st-cnt eval-sum))))))))
       (define late-tank-leapfrog-dom?
         (and sq-own-tank-backed?
              (>= frame TVT-LATE-CLOSEOUT-START-FRAME)
              (fl>= (flmax sup total-combat-sup) TVT-LATE-CLOSEOUT-MIN-SUPPLY)
              (or (fl>= global-believed-parity TVT-LATE-CLOSEOUT-MIN-PARITY)
                  (and (fl>= local-vis-enemy-threat-sup 16.0) ; pro-data: >=16.0 engaged visible enemy supply trusts >=1.65x parity
                       (fl>= def-local-val-parity 1.65))) ; governor-param: >=1.65x decisive visible battlefield parity
              (or (fl<= local-vis-enemy-val 0.0)
                  (fl>= def-local-val-parity TVT-LATE-CLOSEOUT-MIN-PARITY))))
       (define raw-tank-line-suicide?
         (and (memq sid '(main-army home-defense harass-prong-a harass-prong-b))
              (not skirmish-mode?)
              (not last-stand-breach?)
              (not core-th-critically-breached?)
              (not enemy-ths-cleared?)
              (or (and (not sq-own-tank-backed?)
                       (>= eval-vis-sieged-tanks 3) ; pro-data: >=3 visible Sieged Tanks block short-range ground feed
                       (not sq-has-true-tank-sb?)
                       (not sq-overwhelming-tank-surround?))
                  (and sq-own-tank-backed?
                       (not late-tank-leapfrog-dom?)
                       (not sq-has-air-or-siege-breaker-dom?)
                       (or (and (not obj-in-own-terr?)
                                (not own-base-winning-or-equal?)
                                (>= eval-vis-sieged-tanks 5) ; pro-data: >=5 visible Sieged Tanks within 16.0t stages Tank line
                                (fl< sim-trade-ratio 0.90)) ; governor-param: <0.90x local parity stages friendly Tank line
                           (and (eq? sid 'main-army)
                                (>= (max eval-vis-sieged-tanks sq-own-tank-vis-sieged-18t) 1) ; physics: >=1 enemy Sieged Tank holds pre-siege line
                                (fl>= sq-own-tank-min-enemy-dist 5.5) ; physics: >=5.5t Bio screen clearance from friendly Tanks
                                (memq raw-rec '(retreat standoff))
                                (or (fl>= sim-trade-ratio 0.50) ; governor-param: >=0.50x trade holds Tank line instead of unsiege-retreat
                                    (and (fl> sq-own-tank-vis-enemy-val-18t 0.0)
                                         (fl>= raw-squad-val (fl* 0.85 sq-own-tank-vis-enemy-val-18t)))))))))) ; governor-param: >=0.85x value parity holds line

       (define eval-vis-static-wall-cnt
         (for/sum ([ee (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp)
                                                      eval-x eval-y 12.0))]) ; physics: 12.0t static-defense wall cluster radius
           (if (memq (fp-entry-sym ee) '(photon-cannon planetary-fortress spine-crawler)) 1 0)))
       (define eval-owm-static-wall-cnt
         (if (not (opponent-world-model? owm))
             0
             (for/sum ([rec (in-hash-values (opponent-world-model-known-bldgs owm))])
               (if (and (memq (tracked-enemy-bldg-canon-type rec)
                              '(photon-cannon planetary-fortress spine-crawler))
                        (fl<= (dist2d (tracked-enemy-bldg-x rec) (tracked-enemy-bldg-y rec) eval-x eval-y) 12.0)) ; physics: 12.0t OWM wall
                   1 0))))
       (define eval-static-wall-cnt (max eval-vis-static-wall-cnt eval-owm-static-wall-cnt))
       (define-values (sq-ling-cnt sq-non-ling-combat-cnt sq-has-ling-siege-breaker?)
         (for/fold ([lc 0] [nlc 0] [sb? #f]) ([ae (in-list ents)])
           (define asym (fp-entry-sym ae))
           (cond
             [(eq? asym 'zergling) (values (+ lc 1) nlc sb?)]
             [(memq asym '(ravager brood-lord broodlord baneling lurker lurker-mp lurker-burrowed lurker-mp-burrowed ultralisk))
              (values lc (+ nlc 1) #t)]
             [(or (hash-ref DETECTOR-OR-SUPPORT-SYMS asym #f)
                  (hash-ref ARMY-SUPPORT-NON-COMBAT-SYMS asym #f))
              (values lc nlc sb?)]
             [else (values lc (+ nlc 1) sb?)])))
       (define pure-melee-ling-squad?
         (and (> sq-ling-cnt 0)
              (not sq-has-ling-siege-breaker?)
              (or (= sq-non-ling-combat-cnt 0)
                  (fl>= (fl/ (exact->inexact sq-ling-cnt)
                             (exact->inexact (+ sq-ling-cnt sq-non-ling-combat-cnt)))
                        0.85)))) ; pro-data: >=85% pure melee Zergling wave without siege-breakers
       (define raw-ling-cannon-wall-suicide?
         (and (memq sid '(main-army harass-prong-a harass-prong-b))
              (not skirmish-mode?)
              (not obj-in-own-terr?)
              (not own-base-winning-or-equal?)
              (not enemy-ths-cleared?)
              pure-melee-ling-squad?
              (>= eval-static-wall-cnt 4) ; pro-data: >=4 PhotonCannons/PlanetaryFortresses/SpineCrawlers within 12.0t
              (fl< sim-trade-ratio 1.25))) ; governor-param: <1.25x parity forbids melee Zergling charge into dense static wall

       ;; W49-OPEN-1, W51-P0-2 & W53-P0-3: Generalized Anti-Planetary-Fortress Suicide Guard (#5186380/#5186464/#5186744/#5186449)
       ;; (1) Pure melee light cohorts (Zergling/Baneling/Zealot) lacking siege/heavy anti-armor backing
       ;;     must NOT charge >=1 Planetary Fortress within 12.0t unless parity >= 1.60x.
       ;; (2) ALL ground cohorts lacking >=25% true >=9t siege-breakers (Ravager/Lurker/BroodLord/Viper/SiegeTank/Tempest/Colossus/Disruptor/Immortal)
       ;;     must NOT feed into an SCV-repaired (>=2 nearby SCVs) or healthy (>50% HP) visible Planetary Fortress
       ;;     within 12..15t unless cohesive surround with parity >= 1.50x -> hold >=10.5t standoff OR redirect!
       (define-values (eval-vis-pf-cnt eval-vis-repaired-or-healthy-pf?)
         (let* ([eg-pf0 (frame-perception-enemy-all-grid fp)]
                [ev-pf0 (spatial-grid-entries eg-pf0)]
                [en-pf0 (spatial-grid-count eg-pf0)])
           (define-values (c-obj c-cx c-vg hard?)
             (for/fold ([co 0] [cc 0] [cv 0] [hd? #f]) ([i (in-range en-pf0)])
               (define ee (vector-ref ev-pf0 i))
               (if (eq? (fp-entry-sym ee) 'planetary-fortress)
                   (let* ([ex (fp-entry-x ee)]
                          [ey (fp-entry-y ee)]
                          [in-obj? (let ([dx (fl- ex eval-x)] [dy (fl- ey eval-y)]) (fl<= (fl+ (fl* dx dx) (fl* dy dy)) 144.0))] ; physics: 12.0^2 PF zone at eval-xy
                          [in-cx?  (let ([dx (fl- ex cx)] [dy (fl- ey cy)]) (fl<= (fl+ (fl* dx dx) (fl* dy dy)) 225.0))] ; physics: 15.0^2 PF approach at centroid
                          [in-vg?  (let ([dx (fl- ex sq-vx)] [dy (fl- ey sq-vy)]) (fl<= (fl+ (fl* dx dx) (fl* dy dy)) 169.0))]) ; physics: 13.0^2 PF approach at vanguard
                     (if (or in-obj? in-cx? in-vg?)
                         (let* ([uh (fp-entry-unit ee)]
                                [prog (if (hash? uh) (to-fl (hash-ref uh 'build-progress 1.0) 1.0) 1.0)]
                                [hp (if (hash? uh) (to-fl (hash-ref uh 'hp 1500.0) 1500.0) 1500.0)]
                                [mhp (flmax 1.0 (if (hash? uh) (to-fl (hash-ref uh 'max-hp 1500.0) 1500.0) 1500.0))]
                                [near-scv-cnt
                                 (for/sum ([se (in-list (fp-grid-query-radius eg-pf0 ex ey 8.0))]) ; physics: 8.0t SCV repair perimeter around PF
                                   (if (eq? (fp-entry-sym se) 'scv) 1 0))]
                                [this-hard?
                                 (and (fl>= prog 0.99) ; physics: completed Planetary Fortress
                                      (or (>= near-scv-cnt 2) ; physics: >=2 repairing SCVs sustain PF
                                          (fl> hp (fl* 0.50 mhp))))]) ; physics: >50% HP healthy PF
                           (values (if in-obj? (+ co 1) co)
                                   (if in-cx? (+ cc 1) cc)
                                   (if in-vg? (+ cv 1) cv)
                                   (or hd? this-hard?)))
                         (values co cc cv hd?)))
                   (values co cc cv hd?))))
           (values (max c-obj c-cx c-vg) hard?)))
       (define eval-owm-pf-cnt
         (if (not (opponent-world-model? owm))
             0
             (for/sum ([rec (in-hash-values (opponent-world-model-known-bldgs owm))])
               (if (and (eq? (tracked-enemy-bldg-canon-type rec) 'planetary-fortress)
                        (fl<= (dist2d (tracked-enemy-bldg-x rec) (tracked-enemy-bldg-y rec) eval-x eval-y) 12.0)) ; physics: 12.0t OWM PF scan
                   1 0))))
       (define eval-pf-cnt (max eval-vis-pf-cnt eval-owm-pf-cnt))
       (define-values (pf-melee-light-sup pf-anti-armor-sup pf-siege-breaker-sup pf-gnd-combat-sup pf-combat-sup
                                           pf-local-artillery-val)
         (for/fold ([mls 0.0] [aas 0.0] [sbs 0.0] [gs 0.0] [cs 0.0] [art 0.0]) ([ae (in-list ents)])
           (define asym (fp-entry-sym ae))
           (define usup (flmax 0.5 (fp-entry-sup ae))) ; physics: >=0.5 minimum unit supply quantum
           (define is-gnd? (not (fp-entry-air? ae)))
           (define is-sb9? (hash-ref TRUE-PF-SIEGE-BREAKER-SYMS asym #f))
           (define next-art
             (if (and eval-vis-repaired-or-healthy-pf? is-sb9?
                      (fl<= (dist2d (fp-entry-x ae) (fp-entry-y ae) sq-vx sq-vy)
                            WAVE-MUSTER-COHESION-RADIUS))
                 (let ([p (lookup-sim-unit-profile asym)])
                   (if (and (positive? (sim-unit-profile-gnd-hits p))
                            (fl> (sim-unit-profile-gnd-range p) 7.0)) ; physics: PF range with Hi-Sec Auto Tracking
                       (fl+ art (sim-unit-profile-value p))
                       art))
                 art))
           (cond
             [(or (hash-ref DETECTOR-OR-SUPPORT-SYMS asym #f)
                  (hash-ref ARMY-SUPPORT-NON-COMBAT-SYMS asym #f))
              (values mls aas sbs gs cs art)]
             [(memq asym '(zergling baneling zealot))
              (values (fl+ mls usup) aas sbs (if is-gnd? (fl+ gs usup) gs) (fl+ cs usup) next-art)]
             [(memq asym '(ravager roach lurker lurker-mp lurker-burrowed lurker-mp-burrowed
                           brood-lord broodlord ultralisk immortal colossus disruptor tempest
                           carrier void-ray siege-tank siege-tank-sieged marauder thor thor-ap
                           liberator liberator-ag battlecruiser))
              (values mls (fl+ aas usup) (if is-sb9? (fl+ sbs usup) sbs) (if is-gnd? (fl+ gs usup) gs) (fl+ cs usup) next-art)]
             [else
              (values mls aas (if is-sb9? (fl+ sbs usup) sbs) (if is-gnd? (fl+ gs usup) gs) (fl+ cs usup) next-art)])))
       (define melee-light-pf-cohort?
         (and (fl> pf-melee-light-sup 0.0)
              (fl>= pf-melee-light-sup (fl* 0.70 (flmax 1.0 pf-combat-sup))) ; pro-data: >=70% melee light (Ling/Bane/Zealot) supply
              (fl< pf-anti-armor-sup (flmax 6.0 (fl* 0.25 (flmax 1.0 pf-combat-sup)))))) ; pro-data: lacks >=6.0 sup / >=25% anti-armor backing
       (define ground-no-siege-pf-cohort?
         (and (fl> pf-combat-sup 0.0)
              (fl>= pf-gnd-combat-sup (fl* 0.50 pf-combat-sup)) ; physics: >=50% ground combat cohort
              (< sq-energized-viper-cnt 1) ; pro-data: cast-ready Viper support unlocks PF approach
              (fl< pf-siege-breaker-sup (fl* 0.25 (flmax 1.0 pf-combat-sup))))) ; governor-param: <25% true >=9t siege-breaker share
       (define raw-pf-melee-suicide?
         (and (memq sid '(main-army home-defense harass-prong-a harass-prong-b))
              (not skirmish-mode?)
              (not last-stand-breach?)
              (not core-th-critically-breached?)
              (not enemy-ths-cleared?)
              (or (and melee-light-pf-cohort?
                       (>= eval-pf-cnt 1) ; physics: >=1 Planetary Fortress within 12.0t of target
                       (fl< sim-trade-ratio 1.60)) ; governor-param: <1.60x overwhelming parity forbids melee light charge into PF splash
                  (and ground-no-siege-pf-cohort?
                       eval-vis-repaired-or-healthy-pf?
                       (not (and (fl>= sim-trade-ratio 1.50) ; governor-param: >=1.50x cohesive surround required without >=9t siege-breakers
                                 sq-cohesive-surround?))))))

       (define alt-undefended-base-xy
         (and (not (eq? sid 'home-defense))
              (or raw-tank-line-suicide? raw-ling-cannon-wall-suicide? raw-pf-melee-suicide?)
              (let* ([eg-pf (frame-perception-enemy-all-grid fp)]
                     [point-heavy-fortified?
                      (lambda (px py)
                        (define vt
                          (for/sum ([ee (in-list (fp-grid-query-radius eg-pf px py 16.0))]) ; physics: 16.0t Tank-line scan
                            (if (eq? (fp-entry-sym ee) 'siege-tank-sieged) 1 0)))
                        (define vpf
                          (for/sum ([ee (in-list (fp-grid-query-radius eg-pf px py 12.0))]) ; physics: 12.0t PF scan
                            (if (eq? (fp-entry-sym ee) 'planetary-fortress) 1 0)))
                        (define opf
                          (if (not (opponent-world-model? owm))
                              0
                              (for/sum ([rec (in-hash-values (opponent-world-model-known-bldgs owm))])
                                (if (and (eq? (tracked-enemy-bldg-canon-type rec) 'planetary-fortress)
                                         (fl<= (dist2d (tracked-enemy-bldg-x rec) (tracked-enemy-bldg-y rec) px py) 12.0)) ; physics: 12.0t OWM PF scan
                                    1 0))))
                        (define vs
                          (for/sum ([ee (in-list (fp-grid-query-radius eg-pf px py 12.0))]) ; physics: 12.0t static wall scan
                            (if (memq (fp-entry-sym ee) '(photon-cannon planetary-fortress spine-crawler)) 1 0)))
                        (define os
                          (if (not (opponent-world-model? owm))
                              0
                              (for/sum ([rec (in-hash-values (opponent-world-model-known-bldgs owm))])
                                (if (and (memq (tracked-enemy-bldg-canon-type rec)
                                               '(photon-cannon planetary-fortress spine-crawler))
                                         (fl<= (dist2d (tracked-enemy-bldg-x rec) (tracked-enemy-bldg-y rec) px py) 12.0)) ; physics: 12.0t OWM scan
                                    1 0))))
                        (or (>= vt 3)
                            (>= (max vs os) 3)
                            (and raw-pf-melee-suicide? (>= (max vpf opf) 1))))] ; pro-data: >=1 PF blocks PF-redirect target
                     [exposed-worker-pts
                      (if (not raw-pf-melee-suicide?)
                          '()
                          (let ([ev-pf (spatial-grid-entries eg-pf)])
                            (for/fold ([acc '()]) ([i (in-range (spatial-grid-count eg-pf))])
                              (define ee (vector-ref ev-pf i))
                              (if (memq (fp-entry-sym ee) '(scv probe drone drone-burrowed))
                                  (let ([wx (fp-entry-x ee)] [wy (fp-entry-y ee)])
                                    (if (>= (for/sum ([we (in-list (fp-grid-query-radius eg-pf wx wy 8.0))]) ; physics: 8.0t worker cluster
                                              (if (memq (fp-entry-sym we) '(scv probe drone drone-burrowed)) 1 0))
                                            3) ; pro-data: >=3 exposed enemy workers marks viable runby target
                                        (cons (cons wx wy) acc)
                                        acc))
                                  acc))))]
                     [raw-cands
                      (dedup-sweep-pts
                       (append
                        (for/list ([eth (in-list eths)])
                          (cons (rec-x eth enemy-main-x) (rec-y eth enemy-main-y)))
                        owm-confirmed-th-pts
                        exposed-worker-pts))]
                     [min-seg-clear
                      (if raw-tank-line-suicide? 12.5 8.5)] ; physics: 12.5t Sieged Tank corridor clearance vs 8.5t Cannon/PF static-defense clearance
                     [seg-clears-fort?
                      (lambda (px py)
                        (define sdx (fl- px cx))
                        (define sdy (fl- py cy))
                        (define sl2 (fl+ (fl* sdx sdx) (fl* sdy sdy)))
                        (if (fl<= sl2 1.0) ; physics: 1.0t^2 degenerate segment guard
                            (fl>= (dist2d px py eval-x eval-y) min-seg-clear)
                            (let* ([t0 (fl/ (fl+ (fl* (fl- eval-x cx) sdx) (fl* (fl- eval-y cy) sdy)) sl2)]
                                   [tc (clamp-fl t0 0.0 1.0)] ; physics: [0,1] closest point along approach segment
                                   [qx (fl+ cx (fl* tc sdx))]
                                   [qy (fl+ cy (fl* tc sdy))])
                              (fl>= (dist2d qx qy eval-x eval-y) min-seg-clear))))]
                     [safe-cands
                      (filter (lambda (pt)
                                (define px (car pt))
                                (define py (cdr pt))
                                (and (fl>= (dist2d px py eval-x eval-y) 20.0) ; physics: >=20.0t distinct flank/outer base
                                     (seg-clears-fort? px py)
                                     (not (pad-cleared-in-reg? px py))
                                     (not (point-heavy-fortified? px py))))
                              raw-cands)])
                (and (pair? safe-cands)
                     (argmin (lambda (pt) (dist2d cx cy (car pt) (cdr pt))) safe-cands)))))

       (define econ-lead-hold-margin?
         (and econ-lead-squad-scope?
              (fl< sim-trade-ratio ECON-LEAD-MIN-DIVE-TRADE-RATIO)))
       (define fortified-redirect-xy
         (and (not pre-spike-window?)
              (not econ-lead-hold-margin?)
              (not attrition-circuit-breaker?)
              (fl<= vanguard-enemy-dist 28.0) ; physics: <=28.0t approaching fortified line redirects to confirmed undefended enemy base
              (or (and raw-tank-line-suicide?
                       (not (and sq-own-tank-backed? (< eval-vis-sieged-tanks 5))) ; physics: 1..4 Tank pre-siege line holds standoff rather than redirecting
                       (fl> vanguard-enemy-dist 9.0)) ; physics: >9.0t clear of close bio/melee brawl redirects cleanly
                  (and (or raw-ling-cannon-wall-suicide? raw-pf-melee-suicide?)
                       (fl> vanguard-enemy-dist 9.0))) ; physics: >9.0t outside Cannon/PF range redirects to unprotected runby
              alt-undefended-base-xy))
       (define caster-disabled-siege-commit-bonus?
         (and (eq? sid 'main-army)
              (not skirmish-mode?)
              (not outer-base-negative-slope-breakoff?)
              (>= disabled-siege-anchor-cnt-global 2) ; pro-data: >=2 Clouded/Abducted/Matrixed/EMP'd enemy siege/capital anchors unlock immediate commit
              (fl>= (flmax sim-trade-ratio def-local-val-parity) 0.58))) ; governor-param: >=0.58x baseline parity floor before disabled-siege breach
       (define tank-line-suicide-hold?
         (and raw-tank-line-suicide?
              (not fortified-redirect-xy)
              (not caster-disabled-siege-commit-bonus?)))
       (define ling-cannon-wall-hold?
         (and raw-ling-cannon-wall-suicide? (not fortified-redirect-xy)))
       (define pf-melee-suicide-hold?
         (and raw-pf-melee-suicide? (not fortified-redirect-xy)))

       ;; Compare confirmed kills with lost value over the rolling
       ;; six-second window before latching an emergency withdrawal.
       (define early-wipe-disengage-active?
         (if (not (and (memq sid '(main-army home-defense)) (not skirmish-mode?)))
             #f
             (let* ([trk-k (cons 'combat-loss-6s sid)]
                    [latch-k (cons 'early-wipe-disengage-until sid)]
                    [prev-trk (hash-ref v-sweep-ht trk-k #f)]
                    [prev-ally-ht (if (vector? prev-trk) (vector-ref prev-trk 0) #f)]
                    [prev-enemy-ht (if (vector? prev-trk) (vector-ref prev-trk 1) #f)]
                    [prev-events (if (vector? prev-trk) (vector-ref prev-trk 2) '())]
                    [prev-vhist (if (vector? prev-trk) (vector-ref prev-trk 3) '())]
                    [prev-in-fight? (and (vector? prev-trk) (>= (vector-length prev-trk) 5) (eq? (vector-ref prev-trk 4) #t))]
                    [cur-ally-ht (make-hasheqv)]
                    [cur-combat-val
                     (for/fold ([cv 0.0]) ([ae (in-list (force loss-roster))])
                       (define uval (sim-unit-profile-value (lookup-sim-unit-profile (fp-entry-sym ae))))
                       (hash-set! cur-ally-ht (fp-entry-tag ae) uval)
                       (fl+ cv uval))]
                    [cur-enemy-ht (force contacts-at-fights)])
               (define in-fight-6s? (or active-combat-contact? (fl<= vanguard-enemy-dist 22.0))) ; physics: 22.0t active engagement attribution band
               (define wipe-eligible-prev-state?
                 (or (eq? prev-state 'commit)
                     (and (eq? sid 'home-defense)
                          (memq prev-state '(stage regroup)))
                     (and (eq? sid 'main-army)
                          (eq? posture 'defend-rush)
                          (memq prev-state '(stage regroup)))))
               ;; The first exchange can land while the squad is still
               ;; staging. Record both sides of that trade. Only eligible
               ;; states may start the emergency withdrawal below.
               (define-values (step-my-lost step-e-killed)
                 (if (and (hash? prev-ally-ht) prev-in-fight? in-fight-6s?
                          (or wipe-eligible-prev-state? (eq? prev-state 'stage)))
                     (let* ([ml (for/fold ([s 0.0]) ([(utag uval) (in-hash prev-ally-ht)])
                                  (if (not (fp-ally-unit-by-tag fp utag)) (fl+ s uval) s))]
                            [tag-ek (if (hash? prev-enemy-ht)
                                        (for/fold ([s 0.0]) ([(etag erec) (in-hash prev-enemy-ht)])
                                          (if (and (contact-health-local? erec) (local-kill? etag))
                                              (fl+ s (contact-health-value erec))
                                              s))
                                        0.0)])
                       (values ml tag-ek))
                     (values 0.0 0.0)))
               (define events-pruned
                 (filter (lambda (ev)
                           (define dt (- frame (vector-ref ev 0)))
                           (and (>= dt 0) (<= dt EARLY-WIPE-WINDOW-FRAMES)))
                         (if (or (fl> step-my-lost 0.0) (fl> step-e-killed 0.0))
                             (cons (vector frame step-my-lost step-e-killed) prev-events)
                             prev-events)))
               (define vhist-pruned
                 (filter (lambda (hv)
                           (define dt (- frame (car hv)))
                           (and (>= dt 0) (<= dt EARLY-WIPE-WINDOW-FRAMES)))
                         (cons (cons frame cur-combat-val) prev-vhist)))
               (define-values (lost-6s killed-6s)
                 (for/fold ([ml 0.0] [ek 0.0]) ([ev (in-list events-pruned)])
                   (values (fl+ ml (vector-ref ev 1)) (fl+ ek (vector-ref ev 2)))))
               (define start-val-6s
                 (for/fold ([mv (fl+ cur-combat-val lost-6s)]) ([hv (in-list vhist-pruned)])
                   (flmax mv (cdr hv))))
               (define loss-frac-6s (fl/ lost-6s (flmax 1.0 start-val-6s)))
               (define exchange-6s (fl/ killed-6s (flmax 1.0 lost-6s)))
               (define own-sieged-tank-cnt
                 (for/fold ([c 0]) ([ae (in-list ents)])
                   (if (eq? (fp-entry-sym ae) 'siege-tank-sieged) (+ c 1) c)))
               (define local-e-val-6s
                 (for/fold ([ev 0.0]) ([(_etag erec) (in-hash cur-enemy-ht)])
                   (fl+ ev (contact-health-value erec))))
               (define dominant-siege-line?
                 (and (>= own-sieged-tank-cnt 3) ; physics: >=3 anchored friendly Sieged Tanks hold firing line
                      (fl>= cur-combat-val (fl* 2.0 (flmax 1.0 local-e-val-6s))))) ; physics: >=2.0x remaining army value over local enemies
               (define th-breach-forbids-early-wipe?
                 (or last-th-existential-breach?
                     (and core-main-th-breached-10t?
                          (fl>= def-local-val-parity DEFEND-MULTIBASE-CORE-RETREAT-PARITY))))
               (define newly-triggered?
                 (and wipe-eligible-prev-state?
                      (not th-breach-forbids-early-wipe?)
                      (not winning-sweep-force-commit?)
                      (not dominant-siege-line?)
                      (fl>= start-val-6s EARLY-WIPE-MIN-START-VAL)
                      (fl>= loss-frac-6s EARLY-WIPE-LOSS-FRAC)
                      (fl< exchange-6s EARLY-WIPE-MAX-EXCHANGE)))
               (when newly-triggered?
                 (hash-set! v-sweep-ht latch-k (+ frame EARLY-WIPE-DISENGAGE-HYST-FRAMES)))
               (hash-set! v-sweep-ht trk-k
                          (vector cur-ally-ht
                                  cur-enemy-ht
                                  (if newly-triggered? '() events-pruned)
                                  vhist-pruned
                                  in-fight-6s?))
               (and (not last-th-existential-breach?)
                    (<= frame (hash-ref v-sweep-ht latch-k -9999))))))

       ;; W54-P0-2A & W55-P0-2A (#5186458): Outnumbered home-defense / defend-rush retreat & OWN_BASE_RETREAT dwell clamp
       ;; Suppress retreat ONLY on true last-TH existential breach (<=1 grounded TH & enemy <=10t).
       ;; With >=2 grounded THs: outer-base <0.68x OR Main-proximity <0.55x retreats cleanly behind an intact base
       ;; and exits 'retreat -> 'stage once arriving <=10t of muster with zero lethal fire OR after <=8.0s (180f) dwell,
       ;; or re-commits cleanly once pooled parity recovers >=0.72x!
       (define base-def-retreat-anchor
         (or covered-rear
             (compute-rear-muster-behind-intact-base (or siege-locus-xy (cons eval-x eval-y)))))
       (define defend-outnumbered-disengage?
         (let* ([latch-k (cons 'defend-outnumbered-retreat sid)]
                [prev-latched? (eq? (hash-ref v-sweep-ht latch-k #f) #t)]
                [core-breach-near-main? (or core-main-th-breached-10t? last-stand-breach?)]
                [defensive-posture-or-hd? (or (eq? sid 'home-defense) (eq? posture 'defend-rush))]
                [eff-enter-parity
                 (if (or core-breach-near-main? (not defensive-posture-or-hd?))
                     DEFEND-MULTIBASE-CORE-RETREAT-PARITY
                     DEFEND-OUTNUMBERED-ENTER-PARITY)]
                [in-scope?
                 (and (memq sid '(home-defense main-army))
                      ;; W57-P0-2 & W58-P0-3A: Universal <0.55x outnumbered 'main-army disengage on >=2 grounded THs regardless of posture!
                      ;; W59-P0-1C: Suppress 'main-army own-terr retreat when pooled allied combat value within 28.0t is >=0.85x.
                      (not main-own-terr-pooled-winning?)
                      (not skirmish-mode?)
                      (not (eq? posture 'cheese-commit))
                      (> grounded-th-cnt 1) ; physics: retreating behind an intact inner base requires >=2 grounded TownHalls
                      (not last-th-existential-breach?)
                      (or (not core-breach-near-main?)
                          (fl>= raw-squad-val EARLY-WIPE-MIN-START-VAL)
                          (>= grounded-th-cnt 3)) ; pro-data: >=3 bases or >=400v squad musters behind intact base instead of feeding wipes
                      (not winning-sweep-force-commit?)
                      (not fortified-redirect-xy)
                      (or (eq? sid 'main-army) ; W58-P0-3A: leased home-defense workers never block 'main-army disengage
                          (not hd-has-leased-workers?))
                      (fl>= local-vis-enemy-threat-sup 6.0) ; pro-data: >=6.0 enemy combat supply (ignore 1..2 unit scout harass)
                      (fl>= local-vis-enemy-val 300.0))] ; physics: >=300 enemy value real attack force
                [near-threat?
                 (if defensive-posture-or-hd?
                     (or active-combat-contact?
                         (fl<= enemy-dist 24.0) ; physics: <=24.0t active defensive engagement band
                         (fl<= vanguard-enemy-dist 24.0))
                     (or active-combat-contact?
                         (fl<= vanguard-enemy-dist 18.0)))] ; physics: <=18.0t active combat contact band for non-defend-rush 'main-army
                [outnumbered-enter?
                 (and (fl< def-local-val-parity eff-enter-parity)
                      (or (fl< def-local-val-parity 0.48) ; governor-param: <0.48x raw value deficit overrides optimistic combat-sim veto
                          (fl< sim-trade-ratio (if (or core-breach-near-main? (not defensive-posture-or-hd?)) 0.72 0.85))))] ; governor-param: <0.55x universal/Main-breach or <0.68x hd/defend-rush parity
                [pooled-restored?
                 (or main-own-terr-pooled-winning?
                     (and defensive-posture-or-hd?
                          home-breach?
                          (pair? siege-locus-xy)
                          (fl>= pooled-siege-parity DEFEND-OUTNUMBERED-EXIT-PARITY))
                     (fl>= def-local-val-parity DEFEND-OUTNUMBERED-EXIT-PARITY))]
                [enter?
                 (and in-scope?
                      near-threat?
                      (not pooled-restored?)
                      (not (and (eq? sid 'home-defense)
                                home-def-trickle-muster-hold?
                                (not (eq? prev-state 'commit))
                                (fl< raw-squad-val EARLY-WIPE-MIN-START-VAL))) ; preserve W47-1a lone <400v 'regroup muster
                      outnumbered-enter?)]
                [stay?
                 (and prev-latched?
                      in-scope?
                      (not core-breach-blocks-retreat-latch?)
                      (or (not core-breach-near-main?)
                          (fl< def-local-val-parity DEFEND-MULTIBASE-CORE-RETREAT-PARITY)) ; W55-P0-2A: >=0.55x Main defense breaks stale outer-base latch
                      (or near-threat? (fl<= enemy-dist 28.0)) ; physics: <=28.0t hysteresis clearance before re-engaging
                      (not pooled-restored?))]
                [active? (or enter? stay?)])
           (hash-set! v-sweep-ht latch-k active?)
           active?))
       (define def-retreat-dwell-capped?
         (and (eq? prev-state 'retreat)
              (>= dwell OWN-BASE-RETREAT-MAX-DWELL-FRAMES)))
       (define def-at-base-muster-10t?
         (fl<= (dist2d cx cy (car base-def-retreat-anchor) (cdr base-def-retreat-anchor)) 10.0)) ; physics: <=10.0t arrival at initial muster anchor
       (define def-close-enemy-14t?
         (or (fl<= vanguard-enemy-dist 14.0) ; physics: <=14.0t close enemy fire while at muster
             (fl<= enemy-dist 14.0)))
       (define def-retreat-anchor
         (if (and defend-outnumbered-disengage?
                  def-at-base-muster-10t?
                  def-close-enemy-14t?
                  (> grounded-th-cnt 1) ; physics: >=2 grounded THs shifts rear muster behind intact inner Main TH
                  (not def-retreat-dwell-capped?))
             (let* ([t-xy (or siege-locus-xy (cons eval-x eval-y))]
                    [tx0 (car t-xy)] [ty0 (cdr t-xy)]
                    [cand-ths (if (pair? live-th-pts) live-th-pts base-pts)]
                    [d-home-t (dist2d (car home-xy) (cdr home-xy) tx0 ty0)]
                    [inner-th
                     (cond
                       [(and (fl>= d-home-t 14.0) ; physics: prefer intact Main TH >=14.0t clear of close threat
                             (fl> (dist2d cx cy (car home-xy) (cdr home-xy)) 10.0))
                        home-xy]
                       [(pair? cand-ths)
                        (argmax (lambda (bp) (dist2d (car bp) (cdr bp) tx0 ty0)) cand-ths)]
                       [else home-xy])]
                    [bx (car inner-th)] [by (cdr inner-th)]
                    [vx (fl- bx tx0)] [vy (fl- by ty0)]
                    [vd (flmax 1.0 (flsqrt (fl+ (fl* vx vx) (fl* vy vy))))])
               (cons (clamp-fl (fl+ bx (fl* 6.0 (fl/ vx vd))) 8.0 248.0) ; physics: 6.0t rear-of-inner-TH muster pocket
                     (clamp-fl (fl+ by (fl* 6.0 (fl/ vy vd))) 8.0 248.0)))
             base-def-retreat-anchor))
       (define def-at-muster-10t?
         (fl<= (dist2d cx cy (car def-retreat-anchor) (cdr def-retreat-anchor)) 10.0)) ; physics: <=10.0t arrival at intact inner muster anchor
       (define def-under-lethal-fire?
         (or (and active-combat-contact?
                  (fl<= vanguard-enemy-dist 14.0)) ; physics: <=14.0t close enemy fire requires continuing pullback
             (and def-at-base-muster-10t?
                  def-close-enemy-14t?)))
       (define defend-outnumbered-next-state
         (if (or (and def-at-muster-10t? (not def-under-lethal-fire?))
                 def-retreat-dwell-capped?)
             'stage
             'retreat))

       (define enemy-terran-mech-or-biotank?
         (and (or (memq erace '(Terran terran))
                  (>= eval-vis-sieged-tanks 1))
              (or (fl>= enemy-siege-cnt 1.0) ; pro-data: >=1 siege/mech anchor in OWM/visible army
                  (>= eval-vis-sieged-tanks 1)
                  (for/or ([ee (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp) eval-x eval-y 26.0))]) ; physics: 26.0t Terran Mech/Bio-Tank scan
                    (memq (fp-entry-sym ee) '(siege-tank siege-tank-sieged thor thor-ap hellbat liberator liberator-ag cyclone))))))

       (define global-army-dom-2.5x?
         (and global-army-dom-base?
              (not early-wipe-disengage-active?)
              (not defend-outnumbered-disengage?)))

       ;; Universal All-Race Pre-Contact <=18.0t Diameter Muster Gate (Protoss, Zerg, Terran)
       (define precontact-lead-target-dist
         (for/fold ([md 999.0]) ([ae (in-list ents)])
           (define asym (fp-entry-sym ae))
           (if (or (hash-ref DETECTOR-OR-SUPPORT-SYMS asym #f)
                   (hash-ref ARMY-SUPPORT-NON-COMBAT-SYMS asym #f))
               md
               (flmin md (dist2d (fp-entry-x ae) (fp-entry-y ae) eval-x eval-y)))))
       (define precontact-approach-band?
         (and (fl> vanguard-enemy-dist PRECONTACT-COHESION-MIN-DIST)
              (or (fl<= vanguard-enemy-dist PRECONTACT-COHESION-MAX-DIST)
                  (and (fl>= precontact-lead-target-dist PRECONTACT-COHESION-TARGET-MIN-DIST)
                       (fl<= precontact-lead-target-dist PRECONTACT-COHESION-MAX-DIST)))))
       (define-values (precontact-cohesion-hold? precontact-cohesion-anchor)
         (let* ([precontact-eligible?
                 (and (eq? sid 'main-army)
                      (not skirmish-mode?)
                      (not last-th-existential-breach?)
                      (not core-main-th-breached-10t?)
                      (not winning-endgame-sweep-active?)
                      (not winning-sweep-force-commit?)
                      (not zero-army-endgame-cleanup?)
                      (not early-wipe-disengage-active?)
                      (not defend-outnumbered-disengage?)
                      (not (eq? posture 'cheese-commit))
                      (fl>= sup PRECONTACT-COHESION-MIN-SUPPLY)
                      precontact-approach-band?)]
                [raw-spread-anchor
                 (and precontact-eligible?
                      (let ([c-combat
                             (filter (lambda (ae)
                                       (define asym (fp-entry-sym ae))
                                       (and (not (hash-ref DETECTOR-OR-SUPPORT-SYMS asym #f))
                                            (not (hash-ref ARMY-SUPPORT-NON-COMBAT-SYMS asym #f))))
                                     ents)])
                        (and (>= (length c-combat) 4) ; pro-data: >=4 combat units required for cohort median spread
                             (let* ([xs (sort (map fp-entry-x c-combat) fl<)]
                                    [ys (sort (map fp-entry-y c-combat) fl<)]
                                    [nc (length c-combat)]
                                    [mid (quotient nc 2)]
                                    [med-x (if (odd? nc)
                                               (list-ref xs mid)
                                               (fl* 0.5 (fl+ (list-ref xs (sub1 mid)) (list-ref xs mid))))]
                                    [med-y (if (odd? nc)
                                               (list-ref ys mid)
                                               (fl* 0.5 (fl+ (list-ref ys (sub1 mid)) (list-ref ys mid))))]
                                    [dists (sort (map (lambda (ae) (dist2d (fp-entry-x ae) (fp-entry-y ae) med-x med-y)) c-combat) fl<)]
                                    [p80-idx (min (sub1 nc) (inexact->exact (floor (* 0.80 (exact->inexact nc)))))] ; physics: p80 spread around cohort median
                                    [p80-d (list-ref dists p80-idx)])
                               (and (fl> p80-d PRECONTACT-COHESION-MAX-P80-RADIUS)
                                    (cons med-x med-y))))))]
                [timeout-until (hash-ref v-sweep-ht 'precontact-coh-timeout-until -9999)]
                [siege-rel-until (hash-ref v-sweep-ht 'siege-regroup-timeout-until -9999)]
                [hold-since (hash-ref v-sweep-ht 'precontact-coh-hold-since #f)])
           (cond
             [(not (eq? sid 'main-army))
              (values #f #f)]
             [(not raw-spread-anchor)
              (hash-remove! v-sweep-ht 'precontact-coh-hold-since)
              (values #f #f)]
             [(or (<= frame timeout-until) (<= frame siege-rel-until))
              (values #f #f)]
             [else
              (define eff-since
                (if (and (exact-integer? hold-since) (<= hold-since frame) (<= (- frame hold-since) 160)) ; governor-param: 160f stale-timer reset guard
                    hold-since
                    (begin
                      (hash-set! v-sweep-ht 'precontact-coh-hold-since frame)
                      frame)))
              (if (>= (- frame eff-since) PRECONTACT-COHESION-MAX-WAIT-FRAMES)
                  (begin
                    (hash-remove! v-sweep-ht 'precontact-coh-hold-since)
                    (hash-set! v-sweep-ht 'precontact-coh-timeout-until
                               (+ frame PRECONTACT-COHESION-RELEASE-COOLDOWN-FRAMES))
                    (values #f #f))
                  (values #t raw-spread-anchor))])))
       (define precontact-coh-timed-out?
         (and (eq? sid 'main-army)
              (<= frame (hash-ref v-sweep-ht 'precontact-coh-timeout-until -9999))))
       (when (eq? sid 'main-army)
         (define tm0 (hash-ref (squad-registry-tether-map reg) 0 #f))
         (when (hash? tm0)
           (hash-set! (squad-registry-tether-map reg) 0
                      (hash-set tm0 'precontact-coh-timed-out? precontact-coh-timed-out?))))

       ;; Splash deathball detection & fragmented (<0.55 cohesion within 10t) pre-contact muster invariant (part of Hard Gate G6)
       (define-values (db-enemy-tech-sup db-enemy-tot-sup db-enemy-tot-val)
         (let ([eg-db (frame-perception-enemy-all-grid fp)]
               [seen-db (make-hasheqv)])
           (define (scan-db! sx sy acc-ts acc-as acc-av)
             (for/fold ([ts acc-ts] [as acc-as] [av acc-av])
                       ([ee (in-list (fp-grid-query-radius eg-db sx sy 24.0))]) ; physics: 24.0t deathball engagement cluster radius
               (define etag (fp-entry-tag ee))
               (define esym (fp-entry-sym ee))
               (if (or (hash-has-key? seen-db etag)
                       (fp-entry-bldg? ee)
                       (not (fp-entry-combat? ee))
                       (entry-is-hallucination? ee))
                   (values ts as av)
                   (let ([esup (flmax 0.5 (fp-entry-sup ee))]
                         [eval0 (sim-unit-profile-value (lookup-sim-unit-profile esym))])
                     (hash-set! seen-db etag #t)
                     (values (if (hash-ref DEATHBALL-SPLASH-TECH-SYMS esym #f) (fl+ ts esup) ts)
                             (fl+ as esup)
                             (fl+ av eval0))))))
           (let-values ([(ts1 as1 av1) (scan-db! eval-x eval-y 0.0 0.0 0.0)])
             (if active-combat-contact?
                 (scan-db! cx cy ts1 as1 av1)
                 (values ts1 as1 av1)))))
       (define enemy-splash-deathball-present?
         (or (fl>= db-enemy-tech-sup 10.0) ; pro-data: >=10.0 supply pure splash/tech core (e.g. 2 Colossi / 3 Immortals / 4 Tanks)
             (and (fl>= db-enemy-tech-sup DEATHBALL-TECH-SUP-MIN)
                  (fl>= db-enemy-tot-sup DEATHBALL-TOTAL-ENEMY-SUP-MIN))))
       (void db-enemy-tot-val)
       (define deathball-fragmented-cohesion-hold?
         (and (eq? sid 'main-army)
              (not skirmish-mode?)
              (not core-main-th-breached-10t?)
              (not enemy-ths-cleared?)
              (not winning-sweep-force-commit?)
              (not (eq? posture 'cheese-commit))
              (not fortified-redirect-xy)
              (not precontact-coh-timed-out?)
              (not (<= frame (hash-ref v-sweep-ht 'siege-regroup-timeout-until -9999)))
              (fl< def-local-val-parity 2.20) ; governor-param: >=2.20x overwhelming local army ignores trailing stragglers
              sq-ground-army?
              enemy-splash-deathball-present?
              (fl< sq-cohesion-10t-frac DEATHBALL-MIN-COHESION-FRAC))) ; governor-param: <0.55 fragmented cohort groups before splash deathball

       ;; Burrowed Widow-Mine Melee Charge Gate (Hard Gate G9: pure/dominant local melee vanguard without detector holds >=8.5t)
       (define burrowed-mine-melee-hold?
         (and (memq sid '(main-army home-defense))
              (not skirmish-mode?)
              (not last-th-existential-breach?)
              (fl<= vanguard-enemy-dist 19.5) ; physics: <=19.5t approaching burrowed minefield (no drop-out after 14t step-back)
              (let* ([local-vg-ents
                      (let ([near (filter (lambda (ae)
                                            (fl<= (dist2d (fp-entry-x ae) (fp-entry-y ae) sq-vx sq-vy) 16.0)) ; physics: <=16.0t local vanguard approaching minefield
                                          ents)])
                        (if (pair? near) near ents))])
                (let-values ([(melee-c combat-c)
                              (for/fold ([mc 0] [cc 0]) ([ae (in-list local-vg-ents)])
                                (define asym (fp-entry-sym ae))
                                (cond
                                  [(or (hash-ref DETECTOR-OR-SUPPORT-SYMS asym #f)
                                       (hash-ref ARMY-SUPPORT-NON-COMBAT-SYMS asym #f))
                                   (values mc cc)]
                                  [(memq asym '(zealot zergling baneling))
                                   (values (+ mc 1) (+ cc 1))]
                                  [else (values mc (+ cc 1))]))])
                  (and (> melee-c 0)
                       (or (>= melee-c 4) ; pro-data: >=4 melee vanguard units hold outside >=2 uncovered burrowed Widow Mines
                           (>= (* 2 melee-c) (max 1 combat-c))) ; governor-param: >=50% melee local vanguard with 0 detectors holds outside mines
                       (let* ([eg-wm (frame-perception-enemy-all-grid fp)]
                              [seen-wm (make-hasheqv)]
                              [wm-pts
                               (for/fold ([acc '()])
                                         ([ee (in-list (append (fp-grid-query-radius eg-wm sq-vx sq-vy 20.0) ; physics: 20.0t vanguard approach mine scan
                                                               (fp-grid-query-radius eg-wm cx cy 20.0) ; physics: 20.0t combat approach mine scan
                                                               (fp-grid-query-radius eg-wm eval-x eval-y 12.0)))])
                                 (define etag (fp-entry-tag ee))
                                 (define es (fp-entry-sym ee))
                                 (if (and (eq? es 'widow-mine-burrowed)
                                          (not (and (> etag 0) (hash-has-key? seen-wm etag))))
                                     (begin
                                       (when (> etag 0) (hash-set! seen-wm etag #t))
                                       (cons (cons (fp-entry-x ee) (fp-entry-y ee)) acc))
                                     acc))]
                              [mob-det-pts
                               (for/fold ([acc '()]) ([de (in-list (frame-perception-ally-detectors fp))])
                                 (define dh (if (fp-entry? de) (fp-entry-unit de) de))
                                 (define ds (if (fp-entry? de) (fp-entry-sym de) (and (hash? dh) (rec-sym dh))))
                                 (if (memq ds '(observer observer-siege-mode overseer overseer-siege-mode raven))
                                     (cons (cons (rec-x de -999.0) (rec-y de -999.0)) acc)
                                     acc))]
                              [uncovered-cnt
                               (for/sum ([mp (in-list wm-pts)])
                                 (if (for/or ([dp (in-list mob-det-pts)])
                                       (fl<= (dist2d (car mp) (cdr mp) (car dp) (cdr dp)) 10.5)) ; physics: 10.5t mobile detector cover
                                     0 1))])
                         (>= uncovered-cnt 2))))))) ; pro-data: >=2 uncovered burrowed Widow Mines gate pure melee charge

       ;; Ahead-Army Siege-Leapfrog Closeout Signal (feeds Bio-Tank tether & closeout target resolution; posture selected by continuous arbiter)
       (define tvt-late-closeout-push?
         (and (eq? sid 'main-army)
              (>= frame TVT-LATE-CLOSEOUT-START-FRAME)
              (memq my-race '(Terran terran))
              (or (memq erace '(Terran terran))
                  (>= (max eval-vis-sieged-tanks sq-own-tank-vis-sieged-18t) 1)) ; physics: TvT or Tank-line late-game standoff
              (not skirmish-mode?)
              (or (not home-breach?) decisive-closeout-small-home-poke?)
              (not core-main-th-breached-10t?)
              (not winning-endgame-sweep-active?)
              (not zero-army-endgame-cleanup?)
              (not early-wipe-disengage-active?)
              (not defend-outnumbered-disengage?)
              (not pure-weaponless-caster-squad?)
              (not eff-stealth-blocked?)
              (fl>= (flmax sup total-combat-sup) TVT-LATE-CLOSEOUT-MIN-SUPPLY)
              (or (fl>= global-believed-parity TVT-LATE-CLOSEOUT-MIN-PARITY)
                  (and (fl>= local-vis-enemy-threat-sup 16.0) ; pro-data: >=16.0 engaged visible enemy supply trusts >=1.65x battlefield parity
                       (fl>= def-local-val-parity 1.65))) ; governor-param: >=1.65x decisive visible battlefield parity at >=22:00
              (or (fl<= local-vis-enemy-val 0.0)
                  (fl>= def-local-val-parity TVT-LATE-CLOSEOUT-MIN-PARITY))
              (or sq-own-tank-backed?
                  (fl>= sim-trade-ratio 0.85)))) ; governor-param: non-Tank late closeout requires >=0.85x trade ratio
       ;; W65-P0-1 (#5188633): Universal Late-Game Stalemate Closeout Breaker (all races)
       ;; When frame >= 33600 (25:00), allied combat supply >= 60, armed parity >= 1.80x, est-win-prob >= 0.85,
       ;; and main-army has held 'stage for >= 120s (2688f) without a major engagement, force 'commit onto
       ;; remaining enemy structures (bypassing convoy/cohesion holds just like #5188634)!
       (define universal-stalemate-closeout-push?
         (if (not (eq? sid 'main-army))
             #f
             (let* ([major-engage-now?
                     (and (eq? prev-state 'commit)
                          active-combat-contact?
                          (fl>= local-vis-enemy-threat-sup 12.0))] ; pro-data: >=12.0 active engaged enemy supply resets stalemate stall clock
                    [base-eligible?
                     (and (>= frame UNIVERSAL-STALEMATE-CLOSEOUT-START-FRAME)
                          (not skirmish-mode?)
                          (or (not home-breach?) decisive-closeout-small-home-poke?)
                          (not core-main-th-breached-10t?)
                          (not early-wipe-disengage-active?)
                          (not defend-outnumbered-disengage?)
                          (not pure-weaponless-caster-squad?)
                          (not eff-stealth-blocked?)
                          (fl>= (flmax sup total-combat-sup) UNIVERSAL-STALEMATE-CLOSEOUT-MIN-SUPPLY)
                          (fl>= global-believed-parity UNIVERSAL-STALEMATE-CLOSEOUT-MIN-PARITY)
                          (fl>= est-win-prob-sweep UNIVERSAL-STALEMATE-CLOSEOUT-MIN-WIN-PROB))]
                    [latch-until (hash-ref v-sweep-ht 'stalemate-closeout-active-until -9999)]
                    [latched-now? (and base-eligible? (not major-engage-now?) (<= frame latch-until))])
               (cond
                 [(or major-engage-now?
                      (and home-breach? (not decisive-closeout-small-home-poke?))
                      (fl< (flmax sup total-combat-sup) 45.0)) ; pro-data: <45.0 supply drops stalemate closeout latch
                  (hash-remove! v-sweep-ht 'main-stage-stall-since)
                  (hash-remove! v-sweep-ht 'stalemate-closeout-active-until)
                  #f]
                 [latched-now?
                  #t]
                 [(and (eq? prev-state 'stage) base-eligible?)
                  (define raw-entered (squad-record-state-entered-frame sq))
                  (define prev-since (hash-ref v-sweep-ht 'main-stage-stall-since #f))
                  (define init-since
                    (if (and (exact-integer? raw-entered) (> raw-entered 0) (<= raw-entered frame))
                        raw-entered
                        frame))
                  (define eff-since
                    (if (and (exact-integer? prev-since) (<= prev-since frame))
                        (min prev-since init-since)
                        init-since))
                  (hash-set! v-sweep-ht 'main-stage-stall-since eff-since)
                  (if (>= (- frame eff-since) UNIVERSAL-STALEMATE-STAGE-STALL-FRAMES)
                      (begin
                        (hash-set! v-sweep-ht 'stalemate-closeout-active-until
                                   (+ frame UNIVERSAL-STALEMATE-LATCH-FRAMES))
                        #t)
                      #f)]
                 [else
                  (unless (eq? prev-state 'stage)
                    (hash-remove! v-sweep-ht 'main-stage-stall-since))
                  #f]))))
       (when (eq? sid 'main-army)
         (define tm-sc (hash-ref (squad-registry-tether-map reg) 0 #f))
         (when (hash? tm-sc)
           (hash-set! (squad-registry-tether-map reg) 0
                      (hash-set* tm-sc
                                 'universal-stalemate-closeout? universal-stalemate-closeout-push?
                                 'tvt-late-closeout-push? tvt-late-closeout-push?))))
       (define tvt-closeout-target-xy
         (and (or tvt-late-closeout-push? universal-stalemate-closeout-push?)
              (let* ([eg-co (frame-perception-enemy-all-grid fp)]
                     [ev-co (spatial-grid-entries eg-co)]
                     [en-co (spatial-grid-count eg-co)]
                     [vis-prod-th-pts
                      (for/fold ([acc '()]) ([i (in-range en-co)])
                        (define ee (vector-ref ev-co i))
                        (define es (fp-entry-sym ee))
                        (if (and (entry-is-real-enemy-bldg? ee)
                                 (or (memq es th-canon-syms) (memq es prod-canon-syms))
                                 (not (pad-cleared-in-reg? (fp-entry-x ee) (fp-entry-y ee))))
                            (cons (cons (fp-entry-x ee) (fp-entry-y ee)) acc)
                            acc))]
                     [vis-any-bldg-pts
                      (if (and universal-stalemate-closeout-push? (null? vis-prod-th-pts))
                          (for/fold ([acc '()]) ([i (in-range en-co)])
                            (define ee (vector-ref ev-co i))
                            (if (and (entry-is-real-enemy-bldg? ee)
                                     (not (pad-cleared-in-reg? (fp-entry-x ee) (fp-entry-y ee))))
                                (cons (cons (fp-entry-x ee) (fp-entry-y ee)) acc)
                                acc))
                          '())]
                     [owm-prod-th-pts
                      (if (opponent-world-model? owm)
                          (for/fold ([acc owm-confirmed-th-pts]) ([rec (in-hash-values (opponent-world-model-known-bldgs owm))])
                            (define cs (tracked-enemy-bldg-canon-type rec))
                            (define bx (tracked-enemy-bldg-x rec))
                            (define by (tracked-enemy-bldg-y rec))
                            (if (and (or (memq cs th-canon-syms) (memq cs prod-canon-syms)
                                         (and universal-stalemate-closeout-push? (null? vis-prod-th-pts)))
                                     (not (pad-cleared-in-reg? bx by)))
                                (cons (cons bx by) acc)
                                acc))
                          owm-confirmed-th-pts)]
                     [all-cands (dedup-sweep-pts (append vis-prod-th-pts vis-any-bldg-pts owm-prod-th-pts))])
                (and (pair? all-cands)
                     (let ([best (argmin (lambda (pt) (dist2d cx cy (car pt) (cdr pt))) all-cands)])
                       (if (and near-armed-e
                                (not universal-stalemate-closeout-push?)
                                (fl< (dist2d cx cy (fp-entry-x near-armed-e) (fp-entry-y near-armed-e))
                                     (dist2d cx cy (car best) (cdr best))))
                           #f
                           best))))))

       ;; Early 4.0s (90f) Off-Base Negative-Slope Losing-Fight Breakoff:
       ;; When off-base allied value lost over 4.0s exceeds 1.55x enemy value lost AND local parity < 0.80,
       ;; latch unified zero-fire cohort 'retreat immediately while >= 55..65%+ of our army is still alive.
       (define offbase-negative-slope-breakoff?
         (and (eq? sid 'main-army)
              (not skirmish-mode?)
              (not own-terr?)
              (not obj-in-own-terr?)
              (not home-breach?)
              (not (memq posture '(cheese-build cheese-commit)))
              (not winning-sweep-force-commit?)
              (not universal-stalemate-closeout-push?)
              (>= (length ents) 3) ; pro-data: >=3 combat units required for cohort retreat
              (fl>= (fl/ (flmax 1.0 raw-squad-val)
                         (flmax 1.0 (fl+ raw-squad-val squad-total-lost-4s)))
                    0.50) ; pro-data: >=50% (55..85%) surviving army early breakoff window
              (or (>= squad-dead-4s 1)
                  (fl>= squad-ally-lost-4s 180.0)) ; physics: >=1 death or >=180v non-Stim combat damage
              (negative-trade-slope-breakoff?
               squad-ally-lost-4s
               squad-enemy-lost-4s
               (flmin def-local-val-parity sim-trade-ratio)
               #:defending-home? (or own-terr? obj-in-own-terr? home-breach?))))

       ;; Clean Group Retreat Engine Latch (112..180f dwell outside Tempest 16.5t / Tank 15.5t / Lurker 12.5t fire rings)
       (define-values (entrenched-siege-cnt entrenched-min-dist entrenched-req-clear entrenched-threat-xy)
         (let* ([eg-cr (frame-perception-enemy-all-grid fp)]
                [cands (append (fp-grid-query-radius eg-cr sq-vx sq-vy 20.0) ; physics: 20.0t vanguard entrenched siege/Tempest scan
                               (fp-grid-query-radius eg-cr cx cy 20.0))])
           (define seen-cr (make-hasheqv))
           (for/fold ([cnt 0] [md 999.0] [req-r 14.0] [txy #f]) ([ee (in-list cands)])
             (define etag (fp-entry-tag ee))
             (define es (fp-entry-sym ee))
             (cond
               [(or (and (> etag 0) (hash-has-key? seen-cr etag))
                    (entry-is-hallucination? ee)
                    (not (memq es '(tempest siege-tank-sieged lurker-burrowed lurker-mp-burrowed liberator-ag))))
                (values cnt md req-r txy)]
               [else
                (when (> etag 0) (hash-set! seen-cr etag #t))
                (define d0 (flmin (dist2d sq-vx sq-vy (fp-entry-x ee) (fp-entry-y ee))
                                  (dist2d cx cy (fp-entry-x ee) (fp-entry-y ee))))
                (define er
                  (cond
                    [(eq? es 'tempest) COHORT-RETREAT-TEMPEST-CLEAR-DIST]
                    [(eq? es 'siege-tank-sieged) COHORT-RETREAT-TANK-CLEAR-DIST]
                    [else COHORT-RETREAT-LURKER-CLEAR-DIST]))
                (values (+ cnt 1)
                        (flmin md d0)
                        (flmax req-r er)
                        (if (or (not txy) (fl< d0 md))
                            (cons (fp-entry-x ee) (fp-entry-y ee))
                            txy))]))))
       (define cohort-retreat-anchor
         (let ([base-anc
                (if (or own-terr? home-breach? outer-base-negative-slope-breakoff?)
                    (if (or outer-base-negative-slope-breakoff? (pair? entrenched-threat-xy))
                        (compute-rear-muster-behind-intact-base (or entrenched-threat-xy (cons eval-x eval-y)))
                        def-retreat-anchor)
                    stage-anchor)])
           (clamp-retreat-outside-siege-rings base-anc home-xy)))
       (define cohort-at-muster-10t?
         (fl<= (dist2d cx cy (car cohort-retreat-anchor) (cdr cohort-retreat-anchor)) 10.0)) ; physics: <=10.0t safe arrival at muster pocket
       (define cohort-retreat-eligible?
         (and (memq sid '(main-army home-defense))
              (not skirmish-mode?)
              (not last-th-existential-breach?)
              (not core-breach-blocks-retreat-latch?)
              (not (and (or core-main-th-breached-10t? core-th-critically-breached? last-stand-breach?)
                        (fl< raw-squad-val EARLY-WIPE-MIN-START-VAL)
                        (< grounded-th-cnt 3))) ; physics: core Main TH critical breach with <400v on <=2 bases fights last-stand
              (not (memq posture '(cheese-build cheese-commit)))
              (>= (length ents) 3) ; pro-data: >= 3 combat units required for cohort retreat (never single-unit proxy Marauder FP8 spam)
              (not winning-sweep-force-commit?)
              (not universal-stalemate-closeout-push?)
              (not (and (eq? sid 'home-defense) hd-has-leased-workers?))
              (or outer-base-negative-slope-breakoff?
                  (and (not own-base-winning-or-equal?)
                       (not main-own-terr-pooled-winning?)))
              (or (not own-terr?) (> grounded-th-cnt 1)) ; physics: multi-base retreat behind intact base inside own territory
              (or outer-base-negative-slope-breakoff?
                  (not (and sq-own-tank-backed? ; preserve W50-P1-4 anchored TvT Tank line hold when >=0.50x or >=0.85x parity
                            (fl>= sq-own-tank-min-enemy-dist 5.5) ; physics: >=5.5t Bio screen clearance
                            (or (fl>= sim-trade-ratio 0.50) ; governor-param: >=0.50x Tank-backed line holds
                                (and (fl> sq-own-tank-vis-enemy-val-18t 0.0)
                                     (fl>= raw-squad-val (fl* 0.85 sq-own-tank-vis-enemy-val-18t))))))))) ; governor-param: >=0.85x value parity holds line
       (define cohort-losing-siege-charge?
         (and (> entrenched-siege-cnt 0)
              (not sq-own-tank-backed?)
              (not (eq? raw-rec 'commit)) ; physics: decisive wipe with high survival ('commit) is NOT a losing frontal charge
              (fl<= entrenched-min-dist (fl+ entrenched-req-clear 3.0)) ; physics: within fire-ring approach (+3.0t) of Tanks/Lurkers/Liberators
              (fl< sim-trade-ratio COHORT-RETREAT-SIEGE-TRADE-MAX)
              (or (not fortified-redirect-xy)
                  (fl<= entrenched-min-dist entrenched-req-clear)))) ; physics: already inside fire ring retreats cleanly first
       ;; Nominal parity can hide a wipe when the army must close through
       ;; concentrated fire. A forecast for a minority screen cannot
       ;; overrule the arrival of the rest of the army.
       (define projected-defense-wipe?
         (and (eq? sid 'home-defense)
              (> grounded-th-cnt 1)
              (not core-main-th-breached-10t?)
              (not last-stand-breach?)
              (not defend-outnumbered-disengage?)
              (fl> (fl* 2.0 local-vanguard-sup) sup) ; physics: most squad supply at the engagement
              (eq? raw-rec 'retreat)
              (fl>= raw-squad-val EARLY-WIPE-MIN-START-VAL)
              (fl< sim-trade-ratio EARLY-WIPE-MAX-EXCHANGE)
              (sim-verdict-avoidable-wipe? verdict0)))
       (define cohort-parity-collapse?
         (and (not global-army-dom-base?)
              (not fortified-redirect-xy)
              (fl>= local-vis-enemy-threat-sup WAVE-MUSTER-MIN-ENEMY-SUP)
              (fl>= local-vis-enemy-val 300.0) ; physics: >=300v real enemy combat force
              (or active-combat-contact?
                  (fl<= vanguard-enemy-dist 18.0)) ; physics: <=18.0t active combat collapse horizon
              (or projected-defense-wipe?
                  (and (fl< def-local-val-parity COHORT-RETREAT-PARITY-COLLAPSE)
                       (or (fl< def-local-val-parity 0.48) ; governor-param: <0.48x raw collapse overrides sim optimism
                           (fl< sim-trade-ratio 0.78)))))) ; governor-param: <0.78x losing trade confirms parity collapse
       (define any-negative-slope-breakoff?
         (or offbase-negative-slope-breakoff? outer-base-negative-slope-breakoff?))
       ;; A new route around a wall can end the previous withdrawal.
       ;; Release it here so the squad view, verdict and movement agree.
       ;; A target elsewhere does not make walking out of siege fire safe.
       (define redirect-clear?
         (and fortified-redirect-xy
              (not eff-stealth-blocked?)
              (not onbase-tank-sync-muster-hold?)
              (not caster-retreat-latched?)
              (not any-negative-slope-breakoff?)
              (fl> entrenched-min-dist entrenched-req-clear)))
       (define cohort-retreat-latched?
         (let* ([latch-k (cons 'cohort-retreat-latch sid)]
                [prev-v (hash-ref v-sweep-ht latch-k #f)]
                [prev-ok? (and (vector? prev-v) (>= (vector-length prev-v) 4))]
                [prev-min-until (if prev-ok? (vector-ref prev-v 1) -9999)]
                [prev-max-until (if prev-ok? (vector-ref prev-v 2) -9999)]
                [prev-clear-r (if prev-ok? (vector-ref prev-v 3) 14.0)]
                [prev-active? (and prev-ok? (>= frame (vector-ref prev-v 0)) (<= frame prev-max-until))]
                [escaped-cleanly?
                 (and cohort-at-muster-10t?
                      (fl> vanguard-enemy-dist (flmax 20.0 (fl+ prev-clear-r 4.0))) ; physics: >20t & >fire-ring+4t safely escaped at muster
                      (not def-under-lethal-fire?))]
                [pooled-recovered?
                 (and (not projected-defense-wipe?)
                      (not cohort-losing-siege-charge?)
                      (not any-negative-slope-breakoff?)
                      (or (and home-breach? (pair? siege-locus-xy)
                               (>= frame prev-min-until)
                               (fl>= pooled-siege-parity DEFEND-OUTNUMBERED-EXIT-PARITY))
                          (and (fl> vanguard-enemy-dist (flmax 16.0 prev-clear-r)) ; physics: outside fire ring before re-engaging off-base
                               (fl>= def-local-val-parity 0.85))))] ; governor-param: >=0.85x parity recovery outside fire ring
                [stay?
                 (and prev-active?
                      cohort-retreat-eligible?
                      (not escaped-cleanly?)
                      (not pooled-recovered?)
                      (not redirect-clear?)
                      (or (< frame prev-min-until) ; governor-param: >=112f minimum clean retreat dwell
                          (fl<= vanguard-enemy-dist prev-clear-r) ; physics: stay retreating while still inside fire ring
                          cohort-losing-siege-charge?
                          cohort-parity-collapse?
                          any-negative-slope-breakoff?))]
                [enter?
                 (and (not prev-active?)
                      cohort-retreat-eligible?
                      (not (and (eq? sid 'home-defense)
                                home-def-trickle-muster-hold?
                                (not (eq? prev-state 'commit))
                                (fl< raw-squad-val EARLY-WIPE-MIN-START-VAL))) ; preserve lone <400v 'regroup muster
                      (or cohort-losing-siege-charge?
                          cohort-parity-collapse?
                          any-negative-slope-breakoff?))])
           (cond
             [stay? #t]
             [enter?
              (hash-set! v-sweep-ht latch-k
                         (vector frame
                                 (+ frame COHORT-RETREAT-MIN-DWELL-FRAMES)
                                 (+ frame COHORT-RETREAT-MAX-DWELL-FRAMES)
                                 entrenched-req-clear))
              #t]
             [else
              (hash-remove! v-sweep-ht latch-k)
              #f])))

       ;; W72-P0-3.1B: Parity-Gated Inner Regroup Unlatch (holds main-army in 'stage at the inner muster ring
       ;; after cohort retreat until pooled army parity >= 0.82x, 18.0s = 403f max timeout, or Main/Nat core TH < 50% HP).
       (define pooled-standing-ally-val
         (flmax raw-squad-val
                (fp-ally-army-val fp)
                pooled-def-val-pre))
       (define threat-denom-for-regroup
         (flmax local-contact-val
                local-enemy-siege-val-pre
                (if (fl< global-believed-parity 0.82) ; pro-data: <0.82x global believed parity informs post-retreat hold
                    (fl/ pooled-standing-ally-val (flmax 0.10 global-believed-parity)) ; physics: 0.10 min ratio guard
                    0.0)))
       (define pooled-inner-regroup-parity
         (if (fl> threat-denom-for-regroup 0.0)
             (fl/ (flmax 1.0 pooled-standing-ally-val) threat-denom-for-regroup)
             9.9)) ; physics: 9.9 sentinel when 0 enemy threat remains
       (define-values (inner-regroup-parity-hold? inner-regroup-anchor)
         (if (or (not (memq sid '(main-army home-defense)))
                 (and (eq? sid 'home-defense) proportional-home-peel-active?))
             (values #f cohort-retreat-anchor)
             (let* ([ir-k (cons 'inner-regroup-parity-hold sid)]
                    [shared-k 'inner-regroup-parity-hold-shared]
                    [use-shared?
                     (or (eq? sid 'home-defense)
                         (null? (hash-ref final-ents-by-sid 'home-defense '())))]
                    [prev-ir (or (hash-ref v-sweep-ht ir-k #f)
                                 (and use-shared? (hash-ref v-sweep-ht shared-k #f)))]
                    [prev-ir-ok?
                     (and (vector? prev-ir)
                          (>= (vector-length prev-ir) 3) ; governor-param: 3-slot inner regroup latch
                          (>= frame (vector-ref prev-ir 0))
                          (<= frame (vector-ref prev-ir 1)))]
                    [safe-prev-ir
                     (and prev-ir-ok?
                          (let ([pt (vector-ref prev-ir 2)])
                            (if (fp-active-enemy-combat-within? fp (car pt) (cdr pt) OFFBASE-MUSTER-ENEMY-CLEAR-DIST)
                                (vector (vector-ref prev-ir 0) (vector-ref prev-ir 1) cohort-retreat-anchor)
                                prev-ir)))]
                    [emergency-release?
                     (or skirmish-mode?
                         last-th-existential-breach?
                         last-stand-breach?
                         core-main-th-breached-10t?
                         core-th-critically-breached?
                         core-breach-blocks-retreat-latch?
                         core-main-nat-th-hp-below-50pct?
                         (not (not fortified-redirect-xy))
                         winning-sweep-force-commit?
                         universal-stalemate-closeout-push?
                         caster-disabled-siege-commit-bonus?)]
                    [parity-restored?
                     (and (fl>= pooled-inner-regroup-parity INNER-REGROUP-RELEASE-PARITY)
                          (or (fl<= local-vis-enemy-val 0.0)
                              (fl>= def-local-val-parity INNER-REGROUP-RELEASE-PARITY)
                              (and home-breach? (fl>= pooled-siege-parity INNER-REGROUP-RELEASE-PARITY))))])
               (cond
                 [emergency-release?
                  (hash-remove! v-sweep-ht ir-k)
                  (when use-shared?
                    (hash-remove! v-sweep-ht shared-k)
                    (hash-remove! v-sweep-ht '(inner-regroup-parity-hold . main-army))
                    (hash-remove! v-sweep-ht '(inner-regroup-parity-hold . home-defense)))
                  (values #f cohort-retreat-anchor)]
                 [(or cohort-retreat-latched? early-wipe-disengage-active? outer-base-negative-slope-breakoff?)
                  (define start-f (if prev-ir-ok? (vector-ref prev-ir 0) frame))
                  (define max-f (if prev-ir-ok? (vector-ref prev-ir 1) (+ frame INNER-REGROUP-PARITY-HOLD-MAX-FRAMES)))
                  (define anc (if safe-prev-ir (vector-ref safe-prev-ir 2) cohort-retreat-anchor))
                  (define latch-vec (vector start-f max-f anc))
                  (hash-set! v-sweep-ht ir-k latch-vec)
                  (when use-shared? (hash-set! v-sweep-ht shared-k latch-vec))
                  (values (not cohort-retreat-latched?) anc)]
                 [(and safe-prev-ir (not parity-restored?))
                  (hash-set! v-sweep-ht ir-k safe-prev-ir)
                  (when use-shared? (hash-set! v-sweep-ht shared-k safe-prev-ir))
                  (values #t (vector-ref safe-prev-ir 2))]
                 [else
                  (hash-remove! v-sweep-ht ir-k)
                  (when use-shared? (hash-remove! v-sweep-ht shared-k))
                  (values #f cohort-retreat-anchor)]))))

       ;; 1:11 Pro Snowball Finisher (>=9:00, est-win-prob >=0.78, sup >=55, >=1.60x OWM P50 army, >=1.25x income,
       ;; and no active losing trade slope): bypass passive 'stage stalls and drive main-army decisively onto
       ;; newest mining expansion -> Natural -> production core while harass-prong-a clamps the opposite outer line.
       (define pro-snowball-finisher-push?
         (and pro-snowball-finisher-base?
              (eq? sid 'main-army)
              (not core-main-th-breached-10t?)
              (not last-th-existential-breach?)
              (not winning-endgame-sweep-active?)
              (not zero-army-endgame-cleanup?)
              (not early-wipe-disengage-active?)
              (not defend-outnumbered-disengage?)
              (not cohort-retreat-latched?)
              (not offbase-negative-slope-breakoff?)
              (not pure-weaponless-caster-squad?)
              (not eff-stealth-blocked?)
              (or (fl<= local-vis-enemy-val 0.0)
                  (fl>= def-local-val-parity 1.10)) ; governor-param: >=1.10x local parity over visible defenders
              (or sq-own-tank-backed?
                  (fl<= local-vis-enemy-val 0.0)
                  (fl>= sim-trade-ratio 0.85)))) ; governor-param: >=0.85x trade floor when engaging visible resistance
       (define snowball-commit-target-xy
         (and pro-snowball-finisher-push?
              (pair? snowball-main-target-xy)
              (if (and near-armed-e
                       (fl<= (dist2d cx cy (fp-entry-x near-armed-e) (fp-entry-y near-armed-e)) 16.0) ; physics: <=16.0t immediate armed blocker cleared en route
                       (fl< (dist2d cx cy (fp-entry-x near-armed-e) (fp-entry-y near-armed-e))
                            (dist2d cx cy (car snowball-main-target-xy) (cdr snowball-main-target-xy))))
                  #f
                  snowball-main-target-xy)))

       (when (memq sid '(main-army home-defense))
         (define tm-cr (hash-ref (squad-registry-tether-map reg) 0 #f))
         (when (hash? tm-cr)
           (define cur-sids
             (let ([s0 (hash-ref tm-cr 'cohort-retreat-sids '())])
               (if (list? s0) (filter (lambda (x) (not (eq? x sid))) s0) '())))
           (define next-sids (if cohort-retreat-latched? (cons sid cur-sids) cur-sids))
           (define base-tm
             (hash-set* tm-cr
                        'cohort-retreat-sids next-sids
                        'cohort-retreat-latched? (pair? next-sids)
                        'outer-base-wave-muster-hold? outer-base-wave-muster-hold?
                        'onbase-tank-sync-muster-hold? onbase-tank-sync-muster-hold?
                        'onbase-tank-sync-concave? onbase-tank-sync-concave?))
           (hash-set! (squad-registry-tether-map reg) 0
                      (if (eq? sid 'main-army)
                          (hash-set* base-tm
                                     'offbase-negative-slope-breakoff? offbase-negative-slope-breakoff?
                                     'ally-lost-4s squad-ally-lost-4s
                                     'enemy-lost-4s squad-enemy-lost-4s
                                     'pro-snowball-finisher-push? pro-snowball-finisher-push?)
                          base-tm))))

       ;; Universal Pre-Contact & Wave-Muster Cohesion Gate (Outer-Base + Off-Base + Anti-Tempest 16.5t Muster):
       (define-values (nearest-siege-cyclone-mine-28t nearest-combat-enemy-28t vis-combat-28t-sup enemy-tempest-28t?)
         (for/fold ([best-s #f] [bd-s SIEGE-REGROUP-SCAN-RADIUS]
                    [best-c #f] [bd-c SIEGE-REGROUP-SCAN-RADIUS]
                    [csup 0.0] [has-tp? #f]
                    #:result (values best-s best-c csup has-tp?))
                   ([ee (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp) sq-vx sq-vy SIEGE-REGROUP-SCAN-RADIUS))])
           (define esym (fp-entry-sym ee))
           (define is-combat?
             (and (not (entry-is-hallucination? ee))
                  (not (fp-entry-bldg? ee))
                  (fp-entry-combat? ee)
                  (not (hash-ref ENDGAME-NOISE-SYMS esym #f))
                  (not (hash-ref SQUAD-EXCLUDED-SYMS esym #f))
                  (not (memq esym '(scv probe drone drone-burrowed overlord observer)))))
           (define is-siege?
             (and (not (entry-is-hallucination? ee))
                  (memq esym '(tempest siege-tank-sieged siege-tank cyclone widow-mine-burrowed widow-mine
                               lurker-burrowed lurker-mp-burrowed liberator-ag))))
           (define d0 (if (or is-siege? is-combat?) (dist2d sq-vx sq-vy (fp-entry-x ee) (fp-entry-y ee)) 999.0))
           (values (if (and is-siege? (fl< d0 bd-s)) ee best-s)
                   (if (and is-siege? (fl< d0 bd-s)) d0 bd-s)
                   (if (and is-combat? (fl< d0 bd-c)) ee best-c)
                   (if (and is-combat? (fl< d0 bd-c)) d0 bd-c)
                   (if is-combat? (fl+ csup (flmax 0.5 (fp-entry-sup ee))) csup)
                   (or has-tp? (and (not (entry-is-hallucination? ee)) (eq? esym 'tempest))))))
       (define enemy-siege-cyclone-mine-28t? (and nearest-siege-cyclone-mine-28t #t))
       (define enemy-combat-group-28t?
         (or enemy-siege-cyclone-mine-28t?
             (and nearest-combat-enemy-28t
                  (fl>= vis-combat-28t-sup WAVE-MUSTER-MIN-ENEMY-SUP)))) ; pro-data: >=6.0-sup any enemy combat group triggers pre-contact muster
       (define regroup-ref-enemy-28t
         (or nearest-siege-cyclone-mine-28t nearest-combat-enemy-28t))
       (define wave-muster-common-ok?
         (and (eq? sid 'main-army)
              (not skirmish-mode?)
              (not main-nat-core-breach?)
              (not last-th-existential-breach?)
              (not core-th-critically-breached?)
              (not core-main-th-breached-10t?)
              (not last-stand-breach?)
              (not decisive-closeout-small-home-poke?)
              (not winning-endgame-sweep-active?)
              (not winning-sweep-force-commit?)
              (not zero-army-endgame-cleanup?)
              (not late-zero-mobile-closeout?)
              (not enemy-ths-cleared?)
              (not prolonged-mined-out-silence?)
              (not tvt-late-closeout-push?)
              (not universal-stalemate-closeout-push?)
              (not pro-snowball-finisher-push?)
              (not early-wipe-disengage-active?)
              (not defend-outnumbered-disengage?)
              (not cohort-retreat-latched?)
              (not burrowed-mine-melee-hold?)
              (not (eq? posture 'cheese-commit))
              (< sup-used-int 188))) ; governor-param: midgame <188/200 supply universal wave-muster gate; maxout armies commit freely
       (define eff-siege-regroup-cohesion-min
         (if enemy-tempest-28t?
             TEMPEST-MUSTER-MIN-COHESION-FRAC
             SIEGE-REGROUP-MIN-COHESION-FRAC))
       (define eff-siege-regroup-standoff
         (if enemy-tempest-28t?
             (flmax SIEGE-REGROUP-SAFE-STANDOFF COHORT-RETREAT-TEMPEST-CLEAR-DIST)
             SIEGE-REGROUP-SAFE-STANDOFF))
       (define-values (siege-approach-regroup-hold? siege-approach-regroup-anchor)
         (if (not (and wave-muster-common-ok?
                       enemy-combat-group-28t?
                       regroup-ref-enemy-28t
                       (or enemy-tempest-28t? (not (eq? raw-rec 'retreat)))))
             (begin
               (when (eq? sid 'main-army)
                 (hash-remove! v-sweep-ht 'siege-regroup-hold-since))
               (values #f #f))
             (let* ([mobile-main-ents
                     (filter (lambda (ae)
                               (define asym (fp-entry-sym ae))
                               (and (not (hash-ref DETECTOR-OR-SUPPORT-SYMS asym #f))
                                    (not (hash-ref ARMY-SUPPORT-NON-COMBAT-SYMS asym #f))
                                    (not (memq asym '(siege-tank-sieged lurker-burrowed lurker-mp-burrowed liberator-ag)))))
                             ents)]
                    [mobile-cnt (length mobile-main-ents)]
                    [mobile-main-sup
                     (for/fold ([ms 0.0]) ([ae (in-list mobile-main-ents)])
                       (fl+ ms (flmax 0.5 (fp-entry-sup ae))))] ; physics: >=0.5 minimum unit supply quantum
                    [anchored-tank-win-s?
                     (or (and (>= (count (lambda (ee) (eq? (fp-entry-sym ee) 'siege-tank-sieged)) ents) 3) ; physics: >=3 sieged Tanks anchored line
                              (fl>= sim-trade-ratio 1.15)) ; governor-param: winning anchored Tank line holds front
                         (and (not enemy-siege-cyclone-mine-28t?)
                              sq-own-tank-backed? ; physics: Bio+Tank leapfrog synced via bio-tank-tether-xy
                              (fl>= sim-trade-ratio 1.35)))]) ; governor-param: dominant >=1.35x Bio+Tank advance stays committed under Tank tether
               (if (or (zero? mobile-cnt)
                       anchored-tank-win-s?
                       (fl< mobile-main-sup OFFBASE-DRIP-FEED-MIN-MOBILE-SUP))
                   (begin
                     (hash-remove! v-sweep-ht 'siege-regroup-hold-since)
                     (values #f #f))
                   (let*-values ([(msx msy)
                                  (for/fold ([sx 0.0] [sy 0.0]) ([ae (in-list mobile-main-ents)])
                                    (values (fl+ sx (fp-entry-x ae)) (fl+ sy (fp-entry-y ae))))]
                                 [(mob-cx mob-cy)
                                  (values (fl/ msx (exact->inexact mobile-cnt))
                                          (fl/ msy (exact->inexact mobile-cnt)))]
                                 [(in10-cx-sup in10-vg-sup)
                                  (for/fold ([cs 0.0] [vs 0.0]) ([ae (in-list mobile-main-ents)])
                                    (define usup (flmax 0.5 (fp-entry-sup ae)))
                                    (define ax0 (fp-entry-x ae))
                                    (define ay0 (fp-entry-y ae))
                                    (values (if (fl<= (dist2d ax0 ay0 mob-cx mob-cy) SIEGE-REGROUP-COHESION-RADIUS)
                                                (fl+ cs usup) cs)
                                            (if (fl<= (dist2d ax0 ay0 sq-vx sq-vy) SIEGE-REGROUP-COHESION-RADIUS)
                                                (fl+ vs usup) vs)))])
                     (define coh-10t-min-frac
                       (flmin (fl/ in10-cx-sup mobile-main-sup)
                              (fl/ in10-vg-sup mobile-main-sup)))
                     (define siege-timeout-until (hash-ref v-sweep-ht 'siege-regroup-timeout-until -9999))
                     (define siege-hold-since (hash-ref v-sweep-ht 'siege-regroup-hold-since #f))
                     (cond
                       [(fl>= coh-10t-min-frac eff-siege-regroup-cohesion-min)
                        (hash-remove! v-sweep-ht 'siege-regroup-hold-since)
                        (values #f #f)]
                       [(<= frame siege-timeout-until)
                        (values #f #f)]
                       [else
                        (define xs (sort (map fp-entry-x mobile-main-ents) fl<))
                        (define ys (sort (map fp-entry-y mobile-main-ents) fl<))
                        (define mid (quotient mobile-cnt 2))
                        (define med-x
                          (if (odd? mobile-cnt)
                              (list-ref xs mid)
                              (fl* 0.5 (fl+ (list-ref xs (sub1 mid)) (list-ref xs mid)))))
                        (define med-y
                          (if (odd? mobile-cnt)
                              (list-ref ys mid)
                              (fl* 0.5 (fl+ (list-ref ys (sub1 mid)) (list-ref ys mid)))))
                        (define sx0 (fp-entry-x regroup-ref-enemy-28t))
                        (define sy0 (fp-entry-y regroup-ref-enemy-28t))
                        (define fallback-anc (if (or own-terr? home-breach?) rear-muster-anchor stage-anchor))
                        (define step1-xy
                          (if (fl< (dist2d med-x med-y sx0 sy0) eff-siege-regroup-standoff)
                              (let* ([dx (fl- (car fallback-anc) sx0)]
                                     [dy (fl- (cdr fallback-anc) sy0)]
                                     [dd (flmax 1.0 (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))])
                                (cons (clamp-fl (fl+ sx0 (fl* eff-siege-regroup-standoff (fl/ dx dd))) 8.0 248.0)
                                      (clamp-fl (fl+ sy0 (fl* eff-siege-regroup-standoff (fl/ dy dd))) 8.0 248.0)))
                              (cons med-x med-y)))
                        (define safe-siege-anchor (clamp-retreat-outside-siege-rings step1-xy fallback-anc))
                        (define eff-since
                          (if (and (exact-integer? siege-hold-since)
                                   (<= siege-hold-since frame)
                                   (<= (- frame siege-hold-since) 160)) ; governor-param: 160f stale-timer reset guard
                              siege-hold-since
                              (begin
                                (hash-set! v-sweep-ht 'siege-regroup-hold-since frame)
                                frame)))
                        (if (>= (- frame eff-since) SIEGE-REGROUP-MAX-WAIT-FRAMES)
                            (begin
                              (hash-remove! v-sweep-ht 'siege-regroup-hold-since)
                              (hash-set! v-sweep-ht 'siege-regroup-timeout-until
                                         (+ frame SIEGE-REGROUP-COOLDOWN-FRAMES))
                              (values #f #f))
                            (values #t safe-siege-anchor))]))))))
       (define siege-regroup-timed-out?
         (and (eq? sid 'main-army)
              (<= frame (hash-ref v-sweep-ht 'siege-regroup-timeout-until -9999))))
       (define offbase-drip-min-enemy-sup
         (if enemy-siege-cyclone-mine-28t? 4.0 OFFBASE-DRIP-FEED-MIN-ENEMY-SUP)) ; pro-data: >=4.0 sup vs Tempest/Tank/Cyclone/Mine, else >=6.0
       (define offbase-drip-min-trail-reinf-sup
         (if enemy-siege-cyclone-mine-28t? 4.0 CONVOY-MIN-SUPPLY)) ; pro-data: >=4.0 sup reinforcement wave vs Tempest/Tank/Cyclone/Mine
       (define-values (offbase-drip-feed-muster-hold? offbase-drip-feed-muster-anchor)
         (if (not (and wave-muster-common-ok?
                       (not siege-regroup-timed-out?)
                       (fl<= vanguard-enemy-dist PRECONTACT-COHESION-MAX-DIST)
                       (or enemy-tempest-28t?
                           (fl>= local-vis-enemy-threat-sup offbase-drip-min-enemy-sup))))
             (begin
               (when (eq? sid 'main-army)
                 (hash-remove! v-sweep-ht 'offbase-drip-hold-since))
               (values #f #f))
             (let* ([reinf-mobile-ents
                     (filter (lambda (ee) (not (unit-staging-hold? ee))) reinf-ents-now)]
                    [reinf-mobile-sup
                     (for/fold ([rs 0.0]) ([ee (in-list reinf-mobile-ents)])
                       (fl+ rs (flmax 0.5 (fp-entry-sup ee))))] ; physics: >=0.5 minimum unit supply quantum
                    [main-combat-ents
                     (filter (lambda (ae)
                               (define asym (fp-entry-sym ae))
                               (and (not (hash-ref DETECTOR-OR-SUPPORT-SYMS asym #f))
                                    (not (hash-ref ARMY-SUPPORT-NON-COMBAT-SYMS asym #f))))
                             ents)]
                    [main-combat-sup
                     (for/fold ([ms 0.0]) ([ae (in-list main-combat-ents)])
                       (fl+ ms (flmax 0.5 (fp-entry-sup ae))))]
                    [total-mobile-sup (fl+ main-combat-sup reinf-mobile-sup)]
                    [front-10t-sup
                     (for/fold ([fs 0.0]) ([ae (in-list main-combat-ents)])
                       (if (fl<= (dist2d (fp-entry-x ae) (fp-entry-y ae) sq-vx sq-vy) WAVE-MUSTER-COHESION-RADIUS)
                           (fl+ fs (flmax 0.5 (fp-entry-sup ae)))
                           fs))]
                    [front-12t-sup
                     (for/fold ([fs 0.0]) ([ae (in-list main-combat-ents)])
                       (if (fl<= (dist2d (fp-entry-x ae) (fp-entry-y ae) sq-vx sq-vy) OFFBASE-DRIP-FEED-LOCAL-RADIUS)
                           (fl+ fs (flmax 0.5 (fp-entry-sup ae)))
                           fs))]
                    [front-10t-ratio
                     (if (fl> total-mobile-sup 0.0) (fl/ front-10t-sup total-mobile-sup) 1.0)]
                    [front-local-ratio
                     (if (fl> total-mobile-sup 0.0) (fl/ front-12t-sup total-mobile-sup) 1.0)]
                    [trailing-reinf-far?
                     (and (pair? reinf-mobile-ents)
                          (fl>= reinf-mobile-sup offbase-drip-min-trail-reinf-sup)
                          (fl> (dist2d rcx-now rcy-now sq-vx sq-vy) OFFBASE-DRIP-FEED-TRAIL-DIST))]
                    [trailing-main-far?
                     (fl< (if (fl> main-combat-sup 0.0) (fl/ front-12t-sup main-combat-sup) 1.0)
                          (if enemy-tempest-28t? TEMPEST-MUSTER-MIN-COHESION-FRAC OFFBASE-DRIP-FEED-MIN-LOCAL-FRAC))]
                    [anchored-tank-win?
                     (and (>= (count (lambda (ee) (eq? (fp-entry-sym ee) 'siege-tank-sieged)) ents) 3) ; physics: >=3 sieged Tanks anchored line
                          (fl>= sim-trade-ratio 1.15))] ; governor-param: winning anchored Tank line holds front
                    [raw-drip-eligible?
                     (and (not anchored-tank-win?)
                          (fl>= total-mobile-sup OFFBASE-DRIP-FEED-MIN-MOBILE-SUP)
                          (cond
                            [enemy-tempest-28t?
                             (fl< front-10t-ratio TEMPEST-MUSTER-MIN-COHESION-FRAC)]
                            [(or own-terr? home-breach?)
                             (and (fl< front-10t-sup (fl* WAVE-MUSTER-LOCAL-PARITY-MIN local-vis-enemy-threat-sup))
                                  (fl< front-10t-ratio WAVE-MUSTER-COHESION-FRAC-MIN))]
                            [else
                             (and (fl< front-12t-sup (fl* 1.35 local-vis-enemy-threat-sup)) ; governor-param: front does not already overwhelm nearby enemy
                                  (or (fl< front-local-ratio OFFBASE-DRIP-FEED-MIN-LOCAL-FRAC)
                                      trailing-reinf-far?))]))]
                    [fallback-drip-anc (if (or own-terr? home-breach?) rear-muster-anchor stage-anchor)]
                    [raw-drip-anchor
                     (and raw-drip-eligible?
                          (cond
                            [(or own-terr? home-breach?)
                             rear-muster-anchor]
                            [(and trailing-main-far? (pair? main-combat-ents))
                             (let* ([xs (sort (map fp-entry-x main-combat-ents) fl<)]
                                    [ys (sort (map fp-entry-y main-combat-ents) fl<)]
                                    [nc (length main-combat-ents)]
                                    [mid (quotient nc 2)]
                                    [med-x (if (odd? nc)
                                               (list-ref xs mid)
                                               (fl* 0.5 (fl+ (list-ref xs (sub1 mid)) (list-ref xs mid))))]
                                    [med-y (if (odd? nc)
                                               (list-ref ys mid)
                                               (fl* 0.5 (fl+ (list-ref ys (sub1 mid)) (list-ref ys mid))))])
                               (cons med-x med-y))]
                            [(and trailing-reinf-far?
                                  (fl<= (dist2d rcx-now rcy-now cx cy) 32.0)) ; physics: <=32.0t nearby reinforcement midpoint muster
                             (cons (fl* 0.5 (fl+ cx rcx-now))
                                   (fl* 0.5 (fl+ cy rcy-now)))]
                            [else
                             (let* ([dx (fl- (car stage-anchor) eval-x)]
                                    [dy (fl- (cdr stage-anchor) eval-y)]
                                    [dd (flmax 1.0 (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))]
                                    [req-st (if enemy-tempest-28t? 17.5 16.0)]) ; physics: 17.5t outside 14.0t Tempest vs 16.0t outside Blink Stalker
                               (cons (clamp-fl (fl+ eval-x (fl* req-st (fl/ dx dd))) 8.0 248.0)
                                     (clamp-fl (fl+ eval-y (fl* req-st (fl/ dy dd))) 8.0 248.0)))]))]
                    [drip-anchor
                     (and raw-drip-anchor
                          (clamp-retreat-outside-siege-rings raw-drip-anchor fallback-drip-anc))]
                    [timeout-until (hash-ref v-sweep-ht 'offbase-drip-timeout-until -9999)]
                    [hold-since (hash-ref v-sweep-ht 'offbase-drip-hold-since #f)])
               (cond
                 [(not drip-anchor)
                  (hash-remove! v-sweep-ht 'offbase-drip-hold-since)
                  (values #f #f)]
                 [(<= frame timeout-until)
                  (values #f #f)]
                 [else
                  (define eff-since
                    (if (and (exact-integer? hold-since) (<= hold-since frame) (<= (- frame hold-since) 180)) ; governor-param: 180f stale-timer reset guard
                        hold-since
                        (begin
                          (hash-set! v-sweep-ht 'offbase-drip-hold-since frame)
                          frame)))
                  (if (>= (- frame eff-since) OFFBASE-DRIP-FEED-MAX-WAIT-FRAMES)
                      (begin
                        (hash-remove! v-sweep-ht 'offbase-drip-hold-since)
                        (hash-set! v-sweep-ht 'offbase-drip-timeout-until
                                   (+ frame OFFBASE-DRIP-FEED-COOLDOWN-FRAMES))
                        (values #f #f))
                      (values #t drip-anchor))]))))
       (when (eq? sid 'main-army)
         (define tm-df (hash-ref (squad-registry-tether-map reg) 0 #f))
         (when (hash? tm-df)
           (hash-set! (squad-registry-tether-map reg) 0
                      (hash-set* tm-df
                                 'offbase-drip-feed-muster-hold? offbase-drip-feed-muster-hold?
                                 'siege-approach-regroup-hold? siege-approach-regroup-hold?
                                 'outer-base-wave-muster-hold? outer-base-wave-muster-hold?
                                 'onbase-tank-sync-muster-hold? onbase-tank-sync-muster-hold?
                                 'onbase-tank-sync-concave? onbase-tank-sync-concave?))))

       ;; Active 'cheese-commit execution contract (Hard Gate G11)
       (define cheese-commit-launch-ok?
         (and (eq? sid 'main-army)
              (eq? posture 'cheese-commit)
              main-unbreached-22?
              (not core-th-critically-breached?)
              (not pure-weaponless-caster-squad?)
              (not eff-stealth-blocked?)
              (not tank-line-suicide-hold?)
              (not ling-cannon-wall-hold?)
              (not pf-melee-suicide-hold?)
              (or (fl>= sup 4.0) ; pro-data: >=4.0 combat supply viable early cheese wave
                  (and (fl>= sup 2.0) ; pro-data: >=2.0 supply floor prevents lone-unit trickle
                       (fl>= g-push 0.55))) ; governor-param: >=0.55 push/win confidence unlocks early cheese wave
              (or (not active-combat-contact?) ; physics: unscouted OWM fog reserve never pins cheese-commit at home
                  (not (eq? raw-rec 'retreat))
                  (fl>= sim-trade-ratio 0.55)))) ; governor-param: >=0.55x viable early cheese trade stays committed

       (define harass-outnumbered-parity?
         (and is-harass-prong?
              (not harass-worker-focus-mode?)
              active-combat-contact?
              (fl> local-vis-enemy-threat-sup 0.0)
              (fl< sim-trade-ratio MIDGAME-RUNBY-RETREAT-PARITY)))
       (define harass-mineral-line-commit?
         (and is-harass-prong?
              harass-worker-focus-mode?
              (not harass-threat-outranges-or-outguns?)
              (not pure-weaponless-caster-squad?)
              (not eff-stealth-blocked?)
              (not tank-line-suicide-hold?)
              (not ling-cannon-wall-hold?)
              (not pf-melee-suicide-hold?)
              (not burrowed-mine-melee-hold?)))

       ;; ----------------------------------------------------------------------
       ;; Continuous Twin-IQL + CVaR combat-sim Expected-Advantage Arbiter J(s, m)
       ;; ----------------------------------------------------------------------
       (define adv-iql-push    (flvector-ref iql-adv-vec 3))
       (define adv-iql-hold    (flvector-ref iql-adv-vec 4))
       (define adv-iql-retreat (flvector-ref iql-adv-vec 5))
       (define r-vis sim-trade-ratio)
       (define r-p80-raw
         (if (or own-terr? skirmish-mode?)
             r-vis
             (let ([sim-cvar-r (sim-verdict-cvar-trade-ratio verdict0)])
               (if (and (fl<= local-vis-enemy-val 0.0) (fl> p80-extra-overhang 0.0))
                   (flmin sim-cvar-r p80-believed-parity)
                   (flmin r-vis sim-cvar-r)))))
       (define r-cvar-base (fl+ (fl* 0.60 r-vis) (fl* 0.40 r-p80-raw))) ; governor-param: 0.60 r_vis + 0.40 r_p80 risk-averse CVaR ratio
       (define upg-cvar-active?
         (and (eq? sid 'main-army)
              (not skirmish-mode?)
              (not own-terr?)
              (not obj-in-own-terr?)
              (not home-breach?)
              (not (eq? posture 'cheese-commit))
              (not enemy-ths-cleared?)
              (< sup-used-int 190) ; pro-data: <190 supply prices upgrade deficit into continuous CVaR utility
              (>= net-upg-deficit 2))) ; pro-data: >=2 net upgrade deficit
       (define s-surv (sim-verdict-surviving-value-frac verdict0))
       (define first-loss-f (sim-verdict-first-contact-loss-frac verdict0))
       (define r-eff-cvar
         (cond
           [upg-cvar-active?
            (if (fl> local-vis-enemy-val 0.0)
                (flmin r-cvar-base def-local-val-parity)
                (flmin r-cvar-base believed-parity-ratio))]
           [late-tank-leapfrog-dom?
            (flmax r-cvar-base (fl* 0.85 def-local-val-parity))] ; physics: Tank-backed >=1.35x army sieges at 13t via bio-tank-tether
           [(and (eq? raw-rec 'commit)
                 sq-has-true-tank-sb?
                 (>= eval-vis-sieged-tanks 1)) ; physics: proportional out-ranging Tempest/BroodLord siege-breaker release
            (flmax r-cvar-base (flmax 1.28 def-local-val-parity))] ; physics: full-horizon out-ranging artillery dominance over Sieged Tanks
           [(and (not sub-critical-vs-heavy-turtle?)
                 (fl>= local-vanguard-sup 48.0) ; pro-data: >=48.0-supply cohesive siege-breaker force
                 (fl>= def-local-val-parity 2.20) ; physics: >=2.20x local value dominance caps raw enemy_lost/ally_lost on small screen wipes
                 (fl>= s-surv 0.55) ; physics: >=55% surviving army after eliminating screen
                 (fl< first-loss-f 0.22)) ; physics: <22% closing transit bleed
            ;; A short rollout can end while the front is still clearing the
            ;; screen. Only count artillery already with the assault that can
            ;; keep firing from outside the fort's range. Apply the same
            ;; survival discount and cap as for the rest of the squad.
            (define screen-parity (fl* 0.45 def-local-val-parity)) ; physics: screen elimination discount
            (define artillery-parity
              (if (and (eq? prev-state 'commit) (eq? raw-rec 'standoff)
                       sq-cohesive-surround? (not p80-fog-push-block?)
                       (fl>= local-vanguard-sup pf-combat-sup)
                       (fl> local-vis-enemy-val 0.0))
                  (fl/ pf-local-artillery-val local-vis-enemy-val)
                  0.0))
            (flmax r-cvar-base
                   (fl* s-surv (flmin 2.20 (flmax screen-parity artillery-parity))))] ; physics: screen parity cap
           [else (flmax r-cvar-base (sim-verdict-screen-parity verdict0))]))
       (define upg-req-shift
         (if upg-cvar-active?
             (fl+ upg-deficit-parity-margin (if enemy-terran-mech-or-biotank? 0.05 0.0)) ; governor-param: +0.05 mech/siege armor interaction
             0.0))
       (define (sq-fltanh x)
         (define e2 (flexp (fl* -2.0 (clamp-fl x -20.0 20.0)))) ; physics: overflow-safe flonum tanh
         (fl/ (fl- 1.0 e2) (fl+ 1.0 e2)))
       (define econ-req-shift
         (if (and econ-lead-squad-scope? (not skirmish-mode?))
             (let ([w-term (sq-fltanh (fl/ (flmax 0.0 (fl- bilat-net-w-diff 4.0)) 3.0))] ; pro-data: smooth worker-lead ramp above +4 kills
                   [r-term (sq-fltanh (fl/ (flmax 0.0 (fl- bilat-net-res-diff 350.0)) 350.0))]) ; pro-data: smooth resource-lead ramp above +350
               (fl* 0.24 (fl* w-term r-term))) ; governor-param: +0.00..0.24 continuous econ-lead risk-aversion margin
             0.0))
       (define turtle-req-shift
         (if (and raw-sub-critical-turtle?
                  (not turtle-outer-base-bypass?)
                  (not skirmish-mode?)
                  (fl> critical-mass-army-sup 0.0))
             (fl* 0.22 ; governor-param: +0.00..0.22 continuous sub-critical heavy-turtle patience margin
                  (clamp-fl (fl/ (flmax 0.0 (fl- critical-mass-army-sup local-vanguard-sup))
                                 (flmax 16.0 critical-mass-army-sup))
                            0.0 1.0))
             0.0))
       (define r-req-commit-base
         (if skirmish-mode?
             (if (eq? raw-rec 'commit) (flmin 0.95 (fl- r-eff-cvar 0.15)) 1.10) ; physics: exact combat-sim alignment in 0-macro Arena drills
             (fl+ 1.00 (fl+ upg-req-shift (fl+ econ-req-shift turtle-req-shift))))) ; governor-param: 1.00 CVaR breakeven + continuous risk shifts
       (define safe-outside-danger-standoff?
         (and (not is-harass-prong?)
              (not (and outer-siege-regroup? (fl> dist-to-stage-anchor 11.0))) ; physics: outer siege regroup still pulls >11t forward units to spine
              (fl> vanguard-enemy-dist 14.2))) ; physics: >14.2t outside Tank (13t) / Tempest (14t) fire takes zero standoff damage
       (define b-schmitt-commit
         (if (and (not skirmish-mode?) (eq? prev-state 'commit)) ARBITER-SCHMITT-HYSTERESIS-BIAS 0.0))
       (define b-schmitt-standoff
         (if (and (not skirmish-mode?)
                  (eq? prev-state 'stage)
                  (not siege-regroup-timed-out?)
                  (not precontact-coh-timed-out?))
             ARBITER-SCHMITT-HYSTERESIS-BIAS
             0.0))
       (define b-schmitt-retreat
         (if (and (not skirmish-mode?) (eq? prev-state 'retreat)) ARBITER-SCHMITT-HYSTERESIS-BIAS 0.0))

       ;; Spatial & timing observables folded continuously into Twin-IQL + CVaR utility J(s, m)
       (define wave-muster-linkup-active?
         (or (and precontact-cohesion-hold? (not siege-regroup-timed-out?))
             siege-approach-regroup-hold?
             offbase-drip-feed-muster-hold?
             onbase-tank-sync-muster-hold?
             (and deathball-fragmented-cohesion-hold? (not siege-regroup-timed-out?))))
       (define close-ambush-wipeout?
         (and (eq? sid 'main-army)
              can-retreat-here?
              (not own-terr?)
              (not (eq? posture 'cheese-commit))
              (not enemy-ths-cleared?)
              (fl<= vanguard-enemy-dist 10.0) ; physics: <=10.0t close-range ambush
              (fl< sim-trade-ratio 0.45) ; physics: <0.45x catastrophic ambush wipeout
              (fl<= s-surv 0.15) ; physics: <=15% survival in commit
              (fl< (sim-verdict-commit-net-delta verdict0) -250.0))) ; physics: >=250 net resource loss
       (define soft-bleed-hold-active?
         (and (or inner-regroup-parity-hold? attrition-circuit-breaker? close-ambush-wipeout?)
              (not (and fortified-redirect-xy (not eff-stealth-blocked?)))))
       (define bleed-prefers-retreat?
         (or close-ambush-wipeout?
             (and (not inner-regroup-parity-hold?)
                  can-retreat-here?
                  (or active-combat-contact?
                      (fl<= vanguard-enemy-dist 24.0) ; physics: <=24.0t proximity pulls bleeding squad away
                      (fl> dist-to-stage-anchor 18.0))))) ; physics: >18.0t forward of staging anchor regroups home
       (define home-wall-integrity-frac
         (if (not own-terr?)
             1.0
             (for/fold ([min-wf 1.0]) ([ab (in-list (frame-perception-ally-tech-bldgs fp))])
               (define absym
                 (if (hash? ab)
                     (or (hash-ref ab 'type #f) (hash-ref ab 'unit-type #f))
                     (fp-entry-sym ab)))
               (if (not (memq absym '(pylon gateway warp-gate forge cybernetics-core shield-battery photon-cannon
                                      supply-depot supply-depot-lowered barracks bunker spine-crawler)))
                   min-wf
                   (let* ([bu (if (hash? ab) ab (fp-entry-unit ab))]
                          [wf (fl/ (fp-unit-total-hp bu 400.0)
                                   (flmax 1.0 (fp-unit-max-total-hp bu 400.0)))]) ; physics: default wall HP
                     (flmin min-wf (clamp-fl wf 0.0 1.0)))))))
       (define arbiter-spatial-ctx
         (make-tactical-arbiter-context
          #:enemy-threat-eta-sec
          (if (and (or own-terr? home-breach?)
                   (fl> vanguard-enemy-dist 0.0)
                   (fl< vanguard-enemy-dist 65.0)) ; physics: <=65.0t active enemy march into own territory threatens before spike
              (fl/ vanguard-enemy-dist 3.85) ; physics: ~3.85 tiles/sec standard SC2 ground march speed
              #f)
          #:our-spike-eta-sec (and pre-spike-window? imminent-spike-eta)
          #:choke-surface-ratio
          (if (and sub-critical-vs-heavy-turtle?
                   (not fortified-redirect-xy)
                   (not universal-stalemate-closeout-push?))
              0.35 ; physics: narrow fortified turtle choke restricts attacker surface arc
              1.0)
          #:wall-integrity-frac home-wall-integrity-frac
          #:undetected-hazard-risk (if p80-fog-push-block? 0.90 0.0) ; governor-param: P80 fog overhang risk weight
          #:reinf-linkup-eta-sec (if wave-muster-linkup-active? 12.0 0.0) ; physics: 12.0s wave-muster linkup horizon
          #:recent-bleed-severity (cond [close-ambush-wipeout? 1.0] [soft-bleed-hold-active? 0.92] [else 0.0])
          #:disabled-siege-bonus (if caster-disabled-siege-commit-bonus? 1.0 0.0)
          #:snowball-dom-drive (if pro-snowball-finisher-push? 1.0 0.0)))
       (define-values (arbiter-best-mode arbiter-scores-vec)
         (evaluate-tactical-arbiter-utilities
          #:iql-adv-vec iql-adv-vec
          #:r-eff-cvar r-eff-cvar
          #:r-vis r-vis
          #:r-req-commit-base r-req-commit-base
          #:s-surv s-surv
          #:first-loss-f first-loss-f
          #:upg-req-shift upg-req-shift
          #:econ-req-shift econ-req-shift
          #:spike-max-eta-sec PRE-SPIKE-HOLD-MAX-ETA-SEC
          #:raw-rec raw-rec
          #:local-vis-enemy-val local-vis-enemy-val
          #:own-terr? own-terr?
          #:can-retreat-here? can-retreat-here?
          #:safe-outside-danger-standoff? safe-outside-danger-standoff?
          #:vanguard-enemy-dist vanguard-enemy-dist
          #:dist-to-stage-anchor dist-to-stage-anchor
          #:bleed-prefers-retreat? bleed-prefers-retreat?
          #:b-schmitt-commit b-schmitt-commit
          #:b-schmitt-standoff b-schmitt-standoff
          #:b-schmitt-retreat b-schmitt-retreat
          #:context arbiter-spatial-ctx))
       (define j-commit   (flvector-ref arbiter-scores-vec 0))
       (define j-standoff (flvector-ref arbiter-scores-vec 1))
       (define j-retreat  (flvector-ref arbiter-scores-vec 2))
       (when (eq? sid 'main-army)
         (define tm-arb (hash-ref (squad-registry-tether-map reg) 0 #f))
         (when (hash? tm-arb)
           (hash-set! (squad-registry-tether-map reg) 0
                      (hash-set* tm-arb
                                 'iql-tactical-advantages iql-adv-vec
                                 'iql-cvar-arbiter-scores arbiter-scores-vec
                                 'iql-cvar-arbiter-mode arbiter-best-mode))))

       (define cap-lock-deadlock-closeout?
         (and (eq? sid 'main-army)
              (not skirmish-mode?)
              (>= sup-used-int 185) ; pro-data: >=185 supply cap-lock deadlock relief inside Hard Gate G2
              (or (not home-breach?) decisive-closeout-small-home-poke?)
              (not core-main-th-breached-10t?)
              (not early-wipe-disengage-active?)
              (not defend-outnumbered-disengage?)
              (not cohort-retreat-latched?)
              (not pure-weaponless-caster-squad?)
              (not eff-stealth-blocked?)
              (fl>= sim-trade-ratio 0.88))) ; governor-param: >=0.88x cap-locked closeout trade floor

       ;; Layer 5 Posture Arbitration:
       ;; Consolidated to 6 Hard Physical/Role-Contract Vetoes + Unified Continuous Twin-IQL + CVaR + Spatial/Timing Arbiter J(s, m)
       ;; (wave-muster cohesion, choke/turtle surface penalty, P80 fog uncertainty, disabled enemy siege surge, snowball finisher,
       ;; rolling 60s attrition, inner-regroup hold, and <=10t ambush breakoff now run continuously inside `arbiter-best-mode`).
       (define eff-rec
         (cond
           ;; H1: Dedicated harass-prong & energized Oracle / mineral-line harass role contract
           [(and is-harass-prong?
                 (or harass-threat-outranges-or-outguns?
                     harass-outnumbered-parity?
                     energized-oracle-harass?
                     harass-mineral-line-commit?))
            (if (or harass-threat-outranges-or-outguns? harass-outnumbered-parity?) 'retreat 'commit)]
           ;; H2: Absorbing endgame 0-army sweep, stalemate closeout, TvT >=22m leapfrog & >=185 cap-lock deadlock relief
           [(or winning-sweep-force-commit?
                air-corner-hunter-commit?
                universal-stalemate-closeout-push?
                tvt-late-closeout-push?
                cap-lock-deadlock-closeout?)
            'commit]
           ;; H3: Existential post-wipe / outnumbered survival disengage, 4.0s negative-slope cohort latch & >=2.5x own-base hold
           [(or early-wipe-disengage-active?
                defend-outnumbered-disengage?
                cohort-retreat-latched?
                (and global-army-dom-2.5x?
                     own-terr?
                     (not tank-line-suicide-hold?)
                     (not onbase-tank-sync-muster-hold?)
                     (fl>= local-vanguard-sup (fl* 1.25 local-vis-enemy-threat-sup)))) ; physics: >=2.5x army in own base holds home
            (cond
              [(or early-wipe-disengage-active? cohort-retreat-latched?) 'retreat]
              [defend-outnumbered-disengage? (if (eq? defend-outnumbered-next-state 'retreat) 'retreat 'standoff)]
              [(fl>= sim-trade-ratio 0.90) 'commit]
              [else 'standoff])]
           ;; H4: Zero-weapon caster & await-detector physical weapon/detection impossibility
           [(or pure-weaponless-caster-squad? (eq? raw-rec 'await-detector))
            (if caster-retreat-latched?
                'retreat
                (if pure-weaponless-caster-squad? 'standoff 'await-detector))]
           ;; H5: Physical zero-counter splash / static / burrowed-mine contact boundaries (Range-13 Tanks, Cannons/PF, <=6.5t Mine)
           [tank-line-suicide-hold?
            (if (and can-retreat-here?
                     (not sq-own-tank-backed?)
                     (fl<= vanguard-enemy-dist 13.5)) ; physics: <=13.5t inside Tank fire pulls non-Tank ground back
                'retreat
                'standoff)]
           [(or ling-cannon-wall-hold? pf-melee-suicide-hold?)
            (if (and can-retreat-here? (fl<= vanguard-enemy-dist 9.0)) ; physics: <=9.0t inside Cannon/PF fire pulls melee back
                'retreat
                'standoff)]
           [burrowed-mine-melee-hold?
            (if (and can-retreat-here? (fl<= vanguard-enemy-dist 6.5)) ; physics: <=6.5t inside Widow Mine trigger radius pulls back
                'retreat
                'standoff)]
           ;; H6: Explicit spatial path-bypass redirect & Version-C cheese-commit all-in contract
           [(or (and fortified-redirect-xy (not eff-stealth-blocked?))
                cheese-commit-launch-ok?)
            'commit]
           ;; Unified Continuous Twin-IQL + CVaR + Spatial/Timing Expected-Utility Arbiter across {commit, standoff, retreat}
           [else arbiter-best-mode]))

       (define decisive-cortex-drive?
         (or winning-sweep-force-commit?
             universal-stalemate-closeout-push?
             tvt-late-closeout-push?
             pro-snowball-finisher-push?
             cap-lock-deadlock-closeout?
             caster-disabled-siege-commit-bonus?
             (and (not midgame-blind-push-caution?)
                  (not p80-fog-push-block?)
                  (or (eq? posture 'cheese-commit)
                      fortified-redirect-xy
                      decisive-believed-lead?
                      cohesive-midgame-timing?
                      air-corner-hunter-commit?
                      (fl>= (fl- j-commit j-standoff) 0.16) ; governor-param: decisive Twin-IQL + CVaR commit advantage
                      (and enemy-ths-cleared?
                           (or (fl>= g-swp 0.35) (fl>= sup 16.0))) ; governor-param: cleared-TH endgame mop-up sweep drive
                      local-vanguard-commit-mass?))))

       (define reinf-pullback-sup-floor
         (flmin 14.0 (fl* 0.35 (flmax 16.0 local-vanguard-sup)))) ; pro-data: proportional 0.35 * max(16, vg_sup) capped at 14.0 sup
       (define anchored-siege-line-winning?
         (and (>= (count (lambda (ee) (eq? (fp-entry-sym ee) 'siege-tank-sieged)) ents) 3) ; physics: >=3 sieged Tanks form an anchored leapfrog line
              (fl>= sim-trade-ratio 1.15) ; governor-param: winning visible front trade holds Tank line instead of pulling leapfrog Tanks home
              (fl>= local-vanguard-sup (flmax 12.0 local-vis-enemy-threat-sup))))
       ;; A staging group can span several fights. Its center may be empty.
       ;; Count only combatants that have reached the proposed meeting point.
       (define (reinforcements-at-center?)
         (fl>= (combat-supply (filter (lambda (ee)
                                        (and (not (unit-staging-hold? ee))
                                             (arrived? ee rcx-now rcy-now)))
                                      reinf-ents-now))
               reinf-pullback-sup-floor))
       (define vanguard-pullback-to-reinforce?
         (and (eq? sid 'main-army)
              can-retreat-here?
              (not own-terr?)
              (not skirmish-mode?)
              (not (eq? posture 'cheese-commit))
              (not enemy-ths-cleared?)
              (not pro-snowball-finisher-push?)
              (not offbase-negative-slope-breakoff?)
              (not anchored-siege-line-winning?)
              (fl>= reinf-pending-sup reinf-pullback-sup-floor)
              (or (fl< local-vanguard-sup (fl* 0.85 local-enemy-threat-sup)) ; governor-param: <0.85x outnumbered outside own territory
                  (and (fl< sim-trade-ratio 0.85) ; governor-param: <0.85x losing sim trade while outnumbered outside own territory
                       (fl< local-vanguard-sup local-enemy-threat-sup)))))
       (define regroup-linkup-xy
         (if (and vanguard-pullback-to-reinforce?
                  (reinforcements-at-center?)
                  (not (fp-active-enemy-combat-within? fp rcx-now rcy-now 22.0))) ; physics: 22.0t enemy-clear reinforcement rendezvous
             (cons rcx-now rcy-now)
             stage-anchor))

       ;; Check if any weapon-reachable enemy threatens an owned structure within 16.0t (natural wall, cannons, production)
       (define enemy-near-any-bldg?
         (and home-breach?
              (let ([ag (frame-perception-ally-all-grid fp)]
                    [eg (frame-perception-enemy-all-grid fp)])
                (define av (spatial-grid-entries ag))
                (for/or ([i (in-range (spatial-grid-count ag))])
                  (define ae (vector-ref av i))
                  (and (fp-entry-bldg? ae)
                       (for/or ([ee (in-list (fp-grid-query-radius eg (fp-entry-x ae) (fp-entry-y ae) 16.0))]) ; physics: 16.0t structure defense perimeter
                         (and (not (hash-ref ENDGAME-NOISE-SYMS (fp-entry-sym ee) #f))
                              (or squad-has-aa? (not (enemy-rec-flying? ee))))))))))
       (define emergency-retreat-dwell?
         (and can-retreat-here?
              (or (and is-harass-prong? harass-threat-outranges-or-outguns?)
                  caster-retreat-latched?
                  outer-siege-regroup?
                  attrition-circuit-breaker?
                  sub-critical-vs-heavy-turtle?
                  vanguard-pullback-to-reinforce?
                  (eq? arbiter-best-mode 'retreat)
                  (fl< sim-trade-ratio 0.65)))) ; governor-param: heavily outgunned <0.65x uses fast retreat dwell
       (define req-commit-dwell
         (cond
           [(and is-harass-prong?
                 harass-threat-outranges-or-outguns?
                 (or harass-overwhelmed-115?
                     (fl<= harass-min-threat-dist CASTER-RETREAT-ENTER-DIST)))
            0] ; physics: instant 0f life-saving peel when >=1.15x defenders arrive or AA enters <=11.0t lethal zone
           [(or (and is-harass-prong? harass-threat-outranges-or-outguns?)
                caster-retreat-latched?)
            (if (< harass-latch-frame 0) 0 HARASS-MODE-MIN-DWELL-FRAMES)]
           [emergency-retreat-dwell? 8] ; governor-param: 8-frame (0.36s) emergency retreat dwell
           [else SQUAD-COMMIT-DWELL-FRAMES]))
       (define eff-retreat-dwell
         (if (or is-harass-prong? pure-weaponless-caster-squad? (eq? raw-rec 'await-detector))
             HARASS-MODE-MIN-DWELL-FRAMES
             SQUAD-RETREAT-DWELL-FRAMES))
       (define harass-recommit-ready?
         (or (not is-harass-prong?)
             (not harass-threat-outranges-or-outguns?)))
       (define spike-cohesive? (fl<= sp80 cohere-r))

       ;; Cliff-Reaper Anti-Chase: anchor melee-heavy home/natural squads (>= 0.55 melee share)
       ;; within 9.0t of friendly TownHall/mineral-line centroids unless an enemy Reaper is on the
       ;; same plateau and within 13.5 tiles of a friendly town hall or mineral line.
       (define-values (cliff-reaper-melee-anchor cliff-reaper-breach-xy)
         (let* ([n-ents (length ents)]
                [any-fly-sq? (for/or ([ee (in-list ents)]) (fp-entry-air? ee))]
                [melee-cnt
                 (for/sum ([ee (in-list ents)])
                   (if (memq (fp-entry-sym ee) '(zergling zealot baneling ultralisk dark-templar broodling))
                       1 0))]
                [defending-home-nat?
                 (and (pair? base-pts)
                      (or (eq? sid 'home-defense)
                          (fl<= (min-dist-to-own-bases cx cy) 38.0)))] ; physics: <=38.0t home/natural defense zone
                [melee-heavy?
                 (and (> n-ents 0)
                      (not any-fly-sq?)
                      defending-home-nat?
                      (< (- n-ents melee-cnt) 2) ; physics: >=2 ranged defenders (Stalkers/Adepts/Roaches/Queens) engage cliff Reapers instead of freezing
                      (fl>= (fl/ (exact->inexact melee-cnt) (exact->inexact n-ents)) 0.55))]) ; pro-data: >=0.55 melee share
           (if (not melee-heavy?)
               (values #f #f)
               (let* ([eg (frame-perception-enemy-all-grid fp)]
                      [near-es
                       (for/list ([ee (in-list (fp-grid-query-radius eg cx cy 28.0))] ; physics: 28.0t Reaper cliff harass scan
                                  #:when (let ([s (fp-entry-sym ee)])
                                           (and (not (hash-ref ENDGAME-NOISE-SYMS s #f))
                                                (not (entry-is-real-enemy-bldg? ee))
                                                (not (memq s '(scv probe drone drone-burrowed))))))
                         ee)]
                      [ne-cnt (length near-es)]
                      [reapers (filter (lambda (ee) (eq? (fp-entry-sym ee) 'reaper)) near-es)]
                      [r-cnt (length reapers)]
                      [r-val (fl* (exact->inexact r-cnt) 100.0)] ; physics: Reaper unit value 100
                      [near-e-val
                       (for/fold ([sv 0.0]) ([ee (in-list near-es)])
                         (fl+ sv (flmax 25.0 (sim-unit-profile-value (lookup-sim-unit-profile (fp-entry-sym ee))))))])
                 (if (or (= ne-cnt 0) (= r-cnt 0))
                     (values #f #f)
                     (let* ([mz-vals
                             (filter real?
                                     (for/list ([ee (in-list ents)])
                                       (define uh (fp-entry-unit ee))
                                       (and (hash? uh) (hash-ref uh 'z #f))))]
                            [rz-vals
                             (filter real?
                                     (for/list ([re (in-list reapers)])
                                       (define uh (fp-entry-unit re))
                                       (and (hash? uh) (hash-ref uh 'z #f))))]
                            [mz-mean
                             (if (pair? mz-vals)
                                 (fl/ (for/fold ([s 0.0]) ([v (in-list mz-vals)]) (fl+ s (to-fl v 8.0)))
                                      (exact->inexact (length mz-vals)))
                                 #f)]
                            [rz-mean
                             (if (pair? rz-vals)
                                 (fl/ (for/fold ([s 0.0]) ([v (in-list rz-vals)]) (fl+ s (to-fl v 8.0)))
                                      (exact->inexact (length rz-vals)))
                                 #f)]
                            [rcx (fl/ (for/fold ([s 0.0]) ([re (in-list reapers)]) (fl+ s (fp-entry-x re)))
                                      (exact->inexact r-cnt))]
                            [rcy (fl/ (for/fold ([s 0.0]) ([re (in-list reapers)]) (fl+ s (fp-entry-y re)))
                                      (exact->inexact r-cnt))]
                            [lone-offset?
                             (and (= r-cnt 1) (= ne-cnt 1) mz-mean rz-mean
                                  (fl>= (flabs (fl- rz-mean mz-mean)) 0.45))] ; physics: check any lone height offset against the base before pursuit
                            [reaper-dom?
                             (or (and (>= r-cnt 2) (fl>= r-val (fl* 0.60 (flmax 1.0 near-e-val)))) ; pro-data: >=2 Reapers & >=0.60 val
                                 lone-offset?)]
                            [ag (frame-perception-ally-all-grid fp)]
                            [th-hubs
                             (for/fold ([acc '()])
                                       ([th (in-list (append (frame-perception-ally-completed-ths fp)
                                                             (frame-perception-ally-ths fp)))])
                               (define bh (if (fp-entry? th) (fp-entry-unit th) th))
                               (if (not (hash? bh))
                                   acc
                                   (let* ([bx0 (rec-x bh cx)] [by0 (rec-y bh cy)]
                                          [bz0 (let ([zv (hash-ref bh 'z #f)]) (and (real? zv) (to-fl zv 8.0)))]
                                          [ws (filter (lambda (ae)
                                                        (define wz (hash-ref (fp-entry-unit ae) 'z #f))
                                                        (and (memq (fp-entry-sym ae) '(scv probe drone drone-burrowed))
                                                             (or (not bz0) (not (real? wz))
                                                                 (fl< (flabs (fl- (to-fl wz 8.0) bz0)) 0.45))))
                                                      (fp-grid-query-radius ag bx0 by0 11.0))] ; physics: 11.0t mineral line
                                          [wn (length ws)]
                                          [mcx0 (if (> wn 0) (fl/ (for/fold ([s 0.0]) ([w (in-list ws)]) (fl+ s (fp-entry-x w))) (exact->inexact wn)) bx0)]
                                          [mcy0 (if (> wn 0) (fl/ (for/fold ([s 0.0]) ([w (in-list ws)]) (fl+ s (fp-entry-y w))) (exact->inexact wn)) by0)])
                                     (cons (vector bx0 by0 bz0 mcx0 mcy0) acc))))]
                            [any-breached-reaper?
                             (and (pair? th-hubs)
                                  (for/or ([re (in-list reapers)])
                                    (define rx (fp-entry-x re)) (define ry (fp-entry-y re))
                                    (define ruh (fp-entry-unit re))
                                    (define rz (and (hash? ruh) (real? (hash-ref ruh 'z #f)) (to-fl (hash-ref ruh 'z 8.0) 8.0)))
                                    (and (for/or ([h (in-list th-hubs)])
                                           (define bx0 (vector-ref h 0)) (define by0 (vector-ref h 1)) (define bz0 (vector-ref h 2))
                                           (define mcx0 (vector-ref h 3)) (define mcy0 (vector-ref h 4))
                                           (and (if (and rz bz0)
                                                    (reaper-on-base-level? rz bz0)
                                                    (or (not (and rz mz-mean)) (reaper-on-base-level? rz mz-mean)))
                                                (fl<= (flmin (dist2d rx ry bx0 by0) (dist2d rx ry mcx0 mcy0)) 13.5))) ; physics: <=13.5t same-elevation plateau breach
                                         (cons rx ry))))]
                            [near-h (filter (lambda (h) (fl<= (dist2d cx cy (vector-ref h 0) (vector-ref h 1)) 32.0)) th-hubs)]
                            [h* (and (pair? th-hubs)
                                     (argmin (lambda (h) (dist2d rcx rcy (vector-ref h 0) (vector-ref h 1)))
                                             (if (pair? near-h) near-h th-hubs)))])
                       (cond
                         [(and reaper-dom? any-breached-reaper?)
                          (values #f any-breached-reaper?)]
                         [(and reaper-dom? h*)
                          (let* ([bx (vector-ref h* 0)] [by (vector-ref h* 1)]
                                 [mcx (vector-ref h* 3)] [mcy (vector-ref h* 4)]
                                 [gx (fl* 0.5 (fl+ bx mcx))] [gy (fl* 0.5 (fl+ by mcy))]
                                 [vx (fl- rcx gx)] [vy (fl- rcy gy)]
                                 [vd (flmax 1.0 (flsqrt (fl+ (fl* vx vx) (fl* vy vy))))]
                                 [step-out (flmin 3.5 (flmax 0.0 (fl- vd 4.0)))]) ; physics: <=9.0t TownHall/mineral-line anchor
                            (values (cons (fl+ gx (fl* step-out (fl/ vx vd)))
                                          (fl+ gy (fl* step-out (fl/ vy vd))))
                                    #f))]
                         [else (values #f #f)])))))))

        ;; Abandoned-proxy 'reinforce-staging auto-retreat (W46-O8a: recall ANY >30t forward cluster once posture != 'cheese-commit
        ;; and 0 grounded producers remain <=18t, excluding active convoys en route between home and a farther-forward main-army)
        (define en-route-to-forward-main?
          (and (pair? main-ents-now)
               (fl>= releasable-sup sq-wave-min-sup)
               (not post-retreat-rally-hold?)
               (not convoy-corridor-blocked?)
               (not (memq main-cur-order '(retreat)))
               (fl> (min-dist-to-own-bases mvx mvy) (fl+ (min-dist-to-own-bases cx cy) 4.0)) ; physics: main-army strictly farther forward
               (fl< (dist2d cx cy mvx mvy) (dist2d (car home-xy) (cdr home-xy) mvx mvy)))) ; physics: wave between home and forward main-army
        (define abandoned-proxy-reinforce?
          (and (eq? sid 'reinforce-staging)
               (not skirmish-mode?)
               (not (eq? posture 'cheese-commit))
               (pair? base-pts)
               (or (fl< releasable-sup sq-wave-min-sup) (pair? main-ents-now)) ; physics: full >=6-sup army promotes when main-army is empty
               (not en-route-to-forward-main?)
               (fl> (min-dist-to-own-bases cx cy) 30.0) ; physics: >30.0t from all owned grounded TownHalls
               (or (null? main-ents-now)
                   (fl> (dist2d cx cy mvx mvy) 18.0)) ; physics: >18.0t clear of forward main-army
               (not (for/or ([pe (in-list (frame-perception-ally-prod-bldgs fp))])
                      (define ph (if (fp-entry? pe) (fp-entry-unit pe) pe))
                      (define psym (if (fp-entry? pe) (fp-entry-sym pe) (rec-sym pe)))
                      (and (not (memq psym '(barracks-flying factory-flying starport-flying
                                              command-center-flying orbital-command-flying)))
                           (not (and (hash? ph) (eq? (hash-ref ph 'flying? #f) #t)))
                           (fl<= (dist2d cx cy (rec-x pe -999.0) (rec-y pe -999.0)) 18.0)))))) ; physics: 0 grounded producers within 18.0t

        (define battery-hold
          (and covered-natural (not outer-siege-regroup?)
               (not tank-line-suicide-hold?) (not pf-melee-suicide-hold?)
               (battery-line-outnumbered? fp nat-spine-xy)
               covered-natural))

        ;; Battery-leashed home-defense anchor (W45-OPEN-2: under 'defend-rush with <8.0 ground escort sup,
        ;; leash slow anti-armor cores (immortal, siege-tank, colossus) within <=10.0t of front ShieldBattery/Bunker)
        (define-values (battery-leash-anchor-xy battery-leash-enemy-xy)
          (if (not (and (eq? sid 'home-defense)
                        (eq? posture 'defend-rush)
                        (not last-stand-breach?)
                        (not skirmish-mode?)))
              (values #f #f)
              (let* ([slow-core?
                      (for/or ([ee (in-list ents)])
                        (memq (fp-entry-sym ee) '(immortal siege-tank siege-tank-sieged colossus)))]
                     [gnd-escort-sup
                      (for/fold ([es 0.0]) ([ee (in-list ents)])
                        (define s (fp-entry-sym ee))
                        (if (or (fp-entry-air? ee)
                                (memq s '(scv probe drone drone-burrowed
                                          immortal siege-tank siege-tank-sieged colossus)))
                            es
                            (fl+ es (flmax 0.5 (fp-entry-sup ee)))))]
                     [sustain-cands
                      (for/fold ([acc '()]) ([sd (in-list (frame-perception-ally-static-def fp))])
                        (define sh (if (fp-entry? sd) (fp-entry-unit sd) sd))
                        (define ssym (if (fp-entry? sd) (fp-entry-sym sd) (rec-sym sd)))
                        (define prog (if (hash? sh) (to-fl (or (hash-ref sh 'build-progress #f) (hash-ref sh 'progress 1.0)) 1.0) 1.0))
                        (if (and (or (eq? ssym 'bunker)
                                     (and (eq? ssym 'shield-battery) (ready-battery? sh)))
                                 (fl>= prog 0.999)
                                 (fl<= (min-dist-to-own-bases (rec-x sd -999.0) (rec-y sd -999.0)) 36.0)) ; physics: <=36t owned-base battery/bunker
                            (cons (cons (rec-x sd (car stage-anchor)) (rec-y sd (cdr stage-anchor))) acc)
                            acc))])
                (if (or (not slow-core?) (fl>= gnd-escort-sup 8.0) (null? sustain-cands)) ; pro-data: <8.0 ground escort supply activates battery leash
                    (values #f #f)
                    (let* ([ref-x (if (pair? squad-home-enemies) (rec-x (car squad-home-enemies) enemy-main-x) enemy-main-x)]
                           [ref-y (if (pair? squad-home-enemies) (rec-y (car squad-home-enemies) enemy-main-y) enemy-main-y)]
                           [front-anc (argmin (lambda (p) (dist2d (car p) (cdr p) ref-x ref-y)) sustain-cands)]
                           [in-leash-he
                            (for/or ([he (in-list squad-home-enemies)])
                              (define hx0 (rec-x he -999.0))
                              (define hy0 (rec-y he -999.0))
                              (and (or (fl<= (dist2d hx0 hy0 (car front-anc) (cdr front-anc)) BATTERY-LEASH-MAX-DIST-TILES)
                                       (and (fl>= sim-trade-ratio 2.0) ; governor-param: >=2.0x overwhelming local advantage intercepts base-breaching raider
                                            (fl<= (min-dist-to-own-bases hx0 hy0) 11.0))) ; physics: <=11.0t active TownHall/mineral-line breach
                                   (cons hx0 hy0)))])
                      (values front-anc in-leash-he))))))

        (define eff-standoff-r
          (cond
            [tank-line-suicide-hold?
             (flmax standoff-r (if sq-own-tank-backed? 14.5 15.5))] ; physics: 14.5t TvT pre-siege Tank line vs >=15.5t non-Tank safe staging
            [onbase-tank-sync-muster-hold?
             (flmax standoff-r 15.5)] ; physics: >=15.5t safe muster outside >=4..5 Sieged Tank firing umbrella
            [(and enemy-tempest-28t? (not (eq? eff-rec 'commit)))
             (flmax standoff-r COHORT-RETREAT-TEMPEST-CLEAR-DIST)] ; physics: >=16.5t safe staging outside 14.0t Tempest range
            [burrowed-mine-melee-hold?
             (flmax standoff-r 8.5)] ; physics: >=8.5t safe melee hold outside 6.5t Widow Mine trigger radius
            [(and enemy-splash-deathball-present? sq-ground-army? (not (eq? eff-rec 'commit)))
             (flmax standoff-r DEATHBALL-SAFE-STANDOFF-TILES)] ; physics: >=15.0t safe staging outside deathball splash range
            [siege-approach-regroup-hold?
             (flmax standoff-r eff-siege-regroup-standoff)] ; physics: >=15.5..16.5t safe staging rally outside Siege Tank / Tempest / Cyclone / Mine range
            [(and upg-cvar-active? enemy-terran-mech-or-biotank? (not (eq? eff-rec 'commit)))
             (flmax standoff-r 15.0)] ; physics: >=15.0t safe staging outside upgraded Tank/Thor/Bio firing line
            [ling-cannon-wall-hold?  (flmax standoff-r 12.0)] ; physics: >=12.0t safe staging outside 7.0t Photon Cannon range
            [pf-melee-suicide-hold?  (flmax standoff-r 10.5)] ; physics: >=10.5t safe staging outside 7.0t Planetary Fortress range
            [else standoff-r]))

        ;; Gather the main force until the opening signals its attack.
        ;; Defense, local fights and separate scouting squads stay live.
        (define staging-opening?
          (and (eq? posture 'cheese-build)
               (eq? sid 'main-army)
               (not skirmish-mode?)
               (not home-breach?)
               (not active-combat-contact?)))
        (define next-state
          (cond
            [staging-opening? 'stage]
            [cliff-reaper-melee-anchor 'stage]
            [is-caster-excursion-squad?
             (if (fl<= vanguard-enemy-dist 6.5) ; physics: <=6.5t lethal point-blank close threat peels caster excursion back
                 'retreat
                 'stage)]
            [(or winning-sweep-force-commit? universal-stalemate-closeout-push? tvt-late-closeout-push? cap-lock-deadlock-closeout?) 'commit]
            [(eq? sid 'reinforce-staging)
             (define reinf-offbase-target-hot?
               (and (pair? main-ents-now)
                    (not home-breach?)
                    (not skirmish-mode?)
                    (not (eq? posture 'cheese-commit))
                    (not zero-army-endgame-cleanup?)
                    (not winning-endgame-sweep-active?)
                    (not (point-in-own-territory? mvx mvy base-pts))
                    (fp-active-enemy-combat-within? fp mvx mvy OFFBASE-MUSTER-ENEMY-CLEAR-DIST)))
             (cond
               [abandoned-proxy-reinforce? 'retreat]
               [(or post-retreat-rally-hold? home-def-trickle-muster-hold?
                    outer-base-wave-muster-hold? onbase-tank-sync-muster-hold?
                    hd-early-wipe-latched? hd-def-outnumbered-latched?
                    hd-cohort-retreat-latched? main-cohort-retreat-now?
                    offensive-rally-muster-hold?)
                'regroup]
               [proxy-stage 'stage]
               [(and convoy-ready?
                     (not main-active-front?)
                     (not reinf-offbase-target-hot?) ; physics: regroup at forward muster before entering <=14t enemy weapon range
                     (not (memq main-cur-order '(retreat regroup)))
                     (not (eq? eff-rec 'retreat)))
                'commit]
               [(and convoy-formed?
                     (fl>= releasable-sup sq-wave-min-sup)
                     can-stage?
                     (not (or outer-siege-regroup? home-camp-counter-wave-hold? home-def-trickle-muster-hold?
                              outer-base-wave-muster-hold? onbase-tank-sync-muster-hold? hd-def-outnumbered-latched?
                              hd-cohort-retreat-latched? main-cohort-retreat-now?
                              offensive-rally-muster-hold?))
                     (not (eq? eff-rec 'retreat)))
                'stage]
               [else 'regroup])]
            [(eq? sid 'home-defense)
             (cond
               [early-wipe-disengage-active?
                'retreat]
               [defend-outnumbered-disengage?
                defend-outnumbered-next-state]
               [cohort-retreat-latched?
                'retreat]
               [inner-regroup-parity-hold?
                'stage]
               [outer-siege-regroup?
                (if (and (fl<= enemy-dist 24.0)
                         (fl> dist-to-stage-anchor 11.0)
                         (not (and (eq? prev-state 'retreat)
                                   (>= dwell OWN-BASE-RETREAT-MAX-DWELL-FRAMES)))) ; physics: <=24t of outer siege & >11t from spine, capped at 8.0s dwell
                    'retreat
                    'stage)]
               [(or home-def-trickle-muster-hold? outer-base-wave-muster-hold? onbase-tank-sync-muster-hold?)
                (if (fl> (dist2d cx cy (car rear-muster-anchor) (cdr rear-muster-anchor)) 10.0) ; physics: >10.0t pull back to rear muster
                    'regroup
                    'stage)]
               [(or tank-line-suicide-hold? pf-melee-suicide-hold?)
                (if (and (fl<= enemy-dist 15.5) can-retreat-here?) ; physics: <=15.5t inside Tank/PF kill envelope pulls back
                    'retreat
                    'stage)]
               [battery-hold 'stage]
               [battery-leash-anchor-xy
                (if battery-leash-enemy-xy 'commit 'stage)]
               [(and (pair? squad-home-enemies)
                     (or last-stand-breach?
                         (eq? eff-rec 'commit)
                         squad-home-raider-26?
                         enemy-near-any-bldg?
                         (fl<= enemy-dist 26.0))) ; physics: 26.0t weapon-reachable base/mineral-line intercept radius
                'commit]
               [else 'stage])]
           [skirmish-mode?
            (cond
              [(eq? eff-rec 'commit) 'commit]
              [(and (eq? eff-rec 'retreat) can-retreat-here?) 'retreat]
              [else 'stage])]
           [(and (eq? sid 'main-army)
                 outer-siege-regroup?
                 (not own-base-winning-or-equal?)
                 (not (and tank-line-suicide-hold? sq-own-tank-backed?)))
            (if (and (fl<= enemy-dist 24.0)
                     (fl> dist-to-stage-anchor 11.0)
                     (not (and (eq? prev-state 'retreat)
                               (>= dwell OWN-BASE-RETREAT-MAX-DWELL-FRAMES)))) ; physics: <=24t of outer siege & >11t from spine, capped at 8.0s dwell
                'retreat
                'stage)]
           [else
            (define safety-floor (macro-tactical-intent-army-safety-floor intent))
            (define safety-hold-lock?
              (and can-reinforce-army?
                   (fl> safety-floor 100.0) ; governor-param: explicit macro convergence hold lock (e.g. T3/upgrade ETA)
                   (fl< sup safety-floor)
                   (not timing-go?)
                   (not tvt-late-closeout-push?)
                   (not universal-stalemate-closeout-push?)
                   (not pro-snowball-finisher-push?)
                   (not cap-lock-deadlock-closeout?)
                   (fl< g-swp 0.85))) ; governor-param: maxed sweep overrides stale hold lock
            (define forward-deployed-no-rear-convoy?
              (and (not own-terr?)
                   (fl< reinf-pending-sup 12.0) ; pro-data: <12.0 rear reinforcement supply waiting at home
                   (fl>= local-vanguard-sup 36.0) ; pro-data: >=36.0 cohesive forward army already across map
                   (fl>= local-vanguard-sup (fl* 0.85 local-vis-enemy-threat-sup)))) ; governor-param: >=0.85x local visible parity
            (define min-expedition-sup
              (flmax (if active-power-spike? 16.0 22.0) ; pro-data: minimum cohesive expedition supply (16 spike, 22 standard)
                     (if midgame-blind-push-caution? 44.0 0.0) ; pro-data: >=44.0 supply floor before <8:30 >90s blind push
                     (if (and (eq? sid 'main-army)
                              can-reinforce-army?
                              (not home-breach?)
                              (or (not active-power-spike?) (fl>= worker-cnt-fl 44.0))) ; pro-data: >=44 workers enforce macro regroup floor
                         (if forward-deployed-no-rear-convoy?
                             (flmin 36.0 regroup-sup-floor) ; pro-data: keep >=36-sup unsplit forward push advancing
                             regroup-sup-floor)
                         0.0)
                     (if (and sub-critical-vs-heavy-turtle? (not fortified-redirect-xy))
                        critical-mass-army-sup
                        0.0)))
            (define safety-expedition-sup
              (if (or active-power-spike? decisive-believed-lead? tvt-late-closeout-push? pro-snowball-finisher-push? (fl>= local-vanguard-sup 32.0)) ; pro-data: >=32 local vanguard supply floor
                  0.0
                  (flmin 24.0 (fl* 0.85 safety-floor)))) ; governor-param: 0.85 * safety-floor expedition floor capped at 24 sup
            (define midmap-favorable-contact?
              (and (not own-terr?)
                   (not midgame-blind-push-caution?)
                   (not sub-critical-vs-heavy-turtle?)
                   (not vanguard-pullback-to-reinforce?)
                   active-combat-contact?
                   (eq? raw-rec 'commit)))
            (define expedition-mass-ok?
              (or caster-disabled-siege-commit-bonus?
                  (and (not midgame-blind-push-caution?)
                       (or (not (eq? sid 'main-army))
                           (and raid-base harass-mineral-line-commit?)
                           (and obj-in-own-terr? (not outer-siege-regroup?))
                           skirmish-mode?
                           (eq? posture 'cheese-commit)
                           tvt-late-closeout-push?
                           pro-snowball-finisher-push?
                           fortified-redirect-xy
                           air-corner-hunter-commit?
                           enemy-ths-cleared?
                           prolonged-mined-out-silence?
                           cohesive-greed-punish?
                           decisive-believed-lead?
                           local-vanguard-siege-breaker-mass?
                           (and heavy-capital-or-siege-turtle?
                                (or turtle-outer-base-bypass?
                                    (and (eq? raw-rec 'commit)
                                         (fl>= sim-trade-ratio turtle-schmitt-thresh))))
                           midmap-favorable-contact?
                           (and (or precontact-coh-timed-out? siege-regroup-timed-out?)
                                (fl>= sup min-expedition-sup)
                                (fl>= sup safety-expedition-sup))
                           (and (fl>= local-vanguard-sup min-expedition-sup)
                                (fl>= local-vanguard-sup safety-expedition-sup))))))
            (define entrenched-siege-reentry-ok?
              (or caster-disabled-siege-commit-bonus?
                  turtle-outer-base-bypass?
                  fortified-redirect-xy
                  cheese-commit-launch-ok?
                  tvt-late-closeout-push?
                  pro-snowball-finisher-push?
                  (not (or heavy-capital-or-siege-turtle? (fl>= vis-siege-cnt 2.0))) ; pro-data: >=2 visible entrenched siege
                  local-vanguard-siege-breaker-mass?
                  (fl>= sim-trade-ratio 1.18))) ; governor-param: >=1.18x Schmitt upper band to re-enter commit vs siege
            (define own-terr-intercept-ok?
              (and own-terr?
                   (not outer-siege-regroup?)
                   (not inner-regroup-parity-hold?)
                   (not outer-base-wave-muster-hold?)
                   (not onbase-tank-sync-muster-hold?)
                   (not early-wipe-disengage-active?)
                   (not defend-outnumbered-disengage?)
                   (not cohort-retreat-latched?)
                   (not precontact-cohesion-hold?)
                   (not siege-approach-regroup-hold?)
                   (not offbase-drip-feed-muster-hold?)
                   (not deathball-fragmented-cohesion-hold?)
                   (not (and enemy-tempest-28t? (not (eq? eff-rec 'commit))))
                   (not burrowed-mine-melee-hold?)
                   (or last-stand-breach?
                       (and (not tank-line-suicide-hold?)
                            (not pf-melee-suicide-hold?)))
                   (not (and is-harass-prong? harass-threat-outranges-or-outguns?))
                   (pair? squad-home-enemies)
                   (or last-stand-breach?
                       squad-home-raider-26?
                       (fl<= enemy-dist 26.0)))) ; physics: 26.0t own-territory holdable invader intercept
            (define close-lethal-retreat?
              (and (eq? eff-rec 'retreat)
                   can-retreat-here?
                   (fl<= enemy-dist 13.0) ; physics: <=13.0t inside Siege Tank / Lurker weapon kill zone
                   (fl>= vis-siege-cnt 4.0) ; pro-data: >=4 entrenched siege threats require Blink/escape retreat micro first
                   (fl< sim-trade-ratio 0.30))) ; governor-param: <0.30x catastrophic siege slaughter escapes before regroup link-up
            (define pulling-back-to-linkup?
              (and vanguard-pullback-to-reinforce?
                   (not close-lethal-retreat?)
                   (fl> (dist2d cx cy (car regroup-linkup-xy) (cdr regroup-linkup-xy)) 10.0))) ; physics: >10.0t walking back to link-up
            (case prev-state
              [(regroup)
               (cond
                 [pulling-back-to-linkup? 'regroup]
                 [early-wipe-disengage-active? 'retreat]
                 [defend-outnumbered-disengage? defend-outnumbered-next-state]
                 [cohort-retreat-latched? 'retreat]
                 [inner-regroup-parity-hold? 'stage]
                 [(or onbase-tank-sync-muster-hold?
                      (and outer-base-wave-muster-hold? (not own-base-winning-or-equal?)))
                  (if (fl> (dist2d cx cy (car rear-muster-anchor) (cdr rear-muster-anchor)) 10.0) 'regroup 'stage)]
                 [(or siege-approach-regroup-hold?
                      offbase-drip-feed-muster-hold?)
                  'stage]
                 [(or (and (eq? eff-rec 'commit)
                           expedition-mass-ok?
                           (not safety-hold-lock?)
                           harass-recommit-ready?
                           (or decisive-cortex-drive?
                               (and active-power-spike? spike-cohesive?)
                               is-harass-prong?
                               (fl<= enemy-dist 18.0) ; physics: immediate combat contact skips pre-march stage dwell
                               (and (fl<= sp80 cohere-r)
                                    (>= dwell SQUAD-STAGE-DWELL-FRAMES)
                                    (or timing-go?
                                        (fl> adv-iql-push 0.15) ; governor-param: positive Twin-IQL push advantage unlocks muster-to-commit
                                        (fl>= (if (or precontact-coh-timed-out? siege-regroup-timed-out?) sup local-vanguard-sup)
                                              safety-floor)))))
                      own-terr-intercept-ok?)
                  'commit]
                 [(and (eq? eff-rec 'retreat) can-retreat-here?) 'retreat]
                 [(or (fl<= sp80 cohere-r) (fl<= enemy-dist 20.0)) ; physics: never yank frontline units home in regroup
                  'stage]
                 [else 'regroup])]
              [(stage)
               (cond
                 [early-wipe-disengage-active? 'retreat]
                 [defend-outnumbered-disengage? defend-outnumbered-next-state]
                 [cohort-retreat-latched? 'retreat]
                 [inner-regroup-parity-hold? 'stage]
                 [(or onbase-tank-sync-muster-hold?
                      siege-approach-regroup-hold?
                      offbase-drip-feed-muster-hold?
                      (and outer-base-wave-muster-hold? (not own-base-winning-or-equal?)))
                  'stage]
                 [(and pulling-back-to-linkup? (>= dwell SQUAD-STAGE-DWELL-FRAMES))
                  'regroup]
                 [(or own-terr-intercept-ok?
                      (and (eq? eff-rec 'commit)
                           expedition-mass-ok?
                           entrenched-siege-reentry-ok?
                           (not safety-hold-lock?)
                           harass-recommit-ready?
                           (or (>= dwell (if (or is-harass-prong? pure-weaponless-caster-squad?)
                                             (if (< harass-latch-frame 0) SQUAD-STAGE-DWELL-FRAMES HARASS-MODE-MIN-DWELL-FRAMES)
                                             SQUAD-STAGE-DWELL-FRAMES))
                               decisive-cortex-drive?
                               (and active-power-spike? spike-cohesive?)
                               (and is-harass-prong? (< harass-latch-frame 0))
                               (and (not is-harass-prong?) (fl<= enemy-dist 18.0))) ; physics: immediate combat contact commits without 18f wait
                           (or timing-go?
                               decisive-cortex-drive?
                               (fl> adv-iql-push 0.15) ; governor-param: positive Twin-IQL push advantage unlocks stage-to-commit
                               is-harass-prong?
                               (fl>= (if (or precontact-coh-timed-out? siege-regroup-timed-out?) sup local-vanguard-sup)
                                     safety-floor)
                               (fl<= enemy-dist (flmax 18.0 eff-standoff-r)))))
                  'commit]
                 [(and (eq? eff-rec 'retreat) can-retreat-here?)
                  'retreat]
                 [else 'stage])]
              [(commit)
               (define min-commit-stage-dwell
                 (if active-combat-contact? 36 SQUAD-STAGE-DWELL-FRAMES)) ; governor-param: >=36f (1.6s) dwell under contact
               (cond
                 [(and vanguard-pullback-to-reinforce?
                       (not close-lethal-retreat?)
                       (>= dwell req-commit-dwell))
                  'regroup]
                 [early-wipe-disengage-active? 'retreat]
                 [defend-outnumbered-disengage? defend-outnumbered-next-state]
                 [cohort-retreat-latched? 'retreat]
                 [(or (and tank-line-suicide-hold?
                           (not (and (or tvt-late-closeout-push? pro-snowball-finisher-push?) sq-own-tank-backed?))
                           (not universal-stalemate-closeout-push?))
                      (and ling-cannon-wall-hold? (not universal-stalemate-closeout-push?))
                      (and pf-melee-suicide-hold? (not universal-stalemate-closeout-push?))
                      (and sub-critical-vs-heavy-turtle?
                           (not fortified-redirect-xy)
                           (not universal-stalemate-closeout-push?))
                      (and deathball-fragmented-cohesion-hold? (not siege-regroup-timed-out?) (not universal-stalemate-closeout-push?))
                      (and burrowed-mine-melee-hold? (not universal-stalemate-closeout-push?))
                      (and precontact-cohesion-hold? (not siege-regroup-timed-out?) (not tvt-late-closeout-push?) (not universal-stalemate-closeout-push?) (not pro-snowball-finisher-push?))
                      siege-approach-regroup-hold?
                      offbase-drip-feed-muster-hold?
                      onbase-tank-sync-muster-hold?
                      (and outer-base-wave-muster-hold? (not own-base-winning-or-equal?)))
                  (if (and (eq? eff-rec 'retreat) can-retreat-here?) 'retreat 'stage)]
                 ;; An unopposed march did not commit us to the fight
                 ;; we have just discovered. Reassess before the first wrap.
                 [(and (eq? sid 'main-army) (not own-terr?) active-combat-contact?
                       (memq eff-rec '(standoff retreat))
                       (fl< (sim-verdict-commit-net-delta verdict0)
                            (sim-verdict-retreat-net-delta verdict0))
                       (let ([prior (squad-record-verdict sq)])
                         (and prior (eq? (sim-verdict-recommended-action prior) 'commit)
                              (zero? (sim-verdict-priority-enemy-tag prior))
                              (fl= (sim-verdict-commit-net-delta prior) 0.0)
                              (fl= (sim-verdict-retreat-net-delta prior) 0.0))))
                  (if (and (eq? eff-rec 'retreat) can-retreat-here?) 'retreat 'stage)]
                 [(and (eq? eff-rec 'retreat)
                       can-retreat-here?
                       (>= dwell req-commit-dwell))
                  'retreat]
                 [(and (or pre-spike-window?
                           econ-lead-hold-margin?
                           attrition-circuit-breaker?)
                       (not (eq? eff-rec 'commit))
                       (not tvt-late-closeout-push?)
                       (not pro-snowball-finisher-push?)
                       (fl> enemy-dist 14.0) ; physics: >14.0t outside short-range contact holds stage/contain
                       (or (not active-combat-contact?) (>= dwell 36))) ; governor-param: >=36f hysteresis under contact
                  'stage]
                 [(and (not (eq? eff-rec 'commit))
                       (or (fl> enemy-dist eff-standoff-r)
                           (fl>= eff-standoff-r 15.0)) ; physics: step back to >=15.0..16.5t standoff when outgunned by Tempest/siege/splash
                       (or (fl>= eff-standoff-r 15.0)
                           (>= dwell min-commit-stage-dwell)))
                  'stage]
                 [(and (not expedition-mass-ok?)
                       (fl> enemy-dist 18.0) ; physics: <expedition-mass pulls back once >18.0t clear of close contact
                       (>= dwell SQUAD-STAGE-DWELL-FRAMES))
                  (if (fl>= reinf-pending-sup reinf-pullback-sup-floor) 'regroup 'stage)]
                 [else 'commit])]
              [(retreat)
               (cond
                 [early-wipe-disengage-active? 'retreat]
                 [defend-outnumbered-disengage? defend-outnumbered-next-state]
                 ;; Keep the alternate target, but only launch after the
                 ;; withdrawal clears. Otherwise commit sends us right back.
                 [cohort-retreat-latched? 'retreat]
                 [(and (eq? eff-rec 'commit)
                       fortified-redirect-xy
                       (not onbase-tank-sync-muster-hold?)
                       (not caster-retreat-latched?))
                  'commit]
                 [inner-regroup-parity-hold? 'stage]
                 [(or own-base-winning-or-equal? main-own-terr-pooled-winning?)
                  (if (and (eq? eff-rec 'commit) (not safety-hold-lock?) (not onbase-tank-sync-muster-hold?))
                      'commit
                      'stage)]
                 [(and global-army-dom-2.5x?
                       (not caster-retreat-latched?)
                       (or own-terr?
                           (>= dwell 224) ; governor-param: 10.0s (224f) max non-wipe retreat dwell for >=2.5x dominant army
                           (fl>= local-vanguard-sup (flmax 32.0 (fl* 1.50 local-vis-enemy-threat-sup))))) ; pro-data: dominant local vanguard exits retreat
                  (if (and (not safety-hold-lock?)
                           (not tank-line-suicide-hold?)
                           (not onbase-tank-sync-muster-hold?)
                           (not ling-cannon-wall-hold?)
                           (not pf-melee-suicide-hold?)
                           (not (and upg-cvar-active? (not (eq? eff-rec 'commit))))
                           (not (and precontact-cohesion-hold? (not tvt-late-closeout-push?) (not universal-stalemate-closeout-push?)))
                           (fl>= sim-trade-ratio 0.90)) ; governor-param: >=0.90x trade commits cleanly; else stages to group
                      'commit
                      'stage)]
                 [(and pulling-back-to-linkup? (>= dwell 8)) ; governor-param: 8f fast link-up pullback into regroup
                  'regroup]
                 [(and (eq? eff-rec 'commit)
                       (not onbase-tank-sync-muster-hold?)
                       (not (and is-harass-prong? harass-threat-outranges-or-outguns?))
                       (not caster-retreat-latched?)
                       (or (and (not is-harass-prong?)
                                (not pure-weaponless-caster-squad?)
                                (fl<= enemy-dist 14.0)) ; physics: combat army punishes newly exposed close host/siege target
                           (and expedition-mass-ok?
                                (not safety-hold-lock?)
                                harass-recommit-ready?
                                (or decisive-cortex-drive? is-harass-prong? (fl>= sim-trade-ratio 1.15)) ; governor-param: critical-mass / clear-harass release
                                (>= dwell eff-retreat-dwell))))
                  'commit]
                 [(and own-terr?
                       (not is-harass-prong?)
                       (not pure-weaponless-caster-squad?)
                       (not caster-retreat-latched?)
                       (or (and (fl<= dist-to-stage-anchor 10.0) ; physics: <=10.0t arrival at safe inner staging anchor
                                (not (and active-combat-contact? (fl<= vanguard-enemy-dist 10.0))) ; physics: zero close lethal fire
                                (>= dwell SQUAD-STAGE-DWELL-FRAMES))
                           (>= dwell OWN-BASE-RETREAT-MAX-DWELL-FRAMES)))
                  (if (and (eq? eff-rec 'commit)
                           (not onbase-tank-sync-muster-hold?)
                           (fl>= sim-trade-ratio DEFEND-OUTNUMBERED-EXIT-PARITY)
                           (not safety-hold-lock?)
                           (not (and precontact-cohesion-hold? (not tvt-late-closeout-push?) (not universal-stalemate-closeout-push?))))
                      'commit
                      'stage)]
                 [(and (not outer-siege-regroup?)
                       (not (and is-harass-prong? harass-threat-outranges-or-outguns?))
                       (not caster-retreat-latched?)
                       (for/or ([pt (in-list base-pts)])
                         (fl<= (dist2d cx cy (car pt) (cdr pt)) 30.0)) ; physics: 30.0t inner base arrival exits retreat cleanly
                       (>= dwell eff-retreat-dwell))
                  'stage]
                 [(and (fl<= dist-to-stage-anchor 12.0) ; physics: arrived at rearward staging pocket
                       (not (and is-harass-prong? harass-threat-outranges-or-outguns?))
                       (not pure-weaponless-caster-squad?)
                       (>= dwell eff-retreat-dwell))
                  'stage]
                 [(and (eq? eff-rec 'commit)
                       (not (and is-harass-prong? harass-threat-outranges-or-outguns?))
                       (not caster-retreat-latched?)
                       (>= dwell eff-retreat-dwell))
                  'stage]
                 [(and (fl>= enemy-dist
                             (cond
                               [is-harass-prong? HARASS-RETREAT-EXIT-DIST]
                               [caster-or-stealth-gated? CASTER-RETREAT-EXIT-DIST]
                               [else 30.0])) ; physics: 24t harass / 16t caster Schmitt exit vs 30.0t army clearance
                       (not (eq? eff-rec 'retreat))
                       (not (and is-harass-prong? harass-threat-outranges-or-outguns?))
                       (not caster-retreat-latched?)
                       (>= dwell eff-retreat-dwell))
                  (if (or is-harass-prong? caster-or-stealth-gated?) 'stage 'regroup)]
                 [else 'retreat])]
              [else 'stage])]))

       (unless (eq? next-state prev-state)
         (set-squad-record-state! sq next-state)
         (set-squad-record-state-entered-frame! sq frame)
         (when (and (eq? sid 'main-army) (eq? next-state 'retreat) (not skirmish-mode?))
           (hash-set! v-sweep-ht 'main-retreat-wipe-lock-until (+ frame POST-RETREAT-RALLY-HOLD-FRAMES))))

       ;; Compute standoff or retreat anchor coordinates (stage at home choke when holding against distant fog)
       (define forward-siege-contain-active?
         (and (not own-terr?)
              (fl> dist-to-stage-anchor SIM-ENGAGE-HORIZON-TILES)
              (>= (for/sum ([ee (in-list ents)])
                    (if (memq (fp-entry-sym ee)
                              '(siege-tank siege-tank-sieged lurker lurker-mp lurker-burrowed lurker-mp-burrowed))
                        1
                        0))
                  4))) ; pro-data: >=4 deployed Siege Tanks / Lurkers hold forward contain line through brief fog transitions
       (define hold-home-pocket?
         (and (not skirmish-mode?)
              (not forward-siege-contain-active?)
              (fl> enemy-dist SIM-ENGAGE-HORIZON-TILES)
              (or (not (eq? eff-rec 'commit))
                  (and owm (not obj-in-own-terr?)))))
       (define-values (ax ay)
         (case next-state
           [(regroup)
            (cond
              [defend-outnumbered-disengage?
               (values (car def-retreat-anchor) (cdr def-retreat-anchor))]
              [(and (or home-def-trickle-muster-hold? outer-base-wave-muster-hold? onbase-tank-sync-muster-hold?
                        hd-def-outnumbered-latched? hd-cohort-retreat-latched? main-cohort-retreat-now?)
                    (memq sid '(home-defense main-army reinforce-staging)))
               (values (car rear-muster-anchor) (cdr rear-muster-anchor))]
              [vanguard-pullback-to-reinforce?
               (values (car regroup-linkup-xy) (cdr regroup-linkup-xy))]
              [else
               (values (car stage-anchor) (cdr stage-anchor))])]
           [(retreat)
            (cond
              [(or cohort-retreat-latched? inner-regroup-parity-hold?)
               (values (car inner-regroup-anchor) (cdr inner-regroup-anchor))]
              [(or early-wipe-disengage-active? defend-outnumbered-disengage?)
               (values (car def-retreat-anchor) (cdr def-retreat-anchor))]
              [(and is-harass-prong? (fl<= dist-to-stage-anchor 14.0)) ; physics: retreat deep to Main when AA chases past Natural
               (values (car home-xy) (cdr home-xy))]
              [else
               (values (car stage-anchor) (cdr stage-anchor))])]
           [(stage)
            (define-values (tx ty)
              (if (and near-armed-e
                       (fl< (dist2d cx cy (fp-entry-x near-armed-e) (fp-entry-y near-armed-e))
                            (dist2d cx cy eval-x eval-y)))
                  (values (fp-entry-x near-armed-e) (fp-entry-y near-armed-e))
                  (values eval-x eval-y)))
            (define dx (fl- cx tx))
            (define dy (fl- cy ty))
            (define d (flmax 1.0 (flsqrt (fl+ (fl* dx dx) (fl* dy dy)))))
            (cond
              [staging-opening?
               (define anchor (or opening-rally stage-anchor))
               (values (car anchor) (cdr anchor))]
              [is-caster-excursion-squad?
               (values (car caster-excursion-obj-xy) (cdr caster-excursion-obj-xy))]
              [(eq? sid 'reinforce-staging)
               (values (car squad-obj) (cdr squad-obj))]
              [(and inner-regroup-parity-hold? (eq? next-state 'stage))
               (values (car inner-regroup-anchor) (cdr inner-regroup-anchor))]
              [(and defend-outnumbered-disengage? (eq? next-state 'stage))
               (values (car def-retreat-anchor) (cdr def-retreat-anchor))]
              [(and (memq sid '(home-defense main-army))
                    (or home-def-trickle-muster-hold? outer-base-wave-muster-hold? onbase-tank-sync-muster-hold?))
               (values (car rear-muster-anchor) (cdr rear-muster-anchor))]
              [(and (eq? sid 'home-defense) queen-spore-home-pt)
               (values (car queen-spore-home-pt) (cdr queen-spore-home-pt))]
              [battery-hold (values (car battery-hold) (cdr battery-hold))]
              [(and (eq? sid 'home-defense) battery-leash-anchor-xy)
               (values (car battery-leash-anchor-xy) (cdr battery-leash-anchor-xy))]
              [cliff-reaper-melee-anchor
               (values (car cliff-reaper-melee-anchor) (cdr cliff-reaper-melee-anchor))]
              [(and (eq? sid 'home-defense) wall-reserve (> (length tags) 1))
               (values (car wall-reserve) (cdr wall-reserve))]
              [(and (eq? sid 'home-defense) (not (pair? home-enemies))
                    choke-door-tag raw-door-xy (= (length tags) 1))
               (values (car raw-door-xy) (cdr raw-door-xy))]
              [(and (eq? sid 'home-defense)
                    (not (pair? home-enemies))
                    outer-runby-garrison-active?
                    (pair? outer-runby-garrison-anchor-xy))
               (values (car outer-runby-garrison-anchor-xy) (cdr outer-runby-garrison-anchor-xy))]
              [(or outer-siege-regroup?
                   (and (eq? sid 'home-defense) (not (pair? home-enemies))))
               (values (car stage-anchor) (cdr stage-anchor))]
              [(and (not burrowed-mine-melee-hold?)
                    siege-approach-regroup-hold?
                    siege-approach-regroup-anchor)
               (values (car siege-approach-regroup-anchor) (cdr siege-approach-regroup-anchor))]
              [(and precontact-cohesion-hold? (not siege-regroup-timed-out?) precontact-cohesion-anchor)
               (values (car precontact-cohesion-anchor) (cdr precontact-cohesion-anchor))]
              [(and (not burrowed-mine-melee-hold?)
                    offbase-drip-feed-muster-hold?
                    offbase-drip-feed-muster-anchor)
               (values (car offbase-drip-feed-muster-anchor) (cdr offbase-drip-feed-muster-anchor))]
              [hold-home-pocket?
               (values (car stage-anchor) (cdr stage-anchor))]
              [else
               (values (fl+ tx (fl* eff-standoff-r (fl/ dx d)))
                       (fl+ ty (fl* eff-standoff-r (fl/ dy d))))])]
           [(commit)
            (cond
              [(and (eq? sid 'home-defense) queen-spore-home-pt)
               (values (car queen-spore-home-pt) (cdr queen-spore-home-pt))]
              [(and (eq? sid 'home-defense) battery-leash-enemy-xy)
               (values (car battery-leash-enemy-xy) (cdr battery-leash-enemy-xy))]
              [(and (eq? sid 'home-defense) battery-leash-anchor-xy)
               (values (car battery-leash-anchor-xy) (cdr battery-leash-anchor-xy))]
              [cliff-reaper-breach-xy
               (values (car cliff-reaper-breach-xy) (cdr cliff-reaper-breach-xy))]
              [fortified-redirect-xy
               (values (car fortified-redirect-xy) (cdr fortified-redirect-xy))]
              [tvt-closeout-target-xy
               (values (car tvt-closeout-target-xy) (cdr tvt-closeout-target-xy))]
              [snowball-commit-target-xy
               (values (car snowball-commit-target-xy) (cdr snowball-commit-target-xy))]
              [else
               (values eval-x eval-y)])]
           [else
            (values (car stage-anchor) (cdr stage-anchor))]))

       (define raw-commit-obj-x
         (cond
           [(and (eq? sid 'home-defense) queen-spore-home-pt) (car queen-spore-home-pt)]
           [(and (eq? sid 'home-defense) battery-leash-enemy-xy) (car battery-leash-enemy-xy)]
           [(and (eq? sid 'home-defense) battery-leash-anchor-xy) (car battery-leash-anchor-xy)]
           [cliff-reaper-breach-xy (car cliff-reaper-breach-xy)]
           [fortified-redirect-xy (car fortified-redirect-xy)]
           [tvt-closeout-target-xy (car tvt-closeout-target-xy)]
           [snowball-commit-target-xy (car snowball-commit-target-xy)]
           [else eval-x]))
       (define raw-commit-obj-y
         (cond
           [(and (eq? sid 'home-defense) queen-spore-home-pt) (cdr queen-spore-home-pt)]
           [(and (eq? sid 'home-defense) battery-leash-enemy-xy) (cdr battery-leash-enemy-xy)]
           [(and (eq? sid 'home-defense) battery-leash-anchor-xy) (cdr battery-leash-anchor-xy)]
           [cliff-reaper-breach-xy (cdr cliff-reaper-breach-xy)]
           [fortified-redirect-xy (cdr fortified-redirect-xy)]
           [tvt-closeout-target-xy (cdr tvt-closeout-target-xy)]
           [snowball-commit-target-xy (cdr snowball-commit-target-xy)]
           [else eval-y]))
       ;; W51-P1-5 (#5185645/#5186376): Terran Bio-Tank Push Synchronization Tether
       ;; When 'main-army holds BOTH Bio (marine/marauder) AND >=2 Siege Tanks in 'commit (non-breach, non-sweep),
       ;; cap the forward commit point within <=10.5t (9.5t target) of the friendly Siege Tank cluster centroid
       ;; whenever Bio stretches >10.5t ahead of Tanks or enemies sit outside the Tanks' 13.0t fire umbrella!
       (define bio-tank-tether-xy
         (and (eq? sid 'main-army)
              (eq? next-state 'commit)
              (not skirmish-mode?)
              (not core-main-th-breached-10t?)
              (not winning-sweep-force-commit?)
              (not zero-army-endgame-cleanup?)
              (not late-zero-mobile-closeout?)
              (not universal-stalemate-closeout-push?)
              (not (and pro-snowball-finisher-push? (fl<= local-vis-enemy-val 0.0)))
              (not (and (>= frame 37632) ; pro-data: >=28:00 late-game closeout bypass (#5188634)
                        (fl>= ally-army-sup-sweep 60.0) ; pro-data: >=60.0 allied combat supply
                        (fl< vis-enemy-mobile-sup 8.0) ; pro-data: <8.0 visible enemy mobile combat supply
                        (fl>= est-win-prob-sweep 0.90))) ; governor-param: >=0.90 win probability
              (let-values ([(tk-ents bio-ents)
                            (for/fold ([tks '()] [bios '()]) ([ae (in-list ents)])
                              (define asym (fp-entry-sym ae))
                              (cond
                                [(memq asym '(siege-tank siege-tank-sieged)) (values (cons ae tks) bios)]
                                [(memq asym '(marine marauder)) (values tks (cons ae bios))]
                                [else (values tks bios)]))])
                (and (>= (length tk-ents) 2) ; physics: >=2 friendly Siege Tanks establish fire-support umbrella
                     (pair? bio-ents)
                     (let* ([lead-tk (argmin (lambda (te) (dist2d (fp-entry-x te) (fp-entry-y te) raw-commit-obj-x raw-commit-obj-y))
                                             tk-ents)]
                            [lead-tx (fp-entry-x lead-tk)]
                            [lead-ty (fp-entry-y lead-tk)]
                            [primary-tks
                             (filter (lambda (te) (fl<= (dist2d (fp-entry-x te) (fp-entry-y te) lead-tx lead-ty) 22.0)) ; physics: <=22.0t primary forward Tank cluster
                                     tk-ents)]
                            [eff-tks (if (pair? primary-tks) primary-tks tk-ents)]
                            [ntk (exact->inexact (length eff-tks))]
                            [tk-cx (fl/ (for/fold ([s 0.0]) ([te (in-list eff-tks)]) (fl+ s (fp-entry-x te))) ntk)]
                            [tk-cy (fl/ (for/fold ([s 0.0]) ([te (in-list eff-tks)]) (fl+ s (fp-entry-y te))) ntk)]
                            [nbio (exact->inexact (length bio-ents))]
                            [bio-cx (fl/ (for/fold ([s 0.0]) ([be (in-list bio-ents)]) (fl+ s (fp-entry-x be))) nbio)]
                            [bio-cy (fl/ (for/fold ([s 0.0]) ([be (in-list bio-ents)]) (fl+ s (fp-entry-y be))) nbio)]
                            [d-tk-obj (dist2d tk-cx tk-cy raw-commit-obj-x raw-commit-obj-y)]
                            [d-bio-tk (dist2d bio-cx bio-cy tk-cx tk-cy)]
                            [eg-bt (frame-perception-enemy-all-grid fp)]
                            [tvt-enemy-sieged-tank-18t?
                             (for/or ([ee (in-list (fp-grid-query-radius eg-bt tk-cx tk-cy 18.0))]) ; physics: <=18.0t enemy Sieged Tank line (preserve W50 TvT pre-siege)
                               (and (eq? (fp-entry-sym ee) 'siege-tank-sieged)
                                    (not (entry-is-hallucination? ee))))]
                            [tank-umbrella-enemy-13t?
                             (for/or ([ee (in-list (fp-grid-query-radius eg-bt tk-cx tk-cy 13.0))]) ; physics: 13.0t Siege Tank firing umbrella
                               (and (not (fp-entry-bldg? ee))
                                    (fp-entry-combat? ee)
                                    (not (entry-is-hallucination? ee))))])
                       (and (or (not tvt-enemy-sieged-tank-18t?)
                                tvt-late-closeout-push?) ; W54-P1-5A: keep Bio tethered inside Tank cover during late TvT leapfrog closeout
                            (fl> d-tk-obj 10.5) ; physics: <=10.5t Bio tether inside friendly Siege Tank 13.0t fire umbrella
                            (or (fl> d-bio-tk 10.5) ; physics: Bio already stretched >10.5t ahead of Tanks
                                (and (not tank-umbrella-enemy-13t?)
                                     (or active-combat-contact?
                                         tvt-late-closeout-push?
                                         (fl<= vanguard-enemy-dist 28.0)))) ; physics: approaching enemy <=28.0t stays synced with Tank leapfrog
                            (let* ([dx (fl- raw-commit-obj-x tk-cx)]
                                   [dy (fl- raw-commit-obj-y tk-cy)]
                                   [dd (flmax 1.0 (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))])
                              (cons (fl+ tk-cx (fl* 9.5 (fl/ dx dd))) ; physics: 9.5t tethered advance point stays strictly <=10.5t of Tank centroid
                                    (fl+ tk-cy (fl* 9.5 (fl/ dy dd)))))))))))
       (define commit-obj-x (if bio-tank-tether-xy (car bio-tank-tether-xy) raw-commit-obj-x))
       (define commit-obj-y (if bio-tank-tether-xy (cdr bio-tank-tether-xy) raw-commit-obj-y))
       (define local-withdrawal
         (and home-breach?
              (memq sid '(main-army home-defense reinforce-staging))
              (or (memq next-state '(retreat regroup))
                  (and (eq? next-state 'stage)
                       (or defend-outnumbered-disengage? inner-regroup-parity-hold?)))
              (for/or ([e (in-list ents)]) (not (fp-entry-air? e)))
              (withdrawal-step fp cx cy ax ay)))
       (when local-withdrawal
         (set! ax (car local-withdrawal))
         (set! ay (cdr local-withdrawal)))
       ;; One forward reinforcement can be a long way from the rest of
       ;; the staging group. Let it meet the advancing force without
       ;; releasing the rear wave or changing the squad's retreat point.
       (when (and (eq? sid 'reinforce-staging) (memq next-state '(regroup stage))
                  (eq? main-cur-order 'commit) (pair? main-ents-now) (pair? base-pts)
                  (not (or home-breach? skirmish-mode? main-inner-home-def?
                           main-cohort-retreat-now? main-engaged-now?
                           defend-outnumbered-disengage? staging-opening?))
                  (fl> (min-dist-to-own-bases mvx mvy) OWN-TERRITORY-RADIUS-TILES))
         (define forward
           (filter (lambda (e)
                     (fl> (min-dist-to-own-bases (fp-entry-x e) (fp-entry-y e))
                          OWN-TERRITORY-RADIUS-TILES))
                   ents))
         (when (and (pair? forward) (null? (cdr forward)))
           (define e (car forward))
           (define x (fp-entry-x e))
           (define y (fp-entry-y e))
           (define d (dist2d x y mvx mvy))
           (define link
             (and (fp-entry-combat? e) (fp-entry-ready-ally? e) (not (unit-staging-hold? e))
                  (fl> d CONVOY-LINK-DIST-TILES)
                  (fl< d (min-dist-to-own-bases x y))
                  (near-side x y)))
           (define tm (hash-ref (squad-registry-tether-map reg) 0 #f))
           (when (and link (hash? tm))
             (define tx (quantize-minimap (car link)))
             (define ty (quantize-minimap (cdr link)))
             (define steps (exact-ceiling (/ d OFFSCREEN-MINIMAP-GRID-TILES)))
             (when (and (fl<= (dist2d tx ty mvx mvy) CONVOY-LINK-DIST-TILES)
                        (or (fp-entry-air? e)
                            (let ([walk (frame-perception-pathing-ref fp)])
                              (and walk (walkable-segment? walk x y (fl- tx x) (fl- ty y)))))
                        (for/and ([i (in-range (add1 steps))])
                          (define f (/ (exact->inexact i) steps))
                          (define px (+ x (* f (- tx x))))
                          (define py (+ y (* f (- ty y))))
                          ;; Ground pad checks omit dedicated anti-air structures.
                          (not (or (fp-pad-contested? fp px py CONVOY-LINK-DIST-TILES)
                                   (and (fp-entry-air? e)
                                        (fp-enemy-aa-within? fp px py CONVOY-LINK-DIST-TILES))))))
               (hash-set! (squad-registry-tether-map reg) 0
                          (hash-set tm 'reinforcement-link (vector (fp-entry-tag e) tx ty)))))))
       (when (eq? sid 'home-defense)
         (define tm (hash-ref (squad-registry-tether-map reg) 0 #f))
         (when (hash? tm)
           (hash-set! (squad-registry-tether-map reg) 0
                      (hash-set tm 'battery-rally?
                                (and covered-natural (eq? next-state 'stage)
                                     (fl= ax (car covered-natural)) (fl= ay (cdr covered-natural)))))))
       (set-squad-record-anchor-x! sq (if (and (eq? next-state 'commit) bio-tank-tether-xy) commit-obj-x ax))
       (set-squad-record-anchor-y! sq (if (and (eq? next-state 'commit) bio-tank-tether-xy) commit-obj-y ay))
       (define eff-obj-xy
         (if (and (eq? next-state 'regroup) vanguard-pullback-to-reinforce?)
             regroup-linkup-xy
             squad-obj))
       (set-squad-record-objective-x! sq (if (eq? next-state 'commit) commit-obj-x (car eff-obj-xy)))
       (set-squad-record-objective-y! sq (if (eq? next-state 'commit) commit-obj-y (cdr eff-obj-xy)))
       (define eff-verdict
         (cond
           [early-wipe-disengage-active?
            (struct-copy sim-verdict verdict0
                         [recommended-action 'retreat]
                         [trade-ratio (flmin (sim-verdict-trade-ratio verdict0) 0.45)] ; governor-param: <0.50x realized 6s wipe ratio forces hard-disengage
                         [surviving-value-frac (flmin (sim-verdict-surviving-value-frac verdict0) 0.25)])] ; governor-param: forced disengage survival ceiling
           [defend-outnumbered-disengage?
            (struct-copy sim-verdict verdict0
                         [recommended-action (if (eq? next-state 'retreat) 'retreat 'standoff)]
                         [trade-ratio (flmin (sim-verdict-trade-ratio verdict0) 0.65)] ; governor-param: <0.68x outnumbered defensive retreat forces hard-disengage
                         [surviving-value-frac (flmin (sim-verdict-surviving-value-frac verdict0) 0.30)])] ; governor-param: outnumbered retreat survival clamp
           [cohort-retreat-latched?
            (struct-copy sim-verdict verdict0
                         [recommended-action 'retreat]
                         [trade-ratio (flmin (sim-verdict-trade-ratio verdict0) COHORT-RETREAT-PARITY-COLLAPSE)] ; governor-param: <0.62x cohort retreat forces unified batch-move
                         [surviving-value-frac (flmin (sim-verdict-surviving-value-frac verdict0) 0.30)] ; governor-param: cohort retreat survival clamp
                         [standoff-radius (flmax eff-standoff-r entrenched-req-clear)])]
           [(and (memq sid '(home-defense main-army)) onbase-tank-sync-muster-hold?)
            (struct-copy sim-verdict verdict0
                         [recommended-action 'standoff]
                         [standoff-radius (flmax eff-standoff-r 15.5)])] ; physics: >=15.5t muster hold outside >=4..5 Sieged Tanks
           [(and (eq? sid 'home-defense) home-def-trickle-muster-hold?)
            (struct-copy sim-verdict verdict0
                         [recommended-action 'standoff]
                         [trade-ratio (flmin (sim-verdict-trade-ratio verdict0) pooled-siege-parity)])]
           [is-caster-excursion-squad?
            (struct-copy sim-verdict verdict0
                         [recommended-action (if (eq? next-state 'retreat) 'retreat 'standoff)]
                         [standoff-radius (flmax 5.0 (fl- caster-excursion-standoff-r 1.5))])] ; physics: allow caster MOVE to exact cast_range - 0.5t
           [inner-regroup-parity-hold?
            (struct-copy sim-verdict verdict0
                         [recommended-action (if (eq? next-state 'retreat) 'retreat 'standoff)]
                         [trade-ratio (flmin (sim-verdict-trade-ratio verdict0) pooled-inner-regroup-parity)])]
           [(and (eq? eff-rec raw-rec) (fl= eff-standoff-r standoff-r)) verdict0]
           [else (struct-copy sim-verdict verdict0
                              [recommended-action eff-rec]
                              [standoff-radius eff-standoff-r])]))
       (set-squad-record-verdict! sq eff-verdict)
       (set! views-rev (cons (squad-view sid next-state tags #f cx cy sup eff-verdict) views-rev))]))

  (define views (reverse views-rev))
  (verify-squad-partition-disjoint! reg views)
  (remember-forward-cargo! reg fp home-xy home-breach? previous-cargo)

  (define needs-det?
    (and (zero? (length (frame-perception-ally-detectors fp)))
         (or (owm-tactical-context-requires-detection? owm-ctx)
             (owm-tactical-context-hidden-cloak-risk? owm-ctx)
             (pair? (frame-perception-enemy-cloaked-or-burrowed fp))
             (for/or ([sv (in-list views)])
               (define v (squad-view-verdict sv))
               (and v (sim-verdict-blocked-by-stealth? v))))))

  (values views needs-det? home-breach?))
