#lang typed/racket/base

;; =============================================================================
;; `lib/plan/wall-and-block.rkt`
;; Wall Integrity, Unwalled Opponent Punish, Expansion/Gas Blocks & Smart Unblock:
;;   - Bayesian unwalled/gapped-wall/open-depot-door classification & flood plan
;;   - Own wall integrity defense (Supply Depot raise `558` + door `hold-position`)
;;   - Offensive natural expansion block + main gas-steal + `cancel-building` (`314`)
;;   - Counter expansion/gas block (1 patrol pre-stage at >= 180M + 3-4 combat /
;;     max 3 worker targeted clear)
;;   - Pure L2a plan module (zero upward imports from `lib/tactics/*`)
;; =============================================================================

(require "depot-clearance.rkt"
         racket/list
         racket/math
         typed/racket/unsafe
         "../sc2-types.rkt"
         "../sc2-geometry.rkt"
         (except-in "../sc2-game-constants.rkt" aabb-overlaps?)
         "../sc2-bayesian.rkt")

(module dyn-hash-ops racket/base
  (provide fast-runby-within-15?)
  (define (fast-runby-within-15? enemy-units door-x door-y wall-slots)
    (define has-ws? (pair? wall-slots))
    (for/or ([e (in-list enemy-units)])
      (and (hash? e)
           (not (hash-ref e 'flying #f))
           (let* ([rx (hash-ref e 'x 9999.0)]
                  [ry (hash-ref e 'y 9999.0)]
                  [ex (if (real? rx) (exact->inexact rx) 9999.0)]
                  [ey (if (real? ry) (exact->inexact ry) 9999.0)]
                  [dx (- door-x ex)]
                  [dy (- door-y ey)])
             (or (and (<= (abs dx) 15.0)
                      (<= (abs dy) 15.0)
                      (<= (+ (* dx dx) (* dy dy)) 225.0))
                 (and has-ws?
                      (for/or ([sp (in-list wall-slots)])
                        (define sdx (- (car sp) ex))
                        (define sdy (- (cdr sp) ey))
                        (and (<= (abs sdx) 15.0)
                             (<= (abs sdy) 15.0)
                             (<= (+ (* sdx sdx) (* sdy sdy)) 225.0))))))))))

(unsafe-require/typed "../sc2-common.rkt"
  [dyn-hash-ref (-> Any Any Any Any)]
  [dyn-hash-has-key? (-> Any Any Boolean)]
  [fast-units-have-any-type? (-> (Listof Any) (Listof Symbol) Boolean)])

(unsafe-require/typed (submod "." dyn-hash-ops)
  [fast-runby-within-15? (-> (Listof Any) Flonum Flonum (Listof (Pairof Flonum Flonum)) Boolean)])

(provide
 (struct-out EnemyWallAssessment)
 (struct-out UnwalledPunishPlan)
 (struct-out EmergencyWalloffAssessment)
 classify-enemy-wall-state
 plan-unwalled-opponent-punish
 plan-own-wall-integrity-defense
 reset-pvz-door-step-aside-state!
 plan-expansion-and-gas-blocks
 plan-counter-expansion-and-gas-blocks
 assess-protoss-emergency-walloff
 plan-protoss-emergency-walloff-and-cancel
 plan-pro-offensive-expansion-block)

;; =============================================================================
;; Shared Constants & Helpers
;; =============================================================================

(struct EnemyWallAssessment
  ([wall-state : Symbol]
   [unwalled-posterior : Flonum]
   [wall-structure-count : Integer]
   [lowered-depot-count : Integer]
   [door-gap-units : Integer]
   [static-defense-count : Integer]
   [entry-x : Flonum]
   [entry-y : Flonum])
  #:transparent)

(struct UnwalledPunishPlan
  ([plan-kind : Symbol]
   [posterior : Flonum]
   [wall-state : Symbol]
   [commands : (Listof (Listof Any))]
   [entry-point : (Pairof Flonum Flonum)]
   [mineral-target : (Pairof Flonum Flonum)])
  #:transparent)

(: WALL-NON-WALLING-BLDGS (Listof Symbol))
(define WALL-NON-WALLING-BLDGS
  '(command-center orbital-command planetary-fortress nexus hatchery lair hive
    refinery refinery-rich assimilator assimilator-rich extractor extractor-rich
    creep-tumor creep-tumor-burrowed creep-tumor-queen sensor-tower))

(: WALL-STATIC-DEFENSE-SYMS (Listof Symbol))
(define WALL-STATIC-DEFENSE-SYMS
  '(bunker photon-cannon shield-battery spine-crawler spore-crawler planetary-fortress
    missile-turret))

(: WALL-TOWNHALL-SYMS (Listof Symbol))
(define WALL-TOWNHALL-SYMS
  '(hatchery lair hive nexus command-center orbital-command planetary-fortress))

(: WALL-GAS-BUILDING-SYMS (Listof Symbol))
(define WALL-GAS-BUILDING-SYMS
  '(refinery refinery-rich assimilator assimilator-rich extractor extractor-rich))

(: WALL-DOOR-UNIT-ORDER (Listof Symbol))
(define WALL-DOOR-UNIT-ORDER
  '(zealot adept immortal queen roach stalker marine marauder))

(: WORKER-SYMS (Listof Symbol))
(define WORKER-SYMS '(scv probe drone))

(: OFFENSIVE-BLOCK-BLDGS (Listof Symbol))
(define OFFENSIVE-BLOCK-BLDGS
  '(engineering-bay pylon hatchery bunker barracks refinery assimilator extractor))

(: COUNTER-PATROL-UNIT-SYMS (Listof Symbol))
(define COUNTER-PATROL-UNIT-SYMS
  '(zergling zealot adept marine reaper hellion stalker roach))

(: dyn-symbol (-> Any Symbol Symbol))
(define (dyn-symbol v fallback)
  (if (symbol? v) v fallback))

(: dyn-list (-> Any (Listof Any)))
(define (dyn-list v)
  (if (list? v) v '()))

(: parse-pt-pair (-> Any Flonum Flonum (Option (Pairof Flonum Flonum))))
(define (parse-pt-pair v fx fy)
  (cond
    [(hash? v)
     (define vx (dyn-hash-ref v 'x #f))
     (define vy (dyn-hash-ref v 'y #f))
     (and (real? vx) (real? vy)
          (cons (safe-real vx fx) (safe-real vy fy)))]
    [(and (list? v) (>= (length v) 2))
     (define a (car v))
     (define b (cadr v))
     (and (real? a) (real? b)
          (cons (safe-real a fx) (safe-real b fy)))]
    [(pair? v)
     (define a (car v))
     (define b (cdr v))
     (and (real? a) (real? b)
          (cons (safe-real a fx) (safe-real b fy)))]
    [else #f]))

(: clamp-playable (-> Flonum Flonum))
(define (clamp-playable v)
  (max SC2-MAP-PLAYABLE-MIN-COORD (min SC2-MAP-PLAYABLE-MAX-COORD v)))

(: unit-hp-pct (-> Any Flonum))
(define (unit-hp-pct u)
  (define expl (dyn-hash-ref u 'hp-pct #f))
  (cond
    [(real? expl) (safe-real expl 1.0)]
    [else
     (define raw-hp (or (dyn-hash-ref u 'hp #f) (dyn-hash-ref u 'health #f) 1.0))
     (define hp (+ (safe-real raw-hp 1.0)
                   (safe-real (dyn-hash-ref u 'shield 0.0) 0.0)))
     (define raw-mhp (or (dyn-hash-ref u 'max-hp #f) (dyn-hash-ref u 'health-max #f) (max 1.0 hp)))
     (define mhp (+ (safe-real raw-mhp 1.0)
                    (safe-real (dyn-hash-ref u 'shield-max 0.0) 0.0)))
     (if (> mhp 0.0) (/ hp mhp) 1.0)]))

(: default-reflected-enemy-xy (-> Any Flonum Flonum (Pairof Flonum Flonum)))
(define (default-reflected-enemy-xy obs base-x base-y)
  (define mw (dyn-hash-ref obs 'map-width #f))
  (define mh (dyn-hash-ref obs 'map-height #f))
  (define sum-x (if (and (real? mw) (> (safe-real mw 0.0) 16.0))
                    (safe-real mw 193.0)
                    (+ SC2-DEFAULT-HOME-BASE-X SC2-DEFAULT-ENEMY-BASE-X)))
  (define sum-y (if (and (real? mh) (> (safe-real mh 0.0) 16.0))
                    (safe-real mh 193.0)
                    (+ SC2-DEFAULT-HOME-BASE-Y SC2-DEFAULT-ENEMY-BASE-Y)))
  (cons (clamp-playable (- sum-x base-x))
        (clamp-playable (- sum-y base-y))))

(: symmetric-directed-offset (-> Flonum Flonum Flonum Flonum Flonum Flonum (Pairof Flonum Flonum)))
(define (symmetric-directed-offset ox oy toward-x toward-y fwd-tiles perp-tiles)
  (define vx (- toward-x ox))
  (define vy (- toward-y oy))
  (define len (dist2d 0.0 0.0 vx vy))
  (define-values (ux uy)
    (if (> len 1.0)
        (values (/ vx len) (/ vy len))
        (let* ([mx (- SC2-DEFAULT-MAP-CENTER-X ox)]
               [my (- SC2-DEFAULT-MAP-CENTER-Y oy)]
               [mlen (dist2d 0.0 0.0 mx my)])
          (if (> mlen 1.0)
              (values (/ mx mlen) (/ my mlen))
              (values 0.7071067811865475 0.7071067811865475)))))
  (define px (- uy))
  (define py ux)
  (cons (clamp-playable (+ ox (* fwd-tiles ux) (* perp-tiles px)))
        (clamp-playable (+ oy (* fwd-tiles uy) (* perp-tiles py)))))

(: compute-default-ramp-xy (-> Flonum Flonum Flonum Flonum Flonum (Pairof Flonum Flonum)))
(define (compute-default-ramp-xy ox oy toward-x toward-y step-tiles)
  (define vx (- toward-x ox))
  (define vy (- toward-y oy))
  (define d (max 1.0 (dist2d 0.0 0.0 vx vy)))
  (cons (clamp-playable (+ ox (* step-tiles (/ vx d))))
        (clamp-playable (+ oy (* step-tiles (/ vy d))))))

(: units-have-any-type? (-> (Listof Any) (Listof Symbol) Boolean))
(define (units-have-any-type? units syms)
  (fast-units-have-any-type? units syms))

(: obs-has-unit-type? (-> Any Symbol (Listof Any) (Listof Symbol) Boolean))
(define (obs-has-unit-type? obs by-type-key units syms)
  (define by-type (dyn-hash-ref obs by-type-key #f))
  (if (and (hash? by-type) (> (hash-count by-type) 0))
      (for/or : Boolean ([s (in-list syms)])
        (define v (dyn-hash-ref by-type s #f))
        (or (pair? v) (and (real? v) (> v 0))))
      (units-have-any-type? units syms)))

;; =============================================================================
;; 1. Enemy Wall Assessment & Unwalled Opponent Punish (Bayesian-Driven)
;; =============================================================================

;; Evaluates enemy front ramp & natural choke structure density using
;; `compute-bayesian-unwalled-opponent-posterior`.
(: classify-enemy-wall-state (-> Any EnemyWallAssessment))
(define (classify-enemy-wall-state obs)
  (define sanitized-obs : Any (if (hash? obs) obs (hash)))
  (define frame (safe-exact-int (dyn-hash-ref sanitized-obs 'frame 0) 0))
  (define base-x (safe-real (dyn-hash-ref sanitized-obs 'base-x SC2-DEFAULT-HOME-BASE-X) 32.0))
  (define base-y (safe-real (dyn-hash-ref sanitized-obs 'base-y SC2-DEFAULT-HOME-BASE-Y) 32.0))
  (define default-eb (default-reflected-enemy-xy sanitized-obs base-x base-y))
  (define enemy-x (safe-real (dyn-hash-ref sanitized-obs 'enemy-x (car default-eb)) (car default-eb)))
  (define enemy-y (safe-real (dyn-hash-ref sanitized-obs 'enemy-y (cdr default-eb)) (cdr default-eb)))
  (define default-enemy-nat (symmetric-directed-offset enemy-x enemy-y base-x base-y 22.627416997969522 0.0))
  (define enemy-nat-x
    (safe-real (dyn-hash-ref sanitized-obs 'enemy-natural-x (car default-enemy-nat)) (car default-enemy-nat)))
  (define enemy-nat-y
    (safe-real (dyn-hash-ref sanitized-obs 'enemy-natural-y (cdr default-enemy-nat)) (cdr default-enemy-nat)))
  (define default-ramp (compute-default-ramp-xy enemy-x enemy-y base-x base-y 8.0))
  (define ramp-x (safe-real (dyn-hash-ref sanitized-obs 'enemy-ramp-x (car default-ramp)) (car default-ramp)))
  (define ramp-y (safe-real (dyn-hash-ref sanitized-obs 'enemy-ramp-y (cdr default-ramp)) (cdr default-ramp)))
  (define default-choke (compute-default-ramp-xy enemy-nat-x enemy-nat-y base-x base-y 9.0))
  (define choke-x
    (safe-real (dyn-hash-ref sanitized-obs 'enemy-natural-choke-x (car default-choke)) (car default-choke)))
  (define choke-y
    (safe-real (dyn-hash-ref sanitized-obs 'enemy-natural-choke-y (cdr default-choke)) (cdr default-choke)))
  (define enemy-race (dyn-symbol (dyn-hash-ref sanitized-obs 'enemy-race 'Unknown) 'Unknown))
  (define ally-units (dyn-list (dyn-hash-ref sanitized-obs 'ally-units '())))
  (define enemy-bldgs (dyn-list (dyn-hash-ref sanitized-obs 'enemy-buildings '())))
  (define enemy-units (dyn-list (dyn-hash-ref sanitized-obs 'enemy-units '())))

  ;; Filter structures guarding either enemy main ramp or enemy natural choke
  (define ramp-bldgs : (Listof Any)
    (if (null? enemy-bldgs)
        '()
        (filter (lambda ([b : Any])
                  (and (hash? b)
                       (not (dyn-hash-ref b 'flying #f))
                       (let ([bt (dyn-symbol (dyn-hash-ref b 'type 'unknown) 'unknown)]
                             [bx (safe-real (dyn-hash-ref b 'x 9999.0) 9999.0)]
                             [by (safe-real (dyn-hash-ref b 'y 9999.0) 9999.0)])
                         (and (not (memq bt WALL-NON-WALLING-BLDGS))
                              (<= (dist2d ramp-x ramp-y bx by) 7.5)))))
                enemy-bldgs)))
  (define choke-bldgs : (Listof Any)
    (if (null? enemy-bldgs)
        '()
        (filter (lambda ([b : Any])
                  (and (hash? b)
                       (not (dyn-hash-ref b 'flying #f))
                       (let ([bt (dyn-symbol (dyn-hash-ref b 'type 'unknown) 'unknown)]
                             [bx (safe-real (dyn-hash-ref b 'x 9999.0) 9999.0)]
                             [by (safe-real (dyn-hash-ref b 'y 9999.0) 9999.0)])
                         (and (not (memq bt WALL-NON-WALLING-BLDGS))
                              (<= (dist2d choke-x choke-y bx by) 8.0)))))
                enemy-bldgs)))
  (define enemy-has-nat?
    (for/or : Boolean ([b (in-list enemy-bldgs)])
      (and (hash? b)
           (not (not (memq (dyn-symbol (dyn-hash-ref b 'type 'unknown) 'unknown) WALL-TOWNHALL-SYMS)))
           (<= (dist2d enemy-nat-x enemy-nat-y
                       (safe-real (dyn-hash-ref b 'x 9999.0) 9999.0)
                       (safe-real (dyn-hash-ref b 'y 9999.0) 9999.0))
               6.0))))
  (define focus-bldgs : (Listof Any)
    (if (and enemy-has-nat? (null? ramp-bldgs)) choke-bldgs ramp-bldgs))
  (define-values (entry-x entry-y)
    (if (and enemy-has-nat? (null? ramp-bldgs))
        (values choke-x choke-y)
        (values ramp-x ramp-y)))

  (define wall-cnt (length focus-bldgs))
  (define lowered-cnt : Integer
    (for/fold ([cnt : Integer 0]) ([b (in-list enemy-bldgs)])
      (if (and (hash? b)
               (or (eq? (dyn-symbol (dyn-hash-ref b 'type 'unknown) 'unknown) 'supply-depot-lowered)
                   (= (safe-exact-int (dyn-hash-ref b 'unit-type 0) 0) 47))
               (<= (min (dist2d ramp-x ramp-y
                                (safe-real (dyn-hash-ref b 'x 9999.0) 9999.0)
                                (safe-real (dyn-hash-ref b 'y 9999.0) 9999.0))
                        (dist2d choke-x choke-y
                                (safe-real (dyn-hash-ref b 'x 9999.0) 9999.0)
                                (safe-real (dyn-hash-ref b 'y 9999.0) 9999.0)))
                   10.0))
          (add1 cnt)
          cnt)))
  (define static-cnt : Integer
    (for/fold ([cnt : Integer 0]) ([b (in-list enemy-bldgs)])
      (if (and (hash? b)
               (memq (dyn-symbol (dyn-hash-ref b 'type 'unknown) 'unknown) WALL-STATIC-DEFENSE-SYMS)
               (>= (safe-real (dyn-hash-ref b 'build-progress 1.0) 1.0) 0.5)
               (<= (dist2d entry-x entry-y
                           (safe-real (dyn-hash-ref b 'x 9999.0) 9999.0)
                           (safe-real (dyn-hash-ref b 'y 9999.0) 9999.0))
                   11.5))
          (add1 cnt)
          cnt)))
  (define explicit-gap (dyn-hash-ref sanitized-obs 'enemy-door-gap-units #f))
  (define enemy-door-plugged?
    (and (>= wall-cnt 2)
         (= lowered-cnt 0)
         (not (exact-integer? explicit-gap))
         (for/or : Boolean ([e (in-list enemy-units)])
           (and (hash? e)
                (not (dyn-hash-ref e 'flying #f))
                (memq (dyn-symbol (dyn-hash-ref e 'type 'unknown) 'unknown) WALL-DOOR-UNIT-ORDER)
                (let ([dx (- (safe-real (dyn-hash-ref e 'x 9999.0) 9999.0) entry-x)]
                      [dy (- (safe-real (dyn-hash-ref e 'y 9999.0) 9999.0) entry-y)])
                  (and (<= (abs dx) 3.5)
                       (<= (abs dy) 3.5)
                       (<= (+ (* dx dx) (* dy dy)) 12.25)))))))
  (define gap-cnt : Integer
    (cond
      [(exact-integer? explicit-gap) (max 0 explicit-gap)]
      [(> lowered-cnt 0) 1]
      [(= wall-cnt 1) 1]
      [(and (>= wall-cnt 2) (not enemy-door-plugged?))
       ;; Check if any pair of ramp structures leaves an open gap > 4.6 tiles
       (define max-pair-dist : Flonum
         (for/fold ([md : Flonum 0.0]) ([a (in-list focus-bldgs)])
           (for/fold ([md2 : Flonum md]) ([b (in-list focus-bldgs)])
             (max md2
                  (dist2d (safe-real (dyn-hash-ref a 'x entry-x) entry-x)
                          (safe-real (dyn-hash-ref a 'y entry-y) entry-y)
                          (safe-real (dyn-hash-ref b 'x entry-x) entry-x)
                          (safe-real (dyn-hash-ref b 'y entry-y) entry-y))))))
       (if (> max-pair-dist 4.8) 1 0)]
      [else 0]))
  (define enemy-is-terran? : Boolean
    (not (not (memq enemy-race '(Terran terran TERRAN)))))
  (define explicit-main-scouted-key? : Boolean
    (dyn-hash-has-key? sanitized-obs 'scouted-enemy-main?))
  (define explicit-main-scouted? : Boolean
    (eq? (dyn-hash-ref sanitized-obs 'scouted-enemy-main? #f) #t))
  ;; Real high-ground / main-plateau vision check for Terran main ramp:
  ;; A low-ground natural scout (`~22.6t` from `enemy-x`, `~14.6t` from `ramp-x`)
  ;; MUST NOT count as scouting a fogged Terran high-ground main ramp!
  (define inferred-main-plateau-scouted? : Boolean
    (or (for/or : Boolean ([u (in-list ally-units)])
          (and (hash? u)
               (let ([ux (safe-real (dyn-hash-ref u 'x -999.0) -999.0)]
                     [uy (safe-real (dyn-hash-ref u 'y -999.0) -999.0)])
                 (or (<= (dist2d ux uy enemy-x enemy-y) 12.0)
                     (<= (dist2d ux uy ramp-x ramp-y) 6.5)))))
        (for/or : Boolean ([b (in-list enemy-bldgs)])
          (and (hash? b)
               (let ([bt (dyn-symbol (dyn-hash-ref b 'type 'unknown) 'unknown)]
                     [bx (safe-real (dyn-hash-ref b 'x 9999.0) 9999.0)]
                     [by (safe-real (dyn-hash-ref b 'y 9999.0) 9999.0)])
                 (and (not (memq bt WALL-TOWNHALL-SYMS))
                      (<= (dist2d bx by enemy-x enemy-y) 14.0)
                      (> (dist2d bx by enemy-nat-x enemy-nat-y) 10.0)))))))
  (define terran-main-scouted? : Boolean
    (if explicit-main-scouted-key?
        explicit-main-scouted?
        inferred-main-plateau-scouted?))
  (define raw-scouted? : Boolean
    (or (not (not (dyn-hash-ref sanitized-obs 'scouted-enemy-choke? #f)))
        explicit-main-scouted?
        (not (null? enemy-bldgs))
        (for/or : Boolean ([u (in-list ally-units)])
          (and (hash? u)
               (let* ([ux (safe-real (dyn-hash-ref u 'x -999.0) -999.0)]
                      [uy (safe-real (dyn-hash-ref u 'y -999.0) -999.0)]
                      [drx (- ux ramp-x)]
                      [dry (- uy ramp-y)]
                      [dcx (- ux choke-x)]
                      [dcy (- uy choke-y)])
                 (or (and (<= (abs drx) 16.0)
                          (<= (abs dry) 16.0)
                          (<= (+ (* drx drx) (* dry dry)) 256.0))
                     (and (<= (abs dcx) 16.0)
                          (<= (abs dcy) 16.0)
                          (<= (+ (* dcx dcx) (* dcy dcy)) 256.0))))))))
  ;; L82B: Fogged Terran main ramp defaults to CLOSED / `'unknown-unscouted`
  ;; whenever we lack real high-ground main vision (unless a lowered depot is
  ;; directly observed). Natural-open detection for Protoss/Zerg remains intact.
  (define terran-main-fogged? : Boolean
    (and enemy-is-terran?
         (not terran-main-scouted?)
         (= lowered-cnt 0)))
  (define scouted? : Boolean
    (if terran-main-fogged? #f raw-scouted?))
  (define eff-gap-cnt : Integer
    (if terran-main-fogged? 0 gap-cnt))

  (define post : Flonum
    (compute-bayesian-unwalled-opponent-posterior
     #:prior (if (memq enemy-race '(Zerg zerg ZERG)) 0.45 0.28)
     #:wall-structure-count wall-cnt
     #:lowered-depot-count lowered-cnt
     #:door-gap-units eff-gap-cnt
     #:scouted-choke? scouted?
     #:enemy-race enemy-race
     #:frame frame
     #:static-defense-count static-cnt))

  (define wstate : Symbol
    (cond
      [(> lowered-cnt 0) 'open-depot-door]
      [terran-main-fogged?
       (if (>= wall-cnt 2) 'walled 'unknown-unscouted)]
      [(and scouted? (= wall-cnt 0) (>= frame 1568)) 'no-wall]
      [(and scouted? (or (= wall-cnt 1) (> eff-gap-cnt 0))) 'gapped-wall]
      [(>= wall-cnt 2) 'walled]
      [(not scouted?) 'unknown-unscouted]
      [else 'no-wall]))

  (EnemyWallAssessment wstate post wall-cnt lowered-cnt eff-gap-cnt static-cnt entry-x entry-y))

;; Inspects enemy ramp/choke structure density; when `'no-wall`, `'gapped-wall`,
;; or `'open-depot-door` (`frame >= 1568` or immediate depot opening) and Bayesian
;; posterior supports flood punishment, returns race-specific flood commands aimed
;; straight through the enemy ramp/choke into the enemy mineral line.
(: plan-unwalled-opponent-punish (-> Any UnwalledPunishPlan))
(define (plan-unwalled-opponent-punish obs)
  (define sanitized-obs : Any (if (hash? obs) obs (hash)))
  (define assess (classify-enemy-wall-state sanitized-obs))
  (define frame (safe-exact-int (dyn-hash-ref sanitized-obs 'frame 0) 0))
  (define wstate (EnemyWallAssessment-wall-state assess))
  (define post (EnemyWallAssessment-unwalled-posterior assess))
  (define entry-x (EnemyWallAssessment-entry-x assess))
  (define entry-y (EnemyWallAssessment-entry-y assess))
  (define base-x0 (safe-real (dyn-hash-ref sanitized-obs 'base-x SC2-DEFAULT-HOME-BASE-X) 32.0))
  (define base-y0 (safe-real (dyn-hash-ref sanitized-obs 'base-y SC2-DEFAULT-HOME-BASE-Y) 32.0))
  (define default-eb (default-reflected-enemy-xy sanitized-obs base-x0 base-y0))
  (define enemy-x (safe-real (dyn-hash-ref sanitized-obs 'enemy-x (car default-eb)) (car default-eb)))
  (define enemy-y (safe-real (dyn-hash-ref sanitized-obs 'enemy-y (cdr default-eb)) (cdr default-eb)))
  ;; Enemy mineral line defaults 4.5 tiles behind enemy main TH away from entry ramp
  (define default-ml
    (let* ([dx (- enemy-x entry-x)]
           [dy (- enemy-y entry-y)]
           [d (max 1.0 (dist2d 0.0 0.0 dx dy))])
      (cons (clamp-playable (+ enemy-x (* 4.5 (/ dx d))))
            (clamp-playable (+ enemy-y (* 4.5 (/ dy d)))))))
  (define ml-x (safe-real (dyn-hash-ref sanitized-obs 'enemy-mineral-x (car default-ml)) (car default-ml)))
  (define ml-y (safe-real (dyn-hash-ref sanitized-obs 'enemy-mineral-y (cdr default-ml)) (cdr default-ml)))
  (define open-window?
    (and (not (not (memq wstate '(no-wall gapped-wall open-depot-door))))
         (or (eq? wstate 'open-depot-door)
             (and (>= frame 1568) (>= post 0.50)))))
  (define ally-units
    (if open-window?
        (dyn-list (dyn-hash-ref sanitized-obs 'ally-units '()))
        '()))
  (define has-punish-units? : Boolean
    (and open-window?
         (obs-has-unit-type? sanitized-obs 'ally-by-type ally-units
                             '(zergling adept hellion hellion-tank reaper))))
  (cond
    [(not has-punish-units?)
     (UnwalledPunishPlan 'none post wstate '() (cons entry-x entry-y) (cons ml-x ml-y))]
    [else
     (define base-x (safe-real (dyn-hash-ref sanitized-obs 'base-x SC2-DEFAULT-HOME-BASE-X) 32.0))
     (define base-y (safe-real (dyn-hash-ref sanitized-obs 'base-y SC2-DEFAULT-HOME-BASE-Y) 32.0))
     (define race (dyn-symbol (dyn-hash-ref sanitized-obs 'our-race
                                            (dyn-hash-ref sanitized-obs 'race 'Zerg))
                              'Zerg))
     (define-values (rev-lings rev-adepts rev-hr)
       (for/fold ([ls : (Listof Any) '()]
                  [as : (Listof Any) '()]
                  [hs : (Listof Any) '()])
                 ([u (in-list ally-units)]
                  #:when (hash? u))
         (define ut (dyn-symbol (dyn-hash-ref u 'type 'unknown) 'unknown))
         (cond
           [(eq? ut 'zergling) (values (cons u ls) as hs)]
           [(eq? ut 'adept) (values ls (cons u as) hs)]
           [(memq ut '(hellion hellion-tank reaper)) (values ls as (cons u hs))]
           [else (values ls as hs)])))
     (define zerglings (reverse rev-lings))
     (define adepts (reverse rev-adepts))
     (define hellions-reapers (reverse rev-hr))

     (define-values (plan-kind pool)
       (cond
         [(or (>= (length zerglings) 4)
              (and (memq race '(Zerg zerg ZERG)) (not (null? zerglings))))
          (values 'zergling-flood-unwalled zerglings)]
         [(or (>= (length adepts) 2)
              (and (memq race '(Protoss protoss PROTOSS)) (not (null? adepts))))
          (values 'adept-shade-flood-unwalled adepts)]
         [(or (>= (length hellions-reapers) 2)
              (and (memq race '(Terran terran TERRAN)) (not (null? hellions-reapers))))
          (values 'hellion-reaper-runby-unwalled hellions-reapers)]
         [(>= (length adepts) 1) (values 'adept-shade-flood-unwalled adepts)]
         [(>= (length hellions-reapers) 1) (values 'hellion-reaper-runby-unwalled hellions-reapers)]
         [(>= (length zerglings) 2) (values 'zergling-flood-unwalled zerglings)]
         [else (values 'none '())]))

     (define commands : (Listof (Listof Any))
       (if (or (eq? plan-kind 'none) (null? pool))
           '()
           (reverse
            (for/fold ([acc : (Listof (Listof Any)) '()]) ([u (in-list pool)])
              (define uid (dyn-hash-ref u 'id 0))
              (define ut (dyn-symbol (dyn-hash-ref u 'type 'unknown) 'unknown))
              (define ux (safe-real (dyn-hash-ref u 'x base-x) base-x))
              (define uy (safe-real (dyn-hash-ref u 'y base-y) base-y))
              (define in-ml? (<= (dist2d ux uy ml-x ml-y) 8.5))
              (define cmd : (Listof Any)
                (cond
                  [(and (eq? ut 'adept) (not in-ml?)
                        (dyn-hash-ref u 'shade-ready? #t))
                   (list 'cast-spell uid 'adept-phase-shift ml-x ml-y)]
                  [in-ml? (list 'attack-pos uid ml-x ml-y)]
                  [else (list 'move uid ml-x ml-y)]))
              (cons cmd acc)))))

     (UnwalledPunishPlan
      (if (null? commands) 'none plan-kind)
      post
      wstate
      commands
      (cons entry-x entry-y)
      (cons ml-x ml-y))]))

;; =============================================================================
;; 2. Own Wall Integrity Defense (Depot Raise `558` + Door Hold-Position `18`)
;; =============================================================================

;; Monitors our own main/natural wall slots & door coordinate; when enemy
;; runby units approach within 15.0 tiles, emits `morph-supply-depot-raise` (`558`)
;; on lowered depots or parks 1 `zealot`/`adept`/`immortal`/`queen`/`roach` in the
;; door slot on `hold-position` (`18`).
;; Per-unit step-aside window `(cons issued-frame expires-frame)` for PvZ doorway transit.
(define *pvz-door-step-aside-until* : (HashTable Integer (Pairof Integer Integer))
  (make-hasheqv))

(: reset-pvz-door-step-aside-state! (-> Void))
(define (reset-pvz-door-step-aside-state!)
  (hash-clear! *pvz-door-step-aside-until*))

(: ally-unit-collision-radius (-> Any Symbol Flonum))
(define (ally-unit-collision-radius u ut)
  (define expl (dyn-hash-ref u 'radius #f))
  (if (real? expl)
      (safe-real expl 0.5)
      (let ([stats (sc2-unit-combat-stats ut)])
        (safe-real (hash-ref stats 'radius (lambda () 0.5)) 0.5))))

(: unit-unleased-at-frame? (-> Any Integer Integer Boolean))
(define (unit-unleased-at-frame? leases uid frame)
  (if (not (hash? leases))
      #t
      (let ([existing (hash-ref leases uid (lambda () #f))])
        (not (and (unit-role-lease? existing)
                  (> (unit-role-lease-expires-frame existing) frame))))))

(: unit-leased-as-door-guard? (-> Any Integer Integer Boolean))
(define (unit-leased-as-door-guard? leases uid frame)
  (and (hash? leases)
       (let ([existing (hash-ref leases uid (lambda () #f))])
         (and (unit-role-lease? existing)
              (> (unit-role-lease-expires-frame existing) frame)
              (eq? (unit-role-lease-role existing) 'door-guard)))))

(: plan-own-wall-integrity-defense (->* (Any) (#:leases Any) (Listof (Listof Any))))
(define (plan-own-wall-integrity-defense obs #:leases [leases-kw #f])
  (define sanitized-obs : Any (if (hash? obs) obs (hash)))
  (define frame (safe-exact-int (dyn-hash-ref sanitized-obs 'frame 0) 0))
  (define eff-leases : Any (or leases-kw (dyn-hash-ref sanitized-obs 'leases #f)))
  (define enemy-units (dyn-list (dyn-hash-ref sanitized-obs 'enemy-units '())))
  (define enemy-bldgs (dyn-list (dyn-hash-ref sanitized-obs 'enemy-buildings '())))
  (define ally-bldgs (dyn-list (dyn-hash-ref sanitized-obs 'ally-buildings '())))
  (define ally-units (dyn-list (dyn-hash-ref sanitized-obs 'ally-units '())))
  (define base-x (safe-real (dyn-hash-ref sanitized-obs 'base-x SC2-DEFAULT-HOME-BASE-X) 32.0))
  (define base-y (safe-real (dyn-hash-ref sanitized-obs 'base-y SC2-DEFAULT-HOME-BASE-Y) 32.0))
  (define default-eb (default-reflected-enemy-xy sanitized-obs base-x base-y))
  (define enemy-x (safe-real (dyn-hash-ref sanitized-obs 'enemy-x (car default-eb)) (car default-eb)))
  (define enemy-y (safe-real (dyn-hash-ref sanitized-obs 'enemy-y (cdr default-eb)) (cdr default-eb)))
  (define default-nat (symmetric-directed-offset base-x base-y enemy-x enemy-y 22.627416997969522 0.0))
  (define nat-x (safe-real (dyn-hash-ref sanitized-obs 'natural-x (car default-nat)) (car default-nat)))
  (define nat-y (safe-real (dyn-hash-ref sanitized-obs 'natural-y (cdr default-nat)) (cdr default-nat)))
  (define default-door (compute-default-ramp-xy nat-x nat-y enemy-x enemy-y 8.0))
  (define explicit-door (parse-pt-pair (dyn-hash-ref sanitized-obs 'door-pos #f) (car default-door) (cdr default-door)))
  (define raw-wdoor-x (dyn-hash-ref sanitized-obs 'wall-door-x (dyn-hash-ref sanitized-obs 'door-x #f)))
  (define raw-wdoor-y (dyn-hash-ref sanitized-obs 'wall-door-y (dyn-hash-ref sanitized-obs 'door-y #f)))
  (define has-explicit-xy? : Boolean (and (real? raw-wdoor-x) (real? raw-wdoor-y)))
  (define door-x
    (cond
      [explicit-door (car explicit-door)]
      [has-explicit-xy? (safe-real raw-wdoor-x (car default-door))]
      [else (car default-door)]))
  (define door-y
    (cond
      [explicit-door (cdr explicit-door)]
      [has-explicit-xy? (safe-real raw-wdoor-y (cdr default-door))]
      [else (cdr default-door)]))

  (define raw-ws (dyn-list (dyn-hash-ref sanitized-obs 'wall-slots '())))
  (define raw-ows (dyn-list (dyn-hash-ref sanitized-obs 'own-wall-slots '())))
  (define wall-slots : (Listof (Pairof Flonum Flonum))
    (if (and (null? raw-ws) (null? raw-ows))
        '()
        (append
         (filter-map (lambda ([p : Any]) (parse-pt-pair p door-x door-y)) raw-ws)
         (filter-map (lambda ([p : Any]) (parse-pt-pair p door-x door-y)) raw-ows))))

  (: ground-enemy-within? (-> Flonum Flonum (U Flonum 'depot-clearance) Boolean))
  (define (ground-enemy-within? px py r)
    (for/or : Boolean ([e (in-list enemy-units)])
      (and (hash? e)
           (not (dyn-hash-ref e 'flying #f))
           (not (dyn-hash-ref e 'is-flying #f))
           (<= (dist2d px py
                       (safe-real (dyn-hash-ref e 'x 9999.0) 9999.0)
                       (safe-real (dyn-hash-ref e 'y 9999.0) 9999.0))
               (if (eq? r 'depot-clearance)
                   (depot-clearance-radius (dyn-hash-ref e 'type (dyn-hash-ref e 'unit-type 0)))
                   r)))))

  ;; Threat within 15.0 tiles of door/wall slots OR any lowered Supply Depot (handles main ramp & Arena `nc-11`!)
  (define runby-threat?
    (and (pair? enemy-units)
         (fast-runby-within-15? enemy-units door-x door-y wall-slots)))

  ;; Persistent PvZ/PvP natural doorway `'door-guard` (`priority = 90`) lease (< 450s, 0 ranged wall-breakers,
  ;; unsealed Protoss wall present), active regardless of `runby-threat?` so Speedlings/Adepts never beat the walk-back!
  (define our-protoss? : Boolean
    (or (not (not (memq (dyn-symbol (dyn-hash-ref sanitized-obs 'our-race
                                                  (dyn-hash-ref sanitized-obs 'race 'unknown))
                                    'unknown)
                        '(Protoss protoss))))
        (fast-units-have-any-type? ally-bldgs '(nexus gateway warp-gate cybernetics-core pylon))))
  (define enemy-zerg? : Boolean
    (or (not (not (memq (dyn-symbol (dyn-hash-ref sanitized-obs 'enemy-race
                                                  (dyn-hash-ref sanitized-obs 'effective-enemy-race 'unknown))
                                    'unknown)
                        '(Zerg zerg))))
        (fast-units-have-any-type? enemy-units '(drone zergling baneling queen roach ravager hydralisk overlord overseer))
        (fast-units-have-any-type? enemy-bldgs '(hatchery lair hive spawning-pool extractor))))
  (define enemy-protoss? : Boolean
    (or (not (not (memq (dyn-symbol (dyn-hash-ref sanitized-obs 'enemy-race
                                                  (dyn-hash-ref sanitized-obs 'effective-enemy-race 'unknown))
                                    'unknown)
                        '(Protoss protoss))))
        (fast-units-have-any-type? enemy-units '(probe zealot adept adept-phase-shift stalker sentry immortal archon dark-templar high-templar warp-prism))
        (fast-units-have-any-type? enemy-bldgs '(nexus gateway warp-gate cybernetics-core pylon))))
  (define has-protoss-wall-bldg? : Boolean
    (fast-units-have-any-type? ally-bldgs '(gateway warp-gate cybernetics-core forge photon-cannon shield-battery)))
  (define door-sealed-by-bldg? : Boolean
    (for/or : Boolean ([b (in-list ally-bldgs)])
      (and (hash? b)
           (<= (dist2d door-x door-y
                       (safe-real (dyn-hash-ref b 'x 9999.0) 9999.0)
                       (safe-real (dyn-hash-ref b 'y 9999.0) 9999.0))
               1.35))))
  (define zero-ranged-wall-breakers? : Boolean
    (not (fast-units-have-any-type?
          enemy-units
          '(roach roach-burrowed ravager hydralisk hydralisk-burrowed
            lurker lurker-mp lurker-burrowed lurker-mp-burrowed
            colossus disruptor disruptor-phased))))
  (define pvz-persistent-door-guard? : Boolean
    (and our-protoss?
         (or enemy-zerg? enemy-protoss?)
         has-protoss-wall-bldg?
         (not door-sealed-by-bldg?)
         (< frame (SC2-SECONDS->FRAMES 450.0))
         zero-ranged-wall-breakers?))

  ;; 1. Terran lowered depots threatened either via wall-door/slots OR directly within 15.0t of ground enemies
  (define threatened-lowered-depots : (Listof Any)
    (if (null? enemy-units)
        '()
        (filter (lambda ([b : Any])
                  (and (hash? b)
                       (or (eq? (dyn-symbol (dyn-hash-ref b 'type 'unknown) 'unknown) 'supply-depot-lowered)
                           (= (safe-exact-int (dyn-hash-ref b 'unit-type 0) 0) 47))
                       (let ([bx (safe-real (dyn-hash-ref b 'x 9999.0) 9999.0)]
                             [by (safe-real (dyn-hash-ref b 'y 9999.0) 9999.0)])
                         (or (ground-enemy-within? bx by 15.0)
                             (and runby-threat?
                                  (or (<= (dist2d door-x door-y bx by) 8.5)
                                      (ormap (lambda ([sp : (Pairof Flonum Flonum)])
                                               (<= (dist2d (car sp) (cdr sp) bx by) 2.5))
                                             wall-slots)))))))
                ally-bldgs)))

  ;; 1b. Safe raised depots with ground enemies outside the clearance radius AND a friendly unit waiting right beside (`<= 3.2t`)
  (define clear-raised-depots : (Listof Any)
    (filter (lambda ([b : Any])
              (and (hash? b)
                   (or (eq? (dyn-symbol (dyn-hash-ref b 'type 'unknown) 'unknown) 'supply-depot)
                       (= (safe-exact-int (dyn-hash-ref b 'unit-type 0) 0) 19))
                   (let ([bx (safe-real (dyn-hash-ref b 'x 9999.0) 9999.0)]
                         [by (safe-real (dyn-hash-ref b 'y 9999.0) 9999.0)])
                     (and (not (ground-enemy-within? bx by 'depot-clearance))
                          (for/or : Boolean ([u (in-list ally-units)])
                            (and (hash? u)
                                 (not (dyn-hash-ref u 'flying #f))
                                 (not (dyn-hash-ref u 'is-flying #f))
                                 (<= (dist2d bx by
                                             (safe-real (dyn-hash-ref u 'x 9999.0) 9999.0)
                                             (safe-real (dyn-hash-ref u 'y 9999.0) 9999.0))
                                     3.2)))))))
            ally-bldgs))

  (cond
    [(and (not runby-threat?)
          (not pvz-persistent-door-guard?)
          (null? threatened-lowered-depots)
          (null? clear-raised-depots))
     '()]
    [else
     (define actions : (Listof (Listof Any)) '())
     (define used-ids : (HashTable Any Boolean) (make-hash))
     (: emit! (-> (Listof Any) Void))
     (define (emit! a) (set! actions (cons a actions)))

     ;; 1. Terran: raise any threatened `supply-depot-lowered` (`558`) ONLY once 0 friendlies are on/transiting it!
     (for ([dep (in-list threatened-lowered-depots)])
       (define did (dyn-hash-ref dep 'id 0))
       (define dx (safe-real (dyn-hash-ref dep 'x door-x) door-x))
       (define dy (safe-real (dyn-hash-ref dep 'y door-y) door-y))
       (define friendlies-on-depot
         (filter (lambda ([u : Any])
                   (and (hash? u)
                        (not (dyn-hash-ref u 'flying #f))
                        (not (dyn-hash-ref u 'is-flying #f))
                        (let ([ux (safe-real (dyn-hash-ref u 'x 9999.0) 9999.0)]
                              [uy (safe-real (dyn-hash-ref u 'y 9999.0) 9999.0)])
                          ;; Exact SC2 2x2 Supply Depot footprint overlap (`|dx| < 1.25 && |dy| < 1.25`):
                          ;; never steals Marines standing behind the wall (`>= 1.5t` away) off DPS!
                          (and (< (abs (- ux dx)) 1.25)
                               (< (abs (- uy dy)) 1.25)))))
                 ally-units))
       (cond
         [(pair? friendlies-on-depot)
          ;; Clear friendlies off the depot first; hold `558` until 0 friendlies stand on/transit it!
          (for ([u (in-list friendlies-on-depot)])
            (define uid (dyn-hash-ref u 'id 0))
            (hash-set! used-ids uid #t)
            (emit! (list 'move uid base-x base-y)))]
         [(not (ground-enemy-within? dx dy 1.15))
          (hash-set! used-ids did #t)
          (emit! (list 'cast-spell did 'morph-supply-depot-raise))]))

     ;; 1b. Lower raised depots once the threat clears and friendlies need to walk out
     (for ([dep (in-list clear-raised-depots)])
       (define did (dyn-hash-ref dep 'id 0))
       (unless (hash-has-key? used-ids did)
         (hash-set! used-ids did #t)
         (emit! (list 'cast-spell did 'morph-supply-depot-lower))))

     (when (or runby-threat? pvz-persistent-door-guard?)
       ;; 2. Door slot hold-position unit (`1` zealot/adept/immortal/queen/roach) when an actual wall
       ;;    doorway exists and no depot covered or sealed the ramp/doorway
       (define actual-wall-near-door? : Boolean
         (or (not (not explicit-door))
             has-explicit-xy?
             (pair? wall-slots)
             (for/or : Boolean ([b (in-list ally-bldgs)])
               (and (hash? b)
                    (let ([bt (dyn-symbol (dyn-hash-ref b 'type 'unknown) 'unknown)])
                      (and (not (memq bt WALL-NON-WALLING-BLDGS))
                           (<= (dist2d door-x door-y
                                       (safe-real (dyn-hash-ref b 'x 9999.0) 9999.0)
                                       (safe-real (dyn-hash-ref b 'y 9999.0) 9999.0))
                               8.0))))))) ; physics: <= 8.0t wall structure adjacency around doorway
       (define door-covered-by-depot?
         (or (pair? threatened-lowered-depots)
             (not actual-wall-near-door?)
             (for/or : Boolean ([b (in-list ally-bldgs)])
               (and (hash? b)
                    (memq (dyn-symbol (dyn-hash-ref b 'type 'unknown) 'unknown)
                          '(supply-depot supply-depot-lowered))
                    (<= (dist2d door-x door-y
                                (safe-real (dyn-hash-ref b 'x 9999.0) 9999.0)
                                (safe-real (dyn-hash-ref b 'y 9999.0) 9999.0))
                        1.8))))) ; physics: <= 1.8t raised/lowered Supply Depot doorway footprint
       (unless door-covered-by-depot?
         ;; Keep other units visible for transit checks without assigning
         ;; a second guard when a closer unit walks past the door.
         (define assigned (safe-exact-int (dyn-hash-ref sanitized-obs 'door-guard-tag 0) 0))
         (define door-candidates : (Listof Any)
           (filter (lambda ([u : Any])
                     (and (hash? u)
                          (let ([uid (safe-exact-int (dyn-hash-ref u 'id 0) 0)])
                            (and (> uid 0)
                                 (not (hash-ref used-ids uid #f))
                                 (or (zero? assigned) (= assigned uid))
                                 (not (unit-leased-above? eff-leases uid 'door-guard frame))
                                 (not (not (memq (dyn-symbol (dyn-hash-ref u 'type 'unknown) 'unknown)
                                                 WALL-DOOR-UNIT-ORDER)))
                                 (not (dyn-hash-ref u 'is-hallucination #f))
                                 ;; Main-Army Negative Guard: never yank across-map army (> 24.0t from door)
                                 ;; when persistent peacetime PvZ door-guard is active!
                                 (or runby-threat?
                                     (<= (dist2d door-x door-y
                                                 (safe-real (dyn-hash-ref u 'x 9999.0) 9999.0)
                                                 (safe-real (dyn-hash-ref u 'y 9999.0) 9999.0))
                                         24.0)))))) ; physics: <= 24.0t natural base vicinity
                   ally-units))
         (unless (null? door-candidates)
           (define best-plug
             (argmin (lambda ([u : Any])
                       (define uid (safe-exact-int (dyn-hash-ref u 'id 0) 0))
                       (define ut (dyn-symbol (dyn-hash-ref u 'type 'unknown) 'unknown))
                       (define sticky-bonus : Flonum
                         (if (unit-leased-as-door-guard? eff-leases uid frame) -8.0 0.0))
                       (define rank : Flonum
                         (cond [(eq? ut 'zealot) 0.0]
                               [(eq? ut 'adept) 2.0]
                               [(eq? ut 'stalker) 3.5]
                               [(eq? ut 'immortal) 4.0]
                               [(eq? ut 'queen) 4.0]
                               [(eq? ut 'roach) 5.0]
                               [else 12.0]))
                       (+ sticky-bonus
                          rank
                          (dist2d door-x door-y
                                  (safe-real (dyn-hash-ref u 'x base-x) base-x)
                                  (safe-real (dyn-hash-ref u 'y base-y) base-y))))
                     door-candidates))
           (define pid (safe-exact-int (dyn-hash-ref best-plug 'id 0) 0))
           (define px (safe-real (dyn-hash-ref best-plug 'x base-x) base-x))
           (define py (safe-real (dyn-hash-ref best-plug 'y base-y) base-y))
           (hash-set! used-ids pid #t)
           (define step-aside-ttl : Integer (SC2-SECONDS->FRAMES 1.07))
           (define step-aside-rearm-cd : Integer (SC2-SECONDS->FRAMES 2.14))
           (define zero-runby-within-11? : Boolean (not (ground-enemy-within? door-x door-y 11.0))) ; physics: 11.0t runby/shade snap-back horizon
           (unless zero-runby-within-11?
             (hash-remove! *pvz-door-step-aside-until* pid))
           (define prev-step-rec (hash-ref *pvz-door-step-aside-until* pid (lambda () #f)))
           (define can-start-new-step-aside? : Boolean
             (or (not prev-step-rec)
                 (< frame (car prev-step-rec))
                 (>= frame (+ (cdr prev-step-rec) step-aside-rearm-cd))))
           (define large-unleased-transiting? : Boolean
             (and pvz-persistent-door-guard?
                  zero-runby-within-11?
                  can-start-new-step-aside?
                  (for/or : Boolean ([u (in-list ally-units)])
                    (and (hash? u)
                         (let ([uid (safe-exact-int (dyn-hash-ref u 'id 0) 0)]
                               [ut (dyn-symbol (dyn-hash-ref u 'type 'unknown) 'unknown)])
                           (and (> uid 0)
                                (not (= uid pid))
                                (not (dyn-hash-ref u 'flying #f))
                                (not (dyn-hash-ref u 'is-flying #f))
                                (not (dyn-hash-ref u 'is-hallucination #f))
                                (unit-unleased-at-frame? eff-leases uid frame)
                                (>= (ally-unit-collision-radius u ut) 0.625) ; physics: >= 0.625t radius requires doorway clearance
                                (<= (dist2d door-x door-y
                                            (safe-real (dyn-hash-ref u 'x 9999.0) 9999.0)
                                            (safe-real (dyn-hash-ref u 'y 9999.0) 9999.0))
                                    2.75)))))))
           (when large-unleased-transiting?
             (hash-set! *pvz-door-step-aside-until* pid (cons frame (+ frame step-aside-ttl))))
           (define step-aside-active? : Boolean
             (and pvz-persistent-door-guard?
                  zero-runby-within-11?
                  (let ([rec (hash-ref *pvz-door-step-aside-until* pid (lambda () #f))])
                    (and rec (>= frame (car rec)) (< frame (cdr rec))))))
           (cond
             [step-aside-active?
              (define ref-x (if (> (dist2d door-x door-y nat-x nat-y) 1.0) nat-x base-x))
              (define ref-y (if (> (dist2d door-x door-y nat-x nat-y) 1.0) nat-y base-y))
              (define vx (- ref-x door-x))
              (define vy (- ref-y door-y))
              (define vd (max 0.01 (dist2d 0.0 0.0 vx vy)))
              (define step-x (clamp-playable (+ door-x (* 1.75 (/ vx vd))))) ; physics: 1.75t inward doorway step-aside
              (define step-y (clamp-playable (+ door-y (* 1.75 (/ vy vd)))))
              (acquire-unit-lease! eff-leases pid 'door-guard frame step-aside-ttl #:x step-x #:y step-y)
              (emit! (list 'move pid step-x step-y))]
             [else
              (acquire-unit-lease! eff-leases pid 'door-guard frame step-aside-ttl #:x door-x #:y door-y)
              ;; With support firing behind the Zealot, return from the
              ;; adjacent tile before holding or runners can go around it.
              (define reach
                (if (and (positive? assigned) (pair? ally-units) (pair? (cdr ally-units))
                         (eq? (dyn-symbol (dyn-hash-ref best-plug 'type 'unknown) 'unknown) 'zealot))
                    0.5 1.2)) ; physics: door tile radius and ordinary doorway reach
              (if (<= (dist2d px py door-x door-y) reach)
                  (emit! (list 'hold-position pid))
                  (emit! (list 'move pid door-x door-y)))]))))

        (reverse actions)]))

;; =============================================================================
;; 3. Offensive Expansion Blocks, Gas Steals & Smart Cancel (`314`)
;; =============================================================================

;; Dispatches offensive natural expansion blocks (`engineering-bay`/`pylon`/`hatchery`,
;; frame 850..2100) and enemy main gas-steal (`refinery`/`assimilator`/`extractor` at
;; `minerals >= 150`), plus `(cancel-building bid)` (`314`) whenever an in-progress
;; block structure drops to `hp-pct <= 0.18` or reaches `build-progress >= 0.90`.
(: plan-expansion-and-gas-blocks (-> Any (Listof (Listof Any))))
(define (plan-expansion-and-gas-blocks obs)
  (define sanitized-obs : Any (if (hash? obs) obs (hash)))
  (define frame (safe-exact-int (dyn-hash-ref sanitized-obs 'frame 0) 0))
  (define mins (safe-real (dyn-hash-ref sanitized-obs 'minerals 0.0) 0.0))
  (define race (dyn-symbol (dyn-hash-ref sanitized-obs 'our-race
                                         (dyn-hash-ref sanitized-obs 'race 'Terran))
                           'Terran))
  (define ally-bldgs (dyn-list (dyn-hash-ref sanitized-obs 'ally-buildings '())))
  (define geysers (dyn-list (dyn-hash-ref sanitized-obs 'enemy-geysers
                                          (dyn-hash-ref sanitized-obs 'vespene-geysers '()))))
  (define-values (block-sym block-cost)
    (cond
      [(memq race '(Protoss protoss PROTOSS)) (values 'pylon 100.0)]
      [(memq race '(Zerg zerg ZERG)) (values 'hatchery (real->double-flonum (sc2-min-cost 'hatchery)))]
      [else (values 'engineering-bay 125.0)]))
  (define has-incomplete-block-bldg? : Boolean
    (for/or : Boolean ([b (in-list ally-bldgs)])
      (and (hash? b)
           (not (not (memq (dyn-symbol (dyn-hash-ref b 'type 'unknown) 'unknown)
                           OFFENSIVE-BLOCK-BLDGS)))
           (< (safe-real (dyn-hash-ref b 'build-progress 1.0) 1.0)
              SC2-BUILD-COMPLETE-PROGRESS))))
  (define in-nat-window? : Boolean
    (and (>= frame 850) (<= frame 2100) (>= mins block-cost)))
  (define in-gas-window? : Boolean
    (and (>= mins 150.0) (<= frame 2800) (pair? geysers)))

  (cond
    [(and (not has-incomplete-block-bldg?)
          (not in-nat-window?)
          (not in-gas-window?))
     '()]
    [else
     (define base-x (safe-real (dyn-hash-ref sanitized-obs 'base-x SC2-DEFAULT-HOME-BASE-X) 32.0))
     (define base-y (safe-real (dyn-hash-ref sanitized-obs 'base-y SC2-DEFAULT-HOME-BASE-Y) 32.0))
     (define default-eb (default-reflected-enemy-xy sanitized-obs base-x base-y))
     (define enemy-x (safe-real (dyn-hash-ref sanitized-obs 'enemy-x (car default-eb)) (car default-eb)))
     (define enemy-y (safe-real (dyn-hash-ref sanitized-obs 'enemy-y (cdr default-eb)) (cdr default-eb)))
     (define default-enemy-nat (symmetric-directed-offset enemy-x enemy-y base-x base-y 22.627416997969522 0.0))
     (define enemy-nat-x
       (safe-real (dyn-hash-ref sanitized-obs 'enemy-natural-x (car default-enemy-nat)) (car default-enemy-nat)))
     (define enemy-nat-y
       (safe-real (dyn-hash-ref sanitized-obs 'enemy-natural-y (cdr default-enemy-nat)) (cdr default-enemy-nat)))
     (define ally-units (dyn-list (dyn-hash-ref sanitized-obs 'ally-units '())))
     (define enemy-units (dyn-list (dyn-hash-ref sanitized-obs 'enemy-units '())))
     (define enemy-bldgs (dyn-list (dyn-hash-ref sanitized-obs 'enemy-buildings '())))

     (define actions : (Listof (Listof Any)) '())
     (: emit! (-> (Listof Any) Void))
     (define (emit! a) (set! actions (cons a actions)))

     (: enemy-weapon-bearing? (-> Any Boolean))
     (define (enemy-weapon-bearing? e)
       (and (hash? e)
            (let ([sym (dyn-symbol (dyn-hash-ref e 'type 'unknown) 'unknown)])
              (and (not (memq sym SC2-PASSIVE-SCOUT-OR-DECOY-UNIT-SYMS))
                   (let ([st (sc2-unit-combat-stats sym)])
                     (or (> (safe-real (hash-ref st 'ground-dps (lambda () 0.0)) 0.0) 0.0)
                         (> (safe-real (hash-ref st 'air-dps (lambda () 0.0)) 0.0) 0.0)))))))

     (: bldg-actual-vitality-frac (-> Any Flonum))
     (define (bldg-actual-vitality-frac b)
       (cond
         [(not (hash? b)) 1.0]
         [(dyn-hash-has-key? b 'hull-hp)
          (define cur (safe-real (or (dyn-hash-ref b 'hp #f) (dyn-hash-ref b 'health #f) 100.0) 100.0))
          (define tot (max 1.0 (safe-real (or (dyn-hash-ref b 'max-hp #f) (dyn-hash-ref b 'health-max #f) (max 1.0 cur)) (max 1.0 cur))))
          (/ cur tot)]
         [else
          (define hp (safe-real (or (dyn-hash-ref b 'hp #f) (dyn-hash-ref b 'health #f) 100.0) 100.0))
          (define mhp (max 1.0 (safe-real (or (dyn-hash-ref b 'max-hp #f) (dyn-hash-ref b 'health-max #f) (max 1.0 hp)) (max 1.0 hp))))
          (define sh (safe-real (or (dyn-hash-ref b 'shield #f) (dyn-hash-ref b 'shields #f) 0.0) 0.0))
          (define msh (safe-real (or (dyn-hash-ref b 'max-shield #f)
                                     (dyn-hash-ref b 'shield-max #f)
                                     (dyn-hash-ref b 'max-shields #f)
                                     0.0)
                                 0.0))
          (define cur (+ hp sh))
          (define tot (max 1.0 (+ mhp msh)))
          (if (> msh 0.0) (/ cur tot) (min 1.0 (/ cur tot)))]))

     ;; 1. Auto-cancel (`314`) ONLY forward scout-block / gas-steal buildings near enemy base
     ;;    (`dist-to-enemy-base < 22.0` AND `dist-to-own-main > 40.0`) using shield-inclusive
     ;;    construction vitality (`0.10 + 0.90*progress`) + weapon-bearing enemy attacker <= 8.0,
     ;;    or >= 90% build completion on scout blocks. NEVER cancel home/natural/third/fourth bases or infra.
     (when has-incomplete-block-bldg?
       (for ([b (in-list ally-bldgs)]
             #:when (hash? b))
         (define bt (dyn-symbol (dyn-hash-ref b 'type 'unknown) 'unknown))
         (define prog (max 0.0 (min 1.0 (safe-real (dyn-hash-ref b 'build-progress 1.0) 1.0))))
         (define bx (safe-real (dyn-hash-ref b 'x base-x) base-x))
         (define by (safe-real (dyn-hash-ref b 'y base-y) base-y))
         (define bid (dyn-hash-ref b 'id 0))
         (define is-forward-scout-block?
           (and (not (not (memq bt OFFENSIVE-BLOCK-BLDGS)))
                (< (dist2d bx by enemy-x enemy-y) 22.0)
                (> (dist2d bx by base-x base-y) 40.0)))
         (when (and is-forward-scout-block?
                    (not (dyn-hash-ref b 'keep-finish? #f))
                    (< prog SC2-BUILD-COMPLETE-PROGRESS)
                    (exact-integer? bid)
                    (> bid 0))
           (define expected-vit (+ 0.10 (* 0.90 prog)))
           (define actual-vit (bldg-actual-vitality-frac b))
           (define attacker-near?
             (or (for/or : Boolean ([e (in-list enemy-units)])
                   (and (enemy-weapon-bearing? e)
                        (<= (dist2d bx by
                                    (safe-real (dyn-hash-ref e 'x 9999.0) 9999.0)
                                    (safe-real (dyn-hash-ref e 'y 9999.0) 9999.0))
                            8.0)))
                 (for/or : Boolean ([eb (in-list enemy-bldgs)])
                   (and (enemy-weapon-bearing? eb)
                        (>= (safe-real (dyn-hash-ref eb 'build-progress 1.0) 1.0) SC2-BUILD-COMPLETE-PROGRESS)
                        (<= (dist2d bx by
                                    (safe-real (dyn-hash-ref eb 'x 9999.0) 9999.0)
                                    (safe-real (dyn-hash-ref eb 'y 9999.0) 9999.0))
                            8.0)))))
           (define low-hp-under-attack?
             (and attacker-near?
                  (< actual-vit (* 0.35 expected-vit))
                  (< actual-vit 0.12)))
           (define nearly-finished-block?
             (and (>= prog 0.90)
                  (or (not (not (memq bt WALL-GAS-BUILDING-SYMS)))
                      (not (not (dyn-hash-ref b 'block-structure? #f)))
                      (<= frame 3500))))
           (when (or low-hp-under-attack? nearly-finished-block?)
             (emit! (list 'cancel-building bid))))))

     ;; 2. Natural expansion block (`frame 850..2100`) & 3. Main gas-steal (`<= 2800`)
     ;; Loop 85 (Gap A): Suppress natural-block spend when an enemy expansion Town Hall already
     ;; exists (within <= 12t of natural OR >= 2 enemy Town Halls) or early-pool / rush is active!
     (define enemy-th-count : Nonnegative-Integer
       (for/sum : Nonnegative-Integer ([b (in-list enemy-bldgs)])
         (if (and (hash? b)
                  (not (not (memq (dyn-symbol (dyn-hash-ref b 'type 'unknown) 'unknown)
                                  '(hatchery lair hive nexus command-center orbital-command planetary-fortress)))))
             1
             0)))
     (define rush-or-early-pool? : Boolean
       (or (eq? (dyn-hash-ref sanitized-obs 'under-attack? #f) #t)
           (eq? (dyn-hash-ref sanitized-obs 'enemy-early-pool? #f) #t)
           (>= (safe-real (dyn-hash-ref sanitized-obs 'rush-prob 0.0) 0.0) 0.55)
           (>= (safe-exact-int (dyn-hash-ref sanitized-obs 'enemy-confirmed-bases 0) 0) 2)))
     (define nat-already-taken-or-blocked? : Boolean
       (or (not in-nat-window?)
           rush-or-early-pool?
           (>= enemy-th-count 2)
           (for/or : Boolean ([b (in-list ally-bldgs)])
             (and (hash? b)
                  (<= (dist2d enemy-nat-x enemy-nat-y
                              (safe-real (dyn-hash-ref b 'x 9999.0) 9999.0)
                              (safe-real (dyn-hash-ref b 'y 9999.0) 9999.0))
                      5.5)))
           (for/or : Boolean ([b (in-list enemy-bldgs)])
             (and (hash? b)
                  (let ([is-th? (not (not (memq (dyn-symbol (dyn-hash-ref b 'type 'unknown) 'unknown)
                                                '(hatchery lair hive nexus command-center orbital-command planetary-fortress))))])
                    (<= (dist2d enemy-nat-x enemy-nat-y
                                (safe-real (dyn-hash-ref b 'x 9999.0) 9999.0)
                                (safe-real (dyn-hash-ref b 'y 9999.0) 9999.0))
                        (if is-th? 12.0 5.5)))))))
     (define own-steal-exists? : Boolean
       (or (not in-gas-window?)
           (for/or : Boolean ([b (in-list ally-bldgs)])
             (and (hash? b)
                  (not (not (memq (dyn-symbol (dyn-hash-ref b 'type 'unknown) 'unknown) WALL-GAS-BUILDING-SYMS)))
                  (<= (dist2d enemy-x enemy-y
                              (safe-real (dyn-hash-ref b 'x base-x) base-x)
                              (safe-real (dyn-hash-ref b 'y base-y) base-y))
                      14.0)))))
     (define need-workers? : Boolean
       (and (or (and in-nat-window? (not nat-already-taken-or-blocked?))
                (and in-gas-window? (not own-steal-exists?)))
            (obs-has-unit-type? sanitized-obs 'ally-by-type ally-units WORKER-SYMS)))
     (define workers : (Listof Any)
       (if need-workers?
           (filter (lambda ([u : Any])
                     (and (hash? u)
                          (not (not (memq (dyn-symbol (dyn-hash-ref u 'type 'unknown) 'unknown) WORKER-SYMS)))
                          (let* ([ux (safe-real (dyn-hash-ref u 'x base-x) base-x)]
                                 [uy (safe-real (dyn-hash-ref u 'y base-y) base-y)]
                                 [dxn (- ux enemy-nat-x)]
                                 [dyn (- uy enemy-nat-y)]
                                 [dxe (- ux enemy-x)]
                                 [dye (- uy enemy-y)])
                            (or (and (<= (abs dxn) 28.0)
                                     (<= (abs dyn) 28.0)
                                     (<= (+ (* dxn dxn) (* dyn dyn)) 784.0))
                                (and (<= (abs dxe) 28.0)
                                     (<= (abs dye) 28.0)
                                     (<= (+ (* dxe dxe) (* dye dye)) 784.0))))))
                   ally-units)
           '()))

     (define block-dispatched? : Boolean #f)
     (when (and in-nat-window?
                (not nat-already-taken-or-blocked?)
                (not (null? workers)))
       (set! block-dispatched? #t)
       (emit! (list 'build block-sym enemy-nat-x enemy-nat-y)))

     ;; 3. Enemy main gas-steal (`refinery`/`assimilator`/`extractor` at `>= 150M`)
     (define gas-sym : Symbol
       (cond
         [(memq race '(Protoss protoss PROTOSS)) 'assimilator]
         [(memq race '(Zerg zerg ZERG)) 'extractor]
         [else 'refinery]))
     (when (and (not block-dispatched?)
                in-gas-window?
                (not own-steal-exists?)
                (not (null? workers)))
       (define open-geyser : (Option (Pairof Flonum Flonum))
         (findf (lambda ([gp : (Pairof Flonum Flonum)])
                  (define gx (car gp))
                  (define gy (cdr gp))
                  (and (<= (dist2d gx gy enemy-x enemy-y) 13.0)
                       (not (for/or : Boolean ([b (in-list ally-bldgs)])
                              (and (hash? b)
                                   (not (not (memq (dyn-symbol (dyn-hash-ref b 'type 'unknown) 'unknown)
                                                   WALL-GAS-BUILDING-SYMS)))
                                   (<= (dist2d gx gy
                                               (safe-real (dyn-hash-ref b 'x 9999.0) 9999.0)
                                               (safe-real (dyn-hash-ref b 'y 9999.0) 9999.0))
                                       2.2))))
                       (not (for/or : Boolean ([b (in-list enemy-bldgs)])
                              (and (hash? b)
                                   (not (not (memq (dyn-symbol (dyn-hash-ref b 'type 'unknown) 'unknown)
                                                   WALL-GAS-BUILDING-SYMS)))
                                   (<= (dist2d gx gy
                                               (safe-real (dyn-hash-ref b 'x 9999.0) 9999.0)
                                               (safe-real (dyn-hash-ref b 'y 9999.0) 9999.0))
                                       2.2))))))
                (filter-map (lambda ([g : Any]) (parse-pt-pair g enemy-x enemy-y)) geysers)))
       (when open-geyser
         (emit! (list 'build gas-sym (car open-geyser) (cdr open-geyser)))))

     (reverse actions)]))

;; =============================================================================
;; 4. Counter Expansion & Gas Blocks
;; =============================================================================

;; Pre-stages 1 patrol unit on our unbuilt natural pad at `minerals >= 180`
;; (`patrol-block-expansion`) and assigns 3-4 combat units (or strictly max 3
;; workers) to clear enemy natural/3rd blocks or main gas-steals without pulling
;; the entire mineral line.
(: plan-counter-expansion-and-gas-blocks (-> Any (Listof (Listof Any))))
(define (plan-counter-expansion-and-gas-blocks obs)
  (define sanitized-obs : Any (if (hash? obs) obs (hash)))
  (define mins (safe-real (dyn-hash-ref sanitized-obs 'minerals 0.0) 0.0))
  (define base-x (safe-real (dyn-hash-ref sanitized-obs 'base-x SC2-DEFAULT-HOME-BASE-X) 32.0))
  (define base-y (safe-real (dyn-hash-ref sanitized-obs 'base-y SC2-DEFAULT-HOME-BASE-Y) 32.0))
  (define default-eb (default-reflected-enemy-xy sanitized-obs base-x base-y))
  (define enemy-x (safe-real (dyn-hash-ref sanitized-obs 'enemy-x (car default-eb)) (car default-eb)))
  (define enemy-y (safe-real (dyn-hash-ref sanitized-obs 'enemy-y (cdr default-eb)) (cdr default-eb)))
  (define default-nat (symmetric-directed-offset base-x base-y enemy-x enemy-y 22.627416997969522 0.0))
  (define nat-x (safe-real (dyn-hash-ref sanitized-obs 'natural-x (car default-nat)) (car default-nat)))
  (define nat-y (safe-real (dyn-hash-ref sanitized-obs 'natural-y (cdr default-nat)) (cdr default-nat)))
  (define default-third
    (symmetric-directed-offset base-x base-y enemy-x enemy-y 28.284271247461902 -16.97056274847714))
  (define third-x (safe-real (dyn-hash-ref sanitized-obs 'third-x (car default-third)) (car default-third)))
  (define third-y (safe-real (dyn-hash-ref sanitized-obs 'third-y (cdr default-third)) (cdr default-third)))
  (define ally-bldgs (dyn-list (dyn-hash-ref sanitized-obs 'ally-buildings '())))
  (define enemy-bldgs (dyn-list (dyn-hash-ref sanitized-obs 'enemy-buildings '())))

  ;; 1. Detect enemy blocking structures on natural/3rd pads or gas steals in our main/nat
  (define enemy-blockers : (Listof Any)
    (if (null? enemy-bldgs)
        '()
        (filter (lambda ([b : Any])
                  (and (hash? b)
                       (let ([bt (dyn-symbol (dyn-hash-ref b 'type 'unknown) 'unknown)]
                             [bx (safe-real (dyn-hash-ref b 'x 9999.0) 9999.0)]
                             [by (safe-real (dyn-hash-ref b 'y 9999.0) 9999.0)])
                         (or (<= (dist2d bx by nat-x nat-y) 6.5)
                             (<= (dist2d bx by third-x third-y) 6.5)
                             (and (not (not (memq bt WALL-GAS-BUILDING-SYMS)))
                                  (or (<= (dist2d bx by base-x base-y) 13.0)
                                      (<= (dist2d bx by nat-x nat-y) 13.0)))))))
                enemy-bldgs)))

  (define own-nat-built? : Boolean
    (and (null? enemy-blockers)
         (>= mins 180.0)
         (for/or : Boolean ([b (in-list ally-bldgs)])
           (and (hash? b)
                (not (not (memq (dyn-symbol (dyn-hash-ref b 'type 'unknown) 'unknown) WALL-TOWNHALL-SYMS)))
                (<= (dist2d nat-x nat-y
                            (safe-real (dyn-hash-ref b 'x -999.0) -999.0)
                            (safe-real (dyn-hash-ref b 'y -999.0) -999.0))
                    5.5)))))

  (cond
    [(and (null? enemy-blockers)
          (or (< mins 180.0) own-nat-built?))
     '()]
    [else
     (define ally-units (dyn-list (dyn-hash-ref sanitized-obs 'ally-units '())))
     (define actions : (Listof (Listof Any)) '())
     (define used-ids : (HashTable Any Boolean) (make-hash))
     (: emit! (-> (Listof Any) Void))
     (define (emit! a) (set! actions (cons a actions)))

     (when (not (null? enemy-blockers))
       (define combat-pool : (Listof Any)
         (filter (lambda ([u : Any])
                   (and (hash? u)
                        (let ([ut (dyn-symbol (dyn-hash-ref u 'type 'unknown) 'unknown)])
                          (and (not (memq ut '(scv probe drone drone-burrowed overlord larva egg mule)))
                               (not (memq ut SC2-MOBILE-DETECTOR-SYMS))
                               (not (sc2-non-combat-or-summon-sym? ut))
                               (not (dyn-hash-ref u 'is-hallucination #f))))))
                 ally-units))
       (define worker-pool-cache : (Option (Listof Any)) #f)
       (define (get-worker-pool) : (Listof Any)
         (or worker-pool-cache
             (let ([wp (filter (lambda ([u : Any])
                                 (and (hash? u)
                                      (not (not (memq (dyn-symbol (dyn-hash-ref u 'type 'unknown) 'unknown) WORKER-SYMS)))))
                               ally-units)])
               (set! worker-pool-cache wp)
               wp)))
       (for ([blk (in-list enemy-blockers)])
         (define bid (dyn-hash-ref blk 'id 0))
         (define bx (safe-real (dyn-hash-ref blk 'x nat-x) nat-x))
         (define by (safe-real (dyn-hash-ref blk 'y nat-y) nat-y))
         (define avail-combat
           (filter (lambda ([u : Any]) (not (hash-ref used-ids (dyn-hash-ref u 'id 0) #f)))
                   combat-pool))
         (define sorted-combat
           (sort avail-combat
                 (lambda ([a : Any] [b : Any])
                   (< (dist2d bx by (safe-real (dyn-hash-ref a 'x base-x) base-x)
                              (safe-real (dyn-hash-ref a 'y base-y) base-y))
                      (dist2d bx by (safe-real (dyn-hash-ref b 'x base-x) base-x)
                              (safe-real (dyn-hash-ref b 'y base-y) base-y))))))
         (define clear-squad : (Listof Any)
           (if (>= (length sorted-combat) 1)
               (take sorted-combat (min 4 (length sorted-combat)))
               (let ([avail-w (filter (lambda ([w : Any])
                                        (not (hash-ref used-ids (dyn-hash-ref w 'id 0) #f)))
                                      (get-worker-pool))])
                 ;; Strictly at most 3 workers so mineral line never gets all-pulled
                 (take (sort avail-w
                             (lambda ([a : Any] [b : Any])
                               (< (dist2d bx by (safe-real (dyn-hash-ref a 'x base-x) base-x)
                                          (safe-real (dyn-hash-ref a 'y base-y) base-y))
                                  (dist2d bx by (safe-real (dyn-hash-ref b 'x base-x) base-x)
                                          (safe-real (dyn-hash-ref b 'y base-y) base-y)))))
                       (min 3 (length avail-w))))))
         (for ([u (in-list clear-squad)])
           (define uid (dyn-hash-ref u 'id 0))
           (hash-set! used-ids uid #t)
           (if (and (exact-integer? bid) (> bid 0))
               (emit! (list 'attack uid bid))
               (emit! (list 'attack-pos uid bx by))))))

     ;; 2. Pre-stage 1 patrol unit on unbuilt natural pad at `minerals >= 180`
     (when (and (null? enemy-blockers)
                (>= mins 180.0))
       (define expanding-near-nat?
         (and (>= mins 225.0)
              (for/or : Boolean ([u (in-list ally-units)])
                (and (hash? u)
                     (memq (dyn-symbol (dyn-hash-ref u 'type 'unknown) 'unknown) WORKER-SYMS)
                     (let ([dx (- nat-x (safe-real (dyn-hash-ref u 'x -999.0) -999.0))]
                           [dy (- nat-y (safe-real (dyn-hash-ref u 'y -999.0) -999.0))])
                       (and (<= (abs dx) 10.0)
                            (<= (abs dy) 10.0)
                            (<= (+ (* dx dx) (* dy dy)) 100.0)))))))
       (define already-patrolling-nat?
         (and (not expanding-near-nat?)
              (for/or : Boolean ([u (in-list ally-units)])
                (and (hash? u)
                     (let ([dx (- nat-x (safe-real (dyn-hash-ref u 'x -999.0) -999.0))]
                           [dy (- nat-y (safe-real (dyn-hash-ref u 'y -999.0) -999.0))])
                       (and (<= (abs dx) 3.5)
                            (<= (abs dy) 3.5)
                            (<= (+ (* dx dx) (* dy dy)) 12.25)))
                     (or (= (safe-exact-int (dyn-hash-ref u 'order-ability-id 0) 0) 17)
                         (eq? (dyn-symbol (dyn-hash-ref u 'order 'none) 'none) 'patrol))))))
       (when (and (not expanding-near-nat?)
                  (not already-patrolling-nat?))
         ;; W6-TAC-4-rt: Never pull frontline combat units fighting enemies (`<= 16.0` tiles)
         ;; or far from our unbuilt natural (`> 30.0` tiles) to `patrol-block-expansion`.
         (define enemy-units (dyn-list (dyn-hash-ref sanitized-obs 'enemy-units '())))
         (define enemy-combat-xy : (Listof (Pairof Real Real))
           (for/fold ([acc : (Listof (Pairof Real Real)) '()])
                     ([e (in-list enemy-units)]
                      #:when (hash? e))
             (define et (dyn-symbol (dyn-hash-ref e 'type 'unknown) 'unknown))
             (if (or (memq et '(scv probe drone drone-burrowed overlord overlord-cocoon
                                overlord-transport overlord-transport-cocoon overseer observer
                                larva egg mule creep-tumor creep-tumor-burrowed creep-tumor-queen))
                     (sc2-non-combat-or-summon-sym? et))
                 acc
                 (cons (cons (safe-real (dyn-hash-ref e 'x 9999.0) 9999.0)
                             (safe-real (dyn-hash-ref e 'y 9999.0) 9999.0))
                       acc))))
         (: patrol-candidate-safe-and-near-nat? (-> Any Boolean))
         (define (patrol-candidate-safe-and-near-nat? u)
           (define ux (safe-real (dyn-hash-ref u 'x base-x) base-x))
           (define uy (safe-real (dyn-hash-ref u 'y base-y) base-y))
           (and (<= (dist2d nat-x nat-y ux uy) 30.0)
                (not (for/or : Boolean ([ec (in-list enemy-combat-xy)])
                       (<= (dist2d ux uy (car ec) (cdr ec)) 16.0)))))
         (define patrol-pool : (Listof Any)
           (if (obs-has-unit-type? sanitized-obs 'ally-by-type ally-units COUNTER-PATROL-UNIT-SYMS)
               (filter (lambda ([u : Any])
                         (and (hash? u)
                              (not (hash-ref used-ids (dyn-hash-ref u 'id 0) #f))
                              (not (not (memq (dyn-symbol (dyn-hash-ref u 'type 'unknown) 'unknown)
                                              COUNTER-PATROL-UNIT-SYMS)))
                              (patrol-candidate-safe-and-near-nat? u)))
                       ally-units)
               '()))
         (define fallback-worker-pool : (Listof Any)
           (if (and (null? patrol-pool) (>= mins 210.0))
               (filter (lambda ([u : Any])
                         (and (hash? u)
                              (not (hash-ref used-ids (dyn-hash-ref u 'id 0) #f))
                              (not (not (memq (dyn-symbol (dyn-hash-ref u 'type 'unknown) 'unknown) WORKER-SYMS)))
                              (patrol-candidate-safe-and-near-nat? u)))
                       ally-units)
               '()))
         (define chosen-pool (if (not (null? patrol-pool)) patrol-pool fallback-worker-pool))
         (unless (null? chosen-pool)
           (define best-patrol
             (argmin (lambda ([u : Any])
                       (dist2d nat-x nat-y
                               (safe-real (dyn-hash-ref u 'x base-x) base-x)
                               (safe-real (dyn-hash-ref u 'y base-y) base-y)))
                     chosen-pool))
           (define pid (dyn-hash-ref best-patrol 'id 0))
           (hash-set! used-ids pid #t)
           (emit! (list 'patrol-block-expansion pid nat-x nat-y)))))

     (reverse actions)]))

;; =============================================================================
;; 5. Protoss Emergency Doorway Wall-Off (Pylon / Shield Battery) + Auto-Cancel
;;    (`25M` net on `cancel-building` `314`)
;; =============================================================================

(struct EmergencyWalloffAssessment
  ([threat-kind : Symbol]
   [door-x : Flonum]
   [door-y : Flonum]
   [door-plugged-by-unit? : Boolean]
   [door-covered-by-bldg? : Boolean]
   [chosen-structure : Symbol]
   [shade-count-near-door : Integer]
   [zergling-count-near-door : Integer]
   [cancel-building-ids : (Listof Integer)])
  #:transparent)

(: WALL-EMERGENCY-DOOR-PLUG-UNIT-SYMS (Listof Symbol))
(define WALL-EMERGENCY-DOOR-PLUG-UNIT-SYMS
  '(zealot adept immortal stalker archon sentry))

(: WALL-EMERGENCY-PLUG-BLDG-SYMS (Listof Symbol))
(define WALL-EMERGENCY-PLUG-BLDG-SYMS
  '(pylon shield-battery))

(: bldg-entity-id (-> Any Integer))
(define (bldg-entity-id b)
  (define raw-id (dyn-hash-ref b 'id #f))
  (if (exact-integer? raw-id)
      raw-id
      (safe-exact-int (dyn-hash-ref b 'tag 0) 0)))

(: bldg-vitality-frac-shared (-> Any Flonum))
(define (bldg-vitality-frac-shared b)
  (cond
    [(not (hash? b)) 1.0]
    [(dyn-hash-has-key? b 'hull-hp)
     (define cur (safe-real (or (dyn-hash-ref b 'hp #f) (dyn-hash-ref b 'health #f) 100.0) 100.0))
     (define tot (max 1.0 (safe-real (or (dyn-hash-ref b 'max-hp #f)
                                         (dyn-hash-ref b 'health-max #f)
                                         (max 1.0 cur))
                                     (max 1.0 cur))))
     (/ cur tot)]
    [else
     (define hp (safe-real (or (dyn-hash-ref b 'hp #f) (dyn-hash-ref b 'health #f) 100.0) 100.0))
     (define mhp (max 1.0 (safe-real (or (dyn-hash-ref b 'max-hp #f)
                                         (dyn-hash-ref b 'health-max #f)
                                         (max 1.0 hp))
                                     (max 1.0 hp))))
     (define sh (safe-real (or (dyn-hash-ref b 'shield #f) (dyn-hash-ref b 'shields #f) 0.0) 0.0))
     (define msh (safe-real (or (dyn-hash-ref b 'max-shield #f)
                                (dyn-hash-ref b 'shield-max #f)
                                (dyn-hash-ref b 'max-shields #f)
                                0.0)
                            0.0))
     (define cur (+ hp sh))
     (define tot (max 1.0 (+ mhp msh)))
     (if (> msh 0.0) (/ cur tot) (min 1.0 (/ cur tot)))]))

;; Evaluates whether an under-construction structure has dropped below `threshold`
;; (e.g. `0.35`) of its vitality without falsely triggering on undamaged freshly-started
;; SC2 buildings (whose vitality starts at `0.10 + 0.90 * build-progress`).
(: bldg-construction-low-hp? (-> Any Flonum Flonum Boolean))
(define (bldg-construction-low-hp? b prog threshold)
  (define expl-pct (dyn-hash-ref b 'hp-pct #f))
  (cond
    [(real? expl-pct)
     (< (safe-real expl-pct 1.0) threshold)]
    [else
     (define expected-vit (+ 0.10 (* 0.90 (max 0.0 (min 1.0 prog)))))
     (define actual-vit (bldg-vitality-frac-shared b))
     (or (< actual-vit (* threshold expected-vit))
         (and (< actual-vit threshold)
              (< actual-vit (* 0.65 expected-vit))))]))

(: is-pylon-bldg? (-> Any Boolean))
(define (is-pylon-bldg? b)
  (and (hash? b)
       (or (eq? (dyn-symbol (dyn-hash-ref b 'type 'unknown) 'unknown) 'pylon)
           (= (safe-exact-int (dyn-hash-ref b 'unit-type 0) 0) 60))))

(: is-shield-battery-bldg? (-> Any Boolean))
(define (is-shield-battery-bldg? b)
  (and (hash? b)
       (or (eq? (dyn-symbol (dyn-hash-ref b 'type 'unknown) 'unknown) 'shield-battery)
           (= (safe-exact-int (dyn-hash-ref b 'unit-type 0) 0) 1910))))

(: is-cyber-core-bldg? (-> Any Boolean))
(define (is-cyber-core-bldg? b)
  (and (hash? b)
       (or (eq? (dyn-symbol (dyn-hash-ref b 'type 'unknown) 'unknown) 'cybernetics-core)
           (= (safe-exact-int (dyn-hash-ref b 'unit-type 0) 0) 72))))

(: is-ebay-bldg? (-> Any Boolean))
(define (is-ebay-bldg? b)
  (and (hash? b)
       (or (eq? (dyn-symbol (dyn-hash-ref b 'type 'unknown) 'unknown) 'engineering-bay)
           (= (safe-exact-int (dyn-hash-ref b 'unit-type 0) 0) 22))))

(: is-adept-shade-unit? (-> Any Boolean))
(define (is-adept-shade-unit? u)
  (and (hash? u)
       (or (eq? (dyn-symbol (dyn-hash-ref u 'type 'unknown) 'unknown) 'adept-phase-shift)
           (= (safe-exact-int (dyn-hash-ref u 'unit-type 0) 0) 801))))

(: is-zergling-unit? (-> Any Boolean))
(define (is-zergling-unit? u)
  (and (hash? u)
       (not (dyn-hash-ref u 'flying #f))
       (not (dyn-hash-ref u 'is-flying #f))
       (or (eq? (dyn-symbol (dyn-hash-ref u 'type 'unknown) 'unknown) 'zergling)
           (= (safe-exact-int (dyn-hash-ref u 'unit-type 0) 0) 105))))

(: is-adept-unit? (-> Any Boolean))
(define (is-adept-unit? u)
  (and (hash? u)
       (not (dyn-hash-ref u 'flying #f))
       (not (dyn-hash-ref u 'is-flying #f))
       (or (eq? (dyn-symbol (dyn-hash-ref u 'type 'unknown) 'unknown) 'adept)
           (= (safe-exact-int (dyn-hash-ref u 'unit-type 0) 0) 311))))

(: shade-heading-into-door? (-> Any Flonum Flonum Flonum Flonum Boolean))
(define (shade-heading-into-door? sh door-x door-y base-x base-y)
  (define sx (safe-real (dyn-hash-ref sh 'x 9999.0) 9999.0))
  (define sy (safe-real (dyn-hash-ref sh 'y 9999.0) 9999.0))
  (define d-door (dist2d sx sy door-x door-y))
  (cond
    ;; Directly at or entering the 1-hex doorway gap (`<= 4.5t`)
    [(<= d-door 4.5) #t]
    ;; Approaching doorway (`4.5t < d <= 11.0t`): respect velocity vector if provided,
    ;; otherwise treat Shades closing within `<= 11.0t` on the approach side as threats.
    [(<= d-door 11.0)
     (define vx-raw (dyn-hash-ref sh 'vx #f))
     (define vy-raw (dyn-hash-ref sh 'vy #f))
     (cond
       [(and (real? vx-raw) (real? vy-raw))
        (define vx (safe-real vx-raw 0.0))
        (define vy (safe-real vy-raw 0.0))
        (define to-dx (- door-x sx))
        (define to-dy (- door-y sy))
        (or (> (+ (* vx to-dx) (* vy to-dy)) 0.0)
            (<= d-door 5.5))]
       [else
        (define d-door-base (dist2d door-x door-y base-x base-y))
        (define d-shade-base (dist2d sx sy base-x base-y))
        (<= d-shade-base (+ d-door-base 11.5))])]
    [else #f]))

(: resolve-wall-door-xy (-> Any Flonum Flonum Flonum Flonum Flonum Flonum (Pairof Flonum Flonum)))
(define (resolve-wall-door-xy obs base-x base-y nat-x nat-y enemy-x enemy-y)
  (define default-door (compute-default-ramp-xy nat-x nat-y enemy-x enemy-y 8.0))
  (define explicit-door
    (parse-pt-pair (dyn-hash-ref obs 'door-pos #f) (car default-door) (cdr default-door)))
  (define door-x
    (cond
      [explicit-door (car explicit-door)]
      [(dyn-hash-has-key? obs 'wall-door-x)
       (safe-real (dyn-hash-ref obs 'wall-door-x (car default-door)) (car default-door))]
      [else (car default-door)]))
  (define door-y
    (cond
      [explicit-door (cdr explicit-door)]
      [(dyn-hash-has-key? obs 'wall-door-y)
       (safe-real (dyn-hash-ref obs 'wall-door-y (cdr default-door)) (cdr default-door))]
      [else (cdr default-door)]))
  (cons door-x door-y))

;; Pure Protoss emergency doorway wall-off assessment:
;;   - Detects enemy Adept Shades heading into/within `1.0-4.5t` (or approaching `<= 11.0t`)
;;     of `(door-x, door-y)`, OR `>= 4` enemy Speedlings rushing an unsealed doorway (`<= 10.0t`)
;;     with no healthy friendly door-plug unit holding position alive.
;;   - Chooses `'shield-battery` (`100M`) when a ready `cybernetics-core` exists and the doorway
;;     is inside a ready `pylon` power field (`<= 6.5t`); otherwise `'pylon` (`100M`).
;;   - Marks in-progress emergency doorway `pylon`/`shield-battery` structures for immediate
;;     `cancel-building` (`314`, 75% refund = `25M` net) when:
;;       (i)   threat clears (`0` shades near door AND `< 2` Speedlings AND `< 2` Adepts), OR
;;       (ii)  under-construction vitality drops `< 35%`, OR
;;       (iii) build progress reaches `>= 88%` (preventing permanent self-wall-in).
(: assess-protoss-emergency-walloff (-> Any EmergencyWalloffAssessment))
(define (assess-protoss-emergency-walloff obs)
  (define sanitized-obs : Any (if (hash? obs) obs (hash)))
  (define race (dyn-symbol (dyn-hash-ref sanitized-obs 'our-race
                                         (dyn-hash-ref sanitized-obs 'race 'Unknown))
                           'Unknown))
  (define base-x (safe-real (dyn-hash-ref sanitized-obs 'base-x SC2-DEFAULT-HOME-BASE-X) 32.0))
  (define base-y (safe-real (dyn-hash-ref sanitized-obs 'base-y SC2-DEFAULT-HOME-BASE-Y) 32.0))
  (define default-eb (default-reflected-enemy-xy sanitized-obs base-x base-y))
  (define enemy-x (safe-real (dyn-hash-ref sanitized-obs 'enemy-x (car default-eb)) (car default-eb)))
  (define enemy-y (safe-real (dyn-hash-ref sanitized-obs 'enemy-y (cdr default-eb)) (cdr default-eb)))
  (define default-nat (symmetric-directed-offset base-x base-y enemy-x enemy-y 22.627416997969522 0.0))
  (define nat-x (safe-real (dyn-hash-ref sanitized-obs 'natural-x (car default-nat)) (car default-nat)))
  (define nat-y (safe-real (dyn-hash-ref sanitized-obs 'natural-y (cdr default-nat)) (cdr default-nat)))
  (define door-pt (resolve-wall-door-xy sanitized-obs base-x base-y nat-x nat-y enemy-x enemy-y))
  (define door-x (car door-pt))
  (define door-y (cdr door-pt))
  (cond
    [(not (memq race '(Protoss protoss PROTOSS)))
     (EmergencyWalloffAssessment 'none door-x door-y #f #f 'none 0 0 '())]
    [else
     (define frame (safe-exact-int (dyn-hash-ref sanitized-obs 'frame 0) 0))
     (define mins (safe-real (dyn-hash-ref sanitized-obs 'minerals 0.0) 0.0))
     (define ally-bldgs (dyn-list (dyn-hash-ref sanitized-obs 'ally-buildings '())))
     (define ally-units (dyn-list (dyn-hash-ref sanitized-obs 'ally-units '())))
     (define enemy-units (dyn-list (dyn-hash-ref sanitized-obs 'enemy-units '())))
     (define raw-plug-ids (dyn-list (dyn-hash-ref sanitized-obs 'emergency-plug-ids '())))
     (define single-plug-id (safe-exact-int (dyn-hash-ref sanitized-obs 'emergency-plug-id 0) 0))
     (define tagged-plug-ids : (Listof Integer)
       (let ([base-ids (filter-map (lambda ([v : Any])
                                     (and (exact-integer? v) (> v 0) v))
                                   raw-plug-ids)])
         (if (> single-plug-id 0) (cons single-plug-id base-ids) base-ids)))

     ;; Count active threats near the 1-hex wall doorway
     (define-values (shades-near-cnt shades-breaching-cnt lings-near-cnt adepts-near-cnt)
       (for/fold ([sn : Integer 0] [sb : Integer 0] [zl : Integer 0] [ad : Integer 0])
                 ([e (in-list enemy-units)]
                  #:when (hash? e))
         (define ex (safe-real (dyn-hash-ref e 'x 9999.0) 9999.0))
         (define ey (safe-real (dyn-hash-ref e 'y 9999.0) 9999.0))
         (define d (dist2d ex ey door-x door-y))
         (cond
           [(is-adept-shade-unit? e)
            (values (if (<= d 11.5) (add1 sn) sn)
                    (if (shade-heading-into-door? e door-x door-y base-x base-y) (add1 sb) sb)
                    zl
                    ad)]
           [(is-zergling-unit? e)
            (values sn sb (if (<= d 10.0) (add1 zl) zl) ad)]
           [(is-adept-unit? e)
            (values sn sb zl (if (<= d 8.0) (add1 ad) ad))]
           [else
            (values sn sb zl ad)])))

     ;; Is a healthy friendly door-plug unit holding the 1-hex gap alive?
     (define door-plugged-by-unit? : Boolean
       (for/or : Boolean ([u (in-list ally-units)])
         (and (hash? u)
              (not (dyn-hash-ref u 'flying #f))
              (not (dyn-hash-ref u 'is-flying #f))
              (not (dyn-hash-ref u 'is-hallucination #f))
              (not (not (memq (dyn-symbol (dyn-hash-ref u 'type 'unknown) 'unknown)
                              WALL-EMERGENCY-DOOR-PLUG-UNIT-SYMS)))
              (>= (unit-hp-pct u) 0.25)
              (let* ([ux (safe-real (dyn-hash-ref u 'x 9999.0) 9999.0)]
                     [uy (safe-real (dyn-hash-ref u 'y 9999.0) 9999.0)]
                     [d (dist2d ux uy door-x door-y)]
                     [ord-sym (dyn-symbol (dyn-hash-ref u 'order 'none) 'none)]
                     [ord-id (safe-exact-int (dyn-hash-ref u 'order-ability-id 0) 0)]
                     [holding? (or (eq? ord-sym 'hold-position)
                                   (= ord-id 18)
                                   (eq? (dyn-hash-ref u 'holding-position? #f) #t))])
                ;; A unit right in the 1-hex door (`<= 1.25t`) OR explicitly holding position within `<= 1.8t`
                (or (<= d 1.25)
                    (and holding? (<= d 1.8)))))))

     ;; Is the doorway already covered by any friendly building (complete or warping in)?
     (define door-covered-by-bldg? : Boolean
       (for/or : Boolean ([b (in-list ally-bldgs)])
         (and (hash? b)
              (not (dyn-hash-ref b 'flying #f))
              (<= (dist2d door-x door-y
                          (safe-real (dyn-hash-ref b 'x 9999.0) 9999.0)
                          (safe-real (dyn-hash-ref b 'y 9999.0) 9999.0))
                  1.9))))

     ;; Check all in-progress emergency doorway Pylons / Shield Batteries for auto-cancel (`314`).
     ;; Loop 85B: Never self-cancel opening supply Pylon #1 (`<= 1` Pylon or `< 60s`) or a planned
     ;; natural-choke wall Pylon (`wall-pylon-pos`) that sits behind a tight doorway (`<= 2.2t`)!
     (define threat-cleared? : Boolean
       (and (= shades-near-cnt 0)
            (< lings-near-cnt 2)
            (< adepts-near-cnt 2)))
     (define keep-all-finish? : Boolean
       (eq? (dyn-hash-ref sanitized-obs 'keep-emergency-finish? #f) #t))
     (define ally-pylon-cnt : Integer
       (for/sum : Integer ([b (in-list ally-bldgs)])
         (if (and (hash? b) (is-pylon-bldg? b)) 1 0)))
     (define raw-wp : Any (dyn-hash-ref sanitized-obs 'wall-pylon-pos #f))
     (define has-wp? : Boolean
       (and (pair? raw-wp) (real? (car raw-wp)) (real? (cdr raw-wp))))
     (define wp-x : Flonum (if (and (pair? raw-wp) (real? (car raw-wp))) (safe-real (car raw-wp) -9999.0) -9999.0))
     (define wp-y : Flonum (if (and (pair? raw-wp) (real? (cdr raw-wp))) (safe-real (cdr raw-wp) -9999.0) -9999.0))
     (define cancel-ids : (Listof Integer)
       (reverse
        (for/fold ([acc : (Listof Integer) '()])
                  ([b (in-list ally-bldgs)]
                   #:when (hash? b))
          (define bid (bldg-entity-id b))
          (define prog (max 0.0 (min 1.0 (safe-real (dyn-hash-ref b 'build-progress 1.0) 1.0))))
          (define bx (safe-real (dyn-hash-ref b 'x 9999.0) 9999.0))
          (define by (safe-real (dyn-hash-ref b 'y 9999.0) 9999.0))
          (define is-pylon? : Boolean (is-pylon-bldg? b))
          (define is-plug-type? : Boolean (or is-pylon? (is-shield-battery-bldg? b)))
          (define explicitly-tagged? : Boolean
            (and (> bid 0) (not (not (memv bid tagged-plug-ids)))))
          (define protected-wall-or-opening-pylon? : Boolean
            (and is-pylon?
                 (not explicitly-tagged?)
                 (or (<= ally-pylon-cnt 1)
                     (< frame 1344)
                     (and has-wp? (<= (dist2d bx by wp-x wp-y) 2.6)))))
          (define door-cancel-r : Flonum (if is-pylon? 1.6 2.2))
          (define on-door-or-tagged? : Boolean
            (or explicitly-tagged?
                (and (not protected-wall-or-opening-pylon?)
                     (<= (dist2d bx by door-x door-y) door-cancel-r))))
          (cond
            [(and is-plug-type?
                  on-door-or-tagged?
                  (< prog SC2-BUILD-COMPLETE-PROGRESS)
                  (> bid 0)
                  (not (eq? (dyn-hash-ref b 'keep-finish? #f) #t)))
             (define low-hp? (bldg-construction-low-hp? b prog 0.35))
             (define near-complete? (and (not keep-all-finish?) (>= prog 0.88)))
             (if (or threat-cleared? low-hp? near-complete?)
                 (cons bid acc)
                 acc)]
            [else acc]))))

     ;; Determine whether we need to place a new emergency doorway Pylon or Shield Battery
     (define in-frame-window? : Boolean
       (or (<= frame 8064)
           (eq? (dyn-hash-ref sanitized-obs 'allow-late-emergency-walloff? #f) #t)))
     (define has-probe-near? : Boolean
       (for/or : Boolean ([u (in-list ally-units)])
         (and (hash? u)
              (or (eq? (dyn-symbol (dyn-hash-ref u 'type 'unknown) 'unknown) 'probe)
                  (= (safe-exact-int (dyn-hash-ref u 'unit-type 0) 0) 84))
              (let ([ux (safe-real (dyn-hash-ref u 'x 9999.0) 9999.0)]
                    [uy (safe-real (dyn-hash-ref u 'y 9999.0) 9999.0)])
                (or (<= (dist2d ux uy door-x door-y) 26.0)
                    (<= (dist2d ux uy base-x base-y) 26.0))))))
     (define threat-kind : Symbol
       (cond
         [(and (> shades-breaching-cnt 0) (not door-plugged-by-unit?))
          'adept-shade]
         [(and (>= lings-near-cnt 4) (not door-plugged-by-unit?))
          'speedling-rush]
         [(and (>= adepts-near-cnt 2) (not door-plugged-by-unit?))
          'adept-breach]
         [else 'none]))
     (define can-place-now? : Boolean
       (and (not (eq? threat-kind 'none))
            (null? cancel-ids)
            (not door-covered-by-bldg?)
            in-frame-window?
            (>= mins 100.0)
            has-probe-near?))
     (define cyber-ready? : Boolean
       (and can-place-now?
            (for/or : Boolean ([b (in-list ally-bldgs)])
              (and (is-cyber-core-bldg? b)
                   (>= (safe-real (dyn-hash-ref b 'build-progress 1.0) 1.0)
                       SC2-BUILD-COMPLETE-PROGRESS)))))
     (define door-powered? : Boolean
       (and cyber-ready?
            (for/or : Boolean ([b (in-list ally-bldgs)])
              (and (is-pylon-bldg? b)
                   (>= (safe-real (dyn-hash-ref b 'build-progress 1.0) 1.0)
                       SC2-BUILD-COMPLETE-PROGRESS)
                   (<= (dist2d door-x door-y
                               (safe-real (dyn-hash-ref b 'x 9999.0) 9999.0)
                               (safe-real (dyn-hash-ref b 'y 9999.0) 9999.0))
                       6.5)))))
     (define prefer-pylon? : Boolean
       (eq? (dyn-hash-ref sanitized-obs 'prefer-pylon-walloff? #f) #t))
     (define chosen-structure : Symbol
       (cond
         [(not can-place-now?) 'none]
         [(and cyber-ready? door-powered? (not prefer-pylon?)) 'shield-battery]
         [else 'pylon]))

     (EmergencyWalloffAssessment threat-kind
                                 door-x
                                 door-y
                                 door-plugged-by-unit?
                                 door-covered-by-bldg?
                                 chosen-structure
                                 shades-near-cnt
                                 lings-near-cnt
                                 cancel-ids)]))

;; Wire-ready planner emitting emergency doorway `(build shield-battery|pylon door-x door-y)`
;; and `(cancel-building bid)` (`314`, 75% refund = `25M` net) actions for Protoss.
(: plan-protoss-emergency-walloff-and-cancel (-> Any (Listof (Listof Any))))
(define (plan-protoss-emergency-walloff-and-cancel obs)
  (define a (assess-protoss-emergency-walloff obs))
  (define cancel-cmds : (Listof (Listof Any))
    (for/list : (Listof (Listof Any)) ([bid (in-list (EmergencyWalloffAssessment-cancel-building-ids a))])
      (list 'cancel-building bid)))
  (define build-sym (EmergencyWalloffAssessment-chosen-structure a))
  (cond
    [(pair? cancel-cmds) cancel-cmds]
    [(not (eq? build-sym 'none))
     (list (list 'build build-sym
                 (EmergencyWalloffAssessment-door-x a)
                 (EmergencyWalloffAssessment-door-y a)))]
    [else '()]))

;; =============================================================================
;; 6. Pro Offensive Natural Expansion-Block + Auto-Cancel (`25M` PvZ / `31.25M` TvP)
;; =============================================================================

;; Bounded early-game helper (`0:45-1:45` = frames `1008..2352`) for a forward scouting worker:
;;   - `PvZ`: drops `pylon` (`100M`, spare floor `125M` default) on empty enemy natural pad.
;;   - `TvP`: drops `engineering-bay` (`125M`, spare floor `150M` default) on empty enemy natural pad.
;;   - Auto-cancels (`cancel-building`, ability `314`, 75% refund = `25M`/`31.25M` net) whenever
;;     the in-progress block drops `< 35%` HP OR reaches `>= 85%` build progress.
(: plan-pro-offensive-expansion-block (-> Any (Listof (Listof Any))))
(define (plan-pro-offensive-expansion-block obs)
  (define sanitized-obs : Any (if (hash? obs) obs (hash)))
  (cond
    [(eq? (dyn-hash-ref sanitized-obs 'enabled? #t) #f) '()]
    [else
     (define frame (safe-exact-int (dyn-hash-ref sanitized-obs 'frame 0) 0))
     (define mins (safe-real (dyn-hash-ref sanitized-obs 'minerals 0.0) 0.0))
     (define race (dyn-symbol (dyn-hash-ref sanitized-obs 'our-race
                                            (dyn-hash-ref sanitized-obs 'race 'Unknown))
                              'Unknown))
     (define enemy-race (dyn-symbol (dyn-hash-ref sanitized-obs 'enemy-race 'Unknown) 'Unknown))
     (define base-x (safe-real (dyn-hash-ref sanitized-obs 'base-x SC2-DEFAULT-HOME-BASE-X) 32.0))
     (define base-y (safe-real (dyn-hash-ref sanitized-obs 'base-y SC2-DEFAULT-HOME-BASE-Y) 32.0))
     (define default-eb (default-reflected-enemy-xy sanitized-obs base-x base-y))
     (define enemy-x (safe-real (dyn-hash-ref sanitized-obs 'enemy-x (car default-eb)) (car default-eb)))
     (define enemy-y (safe-real (dyn-hash-ref sanitized-obs 'enemy-y (cdr default-eb)) (cdr default-eb)))
     (define default-enemy-nat
       (symmetric-directed-offset enemy-x enemy-y base-x base-y 22.627416997969522 0.0))
     (define enemy-nat-x
       (safe-real (dyn-hash-ref sanitized-obs 'enemy-natural-x (car default-enemy-nat))
                  (car default-enemy-nat)))
     (define enemy-nat-y
       (safe-real (dyn-hash-ref sanitized-obs 'enemy-natural-y (cdr default-enemy-nat))
                  (cdr default-enemy-nat)))
     (define ally-bldgs (dyn-list (dyn-hash-ref sanitized-obs 'ally-buildings '())))
     (define enemy-bldgs (dyn-list (dyn-hash-ref sanitized-obs 'enemy-buildings '())))
     (define ally-units (dyn-list (dyn-hash-ref sanitized-obs 'ally-units '())))

     ;; 1. Auto-cancel any in-progress forward Pylon / Engineering Bay on the enemy natural
     ;;    at `< 35%` HP or `>= 85%` build progress (`75%` refund = `25M` PvZ / `31.25M` TvP net).
     ;;    Runs up to frame `4500` so a late `1:40` drop still cleanly cancels.
     (define cancel-cmds : (Listof (Listof Any))
       (if (> frame 4500)
           '()
           (reverse
            (for/fold ([acc : (Listof (Listof Any)) '()])
                      ([b (in-list ally-bldgs)]
                       #:when (hash? b))
              (define bid (bldg-entity-id b))
              (define prog (max 0.0 (min 1.0 (safe-real (dyn-hash-ref b 'build-progress 1.0) 1.0))))
              (define bx (safe-real (dyn-hash-ref b 'x base-x) base-x))
              (define by (safe-real (dyn-hash-ref b 'y base-y) base-y))
              (define is-block-type? (or (is-pylon-bldg? b) (is-ebay-bldg? b)))
              (define on-enemy-nat?
                (and (<= (dist2d bx by enemy-nat-x enemy-nat-y) 7.5)
                     (> (dist2d bx by base-x base-y) 40.0)))
              (if (and is-block-type?
                       on-enemy-nat?
                       (< prog SC2-BUILD-COMPLETE-PROGRESS)
                       (> bid 0)
                       (not (eq? (dyn-hash-ref b 'keep-finish? #f) #t))
                       (or (bldg-construction-low-hp? b prog 0.35)
                           (>= prog 0.85)))
                  (cons (list 'cancel-building bid) acc)
                  acc)))))

     ;; 2. Bounded placement window (`0:45-1:45` = frames `1008..2352`) for `PvZ` / `TvP`
     (define-values (block-sym scout-sym default-min-mins)
       (cond
         [(and (memq race '(Protoss protoss PROTOSS))
               (memq enemy-race '(Zerg zerg ZERG)))
          (values 'pylon 'probe 125.0)]
         [(and (memq race '(Terran terran TERRAN))
               (memq enemy-race '(Protoss protoss PROTOSS)))
          (values 'engineering-bay 'scv 150.0)]
         [else (values 'none 'none 9999.0)]))
     (define min-mins-req
       (safe-real (dyn-hash-ref sanitized-obs 'min-block-minerals default-min-mins)
                  default-min-mins))
     (define under-attack? (eq? (dyn-hash-ref sanitized-obs 'under-attack? #f) #t))
     ;; Loop 85 (Gap A): Suppress enemy-natural block Pylon/EBay whenever an enemy Hatchery/TH
     ;; already exists at the natural (or >= 2 confirmed bases) OR early-pool/rush pressure is active!
     (define early-pool-or-rush? : Boolean
       (or (eq? (dyn-hash-ref sanitized-obs 'enemy-early-pool? #f) #t)
           (>= (safe-real (dyn-hash-ref sanitized-obs 'rush-prob 0.0) 0.0) 0.55)
           (>= (safe-exact-int (dyn-hash-ref sanitized-obs 'enemy-confirmed-bases 0) 0) 2)))
     (define pro-enemy-th-cnt : Nonnegative-Integer
       (for/sum : Nonnegative-Integer ([b (in-list enemy-bldgs)])
         (if (and (hash? b)
                  (not (not (memq (dyn-symbol (dyn-hash-ref b 'type 'unknown) 'unknown)
                                  '(hatchery lair hive nexus command-center orbital-command planetary-fortress)))))
             1
             0)))
     (define in-window? (and (>= frame 1008) (<= frame 2352)))
     (define enemy-nat-empty? : Boolean
       (and (< pro-enemy-th-cnt 2)
            (not (for/or : Boolean ([b (in-list ally-bldgs)])
                   (and (hash? b)
                        (<= (dist2d enemy-nat-x enemy-nat-y
                                    (safe-real (dyn-hash-ref b 'x 9999.0) 9999.0)
                                    (safe-real (dyn-hash-ref b 'y 9999.0) 9999.0))
                            6.5))))
            (not (for/or : Boolean ([b (in-list enemy-bldgs)])
                   (and (hash? b)
                        (let ([is-th? (not (not (memq (dyn-symbol (dyn-hash-ref b 'type 'unknown) 'unknown)
                                                      '(hatchery lair hive nexus command-center orbital-command planetary-fortress))))])
                          (<= (dist2d enemy-nat-x enemy-nat-y
                                      (safe-real (dyn-hash-ref b 'x 9999.0) 9999.0)
                                      (safe-real (dyn-hash-ref b 'y 9999.0) 9999.0))
                              (if is-th? 12.0 6.5))))))))
     (define scout-worker-at-nat? : Boolean
       (and (not (eq? scout-sym 'none))
            (for/or : Boolean ([u (in-list ally-units)])
              (and (hash? u)
                   (let ([ut (dyn-symbol (dyn-hash-ref u 'type 'unknown) 'unknown)]
                         [uid (safe-exact-int (dyn-hash-ref u 'unit-type 0) 0)])
                     (or (eq? ut scout-sym)
                         (and (eq? scout-sym 'probe) (= uid 84))
                         (and (eq? scout-sym 'scv) (= uid 45))))
                   (<= (dist2d enemy-nat-x enemy-nat-y
                               (safe-real (dyn-hash-ref u 'x 9999.0) 9999.0)
                               (safe-real (dyn-hash-ref u 'y 9999.0) 9999.0))
                       14.0)))))
     (cond
       [(pair? cancel-cmds) cancel-cmds]
       [(and (not (eq? block-sym 'none))
             in-window?
             (not under-attack?)
             (not early-pool-or-rush?)
             (>= mins min-mins-req)
             enemy-nat-empty?
             scout-worker-at-nat?)
        (list (list 'build block-sym enemy-nat-x enemy-nat-y))]
       [else '()])]))
