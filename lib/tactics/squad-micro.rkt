#lang racket/base

;; =============================================================================
;; `lib/tactics/squad-micro.rkt`
;; Human-Cadence Group Micro, Two-Cohort Stutter-Step, 3-Wing Concave &
;; Camera Salience Bidding
;;
;; Enforces strict viewport locality:
;;   - Tier A (Off-camera): >= 45f cadence, 3.0t minimap grid, 1 CG batch only
;;   - Tier B (On-camera fixated): AoE 2-wing split, 2-cohort stutter-step +
;;     focus-fire, and 3-wing pre-contact concave within max-onscreen-batches
;; =============================================================================

(require racket/flonum
         racket/promise
         racket/set
         racket/list
         racket/math
         "../sc2-game-constants.rkt"
         (only-in "../sc2-pathing.rkt" grid-cell-positive?)
         "../perception/frame-perception.rkt"
         "../perception/caster-roles.rkt"
         (only-in "../sc2-common.rkt" unit-in-stasis?)
         "tactics-types.rkt"
         "reaper-height.rkt"
         "combat-sim.rkt"
         "detector-cover.rkt"
         (only-in "air-cover.rkt" aircraft-unrevealed?)
         "obstacle-clearing.rkt"
         "squad-registry.rkt"
         "squad-abilities.rkt"
         (only-in "disruptor-micro.rkt" disruptor-recharged? DISRUPTOR-MAX-REACH-RANGE)
         "live-hazards.rkt"
         "observer-flight.rkt"
         (only-in "battery-rally.rkt" finishing-battery-step? battery-kite-waypoint ready-battery?)
         (only-in "transport-drop-micro.rkt" MORPH-WARP-PRISM-PHASING-ABILITY-ID)
         (only-in "unit-mode-micro.rkt"
                  MORPH-LIBERATOR-AG-ABILITY-ID
                  unit-mode-tracker-set-owm-enemy-counts!)
         (only-in "pro-spellcaster-micro.rkt"
                  STALKER-BLINK-MAX-RANGE
                  plan-stalker-blink-micro
                  plan-mutalisk-magic-box
                  clone-spell-claims
                  commit-admitted-spell-directive!
                  spell-directive-caster-tag
                  spell-directive-ability
                  spell-directive-target-mode
                  spell-directive-target-tag
                  spell-directive-target-x
                  spell-directive-target-y
                  spell-directive-pattern-name)
         (only-in "../plan/wall-and-block.rkt"
                  classify-enemy-wall-state
                  plan-own-wall-integrity-defense
                  plan-counter-expansion-and-gas-blocks)
         "worker-intercept.rkt"
         (only-in "mineral-line-defense.rkt" worker-rush-contact worker-rush-melee)
         "retreat-route.rkt"
         "order-ledger.rkt"
         "concave-positioning.rkt")

;; Offline comparison for reinforcement waves. The main army already
;; checks its local forecasts before issuing a shared withdrawal.
(define current-separate-retreats? (make-parameter #f))

(provide
 current-squad-clicks settle-squad-clicks!
 current-separate-retreats?
 OFFSCREEN-SQUAD-CADENCE-FRAMES
 OFFSCREEN-MINIMAP-GRID-TILES
 ONSCREEN-MICRO-BEAT-FRAMES
 FOCUS-FIRE-IN-RANGE-QUORUM
 REDUNDANT-BATCH-QUORUM
 current-tactical-neutral-units
 current-tactical-expansion-centers
 extract-live-hazards
 select-sticky-worker-rush-enemy
 select-mineral-walk-drill-patch
 compute-convoy-anchor-paced-target
 viking-tempest-cannon-standoff-pt
 viking-cannon-phoenix-standoff-pt
 viking-air-kite-step-pt
 tempest-kite-step-pt
 tempest-outnumbered-standoff-pt
 brood-lord-aa-umbilical-target-pt
 compute-observer-aa-safe-pocket-pt
 compute-tank-siege-line-standoff-pt
 compute-static-defense-fortress-standoff-pt
 undetected-burrowed-mines-near
 select-idle-staging-destructible-rock
 select-squad-focus-enemy
 unit-caster-or-scout-exempt?
 high-templar-suppress-psi-blast?
 suppress-caster-forward-attack?
 caster-escort-point
 squad-focus-xy
 compute-squad-camera-requests
 sanitize-disjoint-squad-batches
 step-squad-micro!)

;; -----------------------------------------------------------------------------
;; 1. Constants (Physics, Pro-Data & Governor Parameters)
;; -----------------------------------------------------------------------------

(define OFFSCREEN-SQUAD-CADENCE-FRAMES 20) ; pro-data: 20f (0.89s) off-screen minimap command cadence
(define OFFSCREEN-URGENT-RETREAT-CADENCE-FRAMES 16) ; physics: 16f (0.71s) urgent off-screen retreat minimap cadence
(define ONSCREEN-MICRO-BEAT-FRAMES 6)      ; physics: 6f (268ms) human micro beat > 3.74..5.5f SC2 weapon damage_point prevents cancelling active shots
(define READY-COOLDOWN-MAX-FRAMES 5.5)     ; physics: <= 5.5f (0.25s) remaining weapon cooldown enters ready cohort
(define VIKING-AIR-KITE-MIN-CD-FRAMES 6.0) ; physics: >= 6.0f remaining cooldown steps back (22.4f Viking air cycle)
(define VIKING-AIR-KITE-STANDOFF-TILES 8.5) ; physics: 8.5t air-kite standoff inside 9.0t Viking AA range, outside 6.0t BC/VR/Corruptor/Banshee
(define VIKING-AIR-KITE-SHORTER-ENEMY-SYMS
  '(battlecruiser void-ray mutalisk corruptor phoenix banshee))
(define TEMPEST-AIR-KITE-MIN-CD-FRAMES 6.0) ; physics: >= 6.0f remaining cooldown steps cooling Tempests back during 74f reload
(define TEMPEST-AIR-KITE-STANDOFF-MIN-TILES 13.5) ; physics: 13.5..14.0t Tempest cooldown kite standoff outside 6.0t Stalker range
(define TEMPEST-AIR-KITE-STANDOFF-MAX-TILES 14.0) ; physics: 14.0t Tempest Kinetic Overload air range
(define TEMPEST-OUTNUMBERED-STANDOFF-TILES 16.0) ; physics: >= 15.5t rear muster standoff for outnumbered Tempests
(define TANK-SIEGE-LINE-SCAN-RADIUS-TILES 16.5) ; physics: 16.5t approach scan (13.0t Sieged Tank splash + 3.5t formation hysteresis)
(define TANK-SIEGE-REACH
  (let ([stats (sc2-unit-combat-stats 'siege-tank-sieged)])
    (+ (hash-ref stats 'ground-range) (hash-ref stats 'radius))))
(define TANK-SIEGE-LINE-PARITY-BYPASS 1.8) ; governor-param: >= 1.8x local parity allows overwhelming wrap into Siege Tanks
(define TANK-SIEGE-LINE-COVER-MIN-RATIO 0.45) ; governor-param: >= 0.45x allied out-ranging siege supply vs enemy Sieged Tanks
(define TANK-SIEGE-LINE-COVER-SYMS
  '(siege-tank-sieged liberator-ag brood-lord broodlord viper tempest))
(define HOME-DEFENSE-RADIUS-TILES 38.0) ; physics: home and natural defense zone
(define BASE-BREACH-RADIUS-TILES 12.0) ; physics: fight at the town hall instead of staging
(define STATIC-DEF-FORTRESS-SCAN-RADIUS-TILES 10.0) ; physics: 10.0t approach scan outside 7.0t Cannon/Spine/Bunker/PF range
(define STATIC-DEF-FORTRESS-CLUSTER-RADIUS-TILES 8.0) ; physics: 8.0t static-defense cluster span (covers 6.0t Shield Battery link)
(define STATIC-DEF-FORTRESS-STANDOFF-MIN-TILES 8.5) ; physics: >=8.5t safe screen standoff outside 7.5t Cannon range
(define STATIC-DEF-FORTRESS-STANDOFF-MAX-TILES 9.5) ; physics: <=9.5t screen staging band while allied siege shells wall
(define STATIC-DEF-FORTRESS-PARITY-BYPASS 2.0) ; governor-param: >=2.0x local parity allows overwhelming wrap without allied siege
(define STATIC-DEF-FORTRESS-BLDG-SYMS
  '(photon-cannon spine-crawler bunker planetary-fortress))
(define STATIC-DEF-FORTRESS-ALLY-SIEGE-SYMS
  '(siege-tank-sieged liberator-ag tempest brood-lord broodlord ravager
    lurker-burrowed lurker-mp-burrowed ghost colossus))
(define VIKING-PRIORITY-CAPITAL-AIR-SYMS
  '(carrier tempest battlecruiser colossus brood-lord broodlord))
(define VIKING-CANNON-POCKET-SCAN-TILES 10.5) ; physics: 10.5t scan for 7.0t Photon Cannon + 5.0t Phoenix AA kill pockets
(define VIKING-CANNON-DANGER-TILES 7.5) ; physics: 7.5t completed Photon Cannon AA danger envelope (7.0t range + 0.5t buffer)
(define VIKING-CANNON-STANDOFF-TILES 9.0) ; physics: 9.0t safe standoff outside 7.5t Cannon + Phoenix pocket (matches 9.0t Viking AA range)
(define VIKING-CAPITAL-ENGAGE-PARITY 1.0) ; governor-param: >=1.0x local AA parity required to enter Cannon+Phoenix pocket for capital air
(define CLIFF-REAPER-RANGED-DEFENDER-SYMS
  '(queen roach stalker marine hydralisk adept marauder cyclone))
(define COMPLETED-CANNON-SMALL-DEFENDER-SYMS
  '(marine zergling zealot))
(define COMPLETED-CANNON-SIEGE-SUPPORT-SYMS
  '(siege-tank siege-tank-sieged ravager immortal colossus disruptor tempest
    brood-lord broodlord ultralisk archon thor thor-ap marauder))
(define MELEE-MINE-CHARGE-GATED-SYMS
  '(zealot zergling baneling roach ravager adept hellbat archon ultralisk dark-templar))
(define RANGED-MINE-CLEARER-SYMS
  '(stalker hydralisk marine marauder siege-tank siege-tank-sieged
    colossus tempest ghost cyclone thor thor-ap immortal))
(define BURROWED-MINE-OR-LURKER-SYMS
  '(widow-mine widow-mine-burrowed lurker lurker-mp lurker-burrowed lurker-mp-burrowed))
(define MICRO-WEAPONLESS-TRANSPORT-SYMS
  (hasheq 'medivac #t 'warp-prism #t 'warp-prism-phasing #t
          'overlord-transport #t 'dropperlord #t))
(define MICRO-WEAPONLESS-DETECTOR-SYMS
  (hasheq 'overlord #t 'observer #t 'observer-siege-mode #t
          'overseer #t 'overseer-siege-mode #t))
(define OBSERVER-MICRO-REAR-TILES 4.0)     ; physics: 4.0t rear escort standoff (3.0..5.0t band, 11.0t detector covers front)
(define OBSERVER-REAR-AA-POCKET-TILES 3.5) ; pro-data: 3.5t (3.0..4.0t band) Observer rear pocket behind frontline when enemy AA <=13t
(define OBSERVER-STEALTH-REVEAL-FWD-TILES 2.0) ; physics: +2.0t Observer forward shift when unrevealed stealth <=13t needs reveal
(define OBSERVER-THREAT-SCAN-TILES 13.0)   ; physics: 13.0t Observer ranged-AA & stealth scan horizon
(define OBSERVER-AA-STRICT-BUFFER-TILES 1.75) ; physics: 1.75t strict clearance outside enemy ranged AA weapon range
(define DETECTOR-MINE-FORWARD-TILES 2.0)   ; physics: +2.0t forward escort pocket inside +1.5..2.5t band so 11t detect reveals mines before 5t trigger
(define DETECTOR-AA-SAFE-BUFFER-TILES 1.75) ; physics: 1.75t safety margin strictly outside enemy AA weapon range
(define BROOD-LORD-STANDOFF-MIN-TILES 9.5) ; physics: 9.5t min Brood Lord siege standoff inside 10.0t range
(define BROOD-LORD-STANDOFF-TARGET-TILES 9.75) ; physics: 9.75t nominal Brood Lord kite/fire standoff in 9.5..10.0t band
(define BROOD-LORD-STANDOFF-MAX-TILES 10.0) ; physics: 10.0t max Brood Lord Broodling Strike range
(define BROOD-LORD-AA-UMBILICAL-MAX-TILES 4.5) ; pro-data: <=4.5t max Brood Lord umbilical leash from allied AA escort centroid
(define BROOD-LORD-AA-UMBILICAL-CLAMP-TILES 4.35) ; physics: 4.35t clamp target strictly <=4.5t inside allied AA umbrella
(define BROOD-LORD-AA-ESCORT-SYMS
  '(corruptor hydralisk queen spore-crawler))
(define BROOD-LORD-ENEMY-AA-SYMS
  '(viking viking-fighter corruptor tempest void-ray marine stalker hydralisk
    thor thor-ap phoenix mutalisk carrier battlecruiser queen ghost cyclone
    archon sentry missile-turret spore-crawler photon-cannon bunker auto-turret))
(define OBSERVER-RANGED-AA-SYMS
  '(marine stalker hydralisk viking viking-fighter phoenix void-ray corruptor
    mutalisk thor thor-ap cyclone ghost queen archon sentry carrier tempest
    battlecruiser missile-turret spore-crawler photon-cannon bunker auto-turret
    widow-mine widow-mine-burrowed))
(define SHORT-RANGE-MINE-HOLD-DIST 6.0)    ; physics: 6.0t stand-off strictly outside 5.0t Widow Mine trigger radius
(define SHORT-RANGE-MINE-POCKET-DIST 7.25) ; physics: 7.25t hold pocket strictly >=7.0t outside 6.0..6.5t Widow Mine trigger clearance
(define MINE-LOCK-SPREAD-SCAN-TILES 2.5)   ; physics: <=2.5t nearby bystanders inside 1.75t Sentinel Missile splash envelope
(define MINE-LOCK-SPREAD-STEP-TILES 3.2)   ; physics: 3.2t spread step moves bystanders >2.0t clear of mine target-lock splash
(define OBSERVER-MICRO-AA-SYMS
  '(viking-fighter viking cyclone missile-turret widow-mine widow-mine-burrowed))
(define SHARED-KITE-STEP-TILES 2.2)        ; physics: 2.2t shared step-back vector per stutter beat
(define FOCUS-FIRE-IN-RANGE-QUORUM 0.60)   ; governor-param: >= 60% of ready cohort must reach focus target
(define CONCAVE-WING-LAG-MIN-TILES 2.0)    ; physics: >= 2.0t wing lag threshold before issuing arc move
(define CONCAVE-LATERAL-SPAN-TILES 6.5)    ; pro-data: 6.5t lateral wing offset closes Protoss 5.48t vs Pro 7.53t frontage gap
(define HAZARD-CLEAR-MARGIN-TILES 2.2)     ; physics: clearance outside Storm/Nova/Bile radius
(define REDUNDANT-BATCH-QUORUM 0.80)       ; governor-param: >= 80% matching unit orders suppresses reissue
(define REDUNDANT-POS-EPS-SQ 2.25)         ; physics: 1.5t^2 waypoint equivalence tolerance

(define SALIENCE-HOME-BREACH 0.95)         ; governor-param: highest camera priority on home defense breach
(define SALIENCE-MAIN-COMMIT 0.90)         ; governor-param: active main army engagement camera salience
(define SALIENCE-MAIN-RETREAT 0.96)        ; governor-param: 0.96 urgent main army retreat salience beats scan/bind glances
(define SALIENCE-HARASS-CONTACT 0.68)      ; governor-param: active harass prong contact salience
(define SALIENCE-MAIN-STAGE 0.55)          ; governor-param: pre-contact concave/siege staging salience
(define SALIENCE-TRANSIT 0.15)             ; governor-param: low salience for routine transit/regroup

(define HAZARD-SPLIT-DEBOUNCE-FRAMES 8)    ; pro-data: 8f 2-box hazard split debounce aligned with FAIRPLAY-2BOX-SPLIT-CD-LOOPS
(define HAZARD-NEW-AOE-RESPLIT-FRAMES 6)   ; pro-data: <=6f fast re-split when a distinct new AoE lands on units
(define APPROACH-CAST-PROTECT-FRAMES 24)   ; pro-data: <= 24f (~1.07s) approach-cast order protection window
(define SQUAD-HAZARD-SPLIT-TABLE (make-weak-hasheq))
(define SQUAD-FIGHTING-RETREAT-TABLE (make-weak-hasheq))
(define SQUAD-WORKER-RUSH-STICKY-TABLE (make-weak-hasheq))
(define SQUAD-WORKER-RUSH-POCKET-TABLE (make-weak-hasheq))
(define SQUAD-OFFSCREEN-MARCH-EVAL-TABLE (make-weak-hasheq))
(define SQUAD-SHIFT-QUEUE-ROUTE-TABLE (make-weak-hasheq))

;; During planning a reservation suppresses duplicate proposals in the same
;; step. At the wire boundary only a matching click can consume the slot.
;; Standalone simulations without a governor still execute their own batches.
(define current-squad-clicks (make-parameter #f))
(struct pending-click (batch frame x y route))

(define (reserve-click! sq frame batch #:keep-point? [keep? #f])
  (define pending (current-squad-clicks))
  (when pending
    (define previous
      (pending-click batch (squad-record-last-offscreen-frame sq)
                     (squad-record-last-offscreen-x sq) (squad-record-last-offscreen-y sq)
                     (hash-ref SQUAD-SHIFT-QUEUE-ROUTE-TABLE sq #f)))
    (hash-update! pending sq (lambda (xs) (cons previous xs)) null))
  (set-squad-record-last-offscreen-frame! sq frame)
  (unless keep?
    (set-squad-record-last-offscreen-x! sq (tactical-command-batch-target-x batch))
    (set-squad-record-last-offscreen-y! sq (tactical-command-batch-target-y batch))))

(define (settle-squad-clicks! pending sent?)
  ;; Unwind in reverse proposal order up to the last admitted order.
  (for ([(sq clicks) (in-hash pending)])
    (for ([c (in-list clicks)] #:break (sent? (pending-click-batch c)))
      (set-squad-record-last-offscreen-frame! sq (pending-click-frame c))
      (set-squad-record-last-offscreen-x! sq (pending-click-x c))
      (set-squad-record-last-offscreen-y! sq (pending-click-y c))
      (if (pending-click-route c)
          (hash-set! SQUAD-SHIFT-QUEUE-ROUTE-TABLE sq (pending-click-route c))
          (hash-remove! SQUAD-SHIFT-QUEUE-ROUTE-TABLE sq))))
  (hash-clear! pending))

(define UNIT-APPROACH-CAST-TABLE (make-hasheqv))
(define current-tactical-neutral-units (make-parameter '()))
(define current-tactical-expansion-centers (make-parameter '()))

(define BACKLINE-NO-DIVE-SYMS
  '(colossus tempest carrier brood-lord broodlord
    siege-tank siege-tank-sieged lurker lurker-mp lurker-burrowed lurker-mp-burrowed
    immortal sentry liberator liberator-ag))

(define BACKLINE-REAR-LEASH-SYMS
  '(colossus tempest carrier brood-lord broodlord))

;; -----------------------------------------------------------------------------
;; 2. Math & Unit Helpers
;; -----------------------------------------------------------------------------

(define (to-fl v fallback)
  (cond
    [(flonum? v) (if (or (nan? v) (infinite? v)) fallback v)]
    [(real? v)
     (define f (exact->inexact v))
     (if (or (nan? f) (infinite? f)) fallback f)]
    [else fallback]))

(define (clamp-playable v)
  (flmax SC2-MAP-SAFE-MIN-COORD (flmin SC2-MAP-SAFE-MAX-COORD v)))

(define (dist2d x1 y1 x2 y2)
  (define dx (fl- x1 x2))
  (define dy (fl- y1 y2))
  (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))

(define (uh-tag u)
  (if (hash? u)
      (let ([id (or (hash-ref u 'id #f) (hash-ref u 'tag 0))])
        (if (exact-integer? id) id 0))
      0))

(define (uh-sym u)
  (if (hash? u)
      (let ([t (or (hash-ref u 'type #f) (hash-ref u 'unit-type 'unknown))])
        (if (symbol? t) t 'unknown))
      'unknown))

(define (uh-xy u dx dy)
  (if (hash? u)
      (values (to-fl (hash-ref u 'x dx) dx) (to-fl (hash-ref u 'y dy) dy))
      (values dx dy)))

(define (uh-progress u)
  (if (hash? u)
      (to-fl (or (hash-ref u 'build-progress #f)
                 (hash-ref u 'build_progress #f)
                 (hash-ref u 'progress 1.0))
             1.0)
      1.0))

(define (clamp-fl v lo hi)
  (flmax lo (flmin hi v)))

(define (uh-weapon-cooldown-frames u)
  (cond
    [(not (hash? u)) 0.0]
    [(real? (hash-ref u 'weapon-cooldown-frames #f))
     (to-fl (hash-ref u 'weapon-cooldown-frames 0.0) 0.0)]
    [(real? (hash-ref u 'weapon_cooldown_frames #f))
     (to-fl (hash-ref u 'weapon_cooldown_frames 0.0) 0.0)]
    [else
     (define raw (to-fl (or (hash-ref u 'weapon-cooldown #f)
                            (hash-ref u 'weapon_cooldown 0.0))
                        0.0))
     (if (or (hash-has-key? u 'hull-hp)
             (and (fl> raw 0.0) (fl< raw 1.9) (not (integer? raw)))) ; physics: convert seconds -> Faster frames (22.4 fps)
         (fl* raw SC2-FASTER-FPS)
         raw)]))

(define (uh-has-buff-sym-or-id? u syms ids)
  (and (hash? u)
       (let ([check-col
              (lambda (col)
                (cond
                  [(list? col)
                   (for/or ([b (in-list col)])
                     (or (and (symbol? b) (memq b syms))
                         (and (exact-integer? b) (memv b ids))))]
                  [(vector? col)
                   (for/or ([b (in-vector col)])
                     (or (and (symbol? b) (memq b syms))
                         (and (exact-integer? b) (memv b ids))))]
                  [else #f]))])
         (not (not (or (check-col (hash-ref u 'buffs #f))
                       (check-col (hash-ref u 'buff-ids #f))))))))

;; An opponent's cooldown may be absent. Both the split and the bait
;; decision must then treat the mine as armed unless reload is explicit.
(define (enemy-mine-reloading? u)
  (and (hash? u)
       (or (fl> (uh-weapon-cooldown-frames u) 0.0)
           (eq? (hash-ref u 'sentinel-reloading? #f) #t)
           (uh-has-buff-sym-or-id? u '(widow-mine-reloading) '()))))

(define (uh-stimmed? u [ability-st #f] [frame -1])
  (and (hash? u)
       (or (eq? (hash-ref u 'stimmed? #f) #t)
           (eq? (hash-ref u 'stimmed #f) #t)
           (eq? (hash-ref u 'stim? #f) #t)
           (eq? (hash-ref u 'stimpack? #f) #t)
           (fp-stim-active? u)
           (and (squad-ability-state? ability-st)
                (>= frame 0)
                (<= frame (hash-ref (squad-ability-state-stim-until-ht ability-st) (uh-tag u) -9999))))))

(define (unit-eff-weapon-cooldown-frames u [ability-st #f] [frame -1])
  (define msym (uh-mode-sym u))
  (define p (lookup-sim-unit-profile msym))
  (define gp (sim-unit-profile-gnd-period p))
  (define ap (sim-unit-profile-air-period p))
  (define base-per (cond [(fl> gp 0.0) gp] [(fl> ap 0.0) ap] [else 1.0]))
  (define eff-per
    (if (and (memq msym '(marine marauder)) (uh-stimmed? u ability-st frame))
        (fl/ base-per 1.5) ; physics: SC2 Stimpack increases Marine/Marauder fire rate by 1.5x (9.1f Marine cd)
        base-per))
  (fl* eff-per SC2-FASTER-FPS))

(define (unit-has-parasitic-bomb? u)
  (and (hash? u)
       (uh-flying? u)
       (or (eq? (hash-ref u 'parasitic-bomb? #f) #t)
           (uh-has-buff-sym-or-id? u '(parasitic-bomb) '(132))))) ; physics: SC2 buff 132 ParasiticBomb

(define (hazard-affects-unit? u hz-type)
  (cond
    [(hash-ref GROUND-ONLY-HAZARD-SYMS hz-type #f) (not (uh-flying? u))]
    [(hash-ref AIR-ONLY-HAZARD-SYMS hz-type #f) (uh-flying? u)]
    [else #t]))

(define (uh-flying? u)
  (cond
    [(not (hash? u)) #f]
    [(or (eq? (hash-ref u 'flying? #f) #t)
         (eq? (hash-ref u 'is-flying #f) #t)
         (eq? (hash-ref u 'flying #f) #t))
     #t]
    [(or (eq? (hash-ref u 'flying? 'unset) #f)
         (eq? (hash-ref u 'is-flying 'unset) #f))
     #f]
    [else
     (sim-unit-profile-flying? (lookup-sim-unit-profile (uh-sym u)))]))

(define (uh-mode-sym u)
  (define s (uh-sym u))
  (case s
    [(viking viking-fighter viking-assault)
     (if (uh-flying? u) 'viking 'viking-assault)]
    [(lurker-mp-burrowed) 'lurker-burrowed]
    [(lurker lurker-mp widow-mine)
     (define mine? (eq? s 'widow-mine))
     (if (or (eq? (hash-ref u 'burrowed #f) #t) (eq? (hash-ref u 'is-burrowed #f) #t))
         (if mine? 'widow-mine-burrowed 'lurker-burrowed)
         (if mine? 'widow-mine 'lurker))]
    [else s]))

;; Combat forecasts include damage after deployment. A direct attack needs
;; a weapon in the observed mode, even when other squad members can fire.
(define (current-ground-range p)
  (case (sim-unit-profile-sym p)
    [(liberator lurker widow-mine) 0.0]
    [else (sim-unit-profile-gnd-range p)]))

(define (current-air-range p)
  (if (eq? (sim-unit-profile-sym p) 'widow-mine) 0.0 (sim-unit-profile-air-range p)))

(define (unit-max-range u [p (lookup-sim-unit-profile (uh-mode-sym u))])
  (flmax (sim-unit-profile-gnd-range p) (sim-unit-profile-air-range p)))

(define (unit-can-hit-air? u)
  (fl> (current-air-range (lookup-sim-unit-profile (uh-mode-sym u))) 0.0))

(define (unit-can-hit-ground? u)
  (fl> (current-ground-range (lookup-sim-unit-profile (uh-mode-sym u))) 0.0))

(define (unit-air-only? u)
  (and (unit-can-hit-air? u) (not (unit-can-hit-ground? u))))

(define (can-unit-attack-entry? au ee ux uy)
  (define u-hash (fp-entry-unit ee))
  (define cloak-state (and (hash? u-hash) (hash-ref u-hash 'cloak 0)))
  (and (not (eqv? cloak-state 1))
       (let ([mode (uh-mode-sym au)])
         (attack-range-vs-visible mode (lookup-sim-unit-profile mode) ee ux uy))))

;; The minimum range check only needs a distance for sieged Tanks.
(define (attack-range-vs-visible mode profile ee ux uy)
  (cond
    [(fp-entry-air? ee)
     (define ar (current-air-range profile))
     (and (fl> ar 0.0) ar)]
    [else
     (define gr (if (eq? (fp-entry-sym ee) 'colossus)
                    (flmax (current-air-range profile) (current-ground-range profile))
                    (current-ground-range profile)))
     (and (fl> gr 0.0)
          (or (not (eq? mode 'siege-tank-sieged))
              (fl>= (dist2d ux uy (fp-entry-x ee) (fp-entry-y ee)) 2.0)) ; physics: sieged Tank minimum range
          gr)]))

(define (unit-busy-in-fp? fp t)
  (cond
    [(not fp) #t]
    [else
     (define u (fp-ally-unit-by-tag fp t))
     (cond
       [(not (hash? u)) #t]
       [(hash-has-key? u 'orders)
        (pair? (hash-ref u 'orders '()))]
       [(hash-has-key? u 'order-ability-id)
        (> (hash-ref u 'order-ability-id 0) 0)]
       [else #f])]))

(define (batch-redundant-in-ledger? oledger fp batch frame)
  (cond
    [(not (in-progress-order-ledger? oledger)) #f]
    [else
     (define tags (tactical-command-batch-unit-tags batch))
     (define n (length tags))
     (cond
       [(zero? n) #t]
       [else
        (define kind (tactical-command-batch-kind batch))
        (define ab-sym
          (case kind
            [(batch-move) 'move]
            [(batch-attack-pos batch-attack-unit) 'attack]
            [else #f]))
        (if (not ab-sym)
            #f
            (let* ([tt (tactical-command-batch-target-tag batch)]
                   [tx (tactical-command-batch-target-x batch)]
                   [ty (tactical-command-batch-target-y batch)]
                   [same-cnt
                    (for/sum ([t (in-list tags)])
                      (if (and (unit-busy-in-fp? fp t)
                               (order-ledger-redundant-p2-reissue?
                                oledger t ab-sym tt tx ty frame
                                #:pos-eps-sq REDUNDANT-POS-EPS-SQ))
                          1 0))])
              (fl>= (fl/ (exact->inexact same-cnt) (exact->inexact n))
                    REDUNDANT-BATCH-QUORUM)))])]))

;; -----------------------------------------------------------------------------
;; 3. Camera Salience Requests (`camera-salience-request`)
;; -----------------------------------------------------------------------------

(define (parasitic-bomb-dummy-fp-entry? fe)
  (define sym (fp-entry-sym fe))
  (or (eq? sym 'parasitic-bomb-dummy)
      (and (not (fp-entry-bldg? fe))
           (memq sym '(unknown unit other))
           (let ([u (fp-entry-unit fe)])
             (and (hash? u)
                  (or (equal? (hash-ref u 'unit_type #f) 824) ; physics: SC2 824 ParasiticBombDummy
                      (equal? (hash-ref u 'type-id #f) 824) ; physics: SC2 824 ParasiticBombDummy
                      (equal? (hash-ref u 'unit-type-id #f) 824))))))) ; physics: SC2 824 ParasiticBombDummy

(define (extract-live-hazards fp cx cy effects #:units [units #f])
  (define-values (has-bbox? min-x max-x min-y max-y)
    (if (and (list? units) (pair? units))
        (for/fold ([hb? #f] [mnx 1e9] [mxx -1e9] [mny 1e9] [mxy -1e9]) ([u (in-list units)] #:when (hash? u))
          (define-values (ux uy) (uh-xy u cx cy))
          (values #t (flmin mnx ux) (flmax mxx ux) (flmin mny uy) (flmax mxy uy)))
        (values #f cx cx cy cy)))
  (define (point-in-hazard-scan? px py er)
    (or (fl<= (dist2d cx cy px py) 16.0) ; physics: 16.0t centroid proximity scan
        (and has-bbox?
             (let ([pad (fl+ er 4.0)]) ; physics: visible-unit bbox + hazard radius + 4.0t vanguard buffer
               (and (fl>= px (fl- min-x pad)) (fl<= px (fl+ max-x pad))
                    (fl>= py (fl- min-y pad)) (fl<= py (fl+ max-y pad)))))))
  (define out
    (if fp
        (filter (lambda (hz) (point-in-hazard-scan? (first hz) (second hz) (third hz)))
                (projectile-hazards fp))
        '()))
  (define (add-pbomb-if-new! px py)
    (unless (for/or ([hz (in-list out)])
              (and (eq? (fourth hz) 'parasitic-bomb)
                   (fl<= (dist2d px py (first hz) (second hz)) 0.75))) ; physics: 0.75t Parasitic Bomb center dedup
      (set! out (cons (list px py 3.0 'parasitic-bomb) out)))) ; physics: 3.0t SC2 Parasitic Bomb splash radius
  (for ([ef (in-list effects)] #:when (hash? ef))
    (define et (live-hazard-type ef))
    (when et
      (define ex (to-fl (hash-ref ef 'x cx) cx))
      (define ey (to-fl (hash-ref ef 'y cy) cy))
      (define er (live-hazard-radius ef et))
      (when (point-in-hazard-scan? ex ey er)
        (set! out (cons (list ex ey er et) out)))))
  ;; Include Parasitic Bomb dummies and affected flyers.
  (when (frame-perception? fp)
    (define-values (qcx qcy qrad)
      (if has-bbox?
          (let* ([bcx (fl* 0.5 (fl+ min-x max-x))]
                 [bcy (fl* 0.5 (fl+ min-y max-y))]
                 [bhalf (fl* 0.5 (dist2d min-x min-y max-x max-y))]
                 [cspan (flmax bhalf (dist2d bcx bcy cx cy))])
            (values bcx bcy (flmin 38.0 (flmax 14.0 (fl+ cspan 7.0))))) ; physics: visible-unit bbox + 7.0t Nova/PBomb scan
          (values cx cy 14.0))) ; physics: 14.0t default Nova/PBomb scan
    (for ([ee (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp) qcx qcy qrad))])
      (define ex0 (fp-entry-x ee))
      (define ey0 (fp-entry-y ee))
      (cond
        [(and (parasitic-bomb-dummy-fp-entry? ee) (point-in-hazard-scan? ex0 ey0 3.0))
         (add-pbomb-if-new! ex0 ey0)]))
    (for ([ae (in-list (fp-grid-query-radius (frame-perception-ally-all-grid fp) qcx qcy qrad))])
      (define ax0 (fp-entry-x ae))
      (define ay0 (fp-entry-y ae))
      (cond
        [(and (parasitic-bomb-dummy-fp-entry? ae) (point-in-hazard-scan? ax0 ay0 3.0))
         (add-pbomb-if-new! ax0 ay0)]
        [(and (not (fp-entry-bldg? ae))
              (fp-entry-air? ae)
              (unit-has-parasitic-bomb? (fp-entry-unit ae))
              (point-in-hazard-scan? ax0 ay0 3.0))
         (add-pbomb-if-new! ax0 ay0)])))
  (when (and (list? units) (pair? units))
    (for ([u (in-list units)] #:when (unit-has-parasitic-bomb? u))
      (define-values (ux uy) (uh-xy u cx cy))
      (add-pbomb-if-new! ux uy)))
  out)

;; Computes an actual-unit vanguard/medoid focus point (co-framing frontline + >=50e rear casters inside 20x14 safe box)
(define (armed-camera-focus-threat? ee)
  (define esym (fp-entry-sym ee))
  (define uh (fp-entry-unit ee))
  (and (not (hash-ref MICRO-ENDGAME-NOISE-SYMS esym #f))
       (not (entry-is-creep-tumor? ee))
       (not (and (hash? uh)
                 (or (eqv? (hash-ref uh 'alliance #f) 3)
                     (eq? (hash-ref uh 'alliance #f) 'neutral)
                     (eq? (hash-ref uh 'destructible? #f) #t))))
       (and (entry-is-armed-or-tactical-threat? ee)
            (not (eq? esym 'shield-battery)))))

(define *squad-focus-xy-memo-frame* -9999) ; governor-param: -9999 initial memo frame sentinel
(define *squad-focus-xy-memo-ht* (make-hasheq))

(define (squad-focus-xy fp sv)
  (define cx (squad-view-centroid-x sv))
  (define cy (squad-view-centroid-y sv))
  (define tags (squad-view-unit-tags sv))
  (cond
    [(null? tags) (values cx cy)]
    [else
     (define frame (frame-perception-frame fp))
     (unless (= frame *squad-focus-xy-memo-frame*)
       (set! *squad-focus-xy-memo-frame* frame)
       (hash-clear! *squad-focus-xy-memo-ht*))
     ;; A control group can have more than one local view in a frame.
     (define cached (hash-ref *squad-focus-xy-memo-ht* sv #f))
     (if cached
         (values (car cached) (cdr cached))
         (let ()
           (define e-grid (frame-perception-enemy-all-grid fp))
           (define squad-units '())
           (define ax-rev '())
           (define ay-rev '())
           (define mx cx)
           (define my cy)
           (define md 1e9)
           (define min-ux 1e9) (define max-ux -1e9)
           (define min-uy 1e9) (define max-uy -1e9)
           (for ([t (in-list tags)])
             (define u (fp-ally-unit-by-tag fp t))
             (when u
               (let-values ([(ux uy) (uh-xy u cx cy)])
                 (set! squad-units (cons u squad-units))
                 (set! ax-rev (cons ux ax-rev))
                 (set! ay-rev (cons uy ay-rev))
                 (when (fl< ux min-ux) (set! min-ux ux))
                 (when (fl> ux max-ux) (set! max-ux ux))
                 (when (fl< uy min-uy) (set! min-uy uy))
                 (when (fl> uy max-uy) (set! max-uy uy))
                 (define dc (dist2d ux uy cx cy))
                 (when (fl< dc md)
                   (set! mx ux)
                   (set! my uy)
                   (set! md dc)))))
           (define na (length ax-rev))
           (define ax-fv (make-flvector na 0.0))
           (define ay-fv (make-flvector na 0.0))
           (for ([i (in-range na)] [x (in-list ax-rev)] [y (in-list ay-rev)])
             (flvector-set! ax-fv i x)
             (flvector-set! ay-fv i y))
           ;; W53-P1-4: Single-pass bbox pre-partition of enemies into armed vs unarmed flvectors,
           ;; eliminating O(N*M) repeated `armed-camera-focus-threat?` / grid queries on spread-out squads!
           (define ev (spatial-grid-entries e-grid))
           (define en (spatial-grid-count e-grid))
           (define bx0 (fl- min-ux 32.0)) (define bx1 (fl+ max-ux 32.0)) ; physics: 32.0t vanguard contact scan
           (define by0 (fl- min-uy 32.0)) (define by1 (fl+ max-uy 32.0))
           (define aex-rev '()) (define aey-rev '())
           (define uex-rev '()) (define uey-rev '())
           (when (> na 0)
             (for ([i (in-range en)])
               (define ee (vector-ref ev i))
               (define ex0 (fp-entry-x ee))
               (define ey0 (fp-entry-y ee))
               (when (and (fl>= ex0 bx0) (fl<= ex0 bx1)
                          (fl>= ey0 by0) (fl<= ey0 by1))
                 (define es (fp-entry-sym ee))
                 (define uh (fp-entry-unit ee))
                 (unless (or (hash-ref MICRO-ENDGAME-NOISE-SYMS es #f)
                             (entry-is-creep-tumor? ee)
                             (and (hash? uh)
                                  (or (eqv? (hash-ref uh 'alliance #f) 3)
                                      (eq? (hash-ref uh 'alliance #f) 'neutral)
                                      (eq? (hash-ref uh 'destructible? #f) #t))))
                   (if (armed-camera-focus-threat? ee)
                       (begin (set! aex-rev (cons ex0 aex-rev))
                              (set! aey-rev (cons ey0 aey-rev)))
                       (begin (set! uex-rev (cons ex0 uex-rev))
                              (set! uey-rev (cons ey0 uey-rev))))))))
           (define (closest-pair-within-32 ex-list ey-list)
             (define ne (length ex-list))
             (if (or (= na 0) (= ne 0))
                 (values #f #f #f #f)
                 (let ([ex-fv (make-flvector ne 0.0)]
                       [ey-fv (make-flvector ne 0.0)])
                   (for ([i (in-range ne)] [x (in-list ex-list)] [y (in-list ey-list)])
                     (flvector-set! ex-fv i x)
                     (flvector-set! ey-fv i y))
                   (define best-ux #f) (define best-uy #f)
                   (define best-ex #f) (define best-ey #f)
                   (define bd 32.0001)
                   (define bd2 1024.0064) ; physics: 32.0^2 = 1024.0 contact horizon
                   (for ([ai (in-range na)])
                     (define ux (flvector-ref ax-fv ai))
                     (define uy (flvector-ref ay-fv ai))
                     (for ([ei (in-range ne)])
                       (define ex0 (flvector-ref ex-fv ei))
                       (define dx (fl- ux ex0))
                       (when (fl< (flabs dx) bd)
                         (define ey0 (flvector-ref ey-fv ei))
                         (define dy (fl- uy ey0))
                         (when (fl< (flabs dy) bd)
                           (define d2 (fl+ (fl* dx dx) (fl* dy dy)))
                           (when (fl< d2 bd2)
                             (set! bd2 d2)
                             (set! bd (flsqrt d2))
                             (set! best-ux ux) (set! best-uy uy)
                             (set! best-ex ex0) (set! best-ey ey0))))))
                   (if (and best-ux (fl<= bd 32.0))
                       (values best-ux best-uy best-ex best-ey)
                       (values #f #f #f #f)))))
           (define-values (avx avy aex aey) (closest-pair-within-32 aex-rev aey-rev))
           (define-values (vx vy ex ey)
             (if avx
                 (values avx avy aex aey)
                 (closest-pair-within-32 uex-rev uey-rev)))
           (define-values (rx ry)
             (if (not vx)
                 (values mx my)
                 (squad-coframe-battle-casters e-grid squad-units (not (not avx)) vx vy ex ey)))
           (hash-set! *squad-focus-xy-memo-ht* sv (cons rx ry))
           (values rx ry)))]))

(define (squad-coframe-battle-casters e-grid squad-units armed-contact? vx vy ex ey)
  (define caster-pts
    (for/fold ([acc '()]) ([u (in-list squad-units)])
      (if (and (hash? u)
               (memq (uh-sym u) '(high-templar sentry viper infestor infestor-burrowed ghost raven))
               (fl>= (to-fl (hash-ref u 'energy 0.0) 0.0) 50.0)) ; physics: >=50.0e cast-ready battle spellcaster
          (let-values ([(ux uy) (uh-xy u vx vy)])
            (if (fl<= (dist2d ux uy vx vy) 18.0) ; physics: <=18.0t rear-leashed spellcaster co-frame span
                (cons (cons ux uy) acc)
                acc))
          acc)))
  (cond
    [(null? caster-pts) (values vx vy)]
    [else
     (define cn (exact->inexact (length caster-pts)))
     (define csx (for/fold ([s 0.0]) ([p (in-list caster-pts)]) (fl+ s (car p))))
     (define csy (for/fold ([s 0.0]) ([p (in-list caster-pts)]) (fl+ s (cdr p))))
     (define ccx (fl/ csx cn))
     (define ccy (fl/ csy cn))
     (define-values (cas-x cas-y _cd)
       (for/fold ([bx (caar caster-pts)] [by (cdar caster-pts)] [bd 1e9])
                 ([p (in-list caster-pts)])
         (define d0 (dist2d (car p) (cdr p) ccx ccy))
         (if (fl< d0 bd) (values (car p) (cdr p) d0) (values bx by bd))))
     (define-values (esx esy ecnt)
       (for/fold ([sx 0.0] [sy 0.0] [n 0])
                 ([ee (in-list (fp-grid-query-radius e-grid ex ey 8.0))]) ; physics: 8.0t enemy contact cluster radius
         (if (if armed-contact?
                 (armed-camera-focus-threat? ee)
                 (not (or (hash-ref MICRO-ENDGAME-NOISE-SYMS (fp-entry-sym ee) #f)
                          (entry-is-creep-tumor? ee))))
             (values (fl+ sx (fp-entry-x ee)) (fl+ sy (fp-entry-y ee)) (+ n 1))
             (values sx sy n))))
     (define ecx (if (> ecnt 0) (fl/ esx (exact->inexact ecnt)) ex))
     (define ecy (if (> ecnt 0) (fl/ esy (exact->inexact ecnt)) ey))
     (define mid-x (fl* 0.5 (fl+ ecx cas-x)))
     (define mid-y (fl* 0.5 (fl+ ecy cas-y)))
     ;; Clamp camera focus so caster medoid stays inside [cam_x +/- 10.0, cam_y +/- 7.0] inner 20x14 box
     (values (clamp-playable (flmax (fl- cas-x 10.0) (flmin (fl+ cas-x 10.0) mid-x))) ; physics: +/-10.0t inner 20x14 X box
             (clamp-playable (flmax (fl- cas-y 7.0)  (flmin (fl+ cas-y 7.0)  mid-y))))])) ; physics: +/-7.0t inner 20x14 Y box

(define (squad-has-onscreen-unit? fp sv budget)
  (define cx (squad-view-centroid-x sv))
  (define cy (squad-view-centroid-y sv))
  (for/or ([t (in-list (squad-view-unit-tags sv))])
    (define u (fp-ally-unit-by-tag fp t))
    (and u
         (let-values ([(ux uy) (uh-xy u cx cy)])
           (point-in-budget-viewport? budget ux uy)))))

;; Door checks use a fresh (role . tag) pair on every observation.
(define stranded-cam-last-ht (make-hash))
(define stranded-cam-pending-ht (make-hasheqv))
(define stranded-cam-known-xy #f)
(define stranded-cam-last-global-frame -9999) ; governor-param: -9999 initial frame sentinel

;; W73-L2 persistent micro state tables (reset automatically on match restart frame rollback)
(define UNIT-PREV-EHP-TABLE (make-hasheqv))
(define SQUAD-MINE-BAIT-TABLE (make-hasheq))
(define SQUAD-MUTA-MAGICBOX-TABLE (make-hasheq))
(define SQUAD-LIB-LEAPFROG-TABLE (make-hasheq))
(define SQUAD-PRE-SPLIT-TABLE (make-hasheq))
(define SQUAD-MELEE-WRAP-TABLE (make-hasheq))
(define WALL-HG-VIS-DEBOUNCE-TABLE (make-hasheqv))
(define W73-MICRO-LAST-GLOBAL-FRAME -9999) ; governor-param: -9999 initial frame sentinel

(define (reset-w73-micro-tables-if-rollback! frame)
  (when (< frame W73-MICRO-LAST-GLOBAL-FRAME)
    (hash-clear! UNIT-PREV-EHP-TABLE)
    (hash-clear! SQUAD-MINE-BAIT-TABLE)
    (hash-clear! SQUAD-MUTA-MAGICBOX-TABLE)
    (hash-clear! SQUAD-LIB-LEAPFROG-TABLE)
    (hash-clear! SQUAD-PRE-SPLIT-TABLE)
    (hash-clear! SQUAD-MELEE-WRAP-TABLE)
    (hash-clear! WALL-HG-VIS-DEBOUNCE-TABLE))
  (set! W73-MICRO-LAST-GLOBAL-FRAME frame))

(define (wall-structure-footprint-radius bsym)
  (case bsym
    [(pylon photon-cannon shield-battery spine-crawler spore-crawler supply-depot supply-depot-lowered)
     1.0] ; physics: 2x2 building half-footprint
    [(nexus command-center orbital-command planetary-fortress hatchery lair hive)
     2.5] ; physics: 5x5 TownHall half-footprint
    [else 1.5])) ; physics: 3x3 production/tech building half-footprint

;; Fallback 1-tile natural wall-door gap detector when squad-registry omits choke-door-xy (e.g. 1 guard unit).
(define (resolve-natural-wall-door-xy fp choke-door-xy nat-x nat-y home-x home-y)
  (cond
    [(and (pair? choke-door-xy) (real? (car choke-door-xy)) (real? (cdr choke-door-xy)))
     (cons (to-fl (car choke-door-xy) nat-x) (to-fl (cdr choke-door-xy) nat-y))]
    [(not (frame-perception? fp)) #f]
    [else
     (define ag (frame-perception-ally-all-grid fp))
     (define wall-bldgs
       (for/fold ([acc '()]) ([ae (in-list (fp-grid-query-radius ag nat-x nat-y 16.0))]) ; physics: 16.0t natural wall perimeter
         (define bs (fp-entry-sym ae))
         (if (and (fp-entry-bldg? ae)
                  (memq bs '(pylon gateway warp-gate cybernetics-core forge twilight-council
                             photon-cannon shield-battery evolution-chamber roach-warren
                             spawning-pool baneling-nest spine-crawler)))
             (cons ae acc)
             acc)))
     (let outer ([rem wall-bldgs] [best-xy #f] [best-sc 999.0])
       (cond
         [(or (null? rem) (null? (cdr rem))) best-xy]
         [else
          (define b1 (car rem))
          (define r1 (wall-structure-footprint-radius (fp-entry-sym b1)))
          (define-values (next-xy next-sc)
            (for/fold ([bxy best-xy] [bsc best-sc]) ([b2 (in-list (cdr rem))])
              (define r2 (wall-structure-footprint-radius (fp-entry-sym b2)))
              (define cd (dist2d (fp-entry-x b1) (fp-entry-y b1) (fp-entry-x b2) (fp-entry-y b2)))
              (define gap (fl- cd (fl+ r1 r2)))
              ;; 1-tile PvZ/PvP natural wall door has 0.45..2.65t surface gap between adjacent wall structures
              (if (and (fl>= gap 0.45) (fl<= gap 2.65)) ; physics: 1-tile natural doorway gap envelope
                  (let* ([mx (fl* 0.5 (fl+ (fp-entry-x b1) (fp-entry-x b2)))]
                         [my (fl* 0.5 (fl+ (fp-entry-y b1) (fp-entry-y b2)))]
                         [sc (fl+ (flabs (fl- gap 1.15)) (fl* 0.08 (dist2d mx my nat-x nat-y)))])
                    (if (fl< sc bsc) (values (cons mx my) sc) (values bxy bsc)))
                  (values bxy bsc))))
          (outer (cdr rem) next-xy next-sc)]))]))

;; A registry decision of #f releases the guard. Only standalone callers
;; without a registry may infer a door from adjacent buildings.
(define (registry-door? nav)
  (and (hash? nav) (hash-has-key? nav 'choke-door-tag)))

;; A worker scout can draw a response without tying up the camera. Keep
;; combat priority for actual attacks, multiple workers and proxy sites.
(define (lone-worker-scout? fp local-enemies)
  (define contacts
    (filter (lambda (e) (not (hash-ref MICRO-ENDGAME-NOISE-SYMS (fp-entry-sym e) #f)))
            local-enemies))
  (and (pair? contacts) (null? (cdr contacts))
       (pair? (frame-perception-ally-ths fp))
       (let* ([e (car contacts)] [u (fp-entry-unit e)])
         (and (memq (fp-entry-sym e) '(scv probe drone))
              (not (memv (hash-ref u 'order-ability-id 0) '(23 3674)))
              (not (fp-grid-ormap-within
                    (frame-perception-ally-all-grid fp) (fp-entry-x e) (fp-entry-y e)
                    18.0 ; physics: existing defensive perimeter around a town hall
                    (lambda (ally d2)
                      (or (memq (fp-entry-sym ally) '(nexus hatchery lair hive command-center
                                                       orbital-command planetary-fortress))
                          (and (fl<= d2 36.0) ; physics: six-tile worker melee approach
                               (or (fp-entry-bldg? ally)
                                   (memq (fp-entry-sym ally) '(scv probe drone))))))))))))

;; The registry assigns one shared forecast to the tags at each separate
;; contact. Keep their camera wait times independent of the control group.
;; A camera visit must not force the forecast or change ownership.
(define (field-camera-requests fp nav-meta sv x y reqs)
  (define plans (field-plans nav-meta (squad-view-id sv)))
  (define local (and plans (force plans)))
  (cond
    [(or (not local) (zero? (hash-count local))) reqs]
    [else
     (define groups (make-hasheq))
     (for ([tag (in-list (squad-view-unit-tags sv))])
       (define plan (hash-ref local tag #f))
       (when (and plan (fp-ally-unit-by-tag fp tag))
         (hash-update! groups plan (lambda (tags) (cons tag tags)) '())))
     (define primary (car reqs))
     (define near-tags '())
     (define others
       (for/fold ([out '()]) ([tags (in-hash-values groups)] #:when (pair? (cdr tags)))
         (define-values (sx sy)
           (for/fold ([sx 0.0] [sy 0.0]) ([tag (in-list tags)])
             (define-values (ux uy) (uh-xy (fp-ally-unit-by-tag fp tag) x y))
             (values (fl+ sx ux) (fl+ sy uy))))
         (define n (exact->inexact (length tags)))
         (define cx (fl/ sx n))
         (define cy (fl/ sy n))
         (cond
           [(fl<= (dist2d cx cy x y) SIM-ENGAGE-HORIZON-TILES)
            (set! near-tags (append tags near-tags))
            out]
           [else
            (define wing (struct-copy squad-view sv [unit-tags tags] [centroid-x cx] [centroid-y cy]))
            (define-values (wx wy) (squad-focus-xy fp wing))
            (define region (string->symbol (format "field-~a" (apply min tags))))
            (cons (field-camera-request region wx wy 1.08 #t 28 tags) out)]))) ; governor-param: ordinary battle priority and dwell
     (define primary-view
       (if (null? near-tags) primary
           (field-camera-request (squad-view-id sv) x y
                                 (camera-salience-request-salience primary)
                                 (camera-salience-request-urgent-crisis? primary)
                                 (camera-salience-request-min-dwell-frames primary)
                                 near-tags)))
     (append others (cons primary-view (cdr reqs)))]))

(define (nova-visit-axis caster target span)
  ;; Center the approach, keeping the caster inside the same 1.5 tile
  ;; viewport margin used for Nova point commands.
  (define room (flmax 0.0 (fl- (fl* 0.5 span) 1.5)))
  (fl+ caster (flmax (fl- 0.0 room) (flmin room (fl* 0.5 (fl- target caster))))))

(define (compute-squad-camera-requests fp squad-views home-under-breach? [effects '()] [ability-st #f]
                                       #:defense-recall-state [recall-st ability-st]
                                       #:nova-tracker [nova-tracker #f]
                                       #:camera-budget [camera-budget #f]
                                       #:cam-xy [cam-xy #f] #:nav-meta [nav-meta #f])
  (define frame (frame-perception-frame fp))
  (reset-w73-micro-tables-if-rollback! frame)
  (when (< frame stranded-cam-last-global-frame)
    (hash-clear! stranded-cam-last-ht)
    (hash-clear! stranded-cam-pending-ht)
    (set! stranded-cam-known-xy #f))
  (set! stranded-cam-last-global-frame frame)
  (hash-clear! stranded-cam-pending-ht)
  (define eff-cam-xy
    (cond
      [(and (pair? cam-xy) (real? (car cam-xy)) (real? (cdr cam-xy)))
       (cons (to-fl (car cam-xy) 0.0) (to-fl (cdr cam-xy) 0.0))]
      [(and (pair? stranded-cam-known-xy) (<= (- frame (car stranded-cam-known-xy)) 8)) ; physics: 8f recent camera sample
       (cdr stranded-cam-known-xy)]
      [else #f]))
  (define e-grid (frame-perception-enemy-all-grid fp))
  (define main-sv-cam
    (findf (lambda (sv) (and (eq? (squad-view-id sv) 'main-army) (pair? (squad-view-unit-tags sv))))
           squad-views))
  (define main-sv-sup
    (if main-sv-cam (to-fl (squad-view-supply main-sv-cam) 0.0) 0.0))
  (define main-active-battle-lock?
    (and home-under-breach?
         main-sv-cam
         (let-values ([(mcx mcy) (squad-focus-xy fp main-sv-cam)])
           (or (pair? (extract-live-hazards fp mcx mcy effects))
               (for/or ([ee (in-list (fp-grid-query-radius e-grid mcx mcy 22.0))]) ; physics: <=22.0t active mid-map battle lock scan
                 (define esym (fp-entry-sym ee))
                 (and (not (hash-ref MICRO-ENDGAME-NOISE-SYMS esym #f))
                      (let* ([raw-esym (uh-sym (fp-entry-unit ee))]
                             [ep (lookup-sim-unit-profile (if (eq? raw-esym 'unknown) esym raw-esym))]
                             [wr (flmax (sim-unit-profile-gnd-range ep) (sim-unit-profile-air-range ep))])
                        (and (or (fl> wr 0.0)
                                 (memq esym '(nydus-canal nydus-worm shield-battery spore-crawler spine-crawler
                                              photon-cannon bunker planetary-fortress high-templar viper infestor
                                              ghost raven disruptor disruptor-phased widow-mine-burrowed baneling)))
                             (fl<= (dist2d mcx mcy (fp-entry-x ee) (fp-entry-y ee))
                                   (flmax 19.0 (fl+ wr 3.5))))))))))) ; physics: max(19.0, weapon_rng + 3.5) mid-map battle contact
  (define combat-reqs
    (for/fold ([reqs '()]) ([sv (in-list squad-views)])
      (define sid (squad-view-id sv))
      (cond
        [(or (memq sid '(detectors-support recon-scout)) (null? (squad-view-unit-tags sv)))
         reqs]
        [(and (eq? sid 'home-defense)
              (not home-under-breach?)
              (= (length (squad-view-unit-tags sv)) 1))
         ;; Single peacetime choke-door unit: brief 8f non-crisis 0.87 glance on 90f cd until HOLD_POSITION (18) is set
         (define dt (car (squad-view-unit-tags sv)))
         (define du (fp-ally-unit-by-tag fp dt))
         (define-values (dx0 dy0) (if du (uh-xy du (squad-view-centroid-x sv) (squad-view-centroid-y sv))
                                      (values (squad-view-centroid-x sv) (squad-view-centroid-y sv))))
         (if (and du (or (not (hash? nav-meta)) (eqv? dt (hash-ref nav-meta 'choke-door-tag #f)))
                  (not (equal? (hash-ref du 'order-ability-id 0) 18)) ; physics: SC2 18 HOLD_POSITION
                  (>= (- frame (hash-ref stranded-cam-last-ht (cons 'choke-door dt) -9999)) 90)) ; pro-data: 90f door check cd
             (begin
               (hash-set! stranded-cam-last-ht (cons 'choke-door dt) frame)
               (cons (camera-salience-request 'home-defense dx0 dy0 0.87 #f 8) reqs)) ; governor-param: 0.87 (<1.08 battle lock)
             reqs)]
        [else
         (define-values (cx cy) (squad-focus-xy fp sv))
         (define st (squad-view-state sv))
         (define sv-live-units
           (for/fold ([acc '()]) ([t (in-list (squad-view-unit-tags sv))])
             (define u0 (fp-ally-unit-by-tag fp t))
             (if u0 (cons u0 acc) acc)))
         (define hazards (extract-live-hazards fp cx cy effects #:units sv-live-units))
         (define near-e (fp-grid-nearest e-grid cx cy 28.0)) ; physics: 28t engagement & siege camera scan horizon
         (define edist (if near-e (dist2d cx cy (fp-entry-x near-e) (fp-entry-y near-e)) 999.0))
         (define exposed-transport
           (for/or ([u (in-list sv-live-units)])
             (and (memq (uh-sym u) '(medivac warp-prism overlord-transport))
                  (or (positive? (to-fl (hash-ref u 'cargo-space-taken 0) 0.0))
                      (pair? (hash-ref u 'passengers '())))
                  (let-values ([(x y) (uh-xy u cx cy)])
                    (and (fp-enemy-aa-within? fp x y 10.0) (cons x y)))))) ; physics: anti-air approach horizon
         (define loaded-drop-near-enemy?
           (for/or ([t (in-list (squad-view-unit-tags sv))])
             (define u (fp-ally-unit-by-tag fp t))
             (and (hash? u)
                  (memq (uh-sym u) '(medivac warp-prism overlord-transport))
                  (> (to-fl (hash-ref u 'cargo-space-taken 0) 0.0) 0.0)
                  (fl<= edist 22.0)))) ; physics: <=22.0t loaded drop approach horizon
         (define stranded-siege-xy
           (for/or ([t (in-list (squad-view-unit-tags sv))])
             (define u (fp-ally-unit-by-tag fp t))
             (and (hash? u)
                  (let ([usym (uh-sym u)])
                    (and (memq usym '(viper siege-tank-sieged lurker-mp-burrowed lurker-burrowed
                                      liberator-ag widow-mine-burrowed oracle warp-prism disruptor))
                         (not (unit-busy-in-fp? fp t))
                         (let-values ([(ux uy) (uh-xy u cx cy)])
                           (define ubuffs (let ([v (hash-ref u 'buffs '())]) (if (list? v) v '())))
                           (define u-ne (fp-grid-nearest e-grid ux uy 30.0)) ; physics: 30t per-unit local enemy scan
                           (define u-edist (if u-ne (dist2d ux uy (fp-entry-x u-ne) (fp-entry-y u-ne)) 999.0))
                           (define viper-consume-ready?
                             (and (eq? usym 'viper)
                                  (fl< (to-fl (hash-ref u 'energy 0.0) 0.0) 60.0) ; physics: <60en Viper needs Consume recharge
                                  (fl> u-edist 12.0) ; physics: >12.0t clear of enemy threats during Consume
                                  (fp-grid-ormap-within
                                   (frame-perception-ally-all-grid fp) ux uy 16.0 ; physics: 16.0t nearby Zerg structure scan
                                   (lambda (ae0 _d2)
                                     (and (fp-entry-bldg? ae0)
                                          (let ([bh (fp-entry-unit ae0)])
                                            (and (hash? bh)
                                                 (fl> (to-fl (or (hash-ref bh 'hp #f) (hash-ref bh 'health #f) 0.0) 0.0)
                                                      450.0))))) ; physics: >450 HP safe Zerg building for Consume
                                   #:include-bldgs? #t)))
                           (define escort-prism-needs-pocket?
                             (and (eq? usym 'warp-prism)
                                  (eq? sid 'main-army)
                                  (memq st '(stage commit))
                                  (fl<= (+ (to-fl (hash-ref u 'cargo-space-taken 0) 0.0)
                                           (if (pair? (hash-ref u 'passengers #f)) 1.0 0.0))
                                        0.0) ; physics: 0-cargo unloaded escort Warp Prism
                                  (fl> (dist2d cx cy SC2-DEFAULT-HOME-BASE-X SC2-DEFAULT-HOME-BASE-Y) 24.0) ; physics: >24.0t forward army
                                  (fl> u-edist 12.0))) ; physics: >12.0t clear of enemy AA
                           (define recall?
                             (and home-under-breach? (eq? sid 'home-defense)
                                  (fl> u-edist LURKER-UNBURROW-CLEARANCE)
                                  (stalled-lurker-recall? recall-st u frame)))
                           ;; An observer can keep the targets visible while the caster
                           ;; withdraws beyond the camera. Revisit after recharge and
                           ;; let the normal viewport planner choose movement or a cast.
                           (define nova-return?
                             (and (eq? usym 'disruptor) nova-tracker camera-budget
                                  (not (point-in-budget-viewport? camera-budget ux uy))
                                  (not home-under-breach?)
                                  (fl> u-edist DISRUPTOR-MAX-REACH-RANGE)
                                  u-ne (not (fp-entry-air? u-ne))
                                  (not (fp-entry-hallucination? u-ne))
                                  (eqv? (hash-ref (fp-entry-unit u-ne) 'display-type 1) 1)
                                  (sc2-enemy-unit-targetable? (fp-entry-unit u-ne))
                                  (disruptor-recharged? nova-tracker u frame)))
                           (define (visit)
                             (if nova-return?
                                 (list (nova-visit-axis ux (fp-entry-x u-ne)
                                                       (fairplay-tactical-budget-viewport-w camera-budget))
                                       (nova-visit-axis uy (fp-entry-y u-ne)
                                                       (fairplay-tactical-budget-viewport-h camera-budget))
                                       #f #t)
                                 (list ux uy viper-consume-ready? recall?)))
                           (define needs-visit?
                             (or viper-consume-ready? recall? nova-return?
                                 escort-prism-needs-pocket?
                                 (and (memq usym '(siege-tank-sieged lurker-mp-burrowed lurker-burrowed liberator-ag))
                                      (fl> u-edist 20.0)) ; physics: >20.0t stranded siege unit needs non-crisis viewport unsiege
                                 (and (eq? usym 'widow-mine-burrowed)
                                      (fl> u-edist 24.0)) ; physics: >24.0t idle burrowed mine clear of enemies
                                 (and (eq? usym 'oracle)
                                      (fl>= (to-fl (hash-ref u 'energy 0.0) 0.0) 95.0) ; physics: Stasis Ward ready
                                      (not (memv 99 ubuffs)) ; physics: SC2 buff 99 Oracle weapon
                                      (not (memv 56 ubuffs))))) ; physics: SC2 buff 56 Pulsar Beam
                           (and needs-visit?
                                (let* ([prev-f (hash-ref stranded-cam-last-ht t -9999)] ; governor-param: -9999 never-visited sentinel
                                       [cam-arrived?
                                        (and (pair? eff-cam-xy)
                                             (fl<= (dist2d (car eff-cam-xy) (cdr eff-cam-xy) ux uy) 12.0))]) ; physics: <=12.0t camera arrival
                                  (hash-set! stranded-cam-pending-ht t (cons ux uy))
                                  (cond
                                    [(<= (- frame prev-f) 8) ; physics: 8f fixation sub-step continuation window
                                     (visit)]
                                    [(>= (- frame prev-f) 180) ; governor-param: >=180f (8.0s) cooldown prevents camera starvation
                                     (when cam-arrived?
                                       (hash-set! stranded-cam-last-ht t frame))
                                     (visit)]
                                    [else #f])))))))))
         ;; Compute active armed-enemy range envelope for Law 3 camera salience (covers range-13/14 Tempests/Tanks even in 'stage)
         (define local-e-cands (fp-grid-query-radius e-grid cx cy 28.0)) ; physics: 28t engagement & artillery camera scan
         (define-values (sq-x-fv sq-y-fv sq-xy-n)
           (if (null? local-e-cands)
               (values (make-flvector 0 0.0) (make-flvector 0 0.0) 0)
               (let ()
                 (define sxs '()) (define sys '())
                 (for ([t (in-list (squad-view-unit-tags sv))])
                   (define u0 (fp-ally-unit-by-tag fp t))
                   (when u0
                     (let-values ([(ux0 uy0) (uh-xy u0 cx cy)])
                       (set! sxs (cons ux0 sxs))
                       (set! sys (cons uy0 sys)))))
                 (define sn (length sxs))
                 (define sxfv (make-flvector sn 0.0))
                 (define syfv (make-flvector sn 0.0))
                 (for ([i (in-range sn)] [x (in-list sxs)] [y (in-list sys)])
                   (flvector-set! sxfv i x)
                   (flvector-set! syfv i y))
                 (values sxfv syfv sn))))
         (define-values (armed-edist max-e-weapon-rng local-armed-eval)
           (for/fold ([mad 999.0] [mwr 0.0] [aev 0.0]) ([ee (in-list local-e-cands)]) ; physics: 999.0t sentinel, 0.0 initial range/val
             (define esym (fp-entry-sym ee))
             (define raw-esym (uh-sym (fp-entry-unit ee)))
             (cond
               [(hash-ref MICRO-ENDGAME-NOISE-SYMS esym #f)
                (values mad mwr aev)]
               [else
                (define ep (lookup-sim-unit-profile (if (eq? raw-esym 'unknown) esym raw-esym)))
                (define wr (flmax (sim-unit-profile-gnd-range ep) (sim-unit-profile-air-range ep)))
                (define armed?
                  (or (fl> wr 0.0)
                      (memq esym '(nydus-canal nydus-worm shield-battery spore-crawler spine-crawler
                                   photon-cannon bunker planetary-fortress high-templar viper infestor
                                   ghost raven disruptor disruptor-phased widow-mine-burrowed baneling))))
                (if (not armed?)
                    (values mad mwr aev)
                    (let* ([ex (fp-entry-x ee)]
                           [ey (fp-entry-y ee)]
                           [d0-init (let ([dx (fl- cx ex)] [dy (fl- cy ey)]) (fl+ (fl* dx dx) (fl* dy dy)))]
                           [d2-min
                            (for/fold ([d2m d0-init]) ([si (in-range sq-xy-n)])
                              (define dx (fl- (flvector-ref sq-x-fv si) ex))
                              (define dx2 (fl* dx dx))
                              (if (fl< dx2 d2m)
                                  (let* ([dy (fl- (flvector-ref sq-y-fv si) ey)]
                                         [d2 (fl+ dx2 (fl* dy dy))])
                                    (if (fl< d2 d2m) d2 d2m))
                                  d2m))]
                           [d-min (flsqrt d2-min)])
                      (values (flmin mad d-min)
                              (flmax mwr wr)
                              (if (fl<= d-min 19.0) ; physics: <=19.0t engaged enemy frontline value
                                  (fl+ aev (sim-unit-profile-value ep))
                                  aev))))])))
         (define armed-crisis-horizon
           (flmax 19.0 (fl+ max-e-weapon-rng 3.5))) ; physics: max(19.0, max_enemy_weapon_rng + 3.5) active engagement envelope
         (define has-armed-contact?
           (fl<= armed-edist armed-crisis-horizon))
         (define harass-worker-or-armed-contact?
           (or has-armed-contact?
               (and (memq sid '(harass-prong-a harass-prong-b))
                    (for/or ([ee (in-list local-e-cands)])
                      (and (memq (fp-entry-sym ee) '(scv probe drone drone-burrowed))
                           (fl<= (dist2d cx cy (fp-entry-x ee) (fp-entry-y ee)) 15.0)))))) ; physics: <=15.0t live enemy workers at harass target
         (define live-contact-crisis?
           (or (pair? hazards)
               (and (memq sid '(main-army home-defense)) has-armed-contact?)
               (and (fl<= edist 19.0) ; physics: <=19.0t live frontline contact keeps screen on army over routine home build
                    (or (not (memq sid '(harass-prong-a harass-prong-b)))
                        has-armed-contact?))
               loaded-drop-near-enemy?))
         (define high-stakes-caster-or-val?
           (and (memq sid '(main-army home-defense))
                has-armed-contact?
                (let ()
                  (define-values (has-rc? sq-val)
                    (for/fold ([rc? #f] [sv0 0.0]) ([t (in-list (squad-view-unit-tags sv))])
                      (define u0 (fp-ally-unit-by-tag fp t))
                      (if (not (hash? u0))
                          (values rc? sv0)
                          (let-values ([(ux0 uy0) (uh-xy u0 cx cy)])
                            (define us0 (uh-sym u0))
                            (define uv0 (sim-unit-profile-value (lookup-sim-unit-profile us0)))
                            (define c-ok?
                              (and (memq us0 '(high-templar sentry viper infestor infestor-burrowed ghost raven))
                                   (fl>= (to-fl (hash-ref u0 'energy 0.0) 0.0) 50.0) ; physics: >=50.0e cast-ready spellcaster
                                   (fl<= (dist2d ux0 uy0 cx cy) 18.0))) ; physics: <=18.0t engaged spellcaster span
                            (values (or rc? c-ok?) (fl+ sv0 uv0))))))
                  (or has-rc?
                      (and (not (eq? st 'stage))
                           (fl>= sq-val 1500.0) ; pro-data: >=1500.0 engaged allied army value
                           (fl>= local-armed-eval 1200.0)))))) ; pro-data: >=1200.0 engaged enemy army value excludes lone spotters
         (define hd-local-intercept-glance?
           (and (eq? sid 'home-defense)
                home-under-breach?
                main-sv-cam
                (not high-stakes-caster-or-val?)
                (or main-active-battle-lock?
                    (and (fl>= main-sv-sup (fl* 1.5 (flmax 1.0 (to-fl (squad-view-supply sv) 0.0)))) ; governor-param: bounded local intercept subset (<0.67x main-army)
                         (not (pair? hazards))
                         (or (not has-armed-contact?)
                             (fl< local-armed-eval 1200.0)))))) ; pro-data: <1200.0 local raid stays below 1.08 active battle lock
         (define-values (req-x req-y salience crisis? dwell)
           (cond
             [exposed-transport
              (values (car exposed-transport) (cdr exposed-transport) 1.08 #t 20)] ; governor-param: live combat priority and dwell
             [(and (memq sid '(home-defense reinforce-staging))
                   (null? hazards) (not loaded-drop-near-enemy?)
                   (lone-worker-scout? fp local-e-cands))
              (values cx cy 0.87 #f 12)] ; governor-param: same short glance as a small local intercept
             [(and (eq? sid 'home-defense) home-under-breach?)
              (cond
                [(and (fl> edist 28.0) (null? hazards)) ; physics: >28.0t away marching home across empty map -- never lock 1.08 crisis camera on empty transit
                 (values cx cy 0.52 #f 16)] ; governor-param: 0.52 peacetime march salience yields camera to breached TownHall
                [high-stakes-caster-or-val?
                 (values cx cy 1.14 #t 36)] ; governor-param: 1.14 / 36f high-stakes home battle protects 112f crisis dwell
                [hd-local-intercept-glance?
                 (values cx cy 0.87 #f 12)] ; governor-param: 0.87 (<1.08 battle lock) local drop/runby intercept glance
                [else
                 (values cx cy 1.08 #t 20)])] ; governor-param: 1.08 (>0.98+0.08) urgent home breach crisis dwell
             [(and (eq? sid 'harass-prong-b)
                   (fl<= edist 15.5) ; physics: <=15.5t active spell-excursion cast window (off-screen CG6 walks 29.5->15.5t cleanly)
                   (< (frame-perception-minerals fp) 650) ; governor-param: <650M yields camera to 1.12 home macro builds/warp-ins on high bank
                   (for/or ([t (in-list (squad-view-unit-tags sv))])
                     (define u0 (fp-ally-unit-by-tag fp t))
                     (and (hash? u0)
                          (memq (uh-sym u0) '(viper infestor infestor-burrowed high-templar ghost raven))
                          (fl>= (to-fl (hash-ref u0 'energy 0.0) 0.0)
                                (if (eq? (uh-sym u0) 'raven) 50.0 75.0))))) ; sc2-constant: 50e Matrix / 75e Cloud-Abduct-EMP-Storm-Fungal
              (values cx cy 1.15 #t 16)] ; governor-param: 1.15 / 16f brief cast-window focus beats 1.14 standoff lock without starving macro
             [live-contact-crisis?
              (if high-stakes-caster-or-val?
                  (values cx cy 1.14 #t 36) ; governor-param: 1.14 / 36f active caster / >=1500-val battle protects 112f dwell
                  (values cx cy 1.08 #t 28))] ; governor-param: 1.08 (>0.98+0.08) live battle lock preempts routine home builds
             [(and (memq sid '(harass-prong-a harass-prong-b))
                   (fl<= edist 14.0) ; physics: <=14.0t active worker/defender harass radius
                   harass-worker-or-armed-contact?)
              (values cx cy 0.99 #t 24)] ; governor-param: 24f active drop/harass micro dwell
             [(and (eq? sid 'main-army) (eq? st 'commit) (fl<= edist 24.0)) ; physics: 24.0t pre-contact engagement horizon
              (values cx cy SALIENCE-MAIN-COMMIT #f 32)] ; governor-param: 32f pre-contact main commit dwell
             [(and (eq? sid 'main-army) (eq? st 'retreat))
              (values cx cy SALIENCE-MAIN-RETREAT (fl<= edist 26.0) 28)] ; governor-param: 0.96 urgent retreat priority beats scan/bind
             [(and (eq? sid 'main-army) (eq? st 'stage))
              (values cx cy SALIENCE-MAIN-STAGE #f 28)] ; governor-param: 28f concave staging dwell
             [(and (eq? sid 'main-army) (eq? st 'commit))
              (values cx cy 0.52 #f 24)] ; governor-param: 0.52 peacetime march salience yields to home expansions/macro
             [else
              (values cx cy SALIENCE-TRANSIT #f 20)]))
         (define base-reqs
           (if (and (eq? sid 'reinforce-staging)
                    (not live-contact-crisis?)
                    (< (- frame (hash-ref stranded-cam-last-ht 'reinforce-peacetime-cam -9999)) 40)) ; pro-data: 40f (1.8s) peacetime reinforce-staging glance cooldown prevents redundant SPM churn
               reqs
               (begin
                 (when (and (eq? sid 'reinforce-staging) (not live-contact-crisis?))
                   (hash-set! stranded-cam-last-ht 'reinforce-peacetime-cam frame))
                 (field-camera-requests
                  fp nav-meta sv req-x req-y
                  (cons (camera-salience-request sid req-x req-y salience crisis? dwell) reqs)))))
         (if stranded-siege-xy
             (cons (camera-salience-request
                    'stranded-siege (first stranded-siege-xy) (second stranded-siege-xy)
                    (cond [(fourth stranded-siege-xy) 1.12] ; governor-param: urgent revisit below a 1.14 high-stakes battle
                          [(third stranded-siege-xy) 0.99] ; governor-param: urgent Viper Consume recharge glance
                          [else 0.94]) ; governor-param: independent stranded-siege backup bid
                    (or (third stranded-siege-xy) (fourth stranded-siege-xy)) 20)
                   base-reqs)
             base-reqs)])))
  ;; Check standalone/tethered support units (threatened Overlord/Medivac/WarpPrism, energized Overseer)
  (define det-sv
    (for/or ([sv (in-list squad-views)])
      (and (eq? (squad-view-id sv) 'detectors-support)
           (pair? (squad-view-unit-tags sv))
           sv)))
  (define det-reqs
    (if (not det-sv)
        '()
        (let ()
          (define urgent-det-pt
            (for/or ([t (in-list (squad-view-unit-tags det-sv))])
              (define u (fp-ally-unit-by-tag fp t))
              (and (hash? u)
                   (let ([usym (uh-sym u)])
                     (let-values ([(ux uy) (uh-xy u 32.0 32.0)])
                       (cond
                         [(eq? usym 'overlord)
                          (define near-aa?
                            (fp-grid-ormap-within
                             (frame-perception-enemy-all-grid fp) ux uy 13.0 ; physics: 13.0t Overlord anti-air danger radius
                             (lambda (ee _d2)
                               (and (not (fp-entry-bldg? ee))
                                    (not (not (memq (fp-entry-sym ee)
                                                    '(marine stalker queen hydralisk phoenix void-ray viking-fighter
                                                      corruptor mutalisk cyclone thor thor-ap ghost battlecruiser carrier tempest))))))
                             #:include-bldgs? #f))
                          (and near-aa?
                               (let ([prev-f (hash-ref stranded-cam-last-ht t -9999)])
                                 (cond
                                   [(<= (- frame prev-f) 8) (cons ux uy)] ; physics: 8f fixation sub-step continuation
                                   [(>= (- frame prev-f) 96) ; governor-param: 96f (4.3s) Overlord escape glance cooldown
                                    (hash-set! stranded-cam-last-ht t frame)
                                    (cons ux uy)]
                                   [else #f])))]
                         [(eq? usym 'viper)
                          (define v-en (to-fl (hash-ref u 'energy 0.0) 0.0))
                          (define v-chan?
                            (or (memv (hash-ref u 'order-ability-id 0) '(2069 2073)) ; physics: SC2 2069/2073 ViperConsume
                                (for/or ([o (in-list (let ([v (hash-ref u 'orders '())]) (if (list? v) v '())))])
                                  (and (hash? o) (memv (hash-ref o 'ability-id 0) '(2069 2073))))))
                          (define v-ne (fp-grid-nearest (frame-perception-enemy-all-grid fp) ux uy 20.0))
                          (define v-ed (if v-ne (dist2d ux uy (fp-entry-x v-ne) (fp-entry-y v-ne)) 999.0))
                          (define near-consume-bldg?
                            (and (fl< v-en 150.0) ; physics: recharge Viper up to >=150.0e via Consume
                                 (not v-chan?)
                                 (fl> v-ed 12.0) ; physics: >12.0t clear of enemy threats
                                 (fp-grid-ormap-within
                                  (frame-perception-ally-all-grid fp) ux uy 16.0 ; physics: 16.0t nearby structure
                                  (lambda (ae0 _d2)
                                    (and (fp-entry-bldg? ae0)
                                         (let ([bh (fp-entry-unit ae0)])
                                           (and (hash? bh)
                                                (fl> (to-fl (or (hash-ref bh 'hp #f) (hash-ref bh 'health 0.0)) 0.0) 450.0))))) ; physics: >450 HP safe structure
                                  #:include-bldgs? #t)))
                          (and near-consume-bldg?
                               (let ([prev-f (hash-ref stranded-cam-last-ht t -9999)])
                                 (cond
                                   [(<= (- frame prev-f) 8) (cons ux uy)] ; physics: 8f fixation continuation
                                   [(>= (- frame prev-f) 48) ; governor-param: 48f (2.1s) ViperConsume recharge glance cadence
                                    (hash-set! stranded-cam-last-ht t frame)
                                    (cons ux uy)]
                                   [else #f])))]
                         [else
                          ;; Overseer SpawnChangeling (181) is a bound-CG NoTarget hotkey: never jump camera for >=50e Changeling!
                          (define ne (fp-grid-nearest (frame-perception-enemy-all-grid fp) ux uy 14.0))
                          (and ne (cons ux uy))]))))))
          (cond
            [urgent-det-pt
             (list (camera-salience-request 'detectors-support (car urgent-det-pt) (cdr urgent-det-pt)
                                            (if (< (frame-perception-minerals fp) 600) 1.09 0.99) ; governor-param: 1.09 Viper Consume glance yields to 1.12 macro build at >=600M
                                            #t 12))] ; governor-param: 12f brief Viper Consume / support survival focus
            [(null? combat-reqs)
             (let-values ([(dx dy) (squad-focus-xy fp det-sv)])
               (list (camera-salience-request 'detectors-support dx dy SALIENCE-HARASS-CONTACT #f 24)))]
            [else '()]))))
  ;; Check if a Supply Depot needs urgent ramp raise (enemy ground <=10t) or lower-for-exit (friendly army <=6.5t)
  (define maybe-terran-fp?
    (let ([rc (frame-perception-race fp)])
      (or (not rc) (memq rc '(Terran terran Random random)))))
  (define depot-exit-req
    (and maybe-terran-fp?
         (let ([ag (frame-perception-ally-all-grid fp)])
           (define av (spatial-grid-entries ag))
           (for/or ([i (in-range (spatial-grid-count ag))])
        (define ae (vector-ref av i))
        (and (fp-entry-bldg? ae)
             (let ([bsym (fp-entry-sym ae)]
                   [raw-bsym (uh-sym (fp-entry-unit ae))]
                   [bx (fp-entry-x ae)]
                   [by (fp-entry-y ae)])
               (cond
                 [(and (or (eq? raw-bsym 'supply-depot-lowered)
                           (eq? bsym 'supply-depot-lowered))
                       (pair? (fp-grid-query-radius (frame-perception-enemy-ground-grid fp) bx by 10.0))) ; physics: 10.0t ramp seal radius
                  (camera-salience-request 'home-defense bx by 1.10 #t 16)] ; governor-param: 1.10 urgent raise ramp depot vs ground breach
                 [(and (eq? raw-bsym 'supply-depot)
                       (null? (fp-grid-query-radius (frame-perception-enemy-ground-grid fp) bx by 10.0))
                       (let ([near-squad-u
                              (filter (lambda (near-a)
                                        (and (not (fp-entry-bldg? near-a))
                                             (not (memq (fp-entry-sym near-a) '(scv overlord medivac)))))
                                      (fp-grid-query-radius ag bx by 5.5))]) ; physics: 5.5t blocked squad proximity
                         (or (>= (length near-squad-u) 4) ; pro-data: >=4 squad cohort blocked at ramp depot
                             (and (for/or ([nb (in-list (fp-grid-query-radius ag bx by 4.2))]) ; physics: 4.2t wall structure
                                    (and (fp-entry-bldg? nb) (not (= (fp-entry-tag nb) (fp-entry-tag ae)))))
                                  (for/or ([near-a (in-list near-squad-u)])
                                    (unit-busy-in-fp? fp (fp-entry-tag near-a)))))))
                  (camera-salience-request 'home-defense bx by 0.92 #f 12)] ; governor-param: 0.92 (<1.08 battle lock) ramp depot lower
                 [else #f])))))))
  (define bunker-repair-req
    (and maybe-terran-fp?
         (let ([ag (frame-perception-ally-all-grid fp)])
      (for/fold ([best #f]) ([sd (in-list (frame-perception-ally-static-def fp))])
        (define su0 (if (fp-entry? sd) (fp-entry-unit sd) sd))
        (define raw-bsym (uh-sym su0))
        (define-values (bx by) (uh-xy su0 32.0 32.0))
        (define btag (uh-tag su0))
        (define b-damaged?
          (and (hash? su0)
               (let* ([hp0 (to-fl (hash-ref su0 'hp 400.0) 400.0)]
                      [mhp0 (flmax 1.0 (to-fl (hash-ref su0 'max-hp hp0) hp0))])
                 (fl< (fl/ hp0 mhp0) 0.999))))
        (if (not (and (memq raw-bsym '(bunker planetary-fortress))
                      (fl>= (uh-progress su0) 0.999)
                      (for/or ([ee (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp) bx by
                                                                  (if b-damaged? 22.0 15.0)))]) ; physics: 15.0t proactive / 22.0t damaged Bunker threat
                        (and (not (fp-entry-bldg? ee))
                             (not (memq (fp-entry-sym ee) '(scv probe drone drone-burrowed overlord observer)))))))
            best
            (let* ([scv-near
                    (sort (filter (lambda (se)
                                    (define su (fp-entry-unit se))
                                    (and (eq? (fp-entry-sym se) 'scv)
                                         (hash? su)
                                         (not (eq? (hash-ref su 'has-build-order? #f) #t))
                                         (fl>= (to-fl (hash-ref su 'hp 45.0) 45.0) 25.0)))
                                  (fp-grid-query-radius ag bx by 34.0)) ; physics: 34.0t Main-to-Natural SCV pull scan
                          <
                          #:key (lambda (se) (dist2d bx by (fp-entry-x se) (fp-entry-y se))))]
                   [rep-cnt
                    (for/sum ([se (in-list scv-near)])
                      (define su (fp-entry-unit se))
                      (if (or (and (memv (hash-ref su 'order-ability-id 0) '(168 316 3685))
                                   (equal? (hash-ref su 'order-target-id 0) btag))
                              (for/or ([o (in-list (let ([v (hash-ref su 'orders '())]) (if (list? v) v '())))])
                                (and (hash? o)
                                     (memv (hash-ref o 'ability-id 0) '(168 316 3685))
                                     (equal? (or (hash-ref o 'target-unit-tag #f)
                                                 (hash-ref o 'target-id #f)
                                                 (hash-ref o 'target-tag 0))
                                             btag))))
                          1 0))]
                   [co-scvs
                    (filter (lambda (se)
                              (and (fl<= (flabs (fl- (fp-entry-x se) bx)) 15.0) ; physics: <=15.0t co-screen span in 24x16
                                   (fl<= (flabs (fl- (fp-entry-y se) by)) 9.5))) ; physics: <=9.5t co-screen span in 24x16
                            scv-near)]
                   [walk-cnt
                    (for/sum ([se (in-list scv-near)])
                      (define su (fp-entry-unit se))
                      (if (and (equal? (hash-ref su 'order-ability-id 0) 16)
                               (real? (hash-ref su 'order-target-x #f))
                               (real? (hash-ref su 'order-target-y #f))
                               (fl<= (dist2d bx by (to-fl (hash-ref su 'order-target-x 0.0) 0.0)
                                                   (to-fl (hash-ref su 'order-target-y 0.0) 0.0))
                                     5.5))
                          1 0))]
                   [first-load-f
                    (hash-ref! stranded-cam-last-ht (cons 'bunker-first-f btag) (lambda () frame))]
                   [needs-bunker-load?
                    (and (eq? raw-bsym 'bunker)
                         (<= (- frame first-load-f) 8) ; physics: 8f immediate garrison window when >=3 bio stand beside Bunker
                         (>= (for/sum ([be (in-list (fp-grid-query-radius ag bx by 2.5))]) ; physics: 2.5t adjacent Bunker apron
                               (if (memq (fp-entry-sym be) '(marine marauder)) 1 0))
                             3))]
                   [cand
                    (begin
                      (when (>= (+ (length co-scvs) walk-cnt) 4)
                        (hash-set! stranded-cam-last-ht (cons 'bunker-scv btag) frame))
                      (cond
                        [(>= rep-cnt 4)
                         (camera-salience-request 'home-defense bx by 1.08 #t 20)]
                        [(>= (length co-scvs) 4)
                         (define top4 (take co-scvs 4))
                         (define min-x (apply min bx (map fp-entry-x top4)))
                         (define max-x (apply max bx (map fp-entry-x top4)))
                         (define min-y (apply min by (map fp-entry-y top4)))
                         (define max-y (apply max by (map fp-entry-y top4)))
                         (define cx* (clamp-fl (fl* 0.5 (fl+ min-x max-x)) (fl- bx 10.0) (fl+ bx 10.0)))
                         (define cy* (clamp-fl (fl* 0.5 (fl+ min-y max-y)) (fl- by 6.5) (fl+ by 6.5)))
                         (camera-salience-request 'home-defense cx* cy* 1.15 #t 16)] ; governor-param: 1.15 frames Bunker + >=4 SCVs
                        [(and (not needs-bunker-load?)
                              (< (+ (length co-scvs) walk-cnt) 4)
                              (pair? scv-near)
                              (>= (- frame (hash-ref stranded-cam-last-ht (cons 'bunker-scv btag) -9999)) 112)) ; governor-param: 112f post-pull cd
                         (define s0 (car scv-near))
                         (camera-salience-request 'home-defense (fp-entry-x s0) (fp-entry-y s0) 1.15 #t 12)] ; governor-param: 12f Main SCV pull glance
                        [else
                         (camera-salience-request 'home-defense bx by 1.15 #t 16)]))])
              (if (or (not best)
                      (fl> (camera-salience-request-salience cand)
                           (camera-salience-request-salience best)))
                  cand
                  best)))))))
  ;; Share one projectile camera request across steering and dodging. Recheck
  ;; the impact area every step, including while waiting for fixation.
  (define nova-ball-req
    (or (active-ally-nova-camera-request fp ability-st)
        (let ([pt (incoming-projectile-focus fp)])
          (and pt (camera-salience-request 'nova-ball (car pt) (cdr pt) 0.99 #t 12))))) ; governor-param: Nova priority, worker dodge dwell
  ;; W73-L2: Natural 1-tile wall-door Hold Position camera glance when a Protoss Zealot/Adept door-plug
  ;; needs viewport placement or snap-back onto the doorway gap (even when home-defense has >= 2 units!).
  (define wall-door-plug-req
    (and (frame-perception? fp)
         (eq? (frame-perception-race fp) 'Protoss)
         (>= (- frame (hash-ref stranded-cam-last-ht 'natural-wall-door -9999)) 36) ; pro-data: 36f minimum door glance cadence
         (<= (length (frame-perception-ally-ths fp)) 4) ; pro-data: 1..4 base PvZ/PvP natural wall-door defense phase
         (let* ([ths (frame-perception-ally-ths fp)]
                [th-pts (for/fold ([acc '()]) ([te (in-list ths)])
                          (define tu (if (fp-entry? te) (fp-entry-unit te) te))
                          (if (hash? tu)
                              (let-values ([(tx0 ty0) (uh-xy tu SC2-DEFAULT-HOME-BASE-X SC2-DEFAULT-HOME-BASE-Y)])
                                (cons (cons tx0 ty0) acc))
                              acc))]
                [nx0 (if (pair? th-pts) (caar th-pts) SC2-DEFAULT-NATURAL-X)]
                [ny0 (if (pair? th-pts) (cdar th-pts) SC2-DEFAULT-NATURAL-Y)]
                [has-plug-near?
                 (fp-grid-ormap-within (frame-perception-ally-ground-grid fp) nx0 ny0 18.0 ; physics: 18.0t doorway Zealot/Adept prefilter
                                       (lambda (ae _d2) (memq (fp-entry-sym ae) '(zealot adept)))
                                       #:include-bldgs? #f)]
                [door-xy (if (registry-door? nav-meta)
                             (hash-ref nav-meta 'choke-door-xy #f)
                             (and has-plug-near?
                                  (resolve-natural-wall-door-xy fp #f nx0 ny0 SC2-DEFAULT-HOME-BASE-X SC2-DEFAULT-HOME-BASE-Y)))])
           (and door-xy
                (let* ([dx0 (car door-xy)]
                       [dy0 (cdr door-xy)]
                       [ag (frame-perception-ally-ground-grid fp)]
                       [plugs (filter (lambda (ae) (memq (fp-entry-sym ae) '(zealot adept)))
                                      (fp-grid-query-radius ag dx0 dy0 14.0))] ; physics: <=14.0t nearby Zealot/Adept door-plug candidates
                       [already-holding-door?
                        (for/or ([ae (in-list plugs)])
                          (define u (fp-entry-unit ae))
                          (and (fl<= (dist2d (fp-entry-x ae) (fp-entry-y ae) dx0 dy0) 0.95) ; physics: <=0.95t inside 1-tile wall gap
                               (hash? u)
                               (equal? (hash-ref u 'order-ability-id 0) 18)))] ; physics: SC2 18 HOLD_POSITION
                       [enemy-near-door?
                        (pair? (fp-grid-query-radius (frame-perception-enemy-ground-grid fp) dx0 dy0 13.0))] ; physics: <=13.0t incoming runby urgency
                       [cd-frames (if enemy-near-door? 36 90)]) ; pro-data: 36f urgent snap-back / 90f peacetime door check
                  (and (pair? plugs)
                       (not already-holding-door?)
                       (>= (- frame (hash-ref stranded-cam-last-ht 'natural-wall-door -9999)) cd-frames)
                       (begin
                         (hash-set! stranded-cam-last-ht 'natural-wall-door frame)
                         (camera-salience-request 'home-defense dx0 dy0
                                                  (if enemy-near-door? 0.98 0.89)
                                                  enemy-near-door? 10))))))))
  (define undefended-breached-th-req
    (and home-under-breach?
         (not main-active-battle-lock?)
         (= (length (frame-perception-ally-ths fp)) 1) ; physics: sole surviving TownHall under breach when defenders are >24.0t out on map
         (let* ([te (car (frame-perception-ally-ths fp))]
                [tu (if (fp-entry? te) (fp-entry-unit te) te)])
           (and (hash? tu)
                (let-values ([(tx0 ty0) (uh-xy tu SC2-DEFAULT-HOME-BASE-X SC2-DEFAULT-HOME-BASE-Y)])
                  (and (not (ormap (lambda (r)
                                     (and (eq? (camera-salience-request-squad-id r) 'home-defense)
                                          (camera-salience-request-urgent-crisis? r)
                                          (fl<= (dist2d tx0 ty0
                                                        (camera-salience-request-focus-x r)
                                                        (camera-salience-request-focus-y r))
                                                24.0))) ; physics: <=24.0t defenders already fighting at breached sole TownHall
                                   combat-reqs))
                       (for/or ([ee (in-list (fp-grid-query-radius e-grid tx0 ty0 16.0))]) ; physics: <=16.0t active armed breach on sole TownHall
                         (and (not (fp-entry-bldg? ee))
                              (not (memq (fp-entry-sym ee) '(scv probe drone drone-burrowed overlord observer changeling)))))
                       (camera-salience-request 'home-defense tx0 ty0 1.08 #t 20))))))) ; governor-param: 1.08 urgent sole-TownHall breach crisis dwell
  (define all-reqs
    (append (if nova-ball-req (list nova-ball-req) '())
            (if bunker-repair-req (list bunker-repair-req) '())
            (if depot-exit-req (list depot-exit-req) '())
            (if wall-door-plug-req (list wall-door-plug-req) '())
            (if undefended-breached-th-req (list undefended-breached-th-req) '())
            det-reqs
            combat-reqs))
  (cond
    [(pair? all-reqs) all-reqs]
    [else
      ;; Zero-army defensive structure glance (threatened lowered Depot only; burrowed Creep Tumors never bid here)
     (define ag (frame-perception-ally-all-grid fp))
     (define av (spatial-grid-entries ag))
     (define depot-pt
       (for/or ([i (in-range (spatial-grid-count ag))])
         (define ae (vector-ref av i))
         (and (fp-entry-bldg? ae)
              (eq? (fp-entry-sym ae) 'supply-depot-lowered)
              (pair? (fp-grid-query-radius (frame-perception-enemy-ground-grid fp)
                                           (fp-entry-x ae) (fp-entry-y ae) 10.0))
              (cons (fp-entry-x ae) (fp-entry-y ae)))))
     (if depot-pt
         (list (camera-salience-request 'home-defense (car depot-pt) (cdr depot-pt) 0.99 #t 20))
         '())]))

;; -----------------------------------------------------------------------------
;; 4. Tier A (Off-Screen) & Tier B (On-Screen) Squad Batch Emitter
;; -----------------------------------------------------------------------------

(define MICRO-CHANNEL-ORDER-IDS
  ;; 173 Graviton Beam, 249 Neural, 401 Yamato, 1766 Archon, 2069/2073 Viper Consume,
  ;; 2324 Lock-On, 2358 Tactical Jump, 2714 Steady Targeting
  '(173 249 401 1766 2069 2073 2324 2358 2714))

(define MICRO-APPROACH-CAST-ORDER-IDS
  ;; 74 Fungal, 140 Feedback, 1036 Storm, 1442/3687 Blink, 1526 Force Field, 1628 EMP, 1664 Transfuse,
  ;; 2063 Blinding Cloud, 2067 Abduct, 2338 Bile, 2346 Nova, 2542 Parasitic Bomb, 2700 Shadow Stride, 3747 Matrix, 3753 AAM
  '(74 140 1036 1442 1526 1628 1664 2063 2067 2338 2346 2542 2700 3687 3747 3753))

;; Let an exact move finish before Hold Position cancels the last step.
;; Rounded minimap orders still need correction when the camera arrives.
(define (finishing-door-move? u door)
  (and door (equal? (hash-ref u 'order-ability-id 0) 16)
       (equal? (hash-ref u 'order-target-x #f) (car door))
       (equal? (hash-ref u 'order-target-y #f) (cdr door))
       (let-values ([(x y) (uh-xy u (car door) (cdr door))])
         (> (dist2d x y (car door) (cdr door)) 0.25)))) ; physics: quarter-tile centering tolerance

(define (unit-order-ability-ids-micro u)
  (if (not (hash? u))
      '()
      (let* ([top-id (hash-ref u 'order-ability-id #f)]
             [ords (hash-ref u 'orders '())]
             [from-ords
              (if (list? ords)
                  (for/fold ([acc '()]) ([o (in-list ords)])
                    (cond
                      [(exact-positive-integer? o) (cons o acc)]
                      [(hash? o)
                       (define aid (or (hash-ref o 'ability-id #f) (hash-ref o 'ability_id #f)))
                       (if (exact-positive-integer? aid) (cons aid acc) acc)]
                      [else acc]))
                  '())])
        (if (exact-positive-integer? top-id) (cons top-id from-ords) from-ords))))

(define (unit-channeling-order? u)
  (and (hash? u)
       (for/or ([aid (in-list (unit-order-ability-ids-micro u))])
         (not (not (memv aid MICRO-CHANNEL-ORDER-IDS))))))

;; SC2 still reports the airborne type while a Liberator moves into
;; position. Only its current order establishes that deployment is active.
(define (liberator-deploying? u)
  (and (hash? u)
       (eq? (uh-sym u) 'liberator)
       (eqv? (hash-ref u 'order-ability-id #f) MORPH-LIBERATOR-AG-ABILITY-ID)))

;; A group move or attack can interrupt deployment before the Prism's
;; type changes. Only protect an active order. Hazard dodges run first,
;; and nearby anti-air can still force the Prism to move.
(define (prism-deploying-safely? fp u)
  (and (hash? u)
       (eq? (uh-sym u) 'warp-prism)
       (eqv? (hash-ref u 'order-ability-id #f) MORPH-WARP-PRISM-PHASING-ABILITY-ID)
       (let-values ([(x y) (uh-xy u 0.0 0.0)])
         (not (fp-enemy-aa-within? fp x y 10.0))))) ; physics: same clearance as escort deployment

(define (unit-approach-cast-protected? u oledger frame)
  (cond
    [(not (hash? u)) #f]
    [else
     (define uid (uh-tag u))
     (define aids (unit-order-ability-ids-micro u))
     (define app-aid
       (for/or ([aid (in-list aids)])
         (and (memv aid MICRO-APPROACH-CAST-ORDER-IDS) aid)))
     (cond
       [app-aid
        (define trk
          (and (> uid 0)
               (in-progress-order-ledger? oledger)
               (order-ledger-unit-active-order oledger uid)))
        (define lf
          (and (tracked-order? trk)
               (eq? (tracked-order-kind trk) 'cast-spell)
               (tracked-order-issued-frame trk)))
        (define prev (and (> uid 0) (hash-ref UNIT-APPROACH-CAST-TABLE uid #f)))
        (define start-f
          (cond
            [(and (pair? prev) (= (car prev) app-aid)) (cdr prev)]
            [(exact-integer? lf)
             (when (> uid 0) (hash-set! UNIT-APPROACH-CAST-TABLE uid (cons app-aid lf)))
             lf]
            [else
             (when (> uid 0) (hash-set! UNIT-APPROACH-CAST-TABLE uid (cons app-aid frame)))
             frame]))
        (<= (max 0 (- frame start-f)) APPROACH-CAST-PROTECT-FRAMES)]
       [else
        (when (> uid 0) (hash-remove! UNIT-APPROACH-CAST-TABLE uid))
        (define has-obs-ords?
          (or (hash-has-key? u 'orders) (hash-has-key? u 'order-ability-id)))
        (and (not has-obs-ords?)
             (> uid 0)
             (in-progress-order-ledger? oledger)
             (let ([trk (order-ledger-unit-active-order oledger uid)])
               (and (tracked-order? trk)
                    (eq? (tracked-order-kind trk) 'cast-spell)
                    (<= (max 0 (- frame (tracked-order-issued-frame trk)))
                        APPROACH-CAST-PROTECT-FRAMES))))])]))

(define (medivac-unloaded? u)
  (and (hash? u)
       (eq? (uh-sym u) 'medivac)
       (fl<= (to-fl (hash-ref u 'cargo-space-taken 0) 0.0) 0.0)
       (not (pair? (hash-ref u 'passengers #f)))))

(define (caster-ready-spell-window-hold? u ux uy enemy-entries)
  (and (hash? u)
       (pair? enemy-entries)
       (memq (uh-sym u) '(viper ghost high-templar infestor infestor-burrowed))
       (fl>= (to-fl (hash-ref u 'energy 0.0) 0.0) 75.0) ; physics: >=75.0e cast-ready offensive spell energy
       (not (for/or ([ee (in-list enemy-entries)] #:when (not (fp-entry-bldg? ee)))
              (fl<= (dist2d ux uy (fp-entry-x ee) (fp-entry-y ee)) 6.5))) ; physics: <=6.5t direct danger forces leash
       (for/or ([ee (in-list enemy-entries)] #:when (not (fp-entry-bldg? ee)))
         (define d (dist2d ux uy (fp-entry-x ee) (fp-entry-y ee)))
         (and (fl>= d (if (eq? (uh-sym u) 'high-templar) 6.8 7.5)) ; physics: 6.8..14.0t keeps +1.85t back-shifted Storm <=9.0t
              (fl<= d 14.0)
              (not (hash-ref MICRO-ENDGAME-NOISE-SYMS (fp-entry-sym ee) #f))))))

(define (melee-enemy-entry? ee)
  (and (not (fp-entry-bldg? ee))
       (not (fp-entry-air? ee))
       (let ([esym (fp-entry-sym ee)])
         (or (memq esym '(zealot zergling baneling ultralisk dark-templar broodling))
             (fl<= (sim-unit-profile-gnd-range (lookup-sim-unit-profile esym)) 1.5)))))

(define (melee-in-mineral-line? fp ee)
  (and (memq (fp-entry-sym ee) '(zealot zergling))
       (not (fp-entry-hallucination? ee))
       (eqv? (hash-ref (fp-entry-unit ee) 'display-type 1) 1)
       (fp-grid-ormap-within
        (frame-perception-ally-ground-grid fp) (fp-entry-x ee) (fp-entry-y ee)
        1.5 ; physics: melee contact including movement between observations
        (lambda (w _)
          (and (fp-entry-true-worker? w)
               (for/or ([th (in-list (frame-perception-ally-ths fp))])
                 (define-values (x y) (uh-xy th 0.0 0.0))
                 (and (not (uh-flying? th))
                      (fl<= (dist2d x y (fp-entry-x w) (fp-entry-y w))
                            SC2-BASE-RESOURCE-RADIUS)))))
        #:include-bldgs? #f)))

(define (ordinary-melee-pursuit? enemies)
  ;; A charge or splash can close the gap faster than the walking
  ;; speed estimate. Keep moving under mixed or uncertain pressure.
  (for/and ([ee (in-list enemies)] #:when (fp-entry-combat? ee))
    (define sym (fp-entry-sym ee))
    (define stats (hash-ref SC2-UNIT-COMBAT-STATS-TABLE sym #f))
    (and stats (melee-enemy-entry? ee)
         (not (eq? sym 'zealot))
         (zero? (hash-ref stats 'splash-radius))
         (not (fp-entry-hallucination? ee))
         (eqv? (hash-ref (fp-entry-unit ee) 'display-type 1) 1)
         (not (eqv? (hash-ref (fp-entry-unit ee) 'cloak 0) 1))))) ; sc2-constant: undetected cloak

;; A cooldown step out of a one-body gap can expose the entire
;; mineral line. Keep each shielded shooter between the two faces
;; while it has both a shot and a working battery in reach.
(define (covered-gap? fp u enemies)
  (define sym (uh-sym u))
  (define-values (x y) (uh-xy u 0.0 0.0))
  (define r (unit-collision-radius sym))
  (define g (frame-perception-ally-all-grid fp))
  (and (memq sym '(stalker adept immortal))
       (positive? (hash-ref u 'shield 0.0))
       (for/or ([e (in-list enemies)] #:when (fp-entry-combat? e))
         (<= (dist2d x y (fp-entry-x e) (fp-entry-y e))
             (+ r (unit-max-range u) (unit-collision-radius (fp-entry-sym e)))))
       (fp-grid-ormap-within g x y 6.0 ; physics: Shield Battery recharge range
         (lambda (e _)
           (and (eq? (fp-entry-sym e) 'shield-battery)
                (fp-entry-ready-ally? e) (ready-battery? (fp-entry-unit e)))))
       (let ([walls
              (for/list ([e (in-list (fp-grid-query-radius g x y 4.0))] ; physics: town hall half-width and defender
                         #:when (and (fp-entry-bldg? e) (not (fp-entry-air? e))
                                     (fp-entry-ready-ally? e)))
                (define dx (- (fp-entry-x e) x))
                (define dy (- (fp-entry-y e) y))
                (define h (wall-structure-footprint-radius (fp-entry-sym e)))
                ;; Count contact at a corner even when the center has
                ;; just crossed the end of the building face.
                (define ax (abs dx))
                (define ay (abs dy))
                (and (<= (dist2d 0.0 0.0 (max 0.0 (- ax h)) (max 0.0 (- ay h))) r)
                     (cond
                       [(> ax ay) (if (< dx 0) 'left 'right)]
                       [(> ay ax) (if (< dy 0) 'down 'up)]
                       [else #f])))])
         (or (and (memq 'left walls) (memq 'right walls) #t)
             (and (memq 'down walls) (memq 'up walls) #t)))))

(struct shooter (tag x y reach speed radius cooldown))

(define (retreat-volley movers enemies in-view? covering?)
  ;; Only target a pursuer already in range. Count eligible shooters from
  ;; the current formation, including the collision radii at both ends.
  (define melee (filter melee-enemy-entry? enemies))
  (define n (length movers))
  ;; Keep two pairs together in a small skirmish. Larger forces still
  ;; require four shooters and four movers for a split.
  (define small? (and (< n 8) (null? melee))) ; governor-param: two groups of four
  (define group-min (if (or small? (and covering? (< n 8))) 2 4)) ; governor-param: never leave a lone mover
  (define ready
    (for/list ([u (in-list movers)]
               #:when (and (not (uh-flying? u))
                           (not (unit-fragile-caster-leash? u))
                           (if covering?
                               (zero? (uh-weapon-cooldown-frames u))
                               (fl<= (uh-weapon-cooldown-frames u) READY-COOLDOWN-MAX-FRAMES))))
      (define p (lookup-sim-unit-profile (uh-mode-sym u)))
      (define-values (x y) (uh-xy u -999.0 -999.0))
      (define radius (sim-unit-profile-radius p))
      (define stats (hash-ref SC2-UNIT-COMBAT-STATS-TABLE (uh-mode-sym u) #f))
      (define exposed-sec
        (fl+ (fl/ (fl+ (uh-weapon-cooldown-frames u) (exact->inexact ONSCREEN-MICRO-BEAT-FRAMES))
                  SC2-FASTER-FPS)
             (if stats (to-fl (hash-ref stats 'damage-point 0.0) 0.0) 0.0)))
      (and stats (fl> (sim-unit-profile-speed p) 0.0)
           (fl> (current-ground-range p) 1.5) ; physics: ranged ground attackers
           (not (for/or ([ee (in-list melee)])
                  (define ep (lookup-sim-unit-profile (fp-entry-sym ee)))
                  (fl<= (dist2d x y (fp-entry-x ee) (fp-entry-y ee))
                        (fl+ (fl+ radius (sim-unit-profile-radius ep))
                             (fl+ (sim-unit-profile-gnd-range ep)
                                  (fl* exposed-sec
                                       (if (and covering? (eq? (fp-entry-sym ee) 'zergling))
                                           6.58 ; physics: Metabolic Boost
                                           (sim-unit-profile-speed ep))))))))
           (shooter (uh-tag u) x y (fl+ radius (current-ground-range p))
                    (sim-unit-profile-speed p) radius (uh-weapon-cooldown-frames u)))))
  (define candidates (filter values ready))
  (define (life ee)
    (define p (lookup-sim-unit-profile (fp-entry-sym ee)))
    (fp-unit-total-hp (fp-entry-unit ee) (sim-unit-profile-max-hp p) (sim-unit-profile-max-shield p)))
  ;; Keep the rear rank moving with units that cannot shoot.
  (define (group best)
    (and best
         (let* ([ee (car best)]
                [units (cdr best)]
                [k (length units)]
                [choose
                 (if (or (= n k) (>= (- n k) group-min))
                     units
                     (take (sort units <
                                 #:key (lambda (u)
                                         (dist2d (shooter-x u) (shooter-y u)
                                                 (fp-entry-x ee) (fp-entry-y ee)))
                                 #:cache-keys? #t)
                           (- n group-min)))])
           (cons ee (map shooter-tag choose)))))
  (and (>= (length candidates) group-min)
       (for/fold ([best #f] [size 0] #:result (group best))
                 ([ee (in-list enemies)]
                  #:break (and (= size n) (not covering?))
                  #:when (and (fp-entry-combat? ee) (not (fp-entry-bldg? ee))
                              (not (fp-entry-air? ee)) (not (fp-entry-hallucination? ee))
                              (eqv? (hash-ref (fp-entry-unit ee) 'display-type 1) 1)
                              (not (eqv? (hash-ref (fp-entry-unit ee) 'cloak 0) 1)) ; sc2-constant: undetected cloak
                              (in-view? (fp-entry-x ee) (fp-entry-y ee))))
         (define enemy (lookup-sim-unit-profile (fp-entry-sym ee)))
         (define er (sim-unit-profile-radius enemy))
         (define enemy-reach (fl+ er (current-ground-range enemy)))
         (define shots
           (for/list ([u (in-list candidates)]
                      #:when (fl<= (dist2d (shooter-x u) (shooter-y u)
                                           (fp-entry-x ee) (fp-entry-y ee))
                                   (fl+ er (shooter-reach u))))
             u))
         ;; A small group should turn only if the opponent can already
         ;; shoot back and match its speed. Do not wait out a cooldown.
         (define firing
           (if (or (not small?) (and (>= n 4) (= (length shots) n)))
               shots
               (for/list ([u (in-list shots)]
                          #:when (and (fl= (shooter-cooldown u) 0.0)
                                      (fl>= (sim-unit-profile-speed enemy) (shooter-speed u))
                                      (fl<= (dist2d (shooter-x u) (shooter-y u)
                                                    (fp-entry-x ee) (fp-entry-y ee))
                                            (fl+ enemy-reach (shooter-radius u)))))
                 u)))
         (define k (length firing))
         ;; Prefer finishing a wounded pursuer if the same number can
         ;; fire. This also lets separated groups share a target click.
         (if (and (>= k group-min) (or (= k n) (>= n (* 2 group-min)))
                  (or (> k size)
                      (and covering? (= k size) best (< (life ee) (life (car best))))))
             (values (cons ee firing) k)
             (values best size)))))

(define (melee-swarm-closing-on-bio? pool enemy-entries scx scy)
  (define bio-units
    (filter (lambda (u) (memq (uh-sym u) '(marine marauder ghost reaper))) pool))
  (cond
    [(or (null? bio-units) (null? enemy-entries)) #f]
    [else
     (define-values (gnd-cnt melee-cnt gnd-sup melee-sup)
       (for/fold ([gc 0] [mc 0] [gs 0.0] [ms 0.0])
                 ([ee (in-list enemy-entries)]
                  #:when (and (not (fp-entry-bldg? ee))
                              (not (fp-entry-air? ee))
                              (not (memq (fp-entry-sym ee) '(scv probe drone drone-burrowed)))
                              (not (hash-ref MICRO-ENDGAME-NOISE-SYMS (fp-entry-sym ee) #f))))
         (define esup (flmax 0.5 (fp-entry-sup ee)))
         (if (melee-enemy-entry? ee)
             (values (+ gc 1) (+ mc 1) (fl+ gs esup) (fl+ ms esup))
             (values (+ gc 1) mc (fl+ gs esup) ms))))
     (and (> gnd-cnt 0)
          (or (fl>= (fl/ (exact->inexact melee-cnt) (exact->inexact gnd-cnt)) 0.35) ; pro-data: >=35% melee ground threat share
              (and (fl> gnd-sup 0.0) (fl>= (fl/ melee-sup gnd-sup) 0.35)))
          (for/or ([bu (in-list bio-units)])
            (define-values (bx by) (uh-xy bu scx scy))
            (for/or ([ee (in-list enemy-entries)] #:when (melee-enemy-entry? ee))
              (fl<= (dist2d bx by (fp-entry-x ee) (fp-entry-y ee)) 4.0))))])) ; physics: <=4.0t melee closing distance on Bio

(define (unit-fragile-caster-leash? u)
  (define sym (uh-sym u))
  (cond
    [(eq? sym 'raven)
     ;; Keep Ravens behind main-army unless step-squad-abilities! emits Matrix/AAM
     #t]
    [(eq? sym 'medivac)
     ;; Unloaded Medivacs use dedicated 3.8t rear bio tether; loaded Medivacs stay on safety leash
     (not (medivac-unloaded? u))]
    [(memq sym '(high-templar infestor infestor-burrowed viper disruptor disruptor-phased
                 swarm-host swarm-host-mp overseer overseer-siege-mode
                 warp-prism warp-prism-phasing observer))
     #t]
    [(eq? sym 'oracle)
     (define buffs (let ([v (and (hash? u) (hash-ref u 'buffs '()))]) (if (list? v) v '())))
     (not (or (memq 'oracle-weapon buffs) (memq 'pulsar-beam buffs) (memv 99 buffs)))]
    [else #f]))

(define MICRO-CREEP-TUMOR-SYMS
  (hasheq 'creep-tumor #t 'creep-tumor-burrowed #t 'creep-tumor-queen #t))

(define MICRO-TACTICAL-BLDG-SYMS
  (hasheq 'nydus-canal #t 'nydus-worm #t
          'shield-battery #t 'spore-crawler #t 'spine-crawler #t
          'photon-cannon #t 'bunker #t 'planetary-fortress #t))

(define MICRO-SPAWNED-SUBMUNITION-SYMS
  (hasheq 'interceptor #t 'broodling #t
          'locust #t 'locust-mp #t 'locust-flying #t 'locust-mp-flying #t
          'auto-turret #t 'autoturret #t))

(define MICRO-ENDGAME-NOISE-SYMS
  (hasheq 'overlord #t 'overseer #t 'overseer-siege-mode #t
          'observer #t 'observer-siege-mode #t
          'larva #t 'egg #t))

(define (entry-canonical-and-raw-sym ee)
  (define csym (fp-entry-sym ee))
  (define rsym (uh-sym (fp-entry-unit ee)))
  (values csym (if (eq? rsym 'unknown) csym rsym)))

(define (entry-is-spawned-submunition? ee)
  (define-values (csym rsym) (entry-canonical-and-raw-sym ee))
  (or (hash-ref MICRO-SPAWNED-SUBMUNITION-SYMS csym #f)
      (hash-ref MICRO-SPAWNED-SUBMUNITION-SYMS rsym #f)))

(define (entry-is-creep-tumor? ee)
  (define-values (csym rsym) (entry-canonical-and-raw-sym ee))
  (or (hash-ref MICRO-CREEP-TUMOR-SYMS csym #f)
      (hash-ref MICRO-CREEP-TUMOR-SYMS rsym #f)))

(define (entry-is-tactical-priority-bldg? ee)
  (define-values (csym rsym) (entry-canonical-and-raw-sym ee))
  (or (hash-ref MICRO-TACTICAL-BLDG-SYMS csym #f)
      (hash-ref MICRO-TACTICAL-BLDG-SYMS rsym #f)))

(define (entry-is-armed-or-tactical-threat? ee)
  (cond
    [(entry-is-creep-tumor? ee) #f]
    [(entry-is-tactical-priority-bldg? ee) #t]
    [else
     (define-values (csym rsym) (entry-canonical-and-raw-sym ee))
     (define ep (lookup-sim-unit-profile csym))
     (or (> (sim-unit-profile-gnd-hits ep) 0)
         (> (sim-unit-profile-air-hits ep) 0)
         (memq csym '(high-templar viper infestor ghost raven disruptor disruptor-phased
                      oracle baneling widow-mine widow-mine-burrowed
                      swarm-host swarm-host-mp swarm-host-burrowed
                      medivac warp-prism warp-prism-phasing)))]))

;; A Zergling wave inside the mineral line can lose contact if its two wings
;; spread around the nearest Pylon. Only focus a visible worker on a clear
;; approach. Keep the normal attack against defenders or a blocking wall.
(define (exposed-mineral-worker entries budget sx sy sz)
  (define target
    (for/fold ([best #f] [distance 8.0] #:result best) ; physics: Zergling sight
              ([e (in-list entries)] #:when (memq (fp-entry-sym e) '(probe drone scv)))
      (define u (fp-entry-unit e))
      (define d (dist2d sx sy (fp-entry-x e) (fp-entry-y e)))
      (if (and (fl<= d distance) (positive? (fp-entry-tag e))
               (eqv? (hash-ref u 'display-type #f) 1) ; physics: visible, no fog snapshots
               (real? (hash-ref u 'z #f))
               (fl< (flabs (fl- sz (to-fl (hash-ref u 'z) sz))) 0.9) ; physics: same plateau
               (point-in-budget-viewport? budget (fp-entry-x e) (fp-entry-y e)))
          (values e d)
          (values best distance))))
  (and target
       (let ([tx (fp-entry-x target)] [ty (fp-entry-y target)])
         (and (for/or ([e (in-list entries)])
                (and (memq (fp-entry-sym e) '(nexus hatchery lair hive command-center orbital-command))
                     (not (fp-entry-air? e))
                     (fl<= (dist2d tx ty (fp-entry-x e) (fp-entry-y e)) 11.0))) ; physics: mineral line
              (for/and ([e (in-list entries)])
                (cond
                  [(memq (fp-entry-sym e) '(probe drone scv supply-depot-lowered)) #t]
                  ;; Anti-air towers still occupy space on the path to a miner.
                  [(and (not (raid-aa-tower? (fp-entry-sym e)))
                        (entry-is-armed-or-tactical-threat? e)) #f]
                  [(and (fp-entry-bldg? e) (not (fp-entry-air? e)))
                   ;; Include the corners of square building footprints.
                   (define r (fl+ (unit-collision-radius 'zergling)
                                  (fl* (flsqrt 2.0) (wall-structure-footprint-radius (fp-entry-sym e)))))
                   (fl> (point-segment-dist-sq (fp-entry-x e) (fp-entry-y e) sx sy tx ty)
                        (fl* r r))]
                  [else #t]))
              target))))

(define (zero-armed-enemies-in-weapon-window? units enemy-entries scx scy)
  (cond
    [(or (null? units) (null? enemy-entries)) #t]
    [else
     ;; W53-P1-4: Hoist ally (ux, uy, rng+2.0) into flat flvectors + bbox once outside enemy loop
     (define n (length units))
     (define ax-fv (make-flvector n 0.0))
     (define ay-fv (make-flvector n 0.0))
     (define ar-fv (make-flvector n 0.0))
     (define ar2-fv (make-flvector n 0.0))
     (define mnx 1e9) (define mxx -1e9) (define mny 1e9) (define mxy -1e9)
     (for ([i (in-range n)] [au (in-list units)])
       (define-values (ux uy) (uh-xy au scx scy))
       (define r (fl+ (unit-max-range au) 2.0)) ; physics: weapon range + 2.0t armed threat clearance window
       (flvector-set! ax-fv i ux)
       (flvector-set! ay-fv i uy)
       (flvector-set! ar-fv i r)
       (flvector-set! ar2-fv i (fl* r r))
       (when (fl< (fl- ux r) mnx) (set! mnx (fl- ux r)))
       (when (fl> (fl+ ux r) mxx) (set! mxx (fl+ ux r)))
       (when (fl< (fl- uy r) mny) (set! mny (fl- uy r)))
       (when (fl> (fl+ uy r) mxy) (set! mxy (fl+ uy r))))
     (not (for/or ([ee (in-list enemy-entries)])
            (define ex (fp-entry-x ee))
            (define ey (fp-entry-y ee))
            (and (fl>= ex mnx) (fl<= ex mxx) (fl>= ey mny) (fl<= ey mxy)
                 (entry-is-armed-or-tactical-threat? ee)
                 (for/or ([i (in-range n)])
                   (define r (flvector-ref ar-fv i))
                   (define dx (fl- (flvector-ref ax-fv i) ex))
                   (and (fl<= (flabs dx) r)
                        (let ([dy (fl- (flvector-ref ay-fv i) ey)])
                          (and (fl<= (flabs dy) r)
                               (fl<= (fl+ (fl* dx dx) (fl* dy dy)) (flvector-ref ar2-fv i)))))))))]))

(define (armed-ranged-or-splash-enemies-present? enemy-entries)
  (for/or ([ee (in-list enemy-entries)])
    (define esym (fp-entry-sym ee))
    (cond
      [(fp-entry-bldg? ee)
       (and (memq esym '(photon-cannon bunker planetary-fortress spine-crawler))
            (fl>= (uh-progress (fp-entry-unit ee)) 0.999))] ; physics: >=99.9% active armed static defense
      [(hash-ref MICRO-ENDGAME-NOISE-SYMS esym #f) #f]
      [else
       (define ep (lookup-sim-unit-profile esym))
       (or (fl> (flmax (sim-unit-profile-gnd-range ep) (sim-unit-profile-air-range ep)) 1.5) ; physics: >1.5t ranged weapon
           (memq esym '(ghost high-templar viper infestor infestor-burrowed raven
                        disruptor disruptor-phased baneling widow-mine widow-mine-burrowed
                        archon ultralisk lurker lurker-mp lurker-burrowed lurker-mp-burrowed
                        siege-tank siege-tank-sieged)))])))

(define (high-templar-psi-blast-desperation? u pool enemy-entries [ally-upgrades '()])
  (and (hash? u)
       (eq? (uh-sym u) 'high-templar)
       (pair? enemy-entries)
       (fl< (to-fl (hash-ref u 'energy 0.0) 0.0) 50.0) ; physics: <50.0e lacks Feedback (50e) and Psi Storm (75e)
       (not (for/or ([up (in-list (if (list? ally-upgrades) ally-upgrades '()))])
              (memq up '(psi-storm psionic-storm psi-storm-tech))))
       (not (for/or ([au (in-list pool)])
              (not (memq (uh-sym au)
                         '(high-templar sentry observer observer-siege-mode
                           warp-prism warp-prism-phasing probe)))))))

(define (unarmed-caster? u)
  (and (hash? u) (rear-caster-type? (uh-sym u))))

(define (immobile-rooted-siege-unit? u)
  (and (hash? u)
       (let ([s (uh-sym u)])
         (or (memq s '(siege-tank-sieged lurker-mp-burrowed lurker-burrowed liberator-ag))
             (and (memq s '(lurker lurker-mp))
                  (or (eq? (hash-ref u 'burrowed #f) #t)
                      (eq? (hash-ref u 'is-burrowed #f) #t)))))))

;; A move cannot relocate deployed artillery. Keep it eligible for attack
;; orders and let the mode controller decide when to pack up.
(define (mobile-point-tags fp tags)
  (filter (lambda (t) (not (immobile-rooted-siege-unit? (and fp (fp-ally-unit-by-tag fp t)))))
          tags))

(define (high-templar-suppress-psi-blast? u pool enemy-entries [ally-upgrades '()])
  (and (hash? u)
       (eq? (uh-sym u) 'high-templar)
       (not (high-templar-psi-blast-desperation? u pool enemy-entries ally-upgrades))))

(define (suppress-caster-forward-attack? u pool enemy-entries [ally-upgrades '()])
  (or (unarmed-caster? u)
      (high-templar-suppress-psi-blast? u pool enemy-entries ally-upgrades)))

(define (caster-escort-point fp x y back-x back-y)
  ;; The usual trailing offset can still put a support group next to
  ;; the cannon. Check the actual click, including minimap rounding.
  (define clearance 10.5) ; physics: 7t gun, 2.5t building and 1t body
  (define (defense tx ty)
    (and fp
         (for/first ([e (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp)
                                                       tx ty clearance))]
                     #:when (and (memq (fp-entry-sym e) STATIC-DEF-FORTRESS-BLDG-SYMS)
                                 (fl>= (uh-progress (fp-entry-unit e)) 0.999)))
           e)))
  (define danger (defense x y))
  (cond
    [(not danger) (cons x y)]
    [else
     (define bx (fp-entry-x danger))
     (define by (fp-entry-y danger))
     (define d (dist2d bx by back-x back-y))
     (and (fl> d 0.0)
          (let* ([k (fl/ (fl+ clearance OFFSCREEN-MINIMAP-GRID-TILES) d)]
                 [px (quantize-minimap (fl+ bx (fl* k (fl- back-x bx))))]
                 [py (quantize-minimap (fl+ by (fl* k (fl- back-y by))))])
            (and (not (defense px py)) (cons px py))))]))

(define (compute-high-templar-rear-leash-pt u pool enemy-entries scx scy fux fuy ex ey)
  (define-values (ux uy) (uh-xy u scx scy))
  (define-values (bsx bsy bcnt)
    (for/fold ([sx 0.0] [sy 0.0] [cnt 0]) ([au (in-list pool)])
      (if (memq (uh-sym au)
                '(high-templar viper infestor infestor-burrowed sentry disruptor disruptor-phased
                  swarm-host swarm-host-mp swarm-host-burrowed raven medivac
                  observer observer-siege-mode overseer overseer-siege-mode
                  overlord overlord-transport warp-prism warp-prism-phasing
                  oracle probe drone drone-burrowed scv))
          (values sx sy cnt)
          (let-values ([(ax0 ay0) (uh-xy au scx scy)])
            (values (fl+ sx ax0) (fl+ sy ay0) (+ cnt 1))))))
  (define buf-cx (if (> bcnt 0) (fl/ bsx (exact->inexact bcnt)) scx))
  (define buf-cy (if (> bcnt 0) (fl/ bsy (exact->inexact bcnt)) scy))
  (define ne-armed
    (for/fold ([be #f] [bd 999.0] #:result be)
              ([ee (in-list enemy-entries)] #:when (entry-is-armed-or-tactical-threat? ee))
      (define d0 (dist2d ux uy (fp-entry-x ee) (fp-entry-y ee)))
      (if (fl< d0 bd) (values ee d0) (values be bd))))
  (define nex (if ne-armed (fp-entry-x ne-armed) ex))
  (define ney (if ne-armed (fp-entry-y ne-armed) ey))
  (define adx (fl- nex buf-cx))
  (define ady (fl- ney buf-cy))
  (define ad (flsqrt (fl+ (fl* adx adx) (fl* ady ady))))
  (define afux (if (fl> ad 0.5) (fl/ adx ad) fux)) ; physics: 0.5t non-degenerate combat axis threshold
  (define afuy (if (fl> ad 0.5) (fl/ ady ad) fuy))
  (define apux (fl- 0.0 afuy))
  (define apuy afux)
  (define buf-back (fl+ (fl* (fl- nex buf-cx) afux) (fl* (fl- ney buf-cy) afuy)))
  (define storm-ready-ht?
    (and (eq? (uh-sym u) 'high-templar)
         (fl>= (to-fl (hash-ref u 'energy 0.0) 0.0) 75.0))) ; physics: >=75.0e PsiStorm-ready HighTemplar
  (define req-back
    (if storm-ready-ht?
        (clamp-fl (if (> bcnt 0) (fl+ (flmax 0.0 buf-back) 1.9) 7.0) 6.9 7.2) ; physics: 6.9..7.2t clears 6.0t bio & keeps +1.85t Storm <=9.0t
        (flmax 11.2 (if (> bcnt 0) (fl+ (flmax 0.0 buf-back) 3.0) 11.2)))) ; physics: >=11.2t (>10.5t) <75e / Zerg caster rear leash
  (define lat (clamp-fl (fl+ (fl* (fl- ux buf-cx) apux) (fl* (fl- uy buf-cy) apuy)) -2.5 2.5)) ; physics: <=2.5t lateral screen cover
  (values (clamp-playable (fl+ (fl- nex (fl* req-back afux)) (fl* lat apux)))
          (clamp-playable (fl+ (fl- ney (fl* req-back afuy)) (fl* lat apuy)))))

(define (extract-nuke-points-from-effects effects [extra-pts '()])
  (define base-pts
    (for/fold ([acc '()]) ([p (in-list (if (list? extra-pts) extra-pts '()))])
      (cond
        [(and (pair? p) (real? (car p)) (real? (cdr p)))
         (cons (cons (to-fl (car p) 0.0) (to-fl (cdr p) 0.0)) acc)]
        [(and (hash? p) (real? (hash-ref p 'x #f)) (real? (hash-ref p 'y #f)))
         (cons (cons (to-fl (hash-ref p 'x) 0.0) (to-fl (hash-ref p 'y) 0.0)) acc)]
        [else acc])))
  (for/fold ([acc base-pts]) ([ef (in-list (if (list? effects) effects '()))])
    (cond
      [(and (pair? ef) (real? (car ef)) (real? (cdr ef)))
       (cons (cons (to-fl (car ef) 0.0) (to-fl (cdr ef) 0.0)) acc)]
      [(not (hash? ef)) acc]
      [else
       (define eid (hash-ref ef 'effect-id (hash-ref ef 'id 0)))
       (define esym (hash-ref ef 'type (hash-ref ef 'name (hash-ref ef 'effect 'none))))
       (if (not (or (eqv? eid 7) (memq esym '(nuke-persistent nuke)))) ; physics: SC2 EffectId 7 NukePersistent
           acc
           (let ([ex (hash-ref ef 'x #f)] [ey (hash-ref ef 'y #f)] [plist (hash-ref ef 'positions '())])
             (cond
               [(and (real? ex) (real? ey)) (cons (cons (to-fl ex 0.0) (to-fl ey 0.0)) acc)]
               [(list? plist)
                (for/fold ([a2 acc]) ([pp (in-list plist)])
                  (cond
                    [(and (pair? pp) (real? (car pp)) (real? (cdr pp)))
                     (cons (cons (to-fl (car pp) 0.0) (to-fl (cdr pp) 0.0)) a2)]
                    [(and (hash? pp) (real? (hash-ref pp 'x #f)) (real? (hash-ref pp 'y #f)))
                     (cons (cons (to-fl (hash-ref pp 'x) 0.0) (to-fl (hash-ref pp 'y) 0.0)) a2)]
                    [else a2]))]
               [else acc])))])))

(define (nuke-channel-ghost-entry? ee nuke-pts)
  (and (fp-entry? ee)
       (let-values ([(csym rsym) (entry-canonical-and-raw-sym ee)])
         (and (or (eq? csym 'ghost) (eq? rsym 'ghost))
              (let ([uh (fp-entry-unit ee)]
                    [ex (fp-entry-x ee)]
                    [ey (fp-entry-y ee)])
                (or (not (not (memv 1622 (unit-order-ability-ids-micro uh)))) ; physics: SC2 1622 TACNUKESTRIKE_NUKECALLDOWN
                    (for/or ([np (in-list nuke-pts)])
                      (fl<= (dist2d ex ey (car np) (cdr np)) 12.5)))))))) ; physics: <=12.5t Ghost Nuke calldown cast envelope

;; W48-OPEN-4A: Ranged anti-air cohorts & high-value capital-ship focus-fire sets (#5186054)
(define RANGED-AA-COHORT-SYMS
  '(stalker void-ray tempest viking viking-fighter corruptor marine hydralisk thor thor-ap))
(define HIGH-VALUE-CAPITAL-SHIP-SYMS
  '(battlecruiser carrier mothership brood-lord broodlord tempest))
;; W56-P1-4 & W61-P1-3C: Tempest artillery high-value siege/capital/armored focus-fire targets
(define TEMPEST-HIGH-VALUE-FOCUS-SYMS
  '(siege-tank-sieged siege-tank liberator-ag liberator battlecruiser carrier tempest
    brood-lord broodlord colossus thor thor-ap immortal ultralisk
    lurker-burrowed lurker-mp-burrowed planetary-fortress bunker mothership))

;; Estimate a single shared shot from the pack center. Compare the normal
;; focus, the closest miner and the miner nearest the center of the line.
;; This bounds the number of aim directions even in a crowded base.
(define (hellion-line-focus miners focus x y mx my)
  (define prof (lookup-sim-unit-profile 'hellion))
  (define reach (fl+ (sim-unit-profile-gnd-range prof)
                     (fl+ (sim-unit-profile-radius prof)
                          (sim-unit-profile-radius (lookup-sim-unit-profile 'probe)))))
  (define width (sim-unit-profile-splash-radius prof))
  (define (distance w) (dist2d x y (fp-entry-x w) (fp-entry-y w)))
  (define (coverage w)
    (define d (distance w))
    (cond
      [(or (fl<= d 0.0) (fl> d reach)) 0]
      [else
       (define ux (fl/ (fl- (fp-entry-x w) x) d))
       (define uy (fl/ (fl- (fp-entry-y w) y) d))
       (for/sum ([m (in-list miners)])
         (define dx (fl- (fp-entry-x m) x))
         (define dy (fl- (fp-entry-y m) y))
         (define along (fl+ (fl* dx ux) (fl* dy uy)))
         (if (and (fl> along 0.0) (fl<= along reach)
                  (fl<= (flabs (fl- (fl* dx uy) (fl* dy ux))) width))
             1 0))]))
  (define middle (argmin (lambda (e) (dist2d mx my (fp-entry-x e) (fp-entry-y e))) miners))
  (argmax coverage (list focus (argmin distance miners) middle)))

(define (select-squad-focus-enemy ready-units contacts scx scy
                                  #:allow-creep-tumors? [allow-creep-tumors-arg 'auto]
                                  #:nuke-points [nuke-points '()]
                                  #:effects [effects '()]
                                  #:harass-worker-priority? [harass-worker-priority? #f])
  ;; Remembered defenses still constrain movement. Their snapshot tags
  ;; cannot receive a focused attack or displace a visible target.
  (define enemy-entries
    (if (andmap live-weapon-contact? contacts) contacts (filter live-weapon-contact? contacts)))
  (cond
    [(or (null? ready-units) (null? enemy-entries)) #f]
    [else
     (define eff-nuke-pts (extract-nuke-points-from-effects effects nuke-points))
     (define allow-creep-tumors?
       (if (boolean? allow-creep-tumors-arg)
           allow-creep-tumors-arg
           (zero-armed-enemies-in-weapon-window? ready-units enemy-entries scx scy)))
     ;; Value only weapons that can hit this group. A Colossus gives
     ;; both air and ground weapons a legal target.
     (define-values (any-ally-air-target? any-ally-ground-target?)
       (for/fold ([air? #f] [ground? #f])
                 ([au (in-list ready-units)] #:break (and air? ground?))
         (define flying? (uh-flying? au))
         (values (or air? flying? (eq? (uh-sym au) 'colossus))
                 (or ground? (not flying?)))))
     (define any-ally-stealth?
       (for/or ([au (in-list ready-units)])
         (raid-detector-sensitive? (uh-sym au) au)))
     (define any-armed-present?
       (for/or ([ee (in-list enemy-entries)])
         (and (not (entry-is-spawned-submunition? ee))
              (entry-is-armed-or-tactical-threat? ee))))
     (define any-harass-worker-target?
       (and harass-worker-priority?
            (for/or ([ee (in-list enemy-entries)])
              (and (> (fp-entry-tag ee) 0)
                   (memq (fp-entry-sym ee) '(scv probe drone drone-burrowed))))))
     ;; Equivalent targets can trade places in the spatial query. Keep the
     ;; current volley together on a tie. Only live first orders count.
     (define attacks #f)
     (define (votes ee)
       (if attacks (hash-ref attacks (fp-entry-tag ee) 0) 0))
     (define (prefer-active? ee best)
       (and attacks best (eq? (fp-entry-sym ee) (fp-entry-sym best))
            (> (votes ee) (votes best))))
     (define (mine? ee)
       (memq (fp-entry-sym ee) '(widow-mine widow-mine-burrowed)))
     (define (transport? ee)
       (hash-ref MICRO-WEAPONLESS-TRANSPORT-SYMS (fp-entry-sym ee) #f))
     (define mobile-artillery?
       (and any-ally-ground-target?
            (for/or ([ee (in-list enemy-entries)]) (eq? (fp-entry-sym ee) 'siege-tank))))
     (define check-approach?
       (or mobile-artillery?
           (for/or ([ee (in-list enemy-entries)]) (or (mine? ee) (transport? ee)))))
     (define ready-vecs
       (for/list ([au (in-list ready-units)])
         (when (and (hash? au)
                    (memv (hash-ref au 'order-ability-id 0) '(23 3674))) ; physics: SC2 attack and generic attack
           (define target (hash-ref au 'order-target-id 0))
           (when (exact-positive-integer? target)
             (unless attacks (set! attacks (make-hasheqv)))
             (hash-update! attacks target add1 0)))
         (define-values (ux uy) (uh-xy au scx scy))
         (define ap (lookup-sim-unit-profile (uh-sym au)))
         ;; Speed uses the original unit profile. Weapon range follows
         ;; the current mode, which can differ for a landed Viking.
         (define mode (uh-mode-sym au))
         (vector au ux uy (flmax 1.5 (sim-unit-profile-speed ap)) ; physics: closing speed floor
                 mode (lookup-sim-unit-profile mode)
                 (and check-approach? (unit-collision-radius mode)) (and check-approach? (uh-flying? au)))))
     ;; Each of the three target passes filters undetected enemies once.
     (define (focus-range rv ee ux uy)
       (attack-range-vs-visible (vector-ref rv 4) (vector-ref rv 5) ee ux uy))
     (define all-tempest-cohort?
       (for/and ([au (in-list ready-units)]) (eq? (uh-sym au) 'tempest)))
     (define has-ranged-mine-clearer?
       (for/or ([au (in-list ready-units)])
         (or (memq (uh-sym au) RANGED-MINE-CLEARER-SYMS)
             (eq? (uh-sym au) 'ravager)
             (fl> (unit-max-range au) 5.5)))) ; physics: >5.5t ranged ground clearers outrange 5.0t Widow Mine trigger
     ;; W48-OPEN-4A: Ranged AA cohort fast-path -- prioritize lowest-HP+shield injured capital ship within firing range
     ;; so Battlecruisers/Carriers/Tempests die to batched cohort focus-fire before Tactical Jump!
     (define ranged-aa-vecs
       (filter (lambda (rv) (memq (uh-sym (vector-ref rv 0)) RANGED-AA-COHORT-SYMS)) ready-vecs))
     (define any-nuke-or-nydus?
       (for/or ([ee (in-list enemy-entries)])
         (and (> (fp-entry-tag ee) 0)
              (or (nuke-channel-ghost-entry? ee eff-nuke-pts)
                  (memq (fp-entry-sym ee) '(nydus-worm nydus-canal))))))
     (define injured-cap-in-range
       (and (pair? ranged-aa-vecs)
            (not any-nuke-or-nydus?)
            (not any-harass-worker-target?)
            (for/fold ([best-cap #f] [best-ehp 1e9] [best-inrng 0] [best-dist 1e9] #:result best-cap)
                      ([ee (in-list enemy-entries)])
              (define-values (cs0 rs0) (entry-canonical-and-raw-sym ee))
              (define uh (fp-entry-unit ee))
              (define cloak-st (and (hash? uh) (hash-ref uh 'cloak 0)))
              (cond
                [(or (<= (fp-entry-tag ee) 0)
                     (eqv? cloak-st 1) ; physics: 1 = undetected cloaked unit
                     (not (or (memq cs0 HIGH-VALUE-CAPITAL-SHIP-SYMS)
                              (memq rs0 HIGH-VALUE-CAPITAL-SHIP-SYMS))))
                 (values best-cap best-ehp best-inrng best-dist)]
                [else
                 (define ex0 (fp-entry-x ee))
                 (define ey0 (fp-entry-y ee))
                 (define in-rng-cnt
                   (for/sum ([rv (in-list ranged-aa-vecs)])
                     (define ux (vector-ref rv 1))
                     (define uy (vector-ref rv 2))
                     (define eff-r (focus-range rv ee ux uy))
                     (if (and eff-r (fl<= (dist2d ux uy ex0 ey0) (fl+ eff-r 0.5))) 1 0))) ; physics: <= weapon_range + 0.5t firing envelope
                 (if (zero? in-rng-cnt)
                     (values best-cap best-ehp best-inrng best-dist)
                     (let* ([ep (lookup-sim-unit-profile cs0)]
                            [hull (sim-unit-profile-max-hp ep)]
                            [shield (sim-unit-profile-max-shield ep)]
                            [ehp0 (flmax 1.0 (fp-unit-total-hp uh hull shield))]
                            [mehp0 (flmax 10.0 (fp-unit-max-total-hp uh hull shield))]
                            [d-cen (dist2d scx scy ex0 ey0)])
                       (if (and (fl< ehp0 (fl- mehp0 0.5)) ; physics: genuinely injured capital ship (< max HP+shield)
                                (or (fl< ehp0 (fl- best-ehp 0.5))
                                    (and (fl<= (flabs (fl- ehp0 best-ehp)) 0.5)
                                         (or (> in-rng-cnt best-inrng)
                                             (and (= in-rng-cnt best-inrng)
                                                  (or (fl< d-cen best-dist)
                                                      (and (fl= d-cen best-dist)
                                                           (prefer-active? ee best-cap))))))))
                           (values ee ehp0 in-rng-cnt d-cen)
                           (values best-cap best-ehp best-inrng best-dist))))]))))
     (if injured-cap-in-range
         injured-cap-in-range
         (let ()
     (define-values (any-real-targetable? real-or-parent-in-window?)
       (for/fold ([any-rt? #f] [in-win? #f]) ([ee (in-list enemy-entries)] #:break in-win?)
         (cond
           [(or (<= (fp-entry-tag ee) 0)
                (entry-is-spawned-submunition? ee)
                (entry-is-creep-tumor? ee)
                (and (fp-entry-bldg? ee) (not (entry-is-tactical-priority-bldg? ee)))
                (eqv? (and (hash? (fp-entry-unit ee)) (hash-ref (fp-entry-unit ee) 'cloak 0)) 1)) ; physics: 1 = undetected cloak
            (values any-rt? in-win?)]
           [else
            (define-values (cs0 rs0) (entry-canonical-and-raw-sym ee))
            (define parent-or-real?
              (or (memq cs0 '(carrier brood-lord swarm-host swarm-host-mp swarm-host-burrowed raven))
                  (memq rs0 '(carrier brood-lord swarm-host swarm-host-mp swarm-host-burrowed raven))
                  (entry-is-armed-or-tactical-threat? ee)))
            (define ex0 (fp-entry-x ee))
            (define ey0 (fp-entry-y ee))
            (define-values (rt-here? win-here?)
              (for/fold ([r? #f] [w? #f]) ([rv (in-list ready-vecs)] #:break w?)
                (define ux (vector-ref rv 1))
                (define uy (vector-ref rv 2))
                (define eff-rng (focus-range rv ee ux uy))
                (if (not eff-rng)
                    (values r? w?)
                    (let ([win-r (if (memq cs0 '(carrier brood-lord swarm-host swarm-host-mp swarm-host-burrowed))
                                     (flmax (fl+ eff-rng 4.0) 15.0) ; physics: 15.0t Carrier/BroodLord leash dive horizon
                                     (fl+ eff-rng 4.0))]) ; physics: weapon_range + 4.0t real-unit priority window
                      (values #t (or w? (and parent-or-real? (fl<= (dist2d ux uy ex0 ey0) win-r))))))))
            (values (or any-rt? rt-here?) (or in-win? win-here?))])))
     ;; Save the best immediate volley during the normal closing-time pass.
     ;; A distant mine or transport can pull the firing line past its guards.
     (define guard #f)
     (define guard-shots 0)
     (define guard-score -1e9)
     (define approach-shots #f)
     (define screen #f)
     (define screen-time +inf.0)
     (define tank-time #f)
     (define chosen
     (for/fold ([best-entry #f] [best-score -1e9] #:result best-entry)
               ([ee (in-list enemy-entries)]
                #:when (and (> (fp-entry-tag ee) 0)
                            (cond
                              [(entry-is-spawned-submunition? ee) (not real-or-parent-in-window?)]
                              [(entry-is-creep-tumor? ee) allow-creep-tumors?]
                              [(fp-entry-bldg? ee) (entry-is-tactical-priority-bldg? ee)]
                              [else #t])))
       (define u-hash (fp-entry-unit ee))
       (define cloak-state (and (hash? u-hash) (hash-ref u-hash 'cloak 0)))
       (define burrowed-undetected-tumor?
         (and (entry-is-creep-tumor? ee)
              (not (eq? allow-creep-tumors-arg #t))
              (not (eqv? cloak-state 2))
              (hash? u-hash)
              (or (eq? (uh-sym u-hash) 'creep-tumor-burrowed)
                  (eq? (hash-ref u-hash 'burrowed #f) #t)
                  (eq? (hash-ref u-hash 'is-burrowed #f) #t))))
       (cond
         [(or (eqv? cloak-state 1) burrowed-undetected-tumor?)
          (values best-entry best-score)] ; skip undetected enemy / unrevealed burrowed tumor
         [else
          (define ex (fp-entry-x ee))
          (define ey (fp-entry-y ee))
          (define mine-target? (and check-approach? (mine? ee)))
          (define ship-target? (and check-approach? (transport? ee)))
          (define guard?
            (and check-approach? (not mine-target?) (not (fp-entry-air? ee))
                 (not (fp-entry-true-worker? ee)) (not (fp-entry-hallucination? ee))
                 (eqv? 1 (hash-ref u-hash 'display-type 1))))
          (define threatens-air? (and guard? any-ally-air-target? (unit-can-hit-air? u-hash)))
          (define threatens-ground? (and guard? (unit-can-hit-ground? u-hash)))
          (define radius (and check-approach? (unit-collision-radius (fp-entry-sym ee))))
          (define shots 0)
          (define-values (capable-cnt sum-close-sec)
            (for/fold ([cap 0] [csec 0.0]) ([rv (in-list ready-vecs)])
              (define ux (vector-ref rv 1))
              (define uy (vector-ref rv 2))
              (define eff-rng (focus-range rv ee ux uy))
              (if (not eff-rng)
                  (values cap csec)
                  (let* ([spd (vector-ref rv 3)]
                         [gap (flmax 0.0 (fl- (dist2d ux uy ex ey) eff-rng))]
                         [dt-close (fl/ gap spd)])
                    (when (and check-approach?
                               (or mine-target? ship-target?
                                   (if (vector-ref rv 7) threatens-air? threatens-ground?))
                               (fl<= gap (fl+ radius (vector-ref rv 6))))
                      (set! shots (add1 shots)))
                    (values (+ cap 1) (fl+ csec dt-close))))))
          (cond
            [(zero? capable-cnt)
             (values best-entry best-score)]
            [else
             (define-values (csym rsym) (entry-canonical-and-raw-sym ee))
             (define is-submun? (entry-is-spawned-submunition? ee))
             (define prof-sym
               (cond
                 [(memq rsym '(nydus-worm nydus-canal)) rsym]
                 [(memq csym '(nydus-canal nydus-worm)) 'nydus-worm]
                 [(eq? csym 'autoturret) 'auto-turret]
                 [else csym]))
             (define ep (lookup-sim-unit-profile prof-sym))
             (define hull (sim-unit-profile-max-hp ep))
             (define shield (sim-unit-profile-max-shield ep))
             (define ehp (flmax 1.0 (fp-unit-total-hp u-hash hull shield)))
             (define max-ehp (flmax 10.0 (fp-unit-max-total-hp u-hash hull shield)))
             (define ehp-frac (clamp-fl (fl/ ehp max-ehp) 0.01 1.0))
             (define val (sim-unit-profile-value ep))
             (define g-per (sim-unit-profile-gnd-period ep))
             (define a-per (sim-unit-profile-air-period ep))
             (define g-dps (if (fl> g-per 0.0)
                               (fl/ (fl* (exact->inexact (sim-unit-profile-gnd-hits ep))
                                         (fl+ (sim-unit-profile-gnd-base ep) (sim-unit-profile-gnd-bonus ep)))
                                    g-per)
                               0.0))
             (define a-dps (if (fl> a-per 0.0)
                               (fl/ (fl* (exact->inexact (sim-unit-profile-air-hits ep))
                                         (fl+ (sim-unit-profile-air-base ep) (sim-unit-profile-air-bonus ep)))
                                    a-per)
                               0.0))
             (define max-dps
               (cond
                 [(not any-ally-ground-target?) a-dps]
                 ;; Keep detection pressure on a cloaked ground raid.
                 [(or any-ally-air-target? (and any-ally-stealth? (raid-aa-tower? prof-sym)))
                  (flmax g-dps a-dps)]
                 [else g-dps]))
             (define has-cargo?
               (and ship-target? (not (micro-entry-unloaded-transport-or-detector? ee))))
             (define bldg-done? (or (not (fp-entry-bldg? ee)) (fl>= (uh-progress u-hash) 0.999))) ; physics: >=99.9% completed structure
             (define raw-tac-val
               (cond
                 [(memq prof-sym '(nydus-worm nydus-canal)) 480.0] ; governor-param: emerging Nydus Worm top focus-fire priority
                 [(eq? prof-sym 'shield-battery)
                  (define bat-en (if (and (hash? u-hash) (hash-has-key? u-hash 'energy))
                                     (to-fl (hash-ref u-hash 'energy 0.0) 0.0)
                                     50.0)) ; physics: 50.0 default Shield Battery starting energy
                  (define bat-buffs (let ([v (and (hash? u-hash) (hash-ref u-hash 'buffs '()))]) (if (list? v) v '())))
                  (define bat-oc? (or (memq 'battery-overcharge bat-buffs) (memv 297 bat-buffs))) ; physics: SC2 297 BatteryOvercharge
                  (define protoss-ally-near?
                    (for/or ([oe (in-list enemy-entries)])
                      (and (not (fp-entry-bldg? oe))
                           (not (entry-is-spawned-submunition? oe))
                           (fl<= (dist2d ex ey (fp-entry-x oe) (fp-entry-y oe)) 7.5)))) ; physics: 6.0t Battery beam + 1.5t margin
                  (cond [(not bldg-done?) 110.0] ; governor-param: building-in-progress Battery priority
                        [bat-oc? 350.0] ; governor-param: overcharged ShieldBattery top sustain snipe priority
                        [(and (fl>= bat-en 6.0) protoss-ally-near?) 280.0] ; governor-param: active healing ShieldBattery priority
                        [else 95.0])] ; governor-param: dry/isolated ShieldBattery cleanup priority
                 [(eq? prof-sym 'planetary-fortress) (if bldg-done? 260.0 130.0)] ; governor-param: Planetary Fortress splash priority
                 [(eq? prof-sym 'bunker) (if bldg-done? 230.0 115.0)] ; governor-param: armed Terran Bunker priority
                 [(memq prof-sym '(photon-cannon spine-crawler)) (if bldg-done? 195.0 95.0)] ; governor-param: armed static defense priority
                 [(eq? prof-sym 'spore-crawler)
                  (if (and bldg-done? (or any-ally-air-target? any-ally-stealth?)) 240.0 75.0)] ; governor-param: AA/detector Spore priority
                 [(memq prof-sym '(warp-prism warp-prism-phasing medivac overlord-transport))
                  (if has-cargo? 340.0 220.0)] ; governor-param: loaded/active transport & healer focus priority
                 [(memq prof-sym '(high-templar viper infestor ghost raven disruptor baneling widow-mine widow-mine-burrowed))
                  260.0] ; governor-param: high-impact spellcaster / splash burst priority
                 [(memq prof-sym '(battlecruiser tempest carrier brood-lord mothership))
                  340.0] ; governor-param: capital ship dive & pre-Tactical-Jump finish priority
                 [(entry-is-creep-tumor? ee) 90.0] ; governor-param: safe detected Creep Tumor cleanup priority
                 [else 0.0]))
             (define threat-or-spawn-val
               (flmax raw-tac-val (fl* max-dps 12.0))) ; physics: 12.0s combat horizon DPS-to-value equivalence
             ;; Core Wave 26 Law 2 finish-off priority (never grant 1/0.18 wounded finish urgency to disposable sub-munitions!)
             (define finish-score
               (fl/ (fl+ threat-or-spawn-val (fl* 0.40 val)) ; governor-param: 0.40 unit-value finish weight
                    (if is-submun? 1.0 (flmax 0.18 ehp-frac)))) ; physics: 1 / max(0.18, ehp_frac) hyperbolic finish-off urgency
             (define mean-close-sec
               (fl/ sum-close-sec (exact->inexact capable-cnt)))
             ;; A direct order on a mobile tank can walk the whole group
             ;; through a firing line before anyone gets a shot.
             (when (and mobile-artillery? threatens-ground? (not (fp-entry-bldg? ee))
                        (not (eq? prof-sym 'siege-tank))
                        (fl< mean-close-sec screen-time))
               (set! screen ee)
               (set! screen-time mean-close-sec))
             (define close-pen
               (fl* -50.0 mean-close-sec)) ; physics: smooth closing-time penalty (max(0, dist - eff_rng) / speed)
             ;; Only weapons that can target this enemy contribute to the volley.
             (define volley-est (fl* (exact->inexact capable-cnt) 14.0)) ; physics: nominal damage per shooter
             (define finish-bonus
               (if (and (not is-submun?) (fl<= ehp volley-est) (fl>= val 100.0)) ; governor-param: one-volley finish bonus on high-value target
                   35.0 ; governor-param: focus-fire lethal-volley priority bonus
                   0.0))
             ;; Penalize disposable sub-munitions & massive overkill on tiny low-value swarm units when real threats exist
             (define overkill-pen
               (cond
                 [(and is-submun? any-real-targetable?)
                  -550.0] ; governor-param: dive parent Carrier/BroodLord/SwarmHost or real combat hulls over sub-munitions
                 [(and any-armed-present?
                       (not (entry-is-armed-or-tactical-threat? ee))
                       (not (memq csym '(scv probe drone drone-burrowed))))
                  -500.0] ; governor-param: never shoot passive non-tactical hulls while armed enemies fire
                 [(and (fl> volley-est (fl* 3.0 ehp))
                       (fl< val 75.0)
                       (not (entry-is-creep-tumor? ee))
                       (not (and harass-worker-priority?
                                 (memq csym '(scv probe drone drone-burrowed))))) ; governor-param: overkill threshold on low-value swarm unit
                  -45.0] ; governor-param: anti-overkill score penalty
                 [else 0.0]))
             (define harass-worker-bonus
               (if (and harass-worker-priority?
                        (memq csym '(scv probe drone drone-burrowed)))
                   420.0 ; pro-data: +420.0 mineral-line worker focus priority when defenders <0.85x raider power
                   0.0))
             (define nuke-ghost-bonus
               (if (nuke-channel-ghost-entry? ee eff-nuke-pts)
                   5000.0 ; governor-param: +5000.0 Nuke-channelling Ghost cancel focus-fire priority
                   0.0))
             (define cap-injured-bonus
               (if (and (pair? ranged-aa-vecs)
                        (memq prof-sym HIGH-VALUE-CAPITAL-SHIP-SYMS)
                        (fl< ehp (fl- max-ehp 0.5))) ; physics: injured capital ship focus-finish before Tactical Jump
                   (fl* 260.0 (fl- 1.0 ehp-frac)) ; governor-param: smooth lowest-HP capital ship priority boost
                   0.0))
             (define tempest-hv-bonus
               (if (and all-tempest-cohort?
                        (or (memq prof-sym TEMPEST-HIGH-VALUE-FOCUS-SYMS)
                            (memq rsym TEMPEST-HIGH-VALUE-FOCUS-SYMS)))
                   (fl+ 420.0 (fl* 140.0 (fl- 1.0 ehp-frac))) ; governor-param: Tempest focus-fire bonus on siege/capital/armored targets
                   0.0))
             (define revealed-mine-bonus
               (if (and has-ranged-mine-clearer?
                        (or (eq? prof-sym 'widow-mine-burrowed)
                            (eq? rsym 'widow-mine-burrowed)))
                   900.0 ; governor-param: +900.0 top ranged focus-fire priority on revealed burrowed Widow Mine
                   0.0))
             (define sc (fl+ finish-score close-pen finish-bonus overkill-pen harass-worker-bonus nuke-ghost-bonus cap-injured-bonus tempest-hv-bonus revealed-mine-bonus))
             (when (and guard? (positive? shots)
                        (or (> shots guard-shots)
                            (and (= shots guard-shots)
                                 (or (fl> sc guard-score)
                                     (and (fl= sc guard-score) (prefer-active? ee guard))))))
               (set! guard ee)
               (set! guard-shots shots)
               (set! guard-score sc))
             (cond
               [(or (fl> sc best-score)
                    (and (fl= sc best-score) (prefer-active? ee best-entry)))
                (set! tank-time (and mobile-artillery? (eq? prof-sym 'siege-tank)
                                     (zero? shots) mean-close-sec))
                ;; Keep transport focus when any shooter can fire or we see cargo.
                (set! approach-shots
                      (and (or (and mine-target? (< shots (* FOCUS-FIRE-IN-RANGE-QUORUM capable-cnt)))
                               (and ship-target? (not has-cargo?) (zero? shots)))
                           shots))
                (values ee sc)]
               [else (values best-entry best-score)])])])))
     (cond
       [(and approach-shots (> guard-shots approach-shots)) guard]
       [(and tank-time (fl< screen-time tank-time)) screen]
       [else chosen])))]))

(define (ground-aa-covers-air-target? ally target)
  (define sym (fp-entry-sym ally))
  (and (memq sym '(marine thor thor-ap cyclone ghost hydralisk queen spore-crawler))
       (not (fp-entry-hallucination? ally))
       (>= (uh-progress (fp-entry-unit ally)) SC2-BUILD-COMPLETE-PROGRESS)
       (let ([stats (sc2-unit-combat-stats sym)])
         (<= (dist2d (fp-entry-x ally) (fp-entry-y ally) (fp-entry-x target) (fp-entry-y target))
             (+ (hash-ref stats 'air-range) (hash-ref stats 'radius)
                (hash-ref (sc2-unit-combat-stats (fp-entry-sym target)) 'radius))))))

;; Project the retreat ray past the firing line, even when focus fire
;; selected a damaged ship behind it. Check both camera and minimap orders.
(define (capital-air-retreat tx ty ux uy tempests cannons)
  (define (project entries start reach)
    (for/fold ([r start]) ([e (in-list entries)])
      (define dx (fl- (fp-entry-x e) tx))
      (define dy (fl- (fp-entry-y e) ty))
      (define across (fl- (fl* dx uy) (fl* dy ux)))
      (define along (fl+ (fl* dx ux) (fl* dy uy)))
      (define chord2 (fl- (fl* reach reach) (fl* across across)))
      (if (fl> chord2 0.0) (flmax r (fl+ along (flsqrt chord2))) r)))
  (define (point margin)
    (define air-r (project tempests 16.5 (fl+ 16.0 margin))) ; physics: Tempest AA plus both radii
    (define r (project cannons air-r (fl+ 9.0 margin))) ; physics: Cannon AA plus both radii
    (vector (clamp-playable (fl+ tx (fl* r ux)))
            (clamp-playable (fl+ ty (fl* r uy))) #f cannons))
  (define pt (point 0.5)) ; physics: half-tile buffer for direct movement
  (define mx (quantize-minimap (vector-ref pt 0)))
  (define my (quantize-minimap (vector-ref pt 1)))
  (define (exposed? entries reach)
    (for/or ([e (in-list entries)])
      (fl<= (dist2d mx my (fp-entry-x e) (fp-entry-y e)) reach)))
  (if (or (exposed? tempests 16.0) (exposed? cannons 9.0))
      ;; Recompute with a full grid cell of clearance on either axis.
      (point OFFSCREEN-MINIMAP-GRID-TILES)
      pt))

(define (viking-tempest-cannon-standoff-pt fp vx vy target-te [squad-state #f] #:unit-sym [unit-sym 'viking])
  (and (frame-perception? fp)
       (fp-entry? target-te)
       (memq (fp-entry-sym target-te) '(tempest battlecruiser carrier))
       (let* ([tx0 (fp-entry-x target-te)]
              [ty0 (fp-entry-y target-te)]
              [eg (frame-perception-enemy-all-grid fp)]
              [ag (frame-perception-ally-all-grid fp)]
              [is-corruptor? (eq? unit-sym 'corruptor)]
              [cannons-85t
               (if (eq? (fp-entry-sym target-te) 'tempest)
                   (filter (lambda (ce)
                             (and (eq? (fp-entry-sym ce) 'photon-cannon)
                                  (fl>= (uh-progress (fp-entry-unit ce)) 0.999))) ; physics: >=99.9% active Photon Cannon
                           (fp-grid-query-radius eg tx0 ty0 8.5)) ; physics: <=8.5t Cannon AA nest under Tempest
                   '())]
              [cannons-4? (>= (length cannons-85t) 4)]) ; pro-data: >=4 Photon Cannons under Tempest requires edge standoff
         (let-values ([(cap-cnt cap-sup tempests)
                       (let ([seen-cap (make-hasheqv)])
                         (for/fold ([cc 0] [cs 0.0] [tes '()])
                                   ([ee (in-list (append (fp-grid-query-radius eg tx0 ty0 20.0) ; physics: 20.0t enemy capital-air cluster
                                                         (fp-grid-query-radius eg vx vy 20.0)))]) ; physics: 20.0t local capital-air cluster
                           (define etag (fp-entry-tag ee))
                           (define es (fp-entry-sym ee))
                           (if (or (and (> etag 0) (hash-has-key? seen-cap etag))
                                   (not (memq es '(tempest battlecruiser carrier))))
                               (values cc cs tes)
                               (begin
                                 (when (> etag 0) (hash-set! seen-cap etag #t))
                                 (values (+ cc 1) (fl+ cs (flmax 4.0 (fp-entry-sup ee)))
                                         (if (eq? es 'tempest) (cons ee tes) tes))))))]) ; physics: >=4.0 capital-air supply quantum
           (define heavy-capital-air?
             (or (>= cap-cnt 3) ; pro-data: >=3 enemy Tempests/BCs/Carriers requires cohesive Viking/Corruptor mass
                 (fl>= cap-sup 16.0))) ; pro-data: >=16.0 enemy capital-air supply requires cohesive Viking/Corruptor mass
           (and (or cannons-4? heavy-capital-air?)
                (let-values ([(ally-vbc-val ally-vbc-cnt near-thor-cnt near-gnd-aa-sup near-zerg-aa-sup near-zerg-aa-val close-vikings)
                              (for/fold ([av 0.0] [ac 0] [tc 0] [gas 0.0] [zas 0.0] [zav 0.0] [vk 0])
                                        ([ae (in-list (fp-grid-query-radius ag vx vy 16.0))]) ; physics: 16.0t local air mass radius
                                (define asym (fp-entry-sym ae))
                                (define d-ae (dist2d vx vy (fp-entry-x ae) (fp-entry-y ae)))
                                (define in-12? (fl<= d-ae 12.0)) ; physics: <=12.0t nearby ground AA cover radius
                                (define covering? (and in-12? (ground-aa-covers-air-target? ae target-te)))
                                ;; A Thor can advance while the Vikings close. Requiring
                                ;; an immediate shot split the force in paired SC2 drills.
                                (define next-vk
                                  (if (and (memq asym '(viking viking-fighter)) (fp-entry-air? ae)
                                           (not (fp-entry-hallucination? ae))
                                           (fl<= d-ae 9.0)) ; physics: one Viking weapon range from the group
                                      (add1 vk) vk))
                                (define next-tc (if (and in-12? (not (fp-entry-hallucination? ae)) (memq asym '(thor thor-ap))) (+ tc 1) tc))
                                (define next-gas
                                  (if (and covering? (memq asym '(marine thor thor-ap cyclone ghost)))
                                      (fl+ gas (flmax 1.0 (fp-entry-sup ae)))
                                      gas))
                                (define is-zaa? (and covering? (memq asym '(hydralisk queen spore-crawler))))
                                (define next-zas (if is-zaa? (fl+ zas (flmax 1.0 (fp-entry-sup ae))) zas))
                                (define next-zav (if is-zaa? (fl+ zav (sim-unit-profile-value (lookup-sim-unit-profile asym))) zav))
                                (if (or (memq asym '(battlecruiser corruptor))
                                        (and (fp-entry-air? ae) (memq asym '(viking viking-fighter))))
                                    (values (fl+ av (sim-unit-profile-value (lookup-sim-unit-profile asym)))
                                            (+ ac 1)
                                            next-tc next-gas next-zas next-zav next-vk)
                                    (values av ac next-tc next-gas next-zas next-zav next-vk)))])
                  (let* ([seen-e (make-hasheqv)]
                         [enemy-air-aa-val
                          (capital-air-threat-value eg vx vy tx0 ty0 seen-e #:pocket? #f)]
                         [has-ground-aa-cover?
                          (or (>= near-thor-cnt 1) ; pro-data: >=1 nearby Thor (<=12t) anchors AA push
                              (fl>= near-gnd-aa-sup 10.0) ; pro-data: >=10.0 nearby Marine/Thor/Cyclone AA supply covers Vikings
                              (and is-corruptor?
                                   (fl>= near-zerg-aa-sup 16.0) ; pro-data: >=16.0 Hydra/Queen/Spore AA supply covers Corruptors
                                   (fl>= (fl+ ally-vbc-val near-zerg-aa-val)
                                         (fl* 0.85 (flmax 1.0 enemy-air-aa-val)))))] ; governor-param: >=0.85x combined Zerg AA parity unlocks commit
                         ;; Two volleys from seven Vikings deal 336 damage after
                         ;; armor (2 missiles x 12 each), enough for a 300 HP Tempest.
                         [clean-volley?
                          (and (not is-corruptor?) (>= close-vikings 7)
                               (= (length tempests) cap-cnt)
                               (fl<= enemy-air-aa-val
                                     (fl* (to-fl cap-cnt 0.0)
                                          (sim-unit-profile-value (lookup-sim-unit-profile 'tempest))))
                               (fl>= (fl* (to-fl close-vikings 0.0)
                                          (sim-unit-profile-value (lookup-sim-unit-profile 'viking)))
                                     (fl* 0.85 enemy-air-aa-val)))] ; governor-param: local AA parity
                         [critical-vbc-commit?
                          (if cannons-4?
                              (or (fl>= ally-vbc-val (fl* 1.15 (flmax 1.0 enemy-air-aa-val))) ; governor-param: >=1.15x Viking/BC/Corruptor value commits
                                  (and (eq? squad-state 'commit)
                                       (>= ally-vbc-cnt 14))) ; pro-data: >=14 committed air AA focus-fire Tempests over Cannons
                              (or (>= ally-vbc-cnt 12) ; pro-data: >=12 Vikings/Corruptors cohesive volley mass vs heavy capital air
                                  (fl>= ally-vbc-val (fl* 1.15 (flmax 1.0 enemy-air-aa-val))) ; governor-param: >=1.15x local capital-air parity
                                  clean-volley? has-ground-aa-cover?))])
                    (and (not critical-vbc-commit?)
                         (let* ([near-cannons
                                 (if cannons-4?
                                     (filter (lambda (ce)
                                               (and (eq? (fp-entry-sym ce) 'photon-cannon)
                                                    (fl>= (uh-progress (fp-entry-unit ce)) 0.999)))
                                             (fp-grid-query-radius eg tx0 ty0 19.0)) ; physics: 19.0t front Cannon scan horizon
                                     '())]
                                [dx (fl- vx tx0)] [dy (fl- vy ty0)]
                                [d (flsqrt (fl+ (fl* dx dx) (fl* dy dy)))]
                                [ux0 (if (fl= d 0.0) 1.0 (fl/ dx d))]
                                [uy0 (if (fl= d 0.0) 0.0 (fl/ dy d))])
                           (if (or is-corruptor? (and heavy-capital-air? (not cannons-4?)))
                               (capital-air-retreat tx0 ty0 ux0 uy0 tempests near-cannons)
                               (let loop ([r 8.9]) ; physics: 8.9t <= 9.0t max Viking AA edge standoff
                                 (define sx (clamp-playable (fl+ tx0 (fl* r ux0))))
                                 (define sy (clamp-playable (fl+ ty0 (fl* r uy0))))
                                 (define clear-of-cannons?
                                   (for/and ([ce (in-list near-cannons)])
                                     (fl>= (dist2d sx sy (fp-entry-x ce) (fp-entry-y ce)) 7.4))) ; physics: 7.4t > 7.0t Photon Cannon AA range
                                 (cond
                                   [(and clear-of-cannons? (fl<= r 9.05)) ; physics: <=9.05t safe max-range edge-snipe slot exists
                                    (vector sx sy #t near-cannons)]
                                   [(fl< r 9.0)
                                    (loop 9.0)] ; physics: test 9.0t max Viking AA edge before jumping outside Tempest range
                                   [else
                                    (capital-air-retreat tx0 ty0 ux0 uy0 tempests near-cannons)]))))))))))))

;; A ground withdrawal can include aircraft the entire raid cannot hurt.
;; Keep the intercept local, even when the ground force is badly outnumbered.
(define (unopposed-intercept fp units contacts cx cy)
  (define (fighter? u) (and (uh-flying? u) (unit-air-only? u)))
  (and (ormap fighter? units)
       (not (for/or ([e (in-list contacts)])
              (or (fp-entry-anti-air? e)
                  (and (fp-entry-combat? e) (not (fp-entry-air? e))))))
       (let ([target
              (for/fold ([best #f] [gap +inf.0] #:result best)
                        ([e (in-list contacts)]
                         #:when (and (fp-entry-air? e) (live-weapon-contact? e)
                                     (positive? (fp-entry-tag e))
                                     (not (aircraft-unrevealed? (fp-entry-unit e) (fp-entry-x e) (fp-entry-y e)
                                                                (lambda (_x _y) #f)))
                                     (unit-can-hit-ground? (fp-entry-unit e))
                                     (not (unit-can-hit-air? (fp-entry-unit e)))))
                (define d (dist2d cx cy (fp-entry-x e) (fp-entry-y e)))
                (if (< d gap) (values e d) (values best gap)))])
         (and target
              (let ([x (fp-entry-x target)] [y (fp-entry-y target)])
                ;; Cover both ends of the approach, including static support.
                (and (not (fp-enemy-aa-within? fp x y 16.0)) ; physics: Tempest reach plus hulls
                     (let ([wing
                            (for/list ([u (in-list units)] #:when (fighter? u)
                                       #:do [(define-values (ux uy) (uh-xy u cx cy))]
                                       #:when (and (fl<= (dist2d ux uy x y) 18.0) ; physics: home-defense engagement perimeter
                                                   (not (fp-enemy-aa-within? fp ux uy 16.0)))) ; physics: Tempest reach plus hulls
                              (uh-tag u))])
                       (and (pair? wing) (cons target wing)))))))))

;; Keep an active reveal beside the wing. Dedicated patrols have already
;; been separated from these defenders by the squad controller.
(define (covering-intercept? u target)
  (and (memq (uh-sym u) MOBILE-DETECTOR-COVER-SYMS)
       (memq (hash-ref (fp-entry-unit target) 'cloak 0) '(2 cloaked-detected))
       (let-values ([(x y) (uh-xy u -999.0 -999.0)])
         (fl<= (dist2d x y (fp-entry-x target) (fp-entry-y target)) SIM-DETECTOR-RADIUS))))

;; Use spare air-only weapons. Keep the ordinary combat plan when other
;; air targets or anti-air fire compete for the wing.
(define (detector-volley fp budget units contacts threats)
  (and (pair? (frame-perception-enemy-detectors fp))
       (ormap unit-air-only? units)
       (not (for/or ([e (in-list threats)])
              (or (fp-entry-air? e) (eq? (fp-entry-sym e) 'colossus)
                  (unit-can-hit-air? (fp-entry-unit e)))))
       (let ()
         (define ready
           (for/hasheqv ([u (in-list units)]
                         #:when (and (unit-air-only? u)
                                     (fl<= (uh-weapon-cooldown-frames u) READY-COOLDOWN-MAX-FRAMES)))
             (values (uh-tag u) #t)))
         (for/fold ([best #f] [count 0] #:result best)
                   ([e (in-list contacts)]
                    #:break (zero? (hash-count ready))
                    #:when (and (point-in-budget-viewport? budget (fp-entry-x e) (fp-entry-y e))
                                (exposing-detector? fp e)))
           (define tags '())
           ;; Viking range bounds the air-only weapons, plus both hulls.
           (define pad (sim-unit-profile-radius (lookup-sim-unit-profile (fp-entry-sym e))))
           (define viking (lookup-sim-unit-profile 'viking))
           (fp-grid-for-each-within
            (frame-perception-ally-all-grid fp) (fp-entry-x e) (fp-entry-y e)
            (+ (current-air-range viking) (sim-unit-profile-radius viking) pad)
            (lambda (ally d2)
              (when (hash-ref ready (fp-entry-tag ally) #f)
                (define p (lookup-sim-unit-profile (uh-mode-sym (fp-entry-unit ally))))
                (when (<= d2 (sqr (+ (current-air-range p) (sim-unit-profile-radius p) pad)))
                  (set! tags (cons (fp-entry-tag ally) tags)))))
            #:include-bldgs? #f)
           (if (> (length tags) count)
               (values (cons (fp-entry-tag e) tags) (length tags))
               (values best count))))))

;; Phoenixes can shoot while moving. Keep the wing together when a shorter
;; range flier can close to firing distance before the next micro beat.
(define (phoenix-moving-shot wing enemies)
  (and (pair? wing)
       (andmap (lambda (u) (eq? (uh-sym u) 'phoenix)) wing)
       (let ()
         (define own (lookup-sim-unit-profile 'phoenix))
         (define-values (cx cy)
           (for/fold ([sx 0.0] [sy 0.0]
                      #:result (values (/ sx (length wing)) (/ sy (length wing))))
                     ([u (in-list wing)])
             (define-values (x y) (uh-xy u 0.0 0.0))
             (values (+ sx x) (+ sy y))))
         (define (clearance p)
           (+ (sim-unit-profile-radius own) (sim-unit-profile-radius p)))
         (define beat (/ ONSCREEN-MICRO-BEAT-FRAMES SC2-FASTER-FPS))
         (define-values (closest gap)
           (for/fold ([best #f] [gap +inf.0])
                     ([e (in-list enemies)] #:when (fp-entry-air? e))
             (define foe (lookup-sim-unit-profile (fp-entry-sym e)))
             (define range (current-air-range foe))
             (define d (dist2d cx cy (fp-entry-x e) (fp-entry-y e)))
             (define edge (- d (clearance foe)))
             (if (and (< 0.0 range (current-air-range own))
                      (> (sim-unit-profile-speed own) (sim-unit-profile-speed foe))
                      (<= edge (+ range (* beat (sim-unit-profile-speed foe))))
                      (< edge (current-air-range own))
                      (< d gap))
                 (values e d)
                 (values best gap))))
         (and closest (positive? gap)
              (let* ([p (lookup-sim-unit-profile (fp-entry-sym closest))]
                     [reach (+ (current-air-range own) (clearance p))]
                     [step (min (- reach gap) (* beat (sim-unit-profile-speed own)))]
                     [dx (* step (/ (- cx (fp-entry-x closest)) gap))]
                     [dy (* step (/ (- cy (fp-entry-y closest)) gap))])
                ;; Do not close on another weapon that covers the step.
                (and (for/and ([e (in-list enemies)] #:when (live-weapon-contact? e))
                       (define foe (lookup-sim-unit-profile (fp-entry-sym e)))
                       (define x (- (fp-entry-x e) cx))
                       (define y (- (fp-entry-y e) cy))
                       (or (<= (+ (* x dx) (* y dy)) 0.0)
                           (zero? (current-air-range foe))
                           (> (dist2d cx cy (fp-entry-x e) (fp-entry-y e))
                              (+ (current-air-range foe) (clearance foe) step))))
                     (cons (clamp-playable (+ cx dx)) (clamp-playable (+ cy dy)))))))))

;; W57-P0-1: Clean 9.0t vs <=6.0t air-kiting step-back point for cooling Viking Fighters
;; against shorter-range enemy air (Battlecruiser 6t, VoidRay 6t, Mutalisk 3t, Corruptor 6t, Phoenix 5t, Banshee 6t).
;; Returns (cons kx ky) at 8.5..8.9t standoff from nearest shorter-range air threat within 9.5t, or #f.
(define (viking-air-kite-step-pt vx vy air-enemies)
  (define near-short-air
    (for/fold ([best #f] [bd 999.0] #:result best) ([ee (in-list air-enemies)])
      (if (memq (fp-entry-sym ee) VIKING-AIR-KITE-SHORTER-ENEMY-SYMS)
          (let ([d0 (dist2d vx vy (fp-entry-x ee) (fp-entry-y ee))])
            (if (and (fl<= d0 9.5) (fl< d0 bd)) ; physics: <=9.5t shorter-range enemy air kite horizon for 9.0t Viking
                (values ee d0)
                (values best bd)))
          (values best bd))))
  (and near-short-air
       (let* ([ex0 (fp-entry-x near-short-air)]
              [ey0 (fp-entry-y near-short-air)]
              [dx (fl- vx ex0)]
              [dy (fl- vy ey0)]
              [d (flmax 0.5 (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))]
              [ux (fl/ dx d)]
              [uy (fl/ dy d)]
              [r-kite (flmax VIKING-AIR-KITE-STANDOFF-TILES
                             (fl+ d SHARED-KITE-STEP-TILES))]) ; physics: >=8.5t standoff & >=2.2t smooth step-back while chasing enemy air closes
         (cons (clamp-playable (fl+ ex0 (fl* r-kite ux)))
               (clamp-playable (fl+ ey0 (fl* r-kite uy)))))))

(define (capital-air-threat-value eg vx vy tx ty seen #:pocket? pocket?)
  (define-values (value balance)
    (for/fold ([v 0.0] [n 0])
              ([ee (in-list (append (fp-grid-query-radius eg tx ty 14.0) ; physics: local AA around target
                                    (fp-grid-query-radius eg vx vy 14.0)))]) ; physics: local AA around attackers
      (define tag (fp-entry-tag ee))
      (define sym (fp-entry-sym ee))
      (cond
        [(or (and (> tag 0) (hash-has-key? seen tag))
             (fp-entry-hallucination? ee)
             (hash-ref MICRO-ENDGAME-NOISE-SYMS sym #f))
         (values v n)]
        [else
         (when (> tag 0) (hash-set! seen tag #t))
         (define profile (lookup-sim-unit-profile sym))
         (define hits (sim-unit-profile-air-hits profile))
         (cond
           [(or (eq? sym 'interceptor)
                (and pocket? (memq sym VIKING-PRIORITY-CAPITAL-AIR-SYMS))
                (and (fp-entry-air? ee) (entry-is-armed-or-tactical-threat? ee))
                (and (> hits 0)
                     (or (not pocket?) (not (fp-entry-bldg? ee))
                         (fl>= (uh-progress (fp-entry-unit ee)) 0.999)))) ; physics: operational defenses
            (add-force-member v n profile)]
           [else (values v n)])])))
  (fl+ value (excess-interceptor-value balance)))

;; W60-P1-4B (#5188742): Viking TvP Air Discipline outside 7.5t Photon Cannon + Phoenix kill pockets.
;; Returns #t when local allied Viking/BC/Thor AA value has >=1.0x parity to dive for priority capital air.
(define (viking-cannon-pocket-capital-parity? fp vx vy ncx ncy enemy-entries)
  (define eg (frame-perception-enemy-all-grid fp))
  (define ag (frame-perception-ally-all-grid fp))
  (define has-cap?
    (for/or ([ee (in-list (append (fp-grid-query-radius eg vx vy 14.0) enemy-entries))]) ; physics: 14.0t priority capital-air scan
      (and (memq (fp-entry-sym ee) VIKING-PRIORITY-CAPITAL-AIR-SYMS)
           (fl<= (dist2d vx vy (fp-entry-x ee) (fp-entry-y ee)) 14.0)))) ; physics: <=14.0t reachable capital-air target
  (and has-cap?
       (let* ([ally-aa-val
               (for/fold ([av 0.0]) ([ae (in-list (fp-grid-query-radius ag vx vy 16.0))]) ; physics: 16.0t local allied AA parity scan
                 (define asym (fp-entry-sym ae))
                 (if (or (memq asym '(battlecruiser))
                         (and (fp-entry-air? ae) (memq asym '(viking viking-fighter)))
                         (and (memq asym '(thor thor-ap))
                              (fl<= (dist2d vx vy (fp-entry-x ae) (fp-entry-y ae)) 12.0))) ; physics: <=12.0t Thor AA umbrella
                     (fl+ av (sim-unit-profile-value (lookup-sim-unit-profile asym)))
                     av))]
              [seen-e (make-hasheqv)]
              [enemy-aa-val
               (capital-air-threat-value eg vx vy ncx ncy seen-e #:pocket? #t)])
         (fl>= ally-aa-val (fl* VIKING-CAPITAL-ENGAGE-PARITY (flmax 1.0 enemy-aa-val))))))

(define (viking-cannon-phoenix-standoff-pt fp vx vy enemy-entries [u-cd 0.0]
                                           [home-x SC2-DEFAULT-HOME-BASE-X] [home-y SC2-DEFAULT-HOME-BASE-Y])
  (and (frame-perception? fp)
       (let* ([eg (frame-perception-enemy-all-grid fp)]
              [seen-c (make-hasheqv)]
              [near-cannons '()]
              [near-phx? #f])
         (for ([ee (in-list (append (fp-grid-query-radius eg vx vy VIKING-CANNON-POCKET-SCAN-TILES)
                                    enemy-entries))])
           (define es (fp-entry-sym ee))
           (define d0 (dist2d vx vy (fp-entry-x ee) (fp-entry-y ee)))
           (when (fl<= d0 VIKING-CANNON-POCKET-SCAN-TILES)
             (cond
               [(and (eq? es 'photon-cannon) (fl>= (uh-progress (fp-entry-unit ee)) 0.999))
                (define etag (fp-entry-tag ee))
                (unless (and (> etag 0) (hash-has-key? seen-c etag))
                  (when (> etag 0) (hash-set! seen-c etag #t))
                  (set! near-cannons (cons ee near-cannons)))]
               [(eq? es 'phoenix)
                (set! near-phx? #t)])))
         (and (pair? near-cannons)
              (let-values ([(csx csy ncan min-cd)
                            (for/fold ([sx 0.0] [sy 0.0] [bc (car near-cannons)] [bd 999.0])
                                      ([ce (in-list near-cannons)])
                              (define d0 (dist2d vx vy (fp-entry-x ce) (fp-entry-y ce)))
                              (values (fl+ sx (fp-entry-x ce)) (fl+ sy (fp-entry-y ce))
                                      (if (fl< d0 bd) ce bc) (if (fl< d0 bd) d0 bd)))])
                (define cn (exact->inexact (length near-cannons)))
                (define ccx (fl/ csx cn))
                (define ccy (fl/ csy cn))
                (define ncx (fp-entry-x ncan))
                (define ncy (fp-entry-y ncan))
                (define inside-cannon-band? (fl<= min-cd (fl+ VIKING-CANNON-DANGER-TILES 0.7))) ; physics: <=8.2t (7.5t Cannon danger + 0.7t drift buffer)
                (define pocket-threat? (or inside-cannon-band? near-phx? (>= (length near-cannons) 2))) ; pro-data: >=2 Cannons or Cannon+Phoenix kill pocket
                (define safe-edge-air-shot?
                  (and (not inside-cannon-band?)
                       (fl<= u-cd READY-COOLDOWN-MAX-FRAMES)
                       (for/or ([ee (in-list enemy-entries)])
                         (and (fp-entry-air? ee) (not (fp-entry-bldg? ee))
                              (fl<= (dist2d vx vy (fp-entry-x ee) (fp-entry-y ee)) 9.0))))) ; physics: <=9.0t Viking AA range from outside 7.5t Cannons
                (and pocket-threat?
                     (not safe-edge-air-shot?)
                     (not (viking-cannon-pocket-capital-parity? fp vx vy ncx ncy enemy-entries))
                     (let* ([dx0 (fl- vx ccx)] [dy0 (fl- vy ccy)]
                            [d0 (flsqrt (fl+ (fl* dx0 dx0) (fl* dy0 dy0)))]
                            [adx (if (fl>= d0 0.5) dx0 (fl- home-x ccx))]
                            [ady (if (fl>= d0 0.5) dy0 (fl- home-y ccy))]
                            [ad (flmax 1.0 (flsqrt (fl+ (fl* adx adx) (fl* ady ady))))]
                            [ux (fl/ adx ad)] [uy (fl/ ady ad)])
                       (let loop ([r VIKING-CANNON-STANDOFF-TILES])
                         (define sx (clamp-playable (fl+ ncx (fl* r ux))))
                         (define sy (clamp-playable (fl+ ncy (fl* r uy))))
                         (if (or (fl>= r 13.0) ; physics: 13.0t max standoff clamp outside dense Cannon cluster
                                 (for/and ([ce (in-list near-cannons)])
                                   (fl>= (dist2d sx sy (fp-entry-x ce) (fp-entry-y ce)) 8.5))) ; physics: >=8.5t clearance outside 7.5t Photon Cannon AA
                             (vector sx sy #f near-cannons)
                             (loop (fl+ r 0.5))))))))))) ; physics: 0.5t standoff clearance step

;; W58-P0-2B: Tempest 14t cooldown kite step-back point (steps cooling Tempests back toward 13.5..14.0t
;; from enemy Stalkers/Tempests/AA so they never drift into 6t Stalker range during 74f reload).
(define (tempest-kite-step-pt tx ty enemy-entries)
  (define near-aa
    (for/fold ([best #f] [bd 999.0] #:result best) ([ee (in-list enemy-entries)])
      (define es (fp-entry-sym ee))
      (define ep (lookup-sim-unit-profile es))
      (if (and (not (fp-entry-bldg? ee))
               (or (eq? es 'tempest)
                   (fl> (sim-unit-profile-air-range ep) 0.0)))
          (let ([d0 (dist2d tx ty (fp-entry-x ee) (fp-entry-y ee))])
            (if (and (fl<= d0 14.5) (fl< d0 bd)) ; physics: <=14.5t Tempest AA threat kite horizon
                (values ee d0)
                (values best bd)))
          (values best bd))))
  (and near-aa
       (let* ([ex0 (fp-entry-x near-aa)]
              [ey0 (fp-entry-y near-aa)]
              [dx (fl- tx ex0)]
              [dy (fl- ty ey0)]
              [d (flmax 0.5 (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))]
              [ux (fl/ dx d)]
              [uy (fl/ dy d)]
              [r-kite (flmin TEMPEST-AIR-KITE-STANDOFF-MAX-TILES
                             (flmax TEMPEST-AIR-KITE-STANDOFF-MIN-TILES
                                    (fl+ d SHARED-KITE-STEP-TILES)))]) ; physics: 13.5..14.0t Tempest cooldown standoff
         (and (fl< d (fl- TEMPEST-AIR-KITE-STANDOFF-MAX-TILES 0.05)) ; physics: only step back when inside 13.95t
              (cons (clamp-playable (fl+ ex0 (fl* r-kite ux)))
                    (clamp-playable (fl+ ey0 (fl* r-kite uy))))))))

;; W58-P0-2B: Outnumbered Tempest rear muster standoff (<0.85x parity vs >=3 enemy capital air or heavy Stalkers/AA)
;; Holds at >=15.5t away from threat, biased toward nearby friendly Stalker / Shield Battery cover when available.
(define (tempest-outnumbered-standoff-pt fp tx ty enemy-entries [squad-state #f])
  (and (frame-perception? fp)
       (pair? enemy-entries)
       (let* ([eg (frame-perception-enemy-all-grid fp)]
              [ag (frame-perception-ally-all-grid fp)])
         (define-values (cap-cnt cap-sup stalk-cnt gnd-aa-sup enemy-aa-val near-e _near-d)
           (for/fold ([cc 0] [cs 0.0] [sc 0] [gas 0.0] [ev 0.0] [ne #f] [nd 999.0])
                     ([ee (in-list (fp-grid-query-radius eg tx ty 22.0))]) ; physics: 22.0t capital-air & Stalker threat scan
             (define es (fp-entry-sym ee))
             (define ep (lookup-sim-unit-profile es))
             (define air-threat? (or (and (fp-entry-air? ee) (entry-is-armed-or-tactical-threat? ee))
                                     (> (sim-unit-profile-air-hits ep) 0)))
             (if (or (hash-ref MICRO-ENDGAME-NOISE-SYMS es #f) (not air-threat?))
                 (values cc cs sc gas ev ne nd)
                 (let ([d0 (dist2d tx ty (fp-entry-x ee) (fp-entry-y ee))]
                       [cap? (memq es '(tempest battlecruiser carrier))]
                       [stk? (eq? es 'stalker)])
                   (values (if cap? (+ cc 1) cc)
                           (if cap? (fl+ cs (flmax 4.0 (fp-entry-sup ee))) cs)
                           (if stk? (+ sc 1) sc)
                           (if (and (not (fp-entry-air? ee)) (not (fp-entry-bldg? ee)))
                               (fl+ gas (flmax 1.0 (fp-entry-sup ee)))
                               gas)
                           (fl+ ev (sim-unit-profile-value ep))
                           (if (fl< d0 nd) ee ne)
                           (if (fl< d0 nd) d0 nd))))))
         (define heavy-aa-threat?
           (or (>= cap-cnt 3) ; pro-data: >=3 enemy capital air ships requires parity before Tempest commit
               (fl>= cap-sup 16.0) ; pro-data: >=16.0 enemy capital-air supply
               (>= stalk-cnt 6) ; pro-data: >=6 enemy Blink Stalkers hunt outnumbered Tempests
               (fl>= gnd-aa-sup 12.0))) ; pro-data: >=12.0 enemy ground AA supply
         (and heavy-aa-threat?
              near-e
              (let-values ([(ally-val cover-x cover-y cover-cnt)
                            (for/fold ([av 0.0] [cx 0.0] [cy 0.0] [cn 0])
                                      ([ae (in-list (fp-grid-query-radius ag tx ty 22.0))]) ; physics: 22.0t ally cover & parity scan
                              (define as (fp-entry-sym ae))
                              (define d-ae (dist2d tx ty (fp-entry-x ae) (fp-entry-y ae)))
                              (define is-bat? (and (eq? as 'shield-battery)
                                                   (fl>= (uh-progress (fp-entry-unit ae)) 0.999))) ; physics: completed Shield Battery
                              (define next-av
                                (cond
                                  [(and is-bat? (fl<= d-ae 12.0)) (fl+ av 200.0)] ; governor-param: completed Shield Battery cover value
                                  [(and (fl<= d-ae 16.0) (fp-entry-combat? ae) (not (fp-entry-bldg? ae)))
                                   (fl+ av (sim-unit-profile-value (lookup-sim-unit-profile as)))]
                                  [else av]))
                              (define d-ce (dist2d (fp-entry-x ae) (fp-entry-y ae) (fp-entry-x near-e) (fp-entry-y near-e)))
                              (if (and (or is-bat? (eq? as 'stalker))
                                       (fl>= d-ce 15.5)) ; physics: >=15.5t safe Stalker/Battery cover behind Tempest range
                                  (values next-av (fl+ cx (fp-entry-x ae)) (fl+ cy (fp-entry-y ae)) (+ cn 1))
                                  (values next-av cx cy cn)))])
                (and (fl< ally-val (fl* 0.85 (flmax 1.0 enemy-aa-val))) ; governor-param: <0.85x parity holds Tempests at rear muster
                     (let* ([ex0 (fp-entry-x near-e)]
                            [ey0 (fp-entry-y near-e)]
                            [dx (fl- tx ex0)] [dy (fl- ty ey0)]
                            [d (flmax 1.0 (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))]
                            [bx (clamp-playable (fl+ ex0 (fl* TEMPEST-OUTNUMBERED-STANDOFF-TILES (fl/ dx d))))]
                            [by (clamp-playable (fl+ ey0 (fl* TEMPEST-OUTNUMBERED-STANDOFF-TILES (fl/ dy d))))])
                       (if (> cover-cnt 0)
                           (let* ([cn (exact->inexact cover-cnt)]
                                  [mx (fl* 0.5 (fl+ bx (fl/ cover-x cn)))]
                                  [my (fl* 0.5 (fl+ by (fl/ cover-y cn)))]
                                  [dm (dist2d mx my ex0 ey0)])
                             (if (fl>= dm 15.5) ; physics: preserve >=15.5t clearance from enemy threat
                                 (cons (clamp-playable mx) (clamp-playable my))
                                 (cons bx by)))
                           (cons bx by)))))))))

;; Brood Lord AA-Umbilical Leash & 9.5..10.0t Kite Standoff:
;; Tethers Brood Lords within <=4.5t of allied AA escort centroid (Corruptor/Hydralisk/Queen/SporeCrawler)
;; at 9.5..10.0t (9.75t) siege standoff whenever enemy AA exists in vision or OWM.
(define (brood-lord-enemy-aa-present? fp enemy-entries owm-unit-counts)
  (or (and (hash? owm-unit-counts)
           (for/or ([s (in-list BROOD-LORD-ENEMY-AA-SYMS)])
             (> (to-fl (hash-ref owm-unit-counts s 0) 0.0) 0.0)))
      (for/or ([ee (in-list (if (list? enemy-entries) enemy-entries '()))])
        (define es (fp-entry-sym ee))
        (define ep (lookup-sim-unit-profile es))
        (and (not (hash-ref MICRO-ENDGAME-NOISE-SYMS es #f))
             (or (not (fp-entry-bldg? ee)) (fl>= (uh-progress (fp-entry-unit ee)) 0.999)) ; physics: completed static AA
             (or (memq es BROOD-LORD-ENEMY-AA-SYMS)
                 (> (sim-unit-profile-air-hits ep) 0))))
      (and (frame-perception? fp)
           (let* ([eg (frame-perception-enemy-all-grid fp)]
                  [ev (spatial-grid-entries eg)])
             (for/or ([i (in-range (spatial-grid-count eg))])
               (define ee (vector-ref ev i))
               (define es (fp-entry-sym ee))
               (define ep (lookup-sim-unit-profile es))
               (and (not (hash-ref MICRO-ENDGAME-NOISE-SYMS es #f))
                    (or (not (fp-entry-bldg? ee)) (fl>= (uh-progress (fp-entry-unit ee)) 0.999))
                    (or (memq es BROOD-LORD-ENEMY-AA-SYMS)
                        (> (sim-unit-profile-air-hits ep) 0))))))))

(define (brood-lord-allied-aa-escort-centroid fp bl-x bl-y [ally-units '()])
  (define seen (make-hasheqv))
  (define near-pts '())
  (define all-pts '())
  (define (record-aa! tag sym ux uy bldg? uh)
    (when (and (memq sym BROOD-LORD-AA-ESCORT-SYMS)
               (or (not bldg?) (fl>= (uh-progress uh) 0.999)) ; physics: completed Spore Crawler
               (not (and (> tag 0) (hash-has-key? seen tag))))
      (when (> tag 0) (hash-set! seen tag #t))
      (define pt (cons ux uy))
      (set! all-pts (cons pt all-pts))
      (when (fl<= (dist2d bl-x bl-y ux uy) 28.0) ; physics: 28.0t local allied AA escort scan
        (set! near-pts (cons pt near-pts)))))
  (for ([au (in-list (if (list? ally-units) ally-units '()))] #:when (hash? au))
    (define-values (ux uy) (uh-xy au bl-x bl-y))
    (record-aa! (uh-tag au) (uh-sym au) ux uy (eq? (uh-sym au) 'spore-crawler) au))
  (when (frame-perception? fp)
    (define ag (frame-perception-ally-all-grid fp))
    (define av (spatial-grid-entries ag))
    (for ([i (in-range (spatial-grid-count ag))])
      (define ae (vector-ref av i))
      (record-aa! (fp-entry-tag ae) (fp-entry-sym ae) (fp-entry-x ae) (fp-entry-y ae)
                  (fp-entry-bldg? ae) (fp-entry-unit ae))))
  (define chosen (if (pair? near-pts) near-pts all-pts))
  (and (pair? chosen)
       (let ([n (exact->inexact (length chosen))])
         (define-values (sx sy)
           (for/fold ([ax 0.0] [ay 0.0]) ([p (in-list chosen)])
             (values (fl+ ax (car p)) (fl+ ay (cdr p)))))
         (cons (fl/ sx n) (fl/ sy n)))))

;; Returns (vector tx ty escort-cx escort-cy needs-move?) or #f when no enemy AA exists.
(define (brood-lord-aa-umbilical-target-pt fp bl-x bl-y raw-tx raw-ty enemy-entries
                                           #:ally-units [ally-units '()]
                                           #:owm-unit-counts [owm-unit-counts #f]
                                           #:cooldown-frames [cd-frames 0.0])
  (and (brood-lord-enemy-aa-present? fp enemy-entries owm-unit-counts)
       (let* ([aa-pt (brood-lord-allied-aa-escort-centroid fp bl-x bl-y ally-units)]
              [cand-es
               (append (if (list? enemy-entries) enemy-entries '())
                       (if (frame-perception? fp)
                           (fp-grid-query-radius (frame-perception-enemy-all-grid fp) bl-x bl-y 18.0) ; physics: 18.0t Brood Lord target scan
                           '()))]
              [near-e
               (for/fold ([best #f] [bd 18.0] #:result best) ([ee (in-list cand-es)])
                 (define es (fp-entry-sym ee))
                 (if (or (hash-ref MICRO-ENDGAME-NOISE-SYMS es #f)
                         (entry-is-spawned-submunition? ee))
                     (values best bd)
                     (let ([d0 (dist2d bl-x bl-y (fp-entry-x ee) (fp-entry-y ee))])
                       (if (fl< d0 bd) (values ee d0) (values best bd)))))])
         (define-values (px0 py0 d-ne)
           (if near-e
               (let* ([ex0 (fp-entry-x near-e)]
                      [ey0 (fp-entry-y near-e)]
                      [rx (if aa-pt (car aa-pt) bl-x)]
                      [ry (if aa-pt (cdr aa-pt) bl-y)]
                      [dx0 (fl- rx ex0)]
                      [dy0 (fl- ry ey0)]
                      [d0 (flsqrt (fl+ (fl* dx0 dx0) (fl* dy0 dy0)))]
                      [dx (if (fl>= d0 0.75) dx0 (fl- bl-x ex0))]
                      [dy (if (fl>= d0 0.75) dy0 (fl- bl-y ey0))]
                      [dd (flmax 0.5 (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))])
                 (values (fl+ ex0 (fl* BROOD-LORD-STANDOFF-TARGET-TILES (fl/ dx dd)))
                         (fl+ ey0 (fl* BROOD-LORD-STANDOFF-TARGET-TILES (fl/ dy dd)))
                         (dist2d bl-x bl-y ex0 ey0)))
               (values raw-tx raw-ty 999.0)))
         (cond
           [aa-pt
            (define acx (car aa-pt))
            (define acy (cdr aa-pt))
            (define d-target-aa (dist2d px0 py0 acx acy))
            (define-values (tx ty)
              (if (fl> d-target-aa BROOD-LORD-AA-UMBILICAL-MAX-TILES)
                  (let ([ vx (fl- px0 acx)]
                        [ vy (fl- py0 acy)])
                    (values (clamp-playable (fl+ acx (fl* BROOD-LORD-AA-UMBILICAL-CLAMP-TILES (fl/ vx d-target-aa))))
                            (clamp-playable (fl+ acy (fl* BROOD-LORD-AA-UMBILICAL-CLAMP-TILES (fl/ vy d-target-aa))))))
                  (values (clamp-playable px0) (clamp-playable py0))))
            (define cur-d-aa (dist2d bl-x bl-y acx acy))
            (define needs-move?
              (or (fl> cur-d-aa BROOD-LORD-AA-UMBILICAL-MAX-TILES)
                  (and near-e
                       (or (fl< d-ne BROOD-LORD-STANDOFF-MIN-TILES)
                           (and (fl>= cd-frames READY-COOLDOWN-MAX-FRAMES)
                                (fl< d-ne (fl- BROOD-LORD-STANDOFF-MAX-TILES 0.05))))))) ; physics: 9.5..10.0t kite standoff band
            (vector tx ty acx acy needs-move?)]
           [near-e
            (define needs-move?
              (or (fl< d-ne BROOD-LORD-STANDOFF-MIN-TILES)
                  (and (fl>= cd-frames READY-COOLDOWN-MAX-FRAMES)
                       (fl< d-ne (fl- BROOD-LORD-STANDOFF-MAX-TILES 0.05)))))
            (vector (clamp-playable px0) (clamp-playable py0) bl-x bl-y needs-move?)]
           [else #f]))))

;; Observer AA-Safe Rear Pocket & Stealth Reveal Positioning:
;; - When NO unrevealed cloaked/burrowed threat is within 13.0t AND enemy ranged AA is within 13.0t:
;;   holds Observer 3.5t (3.0..4.0t band) behind frontline centroid, clamped strictly outside AA_range + 1.75t.
;; - When an unrevealed cloaked/burrowed threat IS within 13.0t:
;;   shifts +2.0t forward toward stealth threat, STILL clamped strictly outside AA_range + 1.75t.
;; - Returns (vector otx oty mode-sym needs-move?) or #f when neither stealth nor AA is within 13.0t.
(define (compute-observer-aa-safe-pocket-pt fp obs-u front-cx front-cy fux fuy [raw-enemy-entries '()])
  (and (hash? obs-u)
       (let-values ([(ox oy) (uh-xy obs-u front-cx front-cy)])
         (define seen-e (make-hasheqv))
         (define local-es '())
         (define (collect-e! ee)
           (when (fp-entry? ee)
             (define etag (fp-entry-tag ee))
             (unless (and (> etag 0) (hash-has-key? seen-e etag))
               (when (> etag 0) (hash-set! seen-e etag #t))
               (set! local-es (cons ee local-es)))))
         (for ([ee (in-list (if (list? raw-enemy-entries) raw-enemy-entries '()))])
           (collect-e! ee))
         (when (frame-perception? fp)
           (define eg (frame-perception-enemy-all-grid fp))
           (for ([ee (in-list (fp-grid-query-radius eg front-cx front-cy 18.0))]) ; physics: 18.0t frontline AA/stealth scan
             (collect-e! ee))
           (for ([ee (in-list (fp-grid-query-radius eg ox oy 18.0))]) ; physics: 18.0t Observer AA/stealth scan
             (collect-e! ee)))
         (define static-det-pts
           (if (not (frame-perception? fp))
               '()
               (for/fold ([acc '()]) ([sd (in-list (frame-perception-ally-static-def fp))])
                 (define sh (if (fp-entry? sd) (fp-entry-unit sd) sd))
                 (define ssym (if (fp-entry? sd) (fp-entry-sym sd) (and (hash? sh) (uh-sym sh))))
                 (if (and (hash? sh)
                          (memq ssym '(photon-cannon spore-crawler missile-turret))
                          (fl>= (uh-progress sh) 0.999)) ; physics: completed static detector
                     (let-values ([(sx0 sy0) (uh-xy sh front-cx front-cy)])
                       (cons (cons sx0 sy0) acc))
                     acc))))
         (define (covered-by-static-det? sx0 sy0)
           (for/or ([sp (in-list static-det-pts)])
             (fl<= (dist2d sx0 sy0 (car sp) (cdr sp)) 10.5))) ; physics: 10.5t inside 11.0t static detector reveal ring
         ;; Scan for unrevealed / active cloaked or burrowed enemy threats within 13.0t
         (define stealth-13t-xy
           (let ([vis-st
                  (for/fold ([best #f] [bd OBSERVER-THREAT-SCAN-TILES] #:result best) ([ee (in-list local-es)])
                    (define es (fp-entry-sym ee))
                    (define uh (fp-entry-unit ee))
                    (define cs (and (hash? uh) (hash-ref uh 'cloak 0)))
                    (define needs-rev?
                      (and (not (hash-ref MICRO-ENDGAME-NOISE-SYMS es #f))
                           (not (entry-is-creep-tumor? ee))
                           (not (covered-by-static-det? (fp-entry-x ee) (fp-entry-y ee)))
                           (or (eqv? cs 1) ; physics: 1 = unrevealed cloaked/burrowed enemy
                               (and (hash? uh) (eq? (hash-ref uh 'unrevealed-stealth? #f) #t))
                               (and (or (eqv? cs 2)
                                        (and (hash? uh)
                                             (or (eq? (hash-ref uh 'cloaked #f) #t)
                                                 (eq? (hash-ref uh 'burrowed #f) #t)
                                                 (eq? (hash-ref uh 'is-burrowed #f) #t)))
                                        (memq es '(dark-templar widow-mine-burrowed lurker-burrowed
                                                   lurker-mp-burrowed roach-burrowed infestor-burrowed
                                                   mothership)))
                                    (not (eqv? cs 3)))))) ; physics: 3 = uncloaked/revealed without detector
                    (if needs-rev?
                        (let ([d0 (flmin (dist2d front-cx front-cy (fp-entry-x ee) (fp-entry-y ee))
                                         (dist2d ox oy (fp-entry-x ee) (fp-entry-y ee)))])
                          (if (fl<= d0 bd)
                              (values (cons (fp-entry-x ee) (fp-entry-y ee)) d0)
                              (values best bd)))
                        (values best bd)))])
             (or vis-st
                 (and (frame-perception? fp)
                      (for/fold ([best #f] [bd OBSERVER-THREAT-SCAN-TILES] #:result best)
                                ([ce (in-list (frame-perception-enemy-cloaked-or-burrowed fp))])
                        (define ch (if (fp-entry? ce) (fp-entry-unit ce) ce))
                        (define cs (if (fp-entry? ce) (fp-entry-sym ce) (and (hash? ch) (uh-sym ch))))
                        (if (or (not cs) (eq? cs 'creep-tumor-burrowed))
                            (values best bd)
                            (let* ([sx0 (if (fp-entry? ce) (fp-entry-x ce) (to-fl (hash-ref ch 'x front-cx) front-cx))]
                                   [sy0 (if (fp-entry? ce) (fp-entry-y ce) (to-fl (hash-ref ch 'y front-cy) front-cy))]
                                   [d0 (flmin (dist2d front-cx front-cy sx0 sy0)
                                              (dist2d ox oy sx0 sy0))])
                              (if (and (not (covered-by-static-det? sx0 sy0)) (fl<= d0 bd))
                                  (values (cons sx0 sy0) d0)
                                  (values best bd)))))))))
         ;; Collect enemy ranged AA threats (air_range >= 2.0 or static AA / Widow Mine)
         (define-values (aa-threats near-aa-13t)
           (for/fold ([tlist '()] [best-aa #f] [best-d OBSERVER-THREAT-SCAN-TILES]
                      #:result (values tlist best-aa))
                     ([ee (in-list local-es)])
             (define es (fp-entry-sym ee))
             (define uh (fp-entry-unit ee))
             (define ep (lookup-sim-unit-profile es))
             (define bldg-ok?
               (or (not (fp-entry-bldg? ee))
                   (and (fl>= (uh-progress uh) 0.999)
                        (not (and (eq? es 'bunker) (hash? uh) (eq? (hash-ref uh 'empty? #f) #t))))))
             (define air-r
               (cond
                 [(not bldg-ok?) 0.0]
                 [(memq es '(missile-turret spore-crawler photon-cannon)) 7.0] ; physics: 7.0t static AA detector weapon range
                 [(memq es '(bunker auto-turret autoturret)) 6.0] ; physics: 6.0t Bunker / Auto-Turret AA range
                 [(memq es '(widow-mine widow-mine-burrowed)) 5.0] ; physics: 5.0t Sentinel Missile trigger range
                 [(eq? es 'tempest) 14.0] ; physics: 14.0t Tempest Kinetic Overload air range
                 [else (sim-unit-profile-air-range ep)]))
             (if (and (fl>= air-r 2.0) ; physics: >=2.0t ranged AA threat
                      (or (memq es OBSERVER-RANGED-AA-SYMS) (> (sim-unit-profile-air-hits ep) 0)))
                 (let* ([ex0 (fp-entry-x ee)]
                        [ey0 (fp-entry-y ee)]
                        [safe-r (fl+ air-r OBSERVER-AA-STRICT-BUFFER-TILES)]
                        [tv (vector ex0 ey0 safe-r)]
                        [d0 (flmin (dist2d front-cx front-cy ex0 ey0)
                                   (dist2d ox oy ex0 ey0))])
                   (if (fl<= d0 best-d)
                       (values (cons tv tlist) tv d0)
                       (values (cons tv tlist) best-aa best-d)))
                 (values tlist best-aa best-d))))
         (define (pt-aa-safe? px py)
           (for/and ([tv (in-list aa-threats)])
             (fl>= (dist2d px py (vector-ref tv 0) (vector-ref tv 1)) (vector-ref tv 2))))
         (define (clamp-pt-outside-aa px0 py0 rdx0 rdy0)
           (let loop-pass ([pass 0] [px px0] [py py0])
             (if (or (>= pass 4) (pt-aa-safe? px py))
                 (values (clamp-playable px) (clamp-playable py))
                 (let-values ([(nx ny)
                               (for/fold ([cx1 px] [cy1 py]) ([tv (in-list aa-threats)])
                                 (define ax0 (vector-ref tv 0))
                                 (define ay0 (vector-ref tv 1))
                                 (define req-r (fl+ (vector-ref tv 2) 0.05)) ; physics: +0.05t strict floating-point cushion
                                 (define d0 (dist2d cx1 cy1 ax0 ay0))
                                 (if (fl>= d0 req-r)
                                     (values cx1 cy1)
                                     (let* ([vx (if (fl>= d0 0.25) (fl- cx1 ax0) rdx0)]
                                            [vy (if (fl>= d0 0.25) (fl- cy1 ay0) rdy0)]
                                            [vd (flmax 0.25 (flsqrt (fl+ (fl* vx vx) (fl* vy vy))))])
                                       (values (clamp-playable (fl+ ax0 (fl* req-r (fl/ vx vd))))
                                               (clamp-playable (fl+ ay0 (fl* req-r (fl/ vy vd))))))))])
                   (loop-pass (+ pass 1) nx ny)))))
         (cond
           [stealth-13t-xy
            (define-values (dfux dfuy)
              (let* ([dx0 (fl- (car stealth-13t-xy) front-cx)]
                     [dy0 (fl- (cdr stealth-13t-xy) front-cy)]
                     [d0 (flsqrt (fl+ (fl* dx0 dx0) (fl* dy0 dy0)))])
                (if (fl>= d0 0.75)
                    (values (fl/ dx0 d0) (fl/ dy0 d0))
                    (values fux fuy))))
            (define-values (otx oty)
              (let loop ([off OBSERVER-STEALTH-REVEAL-FWD-TILES])
                (define cx0 (clamp-playable (fl+ front-cx (fl* off dfux))))
                (define cy0 (clamp-playable (fl+ front-cy (fl* off dfuy))))
                (cond
                  [(pt-aa-safe? cx0 cy0) (values cx0 cy0)]
                  [(fl> off -10.0) (loop (fl- off 0.5))] ; physics: step back 0.5t along axis until outside AA_range + 1.75t
                  [else (clamp-pt-outside-aa cx0 cy0 (fl- 0.0 dfux) (fl- 0.0 dfuy))])))
            (define needs-move?
              (or (not (pt-aa-safe? ox oy))
                  (fl> (dist2d ox oy otx oty) 1.25))) ; physics: >1.25t off AA-safe stealth reveal pocket
            (vector otx oty 'forward-reveal needs-move?)]
           [near-aa-13t
            (define-values (oax oay)
              (let* ([dx0 (fl- (vector-ref near-aa-13t 0) front-cx)]
                     [dy0 (fl- (vector-ref near-aa-13t 1) front-cy)]
                     [d0 (flsqrt (fl+ (fl* dx0 dx0) (fl* dy0 dy0)))])
                (if (fl>= d0 0.75)
                    (values (fl/ dx0 d0) (fl/ dy0 d0))
                    (values fux fuy))))
            (define-values (otx oty)
              (let loop ([off (fl- 0.0 OBSERVER-REAR-AA-POCKET-TILES)])
                (define cx0 (clamp-playable (fl+ front-cx (fl* off oax))))
                (define cy0 (clamp-playable (fl+ front-cy (fl* off oay))))
                (cond
                  [(pt-aa-safe? cx0 cy0) (values cx0 cy0)]
                  [(fl> off -12.0) (loop (fl- off 0.5))] ; physics: step back 0.5t behind frontline until outside AA_range + 1.75t
                  [else (clamp-pt-outside-aa cx0 cy0 (fl- 0.0 oax) (fl- 0.0 oay))])))
            (define proj-o (fl+ (fl* (fl- ox front-cx) oax) (fl* (fl- oy front-cy) oay)))
            (define needs-move?
              (or (not (pt-aa-safe? ox oy))
                  (fl> proj-o -3.0) ; pro-data: hold >=3.0t (3.0..4.0t band) behind frontline when enemy AA <=13t
                  (fl> (dist2d ox oy otx oty) 1.75))) ; physics: >1.75t off 3.5t rear AA-safe pocket
            (vector otx oty 'rear-aa-pocket needs-move?)]
           [else #f]))))

;; W59-P1-5B & W61-P1-3A: Genuine out-ranging siege-cover engage range against enemy Siege Tank lines
;; (excludes 9t Colossus/Ravager and un-sieged Liberators so short-range armies never walk into 13t Tank splash).
(define (ally-siege-cover-range-for-sym sym)
  (case sym
    [(tempest) 16.0] ; physics: 14.0t Tempest range + 2.0t cover horizon
    [(siege-tank-sieged) 15.0] ; physics: 13.0t counter-Siege Tank range + 2.0t cover horizon
    [(liberator-ag viper) 14.0] ; physics: Defender Zone / Blinding Cloud / Abduct cover reach
    [(brood-lord broodlord) 13.0] ; physics: 10.0t Brood Lord siege range + 3.0t cover horizon
    [else 0.0]))

(define (compute-tank-siege-line-standoff-pt/eval
         fp sid scx scy home-x home-y ag eg non-siege-gnd-u other-u near-tanks point-visible?)
  (define tn (exact->inexact (length near-tanks)))
  (define-values (tsx tsy ntk _ntd)
    (for/fold ([sx 0.0] [sy 0.0] [bt (car near-tanks)] [bd 999.0]) ([te (in-list near-tanks)])
      (define d0 (dist2d scx scy (fp-entry-x te) (fp-entry-y te)))
      (values (fl+ sx (fp-entry-x te)) (fl+ sy (fp-entry-y te))
              (if (fl< d0 bd) te bt) (if (fl< d0 bd) d0 bd))))
  (define tcx (fl/ tsx tn))
  (define tcy (fl/ tsy tn))
  (define ntx (fp-entry-x ntk))
  (define nty (fp-entry-y ntk))
  (define min-vg-d
    (for/fold ([md 999.0]) ([u (in-list non-siege-gnd-u)])
      (define-values (ux uy) (uh-xy u scx scy))
      (for/fold ([md2 md]) ([te (in-list near-tanks)])
        (flmin md2 (dist2d ux uy (fp-entry-x te) (fp-entry-y te))))))
  (define th-breached-hd?
    (and (eq? sid 'home-defense)
         (for/or ([th (in-list (frame-perception-ally-ths fp))])
           (define-values (thx thy)
             (if (fp-entry? th) (values (fp-entry-x th) (fp-entry-y th)) (uh-xy th home-x home-y)))
           (for/or ([te (in-list near-tanks)])
             (fl<= (dist2d thx thy (fp-entry-x te) (fp-entry-y te)) 12.0))))) ; physics: <=12.0t TH breach never abandons base
  (define enemy-tank-sup
    (for/fold ([es 0.0]) ([te (in-list near-tanks)])
      (fl+ es (flmax 3.0 (fp-entry-sup te))))) ; physics: 3.0 supply per enemy Sieged Tank
  (define ally-siege-cover-sup
    (for/fold ([cs 0.0]) ([ae (in-list (fp-grid-query-radius ag tcx tcy 24.0))]) ; physics: 24.0t allied out-ranging siege cover scan
      (define asym (fp-entry-sym ae))
      (define cr (ally-siege-cover-range-for-sym asym))
      (if (and (fl> cr 0.0)
               (for/or ([te (in-list near-tanks)])
                 (fl<= (dist2d (fp-entry-x ae) (fp-entry-y ae) (fp-entry-x te) (fp-entry-y te)) cr)))
          (let ([s0 (fp-entry-sup ae)])
            (fl+ cs (if (fl> s0 0.0) s0 (flmax 1.0 (to-fl (sc2-supply-cost asym 1) 1.0)))))
          cs)))
  (define has-siege-cover?
    (fl>= ally-siege-cover-sup (fl* TANK-SIEGE-LINE-COVER-MIN-RATIO enemy-tank-sup)))
  (and (fl> min-vg-d 3.5) ; physics: <=3.5t already wrapped inside 2.0t Tank deadzone fights to finish
       (not th-breached-hd?)
       (not has-siege-cover?)
       (let* ([ally-val
               (for/fold ([av 0.0]) ([ae (in-list (fp-grid-query-radius ag scx scy 18.0))]) ; physics: 18.0t local allied combat parity scan
                 (if (and (fp-entry-combat? ae) (not (fp-entry-bldg? ae)))
                     (fl+ av (sim-unit-profile-value (lookup-sim-unit-profile (fp-entry-sym ae))))
                     av))]
              [enemy-val
               (for/fold ([ev 0.0]) ([ee (in-list (fp-grid-query-radius eg tcx tcy 18.0))]) ; physics: 18.0t local enemy Tank-line combat scan
                 (if (and (fp-entry-combat? ee) (not (fp-entry-bldg? ee)))
                     (fl+ ev (sim-unit-profile-value (lookup-sim-unit-profile (fp-entry-sym ee))))
                     ev))])
         (and (fl>= ally-val (fl* 0.48 (flmax 1.0 enemy-val))) ; governor-param: <0.48x hopeless wipe executes W58-P0-3A full retreat instead of 14t standoff
              (fl< ally-val (fl* TANK-SIEGE-LINE-PARITY-BYPASS (flmax 1.0 enemy-val)))
              (let* ([dx0 (fl- scx tcx)] [dy0 (fl- scy tcy)]
                     [d0 (flsqrt (fl+ (fl* dx0 dx0) (fl* dy0 dy0)))]
                     [adx (if (fl>= d0 0.5) dx0 (fl- home-x tcx))]
                     [ady (if (fl>= d0 0.5) dy0 (fl- home-y tcy))]
                     [ad (flmax 1.0 (flsqrt (fl+ (fl* adx adx) (fl* ady ady))))]
                     [ux (fl/ adx ad)] [uy (fl/ ady ad)])
                ;; Weapon range is edge to edge. A shared MOVE must clear
                ;; the largest recipient even after minimap rounding.
                (define clearance
                  (fl+ TANK-SIEGE-REACH
                       (for/fold ([radius 0.0]) ([u (in-list non-siege-gnd-u)])
                         (flmax radius (hash-ref (sc2-unit-combat-stats (uh-sym u)) 'radius)))))
                (define step 0.25) ; physics: quarter-tile margin and search resolution
                (let loop ([r (fl+ clearance step)] [best #f] [best-d -1.0])
                  (define sx (clamp-playable (fl+ ntx (fl* r ux))))
                  (define sy (clamp-playable (fl+ nty (fl* r uy))))
                  (define visible? (point-visible? sx sy))
                  (define tx (if visible? sx (quantize-minimap sx)))
                  (define ty (if visible? sy (quantize-minimap sy)))
                  (define d
                    (for/fold ([nearest +inf.0]) ([te (in-list near-tanks)])
                      (flmin nearest (dist2d tx ty (fp-entry-x te) (fp-entry-y te)))))
                  ;; At a map edge keep the best available separation.
                  (define target
                    (if (fl> d best-d) (vector non-siege-gnd-u other-u sx sy) best))
                  (if (or (fl> d clearance)
                          (fl>= r (fl+ TANK-SIEGE-LINE-SCAN-RADIUS-TILES OFFSCREEN-MINIMAP-GRID-TILES)))
                      target
                      (loop (fl+ r step) target (flmax d best-d)))))))))

;; W59-P1-5B: Tank Siege-Line Approach Standoff
;; Holds ground non-siege squads (Bio, Roach/Hydra, Gateway) outside overlapping 13t Tank splash
;; when facing >=4 enemy siege-tank-sieged within 15.0t WITHOUT active siege cover AND local parity < 1.8x.
(define (compute-tank-siege-line-standoff-pt fp sid st scx scy rem-units enemy-entries home-x home-y
                                            #:point-visible? [point-visible? (lambda (x y) #t)])
  (and (frame-perception? fp)
       (memq st '(commit stage))
       (pair? rem-units)
       (let-values ([(non-siege-gnd-u other-u)
                     (partition (lambda (u)
                                  (define s (uh-sym u))
                                  (and (not (uh-flying? u))
                                       (not (memq s TANK-SIEGE-LINE-COVER-SYMS))
                                       (not (memq s '(siege-tank lurker lurker-mp lurker-burrowed
                                                      lurker-mp-burrowed widow-mine widow-mine-burrowed
                                                      adept-phase-shift disruptor-phased)))
                                       (or (fl<= (unit-max-range u) 7.5) ; physics: <=7.5t short-range ground non-siege cohort
                                           (memq s '(colossus ravager))))) ; physics: 9.0t Colossus/Ravager still outranged by 13.0t Tanks
                                rem-units)])
         (and (pair? non-siege-gnd-u)
              (let* ([eg (frame-perception-enemy-all-grid fp)]
                     [ag (frame-perception-ally-all-grid fp)]
                     [seen-t (make-hasheqv)]
                     [near-tanks
                      (let ([acc '()])
                        (define (add-tk! ee)
                          (define etag (fp-entry-tag ee))
                          (when (and (eq? (fp-entry-sym ee) 'siege-tank-sieged)
                                     (not (and (> etag 0) (hash-has-key? seen-t etag))))
                            (when (> etag 0) (hash-set! seen-t etag #t))
                            (set! acc (cons ee acc))))
                        (for ([ee (in-list (fp-grid-query-radius eg scx scy TANK-SIEGE-LINE-SCAN-RADIUS-TILES))])
                          (add-tk! ee))
                        (define ee-tanks
                          (filter (lambda (ee) (eq? (fp-entry-sym ee) 'siege-tank-sieged)) enemy-entries))
                        (when (pair? ee-tanks)
                          (for ([u (in-list non-siege-gnd-u)])
                            (define-values (ux uy) (uh-xy u scx scy))
                            (for ([ee (in-list ee-tanks)])
                              (when (fl<= (dist2d ux uy (fp-entry-x ee) (fp-entry-y ee)) TANK-SIEGE-LINE-SCAN-RADIUS-TILES)
                                (add-tk! ee)))))
                        acc)])
                (and (>= (length near-tanks) 4) ; pro-data: >=4 overlapping enemy Sieged Tanks form lethal splash wall
                     (compute-tank-siege-line-standoff-pt/eval
                      fp sid scx scy home-x home-y ag eg non-siege-gnd-u other-u near-tanks point-visible?)))))))

;; W60-P1-4B (#5188742/#5189592): Dense Static-Defense Fortress 8.5..9.5t Siege Standoff
(define (compute-static-defense-fortress-standoff-pt/eval
         fp sid scx scy home-x home-y ag eg rem-units short-gnd-u other-u enemy-entries cluster-sdefs nav-meta
         [offscreen-minimap? #f])
  (define sn (exact->inexact (length cluster-sdefs)))
  (define-values (fsx fsy nsd _nsd-d)
    (for/fold ([sx 0.0] [sy 0.0] [bs (car cluster-sdefs)] [bd 999.0]) ([sd (in-list cluster-sdefs)])
      (define d0 (dist2d scx scy (fp-entry-x sd) (fp-entry-y sd)))
      (values (fl+ sx (fp-entry-x sd)) (fl+ sy (fp-entry-y sd))
              (if (fl< d0 bd) sd bs) (if (fl< d0 bd) d0 bd))))
  (define fcx (fl/ fsx sn))
  (define fcy (fl/ fsy sn))
  (define nsdx (fp-entry-x nsd))
  (define nsdy (fp-entry-y nsd))
  (define th-breached-hd?
    (and (eq? sid 'home-defense)
         (for/or ([th (in-list (frame-perception-ally-ths fp))])
           (define-values (thx thy)
             (if (fp-entry? th) (values (fp-entry-x th) (fp-entry-y th)) (uh-xy th home-x home-y)))
           (for/or ([sd (in-list cluster-sdefs)])
             (fl<= (dist2d thx thy (fp-entry-x sd) (fp-entry-y sd)) BASE-BREACH-RADIUS-TILES))))) ; physics: <=12.0t TH breach never abandons base
  (define mobile-diver-outside-wall?
    (for/or ([ee (in-list enemy-entries)]
             #:when (and (not (fp-entry-bldg? ee))
                         (fp-entry-combat? ee)
                         (not (memq (fp-entry-sym ee) '(scv probe drone drone-burrowed)))))
      (define eex (fp-entry-x ee))
      (define eey (fp-entry-y ee))
      (and (for/or ([u (in-list short-gnd-u)])
             (define-values (ux uy) (uh-xy u scx scy))
             (fl<= (dist2d ux uy eex eey) 5.5)) ; physics: <=5.5t enemy mobile unit diving screen
           (for/and ([sd (in-list cluster-sdefs)])
             (fl> (dist2d eex eey (fp-entry-x sd) (fp-entry-y sd)) 7.5))))) ; physics: diver is outside 7.5t static-defense range
  (define has-ally-siege-18t?
    (or (for/or ([u (in-list rem-units)]) (memq (uh-sym u) STATIC-DEF-FORTRESS-ALLY-SIEGE-SYMS))
        (for/or ([ae (in-list (fp-grid-query-radius ag scx scy 18.0))]) ; physics: 18.0t allied siege/artillery support horizon
          (memq (fp-entry-sym ae) STATIC-DEF-FORTRESS-ALLY-SIEGE-SYMS))))
  (define ally-val
    (for/fold ([av 0.0]) ([ae (in-list (fp-grid-query-radius ag scx scy 18.0))]) ; physics: 18.0t local allied combat parity scan
      (if (and (fp-entry-combat? ae) (not (fp-entry-bldg? ae)))
          (fl+ av (sim-unit-profile-value (lookup-sim-unit-profile (fp-entry-sym ae))))
          av)))
  (define enemy-val
    (for/fold ([ev 0.0]) ([ee (in-list (fp-grid-query-radius eg fcx fcy 14.0))]) ; physics: 14.0t fortress combat + static defense scan
      (define es (fp-entry-sym ee))
      (if (or (and (fp-entry-combat? ee) (not (fp-entry-bldg? ee)))
              (and (or (memq es STATIC-DEF-FORTRESS-BLDG-SYMS) (eq? es 'shield-battery))
                   (fl>= (uh-progress (fp-entry-unit ee)) 0.999)))
          (fl+ ev (sim-unit-profile-value (lookup-sim-unit-profile es)))
          ev)))
  (define winning-sweep?
    (and (hash? nav-meta) (eq? (hash-ref nav-meta 'winning-endgame-sweep-active? #f) #t)))
  (and (not th-breached-hd?)
       (not mobile-diver-outside-wall?)
       (fl>= ally-val (fl* 0.48 (flmax 1.0 enemy-val))) ; governor-param: <0.48x hopeless wipe defers to W58-P0-3A full retreat
       (or has-ally-siege-18t?
           (and (not (and winning-sweep? (fl>= ally-val (fl* 3.0 (flmax 1.0 enemy-val))))) ; governor-param: >=3.0x sweep w/ 0 siege closes out
                (fl< ally-val (fl* STATIC-DEF-FORTRESS-PARITY-BYPASS (flmax 1.0 enemy-val)))))
       (let* ([ally-siege-es
               (filter (lambda (ae) (memq (fp-entry-sym ae) STATIC-DEF-FORTRESS-ALLY-SIEGE-SYMS))
                       (fp-grid-query-radius ag scx scy 18.0))] ; physics: 18.0t allied siege/artillery support horizon
              [has-siege-anchor? (pair? ally-siege-es)]
              [ref-x
               (if has-siege-anchor?
                   (fl/ (for/fold ([sx0 0.0]) ([ae (in-list ally-siege-es)]) (fl+ sx0 (fp-entry-x ae)))
                        (exact->inexact (length ally-siege-es)))
                   scx)]
              [ref-y
               (if has-siege-anchor?
                   (fl/ (for/fold ([sy0 0.0]) ([ae (in-list ally-siege-es)]) (fl+ sy0 (fp-entry-y ae)))
                        (exact->inexact (length ally-siege-es)))
                   scy)]
              [org-x (if has-siege-anchor? fcx nsdx)]
              [org-y (if has-siege-anchor? fcy nsdy)]
              [dx0 (fl- ref-x org-x)] [dy0 (fl- ref-y org-y)]
              [d0 (flsqrt (fl+ (fl* dx0 dx0) (fl* dy0 dy0)))]
              [adx (if (fl>= d0 0.5) dx0 (fl- home-x org-x))]
              [ady (if (fl>= d0 0.5) dy0 (fl- home-y org-y))]
              [ad (flmax 1.0 (flsqrt (fl+ (fl* adx adx) (fl* ady ady))))]
              [ux (fl/ adx ad)] [uy (fl/ ady ad)])
         (define max-standoff-r
           (if offscreen-minimap?
               (fl+ STATIC-DEF-FORTRESS-STANDOFF-MAX-TILES 2.25) ; physics: +2.25t absorbs 3.0t diagonal minimap quantization
               STATIC-DEF-FORTRESS-STANDOFF-MAX-TILES))
         (define (stage-at x y)
           (define sx (clamp-playable x))
           (define sy (clamp-playable y))
           (define chk-x (if offscreen-minimap? (quantize-minimap sx) sx))
           (define chk-y (if offscreen-minimap? (quantize-minimap sy) sy))
           (and (for/and ([sd (in-list cluster-sdefs)])
                  (fl>= (dist2d chk-x chk-y (fp-entry-x sd) (fp-entry-y sd))
                        STATIC-DEF-FORTRESS-STANDOFF-MIN-TILES))
                (vector short-gnd-u other-u sx sy)))
         (or (let loop ([r 8.75]) ; physics: nominal screen standoff outside static fire
               (and (fl<= r max-standoff-r)
                    (or (stage-at (fl+ org-x (fl* r ux)) (fl+ org-y (fl* r uy)))
                        (loop (fl+ r 0.25))))) ; physics: 0.25t clearance step
             ;; Moving directly away from one structure can cross the next.
             ;; Try the nearest clear exit around the squad's side of the line.
             (for*/fold ([best #f] [cost +inf.0] #:result best)
                        ([dx (in-list '(-1.0 0.0 1.0))]
                         [dy (in-list '(-1.0 0.0 1.0))]
                         #:unless (and (fl= dx 0.0) (fl= dy 0.0)))
               (define scale (fl/ max-standoff-r (flsqrt (fl+ (fl* dx dx) (fl* dy dy)))))
               (define pt (stage-at (fl+ nsdx (fl* scale dx)) (fl+ nsdy (fl* scale dy))))
               (define d (if pt (dist2d scx scy (vector-ref pt 2) (vector-ref pt 3)) +inf.0))
               (if (fl< d cost) (values pt d) (values best cost)))))))

;; Enemy cargo is hidden. Two completed Bunkers covering the same approach
;; can shelter two infantry squads. Keep fighting if either is already
;; inside a mineral line. A remote Bunker pair is not a home containment.
(define (proxy-bunker-pair? fp front cluster)
  (and (eq? (fp-entry-sym front) 'bunker)
       (bunker-manned? front #t)
       (for/or ([other (in-list cluster)]
                #:when (and (eq? (fp-entry-sym other) 'bunker)
                            (not (= (fp-entry-tag other) (fp-entry-tag front)))
                            (bunker-manned? other #t)
                            (fl<= (dist2d (fp-entry-x front) (fp-entry-y front)
                                          (fp-entry-x other) (fp-entry-y other))
                                  STATIC-DEF-FORTRESS-CLUSTER-RADIUS-TILES)))
         (for/fold ([near? #f]) ([th (in-list (frame-perception-ally-ths fp))])
           (define-values (x y)
             (if (fp-entry? th) (values (fp-entry-x th) (fp-entry-y th))
                 (uh-xy th (fp-entry-x front) (fp-entry-y front))))
           (define a (dist2d x y (fp-entry-x front) (fp-entry-y front)))
           (define b (dist2d x y (fp-entry-x other) (fp-entry-y other)))
           (define breached? (fl<= (flmin a b) BASE-BREACH-RADIUS-TILES))
           #:final breached?
           (and (not breached?) (or near? (fl<= (flmax a b) HOME-DEFENSE-RADIUS-TILES)))))))

(define (compute-static-defense-fortress-standoff-pt
         fp sid st scx scy rem-units enemy-entries home-x home-y
         #:nav-meta [nav-meta #f]
         #:offscreen-minimap? [offscreen-minimap? #f])
  (and (frame-perception? fp)
       (memq st '(commit stage))
       (pair? rem-units)
       (let-values ([(short-gnd-u other-u)
                     (partition (lambda (u)
                                  (define s (uh-sym u))
                                  (and (not (uh-flying? u))
                                       (not (memq s STATIC-DEF-FORTRESS-ALLY-SIEGE-SYMS))
                                       (not (memq s '(siege-tank lurker lurker-mp widow-mine widow-mine-burrowed)))
                                       (fl<= (unit-max-range u) 6.0))) ; physics: <=6.0t short-range ground cohort (Bio/Lings/Zealots/Roaches)
                                rem-units)])
         (and (pair? short-gnd-u)
              (let* ([eg (frame-perception-enemy-all-grid fp)]
                     [ag (frame-perception-ally-all-grid fp)]
                     [seen-app (make-hasheqv)]
                     [approach-sdefs '()]
                     [add-app!
                      (lambda (ee)
                        (define etag (fp-entry-tag ee))
                        (when (and (memq (fp-entry-sym ee) STATIC-DEF-FORTRESS-BLDG-SYMS)
                                   (fl>= (uh-progress (fp-entry-unit ee)) 0.999)
                                   (not (and (> etag 0) (hash-has-key? seen-app etag))))
                          (when (> etag 0) (hash-set! seen-app etag #t))
                          (set! approach-sdefs (cons ee approach-sdefs))))])
                (for ([ee (in-list (fp-grid-query-radius eg scx scy STATIC-DEF-FORTRESS-SCAN-RADIUS-TILES))])
                  (add-app! ee))
                (define ee-sdefs
                  (filter (lambda (ee)
                            (and (memq (fp-entry-sym ee) STATIC-DEF-FORTRESS-BLDG-SYMS)
                                 (fl>= (uh-progress (fp-entry-unit ee)) 0.999)))
                          enemy-entries))
                (when (pair? ee-sdefs)
                  (for ([u (in-list short-gnd-u)])
                    (define-values (ux uy) (uh-xy u scx scy))
                    (for ([ee (in-list ee-sdefs)])
                      (when (fl<= (dist2d ux uy (fp-entry-x ee) (fp-entry-y ee)) STATIC-DEF-FORTRESS-SCAN-RADIUS-TILES)
                        (add-app! ee)))))
                (and (pair? approach-sdefs)
                     (let* ([front-sd (argmin (lambda (sd) (dist2d scx scy (fp-entry-x sd) (fp-entry-y sd))) approach-sdefs)]
                            [fx0 (fp-entry-x front-sd)] [fy0 (fp-entry-y front-sd)]
                            [seen-cl (make-hasheqv)]
                            [cluster-sdefs '()]
                            [cannon-cnt 0]
                            [bat-cnt 0])
                       (for ([ee (in-list (append approach-sdefs (fp-grid-query-radius eg fx0 fy0 STATIC-DEF-FORTRESS-CLUSTER-RADIUS-TILES)))])
                         (define es (fp-entry-sym ee))
                         (define etag (fp-entry-tag ee))
                         (when (and (fl>= (uh-progress (fp-entry-unit ee)) 0.999)
                                    (not (and (> etag 0) (hash-has-key? seen-cl etag))))
                           (cond
                             [(memq es STATIC-DEF-FORTRESS-BLDG-SYMS)
                              (when (> etag 0) (hash-set! seen-cl etag #t))
                              (set! cluster-sdefs (cons ee cluster-sdefs))
                              (when (eq? es 'photon-cannon) (set! cannon-cnt (+ cannon-cnt 1)))]
                             [(eq? es 'shield-battery)
                              (when (> etag 0) (hash-set! seen-cl etag #t))
                              (set! bat-cnt (+ bat-cnt 1))])))
                       (and (or (>= (length cluster-sdefs) 4) ; pro-data: >=4 clustered completed static defenses form fortress
                                (and (>= cannon-cnt 3) (>= bat-cnt 2)) ; pro-data: >=3 Cannons + >=2 Shield Batteries form sustain wall
                                (proxy-bunker-pair? fp front-sd cluster-sdefs))
                            (compute-static-defense-fortress-standoff-pt/eval
                             fp sid scx scy home-x home-y ag eg rem-units short-gnd-u other-u enemy-entries cluster-sdefs nav-meta
                             offscreen-minimap?)))))))))

;; W57-P1-4: Collect known/remembered enemy burrowed Widow Mines within scan-r (10.0t) of (ref-x, ref-y)
;; that are NOT covered by a live mobile detector (Observer/Overseer/Raven) within 10.5t.
;; Returns list of (cons mx my) coordinates of uncovered mines.
(define (undetected-burrowed-mines-near fp ref-x ref-y [scan-r 10.0])
  (if (not (frame-perception? fp))
      '()
      (let* ([seen-m (make-hasheqv)]
             [seen-pos '()]
             [raw-mines '()]
             [add-mine!
              (lambda (tag mx my)
                (when (fl<= (dist2d ref-x ref-y mx my) scan-r)
                  (cond
                    [(and (exact-positive-integer? tag) (hash-has-key? seen-m tag)) (void)]
                    [(and (not (exact-positive-integer? tag))
                          (for/or ([p (in-list seen-pos)])
                            (fl<= (dist2d (car p) (cdr p) mx my) 0.5)))
                     (void)]
                    [else
                     (when (exact-positive-integer? tag) (hash-set! seen-m tag #t))
                     (set! seen-pos (cons (cons mx my) seen-pos))
                     (set! raw-mines (cons (cons mx my) raw-mines))])))])
        (for ([ee (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp) ref-x ref-y scan-r))])
          (define es (fp-entry-sym ee))
          (define eh (fp-entry-unit ee))
          (when (or (eq? es 'widow-mine-burrowed)
                    (and (eq? es 'widow-mine)
                         (hash? eh)
                         (or (eq? (hash-ref eh 'burrowed #f) #t)
                             (eq? (hash-ref eh 'is-burrowed #f) #t))))
            (add-mine! (fp-entry-tag ee) (fp-entry-x ee) (fp-entry-y ee))))
        (for ([ce (in-list (frame-perception-enemy-cloaked-or-burrowed fp))])
          (define ch (if (fp-entry? ce) (fp-entry-unit ce) ce))
          (define cs (if (fp-entry? ce) (fp-entry-sym ce) (and (hash? ch) (uh-sym ch))))
          (when (or (eq? cs 'widow-mine-burrowed)
                    (and (eq? cs 'widow-mine)
                         (hash? ch)
                         (or (eq? (hash-ref ch 'burrowed #f) #t)
                             (eq? (hash-ref ch 'is-burrowed #f) #t))))
            (define mx (if (fp-entry? ce) (fp-entry-x ce) (to-fl (hash-ref ch 'x ref-x) ref-x)))
            (define my (if (fp-entry? ce) (fp-entry-y ce) (to-fl (hash-ref ch 'y ref-y) ref-y)))
            (define mtag (if (fp-entry? ce) (fp-entry-tag ce) (if (hash? ch) (uh-tag ch) 0)))
            (add-mine! mtag mx my)))
        (if (null? raw-mines)
            '()
            (let* ([mob-det-pts
                    (for/fold ([acc '()]) ([de (in-list (frame-perception-ally-detectors fp))])
                      (define dh (if (fp-entry? de) (fp-entry-unit de) de))
                      (define ds (if (fp-entry? de) (fp-entry-sym de) (and (hash? dh) (uh-sym dh))))
                      (if (memq ds MOBILE-DETECTOR-COVER-SYMS)
                          (let ([dx0 (if (fp-entry? de) (fp-entry-x de) (to-fl (hash-ref dh 'x -999.0) -999.0))]
                                [dy0 (if (fp-entry? de) (fp-entry-y de) (to-fl (hash-ref dh 'y -999.0) -999.0))])
                            (cons (cons dx0 dy0) acc))
                          acc))])
              (filter (lambda (mp)
                        (not (for/or ([dp (in-list mob-det-pts)])
                               (fl<= (dist2d (car mp) (cdr mp) (car dp) (cdr dp)) 10.5)))) ; physics: 10.5t live mobile detector coverage inside 11.0t sight
                      raw-mines))))))

(define (unit-caster-or-scout-exempt? u sid [live-combat 0])
  (not
   (not
    (or (eq? sid 'detectors-support)
        (and (< live-combat 8) ; pro-data: <8 live combat units allows small scout/harass/defense cohorts
             (memq sid '(recon-scout harass-prong-a harass-prong-b home-defense)))
        (memq (uh-sym u)
              '(high-templar sentry oracle viper infestor infestor-burrowed
                ghost raven overseer overseer-siege-mode observer observer-siege-mode
                overlord changeling changeling-zealot changeling-marine
                changeling-marine-shield changeling-zergling changeling-zergling-wings
                scv probe drone drone-burrowed
                medivac warp-prism warp-prism-phasing overlord-transport
                disruptor disruptor-phased adept-phase-shift
                swarm-host swarm-host-mp swarm-host-burrowed
                queen siege-tank-sieged))))))

(define (mobile-move-excluded-unit? u)
  (and (hash? u)
       (or (eq? (uh-sym u) 'widow-mine-burrowed)
           (eq? (uh-sym u) 'warp-prism-phasing)
           (and (eq? (uh-sym u) 'widow-mine)
                (or (eq? (hash-ref u 'burrowed #f) #t)
                    (eq? (hash-ref u 'is-burrowed #f) #t))))))

;; Between minimap clicks, a moving raider can cross a grid boundary.
;; Keep an active attack on the adjacent cell if it ends closer to the
;; new contact than the camera edge. Idle squad mates still need a step.
(define (needs-attack-step? u wx wy tx ty qx qy)
  (or (not (hash? u))
      (let-values ([(ux uy) (uh-xy u wx wy)])
        (define x (hash-ref u 'order-target-x #f))
        (define y (hash-ref u 'order-target-y #f))
        (define remaining (dist2d wx wy tx ty))
        (and (fl< remaining (dist2d ux uy tx ty))
             (not (and (memv (hash-ref u 'order-ability-id 0) '(23 3674)) ; physics: point attack and generic attack
                       (real? x) (real? y)
                       (fl<= (flabs (fl- (to-fl x 0.0) qx)) OFFSCREEN-MINIMAP-GRID-TILES)
                       (fl<= (flabs (fl- (to-fl y 0.0) qy)) OFFSCREEN-MINIMAP-GRID-TILES)
                       (fl< (dist2d (to-fl x 0.0) (to-fl y 0.0) tx ty) remaining)))))))

(define (unit-already-moving-within-3.5t? u qx qy)
  (and (hash? u)
       (let* ([ords (let ([v (hash-ref u 'orders '())]) (if (list? v) v '()))]
              [ord0 (and (pair? ords) (hash? (car ords)) (car ords))]
              [top-id (hash-ref u 'order-ability-id 0)]
              [ab-id (if (and (exact-integer? top-id) (> top-id 0))
                         top-id
                         (if ord0
                             (let ([oid (hash-ref ord0 'ability-id (hash-ref ord0 'ability_id 0))])
                               (if (exact-integer? oid) oid 0))
                             0))]
              [ab-sym (or (hash-ref u 'order-ability-sym #f)
                          (and ord0 (hash-ref ord0 'ability #f)))]
              [rx (or (hash-ref u 'order-target-x #f)
                      (and ord0 (or (hash-ref ord0 'target-x #f)
                                    (hash-ref ord0 'tx #f)
                                    (hash-ref ord0 'x #f))))]
              [ry (or (hash-ref u 'order-target-y #f)
                      (and ord0 (or (hash-ref ord0 'target-y #f)
                                    (hash-ref ord0 'ty #f)
                                    (hash-ref ord0 'y #f))))])
         (and (or (= ab-id 16) (eq? ab-sym 'move)) ; physics: SC2 16 MOVE active order
              (real? rx)
              (real? ry)
              (fl<= (dist2d (to-fl rx 0.0) (to-fl ry 0.0) qx qy) 3.5))))) ; physics: <=3.5t covers 3.0t minimap quantization

(define (micro-entry-unloaded-transport-or-detector? ee)
  (define esym (fp-entry-sym ee))
  (define uh (fp-entry-unit ee))
  (or (hash-ref MICRO-WEAPONLESS-DETECTOR-SYMS esym #f)
      (and (hash-ref MICRO-WEAPONLESS-TRANSPORT-SYMS esym #f)
           (not (and (hash? uh)
                     (or (fl> (to-fl (or (hash-ref uh 'cargo-space-taken #f)
                                         (hash-ref uh 'cargo_space_taken #f)
                                         0)
                                     0.0)
                              0.0)
                         (pair? (hash-ref uh 'passengers '()))))))))

(define (fp-visible-enemy-combat-supply fp)
  (define eg (frame-perception-enemy-all-grid fp))
  (define ev (spatial-grid-entries eg))
  (for/fold ([es 0.0]) ([i (in-range (spatial-grid-count eg))])
    (define ee (vector-ref ev i))
    (define esym (fp-entry-sym ee))
    (define uh (fp-entry-unit ee))
    (cond
      [(or (hash-ref MICRO-ENDGAME-NOISE-SYMS esym #f)
           (micro-entry-unloaded-transport-or-detector? ee)
           (memq esym '(scv probe drone drone-burrowed mule creep-tumor creep-tumor-burrowed creep-tumor-queen))
           (and (hash? uh)
                (or (eq? (hash-ref uh 'hallucination? (hash-ref uh 'is-hallucination #f)) #t)
                    (eqv? (hash-ref uh 'alliance #f) 3)
                    (eq? (hash-ref uh 'alliance #f) 'neutral)
                    (eq? (hash-ref uh 'destructible? #f) #t))))
       es]
      [(fp-entry-bldg? ee)
       (fl+ es (case esym
                 [(planetary-fortress) 8.0] ; physics: PF combat supply equivalent
                 [(bunker) 7.0]             ; physics: Bunker combat supply equivalent
                 [(photon-cannon spine-crawler) 2.5] ; physics: static ground defense supply equivalent
                 [else 0.0]))]
      [else (fl+ es (flmax 0.5 (fp-entry-sup ee)))]))) ; physics: >=0.5 minimum unit supply quantum

(define (fp-visible-enemy-mobile-combat-supply fp)
  (if (not (frame-perception? fp))
      0.0
      (let* ([eg (frame-perception-enemy-all-grid fp)]
             [ev (spatial-grid-entries eg)])
        (for/fold ([es 0.0]) ([i (in-range (spatial-grid-count eg))])
          (define ee (vector-ref ev i))
          (define esym (fp-entry-sym ee))
          (define uh (fp-entry-unit ee))
          (cond
            [(or (fp-entry-bldg? ee)
                 (hash-ref MICRO-ENDGAME-NOISE-SYMS esym #f)
                 (micro-entry-unloaded-transport-or-detector? ee)
                 (memq esym '(scv probe drone drone-burrowed mule creep-tumor creep-tumor-burrowed creep-tumor-queen))
                 (and (hash? uh)
                      (or (eq? (hash-ref uh 'hallucination? (hash-ref uh 'is-hallucination #f)) #t)
                          (eqv? (hash-ref uh 'alliance #f) 3)
                          (eq? (hash-ref uh 'alliance #f) 'neutral)
                          (eq? (hash-ref uh 'destructible? #f) #t))))
             es]
            [else (fl+ es (flmax 0.5 (fp-entry-sup ee)))]))))) ; physics: >=0.5 minimum mobile combat unit supply quantum

(define (fp-visible-enemy-armed-val fp)
  (if (not (frame-perception? fp))
      0.0
      (let* ([eg (frame-perception-enemy-all-grid fp)]
             [ev (spatial-grid-entries eg)])
        (for/fold ([ev-sum 0.0]) ([i (in-range (spatial-grid-count eg))])
          (define ee (vector-ref ev i))
          (define esym (fp-entry-sym ee))
          (define uh (fp-entry-unit ee))
          (if (or (fp-entry-bldg? ee)
                  (hash-ref MICRO-ENDGAME-NOISE-SYMS esym #f)
                  (micro-entry-unloaded-transport-or-detector? ee)
                  (memq esym '(scv probe drone drone-burrowed mule creep-tumor creep-tumor-burrowed creep-tumor-queen))
                  (and (hash? uh)
                       (or (eq? (hash-ref uh 'hallucination? (hash-ref uh 'is-hallucination #f)) #t)
                           (eqv? (hash-ref uh 'alliance #f) 3)
                           (eq? (hash-ref uh 'alliance #f) 'neutral)
                           (eq? (hash-ref uh 'destructible? #f) #t))))
              ev-sum
              (fl+ ev-sum (sim-unit-profile-value (lookup-sim-unit-profile esym))))))))

(define (compute-convoy-anchor-paced-target fp sid st all-sq-tags raw-tx raw-ty home-x home-y
                                            #:nav-meta [nav-meta #f]
                                            #:believed-enemy-army-supply [bel-e-sup-arg #f])
  (define frame-cp (if (frame-perception? fp) (frame-perception-frame fp) 0))
  (define eff-ally-sup
    (if (frame-perception? fp)
        (flmax (fp-ally-army-supply fp)
               (for/fold ([as 0.0]) ([t (in-list (if (list? all-sq-tags) all-sq-tags '()))])
                 (define u (fp-ally-unit-by-tag fp t))
                 (if (hash? u) (fl+ as (to-fl (sc2-supply-cost (uh-sym u) 1) 0.0)) as)))
        0.0))
  (define zero-army-endgame-cleanup?
    (and (hash? nav-meta) (eq? (hash-ref nav-meta 'zero-army-endgame-cleanup? #f) #t)))
  (define universal-stalemate-closeout?
    (and (hash? nav-meta) (eq? (hash-ref nav-meta 'universal-stalemate-closeout? #f) #t)))
  (define vis-enemy-mobile-combat-sup
    (if (or zero-army-endgame-cleanup? universal-stalemate-closeout? (>= frame-cp 37632)) ; pro-data: lazy scan only when endgame closeout bypass can trigger
        (fp-visible-enemy-mobile-combat-supply fp)
        999.0)) ; physics: non-closeout sentinel avoids unnecessary enemy grid traversal
  (define est-win-prob
    (if (< frame-cp 37632)
        0.0 ; physics: only needed for >=28:00 late-endgame-closeout-bypass?
        (let ([nav-wp (and (hash? nav-meta) (hash-ref nav-meta 'est-win-prob #f))])
          (cond
            [(real? nav-wp) (to-fl nav-wp 0.0)]
            [(not (frame-perception? fp)) 0.0]
            [else
             (define av (flmax (fl* eff-ally-sup 62.5) (fp-ally-army-val fp))) ; physics: 62.5 res/supply army value floor
             (define ev (fp-visible-enemy-armed-val fp))
             (fl/ av (flmax 1.0 (fl+ av (flmax 150.0 ev))))])))) ; physics: win-prob proxy av / (av + max(150, ev))
  (define late-endgame-closeout-bypass?
    (and (>= frame-cp 37632) ; pro-data: >=28:00 (37632f) late-game closeout convoy bypass horizon
         (fl>= eff-ally-sup 60.0) ; pro-data: >=60.0 allied combat supply decisive closeout floor
         (fl< vis-enemy-mobile-combat-sup 8.0) ; pro-data: <8.0 visible enemy mobile combat supply
         (fl>= est-win-prob 0.90))) ; governor-param: >=0.90 win probability releases convoy leash
  (define eff-bel-enemy-sup
    (cond
      [(real? bel-e-sup-arg) (to-fl bel-e-sup-arg 0.0)]
      [(not (frame-perception? fp)) 99.0]
      [else
       (define vis-sup (fp-visible-enemy-combat-supply fp))
       (define nav-sup
         (and (hash? nav-meta)
              (or (hash-ref nav-meta 'believed-enemy-army-supply #f)
                  (hash-ref nav-meta 'owm-believed-enemy-army-sup #f))))
       (if (real? nav-sup) (flmax vis-sup (to-fl nav-sup 0.0)) vis-sup)]))
  (cond
    [(or (not (and (frame-perception? fp)
                   (memq sid '(main-army home-defense))
                   (memq st '(commit stage regroup))
                   (pair? all-sq-tags)))
         ;; W43-P0-2, W49-OPEN-3, W63-P1-3 (#5188634) & W65-P0-1 (#5188633): Bypass slow SiegeTank/Thor convoy leash
         ;; during zero-army endgame cleanup, winning endgame sweep, universal stalemate closeout, or >=28m closeout!
         (and (eq? sid 'main-army)
              (or (eq? (and (hash? nav-meta) (hash-ref nav-meta 'winning-endgame-sweep-active? #f)) #t)
                  universal-stalemate-closeout?
                  (and zero-army-endgame-cleanup?
                       (fl< vis-enemy-mobile-combat-sup 6.0)) ; pro-data: <6.0 visible mobile enemy supply confirms zero-army cleanup
                  late-endgame-closeout-bypass?
                  (and (eq? (if (hash? nav-meta) (hash-ref nav-meta 'zero-army-endgame-cleanup? #t) #t) #t)
                       (fl< eff-bel-enemy-sup 6.0) ; pro-data: <6.0 believed enemy army supply zero-army sweep threshold
                       (fl>= eff-ally-sup 40.0))))) ; pro-data: >=40.0 allied army supply fast building sweep threshold
     #f]
     [else
      (define heavy-anchors '())
      (define flyer-heavy-anchors '())
      (define ground-heavy-anchors '())
      (define ground-core-units '())
      (define ranged-core-anchors '())
      (define ranged-core-sup 0.0)
      (define fast-vanguards '())
      (define hydra-units '())
      (define vanguards '())
      (define corruptor-flyers '())
      (define flying-siege-casters '())
      (define zerg-casters '())
      (define combat-units-sup '())
      (define total-combat-sup 0.0)
      (define ground-combat-sup 0.0)
      (for ([t (in-list all-sq-tags)])
        (define u (fp-ally-unit-by-tag fp t))
        (define s0 (and (hash? u) (uh-sym u)))
        (when (and (hash? u)
                   (or (memq s0 '(lurker-mp-burrowed lurker-burrowed)) ; physics: include burrowed Lurkers in convoy anchors
                       (and (not (eq? (hash-ref u 'burrowed #f) #t))
                            (not (eq? (hash-ref u 'is-burrowed #f) #t)))))
          (define s s0)
          (define u-fly?
            (or (uh-flying? u)
                (memq s '(brood-lord broodlord viper corruptor tempest medivac warp-prism warp-prism-phasing
                          viking-fighter viking void-ray phoenix mutalisk))))
          (define non-combat?
            (memq s '(observer observer-siege-mode overseer overseer-siege-mode overlord
                      overlord-transport medivac warp-prism warp-prism-phasing probe scv drone drone-burrowed)))
          (define usup (if non-combat? 0.0 (flmax 0.5 (to-fl (sc2-supply-cost s 1) 0.0)))) ; physics: >=0.5 minimum combat supply quantum
          (unless non-combat?
            (set! combat-units-sup (cons (cons u usup) combat-units-sup))
            (set! total-combat-sup (fl+ total-combat-sup usup))
            (unless u-fly?
              (set! ground-combat-sup (fl+ ground-combat-sup usup))))
          (when (memq s '(brood-lord broodlord viper corruptor tempest medivac warp-prism warp-prism-phasing
                          viking-fighter viking void-ray phoenix mutalisk))
            (set! flying-siege-casters (cons u flying-siege-casters)))
          (when (memq s '(viper infestor))
            (set! zerg-casters (cons u zerg-casters)))
          (define up (lookup-sim-unit-profile s))
          (define fast-melee-or-skirm?
            (and (not u-fly?)
                 (not non-combat?)
                 (or (memq s '(zergling baneling zealot hellion adept))
                     (fl> (sim-unit-profile-speed up) 4.5)))) ; physics: >4.5 tps fast skirmisher/melee tier
          (define slow-ranged-core?
            (and (not u-fly?)
                 (not non-combat?)
                 (not fast-melee-or-skirm?)
                 (or (memq s '(roach ravager hydralisk stalker marine marauder immortal))
                     (and (fl<= (sim-unit-profile-speed up) 4.3) ; physics: <=4.3 tps slower ranged core tier
                          (fl>= (sim-unit-profile-gnd-range up) 3.0))))) ; physics: >=3.0t ranged attack
          (when fast-melee-or-skirm?
            (set! fast-vanguards (cons u fast-vanguards)))
          (cond
            [(memq s '(immortal colossus tempest siege-tank siege-tank-sieged thor thor-ap
                       brood-lord broodlord lurker lurker-mp lurker-burrowed lurker-mp-burrowed
                       ultralisk queen))
             (set! heavy-anchors (cons u heavy-anchors))
             (if u-fly?
                 (set! flyer-heavy-anchors (cons u flyer-heavy-anchors))
                 (set! ground-heavy-anchors (cons u ground-heavy-anchors)))]
            [(eq? s 'hydralisk)
             (set! hydra-units (cons u hydra-units))
             (set! ground-core-units (cons u ground-core-units))
             (set! ranged-core-anchors (cons u ranged-core-anchors))
             (set! ranged-core-sup (fl+ ranged-core-sup usup))]
            [(memq s '(stalker zealot adept archon
                       marine marauder hellion hellbat
                       zergling baneling roach ravager))
             (set! vanguards (cons u vanguards))
             (when (memq s '(stalker archon marine marauder roach ravager))
               (set! ground-core-units (cons u ground-core-units)))
             (when slow-ranged-core?
               (set! ranged-core-anchors (cons u ranged-core-anchors))
               (set! ranged-core-sup (fl+ ranged-core-sup usup)))]
            [(eq? s 'corruptor)
             (set! corruptor-flyers (cons u corruptor-flyers))]
            [else
             (when slow-ranged-core?
               (set! ground-core-units (cons u ground-core-units))
               (set! ranged-core-anchors (cons u ranged-core-anchors))
               (set! ranged-core-sup (fl+ ranged-core-sup usup)))])))
      (define mixed-cliff-flyer-ground?
        (and (pair? flying-siege-casters)
             (fl> total-combat-sup 0.0)
             (fl>= (fl/ ground-combat-sup total-combat-sup) 0.25))) ; pro-data: >=0.25 ground supply anchors convoy on ground core
      (define has-brood-lord?
        (for/or ([au (in-list heavy-anchors)])
          (memq (uh-sym au) '(brood-lord broodlord))))
      (define ground-anchors
        (cond [(and mixed-cliff-flyer-ground?
                    (pair? ground-core-units)
                    (for/and ([ha (in-list ground-heavy-anchors)])
                      (memq (uh-sym ha) '(lurker lurker-mp))))
               ;; Anchor cliff-crossing flyers (Brood Lords / Vipers) on the full ground core
               ;; when the only ground heavy anchors are fast unburrowed Lurkers (speed 4.13 vs 3.15 Roach/Hydra).
               (append ground-heavy-anchors ground-core-units)]
              [(pair? ground-heavy-anchors) ground-heavy-anchors]
              [(pair? ground-core-units) ground-core-units]
              [else (filter (lambda (u) (not (uh-flying? u))) vanguards)]))
      ;; W45-T2: Forward Primary Cluster-Median Convoy Anchor (excludes rear stragglers >22t behind lead
      ;; anchor cohort or wedged in home SimCity <=24t from home/natural so 1-2 stuck Tanks/Thors never yank army back!)
      (define (fl-median vals)
        (define sv (sort vals fl<))
        (define n0 (length sv))
        (cond
          [(= n0 0) 0.0]
          [(odd? n0) (list-ref sv (quotient n0 2))]
          [else (fl* 0.5 (fl+ (list-ref sv (sub1 (quotient n0 2)))
                              (list-ref sv (quotient n0 2))))]))
      (define (units-centroid-xy us)
        (define pdx (fl- raw-tx home-x))
        (define pdy (fl- raw-ty home-y))
        (define pd (flmax 1.0 (flsqrt (fl+ (fl* pdx pdx) (fl* pdy pdy)))))
        (define pux0 (fl/ pdx pd))
        (define puy0 (fl/ pdy pd))
        (define recs
          (for/list ([au (in-list us)])
            (define-values (ux uy) (uh-xy au home-x home-y))
            (define proj (fl+ (fl* (fl- ux home-x) pux0) (fl* (fl- uy home-y) puy0)))
            (define dh (dist2d ux uy home-x home-y))
            (vector ux uy proj dh)))
        (define sorted-r (sort recs fl< #:key (lambda (v) (vector-ref v 2))))
        (define n-r (length sorted-r))
        (define lead-v (list-ref sorted-r (min (sub1 n-r) (inexact->exact (floor (* 0.75 n-r)))))) ; pro-data: 75th-pct forward anchor cohort
        (define lead-proj (vector-ref lead-v 2))
        (define lead-dh (vector-ref lead-v 3))
        (define primary-r
          (filter (lambda (v)
                    (and (fl<= (fl- lead-proj (vector-ref v 2)) 22.0) ; physics: exclude rear stragglers >22.0t behind lead anchor
                         (not (and (fl<= (vector-ref v 3) 24.0) ; physics: exclude home SimCity-wedged anchors <=24.0t from home
                                   (fl> lead-dh 34.0))))) ; physics: when forward lead anchor cohort is >34.0t out on map
                  sorted-r))
        (define eff-r (if (pair? primary-r) primary-r sorted-r))
        (values (fl-median (map (lambda (v) (vector-ref v 0)) eff-r))
                (fl-median (map (lambda (v) (vector-ref v 1)) eff-r))))
      (define speed-tier-fallback?
        (and (null? heavy-anchors)
             (not (and mixed-cliff-flyer-ground? (pair? ground-anchors)))
             (pair? ranged-core-anchors)
             (pair? fast-vanguards)
             (fl> total-combat-sup 0.0)
             (fl>= (fl/ ranged-core-sup total-combat-sup) 0.30))) ; pro-data: >=0.30 slower ranged core anchors fast melee/skirmishers
      (define anchors
        (cond
          [(and mixed-cliff-flyer-ground? (pair? ground-anchors))
           (define cmp-heavy-anchors
             (if (pair? flyer-heavy-anchors) flyer-heavy-anchors heavy-anchors))
           (if (null? cmp-heavy-anchors)
               ground-anchors
               (let-values ([(gx gy) (units-centroid-xy ground-anchors)]
                            [(hx hy) (units-centroid-xy cmp-heavy-anchors)])
                 (if (fl>= (dist2d gx gy raw-tx raw-ty) (dist2d hx hy raw-tx raw-ty))
                     ground-anchors
                     cmp-heavy-anchors)))]
          [(pair? heavy-anchors) heavy-anchors]
          [speed-tier-fallback? ranged-core-anchors]
          [else '()]))
      (define raw-vanguards
        (cond
          [mixed-cliff-flyer-ground?
           (append flying-siege-casters zerg-casters corruptor-flyers hydra-units vanguards)]
          [has-brood-lord?
           (append corruptor-flyers zerg-casters hydra-units vanguards)]
          [speed-tier-fallback?
           (append fast-vanguards zerg-casters)]
          [else
           (append zerg-casters vanguards)]))
      (define eff-vanguards
        (remove-duplicates (filter (lambda (u) (not (memq u anchors))) raw-vanguards) eq?))
      (define eg (frame-perception-enemy-all-grid fp))
      (define (armed-convoy-threat-in-rad? x0 y0 rad)
        (for/or ([ee (in-list (fp-grid-query-radius eg x0 y0 rad))])
          (define es (fp-entry-sym ee))
          (define uh (fp-entry-unit ee))
          (and (not (hash-ref MICRO-ENDGAME-NOISE-SYMS es #f))
               (not (entry-is-creep-tumor? ee))
               (not (memq es '(scv probe drone drone-burrowed mule)))
               (not (and (hash? uh)
                         (or (eqv? (hash-ref uh 'alliance #f) 3)
                             (eq? (hash-ref uh 'alliance #f) 'neutral)
                             (eq? (hash-ref uh 'destructible? #f) #t))))
               (if (fp-entry-bldg? ee)
                   (and (memq es '(photon-cannon bunker planetary-fortress spine-crawler spore-crawler auto-turret autoturret))
                        (fl>= (uh-progress uh) 0.999)) ; physics: >=99.9% completed armed enemy fortification
                   (let ([ep (lookup-sim-unit-profile es)])
                     (or (> (sim-unit-profile-gnd-hits ep) 0)
                         (> (sim-unit-profile-air-hits ep) 0)
                         (memq es '(high-templar viper infestor infestor-burrowed ghost raven
                                    disruptor disruptor-phased oracle baneling
                                    widow-mine widow-mine-burrowed
                                    swarm-host swarm-host-mp swarm-host-burrowed
                                    lurker lurker-mp lurker-burrowed lurker-mp-burrowed
                                    siege-tank siege-tank-sieged))))))))
      (define (rec-entry-xy obj)
        (if (fp-entry? obj)
            (values (fp-entry-x obj) (fp-entry-y obj))
            (uh-xy obj home-x home-y)))
      (define enemy-breaching-th-10t?
        (let ([ally-ths (frame-perception-ally-ths fp)])
          (or (for/or ([th (in-list ally-ths)])
                (define-values (thx thy) (rec-entry-xy th))
                (armed-convoy-threat-in-rad? thx thy 10.0)) ; physics: <=10.0t active TownHall attack
              (for/or ([we (in-list (frame-perception-ally-workers fp))])
                (define-values (wx wy) (rec-entry-xy we))
                (and (for/or ([th (in-list ally-ths)])
                       (define-values (thx thy) (rec-entry-xy th))
                       (fl<= (dist2d wx wy thx thy) 11.0)) ; physics: <=11.0t active mineral-line worker
                     (armed-convoy-threat-in-rad? wx wy 6.5)))))) ; physics: <=6.5t active mineral-line attack
      (define obj-home-d (dist2d raw-tx raw-ty home-x home-y))
      ;; W55-P0-2B: Universal All-Race Pre-Contact <=18.0t Diameter Cohesion Pacing (Protoss, Zerg, Terran)
      ;; Works for BOTH mixed and homogeneous armies (pure Stalker/Roach/Bio/etc.): when >=16.0 supply
      ;; is in the 14.0..28.0t pre-contact enemy/target approach band and p80 spread >9.0t (>18.0t diameter)
      ;; or forward vanguard stretches >9.0t ahead of cohort median, pace leaders back toward cohort median!
      (define (compute-all-race-precontact-pace-vec inner-scope?)
        (and (eq? sid 'main-army)
             (memq st '(commit stage))
             (not enemy-breaching-th-10t?)
             (not (and (hash? nav-meta) (eq? (hash-ref nav-meta 'precontact-coh-timed-out? #f) #t)))
             (or (not inner-scope?)
                 (fl> obj-home-d 28.0)) ; physics: allow counter-attack / rally-to-front pacing when objective is >28.0t forward
             (fl>= total-combat-sup 16.0) ; pro-data: >=16.0 supply real combat army (never delays early skirmish)
             (>= (length combat-units-sup) 4) ; pro-data: >=4 combat units required for cohort median pacing
             (let* ([c-us (map car combat-units-sup)]
                    [nc (length c-us)]
                    [c-med-x (fl-median (map (lambda (u) (let-values ([(ux _uy) (uh-xy u home-x home-y)]) ux)) c-us))]
                    [c-med-y (fl-median (map (lambda (u) (let-values ([(_ux uy) (uh-xy u home-x home-y)]) uy)) c-us))]
                    [c-med-obj-d (dist2d c-med-x c-med-y raw-tx raw-ty)]
                    [c-vg-obj-d
                     (for/fold ([md 999.0]) ([u (in-list c-us)])
                       (define-values (ux uy) (uh-xy u c-med-x c-med-y))
                       (flmin md (dist2d ux uy raw-tx raw-ty)))]
                    [nearest-armed-ed
                     (for/fold ([md 999.0]) ([u (in-list c-us)])
                       (define-values (ux uy) (uh-xy u c-med-x c-med-y))
                       (for/fold ([md2 md]) ([ee (in-list (fp-grid-query-radius eg ux uy 28.5))]) ; physics: 28.5t pre-contact enemy scan
                         (if (and (not (fp-entry-bldg? ee)) (fp-entry-combat? ee))
                             (flmin md2 (dist2d ux uy (fp-entry-x ee) (fp-entry-y ee)))
                             md2)))]
                    [c-dists (sort (map (lambda (u)
                                          (define-values (ux uy) (uh-xy u c-med-x c-med-y))
                                          (dist2d ux uy c-med-x c-med-y))
                                        c-us)
                                   fl<)]
                    [p80-idx (min (sub1 nc) (inexact->exact (floor (* 0.80 (exact->inexact nc)))))] ; physics: p80 radius around cohort median
                    [p80-d (list-ref c-dists p80-idx)]
                    [c-overext-9t?
                     (for/or ([u (in-list c-us)])
                       (define-values (ux uy) (uh-xy u c-med-x c-med-y))
                       (and (fl> (dist2d ux uy c-med-x c-med-y) 9.0) ; physics: >9.0t vanguard stretched ahead of cohort median (>18t diameter)
                            (fl< (dist2d ux uy raw-tx raw-ty) c-med-obj-d)))])
               (and (fl> nearest-armed-ed 14.0) ; physics: >14.0t outside immediate weapon contact
                    (or (fl<= nearest-armed-ed 28.0) ; physics: <=28.0t pre-contact visible enemy approach band
                        (and (fl>= c-vg-obj-d 14.0) ; physics: 14..28t rally-to-front / counter-attack target approach
                             (fl<= c-vg-obj-d 28.0)))
                    (or (fl> p80-d 9.0) c-overext-9t?) ; physics: >9.0t p80 radius (>18.0t combat diameter) compresses before commit
                    (let* ([dx (fl- raw-tx c-med-x)]
                           [dy (fl- raw-ty c-med-y)]
                           [d (flsqrt (fl+ (fl* dx dx) (fl* dy dy)))]
                           [step (flmin d 5.5)] ; physics: 5.5t lead (+ <=2.12t snap <= 7.62t <= 9.0t cohort median)
                           [px (if (fl<= d 0.01) c-med-x (clamp-playable (fl+ c-med-x (fl* step (fl/ dx d)))))]
                           [py (if (fl<= d 0.01) c-med-y (clamp-playable (fl+ c-med-y (fl* step (fl/ dy d)))))])
                      (vector px py c-med-x c-med-y #t))))))
     (cond
       [(or (null? anchors) (null? eff-vanguards))
        (compute-all-race-precontact-pace-vec (fl<= obj-home-d 28.0))]
       [else
        (define-values (anc-x anc-y) (units-centroid-xy anchors))
        (define (armed-convoy-threat-in-18t? x0 y0)
          (armed-convoy-threat-in-rad? x0 y0 18.0)) ; physics: <=18.0t armed threat contact release window
        (define max-vg-home-d
          (for/fold ([md (dist2d anc-x anc-y home-x home-y)]) ([vu (in-list eff-vanguards)])
            (define-values (vx vy) (uh-xy vu anc-x anc-y))
            (flmax md (dist2d vx vy home-x home-y))))
        (define anchor-contact-18t? (armed-convoy-threat-in-18t? anc-x anc-y))
        (define contact-sup-18t
          (if anchor-contact-18t?
              total-combat-sup
              (for/fold ([cs 0.0]) ([up (in-list combat-units-sup)])
                (define-values (ux uy) (uh-xy (car up) anc-x anc-y))
                (if (armed-convoy-threat-in-18t? ux uy)
                    (fl+ cs (cdr up))
                    cs))))
        (define own-siege-tanks
          (filter (lambda (u) (memq (uh-sym u) '(siege-tank siege-tank-sieged))) ground-heavy-anchors))
        (define own-bio-units
          (filter (lambda (u) (memq (uh-sym u) '(marine marauder hellbat))) vanguards))
        (define own-sieged-tank-line?
          (>= (count (lambda (u) (eq? (uh-sym u) 'siege-tank-sieged)) ground-heavy-anchors) 2)) ; physics: >=2 friendly sieged Tanks forming leapfrog line
        (define enemy-siege-line-ahead?
          (and own-sieged-tank-line?
               (not anchor-contact-18t?)
               (for/or ([ee (in-list (fp-grid-query-radius eg anc-x anc-y 26.5))]) ; physics: 26.5t TvT Tank-vs-Tank leapfrog envelope
                 (eq? (fp-entry-sym ee) 'siege-tank-sieged))))
        (define majority-contact-18t?
          (or anchor-contact-18t?
              (and (not enemy-siege-line-ahead?) ; physics: hold Bio convoy with own Tank line until Tanks leapfrog <=18t of enemy Sieged Tanks
                   (fl> total-combat-sup 0.0)
                   (fl>= (fl/ contact-sup-18t total-combat-sup) 0.45)))) ; pro-data: >=0.45 squad combat supply in <=18.0t armed contact
        (define anc-home-d (dist2d anc-x anc-y home-x home-y))
        (define anc-obj-d (dist2d anc-x anc-y raw-tx raw-ty))
        (define overextended?
          (for/or ([vu (in-list eff-vanguards)])
            (define-values (vx vy) (uh-xy vu anc-x anc-y))
            (fl> (dist2d vx vy anc-x anc-y) 9.0))) ; physics: >9.0t vanguard separation triggers regroup pull-back
        (define vg-ahead-9t?
          (for/or ([vu (in-list eff-vanguards)])
            (define-values (vx vy) (uh-xy vu anc-x anc-y))
            (and (fl> (dist2d vx vy anc-x anc-y) 9.0) ; physics: >9.0t ahead of slower anchors
                 (fl< (dist2d vx vy raw-tx raw-ty) anc-obj-d))))
        ;; W51-P1-5 (#5185645/#5186376) & W63-P1-3 (#5188634): Terran Bio-Tank Push Synchronization Tether
        ;; In 'main-army with Bio + >=2 Siege Tanks (not breaching TH <=10t), NEVER let Bio alone release
        ;; the convoy leash via 18t contact while Tanks remain outside their 13.0t firing umbrella,
        ;; EXCEPT during zero-army endgame cleanup or late-game closeout (<8.0 visible enemy mobile combat supply)!
        (define bio-tank-sync-vec
          (and (eq? sid 'main-army)
               (memq st '(commit stage))
               (not zero-army-endgame-cleanup?)
               (not late-endgame-closeout-bypass?)
               (not enemy-breaching-th-10t?)
               (not enemy-siege-line-ahead?)
               (>= (length own-siege-tanks) 2) ; physics: >=2 friendly Siege Tanks establish 13.0t fire umbrella
               (pair? own-bio-units)
               (let-values ([(tk-x tk-y) (units-centroid-xy own-siege-tanks)])
                 (define tk-obj-d (dist2d tk-x tk-y raw-tx raw-ty))
                 (define tk-umbrella-13t? (armed-convoy-threat-in-rad? tk-x tk-y 13.0)) ; physics: 13.0t Siege Tank fire umbrella
                 (define enemy-sieged-tank-18t?
                   (for/or ([ee (in-list (fp-grid-query-radius eg tk-x tk-y 18.0))]) ; physics: <=18.0t enemy Sieged Tank line (preserve W50 TvT pre-siege)
                     (eq? (fp-entry-sym ee) 'siege-tank-sieged)))
                 (define enemy-mobile-gnd-16t?
                   (for/or ([ee (in-list (fp-grid-query-radius eg tk-x tk-y 16.0))]) ; physics: <=16.0t enemy mobile ground push requires Bio screen on Tanks
                     (and (not (fp-entry-air? ee))
                          (not (fp-entry-bldg? ee))
                          (fp-entry-combat? ee)
                          (not (eq? (fp-entry-sym ee) 'siege-tank-sieged)))))
                 (define bio-overext-105t?
                   (for/or ([bu (in-list own-bio-units)])
                     (define-values (bx by) (uh-xy bu tk-x tk-y))
                     (and (fl> (dist2d bx by tk-x tk-y) 10.5) ; physics: >10.5t Bio separation ahead of friendly Tanks
                          (fl< (dist2d bx by raw-tx raw-ty) tk-obj-d))))
                 (define endgame-zero-mobile-umbrella-release?
                   (and (>= frame-cp 37632) ; pro-data: >=28:00 late-game closeout horizon
                        (fl< vis-enemy-mobile-combat-sup 8.0))) ; pro-data: <8.0 visible enemy mobile combat supply releases umbrella hold
                 (and (or (not enemy-sieged-tank-18t?)
                          enemy-mobile-gnd-16t?
                          (and (eq? st 'commit)
                               (>= frame-cp 29568) ; pro-data: >=22:00 (29568f) TvT closeout keeps Bio tethered to Tanks
                               (not endgame-zero-mobile-umbrella-release?)))
                      (fl> tk-obj-d 10.5) ; physics: objective lies >10.5t ahead of friendly Tank centroid
                      (or bio-overext-105t?
                          (and (not tk-umbrella-13t?)
                               (not endgame-zero-mobile-umbrella-release?)))
                      (let* ([dx (fl- raw-tx tk-x)]
                             [dy (fl- raw-ty tk-y)]
                             [d (flsqrt (fl+ (fl* dx dx) (fl* dy dy)))]
                             [step (flmin d 6.8)] ; physics: 6.8t lead (+ <=2.12t grid snap <= 8.92t <= 10.5t Tank umbrella)
                             [px (if (fl<= d 0.01) tk-x (clamp-playable (fl+ tk-x (fl* step (fl/ dx d)))))]
                             [py (if (fl<= d 0.01) tk-y (clamp-playable (fl+ tk-y (fl* step (fl/ dy d)))))])
                        (vector px py tk-x tk-y bio-overext-105t?))))))
        (define home-inner-cohesion-bypass?
          (and speed-tier-fallback? ; physics: only speed-tier fast-melee vs slower-ranged-core pacing applies inside home-defense/inner-28t
               vg-ahead-9t?
               (not enemy-breaching-th-10t?)))
        (define inner-or-home-scope?
          (or (eq? sid 'home-defense)
              (fl<= max-vg-home-d 28.0)
              (fl<= obj-home-d 28.0)
              (fl<= obj-home-d (fl+ anc-home-d 4.0))))
        (define release-on-contact?
          (if (and inner-or-home-scope? home-inner-cohesion-bypass?)
              (or (armed-convoy-threat-in-rad? anc-x anc-y 14.0) ; physics: <=14.0t ranged anchor arrival releases defensive concave
                  (fl<= anc-obj-d 7.5)) ; physics: <=7.5t anchor arrival at objective releases march leash
              (or majority-contact-18t?
                  (fl<= anc-obj-d 7.5))))
        (define all-race-precontact-pace-vec
          (and (not bio-tank-sync-vec)
               (compute-all-race-precontact-pace-vec inner-or-home-scope?)))
        (cond
          [(and bio-tank-sync-vec
                (not inner-or-home-scope?))
           bio-tank-sync-vec]
          [all-race-precontact-pace-vec
           all-race-precontact-pace-vec]
          [(or release-on-contact?
               (and inner-or-home-scope? (not home-inner-cohesion-bypass?)))
           #f]
          [else
           (define dx (fl- raw-tx anc-x))
           (define dy (fl- raw-ty anc-y))
           (define d (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))
           (define step (flmin d 6.8)) ; physics: 6.8t lead (+ <=2.12t grid snap = <=8.92t <= 9.0t anchor leash)
           (define px (if (fl<= d 0.01) anc-x (clamp-playable (fl+ anc-x (fl* step (fl/ dx d))))))
           (define py (if (fl<= d 0.01) anc-y (clamp-playable (fl+ anc-y (fl* step (fl/ dy d))))))
           ;; Route an escort from its actual ground anchor. A formation
           ;; median can sit in a wall or on the wrong side of a ramp.
           (define route
             (and (eq? st 'commit) (eq? sid 'main-army)
                  speed-tier-fallback? (null? (cdr anchors))
                  (not (armed-convoy-threat-in-18t? anc-x anc-y))
                  (ground-march-step (frame-perception-pathing-ref fp)
                                     anc-x anc-y raw-tx raw-ty px py)))
           (if (and route (not (armed-convoy-threat-in-18t? (car route) (cdr route))))
               (vector (car route) (cdr route) anc-x anc-y overextended?)
               (vector px py anc-x anc-y overextended?))])])]))

(define (tags-combat-supply fp tags)
  (if (not (frame-perception? fp))
      0.0
      (for/fold ([s 0.0]) ([t (in-list tags)])
        (define u (fp-ally-unit-by-tag fp t))
        (if (hash? u)
            (fl+ s (flmax 0.5 (to-fl (sc2-supply-cost (uh-sym u) 1) 0.0))) ; physics: >=0.5 minimum unit supply quantum
            s))))

(define (reinforce-sub4-cohort-held? fp tags dist-to-main total-combat-cnt #:retreat? [retreat? #f])
  (define n (length tags))
  (and (>= total-combat-cnt 4) ; pro-data: >=4 total combat units activates FP-8b cohort rules
       (< n 4)                 ; pro-data: >=4 tags always dispatches as full cohort
       (or (< n 2)             ; pro-data: <2 tags (single straggler) always holds so single_unit_combat_pct <= 10%
           (and (not retreat?) ; physics: 2..3-unit abandoned-proxy 'retreat dispatches homeward immediately
                (fl< (tags-combat-supply fp tags) 6.0) ; pro-data: >=6.0 supply quantum (e.g. 2 Immortals / Archon+HT / 3 Ravagers) releases
                (fl> dist-to-main 24.0)))))            ; physics: >24.0t distant <6.0-sup trickle holds; <=24.0t local merge releases

(define (straggler-batch-suppressed? fp sid kind tags total-combat-cnt
                                     #:dist-to-main [dist-to-main 999.0]
                                     #:retreat? [retreat? #f]
                                     #:emergency-hazard-peel? [emergency-hazard-peel? #f])
  (define eff-live-combat
    (max total-combat-cnt (if (frame-perception? fp) (length (frame-perception-ally-combat-units fp)) 0)))
  (and (not emergency-hazard-peel?)
       (>= total-combat-cnt 4) ; pro-data: >=4 total combat units activates FP-8b straggler hold
       (memq sid '(reinforce-staging main-army harass-prong-a harass-prong-b))
       (memq kind '(batch-move batch-attack-pos batch-attack-unit))
       (cond
         [(eq? sid 'reinforce-staging)
          (or (and (< (length tags) 4) (not (eq? kind 'batch-move))) ; pro-data: <4-tag high-supply reinforce dispatches strictly via batched Move
              (reinforce-sub4-cohort-held? fp tags dist-to-main total-combat-cnt #:retreat? retreat?))]
         [else
          (and (= (length tags) 1)
               (let ([u0 (and fp (fp-ally-unit-by-tag fp (car tags)))])
                 (and u0 (not (unit-caster-or-scout-exempt? u0 sid eff-live-combat)))))])))

(define (fp-own-structure-points fp)
  (if (not (frame-perception? fp))
      '()
      (let* ([ag (frame-perception-ally-all-grid fp)]
             [av (spatial-grid-entries ag)])
        (for/fold ([acc '()]) ([i (in-range (spatial-grid-count ag))])
          (define ae (vector-ref av i))
          (if (and (fp-entry-bldg? ae) (not (entry-is-creep-tumor? ae)))
              (cons (cons (fp-entry-x ae) (fp-entry-y ae)) acc)
              acc)))))

(define (min-dist-to-structure-pts x y pts)
  (for/fold ([bd 999.0]) ([p (in-list pts)])
    (flmin bd (dist2d x y (car p) (cdr p)))))

(define (clamp-target-to-structure-pts tx ty pts max-r)
  (if (null? pts)
      (values tx ty)
      (let* ([bp (argmin (lambda (p) (dist2d tx ty (car p) (cdr p))) pts)]
             [bx (car bp)] [by (cdr bp)]
             [d (dist2d tx ty bx by)])
        (if (fl<= d max-r)
            (values tx ty)
            (let ([dx (fl- tx bx)] [dy (fl- ty by)])
              (values (clamp-playable (fl+ bx (fl* max-r (fl/ dx d))))
                      (clamp-playable (fl+ by (fl* max-r (fl/ dy d))))))))))

(define (fp-threatened-townhall-18t-leash? fp)
  (and (frame-perception? fp)
       (let ([ally-ths (frame-perception-ally-ths fp)]
             [eg (frame-perception-enemy-all-grid fp)])
         (and (pair? ally-ths)
              (or (<= (length ally-ths) 1) ; physics: <=1 surviving allied TownHall enforces <=18.0t base leash
                  (for/or ([th (in-list ally-ths)])
                    (define bh (if (fp-entry? th) (fp-entry-unit th) th))
                    (and (hash? bh)
                         (let-values ([(tx0 ty0) (uh-xy bh 0.0 0.0)])
                           (>= (for/sum ([ee (in-list (fp-grid-query-radius eg tx0 ty0 12.0))]) ; physics: <=12.0t TownHall breach
                                 (if (and (not (fp-entry-bldg? ee))
                                          (not (hash-ref MICRO-ENDGAME-NOISE-SYMS (fp-entry-sym ee) #f)))
                                     1 0))
                               3))))))))) ; pro-data: >=3 enemy units within 12.0t of an allied TownHall

(struct tower-screen (x y contacts) #:transparent)

;; A direct attack follows a Zergling out of range of the last base's
;; defenses. Keep Zealots and their escorts at a Cannon and outnumbered
;; Zerglings at a Spine.
(define (cannon-defender? sym)
  (memq sym '(zealot adept sentry stalker immortal)))

(define (powered-cannon? e)
  (define u (fp-entry-unit e))
  (and (eq? (fp-entry-sym e) 'photon-cannon)
       (not (fp-entry-hallucination? e))
       (>= (uh-progress u) SC2-BUILD-COMPLETE-PROGRESS)
       (hash-ref u 'powered? (hash-ref u 'is-powered #t))))

(define (home-screen-point fp sid tags)
  (define bases (and fp (frame-perception-ally-ths fp)))
  (and (eq? sid 'home-defense) (pair? tags)
       (pair? bases) (null? (cdr bases))
       (positive? (fp-enemy-count fp 'zergling))
       (let-values ([(bx by) (uh-xy (car bases) 0.0 0.0)])
         (define defenders
           (for/list ([tag (in-list tags)])
             (define u (fp-ally-unit-by-tag fp tag))
             (and u (uh-sym u))))
         (define spine? (and (memq 'zergling defenders)
                             (andmap (lambda (s) (memq s '(zergling queen))) defenders)))
         (and (or spine? (and (memq 'zealot defenders) (andmap cannon-defender? defenders)))
              (cover-near-hall fp bx by spine?)))))

(define (cover-near-hall fp bx by spine?)
  (define ag (frame-perception-ally-all-grid fp))
  (define (tower ready?)
    (fp-grid-nearest
     ag bx by 12.0 ; physics: last base mineral line and ramp
     #:pred (lambda (e)
              (if spine?
                  (and (eq? (fp-entry-sym e) 'spine-crawler)
                       (not (fp-entry-hallucination? e))
                       (or (not ready?) (>= (uh-progress (fp-entry-unit e)) SC2-BUILD-COMPLETE-PROGRESS)))
                  (powered-cannon? e)))))
  (define ready (tower #t))
  (define anchor (or ready (and spine? (tower #f))))
  ;; Before completion only a nearby Queen can cover the pack. Stage
  ;; relative to the building so moving the Queen cannot move the rally.
  (define support
    (or ready
        (and anchor
             (fp-grid-nearest
              ag (fp-entry-x anchor) (fp-entry-y anchor)
              (hash-ref (sc2-unit-combat-stats 'queen) 'ground-range)
              #:pred (lambda (e) (and (eq? (fp-entry-sym e) 'queen)
                                      (not (fp-entry-hallucination? e))))))))
  (and support (tower-screen-point fp bx by anchor support spine?)))

(define (tower-screen-point fp bx by tower support spine?)
  (define ag (frame-perception-ally-all-grid fp))
  (define eg (frame-perception-enemy-all-grid fp))
  (define cx (fp-entry-x tower))
  (define cy (fp-entry-y tower))
  (define weapon (fp-entry-sym support))
  (define range (hash-ref (sc2-unit-combat-stats weapon) 'ground-range))
  (define reach (+ range (unit-collision-radius weapon) (unit-collision-radius 'zergling)))
  ;; A wave can reach a second Spine or its Queen before the nearest tower.
  (define spine-reach (+ (hash-ref (sc2-unit-combat-stats 'spine-crawler) 'ground-range)
                         (unit-collision-radius 'spine-crawler) (unit-collision-radius 'zergling)))
  (define queen-reach (+ (hash-ref (sc2-unit-combat-stats 'queen) 'ground-range)
                         (unit-collision-radius 'queen) (unit-collision-radius 'zergling)))
  ;; A Zergling one second from hitting a Gateway is already a threat.
  (define ling-stats (sc2-unit-combat-stats 'zergling))
  (define approach (+ (hash-ref ling-stats 'speed) (hash-ref ling-stats 'ground-range)
                      (unit-collision-radius 'zergling) 1.5)) ; physics: half a Gateway footprint
  (define (needs-defense? e)
    (or (<= (dist2d bx by (fp-entry-x e) (fp-entry-y e)) 12.0) ; physics: Town Hall breach
        (<= (dist2d (fp-entry-x support) (fp-entry-y support) (fp-entry-x e) (fp-entry-y e)) reach)
        (fp-grid-ormap-within
         ag (fp-entry-x e) (fp-entry-y e) (if spine? spine-reach (max approach reach))
         (lambda (a ad2)
           (or (and (<= ad2 (* approach approach))
                    (or (fp-entry-bldg? a) (fp-entry-true-worker? a)))
               (and spine?
                    (case (fp-entry-sym a)
                      [(spine-crawler) (>= (uh-progress (fp-entry-unit a)) SC2-BUILD-COMPLETE-PROGRESS)]
                      [(queen) (<= ad2 (* queen-reach queen-reach))]
                      [else #f]))
               ;; The forward Cannon can cover an approach beyond the
               ;; mineral line. Count it when the two towers protect each other.
               (and (not spine?) (<= ad2 (* reach reach)) (powered-cannon? a)
                    (<= (dist2d cx cy (fp-entry-x a) (fp-entry-y a)) reach))
               (and (if spine? (eq? (fp-entry-sym a) 'zergling) (cannon-defender? (fp-entry-sym a)))
                    (<= ad2 (* 1.5 1.5)))))))) ; physics: melee contact
  ;; Leave mixed fights to the normal target selector. When a wave splits,
  ;; keep the threats at the base and drop only the Zerglings outside it.
  (define enemies
    (for/list ([e (in-list (fp-grid-query-radius eg bx by HOME-DEFENSE-RADIUS-TILES))]
               #:when (and (not (fp-entry-air? e))
                           (or (fp-entry-combat? e) (fp-entry-true-worker? e))))
      e))
  (and (pair? enemies)
       (andmap (lambda (e) (eq? (fp-entry-sym e) 'zergling)) enemies)
       (or (not spine?)
           (> (length enemies)
              (fp-grid-count-within ag bx by HOME-DEFENSE-RADIUS-TILES
                                    #:pred (lambda (e) (eq? (fp-entry-sym e) 'zergling)))))
       (let-values ([(inside outside) (partition needs-defense? enemies)])
         (define (distance e) (dist2d cx cy (fp-entry-x e) (fp-entry-y e)))
         (cond
           [(null? outside) #f]
           [(pair? inside)
            (define target (argmin distance inside))
            (tower-screen (fp-entry-x target) (fp-entry-y target) inside)]
           [else
            ;; Half range leaves room for the minimap grid snap.
            (define ling (argmin distance outside))
            (define scale (/ (* 0.5 range) (distance ling)))
            (tower-screen (+ cx (* scale (- (fp-entry-x ling) cx)))
                           (+ cy (* scale (- (fp-entry-y ling) cy))) '())]))))

(define (fp-queen-spore-tether-info fp own-bldg-pts home-x home-y)
  (and (frame-perception? fp)
       (not (for/or ([du (in-list (frame-perception-ally-detectors fp))])
              (define uh (if (fp-entry? du) (fp-entry-unit du) du))
              (and (hash? uh)
                   (memq (uh-sym uh) '(overseer overseer-siege-mode observer observer-siege-mode raven)))))
       (let* ([ag (frame-perception-ally-all-grid fp)]
              [av (spatial-grid-entries ag)]
              [spore-pts
               (for/fold ([acc '()]) ([i (in-range (spatial-grid-count ag))])
                 (define ae (vector-ref av i))
                 (define bh (fp-entry-unit ae))
                 (if (and (eq? (fp-entry-sym ae) 'spore-crawler)
                          (fl>= (uh-progress bh) 0.999)) ; physics: >=99.9% active SporeCrawler static detection
                     (cons (cons (fp-entry-x ae) (fp-entry-y ae)) acc)
                     acc))]
              [eg (frame-perception-enemy-all-grid fp)]
              [ev (spatial-grid-entries eg)]
              [ref-pts (if (pair? own-bldg-pts) own-bldg-pts (list (cons home-x home-y)))]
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
                           (fl<= (min-dist-to-structure-pts (fp-entry-x ee) (fp-entry-y ee) ref-pts) 36.0) ; physics: <=36.0t home air harass
                           (cons (fp-entry-x ee) (fp-entry-y ee)))))])
         (and cloak-air-xy (cons spore-pts cloak-air-xy)))))

;; Measure the local group once. A straggler more than a step away
;; must not widen this group's path through a different fight.
(define (retreat-footprint fp tags cx cy)
  (for/fold ([radius 0.0]) ([t (in-list tags)])
    (define u (fp-ally-unit-by-tag fp t))
    (cond
      [(or (not u) (uh-flying? u) (mobile-move-excluded-unit? u)) radius]
      [else
       (define-values (x y) (uh-xy u cx cy))
       (define d (dist2d x y cx cy))
       (if (fl<= d VIEWPORT-EDGE-STEP-TILES)
           (flmax radius (fl+ d (unit-collision-radius (uh-sym u))))
           radius)])))

(define (ground-retreat-step fp sv nav-meta tx ty snap)
  (define sid (squad-view-id sv))
  (and fp (eq? (squad-view-state sv) 'retreat)
       (or (eq? sid 'main-army)
           (and (eq? sid 'reinforce-staging) (not (independent-fields nav-meta sid))))
       (for/or ([t (in-list (squad-view-unit-tags sv))])
         (define u (fp-ally-unit-by-tag fp t))
         (and u (not (uh-flying? u)) (not (mobile-move-excluded-unit? u))))
       (retreat-waypoint fp (squad-view-centroid-x sv) (squad-view-centroid-y sv)
                         tx ty VIEWPORT-EDGE-STEP-TILES snap melee-enemy-entry?
                         #:footprint (retreat-footprint fp (squad-view-unit-tags sv)
                                                        (squad-view-centroid-x sv) (squad-view-centroid-y sv)))))

(define LURKER-STANDOFF 12.5) ; physics: upgraded 10t range plus the squad's existing 2.5t clearance
;; Clamp any cohort retreat/muster destination strictly outside Tempest 14t (16.5t), Tank 13t (15.5t) & Lurker/Liberator 10t (12.5t) fire rings!
(define (clamp-retreat-outside-siege-rings fp raw-tx raw-ty home-x home-y)
  (if (not (frame-perception? fp))
      (values raw-tx raw-ty)
      (let-values ([(hit-e hit-r)
                    (for/fold ([best-e #f] [best-r 0.0])
                              ([ee (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp) raw-tx raw-ty 19.0))]) ; physics: 19.0t Tempest/Tank/Lurker/Liberator fire-ring check
                      (define es (fp-entry-sym ee))
                      (define req-r
                        (cond
                          [(fp-entry-hallucination? ee) 0.0]
                          [(eq? es 'tempest) 16.5] ; physics: >=16.5t outside 14.0t Tempest Kinetic Overload fire ring
                          [(eq? es 'siege-tank-sieged) 15.5] ; physics: >=15.5t outside 13.0t Siege Tank fire ring
                          [(memq es '(lurker-burrowed lurker-mp-burrowed)) LURKER-STANDOFF]
                          [(eq? es 'liberator-ag) 12.5] ; physics: 10t fire ring plus clearance
                          [else 0.0]))
                      (if (and (fl> req-r 0.0)
                               (fl< (dist2d raw-tx raw-ty (fp-entry-x ee) (fp-entry-y ee)) req-r)
                               (fl>= req-r best-r))
                          (values ee req-r)
                          (values best-e best-r)))])
        (if (not hit-e)
            (values raw-tx raw-ty)
            (let* ([ex0 (fp-entry-x hit-e)]
                   [ey0 (fp-entry-y hit-e)]
                   [dx (fl- home-x ex0)]
                   [dy (fl- home-y ey0)]
                   [dd (flmax 1.0 (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))])
              (values (clamp-playable (fl+ ex0 (fl* (fl+ hit-r 1.0) (fl/ dx dd)))) ; physics: +1.0t clearance cushion outside siege ring
                      (clamp-playable (fl+ ey0 (fl* (fl+ hit-r 1.0) (fl/ dy dd))))))))))

;; The camera can change before a runby reaches its flank. A direct
;; attack on the same mineral line would erase the remaining move.
(define (raid-destination? sq x y)
  (and (real? x) (real? y)
       (fl<= (dist2d (to-fl x 0.0) (to-fl y 0.0)
                     (squad-record-objective-x sq) (squad-record-objective-y sq))
             3.5))) ; physics: same minimap tolerance as the active move

(define (quiet-raid? sv fp nav)
  (and (eq? (squad-view-id sv) 'harass-prong-a)
       (eq? (squad-view-state sv) 'commit)
       (not (and (hash? nav) (hash-ref nav 'winning-endgame-sweep-active? #f)))
       (not (and fp (fp-active-enemy-combat-within?
                     fp (squad-view-centroid-x sv) (squad-view-centroid-y sv)
                     18.0))))) ; physics: existing flank contact radius

(struct raid-attack (x y members))

(define (pending-waypoints sq sv fp nav tags frame)
  (define rec (hash-ref SQUAD-SHIFT-QUEUE-ROUTE-TABLE sq #f))
  (and rec
       (let ([next (car (vector-ref rec 0))])
         (cond
           [(and (<= 0 (- frame (vector-ref rec 1)) 40) ; pro-data: 40f shift-queue follow-up window
                 (or (not (raid-attack? next))
                     (and (quiet-raid? sv fp nav)
                          (raid-destination? sq (raid-attack-x next) (raid-attack-y next))
                          (for/and ([t (in-list tags)])
                            (hash-has-key? (raid-attack-members next) t)))))
            rec]
           [else (hash-remove! SQUAD-SHIFT-QUEUE-ROUTE-TABLE sq) #f]))))

(define (pending-raid? sq sv fp nav tags frame)
  (and (eq? (squad-view-id sv) 'harass-prong-a)
       (let ([rec (pending-waypoints sq sv fp nav tags frame)])
         (and rec (raid-attack? (car (vector-ref rec 0)))))))

(define (following-raid-route? sq sv fp nav tags frame #:moving? [moving? #f])
  (and fp (pair? tags) (quiet-raid? sv fp nav)
       (let* ([wp (and (hash? nav) (hash-ref nav 'harass-flank-wp #f))]
              [fx (if (pair? wp) (to-fl (car wp) 0.0) (squad-record-last-offscreen-x sq))]
              [fy (if (pair? wp) (to-fl (cdr wp) 0.0) (squad-record-last-offscreen-y sq))]
              [pending? (pending-raid? sq sv fp nav tags frame)]
              ;; The first observation after the Shift click can still
              ;; show only the move. Allow one normal minimap interval.
              [awaiting? (and (<= 0 (- frame (squad-record-last-offscreen-frame sq)))
                              (< (- frame (squad-record-last-offscreen-frame sq))
                                 OFFSCREEN-SQUAD-CADENCE-FRAMES)
                              (fl<= (dist2d fx fy (squad-record-last-offscreen-x sq)
                                            (squad-record-last-offscreen-y sq)) 3.5))])
         (define (attacking? order)
           (and (hash? order)
                (or (memv (hash-ref order 'ability-id 0) '(23 3674)) ; physics: attack and generic attack
                    (eq? (hash-ref order 'ability #f) 'attack))
                (raid-destination? sq (hash-ref order 'target-x #f) (hash-ref order 'target-y #f))))
         (define (following? t)
           (define u (fp-ally-unit-by-tag fp t))
           (define orders (and u (hash-ref u 'orders #f)))
           (and (pair? orders)
                (or (and (not moving?) (attacking? (car orders)))
                    (and (unit-already-moving-within-3.5t? u fx fy)
                         (if (pair? (cdr orders))
                             (attacking? (cadr orders))
                             (or pending? awaiting?))))))
         (>= (count following? tags) (* REDUNDANT-BATCH-QUORUM (length tags))))))

(define (artillery-retreat-tags fp sv tags tx ty)
  ;; A turn that opens space for one wing can send the other through
  ;; the gun. Only split a withdrawal when some walkers can already
  ;; move away and others would cross the gun's perpendicular plane.
  (define cx (squad-view-centroid-x sv))
  (define cy (squad-view-centroid-y sv))
  (define gun
    (and fp (pair? tags) (pair? (cdr tags))
         (fp-grid-nearest
          (frame-perception-enemy-all-grid fp) cx cy 13.0 ; physics: sieged tank ground range
          #:pred (lambda (e)
                   (and (not (fp-entry-hallucination? e))
                        (let ([r (sim-unit-profile-gnd-range (lookup-sim-unit-profile (fp-entry-sym e)))])
                          (and (fl>= r 9.0) ; physics: artillery threshold used by the retreat planner
                               (fl<= (dist2d cx cy (fp-entry-x e) (fp-entry-y e)) r))))))))
  (cond
    [(not gun) tags]
    [else
     (define gx (fp-entry-x gun))
     (define gy (fp-entry-y gun))
     (define opening? #f)
     (define (same-side? tag)
       (define u (fp-ally-unit-by-tag fp tag))
       (cond
         [(or (not u) (uh-flying? u)) #t]
         [else
          (define-values (x y) (uh-xy u cx cy))
          (define dx (fl- x gx))
          (define dy (fl- y gy))
          (when (fl> (fl+ (fl* dx (fl- tx x)) (fl* dy (fl- ty y))) 0.0)
            (set! opening? #t))
          (fl>= (fl+ (fl* dx (fl- tx gx)) (fl* dy (fl- ty gy))) 0.0)]))
     (define kept (filter same-side? tags))
     (if opening? kept tags)]))

;; A minimap move can pick up aircraft outside the camera. A ground
;; withdrawal must not reverse a flyer's escape from local anti-air fire.
(define (compatible-retreat? ability-st fp tag frame tx ty)
  (define u (and fp (fp-ally-unit-by-tag fp tag)))
  (cond
    [(not (and u (uh-flying? u))) #t]
    [else
     (define-values (ux uy) (uh-xy u tx ty))
     ;; Neutralize the homeward bias. Check the first step against
     ;; the nearest threat, even if the natural is behind that threat.
     (define escape (fragile-flyer-aa-retreat-target ability-st fp u ux uy frame))
     (or (not escape)
         (fl>= (fl+ (fl* (fl- tx ux) (fl- (car escape) ux))
                    (fl* (fl- ty uy) (fl- (cdr escape) uy)))
               0.0))]))

(define (defensive-muster? sid verdict)
  ;; Losing a base can transfer its defenders to the main army mid-fight.
  ;; A staging order still rules out a wrap into a projected wipe.
  (and verdict
       (or (eq? sid 'home-defense)
           (and (eq? sid 'main-army)
                (or (sim-verdict-avoidable-wipe? verdict)
                    (and (eq? (sim-verdict-recommended-action verdict) 'standoff)
                         (fl< (sim-verdict-commit-net-delta verdict)
                              (sim-verdict-retreat-net-delta verdict))))))
       (not (eq? (sim-verdict-recommended-action verdict) 'commit))
       (fl< (sim-verdict-trade-ratio verdict) 0.72))) ; governor-param: existing defensive muster threshold

(define (cohort-withdrawing? nav-meta sid)
  (and (hash? nav-meta)
       (or (eq? (hash-ref nav-meta 'cohort-retreat-latched? #f) #t)
           (let ([cs (hash-ref nav-meta 'cohort-retreat-sids '())])
             (and (list? cs) (not (not (memq sid cs))))))))

(define (field-plans nav-meta sid)
  (define fields (and (hash? nav-meta) (hash-ref nav-meta 'field-fights #f)))
  (and fields (hash-ref fields sid #f)))

;; Each contact shares a single forecast promise. Compare identities without
;; running the simulations, including contacts omitted from this selection.
(define (independent-fields nav-meta sid)
  (define plans (field-plans nav-meta sid))
  (define local (and plans (force plans)))
  (define first (and local (for/first ([p (in-hash-values local)]) p)))
  (and first (for/or ([p (in-hash-values local)]) (not (eq? p first))) local))

(define (retreat-tags nav-meta sid selected)
  (define plans (independent-fields nav-meta sid))
  (if plans
      (for/list ([t (in-list selected)]
                 #:unless (let ([p (hash-ref plans t #f)]) (and p (force p))))
        t)
      selected))

;; A group order may outlive the local selection that proposed it.
;; If only one contact remains after filtering, route from those units.
;; Do not send several unrelated groups via one contact's detour.
(define (field-retreat-step fp sv nav-meta tags tx ty [snap quantize-minimap])
  (define sid (squad-view-id sv))
  (and fp (pair? tags) (memq sid '(main-army reinforce-staging)) (eq? (squad-view-state sv) 'retreat)
       (let* ([fields (independent-fields nav-meta sid)]
              [field (and fields (hash-ref fields (car tags) #f))])
         (and field
              (for/and ([t (in-list tags)]) (eq? field (hash-ref fields t #f)))
              (let-values ([(sx sy n)
                            (for/fold ([sx 0.0] [sy 0.0] [n 0.0]) ([t (in-list tags)])
                              (define u (fp-ally-unit-by-tag fp t))
                              (if (and u (not (uh-flying? u)) (not (mobile-move-excluded-unit? u)))
                                  (let-values ([(x y) (uh-xy u (squad-view-centroid-x sv)
                                                              (squad-view-centroid-y sv))])
                                    (values (fl+ sx x) (fl+ sy y) (fl+ n 1.0)))
                                  (values sx sy n)))])
                (and (positive? n)
                     (retreat-waypoint fp (fl/ sx n) (fl/ sy n) tx ty VIEWPORT-EDGE-STEP-TILES
                                       snap melee-enemy-entry?
                                       #:footprint (retreat-footprint fp tags (fl/ sx n) (fl/ sy n)))))))))

;; Keep the route, but allow return fire if the wing is starting
;; beside a favorable fight or has come into range on that route.
(define (regroup-fire? fp nav-meta sid click-tags qx qy ally-upgrades
                       #:departing? [departing? #f]
                       #:require-other? [require-other? #f])
  (define plans (field-plans nav-meta sid))
  (define local (and plans (force plans)))
  (define plan (and local (hash-ref local (car click-tags) #f)))
  (and plan
       (or (not require-other?)
           (for/or ([p (in-hash-values local)]) (not (eq? p plan))))
       (for/and ([t (in-list click-tags)])
         (define u (fp-ally-unit-by-tag fp t))
         (and u (eq? plan (hash-ref local t #f))
              (not (unarmed-caster? u))
              (not (eq? (uh-sym u) 'high-templar))
              (if departing?
                  (zero? (hash-ref u 'order-ability-id 0))
                  (unit-already-moving-within-3.5t? u qx qy))
              (let-values ([(x y) (uh-xy u qx qy)])
                (fl> (dist2d x y qx qy) SIM-ENGAGE-HORIZON-TILES))))
       (for/or ([t (in-list click-tags)])
         (standoff-shot? fp (fp-ally-unit-by-tag fp t) #f ally-upgrades
                         #:departing? departing?))
       (force plan)))

;; A deploying tank cannot follow a rally. If the route runs into
;; ground fire, let its escort shoot on the way through.
(define (screen-deployment? fp wing qx qy ally-upgrades)
  (define units (for/list ([t (in-list wing)]) (fp-ally-unit-by-tag fp t)))
  (and (for/and ([u (in-list units)])
         (and u (not (uh-flying? u)) (not (unarmed-caster? u))
              (let-values ([(x y) (uh-xy u qx qy)])
                (fl> (dist2d x y qx qy) SIM-ENGAGE-HORIZON-TILES))))
       (for/or ([u (in-list units)])
         (and (memq (uh-sym u) '(siege-tank siege-tank-sieged))
              (eqv? (hash-ref u 'order-ability-id 0) 388))) ; sc2-constant: Siege Mode
       (for/or ([u (in-list units)])
         (and (not (memq (uh-sym u) '(siege-tank siege-tank-sieged)))
              (standoff-shot? fp u #f ally-upgrades #:toward (cons qx qy))))))

;; A deployed gun stays behind when its group moves. Let its escort
;; fire on a crossing, or wait for the enemy to enter the gun's range.
(define (screen-action fp u qx qy upgrades #:closing-only? [closing-only? #f])
  (define profile (lookup-sim-unit-profile 'siege-tank-sieged))
  (define radius (sim-unit-profile-gnd-range profile))
  (define-values (x y) (uh-xy u qx qy))
  (define escort (lookup-sim-unit-profile (uh-mode-sym u)))
  (define reach (effective-weapon-range escort #f upgrades))
  (define distance (dist2d x y qx qy))
  (define gun
    (and (fl> reach 1.5) (fl> distance SIM-ENGAGE-HORIZON-TILES) ; physics: ranged escort
         (fp-grid-nearest
          (frame-perception-ally-all-grid fp) x y radius
          #:pred (lambda (g)
                   (and (eq? (fp-entry-sym g) 'siege-tank-sieged)
                        (not (memv (hash-ref (fp-entry-unit g) 'order-ability-id 0)
                                   '(388 390)))))))) ; physics: mode change
  (define enemy
    (and gun
         (fp-grid-nearest
          (frame-perception-enemy-all-grid fp) x y radius
          #:pred (lambda (e)
                   (define ex (fp-entry-x e))
                   (define ey (fp-entry-y e))
                   (and (not (fp-entry-air? e)) (live-weapon-contact? e)
                        (unit-can-hit-ground? (fp-entry-unit e))
                        (can-unit-attack-entry? u e x y)
                        (fl< (dist2d ex ey qx qy) distance)
                        (fl<= (point-segment-dist-sq ex ey x y qx qy) (fl* reach reach)))))))
  (and enemy
       (let* ([ex (fp-entry-x enemy)] [ey (fp-entry-y enemy)]
              [dx (fl- ex (fp-entry-x gun))] [dy (fl- ey (fp-entry-y gun))]
              [foe (lookup-sim-unit-profile (uh-mode-sym (fp-entry-unit enemy)))]
              [ux (fl- x ex)] [uy (fl- y ey)]
              [gap2 (fl+ (fl* ux ux) (fl* uy uy))]
              [motion (hash-ref (frame-perception-enemy-motion fp) (fp-entry-tag enemy) #f)]
              [approach (and motion (<= (fp-motion-loops motion) ONSCREEN-MICRO-BEAT-FRAMES)
                             (fl+ (fl* ux (fp-motion-dx motion)) (fl* uy (fp-motion-dy motion))))])
         (cond
           ;; Do not wait while the opponent leaves or fires unanswered.
           [(or (and approach (fl< approach 0.0))
                (and (weapon-in-reach? foe (uh-sym u) #f gap2 (current-ground-range foe) (current-air-range foe))
                     (not (weapon-in-reach? escort (fp-entry-sym enemy) #f gap2 reach
                                            (effective-weapon-range escort #t upgrades)))))
            'follow]
           [(or (weapon-in-reach? profile (fp-entry-sym enemy) #f
                                  (fl+ (fl* dx dx) (fl* dy dy)) radius 0.0)
                (not (zero? (hash-ref (fp-entry-unit gun) 'order-ability-id 0))))
            (if (and closing-only? (not (and approach (fl> approach 0.0)))) 'follow 'fire)]
           [(and closing-only? (not (and approach (fl> approach 0.0)))) 'crossing]
           [else 'wait]))))

(define (screen-crossing? fp wing qx qy upgrades)
  (define units (for/list ([t (in-list wing)]) (fp-ally-unit-by-tag fp t)))
  (and (for/and ([u (in-list units)])
         (and u (not (uh-flying? u)) (not (unarmed-caster? u))
              (memv (hash-ref u 'order-ability-id 0) '(16 3794)))) ; physics: Move
       (for/or ([u (in-list units)]) (screen-action fp u qx qy upgrades))))

;; Once the normal wait expires, check whether crossing a stationary
;; firing line without the deployed gun would sacrifice the escort.
(define (keep-screen? fp ledger u click upgrades unsafe?)
  (define order (and (in-progress-order-ledger? ledger)
                     (order-ledger-unit-active-order ledger (uh-tag u))))
  (and order (eq? (tracked-order-kind order) 'hold-position)
       (let ([age (- (frame-perception-frame fp) (tracked-order-issued-frame order))]
             [speed (sim-unit-profile-speed (lookup-sim-unit-profile (uh-mode-sym u)))])
         (and (>= age 0) (fl> speed 0.0)
              (case (screen-action fp u (car click) (cdr click) upgrades
                                   #:closing-only? (>= (* age speed) (* SC2-FASTER-FPS SIM-ENGAGE-HORIZON-TILES)))
                [(fire wait) #t]
                [(crossing) (unsafe?)]
                [else #f])))))

;; A shared minimap order can cover multiple contacts. Include only
;; wings that would independently take this same shot on this route.
(define (marching-fields fp nav-meta sid tags qx qy ally-upgrades #:muster? [muster? #f])
  (define plans (field-plans nav-meta sid))
  (define fields (and plans (force plans)))
  (and fields
       (let ([independent? (independent-fields nav-meta sid)])
         (define ready
           (for/list ([wing (in-list (group-by (lambda (t) (hash-ref fields t #f)) tags))]
                      #:when (and (>= (length wing) 4) ; pro-data: full reinforcement cohort
                                  (hash-ref fields (car wing) #f)
                                  (or (and independent?
                                           (or (and (not muster?)
                                                    (regroup-fire? fp nav-meta sid wing qx qy ally-upgrades))
                                               (screen-deployment? fp wing qx qy ally-upgrades)))
                                      (screen-crossing? fp wing qx qy ally-upgrades))))
             wing))
         (and (pair? ready) (append* ready)))))

(define (field-click-tags fp oledger nav-meta sid eff-tags click ally-upgrades
                          #:rally? [rally? #f] #:withdraw? [withdraw? #f])
  ;; Keep the support counted by a local forecast with its shooters.
  ;; A move already in progress cannot be stopped just by omitting a click.
  (define plans (field-plans nav-meta sid))
  (cond
    [(and plans click)
     (define local (force plans))
     (define split-withdrawal?
       (and withdraw? (eq? sid 'reinforce-staging) (independent-fields nav-meta sid)))
     (define participating (make-hasheqv))
     (define holding (make-hasheq))
     ;; Group the actual selection once, and only if a hold has expired.
     (define crossings
       (delay
         (define assess (hash-ref nav-meta 'unsafe-crossing? #f))
         (for/hasheq ([wing (in-list (group-by (lambda (t) (hash-ref local t #f))
                                               (mobile-point-tags fp eff-tags)))])
           (values (hash-ref local (car wing) #f)
                   (delay
                     (define-values (x y) (uh-xy (fp-ally-unit-by-tag fp (car wing)) (car click) (cdr click)))
                     (and assess (assess wing x y)))))))
     (unless (zero? (hash-count local))
       (for ([t (in-list eff-tags)])
         (define plan (hash-ref local t #f))
         (define u (and plan (fp-ally-unit-by-tag fp t)))
         (when (and u rally? (eqv? (hash-ref u 'order-ability-id 0) 18) ; physics: Hold Position
                    (keep-screen? fp oledger u click ally-upgrades
                                  (lambda () (force (hash-ref (force crossings) plan #f)))))
           (hash-set! participating t plan)
           (hash-set! holding plan #t))
         (when (and u (memv (hash-ref u 'order-ability-id 0) '(0 23 3674))) ; physics: idle or attack
           (define-values (x y) (uh-xy u -999.0 -999.0))
           ;; A routine regroup can take the line out of the fight even
           ;; when the destination is inside the simulation radius.
           ;; Even a short retreat step can cancel the next volley of
           ;; a different fight. Require an active attack for that case.
           (when (or (and split-withdrawal? (memv (hash-ref u 'order-ability-id 0) '(23 3674)))
                     (fl> (dist2d x y (car click) (cdr click))
                          (if rally? VIEWPORT-EDGE-STEP-TILES SIM-ENGAGE-HORIZON-TILES)))
             (hash-set! participating t plan)
             ;; A losing forecast is a reason to withdraw. Marching through
             ;; the firing line would cancel a shot without opening distance.
             (define crossing (and rally? (not (uh-flying? u)) click))
             (when (and (not (hash-has-key? holding plan))
                        (standoff-shot? fp u #f ally-upgrades #:field-exchange? #t
                                        #:local-kill? (hash-ref nav-meta 'local-kill? #f)
                                        #:forecast plan #:toward crossing))
               (hash-set! holding plan #t))))))
     (if (zero? (hash-count holding)) eff-tags
         (for/list ([t (in-list eff-tags)]
                    #:unless (hash-ref holding (hash-ref participating t #f) #f))
           t))]
    [else eff-tags]))

(define (step-offscreen-squad! sq sv fp budget oledger rem-offscreen [total-combat-cnt 0]
                               #:ally-upgrades [ally-upgrades '()]
                               #:choke-door-tag [choke-door-tag #f]
                               #:ability-st [ability-st #f]
                               #:nat-x [nat-x SC2-DEFAULT-HOME-BASE-X]
                               #:nat-y [nat-y SC2-DEFAULT-HOME-BASE-Y]
                               #:home-x [home-x SC2-DEFAULT-HOME-BASE-X]
                               #:home-y [home-y SC2-DEFAULT-HOME-BASE-Y]
                               #:all-squad-tags [all-squad-tags #f]
                               #:nav-meta [nav-meta #f]
                               #:main-sv [main-sv #f]
                               #:leave-front? [leave-front? #f]
                               #:early-wipe-disengage? [early-wipe-disengage-off? #f])
  (define order-coordinate (if (global-tactical-budget? budget) values quantize-minimap))
  (define frame (fairplay-tactical-budget-frame budget))
  (define sid (squad-view-id sv))
  (define tags
    (filter (lambda (t)
              (define u (and fp (fp-ally-unit-by-tag fp t)))
              (and (not (unit-channeling-order? u))
                   (not (liberator-deploying? u))
                   (not (prism-deploying-safely? fp u))
                   (not (mobile-move-excluded-unit? u))))
            (squad-view-unit-tags sv)))
  (define st (squad-view-state sv))
  (define dist-to-main
    (if main-sv
        (dist2d (squad-view-centroid-x sv) (squad-view-centroid-y sv)
                (squad-view-centroid-x main-sv) (squad-view-centroid-y main-sv))
        999.0))
  (define recon-flee-pt
    (and (eq? sid 'recon-scout)
         fp
         (for/or ([t (in-list tags)])
           (define u (fp-ally-unit-by-tag fp t))
           (and u (fragile-flyer-aa-retreat-target ability-st fp u nat-x nat-y frame)))))
  (define v-off-pre (squad-record-verdict sq))
  (define cohort-retreat-off?
    (and (eq? st 'retreat)
         (memq sid '(main-army home-defense))
         (or early-wipe-disengage-off?
             (cohort-withdrawing? nav-meta sid)
             (and v-off-pre
                  (or (fl< (sim-verdict-trade-ratio v-off-pre) 0.65) ; governor-param: <0.65x losing frontal charge triggers unified cohort retreat
                      (fl< (sim-verdict-surviving-value-frac v-off-pre) 0.35)))))) ; governor-param: <35% survival triggers unified cohort retreat
  (define home-def-outnumbered-retreat-pre?
    (and (eq? sid 'home-defense)
         (eq? st 'retreat)
         v-off-pre
         (fl< (sim-verdict-trade-ratio v-off-pre) 0.72))) ; governor-param: <0.72x outnumbered home-defense retreat keeps urgent zero-fire pullback
  (define home-def-enemy-near-pre?
    (and (eq? sid 'home-defense)
         (not early-wipe-disengage-off?) ; W52-P0-3: early-wipe hard-disengage MUST NOT flip 'home-defense retreat into A-move!
         (not cohort-retreat-off?) ; W68-P0-2: clean cohort retreat MUST NOT flip 'home-defense retreat into A-move!
         (not home-def-outnumbered-retreat-pre?) ; W54-P0-2A: outnumbered <0.72x home-defense retreat MUST NOT flip into A-move!
         fp
         (pair? (fp-grid-query-radius (frame-perception-enemy-all-grid fp) home-x home-y 28.0)))) ; physics: <=28.0t home breach keeps weapons on
  (define urgent-retreat-off?
    (and (eq? st 'retreat)
         (not home-def-enemy-near-pre?)
         (memq sid '(main-army home-defense harass-prong-a harass-prong-b reinforce-staging))))
  (define link (and (eq? sid 'reinforce-staging) (hash? nav-meta)
                    (hash-ref nav-meta 'reinforcement-link #f)))
  (define meeting?
    (and link (memq st '(stage regroup))
         main-sv (eq? (squad-view-state main-sv) 'commit)
         (not early-wipe-disengage-off?)
         (memv (vector-ref link 0) tags)
         (not (unit-busy-in-fp? fp (vector-ref link 0)))
         (let ([u (fp-ally-unit-by-tag fp (vector-ref link 0))])
           (not (or (unarmed-caster? u) (immobile-rooted-siege-unit? u))))))
  (when (or urgent-retreat-off? recon-flee-pt)
    (hash-remove! SQUAD-SHIFT-QUEUE-ROUTE-TABLE sq))
  (define shift-q-rec
    (and (memq sid '(recon-scout harass-prong-a))
         (not recon-flee-pt)
         (not (eq? st 'retreat))
         (pending-waypoints sq sv fp nav-meta tags frame)))
  (define eff-cadence
    (cond
      [shift-q-rec 4] ; pro-data: 4f human Shift+Click follow-up waypoint cadence
      [recon-flee-pt 12] ; physics: 12f urgent anti-air peel cadence for recon-scout detector
      [urgent-retreat-off? OFFSCREEN-URGENT-RETREAT-CADENCE-FRAMES] ; physics: 16f urgent off-screen retreat bypasses 45f lockout!
      [(eq? sid 'recon-scout) 32] ; pro-data: 1.43s (32f) recon expansion-pad sweep cadence
      [(and (eq? sid 'reinforce-staging)
            (< (length tags) 4)) ; pro-data: 2..3-tag >=6.0-sup reinforcement convoy respects dynamic sub-4 gap
       28] ; pro-data: 1.25s (28f) minimap convoy cadence prevents sub-4 off-screen spam
      [else OFFSCREEN-SQUAD-CADENCE-FRAMES]))
  (cond
    [(or (<= rem-offscreen 0)
         (null? tags)
         (and (eq? sid 'reinforce-staging) (not meeting?)
              (reinforce-sub4-cohort-held? fp tags dist-to-main total-combat-cnt #:retreat? urgent-retreat-off?))
         (< (- frame (squad-record-last-offscreen-frame sq))
            eff-cadence))
     '()]
    [meeting?
     ;; Submit the actual local selection. The batcher can combine
     ;; compatible moves and still owns the single-unit delay and quota.
     (define b (tactical-command-batch sid 'control-group #f 'batch-move 'move
                                       (list (vector-ref link 0)) 0
                                       (vector-ref link 1) (vector-ref link 2) #f))
     (cond
       [(batch-redundant-in-ledger? oledger fp b frame) '()]
       [else
        (reserve-click! sq frame b #:keep-point? #t)
        (list b)])]
    [shift-q-rec
     (define next-item (car (vector-ref shift-q-rec 0)))
     (define rest-pts (cdr (vector-ref shift-q-rec 0)))
     (define next-is-atk? (raid-attack? next-item))
     (define qwx (order-coordinate (if next-is-atk? (raid-attack-x next-item) (car next-item))))
     (define qwy (order-coordinate (if next-is-atk? (raid-attack-y next-item) (cdr next-item))))
     (define waypoint-tags
       (if next-is-atk?
           (filter (lambda (t) (not (unarmed-caster? (fp-ally-unit-by-tag fp t)))) tags)
           (mobile-point-tags fp tags)))
     (cond
       [(null? waypoint-tags) '()]
       [else
        (define b (tactical-command-batch sid 'control-group #f
                                          (if next-is-atk? 'batch-attack-pos 'batch-move)
                                          (if next-is-atk? 'attack 'move)
                                          waypoint-tags 0 qwx qwy #t))
        (reserve-click! sq frame b #:keep-point? #t)
        (if (pair? rest-pts)
            (hash-set! SQUAD-SHIFT-QUEUE-ROUTE-TABLE sq (vector rest-pts frame))
            (hash-remove! SQUAD-SHIFT-QUEUE-ROUTE-TABLE sq))
        (list b)])]
    [else
     (define harass-flank-wp
       (and (hash? nav-meta) (quiet-raid? sv fp nav-meta)
            (let ([fwp (hash-ref nav-meta 'harass-flank-wp #f)])
              (and (pair? fwp) (real? (car fwp)) (real? (cdr fwp))
                   (let* ([scx0 (squad-view-centroid-x sv)]
                          [scy0 (squad-view-centroid-y sv)]
                          [ox0 (squad-record-objective-x sq)]
                          [oy0 (squad-record-objective-y sq)]
                          [fx0 (to-fl (car fwp) ox0)]
                          [fy0 (to-fl (cdr fwp) oy0)])
                     (and (fl> (dist2d scx0 scy0 ox0 oy0) 28.0) ; physics: >28.0t from outer base routes via outer-flank waypoint
                          (fl> (dist2d scx0 scy0 fx0 fy0) 12.0) ; physics: >12.0t before passing flank waypoint
                          ;; The radius grows again after the turn. Never
                          ;; double back once closer to the objective.
                          (fl> (dist2d scx0 scy0 ox0 oy0) (dist2d fx0 fy0 ox0 oy0))
                          (cons fx0 fy0)))))))
     (define tank-standoff-off
       (and fp
            (memq st '(commit stage))
            (not recon-flee-pt)
            (let ([off-us (filter-map (lambda (t) (fp-ally-unit-by-tag fp t)) tags)])
              (and (pair? off-us)
                   (or (compute-tank-siege-line-standoff-pt
                        fp sid st (squad-view-centroid-x sv) (squad-view-centroid-y sv)
                        off-us '() home-x home-y #:point-visible? (lambda (x y) #f))
                       (compute-static-defense-fortress-standoff-pt
                        fp sid st (squad-view-centroid-x sv) (squad-view-centroid-y sv)
                        off-us '() home-x home-y #:nav-meta nav-meta #:offscreen-minimap? #t))))))
     (define base-raw-tx
       (cond
         [recon-flee-pt (car recon-flee-pt)]
         [tank-standoff-off (vector-ref tank-standoff-off 2)]
         [harass-flank-wp (car harass-flank-wp)]
         [(eq? st 'commit) (squad-record-objective-x sq)]
         [else (squad-record-anchor-x sq)]))
     (define base-raw-ty
       (cond
         [recon-flee-pt (cdr recon-flee-pt)]
         [tank-standoff-off (vector-ref tank-standoff-off 3)]
         [harass-flank-wp (cdr harass-flank-wp)]
         [(eq? st 'commit) (squad-record-objective-y sq)]
         [else (squad-record-anchor-y sq)]))
     (define pace-goal-x
       (if (and (eq? sid 'main-army) (memq st '(commit regroup)))
           (squad-record-objective-x sq)
           base-raw-tx))
     (define pace-goal-y
       (if (and (eq? sid 'main-army) (memq st '(commit regroup)))
           (squad-record-objective-y sq)
           base-raw-ty))
     (define convoy-pace-off
       (and (not tank-standoff-off)
            (not urgent-retreat-off?)
            (not cohort-retreat-off?)
            (compute-convoy-anchor-paced-target fp sid st (or all-squad-tags tags) pace-goal-x pace-goal-y home-x home-y
                                                #:nav-meta nav-meta)))
     (define raw-tx0 (if convoy-pace-off (vector-ref convoy-pace-off 0) base-raw-tx))
     (define raw-ty0 (if convoy-pace-off (vector-ref convoy-pace-off 1) base-raw-ty))
     ;; W64-P1-4 & W68-P0-2: Keep off-base/outer-base 'reinforce-staging and wave-muster held 'main-army staging outside <=14.0t enemy weapon range
     (define outer-wave-muster-off?
       (and (memq sid '(main-army home-defense reinforce-staging))
            (memq st '(stage regroup))
            (hash? nav-meta)
            (or (eq? (hash-ref nav-meta 'outer-base-wave-muster-hold? #f) #t)
                (eq? (hash-ref nav-meta 'onbase-tank-sync-muster-hold? #f) #t))))
     (define offbase-reinf-muster-guard?
       (and (eq? sid 'reinforce-staging)
            (memq st '(stage regroup))
            (not urgent-retreat-off?)
            (or outer-wave-muster-off? (not (and fp (fp-enemy-near-th-26? fp))))
            (not (and (hash? nav-meta)
                      (or (eq? (hash-ref nav-meta 'winning-endgame-sweep-active? #f) #t)
                          (eq? (hash-ref nav-meta 'zero-army-endgame-cleanup? #f) #t))))))
     (define offbase-main-drip-muster?
       (and (eq? sid 'main-army)
            (memq st '(stage regroup))
            (hash? nav-meta)
            (or outer-wave-muster-off?
                (and (or (eq? (hash-ref nav-meta 'offbase-drip-feed-muster-hold? #f) #t)
                         (eq? (hash-ref nav-meta 'siege-approach-regroup-hold? #f) #t))
                     (not (and fp (fp-enemy-near-th-26? fp)))))
            (not (and fp
                      (ormap (lambda (t)
                               (define u (fp-ally-unit-by-tag fp t))
                               (and u (eq? (uh-sym u) 'colossus)))
                             tags))))) ; physics: never issue raw forward batch-move on Colossus army under siege/Tempest rear-leash
     (define offbase-muster-point-blank?
       (and fp
            (not outer-wave-muster-off?)
            (fp-active-enemy-combat-within? fp (squad-view-centroid-x sv) (squad-view-centroid-y sv) 9.0))) ; physics: <=9.0t point-blank self-defense
     (define-values (raw-tx raw-ty)
       (cond
         [(or cohort-retreat-off? urgent-retreat-off?)
          (clamp-retreat-outside-siege-rings fp raw-tx0 raw-ty0 home-x home-y)]
         [(and (or offbase-reinf-muster-guard? offbase-main-drip-muster? outer-wave-muster-off?)
               (not offbase-muster-point-blank?)
               fp
               (fp-active-enemy-combat-within? fp raw-tx0 raw-ty0 14.0)) ; physics: <=14.0t enemy weapon range around forward muster
          (let* ([near-ec
                  (for/fold ([best #f] [bd 16.0] #:result best) ; physics: 16.0t nearest enemy combat scan
                            ([ee (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp) raw-tx0 raw-ty0 16.0))])
                    (if (and (not (fp-entry-bldg? ee))
                             (fp-entry-combat? ee)
                             (not (fp-entry-hallucination? ee)))
                        (let ([d0 (dist2d raw-tx0 raw-ty0 (fp-entry-x ee) (fp-entry-y ee))])
                          (if (fl< d0 bd) (values ee d0) (values best bd)))
                        (values best bd)))])
            (if (not near-ec)
                (values raw-tx0 raw-ty0)
                (let* ([ex0 (fp-entry-x near-ec)]
                       [ey0 (fp-entry-y near-ec)]
                       [dx (fl- home-x ex0)]
                       [dy (fl- home-y ey0)]
                       [dd (flmax 1.0 (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))])
                  (values (clamp-playable (fl+ ex0 (fl* 15.5 (fl/ dx dd)))) ; physics: 15.5t safe muster standoff outside 14.0t weapon range
                          (clamp-playable (fl+ ey0 (fl* 15.5 (fl/ dy dd))))))))]
         [else
          (values raw-tx0 raw-ty0)]))
     (define home-def-worker-rush-clamp?
       (and (eq? sid 'home-defense)
            fp
            (or (for/or ([t (in-list (or all-squad-tags tags))])
                  (define u0 (fp-ally-unit-by-tag fp t))
                  (and u0 (memq (uh-sym u0) '(scv probe drone drone-burrowed))))
                (let ([near-es (fp-grid-query-radius (frame-perception-enemy-all-grid fp) home-x home-y 28.0)]) ; physics: 28.0t home worker-rush scan
                  (and (>= (for/sum ([ee (in-list near-es)])
                             (if (memq (fp-entry-sym ee) '(scv probe drone drone-burrowed)) 1 0))
                           4) ; pro-data: >=4 enemy workers rushing home base
                       (not (for/or ([ee (in-list near-es)])
                              (and (not (fp-entry-bldg? ee))
                                   (not (hash-ref MICRO-ENDGAME-NOISE-SYMS (fp-entry-sym ee) #f))
                                   (not (memq (fp-entry-sym ee) '(scv probe drone drone-burrowed)))))))))))
     (define own-bldg-pts-off
       (if (eq? sid 'home-defense) (fp-own-structure-points fp) '()))
     (define th-18t-leash-off?
       (and (eq? sid 'home-defense) (pair? own-bldg-pts-off) (fp-threatened-townhall-18t-leash? fp)))
     (define queens-off?
       (and fp (for/or ([t (in-list tags)])
                 (define u (fp-ally-unit-by-tag fp t))
                 (and u (eq? (uh-sym u) 'queen)))))
     (define queen-spore-off
       (and (eq? sid 'home-defense) queens-off?
            (fp-queen-spore-tether-info fp own-bldg-pts-off home-x home-y)))
     (define screen-off
       (and (not urgent-retreat-off?) (not cohort-retreat-off?)
            (not (eq? st 'retreat)) (not (memv choke-door-tag tags))
            (home-screen-point fp sid (or all-squad-tags tags))))
     (define queen-recall-off
       (and queens-off? (not urgent-retreat-off?) (not cohort-retreat-off?)
            (positive? (fp-enemy-count fp 'reaper))
            (for/and ([t (in-list (or all-squad-tags tags))])
              (define u (fp-ally-unit-by-tag fp t))
              (and u (memq (uh-sym u) '(queen zergling baneling ultralisk broodling))))
            (let ([x (squad-view-centroid-x sv)] [y (squad-view-centroid-y sv)])
              (queen-reaper-recall-point
               sid x y (cliff-reaper-th-hubs fp x y)
               (fp-grid-query-radius (frame-perception-enemy-all-grid fp) x y 28.0))))) ; physics: on-screen local contact radius
     ;; Keep the same leash on and off camera. A worker-only group can
     ;; defend the expansion even while the camera is at the other base.
     (define worker-contact
       (and home-def-worker-rush-clamp? (not urgent-retreat-off?)
            (pair? tags) (pair? (cdr tags))
            (for/and ([t (in-list (or all-squad-tags tags))])
              (define u (fp-ally-unit-by-tag fp t))
              (and u (memq (uh-sym u) '(scv probe drone))))
            (worker-group-contact fp (squad-view-centroid-x sv) (squad-view-centroid-y sv)
                                  home-x home-y)))
     (define leash-x (if worker-contact (car worker-contact) home-x))
     (define leash-y (if worker-contact (cdr worker-contact) home-y))
     (define-values (clamped-tx clamped-ty)
       (cond
         [worker-contact (values leash-x leash-y)]
         [(and home-def-worker-rush-clamp?
               (fl> (dist2d raw-tx raw-ty home-x home-y) 8.4)) ; physics: 8.4t + <=2.1t 3t-grid snap guarantees <=10.5t of home
          (let* ([dxh (fl- raw-tx home-x)]
                 [dyh (fl- raw-ty home-y)]
                 [dh (flmax 1.0 (flsqrt (fl+ (fl* dxh dxh) (fl* dyh dyh))))])
            (values (clamp-playable (fl+ home-x (fl* 8.4 (fl/ dxh dh))))
                    (clamp-playable (fl+ home-y (fl* 8.4 (fl/ dyh dh))))))]
         [screen-off (values (tower-screen-x screen-off) (tower-screen-y screen-off))]
         [queen-recall-off (values (car queen-recall-off) (cdr queen-recall-off))]
         [queen-spore-off
          (clamp-target-to-structure-pts raw-tx raw-ty (car queen-spore-off) 6.8)] ; physics: 6.8t + <=2.12t grid snap <= 9.5t Spore zone
         [th-18t-leash-off?
          (clamp-target-to-structure-pts raw-tx raw-ty own-bldg-pts-off 15.8)] ; physics: 15.8t + <=2.12t grid snap <= 18.0t own structures
         [else
          (values raw-tx raw-ty)]))
     (define detour (ground-retreat-step fp sv nav-meta clamped-tx clamped-ty order-coordinate))
     (define qx0 (if detour (car detour) (order-coordinate clamped-tx)))
     (define qy0 (if detour (cdr detour) (order-coordinate clamped-ty)))
     (define-values (qx qy)
       (if (and home-def-worker-rush-clamp?
                (fl> (dist2d qx0 qy0 leash-x leash-y) 10.5)) ; physics: <=10.5t hard post-quantization TownHall leash
           (values (order-coordinate leash-x) (order-coordinate leash-y))
           (values qx0 qy0)))
     (define recon-already-moving-3.5t?
       (and (eq? sid 'recon-scout)
            fp
            (for/and ([t (in-list tags)])
              (define u0 (fp-ally-unit-by-tag fp t))
              (and u0 (unit-already-moving-within-3.5t? u0 qx qy)))))
     (define state-just-changed?
       (> (squad-record-state-entered-frame sq) (squad-record-last-offscreen-frame sq)))
     (define moved-enough?
       (fl>= (dist2d qx qy
                     (squad-record-last-offscreen-x sq)
                     (squad-record-last-offscreen-y sq))
             OFFSCREEN-MINIMAP-GRID-TILES))
     (define v-off (squad-record-verdict sq))
     (define battery-rally-off?
       (and (eq? sid 'home-defense) (eq? st 'stage) (hash? nav-meta)
            (hash-ref nav-meta 'battery-rally? #f)))
     (define defensive-muster-move-only?
       (and (memq st '(retreat regroup stage))
            (not home-def-worker-rush-clamp?)
            (defensive-muster? sid v-off)))
     (define home-def-enemy-22t?
       (and (eq? sid 'home-defense)
            (not early-wipe-disengage-off?) ; W52-P0-3: early-wipe hard-disengage enforces pure zero-fire batch-move!
            (not cohort-retreat-off?) ; W68-P0-2: clean cohort retreat enforces pure unified batch-move!
            (not outer-wave-muster-off?) ; W68-P0-2: outer-base wave-muster hold regroups via batch-move!
            (not defensive-muster-move-only?)
            fp
            ;; A distant expansion can be outside the main's local scan.
            ;; The worker contact already confirms a melee pack at that hall.
            (or worker-contact
                (pair? (fp-grid-query-radius (frame-perception-enemy-all-grid fp)
                                             home-x home-y 28.0))))) ; physics: home breach radius
     (define all-unarmed-or-pure-caster?
       (and (pair? tags)
            (for/and ([t (in-list tags)])
              (define u (and fp (fp-ally-unit-by-tag fp t)))
              (and u (or (unarmed-caster? u)
                         (memq (uh-sym u)
                               '(medivac warp-prism warp-prism-phasing overlord-transport
                                 high-templar observer observer-siege-mode overseer overseer-siege-mode)))))))
     ;; Clean role separation: only downgrade 'reinforce-staging to passive MOVE if ALL units are fragile casters!
     (define reinforce-holds-sub75-ht?
       (and (eq? sid 'reinforce-staging)
            (pair? tags)
            (for/and ([t (in-list tags)])
              (define u (and fp (fp-ally-unit-by-tag fp t)))
              (and u (or (unarmed-caster? u)
                         (and (eq? (uh-sym u) 'high-templar)
                              (fl< (to-fl (hash-ref u 'energy 0.0) 0.0) 75.0))))))) ; physics: only pure-caster sub-wave forces MOVE
     (define burrowed-mine-melee-off?
       (and fp
            (eq? st 'stage)
            (pair? tags)
            (let-values ([(mc cc)
                          (for/fold ([m 0] [c 0]) ([t (in-list tags)])
                            (define u (fp-ally-unit-by-tag fp t))
                            (cond
                              [(not (hash? u)) (values m c)]
                              [(memq (uh-sym u) MELEE-MINE-CHARGE-GATED-SYMS) (values (+ m 1) (+ c 1))]
                              [else (values m (+ c 1))]))])
              (and (> mc 0)
                   (>= (* 2 mc) (max 1 cc)) ; governor-param: >=50% melee off-screen staging refuses A-move into mines
                   (>= (length (undetected-burrowed-mines-near fp qx qy 12.0)) 2))))) ; physics: >=2 uncovered burrowed mines within 12.0t
     ;; Before the camera arrives, an attack-move stops the raid at the
     ;; first guard. Follow the registry's mineral-line objective until
     ;; a raider can hit a visible worker. Keep the normal minimap cadence.
     (define approaching-miners?
       (and fp (eq? sid 'main-army) (eq? st 'commit)
            (hash? nav-meta)
            (memq sid (hash-ref nav-meta 'harass-worker-priority-sids '()))
            (for/and ([t (in-list tags)])
              (define u (fp-ally-unit-by-tag fp t))
              (and u (memq (uh-sym u) '(hellion adept reaper dark-templar))
                   (let-values ([(ux uy) (uh-xy u qx qy)])
                     (not (raider-in-worker-range? fp (uh-sym u) ux uy
                                                   (squad-record-objective-x sq)
                                                   (squad-record-objective-y sq))))))))
     ;; The centroid can be in empty terrain between distant fights.
     ;; Keep the muster unless the local escort must cross enemy fire.
     (define distant-muster?
       (and (or offbase-reinf-muster-guard? offbase-main-drip-muster?)
            (not offbase-muster-point-blank?)))
     (define movement-required?
       (or all-unarmed-or-pure-caster?
           leave-front?
           queen-recall-off
           (and screen-off (null? (tower-screen-contacts screen-off)))
           approaching-miners?
           reinforce-holds-sub75-ht?
           outer-wave-muster-off?
           defensive-muster-move-only?
           battery-rally-off?
           burrowed-mine-melee-off?
           (and tank-standoff-off #t)
           (and harass-flank-wp #t)
           (and (eq? sid 'reinforce-staging) (< (length tags) 4)) ; pro-data: <4-tag high-supply reinforce dispatches via Move
           (and convoy-pace-off (vector-ref convoy-pace-off 4) (not home-def-enemy-22t?))
           (eq? sid 'recon-scout)
           (and choke-door-tag (= (length tags) 1) (= (car tags) choke-door-tag)
                (not home-def-enemy-22t?))))
     (define local-move-only? (or distant-muster? movement-required?))
     (define move-only-constraint? (or cohort-retreat-off? local-move-only?))
     (define force-pure-move? (or urgent-retreat-off? move-only-constraint?))
     (define winning-sweep-off-active?
       (and (eq? st 'commit)
            (memq sid '(main-army harass-prong-a harass-prong-b))
            (hash? nav-meta)
            (eq? (hash-ref nav-meta 'winning-endgame-sweep-active? #f) #t)))
     (define idle-or-passive-in-commit?
       (and fp
            (or (and cohort-retreat-off?
                     (for/or ([t (in-list tags)])
                       (define u0 (fp-ally-unit-by-tag fp t))
                       (and u0
                            (not (immobile-rooted-siege-unit? u0))
                            (or (not (unit-busy-in-fp? fp t))
                                (not (unit-already-moving-within-3.5t? u0 qx qy)))))) ; physics: keep unified retreating cohort moving cleanly to safe anchor
                (and winning-sweep-off-active?
                     (for/or ([t (in-list tags)])
                       (define u0 (fp-ally-unit-by-tag fp t))
                       (and u0
                            (not (immobile-rooted-siege-unit? u0))
                            (not (unit-busy-in-fp? fp t)))))
                (and (or (eq? st 'commit) home-def-enemy-22t?)
                     (>= (for/sum ([t (in-list tags)])
                           (define u0 (fp-ally-unit-by-tag fp t))
                           (if (or (not (unit-busy-in-fp? fp t))
                                   (and u0
                                        (memv 16 (unit-order-ability-ids-micro u0)) ; physics: SC2 16 MOVE passive in commit/home-breach
                                        (or (not force-pure-move?)
                                            (not (unit-already-moving-within-3.5t? u0 qx qy))))) ; physics: dropped/stale move to wrong waypoint reissues after cadence
                               1 0))
                         (max 1 (quotient (length tags) 2)))) ; governor-param: >=50% idle/passive off-screen commit quorum reissues
                (and (eq? sid 'home-defense)
                     (for/or ([t (in-list tags)])
                       (define u0 (fp-ally-unit-by-tag fp t))
                       (and u0
                            (not (unit-busy-in-fp? fp t))
                            (let-values ([(ux uy) (uh-xy u0 qx qy)])
                              (fl> (dist2d ux uy qx qy) 8.0)))))))) ; physics: > 8.0t idle peeled defender far from breach target
     ;; A minimap batch can miss the wave before its control group is bound.
     ;; Retry the same safe waypoint only if most of the wave is still idle
     ;; outside the registry's arrival radius. Keep the usual cadence and ledger.
     (define (stalled-reinforcements?)
       (and fp offbase-reinf-muster-guard? (not offbase-muster-point-blank?)
            (> (for/sum ([t (in-list tags)])
                 (define u (fp-ally-unit-by-tag fp t))
                 (if (and u (not (immobile-rooted-siege-unit? u))
                          (not (unit-busy-in-fp? fp t))
                          (let-values ([(ux uy) (uh-xy u qx qy)])
                            (fl> (dist2d ux uy qx qy) 9.0))) ; physics: 9t convoy arrival radius
                     1 0))
               (quotient (length tags) 2))))
     (cond
       [(or recon-already-moving-3.5t?
            (and (eq? sid 'harass-prong-a) (not tank-standoff-off)
                 (or harass-flank-wp (and (not force-pure-move?) (raid-destination? sq qx qy)))
                 (following-raid-route? sq sv fp nav-meta tags frame #:moving? harass-flank-wp))
            (not (or state-just-changed? moved-enough? idle-or-passive-in-commit?
                     (stalled-reinforcements?))))
        '()]
       [else
        (define v (squad-record-verdict sq))
        (define active-enemy-at-stage?
          (and (eq? st 'stage)
               fp
               (if (eq? sid 'home-defense)
                   (pair? (fp-grid-query-radius (frame-perception-enemy-all-grid fp) qx qy 28.0)) ; physics: 28.0t home-defense engagement keeps weapons on
                   (fp-active-enemy-combat-within? fp qx qy 18.0)))) ; physics: 18.0t active enemy contact keeps weapons on
        (define raw-kind
          (if (and (not force-pure-move?)
                   (or (eq? st 'commit)
                       home-def-enemy-22t?
                       active-enemy-at-stage?
                       (and (eq? st 'stage)
                            v
                            (fl>= (sim-verdict-trade-ratio v) 1.0)
                            (fl> (dist2d qx qy SC2-DEFAULT-HOME-BASE-X SC2-DEFAULT-HOME-BASE-Y) 45.0)))) ; physics: forward midmap staging uses A-move
              'batch-attack-pos
              'batch-move))
        (define (offscreen-suppress-caster-attack? u)
          (and (hash? u)
               (or (unarmed-caster? u)
                   (eq? (uh-sym u) 'high-templar))))
        (define caster-off-tags
          (if (eq? raw-kind 'batch-attack-pos)
              (filter (lambda (t) (offscreen-suppress-caster-attack? (and fp (fp-ally-unit-by-tag fp t)))) tags)
              '()))
        (define atk-off-tags
          (if (eq? raw-kind 'batch-attack-pos)
              (filter (lambda (t)
                        (define u (and fp (fp-ally-unit-by-tag fp t)))
                        (and (not (offscreen-suppress-caster-attack? u))
                             (not (and (immobile-rooted-siege-unit? u)
                                       (let-values ([(ux uy) (uh-xy u qx qy)])
                                         (fl> (dist2d ux uy qx qy) 13.0)))))) ; physics: >13.0t rooted SiegeTank/Lurker/LibAG no-op strip
                      tags)
              tags))
        (define kind
          (if (and (eq? raw-kind 'batch-attack-pos)
                   (pair? caster-off-tags)
                   (or (null? atk-off-tags)
                       (and (< (length atk-off-tags) 4) (>= total-combat-cnt 8)))) ; pro-data: >=4 FP-8b cohort guard
              'batch-move
              raw-kind))
        (define (offscreen-viper-125e-cast-hold? t)
          (define u (and fp (fp-ally-unit-by-tag fp t)))
          (and (hash? u)
               (eq? (uh-sym u) 'viper)
               (fl>= (to-fl (hash-ref u 'energy 0.0) 0.0) 125.0) ; physics: >=125e Viper ready for PBomb/Abduct+BCloud
               (let-values ([(ux uy) (uh-xy u qx qy)])
                 (caster-ready-spell-window-hold?
                  u ux uy (fp-grid-query-radius (frame-perception-enemy-all-grid fp) ux uy 15.0))))) ; physics: 15.0t cast window scan
        (define eff-tags0
          (if (eq? kind 'batch-attack-pos)
              atk-off-tags
              (if (and (eq? raw-kind 'batch-attack-pos) (null? atk-off-tags) (pair? caster-off-tags))
                  caster-off-tags
                  tags)))
        (define intercept
          (and urgent-retreat-off? (eq? sid 'home-defense)
               (let ([x (squad-view-centroid-x sv)] [y (squad-view-centroid-y sv)])
                 (unopposed-intercept
                  fp (filter-map (lambda (t) (fp-ally-unit-by-tag fp t)) eff-tags0)
                  (fp-grid-query-radius (frame-perception-enemy-all-grid fp) x y 28.0) ; physics: same contact radius as the local squad
                  x y))))
        (define intercept-tags (and intercept (list->seteqv (cdr intercept))))
        (define eff-tags
          (cond
            [(eq? kind 'batch-move)
             (define movers (mobile-point-tags fp eff-tags0))
             (filter (lambda (t)
                       (and (not (and intercept-tags
                                      (or (set-member? intercept-tags t)
                                          (covering-intercept? (fp-ally-unit-by-tag fp t) (car intercept)))))
                            (or cohort-retreat-off? (not (offscreen-viper-125e-cast-hold? t)))
                            (or (not urgent-retreat-off?)
                                (compatible-retreat? ability-st fp t frame qx qy))))
                     movers)]
            [else eff-tags0]))
        (define ab-sym
          (cond
            [(eq? kind 'batch-attack-pos) 'attack]
            [urgent-retreat-off? 'urgent-retreat] ; physics: signals 16f urgent minimap retreat bypass (maps to SC2 16 MOVE)
            [else 'move]))
        (define (escort x y)
          (caster-escort-point fp x y (squad-view-centroid-x sv) (squad-view-centroid-y sv)))
        (define click
          (if (and (eq? kind 'batch-move) (not urgent-retreat-off?) (not cohort-retreat-off?)
                   (or all-unarmed-or-pure-caster? (pair? caster-off-tags)))
              (escort qx qy)
              (cons qx qy)))
        (define selected
          (if early-wipe-disengage-off? eff-tags
              (field-click-tags fp oledger nav-meta sid eff-tags click ally-upgrades
                                #:withdraw? (and urgent-retreat-off? (not local-move-only?)
                                                 (eq? kind 'batch-move))
                                #:rally? (and (eq? sid 'reinforce-staging) (eq? st 'regroup)
                                              (not movement-required?) (not urgent-retreat-off?)
                                              (not cohort-retreat-off?)))))
        ;; A squad-wide retreat can interrupt several independent fights.
        ;; Preserve a favorable contact's orders when the click also
        ;; includes another fight. Explicit disengagement still wins.
        (define click-tags
          (if (and urgent-retreat-off? (or (eq? sid 'main-army) (current-separate-retreats?))
                   (not early-wipe-disengage-off?)
                   (not local-move-only?) (eq? kind 'batch-move))
              (retreat-tags nav-meta sid selected)
              selected))
        (define local-step
          (and click urgent-retreat-off?
               (not local-move-only?) (not early-wipe-disengage-off?)
               (eq? kind 'batch-move)
               (field-retreat-step fp sv nav-meta click-tags clamped-tx clamped-ty)))
        (define firing-wing
          (and (eq? sid 'reinforce-staging) (eq? st 'regroup)
               (eq? kind 'batch-move) (not movement-required?) (not early-wipe-disengage-off?)
               (not urgent-retreat-off?) (not cohort-retreat-off?)
               click (marching-fields fp nav-meta sid click-tags qx qy ally-upgrades
                                     #:muster? distant-muster?)))
        ;; Spend the sole minimap click on endangered units first.
        (define batch
          (cond
            [(and intercept (for/and ([t (in-list eff-tags)])
                              (uh-flying? (fp-ally-unit-by-tag fp t))))
             (tactical-command-batch sid 'control-group #f 'batch-attack-pos 'attack
                                     (cdr intercept) 0
                                     (order-coordinate (fp-entry-x (car intercept)))
                                     (order-coordinate (fp-entry-y (car intercept))) #f)]
            [(and firing-wing
                  (for/and ([t (in-list firing-wing)])
                    (define u (fp-ally-unit-by-tag fp t))
                    (and (memv (hash-ref u 'order-ability-id 0) '(16 3794)) ; physics: Move
                         (not (unit-already-moving-within-3.5t? u qx qy))
                         (eq? (screen-action fp u qx qy ally-upgrades) 'wait))))
             (tactical-command-batch sid 'control-group #f 'batch-hold 'hold-position
                                     firing-wing 0 #f #f #f)]
            [firing-wing
             (tactical-command-batch sid 'control-group #f 'batch-attack-pos 'attack
                                     firing-wing 0 qx qy #f)]
            ;; A retreat inherited from another contact should still let an
            ;; idle wing return fire along its route to the shared anchor.
            [(and (eq? sid 'reinforce-staging) (memq st '(regroup retreat))
                  (eq? kind 'batch-move) (not move-only-constraint?) (not early-wipe-disengage-off?)
                  click (pair? click-tags)
                  (regroup-fire? fp nav-meta sid click-tags qx qy ally-upgrades
                                 #:departing? #t #:require-other? urgent-retreat-off?))
             (tactical-command-batch sid 'control-group #f 'batch-attack-pos 'attack
                                     click-tags 0 qx qy #f)]
            [else
             (and click (pair? click-tags)
                  (let* ([point (or local-step click)]
                         [moving (if urgent-retreat-off?
                                     (artillery-retreat-tags fp sv click-tags (car point) (cdr point))
                                     click-tags)])
                    (tactical-command-batch sid 'control-group #f kind ab-sym moving 0
                                            (car point) (cdr point) #f)))]))
        (cond
          [(or (not batch)
               (straggler-batch-suppressed? fp sid (tactical-command-batch-kind batch)
                                            (tactical-command-batch-unit-tags batch) total-combat-cnt
                                            #:dist-to-main dist-to-main
                                            #:retreat? urgent-retreat-off?)
               (batch-redundant-in-ledger? oledger fp batch frame))
           '()]
          [else
           ;; Hold uses a hotkey, so the last minimap click stays valid.
           (unless (eq? (tactical-command-batch-kind batch) 'batch-hold)
             (reserve-click! sq frame batch))
           ;; Queue 1..2 distinct shift-queued follow-up waypoints (queue? = #t on T+4f, T+8f) for recon-scout / harass-prong-a!
           (when (and (memq sid '(recon-scout harass-prong-a))
                      (eq? kind 'batch-move)
                      (not recon-flee-pt)
                      (not tank-standoff-off)
                      (not urgent-retreat-off?)
                      (hash? nav-meta))
             (cond
               [harass-flank-wp
                (hash-set! SQUAD-SHIFT-QUEUE-ROUTE-TABLE sq
                           (vector (list (raid-attack (squad-record-objective-x sq)
                                                      (squad-record-objective-y sq)
                                                      (for/hasheqv ([t (in-list eff-tags)]) (values t #t))))
                                   frame))]
               [else
                (define raw-wpts
                  (if (eq? sid 'recon-scout)
                      (hash-ref nav-meta 'recon-ring-pts '())
                      (hash-ref nav-meta 'harass-alt-pts '())))
                (define follow-ups
                  (let loop-q ([cands (if (list? raw-wpts) raw-wpts '())] [acc '()])
                    (cond
                      [(or (null? cands) (>= (length acc) 2)) (reverse acc)] ; pro-data: 2..3 total waypoint shift-queue path
                      [else
                       (define cp (car cands))
                       (if (and (pair? cp) (real? (car cp)) (real? (cdr cp))
                                (fl> (dist2d (to-fl (car cp) qx) (to-fl (cdr cp) qy) qx qy) 6.0) ; physics: >6.0t distinct waypoint
                                (for/and ([ap (in-list acc)])
                                  (fl> (dist2d (to-fl (car cp) qx) (to-fl (cdr cp) qy) (car ap) (cdr ap)) 6.0)))
                           (loop-q (cdr cands) (cons (cons (to-fl (car cp) qx) (to-fl (cdr cp) qy)) acc))
                           (loop-q (cdr cands) acc))])))
                (when (pair? follow-ups)
                  (hash-set! SQUAD-SHIFT-QUEUE-ROUTE-TABLE sq (vector follow-ups frame)))]))
           (define escort-b
             (and (eq? kind 'batch-attack-pos)
                  (pair? caster-off-tags)
                  (> rem-offscreen 1)
                  (let* ([dxh (fl- home-x qx)] [dyh (fl- home-y qy)]
                         [dh (flmax 1.0 (flsqrt (fl+ (fl* dxh dxh) (fl* dyh dyh))))]
                         [cqx (order-coordinate (fl+ qx (fl* 3.0 (fl/ dxh dh))))] ; physics: 3.0t rear escort pocket
                         [cqy (order-coordinate (fl+ qy (fl* 3.0 (fl/ dyh dh))))]
                         [pt (escort cqx cqy)]
                         [cb (and pt (tactical-command-batch sid 'control-group #f 'batch-move 'move
                                                            caster-off-tags 0 (car pt) (cdr pt) #f))])
                    (and cb (not (batch-redundant-in-ledger? oledger fp cb frame)) cb))))
           (if escort-b (list batch escort-b) (list batch))])])]))

(define (cliff-reaper-th-hubs fp scx scy)
  (define seen (make-hasheqv))
  (define ag (frame-perception-ally-all-grid fp))
  (for/fold ([acc '()] #:result (reverse acc))
            ([th (in-list (append (frame-perception-ally-completed-ths fp)
                                  (frame-perception-ally-ths fp)))])
    (define bh (if (fp-entry? th) (fp-entry-unit th) th))
    (define tid (if (hash? bh) (uh-tag bh) 0))
    (cond
      [(or (not (hash? bh)) (and (> tid 0) (hash-has-key? seen tid))) acc]
      [else
       (when (> tid 0) (hash-set! seen tid #t))
       (define-values (bx by) (uh-xy bh scx scy))
       (define bz (let ([zv (hash-ref bh 'z #f)]) (and (real? zv) (to-fl zv 8.0))))
       (define-values (wsx wsy wcnt)
         (for/fold ([sx 0.0] [sy 0.0] [cnt 0])
                   ([ae (in-list (fp-grid-query-radius ag bx by 11.0))]) ; physics: 11.0t base mineral-line radius
           (define wz (hash-ref (fp-entry-unit ae) 'z #f))
           (if (and (memq (fp-entry-sym ae) '(scv probe drone drone-burrowed))
                    (or (not bz) (not (real? wz)) (fl< (flabs (fl- (to-fl wz 8.0) bz)) 0.45))) ; physics: <0.45z same elevation
               (values (fl+ sx (fp-entry-x ae)) (fl+ sy (fp-entry-y ae)) (+ cnt 1))
               (values sx sy cnt))))
       (define mcx (if (> wcnt 0) (fl/ wsx (exact->inexact wcnt)) bx))
       (define mcy (if (> wcnt 0) (fl/ wsy (exact->inexact wcnt)) by))
       (cons (vector bx by bz mcx mcy) acc)])))

(define (defending-near-hall? sid scx scy th-hubs)
  (and (pair? th-hubs)
       (or (eq? sid 'home-defense)
           (for/or ([h (in-list th-hubs)])
             (fl<= (dist2d scx scy (vector-ref h 0) (vector-ref h 1)) HOME-DEFENSE-RADIUS-TILES))))) ; physics: <=38.0t home/natural defense zone

(define REAPER-BASE-PERIMETER 13.5) ; physics: melee screen around the hall and mineral line
(define QUEEN-REAPER-REACH
  (+ (hash-ref (sc2-unit-combat-stats 'queen) 'ground-range)
     (unit-collision-radius 'queen) (unit-collision-radius 'reaper)))

(define (reaper-near-hub? e hubs radius)
  (define x (fp-entry-x e))
  (define y (fp-entry-y e))
  (for/or ([h (in-list hubs)])
    (or (fl<= (dist2d x y (vector-ref h 0) (vector-ref h 1)) radius)
        (fl<= (dist2d x y (vector-ref h 3) (vector-ref h 4)) radius))))

;; After the Reapers leave both bases, a minimap attack would pull the
;; whole group out. On camera we can still take shots without advancing.
(define (queen-reaper-recall-point sid scx scy th-hubs enemies)
  (and (pair? enemies)
       (memq sid '(home-defense main-army reinforce-staging))
       (defending-near-hall? sid scx scy th-hubs)
       (for/and ([ee (in-list enemies)])
         (and (eq? (fp-entry-sym ee) 'reaper)
              (not (reaper-near-hub? ee th-hubs REAPER-BASE-PERIMETER))))
       (let ([h (argmin (lambda (h) (dist2d scx scy (vector-ref h 0) (vector-ref h 1))) th-hubs)])
         (cons (vector-ref h 0) (vector-ref h 1)))))

(define (queen-can-fire-now? u target)
  (and (eq? (uh-sym u) 'queen)
       (fl<= (uh-weapon-cooldown-frames u) READY-COOLDOWN-MAX-FRAMES)
       (let-values ([(x y) (uh-xy u SC2-DEFAULT-HOME-BASE-X SC2-DEFAULT-HOME-BASE-Y)])
         (fl<= (dist2d x y (fp-entry-x target) (fp-entry-y target)) QUEEN-REAPER-REACH))))

;; Share a reachable target. The radius around the hall alone cannot
;; tell whether the Queen herself must walk into the pack to shoot.
(define (queen-perimeter-target units enemies hubs)
  (define queens (filter (lambda (u) (eq? (uh-sym u) 'queen)) units))
  (define limit (fl+ REAPER-BASE-PERIMETER QUEEN-REAPER-REACH))
  (for/fold ([best #f] [most 0] #:result best)
            ([e (in-list enemies)] #:when (reaper-near-hub? e hubs limit))
    (define shots (count (lambda (u) (queen-can-fire-now? u e)) queens))
    ;; Prefer an injured Reaper only when it costs no ready shots.
    (if (or (> shots most)
            (and best (= shots most)
                 (< (fp-unit-total-hp (fp-entry-unit e))
                    (fp-unit-total-hp (fp-entry-unit best)))))
        (values e shots)
        (values best most))))

(define (resolve-cliff-reaper-melee-guard fp sid scx scy vis-units real-enemy-entries)
  (define nu (length vis-units))
  (define any-fly-c? (for/or ([u (in-list vis-units)]) (uh-flying? u)))
  (define mcnt
    (for/sum ([u (in-list vis-units)])
      (if (memq (uh-sym u) '(zergling zealot baneling ultralisk dark-templar broodling)) 1 0)))
  (define qcnt
    (for/sum ([u (in-list vis-units)])
      (if (eq? (uh-sym u) 'queen) 1 0)))
  (define non-q-nu (max 1 (- nu qcnt)))
  (define th-hubs (cliff-reaper-th-hubs fp scx scy))
  (define combat-es
    (filter (lambda (ee)
              (and (not (fp-entry-bldg? ee))
                   (not (memq (fp-entry-sym ee) '(scv probe drone drone-burrowed)))))
            real-enemy-entries))
  (define reapers (filter (lambda (ee) (eq? (fp-entry-sym ee) 'reaper)) combat-es))
  (define rcnt (length reapers))
  (define local-r-val (fl* (exact->inexact rcnt) 100.0)) ; physics: Reaper unit value 100
  (define local-e-val
    (for/fold ([sv 0.0]) ([ee (in-list combat-es)])
      (fl+ sv (flmax 25.0 (sim-unit-profile-value (lookup-sim-unit-profile (fp-entry-sym ee)))))))
  (define-values (g-rcnt g-rval g-eval)
    (for/fold ([rc 0] [rv 0.0] [ev 0.0]) ([ee (in-list (frame-perception-enemy-combat-units fp))])
      (define esym (if (fp-entry? ee) (fp-entry-sym ee) (uh-sym ee)))
      (define uv (flmax 25.0 (sim-unit-profile-value (lookup-sim-unit-profile esym))))
      (values (if (eq? esym 'reaper) (+ rc 1) rc)
              (if (eq? esym 'reaper) (fl+ rv uv) rv)
              (fl+ ev uv))))
  (define mzs (filter real? (map (lambda (u) (hash-ref u 'z #f)) vis-units)))
  (define mz (and (pair? mzs) (fl/ (for/fold ([s 0.0]) ([z (in-list mzs)]) (fl+ s (to-fl z 8.0))) (exact->inexact (length mzs)))))
  (define rzs (filter real? (map (lambda (re) (hash-ref (fp-entry-unit re) 'z #f)) reapers)))
  (define rz-mean (and (pair? rzs) (fl/ (for/fold ([s 0.0]) ([z (in-list rzs)]) (fl+ s (to-fl z 8.0))) (exact->inexact (length rzs)))))
  (define lone-offset? (and (= rcnt 1) (= (length combat-es) 1) mz rz-mean (fl>= (flabs (fl- rz-mean mz)) 0.45))) ; physics: check any lone height offset against the base before pursuit
  (define defending-home-nat? (defending-near-hall? sid scx scy th-hubs))
  (define reaper-dom?
    (and (>= mcnt 1) (not any-fly-c?) (> rcnt 0) defending-home-nat?
         (fl>= (fl/ (exact->inexact mcnt) (exact->inexact non-q-nu)) 0.55) ; pro-data: >=0.55 melee squad share
         (or (and (>= rcnt 2) (fl>= local-r-val (fl* 0.60 (flmax 1.0 local-e-val)))) ; pro-data: >=2 Reapers & >=0.60 enemy val
             (and (>= g-rcnt 2) (fl>= g-rval (fl* 0.60 (flmax 1.0 g-eval)))
                  (fl>= local-r-val (fl* 0.60 (flmax 1.0 local-e-val))))
             lone-offset?)))
  (define recall
    (and (positive? qcnt) (= nu (+ qcnt mcnt))
         (queen-reaper-recall-point sid scx scy th-hubs real-enemy-entries)))
  (cond
    [recall
     (define shot (queen-perimeter-target vis-units real-enemy-entries th-hubs))
     (values (if shot (list shot) '()) recall #f shot)]
    [(not reaper-dom?)
     (values real-enemy-entries #f #f #f)]
    [else
     (define engageable-es
       (filter
        (lambda (ee)
          (define uh (fp-entry-unit ee))
          (define ez0 (let ([zv (and (hash? uh) (hash-ref uh 'z #f))]) (and (real? zv) (to-fl zv 8.0))))
          (cond
            [(eq? (fp-entry-sym ee) 'reaper)
             (define rx (fp-entry-x ee))
             (define ry (fp-entry-y ee))
             (for/or ([h (in-list th-hubs)])
               (define bx (vector-ref h 0)) (define by (vector-ref h 1)) (define bz (vector-ref h 2))
               (define mcx (vector-ref h 3)) (define mcy (vector-ref h 4))
               (and (if (and ez0 bz)
                        (reaper-on-base-level? ez0 bz)
                        (or (not (and ez0 mz)) (reaper-on-base-level? ez0 mz)))
                    (fl<= (flmin (dist2d rx ry bx by) (dist2d rx ry mcx mcy)) REAPER-BASE-PERIMETER)))] ; physics: <=13.5t same-elevation plateau breach
            [else
             (and (or (fp-entry-air? ee) (not (and ez0 mz)) (fl< (flabs (fl- ez0 mz)) 0.45))
                  (for/or ([h (in-list th-hubs)])
                    (fl<= (dist2d (fp-entry-x ee) (fp-entry-y ee) (vector-ref h 0) (vector-ref h 1)) 9.0)))]))
        real-enemy-entries))
     (if (pair? engageable-es)
         (values engageable-es #f #t #f)
         (let* ([rcx (fl/ (for/fold ([s 0.0]) ([re (in-list reapers)]) (fl+ s (fp-entry-x re))) (exact->inexact rcnt))]
                [rcy (fl/ (for/fold ([s 0.0]) ([re (in-list reapers)]) (fl+ s (fp-entry-y re))) (exact->inexact rcnt))]
                [near-h (filter (lambda (h) (fl<= (dist2d scx scy (vector-ref h 0) (vector-ref h 1)) 32.0)) th-hubs)]
                [h* (argmin (lambda (h) (dist2d rcx rcy (vector-ref h 0) (vector-ref h 1)))
                            (if (pair? near-h) near-h th-hubs))]
                [bx (vector-ref h* 0)] [by (vector-ref h* 1)]
                [mcx (vector-ref h* 3)] [mcy (vector-ref h* 4)]
                [gx (fl* 0.5 (fl+ bx mcx))] [gy (fl* 0.5 (fl+ by mcy))]
                [vx (fl- rcx gx)] [vy (fl- rcy gy)]
                [vd (flmax 1.0 (flsqrt (fl+ (fl* vx vx) (fl* vy vy))))]
                [step-o (flmin 3.5 (flmax 0.0 (fl- vd 4.0)))]) ; physics: <=9.0t TownHall/mineral-line perimeter hold
           (values (if (> (- nu mcnt) 0) real-enemy-entries '())
                   (cons (clamp-playable (fl+ gx (fl* step-o (fl/ vx vd))))
                         (clamp-playable (fl+ gy (fl* step-o (fl/ vy vd)))))
                   #f #f)))]))

(define (neutral-destructible-rock-hash? u)
  (and (hash? u)
       (> (uh-tag u) 0)
       (fl> (to-fl (or (hash-ref u 'hp #f) (hash-ref u 'health 100.0)) 100.0) 0.0)
       (let ([id (or (hash-ref u 'unit-type-id #f) (hash-ref u 'unit_type #f)
                     (hash-ref u 'unit-type 0))])
         (eq? (neutral-obstacle-kind (if (exact-integer? id) id 0) (uh-sym u)
                                     (eq? (hash-ref u 'destructible? #f) #t))
              'blocker))))

(define (select-idle-staging-destructible-rock fp scx scy obj-x obj-y budget neutral-units expansion-centers)
  (define cands
    (append
     (filter neutral-destructible-rock-hash? (if (list? neutral-units) neutral-units '()))
     (if (not (frame-perception? fp))
         '()
         (let* ([eg (frame-perception-enemy-all-grid fp)]
                [ev (spatial-grid-entries eg)])
           (for/fold ([acc '()]) ([i (in-range (spatial-grid-count eg))])
             (define eu (fp-entry-unit (vector-ref ev i)))
             (if (and (hash? eu)
                      (or (eqv? (hash-ref eu 'alliance #f) 3) (eq? (hash-ref eu 'alliance #f) 'neutral)
                          (eq? (hash-ref eu 'destructible? #f) #t))
                      (neutral-destructible-rock-hash? eu))
                 (cons eu acc)
                 acc))))))
  (cond
    [(null? cands) #f]
    [else
     (define owned-pads
       (if (not (frame-perception? fp))
           '()
           (for/fold ([acc '()]) ([th (in-list (append (frame-perception-ally-ths fp)
                                                       (frame-perception-ally-completed-ths fp)
                                                       (frame-perception-enemy-ths fp)))])
             (define bh (if (fp-entry? th) (fp-entry-unit th) th))
             (if (hash? bh)
                 (let-values ([(bx by) (uh-xy bh 0.0 0.0)]) (cons (cons bx by) acc))
                 acc))))
     (define unowned-pads
       (for/fold ([acc '()]) ([p (in-list (if (list? expansion-centers) expansion-centers '()))])
         (define px (cond [(pair? p) (to-fl (car p) -1.0)] [(hash? p) (to-fl (hash-ref p 'x -1.0) -1.0)] [else -1.0]))
         (define py (cond [(pair? p) (to-fl (cdr p) -1.0)] [(hash? p) (to-fl (hash-ref p 'y -1.0) -1.0)] [else -1.0]))
         (if (and (fl>= px 0.0) (fl>= py 0.0)
                  (not (for/or ([op (in-list owned-pads)]) (fl<= (dist2d px py (car op) (cdr op)) 4.5)))) ; physics: 4.5t owned TH pad
             (cons (cons px py) acc)
             acc)))
     (define adx (fl- obj-x scx))
     (define ady (fl- obj-y scy))
     (define ad (flmax 1.0 (flsqrt (fl+ (fl* adx adx) (fl* ady ady)))))
     (define aux (fl/ adx ad))
     (define auy (fl/ ady ad))
     (define-values (best-r _bd)
       (for/fold ([br #f] [bd 999.0]) ([ru (in-list cands)])
         (define-values (rx ry) (uh-xy ru scx scy))
         (define d-sq (dist2d scx scy rx ry))
         (define near-unowned-pad?
           (for/or ([up (in-list unowned-pads)])
             (fl<= (dist2d rx ry (car up) (cdr up)) 7.5))) ; physics: <=7.5t expansion-pad rock blocker
         (define along-approach?
           (and (fl<= d-sq 14.0) ; physics: <=14.0t staging approach rock clearance
                (fl>= (fl+ (fl* (fl- rx scx) aux) (fl* (fl- ry scy) auy)) -1.0)))
         (if (and (or (not budget) (point-in-budget-viewport? budget rx ry))
                  (or near-unowned-pad? along-approach?)
                  (fl< d-sq bd))
             (values (vector (uh-tag ru) rx ry) d-sq)
             (values br bd))))
     best-r]))

;; Live neutral records include mineral-contents even on geysers and
;; rocks. Only a positive amount identifies a usable mineral patch.
(define (live-mineral-patch? u)
  (define amount (or (hash-ref u 'mineral-contents #f) (hash-ref u 'minerals #f)))
  (and (real? amount) (positive? amount)))

(define (select-mineral-walk-drill-patch neutral-units budget thx thy ex ey
                                         #:own-main-nat-pts [own-main-nat-pts #f]
                                         #:enemy-th-pts [enemy-th-pts '()])
  (define eff-own-pts
    (if (and (list? own-main-nat-pts) (pair? own-main-nat-pts))
        own-main-nat-pts
        (list (cons thx thy))))
  (define eff-enemy-pts (if (list? enemy-th-pts) enemy-th-pts '()))
  (for/fold ([best #f] [best-sc -1e9] #:result best) ; physics: -1e9 score floor
            ([nu (in-list (if (list? neutral-units) neutral-units '()))] #:when (hash? nu))
    (define mid (uh-tag nu))
    (if (not (and (> mid 0) (live-mineral-patch? nu)))
        (values best best-sc)
        (let-values ([(mx my) (uh-xy nu thx thy)])
          (define d-th (dist2d mx my thx thy))
          (define near-own-main-nat?
            (for/or ([op (in-list eff-own-pts)])
              (and (pair? op) (real? (car op)) (real? (cdr op))
                   (fl<= (dist2d mx my (to-fl (car op) thx) (to-fl (cdr op) thy)) 13.5)))) ; physics: <=13.5t own Main/Nat TH mineral radius
          (define clear-of-enemy-ths?
            (for/and ([ep (in-list eff-enemy-pts)])
              (or (not (and (pair? ep) (real? (car ep)) (real? (cdr ep))))
                  (fl> (dist2d mx my (to-fl (car ep) -999.0) (to-fl (cdr ep) -999.0)) 19.5)))) ; physics: >19.5t clear of any enemy TownHall (FP-4a)
          (if (and (fl<= d-th 13.5) ; physics: <=13.5t owned mineral-line radius
                   near-own-main-nat?
                   clear-of-enemy-ths?
                   (or (not budget) (point-in-budget-viewport? budget mx my)))
              (let ([sc (fl- (dist2d mx my ex ey) (fl* 0.30 d-th))]) ; governor-param: 0.30 TH proximity weight
                (if (fl> sc best-sc) (values (vector mid mx my) sc) (values best best-sc)))
              (values best best-sc))))))

(define WORKER-SURROUND-RADIUS 4.5) ; physics: immediate melee surround radius in tiles

(define (melee-pack-at? focus-ee gnd-es budget)
  (define (raider? ee) (memq (fp-entry-sym ee) '(zergling zealot)))
  (and (raider? focus-ee)
       (for/or ([ee (in-list gnd-es)])
         (and (not (= (fp-entry-tag ee) (fp-entry-tag focus-ee)))
              (raider? ee)
              (point-in-budget-viewport? budget (fp-entry-x ee) (fp-entry-y ee))
              (fl<= (dist2d (fp-entry-x focus-ee) (fp-entry-y focus-ee)
                            (fp-entry-x ee) (fp-entry-y ee))
                    WORKER-SURROUND-RADIUS)))))

(define (select-sticky-worker-rush-enemy sq frame budget wcx wcy gnd-es [thx wcx] [thy wcy] [thz #f])
  (define (ee-ehp ee)
    (define uh (fp-entry-unit ee))
    (define ep (lookup-sim-unit-profile (fp-entry-sym ee)))
    (fp-unit-total-hp uh (sim-unit-profile-max-hp ep) (sim-unit-profile-max-shield ep)))
  (define (same-main-plateau? ee)
    (define uh (fp-entry-unit ee))
    (define ez (and (hash? uh) (let ([zv (hash-ref uh 'z #f)]) (and (real? zv) (to-fl zv 8.0)))))
    (and (real? thz)
         (real? ez)
         (fl< (flabs (fl- ez (to-fl thz 8.0))) 0.45))) ; physics: |ee_z - th_z| < 0.45 same high-ground plateau
  (define leashed-es
    (filter (lambda (ee)
              (define max-leash
                (if (same-main-plateau? ee)
                    15.5  ; physics: <=15.5t same-plateau ramp-crest focus leash
                    13.0)) ; physics: <=13.0t TownHall leash when elevation differs or is lower
              (fl<= (dist2d thx thy (fp-entry-x ee) (fp-entry-y ee)) max-leash))
            gnd-es))
  (define prev-rec (hash-ref SQUAD-WORKER-RUSH-STICKY-TABLE sq #f))
  (define sticky-ee
    (and (vector? prev-rec)
         (< (- frame (vector-ref prev-rec 1)) 24) ; pro-data: >=24f sticky target prevents Probe shield regen
         (for/or ([ee (in-list leashed-es)])
           (and (= (fp-entry-tag ee) (vector-ref prev-rec 0))
                (point-in-budget-viewport? budget (fp-entry-x ee) (fp-entry-y ee))
                (fl<= (dist2d wcx wcy (fp-entry-x ee) (fp-entry-y ee)) 5.5) ; physics: 5.5t sticky plateau melee chase leash
                ee))))
  (define vis-leashed-es
    (filter (lambda (ee) (point-in-budget-viewport? budget (fp-entry-x ee) (fp-entry-y ee)))
            leashed-es))
  (define close-cands
    (filter (lambda (ee)
              (fl<= (dist2d wcx wcy (fp-entry-x ee) (fp-entry-y ee)) WORKER-SURROUND-RADIUS))
            vis-leashed-es))
  (define cand-pool (if (pair? close-cands) close-cands vis-leashed-es))
  (define focus-ee
    (or sticky-ee
        (and (pair? cand-pool)
             (argmin (lambda (ee)
                       (fl+ (ee-ehp ee)
                            (fl- (fl* 6.0 (dist2d wcx wcy (fp-entry-x ee) (fp-entry-y ee))) ; governor-param: 6.0 EHP/tile weight
                                 (if (and (vector? prev-rec) (= (fp-entry-tag ee) (vector-ref prev-rec 0)))
                                     8.0 0.0)))) ; governor-param: 8.0 repeat-target continuity bonus
                     cand-pool))))
  (when focus-ee
    (hash-set! SQUAD-WORKER-RUSH-STICKY-TABLE sq
               (vector (fp-entry-tag focus-ee) (if sticky-ee (vector-ref prev-rec 1) frame))))
  focus-ee)

(define (step-pulled-worker-melee-defense!
         sq sid fp budget frame rem-units enemy-entries ex ey home-x home-y ally-upgrades
         neutral-units try-emit! try-emit-point! rem-fn
         #:nat-x [nat-x home-x]
         #:nat-y [nat-y home-y]
         #:known-enemy-pts [known-enemy-pts '()])
  (define post
    (and (eq? sid 'home-defense) (pair? rem-units) (positive? (rem-fn))
         (ormap (lambda (u) (memq (uh-sym u) '(zergling zealot marine))) rem-units)
         (worker-rush-guard-post fp enemy-entries neutral-units)))
  (define-values (guards active)
    (if post
        (partition
         (lambda (u)
           (define-values (ux uy) (uh-xy u (guard-post-x post) (guard-post-y post)))
           (define d (dist2d ux uy (guard-post-x post) (guard-post-y post)))
           (and (memq (uh-sym u) '(zergling zealot marine))
                (< d 22.0))) ; physics: local worker defense perimeter
         rem-units)
        (values '() rem-units)))
  (define-values (holding returning)
    (if (and post (not (guard-post-clear? post)))
        (partition (lambda (u) (in-mining-pocket? post u)) guards)
        (values '() guards)))
  ;; Move breaks pursuit. While the wave stays outside, exclude even
  ;; guards that have returned from the general focus-fire pass.
  (when (pair? returning)
    (define recall
      (for/list ([u (in-list returning)]
                 #:do [(define-values (ux uy) (uh-xy u (guard-post-x post) (guard-post-y post)))]
                 #:when (or (> (dist2d ux uy (guard-post-x post) (guard-post-y post))
                               4.5) ; physics: town hall footprint and melee reach
                            (eqv? (hash-ref u 'order-ability-id 0) 23)))
        (uh-tag u)))
    (when (pair? recall)
      (try-emit-point! 'batch-move 'move recall (guard-post-x post) (guard-post-y post))))
  ;; Keep the local escort off the general focus target. A unit order
  ;; would follow the next wounded worker away from the mineral line.
  (define local-enemies
    (if post
        (filter (lambda (e) (in-mining-pocket? post (fp-entry-unit e))) enemy-entries)
        enemy-entries))
  (when (and (pair? holding) (pair? local-enemies) (positive? (rem-fn)))
    (define target
      (argmin (lambda (e)
                (dist2d (guard-post-x post) (guard-post-y post) (fp-entry-x e) (fp-entry-y e)))
              local-enemies))
    (try-emit-point! 'batch-attack-pos 'attack (map uh-tag holding)
                     (fp-entry-x target) (fp-entry-y target)))
  (define-values (pulled-ws non-ws)
    (partition (lambda (u) (memq (uh-sym u) '(scv probe drone))) active))
  (cond
    [(null? pulled-ws) active]
    [else
     (define th-pts
       (let ([ths (for/fold ([acc '()]) ([th (in-list (append (frame-perception-ally-completed-ths fp)
                                                              (frame-perception-ally-ths fp)))])
                    (define bh (if (fp-entry? th) (fp-entry-unit th) th))
                    (if (hash? bh)
                        (let-values ([(bx by) (uh-xy bh home-x home-y)])
                          (define bz (let ([zv (hash-ref bh 'z #f)]) (and (real? zv) (to-fl zv 8.0))))
                          (cons (vector bx by bz) acc))
                        acc))])
         (if (pair? ths) ths (list (vector home-x home-y #f)))))
     (define wn (exact->inexact (length pulled-ws)))
     (define-values (wsx wsy)
       (for/fold ([sx 0.0] [sy 0.0]) ([u (in-list pulled-ws)])
         (let-values ([(ux uy) (uh-xy u home-x home-y)]) (values (fl+ sx ux) (fl+ sy uy)))))
     (define wcx (fl/ wsx wn))
     (define wcy (fl/ wsy wn))
     (define near-th (argmin (lambda (p) (dist2d wcx wcy (vector-ref p 0) (vector-ref p 1))) th-pts))
     (define thx (vector-ref near-th 0))
     (define thy (vector-ref near-th 1))
     (define thz (vector-ref near-th 2))
     (cond
       [(fl> (dist2d wcx wcy thx thy) 22.0) rem-units] ; physics: <=22.0t owned TownHall worker-defense perimeter
       [else
        (define (w-ehp u) (fp-unit-total-hp u 40.0)) ; physics: default worker HP
        ;; The squad has its own enemy view, including effects omitted
        ;; from the pull. Exclude them before grouping and sticky focus.
        (define gnd-es
          (filter (lambda (ee)
                    (and (not (fp-entry-air? ee)) (not (fp-entry-bldg? ee))
                         (not (fp-entry-hallucination? ee))
                         (sc2-enemy-unit-targetable? (fp-entry-sym ee))))
                  local-enemies))
        (define pure-wr-drone-surround?
          (and (pair? gnd-es)
               (andmap (lambda (u) (eq? (uh-sym u) 'drone)) pulled-ws)
               (andmap (lambda (ee) (memq (fp-entry-sym ee) '(probe scv drone))) gnd-es)))
        (define crit-ehp-floor (if pure-wr-drone-surround? 10.5 16.0)) ; physics: W62-P0-1A <=10 HP pure-WR Drone surround floor vs <16.0 EHP general 3-hit floor
        (define-values (raw-crit raw-healthy)
          (partition (lambda (u) (fl< (w-ehp u) crit-ehp-floor)) pulled-ws))
        (define max-crit (if (>= (length pulled-ws) 4) (max 0 (- (length pulled-ws) 4)) (quotient (length pulled-ws) 2))) ; pro-data: >=4 defender floor
        (define sorted-crit (sort raw-crit fl< #:key w-ehp))
        (define crit-ws (take sorted-crit (min max-crit (length sorted-crit))))
        (define healthy-ws (append raw-healthy (drop sorted-crit (min max-crit (length sorted-crit)))))
        ;; The first Marine, Zealot or Zergling can join while a worker
        ;; pack still surrounds the base. Keep the miners on the occupied
        ;; point and let the combat units choose their own target.
        (define pack
          (and (eq? sid 'home-defense)
               (pair? healthy-ws) (pair? (cdr healthy-ws))
               (>= (length gnd-es) 3) ; physics: worker group, not a scout pair
               (andmap fp-entry-true-worker? gnd-es)
               (fp-grid-ormap-within
                (frame-perception-ally-ground-grid fp) thx thy SC2-BASE-RESOURCE-RADIUS
                (lambda (e _)
                  (and (fp-entry-combat? e)
                       (not (fp-entry-true-worker? e))
                       (not (fp-entry-hallucination? e))
                       (sc2-unit-can-attack-ground? (fp-entry-sym e))))
                #:include-bldgs? #f)
               (let ([visible
                      (for/list ([e (in-list gnd-es)]
                                 #:when (and (not (fp-entry-hallucination? e))
                                             (point-in-budget-viewport? budget (fp-entry-x e) (fp-entry-y e))
                                             (fl<= (dist2d thx thy (fp-entry-x e) (fp-entry-y e))
                                                   SC2-BASE-RESOURCE-RADIUS)))
                        (fp-entry-unit e))])
                 (or (worker-rush-melee fp visible healthy-ws wcx wcy)
                     (worker-rush-contact fp visible)))))
        ;; Keep directed focus on approach. Switch only when the pull
        ;; has actually reached the group.
        (define contact
          (and pack
               (for/or ([u (in-list healthy-ws)])
                 (define-values (ux uy) (uh-xy u thx thy))
                 (fl<= (dist2d ux uy (hash-ref pack 'x) (hash-ref pack 'y))
                       2.25)) ; physics: same three worker diameters as worker-rush-contact
               pack))
        (define merge-non-ws? (and (not contact) (pair? non-ws) (< (length non-ws) 4)
                                   (andmap unit-can-hit-ground? non-ws)))
        (define focus-ee
          (and (> (rem-fn) 0) (not contact) (pair? gnd-es)
               (select-sticky-worker-rush-enemy sq frame budget wcx wcy gnd-es thx thy thz)))
        ;; Workers focus the intruder they can surround. A ranged escort
        ;; with a shot elsewhere must not chase that intruder across the line.
        ;; Return it to squad micro for normal focus, reload and retreat orders.
        (define-values (independent joined)
          (cond
            [(not merge-non-ws?) (values non-ws '())]
            [(and focus-ee (pair? (cdr gnd-es)))
             (define primary (seteq focus-ee))
             (define contacts (list->seteq (filter fp-entry-combat? gnd-es)))
             (partition
              (lambda (u)
                (and (> (unit-max-range u) 1.5) ; physics: ranged escort
                     (not (standoff-shot? fp u primary ally-upgrades))
                     (standoff-shot? fp u contacts ally-upgrades)))
              non-ws)]
            [else (values '() non-ws)]))
        (define atk-cohort (append healthy-ws joined))
        (when (and (> (rem-fn) 0) (pair? atk-cohort))
          (cond
            [contact
             (hash-remove! SQUAD-WORKER-RUSH-STICKY-TABLE sq)
             (hash-remove! SQUAD-WORKER-RUSH-POCKET-TABLE sq)
             (try-emit-point! 'batch-attack-pos 'attack (map uh-tag healthy-ws)
                              (hash-ref contact 'x) (hash-ref contact 'y))]
            [focus-ee
             (hash-remove! SQUAD-WORKER-RUSH-POCKET-TABLE sq)
             ;; A direct order on a fast raider can drag the entire pull past
             ;; other attackers. Attack its current position so each defender
             ;; can fight the first reachable enemy, even if the lead unit dies.
             (define tags (map uh-tag atk-cohort))
             (try-emit!
              (if (and (pair? healthy-ws) (pair? (cdr healthy-ws))
                       (melee-pack-at? focus-ee gnd-es budget))
                  (tactical-command-batch sid 'viewport-box #t 'batch-attack-pos 'attack tags 0
                                          (fp-entry-x focus-ee) (fp-entry-y focus-ee) #f)
                  (tactical-command-batch sid 'viewport-box #t 'batch-attack-unit 'attack
                                          tags (fp-entry-tag focus-ee) #f #f #f)))]
            [(and (eq? sid 'home-defense) (pair? healthy-ws) (pair? (cdr healthy-ws))
                  (other-base-contact fp thx thy))
             => (lambda (pt)
                  (hash-remove! SQUAD-WORKER-RUSH-POCKET-TABLE sq)
                  (try-emit-point! 'batch-attack-pos 'attack (map uh-tag atk-cohort)
                                   (car pt) (cdr pt)))]
            [else
             (define-values (msx msy mcnt)
               (for/fold ([sx 0.0] [sy 0.0] [cnt 0])
                         ([nu (in-list (if (list? neutral-units) neutral-units '()))] #:when (hash? nu))
                 (if (live-mineral-patch? nu)
                     (let-values ([(mx my) (uh-xy nu thx thy)])
                       (if (fl<= (dist2d mx my thx thy) 11.0) ; physics: <=11.0t base mineral-line patches
                           (values (fl+ sx mx) (fl+ sy my) (+ cnt 1))
                           (values sx sy cnt)))
                     (values sx sy cnt))))
             (define-values (raw-px raw-py max-p-r)
               (cond
                 [(> mcnt 0)
                  (values (fl/ msx (exact->inexact mcnt)) (fl/ msy (exact->inexact mcnt)) 5.5)] ; physics: 5.5t inner mineral pocket
                 [(pair? gnd-es)
                  (define ne0 (argmin (lambda (ee) (dist2d wcx wcy (fp-entry-x ee) (fp-entry-y ee))) gnd-es))
                  (values (fp-entry-x ne0) (fp-entry-y ne0) 6.5)] ; physics: <=6.5t (<=7.5t) TownHall pocket hold
                 [else
                  (values (squad-record-anchor-x sq) (squad-record-anchor-y sq) 6.5)])) ; physics: <=6.5t (<=7.5t) pocket clamp
             (define dx0 (fl- raw-px thx))
             (define dy0 (fl- raw-py thy))
             (define d0 (flmax 1.0 (flsqrt (fl+ (fl* dx0 dx0) (fl* dy0 dy0)))))
             (define cl-d (flmin d0 max-p-r))
             (define px (clamp-playable (fl+ thx (fl* cl-d (fl/ dx0 d0)))))
             (define py (clamp-playable (fl+ thy (fl* cl-d (fl/ dy0 d0)))))
             (define unengaged-atk
               (filter (lambda (u)
                         (let-values ([(ux uy) (uh-xy u wcx wcy)])
                           (not (and (fl<= (dist2d ux uy thx thy) 15.5) ; physics: <=15.5t on-plateau active swing
                                     (for/or ([ee (in-list gnd-es)])
                                       (fl<= (dist2d ux uy (fp-entry-x ee) (fp-entry-y ee)) 1.75)))))) ; physics: <=1.75t melee swing windup
                       atk-cohort))
             (define prev-p (hash-ref SQUAD-WORKER-RUSH-POCKET-TABLE sq #f))
             (define pocket-debounced?
               (and (vector? prev-p)
                    (>= frame (vector-ref prev-p 0))
                    (< (- frame (vector-ref prev-p 0)) 24) ; pro-data: >=24f pocket debounce prevents melee swing cancel
                    (fl< (dist2d px py (vector-ref prev-p 1) (vector-ref prev-p 2)) 2.0))) ; physics: >=2.0t shift required within 24f
             (when (and (not pocket-debounced?) (pair? unengaged-atk))
               (hash-set! SQUAD-WORKER-RUSH-POCKET-TABLE sq (vector frame px py))
               (try-emit-point! 'batch-attack-pos 'attack (map uh-tag unengaged-atk) px py))]))
        (when (and (> (rem-fn) 0) (pair? crit-ws))
          (define own-mn-pts
            (let ([matched
                   (for/fold ([acc '()]) ([p (in-list th-pts)])
                     (define px0 (vector-ref p 0))
                     (define py0 (vector-ref p 1))
                     (if (or (fl<= (dist2d px0 py0 home-x home-y) 8.0) ; physics: <=8.0t Main TownHall anchor tolerance
                             (fl<= (dist2d px0 py0 nat-x nat-y) 8.0))  ; physics: <=8.0t Natural TownHall anchor tolerance
                         (cons (cons px0 py0) acc)
                         acc))])
              (if (pair? matched) matched (list (cons home-x home-y) (cons nat-x nat-y)))))
          (define enemy-th-pts
            (append (for/fold ([acc '()]) ([eth (in-list (if (frame-perception? fp) (frame-perception-enemy-ths fp) '()))])
                      (define bh (if (fp-entry? eth) (fp-entry-unit eth) eth))
                      (if (hash? bh)
                          (let-values ([(bx by) (uh-xy bh -999.0 -999.0)])
                            (cons (cons bx by) acc))
                          acc))
                    (if (list? known-enemy-pts) known-enemy-pts '())))
          (define mp-vec
            (select-mineral-walk-drill-patch neutral-units budget thx thy ex ey
                                             #:own-main-nat-pts own-mn-pts
                                             #:enemy-th-pts enemy-th-pts))
          (if mp-vec
              (try-emit! (tactical-command-batch sid 'single-caster #t 'cast-unit 'harvest-gather
                                                 (map uh-tag crit-ws) (vector-ref mp-vec 0)
                                                 (vector-ref mp-vec 1) (vector-ref mp-vec 2) #f))
              (let* ([dxh (fl- thx ex)] [dyh (fl- thy ey)]
                     [dh (flmax 1.0 (flsqrt (fl+ (fl* dxh dxh) (fl* dyh dyh))))])
                (try-emit-point! 'batch-move 'move (map uh-tag crit-ws)
                                 (fl+ wcx (fl* 3.5 (fl/ dxh dh))) ; physics: 3.5t individual critical-HP worker pullback
                                 (fl+ wcy (fl* 3.5 (fl/ dyh dh)))))))
        independent])]))

;; Ensures any MOVE (16) batch containing a Colossus within 18.5t of enemy Siege Tanks
;; or Tempests never steps any Colossus inward toward artillery fire (applies to both
;; hazard-dodge lateral splits and normal movement commands).
(define (clamp-colossus-artillery-safe-move-xy fp tags tx ty scx scy)
  (if (and fp (pair? tags) (> (fp-ally-count fp 'colossus) 0))
      (let* ([col-us
              (filter-map (lambda (t)
                            (define u (fp-ally-unit-by-tag fp t))
                            (and u (eq? (uh-sym u) 'colossus) u))
                          tags)]
             [any-dive? #f]
             [furthest-pair
              (and (pair? col-us)
                   (for/fold ([best #f] [max-d0 0.0] #:result best)
                             ([cu (in-list col-us)])
                     (define-values (cx0 cy0) (uh-xy cu scx scy))
                     (for/fold ([b2 best] [md2 max-d0])
                               ([ee (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp) cx0 cy0 18.5))]
                                #:when (memq (fp-entry-sym ee) '(siege-tank-sieged tempest)))
                       (define aex (fp-entry-x ee))
                       (define aey (fp-entry-y ee))
                       (define d0 (dist2d cx0 cy0 aex aey))
                       (when (and (fl<= d0 18.5) (fl> (fl- d0 (dist2d tx ty aex aey)) 0.35)) ; physics: >=0.35t inward step on any Colossus
                         (set! any-dive? #t))
                       (if (and (fl<= d0 18.5) (fl> d0 md2))
                           (values (vector cx0 cy0 aex aey d0) d0)
                           (values b2 md2)))))])
        (if (and any-dive? furthest-pair)
            (let* ([cx0 (vector-ref furthest-pair 0)]
                   [cy0 (vector-ref furthest-pair 1)]
                   [aex (vector-ref furthest-pair 2)]
                   [aey (vector-ref furthest-pair 3)]
                   [d0  (vector-ref furthest-pair 4)]
                   [ox (fl- cx0 aex)]
                   [oy (fl- cy0 aey)]
                   [od (flmax 1.0 (flsqrt (fl+ (fl* ox ox) (fl* oy oy))))]
                   [safe-r (fl+ d0 1.2)]) ; physics: +1.2t beyond furthest Colossus ensures ALL Colossi step outward from artillery
              (values (clamp-playable (fl+ aex (fl* safe-r (fl/ ox od))))
                      (clamp-playable (fl+ aey (fl* safe-r (fl/ oy od))))))
            (values tx ty)))
      (values tx ty)))

;; Start both wings at the center of the threatened infantry.
;; When two fronts cancel, split across the line to the outermost Baneling.
(define (baneling-split-axis affected incoming cx cy hx hy radius)
  (define n (exact->inexact (length affected)))
  (define-values (sx sy)
    (for/fold ([x 0.0] [y 0.0]) ([u (in-list affected)])
      (define-values (ux uy) (uh-xy u cx cy))
      (values (fl+ x ux) (fl+ y uy))))
  (define x (fl/ sx n))
  (define y (fl/ sy n))
  (define offset (dist2d x y hx hy))
  (define-values (tx ty d)
    (if (fl> offset radius)
        (values hx hy offset)
        (for/fold ([ax hx] [ay hy] [best offset]) ([hz (in-list incoming)])
          (define r (dist2d x y (first hz) (second hz)))
          ;; Stable tie break when observations list the two flanks in a different order.
          (if (or (fl> r best)
                  (and (fl= r best)
                       (or (fl> (first hz) ax)
                           (and (fl= (first hz) ax) (fl> (second hz) ay)))))
              (values (first hz) (second hz) r)
              (values ax ay best)))))
  (if (fl> d 0.0)
      (values x y (fl/ (fl- tx x) d) (fl/ (fl- ty y) d))
      (values x y 1.0 0.0)))

;; A spine impact can be ahead of the retreating units. Anchor the split
;; behind them, perpendicular to the shooter, even when a Hydra is closer.
(define (retreat-spine-axis affected entries hx hy back)
  (define-values (sx sy)
    (for/fold ([sx 0.0] [sy 0.0]) ([u (in-list affected)])
      (define-values (x y) (uh-xy u hx hy))
      (values (fl+ sx x) (fl+ sy y))))
  (define n (exact->inexact (length affected)))
  (define cx (fl/ sx n))
  (define cy (fl/ sy n))
  (define-values (shooter distance)
    (for/fold ([best #f] [bound LURKER-STANDOFF]) ([e (in-list entries)]
               #:when (and (memq (fp-entry-sym e) '(lurker-burrowed lurker-mp-burrowed))
                           (not (fp-entry-hallucination? e))
                           (eqv? (hash-ref (fp-entry-unit e) 'display-type 1) 1)))
      (define d (dist2d cx cy (fp-entry-x e) (fp-entry-y e)))
      (if (fl< d bound) (values e d) (values best bound))))
  (and shooter (fl> distance 0.0)
       (let* ([dx (fl/ (fl- (fp-entry-x shooter) cx) distance)]
              [dy (fl/ (fl- (fp-entry-y shooter) cy) distance)]
              [depth (flmax back (fl- LURKER-STANDOFF distance))])
         (vector cx cy dx dy depth))))

;; W56-P0-1: Shared Priority-0 Active AoE Hazard Dodge & Parasitic-Bomb Flyer Peel
;; Runs BEFORE step-squad-abilities! so units standing inside PsiStorm, Ravager Bile,
;; Liberator AG, Purification Nova, Nuke, or Parasitic Bomb always dodge first with
;; 0 duplicate-tag collisions, visible-unit bbox coverage, domain filtering, and <=6f re-split.
(define (emit-squad-hazard-dodge! sq sv fp budget oledger prior-acted-tags effects rem-cap [total-combat-cnt 0]
                                  #:dist-to-main [dist-to-main 999.0]
                                  #:enemy-entries [enemy-entries-arg #f]
                                  #:include-baneling? [include-baneling? #f]
                                  #:skip-live-hazards? [skip-live-hazards? #f])
  (define frame (fairplay-tactical-budget-frame budget))
  (define sid (squad-view-id sv))
  (define raw-scx (squad-view-centroid-x sv))
  (define raw-scy (squad-view-centroid-y sv))
  (define hazard-acted (make-hasheqv))
  (cond
    [(or (<= rem-cap 0)
         (not (fairplay-tactical-budget-camera-fixated? budget)))
     (values '() hazard-acted)]
    [else
     (define vis-units
       (for/fold ([acc '()]) ([t (in-list (squad-view-unit-tags sv))])
         (cond
           [(and (hash? prior-acted-tags) (hash-has-key? prior-acted-tags t)) acc]
           [else
            (define u (fp-ally-unit-by-tag fp t))
            (if (and u
                     (not (unit-channeling-order? u))
                     (let-values ([(ux uy) (uh-xy u raw-scx raw-scy)])
                       (point-in-budget-viewport? budget ux uy)))
                (cons u acc)
                acc)])))
     (cond
       [(null? vis-units) (values '() hazard-acted)]
       [else
        (define vn (exact->inexact (length vis-units)))
        (define-values (vsx vsy)
          (for/fold ([sx 0.0] [sy 0.0]) ([u (in-list vis-units)])
            (define-values (ux uy) (uh-xy u raw-scx raw-scy))
            (values (fl+ sx ux) (fl+ sy uy))))
        (define scx (fl/ vsx vn))
        (define scy (fl/ vsy vn))
        (define hazards
          (if skip-live-hazards?
              '()
              (extract-live-hazards fp scx scy effects #:units vis-units)))
        (define eff-enemies
          (cond
            [(list? enemy-entries-arg) enemy-entries-arg]
            [(frame-perception? fp)
             (fp-grid-query-radius (frame-perception-enemy-all-grid fp) scx scy 28.0)] ; physics: 28.0t local scan
            [else '()]))
        (define (incoming-baneling? ee)
          (and (eq? (fp-entry-sym ee) 'baneling)
               (not (fp-entry-hallucination? ee))
               (eqv? (hash-ref (fp-entry-unit ee) 'display-type 1) 1)
               (fl<= (dist2d scx scy (fp-entry-x ee) (fp-entry-y ee)) 8.0))) ; physics: Baneling pre-split horizon
        (define incoming
          (if (and include-baneling? (null? hazards))
              (for/list ([ee (in-list eff-enemies)] #:when (incoming-baneling? ee))
                (list (fp-entry-x ee) (fp-entry-y ee) 2.2 'baneling)) ; physics: Baneling splash
              '()))
        (cond
          [(and (null? hazards) (null? incoming))
           (values '() hazard-acted)]
          [else
           (define baneling-only? (null? hazards))
           (define active-hzs (if baneling-only? incoming hazards))
           (define prev-haz-rec (hash-ref SQUAD-HAZARD-SPLIT-TABLE sq #f))
           (define last-haz-split-f
             (cond [(pair? prev-haz-rec) (car prev-haz-rec)]
                   [(exact-integer? prev-haz-rec) prev-haz-rec]
                   [else -9999]))
           (define prev-haz-centers
             (if (pair? prev-haz-rec) (cdr prev-haz-rec) '()))
           (define new-overlapping-hazard?
             (and (pair? hazards)
                  (pair? prev-haz-centers)
                  (for/or ([hz (in-list hazards)])
                    (define hx0 (first hz))
                    (define hy0 (second hz))
                    (define hr0 (third hz))
                    (define ht0 (if (>= (length hz) 4) (fourth hz) 'psi-storm))
                    (and (for/and ([pc (in-list prev-haz-centers)])
                           (fl> (dist2d hx0 hy0 (car pc) (cdr pc)) 1.5)) ; physics: >1.5t distinct new AoE center
                         (or (fl<= (dist2d hx0 hy0 scx scy) 9.5) ; physics: <=9.5t overlapping active squad formation
                             (for/or ([pc (in-list prev-haz-centers)])
                               (fl<= (dist2d hx0 hy0 (car pc) (cdr pc)) 7.5)) ; physics: <=7.5t adjacent to prior dodge zone
                             (for/or ([u (in-list vis-units)])
                               (and (hazard-affects-unit? u ht0)
                                    (let-values ([(ux uy) (uh-xy u scx scy)])
                                      (fl<= (dist2d ux uy hx0 hy0) (fl+ hr0 1.25)))))))))) ; physics: hits any visible squad unit
           (define eff-haz-debounce
             (if new-overlapping-hazard? HAZARD-NEW-AOE-RESPLIT-FRAMES HAZARD-SPLIT-DEBOUNCE-FRAMES))
           (define haz-split-debounced?
             (and (>= last-haz-split-f 0)
                  (< (- frame last-haz-split-f) eff-haz-debounce)))
           (define near-e
             (for/fold ([best #f] [bd 999.0] #:result best) ([ee (in-list eff-enemies)])
               (define d (dist2d scx scy (fp-entry-x ee) (fp-entry-y ee)))
               (if (fl< d bd) (values ee d) (values best bd))))
           (define ex (if near-e (fp-entry-x near-e) (squad-record-objective-x sq)))
           (define ey (if near-e (fp-entry-y near-e) (squad-record-objective-y sq)))
           (define fdx (fl- ex scx))
           (define fdy (fl- ey scy))
           ;; A ball at the squad center has no radial axis. Preserve full
           ;; clearance even at zero separation and split across its motion.
           (define fd (flsqrt (fl+ (fl* fdx fdx) (fl* fdy fdy))))
           (define fux (if (fl> fd 0.0) (fl/ fdx fd) 1.0))
           (define fuy (if (fl> fd 0.0) (fl/ fdy fd) 0.0))
           (define pux (fl- 0.0 fuy))
           (define puy fux)
           (define vcx-h (fairplay-tactical-budget-cam-x budget))
           (define vcy-h (fairplay-tactical-budget-cam-y budget))
           (define hw-h (flmax 6.0 (fl- (fl* 0.5 (fairplay-tactical-budget-viewport-w budget)) 2.0))) ; physics: 2.0t safe viewport margin
           (define hh-h (flmax 4.5 (fl- (fl* 0.5 (fairplay-tactical-budget-viewport-h budget)) 2.0))) ; physics: 2.0t safe viewport margin
           (define (clamp-haz-x x) (clamp-playable (flmax (fl- vcx-h hw-h) (flmin (fl+ vcx-h hw-h) x))))
           (define (clamp-haz-y y) (clamp-playable (flmax (fl- vcy-h hh-h) (flmin (fl+ vcy-h hh-h) y))))
           (define rem rem-cap)
           (define batches-rev '())
           (define (emit-haz! b #:emergency-peel? [emergency-peel? #f])
             (define btags (tactical-command-batch-unit-tags b))
             (when (and (> rem 0)
                        (pair? btags)
                        (not (straggler-batch-suppressed? fp sid (tactical-command-batch-kind b) btags total-combat-cnt
                                                          #:dist-to-main dist-to-main
                                                          #:emergency-hazard-peel? emergency-peel?))
                        (not (batch-redundant-in-ledger? oledger fp b frame)))
               (for ([t (in-list btags)])
                 (hash-set! hazard-acted t #t))
               (set! batches-rev (cons b batches-rev))
               (set! rem (- rem 1))))
           (define cur-haz-centers
             (map (lambda (hz) (cons (first hz) (second hz))) active-hzs))
           (define emitted-any? #f)
           ;; Step A: Parasitic Bomb (`buff-132`) flyer peel away from allied air flock
           (define pb-bombed-units
             (if baneling-only?
                 '()
                 (filter (lambda (u)
                           (and (unit-has-parasitic-bomb? u)
                                (not (mobile-move-excluded-unit? u))
                                (not (immobile-rooted-siege-unit? u))))
                         vis-units)))
           (when (pair? pb-bombed-units)
             (cond
               [haz-split-debounced?
                (for ([u (in-list pb-bombed-units)])
                  (hash-set! hazard-acted (uh-tag u) #t))]
               [(> rem 0)
                (define pb-tags (map uh-tag pb-bombed-units))
                (define other-flyers
                  (filter (lambda (u)
                            (and (uh-flying? u)
                                 (not (memv (uh-tag u) pb-tags))))
                          vis-units))
                (define pbn (exact->inexact (length pb-bombed-units)))
                (define-values (pbsx pbsy)
                  (for/fold ([sx 0.0] [sy 0.0]) ([u (in-list pb-bombed-units)])
                    (define-values (ux uy) (uh-xy u scx scy))
                    (values (fl+ sx ux) (fl+ sy uy))))
                (define pbx (fl/ pbsx pbn))
                (define pby (fl/ pbsy pbn))
                (define-values (flx fly)
                  (if (null? other-flyers)
                      (values scx scy)
                      (let ([ofn (exact->inexact (length other-flyers))])
                        (define-values (osx osy)
                          (for/fold ([sx 0.0] [sy 0.0]) ([u (in-list other-flyers)])
                            (define-values (ux uy) (uh-xy u scx scy))
                            (values (fl+ sx ux) (fl+ sy uy))))
                        (values (fl/ osx ofn) (fl/ osy ofn)))))
                (define dx0 (fl- pbx flx))
                (define dy0 (fl- pby fly))
                (define d0 (flsqrt (fl+ (fl* dx0 dx0) (fl* dy0 dy0))))
                (define-values (ux-peel uy-peel)
                  (if (fl> d0 0.25) ; physics: peel directly away from allied air flock
                      (values (fl/ dx0 d0) (fl/ dy0 d0))
                      (values pux puy))) ; physics: lateral peel when coincident with flock
                (define peel-x (clamp-haz-x (fl+ pbx (fl* 5.5 ux-peel)))) ; physics: 5.5t (>3.0t splash) Parasitic Bomb peel
                (define peel-y (clamp-haz-y (fl+ pby (fl* 5.5 uy-peel))))
                (emit-haz! (tactical-command-batch sid 'viewport-box #t 'batch-move 'aoe-dodge
                                                   pb-tags 0 peel-x peel-y #f)
                           #:emergency-peel? #t)
                (for ([t (in-list pb-tags)])
                  (hash-set! hazard-acted t #t))
                (set! emitted-any? #t)]))
           ;; Step B: Domain-filtered active AoE hazard dodge (ground-only vs air-only vs both-domain)
           (define affected
             (filter (lambda (u)
                       (and (not (hash-has-key? hazard-acted (uh-tag u)))
                            (not (mobile-move-excluded-unit? u))
                            (not (immobile-rooted-siege-unit? u))
                            (not (memq (uh-sym u) '(disruptor-phased adept-phase-shift)))
                            (or (not baneling-only?)
                                (hash-ref LIGHT-GROUND-SYMS (uh-sym u) #f))
                            (let-values ([(ux uy) (uh-xy u scx scy)])
                              (if baneling-only?
                                  (and (hazard-affects-unit? u 'baneling)
                                       (fp-grid-ormap-within
                                        (frame-perception-enemy-ground-grid fp) ux uy 7.5 ; physics: Baneling approach distance
                                        (lambda (ee _d2) (incoming-baneling? ee))
                                        #:include-bldgs? #f))
                                  (for/or ([hz (in-list active-hzs)])
                                    (define ht (if (>= (length hz) 4) (fourth hz) 'psi-storm))
                                    (and (hazard-affects-unit? u ht)
                                         (fl<= (dist2d ux uy (first hz) (second hz))
                                               (fl+ (third hz) 1.25)))))))) ; physics: AoE buffer
                     vis-units))
           (when (pair? affected)
             (define hit-hzs
               (if baneling-only?
                   incoming
                   (let ([hs (filter (lambda (hz)
                                       (define ht (if (>= (length hz) 4) (fourth hz) 'psi-storm))
                                       (for/or ([u (in-list affected)])
                                         (and (hazard-affects-unit? u ht)
                                              (let-values ([(ux uy) (uh-xy u scx scy)])
                                                (fl<= (dist2d ux uy (first hz) (second hz))
                                                      (fl+ (third hz) 1.25))))))
                                     active-hzs)])
                     (if (pair? hs) hs (list (car active-hzs))))))
             (define hzn (exact->inexact (length hit-hzs)))
             (define hx (fl/ (for/fold ([s 0.0]) ([hz (in-list hit-hzs)]) (fl+ s (first hz))) hzn))
             (define hy (fl/ (for/fold ([s 0.0]) ([hz (in-list hit-hzs)]) (fl+ s (second hz))) hzn))
             (define hr (for/fold ([mr 2.0]) ([hz (in-list hit-hzs)]) (flmax mr (third hz))))
             (cond
               [haz-split-debounced?
                (for ([u (in-list affected)])
                  (hash-set! hazard-acted (uh-tag u) #t))]
               [(> rem 0)
                (define clear-d (fl+ hr HAZARD-CLEAR-MARGIN-TILES))
                (define lat-d (flmin 6.2 clear-d)) ; physics: <=6.2t fits inside +/-7.0t vertical viewport half-height
                (define back (if (fl>= hr 4.5) (flmin 8.5 (fl+ hr 0.5)) 1.5)) ; physics: 8.5t backward + 6.2t lateral = 10.5t > 8t Nuke
                (define spine-axis
                  (and (eq? (squad-view-state sv) 'retreat)
                       (for/and ([hz (in-list hit-hzs)]) (eq? (fourth hz) 'lurker-spines))
                       (retreat-spine-axis affected eff-enemies hx hy back)))
                (define flight
                  (for/or ([hz (in-list hit-hzs)])
                    (and (>= (length hz) 5) (eq? (fourth hz) 'purification-nova)
                         (fifth hz))))
                (define back-d (if spine-axis (vector-ref spine-axis 4) back))
                (define-values (ox oy dx dy)
                  (cond
                    [baneling-only? (baneling-split-axis affected incoming scx scy hx hy hr)]
                    [spine-axis (values (vector-ref spine-axis 0) (vector-ref spine-axis 1)
                                        (vector-ref spine-axis 2) (vector-ref spine-axis 3))]
                    [flight (values hx hy (- (car flight)) (- (cdr flight)))]
                    [else (values hx hy fux fuy)]))
                (define lat-x (fl- 0.0 dy))
                (define lat-y dx)
                (define (u-haz-lat u)
                  (define-values (ux uy) (uh-xy u scx scy))
                  (fl+ (fl* (fl- ux ox) lat-x) (fl* (fl- uy oy) lat-y)))
                (define raw-left '())
                (define raw-right '())
                (for ([u (in-list affected)])
                  (if (fl>= (u-haz-lat u) 0.0)
                      (set! raw-left (cons (uh-tag u) raw-left))
                      (set! raw-right (cons (uh-tag u) raw-right))))
                (define aoe-splash-haz?
                  (for/or ([hz (in-list hit-hzs)])
                    (define ht (if (>= (length hz) 4) (fourth hz) 'psi-storm))
                    (not (memq ht '(liberator-defender-zone liberator-defender-zone-setup)))))
                (define min-wing-sz
                  (if (or (>= total-combat-cnt 8) (not aoe-splash-haz?)) 4 2)) ; pro-data: >=4 per wing when live-combat>=8 (FP8) or static zone, >=2 for AoE when <8
                (define-values (base-left-tags base-right-tags)
                  (if (and aoe-splash-haz?
                           (>= (length affected) 4)
                           (or (< (length raw-left) (min min-wing-sz (quotient (length affected) 2)))
                               (< (length raw-right) (min min-wing-sz (quotient (length affected) 2)))))
                      (let* ([sorted-aff (sort affected fl> #:key u-haz-lat)]
                             [k (quotient (length sorted-aff) 2)])
                        (values (map uh-tag (take sorted-aff k))
                                (map uh-tag (drop sorted-aff k))))
                      (values (reverse raw-left) (reverse raw-right))))
                (define-values (left-tags right-tags)
                  (if (and aoe-splash-haz?
                           (not spine-axis)
                           (>= total-combat-cnt 8)
                           (>= (length affected) 4)
                           (or (< (length base-left-tags) 4) (< (length base-right-tags) 4)))
                      (let* ([used-set (append base-left-tags base-right-tags)]
                             [rim-cands
                              (sort (filter (lambda (u0)
                                              (define t0 (uh-tag u0))
                                              (and (not (memv t0 used-set))
                                                   (not (hash-has-key? hazard-acted t0))
                                                   (not (mobile-move-excluded-unit? u0))
                                                   (not (immobile-rooted-siege-unit? u0))
                                                   (for/or ([hz (in-list hit-hzs)])
                                                     (hazard-affects-unit? u0 (if (>= (length hz) 4) (fourth hz) 'psi-storm)))
                                                   (let-values ([(ux0 uy0) (uh-xy u0 scx scy)])
                                                     (fl<= (dist2d ux0 uy0 hx hy) 7.0)))) ; physics: 7.0t rim pre-split join
                                            vis-units)
                                    fl> #:key u-haz-lat)])
                        (for/fold ([lt base-left-tags] [rt base-right-tags]) ([u0 (in-list rim-cands)])
                          (define t0 (uh-tag u0))
                          (cond
                            [(and (< (length lt) 4) (or (fl>= (u-haz-lat u0) 0.0) (>= (length rt) 4)))
                             (values (append lt (list t0)) rt)]
                            [(< (length rt) 4)
                             (values lt (append rt (list t0)))]
                            [else (values lt rt)])))
                      (values base-left-tags base-right-tags)))
                (define lx (clamp-haz-x (fl+ ox (fl- (fl* lat-d lat-x) (fl* back-d dx)))))
                (define ly (clamp-haz-y (fl+ oy (fl- (fl* lat-d lat-y) (fl* back-d dy)))))
                (define rx (clamp-haz-x (fl- ox (fl+ (fl* lat-d lat-x) (fl* back-d dx)))))
                (define ry (clamp-haz-y (fl- oy (fl+ (fl* lat-d lat-y) (fl* back-d dy)))))
                (cond
                  [(and (>= rem 2)
                        (>= (length affected) 4)
                        (>= (length left-tags) min-wing-sz)
                        (>= (length right-tags) min-wing-sz))
                   (define-values (elx ely) (clamp-colossus-artillery-safe-move-xy fp left-tags lx ly scx scy))
                   (define-values (erx ery) (clamp-colossus-artillery-safe-move-xy fp right-tags rx ry scx scy))
                   (emit-haz! (tactical-command-batch sid 'viewport-box #t 'batch-move 'aoe-dodge
                                                      left-tags 0 elx ely #f)
                              #:emergency-peel? aoe-splash-haz?)
                   (emit-haz! (tactical-command-batch sid 'viewport-box #t 'batch-move 'aoe-dodge
                                                      right-tags 0 erx ery #f)
                              #:emergency-peel? aoe-splash-haz?)
                   (set! emitted-any? #t)]
                  [else
                   (define l-min-hz-d
                     (for/fold ([md 999.0]) ([hz (in-list active-hzs)])
                       (flmin md (dist2d lx ly (first hz) (second hz)))))
                   (define r-min-hz-d
                     (for/fold ([md 999.0]) ([hz (in-list active-hzs)])
                       (flmin md (dist2d rx ry (first hz) (second hz)))))
                   (define use-left?
                     (if (fl> (flabs (fl- l-min-hz-d r-min-hz-d)) 0.75) ; physics: prefer lateral wing clearer of 2nd Storm
                         (fl> l-min-hz-d r-min-hz-d)
                         (>= (length left-tags) (length right-tags))))
                   (define aff-tags (map uh-tag affected))
                   (define-values (eax eay)
                     (clamp-colossus-artillery-safe-move-xy fp aff-tags
                                                            (if use-left? lx rx)
                                                            (if use-left? ly ry)
                                                            scx scy))
                   (emit-haz! (tactical-command-batch sid 'viewport-box #t 'batch-move 'aoe-dodge
                                                      aff-tags 0 eax eay #f)
                              #:emergency-peel? aoe-splash-haz?)
                   (set! emitted-any? #t)])]))
           (when emitted-any?
             (hash-set! SQUAD-HAZARD-SPLIT-TABLE sq (cons frame cur-haz-centers)))
           (values (reverse batches-rev) hazard-acted)])])]))

;; An attack can still name a target on its death frame. Allow the
;; next visible target in range only when the kill was reported.
(define (finished-target? u tag local-kill?)
  (and local-kill? (exact-positive-integer? tag)
       (let ([ordered (hash-ref u 'order-target-id 0)])
         (or (eqv? ordered 0) (eqv? ordered tag)))
       (local-kill? tag)))

;; The camera may leave before the next volley. Preserve an active
;; attack on the last ranged opponent when a shared kite step would
;; put the entire group out of reach in a favorable exchange.
(define (keep-field-volley? units enemies kx ky upgrades local-kill?)
  (and (pair? enemies) (null? (cdr enemies))
       (let ([e (car enemies)])
         (and (not (melee-enemy-entry? e))
              (for/and ([u (in-list units)])
                (define-values (x y) (uh-xy u kx ky))
                (define p (lookup-sim-unit-profile (uh-mode-sym u)))
                (define g (effective-weapon-range p #f upgrades))
                (define a (effective-weapon-range p #t upgrades))
                (define (in-reach? x y)
                  (weapon-in-reach? p (fp-entry-sym e) (fp-entry-air? e)
                                    (+ (sqr (- x (fp-entry-x e))) (sqr (- y (fp-entry-y e)))) g a))
                (define engaged (hash-ref u 'engaged-target-tag #f))
                (and (or (eqv? engaged (fp-entry-tag e)) (finished-target? u engaged local-kill?))
                     (memv (hash-ref u 'order-ability-id 0) '(23 3674)) ; physics: attack
                     (in-reach? x y) (not (in-reach? kx ky))))))))

;; Keep the fallback on the near side of the hall. A click inside the
;; footprint can stop the defenders before the next attack is ready.
(define (hall-kite-waypoint fp units x y tx ty)
  (and (for/and ([u (in-list units)])
         (and (not (uh-flying? u)) (> (unit-max-range u) 1.5)))
       (for/or ([hall (in-list (frame-perception-ally-ths fp))]
                #:unless (uh-flying? hall))
         (define-values (hx hy) (uh-xy hall 0.0 0.0))
         (define h (wall-structure-footprint-radius (uh-sym hall)))
         (and (< (max (abs (- hx tx)) (abs (- hy ty))) h)
              (let* ([clear (+ h (for/fold ([r 0.0]) ([u (in-list units)])
                                   (max r (unit-collision-radius (uh-sym u)))))]
                     [dx (- x hx)] [dy (- y hy)]
                     [cx (+ hx (if (negative? dx) (- clear) clear))]
                     [cy (+ hy (if (negative? dy) (- clear) clear))])
                (and (>= (max (abs dx) (abs dy)) clear)
                     (positive? (+ (* (- cx x) (- tx x)) (* (- cy y) (- ty y))))
                     (cons (clamp-playable cx) (clamp-playable cy))))))))

;; An idle line can acquire a closing enemy before the next micro step.
;; Recheck on each observation. Never issue a shot on projected range.
(define (closing-into-range? fp ee p x y reach-g reach-a)
  (define motion (hash-ref (frame-perception-enemy-motion fp) (fp-entry-tag ee) #f))
  (and motion (<= (fp-motion-loops motion) ONSCREEN-MICRO-BEAT-FRAMES)
       (let* ([scale (/ ONSCREEN-MICRO-BEAT-FRAMES (fp-motion-loops motion))]
              [dx (+ (- (fp-entry-x ee) x) (* scale (fp-motion-dx motion)))]
              [dy (+ (- (fp-entry-y ee) y) (* scale (fp-motion-dy motion)))])
         (weapon-in-reach? p (fp-entry-sym ee) #f (+ (* dx dx) (* dy dy)) reach-g reach-a))))

;; A Move can interrupt acquisition just before the pursuer crosses
;; weapon range. Only wait on the actual target, never on a prediction
;; about a different enemy in the same fight.
(define (acquiring-pursuer? fp u enemies upgrades)
  (define tag (hash-ref u 'engaged-target-tag #f))
  (and (exact-positive-integer? tag)
       (memv (hash-ref u 'order-ability-id 0) '(23 3674)) ; physics: attack or generic attack
       (zero? (uh-weapon-cooldown-frames u))
       (for/or ([ee (in-list enemies)] #:when (= tag (fp-entry-tag ee)))
         (define-values (x y) (uh-xy u -999.0 -999.0))
         (define p (lookup-sim-unit-profile (uh-mode-sym u)))
         (define dx (fl- (fp-entry-x ee) x))
         (define dy (fl- (fp-entry-y ee) y))
         (define g (effective-weapon-range p #f upgrades))
         (define a (effective-weapon-range p #t upgrades))
         (and (live-weapon-contact? ee) (not (fp-entry-hallucination? ee))
              (eqv? (hash-ref (fp-entry-unit ee) 'display-type 1) 1)
              (can-unit-attack-entry? u ee x y)
              (not (weapon-in-reach? p (fp-entry-sym ee) #f
                                     (fl+ (fl* dx dx) (fl* dy dy)) g a))
              (closing-into-range? fp ee p x y g a)))))

(define (standoff-shot? fp u contacts ally-upgrades #:field-exchange? [field? #f]
                        #:local-kill? [local-kill? #f]
                        #:forecast [forecast #f]
                        #:toward [toward #f]
                        #:departing? [departing? #f])
  (define ready? (fl<= (uh-weapon-cooldown-frames u) READY-COOLDOWN-MAX-FRAMES))
  ;; A shared Move would cancel a favorable exchange when the whole
  ;; group reloads together. Only protect an ongoing attack in reach.
  (define engaged
    (and field? (not ready?)
         (memv (hash-ref u 'order-ability-id 0) '(23 3674)) ; physics: attack or generic attack
         (hash-ref u 'engaged-target-tag #f)))
  ;; Attack-move can report tag zero between volleys. Preserve it only
  ;; for a favorable local exchange with a visible target still in range.
  (define reloading-point?
    (and (eqv? engaged 0) forecast
         (eqv? (hash-ref u 'order-target-id 0) 0)
         (real? (hash-ref u 'order-target-x #f))
         (real? (hash-ref u 'order-target-y #f))))
  (define retarget? (finished-target? u engaged local-kill?))
  (and (or ready? (exact-positive-integer? engaged) reloading-point?)
       (let-values ([(x y) (uh-xy u -999.0 -999.0)])
         (define p (lookup-sim-unit-profile (uh-mode-sym u)))
         (define reach-g (effective-weapon-range p #f ally-upgrades))
         (define reach-a (effective-weapon-range p #t ally-upgrades))
         (define r (sim-unit-profile-radius p))
         ;; Allow one beat to close for a melee exchange or a ranged
         ;; group starting an Attack-Move alongside a ground fight.
         ;; Actual shots and windups still require current weapon reach.
         (define approach
           (if (and ready? (not (uh-flying? u)) (fl> reach-g 0.0)
                    (if departing? (fl> reach-g 1.5) (and field? (fl<= reach-g 1.5)))) ; physics: ranged vs melee
               (fl* (sim-unit-profile-speed p) (/ ONSCREEN-MICRO-BEAT-FRAMES SC2-FASTER-FPS))
               0.0))
         (fp-grid-ormap-within
          (frame-perception-enemy-all-grid fp) x y
          (fl+ (fl+ r (flmax (fl+ reach-g approach) reach-a)) 3.0) ; physics: include large target radii
          (lambda (ee d2)
            (and (or ready? reloading-point? retarget? (= engaged (fp-entry-tag ee)))
                 (if contacts (set-member? contacts ee) (and (fp-entry-combat? ee) (live-weapon-contact? ee)))
                 (not (fp-entry-hallucination? ee))
                 (eqv? (hash-ref (fp-entry-unit ee) 'display-type 1) 1)
                 (can-unit-attack-entry? u ee x y)
                 (let ([shot? (weapon-in-reach?
                               p (fp-entry-sym ee) (fp-entry-air? ee) d2
                               (if (and (fl> approach 0.0) (or departing? (melee-enemy-entry? ee)))
                                   (fl+ reach-g approach) reach-g)
                               reach-a)])
                   (or (and shot? (if forecast (force forecast) (not toward)))
                       (and toward (not reloading-point?) (not retarget?)
                            (or (not forecast) (fl> reach-g 1.5)) ; physics: a ranged line can wait for a shot
                            (not (fp-entry-air? ee)) (unit-can-hit-ground? (fp-entry-unit ee))
                            (fl> (fl+ (fl* (fl- (fp-entry-x ee) x) (fl- (car toward) x))
                                      (fl* (fl- (fp-entry-y ee) y) (fl- (cdr toward) y)))
                                 0.0)
                            (or shot?
                                (and forecast ready? (zero? (hash-ref u 'order-ability-id 0))
                                     (closing-into-range? fp ee p x y reach-g reach-a))))))))))))

(define (ground-spotted? ally-grid enemies)
  (for/or ([ee (in-list enemies)])
    (define ez (fp-unit-ground-z (fp-entry-unit ee)))
    (and ez
         (for/or ([ae (in-list (fp-grid-query-radius ally-grid (fp-entry-x ee) (fp-entry-y ee) 11.0))])
           (or (fp-entry-air? ae)
               (let ([az (fp-unit-ground-z (fp-entry-unit ae))])
                 (and az (fl>= az (fl- ez 1.0)))))))))

(define (step-onscreen-squad! sq sv fp budget oledger acted-tags effects rem-onscreen [total-combat-cnt 0]
                              #:choke-door-tag [choke-door-tag #f]
                              #:choke-door-xy [choke-door-xy #f]
                              #:ability-st [ability-st #f]
                              #:nat-x [nat-x SC2-DEFAULT-HOME-BASE-X]
                              #:nat-y [nat-y SC2-DEFAULT-HOME-BASE-Y]
                              #:home-x [home-x SC2-DEFAULT-HOME-BASE-X]
                              #:home-y [home-y SC2-DEFAULT-HOME-BASE-Y]
                              #:neutral-units [neutral-units (current-tactical-neutral-units)]
                              #:expansion-centers [expansion-centers (current-tactical-expansion-centers)]
                              #:ally-upgrades [ally-upgrades '()]
                              #:known-enemy-pts [known-enemy-pts '()]
                              #:nav-meta [nav-meta #f]
                              #:main-sv [main-sv #f]
                              #:det-support-tags [det-support-tags '()]
                              #:owner-lookup [owner-lookup #f]
                              #:early-wipe-disengage? [early-wipe-disengage-arg? #f]
                              #:skip-live-hazards? [skip-live-hazards? #f])
  (define frame (fairplay-tactical-budget-frame budget))
  (define sid (squad-view-id sv))
  (define st (squad-view-state sv))
  (define raw-scx (squad-view-centroid-x sv))
  (define raw-scy (squad-view-centroid-y sv))
  ;; W66-P0-1 (#5187637): Pre-build strict O(1) disjoint ownership sets for `sid` and `'detectors-support`
  ;; so emitting a command for a tag owned by `'recon-scout` or any other squad is structurally impossible!
  (define sv-tag-set
    (for/hasheqv ([t (in-list (squad-view-unit-tags sv))] #:when (exact-positive-integer? t))
      (values t #t)))
  (define det-support-tag-set
    (for/hasheqv ([t (in-list det-support-tags)] #:when (exact-positive-integer? t))
      (values t #t)))
  (define (tag-owned-by-squad? tag target-sid)
    (and (exact-positive-integer? tag)
         (cond
           [(eq? target-sid sid)
            (and (hash-has-key? sv-tag-set tag)
                 (or (not owner-lookup)
                     (let ([ow (owner-lookup tag)])
                       (or (not ow) (eq? ow sid)))))]
           [(eq? target-sid 'detectors-support)
            (and (hash-has-key? det-support-tag-set tag)
                 (or (not owner-lookup)
                     (let ([ow (owner-lookup tag)])
                       (or (not ow) (eq? ow 'detectors-support)))))]
           [else
            (and owner-lookup (eq? (owner-lookup tag) target-sid))])))

  ;; Gather viewport-visible unacted squad units, protecting active channels & <= 24f approach-casts!
  (define vis-units
    (for/fold ([acc '()]) ([t (in-list (squad-view-unit-tags sv))])
      (cond
        [(hash-has-key? acted-tags t) acc]
        [else
         (define u (fp-ally-unit-by-tag fp t))
         (cond
           [(not u) acc]
           [(or (unit-channeling-order? u)
                (prism-deploying-safely? fp u)
                (unit-approach-cast-protected? u oledger frame))
            (hash-set! acted-tags t #t)
            acc]
           [else
            (let-values ([(ux uy) (uh-xy u raw-scx raw-scy)])
              (if (point-in-budget-viewport? budget ux uy)
                  (cons u acc)
                  acc))])])))

  ;; Anchor local scan & vectors on the visible units' centroid (prevents empty-midpoint bug on split groups)
  (define-values (scx scy)
    (if (null? vis-units)
        (values raw-scx raw-scy)
        (let ([vn (exact->inexact (length vis-units))])
          (define-values (vsx vsy)
            (for/fold ([sx 0.0] [sy 0.0]) ([u (in-list vis-units)])
              (define-values (ux uy) (uh-xy u raw-scx raw-scy))
              (values (fl+ sx ux) (fl+ sy uy))))
          (values (fl/ vsx vn) (fl/ vsy vn)))))

  (define hazards
    (if skip-live-hazards?
        '()
        (extract-live-hazards fp scx scy effects #:units vis-units)))
  (define prev-haz-rec (hash-ref SQUAD-HAZARD-SPLIT-TABLE sq #f))
  (define last-haz-split-f
    (cond [(pair? prev-haz-rec) (car prev-haz-rec)]
          [(exact-integer? prev-haz-rec) prev-haz-rec]
          [else -9999]))
  (define prev-haz-centers
    (if (pair? prev-haz-rec) (cdr prev-haz-rec) '()))
  (define new-overlapping-hazard?
    (and (pair? hazards)
         (pair? prev-haz-centers)
         (for/or ([hz (in-list hazards)])
           (define hx0 (first hz))
           (define hy0 (second hz))
           (define hr0 (third hz))
           (define ht0 (if (>= (length hz) 4) (fourth hz) 'psi-storm))
           (and (for/and ([pc (in-list prev-haz-centers)])
                  (fl> (dist2d hx0 hy0 (car pc) (cdr pc)) 1.5)) ; physics: >1.5t distinct new Storm/Nova center
                (or (fl<= (dist2d hx0 hy0 scx scy) 9.5) ; physics: <=9.5t overlapping active squad formation
                    (for/or ([pc (in-list prev-haz-centers)])
                      (fl<= (dist2d hx0 hy0 (car pc) (cdr pc)) 7.5)) ; physics: <=7.5t adjacent to prior dodge zone
                    (for/or ([u (in-list vis-units)])
                      (and (hazard-affects-unit? u ht0)
                           (let-values ([(ux uy) (uh-xy u scx scy)])
                             (fl<= (dist2d ux uy hx0 hy0) (fl+ hr0 1.25))))))))))
  (define eff-haz-debounce
    (if new-overlapping-hazard? HAZARD-NEW-AOE-RESPLIT-FRAMES HAZARD-SPLIT-DEBOUNCE-FRAMES)) ; pro-data: <=6f fast re-split on new overlapping AoE
  (define haz-split-debounced?
    (and (>= last-haz-split-f 0)
         (< (- frame last-haz-split-f) eff-haz-debounce)))
  (define beat-ready?
    (or (and (pair? hazards) (not haz-split-debounced?))
        (= (squad-record-state-entered-frame sq) frame)
        (>= (- frame (squad-record-last-micro-frame sq))
            ONSCREEN-MICRO-BEAT-FRAMES)
        (and (>= (- frame (squad-record-last-micro-frame sq)) 4) ; physics: 4f human step floor when units are idle
             (for/or ([u (in-list vis-units)])
               (not (unit-busy-in-fp? fp (uh-tag u)))))))

  (define dist-to-main
    (if main-sv
        (dist2d scx scy (squad-view-centroid-x main-sv) (squad-view-centroid-y main-sv))
        999.0))
  (cond
    [(or (null? vis-units)
         (and (eq? sid 'reinforce-staging)
              (reinforce-sub4-cohort-held? fp (map uh-tag vis-units) dist-to-main total-combat-cnt))
         (not (fairplay-tactical-budget-camera-fixated? budget))
         (<= rem-onscreen 0)
         (not beat-ready?))
     '()]
    [else
     (define batches-rev '())
     (define rem rem-onscreen)
     (define local-acted (make-hasheqv))
     (define cur-enemy-entries '())

     (define field-fighters (make-hasheqv))
     (define (try-emit! b)
       (define b-sid (tactical-command-batch-squad-id b))
       (define raw-btags (tactical-command-batch-unit-tags b))
       ;; A mixed cohort can pick a target only some of its members can hit.
       ;; Filter before charging the budget or claiming tags in local-acted.
       (define target
         (and (eq? (tactical-command-batch-kind b) 'batch-attack-unit)
              (fp-enemy-unit-by-tag fp (tactical-command-batch-target-tag b))))
       (define compatible-weapon?
         (cond
           [(not target) #f]
           [(eq? (uh-sym target) 'colossus)
            (lambda (u) (or (unit-can-hit-air? u) (unit-can-hit-ground? u)))]
           [(uh-flying? target) unit-can-hit-air?]
           [else unit-can-hit-ground?]))
       (define eligible
         (filter (lambda (t)
                   (and (tag-owned-by-squad? t b-sid)
                        (not (hash-has-key? acted-tags t))
                        (not (hash-has-key? local-acted t))
                        (or (not (eq? (tactical-command-batch-ability-sym b) 'urgent-retreat))
                            (compatible-retreat? ability-st fp t frame
                                                 (tactical-command-batch-target-x b)
                                                 (tactical-command-batch-target-y b)))
                        (or (not compatible-weapon?)
                            (let ([u (fp-ally-unit-by-tag fp t)])
                              (and u (compatible-weapon? u))))))
                 raw-btags))
       ;; A secondary fight can expose a target to one defender while
       ;; another is still crossing the map toward the assigned breach.
       ;; Split the selection before either order claims tags or budget.
       (define-values (local guards)
         (if (and target (eq? b-sid 'home-defense) (global-tactical-budget? budget)
                  (let-values ([(x y) (uh-xy target scx scy)]) (outside-intercept? x y)))
             (partition
              (lambda (tag)
                (or (hash-ref field-fighters tag #f)
                    (memq (uh-sym (fp-ally-unit-by-tag fp tag)) '(scv probe drone))))
              eligible)
             (values eligible '())))
       (define btags
         (if (eq? (tactical-command-batch-ability-sym b) 'urgent-retreat)
             (artillery-retreat-tags fp sv local (tactical-command-batch-target-x b)
                                     (tactical-command-batch-target-y b))
             local))
       (define eff-b
         (if (= (length btags) (length raw-btags))
             b
             (and (pair? btags)
                  (struct-copy tactical-command-batch b [unit-tags btags]))))
       (when (and (> rem 0)
                  eff-b
                  (pair? btags)
                  (not (straggler-batch-suppressed? fp b-sid (tactical-command-batch-kind eff-b) btags total-combat-cnt
                                                    #:dist-to-main dist-to-main))
                  (not (batch-redundant-in-ledger? oledger fp eff-b frame)))
         (for ([t (in-list btags)])
           (hash-set! local-acted t #t))
         (set! batches-rev (cons eff-b batches-rev))
         (set! rem (- rem 1)))
       (when (and (pair? guards) (positive? rem))
         (try-emit-point! 'batch-attack-pos 'attack guards
                          (squad-record-objective-x sq) (squad-record-objective-y sq)
                          #:local-route? #t)))

     ;; A returning raider may be the only member on camera. Its local
     ;; fight must not send the entire defense group across the map.
     (define defending-breach?
       (and (eq? sid 'home-defense) (eq? st 'commit) (hash? nav-meta)
            (positive? (hash-ref nav-meta 'home-breach-cluster-count 0))))
     (define (outside-intercept? x y)
       (and defending-breach?
            (fl> (dist2d x y (squad-record-objective-x sq) (squad-record-objective-y sq))
                 SIM-ENGAGE-HORIZON-TILES)))

     ;; Inner 20x14 safe viewport box prevents same-tick local camera pans from clipping edge clicks
     (define (point-in-safe-viewport? x y)
       (define vcx (fairplay-tactical-budget-cam-x budget))
       (define vcy (fairplay-tactical-budget-cam-y budget))
       (define hw (flmax 6.0 (fl- (fl* 0.5 (fairplay-tactical-budget-viewport-w budget)) 2.0))) ; physics: 2.0t pan margin
       (define hh (flmax 4.5 (fl- (fl* 0.5 (fairplay-tactical-budget-viewport-h budget)) 2.0))) ; physics: 2.0t pan margin
       (and (fl>= x (fl- vcx hw))
            (fl<= x (fl+ vcx hw))
            (fl>= y (fl- vcy hh))
            (fl<= y (fl+ vcy hh))))

     (define (try-emit-point! raw-kind0 raw-ab-sym0 raw-tags raw-tx raw-ty
                              #:regroup? [regroup? #f] #:withdraw? [withdraw? #f]
                              #:local-route? [local-route? #f] #:projected? [projected? #f])
       (define (withdrawal-selection selected)
         ;; Global selection can include several staging contacts in one
         ;; viewport click. Respect each local forecast on the way home.
         (if (and withdraw? (not early-wipe-disengage-arg?)
                  (or (eq? sid 'main-army)
                      (and (eq? sid 'reinforce-staging) (global-tactical-budget? budget))))
             (retreat-tags nav-meta sid selected)
             selected))
       (define force-reinf-move?
         (and (eq? sid 'reinforce-staging) (< (length raw-tags) 4))) ; pro-data: <4-tag high-supply reinforce dispatches via Move
       (define raw-kind (if force-reinf-move? 'batch-move raw-kind0))
       (define raw-ab-sym (if force-reinf-move? 'move raw-ab-sym0))
       (define tx (clamp-playable raw-tx))
       (define ty (clamp-playable raw-ty))
       (define base-tags
         (filter (lambda (t)
                   (define u (and fp (fp-ally-unit-by-tag fp t)))
                   (and (not (mobile-move-excluded-unit? u))
                        (not (and (eq? raw-kind 'batch-attack-pos)
                                  (immobile-rooted-siege-unit? u)
                                  (let-values ([(ux uy) (uh-xy u scx scy)])
                                    (fl> (dist2d ux uy tx ty) 13.0)))))) ; physics: >13.0t rooted SiegeTank/Lurker/LibAG no-op strip
                 raw-tags))
       (define non-unarmed-tags
         (if (eq? raw-kind 'batch-attack-pos)
             (filter (lambda (t)
                       (define u (and fp (fp-ally-unit-by-tag fp t)))
                       (not (suppress-caster-forward-attack? u vis-units cur-enemy-entries ally-upgrades)))
                     base-tags)
             base-tags))
       (define kind
         (if (and (eq? raw-kind 'batch-attack-pos)
                  (pair? base-tags)
                  (or (null? non-unarmed-tags)
                      (and (< (length non-unarmed-tags) (length base-tags))
                           (< (length non-unarmed-tags) 4)
                           (>= total-combat-cnt 8)))) ; pro-data: >=4 FP-8b cohort guard converts sub-4 remainder to Move
             'batch-move
             raw-kind))
       (define ab-sym
         (cond [(eq? kind 'batch-attack-pos) (if (eq? raw-ab-sym 'scan-move) 'scan-move 'attack)]
               [(eq? raw-kind 'batch-attack-pos) 'move]
               [else raw-ab-sym]))
       (define tags (if (eq? kind 'batch-attack-pos) non-unarmed-tags (mobile-point-tags fp base-tags)))
       (define-values (move-x move-y)
         (if (memq ab-sym '(move urgent-retreat))
             (clamp-colossus-artillery-safe-move-xy fp tags tx ty scx scy)
             (values tx ty)))
       ;; A small group can fall back from Attack to Move. Keep that
       ;; conversion from walking the casters right into the target.
       (define escort?
         (and (eq? raw-kind0 'batch-attack-pos) (eq? kind 'batch-move)
              (for/or ([t (in-list tags)]) (unarmed-caster? (fp-ally-unit-by-tag fp t)))))
       (define click (and escort? (caster-escort-point fp move-x move-y scx scy)))
       (define eff-tx (if click (car click) move-x))
       (define eff-ty (if click (cdr click) move-y))
       (cond
         [(or (<= rem 0) (null? tags) (and escort? (not click))) (void)]
         [(and (eq? kind 'batch-attack-pos)
               (eq? sid 'harass-prong-a)
               (raid-destination? sq eff-tx eff-ty)
               (following-raid-route? sq sv fp nav-meta tags frame)) (void)]
         [(point-in-safe-viewport? eff-tx eff-ty)
          (define local-tags (withdrawal-selection tags))
          (when (pair? local-tags)
            (try-emit!
             (tactical-command-batch sid 'viewport-box #t kind ab-sym local-tags 0 eff-tx eff-ty #f)))]
         [(or (= (squad-record-last-offscreen-frame sq) frame)
              ;; A camera visit can make the missing defender selectable
              ;; after the first intercept failed. Retry the same minimap
              ;; order while idle. The controller prices committed clicks.
              (and defending-breach? (eq? kind 'batch-attack-pos)
                   (not (outside-intercept? eff-tx eff-ty))
                   (fl= (quantize-minimap eff-tx) (squad-record-last-offscreen-x sq))
                   (fl= (quantize-minimap eff-ty) (squad-record-last-offscreen-y sq))
                   (for/or ([t (in-list tags)]) (not (unit-busy-in-fp? fp t))))
              (>= (- frame (squad-record-last-offscreen-frame sq))
                  (if (eq? ab-sym 'urgent-retreat)
                      OFFSCREEN-URGENT-RETREAT-CADENCE-FRAMES
                      OFFSCREEN-SQUAD-CADENCE-FRAMES)))
          ;; When the visible contact stays to fight, a different
          ;; contact can still withdraw toward the original anchor.
          (define remote-only?
            (and projected? (null? (withdrawal-selection tags))))
          (define qx (quantize-minimap eff-tx))
          (define qy (quantize-minimap eff-ty))
          (define cg-tags
            (if (and (not local-route?) (or (not projected?) remote-only? early-wipe-disengage-arg?)
                     (= (length raw-tags) (length vis-units))
                     ;; The escort point belongs only to the selected Medivacs.
                     (not (eq? ab-sym 'scan-move))
                     (not (and (eq? kind 'batch-attack-pos) (outside-intercept? qx qy))))
                (filter (lambda (t)
                          (define u0 (and fp (fp-ally-unit-by-tag fp t)))
                          (and (not (hash-has-key? acted-tags t))
                               (not (hash-has-key? local-acted t))
                               (not (mobile-move-excluded-unit? u0))
                               (not (and (eq? kind 'batch-move) (immobile-rooted-siege-unit? u0)))
                               (not (and (eq? kind 'batch-move)
                                         (hash? u0)
                                         (eq? (uh-sym u0) 'viper)
                                         (fl>= (to-fl (hash-ref u0 'energy 0.0) 0.0) 125.0) ; physics: >=125e Viper ready in cast window
                                         (let-values ([(ux uy) (uh-xy u0 scx scy)])
                                           (caster-ready-spell-window-hold? u0 ux uy cur-enemy-entries))))
                               (or (not (eq? kind 'batch-attack-pos))
                                   (and (not (suppress-caster-forward-attack? u0 vis-units cur-enemy-entries ally-upgrades))
                                        (not (and (immobile-rooted-siege-unit? u0)
                                                  (let-values ([(ux uy) (uh-xy u0 scx scy)])
                                                    (fl> (dist2d ux uy qx qy) 13.0)))))))) ; physics: >13.0t rooted no-op strip
                        (squad-view-unit-tags sv))
                tags))
          ;; A camera visit to one fight can expand its minimap order to
          ;; the whole control group. Check the other fights here as well.
          (define selected (if (pair? cg-tags) cg-tags tags))
          ;; A forced recall can include a second contact. Give it the
          ;; common destination, never the visible contact's first step.
          (define shared-anchor?
            (or remote-only?
                (and projected? early-wipe-disengage-arg?
                     (for/or ([t (in-list selected)]) (not (memv t tags))))))
          (define-values (goal-x goal-y)
            (if shared-anchor?
                (clamp-retreat-outside-siege-rings fp (squad-record-anchor-x sq)
                                                 (squad-record-anchor-y sq) home-x home-y)
                (values qx qy)))
          (define target-x (if shared-anchor? (quantize-minimap goal-x) qx))
          (define target-y (if shared-anchor? (quantize-minimap goal-y) qy))
          (define click-tags
            (if early-wipe-disengage-arg? selected
                (withdrawal-selection
                 (field-click-tags fp oledger nav-meta sid selected (cons target-x target-y) ally-upgrades
                                   #:withdraw? (and withdraw? (not local-route?))
                                   #:rally? (and regroup? (eq? sid 'reinforce-staging))))))
          (define firing-wing
            (and regroup? (eq? sid 'reinforce-staging)
                 (not early-wipe-disengage-arg?) (not force-reinf-move?)
                 (pair? click-tags)
                 (or (and (regroup-fire? fp nav-meta sid click-tags target-x target-y ally-upgrades) click-tags)
                     (and (not withdraw?)
                          (marching-fields fp nav-meta sid click-tags target-x target-y ally-upgrades)))))
          (define local-step
            (and withdraw? (not early-wipe-disengage-arg?) (eq? kind 'batch-move)
                 (field-retreat-step fp sv nav-meta click-tags target-x target-y)))
          (define dest-x (if local-step (car local-step) target-x))
          (define dest-y (if local-step (cdr local-step) target-y))
          (define b (tactical-command-batch sid 'control-group #f
                                            (if firing-wing 'batch-attack-pos kind)
                                            (if firing-wing 'attack ab-sym)
                                            (or firing-wing click-tags) 0 dest-x dest-y #f))
          (when (and (pair? click-tags)
                     (or (not escort?) (equal? (caster-escort-point fp qx qy scx scy) (cons qx qy)))
                     (not (batch-redundant-in-ledger? oledger fp b frame)))
            (reserve-click! sq frame b)
            (try-emit! b))]
         [else
          (define qx0 (quantize-minimap tx))
          (define qy0 (quantize-minimap ty))
          (define already-marching-to-minimap-goal?
            (and (> (squad-record-last-offscreen-frame sq) 0) ; physics: >0 prior minimap command recorded
                 (fl< (dist2d qx0 qy0
                              (squad-record-last-offscreen-x sq)
                              (squad-record-last-offscreen-y sq))
                      OFFSCREEN-MINIMAP-GRID-TILES)
                 (for/and ([t (in-list tags)])
                   (unit-busy-in-fp? fp t))))
          (unless already-marching-to-minimap-goal?
            (define vcx (fairplay-tactical-budget-cam-x budget))
            (define vcy (fairplay-tactical-budget-cam-y budget))
            (define hw (flmax 6.0 (fl- (fl* 0.5 (fairplay-tactical-budget-viewport-w budget)) 2.0))) ; physics: 2.0t safe viewport margin
            (define hh (flmax 4.5 (fl- (fl* 0.5 (fairplay-tactical-budget-viewport-h budget)) 2.0))) ; physics: 2.0t safe viewport margin
            (define-values (tsx tsy tcnt)
              (for/fold ([sx0 0.0] [sy0 0.0] [n0 0]) ([t (in-list tags)])
                (define u0 (and fp (fp-ally-unit-by-tag fp t)))
                (if u0
                    (let-values ([(ux0 uy0) (uh-xy u0 scx scy)])
                      (values (fl+ sx0 ux0) (fl+ sy0 uy0) (+ n0 1)))
                    (values sx0 sy0 n0))))
            (define tcx (if (> tcnt 0) (fl/ tsx (exact->inexact tcnt)) scx))
            (define tcy (if (> tcnt 0) (fl/ tsy (exact->inexact tcnt)) scy))
            (define dx (fl- tx tcx))
            (define dy (fl- ty tcy))
            (define d (flmax 1.0 (flsqrt (fl+ (fl* dx dx) (fl* dy dy)))))
            (define step-r (flmin d VIEWPORT-EDGE-STEP-TILES))
            (define raw-wx (clamp-playable (fl+ tcx (fl* step-r (fl/ dx d)))))
            (define raw-wy (clamp-playable (fl+ tcy (fl* step-r (fl/ dy d)))))
            (define wx (flmax (fl- vcx hw) (flmin (fl+ vcx hw) raw-wx)))
            (define wy (flmax (fl- vcy hh) (flmin (fl+ vcy hh) raw-wy)))
            (define-values (cwx cwy)
              (if (eq? kind 'batch-move)
                  (clamp-colossus-artillery-safe-move-xy fp tags wx wy scx scy)
                  (values wx wy)))
            ;; During minimap cooldown the short viewport step still
            ;; serves the distant objective. Check the full destination.
            (define moving-tags
              (field-click-tags fp oledger nav-meta sid tags (cons tx ty) ally-upgrades
                                #:rally? (and regroup? (eq? sid 'reinforce-staging)
                                              (not early-wipe-disengage-arg?))))
            (define step-tags
              (if (eq? kind 'batch-attack-pos)
                  (filter (lambda (t)
                            (needs-attack-step? (and fp (fp-ally-unit-by-tag fp t)) wx wy tx ty qx0 qy0))
                          moving-tags)
                  moving-tags))
            (when (and (pair? step-tags)
                       (or (not (eq? kind 'batch-move))
                           (and (fl= cwx wx) (fl= cwy wy)
                                (fl> (fl+ (fl* (fl- wx tcx) dx) (fl* (fl- wy tcy) dy)) 0.0)))) ; physics: preserve retreat direction
              (try-emit!
               (tactical-command-batch sid 'viewport-box #t kind ab-sym step-tags 0 wx wy #f))))]))

     (define raw-enemy-entries
       (fp-grid-query-radius (frame-perception-enemy-all-grid fp) scx scy 28.0)) ; physics: 28t local tactical scan covers back-row 13t Sieged Tanks + screeners
     (define has-local-detection?
       (or (for/or ([du (in-list (frame-perception-ally-detectors fp))])
             (and (hash? du)
                  (let-values ([(dx0 dy0) (uh-xy du scx scy)])
                    (fl<= (dist2d scx scy dx0 dy0) 13.0)))) ; physics: 11.0t detector sight + 2.0t squad spread
           (for/or ([sd (in-list (frame-perception-ally-static-def fp))])
             (and (hash? sd)
                  (memq (uh-sym sd) '(missile-turret photon-cannon spore-crawler))
                  (let-values ([(sx0 sy0) (uh-xy sd scx scy)])
                    (fl<= (dist2d scx scy sx0 sy0) 12.0)))) ; physics: 11.0t static detector sight
           (for/or ([eff (in-list effects)])
             (and (hash? eff)
                  (memq (hash-ref eff 'type (hash-ref eff 'effect-id 'none)) '(scanner-sweep 6)) ; physics: SC2 effect-id 6 Scanner Sweep
                  (fl<= (dist2d scx scy
                                (to-fl (hash-ref eff 'x scx) scx)
                                (to-fl (hash-ref eff 'y scy) scy))
                        13.0))))) ; physics: 13.0t Scanner Sweep reveal radius
     (define endgame-sweep-march?
       (and (null? (frame-perception-enemy-ths fp))
            (fl> (dist2d scx scy (squad-record-objective-x sq) (squad-record-objective-y sq))
                 20.0))) ; physics: >20.0t cross-map hidden-base sweep objective
     (define allow-tumors-now?
       (and (not endgame-sweep-march?)
            (zero-armed-enemies-in-weapon-window? vis-units raw-enemy-entries scx scy)))
     (define (tumor-revealed-here? ee uh)
       (define cs (and (hash? uh) (hash-ref uh 'cloak 0)))
       (or (eqv? cs 2)
           has-local-detection?
           (and (hash? uh)
                (not (eq? (uh-sym uh) 'creep-tumor-burrowed))
                (not (eq? (hash-ref uh 'burrowed #f) #t))
                (not (eq? (hash-ref uh 'is-burrowed #f) #t)))))
     (define own-bldg-pts-on (fp-own-structure-points fp))
     ;; A visible squad keeps the assigned intercept. Let either side's
     ;; weapon reach reopen a secondary contact for immediate combat.
     (define secondary-raiders
       (and (eq? sid 'home-defense) (eq? st 'commit) (hash? nav-meta)
            (hash-ref nav-meta 'secondary-raiders #f)))
     (define (in-contact? attacker target d2)
       (define range
         (can-unit-attack-entry? (fp-entry-unit attacker) target
                                 (fp-entry-x attacker) (fp-entry-y attacker)))
       (and range
            (let ([r (fl+ range 2.0)]) ; physics: weapon clearance
              (fl<= d2 (fl* r r)))))
     ;; The group may close the usual short gap while protecting
     ;; miners. Measure it from the current weapon and both bodies.
     (define (guard-contact? u e)
       (define-values (x y) (uh-xy u scx scy))
       (and (can-unit-attack-entry? u e x y)
            (let ([p (lookup-sim-unit-profile (uh-mode-sym u))]
                  [d (dist2d x y (fp-entry-x e) (fp-entry-y e))])
              (weapon-in-reach? p (fp-entry-sym e) (fp-entry-air? e)
                                (sqr (max 0.0 (- d 2.0))) ; physics: intercept clearance
                                (effective-weapon-range p #f ally-upgrades)
                                (effective-weapon-range p #t ally-upgrades)))))
     (define (miners-exposed? e)
       (and secondary-raiders
            (eq? (hash-ref secondary-raiders (fp-entry-tag e) #f) 'workers-exposed)))
     (define (intercept-contact? ee)
       (or (and (not (outside-intercept? (fp-entry-x ee) (fp-entry-y ee)))
                (not (and secondary-raiders (hash-ref secondary-raiders (fp-entry-tag ee) #f))))
           ;; Remember which defenders are actually in weapon contact.
           ;; A squad-wide yes would also pull distant guards off the raid.
           (let ([contact? #f])
             (fp-grid-for-each-within
              (frame-perception-ally-all-grid fp) (fp-entry-x ee) (fp-entry-y ee)
              16.0 ; physics: Tempest anti-air range plus weapon clearance
              (lambda (ae d2)
                (define tag (fp-entry-tag ae))
                (when (hash-ref sv-tag-set tag #f)
                  (define exposed? (miners-exposed? ee))
                  (define can-engage?
                    (if exposed?
                        (guard-contact? (fp-entry-unit ae) ee)
                        (in-contact? ae ee d2)))
                  (when (or can-engage? (in-contact? ee ae d2))
                    (set! contact? #t)
                    (if (and exposed? can-engage? (fp-entry-combat? ee))
                        (hash-set! field-fighters tag 'guard)
                        (hash-ref! field-fighters tag #t)))))
              #:include-bldgs? #f)
             contact?)))
     (define th-18t-leash-active?
       (and (pair? own-bldg-pts-on) (fp-threatened-townhall-18t-leash? fp)))
     ;; Keep the same local threat set during transit and after the
     ;; beam comes on. A static defense behind another mineral line
     ;; matters only if an aircraft or its approach enters the guard radius.
     (define oracle-flight?
       (and (eq? st 'commit) (memq sid '(harass-prong-a harass-prong-b))
            (for/and ([u (in-list vis-units)]) (eq? (uh-sym u) 'oracle))))
     (define (other-line-defense? e)
       (and oracle-flight? (fp-entry-bldg? e) (unit-can-hit-air? (fp-entry-unit e))
            (for/and ([u (in-list vis-units)])
              (define-values (x y) (uh-xy u scx scy))
              (fl> (point-segment-dist-sq (fp-entry-x e) (fp-entry-y e) x y
                                          (squad-record-objective-x sq)
                                          (squad-record-objective-y sq))
                   (fl* HARASS-RETREAT-ENTER-DIST HARASS-RETREAT-ENTER-DIST)))))
     (define base-real-enemy-entries
       (filter (lambda (ee)
                 (define uh (fp-entry-unit ee))
                 (define neutral-rock?
                   (and (hash? uh)
                        (or (eqv? (hash-ref uh 'alliance #f) 3)
                            (eq? (hash-ref uh 'alliance #f) 'neutral)
                            (eq? (hash-ref uh 'destructible? #f) #t))))
                 (and (not neutral-rock?)
                      ;; A projection has no body to target or kite away from.
                      ;; Keep the raw perception grid intact for hazard and shade tracking.
                      (sc2-enemy-unit-targetable? (fp-entry-sym ee))
                      ;; A remembered structure cannot displace a live intercept.
                      (or (not (or defending-breach? (fp-entry-air? ee))) (live-weapon-contact? ee))
                      (intercept-contact? ee)
                      (not (other-line-defense? ee))
                      (not (hash-ref MICRO-ENDGAME-NOISE-SYMS (fp-entry-sym ee) #f))
                      (not (eqv? (and (hash? uh) (hash-ref uh 'cloak 0)) 1))
                      (or (not (entry-is-creep-tumor? ee))
                          (and allow-tumors-now? (tumor-revealed-here? ee uh)))))
               raw-enemy-entries))
     (define any-enemy-within-18t-own-bldg?
       (and th-18t-leash-active?
            (or (for/or ([ee (in-list base-real-enemy-entries)])
                  (fl<= (min-dist-to-structure-pts (fp-entry-x ee) (fp-entry-y ee) own-bldg-pts-on) 18.0)) ; physics: <=18.0t own structure radius
                (for/or ([p (in-list own-bldg-pts-on)])
                  (for/or ([ee (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp) (car p) (cdr p) 18.0))])
                    (and (not (hash-ref MICRO-ENDGAME-NOISE-SYMS (fp-entry-sym ee) #f))
                         (not (entry-is-creep-tumor? ee))))))))
     (define enforce-th-18t-filter?
       (and th-18t-leash-active?
            (or (eq? sid 'home-defense)
                (eq? st 'defend)
                (and (eq? sid 'main-army)
                     any-enemy-within-18t-own-bldg?
                     (fl<= (min-dist-to-structure-pts scx scy own-bldg-pts-on) 30.0))))) ; physics: <=30.0t defending main-army leash
     (define screen-on
       (and (eq? sid 'home-defense) (not (eq? st 'retreat))
            ;; A minimap order can reach the whole squad even if only an
            ;; escort is visible. Use the same membership as screen-off.
            (home-screen-point fp sid (squad-view-unit-tags sv))))
     (define nearby-enemies
       (if enforce-th-18t-filter?
           (filter (lambda (ee)
                     (fl<= (min-dist-to-structure-pts (fp-entry-x ee) (fp-entry-y ee) own-bldg-pts-on) 18.0)) ; physics: <=18.0t structure combat leash
                   base-real-enemy-entries)
           base-real-enemy-entries))
     (define real-enemy-entries
       (if (and screen-on (pair? (tower-screen-contacts screen-on)))
           (let ([keep (list->seteq (tower-screen-contacts screen-on))])
             (filter (lambda (e) (or (not (eq? (fp-entry-sym e) 'zergling))
                                     (set-member? keep e)))
                     nearby-enemies))
           nearby-enemies))
     (define-values (enemy-entries cliff-reaper-hold-pt reaper-breach-engage? queen-volley-target)
       (resolve-cliff-reaper-melee-guard fp sid scx scy vis-units real-enemy-entries))
     (set! cur-enemy-entries enemy-entries)
     (define near-enemy-e
       (for/fold ([best #f] [bd 999.0] #:result best) ([ee (in-list enemy-entries)])
         (define d (dist2d scx scy (fp-entry-x ee) (fp-entry-y ee)))
         (if (fl< d bd) (values ee d) (values best bd))))
     (define-values (ex ey)
       (cond
         [near-enemy-e (values (fp-entry-x near-enemy-e) (fp-entry-y near-enemy-e))]
         [enforce-th-18t-filter?
          (clamp-target-to-structure-pts (squad-record-objective-x sq) (squad-record-objective-y sq) own-bldg-pts-on 18.0)]
         [else (values (squad-record-objective-x sq) (squad-record-objective-y sq))]))
     (define fdx (fl- ex scx))
     (define fdy (fl- ey scy))
     (define fd (flmax 1.0 (flsqrt (fl+ (fl* fdx fdx) (fl* fdy fdy)))))
     (define fux (fl/ fdx fd))
     (define fuy (fl/ fdy fd))
     (define pux (fl- 0.0 fuy))
     (define puy fux)
     (define active-nuke-pts (extract-nuke-points-from-effects effects))
     (define owm-uc-on (and (hash? nav-meta) (hash-ref nav-meta 'owm-enemy-unit-counts #f)))
     (define raid-priority?
       (and (not (eq? st 'retreat))
            (hash? nav-meta)
            (let ([sids (hash-ref nav-meta 'harass-worker-priority-sids '())])
              (and (list? sids) (memq sid sids)))))
     ;; The squad controller owns entry and retreat. Only use miners that
     ;; the current camera can see, including for movement during a reload.
     (define raid-miners
       (and raid-priority? (eq? st 'commit)
            (andmap (lambda (u) (memq (uh-sym u) '(hellion adept reaper))) vis-units)
            (for/list ([e (in-list enemy-entries)]
                       #:when (and (memq (fp-entry-sym e) '(scv drone probe))
                                   (positive? (fp-entry-tag e))
                                   (live-weapon-contact? e)
                                   (point-in-budget-viewport? budget (fp-entry-x e) (fp-entry-y e))))
              e)))
     (define mineral-center
       (and (pair? raid-miners) (pair? (cdr raid-miners))
            (let ([n (exact->inexact (length raid-miners))])
              (for/fold ([x 0.0] [y 0.0] #:result (cons (fl/ x n) (fl/ y n)))
                        ([w (in-list raid-miners)])
                (values (fl+ x (fp-entry-x w)) (fl+ y (fp-entry-y w)))))))
     (define flame-center
       (and mineral-center (andmap (lambda (u) (eq? (uh-sym u) 'hellion)) vis-units)
            mineral-center))
     (define harass-worker-focus-on?
       (or raid-priority?
           (and (memq sid '(harass-prong-a harass-prong-b))
                (not (eq? st 'retreat))
                (let* ([ground-raid?
                        (for/and ([u (in-list vis-units)])
                          (not (or (uh-flying? u) (eq? (uh-sym u) 'colossus)
                                   (raid-detector-sensitive? (uh-sym u) u))))]
                       [raider-val
                        (for/fold ([rv 0.0]) ([u (in-list vis-units)])
                          (fl+ rv (sim-unit-profile-value (lookup-sim-unit-profile (uh-sym u)))))]
                       [def-val
                        (for/fold ([dv 0.0]) ([ee (in-list enemy-entries)])
                          (define es (fp-entry-sym ee))
                          (if (or (memq es '(scv probe drone drone-burrowed))
                                  (and ground-raid? (raid-aa-tower? es))
                                  (and (fp-entry-bldg? ee)
                                       (not (memq es '(photon-cannon bunker planetary-fortress spine-crawler
                                                       spore-crawler missile-turret auto-turret)))))
                              dv
                              (if (entry-is-armed-or-tactical-threat? ee)
                                  (fl+ dv (sim-unit-profile-value (lookup-sim-unit-profile es)))
                                  dv)))])
                  (fl< def-val (fl* 0.85 (flmax 1.0 raider-val))))))) ; pro-data: <0.85x local defenders prioritizes mineral-line workers

     ;; A capital ship can be too far to pursue while its escort is
     ;; already in weapon range. Use one target for both the readiness
     ;; split and the final volley. No part of the wing should chase.
     (define escort-target
       (delay
         (for/fold ([best #f] [distance +inf.0] #:result best)
                   ([ee (in-list enemy-entries)]
                    #:when (and (fp-entry-air? ee)
                                (positive? (fp-entry-tag ee))
                                (not (entry-is-spawned-submunition? ee))
                                (not (memq (fp-entry-sym ee) HIGH-VALUE-CAPITAL-SHIP-SYMS))
                                (point-in-budget-viewport? budget (fp-entry-x ee) (fp-entry-y ee))))
           (define d (dist2d scx scy (fp-entry-x ee) (fp-entry-y ee)))
           (define reach (sim-unit-profile-air-range (lookup-sim-unit-profile (fp-entry-sym ee))))
           (if (and (fl< d distance) (fl> reach 0.0)
                    (fl< reach (sim-unit-profile-air-range (lookup-sim-unit-profile 'viking))))
               (values ee d)
               (values best distance)))))
     (define (escort-shot? u)
       (and (eq? (uh-mode-sym u) 'viking)
            (fl<= (uh-weapon-cooldown-frames u) READY-COOLDOWN-MAX-FRAMES)
            (let ([e (force escort-target)])
              (and e
                   (let-values ([(x y) (uh-xy u scx scy)])
                     (define reach (can-unit-attack-entry? u e x y))
                     (and reach (fl<= (dist2d x y (fp-entry-x e) (fp-entry-y e)) reach)))))))
     (define (emit-capital-standoff! wing point)
       (if (and (pair? wing) (andmap escort-shot? wing))
           (try-emit!
            (tactical-command-batch sid 'viewport-box #t 'batch-attack-unit 'attack
                                    (map uh-tag wing) (fp-entry-tag (force escort-target)) #f #f #f))
           (try-emit-point! 'batch-move 'move (map uh-tag wing)
                            (vector-ref point 0) (vector-ref point 1))))

     ;; Domain-safe ready-cohort attack emitter (never targets flying with ground-only, ground with air-only, or <2t with Sieged Tank)
     (define (emit-ready-attack-batches! raw-attackers [reserve-batches 0]) ; physics: 0 default reserved rear-leash/kite batches
       (define attackers
         (filter (lambda (u)
                   (not (suppress-caster-forward-attack? u vis-units enemy-entries ally-upgrades)))
                 raw-attackers))
       (when (and (> rem 0) (pair? attackers))
         (define tank-u     (filter (lambda (u) (eq? (uh-sym u) 'siege-tank-sieged)) attackers))
         (define non-tank-u (filter (lambda (u) (not (eq? (uh-sym u) 'siege-tank-sieged))) attackers))
         (define air-enemies (filter fp-entry-air? enemy-entries))
         (define gnd-enemies (filter (lambda (ee) (not (fp-entry-air? ee))) enemy-entries))
         ;; A Colossus is a ground unit and also a valid anti-air target.
         (define aa-targets
           (filter (lambda (ee) (or (fp-entry-air? ee) (eq? (fp-entry-sym ee) 'colossus)))
                   enemy-entries))
         (define air-only-cands (filter unit-air-only? non-tank-u))
         (define base-main-u (filter (lambda (u) (not (unit-air-only? u))) non-tank-u))
         ;; Only peel air-only units into a separate batch when justified by >=4-unit cohorts, pure air-only squad, or separate air target
         (define merge-air-into-main?
           (or (null? enemy-entries)
               (and (null? gnd-enemies) (pair? base-main-u))
               (and (pair? aa-targets)
                    (or (and (< (length air-only-cands) 4) ; pro-data: <4 air-only units merge with dual-domain AA focus
                             (ormap unit-can-hit-air? base-main-u))
                        (and (pair? base-main-u)
                             (< (length base-main-u) 4) ; pro-data: <4 dual-domain AA (e.g. BCs) merge with Vikings in unison
                             (andmap unit-can-hit-air? base-main-u))))))
         (define peel-air-only?
           (and (not merge-air-into-main?)
                (pair? air-only-cands)
                (or (and (null? base-main-u) (pair? aa-targets))
                    (and (pair? gnd-enemies)
                         (or (null? base-main-u)
                             (pair? aa-targets)
                             (and (>= (length air-only-cands) 4) ; pro-data: >=4 air-only & >=4 ground units required for standoff peel
                                  (>= (length base-main-u) 4)))))))
         (define air-only-u (if peel-air-only? air-only-cands '()))
         (define main-u
           (cond
             [(null? enemy-entries) non-tank-u]
             [(null? gnd-enemies)
              (filter unit-can-hit-air? (if peel-air-only? base-main-u non-tank-u))]
             [merge-air-into-main? (append air-only-cands base-main-u)]
             [else base-main-u]))

         ;; 0. Sieged Tanks (strict >=2.0t..<=13.0t range & <=1.65t friendly-Bio splash-safe focus-fire)
         (define covering-fire? #f)
         (when (and (> rem 0) (pair? tank-u))
           (define ag-tank (frame-perception-ally-ground-grid fp))
           (define eg-tank (frame-perception-enemy-ground-grid fp))
           ;; Targets blocked only by the melee approach margin may clear
           ;; before a reloading gun can fire. They remain illegal shots.
           (define lead-only (make-hasheqv))
           ;; Siege Tanks cannot move to complete another gun's attack order.
           ;; Keep the firing arcs from the range check for each safe target.
           (define guns-in-range (make-hasheq))
           (define-values (deeper-safe-es fallback-safe-es any-unsafe-in-rng?)
             (for/fold ([deep '()] [fb '()] [any-uns? #f]) ([ee (in-list gnd-enemies)])
               (define ex0 (fp-entry-x ee))
               (define ey0 (fp-entry-y ee))
               (define-values (guns deeper-5-13?)
                 (for/fold ([guns '()] [dp? #f]) ([tu (in-list tank-u)])
                   (define-values (tx0 ty0) (uh-xy tu scx scy))
                   (define d0 (dist2d tx0 ty0 ex0 ey0))
                   (if (and (fl>= d0 2.0) (fl<= d0 13.0)) ; physics: Siege Tank firing band
                       (values (cons tu guns) (or dp? (fl>= d0 5.0))) ; physics: deeper splash-safe band
                       (values guns dp?))))
               (cond
                 [(null? guns) (values deep fb any-uns?)]
                 [else
                  (define is-melee-e? (melee-enemy-entry? ee))
                  (define tank-ff-scan-r (if is-melee-e? 2.65 1.65)) ; physics: 2.65t lead guard for charging melee vs 1.65t Tank blast radius
                  (define-values (f-cnt f-bio-cnt f-sup)
                    (for/fold ([fc 0] [fbc 0] [fs 0.0])
                              ([ae (in-list (fp-grid-query-radius ag-tank ex0 ey0 tank-ff-scan-r #:include-bldgs? #f))])
                      (define as (fp-entry-sym ae))
                      (define da (dist2d ex0 ey0 (fp-entry-x ae) (fp-entry-y ae)))
                      (define in-blast? (fl<= da 1.65)) ; physics: 1.65t >= 1.6t Siege Tank splash radius
                      (values (if in-blast? (+ fc 1) fc)
                              (if (memq as '(marine marauder ghost reaper scv)) (+ fbc 1) fbc)
                              (if in-blast? (fl+ fs (fp-entry-sup ae)) fs))))
                  (define e-sup
                    (for/fold ([es 0.0])
                              ([oe (in-list (fp-grid-query-radius eg-tank ex0 ey0 1.65 #:include-bldgs? #t))]) ; physics: 1.65t Tank blast radius
                      (fl+ es (if (fp-entry-bldg? oe) 3.0 (fp-entry-sup oe))))) ; pro-data: 3.0 supply equivalent for ground structures
                  (define unsafe-splash?
                    (or (>= f-cnt 2) ; physics: >=2 friendly ground units inside 1.65t blast radius
                        (and (fl> f-sup 0.0) (not (fl< f-sup (fl* 0.45 e-sup)))) ; governor-param: <0.45x friendly/enemy supply splash gate
                        (and is-melee-e? (>= f-bio-cnt 1)))) ; physics: never shell charging melee enemy closing on friendly Bio
                  (cond
                    [unsafe-splash?
                     (when (and is-melee-e? (zero? f-cnt) (positive? (fp-entry-tag ee))
                                (point-in-budget-viewport? budget ex0 ey0))
                       (hash-set! lead-only (fp-entry-tag ee) #t))
                     (values deep fb #t)]
                    [else
                     (hash-set! guns-in-range ee (reverse guns))
                     (if (and (= f-cnt 0) deeper-5-13?)
                         (values (cons ee deep) fb any-uns?)
                         (values deep (cons ee fb) any-uns?))])])))
           (define (unassigned? u)
             (define tag (uh-tag u))
             (not (or (hash-has-key? local-acted tag) (hash-has-key? acted-tags tag))))
           ;; Prefer shared fire within a safe band. Never let an invisible
           ;; target with more guns in range displace a legal shot.
           (define (shared-targets entries)
             (for/fold ([best '()] [size 0] #:result best)
                       ([ee (in-list entries)]
                        #:do [(define enemy (fp-entry-unit ee))]
                        #:when (and (positive? (fp-entry-tag ee))
                                    (not (eqv? (hash-ref enemy 'cloak 0) 1)) ; physics: undetected
                                    (not (hash-ref enemy 'snapshot? #f))
                                    (eqv? (hash-ref enemy 'display-type 1) 1) ; physics: visible
                                    (point-in-budget-viewport? budget (fp-entry-x ee) (fp-entry-y ee))))
               (define n (count unassigned? (hash-ref guns-in-range ee)))
               (cond [(> n size) (values (list ee) n)]
                     [(and (positive? n) (= n size)) (values (cons ee best) n)]
                     [else (values best size)])))
           (define (shot-options)
             (define deep (shared-targets deeper-safe-es))
             (if (pair? deep) deep (shared-targets fallback-safe-es)))
           (define safe-tank-es (shot-options))
           (define tfe0 (select-squad-focus-enemy tank-u safe-tank-es scx scy #:nuke-points active-nuke-pts))
           (define safe-redirect-bldg
             (and (not tfe0)
                  any-unsafe-in-rng?
                  (for/fold ([best-b #f] [best-sc 999999.0] #:result best-b)
                            ([ee (in-list safe-tank-es)])
                    (define euh (fp-entry-unit ee))
                    (define ex0 (fp-entry-x ee))
                    (define ey0 (fp-entry-y ee))
                    (if (and (fp-entry-bldg? ee)
                             (> (fp-entry-tag ee) 0)
                             (not (entry-is-creep-tumor? ee))
                             (not (and (hash? euh)
                                       (or (eq? (hash-ref euh 'snapshot? #f) #t)
                                           (eqv? (hash-ref euh 'display-type 1) 2)))) ; physics: 2 = SC2 fog snapshot
                             (point-in-budget-viewport? budget ex0 ey0))
                        (let* ([ehp0 (fp-unit-total-hp euh 400.0)] ; physics: nominal structure HP
                               [sc0 (fl+ (fl* 0.5 (dist2d scx scy ex0 ey0)) (fl* 0.02 ehp0))]) ; governor-param: distance + EHP redirect tie-break
                          (if (fl< sc0 best-sc)
                              (values ee sc0)
                              (values best-b best-sc)))
                        (values best-b best-sc)))))
           (define tfe (or tfe0 safe-redirect-bldg))
           (cond
             [(and tfe (point-in-budget-viewport? budget (fp-entry-x tfe) (fp-entry-y tfe)))
              (define reserved (+ reserve-batches (if (pair? main-u) 1 0) (if (pair? air-only-u) 1 0)))
              (let shoot ([target tfe] [pending tank-u])
                (define guns (filter unassigned? (hash-ref guns-in-range target)))
                (define before-shot rem)
                (try-emit!
                 (tactical-command-batch sid 'viewport-box #t
                                         'batch-attack-unit 'attack
                                         (map uh-tag guns) (fp-entry-tag target) #f #f #f))
                (when (< rem before-shot)
                  (set! covering-fire? #t)
                  (when (and (> rem reserved) (< (length guns) (length pending)))
                    (define rest (filter unassigned? pending))
                    (define next (select-squad-focus-enemy rest (shot-options) scx scy #:nuke-points active-nuke-pts))
                    (when next (shoot next rest)))))]
             [(and (not tfe) any-unsafe-in-rng?)
              (define unsiege-tags
                (for/fold ([acc '()] #:result (reverse acc)) ([tu (in-list tank-u)])
                  (define uid (uh-tag tu))
                  (define trk (and (in-progress-order-ledger? oledger) (order-ledger-unit-active-order oledger uid)))
                  (define mode-dwell-ok?
                    (or (not (squad-ability-state? ability-st))
                        (>= (- frame (hash-ref (squad-ability-state-mode-last-frame-ht ability-st) uid -9999)) 36))) ; governor-param: 36f minimum siege dwell before melee-overrun unsiege
                  (define recent-unsiege?
                    (or (memv 390 (unit-order-ability-ids-micro tu)) ; physics: SC2 390 MORPH_UNSIEGE active
                        (and (tracked-order? trk)
                             (eq? (tracked-order-ability-sym trk) 'unsiege)
                             (<= (- frame (tracked-order-issued-frame trk)) 36)))) ; physics: 36f unsiege reissue guard
                  (define-values (tx0 ty0) (uh-xy tu scx scy))
                  (define melee-ff-contact?
                    (for/or ([ee (in-list gnd-enemies)] #:when (melee-enemy-entry? ee))
                      (define ex0 (fp-entry-x ee))
                      (define ey0 (fp-entry-y ee))
                      (define d0 (dist2d tx0 ty0 ex0 ey0))
                      (or (fl<= d0 5.5) ; physics: <=5.5t close melee contact on Sieged Tank
                          (and (fl<= d0 13.0) ; physics: <=13.0t Sieged Tank splash range
                               (>= (for/sum ([ae (in-list (fp-grid-query-radius ag-tank ex0 ey0 1.8 #:include-bldgs? #f))]) ; physics: <=1.8t melee-Bio contact
                                     (if (memq (fp-entry-sym ae) '(marine marauder ghost reaper scv)) 1 0))
                                   2))))) ; pro-data: >=2 friendly Bio units hugged by melee triggers unsiege
                  (define recheck-before-shot?
                    (and (positive? (hash-count lead-only))
                         (fl> (uh-weapon-cooldown-frames tu) (exact->inexact ONSCREEN-MICRO-BEAT-FRAMES))
                         (fp-grid-ormap-within
                          eg-tank tx0 ty0 13.0 ; physics: siege range
                          (lambda (e d2) (and (fl>= d2 4.0) (hash-ref lead-only (fp-entry-tag e) #f)))
                          #:include-bldgs? #f)
                         (not (fp-grid-ormap-within
                               eg-tank tx0 ty0 2.2 ; physics: minimum range plus contact margin
                               (lambda (e _) (fp-entry-combat? e))
                               #:include-bldgs? #f))))
                  (if (and (> uid 0)
                           (not (hash-has-key? acted-tags uid))
                           (not (hash-has-key? local-acted uid))
                           mode-dwell-ok?
                           (not recent-unsiege?)
                           melee-ff-contact?
                           (not recheck-before-shot?))
                      (cons uid acc)
                      acc)))
              (when (pair? unsiege-tags)
                (define select
                  (cond [(null? (cdr unsiege-tags)) 'single-caster]
                        [(= (length unsiege-tags) (length tank-u)) 'viewport-type-click]
                        [else 'viewport-box]))
                (try-emit!
                 (tactical-command-batch sid select #t 'batch-ability-no-target 'unsiege
                                         unsiege-tags 0 #f #f #f))
                (for ([uid (in-list unsiege-tags)] #:when (hash-has-key? local-acted uid))
                  (hash-set! acted-tags uid #t)
                  (when (squad-ability-state? ability-st)
                    (request-tank-mode! (squad-ability-state-mode-last-frame-ht ability-st) uid frame 'escape))))]))

         ;; W61-P1-3C: Reserve 1 micro batch ahead of air-only & ground wings when >=2 ready Tempests have a 14.5t viewport target
         (define tempest-batch-reserved?
           (let ([rdy-tps (filter (lambda (u)
                                    (and (eq? (uh-sym u) 'tempest)
                                         (fl< (uh-weapon-cooldown-frames u) TEMPEST-AIR-KITE-MIN-CD-FRAMES)))
                                  main-u)])
             (and (>= (length rdy-tps) 2) ; pro-data: >=2 ready Tempests reserve 1 focus-fire batch
                  (for/or ([ee (in-list enemy-entries)])
                    (define ex0 (fp-entry-x ee))
                    (define ey0 (fp-entry-y ee))
                    (and (> (fp-entry-tag ee) 0)
                         (not (entry-is-spawned-submunition? ee))
                         (entry-is-armed-or-tactical-threat? ee)
                         (point-in-budget-viewport? budget ex0 ey0)
                         (for/or ([tu (in-list rdy-tps)])
                           (define-values (tx0 ty0) (uh-xy tu scx scy))
                           (define eff-r (can-unit-attack-entry? tu ee tx0 ty0))
                           (and eff-r (fl<= (dist2d tx0 ty0 ex0 ey0) (flmax 14.5 (fl+ eff-r 1.0)))))))))) ; physics: <=14.5t Tempest focus envelope

         ;; 1. Air-only units (Corruptor, Viking Fighter, Phoenix)
         (when (and (> rem (if tempest-batch-reserved? 1 0)) (pair? air-only-u))
           (define raw-air-fe (select-squad-focus-enemy air-only-u aa-targets scx scy #:nuke-points active-nuke-pts))
           (define any-viking-ao?
             (for/or ([au (in-list air-only-u)]) (eq? (uh-mode-sym au) 'viking)))
           (define any-corruptor-ao?
             (for/or ([au (in-list air-only-u)]) (eq? (uh-sym au) 'corruptor)))
           (define ao-standoff-sym (if any-viking-ao? 'viking 'corruptor))
           (define raw-vk-st
             (and (or any-viking-ao? any-corruptor-ao?)
                  raw-air-fe
                  (viking-tempest-cannon-standoff-pt fp scx scy raw-air-fe st #:unit-sym ao-standoff-sym)))
           (define edge-tempest-fe
             (and raw-vk-st
                  any-viking-ao?
                  (not (vector-ref raw-vk-st 2))
                  (for/or ([te2 (in-list air-enemies)])
                    (and (eq? (fp-entry-sym te2) 'tempest)
                         (let ([st2 (viking-tempest-cannon-standoff-pt fp scx scy te2 st #:unit-sym 'viking)])
                           (and (or (not st2) (vector-ref st2 2)) te2))))))
           (define air-fe (or edge-tempest-fe raw-air-fe))
           (define deep-cannon-hold-st
             (and raw-vk-st (not (vector-ref raw-vk-st 2)) (not edge-tempest-fe) raw-vk-st))
           ;; W57-P0-1: Batched Viking 9t vs <=6t air-kiting against Battlecruiser/VoidRay/Mutalisk/Corruptor/Phoenix/Banshee
           (define-values (ao-vk-cool ao-vk-ready ao-vk-kpts)
             (if (and any-viking-ao? (not deep-cannon-hold-st) (pair? air-enemies))
                 (for/fold ([cool '()] [rdy '()] [kpts '()]) ([au (in-list air-only-u)])
                   (define-values (aux auy) (uh-xy au scx scy))
                   (define kpt
                     (and (eq? (uh-mode-sym au) 'viking)
                          (fl>= (uh-weapon-cooldown-frames au) VIKING-AIR-KITE-MIN-CD-FRAMES)
                          (viking-air-kite-step-pt aux auy air-enemies)))
                   (if kpt
                       (values (cons au cool) rdy (cons kpt kpts))
                       (values cool (cons au rdy) kpts)))
                 (values '() air-only-u '())))
           (define ao-split-kite?
             (and (pair? ao-vk-cool)
                  (or (null? ao-vk-ready)
                      (< (length air-only-u) 4) ; pro-data: <4 small air skirmish splits naturally
                      (and (>= (length ao-vk-cool) 4) ; pro-data: >=4 batched cooling Viking cohort kites cleanly (FP-8)
                           (>= (length ao-vk-ready) 4)))))
           (define ao-full-kite?
             (and (pair? ao-vk-cool)
                  (not ao-split-kite?)
                  (>= (length ao-vk-cool) 4) ; pro-data: >=4 cooling Vikings step back as unified cohort when <4 ready
                  (< (length ao-vk-ready) 4)))
           (define (emit-ao-kite-move! us kpts)
             (define kn (exact->inexact (max 1 (length kpts))))
             (define-values (ksx ksy)
               (for/fold ([sx 0.0] [sy 0.0]) ([kp (in-list kpts)])
                 (values (fl+ sx (car kp)) (fl+ sy (cdr kp)))))
             (try-emit-point! 'batch-move 'move (map uh-tag us)
                              (clamp-playable (fl/ ksx kn))
                              (clamp-playable (fl/ ksy kn))))
           (cond
             [deep-cannon-hold-st
              (emit-capital-standoff! air-only-u deep-cannon-hold-st)]
             [ao-full-kite?
              (emit-ao-kite-move! air-only-u ao-vk-kpts)]
             [ao-split-kite?
              (when (and (> rem 0) (pair? ao-vk-ready))
                (define rdy-fe (select-squad-focus-enemy ao-vk-ready air-enemies scx scy #:nuke-points active-nuke-pts))
                (cond
                  [(and rdy-fe (point-in-budget-viewport? budget (fp-entry-x rdy-fe) (fp-entry-y rdy-fe)))
                   (try-emit!
                    (tactical-command-batch sid 'viewport-box #t
                                            'batch-attack-unit 'attack
                                            (map uh-tag ao-vk-ready) (fp-entry-tag rdy-fe) #f #f #f))]
                  [else
                   (define ae0 (car air-enemies))
                   (try-emit-point! 'batch-attack-pos 'attack (map uh-tag ao-vk-ready)
                                    (fp-entry-x ae0) (fp-entry-y ae0))]))
              (when (> rem 0)
                (emit-ao-kite-move! ao-vk-cool ao-vk-kpts))]
             [(and air-fe (point-in-budget-viewport? budget (fp-entry-x air-fe) (fp-entry-y air-fe)))
              (try-emit!
               (tactical-command-batch sid 'viewport-box #t
                                       'batch-attack-unit 'attack
                                       (map uh-tag air-only-u) (fp-entry-tag air-fe) #f #f #f))]
             [(pair? air-enemies)
              (define ae0 (car air-enemies))
              (try-emit-point! 'batch-attack-pos 'attack (map uh-tag air-only-u)
                               (fp-entry-x ae0) (fp-entry-y ae0))]
             [(null? enemy-entries)
              (try-emit-point! 'batch-attack-pos 'attack (map uh-tag air-only-u) ex ey)]
             [(and (pair? main-u) (= rem 1))
              ;; Air has nothing to shoot. Save the last command for ground combat.
              (void)]
             ;; Fighter mode cannot fire at a ground target. Approach the
             ;; assigned mineral line so the mode controller can deploy.
             ;; Keep normal cover orders for escorts and mixed groups.
             [(and raid-priority? (eq? st 'commit)
                   (andmap (lambda (u) (eq? (uh-sym u) 'liberator)) air-only-u)
                   (andmap (lambda (u) (memq (uh-sym u) '(liberator liberator-ag))) vis-units)
                   (not (for/or ([ee (in-list gnd-enemies)])
                          (fl> (sim-unit-profile-air-range
                                (lookup-sim-unit-profile (fp-entry-sym ee))) 0.0))))
              (try-emit-point! 'batch-move 'move (map uh-tag air-only-u)
                               (squad-record-objective-x sq) (squad-record-objective-y sq))]
             [else
              ;; Only ground enemies present -> keep >=4 air-only units safely 3.0t behind army
              (try-emit-point! 'batch-move 'move (map uh-tag air-only-u)
                               (fl- scx (fl* 3.0 fux)) ; physics: 3.0t air-only rear standoff
                               (fl- scy (fl* 3.0 fuy)))]))

         ;; 1b. W56-P1-4 & W58-P0-2B: Tempest Outnumbered Standoff, 14t Cooldown Kite & High-Value Artillery Focus-Fire
         (define raw-tempest-u (filter (lambda (u) (eq? (uh-sym u) 'tempest)) main-u))
         (define non-tempest-main-u (filter (lambda (u) (not (eq? (uh-sym u) 'tempest))) main-u))
         (define tp-outnum-st-pt
           (and (> rem 0)
                (pair? raw-tempest-u)
                (or (null? non-tempest-main-u)
                    (and (>= (length raw-tempest-u) (if (>= total-combat-cnt 8) 4 2)) ; pro-data: FP-8 cohort floor
                         (>= (length non-tempest-main-u) 2)))
                (tempest-outnumbered-standoff-pt fp scx scy enemy-entries st)))
         (cond
           [tp-outnum-st-pt
            (try-emit-point! 'batch-move 'move (map uh-tag raw-tempest-u)
                             (car tp-outnum-st-pt) (cdr tp-outnum-st-pt))
            (set! raw-tempest-u '())
            (set! main-u non-tempest-main-u)]
           [(and (> rem 0) (pair? raw-tempest-u))
            (define-values (tp-cool tp-rdy tp-kpts)
              (for/fold ([cool '()] [rdy '()] [kpts '()]) ([tu (in-list raw-tempest-u)])
                (define-values (tx0 ty0) (uh-xy tu scx scy))
                (define kpt
                  (and (fl>= (uh-weapon-cooldown-frames tu) TEMPEST-AIR-KITE-MIN-CD-FRAMES)
                       (tempest-kite-step-pt tx0 ty0 enemy-entries)))
                (if kpt
                    (values (cons tu cool) rdy (cons kpt kpts))
                    (values cool (cons tu rdy) kpts))))
            (define tp-kite-min (if (>= total-combat-cnt 8) 4 2)) ; pro-data: >=4 FP-8 cohort when live-combat >= 8
            (define tp-split-kite?
              (and (pair? tp-cool)
                   (null? non-tempest-main-u)
                   (or (null? tp-rdy)
                       (< (length raw-tempest-u) 4)
                       (and (>= (length tp-cool) tp-kite-min)
                            (>= (length tp-rdy) tp-kite-min)))))
            (when tp-split-kite?
              (define kn (exact->inexact (max 1 (length tp-kpts))))
              (define-values (ksx ksy)
                (for/fold ([sx 0.0] [sy 0.0]) ([kp (in-list tp-kpts)])
                  (values (fl+ sx (car kp)) (fl+ sy (cdr kp)))))
              (try-emit-point! 'batch-move 'move (map uh-tag tp-cool)
                               (clamp-playable (fl/ ksx kn)) (clamp-playable (fl/ ksy kn)))
              (set! raw-tempest-u tp-rdy)
              (set! main-u (append non-tempest-main-u tp-rdy)))])
         ;; W59-P1-5C & W61-P1-3C: Enforce batched batch-attack-unit focus-fire for >=2 Tempests
         ;; (with unified non-kiting Tempest cohort so staggered cooldowns never collapse <2 or leak
         ;; into ground commit-wings batch-attack-pos!), reserving 1 batch ahead of ground wings!
         (define-values (ready-tempest-u non-ready-tempest-u)
           (partition (lambda (tu) (fl< (uh-weapon-cooldown-frames tu) TEMPEST-AIR-KITE-MIN-CD-FRAMES))
                      raw-tempest-u))
         (define focus-tempest-u
           (cond
             [(null? non-tempest-main-u)
              (if (pair? ready-tempest-u) ready-tempest-u raw-tempest-u)]
             [(>= (length raw-tempest-u) 2) raw-tempest-u] ; pro-data: keep >=2 non-kiting Tempests unified on batch-attack-unit
             [else ready-tempest-u]))
         (define (tempest-entry-in-focus-range? ee)
           (define ex0 (fp-entry-x ee))
           (define ey0 (fp-entry-y ee))
           (and (> (fp-entry-tag ee) 0)
                (point-in-budget-viewport? budget ex0 ey0)
                (for/or ([tu (in-list focus-tempest-u)])
                  (define-values (tx0 ty0) (uh-xy tu scx scy))
                  (define eff-r (can-unit-attack-entry? tu ee tx0 ty0))
                  (and eff-r
                       (fl<= (dist2d tx0 ty0 ex0 ey0)
                             (flmax 14.5 (fl+ eff-r 1.0))))))) ; physics: <=14.5t Tempest focus envelope (15.0t vs 14t air capitals)
         (define tempest-hv-in-rng
           (if (null? focus-tempest-u)
               '()
               (filter (lambda (ee)
                         (define-values (cs0 rs0) (entry-canonical-and-raw-sym ee))
                         (and (or (memq cs0 TEMPEST-HIGH-VALUE-FOCUS-SYMS)
                                  (memq rs0 TEMPEST-HIGH-VALUE-FOCUS-SYMS))
                              (tempest-entry-in-focus-range? ee)))
                       enemy-entries)))
         (define tempest-any-in-rng
           (if (or (null? focus-tempest-u) (pair? tempest-hv-in-rng))
               '()
               (filter (lambda (ee)
                         (and (not (entry-is-spawned-submunition? ee))
                              (entry-is-armed-or-tactical-threat? ee)
                              (tempest-entry-in-focus-range? ee)))
                       enemy-entries)))
         (define tempest-focus-cands
           (if (pair? tempest-hv-in-rng) tempest-hv-in-rng tempest-any-in-rng))
         (define peel-tempests?
           (and (> rem 0)
                (pair? focus-tempest-u)
                (pair? tempest-focus-cands)
                (or (null? non-tempest-main-u)
                    (>= (length focus-tempest-u) 2)))) ; pro-data: >=2 Tempests (8+ supply) batch-attack-unit cleanly (0 FP-8 1u spam)
         (when peel-tempests?
           (define tp-fe
             (select-squad-focus-enemy focus-tempest-u tempest-focus-cands scx scy #:nuke-points active-nuke-pts))
           (when (and tp-fe (point-in-budget-viewport? budget (fp-entry-x tp-fe) (fp-entry-y tp-fe)))
             (try-emit!
              (tactical-command-batch sid 'viewport-box #t
                                      'batch-attack-unit 'attack
                                      (map uh-tag focus-tempest-u) (fp-entry-tag tp-fe) #f #f #f))
             (define rem-main
               (if (eq? focus-tempest-u raw-tempest-u)
                   non-tempest-main-u
                   (append non-tempest-main-u non-ready-tempest-u)))
             (set! main-u
                   (if (and (= (length rem-main) 1) (>= total-combat-cnt 4)) ; pro-data: suppress 1u remainder spam
                       '()
                       rem-main))))

         ;; 1c. Brood Lord AA-Umbilical Leash (<=4.5t of Corruptor/Hydra/Queen/Spore escort) & 9.5..10.0t Kite Standoff
         (define raw-bl-u (filter (lambda (u) (memq (uh-sym u) '(brood-lord broodlord))) main-u))
         (define non-bl-main-u (filter (lambda (u) (not (memq (uh-sym u) '(brood-lord broodlord)))) main-u))
         (when (and (> rem 0) (pair? raw-bl-u))
           (define-values (bl-leash-u bl-ready-u bl-pts)
             (for/fold ([lsh '()] [rdy '()] [pts '()]) ([bu (in-list raw-bl-u)])
               (define-values (bx0 by0) (uh-xy bu scx scy))
               (define uvec
                 (brood-lord-aa-umbilical-target-pt
                  fp bx0 by0 ex ey enemy-entries
                  #:ally-units vis-units
                  #:owm-unit-counts owm-uc-on
                  #:cooldown-frames (uh-weapon-cooldown-frames bu)))
               (if (and uvec (vector-ref uvec 4))
                   (values (cons bu lsh) rdy (cons (cons (vector-ref uvec 0) (vector-ref uvec 1)) pts))
                   (values lsh (cons bu rdy) pts))))
           (define bl-min-cohort (if (>= total-combat-cnt 8) 4 2)) ; pro-data: >=4 FP-8 cohort floor when live-combat >= 8
           (when (and (pair? bl-leash-u)
                      (or (null? non-bl-main-u)
                          (< total-combat-cnt 4)
                          (and (>= (length bl-leash-u) bl-min-cohort)
                               (or (null? bl-ready-u) (>= (length bl-ready-u) 2)))
                          (and (>= (length raw-bl-u) 2) (>= (length non-bl-main-u) 2))))
             (define bn (exact->inexact (max 1 (length bl-pts))))
             (define-values (bsx bsy)
               (for/fold ([sx 0.0] [sy 0.0]) ([bp (in-list bl-pts)])
                 (values (fl+ sx (car bp)) (fl+ sy (cdr bp)))))
             (define emit-bls (if (< (length bl-leash-u) 2) raw-bl-u bl-leash-u))
             (when (or (< total-combat-cnt 4) (>= (length emit-bls) 2))
               (try-emit-point! 'batch-move 'move (map uh-tag emit-bls)
                                (clamp-playable (fl/ bsx bn))
                                (clamp-playable (fl/ bsy bn)))
               (set! main-u (if (eq? emit-bls raw-bl-u) non-bl-main-u (append non-bl-main-u bl-ready-u))))))

         ;; 2. Ground & Dual-domain units (W56-P1-5: Baneling Light-target priority for >=2 Banes or Ling+Bane melee cohort)
         (define raw-bane-u (filter (lambda (u) (eq? (uh-sym u) 'baneling)) main-u))
         (define raw-core-u (filter (lambda (u) (not (eq? (uh-sym u) 'baneling))) main-u))
         (define-values (light-es-all near-light-es contact-distance closest-light)
           (splash-contacts fp raw-bane-u gnd-enemies))
         (define peel-banes?
           (and (pair? raw-bane-u)
                (or (null? raw-core-u)
                    (and (>= (length raw-bane-u) 4) ; pro-data: >=4 Banelings & >=4 core units always split cleanly
                         (>= (length raw-core-u) 4))
                    (and (pair? near-light-es)
                         (>= (length raw-bane-u) 2) ; pro-data: >=2 Banelings peel onto Light Bio/Hydra/Worker clusters (0 FP-8 1u spam)
                         (or (< total-combat-cnt 4)
                             (>= (length raw-core-u) 2)))))) ; pro-data: never leave 1-unit core remainder when total >= 4
         ;; When a lone Baneling fights alongside >=3 melee Zerglings with Light targets nearby, group Ling+Bane (>=4 cohort) on Light!
         (define raw-ling-u (filter (lambda (u) (eq? (uh-sym u) 'zergling)) raw-core-u))
         (define non-ling-core-u (filter (lambda (u) (not (eq? (uh-sym u) 'zergling))) raw-core-u))
         (define peel-ling-bane-light?
           (and (not peel-banes?)
                (pair? raw-bane-u)
                (pair? near-light-es)
                (pair? raw-ling-u)
                (>= (+ (length raw-bane-u) (length raw-ling-u)) 4) ; pro-data: >=4 melee Ling+Bane cohort preserves FP-8 batching
                (or (null? non-ling-core-u)
                    (>= (length non-ling-core-u) 2)))) ; pro-data: avoid 1-unit remainder
         (define bane-u (if peel-banes? raw-bane-u '()))
         (define ling-bane-u (if peel-ling-bane-light? (append raw-bane-u raw-ling-u) '()))
         (define core-u
           (cond
             [peel-banes? raw-core-u]
             [peel-ling-bane-light? non-ling-core-u]
             [else main-u]))
         (when (and (> rem 0) (pair? bane-u))
           (define eff-light-es (if (pair? near-light-es) near-light-es light-es-all))
           (cond
             [(pair? eff-light-es)
              (define-values (best-le distance lcx lcy)
                (splash-focus fp bane-u eff-light-es contact-distance scx scy))
              (define blx (fp-entry-x best-le))
              (define bly (fp-entry-y best-le))
              ;; Test contact with the selected splash target. A stray
              ;; unit outside that group cannot redirect the entire batch.
              (cond
                [(fl> distance 2.2) ; physics: Baneling splash radius
                 (try-emit-point! 'batch-move 'move (map uh-tag bane-u) lcx lcy)]
                [(point-in-budget-viewport? budget blx bly)
                 (try-emit!
                  (tactical-command-batch sid 'viewport-box #t
                                          'batch-attack-unit 'attack
                                          (map uh-tag bane-u) (fp-entry-tag best-le) #f #f #f))]
                [else
                 (try-emit-point! 'batch-attack-pos 'attack (map uh-tag bane-u) lcx lcy)])]
             ;; Leave a lone armored unit to the ground fighters. Break an
             ;; existing attack even when only one order fits. Otherwise
             ;; leave the last order for the fighters and any reserved kite.
             [(and (pair? gnd-enemies) (null? (cdr gnd-enemies))
                   (let ([e (car gnd-enemies)])
                     (and (not (fp-entry-bldg? e))
                          (eqv? (hash-ref (fp-entry-unit e) 'display-type 1) 1)
                          (sc2-unit-attr-has-any? (fp-entry-sym e) SC2-UNIT-ATTR-ARMORED)))
                   (ormap unit-can-hit-ground? core-u))
              (when (or (>= (- rem reserve-batches) 2)
                        (for/or ([u (in-list bane-u)])
                          (memv (hash-ref u 'order-ability-id 0) '(23 3674)))) ; physics: attack orders
                (try-emit-point! 'batch-move 'move (map uh-tag bane-u) scx scy))]
             [else
              (try-emit-point! 'batch-attack-pos 'attack (map uh-tag bane-u) ex ey)]))
         (when (and (> rem 0) (pair? ling-bane-u))
           (define near-le closest-light)
           (if (point-in-budget-viewport? budget (fp-entry-x near-le) (fp-entry-y near-le))
               (try-emit!
                (tactical-command-batch sid 'viewport-box #t
                                        'batch-attack-unit 'attack
                                        (map uh-tag ling-bane-u) (fp-entry-tag near-le) #f #f #f))
               (try-emit-point! 'batch-attack-pos 'attack (map uh-tag ling-bane-u)
                                (fp-entry-x near-le) (fp-entry-y near-le))))

         (when (and (> rem 0) (pair? core-u))
           (define ling-worker
             (and (eq? sid 'main-army) (eq? st 'commit)
                  (andmap (lambda (u) (eq? (uh-sym u) 'zergling)) vis-units)
                  (let ([z (hash-ref (car core-u) 'z #f)])
                    (and (real? z)
                         (exposed-mineral-worker enemy-entries budget scx scy (exact->inexact z))))))
           (define (focus contacts)
             (select-squad-focus-enemy core-u contacts scx scy
                                       #:nuke-points active-nuke-pts
                                       #:harass-worker-priority? harass-worker-focus-on?))
           ;; A valuable secondary raider can itself win the focus vote.
           ;; Choose the intercept first so distant units do not follow it.
           (define best (or ling-worker (focus enemy-entries)))
           (define preferred
             (if (and best (miners-exposed? best)
                      (not (nuke-channel-ghost-entry? best active-nuke-pts)))
                 (or (focus (filter-not (lambda (e) (hash-ref secondary-raiders (fp-entry-tag e) #f))
                                        enemy-entries))
                     best)
                 best))
           ;; Keep nearby defenders at the second line while workers are
           ;; exposed. A reinforcement outside contact stays on the primary.
           (define (local? u e)
             (and (hash-ref field-fighters (uh-tag u) #f)
                  (not (guard-contact? u preferred)) (guard-contact? u e)))
           (define local-target
             (and secondary-raiders preferred
                  (not (nuke-channel-ghost-entry? preferred active-nuke-pts))
                  (focus
                   (for/list ([e (in-list enemy-entries)]
                              #:when (and (miners-exposed? e)
                                          (fp-entry-combat? e)
                                          (point-in-budget-viewport? budget (fp-entry-x e) (fp-entry-y e))
                                          (for/or ([u (in-list core-u)]) (local? u e))))
                     e))))
           (define normal-focus
             (cond
               [local-target
                (define-values (guards others)
                  (partition (lambda (u) (local? u local-target)) core-u))
                (cond
                  [(null? others) local-target]
                  [else
                   (when (> (- rem reserve-batches) 1)
                     (try-emit!
                      (tactical-command-batch sid 'viewport-box #t 'batch-attack-unit 'attack
                                              (map uh-tag guards) (fp-entry-tag local-target) #f #f #f)))
                   (set! core-u others)
                   preferred])]
               [else preferred]))
           (define fe
             (if (and flame-center (memq normal-focus raid-miners))
                 (hellion-line-focus raid-miners normal-focus scx scy
                                     (car flame-center) (cdr flame-center))
                 normal-focus))
           (define pure-tempest-core?
             (for/and ([u (in-list core-u)]) (eq? (uh-sym u) 'tempest)))
           (define urgent-focus-snipe?
             (and fe
                  (let* ([fsym (fp-entry-sym fe)]
                         [fu (fp-entry-unit fe)]
                         [fhp (fp-unit-total-hp fu 100.0)] ; physics: fallback unit HP
                         [fmhp (flmax 1.0 (flmax fhp (fp-unit-max-total-hp fu)))])
                    (or pure-tempest-core? ; W56-P1-4: Tempests always prefer batch-attack-unit focus-fire over ground A-move
                        ling-worker
                        (and harass-worker-focus-on?
                             (memq fsym '(scv probe drone drone-burrowed)))
                        (nuke-channel-ghost-entry? fe active-nuke-pts)
                        (memq fsym '(baneling widow-mine-burrowed nydus-canal nydus-worm warp-prism warp-prism-phasing))
                        (and (memq fsym HIGH-VALUE-CAPITAL-SHIP-SYMS)
                             (let ([aa-ranged-cnt
                                    (for/sum ([u (in-list core-u)])
                                      (if (memq (uh-sym u) RANGED-AA-COHORT-SYMS) 1 0))])
                               (or (>= aa-ranged-cnt 4) ; pro-data: >=4 ranged AA cohort focuses capital ship in unison (FP8 clean)
                                   (and (> aa-ranged-cnt 0) (andmap unit-can-hit-air? core-u)))))
                        (fl<= (fl/ fhp fmhp) 0.35))))) ; physics: <=35% EHP lethal finish
           (define has-splash-or-army-front?
             (or (not fe)
                 (>= (length gnd-enemies) 6) ; pro-data: >=6 ground enemies warrants 2-wing concave arc
                 (>= (length air-enemies) 4) ; pro-data: >=4 air enemies warrants 2-wing air concave arc
                 (for/or ([ee (in-list enemy-entries)])
                   (memq (fp-entry-sym ee)
                         '(siege-tank-sieged siege-tank lurker-burrowed lurker-mp-burrowed
                           colossus archon high-templar disruptor planetary-fortress bunker widow-mine-burrowed
                           thor thor-ap liberator viper infestor)))))
           (define commit-splash-near?
             (for/or ([ee (in-list enemy-entries)])
               (and (memq (fp-entry-sym ee)
                          '(siege-tank-sieged siege-tank colossus
                            disruptor disruptor-phased high-templar
                            lurker lurker-mp lurker-burrowed lurker-mp-burrowed
                            baneling))
                    (fl<= (dist2d scx scy (fp-entry-x ee) (fp-entry-y ee)) 20.0)))) ; physics: <=20.0t anti-splash widening horizon
           (define commit-wings
             (and (or (eq? sid 'main-army)
                      (and (eq? sid 'home-defense)
                           (or commit-splash-near?
                               (and (hash? nav-meta)
                                    (eq? (hash-ref nav-meta 'onbase-tank-sync-concave? #f) #t)))))
                  (eq? st 'commit)
                  (pair? enemy-entries) ; physics: never split into combat concave wings around an empty march/sweep waypoint
                  (>= (- rem reserve-batches) 2) ; governor-param: preserve 1 batch when cooling/artillery rear-leash cohort is active
                  (>= (length core-u) 6) ; pro-data: >=6 core units triggers 2-wing concave arc (closing Protoss 5.48t vs 7.53t gap)
                  has-splash-or-army-front?
                  ;; Keep the screen together when the tanks already have a shot.
                  ;; Two wing orders can crowd the shot out of the wire budget.
                  (or (not covering-fire?) commit-splash-near?)
                  (not urgent-focus-snipe?)
                  (or (not (and fe (fp-entry-air? fe)))
                      (and (>= (length air-enemies) 4) ; pro-data: >=4 air targets allows pure-AA 2-wing spread
                           (andmap unit-can-hit-air? core-u)))
                  (or (and (>= (length core-u) 8)
                           (partition-commit-concave-wings core-u scx scy ex ey fux fuy
                                                           #:unit-range-fn unit-max-range
                                                           #:lateral-span CONCAVE-LATERAL-SPAN-TILES
                                                           #:splash-near? commit-splash-near?))
                      (and (<= (dist2d scx scy ex ey) 22.0) ; physics: <=22.0t pre-contact/engagement 2-wing spread fallback
                           (let* ([eff-span (if commit-splash-near? 7.0 CONCAVE-LATERAL-SPAN-TILES)] ; physics: 7.0t splash widening vs Tank/Colossus/Disruptor/HT/Lurker/Baneling
                                  [s-u (sort core-u
                                             (lambda (a b)
                                               (define-values (ax0 ay0) (uh-xy a scx scy))
                                               (define-values (bx0 by0) (uh-xy b scx scy))
                                               (fl< (fl+ (fl* (fl- ax0 scx) pux) (fl* (fl- ay0 scy) puy))
                                                    (fl+ (fl* (fl- bx0 scx) pux) (fl* (fl- by0 scy) puy)))))]
                                  [kh (quotient (length s-u) 2)])
                             (list (take s-u kh)
                                   (clamp-playable (fl- ex (fl* eff-span pux)))
                                   (clamp-playable (fl- ey (fl* eff-span puy)))
                                   (drop s-u kh)
                                   (clamp-playable (fl+ ex (fl* eff-span pux)))
                                   (clamp-playable (fl+ ey (fl* eff-span puy)))))))))
           ;; Pre-range Front-to-Back Approach Layering: hold >=4 role-inverted mid/backliners behind >=4 frontliners
           (define ftb-split
             (and (not commit-wings)
                  (not urgent-focus-snipe?)
                  (>= (- rem reserve-batches) 2) ; governor-param: preserve 1 batch when cooling/artillery rear-leash cohort is active
                  (>= (length core-u) 8) ; pro-data: >=8 units required for two >=4-unit FP8 cohorts
                  (pair? enemy-entries)
                  (let ([pctx (build-combat-positioning-context core-u (map fp-entry-unit enemy-entries)
                                                                #:enemy-fallback-x ex #:enemy-fallback-y ey)])
                    (define-values (inv-list fwd-list hsx hsy hcnt)
                      (for/fold ([inv '()] [fwd '()] [sx 0.0] [sy 0.0] [n 0]) ([u (in-list core-u)])
                        (define-values (hx hy)
                          (compute-front-to-back-advance-pt pctx u ex ey (unit-max-range u)))
                        (if (and hx hy)
                            (values (cons u inv) fwd (fl+ sx hx) (fl+ sy hy) (+ n 1))
                            (values inv (cons u fwd) sx sy n))))
                    (and (>= hcnt 4) ; pro-data: >=4 role-inverted backliners
                         (>= (length fwd-list) 4) ; pro-data: >=4 advancing frontliners
                         (list (reverse inv-list)
                               (fl/ hsx (exact->inexact hcnt))
                               (fl/ hsy (exact->inexact hcnt))
                               (reverse fwd-list))))))
           (when ftb-split
             (try-emit-point! 'batch-attack-pos 'attack
                              (map uh-tag (first ftb-split))
                              (second ftb-split)
                              (third ftb-split))
             (set! core-u (fourth ftb-split)))
           (cond
             [(and raid-priority? (eq? st 'commit) (eq? sid 'main-army)
                   (not (ormap fp-entry-true-worker? enemy-entries)))
              ;; Close the vision gap before trading shots with the guards.
              (try-emit-point! 'batch-move 'move (map uh-tag core-u)
                               (squad-record-objective-x sq) (squad-record-objective-y sq))]
             [commit-wings
              (define base-lu (first commit-wings))
              (define lx (second commit-wings))
              (define ly (third commit-wings))
              (define base-ru (fourth commit-wings))
              (define rx (fifth commit-wings))
              (define ry (sixth commit-wings))
              (define extra-u
                (filter (lambda (u) (not (or (memq u base-lu) (memq u base-ru)))) core-u))
              (define-values (lu ru)
                (for/fold ([l base-lu] [r base-ru]) ([u (in-list extra-u)])
                  (define-values (ux uy) (uh-xy u scx scy))
                  (if (fl<= (fl+ (fl* (fl- ux scx) (fl- 0.0 fuy)) (fl* (fl- uy scy) fux)) 0.0)
                      (values (cons u l) r)
                      (values l (cons u r)))))
              (try-emit-point! 'batch-attack-pos 'attack (map uh-tag lu) lx ly)
              (when (> rem 0)
                (try-emit-point! 'batch-attack-pos 'attack (map uh-tag ru) rx ry))]
             [(and fe
                   (fp-entry-air? fe)
                   (point-in-budget-viewport? budget (fp-entry-x fe) (fp-entry-y fe)))
              (define aa-u (filter unit-can-hit-air? core-u))
              (define go-u (filter (lambda (u) (not (unit-can-hit-air? u))) core-u))
              (define pure-vk-st
                (and (pair? aa-u)
                     (for/and ([au (in-list aa-u)]) (eq? (uh-mode-sym au) 'viking))
                     (viking-tempest-cannon-standoff-pt fp scx scy fe st)))
              (cond
                [(and pure-vk-st (not (vector-ref pure-vk-st 2)))
                 (emit-capital-standoff! aa-u pure-vk-st)]
                [(and (null? gnd-enemies) (pair? go-u) (< (length aa-u) 6)) ; pro-data: keep mixed squad box when <6 AA units + ground units and 0 ground enemies
                 (try-emit-point! 'batch-attack-pos 'attack (map uh-tag core-u)
                                  (fp-entry-x fe) (fp-entry-y fe))]
                [else
                 (when (pair? aa-u)
                   (try-emit!
                    (tactical-command-batch sid 'viewport-box #t
                                            'batch-attack-unit 'attack
                                            (map uh-tag aa-u) (fp-entry-tag fe) #f #f #f)))
                 (when (and (> rem 0) (pair? go-u))
                   (define gfe (select-squad-focus-enemy go-u gnd-enemies scx scy
                                                         #:nuke-points active-nuke-pts
                                                         #:harass-worker-priority? harass-worker-focus-on?))
                   (cond
                     [(and gfe (point-in-budget-viewport? budget (fp-entry-x gfe) (fp-entry-y gfe)))
                      (try-emit!
                       (tactical-command-batch sid 'viewport-box #t
                                               'batch-attack-unit 'attack
                                               (map uh-tag go-u) (fp-entry-tag gfe) #f #f #f))]
                     [(pair? gnd-enemies)
                      (define ge0 (car gnd-enemies))
                      (try-emit-point! 'batch-attack-pos 'attack (map uh-tag go-u)
                                       (fp-entry-x ge0) (fp-entry-y ge0))]
                     [else (void)]))])]
             [(and fe (point-in-budget-viewport? budget (fp-entry-x fe) (fp-entry-y fe)))
              (try-emit!
               (tactical-command-batch sid 'viewport-box #t
                                       'batch-attack-unit 'attack
                                       (map uh-tag core-u) (fp-entry-tag fe) #f #f #f))]
             ;; A worker just outside the viewport cannot be targeted yet.
             ;; Approach it instead of stopping to fight the nearest guard.
             [(and raid-priority? (eq? st 'commit) fe (fp-entry-true-worker? fe)
                   (andmap (lambda (u) (memq (uh-sym u) '(hellion adept reaper dark-templar))) core-u))
              (try-emit-point! 'batch-move 'move (map uh-tag core-u)
                               (fp-entry-x fe) (fp-entry-y fe))]
             [else
              ;; Fallback A-move: if nearest enemy is flying, split ground-only toward ground enemy if present
              (define aa-u (filter unit-can-hit-air? core-u))
              (define go-u (filter (lambda (u) (not (unit-can-hit-air? u))) core-u))
              (cond
                [(and near-enemy-e (fp-entry-air? near-enemy-e) (pair? go-u)
                      (or (pair? gnd-enemies) (>= (length aa-u) 6))) ; pro-data: >=6 AA units before splitting off 0-target ground units
                 (when (pair? aa-u)
                   (try-emit-point! 'batch-attack-pos 'attack (map uh-tag aa-u) ex ey))
                 (when (and (> rem 0) (pair? gnd-enemies))
                   (define ge0 (car gnd-enemies))
                   (try-emit-point! 'batch-attack-pos 'attack (map uh-tag go-u)
                                    (fp-entry-x ge0) (fp-entry-y ge0)))]
                [else
                 (try-emit-point! 'batch-attack-pos 'attack (map uh-tag core-u) ex ey)])]))))

     ;; Shared two-cohort stutter-step + inward siege/capital dive + caster/artillery rear-leash emitter for active combat
     (define (emit-stutter-engage! raw-pool [pos-ctx-arg #f] #:holding-field? [holding-field? #f])
       ;; W65-P0-1 (#5187372/#5187373/#5187628):
       ;; 1) Detect known/suspected burrowed Widow Mines or Lurkers (visible, recently seen, or OWM)
       ;;    and collect ALL mobile detectors (observer/overseer/raven) for forward escort!
       (define-values (burrowed-mine-or-lurker-known? near-mine-or-lurker-xy)
         (let* ([owm-uc (and (hash? nav-meta) (hash-ref nav-meta 'owm-enemy-unit-counts #f))]
                [owm-has-ml?
                 (and (hash? owm-uc)
                      (for/or ([ms (in-list BURROWED-MINE-OR-LURKER-SYMS)])
                        (> (hash-ref owm-uc ms 0) 0)))]
                [vis-ml-pt
                 (for/fold ([best #f] [bd 28.0] #:result best) ([ee (in-list raw-enemy-entries)])
                   (if (memq (fp-entry-sym ee) BURROWED-MINE-OR-LURKER-SYMS)
                       (let ([d0 (dist2d scx scy (fp-entry-x ee) (fp-entry-y ee))])
                         (if (fl< d0 bd) (values (cons (fp-entry-x ee) (fp-entry-y ee)) d0) (values best bd)))
                       (values best bd)))]
                [cb-ml-pt
                 (or vis-ml-pt
                     (for/fold ([best #f] [bd 24.0] #:result best)
                               ([ce (in-list (frame-perception-enemy-cloaked-or-burrowed fp))])
                       (define ch (if (fp-entry? ce) (fp-entry-unit ce) ce))
                       (define cs (if (fp-entry? ce) (fp-entry-sym ce) (and (hash? ch) (uh-sym ch))))
                       (if (memq cs BURROWED-MINE-OR-LURKER-SYMS)
                           (let* ([mx (if (fp-entry? ce) (fp-entry-x ce) (to-fl (hash-ref ch 'x scx) scx))]
                                  [my (if (fp-entry? ce) (fp-entry-y ce) (to-fl (hash-ref ch 'y scy) scy))]
                                  [d0 (dist2d scx scy mx my)])
                             (if (fl< d0 bd) (values (cons mx my) d0) (values best bd)))
                           (values best bd))))])
           (values (or (and cb-ml-pt #t) owm-has-ml?) cb-ml-pt)))

       (define-values (escort-detector-units extra-support-det-units pool-no-det)
         (let-values ([(in-det non-det)
                       (partition (lambda (u) (memq (uh-sym u) MOBILE-DETECTOR-COVER-SYMS)) raw-pool)])
           (define seen-dt (make-hasheqv))
           (for ([du (in-list in-det)]) (hash-set! seen-dt (uh-tag du) #t))
           (define near-aa-or-stealth-13t?
             (or burrowed-mine-or-lurker-known?
                 (for/or ([ee (in-list raw-enemy-entries)])
                   (define es (fp-entry-sym ee))
                   (define uh (fp-entry-unit ee))
                   (define ep (lookup-sim-unit-profile es))
                   (and (fl<= (dist2d scx scy (fp-entry-x ee) (fp-entry-y ee)) 15.0) ; physics: <=15.0t frontline AA/stealth proximity
                        (or (memq es OBSERVER-RANGED-AA-SYMS)
                            (> (sim-unit-profile-air-hits ep) 0)
                            (eqv? (and (hash? uh) (hash-ref uh 'cloak 0)) 1)
                            (and (hash? uh)
                                 (or (eq? (hash-ref uh 'cloaked #f) #t)
                                     (eq? (hash-ref uh 'burrowed #f) #t)
                                     (eq? (hash-ref uh 'is-burrowed #f) #t))))))))
           (define extra-det
             (if (and near-aa-or-stealth-13t?
                      (memq sid '(main-army home-defense))
                      (frame-perception? fp)
                      (not (zero? (hash-count det-support-tag-set))))
                 (for/fold ([acc '()]) ([de (in-list (frame-perception-ally-detectors fp))])
                   (define du (if (fp-entry? de) (fp-entry-unit de) de))
                   (define dtag (and (hash? du) (uh-tag du)))
                   (define dsym (and (hash? du) (uh-sym du)))
                   (if (and (exact-positive-integer? dtag)
                            (or burrowed-mine-or-lurker-known? (eq? dsym 'observer))
                            (memq dsym MOBILE-DETECTOR-COVER-SYMS)
                            (tag-owned-by-squad? dtag 'detectors-support)
                            (not (hash-has-key? seen-dt dtag))
                            (not (hash-has-key? acted-tags dtag))
                            (not (hash-has-key? local-acted dtag))
                            (let-values ([(dux duy) (uh-xy du scx scy)])
                              (and (fl<= (dist2d dux duy scx scy) 18.0) ; physics: <=18.0t nearby mobile detector escort
                                   (point-in-budget-viewport? budget dux duy))))
                       (begin
                         (hash-set! seen-dt dtag #t)
                         (cons du acc))
                       acc))
                 '()))
           (values in-det extra-det non-det)))

       ;; 2) Active Widow Mine Target-Lock Spread (>2.0t away from locked unit to dodge 1.75t Sentinel Missile splash!)
       (define-values (mine-lock-spread-u pool-after-lock mine-lock-spread-xy)
         (let* ([pool-by-tag
                 (for/hasheqv ([u (in-list pool-no-det)])
                   (values (uh-tag u) u))]
                [locked-info
                 (or
                  ;; Explicit target-lock from enemy burrowed Widow Mine engaged-target-tag / order target-tag
                  (for/or ([ee (in-list raw-enemy-entries)])
                    (define es (fp-entry-sym ee))
                    (define uh (fp-entry-unit ee))
                    (and (or (eq? es 'widow-mine-burrowed)
                             (and (eq? es 'widow-mine) (hash? uh)
                                  (or (eq? (hash-ref uh 'burrowed #f) #t)
                                      (eq? (hash-ref uh 'is-burrowed #f) #t))))
                         (hash? uh)
                         (let* ([et0 (or (hash-ref uh 'engaged-target-tag #f)
                                         (hash-ref uh 'engaged_target_tag #f))]
                                [ot0 (let ([ords (hash-ref uh 'orders '())])
                                       (and (list? ords)
                                            (for/or ([o (in-list ords)] #:when (hash? o))
                                              (let ([tt (or (hash-ref o 'target-tag #f)
                                                            (hash-ref o 'target_unit_tag #f))])
                                                (and (exact-positive-integer? tt) tt)))))]
                                [lt (cond
                                      [(and (exact-positive-integer? et0) (hash-has-key? pool-by-tag et0)) et0]
                                      [(and (exact-positive-integer? ot0) (hash-has-key? pool-by-tag ot0)) ot0]
                                      [else #f])])
                           (and lt
                                (let ([lu (hash-ref pool-by-tag lt)])
                                  (let-values ([(lx ly) (uh-xy lu scx scy)])
                                    (vector lt lx ly (fp-entry-x ee) (fp-entry-y ee))))))))
                  ;; Explicit mine-lock buff on an allied unit
                  (for/or ([u (in-list pool-no-det)])
                    (define bs (hash-ref u 'buffs '()))
                    (and (list? bs)
                         (for/or ([b (in-list bs)])
                           (memq b '(widow-mine-target sentinel-missile widow-mine-lock)))
                         (let-values ([(lx ly) (uh-xy u scx scy)])
                           (vector (uh-tag u) lx ly ex ey))))
                  ;; Explicit mine-lock effect
                  (for/or ([ef (in-list effects)] #:when (hash? ef))
                    (and (memq (hash-ref ef 'type (hash-ref ef 'name 'none))
                               '(widow-mine-lock widow-mine-target sentinel-missile))
                         (let ([fx0 (to-fl (hash-ref ef 'x scx) scx)]
                               [fy0 (to-fl (hash-ref ef 'y scy) scy)])
                           (vector 0 fx0 fy0 ex ey))))
                  ;; Physical fallback: armed (non-reloading) enemy burrowed Widow Mine with allied unit inside <=5.0t trigger radius
                  (for/or ([ee (in-list raw-enemy-entries)])
                    (define es (fp-entry-sym ee))
                    (define uh (fp-entry-unit ee))
                    (and (eq? es 'widow-mine-burrowed)
                         (not (enemy-mine-reloading? uh))
                         (let* ([mx0 (fp-entry-x ee)]
                                [my0 (fp-entry-y ee)]
                                [victim
                                 (for/fold ([best #f] [bd 4.5] #:result best) ([u (in-list pool-no-det)]) ; physics: <4.5t deep inside 5.0t Widow Mine trigger radius fallback when lock tag omitted
                                   (define-values (ux uy) (uh-xy u scx scy))
                                   (define d0 (dist2d ux uy mx0 my0))
                                   (if (fl< d0 bd) (values u d0) (values best bd)))])
                           (and victim
                                (let-values ([(lx ly) (uh-xy victim scx scy)])
                                  (vector (uh-tag victim) lx ly mx0 my0)))))))])
           (if (not locked-info)
               (values '() pool-no-det #f)
               (let* ([ltag (vector-ref locked-info 0)]
                      [lx (vector-ref locked-info 1)]
                      [ly (vector-ref locked-info 2)]
                      [mx0 (vector-ref locked-info 3)]
                      [my0 (vector-ref locked-info 4)]
                      [bystanders
                       (filter (lambda (u)
                                 (and (not (= (uh-tag u) ltag))
                                      (not (immobile-rooted-siege-unit? u))
                                      (not (mobile-move-excluded-unit? u))
                                      (let-values ([(ux uy) (uh-xy u scx scy)])
                                        (fl<= (dist2d ux uy lx ly) MINE-LOCK-SPREAD-SCAN-TILES))))
                               pool-no-det)])
                 (if (null? bystanders)
                     (values '() pool-no-det #f)
                     (let* ([bn (exact->inexact (length bystanders))]
                            [bsx (for/fold ([s 0.0]) ([u (in-list bystanders)])
                                   (let-values ([(ux _uy) (uh-xy u scx scy)]) (fl+ s ux)))]
                            [bsy (for/fold ([s 0.0]) ([u (in-list bystanders)])
                                   (let-values ([(_ux uy) (uh-xy u scx scy)]) (fl+ s uy)))]
                            [bcx (fl/ bsx bn)]
                            [bcy (fl/ bsy bn)]
                            [dx1 (fl- bcx lx)]
                            [dy1 (fl- bcy ly)]
                            [d1 (flsqrt (fl+ (fl* dx1 dx1) (fl* dy1 dy1)))]
                            [dx2 (fl- lx mx0)]
                            [dy2 (fl- ly my0)]
                            [d2 (flsqrt (fl+ (fl* dx2 dx2) (fl* dy2 dy2)))]
                            [sux (if (fl> d1 0.35) (fl/ dx1 d1) (if (fl> d2 0.35) (fl/ dx2 d2) (fl- 0.0 fux)))]
                            [suy (if (fl> d1 0.35) (fl/ dy1 d1) (if (fl> d2 0.35) (fl/ dy2 d2) (fl- 0.0 fuy)))]
                            [spx (clamp-playable (fl+ lx (fl* MINE-LOCK-SPREAD-STEP-TILES sux)))]
                            [spy (clamp-playable (fl+ ly (fl* MINE-LOCK-SPREAD-STEP-TILES suy)))]
                            [btag-ht (for/hasheqv ([u (in-list bystanders)]) (values (uh-tag u) #t))]
                            [rest-pool (filter (lambda (u) (not (hash-has-key? btag-ht (uh-tag u)))) pool-no-det)])
                       (values bystanders rest-pool (cons spx spy))))))))
       (when (and (> rem 0) (pair? mine-lock-spread-u) mine-lock-spread-xy)
         (try-emit-point! 'batch-move 'move (map uh-tag mine-lock-spread-u)
                          (car mine-lock-spread-xy) (cdr mine-lock-spread-xy)))

       ;; 2b) W73-L2: 1-Unit Widow Mine / Baneling Trap Baiting (send 1 cheap fast runner ahead while holding
       ;; main cluster >= 6.0t back when a detected/known armed burrowed Widow Mine or Baneling trap sits <= 8.5t!)
       (define-values (bait-runner-u bait-hold-cluster-u pool-after-bait bait-run-xy bait-hold-xy)
         (let* ([gnd-candidates
                 (filter (lambda (u)
                           (and (not (uh-flying? u))
                                (not (immobile-rooted-siege-unit? u))
                                (not (mobile-move-excluded-unit? u))))
                         pool-after-lock)]
                [outranging-clearer-cnt
                 (for/sum ([u (in-list pool-after-lock)])
                   (if (and (fl>= (unit-max-range u) 5.8) ; physics: >=5.8t outranges 5.0t Widow Mine trigger radius (Stalker/Hydra/Marauder/Tank/Colossus)
                            (not (eq? (hash-ref u 'hallucination? (hash-ref u 'is-hallucination #f)) #t)))
                       1 0))]
                [has-halluc-runner?
                 (for/or ([u (in-list gnd-candidates)])
                   (eq? (hash-ref u 'hallucination? (hash-ref u 'is-hallucination #f)) #t))]
                [trap-pt
                 (and (>= (length gnd-candidates) 4) ; pro-data: >=4 ground units (1 bait runner + >=3 held main cluster)
                      (or
                       ;; Detected/visible armed burrowed Widow Mine within <= 8.5t when squad lacks >=3 out-ranging (>=5.8t) clearers
                       ;; (e.g. Marines 5.0t, Zerglings, Roaches 4.0t, pure Zealots) OR has a 0-cost Hallucination bait runner!
                       (and (or (< outranging-clearer-cnt 3) has-halluc-runner?)
                            (for/fold ([best #f] [bd 8.51] #:result best) ([ee (in-list raw-enemy-entries)])
                              (define es (fp-entry-sym ee))
                              (define uh (fp-entry-unit ee))
                              (define is-burr-wm?
                                (or (eq? es 'widow-mine-burrowed)
                                    (and (eq? es 'widow-mine) (hash? uh)
                                         (or (eq? (hash-ref uh 'burrowed #f) #t)
                                             (eq? (hash-ref uh 'is-burrowed #f) #t)))))
                              (define undetected-wm?
                                (or (and (hash? uh) (eqv? (hash-ref uh 'cloak 0) 1))
                                    (pair? (undetected-burrowed-mines-near fp (fp-entry-x ee) (fp-entry-y ee) 1.0))))
                              (if (and is-burr-wm? (not undetected-wm?) (not (enemy-mine-reloading? uh)))
                                  (let* ([mx0 (fp-entry-x ee)]
                                         [my0 (fp-entry-y ee)]
                                         [dv (for/fold ([md 999.0]) ([gu (in-list gnd-candidates)])
                                               (define-values (ux uy) (uh-xy gu scx scy))
                                               (flmin md (dist2d ux uy mx0 my0)))])
                                    (if (fl<= dv bd)
                                        (values (cons mx0 my0) dv)
                                        (values best bd)))
                                  (values best bd))))
                       ;; Burrowed Baneling trap or >= 2-Baneling cluster within <= 8.5t of any ground ally
                       (let ([banes
                              (filter (lambda (ee)
                                        (define es (fp-entry-sym ee))
                                        (memq es '(baneling baneling-burrowed)))
                                      raw-enemy-entries)])
                         (and (or (>= (length banes) 2)
                                  (for/or ([be (in-list banes)])
                                    (eq? (fp-entry-sym be) 'baneling-burrowed)))
                              (for/fold ([best #f] [bd 8.51] #:result best) ([be (in-list banes)])
                                (define bx0 (fp-entry-x be))
                                (define by0 (fp-entry-y be))
                                (define dv (for/fold ([md 999.0]) ([gu (in-list gnd-candidates)])
                                             (define-values (ux uy) (uh-xy gu scx scy))
                                             (flmin md (dist2d ux uy bx0 by0))))
                                (if (fl<= dv bd)
                                    (values (cons bx0 by0) dv)
                                    (values best bd)))))))]
                [runner-eligible
                 (if trap-pt
                     (filter (lambda (u)
                               (or (eq? (hash-ref u 'hallucination? (hash-ref u 'is-hallucination #f)) #t)
                                   (memq (uh-sym u) '(zergling marine zealot reaper adept))))
                             gnd-candidates)
                     '())])
           (if (or (not trap-pt) (null? runner-eligible))
               (values #f '() pool-after-lock #f #f)
               (let* ([tx0 (car trap-pt)]
                      [ty0 (cdr trap-pt)]
                      [prev-rec (hash-ref SQUAD-MINE-BAIT-TABLE sid #f)]
                      [prev-rtag (and (vector? prev-rec) (vector-ref prev-rec 0))]
                      [sticky-runner
                       (and prev-rtag
                            (findf (lambda (u)
                                     (and (= (uh-tag u) prev-rtag)
                                          (let-values ([(ux uy) (uh-xy u scx scy)])
                                            (fl<= (dist2d ux uy tx0 ty0) 12.5))))
                                   runner-eligible))]
                      [chosen-runner
                       (or sticky-runner
                           (argmin (lambda (u)
                                     (define hall? (eq? (hash-ref u 'hallucination? (hash-ref u 'is-hallucination #f)) #t))
                                     (define sym (uh-sym u))
                                     (define cost-rank
                                       (cond [hall? -50.0] ; governor-param: hallucination 0-resource bait priority
                                             [(eq? sym 'zergling) 0.0]
                                             [(eq? sym 'marine) 8.0]
                                             [(eq? sym 'zealot) 14.0]
                                             [else 22.0]))
                                     (define-values (ux uy) (uh-xy u scx scy))
                                     (fl+ cost-rank (dist2d ux uy tx0 ty0)))
                                   runner-eligible))]
                      [rtag (uh-tag chosen-runner)]
                      ;; Hold main ground cluster (all ground units with range <= 6.2t except runner) >= 6.6t back!
                      [hold-cluster
                       (filter (lambda (u)
                                 (and (not (= (uh-tag u) rtag))
                                      (not (uh-flying? u))
                                      (fl<= (unit-max-range u) 6.2))) ; physics: <=6.2t ground cluster held >=6.0t back while long-range siege fires
                               pool-after-lock)])
                 (if (< (length hold-cluster) 3)
                     (values #f '() pool-after-lock #f #f)
                     (let* ([dx0 (fl- scx tx0)]
                            [dy0 (fl- scy ty0)]
                            [d0 (flsqrt (fl+ (fl* dx0 dx0) (fl* dy0 dy0)))]
                            [adx (if (fl>= d0 0.8) dx0 (fl- home-x tx0))]
                            [ady (if (fl>= d0 0.8) dy0 (fl- home-y ty0))]
                            [ad (flmax 1.0 (flsqrt (fl+ (fl* adx adx) (fl* ady ady))))]
                            [aux (fl/ adx ad)]
                            [auy (fl/ ady ad)]
                            ;; Runner sprints 1.2t past trap center to trigger 5.0t Sentinel Missile / Baneling detonation
                            [rx-go (clamp-playable (fl- tx0 (fl* 1.2 aux)))]
                            [ry-go (clamp-playable (fl- ty0 (fl* 1.2 auy)))]
                            ;; Main cluster holds at 7.25t (>= 7.0t / >= 6.0t safe standoff outside 5.0t trigger + 1.75t splash!)
                            [hx-hold (clamp-playable (fl+ tx0 (fl* 7.25 aux)))]
                            [hy-hold (clamp-playable (fl+ ty0 (fl* 7.25 auy)))]
                            [held-set (for/hasheqv ([hu (in-list hold-cluster)]) (values (uh-tag hu) #t))]
                            [rem-pool
                             (filter (lambda (u)
                                       (define ut (uh-tag u))
                                       (and (not (= ut rtag))
                                            (not (hash-has-key? held-set ut))))
                                     pool-after-lock)])
                       (values chosen-runner hold-cluster rem-pool (cons rx-go ry-go) (cons hx-hold hy-hold))))))))
       (when (and (> rem 0) bait-runner-u (pair? bait-hold-cluster-u) bait-run-xy bait-hold-xy)
         ;; Hold main cluster >= 6.0t back FIRST so allies never follow the bait runner into splash!
         (define bhx (car bait-hold-xy))
         (define bhy (cdr bait-hold-xy))
         (define any-inside-6t?
           (for/or ([hu (in-list bait-hold-cluster-u)])
             (define-values (hux huy) (uh-xy hu scx scy))
             (define rtx (car bait-run-xy))
             (define rty (cdr bait-run-xy))
             (or (fl<= (dist2d hux huy rtx rty) 7.4) ; physics: <=6.2t from trap center pulls back to >=7.25t hold pocket
                 (fl> (dist2d hux huy bhx bhy) 2.2))))
         (if any-inside-6t?
             (try-emit-point! 'batch-move 'move (map uh-tag bait-hold-cluster-u) bhx bhy)
             (let ([h-tags (for/list ([hu (in-list bait-hold-cluster-u)]
                                      #:when (not (memv 18 (unit-order-ability-ids-micro hu)))) ; physics: SC2 18 HOLD_POSITION
                             (uh-tag hu))])
               (when (pair? h-tags)
                 (try-emit!
                  (tactical-command-batch sid 'viewport-box #t
                                          'batch-hold 'hold-position h-tags 0 #f #f #f)))))
         ;; Dispatch 1 sticky runner on a >= 32f debounced cadence (exempt from straggler-batch-suppressed? by design!)
         (define rtag (uh-tag bait-runner-u))
         (define prev-rec (hash-ref SQUAD-MINE-BAIT-TABLE sid #f))
         (define last-rf (if (and (vector? prev-rec) (= (vector-ref prev-rec 0) rtag)) (vector-ref prev-rec 1) -9999))
         (when (and (> rem 0)
                    (tag-owned-by-squad? rtag sid)
                    (not (hash-has-key? acted-tags rtag))
                    (not (hash-has-key? local-acted rtag))
                    (>= (- frame last-rf) 32)) ; pro-data: 32f (1.4s) sticky bait runner command debounce
           (define vcx-b (fairplay-tactical-budget-cam-x budget))
           (define vcy-b (fairplay-tactical-budget-cam-y budget))
           (define hw-b (flmax 6.0 (fl- (fl* 0.5 (fairplay-tactical-budget-viewport-w budget)) 1.0)))
           (define hh-b (flmax 4.5 (fl- (fl* 0.5 (fairplay-tactical-budget-viewport-h budget)) 1.0)))
           (define rbx (flmax (fl- vcx-b hw-b) (flmin (fl+ vcx-b hw-b) (car bait-run-xy))))
           (define rby (flmax (fl- vcy-b hh-b) (flmin (fl+ vcy-b hh-b) (cdr bait-run-xy))))
           (define rb (tactical-command-batch sid 'single-caster #t 'batch-move 'move (list rtag) 0 rbx rby #f))
           (unless (batch-redundant-in-ledger? oledger fp rb frame)
             (hash-set! SQUAD-MINE-BAIT-TABLE sid (vector rtag frame rbx rby))
             (hash-set! local-acted rtag #t)
             (set! batches-rev (cons rb batches-rev))
             (set! rem (- rem 1)))))

       ;; 3) W57-P1-4 & W65-P0-1: Anti-Widow-Mine Short-Range Ground Stand-Off (>=1 unrevealed burrowed mine!)
       ;; Hold short-range ground (<=5.5t range: Roach/Ravager/Ling/Bane/Zealot) strictly outside 6.0t
       ;; until the mine is revealed/cleared (while ranged units >5.5t & detectors clear/reveal it)!
       (define (short-range-mine-gated-unit? u)
         (define sym (uh-sym u))
         (and (not (uh-flying? u))
              (not (memq sym RANGED-MINE-CLEARER-SYMS))
              (or (fl<= (unit-max-range u) 5.5) ; physics: <=5.5t short-range ground units hold outside 6.0t until revealed
                  (memq sym MELEE-MINE-CHARGE-GATED-SYMS))))
       (define-values (mine-held-melee-u pool mine-hold-xy mine-hold-pts)
         (let* ([seen-unrev '()]
                [add-pt!
                 (lambda (lst mp)
                   (if (for/or ([sp (in-list lst)])
                         (fl<= (dist2d (car sp) (cdr sp) (car mp) (cdr mp)) 0.5)) ; physics: 0.5t dedup tolerance
                       lst
                       (cons mp lst)))]
                [collect-unrev!
                 (lambda (rx ry)
                   (for ([mp (in-list (undetected-burrowed-mines-near fp rx ry 13.5))]) ; physics: 13.5t combat approach mine scan
                     (set! seen-unrev (add-pt! seen-unrev mp))))]
                [_ (collect-unrev! scx scy)]
                [_ (collect-unrev! ex ey)]
                [_ (for ([u (in-list pool-after-bait)])
                     (when (short-range-mine-gated-unit? u)
                       (define-values (ux uy) (uh-xy u scx scy))
                       (collect-unrev! ux uy)))])
           (if (< (length seen-unrev) 1) ; physics: trigger on >=1 unrevealed burrowed Widow Mine
               (values '() pool-after-bait #f '())
               (let-values ([(raw-short raw-rest)
                             (partition short-range-mine-gated-unit? pool-after-bait)])
                 (if (null? raw-short)
                     (values '() pool-after-bait #f '())
                     (let* ([mn (exact->inexact (length seen-unrev))]
                            [msx (for/fold ([s 0.0]) ([mp (in-list seen-unrev)]) (fl+ s (car mp)))]
                            [msy (for/fold ([s 0.0]) ([mp (in-list seen-unrev)]) (fl+ s (cdr mp)))]
                            [mcx (fl/ msx mn)]
                            [mcy (fl/ msy mn)]
                            [dx0 (fl- scx mcx)]
                            [dy0 (fl- scy mcy)]
                            [d0 (flsqrt (fl+ (fl* dx0 dx0) (fl* dy0 dy0)))]
                            [adx (if (fl>= d0 1.0) dx0 (fl- home-x mcx))]
                            [ady (if (fl>= d0 1.0) dy0 (fl- home-y mcy))]
                            [ad (flmax 1.0 (flsqrt (fl+ (fl* adx adx) (fl* ady ady))))]
                            [aux (fl/ adx ad)]
                            [auy (fl/ ady ad)]
                            [hold-pt
                             (let loop ([r SHORT-RANGE-MINE-POCKET-DIST]) ; physics: >=7.0t hold point strictly outside 6.0..6.5t mine clearance
                               (define hx (clamp-playable (fl+ mcx (fl* r aux))))
                               (define hy (clamp-playable (fl+ mcy (fl* r auy))))
                               (if (or (fl>= r 14.0) ; physics: 14.0t max safe hold clamp
                                       (for/and ([mp (in-list seen-unrev)])
                                         (fl>= (dist2d hx hy (car mp) (cdr mp)) SHORT-RANGE-MINE-POCKET-DIST)))
                                   (cons hx hy)
                                   (loop (fl+ r 0.75))))]) ; physics: 0.75t outward search step
                       (values raw-short raw-rest hold-pt seen-unrev)))))))
       (when (and (> rem 0) (pair? mine-held-melee-u) mine-hold-xy)
         (define mhx (car mine-hold-xy))
         (define mhy (cdr mine-hold-xy))
         (define any-close-to-mine?
           (for/or ([mu (in-list mine-held-melee-u)])
             (define-values (mux muy) (uh-xy mu scx scy))
             (or (fl> (dist2d mux muy mhx mhy) 2.0) ; physics: >2.0t pull back to safe hold pocket
                 (for/or ([mp (in-list mine-hold-pts)])
                   (fl<= (dist2d mux muy (car mp) (cdr mp)) SHORT-RANGE-MINE-HOLD-DIST))))) ; physics: <=6.0t inside mine stand-off clearance
         (if any-close-to-mine?
             (try-emit-point! 'batch-move 'move (map uh-tag mine-held-melee-u) mhx mhy)
             (let ([h-tags (for/list ([mu (in-list mine-held-melee-u)]
                                      #:when (not (memv 18 (unit-order-ability-ids-micro mu)))) ; physics: SC2 18 HOLD_POSITION
                             (uh-tag mu))])
               (when (pair? h-tags)
                 (try-emit!
                  (tactical-command-batch sid 'viewport-box #t
                                          'batch-hold 'hold-position h-tags 0 #f #f #f))))))
       ;; Oracles with the beam off cannot target a unit. Travel as one
       ;; group until the ability controller arms them or detects danger.
       (define beam-transit?
         (and (pair? pool) (eq? st 'commit)
              (memq sid '(harass-prong-a harass-prong-b))
              (for/and ([u (in-list pool)])
                (and (eq? (uh-sym u) 'oracle)
                     (unit-fragile-caster-leash? u)
                     (fl>= (to-fl (hash-ref u 'energy 0.0) 0.0) 25.0))) ; physics: Pulsar Beam activation cost
              (not (for/or ([e (in-list enemy-entries)])
                     (unit-can-hit-air? (fp-entry-unit e))))))
       (when beam-transit?
         (try-emit-point! 'batch-move 'move (map uh-tag pool)
                          (squad-record-objective-x sq) (squad-record-objective-y sq)))
       (define moving-shot (phoenix-moving-shot pool enemy-entries))
       (define move-wing?
         (and moving-shot (point-in-safe-viewport? (car moving-shot) (cdr moving-shot))))
       (when move-wing?
         (try-emit-point! 'batch-move 'move (map uh-tag pool) (car moving-shot) (cdr moving-shot)))
       (when (and (pair? pool) (not move-wing?) (not beam-transit?))
       (define eff-pos-ctx
         (or pos-ctx-arg
             (build-combat-positioning-context pool (map fp-entry-unit enemy-entries)
                                               #:enemy-fallback-x ex
                                               #:enemy-fallback-y ey)))
       (define air-enemies-st (filter fp-entry-air? enemy-entries))
       ;; A single MOVE can pull the entire firing group off the line.
       ;; Ignore a raider at workers or damaged buildings only while no ranged
       ;; defender is within one micro beat of melee contact.
       (define covered-raiders
         (and (pair? (frame-perception-ally-ths fp))
              (for/hasheq ([ee (in-list enemy-entries)]
                           #:when (or (melee-in-mineral-line? fp ee)
                                      (and (eq? sid 'home-defense)
                                           (ling-at-damaged-building? fp ee)))
                           #:do [(define ep (lookup-sim-unit-profile (fp-entry-sym ee)))
                                 (define reach
                                   (+ (sim-unit-profile-radius ep) (sim-unit-profile-gnd-range ep)
                                      (* (sim-unit-profile-speed ep)
                                         (/ ONSCREEN-MICRO-BEAT-FRAMES SC2-FASTER-FPS))))]
                           #:unless
                           (fp-grid-ormap-within
                            (frame-perception-ally-ground-grid fp) (fp-entry-x ee) (fp-entry-y ee)
                            (+ reach 2.0) ; physics: includes large ground unit radii
                            (lambda (a d2)
                              (and (fp-entry-combat? a)
                                   (not (fp-entry-true-worker? a))
                                   (> (sim-unit-profile-gnd-range (lookup-sim-unit-profile (fp-entry-sym a))) 1.5)
                                   (<= d2 (sqr (+ reach (unit-collision-radius (fp-entry-sym a)))))))
                            #:include-bldgs? #f))
                (values ee #t))))
       ;; If the raider can already hit a closer worker, backing up
       ;; gives it more time at the line. Other threats still count.
       (define exposed-workers
         (and (eq? sid 'home-defense) (null? hazards)
              (pair? (frame-perception-ally-workers fp))
              (for/hasheq ([ee (in-list enemy-entries)]
                           #:unless (or (fp-entry-bldg? ee) (fp-entry-hallucination? ee))
                           #:when (eqv? (hash-ref (fp-entry-unit ee) 'display-type 1) 1)
                           #:do [(define ep (lookup-sim-unit-profile (fp-entry-sym ee)))
                                 (define r (sim-unit-profile-gnd-range ep))]
                           #:when (> r 1.5)
                           #:do [(define w
                                   (fp-grid-nearest (frame-perception-ally-ground-grid fp)
                                                    (fp-entry-x ee) (fp-entry-y ee)
                                                    (+ r (sim-unit-profile-radius ep)
                                                       (unit-collision-radius 'scv)) ; physics: all three workers share this radius
                                                    #:include-bldgs? #f #:pred fp-entry-true-worker?))]
                           #:when w)
                (values ee (dist2d (fp-entry-x w) (fp-entry-y w) (fp-entry-x ee) (fp-entry-y ee))))))
       (define bio-melee-kite-urgent?
         (melee-swarm-closing-on-bio? pool enemy-entries scx scy))
       (define max-enemy-gnd-rng
         (for/fold ([mr 0.0]) ([ee (in-list enemy-entries)] #:when (not (fp-entry-bldg? ee)))
           (flmax mr (sim-unit-profile-gnd-range (lookup-sim-unit-profile (fp-entry-sym ee))))))
       (define screeners-cnt
         (for/sum ([u (in-list pool)])
           (if (memq (uh-sym u) '(zealot marauder immortal ultralisk archon hellbat)) 1 0)))
       (define (enemy-hunter-cnt-within-145t x0 y0)
         (for/sum ([ee (in-list enemy-entries)])
           (if (and (memq (fp-entry-sym ee) '(stalker viking viking-fighter corruptor))
                    (fl<= (dist2d x0 y0 (fp-entry-x ee) (fp-entry-y ee)) 14.5)) ; physics: <=14.5t Blink/air-hunter pounce horizon
               1 0)))
       (define (hunted-cooling-cap-art? u)
         (and (memq (uh-sym u) '(tempest colossus brood-lord broodlord))
              (fl> (uh-weapon-cooldown-frames u) READY-COOLDOWN-MAX-FRAMES)
              (let-values ([(ux0 uy0) (uh-xy u scx scy)])
                (>= (max (enemy-hunter-cnt-within-145t ux0 uy0)
                         (enemy-hunter-cnt-within-145t scx scy))
                    4)))) ; pro-data: >=4 enemy hunters within 14.5t forces capital-artillery rear kite
       (define viking-cannon-standoff-ht (make-hasheqv))
       (define viking-air-kite-ht (make-hasheqv))
       (define tempest-standoff-ht (make-hasheqv))
       (define tempest-kite-ht (make-hasheqv))
       (define brood-lord-leash-ht (make-hasheqv))
       (define ht-rear-leash-ht (make-hasheqv))
       (define-values (fg-buf-x fg-buf-y has-fg-buf?)
         (let ()
           (define-values (s1x s1y c1 s2x s2y c2)
             (for/fold ([x1 0.0] [y1 0.0] [n1 0] [x2 0.0] [y2 0.0] [n2 0]) ([au (in-list pool)])
               (define asym (uh-sym au))
               (cond
                 [(or (uh-flying? au)
                      (memq asym '(sentry high-templar viper infestor infestor-burrowed ghost disruptor disruptor-phased
                                   probe scv drone drone-burrowed)))
                  (values x1 y1 n1 x2 y2 n2)]
                 [(memq asym '(zealot immortal archon adept ultralisk roach marauder hellbat))
                  (let-values ([(ax0 ay0) (uh-xy au scx scy)])
                    (values (fl+ x1 ax0) (fl+ y1 ay0) (+ n1 1) x2 y2 n2))]
                 [else
                  (let-values ([(ax0 ay0) (uh-xy au scx scy)])
                    (values x1 y1 n1 (fl+ x2 ax0) (fl+ y2 ay0) (+ n2 1)))])))
           (cond
             [(> c1 0) (values (fl/ s1x (exact->inexact c1)) (fl/ s1y (exact->inexact c1)) #t)]
             [(> c2 0) (values (fl/ s2x (exact->inexact c2)) (fl/ s2y (exact->inexact c2)) #t)]
             [else (values scx scy #f)])))
       (define (sentry-aura-pocket-ready? u0)
         (and (eq? (uh-sym u0) 'sentry)
              (or (fl>= (to-fl (hash-ref u0 'energy 0.0) 0.0) 75.0) ; physics: >=75.0e GuardianShield ready
                  (let ([bs (hash-ref u0 'buffs '())])
                    (or (and (list? bs) (or (memq 'guardian-shield bs) (memv 18 bs))) ; physics: SC2 buff 18 GuardianShield
                        (and (vector? bs)
                             (for/or ([b (in-vector bs)])
                               (or (eq? b 'guardian-shield) (eqv? b 18)))))))))
       (define caster-leash-units '())
       (define unloaded-medivac-units '())
       (define unloaded-escort-prisms '())
       (define ready-non-casters '())
       (define cooling-non-casters '())
       (define dive-inward-non-casters '())
       (define dive-target-entries '())
       ;; Every unit scores the same enemy formation. Keep the original
       ;; order for ties and evaluate the weapon matchup per attacker.
       (define siege-targets
         (for/list ([ee (in-list enemy-entries)]
                    #:when (memq (fp-entry-sym ee)
                                 '(tempest brood-lord carrier battlecruiser liberator-ag
                                   siege-tank-sieged colossus lurker-burrowed lurker-mp-burrowed)))
           ee))
       (define cannon-present?
         (or (positive? (fp-enemy-count fp 'photon-cannon))
             (for/or ([ee (in-list enemy-entries)]) (eq? (fp-entry-sym ee) 'photon-cannon))))
       (for ([u (in-list pool)])
         (define sym (uh-sym u))
         (define u-fly? (uh-flying? u))
         (define mode (uh-mode-sym u))
         (define profile (lookup-sim-unit-profile mode))
         (define rng (unit-max-range u profile))
         (define cd (uh-weapon-cooldown-frames u))
         (define-values (ux uy) (uh-xy u scx scy))
         (cond
           [(memq sym MOBILE-DETECTOR-COVER-SYMS)
            (void)] ; handled in universal escort-detector-units block below
           [(and (eq? sid 'main-army)
                 (eq? sym 'warp-prism)
                 (fl<= (+ (to-fl (hash-ref u 'cargo-space-taken 0) 0.0)
                          (if (pair? (hash-ref u 'passengers #f)) 1.0 0.0))
                       0.0)) ; physics: 0-cargo main-army escort WarpPrism parks 6.8t behind centroid for 1528 phasing
            (set! unloaded-escort-prisms (cons u unloaded-escort-prisms))]
           [(medivac-unloaded? u)
            ;; Unloaded Medivacs never A-move ahead of bio; tether 3.8t behind bio centroid!
            (define proj-rel (fl+ (fl* (fl- ux scx) fux) (fl* (fl- uy scy) fuy)))
            (when (or (fl> proj-rel -2.0) ; physics: drifting ahead of -2.0t rear pocket behind bio
                      (for/or ([ee (in-list enemy-entries)] #:when (not (fp-entry-bldg? ee)))
                        (fl<= (dist2d ux uy (fp-entry-x ee) (fp-entry-y ee)) 12.0))) ; physics: 12.0t threat leash
              (set! unloaded-medivac-units (cons u unloaded-medivac-units)))]
           [(and (unit-fragile-caster-leash? u)
                 (not (high-templar-psi-blast-desperation? u pool enemy-entries ally-upgrades)))
            (cond
              [(or (eq? sym 'high-templar) (unarmed-caster? u))
               (define unarmed? (unarmed-caster? u))
               (define ht-en (to-fl (hash-ref u 'energy 0.0) 0.0))
               (define ht-sub75-or-cool? (or (fl< ht-en 75.0) (fl> cd 0.0))) ; physics: <75.0e lacks Storm/Abduct/Fungal or cooling
               (define ht-attack-ord?
                 (for/or ([a (in-list (unit-order-ability-ids-micro u))])
                   (memv a '(19 23 3674)))) ; physics: observed ScanMove and Attack orders
               (define-values (ht-lx ht-ly)
                 (compute-high-templar-rear-leash-pt u pool enemy-entries scx scy fux fuy ex ey))
               (define ahead-of-rear-pocket?
                 (fl> (fl+ (fl* (fl- ux ht-lx) fux) (fl* (fl- uy ht-ly) fuy)) 1.0)) ; physics: >1.0t ahead of rear pocket
               (define ht-exposed?
                 (or (for/or ([ee (in-list enemy-entries)] #:when (entry-is-armed-or-tactical-threat? ee))
                       (fl< (dist2d ux uy (fp-entry-x ee) (fp-entry-y ee))
                            (if ht-sub75-or-cool? 10.5 6.6))) ; physics: >=10.5t <75e leash; >=6.6t cast-ready floor (>6.0t bio, <=9.0t Storm)
                     (and (or ht-sub75-or-cool? (and unarmed? (not (caster-ready-spell-window-hold? u ux uy enemy-entries))))
                          ahead-of-rear-pocket?)))
               (when (or (and (null? enemy-entries)
                              (or ht-attack-ord?
                                  (not (unit-busy-in-fp? fp (uh-tag u)))
                                  (fl> (dist2d ux uy ht-lx ht-ly) 2.5))) ; physics: 2.5t transit escort follow threshold
                         (and (pair? enemy-entries)
                              (or (and ht-attack-ord?
                                       (not (and unarmed? (caster-ready-spell-window-hold? u ux uy enemy-entries))))
                                  ht-exposed?
                                  (and (not (caster-ready-spell-window-hold? u ux uy enemy-entries))
                                       (for/or ([ee (in-list enemy-entries)] #:when (not (fp-entry-bldg? ee)))
                                         (fl<= (dist2d ux uy (fp-entry-x ee) (fp-entry-y ee)) 14.0)))))) ; physics: 14.0t rear caster leash horizon
                 (hash-set! ht-rear-leash-ht (uh-tag u) (cons ht-lx ht-ly))
                 (set! caster-leash-units (cons u caster-leash-units)))]
              [else
               ;; Do NOT yank cast-ready (>=75e) Viper/Infestor backward at <=12t while spell target sits at 7.5..14t (>6.5t safe)
               (when (and (not (caster-ready-spell-window-hold? u ux uy enemy-entries))
                          (for/or ([ee (in-list enemy-entries)] #:when (not (fp-entry-bldg? ee)))
                            (fl<= (dist2d ux uy (fp-entry-x ee) (fp-entry-y ee)) 12.0))) ; physics: 12.0t caster safety leash
                 (set! caster-leash-units (cons u caster-leash-units)))])]
           [(and has-fg-buf? (sentry-aura-pocket-ready? u))
            ;; Keep >=75e / GuardianShield-active Sentries at 2.5..3.5t behind front ground buffer (inside 4.5t aura!)
            (define s-rel (fl+ (fl* (fl- ux fg-buf-x) fux) (fl* (fl- uy fg-buf-y) fuy)))
            (cond
              [(or (fl> s-rel -2.5) (fl< s-rel -3.5)) ; physics: 2.5..3.5t aura pocket behind front ground buffer
               (define spx (clamp-playable (fl- fg-buf-x (fl* 3.0 fux)))) ; physics: 3.0t GuardianShield pocket center
               (define spy (clamp-playable (fl- fg-buf-y (fl* 3.0 fuy))))
               (hash-set! ht-rear-leash-ht (uh-tag u) (cons spx spy))
               (set! caster-leash-units (cons u caster-leash-units))]
              [else
               (set! ready-non-casters (cons u ready-non-casters))])]
           [(and (eq? sym 'carrier)
                 (for/or ([ee (in-list enemy-entries)] #:when (not (fp-entry-bldg? ee)))
                   (and (fl> (sim-unit-profile-air-range (lookup-sim-unit-profile (fp-entry-sym ee))) 0.0)
                        (fl<= (dist2d ux uy (fp-entry-x ee) (fp-entry-y ee)) 6.5)))) ; physics: 6.5t Carrier leash outside Marine 5t range
            (set! cooling-non-casters (cons u cooling-non-casters))]
           [else
            ;; NEVER push long-range backline artillery/flyers (Colossus/Tempest/Carrier/BroodLord/Tank/Lurker/Immortal/Sentry/Liberator) into inward cooldown dives!
            ;; A Viking's standoff point is independent of which siege
            ;; target is under consideration.
            (define cannon-standoff
              (and cannon-present? (eq? mode 'viking)
                   (viking-cannon-phoenix-standoff-pt fp ux uy enemy-entries cd home-x home-y)))
            (define outranged-siege-cap-ee
              (and (not cannon-standoff)
                   (not (memq sym BACKLINE-NO-DIVE-SYMS))
                   (for/fold ([best-ee #f] [best-d 999.0] #:result best-ee)
                             ([ee (in-list siege-targets)]
                              ;; A reload step toward siege at another base can
                              ;; pull a guard out of the fight before its next shot.
                              #:unless (and (or (eq? (hash-ref field-fighters (uh-tag u) #f) 'guard)
                                                (miners-exposed? ee))
                                            (not (guard-contact? u ee))))
                     (define esym (fp-entry-sym ee))
                     (define ep (lookup-sim-unit-profile esym))
                     (define e-rng-vs-u
                       (if u-fly?
                           (if (eq? esym 'tempest) 14.0 (sim-unit-profile-air-range ep)) ; physics: Tempest 14.0t, BC 6.0t ATS air range
                           (sim-unit-profile-gnd-range ep)))
                     (define e-max-rng
                       (cond
                         [(eq? esym 'tempest) 14.0] ; physics: Tempest 14.0t Kinetic Overload range
                         [(eq? esym 'battlecruiser)
                          (if u-fly? 6.0 10.0)] ; physics: BC 6.0t ATS air weapon range (Vikings kite at 8.5..9.0t!), 10.0t vs ground
                         [else (flmax (sim-unit-profile-gnd-range ep) (sim-unit-profile-air-range ep))]))
                     (define d (dist2d ux uy (fp-entry-x ee) (fp-entry-y ee)))
                     (define eff-d
                       (if (and (eq? esym 'tempest) (can-unit-attack-entry? u ee ux uy))
                           (fl- d 4.0) ; physics: prioritize closing 14.0t Tempest deadzone over shorter-range ground siege
                           d))
                     (if (and (fl< eff-d best-d)
                              (not (and (or (eq? (uh-mode-sym u) 'viking)
                                            (eq? sym 'corruptor))
                                        (memq esym '(tempest battlecruiser carrier))
                                        (viking-tempest-cannon-standoff-pt fp ux uy ee st
                                                                           #:unit-sym (if (eq? sym 'corruptor) 'corruptor 'viking))))
                              (or (fl> e-rng-vs-u (fl+ rng 0.5)) ; physics: enemy siege/capital outranges unit
                                  (and (can-unit-attack-entry? u ee ux uy)
                                       (fl> e-max-rng (fl+ rng 0.5))))) ; physics: anti-artillery unit diving long-range siege/capital
                         (values ee eff-d)
                         (values best-ee best-d)))))
            (cond
              [outranged-siege-cap-ee
               ;; Law 2: Suppress backward kiting when mobile brawler is outranged by siege/capital; dive inside <=6.0t on Tempests
               (define sc-d (dist2d ux uy (fp-entry-x outranged-siege-cap-ee) (fp-entry-y outranged-siege-cap-ee)))
               (define dive-tempest? (eq? (fp-entry-sym outranged-siege-cap-ee) 'tempest))
               (define inward-r
                 (if dive-tempest?
                     (flmin 4.8 (flmax 1.5 (fl- rng 2.0))) ; physics: <=4.8t (inside <=6.0t) deadzone close-in onto 14.0t Tempest
                     (flmax 1.5 (fl- rng 2.0)))) ; physics: rng - 2.0t inward dive pocket
               (if (and (fl> rng 1.5)
                        (fl> cd READY-COOLDOWN-MAX-FRAMES)
                        (can-unit-attack-entry? u outranged-siege-cap-ee ux uy)
                        (fl> sc-d inward-r))
                   (begin
                     (set! dive-inward-non-casters (cons u dive-inward-non-casters))
                     (set! dive-target-entries (cons outranged-siege-cap-ee dive-target-entries)))
                   (set! ready-non-casters (cons u ready-non-casters)))]
              [else
               (define vk-cannon-pullback?
                 (or (and (or (eq? (uh-mode-sym u) 'viking)
                              (eq? sym 'corruptor))
                          (let ([te (for/fold ([bt #f] [bd 999.0] #:result bt)
                                              ([ee (in-list enemy-entries)]
                                               #:when (memq (fp-entry-sym ee) '(tempest battlecruiser carrier)))
                                      (define d0 (dist2d ux uy (fp-entry-x ee) (fp-entry-y ee)))
                                      (if (fl< d0 bd) (values ee d0) (values bt bd)))])
                            (define vk-st (and te (viking-tempest-cannon-standoff-pt
                                                   fp ux uy te st
                                                   #:unit-sym (if (eq? sym 'corruptor) 'corruptor 'viking))))
                            (and vk-st
                                 (not (and (not (vector-ref vk-st 2)) (escort-shot? u)))
                                 (begin
                                   (hash-set! viking-cannon-standoff-ht (uh-tag u) vk-st)
                                   (or (fl> cd READY-COOLDOWN-MAX-FRAMES)
                                       (not (vector-ref vk-st 2))
                                       (fl< (dist2d ux uy (fp-entry-x te) (fp-entry-y te)) 8.4) ; physics: <8.4t inside 9.0t edge band
                                       (for/or ([ce (in-list (vector-ref vk-st 3))])
                                         (fl<= (dist2d ux uy (fp-entry-x ce) (fp-entry-y ce)) 7.3))))))) ; physics: <=7.3t Cannon AA buffer
                     (and cannon-standoff
                          (begin
                            (hash-set! viking-cannon-standoff-ht (uh-tag u) cannon-standoff)
                            #t))))
               (define vk-air-kite-pullback?
                 (and (not vk-cannon-pullback?)
                      (eq? (uh-mode-sym u) 'viking)
                      (fl>= cd VIKING-AIR-KITE-MIN-CD-FRAMES)
                      (pair? air-enemies-st)
                      (let ([kpt (viking-air-kite-step-pt ux uy air-enemies-st)])
                        (and kpt
                             (begin
                               (hash-set! viking-air-kite-ht (uh-tag u) kpt)
                               #t)))))
               (define tp-standoff-pullback?
                 (and (eq? sym 'tempest)
                      (let ([spt (tempest-outnumbered-standoff-pt fp ux uy enemy-entries st)])
                        (and spt
                             (begin
                               (hash-set! tempest-standoff-ht (uh-tag u) spt)
                               #t)))))
               (define tp-kite-pullback?
                 (and (not tp-standoff-pullback?)
                      (eq? sym 'tempest)
                      (fl>= cd TEMPEST-AIR-KITE-MIN-CD-FRAMES)
                      (let ([kpt (tempest-kite-step-pt ux uy enemy-entries)])
                        (and kpt
                             (begin
                               (hash-set! tempest-kite-ht (uh-tag u) kpt)
                               #t)))))
               (define bl-umbilical-pullback?
                 (and (memq sym '(brood-lord broodlord))
                      (let ([uvec (brood-lord-aa-umbilical-target-pt
                                   fp ux uy ex ey enemy-entries
                                   #:ally-units pool
                                   #:owm-unit-counts owm-uc-on
                                   #:cooldown-frames cd)])
                        (and uvec
                             (vector-ref uvec 4)
                             (begin
                               (hash-set! brood-lord-leash-ht (uh-tag u)
                                          (cons (vector-ref uvec 0) (vector-ref uvec 1)))
                               #t)))))
               (define backline-rear-leash-needed?
                 (or vk-cannon-pullback?
                     vk-air-kite-pullback?
                     tp-standoff-pullback?
                     tp-kite-pullback?
                     bl-umbilical-pullback?
                     (hunted-cooling-cap-art? u)
                     (and (memq sym BACKLINE-REAR-LEASH-SYMS)
                          (not (eq? sym 'tempest)) ; pro-data: Tempests use dedicated tp-standoff/tp-kite AA handlers, never flee ground-only units
                          (pair? enemy-entries)
                          (or (let-values ([(lx0 ly0) (compute-caster-rear-leash-pt eff-pos-ctx u #:enemy-fallback-x ex #:enemy-fallback-y ey)])
                                (and lx0 ly0 #t))
                              (for/or ([ee (in-list enemy-entries)] #:when (not (fp-entry-bldg? ee)))
                                (define ep (lookup-sim-unit-profile (fp-entry-sym ee)))
                                (define e-rng (if u-fly?
                                                  (if (eq? (fp-entry-sym ee) 'tempest) 14.0 (sim-unit-profile-air-range ep)) ; physics: 14.0t Tempest air range
                                                  (sim-unit-profile-gnd-range ep)))
                                (and (fl> e-rng 0.0) ; physics: only leash away from enemies that can hit this unit's domain
                                     (fl<= (dist2d ux uy (fp-entry-x ee) (fp-entry-y ee))
                                           (flmax (fl+ rng 1.5) (fl+ e-rng 1.5))))))))) ; physics: enemy firing or artillery danger envelope
               (define u-stim-bio?
                 (and (memq sym '(marine marauder))
                      (uh-stimmed? u ability-st frame)))
               (define kite-worthy-threat?
                 (or backline-rear-leash-needed?
                     (for/or ([ee (in-list enemy-entries)]
                              #:when (not (fp-entry-bldg? ee)))
                       (define ep (lookup-sim-unit-profile (fp-entry-sym ee)))
                       (define e-rng (if u-fly?
                                         (sim-unit-profile-air-range ep)
                                         (sim-unit-profile-gnd-range ep)))
                       (define d (dist2d ux uy (fp-entry-x ee) (fp-entry-y ee)))
                       ;; A Queen cannot use her longer air weapon against a ground
                       ;; pursuer. Preserve the escape distance for unanswered fire.
                       (define weapon-reach (attack-range-vs-visible mode profile ee ux uy))
                       (define reach (or weapon-reach rng))
                       (define outrange-margin (if u-stim-bio? 1.25 0.25)) ; physics: Stimmed Bio (4.725 tps) stutters vs 6t Stalkers/Marauders/Hydras, only holds vs >=7t artillery
                       (and (fl> e-rng 0.0) ; physics: only kite enemies that can actually attack this unit's domain
                            (not (and exposed-workers weapon-reach (not u-fly?)
                                      (fl< (hash-ref exposed-workers ee +inf.0) d)
                                      (memv (hash-ref u 'order-ability-id 0) '(23 3674))
                                      (fl<= d (fl+ reach (fl+ (sim-unit-profile-radius ep)
                                                              (sim-unit-profile-radius profile))))))
                            (not (and covered-raiders (hash-ref covered-raiders ee #f)))
                            (if (fl> e-rng (fl+ reach outrange-margin)) ; physics: enemy outranges unit -> only kite point-blank overlap <= reach - 1.2t
                                (fl<= d (flmax 2.2 (fl- reach 1.2)))
                                (fl<= d (fl+ reach 1.2))))))) ; physics: equal/shorter-range threat -> kite inside reach + 1.2t
               ;; W56-P0-2A: Scale mid-cooldown kite/hold thresholds proportionally to actual weapon cooldown
               ;; (Stimmed Marine full cd = 9.1f -> kites for cd >= 3.2f, never moves in last <=2.5f fire windup!)
               (define eff-weapon-cd-f (unit-eff-weapon-cooldown-frames u ability-st frame))
               (define unit-ready-cd-thresh
                 (flmin READY-COOLDOWN-MAX-FRAMES
                        (flmax 2.5 (fl* 0.35 eff-weapon-cd-f)))) ; physics: >=2.5f windup protection, 0.35x weapon-cd proportional stutter threshold
               (define screened-hold-max-cd
                 (flmin 10.0
                        (flmax 2.5 (fl* 0.35 eff-weapon-cd-f)))) ; physics: proportional screened hold (3.2f Stim Marine vs 10.0f Stalker/Roach)
               ;; Cohesion guard: when >=3 tanky frontline screeners engage enemy ranged units, keep mid-cd ground backline firing
               (define screened-mid-cd-hold?
                 (and (not bio-melee-kite-urgent?)
                      (not (memq sym BACKLINE-REAR-LEASH-SYMS))
                      (>= screeners-cnt 3) ; governor-param: >=3 frontline tanky screeners
                      (fl> max-enemy-gnd-rng 2.0) ; physics: enemy is ranged, not pure melee swarm
                      (fl<= cd screened-hold-max-cd) ; physics: proportional mid-cooldown hold (never locks out Stimmed Marines!)
                      (not (and u-fly?
                                (or (fl>= rng 8.5) ; physics: >=8.5t long-range flyer kiter stays at air standoff
                                    (memq sym '(viking viking-fighter corruptor tempest)))))
                      (not (memq sym '(zealot marauder immortal ultralisk archon hellbat)))))
               (define ghost-cast-window-hold?
                 (and (eq? sym 'ghost)
                      (caster-ready-spell-window-hold? u ux uy enemy-entries)))
               (if (and (not (eq? sym 'siege-tank-sieged))
                        (or vk-cannon-pullback?
                            vk-air-kite-pullback?
                            tp-standoff-pullback?
                            tp-kite-pullback?
                            bl-umbilical-pullback?
                            (and (fl> rng 1.5)
                                 (fl> cd unit-ready-cd-thresh)
                                 kite-worthy-threat?
                                 (not ghost-cast-window-hold?)
                                 (not screened-mid-cd-hold?))))
                   (set! cooling-non-casters (cons u cooling-non-casters))
                   (set! ready-non-casters (cons u ready-non-casters)))])]))

       ;; FP-8b Human Cohort Rule: when >=4 non-casters exist, ONLY split cohorts when each active non-caster cohort has >=4 units
       (define nc-total (+ (length ready-non-casters) (length cooling-non-casters) (length dive-inward-non-casters)))
       (define any-melee-or-screener-engaged?
         (for/or ([u (in-list ready-non-casters)])
           (or (fl<= (unit-max-range u) 1.5)
               (memq (uh-sym u)
                     (if bio-melee-kite-urgent?
                         '(zealot immortal ultralisk archon hellbat)
                         '(zealot marauder immortal ultralisk archon hellbat))))))
       (define-values (ready-units cooling-units dive-inward-units)
         (cond
           [(and (pair? dive-inward-non-casters) (null? cooling-non-casters))
            (cond
              [(or (< nc-total 4) ; pro-data: small <4-unit skirmish keeps natural split
                   (null? ready-non-casters)
                   (and (>= (length ready-non-casters) 4) ; pro-data: >=4 ready & >=4 dive-inward required for 2-cohort dive split
                        (>= (length dive-inward-non-casters) 4)))
               (values ready-non-casters caster-leash-units dive-inward-non-casters)]
              [else
               ;; Never merge ready shooters into pure batch-move dive-inward-units!
               (values (append dive-inward-non-casters ready-non-casters) caster-leash-units '())])]
           [else
            (define keep-dive?
              (and (pair? dive-inward-non-casters)
                   (or (< nc-total 4)
                       (and (>= (length dive-inward-non-casters) 4) ; pro-data: >=4 cohort minimum for separate inward dive batch
                            (or (null? ready-non-casters) (>= (length ready-non-casters) 4))
                            (or (null? cooling-non-casters) (>= (length cooling-non-casters) 4))))))
            (define eff-dive (if keep-dive? dive-inward-non-casters '()))
            (define raw-eff-ready
              (if keep-dive?
                  ready-non-casters
                  (append dive-inward-non-casters ready-non-casters)))
            (define-values (anchored-ready-tanks eff-ready)
              (partition (lambda (u) (eq? (uh-sym u) 'siege-tank-sieged)) raw-eff-ready))
            (define rem-nc (+ (length eff-ready) (length cooling-non-casters)))
            (define any-ready-shooter-in-range?
              (for/or ([u (in-list eff-ready)])
                (define-values (ux uy) (uh-xy u scx scy))
                (for/or ([ee (in-list enemy-entries)] #:when (not (fp-entry-bldg? ee)))
                  (define eff-r (can-unit-attack-entry? u ee ux uy))
                  (and eff-r (fl<= (dist2d ux uy (fp-entry-x ee) (fp-entry-y ee)) (fl+ eff-r 0.75)))))) ; physics: target within weapon range
            (define has-short-ground-ready?
              (for/or ([ru (in-list eff-ready)])
                (and (not (uh-flying? ru))
                     (fl< (unit-max-range ru) 7.5)))) ; physics: <7.5t ground shooter (e.g. 5t Marine)
            (define vk-air-kite-cnt
              (+ (hash-count viking-air-kite-ht)
                 (hash-count tempest-kite-ht)
                 (hash-count tempest-standoff-ht)
                 (hash-count brood-lord-leash-ht)))
            (define-values (sep-fly-kiters mergeable-cooling)
              (partition (lambda (cu)
                           (or (memq (uh-sym cu) BACKLINE-REAR-LEASH-SYMS)
                               (hunted-cooling-cap-art? cu)
                               (hash-has-key? viking-cannon-standoff-ht (uh-tag cu))
                               (hash-has-key? tempest-standoff-ht (uh-tag cu))
                               (hash-has-key? brood-lord-leash-ht (uh-tag cu))
                               (and (or (hash-has-key? viking-air-kite-ht (uh-tag cu))
                                        (hash-has-key? tempest-kite-ht (uh-tag cu)))
                                    (or (< rem-nc 4) (>= vk-air-kite-cnt 4))) ; pro-data: >=4 cooling Vikings/Tempests kite as cohesive FP-8 cohort
                               (and has-short-ground-ready?
                                    (uh-flying? cu)
                                    (or (fl>= (unit-max-range cu) 8.5) ; physics: >=8.5t long-range flyer kiter
                                        (memq (uh-sym cu) '(viking viking-fighter corruptor tempest brood-lord broodlord))))))
                         cooling-non-casters))
            (define ready-tempest-14t-cnt
              (for/sum ([ru (in-list eff-ready)])
                (if (and (eq? (uh-sym ru) 'tempest)
                         (fl< (uh-weapon-cooldown-frames ru) TEMPEST-AIR-KITE-MIN-CD-FRAMES)
                         (let-values ([(tx0 ty0) (uh-xy ru scx scy)])
                           (for/or ([ee (in-list enemy-entries)])
                             (and (> (fp-entry-tag ee) 0)
                                  (can-unit-attack-entry? ru ee tx0 ty0)
                                  (fl<= (dist2d tx0 ty0 (fp-entry-x ee) (fp-entry-y ee)) 14.5))))) ; physics: <=14.5t Tempest ready focus range
                    1 0)))
            (cond
              [(< rem-nc 4) ; pro-data: small <4-unit skirmish keeps natural ready/cooling split
               (values (append anchored-ready-tanks eff-ready) (append caster-leash-units cooling-non-casters) eff-dive)]
              [(and (>= (length eff-ready) 4) ; pro-data: >=4 ready & >=4 cooling/leash required for 2-cohort stutter split
                    (>= (+ (length caster-leash-units) (length cooling-non-casters)) 4))
               (values (append anchored-ready-tanks eff-ready) (append caster-leash-units cooling-non-casters) eff-dive)]
              [(and (>= vk-air-kite-cnt 4) ; pro-data: >=4 cooling Vikings/Tempests with <4 ready step back unless >=2 ready Tempests have a 14t shot!
                    (< (length eff-ready) 4)
                    (< ready-tempest-14t-cnt 2) ; pro-data: preserve >=2 ready Tempests firing batch-attack-unit volley
                    (not any-melee-or-screener-engaged?))
               (values anchored-ready-tanks (append caster-leash-units eff-ready cooling-non-casters) eff-dive)]
              [(and bio-melee-kite-urgent?
                    (< (length eff-ready) 4) ; pro-data: <4 ready vs >=35% melee <=4.0t kites full >=4 Bio batch backward
                    (pair? cooling-non-casters))
               (values anchored-ready-tanks (append caster-leash-units eff-ready cooling-non-casters) eff-dive)]
              [(or (>= (* 2 (length eff-ready)) rem-nc) ; pro-data: majority ready or ready shooter in range keeps squad firing
                   (>= ready-tempest-14t-cnt 2) ; pro-data: >=2 ready Tempests fire batch-attack-unit while cooling Tempests kite
                   any-melee-or-screener-engaged?
                   any-ready-shooter-in-range?)
               (values (append anchored-ready-tanks mergeable-cooling eff-ready)
                       (append caster-leash-units sep-fly-kiters)
                       eff-dive)]
              [else
               (values anchored-ready-tanks (append caster-leash-units eff-ready cooling-non-casters) eff-dive)])]))

       (define eff-live-cnt
         (max total-combat-cnt
              (if (frame-perception? fp) (length (frame-perception-ally-combat-units fp)) 0)))
       (define-values (final-ready-units final-cooling-units hold-backline-only?)
         (let* ([has-hunted-or-cannon-kite?
                 (for/or ([cu (in-list cooling-units)])
                   (or (hunted-cooling-cap-art? cu)
                       (hash-has-key? viking-cannon-standoff-ht (uh-tag cu))
                       (hash-has-key? tempest-standoff-ht (uh-tag cu))
                       (hash-has-key? tempest-kite-ht (uh-tag cu))
                       (hash-has-key? brood-lord-leash-ht (uh-tag cu))))]
                [has-backline-leash?
                 (or has-hunted-or-cannon-kite?
                     (for/or ([cu (in-list cooling-units)])
                       (memq (uh-sym cu) BACKLINE-REAR-LEASH-SYMS)))]
                [all-exempt-cool?
                 (and (pair? cooling-units)
                      (for/and ([cu (in-list cooling-units)])
                        (unit-caster-or-scout-exempt? cu sid eff-live-cnt)))]
                [req-cool-min
                 (cond [(>= eff-live-cnt 8) 4] ; pro-data: >=4-unit FP8 cohort floor when live-combat >= 8
                       [(>= eff-live-cnt 4) 2] ; pro-data: >=2-unit non-straggler floor when live-combat >= 4
                       [else 1])])
           (cond
             [(or (not has-backline-leash?)
                  all-exempt-cool?
                  (>= (length cooling-units) req-cool-min))
              (values ready-units cooling-units #f)]
             [else
              (define need-pad (- req-cool-min (length cooling-units)))
              (define-values (anchored-only-tanks mobile-ready)
                (partition (lambda (ru)
                             (or (eq? (uh-sym ru) 'siege-tank-sieged)
                                 (let-values ([(rx0 ry0) (uh-xy ru scx scy)])
                                   (caster-ready-spell-window-hold? ru rx0 ry0 enemy-entries))))
                           ready-units))
              (define (ready-tempest-in-14t? u0)
                (and (eq? (uh-sym u0) 'tempest)
                     (fl< (uh-weapon-cooldown-frames u0) TEMPEST-AIR-KITE-MIN-CD-FRAMES)
                     (let-values ([(tx0 ty0) (uh-xy u0 scx scy)])
                       (for/or ([ee (in-list enemy-entries)])
                         (and (> (fp-entry-tag ee) 0)
                              (can-unit-attack-entry? u0 ee tx0 ty0)
                              (fl<= (dist2d tx0 ty0 (fp-entry-x ee) (fp-entry-y ee)) 14.5)))))) ; physics: <=14.5t Tempest ready focus range
              (define rdy-tp-14t-n
                (for/sum ([ru (in-list mobile-ready)]) (if (ready-tempest-in-14t? ru) 1 0)))
              (cond
                [(>= (- (length mobile-ready) need-pad) req-cool-min)
                 (define sorted-pad
                   (sort mobile-ready
                         (lambda (a b)
                           (define rta? (ready-tempest-in-14t? a))
                           (define rtb? (ready-tempest-in-14t? b))
                           (cond
                             [(not (eq? rta? rtb?)) (not rta?)] ; pro-data: never draft ready Tempests to pad cooling cohort
                             [else
                              (define ma? (not (not (memq (uh-sym a) '(zealot archon zergling baneling ultralisk hellbat dark-templar)))))
                              (define mb? (not (not (memq (uh-sym b) '(zealot archon zergling baneling ultralisk hellbat dark-templar)))))
                              (if (not (eq? ma? mb?))
                                  (not ma?)
                                  (let-values ([(ax0 ay0) (uh-xy a scx scy)]
                                               [(bx0 by0) (uh-xy b scx scy)])
                                    (fl< (fl+ (fl* (fl- ax0 scx) fux) (fl* (fl- ay0 scy) fuy))
                                         (fl+ (fl* (fl- bx0 scx) fux) (fl* (fl- by0 scy) fuy)))))]))))
                 (define pad-us (take sorted-pad need-pad))
                 (values (filter (lambda (ru) (not (memq ru pad-us))) ready-units)
                         (append cooling-units pad-us)
                         #f)]
                [(and has-hunted-or-cannon-kite?
                      (>= rdy-tp-14t-n 2)) ; pro-data: keep >=2 ready Tempests firing batch-attack-unit; kite >=2 cooling Tempests cleanly
                 (values ready-units (if (>= (length cooling-units) 2) cooling-units '()) #f)]
                [(and has-hunted-or-cannon-kite?
                      (>= (+ (length cooling-units) (length mobile-ready)) (min req-cool-min 2))) ; pro-data: >=2/4 cohesive retreat cohort avoids 1u spam
                 (values anchored-only-tanks (append cooling-units mobile-ready) #f)]
                [else
                 (values ready-units cooling-units #t)])])))

       ;; An outranged guard can use its reload to return to support
       ;; without waiting for the other defenders to finish their shots.
       (define-values (reload-guards shooters)
         (if (and (eq? sid 'home-defense) (null? hazards)
                  (pair? (frame-perception-ally-static-def fp)))
             (partition
              (lambda (u)
                (and (memq (uh-sym u) '(stalker adept immortal))
                     (fl> max-enemy-gnd-rng (unit-max-range u))
                     (fl> (uh-weapon-cooldown-frames u) READY-COOLDOWN-MAX-FRAMES)))
              final-ready-units)
             (values '() final-ready-units)))
       (define (missing-shields? u)
         (define full (sim-unit-profile-max-shield (lookup-sim-unit-profile (uh-sym u))))
         (< (hash-ref u 'shield full) full))
       (define recharge-step
         (and (pair? reload-guards)
              (or (null? shooters) (> rem 1))
              (ormap missing-shields? reload-guards)
              (let ()
                (define-values (sx sy)
                  (for/fold ([sx 0.0] [sy 0.0]) ([u (in-list reload-guards)])
                    (define-values (x y) (uh-xy u scx scy))
                    (values (fl+ sx x) (fl+ sy y))))
                (define n (exact->inexact (length reload-guards)))
                (define x (fl/ sx n))
                (define y (fl/ sy n))
                ;; Do not turn a short reload into a cross-line regroup.
                (and (for/and ([u (in-list reload-guards)])
                       (define-values (ux uy) (uh-xy u scx scy))
                       (fl<= (dist2d ux uy x y) SHARED-KITE-STEP-TILES))
                     (battery-kite-waypoint fp enemy-entries x y (fl- x fux) (fl- y fuy)
                                            SHARED-KITE-STEP-TILES #:from-hold? #t)))))
       ;; An attack for the ready shooters must not turn a guard around
       ;; halfway through a safe reload step. A fresh escape still wins.
       (define firing-line
         (cond [recharge-step shooters]
               [(null? reload-guards) final-ready-units]
               [else
                (define finishing
                  (for/hasheq ([u (in-list reload-guards)]
                               #:when (and (missing-shields? u)
                                           (finishing-battery-step? fp u SHARED-KITE-STEP-TILES)))
                    (values u #t)))
                (filter-not (lambda (u) (hash-has-key? finishing u)) final-ready-units)]))
       (when (pair? firing-line)
         (emit-ready-attack-batches!
          firing-line
          (if (or recharge-step
                  (pair? final-cooling-units)
                  (pair? dive-inward-units)
                  (pair? unloaded-escort-prisms)
                  (pair? escort-detector-units)
                  (pair? extra-support-det-units))
              1 ; governor-param: reserve 1 batch for active stutter-step / Colossus rear-leash / escort Prism / Detector
              0))) ; physics: 0 reserved batches when no secondary cohort is active

       (when (and recharge-step (> rem 0))
         (try-emit-point! 'batch-move 'move (map uh-tag reload-guards)
                          (car recharge-step) (cdr recharge-step)))

       (when (and (> rem 0)
                  (pair? dive-inward-units)
                  ;; Never emit same-tick inward MOVE(16) alongside a Colossus rear-leash MOVE(16) on the same squad
                  ;; (otherwise selection-batcher averages both same-squad MOVE(16) intents and pulls Colossi inward!)
                  (not (and (pair? final-cooling-units)
                            (not hold-backline-only?)
                            (ormap (lambda (u) (eq? (uh-sym u) 'colossus)) final-cooling-units))))
         (define dn (exact->inexact (length dive-inward-units)))
         (define-values (dcx dcy rsum)
           (for/fold ([sx 0.0] [sy 0.0] [sr 0.0]) ([u (in-list dive-inward-units)])
             (define-values (ux uy) (uh-xy u scx scy))
             (values (fl+ sx ux) (fl+ sy uy) (fl+ sr (unit-max-range u)))))
         (define mcx (fl/ dcx dn))
         (define mcy (fl/ dcy dn))
         (define mean-rng (fl/ rsum dn))
         (define-values (stx sty)
           (if (pair? dive-target-entries)
               (let ([tn (exact->inexact (length dive-target-entries))])
                 (define-values (tsx tsy)
                   (for/fold ([sx 0.0] [sy 0.0]) ([ee (in-list dive-target-entries)])
                     (values (fl+ sx (fp-entry-x ee)) (fl+ sy (fp-entry-y ee)))))
                 (values (fl/ tsx tn) (fl/ tsy tn)))
               (values ex ey)))
         (define dive-has-tempest?
           (for/or ([ee (in-list dive-target-entries)])
             (eq? (fp-entry-sym ee) 'tempest)))
         (define vdx (fl- stx mcx))
         (define vdy (fl- sty mcy))
         (define vd (flmax 1.0 (flsqrt (fl+ (fl* vdx vdx) (fl* vdy vdy)))))
         (define inward-standoff
           (if dive-has-tempest?
               (flmin 4.8 (flmax 1.5 (fl- mean-rng 2.0))) ; physics: <=4.8t (inside <=6.0t) dive pocket directly onto Tempests
               (flmax 1.5 (fl- mean-rng 2.0)))) ; physics: rng - 2.0t inward dive pocket
         (define max-dive-step (if dive-has-tempest? 5.0 2.5)) ; physics: 5.0t fast close-in onto 14.0t Tempests, 2.5t standard step
         (define step-d (flmin max-dive-step (flmax SHARED-KITE-STEP-TILES (fl- vd inward-standoff))))
         (define ix (clamp-playable (fl+ mcx (fl* step-d (fl/ vdx vd)))))
         (define iy (clamp-playable (fl+ mcy (fl* step-d (fl/ vdy vd)))))
         (try-emit-point! 'batch-move 'move (map uh-tag dive-inward-units) ix iy))

       (when (and (> rem 0) (pair? final-cooling-units))
         (cond
           ;; The closest enemy can be a worker. Backing away from it
           ;; can carry us straight into pursuing guards. Hellions still
           ;; line up their splash unless there is a melee screen. Other
           ;; raiders only advance if the step leads away from the guards.
           [(and mineral-center
                 (for/and ([e (in-list enemy-entries)]
                           #:unless (fp-entry-true-worker? e))
                   (cond
                     [flame-center (not (melee-enemy-entry? e))]
                     [(not (unit-can-hit-ground? (fp-entry-unit e))) #t]
                     [else
                      (fl<= (fl+ (fl* (fl- (car mineral-center) scx) (fl- (fp-entry-x e) scx))
                                 (fl* (fl- (cdr mineral-center) scy) (fl- (fp-entry-y e) scy)))
                            0.0)])))
            (define dx (fl- (car mineral-center) scx))
            (define dy (fl- (cdr mineral-center) scy))
            (define d (dist2d scx scy (car mineral-center) (cdr mineral-center)))
            (define scale (fl/ SHARED-KITE-STEP-TILES (flmax SHARED-KITE-STEP-TILES d)))
            (try-emit-point! 'batch-move 'move (map uh-tag final-cooling-units)
                             (fl+ scx (fl* scale dx)) (fl+ scy (fl* scale dy)))]
           [(or hold-backline-only?
                (and (eq? sid 'home-defense) (null? hazards)
                     (pair? (frame-perception-ally-static-def fp))
                     (ordinary-melee-pursuit? enemy-entries)
                     ;; Once raiders reach workers, free the shooters to follow.
                     (not (for/or ([e (in-list enemy-entries)])
                            (melee-in-mineral-line? fp e)))
                     (for/and ([u (in-list final-cooling-units)])
                       (covered-gap? fp u enemy-entries))))
            (define hold-tags
              (for/list ([cu (in-list final-cooling-units)]
                         #:when (not (memv 18 (unit-order-ability-ids-micro cu)))) ; physics: SC2 18 HOLD_POSITION
                (uh-tag cu)))
            (when (pair? hold-tags)
              (try-emit!
               (tactical-command-batch sid (if (= (length hold-tags) 1) 'single-caster 'viewport-box) #t
                                       'batch-hold 'hold-position hold-tags 0 #f #f #f)))]
           [else
            (define cn (exact->inexact (length final-cooling-units)))
            (define all-standoff-or-caster-leash?
              (for/and ([u (in-list final-cooling-units)])
                (or (hash-has-key? viking-cannon-standoff-ht (uh-tag u))
                    (hash-has-key? viking-air-kite-ht (uh-tag u))
                    (hash-has-key? tempest-standoff-ht (uh-tag u))
                    (hash-has-key? tempest-kite-ht (uh-tag u))
                    (hash-has-key? brood-lord-leash-ht (uh-tag u))
                    (hash-has-key? ht-rear-leash-ht (uh-tag u))
                    (unit-fragile-caster-leash? u))))
            (define-values (ccx ccy lsx lsy lcnt)
              (for/fold ([sx 0.0] [sy 0.0] [lx-s 0.0] [ly-s 0.0] [ln 0])
                        ([u (in-list final-cooling-units)])
                (define-values (ux uy) (uh-xy u scx scy))
                (define vk-st0 (hash-ref viking-cannon-standoff-ht (uh-tag u) #f))
                (define vk-ak0 (hash-ref viking-air-kite-ht (uh-tag u) #f))
                (define tp-st0 (hash-ref tempest-standoff-ht (uh-tag u) #f))
                (define tp-ak0 (hash-ref tempest-kite-ht (uh-tag u) #f))
                (define bl-l0  (hash-ref brood-lord-leash-ht (uh-tag u) #f))
                (define ht-l0  (hash-ref ht-rear-leash-ht (uh-tag u) #f))
                (define-values (lx0 ly0)
                  (cond
                    [vk-st0 (values (vector-ref vk-st0 0) (vector-ref vk-st0 1))]
                    [vk-ak0 (values (car vk-ak0) (cdr vk-ak0))]
                    [tp-st0 (values (car tp-st0) (cdr tp-st0))]
                    [tp-ak0 (values (car tp-ak0) (cdr tp-ak0))]
                    [bl-l0  (values (car bl-l0) (cdr bl-l0))]
                    [ht-l0  (values (car ht-l0) (cdr ht-l0))]
                    [else
                     (define-values (clx cly)
                       (compute-caster-rear-leash-pt eff-pos-ctx u
                                                     #:rear-dist 2.8 ; physics: 2.8t rear pocket behind Zealot/Archon/Stalker screen
                                                     #:enemy-fallback-x ex
                                                     #:enemy-fallback-y ey))
                     (if (and clx cly)
                         (values clx cly)
                         ;; W73-L2: Slide body-blocked cooling back-row ranged units laterally onto the firing concave!
                         (compute-lateral-concave-spread-pt eff-pos-ctx u ex ey (unit-max-range u)
                                                            #:in-combat-step? #t))]))
                (if (and lx0 ly0)
                    (values (fl+ sx ux) (fl+ sy uy) (fl+ lx-s lx0) (fl+ ly-s ly0) (+ ln 1))
                    (values (fl+ sx ux) (fl+ sy uy) lx-s ly-s ln))))
            (define mcx (fl/ ccx cn))
            (define mcy (fl/ ccy cn))
            (define kx0 (clamp-playable (fl- mcx (fl* SHARED-KITE-STEP-TILES fux))))
            (define ky0 (clamp-playable (fl- mcy (fl* SHARED-KITE-STEP-TILES fuy))))
            (define-values (kx ky)
              (if (> lcnt 0)
                  (let* ([lfn (exact->inexact lcnt)]
                         [alx (clamp-playable (fl/ lsx lfn))]
                         [aly (clamp-playable (fl/ lsy lfn))]
                         [leash-further-back?
                          (fl< (fl+ (fl* (fl- alx kx0) fux) (fl* (fl- aly ky0) fuy)) 0.0)])
                    (if (or all-standoff-or-caster-leash? leash-further-back?)
                        (values alx aly)
                        (values kx0 ky0)))
                  (values kx0 ky0)))
            ;; Reapers on their own can escape over cliffs. Only apply
            ;; ground spacing when the moving group includes slower infantry.
            (define gap
              (and bio-melee-kite-urgent?
                   (for/or ([u (in-list final-cooling-units)])
                     (memq (uh-sym u) '(marine marauder)))
                   (for/and ([u (in-list final-cooling-units)])
                     (memq (uh-sym u) '(marine marauder reaper)))
                   (swarm-kite-waypoint (filter melee-enemy-entry? enemy-entries)
                                        mcx mcy kx ky SHARED-KITE-STEP-TILES
                                        (for/fold ([r 0.0]) ([u (in-list final-cooling-units)])
                                          (flmax r (unit-collision-radius (uh-sym u)))))))
            (define step
              (or gap
                  (and (eq? sid 'home-defense)
                       (for/and ([u (in-list final-cooling-units)])
                         (memq (uh-sym u) '(stalker adept immortal)))
                       (battery-kite-waypoint fp enemy-entries mcx mcy kx ky SHARED-KITE-STEP-TILES))
                  (and (eq? sid 'home-defense) (zero? lcnt) (null? hazards)
                       (hall-kite-waypoint fp final-cooling-units mcx mcy kx ky))))
            (unless (and holding-field? (not step) (fl= kx kx0) (fl= ky ky0)
                         (keep-field-volley? final-cooling-units enemy-entries kx ky ally-upgrades
                                             (hash-ref nav-meta 'local-kill? #f)))
              (try-emit-point! 'batch-move 'move (map uh-tag final-cooling-units)
                               (if step (car step) kx) (if step (cdr step) ky)))]))

       (when (and (> rem 0) (pair? unloaded-escort-prisms))
         (define non-prism-pool
           (filter (lambda (u) (not (memq (uh-sym u) '(warp-prism warp-prism-phasing)))) pool))
         (define-values (pcx0 pcy0)
           (if (null? non-prism-pool)
               (values scx scy)
               (let ([pn (exact->inexact (length non-prism-pool))])
                 (define-values (psx psy)
                   (for/fold ([sx 0.0] [sy 0.0]) ([u (in-list non-prism-pool)])
                     (define-values (ux uy) (uh-xy u scx scy))
                     (values (fl+ sx ux) (fl+ sy uy))))
                 (values (fl/ psx pn) (fl/ psy pn)))))
         (define ptx (clamp-playable (fl- pcx0 (fl* 6.8 fux)))) ; physics: 6.8t rear escort pocket inside 5.0..9.0t 1528 phase band
         (define pty (clamp-playable (fl- pcy0 (fl* 6.8 fuy))))
         (define lag-prisms
           (filter (lambda (pu)
                     (define-values (ux uy) (uh-xy pu pcx0 pcy0))
                     (define d-p (dist2d ux uy pcx0 pcy0))
                     (define proj-p (fl+ (fl* (fl- ux pcx0) fux) (fl* (fl- uy pcy0) fuy)))
                     (or (fl< d-p 5.2) (fl> d-p 8.8) (fl> proj-p -2.0))) ; physics: outside 5.2..8.8t rear pocket
                   unloaded-escort-prisms))
         (when (pair? lag-prisms)
           (try-emit-point! 'batch-move 'move (map uh-tag lag-prisms) ptx pty)))

       (when (and (> rem 0) (pair? unloaded-medivac-units))
         (define bio-pool (filter (lambda (u) (not (medivac-unloaded? u))) pool))
         (define-values (bcx bcy)
           (if (null? bio-pool)
               (values scx scy)
               (let ([bn (exact->inexact (length bio-pool))])
                 (define-values (bsx bsy)
                   (for/fold ([sx 0.0] [sy 0.0]) ([u (in-list bio-pool)])
                     (define-values (ux uy) (uh-xy u scx scy))
                     (values (fl+ sx ux) (fl+ sy uy))))
                 (values (fl/ bsx bn) (fl/ bsy bn)))))
         (define mtx (clamp-playable (fl- bcx (fl* MEDIVAC-ESCORT-REAR-TILES fux)))) ; physics: 3.0t rear Scan-Move tether behind bio
         (define mty (clamp-playable (fl- bcy (fl* MEDIVAC-ESCORT-REAR-TILES fuy))))
         (try-emit-point! 'batch-attack-pos 'scan-move (map uh-tag unloaded-medivac-units) mtx mty)))

       ;; W57-P1-4 & W65-P0-1: All-Race Mobile Detector Escort (observer / overseer / raven)
       ;; Normal mode: keep 4.0t rear escort pocket away from enemy AA.
       ;; Burrowed Widow Mine / Lurker mode: shift pocket +2.0t (+1.5..2.5t) AHEAD of combat centroid
       ;; clamped safely outside ALL enemy AA weapon ranges so 11t detection beats 5.0t mine trigger!
       ;; Respect strict disjoint squad ownership: emit `escort-detector-units` under `sid` and
       ;; `extra-support-det-units` under `'detectors-support`.
       (when (and (> rem 0) (or (pair? escort-detector-units) (pair? extra-support-det-units)))
         (define (emit-det-escort-move! target-sid det-us otx oty)
           (when (and (> rem 0) (pair? det-us))
             (define owned-dtags
               (filter (lambda (t) (tag-owned-by-squad? t target-sid))
                       (map uh-tag det-us)))
             (when (pair? owned-dtags)
               (if (eq? target-sid sid)
                   (try-emit-point! 'batch-move 'move owned-dtags otx oty)
                   (when (point-in-budget-viewport? budget otx oty)
                     (try-emit!
                      (tactical-command-batch target-sid 'viewport-box #t
                                              'batch-move 'move owned-dtags 0 otx oty #f)))))))
         (define-values (ocx ocy)
           (if (null? pool-no-det)
               (values scx scy)
               (let ([on (exact->inexact (length pool-no-det))])
                 (define-values (osx osy)
                   (for/fold ([sx 0.0] [sy 0.0]) ([u (in-list pool-no-det)])
                     (define-values (ux uy) (uh-xy u scx scy))
                     (values (fl+ sx ux) (fl+ sy uy))))
                 (values (fl/ osx on) (fl/ osy on)))))
         (cond
           [burrowed-mine-or-lurker-known?
            (define-values (dfux dfuy)
              (if near-mine-or-lurker-xy
                  (let* ([dx0 (fl- (car near-mine-or-lurker-xy) ocx)]
                         [dy0 (fl- (cdr near-mine-or-lurker-xy) ocy)]
                         [d0 (flsqrt (fl+ (fl* dx0 dx0) (fl* dy0 dy0)))])
                    (if (fl>= d0 1.0) ; physics: >=1.0t well-defined forward vector toward mine/lurker
                        (values (fl/ dx0 d0) (fl/ dy0 d0))
                        (values fux fuy)))
                  (values fux fuy)))
            (define enemy-aa-threats
              (for/fold ([acc '()]) ([ee (in-list raw-enemy-entries)])
                (define es (fp-entry-sym ee))
                (define ep (lookup-sim-unit-profile es))
                (define air-r
                  (cond
                    [(memq es '(widow-mine widow-mine-burrowed)) 5.0] ; physics: 5.0t Widow Mine air splash trigger range
                    [else (sim-unit-profile-air-range ep)]))
                (if (or (fl> air-r 0.0) (memq es OBSERVER-MICRO-AA-SYMS))
                    (cons (vector (fp-entry-x ee) (fp-entry-y ee)
                                  (fl+ (flmax 5.0 air-r) DETECTOR-AA-SAFE-BUFFER-TILES)) ; physics: air_range + 1.25t safe AA margin
                          acc)
                    acc)))
            (define (pt-aa-safe? px py)
              (for/and ([tv (in-list enemy-aa-threats)])
                (fl>= (dist2d px py (vector-ref tv 0) (vector-ref tv 1)) (vector-ref tv 2))))
            (define-values (otx oty)
              (let loop ([off DETECTOR-MINE-FORWARD-TILES])
                (define cx0 (clamp-playable (fl+ ocx (fl* off dfux))))
                (define cy0 (clamp-playable (fl+ ocy (fl* off dfuy))))
                (cond
                  [(pt-aa-safe? cx0 cy0) (values cx0 cy0)]
                  [(fl> off -6.0) ; physics: step back from +2.0t down to -6.0t until outside enemy AA range
                   (loop (fl- off 0.5))] ; physics: 0.5t AA-safe retreat search step
                  [else
                   (define near-tv
                     (argmin (lambda (tv) (dist2d ocx ocy (vector-ref tv 0) (vector-ref tv 1)))
                             enemy-aa-threats))
                   (define ax0 (vector-ref near-tv 0))
                   (define ay0 (vector-ref near-tv 1))
                   (define safe-r (vector-ref near-tv 2))
                   (define rdx (fl- ocx ax0))
                   (define rdy (fl- ocy ay0))
                   (define rd (flmax 1.0 (flsqrt (fl+ (fl* rdx rdx) (fl* rdy rdy)))))
                   (values (clamp-playable (fl+ ax0 (fl* safe-r (fl/ rdx rd))))
                           (clamp-playable (fl+ ay0 (fl* safe-r (fl/ rdy rd)))))])))
            (define (det-needs-fwd-move? ou)
              (define-values (ux uy) (uh-xy ou ocx ocy))
              (or (not (pt-aa-safe? ux uy))
                  (fl> (dist2d ux uy otx oty) 1.5))) ; physics: >1.5t from AA-safe forward detector pocket
            (emit-det-escort-move! sid (filter det-needs-fwd-move? escort-detector-units) otx oty)
            (emit-det-escort-move! 'detectors-support (filter det-needs-fwd-move? extra-support-det-units) otx oty)]
           [else
            (define near-aa-obs
              (for/fold ([best #f] [bd 18.0] #:result best) ([ee (in-list enemy-entries)])
                (if (memq (fp-entry-sym ee) OBSERVER-MICRO-AA-SYMS)
                    (let ([d0 (dist2d ocx ocy (fp-entry-x ee) (fp-entry-y ee))])
                      (if (fl< d0 bd) (values ee d0) (values best bd)))
                    (values best bd))))
            (define-values (oax oay)
              (if near-aa-obs
                  (let* ([dx0 (fl- (fp-entry-x near-aa-obs) ocx)]
                         [dy0 (fl- (fp-entry-y near-aa-obs) ocy)]
                         [d0 (flmax 1.0 (flsqrt (fl+ (fl* dx0 dx0) (fl* dy0 dy0))))])
                    (values (fl/ dx0 d0) (fl/ dy0 d0)))
                  (values fux fuy)))
            (define otx (clamp-playable (fl- ocx (fl* OBSERVER-MICRO-REAR-TILES oax))))
            (define oty (clamp-playable (fl- ocy (fl* OBSERVER-MICRO-REAR-TILES oay))))
            (define (det-needs-rear-move? ou)
              (define-values (ux uy) (uh-xy ou ocx ocy))
              (define proj-o (fl+ (fl* (fl- ux ocx) oax) (fl* (fl- uy ocy) oay)))
              (or (fl> proj-o -3.0) ; physics: drifting closer than 3.0t behind centroid
                  (fl> (dist2d ux uy otx oty) 2.5))) ; physics: >2.5t from 4.0t rear escort pocket
            (emit-det-escort-move! sid (filter det-needs-rear-move? escort-detector-units) otx oty)
            (when (and (> rem 0) (pair? extra-support-det-units))
              (define-values (obs-movers obs-sx obs-sy obs-n)
                (for/fold ([us '()] [sx 0.0] [sy 0.0] [n 0])
                          ([du (in-list extra-support-det-units)]
                           #:when (eq? (uh-sym du) 'observer))
                  (define pvec (compute-observer-aa-safe-pocket-pt fp du ocx ocy fux fuy raw-enemy-entries))
                  (if (and pvec (vector-ref pvec 3))
                      (values (cons du us) (fl+ sx (vector-ref pvec 0)) (fl+ sy (vector-ref pvec 1)) (+ n 1))
                      (values us sx sy n))))
              (when (and (> obs-n 0) (pair? obs-movers))
                (define ofn (exact->inexact obs-n))
                (emit-det-escort-move! 'detectors-support (reverse obs-movers)
                                       (clamp-playable (fl/ obs-sx ofn))
                                       (clamp-playable (fl/ obs-sy ofn)))))])))

     ;; Priority 1: Live AoE Hazard (when not already run in Priority-0) OR Approaching Enemy Baneling 2-Wing Split
     (when (> rem 0)
       (define-values (haz-bs haz-act)
         (emit-squad-hazard-dodge! sq sv fp budget oledger
                                   (let ([comb (make-hasheqv)])
                                     (for ([(k v) (in-hash acted-tags)] #:when v) (hash-set! comb k #t))
                                     (for ([(k v) (in-hash local-acted)] #:when v) (hash-set! comb k #t))
                                     comb)
                                   (if skip-live-hazards? '() effects)
                                   rem total-combat-cnt
                                   #:dist-to-main dist-to-main
                                   #:enemy-entries enemy-entries
                                   #:include-baneling? #t
                                   #:skip-live-hazards? skip-live-hazards?))
       (for ([(t v) (in-hash haz-act)] #:when v)
         (hash-set! local-acted t #t))
       (for ([hb (in-list haz-bs)])
         (set! batches-rev (cons hb batches-rev))
         (set! rem (max 0 (- rem 1)))))

     (define raw-rem-units
       (filter (lambda (u)
                 (and (not (hash-has-key? local-acted (uh-tag u)))
                      (not (memq (uh-sym u) '(adept-phase-shift disruptor-phased)))))
               vis-units))
     ;; W73-L2: Snapshot previous-beat EHP every 4f in UNIT-PREV-EHP-TABLE without per-tick table allocation
     (for ([u (in-list vis-units)])
       (define ut (uh-tag u))
       (when (> ut 0)
         (define rec (hash-ref UNIT-PREV-EHP-TABLE ut #f))
         (when (or (not (vector? rec))
                   (>= (- frame (vector-ref rec 0)) 4)) ; physics: 4f EHP sample window detects incoming uphill shots
           (define cur-ehp (fp-unit-total-hp u))
           (define old-ehp (if (vector? rec) (vector-ref rec 1) cur-ehp))
           (hash-set! UNIT-PREV-EHP-TABLE ut (vector frame cur-ehp old-ehp)))))

     ;; Helper for blind narrow uphill ramp hold (compute-blind-uphill-retreat-pt) when high-ground vision is absent
     (define (try-blind-uphill-hold-for-unit pos-ctx-u u enemy-hashes-u hg-vis-u?)
       (if (or hg-vis-u? (uh-flying? u))
           (values #f #f)
           (let* ([ut (uh-tag u)]
                  [cur-ehp (fp-unit-total-hp u)]
                  [rec (hash-ref UNIT-PREV-EHP-TABLE ut #f)]
                  [prev-ehp (cond
                              [(not (vector? rec)) cur-ehp]
                              [(= (vector-ref rec 0) frame) (vector-ref rec 2)]
                              [else (vector-ref rec 1)])]
                  [under-fire? (fl< cur-ehp (fl- prev-ehp 0.5))]
                  [uz-cand
                   (or (for/fold ([mz #f]) ([ee (in-list enemy-entries)])
                         (define z (fp-unit-ground-z (fp-entry-unit ee)))
                         (if (and z (or (not mz) (fl> z mz))) z mz))
                       (let ([nvz (and (hash? nav-meta) (hash-ref nav-meta 'uphill-z #f))])
                         (and (real? nvz) (to-fl nvz 12.0))))])
             (compute-blind-uphill-retreat-pt
              pos-ctx-u u
              #:prev-hp prev-ehp
              #:under-fire? under-fire?
              #:enemy-units enemy-hashes-u
              #:uphill-target-x ex
              #:uphill-target-y ey
              #:uphill-z uz-cand
              #:weapon-range (unit-max-range u)))))

     ;; A move past the defenders can send both wings through one trap.
     ;; Let nearby ranged units fire first. Re-evaluate from vision each frame.
     (define (try-clear-ward! pool)
       (and near-enemy-e
            (memq (fp-entry-sym near-enemy-e) '(oracle-stasis-trap stasis-ward))
            (>= rem 2)
            (positive? (fp-entry-tag near-enemy-e))
            (point-in-safe-viewport? ex ey)
            (let ([ward (fp-entry-unit near-enemy-e)])
              (and (eqv? (hash-ref ward 'display-type 0) 1)
                   (memv (hash-ref ward 'cloak 0) '(2 3)) ; physics: detected or uncloaked
                   (not (hash-ref ward 'is-shimmer? #f))))
            (fl<= (point-segment-dist-sq ex ey scx scy
                                          (squad-record-objective-x sq) (squad-record-objective-y sq))
                  (fl* 2.5 2.5)) ; physics: ward trigger corridor
            (zero-armed-enemies-in-weapon-window? pool enemy-entries scx scy)
            (let-values ([(front back)
                          (partition (lambda (u) (memq (uh-sym u) '(zergling baneling zealot))) pool)])
              (define (shooter? u)
                (define-values (x y) (uh-xy u scx scy))
                (define r (can-unit-attack-entry? u near-enemy-e x y))
                (and r (fl>= r 4.0) ; physics: fire outside the ward
                     (not (unit-in-stasis? u))))
              (define shooters (filter shooter? back))
              (and (pair? front)
                   (>= (length shooters) 2) ; governor-param: avoid singleton attack batches
                   (for/or ([u (in-list shooters)])
                     (define-values (x y) (uh-xy u scx scy))
                     (and (fl<= (uh-weapon-cooldown-frames u) READY-COOLDOWN-MAX-FRAMES)
                          (fl<= (dist2d x y ex ey)
                                (fl+ (can-unit-attack-entry? u near-enemy-e x y) 2.0)))) ; physics: weapon window
                   (let ([attack (tactical-command-batch sid 'viewport-box #t 'batch-attack-unit
                                                         'attack (map uh-tag shooters) (fp-entry-tag near-enemy-e) #f #f #f)]
                         [hold-tags (for/list ([u (in-list front)]
                                               #:unless (eqv? (hash-ref u 'order-ability-id 0) 18)) ; physics: HOLD_POSITION
                                      (uh-tag u))]
                         [before rem])
                     (try-emit! attack)
                     (and (or (< rem before) (batch-redundant-in-ledger? oledger fp attack frame))
                          (begin
                            (when (pair? hold-tags)
                              (try-emit! (tactical-command-batch sid 'viewport-box #t 'batch-hold
                                                                 'hold-position hold-tags 0 #f #f #f)))
                            #t)))))))

     ;; W73-L2: Pre-Contact AoE Splash Pre-Split (9..15t, >= 1.8..2.4t spacing) + Fast Melee 2-Wing Move-Past Wrap Surrounds
     (define (try-emit-pro-presplit-or-surround! pool-in pos-ctx-in enemy-hashes-in vanguard-d #:force-move? [force-move? #f])
       (define nav-muster-or-sync?
         (and (hash? nav-meta)
              (or (eq? (hash-ref nav-meta 'siege-approach-regroup-hold? #f) #t)
                  (eq? (hash-ref nav-meta 'offbase-drip-feed-muster-hold? #f) #t)
                  (eq? (hash-ref nav-meta 'outer-base-wave-muster-hold? #f) #t)
                  (eq? (hash-ref nav-meta 'onbase-tank-sync-muster-hold? #f) #t)
                  (eq? (hash-ref nav-meta 'onbase-tank-sync-concave? #f) #t))))
       (define eff-live-n
         (max total-combat-cnt (if (frame-perception? fp) (length (frame-perception-ally-combat-units fp)) 0)))
       (define presplit-cd-ready?
         (>= (- frame (hash-ref SQUAD-PRE-SPLIT-TABLE sid -9999)) 8)) ; pro-data: 8f pre-split cadence
       (define presplit-pool
         (if (and (>= rem 2)
                  presplit-cd-ready?
                  (not nav-muster-or-sync?)
                  (fl>= vanguard-d 8.8) ; physics: 8.8..15.8t pre-contact AoE split band before weapon clash
                  (fl<= vanguard-d 15.8)
                  (for/or ([ee (in-list enemy-entries)])
                    (memq (fp-entry-sym ee)
                          '(siege-tank-sieged colossus high-templar archon disruptor disruptor-phased
                            baneling baneling-burrowed lurker-mp-burrowed lurker-burrowed planetary-fortress))))
             (filter (lambda (u)
                       (and (not (uh-flying? u))
                            (not (immobile-rooted-siege-unit? u))
                            (not (mobile-move-excluded-unit? u))))
                     pool-in)
             '()))
       (define lat-span
         (if (< (length presplit-pool) 4)
             99.0
             (let-values ([(min-lat max-lat)
                           (for/fold ([ml 999.0] [xl -999.0]) ([u (in-list presplit-pool)])
                             (define-values (ux uy) (uh-xy u scx scy))
                             (define ulat (fl+ (fl* (fl- ux scx) pux) (fl* (fl- uy scy) puy)))
                             (values (flmin ml ulat) (flmax xl ulat)))])
               (flmax 0.0 (fl- max-lat min-lat)))))
       (define mean-nn-dist
         (if (or (< (length presplit-pool) 4)
                 (fl>= lat-span 6.4)) ; physics: >=6.4t lateral wing span confirms wings already fanned out so commit advances
             99.0
             (let ([n-ps (exact->inexact (length presplit-pool))])
               (define sum-nn
                 (for/fold ([snn 0.0]) ([u (in-list presplit-pool)])
                   (define-values (ux uy) (uh-xy u scx scy))
                   (define nn
                     (for/fold ([md 99.0]) ([v (in-list presplit-pool)] #:when (not (= (uh-tag v) (uh-tag u))))
                       (define-values (vx vy) (uh-xy v scx scy))
                       (flmin md (dist2d ux uy vx vy))))
                   (fl+ snn (if (fl< nn 90.0) nn 0.0))))
               (fl/ sum-nn n-ps))))
       (cond
         ;; Both staging and committed squads can start a wrap here.
         [(and (not force-move?) (not nav-muster-or-sync?) (try-clear-ward! pool-in)) #t]
         ;; 1) Pre-Contact AoE Pre-Split (9..15t before Tank/Colossus/Storm/Disruptor/Baneling splash!)
         [(and (or (>= (length presplit-pool) 8)
                   (and (< eff-live-n 8) (>= (length presplit-pool) 4))) ; pro-data: >=4 per wing when live-combat>=8
               (fl< mean-nn-dist 2.15) ; physics: pre-split until mean nearest-neighbor spacing reaches >=2.15t
               (fl< lat-span 6.4) ; physics: >=6.4t lateral wing span confirms wings already fanned out so commit advances
               presplit-cd-ready?)
          (define sorted-ps
            (sort presplit-pool
                  (lambda (a b)
                    (define-values (ax0 ay0) (uh-xy a scx scy))
                    (define-values (bx0 by0) (uh-xy b scx scy))
                    (fl< (fl+ (fl* (fl- ax0 scx) pux) (fl* (fl- ay0 scy) puy))
                         (fl+ (fl* (fl- bx0 scx) pux) (fl* (fl- by0 scy) puy))))))
          (define n-ps (length sorted-ps))
          (define use-3-wings? (and (>= n-ps 12) (>= rem 3)))
          (define wing-groups
            (if use-3-wings?
                (let* ([k1 (quotient n-ps 3)]
                       [k2 (quotient (* 2 n-ps) 3)])
                  (list (cons -1.0 (take sorted-ps k1))
                        (cons 0.0  (take (drop sorted-ps k1) (- k2 k1)))
                        (cons 1.0  (drop sorted-ps k2))))
                (let ([kh (quotient n-ps 2)])
                  (list (cons -1.0 (take sorted-ps kh))
                        (cons 1.0  (drop sorted-ps kh))))))
          (hash-set! SQUAD-PRE-SPLIT-TABLE sid frame)
          (define use-move-ps? (or force-move? (fl> vanguard-d 11.8)))
          (define ps-kind (if use-move-ps? 'batch-move 'batch-attack-pos))
          (define ps-ab   (if use-move-ps? 'move 'attack))
          (for ([wg (in-list wing-groups)] #:when (> rem 0))
            (define w-sign (car wg))
            (define w-us (cdr wg))
            (when (pair? w-us)
              (define-values (sx-acc sy-acc s-cnt)
                (for/fold ([sx0 0.0] [sy0 0.0] [cnt 0]) ([u (in-list w-us)])
                  (define-values (px1 py1)
                    (compute-pre-contact-splash-arc-pt pos-ctx-in u ex ey (unit-max-range u)))
                  (cond
                    [(and px1 py1) (values (fl+ sx0 px1) (fl+ sy0 py1) (+ cnt 1))]
                    [else
                     (define-values (px2 py2)
                       (compute-lateral-concave-spread-pt pos-ctx-in u ex ey (unit-max-range u) #:in-combat-step? #f))
                     (if (and px2 py2)
                         (values (fl+ sx0 px2) (fl+ sy0 py2) (+ cnt 1))
                         (values sx0 sy0 cnt))])))
              (define fallback-span (fl* w-sign (flmax 4.2 (fl* 0.45 (exact->inexact n-ps)))))
              (define base-wx
                (if (> s-cnt 0)
                    (fl/ sx-acc (exact->inexact s-cnt))
                    (fl+ scx (fl* 2.2 fux) (fl* fallback-span pux))))
              (define base-wy
                (if (> s-cnt 0)
                    (fl/ sy-acc (exact->inexact s-cnt))
                    (fl+ scy (fl* 2.2 fuy) (fl* fallback-span puy))))
              ;; Guarantee >= 4.2t lateral wing offset (>= 8.4t wing-to-wing) so wings diverge to >=1.8..2.4t spacing!
              (define lat-proj (fl+ (fl* (fl- base-wx scx) pux) (fl* (fl- base-wy scy) puy)))
              (define boost-lat
                (cond
                  [(and (fl< w-sign -0.5) (fl> lat-proj -4.2)) (fl- -4.25 lat-proj)]
                  [(and (fl> w-sign 0.5) (fl< lat-proj 4.2)) (fl- 4.25 lat-proj)]
                  [else 0.0]))
              (define wx (clamp-playable (fl+ base-wx (fl* boost-lat pux))))
              (define wy (clamp-playable (fl+ base-wy (fl* boost-lat puy))))
              (try-emit-point! ps-kind ps-ab (map uh-tag w-us) wx wy)))
          (define ps-set (for/hasheqv ([u (in-list presplit-pool)]) (values (uh-tag u) #t)))
          (define rem-other (filter (lambda (u) (not (hash-has-key? ps-set (uh-tag u)))) pool-in))
          (when (and (> rem 0) (pair? rem-other)
                     (or (< eff-live-n 8) (>= (length rem-other) 4)))
            (emit-stutter-engage! rem-other pos-ctx-in))
          #t]
         ;; 2) Fast Melee 2-Wing Move-Past Wrap Surrounds (Zergling / Baneling / Zealot vs >=2 ground combat cluster)
         [else
          (define wrap-cd-ready?
            (>= (- frame (hash-ref SQUAD-MELEE-WRAP-TABLE sid -9999)) 6)) ; pro-data: 6f wrap micro cadence
          (define fast-melee
            (if (and (>= rem 2)
                     (not force-move?)
                     wrap-cd-ready?
                     (not nav-muster-or-sync?)
                     (not reaper-breach-engage?)
                     (fl>= vanguard-d 2.3) ; physics: 2.3..14.5t flank wrap approach band; <2.3t already surrounded & biting
                     (fl<= vanguard-d 14.5)
                     (>= (for/sum ([ee (in-list enemy-entries)])
                           (if (and (not (fp-entry-air? ee))
                                    (not (fp-entry-bldg? ee))
                                    (not (memq (fp-entry-sym ee) '(scv probe drone drone-burrowed))))
                               1 0))
                         2)) ; pro-data: wrap surround vs >=2 enemy ground cluster; single raider gets instant focus-bite!
                (filter (lambda (u) (memq (uh-sym u) '(zergling baneling zealot))) pool-in)
                '()))
          (define pure-or-large-melee-pack?
            (or (>= (length fast-melee) 8)
                (= (length fast-melee) (length pool-in)))) ; pro-data: mixed <8-melee + Sentry/ranged keeps frontline buffer intact
          (cond
            [(and pure-or-large-melee-pack?
                  (or (>= (length fast-melee) 8)
                      (and (< eff-live-n 8) (>= (length fast-melee) 4))) ; pro-data: >=4 per wing when live-combat>=8
                  wrap-cd-ready?)
             (define sorted-fm
               (sort fast-melee
                     (lambda (a b)
                       (define-values (ax0 ay0) (uh-xy a scx scy))
                       (define-values (bx0 by0) (uh-xy b scx scy))
                       (fl< (fl+ (fl* (fl- ax0 scx) pux) (fl* (fl- ay0 scy) puy))
                            (fl+ (fl* (fl- bx0 scx) pux) (fl* (fl- by0 scy) puy))))))
             (define kh (quotient (length sorted-fm) 2))
             (define fm-wings
               (list (cons -1.0 (take sorted-fm kh))
                     (cons 1.0  (drop sorted-fm kh))))
             (hash-set! SQUAD-MELEE-WRAP-TABLE sid frame)
             (for ([wg (in-list fm-wings)] #:when (> rem 0))
               (define w-sign (car wg))
               (define w-us (cdr wg))
               (when (pair? w-us)
                 (define-values (sx-acc sy-acc s-cnt w-min-ed w-cx-acc w-cy-acc)
                   (for/fold ([sx0 0.0] [sy0 0.0] [cnt 0] [med 999.0] [cx0 0.0] [cy0 0.0])
                             ([u (in-list w-us)])
                     (define-values (ux uy) (uh-xy u scx scy))
                     (define u-ed
                       (for/fold ([md 999.0]) ([ee (in-list enemy-entries)] #:when (not (fp-entry-air? ee)))
                         (flmin md (dist2d ux uy (fp-entry-x ee) (fp-entry-y ee)))))
                     (define-values (fx1 fy1 _fm1)
                       (compute-ling-bane-two-corridor-flank-pt pos-ctx-in u enemy-hashes-in))
                     (cond
                       [(and fx1 fy1)
                        (values (fl+ sx0 fx1) (fl+ sy0 fy1) (+ cnt 1) (flmin med u-ed) (fl+ cx0 ux) (fl+ cy0 uy))]
                       [else
                        (define-values (zx1 zy1 _zm1)
                          (compute-zerg-surround-wing-pt pos-ctx-in u enemy-hashes-in))
                        (if (and zx1 zy1)
                            (values (fl+ sx0 zx1) (fl+ sy0 zy1) (+ cnt 1) (flmin med u-ed) (fl+ cx0 ux) (fl+ cy0 uy))
                            (values sx0 sy0 cnt (flmin med u-ed) (fl+ cx0 ux) (fl+ cy0 uy)))])))
                 (define wn (exact->inexact (length w-us)))
                 (define wcx (fl/ w-cx-acc wn))
                 (define wcy (fl/ w-cy-acc wn))
                 (define wrapped-past?
                   (fl> (fl+ (fl* (fl- wcx ex) fux) (fl* (fl- wcy ey) fuy)) 0.8)) ; physics: >+0.8t wrapped past enemy center
                 ;; Move-past flank target (+2.2t past enemy center & +/-3.4t wide) while >2.6t out; snap to inward attack <=2.6t!
                 (define move-past?
                   (and (fl> w-min-ed 2.6) (not wrapped-past?)))
                 (define wx
                   (if move-past?
                       (if (> s-cnt 0)
                           (clamp-playable (fl/ sx-acc (exact->inexact s-cnt)))
                           (clamp-playable (fl+ ex (fl* 2.2 fux) (fl* (fl* w-sign 3.4) pux))))
                       (clamp-playable ex)))
                 (define wy
                   (if move-past?
                       (if (> s-cnt 0)
                           (clamp-playable (fl/ sy-acc (exact->inexact s-cnt)))
                           (clamp-playable (fl+ ey (fl* 2.2 fuy) (fl* (fl* w-sign 3.4) puy))))
                       (clamp-playable ey)))
                 (try-emit-point! (if move-past? 'batch-move 'batch-attack-pos)
                                  (if move-past? 'move 'attack)
                                  (map uh-tag w-us) wx wy)))
             (define fm-set (for/hasheqv ([u (in-list fast-melee)]) (values (uh-tag u) #t)))
             (define rem-ranged (filter (lambda (u) (not (hash-has-key? fm-set (uh-tag u)))) pool-in))
             (when (and (> rem 0) (pair? rem-ranged)
                        (or (< eff-live-n 8) (>= (length rem-ranged) 4)))
               (emit-stutter-engage! rem-ranged pos-ctx-in))
             #t]
            [else #f])]))

     ;; Peacetime & pre-breach narrow-choke door guard: walk onto gap (<=0.90t) then lock HOLD_POSITION (18)
     (define enemy-breached-behind-door?
       (and choke-door-xy
            (for/or ([ee (in-list enemy-entries)] #:when (not (fp-entry-air? ee)))
              (fl<= (dist2d (fp-entry-x ee) (fp-entry-y ee) home-x home-y)
                    (fl- (dist2d (car choke-door-xy) (cdr choke-door-xy) home-x home-y) 2.5))))) ; physics: >2.5t past wall door toward main
     (define after-door
       (if (not (and (eq? sid 'home-defense) choke-door-tag choke-door-xy (not enemy-breached-behind-door?)))
           raw-rem-units
           (let-values ([(door-us rest-us)
                         (partition (lambda (u) (= (uh-tag u) choke-door-tag)) raw-rem-units)])
             (when (and (> rem 0) (pair? door-us))
               (define du (car door-us))
               (define dx0 (car choke-door-xy))
               (define dy0 (cdr choke-door-xy))
               (define-values (ux0 uy0) (uh-xy du dx0 dy0))
               (if (fl<= (dist2d ux0 uy0 dx0 dy0) 0.90) ; physics: <=0.90t standing inside narrow wall gap
                   (unless (or (finishing-door-move? du choke-door-xy)
                               (memv 18 (unit-order-ability-ids-micro du))) ; physics: SC2 18 HOLD_POSITION
                     (try-emit!
                      (tactical-command-batch 'home-defense 'single-caster #t
                                              'batch-hold 'hold-position
                                              (list choke-door-tag) 0 #f #f #f)))
                   (try-emit-point! 'batch-move 'move (list choke-door-tag) dx0 dy0)))
             rest-us)))
     ;; Hold fires without following a fleeing target. Keep a single move
     ;; for the whole group if there is no budget for a separate volley.
     (define (cannon-escort-shot? u)
       (and (> rem 1)
            (cannon-defender? (uh-sym u)) (not (eq? (uh-sym u) 'zealot))
            (fl<= (uh-weapon-cooldown-frames u) READY-COOLDOWN-MAX-FRAMES)
            (let-values ([(x y) (uh-xy u scx scy)])
              (define p (lookup-sim-unit-profile (uh-mode-sym u)))
              (define reach (+ (current-ground-range p) (sim-unit-profile-radius p)
                               (unit-collision-radius 'zergling)))
              (fp-grid-ormap-within
               (frame-perception-enemy-ground-grid fp) x y reach
               (lambda (e _)
                 (and (eq? (fp-entry-sym e) 'zergling)
                      (not (fp-entry-hallucination? e))
                      (eqv? (hash-ref (fp-entry-unit e) 'display-type 1) 1)
                      (can-unit-attack-entry? u e x y)))))))
     (define raw-rem-after-door
       (if (and screen-on (null? (tower-screen-contacts screen-on)) (pair? after-door))
           (let-values ([(ready moving) (partition cannon-escort-shot? after-door)])
             (when (and (> rem 0) (pair? moving))
               (try-emit-point! 'batch-move 'move (map uh-tag moving)
                                (tower-screen-x screen-on) (tower-screen-y screen-on)))
             (when (and (> rem 0) (pair? ready))
               (try-emit! (tactical-command-batch sid 'viewport-box #t 'batch-hold
                                                  'hold-position (map uh-tag ready) 0 #f #f #f)))
             '())
           after-door))
     (define queen-spore-on
       (and (or (eq? sid 'home-defense)
                (eq? st 'defend)
                (and (pair? own-bldg-pts-on)
                     (fl<= (min-dist-to-structure-pts scx scy own-bldg-pts-on) 30.0))) ; physics: <=30.0t home defending Queens
            (for/or ([u (in-list raw-rem-after-door)]) (eq? (uh-sym u) 'queen))
            (fp-queen-spore-tether-info fp own-bldg-pts-on home-x home-y)))
     (define raw-rem-after-spore
       (if (not queen-spore-on)
           raw-rem-after-door
           (let-values ([(qs-us non-qs-us)
                         (partition (lambda (u) (eq? (uh-sym u) 'queen)) raw-rem-after-door)])
             (define spore-pts (car queen-spore-on))
             (define ca-xy (cdr queen-spore-on))
             (define pull-qs '())
             (define keep-qs '())
             (define-values (ptx-s pty-s pcnt)
               (for/fold ([sx 0.0] [sy 0.0] [n 0]) ([qu (in-list qs-us)])
                 (define-values (ux uy) (uh-xy qu scx scy))
                 (define nsp (argmin (lambda (p) (dist2d ux uy (car p) (cdr p))) spore-pts))
                 (define spx (car nsp))
                 (define spy (cdr nsp))
                 (define d-sp (dist2d ux uy spx spy))
                 (define det-in-zone?
                   (and (fl<= d-sp 9.5) ; physics: <=9.5t SporeCrawler detection tether radius
                        (for/or ([ee (in-list enemy-entries)])
                          (or (fl<= (dist2d ux uy (fp-entry-x ee) (fp-entry-y ee)) 8.0) ; physics: 8.0t Queen AA range
                              (fl<= (dist2d spx spy (fp-entry-x ee) (fp-entry-y ee)) 10.8))))) ; physics: <=10.8t inside 11.0t Spore sight
                 (cond
                   [det-in-zone?
                    (set! keep-qs (cons qu keep-qs))
                    (values sx sy n)]
                   [else
                    (define dx (fl- (car ca-xy) spx))
                    (define dy (fl- (cdr ca-xy) spy))
                    (define d (flmax 1.0 (flsqrt (fl+ (fl* dx dx) (fl* dy dy)))))
                    (define tx0 (clamp-playable (fl+ spx (fl* (flmin d 7.5) (fl/ dx d))))) ; physics: 7.5t (<=9.5t) Spore intercept pocket
                    (define ty0 (clamp-playable (fl+ spy (fl* (flmin d 7.5) (fl/ dy d)))))
                    (when (or (fl> d-sp 9.5) (fl> (dist2d ux uy tx0 ty0) 2.0)) ; physics: >9.5t outside Spore or >2.0t off pocket
                      (set! pull-qs (cons qu pull-qs)))
                    (values (fl+ sx tx0) (fl+ sy ty0) (+ n 1))])))
             (when (and (> rem 0) (pair? pull-qs) (> pcnt 0))
               (define pfn (exact->inexact pcnt))
               (try-emit-point! 'batch-move 'move (map uh-tag (reverse pull-qs))
                                (fl/ ptx-s pfn) (fl/ pty-s pfn)))
             (append (reverse keep-qs) non-qs-us))))
     (define raw-rem-after-reaper
       (if (not cliff-reaper-hold-pt)
           raw-rem-after-spore
           (let-values ([(screen raw-non-melee)
                         (partition (lambda (u)
                                      (or (null? enemy-entries)
                                          (and queen-volley-target (not (queen-can-fire-now? u queen-volley-target)))
                                          (memq (uh-sym u) '(zergling zealot baneling ultralisk dark-templar broodling))))
                                    raw-rem-after-spore)])
             ;; Keep ranged defenders shooting whenever the guard retained targets.
             (define-values (ranged-def-keep other-keep)
               (partition (lambda (u) (memq (uh-sym u) CLIFF-REAPER-RANGED-DEFENDER-SYMS)) raw-non-melee))
             (define local-threat-val
               (for/fold ([sv 0.0]) ([ee (in-list real-enemy-entries)])
                 (if (or (fp-entry-bldg? ee)
                         (memq (fp-entry-sym ee) '(scv probe drone drone-burrowed)))
                     sv
                     (fl+ sv (flmax 25.0 (sim-unit-profile-value (lookup-sim-unit-profile (fp-entry-sym ee))))))))
             (define other-val
               (for/fold ([rv 0.0]) ([u (in-list other-keep)])
                 (fl+ rv (sim-unit-profile-value (lookup-sim-unit-profile (uh-sym u))))))
             (define other-can-poke-alone?
               (fl>= other-val (fl* 0.55 (flmax 1.0 local-threat-val)))) ; governor-param: >=0.55x non-ranged backup engages
             (define hold-pool
               (if other-can-poke-alone? screen (append screen other-keep)))
             (when (and (> rem 0) (pair? hold-pool))
               (try-emit-point! 'batch-move 'move (map uh-tag hold-pool)
                                (car cliff-reaper-hold-pt) (cdr cliff-reaper-hold-pt)))
             (append ranged-def-keep (if other-can-poke-alone? other-keep '())))))
     ;; W58-P0-1C (#5187316): Keep small unarmored ground defenders (<=5 Marines/Zerglings/Zealots without
     ;; Tank/Ravager/Immortal siege support) outside completed (build_progress >= 1.0) enemy Photon Cannon 7.5t range!
     (define rem-units
       (let* ([eg-can (frame-perception-enemy-all-grid fp)]
              [ag-can (frame-perception-ally-all-grid fp)]
              [done-cannons
               (filter (lambda (ce)
                         (and (eq? (fp-entry-sym ce) 'photon-cannon)
                              (fl>= (uh-progress (fp-entry-unit ce)) 0.999))) ; physics: completed Photon Cannon (build_progress >= 1.0)
                       (fp-grid-query-radius eg-can scx scy 15.0))] ; physics: 15.0t completed Cannon scan horizon
              [has-siege-sup?
               (for/or ([ae (in-list (fp-grid-query-radius ag-can scx scy 16.0))]) ; physics: 16.0t allied siege support scan
                 (memq (fp-entry-sym ae) COMPLETED-CANNON-SIEGE-SUPPORT-SYMS))]
              [small-unarm?
               (and (pair? done-cannons)
                    (not has-siege-sup?)
                    (pair? raw-rem-after-reaper)
                    (<= (length raw-rem-after-reaper) 5) ; pro-data: <=5 small unarmored ground defenders feed 1-by-1 into Cannon
                    (for/and ([u (in-list raw-rem-after-reaper)])
                      (memq (uh-sym u) COMPLETED-CANNON-SMALL-DEFENDER-SYMS)))])
         (if (not small-unarm?)
             raw-rem-after-reaper
             (let* ([in-75t?
                     (for/or ([u (in-list raw-rem-after-reaper)])
                       (define-values (ux uy) (uh-xy u scx scy))
                       (for/or ([ce (in-list done-cannons)])
                         (fl<= (dist2d ux uy (fp-entry-x ce) (fp-entry-y ce)) 7.5)))] ; physics: <=7.5t completed Photon Cannon danger zone
                    [only-cannon-guarded-es?
                     (and (pair? enemy-entries)
                          (for/and ([ee (in-list enemy-entries)])
                            (for/or ([ce (in-list done-cannons)])
                              (fl<= (dist2d (fp-entry-x ee) (fp-entry-y ee) (fp-entry-x ce) (fp-entry-y ce)) 7.5))))]) ; physics: all enemies under 7.5t Cannon umbrella
               (if (or in-75t? only-cannon-guarded-es?)
                   (let* ([nce (argmin (lambda (ce) (dist2d scx scy (fp-entry-x ce) (fp-entry-y ce))) done-cannons)]
                          [cx0 (fp-entry-x nce)] [cy0 (fp-entry-y nce)]
                          [dx (fl- (if (fl> (dist2d scx scy cx0 cy0) 0.5) scx home-x) cx0)]
                          [dy (fl- (if (fl> (dist2d scx scy cx0 cy0) 0.5) scy home-y) cy0)]
                          [d (flmax 1.0 (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))]
                          [sx (clamp-playable (fl+ cx0 (fl* 8.5 (fl/ dx d))))] ; physics: 8.5t safe standoff outside 7.0t Cannon range
                          [sy (clamp-playable (fl+ cy0 (fl* 8.5 (fl/ dy d))))])
                     (when (> rem 0)
                       (try-emit-point! 'batch-move 'move (map uh-tag raw-rem-after-reaper) sx sy))
                     '())
                   raw-rem-after-reaper)))))

     ;; Idle Staging Destructible Rock Clearing (main-army stage/defend, 0 enemies in 20t, >=4 ground combat units)
     (when (and (> rem 0)
                (eq? sid 'main-army)
                (memq st '(stage defend))
                (fairplay-tactical-budget-camera-fixated? budget))
       (define any-enemy-20t?
         (for/or ([ee (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp) scx scy 20.0))]) ; physics: 20.0t zero-enemy safety gate
           (define uh (fp-entry-unit ee))
           (not (or (memq (fp-entry-sym ee) '(larva egg))
                    (and (hash? uh)
                         (or (eqv? (hash-ref uh 'alliance #f) 3)
                             (eq? (hash-ref uh 'alliance #f) 'neutral)
                             (eq? (hash-ref uh 'destructible? #f) #t)))))))
       (define rock-attackers
         (filter (lambda (u)
                   (and (unit-can-hit-ground? u)
                        (reusable-obstacle-attacker? (uh-sym u))
                        (not (eq? (uh-sym u) 'siege-tank-sieged))))
                 rem-units))
       (when (and (not any-enemy-20t?)
                  (>= (length rock-attackers) 4)) ; pro-data: >=4 on-screen cohort required to clear rocks
         (define rock-vec
           (select-idle-staging-destructible-rock
            fp scx scy (squad-record-objective-x sq) (squad-record-objective-y sq)
            budget neutral-units expansion-centers))
         (when rock-vec
           (try-emit!
            (tactical-command-batch sid 'viewport-box #t
                                    'batch-attack-unit 'attack
                                    (map uh-tag rock-attackers)
                                    (vector-ref rock-vec 0)
                                    (vector-ref rock-vec 1)
                                    (vector-ref rock-vec 2)
                                    #f))
           (set! rem-units
                 (filter (lambda (u) (not (hash-has-key? local-acted (uh-tag u))))
                         rem-units)))))

     (define (fire-on-detector!)
       (when (> rem 0)
         (define shot (detector-volley fp budget rem-units raw-enemy-entries enemy-entries))
         ;; Reserve an order for the rest of the squad, including ground withdrawal.
         (when (and shot (or (> rem 1) (= (length (cdr shot)) (length rem-units))))
           (try-emit! (tactical-command-batch sid 'viewport-box #t 'batch-attack-unit 'attack
                                              (cdr shot) (car shot) #f #f #f))
           (set! rem-units (filter (lambda (u) (not (hash-has-key? local-acted (uh-tag u))))
                                   rem-units)))))

     ;; Priority 2 & 3: State-Driven Group Micro
     (when (and (> rem 0) (pair? rem-units))
       (cond
         [(and (eq? sid 'home-defense) (eq? st 'stage)
               (hash? nav-meta) (hash-ref nav-meta 'battery-rally? #f))
          ;; Hold lets units already in formation shoot without following a retreating target.
          (define ax (squad-record-anchor-x sq))
          (define ay (squad-record-anchor-y sq))
          (define-values (settled moving)
            (partition (lambda (u)
                         (define-values (x y) (uh-xy u scx scy))
                         (fl<= (dist2d x y ax ay) 2.5)) ; physics: formation around one minimap click
                       rem-units))
          (when (pair? moving)
            (try-emit-point! 'batch-move 'move (map uh-tag moving) ax ay))
          (when (and (> rem 0) (pair? settled))
            (try-emit! (tactical-command-batch sid 'viewport-box #t 'batch-hold
                                               'hold-position (map uh-tag settled) 0 #f #f #f)))]
         [(eq? sid 'recon-scout)
          (define recon-flee
            (for/or ([u (in-list rem-units)])
              (fragile-flyer-aa-retreat-target ability-st fp u nat-x nat-y frame)))
          (define rtx (clamp-playable (if recon-flee (car recon-flee) (squad-record-anchor-x sq))))
          (define rty (clamp-playable (if recon-flee (cdr recon-flee) (squad-record-anchor-y sq))))
          (if (and (not (point-in-safe-viewport? rtx rty))
                   (>= (- frame (squad-record-last-offscreen-frame sq)) (if recon-flee 12 24))) ; pro-data: 12f AA flee / 24f recon sweep
              (let* ([qx (quantize-minimap rtx)]
                     [qy (quantize-minimap rty)]
                     [already-3.5t?
                      (for/and ([u (in-list rem-units)])
                        (unit-already-moving-within-3.5t? u qx qy))]
                     [b (tactical-command-batch 'recon-scout 'control-group #f
                                                'batch-move 'move (map uh-tag rem-units) 0 qx qy #f)])
                (unless (or already-3.5t?
                            (batch-redundant-in-ledger? oledger fp b frame))
                  (reserve-click! sq frame b)
                  (try-emit! b)))
              (unless (for/and ([u (in-list rem-units)])
                        (unit-already-moving-within-3.5t? u rtx rty))
                (try-emit-point! 'batch-move 'move (map uh-tag rem-units) rtx rty)))]
         [else
          (set! rem-units
                (step-pulled-worker-melee-defense!
                 sq sid fp budget frame rem-units enemy-entries ex ey home-x home-y ally-upgrades
                 neutral-units try-emit! try-emit-point! (lambda () rem)
                 #:nat-x nat-x #:nat-y nat-y #:known-enemy-pts known-enemy-pts))
          (when (and (memq st '(commit stage)) (not early-wipe-disengage-arg?))
            (fire-on-detector!))
          (when (and (eq? sid 'home-defense) (eq? st 'retreat)
                     (null? hazards) (> rem 0))
            (define intercept (unopposed-intercept fp rem-units enemy-entries scx scy))
            (when intercept
              (define foe (car intercept))
              (define wing (list->seteqv (cdr intercept)))
              ;; A duplicate attack still belongs to the wing. Do not replace
              ;; it with the ground retreat on the next observation.
              (set! rem-units
                    (filter (lambda (u) (not (or (set-member? wing (uh-tag u))
                                                (covering-intercept? u foe)))) rem-units))
              (when (and (or (> rem 1) (andmap uh-flying? rem-units))
                         (point-in-budget-viewport? budget (fp-entry-x foe) (fp-entry-y foe)))
                (try-emit! (tactical-command-batch sid 'viewport-box #t 'batch-attack-unit 'attack
                                                   (cdr intercept) (fp-entry-tag foe) #f #f #f)))))
          (when (and (> rem 0) (pair? rem-units))
       ;; A separate fight can put the parent squad in retreat. A ground
       ;; escort facing a lone raider may close one beat of distance.
       (define (hold-field? units [raider #f])
         (define plans (field-plans nav-meta sid))
         (define local (and plans (force plans)))
         (define plan (and local (hash-ref local (uh-tag (car units)) #f)))
         (and plan
              (for/and ([u (in-list units)]) (eq? plan (hash-ref local (uh-tag u) #f)))
              (for/or ([p (in-hash-values local)]) (not (eq? p plan)))
              (for/or ([u (in-list units)])
                (if raider
                    (and (not (uh-flying? u))
                         (fl<= (uh-weapon-cooldown-frames u) READY-COOLDOWN-MAX-FRAMES)
                         (let-values ([(x y) (uh-xy u scx scy)])
                           (define p (lookup-sim-unit-profile (uh-mode-sym u)))
                           (define step (fl* (sim-unit-profile-speed p)
                                             (/ ONSCREEN-MICRO-BEAT-FRAMES SC2-FASTER-FPS)))
                           (and (can-unit-attack-entry? u raider x y)
                                (weapon-in-reach?
                                 p (fp-entry-sym raider) #t
                                 (+ (sqr (- (fp-entry-x raider) x)) (sqr (- (fp-entry-y raider) y)))
                                 0.0 (fl+ (effective-weapon-range p #t ally-upgrades) step)))))
                    (standoff-shot? fp u #f ally-upgrades #:field-exchange? #t
                                    #:local-kill? (hash-ref nav-meta 'local-kill? #f))))
              (force plan)))
       (define (escort-target)
         (and (eq? sid 'reinforce-staging) (null? hazards)
              (pair? enemy-entries) (null? (cdr enemy-entries))
              (let ([e (car enemy-entries)])
                (and (fp-entry-air? e) (live-weapon-contact? e)
                     (unit-can-hit-ground? (fp-entry-unit e))
                     (positive? (fp-entry-tag e))
                     (point-in-budget-viewport? budget (fp-entry-x e) (fp-entry-y e))
                     (hold-field? rem-units e) e))))
       (define (fire-on-raider! e)
         (try-emit! (tactical-command-batch sid 'viewport-box #t 'batch-attack-unit 'attack
                                            (map uh-tag rem-units) (fp-entry-tag e) #f #f #f)))
       (define eff-st (if (or reaper-breach-engage? cliff-reaper-hold-pt) 'commit st))
       (case eff-st
         [(regroup)
          (define base-tx (clamp-playable (squad-record-anchor-x sq)))
          (define base-ty (clamp-playable (squad-record-anchor-y sq)))
          (define convoy-pace-r
            (compute-convoy-anchor-paced-target fp sid eff-st (squad-view-unit-tags sv)
                                                (squad-record-objective-x sq)
                                                (squad-record-objective-y sq)
                                                home-x home-y
                                                #:nav-meta nav-meta))
          (define tx (if convoy-pace-r (vector-ref convoy-pace-r 0) base-tx))
          (define ty (if convoy-pace-r (vector-ref convoy-pace-r 1) base-ty))
          (define raider
            (and (not convoy-pace-r) (not early-wipe-disengage-arg?)
                 (not (cohort-withdrawing? nav-meta sid)) (escort-target)))
          (if raider
              (fire-on-raider! raider)
              (try-emit-point! 'batch-move 'move (map uh-tag rem-units) tx ty
                               #:regroup? (not convoy-pace-r)))]

         [(retreat)
          ;; Fighting retreat: screen friendly Sieged Tanks if anchored nearby; else ready ranged & engaged melee fight while cooling units step back locally
          (define anchor-x (clamp-playable (squad-record-anchor-x sq)))
          (define anchor-y (clamp-playable (squad-record-anchor-y sq)))
          ;; A turn around this contact can land just outside the camera.
          ;; A minimap click there must not pull in the other contacts.
          (define local-turn
            (field-retreat-step fp sv nav-meta (map uh-tag rem-units)
                                anchor-x anchor-y clamp-playable))
          (define detour
            (or local-turn
                (ground-retreat-step fp sv nav-meta anchor-x anchor-y clamp-playable)))
          (define raw-tx (if detour (car detour) anchor-x))
          (define raw-ty (if detour (cdr detour) anchor-y))
          (define bio-melee-retreat?
            (melee-swarm-closing-on-bio? rem-units enemy-entries scx scy))
          (define anchored-siege-pts
            (for/fold ([acc '()]) ([t (in-list (squad-view-unit-tags sv))])
              (define u0 (fp-ally-unit-by-tag fp t))
              (if (and u0
                       (or (memq (uh-sym u0) '(siege-tank-sieged widow-mine-burrowed lurker-burrowed lurker-mp-burrowed))
                           (and (eq? (uh-sym u0) 'siege-tank) (hash-has-key? acted-tags t)))
                       (let-values ([(ux0 uy0) (uh-xy u0 scx scy)])
                         (fl<= (dist2d ux0 uy0 scx scy) 10.0))) ; physics: 10.0t friendly artillery/mine screen leash
                  (let-values ([(ux0 uy0) (uh-xy u0 scx scy)])
                    (cons (cons ux0 uy0) acc))
                  acc)))
          (define has-anchored-siege?
            (for/or ([t (in-list (squad-view-unit-tags sv))])
              (define u0 (fp-ally-unit-by-tag fp t))
              (and u0
                   (or (memq (uh-sym u0) '(siege-tank-sieged lurker-burrowed lurker-mp-burrowed))
                       (and (eq? (uh-sym u0) 'siege-tank) (hash-has-key? acted-tags t)))
                   (let-values ([(ux0 uy0) (uh-xy u0 scx scy)])
                     (fl<= (dist2d ux0 uy0 scx scy) 10.0))))) ; physics: 10.0t friendly artillery screen leash
          (define early-wipe-disengage-latched? early-wipe-disengage-arg?)
          (define ret-verdict-pre (squad-record-verdict sq))
          (define ret-has-home-base-pre?
            (and (frame-perception? fp) (pair? (frame-perception-ally-ths fp))))
          ;; A passing Interceptor can cross the squad between clicks. Use
          ;; the firing line for clearance instead of reversing direction
          ;; with the projectile or summon nearest to the squad center.
          ;; An escort that already received orders shouldn't put the
          ;; remaining ground troops inside an anti-air threat ring.
          (define exposed-to-air-weapons?
            (for/or ([u (in-list rem-units)])
              (or (uh-flying? u) (eq? (uh-sym u) 'colossus))))
          (define nearest-artillery
            (for/fold ([best #f] [distance +inf.0] #:result best)
                      ([ee (in-list enemy-entries)])
              (define es (fp-entry-sym ee))
              (define ep (lookup-sim-unit-profile es))
              (define d (dist2d scx scy (fp-entry-x ee) (fp-entry-y ee)))
              (if (and (fl< d distance) (not (fp-entry-hallucination? ee))
                       (or (memq es '(siege-tank-sieged lurker-burrowed lurker-mp-burrowed liberator-ag))
                           (fl>= (flmax (sim-unit-profile-gnd-range ep)
                                        (if exposed-to-air-weapons? (sim-unit-profile-air-range ep) 0.0))
                                 9.0))) ; physics: artillery weapon range in tiles
                  (values ee d)
                  (values best distance))))
          (define retreating-from-artillery? (and nearest-artillery #t))
          ;; Only a strategic withdrawal can yield to the local forecast.
          ;; Never suppress dodges, artillery clearance or an evacuation.
          (define field-withdrawal?
            (and (not early-wipe-disengage-latched?) (not retreating-from-artillery?)
                 (null? hazards)))
          (define clearance-source
            (if (and nearest-artillery near-enemy-e
                     (hash-ref MICRO-SPAWNED-SUBMUNITION-SYMS (fp-entry-sym near-enemy-e) #f))
                nearest-artillery
                near-enemy-e))
          (define cohort-retreat-on?
            (or early-wipe-disengage-latched?
                (cohort-withdrawing? nav-meta sid)
                (and ret-has-home-base-pre?
                     retreating-from-artillery?
                     ret-verdict-pre
                     (or (fl< (sim-verdict-trade-ratio ret-verdict-pre) 0.65) ; governor-param: <0.65x losing frontal charge vs artillery forces unified cohort retreat
                         (fl< (sim-verdict-surviving-value-frac ret-verdict-pre) 0.35))))) ; governor-param: <35% survival vs artillery forces unified cohort retreat
          (define (remote-withdrawal?)
            (define sids (hash-ref nav-meta 'cohort-retreat-sids '()))
            (and owner-lookup (pair? sids) (not (memq sid sids))
                 (not (fp-grid-ormap-within
                       (frame-perception-ally-all-grid fp)
                       scx scy SIM-ENGAGE-HORIZON-TILES
                       (lambda (ae _) (memq (owner-lookup (fp-entry-tag ae)) sids))))))
          (cond
            [(and field-withdrawal? (pair? enemy-entries) (hold-field? rem-units)
                  (or (not cohort-retreat-on?) (remote-withdrawal?)))
             (emit-stutter-engage! rem-units #:holding-field? #t)]
            [(and field-withdrawal? cohort-retreat-on? (escort-target) (remote-withdrawal?))
             (fire-on-raider! (car enemy-entries))]
            [(and has-anchored-siege?
                  (not early-wipe-disengage-latched?)
                  (not cohort-retreat-on?)
                  (not bio-melee-retreat?)
                  (pair? enemy-entries))
             ;; A gun can cover the line from outside its escorts' range.
             ;; Keep an existing withdrawal until a mobile shooter has a shot.
             (define contacts (list->seteq enemy-entries))
             (define firing
               (for/list ([u (in-list rem-units)]
                          #:unless
                          (and (null? hazards) (not (uh-flying? u))
                               (fl> (unit-max-range u) 1.5)
                               (memv (hash-ref u 'order-ability-id 0) '(16 3794)) ; physics: Move
                               (let-values ([(ux uy) (uh-xy u scx scy)])
                                 (define x (hash-ref u 'order-target-x #f))
                                 (define y (hash-ref u 'order-target-y #f))
                                 (and (real? x) (real? y)
                                      (< (+ (* (- x ux) (- ex ux)) (* (- y uy) (- ey uy))) 0.0)))
                               (not (standoff-shot? fp u contacts ally-upgrades))))
                 u))
             (when (pair? firing) (emit-stutter-engage! firing))]
            [else
             ;; Short 2.2t stutter-retreat step under <=12.0t mobile pursuit; full step out of >=9.0t artillery / Lurker / Liberator zones!
             (define retreat-vanguard-ed
               (for/fold ([md 999.0]) ([u (in-list rem-units)])
                 (define-values (ux uy) (uh-xy u scx scy))
                 (for/fold ([md2 md]) ([ee (in-list enemy-entries)])
                   (flmin md2 (dist2d ux uy (fp-entry-x ee) (fp-entry-y ee))))))
             (define ret-verdict (squad-record-verdict sq))
             (define ret-tr (if ret-verdict (sim-verdict-trade-ratio ret-verdict) 1.0))
             (define ret-surv (if ret-verdict (sim-verdict-surviving-value-frac ret-verdict) 1.0))
             (define ret-ally-sup
               (for/fold ([as 0.0]) ([u (in-list rem-units)])
                 (fl+ as (flmax 0.5 (to-fl (sc2-supply-cost (uh-sym u) 1) 0.0)))))
             (define ret-enemy-sup
               (for/fold ([es 0.0]) ([ee (in-list enemy-entries)] #:when (not (fp-entry-bldg? ee)))
                 (fl+ es (flmax 0.5 (fp-entry-sup ee)))))
             (define ret-has-home-base?
               (and (frame-perception? fp) (pair? (frame-perception-ally-ths fp))))
             (define-values (ally-min-spd ally-max-rng)
               (for/fold ([ms 99.0] [mr 0.0]) ([u (in-list rem-units)])
                 (define p (lookup-sim-unit-profile (uh-sym u)))
                 (values (flmin ms (sim-unit-profile-speed p)) (flmax mr (unit-max-range u)))))
             (define-values (enemy-max-spd enemy-max-rng)
               (for/fold ([ms 0.0] [mr 0.0]) ([ee (in-list enemy-entries)] #:when (not (fp-entry-bldg? ee)))
                 (define p (lookup-sim-unit-profile (fp-entry-sym ee)))
                 (values (flmax ms (sim-unit-profile-speed p))
                         (flmax mr (flmax (sim-unit-profile-gnd-range p) (sim-unit-profile-air-range p))))))
             (define kite-back-speed-range-adv?
               (and (not bio-melee-retreat?)
                    (not retreating-from-artillery?)
                    (fl> ally-max-rng 1.5)
                    (fl>= ally-max-rng enemy-max-rng) ; physics: equal or longer weapon range
                    (fl> ally-min-spd (fl+ enemy-max-spd 0.35)) ; physics: strictly faster than all pursuers enables safe kite-back
                    (fl<= retreat-vanguard-ed 6.5))) ; physics: <=6.5t close pursuit kite-back band
             ;; Choose the full withdrawal distance or a short kite step.
             ;; winning/equal bio near own active TH (<=18t) never runs passive zero-fire hard-disengage!
             (define ret-near-own-th-18t?
               (and (frame-perception? fp)
                    (for/or ([th (in-list (frame-perception-ally-ths fp))])
                      (define-values (thx thy)
                        (if (fp-entry? th)
                            (values (fp-entry-x th) (fp-entry-y th))
                            (uh-xy th -999.0 -999.0)))
                      (fl<= (dist2d scx scy thx thy) 18.0)))) ; physics: <=18.0t active own TownHall perimeter
             (define ret-outnumbered?
               (and (fl> ret-enemy-sup 0.0)
                    (fl> ret-enemy-sup (fl* 1.35 (flmax 1.0 ret-ally-sup))))) ; physics: >1.35x outnumbered forces hard-disengage
             (define ret-genuinely-losing?
               (or (fl< ret-tr 0.75) ; governor-param: <0.75x losing trade requires full withdrawal distance
                   (fl< ret-surv 0.35) ; governor-param: <35% survival requires full withdrawal distance
                   ret-outnumbered?))
             (define hard-disengage?
               (or early-wipe-disengage-latched? ; W50-P1-5A: 6s early-wipe disengage forces pure zero-fire batch-move pullback!
                   cohort-retreat-on? ; W68-P0-2: clean cohort retreat forces unified zero-fire batch-move (0 stop-and-turn suicides!)
                   (and bio-melee-retreat?
                        (or (not ret-near-own-th-18t?) ret-genuinely-losing?)) ; physics: winning/equal near own TH fights back
                   (and ret-has-home-base?
                        (not kite-back-speed-range-adv?)
                        ret-genuinely-losing?)))
             ;; Ground pursuers cannot force flying escorts off an immediate shot.
             ;; Keep a forced group withdrawal intact and never hold up the movers.
             (when (and (not cohort-retreat-on?)
                        (not retreating-from-artillery?)
                        (or (not hard-disengage?) bio-melee-retreat?))
               (fire-on-detector!))
             (define req-art-standoff
               (if ret-verdict
                   (flmax 18.5 (sim-verdict-standoff-radius ret-verdict)) ; physics: >=18.5t Tempest / >=17.5t Tank safe clearance
                   18.5)) ; physics: 18.5t default capital-air/artillery clearance
             (define-values (tx0 ty0)
               (cond
                 [(and bio-melee-retreat? (pair? anchored-siege-pts))
                  (define asn (exact->inexact (length anchored-siege-pts)))
                  (define asx (fl/ (for/fold ([s 0.0]) ([p (in-list anchored-siege-pts)]) (fl+ s (car p))) asn))
                  (define asy (fl/ (for/fold ([s 0.0]) ([p (in-list anchored-siege-pts)]) (fl+ s (cdr p))) asn))
                  (define dx (fl- raw-tx asx))
                  (define dy (fl- raw-ty asy))
                  (define d (flmax 1.0 (flsqrt (fl+ (fl* dx dx) (fl* dy dy)))))
                  (values (clamp-playable (fl+ asx (fl* 2.5 (fl/ dx d)))) ; physics: 2.5t behind Tank/Mine line
                          (clamp-playable (fl+ asy (fl* 2.5 (fl/ dy d)))))]
                 [(and (pair? enemy-entries)
                       (not hard-disengage?)
                       (not retreating-from-artillery?)
                       (fl<= retreat-vanguard-ed 12.0)) ; physics: <=12.0t close mobile pursuit uses 2.2t stutter-retreat step
                  (let* ([dx (fl- raw-tx scx)]
                         [dy (fl- raw-ty scy)]
                         [d (flmax 1.0 (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))])
                    (values (clamp-playable (fl+ scx (fl* SHARED-KITE-STEP-TILES (fl/ dx d))))
                            (clamp-playable (fl+ scy (fl* SHARED-KITE-STEP-TILES (fl/ dy d))))))]
                 [(and retreating-from-artillery?
                       (fl< (dist2d scx scy (fp-entry-x clearance-source) (fp-entry-y clearance-source))
                            req-art-standoff))
                  (define ex (fp-entry-x clearance-source))
                  (define ey (fp-entry-y clearance-source))
                  ;; A surround can put the centroid directly on the gun.
                  ;; Use the retreat anchor to break the tie.
                  (define centered? (and (fl= scx ex) (fl= scy ey)))
                  (let* ([dx (fl- (if centered? anchor-x scx) ex)]
                         [dy (fl- (if centered? anchor-y scy) ey)]
                         [d (if (and (fl= dx 0.0) (fl= dy 0.0))
                                1.0
                                (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))]
                         [rtx (clamp-playable (fl+ ex (fl* (fl+ req-art-standoff 1.5) (fl/ dx d))))] ; physics: +1.5t minimap-quantization cushion
                         [rty (clamp-playable (fl+ ey (fl* (fl+ req-art-standoff 1.5) (fl/ dy d))))]) ; physics: +1.5t minimap-quantization cushion
                    (values rtx rty))]
                 [(and (pair? enemy-entries) (not (point-in-safe-viewport? raw-tx raw-ty)))
                  (let* ([dx (fl- raw-tx scx)]
                         [dy (fl- raw-ty scy)]
                         [d (flmax 1.0 (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))])
                    (values (clamp-playable (fl+ scx (fl* VIEWPORT-EDGE-STEP-TILES (fl/ dx d))))
                            (clamp-playable (fl+ scy (fl* VIEWPORT-EDGE-STEP-TILES (fl/ dy d))))))]
                 [else
                  (values raw-tx raw-ty)]))
             (define-values (tx ty)
               (if (or cohort-retreat-on? retreating-from-artillery?)
                   (clamp-retreat-outside-siege-rings fp tx0 ty0 home-x home-y)
                   (values tx0 ty0)))
             ;; A step measured from the visible units is only their
             ;; waypoint. Quantizing it must not recall distant fighters.
             ;; Leave an emergency dodge or artillery clearance intact.
             (define projected?
               (and (or (not early-wipe-disengage-latched?)
                        (and (not retreating-from-artillery?) (null? hazards)))
                    (or (not (fl= tx0 raw-tx)) (not (fl= ty0 raw-ty)))))
             (define pure-summons-only?
               (and (pair? enemy-entries)
                    (for/and ([ee (in-list enemy-entries)])
                      (memq (fp-entry-sym ee) '(locust locust-flying broodling auto-turret)))))
             (define ret-uncovered-wm-cnt
               (if (not (frame-perception? fp))
                   0
                   (let* ([melee-rem (filter (lambda (u) (memq (uh-sym u) '(zealot zergling baneling))) rem-units)]
                          [wm-scan-entries
                           (if (null? melee-rem)
                               raw-enemy-entries
                               (let ([mn (exact->inexact (length melee-rem))])
                                 (define-values (msx msy)
                                   (for/fold ([sx 0.0] [sy 0.0]) ([mu (in-list melee-rem)])
                                     (define-values (mx my) (uh-xy mu scx scy))
                                     (values (fl+ sx mx) (fl+ sy my))))
                                 (fp-grid-query-radius (frame-perception-enemy-all-grid fp)
                                                       (fl/ msx mn) (fl/ msy mn) 22.0)))] ; physics: 22.0t local melee scan stays accurate when home spawns shift (scx,scy)
                          [det-pts
                           (for/fold ([acc '()]) ([de (in-list (frame-perception-ally-detectors fp))])
                             (define du (if (fp-entry? de) (fp-entry-unit de) de))
                             (define ds (and (hash? du) (uh-sym du)))
                             (if (memq ds MOBILE-DETECTOR-COVER-SYMS)
                                 (let-values ([(dx0 dy0) (uh-xy du -999.0 -999.0)])
                                   (cons (cons dx0 dy0) acc))
                                 acc))])
                     (for/sum ([ee (in-list wm-scan-entries)]
                               #:when (eq? (fp-entry-sym ee) 'widow-mine-burrowed))
                       (if (for/or ([dp (in-list det-pts)])
                             (fl<= (dist2d (fp-entry-x ee) (fp-entry-y ee) (car dp) (cdr dp)) 10.5)) ; physics: 10.5t mobile detector cover
                           0 1)))))
             (define retreat-shooters '())
             (define retreat-movers '())
             ;; The local grid also contains units excluded by the squad's
             ;; detection and defense filters. Preserve those filters here.
             (define retreat-targets (list->seteq enemy-entries))
             (define (retreat-target-within? ux uy reach pred)
               (fp-grid-ormap-within
                (frame-perception-enemy-all-grid fp) ux uy reach
                (lambda (ee d2) (and (set-member? retreat-targets ee) (pred ee d2)))
                #:include-bldgs? #f))
             (for ([u (in-list rem-units)])
               (define usym (uh-sym u))
               (define cd (uh-weapon-cooldown-frames u))
               (define-values (ux uy) (uh-xy u scx scy))
               (define has-shot?
                 (cond
                   [(eq? usym 'siege-tank-sieged) #t]
                   [hard-disengage? #f] ; Never use a chase or step-forward attack on a full withdrawal.
                   [(and (>= ret-uncovered-wm-cnt 2) ; pro-data: >=2 uncovered burrowed Widow Mines block melee turn-and-charge during retreat
                         (memq usym '(zealot zergling baneling)))
                    #f]
                   [else
                    (and (not pure-summons-only?)
                         (not (unit-fragile-caster-leash? u))
                         (retreat-target-within?
                          ux uy (flmax 5.5 (fl+ (unit-max-range u) 4.2)) ; physics: melee and ranged step-fire limits
                          (lambda (ee d2)
                            (define eff-r (can-unit-attack-entry? u ee ux uy))
                            (and eff-r
                                 (let* ([ed (flsqrt d2)]
                                        [ep (lookup-sim-unit-profile (fp-entry-sym ee))]
                                        [erng (flmax (sim-unit-profile-gnd-range ep) (sim-unit-profile-air-range ep))]
                                        [outranged-by-artillery? (fl> erng (fl+ eff-r 1.0))]) ; physics: do not step into artillery range
                                   (or (and (fl<= eff-r 1.5) (fl<= ed 3.0)) ; physics: engaged melee
                                       (and (fl<= cd READY-COOLDOWN-MAX-FRAMES)
                                            (if outranged-by-artillery?
                                                (fl<= ed (fl+ eff-r 0.4)) ; physics: fire only inside own weapon range
                                                (fl<= ed (if (fl> eff-r 1.5) (fl+ eff-r 4.2) 5.5))))))))))]))
               (define (ghost-safe-snipe-hold-at? u0 ux0 uy0)
                 (and (eq? (uh-sym u0) 'ghost)
                      (fl>= (to-fl (hash-ref u0 'energy 0.0) 0.0) 50.0) ; sc2-constant: 50.0e Steady Targeting Snipe cost
                      (not (for/or ([ee (in-list enemy-entries)] #:when (not (fp-entry-bldg? ee)))
                             (fl<= (dist2d ux0 uy0 (fp-entry-x ee) (fp-entry-y ee)) 6.5))) ; physics: >6.5t safe Snipe channel clearance
                      (for/or ([ee (in-list enemy-entries)] #:when (not (fp-entry-bldg? ee)))
                        (and (memq (fp-entry-sym ee)
                                   '(ultralisk brood-lord broodlord lurker lurker-mp lurker-burrowed lurker-mp-burrowed
                                     viper infestor infestor-burrowed ravager high-templar archon queen))
                             (fl<= (dist2d ux0 uy0 (fp-entry-x ee) (fp-entry-y ee)) 10.5))))) ; physics: 10.0t Steady Targeting range + 0.5t margin
               (define viper-125e-cast-hold?
                 (or (and (eq? usym 'viper)
                          (fl>= (to-fl (hash-ref u 'energy 0.0) 0.0) 125.0) ; physics: >=125e Viper ready for PBomb/Abduct+BCloud
                          (caster-ready-spell-window-hold? u ux uy enemy-entries))
                     (ghost-safe-snipe-hold-at? u ux uy)))
               (cond
                 [has-shot? (set! retreat-shooters (cons u retreat-shooters))]
                 [(or viper-125e-cast-hold?
                      (and (not cohort-retreat-on?)
                           (not early-wipe-disengage-latched?)
                           (not hard-disengage?)
                           (caster-ready-spell-window-hold? u ux uy enemy-entries)))
                  (void)] ; physics: keep safe >=125e Viper, safe >=50e Snipe Ghost, or >=75e caster in cast window
                 [else (set! retreat-movers (cons u retreat-movers))]))
             ;; FP-8b Human Cohort Rule in retreat: when >=4 units exist, ONLY split into shooters + movers when BOTH >=4 (immobile Sieged Tanks exempt)
             (define rem-n (length rem-units))
             (define all-shooters-sieged-tanks?
               (and (pair? retreat-shooters)
                    (for/and ([u (in-list retreat-shooters)])
                      (eq? (uh-sym u) 'siege-tank-sieged))))
             (define minority-retreat-shooters? (< (* 2 (length retreat-shooters)) rem-n))
             ;; On an open-field withdrawal, ranged troops must be able to
             ;; hit the same pursuer. A shot at the front rank doesn't
             ;; authorize chasing a higher priority target behind it.
             (define ranged-withdrawal?
               (and (not minority-retreat-shooters?) field-withdrawal? (not hard-disengage?)
                    (>= rem-n 4) ; governor-param: minimum retreat cohort
                    (not (ormap fp-entry-air? enemy-entries))
                    (not (ormap melee-enemy-entry? enemy-entries))
                    (for/and ([u (in-list rem-units)])
                      (define p (lookup-sim-unit-profile (uh-mode-sym u)))
                      (and (not (uh-flying? u)) (not (unit-fragile-caster-leash? u))
                           (fl> (sim-unit-profile-speed p) 0.0)
                           (fl> (current-ground-range p) 1.5))))) ; physics: ranged ground attackers
             (define fighting-retreat-beat?
               (and minority-retreat-shooters? (not hard-disengage?)
                    (fl<= retreat-vanguard-ed 6.5) ; physics: <=6.5t close pursuit fighting-retreat window
                    (>= (- frame (hash-ref SQUAD-FIGHTING-RETREAT-TABLE sq -9999)) 8) ; pro-data: 8f (357ms) fighting-retreat stutter cadence
                    ;; A minority can turn the entire retreating group.
                    ;; Require a shot from the current position, since the
                    ;; next movement beat would cancel a step forward.
                    (for/or ([u (in-list retreat-shooters)]
                             #:when (fl<= (uh-weapon-cooldown-frames u) READY-COOLDOWN-MAX-FRAMES))
                      (define-values (ux uy) (uh-xy u scx scy))
                      (define radius (sim-unit-profile-radius (lookup-sim-unit-profile (uh-mode-sym u))))
                      (retreat-target-within?
                       ux uy (fl+ (fl+ radius (unit-max-range u)) 3.0) ; physics: includes capital ship radii
                       (lambda (ee d2)
                         (define reach (can-unit-attack-entry? u ee ux uy))
                         (and reach (fl> reach 1.5) ; physics: ranged weapon
                              (not (fp-entry-hallucination? ee))
                              (eqv? (hash-ref (fp-entry-unit ee) 'display-type 1) 1)
                              (fl<= d2 (sqr (fl+ (fl+ radius reach)
                                                 (sim-unit-profile-radius (lookup-sim-unit-profile (fp-entry-sym ee))))))))))))
             (define has-hunted-cap-art-retreat?
               (and (>= (for/sum ([ee (in-list enemy-entries)])
                          (if (and (memq (fp-entry-sym ee) '(stalker viking viking-fighter corruptor))
                                   (fl<= (dist2d scx scy (fp-entry-x ee) (fp-entry-y ee)) 14.5)) ; physics: <=14.5t hunter pounce horizon
                              1 0))
                        4) ; pro-data: >=4 hunters within 14.5t keeps cooling capital artillery retreating
                    (for/or ([u (in-list retreat-movers)])
                      (and (memq (uh-sym u) '(tempest colossus brood-lord broodlord))
                           (fl> (uh-weapon-cooldown-frames u) READY-COOLDOWN-MAX-FRAMES)))))
             (define (retreat-caster-not-in-cast-window? u)
               (and (unit-fragile-caster-leash? u)
                    (let-values ([(ux0 uy0) (uh-xy u scx scy)])
                      (not (caster-ready-spell-window-hold? u ux0 uy0 enemy-entries)))))
             (define (retreat-viper-125e-hold? u)
               (let-values ([(ux0 uy0) (uh-xy u scx scy)])
                 (or (and (eq? (uh-sym u) 'viper)
                          (fl>= (to-fl (hash-ref u 'energy 0.0) 0.0) 125.0) ; physics: >=125e Viper ready in cast window
                          (caster-ready-spell-window-hold? u ux0 uy0 enemy-entries))
                     (and (eq? (uh-sym u) 'ghost)
                          (fl>= (to-fl (hash-ref u 'energy 0.0) 0.0) 50.0) ; sc2-constant: 50.0e Steady Targeting Snipe cost
                          (not (for/or ([ee (in-list enemy-entries)] #:when (not (fp-entry-bldg? ee)))
                                 (fl<= (dist2d ux0 uy0 (fp-entry-x ee) (fp-entry-y ee)) 6.5))) ; physics: >6.5t safe Snipe clearance
                          (for/or ([ee (in-list enemy-entries)] #:when (not (fp-entry-bldg? ee)))
                            (and (memq (fp-entry-sym ee)
                                       '(ultralisk brood-lord broodlord lurker lurker-mp lurker-burrowed lurker-mp-burrowed
                                         viper infestor infestor-burrowed ravager high-templar archon queen))
                                 (fl<= (dist2d ux0 uy0 (fp-entry-x ee) (fp-entry-y ee)) 10.5))))))) ; physics: <=10.5t Snipe window
             (when (and (>= rem-n 4) ; pro-data: >=4 units in each cohort required for retreat split
                        (not ranged-withdrawal?)
                        (not all-shooters-sieged-tanks?)
                        (not (and (>= (length retreat-shooters) 4)
                                  (>= (length retreat-movers) 4))))
               (cond
                 [(and (not hard-disengage?)
                       (not has-hunted-cap-art-retreat?)
                       (not minority-retreat-shooters?)) ; pro-data: majority ready shooters keep non-casters firing
                  (set! retreat-shooters (filter (lambda (u) (not (unit-fragile-caster-leash? u))) rem-units))
                  (set! retreat-movers   (filter retreat-caster-not-in-cast-window? rem-units))]
                 [(and fighting-retreat-beat? (not has-hunted-cap-art-retreat?))
                  (hash-set! SQUAD-FIGHTING-RETREAT-TABLE sq frame)
                  (set! retreat-shooters (filter (lambda (u) (not (unit-fragile-caster-leash? u))) rem-units))
                  (set! retreat-movers   (filter retreat-caster-not-in-cast-window? rem-units))]
                 [else
                  (set! retreat-shooters (filter (lambda (u) (eq? (uh-sym u) 'siege-tank-sieged)) rem-units))
                  (set! retreat-movers   (filter (lambda (u) (and (not (eq? (uh-sym u) 'siege-tank-sieged))
                                                                  (not (retreat-viper-125e-hold? u))))
                                                 rem-units))]))
             (when ranged-withdrawal?
               (set! retreat-movers rem-units)
               (set! retreat-shooters '()))
             ;; A losing estimate alone does not rule out a volley. Keep
             ;; forced withdrawals and escapes from area damage uninterrupted.
             ;; Once the retreat is underway, the rear rank can keep
             ;; moving while a group that opened enough space fires.
             (define covering?
               (and ret-outnumbered? (not ret-near-own-th-18t?)
                    (not early-wipe-disengage-latched?)
                    (pair? retreat-movers)
                    (for/and ([u (in-list retreat-movers)])
                      (memv (hash-ref u 'order-ability-id 0) '(16 3794))) ; physics: Move
                    (for/or ([ee (in-list enemy-entries)]) (melee-enemy-entry? ee))
                    (ordinary-melee-pursuit? enemy-entries)))
             (define volley-window?
               (and (or hard-disengage? ranged-withdrawal?) (not cohort-retreat-on?)
                    (not retreating-from-artillery?)
                    (or covering? (not bio-melee-retreat?)
                        (and (not ret-outnumbered?)
                             (not ret-near-own-th-18t?)
                             (ordinary-melee-pursuit? enemy-entries)))
                    (not pure-summons-only?) (zero? ret-uncovered-wm-cnt)
                    (null? hazards) (null? retreat-shooters)
                    (>= (- frame (hash-ref SQUAD-FIGHTING-RETREAT-TABLE sq -9999))
                        (* 2 ONSCREEN-MICRO-BEAT-FRAMES)) ; physics: leave a movement beat after the shot
                    (>= (length retreat-movers) 2))) ; governor-param: a pair can fire together
             (define volley
               (and volley-window? (retreat-volley retreat-movers enemy-entries point-in-safe-viewport? covering?)))
             ;; Leave a command slot for the rest of the withdrawal.
             (when (and volley (or (= (length (cdr volley)) (length retreat-movers))
                                   (and (or covering? (not bio-melee-retreat?)) (> rem 1))))
               (define remaining-before rem)
               (try-emit! (tactical-command-batch sid 'viewport-box #t 'batch-attack-unit 'attack
                                                  (cdr volley) (fp-entry-tag (car volley)) #f #f #f))
               (when (< rem remaining-before)
                 (hash-set! SQUAD-FIGHTING-RETREAT-TABLE sq frame)
                 (set! retreat-movers
                       (filter (lambda (u) (not (hash-has-key? local-acted (uh-tag u)))) retreat-movers))))
             ;; Leave the current orders alone for one beat. The same
             ;; cooldown as a volley ensures a chance to withdraw next.
             (when (and volley-window? (not volley) ranged-withdrawal?
                        (not early-wipe-disengage-latched?) (not ret-outnumbered?)
                        (not nearest-artillery)
                        (for/or ([u (in-list retreat-movers)])
                          (acquiring-pursuer? fp u enemy-entries ally-upgrades)))
               (hash-set! SQUAD-FIGHTING-RETREAT-TABLE sq frame)
               (set! retreat-movers '()))
             (define exit
               (and nearest-artillery (null? hazards) (pair? retreat-movers)
                    (not early-wipe-disengage-latched?)
                    (for/and ([u (in-list retreat-movers)])
                      (and (not (uh-flying? u)) (not (unit-fragile-caster-leash? u))
                           (fl> (unit-max-range u) 1.5))) ; physics: ranged ground escort
                    (artillery-exit fp enemy-entries nearest-artillery scx scy tx ty
                                    point-in-safe-viewport?)))
             (cond
               [(or (pair? exit)
                    ;; The front rank can die between volleys. Keep the
                    ;; next rank in place as the pursuers close the gap.
                    (and (eq? exit 'trapped)
                         (not (zero-armed-enemies-in-weapon-window?
                               retreat-movers enemy-entries scx scy))))
                (define tags (map uh-tag retreat-movers))
                (cond
                  [(pair? exit)
                   (try-emit-point! 'batch-move (if cohort-retreat-on? 'urgent-retreat 'move)
                                    tags (car exit) (cdr exit) #:local-route? #t)]
                  ;; No path out. Fire without pursuing beyond the screen.
                  [(or (not (for/or ([u (in-list retreat-movers)])
                              (memv 18 (unit-order-ability-ids-micro u)))) ; physics: Hold Position
                       (for/or ([u (in-list retreat-movers)])
                         (memv (hash-ref u 'order-ability-id 0) '(16 3794)))) ; physics: Move
                   (try-emit! (tactical-command-batch sid 'viewport-box #t
                                                      'batch-hold 'hold-position tags 0 #f #f #f))])
                (when (and (> rem 0) (pair? retreat-shooters))
                  (emit-ready-attack-batches! retreat-shooters))]
               [(or early-wipe-disengage-latched? cohort-retreat-on?)
                ;; W52-P0-3 & W68-P0-2: Emit pure zero-fire unified batch-move pullback FIRST so mobile survivors escape as ONE group!
                (when (pair? retreat-movers)
                  (try-emit-point! 'batch-move (if cohort-retreat-on? 'urgent-retreat 'move)
                                   (map uh-tag retreat-movers) tx ty #:withdraw? field-withdrawal?
                                   #:local-route? local-turn #:projected? projected?))
                (when (and (> rem 0) (pair? retreat-shooters))
                  (emit-ready-attack-batches! retreat-shooters))]
               [else
                (when (pair? retreat-shooters)
                  (if (and fighting-retreat-beat? minority-retreat-shooters?)
                      (try-emit-point! 'batch-attack-pos 'attack (map uh-tag retreat-shooters) ex ey)
                      (emit-ready-attack-batches! retreat-shooters)))
                (when (and (> rem 0) (pair? retreat-movers))
                  (try-emit-point! 'batch-move 'move (map uh-tag retreat-movers) tx ty
                                   #:withdraw? field-withdrawal? #:local-route? local-turn #:projected? projected?))])])]

         [(commit)
          (define enemy-hashes-c (map fp-entry-unit enemy-entries))
          (define v-c (squad-record-verdict sq))
          (define pos-ctx-c
            (build-combat-positioning-context rem-units enemy-hashes-c
                                              #:enemy-fallback-x ex
                                              #:enemy-fallback-y ey))
          (define vanguard-ed-c
            (for/fold ([md 999.0]) ([u (in-list rem-units)])
              (define-values (ux uy) (uh-xy u scx scy))
              (for/fold ([md2 md]) ([ee (in-list enemy-entries)])
                (flmin md2 (dist2d ux uy (fp-entry-x ee) (fp-entry-y ee))))))
          (define uphill-hold-pt-c
            (and (not (and v-c (fl>= (sim-verdict-trade-ratio v-c) 1.35))) ; governor-param: >=1.35x winning push commits cleanly
                 (fl> vanguard-ed-c 7.0) ; physics: >7.0t outside point-blank melee brawl
                 (pair? enemy-hashes-c)
                 (let* ([ag (frame-perception-ally-all-grid fp)]
                        [ally-siege-tanks
                         (filter (lambda (au) (memq (uh-sym au) '(siege-tank-sieged siege-tank)))
                                 (frame-perception-ally-combat-units fp))]
                        [hg-vis? (ground-spotted? ag enemy-entries)]
                        [tr-arg (and v-c (sim-verdict-trade-ratio v-c))])
                   (define-values (hsx hsy hcnt)
                     (for/fold ([sx 0.0] [sy 0.0] [cnt 0]) ([u (in-list rem-units)])
                       (define-values (hx1 hy1)
                         (all-race-uphill-ramp-hold-pt pos-ctx-c u #:high-ground-vision? hg-vis? #:strength-ratio tr-arg))
                       (cond
                         [(and hx1 hy1) (values (fl+ sx hx1) (fl+ sy hy1) (+ cnt 1))]
                         [else
                          (define-values (hx2 hy2)
                            (if (pair? ally-siege-tanks)
                                (compute-highground-tank-hold-pt pos-ctx-c u ally-siege-tanks enemy-hashes-c
                                                                 #:weapon-range (unit-max-range u))
                                (values #f #f)))
                          (cond
                            [(and hx2 hy2)
                             (values (fl+ sx hx2) (fl+ sy hy2) (+ cnt 1))]
                            [else
                             (define-values (hx3 hy3)
                               (try-blind-uphill-hold-for-unit pos-ctx-c u enemy-hashes-c hg-vis?))
                             (if (and hx3 hy3)
                                 (values (fl+ sx hx3) (fl+ sy hy3) (+ cnt 1))
                                 (values sx sy cnt))])])))
                   (and (> hcnt 0)
                        (>= (* 2 hcnt) (length rem-units))
                        (cons (fl/ hsx (exact->inexact hcnt))
                              (fl/ hsy (exact->inexact hcnt)))))))
          (define convoy-pace-c
            (and (not uphill-hold-pt-c)
                 (compute-convoy-anchor-paced-target fp sid eff-st (squad-view-unit-tags sv)
                                                     (squad-record-objective-x sq)
                                                     (squad-record-objective-y sq)
                                                     home-x home-y
                                                     #:nav-meta nav-meta)))
          ;; W45-T3: Hold short-range ground cohorts at 14.5t standoff outside high-ground Tank/Lurker ramps
          ;; while allied Liberators / SiegeTanks / BroodLords / Tempests dismantle the cliff line!
          (define-values (ramp-hold-gnd-u ramp-engage-u ramp-hold-pt)
            (let* ([ag-rh (frame-perception-ally-all-grid fp)]
                   [has-cliff-breaker?
                    (or (for/or ([u (in-list rem-units)])
                          (memq (uh-sym u) '(liberator liberator-ag siege-tank siege-tank-sieged brood-lord broodlord tempest)))
                        (for/or ([ae (in-list (fp-grid-query-radius ag-rh scx scy 22.0))]) ; physics: 22.0t nearby cliff siege-breaker
                          (memq (fp-entry-sym ae) '(liberator liberator-ag siege-tank siege-tank-sieged brood-lord broodlord tempest))))]
                   [short-gnd-u
                    (filter (lambda (u)
                              (and (not (uh-flying? u))
                                   (fl<= (unit-max-range u) 7.0) ; physics: short-range ground cohort (Bio/Hellbat/Zealot/Stalker/Roach/Hydra)
                                   (not (memq (uh-sym u) '(siege-tank siege-tank-sieged lurker lurker-mp lurker-burrowed lurker-mp-burrowed)))))
                            rem-units)]
                   [gnd-z-vals (filter real? (map (lambda (u) (hash-ref u 'z #f)) short-gnd-u))]
                   [gnd-z (and (pair? gnd-z-vals)
                               (fl/ (for/fold ([s 0.0]) ([z (in-list gnd-z-vals)]) (fl+ s (to-fl z 8.0)))
                                    (exact->inexact (length gnd-z-vals))))]
                   [hg-siege-es
                    (if (and has-cliff-breaker? (pair? short-gnd-u) gnd-z (fl> vanguard-ed-c 7.0))
                        (filter (lambda (ee)
                                  (define es (fp-entry-sym ee))
                                  (define ez (let ([zv (hash-ref (fp-entry-unit ee) 'z #f)]) (and (real? zv) (to-fl zv 8.0))))
                                  (and (memq es '(siege-tank-sieged lurker-mp-burrowed lurker-burrowed))
                                       ez (fl>= ez (fl+ gnd-z 0.9)) ; physics: >=0.9z high-ground cliff plateau
                                       (fl<= (dist2d scx scy (fp-entry-x ee) (fp-entry-y ee)) 18.0))) ; physics: <=18.0t ramp threat
                                enemy-entries)
                        '())])
              (if (null? hg-siege-es)
                  (values '() rem-units #f)
                  (let* ([nh (exact->inexact (length hg-siege-es))]
                         [hx (fl/ (for/fold ([s 0.0]) ([ee (in-list hg-siege-es)]) (fl+ s (fp-entry-x ee))) nh)]
                         [hy (fl/ (for/fold ([s 0.0]) ([ee (in-list hg-siege-es)]) (fl+ s (fp-entry-y ee))) nh)]
                         [dx (fl- scx hx)] [dy (fl- scy hy)]
                         [dd (flmax 1.0 (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))]
                         [px (clamp-playable (fl+ hx (fl* 14.5 (fl/ dx dd))))] ; physics: 14.5t standoff outside 13.0t SiegeTank killzone
                         [py (clamp-playable (fl+ hy (fl* 14.5 (fl/ dy dd))))]
                         [long-u (filter (lambda (u) (not (memq u short-gnd-u))) rem-units)])
                    (values short-gnd-u long-u (cons px py))))))
          ;; W51-P1-5 (#5185645/#5186376): On-screen Terran Bio-Tank Umbrella Tether
          ;; Keep Bio tethered <=10.5t of friendly Siege Tank centroid (inside 13.0t Tank fire umbrella)
          ;; while unsieged Tanks leapfrog forward instead of letting Bio charge 18t ahead solo!
          (define bio-tank-tether-c
            (and (or (eq? sid 'main-army)
                     (and (eq? sid 'home-defense)
                          (for/or ([ee (in-list enemy-entries)])
                            (eq? (fp-entry-sym ee) 'siege-tank-sieged)))) ; physics: keep Bio tethered to Tank umbrella during outer-base Siege Tank defense
                 (pair? enemy-entries)
                 (for/or ([ee (in-list enemy-entries)])
                   (and (not (fp-entry-bldg? ee)) (fp-entry-combat? ee))) ; physics: tether against live enemy combat army, not empty sweep buildings
                 (not (and (hash? nav-meta) (eq? (hash-ref nav-meta 'winning-endgame-sweep-active? #f) #t)))
                 (not (and (hash? nav-meta)
                           (eq? (hash-ref nav-meta 'zero-army-endgame-cleanup? #f) #t)
                           (fl< (fp-visible-enemy-mobile-combat-supply fp) 6.0))) ; pro-data: <6.0 visible mobile enemy supply confirms zero-army cleanup
                 (not (and (>= (frame-perception-frame fp) 37632) ; pro-data: >=28:00 late-game closeout convoy bypass
                           (fl>= (fp-ally-army-supply fp) 60.0) ; pro-data: >=60.0 allied combat supply closeout floor
                           (fl< (fp-visible-enemy-mobile-combat-supply fp) 8.0))) ; pro-data: <8.0 visible enemy mobile combat supply
                 (not (and (eq? (if (hash? nav-meta) (hash-ref nav-meta 'zero-army-endgame-cleanup? #t) #t) #t)
                           (fl< (fp-visible-enemy-combat-supply fp) 6.0) ; pro-data: <6.0 enemy combat supply zero-army endgame sweep
                           (fl>= (fp-ally-army-supply fp) 40.0))) ; pro-data: >=40.0 ally supply bypasses convoy leash during cleanup
                 (not (for/or ([th (in-list (frame-perception-ally-ths fp))])
                        (define-values (thx thy)
                          (if (fp-entry? th) (values (fp-entry-x th) (fp-entry-y th)) (uh-xy th home-x home-y)))
                        (for/or ([ee (in-list enemy-entries)] #:when (and (not (fp-entry-bldg? ee)) (fp-entry-combat? ee)))
                          (fl<= (dist2d thx thy (fp-entry-x ee) (fp-entry-y ee)) 10.0)))) ; physics: <=10.0t breached TH releases tether
                 (let* ([sq-tanks
                         (for/fold ([acc '()]) ([t (in-list (squad-view-unit-tags sv))])
                           (define u0 (fp-ally-unit-by-tag fp t))
                           (if (and u0 (memq (uh-sym u0) '(siege-tank siege-tank-sieged)))
                               (cons u0 acc)
                               acc))]
                        [bio-rem (filter (lambda (u) (memq (uh-sym u) '(marine marauder hellbat))) rem-units)]
                        [other-rem (filter (lambda (u) (not (memq (uh-sym u) '(marine marauder hellbat)))) rem-units)])
                   (and (>= (length sq-tanks) 2) ; physics: >=2 friendly Siege Tanks establish 13.0t fire umbrella
                        (pair? bio-rem)
                        (or (>= (length bio-rem) 4) (< total-combat-cnt 8)) ; pro-data: >=4 FP-8b cohort guard avoids <4-Bio 1u splits
                        (let* ([lead-tk
                                (argmin (lambda (tu)
                                          (define-values (tx0 ty0) (uh-xy tu scx scy))
                                          (dist2d tx0 ty0 ex ey))
                                        sq-tanks)]
                               [lead-xy (let-values ([(lx ly) (uh-xy lead-tk scx scy)]) (cons lx ly))]
                               [primary-tks
                                (filter (lambda (tu)
                                          (define-values (tx0 ty0) (uh-xy tu scx scy))
                                          (fl<= (dist2d tx0 ty0 (car lead-xy) (cdr lead-xy)) 22.0)) ; physics: <=22.0t primary Tank cluster
                                        sq-tanks)]
                               [eff-tks (if (pair? primary-tks) primary-tks sq-tanks)]
                               [ntk (exact->inexact (length eff-tks))]
                               [tk-cx (fl/ (for/fold ([s 0.0]) ([tu (in-list eff-tks)])
                                             (define-values (tx0 _ty0) (uh-xy tu scx scy))
                                             (fl+ s tx0))
                                           ntk)]
                               [tk-cy (fl/ (for/fold ([s 0.0]) ([tu (in-list eff-tks)])
                                             (define-values (_tx0 ty0) (uh-xy tu scx scy))
                                             (fl+ s ty0))
                                           ntk)]
                               [d-tk-e (dist2d tk-cx tk-cy ex ey)]
                               [tvt-enemy-sieged-tank-18t?
                                (for/or ([ee (in-list enemy-entries)])
                                  (and (eq? (fp-entry-sym ee) 'siege-tank-sieged)
                                       (fl<= (dist2d tk-cx tk-cy (fp-entry-x ee) (fp-entry-y ee)) 18.0)))] ; physics: <=18.0t enemy Sieged Tank line (preserve W50 TvT pre-siege)
                               [enemy-mobile-gnd-16t?
                                (for/or ([ee (in-list enemy-entries)])
                                  (and (not (fp-entry-air? ee))
                                       (not (fp-entry-bldg? ee))
                                       (fp-entry-combat? ee)
                                       (not (eq? (fp-entry-sym ee) 'siege-tank-sieged))
                                       (fl<= (dist2d tk-cx tk-cy (fp-entry-x ee) (fp-entry-y ee)) 16.0)))] ; physics: <=16.0t enemy mobile ground push requires Bio screen on Tanks
                               [tk-umbrella-enemy-13t?
                                (for/or ([ee (in-list enemy-entries)] #:when (and (not (fp-entry-bldg? ee)) (fp-entry-combat? ee)))
                                  (fl<= (dist2d tk-cx tk-cy (fp-entry-x ee) (fp-entry-y ee)) 13.0))] ; physics: 13.0t Tank firing umbrella
                               [any-bio-overext-105t?
                                (for/or ([bu (in-list bio-rem)])
                                  (define-values (bx by) (uh-xy bu scx scy))
                                  (and (fl> (dist2d bx by tk-cx tk-cy) 10.5) ; physics: >10.5t Bio overextension past Tank umbrella
                                       (fl< (dist2d bx by ex ey) d-tk-e)))]
                               [enemy-outside-umbrella?
                                (and (not tk-umbrella-enemy-13t?)
                                     (fl> d-tk-e 10.5))]) ; physics: enemy sits >10.5t past Tanks outside 13.0t Tank umbrella
                          (and (or (not tvt-enemy-sieged-tank-18t?)
                                   enemy-mobile-gnd-16t?
                                   (>= frame 29568)) ; pro-data: >=22:00 (29568f) TvT closeout keeps Bio tethered to Tanks
                               (or any-bio-overext-105t? enemy-outside-umbrella?)
                               (let* ([dx (fl- ex tk-cx)]
                                      [dy (fl- ey tk-cy)]
                                      [dd (flmax 1.0 (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))]
                                      [step (flmin dd 8.0)] ; physics: 8.0t Bio screen stays strictly <=10.5t inside 13.0t Tank umbrella
                                      [btx (clamp-playable (fl+ tk-cx (fl* step (fl/ dx dd))))]
                                      [bty (clamp-playable (fl+ tk-cy (fl* step (fl/ dy dd))))])
                                 (vector bio-rem other-rem btx bty any-bio-overext-105t?))))))))
          (define tank-standoff-c
            (and (not ramp-hold-pt)
                 (not uphill-hold-pt-c)
                 (or (compute-tank-siege-line-standoff-pt fp sid eff-st scx scy rem-units enemy-entries home-x home-y
                                                          #:point-visible? point-in-safe-viewport?)
                     (compute-static-defense-fortress-standoff-pt
                      fp sid eff-st scx scy rem-units enemy-entries home-x home-y #:nav-meta nav-meta))))
          (cond
            [ramp-hold-pt
             (when (pair? ramp-hold-gnd-u)
               (try-emit-point! 'batch-move 'move (map uh-tag ramp-hold-gnd-u) (car ramp-hold-pt) (cdr ramp-hold-pt)))
             (when (and (> rem 0) (pair? ramp-engage-u))
               (emit-stutter-engage! ramp-engage-u pos-ctx-c))]
            [uphill-hold-pt-c
             (try-emit-point! 'batch-move 'move (map uh-tag rem-units)
                              (clamp-playable (car uphill-hold-pt-c))
                              (clamp-playable (cdr uphill-hold-pt-c)))]
            [tank-standoff-c
             (define ts-hold-c (vector-ref tank-standoff-c 0))
             (define ts-other-c (vector-ref tank-standoff-c 1))
             (try-emit-point! 'batch-move 'move (map uh-tag ts-hold-c)
                              (vector-ref tank-standoff-c 2)
                              (vector-ref tank-standoff-c 3))
             (when (and (> rem 0) (pair? ts-other-c)
                        (or (< total-combat-cnt 4) (>= (length ts-other-c) 2))) ; pro-data: FP-8 avoid 1u remainder
               (emit-stutter-engage! ts-other-c pos-ctx-c))]
            [bio-tank-tether-c
             (define bt-bio (vector-ref bio-tank-tether-c 0))
             (define bt-other (vector-ref bio-tank-tether-c 1))
             (define btx (vector-ref bio-tank-tether-c 2))
             (define bty (vector-ref bio-tank-tether-c 3))
             (define bt-overext? (vector-ref bio-tank-tether-c 4))
             (define bt-mobile-other (filter (lambda (u) (not (immobile-rooted-siege-unit? u))) bt-other))
             (cond
               [(and (not bt-overext?) (pair? bt-mobile-other) (< (length bt-mobile-other) 4)) ; pro-data: >=4 FP-8b cohort guard merges small mobile remainder
                (try-emit-point! 'batch-attack-pos 'attack
                                 (map uh-tag (append bt-bio bt-mobile-other))
                                 btx bty)]
               [else
                (try-emit-point! (if bt-overext? 'batch-move 'batch-attack-pos)
                                 (if bt-overext? 'move 'attack)
                                 (map uh-tag bt-bio)
                                 btx bty)
                (when (and (> rem 0) (pair? bt-mobile-other)
                           (or (>= (length bt-mobile-other) 4) (< total-combat-cnt 8))) ; pro-data: >=4 FP-8b cohort guard avoids 1-unit combat splits
                  (emit-stutter-engage! bt-mobile-other pos-ctx-c))])]
            [convoy-pace-c
             ;; W61-P1-3C: Peel >=2 in-range Tempests into batch-attack-unit ahead of convoy-pace batch-attack-pos
             (define-values (tp-cp non-tp-cp)
               (partition (lambda (u) (eq? (uh-sym u) 'tempest)) rem-units))
             (define peel-tp-cp?
               (and (>= (length tp-cp) 2) ; pro-data: >=2 Tempests focus-fire ahead of convoy pacing
                    (pair? enemy-entries)
                    (for/or ([ee (in-list enemy-entries)])
                      (and (> (fp-entry-tag ee) 0)
                           (not (entry-is-spawned-submunition? ee))
                           (entry-is-armed-or-tactical-threat? ee)
                           (point-in-budget-viewport? budget (fp-entry-x ee) (fp-entry-y ee))
                           (for/or ([tu (in-list tp-cp)])
                             (define-values (tx0 ty0) (uh-xy tu scx scy))
                             (define eff-r (can-unit-attack-entry? tu ee tx0 ty0))
                             (and eff-r (fl<= (dist2d tx0 ty0 (fp-entry-x ee) (fp-entry-y ee)) (flmax 14.5 (fl+ eff-r 1.0))))))))) ; physics: <=14.5t Tempest focus envelope
             (when peel-tp-cp?
               (emit-ready-attack-batches! tp-cp))
             (define cp-rem-units (if peel-tp-cp? non-tp-cp rem-units))
             (when (and (> rem 0) (pair? cp-rem-units)
                        (or (not peel-tp-cp?) (< total-combat-cnt 4) (>= (length cp-rem-units) 2))) ; pro-data: suppress 1u remainder
               (define overext-c? (vector-ref convoy-pace-c 4))
               (define-values (ht-cp non-ht-cp)
                 (partition (lambda (u) (suppress-caster-forward-attack? u cp-rem-units enemy-entries ally-upgrades))
                            cp-rem-units))
               (define eff-live-cp
                 (max total-combat-cnt (if (frame-perception? fp) (length (frame-perception-ally-combat-units fp)) 0)))
               (cond
                 [(or overext-c? (null? ht-cp))
                  (try-emit-point! (if overext-c? 'batch-move 'batch-attack-pos)
                                   (if overext-c? 'move 'attack)
                                   (map uh-tag cp-rem-units)
                                   (vector-ref convoy-pace-c 0)
                                   (vector-ref convoy-pace-c 1))]
                 [(and (pair? non-ht-cp) (< (length non-ht-cp) 4) (>= eff-live-cp 8)) ; pro-data: >=4 FP-8b cohort guard
                  (try-emit-point! 'batch-move 'move (map uh-tag cp-rem-units)
                                   (vector-ref convoy-pace-c 0) (vector-ref convoy-pace-c 1))]
                 [else
                  (when (pair? non-ht-cp)
                    (try-emit-point! 'batch-attack-pos 'attack (map uh-tag non-ht-cp)
                                     (vector-ref convoy-pace-c 0) (vector-ref convoy-pace-c 1)))
                  (when (and (> rem 0) (pair? ht-cp))
                    (try-emit-point! 'batch-move 'move (map uh-tag ht-cp)
                                     (clamp-playable (fl- (vector-ref convoy-pace-c 0) (fl* 3.0 fux))) ; physics: 3.0t rear pocket
                                     (clamp-playable (fl- (vector-ref convoy-pace-c 1) (fl* 3.0 fuy)))))]))]
            [else
             (unless (try-emit-pro-presplit-or-surround! rem-units pos-ctx-c enemy-hashes-c vanguard-ed-c)
               (emit-stutter-engage! rem-units pos-ctx-c))])]

         [(stage)
          ;; Pre-contact concave setup & uphill Tank/Lurker hold around standoff anchor
          (define enemy-hashes (map fp-entry-unit enemy-entries))
          (define pos-ctx
            (build-combat-positioning-context rem-units enemy-hashes
                                              #:enemy-fallback-x ex
                                              #:enemy-fallback-y ey))
          (define ax (squad-record-anchor-x sq))
          (define ay (squad-record-anchor-y sq))
          (define v (squad-record-verdict sq))
          (define vanguard-ed
            (for/fold ([md 999.0]) ([u (in-list rem-units)])
              (define-values (ux uy) (uh-xy u scx scy))
              (for/fold ([md2 md]) ([ee (in-list enemy-entries)])
                (flmin md2 (dist2d ux uy (fp-entry-x ee) (fp-entry-y ee))))))
          (define uphill-hold-pt-s
            (and (not (and v (fl>= (sim-verdict-trade-ratio v) 1.35))) ; governor-param: >=1.35x winning push commits cleanly
                 (pair? enemy-hashes)
                 (let* ([ag (frame-perception-ally-all-grid fp)]
                        [ally-siege-tanks
                         (filter (lambda (au) (memq (uh-sym au) '(siege-tank-sieged siege-tank)))
                                 (frame-perception-ally-combat-units fp))]
                        [hg-vis? (ground-spotted? ag enemy-entries)]
                        [tr-arg (and v (sim-verdict-trade-ratio v))])
                   (define-values (hsx hsy hcnt)
                     (for/fold ([sx 0.0] [sy 0.0] [cnt 0]) ([u (in-list rem-units)])
                       (define-values (hx1 hy1)
                         (all-race-uphill-ramp-hold-pt pos-ctx u #:high-ground-vision? hg-vis? #:strength-ratio tr-arg))
                       (cond
                         [(and hx1 hy1) (values (fl+ sx hx1) (fl+ sy hy1) (+ cnt 1))]
                         [else
                          (define-values (hx2 hy2)
                            (if (pair? ally-siege-tanks)
                                (compute-highground-tank-hold-pt pos-ctx u ally-siege-tanks enemy-hashes
                                                                 #:weapon-range (unit-max-range u))
                                (values #f #f)))
                          (cond
                            [(and hx2 hy2)
                             (values (fl+ sx hx2) (fl+ sy hy2) (+ cnt 1))]
                            [else
                             (define-values (hx3 hy3)
                               (try-blind-uphill-hold-for-unit pos-ctx u enemy-hashes hg-vis?))
                             (if (and hx3 hy3)
                                 (values (fl+ sx hx3) (fl+ sy hy3) (+ cnt 1))
                                 (values sx sy cnt))])])))
                   (and (> hcnt 0)
                        (>= (* 2 hcnt) (length rem-units))
                        (cons (fl/ hsx (exact->inexact hcnt))
                              (fl/ hsy (exact->inexact hcnt)))))))
          (define siege-regroup-hold-s?
            (and (hash? nav-meta)
                 (or (and (eq? sid 'main-army)
                          (or (eq? (hash-ref nav-meta 'siege-approach-regroup-hold? #f) #t)
                              (eq? (hash-ref nav-meta 'offbase-drip-feed-muster-hold? #f) #t)))
                     (and (memq sid '(main-army home-defense))
                          (or (eq? (hash-ref nav-meta 'outer-base-wave-muster-hold? #f) #t)
                              (eq? (hash-ref nav-meta 'onbase-tank-sync-muster-hold? #f) #t))))))
          (define stage-uncovered-wm-melee-hold?
            (and (frame-perception? fp)
                 (let ([melee-rem (filter (lambda (u) (memq (uh-sym u) '(zealot zergling baneling))) rem-units)])
                   (and (pair? melee-rem)
                        (let* ([mn (exact->inexact (length melee-rem))]
                               [wm-scan-entries
                                (let-values ([(msx msy)
                                              (for/fold ([sx 0.0] [sy 0.0]) ([mu (in-list melee-rem)])
                                                (define-values (mx my) (uh-xy mu scx scy))
                                                (values (fl+ sx mx) (fl+ sy my)))])
                                  (fp-grid-query-radius (frame-perception-enemy-all-grid fp)
                                                        (fl/ msx mn) (fl/ msy mn) 22.0))] ; physics: 22.0t local melee scan stays accurate when home spawns shift (scx,scy)
                               [det-pts
                                (for/fold ([acc '()]) ([de (in-list (frame-perception-ally-detectors fp))])
                                  (define du (if (fp-entry? de) (fp-entry-unit de) de))
                                  (define ds (and (hash? du) (uh-sym du)))
                                  (if (memq ds MOBILE-DETECTOR-COVER-SYMS)
                                      (let-values ([(dx0 dy0) (uh-xy du -999.0 -999.0)])
                                        (cons (cons dx0 dy0) acc))
                                      acc))])
                          (>= (for/sum ([ee (in-list wm-scan-entries)]
                                        #:when (eq? (fp-entry-sym ee) 'widow-mine-burrowed))
                                (if (for/or ([dp (in-list det-pts)])
                                      (fl<= (dist2d (fp-entry-x ee) (fp-entry-y ee) (car dp) (cdr dp)) 10.5)) ; physics: 10.5t mobile detector cover
                                    0 1))
                              2)))))) ; pro-data: >=2 uncovered burrowed Widow Mines hold staging melee outside 6.5t trigger ring
          (define stage-safe-move?
            (or siege-regroup-hold-s?
                stage-uncovered-wm-melee-hold?
                (and (null? enemy-entries)
                     (fl<= (dist2d ax ay SC2-DEFAULT-HOME-BASE-X SC2-DEFAULT-HOME-BASE-Y) 44.0)) ; physics: safe home-pocket rally uses MOVE; midmap march uses A-move
                (and v (eq? (sim-verdict-recommended-action v) 'standoff))
                (and v (fl< (sim-verdict-trade-ratio v) 1.08)))) ; governor-param: outgunned <1.08x standoff repositions via MOVE, never suicide A-move
          (define holding-outranged-standoff?
            (and v
                 (not (eq? (sim-verdict-recommended-action v) 'commit))
                 (fl>= (sim-verdict-standoff-radius v) SIM-LONG-RANGE-STANDOFF-TILES)
                 (fl< (sim-verdict-trade-ratio v) 1.08))) ; governor-param: <1.08x outgunned standoff holds outside poke range
          (define max-ally-rng-s
            (for/fold ([mr 0.0]) ([u (in-list rem-units)])
              (flmax mr (unit-max-range u))))
          (define close-weapon-contact-s?
            (and near-enemy-e
                 (not stage-uncovered-wm-melee-hold?)
                 (cond
                   [siege-regroup-hold-s?
                    (fl<= vanguard-ed 6.5)] ; physics: siege-approach regroup only fights <=6.5t point-blank contact, pulling out of 9..14t siege fire to group
                   [else
                    (or (fl<= vanguard-ed (flmax 8.5 (fl+ max-ally-rng-s 1.5))) ; physics: within ally weapon range + 1.5t (or <=8.5t)
                        (and (not (for/or ([ee (in-list enemy-entries)])
                                    (memq (fp-entry-sym ee) '(tempest carrier brood-lord battlecruiser mothership))))
                             (fl<= vanguard-ed 12.0)) ; physics: <=12.0t inside ground Siege Tank / Bio fire zone
                        (for/or ([ee (in-list enemy-entries)]
                                 #:when (and (not (fp-entry-bldg? ee))
                                             (not (fp-entry-air? ee))
                                             (not (memq (fp-entry-sym ee)
                                                        '(siege-tank-sieged lurker-burrowed lurker-mp-burrowed
                                                          widow-mine widow-mine-burrowed scv probe drone drone-burrowed)))))
                          (fl<= (dist2d scx scy (fp-entry-x ee) (fp-entry-y ee)) 12.0)))]))) ; physics: <=12.0t ground combat contact
          (define pad-ax
            (if (and v near-enemy-e)
                (let* ([edx (fl- ax (fp-entry-x near-enemy-e))]
                       [edy (fl- ay (fp-entry-y near-enemy-e))]
                       [ed (flmax 1.0 (flsqrt (fl+ (fl* edx edx) (fl* edy edy))))]
                       [req-r (fl+ (sim-verdict-standoff-radius v) 1.2)]) ; physics: +1.2t cushion against 3.0t minimap grid quantization
                  (if (fl< ed req-r)
                      (clamp-playable (fl+ (fp-entry-x near-enemy-e) (fl* req-r (fl/ edx ed))))
                      ax))
                ax))
          (define pad-ay
            (if (and v near-enemy-e)
                (let* ([edx (fl- ax (fp-entry-x near-enemy-e))]
                       [edy (fl- ay (fp-entry-y near-enemy-e))]
                       [ed (flmax 1.0 (flsqrt (fl+ (fl* edx edx) (fl* edy edy))))]
                       [req-r (fl+ (sim-verdict-standoff-radius v) 1.2)]) ; physics: +1.2t cushion against 3.0t minimap grid quantization
                  (if (fl< ed req-r)
                      (clamp-playable (fl+ (fp-entry-y near-enemy-e) (fl* req-r (fl/ edy ed))))
                      ay))
                ay))
          (define stage-kind (if stage-safe-move? 'batch-move 'batch-attack-pos))
          (define stage-ab   (if stage-safe-move? 'move 'attack))
          (define tank-standoff-s
            (and (not uphill-hold-pt-s)
                 (or (compute-tank-siege-line-standoff-pt fp sid eff-st scx scy rem-units enemy-entries home-x home-y
                                                          #:point-visible? point-in-safe-viewport?)
                     (compute-static-defense-fortress-standoff-pt
                      fp sid eff-st scx scy rem-units enemy-entries home-x home-y #:nav-meta nav-meta))))
          (define (unloaded-escort-prism? u)
            (and (eq? (uh-sym u) 'warp-prism)
                 (fl<= (+ (to-fl (hash-ref u 'cargo-space-taken 0) 0.0)
                          (if (pair? (hash-ref u 'passengers #f)) 1.0 0.0))
                       0.0)))
          (define (partition-onscreen-escort-prisms pool)
            (define non-prism-pool
              (filter (lambda (u) (not (memq (uh-sym u) '(warp-prism warp-prism-phasing)))) rem-units))
            (if (or (not (eq? sid 'main-army)) (null? non-prism-pool))
                (values '() pool 0.0 0.0)
                (let* ([pn (exact->inexact (length non-prism-pool))])
                  (define-values (psx psy)
                    (for/fold ([sx 0.0] [sy 0.0]) ([u (in-list non-prism-pool)])
                      (define-values (ux uy) (uh-xy u scx scy))
                      (values (fl+ sx ux) (fl+ sy uy))))
                  (define pcx-p (fl/ psx pn))
                  (define pcy-p (fl/ psy pn))
                  (define ptx-p (clamp-playable (fl- pcx-p (fl* 6.8 fux)))) ; physics: 6.8t rear escort pocket inside 5.0..9.0t 1528 phase band
                  (define pty-p (clamp-playable (fl- pcy-p (fl* 6.8 fuy))))
                  (if (and (fl> (dist2d pcx-p pcy-p home-x home-y) 24.0) ; physics: >24.0t forward army positions escort WarpPrism 6.8t behind
                           (point-in-safe-viewport? ptx-p pty-p))
                      (let-values ([(eps rest-p) (partition unloaded-escort-prism? pool)])
                        (values eps rest-p pcx-p pcy-p))
                      (values '() pool pcx-p pcy-p)))))
          (define (emit-escort-prisms-rear-pocket! escort-ps pcx-p pcy-p)
            (when (and (> rem 0) (pair? escort-ps))
              (define ptx-p (clamp-playable (fl- pcx-p (fl* 6.8 fux)))) ; physics: 6.8t rear escort pocket inside 5.0..9.0t 1528 phase band
              (define pty-p (clamp-playable (fl- pcy-p (fl* 6.8 fuy))))
              (define lag-p
                (filter (lambda (pu)
                          (define-values (ux uy) (uh-xy pu pcx-p pcy-p))
                          (define dp (dist2d ux uy pcx-p pcy-p))
                          (define pp (fl+ (fl* (fl- ux pcx-p) fux) (fl* (fl- uy pcy-p) fuy)))
                          (or (fl< dp 5.2) (fl> dp 8.8) (fl> pp -2.0))) ; physics: outside 5.2..8.8t rear pocket
                        escort-ps))
              (when (pair? lag-p)
                (try-emit-point! 'batch-move 'move (map uh-tag lag-p) ptx-p pty-p))))
          (cond
            [uphill-hold-pt-s
             (try-emit-point! 'batch-move 'move (map uh-tag rem-units)
                              (clamp-playable (car uphill-hold-pt-s))
                              (clamp-playable (cdr uphill-hold-pt-s)))]
            [tank-standoff-s
             (define ts-hold-s0 (vector-ref tank-standoff-s 0))
             (define ts-other-s0 (vector-ref tank-standoff-s 1))
             (define-values (ts-escort-p1 ts-hold-s pcx-ts1 pcy-ts1)
               (partition-onscreen-escort-prisms ts-hold-s0))
             (define-values (ts-escort-p2 ts-other-s pcx-ts2 pcy-ts2)
               (partition-onscreen-escort-prisms ts-other-s0))
             (when (pair? ts-hold-s)
               (try-emit-point! 'batch-move 'move (map uh-tag ts-hold-s)
                                (vector-ref tank-standoff-s 2)
                                (vector-ref tank-standoff-s 3)))
             (emit-escort-prisms-rear-pocket! (append ts-escort-p1 ts-escort-p2)
                                              (if (pair? ts-escort-p1) pcx-ts1 pcx-ts2)
                                              (if (pair? ts-escort-p1) pcy-ts1 pcy-ts2))
             (when (and (> rem 0) (pair? ts-other-s)
                        (or (< total-combat-cnt 4) (>= (length ts-other-s) 2))) ; pro-data: FP-8 avoid 1u remainder
               (emit-stutter-engage! ts-other-s pos-ctx))]
            [(or holding-outranged-standoff? (defensive-muster? sid v))
             ;; A forward scout or a single long weapon cannot commit the
             ;; rest of a staging squad. Hold lets each ready unit shoot
             ;; without chasing when a target moves out of reach.
             (define-values (escorts pool px py)
               (partition-onscreen-escort-prisms rem-units))
             ;; When waiting would lose the army, an Interceptor in
             ;; range cannot justify stopping short of the muster point.
             ;; Keep shots at reachable ships and their escorts.
             (define disengaging?
               (and (eq? sid 'main-army) (sim-verdict-avoidable-wipe? v)
                    (for/or ([e (in-list enemy-entries)])
                      (and (eq? (fp-entry-sym e) 'carrier)
                           (not (fp-entry-hallucination? e))))))
             (define contacts
               (for/seteq ([e (in-list enemy-entries)]
                           #:unless (and disengaging? (eq? (fp-entry-sym e) 'interceptor)))
                 e))
             (define (has-shot? u) (standoff-shot? fp u contacts ally-upgrades))
             (define-values (ready moving) (partition has-shot? pool))
             (define split? (or (null? moving) (> rem 1)))
             (define pullback (if split? moving pool))
             (when (pair? pullback)
               (try-emit-point! 'batch-move 'move (map uh-tag pullback) pad-ax pad-ay))
             (when (and split? (pair? ready) (> rem 0))
               (try-emit! (tactical-command-batch sid 'viewport-box #t 'batch-hold
                                                  'hold-position (map uh-tag ready) 0 #f #f #f)))
             (emit-escort-prisms-rear-pocket! escorts px py)]
            [close-weapon-contact-s?
             (define-values (escorts pool px py)
               (partition-onscreen-escort-prisms rem-units))
             (when (pair? pool)
               (unless (try-emit-pro-presplit-or-surround! pool pos-ctx enemy-hashes vanguard-ed)
                 (emit-stutter-engage! pool pos-ctx)))
             (emit-escort-prisms-rear-pocket! escorts px py)]
            [else
             ;; Any unit already within weapon range + 2.0t fights via two-cohort stutter-step (never walks with weapons off)
             (define raw-engaged-in-stage '())
             (define raw-reposition-units '())
             (for ([u (in-list rem-units)])
               (define rng (unit-max-range u))
               (define-values (ux uy) (uh-xy u scx scy))
               (if (and (not siege-regroup-hold-s?)
                        (not (and stage-uncovered-wm-melee-hold?
                                  (memq (uh-sym u) '(zealot zergling baneling))))
                        (not (suppress-caster-forward-attack? u rem-units enemy-entries ally-upgrades))
                        (for/or ([ee (in-list enemy-entries)] #:when (not (fp-entry-bldg? ee)))
                          (fl<= (dist2d ux uy (fp-entry-x ee) (fp-entry-y ee))
                                (fl+ rng 2.0)))) ; physics: weapon range + 2.0t active fire envelope
                   (set! raw-engaged-in-stage (cons u raw-engaged-in-stage))
                   (set! raw-reposition-units (cons u raw-reposition-units))))
             ;; FP-8b Cohort Rule in stage: avoid peeling 1..3 edge units away from a >=4-unit squad
             (define-values (engaged-in-stage reposition-units)
               (cond
                 [(or (< (length rem-units) 4) ; pro-data: <4-unit small skirmish keeps natural split
                      (null? raw-engaged-in-stage)
                      (null? raw-reposition-units)
                      (and (>= (length raw-engaged-in-stage) 4)
                           (>= (length raw-reposition-units) 4)))
                  (values raw-engaged-in-stage raw-reposition-units)]
                 [(>= (* 2 (length raw-engaged-in-stage)) (length rem-units))
                  (values rem-units '())]
                 [else
                  (values '() rem-units)]))
             (when (pair? engaged-in-stage)
               (emit-stutter-engage! engaged-in-stage pos-ctx))
             (when (and (> rem 0) (pair? reposition-units))
               (define-values (stage-escort-prisms base-reposition-units pcx-s pcy-s)
                 (partition-onscreen-escort-prisms reposition-units))
               (set! reposition-units base-reposition-units)
               (emit-escort-prisms-rear-pocket! stage-escort-prisms pcx-s pcy-s)
               (define-values (stage-ht-leash non-ht-repos)
                 (partition (lambda (u) (suppress-caster-forward-attack? u rem-units enemy-entries ally-upgrades))
                            reposition-units))
               (define eff-live-st
                 (max total-combat-cnt (if (frame-perception? fp) (length (frame-perception-ally-combat-units fp)) 0)))
               (when (pair? stage-ht-leash)
                 (cond
                   [(and (pair? non-ht-repos) (< (length non-ht-repos) 4) (>= eff-live-st 8)) ; pro-data: >=4 FP-8b cohort guard
                    (set! stage-kind 'batch-move)
                    (set! stage-ab 'move)]
                   [else
                    (set! reposition-units non-ht-repos)
                    (define stage-ht-move
                      (filter (lambda (u)
                                (define-values (ux uy) (uh-xy u scx scy))
                                (not (caster-ready-spell-window-hold? u ux uy enemy-entries)))
                              stage-ht-leash))
                    (when (and (> rem 0) (pair? stage-ht-move))
                      (define-values (hlx hly)
                        (compute-high-templar-rear-leash-pt (car stage-ht-move) rem-units enemy-entries scx scy fux fuy ex ey))
                      (try-emit-point! 'batch-move 'move (map uh-tag stage-ht-move) hlx hly))]))
               (when (and (> rem 0) (pair? reposition-units))
               (define convoy-pace-s
                 (compute-convoy-anchor-paced-target fp sid eff-st (squad-view-unit-tags sv)
                                                     ax ay home-x home-y
                                                     #:nav-meta nav-meta))
               ;; W43-P0-2: Strip immobile SiegeTankSieged, LurkerMPBurrowed & LiberatorAG from >13.0t point Attack-Move batches!
               (define stage-tgt-x (if convoy-pace-s (vector-ref convoy-pace-s 0) ax))
               (define stage-tgt-y (if convoy-pace-s (vector-ref convoy-pace-s 1) ay))
               (define stage-eff-kind (if (and convoy-pace-s (vector-ref convoy-pace-s 4)) 'batch-move stage-kind))
               (when (eq? stage-eff-kind 'batch-attack-pos)
                 (set! reposition-units
                       (filter (lambda (u)
                                 (not (and (immobile-rooted-siege-unit? u)
                                           (let-values ([(ux uy) (uh-xy u scx scy)])
                                             (or (fl> (dist2d ux uy stage-tgt-x stage-tgt-y) 13.0)
                                                 (fl> (dist2d ux uy ax ay) 13.0)))))) ; physics: >13.0t rooted no-op strip
                               reposition-units)))
               (when (pair? reposition-units)
               ;; W73-L2: Compute per-wing defensive pre-arc target via compute-defensive-pre-arc-pt
               (define (wing-defensive-pre-arc-xy w-us start-idx tot-n fallback-wx fallback-wy wing-sign)
                 (define-values (asx asy acnt)
                   (if (<= (length w-us) 2) ; governor-param: <=2 units calls per-unit API; >2 uses bit-identical hoisted wing batch
                       (for/fold ([sx0 0.0] [sy0 0.0] [cnt 0])
                                 ([u (in-list w-us)] [k (in-naturals start-idx)])
                         (define-values (px0 py0)
                           (compute-defensive-pre-arc-pt pos-ctx u
                                                         #:anchor-x ax
                                                         #:anchor-y ay
                                                         #:facing-x ex
                                                         #:facing-y ey
                                                         #:arc-radius 8.5 ; physics: 8.5t pre-arc crescent radius
                                                         #:slot-index k
                                                         #:slot-total tot-n))
                         (if (and px0 py0)
                             (values (fl+ sx0 px0) (fl+ sy0 py0) (+ cnt 1))
                             (values sx0 sy0 cnt)))
                       (compute-defensive-pre-arc-wing-sum pos-ctx w-us start-idx tot-n ax ay ex ey 8.5))) ; physics: 8.5t pre-arc crescent radius
                 (if (> acnt 0)
                     (let* ([mx0 (fl/ asx (exact->inexact acnt))]
                            [my0 (fl/ asy (exact->inexact acnt))]
                            [lat0 (fl+ (fl* (fl- mx0 ax) pux) (fl* (fl- my0 ay) puy))]
                            [min-span (fl* 0.92 CONCAVE-LATERAL-SPAN-TILES)] ; pro-data: 92% of CONCAVE-LATERAL-SPAN-TILES minimum wing span
                            [lat-boost
                             (cond
                               [(and (fl< wing-sign -0.5) (fl> lat0 (fl- 0.0 min-span)))
                                (fl- (fl- 0.0 min-span) lat0)]
                               [(and (fl> wing-sign 0.5) (fl< lat0 min-span))
                                (fl- min-span lat0)]
                               [else 0.0])])
                       (values (fl+ mx0 (fl* lat-boost pux))
                               (fl+ my0 (fl* lat-boost puy))))
                     (values fallback-wx fallback-wy)))
               (cond
                 [(and (not siege-regroup-hold-s?)
                       (not stage-uncovered-wm-melee-hold?)
                       (try-emit-pro-presplit-or-surround! reposition-units pos-ctx enemy-hashes vanguard-ed
                                                           #:force-move? stage-safe-move?))
                  (void)]
                 [convoy-pace-s
                  (define overext-s? (vector-ref convoy-pace-s 4))
                  (try-emit-point! (if overext-s? 'batch-move stage-kind)
                                   (if overext-s? 'move stage-ab)
                                   (map uh-tag reposition-units)
                                   (vector-ref convoy-pace-s 0)
                                   (vector-ref convoy-pace-s 1))]
                 [(and (not siege-regroup-hold-s?)
                       (not stage-uncovered-wm-melee-hold?)
                       (>= (length reposition-units) 6) ; pro-data: >=6 core units triggers pre-contact 2-wing staging concave
                       (< (length reposition-units) 12)
                       (>= rem 2)
                       (point-in-budget-viewport? budget ax ay)
                       (fl<= (flmin vanguard-ed (dist2d scx scy ex ey)) 22.0)) ; physics: enemy_dist <= 22.0t pre-contact concave setup
                  (define sorted-lat2
                    (sort reposition-units
                          (lambda (a b)
                            (define-values (ax0 ay0) (uh-xy a scx scy))
                            (define-values (bx0 by0) (uh-xy b scx scy))
                            (fl< (fl+ (fl* (fl- ax0 scx) pux) (fl* (fl- ay0 scy) puy))
                                 (fl+ (fl* (fl- bx0 scx) pux) (fl* (fl- by0 scy) puy))))))
                  (define tot2 (length sorted-lat2))
                  (define k-half (quotient tot2 2))
                  (define w2-l (take sorted-lat2 k-half))
                  (define w2-r (drop sorted-lat2 k-half))
                  (define-values (w2-lx w2-ly)
                    (wing-defensive-pre-arc-xy w2-l 0 tot2
                                               (fl- ax (fl* CONCAVE-LATERAL-SPAN-TILES pux))
                                               (fl- ay (fl* CONCAVE-LATERAL-SPAN-TILES puy))
                                               -1.0))
                  (define-values (w2-rx w2-ry)
                    (wing-defensive-pre-arc-xy w2-r k-half tot2
                                               (fl+ ax (fl* CONCAVE-LATERAL-SPAN-TILES pux))
                                               (fl+ ay (fl* CONCAVE-LATERAL-SPAN-TILES puy))
                                               1.0))
                  (define wings2
                    (list (list w2-l w2-lx w2-ly)
                          (list w2-r w2-rx w2-ry)))
                  (for ([w (in-list wings2)] #:when (> rem 0))
                    (define w-units (first w))
                    (define wx (clamp-playable (second w)))
                    (define wy (clamp-playable (third w)))
                    (when (pair? w-units)
                      (define wn (exact->inexact (length w-units)))
                      (define-values (wsx wsy)
                        (for/fold ([sx 0.0] [sy 0.0]) ([u (in-list w-units)])
                          (define-values (ux uy) (uh-xy u scx scy))
                          (values (fl+ sx ux) (fl+ sy uy))))
                      (when (fl>= (dist2d (fl/ wsx wn) (fl/ wsy wn) wx wy)
                                  CONCAVE-WING-LAG-MIN-TILES)
                        (try-emit-point! stage-kind stage-ab (map uh-tag w-units) wx wy))))]
                 [(or siege-regroup-hold-s?
                      stage-uncovered-wm-melee-hold?
                      (< (length reposition-units) 12)) ; pro-data: >=12 units required so each of 3 concave wings has >=4 units
                  (try-emit-point! stage-kind stage-ab (map uh-tag reposition-units) ax ay)]
                 [(not (point-in-budget-viewport? budget ax ay))
                  ;; Standoff anchor lies off-screen -> issue 1 cohesive march batch instead of 3 off-screen wings
                  (try-emit-point! stage-kind stage-ab (map uh-tag reposition-units) ax ay)]
                 [else
                  ;; Partition laterally into Left, Center, Right wings on defensive pre-arc
                  (define sorted-lat
                    (sort reposition-units
                          (lambda (a b)
                            (define-values (ax0 ay0) (uh-xy a scx scy))
                            (define-values (bx0 by0) (uh-xy b scx scy))
                            (fl< (fl+ (fl* (fl- ax0 scx) pux) (fl* (fl- ay0 scy) puy))
                                 (fl+ (fl* (fl- bx0 scx) pux) (fl* (fl- by0 scy) puy))))))
                  (define total (length sorted-lat))
                  (define k1 (quotient total 3))
                  (define k2 (quotient (* 2 total) 3))
                  (define w-left   (take sorted-lat k1))
                  (define w-center (take (drop sorted-lat k1) (- k2 k1)))
                  (define w-right  (drop sorted-lat k2))
                  (define-values (wlx wly)
                    (wing-defensive-pre-arc-xy w-left 0 total
                                               (fl- ax (fl* CONCAVE-LATERAL-SPAN-TILES pux))
                                               (fl- ay (fl* CONCAVE-LATERAL-SPAN-TILES puy))
                                               -1.0))
                  (define-values (wcx0 wcy0)
                    (wing-defensive-pre-arc-xy w-center k1 total ax ay 0.0))
                  (define-values (wrx wry)
                    (wing-defensive-pre-arc-xy w-right k2 total
                                               (fl+ ax (fl* CONCAVE-LATERAL-SPAN-TILES pux))
                                               (fl+ ay (fl* CONCAVE-LATERAL-SPAN-TILES puy))
                                               1.0))
                  (define wings
                    (list (list w-left wlx wly)
                          (list w-center wcx0 wcy0)
                          (list w-right wrx wry)))
                  (for ([w (in-list wings)] #:when (> rem 0))
                    (define w-units (first w))
                    (define wx (clamp-playable (second w)))
                    (define wy (clamp-playable (third w)))
                    (when (pair? w-units)
                      (define wn (exact->inexact (length w-units)))
                      (define-values (wsx wsy)
                        (for/fold ([sx 0.0] [sy 0.0]) ([u (in-list w-units)])
                          (define-values (ux uy) (uh-xy u scx scy))
                          (values (fl+ sx ux) (fl+ sy uy))))
                      (when (fl>= (dist2d (fl/ wsx wn) (fl/ wsy wn) wx wy)
                                  CONCAVE-WING-LAG-MIN-TILES)
                        (try-emit-point! stage-kind stage-ab (map uh-tag w-units) wx wy))))]))))])]
         [else (void)]))]))

     (when (pair? batches-rev)
       (set-squad-record-last-micro-frame! sq frame))
     (reverse batches-rev)]))

;; -----------------------------------------------------------------------------
;; 5. Top-Level Squad Micro Orchestration Across All Squads
;; -----------------------------------------------------------------------------

(define (step-squad-micro! reg ability-st fp views budget oledger
                           #:evacuating-workers [evacuating-workers (seteqv)]
                           #:ally-upgrades [ally-upgrades '()]
                           #:effects [effects '()]
                           #:neutral-units [neutral-units (current-tactical-neutral-units)]
                           #:expansion-centers [expansion-centers (current-tactical-expansion-centers)])
  (define order-coordinate (if (global-tactical-budget? budget) values quantize-minimap))
  (define rem-on (fairplay-tactical-budget-max-onscreen-batches budget))
  (define rem-off (fairplay-tactical-budget-max-offscreen-batches budget))
  (define focus-hint (fairplay-tactical-budget-focused-squad-id budget))
  (define b-frame (fairplay-tactical-budget-frame budget))
  (define b-cx (fairplay-tactical-budget-cam-x budget))
  (define b-cy (fairplay-tactical-budget-cam-y budget))
  (set! stranded-cam-known-xy (cons b-frame (cons b-cx b-cy)))
  (for ([(ptag ppt) (in-hash stranded-cam-pending-ht)])
    (when (and (>= (- b-frame (hash-ref stranded-cam-last-ht ptag -9999)) 180) ; governor-param: 180f stranded visit cd
               (fl<= (dist2d b-cx b-cy (car ppt) (cdr ppt)) 12.0)) ; physics: <=12.0t actual camera arrival
      (hash-set! stranded-cam-last-ht ptag b-frame)))
  (ensure-transport-tracker-synced! ability-st fp b-frame)
  (define main-sq-rec
    (and (squad-registry? reg) (hash-ref (squad-registry-squads reg) 'main-army #f)))
  (define fallback-main-push-xy
    (and main-sq-rec
         (cons (squad-record-objective-x main-sq-rec) (squad-record-objective-y main-sq-rec))))
  (define (drop-objective u hx hy)
    (and (squad-registry? reg) (squad-registry-drop-objective reg fp u hx hy)))
  (define harass-anchors-xy
    (if (not (squad-registry? reg))
        '()
        (for/fold ([acc '()]) ([hsid (in-list '(harass-prong-a harass-prong-b))])
          (define hsq (hash-ref (squad-registry-squads reg) hsid #f))
          (if (and hsq (not (eq? (squad-record-state hsq) 'retreat)))
              (append (list (cons (squad-record-anchor-x hsq) (squad-record-anchor-y hsq))
                            (cons (squad-record-objective-x hsq) (squad-record-objective-y hsq))
                            (cons (squad-record-last-offscreen-x hsq) (squad-record-last-offscreen-y hsq)))
                      acc)
              acc))))

  (define nav-meta
    (and (squad-registry? reg) (hash-ref (squad-registry-tether-map reg) 0 #f)))
  ;; A patrol belongs to home defense but has a per-unit objective.
  ;; Remove it before either camera path builds a combat selection, even
  ;; when this frame has no budget to start the patrol.
  (define patrols (if (squad-registry? reg) (squad-registry-observer-patrols reg) null))
  (define squad-views
    (if (null? patrols) views
        (for/list ([sv (in-list views)])
          (if (eq? (squad-view-id sv) 'home-defense)
              (struct-copy squad-view sv [unit-tags (remove* (map car patrols) (squad-view-unit-tags sv))])
              sv))))
  ;; The global mode pass can run under any focused squad. Carry the
  ;; registry's active breach objective even when main-army no longer exists.
  (define breach-target-xy
    (and (hash? nav-meta)
         (positive? (hash-ref nav-meta 'home-breach-cluster-count 0))
         (let ([sq (hash-ref (squad-registry-squads reg) 'home-defense #f)])
           (and sq (cons (squad-record-objective-x sq) (squad-record-objective-y sq))))))
  (when (and (squad-ability-state? ability-st) (hash? nav-meta))
    (define owm-uc (hash-ref nav-meta 'owm-enemy-unit-counts #f))
    (when (and (hash? owm-uc) (not (zero? (hash-count owm-uc))))
      (unit-mode-tracker-set-owm-enemy-counts!
       (squad-ability-state-mode-tracker ability-st) owm-uc b-frame)))
  (define eff-home-x
    (to-fl (and (hash? nav-meta) (hash-ref nav-meta 'base-x #f)) SC2-DEFAULT-HOME-BASE-X))
  (define eff-home-y
    (to-fl (and (hash? nav-meta) (hash-ref nav-meta 'base-y #f)) SC2-DEFAULT-HOME-BASE-Y))
  (define eff-nat-x
    (to-fl (and (hash? nav-meta) (hash-ref nav-meta 'nat-x #f)) SC2-DEFAULT-HOME-BASE-X))
  (define eff-nat-y
    (to-fl (and (hash? nav-meta) (hash-ref nav-meta 'nat-y #f)) SC2-DEFAULT-HOME-BASE-Y))
  (define eff-neutral-units
    (if (pair? neutral-units)
        neutral-units
        (or (and (hash? nav-meta) (hash-ref nav-meta 'neutral-units #f)) '())))
  (define eff-expansion-centers
    (if (pair? expansion-centers)
        expansion-centers
        (or (and (hash? nav-meta) (hash-ref nav-meta 'expansion-centers #f)) '())))
  (define choke-door-tag
    (and (hash? nav-meta) (hash-ref nav-meta 'choke-door-tag #f)))
  (define choke-door-xy
    (and (hash? nav-meta) (hash-ref nav-meta 'choke-door-xy #f)))
  (define nav-owm-entropy
    (to-fl (and (hash? nav-meta) (hash-ref nav-meta 'owm-tech-entropy 0.0)) 0.0))
  (define nav-owm-enemy-staleness-sec
    (to-fl (and (hash? nav-meta) (hash-ref nav-meta 'owm-enemy-staleness-sec -1.0)) -1.0))
  (define known-e-pts
    (if (hash? nav-meta)
        (let* ([p0 (let ([ex (hash-ref nav-meta 'enemy-x #f)]
                         [ey (hash-ref nav-meta 'enemy-y #f)])
                     (if (and (real? ex) (real? ey))
                         (list (cons (to-fl ex 0.0) (to-fl ey 0.0)))
                         '()))]
               [p1 (let ([nx (hash-ref nav-meta 'enemy-nat-x #f)]
                         [ny (hash-ref nav-meta 'enemy-nat-y #f)]
                         [cg (hash-ref nav-meta 'confirmed-enemy-geysers 0)])
                     (if (and (real? nx) (real? ny) (real? cg) (> cg 0))
                         (cons (cons (to-fl nx 0.0) (to-fl ny 0.0)) p0)
                         p0))]
               [p2 (let ([tx (hash-ref nav-meta 'enemy-third-x #f)]
                         [ty (hash-ref nav-meta 'enemy-third-y #f)])
                     (if (and (real? tx) (real? ty))
                         (cons (cons (to-fl tx 0.0) (to-fl ty 0.0)) p1)
                         p1))])
          p2)
        '()))
  (define det-view
    (for/or ([sv (in-list squad-views)])
      (and (eq? (squad-view-id sv) 'detectors-support) sv)))
  (define main-sv
    (for/or ([sv (in-list squad-views)])
      (and (eq? (squad-view-id sv) 'main-army) sv)))
  ;; A clipped attack at the edge of the current camera can strand
  ;; returning anti-air units in the same fight as the ground squad.
  ;; Use the minimap to break contact while the main army covers them.
  (define leave-front?
    (and breach-target-xy main-sv (pair? (squad-view-unit-tags main-sv))
         (eq? (squad-view-state main-sv) 'commit)
         (for/or ([sv (in-list squad-views)]
                  #:when (and (eq? (squad-view-id sv) 'home-defense)
                              (eq? (squad-view-state sv) 'commit)
                              (pair? (squad-view-unit-tags sv))))
           (define x (squad-view-centroid-x sv))
           (define y (squad-view-centroid-y sv))
           (define tx (car breach-target-xy))
           (define ty (cdr breach-target-xy))
           (and (fl<= (dist2d x y (squad-view-centroid-x main-sv) (squad-view-centroid-y main-sv))
                      9.0) ; physics: local engagement radius
                (fl> (dist2d x y tx ty) 24.0) ; physics: separate viewports
                (fp-active-enemy-combat-within? fp x y 9.0)
                (let ([raider
                       (fp-grid-nearest
                        (frame-perception-enemy-all-grid fp) tx ty 6.0 ; physics: mineral line around the intercept
                        #:include-bldgs? #f
                        #:pred (lambda (e)
                                 (and (fp-entry-air? e) (fp-entry-combat? e)
                                      (not (fp-entry-hallucination? e))
                                      (eqv? (hash-ref (fp-entry-unit e) 'display-type 1) 1)
                                      (sc2-unit-can-attack-ground? (fp-entry-sym e)))))])
                  (and raider
                       (for/and ([t (in-list (squad-view-unit-tags sv))])
                         (define u (fp-ally-unit-by-tag fp t))
                         (and u (can-unit-attack-entry? u raider x y)
                              (let-values ([(ux uy) (uh-xy u tx ty)])
                                (fl> (dist2d ux uy tx ty) 18.0)))))))))) ; physics: outside the engagement perimeter
  (define main-worker-raid?
    (and main-sv (eq? (squad-view-state main-sv) 'commit)
         (hash? nav-meta)
         (memq 'main-army (hash-ref nav-meta 'harass-worker-priority-sids '()))
         #t))
  (define det-tags
    (if det-view (squad-view-unit-tags det-view) '()))
  (define total-combat-cnt
    (for/sum ([sv (in-list squad-views)]
              #:when (not (memq (squad-view-id sv) '(detectors-support recon-scout))))
      (length (squad-view-unit-tags sv))))
  (define eff-live-combat-cnt
    (max total-combat-cnt
         (if (frame-perception? fp)
             (length (frame-perception-ally-combat-units fp))
             0)))

  (define (squad-qualifies-onscreen? sv)
    (define sid (squad-view-id sv))
    (define stags (squad-view-unit-tags sv))
    (define cx0 (squad-view-centroid-x sv))
    (define cy0 (squad-view-centroid-y sv))
    (define vis-u
      (for/fold ([acc '()]) ([t (in-list stags)])
        (define u (fp-ally-unit-by-tag fp t))
        (if (and u (let-values ([(ux uy) (uh-xy u cx0 cy0)])
                     (point-in-budget-viewport? budget ux uy)))
            (cons u acc)
            acc)))
    (define on-cnt (length vis-u))
    (define dist-to-main-q
      (if main-sv
          (dist2d cx0 cy0 (squad-view-centroid-x main-sv) (squad-view-centroid-y main-sv))
          999.0))
    (cond
      [(zero? on-cnt) #f]
      [(and leave-front? (eq? sid 'home-defense)) #f]
      ;; A viewport move for the escort alone leaves the Zealots chasing.
      ;; Recall the whole group only while the approach is clear.
      [(and (eq? sid 'home-defense) (positive? rem-off)
            (not (eq? (squad-view-state sv) 'retreat))
            (< on-cnt (length stags)) (not (memv choke-door-tag stags))
            (andmap (lambda (u) (and (cannon-defender? (uh-sym u))
                                     (not (eq? (uh-sym u) 'zealot)))) vis-u)
            (let ([screen (home-screen-point fp sid stags)])
              (and screen (null? (tower-screen-contacts screen)))))
       #f]
      ;; A lone defender in view can use up the squad's turn while the
      ;; larger group at the other base never gets an order. Use the
      ;; minimap for the crossing and resume local micro on arrival.
      [(and (eq? sid 'home-defense)
            (< (* 2 on-cnt) (length stags))
            (for/and ([t (in-list stags)])
              (define u (fp-ally-unit-by-tag fp t))
              (and u (memq (uh-sym u) '(scv probe drone))))
            (let ([pt (worker-group-contact fp cx0 cy0 eff-home-x eff-home-y)])
              (and pt (fl> (dist2d cx0 cy0 (car pt) (cdr pt))
                           10.5)))) ; physics: outside the minimap worker leash
       #f]
      [(< total-combat-cnt 4) #t] ; pro-data: <4 total combat units permits small early-game micro
      [(and (eq? sid 'reinforce-staging)
            (or (< on-cnt 2) ; pro-data: <2 visible reinforce tags holds so single_unit_combat_pct <= 10%
                (reinforce-sub4-cohort-held? fp stags dist-to-main-q total-combat-cnt)))
       #f]
      [(and (not (eq? sid 'detectors-support))
            (= on-cnt 1)
            (> (length stags) 1)
            (not (unit-caster-or-scout-exempt? (car vis-u) sid eff-live-combat-cnt)))
       #f]
      [else #t]))

  ;; Co-located viewport batch coalescing: collect primary + co-located friendly combat squads
  ;; inside the SAME 24x18 viewport fighting the same threat so co-located squads are NEVER locked out!
  (define active-onscreen-sid
    (or (and focus-hint
             (for/or ([sv (in-list squad-views)])
               (and (eq? (squad-view-id sv) focus-hint)
                    (not (eq? focus-hint 'detectors-support))
                    (squad-qualifies-onscreen? sv)
                    focus-hint)))
        (for/or ([sv (in-list squad-views)])
          (define sid (squad-view-id sv))
          (and (not (memq sid '(detectors-support recon-scout)))
               (pair? (squad-view-unit-tags sv))
               (squad-qualifies-onscreen? sv)
               sid))
        (for/or ([sv (in-list squad-views)])
          (define sid (squad-view-id sv))
          (and (eq? sid 'recon-scout)
               (pair? (squad-view-unit-tags sv))
               (squad-qualifies-onscreen? sv)
               sid))))
  (define secondary-colocated-sids
    (if (and active-onscreen-sid
             (fairplay-tactical-budget-camera-fixated? budget)
             (memq active-onscreen-sid '(main-army home-defense reinforce-staging harass-prong-a harass-prong-b)))
        (for/fold ([acc '()] #:result (reverse acc)) ([sv (in-list squad-views)])
          (define sid (squad-view-id sv))
          (if (and (memq sid '(main-army home-defense reinforce-staging harass-prong-a harass-prong-b))
                   (not (eq? sid active-onscreen-sid))
                   (pair? (squad-view-unit-tags sv))
                   (squad-qualifies-onscreen? sv))
              (cons sid acc)
              acc))
        '()))
  (define colocated-onscreen-sids
    (if active-onscreen-sid
        (cons active-onscreen-sid secondary-colocated-sids)
        '()))

  (reset-w73-micro-tables-if-rollback! b-frame)
  (define all-batches '())
  (define global-acted-tags (make-hasheqv))
  (define flight-routes #f)
  (when (and (squad-registry? reg) (squad-ability-state? ability-st)
             (frame-perception? fp) (pair? (frame-perception-ally-transports fp)))
    (define-values (safety on off routes)
      (step-transport-safety! ability-st fp (lambda (tag) (squad-registry-owner-of reg tag))
                              budget oledger effects global-acted-tags))
    (set! flight-routes routes)
    (set! all-batches safety)
    (set! rem-on on)
    (set! rem-off off))
  ;; A detector can be escorting, scouting or patrolling. Interrupt
  ;; exposed flights before assigning either camera's regular orders.
  (define flights (make-hasheqv))
  (define (send-observer! sid tag u dest urgent?)
    (define-values (x y) (uh-xy u eff-home-x eff-home-y))
    (define local?
      (and (> rem-on 0) (fairplay-tactical-budget-camera-fixated? budget)
           (point-in-budget-viewport? budget x y)
           (point-in-budget-viewport? budget (car dest) (cdr dest))))
    (define tx (if local? (car dest) (order-coordinate (car dest))))
    (define ty (if local? (cdr dest) (order-coordinate (cdr dest))))
    (define (near? px py)
      (and (real? px) (real? py)
           (fl<= (dist2d (exact->inexact px) (exact->inexact py) tx ty)
                 OFFSCREEN-MINIMAP-GRID-TILES)))
    (define active? (memv (hash-ref u 'order-ability-id 0) '(16 19 23 3674))) ; physics: Move or Attack
    (when (and (or local? (> rem-off 0))
               (or urgent?
                   (not (if active?
                            (near? (hash-ref u 'order-target-x #f) (hash-ref u 'order-target-y #f))
                            (near? x y))))
               (not (observer-crossing (hash-ref flights tag #f) tx ty)))
      (define b (tactical-command-batch sid (if local? 'single-caster 'control-group)
                                        local? 'batch-move (if urgent? 'urgent-retreat 'move)
                                        (list tag) 0 tx ty #f))
      (unless (batch-redundant-in-ledger? oledger fp b b-frame)
        (if local? (set! rem-on (sub1 rem-on)) (set! rem-off (sub1 rem-off)))
        (hash-set! global-acted-tags tag #t)
        (set! all-batches (append all-batches (list b))))))
  (when (and (squad-registry? reg) (frame-perception? fp))
    (for ([u (in-list (frame-perception-ally-detectors fp))]
          #:when (eq? (uh-sym u) 'observer))
      (define tag (uh-tag u))
      (define sid (squad-registry-owner-of reg tag))
      (define f (observer-flight fp u effects))
      (when (and sid f)
        (hash-set! flights tag f)
        (define threat (observer-intercept f u))
        (when threat
          (define exit (observer-clear-step f threat))
          (when exit (send-observer! sid tag u exit #t))))))
  (define vp-hw0 (flmax 4.0 (fl- (fl* 0.5 (fairplay-tactical-budget-viewport-w budget)) 0.5))) ; physics: 0.5t inner viewport margin
  (define vp-hh0 (flmax 3.0 (fl- (fl* 0.5 (fairplay-tactical-budget-viewport-h budget)) 0.5)))
  (define (clamp-in-vp-xy x0 y0)
    (values (flmax (fl- b-cx vp-hw0) (flmin (fl+ b-cx vp-hw0) x0))
            (flmax (fl- b-cy vp-hh0) (flmin (fl+ b-cy vp-hh0) y0))))

  ;; Averaging a wing's escape points can put the shared click in a chasm.
  ;; Check only the landing. Blink can cross unwalkable cells.
  (define (escape-landing dirs x y)
    (define walk (frame-perception-pathing-ref fp))
    (cond
      [(or (not walk)
           (not (andmap (lambda (d) (memq (spell-directive-pattern-name d)
                                           '(stalker-blink-downhill-escape stalker-blink-melee-escape))) dirs))
           (grid-cell-positive? (walk (exact-floor x) (exact-floor y))))
       (cons x y)]
      [else
       (define origins
         (for/list ([d (in-list dirs)])
           (define u (fp-ally-unit-by-tag fp (spell-directive-caster-tag d)))
           (define-values (ux uy) (uh-xy u x y))
           (cons ux uy)))
       ;; Keep at least half of every planned displacement along its exit
       ;; direction. Bound the search by half the physical Blink range.
       (define radius
         (fl* 0.5 (for/fold ([r STALKER-BLINK-MAX-RANGE]) ([p (in-list origins)])
                    (flmin r (dist2d x y (car p) (cdr p))))))
       (define (cells v)
         (in-range (max 0 (exact-floor (- v radius))) (add1 (exact-floor (+ v radius)))))
       (for*/fold ([best #f] [limit radius] #:result best)
                  ([ix (cells x)] [iy (cells y)])
         (define bx (+ ix 0.5))
         (define by (+ iy 0.5))
         (define offset (dist2d bx by x y))
         (if (and (fl<= offset limit)
                  (fl<= (flabs (fl- bx b-cx)) vp-hw0)
                  (fl<= (flabs (fl- by b-cy)) vp-hh0)
                  (grid-cell-positive? (walk ix iy))
                  (for/and ([p (in-list origins)])
                    (fl<= (dist2d bx by (car p) (cdr p)) STALKER-BLINK-MAX-RANGE)))
             (values (cons bx by) offset)
             (values best limit)))]))

  ;; Lazily extract flat unit/building lists at most once per tick (excluding creep tumors) when wall/HG/magicbox needs them
  (define cached-ally-bldgs #f)
  (define cached-enemy-units #f)
  (define cached-enemy-bldgs #f)
  (define (get-all-ally-bldg-hashes)
    (unless cached-ally-bldgs
      (set! cached-ally-bldgs
            (if (not (frame-perception? fp))
                '()
                (let* ([ag (frame-perception-ally-all-grid fp)]
                       [av (spatial-grid-entries ag)])
                  (reverse
                   (for/fold ([acc '()]) ([i (in-range (spatial-grid-count ag))])
                     (define ae (vector-ref av i))
                     (if (and (fp-entry-bldg? ae)
                              (not (memq (fp-entry-sym ae) '(creep-tumor creep-tumor-burrowed creep-tumor-queen))))
                         (cons (fp-entry-unit ae) acc)
                         acc)))))))
    cached-ally-bldgs)
  (define (ensure-enemy-hashes!)
    (unless cached-enemy-units
      (if (not (frame-perception? fp))
          (begin
            (set! cached-enemy-units '())
            (set! cached-enemy-bldgs '()))
          (let* ([eg (frame-perception-enemy-all-grid fp)]
                 [ev (spatial-grid-entries eg)])
            (define-values (eu-rev eb-rev)
              (for/fold ([eus '()] [ebs '()]) ([i (in-range (spatial-grid-count eg))])
                (define ee (vector-ref ev i))
                (if (fp-entry-bldg? ee)
                    (values eus (cons (fp-entry-unit ee) ebs))
                    (values (cons (fp-entry-unit ee) eus) ebs))))
            (set! cached-enemy-units (reverse eu-rev))
            (set! cached-enemy-bldgs (reverse eb-rev))))))
  (define (get-all-enemy-unit-hashes)
    (ensure-enemy-hashes!)
    cached-enemy-units)
  (define (get-all-enemy-bldg-hashes)
    (ensure-enemy-hashes!)
    cached-enemy-bldgs)

  ;; 0a. W73-L2: PvZ/PvP 1-Tile Wall-Door Hold-Plug + Transit Step-Aside + Counter-Expansion/Gas Blocks
  ;; (Terran ramp Supply Depots are managed exclusively by bot-runtime.rkt to avoid non-wall Depot toggle conflicts.)
  ;; A staffed production gap may be far from the planned natural.
  (define wall-x (if choke-door-xy (car choke-door-xy) eff-nat-x))
  (define wall-y (if choke-door-xy (cdr choke-door-xy) eff-nat-y))
  (define protoss-door-candidate-near?
    (and (frame-perception? fp)
         (eq? (frame-perception-race fp) 'Protoss)
         (fp-grid-ormap-within (frame-perception-ally-ground-grid fp) wall-x wall-y 16.0 ; physics: 16.0t doorway candidate scan
                               (lambda (ae _d2) (memq (fp-entry-sym ae) '(zealot adept)))
                               #:include-bldgs? #f)))
  (define eff-door-xy
    (if (registry-door? nav-meta)
        choke-door-xy
        (and (or (pair? choke-door-xy) protoss-door-candidate-near?)
             (resolve-natural-wall-door-xy fp choke-door-xy eff-nat-x eff-nat-y eff-home-x eff-home-y))))
  (define nearby-enemy-block-bldg?
    (and (frame-perception? fp)
         (fp-grid-ormap-within (frame-perception-enemy-all-grid fp) eff-nat-x eff-nat-y 52.0 ; physics: 52.0t natural/third expansion-block scan
                               (lambda (ee _d2) (fp-entry-bldg? ee))
                               #:include-bldgs? #t)))
  (when (and (frame-perception? fp)
             (or (> rem-on 0) (> rem-off 0))
             (or (and (eq? (frame-perception-race fp) 'Protoss) eff-door-xy protoss-door-candidate-near?)
                 nearby-enemy-block-bldg?))
    (define enemy-main-pt (if (pair? known-e-pts) (last known-e-pts) #f))
    (define local-wall-ally-bldgs
      (if nearby-enemy-block-bldg?
          (get-all-ally-bldg-hashes)
          (for/fold ([acc '()]) ([ae (in-list (fp-grid-query-radius (frame-perception-ally-all-grid fp) wall-x wall-y 20.0))]) ; physics: 20.0t local wall buildings
            (if (fp-entry-bldg? ae) (cons (fp-entry-unit ae) acc) acc))))
    (define local-wall-enemy-units
      (if nearby-enemy-block-bldg?
          (get-all-enemy-unit-hashes)
          (map fp-entry-unit (fp-grid-query-radius (frame-perception-enemy-ground-grid fp) wall-x wall-y 18.0)))) ; physics: 18.0t doorway enemy ground scan
    (define local-wall-enemy-bldgs
      (if nearby-enemy-block-bldg? (get-all-enemy-bldg-hashes) '()))
    (define wall-obs
      (hash 'frame b-frame
            'race (frame-perception-race fp)
            'enemy-race (or (and (hash? nav-meta) (hash-ref nav-meta 'enemy-race #f)) 'unknown)
            'minerals (frame-perception-minerals fp)
            'vespene (frame-perception-vespene fp)
            'base-x eff-home-x
            'base-y eff-home-y
            'natural-x eff-nat-x
            'natural-y eff-nat-y
            'door-guard-tag choke-door-tag
            'door-pos eff-door-xy
            'wall-door-x (and eff-door-xy (car eff-door-xy))
            'wall-door-y (and eff-door-xy (cdr eff-door-xy))
            'door-x (and eff-door-xy (car eff-door-xy))
            'door-y (and eff-door-xy (cdr eff-door-xy))
            'enemy-x (if enemy-main-pt (car enemy-main-pt) SC2-DEFAULT-ENEMY-BASE-X)
            'enemy-y (if enemy-main-pt (cdr enemy-main-pt) SC2-DEFAULT-ENEMY-BASE-Y)
            'ally-units (frame-perception-ally-combat-units fp)
            'ally-buildings local-wall-ally-bldgs
            'enemy-units local-wall-enemy-units
            'enemy-buildings local-wall-enemy-bldgs))
    (define wall-acts
      (if (and (eq? (frame-perception-race fp) 'Protoss) eff-door-xy protoss-door-candidate-near?)
          (plan-own-wall-integrity-defense wall-obs)
          '()))
    ;; Lock any Zealot/Adept already holding (order == 18) inside the 1-tile doorway (<=1.15t) in global-acted-tags
    ;; whenever plan-own-wall-integrity-defense did NOT request a transit step-aside move for it!
    (when (and (eq? (frame-perception-race fp) 'Protoss) eff-door-xy)
      (define dx0 (car eff-door-xy))
      (define dy0 (cdr eff-door-xy))
      (for ([cu (in-list (frame-perception-ally-combat-units fp))] #:when (hash? cu))
        (define ctag (uh-tag cu))
        (when (and (> ctag 0)
                   (or (not choke-door-tag) (equal? ctag choke-door-tag))
                   (memq (uh-sym cu) '(zealot adept))
                   (memv 18 (unit-order-ability-ids-micro cu))) ; physics: SC2 18 HOLD_POSITION
          (define-values (cux cuy) (uh-xy cu dx0 dy0))
          (when (and (fl<= (dist2d cux cuy dx0 dy0) 1.15) ; physics: <=1.15t holding inside 1-tile wall gap
                     (not (for/or ([act (in-list wall-acts)])
                            (and (pair? act) (eq? (car act) 'move) (>= (length act) 4)
                                 (equal? (cadr act) ctag)
                                 (fl> (dist2d (to-fl (caddr act) dx0) (to-fl (cadddr act) dy0) dx0 dy0) 0.5)))))
            (hash-set! global-acted-tags ctag #t)))))
    ;; Emit Protoss wall-door integrity commands (door Hold Position 18, step-aside Move 16, snap-back Move 16)
    (for ([act (in-list wall-acts)]
          #:when (and (pair? act) (or (> rem-on 0) (> rem-off 0))))
      (define head (car act))
      (cond
        [(and (eq? head 'hold-position) (>= (length act) 2))
         (define pid (cadr act))
         (define pu (and (exact-positive-integer? pid) (fp-ally-unit-by-tag fp pid)))
         (define osid (and pu (squad-registry? reg) (squad-registry-owner-of reg pid)))
         (when (and pu osid (not (hash-has-key? global-acted-tags pid)))
           (hash-set! global-acted-tags pid #t)
           (unless (or (finishing-door-move? pu eff-door-xy)
                       (memv 18 (unit-order-ability-ids-micro pu))) ; physics: SC2 18 HOLD_POSITION
             (define-values (pux puy) (uh-xy pu b-cx b-cy))
             (when (and (> rem-on 0)
                        (fairplay-tactical-budget-camera-fixated? budget)
                        (point-in-budget-viewport? budget pux puy))
               (define hb (tactical-command-batch osid 'single-caster #t
                                                  'batch-hold 'hold-position (list pid) 0 #f #f #f))
               (unless (and oledger (batch-redundant-in-ledger? oledger fp hb b-frame))
                 (set! rem-on (max 0 (- rem-on 1)))
                 (set! all-batches (append all-batches (list hb)))))))]
        [(and (eq? head 'move) (>= (length act) 4))
         (define uid (cadr act))
         (define tx (clamp-playable (to-fl (caddr act) eff-nat-x)))
         (define ty (clamp-playable (to-fl (cadddr act) eff-nat-y)))
         (define uu (and (exact-positive-integer? uid) (fp-ally-unit-by-tag fp uid)))
         (define osid (and uu (squad-registry? reg) (squad-registry-owner-of reg uid)))
         (when (and uu osid (not (hash-has-key? global-acted-tags uid)))
           ;; Keep the assigned guard out of attack batches between move
           ;; updates, including frames where the ledger suppresses a repeat.
           (when (equal? uid choke-door-tag) (hash-set! global-acted-tags uid #t))
           (define-values (uux uuy) (uh-xy uu tx ty))
           (define on-vp?
             (and (fairplay-tactical-budget-camera-fixated? budget)
                  (point-in-budget-viewport? budget uux uuy)
                  (point-in-budget-viewport? budget tx ty)))
           (cond
             [(and on-vp? (> rem-on 0)
                   (>= (- b-frame (hash-ref WALL-HG-VIS-DEBOUNCE-TABLE uid -9999)) 6)) ; pro-data: 6f door step-aside/snap-back responsiveness
              (define mb (tactical-command-batch osid 'single-caster #t
                                                 'batch-move 'move (list uid) 0 tx ty #f))
              (unless (and oledger (batch-redundant-in-ledger? oledger fp mb b-frame))
                (hash-set! WALL-HG-VIS-DEBOUNCE-TABLE uid b-frame)
                (hash-set! global-acted-tags uid #t)
                (set! rem-on (max 0 (- rem-on 1)))
                (set! all-batches (append all-batches (list mb))))]
             [(and (not on-vp?) (> rem-off 0)
                   (fl> (dist2d uux uuy tx ty) 3.5) ; physics: >3.5t off-screen door approach
                   (>= (- b-frame (hash-ref WALL-HG-VIS-DEBOUNCE-TABLE uid -9999)) 45)) ; pro-data: 45f off-screen cadence
              (define qx (order-coordinate tx))
              (define qy (order-coordinate ty))
              (define mb (tactical-command-batch osid 'control-group #f
                                                 'batch-move 'move (list uid) 0 qx qy #f))
              (unless (and oledger (batch-redundant-in-ledger? oledger fp mb b-frame))
                (hash-set! WALL-HG-VIS-DEBOUNCE-TABLE uid b-frame)
                (hash-set! global-acted-tags uid #t)
                (set! rem-off (max 0 (- rem-off 1)))
                (set! all-batches (append all-batches (list mb))))]))]
        [else (void)]))
    ;; Counter enemy Hatchery/Pylon/Gas expansion blocks on our natural/third pads
    (when (and nearby-enemy-block-bldg? (pair? local-wall-enemy-bldgs) (or (> rem-on 1) (> rem-off 0)))
      (define _enemy-wall-info (classify-enemy-wall-state wall-obs))
      (define cb-acts (plan-counter-expansion-and-gas-blocks wall-obs))
      (define cb-by-owner (make-hasheq))
      (define cb-tgt-info #f)
      (for ([act (in-list cb-acts)] #:when (pair? act))
        (cond
          [(and (eq? (car act) 'attack) (>= (length act) 3))
           (define uid (cadr act))
           (define bid (caddr act))
           (define osid (and (exact-positive-integer? uid) (squad-registry? reg) (squad-registry-owner-of reg uid)))
           (when (and osid
                      (not (memq osid '(detectors-support recon-scout)))
                      (not (hash-has-key? global-acted-tags uid)))
             (define bu (fp-enemy-unit-by-tag fp bid))
             (when (hash? bu)
               (define-values (bx0 by0) (uh-xy bu eff-nat-x eff-nat-y))
               (set! cb-tgt-info (vector 'unit bid bx0 by0))
               (hash-set! cb-by-owner osid (cons uid (hash-ref cb-by-owner osid '())))))]
          [(and (eq? (car act) 'attack-pos) (>= (length act) 4))
           (define uid (cadr act))
           (define bx0 (to-fl (caddr act) eff-nat-x))
           (define by0 (to-fl (cadddr act) eff-nat-y))
           (define osid (and (exact-positive-integer? uid) (squad-registry? reg) (squad-registry-owner-of reg uid)))
           (when (and osid
                      (not (memq osid '(detectors-support recon-scout)))
                      (not (hash-has-key? global-acted-tags uid)))
             (unless cb-tgt-info (set! cb-tgt-info (vector 'pos 0 bx0 by0)))
             (hash-set! cb-by-owner osid (cons uid (hash-ref cb-by-owner osid '()))))]))
      (when cb-tgt-info
        (define tkind (vector-ref cb-tgt-info 0))
        (define tbid (vector-ref cb-tgt-info 1))
        (define tbx (clamp-playable (vector-ref cb-tgt-info 2)))
        (define tby (clamp-playable (vector-ref cb-tgt-info 3)))
        (for ([(osid raw-utags) (in-hash cb-by-owner)]
              #:when (or (> rem-on 1) (> rem-off 0)))
          (define utags (remove-duplicates (reverse raw-utags) =))
          (when (and (pair? utags)
                     (or (< eff-live-combat-cnt 8) (>= (length utags) 4))) ; pro-data: FP8 >=4 combat cohort floor
            (define on-vp-cb?
              (and (fairplay-tactical-budget-camera-fixated? budget)
                   (point-in-budget-viewport? budget tbx tby)
                   (for/and ([ut (in-list utags)])
                     (define u0 (fp-ally-unit-by-tag fp ut))
                     (and u0 (let-values ([(ux0 uy0) (uh-xy u0 tbx tby)])
                               (point-in-budget-viewport? budget ux0 uy0))))))
            (cond
              [(and on-vp-cb? (> rem-on 1)
                    (>= (- b-frame (hash-ref WALL-HG-VIS-DEBOUNCE-TABLE tbid -9999)) 18)) ; pro-data: 18f focus-clear cadence
               (define cb
                 (if (and (eq? tkind 'unit) (> tbid 0))
                     (tactical-command-batch osid 'viewport-box #t 'batch-attack-unit 'attack utags tbid tbx tby #f)
                     (tactical-command-batch osid 'viewport-box #t 'batch-attack-pos 'attack utags 0 tbx tby #f)))
               (unless (and oledger (batch-redundant-in-ledger? oledger fp cb b-frame))
                 (hash-set! WALL-HG-VIS-DEBOUNCE-TABLE tbid b-frame)
                 (for ([ut (in-list utags)]) (hash-set! global-acted-tags ut #t))
                 (set! rem-on (max 0 (- rem-on 1)))
                 (set! all-batches (append all-batches (list cb))))]
              [(and (not on-vp-cb?) (> rem-off 0)
                    (>= (- b-frame (hash-ref WALL-HG-VIS-DEBOUNCE-TABLE (cons osid 'cb-off) -9999))
                        OFFSCREEN-SQUAD-CADENCE-FRAMES))
               (define qx (order-coordinate tbx))
               (define qy (order-coordinate tby))
               (define cb (tactical-command-batch osid 'control-group #f 'batch-attack-pos 'attack utags 0 qx qy #f))
               (unless (and oledger (batch-redundant-in-ledger? oledger fp cb b-frame))
                 (hash-set! WALL-HG-VIS-DEBOUNCE-TABLE (cons osid 'cb-off) b-frame)
                 (for ([ut (in-list utags)]) (hash-set! global-acted-tags ut #t))
                 (set! rem-off (max 0 (- rem-off 1)))
                 (set! all-batches (append all-batches (list cb))))]))))))

  ;; 0b. W73-L2: High-Ground Spotter & Vision Dispatcher (plan-high-ground-vision-actions)
  (when (and (frame-perception? fp) (or (> rem-on 1) (> rem-off 0)))
    (define ag-hg (frame-perception-ally-all-grid fp))
    (define eg-hg (frame-perception-enemy-all-grid fp))
    (define blind-uphill-req
      (for/or ([sv (in-list squad-views)])
        (define sid0 (squad-view-id sv))
        (and (memq sid0 '(main-army harass-prong-a home-defense))
             (memq (squad-view-state sv) '(commit stage))
             (pair? (squad-view-unit-tags sv))
             (let* ([scx0 (squad-view-centroid-x sv)]
                    [scy0 (squad-view-centroid-y sv)]
                    [near-gnd-es
                     (for/fold ([acc '()]) ([ee (in-list (fp-grid-query-radius eg-hg scx0 scy0 16.5))]) ; physics: <=16.5t uphill cliff contact scan
                       (define eu (fp-entry-unit ee))
                       (define ezv (and (hash? eu) (not (fp-entry-air? ee)) (hash-ref eu 'z #f)))
                       (if (real? ezv) (cons (cons ee (to-fl ezv 8.0)) acc) acc))])
               (and (pair? near-gnd-es)
                    (let* ([gnd-zs
                            (for/fold ([acc '()]) ([t (in-list (squad-view-unit-tags sv))])
                              (define u0 (fp-ally-unit-by-tag fp t))
                              (define zv (and (hash? u0) (not (uh-flying? u0)) (hash-ref u0 'z #f)))
                              (if (real? zv) (cons (to-fl zv 8.0) acc) acc))]
                           [low-z (and (pair? gnd-zs)
                                       (fl/ (for/fold ([s 0.0]) ([z (in-list gnd-zs)]) (fl+ s z))
                                            (exact->inexact (length gnd-zs))))])
                      (and low-z
                           (for/or ([ep (in-list near-gnd-es)])
                             (define ee (car ep))
                             (define ez (cdr ep))
                             (and (fl>= (fl- ez low-z) 1.5) ; physics: >=1.5z cliff step requires high-ground spotter vision
                                  (not (for/or ([ae (in-list (fp-grid-query-radius ag-hg (fp-entry-x ee) (fp-entry-y ee) 10.5))]) ; physics: 10.5t existing HG spotter check
                                         (or (fp-entry-air? ae)
                                             (let ([azv (hash-ref (fp-entry-unit ae) 'z #f)])
                                               (and (real? azv) (fl>= (to-fl azv 8.0) (fl- ez 0.85))))))) ; physics: 0.85z same-plateau spotter elevation tolerance
                                  (vector (fp-entry-x ee) (fp-entry-y ee) ez))))))))))
    (when blind-uphill-req
      (define ux0 (vector-ref blind-uphill-req 0))
      (define uy0 (vector-ref blind-uphill-req 1))
      (define uz0 (vector-ref blind-uphill-req 2))
      (define spotter-pool
        (append (frame-perception-ally-detectors fp)
                (frame-perception-ally-combat-units fp)))
      (define hg-acts
        (plan-high-ground-vision-actions
         (frame-perception-race fp) spotter-pool (get-all-ally-bldg-hashes) (get-all-enemy-unit-hashes)
         #:uphill-x ux0 #:uphill-y uy0 #:uphill-z uz0
         #:home-x eff-home-x #:home-y eff-home-y
         #:loop b-frame #:avail-min (frame-perception-minerals fp)))
      (for ([act (in-list hg-acts)] #:when (pair? act))
        (cond
          [(and (eq? (car act) 'move) (>= (length act) 4))
           (define sp-tag (cadr act))
           (define px (clamp-playable (to-fl (caddr act) ux0)))
           (define py (clamp-playable (to-fl (cadddr act) uy0)))
           (define sp-u (and (exact-positive-integer? sp-tag) (fp-ally-unit-by-tag fp sp-tag)))
           (define osid (and sp-u (squad-registry? reg) (squad-registry-owner-of reg sp-tag)))
           (when (and sp-u osid (not (hash-has-key? global-acted-tags sp-tag))
                      (>= (- b-frame (hash-ref WALL-HG-VIS-DEBOUNCE-TABLE sp-tag -9999)) 24)) ; pro-data: 24f spotter perch debounce
             (define-values (sux suy) (uh-xy sp-u px py))
             (define on-vp?
               (and (fairplay-tactical-budget-camera-fixated? budget)
                    (point-in-budget-viewport? budget sux suy)
                    (point-in-budget-viewport? budget px py)))
             (cond
               [(and on-vp? (> rem-on 1))
                (define mb (tactical-command-batch osid 'single-caster #t 'batch-move 'move (list sp-tag) 0 px py #f))
                (unless (and oledger (batch-redundant-in-ledger? oledger fp mb b-frame))
                  (hash-set! WALL-HG-VIS-DEBOUNCE-TABLE sp-tag b-frame)
                  (hash-set! global-acted-tags sp-tag #t)
                  (set! rem-on (max 0 (- rem-on 1)))
                  (set! all-batches (append all-batches (list mb))))]
               [(and (not on-vp?) (> rem-off 0))
                (define qx (order-coordinate px))
                (define qy (order-coordinate py))
                (define mb (tactical-command-batch osid 'control-group #f 'batch-move 'move (list sp-tag) 0 qx qy #f))
                (unless (and oledger (batch-redundant-in-ledger? oledger fp mb b-frame))
                  (hash-set! WALL-HG-VIS-DEBOUNCE-TABLE sp-tag b-frame)
                  (hash-set! global-acted-tags sp-tag #t)
                  (set! rem-off (max 0 (- rem-off 1)))
                  (set! all-batches (append all-batches (list mb))))]))]
          [(and (eq? (car act) 'cast-spell) (>= (length act) 3) (eq? (caddr act) 'hallucination-oracle))
           (define st-tag (cadr act))
           (define st-u (and (exact-positive-integer? st-tag) (fp-ally-unit-by-tag fp st-tag)))
           (define osid (and st-u (squad-registry? reg) (squad-registry-owner-of reg st-tag)))
           (when (and st-u osid (not (hash-has-key? global-acted-tags st-tag))
                      (> rem-off 0)
                      (>= (- b-frame (hash-ref WALL-HG-VIS-DEBOUNCE-TABLE st-tag -9999)) 112)) ; pro-data: 5.0s hallucination scout debounce
             (define hb (tactical-command-batch osid 'control-group #f 'batch-ability-no-target 'hallucination-oracle (list st-tag) 0 #f #f #f))
             (hash-set! WALL-HG-VIS-DEBOUNCE-TABLE st-tag b-frame)
             (hash-set! global-acted-tags st-tag #t)
             (set! rem-off (max 0 (- rem-off 1)))
             (set! all-batches (append all-batches (list hb))))]
          [(and (eq? (car act) 'cast-spell) (>= (length act) 5) (eq? (caddr act) 'scanner-sweep))
           (define oc-tag (cadr act))
           (define sx (clamp-playable (to-fl (cadddr act) ux0)))
           (define sy (clamp-playable (to-fl (list-ref act 4) uy0)))
           (when (and (exact-positive-integer? oc-tag)
                      (not (hash-has-key? global-acted-tags oc-tag))
                      (> rem-on 1)
                      (fairplay-tactical-budget-camera-fixated? budget)
                      (point-in-budget-viewport? budget sx sy)
                      (>= (- b-frame (hash-ref WALL-HG-VIS-DEBOUNCE-TABLE oc-tag -9999)) 64)) ; pro-data: 64f OC scan debounce
             (define sb (tactical-command-batch 'home-defense 'single-caster #t 'cast-point 'scanner-sweep (list oc-tag) 0 sx sy #f))
             (hash-set! WALL-HG-VIS-DEBOUNCE-TABLE oc-tag b-frame)
             (hash-set! global-acted-tags oc-tag #t)
             (set! rem-on (max 0 (- rem-on 1)))
             (set! all-batches (append all-batches (list sb))))]))))

  ;; Collect all friendly squad/support tags inside the active viewport so co-located transports/casters across squads are serviced
  (define all-onscreen-aux-tags
    (for/fold ([acc det-tags]) ([sv (in-list squad-views)])
      (if (or (eq? (squad-view-id sv) active-onscreen-sid)
              (eq? (squad-view-id sv) 'recon-scout))
          acc
          (let ([cx0 (squad-view-centroid-x sv)] [cy0 (squad-view-centroid-y sv)])
            (for/fold ([acc2 acc]) ([t (in-list (squad-view-unit-tags sv))])
              (define u (fp-ally-unit-by-tag fp t))
              (if (and u (let-values ([(ux uy) (uh-xy u cx0 cy0)]) (point-in-budget-viewport? budget ux uy)))
                  (cons t acc2)
                  acc2))))))

  ;; 1. Execute focused on-camera squad (Pass 1 Abilities incl. on-screen support casters -> Pass 2 Cohort Micro)
  (for ([sv (in-list squad-views)])
    (define sid (squad-view-id sv))
    (when (and active-onscreen-sid (eq? sid active-onscreen-sid) (> rem-on 0))
      (define sq (hash-ref (squad-registry-squads reg) sid))
      (define sv-verdict (squad-view-verdict sv))
      (define suppress-fwd-blink?
        (and (not (eq? (squad-view-state sv) 'commit))
             (or (and sv-verdict
                      (not (eq? (sim-verdict-recommended-action sv-verdict) 'commit))
                      (fl< (sim-verdict-trade-ratio sv-verdict) 1.08)) ; governor-param: <1.08x outgunned standoff blocks forward cohort Blink
                 (for/or ([ee (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp)
                                                             (squad-view-centroid-x sv)
                                                             (squad-view-centroid-y sv)
                                                             24.0))]) ; physics: 24.0t pre-commit Tempest muster Blink lock
                   (eq? (fp-entry-sym ee) 'tempest)))))
      (define ready-caster-cnt
        (for/sum ([t (in-list (append (squad-view-unit-tags sv) all-onscreen-aux-tags))])
          (define u0 (fp-ally-unit-by-tag fp t))
          (if (and u0
                   (let-values ([(ux0 uy0) (uh-xy u0 (squad-view-centroid-x sv) (squad-view-centroid-y sv))])
                     (point-in-budget-viewport? budget ux0 uy0))
                   (or (memq (uh-sym u0) '(disruptor disruptor-phased ravager))
                       (and (memq (uh-sym u0) '(high-templar ghost viper infestor sentry raven queen oracle))
                            (fl>= (to-fl (hash-ref u0 'energy 0.0) 0.0) 50.0))))
              1 0)))
      (define onscreen-bunker-urgent?
        (for/or ([sd (in-list (frame-perception-ally-static-def fp))])
          (define su (if (fp-entry? sd) (fp-entry-unit sd) sd))
          (and (hash? su)
               (memq (uh-sym su) '(bunker planetary-fortress))
               (fl>= (uh-progress su) 0.999)
               (let-values ([(bx0 by0) (uh-xy su (squad-view-centroid-x sv) (squad-view-centroid-y sv))])
                 (and (point-in-budget-viewport? budget bx0 by0)
                      (pair? (fp-grid-query-radius (frame-perception-enemy-all-grid fp) bx0 by0 22.0))))))) ; physics: 22.0t Bunker garrison/repair window
      (define on-vis-units
        (for/fold ([acc '()]) ([t (in-list (squad-view-unit-tags sv))])
          (define u0 (fp-ally-unit-by-tag fp t))
          (if (and u0
                   (let-values ([(ux0 uy0) (uh-xy u0 (squad-view-centroid-x sv) (squad-view-centroid-y sv))])
                     (point-in-budget-viewport? budget ux0 uy0)))
              (cons u0 acc)
              acc)))
      (define on-vis-cnt (length on-vis-units))
      (define on-ravager-contact-cnt
        (for/sum ([u0 (in-list on-vis-units)])
          (if (and (eq? (uh-sym u0) 'ravager)
                   (let-values ([(ux0 uy0) (uh-xy u0 (squad-view-centroid-x sv) (squad-view-centroid-y sv))])
                     (pair? (fp-grid-query-radius (frame-perception-enemy-all-grid fp) ux0 uy0 11.5)))) ; physics: <=11.5t Ravager Bile active contact
              1 0)))
      ;; W56-P0-1: Run Priority-0 Active AoE Hazard Dodge BEFORE step-squad-abilities!
      ;; Units inside PsiStorm/Bile/Liberator/Nova/Nuke/ParasiticBomb always dodge first with 0 duplicate tags!
      (define p0-dist-to-main
        (if main-sv
            (dist2d (squad-view-centroid-x sv) (squad-view-centroid-y sv)
                    (squad-view-centroid-x main-sv) (squad-view-centroid-y main-sv))
            999.0))
      (define-values (p0-haz-batches p0-haz-acted)
        (if (or (eq? sid 'recon-scout)
                (not (fairplay-tactical-budget-camera-fixated? budget))
                (<= rem-on 0))
            (values '() (make-hasheqv))
            (emit-squad-hazard-dodge! sq sv fp budget oledger global-acted-tags effects
                                      (min rem-on 2) total-combat-cnt ; governor-param: <=2 batches for 2-wing AoE split
                                      #:dist-to-main p0-dist-to-main
                                      #:include-baneling? #f)))
      ;; Dodge immediate hazards first. Keep the rest of the squad free
      ;; to act without replacing the Liberator's point order.
      (for ([tag (in-list (squad-view-unit-tags sv))]
            #:when (liberator-deploying? (fp-ally-unit-by-tag fp tag)))
        (hash-set! p0-haz-acted tag #t))
      (for ([(t v) (in-hash global-acted-tags)] #:when v)
        (hash-set! p0-haz-acted t #t))
      (for ([(t v) (in-hash p0-haz-acted)] #:when v)
        (hash-set! global-acted-tags t #t))
      (set! rem-on (max 0 (- rem-on (length p0-haz-batches))))
      (set! all-batches (append all-batches p0-haz-batches))
      (define sq-push-xy
        (and (or (hash? nav-meta)
                 (eq? (squad-view-state sv) 'commit)
                 (not (and (fl= (squad-record-objective-x sq) SC2-DEFAULT-ENEMY-BASE-X)
                           (fl= (squad-record-objective-y sq) SC2-DEFAULT-ENEMY-BASE-Y))))
             (cons (squad-record-objective-x sq) (squad-record-objective-y sq))))

      ;; 0c-1. W73-L2: True Sequential Spotter/Uphill/Downhill Waterfall Cliff Blink (2-Wing Fanned Arc + Lip-Advance Move)
      (when (and (> rem-on 0)
                 (not (eq? sid 'recon-scout))
                 (fairplay-tactical-budget-camera-fixated? budget)
                 (squad-ability-state? ability-st)
                 (for/or ([u0 (in-list on-vis-units)])
                   (and (eq? (uh-sym u0) 'stalker)
                        (not (hash-has-key? p0-haz-acted (uh-tag u0)))
                        (or (hash-has-key? u0 'z) (hash-has-key? u0 'terrain-z)))))
        (define claims-wf (squad-ability-state-claims ability-st))
        (define trial-wf (clone-spell-claims claims-wf))
        (define wf-dirs
          (plan-stalker-blink-micro
           on-vis-units (get-all-enemy-unit-hashes) trial-wf b-frame
           #:researched-upgrades ally-upgrades
           #:allow-forward? (not (and suppress-fwd-blink?
                                      (pair? (fp-grid-query-radius (frame-perception-enemy-all-grid fp)
                                                                   (squad-view-centroid-x sv)
                                                                   (squad-view-centroid-y sv)
                                                                   14.0)))) ; physics: undefended spotter cliff still blinks up in 'stage
           #:exclude-tags (hash-keys p0-haz-acted)
           #:enemy-buildings (get-all-enemy-bldg-hashes)
           #:effects effects
           #:perception fp
           #:posture (squad-view-state sv)
           #:trade-ratio (if sv-verdict (sim-verdict-trade-ratio sv-verdict) 1.0)
           #:push-target-xy (or sq-push-xy fallback-main-push-xy)
           #:retreat-anchor-xy (cons eff-home-x eff-home-y)
           #:include-waterfall-moves? #t))
        (define cliff-blink-dirs
          (filter (lambda (d)
                    (memq (spell-directive-pattern-name d)
                          '(stalker-blink-uphill-in stalker-blink-downhill-escape stalker-blink-melee-escape)))
                  wf-dirs))
        (define cliff-lip-dirs
          (filter (lambda (d)
                    (eq? (spell-directive-pattern-name d) 'stalker-waterfall-lip-advance))
                  wf-dirs))
        (when (pair? cliff-blink-dirs)
          ;; Emit 1 or 2 fanned wing 'cast-point 'blink batches so front Stalkers land +/- 1.2..2.8t apart!
          (define n-cb (length cliff-blink-dirs))
          (define cb-wings
            (if (and (>= n-cb 2) (>= rem-on 2))
                (let ([kh (quotient (+ n-cb 1) 2)])
                  (list (take cliff-blink-dirs kh)
                        (drop cliff-blink-dirs kh)))
                (list cliff-blink-dirs)))
          (for ([w-dirs (in-list cb-wings)] #:when (and (> rem-on 0) (pair? w-dirs)))
            (define wn (exact->inexact (length w-dirs)))
            (define raw-bx (fl/ (for/fold ([s 0.0]) ([d (in-list w-dirs)]) (fl+ s (to-fl (spell-directive-target-x d) b-cx))) wn))
            (define raw-by (fl/ (for/fold ([s 0.0]) ([d (in-list w-dirs)]) (fl+ s (to-fl (spell-directive-target-y d) b-cy))) wn))
            (define-values (vbx vby) (clamp-in-vp-xy raw-bx raw-by))
            (define landing
              (and (fl<= (dist2d raw-bx raw-by vbx vby) 1.6) ; physics: plateau rim inside viewport
                   (escape-landing w-dirs vbx vby)))
            (when landing
              (define wtags (map spell-directive-caster-tag w-dirs))
              (define bb (tactical-command-batch sid (if (= (length wtags) 1) 'single-caster 'viewport-box) #t
                                                 'cast-point 'blink wtags 0 (car landing) (cdr landing) #f))
              (for ([d (in-list w-dirs)])
                (commit-admitted-spell-directive! claims-wf trial-wf d b-frame)
                (hash-set! p0-haz-acted (spell-directive-caster-tag d) #t)
                (hash-set! global-acted-tags (spell-directive-caster-tag d) #t))
              (set! rem-on (max 0 (- rem-on 1)))
              (set! all-batches (append all-batches (list bb))))))
        (when (and (> rem-on 0) (pair? cliff-lip-dirs))
          (define ln (exact->inexact (length cliff-lip-dirs)))
          (define raw-lx (fl/ (for/fold ([s 0.0]) ([d (in-list cliff-lip-dirs)]) (fl+ s (to-fl (spell-directive-target-x d) b-cx))) ln))
          (define raw-ly (fl/ (for/fold ([s 0.0]) ([d (in-list cliff-lip-dirs)]) (fl+ s (to-fl (spell-directive-target-y d) b-cy))) ln))
          (define-values (vlx vly) (clamp-in-vp-xy raw-lx raw-ly))
          (define base-ltags (map spell-directive-caster-tag cliff-lip-dirs))
          ;; Pad trailing lip-advance cohort to >=4 with co-moving unacted Stalkers when live-combat>=8 (FP-8b!)
          (define ltags
            (if (or (< eff-live-combat-cnt 8) (>= (length base-ltags) 4))
                base-ltags
                (for/fold ([ts base-ltags]) ([u0 (in-list on-vis-units)])
                  (define ut (uh-tag u0))
                  (if (and (< (length ts) 4)
                           (eq? (uh-sym u0) 'stalker)
                           (not (hash-has-key? p0-haz-acted ut))
                           (not (memv ut ts)))
                      (append ts (list ut))
                      ts))))
          (when (or (< eff-live-combat-cnt 8)
                    (>= (length ltags) 4)
                    (< (count (lambda (u0) (eq? (uh-sym u0) 'stalker)) on-vis-units) 4))
            (define lb (tactical-command-batch sid 'viewport-box #t 'batch-move 'move ltags 0 vlx vly #f))
            (unless (and oledger (batch-redundant-in-ledger? oledger fp lb b-frame))
              (for ([t (in-list ltags)])
                (hash-set! p0-haz-acted t #t)
                (hash-set! global-acted-tags t #t))
              (set! rem-on (max 0 (- rem-on 1)))
              (set! all-batches (append all-batches (list lb)))))))

      ;; 0c-2. W73-L2: Mutalisk Magic-Box 2-Wing Parallel-Offset Spread & Hold-Fire (<=11.5t vs Thor/Archon/Liberator/Mine)
      (when (and (> rem-on 0)
                 (not (eq? sid 'recon-scout))
                 (fairplay-tactical-budget-camera-fixated? budget)
                 (>= (count (lambda (u0)
                              (and (eq? (uh-sym u0) 'mutalisk)
                                   (not (hash-has-key? p0-haz-acted (uh-tag u0)))))
                            on-vis-units)
                     2))
        (define mb-ally-entities
          (append (frame-perception-ally-combat-units fp)
                  (frame-perception-ally-detectors fp)
                  (get-all-ally-bldg-hashes)))
        (define mb-dirs
          (plan-mutalisk-magic-box on-vis-units (get-all-enemy-unit-hashes)
                                   #:exclude-tags (hash-keys p0-haz-acted)
                                   #:ally-entities mb-ally-entities))
        (when (pair? mb-dirs)
          (define hold-dirs
            (filter (lambda (d) (eq? (spell-directive-pattern-name d) 'muta-magicbox-hold-fire)) mb-dirs))
          (define move-dirs
            (filter (lambda (d) (not (eq? (spell-directive-pattern-name d) 'muta-magicbox-hold-fire))) mb-dirs))
          (when (pair? hold-dirs)
            ;; Always lock spread-positioned Mutalisks in p0-haz-acted so Attack-Move never clumps them back onto the Thor!
            (define all-htags (map spell-directive-caster-tag hold-dirs))
            (for ([t (in-list all-htags)])
              (hash-set! p0-haz-acted t #t)
              (hash-set! global-acted-tags t #t))
            (define need-hold-tags
              (filter (lambda (t)
                        (define u0 (fp-ally-unit-by-tag fp t))
                        (and u0 (not (memv 18 (unit-order-ability-ids-micro u0))))) ; physics: SC2 18 HOLD_POSITION
                      all-htags))
            (when (and (> rem-on 0) (pair? need-hold-tags))
              (define hb (tactical-command-batch sid (if (= (length need-hold-tags) 1) 'single-caster 'viewport-box) #t
                                                 'batch-hold 'hold-position need-hold-tags 0 #f #f #f))
              (set! rem-on (max 0 (- rem-on 1)))
              (set! all-batches (append all-batches (list hb)))))
          (when (and (> rem-on 0)
                     (pair? move-dirs)
                     (>= (- b-frame (hash-ref SQUAD-MUTA-MAGICBOX-TABLE sid -9999)) 8)) ; pro-data: 8f Magic-Box spread cadence
            (define nm (length move-dirs))
            (define mb-wings
              (if (and (>= rem-on 2)
                       (or (and (>= nm 8))
                           (and (< eff-live-combat-cnt 8) (>= nm 2)))) ; pro-data: >=4 per wing when live-combat>=8
                  (let ([kh (quotient nm 2)])
                    (list (take move-dirs kh) (drop move-dirs kh)))
                  (list move-dirs)))
            (when (or (< eff-live-combat-cnt 8) (>= (length (car mb-wings)) 4) (null? hold-dirs))
              (hash-set! SQUAD-MUTA-MAGICBOX-TABLE sid b-frame)
              (for ([w-dirs (in-list mb-wings)] #:when (and (> rem-on 0) (pair? w-dirs)))
                (define wn (exact->inexact (length w-dirs)))
                (define raw-mx (fl/ (for/fold ([s 0.0]) ([d (in-list w-dirs)]) (fl+ s (to-fl (spell-directive-target-x d) b-cx))) wn))
                (define raw-my (fl/ (for/fold ([s 0.0]) ([d (in-list w-dirs)]) (fl+ s (to-fl (spell-directive-target-y d) b-cy))) wn))
                (define-values (vmx vmy) (clamp-in-vp-xy raw-mx raw-my))
                (define mtags (map spell-directive-caster-tag w-dirs))
                (for ([t (in-list mtags)])
                  (hash-set! p0-haz-acted t #t)
                  (hash-set! global-acted-tags t #t))
                (define mb (tactical-command-batch sid 'viewport-box #t 'batch-move 'move mtags 0 vmx vmy #f))
                (set! rem-on (max 0 (- rem-on 1)))
                (set! all-batches (append all-batches (list mb))))))))

      ;; 0c-3. W73-L2: Liberator Leapfrogging (unsiege/advance at most ceil(N/2) per cycle so >= 1 Defender Zone stays active!)
      (when (and (> rem-on 0)
                 (memq (squad-view-state sv) '(commit stage))
                 (fairplay-tactical-budget-camera-fixated? budget))
        (define lib-ags
          (filter (lambda (u0)
                    (and (eq? (uh-sym u0) 'liberator-ag)
                         (not (hash-has-key? p0-haz-acted (uh-tag u0)))))
                  on-vis-units))
        (define lib-aas
          (filter (lambda (u0)
                    (and (eq? (uh-sym u0) 'liberator)
                         (not (hash-has-key? p0-haz-acted (uh-tag u0)))))
                  on-vis-units))
        (define n-libs (+ (length lib-ags) (length lib-aas)))
        (when (and (>= n-libs 2) (>= (length lib-ags) 1))
          (define eg-lib (frame-perception-enemy-all-grid fp))
          (define push-pt (or sq-push-xy fallback-main-push-xy (cons SC2-DEFAULT-ENEMY-BASE-X SC2-DEFAULT-ENEMY-BASE-Y)))
          (define ptx (to-fl (car push-pt) b-cx))
          (define pty (to-fl (cdr push-pt) b-cy))
          (define idle-ags
            (filter (lambda (lu)
                      (define-values (lux luy) (uh-xy lu b-cx b-cy))
                      (not (for/or ([ee (in-list (fp-grid-query-radius eg-lib lux luy 12.5))]) ; physics: 12.5t active Defender Zone ground contact
                             (and (not (fp-entry-air? ee))
                                  (not (fp-entry-bldg? ee))))))
                    lib-ags))
          (when (pair? idle-ags)
            ;; At most ceil(N/2) -- strictly capped at <= N-1 -- may be mobile/unsieging so >= 1 Defender Zone stays active!
            (define max-mobile-libs (min (- n-libs 1) (quotient (+ n-libs 1) 2)))
            (define avail-unsiege (max 0 (- max-mobile-libs (length lib-aas))))
            (define rear-first-ags
              (sort idle-ags
                    (lambda (a b)
                      (define-values (ax0 ay0) (uh-xy a ptx pty))
                      (define-values (bx0 by0) (uh-xy b ptx pty))
                      (fl> (dist2d ax0 ay0 ptx pty) (dist2d bx0 by0 ptx pty)))))
            (define can-cycle?
              (and (> avail-unsiege 0)
                   (>= (- b-frame (hash-ref SQUAD-LIB-LEAPFROG-TABLE sid -9999)) 28))) ; pro-data: 28f Liberator leapfrog cycle
            (define unsiege-ags
              (if can-cycle?
                  (take rear-first-ags (min avail-unsiege (length rear-first-ags)))
                  '()))
            (define unsiege-set (for/hasheqv ([u0 (in-list unsiege-ags)]) (values (uh-tag u0) #t)))
            ;; Lock >= 1 forward anchor liberator-ag in p0-haz-acted so squad-abilities.rkt:4505 NEVER unsieges all Liberators!
            (for ([lu (in-list lib-ags)])
              (define lt (uh-tag lu))
              (unless (hash-has-key? unsiege-set lt)
                (hash-set! p0-haz-acted lt #t)
                (hash-set! global-acted-tags lt #t)))
            (when (pair? unsiege-ags)
              (define utags (map uh-tag unsiege-ags))
              (hash-set! SQUAD-LIB-LEAPFROG-TABLE sid b-frame)
              (for ([lt (in-list utags)])
                (hash-set! p0-haz-acted lt #t)
                (hash-set! global-acted-tags lt #t))
              (define ub (tactical-command-batch sid 'viewport-type-click #t
                                                 'batch-ability-no-target 'morph-liberator-aa
                                                 utags 0 #f #f #f))
              (set! rem-on (max 0 (- rem-on 1)))
              (set! all-batches (append all-batches (list ub)))))))

      (define no-local-hazards?
        (and (null? p0-haz-batches)
             (null? (extract-live-hazards fp (squad-view-centroid-x sv) (squad-view-centroid-y sv) effects
                                          #:units on-vis-units))))
      (define on-ready-tempest-focus?
        (let ([rdy-tps (filter (lambda (u0)
                                 (and (eq? (uh-sym u0) 'tempest)
                                      (fl< (uh-weapon-cooldown-frames u0) TEMPEST-AIR-KITE-MIN-CD-FRAMES)))
                               on-vis-units)])
          (and (>= (length rdy-tps) 2) ; pro-data: >=2 ready Tempests reserve 1 on-screen focus-fire batch
               (for/or ([tu (in-list rdy-tps)])
                 (define-values (tx0 ty0) (uh-xy tu (squad-view-centroid-x sv) (squad-view-centroid-y sv)))
                 (for/or ([ee (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp) tx0 ty0 15.0))]) ; physics: <=15.0t Tempest focus scan
                   (and (> (fp-entry-tag ee) 0)
                        (entry-is-armed-or-tactical-threat? ee)
                        (point-in-budget-viewport? budget (fp-entry-x ee) (fp-entry-y ee))))))))
      ;; Retain >=2 batches for step-onscreen-squad! when vis-units >= 6, unless >=2 Ravagers/casters or urgent Bunker
      (define base-ab-cap
        (min rem-on
             (cond
               [(or (>= on-ravager-contact-cnt 2) ; pro-data: >=2 Ravagers in Bile contact always preserves spell volley budget
                    (and (or (>= ready-caster-cnt 2) ; pro-data: >=2 cast-ready spellcasters boosts spell batch cap
                             onscreen-bunker-urgent?)
                         no-local-hazards?))
                (max 2 (- rem-on 1))]
               [(>= on-vis-cnt 6) ; pro-data: >=6 visible units retains >=2 batches for 2-wing concave/stutter
                (max 1 (- rem-on 2))]
               [else
                (max 1 (- rem-on 1))])))
      (define ab-cap
        (if (and on-ready-tempest-focus? (>= rem-on 2)) ; pro-data: preserve >=1 on-screen batch for ready Tempest focus-fire
            (min base-ab-cap (- rem-on 1))
            base-ab-cap))
      (define-values (ab-batches acted-tags)
        (if (or (eq? sid 'recon-scout)
                (and (<= ab-cap 0) (<= rem-off 0)))
            (let ([cp (make-hasheqv)])
              (for ([(t v) (in-hash p0-haz-acted)] #:when v) (hash-set! cp t #t))
              (values '() cp))
            (step-squad-abilities! ability-st fp sv budget oledger
                                   #:main-worker-raid? main-worker-raid?
                                   #:evacuating-workers evacuating-workers
                                   #:ally-upgrades ally-upgrades
                                   #:effects effects
                                   #:allow-forward-blink? (not suppress-fwd-blink?)
                                   #:push-target-xy (or sq-push-xy fallback-main-push-xy)
                                   #:breach-target-xy breach-target-xy
                                   #:harass-anchor-xy harass-anchors-xy
                                   #:drop-objective drop-objective
                                   #:known-enemy-pts known-e-pts
                                   #:owm-tech-entropy nav-owm-entropy
                                   #:owm-enemy-staleness-sec nav-owm-enemy-staleness-sec
                                   #:max-batches ab-cap
                                   #:max-offscreen-batches rem-off
                                   #:support-tags all-onscreen-aux-tags
                                   #:owner-lookup (lambda (uid) (squad-registry-owner-of reg uid))
                                   #:main-squad-view main-sv
                                   #:prior-acted-tags p0-haz-acted)))
      (for ([(t v) (in-hash p0-haz-acted)] #:when v)
        (hash-set! acted-tags t #t))
      (for ([(t _) (in-hash acted-tags)])
        (hash-set! global-acted-tags t #t))
      (define ab-on-cnt (count tactical-command-batch-requires-viewport? ab-batches))
      (define ab-off-cnt (- (length ab-batches) ab-on-cnt))
      (set! rem-on (max 0 (- rem-on ab-on-cnt)))
      (set! rem-off (max 0 (- rem-off ab-off-cnt)))
      (set! all-batches (append all-batches ab-batches))
      (define m-batches
        (if (> rem-on 0)
            (let ([prim-rem-on
                   (if (and (pair? secondary-colocated-sids) (> rem-on 1))
                       (- rem-on 1) ; governor-param: reserve >=1 on-screen batch for co-located combat squad in same viewport
                       rem-on)])
              (step-onscreen-squad! sq sv fp budget oledger acted-tags effects prim-rem-on total-combat-cnt
                                    #:choke-door-tag choke-door-tag
                                    #:choke-door-xy choke-door-xy
                                    #:ability-st ability-st
                                    #:nat-x eff-nat-x
                                    #:nat-y eff-nat-y
                                    #:home-x eff-home-x
                                    #:home-y eff-home-y
                                    #:neutral-units eff-neutral-units
                                    #:expansion-centers eff-expansion-centers
                                    #:ally-upgrades ally-upgrades
                                    #:known-enemy-pts known-e-pts
                                    #:nav-meta nav-meta
                                    #:main-sv main-sv
                                    #:det-support-tags det-tags
                                    #:owner-lookup (lambda (uid) (squad-registry-owner-of reg uid))
                                    #:skip-live-hazards? #t
                                    #:early-wipe-disengage?
                                    (and (squad-registry? reg)
                                         (let ([vht (squad-registry-visited-sweep-pads reg)])
                                           (or (<= (fairplay-tactical-budget-frame budget)
                                                   (hash-ref vht (cons 'early-wipe-disengage-until sid) -9999))
                                               (and (eq? (squad-view-state sv) 'retreat)
                                                    (eq? (hash-ref vht (cons 'defend-outnumbered-retreat sid) #f) #t)))))))
            '()))
      (for ([mb (in-list m-batches)])
        (for ([mt (in-list (tactical-command-batch-unit-tags mb))])
          (hash-set! global-acted-tags mt #t)))
      (set! rem-on (max 0 (- rem-on (length m-batches))))
      (set! all-batches (append all-batches m-batches))
      (when (and (pair? p0-haz-batches) (null? m-batches))
        (set-squad-record-last-micro-frame! sq (fairplay-tactical-budget-frame budget)))))

  ;; 1a-coloc. Execute co-located friendly combat squads inside the same 24x18 viewport (zero lockout!)
  (for ([sv (in-list squad-views)])
    (define sid (squad-view-id sv))
    (when (and (memq sid secondary-colocated-sids) (> rem-on 0))
      (define sq (hash-ref (squad-registry-squads reg) sid))
      (define c-batches
        (step-onscreen-squad! sq sv fp budget oledger global-acted-tags effects rem-on total-combat-cnt
                              #:choke-door-tag choke-door-tag
                              #:choke-door-xy choke-door-xy
                              #:ability-st ability-st
                              #:nat-x eff-nat-x
                              #:nat-y eff-nat-y
                              #:home-x eff-home-x
                              #:home-y eff-home-y
                              #:neutral-units eff-neutral-units
                              #:expansion-centers eff-expansion-centers
                              #:ally-upgrades ally-upgrades
                              #:known-enemy-pts known-e-pts
                              #:nav-meta nav-meta
                              #:main-sv main-sv
                              #:det-support-tags det-tags
                              #:owner-lookup (lambda (uid) (squad-registry-owner-of reg uid))
                              #:early-wipe-disengage?
                              (and (squad-registry? reg)
                                   (let ([vht (squad-registry-visited-sweep-pads reg)])
                                     (or (<= (fairplay-tactical-budget-frame budget)
                                             (hash-ref vht (cons 'early-wipe-disengage-until (squad-view-id sv)) -9999))
                                         (and (eq? (squad-view-state sv) 'retreat)
                                              (eq? (hash-ref vht (cons 'defend-outnumbered-retreat (squad-view-id sv)) #f) #t)))))))
      (for ([cb (in-list c-batches)])
        (for ([ct (in-list (tactical-command-batch-unit-tags cb))])
          (hash-set! global-acted-tags ct #t)))
      (set! rem-on (- rem-on (length c-batches)))
      (set! all-batches (append all-batches c-batches))))

  ;; 1b. Standalone support/caster/defensive-structure + off-screen Global Hotkey Pass 0d when Pass 1 abilities did not run
  (when (and (or (not active-onscreen-sid)
                 (eq? active-onscreen-sid 'recon-scout)
                 (not (fairplay-tactical-budget-camera-fixated? budget)))
             (or (and (> rem-on 0) (fairplay-tactical-budget-camera-fixated? budget))
                 (> rem-off 0)))
    (define fallback-sv
      (if (and det-view (squad-has-onscreen-unit? fp det-view budget))
          det-view
          (squad-view 'home-defense 'stage '() #f
                      (fairplay-tactical-budget-cam-x budget)
                      (fairplay-tactical-budget-cam-y budget)
                      0.0 #f)))
    (define det-cap
      (if (fairplay-tactical-budget-camera-fixated? budget)
          rem-on
          0))
    (define-values (det-ab-batches det-acted)
      (step-squad-abilities! ability-st fp fallback-sv budget oledger
                             #:main-worker-raid? main-worker-raid?
                             #:evacuating-workers evacuating-workers
                             #:ally-upgrades ally-upgrades
                             #:effects effects
                             #:push-target-xy fallback-main-push-xy
                             #:breach-target-xy breach-target-xy
                             #:harass-anchor-xy harass-anchors-xy
                             #:drop-objective drop-objective
                             #:known-enemy-pts known-e-pts
                             #:owm-tech-entropy nav-owm-entropy
                             #:owm-enemy-staleness-sec nav-owm-enemy-staleness-sec
                             #:max-batches det-cap
                             #:max-offscreen-batches rem-off
                             #:support-tags all-onscreen-aux-tags
                             #:owner-lookup (lambda (uid) (squad-registry-owner-of reg uid))
                             #:main-squad-view main-sv
                             #:prior-acted-tags global-acted-tags))
    ;; W46-OPEN-1: Defensively strip any tag already commanded in Pass 1 / Pass 1a-coloc so same-tick collisions are impossible!
    (define safe-det-ab-batches
      (reverse
       (for/fold ([acc '()]) ([b (in-list det-ab-batches)])
         (define rem-tags
           (filter (lambda (t) (not (hash-has-key? global-acted-tags t)))
                   (tactical-command-batch-unit-tags b)))
         (if (pair? rem-tags)
             (cons (struct-copy tactical-command-batch b [unit-tags rem-tags]) acc)
             acc))))
    (for ([b (in-list safe-det-ab-batches)])
      (for ([t (in-list (tactical-command-batch-unit-tags b))])
        (hash-set! global-acted-tags t #t)))
    (for ([(t _) (in-hash det-acted)])
      (hash-set! global-acted-tags t #t))
    (define det-on-cnt (count tactical-command-batch-requires-viewport? safe-det-ab-batches))
    (define det-off-cnt (- (length safe-det-ab-batches) det-on-cnt))
    (set! rem-on (max 0 (- rem-on det-on-cnt)))
    (set! rem-off (max 0 (- rem-off det-off-cnt)))
    (set! all-batches (append all-batches safe-det-ab-batches)))

  ;; 1c. W51-P1-3: On-screen & off-screen bound-CG NoTarget 76 (guardian-shield) guarantee at <=14.0t
  ;; Catches any unacted >=75e Sentry facing ranged enemy combat units within <=14.0t of its allied cohort
  ;; (closing the 11.6..14.0t off-screen/on-screen gap that contributed to 0/10 GS in Wave 49!).
  (when (and (frame-perception? fp)
             (or (> rem-on 0) (> rem-off 0)))
    (define eg-gs (frame-perception-enemy-all-grid fp))
    (define ag-gs (frame-perception-ally-all-grid fp))
    (define mode-ht-gs (and (squad-ability-state? ability-st)
                            (squad-ability-state-mode-last-frame-ht ability-st)))
    (define gs-cam-x (fairplay-tactical-budget-cam-x budget))
    (define gs-cam-y (fairplay-tactical-budget-cam-y budget))
    (define gs-fixated? (fairplay-tactical-budget-camera-fixated? budget))
    (define (unit-has-gs-buff? uh0)
      (and (hash? uh0)
           (let ([bs (hash-ref uh0 'buffs '())])
             (or (and (list? bs) (or (memq 'guardian-shield bs) (memv 18 bs))) ; physics: SC2 buff 18 GuardianShield
                 (and (vector? bs)
                      (for/or ([b (in-vector bs)])
                        (or (eq? b 'guardian-shield) (eqv? b 18))))))))
    (define (ranged-enemy-for-gs? ee)
      (define es (fp-entry-sym ee))
      (define uh (fp-entry-unit ee))
      (and (not (and (hash? uh)
                     (or (eq? (hash-ref uh 'snapshot? #f) #t)
                         (eq? (hash-ref uh 'hallucination? (hash-ref uh 'is-hallucination #f)) #t))))
           (if (fp-entry-bldg? ee)
               (and (memq es '(bunker photon-cannon planetary-fortress auto-turret spine-crawler))
                    (fl>= (uh-progress uh) 0.99) ; physics: completed enemy static defense
                    (not (and (eq? es 'bunker) (eq? (hash-ref uh 'empty? #f) #t))))
               (let ([ep (lookup-sim-unit-profile es)])
                 (or (fl>= (sim-unit-profile-gnd-range ep) 2.0) ; physics: >=2.0t ranged ground attack
                     (fl>= (sim-unit-profile-air-range ep) 2.0)))))) ; physics: >=2.0t ranged air attack
    (define (high-burst-enemy-for-gs? ee)
      (and (ranged-enemy-for-gs? ee)
           (not (not (memq (fp-entry-sym ee)
                           '(cyclone siege-tank siege-tank-sieged immortal colossus
                             thor thor-ap battlecruiser carrier tempest liberator-ag
                             banshee void-ray bunker photon-cannon planetary-fortress
                             auto-turret spine-crawler))))))
    (define (ranged-14t-at? px py)
      (define-values (rc burst?)
        (for/fold ([c 0] [b? #f])
                  ([ee (in-list (fp-grid-query-radius eg-gs px py 14.0))]) ; physics: <=14.0t ranged combat horizon
          (if (ranged-enemy-for-gs? ee)
              (values (+ c 1) (or b? (high-burst-enemy-for-gs? ee)))
              (values c b?))))
      (or (>= rc 2) burst?))
    (for ([ce (in-list (frame-perception-ally-spellcasters fp))]
          #:when (or (> rem-on 0) (> rem-off 0)))
      (define su (if (fp-entry? ce) (fp-entry-unit ce) ce))
      (define cid (if (hash? su) (uh-tag su) 0))
      (when (and (> cid 0)
                 (eq? (uh-sym su) 'sentry)
                 (not (eq? (hash-ref su 'hallucination? (hash-ref su 'is-hallucination #f)) #t))
                 (not (hash-has-key? global-acted-tags cid))
                 (fl>= (to-fl (hash-ref su 'energy 0.0) 0.0) 75.0) ; physics: 75.0e Guardian Shield energy cost
                 (not (unit-has-gs-buff? su))
                 (or (not mode-ht-gs)
                     (>= (- b-frame (hash-ref mode-ht-gs (cons cid 'offscreen-gs-try) -9999)) 48))) ; pro-data: 48f GS retry debounce
        (define osid (or (and (squad-registry? reg) (squad-registry-owner-of reg cid)) 'main-army))
        (unless (eq? osid 'recon-scout)
          (define-values (sx0 sy0) (uh-xy su gs-cam-x gs-cam-y))
          (define gs-on-vp? (and gs-fixated? (point-in-budget-viewport? budget sx0 sy0)))
          (when (and (if gs-on-vp? (> rem-on 0) (> rem-off 0))
                     (not (for/or ([eff (in-list effects)] #:when (hash? eff))
                            (and (eq? (or (hash-ref eff 'type #f) (hash-ref eff 'sym 'unknown)) 'guardian-shield)
                                 (fl<= (dist2d sx0 sy0 (to-fl (hash-ref eff 'x sx0) sx0) (to-fl (hash-ref eff 'y sy0) sy0)) 7.5)))) ; physics: 7.5t GS bubble overlap guard
                     (not (fp-grid-ormap-within ag-gs sx0 sy0 4.2 ; physics: 4.5t active friendly GS overlap
                                                (lambda (ae _d2) (unit-has-gs-buff? (fp-entry-unit ae)))
                                                #:include-bldgs? #f)))
            (define nearby-allies
              (filter (lambda (ae)
                        (and (not (= (fp-entry-tag ae) cid))
                             (not (fp-entry-bldg? ae))
                             (fp-entry-combat? ae)
                             (not (memq (fp-entry-sym ae) '(observer observer-siege-mode overseer overseer-siege-mode)))))
                      (fp-grid-query-radius ag-gs sx0 sy0 5.0))) ; physics: 5.0t combat allies entering 4.5t GS aura
            (when (and (pair? nearby-allies)
                       (or (ranged-14t-at? sx0 sy0)
                           (for/or ([ae (in-list nearby-allies)])
                             (ranged-14t-at? (fp-entry-x ae) (fp-entry-y ae)))))
              (define gs-batch
                (if gs-on-vp?
                    (tactical-command-batch osid 'single-caster #t
                                            'batch-ability-no-target 'guardian-shield
                                            (list cid) 0 #f #f #f)
                    (tactical-command-batch osid 'control-group #f
                                            'batch-ability-no-target 'guardian-shield
                                            (list cid) 0 #f #f #f)))
              (unless (and oledger (batch-redundant-in-ledger? oledger fp gs-batch b-frame))
                (hash-set! global-acted-tags cid #t)
                (when mode-ht-gs (hash-set! mode-ht-gs (cons cid 'offscreen-gs-try) b-frame))
                (if gs-on-vp?
                    (set! rem-on (max 0 (- rem-on 1)))
                    (set! rem-off (max 0 (- rem-off 1))))
                (set! all-batches (append all-batches (list gs-batch))))))))))

  ;; A squad can be on camera at the secondary fight while the guards
  ;; at its assigned mineral line never get a turn. Reopen just the idle
  ;; defenders there through the ordinary minimap path.
  (define (off-camera-breach sv)
    (and (eq? (squad-view-id sv) 'home-defense)
         (eq? (squad-view-state sv) 'commit)
         breach-target-xy (not leave-front?)
         (let ([secondary (hash-ref nav-meta 'secondary-raiders #f)]
               [x (car breach-target-xy)] [y (cdr breach-target-xy)])
           (and secondary (not (point-in-budget-viewport? budget x y))
                (fp-grid-nearest
                 (frame-perception-enemy-all-grid fp) x y
                 6.0 ; physics: mineral line around the assigned intercept
                 #:include-bldgs? #f
                 #:pred (lambda (e)
                          (and (fp-entry-combat? e) (live-weapon-contact? e)
                               (not (hash-ref secondary (fp-entry-tag e) #f)))))))))
  (define (idle-guard? tag target)
    (define u (fp-ally-unit-by-tag fp tag))
    (and u (not (unit-busy-in-fp? fp tag))
         (not (memq (uh-sym u) '(scv drone probe)))
         (let-values ([(x y) (uh-xy u eff-home-x eff-home-y)])
           (and (not (point-in-budget-viewport? budget x y))
                (fl<= (dist2d x y (fp-entry-x target) (fp-entry-y target))
                      9.0) ; physics: local engagement radius
                (can-unit-attack-entry? u target x y)))))

  ;; 2. Execute off-camera combat squads via control groups and the minimap.
  (for ([sv (in-list squad-views)])
    (define sid (squad-view-id sv))
    (define sq (and (squad-registry? reg) (hash-ref (squad-registry-squads reg) sid #f)))
    (define visible? (memq sid colocated-onscreen-sids))
    (define remote (and visible? (positive? rem-off) (off-camera-breach sv)))
    (when (and sq (not (eq? sid 'detectors-support)) (> rem-off 0)
               ;; A camera change between the two clicks must not drop the
               ;; queued leg. Keep the normal minimap budget and acted tags.
               (or (not visible?) remote
                   (pending-raid? sq sv fp nav-meta (squad-view-unit-tags sv) b-frame)))
      (define last-eval-f (hash-ref SQUAD-OFFSCREEN-MARCH-EVAL-TABLE sq -9999))
      (define elapsed-eval (- b-frame last-eval-f))
      (define offscreen-contact-within-24t?
        (and (frame-perception? fp)
             (fp-grid-nearest (frame-perception-enemy-all-grid fp)
                              (squad-view-centroid-x sv)
                              (squad-view-centroid-y sv)
                              24.0) ; physics: <=24.0t contact radius bypasses 4f off-screen march poll throttle
             #t))
      (when (or (< elapsed-eval 0)
                (>= elapsed-eval 4) ; governor-param: 4f off-screen non-contact march poll cadence
                (eq? (squad-view-state sv) 'retreat) ; physics: urgent off-screen retreat wakes immediately
                (hash-has-key? SQUAD-SHIFT-QUEUE-ROUTE-TABLE sq) ; pro-data: follow-up shift-queue waypoint wake
                (> (squad-record-state-entered-frame sq) last-eval-f)
                offscreen-contact-within-24t?)
        (hash-set! SQUAD-OFFSCREEN-MARCH-EVAL-TABLE sq b-frame)
        (define unacted-tags
          (filter (lambda (t) (and (not (hash-has-key? global-acted-tags t))
                                   (or (not remote) (idle-guard? t remote))))
                  (squad-view-unit-tags sv)))
        (when (pair? unacted-tags)
          (define planned
            (step-offscreen-squad! sq (struct-copy squad-view sv [unit-tags unacted-tags])
                                   fp budget oledger rem-off total-combat-cnt
                                   #:ally-upgrades ally-upgrades
                                   #:choke-door-tag choke-door-tag
                                   #:ability-st ability-st
                                   #:nat-x eff-nat-x
                                   #:nat-y eff-nat-y
                                   #:home-x eff-home-x
                                   #:home-y eff-home-y
                                   #:all-squad-tags (squad-view-unit-tags sv)
                                   #:nav-meta nav-meta
                                   #:main-sv main-sv
                                   #:leave-front? (and leave-front? (eq? sid 'home-defense))
                                   #:early-wipe-disengage?
                                   (and (squad-registry? reg)
                                        (let ([vht (squad-registry-visited-sweep-pads reg)])
                                          (or (<= b-frame
                                                  (hash-ref vht (cons 'early-wipe-disengage-until sid) -9999))
                                              (and (eq? (squad-view-state sv) 'retreat)
                                                   (eq? (hash-ref vht (cons 'defend-outnumbered-retreat sid) #f) #t)))))))
          (define off-b
            (if remote
                (for/list ([b (in-list planned)])
                  (struct-copy tactical-command-batch b [selection-mode 'control-group-support]))
                planned))
          (for ([ob (in-list off-b)])
            (for ([ot (in-list (tactical-command-batch-unit-tags ob))])
              (hash-set! global-acted-tags ot #t)))
          (set! rem-off (- rem-off (length off-b)))
          (set! all-batches (append all-batches off-b))))))

  ;; Give each assigned Observer its own move. A confirmed destination
  ;; releases the next click for another patrol, including off camera.
  (for ([patrol (in-list patrols)])
    (define tag (car patrol))
    (define dest (cdr patrol))
    (define u (and fp (fp-ally-unit-by-tag fp tag)))
    (when (and u (eq? (uh-sym u) 'observer)
               (eq? (squad-registry-owner-of reg tag) 'home-defense)
               (not (hash-has-key? global-acted-tags tag)))
      (send-observer! 'home-defense tag u dest #f)))

  ;; 2b. Observer AA-Safe 3.5t Rear Pocket & +2.0t Stealth-Reveal Guard (clamped strictly outside AA_range + 1.75t)
  ;; Runs right before step-detector-support-tether! across all states ('stage/'commit/'retreat) when enemy ranged AA
  ;; or unrevealed stealth is within 13.0t, leaving peacetime 0-AA 3.0t deadband untouched.
  (when (and det-view (frame-perception? fp) (or (> rem-on 0) (> rem-off 0)))
    (define parent-sid (or (squad-view-tether-squad-id det-view) 'main-army))
    (define parent-sv
      (or (for/or ([sv (in-list squad-views)])
            (and (eq? (squad-view-id sv) parent-sid)
                 (pair? (squad-view-unit-tags sv))
                 sv))
          main-sv
          (for/or ([sv (in-list squad-views)])
            (and (eq? (squad-view-id sv) 'home-defense)
                 (pair? (squad-view-unit-tags sv))
                 sv))))
    (when parent-sv
      (define pcx (squad-view-centroid-x parent-sv))
      (define pcy (squad-view-centroid-y parent-sv))
      (define parent-sq (and (squad-registry? reg) (hash-ref (squad-registry-squads reg) (squad-view-id parent-sv) #f)))
      (define pox (if parent-sq (squad-record-objective-x parent-sq) SC2-DEFAULT-ENEMY-BASE-X))
      (define poy (if parent-sq (squad-record-objective-y parent-sq) SC2-DEFAULT-ENEMY-BASE-Y))
      (define pdx (fl- pox pcx))
      (define pdy (fl- poy pcy))
      (define pdd (flmax 1.0 (flsqrt (fl+ (fl* pdx pdx) (fl* pdy pdy)))))
      (define pfux (fl/ pdx pdd))
      (define pfuy (fl/ pdy pdd))
      (define fixated-obs? (fairplay-tactical-budget-camera-fixated? budget))
      (for ([dtag (in-list (squad-view-unit-tags det-view))]
            #:when (and (not (hash-has-key? global-acted-tags dtag))
                        (or (> rem-on 0) (> rem-off 0))))
        (define du (fp-ally-unit-by-tag fp dtag))
        (when (and (hash? du) (eq? (uh-sym du) 'observer))
          (define-values (ox0 oy0) (uh-xy du pcx pcy))
          (when (fl<= (dist2d ox0 oy0 pcx pcy) 24.0) ; physics: <=24.0t escorting Observer attached to frontline cohort
            (define pvec (compute-observer-aa-safe-pocket-pt fp du pcx pcy pfux pfuy))
            (when (and pvec (vector-ref pvec 3))
              (define otx (vector-ref pvec 0))
              (define oty (vector-ref pvec 1))
              (define on-vp?
                (and fixated-obs?
                     (point-in-budget-viewport? budget ox0 oy0)
                     (point-in-budget-viewport? budget otx oty)))
              (cond
                [(and on-vp? (> rem-on 0))
                 (define ob (tactical-command-batch 'detectors-support 'single-caster #t
                                                    'batch-move 'move (list dtag) 0 otx oty #f))
                 (unless (and oledger (batch-redundant-in-ledger? oledger fp ob b-frame))
                   (hash-set! global-acted-tags dtag #t)
                   (set! rem-on (max 0 (- rem-on 1)))
                   (set! all-batches (append all-batches (list ob))))]
                [(> rem-off 0)
                 (define qox (order-coordinate otx))
                 (define qoy (order-coordinate oty))
                 (when (fl>= (dist2d ox0 oy0 qox qoy) 1.5) ; physics: >=1.5t quantized off-screen pocket shift
                   (define ob (tactical-command-batch 'detectors-support 'control-group #f
                                                      'batch-move 'move (list dtag) 0 qox qoy #f))
                   (unless (and oledger (batch-redundant-in-ledger? oledger fp ob b-frame))
                     (hash-set! global-acted-tags dtag #t)
                     (set! rem-off (max 0 (- rem-off 1)))
                     (set! all-batches (append all-batches (list ob)))))])))))))

  ;; 3. Detector & Support Tether (skipping any support units that already cast a spell/drop above)
  (when (and det-view (or (> rem-on 0) (> rem-off 0)))
    (define sub-budget
      (struct-copy fairplay-tactical-budget budget
                   [max-onscreen-batches rem-on]
                   [max-offscreen-batches rem-off]))
    (define det-batches
      (step-detector-support-tether! ability-st fp det-view squad-views
                                     (squad-registry-tether-map reg)
                                     sub-budget oledger
                                     #:acted-tags global-acted-tags))
    (for ([db (in-list det-batches)])
      (for ([dt (in-list (tactical-command-batch-unit-tags db))])
        (hash-set! global-acted-tags dt #t)))
    (set! all-batches (append all-batches det-batches)))

  ;; 4. W49-OPEN-3: Guaranteed-progress winning-endgame sweep safety net (#5186446)
  ;; If orders=0 would otherwise be emitted while enemy-visible==0 and winning-endgame-sweep-active? is #t,
  ;; issue ONE clean batched batch-attack-pos to the next unvisited sweep waypoint (respecting 45f cadence & FP8!).
  (when (and (null? all-batches)
             (hash? nav-meta)
             (eq? (hash-ref nav-meta 'winning-endgame-sweep-active? #f) #t)
             (frame-perception? fp))
    (define eg-ws (frame-perception-enemy-all-grid fp))
    (define ev-ws (spatial-grid-entries eg-ws))
    (define any-vis-e-ws?
      (for/or ([i (in-range (spatial-grid-count eg-ws))])
        (define ee (vector-ref ev-ws i))
        (define es (fp-entry-sym ee))
        (define uh (fp-entry-unit ee))
        (and (not (hash-ref MICRO-ENDGAME-NOISE-SYMS es #f))
             (not (entry-is-creep-tumor? ee))
             (not (and (hash? uh)
                       (or (eq? (hash-ref uh 'snapshot? #f) #t)
                           (eqv? (hash-ref uh 'display-type 1) 2))))))) ; physics: 2 = DisplayType.Snapshot
    (unless any-vis-e-ws?
      (for ([sv (in-list squad-views)]
            #:when (and (null? all-batches)
                        (memq (squad-view-id sv) '(main-army harass-prong-a))
                        (eq? (squad-view-state sv) 'commit)))
        (define sid (squad-view-id sv))
        (define sq (hash-ref (squad-registry-squads reg) sid #f))
        (when (and sq
                   (>= (- b-frame (squad-record-last-offscreen-frame sq))
                       OFFSCREEN-SQUAD-CADENCE-FRAMES))
          (define sweep-tags
            (filter (lambda (t)
                      (define u (fp-ally-unit-by-tag fp t))
                      (and u
                           (not (hash-has-key? global-acted-tags t))
                           (not (mobile-move-excluded-unit? u))
                           (not (immobile-rooted-siege-unit? u))
                           (not (unarmed-caster? u))
                           (not (eq? (uh-sym u) 'high-templar))))
                    (squad-view-unit-tags sv)))
          (when (pair? sweep-tags)
            (define qx (order-coordinate (squad-record-objective-x sq)))
            (define qy (order-coordinate (squad-record-objective-y sq)))
            (define moved-wp?
              (fl>= (dist2d qx qy
                            (squad-record-last-offscreen-x sq)
                            (squad-record-last-offscreen-y sq))
                    OFFSCREEN-MINIMAP-GRID-TILES))
            (define any-idle?
              (for/or ([t (in-list sweep-tags)])
                (not (unit-busy-in-fp? fp t))))
            (when (or moved-wp? any-idle?)
              (define sb (tactical-command-batch sid 'control-group #f 'batch-attack-pos 'attack sweep-tags 0 qx qy #f))
              (unless (batch-redundant-in-ledger? oledger fp sb b-frame)
                (reserve-click! sq b-frame sb)
                (set! all-batches (list sb)))))))))

  ;; Use the registry's threatened bases, in priority order. A control
  ;; group can span two occupied mineral lines. Once a line clears, its
  ;; guards can reinforce the other one again.
  (define lines (if (hash? nav-meta) (hash-ref nav-meta 'breached-mineral-lines '()) '()))
  (define line-guards (make-hasheqv))
  (when (and (pair? lines) (pair? (cdr lines)))
    (for ([line (in-list lines)])
      (define x (car line))
      (define y (cdr line))
      (define raid
        (fp-grid-nearest (frame-perception-enemy-all-grid fp) x y
                         11.0 ; physics: registry mineral-line breach zone
                         #:include-bldgs? #f
                         #:pred (lambda (e) (and (fp-entry-combat? e) (live-weapon-contact? e)))))
      (when raid
        (fp-grid-for-each-within
         (frame-perception-ally-all-grid fp) x y
         9.0 ; physics: guard within local engagement radius of the hall
         (lambda (e _)
           (when (and (not (fp-entry-true-worker? e))
                      (can-unit-attack-entry? (fp-entry-unit e) raid (fp-entry-x e) (fp-entry-y e)))
             (hash-set! line-guards (fp-entry-tag e) raid)))
         #:include-bldgs? #f))))

  ;; Both camera paths can produce a mixed minimap attack. Keep miners
  ;; at their own melee contact and guards at their own live breach.
  (define (split-defense b)
    (define tags (tactical-command-batch-unit-tags b))
    (cond
      [(and (eq? (tactical-command-batch-squad-id b) 'home-defense)
            (eq? (tactical-command-batch-kind b) 'batch-attack-pos)
            (or (global-tactical-budget? budget)
                (not (tactical-command-batch-requires-viewport? b)))
            (pair? tags) (pair? (cdr tags)))
       (define tx (tactical-command-batch-target-x b))
       (define ty (tactical-command-batch-target-y b))
       (define-values (miners army)
         (partition (lambda (t) (memq (uh-sym (fp-ally-unit-by-tag fp t)) '(scv probe drone))) tags))
       ;; A map-wide selection can contain both the workers at a secondary
       ;; contact and reinforcements already travelling to the primary one.
       ;; Keep those reinforcements on the registry assignment.
       (define primary
         (and (global-tactical-budget? budget) breach-target-xy
              (pair? army) (pair? miners) (pair? lines) (pair? (cdr lines))
              (local-worker-contact fp miners (car breach-target-xy) (cdr breach-target-xy))
              breach-target-xy))
       (define local (and (pair? army) (local-worker-contact fp miners tx ty)))
       (define groups (make-hash))
       (define points '())
       (define (reserve! tag x y)
         (define pt (cons (order-coordinate x) (order-coordinate y)))
         (unless (hash-has-key? groups pt) (set! points (cons pt points)))
         (hash-update! groups pt (lambda (ts) (cons tag ts)) '()))
       (define primary-tags
         (for/list ([tag (in-list tags)]
                    #:unless
                    (let ([raid (hash-ref line-guards tag #f)])
                      (cond
                        [(and raid (fl> (dist2d tx ty (fp-entry-x raid) (fp-entry-y raid))
                                        12.0)) ; physics: separate mineral-line contacts
                         (reserve! tag (fp-entry-x raid) (fp-entry-y raid)) #t]
                        [(and primary (not raid) (memv tag army)
                              (fl> (dist2d tx ty (car primary) (cdr primary))
                                   SC2-BASE-RESOURCE-RADIUS))
                         (reserve! tag (car primary) (cdr primary)) #t]
                        [(and local (memq (uh-sym (fp-ally-unit-by-tag fp tag)) '(scv probe drone)))
                         (reserve! tag (car local) (cdr local)) #t]
                        [else #f])))
           tag))
       (cond
         [(null? points) (list b)]
         [else
          (define out
            (if (pair? primary-tags)
                (list (struct-copy tactical-command-batch b [unit-tags primary-tags])) '()))
          (for ([point (in-list (reverse points))]
                #:break (and (pair? out) (not (positive? (if (global-tactical-budget? budget) rem-on rem-off)))))
            (define hold
              (struct-copy tactical-command-batch b
                           [unit-tags (reverse (hash-ref groups point))]
                           [selection-mode (cond [(global-tactical-budget? budget) 'viewport-box]
                                                 [(pair? out) 'control-group-support]
                                                 [else 'control-group])]
                           [target-x (car point)] [target-y (cdr point)]))
            (unless (batch-redundant-in-ledger? oledger fp hold b-frame)
              (when (pair? out)
                (if (global-tactical-budget? budget)
                    (set! rem-on (sub1 rem-on))
                    (set! rem-off (sub1 rem-off))))
              (set! out (cons hold out))))
          (reverse out)])]
      [else (list b)]))
  ;; Recheck the final point after escort selection, splitting and rounding.
  (define (screen-observers b)
    (define tags (tactical-command-batch-unit-tags b))
    (define kind (tactical-command-batch-kind b))
    (define (keep? t)
      (define f (hash-ref flights t #f))
      (case kind
        [(batch-move)
         (not (observer-crossing f (tactical-command-batch-target-x b)
                                  (tactical-command-batch-target-y b)))]
        [(batch-attack-pos batch-attack-unit)
         (define u (and fp (fp-ally-unit-by-tag fp t)))
         (not (and u (memq (uh-sym u) MOBILE-DETECTOR-COVER-SYMS)))]
        [else #t]))
    (define kept (filter keep? tags))
    (cond [(null? kept) #f]
          [(equal? kept tags) b]
          [else (struct-copy tactical-command-batch b [unit-tags kept])]))
  (define batches
    (let ([bs (append-map split-defense all-batches)])
      (if (and fp (pair? (frame-perception-ally-detectors fp)))
          (filter-map screen-observers bs) bs)))
  (sanitize-disjoint-squad-batches reg
    (if flight-routes (screen-transport-routes fp flight-routes batches) batches)))

;; Permanent final O(N) disjoint-owner & duplicate-tag safety net before returning
;; tactical command batches to `assert-disjoint-squad-commands!`.
;; Deduplicates any duplicate tag across batches and verifies `(squad-registry-owner-of reg t) == sid`,
;; logging `[TACTICS_DISJOINT_DROP]` to stderr if ever triggered and dropping only invalid tags/empty batches
;; while passing clean batches through untouched.
(define (sanitize-disjoint-squad-batches reg batches)
  (cond
    [(null? batches) '()]
    [else
     (define seen (make-hasheqv))
     (define out-rev
       (for/fold ([acc '()]) ([b (in-list batches)])
         (cond
           [(not (tactical-command-batch? b))
            (eprintf "[TACTICS_DISJOINT_DROP] non-batch element dropped: ~v\n" b)
            acc]
           [else
            (define sid (tactical-command-batch-squad-id b))
            (define raw-tags (tactical-command-batch-unit-tags b))
            (define ab-sym (tactical-command-batch-ability-sym b))
            (define dropped? #f)
            (define clean-rev
              (for/fold ([tacc '()]) ([t (in-list raw-tags)])
                (define valid-tag? (exact-positive-integer? t))
                (define owner (and valid-tag?
                                   (squad-registry? reg)
                                   (squad-registry-owner-of reg t)))
                (cond
                  [(not valid-tag?)
                   (set! dropped? #t)
                   (eprintf "[TACTICS_DISJOINT_DROP] squad=~a invalid-tag=~v\n" sid t)
                   tacc]
                  [(and owner (not (eq? owner sid)))
                   (set! dropped? #t)
                   (eprintf "[TACTICS_DISJOINT_DROP] squad=~a cross-owner tag=~a owner=~a\n" sid t owner)
                   tacc]
                  [(hash-has-key? seen t)
                   (set! dropped? #t)
                   (eprintf "[TACTICS_DISJOINT_DROP] squad=~a duplicate-tag=~a prev-squad=~a\n"
                            sid t (hash-ref seen t))
                   tacc]
                  [else
                   (hash-set! seen t sid)
                   (cons t tacc)])))
            (define clean-tags (reverse clean-rev))
            (cond
              [(null? clean-tags)
               (when (null? raw-tags)
                 (eprintf "[TACTICS_DISJOINT_DROP] squad=~a empty-batch\n" sid))
               acc]
              [(and (eq? ab-sym 'archon-warp) (not (= (length clean-tags) 2)))
               (for ([t (in-list clean-tags)])
                 (hash-remove! seen t))
               (eprintf "[TACTICS_DISJOINT_DROP] squad=~a archon-warp-incomplete tags=~a\n"
                        sid (length clean-tags))
               acc]
              [dropped?
               (cons (struct-copy tactical-command-batch b [unit-tags clean-tags]) acc)]
              [else
               (cons b acc)])])))
     (reverse out-rev)]))
