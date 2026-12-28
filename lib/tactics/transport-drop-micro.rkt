#lang typed/racket/base

;; =============================================================================
;; `lib/tactics/transport-drop-micro.rkt`
;; Empirical Pro-Calibrated Transport Save-Pickup, Safe/Moving Drop &
;; WarpPrism Phasing Micro Module (Typed Racket):
;;
;;   1. Combat Save-Pickup (`'medivac` 54, `'warp-prism` 81/136,
;;      `'overlord-transport` 893):
;;      Rescues high-value bruised units (`< 0.42` HP+shield ratio, or `< 0.55`
;;      with `>= 2` attackers in range), `!nova-ready` Disruptors within `9.0`
;;      of enemies, and units in Nova/Bile/Storm/Cloud danger zones; honors
;;      `5.0`-tile WarpPrism vs `1.5`-tile Medivac/Dropperlord pickup range and
;;      tracks per-passenger `pickup-frame`.
;;   2. Safe Rear-Offset Drop & Moving Self-Drop (`#115`):
;;      Supports safe `[3.5..5.0]`-tile rear-offset drops outside AoE zones AND
;;      self-targeted moving drops (`'transport-drop-moving` targeting transport's
;;      own `tag`, including Medivac `Boost -> Unload` `16f-36f` cadence) once
;;      carry dwell `>= 18f` (0.8s), plus a `672f` (30s) stuck-cargo ceiling and
;;      `< 25%` emergency dump.
;;   3. `WarpPrism` Phasing (`'morph-warp-prism-phasing` 1528 <-> `1530`):
;;      `140f` (6.25s) min dwell, `208f` (9.3s) target warp cycle, `160f`
;;      re-phase cooldown, immediate unphase on `< 10.0`-tile threat, `< 65%`
;;      HP+shield, army `> 9.0` tiles away, or emergency save-pickup `<= 9.0`.
;;   4. `OverlordTransport` Eligibility (`'morph-overlord-transport` 2708):
;;      `should-morph-overlord-transport?` gated on Lair/Hive readiness,
;;      Roach/Hydra/Lurker/Bane/Queen combat supply `>= 16`, and active `< 2`.
;;
;; Flight safety reads observed debuffs from shared perception.
;; =============================================================================

(require racket/list
         racket/math
         typed/racket/unsafe
         "../sc2-types.rkt"
         (only-in "../perception/frame-perception-typed.rkt"
                  fp-cyclone-lock-active? fp-medivac-boosted? FP-CYCLONE-TETHER-BREAK-RANGE)
         "../sc2-geometry.rkt"
         (except-in "../sc2-game-constants.rkt" aabb-overlaps?))

;; Safe dynamic hash boundary for untyped observation hashes (`sc2-unit` / `hasheq`).
(module dyn-hash-ops racket/base
  (provide dyn-hash-ref
           dyn-hash-has-key?
           dyn-u-raw-type
           dyn-u-raw-tag
           dyn-u-x
           dyn-u-y
           dyn-u-alive-fast)
  (define (dyn-hash-ref h k default)
    (if (hash? h)
        (hash-ref h k (lambda () default))
        default))
  (define (dyn-hash-has-key? h k)
    (and (hash? h) (hash-has-key? h k)))
  (define (dyn-u-raw-type u)
    (if (hash? u)
        (or (hash-ref u 'unit-type #f)
            (hash-ref u 'unit_type #f)
            (hash-ref u 'unit-type-id #f)
            (hash-ref u 'type #f))
        #f))
  (define (dyn-u-raw-tag u)
    (if (hash? u)
        (or (hash-ref u 'tag #f)
            (hash-ref u 'id 0))
        0))
  (define (to-fl v default)
    (cond
      [(flonum? v) (if (< -inf.0 v +inf.0) v default)]
      [(and (real? v) (< -inf.0 v +inf.0)) (exact->inexact v)]
      [else default]))
  (define (dyn-u-x u)
    (if (hash? u) (to-fl (hash-ref u 'x 0.0) 0.0) 0.0))
  (define (dyn-u-y u)
    (if (hash? u) (to-fl (hash-ref u 'y 0.0) 0.0) 0.0))
  (define (dyn-u-alive-fast u)
    (cond
      [(not (hash? u)) 'false]
      [else
       (define hpv (hash-ref u 'hp #f))
       (cond
         [(and (real? hpv) (< 0.0 hpv +inf.0)) 'true]
         [(and (not hpv) (not (hash-has-key? u 'hp)))
          (define hv (hash-ref u 'health #f))
          (cond
            [(and (real? hv) (< 0.0 hv +inf.0)) 'true]
            [(or hv
                 (hash-has-key? u 'health)
                 (hash-has-key? u 'hull-hp)
                 (hash-has-key? u 'shield)
                 (hash-has-key? u 'shields))
             'check-ehp]
            [else 'true])]
         [else 'check-ehp])])))

(unsafe-require/typed (submod "." dyn-hash-ops)
  [dyn-hash-ref (-> Any Any Any Any)]
  [dyn-hash-has-key? (-> Any Any Boolean)]
  [dyn-u-raw-type (-> Any Any)]
  [dyn-u-raw-tag (-> Any Any)]
  [dyn-u-x (-> Any Float)]
  [dyn-u-y (-> Any Float)]
  [dyn-u-alive-fast (-> Any Symbol)])

(provide
 ;; Canonical Unit Type & Ability Constants
 MEDIVAC-UNIT-TYPE-ID
 WARP-PRISM-UNIT-TYPE-ID
 WARP-PRISM-PHASING-UNIT-TYPE-ID
 OVERLORD-TRANSPORT-UNIT-TYPE-ID
 LOAD-TRANSPORT-ABILITY-ID
 UNLOAD-ALL-AT-ABILITY-ID
 MEDIVAC-UNLOAD-ALL-AT-ABILITY-ID
 WARP-PRISM-UNLOAD-ALL-AT-ABILITY-ID
 OVERLORD-UNLOAD-ALL-AT-ABILITY-ID
 MEDIVAC-BOOST-ABILITY-ID
 MORPH-WARP-PRISM-PHASING-ABILITY-ID
 MORPH-WARP-PRISM-TRANSPORT-ABILITY-ID
 MORPH-OVERLORD-TRANSPORT-ABILITY-ID
 TRANSPORT-MAX-CARGO-CAPACITY

 ;; Pro-Calibrated Thresholds & Dwell Constants
 TRANSPORT-SAVE-SEARCH-RADIUS
 WARP-PRISM-PICKUP-RANGE
 STANDARD-TRANSPORT-PICKUP-RANGE
 SAVE-BRUISED-HP-RATIO
 SAVE-UNDER-FIRE-HP-RATIO
 SAVE-CRITICAL-BIO-HP-RATIO
 SAVE-CRITICAL-BIO-FOCUS-FIRE-HP-RATIO
 SAVE-HIGH-VALUE-SYMS
 SAFE-DROP-REAR-OFFSET-MIN
 SAFE-DROP-REAR-OFFSET-MAX
 STATIC-AA-AVOID-RADIUS
 ACTIVE-FIGHT-HEALTHY-CARGO-MAX-HOLD-FRAMES
 MIN-CARRY-DWELL-FRAMES
 MEDIVAC-BOOST-UNLOAD-MIN-FRAMES
 MEDIVAC-BOOST-UNLOAD-MAX-FRAMES
 STUCK-CARGO-CEILING-FRAMES
 EMERGENCY-DUMP-HP-RATIO
 WARP-PRISM-MIN-PHASING-DWELL-FRAMES
 WARP-PRISM-TARGET-WARP-CYCLE-FRAMES
 WARP-PRISM-REPHASE-COOLDOWN-FRAMES
 WARP-PRISM-THREAT-UNPHASE-RADIUS
 WARP-PRISM-UNPHASE-HP-RATIO
 WARP-PRISM-ARMY-LEASH-RADIUS
 DROPPERLORD-MIN-COMBAT-SUPPLY
 DROPPERLORD-MAX-ACTIVE-COUNT

 ;; Typed Data Structs
 (struct-out transport-unit-input)
 (struct-out danger-zone)
 (struct-out transport-directive)
 transport-emergency-order
 transport-fit-for-pickup?
 transport-can-board?
 make-flight-threat-lookup
 transport-unsafe-route?

 ;; Tracker Management & Accessors
 transport-tracker?
 make-transport-tracker
 TRANSPORT-LOAD-UNLOAD-COOLDOWN-FRAMES
 TRANSPORT-UNLOAD-CHANNEL-LOCK-FRAMES
 WARP-PRISM-MODE-TOGGLE-COOLDOWN-FRAMES
 transport-tracker-record-pickup!
 transport-tracker-record-load!
 transport-tracker-record-unload!
 transport-tracker-load-cooldown
 transport-tracker-unload-cooldown
 transport-unload-channel-locked?
 transport-tracker-record-boost!
 transport-tracker-request-boost!
 transport-tracker-passenger-pickup-frame
 transport-tracker-carry-dwell-frames
 transport-tracker-prism-phase-dwell
 transport-tracker-prism-rephase-cooldown
 sync-transport-tracker!

 ;; Predicates, Danger Detection & Spatial Helpers
 transport-unit-sym?
 transport-unload-ability-id
 transport-unload-ability-sym
 transport-pickup-range
 transport-race-accepts-unit?
 unit-cargo-size
 collect-active-danger-zones
 point-in-danger-zones?
 count-attackers-in-range
 save-pickup-candidate-priority
 compute-safe-rear-drop-point
 compute-safe-raid-drop-waypoint
 overlord-drop-combat-supply
 overlord-transport-eligible?
 should-morph-overlord-transport?

  ;; Single-Transport & Fleet Planners
  evaluate-save-pickup
  evaluate-warp-prism-backswing-juggle
  plan-warp-prism-ht-storm-bus
  evaluate-transport-drop
  evaluate-warp-prism-phasing
  evaluate-transport-micro
  plan-transport-fleet-micro
  plan-overlord-transport-morphs

  ;; Wave 1C Multi-Angle Mini Overlord Drops & Counter-Drop Defense
  MINI-DROP-MAX-ACTIVE-COUNT
  MINI-DROP-CARGO-MIN
  MINI-DROP-CARGO-MAX
  DROP-LOADED-FOCUS-FIRE-BONUS
  COUNTER-DROP-DEFENSE-POWER-MULT
  COUNTER-DROP-MAX-ARMY-PULL-FRACTION
  (struct-out counter-drop-order)
  (struct-out counter-drop-plan)
  plan-multi-angle-mini-overlord-drops
  plan-counter-drop-defense
  counter-drop-plan->sexps

  ;; L59-P2 (`#1481`) 13-Row Pro Drop Profiles, 3-Race Cliff Laddering & Raid Evac/Rotation
  (struct-out drop-profile)
  DROP-PROFILE-TABLE
  lookup-drop-profile
  infer-drop-profile
  plan-cliff-ladder-shuttle
  plan-raid-evac-and-rotate

  ;; S-Expression Orchestrator
  transport-directive->sexp
  step-transport-drop-micro!)

;; =============================================================================
;; Constants (LotV Balance / Empirical `#115` Calibration at 22.4 fps)
;; =============================================================================

;; SC2 Unit Type IDs (`lib/sc2-protobuf-ws.rkt:661,755,813-814`)
(: MEDIVAC-UNIT-TYPE-ID Integer)
(define MEDIVAC-UNIT-TYPE-ID 54)

(: WARP-PRISM-UNIT-TYPE-ID Integer)
(define WARP-PRISM-UNIT-TYPE-ID 81)

(: WARP-PRISM-PHASING-UNIT-TYPE-ID Integer)
(define WARP-PRISM-PHASING-UNIT-TYPE-ID 136)

(: OVERLORD-TRANSPORT-UNIT-TYPE-ID Integer)
(define OVERLORD-TRANSPORT-UNIT-TYPE-ID 893)

;; Canonical Wire Ability IDs (`sc2-typed-commands.rkt:260,352-362,1664,1683-1684`)
(: LOAD-TRANSPORT-ABILITY-ID Integer)
(define LOAD-TRANSPORT-ABILITY-ID 3668)

(: UNLOAD-ALL-AT-ABILITY-ID Integer)
(define UNLOAD-ALL-AT-ABILITY-ID 3669)

(: MEDIVAC-UNLOAD-ALL-AT-ABILITY-ID Integer)
(define MEDIVAC-UNLOAD-ALL-AT-ABILITY-ID 396)

(: WARP-PRISM-UNLOAD-ALL-AT-ABILITY-ID Integer)
(define WARP-PRISM-UNLOAD-ALL-AT-ABILITY-ID 913)

(: OVERLORD-UNLOAD-ALL-AT-ABILITY-ID Integer)
(define OVERLORD-UNLOAD-ALL-AT-ABILITY-ID 1408)

(: MEDIVAC-BOOST-ABILITY-ID Integer)
(define MEDIVAC-BOOST-ABILITY-ID 2116)

(: MORPH-WARP-PRISM-PHASING-ABILITY-ID Integer)
(define MORPH-WARP-PRISM-PHASING-ABILITY-ID 1528)

(: MORPH-WARP-PRISM-TRANSPORT-ABILITY-ID Integer)
(define MORPH-WARP-PRISM-TRANSPORT-ABILITY-ID 1530)

(: MORPH-OVERLORD-TRANSPORT-ABILITY-ID Integer)
(define MORPH-OVERLORD-TRANSPORT-ABILITY-ID 2708)

(: TRANSPORT-MAX-CARGO-CAPACITY Integer)
(define TRANSPORT-MAX-CARGO-CAPACITY 8)

;; Save-Pickup Constants
(: TRANSPORT-SAVE-SEARCH-RADIUS Float)
(define TRANSPORT-SAVE-SEARCH-RADIUS 9.0)

(: WARP-PRISM-PICKUP-RANGE Float)
(define WARP-PRISM-PICKUP-RANGE 5.0)

(: STANDARD-TRANSPORT-PICKUP-RANGE Float)
(define STANDARD-TRANSPORT-PICKUP-RANGE 1.5)

(: SAVE-BRUISED-HP-RATIO Float)
(define SAVE-BRUISED-HP-RATIO 0.35)

(: SAVE-UNDER-FIRE-HP-RATIO Float)
(define SAVE-UNDER-FIRE-HP-RATIO 0.35)

;; W11-P0-4-rt (`w11-tac-5` / `t04` + `novel-84`) + Loop 80B:
;; Frontline Medivac-healable bio (`marauder`/`marine`) stays fighting and absorbs `12.6 HP/s`
;; Medivac heal beam rather than being `3668`-yanked at 30-35% HP when no lethal AoE is present;
;; still rescues at lethal-threshold `<= 22%` HP (`SAVE-CRITICAL-BIO-HP-RATIO = 0.22`) or inside AoE!
(: SAVE-CRITICAL-BIO-HP-RATIO Float)
(define SAVE-CRITICAL-BIO-HP-RATIO 0.22)

(: SAVE-CRITICAL-BIO-FOCUS-FIRE-HP-RATIO Float)
(define SAVE-CRITICAL-BIO-FOCUS-FIRE-HP-RATIO 0.22)

(: SAVE-HIGH-VALUE-SYMS (Listof Symbol))
(define SAVE-HIGH-VALUE-SYMS
  '(immortal archon colossus high-templar disruptor dark-templar zealot
    siege-tank thor thor-ap cyclone ghost marauder marine widow-mine hellbat hellion
    lurker lurker-mp ravager roach hydralisk queen infestor baneling zergling))

(: SAVE-CRITICAL-BIO-SYMS (Listof Symbol))
(define SAVE-CRITICAL-BIO-SYMS
  '(marauder marine hellbat hellion zealot zergling))

;; Drop & Emergency Dump Constants
(: TRANSPORT-LOAD-UNLOAD-COOLDOWN-FRAMES Integer)
(define TRANSPORT-LOAD-UNLOAD-COOLDOWN-FRAMES 44)

(: TRANSPORT-UNLOAD-CHANNEL-LOCK-FRAMES Integer)
(define TRANSPORT-UNLOAD-CHANNEL-LOCK-FRAMES 44) ; physics: 2.0s SC2 unload channel (~4 passengers at ~0.5s/unit)

(: SAFE-DROP-REAR-OFFSET-MIN Float)
(define SAFE-DROP-REAR-OFFSET-MIN 3.5)

(: SAFE-DROP-REAR-OFFSET-MAX Float)
(define SAFE-DROP-REAR-OFFSET-MAX 5.0)

;; Hard static-AA avoidance ring (Spore Crawler / Missile Turret / Photon Cannon 7.0t range + 0.5t margin)
(: STATIC-AA-AVOID-RADIUS Float)
(define STATIC-AA-AVOID-RADIUS 7.5)

;; Max cargo hold duration for healthy combat units during an active fight (2.5s = 56f at 22.4 fps)
(: ACTIVE-FIGHT-HEALTHY-CARGO-MAX-HOLD-FRAMES Integer)
(define ACTIVE-FIGHT-HEALTHY-CARGO-MAX-HOLD-FRAMES 56) ; SC2 physics: 2.5s at 22.4 fps

(: MIN-CARRY-DWELL-FRAMES Integer)
(define MIN-CARRY-DWELL-FRAMES 18)

(: MEDIVAC-BOOST-UNLOAD-MIN-FRAMES Integer)
(define MEDIVAC-BOOST-UNLOAD-MIN-FRAMES 16)

(: MEDIVAC-BOOST-UNLOAD-MAX-FRAMES Integer)
(define MEDIVAC-BOOST-UNLOAD-MAX-FRAMES 36)

(: STUCK-CARGO-CEILING-FRAMES Integer)
(define STUCK-CARGO-CEILING-FRAMES 672)

(: EMERGENCY-DUMP-HP-RATIO Float)
(define EMERGENCY-DUMP-HP-RATIO 0.25)

;; WarpPrism Phasing Constants (`#115` empirical dwells & anti-oscillation cooldowns)
(: WARP-PRISM-MODE-TOGGLE-COOLDOWN-FRAMES Integer)
(define WARP-PRISM-MODE-TOGGLE-COOLDOWN-FRAMES 44)

(: WARP-PRISM-MIN-PHASING-DWELL-FRAMES Integer)
(define WARP-PRISM-MIN-PHASING-DWELL-FRAMES 140)

(: WARP-PRISM-TARGET-WARP-CYCLE-FRAMES Integer)
(define WARP-PRISM-TARGET-WARP-CYCLE-FRAMES 208)

(: WARP-PRISM-REPHASE-COOLDOWN-FRAMES Integer)
(define WARP-PRISM-REPHASE-COOLDOWN-FRAMES 160)

(: WARP-PRISM-THREAT-UNPHASE-RADIUS Float)
(define WARP-PRISM-THREAT-UNPHASE-RADIUS 6.0)

(: WARP-PRISM-UNPHASE-HP-RATIO Float)
(define WARP-PRISM-UNPHASE-HP-RATIO 0.65)

(: WARP-PRISM-ARMY-LEASH-RADIUS Float)
(define WARP-PRISM-ARMY-LEASH-RADIUS 9.0)

;; OverlordTransport Eligibility Constants
(: DROPPERLORD-MIN-COMBAT-SUPPLY Integer)
(define DROPPERLORD-MIN-COMBAT-SUPPLY 16)

(: DROPPERLORD-MAX-ACTIVE-COUNT Integer)
(define DROPPERLORD-MAX-ACTIVE-COUNT 2)

;; =============================================================================
;; Public Data Structs
;; =============================================================================

;; Optional structured unit record accepted interchangeably with unit hashes.
(struct transport-unit-input
  ([tag : Integer]
   [type : Symbol]
   [x : Float]
   [y : Float]
   [hp : Float]
   [max-hp : Float]
   [shield : Float]
   [max-shield : Float]
   [flying? : Boolean]
   [passengers : (Listof Integer)]
   [cargo-space-taken : Integer]
   [moving? : Boolean]
   [ground-safe? : Boolean]
   [boost-ready? : Boolean]
   [nova-ready? : Boolean])
  #:transparent)

;; Active AoE danger zone (Nova, Bile, Psi Storm, Blinding Cloud).
(struct danger-zone
  ([kind : Symbol]
   [x : Float]
   [y : Float]
   [radius : Float]
   [expires-frame : Integer])
  #:transparent)

;; Tactical transport/drop/phasing directive returned by planners.
(struct transport-directive
  ([transport-tag : Integer]
   [transport-type : Symbol]
   [action : Symbol]
   [ability : (Option Symbol)]
   [ability-id : Integer]
   [target-tag : Integer]
   [passenger-tags : (Listof Integer)]
   [tx : Float]
   [ty : Float]
   [reason : Symbol])
  #:transparent)

;; =============================================================================
;; Cross-Frame Transport Tracker (`transport-tracker`)
;; =============================================================================

(struct prism-phase-rec
  ([phase-start-frame : Integer]
   [last-unphase-frame : Integer]
   [phasing? : Boolean])
  #:transparent)

;; Opaque mutable tracker recording per-passenger pickup frames, Medivac Boost timestamps,
;; transport carry age, and WarpPrism phasing cycles.
(struct transport-tracker
  ([passenger-pickup-table : (Mutable-HashTable Integer Integer)]
   [transport-cargo-since : (Mutable-HashTable Integer Integer)]
   [medivac-request : (Mutable-HashTable Integer Integer)]
   [medivac-last-boost : (Mutable-HashTable Integer Integer)]
   [prism-phases : (Mutable-HashTable Integer prism-phase-rec)]
   [transport-last-load : (Mutable-HashTable Integer Integer)]
   [transport-last-unload : (Mutable-HashTable Integer Integer)]
   [transport-seen-empty : (Mutable-HashTable Integer Boolean)]
   [transport-cargo-progress : (Mutable-HashTable Integer (Pair Integer Integer))]))

;; Creates a fresh empty `transport-tracker`.
(: make-transport-tracker (-> transport-tracker))
(define (make-transport-tracker)
  (transport-tracker
   (make-hasheqv)
   (make-hasheqv)
   (make-hasheqv)
   (make-hasheqv)
   (make-hasheqv)
   (make-hasheqv)
   (make-hasheqv)
   (make-hasheqv)
   (make-hasheqv)))

;; Zero-ABI-change weak side-tables on `transport-tracker` for:
;;   1. Weapon-backswing Prism juggle (`tr-tag -> ready-unload-frame` & `last-backswing-unload-frame`)
;;   2. Anti-Ghost/Viper HT Storm-Bus (`ht-tag -> drop-frame` & `tr-tag -> active-bus?`)
(define *backswing-redrop-table* : (HashTable transport-tracker (Mutable-HashTable Integer Integer))
  ((inst make-weak-hasheq transport-tracker (Mutable-HashTable Integer Integer))))

(: get-backswing-redrop-ht (-> transport-tracker (Mutable-HashTable Integer Integer)))
(define (get-backswing-redrop-ht tr)
  (or (hash-ref *backswing-redrop-table* tr (lambda () #f))
      (let ([ht : (Mutable-HashTable Integer Integer) (make-hasheqv)])
        (hash-set! *backswing-redrop-table* tr ht)
        ht)))

(define *backswing-last-unload-table* : (HashTable transport-tracker (Mutable-HashTable Integer Integer))
  ((inst make-weak-hasheq transport-tracker (Mutable-HashTable Integer Integer))))

(: get-backswing-last-unload-ht (-> transport-tracker (Mutable-HashTable Integer Integer)))
(define (get-backswing-last-unload-ht tr)
  (or (hash-ref *backswing-last-unload-table* tr (lambda () #f))
      (let ([ht : (Mutable-HashTable Integer Integer) (make-hasheqv)])
        (hash-set! *backswing-last-unload-table* tr ht)
        ht)))

(define *storm-bus-drop-table* : (HashTable transport-tracker (Mutable-HashTable Integer Integer))
  ((inst make-weak-hasheq transport-tracker (Mutable-HashTable Integer Integer))))

(: get-storm-bus-drop-ht (-> transport-tracker (Mutable-HashTable Integer Integer)))
(define (get-storm-bus-drop-ht tr)
  (or (hash-ref *storm-bus-drop-table* tr (lambda () #f))
      (let ([ht : (Mutable-HashTable Integer Integer) (make-hasheqv)])
        (hash-set! *storm-bus-drop-table* tr ht)
        ht)))

(define *storm-bus-prism-table* : (HashTable transport-tracker (Mutable-HashTable Integer Integer))
  ((inst make-weak-hasheq transport-tracker (Mutable-HashTable Integer Integer))))

(: get-storm-bus-prism-ht (-> transport-tracker (Mutable-HashTable Integer Integer)))
(define (get-storm-bus-prism-ht tr)
  (or (hash-ref *storm-bus-prism-table* tr (lambda () #f))
      (let ([ht : (Mutable-HashTable Integer Integer) (make-hasheqv)])
        (hash-set! *storm-bus-prism-table* tr ht)
        ht)))

(struct cliff-shuttle-latch
  ([dx : Float]
   [dy : Float]
   [dz : Float]
   [passenger : Integer]
   [frame : Integer])
  #:transparent)

(define *cliff-shuttle-dest-table* : (HashTable transport-tracker (Mutable-HashTable Integer cliff-shuttle-latch))
  ((inst make-weak-hasheq transport-tracker (Mutable-HashTable Integer cliff-shuttle-latch))))

(: get-cliff-shuttle-dest-ht (-> transport-tracker (Mutable-HashTable Integer cliff-shuttle-latch)))
(define (get-cliff-shuttle-dest-ht tr)
  (or (hash-ref *cliff-shuttle-dest-table* tr (lambda () #f))
      (let ([ht : (Mutable-HashTable Integer cliff-shuttle-latch) (make-hasheqv)])
        (hash-set! *cliff-shuttle-dest-table* tr ht)
        ht)))

;; Records a transport Load (`MedivacLoad` / `WarpPrismLoad` / `3668`) frame.
(: transport-tracker-record-load! (-> transport-tracker Integer Integer Void))
(define (transport-tracker-record-load! tr tr-tag current-frame)
  (when (> tr-tag 0)
    (hash-set! (transport-tracker-transport-last-load tr) tr-tag current-frame)
    (hash-remove! (transport-tracker-transport-seen-empty tr) tr-tag)
    (hash-remove! (transport-tracker-transport-cargo-progress tr) tr-tag)))

;; Records a transport UnloadAt (`396` / `913` / `1408` / `3669`) frame.
(: transport-tracker-record-unload! (-> transport-tracker Integer Integer Void))
(define (transport-tracker-record-unload! tr tr-tag current-frame)
  (when (> tr-tag 0)
    (hash-set! (transport-tracker-transport-last-unload tr) tr-tag current-frame)))

;; Returns remaining loops before `tr-tag` may Load again after an UnloadAt (0 when ready).
(: transport-tracker-load-cooldown (-> transport-tracker Integer Integer Integer))
(define (transport-tracker-load-cooldown tr tr-tag current-frame)
  (define last-u (hash-ref (transport-tracker-transport-last-unload tr) tr-tag (lambda () #f)))
  (if last-u
      (max 0 (- (+ last-u TRANSPORT-LOAD-UNLOAD-COOLDOWN-FRAMES) current-frame))
      0))

;; Returns remaining loops before `tr-tag` may UnloadAt again after a Load (0 when ready).
(: transport-tracker-unload-cooldown (-> transport-tracker Integer Integer Integer))
(define (transport-tracker-unload-cooldown tr tr-tag current-frame)
  (define last-l (hash-ref (transport-tracker-transport-last-load tr) tr-tag (lambda () #f)))
  (if last-l
      (max 0 (- (+ last-l TRANSPORT-LOAD-UNLOAD-COOLDOWN-FRAMES) current-frame))
      0))

;; Records that `passenger-tag` was loaded at `current-frame` (preserving earliest timestamp if carried).
(: transport-tracker-record-pickup! (-> transport-tracker Integer Integer Integer Void))
(define (transport-tracker-record-pickup! tr tr-tag passenger-tag current-frame)
  (when (> passenger-tag 0)
    (define p-tbl (transport-tracker-passenger-pickup-table tr))
    (unless (hash-has-key? p-tbl passenger-tag)
      (hash-set! p-tbl passenger-tag current-frame)))
  (when (> tr-tag 0)
    (define c-tbl (transport-tracker-transport-cargo-since tr))
    (unless (hash-has-key? c-tbl tr-tag)
      (hash-set! c-tbl tr-tag current-frame))
    (transport-tracker-record-load! tr tr-tag current-frame)))

;; A wire order can arrive while the ability is unavailable. Give it
;; time to appear in the observation before allowing a retry. Only the
;; observed buff starts the moving-drop window and the full cooldown.
(: transport-tracker-request-boost! (-> transport-tracker Integer Integer Void))
(define (transport-tracker-request-boost! tr tag frame)
  (hash-set! (transport-tracker-medivac-request tr) tag frame))

(: boost-pending? (-> (Option transport-tracker) Integer Integer Boolean))
(define (boost-pending? tr tag frame)
  (and tr (< (- frame (hash-ref (transport-tracker-medivac-request tr) tag (lambda () -1000)))
             MEDIVAC-BOOST-UNLOAD-MIN-FRAMES)))

;; Records a Medivac `Boost` (`2116`) activation frame for Boost -> Unload `16f-36f` cadence tracking.
(: transport-tracker-record-boost! (-> transport-tracker Integer Integer Void))
(define (transport-tracker-record-boost! tr medivac-tag current-frame)
  (when (> medivac-tag 0)
    (hash-set! (transport-tracker-medivac-last-boost tr) medivac-tag current-frame)))

;; Returns recorded `pickup-frame` for `passenger-tag`, or `#f` if unseen.
(: transport-tracker-passenger-pickup-frame (-> transport-tracker Integer (Option Integer)))
(define (transport-tracker-passenger-pickup-frame tr passenger-tag)
  (hash-ref (transport-tracker-passenger-pickup-table tr) passenger-tag (lambda () #f)))

;; Returns carry dwell frames aboard `tr-tag` at `current-frame`.
(: transport-tracker-carry-dwell-frames (-> transport-tracker Integer (Listof Integer) Integer Integer))
(define (transport-tracker-carry-dwell-frames tr tr-tag passenger-tags current-frame)
  (define p-tbl (transport-tracker-passenger-pickup-table tr))
  (define c-tbl (transport-tracker-transport-cargo-since tr))
  (define oldest-passenger-frame
    (for/fold ([oldest : Integer current-frame]
               [any? : Boolean #f]
               #:result (if any? oldest #f))
              ([ptag (in-list passenger-tags)])
      (define pf (hash-ref p-tbl ptag (lambda () #f)))
      (if pf
          (values (if any? (min oldest pf) pf) #t)
          (values oldest any?))))
  (cond
    [oldest-passenger-frame
     (max 0 (- current-frame oldest-passenger-frame))]
    [(hash-ref c-tbl tr-tag (lambda () #f))
     => (lambda ([f0 : Integer]) (max 0 (- current-frame f0)))]
    [else 0]))

;; Returns how many frames a WarpPrism has remained phased at `current-frame`.
(: transport-tracker-prism-phase-dwell (-> transport-tracker Integer Integer Integer))
(define (transport-tracker-prism-phase-dwell tr prism-tag current-frame)
  (define rec (hash-ref (transport-tracker-prism-phases tr) prism-tag (lambda () #f)))
  (if (and rec (prism-phase-rec-phasing? rec))
      (max 0 (- current-frame (prism-phase-rec-phase-start-frame rec)))
      0))

;; Returns remaining WarpPrism re-phase cooldown frames (0 when ready).
(: transport-tracker-prism-rephase-cooldown (-> transport-tracker Integer Integer Integer))
(define (transport-tracker-prism-rephase-cooldown tr prism-tag current-frame)
  (define rec (hash-ref (transport-tracker-prism-phases tr) prism-tag (lambda () #f)))
  (if (and rec (not (prism-phase-rec-phasing? rec)))
      (max 0 (- (+ (prism-phase-rec-last-unphase-frame rec) WARP-PRISM-REPHASE-COOLDOWN-FRAMES)
                current-frame))
      0))

;; Returns `#t` iff a phased WarpPrism has met the `44f` mode-toggle dwell cooldown (or no tracker).
(: prism-can-unphase? (-> (Option transport-tracker) Integer Integer Boolean))
(define (prism-can-unphase? tr prism-tag current-frame)
  (or (not tr)
      (>= (transport-tracker-prism-phase-dwell tr prism-tag current-frame)
          WARP-PRISM-MODE-TOGGLE-COOLDOWN-FRAMES)))

;; =============================================================================
;; Internal Unit Normalization & Cargo Inspection Helpers
;; =============================================================================

(: id->transport-unit-sym (-> Integer Symbol))
(define (id->transport-unit-sym id)
  (case id
    [(54)   'medivac]
    [(81)   'warp-prism]
    [(136)  'warp-prism-phasing]
    [(893)  'overlord-transport]
    [(892)  'transport-overlord-cocoon]
    [(106)  'overlord]
    [(100)  'lair]
    [(101)  'hive]
    [(83)   'immortal]
    [(141)  'archon]
    [(4)    'colossus]
    [(75)   'high-templar]
    [(694)  'disruptor]
    [(733)  'disruptor-phased]
    [(33)   'siege-tank]
    [(32)   'siege-tank-sieged]
    [(52)   'thor]
    [(691)  'thor-ap]
    [(50)   'ghost]
    [(51)   'marauder]
    [(48)   'marine]
    [(53)   'hellion]
    [(484)  'hellbat]
    [(498)  'widow-mine]
    [(500)  'widow-mine-burrowed]
    [(502)  'lurker]
    [(503)  'lurker-burrowed]
    [(688)  'ravager]
    [(110)  'roach]
    [(107)  'hydralisk]
    [(126)  'queen]
    [(111)  'infestor]
    [(9)    'baneling]
    [(8)    'baneling-cocoon]
    [(74)   'stalker]
    [(73)   'zealot]
    [(311)  'adept]
    [(77)   'sentry]
    [(76)   'dark-templar]
    [(105)  'zergling]
    [(45)   'scv]
    [(84)   'probe]
    [(104)  'drone]
    [(268)  'mule]
    [(18)   'command-center]
    [(132)  'orbital-command]
    [(130)  'planetary-fortress]
    [(59)   'nexus]
    [(86)   'hatchery]
    [else   'unknown]))

(: enemy-townhall-sym? (-> Symbol Boolean))
(define (enemy-townhall-sym? sym)
  (not (not (memq sym '(command-center orbital-command planetary-fortress
                        nexus hatchery lair hive)))))

(: transport-has-active-unload-order? (-> Any Boolean))
(define (transport-has-active-unload-order? tr-u)
  (define cur-ab (safe-exact-int (dyn-hash-ref tr-u 'order-ability-id 0) 0))
  (or (not (not (memv cur-ab '(395 396 397 913 914 915 1408 1409 1410 3669 3670))))
      (let ([ords (dyn-hash-ref tr-u 'orders '())])
        (and (list? ords)
             (for/or : Boolean ([o (in-list ords)])
               (define oab : Integer
                 (cond
                   [(exact-integer? o) o]
                   [(hash? o) (safe-exact-int (dyn-hash-ref o 'ability-id 0) 0)]
                   [else 0]))
               (not (not (memv oab '(395 396 397 913 914 915 1408 1409 1410 3669 3670)))))))))

(: cargo-draining? (-> (Option transport-tracker) Integer Integer Boolean))
(define (cargo-draining? tr tag frame)
  (define progress (and tr (hash-ref (transport-tracker-transport-cargo-progress tr) tag (lambda () #f))))
  (and progress (<= 0 (- frame (cdr progress))) (< (- frame (cdr progress)) 24))) ; physics: 1.07s between passenger exits

;; Loop 89: Active SC2 unload-channel lock preventing 4f-12f re-issue spam on `396`/`913`/`1408`.
;; Stays locked while: (a) SC2 order is actively unloading, (b) cargo was observed decreasing within
;; the last 24f (~1.07s between passenger pops), OR (c) we issued unload within the last 44f (~2.0s)
;; since the most recent load (with frame-rewind safety).
(: transport-unload-channel-locked? (-> Any (Option transport-tracker) Integer Integer Boolean))
(define (transport-unload-channel-locked? tr-u tr tr-tag current-frame)
  (or (transport-has-active-unload-order? tr-u)
      (and tr
           (let* ([last-u (hash-ref (transport-tracker-transport-last-unload tr) tr-tag (lambda () -10000))]
                  [last-l (hash-ref (transport-tracker-transport-last-load tr) tr-tag (lambda () -10000))]
                  [in-unload-lock?
                   (and (>= current-frame last-u)
                        (>= last-u last-l)
                        (< (- current-frame last-u) TRANSPORT-UNLOAD-CHANNEL-LOCK-FRAMES))])
             (or (cargo-draining? tr tr-tag current-frame) in-unload-lock?)))))

(: exact-unit-type (-> Any Symbol))
(define (exact-unit-type u)
  (cond
    [(transport-unit-input? u) (transport-unit-input-type u)]
    [(symbol? u) u]
    [(exact-integer? u) (id->transport-unit-sym u)]
    [(hash? u)
     (define raw-ut (dyn-u-raw-type u))
     (cond
       [(symbol? raw-ut) raw-ut]
       [(exact-integer? raw-ut)
        (let ([sym (id->transport-unit-sym raw-ut)])
          (if (not (eq? sym 'unknown)) sym (unit-type-sym u)))]
       [else (unit-type-sym u)])]
    [else 'unknown]))

(: u-tag (-> Any Integer))
(define (u-tag u)
  (cond
    [(transport-unit-input? u) (transport-unit-input-tag u)]
    [(hash? u)
     (define t (dyn-u-raw-tag u))
     (if (exact-integer? t)
         t
         (safe-exact-int t 0))]
    [else 0]))

(: u-x (-> Any Float))
(define (u-x u)
  (if (transport-unit-input? u)
      (transport-unit-input-x u)
      (dyn-u-x u)))

(: u-y (-> Any Float))
(define (u-y u)
  (if (transport-unit-input? u)
      (transport-unit-input-y u)
      (dyn-u-y u)))

(: u-z (-> Any (Option Float)))
(define (u-z u)
  (if (hash? u)
      (let ([raw (or (dyn-hash-ref u 'z #f) (dyn-hash-ref u 'pos-z #f))])
        (if (and (real? raw) (< -inf.0 raw +inf.0))
            (real->double-flonum raw)
            #f))
      #f))

;; =============================================================================
;; L59-P2 (`#1481`) 13-Row Declarative Pro Drop Profile Table
;; =============================================================================
(struct drop-profile
  ([id : Symbol]
   [transport : Symbol]          ;; 'warp-prism | 'medivac | 'overlord-transport | 'any
   [load-cd-frames : Integer]    ;; Per-profile Load<->Unload cadence (`14..44f`)
   [min-dwell-frames : Integer]  ;; Minimum cargo carry dwell (`8..18f`)
   [unload-dist : Float]         ;; Distance to target for drop (`1.2t` Banelings .. `4.0t`)
   [evac-ratio : Float]          ;; Local ally/enemy power ratio below which squad evacuates
   [moving-drop? : Boolean]      ;; Prefer self-targeted moving drop (`transport-drop-moving`)
   [rotate-base? : Boolean])     ;; Rotate to next enemy base to regen shields / re-hit
  #:transparent)

(: DROP-PROFILE-TABLE (Listof drop-profile))
(define DROP-PROFILE-TABLE
  (list
   (drop-profile 'ht-storm            'warp-prism         14  8 2.5 0.50 #f #f)
   (drop-profile 'archon-drop         'warp-prism         18 10 2.5 0.65 #f #t)
   (drop-profile 'disruptor-drop      'warp-prism         16 10 3.0 0.60 #f #f)
   (drop-profile 'immortal-juggle     'warp-prism         16  8 2.5 0.55 #f #f)
   (drop-profile 'prism-warp-in       'warp-prism         44 18 4.0 0.60 #f #f)
   (drop-profile 'widow-mine          'medivac            22 14 1.8 0.60 #t #t)
   (drop-profile 'bio-drop            'medivac            36 18 3.0 0.65 #t #t)
   (drop-profile 'hellbat-drop        'medivac            28 16 2.0 0.65 #t #f)
   (drop-profile 'cliff-tank          'medivac            24 12 2.2 0.60 #f #f)
   (drop-profile 'baneling-drop       'overlord-transport 24 14 1.2 0.55 #t #f)
   (drop-profile 'ling-drop           'overlord-transport 32 16 2.8 0.65 #f #f)
   (drop-profile 'lurker-ravager-drop 'overlord-transport 28 16 3.2 0.60 #f #f)
   (drop-profile 'cliff-ladder        'any                18 10 2.0 0.50 #f #f)))

(: lookup-drop-profile (-> Symbol (Option drop-profile)))
(define (lookup-drop-profile id)
  (for/or : (Option drop-profile) ([p (in-list DROP-PROFILE-TABLE)])
    (and (eq? (drop-profile-id p) id) p)))

(: infer-drop-profile (-> Symbol (Listof Symbol) drop-profile))
(define (infer-drop-profile tr-sym cargo-syms)
  (define chosen-id : Symbol
    (case tr-sym
      [(warp-prism warp-prism-phasing)
       (cond
         [(memq 'high-templar cargo-syms) 'ht-storm]
         [(memq 'archon cargo-syms)       'archon-drop]
         [(memq 'disruptor cargo-syms)    'disruptor-drop]
         [(memq 'immortal cargo-syms)     'immortal-juggle]
         [else                            'prism-warp-in])]
      [(medivac)
       (cond
         [(or (memq 'widow-mine cargo-syms) (memq 'widow-mine-burrowed cargo-syms)) 'widow-mine]
         [(memq 'hellbat cargo-syms)      'hellbat-drop]
         [(or (memq 'siege-tank cargo-syms) (memq 'siege-tank-sieged cargo-syms)) 'cliff-tank]
         [else                            'bio-drop])]
      [(overlord-transport)
       (cond
         [(memq 'baneling cargo-syms)     'baneling-drop]
         [(or (memq 'lurker cargo-syms) (memq 'lurker-mp cargo-syms) (memq 'ravager cargo-syms)) 'lurker-ravager-drop]
         [else                            'ling-drop])]
      [else 'cliff-ladder]))
  (or (lookup-drop-profile chosen-id) (first DROP-PROFILE-TABLE)))

(define current-active-drop-profile : (Parameterof (Option drop-profile))
  (make-parameter #f))

(: u-hp (-> Any Float Float))
(define (u-hp u default)
  (cond
    [(transport-unit-input? u) (max 0.0 (transport-unit-input-hp u))]
    [(dyn-hash-has-key? u 'hp) (max 0.0 (safe-finite-real (dyn-hash-ref u 'hp default) default))]
    [(dyn-hash-has-key? u 'health) (max 0.0 (safe-finite-real (dyn-hash-ref u 'health default) default))]
    [else default]))

(define *transport-combat-stats-cache* :
  (Mutable-HashTable Symbol (Immutable-HashTable Symbol (U Real Boolean Symbol)))
  (make-hasheq))

(: cached-unit-combat-stats (-> Symbol (Immutable-HashTable Symbol (U Real Boolean Symbol))))
(define (cached-unit-combat-stats sym)
  (or (hash-ref *transport-combat-stats-cache* sym (lambda () #f))
      (let ([st (sc2-unit-combat-stats sym)])
        (hash-set! *transport-combat-stats-cache* sym st)
        st)))

(: u-max-hp (-> Any Float Float))
(define (u-max-hp u default)
  (cond
    [(transport-unit-input? u) (max 1.0 (transport-unit-input-max-hp u))]
    [(dyn-hash-has-key? u 'max-hp) (max 1.0 (safe-finite-real (dyn-hash-ref u 'max-hp default) default))]
    [(dyn-hash-has-key? u 'health-max) (max 1.0 (safe-finite-real (dyn-hash-ref u 'health-max default) default))]
    [else
     (define stats (cached-unit-combat-stats (exact-unit-type u)))
     (max 1.0 (safe-finite-real (hash-ref stats 'max-hp (lambda () default)) default))]))

(: u-shield (-> Any Float Float))
(define (u-shield u default)
  (cond
    [(transport-unit-input? u) (max 0.0 (transport-unit-input-shield u))]
    [(dyn-hash-has-key? u 'shield) (max 0.0 (safe-finite-real (dyn-hash-ref u 'shield default) default))]
    [(dyn-hash-has-key? u 'shields) (max 0.0 (safe-finite-real (dyn-hash-ref u 'shields default) default))]
    [else default]))

(: u-max-shield (-> Any Float Float))
(define (u-max-shield u default)
  (cond
    [(transport-unit-input? u) (max 0.0 (transport-unit-input-max-shield u))]
    [(dyn-hash-has-key? u 'max-shield) (max 0.0 (safe-finite-real (dyn-hash-ref u 'max-shield default) default))]
    [(dyn-hash-has-key? u 'shield-max) (max 0.0 (safe-finite-real (dyn-hash-ref u 'shield-max default) default))]
    [else
     (define stats (cached-unit-combat-stats (exact-unit-type u)))
     (max 0.0 (safe-finite-real (hash-ref stats 'max-shield (lambda () default)) default))]))

(: u-total-ehp (-> Any Float))
(define (u-total-ehp u)
  (cond
    [(transport-unit-input? u)
     (+ (max 0.0 (transport-unit-input-hp u))
        (max 0.0 (transport-unit-input-shield u)))]
    [(dyn-hash-has-key? u 'hull-hp)
     (if (or (dyn-hash-has-key? u 'hp) (dyn-hash-has-key? u 'health))
         (u-hp u 0.0)
         (+ (max 0.0 (safe-finite-real (dyn-hash-ref u 'hull-hp 0.0) 0.0))
            (u-shield u 0.0)))]
    [else
     (define ut (exact-unit-type u))
     (define stats (cached-unit-combat-stats ut))
     (define def-hp (safe-finite-real (hash-ref stats 'max-hp (lambda () 100.0)) 100.0))
     (define def-sh (safe-finite-real (hash-ref stats 'max-shield (lambda () 0.0)) 0.0))
     (+ (u-hp u def-hp) (u-shield u def-sh))]))

(: u-hp-ratio (-> Any Float))
(define (u-hp-ratio u)
  (cond
    [(transport-unit-input? u)
     (define cur (+ (max 0.0 (transport-unit-input-hp u))
                    (max 0.0 (transport-unit-input-shield u))))
     (define tot (max 1.0 (+ (max 1.0 (transport-unit-input-max-hp u))
                             (max 0.0 (transport-unit-input-max-shield u)))))
     (clamp-prob (/ cur tot))]
    [else
     (define ut (exact-unit-type u))
     (define stats (cached-unit-combat-stats ut))
     (define def-hp (safe-finite-real (hash-ref stats 'max-hp (lambda () 100.0)) 100.0))
     (define def-sh (safe-finite-real (hash-ref stats 'max-shield (lambda () 0.0)) 0.0))
     (define cur (u-total-ehp u))
     (define tot
       (cond
         [(dyn-hash-has-key? u 'hull-hp)
          (if (or (dyn-hash-has-key? u 'max-hp)
                  (dyn-hash-has-key? u 'health-max))
              (max 1.0 (u-max-hp u (+ def-hp def-sh)))
              (max 1.0 (+ def-hp def-sh)))]
         [else
          (max 1.0 (+ (u-max-hp u def-hp) (u-max-shield u def-sh)))]))
     (clamp-prob (/ cur tot))]))

(: u-alive? (-> Any Boolean))
(define (u-alive? u)
  (if (transport-unit-input? u)
      (> (+ (transport-unit-input-hp u) (transport-unit-input-shield u)) 0.0)
      (case (dyn-u-alive-fast u)
        [(true) #t]
        [(false) #f]
        [else (> (u-total-ehp u) 0.0)])))

(: u-flying? (-> Any Boolean))
(define (u-flying? u)
  (cond
    [(transport-unit-input? u) (transport-unit-input-flying? u)]
    [(or (eq? (dyn-hash-ref u 'flying #f) #t)
         (eq? (dyn-hash-ref u 'flying? #f) #t)
         (eq? (dyn-hash-ref u 'is-flying #f) #t)
         (eq? (dyn-hash-ref u 'is_flying #f) #t))
     #t]
    [else (sc2-unit-is-flying-sym? (exact-unit-type u))]))

(: u-structure? (-> Any Boolean))
(define (u-structure? u)
  (define ut (exact-unit-type u))
  (not (not (or (eq? (dyn-hash-ref u 'is-building #f) #t)
                (eq? (dyn-hash-ref u 'building? #f) #t)
                (eq? (dyn-hash-ref u 'is-structure #f) #t)
                (memq ut SC2-ALL-STRUCTURE-SYMS)
                (memq ut '(auto-turret point-defense-drone))))))

(: u-completed? (-> Any Boolean))
(define (u-completed? u)
  (cond
    [(transport-unit-input? u) #t]
    [(dyn-hash-has-key? u 'build-progress)
     (>= (safe-finite-real (dyn-hash-ref u 'build-progress 1.0) 1.0) 1.0)]
    [(dyn-hash-has-key? u 'build_progress)
     (>= (safe-finite-real (dyn-hash-ref u 'build_progress 1.0) 1.0) 1.0)]
    [(dyn-hash-has-key? u 'progress)
     (>= (safe-finite-real (dyn-hash-ref u 'progress 1.0) 1.0) 1.0)]
    [else #t]))

(: u-weapon-range (-> Any Float))
(define (u-weapon-range u)
  (define ut (exact-unit-type u))
  (define stats (cached-unit-combat-stats ut))
  (max (safe-finite-real (hash-ref stats 'ground-range (lambda () 0.0)) 0.0)
       (safe-finite-real (hash-ref stats 'air-range (lambda () 0.0)) 0.0)))

(: extract-passenger-tags (-> Any (Listof Integer)))
(define (extract-passenger-tags tr-u)
  (cond
    [(transport-unit-input? tr-u) (transport-unit-input-passengers tr-u)]
    [(hash? tr-u)
     (define raw
       (or (dyn-hash-ref tr-u 'passengers #f)
           (dyn-hash-ref tr-u 'cargo #f)
           (dyn-hash-ref tr-u 'cargo-tags #f)
           (dyn-hash-ref tr-u 'cargo_tags #f)))
     (if (list? raw)
         (for/fold ([acc : (Listof Integer) '()] #:result (reverse acc))
                   ([item (in-list raw)])
           (define t
             (cond
               [(exact-integer? item) item]
               [(hash? item) (u-tag item)]
               [else 0]))
           (if (> t 0) (cons t acc) acc))
         '())]
    [else '()]))

(: u-cargo-space-taken (-> Any Integer))
(define (u-cargo-space-taken tr-u)
  (cond
    [(transport-unit-input? tr-u)
     (define explicit (transport-unit-input-cargo-space-taken tr-u))
     (if (> explicit 0)
         explicit
         (length (transport-unit-input-passengers tr-u)))]
    [(hash? tr-u)
     (define explicit
       (cond
         [(dyn-hash-has-key? tr-u 'cargo-space-taken)
          (safe-nonneg-int (dyn-hash-ref tr-u 'cargo-space-taken 0) 0)]
         [(dyn-hash-has-key? tr-u 'cargo_space_taken)
          (safe-nonneg-int (dyn-hash-ref tr-u 'cargo_space_taken 0) 0)]
         [(dyn-hash-has-key? tr-u 'cargo-used)
          (safe-nonneg-int (dyn-hash-ref tr-u 'cargo-used 0) 0)]
         [else 0]))
     (define plist (extract-passenger-tags tr-u))
     (if (> explicit 0) explicit (length plist))]
    [else 0]))

(: u-moving? (-> Any Boolean))
(define (u-moving? tr-u)
  (cond
    [(transport-unit-input? tr-u) (transport-unit-input-moving? tr-u)]
    [(or (eq? (dyn-hash-ref tr-u 'moving? #f) #t)
         (eq? (dyn-hash-ref tr-u 'moving #f) #t)
         (eq? (dyn-hash-ref tr-u 'is-moving? #f) #t))
     #t]
    [else
     (define vx (safe-finite-real (dyn-hash-ref tr-u 'vx 0.0) 0.0))
     (define vy (safe-finite-real (dyn-hash-ref tr-u 'vy 0.0) 0.0))
     (> (+ (* vx vx) (* vy vy)) 0.04)]))

(: u-ground-safe? (-> Any Boolean))
(define (u-ground-safe? tr-u)
  (cond
    [(transport-unit-input? tr-u) (transport-unit-input-ground-safe? tr-u)]
    [(dyn-hash-has-key? tr-u 'ground-safe?)
     (not (not (dyn-hash-ref tr-u 'ground-safe? #t)))]
    [(dyn-hash-has-key? tr-u 'pathable-below?)
     (not (not (dyn-hash-ref tr-u 'pathable-below? #t)))]
    [else #t]))

(: u-boost-ready? (-> Any Boolean))
(define (u-boost-ready? tr-u)
  (cond
    [(transport-unit-input? tr-u) (transport-unit-input-boost-ready? tr-u)]
    [(dyn-hash-has-key? tr-u 'boost-ready?)
     (not (not (dyn-hash-ref tr-u 'boost-ready? #t)))]
    [else #t]))

(: u-nova-ready? (-> Any Boolean))
(define (u-nova-ready? u)
  (cond
    [(transport-unit-input? u) (transport-unit-input-nova-ready? u)]
    [(dyn-hash-has-key? u 'nova-ready?)
     (not (not (dyn-hash-ref u 'nova-ready? #t)))]
    [(dyn-hash-has-key? u 'nova-ready)
     (not (not (dyn-hash-ref u 'nova-ready #t)))]
    [(dyn-hash-has-key? u 'nova-cooldown)
     (<= (safe-exact-int (dyn-hash-ref u 'nova-cooldown 0) 0) 0)]
    [(dyn-hash-has-key? u 'cooldown)
     (<= (safe-exact-int (dyn-hash-ref u 'cooldown 0) 0) 0)]
    [else #t]))

(: u-weapon-cooldown-frames (-> Any Integer))
(define (u-weapon-cooldown-frames u)
  (cond
    [(not (hash? u)) 0]
    [(dyn-hash-has-key? u 'weapon-cooldown-frames)
     (max 0 (safe-exact-int (dyn-hash-ref u 'weapon-cooldown-frames 0) 0))]
    [else
     (define raw
       (if (dyn-hash-has-key? u 'weapon-cooldown)
           (dyn-hash-ref u 'weapon-cooldown 0.0)
           (dyn-hash-ref u 'weapon_cooldown 0.0)))
     (cond
       [(not (and (real? raw) (< 0.0 raw +inf.0))) 0]
       [(or (dyn-hash-has-key? u 'hull-hp)
            (and (< raw 3.6) (not (exact-integer? raw))))
        (exact-round (* (exact->inexact raw) SC2-FASTER-FPS))]
       [else
        (exact-round (exact->inexact raw))])]))

(: u-energy-val (-> Any Float))
(define (u-energy-val u)
  (if (hash? u)
      (max 0.0 (safe-finite-real (dyn-hash-ref u 'energy 0.0) 0.0))
      0.0))

(: clamp-playable-pt (-> Real Real point2d))
(define (clamp-playable-pt x y)
  (clamp-point-to-map (point2d (->float x) (->float y))
                      SC2-MAP-PLAYABLE-MIN-COORD
                      SC2-MAP-PLAYABLE-MAX-COORD))

;; True if `sym` is a valid transport unit (`'medivac`, `'warp-prism`, `'warp-prism-phasing`, `'overlord-transport`).
(: transport-unit-sym? (-> Symbol Boolean))
(define (transport-unit-sym? sym)
  (not (not (memq sym '(medivac warp-prism warp-prism-phasing overlord-transport)))))

;; Returns unit-specific `UnloadAllAt` wire ability ID (`396` Medivac, `913` Prism, `1408` Overlord).
(: transport-unload-ability-id (-> Symbol Integer))
(define (transport-unload-ability-id tr-sym)
  (case tr-sym
    [(medivac)                     MEDIVAC-UNLOAD-ALL-AT-ABILITY-ID]
    [(warp-prism warp-prism-phasing) WARP-PRISM-UNLOAD-ALL-AT-ABILITY-ID]
    [(overlord-transport)          OVERLORD-UNLOAD-ALL-AT-ABILITY-ID]
    [else                          UNLOAD-ALL-AT-ABILITY-ID]))

;; Returns unit-specific `UnloadAllAt` Fair-Play symbol (`396` Medivac, `913` Prism, `1408` Overlord).
(: transport-unload-ability-sym (-> Symbol Symbol))
(define (transport-unload-ability-sym tr-sym)
  (case tr-sym
    [(medivac)                       'medivac-unload-all-at]
    [(warp-prism warp-prism-phasing) 'warp-prism-unload-all-at]
    [(overlord-transport)            'overlord-unload-all-at]
    [else                            'medivac-unload-all-at]))

;; Pickup range: WarpPrism `5.0` tiles vs Medivac / OverlordTransport `1.5` tiles.
(: transport-pickup-range (-> Symbol Float))
(define (transport-pickup-range tr-sym)
  (if (memq tr-sym '(warp-prism warp-prism-phasing))
      WARP-PRISM-PICKUP-RANGE
      STANDARD-TRANSPORT-PICKUP-RANGE))

;; Canonical SC2 LotV cargo slot size per unit type.
(: unit-cargo-size (-> Symbol Integer))
(define (unit-cargo-size sym)
  (case sym
    [(marine reaper scv probe drone zergling) 1]
    [(baneling baneling-cocoon) 2]
    [(marauder ghost hellion hellbat widow-mine widow-mine-burrowed
      zealot stalker sentry adept high-templar dark-templar
      roach ravager hydralisk queen infestor) 2]
    [(siege-tank cyclone immortal archon disruptor lurker lurker-mp) 4]
    [(thor thor-ap colossus ultralisk) 8]
    [else 2]))

(: transport-race-accepts-unit? (-> Symbol Symbol Boolean))
(define (transport-race-accepts-unit? tr-sym u-sym)
  (case tr-sym
    [(medivac)
     (not (not (memq u-sym '(scv marine marauder reaper ghost hellion hellbat
                             widow-mine siege-tank cyclone thor thor-ap))))]
    [(warp-prism warp-prism-phasing)
     (not (not (memq u-sym '(probe zealot stalker sentry adept high-templar
                             dark-templar archon immortal colossus disruptor))))]
    [(overlord-transport)
     (not (not (memq u-sym '(drone zergling baneling roach ravager hydralisk
                             lurker lurker-mp infestor queen ultralisk))))]
    [else #f]))

;; Synchronizes transport passenger pickup timestamps & WarpPrism phase state across frames.
(: sync-transport-tracker! (->* (transport-tracker (Listof Any) Integer)
                                (#:dead-tags (Listof Integer))
                                Void))
(define (sync-transport-tracker! tr ally-units current-frame #:dead-tags [dead-tags '()])
  (define active-passengers : (Mutable-HashTable Integer Boolean) (make-hasheqv))
  (define p-tbl (transport-tracker-passenger-pickup-table tr))
  (define c-tbl (transport-tracker-transport-cargo-since tr))
  (define phase-tbl (transport-tracker-prism-phases tr))
  (define boost-tbl (transport-tracker-medivac-last-boost tr))
  (define last-load-tbl (transport-tracker-transport-last-load tr))
  (define last-unload-tbl (transport-tracker-transport-last-unload tr))
  (define seen-empty-tbl (transport-tracker-transport-seen-empty tr))
  (define cargo-prog-tbl (transport-tracker-transport-cargo-progress tr))

  (for ([a (in-list ally-units)])
    (define ut (exact-unit-type a))
    (when (and (transport-unit-sym? ut) (u-alive? a))
      (define tag (u-tag a))
      (when (> tag 0)
        (define ptags (extract-passenger-tags a))
        (define cargo-used (u-cargo-space-taken a))
        (define eff-cargo (max cargo-used (length ptags)))
        (when (and (eq? ut 'medivac) (fp-medivac-boosted? a)
                   (>= (- current-frame (hash-ref boost-tbl tag (lambda () -1000))) 224)) ; physics: boost cooldown
          (transport-tracker-record-boost! tr tag current-frame))
        (for ([ptag (in-list ptags)])
          (hash-set! active-passengers ptag #t)
          (unless (hash-has-key? p-tbl ptag)
            (hash-set! p-tbl ptag current-frame)))
        (cond
          [(or (pair? ptags) (> cargo-used 0))
           (when (or (hash-has-key? seen-empty-tbl tag)
                     (and (hash-has-key? last-unload-tbl tag)
                          (not (hash-has-key? c-tbl tag))))
             (hash-set! last-load-tbl tag current-frame))
           (hash-remove! seen-empty-tbl tag)
           (let ([prev-cp (hash-ref cargo-prog-tbl tag (lambda () #f))])
             (cond
               [(and prev-cp (< eff-cargo (car prev-cp)))
                ;; Cargo actively decreased -> passenger popped out, extend active unload lock!
                (hash-set! cargo-prog-tbl tag (cons eff-cargo current-frame))
                (hash-set! last-unload-tbl tag current-frame)]
               [(or (not prev-cp) (> eff-cargo (car prev-cp)))
                (hash-set! cargo-prog-tbl tag (cons eff-cargo -10000))]))
           (unless (hash-has-key? c-tbl tag)
             (define earliest-p
               (for/fold ([best : Integer current-frame]) ([pt (in-list ptags)])
                 (min best (hash-ref p-tbl pt (lambda () current-frame)))))
             (hash-set! c-tbl tag earliest-p))]
          [else
           (define prev-cargo-since (hash-ref c-tbl tag (lambda () #f)))
           (when prev-cargo-since
             (define prev-u (hash-ref last-unload-tbl tag (lambda () #f)))
             (when (or (not prev-u) (< prev-u prev-cargo-since))
               (hash-set! last-unload-tbl tag current-frame)))
           (hash-remove! c-tbl tag)
           (hash-remove! cargo-prog-tbl tag)
           (hash-set! seen-empty-tbl tag #t)])
        (when (memq ut '(warp-prism warp-prism-phasing))
          (define phasing-now? (eq? ut 'warp-prism-phasing))
          (define prev (hash-ref phase-tbl tag (lambda () #f)))
          (cond
            [(not prev)
             (hash-set! phase-tbl tag
                        (if phasing-now?
                            (prism-phase-rec current-frame -10000 #t)
                            (prism-phase-rec -10000 -10000 #f)))]
            [(and phasing-now? (not (prism-phase-rec-phasing? prev)))
             (hash-set! phase-tbl tag
                        (prism-phase-rec current-frame (prism-phase-rec-last-unphase-frame prev) #t))]
            [(and (not phasing-now?) (prism-phase-rec-phasing? prev))
             (hash-set! phase-tbl tag
                        (prism-phase-rec (prism-phase-rec-phase-start-frame prev) current-frame #f))])))))

  ;; Remove unloaded/dead passengers from pickup table & dead transports from tracker tables
  (unless (hash-empty? p-tbl)
    (define stale-p
      (for/list : (Listof Integer) ([pt (in-hash-keys p-tbl)]
                                    #:when (or (not (hash-has-key? active-passengers pt))
                                               (memv pt dead-tags)))
        pt))
    (for ([pt (in-list stale-p)])
      (hash-remove! p-tbl pt)))
  (for ([dt (in-list dead-tags)])
    (hash-remove! c-tbl dt)
    (hash-remove! phase-tbl dt)
    (hash-remove! boost-tbl dt)
    (hash-remove! (transport-tracker-medivac-request tr) dt)
    (hash-remove! last-load-tbl dt)
    (hash-remove! last-unload-tbl dt)
    (hash-remove! seen-empty-tbl dt)
    (hash-remove! cargo-prog-tbl dt)))

;; =============================================================================
;; Active Danger Zones & Threat Inspection
;; =============================================================================

;; Extracts active Nova/Bile/Storm/Cloud danger zones from enemy units and effects list.
(: collect-active-danger-zones (-> (Listof Any) (Listof Any) Integer (Listof danger-zone)))
(define (collect-active-danger-zones enemy-units effects current-frame)
  (define from-novas
    (for/fold ([acc : (Listof danger-zone) '()]) ([e (in-list enemy-units)])
      (if (and (eq? (exact-unit-type e) 'disruptor-phased) (u-alive? e))
          (cons (danger-zone 'purification-nova (u-x e) (u-y e) 2.25 (+ current-frame 47)) acc)
          acc)))
  (for/fold ([acc : (Listof danger-zone) from-novas]) ([ef (in-list effects)])
    (cond
      [(danger-zone? ef)
       (if (or (<= (danger-zone-expires-frame ef) 0)
               (>= (danger-zone-expires-frame ef) current-frame))
           (cons ef acc)
           acc)]
      [(hash? ef)
       (define raw-kind (or (dyn-hash-ref ef 'kind #f)
                            (dyn-hash-ref ef 'type #f)
                            (dyn-hash-ref ef 'effect-sym #f)
                            'unknown))
       (define kind
         (if (symbol? raw-kind) raw-kind 'unknown))
       (define eff-id
         (safe-exact-int (cond
                           [(dyn-hash-has-key? ef 'effect-id) (dyn-hash-ref ef 'effect-id 0)]
                           [(dyn-hash-has-key? ef 'effect_id) (dyn-hash-ref ef 'effect_id 0)]
                           [(dyn-hash-has-key? ef 'id)        (dyn-hash-ref ef 'id 0)]
                           [else 0])
                         0))
       (define norm-kind
         (cond
           [(not (eq? kind 'unknown)) kind]
           [(= eff-id 1)  'psi-storm]
           [(= eff-id 10) 'blinding-cloud]
           [(= eff-id 11) 'corrosive-bile]
           [(= eff-id 7)  'nuke-persistent]
           [else 'unknown]))
       (if (memq norm-kind '(purification-nova nova corrosive-bile bile
                             psi-storm storm blinding-cloud nuke-persistent))
           (let ([r (if (dyn-hash-has-key? ef 'radius)
                        (max 1.25 (safe-finite-real (dyn-hash-ref ef 'radius 2.0) 2.0))
                        (case norm-kind
                          [(purification-nova nova) 2.25]
                          [(corrosive-bile bile)    1.5]
                          [(nuke-persistent)        8.0]
                          [else                     2.25]))]
                 [exp (safe-exact-int (dyn-hash-ref ef 'expires-frame 0) 0)])
             (if (or (<= exp 0) (>= exp current-frame))
                 (cons (danger-zone norm-kind
                                    (u-x ef)
                                    (u-y ef)
                                    r
                                    (if (> exp 0) exp (+ current-frame 30)))
                       acc)
                 acc))
           acc)]
      [else acc])))

;; True when point `(x, y)` lies inside (or within `margin` of) any active danger zone.
(: point-in-danger-zones? (->* (Real Real (Listof danger-zone)) (Real) Boolean))
(define (point-in-danger-zones? x y zones [margin 0.35])
  (define fx (->float x))
  (define fy (->float y))
  (define fm (->float margin))
  (for/or : Boolean ([dz (in-list zones)])
    (<= (dist-2d fx fy (danger-zone-x dz) (danger-zone-y dz))
        (+ (danger-zone-radius dz) fm))))

(struct tr-enemy-rec
  ([x : Float]
   [y : Float]
   [combat? : Boolean]
   [gdps>0? : Boolean]
   [geff-r : Float]
   [geff-r2 : Float]
   [adps>0? : Boolean]
   [aeff-r : Float]
   [aeff-r2 : Float]
   [static-aa? : Boolean]
   [cyclone? : Boolean]
   [channel-damage : Float]
   [landing-aa-range : Float]))

(struct tr-save-cand
  ([u : Any]
   [tag : Integer]
   [ut : Symbol]
   [sz : Integer]
   [x : Float]
   [y : Float]
   [in-aoe? : Boolean]
   [score : Float]))

(define current-fleet-enemy-recs : (Parameterof (Option (Listof tr-enemy-rec)))
  (make-parameter #f))
(define current-fleet-save-cands : (Parameterof (Option (Listof tr-save-cand)))
  (make-parameter #f))

(: build-fleet-enemy-recs (-> (Listof Any) (Listof tr-enemy-rec)))
(define (build-fleet-enemy-recs enemy-units)
  (for/list : (Listof tr-enemy-rec) ([e (in-list enemy-units)] #:when (u-alive? e))
    (fleet-enemy-rec e)))

;; Each transport has its own local contacts. Share weapon calculations
;; only for identical observations in this frame, never across frames.
(struct flight-threats ([records : (Listof tr-enemy-rec)]))
(define-type FlightContacts (U flight-threats (Listof Any)))
(: make-flight-threat-lookup (-> (-> (Listof Any) flight-threats)))
(define (make-flight-threat-lookup)
  (define seen : (HashTable Any tr-enemy-rec) (make-hasheq))
  (lambda ([enemies : (Listof Any)])
    (flight-threats
     (for/list : (Listof tr-enemy-rec) ([e (in-list enemies)] #:when (u-alive? e))
       (hash-ref! seen e (lambda () (fleet-enemy-rec e)))))))

(: flight-enemy-recs (-> FlightContacts (Listof tr-enemy-rec)))
(define (flight-enemy-recs contacts)
  (if (flight-threats? contacts)
      (flight-threats-records contacts)
      (or (current-fleet-enemy-recs) (build-fleet-enemy-recs contacts))))

(: fleet-enemy-rec (-> Any tr-enemy-rec))
(define (fleet-enemy-rec e)
  (define et (exact-unit-type e))
  (define stats (cached-unit-combat-stats et))
  (define gdps (safe-finite-real (hash-ref stats 'ground-dps (lambda () 0.0)) 0.0))
  (define adps (safe-finite-real (hash-ref stats 'air-dps (lambda () 0.0)) 0.0))
  (define grng (if (> gdps 0.0)
                   (+ (max 1.5 (safe-finite-real (hash-ref stats 'ground-range (lambda () 0.0)) 0.0)) 0.75)
                   0.0))
  (define arng (if (> adps 0.0)
                   (+ (max 1.5 (safe-finite-real (hash-ref stats 'air-range (lambda () 0.0)) 0.0)) 0.75)
                   0.0))
  (tr-enemy-rec (u-x e)
                (u-y e)
                (not (memq et '(larva egg observer overlord changeling)))
                (> gdps 0.0) grng (* grng grng)
                (> adps 0.0) arng (* arng arng)
                (and (static-aa-structure-sym? et) #t)
                (eq? et 'cyclone)
                (* adps (max flight-seconds
                             (safe-finite-real (hash-ref stats 'weapon-period (lambda () 0.0)) 0.0)))
                ;; The transport radius depends on which hull is landing.
                (if (and (> adps 0.0) (u-completed? e)
                         (or (not (eq? et 'photon-cannon))
                             (dyn-hash-ref e 'powered? (dyn-hash-ref e 'is-powered #t)))
                         (or (static-aa-structure-sym? et)
                             (and (not (eq? (dyn-hash-ref e 'snapshot? #f) #t))
                                  (equal? (dyn-hash-ref e 'display-type 1) 1)))
                         (not (eq? (dyn-hash-ref e 'hallucination? #f) #t)))
                    (+ (safe-finite-real (hash-ref stats 'air-range (lambda () 0.0)) 0.0)
                       (unit-collision-radius et))
                    0.0)))

(: covers-air? (-> tr-enemy-rec Float Float Float Boolean))
(define (covers-air? e x y radius)
  (and (> (tr-enemy-rec-landing-aa-range e) 0.0)
       (<= (+ (sqr (- x (tr-enemy-rec-x e))) (sqr (- y (tr-enemy-rec-y e))))
           (sqr (+ radius (tr-enemy-rec-landing-aa-range e))))))

;; Estimate exposure during one unload channel. Count a slow weapon's
;; first shot even when its firing period exceeds the channel duration.
(define flight-seconds
  (/ (->float TRANSPORT-UNLOAD-CHANNEL-LOCK-FRAMES) (->float SC2-FRAMES-PER-SECOND-INT)))

(: transport-loaded? (-> Any Boolean))
(define (transport-loaded? u)
  (or (positive? (u-cargo-space-taken u)) (pair? (extract-passenger-tags u))))

;; Do not approach or reserve a new passenger when the next observation
;; would require an emergency dump. Existing cargo still needs drop orders.
(: transport-fit-for-pickup? (-> Any Boolean))
(define (transport-fit-for-pickup? u)
  (and (not (fp-cyclone-lock-active? u))
       (>= (u-hp-ratio u) EMERGENCY-DUMP-HP-RATIO)
       (not (transport-has-active-unload-order? u))))

;; Passenger-driven rescues share the carrier's admissibility checks.
(: transport-can-board? (-> Any Symbol Boolean))
(define (transport-can-board? u passenger)
  (and (transport-race-accepts-unit? (exact-unit-type u) passenger)
       (<= (+ (u-cargo-space-taken u) (unit-cargo-size passenger))
           TRANSPORT-MAX-CARGO-CAPACITY)
       (transport-fit-for-pickup? u)))

(: flight-danger (-> Any (Listof tr-enemy-rec) (-> Float Float Float)))
(define (flight-danger u threats)
  (define sym (exact-unit-type u))
  (define radius (unit-collision-radius sym))
  (define loaded? (transport-loaded? u))
  (define fragile? (<= (u-hp-ratio u) 0.50)) ; governor-param: raid evacuation threshold
  (define empty-support? (and (not loaded?) (eq? sym 'medivac)))
  (define isolated? (and empty-support? (not (dyn-hash-ref u 'pickup-nearby? #t))))
  (define health (u-total-ehp u))
  (lambda ([x : Float] [y : Float])
    (define-values (damage fixed?)
      (for/fold ([total : Float 0.0] [fixed? : Boolean #f])
                ([e (in-list threats)] #:when (covers-air? e x y radius))
        (values (+ total (tr-enemy-rec-channel-damage e))
                (or fixed? (tr-enemy-rec-static-aa? e)))))
    ;; Entering lethal fire to collect the first passenger has the
    ;; same cost as crossing it with cargo already aboard.
    (if (or fragile? isolated? (>= damage health)
            (and fixed? empty-support?))
        damage 0.0)))

;; Recheck near-term flight, including a clipped or rounded destination.
;; Do not cancel movement that takes a ship out of a firing arc.
(: approaching-fire? (-> Any (-> Float Float Float) Float Float Float Boolean))
(define (approaching-fire? u danger here tx ty)
  (define x (u-x u))
  (define y (u-y u))
  (define d (dist-2d x y tx ty))
  (define sym (exact-unit-type u))
  (define stats (cached-unit-combat-stats sym))
  (define speed (safe-finite-real (hash-ref stats 'speed (lambda () 0.0)) 0.0))
  (define (worse-at? [distance : Float]) : Boolean
    (define k (min 1.0 (/ distance d)))
    (> (danger (+ x (* k (- tx x))) (+ y (* k (- ty y)))) here))
  (and (> d 0.0)
       ;; Keep the near samples even under boost. A short firing arc
       ;; can lie entirely between the ship and its boosted endpoint.
       (or (worse-at? speed)
           (worse-at? (* speed flight-seconds))
           (and (eq? sym 'medivac)
                (> d (* speed flight-seconds))
                (fp-medivac-boosted? u)
                (worse-at? (* 5.95 flight-seconds)))))) ; physics: boosted Medivac tiles per second

(: transport-unsafe-route? (-> Any FlightContacts Float Float Boolean))
(define (transport-unsafe-route? u enemies tx ty)
  (define danger (flight-danger u (flight-enemy-recs enemies)))
  (approaching-fire? u danger (danger (u-x u) (u-y u)) tx ty))

;; An in-range load does not require the transport to fly to its passenger.
(: unsafe-pickup-approach? (-> Any (Listof Any) Float Float Boolean))
(define (unsafe-pickup-approach? u enemies tx ty)
  (and (> (dist-2d (u-x u) (u-y u) tx ty) (transport-pickup-range (exact-unit-type u)))
       (transport-unsafe-route? u enemies tx ty)))

(struct flight-escape ([destination : point2d] [under-fire? : Boolean] [abort-approach? : Boolean]))
(: transport-breakaway (-> Any FlightContacts (Option flight-escape)))
(define (transport-breakaway u enemies)
  (define sym (exact-unit-type u))
  (and (memq sym '(medivac warp-prism overlord-transport))
       (let* ([x (u-x u)] [y (u-y u)]
              [threats (flight-enemy-recs enemies)]
              [danger (flight-danger u threats)]
              [here (danger x y)]
              ;; The buff identifies the victim. Only extend the reach
              ;; of a visible Cyclone that could be sustaining this lock.
              [locked? (fp-cyclone-lock-active? u)]
              [ability (dyn-hash-ref u 'order-ability-id 0)]
              [tx (dyn-hash-ref u 'order-target-x #f)]
              [ty (dyn-hash-ref u 'order-target-y #f)])
         ;; SC2 reports UnloadAllAt during flight too. A point beyond the
         ;; hull still requires travel. A self drop has no such approach.
         (define abort-approach? : Boolean
           (and (memv ability '(396 913 1408 3669))
                ;; The wire gives a point order an explicit zero target tag.
                ;; Keep the lock when the target type is unknown.
                (equal? (dyn-hash-ref u 'order-target-id #f) 0)
                (real? tx) (real? ty)
                (> (dist-2d x y (->float tx) (->float ty)) (unit-collision-radius sym))
                (approaching-fire? u danger here (->float tx) (->float ty))))
         (define (tether? [e : tr-enemy-rec]) : Boolean
           (and locked? (tr-enemy-rec-cyclone? e)
                (> (tr-enemy-rec-landing-aa-range e) 0.0)
                (<= (dist-2d x y (tr-enemy-rec-x e) (tr-enemy-rec-y e))
                    FP-CYCLONE-TETHER-BREAK-RANGE)))
         (and (or (> here 0.0)
                  (and locked? (ormap tether? threats))
                  abort-approach?
                  (and (memv ability '(16 19 23 3674 3794))
                       (real? tx) (real? ty)
                       (approaching-fire? u danger here (->float tx) (->float ty))))
              (let ()
                ;; Check clearance at the first step and the destination.
                ;; Include weapons just outside the current firing arc.
                (define (clearance [px : Float] [py : Float]) : Float
                  (for/fold ([d : Float +inf.0]) ([e (in-list threats)]
                                                  #:when (> (tr-enemy-rec-landing-aa-range e) 0.0))
                    (min d (- (dist-2d px py (tr-enemy-rec-x e) (tr-enemy-rec-y e))
                              (if (tether? e) FP-CYCLONE-TETHER-BREAK-RANGE
                                  (tr-enemy-rec-landing-aa-range e))))))
                (define drop? (or (> here 0.0)
                                  (and locked? (<= (u-hp-ratio u) EMERGENCY-DUMP-HP-RATIO))))
                (for/fold ([best : (Option flight-escape) #f] [score : Float -inf.0] #:result best)
                          ([i (in-range 8)]) ; geometry: eight compass directions
                  (define rad (* i 0.7853981633974483)) ; geometry: pi / 4
                  (define pt (clamp-playable-pt (+ x (* 9.0 (cos rad))) ; physics: three minimap cells
                                                (+ y (* 9.0 (sin rad)))))
                  (define px (point2d-x pt))
                  (define py (point2d-y pt))
                  (define s (+ (clearance (+ x (/ (- px x) 3.0)) (+ y (/ (- py y) 3.0)))
                               (clearance px py))) ; geometry: first cell and final cell
                  (if (> s score) (values (flight-escape pt drop? abort-approach?) s) (values best score))))))))

;; Resolve this before raid, ferry or rescue planners can reserve a passenger.
;; The fallback coordinates also let an offscreen ship escape until the
;; camera can issue a self-targeted unload.
(: transport-emergency-order
   (-> Any FlightContacts (Option transport-tracker) Integer (Listof danger-zone)
       (Option transport-directive)))
(define (transport-emergency-order u enemies tr frame zones)
  (define tag (u-tag u))
  (define sym (exact-unit-type u))
  (define escape (transport-breakaway u enemies))
  (and escape
       (let* ([cargo (extract-passenger-tags u)]
              [loaded? (or (pair? cargo) (> (u-cargo-space-taken u) 0))]
              [pt (flight-escape-destination escape)] [x (point2d-x pt)] [y (point2d-y pt)])
         (cond
           [(and (flight-escape-abort-approach? escape) (not (cargo-draining? tr tag frame)))
            (transport-directive tag sym 'hold-and-reposition 'move 16
                                 tag cargo x y 'escape-anti-air)]
           [(and loaded? (transport-unload-channel-locked? u tr tag frame)) #f]
           [(and loaded? (flight-escape-under-fire? escape) (u-ground-safe? u)
                 (not (point-in-danger-zones? (u-x u) (u-y u) zones 0.35)) ; physics: normal drop margin
                 (or (not tr) (zero? (transport-tracker-unload-cooldown tr tag frame))))
            (transport-directive tag sym 'transport-drop-moving 'transport-drop-moving
                                 (transport-unload-ability-id sym) tag cargo x y 'escape-anti-air)]
           [else (transport-directive tag sym 'hold-and-reposition 'move 16
                                      tag cargo x y 'escape-anti-air)]))))

;; Counts living enemy attackers currently within effective weapon reach of unit `u`.
(: count-attackers-in-range (-> Any (Listof Any) Integer))
(define (count-attackers-in-range u enemy-units)
  (define ux (u-x u))
  (define uy (u-y u))
  (define u-air? (u-flying? u))
  (define pre-e (current-fleet-enemy-recs))
  (cond
    [pre-e
     (for/sum : Integer ([r (in-list pre-e)])
       (define ok? (if u-air? (tr-enemy-rec-adps>0? r) (tr-enemy-rec-gdps>0? r)))
       (if (not ok?)
           0
           (let ([eff-rng (if u-air? (tr-enemy-rec-aeff-r r) (tr-enemy-rec-geff-r r))]
                 [eff-r2 (if u-air? (tr-enemy-rec-aeff-r2 r) (tr-enemy-rec-geff-r2 r))]
                 [dx (- ux (tr-enemy-rec-x r))]
                 [dy (- uy (tr-enemy-rec-y r))])
             (if (and (<= (abs dx) eff-rng)
                      (<= (abs dy) eff-rng)
                      (<= (+ (* dx dx) (* dy dy)) eff-r2))
                 1
                 0))))]
    [else
     (define dps-key (if u-air? 'air-dps 'ground-dps))
     (define rng-key (if u-air? 'air-range 'ground-range))
     (for/sum : Integer ([e (in-list enemy-units)]
                         #:when (u-alive? e))
       (define et (exact-unit-type e))
       (define stats (cached-unit-combat-stats et))
       (define dps (safe-finite-real (hash-ref stats dps-key (lambda () 0.0)) 0.0))
       (if (<= dps 0.0)
           0
           (let* ([rng (safe-finite-real (hash-ref stats rng-key (lambda () 0.0)) 0.0)]
                  [eff-rng (+ (max 1.5 rng) 0.75)]
                  [dx (- ux (u-x e))]
                  [dy (- uy (u-y e))])
             (if (and (<= (abs dx) eff-rng)
                      (<= (abs dy) eff-rng)
                      (<= (+ (* dx dx) (* dy dy)) (* eff-rng eff-rng)))
                 1
                 0))))]))

(: nearest-enemy-combat-dist (-> Real Real (Listof Any) Float))
(define (nearest-enemy-combat-dist x y enemy-units)
  (define fx (->float x))
  (define fy (->float y))
  (define pre-e (current-fleet-enemy-recs))
  (define best-d2 : Float
    (cond
      [pre-e
       (for/fold ([best : Float +inf.0])
                 ([r (in-list pre-e)]
                  #:when (tr-enemy-rec-combat? r))
         (define dx (- fx (tr-enemy-rec-x r)))
         (define dy (- fy (tr-enemy-rec-y r)))
         (min best (+ (* dx dx) (* dy dy))))]
      [else
       (for/fold ([best : Float +inf.0])
                 ([e (in-list enemy-units)]
                  #:when (u-alive? e))
         (define et (exact-unit-type e))
         (if (memq et '(larva egg observer overlord changeling))
             best
             (let ([dx (- fx (u-x e))]
                   [dy (- fy (u-y e))])
               (min best (+ (* dx dx) (* dy dy))))))]))
  (if (infinite? best-d2) +inf.0 (->float (sqrt (max 0.0 best-d2)))))

;; =============================================================================
;; 1. Combat Save-Pickup Priority & Execution
;; =============================================================================

;; W9-TAC-5-rt: Detect units actively channeling Steady Targeting (2714) or other
;; protected spell channels so Medivacs do not cancel a 170-damage Snipe at standoff!
(: u-channeling-protected-order? (-> Any Boolean))
(define (u-channeling-protected-order? u)
  (cond
    [(not (hash? u)) #f]
    [else
     (define top-ab (safe-exact-int (dyn-hash-ref u 'order-ability-id 0) 0))
     (define top-ab2 (safe-exact-int (dyn-hash-ref u 'ability-id 0) 0))
     (define top-sym (dyn-hash-ref u 'order #f))
     (define orders-raw (dyn-hash-ref u 'orders '()))
     (define ord-list : (Listof Any)
       (cond
         [(list? orders-raw) orders-raw]
         [(vector? orders-raw) (vector->list orders-raw)]
         [else '()]))
     (define (chan-ab? [ab : Integer]) : Boolean
       (or (= ab 2714) ;; Ghost Steady Targeting (Snipe channel)
           (= ab 249)  ;; Infestor Neural Parasite channel
           (= ab 401)  ;; Battlecruiser Yamato Gun channel
           (= ab 1622))) ;; Ghost Nuke Calldown channel
     (or (chan-ab? top-ab)
         (chan-ab? top-ab2)
         (and (symbol? top-sym)
              (not (not (memq top-sym '(steady-targeting snipe neural-parasite yamato-gun nuke-calldown)))))
         (for/or : Boolean ([ord (in-list ord-list)])
           (cond
             [(exact-integer? ord) (chan-ab? ord)]
             [(hash? ord)
              (define id1 (safe-exact-int (dyn-hash-ref ord 'ability-id 0) 0))
              (define id2 (safe-exact-int (dyn-hash-ref ord 'ability_id 0) 0))
              (or (chan-ab? id1) (chan-ab? id2))]
             [else #f])))]))

(: ally-base-save-priority (-> Any Symbol Integer (Listof Any) (Listof danger-zone) (Values Float Boolean)))
(define (ally-base-save-priority ally-u ut sz enemy-units zones)
  (define has-zones? (pair? zones))
  (define high-val? (not (not (memq ut SAVE-HIGH-VALUE-SYMS))))
  (define is-disr? (eq? ut 'disruptor))
  (cond
    [(or (and (not has-zones?) (not is-disr?) (not high-val?))
         (> sz TRANSPORT-MAX-CARGO-CAPACITY)
         (memq ut '(siege-tank-sieged widow-mine-burrowed lurker-burrowed lurker-mp-burrowed larva egg))
         (eq? (dyn-hash-ref ally-u 'burrowed #f) #t)
         (eq? (dyn-hash-ref ally-u 'is-burrowed #f) #t)
         (not (u-alive? ally-u)))
     (values 0.0 #f)]
    [else
     (define ux (u-x ally-u))
     (define uy (u-y ally-u))
     (define in-aoe? (and has-zones? (point-in-danger-zones? ux uy zones 0.35)))
     (define channel-standoff-protected?
       (and (not in-aoe?)
            (u-channeling-protected-order? ally-u)
            (> (nearest-enemy-combat-dist ux uy enemy-units) 3.5)))
     (define disruptor-cd-danger?
       (and is-disr?
            (not (u-nova-ready? ally-u))
            (<= (nearest-enemy-combat-dist ux uy enemy-units) 9.0)))
     (cond
       [(or channel-standoff-protected?
            (not (or in-aoe? disruptor-cd-danger? high-val?)))
        (values 0.0 #f)]
       [else
        (define hp-rat (if (or in-aoe? disruptor-cd-danger?) 1.0 (u-hp-ratio ally-u)))
        (define critical-bio? (not (not (memq ut SAVE-CRITICAL-BIO-SYMS))))
        (define save-hp-thresh
          (if critical-bio? SAVE-CRITICAL-BIO-HP-RATIO SAVE-UNDER-FIRE-HP-RATIO))
        (define bruised-hp-thresh
          (if critical-bio? SAVE-CRITICAL-BIO-HP-RATIO SAVE-BRUISED-HP-RATIO))
        (define need-rescue?
          (or in-aoe?
              disruptor-cd-danger?
              (and high-val? (< hp-rat save-hp-thresh))))
        (cond
          [(or (not need-rescue?)
               (u-flying? ally-u)
               (u-structure? ally-u))
           (values 0.0 #f)]
          [else
           (define bruised?
             (and high-val?
                  (let ([r (if (or in-aoe? disruptor-cd-danger?) (u-hp-ratio ally-u) hp-rat)])
                    (or (< r bruised-hp-thresh)
                        (and (< r save-hp-thresh)
                             (>= (count-attackers-in-range ally-u enemy-units) 2))))))
           (if (or in-aoe? disruptor-cd-danger? bruised?)
               (let* ([r (if (or in-aoe? disruptor-cd-danger?) (u-hp-ratio ally-u) hp-rat)]
                      [value-bonus (exact->inexact (max 50 (+ (sc2-min-cost ut) (sc2-gas-cost ut))))])
                 (values (+ (if in-aoe? 1500.0 0.0)
                            (if disruptor-cd-danger? 1100.0 0.0)
                            (if bruised? (* 900.0 (- 1.0 r)) 0.0)
                            (* 0.5 value-bonus))
                         in-aoe?))
               (values 0.0 #f))])])]))

(: build-fleet-save-cands (-> (Listof Any) (Listof Any) (Listof danger-zone) (Listof tr-save-cand)))
(define (build-fleet-save-cands ally-units enemy-units zones)
  (define has-zones? (pair? zones))
  (for/fold ([acc : (Listof tr-save-cand) '()] #:result (reverse acc))
            ([a (in-list ally-units)])
    (define ut (exact-unit-type a))
    (cond
      [(and (not has-zones?)
            (not (eq? ut 'disruptor))
            (not (memq ut SAVE-HIGH-VALUE-SYMS)))
       acc]
      [else
       (define sz (unit-cargo-size ut))
       (define-values (sc in-aoe?) (ally-base-save-priority a ut sz enemy-units zones))
       (if (> sc 0.0)
           (let ([atag (u-tag a)])
             (if (> atag 0)
                 (cons (tr-save-cand a atag ut sz (u-x a) (u-y a) in-aoe? sc) acc)
                 acc))
           acc)])))

;; Scores a friendly unit's save-pickup urgency (<= 0.0 if rescue is not warranted).
(: save-pickup-candidate-priority
   (-> Symbol Any (Listof Any) (Listof danger-zone) Integer Float))
(define (save-pickup-candidate-priority tr-sym ally-u enemy-units zones cargo-free)
  (define ut (exact-unit-type ally-u))
  (define sz (unit-cargo-size ut))
  (cond
    [(or (> sz cargo-free)
         (not (transport-race-accepts-unit? tr-sym ut)))
     0.0]
    [else
     (define-values (sc _in-aoe?) (ally-base-save-priority ally-u ut sz enemy-units zones))
     sc]))

(: find-save-pickup-target
   (-> Any Symbol (Listof Any) (Listof Any) (Listof danger-zone) (Values (Option Any) Symbol)))
(define (find-save-pickup-target tr-u tr-sym ally-units enemy-units zones)
  (define cargo-used (u-cargo-space-taken tr-u))
  (define cargo-free (max 0 (- TRANSPORT-MAX-CARGO-CAPACITY cargo-used)))
  (define pre-cands (current-fleet-save-cands))
  (cond
    [(or (<= cargo-free 0)
         (and (not (current-fleet-enemy-recs)) (transport-breakaway tr-u enemy-units)))
     (values #f 'none)]
    [pre-cands
     (if (null? pre-cands)
         (values #f 'none)
         (let ([tx (u-x tr-u)]
               [ty (u-y tr-u)]
               [tr-tag (u-tag tr-u)]
               [carried-tags : (Listof Integer) (extract-passenger-tags tr-u)]
               [r2 (* TRANSPORT-SAVE-SEARCH-RADIUS TRANSPORT-SAVE-SEARCH-RADIUS)])
           (for/fold ([best : (Option Any) #f]
                      [best-sc : Float 0.0]
                      [best-ut : Symbol 'unknown]
                      [best-aoe? : Boolean #f]
                      #:result
                      (if best
                          (values best
                                  (cond
                                    [best-aoe? 'save-pickup-aoe-danger-zone]
                                    [(eq? best-ut 'disruptor) 'save-pickup-disruptor-nova-cooldown]
                                    [else 'save-pickup-bruised-high-value]))
                          (values #f 'none)))
                     ([c (in-list pre-cands)])
             (define atag (tr-save-cand-tag c))
             (define sc (tr-save-cand-score c))
             (if (and (> sc best-sc)
                      (not (= atag tr-tag))
                      (not (memv atag carried-tags))
                      (<= (tr-save-cand-sz c) cargo-free)
                      (transport-race-accepts-unit? tr-sym (tr-save-cand-ut c)))
                 (let ([dx (- tx (tr-save-cand-x c))]
                       [dy (- ty (tr-save-cand-y c))])
                   (if (and (<= (abs dx) TRANSPORT-SAVE-SEARCH-RADIUS)
                            (<= (abs dy) TRANSPORT-SAVE-SEARCH-RADIUS)
                            (<= (+ (* dx dx) (* dy dy)) r2)
                            (not (unsafe-pickup-approach? tr-u enemy-units
                                                          (tr-save-cand-x c) (tr-save-cand-y c))))
                       (values (tr-save-cand-u c) sc (tr-save-cand-ut c) (tr-save-cand-in-aoe? c))
                       (values best best-sc best-ut best-aoe?)))
                 (values best best-sc best-ut best-aoe?)))))]
    [else
     (define tx (u-x tr-u))
     (define ty (u-y tr-u))
     (define tr-tag (u-tag tr-u))
     (define carried-tags : (Listof Integer) (extract-passenger-tags tr-u))
     (for/fold ([best : (Option Any) #f]
                [best-sc : Float 0.0]
                #:result
                (if best
                    (let ([reason
                           (cond
                             [(point-in-danger-zones? (u-x best) (u-y best) zones 0.35)
                              'save-pickup-aoe-danger-zone]
                             [(eq? (exact-unit-type best) 'disruptor)
                              'save-pickup-disruptor-nova-cooldown]
                             [else
                              'save-pickup-bruised-high-value])])
                      (values best reason))
                    (values #f 'none)))
               ([a (in-list ally-units)])
       (define atag (u-tag a))
       (if (or (<= atag 0)
               (= atag tr-tag)
               (memv atag carried-tags))
           (values best best-sc)
           (let ([ax (u-x a)]
                 [ay (u-y a)])
             (if (or (> (abs (- tx ax)) TRANSPORT-SAVE-SEARCH-RADIUS)
                     (> (abs (- ty ay)) TRANSPORT-SAVE-SEARCH-RADIUS)
                     (> (dist-2d tx ty ax ay) TRANSPORT-SAVE-SEARCH-RADIUS))
                 (values best best-sc)
                 (let ([sc (save-pickup-candidate-priority tr-sym a enemy-units zones cargo-free)])
                   (if (and (> sc best-sc) (not (unsafe-pickup-approach? tr-u enemy-units ax ay)))
                       (values a sc)
                       (values best best-sc)))))))]))

;; Zero-DPS-Loss Weapon-Backswing WarpPrism Juggle:
;; Schedules frame-exact pickup (`3668`) for `8-14f` (-> `913` unload on cooldown reset)
;; when an `immortal`, `archon`, or `colossus` within `5.0t` of an unphased `warp-prism`
;; has `weapon-cooldown >= 10` AND incoming projectile/Corrosive-Bile threat or `ehp-ratio <= 0.75`.
(: evaluate-warp-prism-backswing-juggle
   (->* (Any (Listof Any) (Listof Any))
        (#:tracker (Option transport-tracker)
         #:current-frame Integer
         #:danger-zones (Listof danger-zone)
         #:effects (Listof Any))
        (Option transport-directive)))
(define (evaluate-warp-prism-backswing-juggle
         tr-u ally-units enemy-units
         #:tracker [tr #f]
         #:current-frame [current-frame 0]
         #:danger-zones [explicit-zones '()]
         #:effects [effects '()])
  (define tr-sym (exact-unit-type tr-u))
  (define tr-tag (u-tag tr-u))
  (cond
    [(or (not (u-alive? tr-u))
         (<= tr-tag 0)
         (not (eq? tr-sym 'warp-prism))
         (not (transport-fit-for-pickup? tr-u)))
     #f]
    [else
     (define zones
       (if (null? effects)
           explicit-zones
           (append explicit-zones (collect-active-danger-zones enemy-units effects current-frame))))
     (define cargo-used (u-cargo-space-taken tr-u))
     (define cargo-free (max 0 (- TRANSPORT-MAX-CARGO-CAPACITY cargo-used)))
     (define carried-tags (extract-passenger-tags tr-u))
     (define load-cd-ok?
       (or (not tr)
           (= (transport-tracker-load-cooldown tr tr-tag current-frame) 0)
           (let ([last-bs-u (hash-ref (get-backswing-last-unload-ht tr) tr-tag (lambda () #f))])
             (and last-bs-u (>= (- current-frame last-bs-u) 10)))))
     (cond
       [(or (<= cargo-free 0) (not load-cd-ok?)) #f]
       [else
        (define tx (u-x tr-u))
        (define ty (u-y tr-u))
        (define-values (best-u best-wcd _best-sc)
          (for/fold ([bu : (Option Any) #f]
                     [bwcd : Integer 0]
                     [bsc : Float 0.0])
                    ([a (in-list ally-units)])
            (define ut (exact-unit-type a))
            (define atag (u-tag a))
            (cond
              [(or (<= atag 0)
                   (= atag tr-tag)
                   (memv atag carried-tags)
                   (not (memq ut '(immortal archon colossus)))
                   (not (u-alive? a))
                   (not (u-completed? a))
                   (u-channeling-protected-order? a)
                   (> (unit-cargo-size ut) cargo-free))
               (values bu bwcd bsc)]
              [else
               (define ax (u-x a))
               (define ay (u-y a))
               (define d (dist-2d tx ty ax ay))
               (define wcd (u-weapon-cooldown-frames a))
               (cond
                 ;; Strict Zero-DPS-Loss Guard: never scoop when weapon is ready (`wcd < 10`)!
                 [(or (> d WARP-PRISM-PICKUP-RANGE) (< wcd 10))
                  (values bu bwcd bsc)]
                 [else
                  (define ehp-rat (u-hp-ratio a))
                  (define in-bile-or-aoe? (point-in-danger-zones? ax ay zones 0.65))
                  (define proj-threat?
                    (or in-bile-or-aoe?
                        (eq? (dyn-hash-ref a 'incoming-projectile? #f) #t)
                        (eq? (dyn-hash-ref a 'incoming-volley? #f) #t)
                        (eq? (dyn-hash-ref a 'corrosive-bile-targeted? #f) #t)))
                  (define attackers-on-ally (count-attackers-in-range a enemy-units))
                  (define under-enemy-fire? (>= attackers-on-ally 1))
                  (if (or proj-threat? under-enemy-fire?)
                      (let ([sc (+ (if in-bile-or-aoe? 800.0 0.0)
                                   (if proj-threat? 400.0 0.0)
                                   (* 120.0 (exact->inexact attackers-on-ally))
                                   (* 300.0 (- 1.0 ehp-rat))
                                   (exact->inexact wcd))])
                        (if (> sc bsc)
                            (values a wcd sc)
                            (values bu bwcd bsc)))
                      (values bu bwcd bsc))])])))
        (cond
          [(not best-u) #f]
          [else
           (define vtag (u-tag best-u))
           (define vx (u-x best-u))
           (define vy (u-y best-u))
           (define juggle-dwell (max 8 (min 14 (- best-wcd 1))))
           (when tr
             (hash-set! (get-backswing-redrop-ht tr) tr-tag (+ current-frame juggle-dwell))
             (transport-tracker-record-pickup! tr tr-tag vtag current-frame)
             (transport-tracker-record-load! tr tr-tag current-frame))
           (transport-directive tr-tag 'warp-prism 'load-unit 'load-transport
                                LOAD-TRANSPORT-ABILITY-ID vtag (list vtag) vx vy
                                'warp-prism-weapon-backswing-pickup)])])]))

(: evaluate-save-pickup/zones
   (-> Any (Listof Any) (Listof Any) (Option transport-tracker) Integer (Listof danger-zone)
       (Option transport-directive)))
(define (evaluate-save-pickup/zones tr-u ally-units enemy-units tr current-frame zones)
  (define tr-sym (exact-unit-type tr-u))
  (define tr-tag (u-tag tr-u))
  (cond
    [(or (not (u-alive? tr-u)) (not (transport-unit-sym? tr-sym))) #f]
    [else
     (define-values (victim reason) (find-save-pickup-target tr-u tr-sym ally-units enemy-units zones))
     (cond
       [(not victim)
        (if (eq? tr-sym 'warp-prism)
            (evaluate-warp-prism-backswing-juggle
             tr-u ally-units enemy-units
             #:tracker tr #:current-frame current-frame #:danger-zones zones)
            #f)]
       [(eq? tr-sym 'warp-prism-phasing)
        (cond
          [(not (prism-can-unphase? tr tr-tag current-frame)) #f]
          [else
           ;; Unphase only after >= 44f phase dwell so WarpPrism does not oscillate on save-pickup
           (when tr
             (define p-tbl (transport-tracker-prism-phases tr))
             (define prev (hash-ref p-tbl tr-tag (lambda () #f)))
             (hash-set! p-tbl tr-tag
                        (prism-phase-rec (if prev (prism-phase-rec-phase-start-frame prev) current-frame)
                                         current-frame
                                         #f)))
           (transport-directive tr-tag tr-sym 'morph-warp-prism-transport
                                'morph-warp-prism-transport MORPH-WARP-PRISM-TRANSPORT-ABILITY-ID
                                tr-tag '() (u-x tr-u) (u-y tr-u)
                                'warp-prism-unphase-emergency-save)])]
       [else
        (define vtag (u-tag victim))
        (define vx (u-x victim))
        (define vy (u-y victim))
        (define d (dist-2d (u-x tr-u) (u-y tr-u) vx vy))
        (define p-range (transport-pickup-range tr-sym))
        (cond
          [(or (not (transport-fit-for-pickup? tr-u))
               (and tr (> (transport-tracker-load-cooldown tr tr-tag current-frame) 0)))
           #f]
          [(<= d p-range)
           (when tr
             (transport-tracker-record-pickup! tr tr-tag vtag current-frame)
             (transport-tracker-record-load! tr tr-tag current-frame))
           (transport-directive tr-tag tr-sym 'load-unit 'load-transport
                                LOAD-TRANSPORT-ABILITY-ID vtag (list vtag) vx vy reason)]
          [else
           (transport-directive tr-tag tr-sym 'approach-save-pickup 'move
                                16 vtag (list vtag) vx vy reason)])])]))

;; Evaluates combat save-pickup for a transport (`5.0` WarpPrism vs `1.5` Medivac/Dropperlord).
(: evaluate-save-pickup
   (->* (Any (Listof Any) (Listof Any))
        (#:tracker (Option transport-tracker)
         #:current-frame Integer
         #:danger-zones (Listof danger-zone)
         #:effects (Listof Any))
        (Option transport-directive)))
(define (evaluate-save-pickup tr-u ally-units enemy-units
                              #:tracker [tr #f]
                              #:current-frame [current-frame 0]
                              #:danger-zones [explicit-zones '()]
                              #:effects [effects '()])
  (define tr-sym (exact-unit-type tr-u))
  (cond
    [(or (not (u-alive? tr-u)) (not (transport-unit-sym? tr-sym))) #f]
    [else
     (define zones (append explicit-zones (collect-active-danger-zones enemy-units effects current-frame)))
     (evaluate-save-pickup/zones tr-u ally-units enemy-units tr current-frame zones)]))

;; =============================================================================
;; 2. Safe Rear-Offset Drop, Pro Moving Self-Drop (`#115`) & 672f Ceiling
;; =============================================================================

(define current-raid-goals : (Parameterof (Immutable-HashTable Integer (Pairof Float Float)))
  (make-parameter (ann (hasheqv) (Immutable-HashTable Integer (Pairof Float Float)))))
(define current-fleet-front-xy : (Parameterof (Option (Pairof Float Float)))
  (make-parameter #f))
(define current-fleet-safe-drop : (Parameterof (Option point2d))
  (make-parameter #f))

(: compute-ally-ground-anchor (-> (Listof Any) (Option (Pairof Float Float))))
(define (compute-ally-ground-anchor ally-units)
  (define-values (acount ax-sum ay-sum)
    (for/fold ([n : Integer 0] [sx : Float 0.0] [sy : Float 0.0])
              ([a (in-list ally-units)]
               #:when (and (u-alive? a)
                           (not (u-flying? a))
                           (not (u-structure? a))
                           (not (transport-unit-sym? (exact-unit-type a)))))
      (values (add1 n) (+ sx (u-x a)) (+ sy (u-y a)))))
  (if (> acount 0)
      (cons (/ ax-sum (->float acount)) (/ ay-sum (->float acount)))
      #f))

(: compute-ally-front-anchor (-> (Listof Any) (Listof Any) Real Real (Values Float Float)))
(define (compute-ally-front-anchor ally-units enemy-units fallback-x fallback-y)
  (define anchor (compute-ally-ground-anchor ally-units))
  (if anchor
      (values (car anchor) (cdr anchor))
      (values (->float fallback-x) (->float fallback-y))))

;; =============================================================================
;; Static-AA (Spore / Turret / Cannon) 7.5t Avoidance & Active-Fight Cargo Cap
;; =============================================================================

(: static-aa-structure-sym? (-> Symbol Boolean))
(define (static-aa-structure-sym? sym)
  (not (not (memq sym '(spore-crawler missile-turret photon-cannon)))))

(: collect-static-aa-pts (-> (Listof Any) (Listof (Pairof Float Float))))
(define (collect-static-aa-pts enemy-units)
  (for/list : (Listof (Pairof Float Float))
            ([e (in-list enemy-units)]
             #:when (and (u-alive? e)
                         (not (eq? (dyn-hash-ref e 'snapshot? #f) #t))
                         (static-aa-structure-sym? (exact-unit-type e))))
    (cons (u-x e) (u-y e))))

(: point-safe-from-static-aa? (->* (Real Real (Listof (Pairof Float Float))) (Real) Boolean))
(define (point-safe-from-static-aa? x y static-aa-pts [avoid-r STATIC-AA-AVOID-RADIUS])
  (define fx (->float x))
  (define fy (->float y))
  (define fr (->float avoid-r))
  (for/and : Boolean ([p (in-list static-aa-pts)])
    (>= (dist-2d fx fy (car p) (cdr p)) fr)))

;; Finds a drop point outside `7.5t` of all static-AA structures, preferring the
;; safe side of the mineral line (closest to safe workers / original drop target).
(: compute-safe-static-aa-drop-pt
   (-> Float Float Float Float (Listof Any) (Listof (Pairof Float Float)) (Values Float Float)))
(define (compute-safe-static-aa-drop-pt raw-x raw-y tr-x tr-y workers static-aa-pts)
  (cond
    [(or (null? static-aa-pts)
         (point-safe-from-static-aa? raw-x raw-y static-aa-pts STATIC-AA-AVOID-RADIUS))
     (values raw-x raw-y)]
    [else
     (define safe-workers : (Listof Any)
       (for/list : (Listof Any)
                 ([w (in-list workers)]
                  #:when (point-safe-from-static-aa? (u-x w) (u-y w) static-aa-pts STATIC-AA-AVOID-RADIUS))
         w))
     (define safe-w-pt : (Option point2d)
       (if (pair? safe-workers)
           (let* ([nw (exact->inexact (length safe-workers))]
                  [wx (/ (for/fold ([s : Float 0.0]) ([w (in-list safe-workers)]) (+ s (u-x w))) nw)]
                  [wy (/ (for/fold ([s : Float 0.0]) ([w (in-list safe-workers)]) (+ s (u-y w))) nw)]
                  [pt (clamp-playable-pt wx wy)])
             (if (point-safe-from-static-aa? (point2d-x pt) (point2d-y pt) static-aa-pts STATIC-AA-AVOID-RADIUS)
                 pt
                 #f))
           #f))
     (cond
       [safe-w-pt
        (values (point2d-x safe-w-pt) (point2d-y safe-w-pt))]
       [else
        ;; Find the blocking static-AA turret closest to `(raw-x, raw-y)` and sample a
        ;; 16-angle ring at `7.9t` clearance (strictly >= 7.5t from ALL static-AA),
        ;; picking the safe mineral-line side closest to `(raw-x, raw-y)` (biased toward
        ;; the worker farthest from static AA if workers are present).
        (define blocking-aa
          (argmin (lambda ([p : (Pairof Float Float)]) (dist-2d raw-x raw-y (car p) (cdr p)))
                  static-aa-pts))
        (define ax (car blocking-aa))
        (define ay (cdr blocking-aa))
        (define pref-w : (Option Any)
          (if (pair? workers)
              (argmax (lambda ([w : Any])
                        (for/fold ([md : Float +inf.0]) ([p (in-list static-aa-pts)])
                          (min md (dist-2d (u-x w) (u-y w) (car p) (cdr p)))))
                      workers)
              #f))
        (define goal-x (if pref-w (u-x pref-w) raw-x))
        (define goal-y (if pref-w (u-y pref-w) raw-y))
        (define two-pi (* 2.0 (exact->inexact pi)))
        (define-values (best-pt _best-sc)
          (for/fold ([bp : (Option point2d) #f] [bsc : Float +inf.0])
                    ([k (in-range 16)])
            (define ang (* two-pi (/ (exact->inexact k) 16.0)))
            (define pt (clamp-playable-pt (+ ax (* 7.95 (->float (cos ang))))
                                          (+ ay (* 7.95 (->float (sin ang))))))
            (define px (point2d-x pt))
            (define py (point2d-y pt))
            (if (point-safe-from-static-aa? px py static-aa-pts STATIC-AA-AVOID-RADIUS)
                (let ([sc (+ (dist-2d px py goal-x goal-y)
                             (* 0.15 (dist-2d px py tr-x tr-y)))])
                  (if (< sc bsc) (values pt sc) (values bp bsc)))
                (values bp bsc))))
        (if best-pt
            (values (point2d-x best-pt) (point2d-y best-pt))
            ;; Ultimate radial push away from blocking static-AA
            (let* ([dx (- goal-x ax)]
                   [dy (- goal-y ay)]
                   [dn (dist-2d 0.0 0.0 dx dy)]
                   [ux (if (> dn 0.1) (/ dx dn) (let ([d2 (max 0.1 (dist-2d tr-x tr-y ax ay))]) (/ (- tr-x ax) d2)))]
                   [uy (if (> dn 0.1) (/ dy dn) (let ([d2 (max 0.1 (dist-2d tr-x tr-y ax ay))]) (/ (- tr-y ay) d2)))]
                   [pt (clamp-playable-pt (+ ax (* 8.2 ux)) (+ ay (* 8.2 uy)))])
              (values (point2d-x pt) (point2d-y pt))))])]))

;; Routes transport transit around any static-AA turret blocking the segment `(tx, ty) -> (gx, gy)`
;; (or exits radially if currently inside `< 7.5t` of a Spore/Turret/Cannon).
(: compute-static-aa-detour-pt
   (-> Float Float Float Float (Listof (Pairof Float Float)) (Values Float Float)))
(define (compute-static-aa-detour-pt tx ty gx gy static-aa-pts)
  (cond
    [(null? static-aa-pts) (values gx gy)]
    [else
     (define blocking : (Option (Pairof Float Float))
       (for/fold ([best : (Option (Pairof Float Float)) #f] [bd : Float +inf.0] #:result best)
                 ([p (in-list static-aa-pts)])
         (define ax (car p))
         (define ay (cdr p))
         (define d-tr (dist-2d tx ty ax ay))
         (define vx (- gx tx))
         (define vy (- gy ty))
         (define vlen2 (+ (* vx vx) (* vy vy)))
         (define clips?
           (or (< d-tr STATIC-AA-AVOID-RADIUS)
               (and (> vlen2 1.0)
                    (let* ([t (max 0.0 (min 1.0 (/ (+ (* (- ax tx) vx) (* (- ay ty) vy)) vlen2)))]
                           [cx (+ tx (* t vx))]
                           [cy (+ ty (* t vy))])
                      (< (dist-2d ax ay cx cy) STATIC-AA-AVOID-RADIUS)))))
         (if (and clips? (< d-tr bd))
             (values p d-tr)
             (values best bd))))
     (cond
       [(not blocking) (values gx gy)]
       [else
        (define ax (car blocking))
        (define ay (cdr blocking))
        (define d-tr (dist-2d tx ty ax ay))
        (cond
          ;; Currently inside `< 7.5t` static-AA danger ring -> exit radially to `8.2t` biased toward goal!
          [(< d-tr STATIC-AA-AVOID-RADIUS)
           (define rdx (- tx ax))
           (define rdy (- ty ay))
           (define rdn (max 0.1 (dist-2d 0.0 0.0 rdx rdy)))
           (define gdx (- gx ax))
           (define gdy (- gy ay))
           (define gdn (max 0.1 (dist-2d 0.0 0.0 gdx gdy)))
           (define bx (+ (* 0.70 (/ rdx rdn)) (* 0.30 (/ gdx gdn))))
           (define by (+ (* 0.70 (/ rdy rdn)) (* 0.30 (/ gdy gdn))))
           (define bn (max 0.1 (dist-2d 0.0 0.0 bx by)))
           (define pt (clamp-playable-pt (+ ax (* 8.2 (/ bx bn))) (+ ay (* 8.2 (/ by bn)))))
           (values (point2d-x pt) (point2d-y pt))]
          [else
           ;; Outside ring, but chord clips static-AA -> pick shorter safe `8.2t` perpendicular tangent
           (define vx (- gx tx))
           (define vy (- gy ty))
           (define vn (max 0.1 (dist-2d 0.0 0.0 vx vy)))
           (define nx (/ (- vy) vn))
           (define ny (/ vx vn))
           (define p1 (clamp-playable-pt (+ ax (* 8.2 nx)) (+ ay (* 8.2 ny))))
           (define p2 (clamp-playable-pt (- ax (* 8.2 nx)) (- ay (* 8.2 ny))))
           (define ok1? (point-safe-from-static-aa? (point2d-x p1) (point2d-y p1) static-aa-pts STATIC-AA-AVOID-RADIUS))
           (define ok2? (point-safe-from-static-aa? (point2d-x p2) (point2d-y p2) static-aa-pts STATIC-AA-AVOID-RADIUS))
           (define c1 (+ (dist-2d tx ty (point2d-x p1) (point2d-y p1))
                         (dist-2d (point2d-x p1) (point2d-y p1) gx gy)))
           (define c2 (+ (dist-2d tx ty (point2d-x p2) (point2d-y p2))
                         (dist-2d (point2d-x p2) (point2d-y p2) gx gy)))
           (define chosen
             (cond
               [(and ok1? (not ok2?)) p1]
               [(and ok2? (not ok1?)) p2]
               [(<= c1 c2) p1]
               [else p2]))
           (values (point2d-x chosen) (point2d-y chosen))])])]))

;; Detours a raiding transport around dense mobile AA clusters (e.g. >= 2 Queens/Hydralisks)
;; blocking the direct chord `(tx, ty) -> (gx, gy)` when heading to a mineral-line drop.
(: compute-mobile-aa-flank-detour-pt
   (-> Float Float Float Float (Listof Any) (Listof (Pairof Float Float)) (Values Float Float)))
(define (compute-mobile-aa-flank-detour-pt tx ty gx gy enemy-units static-aa-pts)
  (define vx (- gx tx))
  (define vy (- gy ty))
  (define vlen2 (+ (* vx vx) (* vy vy)))
  (cond
    [(<= vlen2 9.0) (values gx gy)]
    [else
     (define blocking-aa : (Listof (Pairof Float Float))
       (for/list : (Listof (Pairof Float Float))
                 ([e (in-list enemy-units)]
                  #:when (and (u-alive? e)
                              (not (static-aa-structure-sym? (exact-unit-type e)))
                              (anti-air-defender-sym? (exact-unit-type e))))
         (cons (u-x e) (u-y e))))
     (define-values (cx-sum cy-sum bcnt)
       (for/fold ([sx : Float 0.0] [sy : Float 0.0] [cnt : Integer 0])
                 ([p (in-list blocking-aa)])
         (define ax (car p))
         (define ay (cdr p))
         (define t (max 0.12 (min 0.88 (/ (+ (* (- ax tx) vx) (* (- ay ty) vy)) vlen2))))
         (define px (+ tx (* t vx)))
         (define py (+ ty (* t vy)))
         (if (< (dist-2d ax ay px py) 5.5)
             (values (+ sx ax) (+ sy ay) (add1 cnt))
             (values sx sy cnt))))
     (if (< bcnt 2)
         (values gx gy)
         (let* ([ax (/ cx-sum (exact->inexact bcnt))]
                [ay (/ cy-sum (exact->inexact bcnt))]
                [vn (max 0.1 (dist-2d 0.0 0.0 vx vy))]
                [nx (/ (- vy) vn)]
                [ny (/ vx vn)]
                [p1 (clamp-playable-pt (+ ax (* 8.0 nx)) (+ ay (* 8.0 ny)))]
                [p2 (clamp-playable-pt (- ax (* 8.0 nx)) (- ay (* 8.0 ny)))]
                [ok1? (point-safe-from-static-aa? (point2d-x p1) (point2d-y p1) static-aa-pts STATIC-AA-AVOID-RADIUS)]
                [ok2? (point-safe-from-static-aa? (point2d-x p2) (point2d-y p2) static-aa-pts STATIC-AA-AVOID-RADIUS)]
                [c1 (+ (dist-2d tx ty (point2d-x p1) (point2d-y p1))
                       (dist-2d (point2d-x p1) (point2d-y p1) gx gy))]
                [c2 (+ (dist-2d tx ty (point2d-x p2) (point2d-y p2))
                       (dist-2d (point2d-x p2) (point2d-y p2) gx gy))]
                [chosen (cond
                          [(and ok1? (not ok2?)) p1]
                          [(and ok2? (not ok1?)) p2]
                          [(<= c1 c2) p1]
                          [else p2])])
           (values (point2d-x chosen) (point2d-y chosen))))]))

;; Unified safe raid-drop waypoint planner for runtime & fleet callers:
;; enforces hard 7.5t static-AA exclusion (Spore/Turret/Cannon across BOTH enemy-units and
;; enemy-buildings) plus mobile-AA cluster flanking when approaching a mineral line.
;; Returns `(values nav-x nav-y safe-to-unload-now?)`.
(: compute-safe-raid-drop-waypoint
   (-> Real Real Real Real (Listof Any) (Listof Any) (Listof Any) (Values Float Float Boolean)))
(define (compute-safe-raid-drop-waypoint tx-r ty-r raw-dx-r raw-dy-r workers enemy-units enemy-buildings)
  (define tx (->float tx-r))
  (define ty (->float ty-r))
  (define raw-dx (->float raw-dx-r))
  (define raw-dy (->float raw-dy-r))
  (define all-enemies (if (null? enemy-buildings) enemy-units (append enemy-units enemy-buildings)))
  (define static-aa-pts (collect-static-aa-pts all-enemies))
  (define safe-now? (point-safe-from-static-aa? tx ty static-aa-pts STATIC-AA-AVOID-RADIUS))
  (define-values (sdx sdy)
    (if (pair? static-aa-pts)
        (compute-safe-static-aa-drop-pt raw-dx raw-dy tx ty workers static-aa-pts)
        (values raw-dx raw-dy)))
  (define-values (det-x det-y)
    (if (pair? static-aa-pts)
        (compute-static-aa-detour-pt tx ty sdx sdy static-aa-pts)
        (values sdx sdy)))
  (define-values (nav-x nav-y)
    ;; Gate mobile-AA flanking detour on an actual base/mineral-line target (`workers` or
    ;; `enemy-buildings`); pure open-field combat drops without static AA unload directly!
    (if (and (= det-x sdx) (= det-y sdy)
             (or (pair? workers) (pair? enemy-buildings)))
        (compute-mobile-aa-flank-detour-pt tx ty sdx sdy enemy-units static-aa-pts)
        (values det-x det-y)))
  (values nav-x nav-y safe-now?))

;; True when transport carries healthy combat passenger(s) (`hp-ratio >= 0.45` if detailed,
;; or combat unit cargo with `cargo-space-taken > 0`).
(: transport-has-healthy-combat-cargo? (-> Any Boolean))
(define (transport-has-healthy-combat-cargo? tr-u)
  (cond
    [(not (hash? tr-u)) (> (u-cargo-space-taken tr-u) 0)]
    [else
     (define raw (or (dyn-hash-ref tr-u 'passengers #f) (dyn-hash-ref tr-u 'cargo #f)))
     (define has-hash-pass?
       (and (list? raw)
            (for/or : Boolean ([p (in-list raw)]) (hash? p))))
     (cond
       [has-hash-pass?
        (for/or : Boolean ([p (in-list (if (list? raw) raw '()))])
          (and (hash? p)
               (not (memq (exact-unit-type p) '(scv probe drone mule)))
               (>= (u-hp-ratio p) 0.45)))]
       [else
        (define ptypes (extract-passenger-types tr-u))
        (if (pair? ptypes)
            (for/or : Boolean ([sym (in-list ptypes)])
              (not (memq sym '(scv probe drone mule))))
            (or (> (u-cargo-space-taken tr-u) 0)
                (pair? (extract-passenger-tags tr-u))))])]))

;; True when friendly ground combat allies and living enemy combat units are actively fighting near `(tx, ty)`.
(: active-combat-fight-near? (-> Float Float (Listof Any) (Listof Any) Boolean))
(define (active-combat-fight-near? tx ty ally-units enemy-units)
  (define-values (acnt asx asy)
    (for/fold ([c : Integer 0] [sx : Float 0.0] [sy : Float 0.0])
              ([a (in-list ally-units)]
               #:when (and (u-alive? a)
                           (not (u-flying? a))
                           (not (u-structure? a))
                           (not (memq (exact-unit-type a) '(scv probe drone mule)))
                           (<= (dist-2d tx ty (u-x a) (u-y a)) 16.0)))
      (values (add1 c) (+ sx (u-x a)) (+ sy (u-y a)))))
  (and (> acnt 0)
       (let ([acx (/ asx (exact->inexact acnt))]
             [acy (/ asy (exact->inexact acnt))])
         (for/or : Boolean ([e (in-list enemy-units)])
           (and (u-alive? e)
                (not (eq? (dyn-hash-ref e 'snapshot? #f) #t))
                (not (u-structure? e))
                (not (memq (exact-unit-type e) '(scv probe drone mule larva egg overlord observer changeling)))
                (or (<= (dist-2d tx ty (u-x e) (u-y e)) 18.0)
                    (<= (dist-2d acx acy (u-x e) (u-y e)) 12.0)))))))

;; Computes an immediate active-fight support drop point at safe ~6.0t firing range
;; behind friendly ground combat units (e.g., behind Stalkers so an Immortal fires
;; immediately on drop instead of flying off-screen!), strictly outside AoE & 7.5t static AA.
(: compute-active-fight-support-drop-pt
   (-> (Listof Any) (Listof Any) Float Float Float Float
       (Listof danger-zone) (Listof (Pairof Float Float)) point2d))
(define (compute-active-fight-support-drop-pt ally-units enemy-units tx ty home-x home-y zones static-aa-pts)
  (define-values (acnt asx asy)
    (for/fold ([c : Integer 0] [sx : Float 0.0] [sy : Float 0.0])
              ([a (in-list ally-units)]
               #:when (and (u-alive? a)
                           (not (u-flying? a))
                           (not (u-structure? a))
                           (not (memq (exact-unit-type a) '(scv probe drone mule)))
                           (<= (dist-2d tx ty (u-x a) (u-y a)) 18.0)))
      (values (add1 c) (+ sx (u-x a)) (+ sy (u-y a)))))
  (define acx (if (> acnt 0) (/ asx (exact->inexact acnt)) tx))
  (define acy (if (> acnt 0) (/ asy (exact->inexact acnt)) ty))
  (define-values (ecnt esx esy)
    (for/fold ([c : Integer 0] [sx : Float 0.0] [sy : Float 0.0])
              ([e (in-list enemy-units)]
               #:when (and (u-alive? e)
                           (not (eq? (dyn-hash-ref e 'snapshot? #f) #t))
                           (not (u-structure? e))
                           (not (memq (exact-unit-type e) '(scv probe drone mule larva egg overlord observer changeling)))
                           (<= (dist-2d acx acy (u-x e) (u-y e)) 16.0)))
      (values (add1 c) (+ sx (u-x e)) (+ sy (u-y e)))))
  (define ecx (if (> ecnt 0) (/ esx (exact->inexact ecnt)) (+ acx 8.0)))
  (define ecy (if (> ecnt 0) (/ esy (exact->inexact ecnt)) acy))
  (define dx (- acx ecx))
  (define dy (- acy ecy))
  (define d-ae (dist-2d acx acy ecx ecy))
  (define base-ang
    (if (> d-ae 0.1)
        (atan dy dx)
        (atan (- home-y acy) (- home-x acx))))
  ;; Place drop 1.5t behind friendly ground centroid and at ~6.0t range from enemy cluster
  ;; (clamped to [5.8..7.8t] from enemy so cargo enters immediate 6.0t firing range!)
  (define base-r (max 5.8 (min 7.8 (max 6.0 (+ d-ae 1.5)))))
  (define cands : (Listof point2d)
    (for*/list : (Listof point2d)
               ([r (in-list (list base-r 6.0 (+ base-r 1.0)))]
                [aoff (in-list '(0.0 0.30 -0.30 0.65 -0.65 1.0 -1.0))])
      (define ang (+ base-ang aoff))
      (clamp-playable-pt (+ ecx (* r (->float (cos ang))))
                         (+ ecy (* r (->float (sin ang)))))))
  (define best-pt : (Option point2d)
    (for/or : (Option point2d) ([pt (in-list cands)])
      (and (not (point-in-danger-zones? (point2d-x pt) (point2d-y pt) zones 0.55))
           (point-safe-from-static-aa? (point2d-x pt) (point2d-y pt) static-aa-pts STATIC-AA-AVOID-RADIUS)
           (> (nearest-enemy-combat-dist (point2d-x pt) (point2d-y pt) enemy-units) 3.5)
           pt)))
  (or best-pt
      (for/or : (Option point2d) ([pt (in-list cands)])
        (and (not (point-in-danger-zones? (point2d-x pt) (point2d-y pt) zones 0.35))
             (point-safe-from-static-aa? (point2d-x pt) (point2d-y pt) static-aa-pts STATIC-AA-AVOID-RADIUS)
             pt))
      (first cands)))

;; Computes a safe drop point `3.5..5.0` tiles behind `front` toward `(home-x, home-y)`
;; strictly outside all active Nova/Bile/Storm/Cloud danger zones and `7.5t` static AA.
(: compute-safe-rear-drop-point
   (->* (Real Real Real Real)
        ((Listof danger-zone) (Listof Any))
        point2d))
(define (compute-safe-rear-drop-point front-x front-y home-x home-y
                                      [danger-zones '()]
                                      [enemy-units '()])
  (define fx (->float front-x))
  (define fy (->float front-y))
  (define hx (->float home-x))
  (define hy (->float home-y))
  (define static-aa-pts (collect-static-aa-pts enemy-units))
  (define dx (- hx fx))
  (define dy (- hy fy))
  (define d (dist-2d fx fy hx hy))
  (define base-ang
    (if (> d 1e-4)
        (atan dy dx)
        (/ (* -3.0 pi) 4.0)))
  (define mid-off (* 0.5 (+ SAFE-DROP-REAR-OFFSET-MIN SAFE-DROP-REAR-OFFSET-MAX)))
  (define candidate-points : (Listof point2d)
    (for*/list : (Listof point2d)
               ([off (in-list (list mid-off SAFE-DROP-REAR-OFFSET-MIN SAFE-DROP-REAR-OFFSET-MAX))]
                [ang-off (in-list '(0.0 0.45 -0.45 0.9 -0.9 1.35 -1.35))])
      (define ang (+ base-ang ang-off))
      (clamp-playable-pt (+ fx (* off (->float (cos ang))))
                         (+ fy (* off (->float (sin ang)))))))
  (define best-safe : (Option point2d)
    (let loop ([pts : (Listof point2d) candidate-points])
      (cond
        [(null? pts) #f]
        [(let ([pt (car pts)])
           (and (not (point-in-danger-zones? (point2d-x pt) (point2d-y pt) danger-zones 0.75))
                (point-safe-from-static-aa? (point2d-x pt) (point2d-y pt) static-aa-pts STATIC-AA-AVOID-RADIUS)
                (> (nearest-enemy-combat-dist (point2d-x pt) (point2d-y pt) enemy-units) 3.5)))
         (car pts)]
        [else (loop (cdr pts))])))
  (define fallback-safe : (Option point2d)
    (let loop ([pts : (Listof point2d) candidate-points])
      (cond
        [(null? pts) #f]
        [(let ([pt (car pts)])
           (and (not (point-in-danger-zones? (point2d-x pt) (point2d-y pt) danger-zones 0.5))
                (point-safe-from-static-aa? (point2d-x pt) (point2d-y pt) static-aa-pts STATIC-AA-AVOID-RADIUS)))
         (car pts)]
        [else (loop (cdr pts))])))
  (or best-safe
      fallback-safe
      (if (pair? static-aa-pts)
          (let-values ([(sx sy)
                        (compute-safe-static-aa-drop-pt
                         (point2d-x (first candidate-points))
                         (point2d-y (first candidate-points))
                         fx fy '() static-aa-pts)])
            (point2d sx sy))
          (first candidate-points))))

(: evaluate-transport-drop/zones
   (-> Any (Listof Any) (Listof Any) (Option transport-tracker) Integer Real Real
       (Option Real) (Option Real) (Listof danger-zone) Boolean
       (Option transport-directive)))
(define (evaluate-transport-drop/zones tr-u ally-units enemy-units
                                       tr current-frame home-x home-y
                                       front-x-arg front-y-arg zones prefer-moving-drop?)
  (define tr-sym (exact-unit-type tr-u))
  (define tr-tag (u-tag tr-u))
  (define ptags (extract-passenger-tags tr-u))
  (define cargo-used (u-cargo-space-taken tr-u))
  (cond
    [(or (not (u-alive? tr-u))
         (<= tr-tag 0)
         (not (transport-unit-sym? tr-sym))
         (and (null? ptags) (<= cargo-used 0)))
     #f]
    [else
     (define tx (u-x tr-u))
     (define ty (u-y tr-u))
     (define hp-rat (u-hp-ratio tr-u))
     (define ground-ok? (u-ground-safe? tr-u))
     (define pos-safe? (and ground-ok? (not (point-in-danger-zones? tx ty zones 0.35))))
     (define carry-dwell
       (if tr
           (transport-tracker-carry-dwell-frames tr tr-tag ptags current-frame)
           MIN-CARRY-DWELL-FRAMES))
     (define pre-front (if (and (not front-x-arg) (not front-y-arg))
                           (current-fleet-front-xy)
                           #f))
     (define-values (fx0 fy0)
       (if pre-front
           (values (car pre-front) (cdr pre-front))
           (compute-ally-front-anchor ally-units enemy-units tx ty)))
     (define front-x (if front-x-arg (->float front-x-arg) fx0))
     (define front-y (if front-y-arg (->float front-y-arg) fy0))
     (define pre-safe (if (and (not front-x-arg) (not front-y-arg))
                          (current-fleet-safe-drop)
                          #f))
     (define safe-pt
       (or pre-safe
           (compute-safe-rear-drop-point front-x front-y home-x home-y zones enemy-units)))
     ;; L59-P2 + Loop 89 (fog-aware offensive mineral-line drop):
     ;; Trigger when a loaded transport arrives near an enemy mineral line (`>= 4` visible enemy
     ;; workers within `22t` OR a visible enemy TownHall within `24t` whose workers sit behind it
     ;; under Fog-of-War outside `11t` vision) with `0` friendly ground combat units nearby (`<= 10t`).
     (define nearby-enemy-workers : (Listof Any)
       (if (and (not front-x-arg) (not front-y-arg))
           (for/list : (Listof Any)
                     ([e (in-list enemy-units)]
                      #:when (and (u-alive? e)
                                  (memq (exact-unit-type e) '(scv probe drone mule))
                                  (<= (dist-2d tx ty (u-x e) (u-y e)) 22.0)))
             e)
           '()))
     (define nearby-enemy-ths : (Listof Any)
       (if (and (not front-x-arg) (not front-y-arg))
           (for/list : (Listof Any)
                     ([e (in-list enemy-units)]
                      #:when (and (u-alive? e)
                                  (enemy-townhall-sym? (exact-unit-type e))
                                  (<= (dist-2d tx ty (u-x e) (u-y e)) 24.0)))
             e)
           '()))
     (define ally-ground-near? : Boolean
       (and (or (pair? nearby-enemy-workers) (pair? nearby-enemy-ths))
            (for/or : Boolean ([a (in-list ally-units)])
              (and (u-alive? a)
                   (not (u-flying? a))
                   (not (u-structure? a))
                   (not (memq (exact-unit-type a) '(scv probe drone mule)))
                   (<= (dist-2d tx ty (u-x a) (u-y a)) 10.0)))))
     (define offensive-mineral-drop?
       (and (or (>= (length nearby-enemy-workers) 4)
                ;; Fogged enemy mineral line: 0-1 visible workers near a visible enemy TownHall
                ;; (when >= 2 workers are already visible like `w3-tac-5`, they are NOT fogged).
                (and (< (length nearby-enemy-workers) 2)
                     (pair? nearby-enemy-ths)))
            (not ally-ground-near?)))
     (define static-aa-pts (collect-static-aa-pts enemy-units))
     (define tr-safe-from-static-aa? (point-safe-from-static-aa? tx ty static-aa-pts STATIC-AA-AVOID-RADIUS))
     (define ptypes-now (extract-passenger-types tr-u))
     (define has-bane-cargo? (not (not (memq 'baneling ptypes-now))))
     (define-values (raw-sx raw-sy)
       (cond
         [(and offensive-mineral-drop? (>= (length nearby-enemy-workers) 2))
          (let ([nw (exact->inexact (length nearby-enemy-workers))])
            (values (/ (for/fold ([s : Float 0.0]) ([w (in-list nearby-enemy-workers)]) (+ s (u-x w))) nw)
                    (/ (for/fold ([s : Float 0.0]) ([w (in-list nearby-enemy-workers)]) (+ s (u-y w))) nw)))]
         [(and offensive-mineral-drop? (pair? nearby-enemy-ths))
          ;; Project `3.2t` past the nearest visible enemy TownHall along transport approach vector
          ;; into the fogged mineral arc behind the TownHall!
          (let* ([th0 (argmin (lambda ([b : Any]) (dist-2d tx ty (u-x b) (u-y b))) nearby-enemy-ths)]
                 [thx (u-x th0)]
                 [thy (u-y th0)]
                 [vx (- thx tx)]
                 [vy (- thy ty)]
                 [vn (dist-2d 0.0 0.0 vx vy)]
                 [ux (if (> vn 0.25) (/ vx vn) 0.0)]
                 [uy (if (> vn 0.25) (/ vy vn) 0.0)]
                 [pt (clamp-playable-pt (+ thx (* 3.2 ux)) (+ thy (* 3.2 uy)))]) ; physics: mineral arc sits ~3.2t behind TH
            (values (point2d-x pt) (point2d-y pt)))]
         [else
          (values (point2d-x safe-pt) (point2d-y safe-pt))]))
     ;; Enforce hard 7.5t static-AA avoidance ring (Spore Crawler / Missile Turret / Photon Cannon)
     ;; on drop coordinates so transports drop on the safe mineral-line side instead of over Spores!
     (define-values (sx sy)
       (if (pair? static-aa-pts)
           (compute-safe-static-aa-drop-pt raw-sx raw-sy tx ty nearby-enemy-workers static-aa-pts)
           (values raw-sx raw-sy)))
     (define active-fight?
       (and (not offensive-mineral-drop?)
            (active-combat-fight-near? tx ty ally-units enemy-units)))
     (define active-fight-cargo-cap?
       (and active-fight?
            (transport-has-healthy-combat-cargo? tr-u)
            (>= carry-dwell ACTIVE-FIGHT-HEALTHY-CARGO-MAX-HOLD-FRAMES)))
     (define unload-ab-id (transport-unload-ability-id tr-sym))
     (define unload-ab-sym (transport-unload-ability-sym tr-sym))
     ;; Loop 89: Active SC2 unload-channel lock (`44f` / active cargo drain / active unload order)
     ;; so `396`/`913`/`1408` NEVER resets SC2's unload channel mid-drop!
     (define already-unloading?
       (transport-unload-channel-locked? tr-u tr tr-tag current-frame))

     (define last-boost
       (if tr (hash-ref (transport-tracker-medivac-last-boost tr) tr-tag (lambda () -1000)) -1000))
     (define boost-delta (- current-frame last-boost))
     (define in-boost-unload-window?
       (and (eq? tr-sym 'medivac)
            (<= MEDIVAC-BOOST-UNLOAD-MIN-FRAMES boost-delta MEDIVAC-BOOST-UNLOAD-MAX-FRAMES)))
     (define boost-available?
       (and (eq? tr-sym 'medivac)
            (u-boost-ready? tr-u)
            (not (boost-pending? tr tr-tag current-frame))
            (>= boost-delta 224)))
     (define active-prof (current-active-drop-profile))
     (define eff-min-dwell : Integer
       (if offensive-mineral-drop?
           0
           (if active-prof (drop-profile-min-dwell-frames active-prof) MIN-CARRY-DWELL-FRAMES)))
     (define eff-load-cd : Integer
       (if active-prof (drop-profile-load-cd-frames active-prof) TRANSPORT-LOAD-UNLOAD-COOLDOWN-FRAMES))
     (define unload-cd
       (if tr
           (if active-prof
               (let ([last-load (hash-ref (transport-tracker-transport-last-load tr) tr-tag (lambda () -10000))])
                 (max 0 (- (+ last-load eff-load-cd) current-frame)))
               (transport-tracker-unload-cooldown tr tr-tag current-frame))
           0))
     (define can-unload?
       (and (not already-unloading?)
            (or (= unload-cd 0) (>= carry-dwell STUCK-CARGO-CEILING-FRAMES))))
     (define backswing-ready-f : (Option Integer)
       (and tr
            (eq? tr-sym 'warp-prism)
            (hash-ref (get-backswing-redrop-ht tr) tr-tag (lambda () #f))))
     (define storm-bus-hold? : Boolean
       (and tr
            (eq? tr-sym 'warp-prism)
            (> (hash-ref (get-storm-bus-prism-ht tr) tr-tag (lambda () 0)) 0)))

     (cond
       ;; 0a. Active Storm-Bus staging hold: keep Storm-ready HTs safely aboard outside Ghost EMP threat!
       [(and storm-bus-hold? (>= hp-rat EMERGENCY-DUMP-HP-RATIO))
        #f]

       ;; 0a2. Frame-exact Weapon-Backswing Juggle (`8-14f` carry -> instant `913` unload on cooldown reset!)
       [(and backswing-ready-f (not already-unloading?))
        (if (>= current-frame backswing-ready-f)
            (begin
              (when tr
                (hash-remove! (get-backswing-redrop-ht tr) tr-tag)
                (hash-set! (get-backswing-last-unload-ht tr) tr-tag current-frame))
              (if pos-safe?
                  (transport-directive tr-tag 'warp-prism 'transport-drop-point 'warp-prism-unload-all-at
                                       WARP-PRISM-UNLOAD-ALL-AT-ABILITY-ID 0 ptags tx ty
                                       'warp-prism-backswing-cooldown-redrop)
                  (transport-directive tr-tag 'warp-prism 'transport-drop-point 'warp-prism-unload-all-at
                                       WARP-PRISM-UNLOAD-ALL-AT-ABILITY-ID 0 ptags sx sy
                                       'warp-prism-backswing-cooldown-redrop)))
            (transport-directive tr-tag 'warp-prism 'hold-and-reposition 'move
                                 16 tr-tag ptags (if pos-safe? tx sx) (if pos-safe? ty sy)
                                 'warp-prism-backswing-dwell-hold))]

       ;; 0. Offensive mineral-line drop transit & reliable unload with hard 7.5t static-AA
       ;;    (Spore Crawler / Missile Turret / Photon Cannon) avoidance ring!
       ;;    Never fly over or unload inside 7.5t of static AA (except <25% emergency dump);
       ;;    detour around static AA and drop cleanly on the safe mineral-line side!
       [offensive-mineral-drop?
        (define d-ml (dist-2d tx ty sx sy))
        (define aa-threat-near? : Boolean
          (for/or : Boolean ([e (in-list enemy-units)])
            (and (u-alive? e)
                 (not (static-aa-structure-sym? (exact-unit-type e)))
                 (anti-air-defender-sym? (exact-unit-type e))
                 (<= (dist-2d tx ty (u-x e) (u-y e)) 8.0))))
        (define drop-r : Float (if has-bane-cargo? 2.8 6.5))
        (define urgent-drop? : Boolean
          (or (and can-unload? (< hp-rat EMERGENCY-DUMP-HP-RATIO))
              (and tr-safe-from-static-aa?
                   (or (<= d-ml drop-r)
                       (< hp-rat (if has-bane-cargo? 0.72 0.92))
                       (and aa-threat-near? (<= d-ml (if has-bane-cargo? 6.0 9.5)))))))
        (define-values (det-x det-y)
          (if (pair? static-aa-pts)
              (compute-static-aa-detour-pt tx ty sx sy static-aa-pts)
              (values sx sy)))
        (define-values (nav-x nav-y)
          (if (and (= det-x sx) (= det-y sy) (> d-ml drop-r))
              (compute-mobile-aa-flank-detour-pt tx ty sx sy enemy-units static-aa-pts)
              (values det-x det-y)))
        (cond
          [already-unloading? #f]
          [(and can-unload? urgent-drop?)
           ;; Use moving self-drop when over-flying (`d-ml > 3.5` or Banelings/Medivac) and clear of static AA;
           ;; otherwise point-unload at the safe mineral-line side `(sx, sy)` outside 7.5t static AA!
           (if (and tr-safe-from-static-aa?
                    (or has-bane-cargo? (eq? tr-sym 'medivac) (> d-ml 3.5)))
               (transport-directive tr-tag tr-sym 'transport-drop-moving 'transport-drop-moving
                                    unload-ab-id tr-tag ptags sx sy 'offensive-mineral-line-moving-drop)
               (transport-directive tr-tag tr-sym 'transport-drop-point unload-ab-sym
                                    unload-ab-id 0 ptags sx sy 'offensive-mineral-line-drop))]
          [(and boost-available? (> d-ml 5.0))
           (transport-directive tr-tag tr-sym 'medivac-boost 'medivac-boost
                                MEDIVAC-BOOST-ABILITY-ID tr-tag ptags nav-x nav-y 'offensive-drop-medivac-boost)]
          [else
           (transport-directive tr-tag tr-sym 'move-to-drop 'move
                                16 tr-tag ptags nav-x nav-y
                                (if (and (pair? static-aa-pts) (not tr-safe-from-static-aa?))
                                    'offensive-drop-avoid-static-aa-7.5t
                                    'offensive-drop-transit-mineral-line))])]

       ;; 0b. If already executing an unload order, do NOT stomp the unload channel with a fresh move/unload!
       [already-unloading? #f]

       ;; 1. `< 25%` HP+shields emergency dump (only when per-profile Load->UnloadAt cooldown satisfied)
       [(and can-unload? (< hp-rat EMERGENCY-DUMP-HP-RATIO))
        (if (and pos-safe? tr-safe-from-static-aa?)
            (transport-directive tr-tag tr-sym 'transport-drop-moving 'transport-drop-moving
                                 unload-ab-id tr-tag ptags tx ty 'emergency-low-hp-dump)
            (transport-directive tr-tag tr-sym 'transport-drop-point unload-ab-sym
                                 unload-ab-id 0 ptags sx sy 'emergency-low-hp-offset-dump))]

       ;; 1b. Active-fight healthy combat cargo hold cap (`<= 56f` / `2.5s`):
       ;;     Drop healthy Immortals/combat cargo immediately at safe ~6.0t range behind friendly
       ;;     ground units (e.g. Stalkers) instead of flying off-screen holding cargo!
       [active-fight-cargo-cap?
        (define sup-pt
          (compute-active-fight-support-drop-pt ally-units enemy-units tx ty
                                                (->float home-x) (->float home-y) zones static-aa-pts))
        (define sup-x (point2d-x sup-pt))
        (define sup-y (point2d-y sup-pt))
        (define d-sup (dist-2d tx ty sup-x sup-y))
        (cond
          [(and can-unload?
                (or (<= d-sup 4.5)
                    (and pos-safe? tr-safe-from-static-aa? (<= (dist-2d tx ty front-x front-y) 7.5))))
           (if (and (<= d-sup 2.2) pos-safe? tr-safe-from-static-aa?)
               (transport-directive tr-tag tr-sym 'transport-drop-moving 'transport-drop-moving
                                    unload-ab-id tr-tag ptags sup-x sup-y 'active-fight-cargo-56f-cap-drop)
               (transport-directive tr-tag tr-sym 'transport-drop-point unload-ab-sym
                                    unload-ab-id 0 ptags sup-x sup-y 'active-fight-cargo-56f-cap-drop))]
          [else
           (define-values (nav-x nav-y)
             (if (pair? static-aa-pts)
                 (compute-static-aa-detour-pt tx ty sup-x sup-y static-aa-pts)
                 (values sup-x sup-y)))
           (transport-directive tr-tag tr-sym 'move-to-drop 'move
                                16 tr-tag ptags nav-x nav-y 'active-fight-cargo-56f-reposition)])]

       ;; 2. `672f` (30s) stuck-cargo safety unload ceiling
       [(>= carry-dwell STUCK-CARGO-CEILING-FRAMES)
        (if pos-safe?
            (transport-directive tr-tag tr-sym 'transport-drop-moving 'transport-drop-moving
                                 unload-ab-id tr-tag ptags tx ty 'stuck-cargo-ceiling-672f)
            (transport-directive tr-tag tr-sym 'transport-drop-point unload-ab-sym
                                 unload-ab-id 0 ptags sx sy 'stuck-cargo-ceiling-offset-672f))]

       ;; A committed delivery needs its own waypoint beyond local vision.
       ;; A rear support point follows an isolated ship home indefinitely.
       ;; Leave rescue, emergency release and the actual landing to their
       ;; existing handlers. Never infer an unload from a transit boost.
       [(and (not active-fight?)
             (>= hp-rat 0.92) ; physics: healthy offensive approach
             (transport-has-healthy-combat-cargo? tr-u)
             (or (not tr)
                 (not (hash-has-key? (transport-tracker-transport-last-unload tr) tr-tag)))
             (let ([goal (hash-ref (current-raid-goals) tr-tag (lambda () #f))])
               (and goal (> (dist-2d tx ty (car goal) (cdr goal)) 6.5) goal))) ; physics: moving drop radius
        => (lambda ([goal : (Pairof Float Float)])
             (define-values (dx dy)
               (compute-static-aa-detour-pt tx ty (car goal) (cdr goal) static-aa-pts))
             (define-values (nx ny)
               (if (and (= dx (car goal)) (= dy (cdr goal)))
                   (compute-mobile-aa-flank-detour-pt tx ty dx dy enemy-units static-aa-pts)
                   (values dx dy)))
             (cond
               [boost-available?
                (transport-directive tr-tag tr-sym 'medivac-boost 'medivac-boost
                                     MEDIVAC-BOOST-ABILITY-ID tr-tag ptags nx ny 'raid-departure)]
               [else (transport-directive tr-tag tr-sym 'move-to-drop 'move
                                          16 tr-tag ptags nx ny 'raid-transit)]))]
       ;; 3. `< eff-min-dwell` carry dwell or `< eff-load-cd` Load->UnloadAt cooldown -> hold/reposition safely
       [(or (< carry-dwell eff-min-dwell) (not can-unload?))
        (define-values (hnav-x hnav-y)
          (if (pair? static-aa-pts)
              (compute-static-aa-detour-pt tx ty sx sy static-aa-pts)
              (values sx sy)))
        (if (and boost-available? (> (dist-2d tx ty hnav-x hnav-y) 4.0))
            (transport-directive tr-tag tr-sym 'medivac-boost 'medivac-boost
                                 MEDIVAC-BOOST-ABILITY-ID tr-tag ptags hnav-x hnav-y 'medivac-boost-escape-hold)
            (transport-directive tr-tag tr-sym 'hold-and-reposition 'move
                                 16 tr-tag ptags hnav-x hnav-y
                                 (if (< carry-dwell eff-min-dwell)
                                     'carry-dwell-protect-hold
                                     'load-unload-cooldown-44f-hold)))]

       ;; 4. `>= 18f` (and `>= 44f` after Load) Medivac Boost -> Unload `16f-36f` moving self-drop cadence
       [(and in-boost-unload-window? pos-safe? tr-safe-from-static-aa?)
        (transport-directive tr-tag tr-sym 'transport-drop-moving 'transport-drop-moving
                             unload-ab-id tr-tag ptags tx ty 'medivac-boost-moving-self-drop)]

       ;; 5. Active moving self-drop (`'transport-drop-moving` targeting transport's own tag)
       [(and pos-safe?
             tr-safe-from-static-aa?
             (or prefer-moving-drop? (u-moving? tr-u))
             (<= (dist-2d tx ty sx sy) 6.5))
        (transport-directive tr-tag tr-sym 'transport-drop-moving 'transport-drop-moving
                             unload-ab-id tr-tag ptags tx ty 'transport-moving-self-drop)]

       ;; 6. Arrived at safe rear-offset drop point `[3.5..5.0]` outside AoE zones & 7.5t static AA
       [(and tr-safe-from-static-aa? (<= (dist-2d tx ty sx sy) 3.0))
        (if prefer-moving-drop?
            (transport-directive tr-tag tr-sym 'transport-drop-moving 'transport-drop-moving
                                 unload-ab-id tr-tag ptags sx sy 'transport-moving-self-drop)
            (transport-directive tr-tag tr-sym 'transport-drop-point unload-ab-sym
                                 unload-ab-id 0 ptags sx sy 'safe-rear-offset-drop))]

       ;; 7. Still transiting to safe drop zone (detouring around any 7.5t static-AA ring)
       [(and boost-available? prefer-moving-drop?)
        (define-values (tnav-x tnav-y)
          (if (pair? static-aa-pts)
              (compute-static-aa-detour-pt tx ty sx sy static-aa-pts)
              (values sx sy)))
        (transport-directive tr-tag tr-sym 'medivac-boost 'medivac-boost
                             MEDIVAC-BOOST-ABILITY-ID tr-tag ptags tnav-x tnav-y 'medivac-boost-prep-moving-drop)]
       [else
        (define-values (tnav-x tnav-y)
          (if (pair? static-aa-pts)
              (compute-static-aa-detour-pt tx ty sx sy static-aa-pts)
              (values sx sy)))
        (transport-directive tr-tag tr-sym 'move-to-drop 'move
                             16 tr-tag ptags tnav-x tnav-y 'transit-safe-rear-drop)])]))

;; Evaluates cargo dwell, `<25%` dump, `672f` ceiling, Medivac Boost->Unload (`16f-36f`),
;; moving self-drops (`'transport-drop-moving`), and safe `[3.5..5.0]`-tile rear-offset drops.
(: evaluate-transport-drop
   (->* (Any (Listof Any) (Listof Any))
        (#:tracker (Option transport-tracker)
         #:current-frame Integer
         #:home-x Real
         #:home-y Real
         #:front-x (Option Real)
         #:front-y (Option Real)
         #:danger-zones (Listof danger-zone)
         #:effects (Listof Any)
         #:prefer-moving-drop? Boolean
         #:drop-profile (Option drop-profile)
         #:enemy-buildings (Listof Any))
        (Option transport-directive)))
(define (evaluate-transport-drop tr-u ally-units enemy-units
                                 #:tracker [tr #f]
                                 #:current-frame [current-frame 0]
                                 #:home-x [home-x SC2-DEFAULT-HOME-BASE-X]
                                 #:home-y [home-y SC2-DEFAULT-HOME-BASE-Y]
                                 #:front-x [front-x-arg #f]
                                 #:front-y [front-y-arg #f]
                                 #:danger-zones [explicit-zones '()]
                                 #:effects [effects '()]
                                 #:prefer-moving-drop? [prefer-moving-drop? #f]
                                 #:drop-profile [prof #f]
                                 #:enemy-buildings [enemy-buildings '()])
  (define tr-sym (exact-unit-type tr-u))
  (define tr-tag (u-tag tr-u))
  (define ptags (extract-passenger-tags tr-u))
  (define cargo-used (u-cargo-space-taken tr-u))
  (cond
    [(or (not (u-alive? tr-u))
         (<= tr-tag 0)
         (not (transport-unit-sym? tr-sym))
         (and (null? ptags) (<= cargo-used 0)))
     #f]
    [else
     (define merged-enemies
       (if (null? enemy-buildings)
           enemy-units
           (append enemy-units
                   (for/list : (Listof Any)
                             ([eb (in-list enemy-buildings)]
                              #:when (and (u-alive? eb)
                                          (or (static-aa-structure-sym? (exact-unit-type eb))
                                              (enemy-townhall-sym? (exact-unit-type eb)))))
                     eb))))
     (define zones (append explicit-zones (collect-active-danger-zones merged-enemies effects current-frame)))
     (define eff-moving? (or prefer-moving-drop? (and prof (drop-profile-moving-drop? prof))))
     (parameterize ([current-active-drop-profile prof])
       (evaluate-transport-drop/zones tr-u ally-units merged-enemies tr current-frame
                                      home-x home-y front-x-arg front-y-arg zones eff-moving?))]))

;; =============================================================================
;; 3. WarpPrism Phasing Management (`1528` <-> `1530`)
;; =============================================================================

(: evaluate-warp-prism-phasing/zones
   (-> Any (Listof Any) (Listof Any) (Option transport-tracker) Integer (Listof danger-zone)
       Boolean Boolean Boolean
       (Option transport-directive)))
(define (evaluate-warp-prism-phasing/zones prism-u ally-units enemy-units
                                           tr current-frame zones
                                           warp-in-complete? warp-in-requested? check-emergency-save?)
  (define ut (exact-unit-type prism-u))
  (define tag (u-tag prism-u))
  (cond
    [(or (not (u-alive? prism-u))
         (not (memq ut '(warp-prism warp-prism-phasing))))
     #f]
    [else
     (define px (u-x prism-u))
     (define py (u-y prism-u))
     (define hp-rat (u-hp-ratio prism-u))
     (define is-phasing? (eq? ut 'warp-prism-phasing))
     (define phase-tbl (and tr (transport-tracker-prism-phases tr)))
     (cond
       [is-phasing?
        (define phase-dwell
          (if tr (transport-tracker-prism-phase-dwell tr tag current-frame) WARP-PRISM-TARGET-WARP-CYCLE-FRAMES))
        (define can-unphase? (prism-can-unphase? tr tag current-frame))
        (define-values (emergency-victim _why)
          (if (and can-unphase? check-emergency-save?)
              (find-save-pickup-target prism-u ut ally-units enemy-units zones)
              (values #f 'none)))
        (define-values (has-army? acx acy)
          (for/fold ([sx : Float 0.0] [sy : Float 0.0] [n : Integer 0]
                     #:result (if (> n 0)
                                  (values #t (/ sx (->float n)) (/ sy (->float n)))
                                  (values #f 0.0 0.0)))
                    ([a (in-list ally-units)]
                     #:when (and (u-alive? a)
                                 (not (u-flying? a))
                                 (not (u-structure? a))
                                 (not (memq (exact-unit-type a) '(probe)))))
            (values (+ sx (u-x a)) (+ sy (u-y a)) (add1 n))))
        ;; L59-P3 (`n17` fix): Protect active warp-ins (`build-progress < 1.0` within `7.5t`) and
        ;; offensive warp-in prism cycles (`phase-dwell < 160f`, 0 ground army yet) from premature
        ;; unphasing (`1530`) unless Prism EHP drops below `< 35%` (`novel-104` still unphases at `19.4%`!).
        (define warping-allies-under-prism? : Boolean
          (for/or : Boolean ([a (in-list ally-units)])
            (and (u-alive? a)
                 (not (u-flying? a))
                 (not (u-structure? a))
                 (not (u-completed? a))
                 (<= (dist-2d px py (u-x a) (u-y a)) 7.5))))
        (define hold-phase-for-live-warp? : Boolean
          (and (>= hp-rat 0.35)
               (or warping-allies-under-prism?
                   (and warp-in-requested? (not has-army?) (< phase-dwell 160)))))
        (define immediate-reason : (Option Symbol)
          (cond
            [(not can-unphase?)                      #f]
            [(< hp-rat 0.35)                         'warp-prism-unphase-low-hp]
            [hold-phase-for-live-warp?               #f]
            [emergency-victim                         'warp-prism-unphase-emergency-save]
            [(< hp-rat WARP-PRISM-UNPHASE-HP-RATIO)   'warp-prism-unphase-low-hp]
            [(< (nearest-enemy-combat-dist px py enemy-units) WARP-PRISM-THREAT-UNPHASE-RADIUS)
             'warp-prism-unphase-threat-close]
            [(and has-army?
                  (not warp-in-requested?)
                  (> (dist-2d px py acx acy) WARP-PRISM-ARMY-LEASH-RADIUS))
             'warp-prism-unphase-army-far]
            [else #f]))
        (define keep-phasing-for-warp-or-army?
          (or hold-phase-for-live-warp?
              warp-in-requested?
              (and has-army? (not warp-in-complete?))))
        (define cycle-reason : (Option Symbol)
          (cond
            [(not can-unphase?) #f]
            [immediate-reason immediate-reason]
            [keep-phasing-for-warp-or-army? #f]
            [(>= phase-dwell WARP-PRISM-TARGET-WARP-CYCLE-FRAMES)
             'warp-prism-unphase-cycle-complete]
            [(and warp-in-complete? (>= phase-dwell WARP-PRISM-MIN-PHASING-DWELL-FRAMES))
             'warp-prism-unphase-warp-done]
            [else #f]))
        (if cycle-reason
            (begin
              (when phase-tbl
                (define prev (hash-ref phase-tbl tag (lambda () #f)))
                (hash-set! phase-tbl tag
                           (prism-phase-rec (if prev (prism-phase-rec-phase-start-frame prev) current-frame)
                                            current-frame
                                            #f)))
              (transport-directive tag ut 'morph-warp-prism-transport 'morph-warp-prism-transport
                                   MORPH-WARP-PRISM-TRANSPORT-ABILITY-ID tag '() px py cycle-reason))
            #f)]
       [else
        (define cargo-empty? (and (null? (extract-passenger-tags prism-u))
                                  (<= (u-cargo-space-taken prism-u) 0)))
        (define rephase-cd
          (if tr (transport-tracker-prism-rephase-cooldown tr tag current-frame) 0))
        (cond
          [(or (not cargo-empty?)
               (not (zero? rephase-cd))
               (< hp-rat WARP-PRISM-UNPHASE-HP-RATIO)
               (and (pair? zones) (point-in-danger-zones? px py zones 0.75)))
           #f]
          [else
           (define-values (emergency-victim _why)
             (if check-emergency-save?
                 (find-save-pickup-target prism-u ut ally-units enemy-units zones)
                 (values #f 'none)))
           (cond
             [emergency-victim #f]
             [(< (nearest-enemy-combat-dist px py enemy-units) WARP-PRISM-THREAT-UNPHASE-RADIUS) #f]
             [else
              (define army-ok?
                (if warp-in-requested?
                    #t
                    (let-values ([(has-army? acx acy)
                                  (for/fold ([sx : Float 0.0] [sy : Float 0.0] [n : Integer 0]
                                             #:result (if (> n 0)
                                                          (values #t (/ sx (->float n)) (/ sy (->float n)))
                                                          (values #f 0.0 0.0)))
                                            ([a (in-list ally-units)]
                                             #:when (and (u-alive? a)
                                                         (not (u-flying? a))
                                                         (not (u-structure? a))
                                                         (not (memq (exact-unit-type a) '(probe)))))
                                    (values (+ sx (u-x a)) (+ sy (u-y a)) (add1 n)))])
                      (and has-army? (<= (dist-2d px py acx acy) WARP-PRISM-ARMY-LEASH-RADIUS)))))
              (if army-ok?
                  (begin
                    (when phase-tbl
                      (define prev (hash-ref phase-tbl tag (lambda () #f)))
                      (hash-set! phase-tbl tag
                                 (prism-phase-rec current-frame
                                                  (if prev (prism-phase-rec-last-unphase-frame prev) -10000)
                                                  #t)))
                    (transport-directive tag ut 'morph-warp-prism-phasing 'morph-warp-prism-phasing
                                         MORPH-WARP-PRISM-PHASING-ABILITY-ID tag '() px py
                                         'warp-prism-phase-for-warp-cycle))
                  #f)])])])]))

;; Evaluates WarpPrism phasing (`1528`) / unphasing (`1530`) using `#115` dwells:
;; min dwell `140f`, target warp-cycle `208f`, rephase cooldown `160f`, plus immediate
;; unphase on `<10.0`-tile threat, `<65%` HP+shield, army `>9.0` away, or emergency save.
(: evaluate-warp-prism-phasing
   (->* (Any (Listof Any) (Listof Any))
        (#:tracker (Option transport-tracker)
         #:current-frame Integer
         #:danger-zones (Listof danger-zone)
         #:effects (Listof Any)
         #:warp-in-complete? Boolean
         #:warp-in-requested? Boolean)
        (Option transport-directive)))
(define (evaluate-warp-prism-phasing prism-u ally-units enemy-units
                                     #:tracker [tr #f]
                                     #:current-frame [current-frame 0]
                                     #:danger-zones [explicit-zones '()]
                                     #:effects [effects '()]
                                     #:warp-in-complete? [warp-in-complete? #f]
                                     #:warp-in-requested? [warp-in-requested? #t])
  (define ut (exact-unit-type prism-u))
  (cond
    [(or (not (u-alive? prism-u))
         (not (memq ut '(warp-prism warp-prism-phasing))))
     #f]
    [else
     (define zones (append explicit-zones (collect-active-danger-zones enemy-units effects current-frame)))
     (evaluate-warp-prism-phasing/zones prism-u ally-units enemy-units tr current-frame zones
                                        warp-in-complete? warp-in-requested? #t)]))

;; =============================================================================
;; 4. OverlordTransport Eligibility (`'morph-overlord-transport` `2708`)
;; =============================================================================

;; Sums Dropperlord-eligible combat supply (`Roach`, `Hydralisk`, `Lurker`, `Baneling`, `Queen`).
(: overlord-drop-combat-supply (-> (Listof Any) Float))
(define (overlord-drop-combat-supply ally-units)
  (for/fold ([sum : Float 0.0])
            ([a (in-list ally-units)]
             #:when (u-alive? a))
    (+ sum
       (case (exact-unit-type a)
         [(roach roach-burrowed)                             2.0]
         [(hydralisk hydralisk-burrowed)                     2.0]
         [(lurker lurker-burrowed lurker-mp lurker-mp-burrowed
           lurker-egg lurker-mp-egg)                         3.0]
         [(queen queen-burrowed)                             2.0]
         [(baneling baneling-burrowed baneling-cocoon)       0.5]
         [else                                               0.0]))))

;; Scalar check for Dropperlord eligibility (`Lair`/`Hive` ready, supply >= 16, active < 2).
(: overlord-transport-eligible? (-> Boolean Real Integer Boolean))
(define (overlord-transport-eligible? lair-or-hive-ready? combat-supply active-dropperlords)
  (and lair-or-hive-ready?
       (>= (->float combat-supply) (->float DROPPERLORD-MIN-COMBAT-SUPPLY))
       (< active-dropperlords DROPPERLORD-MAX-ACTIVE-COUNT)))

;; Returns `#t` when a Zerg army should morph an `overlord-transport` (`2708`).
;; Accepts either an `ally-units` list (with optional keyword overrides) or scalar `lair-ready?`.
(: should-morph-overlord-transport?
   (->* ((U Boolean (Listof Any)))
        ((Option Real)
         (Option Integer)
         #:lair-or-hive-ready? (U Boolean 'auto)
         #:combat-supply (Option Real)
         #:active-dropperlords (Option Integer))
        Boolean))
(define (should-morph-overlord-transport? ally-or-lair
                                          [pos-supply #f]
                                          [pos-active #f]
                                          #:lair-or-hive-ready? [kw-lair 'auto]
                                          #:combat-supply [kw-supply #f]
                                          #:active-dropperlords [kw-active #f])
  (cond
    [(boolean? ally-or-lair)
     (define lair-ok?
       (if (eq? kw-lair 'auto) ally-or-lair (not (not kw-lair))))
     (define sup (or kw-supply pos-supply 0.0))
     (define act (or kw-active pos-active 0))
     (overlord-transport-eligible? lair-ok? sup act)]
    [(eq? kw-lair #f) #f]
    [(let ([act-ov (or kw-active pos-active)])
       (and act-ov (>= act-ov DROPPERLORD-MAX-ACTIVE-COUNT)))
     #f]
    [(let ([sup-ov (or kw-supply pos-supply)])
       (and sup-ov (< (->float sup-ov) (->float DROPPERLORD-MIN-COMBAT-SUPPLY))))
     #f]
    [else
     (define need-lair? (eq? kw-lair 'auto))
     (define need-sup? (not (or kw-supply pos-supply)))
     (define need-act? (not (or kw-active pos-active)))
     (define init-lair? (if need-lair? #f (not (not kw-lair))))
     (define init-sup : Float (if need-sup? 0.0 (->float (or kw-supply pos-supply 0.0))))
     (define init-act : Integer (if need-act? 0 (or kw-active pos-active 0)))
     (define-values (lair-ok? sup act)
       (for/fold ([l-ok? : Boolean init-lair?]
                  [s : Float init-sup]
                  [ac : Integer init-act])
                 ([a (in-list ally-or-lair)]
                  #:when (u-alive? a))
         (define ut (exact-unit-type a))
         (define next-l?
           (if (and need-lair? (not l-ok?) (memq ut '(lair hive)) (u-completed? a))
               #t
               l-ok?))
         (define next-s
           (if need-sup?
               (+ s
                  (case ut
                    [(roach roach-burrowed)                             2.0]
                    [(hydralisk hydralisk-burrowed)                     2.0]
                    [(lurker lurker-burrowed lurker-mp lurker-mp-burrowed
                      lurker-egg lurker-mp-egg)                         3.0]
                    [(queen queen-burrowed)                             2.0]
                    [(baneling baneling-burrowed baneling-cocoon)       0.5]
                    [else                                               0.0]))
               s))
         (define next-ac
           (if (and need-act? (memq ut '(overlord-transport transport-overlord-cocoon)))
               (add1 ac)
               ac))
         (values next-l? next-s next-ac)))
     (overlord-transport-eligible? lair-ok? sup act)]))

;; Selects up to 1 Overlord to morph into `'overlord-transport` (`2708`) when eligible.
(: plan-overlord-transport-morphs
   (->* ((Listof Any) (Listof Any))
        (#:lair-or-hive-ready? (U Boolean 'auto)
         #:combat-supply (Option Real)
         #:active-dropperlords (Option Integer))
        (Listof transport-directive)))
(define (plan-overlord-transport-morphs ally-units enemy-units
                                        #:lair-or-hive-ready? [kw-lair 'auto]
                                        #:combat-supply [kw-supply #f]
                                        #:active-dropperlords [kw-active #f])
  (cond
    [(or (eq? kw-lair #f)
         (and kw-active (>= kw-active DROPPERLORD-MAX-ACTIVE-COUNT))
         (and kw-supply (< (->float kw-supply) (->float DROPPERLORD-MIN-COMBAT-SUPPLY))))
     '()]
    [else
     (define need-lair? (eq? kw-lair 'auto))
     (define need-sup? (not kw-supply))
     (define need-act? (not kw-active))
     (define init-lair? (if need-lair? #f (not (not kw-lair))))
     (define init-sup : Float (if need-sup? 0.0 (->float (or kw-supply 0.0))))
     (define init-act : Integer (if need-act? 0 (or kw-active 0)))
     (define-values (lair-ok? sup act overlords)
       (for/fold ([l-ok? : Boolean init-lair?]
                  [s : Float init-sup]
                  [ac : Integer init-act]
                  [ovis : (Listof Any) '()])
                 ([a (in-list ally-units)]
                  #:when (u-alive? a))
         (define ut (exact-unit-type a))
         (define next-l?
           (if (and need-lair? (not l-ok?) (memq ut '(lair hive)) (u-completed? a))
               #t
               l-ok?))
         (define next-s
           (if need-sup?
               (+ s
                  (case ut
                    [(roach roach-burrowed)                             2.0]
                    [(hydralisk hydralisk-burrowed)                     2.0]
                    [(lurker lurker-burrowed lurker-mp lurker-mp-burrowed
                      lurker-egg lurker-mp-egg)                         3.0]
                    [(queen queen-burrowed)                             2.0]
                    [(baneling baneling-burrowed baneling-cocoon)       0.5]
                    [else                                               0.0]))
               s))
         (define next-ac
           (if (and need-act? (memq ut '(overlord-transport transport-overlord-cocoon)))
               (add1 ac)
               ac))
         (define next-ovis
           (if (and (eq? ut 'overlord) (> (u-tag a) 0))
               (cons a ovis)
               ovis))
         (values next-l? next-s next-ac next-ovis)))
     (if (and (pair? overlords) (overlord-transport-eligible? lair-ok? sup act))
         (let ([best-ovi
                (for/fold ([best : (Option Any) #f]
                           [best-safe : Float -1.0]
                           #:result best)
                          ([a (in-list overlords)])
                  (define safety-d (nearest-enemy-combat-dist (u-x a) (u-y a) enemy-units))
                  (if (> safety-d best-safe)
                      (values a safety-d)
                      (values best best-safe)))])
           (if best-ovi
               (let ([otag (u-tag best-ovi)])
                 (list (transport-directive otag 'overlord 'cast-spell 'morph-overlord-transport
                                            MORPH-OVERLORD-TRANSPORT-ABILITY-ID otag '()
                                            (u-x best-ovi) (u-y best-ovi)
                                            'dropperlord-midgame-mobility)))
               '()))
         '())]))

;; =============================================================================
;; 5. Multi-Angle Mini Overlord Drops (`893`) & Counter-Drop Defense (Wave 1C)
;; =============================================================================

(: MINI-DROP-MAX-ACTIVE-COUNT Integer)
(define MINI-DROP-MAX-ACTIVE-COUNT 3)

(: MINI-DROP-CARGO-MIN Integer)
(define MINI-DROP-CARGO-MIN 4)

(: MINI-DROP-CARGO-MAX Integer)
(define MINI-DROP-CARGO-MAX 8)

(: DROP-LOADED-FOCUS-FIRE-BONUS Float)
(define DROP-LOADED-FOCUS-FIRE-BONUS 50.0)

(: COUNTER-DROP-DEFENSE-POWER-MULT Float)
(define COUNTER-DROP-DEFENSE-POWER-MULT 1.30) ; governor-param: 1.30x invading threat proportional defense multiplier

(: COUNTER-DROP-MAX-ARMY-PULL-FRACTION Float)
(define COUNTER-DROP-MAX-ARMY-PULL-FRACTION 0.35) ; governor-param: <=35% total combat power max peel fraction

;; Single unit defense assignment against an incoming or unloaded enemy drop.
(struct counter-drop-order
  ([unit-tag : Integer]
   [unit-type : Symbol]
   [action : Symbol]
   [target-tag : Integer]
   [tx : Float]
   [ty : Float]
   [priority : Float]
   [assigned-drop-tag : Integer]
   [reason : Symbol])
  #:transparent)

;; Summary plan for proportional anti-drop interception & base defense split.
(struct counter-drop-plan
  ([enemy-drops-detected : Integer]
   [drop-combat-power : Float]
   [required-defense-power : Float]
   [assigned-defense-power : Float]
   [max-army-pull-power : Float]
   [total-army-power : Float]
   [orders : (Listof counter-drop-order)]
   [worker-pull-orders : (Listof counter-drop-order)])
  #:transparent)

(: anti-air-defender-sym? (-> Symbol Boolean))
(define (anti-air-defender-sym? sym)
  (not (not (memq sym
                  '(marine stalker phoenix viking viking-fighter cyclone
                    hydralisk queen mutalisk corruptor archon ghost thor thor-ap
                    void-ray voidray spore-crawler missile-turret photon-cannon
                    bunker liberator-aa)))))

(: drop-unit-combat-power (-> Any Float))
(define (drop-unit-combat-power u)
  (define ut (exact-unit-type u))
  (define stats (cached-unit-combat-stats ut))
  (define gdps (safe-finite-real (hash-ref stats 'ground-dps (lambda () 0.0)) 0.0))
  (define adps (safe-finite-real (hash-ref stats 'air-dps (lambda () 0.0)) 0.0))
  (define max-dps (max gdps adps))
  (define ehp (u-total-ehp u))
  (cond
    [(and (> max-dps 0.0) (not (memq ut '(scv probe drone mule))))
     (max 8.0 (->float (sqrt (max 0.0 (* ehp max-dps)))))]
    [(transport-unit-sym? ut)
     (define cargo (u-cargo-space-taken u))
     ;; Active drop transport with cargo carries lethal raiding potential even before unload
     (+ 16.0 (* 12.0 (->float (max 2 cargo))))]
    [else 10.0]))

(: unit-loaded-transport? (-> Any Boolean))
(define (unit-loaded-transport? tr-u)
  (or (> (u-cargo-space-taken tr-u) 0)
      (not (null? (extract-passenger-tags tr-u)))
      (eq? (dyn-hash-ref tr-u 'loaded? #f) #t)
      (eq? (dyn-hash-ref tr-u 'has-cargo? #f) #t)))

(: infer-enemy-drop-mineral-targets (-> (Listof Any) Real Real (Option Real) (Option Real) (Listof (Pair Float Float))))
(define (infer-enemy-drop-mineral-targets enemy-units home-x home-y enemy-main-x enemy-main-y)
  (define fh-x (->float home-x))
  (define fh-y (->float home-y))
  (define townhalls
    (sort
     (for/list : (Listof Any) ([e (in-list enemy-units)]
                               #:when (and (u-alive? e)
                                           (memq (exact-unit-type e)
                                                 '(nexus command-center orbital-command
                                                   planetary-fortress hatchery lair hive))))
       e)
     (lambda ([a : Any] [b : Any])
       (> (dist-2d fh-x fh-y (u-x a) (u-y a))
          (dist-2d fh-x fh-y (u-x b) (u-y b))))))
  (cond
    [(>= (length townhalls) 2)
     (for/list : (Listof (Pair Float Float)) ([th (in-list (take townhalls (min 3 (length townhalls))))])
       (cons (u-x th) (u-y th)))]
    [(or (= (length townhalls) 1) (and enemy-main-x enemy-main-y))
     (define mx (if (pair? townhalls) (u-x (car townhalls)) (->float (or enemy-main-x 130.0))))
     (define my (if (pair? townhalls) (u-y (car townhalls)) (->float (or enemy-main-y 130.0))))
     (define dx (- fh-x mx))
     (define dy (- fh-y my))
     (define n (max 1e-4 (dist-2d 0.0 0.0 dx dy)))
     (define ux (/ dx n))
     (define uy (/ dy n))
     ;; Main, opposite-flank 3rd, and natural along home-enemy vectors
     (define third-pt (clamp-playable-pt (+ mx (* 30.0 (- uy))) (+ my (* 30.0 ux))))
     (define nat-pt (clamp-playable-pt (+ mx (* 28.0 ux)) (+ my (* 28.0 uy))))
     (list (cons mx my)
           (cons (point2d-x third-pt) (point2d-y third-pt))
           (cons (point2d-x nat-pt) (point2d-y nat-pt)))]
    [else
     (define gx (max 40.0 (min (- SC2-MAP-PLAYABLE-MAX-COORD 20.0) (- 200.0 fh-x))))
     (define gy (max 40.0 (min (- SC2-MAP-PLAYABLE-MAX-COORD 20.0) (- 200.0 fh-y))))
     (define third-pt (clamp-playable-pt (- gx 26.0) gy))
     (define nat-pt (clamp-playable-pt gx (- gy 26.0)))
     (list (cons gx gy)
           (cons (point2d-x third-pt) (point2d-y third-pt))
           (cons (point2d-x nat-pt) (point2d-y nat-pt)))]))

(: peripheral-edge-waypoint (-> Float Float Float Float Integer Float Float (Pair Float Float)))
(define (peripheral-edge-waypoint hx hy tx ty side-sign map-w map-h)
  (define dx (- tx hx))
  (define dy (- ty hy))
  (define d (max 1e-4 (dist-2d 0.0 0.0 dx dy)))
  ;; Perpendicular lateral vector: +1 -> left normal, -1 -> right normal
  (define nx (* (->float side-sign) (/ (- dy) d)))
  (define ny (* (->float side-sign) (/ dx d)))
  (define mid-x (* 0.5 (+ hx tx)))
  (define mid-y (* 0.5 (+ hy ty)))
  (define push-dist (max 44.0 (* 0.48 (min map-w map-h))))
  (define min-c (+ SC2-MAP-PLAYABLE-MIN-COORD 8.0))
  (define max-x (- (max 80.0 map-w) 8.0))
  (define max-y (- (max 80.0 map-h) 8.0))
  (define wx (max min-c (min max-x (+ mid-x (* push-dist nx)))))
  (define wy (max min-c (min max-y (+ mid-y (* push-dist ny)))))
  (cons wx wy))

(: mini-drop-cargo-eligible-weight (-> Symbol Integer))
(define (mini-drop-cargo-eligible-weight sym)
  (case sym
    [(zergling)              1]
    [(baneling)              2]
    [(roach)                 2]
    [(hydralisk)             2]
    [(ravager)               4]
    [else                    0]))

(: select-compact-mini-drop-cargo
   (-> Float Float (Listof Any) (Mutable-HashTable Integer Boolean) (Values (Listof Integer) Integer Float Float)))
(define (select-compact-mini-drop-cargo ox oy ally-units used-tags)
  (define candidates
    (sort
     (for/list : (Listof Any) ([a (in-list ally-units)]
                               #:when (and (u-alive? a)
                                           (> (u-tag a) 0)
                                           (not (hash-has-key? used-tags (u-tag a)))
                                           (> (mini-drop-cargo-eligible-weight (exact-unit-type a)) 0)
                                           (<= (dist-2d ox oy (u-x a) (u-y a)) 28.0)))
       a)
     (lambda ([a : Any] [b : Any])
       (define wa (mini-drop-cargo-eligible-weight (exact-unit-type a)))
       (define wb (mini-drop-cargo-eligible-weight (exact-unit-type b)))
       (define da (- (dist-2d ox oy (u-x a) (u-y a)) (if (eq? (exact-unit-type a) 'baneling) 3.0 0.0)))
       (define db (- (dist-2d ox oy (u-x b) (u-y b)) (if (eq? (exact-unit-type b) 'baneling) 3.0 0.0)))
       (if (not (= da db)) (< da db) (< wa wb)))))
  (define-values (chosen slots sx sy cnt)
    (for/fold ([acc : (Listof Integer) '()]
               [used : Integer 0]
               [sum-x : Float 0.0]
               [sum-y : Float 0.0]
               [n : Integer 0])
              ([c (in-list candidates)])
      (define w (mini-drop-cargo-eligible-weight (exact-unit-type c)))
      (define ct (u-tag c))
      (if (<= (+ used w) MINI-DROP-CARGO-MAX)
          (begin
            (hash-set! used-tags ct #t)
            (values (cons ct acc) (+ used w) (+ sum-x (u-x c)) (+ sum-y (u-y c)) (add1 n)))
          (values acc used sum-x sum-y n))))
  (if (> cnt 0)
      (values (reverse chosen) slots (/ sx (->float cnt)) (/ sy (->float cnt)))
      (values '() 0 ox oy)))

;; Plans `1–3` independent compact `overlord-transport` (`893`) drops carrying `4–8` cargo
;; (`4` Lings / `2` Banes / `2` Roaches) along opposite left/right peripheral map edges
;; into enemy main and 3rd/natural mineral lines simultaneously.
(: plan-multi-angle-mini-overlord-drops
   (->* ((Listof Any) (Listof Any))
        (#:tracker (Option transport-tracker)
         #:current-frame Integer
         #:home-x Real
         #:home-y Real
         #:enemy-main-x (Option Real)
         #:enemy-main-y (Option Real)
         #:enemy-targets (Listof (Pair Real Real))
         #:map-width Real
         #:map-height Real
         #:max-drops Integer
         #:lair-or-hive-ready? (U Boolean 'auto))
        (Listof transport-directive)))
(define (plan-multi-angle-mini-overlord-drops ally-units enemy-units
                                              #:tracker [tr #f]
                                              #:current-frame [current-frame 0]
                                              #:home-x [home-x SC2-DEFAULT-HOME-BASE-X]
                                              #:home-y [home-y SC2-DEFAULT-HOME-BASE-Y]
                                              #:enemy-main-x [enemy-main-x #f]
                                              #:enemy-main-y [enemy-main-y #f]
                                              #:enemy-targets [explicit-targets '()]
                                              #:map-width [map-width SC2-MAP-PLAYABLE-MAX-COORD]
                                              #:map-height [map-height SC2-MAP-PLAYABLE-MAX-COORD]
                                              #:max-drops [max-drops MINI-DROP-MAX-ACTIVE-COUNT]
                                              #:lair-or-hive-ready? [kw-lair 'auto])
  (define cap-drops (max 1 (min MINI-DROP-MAX-ACTIVE-COUNT max-drops)))
  (define fh-x (->float home-x))
  (define fh-y (->float home-y))
  (define fmw (->float map-width))
  (define fmh (->float map-height))
  (define raw-targets : (Listof (Pair Float Float))
    (if (pair? explicit-targets)
        (for/list : (Listof (Pair Float Float)) ([p (in-list explicit-targets)])
          (cons (->float (car p)) (->float (cdr p))))
        (infer-enemy-drop-mineral-targets enemy-units fh-x fh-y enemy-main-x enemy-main-y)))
  (define all-dropperlords
    (sort
     (for/list : (Listof Any) ([a (in-list ally-units)]
                               #:when (and (u-alive? a)
                                           (eq? (exact-unit-type a) 'overlord-transport)
                                           (> (u-tag a) 0)))
       a)
     (lambda ([a : Any] [b : Any])
       (> (u-cargo-space-taken a) (u-cargo-space-taken b)))))
  (define dropperlords
    (take all-dropperlords (min cap-drops (length all-dropperlords))))
  (define used-cargo : (Mutable-HashTable Integer Boolean) (make-hasheqv))
  (define n-tgts (max 1 (length raw-targets)))
  (define active-dirs
    (for/fold ([acc : (Listof transport-directive) '()]
               #:result (reverse acc))
              ([dl (in-list dropperlords)]
               [idx (in-naturals)])
      (define dtag (u-tag dl))
      (define dx (u-x dl))
      (define dy (u-y dl))
      (define cargo (u-cargo-space-taken dl))
      (define tgt-pair (list-ref raw-targets (modulo idx n-tgts)))
      (define tx (car tgt-pair))
      (define ty (cdr tgt-pair))
      ;; Odd/even indices strictly alternate opposite left (+1) and right (-1) peripheral edges
      (define edge-side (if (even? idx) 1 -1))
      (define edge-lbl (if (= edge-side 1) 'left-edge 'right-edge))
      (define edge-pt (peripheral-edge-waypoint fh-x fh-y tx ty edge-side fmw fmh))
      (define wx (car edge-pt))
      (define wy (cdr edge-pt))
      (define d-target (dist-2d dx dy tx ty))
      (define d-edge (dist-2d dx dy wx wy))
      (define d-home-to-dl (dist-2d fh-x fh-y dx dy))
      (define d-home-to-edge (dist-2d fh-x fh-y wx wy))
      (define dir : (Option transport-directive)
        (cond
          ;; Loaded (`>= 4` cargo or already deep near enemy line) -> fly via peripheral edge & unload
          [(or (>= cargo MINI-DROP-CARGO-MIN)
               (and (> cargo 0) (< d-target 26.0)))
           (define ptags-dl (extract-passenger-tags dl))
           (define dl-unloading? (transport-unload-channel-locked? dl tr dtag current-frame))
           (define dl-unload-cd (if tr (transport-tracker-unload-cooldown tr dtag current-frame) 0))
           ;; L59-P2 (`#1481`): Detect Baneling carpet-bomb cargo -> moving self-drop right overhead (`<= 1.2t`)!
           (define raw-pass-list (if (hash? dl) (dyn-hash-ref dl 'passengers '()) '()))
           (define has-baneling-cargo?
             (or (and (list? raw-pass-list)
                      (for/or : Boolean ([p (in-list raw-pass-list)])
                        (and (hash? p) (eq? (exact-unit-type p) 'baneling))))
                 (let ([ctypes (if (hash? dl) (dyn-hash-ref dl 'cargo-types '()) '())])
                   (and (list? ctypes) (not (not (memq 'baneling ctypes)))))))
           (cond
             [dl-unloading? #f]
             [(and (= dl-unload-cd 0) has-baneling-cargo? (<= d-target 1.2))
              (transport-directive dtag 'overlord-transport 'transport-drop-moving
                                   'transport-drop-moving OVERLORD-UNLOAD-ALL-AT-ABILITY-ID
                                   dtag ptags-dl tx ty 'baneling-drop-moving-carpet-bomb)]
             [(and (= dl-unload-cd 0) (not has-baneling-cargo?) (<= d-target 5.5))
              (transport-directive dtag 'overlord-transport 'transport-drop-point
                                   'overlord-unload-all-at OVERLORD-UNLOAD-ALL-AT-ABILITY-ID
                                   dtag ptags-dl tx ty
                                   (if (= edge-side 1)
                                       'mini-dropperlord-unload-left-edge
                                       'mini-dropperlord-unload-right-edge))]
             ;; Route along assigned peripheral edge waypoint before cutting inward to mineral line
             [(and (> d-edge 10.0) (< d-home-to-dl (+ d-home-to-edge 8.0)) (> d-target 22.0))
              (transport-directive dtag 'overlord-transport 'move-to-drop 'move 16
                                   dtag (extract-passenger-tags dl) wx wy
                                   (if (eq? edge-lbl 'left-edge)
                                       'mini-dropperlord-route-left-edge
                                       'mini-dropperlord-route-right-edge))]
             [else
              (transport-directive dtag 'overlord-transport 'move-to-drop 'move 16
                                   dtag (extract-passenger-tags dl) tx ty
                                   (if (eq? edge-lbl 'left-edge)
                                       'mini-dropperlord-inward-left-angle
                                       'mini-dropperlord-inward-right-angle))])]
          [(not (transport-fit-for-pickup? dl)) #f]
          ;; Empty / < 4 cargo -> load compact 4-8 cargo slice (4 Lings / 2 Banes / 2 Roaches)
          [else
           (define-values (ptags _slots cx cy)
             (select-compact-mini-drop-cargo dx dy ally-units used-cargo))
           (cond
             [(pair? ptags)
              (define d-cargo (dist-2d dx dy cx cy))
              (if (<= d-cargo 2.5)
                  (transport-directive dtag 'overlord-transport 'load-unit 'load-transport
                                       LOAD-TRANSPORT-ABILITY-ID (car ptags) ptags cx cy
                                       'mini-dropperlord-load-compact-cargo)
                  (transport-directive dtag 'overlord-transport 'approach-save-pickup 'move 16
                                       (car ptags) ptags cx cy
                                       'mini-dropperlord-stage-for-cargo))]
             [else
              (transport-directive dtag 'overlord-transport 'hold-and-reposition 'move 16
                                   dtag '() dx dy 'mini-dropperlord-await-cargo)])]))
      (if dir (cons dir acc) acc)))
  ;; Morph additional Dropperlords up to `cap-drops` (`<= 3`) when Lair/Hive + >= 16 supply ready
  (define active-cnt (length dropperlords))
  (define lair-ok?
    (if (eq? kw-lair 'auto)
        (for/or : Boolean ([a (in-list ally-units)])
          (and (u-alive? a) (memq (exact-unit-type a) '(lair hive)) (u-completed? a)))
        (not (not kw-lair))))
  (define morph-dirs : (Listof transport-directive)
    (if (and lair-ok?
             (< active-cnt cap-drops)
             (>= (overlord-drop-combat-supply ally-units) (->float DROPPERLORD-MIN-COMBAT-SUPPLY)))
        (let ([needed (- cap-drops active-cnt)]
              [candidates
               (sort
                (for/list : (Listof Any) ([a (in-list ally-units)]
                                          #:when (and (u-alive? a)
                                                      (eq? (exact-unit-type a) 'overlord)
                                                      (> (u-tag a) 0)))
                  a)
                (lambda ([a : Any] [b : Any])
                  (> (nearest-enemy-combat-dist (u-x a) (u-y a) enemy-units)
                     (nearest-enemy-combat-dist (u-x b) (u-y b) enemy-units))))])
          (for/list : (Listof transport-directive) ([ovi (in-list (take candidates (min needed (length candidates))))])
            (define otag (u-tag ovi))
            (transport-directive otag 'overlord 'cast-spell 'morph-overlord-transport
                                 MORPH-OVERLORD-TRANSPORT-ABILITY-ID otag '()
                                 (u-x ovi) (u-y ovi) 'mini-dropperlord-morph)))
        '()))
  (append active-dirs morph-dirs))

(: slow-siege-defender-sym? (-> Symbol Boolean))
(define (slow-siege-defender-sym? sym)
  (not (not (memq sym
                  '(siege-tank siege-tank-sieged lurker lurker-mp
                    lurker-burrowed lurker-mp-burrowed colossus
                    brood-lord broodlord thor thor-ap)))))

;; Prioritizes anti-air focus-fire on incoming loaded enemy drops (`medivac`, `warp-prism`,
;; `overlord-transport`, `+50` bonus when loaded) and computes a proportional local defense split
;; (`1.30x` drop combat power, capped by `max-army-pull-fraction` and excluding slow siege units
;; so a mini-drop never pulls our front-line army or siege core away).
(: plan-counter-drop-defense
   (->* ((Listof Any) (Listof Any))
        (#:home-x Real
         #:home-y Real
         #:base-points (Listof (Pair Real Real))
         #:max-army-pull-fraction Real
         #:defense-power-multiplier Real)
        counter-drop-plan))
(define (plan-counter-drop-defense ally-units enemy-units
                                   #:home-x [home-x SC2-DEFAULT-HOME-BASE-X]
                                   #:home-y [home-y SC2-DEFAULT-HOME-BASE-Y]
                                   #:base-points [explicit-bases '()]
                                   #:max-army-pull-fraction [max-pull-frac COUNTER-DROP-MAX-ARMY-PULL-FRACTION]
                                   #:defense-power-multiplier [pwr-mult COUNTER-DROP-DEFENSE-POWER-MULT])
  (define fh-x (->float home-x))
  (define fh-y (->float home-y))
  (define bases : (Listof (Pair Float Float))
    (let ([discovered
           (for/list : (Listof (Pair Float Float))
                     ([a (in-list ally-units)]
                      #:when (and (u-alive? a)
                                  (memq (exact-unit-type a)
                                        '(nexus command-center orbital-command
                                          planetary-fortress hatchery lair hive))))
             (cons (u-x a) (u-y a)))])
      (cond
        [(pair? explicit-bases)
         (for/list : (Listof (Pair Float Float)) ([p (in-list explicit-bases)])
           (cons (->float (car p)) (->float (cdr p))))]
        [(pair? discovered) discovered]
        [else (list (cons fh-x fh-y))])))
  (: near-our-base? (-> Float Float Boolean))
  (define (near-our-base? ux uy)
    (for/or : Boolean ([b (in-list bases)])
      (<= (dist-2d ux uy (car b) (cdr b)) 38.0))) ; physics: 38.0t own-base defense perimeter
  (define enemy-drop-transports
    (for/list : (Listof Any) ([e (in-list enemy-units)]
                              #:when (and (u-alive? e)
                                          (> (u-tag e) 0)
                                          (transport-unit-sym? (exact-unit-type e))
                                          (near-our-base? (u-x e) (u-y e))))
      e))
  (define unloaded-raiders
    (for/list : (Listof Any) ([e (in-list enemy-units)]
                              #:when (and (u-alive? e)
                                          (> (u-tag e) 0)
                                          (not (u-structure? e))
                                          (not (transport-unit-sym? (exact-unit-type e)))
                                          (near-our-base? (u-x e) (u-y e))))
      e))
  (define drop-power : Float
    (+ (for/fold ([acc : Float 0.0]) ([tr (in-list enemy-drop-transports)])
         (+ acc (drop-unit-combat-power tr)))
       (for/fold ([acc : Float 0.0]) ([r (in-list unloaded-raiders)])
         (+ acc (drop-unit-combat-power r)))))
  (define friendly-combat
    (for/list : (Listof Any) ([a (in-list ally-units)]
                              #:when (and (u-alive? a)
                                          (> (u-tag a) 0)
                                          (not (u-structure? a))
                                          (not (memq (exact-unit-type a)
                                                     '(scv probe drone mule larva egg overlord
                                                       observer changeling)))))
      a))
  (define total-army-power
    (for/fold ([acc : Float 0.0]) ([a (in-list friendly-combat)])
      (+ acc (drop-unit-combat-power a))))
  (define req-power (max 0.0 (* (->float pwr-mult) drop-power)))
  (define cap-frac (max 0.15 (min 0.75 (->float max-pull-frac))))
  (define max-pull-power
    (if (zero? total-army-power)
        0.0
        (min req-power (max 24.0 (* cap-frac total-army-power)))))
  (cond
    [(and (null? enemy-drop-transports) (null? unloaded-raiders))
     (counter-drop-plan 0 0.0 0.0 0.0 max-pull-power total-army-power '() '())]
    [else
     ;; Focus target priority: loaded enemy transport gets +50.0 bonus before unload!
     (: threat-prio (-> Any Float))
     (define (threat-prio e)
       (+ (if (and (transport-unit-sym? (exact-unit-type e))
                   (unit-loaded-transport? e))
              DROP-LOADED-FOCUS-FIRE-BONUS
              0.0)
          (drop-unit-combat-power e)))
     (define sorted-threats
       (sort (append enemy-drop-transports unloaded-raiders)
             (lambda ([a : Any] [b : Any]) (> (threat-prio a) (threat-prio b)))))
     (define primary-threat (car sorted-threats))
     (define primary-tag (u-tag primary-threat))
     (define ptx (u-x primary-threat))
     (define pty (u-y primary-threat))
     (define any-flying-inv? : Boolean
       (or (pair? enemy-drop-transports)
           (for/or : Boolean ([r (in-list unloaded-raiders)]) (u-flying? r))))
     (define flying-only-inv? : Boolean
       (and any-flying-inv?
            (for/and : Boolean ([r (in-list unloaded-raiders)]) (u-flying? r))))
     (define hard-cap-pwr : Float (* cap-frac total-army-power))
     (define min-fp8-cnt : Integer (if (>= (length friendly-combat) 8) 4 1)) ; pro-data: >=4 FP8 defender cohort when live-combat>=8
     ;; Prefer nearest local/base defenders first (+ AA priority when invader flies) so distant front-line main army stays put
     (: defender-cost (-> Any Float))
     (define (defender-cost a)
       (+ (dist-2d (u-x a) (u-y a) ptx pty)
          (if (anti-air-defender-sym? (exact-unit-type a)) (if any-flying-inv? -24.0 -6.0) 0.0) ; governor-param: AA priority bias
          (if (near-our-base? (u-x a) (u-y a)) -12.0 18.0))) ; governor-param: home-proximity bias
     (define mobile-defenders
       (filter (lambda ([a : Any]) (not (slow-siege-defender-sym? (exact-unit-type a))))
               friendly-combat))
     (define elig-defenders
       (if flying-only-inv?
           (filter (lambda ([a : Any]) (anti-air-defender-sym? (exact-unit-type a))) mobile-defenders)
           mobile-defenders))
     (define sorted-defenders
       (sort elig-defenders
             (lambda ([a : Any] [b : Any]) (< (defender-cost a) (defender-cost b)))))
     (define-values (rev-orders assigned-power)
       (for/fold ([orders : (Listof counter-drop-order) '()]
                  [acc-pwr : Float 0.0])
                 ([a (in-list sorted-defenders)])
         (define a-pwr (drop-unit-combat-power a))
         (define need-fp8? (< (length orders) min-fp8-cnt))
         (if (or (and (>= acc-pwr max-pull-power) (not need-fp8?))
                 (> (+ acc-pwr a-pwr) hard-cap-pwr)
                 (and (pair? orders)
                      (not need-fp8?)
                      (> (+ acc-pwr a-pwr) (* 1.05 max-pull-power)))) ; governor-param: 1.05x power tolerance
             (values orders acc-pwr)
             (let* ([atag (u-tag a)]
                    [at (exact-unit-type a)]
                    [aa? (anti-air-defender-sym? at)]
                    [best-tgt
                     (or (and aa?
                              (for/fold ([bt : (Option Any) #f]
                                         [bsc : Float -1e9]
                                         #:result bt)
                                        ([e (in-list enemy-drop-transports)])
                                (define loaded? (unit-loaded-transport? e))
                                (define sc (+ (if loaded? DROP-LOADED-FOCUS-FIRE-BONUS 15.0)
                                              (- (* 0.5 (dist-2d (u-x a) (u-y a) (u-x e) (u-y e))))))
                                (if (> sc bsc) (values e sc) (values bt bsc))))
                         (and (pair? unloaded-raiders) (not (u-flying? (car unloaded-raiders)))
                              (car unloaded-raiders))
                         primary-threat)]
                    [loaded-drop? (and (transport-unit-sym? (exact-unit-type best-tgt))
                                       (unit-loaded-transport? best-tgt))]
                    [prio (+ (drop-unit-combat-power best-tgt)
                             (if loaded-drop? DROP-LOADED-FOCUS-FIRE-BONUS 0.0))]
                    [reason : Symbol
                      (cond
                        [(and aa? loaded-drop?) 'aa-focus-loaded-drop-before-unload]
                        [(and aa? (transport-unit-sym? (exact-unit-type best-tgt)))
                         'aa-focus-enemy-transport]
                        [else 'proportional-drop-defense-split])]
                    [ord (counter-drop-order atag at 'attack-unit (u-tag best-tgt)
                                             (u-x best-tgt) (u-y best-tgt)
                                             prio primary-tag reason)])
               (values (cons ord orders) (+ acc-pwr a-pwr))))))
     ;; Worker evasion away from landing zone if threat landed right inside mineral line
     (define worker-pulls
       (for/list : (Listof counter-drop-order)
                 ([a (in-list ally-units)]
                  #:when (and (u-alive? a)
                              (> (u-tag a) 0)
                              (memq (exact-unit-type a) '(scv probe drone))
                              (<= (dist-2d (u-x a) (u-y a) ptx pty) 6.5)))
         (define wx (u-x a))
         (define wy (u-y a))
         (define dx (- wx ptx))
         (define dy (- wy pty))
         (define d (max 1e-4 (dist-2d 0.0 0.0 dx dy)))
         (define safe-pt (clamp-playable-pt (+ ptx (* 7.5 (/ dx d))) (+ pty (* 7.5 (/ dy d)))))
         (counter-drop-order (u-tag a) (exact-unit-type a) 'move primary-tag
                             (point2d-x safe-pt) (point2d-y safe-pt)
                             30.0 primary-tag 'evacuate-workers-from-drop)))
     (counter-drop-plan (length enemy-drop-transports)
                        drop-power
                        req-power
                        assigned-power
                        max-pull-power
                        total-army-power
                        (reverse rev-orders)
                        worker-pulls)]))

(: counter-drop-plan->sexps (-> counter-drop-plan (Listof (Listof Any))))
(define (counter-drop-plan->sexps plan)
  (append
   (for/list : (Listof (Listof Any)) ([ord (in-list (counter-drop-plan-orders plan))])
     (if (> (counter-drop-order-target-tag ord) 0)
         (list 'focus-fire
               (counter-drop-order-unit-tag ord)
               (counter-drop-order-target-tag ord)
               (counter-drop-order-tx ord)
               (counter-drop-order-ty ord))
         (list 'attack-pos
               (counter-drop-order-unit-tag ord)
               (counter-drop-order-tx ord)
               (counter-drop-order-ty ord))))
   (for/list : (Listof (Listof Any)) ([wp (in-list (counter-drop-plan-worker-pull-orders plan))])
     (list 'move
           (counter-drop-order-unit-tag wp)
           (counter-drop-order-tx wp)
           (counter-drop-order-ty wp)))))

;; =============================================================================
;; 5b. L59-P2 (`#1481`): 3-Race Cliff-Laddering Shuttle & Raid Evac/Base Rotation
;; =============================================================================

(: extract-passenger-types (-> Any (Listof Symbol)))
(define (extract-passenger-types tr-u)
  (cond
    [(not (hash? tr-u)) '()]
    [else
     (define ctypes (dyn-hash-ref tr-u 'cargo-types #f))
     (if (list? ctypes)
         (for/list : (Listof Symbol) ([s (in-list ctypes)] #:when (symbol? s)) s)
         (let ([raw (or (dyn-hash-ref tr-u 'passengers #f) (dyn-hash-ref tr-u 'cargo #f))])
           (if (list? raw)
               (for/fold ([acc : (Listof Symbol) '()] #:result (reverse acc))
                         ([item (in-list raw)])
                 (if (hash? item)
                     (let ([sym (exact-unit-type item)])
                       (if (eq? sym 'unknown) acc (cons sym acc)))
                     acc))
               '())))]))

;; Calibrates SC2 flyer `pos.z` air-height offset (`0.0` in canary-world/unit tests vs `~3.75` in live `SC2_x64`)
;; by comparing co-located flying and non-flying units within `<= 3.5t`, falling back to `3.75` on `hull-hp` frames.
(: calibrate-cliff-flyer-z-offset (-> (Listof Any) (Listof Any) Float))
(define (calibrate-cliff-flyer-z-offset ally-units enemy-units)
  (define all-u (append ally-units enemy-units))
  ;; Keep the original sample order. The first matching pair can determine
  ;; the offset, and the remainder of each army cannot change the sample.
  (define-values (flyers grounds)
    (for/fold ([fs : (Listof Any) '()] [gs : (Listof Any) '()]
               [nf : Integer 0] [ng : Integer 0]
               #:result (values (reverse fs) (reverse gs)))
              ([u (in-list all-u)]
               #:break (and (= nf 8) (= ng 16))) ; governor-param: sample eight flyers and sixteen ground units
      (cond
        [(not (u-alive? u)) (values fs gs nf ng)]
        [(u-flying? u)
         (if (and (< nf 8) (u-z u))
             (values (cons u fs) gs (add1 nf) ng)
             (values fs gs nf ng))]
        [(and (< ng 16) (u-z u)) (values fs (cons u gs) nf (add1 ng))]
        [else (values fs gs nf ng)])))
  (define-values (zero-match? air-off)
    (for*/fold ([zm? : Boolean #f]
                [off : (Option Float) #f])
               ([f (in-list flyers)]
                [g (in-list grounds)]
                #:break zm?)
      (define fz (u-z f))
      (define gz (u-z g))
      (define dfg (dist-2d (u-x f) (u-y f) (u-x g) (u-y g)))
      (if (and fz gz (<= dfg 3.5))
          (let ([dz (- fz gz)])
            (cond
              [(<= (abs dz) 0.55) (values #t off)]
              [(and (not off)
                    (or (and (>= dz 2.75) (<= dz 4.35))
                        (and (>= dz 1.80) (<= dz 4.35) (<= dfg 2.0)))) ; physics: co-located <=2.0t flyer cannot sit on separate cliff
               (values zm? dz)]
              [else (values zm? off)]))
          (values zm? off))))
  (cond
    [zero-match? 0.0]
    [air-off air-off]
    [(and (pair? all-u) (dyn-hash-has-key? (car all-u) 'hull-hp)) 3.75]
    [(for/or : Boolean ([u (in-list flyers)]) (dyn-hash-has-key? u 'hull-hp)) 3.75]
    [else 0.0]))

(: cliff-unit-terrain-z (-> Any Float (Option Float)))
(define (cliff-unit-terrain-z u flyer-z-off)
  (cond
    [(and (hash? u) (dyn-hash-has-key? u 'terrain-z))
     (define tz (dyn-hash-ref u 'terrain-z #f))
     (if (and (real? tz) (< -1e9 tz 1e9)) (->float tz) #f)]
    [else
     (define uz (u-z u))
     (and uz (if (u-flying? u) (- uz flyer-z-off) uz))]))

;; True when ground pathing from `(gx, gy, z_lower)` to `(lx, ly, z_upper)` is locally blocked
;; or requires a ramp detour `>= 1.75x` Euclidean distance.
(: cliff-ground-detour-warrants-elevator?
   (-> Float Float Float Float Float Float (Listof Any) (Listof Any) (Listof Any) Float Boolean))
(define (cliff-ground-detour-warrants-elevator? gx gy z-lo lx ly z-hi low-squad ally-units enemy-units flyer-z-off)
  (define explicit-ratio : (Option Float)
    (for/or : (Option Float) ([u (in-list low-squad)])
      (and (hash? u)
           (dyn-hash-has-key? u 'cliff-detour-ratio)
           (let ([r (dyn-hash-ref u 'cliff-detour-ratio #f)])
             (and (real? r) (->float r))))))
  (cond
    [explicit-ratio (>= explicit-ratio 1.75)]
    [else
     (define d-euclid (max 1.0 (dist-2d gx gy lx ly)))
     (define all-u (append ally-units enemy-units))
     (define min-ramp-path : Float
       (for/fold ([best : Float +inf.0])
                 ([r (in-list all-u)]
                  #:when (and (u-alive? r) (not (u-flying? r)) (not (u-structure? r))))
         (define rz (cliff-unit-terrain-z r flyer-z-off))
         (if (and rz (>= rz (+ z-lo 0.35)) (<= rz (- z-hi 0.35)))
             (let* ([rx (u-x r)]
                    [ry (u-y r)]
                    [blocked-ramp?
                     (for/or : Boolean ([b (in-list enemy-units)])
                       (and (u-alive? b) (u-structure? b)
                            (<= (dist-2d rx ry (u-x b) (u-y b)) 2.4)))]
                    [two-leg (+ (dist-2d gx gy rx ry) (dist-2d rx ry lx ly))])
               (if blocked-ramp? best (min best two-leg)))
             best)))
     (>= min-ramp-path (* 1.75 d-euclid))]))

;; Discovers a proactive or latched upper-cliff elevator target `(values dx dy dz)` for `tr-u`
;; when an offensive/flanking ground squad sits near a low-ground cliff rim (`z_upper - z_lower >= 1.5`,
;; horizontal distance `3.0..10.5t` to an undefended or spotter-revealed upper cliff lip, or uphill
;; enemy cluster where ground pathing detour is blocked or `>= 1.75x` Euclidean distance).
(: discover-proactive-cliff-target
   (-> Any (Listof Any) (Listof Any) (Listof Any) (Listof danger-zone)
       (Option transport-tracker) Integer Float Float Float Float
       (Option (Vector Float Float Float))))
(define (discover-proactive-cliff-target tr-u eligible-low-allies ally-units enemy-units zones
                                         tr current-frame home-x home-y lat-offset flyer-z-off)
  (define tr-tag (u-tag tr-u))
  (define tr-sym (exact-unit-type tr-u))
  (define tx (u-x tr-u))
  (define ty (u-y tr-u))
  (define cargo-used (u-cargo-space-taken tr-u))
  (define latch-ht (and tr (get-cliff-shuttle-dest-ht tr)))
  (define existing-latch
    (and latch-ht (hash-ref latch-ht tr-tag (lambda () #f))))
  (define threats (or (current-fleet-enemy-recs) (build-fleet-enemy-recs enemy-units)))
  (define radius (unit-collision-radius tr-sym))
  (define (covered? [x : Float] [y : Float]) : Boolean
    (for/or : Boolean ([e (in-list threats)]) (covers-air? e x y radius)))
  (cond
    ;; A loaded transport may be rescuing wounded units or executing a raid.
    ;; Continue only a ferry we started, while its landing site stays clear.
    [(> cargo-used 0)
     (and existing-latch
          (let ([x (cliff-shuttle-latch-dx existing-latch)]
                [y (cliff-shuttle-latch-dy existing-latch)]
                [passengers (extract-passenger-tags tr-u)])
            (cond
              [(or (> (- current-frame (cliff-shuttle-latch-frame existing-latch)) 300) ; governor-param: original ferry timeout
                   (and (pair? passengers)
                        (not (memv (cliff-shuttle-latch-passenger existing-latch) passengers)))
                   (point-in-danger-zones? x y zones 0.75)
                   (covered? x y))
               (when latch-ht (hash-remove! latch-ht tr-tag))
               #f]
              [else (vector x y (cliff-shuttle-latch-dz existing-latch))])))]
    [else
     (when latch-ht (hash-remove! latch-ht tr-tag))
     (define min-low-z : (Option Float)
       (for/fold ([mz : (Option Float) #f])
                 ([u (in-list eligible-low-allies)])
         (define uz (cliff-unit-terrain-z u flyer-z-off))
         (if uz (if mz (min mz uz) uz) mz)))
     (define low-squad : (Listof Any)
       (if min-low-z
           (for/list : (Listof Any)
                     ([u (in-list eligible-low-allies)]
                      #:when (let ([uz (cliff-unit-terrain-z u flyer-z-off)])
                               (and uz (<= (abs (- uz min-low-z)) 0.65))))
             u)
           '()))
     ;; Do not hijack an empty Warp Prism actively doing same-elevation weapon-backswing juggling!
     (define same-tier-backswing-fight? : Boolean
       (and (eq? tr-sym 'warp-prism)
            min-low-z
            (for/or : Boolean ([u (in-list low-squad)])
              (and (memq (exact-unit-type u) '(immortal archon colossus))
                   (<= (dist-2d tx ty (u-x u) (u-y u)) WARP-PRISM-PICKUP-RANGE)
                   (>= (u-weapon-cooldown-frames u) 10)
                   (for/or : Boolean ([e (in-list enemy-units)])
                     (define ez (cliff-unit-terrain-z e flyer-z-off))
                     (and (u-alive? e)
                          (<= (dist-2d (u-x u) (u-y u) (u-x e) (u-y e)) 9.5)
                          (or (not ez) (< (abs (- ez (or min-low-z 0.0))) 1.0))))))))
     (cond
       [(or (not min-low-z) same-tier-backswing-fight?) #f]
       [else
        (define z-lo min-low-z)
        (define-values (gx gy)
          (if (pair? low-squad)
              (let ([n (exact->inexact (length low-squad))])
                (values (/ (for/fold ([sx : Float 0.0]) ([u (in-list low-squad)]) (+ sx (u-x u))) n)
                        (/ (for/fold ([sy : Float 0.0]) ([u (in-list low-squad)]) (+ sy (u-y u))) n)))
              (values tx ty)))
        (define squad-cnt (max 1 (+ (length low-squad) (quotient cargo-used 2))))
        (define (upper-lip-safe-and-worthwhile? [lx : Float] [ly : Float] [lz : Float] [enemy-anchored? : Boolean]) : Boolean
          (and (not (point-in-danger-zones? lx ly zones 0.75))
               (cliff-ground-detour-warrants-elevator?
                gx gy z-lo lx ly lz low-squad ally-units enemy-units flyer-z-off)
               ;; Never self-elevator natural rally units back up into our own peaceful home main base!
               (not (and (not enemy-anchored?)
                         (for/or : Boolean ([b (in-list ally-units)])
                           (and (u-alive? b)
                                (memq (exact-unit-type b)
                                      '(command-center orbital-command planetary-fortress nexus hatchery lair hive))
                                (<= (dist-2d lx ly (u-x b) (u-y b)) 16.0)))
                         (not (for/or : Boolean ([e (in-list enemy-units)])
                                (and (u-alive? e) (<= (dist-2d lx ly (u-x e) (u-y e)) 24.0))))))
               ;; Check mobile defenders as well as static air defense.
               (not (covered? lx ly))
               ;; Undefended (`0` upper defenders) or locally winnable flank (`<= squad-cnt + 1`)
               (<= (for/sum : Integer ([e (in-list enemy-units)]
                                       #:when (let ([ez (cliff-unit-terrain-z e flyer-z-off)])
                                                (and (u-alive? e)
                                                     (not (u-structure? e))
                                                     (not (memq (exact-unit-type e) '(scv probe drone larva egg)))
                                                     (or (not ez) (>= ez (- lz 0.6)))
                                                     (<= (dist-2d lx ly (u-x e) (u-y e)) 6.5))))
                     1)
                   (+ squad-cnt 1))))
        ;; 1. Proactive Spotter-Revealed Upper Cliff Rim (`z_upper - z_lower >= 1.5`, `3.0..10.5t` horizontal)!
        (define spotter-target : (Option (Vector Float Float Float))
          (for/fold ([best : (Option (Vector Float Float Float)) #f]
                     [best-sc : Float -1e9]
                     #:result best)
                    ([s (in-list ally-units)]
                     #:when (and (u-alive? s)
                                 (not (u-structure? s))
                                 (not (= (u-tag s) tr-tag))))
            (define sz (cliff-unit-terrain-z s flyer-z-off))
            (cond
              [(not (and sz (>= (- sz z-lo) 1.5) (<= (- sz z-lo) 5.5))) ; physics: 1.5..5.5z SC2 1-to-2 cliff-tier elevation band
               (values best best-sc)]
              [else
               (define sx (u-x s))
               (define sy (u-y s))
               (define d-gs (dist-2d gx gy sx sy))
               (cond
                 [(or (< d-gs 2.4) (> d-gs 12.0))
                  (values best best-sc)]
                 [else
                  (define ux (/ (- sx gx) (max 0.1 d-gs)))
                  (define uy (/ (- sy gy) (max 0.1 d-gs)))
                  (define clamped-r (max 3.2 (min 10.2 d-gs)))
                  (define pt
                    (clamp-playable-pt (+ gx (* clamped-r ux) (* (* 0.5 lat-offset) (- uy)))
                                       (+ gy (* clamped-r uy) (* (* 0.5 lat-offset) ux))))
                  (define lx (point2d-x pt))
                  (define ly (point2d-y pt))
                  (define d-lip (dist-2d gx gy lx ly))
                  (define backward-toward-home-in-flat-contact?
                    (and (< (dist-2d lx ly home-x home-y) (- (dist-2d gx gy home-x home-y) 2.0))
                         (for/or : Boolean ([e (in-list enemy-units)])
                           (define ez (cliff-unit-terrain-z e flyer-z-off))
                           (and (u-alive? e)
                                (<= (dist-2d gx gy (u-x e) (u-y e)) 15.0)
                                (or (not ez) (< (abs (- ez z-lo)) 1.0))))))
                  (if (and (>= d-lip 3.0)
                           (<= d-lip 10.5)
                           (not backward-toward-home-in-flat-contact?)
                           (upper-lip-safe-and-worthwhile? lx ly sz #f))
                      (let* ([spot-ut (exact-unit-type s)]
                             [dedicated-spotter-bonus
                              (if (memq spot-ut '(observer observer-siege-mode overseer overseer-siege-mode
                                                           overlord oracle phoenix raven))
                                  25.0
                                  10.0)]
                             [away-from-home (min 30.0 (* 0.25 (dist-2d gx gy home-x home-y)))]
                             [sc (+ dedicated-spotter-bonus away-from-home (- 15.0 d-lip))])
                        (if (> sc best-sc)
                            (values (vector lx ly sz) sc)
                            (values best best-sc)))
                      (values best best-sc))])])))
        ;; 2. Visible Uphill Enemy / Structure Cliff Rim (`z_upper - z_lower >= 1.5`)
        (define uphill-enemy-target : (Option (Vector Float Float Float))
          (if spotter-target
              #f
              (let ([uphill-es
                     (for/list : (Listof Any)
                               ([e (in-list enemy-units)]
                                #:when (let ([ez (cliff-unit-terrain-z e flyer-z-off)])
                                         (and (u-alive? e)
                                              (not (u-flying? e))
                                              ez
                                              (>= (- ez z-lo) 1.5)
                                              (<= (dist-2d tx ty (u-x e) (u-y e)) 20.0))))
                       e)])
                (if (null? uphill-es)
                    #f
                    (let* ([ne (exact->inexact (length uphill-es))]
                           [ecx (/ (for/fold ([s : Float 0.0]) ([e (in-list uphill-es)]) (+ s (u-x e))) ne)]
                           [ecy (/ (for/fold ([s : Float 0.0]) ([e (in-list uphill-es)]) (+ s (u-y e))) ne)]
                           [ez-avg (/ (for/fold ([s : Float 0.0]) ([e (in-list uphill-es)])
                                        (+ s (or (cliff-unit-terrain-z e flyer-z-off) (+ z-lo 2.0))))
                                      ne)]
                           [dx (- gx ecx)]
                           [dy (- gy ecy)]
                           [dn (max 0.1 (dist-2d 0.0 0.0 dx dy))]
                           [ux (/ dx dn)]
                           [uy (/ dy dn)]
                           [land-pt (clamp-playable-pt (+ ecx (* 3.2 ux) (* lat-offset (- uy)))
                                                       (+ ecy (* 3.2 uy) (* lat-offset ux)))]
                           [lx (point2d-x land-pt)]
                           [ly (point2d-y land-pt)]
                           [d-lip (dist-2d gx gy lx ly)])
                      (if (and (>= d-lip 2.5)
                               (<= d-lip 14.0)
                               (upper-lip-safe-and-worthwhile? lx ly ez-avg #t))
                          (vector lx ly ez-avg)
                          #f))))))
        (or spotter-target uphill-enemy-target)])]))

;; 3-Race Cliff-Laddering Shuttle (`medivac`, `warp-prism` / `warp-prism-phasing`, `overlord-transport`):
;; Ferries friendly ground units at `z_lo` across an unpathable/long-detour (`>= 1.75x`) cliff rim onto
;; `(dest-x, dest-y)` at `dest-z` whenever `z_upper - z_lower >= 1.5`, either toward an explicit
;; `(dest-x, dest-y, dest-z)` or proactively toward a spotter-revealed / undefended upper cliff lip!
(: plan-cliff-ladder-shuttle
   (->* ((Listof Any) (Listof Any))
        (#:dest-x (U Real 'auto)
         #:dest-y (U Real 'auto)
         #:dest-z (U Real 'auto)
         #:home-x Real
         #:home-y Real
         #:danger-zones (Listof danger-zone)
         #:tracker (Option transport-tracker)
         #:current-frame Integer)
        (Listof transport-directive)))
(define (plan-cliff-ladder-shuttle ally-units enemy-units
                                   #:dest-x [dest-x 'auto]
                                   #:dest-y [dest-y 'auto]
                                   #:dest-z [dest-z 'auto]
                                   #:home-x [home-x SC2-DEFAULT-HOME-BASE-X]
                                   #:home-y [home-y SC2-DEFAULT-HOME-BASE-Y]
                                   #:danger-zones [zones '()]
                                   #:tracker [tr #f]
                                   #:current-frame [current-frame 0])
  (define explicit-dest?
    (and (real? dest-x) (real? dest-y) (real? dest-z)))
  (define transports : (Listof Any)
    (for/list : (Listof Any)
              ([a (in-list ally-units)]
               #:when (and (u-alive? a)
                           (> (u-tag a) 0)
                           (transport-unit-sym? (exact-unit-type a))
                           (transport-fit-for-pickup? a)))
      a))
  (define latch-ht (and tr (get-cliff-shuttle-dest-ht tr)))
  (define has-active-latch?
    (and latch-ht
         (for/or : Boolean ([tr-u (in-list transports)])
           (hash-has-key? latch-ht (u-tag tr-u)))))
  (define flyer-z-off
    (if (null? transports) 0.0 (calibrate-cliff-flyer-z-offset ally-units enemy-units)))
  (define has-elevation-delta? : Boolean
    (or explicit-dest?
        has-active-latch?
        (and (pair? transports)
             (let-values ([(min-tz max-tz)
                           (for/fold ([mn : Float +inf.0]
                                      [mx : Float -inf.0])
                                     ([u (in-list (append ally-units enemy-units))])
                             (define tz (cliff-unit-terrain-z u flyer-z-off))
                             (if tz (values (min mn tz) (max mx tz)) (values mn mx)))])
               (and (< min-tz max-tz) (>= (- max-tz min-tz) 1.5)))))) ; physics: >=1.5z cliff elevation delta fast-gate
  (define hx (->float home-x))
  (define hy (->float home-y))
  (define claimed-units : (Mutable-HashTable Integer Boolean) (make-hasheqv))
  (if (or (null? transports) (not has-elevation-delta?))
      '()
      (for/fold ([acc : (Listof transport-directive) '()]
                 [tr-idx : Integer 0]
                 #:result (reverse acc))
                ([tr-u (in-list transports)])
    (define tr-tag (u-tag tr-u))
    (define tr-sym (exact-unit-type tr-u))
    (define tx (u-x tr-u))
    (define ty (u-y tr-u))
    (define cargo-used (u-cargo-space-taken tr-u))
    (define cargo-free (max 0 (- TRANSPORT-MAX-CARGO-CAPACITY cargo-used)))
    (define ptags (extract-passenger-tags tr-u))
    (define unload-ab (transport-unload-ability-id tr-sym))
    (define p-range (transport-pickup-range tr-sym))
    (define lat-off (if (even? tr-idx) -1.2 1.2))
    (define raw-near-allies : (Listof Any)
      (for/list : (Listof Any)
                ([a (in-list ally-units)]
                 #:when (let ([ut (exact-unit-type a)]
                              [uz (cliff-unit-terrain-z a flyer-z-off)])
                          (and (u-alive? a)
                               (> (u-tag a) 0)
                               (not (hash-has-key? claimed-units (u-tag a)))
                               (not (u-flying? a))
                               (not (u-structure? a))
                               (not (memq ut '(scv probe drone mule larva egg
                                               lurker-burrowed lurker-mp-burrowed siege-tank-sieged widow-mine-burrowed)))
                               (not (eq? (dyn-hash-ref a 'burrowed #f) #t))
                               (not (eq? (dyn-hash-ref a 'is-burrowed #f) #t))
                               (transport-race-accepts-unit? tr-sym ut)
                               uz
                               (<= (dist-2d tx ty (u-x a) (u-y a)) 14.0))))
        a))
    (define resolved-dest : (Option (Vector Float Float Float))
      (if explicit-dest?
          (vector (->float (assert dest-x real?))
                  (->float (assert dest-y real?))
                  (->float (assert dest-z real?)))
          (discover-proactive-cliff-target
           tr-u raw-near-allies ally-units enemy-units zones
           tr current-frame hx hy lat-off flyer-z-off)))
    (cond
      [(not resolved-dest)
       (values acc (+ tr-idx 1))]
      [else
       (define dx-f (vector-ref resolved-dest 0))
       (define dy-f (vector-ref resolved-dest 1))
       (define dz-f (vector-ref resolved-dest 2))
       (define d-dest (dist-2d tx ty dx-f dy-f))
       (define dest-safe? (not (point-in-danger-zones? dx-f dy-f zones 0.5)))
       (define (cliff-priority [u : Any]) : Float
         (define ut (exact-unit-type u))
         (define d (dist-2d tx ty (u-x u) (u-y u)))
         (- d
            (cond
              [(memq ut '(siege-tank lurker lurker-mp immortal archon colossus)) 20.0]
              [(memq ut '(marauder roach ravager stalker)) 6.0]
              [else 0.0])))
       (define ground-cands : (Listof Any)
         (sort
          (for/list : (Listof Any)
                    ([a (in-list raw-near-allies)]
                     #:when (let ([ut (exact-unit-type a)]
                                  [uz (cliff-unit-terrain-z a flyer-z-off)])
                              (and (<= (unit-cargo-size ut) cargo-free)
                                   (not (unsafe-pickup-approach? tr-u enemy-units (u-x a) (u-y a)))
                                   uz
                                   (if explicit-dest?
                                       (>= (abs (- uz dz-f)) 1.5)
                                       (>= (- dz-f uz) 1.5)))))
            a)
          (lambda ([a : Any] [b : Any])
            (< (cliff-priority a) (cliff-priority b)))))
       (define adjacent-loadable? : Boolean
         (and (pair? ground-cands)
              (> d-dest 2.2)
              (<= (dist-2d tx ty (u-x (car ground-cands)) (u-y (car ground-cands)))
                  (+ p-range 1.2))))
       (define dir : (Option transport-directive)
         (cond
           [(and (eq? tr-sym 'warp-prism-phasing)
                 (or (> cargo-used 0) (pair? ground-cands)))
            (transport-directive tr-tag tr-sym 'morph-warp-prism-transport
                                 'morph-warp-prism-transport MORPH-WARP-PRISM-TRANSPORT-ABILITY-ID
                                 tr-tag '() tx ty 'cliff-ladder-unphase)]
           ;; If loaded & ready to hop (no more fitting adjacent passengers, or full, or already on upper lip), deliver & unload!
           [(and (> cargo-used 0)
                 (not adjacent-loadable?)
                 (or (null? ground-cands) (<= cargo-free 1) (<= d-dest 6.0)))
            (define cliff-unloading? (transport-unload-channel-locked? tr-u tr tr-tag current-frame))
            (cond
              [cliff-unloading? #f]
              [(and (<= d-dest 2.4) dest-safe?)
               (when latch-ht (hash-remove! latch-ht tr-tag))
               (transport-directive tr-tag tr-sym 'transport-drop-point (transport-unload-ability-sym tr-sym)
                                    unload-ab 0 ptags dx-f dy-f 'cliff-ladder-unload)]
              [else
               ;; Keep the original pickup frame across repeated movement orders.
               (transport-directive tr-tag tr-sym 'move-to-drop 'move 16
                                    tr-tag ptags dx-f dy-f 'cliff-ladder-transit-plateau)])]
           ;; Empty or partially loaded with eligible ground allies waiting at `z_lo` -> scoop them!
           [(pair? ground-cands)
            (define u (car ground-cands))
            (define uid (u-tag u))
            (define ux (u-x u))
            (define uy (u-y u))
            (hash-set! claimed-units uid #t)
            (if (<= (dist-2d tx ty ux uy) p-range)
                (begin
                  ;; A move to a pickup site does not establish cargo ownership.
                  ;; Keep the first passenger and departure time across extra loads.
                  (when (and latch-ht (zero? cargo-used))
                    (hash-set! latch-ht tr-tag (cliff-shuttle-latch dx-f dy-f dz-f uid current-frame)))
                  (when tr
                    (transport-tracker-record-pickup! tr tr-tag uid current-frame)
                    (transport-tracker-record-load! tr tr-tag current-frame))
                  (transport-directive tr-tag tr-sym 'load-unit 'load-transport
                                       LOAD-TRANSPORT-ABILITY-ID uid (list uid) ux uy 'cliff-ladder-load))
                (transport-directive tr-tag tr-sym 'approach-save-pickup 'move 16
                                     uid (list uid) ux uy 'cliff-ladder-approach))]
           [else #f]))
       (values (if dir (cons dir acc) acc) (+ tr-idx 1))]))))

;; Outnumbered Raid Squad Evacuation, Medivac Boost Escape & Base-to-Base Shield-Regen Rotation:
;; Handles all 3 races' drop raids (`archon-drop`, `bio-drop`, `widow-mine`, `ling-drop`, etc.)
;; when raiders are locally outnumbered (`< evac-ratio`), threatened by AA, or an Archon drops
;; below 45% shields / gets surrounded by `>= 4` melee units within `2.5t`.
(: plan-raid-evac-and-rotate
   (->* ((Listof Any) (Listof Any))
        (#:home-x Real
         #:home-y Real
         #:enemy-targets (Listof (Pair Real Real))
         #:tracker (Option transport-tracker)
         #:current-frame Integer)
        (Listof transport-directive)))
(define (plan-raid-evac-and-rotate ally-units enemy-units
                                   #:home-x [home-x SC2-DEFAULT-HOME-BASE-X]
                                   #:home-y [home-y SC2-DEFAULT-HOME-BASE-Y]
                                   #:enemy-targets [enemy-targets '()]
                                   #:tracker [tr #f]
                                   #:current-frame [current-frame 0])
  (define hx (->float home-x))
  (define hy (->float home-y))
  (define transports : (Listof Any)
    (for/list : (Listof Any)
              ([a (in-list ally-units)]
               #:when (and (u-alive? a)
                           (> (u-tag a) 0)
                           (transport-unit-sym? (exact-unit-type a))
                           (> (dist-2d (u-x a) (u-y a) hx hy) 20.0)))
      a))
  (for/fold ([acc : (Listof transport-directive) '()] #:result (reverse acc))
            ([tr-u (in-list transports)])
    (define tr-tag (u-tag tr-u))
    (define tr-sym (exact-unit-type tr-u))
    (define tx (u-x tr-u))
    (define ty (u-y tr-u))
    (define cargo-used (u-cargo-space-taken tr-u))
    (define cargo-free (max 0 (- TRANSPORT-MAX-CARGO-CAPACITY cargo-used)))
    (define ptags (extract-passenger-tags tr-u))
    (define ptypes (extract-passenger-types tr-u))
    (define p-range (transport-pickup-range tr-sym))
    ;; Ground raid allies operating within 10.0t of this transport (completed mobile units ONLY)
    (define local-raiders : (Listof Any)
      (for/list : (Listof Any)
                ([a (in-list ally-units)]
                 #:when (let ([ut (exact-unit-type a)])
                          (and (u-alive? a)
                               (> (u-tag a) 0)
                               (u-completed? a)
                               (not (u-flying? a))
                               (not (u-structure? a))
                               (not (memq ut '(siege-tank-sieged widow-mine-burrowed lurker-burrowed lurker-mp-burrowed)))
                               (not (eq? (dyn-hash-ref a 'burrowed #f) #t))
                               (not (eq? (dyn-hash-ref a 'is-burrowed #f) #t))
                               (transport-race-accepts-unit? tr-sym ut)
                               (<= (dist-2d tx ty (u-x a) (u-y a)) 10.0))))
        a))
    (define warping-under-tr? : Boolean
      (and (eq? tr-sym 'warp-prism-phasing)
           (for/or : Boolean ([a (in-list ally-units)])
             (and (u-alive? a) (not (u-flying? a)) (not (u-structure? a))
                  (not (u-completed? a))
                  (<= (dist-2d tx ty (u-x a) (u-y a)) 7.5)))))
    (define local-enemies : (Listof Any)
      (for/list : (Listof Any)
                ([e (in-list enemy-units)]
                 #:when (and (u-alive? e)
                             (> (u-tag e) 0)
                             (not (u-structure? e))
                             (not (memq (exact-unit-type e) '(scv probe drone mule larva egg overlord observer changeling)))
                             (<= (dist-2d tx ty (u-x e) (u-y e)) 11.5)))
        e))
    (define aa-cnt
      (for/sum : Integer ([e (in-list local-enemies)]
                          #:when (and (anti-air-defender-sym? (exact-unit-type e))
                                      (<= (dist-2d tx ty (u-x e) (u-y e)) 9.0)))
        1))
    (define all-raid-syms (append ptypes (map exact-unit-type local-raiders)))
    (define prof (infer-drop-profile tr-sym all-raid-syms))
    (define local-ally-pwr
      (for/fold ([s : Float 0.0]) ([a (in-list local-raiders)])
        (+ s (drop-unit-combat-power a))))
    (define local-enemy-pwr
      (for/fold ([s : Float 0.0]) ([e (in-list local-enemies)])
        (+ s (drop-unit-combat-power e))))
    ;; L59-P2 (`n05` fix): Archon shield-regen pickup ONLY when shields `< 25%` OR hull `< 60%`
    ;; (never yank winning Archons at `< 45%` shields mid-fight!)
    (define archon-evac-target : (Option Any)
      (for/or : (Option Any) ([a (in-list local-raiders)])
        (and (eq? (exact-unit-type a) 'archon)
             (let* ([sh (u-shield a 360.0)]
                    [msh (max 1.0 (u-max-shield a 360.0))]
                    [sh-rat (/ sh msh)]
                    [hp (u-hp a 10.0)]
                    [mhp (max 1.0 (u-max-hp a 10.0))]
                    [hp-rat (/ hp mhp)])
               (or (< sh-rat 0.25) (< hp-rat 0.60)))
             a)))
    ;; L59-P2 (`n18` fix): Banelings closing within `<= 6.5t` of ground Bio trigger immediate evac pickup!
    (define baneling-threat-near-raiders? : Boolean
      (and (pair? local-raiders)
           (for/or : Boolean ([e (in-list local-enemies)])
             (and (eq? (exact-unit-type e) 'baneling)
                  (for/or : Boolean ([r (in-list local-raiders)])
                    (<= (dist-2d (u-x e) (u-y e) (u-x r) (u-y r)) 6.5))))))
    (define outnumbered?
      (and (>= (length local-enemies) 2)
           (> local-enemy-pwr 0.0)
           (< local-ally-pwr (* (drop-profile-evac-ratio prof) local-enemy-pwr))))
    (define raiders-in-danger?
      (or outnumbered?
          baneling-threat-near-raiders?
          (>= aa-cnt 3)
          (and (>= aa-cnt 2) (< (u-hp-ratio tr-u) 0.72))
          (and archon-evac-target #t)))
    ;; Hull damage calls for withdrawing existing cargo. It says nothing
    ;; about whether a ground unit needs to be picked up.
    (define danger-evac?
      (or raiders-in-danger? (and (> cargo-used 0) (< (u-hp-ratio tr-u) 0.50))))
    (define next-rotate-base : (Option (Pair Float Float))
      (and (drop-profile-rotate-base? prof)
           (>= (u-hp-ratio tr-u) 0.55)
           (for/or : (Option (Pair Float Float)) ([pt (in-list enemy-targets)])
             (define px (->float (car pt)))
             (define py (->float (cdr pt)))
             (and (>= (dist-2d tx ty px py) 18.0) (cons px py)))))
    (define dir : (Option transport-directive)
      (cond
        [(or (not danger-evac?)
             (and (not (current-fleet-enemy-recs)) (transport-breakaway tr-u enemy-units))) #f]
        [(and raiders-in-danger? (pair? local-raiders) (> cargo-free 0)
              (transport-fit-for-pickup? tr-u))
         (define pick-cand : (Option Any)
           (or (and archon-evac-target (<= (unit-cargo-size 'archon) cargo-free) archon-evac-target)
               (let ([fits (filter (lambda ([a : Any]) (<= (unit-cargo-size (exact-unit-type a)) cargo-free))
                                   local-raiders)])
                 (and (pair? fits)
                      (argmin (lambda ([a : Any]) (dist-2d tx ty (u-x a) (u-y a))) fits)))))
         (cond
           [(or (not pick-cand) (unsafe-pickup-approach? tr-u enemy-units
                                                           (u-x pick-cand) (u-y pick-cand))) #f]
           [(eq? tr-sym 'warp-prism-phasing)
            (if (and warping-under-tr? (>= (u-hp-ratio tr-u) 0.35))
                #f
                (transport-directive tr-tag tr-sym 'morph-warp-prism-transport
                                     'morph-warp-prism-transport MORPH-WARP-PRISM-TRANSPORT-ABILITY-ID
                                     tr-tag '() tx ty 'raid-evac-unphase))]
           [else
            (define uid (u-tag pick-cand))
            (define ux (u-x pick-cand))
            (define uy (u-y pick-cand))
            (if (<= (dist-2d tx ty ux uy) p-range)
                (begin
                  (when tr
                    (transport-tracker-record-pickup! tr tr-tag uid current-frame)
                    (transport-tracker-record-load! tr tr-tag current-frame))
                  (transport-directive tr-tag tr-sym 'load-unit 'load-transport
                                       LOAD-TRANSPORT-ABILITY-ID uid (list uid) ux uy
                                       (if archon-evac-target 'archon-shield-regen-pickup 'raid-evac-pickup)))
                (transport-directive tr-tag tr-sym 'approach-save-pickup 'move 16
                                     uid (list uid) ux uy 'raid-evac-approach))])]
        ;; Priority 2: Loaded with evacuated squad -> Boost / rotate to next base (Archon shield regen) or escape home!
        [(> cargo-used 0)
         (define raw-dx (if next-rotate-base (car next-rotate-base) hx))
         (define raw-dy (if next-rotate-base (cdr next-rotate-base) hy))
         (define evac-aa-pts (collect-static-aa-pts enemy-units))
         (define-values (dest-x dest-y)
           (if (pair? evac-aa-pts)
               (compute-static-aa-detour-pt tx ty raw-dx raw-dy evac-aa-pts)
               (values raw-dx raw-dy)))
         (define reason (if next-rotate-base 'raid-rotate-next-base-regen 'raid-evac-escape-home))
         (define last-boost
           (if tr (hash-ref (transport-tracker-medivac-last-boost tr) tr-tag (lambda () -1000)) -1000))
         (if (and (eq? tr-sym 'medivac) (u-boost-ready? tr-u)
                  (not (boost-pending? tr tr-tag current-frame))
                  (>= (- current-frame last-boost) 224))
             (transport-directive tr-tag tr-sym 'medivac-boost 'medivac-boost
                                 MEDIVAC-BOOST-ABILITY-ID tr-tag ptags dest-x dest-y 'raid-evac-medivac-boost)
             (transport-directive tr-tag tr-sym 'hold-and-reposition 'move 16
                                  tr-tag ptags dest-x dest-y reason))]
        [else #f]))
    (if dir (cons dir acc) acc)))

;; Protected Speed-Prism HT Storm-Bus:
;; When `enemy-ghosts >= 2` or `enemy-vipers >= 2`, stages 1 unphased Warp Prism `6.0t` behind
;; the main army concave (outside `11.5t` Ghost EMP threat) carrying up to `2` High Templars
;; (`>= 75e`), executing `drop -> instant psi-storm (1036) -> 14f re-pickup`.
;; Main-Army Negative Guards:
;;   1) Requires `>= 3` main ground combat allies (never hijacks solo retreats or empty fields).
;;   2) Pre-loads ONLY Storm-ready HTs (`energy >= 75.0`), never kidnapping retreating dry casters!
(: plan-warp-prism-ht-storm-bus
   (->* ((Listof Any) (Listof Any))
        (#:tracker (Option transport-tracker)
         #:current-frame Integer
         #:home-x Real
         #:home-y Real
         #:danger-zones (Listof danger-zone)
         #:enemy-ghost-count (Option Integer)
         #:enemy-viper-count (Option Integer))
        (Option transport-directive)))
(define (plan-warp-prism-ht-storm-bus
         ally-units enemy-units
         #:tracker [tr #f]
         #:current-frame [current-frame 0]
         #:home-x [home-x SC2-DEFAULT-HOME-BASE-X]
         #:home-y [home-y SC2-DEFAULT-HOME-BASE-Y]
         #:danger-zones [zones '()]
         #:enemy-ghost-count [explicit-ghosts #f]
         #:enemy-viper-count [explicit-vipers #f])
  (define ghost-enemies : (Listof Any)
    (for/list : (Listof Any) ([e (in-list enemy-units)]
                              #:when (and (u-alive? e) (eq? (exact-unit-type e) 'ghost)))
      e))
  (define ghost-cnt : Integer
    (or explicit-ghosts (length ghost-enemies)))
  (define viper-cnt : Integer
    (or explicit-vipers
        (for/sum : Integer ([e (in-list enemy-units)]
                            #:when (and (u-alive? e) (eq? (exact-unit-type e) 'viper)))
          1)))
  (cond
    [(not (or (>= ghost-cnt 2) (>= viper-cnt 2)))
     (when tr (hash-clear! (get-storm-bus-prism-ht tr)))
     #f]
    [else
     ;; Main-Army Negative Guard #1: Require >= 3 non-HT, non-worker friendly ground combat units
     (define-values (main-cnt main-sx main-sy)
       (for/fold ([n : Integer 0] [sx : Float 0.0] [sy : Float 0.0])
                 ([a (in-list ally-units)]
                  #:when (let ([ut (exact-unit-type a)])
                           (and (u-alive? a)
                                (not (u-flying? a))
                                (not (u-structure? a))
                                (not (memq ut '(scv probe drone mule high-templar larva egg))))))
         (values (add1 n) (+ sx (u-x a)) (+ sy (u-y a)))))
     (cond
       [(< main-cnt 3)
        (when tr (hash-clear! (get-storm-bus-prism-ht tr)))
        #f]
       [else
        (define front-x (/ main-sx (->float main-cnt)))
        (define front-y (/ main-sy (->float main-cnt)))
        (define hx (->float home-x))
        (define hy (->float home-y))
        (define candidate-prisms : (Listof Any)
          (for/list : (Listof Any)
                    ([a (in-list ally-units)]
                     #:when (and (u-alive? a)
                                 (> (u-tag a) 0)
                                 (eq? (exact-unit-type a) 'warp-prism)
                                 (transport-fit-for-pickup? a)
                                 (>= (u-hp-ratio a) 0.45)
                                 (<= (dist-2d front-x front-y (u-x a) (u-y a)) 24.0))) ; physics: <= 24.0t army escort reach
            a))
        (cond
          [(null? candidate-prisms)
           (when tr (hash-clear! (get-storm-bus-prism-ht tr)))
           #f]
          [else
           (define prism
             (argmin (lambda ([p : Any]) (dist-2d front-x front-y (u-x p) (u-y p)))
                     candidate-prisms))
           (define ptag (u-tag prism))
           (define px (u-x prism))
           (define py (u-y prism))
           (define cargo-used (u-cargo-space-taken prism))
           (define cargo-free (max 0 (- TRANSPORT-MAX-CARGO-CAPACITY cargo-used)))
           (define ptags (extract-passenger-tags prism))
           (define ptypes (extract-passenger-types prism))
           ;; Compute safe rear staging slot `6.0t` behind main concave and `> 11.5t` from visible Ghosts!
           (define rdx (- hx front-x))
           (define rdy (- hy front-y))
           (define rd (max 0.01 (dist-2d 0.0 0.0 rdx rdy)))
           (define raw-stage-pt
             (clamp-playable-pt (+ front-x (* 6.0 (/ rdx rd)))
                                (+ front-y (* 6.0 (/ rdy rd)))))
           (define-values (stage-x stage-y)
             (for/fold ([sx0 : Float (point2d-x raw-stage-pt)]
                        [sy0 : Float (point2d-y raw-stage-pt)])
                       ([g (in-list ghost-enemies)])
               (define gx (u-x g))
               (define gy (u-y g))
               (define dg (dist-2d sx0 sy0 gx gy))
               ;; Ghost EMP threat radius = 10.0t cast + 1.5t splash = 11.5t; push to 12.2t safe buffer!
               (if (<= dg 11.8)
                   (let* ([vx (- sx0 gx)]
                          [vy (- sy0 gy)]
                          [vn (max 0.01 (dist-2d 0.0 0.0 vx vy))]
                          [pushed (clamp-playable-pt (+ gx (* 12.2 (/ vx vn)))
                                                     (+ gy (* 12.2 (/ vy vn))))])
                     (values (point2d-x pushed) (point2d-y pushed)))
                   (values sx0 sy0))))

           (define drop-ht (if tr (get-storm-bus-drop-ht tr) #f))
           ;; Priority 1: `14f` Post-Storm Re-Pickup of dropped HTs (or immediate once energy < 75e after casting 1036!)
           (define repickup-ht : (Option Any)
             (and (> cargo-free 1)
                  drop-ht
                  (for/or : (Option Any) ([a (in-list ally-units)])
                    (and (u-alive? a)
                         (eq? (exact-unit-type a) 'high-templar)
                         (<= (dist-2d px py (u-x a) (u-y a)) 9.5)
                         (let ([df (hash-ref drop-ht (u-tag a) (lambda () #f))])
                           (and df
                                (or (>= (- current-frame df) 14)
                                    (< (u-energy-val a) 75.0)))) ; sc2-constant: 75e Psi Storm cost
                         a))))
           ;; Enemy combat cluster within 13.5t of front concave ready for Storm drop
           (define storm-cluster-enemies : (Listof Any)
             (for/list : (Listof Any)
                       ([e (in-list enemy-units)]
                        #:when (and (u-alive? e)
                                    (not (u-structure? e))
                                    (not (memq (exact-unit-type e) '(scv probe drone mule larva egg interceptor observer overlord)))
                                    (<= (dist-2d front-x front-y (u-x e) (u-y e)) 13.5)))
               e))
           (define has-storm-target-cluster? (>= (length storm-cluster-enemies) 2))
           (define carrying-ht?
             (or (not (not (memq 'high-templar ptypes)))
                 (and tr (> (hash-ref (get-storm-bus-prism-ht tr) ptag (lambda () 0)) 0) (> cargo-used 0))))
           ;; Main-Army Negative Guard #2: ONLY pre-load Storm-ready (`energy >= 75.0`) non-hallucination HTs!
           (define preload-ht-cand : (Option Any)
             (and (< cargo-used 4)
                  (>= cargo-free 2)
                  (let ([hts
                         (for/list : (Listof Any)
                                   ([a (in-list ally-units)]
                                    #:when (let ([atag (u-tag a)])
                                             (and (u-alive? a)
                                                  (> atag 0)
                                                  (not (memv atag ptags))
                                                  (eq? (exact-unit-type a) 'high-templar)
                                                  (not (eq? (dyn-hash-ref a 'is-hallucination #f) #t))
                                                  (not (eq? (dyn-hash-ref a 'hallucination #f) #t))
                                                  (>= (u-energy-val a) 75.0) ; sc2-constant: >= 75e Storm-ready guard
                                                  (<= (dist-2d front-x front-y (u-x a) (u-y a)) 14.0)
                                                  (not (and drop-ht
                                                            (let ([df (hash-ref drop-ht atag (lambda () #f))])
                                                              (and df (< (- current-frame df) 14))))))))
                           a)])
                    (and (pair? hts)
                         (argmin (lambda ([h : Any]) (dist-2d px py (u-x h) (u-y h))) hts)))))
           (cond
             [repickup-ht
              (define htag (u-tag repickup-ht))
              (define hx0 (u-x repickup-ht))
              (define hy0 (u-y repickup-ht))
              (if (<= (dist-2d px py hx0 hy0) WARP-PRISM-PICKUP-RANGE)
                  (begin
                    (when tr
                      (when drop-ht (hash-remove! drop-ht htag))
                      (hash-set! (get-storm-bus-prism-ht tr) ptag current-frame)
                      (transport-tracker-record-pickup! tr ptag htag current-frame)
                      (transport-tracker-record-load! tr ptag current-frame))
                    (transport-directive ptag 'warp-prism 'load-unit 'load-transport
                                         LOAD-TRANSPORT-ABILITY-ID htag (list htag) hx0 hy0
                                         'storm-bus-post-storm-repickup))
                  (transport-directive ptag 'warp-prism 'approach-save-pickup 'move
                                       16 htag (list htag) hx0 hy0
                                       'storm-bus-approach-post-storm-ht))]
             [(and carrying-ht? has-storm-target-cluster?)
              (define ne (->float (length storm-cluster-enemies)))
              (define ecx (/ (for/fold ([s : Float 0.0]) ([e (in-list storm-cluster-enemies)]) (+ s (u-x e))) ne))
              (define ecy (/ (for/fold ([s : Float 0.0]) ([e (in-list storm-cluster-enemies)]) (+ s (u-y e))) ne))
              (define vdx (- stage-x ecx))
              (define vdy (- stage-y ecy))
              (define vdn (max 0.01 (dist-2d 0.0 0.0 vdx vdy)))
              ;; Drop at `8.6t` from target cluster (inside 9.0t Psi Storm cast range), nudged > 11.5t from Ghosts if possible
              (define base-drop
                (clamp-playable-pt (+ ecx (* 8.6 (/ vdx vdn)))
                                   (+ ecy (* 8.6 (/ vdy vdn)))))
              (define-values (drop-x drop-y)
                (for/fold ([dx0 : Float (point2d-x base-drop)]
                           [dy0 : Float (point2d-y base-drop)])
                          ([g (in-list ghost-enemies)])
                  (define gx (u-x g))
                  (define gy (u-y g))
                  (define dg (dist-2d dx0 dy0 gx gy))
                  (if (<= dg 11.6)
                      (let* ([avx (- dx0 gx)]
                             [avy (- dy0 gy)]
                             [avn (max 0.01 (dist-2d 0.0 0.0 avx avy))]
                             [cand (clamp-playable-pt (+ gx (* 11.8 (/ avx avn)))
                                                      (+ gy (* 11.8 (/ avy avn))))])
                        (if (<= (dist-2d (point2d-x cand) (point2d-y cand) ecx ecy) 9.0)
                            (values (point2d-x cand) (point2d-y cand))
                            (values dx0 dy0)))
                      (values dx0 dy0))))
              (cond
                [(and tr (transport-unload-channel-locked? prism tr ptag current-frame)) #f]
                [(and (<= (dist-2d px py drop-x drop-y) 2.6)
                      (not (point-in-danger-zones? drop-x drop-y zones 0.5)))
                 (when tr
                   (hash-remove! (get-storm-bus-prism-ht tr) ptag)
                   (when drop-ht
                     (for ([ht-id (in-list ptags)])
                       (hash-set! drop-ht ht-id current-frame))))
                 (transport-directive ptag 'warp-prism 'transport-drop-point 'warp-prism-unload-all-at
                                      WARP-PRISM-UNLOAD-ALL-AT-ABILITY-ID 0 ptags drop-x drop-y
                                      'storm-bus-drop-for-psi-storm)]
                [else
                 (when tr (hash-set! (get-storm-bus-prism-ht tr) ptag current-frame))
                 (transport-directive ptag 'warp-prism 'move-to-drop 'move
                                      16 ptag ptags drop-x drop-y
                                      'storm-bus-approach-drop-point)])]
             [preload-ht-cand
              (define htag (u-tag preload-ht-cand))
              (define hx0 (u-x preload-ht-cand))
              (define hy0 (u-y preload-ht-cand))
              (when tr (hash-set! (get-storm-bus-prism-ht tr) ptag current-frame))
              (if (<= (dist-2d px py hx0 hy0) WARP-PRISM-PICKUP-RANGE)
                  (begin
                    (when tr
                      (transport-tracker-record-pickup! tr ptag htag current-frame)
                      (transport-tracker-record-load! tr ptag current-frame))
                    (transport-directive ptag 'warp-prism 'load-unit 'load-transport
                                         LOAD-TRANSPORT-ABILITY-ID htag (list htag) hx0 hy0
                                         'storm-bus-preload-ht))
                  (transport-directive ptag 'warp-prism 'approach-save-pickup 'move
                                       16 htag (list htag) hx0 hy0
                                       'storm-bus-approach-ht))]
             [carrying-ht?
              (when tr (hash-set! (get-storm-bus-prism-ht tr) ptag current-frame))
              (transport-directive ptag 'warp-prism 'hold-and-reposition 'move
                                   16 ptag ptags stage-x stage-y
                                   'storm-bus-stage-behind-concave)]
             [else
              (when tr (hash-remove! (get-storm-bus-prism-ht tr) ptag))
              #f])])])]))

;; =============================================================================
;; 6. Unified Single-Transport, Fleet & S-Expression Orchestrator
;; =============================================================================

;; Evaluates one transport unit's highest-priority tactical action this frame:
;;   1) Carried cargo drop/hold (`<25%` dump, `672f` ceiling, `>=18f` drop vs hold),
;;   2) Combat save-pickup (`9.0`-tile scan, `5.0`/`1.5` pickup range, emergency unphase),
;;   3) WarpPrism phasing cycle (`140f`/`208f`/`160f`).
(: evaluate-transport-micro/zones
   (-> Any (Listof Any) (Listof Any) (Option transport-tracker) Integer Real Real
       (Listof danger-zone) Boolean Boolean Boolean
       (Option transport-directive)))
(define (evaluate-transport-micro/zones tr-u ally-units enemy-units
                                        tr current-frame home-x home-y
                                        zones prefer-moving-drop?
                                        warp-in-complete? warp-in-requested?)
  ;; Loop 89: Never fall through to save-pickup or WarpPrism phasing while actively unloading!
  (if (and (or (pair? (extract-passenger-tags tr-u)) (> (u-cargo-space-taken tr-u) 0))
           (transport-unload-channel-locked? tr-u tr (u-tag tr-u) current-frame))
      #f
      (or (evaluate-transport-drop/zones tr-u ally-units enemy-units
                                          tr current-frame home-x home-y
                                          #f #f zones prefer-moving-drop?)
          (evaluate-save-pickup/zones tr-u ally-units enemy-units
                                      tr current-frame zones)
          (and (memq (exact-unit-type tr-u) '(warp-prism warp-prism-phasing))
               ;; `evaluate-save-pickup/zones` just checked save targets; skip re-scanning on `#f`
               (evaluate-warp-prism-phasing/zones tr-u ally-units enemy-units
                                                  tr current-frame zones
                                                  warp-in-complete? warp-in-requested? #f)))))

(: evaluate-transport-micro
   (->* (Any (Listof Any) (Listof Any))
        (#:tracker (Option transport-tracker)
         #:current-frame Integer
         #:home-x Real
         #:home-y Real
         #:danger-zones (Listof danger-zone)
         #:effects (Listof Any)
         #:prefer-moving-drop? Boolean
         #:warp-in-complete? Boolean
         #:warp-in-requested? Boolean)
        (Option transport-directive)))
(define (evaluate-transport-micro tr-u ally-units enemy-units
                                  #:tracker [tr #f]
                                  #:current-frame [current-frame 0]
                                  #:home-x [home-x SC2-DEFAULT-HOME-BASE-X]
                                  #:home-y [home-y SC2-DEFAULT-HOME-BASE-Y]
                                  #:danger-zones [explicit-zones '()]
                                  #:effects [effects '()]
                                  #:prefer-moving-drop? [prefer-moving-drop? #f]
                                  #:warp-in-complete? [warp-in-complete? #f]
                                  #:warp-in-requested? [warp-in-requested? #t])
  (define tr-sym (exact-unit-type tr-u))
  (cond
    [(or (not (u-alive? tr-u)) (not (transport-unit-sym? tr-sym))) #f]
    [else
     (define zones (append explicit-zones (collect-active-danger-zones enemy-units effects current-frame)))
     (or (transport-emergency-order tr-u enemy-units tr current-frame zones)
         (evaluate-transport-micro/zones tr-u ally-units enemy-units tr current-frame
                                         home-x home-y zones prefer-moving-drop?
                                         warp-in-complete? warp-in-requested?))]))

(: plan-transport-fleet-micro/synced
   (-> (Listof Any) (Listof Any) transport-tracker Integer Real Real
       (Listof danger-zone) (Listof Any) Boolean Boolean Boolean
       (U Boolean 'auto) (Option Real) (Option Integer)
       (Listof transport-directive)))
(define (plan-transport-fleet-micro/synced ally-units enemy-units tr current-frame
                                           home-x home-y explicit-zones effects
                                           prefer-moving-drop? warp-in-complete? warp-in-requested?
                                           kw-lair kw-supply kw-active)
  (define-values (transports has-overlord?)
    (for/fold ([trs : (Listof Any) '()]
               [has-ovi? : Boolean #f]
               #:result (values (reverse trs) has-ovi?))
              ([a (in-list ally-units)])
      (define ut (exact-unit-type a))
      (cond
        [(and (transport-unit-sym? ut) (u-alive? a))
         (values (cons a trs) has-ovi?)]
        [(and (eq? ut 'overlord) (not has-ovi?) (u-alive? a) (> (u-tag a) 0))
         (values trs #t)]
        [else (values trs has-ovi?)])))
  (define tr-dirs
    (if (null? transports)
        '()
        (let* ([zones (append explicit-zones (collect-active-danger-zones enemy-units effects current-frame))]
               [e-recs (build-fleet-enemy-recs enemy-units)]
               [s-cands (parameterize ([current-fleet-enemy-recs e-recs])
                          (build-fleet-save-cands ally-units enemy-units zones))]
               [any-loaded?
                (for/or : Boolean ([t (in-list transports)])
                  (or (pair? (extract-passenger-tags t))
                      (> (u-cargo-space-taken t) 0)))]
               [shared-front (if any-loaded? (compute-ally-ground-anchor ally-units) #f)]
               [shared-safe
                (if shared-front
                    (parameterize ([current-fleet-enemy-recs e-recs])
                      (compute-safe-rear-drop-point
                       (car shared-front) (cdr shared-front)
                       home-x home-y zones enemy-units))
                    #f)])
          (parameterize ([current-fleet-enemy-recs e-recs]
                         [current-fleet-front-xy shared-front]
                         [current-fleet-safe-drop shared-safe])
            (define emergencies
              (for/list : (Listof (Option transport-directive)) ([a (in-list transports)])
                (transport-emergency-order a enemy-units tr current-frame zones)))
            (for/fold ([acc : (Listof transport-directive) '()]
                       [available : (Listof Any) ally-units]
                       [saves : (Listof tr-save-cand) s-cands]
                       [tr-idx : Integer 0]
                       #:result (reverse acc))
                      ([a (in-list transports)]
                       [emergency (in-list emergencies)]
                       #:unless (and (not emergency) (transport-loaded? a)
                                     (transport-unload-channel-locked? a tr (u-tag a) current-frame)))
              (define ax (u-x a))
              (define ay (u-y a))
              (define at-sym (exact-unit-type a))
              (define at-tag (u-tag a))
              (define a-cargo (u-cargo-space-taken a))
              ;; W73-L1: Proactive 3-race spotter-guided & uphill-rim cliff elevatoring (`z_upper - z_lower >= 1.5`,
              ;; `3.0..10.5t` horizontal to undefended/spotter-revealed upper cliff lip or uphill enemy cluster
              ;; where ground pathing detour is blocked or `>= 1.75x` Euclidean distance), plus mid-ferry latch!
              (define priority-dir : (Option transport-directive)
                (or emergency
                    (let* ([unclaimed-pool
                            (for/list : (Listof Any)
                                      ([u (in-list available)]
                                       #:when (and (u-alive? u)
                                                   (or (= (u-tag u) at-tag)
                                                       (not (transport-unit-sym? (exact-unit-type u))))))
                              u)]
                           [ldirs (plan-cliff-ladder-shuttle
                                   unclaimed-pool enemy-units
                                   #:home-x home-x #:home-y home-y
                                   #:danger-zones zones
                                   #:tracker tr #:current-frame current-frame)])
                      (for/or : (Option transport-directive) ([ld (in-list ldirs)])
                        (and (= (transport-directive-transport-tag ld) at-tag) ld)))))
              ;; Only a Prism can need nearby Archons outside a worker raid.
              ;; A cliff shuttle already has priority over both missions.
              (define worker-raid? : Boolean
                (and (not priority-dir)
                     (>= (for/sum : Integer ([e (in-list enemy-units)]
                                             #:when (and (u-alive? e)
                                                         (memq (exact-unit-type e) '(scv probe drone))
                                                         (<= (dist-2d ax ay (u-x e) (u-y e)) 22.0))) ; physics: raid perimeter
                           1)
                         3))) ; governor-param: minimum workers for a raid
              (define near-raiders : (Listof Any)
                (if (and (not priority-dir)
                         (or worker-raid? (memq at-sym '(warp-prism warp-prism-phasing))))
                    (for/list : (Listof Any)
                              ([u (in-list available)]
                               #:when (and (u-alive? u) (not (u-flying? u)) (not (u-structure? u))
                                           (transport-race-accepts-unit? at-sym (exact-unit-type u))
                                           (<= (dist-2d ax ay (u-x u) (u-y u)) 10.5))) ; physics: pickup approach radius
                      u)
                    '()))
              (define raid-context? : Boolean
                (or worker-raid?
                    (for/or : Boolean ([u (in-list near-raiders)])
                      (eq? (exact-unit-type u) 'archon))))
              (define emergency-dump-needed? : Boolean
                (and (> a-cargo 0) (not (transport-fit-for-pickup? a))))
              (define recent-load? : Boolean
                (let ([last-l (hash-ref (transport-tracker-transport-last-load tr) at-tag (lambda () #f))])
                  (and last-l (<= (- current-frame last-l) 240))))
              (define storm-bus-dir : (Option transport-directive)
                (if (and (not priority-dir)
                         (not emergency-dump-needed?)
                         (eq? at-sym 'warp-prism))
                    (let ([sb (plan-warp-prism-ht-storm-bus
                               available enemy-units
                               #:tracker tr #:current-frame current-frame
                               #:home-x home-x #:home-y home-y
                               #:danger-zones zones)])
                      (and sb (= (transport-directive-transport-tag sb) at-tag) sb))
                    #f))
              (define active-evac-dir : (Option transport-directive)
                (if (and (not priority-dir)
                         (not storm-bus-dir)
                         (not emergency-dump-needed?)
                         (not (hash-has-key? (get-backswing-redrop-ht tr) at-tag))
                         (not (and (> a-cargo 0)
                                   (transport-unload-channel-locked? a tr at-tag current-frame)))
                         raid-context?
                         (or (pair? near-raiders)
                             (and (> a-cargo 0) recent-load?)))
                    (let ([edirs (plan-raid-evac-and-rotate
                                  (cons a near-raiders)
                                  enemy-units
                                  #:home-x home-x #:home-y home-y
                                  #:tracker tr #:current-frame current-frame)])
                      (and (pair? edirs) (car edirs)))
                    #f))
              (define d
                (or priority-dir
                    storm-bus-dir
                    active-evac-dir
                    (parameterize ([current-fleet-save-cands saves])
                      (evaluate-transport-micro/zones a available enemy-units
                                                      tr current-frame home-x home-y
                                                      zones prefer-moving-drop?
                                                      warp-in-complete? warp-in-requested?))))
              ;; A ship approaching a passenger has the same claim as one
              ;; loading it. Remove that tag from both views for this step.
              (define claim
                (and d (memq (transport-directive-action d) '(load-unit approach-save-pickup))
                     (positive? (transport-directive-target-tag d))
                     (transport-directive-target-tag d)))
              (values (if d (cons d acc) acc)
                      (if claim (filter (lambda ([u : Any]) (not (= claim (u-tag u)))) available) available)
                      (if claim (filter (lambda ([c : tr-save-cand]) (not (= claim (tr-save-cand-tag c)))) saves) saves)
                      (+ tr-idx 1)))))))
  (define ovi-dirs
    (if has-overlord?
        (plan-overlord-transport-morphs ally-units enemy-units
                                        #:lair-or-hive-ready? kw-lair
                                        #:combat-supply kw-supply
                                        #:active-dropperlords kw-active)
        '()))
  (if (null? ovi-dirs) tr-dirs (append tr-dirs ovi-dirs)))

;; Plans tactical micro directives across all friendly transports (plus eligible Overlord morph).
(: plan-transport-fleet-micro
   (->* ((Listof Any) (Listof Any))
        (#:tracker (Option transport-tracker)
         #:current-frame Integer
         #:home-x Real
         #:home-y Real
         #:danger-zones (Listof danger-zone)
         #:effects (Listof Any)
         #:prefer-moving-drop? Boolean
         #:warp-in-complete? Boolean
         #:warp-in-requested? Boolean
         #:lair-or-hive-ready? (U Boolean 'auto)
         #:combat-supply (Option Real)
         #:active-dropperlords (Option Integer)
         #:raid-goals (Immutable-HashTable Integer (Pairof Float Float))
         #:enemy-buildings (Listof Any))
        (Listof transport-directive)))
(define (plan-transport-fleet-micro ally-units enemy-units
                                    #:tracker [tr-arg #f]
                                    #:current-frame [current-frame 0]
                                    #:home-x [home-x SC2-DEFAULT-HOME-BASE-X]
                                    #:home-y [home-y SC2-DEFAULT-HOME-BASE-Y]
                                    #:danger-zones [explicit-zones '()]
                                    #:effects [effects '()]
                                    #:prefer-moving-drop? [prefer-moving-drop? #f]
                                    #:warp-in-complete? [warp-in-complete? #f]
                                    #:warp-in-requested? [warp-in-requested? #t]
                                    #:lair-or-hive-ready? [kw-lair 'auto]
                                    #:combat-supply [kw-supply #f]
                                    #:active-dropperlords [kw-active #f]
                                    #:raid-goals [raid-goals (ann (hasheqv) (Immutable-HashTable Integer (Pairof Float Float)))]
                                    #:enemy-buildings [enemy-buildings '()])
  (define tr (or tr-arg (make-transport-tracker)))
  (sync-transport-tracker! tr ally-units current-frame)
  (define merged-enemies
    (if (null? enemy-buildings)
        enemy-units
        (append enemy-units
                (for/list : (Listof Any)
                          ([eb (in-list enemy-buildings)]
                           #:when (and (u-alive? eb)
                                       (or (static-aa-structure-sym? (exact-unit-type eb))
                                           (enemy-townhall-sym? (exact-unit-type eb)))))
                  eb))))
  (parameterize ([current-raid-goals raid-goals])
    (plan-transport-fleet-micro/synced ally-units merged-enemies tr current-frame
                                     home-x home-y explicit-zones effects
                                     prefer-moving-drop? warp-in-complete? warp-in-requested?
                                     kw-lair kw-supply kw-active)))

;; Converts a `transport-directive` into a runtime-compatible S-expression command.
(: transport-directive->sexp (-> transport-directive (Listof Any)))
(define (transport-directive->sexp d)
  (define tr-tag (transport-directive-transport-tag d))
  (case (transport-directive-action d)
    [(transport-drop-moving)
     (list 'transport-drop-moving tr-tag tr-tag)]
    [(transport-drop-point)
     (list 'transport-juggle tr-tag (transport-directive-tx d) (transport-directive-ty d))]
    [(load-unit)
     (list 'transport-juggle
           tr-tag
           (transport-directive-passenger-tags d)
           (transport-directive-tx d)
           (transport-directive-ty d))]
    [(approach-save-pickup hold-and-reposition move-to-drop)
     (list 'move tr-tag (transport-directive-tx d) (transport-directive-ty d))]
    [(medivac-boost morph-warp-prism-phasing morph-warp-prism-transport cast-spell)
     (list 'cast-spell
           tr-tag
           (or (transport-directive-ability d) 'unknown)
           tr-tag)]
    [else
     (list 'move tr-tag (transport-directive-tx d) (transport-directive-ty d))]))

;; Executes one transport micro frame across fleet + Dropperlord eligibility and emits S-exps.
(: step-transport-drop-micro!
   (->* ((Listof Any) (Listof Any))
        (#:tracker (Option transport-tracker)
         #:current-frame Integer
         #:home-x Real
         #:home-y Real
         #:danger-zones (Listof danger-zone)
         #:effects (Listof Any)
         #:prefer-moving-drop? Boolean
         #:warp-in-complete? Boolean
         #:warp-in-requested? Boolean
         #:dead-tags (Listof Integer)
         #:lair-or-hive-ready? (U Boolean 'auto)
         #:combat-supply (Option Real)
         #:active-dropperlords (Option Integer))
        (Listof (Listof Any))))
(define (step-transport-drop-micro! ally-units enemy-units
                                    #:tracker [tr-arg #f]
                                    #:current-frame [current-frame 0]
                                    #:home-x [home-x SC2-DEFAULT-HOME-BASE-X]
                                    #:home-y [home-y SC2-DEFAULT-HOME-BASE-Y]
                                    #:danger-zones [explicit-zones '()]
                                    #:effects [effects '()]
                                    #:prefer-moving-drop? [prefer-moving-drop? #f]
                                    #:warp-in-complete? [warp-in-complete? #f]
                                    #:warp-in-requested? [warp-in-requested? #t]
                                    #:dead-tags [dead-tags '()]
                                    #:lair-or-hive-ready? [kw-lair 'auto]
                                    #:combat-supply [kw-supply #f]
                                    #:active-dropperlords [kw-active #f])
  (define tr (or tr-arg (make-transport-tracker)))
  (sync-transport-tracker! tr ally-units current-frame #:dead-tags dead-tags)
  (map transport-directive->sexp
       (plan-transport-fleet-micro/synced ally-units enemy-units tr current-frame
                                          home-x home-y explicit-zones effects
                                          prefer-moving-drop? warp-in-complete? warp-in-requested?
                                          kw-lair kw-supply kw-active)))
