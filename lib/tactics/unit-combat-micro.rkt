#lang racket/base

;; =============================================================================
;; `lib/tactics/unit-combat-micro.rkt`
;; Layer 4 Pure Per-Unit Combat Engagement & Micro Execution Kernel
;;
;; Layer Purity (strict downward DAG + sibling Layer 4 ONLY):
;;   - Layer 0 / common / constants: `../sc2-common.rkt`, `../sc2-geometry.rkt`,
;;     `../sc2-game-constants.rkt`
;;   - Layer 1 perception: `../perception/frame-perception.rkt`
;;   - Sibling Layer 4 tactics: `concave-positioning.rkt`, `order-ledger.rkt`,
;;     `unit-mode-micro.rkt`, `pro-spellcaster-micro.rkt`, `staging-groups.rkt`
;;   - ZERO imports of Layer 2 (`priority-macro-brain.rkt`, `econ/*`, `plan/*`),
;;     Layer 3 (`operation-controller.rkt`, `sc2-combat-eval.rkt`),
;;     Layer 1.5 (`opponent-world-model.rkt`), Layer 5 (`human-cortex.rkt`),
;;     or `bot-runtime.rkt`!
;;
;; Encapsulates:
;;   - Explicit-parameter `combat-micro-ctx` carrying Layer 1 `FramePerception`
;;     snapshot, pre-classified threat lists, unit/spell dwell tables, and pure
;;     territory/pathing/emit callbacks.
;;   - Engagement & rally execution (`l34-emit-engage-or-rally!`, cohesive kite,
;;     front-to-back concave, caster rear-leash, and spell target finders).
;;   - Full per-unit combat micro kernel (`run-unit-combat-micro!`): Corruptor/
;;     Viking dive-commit volleys, light-harass counter-wave split, Anti-Phoenix/
;;     Anti-Mutalisk mineral-line anchors, Tank-behind-Hellbat role layering,
;;     Oracle/Banshee/DT/Reaper/Hellion/Adept/Stalker/Marine/Marauder/Ghost/
;;     Siege-Tank/Thor/Viking/Liberator/Widow-Mine/BC/Lurker/Ravager/Viper/
;;     Infestor/HT/Sentry/Void-Ray/Phoenix/Zergling/Zealot micro handlers.
;; =============================================================================

(require racket/list
         racket/math
         racket/flonum
         racket/fixnum
         racket/set
         racket/string
         racket/performance-hint
         (only-in "../sc2-common.rkt"
                  dist2d
                  safe-finite-real
                  safe-nonneg-int
                  safe-tile-coord)
         (only-in "../sc2-geometry.rkt"
                  quantize-cell-2.5)
         "../sc2-game-constants.rkt"
         "../perception/frame-perception.rkt"
         "concave-positioning.rkt"
         (only-in "order-ledger.rkt"
                  order-ledger-unit-in-attack-swing?
                  compute-kite-vector)
         (only-in "unit-mode-micro.rkt"
                  THOR-MODE-DWELL-FRAMES
                  plan-siege-tank-targets
                  select-widow-mine-cluster-target
                  thor-morph-safe?
                  unit-mode-directive-unit-tag
                  unit-mode-directive->sexp)
         (only-in "pro-spellcaster-micro.rkt"
                  shadow-stride-researched?
                  spell-claims-oracle-beam-start
                  spell-claims-stalker-blink-ready-frame
                  spell-claims-cyclone-lock-on-ready-frame
                  spell-claims-unit-claims
                  unit-claim-ability
                  unit-claim-caster-tag
                  unit-claim-target-tag
                  unit-claim-expires-frame)
         (only-in "staging-groups.rkt"
                  pick-safe-fallback-point)
         (only-in "zerg-burrow-micro.rkt"
                  plan-burrowed-baneling-landmine-micro))

(provide
 (struct-out combat-micro-ctx)
 make-combat-micro-ctx
 run-unit-combat-micro!
 compute-local-outnumbered-disengage-pt
 should-fire-ready-shot-before-disengage?
 compute-enemy-siege-standoff-clearance-pt
 compute-in-range-wounded-focus-bonus
 select-in-range-wounded-focus-target
 compute-stalker-outranged-siege-blink-pt
 l34-emit-engage-or-rally!
 l34-emit-caster-rear-leash!
 l34-ranged-squad-clumped?
 l34-cohesive-stalker-kite-pt
 l34-wm-best-cluster-enemy
 l34-viper-find-consume-bldg
 l34-viper-find-air-clump
 l34-viper-find-cloud-tgt
 l34-viper-find-abduct-tgt
 l34-infestor-find-fungal-tgt
 l34-ht-find-storm-tgt
 l34-ht-find-feedback-tgt)

;; =============================================================================
;; Explicit Layer-4 Combat Micro Context Struct
;; =============================================================================

(struct combat-micro-ctx
  (fp
   obs
   frame
   live-obs?
   live-tactics-obs?
   live-upgrades-tracked?
   researched-upgs
   effects
   ally-units
   ally-bldgs
   combat-units
   enemy-units
   enemy-bldgs
   engagement-enemies
   base-x
   base-y
   nat-x
   nat-y
   third-x
   third-y
   enemy-x
   enemy-y
   enemy-exp-x
   enemy-exp-y
   our-z-early
   prelim-army-cx
   prelim-army-cy
   ground-army-cx
   ground-army-cy
   live-combat-supply
   live-owned-townhalls
   local-val-ratio
   posture
   suppress-attack?
   fog-belief-suppress?
   eff-wave-commit?
   siege-line-hold?
   can-break-siege-line?
   have-heavy-or-siege-breaker?
   under-tactics-base-attack?
   enemy-within-14-of-th?
   skip-build-order?
   ally-has-stealth?
   any-ally-baneling?
   endgame-hunt-active?
   l58-staging-active?
   bo-contain-active?
   bo-fork-active?
   bo-prepos-active?
   bo-sx
   bo-sy
   fbo-px
   fbo-py
   bo-rally-override?
   bo-rally-tx
   bo-rally-ty
   fbo-rally-tx
   fbo-rally-ty
   ally-siege-supporters
   enemy-air-or-colossus
   enemy-massive-air-or-colossus
   enemy-mutalisks
   enemy-pf-list
   enemy-sieged-tanks-near
   tbrain-unit-actions
   oledger
   disruptor-handled-tags
   wave3-handled-tags
   wave3-marauder-target-tags
   wave3-thor-morphed-tags
   snipe-locked-tags
   splash-evading-tags
   oracle-cast-tags
   queen-cast-tags
   ravager-cast-tags
   l34-sc
   splash-st
   splash-bc-jump-ht
   splash-bc-yamato-ht
   splash-lib-dwell-ht
   splash-mode-dwell-ht
   splash-tank-dwell-ht
   splash-thor-dwell-ht
   splash-vik-dwell-ht
   splash-wm-dwell-ht
   spell-claims-rt
   cd-table
   door-state
   endgame-sweep-state
   rush-defense-state
   owm-believed-sup
   owm-cap-air-cnt
   owm-known-unit-counts
   owm-locust?
   emit!
   emit-preserved!
   allow-action?!
   enemy-near-territory?
   point-in-owned-territory?
   point-territory-margin
   wing-point-pathable?
   solo-harass-exempt-unit?
   prep-enemy-descriptors
   select-target-from-prepped
   [ground-eng-enemy-recs-cache #:mutable]
   [caster-leash-x #:mutable]
   [caster-leash-y #:mutable]
   [fcaster-leash-x #:mutable]
   [fcaster-leash-y #:mutable]
   [fnat-x #:mutable]
   [fnat-y #:mutable])
  #:transparent)

(define (make-combat-micro-ctx
         #:fp [fp #f]
         #:obs [obs (hasheq)]
         #:frame [frame 0]
         #:live-obs? [live-obs? #f]
         #:live-tactics-obs? [live-tactics-obs? #f]
         #:live-upgrades-tracked? [live-upgrades-tracked? #f]
         #:researched-upgs [researched-upgs '()]
         #:effects [effects '()]
         #:ally-units [ally-units '()]
         #:ally-bldgs [ally-bldgs '()]
         #:combat-units [combat-units '()]
         #:enemy-units [enemy-units '()]
         #:enemy-bldgs [enemy-bldgs '()]
         #:engagement-enemies [engagement-enemies '()]
         #:base-x [base-x 32.0]
         #:base-y [base-y 32.0]
         #:nat-x [nat-x 48.0]
         #:nat-y [nat-y 48.0]
         #:third-x [third-x 64.0]
         #:third-y [third-y 48.0]
         #:enemy-x [enemy-x 140.0]
         #:enemy-y [enemy-y 140.0]
         #:enemy-exp-x [enemy-exp-x 124.0]
         #:enemy-exp-y [enemy-exp-y 124.0]
         #:our-z-early [our-z-early 10.0]
         #:prelim-army-cx [prelim-army-cx 32.0]
         #:prelim-army-cy [prelim-army-cy 32.0]
         #:ground-army-cx [ground-army-cx 32.0]
         #:ground-army-cy [ground-army-cy 32.0]
         #:live-combat-supply [live-combat-supply 0.0]
         #:live-owned-townhalls [live-owned-townhalls 0]
         #:local-val-ratio [local-val-ratio 1.0]
         #:posture [posture 'attack]
         #:suppress-attack? [suppress-attack? #f]
         #:fog-belief-suppress? [fog-belief-suppress? #f]
         #:eff-wave-commit? [eff-wave-commit? #t]
         #:siege-line-hold? [siege-line-hold? #f]
         #:can-break-siege-line? [can-break-siege-line? #t]
         #:have-heavy-or-siege-breaker? [have-heavy-or-siege-breaker? #t]
         #:under-tactics-base-attack? [under-tactics-base-attack? #f]
         #:enemy-within-14-of-th? [enemy-within-14-of-th? #f]
         #:skip-build-order? [skip-build-order? #f]
         #:ally-has-stealth? [ally-has-stealth? #f]
         #:any-ally-baneling? [any-ally-baneling? #f]
         #:endgame-hunt-active? [endgame-hunt-active? #f]
         #:l58-staging-active? [l58-staging-active? #f]
         #:bo-contain-active? [bo-contain-active? #f]
         #:bo-fork-active? [bo-fork-active? #f]
         #:bo-prepos-active? [bo-prepos-active? #f]
         #:bo-sx [bo-sx #f]
         #:bo-sy [bo-sy #f]
         #:fbo-px [fbo-px 0.0]
         #:fbo-py [fbo-py 0.0]
         #:bo-rally-override? [bo-rally-override? #f]
         #:bo-rally-tx [bo-rally-tx #f]
         #:bo-rally-ty [bo-rally-ty #f]
         #:fbo-rally-tx [fbo-rally-tx 0.0]
         #:fbo-rally-ty [fbo-rally-ty 0.0]
         #:ally-siege-supporters [ally-siege-supporters '()]
         #:enemy-air-or-colossus [enemy-air-or-colossus '()]
         #:enemy-massive-air-or-colossus [enemy-massive-air-or-colossus '()]
         #:enemy-mutalisks [enemy-mutalisks '()]
         #:enemy-pf-list [enemy-pf-list '()]
         #:enemy-sieged-tanks-near [enemy-sieged-tanks-near '()]
         #:tbrain-unit-actions [tbrain-unit-actions (hasheqv)]
         #:oledger [oledger #f]
         #:disruptor-handled-tags [disruptor-handled-tags (mutable-seteqv)]
         #:wave3-handled-tags [wave3-handled-tags (mutable-seteqv)]
         #:wave3-marauder-target-tags [wave3-marauder-target-tags (mutable-seteqv)]
         #:wave3-thor-morphed-tags [wave3-thor-morphed-tags (mutable-seteqv)]
         #:snipe-locked-tags [snipe-locked-tags (mutable-seteqv)]
         #:splash-evading-tags [splash-evading-tags (mutable-seteqv)]
         #:oracle-cast-tags [oracle-cast-tags (mutable-seteqv)]
         #:queen-cast-tags [queen-cast-tags (mutable-seteqv)]
         #:ravager-cast-tags [ravager-cast-tags (mutable-seteqv)]
         #:l34-sc [l34-sc (make-hasheq)]
         #:splash-st [splash-st (make-hasheq)]
         #:splash-bc-jump-ht [splash-bc-jump-ht (make-hasheqv)]
         #:splash-bc-yamato-ht [splash-bc-yamato-ht (make-hasheqv)]
         #:splash-lib-dwell-ht [splash-lib-dwell-ht (make-hasheqv)]
         #:splash-mode-dwell-ht [splash-mode-dwell-ht (make-hasheqv)]
         #:splash-tank-dwell-ht [splash-tank-dwell-ht (make-hasheqv)]
         #:splash-thor-dwell-ht [splash-thor-dwell-ht (make-hasheqv)]
         #:splash-vik-dwell-ht [splash-vik-dwell-ht (make-hasheqv)]
         #:splash-wm-dwell-ht [splash-wm-dwell-ht (make-hasheqv)]
         #:spell-claims-rt [spell-claims-rt #f]
         #:cd-table [cd-table #f]
         #:door-state [door-state #f]
         #:endgame-sweep-state [endgame-sweep-state #f]
         #:rush-defense-state [rush-defense-state #f]
         #:owm-believed-sup [owm-believed-sup 0]
         #:owm-cap-air-cnt [owm-cap-air-cnt 0]
         #:owm-known-unit-counts [owm-known-unit-counts #f]
         #:owm-locust? [owm-locust? #f]
         #:emit! [emit! (lambda (_act) (void))]
         #:emit-preserved! [emit-preserved! (lambda (_act) (void))]
         #:allow-action?! [allow-action?! (lambda (_k _f _cd) #t)]
         #:enemy-near-territory? [enemy-near-territory? (lambda (_e _ex _ey) #f)]
         #:point-in-owned-territory? [point-in-owned-territory? (lambda (_x _y) #f)]
         #:point-territory-margin [point-territory-margin (lambda (_x _y #:air? [_air? #f]) 0.0)]
         #:wing-point-pathable? [wing-point-pathable? (lambda (_x _y) #t)]
         #:solo-harass-exempt-unit? [solo-harass-exempt-unit? (lambda (_u) #f)]
         #:prep-enemy-descriptors
         [prep-enemy-descriptors
          (lambda (eus _inc [_cm 'none] [_lc? #f]) eus)]
         #:select-target-from-prepped
         [select-target-from-prepped
          (lambda (ux uy prepped [_attacker-type 'marine] [_ally-has-stealth? #f])
            (if (pair? prepped)
                (let* ([fux (exact->inexact ux)]
                       [fuy (exact->inexact uy)]
                       [best (argmin (lambda (e)
                                       (if (hash? e)
                                           (fast-dist2d fux fuy
                                                        (exact->inexact (hash-ref e 'x 9999.0))
                                                        (exact->inexact (hash-ref e 'y 9999.0)))
                                           +inf.0))
                                     prepped)])
                  (values best (and best #t)))
                (values #f #f)))])
  (combat-micro-ctx
   fp obs frame live-obs? live-tactics-obs? live-upgrades-tracked?
   researched-upgs effects ally-units ally-bldgs combat-units enemy-units
   enemy-bldgs engagement-enemies base-x base-y nat-x nat-y third-x third-y
   enemy-x enemy-y enemy-exp-x enemy-exp-y our-z-early prelim-army-cx
   prelim-army-cy ground-army-cx ground-army-cy live-combat-supply
   live-owned-townhalls local-val-ratio posture suppress-attack?
   fog-belief-suppress? eff-wave-commit? siege-line-hold?
   can-break-siege-line? have-heavy-or-siege-breaker?
   under-tactics-base-attack? enemy-within-14-of-th? skip-build-order?
   ally-has-stealth? any-ally-baneling? endgame-hunt-active? l58-staging-active?
   bo-contain-active? bo-fork-active? bo-prepos-active? bo-sx bo-sy
   fbo-px fbo-py bo-rally-override? bo-rally-tx bo-rally-ty fbo-rally-tx
   fbo-rally-ty ally-siege-supporters enemy-air-or-colossus
   enemy-massive-air-or-colossus enemy-mutalisks enemy-pf-list
   enemy-sieged-tanks-near tbrain-unit-actions oledger disruptor-handled-tags
   wave3-handled-tags wave3-marauder-target-tags wave3-thor-morphed-tags
   snipe-locked-tags splash-evading-tags oracle-cast-tags queen-cast-tags
   ravager-cast-tags l34-sc splash-st splash-bc-jump-ht splash-bc-yamato-ht
   splash-lib-dwell-ht splash-mode-dwell-ht splash-tank-dwell-ht
   splash-thor-dwell-ht splash-vik-dwell-ht splash-wm-dwell-ht
   spell-claims-rt cd-table door-state endgame-sweep-state
   rush-defense-state owm-believed-sup owm-cap-air-cnt owm-known-unit-counts owm-locust?
   emit! emit-preserved! allow-action?! enemy-near-territory?
   point-in-owned-territory? point-territory-margin wing-point-pathable?
   solo-harass-exempt-unit? prep-enemy-descriptors select-target-from-prepped
   #f base-x base-y (exact->inexact base-x) (exact->inexact base-y)
   (exact->inexact nat-x) (exact->inexact nat-y)))

;; =============================================================================
;; Pure Leaf Unit/Math Caches & Constants (Zero Layer 2/3/5 Dependencies)
;; =============================================================================

(define UCM-MISSING (string->uninterned-symbol "ucm-missing"))
(define safe-coord safe-tile-coord)

(define-inline (unit-type-sym u)
  (cond
    [(hash? u)
     (define raw (hash-ref u 'type 'unknown))
     (cond
       [(symbol? raw) raw]
       [(string? raw) (string->symbol (string-downcase raw))]
       [else 'unknown])]
    [(symbol? u) u]
    [(string? u) (string->symbol (string-downcase u))]
    [else 'unknown]))

(define RES-COST-50-CACHE (make-hasheq))
(define ORDER-PROT-CACHE (make-hasheqv))
(define CAN-ATK-AIR-CACHE (make-hasheq))
(define CAN-ATK-GND-CACHE (make-hasheq))
(define UNIT-FLYING-SYM-CACHE (make-hasheq))
(define CANON-STRUCT-CACHE (make-hasheq))
(define CANON-UNIT-CACHE (make-hasheq))
(define UNIT-COMBAT-STATS-CACHE (make-hasheq))

(define (fast-res-cost-50 sym)
  (or (hash-ref RES-COST-50-CACHE sym #f)
      (let ([c (+ (sc2-min-cost sym 50) (sc2-gas-cost sym 0))])
        (hash-set! RES-COST-50-CACHE sym c)
        c)))

(define (fast-order-protection-class ab-id)
  (if (or (not (exact-integer? ab-id)) (<= ab-id 0))
      'idle
      (let ([v (hash-ref ORDER-PROT-CACHE ab-id #f)])
        (or v
            (let ([c (or (sc2-order-protection-class ab-id)
                         (cond
                           [(= ab-id 2324) 'channel]
                           [(or (= ab-id 1764) (= ab-id 349) (= ab-id 1825)) 'cast-walk]
                           [else #f]))])
              (hash-set! ORDER-PROT-CACHE ab-id c)
              c)))))

(define (fast-can-attack-air? sym)
  (let ([v (hash-ref CAN-ATK-AIR-CACHE sym 'miss)])
    (if (eq? v 'miss)
        (let ([c (sc2-unit-can-attack-air? sym)])
          (hash-set! CAN-ATK-AIR-CACHE sym c)
          c)
        v)))

(define (fast-can-attack-ground? sym)
  (let ([v (hash-ref CAN-ATK-GND-CACHE sym 'miss)])
    (if (eq? v 'miss)
        (let ([c (sc2-unit-can-attack-ground? sym)])
          (hash-set! CAN-ATK-GND-CACHE sym c)
          c)
        v)))

(define (fast-unit-is-flying-sym? sym)
  (let ([v (hash-ref UNIT-FLYING-SYM-CACHE sym 'miss)])
    (if (eq? v 'miss)
        (let ([c (sc2-unit-is-flying-sym? sym)])
          (hash-set! UNIT-FLYING-SYM-CACHE sym c)
          c)
        v)))

(define (fast-canonical-structure-sym sym)
  (if (symbol? sym)
      (let ([v (hash-ref CANON-STRUCT-CACHE sym #f)])
        (or v
            (let ([c (sc2-canonical-structure-sym sym)])
              (hash-set! CANON-STRUCT-CACHE sym c)
              c)))
      'unknown))

(define (fast-canonical-unit-sym sym)
  (if (symbol? sym)
      (let ([v (hash-ref CANON-UNIT-CACHE sym #f)])
        (or v
            (let ([c (sc2-canonical-unit-sym sym)])
              (hash-set! CANON-UNIT-CACHE sym c)
              c)))
      'unknown))

(define (fast-unit-combat-stats sym)
  (let ([v (hash-ref UNIT-COMBAT-STATS-CACHE sym #f)])
    (or v
        (let ([c (sc2-unit-combat-stats sym)])
          (hash-set! UNIT-COMBAT-STATS-CACHE sym c)
          c))))

(define (unit-total-hp-and-shield u [default-hp SC2-DRONE-MAX-HP])
  (if (not (eq? (hash-ref u 'hull-hp UCM-MISSING) UCM-MISSING))
      (hash-ref u 'hp default-hp)
      (+ (hash-ref u 'hp default-hp)
         (hash-ref u 'shield 0))))

(define (fast-dist2d x1 y1 x2 y2)
  (if (and (real? x1) (= (- x1 x1) 0)
           (real? y1) (= (- y1 y1) 0)
           (real? x2) (= (- x2 x2) 0)
           (real? y2) (= (- y2 y2) 0))
      (let ([dx (- (exact->inexact x2) (exact->inexact x1))]
            [dy (- (exact->inexact y2) (exact->inexact y1))])
        (sqrt (+ (* dx dx) (* dy dy))))
      (dist2d x1 y1 x2 y2)))

(define (pooled-hasheq! scratch key)
  (let ([ht (hash-ref scratch key #f)])
    (if (hash? ht)
        (begin (hash-clear! ht) ht)
        (let ([nht (make-hasheq)])
          (hash-set! scratch key nht)
          nht))))

(define (pooled-hasheqv! scratch key)
  (let ([ht (hash-ref scratch key #f)])
    (if (hash? ht)
        (begin (hash-clear! ht) ht)
        (let ([nht (make-hasheqv)])
          (hash-set! scratch key nht)
          nht))))

(define VIKING-TETHER-TARGET-SYMS
  '(tempest colossus carrier void-ray voidray brood-lord broodlord))

(define VIKING-SCREEN-AA-SYMS
  '(stalker hydralisk marine archon queen photon-cannon missile-turret spore-crawler))

(define RUNTIME-LOCUST-SET
  (hasheq 'locust #t 'locust-mp #t 'locustmp #t 'locust-flying #t 'locust-mp-flying #t
          'locust-precursor #t 'locustmpprecursor #t))
(define RUNTIME-LOCUST-FLYING-SET
  (hasheq 'locust-flying #t 'locust-mp-flying #t))
(define RUNTIME-SWARM-HOST-AIR-INTERCEPT-SET
  (hasheq 'mutalisk #t 'phoenix #t 'void-ray #t 'voidray #t 'banshee #t
          'liberator #t 'liberator-ag #t 'viking #t 'viking-fighter #t 'corruptor #t))
(define RUNTIME-SWARM-HOST-SET
  (hasheq 'swarm-host #t 'swarm-host-mp #t 'swarm-host-burrowed #t 'swarm-host-burrowed-mp #t))
(define RUNTIME-STATIC-DEFENSE-SET
  (hasheq 'spine-crawler #t 'photon-cannon #t 'bunker #t 'planetary-fortress #t))
(define RUNTIME-SHORT-BIO-SET
  (hasheq 'marine #t 'marauder #t 'zergling #t 'roach #t 'hydralisk #t
          'zealot #t 'stalker #t 'adept #t))

(define UCM-FREE-SUMMON-SET
  (hasheq 'locust #t 'locust-mp #t 'locustmp #t 'locust-flying #t 'locust-precursor #t
          'locustmpprecursor #t 'broodling #t 'broodling-escort #t 'auto-turret #t
          'autoturret #t 'changeling #t 'changeling-zealot #t 'changeling-marine #t
          'changeling-marine-shield #t 'changeling-zergling #t 'changeling-zergling-wings #t
          'oracle-stasis-trap #t 'stasis-ward #t 'force-field #t 'mule #t
          'larva #t 'egg #t 'cocoon #t 'baneling-cocoon #t 'ravager-cocoon #t
          'lurker-egg #t 'brood-lord-cocoon #t 'overlord-cocoon #t))

(define (free-summon-unit-sym? sym)
  (hash-has-key? UCM-FREE-SUMMON-SET sym))

(define COMBAT-UNIT-EXCLUDED-SYM-CACHE
  (let ([ht (make-hasheq)])
    (for ([s (in-list '(drone probe scv overlord overseer queen larva egg cocoon mule observer
                        overlord-cocoon transport-overlord-cocoon baneling-cocoon ravager-cocoon
                        brood-lord-cocoon lurker-egg lurker-mp-egg
                        creep-tumor creep-tumor-burrowed creep-tumor-queen
                        warp-prism warp-prism-phasing observer-siege-mode overseer-siege-mode
                        medivac overlord-transport
                        interceptor auto-turret point-defense-drone raven-repair-drone
                        adept-phase-shift disruptor-phased
                        changeling changeling-zealot changeling-marine changeling-marine-shield
                        changeling-zergling changeling-zergling-wings
                        kd8-charge parasitic-bomb-dummy oracle-stasis-trap stasis-ward
                        force-field broodling-escort))])
      (hash-set! ht s #t))
    ht))

(define (combat-unit-excluded-sym? t)
  (let ([v (hash-ref COMBAT-UNIT-EXCLUDED-SYM-CACHE t 'miss)])
    (if (eq? v 'miss)
        (let ([c (sc2-non-combat-or-summon-sym? t)])
          (hash-set! COMBAT-UNIT-EXCLUDED-SYM-CACHE t c)
          c)
        v)))

(define (combat-unit-record? u)
  (and (hash? u)
       (let ([t (unit-type-sym u)])
         (and (not (combat-unit-excluded-sym? t))
              (not (eq? (hash-ref u 'is-hallucination #f) #t))
              (not (eq? (hash-ref u 'hallucination #f) #t))
              (not (eq? (hash-ref u 'hallucination? #f) #t))))))

(define (unit-medivac-loaded? u)
  (and (hash? u)
       (or (pair? (hash-ref u 'passengers '()))
           (> (safe-nonneg-int (hash-ref u 'cargo-space-taken 0) 0) 0))))

(define (l34-safe-coord-dist2 x1 y1 x2 y2)
  (if (and (flonum? x1) (flonum? y1) (flonum? x2) (flonum? y2)
           (fl= (fl- x1 x1) 0.0) (fl= (fl- y1 y1) 0.0)
           (fl= (fl- x2 x2) 0.0) (fl= (fl- y2 y2) 0.0))
      (let ([dx (fl- x1 x2)] [dy (fl- y1 y2)])
        (fl+ (fl* dx dx) (fl* dy dy)))
      (if (and (real? x1) (= (- x1 x1) 0)
               (real? y1) (= (- y1 y1) 0)
               (real? x2) (= (- x2 x2) 0)
               (real? y2) (= (- y2 y2) 0))
          (let ([dx (fl- (exact->inexact x1) (exact->inexact x2))]
                [dy (fl- (exact->inexact y1) (exact->inexact y2))])
            (fl+ (fl* dx dx) (fl* dy dy)))
          (let ([d (dist2d x1 y1 x2 y2)])
            (* d d)))))

(define (l34-within-r2? x1 y1 x2 y2 r2 r)
  (if (and (flonum? x1) (flonum? y1) (flonum? x2) (flonum? y2)
           (fl= (fl- x1 x1) 0.0) (fl= (fl- y1 y1) 0.0)
           (fl= (fl- x2 x2) 0.0) (fl= (fl- y2 y2) 0.0))
      (let ([dx (fl- x1 x2)] [dy (fl- y1 y2)])
        (fl<= (fl+ (fl* dx dx) (fl* dy dy)) r2))
      (if (and (real? x1) (= (- x1 x1) 0)
               (real? y1) (= (- y1 y1) 0)
               (real? x2) (= (- x2 x2) 0)
               (real? y2) (= (- y2 y2) 0))
          (let ([dx (fl- (exact->inexact x1) (exact->inexact x2))]
                [dy (fl- (exact->inexact y1) (exact->inexact y2))])
            (fl<= (fl+ (fl* dx dx) (fl* dy dy)) r2))
          (<= (dist2d x1 y1 x2 y2) r))))

(define (l34-no-local-enemy-pf? pf-list ux uy [r 14.0])
  (or (not (pair? pf-list))
      (let ([r2 (fl* r r)])
        (not (for/or ([pf (in-list pf-list)])
               (and (hash? pf)
                    (l34-within-r2? ux uy (hash-ref pf 'x 9999.0) (hash-ref pf 'y 9999.0) r2 r)))))))

(define (l34-quantize-cell-2.5 ctx v fallback)
  (quantize-cell-2.5 v (if (real? fallback) fallback 32.5) (combat-micro-ctx-live-tactics-obs? ctx)))

(define (l34-has-upgrade? ctx upg-sym)
  (or (not (combat-micro-ctx-live-upgrades-tracked? ctx))
      (and (memq upg-sym (combat-micro-ctx-researched-upgs ctx)) #t)))

(define-inline (l34-emit! ctx act)
  ((combat-micro-ctx-emit! ctx) act))

(define-inline (l34-emit-preserved! ctx act)
  ((combat-micro-ctx-emit-preserved! ctx) act))

(define-inline (l34-fast-enemy-near-territory? ctx e ex ey)
  ((combat-micro-ctx-enemy-near-territory? ctx) e ex ey))

(define-inline (l34-point-in-owned-territory? ctx x y)
  ((combat-micro-ctx-point-in-owned-territory? ctx) x y))

(define (l34-point-territory-margin ctx x y #:air? [air? #f])
  ((combat-micro-ctx-point-territory-margin ctx) x y #:air? air?))

(define-inline (l34-wing-point-pathable? ctx x y)
  ((combat-micro-ctx-wing-point-pathable? ctx) x y))

(define-inline (l34-solo-harass-exempt-unit? ctx u)
  ((combat-micro-ctx-solo-harass-exempt-unit? ctx) u))

(define (l34-nearest-enemy-th ctx fux fuy [max-r 22.0])
  (define fp (combat-micro-ctx-fp ctx))
  (define eths (if (frame-perception? fp)
                   (frame-perception-enemy-ths fp)
                   (or (combat-micro-ctx-enemy-bldgs ctx) '())))
  (for/fold ([best #f] [bd (exact->inexact max-r)] #:result best) ([eb (in-list eths)])
    (if (and (hash? eb)
             (or (frame-perception? fp)
                 (memq (fast-canonical-structure-sym (unit-type-sym eb))
                       '(command-center orbital-command planetary-fortress hatchery lair hive nexus)))
             (real? (hash-ref eb 'x #f)) (real? (hash-ref eb 'y #f)))
        (let ([d (fast-dist2d fux fuy
                              (exact->inexact (hash-ref eb 'x 9999.0))
                              (exact->inexact (hash-ref eb 'y 9999.0)))])
          (if (fl<= d bd) (values eb d) (values best bd)))
        (values best bd))))

(define (l34-th-backside-fog-xy ctx fux fuy thx thy [push-dist 5.8])
  (define obs0 (combat-micro-ctx-obs ctx))
  (define mps (if (hash? obs0) (hash-ref obs0 'mineral-patches '()) '()))
  (define-values (mc msx msy)
    (for/fold ([c 0] [sx 0.0] [sy 0.0]) ([m (in-list (if (list? mps) mps '()))])
      (if (and (hash? m) (real? (hash-ref m 'x #f)) (real? (hash-ref m 'y #f)))
          (let ([mx (exact->inexact (hash-ref m 'x 0.0))]
                [my (exact->inexact (hash-ref m 'y 0.0))])
            (if (fl<= (fast-dist2d thx thy mx my) 10.5)
                (values (add1 c) (fl+ sx mx) (fl+ sy my))
                (values c sx sy)))
          (values c sx sy))))
  (if (>= mc 2)
      (let ([mcx (fl/ msx (exact->inexact mc))] [mcy (fl/ msy (exact->inexact mc))])
        (values (safe-coord (fl+ (fl* 0.72 mcx) (fl* 0.28 thx)) thx)
                (safe-coord (fl+ (fl* 0.72 mcy) (fl* 0.28 thy)) thy)))
      (let* ([d-u (fast-dist2d fux fuy thx thy)]
             [vx (if (fl> d-u 2.5) (fl- thx fux) (fl- thx (exact->inexact (combat-micro-ctx-base-x ctx))))]
             [vy (if (fl> d-u 2.5) (fl- thy fuy) (fl- thy (exact->inexact (combat-micro-ctx-base-y ctx))))]
             [vl (flmax 0.1 (flsqrt (fl+ (fl* vx vx) (fl* vy vy))))])
        (values (safe-coord (fl+ thx (fl* (exact->inexact push-dist) (fl/ vx vl))) thx)
                (safe-coord (fl+ thy (fl* (exact->inexact push-dist) (fl/ vy vl))) thy)))))

;; =============================================================================
;; Engagement, Concave, Kite & Spell-Target Helpers
;; =============================================================================

(define (l34-get-ground-eng-enemy-recs ctx)
  (or (combat-micro-ctx-ground-eng-enemy-recs-cache ctx)
      (let ([res (for/list ([e (in-list (combat-micro-ctx-engagement-enemies ctx))]
                            #:when (not (fast-unit-is-flying-sym? (unit-type-sym e))))
                   (vector e (hash-ref e 'x #f) (hash-ref e 'y #f)))])
        (set-combat-micro-ctx-ground-eng-enemy-recs-cache! ctx res)
        res)))
(define (l34-any-ally-siege-near? ctx ex ey ux uy)
  (define ally-siege-supporters (combat-micro-ctx-ally-siege-supporters ctx))
  (let loop ([rem ally-siege-supporters])
    (and (pair? rem)
         (let ([tk (car rem)])
           (or (l34-within-r2? ex ey (hash-ref tk 'x ux) (hash-ref tk 'y uy) 240.25 15.5)
               (loop (cdr rem)))))))
(define (l34-find-pf-holding-off ctx etype ex ey ux uy)
  (define enemy-pf-list (combat-micro-ctx-enemy-pf-list ctx))
  (let loop ([rem enemy-pf-list])
    (and (pair? rem)
         (let ([eb (car rem)])
           (if (or (eq? etype 'planetary-fortress)
                   (l34-within-r2? ex ey (hash-ref eb 'x 9999.0) (hash-ref eb 'y 9999.0) 110.25 10.5)
                   (l34-within-r2? ux uy (hash-ref eb 'x 9999.0) (hash-ref eb 'y 9999.0) 110.25 10.5))
               eb
               (loop (cdr rem)))))))
(define (l34-find-sieged-tank-holding-off ctx ex ey ux uy)
  (define enemy-sieged-tanks-near (combat-micro-ctx-enemy-sieged-tanks-near ctx))
  (let loop ([rem enemy-sieged-tanks-near])
    (and (pair? rem)
         (let ([st (car rem)])
           (if (or (l34-within-r2? ex ey (hash-ref st 'x 9999.0) (hash-ref st 'y 9999.0) 196.0 14.0)
                   (l34-within-r2? ux uy (hash-ref st 'x 9999.0) (hash-ref st 'y 9999.0) 240.25 15.5))
               st
               (loop (cdr rem)))))))
(define (l34-find-nearest-sieged-tank ctx ux uy)
  (define enemy-sieged-tanks-near (combat-micro-ctx-enemy-sieged-tanks-near ctx))
  (let loop ([rem enemy-sieged-tanks-near])
    (and (pair? rem)
         (let ([st (car rem)])
           (if (l34-within-r2? ux uy (hash-ref st 'x 9999.0) (hash-ref st 'y 9999.0) 240.25 15.5)
               st
               (loop (cdr rem)))))))
(define (l34-emit-caster-rear-leash! ctx uid ux uy)
  (define fcaster-leash-x (combat-micro-ctx-fcaster-leash-x ctx))
  (define fcaster-leash-y (combat-micro-ctx-fcaster-leash-y ctx))
  (define caster-leash-x (combat-micro-ctx-caster-leash-x ctx))
  (define caster-leash-y (combat-micro-ctx-caster-leash-y ctx))
  (when (not (l34-within-r2? ux uy fcaster-leash-x fcaster-leash-y 4.84 2.2))
    (l34-emit! ctx (list 'move uid caster-leash-x caster-leash-y))))
;; Loop 76 P2: Cached O(1) check whether friendly ranged squad (>= 4 units) is tightly clumped
;; (< 2.5t lateral span along perpendicular axis) so on-cooldown Stalkers spread into a U-concave!
(define (l34-ranged-squad-clumped? ctx pos-ctx)
  (and pos-ctx
       (let* ([sc (combat-micro-ctx-l34-sc ctx)]
              [cached (and (hash? sc) (hash-ref sc 'l76-ranged-clumped? 'miss))])
         (if (not (eq? cached 'miss))
             cached
             (let* ([pux (combat-pos-ctx-perp-ux pos-ctx)]
                    [puy (combat-pos-ctx-perp-uy pos-ctx)]
                    [res
                     (let-values ([(cnt lo hi)
                                   (for/fold ([cnt 0] [lo +inf.0] [hi -inf.0])
                                             ([au (in-list (or (combat-micro-ctx-combat-units ctx) '()))]
                                              #:when (and (hash? au)
                                                          (real? (hash-ref au 'x #f))
                                                          (real? (hash-ref au 'y #f))))
                                     (define st (fast-unit-combat-stats (unit-type-sym au)))
                                     (define wr (if (hash? st)
                                                    (flmax (exact->inexact (hash-ref st 'ground-range 0.0))
                                                           (exact->inexact (hash-ref st 'air-range 0.0)))
                                                    0.0))
                                     (if (fl> wr 2.0)
                                         (let* ([ax (exact->inexact (hash-ref au 'x 0.0))]
                                                [ay (exact->inexact (hash-ref au 'y 0.0))]
                                                [lat (fl+ (fl* ax pux) (fl* ay puy))])
                                           (values (add1 cnt) (flmin lo lat) (flmax hi lat)))
                                         (values cnt lo hi)))])
                       (and (>= cnt 4)
                            (fl< (fl- hi lo) 2.5)))])
               (when (hash? sc) (hash-set! sc 'l76-ranged-clumped? res))
               res)))))

;; Loop 76 P3 (A4): Squad-cohesive Stalker kite vector blending 0.65 * away-from-enemy-centroid
;; + 0.35 * wall-avoiding lateral tangent (clamped inside [8.0, map-w - 8.0] x [8.0, map-h - 8.0])
;; so kiting Stalkers hold one cohesive arc instead of splintering or corner-trapping (`p03`/`b04`).
(define (l34-cohesive-stalker-kite-pt ctx ux uy ex ey step-dist)
  (define sc (combat-micro-ctx-l34-sc ctx))
  (define pos-ctx (and (hash? sc) (hash-ref sc 'l58-pos-ctx #f)))
  (define obs (combat-micro-ctx-obs ctx))
  (define map-w (exact->inexact (if (hash? obs) (hash-ref obs 'map-width 160.0) 160.0)))
  (define map-h (exact->inexact (if (hash? obs) (hash-ref obs 'map-height 160.0) 160.0)))
  (define fux (exact->inexact ux))
  (define fuy (exact->inexact uy))
  (define ecx (if (and pos-ctx (> (combat-pos-ctx-enemy-cnt pos-ctx) 0))
                  (combat-pos-ctx-enemy-cx pos-ctx)
                  (exact->inexact ex)))
  (define ecy (if (and pos-ctx (> (combat-pos-ctx-enemy-cnt pos-ctx) 0))
                  (combat-pos-ctx-enemy-cy pos-ctx)
                  (exact->inexact ey)))
  (define adx (fl- fux ecx))
  (define ady (fl- fuy ecy))
  (define ad (flsqrt (fl+ (fl* adx adx) (fl* ady ady))))
  (define-values (awx awy)
    (if (fl> ad 0.1)
        (values (fl/ adx ad) (fl/ ady ad))
        (let* ([dx2 (fl- fux (exact->inexact ex))]
               [dy2 (fl- fuy (exact->inexact ey))]
               [d2 (flmax 0.1 (flsqrt (fl+ (fl* dx2 dx2) (fl* dy2 dy2))))])
          (values (fl/ dx2 d2) (fl/ dy2 d2)))))
  (define p1x (fl- 0.0 awy))
  (define p1y awx)
  (define to-cx (fl- (fl* 0.5 map-w) fux))
  (define to-cy (fl- (fl* 0.5 map-h) fuy))
  (define-values (tx ty)
    (if (fl>= (fl+ (fl* p1x to-cx) (fl* p1y to-cy)) 0.0)
        (values p1x p1y)
        (values (fl- 0.0 p1x) (fl- 0.0 p1y))))
  (define near-wall?
    (or (fl< fux 14.0) (fl> fux (fl- map-w 14.0))
        (fl< fuy 14.0) (fl> fuy (fl- map-h 14.0))))
  (define w-away (if near-wall? 0.35 0.65))
  (define w-tang (if near-wall? 0.65 0.35))
  (define bx (fl+ (fl* w-away awx) (fl* w-tang tx)))
  (define by (fl+ (fl* w-away awy) (fl* w-tang ty)))
  (define bd (flmax 0.1 (flsqrt (fl+ (fl* bx bx) (fl* by by)))))
  (define fstep (exact->inexact step-dist))
  (define kx (flmax 8.0 (flmin (fl- map-w 8.0) (fl+ fux (fl* fstep (fl/ bx bd))))))
  (define ky (flmax 8.0 (flmin (fl- map-h 8.0) (fl+ fuy (fl* fstep (fl/ by bd))))))
  (values kx ky))

;; =============================================================================
;; Local Mobile Outnumbered Peel-Back Vector (Zero Home/Siege Death Spiral)
;; =============================================================================

(define UCM-STRUCT-SYM-CACHE (make-hasheq))
(define UCM-TOTAL-COMBAT-VAL-CACHE (make-hasheq))

(define (fast-is-structure-sym? sym)
  (if (not (symbol? sym))
      #f
      (let ([v (hash-ref UCM-STRUCT-SYM-CACHE sym 'miss)])
        (if (eq? v 'miss)
            (let ([c (and (sc2-unit-attr-has-any? sym SC2-UNIT-ATTR-STRUCTURE) #t)])
              (hash-set! UCM-STRUCT-SYM-CACHE sym c)
              c)
            v))))

(define (fast-total-unit-res-val sym)
  (or (hash-ref UCM-TOTAL-COMBAT-VAL-CACHE sym #f)
      (let* ([p (sc2-unit-total-cost-pair sym '(50 . 0))]
             [m (exact->inexact (max 0 (car p)))]
             [g (exact->inexact (max 0 (cdr p)))]
             [v (flmax 25.0 (fl+ m (fl* 1.5 g)))])
        (hash-set! UCM-TOTAL-COMBAT-VAL-CACHE sym v)
        v)))

(define DISENGAGE-IMMOBILE-OR-NONCOMBAT-SET
  (hasheq
   'siege-tank-sieged #t 'liberator-ag #t
   'lurker-burrowed #t 'lurker-mp-burrowed #t 'widow-mine-burrowed #t
   'medivac #t 'warp-prism #t 'warp-prism-phasing #t
   'observer #t 'observer-siege-mode #t
   'overseer #t 'overseer-siege-mode #t
   'queen #t 'queen-burrowed #t
   'broodling #t 'broodling-escort #t
   'locust #t 'locust-mp #t 'locustmp #t 'locust-flying #t 'locust-mp-flying #t
   'locust-precursor #t 'locustmpprecursor #t
   'adept-phase-shift #t 'disruptor-phased #t
   'drone #t 'drone-burrowed #t 'probe #t 'scv #t 'mule #t
   'overlord #t 'overlord-cocoon #t 'overlord-transport #t 'transport-overlord-cocoon #t
   'larva #t 'egg #t 'cocoon #t 'baneling-cocoon #t 'ravager-cocoon #t
   'lurker-egg #t 'lurker-mp-egg #t 'brood-lord-cocoon #t
   'swarm-host-burrowed #t 'swarm-host-burrowed-mp #t
   'infestor-burrowed #t 'roach-burrowed #t 'baneling-burrowed #t
   'zergling-burrowed #t 'ultralisk-burrowed #t
   'changeling #t 'changeling-zealot #t 'changeling-marine #t
   'changeling-marine-shield #t 'changeling-zergling #t 'changeling-zergling-wings #t
   'auto-turret #t 'autoturret #t 'point-defense-drone #t 'raven-repair-drone #t
   'oracle-stasis-trap #t 'stasis-ward #t 'force-field #t 'interceptor #t
   'kd8-charge #t 'creep-tumor #t 'creep-tumor-burrowed #t 'creep-tumor-queen #t))

(define DISENGAGE-SIEGE-ANCHOR-SET
  (hasheq
   'siege-tank-sieged #t 'lurker-burrowed #t 'lurker-mp-burrowed #t
   'liberator-ag #t 'planetary-fortress #t 'photon-cannon #t
   'spine-crawler #t 'bunker #t))

(define DISENGAGE-ENEMY-EXCLUDED-SET
  (hasheq
   'scv #t 'probe #t 'drone #t 'drone-burrowed #t 'mule #t
   'overlord #t 'overlord-cocoon #t 'overlord-transport #t 'transport-overlord-cocoon #t
   'overseer #t 'overseer-siege-mode #t 'observer #t 'observer-siege-mode #t
   'medivac #t 'warp-prism #t 'warp-prism-phasing #t 'raven #t
   'larva #t 'egg #t 'cocoon #t 'baneling-cocoon #t 'ravager-cocoon #t
   'lurker-egg #t 'lurker-mp-egg #t 'brood-lord-cocoon #t
   'adept-phase-shift #t 'disruptor-phased #t 'interceptor #t
   'broodling #t 'broodling-escort #t
   'locust #t 'locust-mp #t 'locustmp #t 'locust-flying #t 'locust-mp-flying #t
   'locust-precursor #t 'locustmpprecursor #t
   'changeling #t 'changeling-zealot #t 'changeling-marine #t
   'changeling-marine-shield #t 'changeling-zergling #t 'changeling-zergling-wings #t
   'auto-turret #t 'autoturret #t 'point-defense-drone #t 'raven-repair-drone #t
   'oracle-stasis-trap #t 'stasis-ward #t 'force-field #t 'kd8-charge #t
   'creep-tumor #t 'creep-tumor-burrowed #t 'creep-tumor-queen #t))

(define (disengage-ehp-scale u)
  (define raw-hp (hash-ref u 'hp (hash-ref u 'health #f)))
  (define raw-mhp (hash-ref u 'max-hp (hash-ref u 'health-max #f)))
  (if (and (real? raw-hp) (real? raw-mhp) (> raw-mhp 0))
      (let* ([sh (exact->inexact (max 0.0 (safe-finite-real (hash-ref u 'shields (hash-ref u 'shield 0.0)) 0.0)))]
             [msh (exact->inexact (max sh (safe-finite-real (hash-ref u 'max-shields (hash-ref u 'max-shield (hash-ref u 'shield-max 0.0))) 0.0)))]
             [cur (flmax 0.0 (fl+ (exact->inexact raw-hp) sh))]
             [tot (flmax 1.0 (fl+ (exact->inexact raw-mhp) msh))]
             [rat (flmin 1.0 (fl/ cur tot))])
        (fl+ 0.50 (fl* 0.50 rat)))
      1.0))

(define (disengage-tag-in-set? s uid)
  (and s
       (exact-integer? uid)
       (> uid 0)
       (cond
         [(generic-set? s) (set-member? s uid)]
         [(hash? s) (hash-has-key? s uid)]
         [else #f])))

(define (disengage-siege-anchor-sym? u raw-sym csym)
  (define s-canon (fast-canonical-structure-sym raw-sym))
  (or (hash-has-key? DISENGAGE-SIEGE-ANCHOR-SET raw-sym)
      (hash-has-key? DISENGAGE-SIEGE-ANCHOR-SET csym)
      (hash-has-key? DISENGAGE-SIEGE-ANCHOR-SET s-canon)
      (and (eq? csym 'siege-tank) (eq? (hash-ref u 'sieged #f) #t))
      (and (memq csym '(lurker lurker-mp))
           (or (eq? (hash-ref u 'burrowed #f) #t)
               (eq? (hash-ref u 'is-burrowed #f) #t)))))

(define (disengage-siege-anchor-val u raw-sym csym)
  (define s-canon (fast-canonical-structure-sym raw-sym))
  (define scale (disengage-ehp-scale u))
  (define base
    (cond
      [(or (eq? raw-sym 'planetary-fortress) (eq? s-canon 'planetary-fortress)) 1000.0]
      [(or (eq? raw-sym 'bunker) (eq? s-canon 'bunker))
       (let ([cspace (exact->inexact (safe-nonneg-int (hash-ref u 'cargo-space-taken 0) 0))])
         (fl+ 320.0 (fl* 50.0 cspace)))]
      [(or (eq? raw-sym 'photon-cannon) (eq? s-canon 'photon-cannon)) 250.0]
      [(or (eq? raw-sym 'spine-crawler) (eq? s-canon 'spine-crawler)) 220.0]
      [else (fl* 1.35 (fast-total-unit-res-val raw-sym))]))
  (fl* scale base))

(define (disengage-armed-enemy-record? e)
  (and (hash? e)
       (real? (hash-ref e 'x #f))
       (real? (hash-ref e 'y #f))
       (not (eq? (hash-ref e 'snapshot? #f) #t))
       (eqv? (hash-ref e 'display-type 1) 1)
       (not (eq? (hash-ref e 'hallucination #f) #t))
       (not (eq? (hash-ref e 'is-hallucination #f) #t))
       (not (eq? (hash-ref e 'hallucination? #f) #t))
       (not (eq? (hash-ref e 'structure? #f) #t))
       (let* ([raw-sym (unit-type-sym e)]
              [csym (fast-canonical-unit-sym raw-sym)])
         (and (not (eq? raw-sym 'unknown))
              (not (hash-has-key? DISENGAGE-ENEMY-EXCLUDED-SET raw-sym))
              (not (hash-has-key? DISENGAGE-ENEMY-EXCLUDED-SET csym))
              (not (fast-is-structure-sym? raw-sym))
              (not (fast-is-structure-sym? csym))
              (or (memq csym '(high-templar infestor viper disruptor swarm-host
                               carrier baneling widow-mine widow-mine-burrowed
                               lurker lurker-burrowed sentry))
                  (let ([est (or (fast-unit-combat-stats raw-sym)
                                 (fast-unit-combat-stats csym))])
                    (and (hash? est)
                         (or (> (hash-ref est 'ground-dps 0.0) 0.0)
                             (> (hash-ref est 'air-dps 0.0) 0.0)))))))))

(define (compute-local-outnumbered-disengage-pt
         ux uy local-allies local-enemies anchor-x anchor-y
         #:owned-th-pts [owned-th-pts '()]
         #:home-guard-radius [home-r 28.0]
         #:outnumbered-ratio [ratio-cap 0.68]
         #:min-enemy-val [min-eval 350.0]
         #:step-dist [step-d 9.5]
         #:unit [unit-rec #f]
         #:ally-buildings [ally-buildings '()]
         #:defending-home? [defending-home? #f]
         #:reserved-tags [reserved-tags #f]
         #:reserved-punish-tags [reserved-punish-tags #f]
         #:map-width [map-w 200.0]
         #:map-height [map-h 200.0])
  (define fux (safe-finite-real ux 0.0))
  (define fuy (safe-finite-real uy 0.0))
  (define fanx (safe-finite-real anchor-x fux))
  (define fany (safe-finite-real anchor-y fuy))
  (define fhome-r (flmax 0.0 (safe-finite-real home-r 28.0))) ; physics: 28t own-territory defense perimeter
  (define fratio-cap (flmax 0.05 (safe-finite-real ratio-cap 0.68))) ; pro-data: 0.68x local outnumbered peel-back cap
  (define fmin-eval (flmax 1.0 (safe-finite-real min-eval 350.0))) ; pro-data: 350 resource minimum armed clash threat
  (define fstep-d (flmax 1.0 (safe-finite-real step-d 9.5))) ; pro-data: >=8t pro disengage pullback threshold + 1.5t margin
  (define fmap-w (flmax 32.0 (safe-finite-real map-w 200.0)))
  (define fmap-h (flmax 32.0 (safe-finite-real map-h 200.0)))
  (define clash-r 22.0) ; pro-data: 22t local clash force radius
  (define clash-r2 (fl* clash-r clash-r))
  (define siege-cover-r 15.0) ; physics: 15t friendly siege/static-D cover radius
  (define siege-cover-r2 (fl* siege-cover-r siege-cover-r))
  (define siege-parity-cap 0.88) ; pro-data: 0.88x combined local parity with siege anchor

  ;; Hard Negative Guard (a): within <= 28.0t of ANY owned Town Hall or defending home / breach
  (define near-owned-th?
    (or defending-home?
        (for/or ([tp (in-list (if (list? owned-th-pts) owned-th-pts '()))])
          (cond
            [(and (pair? tp) (real? (car tp)) (real? (cdr tp)))
             (fl<= (fast-dist2d fux fuy (exact->inexact (car tp)) (exact->inexact (cdr tp)))
                   fhome-r)]
            [(and (hash? tp) (real? (hash-ref tp 'x #f)) (real? (hash-ref tp 'y #f)))
             (fl<= (fast-dist2d fux fuy
                                (exact->inexact (hash-ref tp 'x 9999.0))
                                (exact->inexact (hash-ref tp 'y 9999.0)))
                   fhome-r)]
            [else #f]))))

  ;; Infer unit record at (ux, uy) when caller passes positional arguments only
  (define self-u
    (cond
      [(hash? unit-rec) unit-rec]
      [(list? local-allies)
       (for/first ([au (in-list local-allies)]
                   #:when (and (hash? au)
                               (real? (hash-ref au 'x #f))
                               (real? (hash-ref au 'y #f))
                               (fl<= (fast-dist2d fux fuy
                                                  (exact->inexact (hash-ref au 'x 9999.0))
                                                  (exact->inexact (hash-ref au 'y 9999.0)))
                                     0.05)))
         au)]
      [else #f]))

  ;; Hard Negative Guard (b): immobile, sieged, burrowed, non-combat, or reserved harass/punish
  (define immobile-or-exempt?
    (and (hash? self-u)
         (let* ([uid (hash-ref self-u 'id (hash-ref self-u 'tag -1))]
                [raw-sym (unit-type-sym self-u)]
                [csym (fast-canonical-unit-sym raw-sym)])
           (or (disengage-tag-in-set? reserved-tags uid)
               (disengage-tag-in-set? reserved-punish-tags uid)
               (hash-has-key? DISENGAGE-IMMOBILE-OR-NONCOMBAT-SET raw-sym)
               (hash-has-key? DISENGAGE-IMMOBILE-OR-NONCOMBAT-SET csym)
               (eq? (hash-ref self-u 'sieged #f) #t)
               (eq? (hash-ref self-u 'burrowed #f) #t)
               (eq? (hash-ref self-u 'is-burrowed #f) #t)
               (eq? (hash-ref self-u 'structure? #f) #t)
               (fast-is-structure-sym? raw-sym)))))

  (cond
    [(or (not (real? ux)) (not (real? uy))
         (not (real? anchor-x)) (not (real? anchor-y))
         near-owned-th?
         immobile-or-exempt?)
     #f]
    [else
     (define-values (local-enemy-val ewx ewy)
       (for/fold ([ev 0.0] [wx 0.0] [wy 0.0])
                 ([e (in-list (if (list? local-enemies) local-enemies '()))]
                  #:when (disengage-armed-enemy-record? e))
         (define ex0 (exact->inexact (hash-ref e 'x 9999.0)))
         (define ey0 (exact->inexact (hash-ref e 'y 9999.0)))
         (define dx (fl- fux ex0))
         (define dy (fl- fuy ey0))
         (if (fl<= (fl+ (fl* dx dx) (fl* dy dy)) clash-r2)
             (let ([v (fl* (disengage-ehp-scale e)
                           (fast-total-unit-res-val (unit-type-sym e)))])
               (values (fl+ ev v) (fl+ wx (fl* v ex0)) (fl+ wy (fl* v ey0))))
             (values ev wx wy))))
     (cond
       [(fl< local-enemy-val fmin-eval) #f]
       [else
        (define seen-ally-ids (make-hasheqv))
        (define mobile-ally-val 0.0)
        (define siege-anchor-22t-val 0.0)
        (define siege-anchor-15t? #f)
        (define (accum-ally! a)
          (when (and (hash? a)
                     (real? (hash-ref a 'x #f))
                     (real? (hash-ref a 'y #f))
                     (not (eq? (hash-ref a 'snapshot? #f) #t))
                     (eqv? (hash-ref a 'display-type 1) 1)
                     (not (eq? (hash-ref a 'hallucination #f) #t))
                     (not (eq? (hash-ref a 'is-hallucination #f) #t))
                     (not (eq? (hash-ref a 'hallucination? #f) #t))
                     (>= (safe-finite-real (hash-ref a 'build-progress 1.0) 1.0) 0.99))
            (define aid (hash-ref a 'id (hash-ref a 'tag 0)))
            (unless (and (exact-integer? aid) (> aid 0) (hash-has-key? seen-ally-ids aid))
              (when (and (exact-integer? aid) (> aid 0))
                (hash-set! seen-ally-ids aid #t))
              (define ax0 (exact->inexact (hash-ref a 'x 9999.0)))
              (define ay0 (exact->inexact (hash-ref a 'y 9999.0)))
              (define dx (fl- fux ax0))
              (define dy (fl- fuy ay0))
              (define d2 (fl+ (fl* dx dx) (fl* dy dy)))
              (when (fl<= d2 clash-r2)
                (define raw-sym (unit-type-sym a))
                (define csym (fast-canonical-unit-sym raw-sym))
                (cond
                  [(disengage-siege-anchor-sym? a raw-sym csym)
                   (when (fl<= d2 siege-cover-r2)
                     (set! siege-anchor-15t? #t))
                   (set! siege-anchor-22t-val
                         (fl+ siege-anchor-22t-val
                              (disengage-siege-anchor-val a raw-sym csym)))]
                  [(and (not (eq? raw-sym 'unknown))
                        (not (hash-has-key? DISENGAGE-IMMOBILE-OR-NONCOMBAT-SET raw-sym))
                        (not (hash-has-key? DISENGAGE-IMMOBILE-OR-NONCOMBAT-SET csym))
                        (not (eq? (hash-ref a 'structure? #f) #t))
                        (not (fast-is-structure-sym? raw-sym)))
                   (set! mobile-ally-val
                         (fl+ mobile-ally-val
                              (fl* (disengage-ehp-scale a)
                                   (fast-total-unit-res-val raw-sym))))])))))
        (for ([a (in-list (if (list? local-allies) local-allies '()))]) (accum-ally! a))
        (for ([b (in-list (if (list? ally-buildings) ally-buildings '()))]) (accum-ally! b))
        ;; Hard Negative Guard (c): friendly sieged/burrowed/static-D anchor within <= 15.0t
        ;; brings combined local 22.0t EHP/value to >= 0.88x of local enemy value!
        (cond
          [(and siege-anchor-15t?
                (fl>= (fl+ mobile-ally-val siege-anchor-22t-val)
                      (fl* siege-parity-cap local-enemy-val)))
           #f]
          [(fl>= mobile-ally-val (fl* fratio-cap local-enemy-val))
           #f]
          [else
           (define ecx (fl/ ewx local-enemy-val))
           (define ecy (fl/ ewy local-enemy-val))
           (define adx (fl- fux ecx))
           (define ady (fl- fuy ecy))
           (define ad (flsqrt (fl+ (fl* adx adx) (fl* ady ady))))
           (define ndx (fl- fanx fux))
           (define ndy (fl- fany fuy))
           (define nd (flsqrt (fl+ (fl* ndx ndx) (fl* ndy ndy))))
           (define-values (awx awy)
             (cond
               [(fl> ad 1e-4) (values (fl/ adx ad) (fl/ ady ad))]
               [(fl> nd 1e-4) (values (fl/ ndx nd) (fl/ ndy nd))]
               [else (values -1.0 0.0)]))
           (define-values (anx any)
             (if (fl> nd 1e-4)
                 (values (fl/ ndx nd) (fl/ ndy nd))
                 (values awx awy)))
           (define bx (fl+ (fl* 0.65 awx) (fl* 0.35 anx)))
           (define by (fl+ (fl* 0.65 awy) (fl* 0.35 any)))
           (define bn (flsqrt (fl+ (fl* bx bx) (fl* by by))))
           (define-values (ux-dir uy-dir)
             (if (fl> bn 1e-4)
                 (values (fl/ bx bn) (fl/ by bn))
                 (values awx awy)))
           (define lo-b 4.0)
           (define hi-x (flmax 8.0 (fl- fmap-w lo-b)))
           (define hi-y (flmax 8.0 (fl- fmap-h lo-b)))
           (define dx (flmax lo-b (flmin hi-x (fl+ fux (fl* fstep-d ux-dir)))))
           (define dy (flmax lo-b (flmin hi-y (fl+ fuy (fl* fstep-d uy-dir)))))
           (cons dx dy)])])]))

(define STUTTER-DISENGAGE-EXEMPT-SET
  (hasheq
   'baneling #t 'baneling-burrowed #t 'baneling-cocoon #t
   'medivac #t 'warp-prism #t 'warp-prism-phasing #t
   'observer #t 'observer-siege-mode #t
   'overseer #t 'overseer-siege-mode #t
   'raven #t 'viper #t 'infestor #t 'infestor-burrowed #t
   'queen #t 'queen-burrowed #t
   'scv #t 'probe #t 'drone #t 'drone-burrowed #t 'mule #t
   'overlord #t 'overlord-cocoon #t 'overlord-transport #t 'transport-overlord-cocoon #t
   'larva #t 'egg #t 'cocoon #t 'disruptor #t 'disruptor-phased #t
   'adept-phase-shift #t 'changeling #t))

(define SIEGE-STANDOFF-SUPPORT-EXEMPT-SET
  (hasheq
   'raven #t 'viper #t 'infestor #t 'infestor-burrowed #t
   'high-templar #t 'sentry #t 'disruptor #t 'disruptor-phased #t))

(define (enemy-siege-standoff-range e u-fly?)
  (and (hash? e)
       (real? (hash-ref e 'x #f))
       (real? (hash-ref e 'y #f))
       (not (eq? (hash-ref e 'snapshot? #f) #t))
       (eqv? (hash-ref e 'display-type 1) 1) ; physics: visible live unit display-type=1
       (not (eq? (hash-ref e 'hallucination #f) #t))
       (not (eq? (hash-ref e 'is-hallucination #f) #t))
       (not (eq? (hash-ref e 'hallucination? #f) #t))
       (let* ([raw-sym (unit-type-sym e)]
              [csym (fast-canonical-unit-sym raw-sym)])
         (cond
           [(eq? csym 'tempest)
            14.0] ; physics: Tempest 14.0t air/cliff shell range
           [u-fly?
            #f]
           [(or (eq? raw-sym 'siege-tank-sieged)
                (and (eq? csym 'siege-tank) (eq? (hash-ref e 'sieged #f) #t)))
            13.0] ; physics: Sieged Tank 13.0t shell range
           [(eq? csym 'colossus)
            9.0] ; physics: Colossus Extended Thermal Lance 9.0t sweep range
           [(or (memq raw-sym '(lurker-burrowed lurker-mp-burrowed))
                (and (memq csym '(lurker lurker-mp))
                     (or (eq? (hash-ref e 'burrowed #f) #t)
                         (eq? (hash-ref e 'is-burrowed #f) #t))))
            9.0] ; physics: Burrowed Lurker 9.0t spine range
           [else #f]))))

(define (stutter-candidate-match-score
         raw-u-sym u-csym u-fly? u-can-gnd? u-can-air?
         fux fuy fwcd furng pursuer-spd-floor e)
  (and (disengage-armed-enemy-record? e)
       (let ([cv (hash-ref e 'cloak #f)])
         (not (or (eqv? cv 1) (eq? cv 'cloaked)))) ; physics: cloak=1 undetected enemy cannot be targeted
       (let* ([raw-esym (unit-type-sym e)]
              [e-csym (fast-canonical-unit-sym raw-esym)]
              [e-fly? (and (not (eq? e-csym 'colossus))
                           (or (eq? (hash-ref e 'flying #f) #t)
                               (eq? (hash-ref e 'flying? #f) #t)
                               (eq? (hash-ref e 'is-flying #f) #t)
                               (fast-unit-is-flying-sym? raw-esym)
                               (fast-unit-is-flying-sym? e-csym)))]
              [u-hits-e?
               (cond
                 [(eq? e-csym 'colossus) (or u-can-gnd? u-can-air?)]
                 [e-fly? u-can-air?]
                 [else u-can-gnd?])])
         (and u-hits-e?
              (let* ([ex0 (exact->inexact (hash-ref e 'x 9999.0))] ; physics: off-map sentinel coord
                     [ey0 (exact->inexact (hash-ref e 'y 9999.0))] ; physics: off-map sentinel coord
                     [d (fast-dist2d fux fuy ex0 ey0)]
                     [in-ready-rng?
                      (and (fl<= fwcd 0.05) ; physics: ready weapon <= 0.05s
                           (fl<= d furng))]
                     [in-pursuer-rng?
                      (and (not in-ready-rng?)
                           (fl<= fwcd 0.08) ; physics: <= 0.08s near-ready shot vs pursuing threat
                           (let* ([est (or (fast-unit-combat-stats raw-esym)
                                           (fast-unit-combat-stats e-csym))]
                                  [e-gr (exact->inexact
                                         (or (hash-ref e 'ground-range #f)
                                             (and (hash? est) (hash-ref est 'ground-range 0.0))
                                             0.0))]
                                  [e-ar (exact->inexact
                                         (or (hash-ref e 'air-range #f)
                                             (and (hash? est) (hash-ref est 'air-range 0.0))
                                             0.0))]
                                  [e-gdps (exact->inexact (if (hash? est) (hash-ref est 'ground-dps 0.0) 0.0))]
                                  [e-adps (exact->inexact (if (hash? est) (hash-ref est 'air-dps 0.0) 0.0))]
                                  [e-rng-vs-u
                                   (cond
                                     [(eq? u-csym 'colossus)
                                      (flmax (if (fl> e-gdps 0.0) e-gr 0.0)
                                             (if (fl> e-adps 0.0) e-ar 0.0))]
                                     [u-fly? (if (fl> e-adps 0.0) e-ar 0.0)]
                                     [else (if (fl> e-gdps 0.0) e-gr 0.0)])]
                                  [raw-espd (hash-ref e 'movement-speed (hash-ref e 'speed #f))]
                                  [base-espd
                                   (if (real? raw-espd)
                                       (exact->inexact raw-espd)
                                       (exact->inexact (if (hash? est) (hash-ref est 'speed 3.15) 3.15)))] ; physics: 3.15 LotV standard combat speed
                                  [ebuffs (hash-ref e 'buffs '())]
                                  [estim?
                                   (and (not (real? raw-espd))
                                        (list? ebuffs)
                                        (or (memq 'stimpack ebuffs)
                                            (memq 'stimpack-marauder ebuffs)
                                            (memv 24 ebuffs) ; physics: SC2 buff-id 24 stimpack
                                            (memv 27 ebuffs)))] ; physics: SC2 buff-id 27 marauder stimpack
                                  [espd (if estim? (fl* 1.5 base-espd) base-espd)] ; physics: LotV Stimpack +50% speed
                                  [long-siege? (and (enemy-siege-standoff-range e u-fly?) #t)])
                             (and (fl> e-rng-vs-u 0.0)
                                  (fl<= d (if (fl<= furng 1.5) 1.55 furng)) ; physics: target must already lie inside unit weapon range (zero forward steps)
                                  (fl>= espd pursuer-spd-floor)
                                  (not long-siege?))))])
                (and (or in-ready-rng? in-pursuer-rng?)
                     (let ([ehp (exact->inexact (max 1.0 (unit-total-hp-and-shield e 50.0)))] ; physics: >= 1.0 EHP scoring floor
                           [wb (compute-in-range-wounded-focus-bonus
                                fux fuy furng e #:attacker-sym raw-u-sym)])
                       (fl+ (if (fl<= d furng) -100.0 0.0) ; governor-param: prioritize enemies already inside weapon range
                            (fl- (fl+ d (fl* 0.03 ehp))
                                 (fl* 0.50 wb)))))))))) ; governor-param: closest + wounded-sustain tiebreak

(define (should-fire-ready-shot-before-disengage?
         unit-sym ux uy weapon-cooldown-sec unit-range unit-speed local-enemies
         #:urgent-aoe-or-survival? [urgent-survival? #f])
  (define raw-u-sym (unit-type-sym unit-sym))
  (define u-csym (fast-canonical-unit-sym raw-u-sym))
  (cond
    [(or urgent-survival?
         (eq? raw-u-sym 'unknown)
         (hash-has-key? STUTTER-DISENGAGE-EXEMPT-SET raw-u-sym)
         (hash-has-key? STUTTER-DISENGAGE-EXEMPT-SET u-csym)
         (not (real? ux)) (not (real? uy))
         (not (real? weapon-cooldown-sec))
         (nan? weapon-cooldown-sec) (infinite? weapon-cooldown-sec)
         (not (real? unit-range)) (not (real? unit-speed))
         (not (list? local-enemies)) (null? local-enemies))
     #f]
    [else
     (define fux (safe-finite-real ux 0.0))
     (define fuy (safe-finite-real uy 0.0))
     (define fwcd (exact->inexact weapon-cooldown-sec))
     (define furng (safe-finite-real unit-range 0.0))
     (define fuspd (flmax 0.0 (safe-finite-real unit-speed 3.15))) ; physics: 3.15 LotV base movement speed
     (cond
       [(or (fl<= furng 0.0)
            (fl> fwcd 0.08)) ; physics: > 0.08s cooldown peels back cleanly
        #f]
       [else
        (define u-fly?
          (and (not (eq? u-csym 'colossus))
               (or (fast-unit-is-flying-sym? raw-u-sym)
                   (fast-unit-is-flying-sym? u-csym))))
        (define u-can-air? (or (fast-can-attack-air? raw-u-sym) (fast-can-attack-air? u-csym)))
        (define u-can-gnd? (or (fast-can-attack-ground? raw-u-sym) (fast-can-attack-ground? u-csym)))
        (define pursuer-spd-floor (fl* 0.98 fuspd)) ; physics: cannot outrun equal/faster pursuer without firing
        (and (or u-can-gnd? u-can-air?)
             (for/or ([e (in-list local-enemies)])
               (and (stutter-candidate-match-score
                     raw-u-sym u-csym u-fly? u-can-gnd? u-can-air?
                     fux fuy fwcd furng pursuer-spd-floor e)
                    #t)))])]))

(define (select-ready-disengage-shot-enemy-id
         unit-sym ux uy weapon-cooldown-sec unit-range unit-speed local-enemies
         #:urgent-aoe-or-survival? [urgent-survival? #f])
  (and (should-fire-ready-shot-before-disengage?
        unit-sym ux uy weapon-cooldown-sec unit-range unit-speed local-enemies
        #:urgent-aoe-or-survival? urgent-survival?)
       (let* ([raw-u-sym (unit-type-sym unit-sym)]
              [u-csym (fast-canonical-unit-sym raw-u-sym)]
              [fux (safe-finite-real ux 0.0)]
              [fuy (safe-finite-real uy 0.0)]
              [fwcd (exact->inexact weapon-cooldown-sec)]
              [furng (safe-finite-real unit-range 0.0)]
              [fuspd (flmax 0.0 (safe-finite-real unit-speed 3.15))] ; physics: 3.15 LotV base movement speed
              [u-fly?
               (and (not (eq? u-csym 'colossus))
                    (or (fast-unit-is-flying-sym? raw-u-sym)
                        (fast-unit-is-flying-sym? u-csym)))]
              [u-can-air? (or (fast-can-attack-air? raw-u-sym) (fast-can-attack-air? u-csym))]
              [u-can-gnd? (or (fast-can-attack-ground? raw-u-sym) (fast-can-attack-ground? u-csym))]
              [pursuer-spd-floor (fl* 0.98 fuspd)]) ; physics: cannot outrun equal/faster pursuer without firing
         (for/fold ([best-id #f] [best-sc +inf.0] #:result best-id)
                   ([e (in-list local-enemies)])
           (define eid0 (and (hash? e) (hash-ref e 'id (hash-ref e 'tag 0))))
           (define sc
             (and (exact-integer? eid0)
                  (> eid0 0)
                  (stutter-candidate-match-score
                   raw-u-sym u-csym u-fly? u-can-gnd? u-can-air?
                   fux fuy fwcd furng pursuer-spd-floor e)))
           (if (and sc (fl< sc best-sc))
               (values eid0 sc)
               (values best-id best-sc))))))

(define (compute-enemy-siege-standoff-clearance-pt
         ux uy unit-sym unit-range local-enemies anchor-x anchor-y
         #:committing? [committing? #f]
         #:owned-th-pts [owned-th-pts '()]
         #:unit [unit-rec #f]
         #:map-width [map-w 200.0]
         #:map-height [map-h 200.0])
  (define raw-u-sym (unit-type-sym (or unit-rec unit-sym)))
  (define u-csym (fast-canonical-unit-sym raw-u-sym))
  (cond
    [(or committing?
         (not (real? ux)) (not (real? uy))
         (not (real? unit-range))
         (not (real? anchor-x)) (not (real? anchor-y))
         (not (list? local-enemies)) (null? local-enemies)
         (eq? raw-u-sym 'unknown)
         (hash-has-key? DISENGAGE-IMMOBILE-OR-NONCOMBAT-SET raw-u-sym)
         (hash-has-key? DISENGAGE-IMMOBILE-OR-NONCOMBAT-SET u-csym)
         (hash-has-key? SIEGE-STANDOFF-SUPPORT-EXEMPT-SET raw-u-sym)
         (hash-has-key? SIEGE-STANDOFF-SUPPORT-EXEMPT-SET u-csym)
         (and (hash? unit-rec)
              (or (eq? (hash-ref unit-rec 'sieged #f) #t)
                  (eq? (hash-ref unit-rec 'burrowed #f) #t)
                  (eq? (hash-ref unit-rec 'is-burrowed #f) #t)
                  (eq? (hash-ref unit-rec 'structure? #f) #t))))
     #f]
    [else
     (define fux (safe-finite-real ux 0.0))
     (define fuy (safe-finite-real uy 0.0))
     (define fanx (safe-finite-real anchor-x fux))
     (define fany (safe-finite-real anchor-y fuy))
     (define furng (flmax 0.0 (safe-finite-real unit-range 0.0)))
     (define fmap-w (flmax 32.0 (safe-finite-real map-w 200.0))) ; physics: >= 32t playable map width
     (define fmap-h (flmax 32.0 (safe-finite-real map-h 200.0))) ; physics: >= 32t playable map height
     (define home-r 28.0) ; physics: 28.0t own-TH defense perimeter
     (define dive-r (flmax 6.5 (fl+ furng 1.0))) ; physics: <= max(6.5t, unit-range + 1.0t) committed point-blank dive range
     (define near-owned-th?
       (for/or ([tp (in-list (if (list? owned-th-pts) owned-th-pts '()))])
         (cond
           [(and (pair? tp) (real? (car tp)) (real? (cdr tp)))
            (fl<= (fast-dist2d fux fuy (exact->inexact (car tp)) (exact->inexact (cdr tp)))
                  home-r)]
           [(and (hash? tp) (real? (hash-ref tp 'x #f)) (real? (hash-ref tp 'y #f)))
            (fl<= (fast-dist2d fux fuy
                               (exact->inexact (hash-ref tp 'x 9999.0)) ; physics: off-map sentinel coord
                               (exact->inexact (hash-ref tp 'y 9999.0))) ; physics: off-map sentinel coord
                  home-r)]
           [else #f])))
     (cond
       [near-owned-th? #f]
       [else
        (define u-fly?
          (and (not (eq? u-csym 'colossus))
               (or (and (hash? unit-rec)
                        (or (eq? (hash-ref unit-rec 'flying #f) #t)
                            (eq? (hash-ref unit-rec 'flying? #f) #t)
                            (eq? (hash-ref unit-rec 'is-flying #f) #t)))
                   (fast-unit-is-flying-sym? raw-u-sym)
                   (fast-unit-is-flying-sym? u-csym))))
        (define-values (already-diving? threats)
          (for/fold ([div? #f] [acc '()])
                    ([e (in-list local-enemies)])
            (define sr (enemy-siege-standoff-range e u-fly?))
            (if (not sr)
                (values div? acc)
                (let* ([ex0 (exact->inexact (hash-ref e 'x 9999.0))] ; physics: off-map sentinel coord
                       [ey0 (exact->inexact (hash-ref e 'y 9999.0))] ; physics: off-map sentinel coord
                       [d (fast-dist2d fux fuy ex0 ey0)])
                  (cond
                    [(fl<= d dive-r)
                     (values #t acc)]
                    [(fl>= furng sr)
                     (values div? acc)]
                    [(fl<= d (fl+ sr 2.0)) ; physics: siege_range + 2.0t non-commit loiter danger band
                     (values div? (cons (vector ex0 ey0 sr (fl+ sr 2.5) d) acc))] ; physics: siege_range + 2.5t clearance standoff
                    [else
                     (values div? acc)])))))
        (cond
          [(or already-diving? (null? threats))
           #f]
          [else
           (define worst-v
             (for/fold ([bv (car threats)]
                        [bgap (fl- (vector-ref (car threats) 3) (vector-ref (car threats) 4))]
                        #:result bv)
                       ([v (in-list (cdr threats))])
               (define gap (fl- (vector-ref v 3) (vector-ref v 4)))
               (if (fl> gap bgap) (values v gap) (values bv bgap))))
           (define sx (vector-ref worst-v 0))
           (define sy (vector-ref worst-v 1))
           (define target-r (fl+ (vector-ref worst-v 3) 0.02)) ; physics: +0.02t IEEE rounding guard above siege_range + 2.5t
           (define udx (fl- fux sx))
           (define udy (fl- fuy sy))
           (define ud (flsqrt (fl+ (fl* udx udx) (fl* udy udy))))
           (define adx (fl- fanx sx))
           (define ady (fl- fany sy))
           (define ad (flsqrt (fl+ (fl* adx adx) (fl* ady ady))))
           (define-values (urx ury)
             (cond
               [(fl> ud 1e-4) (values (fl/ udx ud) (fl/ udy ud))]
               [(fl> ad 1e-4) (values (fl/ adx ad) (fl/ ady ad))]
               [else (values -1.0 0.0)]))
           (define-values (arx ary)
             (if (fl> ad 1e-4)
                 (values (fl/ adx ad) (fl/ ady ad))
                 (values urx ury)))
           (define dot-ua (fl+ (fl* urx arx) (fl* ury ary)))
           (define-values (bx by)
             (if (fl>= dot-ua -0.15) ; governor-param: forward-hemisphere anchor blend threshold
                 (values (fl+ (fl* 0.60 urx) (fl* 0.40 arx)) ; governor-param: 60% radial-away + 40% anchor-pull blend
                         (fl+ (fl* 0.60 ury) (fl* 0.40 ary))) ; governor-param: 60% radial-away + 40% anchor-pull blend
                 (let* ([t1x (fl- ury)]
                        [t1y urx]
                        [t2x ury]
                        [t2y (fl- urx)]
                        [d1 (fl+ (fl* t1x arx) (fl* t1y ary))]
                        [tx (if (fl>= d1 0.0) t1x t2x)]
                        [ty (if (fl>= d1 0.0) t1y t2y)])
                   (values (fl+ urx (fl* 0.45 tx)) ; governor-param: 45% tangential arc around siege threat
                           (fl+ ury (fl* 0.45 ty)))))) ; governor-param: 45% tangential arc around siege threat
           (define bn (flsqrt (fl+ (fl* bx bx) (fl* by by))))
           (define-values (rx ry)
             (if (fl> bn 1e-4)
                 (values (fl/ bx bn) (fl/ by bn))
                 (values urx ury)))
           (define-values (cx0 cy0)
             (let loop ([cx (fl+ sx (fl* target-r rx))]
                        [cy (fl+ sy (fl* target-r ry))]
                        [step 0])
               (if (>= step 4) ; governor-param: max 4 multi-siege clearance iterations
                   (values cx cy)
                   (let ([viol
                          (for/first ([v (in-list threats)]
                                      #:when (fl< (fast-dist2d cx cy (vector-ref v 0) (vector-ref v 1))
                                                  (vector-ref v 3)))
                            v)])
                     (if (not viol)
                         (values cx cy)
                         (let* ([vx (vector-ref viol 0)]
                                [vy (vector-ref viol 1)]
                                [vr (fl+ (vector-ref viol 3) 0.02)] ; physics: +0.02t IEEE rounding guard
                                [pdx (fl- cx vx)]
                                [pdy (fl- cy vy)]
                                [pd (flsqrt (fl+ (fl* pdx pdx) (fl* pdy pdy)))]
                                [px (if (fl> pd 1e-4) (fl/ pdx pd) rx)]
                                [py (if (fl> pd 1e-4) (fl/ pdy pd) ry)])
                           (loop (fl+ vx (fl* vr px))
                                 (fl+ vy (fl* vr py))
                                 (add1 step))))))))
           (define lo-b 4.0) ; physics: 4.0t playable map border margin
           (define hi-x (flmax 8.0 (fl- fmap-w lo-b))) ; physics: 4.0t playable map border margin
           (define hi-y (flmax 8.0 (fl- fmap-h lo-b))) ; physics: 4.0t playable map border margin
           (cons (flmax lo-b (flmin hi-x cx0))
                 (flmax lo-b (flmin hi-y cy0)))])])]))

;; =============================================================================
;; General In-Range Wounded-Target / Anti-Sustain Focus-Fire & Outranged Siege Blink
;; =============================================================================

(define WOUNDED-FOCUS-EXCLUDED-SET
  (hasheq
   'scv #t 'probe #t 'drone #t 'drone-burrowed #t 'mule #t
   'overlord #t 'overlord-cocoon #t 'overlord-transport #t 'transport-overlord-cocoon #t
   'overseer #t 'overseer-siege-mode #t 'observer #t 'observer-siege-mode #t
   'larva #t 'egg #t 'cocoon #t 'baneling-cocoon #t 'ravager-cocoon #t
   'lurker-egg #t 'lurker-mp-egg #t 'brood-lord-cocoon #t
   'adept-phase-shift #t 'disruptor-phased #t 'interceptor #t
   'broodling #t 'broodling-escort #t
   'locust #t 'locust-mp #t 'locustmp #t 'locust-flying #t 'locust-mp-flying #t
   'locust-precursor #t 'locustmpprecursor #t
   'changeling #t 'changeling-zealot #t 'changeling-marine #t
   'changeling-marine-shield #t 'changeling-zergling #t 'changeling-zergling-wings #t
   'auto-turret #t 'autoturret #t 'point-defense-drone #t 'raven-repair-drone #t
   'oracle-stasis-trap #t 'stasis-ward #t 'force-field #t 'kd8-charge #t
   'parasitic-bomb-dummy #t
   'creep-tumor #t 'creep-tumor-burrowed #t 'creep-tumor-queen #t))

(define WOUNDED-SUSTAIN-ANCHOR-SET
  (hasheq
   'queen #t 'queen-burrowed #t
   'medivac #t 'immortal #t 'archon #t 'ravager #t
   'siege-tank-sieged #t 'colossus #t 'thor #t 'thor-ap #t
   'high-templar #t 'infestor #t 'viper #t 'ghost #t 'disruptor #t
   'tempest #t 'carrier #t 'battlecruiser #t 'brood-lord #t 'broodlord #t
   'lurker #t 'lurker-burrowed #t 'lurker-mp-burrowed #t 'ultralisk #t))

(define (unit-cur-and-max-ehp u)
  (define raw-sym (unit-type-sym u))
  (define csym (fast-canonical-unit-sym raw-sym))
  (define est (or (fast-unit-combat-stats raw-sym) (fast-unit-combat-stats csym)))
  (define def-mhp (exact->inexact (if (hash? est) (hash-ref est 'max-hp 80.0) 80.0))) ; physics: SC2 unit stats fallback max-hp
  (define def-msh (exact->inexact (if (hash? est) (hash-ref est 'max-shield 0.0) 0.0))) ; physics: SC2 unit stats fallback max-shield
  (cond
    [(not (eq? (hash-ref u 'hull-hp UCM-MISSING) UCM-MISSING))
     (define cur (flmax 0.0 (exact->inexact (hash-ref u 'hp (hash-ref u 'hull-hp def-mhp)))))
     (define mhp (flmax cur (exact->inexact (or (hash-ref u 'max-hp #f)
                                                (hash-ref u 'health-max #f)
                                                (fl+ def-mhp def-msh)))))
     (values cur (flmax 1.0 mhp))] ; physics: >= 1.0 positive EHP denominator
    [else
     (define hp0 (flmax 0.0 (exact->inexact (or (hash-ref u 'hp #f) (hash-ref u 'health #f) def-mhp))))
     (define mhp0 (flmax hp0 (exact->inexact (or (hash-ref u 'max-hp #f) (hash-ref u 'health-max #f) def-mhp))))
     (define has-sh-key?
       (or (hash-has-key? u 'shield)
           (hash-has-key? u 'shields)
           (hash-has-key? u 'max-shield)
           (hash-has-key? u 'max-shields)
           (hash-has-key? u 'shield-max)))
     (define sh0 (if has-sh-key?
                     (flmax 0.0 (exact->inexact (hash-ref u 'shields (hash-ref u 'shield 0.0))))
                     0.0))
     (define msh0 (if has-sh-key?
                      (flmax sh0 (exact->inexact (or (hash-ref u 'max-shields #f)
                                                     (hash-ref u 'max-shield #f)
                                                     (hash-ref u 'shield-max #f)
                                                     def-msh)))
                      0.0))
     (values (fl+ hp0 sh0) (flmax 1.0 (fl+ mhp0 msh0)))])) ; physics: >= 1.0 positive EHP denominator

(define (local-enemy-sustain-present? fux fuy enemy-units [enemy-bldgs '()])
  (define sustain-r 15.0) ; physics: 15.0t local Transfuse/Medivac/Shield-Battery/Repair aura scan radius
  (define sustain-r2 (fl* sustain-r sustain-r))
  (define scv-near-cnt 0)
  (define mech-near? #f)
  (or (for/or ([e (in-list (if (list? enemy-units) enemy-units '()))])
        (and (hash? e)
             (not (eq? (hash-ref e 'snapshot? #f) #t))
             (eqv? (hash-ref e 'display-type 1) 1) ; physics: visible live unit display-type=1
             (not (eq? (hash-ref e 'hallucination #f) #t))
             (real? (hash-ref e 'x #f))
             (real? (hash-ref e 'y #f))
             (let* ([dx (fl- fux (exact->inexact (hash-ref e 'x 9999.0)))] ; physics: off-map sentinel coord
                    [dy (fl- fuy (exact->inexact (hash-ref e 'y 9999.0)))] ; physics: off-map sentinel coord
                    [d2 (fl+ (fl* dx dx) (fl* dy dy))])
               (and (fl<= d2 sustain-r2)
                    (let ([cs (fast-canonical-unit-sym (unit-type-sym e))])
                      (cond
                        [(memq cs '(queen queen-burrowed medivac)) #t]
                        [(eq? cs 'scv)
                         (set! scv-near-cnt (add1 scv-near-cnt))
                         (and mech-near? (>= scv-near-cnt 2))] ; pro-data: >= 2 repairing SCVs near Mechanical anchor
                        [(memq cs '(thor thor-ap siege-tank siege-tank-sieged battlecruiser cyclone immortal))
                         (set! mech-near? #t)
                         (>= scv-near-cnt 2)] ; pro-data: >= 2 repairing SCVs near Mechanical anchor
                        [else #f]))))))
      (for/or ([eb (in-list (if (list? enemy-bldgs) enemy-bldgs '()))])
        (and (hash? eb)
             (not (eq? (hash-ref eb 'snapshot? #f) #t))
             (eq? (fast-canonical-structure-sym (unit-type-sym eb)) 'shield-battery)
             (real? (hash-ref eb 'x #f))
             (real? (hash-ref eb 'y #f))
             (let* ([dx (fl- fux (exact->inexact (hash-ref eb 'x 9999.0)))] ; physics: off-map sentinel coord
                    [dy (fl- fuy (exact->inexact (hash-ref eb 'y 9999.0)))]) ; physics: off-map sentinel coord
               (fl<= (fl+ (fl* dx dx) (fl* dy dy)) sustain-r2))))))

(define (compute-in-range-wounded-focus-bonus
         ux uy unit-range candidate
         #:attacker-sym [attacker-sym #f]
         #:attacker-unit [attacker-unit #f]
         #:enemy-sustain-near? [enemy-sustain-near? #f])
  (cond
    [(or (not (real? ux)) (not (real? uy))
         (not (real? unit-range))
         (not (hash? candidate))
         (not (real? (hash-ref candidate 'x #f)))
         (not (real? (hash-ref candidate 'y #f)))
         (eq? (hash-ref candidate 'snapshot? #f) #t)
         (not (eqv? (hash-ref candidate 'display-type 1) 1)) ; physics: visible live unit display-type=1
         (eq? (hash-ref candidate 'hallucination #f) #t)
         (eq? (hash-ref candidate 'is-hallucination #f) #t)
         (eq? (hash-ref candidate 'hallucination? #f) #t)
         (eq? (hash-ref candidate 'structure? #f) #t))
     0.0]
    [else
     (define cv (hash-ref candidate 'cloak #f))
     (define raw-esym (unit-type-sym candidate))
     (define e-csym (fast-canonical-unit-sym raw-esym))
     (cond
       [(or (eqv? cv 1) (eq? cv 'cloaked) ; physics: cloak=1 undetected enemy cannot be targeted
            (eq? raw-esym 'unknown)
            (hash-has-key? WOUNDED-FOCUS-EXCLUDED-SET raw-esym)
            (hash-has-key? WOUNDED-FOCUS-EXCLUDED-SET e-csym)
            (fast-is-structure-sym? raw-esym)
            (fast-is-structure-sym? e-csym))
        0.0]
       [else
        (define fux (safe-finite-real ux 0.0))
        (define fuy (safe-finite-real uy 0.0))
        (define furng (safe-finite-real unit-range 0.0))
        (define raw-asym (if attacker-sym (unit-type-sym attacker-sym) (and (hash? attacker-unit) (unit-type-sym attacker-unit))))
        (define a-csym (and raw-asym (fast-canonical-unit-sym raw-asym)))
        (define e-fly?
          (and (not (eq? e-csym 'colossus))
               (or (eq? (hash-ref candidate 'flying #f) #t)
                   (eq? (hash-ref candidate 'flying? #f) #t)
                   (eq? (hash-ref candidate 'is-flying #f) #t)
                   (fast-unit-is-flying-sym? raw-esym)
                   (fast-unit-is-flying-sym? e-csym))))
        (define domain-ok?
          (if (not raw-asym)
              #t
              (let ([can-a? (or (fast-can-attack-air? raw-asym) (fast-can-attack-air? a-csym))]
                    [can-g? (and (not (memq raw-asym '(liberator viking viking-fighter)))
                                 (or (fast-can-attack-ground? raw-asym) (fast-can-attack-ground? a-csym)))])
                (cond
                  [(eq? e-csym 'colossus) (or can-g? can-a?)]
                  [e-fly? can-a?]
                  [else can-g?]))))
        (define immobile-atk?
          (or (and raw-asym
                   (memq raw-asym '(siege-tank-sieged lurker-burrowed lurker-mp-burrowed widow-mine-burrowed lib-ag liberator-ag)))
              (and (hash? attacker-unit)
                   (or (eq? (hash-ref attacker-unit 'sieged #f) #t)
                       (eq? (hash-ref attacker-unit 'burrowed #f) #t)
                       (eq? (hash-ref attacker-unit 'is-burrowed #f) #t)))))
        (define max-reach
          (if immobile-atk?
              furng
              (fl+ furng 1.0))) ; physics: in-range + 1.0t step envelope without over-chasing
        (define ex0 (exact->inexact (hash-ref candidate 'x 9999.0))) ; physics: off-map sentinel coord
        (define ey0 (exact->inexact (hash-ref candidate 'y 9999.0))) ; physics: off-map sentinel coord
        (define d (fast-dist2d fux fuy ex0 ey0))
        (define tank-deadzone?
          (and (or (eq? raw-asym 'siege-tank-sieged)
                   (and (eq? a-csym 'siege-tank) (hash? attacker-unit) (eq? (hash-ref attacker-unit 'sieged #f) #t)))
               (fl< d 3.25))) ; physics: 2.0t edge-to-edge Sieged Tank minimum range deadzone
        (define cliff-unreachable?
          (and e-fly?
               (eq? (hash-ref candidate 'over-unpathable-airspace? #f) #t)
               raw-asym
               (not (fast-unit-is-flying-sym? raw-asym))
               (fl> d furng)))
        (cond
          [(or (fl<= furng 0.0)
               (not domain-ok?)
               tank-deadzone?
               cliff-unreachable?
               (fl> d max-reach))
           0.0]
          [else
           (define-values (cur-ehp max-ehp) (unit-cur-and-max-ehp candidate))
           (cond
             [(or (fl<= cur-ehp 0.0)
                  (fl>= cur-ehp (fl- max-ehp 15.0))) ; physics: >= 15.0 missing EHP confirms real combat damage
              0.0]
             [else
              (define missing-frac (flmax 0.0 (flmin 1.0 (fl- 1.0 (fl/ cur-ehp max-ehp)))))
              (define sustain-mult
                (cond
                  [(or (eq? raw-esym 'queen) (eq? raw-esym 'queen-burrowed)
                       (eq? e-csym 'queen) (eq? e-csym 'queen-burrowed))
                   2.35] ; pro-data: 2.35x anti-Transfuse burst amplification inside [1.8x, 2.5x]
                  [(or (hash-has-key? WOUNDED-SUSTAIN-ANCHOR-SET raw-esym)
                       (hash-has-key? WOUNDED-SUSTAIN-ANCHOR-SET e-csym)
                       enemy-sustain-near?)
                   2.00] ; pro-data: 2.0x sustain/healer/anchor focus amplification inside [1.8x, 2.5x]
                  [else
                   1.00])) ; physics: 1.0x baseline wounded-target focus weight
              (define base-b (fl+ 14.0 (fl* 48.0 missing-frac))) ; governor-param: base + missing-EHP fraction focus curve
              (define exec-b (if (fl<= cur-ehp 95.0) 22.0 0.0)) ; physics: <= 95.0 EHP one-volley execute bonus before 75-HP Transfuse/heal
              (fl* sustain-mult (fl+ base-b exec-b))])])])]))

(define (select-in-range-wounded-focus-target
         ux uy attacker-sym unit-range candidates
         #:attacker-unit [attacker-unit #f]
         #:ground-range [ovr-gr #f]
         #:air-range [ovr-ar #f]
         #:enemy-units [all-enemies candidates]
         #:enemy-buildings [enemy-bldgs '()])
  (cond
    [(or (not (real? ux)) (not (real? uy))
         (not (real? unit-range))
         (not (list? candidates)) (null? candidates))
     #f]
    [else
     (define fux (safe-finite-real ux 0.0))
     (define fuy (safe-finite-real uy 0.0))
     (define raw-asym (unit-type-sym (or attacker-sym attacker-unit)))
     (define a-csym (fast-canonical-unit-sym raw-asym))
     (define ust (or (fast-unit-combat-stats raw-asym) (fast-unit-combat-stats a-csym)))
     (define a-gr
       (exact->inexact
        (or (and (real? ovr-gr) ovr-gr)
            (and (hash? attacker-unit) (hash-ref attacker-unit 'ground-range #f))
            (and (hash? ust) (hash-ref ust 'ground-range unit-range))
            unit-range)))
     (define a-ar
       (exact->inexact
        (or (and (real? ovr-ar) ovr-ar)
            (and (hash? attacker-unit) (hash-ref attacker-unit 'air-range #f))
            (and (hash? ust) (hash-ref ust 'air-range unit-range))
            unit-range)))
     (define furng (safe-finite-real unit-range 0.0))
     (define sustain-near? (local-enemy-sustain-present? fux fuy all-enemies enemy-bldgs))
     (for/fold ([best #f] [best-sc +inf.0] [best-id 999999999999] #:result best) ; physics: max tag sentinel
               ([e (in-list candidates)])
       (if (not (hash? e))
           (values best best-sc best-id)
           (let* ([raw-es (unit-type-sym e)]
                  [ecs (fast-canonical-unit-sym raw-es)]
                  [efly? (and (not (eq? ecs 'colossus))
                              (or (eq? (hash-ref e 'flying #f) #t)
                                  (eq? (hash-ref e 'flying? #f) #t)
                                  (eq? (hash-ref e 'is-flying #f) #t)
                                  (fast-unit-is-flying-sym? raw-es)
                                  (fast-unit-is-flying-sym? ecs)))]
                  [dom-rng (cond
                             [(not attacker-sym) furng]
                             [(eq? ecs 'colossus) (flmax furng (flmax a-gr a-ar))]
                             [efly? (if (fl> a-ar 0.0) (flmax a-ar (if (fl= a-gr 0.0) furng a-ar)) 0.0)]
                             [else (if (fl> a-gr 0.0) (flmax a-gr (if (fl= a-ar 0.0) furng a-gr)) 0.0)])]
                  [wb (compute-in-range-wounded-focus-bonus
                       fux fuy dom-rng e
                       #:attacker-sym raw-asym
                       #:attacker-unit attacker-unit
                       #:enemy-sustain-near? sustain-near?)])
             (if (fl<= wb 0.0)
                 (values best best-sc best-id)
                 (let-values ([(cur-ehp _max-ehp) (unit-cur-and-max-ehp e)])
                   (define ex0 (exact->inexact (hash-ref e 'x 9999.0))) ; physics: off-map sentinel coord
                   (define ey0 (exact->inexact (hash-ref e 'y 9999.0))) ; physics: off-map sentinel coord
                   (define d (fast-dist2d fux fuy ex0 ey0))
                   (define eid0 (hash-ref e 'id (hash-ref e 'tag 0)))
                   (define tid (if (exact-integer? eid0) eid0 999999999999)) ; physics: deterministic tag tiebreak
                   (define sc (fl- (fl+ (fl* 0.35 d) (fl* 0.02 cur-ehp)) wb)) ; governor-param: focus bonus dominates small squad distance spread
                   (if (or (fl< sc (fl- best-sc 0.05))
                           (and (fl<= sc (fl+ best-sc 0.05)) (< tid best-id)))
                       (values e sc tid)
                       (values best best-sc best-id)))))))]))

(define (l34-stalker-blink-explicitly-researched? ctx [u #f])
  (or (and (hash? u) (eq? (hash-ref u 'has-blink? #f) #t))
      (let ([upgs (combat-micro-ctx-researched-upgs ctx)])
        (and (list? upgs)
             (for/or ([ug (in-list upgs)])
               (or (memq ug '(blink blink-tech stalker-blink))
                   (eqv? ug 87) ; sc2-constant: SC2 UpgradeID 87 = BlinkTech
                   (and (string? ug)
                        (or (string=? ug "blink")
                            (string=? ug "BlinkTech")
                            (string=? ug "87")))))))))

(define (enemy-outranging-range-vs-stalker e)
  (if (not (and (hash? e)
                (real? (hash-ref e 'x #f))
                (real? (hash-ref e 'y #f))
                (not (eq? (hash-ref e 'snapshot? #f) #t))
                (eqv? (hash-ref e 'display-type 1) 1) ; physics: visible live unit display-type=1
                (not (eq? (hash-ref e 'hallucination #f) #t))
                (not (eq? (hash-ref e 'is-hallucination #f) #t))
                (not (eq? (hash-ref e 'hallucination? #f) #t))
                (not (eq? (hash-ref e 'structure? #f) #t))))
      0.0
      (let ([cv (hash-ref e 'cloak #f)])
        (if (or (eqv? cv 1) (eq? cv 'cloaked)) ; physics: cloak=1 undetected enemy cannot be targeted
            0.0
            (let* ([raw-es (unit-type-sym e)]
                   [es (fast-canonical-unit-sym raw-es)])
              (cond
                [(or (eq? raw-es 'unknown)
                     (fast-is-structure-sym? raw-es)
                     (fast-is-structure-sym? es)
                     (memq es '(swarm-host infestor viper lurker lurker-burrowed)))
                 0.0]
                [(eq? es 'tempest)
                 10.0] ; physics: Tempest 10.0t Kinetic Overload ground range
                [(or (eq? raw-es 'siege-tank-sieged)
                     (and (eq? es 'siege-tank) (eq? (hash-ref e 'sieged #f) #t)))
                 13.0] ; physics: Sieged Tank 13.0t Crucio Shock Cannon range
                [(eq? es 'siege-tank)
                 0.0]
                [(eq? es 'colossus)
                 9.0] ; physics: Colossus 9.0t Extended Thermal Lance range
                [(or (eq? raw-es 'liberator-ag)
                     (and (eq? es 'liberator) (eq? (hash-ref e 'sieged #f) #t)))
                 10.0] ; physics: Liberator Defender Mode 10.0t ground reach
                [(eq? es 'liberator)
                 0.0]
                [(memq es '(brood-lord broodlord))
                 10.0] ; physics: Brood Lord 10.0t Broodling strike range
                [else
                 (define est (or (fast-unit-combat-stats raw-es) (fast-unit-combat-stats es)))
                 (define gdps (exact->inexact (if (hash? est) (hash-ref est 'ground-dps 0.0) 0.0)))
                 (define grng (exact->inexact (or (hash-ref e 'ground-range #f)
                                                  (and (hash? est) (hash-ref est 'ground-range 0.0))
                                                  0.0)))
                 (if (and (fl> gdps 0.0) (fl> grng 8.5)) ; physics: > 8.5t outranging weapon threshold vs 6.0t Stalker
                     grng
                     0.0)]))))))

(define (compute-stalker-outranged-siege-blink-plan
         u local-allies local-enemies
         #:blink-researched? [blink-researched? #t]
         #:blink-on-cooldown? [blink-on-cd? #f]
         #:committing? [committing? #t]
         #:owned-th-pts [owned-th-pts '()]
         #:target-enemy [target-enemy #f]
         #:pathable? [pathable? #f]
         #:map-width [map-w 200.0]
         #:map-height [map-h 200.0])
  (cond
    [(or (not blink-researched?)
         blink-on-cd?
         (not (hash? u))
         (not (eq? (fast-canonical-unit-sym (unit-type-sym u)) 'stalker))
         (not (real? (hash-ref u 'x #f)))
         (not (real? (hash-ref u 'y #f)))
         (eq? (hash-ref u 'hallucination #f) #t)
         (eq? (hash-ref u 'is-hallucination #f) #t)
         (> (safe-finite-real (hash-ref u 'blink-cooldown 0.0) 0.0) 0.0)
         (> (safe-finite-real (hash-ref u 'blink-cooldown-frames 0) 0.0) 0.0)
         (not (list? local-enemies))
         (and (null? local-enemies) (not (hash? target-enemy))))
     (values #f #f)]
    [else
     (define-values (cur-ehp max-ehp) (unit-cur-and-max-ehp u))
     (define fux (safe-finite-real (hash-ref u 'x 0.0) 0.0))
     (define fuy (safe-finite-real (hash-ref u 'y 0.0) 0.0))
     (define fmap-w (flmax 32.0 (safe-finite-real map-w 200.0))) ; physics: >= 32t playable map width
     (define fmap-h (flmax 32.0 (safe-finite-real map-h 200.0))) ; physics: >= 32t playable map height
     (define min-th-d
       (for/fold ([md +inf.0]) ([tp (in-list (if (list? owned-th-pts) owned-th-pts '()))])
         (cond
           [(and (pair? tp) (real? (car tp)) (real? (cdr tp)))
            (flmin md (fast-dist2d fux fuy (exact->inexact (car tp)) (exact->inexact (cdr tp))))]
           [(and (hash? tp) (real? (hash-ref tp 'x #f)) (real? (hash-ref tp 'y #f)))
            (flmin md (fast-dist2d fux fuy
                                   (exact->inexact (hash-ref tp 'x 9999.0)) ; physics: off-map sentinel coord
                                   (exact->inexact (hash-ref tp 'y 9999.0))))] ; physics: off-map sentinel coord
           [else md])))
     (define defending-home-28? (fl<= min-th-d 28.0)) ; physics: <= 28.0t own TownHall defense perimeter
     (define defending-inner-22? (fl<= min-th-d 22.0)) ; physics: <= 22.0t inner TownHall defense bypasses parity floor
     (cond
       [(or (fl< (fl/ cur-ehp max-ehp) 0.35) ; pro-data: >= 35% EHP floor preserves critical survival Blink-back
            (not (or committing? defending-home-28?)))
        (values #f #f)]
       [else
        (define pool
          (if (and (hash? target-enemy) (not (memq target-enemy local-enemies)))
              (cons target-enemy local-enemies)
              local-enemies))
        (define already-under-siege-6t?
          (for/or ([e (in-list pool)])
            (and (fl> (enemy-outranging-range-vs-stalker e) 8.5) ; physics: > 8.5t outranging siege weapon
                 (fl<= (fast-dist2d fux fuy
                                    (exact->inexact (hash-ref e 'x 9999.0)) ; physics: off-map sentinel coord
                                    (exact->inexact (hash-ref e 'y 9999.0))) ; physics: off-map sentinel coord
                       6.0)))) ; physics: <= 6.0t already inside Stalker weapon range
        (define best-tgt
          (and (not already-under-siege-6t?)
               (for/fold ([bt #f] [bsc +inf.0] #:result bt) ([e (in-list pool)])
                 (define erng (enemy-outranging-range-vs-stalker e))
                 (if (fl<= erng 8.5) ; physics: > 8.5t outranging siege/kiter threshold
                     (values bt bsc)
                     (let* ([ex0 (exact->inexact (hash-ref e 'x 9999.0))] ; physics: off-map sentinel coord
                            [ey0 (exact->inexact (hash-ref e 'y 9999.0))] ; physics: off-map sentinel coord
                            [d (fast-dist2d fux fuy ex0 ey0)])
                       (if (and (fl>= d 6.2) (fl<= d 13.5)) ; physics: 6.2t..13.5t Blink gap-close band outside 6.0t Stalker range
                           (let-values ([(cehp _mehp) (unit-cur-and-max-ehp e)])
                             (define pref-b (if (and (hash? target-enemy)
                                                     (equal? (hash-ref e 'id (hash-ref e 'tag -1))
                                                             (hash-ref target-enemy 'id (hash-ref target-enemy 'tag -2))))
                                                -0.75 ; governor-param: slight preference for current primary target
                                                0.0))
                             (define sc (fl+ (fl+ d (fl* 0.015 cehp)) pref-b))
                             (if (fl< sc bsc) (values e sc) (values bt bsc)))
                           (values bt bsc)))))))
        (cond
          [(not best-tgt) (values #f #f)]
          [else
           (define tx (exact->inexact (hash-ref best-tgt 'x fux)))
           (define ty (exact->inexact (hash-ref best-tgt 'y fuy)))
           (define tgt-csym (fast-canonical-unit-sym (unit-type-sym best-tgt)))
           (define tgt-fly?
             (and (not (eq? tgt-csym 'colossus))
                  (or (eq? (hash-ref best-tgt 'flying #f) #t)
                      (eq? (hash-ref best-tgt 'flying? #f) #t)
                      (eq? (hash-ref best-tgt 'is-flying #f) #t)
                      (fast-unit-is-flying-sym? (unit-type-sym best-tgt))
                      (fast-unit-is-flying-sym? tgt-csym))))
           (define pf-blocking?
             (and (not tgt-fly?)
                  (not defending-inner-22?)
                  (for/or ([e (in-list pool)])
                    (and (hash? e)
                         (eq? (fast-canonical-structure-sym (unit-type-sym e)) 'planetary-fortress)
                         (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f))
                         (fl<= (fast-dist2d tx ty
                                            (exact->inexact (hash-ref e 'x 9999.0)) ; physics: off-map sentinel coord
                                            (exact->inexact (hash-ref e 'y 9999.0))) ; physics: off-map sentinel coord
                               8.0))))) ; physics: 8.0t Planetary Fortress splash zone
           (define parity-r2 484.0) ; pro-data: 22.0t^2 local engagement parity radius
           (define uid-self (hash-ref u 'id (hash-ref u 'tag -1)))
           (define seen-a (make-hasheqv))
           (define ally-tot-val 0.0)
           (define ally-aa-val 0.0)
           (define (accum-a! a)
             (when (and (hash? a)
                        (real? (hash-ref a 'x #f))
                        (real? (hash-ref a 'y #f))
                        (not (eq? (hash-ref a 'snapshot? #f) #t))
                        (not (eq? (hash-ref a 'hallucination #f) #t))
                        (not (eq? (hash-ref a 'is-hallucination #f) #t))
                        (>= (safe-finite-real (hash-ref a 'build-progress 1.0) 1.0) 0.99)) ; physics: completed unit progress
               (define aid (hash-ref a 'id (hash-ref a 'tag 0)))
               (unless (and (exact-integer? aid) (> aid 0) (hash-has-key? seen-a aid))
                 (when (and (exact-integer? aid) (> aid 0))
                   (hash-set! seen-a aid #t))
                 (define ax0 (exact->inexact (hash-ref a 'x 9999.0))) ; physics: off-map sentinel coord
                 (define ay0 (exact->inexact (hash-ref a 'y 9999.0))) ; physics: off-map sentinel coord
                 (define dx (fl- fux ax0))
                 (define dy (fl- fuy ay0))
                 (when (fl<= (fl+ (fl* dx dx) (fl* dy dy)) parity-r2)
                   (define rs (unit-type-sym a))
                   (define cs (fast-canonical-unit-sym rs))
                   (unless (or (eq? rs 'unknown)
                               (hash-has-key? DISENGAGE-ENEMY-EXCLUDED-SET rs)
                               (hash-has-key? DISENGAGE-ENEMY-EXCLUDED-SET cs)
                               (fast-is-structure-sym? rs))
                     (define v (fl* (disengage-ehp-scale a) (fast-total-unit-res-val rs)))
                     (set! ally-tot-val (fl+ ally-tot-val v))
                     (when (or (fast-can-attack-air? rs) (fast-can-attack-air? cs))
                       (set! ally-aa-val (fl+ ally-aa-val v))))))))
           (accum-a! u)
           (for ([a (in-list (if (list? local-allies) local-allies '()))]) (accum-a! a))
           (void uid-self)
           (define-values (enemy-tot-val enemy-air-val)
             (for/fold ([ev 0.0] [eav 0.0]) ([e (in-list pool)])
               (if (not (disengage-armed-enemy-record? e))
                   (values ev eav)
                   (let* ([ex0 (exact->inexact (hash-ref e 'x 9999.0))] ; physics: off-map sentinel coord
                          [ey0 (exact->inexact (hash-ref e 'y 9999.0))] ; physics: off-map sentinel coord
                          [dx (fl- fux ex0)]
                          [dy (fl- fuy ey0)])
                     (if (fl> (fl+ (fl* dx dx) (fl* dy dy)) parity-r2)
                         (values ev eav)
                         (let* ([rs (unit-type-sym e)]
                                [cs (fast-canonical-unit-sym rs)]
                                [v (fl* (disengage-ehp-scale e) (fast-total-unit-res-val rs))]
                                [ef? (and (not (eq? cs 'colossus))
                                          (or (eq? (hash-ref e 'flying #f) #t)
                                              (eq? (hash-ref e 'flying? #f) #t)
                                              (eq? (hash-ref e 'is-flying #f) #t)
                                              (fast-unit-is-flying-sym? rs)
                                              (fast-unit-is-flying-sym? cs)))])
                           (values (fl+ ev v) (if ef? (fl+ eav v) eav))))))))
           (define parity-ok?
             (or defending-inner-22?
                 (and (fl>= ally-tot-val (fl* 0.45 (flmax 1.0 enemy-tot-val))) ; pro-data: >= 0.45x local combat value floor for offensive Blink dive
                      (or (not tgt-fly?)
                          (fl>= ally-aa-val (fl* 0.45 (flmax 1.0 enemy-air-val))))))) ; pro-data: >= 0.45x local anti-air value floor vs flying siege
           (cond
             [(or pf-blocking? (not parity-ok?))
              (values #f #f)]
             [else
              (define d (flmax 0.1 (fast-dist2d fux fuy tx ty)))
              (define rx (fl/ (fl- fux tx) d))
              (define ry (fl/ (fl- fuy ty) d))
              (define lo-b 4.0) ; physics: 4.0t playable map border margin
              (define hi-x (flmax 8.0 (fl- fmap-w lo-b))) ; physics: 4.0t playable map border margin
              (define hi-y (flmax 8.0 (fl- fmap-h lo-b))) ; physics: 4.0t playable map border margin
              ;; Try direct standoff (4.0t -> 3.6t -> 4.4t inside [3.5t, 4.5t]) + lateral fan angles
              ;; with exact half-tile `safe-coord` Blink vector length verification (`<= 7.5t`).
              (define cand-specs
                '((4.0 . 0.0) (3.6 . 0.0) (4.4 . 0.0)
                  (4.0 . 0.38) (4.0 . -0.38)
                  (4.2 . 0.72) (4.2 . -0.72)))
              (define picked-pt
                (for/or ([sp (in-list cand-specs)])
                  (define st-r (car sp))
                  (define ang (cdr sp))
                  (define ca (flcos ang))
                  (define sa (flsin ang))
                  (define crx (fl- (fl* rx ca) (fl* ry sa)))
                  (define cry (fl+ (fl* rx sa) (fl* ry ca)))
                  (define gx (fl+ tx (fl* st-r crx)))
                  (define gy (fl+ ty (fl* st-r cry)))
                  (define sdx (fl- gx fux))
                  (define sdy (fl- gy fuy))
                  (define sd (flmax 0.01 (flsqrt (fl+ (fl* sdx sdx) (fl* sdy sdy)))))
                  (define max-post-d (flmax 6.05 (fl- d 6.95))) ; physics: <= 6.05t inside Stalker range (up to 6.55t center-to-center at 13.5t)
                  (for/or ([cap-step (in-list '(7.50 7.25 7.00 6.75))]) ; physics: <= 7.5t Blink vector cap after 0.5t tile quantization
                    (define eff-sd (flmin cap-step sd))
                    (define raw-cx (flmax lo-b (flmin hi-x (fl+ fux (fl* eff-sd (fl/ sdx sd))))))
                    (define raw-cy (flmax lo-b (flmin hi-y (fl+ fuy (fl* eff-sd (fl/ sdy sd))))))
                    (define qx0 (exact->inexact (safe-coord raw-cx fux)))
                    (define qy0 (exact->inexact (safe-coord raw-cy fuy)))
                    (define sx-step (if (fl>= raw-cx fux) -0.5 0.5)) ; physics: 0.5t half-tile grid nudge toward origin
                    (define sy-step (if (fl>= raw-cy fuy) -0.5 0.5)) ; physics: 0.5t half-tile grid nudge toward origin
                    (for/or ([qpt (in-list (list (cons qx0 qy0)
                                                 (cons (fl+ qx0 sx-step) qy0)
                                                 (cons qx0 (fl+ qy0 sy-step))))])
                      (define qx (car qpt))
                      (define qy (cdr qpt))
                      (define b-len (fast-dist2d fux fuy qx qy))
                      (define post-d (fast-dist2d qx qy tx ty))
                      (and (fl>= qx lo-b) (fl<= qx hi-x)
                           (fl>= qy lo-b) (fl<= qy hi-y)
                           (fl>= b-len 1.5) ; physics: >= 1.5t meaningful Blink displacement
                           (fl<= b-len 7.5) ; physics: <= 7.5t Blink cast vector inside 8.0t max Blink range
                           (fl<= post-d max-post-d)
                           (fl< post-d (fl- d 1.5)) ; physics: closes >= 1.5t closer to outranging target
                           (or (not (procedure? pathable?)) (pathable? qx qy))
                           qpt)))))
              (if picked-pt
                  (values picked-pt best-tgt)
                  (values #f #f))])])])]))

(define (compute-stalker-outranged-siege-blink-pt
         u local-allies local-enemies
         #:blink-researched? [blink-researched? #t]
         #:blink-on-cooldown? [blink-on-cd? #f]
         #:committing? [committing? #t]
         #:owned-th-pts [owned-th-pts '()]
         #:target-enemy [target-enemy #f]
         #:pathable? [pathable? #f]
         #:map-width [map-w 200.0]
         #:map-height [map-h 200.0])
  (define-values (pt _tgt)
    (compute-stalker-outranged-siege-blink-plan
     u local-allies local-enemies
     #:blink-researched? blink-researched?
     #:blink-on-cooldown? blink-on-cd?
     #:committing? committing?
     #:owned-th-pts owned-th-pts
     #:target-enemy target-enemy
     #:pathable? pathable?
     #:map-width map-w
     #:map-height map-h))
  pt)

(define L93-FRIENDLY-MELEE-SYMS
  '(zealot archon zergling ultralisk hellbat dark-templar baneling))

(define L93-BANELING-LIGHT-PRIORITY-SYMS
  '(marine zergling hydralisk zealot adept ghost reaper
    high-templar dark-templar sentry baneling scv probe drone mule))

;; Per-step cached list of `(cons ax ay)` for living friendly melee units actively
;; engaged in combat (`<= 6.5t` of a living non-snapshot enemy combat unit or swinging).
;; Pure over `combat-units` + `enemy-units` -> exact `fp` vs `#f` parity.
(define (l34-get-engaged-melee-pts ctx)
  (define sc (combat-micro-ctx-l34-sc ctx))
  (cond
    [(and (hash? sc) (hash-has-key? sc 'l93-engaged-melee-pts))
     (hash-ref sc 'l93-engaged-melee-pts)]
    [else
     (define cus (or (combat-micro-ctx-combat-units ctx) '()))
     (define eus (or (combat-micro-ctx-enemy-units ctx) '()))
     (define live-e-pts
       (for/list ([e (in-list eus)]
                  #:when (and (hash? e)
                              (combat-unit-record? e)
                              (not (eq? (hash-ref e 'snapshot? #f) #t))
                              (eqv? (hash-ref e 'display-type 1) 1)
                              (not (eq? (hash-ref e 'hallucination #f) #t))
                              (real? (hash-ref e 'x #f))
                              (real? (hash-ref e 'y #f))))
         (cons (exact->inexact (hash-ref e 'x 0.0))
               (exact->inexact (hash-ref e 'y 0.0)))))
     (define pts
       (if (null? live-e-pts)
           '()
           (for/list ([a (in-list cus)]
                      #:when (and (hash? a)
                                  (memq (fast-canonical-unit-sym (unit-type-sym a)) L93-FRIENDLY-MELEE-SYMS)
                                  (real? (hash-ref a 'x #f))
                                  (real? (hash-ref a 'y #f))
                                  (let ([ax (exact->inexact (hash-ref a 'x 0.0))]
                                        [ay (exact->inexact (hash-ref a 'y 0.0))]
                                        [wcd (hash-ref a 'weapon-cooldown (hash-ref a 'weapon_cooldown 0.0))])
                                    (or (and (real? wcd) (fl> (exact->inexact wcd) 0.0))
                                        (for/or ([ep (in-list live-e-pts)])
                                          (define dx (fl- ax (car ep)))
                                          (define dy (fl- ay (cdr ep)))
                                          (fl<= (fl+ (fl* dx dx) (fl* dy dy)) 42.25))))))
             (cons (exact->inexact (hash-ref a 'x 0.0))
                   (exact->inexact (hash-ref a 'y 0.0))))))
     (when (hash? sc)
       (hash-set! sc 'l93-engaged-melee-pts pts))
     pts]))

(define (l34-friendly-melee-engaged-near? ctx ux uy [max-r 14.0])
  (define pts (l34-get-engaged-melee-pts ctx))
  (and (pair? pts)
       (real? ux) (real? uy)
       (let ([fux (exact->inexact ux)]
             [fuy (exact->inexact uy)]
             [r2 (fl* max-r max-r)])
         (for/or ([mp (in-list pts)])
           (define dx (fl- fux (car mp)))
           (define dy (fl- fuy (cdr mp)))
           (fl<= (fl+ (fl* dx dx) (fl* dy dy)) r2)))))

(define (l34-unit-wcd-sec u)
  (if (not (hash? u))
      0.0
      (let ([raw-f (hash-ref u 'weapon-cooldown-frames #f)])
        (if (real? raw-f)
            (fl/ (exact->inexact raw-f) 22.4) ; physics: 22.4 LotV Faster frames/sec
            (let ([raw-cd (hash-ref u 'weapon-cooldown (hash-ref u 'weapon_cooldown 0.0))])
              (if (real? raw-cd) (exact->inexact raw-cd) 0.0))))))

(define (l34-unit-effective-speed ctx u ut stats)
  (define raw-spd (and (hash? u) (hash-ref u 'movement-speed (hash-ref u 'speed #f))))
  (cond
    [(real? raw-spd) (exact->inexact raw-spd)]
    [else
     (define csym (fast-canonical-unit-sym ut))
     (define base-spd (exact->inexact (if (hash? stats) (hash-ref stats 'speed 3.15) 3.15))) ; physics: 3.15 LotV base speed
     (define u-buffs (if (hash? u) (hash-ref u 'buffs '()) '()))
     (define stim?
       (and (list? u-buffs)
            (or (memq 'stimpack u-buffs)
                (memq 'stimpack-marauder u-buffs)
                (memv 24 u-buffs) ; physics: SC2 buff-id 24 stimpack
                (memv 27 u-buffs)))) ; physics: SC2 buff-id 27 marauder stimpack
     (cond
       [stim? (fl* 1.5 base-spd)] ; physics: LotV Stimpack +50% movement speed
       [(and (eq? csym 'roach) (l34-has-upgrade? ctx 'glial-reconstitution))
        4.20] ; physics: LotV Glial Reconstitution Roach speed
       [(and (eq? csym 'zergling) (l34-has-upgrade? ctx 'metabolic-boost))
        6.58] ; physics: LotV Metabolic Boost Zergling speed
       [(and (eq? csym 'hydralisk) (l34-has-upgrade? ctx 'muscular-augments))
        3.94] ; physics: LotV Muscular Augments Hydralisk speed
       [else base-spd])]))

(define (l34-unit-urgent-survival? ctx u uid ux uy)
  (define sp-ev (combat-micro-ctx-splash-evading-tags ctx))
  (define d-ev (combat-micro-ctx-disruptor-handled-tags ctx))
  (define fux (safe-finite-real ux 0.0))
  (define fuy (safe-finite-real uy 0.0))
  (define u-ab-id (if (hash? u) (hash-ref u 'order-ability-id 0) 0))
  (define csym (if (hash? u) (fast-canonical-unit-sym (unit-type-sym u)) 'unknown))
  (define low-hp-save?
    (and (hash? u)
         (let* ([hp0 (exact->inexact (+ (hash-ref u 'hp (hash-ref u 'health 50.0))
                                        (hash-ref u 'shields (hash-ref u 'shield 0.0))))]
                [mhp0 (exact->inexact (max 1.0 (+ (hash-ref u 'max-hp (hash-ref u 'health-max 50.0))
                                                  (hash-ref u 'max-shields (hash-ref u 'max-shield (hash-ref u 'shield-max 0.0))))))])
           (and (fl< (fl/ hp0 mhp0) 0.25) ; pro-data: < 25% EHP Blink/burrow survival save threshold
                (or (and (eq? csym 'stalker) (l34-has-upgrade? ctx 'blink))
                    (and (memq csym '(roach zergling hydralisk infestor))
                         (l34-has-upgrade? ctx 'burrow)))))))
  (define transport-evac?
    (or (and (exact-integer? u-ab-id)
             (memv u-ab-id '(3668 394 911 1408))) ; physics: SC2 Load/Medivac/Prism/Overlord pickup ability IDs
        (and (hash? u) (eq? (hash-ref u 'evacuating? #f) #t))))
  (define aoe-hazard?
    (or (for/or ([eu (in-list (or (combat-micro-ctx-enemy-units ctx) '()))])
          (and (hash? eu)
               (real? (hash-ref eu 'x #f))
               (real? (hash-ref eu 'y #f))
               (let ([et (fast-canonical-unit-sym (unit-type-sym eu))]
                     [d (fast-dist2d fux fuy
                                     (exact->inexact (hash-ref eu 'x 9999.0)) ; physics: off-map sentinel coord
                                     (exact->inexact (hash-ref eu 'y 9999.0)))]) ; physics: off-map sentinel coord
                 (or (and (memq (unit-type-sym eu) '(disruptor-phased purification-nova))
                          (fl<= d 3.8)) ; physics: 1.5t Nova radius + 2.3t escape margin
                     (and (eq? et 'baneling)
                          (fl<= d 3.2)))))) ; physics: 2.2t Baneling splash + 1.0t margin
        (for/or ([ef (in-list (or (combat-micro-ctx-effects ctx) '()))])
          (and (hash? ef)
               (let ([et (hash-ref ef 'type (hash-ref ef 'effect-id #f))])
                 (or (memq et '(psi-storm psionic-storm corrosive-bile purification-nova nuke-persistent))
                     (memv et '(1 7 10 11)))) ; physics: SC2 PsiStorm/Nuke/Nova/Bile effect IDs
               (real? (hash-ref ef 'x #f))
               (real? (hash-ref ef 'y #f))
               (fl<= (fast-dist2d fux fuy
                                  (exact->inexact (hash-ref ef 'x 9999.0)) ; physics: off-map sentinel coord
                                  (exact->inexact (hash-ref ef 'y 9999.0))) ; physics: off-map sentinel coord
                     (fl+ (exact->inexact (hash-ref ef 'radius 1.75)) 1.25)))))) ; physics: AoE radius + 1.25t step-out margin
  (or (and sp-ev (exact-integer? uid) (set-member? sp-ev uid))
      (and d-ev (exact-integer? uid) (set-member? d-ev uid))
      low-hp-save?
      transport-evac?
      aoe-hazard?))

(define (l34-emit-engage-or-rally! ctx uid ux uy ex ey eid
                               nearest-enemy-tank
                               zergling-hold-off-pf-siege?
                               tank-supporting-vs-static?
                               unit-should-engage-target?
                               [u #f]
                               [ut #f]
                               [can-hit-target? #t]
                               [edist2 +inf.0]
                               [target-enemy #f])
  (define suppress-attack? (combat-micro-ctx-suppress-attack? ctx))
  (define bo-rally-override? (combat-micro-ctx-bo-rally-override? ctx))
  (define fbo-rally-tx (combat-micro-ctx-fbo-rally-tx ctx))
  (define fbo-rally-ty (combat-micro-ctx-fbo-rally-ty ctx))
  (define bo-rally-tx (combat-micro-ctx-bo-rally-tx ctx))
  (define bo-rally-ty (combat-micro-ctx-bo-rally-ty ctx))
  (define fnat-x (combat-micro-ctx-fnat-x ctx))
  (define fnat-y (combat-micro-ctx-fnat-y ctx))
  (define nat-x (combat-micro-ctx-nat-x ctx))
  (define nat-y (combat-micro-ctx-nat-y ctx))
  (define l34-sc-here (combat-micro-ctx-l34-sc ctx))
  (define cv-staging-here?
    (and (hash? l34-sc-here)
         (hash-ref l34-sc-here 'l25-counter-volley-staging? #f)))
  ;; Loop 64 P0 #1 (`#1724`): Replace hardcoded Main/Nat/3rd ternary with precomputed
  ;; generalized situational fallback anchor (`pick-safe-fallback-point`, cached once/step).
  (define-values (regroup-x regroup-y)
    (let ([fx (and (hash? l34-sc-here) (hash-ref l34-sc-here 'l64-fallback-x #f))]
          [fy (and (hash? l34-sc-here) (hash-ref l34-sc-here 'l64-fallback-y #f))])
      (if (and (real? fx) (real? fy))
          (values fx fy)
          (let* ([fb-pt
                  (pick-safe-fallback-point
                   #:domain 'ground
                   #:group-x fnat-x
                   #:group-y fnat-y
                   #:threat-x (exact->inexact (combat-micro-ctx-enemy-x ctx))
                   #:threat-y (exact->inexact (combat-micro-ctx-enemy-y ctx))
                   #:severity (if (or cv-staging-here? (combat-micro-ctx-enemy-within-14-of-th? ctx)) 'severe 'muster)
                   #:ally-buildings (or (combat-micro-ctx-ally-bldgs ctx) '())
                   #:ally-units (or (combat-micro-ctx-combat-units ctx) '())
                   #:enemy-units (or (combat-micro-ctx-enemy-units ctx) '())
                   #:base-x (combat-micro-ctx-base-x ctx)
                   #:base-y (combat-micro-ctx-base-y ctx)
                   #:nat-x nat-x
                   #:nat-y nat-y
                   #:has-home-base? (not (combat-micro-ctx-skip-build-order? ctx)))])
            (values (car fb-pt) (cdr fb-pt))))))
  (define fregroup-x (exact->inexact regroup-x))
  (define fregroup-y (exact->inexact regroup-y))
  ;; W7-P0-2-rt: Preserve own-main/natural home defense (`enemy-within-14-of-th?`) attack orders
  ;; against `cortex-filter-actions!` truncation behind `econ-acts` macro/camera spam.
  (define home-def-preserve? (combat-micro-ctx-enemy-within-14-of-th? ctx))
  (define (emit-home-safe-atk! act)
    (if home-def-preserve?
        (l34-emit-preserved! ctx act)
        (l34-emit! ctx act)))
  (cond
    [nearest-enemy-tank
     ;; W6-TAC-3: Before kiting away from a Siege Tank line, allow units whose weapon is
     ;; ready to stutter-fire at an enemy ALREADY within weapon range (e.g. Marines screening
     ;; at 3.5t in front of Tanks), preventing 0-DPS `MOVE 16` deaths while preserving
     ;; out-of-range siege-line kiting discipline (`novel-02`).
     (define u-sym-st (or ut (and (hash? u) (unit-type-sym u))))
     (define stats-st (and u-sym-st (fast-unit-combat-stats u-sym-st)))
     (define has-weapon-st?
       (and (hash? stats-st)
            (or (> (hash-ref stats-st 'ground-dps 0.0) 0.0)
                (> (hash-ref stats-st 'air-dps 0.0) 0.0))))
     (define target-flying-st?
       (and (hash? target-enemy)
            (or (eq? (hash-ref target-enemy 'flying #f) #t)
                (eq? (hash-ref target-enemy 'flying? #f) #t)
                (eq? (hash-ref target-enemy 'is-flying #f) #t)
                (fast-unit-is-flying-sym? (unit-type-sym target-enemy)))))
     (define non-free-target-st?
       (not (and (hash? target-enemy)
                 (free-summon-unit-sym? (unit-type-sym target-enemy)))))
     (define fedist2-st
       (cond
         [(flonum? edist2) edist2]
         [(real? edist2) (exact->inexact edist2)]
         [else +inf.0]))
     (define eff-range-st
       (if has-weapon-st?
           (let* ([gr (exact->inexact
                       (or (and (hash? u) (hash-ref u 'ground-range #f))
                           (hash-ref stats-st 'ground-range 0.0)))]
                  [ar (exact->inexact (hash-ref stats-st 'air-range 0.0))]
                  [base-r (let ([r0 (if target-flying-st? ar gr)])
                            (if (fl> r0 0.0) r0 (flmax gr ar)))])
             (fl+ base-r
                  (cond
                    [(and (eq? u-sym-st 'hydralisk) (l34-has-upgrade? ctx 'grooved-spines)) 1.0]
                    [(and (eq? u-sym-st 'colossus) (l34-has-upgrade? ctx 'extended-thermal-lance)) 2.0]
                    [(and (eq? u-sym-st 'phoenix) target-flying-st? (l34-has-upgrade? ctx 'anion-pulse-crystals)) 1.0]
                    [else 0.0])))
           0.0))
     (define raw-w-cd-st (and (hash? u) (hash-ref u 'weapon-cooldown (hash-ref u 'weapon_cooldown 0.0))))
     (define fw-cd-st (if (real? raw-w-cd-st) (exact->inexact raw-w-cd-st) 0.0))
     (define w-period-st (flmax 0.16 (exact->inexact (if (hash? stats-st) (hash-ref stats-st 'weapon-period 1.0) 1.0))))
     (define kite-cd-min-st (flmax 0.22 (fl* 0.38 w-period-st)))
     ;; W11-P0-4-rt + W16-P0-1-rt (`Siege0` 3-Bug Chain / `#16/#17/#13` / 42.9% live AI Arena losses):
     ;; When a fighting force (`>= 4` combat units or defending home) is ALREADY inside active
     ;; Sieged Tank shelling range (`<= 13.5t`), NEVER kite backward at 0 DPS across `9.6t-13.5t`
     ;; into a Tank yo-yo! Commit-rush/fire on targets `<= 14.5t` (closing into Tanks' `2.0t`
     ;; minimum range or killing screening units), while holding/disengaging cleanly OUTSIDE `13.5t`.
     (define tank-x-st (exact->inexact (hash-ref nearest-enemy-tank 'x ex)))
     (define tank-y-st (exact->inexact (hash-ref nearest-enemy-tank 'y ey)))
     (define tank-dx-st (fl- (exact->inexact ux) tank-x-st))
     (define tank-dy-st (fl- (exact->inexact uy) tank-y-st))
     (define tank-d2-st (fl+ (fl* tank-dx-st tank-dx-st) (fl* tank-dy-st tank-dy-st)))
     (define squad-in-siege-shell-zone?
       (and (not zergling-hold-off-pf-siege?)
            (or (combat-micro-ctx-enemy-within-14-of-th? ctx)
                (>= (length (or (combat-micro-ctx-combat-units ctx) '())) 4))
            (fl<= tank-d2-st 182.25)))
     (define stutter-fire-ok?
       (and has-weapon-st?
            can-hit-target?
            eid
            non-free-target-st?
            (cond
              [squad-in-siege-shell-zone?
               ;; Already inside 13.5t Tank splash: commit-rush/attack instead of 0-DPS yo-yo kiting!
               (fl<= fedist2-st 210.25)]
              [(fl<= eff-range-st 1.5)
               (fl<= fedist2-st 20.25)]
              [else
               (let ([fire-r (fl+ eff-range-st 2.0)])
                 (and (fl<= fedist2-st (fl* fire-r fire-r))
                      (fl< fw-cd-st kite-cd-min-st)))])))
     (define ready-st-eid
       (and (not stutter-fire-ok?)
            has-weapon-st?
            (select-ready-disengage-shot-enemy-id
             u-sym-st ux uy (l34-unit-wcd-sec u)
             (if (and (fl> eff-range-st 0.0) (fl<= eff-range-st 0.5)) 1.15 eff-range-st) ; physics: melee center-to-center contact envelope
             (l34-unit-effective-speed ctx u u-sym-st stats-st)
             (or (combat-micro-ctx-enemy-units ctx) '())
             #:urgent-aoe-or-survival? (l34-unit-urgent-survival? ctx u uid ux uy))))
     (cond
       [stutter-fire-ok?
        (emit-home-safe-atk! (list 'attack-unit uid eid))]
       [ready-st-eid
        (emit-home-safe-atk! (list 'attack-unit uid ready-st-eid))]
       [else
        (let-values ([(kx ky)
                      (compute-kite-vector ux uy
                                           (hash-ref nearest-enemy-tank 'x ex)
                                           (hash-ref nearest-enemy-tank 'y ey)
                                           3.0)])
          (l34-emit! ctx (list 'kite uid (l34-quantize-cell-2.5 ctx kx ux) (l34-quantize-cell-2.5 ctx ky uy))))])]
    [zergling-hold-off-pf-siege?
     (define-values (kx ky)
       (compute-kite-vector ux uy
                            (hash-ref zergling-hold-off-pf-siege? 'x ex)
                            (hash-ref zergling-hold-off-pf-siege? 'y ey)
                            3.0))
     (l34-emit! ctx (list 'kite uid (l34-quantize-cell-2.5 ctx kx ux) (l34-quantize-cell-2.5 ctx ky uy)))]
    [tank-supporting-vs-static?
     (define-values (kx ky) (compute-kite-vector ux uy ex ey 2.5))
     (l34-emit! ctx (list 'kite uid (l34-quantize-cell-2.5 ctx kx ux) (l34-quantize-cell-2.5 ctx ky uy)))]
    [(and suppress-attack?
          (not unit-should-engage-target?))
     ;; W2-P0-1: Combat Physics -- Melee units within 8.5 tiles fight instead of turning
     ;; their backs at 0 DPS; ranged units stutter-step (attack-unit when weapon ready
     ;; `w-cd <= 0.15s` in range, kite while on cooldown or within threat radius, pure
     ;; move regroup only safely beyond threat range). Free temporary summons (Locusts)
     ;; remain kited without feeding permanent units.
     (define u-sym (or ut (and (hash? u) (unit-type-sym u))))
     (define stats (and u-sym (fast-unit-combat-stats u-sym)))
     (define has-weapon?
       (and (hash? stats)
            (or (> (hash-ref stats 'ground-dps 0.0) 0.0)
                (> (hash-ref stats 'air-dps 0.0) 0.0))))
     (define target-flying?
       (and (hash? target-enemy)
            (or (eq? (hash-ref target-enemy 'flying #f) #t)
                (eq? (hash-ref target-enemy 'flying? #f) #t)
                (eq? (hash-ref target-enemy 'is-flying #f) #t)
                (fast-unit-is-flying-sym? (unit-type-sym target-enemy)))))
     (define non-free-target?
       (not (and (hash? target-enemy)
                 (free-summon-unit-sym? (unit-type-sym target-enemy)))))
     (define fedist2
       (cond
         [(flonum? edist2) edist2]
         [(real? edist2) (exact->inexact edist2)]
         [else +inf.0]))
     (define eff-range
       (if has-weapon?
           (let* ([gr (exact->inexact
                       (or (and (hash? u) (hash-ref u 'ground-range #f))
                           (hash-ref stats 'ground-range 0.0)))]
                  [ar (exact->inexact (hash-ref stats 'air-range 0.0))]
                  [base-r (let ([r0 (if target-flying? ar gr)])
                            (if (fl> r0 0.0) r0 (flmax gr ar)))])
             (fl+ base-r
                  (cond
                    [(and (eq? u-sym 'hydralisk) (l34-has-upgrade? ctx 'grooved-spines)) 1.0]
                    [(and (eq? u-sym 'colossus) (l34-has-upgrade? ctx 'extended-thermal-lance)) 2.0]
                    [(and (eq? u-sym 'phoenix) target-flying? (l34-has-upgrade? ctx 'anion-pulse-crystals)) 1.0]
                    [else 0.0])))
           0.0))
     (define raw-w-cd (and (hash? u) (hash-ref u 'weapon-cooldown (hash-ref u 'weapon_cooldown 0.0))))
     (define fw-cd (if (real? raw-w-cd) (exact->inexact raw-w-cd) 0.0))
     (define outside-regroup?
       (and (combat-micro-ctx-live-obs? ctx)
            (not (combat-micro-ctx-enemy-within-14-of-th? ctx))
            (not (l34-within-r2? ux uy fregroup-x fregroup-y 144.0 12.0))))
     ;; L20-P0-3 (`OBRet` / `SuicideKite`): Inside owned territory (<= 20t TH / <= 14t building),
     ;; commit focus-fire or stage at choke (`attack-pos regroup`) instead of 0-DPS `kite` loops!
     (define unit-in-owned-territory?
       (and (combat-micro-ctx-live-obs? ctx)
            (or (combat-micro-ctx-enemy-within-14-of-th? ctx)
                (l34-point-in-owned-territory? ctx ux uy))))
     ;; L39-P0-1g + L40-P0-1a (`#896` + `baseline_h2h` Ship-Gate Fix):
     ;; Prevent healthy engaged units from fleeing home into 0-DPS Arena/base-race stalemates,
     ;; STRICTLY gated in full matches with live bases & production so outnumbered squads (`< 0.72x`
     ;; local combat value or `< 3` local units) cleanly retreat & regroup instead of drip-feeding!
     (define u-hp-rat-sup
       (if (hash? u)
           (let* ([hp0 (exact->inexact (+ (hash-ref u 'hp 50.0)
                                          (hash-ref u 'shields (hash-ref u 'shield 0.0))))]
                  [mhp0 (exact->inexact (max 1.0 (+ (hash-ref u 'max-hp (hash-ref u 'health-max 50.0))
                                                    (hash-ref u 'max-shields (hash-ref u 'shield-max 0.0)))))])
             (fl/ hp0 mhp0))
           1.0))
     (define target-is-stealth-detector?
       (and (combat-micro-ctx-ally-has-stealth? ctx)
            (hash? target-enemy)
            (memq (fast-canonical-unit-sym (unit-type-sym target-enemy))
                  '(missile-turret photon-cannon spore-crawler
                    observer observer-siege-mode raven overseer overseer-siege-mode))))
     ;; L59-P2 (`sc2-trn-n17` warped-in Chargelots + mineral-line raiders): Armed units next to
     ;; undefended enemy workers (`scv`/`probe`/`drone`) must engage & kill workers instead of kiting away!
     (define target-is-enemy-worker?
       (and (hash? target-enemy)
            (memq (fast-canonical-unit-sym (unit-type-sym target-enemy)) '(scv probe drone))))
     (define live-th-cnt-mf (or (combat-micro-ctx-live-owned-townhalls ctx) 0))
     (define has-home-base-mf? (and (not (combat-micro-ctx-skip-build-order? ctx)) (> (or live-th-cnt-mf 0) 0)))
     (define mid-fight-clash-engaged?
       (and has-weapon?
            can-hit-target?
            eid
            non-free-target?
            (hash? target-enemy)
            (or target-is-stealth-detector?
                target-is-enemy-worker?
                (eq? (fast-canonical-unit-sym (unit-type-sym target-enemy)) 'queen)
                (and (combat-unit-record? target-enemy)
                     (not (hash-ref target-enemy 'structure? #f))))
            (not (eq? (hash-ref target-enemy 'snapshot? #f) #t))
            (or (not has-home-base-mf?)
                (not (combat-micro-ctx-fog-belief-suppress? ctx)))
            ;; Loop 76 A2 (`k05`/`p13`/`c04`) + Loop 83: When no home economy base exists
            ;; (`live-th-cnt == 0` OR `--no-macro` Arena), keep low-HP and `<= 26t` (`676.0`) units
            ;; clash-engaged instead of triggering passive `'move` off-map! Ladder (`>= 1` TH, macro on)
            ;; preserves exact `>= 30% HP` and `16t`/`18t` thresholds!
            (or (not has-home-base-mf?)
                (fl>= u-hp-rat-sup 0.30))
            (fl<= fedist2 (cond
                            [(not has-home-base-mf?) 676.0]
                            [target-is-enemy-worker? 324.0]
                            [else 256.0]))
            (let* ([sc-mf (combat-micro-ctx-l34-sc ctx)]
                   [has-owned-prod-bldg?
                    (if (and (hash? sc-mf) (hash-has-key? sc-mf 'l40-has-owned-prod-bldg?))
                        (hash-ref sc-mf 'l40-has-owned-prod-bldg?)
                        (let ([res
                               (for/or ([b (in-list (or (combat-micro-ctx-ally-bldgs ctx) '()))])
                                 (and (hash? b)
                                      (memq (fast-canonical-structure-sym (unit-type-sym b))
                                            '(hatchery lair hive
                                              gateway warp-gate robotics-facility stargate
                                              barracks factory starport))
                                      #t))])
                          (when (hash? sc-mf)
                            (hash-set! sc-mf 'l40-has-owned-prod-bldg? res))
                          res))])
              (or (not has-home-base-mf?)
                  (not has-owned-prod-bldg?)
                  (let ([cus (or (combat-micro-ctx-combat-units ctx) '())])
                    (and (or (>= (length cus) 3) (and target-is-enemy-worker? (>= (length cus) 1)))
                         (real? ux) (real? uy)
                         (let* ([fux (exact->inexact ux)]
                                [fuy (exact->inexact uy)]
                                [la-pair
                                 (for/fold ([cnt 0] [val 0.0] #:result (cons cnt val))
                                           ([au (in-list cus)]
                                            #:when (and (hash? au)
                                                        (real? (hash-ref au 'x #f))
                                                        (real? (hash-ref au 'y #f))))
                                   (define dx (fl- fux (exact->inexact (hash-ref au 'x 9999.0))))
                                   (define dy (fl- fuy (exact->inexact (hash-ref au 'y 9999.0))))
                                   (if (fl<= (fl+ (fl* dx dx) (fl* dy dy)) 256.0)
                                       (values (add1 cnt)
                                               (fl+ val (exact->inexact (fast-res-cost-50 (unit-type-sym au)))))
                                       (values cnt val)))]
                                [local-ally-cnt (car la-pair)]
                                [local-ally-combat-val (cdr la-pair)]
                                [local-enemy-combat-val
                                 (if (or (>= local-ally-cnt 3) (and target-is-enemy-worker? (>= local-ally-cnt 1)))
                                     (for/fold ([ev 0.0])
                                               ([eu (in-list (or (combat-micro-ctx-enemy-units ctx) '()))]
                                                #:when (and (hash? eu)
                                                            (combat-unit-record? eu)
                                                            (not (hash-ref eu 'structure? #f))
                                                            (not (eq? (hash-ref eu 'snapshot? #f) #t))
                                                            (real? (hash-ref eu 'x #f))
                                                            (real? (hash-ref eu 'y #f))))
                                       (define eut (fast-canonical-unit-sym (unit-type-sym eu)))
                                       (if (or (free-summon-unit-sym? eut)
                                               (memq eut '(drone probe scv overlord overseer observer larva egg)))
                                           ev
                                           (let ([dx (fl- fux (exact->inexact (hash-ref eu 'x 9999.0)))]
                                                 [dy (fl- fuy (exact->inexact (hash-ref eu 'y 9999.0)))])
                                             (if (fl<= (fl+ (fl* dx dx) (fl* dy dy)) 256.0)
                                                 (fl+ ev (exact->inexact (fast-res-cost-50 eut)))
                                                 ev))))
                                     +inf.0)])
                           (if target-is-enemy-worker?
                               (and (>= local-ally-cnt 1)
                                    (fl>= local-ally-combat-val local-enemy-combat-val))
                               (and (>= local-ally-cnt 3)
                                    (fl> local-enemy-combat-val 0.0)
                                    (fl>= local-ally-combat-val
                                          (fl* 0.72 local-enemy-combat-val)))))))))))
     (define sup-ready-shot-eid
       (and has-weapon?
            (not cv-staging-here?)
            (select-ready-disengage-shot-enemy-id
             u-sym ux uy (l34-unit-wcd-sec u)
             (let ([base-r (if (and (fl> eff-range 0.0) (fl<= eff-range 0.5)) 1.15 eff-range)]) ; physics: melee center-to-center contact envelope
               (if outside-regroup? (flmin base-r 2.5) base-r)) ; physics: <= 2.5t point-blank contact only while rallying to regroup
             (l34-unit-effective-speed ctx u u-sym stats)
             (or (combat-micro-ctx-enemy-units ctx) '())
             #:urgent-aoe-or-survival? (l34-unit-urgent-survival? ctx u uid ux uy))))
     (cond
       ;; Melee armed unit: fight within <= 8.5 tiles (or <= 14.0t inside owned territory or
       ;; active mid-fight clash, or <= 14.5t inside active Tank shell zone with >= 4 units & no PF!), stage/regroup beyond
       [(and has-weapon? (fl<= eff-range 1.5))
        (define melee-tank-dive?
          (and can-hit-target? eid non-free-target?
               (l34-no-local-enemy-pf? (combat-micro-ctx-enemy-pf-list ctx) ux uy 14.0)
               (>= (length (or (combat-micro-ctx-combat-units ctx) '())) 4)
               (fl<= fedist2 210.25)
               (or (and (hash? target-enemy)
                        (eq? (fast-canonical-unit-sym (unit-type-sym target-enemy)) 'siege-tank-sieged))
                   (for/or ([st (in-list (or (combat-micro-ctx-enemy-sieged-tanks-near ctx) '()))])
                     (l34-within-r2? ux uy (hash-ref st 'x 9999.0) (hash-ref st 'y 9999.0) 210.25 14.5)))))
        (define melee-ranged-pursuer-commit?
          (and can-hit-target? eid non-free-target?
               (>= (length (or (combat-micro-ctx-combat-units ctx) '())) 4)
               (fl<= fedist2 90.25)
               (hash? target-enemy)
               (let* ([est (fast-unit-combat-stats (unit-type-sym target-enemy))]
                      [egr (if (hash? est) (exact->inexact (hash-ref est 'ground-range 0.0)) 0.0)])
                 (fl> egr 1.5))))
        (cond
          [(or melee-tank-dive?
               melee-ranged-pursuer-commit?
               (and mid-fight-clash-engaged?
                    (fl<= fedist2 (cond
                                    [(not has-home-base-mf?) 676.0]
                                    [target-is-enemy-worker? 324.0]
                                    [else 196.0])))
               (and can-hit-target? eid non-free-target?
                    (fl<= fedist2 (if unit-in-owned-territory? 196.0 72.25))))
           (emit-home-safe-atk! (list 'attack-unit uid eid))]
          [sup-ready-shot-eid
           (emit-home-safe-atk! (list 'attack-unit uid sup-ready-shot-eid))]
          [(and unit-in-owned-territory? (not (l34-within-r2? ux uy fregroup-x fregroup-y 100.0 10.0)))
           (l34-emit! ctx (list 'attack-pos uid regroup-x regroup-y))]
          [unit-in-owned-territory?
           ;; L26-P0-3 (`DRIP_FEED` root cause!): Never march a suppressed unit off our Natural/Main
           ;; staging point (`<= 10t` of regroup) to `attack-unit` a distant enemy across the map or
           ;; at a conceded outer expansion while `cv-staging-here?` is active!
           (when (and can-hit-target? eid non-free-target?
                      (or (fl<= fedist2 (if cv-staging-here? 256.0 400.0))
                          (and (not cv-staging-here?)
                               (l34-point-in-owned-territory? ctx ex ey))))
             (emit-home-safe-atk! (list 'attack-unit uid eid)))]
          [(and outside-regroup? (fl> fedist2 121.0))
           (l34-emit! ctx (list 'move uid (l34-quantize-cell-2.5 ctx regroup-x ux) (l34-quantize-cell-2.5 ctx regroup-y uy)))]
          [else
           (define-values (kx ky) (compute-kite-vector ux uy ex ey 4.0))
           (l34-emit! ctx (list 'kite uid (l34-quantize-cell-2.5 ctx kx ux) (l34-quantize-cell-2.5 ctx ky uy)))])]
       ;; Ranged armed unit (W3-TAC-3 + W4-TAC-3 + W5-TAC-5): fire when weapon ready/nearly-ready up to
       ;; `eff-range + 2.5` (or `eff-range + 4.5` when protecting nearby channeling casters like Sniping
       ;; Ghosts or supporting a competitive committed frontline so Bio never flees behind sniping Ghosts!);
       ;; step back <= 2.0t on longer cooldown inside threat range.
       [(and has-weapon? (fl> eff-range 1.5))
        (define sc-coh (combat-micro-ctx-l34-sc ctx))
        (define coh-info
          (or (hash-ref sc-coh 'w5-cohesion-info #f)
              (let* ([slocks (combat-micro-ctx-snipe-locked-tags ctx)]
                     [w3h (combat-micro-ctx-wave3-handled-tags ctx)]
                     [w3m (combat-micro-ctx-wave3-marauder-target-tags ctx)]
                     [our-sup (let ([s (combat-micro-ctx-live-combat-supply ctx)])
                                (if (real? s) (exact->inexact s) 0.0))]
                     [e-combat-pts
                      (for/fold ([tot 0.0] [pts '()] #:result (cons tot pts))
                                ([e (in-list (combat-micro-ctx-enemy-units ctx))]
                                 #:when (and (hash? e) (combat-unit-record? e)))
                        (define et (fast-canonical-unit-sym (unit-type-sym e)))
                        (if (or (free-summon-unit-sym? et)
                                (memq et '(drone probe scv overlord overseer observer larva egg)))
                            (values tot pts)
                            (let ([ex0 (hash-ref e 'x #f)] [ey0 (hash-ref e 'y #f)])
                              (values (fl+ tot (flmax 0.5 (exact->inexact (sc2-supply-cost et 1))))
                                      (if (and (real? ex0) (real? ey0))
                                          (cons (cons (exact->inexact ex0) (exact->inexact ey0)) pts)
                                          pts)))))]
                     [e-sup (car e-combat-pts)]
                     [e-pts (cdr e-combat-pts)]
                     [competitive? (and (fl>= our-sup 10.0) (fl> e-sup 0.0) (fl>= our-sup (fl* 0.85 e-sup)))]
                     ;; W5-TAC-5 + W7-TAC-2: Collect frontline allies already committed to
                     ;; firing/channeling (Sniping Ghosts, committing Marauders/Zealots/etc.)
                     ;; so trailing ranged Bio (`1t` behind) supports them instead of splitting off!
                     [chan-pts
                      (for/list ([au (in-list (combat-micro-ctx-ally-units ctx))]
                                 #:when (and (hash? au)
                                             (real? (hash-ref au 'x #f))
                                             (real? (hash-ref au 'y #f))
                                             (let ([aid (hash-ref au 'id -1)]
                                                   [aut (unit-type-sym au)])
                                               (or (and slocks (set-member? slocks aid))
                                                   (and w3m (set-member? w3m aid))
                                                   (and competitive?
                                                        w3h (set-member? w3h aid)
                                                        (memq aut '(ghost marauder zealot ultralisk archon high-templar)))
                                                   (and (pair? e-pts)
                                                        (memq aut '(marauder zealot ultralisk archon ghost high-templar immortal))
                                                        (let* ([ast (fast-unit-combat-stats aut)]
                                                               [agr (if (hash? ast) (exact->inexact (hash-ref ast 'ground-range 0.0)) 0.0)]
                                                               [awp (flmax 0.16 (exact->inexact (if (hash? ast) (hash-ref ast 'weapon-period 1.0) 1.0)))]
                                                               [akmin (flmax 0.22 (fl* 0.38 awp))]
                                                               [arawcd (hash-ref au 'weapon-cooldown (hash-ref au 'weapon_cooldown 0.0))]
                                                               [acd (if (real? arawcd) (exact->inexact arawcd) 0.0)]
                                                               [afire-r (if (fl<= agr 1.5) 8.5 (fl+ agr 2.5))]
                                                               [afire-r2 (fl* afire-r afire-r)]
                                                               [aux (exact->inexact (hash-ref au 'x 0.0))]
                                                               [auy (exact->inexact (hash-ref au 'y 0.0))])
                                                          (and (fl> agr 0.0)
                                                               (or (fl<= agr 1.5) (fl< acd akmin))
                                                               (for/or ([ep (in-list e-pts)])
                                                                 (define dx (fl- aux (car ep)))
                                                                 (define dy (fl- auy (cdr ep)))
                                                                 (fl<= (fl+ (fl* dx dx) (fl* dy dy)) afire-r2)))))))))
                        (cons (exact->inexact (hash-ref au 'x 0.0))
                              (exact->inexact (hash-ref au 'y 0.0))))]
                     [res (cons competitive? chan-pts)])
                (hash-set! sc-coh 'w5-cohesion-info res)
                res)))
        (define melee-engaged-14? (l34-friendly-melee-engaged-near? ctx ux uy 14.0))
        (define protect-committed-ally?
          (or melee-engaged-14?
              (and (pair? (cdr coh-info))
                   (real? ux) (real? uy)
                   (let ([fux (exact->inexact ux)]
                         [fuy (exact->inexact uy)])
                     (for/or ([pt (in-list (cdr coh-info))])
                       (define dx (fl- fux (car pt)))
                       (define dy (fl- fuy (cdr pt)))
                       (fl<= (fl+ (fl* dx dx) (fl* dy dy)) 100.0))))))
        (define fire-r (fl+ eff-range (if melee-engaged-14? 8.0 (if protect-committed-ally? 4.5 2.5))))
        (define fire-r2 (fl* fire-r fire-r))
        (define threat-r (flmax (fl+ eff-range 3.0) 11.0))
        (define threat-r2 (fl* threat-r threat-r))
        (define w-period
          (flmax 0.16 (exact->inexact (if (hash? stats) (hash-ref stats 'weapon-period 1.0) 1.0))))
        (define u-spd-sup
          (exact->inexact (if (hash? stats) (hash-ref stats 'speed 3.15) 3.15)))
        (define faster-melee-near-sup?
          (and (real? ux) (real? uy)
               (let ([fux (exact->inexact ux)] [fuy (exact->inexact uy)])
                 (for/or ([e (in-list (or (combat-micro-ctx-enemy-units ctx) '()))])
                   (and (hash? e)
                        (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f))
                        (let* ([est (fast-unit-combat-stats (unit-type-sym e))]
                               [egd (if (hash? est) (exact->inexact (hash-ref est 'ground-dps 0.0)) 0.0)]
                               [egr (if (hash? est) (exact->inexact (hash-ref est 'ground-range 0.0)) 0.0)]
                               [espd (if (hash? est) (exact->inexact (hash-ref est 'speed 3.15)) 3.15)])
                          (and (fl> egd 0.0)
                               (fl<= egr 1.5)
                               (fl>= espd u-spd-sup)
                               (let ([dx (fl- fux (exact->inexact (hash-ref e 'x 9999.0)))]
                                     [dy (fl- fuy (exact->inexact (hash-ref e 'y 9999.0)))])
                                 (fl<= (fl+ (fl* dx dx) (fl* dy dy)) 12.25)))))))))
        (define kite-cd-min (flmax 0.22 (fl* (if faster-melee-near-sup? 0.62 0.45) w-period)))
        ;; L31-P0-3 (`t07` SP `1a/45m` & `p01` `0.42x`): When a fighting squad (`>= 4` combat units)
        ;; is in active close fire (`<= 9.5t`) against equal/longer-range OR faster ranged pursuers,
        ;; commit-fire instead of 0-DPS backward kiting!
        (define active-close-ranged-pursuer-sup?
          (and can-hit-target? eid non-free-target?
               (>= (length (or (combat-micro-ctx-combat-units ctx) '())) 4)
               (fl<= fedist2 90.25)
               (real? ux) (real? uy)
               (let ([fux (exact->inexact ux)]
                     [fuy (exact->inexact uy)]
                     [u-fly-s? (and u-sym (fast-unit-is-flying-sym? u-sym))])
                 (for/or ([e (in-list (or (combat-micro-ctx-enemy-units ctx) '()))])
                   (and (hash? e)
                        (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f))
                        (let ([dx (fl- fux (exact->inexact (hash-ref e 'x 9999.0)))]
                              [dy (fl- fuy (exact->inexact (hash-ref e 'y 9999.0)))])
                          (and (fl<= (fl+ (fl* dx dx) (fl* dy dy)) 90.25)
                               (let* ([est (fast-unit-combat-stats (unit-type-sym e))]
                                      [egr (if (hash? est) (exact->inexact (hash-ref est 'ground-range 0.0)) 0.0)]
                                      [ear (if (hash? est) (exact->inexact (hash-ref est 'air-range 0.0)) 0.0)]
                                      [ewr (if u-fly-s? ear egr)]
                                      [espd (if (hash? est) (exact->inexact (hash-ref est 'speed 3.15)) 3.15)])
                                 (and (fl> ewr 1.5)
                                      (or (fl>= ewr eff-range)
                                          (fl> espd u-spd-sup)))))))))))
        ;; W9-P0-2-rt / W10-P0-3-rt / W11-P0-4-rt / W16-P0-1-rt / W18-P0-3-rt (`Siege0DPS`):
        ;; When trapped inside active Sieged Tank (<=14.5t), Colossus (<=11.5t), or Tempest/Capital (<=18.5t)
        ;; firing arcs (including against their Marine/Stalker screeners!), commit-close & attack
        ;; instead of 0-DPS backward kiting!
        (define in-tank-shell-zone-sup?
          (and (pair? (or (combat-micro-ctx-enemy-sieged-tanks-near ctx) '()))
               (l34-no-local-enemy-pf? (combat-micro-ctx-enemy-pf-list ctx) ux uy 14.0)
               (>= (length (or (combat-micro-ctx-combat-units ctx) '())) 4)
               (for/or ([st (in-list (combat-micro-ctx-enemy-sieged-tanks-near ctx))])
                 (l34-within-r2? ux uy (hash-ref st 'x 9999.0) (hash-ref st 'y 9999.0) 210.25 14.5))))
        ;; Loop 68 B4: Extend Tempest/Capital-Air closure radius (`18.5->22.0t` / `484.0`) for
        ;; AA-capable units and allow dedicated AA flyers to dive at `>= 2` (ground AA `>= 3`),
        ;; strictly preserving ground-vs-ground `< 0.85x` disengage below!
        (define sup-has-air-dps?
          (and (hash? stats)
               (fl> (exact->inexact (hash-ref stats 'air-dps 0.0)) 0.0)))
        (define sup-dedicated-aa-flyer?
          (and (memq u-sym '(viking-fighter corruptor void-ray phoenix tempest)) #t))
        (define in-colossus-or-capital-zone-sup?
          (and (>= (length (or (combat-micro-ctx-combat-units ctx) '()))
                   (if sup-dedicated-aa-flyer? 2 4))
               (for/or ([e (in-list (or (combat-micro-ctx-enemy-units ctx) '()))])
                 (and (hash? e)
                      (let ([es (fast-canonical-unit-sym (unit-type-sym e))])
                        (cond
                          [(eq? es 'colossus)
                           (l34-within-r2? ux uy (hash-ref e 'x 9999.0) (hash-ref e 'y 9999.0) 132.25 11.5)]
                          [(memq es '(tempest carrier brood-lord broodlord battlecruiser))
                           (if sup-has-air-dps?
                               (l34-within-r2? ux uy (hash-ref e 'x 9999.0) (hash-ref e 'y 9999.0) 484.0 22.0)
                               (l34-within-r2? ux uy (hash-ref e 'x 9999.0) (hash-ref e 'y 9999.0) 342.25 18.5))]
                          [else #f]))))))
        (define target-is-cap-air-sup?
          (and (hash? target-enemy)
               (memq (fast-canonical-unit-sym (unit-type-sym target-enemy))
                     '(tempest carrier brood-lord broodlord battlecruiser))
               #t))
        (define capital-siege-dive?
          (and can-hit-target? eid non-free-target?
               (hash? target-enemy)
               (let ([tsym (fast-canonical-unit-sym (unit-type-sym target-enemy))])
                 (or (and target-is-cap-air-sup?
                          (fl<= fedist2 (if sup-has-air-dps? 484.0 342.25))
                          (>= (length (or (combat-micro-ctx-combat-units ctx) '()))
                              (if sup-dedicated-aa-flyer? 2 3)))
                     (and (eq? tsym 'colossus)
                          (fl<= fedist2 144.0)
                          (>= (length (or (combat-micro-ctx-combat-units ctx) '())) 3))
                     (and (eq? tsym 'siege-tank-sieged)
                          (l34-no-local-enemy-pf? (combat-micro-ctx-enemy-pf-list ctx) ux uy 14.0)
                          (fl<= fedist2 210.25)
                          (>= (length (or (combat-micro-ctx-combat-units ctx) '())) 4))
                     (and (or in-tank-shell-zone-sup? in-colossus-or-capital-zone-sup?)
                          (fl<= fedist2 (if (and target-is-cap-air-sup? sup-has-air-dps?) 484.0 210.25)))))))
        (cond
          [(or capital-siege-dive?
               active-close-ranged-pursuer-sup?
               (and can-hit-target? eid non-free-target?
                    (fl<= fedist2 fire-r2)
                    (fl< fw-cd kite-cd-min)))
           (emit-home-safe-atk! (list 'attack-unit uid eid))]
          [sup-ready-shot-eid
           (emit-home-safe-atk! (list 'attack-unit uid sup-ready-shot-eid))]
          ;; L20-P0-3 (`OBRet` / `SuicideKite`): Inside owned territory, hold firing line or stage
          ;; at choke instead of kiting backward out of range in infinite 0-DPS loops!
          [(and unit-in-owned-territory?
                can-hit-target? eid non-free-target?
                (fl<= fedist2 (fl* (fl+ eff-range 4.0) (fl+ eff-range 4.0))))
           (define close-dive-r (flmax 2.5 (fl- eff-range 1.5)))
           (if (fl<= fedist2 (fl* close-dive-r close-dive-r))
               (let-values ([(kx ky) (compute-kite-vector ux uy ex ey 1.5)])
                 (l34-emit! ctx (list 'kite uid (safe-coord kx ux) (safe-coord ky uy))))
               (emit-home-safe-atk! (list 'attack-unit uid eid)))]
          [(and unit-in-owned-territory?
                (not (l34-within-r2? ux uy fregroup-x fregroup-y 100.0 10.0)))
           (l34-emit! ctx (list 'attack-pos uid regroup-x regroup-y))]
          [unit-in-owned-territory?
           ;; L26-P0-3 (`DRIP_FEED` root cause!) + Loop 68 B4: Never march a suppressed unit off
           ;; staging to chase distant ground enemies while `cv-staging-here?`, EXCEPT AA-capable
           ;; defenders engaging range-14 capital air (`<= 22.0t` / `484.0`)!
           (when (and can-hit-target? eid non-free-target?
                      (or (fl<= fedist2 (if (and target-is-cap-air-sup? sup-has-air-dps?)
                                            484.0
                                            (if cv-staging-here? 256.0 400.0)))
                          (and (not cv-staging-here?)
                               (l34-point-in-owned-territory? ctx ex ey))))
             (emit-home-safe-atk! (list 'attack-unit uid eid)))]
          ;; L39-P0-1g (`#896`): While actively engaged against live enemy combat units in the same
          ;; clash (`<= 16t`, or `<= 26t` when `live-th-cnt == 0`), NEVER flee `> 12t` back home (`move regroup`)
          ;; into fog stalemate! Preserve `kite` inside `threat-r` (Suite 49 / `novel-88`) and re-engage once past `threat-r`.
          [(and mid-fight-clash-engaged?
                (or (fl> fedist2 threat-r2)
                    (and (not has-home-base-mf?) (fl< fw-cd kite-cd-min))))
           (emit-home-safe-atk! (list 'attack-unit uid eid))]
          [(and outside-regroup? (fl> fedist2 threat-r2))
           ;; Loop 65F/65G (`#1922`/`#1930`/`#1938`) + Loop 76 A2 + Loop 83: Emit `'attack-pos`
           ;; (NOT passive `'move`) when no home economy base exists within `<= 26t` (`676.0`) OR
           ;; for competitive/winning squads (`ratio >= 0.85`, with `l65f-sieged-tank-disengage?`
           ;; strictly gated on `has-home-base-mf?` AND `ratio < 0.95`!), keeping clean `'move`
           ;; disengages for ALL `< 0.85x` outgunned ladder withdrawals with `>= 1` TH!
           (define l65f-ds (combat-micro-ctx-door-state ctx))
           (define l65f-fr (combat-micro-ctx-frame ctx))
           (define l65f-ratio
             (if (hash? l34-sc-here)
                 (exact->inexact (hash-ref l34-sc-here 'l65f-strength-ratio 1.0))
                 1.0))
           (define l65f-outgunned? (and has-home-base-mf? (fl< l65f-ratio 0.85)))
           (define l65f-sieged-tank-disengage?
             (and has-home-base-mf?
                  (fl< l65f-ratio 0.95)
                  (or (pair? (or (combat-micro-ctx-enemy-sieged-tanks-near ctx) '()))
                      (for/or ([e (in-list (or (combat-micro-ctx-enemy-units ctx) '()))])
                        (and (hash? e)
                             (not (eq? (hash-ref e 'snapshot? #f) #t))
                             (memq (fast-canonical-unit-sym (unit-type-sym e))
                                   '(siege-tank-sieged lurker-burrowed lurker-mp-burrowed))
                             (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f))
                             (fl<= (fast-dist2d (exact->inexact ux) (exact->inexact uy)
                                                (exact->inexact (hash-ref e 'x 9999.0))
                                                (exact->inexact (hash-ref e 'y 9999.0)))
                                   22.0))))))
           (define l65f-target-is-combat?
             (and (hash? target-enemy)
                  (or (combat-unit-record? target-enemy)
                      (eq? (fast-canonical-unit-sym (unit-type-sym target-enemy)) 'queen))
                  (not (hash-ref target-enemy 'structure? #f))))
           (define l65f-last-cf
             (and (hash? l65f-ds) (hash-ref l65f-ds 'l65f-last-contact-frame #f)))
           (define l65f-post-contact?
             (and (exact-integer? l65f-last-cf)
                  (>= l65f-fr l65f-last-cf)
                  (<= (- l65f-fr l65f-last-cf) 32)))
           (define l65f-regroup-cmd
             (if (or (and (not has-home-base-mf?) (fl<= fedist2 676.0))
                     (and (not l65f-outgunned?)
                          (not l65f-sieged-tank-disengage?)
                          (or (and (fl<= fedist2 484.0) (or l65f-target-is-combat? l65f-post-contact?))
                              protect-committed-ally?)))
                 'attack-pos
                 'move))
           (l34-emit! ctx (list l65f-regroup-cmd uid (l34-quantize-cell-2.5 ctx regroup-x ux) (l34-quantize-cell-2.5 ctx regroup-y uy)))]
          [else
           ;; Loop 76B A4 (`#2388`, `p03`/`b04` Squad-Cohesive Stalker Kite): Strictly scoped
           ;; to `0`-TH arena/skirmish (`= live-th-cnt-mf 0`) so arena Stalkers avoid corners
           ;; while `> 0`-TH ladder Stalkers keep clean home/regroup-directed kiting!
           (define-values (kx ky)
             (if (and (eq? u-sym 'stalker)
                      (fl> fw-cd 0.12)
                      (combat-micro-ctx-live-obs? ctx)
                      (= live-th-cnt-mf 0))
                 (l34-cohesive-stalker-kite-pt ctx ux uy ex ey 2.0)
                 (compute-kite-vector ux uy ex ey 2.0)))
           (l34-emit! ctx (list 'kite uid (safe-coord kx ux) (safe-coord ky uy)))])]
       ;; Unarmed / spellcaster fallback
       [(and outside-regroup?
             (real? ex) (real? ey)
             (not (l34-within-r2? ux uy (exact->inexact ex) (exact->inexact ey) 225.0 15.0)))
        (l34-emit! ctx (list 'move uid (l34-quantize-cell-2.5 ctx regroup-x ux) (l34-quantize-cell-2.5 ctx regroup-y uy)))]
       [else
        (define-values (kx ky) (compute-kite-vector ux uy ex ey 4.0))
        (l34-emit! ctx (list 'kite uid (l34-quantize-cell-2.5 ctx kx ux) (l34-quantize-cell-2.5 ctx ky uy)))])]
    [(and unit-should-engage-target? eid)
     ;; Loop 65D (`#1891`/`#1892` Gap C3): Restore `(not home-def-preserve?)` so `<= 14t` TownHall
     ;; home defense uses direct `(attack-unit uid eid)` focus-fire (keeping all mid-map concave wins
     ;; intact!). Also require zero visible non-snapshot enemy combat within `<= 18.0t` before blind-uphill `'move`.
     (define l64-def-muster-here?
       (and (hash? l34-sc-here)
            (hash-ref l34-sc-here 'l64-defensive-muster-active? #f)))
     ;; Loop 79 B3: Keep strict binary Carrier focus (`'carrier-snipe` -> direct `attack-unit` on
     ;; Carrier; `'interceptor-burn` -> direct `attack-unit` on Interceptor) so SC2 `attack-pos`
     ;; never redirects Carrier-sniping units onto Interceptors!
     (define l79-carrier-focus-direct?
       (and (hash? l34-sc-here)
            (hash? target-enemy)
            (let ([cm (hash-ref l34-sc-here 'l79-carrier-mode 'none)]
                  [et (fast-canonical-unit-sym (unit-type-sym target-enemy))])
              (or (and (eq? cm 'carrier-snipe) (eq? et 'carrier))
                  (and (eq? cm 'interceptor-burn) (eq? et 'interceptor))))))
     (define pos-ctx-eng
       (and (combat-micro-ctx-live-obs? ctx)
            (not home-def-preserve?)
            (not l64-def-muster-here?)
            (not l79-carrier-focus-direct?)
            (hash? u)
            (hash? l34-sc-here)
            (hash-ref l34-sc-here 'l58-pos-ctx #f)))
     (define pos-dispatched?
       (and pos-ctx-eng
            (let* ([u-sym-p (or ut (unit-type-sym u))]
                   [st-p (and u-sym-p (fast-unit-combat-stats u-sym-p))]
                   [wr-p (if (hash? st-p)
                             (flmax (exact->inexact (or (hash-ref u 'ground-range #f)
                                                        (hash-ref st-p 'ground-range 0.0)))
                                    (exact->inexact (hash-ref st-p 'air-range 0.0)))
                             5.0)]
                   [prev-ehp-ht (hash-ref l34-sc-here 'l65-prev-ehp-ht #f)]
                   [prev-ehp (and (hash? prev-ehp-ht) (hash-ref prev-ehp-ht uid #f))]
                   [cur-ehp (fl+ (exact->inexact (hash-ref u 'hp (hash-ref u 'health 0.0)))
                                 (exact->inexact (hash-ref u 'shields (hash-ref u 'shield 0.0))))]
                   [u-took-dmg? (and (real? prev-ehp)
                                     (fl< cur-ehp (fl- (exact->inexact prev-ehp) 0.5)))]
                   [uh-pt-v (hash-ref l34-sc-here 'l65-uphill-blind-pt #f)]
                   [u-near-uh-siege?
                    (and (vector? uh-pt-v)
                         (or (pair? (combat-pos-ctx-enemy-uphill-siege pos-ctx-eng))
                             (and (eq? (hash-ref (combat-micro-ctx-obs ctx) 'uphill-blind-fire? #f) #t)
                                  (fl>= (fl- (vector-ref uh-pt-v 2)
                                             (exact->inexact (hash-ref u 'z (hash-ref u 'pos-z (combat-micro-ctx-our-z-early ctx)))))
                                        1.5)))
                         (fl<= (fast-dist2d (exact->inexact ux) (exact->inexact uy)
                                            (vector-ref uh-pt-v 0) (vector-ref uh-pt-v 1))
                               14.0))]
                   [u-vis-enemy-combat-near?
                    (for/or ([e (in-list (or (combat-micro-ctx-enemy-units ctx) '()))])
                      (and (hash? e)
                           (not (eq? (hash-ref e 'snapshot? #f) #t))
                           (eqv? (hash-ref e 'display-type 1) 1)
                           (or (combat-unit-record? e)
                               (memq (fast-canonical-unit-sym (unit-type-sym e)) '(queen queen-burrowed)))
                           (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f))
                           (fl<= (fast-dist2d (exact->inexact ux) (exact->inexact uy)
                                              (exact->inexact (hash-ref e 'x 9999.0))
                                              (exact->inexact (hash-ref e 'y 9999.0)))
                                 18.0)))])
              (define-values (br-x br-y)
                (if (and (not home-def-preserve?)
                         u-took-dmg?
                         u-near-uh-siege?
                         (not u-vis-enemy-combat-near?)
                         (not (memq 'stimpack (hash-ref u 'buffs '()))))
                    (compute-blind-uphill-retreat-pt
                     pos-ctx-eng u
                     #:prev-hp prev-ehp
                     #:under-fire? u-took-dmg?
                     #:enemy-units (or (combat-micro-ctx-enemy-units ctx) '())
                     #:uphill-target-x (and (vector? uh-pt-v) (vector-ref uh-pt-v 0))
                     #:uphill-target-y (and (vector? uh-pt-v) (vector-ref uh-pt-v 1))
                     #:uphill-z (and u-near-uh-siege? (vector-ref uh-pt-v 2))
                     #:weapon-range wr-p)
                    (values #f #f)))
              (cond
                [(and br-x br-y)
                 (l34-emit-preserved! ctx (list 'move uid (safe-coord br-x ux) (safe-coord br-y uy)))
                 #t]
                [else
                 (define-values (uh-x uh-y) (all-race-uphill-ramp-hold-pt pos-ctx-eng u))
                 (cond
                   [(and uh-x uh-y)
                    (emit-home-safe-atk! (list 'attack-pos uid (safe-coord uh-x ux) (safe-coord uh-y uy)))
                    #t]
                   [(and can-hit-target?
                         (let ([wht (hash-ref l34-sc-here 'wounded-focus-tags #f)])
                           (and (hash? wht) (hash-ref wht uid #f))))
                    #f]
                   [else
                    (define melee-sync-advance?
                      (and (fl> wr-p 1.5)
                           (l34-friendly-melee-engaged-near? ctx ux uy 14.0)
                           (fl> (fast-dist2d (exact->inexact ux) (exact->inexact uy)
                                             (exact->inexact ex) (exact->inexact ey))
                                (flmax 2.5 (fl- wr-p 0.5)))))
                    (define-values (ftb-x ftb-y)
                      (if melee-sync-advance?
                          (values #f #f)
                          (compute-front-to-back-advance-pt pos-ctx-eng u ex ey wr-p)))
                    (cond
                      [(and ftb-x ftb-y)
                       ;; L58 BUG #3b: Always emit `'attack-pos` (never `'move`!) on front-to-back advance.
                       (emit-home-safe-atk! (list 'attack-pos uid (safe-coord ftb-x ux) (safe-coord ftb-y uy)))
                       #t]
                      [else
                       (define enemy-list-eng (or (combat-micro-ctx-enemy-units ctx) '()))
                       (define-values (lb-x lb-y _lb-move?)
                         (compute-ling-bane-two-corridor-flank-pt
                          pos-ctx-eng u enemy-list-eng
                          #:pathable? (lambda (px py) (l34-wing-point-pathable? ctx px py))))
                       (cond
                         [(and lb-x lb-y)
                          (emit-home-safe-atk! (list 'attack-pos uid (safe-coord lb-x ux) (safe-coord lb-y uy)))
                          #t]
                         [else
                          (define-values (zw-x zw-y _zw-move?)
                            (compute-zerg-surround-wing-pt pos-ctx-eng u enemy-list-eng))
                          (cond
                            [(and zw-x zw-y (l34-wing-point-pathable? ctx zw-x zw-y))
                             (emit-home-safe-atk! (list 'attack-pos uid (safe-coord zw-x ux) (safe-coord zw-y uy)))
                             #t]
                            [else
                             (define-values (sp-x sp-y)
                               (if melee-sync-advance?
                                   (values #f #f)
                                   (compute-pre-contact-splash-arc-pt pos-ctx-eng u ex ey wr-p)))
                             (cond
                               [(and sp-x sp-y (l34-wing-point-pathable? ctx sp-x sp-y))
                                (emit-home-safe-atk! (list 'attack-pos uid (safe-coord sp-x ux) (safe-coord sp-y uy)))
                                #t]
                               [else
                                (define-values (cc-x cc-y)
                                  (let-values ([(x1 y1) (compute-lateral-concave-spread-pt pos-ctx-eng u ex ey wr-p)])
                                    (if (and x1 y1)
                                        (values x1 y1)
                                        (compute-in-combat-concave-step-pt pos-ctx-eng u ex ey wr-p))))
                                ;; When friendly melee is actively engaged within 14t, NEVER accept a concave
                                ;; waypoint that leaves a ranged unit outside weapon firing range (`wr - 0.5`)!
                                (define cc-in-range-ok?
                                  (or (not melee-sync-advance?)
                                      (and cc-x cc-y
                                           (fl<= (fast-dist2d cc-x cc-y (exact->inexact ex) (exact->inexact ey))
                                                 (flmax 3.0 (fl- wr-p 0.5)))))) ; physics: wr - 0.5t firing envelope
                                (if (and cc-x cc-y cc-in-range-ok? (l34-wing-point-pathable? ctx cc-x cc-y))
                                    (begin
                                      (emit-home-safe-atk! (list 'attack-pos uid (safe-coord cc-x ux) (safe-coord cc-y uy)))
                                      #t)
                                    #f)])])])])])]))))
     (unless pos-dispatched?
       (emit-home-safe-atk! (list 'attack-unit uid eid)))]
    [bo-rally-override?
     (when (not (l34-within-r2? ux uy fbo-rally-tx fbo-rally-ty 36.0 6.0))
       (l34-emit! ctx (list 'attack-pos uid bo-rally-tx bo-rally-ty)))]
    ;; W11-P0-4-rt (`w11-tac-2`) + L31-P0-3 (`p11` Friendly Detector Convergence):
    ;; If target is an undetected `cloak=1` unit, NEVER 5.0t flee-kite away when a live friendly
    ;; mobile detector (`observer`/`overseer`/`raven`) is within `<= 32t` -- converge combat units
    ;; toward the friendly detector (`<= 6.0t`) and advance alongside it to `4.5t` standoff!
    ;; Only pull back via 5.0t `kite` when NO local friendly detector exists (`w11-tac-2`).
    [(and (not can-hit-target?)
          (hash? target-enemy)
          (let ([cv (hash-ref target-enemy 'cloak #f)])
            (or (eqv? cv 1) (eq? cv 'cloaked)))
          (real? ex) (real? ey)
          (not (eq? (or ut (and (hash? u) (unit-type-sym u))) 'siege-tank-sieged)))
     (define fux-c (exact->inexact ux))
     (define fuy-c (exact->inexact uy))
     (define fex-c (exact->inexact ex))
     (define fey-c (exact->inexact ey))
     (define-values (det-hit? det-x det-y det-d2)
       (for/fold ([hit? #f] [bx fux-c] [by fuy-c] [bd2 1024.0])
                 ([au (in-list (or (combat-micro-ctx-ally-units ctx) '()))])
         (if (and (hash? au)
                  (memq (unit-type-sym au) '(observer observer-siege-mode overseer overseer-siege-mode raven))
                  (real? (hash-ref au 'x #f))
                  (real? (hash-ref au 'y #f)))
             (let* ([dx0 (exact->inexact (hash-ref au 'x fux-c))]
                    [dy0 (exact->inexact (hash-ref au 'y fuy-c))]
                    [ddx (fl- fux-c dx0)]
                    [ddy (fl- fuy-c dy0)]
                    [d2 (fl+ (fl* ddx ddx) (fl* ddy ddy))])
               (if (fl<= d2 bd2)
                   (values #t dx0 dy0 d2)
                   (values hit? bx by bd2)))
             (values hit? bx by bd2))))
     (if det-hit?
         (let-values ([(mx my)
                       (if (fl> det-d2 36.0)
                           (values det-x det-y)
                           (let* ([cdx (fl- fex-c det-x)]
                                  [cdy (fl- fey-c det-y)]
                                  [cd (flsqrt (fl+ (fl* cdx cdx) (fl* cdy cdy)))])
                             (if (fl> cd 5.0)
                                 (let ([step (flmin 4.5 (flmax 0.0 (fl- cd 4.5)))])
                                   (values (fl+ det-x (fl* step (fl/ cdx cd)))
                                           (fl+ det-y (fl* step (fl/ cdy cd)))))
                                 (values det-x det-y))))])
           (l34-emit! ctx (list 'move uid (safe-coord mx ux) (safe-coord my uy))))
         (let-values ([(kx ky) (compute-kite-vector ux uy ex ey 5.0)])
           (l34-emit! ctx (list 'kite uid (safe-coord kx ux) (safe-coord ky uy)))))]
    ;; W9-TAC-1 (runtime): Never yank a frontline unit (e.g. Phoenix shadowing an allied
    ;; Graviton Beam lift or AA unit escorting army within <= 16.0t of live enemy) 40t back
    ;; to regroup-x/regroup-y! Keep Phoenix close to finish the lift; hold other frontline units.
    [(and (real? edist2)
          (fl<= (if (flonum? edist2) edist2 (exact->inexact edist2)) 256.0))
     (when (and (eq? (or ut (and (hash? u) (unit-type-sym u))) 'phoenix)
                (real? ex) (real? ey)
                (fl> (if (flonum? edist2) edist2 (exact->inexact edist2)) 36.0))
       (l34-emit! ctx (list 'move uid (safe-coord ex ux) (safe-coord ey uy))))]
    [(not (l34-within-r2? ux uy fregroup-x fregroup-y 100.0 10.0))
     (l34-emit! ctx (list 'attack-pos uid regroup-x regroup-y))]))
(define (l34-lurker-min-ground-dist2 recs ux uy ex ey)
  (let loop ([rem recs] [best +inf.0])
    (if (null? rem)
        best
        (let* ([r (car rem)]
               [ex2 (or (vector-ref r 1) ex)]
               [ey2 (or (vector-ref r 2) ey)]
               [d2 (l34-safe-coord-dist2 ux uy ex2 ey2)])
          (loop (cdr rem) (min best d2))))))
(define (l34-get-eng-xy-flvecs ctx)
  (define engagement-enemies (combat-micro-ctx-engagement-enemies ctx))
  (define l34-sc (combat-micro-ctx-l34-sc ctx))
  (define cached (and (hash? l34-sc) (hash-ref l34-sc 'eng-xy-flvecs #f)))
  (if (and (vector? cached) (eq? (vector-ref cached 0) engagement-enemies))
      (values (vector-ref cached 1) (vector-ref cached 2) (vector-ref cached 3))
      (let* ([n (length engagement-enemies)]
             [xs (make-flvector n)]
             [ys (make-flvector n)])
        (for ([e (in-list engagement-enemies)]
              [i (in-naturals)])
          (define rx (hash-ref e 'x 9999.0))
          (define ry (hash-ref e 'y 9999.0))
          (flvector-set! xs i (if (flonum? rx) rx (exact->inexact rx)))
          (flvector-set! ys i (if (flonum? ry) ry (exact->inexact ry))))
        (when (hash? l34-sc)
          (hash-set! l34-sc 'eng-xy-flvecs (vector engagement-enemies xs ys n)))
        (values xs ys n))))
(define (l34-min-eng-fast-dist2d ctx ux uy ex ey)
  (define-values (xs ys n) (l34-get-eng-xy-flvecs ctx))
  (if (= n 0)
      +inf.0
      (let ([fx (if (flonum? ux) ux (exact->inexact ux))]
            [fy (if (flonum? uy) uy (exact->inexact uy))])
        (let loop ([i 0] [best +inf.0])
          (if (= i n)
              (flsqrt best)
              (let ([dx (fl- fx (flvector-ref xs i))]
                    [dy (fl- fy (flvector-ref ys i))])
                (define d2 (fl+ (fl* dx dx) (fl* dy dy)))
                (loop (add1 i) (if (fl< d2 best) d2 best))))))))
(define (l34-min-eng-dist2d ctx ux uy ex ey)
  (l34-min-eng-fast-dist2d ctx ux uy ex ey))
(define (l34-wm-best-cluster-enemy ctx ux uy ex ey target-enemy)
  (define engagement-enemies (combat-micro-ctx-engagement-enemies ctx))
  (define-values (xs ys n) (l34-get-eng-xy-flvecs ctx))
  (define fx (if (flonum? ux) ux (exact->inexact ux)))
  (define fy (if (flonum? uy) uy (exact->inexact uy)))
  (let loop ([rem engagement-enemies] [i 0] [best-e target-enemy] [best-cnt -1])
    (if (null? rem)
        best-e
        (let* ([e (car rem)]
               [et2 (unit-type-sym e)]
               [ex2 (flvector-ref xs i)]
               [ey2 (flvector-ref ys i)]
               [dx (fl- fx ex2)]
               [dy (fl- fy ey2)]
               [d2 (fl+ (fl* dx dx) (fl* dy dy))])
          (if (and (fl<= d2 25.0)
                   (not (memq et2 SC2-PASSIVE-SCOUT-OR-DECOY-UNIT-SYMS)))
              (let cloop ([j 0] [cnt 0])
                (if (= j n)
                    (if (> cnt best-cnt)
                        (loop (cdr rem) (add1 i) e cnt)
                        (loop (cdr rem) (add1 i) best-e best-cnt))
                    (let ([cdx (fl- ex2 (flvector-ref xs j))]
                          [cdy (fl- ey2 (flvector-ref ys j))])
                      (cloop (add1 j)
                             (if (fl<= (fl+ (fl* cdx cdx) (fl* cdy cdy)) 3.0625)
                                 (add1 cnt)
                                 cnt)))))
              (loop (cdr rem) (add1 i) best-e best-cnt))))))
(define (l34-viking-aa-screen-unit? e ux uy ex ey)
  (and (memq (unit-type-sym e) VIKING-SCREEN-AA-SYMS)
       (let ([sx (hash-ref e 'x 9999.0)]
             [sy (hash-ref e 'y 9999.0)])
         (or (<= (dist2d ux uy sx sy) 7.5)
             (<= (dist2d ex ey sx sy) 7.5)))))
(define (l34-viking-screen-aa-count ctx ux uy ex ey)
  (define engagement-enemies (combat-micro-ctx-engagement-enemies ctx))
  (define live-obs? (combat-micro-ctx-live-obs? ctx))
  (define enemy-bldgs (combat-micro-ctx-enemy-bldgs ctx))
  (define enemy-units (combat-micro-ctx-enemy-units ctx))
  (define eng-cnt
    (let loop ([rem engagement-enemies] [cnt 0])
      (if (null? rem)
          cnt
          (loop (cdr rem) (if (l34-viking-aa-screen-unit? (car rem) ux uy ex ey) (add1 cnt) cnt)))))
  (if live-obs?
      eng-cnt
      (+ eng-cnt
         (let bloop ([rem enemy-bldgs] [cnt 0])
           (if (null? rem)
               cnt
               (let ([eb (car rem)])
                 (if (and (l34-viking-aa-screen-unit? eb ux uy ex ey)
                          (let ([bid (hash-ref eb 'id #f)])
                            (or (not bid)
                                (let uloop ([eu enemy-units])
                                  (or (null? eu)
                                      (and (not (equal? (hash-ref (car eu) 'id #f) bid))
                                           (uloop (cdr eu))))))))
                     (bloop (cdr rem) (add1 cnt))
                     (bloop (cdr rem) cnt))))))))
(define (l34-viper-find-consume-bldg ctx ux uy)
  (define ally-bldgs (or (combat-micro-ctx-ally-bldgs ctx) '()))
  (define base-x (combat-micro-ctx-base-x ctx))
  (define base-y (combat-micro-ctx-base-y ctx))
  (define fux (exact->inexact ux))
  (define fuy (exact->inexact uy))
  (for/fold ([best #f] [best-sc +inf.0] #:result best)
            ([b (in-list ally-bldgs)]
             #:when (and (hash? b)
                         (>= (hash-ref b 'hp 0) 350)
                         (>= (exact->inexact (hash-ref b 'build-progress 1.0)) 1.0)))
    (define bx (exact->inexact (hash-ref b 'x base-x)))
    (define by (exact->inexact (hash-ref b 'y base-y)))
    (define d (dist2d fux fuy bx by))
    (if (<= d 15.0)
        (let* ([bsym (fast-canonical-structure-sym (unit-type-sym b))]
               [th-pen (if (memq bsym '(hatchery lair hive)) 4.0 0.0)]
               [sc (+ d th-pen)])
          (if (< sc best-sc)
              (values b sc)
              (values best best-sc)))
        (values best best-sc))))
(define (l34-viper-find-air-clump ctx ux uy)
  (define enemy-units (combat-micro-ctx-enemy-units ctx))
  (let loop ([rem enemy-units])
    (and (pair? rem)
         (let ([e (car rem)])
           (if (and (fast-unit-is-flying-sym? (unit-type-sym e))
                    (<= (fast-dist2d ux uy (hash-ref e 'x 9999.0) (hash-ref e 'y 9999.0)) 9.0)
                    (>= (let ([ex2 (hash-ref e 'x 0.0)] [ey2 (hash-ref e 'y 0.0)])
                          (let oloop ([orem enemy-units] [cnt 0])
                            (if (or (null? orem) (>= cnt 3))
                                cnt
                                (let ([o (car orem)])
                                  (oloop (cdr orem)
                                         (if (and (fast-unit-is-flying-sym? (unit-type-sym o))
                                                  (<= (fast-dist2d ex2 ey2
                                                                   (hash-ref o 'x 9999.0) (hash-ref o 'y 9999.0))
                                                      3.5))
                                             (add1 cnt)
                                             cnt))))))
                        3))
               e
               (loop (cdr rem)))))))
(define (l34-viper-find-cloud-tgt ctx ux uy)
  (define enemy-units (combat-micro-ctx-enemy-units ctx))
  (let loop ([rem enemy-units])
    (and (pair? rem)
         (let* ([e (car rem)]
                [et2 (unit-type-sym e)])
           (if (and (not (fast-unit-is-flying-sym? et2))
                    (<= (fast-dist2d ux uy (hash-ref e 'x 9999.0) (hash-ref e 'y 9999.0)) 11.0)
                    (or (eq? et2 'siege-tank-sieged)
                        (>= (let ([ex2 (hash-ref e 'x 0.0)] [ey2 (hash-ref e 'y 0.0)])
                              (let oloop ([orem enemy-units] [cnt 0])
                                (if (or (null? orem) (>= cnt 4))
                                    cnt
                                    (let ([o (car orem)])
                                      (oloop (cdr orem)
                                             (if (<= (fast-dist2d ex2 ey2
                                                                  (hash-ref o 'x 9999.0) (hash-ref o 'y 9999.0))
                                                     2.5)
                                                 (add1 cnt)
                                                 cnt))))))
                            4)))
               e
               (loop (cdr rem)))))))
(define (l34-viper-find-abduct-tgt ctx ux uy)
  (define enemy-units (combat-micro-ctx-enemy-units ctx))
  (let loop ([rem enemy-units])
    (and (pair? rem)
         (let ([e (car rem)])
           (if (and (memq (unit-type-sym e)
                          '(siege-tank siege-tank-sieged colossus thor thor-ap
                            carrier tempest immortal battlecruiser brood-lord lurker-burrowed))
                    (<= (dist2d ux uy (hash-ref e 'x 9999.0) (hash-ref e 'y 9999.0)) 9.5))
               e
               (loop (cdr rem)))))))
(define (l34-infestor-find-fungal-tgt ctx ux uy)
  (define enemy-units (combat-micro-ctx-enemy-units ctx))
  (let loop ([rem enemy-units])
    (and (pair? rem)
         (let ([e (car rem)])
           (if (and (<= (dist2d ux uy (hash-ref e 'x 9999.0) (hash-ref e 'y 9999.0)) 10.0)
                    (>= (let ([ex2 (hash-ref e 'x 0.0)] [ey2 (hash-ref e 'y 0.0)])
                          (let oloop ([orem enemy-units] [cnt 0])
                            (if (or (null? orem) (>= cnt 3))
                                cnt
                                (let ([o (car orem)])
                                  (oloop (cdr orem)
                                         (if (<= (dist2d ex2 ey2
                                                         (hash-ref o 'x 9999.0) (hash-ref o 'y 9999.0))
                                                 2.5)
                                             (add1 cnt)
                                             cnt))))))
                        3))
               e
               (loop (cdr rem)))))))
(define (l34-ht-find-storm-tgt ctx ux uy)
  (define enemy-units (combat-micro-ctx-enemy-units ctx))
  (define effects (combat-micro-ctx-effects ctx))
  (let loop ([rem enemy-units])
    (and (pair? rem)
         (let* ([e (car rem)]
                [ex2 (hash-ref e 'x 9999.0)]
                [ey2 (hash-ref e 'y 9999.0)])
           (if (and (<= (dist2d ux uy ex2 ey2) 9.0)
                    (not (let eloop ([efrem effects])
                           (and (pair? efrem)
                                (let ([eff (car efrem)])
                                  (or (and (memq (hash-ref eff 'type 'none) '(psi-storm psionic-storm))
                                           (<= (dist2d ex2 ey2
                                                       (hash-ref eff 'x 9999.0)
                                                       (hash-ref eff 'y 9999.0))
                                               2.0))
                                      (eloop (cdr efrem)))))))
                    (or (eq? (unit-type-sym e) 'siege-tank-sieged)
                        (>= (let oloop ([orem enemy-units] [cnt 0])
                              (if (or (null? orem) (>= cnt 3))
                                  cnt
                                  (let ([o (car orem)])
                                    (oloop (cdr orem)
                                           (if (<= (dist2d ex2 ey2
                                                           (hash-ref o 'x 9999.0) (hash-ref o 'y 9999.0))
                                                   2.0)
                                               (add1 cnt)
                                               cnt)))))
                            3)))
               e
               (loop (cdr rem)))))))
(define (l34-ht-find-feedback-tgt ctx ux uy)
  (define enemy-units (combat-micro-ctx-enemy-units ctx))
  (let loop ([rem enemy-units])
    (and (pair? rem)
         (let ([e (car rem)])
           (if (and (>= (hash-ref e 'energy 0) 75)
                    (<= (dist2d ux uy (hash-ref e 'x 9999.0) (hash-ref e 'y 9999.0)) 10.0))
               e
               (loop (cdr rem)))))))


;; =============================================================================
;; Main Per-Unit Combat Engagement Kernel (Phase 5b)
;; =============================================================================

(define (run-unit-combat-micro! ctx)
  (when (and (or (pair? (combat-micro-ctx-engagement-enemies ctx))
                 (and (combat-micro-ctx-live-obs? ctx)
                      (pair? (combat-micro-ctx-combat-units ctx))
                      (for/or ([u (in-list (combat-micro-ctx-combat-units ctx))])
                        (and (hash? u) (memq (unit-type-sym u) '(corruptor phoenix colossus))))))
             (not (and (combat-micro-ctx-endgame-hunt-active? ctx) (combat-micro-ctx-live-obs? ctx))))
    (define ally-has-stealth? (combat-micro-ctx-ally-has-stealth? ctx))
    (define ally-siege-supporters (combat-micro-ctx-ally-siege-supporters ctx))
    (define any-ally-baneling? (combat-micro-ctx-any-ally-baneling? ctx))
    (define base-x (combat-micro-ctx-base-x ctx))
    (define base-y (combat-micro-ctx-base-y ctx))
    (define bo-contain-active? (combat-micro-ctx-bo-contain-active? ctx))
    (define bo-fork-active? (combat-micro-ctx-bo-fork-active? ctx))
    (define bo-prepos-active? (combat-micro-ctx-bo-prepos-active? ctx))
    (define bo-sx (combat-micro-ctx-bo-sx ctx))
    (define bo-sy (combat-micro-ctx-bo-sy ctx))
    (define can-break-siege-line? (combat-micro-ctx-can-break-siege-line? ctx))
    (define suppress-attack? (combat-micro-ctx-suppress-attack? ctx))
    (define combat-units (combat-micro-ctx-combat-units ctx))
    (define disruptor-handled-tags (combat-micro-ctx-disruptor-handled-tags ctx))
    (define eff-wave-commit? (combat-micro-ctx-eff-wave-commit? ctx))
    (define enemy-air-or-colossus (combat-micro-ctx-enemy-air-or-colossus ctx))
    (define enemy-massive-air-or-colossus (combat-micro-ctx-enemy-massive-air-or-colossus ctx))
    (define enemy-mutalisks (combat-micro-ctx-enemy-mutalisks ctx))
    (define enemy-pf-list (combat-micro-ctx-enemy-pf-list ctx))
    (define enemy-sieged-tanks-near (combat-micro-ctx-enemy-sieged-tanks-near ctx))
    (define enemy-units (combat-micro-ctx-enemy-units ctx))
    (define engagement-enemies (combat-micro-ctx-engagement-enemies ctx))
    (define fbo-px (combat-micro-ctx-fbo-px ctx))
    (define fbo-py (combat-micro-ctx-fbo-py ctx))
    (define frame (combat-micro-ctx-frame ctx))
    (define ground-army-cx (combat-micro-ctx-ground-army-cx ctx))
    (define ground-army-cy (combat-micro-ctx-ground-army-cy ctx))
    (define have-heavy-or-siege-breaker? (combat-micro-ctx-have-heavy-or-siege-breaker? ctx))
    (define l34-sc (combat-micro-ctx-l34-sc ctx))
    (define l25-cv-staging-here?
      (and (hash? l34-sc)
           (hash-ref l34-sc 'l25-counter-volley-staging? #f)))
    (define live-obs? (combat-micro-ctx-live-obs? ctx))
    (define live-owned-townhalls (combat-micro-ctx-live-owned-townhalls ctx))
    (define live-tactics-obs? (combat-micro-ctx-live-tactics-obs? ctx))
    (define live-upgrades-tracked? (combat-micro-ctx-live-upgrades-tracked? ctx))
    (define local-val-ratio (combat-micro-ctx-local-val-ratio ctx))
    (define nat-x (combat-micro-ctx-nat-x ctx))
    (define nat-y (combat-micro-ctx-nat-y ctx))
    (define oledger (combat-micro-ctx-oledger ctx))
    (define prelim-army-cx (combat-micro-ctx-prelim-army-cx ctx))
    (define prelim-army-cy (combat-micro-ctx-prelim-army-cy ctx))
    (define oracle-cast-tags (combat-micro-ctx-oracle-cast-tags ctx))
    (define queen-cast-tags (combat-micro-ctx-queen-cast-tags ctx))
    (define ravager-cast-tags (combat-micro-ctx-ravager-cast-tags ctx))
    (define door-st (combat-micro-ctx-door-state ctx))
    (define p5-posture (combat-micro-ctx-posture ctx))
    (define l58-staging-active? (combat-micro-ctx-l58-staging-active? ctx))
    (define fp (combat-micro-ctx-fp ctx))
    (define has-fp? (frame-perception? fp))
    (define siege-line-hold? (combat-micro-ctx-siege-line-hold? ctx))
    (define snipe-locked-tags (combat-micro-ctx-snipe-locked-tags ctx))
    (define splash-bc-jump-ht (combat-micro-ctx-splash-bc-jump-ht ctx))
    (define splash-bc-yamato-ht (combat-micro-ctx-splash-bc-yamato-ht ctx))
    (define splash-evading-tags (combat-micro-ctx-splash-evading-tags ctx))
    (define splash-lib-dwell-ht (combat-micro-ctx-splash-lib-dwell-ht ctx))
    (define splash-mode-dwell-ht (combat-micro-ctx-splash-mode-dwell-ht ctx))
    (define splash-tank-dwell-ht (combat-micro-ctx-splash-tank-dwell-ht ctx))
    (define splash-thor-dwell-ht (combat-micro-ctx-splash-thor-dwell-ht ctx))
    (define splash-vik-dwell-ht (combat-micro-ctx-splash-vik-dwell-ht ctx))
    (define splash-wm-dwell-ht (combat-micro-ctx-splash-wm-dwell-ht ctx))
    (define tbrain-unit-actions (combat-micro-ctx-tbrain-unit-actions ctx))
    (define third-x (combat-micro-ctx-third-x ctx))
    (define third-y (combat-micro-ctx-third-y ctx))
    (define under-tactics-base-attack? (combat-micro-ctx-under-tactics-base-attack? ctx))
    (define wave3-handled-tags (combat-micro-ctx-wave3-handled-tags ctx))
    (define wave3-marauder-target-tags (combat-micro-ctx-wave3-marauder-target-tags ctx))
    (define wave3-thor-morphed-tags (combat-micro-ctx-wave3-thor-morphed-tags ctx))
    (define p5-carrier-mode
      (if (hash? l34-sc)
          (hash-ref l34-sc 'l79-carrier-mode 'none)
          'none))
    (define p5-locust-stand-clear?
      (and (hash? l34-sc)
           (hash-ref l34-sc 'l79-locust-stand-and-clear? #f)))
    ;; Loop 79 B2: Read peeled harassing Liberators from pre-multiprong minimal AA peel pass!
    (define p5-lib-peel-harass-lib-ids
      (or (and (hash? l34-sc) (hash-ref l34-sc 'l79-lib-peel-harass-ids #f))
          (seteqv)))
    (define p5-lib-peel-harass-th-pts
      (or (and (hash? l34-sc) (hash-ref l34-sc 'l79-lib-peel-harass-ths #f))
          '()))
    (define eff-p5-engagement-enemies
      (if (zero? (set-count p5-lib-peel-harass-lib-ids))
          engagement-enemies
          (let ([rem (filter (lambda (e)
                               (not (and (hash? e)
                                         (set-member? p5-lib-peel-harass-lib-ids (hash-ref e 'id -1)))))
                             engagement-enemies)])
            (if (pair? rem) rem engagement-enemies))))
    (define prepped-eng-enemies
      ((combat-micro-ctx-prep-enemy-descriptors ctx) eff-p5-engagement-enemies any-ally-baneling?
                                     p5-carrier-mode p5-locust-stand-clear?))
    (define has-siege-supporters? (not (null? ally-siege-supporters)))

    (define has-combat-skip-tags?
      (not (and (zero? (set-count disruptor-handled-tags))
                (zero? (set-count splash-evading-tags))
                (zero? (set-count wave3-handled-tags))
                (zero? (set-count snipe-locked-tags))
                (zero? (set-count queen-cast-tags))
                (zero? (set-count ravager-cast-tags))
                (zero? (set-count oracle-cast-tags)))))
    (define combat-skip-tags
      (and has-combat-skip-tags?
           (let ([ht (pooled-hasheqv! l34-sc 'combat-skip-tags)])
             (unless (zero? (set-count disruptor-handled-tags))
               (for ([id (in-set disruptor-handled-tags)]) (hash-set! ht id #t)))
             (unless (zero? (set-count splash-evading-tags))
               (for ([id (in-set splash-evading-tags)]) (hash-set! ht id #t)))
             (unless (zero? (set-count wave3-handled-tags))
               (for ([id (in-set wave3-handled-tags)]) (hash-set! ht id #t)))
             (unless (zero? (set-count snipe-locked-tags))
               (for ([id (in-set snipe-locked-tags)]) (hash-set! ht id #t)))
             (unless (zero? (set-count queen-cast-tags))
               (for ([id (in-set queen-cast-tags)]) (hash-set! ht id #t)))
             (unless (zero? (set-count ravager-cast-tags))
               (for ([id (in-set ravager-cast-tags)]) (hash-set! ht id #t)))
             (unless (zero? (set-count oracle-cast-tags))
               (for ([id (in-set oracle-cast-tags)]) (hash-set! ht id #t)))
             ht)))
    (define fbase-x (exact->inexact base-x))
    (define fbase-y (exact->inexact base-y))
    (define fnat-x (exact->inexact nat-x))
    (define fnat-y (exact->inexact nat-y))
    (define fthird-x (exact->inexact third-x))
    (define fthird-y (exact->inexact third-y))
    (define d-home-leash (max 1.0 (dist2d prelim-army-cx prelim-army-cy base-x base-y)))
    (define caster-leash-x (safe-coord (+ prelim-army-cx (* 3.0 (/ (- base-x prelim-army-cx) d-home-leash))) base-x))
    (define caster-leash-y (safe-coord (+ prelim-army-cy (* 3.0 (/ (- base-y prelim-army-cy) d-home-leash))) base-y))
    (define fcaster-leash-x (exact->inexact caster-leash-x))
    (define fcaster-leash-y (exact->inexact caster-leash-y))
    (define ground-eng-enemy-recs-cache #f)
    (set-combat-micro-ctx-fnat-x! ctx fnat-x)
    (set-combat-micro-ctx-fnat-y! ctx fnat-y)
    (set-combat-micro-ctx-ground-eng-enemy-recs-cache! ctx ground-eng-enemy-recs-cache)
    (set-combat-micro-ctx-caster-leash-x! ctx caster-leash-x)
    (set-combat-micro-ctx-caster-leash-y! ctx caster-leash-y)
    (set-combat-micro-ctx-fcaster-leash-x! ctx fcaster-leash-x)
    (set-combat-micro-ctx-fcaster-leash-y! ctx fcaster-leash-y)
    (define has-tbrain-acts? (> (hash-count tbrain-unit-actions) 0))
    ;; L36-P0-3 (`#834` #3 ROI): O(1) lookup table for `tbrain` focus-fire target wiring into
    ;; Terran & Protoss core combat units (`marine`/`marauder`/`stalker`/`adept`/`viking`/`void-ray`).
    (define eng-enemy-by-id
      (and has-tbrain-acts?
           (pair? engagement-enemies)
           (let ([ht (pooled-hasheqv! l34-sc 'l36-eng-enemy-by-id)])
             (for ([e (in-list engagement-enemies)] #:when (hash? e))
               (define id0 (hash-ref e 'id #f))
               (when (and (exact-integer? id0) (> id0 0))
                 (hash-set! ht id0 e)))
             ht)))
    (define p5-obs (combat-micro-ctx-obs ctx))
    (define p5-supply-used (safe-nonneg-int (hash-ref p5-obs 'supply-used 0) 0))
    (define p5-combat-sup
      (max (combat-micro-ctx-live-combat-supply ctx)
           (exact->inexact (safe-nonneg-int (hash-ref p5-obs 'army-supply (hash-ref p5-obs 'food-army 0)) 0))))
    (define p5-owm-bel-sup (combat-micro-ctx-owm-believed-sup ctx))
    (define p5-owm-locust? (combat-micro-ctx-owm-locust? ctx))
    (define p5-sweep-st (combat-micro-ctx-endgame-sweep-state ctx))
    ;; W4-P0-2: Include overseer* & overlord-transport* (and lone workers when enemy-main-cleared? & dominating)
    (define (p5-harmless-sweep-base? e)
      (and (hash? e)
           (memq (unit-type-sym e)
                 '(creep-tumor creep-tumor-burrowed creep-tumor-queen
                   overlord overlord-cocoon overlord-transport overlord-transport-cocoon
                   overseer overseer-siege-mode larva egg
                   changeling changeling-zealot changeling-zergling
                   changeling-zergling-wings changeling-marine
                   changeling-marine-shield))))
    (define p5-worker-cnt
      (count (lambda (e) (and (hash? e) (memq (unit-type-sym e) '(drone probe scv))))
             engagement-enemies))
    (define (p5-harmless-sweep-entity? e)
      (or (p5-harmless-sweep-base? e)
          (and (<= p5-worker-cnt 3)
               (hash? e)
               (memq (unit-type-sym e) '(drone probe scv)))))
    (define p5-ex0 (exact->inexact (combat-micro-ctx-enemy-x ctx)))
    (define p5-ey0 (exact->inexact (combat-micro-ctx-enemy-y ctx)))
    (define p5-eex0 (exact->inexact (combat-micro-ctx-enemy-exp-x ctx)))
    (define p5-eey0 (exact->inexact (combat-micro-ctx-enemy-exp-y ctx)))
    (define p5-win-bldg-at-enemy-main?
      (if has-fp?
          (fp-grid-ormap-within (frame-perception-enemy-all-grid fp) p5-ex0 p5-ey0 22.0
                                (lambda (e _d2)
                                  (and (fp-entry-bldg? e)
                                       (not (memq (fp-entry-sym e)
                                                  '(creep-tumor creep-tumor-burrowed creep-tumor-queen))))))
          (ormap (lambda (eb)
                   (and (hash? eb)
                        (not (memq (unit-type-sym eb)
                                   '(creep-tumor creep-tumor-burrowed creep-tumor-queen)))
                        (<= (fast-dist2d (exact->inexact (hash-ref eb 'x -9999.0))
                                         (exact->inexact (hash-ref eb 'y -9999.0))
                                         p5-ex0 p5-ey0)
                            22.0)))
                 (combat-micro-ctx-enemy-bldgs ctx))))
    (define p5-win-bldg-at-known-base?
      (or p5-win-bldg-at-enemy-main?
          (ormap (lambda (eb)
                   (and (hash? eb)
                        (not (memq (unit-type-sym eb)
                                   '(creep-tumor creep-tumor-burrowed creep-tumor-queen)))
                        (<= (fast-dist2d (exact->inexact (hash-ref eb 'x -9999.0))
                                         (exact->inexact (hash-ref eb 'y -9999.0))
                                         p5-eex0 p5-eey0)
                            22.0)))
                 (combat-micro-ctx-enemy-bldgs ctx))))
    (define p5-ally-at-enemy-main?
      (if has-fp?
          (fp-grid-ormap-within (frame-perception-ally-all-grid fp) p5-ex0 p5-ey0 10.0
                                (lambda (e _d2) (not (fp-entry-bldg? e))))
          (ormap (lambda (u)
                   (and (hash? u)
                        (<= (fast-dist2d (exact->inexact (hash-ref u 'x -9999.0))
                                         (exact->inexact (hash-ref u 'y -9999.0))
                                         p5-ex0 p5-ey0)
                            10.0)))
                 (combat-micro-ctx-ally-units ctx))))
    (define (p5-snapshot-entity? e)
      (and (hash? e)
           (or (eq? (hash-ref e 'snapshot? #f) #t)
               (not (eqv? (hash-ref e 'display-type 1) 1)))))
    (define (p5-enemy-combat-record? e)
      (and (hash? e)
           (or (combat-unit-record? e)
               (memq (fast-canonical-unit-sym (unit-type-sym e)) '(queen queen-burrowed)))))
    (define p5-only-harmless-enemies?
      (and (pair? engagement-enemies)
           (andmap p5-harmless-sweep-entity? engagement-enemies)))
    (define p5-only-harmless-or-snapshot-enemies?
      (and (pair? engagement-enemies)
           (andmap (lambda (e) (or (p5-harmless-sweep-entity? e) (p5-snapshot-entity? e)))
                   engagement-enemies)))
    (define p5-enemy-main-cleared?
      (and (not p5-win-bldg-at-enemy-main?)
           (or (and p5-sweep-st (hash-ref p5-sweep-st 'enemy-main-cleared? #f))
               (hash-ref p5-obs 'enemy-main-cleared #f)
               (and p5-ally-at-enemy-main?
                    (or (null? engagement-enemies) p5-only-harmless-enemies?)))))
    (define p5-victory-posture?
      (and p5-posture
           (memq p5-posture
                 '(attack SwarmVictory ProtossArmadaVictory MothmanApexVictory))))
    (define p5-army-dominates?
      (or (>= p5-supply-used 165)
          (and (>= p5-combat-sup 40) (<= p5-owm-bel-sup 0))
          (and (>= p5-combat-sup 60)
               (>= p5-combat-sup (* 1.35 p5-owm-bel-sup)))
          (and p5-victory-posture? (>= p5-combat-sup 40))
          (and p5-enemy-main-cleared? (>= p5-combat-sup 40))))
    (define endgame-harmless-only-sweep?
      (and p5-army-dominates?
           (>= p5-combat-sup 40)
           (not p5-owm-locust?)
           (not under-tactics-base-attack?)
           p5-only-harmless-or-snapshot-enemies?))
    ;; L24-P0-3 / L28-P0-3 / L33-P0-3 (`#58` fog-flicker Corruptor trickle & `#18` solo Phoenix/Colossus):
    ;; 1) Latch `p5-corruptor-volley-mode?` using remembered `owm` enemy capital-air count (`>= 3`)
    ;;    in addition to current-frame visible capital air so fog-of-war flicker never launches
    ;;    `1-2` solo Corruptors into `10+` Tempests!
    ;; 2) Precompute local squad cohesion (`>= 4` allies within `12t` or main ground army centroid)
    ;;    so isolated Phoenixes (vs contested AA) and isolated Colossi regroup before marching!
    (define p5-enemy-cap-air-units
      (if (and live-obs?
               (or (not has-fp?)
                   (> (threat-summary-capital-air-cnt (fp-threat-summary fp)) 0)))
          (for/list ([e (in-list enemy-units)]
                     #:when (and (hash? e)
                                 (not (p5-snapshot-entity? e))
                                 (memq (fast-canonical-unit-sym (unit-type-sym e))
                                       '(tempest carrier battlecruiser mothership))
                                 (real? (hash-ref e 'x #f))
                                 (real? (hash-ref e 'y #f))))
            e)
          '()))
    (define p5-enemy-cap-air-pts
      (for/list ([e (in-list p5-enemy-cap-air-units)])
        (cons (exact->inexact (hash-ref e 'x 0.0))
              (exact->inexact (hash-ref e 'y 0.0)))))
    (define p5-owm-cap-air-cnt (if live-obs? (combat-micro-ctx-owm-cap-air-cnt ctx) 0))
    (define p5-vis-cap-air-cnt (length p5-enemy-cap-air-pts))
    (define p5-rt-cap-air-cnt
      (if (and live-obs? (hash? door-st))
          (let* ([ds door-st]
                 [prev-f (hash-ref ds 'l33-last-cap-air-frame -99999)]
                 [prev-c (hash-ref ds 'l33-last-cap-air-cnt 0)])
            (cond
              [(>= p5-vis-cap-air-cnt 3)
               (hash-set! ds 'l33-last-cap-air-frame frame)
               (hash-set! ds 'l33-last-cap-air-cnt (max p5-vis-cap-air-cnt p5-owm-cap-air-cnt))
               (max p5-vis-cap-air-cnt p5-owm-cap-air-cnt)]
              [(and (>= frame prev-f) (<= (- frame prev-f) 1344) (>= prev-c 3))
               prev-c]
              [else 0]))
          0))
    (define p5-effective-cap-air-cnt
      (max p5-vis-cap-air-cnt p5-owm-cap-air-cnt p5-rt-cap-air-cnt))
    (define p5-ally-corruptor-pts
      (if (and live-obs? (>= p5-effective-cap-air-cnt 3)
               (or (not has-fp?) (> (fp-ally-count fp 'corruptor) 0)))
          (for/list ([u (in-list combat-units)]
                     #:when (and (hash? u)
                                 (eq? (unit-type-sym u) 'corruptor)
                                 (real? (hash-ref u 'x #f))
                                 (real? (hash-ref u 'y #f))))
            (cons (exact->inexact (hash-ref u 'x 0.0))
                  (exact->inexact (hash-ref u 'y 0.0))))
          '()))
    ;; Loop 63 (Coordinated Viking/Corruptor Dive-Commit vs >= 4 Tempests): Track visible Tempests
    ;; & fighter-mode Vikings once per tick so >= 6 Vikings or >= 10 Corruptors dive decisively past
    ;; the 13..15t Tempest shelling lip focusing the lowest-HP Tempest instead of hovering at 0 DPS!
    (define p5-vis-tempest-units
      (for/list ([ce (in-list p5-enemy-cap-air-units)]
                 #:when (eq? (fast-canonical-unit-sym (unit-type-sym ce)) 'tempest))
        ce))
    (define p5-vis-tempest-cnt (length p5-vis-tempest-units))
    (define p5-ally-viking-pts
      (if (and live-obs? (>= p5-vis-tempest-cnt 3))
          (for/list ([u (in-list combat-units)]
                     #:when (and (hash? u)
                                 (memq (unit-type-sym u) '(viking viking-fighter))
                                 (real? (hash-ref u 'x #f))
                                 (real? (hash-ref u 'y #f))))
            (cons (exact->inexact (hash-ref u 'x 0.0))
                  (exact->inexact (hash-ref u 'y 0.0))))
          '()))
    ;; L49-W1b (Zerg Root Cause #3): Keep Corruptor volley staging/retreat ACTIVE regardless of
    ;; enemy proximity to Main so newly hatched Corruptors never suicide 1-by-1 into 14-range
    ;; Tempests poking Main/Natural!
    (define p5-corruptor-volley-mode?
      (and live-obs?
           (>= p5-effective-cap-air-cnt 3)
           (pair? p5-ally-corruptor-pts)))
    ;; Scale minimum Corruptor volley size to `min(18, max(8, cap-air + 3))`.
    (define p5-corr-volley-min-cnt
      (min 18 (max 8 (+ p5-effective-cap-air-cnt 3))))
    (define p5-vis-enemy-air-pts
      (if p5-corruptor-volley-mode?
          (for/list ([e (in-list enemy-units)]
                     #:when (and (hash? e)
                                 (not (p5-snapshot-entity? e))
                                 (real? (hash-ref e 'x #f))
                                 (real? (hash-ref e 'y #f))
                                 (or (eq? (hash-ref e 'flying #f) #t)
                                     (eq? (hash-ref e 'flying? #f) #t)
                                     (eq? (hash-ref e 'is-flying #f) #t)
                                     (fast-unit-is-flying-sym? (fast-canonical-unit-sym (unit-type-sym e))))))
            (cons (exact->inexact (hash-ref e 'x 0.0))
                  (exact->inexact (hash-ref e 'y 0.0))))
          '()))
    (define p5-corr-map-w
      (exact->inexact (max 64.0 (safe-finite-real (hash-ref p5-obs 'map-width 200.0) 200.0))))
    (define p5-corr-map-h
      (exact->inexact (max 64.0 (safe-finite-real (hash-ref p5-obs 'map-height 200.0) 200.0))))
    ;; L58: Precompute lightweight per-step combat concave & front-to-back positioning context (`< 0.2ms`)
    (define p5-mps
      (let ([v (and (hash? p5-obs) (hash-ref p5-obs 'mineral-patches (hash-ref p5-obs 'neutral-units '())))])
        (if (list? v) v '())))
    (define p5-frontier-anchor
      (and (hash? l34-sc) (hash-ref l34-sc 'mining-frontier-anchor #f)))
    (define p5-pos-ctx
      (and live-obs?
           (pair? combat-units)
           (pair? engagement-enemies)
           (build-combat-positioning-context combat-units engagement-enemies
                                             #:map-width p5-corr-map-w
                                             #:map-height p5-corr-map-h
                                             #:enemy-fallback-x p5-ex0
                                             #:enemy-fallback-y p5-ey0
                                             #:mining-frontier-anchor p5-frontier-anchor
                                             #:ally-ths (if has-fp? (frame-perception-ally-ths fp) '())
                                             #:mineral-patches p5-mps)))
    (when (hash? l34-sc)
      (hash-set! l34-sc 'l58-pos-ctx p5-pos-ctx))
    (define-values (p5-corr-best-cnt p5-corr-best-x p5-corr-best-y p5-corr-stage-x p5-corr-stage-y)
      (if p5-corruptor-volley-mode?
          (let* ([cap-pt
                  (cond
                    [(pair? p5-enemy-cap-air-pts)
                     (define cap-n (exact->inexact (length p5-enemy-cap-air-pts)))
                     (define pt
                       (cons (fl/ (for/fold ([s 0.0]) ([p (in-list p5-enemy-cap-air-pts)]) (fl+ s (car p))) cap-n)
                             (fl/ (for/fold ([s 0.0]) ([p (in-list p5-enemy-cap-air-pts)]) (fl+ s (cdr p))) cap-n)))
                     (when (hash? door-st) (hash-set! door-st 'l33-last-cap-air-pos pt))
                     pt]
                    [(and (hash? door-st) (pair? (hash-ref door-st 'l33-last-cap-air-pos #f)))
                     (hash-ref door-st 'l33-last-cap-air-pos)]
                    [else (cons p5-ex0 p5-ey0)])]
                 [cap-cx (car cap-pt)]
                 [cap-cy (cdr cap-pt)]
                 ;; Pick safest rear Hatchery/Lair/Hive (farthest from enemy capital air),
                 ;; then step 17.0 tiles behind it (outside 14-range Tempest fire!).
                 [safe-anchor
                  (for/fold ([best-pt (cons fbase-x fbase-y)]
                             [best-d (fast-dist2d fbase-x fbase-y cap-cx cap-cy)]
                             #:result best-pt)
                            ([b (in-list (let ([v (hash-ref p5-obs 'ally-buildings '())]) (if (list? v) v '())))])
                    (if (and (hash? b)
                             (memq (fast-canonical-structure-sym (unit-type-sym b))
                                   '(hatchery lair hive))
                             (real? (hash-ref b 'x #f))
                             (real? (hash-ref b 'y #f)))
                        (let* ([bx0 (exact->inexact (hash-ref b 'x fbase-x))]
                               [by0 (exact->inexact (hash-ref b 'y fbase-y))]
                               [bd (fast-dist2d bx0 by0 cap-cx cap-cy)])
                          (if (fl> bd best-d)
                              (values (cons bx0 by0) bd)
                              (values best-pt best-d)))
                        (values best-pt best-d)))]
                 [ax0 (car safe-anchor)]
                 [ay0 (cdr safe-anchor)]
                 [dx-away (fl- ax0 cap-cx)]
                 [dy-away (fl- ay0 cap-cy)]
                 [d-away (flmax 1.0 (flsqrt (fl+ (fl* dx-away dx-away) (fl* dy-away dy-away))))]
                 [sx (flmax 6.0 (flmin (fl- p5-corr-map-w 6.0) (fl+ ax0 (fl* 17.0 (fl/ dx-away d-away)))))]
                 [sy (flmax 6.0 (flmin (fl- p5-corr-map-h 6.0) (fl+ ay0 (fl* 17.0 (fl/ dy-away d-away)))))])
            (let-values ([(bc bx by)
                          (for/fold ([best-c 0] [best-x fbase-x] [best-y fbase-y])
                                    ([cp (in-list p5-ally-corruptor-pts)])
                            (define cx0 (car cp))
                            (define cy0 (cdr cp))
                            (define-values (cnt sumx sumy)
                              (for/fold ([k 0] [ax 0.0] [ay 0.0])
                                        ([op (in-list p5-ally-corruptor-pts)])
                                (if (fl<= (fast-dist2d cx0 cy0 (car op) (cdr op)) 12.0)
                                    (values (add1 k) (fl+ ax (car op)) (fl+ ay (cdr op)))
                                    (values k ax ay))))
                            (if (> cnt best-c)
                                (values cnt (fl/ sumx (exact->inexact cnt)) (fl/ sumy (exact->inexact cnt)))
                                (values best-c best-x best-y)))])
              (values bc bx by (safe-coord sx fbase-x) (safe-coord sy fbase-y))))
          (values 0 fbase-x fbase-y fbase-x fbase-y)))
    ;; L33-P0-3 (`#18` isolated Phoenixes & Colossi regroup): Precompute visible enemy combat pts,
    ;; contested enemy AA count, and our main ground-army cluster once per step so `< 4` isolated
    ;; Phoenixes (vs contested AA) or isolated Colossi regroup with main army / staging instead of
    ;; trickling individually across the map!
    (define p5-has-phx-or-col?
      (and live-obs?
           (not endgame-harmless-only-sweep?)
           (not under-tactics-base-attack?)
           (for/or ([u (in-list combat-units)])
             (and (hash? u) (memq (unit-type-sym u) '(phoenix colossus))))))
    (define p5-vis-enemy-combat-all-pts
      (if (or p5-corruptor-volley-mode? p5-has-phx-or-col?)
          (for/list ([e (in-list enemy-units)]
                     #:when (and (hash? e)
                                 (p5-enemy-combat-record? e)
                                 (not (p5-snapshot-entity? e))
                                 (real? (hash-ref e 'x #f))
                                 (real? (hash-ref e 'y #f))))
            (cons (exact->inexact (hash-ref e 'x 0.0))
                  (exact->inexact (hash-ref e 'y 0.0))))
          '()))
    (define p5-enemy-contested-aa-cnt
      (if p5-has-phx-or-col?
          (let ([aa-syms '(viking viking-fighter corruptor phoenix void-ray voidray mutalisk
                           battlecruiser carrier tempest hydralisk thor stalker marine cyclone queen)]
                [vis-aa (for/sum ([e (in-list enemy-units)]
                                  #:when (and (hash? e)
                                              (not (p5-snapshot-entity? e))
                                              (memq (fast-canonical-unit-sym (unit-type-sym e))
                                                    '(viking viking-fighter corruptor phoenix void-ray voidray mutalisk
                                                      battlecruiser carrier tempest hydralisk thor stalker marine cyclone queen))))
                          1)]
                [owm-aa (let ([kc (combat-micro-ctx-owm-known-unit-counts ctx)])
                              (if (hash? kc)
                                  (for/sum ([s (in-list '(viking viking-fighter corruptor phoenix void-ray voidray mutalisk
                                                          battlecruiser carrier tempest hydralisk thor stalker marine cyclone queen))])
                                    (hash-ref kc s 0))
                                  0))])
            (max vis-aa owm-aa))
          0))
    (define-values (p5-ally-combat-pts p5-iso-regroup-x p5-iso-regroup-y)
      (if p5-has-phx-or-col?
          (let-values ([(all-pts gcnt gsx gsy)
                        (for/fold ([pts '()] [gc 0] [sx 0.0] [sy 0.0]) ([u (in-list combat-units)])
                          (define ux0 (hash-ref u 'x #f))
                          (define uy0 (hash-ref u 'y #f))
                          (if (and (real? ux0) (real? uy0))
                              (let* ([fux0 (exact->inexact ux0)]
                                     [fuy0 (exact->inexact uy0)]
                                     [ut0 (unit-type-sym u)]
                                     [gnd-main?
                                      (and (not (eq? ut0 'colossus))
                                           (not (fast-unit-is-flying-sym? ut0))
                                           (not (memq ut0 '(observer overseer warp-prism warp-prism-phasing
                                                            medivac queen high-templar disruptor disruptor-phased))))])
                                (values (cons (cons fux0 fuy0) pts)
                                        (if gnd-main? (add1 gc) gc)
                                        (if gnd-main? (fl+ sx fux0) sx)
                                        (if gnd-main? (fl+ sy fuy0) sy)))
                              (values pts gc sx sy)))])
            (if (>= gcnt 3)
                (values all-pts
                        (safe-coord (fl/ gsx (exact->inexact gcnt)) nat-x)
                        (safe-coord (fl/ gsy (exact->inexact gcnt)) nat-y))
                (if (>= live-owned-townhalls 3)
                    (values all-pts third-x third-y)
                    (values all-pts nat-x nat-y))))
          (values '() nat-x nat-y)))
    ;; L25-P0-3 (`DRIP_FEED_COLLAPSE 12 -> <= 4`, `clip03`): Defensive Ground Counter-Volley Staging.
    ;; When `enemy-within-14-of-th?` (enemy >= 1400 val camping our Natural/3rd) while Main is
    ;; unbreached and we are severely outgunned (`< 0.60x` latched to `0.78x / 2000 val / 36 sup`),
    ;; muster newly-spawned ground/mixed units (> 14t from visible enemy combat) at Main ramp via
    ;; `attack-pos` ONLY (NEVER passive `move` -> `OBRet = 0`!). When `not enemy-within-14-of-th?`,
    ;; our tightened `mass-parity-before-attack-suppress?` (L21749 & L21765 closed) handles distant
    ;; staging through `(case ut ...)` + `l34-emit-engage-or-rally!` + `l20-mass-stage-rally`!
    (define p5-l25-counter-volley-staging?
      (and live-obs?
           (combat-micro-ctx-enemy-within-14-of-th? ctx)
           (hash? l34-sc)
           (hash-ref l34-sc 'l25-counter-volley-staging? #f)
           (not (hash-ref l34-sc 'l25-enemy-within-14-of-main? #f))))
    (define p5-l64-defensive-muster?
      (and live-obs?
           (hash? l34-sc)
           (hash-ref l34-sc 'l64-defensive-muster-active? #f)))
    (define p5-l64-local-push-val
      (if (hash? l34-sc)
          (hash-ref l34-sc 'l64-local-push-val 0)
          0))
    (define p5-vis-enemy-combat-pts
      (if (or p5-l25-counter-volley-staging? p5-l64-defensive-muster?)
          (for/list ([e (in-list enemy-units)]
                     #:when (and (hash? e)
                                 (p5-enemy-combat-record? e)
                                 (not (p5-snapshot-entity? e))
                                 (real? (hash-ref e 'x #f))
                                 (real? (hash-ref e 'y #f))))
            (cons (exact->inexact (hash-ref e 'x 0.0))
                  (exact->inexact (hash-ref e 'y 0.0))))
          '()))
    ;; Loop 64B Bug #1 + Loop 65F (`#1811`/`#1922`): Precompute friendly combat units in combat
    ;; contact (`<= 15.0t` of any visible enemy combat) once per step so `l64-muster-cmd` NEVER
    ;; peels rear units within `22.0t` of fighting allies away from an active engagement!
    (define p5-allies-in-contact-pts
      (if (and p5-l64-defensive-muster? (pair? p5-vis-enemy-combat-pts))
          (for/list ([au (in-list combat-units)]
                     #:when (and (hash? au)
                                 (real? (hash-ref au 'x #f))
                                 (real? (hash-ref au 'y #f))
                                 (let ([ax (exact->inexact (hash-ref au 'x 0.0))]
                                       [ay (exact->inexact (hash-ref au 'y 0.0))])
                                   (for/or ([ep (in-list p5-vis-enemy-combat-pts)])
                                     (fl<= (fast-dist2d ax ay (car ep) (cdr ep)) 15.0)))))
            (cons (exact->inexact (hash-ref au 'x 0.0))
                  (exact->inexact (hash-ref au 'y 0.0))))
          '()))
    ;; Loop 64 P0 #1 (`#1724`): Use precomputed generalized situational fallback anchor
    ;; (`pick-safe-fallback-point`, cached once/step in `l34-sc`) instead of hardcoded Main/Nat/3rd!
    (define-values (p5-ground-muster-x p5-ground-muster-y)
      (let ([fx (and (hash? l34-sc) (hash-ref l34-sc 'l64-fallback-x #f))]
            [fy (and (hash? l34-sc) (hash-ref l34-sc 'l64-fallback-y #f))])
        (if (and (real? fx) (real? fy))
            (values fx fy)
            (values nat-x nat-y))))

    ;; L31-P0-3 (`t04` Frontline Bio Peel for Ghosts): Precompute friendly Ghost coords & enemy
    ;; melee divers (`<= 3.5t` of any friendly Ghost) once per step so Marines/Marauders peel
    ;; close Zerglings BEFORE they interrupt Ghost Snipes (`2714`)!
    (define p5-ally-ghost-pts
      (for/list ([au (in-list combat-units)]
                 #:when (and (hash? au)
                             (eq? (unit-type-sym au) 'ghost)
                             (real? (hash-ref au 'x #f))
                             (real? (hash-ref au 'y #f))))
        (cons (exact->inexact (hash-ref au 'x 0.0))
              (exact->inexact (hash-ref au 'y 0.0)))))
    (define p5-ghost-peel-enemies
      (if (null? p5-ally-ghost-pts)
          '()
          (for/list ([e (in-list engagement-enemies)]
                     #:when (and (hash? e)
                                 (real? (hash-ref e 'x #f))
                                 (real? (hash-ref e 'y #f))
                                 (not (eq? (hash-ref e 'hallucination #f) #t))
                                 (let ([cv (hash-ref e 'cloak #f)])
                                   (not (or (eqv? cv 1) (eq? cv 'cloaked))))
                                 (let* ([est (fast-unit-combat-stats (unit-type-sym e))]
                                        [egd (if (hash? est) (exact->inexact (hash-ref est 'ground-dps 0.0)) 0.0)]
                                        [egr (if (hash? est) (exact->inexact (hash-ref est 'ground-range 0.0)) 0.0)])
                                   (and (fl> egd 0.0) (fl<= egr 1.5)))
                                 (let ([ex0 (exact->inexact (hash-ref e 'x 9999.0))]
                                       [ey0 (exact->inexact (hash-ref e 'y 9999.0))])
                                   (for/or ([gp (in-list p5-ally-ghost-pts)])
                                     (define dx (fl- ex0 (car gp)))
                                     (define dy (fl- ey0 (cdr gp)))
                                     (fl<= (fl+ (fl* dx dx) (fl* dy dy)) 12.25)))))
            e)))

    ;; L39-P0-1f (`#72` Anti-Decoy Early Home Tether): Before 4:30 (`< 6048f`) with `<= 3` early
    ;; combat defenders near an owned main/natural TownHall, NEVER chase `1` decoy Zergling mid-map
    ;; while enemy combat units enter our main/natural! Prioritize breachers closest to main/natural,
    ;; and tether `<= 2` early defenders (`< 4:00`) near home choke instead of chasing distant decoys.
    (define p5-has-owned-home-th?
      (and live-obs?
           (< frame (SC2-SECONDS->FRAMES 270.0)) ; pro-data: 4:30 early-game tether window
           (for/or ([b (in-list (if has-fp?
                                    (frame-perception-ally-ths fp)
                                    (or (combat-micro-ctx-ally-bldgs ctx) '())))])
             (and (hash? b)
                  (or has-fp?
                      (memq (fast-canonical-structure-sym (unit-type-sym b))
                            '(nexus hatchery lair hive command-center orbital-command planetary-fortress)))
                  (l34-within-r2? (hash-ref b 'x 9999.0) (hash-ref b 'y 9999.0) fbase-x fbase-y 196.0 14.0)))))
    (define p5-has-home-th?
      (and p5-has-owned-home-th?
           (<= (length combat-units) 3)))
    (define p5-early-home-breachers
      (if p5-has-home-th?
          (for/list ([e (in-list enemy-units)]
                     #:when (and (hash? e)
                                 (p5-enemy-combat-record? e)
                                 (not (p5-snapshot-entity? e))
                                 (not (eq? (hash-ref e 'hallucination #f) #t))
                                 (let ([cv (hash-ref e 'cloak #f)])
                                   (not (or (eqv? cv 1) (eq? cv 'cloaked))))
                                 (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f))
                                 (let ([ex0 (exact->inexact (hash-ref e 'x 9999.0))]
                                       [ey0 (exact->inexact (hash-ref e 'y 9999.0))])
                                   (or (l34-within-r2? ex0 ey0 fbase-x fbase-y 400.0 20.0)
                                       (l34-within-r2? ex0 ey0 fnat-x fnat-y 324.0 18.0)))))
            e)
          '()))

    ;; Home-Defense Counter-Wave Split against light mobile harassment:
    ;; When we field a large army (`>= 50` combat supply, `>= 10` combat units) and ONLY `<= 6` light
    ;; mobile harassers (`reaper`/`zergling`/`adept`/`hellion`/`banshee`/`oracle`/`phoenix`/
    ;; `mutalisk`/`dark-templar`) threaten our home bases (`<= 28t`) with ZERO heavy home enemies,
    ;; leave ONLY the closest `~30%` (min 4, max 12) defenders at home and dispatch the remaining
    ;; `~65-70%` counter-wave straight across the map to finish the enemy base!
    (define p5-home-anchor-pts
      (let ([th-pts
             (for/list ([b (in-list (if has-fp?
                                        (frame-perception-ally-ths fp)
                                        (or (combat-micro-ctx-ally-bldgs ctx) '())))]
                        #:when (and (hash? b)
                                    (real? (hash-ref b 'x #f)) (real? (hash-ref b 'y #f))
                                    (or has-fp?
                                        (memq (fast-canonical-structure-sym (unit-type-sym b))
                                              '(nexus hatchery lair hive command-center orbital-command planetary-fortress)))))
               (cons (exact->inexact (hash-ref b 'x base-x))
                     (exact->inexact (hash-ref b 'y base-y))))])
        (cons (cons fbase-x fbase-y) (cons (cons fnat-x fnat-y) th-pts))))
    (define (p5-near-home-28? x y)
      (define fx0 (exact->inexact x))
      (define fy0 (exact->inexact y))
      (for/or ([pt (in-list p5-home-anchor-pts)])
        (fl<= (fast-dist2d fx0 fy0 (car pt) (cdr pt)) 28.0)))
    (define p5-vis-enemy-combat-sup
      (if live-obs?
          (for/fold ([sup 0.0]) ([e (in-list enemy-units)])
            (if (and (hash? e)
                     (p5-enemy-combat-record? e)
                     (not (p5-snapshot-entity? e))
                     (not (eq? (hash-ref e 'hallucination #f) #t))
                     (not (memq (fast-canonical-unit-sym (unit-type-sym e))
                                '(scv probe drone mule overlord overlord-cocoon overlord-transport
                                  overseer overseer-siege-mode observer larva egg))))
                (fl+ sup (flmax 0.5 (exact->inexact (sc2-supply-cost (fast-canonical-unit-sym (unit-type-sym e)) 1))))
                sup))
          0.0))
    (define p5-enemy-known-combat-sup
      (flmax p5-vis-enemy-combat-sup (exact->inexact p5-owm-bel-sup)))
    ;; Gate counter-wave split strictly on offensive/victory posture and decisive supply dominance:
    ;; Gate `p5-light-harass-split-active?` strictly on offensive/victory posture AND decisive
    ;; combat-supply dominance (`>= 1.65 * (max 20.0 enemy-known-combat-sup)`) so parity/outnumbered
    ;; armies NEVER unsiege Tanks or march 70% blindly across the map against 1-6 Adepts/Phoenixes/Reapers!
    (define p5-light-harass-split-gate-ok?
      (and live-obs?
           p5-victory-posture?
           (>= p5-combat-sup 50.0)
           (>= p5-combat-sup (fl* 1.65 (flmax 20.0 p5-enemy-known-combat-sup)))
           (>= (length combat-units) 10)))
    (define-values (p5-light-home-harassers p5-heavy-home-enemies)
      (if p5-light-harass-split-gate-ok?
          (for/fold ([light '()] [heavy '()])
                    ([e (in-list enemy-units)]
                     #:when (and (hash? e)
                                 (p5-enemy-combat-record? e)
                                 (not (p5-snapshot-entity? e))
                                 (not (eq? (hash-ref e 'hallucination #f) #t))
                                 (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f))
                                 (p5-near-home-28? (hash-ref e 'x 9999.0) (hash-ref e 'y 9999.0))))
            (define ec (fast-canonical-unit-sym (unit-type-sym e)))
            (if (memq ec '(reaper zergling adept hellion banshee oracle phoenix mutalisk dark-templar))
                (values (cons e light) heavy)
                (values light (cons e heavy))))
          (values '() '())))
    (define p5-light-harass-split-active?
      (and p5-light-harass-split-gate-ok?
           (pair? p5-light-home-harassers)
           (<= (length p5-light-home-harassers) 6)
           (null? p5-heavy-home-enemies)))
    (define p5-home-guard-tags
      (if p5-light-harass-split-active?
          (let* ([n-har (exact->inexact (length p5-light-home-harassers))]
                 [hcx (/ (for/sum ([he (in-list p5-light-home-harassers)])
                           (exact->inexact (hash-ref he 'x base-x)))
                         n-har)]
                 [hcy (/ (for/sum ([he (in-list p5-light-home-harassers)])
                           (exact->inexact (hash-ref he 'y base-y)))
                         n-har)]
                 [har-has-air?
                  (for/or ([he (in-list p5-light-home-harassers)])
                    (or (eq? (hash-ref he 'flying #f) #t)
                        (eq? (hash-ref he 'is-flying #f) #t)
                        (fast-unit-is-flying-sym? (unit-type-sym he))))]
                 [guard-cap (min 12 (max 4 (inexact->exact (round (* 0.30 (length combat-units))))))]
                 [cands
                  (filter (lambda (cu)
                            (define cut (unit-type-sym cu))
                            (and (not (memq cut '(siege-tank-sieged liberator-ag lurker-burrowed
                                                  widow-mine-burrowed medivac warp-prism warp-prism-phasing
                                                  observer overseer overseer-siege-mode)))
                                 (real? (hash-ref cu 'x #f)) (real? (hash-ref cu 'y #f))))
                          combat-units)]
                 [ranked
                  (sort cands <
                        #:key (lambda (cu)
                                (define cut (unit-type-sym cu))
                                (define d (fast-dist2d (exact->inexact (hash-ref cu 'x base-x))
                                                       (exact->inexact (hash-ref cu 'y base-y))
                                                       hcx hcy))
                                (define air-pen (if (and har-has-air? (not (fast-can-attack-air? cut))) 40.0 0.0))
                                (+ d air-pen)))])
            (for/seteqv ([cu (in-list (take ranked (min guard-cap (length ranked))))])
              (hash-ref cu 'id -1)))
          (seteqv)))
    (define p5-prepped-non-home-enemies
      (if p5-light-harass-split-active?
          (let ([har-set (for/seteqv ([he (in-list p5-light-home-harassers)])
                           (hash-ref he 'id -1))])
            (filter (lambda (pv)
                      (not (set-member? har-set (hash-ref (vector-ref pv 0) 'id -2))))
                    prepped-eng-enemies))
          '()))
    (define l86-p5-push-pt
      (and live-obs? (hash? l34-sc) (hash-ref l34-sc 'l86-effective-push-pt #f)))
    (define l86-p5-choke-redir-pt
      (and live-obs? (hash? l34-sc) (hash-ref l34-sc 'l86-choke-redirect-xy #f)))
    (define l86-p5-choke-bl-fn
      (and live-obs? (hash? l34-sc) (hash-ref l34-sc 'l86-choke-bl-fn #f)))
    (define-values (p5-counter-attack-tx p5-counter-attack-ty)
      (cond
        [(and (pair? l86-p5-push-pt)
              (not (combat-micro-ctx-under-tactics-base-attack? ctx)))
         (values (safe-coord (car l86-p5-push-pt) p5-ex0)
                 (safe-coord (cdr l86-p5-push-pt) p5-ey0))]
        [p5-light-harass-split-active?
         (let ([far-eb
                (for/fold ([best #f] [bd +inf.0] #:result best)
                          ([eb (in-list (or (combat-micro-ctx-enemy-bldgs ctx) '()))]
                           #:when (and (hash? eb)
                                       (real? (hash-ref eb 'x #f)) (real? (hash-ref eb 'y #f))
                                       (not (p5-near-home-28? (hash-ref eb 'x base-x) (hash-ref eb 'y base-y)))))
                  (define bx0 (exact->inexact (hash-ref eb 'x p5-ex0)))
                  (define by0 (exact->inexact (hash-ref eb 'y p5-ey0)))
                  (define d (fast-dist2d fbase-x fbase-y bx0 by0))
                  (if (fl< d bd) (values eb d) (values best bd)))])
           (if far-eb
               (values (safe-coord (hash-ref far-eb 'x p5-ex0) p5-ex0)
                       (safe-coord (hash-ref far-eb 'y p5-ey0) p5-ey0))
               (values (safe-coord p5-ex0 base-x)
                       (safe-coord p5-ey0 base-y))))]
        [else
         (values p5-ex0 p5-ey0)]))
    (define p5-blink-hv-focus-ht
      (let ([st (combat-micro-ctx-splash-st ctx)])
        (and (hash? st)
             (if (immutable? st)
                 (hash-ref st 'stalker-blink-hv-focus-ht #f)
                 (hash-ref! st 'stalker-blink-hv-focus-ht make-hasheqv)))))
    (define p5-wounded-focus-tags
      (if (and (hash? l34-sc) (not (immutable? l34-sc)))
          (pooled-hasheqv! l34-sc 'wounded-focus-tags)
          (make-hasheqv)))
    (define p5-all-eng-by-id
      (and (pair? engagement-enemies)
           (or eng-enemy-by-id
               (let ([ht (pooled-hasheqv! l34-sc 'l44-all-eng-by-id)])
                 (for ([e (in-list engagement-enemies)] #:when (hash? e))
                   (define id0 (hash-ref e 'id #f))
                   (when (and (exact-integer? id0) (> id0 0))
                     (hash-set! ht id0 e)))
                 ht))))

    ;; Detect enemy Reapers inside Main (`< 18.0t` from main Nexus)
    ;; so defending Protoss Stalkers/Adepts tether strictly inside `<= 12.0t` of the main mineral line
    ;; instead of chasing a lone decoy Reaper off the plateau to the natural!
    (define p5-protoss-main-reapers
      (if (and live-obs?
               (eq? (hash-ref p5-obs 'race #f) 'Protoss)
               (pair? enemy-units))
          (for/list ([e (in-list enemy-units)]
                     #:when (and (hash? e)
                                 (not (p5-snapshot-entity? e))
                                 (eq? (fast-canonical-unit-sym (unit-type-sym e)) 'reaper)
                                 (real? (hash-ref e 'x #f))
                                 (real? (hash-ref e 'y #f))
                                 (fl< (fast-dist2d fbase-x fbase-y
                                                   (exact->inexact (hash-ref e 'x 9999.0))
                                                   (exact->inexact (hash-ref e 'y 9999.0)))
                                      18.0)))
            e)
          '()))
    ;; Loop 63: Precompute owned TownHall points (for Anti-Phoenix Battery-Anchor Stalker leash
    ;; AND Anti-SwarmHost No-Locust-Chase base-perimeter check), home-harassing Phoenixes, and
    ;; exposed Swarm Hosts once per tick.
    (define p5-owned-th-pts
      (for/list ([b (in-list (if has-fp?
                                 (frame-perception-ally-ths fp)
                                 (or (combat-micro-ctx-ally-bldgs ctx) '())))]
                 #:when (and (hash? b)
                             (real? (hash-ref b 'x #f)) (real? (hash-ref b 'y #f))
                             (or has-fp?
                                 (memq (fast-canonical-structure-sym (unit-type-sym b))
                                       '(nexus hatchery lair hive command-center orbital-command planetary-fortress)))))
        (cons (exact->inexact (hash-ref b 'x base-x))
              (exact->inexact (hash-ref b 'y base-y)))))
    (define p5-protoss-home-phoenixes
      (if (and live-obs?
               (eq? (hash-ref p5-obs 'race #f) 'Protoss)
               (pair? p5-owned-th-pts)
               (pair? enemy-units))
          (for/list ([e (in-list enemy-units)]
                     #:when (and (hash? e)
                                 (not (p5-snapshot-entity? e))
                                 (not (eq? (hash-ref e 'hallucination #f) #t))
                                 (eq? (fast-canonical-unit-sym (unit-type-sym e)) 'phoenix)
                                 (real? (hash-ref e 'x #f))
                                 (real? (hash-ref e 'y #f))
                                 (let ([px0 (exact->inexact (hash-ref e 'x 9999.0))]
                                       [py0 (exact->inexact (hash-ref e 'y 9999.0))])
                                   (for/or ([tp (in-list p5-owned-th-pts)])
                                     (fl<= (fast-dist2d px0 py0 (car tp) (cdr tp)) 26.0)))))
            e)
          '()))
    (define-values (p5-phx-anchor-x p5-phx-anchor-y p5-phoenix-anchor-stalker-tags)
      (if (>= (length p5-protoss-home-phoenixes) 2)
          (let* ([pn (exact->inexact (length p5-protoss-home-phoenixes))]
                 [pcx (fl/ (for/fold ([s 0.0]) ([pe (in-list p5-protoss-home-phoenixes)])
                             (fl+ s (exact->inexact (hash-ref pe 'x base-x))))
                           pn)]
                 [pcy (fl/ (for/fold ([s 0.0]) ([pe (in-list p5-protoss-home-phoenixes)])
                             (fl+ s (exact->inexact (hash-ref pe 'y base-y))))
                           pn)]
                 [harassed-th
                  (for/fold ([best (car p5-owned-th-pts)] [bd +inf.0] #:result best)
                            ([tp (in-list p5-owned-th-pts)])
                    (define d (fast-dist2d pcx pcy (car tp) (cdr tp)))
                    (if (fl< d bd) (values tp d) (values best bd)))]
                 [hx0 (car harassed-th)]
                 [hy0 (cdr harassed-th)]
                 ;; Anchor on ready mineral-line Shield Battery `<= 12t` of harassed Nexus if present!
                 [near-sb
                  (for/fold ([best #f] [bd 12.0] #:result best)
                            ([b (in-list (or (combat-micro-ctx-ally-bldgs ctx) '()))]
                             #:when (and (hash? b)
                                         (eq? (fast-canonical-structure-sym (unit-type-sym b)) 'shield-battery)
                                         (>= (exact->inexact (hash-ref b 'build-progress 1.0)) 1.0)
                                         (real? (hash-ref b 'x #f)) (real? (hash-ref b 'y #f))))
                    (define sbx (exact->inexact (hash-ref b 'x hx0)))
                    (define sby (exact->inexact (hash-ref b 'y hy0)))
                    (define d (fast-dist2d hx0 hy0 sbx sby))
                    (if (fl<= d bd) (values (cons sbx sby) d) (values best bd)))]
                 [ax (if near-sb (car near-sb) hx0)]
                 [ay (if near-sb (cdr near-sb) hy0)]
                 ;; Anchor 3-5 closest Stalkers (3 for 2 Phoenixes, 4 for 3, 5 for >= 4) without
                 ;; pulling the rest of the army off the map!
                 [anchor-cap (min 5 (max 3 (add1 (length p5-protoss-home-phoenixes))))]
                 [ally-stks
                  (filter (lambda (cu)
                            (and (hash? cu)
                                 (eq? (unit-type-sym cu) 'stalker)
                                 (real? (hash-ref cu 'x #f)) (real? (hash-ref cu 'y #f))))
                          combat-units)]
                 [home-stks
                  (filter (lambda (cu)
                            (fl<= (fast-dist2d ax ay
                                               (exact->inexact (hash-ref cu 'x 9999.0))
                                               (exact->inexact (hash-ref cu 'y 9999.0)))
                                  36.0))
                          ally-stks)]
                 [stk-pool (if (>= (length home-stks) 3) home-stks ally-stks)]
                 [ranked
                  (sort stk-pool <
                        #:key (lambda (cu)
                                (fast-dist2d ax ay
                                             (exact->inexact (hash-ref cu 'x 9999.0))
                                             (exact->inexact (hash-ref cu 'y 9999.0)))))])
            (values ax ay
                    (for/seteqv ([cu (in-list (take ranked (min anchor-cap (length ranked))))])
                      (hash-ref cu 'id -1))))
          (values fbase-x fbase-y (seteqv))))
    ;; Loop 64 P1 #4 (Anti-Mutalisk Mineral-Line Anchor): Mirror Anti-Phoenix leash for all races
    ;; when >= 2 enemy Mutalisks harass within 26.0t of any owned TownHall. Anchor 3-6 closest
    ;; home AA defenders within <= 8.5t of mineral-line AA static defense / Shield Battery / TH!
    (define p5-home-mutalisks
      (if (and live-obs?
               (pair? p5-owned-th-pts)
               (pair? enemy-units))
          (for/list ([e (in-list enemy-units)]
                     #:when (and (hash? e)
                                 (not (p5-snapshot-entity? e))
                                 (not (eq? (hash-ref e 'hallucination #f) #t))
                                 (eq? (fast-canonical-unit-sym (unit-type-sym e)) 'mutalisk)
                                 (real? (hash-ref e 'x #f))
                                 (real? (hash-ref e 'y #f))
                                 (let ([mx0 (exact->inexact (hash-ref e 'x 9999.0))]
                                       [my0 (exact->inexact (hash-ref e 'y 9999.0))])
                                   (for/or ([tp (in-list p5-owned-th-pts)])
                                     (fl<= (fast-dist2d mx0 my0 (car tp) (cdr tp)) 26.0)))))
            e)
          '()))
    (define-values (p5-muta-anchor-x p5-muta-anchor-y p5-muta-anchor-tags)
      (if (>= (length p5-home-mutalisks) 2)
          (let* ([mn (exact->inexact (length p5-home-mutalisks))]
                 [mcx (fl/ (for/fold ([s 0.0]) ([me (in-list p5-home-mutalisks)])
                             (fl+ s (exact->inexact (hash-ref me 'x base-x))))
                           mn)]
                 [mcy (fl/ (for/fold ([s 0.0]) ([me (in-list p5-home-mutalisks)])
                             (fl+ s (exact->inexact (hash-ref me 'y base-y))))
                           mn)]
                 [harassed-th
                  (for/fold ([best (car p5-owned-th-pts)] [bd +inf.0] #:result best)
                            ([tp (in-list p5-owned-th-pts)])
                    (define d (fast-dist2d mcx mcy (car tp) (cdr tp)))
                    (if (fl< d bd) (values tp d) (values best bd)))]
                 [hx0 (car harassed-th)]
                 [hy0 (cdr harassed-th)]
                 [near-aa-def
                  (for/fold ([best #f] [bd 12.0] #:result best)
                            ([b (in-list (or (combat-micro-ctx-ally-bldgs ctx) '()))]
                             #:when (and (hash? b)
                                         (memq (fast-canonical-structure-sym (unit-type-sym b))
                                               '(spore-crawler missile-turret shield-battery photon-cannon))
                                         (>= (exact->inexact (hash-ref b 'build-progress 1.0)) 1.0)
                                         (real? (hash-ref b 'x #f)) (real? (hash-ref b 'y #f))))
                    (define bx0 (exact->inexact (hash-ref b 'x hx0)))
                    (define by0 (exact->inexact (hash-ref b 'y hy0)))
                    (define d (fast-dist2d hx0 hy0 bx0 by0))
                    (if (fl<= d bd) (values (cons bx0 by0) d) (values best bd)))]
                 [ax (if near-aa-def (car near-aa-def) hx0)]
                 [ay (if near-aa-def (cdr near-aa-def) hy0)]
                 [anchor-cap (min 6 (max 3 (add1 (length p5-home-mutalisks))))]
                 [ally-aa
                  (filter (lambda (cu)
                            (and (hash? cu)
                                 (memq (unit-type-sym cu)
                                       '(stalker phoenix archon
                                         queen hydralisk corruptor
                                         marine thor viking viking-fighter))
                                 (real? (hash-ref cu 'x #f)) (real? (hash-ref cu 'y #f))))
                          combat-units)]
                 [home-aa
                  (filter (lambda (cu)
                            (fl<= (fast-dist2d ax ay
                                               (exact->inexact (hash-ref cu 'x 9999.0))
                                               (exact->inexact (hash-ref cu 'y 9999.0)))
                                  36.0))
                          ally-aa)]
                 [aa-pool (if (>= (length home-aa) 3) home-aa ally-aa)]
                 [ranked
                  (sort aa-pool <
                        #:key (lambda (cu)
                                (fast-dist2d ax ay
                                             (exact->inexact (hash-ref cu 'x 9999.0))
                                             (exact->inexact (hash-ref cu 'y 9999.0)))))])
            (values ax ay
                    (for/seteqv ([cu (in-list (take ranked (min anchor-cap (length ranked))))])
                      (hash-ref cu 'id -1))))
          (values fbase-x fbase-y (seteqv))))
    (define p5-exposed-swarm-hosts
      (if (and live-obs? (pair? enemy-units))
          (for/list ([e (in-list enemy-units)]
                     #:when (and (hash? e)
                                 (not (p5-snapshot-entity? e))
                                 (hash-has-key? RUNTIME-SWARM-HOST-SET (unit-type-sym e))
                                 (let ([cv (hash-ref e 'cloak #f)])
                                   (not (or (eqv? cv 1) (eq? cv 'cloaked))))
                                 (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f))))
            e)
          '()))
    (define p5-live-locusts
      (if (and live-obs? (pair? enemy-units))
          (for/list ([e (in-list enemy-units)]
                     #:when (and (hash? e)
                                 (not (p5-snapshot-entity? e))
                                 (hash-has-key? RUNTIME-LOCUST-SET (unit-type-sym e))
                                 (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f))))
            e)
          '()))
    (define p5-live-locust-cnt (length p5-live-locusts))
    (define p5-exposed-sh-cnt (length p5-exposed-swarm-hosts))
    ;; Loop 79 Pass 2 (`sh-d03` Tank-Behind-Hellbat Role Layering): Precompute friendly Hellbat/Bio
    ;; frontline centroid once/step so unsieged Siege Tanks stay behind Hellbats/Bio (`inv -> 0%`)!
    (define p5-tank-screen-centroid
      (if live-obs?
          (let-values ([(sx sy c)
                        (for/fold ([sx 0.0] [sy 0.0] [c 0]) ([cu (in-list combat-units)])
                          (if (and (hash? cu)
                                   (memq (unit-type-sym cu) '(hellbat marine marauder))
                                   (real? (hash-ref cu 'x #f)) (real? (hash-ref cu 'y #f)))
                              (values (fl+ sx (exact->inexact (hash-ref cu 'x 0.0)))
                                      (fl+ sy (exact->inexact (hash-ref cu 'y 0.0)))
                                      (add1 c))
                              (values sx sy c)))])
            (and (> c 0)
                 (cons (fl/ sx (exact->inexact c))
                       (fl/ sy (exact->inexact c)))))
          #f))
    (define p5-pure-liberator-squad?
      (and live-obs?
           (pair? combat-units)
           (for/and ([cu (in-list combat-units)])
             (and (hash? cu)
                  (memq (unit-type-sym cu) '(liberator liberator-ag))))))

    ;; L59 Tier-1A (`#1499` + `#1523`): Run `plan-siege-tank-targets` (`#:only-on-splash-risk? #t`)
    ;; AFTER `p5-light-harass-split-active?` / `p5-home-guard-tags` so dominant counter-wave Sieged
    ;; Tanks unsiege cleanly in Phase 5 (`L44-P0-1c` / `L45-T1a`) while staying-sieged tanks still
    ;; switch off friendly-splash-risk targets!
    (define p5-tank-splash-handled-set
      (let* ([p5-ally-units (or (combat-micro-ctx-ally-units ctx) '())]
             [fp-p5t (combat-micro-ctx-fp ctx)]
             [has-eligible-tank?
              (and (pair? enemy-units)
                   (or (not (frame-perception? fp-p5t))
                       (> (fp-ally-count fp-p5t 'siege-tank-sieged) 0))
                   (for/or ([u (in-list p5-ally-units)])
                     (and (hash? u)
                          (eq? (unit-type-sym u) 'siege-tank-sieged)
                          (let ([tid (hash-ref u 'id -1)])
                            (and (not (set-member? wave3-handled-tags tid))
                                 (not (and has-combat-skip-tags? (hash-has-key? combat-skip-tags tid)))
                                 (not (and p5-light-harass-split-active?
                                           (not (set-member? p5-home-guard-tags tid)))))))))])
        (and has-eligible-tank?
             (let ([handled (mutable-seteqv)])
               (for ([std (in-list (plan-siege-tank-targets p5-ally-units enemy-units #:only-on-splash-risk? #t #:perception fp-p5t))])
                 (define stid (unit-mode-directive-unit-tag std))
                 (when (and (not (set-member? wave3-handled-tags stid))
                            (not (and has-combat-skip-tags? (hash-has-key? combat-skip-tags stid)))
                            (not (and p5-light-harass-split-active?
                                      (not (set-member? p5-home-guard-tags stid)))))
                   (set-add! wave3-handled-tags stid)
                   (set-add! handled stid)
                   (l34-emit-preserved! ctx (unit-mode-directive->sexp std))))
               handled))))

    (define p5-has-seismic-spines?
      (or (not live-upgrades-tracked?)
          (l34-has-upgrade? ctx 'seismic-spines)))
    (define p5-leapfrog-defending-home?
      (or (combat-micro-ctx-enemy-within-14-of-th? ctx)
          under-tactics-base-attack?
          p5-l64-defensive-muster?
          siege-line-hold?
          suppress-attack?))
    (define p5-leapfrog-outnumbered?
      (< (exact->inexact local-val-ratio) 0.90))
    ;; Strictly require actual enemy combat units or static defensive structures (exclude
    ;; workers/scouts/harmless buildings) AND exclude freshly spawned unsieged Tanks/Lurkers
    ;; still sitting inside own main/natural with zero nearby enemy combat threat (`<= 16t`)
    ;; so a lone scouting worker or distant enemy NEVER sieges home reinforcements!
    (define (p5-lf-threat-enemy? e)
      (and (hash? e)
           (not (p5-snapshot-entity? e))
           (real? (hash-ref e 'x #f))
           (real? (hash-ref e 'y #f))
           (let* ([et (unit-type-sym e)]
                  [cs (fast-canonical-structure-sym et)])
             (or (hash-has-key? RUNTIME-STATIC-DEFENSE-SET et)
                 (hash-has-key? RUNTIME-STATIC-DEFENSE-SET cs)
                 (eq? et 'queen)
                 (and (not (hash-ref e 'structure? #f))
                      (combat-unit-record? e))))))
    (define p5-lf-combat-enemies
      (if live-obs?
          (let ([from-eng (filter p5-lf-threat-enemy? engagement-enemies)])
            (if (pair? from-eng)
                from-eng
                (filter (lambda (b)
                          (and (hash? b)
                               (not (p5-snapshot-entity? b))
                               (real? (hash-ref b 'x #f))
                               (real? (hash-ref b 'y #f))
                               (let* ([bt (unit-type-sym b)]
                                      [cs (fast-canonical-structure-sym bt)])
                                 (or (hash-has-key? RUNTIME-STATIC-DEFENSE-SET bt)
                                     (hash-has-key? RUNTIME-STATIC-DEFENSE-SET cs)))))
                        (or (combat-micro-ctx-enemy-bldgs ctx) '()))))
          '()))
    (define-values (p5-lf-target-x p5-lf-target-y)
      (if (pair? p5-lf-combat-enemies)
          (let-values ([(sx sy cnt)
                        (for/fold ([sx 0.0] [sy 0.0] [cnt 0])
                                  ([e (in-list p5-lf-combat-enemies)])
                          (values (fl+ sx (exact->inexact (hash-ref e 'x 0.0)))
                                  (fl+ sy (exact->inexact (hash-ref e 'y 0.0)))
                                  (add1 cnt)))])
            (values (fl/ sx (exact->inexact cnt))
                    (fl/ sy (exact->inexact cnt))))
          (values p5-ex0 p5-ey0)))
    (define (p5-lf-unit-advancing-eligible? cu sieged?)
      (define cx (exact->inexact (hash-ref cu 'x fbase-x)))
      (define cy (exact->inexact (hash-ref cu 'y fbase-y)))
      (define in-home-spawn-zone?
        (and (not sieged?)
             (or (fl<= (fast-dist2d cx cy fbase-x fbase-y) 24.0)
                 (fl<= (fast-dist2d cx cy fnat-x fnat-y) 20.0))))
      (or (not in-home-spawn-zone?)
          (for/or ([e (in-list p5-lf-combat-enemies)])
            (fl<= (fast-dist2d cx cy
                               (exact->inexact (hash-ref e 'x 9999.0))
                               (exact->inexact (hash-ref e 'y 9999.0)))
                  16.0))))
    (define p5-splash-st-root (combat-micro-ctx-splash-st ctx))
    (define p5-tank-leapfrog-ht
      (if (and live-obs?
               (not p5-leapfrog-defending-home?)
               (not p5-leapfrog-outnumbered?)
               (pair? p5-lf-combat-enemies))
          (let ([tanks (filter (lambda (cu)
                                 (and (hash? cu)
                                      (memq (unit-type-sym cu) '(siege-tank siege-tank-sieged))
                                      (p5-lf-unit-advancing-eligible?
                                       cu
                                       (or (eq? (unit-type-sym cu) 'siege-tank-sieged)
                                           (eq? (hash-ref cu 'sieged #f) #t)))))
                               combat-units)])
            (if (>= (length tanks) 2)
                (plan-fractional-siege-leapfrog
                 tanks p5-lf-target-x p5-lf-target-y frame
                 #:sieged-pred (lambda (cu)
                                 (or (eq? (unit-type-sym cu) 'siege-tank-sieged)
                                     (eq? (hash-ref cu 'sieged #f) #t)))
                 #:anchor-fraction (/ 2.0 3.0)
                 #:step-dist 4.5
                 #:min-leapfrog-dist 11.0
                 #:max-leapfrog-dist 22.0
                 #:cadence-frames (SC2-SECONDS->FRAMES 4.0)
                 #:defending-home? p5-leapfrog-defending-home?
                 #:outnumbered? p5-leapfrog-outnumbered?
                 #:map-width p5-corr-map-w
                 #:map-height p5-corr-map-h
                 #:state-ht (and (hash? p5-splash-st-root)
                                 (hash-ref! p5-splash-st-root 'tank-leapfrog-st make-hasheq)))
                (hasheqv)))
          (hasheqv)))
    (define p5-lurker-leapfrog-ht
      (if (and live-obs?
               (not p5-leapfrog-defending-home?)
               (not p5-leapfrog-outnumbered?)
               (pair? p5-lf-combat-enemies))
          (let ([lurkers (filter (lambda (cu)
                                   (and (hash? cu)
                                        (memq (unit-type-sym cu)
                                              '(lurker lurker-mp lurker-burrowed lurker-mp-burrowed))
                                        (p5-lf-unit-advancing-eligible?
                                         cu
                                         (or (memq (unit-type-sym cu) '(lurker-burrowed lurker-mp-burrowed))
                                             (eq? (hash-ref cu 'burrowed #f) #t)
                                             (eq? (hash-ref cu 'is-burrowed #f) #t)))))
                                 combat-units)])
            (if (>= (length lurkers) 2)
                (plan-fractional-siege-leapfrog
                 lurkers p5-lf-target-x p5-lf-target-y frame
                 #:sieged-pred (lambda (cu)
                                 (or (memq (unit-type-sym cu) '(lurker-burrowed lurker-mp-burrowed))
                                     (eq? (hash-ref cu 'burrowed #f) #t)
                                     (eq? (hash-ref cu 'is-burrowed #f) #t)))
                 #:anchor-fraction 0.50
                 #:step-dist 3.0
                 #:min-leapfrog-dist (if p5-has-seismic-spines? 8.5 7.0)
                 #:max-leapfrog-dist (if p5-has-seismic-spines? 18.5 16.0)
                 #:cadence-frames (SC2-SECONDS->FRAMES 4.0)
                 #:defending-home? p5-leapfrog-defending-home?
                 #:outnumbered? p5-leapfrog-outnumbered?
                 #:map-width p5-corr-map-w
                 #:map-height p5-corr-map-h
                 #:state-ht (and (hash? p5-splash-st-root)
                                 (hash-ref! p5-splash-st-root 'lurker-leapfrog-st make-hasheq)))
                (hasheqv)))
          (hasheqv)))

    ;; Precompute visible enemy Nydus Worms (`nydus-canal`/`nydus-worm` <= 32t of own TH)
    ;; so nearby defenders immediately focus-fire emerging worms before units unload!
    (define p5-home-nydus-targets
      (let ([th-anchors
             (cond
               [(pair? p5-owned-th-pts) p5-owned-th-pts]
               [(not (combat-micro-ctx-skip-build-order? ctx))
                (list (cons fbase-x fbase-y) (cons fnat-x fnat-y))]
               [else '()])])
        (if (null? th-anchors)
            '()
            (let ([seen (make-hasheqv)]
                  [out '()])
              (define (maybe-add-nydus! rec)
                (when (and (hash? rec)
                           (not (p5-snapshot-entity? rec))
                           (real? (hash-ref rec 'x #f))
                           (real? (hash-ref rec 'y #f)))
                  (define nid (hash-ref rec 'id 0))
                  (define raw-t (unit-type-sym rec))
                  (define cs (fast-canonical-structure-sym raw-t))
                  (when (and (exact-integer? nid) (> nid 0)
                             (not (hash-has-key? seen nid))
                             (or (memq raw-t '(nydus-canal nydus-worm))
                                 (memq cs '(nydus-canal nydus-worm))))
                    (define nx0 (exact->inexact (hash-ref rec 'x 9999.0)))
                    (define ny0 (exact->inexact (hash-ref rec 'y 9999.0)))
                    (when (for/or ([tp (in-list th-anchors)])
                            (fl<= (fast-dist2d nx0 ny0 (car tp) (cdr tp)) 32.0))
                      (hash-set! seen nid #t)
                      (set! out (cons rec out))))))
              (for ([b (in-list (or (combat-micro-ctx-enemy-bldgs ctx) '()))]) (maybe-add-nydus! b))
              (for ([e (in-list enemy-units)]) (maybe-add-nydus! e))
              (for ([e (in-list engagement-enemies)]) (maybe-add-nydus! e))
              out))))

    ;; Precompute friendly lowered Supply Depots that need raising right now because enemy
    ;; ground rushers are within <= 12.0t (or >= 3 enemy workers), storing `#(dx dy rx ry)`
    ;; so nearby friendly ground defenders hold/step off the Depot footprint until it raises!
    (define p5-raising-wall-depots
      (let ([ab (or (combat-micro-ctx-ally-bldgs ctx) '())])
        (if (or (null? ab) (null? enemy-units))
            '()
            (for/fold ([acc '()])
                      ([b (in-list ab)]
                       #:when (and (hash? b)
                                   (eq? (unit-type-sym b) 'supply-depot-lowered)
                                   (>= (exact->inexact (hash-ref b 'build-progress 1.0)) 0.99)
                                   (real? (hash-ref b 'x #f))
                                   (real? (hash-ref b 'y #f))))
              (define dx (exact->inexact (hash-ref b 'x 0.0)))
              (define dy (exact->inexact (hash-ref b 'y 0.0)))
              (define-values (best-rx best-ry best-d2 w-cnt)
                (for/fold ([brx #f] [bry #f] [bd2 144.01] [wc 0])
                          ([e (in-list enemy-units)]
                           #:when (and (hash? e)
                                       (not (p5-snapshot-entity? e))
                                       (not (eq? (hash-ref e 'flying #f) #t))
                                       (not (eq? (hash-ref e 'flying? #f) #t))
                                       (not (eq? (hash-ref e 'is-flying #f) #t))
                                       (not (hash-ref e 'structure? #f))
                                       (real? (hash-ref e 'x #f))
                                       (real? (hash-ref e 'y #f))))
                  (define et (unit-type-sym e))
                  (define ex0 (exact->inexact (hash-ref e 'x 9999.0)))
                  (define ey0 (exact->inexact (hash-ref e 'y 9999.0)))
                  (define ddx (fl- ex0 dx))
                  (define ddy (fl- ey0 dy))
                  (define d2 (fl+ (fl* ddx ddx) (fl* ddy ddy)))
                  (cond
                    [(fl> d2 144.0) (values brx bry bd2 wc)]
                    [(memq et '(scv probe drone mule))
                     (define nwc (add1 wc))
                     (if (and (>= nwc 3) (fl< d2 bd2))
                         (values ex0 ey0 d2 nwc)
                         (values brx bry bd2 nwc))]
                    [(combat-unit-excluded-sym? et) (values brx bry bd2 wc)]
                    [(fl< d2 bd2) (values ex0 ey0 d2 wc)]
                    [else (values brx bry bd2 wc)])))
              (if best-rx
                  (cons (vector dx dy best-rx best-ry) acc)
                  acc)))))

    (define p5-p7-reserved-harass-set
      (let ([s (and (hash? l34-sc) (hash-ref l34-sc 'l59-p7-reserved-harass-tags #f))])
        (and (generic-set? s) (not (set-empty? s)) s)))
    (define p5-p7-reserved-punish-set
      (let ([s (and (hash? l34-sc) (hash-ref l34-sc 'l82-p7-reserved-punish-tags #f))])
        (and (generic-set? s) (not (set-empty? s)) s)))
    (define p5-eff-owned-th-pts
      (cond
        [(pair? p5-owned-th-pts) p5-owned-th-pts]
        [(>= live-owned-townhalls 2)
         (list (cons fbase-x fbase-y) (cons fnat-x fnat-y))]
        [(= live-owned-townhalls 1)
         (list (cons fbase-x fbase-y))]
        [else '()]))
    (define-values (p5-disengage-anchor-x p5-disengage-anchor-y)
      (let ([pre-arc (and (hash? l34-sc) (hash-ref l34-sc 'l88-pre-arc-anchor-pt #f))]
            [fbx (and (hash? l34-sc) (hash-ref l34-sc 'l64-fallback-x #f))]
            [fby (and (hash? l34-sc) (hash-ref l34-sc 'l64-fallback-y #f))]
            [mfa (and (hash? l34-sc) (hash-ref l34-sc 'mining-frontier-anchor #f))])
        (cond
          [(and (pair? pre-arc) (real? (car pre-arc)) (real? (cdr pre-arc)))
           (values (exact->inexact (car pre-arc)) (exact->inexact (cdr pre-arc)))]
          [(and (real? fbx) (real? fby))
           (values (exact->inexact fbx) (exact->inexact fby))]
          [(and (pair? mfa) (real? (car mfa)) (real? (cdr mfa)))
           (values (exact->inexact (car mfa)) (exact->inexact (cdr mfa)))]
          [(>= (length p5-eff-owned-th-pts) 2)
           (values fnat-x fnat-y)]
          [(pair? p5-eff-owned-th-pts)
           (values (caar p5-eff-owned-th-pts) (cdar p5-eff-owned-th-pts))]
          [else
           (values fnat-x fnat-y)])))
    (for ([u (in-list (if endgame-harmless-only-sweep? '() combat-units))])
      (define uid (hash-ref u 'id 101))
      (define u-ab-id (if live-obs? (hash-ref u 'order-ability-id 0) 0))
      (define protected-class (and (> u-ab-id 0) (fast-order-protection-class u-ab-id)))
      (define post-blink-focus-ready?
        (and (eq? (unit-type-sym u) 'stalker)
             p5-blink-hv-focus-ht
             (let ([bf-rec (hash-ref p5-blink-hv-focus-ht uid #f)])
               (and (pair? bf-rec) (<= frame (cdr bf-rec))))
             (let ([raw-wcd (hash-ref u 'weapon-cooldown (hash-ref u 'weapon_cooldown 0.0))])
               (or (not (real? raw-wcd)) (<= (exact->inexact raw-wcd) 0.05)))))
      (define reaper-kd8-or-kite-ready?
        (and (eq? (unit-type-sym u) 'reaper)
             (let* ([cd-tbl (combat-micro-ctx-cd-table ctx)]
                    [last-kd8 (and (hash? cd-tbl) (hash-ref cd-tbl (list 'kd8-charge uid) #f))]
                    [kd8-ready? (or (not (exact-integer? last-kd8)) (>= (- frame last-kd8) 314))]
                    [raw-wcd (hash-ref u 'weapon-cooldown (hash-ref u 'weapon_cooldown 0.0))])
               (or kd8-ready? (and (real? raw-wcd) (> (exact->inexact raw-wcd) 0.08))))))
      (define skip?
        (or (and has-combat-skip-tags? (hash-has-key? combat-skip-tags uid))
            (and p5-p7-reserved-harass-set (set-member? p5-p7-reserved-harass-set uid))
            (and p5-p7-reserved-punish-set (set-member? p5-p7-reserved-punish-set uid))
            (and p5-tank-splash-handled-set (set-member? p5-tank-splash-handled-set uid))
            (and live-obs? (memq protected-class '(morph channel cast-walk)))
            (and (not post-blink-focus-ready?)
                 (not reaper-kd8-or-kite-ready?)
                 oledger
                 (order-ledger-unit-in-attack-swing? oledger u))))
      (when (and (eq? (unit-type-sym u) 'carrier)
                 ((combat-micro-ctx-allow-action?! ctx) (list 'carrier-int uid) frame 68))
        (l34-emit! ctx (list 'cast-spell uid 'build-interceptors uid)))
      (define unit-in-counter-wave?
        (and p5-light-harass-split-active?
             (not (set-member? p5-home-guard-tags uid))
             (not (memq (unit-type-sym u)
                        '(queen observer overseer overseer-siege-mode warp-prism warp-prism-phasing)))))
      (define-values (ux uy ut target-enemy prepped-hit? used-peel-tgt?)
        (if skip?
            (values 0.0 0.0 'marine #f #f #f)
            (let ([x (hash-ref u 'x base-x)]
                  [y (hash-ref u 'y base-y)]
                  [t (unit-type-sym u)])
              ;; L44-P0-1a + L49-W1: Stalker post-blink HV focus-fire lock (`40f` after `stalker-blink-forward-snipe`);
              ;; once the initial HV target dies, automatically chain-focus the nearest living Sieged Tank /
              ;; Colossus / Liberator-AG / Disruptor / HT within `<= 8.5t` so Stalkers finish ALL Tanks/Colossi!
              (define blink-hv-tgt
                (and (eq? t 'stalker)
                     p5-blink-hv-focus-ht
                     p5-all-eng-by-id
                     (real? x) (real? y)
                     (let ([bf-rec (hash-ref p5-blink-hv-focus-ht uid #f)])
                       (and (pair? bf-rec)
                            (<= frame (cdr bf-rec))
                            (let ([fx0 (exact->inexact x)] [fy0 (exact->inexact y)])
                              (or (let ([he (hash-ref p5-all-eng-by-id (car bf-rec) #f)])
                                    (and (hash? he)
                                         (real? (hash-ref he 'x #f)) (real? (hash-ref he 'y #f))
                                         (<= (fast-dist2d fx0 fy0
                                                          (exact->inexact (hash-ref he 'x 9999.0))
                                                          (exact->inexact (hash-ref he 'y 9999.0)))
                                             8.5)
                                         he))
                                  (let ([chained
                                         (for/fold ([best #f] [best-sc +inf.0] #:result best)
                                                   ([he (in-list engagement-enemies)]
                                                    #:when (and (hash? he)
                                                                (memq (unit-type-sym he)
                                                                      '(siege-tank-sieged colossus tempest liberator-ag brood-lord broodlord disruptor high-templar))
                                                                (real? (hash-ref he 'x #f)) (real? (hash-ref he 'y #f))))
                                           (define d (fast-dist2d fx0 fy0
                                                                  (exact->inexact (hash-ref he 'x 9999.0))
                                                                  (exact->inexact (hash-ref he 'y 9999.0))))
                                           (if (fl<= d 8.5)
                                               (let ([sc (fl+ d (fl* 0.03 (exact->inexact (unit-total-hp-and-shield he))))])
                                                 (if (fl< sc best-sc) (values he sc) (values best best-sc)))
                                               (values best best-sc)))])
                                    (when chained
                                      (define ctid (hash-ref chained 'id 0))
                                      (when (and (exact-integer? ctid) (> ctid 0))
                                        (hash-set! p5-blink-hv-focus-ht uid
                                                   (cons ctid (max (cdr bf-rec) (+ frame 45))))))
                                    chained)))))))
              (define peel-tgt
                (and (not blink-hv-tgt)
                     (pair? p5-ghost-peel-enemies)
                     (memq t '(marine marauder hellbat))
                     (real? x) (real? y)
                     (let* ([fx (exact->inexact x)] [fy (exact->inexact y)]
                            [pst (fast-unit-combat-stats t)]
                            [p-air-lim (fl+ (if (hash? pst) (exact->inexact (hash-ref pst 'air-range 5.0)) 5.0) 1.0)])
                       (for/fold ([best #f] [best-sc +inf.0] #:result best)
                                 ([pe (in-list p5-ghost-peel-enemies)])
                         (define dx (fl- fx (exact->inexact (hash-ref pe 'x 9999.0))))
                         (define dy (fl- fy (exact->inexact (hash-ref pe 'y 9999.0))))
                         (define d2 (fl+ (fl* dx dx) (fl* dy dy)))
                         (if (fl<= d2 81.0)
                             (let* ([d (flsqrt d2)]
                                    [pfly?
                                     (or (eq? (hash-ref pe 'flying #f) #t)
                                         (eq? (hash-ref pe 'flying? #f) #t)
                                         (eq? (hash-ref pe 'is-flying #f) #t)
                                         (fast-unit-is-flying-sym? (unit-type-sym pe)))]
                                    [pcliff-pen
                                     (if (and pfly?
                                              (eq? (hash-ref pe 'over-unpathable-airspace? #f) #t)
                                              (fl> d p-air-lim))
                                         80.0
                                         0.0)]
                                    [sc (fl+ (fl+ d (fl* 0.02 (exact->inexact (hash-ref pe 'hp 100.0)))) pcliff-pen)])
                               (if (fl< sc best-sc) (values pe sc) (values best best-sc)))
                             (values best best-sc))))))
              (define early-home-breach-tgt
                (and (not blink-hv-tgt)
                     (not peel-tgt)
                     p5-has-home-th?
                     (pair? p5-early-home-breachers)
                     (not (l34-solo-harass-exempt-unit? ctx u))
                     (real? x) (real? y)
                     (or (l34-within-r2? x y fbase-x fbase-y 676.0 26.0)
                         (l34-within-r2? x y fnat-x fnat-y 576.0 24.0))
                     (let* ([ust (fast-unit-combat-stats t)]
                            [ug (if (hash? ust) (exact->inexact (hash-ref ust 'ground-dps 0.0)) 0.0)]
                            [ua (if (hash? ust) (exact->inexact (hash-ref ust 'air-dps 0.0)) 0.0)]
                            [u-ground? (not (fast-unit-is-flying-sym? t))]
                            [u-air-lim (fl+ (if (hash? ust) (exact->inexact (hash-ref ust 'air-range 6.0)) 6.0) 1.0)])
                       (for/fold ([best #f] [best-sc +inf.0] #:result best)
                                 ([be (in-list p5-early-home-breachers)])
                         (define bfly?
                           (or (eq? (hash-ref be 'flying #f) #t)
                               (eq? (hash-ref be 'flying? #f) #t)
                               (eq? (hash-ref be 'is-flying #f) #t)
                               (fast-unit-is-flying-sym? (unit-type-sym be))))
                         (define hit? (if bfly? (fl> ua 0.0) (fl> ug 0.0)))
                         (if hit?
                             (let* ([bx0 (exact->inexact (hash-ref be 'x 9999.0))]
                                    [by0 (exact->inexact (hash-ref be 'y 9999.0))]
                                    ;; L43-P0-1d (`e03` Marine focus-fire on lowest-EHP Adept!):
                                    ;; Weight EHP strongly (`0.12*ehp + dist-to-unit`) so ALL early
                                    ;; defenders focus-fire the EXACT same injured breacher first!
                                    ;; L55-T1 (`#75`): Penalize (`+80.0`) unreachable cliff-decoy flyers!
                                    ;; L55-T12 (`#004`): Focus revealed Dark Templars (`-40.0`) ahead of Warp Prisms!
                                    [be-ehp (exact->inexact (unit-total-hp-and-shield be))]
                                    [du (fast-dist2d (exact->inexact x) (exact->inexact y) bx0 by0)]
                                    [dt-prio-adj (if (eq? (fast-canonical-unit-sym (unit-type-sym be)) 'dark-templar) -40.0 0.0)]
                                    [cliff-pen
                                     (if (and u-ground?
                                              bfly?
                                              (eq? (hash-ref be 'over-unpathable-airspace? #f) #t)
                                              (fl> du u-air-lim))
                                         80.0
                                         0.0)]
                                    [wb-eb (compute-in-range-wounded-focus-bonus
                                            (exact->inexact x) (exact->inexact y)
                                            (if bfly? (fl- u-air-lim 1.0)
                                                (exact->inexact (if (hash? ust) (hash-ref ust 'ground-range 5.0) 5.0)))
                                            be #:attacker-sym t #:attacker-unit u)]
                                    [sc (fl- (fl+ (fl+ (fl+ (fl* 0.12 be-ehp) du) dt-prio-adj) cliff-pen)
                                             wb-eb)])
                               (if (fl< sc best-sc) (values be sc) (values best best-sc)))
                             (values best best-sc))))))
              (cond
                [blink-hv-tgt (values x y t blink-hv-tgt #t #t)]
                [peel-tgt (values x y t peel-tgt #t #t)]
                [early-home-breach-tgt (values x y t early-home-breach-tgt #t #t)]
                [(and unit-in-counter-wave? (null? p5-prepped-non-home-enemies))
                 (values x y t #f #f #f)]
                [else
                 (let-values ([(te ph?)
                               ((combat-micro-ctx-select-target-from-prepped ctx)
                                x y
                                (if unit-in-counter-wave? p5-prepped-non-home-enemies prepped-eng-enemies)
                                t ally-has-stealth?)])
                   (define skip-wounded-override?
                     (or (not (real? x)) (not (real? y))
                         (not (eq? p5-carrier-mode 'none))
                         (memq t '(baneling baneling-burrowed medivac warp-prism warp-prism-phasing
                                   observer observer-siege-mode overseer overseer-siege-mode
                                   raven viper infestor infestor-burrowed high-templar))
                         (and (hash? te)
                              (let* ([te-raw (unit-type-sym te)]
                                     [te-cs (fast-canonical-unit-sym te-raw)]
                                     [te-sc (fast-canonical-structure-sym te-raw)])
                                (or (eq? te-cs 'dark-templar)
                                    (and (eq? te-cs 'baneling)
                                         (real? (hash-ref te 'x #f)) (real? (hash-ref te 'y #f))
                                         (fl<= (fast-dist2d (exact->inexact x) (exact->inexact y)
                                                            (exact->inexact (hash-ref te 'x 9999.0)) ; physics: off-map sentinel coord
                                                            (exact->inexact (hash-ref te 'y 9999.0))) ; physics: off-map sentinel coord
                                               5.5)) ; physics: <= 5.5t point-blank Baneling priority
                                    (and ally-has-stealth?
                                         (or (memq te-cs '(observer observer-siege-mode overseer overseer-siege-mode
                                                           raven missile-turret photon-cannon spore-crawler))
                                             (eq? te-sc 'pylon)))
                                    (and (memq t '(oracle hellion reaper banshee adept))
                                         (memq te-cs '(scv probe drone mule))))))))
                   (if skip-wounded-override?
                       (values x y t te ph? #f)
                       (let* ([fx0 (exact->inexact x)]
                              [fy0 (exact->inexact y)]
                              [t-cs (fast-canonical-unit-sym t)]
                              [ust0 (or (fast-unit-combat-stats t) (fast-unit-combat-stats t-cs))]
                              [u-gr0 (fl+ (exact->inexact (or (hash-ref u 'ground-range #f)
                                                              (and (hash? ust0) (hash-ref ust0 'ground-range 0.0))
                                                              0.0))
                                          (cond
                                            [(and (eq? t-cs 'hydralisk) (l34-has-upgrade? ctx 'grooved-spines)) 1.0] ; physics: +1.0t Grooved Spines
                                            [(and (eq? t-cs 'colossus) (l34-has-upgrade? ctx 'extended-thermal-lance)) 2.0] ; physics: +2.0t Thermal Lance
                                            [else 0.0]))]
                              [u-ar0 (fl+ (exact->inexact (or (hash-ref u 'air-range #f)
                                                              (and (hash? ust0) (hash-ref ust0 'air-range 0.0))
                                                              0.0))
                                          (cond
                                            [(and (eq? t-cs 'hydralisk) (l34-has-upgrade? ctx 'grooved-spines)) 1.0] ; physics: +1.0t Grooved Spines
                                            [(and (eq? t-cs 'phoenix) (l34-has-upgrade? ctx 'anion-pulse-crystals)) 2.0] ; physics: +2.0t Pulse-Crystals
                                            [else 0.0]))]
                              [u-max-r (flmax u-gr0 u-ar0)]
                              [cand-pool
                               (if unit-in-counter-wave?
                                   (for/list ([pv (in-list p5-prepped-non-home-enemies)])
                                     (if (vector? pv) (vector-ref pv 0) pv))
                                   (if (pair? eff-p5-engagement-enemies) eff-p5-engagement-enemies enemy-units))]
                              [wf-tgt
                               (and (fl> u-max-r 0.0)
                                    (select-in-range-wounded-focus-target
                                     fx0 fy0 t u-max-r cand-pool
                                     #:attacker-unit u
                                     #:ground-range u-gr0
                                     #:air-range u-ar0
                                     #:enemy-units enemy-units
                                     #:enemy-buildings (or (combat-micro-ctx-enemy-bldgs ctx) '())))]
                              [keep-hv-te?
                               (and wf-tgt
                                    (hash? te)
                                    (not (eq? wf-tgt te))
                                    (memq (fast-canonical-unit-sym (unit-type-sym te))
                                          '(siege-tank-sieged colossus disruptor high-templar infestor viper))
                                    (real? (hash-ref te 'x #f)) (real? (hash-ref te 'y #f))
                                    (fl<= (fast-dist2d fx0 fy0
                                                       (exact->inexact (hash-ref te 'x 9999.0)) ; physics: off-map sentinel coord
                                                       (exact->inexact (hash-ref te 'y 9999.0))) ; physics: off-map sentinel coord
                                          (fl+ u-max-r 1.0)) ; physics: in-range + 1.0t HV guard
                                    (not (hash-has-key? WOUNDED-SUSTAIN-ANCHOR-SET
                                                        (fast-canonical-unit-sym (unit-type-sym wf-tgt)))))])
                         (cond
                           [(and wf-tgt (not keep-hv-te?))
                            (when (fl> u-max-r 1.5) ; physics: > 1.5t ranged direct focus-fire lock
                              (define wf-cs (fast-canonical-unit-sym (unit-type-sym wf-tgt)))
                              (define-values (wf-ce wf-me) (unit-cur-and-max-ehp wf-tgt))
                              (when (or (hash-has-key? WOUNDED-SUSTAIN-ANCHOR-SET (unit-type-sym wf-tgt))
                                        (hash-has-key? WOUNDED-SUSTAIN-ANCHOR-SET wf-cs)
                                        (local-enemy-sustain-present? fx0 fy0 enemy-units (or (combat-micro-ctx-enemy-bldgs ctx) '()))
                                        (and (fl<= wf-ce 95.0) (fl>= wf-me 90.0))) ; physics: <= 95.0 EHP execute on >= 90-HP combat unit
                                (hash-set! p5-wounded-focus-tags uid #t)))
                            (values x y t wf-tgt #t #f)]
                           [else
                            (values x y t te ph? #f)]))))]))))

      ;; L33-P0-3 (`#58` fog-flicker Corruptor volley latch & `#18` isolated Phoenix/Colossus regroup)
      ;; + L36-P0-3 (`#31` Visual-QA Corruptor Dive vs Tempests)
      ;; + L39-P0-1f (`#72` Anti-Decoy Early Home Tether)
      ;; + L44-P0-1c (`#53` Counter-Wave Dispatch when `>= 50` supply faces `<= 6` light home harassers):
      ;; Evaluate staging BEFORE `(not target-enemy)` so fog-blind frames still hold lone Corruptors,
      ;; while ANY Corruptor group (`>= 4` Corruptors) caught inside Tempest fire range (`<= 16.5t`)
      ;; IMMEDIATELY DIVES inside `6t` weapon range via `(attack-unit uid cap-id)` instead of parking
      ;; passively at `10..15t` on the cliff edge eating free Tempest shots!
      (define pre-stage-handled?
        (and (not skip?)
             (cond
               [(and (pair? l86-p5-choke-redir-pt)
                     (pair? l86-p5-push-pt)
                     (procedure? l86-p5-choke-bl-fn)
                     (not suppress-attack?)
                     (not under-tactics-base-attack?)
                     (not (combat-micro-ctx-enemy-within-14-of-th? ctx))
                     (not (memq ut '(siege-tank-sieged liberator-ag lurker-burrowed
                                     widow-mine-burrowed medivac warp-prism warp-prism-phasing
                                     observer overseer overseer-siege-mode queen)))
                     (hash? target-enemy)
                     (real? (hash-ref target-enemy 'x #f))
                     (real? (hash-ref target-enemy 'y #f))
                     (l86-p5-choke-bl-fn (cons (exact->inexact (hash-ref target-enemy 'x 0.0))
                                               (exact->inexact (hash-ref target-enemy 'y 0.0))))
                     (let ([fux0 (exact->inexact ux)] [fuy0 (exact->inexact uy)])
                       (and (fl> (fast-dist2d fux0 fuy0
                                              (exact->inexact (car l86-p5-push-pt))
                                              (exact->inexact (cdr l86-p5-push-pt)))
                                 10.0)
                            (not (for/or ([e (in-list enemy-units)])
                                   (and (hash? e)
                                        (combat-unit-record? e)
                                        (not (p5-snapshot-entity? e))
                                        (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f))
                                        (fl<= (fast-dist2d fux0 fuy0
                                                           (exact->inexact (hash-ref e 'x 9999.0))
                                                           (exact->inexact (hash-ref e 'y 9999.0)))
                                              12.0)))))))
                (set-add! wave3-handled-tags uid)
                (l34-emit! ctx (list 'attack-pos uid
                                     (safe-coord (car l86-p5-push-pt) ux)
                                     (safe-coord (cdr l86-p5-push-pt) uy)))
                #t]
               [(and unit-in-counter-wave? (not target-enemy))
                (set-add! wave3-handled-tags uid)
                (cond
                  [(and (eq? ut 'siege-tank-sieged)
                        (>= (- frame (hash-ref splash-tank-dwell-ht uid -1000)) 48))
                   (hash-set! splash-tank-dwell-ht uid frame)
                   (l34-emit-preserved! ctx (list 'cast-spell uid 'unsiege-mode))]
                  [(memq ut '(siege-tank-sieged liberator-ag lurker-burrowed widow-mine-burrowed))
                   (void)]
                  [(not (l34-within-r2? ux uy (exact->inexact p5-counter-attack-tx) (exact->inexact p5-counter-attack-ty) 25.0 5.0))
                   (l34-emit-preserved! ctx (list 'attack-pos uid p5-counter-attack-tx p5-counter-attack-ty))])
                #t]
               [(and p5-has-home-th?
                     (null? p5-early-home-breachers)
                     (null? enemy-sieged-tanks-near)
                     (<= (length combat-units) 2)
                     (< frame (SC2-SECONDS->FRAMES 240.0)) ; pro-data: 4:00 early-game anti-decoy window
                     (not (l34-solo-harass-exempt-unit? ctx u))
                     (hash? target-enemy)
                     (combat-unit-record? target-enemy)
                     (not (hash-ref target-enemy 'structure? #f))
                     (<= (length enemy-units) 3)
                     (or (l34-within-r2? ux uy fbase-x fbase-y 676.0 26.0)
                         (l34-within-r2? ux uy fnat-x fnat-y 576.0 24.0))
                     (let ([tx0 (exact->inexact (hash-ref target-enemy 'x 9999.0))]
                           [ty0 (exact->inexact (hash-ref target-enemy 'y 9999.0))])
                       (and (not (l34-within-r2? tx0 ty0 fbase-x fbase-y 324.0 18.0))
                            (not (l34-within-r2? tx0 ty0 fnat-x fnat-y 324.0 18.0)))))
                (set-add! wave3-handled-tags uid)
                (when (not (l34-within-r2? ux uy fnat-x fnat-y 36.0 6.0))
                  (l34-emit-preserved! ctx (list 'attack-pos uid nat-x nat-y)))
                #t]
               [(and (pair? p5-protoss-main-reapers)
                     (memq ut '(stalker adept))
                     (or (l34-within-r2? ux uy fbase-x fbase-y 784.0 28.0)
                         (< (length combat-units) 6)))
                ;; Tether defending Protoss Stalkers/Adepts within
                ;; `<= 12.0t` of Main Nexus whenever enemy Reapers are inside Main (`< 18.0t`).
                (define fux (exact->inexact ux))
                (define fuy (exact->inexact uy))
                (define r-tgt
                  (for/fold ([best (car p5-protoss-main-reapers)]
                             [best-sc +inf.0]
                             #:result best)
                            ([re (in-list p5-protoss-main-reapers)])
                    (define rx (exact->inexact (hash-ref re 'x fbase-x)))
                    (define ry (exact->inexact (hash-ref re 'y fbase-y)))
                    (define d-main (fast-dist2d fbase-x fbase-y rx ry))
                    (define d-u (fast-dist2d fux fuy rx ry))
                    (define rhp (exact->inexact (unit-total-hp-and-shield re)))
                    (define sc (fl+ (if (fl<= d-main 12.0) 0.0 15.0)
                                    (fl+ d-u (fl* 0.08 rhp))))
                    (if (fl< sc best-sc) (values re sc) (values best best-sc))))
                (define rx (exact->inexact (hash-ref r-tgt 'x fbase-x)))
                (define ry (exact->inexact (hash-ref r-tgt 'y fbase-y)))
                (define d-u-main (fast-dist2d fux fuy fbase-x fbase-y))
                (define d-r-main (fast-dist2d rx ry fbase-x fbase-y))
                (define d-u-r (fast-dist2d fux fuy rx ry))
                (define w-rng (if (eq? ut 'stalker) 6.0 4.0))
                (set-add! wave3-handled-tags uid)
                (if (and (fl<= d-u-main 12.0)
                         (or (fl<= d-r-main 12.0)
                             (fl<= d-u-r w-rng)))
                    (l34-emit-preserved! ctx (list 'attack-unit uid (hash-ref r-tgt 'id)))
                    (let* ([dx (fl- rx fbase-x)]
                           [dy (fl- ry fbase-y)]
                           [dn (flmax 0.01 (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))]
                           [tether-r (flmin 10.5 (flmax 2.5 (fl- d-r-main 2.0)))]
                           [tx (safe-coord (fl+ fbase-x (fl* tether-r (fl/ dx dn))) fbase-x)]
                           [ty (safe-coord (fl+ fbase-y (fl* tether-r (fl/ dy dn))) fbase-y)])
                      (l34-emit-preserved! ctx (list 'move uid tx ty))))
                #t]
               ;; Loop 63 (Anti-Phoenix Battery-Anchor Stalker Leash): Anchor 3-5 Stalkers within
               ;; `<= 8.0t` of the harassed mineral-line Shield Battery / Nexus against >= 2 Phoenixes
               ;; instead of pulling the full army or chasing Phoenixes off-base!
               [(and (eq? ut 'stalker)
                     (pair? p5-protoss-home-phoenixes)
                     (set-member? p5-phoenix-anchor-stalker-tags uid))
                (define fux (exact->inexact ux))
                (define fuy (exact->inexact uy))
                (define p-tgt
                  (for/fold ([best (car p5-protoss-home-phoenixes)]
                             [best-sc +inf.0]
                             #:result best)
                            ([pe (in-list p5-protoss-home-phoenixes)])
                    (define px (exact->inexact (hash-ref pe 'x p5-phx-anchor-x)))
                    (define py (exact->inexact (hash-ref pe 'y p5-phx-anchor-y)))
                    (define d-anc (fast-dist2d p5-phx-anchor-x p5-phx-anchor-y px py))
                    (define d-u (fast-dist2d fux fuy px py))
                    (define ehp (exact->inexact (unit-total-hp-and-shield pe)))
                    (define sc (fl+ (if (fl<= d-anc 8.0) 0.0 12.0)
                                    (fl+ (fl* 0.5 d-u) (fl* 0.05 ehp))))
                    (if (fl< sc best-sc) (values pe sc) (values best best-sc))))
                (define px (exact->inexact (hash-ref p-tgt 'x p5-phx-anchor-x)))
                (define py (exact->inexact (hash-ref p-tgt 'y p5-phx-anchor-y)))
                (define d-u-anc (fast-dist2d fux fuy p5-phx-anchor-x p5-phx-anchor-y))
                (define d-p-anc (fast-dist2d px py p5-phx-anchor-x p5-phx-anchor-y))
                (define d-u-p (fast-dist2d fux fuy px py))
                (set-add! wave3-handled-tags uid)
                (if (and (fl<= d-u-anc 8.0)
                         (or (fl<= d-u-p 6.5)
                             (fl<= d-p-anc 8.0)))
                    (l34-emit-preserved! ctx (list 'attack-unit uid (hash-ref p-tgt 'id)))
                    (let* ([dx (fl- px p5-phx-anchor-x)]
                           [dy (fl- py p5-phx-anchor-y)]
                           [dn (flmax 0.01 (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))]
                           [tether-r (flmin 6.0 (flmax 1.5 (fl- d-p-anc 3.5)))]
                           [tx (safe-coord (fl+ p5-phx-anchor-x (fl* tether-r (fl/ dx dn))) p5-phx-anchor-x)]
                           [ty (safe-coord (fl+ p5-phx-anchor-y (fl* tether-r (fl/ dy dn))) p5-phx-anchor-y)])
                      (l34-emit-preserved! ctx (list 'move uid tx ty))))
                #t]
               ;; Loop 64 P1 #4 (Anti-Mutalisk Mineral-Line Anchor): Anchor 3-6 home AA defenders
               ;; within `<= 8.5t` of the harassed mineral-line static D / TownHall against >= 2 Mutalisks
               ;; so we protect workers without chasing Mutalisks off-base!
               [(and (pair? p5-home-mutalisks)
                     (set-member? p5-muta-anchor-tags uid))
                (define fux (exact->inexact ux))
                (define fuy (exact->inexact uy))
                (define m-tgt
                  (for/fold ([best (car p5-home-mutalisks)]
                             [best-sc +inf.0]
                             #:result best)
                            ([me (in-list p5-home-mutalisks)])
                    (define mx (exact->inexact (hash-ref me 'x p5-muta-anchor-x)))
                    (define my (exact->inexact (hash-ref me 'y p5-muta-anchor-y)))
                    (define d-anc (fast-dist2d p5-muta-anchor-x p5-muta-anchor-y mx my))
                    (define d-u (fast-dist2d fux fuy mx my))
                    (define ehp (exact->inexact (unit-total-hp-and-shield me)))
                    (define sc (fl+ (if (fl<= d-anc 8.5) 0.0 12.0)
                                    (fl+ (fl* 0.5 d-u) (fl* 0.05 ehp))))
                    (if (fl< sc best-sc) (values me sc) (values best best-sc))))
                (define mx (exact->inexact (hash-ref m-tgt 'x p5-muta-anchor-x)))
                (define my (exact->inexact (hash-ref m-tgt 'y p5-muta-anchor-y)))
                (define d-u-anc (fast-dist2d fux fuy p5-muta-anchor-x p5-muta-anchor-y))
                (define d-m-anc (fast-dist2d mx my p5-muta-anchor-x p5-muta-anchor-y))
                (define d-u-m (fast-dist2d fux fuy mx my))
                (set-add! wave3-handled-tags uid)
                (if (and (fl<= d-u-anc 8.5)
                         (or (fl<= d-u-m 7.0)
                             (fl<= d-m-anc 8.5)))
                    (l34-emit-preserved! ctx (list 'attack-unit uid (hash-ref m-tgt 'id)))
                    (let* ([dx (fl- mx p5-muta-anchor-x)]
                           [dy (fl- my p5-muta-anchor-y)]
                           [dn (flmax 0.01 (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))]
                           [tether-r (flmin 6.0 (flmax 1.5 (fl- d-m-anc 3.5)))]
                           [tx (safe-coord (fl+ p5-muta-anchor-x (fl* tether-r (fl/ dx dn))) p5-muta-anchor-x)]
                           [ty (safe-coord (fl+ p5-muta-anchor-y (fl* tether-r (fl/ dy dn))) p5-muta-anchor-y)])
                      (l34-emit-preserved! ctx (list 'move uid tx ty))))
                #t]
               ;; Raising wall Depot forward-attack guard: when a friendly lowered wall Depot is
               ;; about to raise against rushing ground enemies (<= 12t), step ground allies off
               ;; the 2x2 Depot footprint (<= 1.45t Chebyshev) and hold out-of-range defenders
               ;; whose path crosses the Depot (<= 7.5t) so they never block Raise (`558`)!
               [(and (pair? p5-raising-wall-depots)
                     (not (eq? (hash-ref u 'flying #f) #t))
                     (not (eq? (hash-ref u 'flying? #f) #t))
                     (not (eq? (hash-ref u 'is-flying #f) #t))
                     (not (memq ut '(siege-tank-sieged liberator-ag lurker-burrowed lurker-mp-burrowed
                                     widow-mine-burrowed)))
                     (let* ([fux (exact->inexact ux)]
                            [fuy (exact->inexact uy)]
                            [ust (fast-unit-combat-stats ut)]
                            [u-gr (if (hash? ust) (exact->inexact (hash-ref ust 'ground-range 5.0)) 5.0)]
                            [t-x (and (hash? target-enemy)
                                      (let ([v (hash-ref target-enemy 'x #f)])
                                        (and (real? v) (exact->inexact v))))]
                            [t-y (and (hash? target-enemy)
                                      (let ([v (hash-ref target-enemy 'y #f)])
                                        (and (real? v) (exact->inexact v))))])
                       (for/or ([dv (in-list p5-raising-wall-depots)])
                         (define dx (vector-ref dv 0))
                         (define dy (vector-ref dv 1))
                         (define rx (vector-ref dv 2))
                         (define ry (vector-ref dv 3))
                         (define d-dep (fast-dist2d fux fuy dx dy))
                         ;; Exact SC2 2x2 Supply Depot footprint is [dx-1.0, dx+1.0] x [dy-1.0, dy+1.0];
                         ;; only units within <= 1.45t Chebyshev overlap/block Raise (`558`).
                         (define on-depot-footprint?
                           (and (fl<= (flabs (fl- fux dx)) 1.45)
                                (fl<= (flabs (fl- fuy dy)) 1.45)))
                         (cond
                           [on-depot-footprint?
                            (define ax (fl- dx rx))
                            (define ay (fl- dy ry))
                            (define an (flmax 0.1 (flsqrt (fl+ (fl* ax ax) (fl* ay ay)))))
                            (define px (safe-coord (fl+ dx (fl* 3.2 (fl/ ax an))) fbase-x))
                            (define py (safe-coord (fl+ dy (fl* 3.2 (fl/ ay an))) fbase-y))
                            (set-add! wave3-handled-tags uid)
                            (l34-emit-preserved! ctx (list 'move uid px py))
                            #t]
                           [(fl<= d-dep 7.5)
                            (define d-rush (fast-dist2d fux fuy rx ry))
                            (define gx (or t-x rx))
                            (define gy (or t-y ry))
                            (define vx (fl- gx fux))
                            (define vy (fl- gy fuy))
                            (define vlen2 (fl+ (fl* vx vx) (fl* vy vy)))
                            (define crosses-depot?
                              (and (fl> vlen2 0.01)
                                   (let* ([t (fl/ (fl+ (fl* (fl- dx fux) vx) (fl* (fl- dy fuy) vy)) vlen2)])
                                     (and (fl> t 0.0) (fl< t 1.0)
                                          (fl<= (fast-dist2d dx dy
                                                             (fl+ fux (fl* t vx))
                                                             (fl+ fuy (fl* t vy)))
                                                2.6)))))
                            (if (and (fl> d-rush (fl- u-gr 0.15)) crosses-depot?)
                                (begin
                                  (set-add! wave3-handled-tags uid)
                                  (l34-emit-preserved! ctx (list 'hold-position uid))
                                  #t)
                                #f)]
                           [else #f]))))
                #t]
               ;; Home Nydus Worm priority focus-fire: nearby ground-hitting defenders (<= 26t)
               ;; immediately focus-fire emerging or active Nydus Worms inside our 32t base perimeter!
               [(and (pair? p5-home-nydus-targets)
                     (fast-can-attack-ground? ut)
                     (not (memq ut '(siege-tank-sieged liberator-ag lurker-burrowed lurker-mp-burrowed
                                     widow-mine-burrowed medivac warp-prism warp-prism-phasing
                                     observer overseer overseer-siege-mode)))
                     (let* ([fux (exact->inexact ux)]
                            [fuy (exact->inexact uy)]
                            [best-nw
                             (for/fold ([bnw #f] [bsc +inf.0] #:result bnw)
                                       ([nw (in-list p5-home-nydus-targets)])
                               (define nwx (exact->inexact (hash-ref nw 'x 9999.0)))
                               (define nwy (exact->inexact (hash-ref nw 'y 9999.0)))
                               (define d (fast-dist2d fux fuy nwx nwy))
                               (if (fl<= d 26.0)
                                   (let* ([bp (exact->inexact (hash-ref nw 'build-progress 1.0))]
                                          [em-bonus (if (fl< bp 0.99) -100.0 0.0)]
                                          [sc (fl+ em-bonus (fl+ d (fl* 0.01 (exact->inexact (unit-total-hp-and-shield nw)))))])
                                     (if (fl< sc bsc) (values nw sc) (values bnw bsc)))
                                   (values bnw bsc)))]
                            [nw-emerging?
                             (and best-nw (fl< (exact->inexact (hash-ref best-nw 'build-progress 1.0)) 0.99))]
                            [point-blank-combat?
                             (and best-nw (not nw-emerging?)
                                  (for/or ([e (in-list enemy-units)])
                                    (and (combat-unit-record? e)
                                         (not (hash-ref e 'structure? #f))
                                         (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f))
                                         (fl<= (fast-dist2d fux fuy
                                                            (exact->inexact (hash-ref e 'x 9999.0))
                                                            (exact->inexact (hash-ref e 'y 9999.0)))
                                               3.0))))])
                       (and best-nw
                            (not point-blank-combat?)
                            (begin
                              (set-add! wave3-handled-tags uid)
                              (l34-emit-preserved! ctx (list 'attack-unit uid (hash-ref best-nw 'id)))
                              #t))))
                #t]
               ;; Loop 63 + Loop 79 Pass 2 (`sh-d02`/`sh-d03`): Snipe genuinely exposed Swarm Hosts
               ;; (`<= 8.0t` point-blank, OR `<= 12.0t` with `0` Locusts `<= 9.0t`, OR `<= 14.5t`
               ;; small-remnant `<= 6` Locusts & `<= 4` SH) -- NEVER hijack unsieged `siege-tank`
               ;; (must reach `siege-mode` `388`) or stand-and-clear bio (`stimpack` `3675`) while
               ;; a live Locust wave is active!
               [(and (pair? p5-exposed-swarm-hosts)
                     (not (and p5-locust-stand-clear? (> p5-live-locust-cnt 0)))
                     (fast-can-attack-ground? ut)
                     (not (memq ut '(siege-tank siege-tank-sieged liberator-ag lurker-burrowed lurker-mp-burrowed
                                     widow-mine-burrowed medivac warp-prism warp-prism-phasing
                                     observer overseer overseer-siege-mode)))
                     (let* ([fux (exact->inexact ux)]
                            [fuy (exact->inexact uy)]
                            [unit-locust-within-9?
                             (and (> p5-live-locust-cnt 0)
                                  (for/or ([loc (in-list p5-live-locusts)])
                                    (fl<= (fast-dist2d fux fuy
                                                       (exact->inexact (hash-ref loc 'x 9999.0))
                                                       (exact->inexact (hash-ref loc 'y 9999.0)))
                                          9.0)))]
                            [small-remnant-p5?
                             (and (<= p5-live-locust-cnt 6)
                                  (<= p5-exposed-sh-cnt 4))]
                            [sh-tgt
                             (for/fold ([best #f] [best-sc +inf.0] #:result best)
                                       ([sh (in-list p5-exposed-swarm-hosts)])
                               (define sid (hash-ref sh 'id #f))
                               (define shx (exact->inexact (hash-ref sh 'x 9999.0)))
                               (define shy (exact->inexact (hash-ref sh 'y 9999.0)))
                               (define d (fast-dist2d fux fuy shx shy))
                               (if (and (exact-integer? sid) (> sid 0)
                                        (or (fl<= d 8.0)
                                            (and (fl<= d 12.0) (not unit-locust-within-9?))
                                            (and small-remnant-p5? (fl<= d 14.5))))
                                   (let* ([hp (exact->inexact (unit-total-hp-and-shield sh))]
                                          [sc (fl+ d (fl* 0.02 hp))])
                                     (if (fl< sc best-sc) (values sh sc) (values best best-sc)))
                                   (values best best-sc)))])
                       (and sh-tgt
                            (begin
                              (set-add! wave3-handled-tags uid)
                              (l34-emit-preserved! ctx (list 'attack-unit uid (hash-ref sh-tgt 'id)))
                              #t))))
                #t]
               [(and live-obs?
                     (not p5-locust-stand-clear?)
                     (hash? target-enemy)
                     (hash-has-key? RUNTIME-LOCUST-SET (unit-type-sym target-enemy))
                     (not (and (hash-has-key? RUNTIME-SWARM-HOST-AIR-INTERCEPT-SET ut)
                               (or (hash-has-key? RUNTIME-LOCUST-FLYING-SET (unit-type-sym target-enemy))
                                   (not (fast-can-attack-ground? ut)))))
                     (not (memq ut '(siege-tank-sieged liberator-ag lurker-burrowed lurker-mp-burrowed
                                     widow-mine-burrowed)))
                     (let ([lx (exact->inexact (hash-ref target-enemy 'x 9999.0))]
                           [ly (exact->inexact (hash-ref target-enemy 'y 9999.0))])
                       (not (for/or ([tp (in-list p5-owned-th-pts)])
                              (fl<= (fast-dist2d lx ly (car tp) (cdr tp)) 12.0)))))
                (define lx (exact->inexact (hash-ref target-enemy 'x nat-x)))
                (define ly (exact->inexact (hash-ref target-enemy 'y nat-y)))
                (define-values (kx ky) (compute-kite-vector ux uy lx ly 3.5))
                (set-add! wave3-handled-tags uid)
                (l34-emit! ctx (list 'kite uid (l34-quantize-cell-2.5 ctx kx ux) (l34-quantize-cell-2.5 ctx ky uy)))
                #t]
               [(and (eq? ut 'corruptor)
                     (pair? p5-enemy-cap-air-units)
                     (let* ([fux (exact->inexact ux)]
                            [fuy (exact->inexact uy)]
                            [local-corr-dive-cnt
                             (if p5-corruptor-volley-mode?
                                 (for/sum ([cp (in-list p5-ally-corruptor-pts)]
                                           #:when (fl<= (fast-dist2d fux fuy (car cp) (cdr cp)) 14.0))
                                   1)
                                 (if live-obs?
                                     (count (lambda (cu) (and (hash? cu) (eq? (unit-type-sym cu) 'corruptor))) combat-units)
                                     0))]
                            [dive-tgt
                             (for/fold ([best #f] [best-sc +inf.0] [best-d +inf.0] #:result (cons best best-d))
                                       ([ce (in-list p5-enemy-cap-air-units)])
                               (define cid (hash-ref ce 'id #f))
                               (define cex (exact->inexact (hash-ref ce 'x 9999.0)))
                               (define cey (exact->inexact (hash-ref ce 'y 9999.0)))
                               (define d (fast-dist2d fux fuy cex cey))
                               (if (and (exact-integer? cid) (> cid 0) (fl<= d 17.5))
                                   (let* ([cty (fast-canonical-unit-sym (unit-type-sym ce))]
                                          [hp (exact->inexact (+ (hash-ref ce 'hp 200.0) (hash-ref ce 'shield 0.0)))]
                                          [pri (if (eq? cty 'tempest) -6.0 1.5)]
                                          [sc (fl+ (fl* 0.4 d) (fl+ pri (fl* 0.03 hp)))])
                                     (if (fl< sc best-sc) (values ce sc d) (values best best-sc best-d)))
                                   (values best best-sc best-d)))]
                            [dive-ok?
                             (and (car dive-tgt)
                                  (if p5-corruptor-volley-mode?
                                      (or (>= local-corr-dive-cnt p5-corr-volley-min-cnt)
                                          ;; Loop 63: >= 10 Corruptors at >= 0.50x visible capital air
                                          ;; dive-commit together past Tempest 13..15t range lip!
                                          (and (>= local-corr-dive-cnt 10)
                                               (>= local-corr-dive-cnt
                                                   (inexact->exact (ceiling (* 0.50 (max 1 p5-vis-cap-air-cnt))))))
                                          (and (>= local-corr-dive-cnt 6)
                                               (<= p5-effective-cap-air-cnt 8)
                                               (fl<= (cdr dive-tgt) 14.0)))
                                      (>= local-corr-dive-cnt 4)))])
                       (and dive-ok?
                            (begin
                              (set-add! wave3-handled-tags uid)
                              (l34-emit-preserved! ctx (list 'attack-unit uid (hash-ref (car dive-tgt) 'id)))
                              #t))))
                #t]
               ;; Loop 63 (Coordinated Viking Dive-Commit vs >= 4 Tempests): Commit >= 6 fighter
               ;; Vikings (>= 0.45x visible Tempests) directly into Tempest weapon range focusing
               ;; the lowest-HP Tempest instead of hovering/kiting at 0 DPS on the 13..15t lip!
               [(and live-obs?
                     (memq ut '(viking viking-fighter))
                     (>= p5-vis-tempest-cnt 3)
                     (>= (length p5-ally-viking-pts) 6)
                     (let* ([fux (exact->inexact ux)]
                            [fuy (exact->inexact uy)]
                            [local-vik-dive-cnt
                             (for/sum ([vp (in-list p5-ally-viking-pts)]
                                       #:when (fl<= (fast-dist2d fux fuy (car vp) (cdr vp)) 14.0))
                               1)]
                            [vik-dive-tgt
                             (for/fold ([best #f] [best-sc +inf.0] #:result best)
                                       ([te (in-list p5-vis-tempest-units)])
                               (define tid (hash-ref te 'id #f))
                               (define tex (exact->inexact (hash-ref te 'x 9999.0)))
                               (define tey (exact->inexact (hash-ref te 'y 9999.0)))
                               (define d (fast-dist2d fux fuy tex tey))
                               (if (and (exact-integer? tid) (> tid 0) (fl<= d 17.5))
                                   (let* ([hp (exact->inexact (+ (hash-ref te 'hp 200.0) (hash-ref te 'shield 0.0)))]
                                          [sc (fl+ (fl* 0.4 d) (fl* 0.03 hp))])
                                     (if (fl< sc best-sc) (values te sc) (values best best-sc)))
                                   (values best best-sc)))])
                       (and vik-dive-tgt
                            (>= local-vik-dive-cnt 6)
                            (>= local-vik-dive-cnt
                                (inexact->exact (ceiling (* 0.45 p5-vis-tempest-cnt))))
                            (begin
                              (set-add! wave3-handled-tags uid)
                              (l34-emit-preserved! ctx (list 'attack-unit uid (hash-ref vik-dive-tgt 'id)))
                              #t))))
                #t]
               [(and (not l58-staging-active?) p5-corruptor-volley-mode? (eq? ut 'corruptor))
                (define fux (exact->inexact ux))
                (define fuy (exact->inexact uy))
                (define local-corr-cnt
                  (for/sum ([cp (in-list p5-ally-corruptor-pts)]
                            #:when (fl<= (fast-dist2d fux fuy (car cp) (cdr cp)) 12.0))
                    1))
                (define-values (near-air-pt near-air-d)
                  (for/fold ([bp #f] [bd +inf.0])
                            ([ep (in-list p5-vis-enemy-air-pts)])
                    (define d (fast-dist2d fux fuy (car ep) (cdr ep)))
                    (if (fl< d bd) (values ep d) (values bp bd))))
                (define under-strength?
                  (or (< p5-corr-best-cnt p5-corr-volley-min-cnt)
                      (< local-corr-cnt p5-corr-volley-min-cnt)))
                (cond
                  [(and under-strength? near-air-pt (fl<= near-air-d 15.5))
                   ;; L49-W1b: Actively retreat isolated/under-strength Corruptors out of 14-range
                   ;; Tempest fire (15.5t buffer) toward safe rear staging instead of suiciding!
                   (define ex-air (car near-air-pt))
                   (define ey-air (cdr near-air-pt))
                   (define adx (fl- fux ex-air))
                   (define ady (fl- fuy ey-air))
                   (define ad (flmax 1.0 (flsqrt (fl+ (fl* adx adx) (fl* ady ady)))))
                   (define sdx (fl- p5-corr-stage-x fux))
                   (define sdy (fl- p5-corr-stage-y fuy))
                   (define sd (flmax 1.0 (flsqrt (fl+ (fl* sdx sdx) (fl* sdy sdy)))))
                   (define vx (fl+ (fl* 0.65 (fl/ adx ad)) (fl* 0.35 (fl/ sdx sd))))
                   (define vy (fl+ (fl* 0.65 (fl/ ady ad)) (fl* 0.35 (fl/ sdy sd))))
                   (define vn (flmax 0.01 (flsqrt (fl+ (fl* vx vx) (fl* vy vy)))))
                   (define rx (flmax 5.0 (flmin (fl- p5-corr-map-w 5.0) (fl+ fux (fl* 8.0 (fl/ vx vn))))))
                   (define ry (flmax 5.0 (flmin (fl- p5-corr-map-h 5.0) (fl+ fuy (fl* 8.0 (fl/ vy vn))))))
                   (set-add! wave3-handled-tags uid)
                   (l34-emit-preserved! ctx (list 'move uid (safe-coord rx p5-corr-stage-x) (safe-coord ry p5-corr-stage-y)))
                   #t]
                  [(< p5-corr-best-cnt p5-corr-volley-min-cnt)
                   (set-add! wave3-handled-tags uid)
                   (when (fl> (fast-dist2d fux fuy p5-corr-stage-x p5-corr-stage-y) 3.5)
                     (l34-emit-preserved! ctx (list 'move uid p5-corr-stage-x p5-corr-stage-y)))
                   #t]
                  [(and (< local-corr-cnt p5-corr-volley-min-cnt)
                        (fl> (fast-dist2d fux fuy p5-corr-best-x p5-corr-best-y) 8.0))
                   (set-add! wave3-handled-tags uid)
                   (l34-emit-preserved! ctx
                                        (list 'move uid
                                              (safe-coord p5-corr-best-x p5-corr-stage-x)
                                              (safe-coord p5-corr-best-y p5-corr-stage-y)))
                   #t]
                  [else #f])]
               [(and p5-has-phx-or-col?
                     (or (eq? ut 'colossus)
                         (and (eq? ut 'phoenix)
                              (or (>= p5-enemy-contested-aa-cnt 4)
                                  (>= p5-effective-cap-air-cnt 2)
                                  suppress-attack?))))
                (define fux (exact->inexact ux))
                (define fuy (exact->inexact uy))
                (define near-vis-enemy?
                  (for/or ([ep (in-list p5-vis-enemy-combat-all-pts)])
                    (fl<= (fast-dist2d fux fuy (car ep) (cdr ep)) 14.0)))
                (define local-ally-cnt
                  (if near-vis-enemy?
                      99
                      (for/sum ([ap (in-list p5-ally-combat-pts)]
                                #:when (fl<= (fast-dist2d fux fuy (car ap) (cdr ap)) 12.0))
                        1)))
                (cond
                  [(and (not near-vis-enemy?) (< local-ally-cnt 4))
                   (set-add! wave3-handled-tags uid)
                   (when (fl> (fast-dist2d fux fuy
                                           (exact->inexact p5-iso-regroup-x)
                                           (exact->inexact p5-iso-regroup-y))
                              6.0)
                     (l34-emit! ctx (list 'attack-pos uid p5-iso-regroup-x p5-iso-regroup-y)))
                   #t]
                  [else #f])]
               ;; Local mobile outnumbered peel-back (< 0.68x within 22t, outside 28t home perimeter
               ;; and own Voronoi territory, without >= 0.88x siege-anchor cover): allow instant
               ;; zero-loss stutter shot when weapon is ready and unit strictly outranges nearest
               ;; armed enemy by >= 1.0t; preserve cohesive squads (>= 4 units, or >= 2 AA flyers)
               ;; already trapped inside Tank/Colossus/Capital-Air shell arcs or firing ready-weapon
               ;; close-combat volleys; otherwise peel back 9.5t toward friendly staging anchor.
               [(and live-obs?
                     (not suppress-attack?)
                     (not (combat-micro-ctx-skip-build-order? ctx))
                     (pair? p5-eff-owned-th-pts)
                     (not under-tactics-base-attack?)
                     (not (combat-micro-ctx-enemy-within-14-of-th? ctx))
                     (null? p5-home-nydus-targets)
                     (not unit-in-counter-wave?)
                     (real? ux) (real? uy)
                     (let* ([defending-own-voronoi?
                             (or (l34-point-in-owned-territory? ctx ux uy)
                                 (and (hash? target-enemy)
                                      (real? (hash-ref target-enemy 'x #f))
                                      (real? (hash-ref target-enemy 'y #f))
                                      (l34-fast-enemy-near-territory?
                                       ctx target-enemy
                                       (hash-ref target-enemy 'x 0.0)
                                       (hash-ref target-enemy 'y 0.0))))]
                            [dpt (compute-local-outnumbered-disengage-pt
                                  ux uy combat-units enemy-units
                                  p5-disengage-anchor-x p5-disengage-anchor-y
                                  #:unit u
                                  #:ally-buildings (or (combat-micro-ctx-ally-bldgs ctx) '())
                                  #:owned-th-pts p5-eff-owned-th-pts
                                  #:defending-home? defending-own-voronoi?
                                  #:reserved-tags p5-p7-reserved-harass-set
                                  #:reserved-punish-tags p5-p7-reserved-punish-set
                                  #:map-width p5-corr-map-w
                                  #:map-height p5-corr-map-h)])
                       (and dpt
                            (let* ([fux0 (exact->inexact ux)]
                                   [fuy0 (exact->inexact uy)]
                                   [u-csym (fast-canonical-unit-sym ut)]
                                   [ust (or (fast-unit-combat-stats ut)
                                            (fast-unit-combat-stats u-csym))]
                                   [u-gr (exact->inexact
                                          (or (hash-ref u 'ground-range #f)
                                              (and (hash? ust) (hash-ref ust 'ground-range 0.0))
                                              0.0))]
                                   [u-ar0 (exact->inexact
                                           (or (hash-ref u 'air-range #f)
                                               (and (hash? ust) (hash-ref ust 'air-range 0.0))
                                               0.0))]
                                   [u-has-aa? (fl> u-ar0 0.0)]
                                   [u-aa-flyer?
                                    (and (memq u-csym '(viking-fighter corruptor void-ray voidray phoenix tempest)) #t)]
                                   [u-w-period
                                    (flmax 0.16
                                           (exact->inexact
                                            (or (and (hash? ust) (hash-ref ust 'weapon-period #f))
                                                1.0)))]
                                   [raw-wcd-f (hash-ref u 'weapon-cooldown-frames #f)]
                                   [raw-wcd (hash-ref u 'weapon-cooldown (hash-ref u 'weapon_cooldown 0.0))]
                                   [fw-cd (if (real? raw-wcd) (exact->inexact raw-wcd) 0.0)]
                                   [w-ready?
                                    (if (real? raw-wcd-f)
                                        (fl<= (exact->inexact raw-wcd-f) 1.0) ; physics: <=1.0f weapon-ready window
                                        (fl<= fw-cd 0.05))] ; physics: 1.0f / 22.4fps = 0.045s weapon-ready window
                                   [w-nearly-ready?
                                    (if (real? raw-wcd-f)
                                        (fl<= (exact->inexact raw-wcd-f) 1.0)
                                        (fl< fw-cd (flmax 0.22 (fl* 0.45 u-w-period))))] ; physics: <45% weapon-period pre-swing hold window
                                   [local-12t-ally-cnt
                                    (for/sum ([au (in-list combat-units)]
                                              #:when (and (hash? au)
                                                          (real? (hash-ref au 'x #f))
                                                          (real? (hash-ref au 'y #f))
                                                          (fl<= (fast-dist2d fux0 fuy0
                                                                             (exact->inexact (hash-ref au 'x 0.0))
                                                                             (exact->inexact (hash-ref au 'y 0.0)))
                                                                12.0))) ; pro-data: 12t local squad cohesion cluster radius
                                      1)]
                                   [trapped-in-shell-zone?
                                    (and (>= local-12t-ally-cnt (if u-aa-flyer? 2 4)) ; pro-data: >=4 ground squad / >=2 AA flyer anti-0DPS shell-dive floor
                                         (for/or ([e (in-list enemy-units)])
                                           (and (disengage-armed-enemy-record? e)
                                                (let* ([raw-es (unit-type-sym e)]
                                                       [es (fast-canonical-unit-sym raw-es)]
                                                       [ed (fast-dist2d fux0 fuy0
                                                                        (exact->inexact (hash-ref e 'x 0.0))
                                                                        (exact->inexact (hash-ref e 'y 0.0)))])
                                                  (cond
                                                    [(or (eq? raw-es 'siege-tank-sieged)
                                                         (and (eq? es 'siege-tank) (eq? (hash-ref e 'sieged #f) #t)))
                                                     (and (fl<= ed 14.5) ; physics: 13t Sieged Tank range + 1.5t splash margin
                                                          (l34-no-local-enemy-pf? (combat-micro-ctx-enemy-pf-list ctx) ux uy 14.0))]
                                                    [(eq? es 'colossus)
                                                     (fl<= ed 12.0)] ; physics: 9t Extended Thermal Lance + 3t sweep margin
                                                    [(memq es '(tempest carrier brood-lord broodlord battlecruiser))
                                                     (and (or u-has-aa?
                                                              (for/or ([ge (in-list enemy-units)])
                                                                (and (disengage-armed-enemy-record? ge)
                                                                     (not (fast-unit-is-flying-sym?
                                                                           (fast-canonical-unit-sym (unit-type-sym ge))))
                                                                     (fl<= (fast-dist2d fux0 fuy0
                                                                                        (exact->inexact (hash-ref ge 'x 0.0))
                                                                                        (exact->inexact (hash-ref ge 'y 0.0)))
                                                                           14.5)))) ; physics: 14.5t hittable ground target screen radius
                                                          (fl<= ed (if u-has-aa? 22.0 18.5)))] ; physics: 14-16.9t capital air shell envelope + AA dive margin
                                                    [else #f])))))]
                                   [near-pair
                                    (for/fold ([be #f] [bd +inf.0] #:result (cons be bd))
                                              ([e (in-list enemy-units)]
                                               #:when (disengage-armed-enemy-record? e))
                                      (define d (fast-dist2d fux0 fuy0
                                                             (exact->inexact (hash-ref e 'x 0.0))
                                                             (exact->inexact (hash-ref e 'y 0.0))))
                                      (if (fl< d bd) (values e d) (values be bd)))]
                                   [near-d (cdr near-pair)]
                                   [cohesive-close-combat-fallthrough?
                                    (and (>= local-12t-ally-cnt 4) ; pro-data: >=4 cohesive squad close-combat volley guard
                                         (fl<= near-d 9.5) ; physics: 9.5t active close-fire clash envelope
                                         (or (and (fl<= u-gr 1.5) (fl<= u-ar0 0.0)) ; physics: <=1.5t melee squad never 0-DPS turns back in close fire
                                             w-nearly-ready?))]
                                   [st-ready-off-blink?
                                    (and (eq? u-csym 'stalker)
                                         (l34-has-upgrade? ctx 'blink)
                                         (let ([sc-rt (combat-micro-ctx-spell-claims-rt ctx)]
                                               [cd-tbl (combat-micro-ctx-cd-table ctx)])
                                           (not (or (and sc-rt
                                                         (< frame (hash-ref (spell-claims-stalker-blink-ready-frame sc-rt) uid -10000))) ; physics: sentinel uncast frame
                                                    (and (hash? cd-tbl)
                                                         (let ([lf (hash-ref cd-tbl (list 'stalker-blink uid) #f)])
                                                           (and (exact-integer? lf) (< (- frame lf) 157))))))) ; physics: 157f (7.0s) LotV Blink cooldown
                                         (or (let ([st-sh0 (exact->inexact (hash-ref u 'shields (hash-ref u 'shield 80.0)))]
                                                   [st-ehp0 (exact->inexact (unit-total-hp-and-shield u))])
                                               (or (fl< st-sh0 25.0) ; physics: < 25 shield defensive Blink-back trigger
                                                   (fl< (flmax 0.0 (fl- st-ehp0 st-sh0)) 44.0) ; physics: < 44 hull HP survival Blink-back trigger
                                                   (< (hash-ref u 'hp 100) SC2-STALKER-BLINK-HP-THRESH)))
                                             (and (l34-stalker-blink-explicitly-researched? ctx u)
                                                  (let ([op-sc (and (hash? l34-sc) (hash-ref l34-sc 'l88-op-mode #f))])
                                                    (compute-stalker-outranged-siege-blink-pt
                                                     u combat-units (if (pair? engagement-enemies) engagement-enemies enemy-units)
                                                     #:blink-researched? #t
                                                     #:blink-on-cooldown? #f
                                                     #:committing?
                                                     (or (combat-micro-ctx-endgame-hunt-active? ctx)
                                                         (and (not suppress-attack?)
                                                              (not siege-line-hold?)
                                                              (not l58-staging-active?)
                                                              (not bo-contain-active?)
                                                              (not bo-prepos-active?)
                                                              eff-wave-commit?
                                                              (if op-sc
                                                                  (and (memq op-sc '(commit-push defend-home)) #t)
                                                                  (not (memq p5-posture
                                                                             '(regroup-stage pre-arc-hold hold stage regroup contain retreat))))))
                                                     #:owned-th-pts p5-eff-owned-th-pts
                                                     #:target-enemy target-enemy
                                                     #:pathable? (lambda (px py) (l34-wing-point-pathable? ctx px py))
                                                     #:map-width p5-corr-map-w
                                                     #:map-height p5-corr-map-h)))))])
                              (and (not trapped-in-shell-zone?)
                                   (not cohesive-close-combat-fallthrough?)
                                   (not st-ready-off-blink?)
                                   (let* ([u-ar (if (and (eq? u-csym 'phoenix)
                                                         (l34-has-upgrade? ctx 'anion-pulse-crystals)
                                                         (fl<= u-ar0 5.5)) ; physics: base 5.0t Phoenix air range before +2.0t upgrade
                                                    (fl+ u-ar0 2.0) ; physics: +2.0t Anion Pulse-Crystals upgrade
                                                    u-ar0)]
                                          [u-gr-eff
                                           (fl+ u-gr
                                                (cond
                                                  [(and (eq? u-csym 'hydralisk) (l34-has-upgrade? ctx 'grooved-spines)) 1.0] ; physics: +1.0t Grooved Spines
                                                  [(and (eq? u-csym 'colossus) (l34-has-upgrade? ctx 'extended-thermal-lance)) 2.0] ; physics: +2.0t Thermal Lance
                                                  [else 0.0]))]
                                          [u-ar-eff
                                           (fl+ u-ar
                                                (if (and (eq? u-csym 'hydralisk) (l34-has-upgrade? ctx 'grooved-spines)) 1.0 0.0))] ; physics: +1.0t Grooved Spines
                                          [u-eff-rng
                                           (let ([rm (flmax u-gr-eff u-ar-eff)])
                                             (if (and (fl> rm 0.0) (fl<= rm 0.5)) 1.15 rm))] ; physics: melee center-to-center contact envelope
                                          [eff-wcd-sec (l34-unit-wcd-sec u)]
                                          [u-eff-spd (l34-unit-effective-speed ctx u ut ust)]
                                          [u-urgent? (l34-unit-urgent-survival? ctx u uid ux uy)]
                                          [fire-first?
                                           (should-fire-ready-shot-before-disengage?
                                            ut fux0 fuy0 eff-wcd-sec u-eff-rng u-eff-spd enemy-units
                                            #:urgent-aoe-or-survival? u-urgent?)])
                                     (cond
                                       [fire-first?
                                        (define stutter-eid
                                          (select-ready-disengage-shot-enemy-id
                                           ut fux0 fuy0 eff-wcd-sec u-eff-rng u-eff-spd enemy-units
                                           #:urgent-aoe-or-survival? u-urgent?))
                                        (cond
                                          [stutter-eid
                                           (set-add! wave3-handled-tags uid)
                                           (l34-emit-preserved! ctx (list 'attack-unit uid stutter-eid))
                                           #t]
                                          [else #f])]
                                       [else
                                        (set-add! wave3-handled-tags uid)
                                        (l34-emit-preserved! ctx (list 'move uid (car dpt) (cdr dpt)))
                                        #t])))))))
                #t]
               ;; Non-commit siege-arc standoff clearance: outside commit-push / defend-home, step
               ;; short-range or ground-only units loitering inside (max 6.5, range+1) .. siege_range+2
               ;; cleanly out to siege_range + 2.5 toward friendly anchor instead of eating free shells.
               [(and live-obs?
                     (not (combat-micro-ctx-skip-build-order? ctx))
                     (not under-tactics-base-attack?)
                     (not (combat-micro-ctx-enemy-within-14-of-th? ctx))
                     (null? p5-home-nydus-targets)
                     (not unit-in-counter-wave?)
                     (real? ux) (real? uy)
                     (let* ([op-mode-sc (and (hash? l34-sc) (hash-ref l34-sc 'l88-op-mode #f))]
                            [near-maxed-breakthrough?
                             (or (combat-micro-ctx-endgame-hunt-active? ctx)
                                 (and (>= p5-supply-used 185) ; pro-data: >= 185 near-maxed supply cap breakthrough
                                      (fl>= (exact->inexact local-val-ratio) 1.25)))] ; pro-data: >= 1.25x local Lanchester breakthrough ratio
                            [committing-push?
                             (or near-maxed-breakthrough?
                                 (and (not suppress-attack?)
                                      (not siege-line-hold?)
                                      (not l58-staging-active?)
                                      (not bo-contain-active?)
                                      (not bo-prepos-active?)
                                      eff-wave-commit?
                                      (if op-mode-sc
                                          (and (memq op-mode-sc '(commit-push defend-home)) #t)
                                          (not (memq p5-posture
                                                     '(regroup-stage pre-arc-hold hold stage regroup contain retreat))))))]
                            [defending-own-voronoi?
                             (and (pair? p5-eff-owned-th-pts)
                                  (l34-point-in-owned-territory? ctx ux uy))])
                       (and (not committing-push?)
                            (not defending-own-voronoi?)
                            (let* ([fux0 (exact->inexact ux)]
                                   [fuy0 (exact->inexact uy)]
                                   [u-csym (fast-canonical-unit-sym ut)]
                                   [ust (or (fast-unit-combat-stats ut)
                                            (fast-unit-combat-stats u-csym))]
                                   [u-gr (fl+ (exact->inexact
                                               (or (hash-ref u 'ground-range #f)
                                                   (and (hash? ust) (hash-ref ust 'ground-range 0.0))
                                                   0.0))
                                              (cond
                                                [(and (eq? u-csym 'hydralisk) (l34-has-upgrade? ctx 'grooved-spines)) 1.0] ; physics: +1.0t Grooved Spines
                                                [(and (eq? u-csym 'colossus) (l34-has-upgrade? ctx 'extended-thermal-lance)) 2.0] ; physics: +2.0t Thermal Lance
                                                [else 0.0]))]
                                   [u-ar (fl+ (exact->inexact
                                               (or (hash-ref u 'air-range #f)
                                                   (and (hash? ust) (hash-ref ust 'air-range 0.0))
                                                   0.0))
                                              (cond
                                                [(and (eq? u-csym 'hydralisk) (l34-has-upgrade? ctx 'grooved-spines)) 1.0] ; physics: +1.0t Grooved Spines
                                                [(and (eq? u-csym 'phoenix) (l34-has-upgrade? ctx 'anion-pulse-crystals)) 2.0] ; physics: +2.0t Pulse-Crystals
                                                [else 0.0]))]
                                   [u-has-aa? (fl> u-ar 0.0)]
                                   [u-aa-flyer?
                                    (and (memq u-csym '(viking-fighter corruptor void-ray voidray phoenix tempest)) #t)]
                                   [u-eff-rng (flmax u-gr u-ar)]
                                   [local-12t-ally-cnt
                                    (for/sum ([au (in-list combat-units)]
                                              #:when (and (hash? au)
                                                          (real? (hash-ref au 'x #f))
                                                          (real? (hash-ref au 'y #f))
                                                          (fl<= (fast-dist2d fux0 fuy0
                                                                             (exact->inexact (hash-ref au 'x 0.0))
                                                                             (exact->inexact (hash-ref au 'y 0.0)))
                                                                12.0))) ; pro-data: 12t local squad cohesion cluster radius
                                      1)]
                                   [cohesive-hittable-shell-dive?
                                    (and (>= local-12t-ally-cnt (if u-aa-flyer? 2 4)) ; pro-data: >=4 ground squad / >=2 AA flyer shell-dive floor
                                         (for/or ([e (in-list enemy-units)])
                                           (and (hash? e)
                                                (not (p5-snapshot-entity? e))
                                                (real? (hash-ref e 'x #f))
                                                (real? (hash-ref e 'y #f))
                                                (let* ([raw-es (unit-type-sym e)]
                                                       [es (fast-canonical-unit-sym raw-es)]
                                                       [ed (fast-dist2d fux0 fuy0
                                                                        (exact->inexact (hash-ref e 'x 9999.0)) ; physics: off-map sentinel coord
                                                                        (exact->inexact (hash-ref e 'y 9999.0)))]) ; physics: off-map sentinel coord
                                                  (cond
                                                    [(or (eq? raw-es 'siege-tank-sieged)
                                                         (and (eq? es 'siege-tank) (eq? (hash-ref e 'sieged #f) #t)))
                                                     (and (fl> u-gr 0.0)
                                                          (fl<= ed 13.5) ; physics: <= 13.5t active Tank shell-dive zone
                                                          (l34-no-local-enemy-pf? (combat-micro-ctx-enemy-pf-list ctx) ux uy 14.0))] ; physics: 14.0t PF zone
                                                    [(eq? es 'colossus)
                                                     (fl<= ed 11.5)] ; physics: <= 11.5t active Colossus shell-dive zone
                                                    [(eq? es 'tempest)
                                                     (and u-has-aa? (fl<= ed 16.5))] ; physics: <= 16.5t AA-capable Tempest dive zone
                                                    [else #f])))))])
                              (and (not cohesive-hittable-shell-dive?)
                                   (let ([cpt (compute-enemy-siege-standoff-clearance-pt
                                               ux uy ut u-eff-rng enemy-units
                                               p5-disengage-anchor-x p5-disengage-anchor-y
                                               #:committing? committing-push?
                                               #:owned-th-pts p5-eff-owned-th-pts
                                               #:unit u
                                               #:map-width p5-corr-map-w
                                               #:map-height p5-corr-map-h)])
                                     (and cpt
                                          (let* ([eff-wcd-sec (l34-unit-wcd-sec u)]
                                                 [u-eff-spd (l34-unit-effective-speed ctx u ut ust)]
                                                 [u-urgent? (l34-unit-urgent-survival? ctx u uid ux uy)]
                                                 [st-eid
                                                  (select-ready-disengage-shot-enemy-id
                                                   ut fux0 fuy0 eff-wcd-sec
                                                   (if (and (fl> u-eff-rng 0.0) (fl<= u-eff-rng 0.5)) 1.15 u-eff-rng) ; physics: melee contact envelope
                                                   u-eff-spd enemy-units
                                                   #:urgent-aoe-or-survival? u-urgent?)])
                                            (set-add! wave3-handled-tags uid)
                                            (if st-eid
                                                (l34-emit-preserved! ctx (list 'attack-unit uid st-eid))
                                                (l34-emit-preserved! ctx (list 'move uid (car cpt) (cdr cpt))))
                                            #t))))))))
                #t]
               [else #f])))

      ;; Respect weapon-swing lock, splash evasion, Wave 3 handled/snipe-locked units, Queen casts, and channel/morph orders
      (unless (or skip? pre-stage-handled? (not target-enemy))
        (define eid (hash-ref target-enemy 'id 9001))
        (define etype (unit-type-sym target-enemy))
        (define ex (hash-ref target-enemy 'x nat-x))
        (define ey (hash-ref target-enemy 'y nat-y))
        (define edist2 (l34-safe-coord-dist2 ux uy ex ey))
        (define can-hit-target?
          (or (not live-obs?)
              prepped-hit?))
        (define enemy-near-our-territory?
          (l34-fast-enemy-near-territory? ctx target-enemy ex ey))
        (define fog-only-suppressed? (combat-micro-ctx-fog-belief-suppress? ctx))
        ;; W15c (`#444`): Only exempt dedicated solo harass units (`oracle`, `banshee`, `reaper`,
        ;; `phoenix`, `mutalisk`, `warp-prism`, loaded `medivac`, or pure `all-mobile-retreatable?`
        ;; squads) -- NEVER detach empty Medivacs or 1-2 Adepts/Hellions/Blink-Stalkers out of a
        ;; mixed slow main army to feed alone!
        (define unit-mobile-retreatable? (l34-solo-harass-exempt-unit? ctx u))
        ;; W15c (`#444`): Own Territory (`margin >= +6`) is always defended; Contested Frontline
        ;; (`margin in [-8, +6)`) requires `our-combat-val >= 0.85 * owm-believed-val` so an
        ;; outgunned 0.50x slow army does not march mid-map to die!
        (define target-not-deep-enemy?
          (and fog-only-suppressed?
               (let* ([e-fly? (or (eq? (hash-ref target-enemy 'flying #f) #t)
                                  (eq? (hash-ref target-enemy 'flying? #f) #t)
                                  (eq? (hash-ref target-enemy 'is-flying #f) #t)
                                  (fast-unit-is-flying-sym? etype))]
                      [tm (l34-point-territory-margin ctx ex ey #:air? e-fly?)])
                 (or (fl>= tm 6.0)
                     (and (fl>= tm -8.0)
                          (hash-ref (combat-micro-ctx-l34-sc ctx) 'w15-frontline-strength-ok? #f))))))
        ;; W11-P0-4-rt (`w11-tac-6` / `#30 P v Creepy` OBRet=7,268f): Tempest weapon range is
        ;; 16.9t (`285.6` sq-dist) > old 15.0t (`225.0`) cutoff! Never rally-retreat at 0 DPS
        ;; while inside <= 18.5t (`342.25` sq-dist) of long-range siege/capital enemies!
        (define target-long-range-siege-cap?
          (and (memq (fast-canonical-unit-sym etype)
                     '(tempest carrier brood-lord broodlord battlecruiser siege-tank-sieged))
               #t))
        ;; L44-P0-1c + L49-W2 (`d01`/`d02` Detector Snipe + Sole Powering Pylon Disable):
        ;; When paired with cloaked/burrowed allies, NEVER suppress or hold ranged units off
        ;; an enemy detector OR a single powering Pylon (`>= 2` Cannons within `6.5t`) within `<= 22t`!
        (define detector-snipe-override?
          (and ally-has-stealth?
               can-hit-target?
               (or (memq (fast-canonical-unit-sym etype)
                         '(missile-turret photon-cannon spore-crawler
                           observer observer-siege-mode raven overseer overseer-siege-mode))
                   (and (eq? (fast-canonical-structure-sym etype) 'pylon)
                        (>= (count (lambda (ce)
                                     (and (hash? ce)
                                          (not (p5-snapshot-entity? ce))
                                          (eq? (fast-canonical-structure-sym (unit-type-sym ce)) 'photon-cannon)
                                          (real? (hash-ref ce 'x #f)) (real? (hash-ref ce 'y #f))
                                          (fl<= (fast-dist2d (exact->inexact ex) (exact->inexact ey)
                                                             (exact->inexact (hash-ref ce 'x 9999.0))
                                                             (exact->inexact (hash-ref ce 'y 9999.0)))
                                                6.5)))
                                   engagement-enemies)
                            2)))
               (fl<= edist2 484.0)))
        ;; W12-P0-5-rt (`w12-tac-5`) + W15-P0-2-rt: Exempt own-territory defense, mobile/retreatable
        ;; harass units under fog-only suppression, and Contested Frontline (`margin >= -8`) skirmishes!
        (define suppress-this-target?
          (and suppress-attack?
               (not unit-in-counter-wave?)
               (not detector-snipe-override?)
               (not (and (eq? ut 'stalker) used-peel-tgt?))
               (not (and can-hit-target?
                         target-long-range-siege-cap?
                         (>= (length combat-units) 3)
                         (fl<= edist2 342.25)))
               ;; L28-P0-3 (`#28` ZvP Capital Air Volley): Once Corruptor ball reaches scaled
               ;; `p5-corr-volley-min-cnt`, release ALL Corruptors simultaneously into focus-fire!
               (not (and can-hit-target?
                         p5-corruptor-volley-mode?
                         (eq? ut 'corruptor)
                         (>= p5-corr-best-cnt p5-corr-volley-min-cnt)
                         (fl<= edist2 900.0)))
               (not (and can-hit-target?
                         enemy-near-our-territory?
                         (>= (length combat-units) 4)
                         (or (not l25-cv-staging-here?)
                             (fl<= edist2 256.0))))
               (not (and fog-only-suppressed?
                         (or unit-mobile-retreatable?
                             target-not-deep-enemy?
                             (fl<= edist2 (if target-long-range-siege-cap? 342.25 225.0))
                             enemy-near-our-territory?)))))
        (define unit-should-engage-target?
          (and can-hit-target?
               (not suppress-this-target?)
               (cond
                 [unit-in-counter-wave? #t]
                 [detector-snipe-override? #t]
                 [(and (eq? ut 'stalker) used-peel-tgt?) #t]
                 [bo-prepos-active?
                  (or (fl<= edist2 256.0) enemy-near-our-territory?)]
                 [bo-contain-active?
                  (or (fl<= edist2 256.0)
                      enemy-near-our-territory?
                      (l34-within-r2? ex ey fbo-px fbo-py 256.0 16.0))]
                 [else
                  (or (not live-obs?)
                      (fl<= edist2 484.0)
                      enemy-near-our-territory?
                      (and fog-only-suppressed? unit-mobile-retreatable?)
                      (and (not suppress-attack?)
                           (or (hash-ref (combat-micro-ctx-l34-sc ctx) 'w15-all-mobile-retreatable? #f)
                               (hash-ref (combat-micro-ctx-l34-sc ctx) 'w15-forward-window-active? #f)))
                      eff-wave-commit?
                      (and p5-corruptor-volley-mode?
                           (eq? ut 'corruptor)
                           (>= p5-corr-best-cnt p5-corr-volley-min-cnt)
                           (fl<= edist2 900.0))
                      (and p5-army-dominates?
                           (not p5-owm-locust?)
                           (not under-tactics-base-attack?)))])))
        (define tank-supporting-vs-static?
          (and (not detector-snipe-override?)
               has-siege-supporters?
               (fl<= edist2 64.0)
               (hash-has-key? RUNTIME-SHORT-BIO-SET ut)
               (hash-has-key? RUNTIME-STATIC-DEFENSE-SET etype)
               (l34-any-ally-siege-near? ctx ex ey ux uy)))
        (define maxed-zerg-breakthrough?
          (and (>= p5-supply-used 185)
               (>= local-val-ratio 1.25)))
        (define zergling-in-tank-shell-zone?
          (and (l34-no-local-enemy-pf? enemy-pf-list ux uy 14.0)
               (pair? enemy-sieged-tanks-near)
               (>= (length combat-units) 4)
               (for/or ([st (in-list enemy-sieged-tanks-near)])
                 (l34-within-r2? ux uy (hash-ref st 'x 9999.0) (hash-ref st 'y 9999.0) 182.25 13.5))))
        (define zergling-hold-off-pf-siege?
          (and (eq? ut 'zergling)
               live-tactics-obs?
               (not maxed-zerg-breakthrough?)
               (not zergling-in-tank-shell-zone?)
               (not (combat-micro-ctx-enemy-within-14-of-th? ctx))
               (or (pair? enemy-pf-list) (pair? enemy-sieged-tanks-near))
               (not enemy-near-our-territory?)
               (or (not can-break-siege-line?)
                   (and (not have-heavy-or-siege-breaker?)
                        (< local-val-ratio 1.55)))
               (or (and (pair? enemy-pf-list) (l34-find-pf-holding-off ctx etype ex ey ux uy))
                   (and (pair? enemy-sieged-tanks-near) (l34-find-sieged-tank-holding-off ctx ex ey ux uy)))))
        (define nearest-enemy-tank
          (and siege-line-hold?
               (pair? enemy-sieged-tanks-near)
               (not (fast-unit-is-flying-sym? ut))
               (l34-find-nearest-sieged-tank ctx ux uy)))
        (define muster-exempt-unit?
          (or nearest-enemy-tank
              (eq? ut 'corruptor)
              ;; L35-P0-3 (`#56` Visual-QA): Never swallow defending unsieged Siege Tanks near
              ;; main/natural or within `16t` of approaching enemies so they siege cleanly on high ground!
              (and (eq? ut 'siege-tank)
                   (or (l34-within-r2? ux uy fbase-x fbase-y 484.0 22.0)
                       (l34-within-r2? ux uy fnat-x fnat-y 324.0 18.0)
                       (let ([fux (exact->inexact ux)] [fuy (exact->inexact uy)])
                         (for/or ([ep (in-list p5-vis-enemy-combat-pts)])
                           (fl<= (fast-dist2d fux fuy (car ep) (cdr ep)) 16.0)))))
              (memq ut '(carrier swarm-host swarm-host-mp
                         viper infestor infestor-burrowed high-templar medivac queen
                         overseer overseer-siege-mode observer warp-prism warp-prism-phasing
                         siege-tank-sieged widow-mine-burrowed lurker-burrowed liberator-ag))
              (and target-long-range-siege-cap? (fl<= edist2 342.25))))
        ;; Loop 64B Bug #1 + Loop 65E/65F (`#1811`/`#1909`/`#1922`): Midgame Defensive Muster safety --
        ;; NEVER split an active fight or pull a distant forward push (`> 55t` from Main & Natural)
        ;; home for a small drop (`p5-l64-local-push-val < 2400`)!
        ;; Only pull non-exempt mobile units BOTH `> 15.0t` from ALL visible enemy combat AND
        ;; `> 22.0t` from EVERY friendly combat unit in contact (`<= 15.0t` of enemy). Emit `'move`
        ;; ONLY when `> 24.0t` from all visible enemies; in `15.0t..24.0t` emit `'attack-pos`!
        (define l64-muster-cmd
          (and p5-l64-defensive-muster?
               (not muster-exempt-unit?)
               (let ([fux (exact->inexact ux)] [fuy (exact->inexact uy)])
                 (and (fl> (fast-dist2d fux fuy (exact->inexact p5-ground-muster-x) (exact->inexact p5-ground-muster-y)) 5.5)
                      (not (and (pair? p5-lib-peel-harass-th-pts)
                                (< p5-l64-local-push-val 1200)
                                (for/and ([tp (in-list p5-lib-peel-harass-th-pts)])
                                  (fl>= (fast-dist2d fux fuy (car tp) (cdr tp)) 25.0))))
                      (not (and (< p5-l64-local-push-val 2400)
                                (fl> (fast-dist2d fux fuy fbase-x fbase-y) 55.0)
                                (fl> (fast-dist2d fux fuy fnat-x fnat-y) 55.0)))
                      (not (for/or ([ap (in-list p5-allies-in-contact-pts)])
                             (fl<= (fast-dist2d fux fuy (car ap) (cdr ap)) 22.0)))
                      (let ([min-ed (for/fold ([md 9999.0]) ([ep (in-list p5-vis-enemy-combat-pts)])
                                      (flmin md (fast-dist2d fux fuy (car ep) (cdr ep))))])
                        (and (fl> min-ed 15.0)
                             (if (fl> min-ed 24.0) 'move 'attack-pos)))))))
        (define ground-counter-volley-stage?
          (and p5-l25-counter-volley-staging?
               (not muster-exempt-unit?)
               (not unit-mobile-retreatable?)
               (let ([fux (exact->inexact ux)]
                     [fuy (exact->inexact uy)])
                 (not (for/or ([ep (in-list p5-vis-enemy-combat-pts)])
                        (fl<= (fast-dist2d fux fuy (car ep) (cdr ep)) 14.0))))))
        (cond
          [l64-muster-cmd
           (set-add! wave3-handled-tags uid)
           (l34-emit! ctx (list l64-muster-cmd uid p5-ground-muster-x p5-ground-muster-y))]
          [ground-counter-volley-stage?
           (set-add! wave3-handled-tags uid)
           (when (fl> (fast-dist2d (exact->inexact ux) (exact->inexact uy)
                                   (exact->inexact p5-ground-muster-x)
                                   (exact->inexact p5-ground-muster-y))
                      6.0)
             (l34-emit! ctx (list 'attack-pos uid p5-ground-muster-x p5-ground-muster-y)))]
          [else
        ;; L36-P0-3 (`#834` #3 ROI): Wire `tbrain` priority focus-fire `(attack-unit uid eid)`
        ;; target selection into previously bypassed Terran (`95%`) & Protoss (`64.5%`) core
        ;; combat units (`marine`, `marauder`, `stalker`, `adept`, `viking`/`viking-fighter`,
        ;; `void-ray`) while preserving ALL existing stim/blink/shade/prismatic/tether/forbid-kite
        ;; handlers and `w11-tac-2` / Ghost-peel safety invariants!
        (define-values (ff-target-enemy ff-eid ff-etype ff-ex ff-ey ff-edist2 ff-can-hit?)
          (if (and has-tbrain-acts?
                   eng-enemy-by-id
                   (not used-peel-tgt?)
                   (not nearest-enemy-tank)
                   (not tank-supporting-vs-static?)
                   (not zergling-hold-off-pf-siege?)
                   ;; L43-P0-1a + L43-P0-1c + L49-W2 + L55-T12: Never let `tbrain` override
                   ;; Detector-First sniping, pull raiding Adepts off workers, or pull defenders
                   ;; off revealed Dark Templars onto a Warp Prism during Scan #1!
                   (not detector-snipe-override?)
                   (eq? p5-carrier-mode 'none)
                   (not (eq? (fast-canonical-unit-sym etype) 'dark-templar))
                   (not (and (eq? ut 'adept)
                             (memq (fast-canonical-unit-sym etype) '(scv probe drone mule))))
                   unit-should-engage-target?
                   (not (hash-ref p5-wounded-focus-tags uid #f))
                   (memq ut '(marine marauder stalker adept viking viking-fighter void-ray voidray))
                   (not (and live-obs? (eq? ut 'marauder) (set-member? wave3-marauder-target-tags uid))))
              (let ([tb-eid
                     (for/or ([ma (in-list (hash-ref tbrain-unit-actions uid '()))])
                       (and (pair? ma)
                            (eq? (car ma) 'attack-unit)
                            (>= (length ma) 3)
                            (let ([tid (caddr ma)])
                              (and (exact-integer? tid) (> tid 0) tid))))])
                (define tb-e (and tb-eid (hash-ref eng-enemy-by-id tb-eid #f)))
                (cond
                  [(and (hash? tb-e)
                        (not (eqv? tb-eid eid))
                        (not (eq? (hash-ref tb-e 'hallucination #f) #t))
                        (not (p5-snapshot-entity? tb-e))
                        (let ([cv (hash-ref tb-e 'cloak #f)])
                          (not (or (eqv? cv 1) (eq? cv 'cloaked))))
                        (let ([tb-ty (unit-type-sym tb-e)])
                          (or (not (free-summon-unit-sym? tb-ty))
                              (free-summon-unit-sym? etype))))
                   (define tb-ty (unit-type-sym tb-e))
                   (define tb-canon (fast-canonical-unit-sym tb-ty))
                   (define tb-fly?
                     (or (eq? (hash-ref tb-e 'flying #f) #t)
                         (eq? (hash-ref tb-e 'flying? #f) #t)
                         (eq? (hash-ref tb-e 'is-flying #f) #t)
                         (fast-unit-is-flying-sym? tb-ty)))
                   (define ust (fast-unit-combat-stats ut))
                   (define u-adps (if (hash? ust) (exact->inexact (hash-ref ust 'air-dps 0.0)) 0.0))
                   (define u-gdps (if (hash? ust) (exact->inexact (hash-ref ust 'ground-dps 0.0)) 0.0))
                   (define can-hit-tb?
                     (cond
                       [(memq ut '(viking viking-fighter))
                        (or tb-fly? (eq? tb-canon 'colossus))]
                       [tb-fly? (fl> u-adps 0.0)]
                       [else (fl> u-gdps 0.0)]))
                   (define tb-x (hash-ref tb-e 'x nat-x))
                   (define tb-y (hash-ref tb-e 'y nat-y))
                   (define tb-d2 (l34-safe-coord-dist2 ux uy tb-x tb-y))
                   (define u-r
                     (exact->inexact
                      (if (hash? ust)
                          (if tb-fly?
                              (hash-ref ust 'air-range 0.0)
                              (or (hash-ref u 'ground-range #f) (hash-ref ust 'ground-range 0.0)))
                          0.0)))
                   (define reach-lim (fl+ u-r 3.5))
                   (define fed2-cur (if (flonum? edist2) edist2 (exact->inexact edist2)))
                   ;; L55-T1 (`#75 PvT who`): Never let `tbrain` override `target-enemy` onto an
                   ;; unreachable cliff-decoy flyer (`over-unpathable-airspace?=#t`, `> u-r + 1.0`)
                   ;; for a ground AA unit!
                   (define tb-cliff-decoy?
                     (and (not (fast-unit-is-flying-sym? ut))
                          tb-fly?
                          (eq? (hash-ref tb-e 'over-unpathable-airspace? #f) #t)
                          (fl> tb-d2 (fl* (fl+ u-r 1.0) (fl+ u-r 1.0)))))
                   (if (and can-hit-tb?
                            (not tb-cliff-decoy?)
                            (or (fl<= tb-d2 (fl* reach-lim reach-lim))
                                (fl<= tb-d2 (fl+ fed2-cur 16.0))))
                       (values tb-e tb-eid tb-ty tb-x tb-y tb-d2 #t)
                       (values target-enemy eid etype ex ey edist2 can-hit-target?))]
                  [else
                   (values target-enemy eid etype ex ey edist2 can-hit-target?)]))
              (values target-enemy eid etype ex ey edist2 can-hit-target?)))
        (let ([target-enemy ff-target-enemy]
              [eid ff-eid]
              [etype ff-etype]
              [ex ff-ex]
              [ey ff-ey]
              [edist2 ff-edist2]
              [can-hit-target? ff-can-hit?])
        (define is-hallucinated-ally?
          (or (eq? (hash-ref u 'is-hallucination #f) #t)
              (eq? (hash-ref u 'hallucination #f) #t)
              (eq? (hash-ref u 'hallucination? #f) #t)))
        ;; L58-P3 (`sc2-real-p05`): Incomplete/morphing units (`build-progress < 1.0`, e.g., merging
        ;; Archon cocoon during `1766`, Lurker/Ravager/Baneling cocoon) reject `Move (16)` & `Attack (23)`!
        (define is-incomplete-morph-unit?
          (and live-obs?
               (let ([bp (hash-ref u 'build-progress 1.0)])
                 (and (real? bp) (< (exact->inexact bp) SC2-BUILD-COMPLETE-PROGRESS)))))
        (cond
          [is-incomplete-morph-unit? (void)]
          ;; L58-P1 (`sc2-ab-p02`): Hallucinated units deal 0 damage and cannot cast spells!
          ;; Hallucinated air-only flyers (`phoenix`/`corruptor`/`viking-fighter`) ONLY `move` to scout/draw
          ;; AA (never `attack-unit` ground `111:MustTargetAirUnits` or `173`!); hallucinated ground
          ;; units (`archon`/`zealot`/`colossus`) `attack-pos` forward to soak tank/splash fire!
          [is-hallucinated-ally?
           (if (memq ut '(phoenix corruptor viking viking-fighter))
               (l34-emit! ctx (list 'move uid (safe-coord ex ux) (safe-coord ey uy)))
               (l34-emit! ctx (list 'attack-pos uid (safe-coord ex ux) (safe-coord ey uy))))]
          [else
        (case ut
          [(ravager)
           (if (and (not live-obs?)
                    (or (not live-upgrades-tracked?)
                        (and (fl<= edist2 90.25)
                             ((combat-micro-ctx-allow-action?! ctx)
                                                        (list 'ravager-bile uid)
                                                        frame
                                                        156))))
               (begin
                 (l34-emit! ctx (list 'cast-spell uid 'corrosive-bile ex ey))
                 (l34-emit-engage-or-rally! ctx uid ux uy ex ey eid nearest-enemy-tank zergling-hold-off-pf-siege? tank-supporting-vs-static? unit-should-engage-target? u ut can-hit-target? edist2 target-enemy))
               (l34-emit-engage-or-rally! ctx uid ux uy ex ey eid nearest-enemy-tank zergling-hold-off-pf-siege? tank-supporting-vs-static? unit-should-engage-target? u ut can-hit-target? edist2 target-enemy))]
          [(lurker lurker-mp lurker-burrowed lurker-mp-burrowed)
           (define is-burrowed?
             (or (memq ut '(lurker-burrowed lurker-mp-burrowed))
                 (hash-ref u 'burrowed #f)
                 (hash-ref u 'is-burrowed #f)))
           (define min-ground-dist2 (l34-lurker-min-ground-dist2 (l34-get-ground-eng-enemy-recs ctx) ux uy ex ey))
           (define lurker-burrow-r2 (if p5-has-seismic-spines? 98.0 64.0))
           (define lurker-unburrow-r2 (if p5-has-seismic-spines? 121.0 85.0))
           (define lurker-lf-dir (hash-ref p5-lurker-leapfrog-ht uid #f))
           (define mode-ready?
             (or (not live-obs?)
                 (>= (- frame (hash-ref splash-mode-dwell-ht uid -1000)) 48)))
           ;; L58-P2 (`sc2-brw-u07`): NEVER emit `Move (16)` or `Burrow (2108)` on already-burrowed
           ;; `lurker-burrowed` / `lurker-mp-burrowed` (503) -- only unburrow (`2110`) when out of
           ;; ground range or selected for 50% leapfrog advance, or focus-fire an in-range ground target (`<= 10t`)!
           (cond
             [(and (exact-integer? u-ab-id) (memv u-ab-id '(2108 2110)))
              (void)]
             [(and is-burrowed? (eq? lurker-lf-dir 'unsiege) (> min-ground-dist2 36.0) mode-ready?)
              (hash-set! splash-mode-dwell-ht uid frame)
              (l34-emit! ctx (list 'cast-spell uid 'unburrow-lurker uid))]
             [(and (not is-burrowed?) (pair? lurker-lf-dir) (eq? (car lurker-lf-dir) 'step-forward))
              (define lpt (cdr lurker-lf-dir))
              (l34-emit! ctx (list 'attack-pos uid (safe-coord (car lpt) ux) (safe-coord (cdr lpt) uy)))]
             [(and is-burrowed? (eq? lurker-lf-dir 'hold-sieged))
              (when (and eid can-hit-target? (fl<= edist2 100.0))
                (l34-emit! ctx (list 'attack-unit uid eid)))]
             [(and (not is-burrowed?) (eq? lurker-lf-dir 'hold-sieged) mode-ready?)
              (hash-set! splash-mode-dwell-ht uid frame)
              (l34-emit! ctx (list 'cast-spell uid 'burrow-lurker uid))]
             [(and is-burrowed? (> min-ground-dist2 lurker-unburrow-r2) mode-ready?)
              (hash-set! splash-mode-dwell-ht uid frame)
              (l34-emit! ctx (list 'cast-spell uid 'unburrow-lurker uid))]
             [is-burrowed?
              (when (and eid can-hit-target? (fl<= edist2 100.0))
                (l34-emit! ctx (list 'attack-unit uid eid)))]
             [(and (not is-burrowed?)
                   mode-ready?
                   (or (not live-upgrades-tracked?) (<= min-ground-dist2 lurker-burrow-r2)))
              (hash-set! splash-mode-dwell-ht uid frame)
              (l34-emit! ctx (list 'cast-spell uid 'burrow-lurker uid))
              (unless live-obs?
                (l34-emit-engage-or-rally! ctx uid ux uy ex ey eid nearest-enemy-tank zergling-hold-off-pf-siege? tank-supporting-vs-static? unit-should-engage-target? u ut can-hit-target? edist2 target-enemy))]
             [else
              (define-values (llx lly)
                (if (and live-obs? p5-pos-ctx (not is-burrowed?) (> min-ground-dist2 lurker-burrow-r2))
                    (compute-caster-rear-leash-pt p5-pos-ctx u #:rear-dist 2.5)
                    (values #f #f)))
              (if (and llx lly)
                  (l34-emit! ctx (list 'attack-pos uid (safe-coord llx ux) (safe-coord lly uy)))
                  (l34-emit-engage-or-rally! ctx uid ux uy ex ey eid nearest-enemy-tank zergling-hold-off-pf-siege? tank-supporting-vs-static? unit-should-engage-target? u ut can-hit-target? edist2 target-enemy))])]
          [(widow-mine widow-mine-burrowed)
           (define is-burrowed? (or (eq? ut 'widow-mine-burrowed) (hash-ref u 'burrowed #f)))
           (define min-enemy-dist (l34-min-eng-fast-dist2d ctx ux uy ex ey))
           (define holding-choke? (<= (fast-dist2d ux uy nat-x nat-y) 4.0))
           (define near-enemy-worker-cnt
             (if is-burrowed?
                 0
                 (for/sum ([ew (in-list enemy-units)]
                           #:when (and (hash? ew)
                                       (memq (unit-type-sym ew) '(scv probe drone mule))
                                       (real? (hash-ref ew 'x #f)) (real? (hash-ref ew 'y #f))
                                       (<= (fast-dist2d (exact->inexact ux) (exact->inexact uy)
                                                        (exact->inexact (hash-ref ew 'x 9999.0))
                                                        (exact->inexact (hash-ref ew 'y 9999.0)))
                                           6.5)))
                   1)))
           (define wm-dwell-ready?
             (or (not live-obs?)
                 (>= (- frame (hash-ref splash-wm-dwell-ht uid -1000)) 56)))
           (cond
             [(and (not is-burrowed?) (>= near-enemy-worker-cnt 2))
              ;; L44-P0-1b (`ro01` Widow Mine Drop): Freshly dropped Widow Mines inside an enemy
              ;; mineral line (`>= 2` workers within `<= 6.5t`) immediately emit preserved `burrow`
              ;; (`2095`) with zero initial dwell delay!
              (hash-set! splash-wm-dwell-ht uid frame)
              (l34-emit-preserved! ctx (list 'cast-spell uid 'burrow uid))]
             [(and is-burrowed?
                   (> min-enemy-dist (if live-obs? 13.5 6.5))
                   (not (and live-obs? holding-choke?))
                   wm-dwell-ready?)
              (hash-set! splash-wm-dwell-ht uid frame)
              (l34-emit! ctx (list 'cast-spell uid 'widow-mine-unburrow uid))]
             [is-burrowed?
              ;; L43-P0-1c (Widow Mine Optimal Worker-Cluster Target Fire): Even during mineral-line
              ;; drop harass (`suppress-attack?` or not), explicitly target-fire the enemy
              ;; worker at the heart of the densest `1.75t` worker splash cluster!
              (when (<= min-enemy-dist 5.5)
                (define best-cluster-enemy
                  (or (select-widow-mine-cluster-target u (combat-micro-ctx-engagement-enemies ctx) #:max-range 5.25)
                      (l34-wm-best-cluster-enemy ctx ux uy ex ey target-enemy)))
                (when best-cluster-enemy
                  (l34-emit-preserved! ctx (list 'attack-unit uid (hash-ref best-cluster-enemy 'id eid)))))]
             [(and wm-dwell-ready?
                   (or (not live-upgrades-tracked?)
                       (<= min-enemy-dist 9.5)
                       (and live-obs? holding-choke?)
                       under-tactics-base-attack?))
              (hash-set! splash-wm-dwell-ht uid frame)
              (l34-emit! ctx (list 'cast-spell uid 'burrow eid))
              (unless live-obs?
                (l34-emit-engage-or-rally! ctx uid ux uy ex ey eid nearest-enemy-tank zergling-hold-off-pf-siege? tank-supporting-vs-static? unit-should-engage-target? u ut can-hit-target? edist2 target-enemy))]
             [else
              (l34-emit-engage-or-rally! ctx uid ux uy ex ey eid nearest-enemy-tank zergling-hold-off-pf-siege? tank-supporting-vs-static? unit-should-engage-target? u ut can-hit-target? edist2 target-enemy)])]
          [(liberator liberator-ag)
           (define is-ag? (eq? ut 'liberator-ag))
           (define lib-r (if is-ag? 11.5 9.0))
           (define lib-r2 (if is-ag? 132.25 81.0))
           (define first-ground-enemy-near
             (and (not live-obs?)
                  (for/first ([r (in-list (l34-get-ground-eng-enemy-recs ctx))]
                              #:when (l34-within-r2? ux uy
                                                 (or (vector-ref r 1) 9999.0)
                                                 (or (vector-ref r 2) 9999.0)
                                                 lib-r2 lib-r))
                    (vector-ref r 0))))
           (define lib-dwell-ready?
             (>= (- frame (hash-ref splash-lib-dwell-ht uid -1000)) 48))
           (cond
             [(and (exact-integer? u-ab-id) (memv u-ab-id '(2558 2560)))
              (void)]
             ;; Loop 79 B2 + Pass 2 (`lib-m01`/`ro25` `rej(23)=0`): In live games (`live-obs?`),
             ;; Phase 5a `plan-liberator-modes` + `plan-liberator-multiprong-harass` is the single
             ;; authority for `2558`/`2560`. NEVER emit `attack` for `liberator-ag` or ground `attack`
             ;; for fighter-mode `liberator` (air-to-air only -> move to `4.5t` siege standoff instead)!
             [(and live-obs? is-ag?)
              (set-add! wave3-handled-tags uid)
              (void)]
             [(and (not live-obs?) (not is-ag?) first-ground-enemy-near lib-dwell-ready?)
              (define ge first-ground-enemy-near)
              (define gx (hash-ref ge 'x ex))
              (define gy (hash-ref ge 'y ey))
              (define gd (max 1.0 (fast-dist2d ux uy gx gy)))
              (define zx (safe-coord (+ ux (* (min 4.0 gd) (/ (- gx ux) gd))) gx))
              (define zy (safe-coord (+ uy (* (min 4.0 gd) (/ (- gy uy) gd))) gy))
              (hash-set! splash-lib-dwell-ht uid frame)
              (l34-emit! ctx (list 'cast-spell uid 'morph-liberator-ag zx zy))]
             [(and (not live-obs?) is-ag? (not first-ground-enemy-near) lib-dwell-ready?)
              (hash-set! splash-lib-dwell-ht uid frame)
              (l34-emit! ctx (list 'cast-spell uid 'morph-liberator-aa uid))]
             [(and live-obs? (not is-ag?))
              (define target-flying-lib?
                (and (hash? target-enemy)
                     (or (eq? (hash-ref target-enemy 'flying #f) #t)
                         (eq? (hash-ref target-enemy 'flying? #f) #t)
                         (eq? (hash-ref target-enemy 'is-flying #f) #t)
                         (fast-unit-is-flying-sym? (unit-type-sym target-enemy)))))
              (cond
                [(and target-flying-lib? can-hit-target?)
                 (l34-emit-engage-or-rally! ctx uid ux uy ex ey eid nearest-enemy-tank zergling-hold-off-pf-siege? tank-supporting-vs-static? unit-should-engage-target? u ut can-hit-target? edist2 target-enemy)]
                [else
                 (define fux (exact->inexact ux))
                 (define fuy (exact->inexact uy))
                 (define fex (exact->inexact ex))
                 (define fey (exact->inexact ey))
                 (define lib-retreat?
                   (and suppress-attack?
                        (not p5-pure-liberator-squad?)))
                 (define-values (ltx lty)
                   (if lib-retreat?
                       (values (exact->inexact nat-x) (exact->inexact nat-y))
                       (let* ([dx (fl- fex fux)]
                              [dy (fl- fey fuy)]
                              [d (flsqrt (fl+ (fl* dx dx) (fl* dy dy)))])
                         (if (fl> d 4.5)
                             (let ([step (fl- d 4.5)])
                               (values (fl+ fux (fl* step (fl/ dx d)))
                                       (fl+ fuy (fl* step (fl/ dy d)))))
                             (values fux fuy)))))
                 (set-add! wave3-handled-tags uid)
                 (when (fl> (fast-dist2d fux fuy ltx lty) 1.0)
                   (l34-emit! ctx (list 'move uid (safe-coord ltx ux) (safe-coord lty uy))))])]
             [(not is-ag?)
              (l34-emit-engage-or-rally! ctx uid ux uy ex ey eid nearest-enemy-tank zergling-hold-off-pf-siege? tank-supporting-vs-static? unit-should-engage-target? u ut can-hit-target? edist2 target-enemy)])]
          [(viking viking-fighter viking-assault)
           (define is-assault? (eq? ut 'viking-assault))
           (define ground-close?
             (for/or ([r (in-list (l34-get-ground-eng-enemy-recs ctx))])
               (l34-within-r2? ux uy
                           (or (vector-ref r 1) 9999.0)
                           (or (vector-ref r 2) 9999.0)
                           324.0 18.0)))
           (define vik-dwell-ready?
             (>= (- frame (hash-ref splash-vik-dwell-ht uid -1000)) 48))
           (define vik-hp-rat
             (let ([hp (exact->inexact (hash-ref u 'hp 135.0))]
                   [mhp (max 1.0 (exact->inexact (hash-ref u 'max-hp 135.0)))])
               (/ hp mhp)))
           (define vik-ground-splash-near?
             (for/or ([e (in-list enemy-units)])
               (and (hash? e)
                    (memq (fast-canonical-unit-sym (unit-type-sym e))
                          '(baneling siege-tank-sieged lurker-burrowed lurker-mp-burrowed
                            disruptor-phased colossus archon))
                    (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f))
                    (<= (fast-dist2d (exact->inexact ux) (exact->inexact uy)
                                     (exact->inexact (hash-ref e 'x 9999.0))
                                     (exact->inexact (hash-ref e 'y 9999.0)))
                        7.5))))
           (define has-ground-ally-combat?
             (for/or ([a (in-list combat-units)])
               (and (hash? a)
                    (not (fast-unit-is-flying-sym? (unit-type-sym a))))))
           (define viking-tether-target?
             (and (not is-assault?)
                  has-ground-ally-combat?
                  target-enemy
                  (memq etype VIKING-TETHER-TARGET-SYMS)))
           (define dist-to-ground-anchor
             (if viking-tether-target?
                 (dist2d ux uy ground-army-cx ground-army-cy)
                 0.0))
           (define viking-tether-kite?
             (and viking-tether-target?
                  ;; Loop 63: Do not tether-kite backward when a coordinated >= 6 Viking pack is
                  ;; committing against >= 3 Tempests!
                  (not (and (eq? etype 'tempest)
                            (>= p5-vis-tempest-cnt 3)
                            (>= (length p5-ally-viking-pts) 6)))
                  (> dist-to-ground-anchor 4.5)
                  (let ([da (dist2d ground-army-cx ground-army-cy ex ey)])
                    (fl< edist2 (* da da)))
                  (>= (l34-viking-screen-aa-count ctx ux uy ex ey) 3)))
           (cond
             [(and (exact-integer? u-ab-id) (memv u-ab-id '(403 405)))
              (void)]
             [(and (not live-obs?) is-assault? (not (null? enemy-air-or-colossus)))
              (hash-set! splash-vik-dwell-ht uid frame)
              (l34-emit! ctx (list 'cast-spell uid 'morph-viking-fighter))]
             ;; L58-P2 (`sc2-ab-t01`): Keep `plan-viking-modes` (`unit-mode-micro.rkt`) as the SINGLE
             ;; authoritative owner of live Viking landing/liftoff (`live-obs?`) so `unit-mode-tr` dwell
             ;; & 28t safe-air/Colossus checks never ping-pong `403`/`405` before Colossus dies!
             [(and (not live-obs?)
                   (not is-assault?)
                   (null? enemy-air-or-colossus)
                   ground-close?
                   (>= vik-hp-rat 0.45)
                   (not vik-ground-splash-near?)
                   vik-dwell-ready?)
              (hash-set! splash-vik-dwell-ht uid frame)
              (l34-emit-preserved! ctx (list 'cast-spell uid 'morph-viking-assault))]
             [viking-tether-kite?
              (define step (min 4.0 dist-to-ground-anchor))
              (define tx
                (safe-coord (+ ux (* step (/ (- ground-army-cx ux) (max 1e-3 dist-to-ground-anchor))))
                            ground-army-cx))
              (define ty
                (safe-coord (+ uy (* step (/ (- ground-army-cy uy) (max 1e-3 dist-to-ground-anchor))))
                            ground-army-cy))
              (l34-emit! ctx (list 'kite uid (l34-quantize-cell-2.5 ctx tx ground-army-cx) (l34-quantize-cell-2.5 ctx ty ground-army-cy)))]
             [else
              (l34-emit-engage-or-rally! ctx uid ux uy ex ey eid nearest-enemy-tank zergling-hold-off-pf-siege? tank-supporting-vs-static? unit-should-engage-target? u ut can-hit-target? edist2 target-enemy)])]
          [(corruptor)
           ;; L58-P1 (`sc2-ab-z05`): When 0 enemy air/Colossus threats exist and an enemy structure is
           ;; within 28t with no enemy AA threat within 10t, close into Caustic Spray (`2324`) cast range
           ;; (`<= 5.5t`) instead of hovering/kiting away with `Move`!
           (define corr-ebldgs (or (combat-micro-ctx-enemy-bldgs ctx) '()))
           (define corr-aa-near?
             (for/or ([e (in-list enemy-units)])
               (and (hash? e)
                    (fast-can-attack-air? (unit-type-sym e))
                    (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f))
                    (<= (fast-dist2d (exact->inexact ux) (exact->inexact uy)
                                     (exact->inexact (hash-ref e 'x 9999.0))
                                     (exact->inexact (hash-ref e 'y 9999.0)))
                        10.0))))
           (define spray-bldg
             (and (null? enemy-air-or-colossus)
                  (not corr-aa-near?)
                  (for/fold ([best #f] [bd 28.0] #:result best) ([eb (in-list corr-ebldgs)])
                    (if (and (hash? eb) (real? (hash-ref eb 'x #f)) (real? (hash-ref eb 'y #f)))
                        (let ([d (fast-dist2d (exact->inexact ux) (exact->inexact uy)
                                              (exact->inexact (hash-ref eb 'x 9999.0))
                                              (exact->inexact (hash-ref eb 'y 9999.0)))])
                          (if (< d bd) (values eb d) (values best bd)))
                        (values best bd)))))
           (cond
             [(= u-ab-id 2324) (void)]
             [spray-bldg
              (define bx (exact->inexact (hash-ref spray-bldg 'x ux)))
              (define by (exact->inexact (hash-ref spray-bldg 'y uy)))
              (define d-b (fast-dist2d (exact->inexact ux) (exact->inexact uy) bx by))
              (define splash-cs-p5 (combat-micro-ctx-splash-st ctx))
              (define last-cs-f
                (let ([ht (and (hash? splash-cs-p5) (hash-ref splash-cs-p5 'corruptor-spray-cast-frame #f))])
                  (if (hash? ht) (hash-ref ht uid -1000) -1000)))
              (define spray-bldg-id (hash-ref spray-bldg 'id #f))
              (cond
                ;; L59-P2 (`sc2-ab-z05`): Never cancel a recently-issued Caustic Spray walk-and-cast
                ;; order (`<= 32f`), and fire Caustic Spray fallback once within `<= 6.0t` if not channeling!
                [(< (- frame last-cs-f) 32) (void)]
                [(and (<= d-b 6.0)
                      (exact-integer? spray-bldg-id) (> spray-bldg-id 0)
                      ((combat-micro-ctx-allow-action?! ctx)
                                                 (list 'corruptor-spray-fallback uid) frame 48))
                 (when (hash? splash-cs-p5)
                   (hash-set! (hash-ref! splash-cs-p5 'corruptor-spray-cast-frame make-hasheqv) uid frame))
                 (l34-emit-preserved! ctx (list 'cast-spell uid 'caustic-spray spray-bldg-id))]
                [(> d-b 5.5)
                 (l34-emit! ctx (list 'move uid (safe-coord bx ux) (safe-coord by uy)))]
                [else (void)])]
             [else
              (l34-emit-engage-or-rally! ctx uid ux uy ex ey eid nearest-enemy-tank zergling-hold-off-pf-siege? tank-supporting-vs-static? unit-should-engage-target? u ut can-hit-target? edist2 target-enemy)])]
          [(thor thor-ap)
           (define is-high-impact? (eq? ut 'thor-ap))
           (define thor-dwell-ready?
             (>= (- frame (hash-ref splash-thor-dwell-ht uid -1000))
                 (if live-obs? THOR-MODE-DWELL-FRAMES 48)))
           (define thor-safe-ok?
             (or (not live-obs?)
                 (thor-morph-safe? u enemy-units)))
           ;; L58-P2 (`sc2-ab-t05`, `sc2-ab-t06`): Slow Thors (`speed 2.62`) NEVER kite faster air!
           ;; - `thor-ap` (High-Impact): focus-fire lowest-HP massive air / Colossus (`<= 15t`) directly,
           ;;   NEVER wasting 40-dmg volleys on free-summon `interceptor`s!
           ;; - `thor` (Explosive): against `>= 3` light air (`mutalisk`/`phoenix`/`banshee`), focus-fire
           ;;   the densest-clump air unit (`<= 14t`) to maximize Javelin splash!
           (define fux-th (exact->inexact ux))
           (define fuy-th (exact->inexact uy))
           (define thor-hi-cap-tgt
             (and live-obs? is-high-impact?
                  (not (eq? p5-carrier-mode 'interceptor-burn))
                  (for/fold ([best #f] [best-sc -1e9] #:result best) ([e (in-list enemy-units)])
                    (if (and (hash? e)
                             (not (p5-snapshot-entity? e))
                             (exact-integer? (hash-ref e 'id #f))
                             (> (hash-ref e 'id 0) 0)
                             (memq (fast-canonical-unit-sym (unit-type-sym e))
                                   '(tempest carrier brood-lord broodlord battlecruiser mothership colossus))
                             (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f)))
                        (let ([d (fast-dist2d fux-th fuy-th
                                              (exact->inexact (hash-ref e 'x 9999.0))
                                              (exact->inexact (hash-ref e 'y 9999.0)))])
                          (if (<= d 22.0)
                              (let* ([ehp (exact->inexact (unit-total-hp-and-shield e))]
                                     [sc (- (if (<= d 11.2) 500.0 200.0) (* 0.4 ehp) (* 8.0 d))])
                                (if (> sc best-sc) (values e sc) (values best best-sc)))
                              (values best best-sc)))
                        (values best best-sc)))))
           (define thor-expl-light-tgt
             (and live-obs? (not is-high-impact?)
                  (let* ([expl-syms (if (eq? p5-carrier-mode 'interceptor-burn)
                                        '(interceptor mutalisk phoenix banshee)
                                        '(mutalisk phoenix banshee))]
                         [lights
                          (for/list ([e (in-list enemy-units)]
                                     #:when (and (hash? e)
                                                 (not (p5-snapshot-entity? e))
                                                 (exact-integer? (hash-ref e 'id #f))
                                                 (> (hash-ref e 'id 0) 0)
                                                 (memq (fast-canonical-unit-sym (unit-type-sym e))
                                                       expl-syms)
                                                 (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f))
                                                 (<= (fast-dist2d fux-th fuy-th
                                                                  (exact->inexact (hash-ref e 'x 9999.0))
                                                                  (exact->inexact (hash-ref e 'y 9999.0)))
                                                     14.0)))
                            e)])
                    (and (>= (length lights) (if (eq? p5-carrier-mode 'interceptor-burn) 4 3))
                         (argmax (lambda (e)
                                   (define ex0 (exact->inexact (hash-ref e 'x fux-th)))
                                   (define ey0 (exact->inexact (hash-ref e 'y fuy-th)))
                                   (define d (fast-dist2d fux-th fuy-th ex0 ey0))
                                   (define cl
                                     (for/sum ([o (in-list lights)]
                                               #:when (<= (fast-dist2d ex0 ey0
                                                                       (exact->inexact (hash-ref o 'x ex0))
                                                                       (exact->inexact (hash-ref o 'y ey0)))
                                                          1.5))
                                       1))
                                   (+ (if (<= d 10.2) 200.0 0.0) (* 25.0 cl) (* -5.0 d)))
                                 lights)))))
           (cond
             [(and (exact-integer? u-ab-id) (memv u-ab-id '(2362 2364)))
              (void)]
             [(and (not is-high-impact?)
                   (not (eq? p5-carrier-mode 'interceptor-burn))
                   (not (null? enemy-massive-air-or-colossus))
                   (or (not live-obs?)
                       (eq? p5-carrier-mode 'carrier-snipe)
                       (null? enemy-mutalisks) (null? (cdr enemy-mutalisks)) (null? (cddr enemy-mutalisks)))
                   thor-dwell-ready?
                   thor-safe-ok?
                   (not (set-member? wave3-thor-morphed-tags uid)))
              (hash-set! splash-thor-dwell-ht uid frame)
              (l34-emit! ctx (list 'cast-spell uid 'morph-thor-high-impact uid))]
             [(and is-high-impact?
                   (eq? p5-carrier-mode 'interceptor-burn)
                   thor-dwell-ready?
                   thor-safe-ok?
                   (not (set-member? wave3-thor-morphed-tags uid)))
              (hash-set! splash-thor-dwell-ht uid frame)
              (l34-emit! ctx (list 'cast-spell uid 'morph-thor-explosive uid))]
             [(and (not live-obs?)
                   is-high-impact?
                   (null? enemy-massive-air-or-colossus)
                   (not (null? enemy-mutalisks))
                   thor-dwell-ready?)
              (hash-set! splash-thor-dwell-ht uid frame)
              (l34-emit! ctx (list 'cast-spell uid 'morph-thor-explosive uid))]
             [thor-hi-cap-tgt
              (l34-emit-preserved! ctx (list 'attack-unit uid (hash-ref thor-hi-cap-tgt 'id eid)))]
             [thor-expl-light-tgt
              (l34-emit-preserved! ctx (list 'attack-unit uid (hash-ref thor-expl-light-tgt 'id eid)))]
             [else
              (l34-emit-engage-or-rally! ctx uid ux uy ex ey eid nearest-enemy-tank zergling-hold-off-pf-siege? tank-supporting-vs-static? unit-should-engage-target? u ut can-hit-target? edist2 target-enemy)])]
          [(viper)
           (if live-obs?
               ;; Loop 62 Phase 2: All live Viper casts (`parasitic-bomb`, `blinding-cloud`, `abduct`,
               ;; `viper-consume`) are 100% owned by `plan-zerg-spellcaster-micro` (`pro-spellcaster-micro.rkt`).
               ;; Retain ONLY clean positioning for Vipers not already handled this tick: `< 75e` rear-leash
               ;; for Consume; `>= 75e` standoff approach toward out-of-range air/ground/abduct targets;
               ;; else escort combat army rear.
               (let ([u-energy (hash-ref u 'energy 0)])
                 (define-values (fcx fcy fcnt)
                   (for/fold ([sx 0.0] [sy 0.0] [cnt 0])
                             ([cu (in-list combat-units)]
                              #:when (not (memq (unit-type-sym cu)
                                                '(viper infestor infestor-burrowed queen
                                                  overseer overseer-siege-mode overlord-transport))))
                     (define cx0 (hash-ref cu 'x #f))
                     (define cy0 (hash-ref cu 'y #f))
                     (if (and (real? cx0) (real? cy0))
                         (values (fl+ sx (exact->inexact cx0)) (fl+ sy (exact->inexact cy0)) (add1 cnt))
                         (values sx sy cnt))))
                 (define army-fx (if (> fcnt 0) (fl/ fcx (exact->inexact fcnt)) (exact->inexact prelim-army-cx)))
                 (define army-fy (if (> fcnt 0) (fl/ fcy (exact->inexact fcnt)) (exact->inexact prelim-army-cy)))
                 (define (viper-emit! act)
                   (if (combat-micro-ctx-enemy-within-14-of-th? ctx)
                       (l34-emit-preserved! ctx act)
                       (l34-emit! ctx act)))
                 (cond
                   [(< u-energy 75)
                    (define fwd-consume-bldg (l34-viper-find-consume-bldg ctx ux uy))
                    (cond
                      [fwd-consume-bldg
                       (define cbx (exact->inexact (hash-ref fwd-consume-bldg 'x ux)))
                       (define cby (exact->inexact (hash-ref fwd-consume-bldg 'y uy)))
                       (when (fl> (fast-dist2d (exact->inexact ux) (exact->inexact uy) cbx cby) 6.2)
                         (viper-emit! (list 'move uid (safe-coord cbx ux) (safe-coord cby uy))))]
                      [else
                       (define-values (vlx vly)
                         (if p5-pos-ctx
                             (compute-caster-rear-leash-pt p5-pos-ctx u #:rear-dist 2.5)
                             (values #f #f)))
                       (if (and vlx vly)
                           (viper-emit! (list 'move uid (safe-coord vlx ux) (safe-coord vly uy)))
                           (l34-emit-caster-rear-leash! ctx uid ux uy))])]
                   [else
                    (define pbomb-rng (sc2-spell-cast-range 'parasitic-bomb 8.0))
                    (define abduct-rng (sc2-spell-cast-range 'abduct 9.0))
                    (define viper-pbomb-excl-syms
                      (if (eq? p5-carrier-mode 'interceptor-burn)
                          '(overlord overlord-transport overseer
                            overseer-siege-mode observer parasitic-bomb-dummy)
                          '(overlord overlord-transport overseer
                            overseer-siege-mode observer parasitic-bomb-dummy interceptor)))
                    (define air-clump-tgt
                      (and (>= u-energy 125)
                           (for/first ([e (in-list enemy-units)]
                                       #:when (let ([et0 (fast-canonical-unit-sym (unit-type-sym e))]
                                                    [ex0 (hash-ref e 'x #f)]
                                                    [ey0 (hash-ref e 'y #f)]
                                                    [ebs (hash-ref e 'buffs '())])
                                                (and (real? ex0) (real? ey0)
                                                     (or (eq? (hash-ref e 'flying #f) #t)
                                                         (eq? (hash-ref e 'is-flying #f) #t)
                                                         (fast-unit-is-flying-sym? et0))
                                                     (not (memq et0 viper-pbomb-excl-syms))
                                                     (not (and (list? ebs)
                                                               (or (memv 132 ebs) (memq 'parasitic-bomb ebs))))
                                                     (or (<= (fast-dist2d army-fx army-fy ex0 ey0) 36.0)
                                                         (<= (fast-dist2d ux uy ex0 ey0) 24.0))
                                                     (>= (for/sum ([o (in-list enemy-units)]
                                                                   #:when (let ([ot0 (fast-canonical-unit-sym (unit-type-sym o))]
                                                                                [ox0 (hash-ref o 'x #f)]
                                                                                [oy0 (hash-ref o 'y #f)])
                                                                            (and (real? ox0) (real? oy0)
                                                                                 (or (eq? (hash-ref o 'flying #f) #t)
                                                                                     (eq? (hash-ref o 'is-flying #f) #t)
                                                                                     (fast-unit-is-flying-sym? ot0))
                                                                                 (not (memq ot0 viper-pbomb-excl-syms))
                                                                                 (<= (fast-dist2d ex0 ey0 ox0 oy0) 4.5))))
                                                           1)
                                                         (if (eq? et0 'interceptor) 4 2)))))
                             e)))
                    (define cloud-tgt
                      (and (not air-clump-tgt)
                           (>= u-energy 100)
                           (let ([ranged-ground-syms
                                  '(marine marauder siege-tank siege-tank-sieged thor thor-ap ghost
                                    cyclone hellion hydralisk roach ravager lurker-burrowed
                                    lurker-mp-burrowed stalker adept immortal colossus archon
                                    sentry disruptor)])
                             (for/first ([e (in-list enemy-units)]
                                         #:when (let ([et0 (fast-canonical-unit-sym (unit-type-sym e))]
                                                      [ex0 (hash-ref e 'x #f)]
                                                      [ey0 (hash-ref e 'y #f)]
                                                      [ebs (hash-ref e 'buffs '())])
                                                  (and (real? ex0) (real? ey0)
                                                       (memq et0 ranged-ground-syms)
                                                       (not (and (list? ebs)
                                                                 (or (memq 'blinding-cloud ebs) (memv 83 ebs))))
                                                       (or (<= (fast-dist2d army-fx army-fy ex0 ey0) 36.0)
                                                           (<= (fast-dist2d ux uy ex0 ey0) 24.0))
                                                       (>= (for/sum ([o (in-list enemy-units)]
                                                                     #:when (let ([ot0 (fast-canonical-unit-sym (unit-type-sym o))]
                                                                                  [ox0 (hash-ref o 'x #f)]
                                                                                  [oy0 (hash-ref o 'y #f)])
                                                                              (and (real? ox0) (real? oy0)
                                                                                   (memq ot0 ranged-ground-syms)
                                                                                   (<= (fast-dist2d ex0 ey0 ox0 oy0) 2.5))))
                                                             1)
                                                           2))))
                               e))))
                    (define abduct-tgt
                      (and (not air-clump-tgt)
                           (not cloud-tgt)
                           (for/first ([e (in-list enemy-units)]
                                       #:when (let ([et0 (unit-type-sym e)]
                                                    [ex0 (hash-ref e 'x #f)]
                                                    [ey0 (hash-ref e 'y #f)])
                                                (and (real? ex0) (real? ey0)
                                                     (memq et0 '(tempest carrier battlecruiser brood-lord broodlord
                                                                 mothership siege-tank-sieged colossus thor thor-ap
                                                                 immortal lurker-burrowed liberator-ag))
                                                     (or (<= (fast-dist2d army-fx army-fy ex0 ey0) 36.0)
                                                         (<= (fast-dist2d ux uy ex0 ey0) 24.0)))))
                             e)))
                    (define vtgt (or air-clump-tgt cloud-tgt abduct-tgt))
                    (cond
                      [vtgt
                       (define vx (exact->inexact (hash-ref vtgt 'x army-fx)))
                       (define vy (exact->inexact (hash-ref vtgt 'y army-fy)))
                       (define dx-a (fl- vx army-fx))
                       (define dy-a (fl- vy army-fy))
                       (define da (flmax 1.0 (flsqrt (fl+ (fl* dx-a dx-a) (fl* dy-a dy-a)))))
                       (define standoff (if air-clump-tgt (fl- pbomb-rng 1.2) (fl- abduct-rng 1.5)))
                       (define max-reach (if air-clump-tgt 14.0 10.0))
                       (define step-from-army (flmin max-reach (flmax 0.0 (fl- da standoff))))
                       (define stx (safe-coord (fl+ army-fx (fl* step-from-army (fl/ dx-a da))) army-fx))
                       (define sty (safe-coord (fl+ army-fy (fl* step-from-army (fl/ dy-a da))) army-fy))
                       (when (or (and air-clump-tgt
                                      (fl> (fast-dist2d (exact->inexact ux) (exact->inexact uy) vx vy)
                                           (fl+ pbomb-rng 0.2)))
                                 (not (l34-within-r2? ux uy (exact->inexact stx) (exact->inexact sty) 4.84 2.2)))
                         (viper-emit! (list 'move uid stx sty)))]
                      [else
                       ;; Loop 65 Gap C5: Prefer `compute-caster-rear-leash-pt` behind Zerg frontline/core!
                       (define-values (vlx2 vly2)
                         (if p5-pos-ctx
                             (compute-caster-rear-leash-pt p5-pos-ctx u #:rear-dist 2.5)
                             (values #f #f)))
                       (cond
                         [(and vlx2 vly2)
                          (viper-emit! (list 'move uid (safe-coord vlx2 ux) (safe-coord vly2 uy)))]
                         [else
                          ;; Escort non-caster combat army rear (3t toward home) instead of parking in main
                          (define d-h (flmax 1.0 (fast-dist2d army-fx army-fy (exact->inexact base-x) (exact->inexact base-y))))
                          (define rx (safe-coord (fl+ army-fx (fl* 3.0 (fl/ (fl- (exact->inexact base-x) army-fx) d-h))) army-fx))
                          (define ry (safe-coord (fl+ army-fy (fl* 3.0 (fl/ (fl- (exact->inexact base-y) army-fy) d-h))) army-fy))
                          (when (not (l34-within-r2? ux uy (exact->inexact rx) (exact->inexact ry) 9.0 3.0))
                            (viper-emit! (list 'move uid rx ry)))])])]))
               ;; Offline synthetic-test compatibility only; live SC2 100% owned by pro-spellcaster-micro.rkt
               (let* ([u-energy (hash-ref u 'energy 0)]
                      [consume-bldg (and (< u-energy 75) (l34-viper-find-consume-bldg ctx ux uy))]
                      [air-clump-tgt (and (>= u-energy 125) (l34-viper-find-air-clump ctx ux uy))]
                      [cloud-tgt (and (>= u-energy 100) (l34-viper-find-cloud-tgt ctx ux uy))]
                      [abduct-tgt (and (>= u-energy 75) (l34-viper-find-abduct-tgt ctx ux uy))])
                 (cond
                   [(and consume-bldg
                         (exact-integer? (hash-ref consume-bldg 'id 0))
                         (> (hash-ref consume-bldg 'id 0) 0))
                    (l34-emit! ctx (list 'cast-spell uid 'viper-consume (hash-ref consume-bldg 'id)))]
                   [(and air-clump-tgt
                         (exact-integer? (hash-ref air-clump-tgt 'id 0))
                         (> (hash-ref air-clump-tgt 'id 0) 0))
                    (l34-emit! ctx (list 'cast-spell uid 'parasitic-bomb (hash-ref air-clump-tgt 'id)))]
                   [cloud-tgt
                    (l34-emit! ctx (list 'cast-spell uid 'blinding-cloud
                                 (safe-coord (hash-ref cloud-tgt 'x ex) ex)
                                 (safe-coord (hash-ref cloud-tgt 'y ey) ey)))]
                   [(and abduct-tgt
                         (exact-integer? (hash-ref abduct-tgt 'id 0))
                         (> (hash-ref abduct-tgt 'id 0) 0))
                    (l34-emit! ctx (list 'cast-spell uid 'abduct (hash-ref abduct-tgt 'id)))]
                   [else
                    (l34-emit-caster-rear-leash! ctx uid ux uy)])))]
          [(infestor infestor-burrowed)
           (if live-obs?
               (unless (or (eq? ut 'infestor-burrowed) (hash-ref u 'burrowed #f))
                 ;; L27-P0-3 (`p05`/`t04`): Let loaded Infestors (`>= 75E`) step forward to safe
                 ;; `8.8t` Fungal cast standoff when enemies are `9.5..22t` away instead of
                 ;; rear-leashing backwards out of cast range!
                 (define u-en-inf (hash-ref u 'energy 0))
                 (define-values (inf-tx inf-ty inf-d inf-near-d)
                   (if (and (>= u-en-inf 75) (pair? enemy-units))
                       (let ([fux (exact->inexact ux)] [fuy (exact->inexact uy)])
                         (for/fold ([bx 0.0] [by 0.0] [bd +inf.0] [nd +inf.0])
                                   ([e (in-list enemy-units)]
                                    #:when (and (hash? e) (combat-unit-record? e)
                                                (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f))))
                           (define ex0 (exact->inexact (hash-ref e 'x 9999.0)))
                           (define ey0 (exact->inexact (hash-ref e 'y 9999.0)))
                           (define d0 (fast-dist2d fux fuy ex0 ey0))
                           (values (if (fl< d0 bd) ex0 bx)
                                   (if (fl< d0 bd) ey0 by)
                                   (if (fl< d0 bd) d0 bd)
                                   (flmin nd d0))))
                       (values 0.0 0.0 +inf.0 +inf.0)))
                 (define inf-fungal-rng (sc2-spell-cast-range 'fungal-growth 10.0))
                 (define inf-hold-r (fl- inf-fungal-rng 0.8))
                 (define inf-standoff-r (fl- inf-fungal-rng 1.2))
                 (cond
                   [(and (fl< inf-d 22.0) (fl> inf-d inf-hold-r) (fl> inf-near-d 7.5))
                    (define fux (exact->inexact ux))
                    (define fuy (exact->inexact uy))
                    (define stx (safe-coord (fl+ inf-tx (fl* inf-standoff-r (fl/ (fl- fux inf-tx) inf-d))) ux))
                    (define sty (safe-coord (fl+ inf-ty (fl* inf-standoff-r (fl/ (fl- fuy inf-ty) inf-d))) uy))
                    (l34-emit! ctx (list 'move uid stx sty))]
                   [(and (fl<= inf-d inf-hold-r) (fl>= inf-near-d 6.5))
                    (void)]
                   [else
                    (define-values (ilx ily)
                      (if p5-pos-ctx
                          (compute-caster-rear-leash-pt p5-pos-ctx u #:rear-dist 2.8)
                          (values #f #f)))
                    (if (and ilx ily)
                        (l34-emit! ctx (list 'move uid (safe-coord ilx ux) (safe-coord ily uy)))
                        (l34-emit-caster-rear-leash! ctx uid ux uy))]))
               (let* ([u-energy (hash-ref u 'energy 0)]
                      [fungal-tgt (and (>= u-energy 75) (l34-infestor-find-fungal-tgt ctx ux uy))])
                 (if fungal-tgt
                     (l34-emit! ctx (list 'cast-spell uid 'fungal-growth
                                  (safe-coord (hash-ref fungal-tgt 'x ex) ex)
                                  (safe-coord (hash-ref fungal-tgt 'y ey) ey)))
                     (l34-emit-caster-rear-leash! ctx uid ux uy))))]
          [(high-templar)
           ;; W8-TAC-3 / L27-P0-3 (`p05` Feedback/PsiStorm): Fragile High Templar (`40HP/40SH`)
           ;; rear-leash when dry (`< 50E`) or threatened (`< 6.5t`), while loaded HTs (`>= 50E`
           ;; for Feedback / `>= 75E` w/ PsiStorm) step forward to safe `8.8t` cast standoff
           ;; when valid targets sit `9.5..22t` away so they cast Feedback & Storm cleanly!
           (define u-energy (hash-ref u 'energy 0))
           (if live-obs?
               (let* ([fux (exact->inexact ux)]
                      [fuy (exact->inexact uy)]
                      [storm-ready? (and (>= u-energy 75)
                                         (or (not live-upgrades-tracked?) (l34-has-upgrade? ctx 'psi-storm)))]
                      [fb-ready? (>= u-energy 50)])
                 (define-values (ht-tx ht-ty ht-d ht-near-d _ht-pri)
                   (if (and (or fb-ready? storm-ready?) (pair? enemy-units))
                       (for/fold ([bx 0.0] [by 0.0] [bd +inf.0] [nd +inf.0] [bpri 0])
                                 ([e (in-list enemy-units)]
                                  #:when (and (hash? e) (combat-unit-record? e)
                                              (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f))))
                         (define ex0 (exact->inexact (hash-ref e 'x 9999.0)))
                         (define ey0 (exact->inexact (hash-ref e 'y 9999.0)))
                         (define d0 (fast-dist2d fux fuy ex0 ey0))
                         (define e-en (hash-ref e 'energy 0))
                         (define is-fb? (and fb-ready? (real? e-en) (>= e-en 25)))
                         (define pri (cond [is-fb? 2] [storm-ready? 1] [else 0]))
                         (define better?
                           (and (> pri 0) (fl<= d0 22.0)
                                (or (> pri bpri) (and (= pri bpri) (fl< d0 bd)))))
                         (values (if better? ex0 bx)
                                 (if better? ey0 by)
                                 (if better? d0 bd)
                                 (flmin nd d0)
                                 (if better? pri bpri)))
                       (values 0.0 0.0 +inf.0 +inf.0 0)))
                 (define ht-storm-rng (sc2-spell-cast-range 'psi-storm 9.0))
                 (define ht-hold-r (fl+ ht-storm-rng 0.2))
                 (define ht-standoff-r (fl- ht-storm-rng 0.2))
                 (cond
                   [(and (fl< ht-d 22.0) (fl> ht-d ht-hold-r) (fl> ht-near-d 7.5))
                    (define stx (safe-coord (fl+ ht-tx (fl* ht-standoff-r (fl/ (fl- fux ht-tx) ht-d))) ux))
                    (define sty (safe-coord (fl+ ht-ty (fl* ht-standoff-r (fl/ (fl- fuy ht-ty) ht-d))) uy))
                    (l34-emit! ctx (list 'move uid stx sty))]
                   [(and (fl<= ht-d ht-hold-r) (fl>= ht-near-d 6.5))
                    (void)]
                   [else
                    (define-values (hlx hly)
                      (if p5-pos-ctx
                          (compute-caster-rear-leash-pt p5-pos-ctx u #:rear-dist 2.8)
                          (values #f #f)))
                    (if (and hlx hly)
                        (l34-emit! ctx (list 'move uid (safe-coord hlx ux) (safe-coord hly uy)))
                        (l34-emit-caster-rear-leash! ctx uid ux uy))]))
               (let ([storm-tgt
                      (and (>= u-energy 75)
                           (or (not live-upgrades-tracked?) (l34-has-upgrade? ctx 'psi-storm))
                           (l34-ht-find-storm-tgt ctx ux uy))]
                     [feedback-tgt
                      (and (>= u-energy 50) (l34-ht-find-feedback-tgt ctx ux uy))])
                 (cond
                   [storm-tgt
                    (l34-emit! ctx (list 'cast-spell uid 'psi-storm
                                 (safe-coord (hash-ref storm-tgt 'x ex) ex)
                                 (safe-coord (hash-ref storm-tgt 'y ey) ey)))]
                   [(and feedback-tgt
                         (exact-integer? (hash-ref feedback-tgt 'id 0))
                         (> (hash-ref feedback-tgt 'id 0) 0))
                    (l34-emit! ctx (list 'cast-spell uid 'feedback (hash-ref feedback-tgt 'id)))]
                   [else
                    (l34-emit-caster-rear-leash! ctx uid ux uy)])))]
          [(battlecruiser)
           ;; L40-P0-1d (`t15`) + L58-P1 (`sc2-yam-y06`): Single Yamato/Jump emitter in
           ;; `plan-terran-spellcaster-micro`; during a mineral-line raid (`>= 3` enemy workers
           ;; within 20t, HP >= 38%), actively fly over & shred workers (or blocking Queens/Spores)
           ;; while firing on the move instead of stalling outside the mineral line!
           (if live-obs?
               (let* ([bc-hp (exact->inexact (hash-ref u 'hp 550.0))]
                      [bc-mhp (max 1.0 (exact->inexact (hash-ref u 'max-hp 550.0)))]
                      [bc-rat (/ bc-hp bc-mhp)]
                      [fux-b (exact->inexact ux)]
                      [fuy-b (exact->inexact uy)]
                      [raid-workers
                       (if (>= bc-rat 0.38)
                           (for/list ([e (in-list enemy-units)]
                                      #:when (and (hash? e)
                                                  (not (p5-snapshot-entity? e))
                                                  (memq (fast-canonical-unit-sym (unit-type-sym e))
                                                        '(drone scv probe mule))
                                                  (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f))
                                                  (<= (fast-dist2d fux-b fuy-b
                                                                   (exact->inexact (hash-ref e 'x 9999.0))
                                                                   (exact->inexact (hash-ref e 'y 9999.0)))
                                                      20.0)))
                             e)
                           '())])
                 (cond
                   [(>= (length raid-workers) 3)
                    (define nearest-w
                      (argmin (lambda (w)
                                (fast-dist2d fux-b fuy-b
                                             (exact->inexact (hash-ref w 'x fux-b))
                                             (exact->inexact (hash-ref w 'y fuy-b))))
                              raid-workers))
                    (define wid (hash-ref nearest-w 'id -1))
                    (define wx (exact->inexact (hash-ref nearest-w 'x fux-b)))
                    (define wy (exact->inexact (hash-ref nearest-w 'y fuy-b)))
                    (define dw (fast-dist2d fux-b fuy-b wx wy))
                    (if (and (exact-integer? wid) (> wid 0) (<= dw 6.0))
                        (l34-emit-preserved! ctx (list 'attack-unit uid wid))
                        (l34-emit-preserved! ctx (list 'move uid (safe-coord wx ux) (safe-coord wy uy))))]
                   [else
                    (l34-emit-engage-or-rally! ctx uid ux uy ex ey eid nearest-enemy-tank zergling-hold-off-pf-siege? tank-supporting-vs-static? unit-should-engage-target? u ut can-hit-target? edist2 target-enemy)]))
               ;; Offline synthetic-test compatibility only; live SC2 100% owned by pro-spellcaster-micro.rkt
               (let* ([u-hp (hash-ref u 'hp 100)]
                      [jump-ready-f (hash-ref splash-bc-jump-ht uid 0)])
                 (cond
                   [(and (< u-hp 180) (>= frame jump-ready-f))
                    (hash-set! splash-bc-jump-ht uid (+ frame (sc2-spell-cooldown-frames 'tactical-jump 1590)))
                    (l34-emit! ctx (list 'cast-spell uid 'tactical-jump base-x base-y))]
                   [else
                    (l34-emit-engage-or-rally! ctx uid ux uy ex ey eid nearest-enemy-tank zergling-hold-off-pf-siege? tank-supporting-vs-static? unit-should-engage-target? u ut can-hit-target? edist2 target-enemy)])))]
          [(baneling-burrowed)
           ;; L58-P1 (`sc2-brw-u03`): NEVER emit `Attack (23)` (`2:NotSupported`) on burrowed Banelings!
           ;; Detonate (`42`) on ground clumps or unburrow (`1376`) if detected/stalled, else hold silent stealth.
           (for ([bact (in-list (plan-burrowed-baneling-landmine-micro
                                 (list u) enemy-units #:ally-combat-units combat-units))])
             (l34-emit-preserved! ctx bact))]
          [(baneling)
           ;; Target Banelings strictly at Light Bio/workers (`marine`, `zergling`, `hydralisk`,
           ;; `zealot`, workers, etc.) scored by 2.2t splash-cluster density rather than armored
           ;; Siege Tanks whenever ANY Light target exists within 16.0t!
           (define fux-bn (exact->inexact ux))
           (define fuy-bn (exact->inexact uy))
           (define bn-light-pool
             (for/list ([e (in-list (if (pair? engagement-enemies) engagement-enemies enemy-units))]
                        #:when (and (hash? e)
                                    (not (p5-snapshot-entity? e))
                                    (not (eq? (hash-ref e 'hallucination #f) #t))
                                    (not (hash-ref e 'structure? #f))
                                    (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f))
                                    (let ([esym (fast-canonical-unit-sym (unit-type-sym e))])
                                      (and (not (or (eq? (hash-ref e 'flying #f) #t)
                                                    (eq? (hash-ref e 'flying? #f) #t)
                                                    (eq? (hash-ref e 'is-flying #f) #t)
                                                    (fast-unit-is-flying-sym? esym)))
                                           (or (memq esym L93-BANELING-LIGHT-PRIORITY-SYMS)
                                               (not (zero? (bitwise-and (unit-attribute-mask esym)
                                                                        SC2-UNIT-ATTR-LIGHT))))
                                           (fl<= (fast-dist2d fux-bn fuy-bn
                                                              (exact->inexact (hash-ref e 'x 9999.0))
                                                              (exact->inexact (hash-ref e 'y 9999.0)))
                                                 16.0)))))
               e))
           (define bn-light-tgt
             (and (pair? bn-light-pool)
                  (for/fold ([best #f] [best-sc -1e9] #:result best)
                            ([le (in-list bn-light-pool)])
                    (define lx (exact->inexact (hash-ref le 'x fux-bn)))
                    (define ly (exact->inexact (hash-ref le 'y fuy-bn)))
                    (define d (fast-dist2d fux-bn fuy-bn lx ly))
                    (define cl-cnt
                      (for/sum ([o (in-list bn-light-pool)]
                                #:when (fl<= (fast-dist2d lx ly
                                                          (exact->inexact (hash-ref o 'x lx))
                                                          (exact->inexact (hash-ref o 'y ly)))
                                             2.2))
                        1))
                    (define sc (fl- (fl* 25.0 (exact->inexact cl-cnt)) (fl* 3.0 d)))
                    (if (fl> sc best-sc) (values le sc) (values best best-sc)))))
           (define bn-tgt (or bn-light-tgt target-enemy))
           (define bn-eid (if bn-light-tgt (hash-ref bn-light-tgt 'id eid) eid))
           (define bn-ex (if bn-light-tgt (hash-ref bn-light-tgt 'x ex) ex))
           (define bn-ey (if bn-light-tgt (hash-ref bn-light-tgt 'y ey) ey))
           (define bn-edist2 (if bn-light-tgt (l34-safe-coord-dist2 ux uy bn-ex bn-ey) edist2))
           (define-values (b-uh-x b-uh-y)
             (if (and live-obs? p5-pos-ctx unit-should-engage-target?
                      (not (combat-micro-ctx-enemy-within-14-of-th? ctx))
                      (not p5-l64-defensive-muster?))
                 (all-race-uphill-ramp-hold-pt p5-pos-ctx u)
                 (values #f #f)))
           (define-values (b-lb-x b-lb-y _b-lb-move?)
             (if (and (not b-uh-x) live-obs? p5-pos-ctx unit-should-engage-target?
                      (not (combat-micro-ctx-enemy-within-14-of-th? ctx))
                      (not p5-l64-defensive-muster?))
                 (compute-ling-bane-two-corridor-flank-pt
                  p5-pos-ctx u enemy-units
                  #:pathable? (lambda (px py) (l34-wing-point-pathable? ctx px py)))
                 (values #f #f #f)))
           (define-values (b-zw-x b-zw-y b-zw-move?)
             (if (and (not b-uh-x) (not b-lb-x) live-obs? p5-pos-ctx unit-should-engage-target?
                      (not (combat-micro-ctx-enemy-within-14-of-th? ctx))
                      (not p5-l64-defensive-muster?))
                 (compute-zerg-surround-wing-pt p5-pos-ctx u enemy-units)
                 (values #f #f #f)))
           (define (b-pos-emit! act)
             (if (combat-micro-ctx-enemy-within-14-of-th? ctx)
                 (l34-emit-preserved! ctx act)
                 (l34-emit! ctx act)))
           (cond
             [(and b-uh-x b-uh-y)
              (b-pos-emit! (list 'attack-pos uid (safe-coord b-uh-x ux) (safe-coord b-uh-y uy)))]
             [(and b-lb-x b-lb-y (or (not bn-light-tgt) (fl> bn-edist2 100.0))) ; physics: 10.0t^2 direct Light-clump roll-in zone
              (b-pos-emit! (list 'attack-pos uid (safe-coord b-lb-x ux) (safe-coord b-lb-y uy)))]
             [(and b-zw-x b-zw-y (not bn-light-tgt))
              (b-pos-emit! (list (if b-zw-move? 'move 'attack-pos) uid (safe-coord b-zw-x ux) (safe-coord b-zw-y uy)))]
             [(and (fl> bn-edist2 3.24) (fl<= bn-edist2 100.0))
              (begin
                (if bn-light-tgt
                    (l34-emit-preserved! ctx (list 'kite uid (safe-coord bn-ex ux) (safe-coord bn-ey uy)))
                    (l34-emit! ctx (list 'kite uid (safe-coord bn-ex ux) (safe-coord bn-ey uy))))
                (unless live-obs?
                  (l34-emit-engage-or-rally! ctx uid ux uy bn-ex bn-ey bn-eid nearest-enemy-tank zergling-hold-off-pf-siege? tank-supporting-vs-static? unit-should-engage-target? u ut can-hit-target? bn-edist2 bn-tgt)))]
             [bn-light-tgt
              (l34-emit-preserved! ctx (list 'attack-unit uid bn-eid))]
             [else
              (l34-emit-engage-or-rally! ctx uid ux uy bn-ex bn-ey bn-eid nearest-enemy-tank zergling-hold-off-pf-siege? tank-supporting-vs-static? unit-should-engage-target? u ut can-hit-target? bn-edist2 bn-tgt)])]
          [(carrier)
           (if (and (fl< edist2 56.25) (fl> edist2 0.01))
               (let-values ([(kx ky) (compute-kite-vector ux uy ex ey 2.5)])
                 (l34-emit! ctx (list 'kite uid (l34-quantize-cell-2.5 ctx kx ux) (l34-quantize-cell-2.5 ctx ky uy))))
               (l34-emit-engage-or-rally! ctx uid ux uy ex ey eid nearest-enemy-tank zergling-hold-off-pf-siege? tank-supporting-vs-static? unit-should-engage-target? u ut can-hit-target? edist2 target-enemy))]
          [(tempest)
           ;; Domain-exact Tempest range lookup (`ground-range` = 10.0t vs `air-range` = 13.0t/14.0t)
           ;; + Oracle Revelation (`49` / `'oracle-revelation`) priority target weighting so Tempests
           ;; NEVER kite out to 14t against ground targets and snipe revealed siege/capital units!
           (define t-stats (sc2-unit-combat-stats 'tempest))
           (define t-gr
             (exact->inexact
              (or (hash-ref u 'ground-range #f)
                  (if (hash? t-stats) (hash-ref t-stats 'ground-range 10.0) 10.0))))
           (define t-ar
             (exact->inexact
              (or (hash-ref u 'air-range #f)
                  (if (hash? t-stats) (hash-ref t-stats 'air-range 14.0) 14.0))))
           (define fux-tp (exact->inexact ux))
           (define fuy-tp (exact->inexact uy))
           (define (tp-enemy-revealed? e)
             (or (eq? (hash-ref e 'revealed? #f) #t)
                 (let ([bs (hash-ref e 'buffs '())])
                   (and (list? bs)
                        (or (memq 'oracle-revelation bs)
                            (memq 'revelation bs)
                            (memv 49 bs))))))
           (define best-tp-enemy
             (for/fold ([best target-enemy]
                        [best-sc
                         (if (and (hash? target-enemy)
                                  (real? (hash-ref target-enemy 'x #f))
                                  (real? (hash-ref target-enemy 'y #f)))
                             (let* ([tfly? (or (eq? (hash-ref target-enemy 'flying #f) #t)
                                               (eq? (hash-ref target-enemy 'flying? #f) #t)
                                               (eq? (hash-ref target-enemy 'is-flying #f) #t)
                                               (fast-unit-is-flying-sym? etype))]
                                    [trng (if tfly? t-ar t-gr)]
                                    [td (fast-dist2d fux-tp fuy-tp
                                                     (exact->inexact (hash-ref target-enemy 'x ex))
                                                     (exact->inexact (hash-ref target-enemy 'y ey)))]
                                    [tc (fast-canonical-unit-sym etype)]
                                    [rev-b (if (tp-enemy-revealed? target-enemy) -9.0 0.0)]
                                    [hv-b (if (memq tc '(siege-tank-sieged siege-tank lurker-burrowed
                                                         lurker-mp-burrowed liberator-ag brood-lord broodlord
                                                         carrier battlecruiser tempest colossus viper infestor
                                                         thor thor-ap))
                                              -6.0
                                              0.0)]
                                    [rng-b (if (fl<= td trng) -4.0 0.0)])
                               (fl+ td (fl+ rev-b (fl+ hv-b rng-b))))
                             +inf.0)]
                        #:result best)
                       ([e (in-list engagement-enemies)]
                        #:when (and (hash? e)
                                    (> (hash-ref e 'id 0) 0)
                                    (not (p5-snapshot-entity? e))
                                    (not (eq? (hash-ref e 'hallucination #f) #t))
                                    (let ([cv (hash-ref e 'cloak #f)])
                                      (not (or (eqv? cv 1) (eq? cv 'cloaked))))
                                    (real? (hash-ref e 'x #f))
                                    (real? (hash-ref e 'y #f))))
               (define ec (fast-canonical-unit-sym (unit-type-sym e)))
               (define efly?
                 (or (eq? (hash-ref e 'flying #f) #t)
                     (eq? (hash-ref e 'flying? #f) #t)
                     (eq? (hash-ref e 'is-flying #f) #t)
                     (fast-unit-is-flying-sym? ec)))
               (define erng (if efly? t-ar t-gr))
               (define ed (fast-dist2d fux-tp fuy-tp
                                       (exact->inexact (hash-ref e 'x 9999.0))
                                       (exact->inexact (hash-ref e 'y 9999.0))))
               (define rev? (tp-enemy-revealed? e))
               (if (fl<= ed (fl+ erng (if rev? 8.5 5.5)))
                   (let* ([rev-b (if rev? -9.0 0.0)]
                          [hv-b (if (memq ec '(siege-tank-sieged siege-tank lurker-burrowed
                                               lurker-mp-burrowed liberator-ag brood-lord broodlord
                                               carrier battlecruiser tempest colossus viper infestor
                                               thor thor-ap))
                                    -6.0
                                    0.0)]
                          [rng-b (if (fl<= ed erng) -4.0 0.0)]
                          [sc (fl+ ed (fl+ rev-b (fl+ hv-b rng-b)))])
                     (if (fl< sc best-sc) (values e sc) (values best best-sc)))
                   (values best best-sc))))
           (if (hash? best-tp-enemy)
               (let* ([te-id (hash-ref best-tp-enemy 'id 0)]
                      [te-sym (fast-canonical-unit-sym (unit-type-sym best-tp-enemy))]
                      [te-fly? (or (eq? (hash-ref best-tp-enemy 'flying #f) #t)
                                   (eq? (hash-ref best-tp-enemy 'flying? #f) #t)
                                   (eq? (hash-ref best-tp-enemy 'is-flying #f) #t)
                                   (fast-unit-is-flying-sym? te-sym))]
                      [dom-rng (if te-fly? t-ar t-gr)]
                      [max-standoff (flmax 4.5 (fl- dom-rng 0.3))]
                      [te-x (exact->inexact (hash-ref best-tp-enemy 'x ex))]
                      [te-y (exact->inexact (hash-ref best-tp-enemy 'y ey))]
                      [te-d (fast-dist2d fux-tp fuy-tp te-x te-y)]
                      [raw-cd (hash-ref u 'weapon-cooldown (hash-ref u 'weapon_cooldown 0.0))]
                      [wcd (if (real? raw-cd) (exact->inexact raw-cd) 0.0)])
                 (cond
                   [(and (> te-id 0) (fl<= te-d dom-rng) (fl<= wcd 0.15))
                    (l34-emit! ctx (list 'attack-unit uid te-id))]
                   [(and (fl> wcd 0.15) (fl< te-d (fl- dom-rng 1.2)) (fl> te-d 0.1))
                    ;; Stutter-kite strictly bounded inside `dom-rng - 0.3` (<= 9.7t vs ground)!
                    (define kstep (flmin 2.0 (flmax 0.5 (fl- max-standoff te-d))))
                    (define-values (kx ky) (compute-kite-vector ux uy te-x te-y kstep))
                    (l34-emit! ctx (list 'kite uid (safe-coord kx ux) (safe-coord ky uy)))]
                   [(and (> te-id 0) unit-should-engage-target?)
                    (l34-emit! ctx (list 'attack-unit uid te-id))]
                   [else
                    (l34-emit-engage-or-rally! ctx uid ux uy ex ey eid nearest-enemy-tank zergling-hold-off-pf-siege? tank-supporting-vs-static? unit-should-engage-target? u ut can-hit-target? edist2 target-enemy)]))
               (l34-emit-engage-or-rally! ctx uid ux uy ex ey eid nearest-enemy-tank zergling-hold-off-pf-siege? tank-supporting-vs-static? unit-should-engage-target? u ut can-hit-target? edist2 target-enemy))]
          [(disruptor)
           (cond
             [(fl< edist2 110.25)
              (let-values ([(kx ky) (compute-kite-vector ux uy ex ey 3.0)])
                (l34-emit! ctx (list 'kite uid (l34-quantize-cell-2.5 ctx kx ux) (l34-quantize-cell-2.5 ctx ky uy))))]
             [(and live-obs? p5-pos-ctx)
              (define-values (dlx dly) (compute-caster-rear-leash-pt p5-pos-ctx u #:rear-dist 3.0))
              (when (and dlx dly)
                (l34-emit! ctx (list 'move uid (safe-coord dlx ux) (safe-coord dly uy))))])]
          [(disruptor-phased)
           (void)]
          [(oracle)
           ;; W12-P0-4-rt (`w12-tac-1`) + L45-P0-1b (`ro09` Oracle Pulsar Beam SCV Shred):
           ;; 1. Suppress light-AA (`<= 4` Marines/Queens/Stalkers, 0 Turrets/Spore/Vikings) kite
           ;;    while `hp-ratio >= 0.45` so beam-ON Oracles focus-fire SCVs/Drones/Probes (`>= 4`
           ;;    workers `<= 14t`) AND fly past `<= 4` front Marines into a Fog mineral line!
           ;; 2. Preserve W12-P0-4-rt: beam-off Oracle NEVER emits suicide `ATTACK (23)` -- kite if
           ;;    close & not closing on a safe worker raid, else hold rear leash!
           (define o-buffs (hash-ref u 'buffs '()))
           (define oracle-beam-on?
             (or (eq? (hash-ref u 'pulsar-beam-on? #f) #t)
                 (eq? (hash-ref u 'pulsar-beam-active? #f) #t)
                 (and (list? o-buffs)
                      (for/or ([b (in-list o-buffs)])
                        (or (eqv? b 99) (eq? b 'oracle-weapon) (eq? b 'pulsar-beam))))
                 (let ([sc-rt (combat-micro-ctx-spell-claims-rt ctx)])
                   (and sc-rt (hash-has-key? (spell-claims-oracle-beam-start sc-rt) uid)))))
           (define o-ehp (exact->inexact (unit-total-hp-and-shield u)))
           (define o-mhp (exact->inexact (hash-ref u 'max-hp 100.0)))
           (define o-msh (exact->inexact (hash-ref u 'max-shield 0.0)))
           (define o-tot-max (flmax 1.0 (if (fl> o-msh 0.0) (fl+ o-mhp o-msh) (flmax o-mhp 160.0))))
           (define o-hp-rat (fl/ o-ehp o-tot-max))
           (define o-en (exact->inexact (hash-ref u 'energy 0.0)))
           (define o-sh (exact->inexact (hash-ref u 'shield (hash-ref u 'shields 0.0))))
           (define fux-o (exact->inexact ux))
           (define fuy-o (exact->inexact uy))
           (define-values (o-workers o-light-aa-cnt o-heavy-aa? o-aa-sx o-aa-sy)
             (for/fold ([ws '()] [laa 0] [haa? #f] [asx 0.0] [asy 0.0])
                       ([e (in-list enemy-units)]
                        #:when (and (hash? e)
                                    (not (p5-snapshot-entity? e))
                                    (not (eq? (hash-ref e 'hallucination #f) #t))
                                    (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f))))
               (define ec (fast-canonical-unit-sym (unit-type-sym e)))
               (define ex0 (exact->inexact (hash-ref e 'x ux)))
               (define ey0 (exact->inexact (hash-ref e 'y uy)))
               (define d (fast-dist2d fux-o fuy-o ex0 ey0))
               (cond
                 [(and (memq ec '(scv probe drone mule)) (fl<= d 14.0))
                  (values (cons e ws) laa haa? asx asy)]
                 [(and (fl<= d 11.5)
                       (memq ec '(missile-turret spore-crawler photon-cannon viking-fighter phoenix cyclone
                                  thor thor-ap corruptor mutalisk void-ray tempest carrier battlecruiser)))
                  (values ws laa #t asx asy)]
                 [(and (fl<= d 11.5)
                       (memq ec '(marine queen stalker hydralisk sentry archon ghost widow-mine widow-mine-burrowed)))
                  (values ws (add1 laa) haa? (fl+ asx ex0) (fl+ asy ey0))]
                 [else
                  (values ws laa haa? asx asy)])))
           (define o-heavy-bldg-aa?
             (or o-heavy-aa?
                 (for/or ([eb (in-list (combat-micro-ctx-enemy-bldgs ctx))])
                   (and (hash? eb)
                        (not (p5-snapshot-entity? eb))
                        (memq (fast-canonical-structure-sym (unit-type-sym eb))
                              '(missile-turret spore-crawler photon-cannon bunker))
                        (real? (hash-ref eb 'x #f)) (real? (hash-ref eb 'y #f))
                        (fl<= (fast-dist2d fux-o fuy-o
                                           (exact->inexact (hash-ref eb 'x 9999.0))
                                           (exact->inexact (hash-ref eb 'y 9999.0)))
                              10.5)))))
           ;; L48-P0-1b + L49-W2 (`ro09` Oracle `+7.0t` Lateral Flank Outside Marine 5.0t Range):
           ;; Hold `o-raid-safe?` down to `o-hp-rat >= 0.25` while `oracle-beam-on?`, AND whenever
           ;; `1..4` Marines/light AA sit between the Oracle and the SCV/worker line, arc `+7.0t`
           ;; laterally (outside Marine `5.0t` range!) wrapping toward the TownHall mineral-line
           ;; backside rather than flying straight through Marines or into empty space!
           (define o-raid-safe?
             (and (not o-heavy-bldg-aa?)
                  (<= o-light-aa-cnt 4)
                  (fl>= o-hp-rat (cond [oracle-beam-on? 0.25]
                                       [(<= o-light-aa-cnt 1) 0.35]
                                       [else 0.45]))))
           (define o-any-th-near
             (for/first ([eb (in-list (combat-micro-ctx-enemy-bldgs ctx))]
                         #:when (and (hash? eb)
                                     (memq (fast-canonical-structure-sym (unit-type-sym eb))
                                           '(command-center orbital-command planetary-fortress hatchery lair hive nexus))
                                     (real? (hash-ref eb 'x #f)) (real? (hash-ref eb 'y #f))
                                     (fl<= (fast-dist2d fux-o fuy-o
                                                        (exact->inexact (hash-ref eb 'x 9999.0))
                                                        (exact->inexact (hash-ref eb 'y 9999.0)))
                                           26.0)))
               eb))
           (define (oracle-flank-around-aa tx0 ty0)
             (if (= o-light-aa-cnt 0)
                 (values (safe-coord tx0 ux) (safe-coord ty0 uy) #f)
                 (let* ([acx (fl/ o-aa-sx (exact->inexact o-light-aa-cnt))]
                        [acy (fl/ o-aa-sy (exact->inexact o-light-aa-cnt))]
                        [vx (fl- tx0 fux-o)]
                        [vy (fl- ty0 fuy-o)]
                        [vlen2 (fl+ (fl* vx vx) (fl* vy vy))]
                        [vlen (flmax 0.1 (flsqrt vlen2))]
                        [px (fl- acx fux-o)]
                        [py (fl- acy fuy-o)]
                        [t (fl/ (fl+ (fl* px vx) (fl* py vy)) (flmax 0.01 vlen2))]
                        [cx (fl+ fux-o (fl* t vx))]
                        [cy (fl+ fuy-o (fl* t vy))]
                        [perp-d (fast-dist2d acx acy cx cy)]
                        [aa-blocking? (and (fl> vlen 4.0)
                                           (fl>= t -0.05)
                                           (fl<= t 0.95)
                                           (fl<= perp-d 6.2))])
                   (if (not aa-blocking?)
                       (values (safe-coord tx0 ux) (safe-coord ty0 uy) #f)
                       (let* ([fx-hat (fl/ vx vlen)]
                              [fy-hat (fl/ vy vlen)]
                              [nx (fl/ (fl- vy) vlen)]
                              [ny (fl/ vx vlen)]
                              ;; Pick the `+7.0t` perpendicular side (outside Marine `5.0t` range!)
                              ;; wrapping toward the TownHall mineral-line backside (away from Marines).
                              [th-ref-x (if o-any-th-near (exact->inexact (hash-ref o-any-th-near 'x tx0)) tx0)]
                              [th-ref-y (if o-any-th-near (exact->inexact (hash-ref o-any-th-near 'y ty0)) ty0)]
                              [th-dot (fl+ (fl* (fl- th-ref-x acx) nx) (fl* (fl- th-ref-y acy) ny))]
                              [side-dot (fl+ (fl* (fl- fux-o acx) nx) (fl* (fl- fuy-o acy) ny))]
                              [s (cond [(fl> th-dot 0.35) 7.0]
                                       [(fl< th-dot -0.35) -7.0]
                                       [(fl> side-dot 0.25) 7.0]
                                       [(fl< side-dot -0.25) -7.0]
                                       [else 7.0])]
                              [fwd-step (flmin 5.5 (flmax 0.0 (fl- (fast-dist2d acx acy tx0 ty0) 0.2)))])
                         (values (safe-coord (fl+ acx (fl+ (fl* fwd-step fx-hat) (fl* s nx))) tx0)
                                 (safe-coord (fl+ acy (fl+ (fl* fwd-step fy-hat) (fl* s ny))) ty0)
                                 #t))))))
           (define o-fog-th-near
             (and live-obs?
                  o-raid-safe?
                  (< (length o-workers) 4)
                  (<= (length combat-units) 4)
                  o-any-th-near
                  (fl<= (fast-dist2d fux-o fuy-o
                                     (exact->inexact (hash-ref o-any-th-near 'x 9999.0))
                                     (exact->inexact (hash-ref o-any-th-near 'y 9999.0)))
                        22.0)
                  o-any-th-near))
           (define o-fog-tx (if o-fog-th-near (exact->inexact (hash-ref o-fog-th-near 'x p5-ex0)) p5-ex0))
           (define o-fog-ty (if o-fog-th-near (exact->inexact (hash-ref o-fog-th-near 'y p5-ey0)) p5-ey0))
           (define o-fog-d (fast-dist2d fux-o fuy-o o-fog-tx o-fog-ty))
           (cond
             [(and o-raid-safe? (pair? o-workers) oracle-beam-on?)
              (define best-ow
                (argmin (lambda (ew)
                          (define d (fast-dist2d fux-o fuy-o
                                                 (exact->inexact (hash-ref ew 'x ux))
                                                 (exact->inexact (hash-ref ew 'y uy))))
                          (fl+ (fl* 0.35 (exact->inexact (unit-total-hp-and-shield ew))) d))
                        o-workers))
              (define bwx (exact->inexact (hash-ref best-ow 'x ux)))
              (define bwy (exact->inexact (hash-ref best-ow 'y uy)))
              (define d-ow (fast-dist2d fux-o fuy-o bwx bwy))
              ;; L49-W1 + L49-W2: Flank laterally outside Marine `5.0t` range while `d-ow > 5.5`
              ;; and light AA sits strictly closer to the Oracle than the workers do; once past/near
              ;; workers, IMMEDIATELY shred via `(attack-unit ...)`!
              (define aa-between-closer?
                (and (>= o-light-aa-cnt 1)
                     (fl> d-ow 5.5)
                     (fl< (fast-dist2d fux-o fuy-o
                                       (fl/ o-aa-sx (exact->inexact o-light-aa-cnt))
                                       (fl/ o-aa-sy (exact->inexact o-light-aa-cnt)))
                          d-ow)))
              (define-values (fx-wp fy-wp needs-flank?)
                (if aa-between-closer?
                    (oracle-flank-around-aa bwx bwy)
                    (values bwx bwy #f)))
              (set-add! wave3-handled-tags uid)
              (if needs-flank?
                  (l34-emit-preserved! ctx (list 'move uid fx-wp fy-wp))
                  (l34-emit-preserved! ctx (list 'attack-unit uid (hash-ref best-ow 'id eid))))]
             [(and o-raid-safe?
                   (>= (length o-workers) 4)
                   (fl>= o-en 35.0)
                   (fl>= o-sh (if (or (>= (length o-workers) 8) (> o-light-aa-cnt 0)) 15.0 25.0)))
              (define best-ow
                (argmin (lambda (ew)
                          (fast-dist2d fux-o fuy-o
                                       (exact->inexact (hash-ref ew 'x ux))
                                       (exact->inexact (hash-ref ew 'y uy))))
                        o-workers))
              (define bwx (exact->inexact (hash-ref best-ow 'x ux)))
              (define bwy (exact->inexact (hash-ref best-ow 'y uy)))
              (define-values (ox-wp oy-wp _flk?) (oracle-flank-around-aa bwx bwy))
              (set-add! wave3-handled-tags uid)
              (l34-emit-preserved! ctx (list 'move uid ox-wp oy-wp))]
             [(and live-obs?
                   o-raid-safe?
                   (< (length o-workers) 4)
                   (<= (length combat-units) 4)
                   (or oracle-beam-on? (and (fl>= o-en 25.0) (fl>= o-sh 25.0)))
                   (fl<= o-fog-d 24.0))
              (define-values (o-back-tx o-back-ty) (l34-th-backside-fog-xy ctx fux-o fuy-o o-fog-tx o-fog-ty 6.2))
              (define-values (ox-wp oy-wp _flk?) (oracle-flank-around-aa o-back-tx o-back-ty))
              (set-add! wave3-handled-tags uid)
              (l34-emit-preserved! ctx (list 'move uid ox-wp oy-wp))]
             [oracle-beam-on?
              (l34-emit-engage-or-rally! ctx uid ux uy ex ey eid nearest-enemy-tank zergling-hold-off-pf-siege? tank-supporting-vs-static? unit-should-engage-target? u ut can-hit-target? edist2 target-enemy)]
             [(fl< edist2 72.25)
              (let-values ([(kx ky) (compute-kite-vector ux uy ex ey 3.0)])
                (l34-emit! ctx (list 'kite uid (l34-quantize-cell-2.5 ctx kx ux) (l34-quantize-cell-2.5 ctx ky uy))))]
             [(and fog-only-suppressed? (not under-tactics-base-attack?))
              ;; W15-P0-2-rt: Under fog-only suppression, skip rear-leash so Phase-6
              ;; `harass-workers` (`MOVE`, never `ATTACK`) lands cleanly on the wire!
              (void)]
             [else
              (l34-emit-caster-rear-leash! ctx uid ux uy)])]
          [(raven)
           ;; L46-P0-1b + L50-W3-2 (`d10` Raven Casting & Safety):
           ;; 1. NEVER overwrite an active `pro-spellcaster-micro` cast (`interference-matrix` 3747,
           ;;    `anti-armor-missile` 3753, `auto-turret` 1764/349) or `wave3-handled-tags` entry!
           ;; 2. Kite away from enemy AA (`<= 8.0t`) whenever Raven HP `< 0.75` (was `< 0.35`!).
           ;; 3. Whenever Raven has `< 50` energy (no castable spell) AND zero live enemy cloaked/
           ;;    burrowed threats require detection, retreat Raven safely outside enemy AA
           ;;    (`>= 9.5t` away / behind friendly army) instead of hovering `2.2t` behind Banshees
           ;;    taking Stalker fire!
           ;; 4. Otherwise (either cloaked/burrowed enemies need detection OR Raven has `>= 50` energy
           ;;    while healthy `>= 0.75` HP), tether behind our Viking/air centroid so Raven's `11.0t`
           ;;    detection illuminates Observers cleanly.
           (define r-ab-id (hash-ref u 'order-ability-id 0))
           (unless (or (set-member? wave3-handled-tags uid)
                       (and (exact-integer? r-ab-id)
                            (memv r-ab-id '(3747 3753 1764 349))))
             (define r-hp-rat (/ (exact->inexact (unit-total-hp-and-shield u))
                                 (max 1.0 (exact->inexact (hash-ref u 'max-hp 140.0)))))
             (define r-en (exact->inexact (hash-ref u 'energy 0.0)))
             (define fux-r (exact->inexact ux))
             (define fuy-r (exact->inexact uy))
             (define-values (near-aa-x near-aa-y near-aa-d any-enemy-cloak-or-burrow?)
               (let-values ([(ux-aa uy-aa ud-aa clk?)
                             (for/fold ([bx #f] [by #f] [bd +inf.0] [clk? #f])
                                       ([e (in-list enemy-units)]
                                        #:when (and (hash? e)
                                                    (not (p5-snapshot-entity? e))
                                                    (real? (hash-ref e 'x #f))
                                                    (real? (hash-ref e 'y #f))))
                               (define esym (fast-canonical-unit-sym (unit-type-sym e)))
                               (define cv (hash-ref e 'cloak #f))
                               (define e-clk?
                                 (or clk?
                                     (eqv? cv 1) (eqv? cv 2)
                                     (eq? cv 'cloaked) (eq? cv 'cloaked-detected)
                                     (eq? (hash-ref e 'cloaked #f) #t)
                                     (eq? (hash-ref e 'burrowed #f) #t)
                                     (and (memq esym '(observer observer-siege-mode dark-templar banshee ghost
                                                       widow-mine widow-mine-burrowed
                                                       lurker lurker-mp lurker-burrowed lurker-mp-burrowed
                                                       roach-burrowed infestor-burrowed swarm-host-burrowed
                                                       zergling-burrowed baneling-burrowed hydralisk-burrowed
                                                       ultralisk-burrowed queen-burrowed))
                                          #t)))
                               (if (fast-can-attack-air? esym)
                                   (let* ([ex0 (exact->inexact (hash-ref e 'x 9999.0))]
                                          [ey0 (exact->inexact (hash-ref e 'y 9999.0))]
                                          [d (fast-dist2d fux-r fuy-r ex0 ey0)])
                                     (if (fl< d bd)
                                         (values ex0 ey0 d e-clk?)
                                         (values bx by bd e-clk?)))
                                   (values bx by bd e-clk?)))])
                 (for/fold ([bx ux-aa] [by uy-aa] [bd ud-aa] [clk? clk?])
                           ([eb (in-list (or (combat-micro-ctx-enemy-bldgs ctx) '()))]
                            #:when (and (hash? eb)
                                        (not (p5-snapshot-entity? eb))
                                        (real? (hash-ref eb 'x #f))
                                        (real? (hash-ref eb 'y #f))))
                   (define ebsym (fast-canonical-structure-sym (unit-type-sym eb)))
                   (if (memq ebsym '(missile-turret photon-cannon spore-crawler bunker))
                       (let* ([ebx (exact->inexact (hash-ref eb 'x 9999.0))]
                              [eby (exact->inexact (hash-ref eb 'y 9999.0))]
                              [d (fast-dist2d fux-r fuy-r ebx eby)])
                         (if (fl< d bd)
                             (values ebx eby d clk?)
                             (values bx by bd clk?)))
                       (values bx by bd clk?)))))
             (define-values (vsx vsy vcnt asx asy acnt)
               (for/fold ([vx 0.0] [vy 0.0] [vc 0] [ax 0.0] [ay 0.0] [ac 0])
                         ([au (in-list combat-units)]
                          #:when (and (hash? au)
                                      (not (eqv? (hash-ref au 'id -1) uid))
                                      (real? (hash-ref au 'x #f)) (real? (hash-ref au 'y #f))))
                 (define aut (fast-canonical-unit-sym (unit-type-sym au)))
                 (define aux (exact->inexact (hash-ref au 'x ux)))
                 (define auy (exact->inexact (hash-ref au 'y uy)))
                 (cond
                   [(memq aut '(viking viking-fighter))
                    (values (fl+ vx aux) (fl+ vy auy) (add1 vc) (fl+ ax aux) (fl+ ay auy) (add1 ac))]
                   [(memq aut '(banshee battlecruiser liberator liberator-ag))
                    (values vx vy vc (fl+ ax aux) (fl+ ay auy) (add1 ac))]
                   [else (values vx vy vc ax ay ac)])))
             (define has-vikings? (> vcnt 0))
             (define has-air-squad? (> acnt 0))
             (define no-spell-no-det? (and (fl< r-en 50.0) (not any-enemy-cloak-or-burrow?)))
             (cond
               ;; Priority 1: Injured Raven (`HP < 0.75`) inside enemy AA (`<= 8.0t`) -> kite away!
               [(and (fl< r-hp-rat 0.75) near-aa-x (fl<= near-aa-d 8.0))
                (let-values ([(kx ky) (compute-kite-vector ux uy near-aa-x near-aa-y 4.5)])
                  (set-add! wave3-handled-tags uid)
                  (l34-emit-preserved! ctx (list 'kite uid (safe-coord kx ux) (safe-coord ky uy))))]
               ;; Priority 2: Low-energy (`< 50`) Raven with ZERO cloaked/burrowed threats needing
               ;; detection -> retreat safely outside enemy AA (`>= 9.5t` standoff)!
               [(and no-spell-no-det? near-aa-x (fl< near-aa-d 9.5))
                (define adx (fl- fux-r near-aa-x))
                (define ady (fl- fuy-r near-aa-y))
                (define ad (flmax 0.1 (flsqrt (fl+ (fl* adx adx) (fl* ady ady)))))
                (define anx (fl/ adx ad))
                (define any (fl/ ady ad))
                (define hdx (fl- fbase-x fux-r))
                (define hdy (fl- fbase-y fuy-r))
                (define hd (flmax 1.0 (flsqrt (fl+ (fl* hdx hdx) (fl* hdy hdy)))))
                (define hnx (fl/ hdx hd))
                (define hny (fl/ hdy hd))
                (define blend-home? (fl> (fl+ (fl* anx hnx) (fl* any hny)) -0.2))
                (define bx (if blend-home? (fl+ (fl* 0.75 anx) (fl* 0.25 hnx)) anx))
                (define by (if blend-home? (fl+ (fl* 0.75 any) (fl* 0.25 hny)) any))
                (define bd (flmax 0.1 (flsqrt (fl+ (fl* bx bx) (fl* by by)))))
                (define step (flmax 4.0 (fl- 10.5 near-aa-d)))
                (define ret-x (safe-coord (fl+ fux-r (fl* step (fl/ bx bd))) fbase-x))
                (define ret-y (safe-coord (fl+ fuy-r (fl* step (fl/ by bd))) fbase-y))
                (set-add! wave3-handled-tags uid)
                (l34-emit-preserved! ctx (list 'kite uid ret-x ret-y))]
               ;; Priority 3: Low-energy (`< 50`) Raven with ZERO cloak threats already `>= 9.5t`
               ;; outside enemy AA -> hold safe rear behind army (never walk back inside `< 9.5t` AA!).
               [no-spell-no-det?
                (define-values (rlx3 rly3)
                  (if p5-pos-ctx
                      (compute-caster-rear-leash-pt p5-pos-ctx u #:rear-dist 2.8)
                      (values #f #f)))
                (cond
                  [(and rlx3 rly3
                        (or (not near-aa-x)
                            (fl>= (fast-dist2d rlx3 rly3 near-aa-x near-aa-y) 9.5)))
                   (l34-emit-preserved! ctx (list 'move uid (safe-coord rlx3 ux) (safe-coord rly3 uy)))]
                  [(or (not near-aa-x)
                       (fl>= (fast-dist2d fcaster-leash-x fcaster-leash-y near-aa-x near-aa-y) 9.5))
                   (l34-emit-caster-rear-leash! ctx uid ux uy)])]
               ;; Priority 4: Active detector OR spell-ready healthy Raven -> tether behind air squad!
               [(or has-vikings? has-air-squad?)
                (define anchor-x (if has-vikings? (fl/ vsx (exact->inexact vcnt)) (fl/ asx (exact->inexact acnt))))
                (define anchor-y (if has-vikings? (fl/ vsy (exact->inexact vcnt)) (fl/ asy (exact->inexact acnt))))
                (define ref-ex (or near-aa-x (exact->inexact ex)))
                (define ref-ey (or near-aa-y (exact->inexact ey)))
                (define bdx (fl- anchor-x ref-ex))
                (define bdy (fl- anchor-y ref-ey))
                (define bd (flmax 0.1 (flsqrt (fl+ (fl* bdx bdx) (fl* bdy bdy)))))
                (define rear-off (if has-vikings? 2.2 3.5))
                (define tether-x (safe-coord (fl+ anchor-x (fl* rear-off (fl/ bdx bd))) anchor-x))
                (define tether-y (safe-coord (fl+ anchor-y (fl* rear-off (fl/ bdy bd))) anchor-y))
                (set-add! wave3-handled-tags uid)
                (when (fl> (fast-dist2d fux-r fuy-r tether-x tether-y) 1.2)
                  (l34-emit-preserved! ctx (list 'move uid tether-x tether-y)))]
               [else
                (define-values (rlx rly)
                  (if p5-pos-ctx
                      (compute-caster-rear-leash-pt p5-pos-ctx u #:rear-dist 2.6)
                      (values #f #f)))
                (if (and rlx rly)
                    (l34-emit-preserved! ctx (list 'move uid (safe-coord rlx ux) (safe-coord rly uy)))
                    (l34-emit-caster-rear-leash! ctx uid ux uy))]))]
          [(dark-templar)
           ;; L49-W1 (Cloaked DT Detector-Snipe Staging): When non-Blink DTs are paired with `>= 2`
           ;; living ranged/air anti-detector allies (`stalker`/`phoenix`/`viking`/`corruptor`/etc.)
           ;; and live enemy detectors exist within `<= 18.0t` guarded by `>= 3` enemy combat units,
           ;; stage safely outside `12.2t` of the nearest live enemy detector (`11.0t` detection aura)
           ;; while allies snipe the detectors FIRST -- then sweep 100% undetected once detectors die!
           (define fux-dt (exact->inexact ux))
           (define fuy-dt (exact->inexact uy))
           (define dt-has-blink? (shadow-stride-researched? (combat-micro-ctx-researched-upgs ctx)))
           (define live-enemy-dets
             (append
              (for/list ([e (in-list enemy-units)]
                         #:when (and (hash? e) (not (p5-snapshot-entity? e))
                                     (memq (fast-canonical-unit-sym (unit-type-sym e))
                                           '(observer observer-siege-mode overseer overseer-siege-mode raven))
                                     (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f))
                                     (fl<= (fast-dist2d fux-dt fuy-dt
                                                        (exact->inexact (hash-ref e 'x 9999.0))
                                                        (exact->inexact (hash-ref e 'y 9999.0)))
                                           18.0)))
                e)
              (for/list ([eb (in-list (combat-micro-ctx-enemy-bldgs ctx))]
                         #:when (and (hash? eb) (not (p5-snapshot-entity? eb))
                                     (memq (fast-canonical-structure-sym (unit-type-sym eb))
                                           '(missile-turret photon-cannon spore-crawler))
                                     (real? (hash-ref eb 'x #f)) (real? (hash-ref eb 'y #f))
                                     (fl<= (fast-dist2d fux-dt fuy-dt
                                                        (exact->inexact (hash-ref eb 'x 9999.0))
                                                        (exact->inexact (hash-ref eb 'y 9999.0)))
                                           18.0)))
                eb)))
           (define any-air-det?
             (ormap (lambda (d)
                      (memq (fast-canonical-unit-sym (unit-type-sym d))
                            '(observer observer-siege-mode overseer overseer-siege-mode raven)))
                    live-enemy-dets))
           (define anti-det-allies-cnt
             (if (null? live-enemy-dets)
                 0
                 (count (lambda (au)
                          (and (hash? au)
                               (let ([aut (fast-canonical-unit-sym (unit-type-sym au))])
                                 (and (not (eq? aut 'dark-templar))
                                      (if any-air-det?
                                          (fast-can-attack-air? aut)
                                          (and (fast-can-attack-ground? aut)
                                               (let ([st (fast-unit-combat-stats aut)])
                                                 (and (hash? st) (>= (hash-ref st 'ground-range 0.0) 4.0)))))))))
                        combat-units)))
           (define enemy-guard-cnt
             (if (null? live-enemy-dets)
                 0
                 (count (lambda (e)
                          (and (hash? e) (not (p5-snapshot-entity? e)) (combat-unit-record? e)
                               (not (memq (fast-canonical-unit-sym (unit-type-sym e))
                                          '(observer observer-siege-mode overseer overseer-siege-mode raven
                                            missile-turret photon-cannon spore-crawler)))
                               (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f))
                               (fl<= (fast-dist2d fux-dt fuy-dt
                                                  (exact->inexact (hash-ref e 'x 9999.0))
                                                  (exact->inexact (hash-ref e 'y 9999.0)))
                                     16.0)))
                        enemy-units)))
           (define near-det-for-dt
             (and (pair? live-enemy-dets)
                  (argmin (lambda (d)
                            (fast-dist2d fux-dt fuy-dt
                                         (exact->inexact (hash-ref d 'x ex))
                                         (exact->inexact (hash-ref d 'y ey))))
                          live-enemy-dets)))
           (define dt-near-det-mobile?
             (and (hash? near-det-for-dt)
                  (memq (fast-canonical-unit-sym (unit-type-sym near-det-for-dt))
                        '(observer observer-siege-mode overseer overseer-siege-mode raven))))
           (cond
             [(and (not dt-has-blink?)
                   near-det-for-dt
                   (>= anti-det-allies-cnt 2)
                   (>= enemy-guard-cnt (if dt-near-det-mobile? 2 3)))
              (define dtx (exact->inexact (hash-ref near-det-for-dt 'x ex)))
              (define dty (exact->inexact (hash-ref near-det-for-dt 'y ey)))
              (define d-det (fast-dist2d fux-dt fuy-dt dtx dty))
              (define dt-trig-r (if dt-near-det-mobile? 16.5 12.2))
              (define dt-stage-r (if dt-near-det-mobile? 18.0 12.6))
              (set-add! wave3-handled-tags uid)
              (when (fl< d-det dt-trig-r)
                (define vx (fl- fux-dt dtx))
                (define vy (fl- fuy-dt dty))
                (define vl (flmax 0.1 (flsqrt (fl+ (fl* vx vx) (fl* vy vy)))))
                (define stg-x (safe-coord (fl+ dtx (fl* dt-stage-r (fl/ vx vl))) ux))
                (define stg-y (safe-coord (fl+ dty (fl* dt-stage-r (fl/ vy vl))) uy))
                (l34-emit-preserved! ctx (list 'move uid stg-x stg-y)))]
             [else
              (l34-emit-engage-or-rally! ctx uid ux uy ex ey eid nearest-enemy-tank zergling-hold-off-pf-siege? tank-supporting-vs-static? unit-should-engage-target? u ut can-hit-target? edist2 target-enemy)])]
          [(void-ray voidray)
           ;; W12-P0-4-rt (`w12-tac-4`): Activate Prismatic Alignment (`2393`, off-GCD, 960f CD)
           ;; when engaging an Armored enemy within 8.5t (+50% DPS vs Armored; never vs Light!).
           (define vr-buffs (hash-ref u 'buffs '()))
           (define vr-aligned?
             (and (list? vr-buffs)
                  (for/or ([b (in-list vr-buffs)])
                    (or (eqv? b 136)
                        (eq? b 'prismatic-alignment)
                        (eq? b 'void-ray-swarm-damage-boost)))))
           (define vr-armored-tgt?
             (and can-hit-target?
                  (fl<= edist2 72.25)
                  (or (not (zero? (bitwise-and (unit-attribute-mask (fast-canonical-unit-sym etype))
                                               SC2-UNIT-ATTR-ARMORED)))
                      (for/or ([eu (in-list engagement-enemies)])
                        (and (hash? eu)
                             (not (zero? (bitwise-and (unit-attribute-mask (fast-canonical-unit-sym (unit-type-sym eu)))
                                                      SC2-UNIT-ATTR-ARMORED)))
                             (l34-within-r2? ux uy (hash-ref eu 'x 9999.0) (hash-ref eu 'y 9999.0) 72.25 8.5))))))
           (when (and vr-armored-tgt?
                      (not vr-aligned?)
                      ((combat-micro-ctx-allow-action?! ctx)
                                                 (list 'prismatic-alignment uid)
                                                 frame
                                                 960))
             (l34-emit-preserved! ctx (list 'cast-spell uid 'prismatic-alignment)))
           (l34-emit-engage-or-rally! ctx uid ux uy ex ey eid nearest-enemy-tank zergling-hold-off-pf-siege? tank-supporting-vs-static? unit-should-engage-target? u ut can-hit-target? edist2 target-enemy)]
          [(reaper)
           ;; Prioritize KD8 Charge (`2588`, 5t cast range, 314f CD), kite melee/pursuers on weapon cooldown,
           ;; and push behind visible enemy TownHalls into fogged mineral arcs when guards are cleared!
           (define fux-rp (exact->inexact ux))
           (define fuy-rp (exact->inexact uy))
           (define rp-wcd (let ([w (hash-ref u 'weapon-cooldown (hash-ref u 'weapon_cooldown 0.0))])
                            (if (real? w) (exact->inexact w) 0.0)))
           (define-values (kd8-tgt kd8-d nearest-gnd-pursuer pursuer-d rp-wcnt rp-gcnt)
             (for/fold ([kt #f] [kd 5.51] [pt #f] [pd 4.21] [wc 0] [gc 0])
                       ([e (in-list enemy-units)]
                        #:when (and (hash? e) (not (p5-snapshot-entity? e))
                                    (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f))))
               (define ec (fast-canonical-unit-sym (unit-type-sym e)))
               (define e-fly? (or (eq? (hash-ref e 'flying #f) #t) (eq? (hash-ref e 'flying? #f) #t)
                                  (eq? (hash-ref e 'is-flying #f) #t) (fast-unit-is-flying-sym? ec)))
               (define e-struct?
                 (or (hash-ref e 'structure? #f)
                     (not (zero? (bitwise-and (unit-attribute-mask ec) SC2-UNIT-ATTR-STRUCTURE)))))
               (define d (fast-dist2d fux-rp fuy-rp (exact->inexact (hash-ref e 'x 9999.0)) (exact->inexact (hash-ref e 'y 9999.0))))
               (define is-w? (and (memq ec '(scv probe drone mule)) #t))
               (define is-c? (and (not is-w?) (not e-struct?) (combat-unit-record? e)))
               (values (if (and (not e-fly?) (not e-struct?) (fl< d kd)) e kt)
                       (if (and (not e-fly?) (not e-struct?) (fl< d kd)) d kd)
                       (if (and is-c? (not e-fly?) (fl< d pd)) e pt)
                       (if (and is-c? (not e-fly?) (fl< d pd)) d pd)
                       (if (and is-w? (fl<= d 14.0)) (add1 wc) wc)
                       (if (and is-c? (fl<= d 12.0)) (add1 gc) gc))))
           (define eff-kd8-tgt
             (or kd8-tgt
                 (and (hash? target-enemy) (fl<= edist2 25.0)
                      (not (or (eq? (hash-ref target-enemy 'flying #f) #t) (eq? (hash-ref target-enemy 'flying? #f) #t)
                               (eq? (hash-ref target-enemy 'is-flying #f) #t) (fast-unit-is-flying-sym? etype)
                               (hash-ref target-enemy 'structure? #f)))
                      target-enemy)))
           (define rp-fog-th (and live-obs? (< rp-wcnt 4) (<= rp-gcnt 2) (<= (length combat-units) 6)
                                  (l34-nearest-enemy-th ctx fux-rp fuy-rp 22.0)))
           (cond
             [(and eff-kd8-tgt
                   ((combat-micro-ctx-allow-action?! ctx) (list 'kd8-charge uid) frame 314))
              (define kex (exact->inexact (hash-ref eff-kd8-tgt 'x ex)))
              (define key (exact->inexact (hash-ref eff-kd8-tgt 'y ey)))
              (define vx (fl- kex fux-rp)) (define vy (fl- key fuy-rp))
              (define vl (flmax 0.1 (flsqrt (fl+ (fl* vx vx) (fl* vy vy)))))
              (define throw-r (flmin 4.8 (fl* 0.85 vl)))
              (define kx (safe-coord (fl+ fux-rp (fl* throw-r (fl/ vx vl))) kex))
              (define ky (safe-coord (fl+ fuy-rp (fl* throw-r (fl/ vy vl))) key))
              (set-add! wave3-handled-tags uid)
              (l34-emit-preserved! ctx (list 'cast-spell uid 'kd8-charge kx ky))]
             [(and nearest-gnd-pursuer (fl> rp-wcd 0.08))
              (define px (exact->inexact (hash-ref nearest-gnd-pursuer 'x ex)))
              (define py (exact->inexact (hash-ref nearest-gnd-pursuer 'y ey)))
              (define-values (kx ky) (compute-kite-vector fux-rp fuy-rp px py 3.2))
              (set-add! wave3-handled-tags uid)
              (l34-emit-preserved! ctx (list 'move uid (safe-coord kx ux) (safe-coord ky uy)))]
             [(and rp-fog-th (= rp-gcnt 0))
              (define-values (bx by) (l34-th-backside-fog-xy ctx fux-rp fuy-rp
                                                             (exact->inexact (hash-ref rp-fog-th 'x p5-ex0))
                                                             (exact->inexact (hash-ref rp-fog-th 'y p5-ey0)) 5.5))
              (set-add! wave3-handled-tags uid)
              (l34-emit-preserved! ctx (list 'move uid bx by))]
             [else
              (l34-emit-engage-or-rally! ctx uid ux uy ex ey eid nearest-enemy-tank zergling-hold-off-pf-siege? tank-supporting-vs-static? unit-should-engage-target? u ut can-hit-target? edist2 target-enemy)])]
          [(sentry)
           (cond
             [(and (not live-obs?)
                   (>= (hash-ref u 'energy SC2-SENTRY-FORCE-FIELD-ENERGY) SC2-SENTRY-GUARDIAN-SHIELD-ENERGY)
                   (or (not live-upgrades-tracked?) (fl<= edist2 81.0))
                   (not (memq 'guardian-shield (hash-ref u 'buffs '()))))
              ;; Guardian Shield is off-GCD instant self-aura
              (l34-emit! ctx (list 'cast-spell uid 'guardian-shield eid))
              (l34-emit-engage-or-rally! ctx uid ux uy ex ey eid nearest-enemy-tank zergling-hold-off-pf-siege? tank-supporting-vs-static? unit-should-engage-target? u ut can-hit-target? edist2 target-enemy)]
             [(and (not live-obs?)
                   (>= (hash-ref u 'energy SC2-SENTRY-FORCE-FIELD-ENERGY) SC2-SENTRY-FORCE-FIELD-ENERGY)
                   (or (not live-upgrades-tracked?) (fl<= edist2 81.0)))
              (l34-emit! ctx (list 'cast-spell uid 'force-field
                           (safe-coord (* 0.5 (+ nat-x ex)) nat-x)
                           (safe-coord (* 0.5 (+ nat-y ey)) nat-y)))
              (l34-emit-engage-or-rally! ctx uid ux uy ex ey eid nearest-enemy-tank zergling-hold-off-pf-siege? tank-supporting-vs-static? unit-should-engage-target? u ut can-hit-target? edist2 target-enemy)]
             [else
              (define-values (slx sly)
                (if (and live-obs? p5-pos-ctx)
                    (compute-caster-rear-leash-pt p5-pos-ctx u #:rear-dist 2.5)
                    (values #f #f)))
              (if (and slx sly)
                  (l34-emit! ctx (list 'move uid (safe-coord slx ux) (safe-coord sly uy)))
                  (l34-emit-engage-or-rally! ctx uid ux uy ex ey eid nearest-enemy-tank zergling-hold-off-pf-siege? tank-supporting-vs-static? unit-should-engage-target? u ut can-hit-target? edist2 target-enemy))])]
          [(medivac)
           ;; Tether unloaded Medivacs strictly 3.0-4.5t behind our Bio centroid
           ;; (never drifting forward over enemy Stalkers/AA!), with direct Bio-centroid
           ;; fallback even when `p5-pos-ctx` is unavailable!
           (when (and live-obs? (not (unit-medivac-loaded? u)))
             (define fux-mv (exact->inexact ux))
             (define fuy-mv (exact->inexact uy))
             (define mv-aa-near?
               (for/or ([e (in-list enemy-units)])
                 (and (hash? e)
                      (not (p5-snapshot-entity? e))
                      (fast-can-attack-air? (fast-canonical-unit-sym (unit-type-sym e)))
                      (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f))
                      (fl<= (fast-dist2d fux-mv fuy-mv
                                         (exact->inexact (hash-ref e 'x 9999.0))
                                         (exact->inexact (hash-ref e 'y 9999.0)))
                            8.5))))
             (define mv-rear-dist (if mv-aa-near? 4.2 3.8))
             (define-values (mlx mly)
               (if p5-pos-ctx
                   (compute-caster-rear-leash-pt p5-pos-ctx u #:rear-dist mv-rear-dist)
                   (let-values ([(bc bsx bsy)
                                 (for/fold ([c 0] [sx 0.0] [sy 0.0]) ([a (in-list combat-units)])
                                   (if (and (hash? a)
                                            (memq (fast-canonical-unit-sym (unit-type-sym a))
                                                  '(marine marauder ghost reaper hellbat))
                                            (real? (hash-ref a 'x #f)) (real? (hash-ref a 'y #f))
                                            (fl<= (fast-dist2d fux-mv fuy-mv
                                                               (exact->inexact (hash-ref a 'x 9999.0))
                                                               (exact->inexact (hash-ref a 'y 9999.0)))
                                                  18.0))
                                       (values (add1 c)
                                               (fl+ sx (exact->inexact (hash-ref a 'x 0.0)))
                                               (fl+ sy (exact->inexact (hash-ref a 'y 0.0))))
                                       (values c sx sy)))])
                     (if (>= bc 2)
                         (let* ([bcx (fl/ bsx (exact->inexact bc))]
                                [bcy (fl/ bsy (exact->inexact bc))]
                                [dx (fl- (exact->inexact ex) bcx)]
                                [dy (fl- (exact->inexact ey) bcy)]
                                [dn (flmax 0.1 (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))]
                                [fux (fl/ dx dn)]
                                [fuy (fl/ dy dn)]
                                [proj (fl+ (fl* (fl- fux-mv bcx) fux) (fl* (fl- fuy-mv bcy) fuy))]
                                [tx (fl- bcx (fl* mv-rear-dist fux))]
                                [ty (fl- bcy (fl* mv-rear-dist fuy))])
                           (if (or (fl> proj -2.5) (fl> (fast-dist2d fux-mv fuy-mv tx ty) 2.2))
                               (values tx ty)
                               (values #f #f)))
                         (values #f #f)))))
             (when (and mlx mly)
               (l34-emit-preserved! ctx (list 'move uid (safe-coord mlx ux) (safe-coord mly uy)))))]
          [(stalker)
           (define fux-st (exact->inexact ux))
           (define fuy-st (exact->inexact uy))
           (define st-sh (exact->inexact (hash-ref u 'shields (hash-ref u 'shield 80.0))))
           (define st-ehp (exact->inexact (unit-total-hp-and-shield u)))
           (define st-hull (max 0.0 (- st-ehp st-sh)))
           (define st-d-tgt (fast-dist2d fux-st fuy-st (exact->inexact ex) (exact->inexact ey)))
           (define st-blink-hv-active?
             (and used-peel-tgt?
                  eid
                  p5-blink-hv-focus-ht
                  (let ([bf-rec (hash-ref p5-blink-hv-focus-ht uid #f)])
                    (and (pair? bf-rec) (<= frame (cdr bf-rec))))
                  (> st-ehp 45.0)))
           (define st-injured?
             (or (< st-sh 25.0)
                 (< st-hull 44.0)
                 (< (hash-ref u 'hp 100) SC2-STALKER-BLINK-HP-THRESH)))
           (define st-blink-on-cd?
             (and (l34-has-upgrade? ctx 'blink)
                  (let ([sc-rt (combat-micro-ctx-spell-claims-rt ctx)]
                        [cd-tbl (combat-micro-ctx-cd-table ctx)])
                    (or (and sc-rt
                             (< frame (hash-ref (spell-claims-stalker-blink-ready-frame sc-rt) uid -10000)))
                        (and (hash? cd-tbl)
                             (let ([lf (hash-ref cd-tbl (list 'stalker-blink uid) #f)])
                               (and (exact-integer? lf) (< (- frame lf) 157))))))))
           ;; Once defensive Blink-back drops aggro (healthy ally closer to enemy OR safely > 6.5t),
           ;; immediately re-engage back into 6.0t firing range instead of idling 8t off-screen!
           (define st-aggro-dropped-reengage?
             (and live-obs?
                  st-blink-on-cd?
                  can-hit-target?
                  eid
                  (fl> st-d-tgt 5.8)
                  (fl<= st-d-tgt 16.0)
                  (or (fl> st-d-tgt 6.5)
                      (for/or ([au (in-list combat-units)])
                        (and (hash? au)
                             (not (eqv? (hash-ref au 'id -1) uid))
                             (real? (hash-ref au 'x #f)) (real? (hash-ref au 'y #f))
                             (let ([ash (exact->inexact (hash-ref au 'shields (hash-ref au 'shield 0.0)))]
                                   [ahp (exact->inexact (hash-ref au 'hp 80.0))])
                               (or (fl>= ash 35.0) (fl>= ahp 65.0)))
                             (fl< (fast-dist2d (exact->inexact (hash-ref au 'x 9999.0))
                                               (exact->inexact (hash-ref au 'y 9999.0))
                                               (exact->inexact ex) (exact->inexact ey))
                                  (fl- st-d-tgt 0.5)))))))
           ;; Committed Sieged-Tank focus-fire (`>= 4` Stalkers within `<= 8.5t` of any living
           ;; `siege-tank-sieged`): deterministically focus-fire ONE lowest-HP Tank at a time so
           ;; a 14-Stalker forward Blink 1-shots Tanks sequentially instead of shooting Marines!
           (define st-focus-tank-entry
             (if (not live-obs?)
                 #f
                 (let ([sc-st (combat-micro-ctx-l34-sc ctx)])
                   (cond
                     [(and (hash? sc-st) (hash-has-key? sc-st 'l93-stalker-focus-tank))
                      (hash-ref sc-st 'l93-stalker-focus-tank)]
                     [else
                      (define all-sts
                        (for/list ([au (in-list combat-units)]
                                   #:when (and (hash? au)
                                               (eq? (fast-canonical-unit-sym (unit-type-sym au)) 'stalker)
                                               (real? (hash-ref au 'x #f)) (real? (hash-ref au 'y #f))))
                          au))
                      (define live-tanks
                        (for/list ([e (in-list engagement-enemies)]
                                   #:when (and (hash? e)
                                               (not (p5-snapshot-entity? e))
                                               (eq? (unit-type-sym e) 'siege-tank-sieged)
                                               (exact-integer? (hash-ref e 'id #f))
                                               (> (hash-ref e 'id 0) 0)
                                               (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f))))
                          e))
                      (define entry
                        (if (or (< (length all-sts) 4) (null? live-tanks))
                            #f
                            (let* ([committed-cnt
                                    (for/sum ([st0 (in-list all-sts)])
                                      (define sx0 (exact->inexact (hash-ref st0 'x 9999.0)))
                                      (define sy0 (exact->inexact (hash-ref st0 'y 9999.0)))
                                      (if (for/or ([tk (in-list live-tanks)])
                                            (fl<= (fast-dist2d sx0 sy0
                                                               (exact->inexact (hash-ref tk 'x 9999.0))
                                                               (exact->inexact (hash-ref tk 'y 9999.0)))
                                                  8.5))
                                          1 0))])
                              (if (< committed-cnt 4)
                                  #f
                                  (let* ([nst (exact->inexact (length all-sts))]
                                         [scx (fl/ (for/fold ([s 0.0]) ([st0 (in-list all-sts)])
                                                     (fl+ s (exact->inexact (hash-ref st0 'x 0.0)))) nst)]
                                         [scy (fl/ (for/fold ([s 0.0]) ([st0 (in-list all-sts)])
                                                     (fl+ s (exact->inexact (hash-ref st0 'y 0.0)))) nst)]
                                         [best-tk
                                          (for/fold ([bt #f] [bhp +inf.0] [bd +inf.0] [bid 999999999999] #:result bt)
                                                    ([tk (in-list live-tanks)])
                                            (define tkx (exact->inexact (hash-ref tk 'x 9999.0)))
                                            (define tky (exact->inexact (hash-ref tk 'y 9999.0)))
                                            (define d (fast-dist2d scx scy tkx tky))
                                            (define hp (exact->inexact (unit-total-hp-and-shield tk)))
                                            (define tid (hash-ref tk 'id 0))
                                            (if (and (fl<= d 10.5)
                                                     (or (fl< hp (fl- bhp 0.5))
                                                         (and (fl<= hp (fl+ bhp 0.5))
                                                              (or (fl< d (fl- bd 0.25))
                                                                  (and (fl<= d (fl+ bd 0.25)) (< tid bid))))))
                                                (values tk hp d tid)
                                                (values bt bhp bd bid)))])
                                    (and best-tk
                                         (vector (hash-ref best-tk 'id 0)
                                                 (exact->inexact (hash-ref best-tk 'x 0.0))
                                                 (exact->inexact (hash-ref best-tk 'y 0.0)))))))))
                      (when (hash? sc-st)
                        (hash-set! sc-st 'l93-stalker-focus-tank entry))
                      entry]))))
           (define st-focus-tank-id
             (and (vector? st-focus-tank-entry)
                  (fl<= (fast-dist2d fux-st fuy-st
                                     (vector-ref st-focus-tank-entry 1)
                                     (vector-ref st-focus-tank-entry 2))
                        9.5)
                  (or (> st-ehp 45.0)
                      st-blink-on-cd?
                      (not (l34-has-upgrade? ctx 'blink)))
                  (vector-ref st-focus-tank-entry 0)))
           ;; Focus-fire healing enemy Medivacs (`<= 10.5t`) when enemy Bio is being healed
           ;; and no higher-priority siege/splash threat (`siege-tank-sieged`/`colossus`/`disruptor`/`ht`) sits close!
           (define st-healing-medivac-tgt
             (and live-obs?
                  (not st-blink-hv-active?)
                  (not st-focus-tank-id)
                  (not detector-snipe-override?)
                  (not (for/or ([e (in-list engagement-enemies)])
                         (and (hash? e)
                              (not (p5-snapshot-entity? e))
                              (memq (unit-type-sym e) '(siege-tank-sieged colossus disruptor high-templar))
                              (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f))
                              (fl<= (fast-dist2d fux-st fuy-st
                                                 (exact->inexact (hash-ref e 'x 9999.0))
                                                 (exact->inexact (hash-ref e 'y 9999.0)))
                                    10.0))))
                  (for/fold ([best #f] [best-sc +inf.0] #:result best)
                            ([e (in-list engagement-enemies)]
                             #:when (and (hash? e)
                                         (not (p5-snapshot-entity? e))
                                         (eq? (fast-canonical-unit-sym (unit-type-sym e)) 'medivac)
                                         (exact-integer? (hash-ref e 'id #f))
                                         (> (hash-ref e 'id 0) 0)
                                         (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f))))
                    (define mx (exact->inexact (hash-ref e 'x 9999.0)))
                    (define my (exact->inexact (hash-ref e 'y 9999.0)))
                    (define dm (fast-dist2d fux-st fuy-st mx my))
                    (define men (exact->inexact (hash-ref e 'energy 50.0)))
                    (define healing-order? (= (hash-ref e 'order-ability-id 0) 386))
                    (if (and (fl<= dm 10.5)
                             (not (and (eq? (hash-ref e 'over-unpathable-airspace? #f) #t) (fl> dm 7.0)))
                             (or healing-order? (fl>= men 5.0)))
                        (let-values ([(bio-near? dmg-bio?)
                                      (for/fold ([bn? #f] [db? #f]) ([eb (in-list engagement-enemies)])
                                        (if (and (hash? eb)
                                                 (not (p5-snapshot-entity? eb))
                                                 (memq (fast-canonical-unit-sym (unit-type-sym eb))
                                                       '(marine marauder ghost reaper hellbat))
                                                 (real? (hash-ref eb 'x #f)) (real? (hash-ref eb 'y #f))
                                                 (fl<= (fast-dist2d mx my
                                                                    (exact->inexact (hash-ref eb 'x 9999.0))
                                                                    (exact->inexact (hash-ref eb 'y 9999.0)))
                                                       6.5))
                                            (let ([ehp (exact->inexact (hash-ref eb 'hp 45.0))]
                                                  [emhp (exact->inexact (hash-ref eb 'max-hp (hash-ref eb 'health-max 45.0)))])
                                              (values #t (or db? (fl< ehp emhp))))
                                            (values bn? db?)))])
                          (if (or healing-order? dmg-bio? (and bio-near? (fl<= dm 9.5)))
                              (let ([sc (fl+ dm (fl+ (if dmg-bio? -4.0 0.0)
                                                     (fl* 0.02 (exact->inexact (unit-total-hp-and-shield e)))))])
                                (if (fl< sc best-sc) (values e sc) (values best best-sc)))
                              (values best best-sc)))
                        (values best best-sc)))))
           ;; Squad volley focus-fire (`>= 3` Stalkers): focus ONE lowest-EHP visible non-structure
           ;; enemy within 9.5t instead of splitting damage under attack-pos (especially vs Bio/Medivac),
           ;; and stutter-step Marines (`6.0t > 5.0t`) between shots once melee screen dies!
           (define st-raw-cd (hash-ref u 'weapon-cooldown (hash-ref u 'weapon_cooldown 0.0)))
           (define st-wcd (if (real? st-raw-cd) (exact->inexact st-raw-cd) 0.0))
           (define st-squad-ff-entry
             (if (or (not live-obs?)
                     suppress-attack?
                     st-blink-hv-active?
                     st-focus-tank-id
                     st-healing-medivac-tgt
                     detector-snipe-override?
                     used-peel-tgt?
                     (pair? p5-protoss-main-reapers))
                 #f
                 (let ([sc-st (combat-micro-ctx-l34-sc ctx)])
                   (cond
                     [(and (hash? sc-st) (hash-has-key? sc-st 'l93-stalker-squad-ff))
                      (hash-ref sc-st 'l93-stalker-squad-ff)]
                     [else
                      (define all-sts
                        (for/list ([au (in-list combat-units)]
                                   #:when (and (hash? au)
                                               (eq? (fast-canonical-unit-sym (unit-type-sym au)) 'stalker)
                                               (real? (hash-ref au 'x #f)) (real? (hash-ref au 'y #f))))
                          au))
                      (define entry
                        (if (< (length all-sts) 3)
                            #f
                            (let* ([nst (exact->inexact (length all-sts))]
                                   [scx (fl/ (for/fold ([s 0.0]) ([st0 (in-list all-sts)])
                                               (fl+ s (exact->inexact (hash-ref st0 'x 0.0)))) nst)]
                                   [scy (fl/ (for/fold ([s 0.0]) ([st0 (in-list all-sts)])
                                               (fl+ s (exact->inexact (hash-ref st0 'y 0.0)))) nst)]
                                   [st-sustain-near?
                                    (local-enemy-sustain-present? scx scy enemy-units (or (combat-micro-ctx-enemy-bldgs ctx) '()))]
                                   [best-ff
                                    (for/fold ([be #f] [bsc +inf.0] #:result be)
                                              ([e (in-list engagement-enemies)]
                                               #:when (and (hash? e)
                                                           (p5-enemy-combat-record? e)
                                                           (not (p5-snapshot-entity? e))
                                                           (not (hash-ref e 'structure? #f))
                                                           (not (eq? (hash-ref e 'hallucination #f) #t))
                                                           (let ([cv (hash-ref e 'cloak #f)])
                                                             (not (or (eqv? cv 1) (eq? cv 'cloaked))))
                                                           (exact-integer? (hash-ref e 'id #f))
                                                           (> (hash-ref e 'id 0) 0)
                                                           (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f))))
                                      (define ex0 (exact->inexact (hash-ref e 'x 9999.0)))
                                      (define ey0 (exact->inexact (hash-ref e 'y 9999.0)))
                                      (define d (fast-dist2d scx scy ex0 ey0))
                                      (if (and (fl<= d 9.5)
                                               (not (and (eq? (hash-ref e 'over-unpathable-airspace? #f) #t)
                                                         (fl> d 7.0))))
                                          (let-values ([(ehp mhp) (unit-cur-and-max-ehp e)])
                                            (let* ([dmg-b (if (fl< ehp (fl- mhp 1.0)) -40.0 0.0)]
                                                   [sustain-b
                                                    (compute-in-range-wounded-focus-bonus
                                                     scx scy 6.0 e ; physics: 6.0t Stalker weapon range
                                                     #:attacker-sym 'stalker
                                                     #:enemy-sustain-near? st-sustain-near?)]
                                                   [sc (fl- (fl+ (fl+ ehp dmg-b) (fl* 4.5 d))
                                                            (fl* 2.2 sustain-b))]) ; governor-param: 2.2x EHP-score conversion for anti-sustain focus
                                              (if (fl< sc bsc) (values e sc) (values be bsc))))
                                          (values be bsc)))])
                              (and best-ff
                                   (vector (hash-ref best-ff 'id 0)
                                           (exact->inexact (hash-ref best-ff 'x 0.0))
                                           (exact->inexact (hash-ref best-ff 'y 0.0))
                                           (fast-canonical-unit-sym (unit-type-sym best-ff)))))))
                      (when (hash? sc-st)
                        (hash-set! sc-st 'l93-stalker-squad-ff entry))
                      entry]))))
           (define st-squad-ff-id
             (and (vector? st-squad-ff-entry)
                  (fl<= (fast-dist2d fux-st fuy-st
                                     (vector-ref st-squad-ff-entry 1)
                                     (vector-ref st-squad-ff-entry 2))
                        9.5)
                  (vector-ref st-squad-ff-entry 0)))
           (define st-stutter-kite-marine?
             (and st-squad-ff-id
                  (fl>= st-wcd 0.45)
                  (not (combat-micro-ctx-enemy-within-14-of-th? ctx))
                  (not (l34-point-in-owned-territory? ctx ux uy))
                  (not (l34-friendly-melee-engaged-near? ctx ux uy 10.0))
                  (let* ([ffx (vector-ref st-squad-ff-entry 1)]
                         [ffy (vector-ref st-squad-ff-entry 2)]
                         [ffsym (vector-ref st-squad-ff-entry 3)]
                         [d-ff (fast-dist2d fux-st fuy-st ffx ffy)])
                    (and (memq ffsym '(marine zealot zergling baneling roach hellbat))
                         (fl<= d-ff 5.6)))))
           (define-values (st-cur-ehp-chk st-max-ehp-chk) (unit-cur-and-max-ehp u))
           (define st-critical-ehp?
             (fl< (fl/ st-cur-ehp-chk st-max-ehp-chk) 0.35)) ; pro-data: < 35% EHP critical survival Blink-back floor
           (define st-blink-explicit?
             (l34-stalker-blink-explicitly-researched? ctx u))
           (define st-committing-push?
             (let ([op-mode-sc (and (hash? l34-sc) (hash-ref l34-sc 'l88-op-mode #f))])
               (or (combat-micro-ctx-endgame-hunt-active? ctx)
                   (and (>= p5-supply-used 185) ; pro-data: >= 185 near-maxed supply cap breakthrough
                        (fl>= (exact->inexact local-val-ratio) 1.25)) ; pro-data: >= 1.25x local Lanchester breakthrough ratio
                   (and (not suppress-attack?)
                        (not siege-line-hold?)
                        (not l58-staging-active?)
                        (not bo-contain-active?)
                        (not bo-prepos-active?)
                        eff-wave-commit?
                        (if op-mode-sc
                            (and (memq op-mode-sc '(commit-push defend-home)) #t)
                            (not (memq p5-posture
                                       '(regroup-stage pre-arc-hold hold stage regroup contain retreat))))))))
           (define-values (st-off-blink-pt st-off-blink-tgt)
             (if (and st-blink-explicit?
                      (not st-blink-on-cd?)
                      (not st-critical-ehp?)
                      (not st-blink-hv-active?)
                      (not st-focus-tank-id)
                      (not detector-snipe-override?))
                 (compute-stalker-outranged-siege-blink-plan
                  u combat-units (if (pair? engagement-enemies) engagement-enemies enemy-units)
                  #:blink-researched? #t
                  #:blink-on-cooldown? #f
                  #:committing? st-committing-push?
                  #:owned-th-pts p5-eff-owned-th-pts
                  #:target-enemy target-enemy
                  #:pathable? (lambda (px py) (l34-wing-point-pathable? ctx px py))
                  #:map-width p5-corr-map-w
                  #:map-height p5-corr-map-h)
                 (values #f #f)))
           (cond
             ;; L49-W2 (`b07` Post-Blink Colossus/Tank Chain Commit): While post-blink HV lock is
             ;; active and Stalker has `> 45` EHP, suppress backward Zealot-kite / premature Blink-Back
             ;; and keep focus-firing the living Sieged Tank / Colossus until it dies!
             [st-blink-hv-active?
              (set-add! wave3-handled-tags uid)
              (l34-emit-preserved! ctx (list 'attack-unit uid eid))]
             ;; Committed Sieged Tank focus-fire (`>= 4` Stalkers within 8.5t of living `siege-tank-sieged`):
             ;; #1 strict focus-fire on ONE lowest-HP Tank above Marines/Medivacs!
             [st-focus-tank-id
              (set-add! wave3-handled-tags uid)
              (l34-emit-preserved! ctx (list 'attack-unit uid st-focus-tank-id))]
             ;; Generalized offensive Blink gap-close vs outranging siege/kiters (> 8.5t range at 6.2t..13.5t:
             ;; Tempest, Sieged Tank, Colossus, Liberator-AG, Brood Lord) when >= 35% EHP and committing or
             ;; defending home (<= 28t TH; >= 0.45x local/AA parity or <= 22t inner TH).
             [(and st-off-blink-pt
                   (or (not live-obs?)
                       ((combat-micro-ctx-allow-action?! ctx)
                        (list 'stalker-blink uid)
                        frame
                        157))) ; physics: 157f (7.0s) LotV Blink cooldown
              (let ([sc-rt (combat-micro-ctx-spell-claims-rt ctx)]
                    [cd-tbl (combat-micro-ctx-cd-table ctx)])
                (when sc-rt
                  (hash-set! (spell-claims-stalker-blink-ready-frame sc-rt) uid (+ frame 157))) ; physics: 157f (7.0s) LotV Blink cooldown
                (when (and (hash? cd-tbl) (not (immutable? cd-tbl)))
                  (hash-set! cd-tbl (list 'stalker-blink uid) frame))
                (when (and (hash? p5-blink-hv-focus-ht) (not (immutable? p5-blink-hv-focus-ht)) (hash? st-off-blink-tgt))
                  (define otid (hash-ref st-off-blink-tgt 'id (hash-ref st-off-blink-tgt 'tag 0)))
                  (when (and (exact-integer? otid) (> otid 0))
                    (hash-set! p5-blink-hv-focus-ht uid (cons otid (+ frame 45)))))) ; pro-data: 45f (~2.0s) post-Blink HV focus lock
              (set-add! wave3-handled-tags uid)
              (l34-emit-preserved! ctx (list 'cast-spell uid 'blink (car st-off-blink-pt) (cdr st-off-blink-pt)))]
             [(and (l34-has-upgrade? ctx 'blink)
                   (not st-blink-on-cd?)
                   st-injured?
                   (or (not live-obs?)
                       ((combat-micro-ctx-allow-action?! ctx)
                                                  (list 'stalker-blink uid)
                                                  frame
                                                  157)))
              ;; Cap defensive Blink-back to 2.5-3.8t behind our healthy back rank (never 8t off-screen!)
              (define bdx (fl- fux-st (exact->inexact ex)))
              (define bdy (fl- fuy-st (exact->inexact ey)))
              (define bdn (flmax 0.01 (flsqrt (fl+ (fl* bdx bdx) (fl* bdy bdy)))))
              (define awx (fl/ bdx bdn))
              (define awy (fl/ bdy bdn))
              (define max-back-off
                (for/fold ([mbo 0.0]) ([au (in-list combat-units)])
                  (if (and (hash? au)
                           (not (eqv? (hash-ref au 'id -1) uid))
                           (eq? (fast-canonical-unit-sym (unit-type-sym au)) 'stalker)
                           (real? (hash-ref au 'x #f)) (real? (hash-ref au 'y #f))
                           (fl>= (exact->inexact (hash-ref au 'shields (hash-ref au 'shield 0.0))) 35.0)
                           (fl<= (fast-dist2d fux-st fuy-st
                                              (exact->inexact (hash-ref au 'x 9999.0))
                                              (exact->inexact (hash-ref au 'y 9999.0)))
                                 8.0))
                      (let ([bp (fl+ (fl* (fl- (exact->inexact (hash-ref au 'x fux-st)) fux-st) awx)
                                     (fl* (fl- (exact->inexact (hash-ref au 'y fuy-st)) fuy-st) awy))])
                        (flmax mbo (flmax 0.0 (flmin 3.0 bp))))
                      mbo)))
              (define b-step (flmin 5.8 (fl+ max-back-off (if (< st-hull 36.0) 3.4 2.8))))
              (let-values ([(kx ky) (compute-kite-vector ux uy ex ey b-step)])
                (set-add! wave3-handled-tags uid)
                (l34-emit-preserved! ctx (list 'cast-spell uid 'blink (safe-coord kx ux) (safe-coord ky uy)))
                (unless live-obs?
                  (l34-emit-engage-or-rally! ctx uid ux uy ex ey eid nearest-enemy-tank zergling-hold-off-pf-siege? tank-supporting-vs-static? unit-should-engage-target? u ut can-hit-target? edist2 target-enemy)))]
             [st-healing-medivac-tgt
              (set-add! wave3-handled-tags uid)
              (l34-emit-preserved! ctx (list 'attack-unit uid (hash-ref st-healing-medivac-tgt 'id eid)))]
             [st-aggro-dropped-reengage?
              (set-add! wave3-handled-tags uid)
              (l34-emit-preserved! ctx (list 'attack-unit uid eid))]
             [st-stutter-kite-marine?
              (define-values (kx ky)
                (compute-kite-vector ux uy
                                     (vector-ref st-squad-ff-entry 1)
                                     (vector-ref st-squad-ff-entry 2)
                                     1.8))
              (set-add! wave3-handled-tags uid)
              (l34-emit-preserved! ctx (list 'kite uid (safe-coord kx ux) (safe-coord ky uy)))]
             [(and eid can-hit-target? (hash-ref p5-wounded-focus-tags uid #f))
              (set-add! wave3-handled-tags uid)
              (l34-emit-preserved! ctx (list 'attack-unit uid eid))]
             [st-squad-ff-id
              (set-add! wave3-handled-tags uid)
              (l34-emit-preserved! ctx (list 'attack-unit uid st-squad-ff-id))]
             ;; L44-P0-1a (Post-Blink HV Focus-Fire) & L44-P0-1c (`d01`/`d02` Detector Snipe):
             ;; Immediately issue preserved `(attack-unit uid eid)` after Blink-Forward onto `best-hv`
             ;; OR when paired with DTs/stealth units sniping an enemy Missile Turret / Photon Cannon / sole Pylon!
             [(and eid
                   (or used-peel-tgt?
                       (and detector-snipe-override? (fl<= edist2 256.0))))
              (l34-emit-preserved! ctx (list 'attack-unit uid eid))]
             [else
              (l34-emit-engage-or-rally! ctx uid ux uy ex ey eid nearest-enemy-tank zergling-hold-off-pf-siege? tank-supporting-vs-static? unit-should-engage-target? u ut can-hit-target? edist2 target-enemy)])]
          [(cyclone)
           ;; Cyclone Lock-On Reverse-Kite Tether (`10.5-13.5t` range inside `15.0t` Lock-On tether!):
           ;; The instant Lock-On is active or recently cast within the tether window, immediately
           ;; reverse-kite away so Cyclones outrun Stalkers/Immortals taking zero return fire!
           (define fux-cy (exact->inexact ux))
           (define fuy-cy (exact->inexact uy))
           (define sc-rt-cy (combat-micro-ctx-spell-claims-rt ctx))
           (define cd-tbl-cy (combat-micro-ctx-cd-table ctx))
           (define cy-lock-ready-f
             (if sc-rt-cy
                 (hash-ref (spell-claims-cyclone-lock-on-ready-frame sc-rt-cy) uid -10000)
                 -10000))
           (define cy-cd-last-f
             (if (hash? cd-tbl-cy) (hash-ref cd-tbl-cy (list 'cyclone-lock-on uid) -10000) -10000))
           (define cy-recent-lock-cast?
             (or (< frame cy-lock-ready-f)
                 (and (>= cy-cd-last-f 0) (< (- frame cy-cd-last-f) 196))))
           (define cy-claimed-tgt-id
             (or (let ([lt (hash-ref u 'locked-target-tag #f)])
                   (and (exact-integer? lt) (> lt 0) lt))
                 (and sc-rt-cy
                      (for/or ([c (in-list (spell-claims-unit-claims sc-rt-cy))])
                        (and (eq? (unit-claim-ability c) 'lock-on)
                             (= (unit-claim-caster-tag c) uid)
                             (> (unit-claim-expires-frame c) frame)
                             (unit-claim-target-tag c))))))
           (define (enemy-has-lockon-buff? e)
             (or (eq? (hash-ref e 'locked-on? #f) #t)
                 (let ([bfs (hash-ref e 'buffs '())])
                   (and (list? bfs)
                        (for/or ([b (in-list bfs)])
                          (or (eqv? b 116) (eq? b 'lock-on) (eq? b 'cyclone-lock-on)))))))
           (define cy-locked-enemy
             (or (and cy-claimed-tgt-id
                      (for/first ([e (in-list enemy-units)]
                                  #:when (and (hash? e)
                                              (not (p5-snapshot-entity? e))
                                              (eqv? (hash-ref e 'id -1) cy-claimed-tgt-id)
                                              (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f))
                                              (fl<= (fast-dist2d fux-cy fuy-cy
                                                                 (exact->inexact (hash-ref e 'x 9999.0))
                                                                 (exact->inexact (hash-ref e 'y 9999.0)))
                                                    15.0)))
                        e))
                 (for/fold ([best #f] [bd 15.01] #:result best) ([e (in-list enemy-units)])
                   (if (and (hash? e)
                            (not (p5-snapshot-entity? e))
                            (enemy-has-lockon-buff? e)
                            (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f)))
                       (let ([d (fast-dist2d fux-cy fuy-cy
                                             (exact->inexact (hash-ref e 'x 9999.0))
                                             (exact->inexact (hash-ref e 'y 9999.0)))])
                         (if (fl< d bd) (values e d) (values best bd)))
                       (values best bd)))
                 (and (or cy-recent-lock-cast?
                          (eq? (hash-ref u 'lock-on-active? #f) #t)
                          (= u-ab-id 2350))
                      (for/fold ([best #f] [bd 15.01] #:result best) ([e (in-list enemy-units)])
                        (if (and (hash? e)
                                 (combat-unit-record? e)
                                 (not (p5-snapshot-entity? e))
                                 (not (hash-ref e 'structure? #f))
                                 (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f)))
                            (let ([d (fast-dist2d fux-cy fuy-cy
                                                  (exact->inexact (hash-ref e 'x 9999.0))
                                                  (exact->inexact (hash-ref e 'y 9999.0)))])
                              (if (fl< d bd) (values e d) (values best bd)))
                            (values best bd))))))
           (define-values (cy-near-threat cy-near-d)
             (for/fold ([best #f] [bd +inf.0]) ([e (in-list enemy-units)])
               (if (and (hash? e)
                        (combat-unit-record? e)
                        (not (p5-snapshot-entity? e))
                        (not (hash-ref e 'structure? #f))
                        (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f)))
                   (let ([d (fast-dist2d fux-cy fuy-cy
                                         (exact->inexact (hash-ref e 'x 9999.0))
                                         (exact->inexact (hash-ref e 'y 9999.0)))])
                     (if (fl< d bd) (values e d) (values best bd)))
                   (values best bd))))
           (define cy-mw (exact->inexact (hash-ref (combat-micro-ctx-obs ctx) 'map-width 200.0)))
           (define cy-mh (exact->inexact (hash-ref (combat-micro-ctx-obs ctx) 'map-height 200.0)))
           (define cy-slide-ht
             (let ([st (combat-micro-ctx-splash-st ctx)])
               (and (hash? st) (hash-ref! st 'cyclone-slide-sign-ht make-hasheqv))))
           (define (cy-pt-ok? px py)
             (and (fl>= px 6.0) (fl<= px (fl- cy-mw 6.0))
                  (fl>= py 6.0) (fl<= py (fl- cy-mh 6.0))
                  (l34-wing-point-pathable? ctx px py)))
           (define (cy-ray-ok? vx vy step-d)
             (and (cy-pt-ok? (fl+ fux-cy (fl* (flmin 1.5 step-d) vx))
                             (fl+ fuy-cy (fl* (flmin 1.5 step-d) vy)))
                  (cy-pt-ok? (fl+ fux-cy (fl* (flmin 3.0 step-d) vx))
                             (fl+ fuy-cy (fl* (flmin 3.0 step-d) vy)))
                  (cy-pt-ok? (fl+ fux-cy (fl* step-d vx))
                             (fl+ fuy-cy (fl* step-d vy)))))
           (define (cyclone-reverse-kite-xy tx0 ty0 desired-r)
             (define dx (fl- fux-cy tx0))
             (define dy (fl- fuy-cy ty0))
             (define d (flmax 0.1 (flsqrt (fl+ (fl* dx dx) (fl* dy dy)))))
             (define ax (fl/ dx d))
             (define ay (fl/ dy d))
             (define step (flmax 3.5 (fl- desired-r d)))
             ;; Check actual map cliff/wall pathability along direct-away ray (1.5t, 3.0t, final);
             ;; if blocked by cliff/wall/border, sweep tangential slide angles +-60..135 deg with
             ;; sticky per-Cyclone turn sign toward open map center so Cyclones never corner-trap!
             (cond
               [(cy-ray-ok? ax ay step)
                (values (safe-coord (fl+ fux-cy (fl* step ax)) ux)
                        (safe-coord (fl+ fuy-cy (fl* step ay)) uy))]
               [else
                (define cx-mid (fl* 0.5 cy-mw))
                (define cy-mid (fl* 0.5 cy-mh))
                (define prev-sign (if cy-slide-ht (hash-ref cy-slide-ht uid 0) 0))
                (define cur-d-mid (fast-dist2d fux-cy fuy-cy cx-mid cy-mid))
                (define-values (best-x best-y best-sign best-sc)
                  (for/fold ([bx #f] [by #f] [bs 0] [bsc -inf.0])
                            ([ang (in-list '(1.0472 -1.0472 1.4835 -1.4835 1.9199 -1.9199 2.3562 -2.3562))])
                    (define ca (flcos ang))
                    (define sa (flsin ang))
                    (define rx (fl- (fl* ax ca) (fl* ay sa)))
                    (define ry (fl+ (fl* ax sa) (fl* ay ca)))
                    (define sgn (if (fl> ang 0.0) 1 -1))
                    (define slide-d (if (cy-ray-ok? rx ry 4.5) 4.5 (if (cy-ray-ok? rx ry 3.0) 3.0 0.0)))
                    (if (fl> slide-d 0.0)
                        (let* ([cx (fl+ fux-cy (fl* slide-d rx))]
                               [cy (fl+ fuy-cy (fl* slide-d ry))]
                               [d-en (fast-dist2d cx cy tx0 ty0)]
                               [d-mid-gain (fl- cur-d-mid (fast-dist2d cx cy cx-mid cy-mid))]
                               [sticky-b (if (= sgn prev-sign) 2.0 0.0)]
                               [sc (fl+ (fl* 2.5 d-en) (fl+ (fl* 0.25 d-mid-gain) sticky-b))])
                          (if (fl> sc bsc) (values cx cy sgn sc) (values bx by bs bsc)))
                        (values bx by bs bsc))))
                (cond
                  [(and best-x best-y)
                   (when (and cy-slide-ht (not (= best-sign 0)))
                     (hash-set! cy-slide-ht uid best-sign))
                   (values (safe-coord best-x ux) (safe-coord best-y uy))]
                  [else
                   (let* ([t1x (fl- ay)] [t1y ax]
                          [t2x ay] [t2y (fl- ax)]
                          [dot1 (fl+ (fl* t1x (fl- cx-mid fux-cy)) (fl* t1y (fl- cy-mid fuy-cy)))]
                          [ox (if (fl>= dot1 0.0) t1x t2x)]
                          [oy (if (fl>= dot1 0.0) t1y t2y)])
                     (values (safe-coord (flmax 6.0 (flmin (fl- cy-mw 6.0) (fl+ fux-cy (fl* 4.5 ox)))) ux)
                             (safe-coord (flmax 6.0 (flmin (fl- cy-mh 6.0) (fl+ fuy-cy (fl* 4.5 oy)))) uy)))])]))
           (cond
             [cy-locked-enemy
              ;; Lock-On active or recently cast -> reverse-kite strictly in [10.5..13.5t] tether envelope!
              (define lx (exact->inexact (hash-ref cy-locked-enemy 'x ex)))
              (define ly (exact->inexact (hash-ref cy-locked-enemy 'y ey)))
              (define d-lock (fast-dist2d fux-cy fuy-cy lx ly))
              (set-add! wave3-handled-tags uid)
              (cond
                [(fl> d-lock 13.5)
                 ;; Re-close cleanly toward 12.0t so Lock-On tether never snaps at 15.0t
                 (define vx (fl- lx fux-cy))
                 (define vy (fl- ly fuy-cy))
                 (define vn (flmax 0.1 (flsqrt (fl+ (fl* vx vx) (fl* vy vy)))))
                 (define step (flmax 1.0 (fl- d-lock 12.0)))
                 (l34-emit-preserved! ctx (list 'move uid
                                                (safe-coord (fl+ fux-cy (fl* step (fl/ vx vn))) ux)
                                                (safe-coord (fl+ fuy-cy (fl* step (fl/ vy vn))) uy)))]
                [(or (fl< d-lock 10.5)
                     (and cy-near-threat (fl< cy-near-d 10.5)))
                 (define ref-x (if (and cy-near-threat (fl< cy-near-d d-lock))
                                   (exact->inexact (hash-ref cy-near-threat 'x lx))
                                   lx))
                 (define ref-y (if (and cy-near-threat (fl< cy-near-d d-lock))
                                   (exact->inexact (hash-ref cy-near-threat 'y ly))
                                   ly))
                 (define-values (kx ky) (cyclone-reverse-kite-xy ref-x ref-y 12.0))
                 (l34-emit-preserved! ctx (list 'kite uid kx ky))]
                [else
                 ;; Inside ideal 10.5-13.5t tether zone: gently maintain 12.0t orbit away from target
                 (define-values (kx ky) (cyclone-reverse-kite-xy lx ly 12.5))
                 (l34-emit-preserved! ctx (list 'move uid kx ky))])]
             [(and (not cy-recent-lock-cast?)
                   cy-near-threat
                   (fl<= cy-near-d 8.2)
                   (exact-integer? (hash-ref cy-near-threat 'id #f))
                   (> (hash-ref cy-near-threat 'id 0) 0)
                   (or (not (enemy-has-lockon-buff? cy-near-threat))
                       (fl>= (exact->inexact (unit-total-hp-and-shield cy-near-threat)) 200.0))
                   ((combat-micro-ctx-allow-action?! ctx) (list 'cyclone-lock-on uid) frame 196))
              (set-add! wave3-handled-tags uid)
              (l34-emit-preserved! ctx (list 'cast-spell uid 'lock-on (hash-ref cy-near-threat 'id)))]
             [(and cy-recent-lock-cast? cy-near-threat (fl< cy-near-d 10.5))
              (define-values (kx ky)
                (cyclone-reverse-kite-xy (exact->inexact (hash-ref cy-near-threat 'x ex))
                                         (exact->inexact (hash-ref cy-near-threat 'y ey))
                                         11.5))
              (set-add! wave3-handled-tags uid)
              (l34-emit-preserved! ctx (list 'kite uid kx ky))]
             [else
              (l34-emit-engage-or-rally! ctx uid ux uy ex ey eid nearest-enemy-tank zergling-hold-off-pf-siege? tank-supporting-vs-static? unit-should-engage-target? u ut can-hit-target? edist2 target-enemy)])]
          [(adept)
           (define fux-ad (exact->inexact ux)) (define fuy-ad (exact->inexact uy))
           (define adept-fork-shade?
             (and bo-fork-active?
                  (not under-tactics-base-attack?)
                  (> (+ (* (- bo-sx ux) (- bo-sx ux))
                        (* (- bo-sy uy) (- bo-sy uy)))
                     64.0)))
           (define-values (ad-wcnt ad-gcnt)
             (if (and live-obs? (<= (length combat-units) 6))
                 (for/fold ([wc 0] [gc 0]) ([e (in-list enemy-units)] #:when (and (hash? e) (not (p5-snapshot-entity? e)) (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f))))
                   (define ec (fast-canonical-unit-sym (unit-type-sym e)))
                   (define d (fast-dist2d fux-ad fuy-ad (exact->inexact (hash-ref e 'x 9999.0)) (exact->inexact (hash-ref e 'y 9999.0))))
                   (cond [(and (memq ec '(scv probe drone mule)) (fl<= d 14.0)) (values (add1 wc) gc)]
                         [(and (combat-unit-record? e) (fl<= d 12.0)) (values wc (add1 gc))]
                         [else (values wc gc)]))
                 (values 4 4)))
           (define ad-fog-th
             (and live-obs? (< ad-wcnt 4) (<= ad-gcnt 2) (<= (length combat-units) 6)
                  (l34-nearest-enemy-th ctx fux-ad fuy-ad 22.0)))
           (define-values (ad-back-x ad-back-y)
             (if ad-fog-th
                 (l34-th-backside-fog-xy ctx fux-ad fuy-ad
                                         (exact->inexact (hash-ref ad-fog-th 'x p5-ex0))
                                         (exact->inexact (hash-ref ad-fog-th 'y p5-ey0)) 5.5)
                 (values ex ey)))
           (cond
             [(and (or adept-fork-shade? ad-fog-th (not live-upgrades-tracked?) (fl<= edist2 144.0))
                   (or (not live-obs?)
                       ((combat-micro-ctx-allow-action?! ctx) (list 'adept-shade uid) frame 248)))
              (l34-emit! ctx (list 'cast uid 'psionic-transfer
                                   (cond [adept-fork-shade? bo-sx] [ad-fog-th ad-back-x] [else ex])
                                   (cond [adept-fork-shade? bo-sy] [ad-fog-th ad-back-y] [else ey])))
              (cond
                [ad-fog-th
                 (set-add! wave3-handled-tags uid)
                 (l34-emit-preserved! ctx (list 'move uid ad-back-x ad-back-y))]
                [(not live-obs?)
                 (l34-emit-engage-or-rally! ctx uid ux uy ex ey eid nearest-enemy-tank zergling-hold-off-pf-siege? tank-supporting-vs-static? unit-should-engage-target? u ut can-hit-target? edist2 target-enemy)])]
             [ad-fog-th
              (set-add! wave3-handled-tags uid)
              (l34-emit-preserved! ctx (list 'move uid ad-back-x ad-back-y))]
             [else
              (l34-emit-engage-or-rally! ctx uid ux uy ex ey eid nearest-enemy-tank zergling-hold-off-pf-siege? tank-supporting-vs-static? unit-should-engage-target? u ut can-hit-target? edist2 target-enemy)])]
          [(siege-tank siege-tank-sieged)
           (define is-sieged? (or (eq? ut 'siege-tank-sieged) (hash-ref u 'sieged #f)))
           (define min-enemy-dist (l34-min-eng-dist2d ctx ux uy ex ey))
           (define tank-defending-home?
             (and live-obs?
                  (or (combat-micro-ctx-enemy-within-14-of-th? ctx)
                      enemy-near-our-territory?
                      under-tactics-base-attack?)
                  (or (l34-within-r2? ux uy fbase-x fbase-y 484.0 22.0)
                      (l34-within-r2? ux uy fnat-x fnat-y 324.0 18.0))))
           (define tank-def-enemy-ground-near?
             (and tank-defending-home?
                  (let ([fux (exact->inexact ux)] [fuy (exact->inexact uy)])
                    (for/or ([e (in-list enemy-units)])
                      (and (hash? e)
                           (combat-unit-record? e)
                           (not (p5-snapshot-entity? e))
                           (let ([et0 (fast-canonical-unit-sym (unit-type-sym e))])
                             (not (or (eq? (hash-ref e 'flying #f) #t)
                                      (eq? (hash-ref e 'flying? #f) #t)
                                      (eq? (hash-ref e 'is-flying #f) #t)
                                      (fast-unit-is-flying-sym? et0))))
                           (real? (hash-ref e 'x #f))
                           (real? (hash-ref e 'y #f))
                           (fl<= (fast-dist2d fux fuy
                                              (exact->inexact (hash-ref e 'x 9999.0))
                                              (exact->inexact (hash-ref e 'y 9999.0)))
                                 14.5))))))
           ;; Loop 79 Pass 2 (`sh-d03`): When `p5-locust-stand-clear?` (`splash-score >= 1.0`),
           ;; live Locusts/Swarm Hosts within `<= 13.5t` immediately trigger `siege-mode` (`388`)
           ;; behind Hellbats/Bio (and keep sieged Tanks deployed while Locusts remain in range)!
           (define tank-locust-clear-near?
             (and live-obs?
                  p5-locust-stand-clear?
                  (let ([fux (exact->inexact ux)] [fuy (exact->inexact uy)])
                    (for/or ([e (in-list enemy-units)])
                      (and (hash? e)
                           (not (p5-snapshot-entity? e))
                           (let ([et0 (unit-type-sym e)])
                             (or (hash-has-key? RUNTIME-LOCUST-SET et0)
                                 (hash-has-key? RUNTIME-SWARM-HOST-SET et0)))
                           (real? (hash-ref e 'x #f))
                           (real? (hash-ref e 'y #f))
                           (fl<= (fast-dist2d fux fuy
                                              (exact->inexact (hash-ref e 'x 9999.0))
                                              (exact->inexact (hash-ref e 'y 9999.0)))
                                 13.5))))))
           (define-values (tank-rear-step-x tank-rear-step-y)
             (if (and live-obs?
                      (not is-sieged?)
                      p5-tank-screen-centroid
                      (or p5-locust-stand-clear? (> p5-exposed-sh-cnt 0)))
                 (let* ([scx (car p5-tank-screen-centroid)]
                        [scy (cdr p5-tank-screen-centroid)]
                        [fux (exact->inexact ux)]
                        [fuy (exact->inexact uy)]
                        [dx (fl- (exact->inexact ex) scx)]
                        [dy (fl- (exact->inexact ey) scy)]
                        [dn (flsqrt (fl+ (fl* dx dx) (fl* dy dy)))])
                   (if (fl> dn 0.5)
                       (let* ([vx (fl/ dx dn)]
                              [vy (fl/ dy dn)]
                              [ahead (fl+ (fl* (fl- fux scx) vx)
                                          (fl* (fl- fuy scy) vy))])
                         (if (and (fl> ahead (if tank-locust-clear-near? 1.5 1.0))
                                  (> min-enemy-dist (if tank-locust-clear-near? 9.5 7.5)))
                             (values (safe-coord (fl- scx (fl* 2.5 vx)) ux)
                                     (safe-coord (fl- scy (fl* 2.5 vy)) uy))
                             (values #f #f)))
                       (values #f #f)))
                 (values #f #f)))
           (define eff-tank-unsiege-range
             (if tank-defending-home? 17.5 SC2-SIEGE-TANK-UNSIEGE-RANGE))
           (define tank-lf-dir
             (and (not tank-defending-home?)
                  (not tank-locust-clear-near?)
                  (hash-ref p5-tank-leapfrog-ht uid #f)))
           (define tank-dwell-ready?
             (or (not live-obs?)
                 (>= (- frame (hash-ref splash-tank-dwell-ht uid -1000)) 48)))
           (cond
             [(and is-sieged?
                   (eq? tank-lf-dir 'unsiege)
                   (> min-enemy-dist 9.5)
                   tank-dwell-ready?)
              (hash-set! splash-tank-dwell-ht uid frame)
              (l34-emit! ctx (list 'cast-spell uid 'unsiege-mode))]
             [(and (not is-sieged?)
                   (pair? tank-lf-dir)
                   (eq? (car tank-lf-dir) 'step-forward))
              (define lpt (cdr tank-lf-dir))
              (l34-emit! ctx (list 'move uid (safe-coord (car lpt) ux) (safe-coord (cdr lpt) uy)))]
             [(and (not is-sieged?)
                   (eq? tank-lf-dir 'hold-sieged)
                   tank-dwell-ready?)
              (hash-set! splash-tank-dwell-ht uid frame)
              (l34-emit! ctx (list 'cast-spell uid 'siege-mode))]
             [(and is-sieged? (eq? tank-lf-dir 'hold-sieged))
              ;; Front 2/3 leapfrog cover tanks hold sieged while rear 1/3 steps forward!
              (if (and (real? edist2)
                       (fl< (if (flonum? edist2) edist2 (exact->inexact edist2)) 10.5625))
                  (void)
                  (l34-emit-engage-or-rally! ctx uid ux uy ex ey eid nearest-enemy-tank zergling-hold-off-pf-siege? tank-supporting-vs-static? unit-should-engage-target? u ut can-hit-target? edist2 target-enemy))]
             [(and is-sieged? (not tank-locust-clear-near?) (> min-enemy-dist eff-tank-unsiege-range) tank-dwell-ready?)
              (hash-set! splash-tank-dwell-ht uid frame)
              ;; W9-TAC-2: Omit spurious target tag so `human-cortex.rkt:1687` box-select coalesces full squad!
              (l34-emit! ctx (list 'cast-spell uid 'unsiege-mode))
              (unless live-upgrades-tracked?
                (l34-emit-engage-or-rally! ctx uid ux uy ex ey eid nearest-enemy-tank zergling-hold-off-pf-siege? tank-supporting-vs-static? unit-should-engage-target? u ut can-hit-target? edist2 target-enemy))]
             [(and (not is-sieged?) tank-rear-step-x tank-rear-step-y)
              (set-add! wave3-handled-tags uid)
              (l34-emit-preserved! ctx (list 'move uid tank-rear-step-x tank-rear-step-y))]
             [(and (not is-sieged?)
                   (or tank-locust-clear-near?
                       (<= min-enemy-dist SC2-SIEGE-TANK-SIEGE-RANGE)
                       tank-def-enemy-ground-near?)
                   tank-dwell-ready?)
              (hash-set! splash-tank-dwell-ht uid frame)
              ;; W9-TAC-2: Omit spurious enemy `eid` so `human-cortex.rkt:1687` box-select coalesces all Siege Tanks!
              (if tank-locust-clear-near?
                  (begin
                    (set-add! wave3-handled-tags uid)
                    (l34-emit-preserved! ctx (list 'cast-spell uid 'siege-mode)))
                  (l34-emit! ctx (list 'cast-spell uid 'siege-mode)))
              (unless live-upgrades-tracked?
                (l34-emit-engage-or-rally! ctx uid ux uy ex ey eid nearest-enemy-tank zergling-hold-off-pf-siege? tank-supporting-vs-static? unit-should-engage-target? u ut can-hit-target? edist2 target-enemy))]
             [(and is-sieged?
                   (real? edist2)
                   (fl< (if (flonum? edist2) edist2 (exact->inexact edist2)) 10.5625))
              (void)]
             [else
              (l34-emit-engage-or-rally! ctx uid ux uy ex ey eid nearest-enemy-tank zergling-hold-off-pf-siege? tank-supporting-vs-static? unit-should-engage-target? u ut can-hit-target? edist2 target-enemy)])]
          [(ghost)
           (if live-obs?
               (let-values ([(glx gly)
                             (if (and p5-pos-ctx (not (set-member? snipe-locked-tags uid)))
                                 (compute-caster-rear-leash-pt p5-pos-ctx u #:rear-dist 2.5)
                                 (values #f #f))])
                 (if (and glx gly)
                     (l34-emit! ctx (list 'move uid (safe-coord glx ux) (safe-coord gly uy)))
                     (l34-emit-engage-or-rally! ctx uid ux uy ex ey eid nearest-enemy-tank zergling-hold-off-pf-siege? tank-supporting-vs-static? unit-should-engage-target? u ut can-hit-target? edist2 target-enemy)))
               (begin
                 (when (>= (hash-ref u 'energy 75) 75)
                   (l34-emit! ctx (list 'cast-spell uid 'emp-round
                                (safe-coord ex base-x)
                                (safe-coord ey base-y)))
                   (when (and (exact-integer? eid) (> eid 0))
                     (l34-emit! ctx (list 'cast-spell uid 'snipe eid))))
                 (l34-emit-engage-or-rally! ctx uid ux uy ex ey eid nearest-enemy-tank zergling-hold-off-pf-siege? tank-supporting-vs-static? unit-should-engage-target? u ut can-hit-target? edist2 target-enemy)))]
          [(marine marauder)
           ;; L30-P0-3 (`t04` Bio Re-Stim) + Loop 79 Pass 2 (`sh-d03` Locust Stand-Clear Stim `3675`):
           ;; Re-cast Stimpack immediately once buff expires when healthy (`>= SC2-MARINE-STIM-MIN-HP`),
           ;; while Medivac healing is active nearby (`hp > 50%`), OR when standing & clearing live Locusts!
           (define bio-locust-clear-near?
             (and live-obs?
                  p5-locust-stand-clear?
                  (let ([fux (exact->inexact ux)] [fuy (exact->inexact uy)])
                    (for/or ([e (in-list enemy-units)])
                      (and (hash? e)
                           (not (p5-snapshot-entity? e))
                           (let ([et0 (unit-type-sym e)])
                             (or (hash-has-key? RUNTIME-LOCUST-SET et0)
                                 (hash-has-key? RUNTIME-SWARM-HOST-SET et0)))
                           (real? (hash-ref e 'x #f))
                           (real? (hash-ref e 'y #f))
                           (fl<= (fast-dist2d fux fuy
                                              (exact->inexact (hash-ref e 'x 9999.0))
                                              (exact->inexact (hash-ref e 'y 9999.0)))
                                 13.0))))))
           (define bio-wr (if (eq? ut 'marauder) 6.0 5.0))
           (define-values (hg-tk-x hg-tk-y)
             (if (and live-obs? (not bio-locust-clear-near?))
                 (compute-highground-tank-hold-pt p5-pos-ctx u combat-units enemy-units #:weapon-range bio-wr)
                 (values #f #f)))
           (when (and (not hg-tk-x)
                      (l34-has-upgrade? ctx 'stimpack)
                      (or (not live-upgrades-tracked?)
                          (fl<= edist2 100.0)
                          bio-locust-clear-near?))
             (define u-hp (exact->inexact (hash-ref u 'hp 100)))
             (define u-max-hp
               (exact->inexact
                (max 1 (hash-ref u 'max-hp (hash-ref u 'health-max (if (eq? ut 'marauder) 125 45))))))
             (define medivac-healing-near?
               (and (fl< u-hp (exact->inexact SC2-MARINE-STIM-MIN-HP))
                    (fl> u-hp (fl* 0.50 u-max-hp))
                    (fl>= u-hp (if (eq? ut 'marauder) 63.0 23.0))
                    (for/or ([au (in-list (or (combat-micro-ctx-ally-units ctx) '()))])
                      (and (hash? au)
                           (eq? (fast-canonical-unit-sym (unit-type-sym au)) 'medivac)
                           (>= (hash-ref au 'energy 50) 10)
                           (let ([mx (hash-ref au 'x #f)]
                                 [my (hash-ref au 'y #f)])
                             (and (real? mx) (real? my)
                                  (let ([dx (fl- (exact->inexact ux) (exact->inexact mx))]
                                        [dy (fl- (exact->inexact uy) (exact->inexact my))])
                                    (fl<= (fl+ (fl* dx dx) (fl* dy dy)) 81.0))))))))
             (when (or (fl>= u-hp (exact->inexact SC2-MARINE-STIM-MIN-HP))
                       medivac-healing-near?)
               (let ([u-buffs (hash-ref u 'buffs '())])
                 (when (and (not (memq 'stimpack u-buffs))
                            (not (memq 'stimpack-marauder u-buffs))
                            (not (memv 24 u-buffs))
                            (not (memv 27 u-buffs)))
                   ;; W9-TAC-2: Omit spurious enemy `eid` so `human-cortex.rkt:1687` coalesces all Stimpack units!
                   (if bio-locust-clear-near?
                       (l34-emit-preserved! ctx (list 'cast-spell uid 'stimpack))
                       (l34-emit! ctx (list 'cast-spell uid 'stimpack)))))))
           (unless (and live-obs? (set-member? wave3-marauder-target-tags uid))
             ;; L43-P0-1d (`e03` Marine continuous focus-fire + outrange stutter-step vs 3 Adepts) +
             ;; L48-W2 (Marine `5.0`-range kiting vs melee worker rushes -- zero-damage Probe wipe!):
             (define m-raw-cd (hash-ref u 'weapon-cooldown (hash-ref u 'weapon_cooldown 0.0)))
             (define m-wcd (if (real? m-raw-cd) (exact->inexact m-raw-cd) 0.0))
             (define m-estats (fast-unit-combat-stats etype))
             (define m-egr (if (hash? m-estats) (exact->inexact (hash-ref m-estats 'ground-range 0.0)) 0.0))
             (define m-target-worker?
               (and (memq (fast-canonical-unit-sym etype) '(probe scv drone)) #t))
             (define m-edist2-fl (if (flonum? edist2) edist2 (exact->inexact edist2)))
             (define m-worker-rush-kite?
               (and live-obs?
                    (eq? ut 'marine)
                    p5-has-owned-home-th?
                    m-target-worker?
                    (fl> m-wcd 0.15)
                    (fl<= m-edist2-fl 14.44)))
             (define m-home-outrange-kite?
               (and live-obs?
                    (eq? ut 'marine)
                    p5-has-home-th?
                    used-peel-tgt?
                    (fl> m-wcd 0.25)
                    (fl< m-egr 4.6)
                    (fl<= m-edist2-fl
                          (let ([kr (fl+ m-egr 0.85)]) (fl* kr kr)))))
             ;; Immediate Frame-1 Bio pre-kite / fan-split backward vs closing melee threats
             ;; (`zealot`, `ultralisk`, `baneling`, or `>= 3` `zergling`s within `<= 7.5t`),
             ;; preserving flat-ground Sieged Tank screens, Bunker loads, weapon-period firing
             ;; cadence, and firing back when already under outranging enemy fire!
             (define fux-bio (exact->inexact ux))
             (define fuy-bio (exact->inexact uy))
             (define bio-stats (fast-unit-combat-stats ut))
             (define bio-w-period
               (flmax 0.16 (exact->inexact (if (hash? bio-stats) (hash-ref bio-stats 'weapon-period 0.61) 0.61))))
             (define bio-kite-cd-min (flmax 0.25 (fl* 0.42 bio-w-period)))
             (define bio-near-friendly-tank?
               (for/or ([au (in-list combat-units)])
                 (and (hash? au)
                      (memq (fast-canonical-unit-sym (unit-type-sym au)) '(siege-tank siege-tank-sieged))
                      (real? (hash-ref au 'x #f)) (real? (hash-ref au 'y #f))
                      (let ([dx (fl- fux-bio (exact->inexact (hash-ref au 'x 9999.0)))]
                            [dy (fl- fuy-bio (exact->inexact (hash-ref au 'y 9999.0)))])
                        (fl<= (fl+ (fl* dx dx) (fl* dy dy)) 49.0)))))
             (define bio-near-friendly-bunker?
               (for/or ([ab (in-list (or (combat-micro-ctx-ally-bldgs ctx) '()))])
                 (and (hash? ab)
                      (eq? (fast-canonical-structure-sym (unit-type-sym ab)) 'bunker)
                      (fl>= (exact->inexact (hash-ref ab 'build-progress (hash-ref ab 'build_progress 1.0))) 0.99)
                      (real? (hash-ref ab 'x #f)) (real? (hash-ref ab 'y #f))
                      (let ([dx (fl- fux-bio (exact->inexact (hash-ref ab 'x 9999.0)))]
                            [dy (fl- fuy-bio (exact->inexact (hash-ref ab 'y 9999.0)))])
                        (fl<= (fl+ (fl* dx dx) (fl* dy dy)) 64.0)))))
             (define-values (bio-melee-tgt bio-melee-d bio-melee-sym bio-heavy-melee? bio-ling-cnt bio-outrange-d)
               (if (and live-obs?
                        (not bio-locust-clear-near?)
                        (not m-worker-rush-kite?)
                        (not hg-tk-x)
                        (not bio-near-friendly-bunker?))
                   (for/fold ([bt #f] [bd 7.51] [bs #f] [hm? #f] [lc 0] [ord +inf.0])
                             ([e (in-list enemy-units)]
                              #:when (and (hash? e)
                                          (not (p5-snapshot-entity? e))
                                          (not (eq? (hash-ref e 'hallucination #f) #t))
                                          (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f))))
                     (define esym (fast-canonical-unit-sym (unit-type-sym e)))
                     (define d (fast-dist2d fux-bio fuy-bio
                                            (exact->inexact (hash-ref e 'x 9999.0))
                                            (exact->inexact (hash-ref e 'y 9999.0))))
                     (define next-ord
                       (if (fl<= d 14.0)
                           (let* ([est (fast-unit-combat-stats esym)]
                                  [egr (if (hash? est) (exact->inexact (hash-ref est 'ground-range 0.0)) 0.0)]
                                  [egd (if (hash? est) (exact->inexact (hash-ref est 'ground-dps 0.0)) 0.0)])
                             (if (and (fl> egd 0.0) (fl> egr bio-wr) (fl<= d (fl+ egr 0.5)))
                                 (flmin ord d)
                                 ord))
                           ord))
                     (if (and (memq esym '(zealot ultralisk baneling zergling)) (fl<= d 7.5))
                         (values (if (fl< d bd) e bt)
                                 (if (fl< d bd) d bd)
                                 (if (fl< d bd) esym bs)
                                 (or hm? (not (eq? esym 'zergling)))
                                 (if (eq? esym 'zergling) (add1 lc) lc)
                                 next-ord)
                         (values bt bd bs hm? lc next-ord)))
                   (values #f 7.51 #f #f 0 +inf.0)))
             (define bio-under-outranging-fire?
               (fl<= bio-outrange-d (fl+ bio-melee-d 0.75)))
             (define bio-melee-prekite-active?
               (and bio-melee-tgt
                    (or bio-heavy-melee? (>= bio-ling-cnt 3))
                    (or (not bio-near-friendly-tank?)
                        (and (eq? bio-melee-sym 'baneling) (fl<= bio-melee-d 3.5)))))
             (define bio-melee-aoe?
               (and bio-melee-sym (memq bio-melee-sym '(ultralisk baneling)) #t))
             (define bio-melee-prekite-kite?
               (and bio-melee-prekite-active?
                    (or (and bio-melee-aoe? (fl<= bio-melee-d 3.2)) ; physics: <= 3.2t immediate AoE splash dodge
                        (fl>= m-wcd bio-kite-cd-min)
                        (and (fl> bio-melee-d bio-wr)
                             (not bio-under-outranging-fire?)
                             (not (should-fire-ready-shot-before-disengage?
                                   ut fux-bio fuy-bio (l34-unit-wcd-sec u) bio-wr
                                   (l34-unit-effective-speed ctx u ut bio-stats)
                                   enemy-units
                                   #:urgent-aoe-or-survival? (and bio-melee-aoe? (fl<= bio-melee-d 3.2)))))))) ; physics: <= 3.2t AoE override
             (define (bio-fan-split-kite-xy mx my step-d aoe-threat?)
               (define dx (fl- fux-bio mx))
               (define dy (fl- fuy-bio my))
               (define dn (flmax 0.1 (flsqrt (fl+ (fl* dx dx) (fl* dy dy)))))
               (define awx (fl/ dx dn))
               (define awy (fl/ dy dn))
               (define px (fl- awy))
               (define py awx)
               (define lane-off
                 (fl* (if aoe-threat? 0.55 0.25)
                      (exact->inexact (- (modulo (abs uid) 5) 2))))
               (define vx (fl+ awx (fl* lane-off px)))
               (define vy (fl+ awy (fl* lane-off py)))
               (define vn (flmax 0.1 (flsqrt (fl+ (fl* vx vx) (fl* vy vy)))))
               (values (safe-coord (fl+ fux-bio (fl* step-d (fl/ vx vn))) ux)
                       (safe-coord (fl+ fuy-bio (fl* step-d (fl/ vy vn))) uy)))
             (cond
               [m-worker-rush-kite?
                (define-values (raw-kx raw-ky) (compute-kite-vector ux uy ex ey 2.8))
                ;; Clamp kite point within `12.0t` of home base so Marine orbits around CC safely!
                (define kdx (- (exact->inexact raw-kx) fbase-x))
                (define kdy (- (exact->inexact raw-ky) fbase-y))
                (define kd (sqrt (+ (* kdx kdx) (* kdy kdy))))
                (define kx (if (> kd 12.0) (+ fbase-x (* 12.0 (/ kdx kd))) raw-kx))
                (define ky (if (> kd 12.0) (+ fbase-y (* 12.0 (/ kdy kd))) raw-ky))
                (set-add! wave3-handled-tags uid)
                (l34-emit-preserved! ctx (list 'kite uid (safe-coord kx ux) (safe-coord ky uy)))]
               [(and live-obs? (eq? ut 'marine) p5-has-owned-home-th? m-target-worker? eid (fl<= m-edist2-fl 36.0))
                (set-add! wave3-handled-tags uid)
                (l34-emit-preserved! ctx (list 'attack-unit uid eid))]
               [(and hg-tk-x hg-tk-y)
                (set-add! wave3-handled-tags uid)
                (if (fl<= (fast-dist2d fux-bio fuy-bio hg-tk-x hg-tk-y) 1.5)
                    (l34-emit-preserved! ctx (list 'hold-position uid))
                    (l34-emit-preserved! ctx (list 'move uid (safe-coord hg-tk-x ux) (safe-coord hg-tk-y uy))))]
               [bio-melee-prekite-kite?
                ;; Only intercept when actively pre-kiting/splitting backward; when weapon is
                ;; ready in range (or under outranging fire), fall through to preserve `tbrain`
                ;; low-HP focus-fire & cloak safety!
                (define mx (exact->inexact (hash-ref bio-melee-tgt 'x ex)))
                (define my (exact->inexact (hash-ref bio-melee-tgt 'y ey)))
                (define step-d (if (fl<= bio-melee-d 4.2) 2.6 2.0))
                (define-values (kx ky) (bio-fan-split-kite-xy mx my step-d bio-melee-aoe?))
                (set-add! wave3-handled-tags uid)
                (l34-emit-preserved! ctx (list 'kite uid kx ky))]
               [m-home-outrange-kite?
                (define-values (kx ky) (compute-kite-vector ux uy ex ey 2.0))
                (l34-emit-preserved! ctx (list 'kite uid (safe-coord kx ux) (safe-coord ky uy)))]
               [(and live-obs? (eq? ut 'marine) p5-has-home-th? used-peel-tgt? eid)
                (l34-emit-preserved! ctx (list 'attack-unit uid eid))]
               [else
                (l34-emit-engage-or-rally! ctx uid ux uy ex ey eid nearest-enemy-tank zergling-hold-off-pf-siege? tank-supporting-vs-static? unit-should-engage-target? u ut can-hit-target? edist2 target-enemy)]))]
          [(mutalisk)
           ;; True Mutalisk Magic Box vs Thors (`>= 1` enemy Thor within 22.0t, `>= 2` Mutalisks):
           ;; Spread Mutalisks wide (`>= 2.2t` neighbor spacing) via pure `move` commands over/past
           ;; ONE focus Thor (zero `attack-move` clumping!), then focus-fire that 1 Thor from
           ;; distinct spread perimeter angles (`attack-unit` on ready, `hold-position` on cooldown)!
           (define fux-mu (exact->inexact ux))
           (define fuy-mu (exact->inexact uy))
           (define mu-sc (combat-micro-ctx-l34-sc ctx))
           (define mu-mb-plan
             (cond
               [(and (hash? mu-sc) (hash-has-key? mu-sc 'l93-muta-magicbox-plan))
                (hash-ref mu-sc 'l93-muta-magicbox-plan)]
               [else
                (define all-mutas
                  (for/list ([cu (in-list combat-units)]
                             #:when (and (hash? cu)
                                         (eq? (fast-canonical-unit-sym (unit-type-sym cu)) 'mutalisk)
                                         (not (eq? (hash-ref cu 'hallucination #f) #t))
                                         (real? (hash-ref cu 'x #f)) (real? (hash-ref cu 'y #f))))
                    cu))
                (define plan
                  (if (< (length all-mutas) 2)
                      #f
                      (let* ([nm (exact->inexact (length all-mutas))]
                             [mcx (fl/ (for/fold ([s 0.0]) ([m (in-list all-mutas)])
                                         (fl+ s (exact->inexact (hash-ref m 'x 0.0)))) nm)]
                             [mcy (fl/ (for/fold ([s 0.0]) ([m (in-list all-mutas)])
                                         (fl+ s (exact->inexact (hash-ref m 'y 0.0)))) nm)]
                             [focus-thor
                              (for/fold ([bt #f] [bsc +inf.0] #:result bt)
                                        ([e (in-list enemy-units)]
                                         #:when (and (hash? e)
                                                     (not (p5-snapshot-entity? e))
                                                     (memq (fast-canonical-unit-sym (unit-type-sym e)) '(thor thor-ap))
                                                     (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f))))
                                (define d (fast-dist2d mcx mcy
                                                       (exact->inexact (hash-ref e 'x 9999.0))
                                                       (exact->inexact (hash-ref e 'y 9999.0))))
                                (if (fl<= d 22.0)
                                    (let* ([expl-b (if (eq? (unit-type-sym e) 'thor) -4.0 0.0)]
                                           [sc (fl+ d (fl+ expl-b (fl* 0.015 (exact->inexact (unit-total-hp-and-shield e)))))])
                                      (if (fl< sc bsc) (values e sc) (values bt bsc)))
                                    (values bt bsc)))])
                        (if (not focus-thor)
                            #f
                            (let* ([tx0 (exact->inexact (hash-ref focus-thor 'x mcx))]
                                   [ty0 (exact->inexact (hash-ref focus-thor 'y mcy))]
                                   [tid (hash-ref focus-thor 'id 0)]
                                   [n (length all-mutas)]
                                   [two-pi (fl* 2.0 pi)]
                                   [m1 (min n 5)]
                                   [m2 (min (max 0 (- n 5)) 11)]
                                   [m3 (max 0 (- n 16))]
                                   [app-th (atan (fl- mcy ty0) (fl- mcx tx0))]
                                   [ang-diff (lambda (a b)
                                               (let ([d (fl- a b)])
                                                 (cond [(fl> d pi) (fl- d two-pi)]
                                                       [(fl< d (fl- pi)) (fl+ d two-pi)]
                                                       [else d])))]
                                   [mk-ring (lambda (cnt rad phase)
                                              (for/list ([k (in-range cnt)])
                                                (define ang (fl+ phase (fl* two-pi (fl/ (exact->inexact k) (exact->inexact (max 1 cnt))))))
                                                (cons (safe-coord (fl+ tx0 (fl* rad (flcos ang))) tx0)
                                                      (safe-coord (fl+ ty0 (fl* rad (flsin ang))) ty0))))]
                                   [s1 (mk-ring m1 1.35 0.0)]
                                   [s2 (mk-ring m2 2.90 0.2856)]
                                   [s3 (mk-ring m3 4.35 0.52)]
                                   [by-d (sort all-mutas
                                               (lambda (a b)
                                                 (define da (fast-dist2d (exact->inexact (hash-ref a 'x 0.0)) (exact->inexact (hash-ref a 'y 0.0)) tx0 ty0))
                                                 (define db (fast-dist2d (exact->inexact (hash-ref b 'x 0.0)) (exact->inexact (hash-ref b 'y 0.0)) tx0 ty0))
                                                 (if (fl= da db) (< (hash-ref a 'id 0) (hash-ref b 'id 0)) (fl< da db))))]
                                   [sort-m (lambda (ring)
                                             (sort ring (lambda (a b)
                                                          (define aa (ang-diff (atan (fl- (exact->inexact (hash-ref a 'y 0.0)) ty0)
                                                                                     (fl- (exact->inexact (hash-ref a 'x 0.0)) tx0)) app-th))
                                                          (define ab (ang-diff (atan (fl- (exact->inexact (hash-ref b 'y 0.0)) ty0)
                                                                                     (fl- (exact->inexact (hash-ref b 'x 0.0)) tx0)) app-th))
                                                          (if (fl= aa ab) (< (hash-ref a 'id 0) (hash-ref b 'id 0)) (fl< aa ab)))))]
                                   [sort-s (lambda (ring)
                                             (sort ring (lambda (a b)
                                                          (fl< (ang-diff (atan (fl- (cdr a) ty0) (fl- (car a) tx0)) app-th)
                                                               (ang-diff (atan (fl- (cdr b) ty0) (fl- (car b) tx0)) app-th)))))]
                                   [sorted-m (append (sort-m (take by-d m1))
                                                     (sort-m (take (drop by-d m1) m2))
                                                     (sort-m (drop (drop by-d m1) m2)))]
                                   [sorted-s (append (sort-s s1) (sort-s s2) (sort-s s3))]
                                   [slot-ht (make-hasheqv)]
                                   [healthy-cnt (for/sum ([m (in-list sorted-m)]
                                                          #:when (fl>= (exact->inexact (unit-total-hp-and-shield m)) 32.0)) 1)])
                              (for ([m (in-list sorted-m)] [sl (in-list sorted-s)])
                                (hash-set! slot-ht (hash-ref m 'id 0) sl))
                              (vector tid tx0 ty0 healthy-cnt all-mutas slot-ht))))))
                (when (hash? mu-sc)
                  (hash-set! mu-sc 'l93-muta-magicbox-plan plan))
                plan]))
           (cond
             [mu-mb-plan
              (define ftid (vector-ref mu-mb-plan 0))
              (define ftx (vector-ref mu-mb-plan 1))
              (define fty (vector-ref mu-mb-plan 2))
              (define h-cnt (vector-ref mu-mb-plan 3))
              (define all-m (vector-ref mu-mb-plan 4))
              (define slot (hash-ref (vector-ref mu-mb-plan 5) uid (cons ftx fty)))
              (define sx (car slot))
              (define sy (cdr slot))
              (define d-thor (fast-dist2d fux-mu fuy-mu ftx fty))
              (define min-sep
                (for/fold ([ms 999.0]) ([o (in-list all-m)])
                  (if (eqv? (hash-ref o 'id -1) uid)
                      ms
                      (flmin ms (fast-dist2d fux-mu fuy-mu
                                             (exact->inexact (hash-ref o 'x 0.0))
                                             (exact->inexact (hash-ref o 'y 0.0)))))))
              (define mu-raw-cd (hash-ref u 'weapon-cooldown (hash-ref u 'weapon_cooldown 0.0)))
              (define mu-wcd (if (real? mu-raw-cd) (exact->inexact mu-raw-cd) 0.0))
              (set-add! wave3-handled-tags uid)
              (cond
                [(and (< (hash-ref u 'hp 100) 32) (>= h-cnt 4))
                 ;; Pull wounded Mutalisk cleanly to a bounded 7.2t regen ring (never 40t off-screen!)
                 (define mdx (fl- fux-mu ftx))
                 (define mdy (fl- fuy-mu fty))
                 (define md (flmax 0.1 (flsqrt (fl+ (fl* mdx mdx) (fl* mdy mdy)))))
                 (l34-emit-preserved! ctx (list 'kite uid
                                                (safe-coord (fl+ ftx (fl* 7.2 (fl/ mdx md))) ux)
                                                (safe-coord (fl+ fty (fl* 7.2 (fl/ mdy md))) uy)))]
                [(and (fl>= min-sep 1.35) (fl<= d-thor 3.60))
                 ;; Spread splash-proof (>= 1.35t) tightly inside 3.0t weapon reach: focus-fire 1 Thor
                 ;; when ready, hold-position on cooldown so Mutalisks never boid-clump or idle out of range!
                 (if (and (fl<= mu-wcd 0.15) (exact-integer? ftid) (> ftid 0))
                     (l34-emit-preserved! ctx (list 'attack-unit uid ftid))
                     (l34-emit-preserved! ctx (list 'hold-position uid)))]
                [else
                 (l34-emit-preserved! ctx (list 'move uid sx sy))])]
             [(< (hash-ref u 'hp 100) SC2-MUTALISK-KITE-HP-THRESH)
              (let-values ([(kx ky) (compute-kite-vector ux uy ex ey SC2-KITE-STEP-DISTANCE)])
                (l34-emit! ctx (list 'kite uid (l34-quantize-cell-2.5 ctx kx ux) (l34-quantize-cell-2.5 ctx ky uy))))]
             [else
              (l34-emit-engage-or-rally! ctx uid ux uy ex ey eid nearest-enemy-tank zergling-hold-off-pf-siege? tank-supporting-vs-static? unit-should-engage-target? u ut can-hit-target? edist2 target-enemy)])]
          [(banshee)
           ;; L47-P0-1b + L48-P0-1b + L49-W1 (Cloaked Banshee Harass & Static-Detector Wing Avoidance):
           ;; 1. Recognize ALL cloak states (`cloak=1/2/4`, `'cloaked`, `'cloaked-detected`, `'cloaked-allied`,
           ;;    `'cloak-banshee` buff).
           ;; 2. When NO mobile detector (`observer`/`overseer`/`raven`) is within `12.5t`:
           ;;    - If NO static detector (`spore-crawler`/`missile-turret`/`photon-cannon`) is within `12.5t`,
           ;;      actively chase & shred visible workers within `24.0t` (or push past TownHall into Fog!).
           ;;    - If static detector(s) exist within `22.0t` (e.g., corner Spore Crawler!), compute the exact
           ;;      safe stand-off radius (`11.2t` when enemy AA combat units like Queens guard the detector;
           ;;      `7.8t` once AA guards are dead -- safely outside `7.0t` Spore weapon range!) and arc around
           ;;      the static detector to shred safe-wing workers (`dist(w, det) >= safe-det-r - 5.5`) from
           ;;      `<= 6.0t` range without ever flying into detector fire!
           (define fux-b (exact->inexact ux))
           (define fuy-b (exact->inexact uy))
           (define b-buffs (hash-ref u 'buffs '()))
           (define b-cloak-v (hash-ref u 'cloak #f))
           (define b-cloaked?
             (or (eq? (hash-ref u 'cloaked? #f) #t)
                 (eq? (hash-ref u 'cloaked #f) #t)
                 (memv b-cloak-v '(1 2 4))
                 (memq b-cloak-v '(cloaked cloaked-detected cloaked-allied))
                 (and (list? b-buffs)
                      (for/or ([bf (in-list b-buffs)])
                        (or (eq? bf 'cloak-banshee) (eq? bf 'banshee-cloak) (eq? bf 'cloaked) (eqv? bf 7))))))
           (define b-mobile-det-near?
             (for/or ([e (in-list enemy-units)])
               (and (hash? e)
                    (not (p5-snapshot-entity? e))
                    (memq (fast-canonical-unit-sym (unit-type-sym e))
                          '(observer observer-siege-mode overseer overseer-siege-mode raven))
                    (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f))
                    (fl<= (fast-dist2d fux-b fuy-b
                                       (exact->inexact (hash-ref e 'x 9999.0))
                                       (exact->inexact (hash-ref e 'y 9999.0)))
                          12.5))))
           (define b-static-dets
             (for/list ([eb (in-list (combat-micro-ctx-enemy-bldgs ctx))]
                        #:when (and (hash? eb)
                                    (not (p5-snapshot-entity? eb))
                                    (memq (fast-canonical-structure-sym (unit-type-sym eb))
                                          '(missile-turret spore-crawler photon-cannon))
                                    (real? (hash-ref eb 'x #f)) (real? (hash-ref eb 'y #f))
                                    (fl<= (fast-dist2d fux-b fuy-b
                                                       (exact->inexact (hash-ref eb 'x 9999.0))
                                                       (exact->inexact (hash-ref eb 'y 9999.0)))
                                          22.0)))
               eb))
           (define b-static-det-close?
             (ormap (lambda (sd)
                      (fl<= (fast-dist2d fux-b fuy-b
                                         (exact->inexact (hash-ref sd 'x 9999.0))
                                         (exact->inexact (hash-ref sd 'y 9999.0)))
                            12.5))
                    b-static-dets))
           (define b-detector-near? (or b-mobile-det-near? b-static-det-close?))
           (define b-undetected-cloak? (and b-cloaked? (not b-detector-near?)))
           (define b-static-det-wing-mode?
             (and b-cloaked? (not b-mobile-det-near?) (pair? b-static-dets)))
           (define b-aa-near-det?
             (and b-static-det-wing-mode?
                  (for/or ([e (in-list enemy-units)])
                    (and (hash? e) (not (p5-snapshot-entity? e))
                         (memq (fast-canonical-unit-sym (unit-type-sym e))
                               '(queen marine stalker hydralisk viking-fighter phoenix corruptor mutalisk cyclone thor thor-ap))
                         (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f))
                         (let ([ex0 (exact->inexact (hash-ref e 'x 9999.0))]
                               [ey0 (exact->inexact (hash-ref e 'y 9999.0))])
                           (ormap (lambda (sd)
                                    (fl<= (fast-dist2d ex0 ey0
                                                       (exact->inexact (hash-ref sd 'x 9999.0))
                                                       (exact->inexact (hash-ref sd 'y 9999.0)))
                                          12.0))
                                  b-static-dets))))))
           (define b-safe-det-r (if b-aa-near-det? 11.2 7.8))
           (define b-pt-safe-from-dets?
             (lambda (px py)
               (for/and ([sd (in-list b-static-dets)])
                 (fl>= (fast-dist2d px py
                                    (exact->inexact (hash-ref sd 'x 9999.0))
                                    (exact->inexact (hash-ref sd 'y 9999.0)))
                       b-safe-det-r))))
           (define b-in-det-danger?
             (and b-static-det-wing-mode? (not (b-pt-safe-from-dets? fux-b fuy-b))))
           (define b-safe-wing-workers
             (if b-static-det-wing-mode?
                 (for/list ([e (in-list enemy-units)]
                            #:when (and (hash? e)
                                        (not (p5-snapshot-entity? e))
                                        (not (eq? (hash-ref e 'hallucination #f) #t))
                                        (memq (fast-canonical-unit-sym (unit-type-sym e))
                                              '(scv probe drone mule))
                                        (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f))
                                        (let ([ewx (exact->inexact (hash-ref e 'x 9999.0))]
                                              [ewy (exact->inexact (hash-ref e 'y 9999.0))])
                                          (for/and ([sd (in-list b-static-dets)])
                                            (fl>= (fast-dist2d ewx ewy
                                                               (exact->inexact (hash-ref sd 'x 9999.0))
                                                               (exact->inexact (hash-ref sd 'y 9999.0)))
                                                  (fl- b-safe-det-r 5.5))))))
                   e)
                 '()))
           (define b-enemy-th (l34-nearest-enemy-th ctx fux-b fuy-b 24.0))
           (define b-anchor-x (if b-enemy-th (exact->inexact (hash-ref b-enemy-th 'x p5-ex0)) p5-ex0))
           (define b-anchor-y (if b-enemy-th (exact->inexact (hash-ref b-enemy-th 'y p5-ey0)) p5-ey0))
           (define b-aa-near-self?
             (for/or ([e (in-list enemy-units)])
               (and (hash? e) (not (p5-snapshot-entity? e))
                    (memq (fast-canonical-unit-sym (unit-type-sym e))
                          '(queen marine stalker hydralisk viking-fighter phoenix corruptor mutalisk cyclone thor thor-ap))
                    (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f))
                    (fl<= (fast-dist2d fux-b fuy-b (exact->inexact (hash-ref e 'x 9999.0)) (exact->inexact (hash-ref e 'y 9999.0))) 11.0))))
           (define b-chase-workers
             (if b-undetected-cloak?
                 (for/list ([e (in-list enemy-units)]
                            #:when (and (hash? e)
                                        (not (p5-snapshot-entity? e))
                                        (not (eq? (hash-ref e 'hallucination #f) #t))
                                        (memq (fast-canonical-unit-sym (unit-type-sym e))
                                              '(scv probe drone mule))
                                        (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f))
                                        (let ([ewx (exact->inexact (hash-ref e 'x 9999.0))]
                                              [ewy (exact->inexact (hash-ref e 'y 9999.0))])
                                          ;; L48-P0-1b: Widen undetected-cloak Banshee worker-chase
                                          ;; radius `14.0t -> 24.0t` so evacuated Drones can never outrun them!
                                          (or (fl<= (fast-dist2d fux-b fuy-b ewx ewy) 24.0)
                                              (and (fl<= (fast-dist2d fux-b fuy-b b-anchor-x b-anchor-y) 28.0)
                                                   (fl<= (fast-dist2d b-anchor-x b-anchor-y ewx ewy) 24.0))))))
                   e)
                 '()))
           (define b-fog-d (fast-dist2d fux-b fuy-b b-anchor-x b-anchor-y))
           (cond
             [b-in-det-danger?
              ;; Step radially outside the static detector's safe stand-off radius (`safe-det-r + 0.7`)!
              (define near-sd
                (argmin (lambda (sd)
                          (fast-dist2d fux-b fuy-b
                                       (exact->inexact (hash-ref sd 'x ex))
                                       (exact->inexact (hash-ref sd 'y ey))))
                        b-static-dets))
              (define sdx (exact->inexact (hash-ref near-sd 'x ex)))
              (define sdy (exact->inexact (hash-ref near-sd 'y ey)))
              (define vx (fl- fux-b sdx))
              (define vy (fl- fuy-b sdy))
              (define vl (flmax 0.1 (flsqrt (fl+ (fl* vx vx) (fl* vy vy)))))
              (define out-x (safe-coord (fl+ sdx (fl* (fl+ b-safe-det-r 0.7) (fl/ vx vl))) ux))
              (define out-y (safe-coord (fl+ sdy (fl* (fl+ b-safe-det-r 0.7) (fl/ vy vl))) uy))
              (set-add! wave3-handled-tags uid)
              (l34-emit-preserved! ctx (list 'move uid out-x out-y))]
             [(and b-static-det-wing-mode? (pair? b-safe-wing-workers))
              (define best-sw
                (argmin (lambda (ew)
                          (define ewx (exact->inexact (hash-ref ew 'x ux)))
                          (define ewy (exact->inexact (hash-ref ew 'y uy)))
                          (define d-u (fast-dist2d fux-b fuy-b ewx ewy))
                          (define min-sd-d
                            (for/fold ([md +inf.0]) ([sd (in-list b-static-dets)])
                              (flmin md (fast-dist2d ewx ewy
                                                     (exact->inexact (hash-ref sd 'x 9999.0))
                                                     (exact->inexact (hash-ref sd 'y 9999.0))))))
                          ;; Prefer workers farthest from the static detector and closest to our weapon range!
                          (fl- (fl+ d-u (fl* 0.25 (exact->inexact (unit-total-hp-and-shield ew))))
                               (fl* 1.4 min-sd-d)))
                        b-safe-wing-workers))
              (define swx (exact->inexact (hash-ref best-sw 'x ux)))
              (define swy (exact->inexact (hash-ref best-sw 'y uy)))
              (define d-sw (fast-dist2d fux-b fuy-b swx swy))
              (set-add! wave3-handled-tags uid)
              (cond
                [(fl<= d-sw 5.9)
                 (l34-emit-preserved! ctx (list 'attack-unit uid (hash-ref best-sw 'id eid)))]
                [else
                 ;; Compute safe firing anchor opposite the nearest static detector (`>= safe-det-r` from sd,
                 ;; `<= 5.4t` from `best-sw`) and arc around the detector if the direct chord crosses inside!
                 (define near-sd
                   (argmin (lambda (sd)
                             (fast-dist2d swx swy
                                          (exact->inexact (hash-ref sd 'x ex))
                                          (exact->inexact (hash-ref sd 'y ey))))
                           b-static-dets))
                 (define sdx (exact->inexact (hash-ref near-sd 'x ex)))
                 (define sdy (exact->inexact (hash-ref near-sd 'y ey)))
                 (define ox (fl- swx sdx))
                 (define oy (fl- swy sdy))
                 (define ol (flmax 0.1 (flsqrt (fl+ (fl* ox ox) (fl* oy oy)))))
                 (define need-r (flmax 0.5 (fl- (fl+ b-safe-det-r 0.6) ol)))
                 (define fire-x (safe-coord (fl+ swx (fl* (flmin 5.2 need-r) (fl/ ox ol))) swx))
                 (define fire-y (safe-coord (fl+ swy (fl* (flmin 5.2 need-r) (fl/ oy ol))) swy))
                 ;; Check if midpoint from Banshee to `fire-pt` dips inside `b-safe-det-r` of `near-sd`:
                 (define mid-x (fl* 0.5 (fl+ fux-b fire-x)))
                 (define mid-y (fl* 0.5 (fl+ fuy-b fire-y)))
                 (define-values (wp-x wp-y)
                   (if (fl< (fast-dist2d mid-x mid-y sdx sdy) b-safe-det-r)
                       (let* ([mx (fl- mid-x sdx)]
                              [my (fl- mid-y sdy)]
                              [ml (flmax 0.1 (flsqrt (fl+ (fl* mx mx) (fl* my my))))])
                         (values (safe-coord (fl+ sdx (fl* (fl+ b-safe-det-r 1.2) (fl/ mx ml))) fire-x)
                                 (safe-coord (fl+ sdy (fl* (fl+ b-safe-det-r 1.2) (fl/ my ml))) fire-y)))
                       (values fire-x fire-y)))
                 (l34-emit-preserved! ctx (list 'move uid wp-x wp-y))])]
             [(and b-undetected-cloak? (pair? b-chase-workers))
              (define best-bw
                (argmin (lambda (ew)
                          (define d (fast-dist2d fux-b fuy-b
                                                 (exact->inexact (hash-ref ew 'x ux))
                                                 (exact->inexact (hash-ref ew 'y uy))))
                          (fl+ (fl* 0.35 (exact->inexact (unit-total-hp-and-shield ew))) d))
                        b-chase-workers))
              (set-add! wave3-handled-tags uid)
              (l34-emit-preserved! ctx (list 'attack-unit uid (hash-ref best-bw 'id eid)))]
             [(and live-obs?
                   (or b-undetected-cloak? (and (not b-detector-near?) (not b-aa-near-self?)))
                   (null? b-chase-workers)
                   (<= (length combat-units) 4)
                   b-enemy-th
                   (fl<= b-fog-d 24.0))
              (define-values (push-x push-y) (l34-th-backside-fog-xy ctx fux-b fuy-b b-anchor-x b-anchor-y 5.8))
              (set-add! wave3-handled-tags uid)
              (l34-emit-preserved! ctx (list 'move uid push-x push-y))]
             [else
              (define mirrored-acts
                (if has-tbrain-acts?
                    (let ([raw-ma (hash-ref tbrain-unit-actions uid '())])
                      (if (and (pair? raw-ma)
                               (combat-micro-ctx-enemy-within-14-of-th? ctx))
                          (filter (lambda (ma) (not (and (pair? ma) (eq? (car ma) 'kite)))) raw-ma)
                          raw-ma))
                    '()))
              (if (not (null? mirrored-acts))
                  (for ([ma (in-list mirrored-acts)])
                    (if (and (combat-micro-ctx-enemy-within-14-of-th? ctx)
                             (pair? ma)
                             (memq (car ma) '(attack-unit attack-pos)))
                        (l34-emit-preserved! ctx ma)
                        (l34-emit! ctx ma)))
                  (l34-emit-engage-or-rally! ctx uid ux uy ex ey eid nearest-enemy-tank zergling-hold-off-pf-siege? tank-supporting-vs-static? unit-should-engage-target? u ut can-hit-target? edist2 target-enemy))])]
          [(hellion)
           ;; L44-P0-1b + L45-P0-1b (`ro04` Blue-Flame Hellion Runby):
           ;; 1. When raiding a mineral line (`>= 6` workers `<= 14t`), `MOVE 16` into the mineral
           ;;    pocket (`<= 3.8t`) with a `±3.5t` perpendicular flank waypoint whenever a body-blocking
           ;;    ground defender (`queen`/`zealot`/`roach`/`spine-crawler`/`marauder`/`stalker`) sits
           ;;    within `<= 2.6t` of the direct path from Hellion `(ux, uy)` to `(tx, ty)`!
           ;; 2. When a small Hellion runby pack (`<= 8` combat units, workers still in Fog beyond `10t`
           ;;    sight!) sits within `<= 22t` of `(enemy-x, enemy-y)` / enemy TH with ONLY `<= 3` slow
           ;;    front blockers (e.g. 2 Queens at `dx=+2.8` guarding 16 Drones at `dx=-3.2`), flank
           ;;    around the blockers into the mineral line instead of stopping to trade 113 attacks into Queens!
           (define fux-h (exact->inexact ux))
           (define fuy-h (exact->inexact uy))
           (define-values (h-wcnt h-wsx h-wsy h-min-wd h-blockers h-other-combat)
             (for/fold ([wc 0] [sx 0.0] [sy 0.0] [md +inf.0] [blks '()] [oc 0])
                       ([ew (in-list enemy-units)]
                        #:when (and (hash? ew)
                                    (not (p5-snapshot-entity? ew))
                                    (not (eq? (hash-ref ew 'hallucination #f) #t))
                                    (real? (hash-ref ew 'x #f)) (real? (hash-ref ew 'y #f))))
               (define ec (fast-canonical-unit-sym (unit-type-sym ew)))
               (define ewx (exact->inexact (hash-ref ew 'x ux)))
               (define ewy (exact->inexact (hash-ref ew 'y uy)))
               (define d (fast-dist2d fux-h fuy-h ewx ewy))
               (cond
                 [(and (memq ec '(scv probe drone mule)) (fl<= d 14.0))
                  (values (add1 wc) (fl+ sx ewx) (fl+ sy ewy) (flmin md d) blks oc)]
                 [(and (fl<= d 14.0)
                       (memq ec '(queen roach zealot marauder stalker spine-crawler ravager immortal)))
                  (values wc sx sy md (cons ew blks) oc)]
                 [(and (fl<= d 14.0)
                       (combat-unit-record? ew)
                       (not (memq ec '(overlord overlord-transport overseer observer larva egg))))
                  (values wc sx sy md blks (add1 oc))]
                 [else
                  (values wc sx sy md blks oc)])))
           (define (hellion-flank-waypoint tx0 ty0)
             (define vx (fl- tx0 fux-h))
             (define vy (fl- ty0 fuy-h))
             (define vlen2 (fl+ (fl* vx vx) (fl* vy vy)))
             (if (or (null? h-blockers) (fl<= vlen2 1.0))
                 (values (safe-coord tx0 ux) (safe-coord ty0 uy))
                 (let* ([vlen (flsqrt vlen2)]
                        [nx (fl/ (fl- vy) vlen)]
                        [ny (fl/ vx vlen)]
                        [on-path-blks
                         (for/list ([b (in-list h-blockers)]
                                    #:when (let* ([bx (exact->inexact (hash-ref b 'x ux))]
                                                  [by (exact->inexact (hash-ref b 'y uy))]
                                                  [px (fl- bx fux-h)]
                                                  [py (fl- by fuy-h)]
                                                  [t (fl/ (fl+ (fl* px vx) (fl* py vy)) vlen2)])
                                             (and (fl>= t 0.05) (fl<= t 0.92)
                                                  (let* ([cx (fl+ fux-h (fl* t vx))]
                                                         [cy (fl+ fuy-h (fl* t vy))]
                                                         [pd (fast-dist2d bx by cx cy)])
                                                    (fl<= pd 2.6)))))
                           b)])
                   (if (null? on-path-blks)
                       (values (safe-coord tx0 ux) (safe-coord ty0 uy))
                       (let* ([nb (exact->inexact (length on-path-blks))]
                              [bcx (fl/ (for/sum ([b (in-list on-path-blks)]) (exact->inexact (hash-ref b 'x ux))) nb)]
                              [bcy (fl/ (for/sum ([b (in-list on-path-blks)]) (exact->inexact (hash-ref b 'y uy))) nb)]
                              ;; L46-P0-1b (`ro04` 5/6 -> 6+ PASS): Push forward-arc flank `+0.8t` deeper
                              ;; behind the mineral line (`4.0t` forward + `±3.8t` perpendicular) around
                              ;; body-blocking Queens!
                              [fx-hat (fl/ vx vlen)]
                              [fy-hat (fl/ vy vlen)]
                              [fwd-step (flmin 4.0 (flmax 0.0 (fl- (fast-dist2d bcx bcy tx0 ty0) 0.3)))]
                              [ax0 (fl+ bcx (fl* fwd-step fx-hat))]
                              [ay0 (fl+ bcy (fl* fwd-step fy-hat))]
                              [p1x (safe-coord (fl+ ax0 (fl* 3.8 nx)) tx0)]
                              [p1y (safe-coord (fl+ ay0 (fl* 3.8 ny)) ty0)]
                              [p2x (safe-coord (fl- ax0 (fl* 3.8 nx)) tx0)]
                              [p2y (safe-coord (fl- ay0 (fl* 3.8 ny)) ty0)]
                              [min-d1 (for/fold ([m +inf.0]) ([b (in-list h-blockers)])
                                        (flmin m (fast-dist2d p1x p1y
                                                              (exact->inexact (hash-ref b 'x 9999.0))
                                                              (exact->inexact (hash-ref b 'y 9999.0)))))]
                              [min-d2 (for/fold ([m +inf.0]) ([b (in-list h-blockers)])
                                        (flmin m (fast-dist2d p2x p2y
                                                              (exact->inexact (hash-ref b 'x 9999.0))
                                                              (exact->inexact (hash-ref b 'y 9999.0)))))])
                         (cond
                           [(fl> (fl- min-d1 min-d2) 0.4) (values p1x p1y)]
                           [(fl> (fl- min-d2 min-d1) 0.4) (values p2x p2y)]
                           [(even? uid) (values p1x p1y)]
                           [else (values p2x p2y)]))))))
           (define h-fog-th-near
             (and live-obs?
                  (< h-wcnt 6)
                  (<= (length combat-units) 8)
                  (for/first ([eb (in-list (combat-micro-ctx-enemy-bldgs ctx))]
                              #:when (and (hash? eb)
                                          (memq (fast-canonical-structure-sym (unit-type-sym eb))
                                                '(hatchery lair hive nexus command-center orbital-command planetary-fortress))
                                          (real? (hash-ref eb 'x #f)) (real? (hash-ref eb 'y #f))
                                          (fl<= (fast-dist2d fux-h fuy-h
                                                             (exact->inexact (hash-ref eb 'x 9999.0))
                                                             (exact->inexact (hash-ref eb 'y 9999.0)))
                                                22.0)))
                    eb)))
           (define h-fog-tx (if h-fog-th-near (exact->inexact (hash-ref h-fog-th-near 'x p5-ex0)) p5-ex0))
           (define h-fog-ty (if h-fog-th-near (exact->inexact (hash-ref h-fog-th-near 'y p5-ey0)) p5-ey0))
           (define h-fog-d (fast-dist2d fux-h fuy-h h-fog-tx h-fog-ty))
           (define h-pack-mostly-hellions?
             (and (<= (length combat-units) 8)
                  (>= (count (lambda (cu) (and (hash? cu) (eq? (unit-type-sym cu) 'hellion))) combat-units)
                      (max 1 (quotient (length combat-units) 2)))))
           (define h-target-worker?
             (and (memq (fast-canonical-unit-sym etype) '(scv probe drone mule)) #t))
           (cond
             [(and (>= h-wcnt 6)
                   (or (fl> h-min-wd 3.2)
                       (not h-target-worker?)))
              (define hwcx (fl/ h-wsx (exact->inexact h-wcnt)))
              (define hwcy (fl/ h-wsy (exact->inexact h-wcnt)))
              (define-values (fx-wp fy-wp) (hellion-flank-waypoint hwcx hwcy))
              (set-add! wave3-handled-tags uid)
              (l34-emit-preserved! ctx (list 'move uid fx-wp fy-wp))]
             [(and live-obs?
                   (< h-wcnt 6)
                   h-pack-mostly-hellions?
                   (<= (length h-blockers) 3)
                   (= h-other-combat 0)
                   (or (pair? h-blockers) h-fog-th-near)
                   (fl<= h-fog-d 24.0))
              (define-values (hb-tx hb-ty)
                (if h-fog-th-near
                    (l34-th-backside-fog-xy ctx fux-h fuy-h h-fog-tx h-fog-ty 5.5)
                    (values h-fog-tx h-fog-ty)))
              (define-values (fx-wp fy-wp) (hellion-flank-waypoint hb-tx hb-ty))
              (set-add! wave3-handled-tags uid)
              (l34-emit-preserved! ctx (list 'move uid fx-wp fy-wp))]
             [(and (>= h-wcnt 3) h-target-worker? eid (fl<= edist2 36.0))
              (set-add! wave3-handled-tags uid)
              (l34-emit-preserved! ctx (list 'attack-unit uid eid))]
             [else
              (l34-emit-engage-or-rally! ctx uid ux uy ex ey eid nearest-enemy-tank zergling-hold-off-pf-siege? tank-supporting-vs-static? unit-should-engage-target? u ut can-hit-target? edist2 target-enemy)])]
          [(zergling)
           ;; L48-W2 (Zero-Trickle `< 6` Zergling Perimeter Hold vs Worker Rush, `r14` / `#5140006`):
           ;; Never trickle `< 6` Zerglings `2`-by-`2` up the ramp into `>= 6` kiting Probes!
           ;; Hold tightly inside the main/natural defensive perimeter behind Hatchery until
           ;; `>= 6` Zerglings accumulate (or a ready Spine Crawler is actively covering Probes
           ;; inside `<= 7.0t` of TownHall)!
           (define l-rush-st (combat-micro-ctx-rush-defense-state ctx))
           (define total-ally-lings-l34
             (count (lambda (cu)
                      (and (hash? cu)
                           (eq? (fast-canonical-unit-sym (unit-type-sym cu)) 'zergling)))
                    combat-units))
           (define has-ready-spine-l34?
             (if has-fp?
                 (> (fp-ally-count fp 'spine-crawler) 0)
                 (ormap (lambda (b)
                          (and (hash? b)
                               (eq? (fast-canonical-structure-sym (unit-type-sym b)) 'spine-crawler)
                               (>= (hash-ref b 'build-progress 1.0) SC2-BUILD-COMPLETE-PROGRESS)))
                        (or (combat-micro-ctx-ally-bldgs ctx) '()))))
           (define l-hold-latched?
             (and live-obs?
                  p5-has-owned-home-th?
                  (< total-ally-lings-l34 6)
                  (hash? l-rush-st)
                  (<= frame (hash-ref l-rush-st 'ling-hold-until -1))))
           (define l-hold-local?
             (and live-obs?
                  p5-has-owned-home-th?
                  (< total-ally-lings-l34 6)
                  (not l-hold-latched?)
                  (let-values ([(ew-cnt ec-cnt ew-in-main?)
                                (for/fold ([wc 0] [cc 0] [inm? #f]) ([e (in-list enemy-units)])
                                  (if (and (hash? e)
                                           (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f)))
                                      (let ([d (fast-dist2d fbase-x fbase-y
                                                            (exact->inexact (hash-ref e 'x 9999.0))
                                                            (exact->inexact (hash-ref e 'y 9999.0)))])
                                        (if (<= d 32.0)
                                            (if (memq (fast-canonical-unit-sym (unit-type-sym e)) '(probe scv drone))
                                                (values (add1 wc) cc (or inm? (<= d 7.0)))
                                                (if (combat-unit-record? e)
                                                    (values wc (add1 cc) inm?)
                                                    (values wc cc inm?)))
                                            (values wc cc inm?)))
                                      (values wc cc inm?)))])
                    (and (>= ew-cnt 6)
                         (= ec-cnt 0)
                         (not (and has-ready-spine-l34? ew-in-main?))))))
           (cond
             [(or l-hold-latched? l-hold-local?)
              ;; L48-W3c: `< 6` Zerglings DEFEND against any enemy worker inside `<= 7.5t` of our
              ;; TownHall (`attack-unit`) instead of retreating while Drones die, and ONLY hold at
              ;; `(hx, hy)` when no enemy worker is inside `<= 7.5t` (e.g., Probes hovering on ramp)!
              (define-values (best-ew _bd)
                (for/fold ([best #f] [best-d +inf.0]) ([e (in-list enemy-units)])
                  (if (and (hash? e)
                           (> (hash-ref e 'id 0) 0)
                           (memq (fast-canonical-unit-sym (unit-type-sym e)) '(probe scv drone))
                           (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f)))
                      (let* ([eex (exact->inexact (hash-ref e 'x 9999.0))]
                             [eey (exact->inexact (hash-ref e 'y 9999.0))]
                             [d-u (fast-dist2d (exact->inexact ux) (exact->inexact uy) eex eey)]
                             [d-b (fast-dist2d fbase-x fbase-y eex eey)])
                        (if (and (<= d-b 7.5) (< d-u best-d))
                            (values e d-u)
                            (values best best-d)))
                      (values best best-d))))
              (set-add! wave3-handled-tags uid)
              (cond
                [best-ew
                 (l34-emit-preserved! ctx (list 'attack-unit uid (hash-ref best-ew 'id 0)))]
                [else
                 (define hold-pt (and (hash? l-rush-st) (hash-ref l-rush-st 'ling-hold-pt #f)))
                 (define-values (hx hy)
                   (if (pair? hold-pt)
                       (values (safe-coord (car hold-pt) fbase-x) (safe-coord (cdr hold-pt) fbase-y))
                       (let* ([dx (fl- fbase-x (exact->inexact ex))]
                              [dy (fl- fbase-y (exact->inexact ey))]
                              [d (flmax 1.0 (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))])
                         (values (safe-coord (fl+ fbase-x (fl* 3.5 (fl/ dx d))) fbase-x)
                                 (safe-coord (fl+ fbase-y (fl* 3.5 (fl/ dy d))) fbase-y)))))
                 (l34-emit-preserved! ctx (list 'move uid hx hy))])]
             [else
              (l34-emit-engage-or-rally! ctx uid ux uy ex ey eid nearest-enemy-tank zergling-hold-off-pf-siege? tank-supporting-vs-static? unit-should-engage-target? u ut can-hit-target? edist2 target-enemy)])]
          [(zealot)
           ;; L48-W3 (`r16` Protoss Pocket Zealot #1 Leash): While `< 2` Zealots exist during a
           ;; pure `>= 6`-worker / kiting rush, leash Zealot #1 tightly inside the mineral-line
           ;; pocket (`<= 6.5t` of Nexus, attacking closest Probe `<= 2.5t`) so solo Zealot #1
           ;; guards pinned miners until `>= 2` Chrono'd Zealots pop and sweep!
           (define z-rush-st (combat-micro-ctx-rush-defense-state ctx))
           (define total-ally-zealots-l34
             (count (lambda (cu)
                      (and (hash? cu)
                           (eq? (fast-canonical-unit-sym (unit-type-sym cu)) 'zealot)))
                    combat-units))
           (define z-pocket-latched?
             (and live-obs?
                  p5-has-owned-home-th?
                  (< total-ally-zealots-l34 2)
                  (hash? z-rush-st)
                  (<= frame (hash-ref z-rush-st 'zealot-pocket-until -1))))
           (define z-pocket-local?
             (and live-obs?
                  p5-has-owned-home-th?
                  (< total-ally-zealots-l34 2)
                  (not z-pocket-latched?)
                  (let-values ([(ew-cnt ec-cnt)
                                (for/fold ([wc 0] [cc 0]) ([e (in-list enemy-units)])
                                  (if (and (hash? e)
                                           (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f))
                                           (<= (fast-dist2d fbase-x fbase-y
                                                            (exact->inexact (hash-ref e 'x 9999.0))
                                                            (exact->inexact (hash-ref e 'y 9999.0)))
                                               32.0))
                                      (if (memq (fast-canonical-unit-sym (unit-type-sym e)) '(probe scv drone))
                                          (values (add1 wc) cc)
                                          (if (combat-unit-record? e)
                                              (values wc (add1 cc))
                                              (values wc cc)))
                                      (values wc cc)))])
                    (and (>= ew-cnt 6) (= ec-cnt 0)))))
           (define z-solo-melee-flood-hold?
             (and live-obs?
                  p5-has-owned-home-th?
                  (< (length combat-units) 2)
                  (not z-pocket-latched?)
                  (not z-pocket-local?)
                  (>= (for/sum ([e (in-list enemy-units)]
                                #:when (and (hash? e)
                                            (eq? (fast-canonical-unit-sym (unit-type-sym e)) 'zergling)
                                            (not (p5-snapshot-entity? e))
                                            (not (eq? (hash-ref e 'hallucination #f) #t))
                                            (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f))
                                            (<= (fast-dist2d fbase-x fbase-y
                                                             (exact->inexact (hash-ref e 'x 9999.0))
                                                             (exact->inexact (hash-ref e 'y 9999.0)))
                                                32.0)))
                        1)
                      4)))
           (cond
             [(or z-pocket-latched? z-pocket-local?)
              ;; L49-W1: Match Phase 2 -- defend ANY enemy worker inside `<= 7.5t` of our Nexus so
              ;; Zealot #1 guards pinned Probes across the whole mineral line until Zealot #2 pops!
              (define-values (best-ew _bd)
                (for/fold ([best #f] [best-d +inf.0]) ([e (in-list enemy-units)])
                  (if (and (hash? e)
                           (> (hash-ref e 'id 0) 0)
                           (memq (fast-canonical-unit-sym (unit-type-sym e)) '(probe scv drone))
                           (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f)))
                      (let* ([eex (exact->inexact (hash-ref e 'x 9999.0))]
                             [eey (exact->inexact (hash-ref e 'y 9999.0))]
                             [d-u (fast-dist2d (exact->inexact ux) (exact->inexact uy) eex eey)]
                             [d-b (fast-dist2d fbase-x fbase-y eex eey)])
                        (if (and (<= d-b 7.5) (< d-u best-d))
                            (values e d-u)
                            (values best best-d)))
                      (values best best-d))))
              (set-add! wave3-handled-tags uid)
              (cond
                [best-ew
                 (l34-emit-preserved! ctx (list 'attack-unit uid (hash-ref best-ew 'id 0)))]
                [else
                 (define zpt (and (hash? z-rush-st) (hash-ref z-rush-st 'zealot-pocket-pt #f)))
                 (define-values (zx zy)
                   (if (pair? zpt)
                       (values (safe-coord (car zpt) fbase-x) (safe-coord (cdr zpt) fbase-y))
                       (let* ([dx (fl- fbase-x (exact->inexact ex))]
                              [dy (fl- fbase-y (exact->inexact ey))]
                              [d (flmax 1.0 (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))])
                         (values (safe-coord (fl+ fbase-x (fl* 3.5 (fl/ dx d))) fbase-x)
                                 (safe-coord (fl+ fbase-y (fl* 3.5 (fl/ dy d))) fbase-y)))))
                 (l34-emit-preserved! ctx (list 'move uid zx zy))])]
             [z-solo-melee-flood-hold?
              ;; Solo early melee defender tether: NEVER push a lone Zealot (`< 2` defenders)
              ;; out past the mineral line / choke into `>= 4` enemy Zerglings to die solo!
              ;; Engage ONLY Zerglings inside the mineral-line pocket (`<= 7.5t` of Nexus) or
              ;; where `>= 4` friendly workers are already assisting (`<= 4.5t`); otherwise tether
              ;; and hold inside the mineral-line pocket until reinforced (`>= 2` defenders).
              (define home-workers
                (for/list ([au (in-list (combat-micro-ctx-ally-units ctx))]
                           #:when (and (hash? au)
                                       (memq (fast-canonical-unit-sym (unit-type-sym au)) '(probe scv drone))
                                       (real? (hash-ref au 'x #f)) (real? (hash-ref au 'y #f))
                                       (<= (fast-dist2d fbase-x fbase-y
                                                        (exact->inexact (hash-ref au 'x 9999.0))
                                                        (exact->inexact (hash-ref au 'y 9999.0)))
                                           16.0)))
                  au))
              (define-values (best-ling _bld)
                (for/fold ([best #f] [best-d +inf.0]) ([e (in-list enemy-units)])
                  (if (and (hash? e)
                           (> (hash-ref e 'id 0) 0)
                           (combat-unit-record? e)
                           (not (p5-snapshot-entity? e))
                           (not (eq? (hash-ref e 'hallucination #f) #t))
                           (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f)))
                      (let* ([eex (exact->inexact (hash-ref e 'x 9999.0))]
                             [eey (exact->inexact (hash-ref e 'y 9999.0))]
                             [d-b (fast-dist2d fbase-x fbase-y eex eey)]
                             [workers-assisting?
                              (>= (for/sum ([w (in-list home-workers)]
                                            #:when (<= (fast-dist2d eex eey
                                                                    (exact->inexact (hash-ref w 'x 9999.0))
                                                                    (exact->inexact (hash-ref w 'y 9999.0)))
                                                       4.5))
                                    1)
                                  4)]
                             [d-u (fast-dist2d (exact->inexact ux) (exact->inexact uy) eex eey)])
                        (if (and (or (<= d-b 7.5) workers-assisting?)
                                 (< d-u best-d))
                            (values e d-u)
                            (values best best-d)))
                      (values best best-d))))
              (set-add! wave3-handled-tags uid)
              (cond
                [best-ling
                 (l34-emit-preserved! ctx (list 'attack-unit uid (hash-ref best-ling 'id 0)))]
                [else
                 (define zpt (and (hash? z-rush-st) (hash-ref z-rush-st 'zealot-pocket-pt #f)))
                 (define near-min-workers
                   (filter (lambda (w)
                             (<= (fast-dist2d fbase-x fbase-y
                                              (exact->inexact (hash-ref w 'x 9999.0))
                                              (exact->inexact (hash-ref w 'y 9999.0)))
                                 10.0))
                           home-workers))
                 (define-values (zx zy)
                   (cond
                     [(pair? zpt)
                      (values (safe-coord (car zpt) fbase-x) (safe-coord (cdr zpt) fbase-y))]
                     [(pair? near-min-workers)
                      (define wn (exact->inexact (length near-min-workers)))
                      (define wcx (/ (for/fold ([sx 0.0]) ([w (in-list near-min-workers)])
                                       (fl+ sx (exact->inexact (hash-ref w 'x fbase-x))))
                                     wn))
                      (define wcy (/ (for/fold ([sy 0.0]) ([w (in-list near-min-workers)])
                                       (fl+ sy (exact->inexact (hash-ref w 'y fbase-y))))
                                     wn))
                      (define dw (fast-dist2d fbase-x fbase-y wcx wcy))
                      (if (fl<= dw 5.5)
                          (values (safe-coord wcx fbase-x) (safe-coord wcy fbase-y))
                          (let ([sc (fl/ 5.5 (flmax 1.0 dw))])
                            (values (safe-coord (fl+ fbase-x (fl* sc (fl- wcx fbase-x))) fbase-x)
                                    (safe-coord (fl+ fbase-y (fl* sc (fl- wcy fbase-y))) fbase-y))))]
                     [else
                      (let* ([dx (fl- fbase-x (exact->inexact ex))]
                             [dy (fl- fbase-y (exact->inexact ey))]
                             [d (flmax 1.0 (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))])
                        (values (safe-coord (fl+ fbase-x (fl* 3.5 (fl/ dx d))) fbase-x)
                                (safe-coord (fl+ fbase-y (fl* 3.5 (fl/ dy d))) fbase-y)))]))
                 (if (fl<= (fast-dist2d (exact->inexact ux) (exact->inexact uy) zx zy) 1.5)
                     (l34-emit-preserved! ctx (list 'hold-position uid))
                     (l34-emit-preserved! ctx (list 'move uid zx zy)))])]
             [else
              (l34-emit-engage-or-rally! ctx uid ux uy ex ey eid nearest-enemy-tank zergling-hold-off-pf-siege? tank-supporting-vs-static? unit-should-engage-target? u ut can-hit-target? edist2 target-enemy)])]
          [else
           ;; Dual-patch (4.10 / 5.0.14) Hydralisk Lunge (`4109`) + 3.6s lingering Microbial Shroud (`4111`):
           ;; Strictly gated on `(sc2-ability-live-available? 4109)` (zero calls on 4.10!).
           ;; Fires ONLY to (a) dodge incoming Purification Nova / Psi Storm / Corrosive Bile splash, OR
           ;; (b) gap-close onto ranged enemies under active/lingering Microbial Shroud with strict
           ;; Main-Army Negative Guard (never lunging outnumbered or into Sieged Tank / Colossus lines!).
           (define hydra-dodge-handled?
             (and (eq? ut 'hydralisk)
                  (sc2-ability-live-available? 4109)
                  (or (not live-upgrades-tracked?)
                      (l34-has-upgrade? ctx 'hydralisk-frenzy)
                      (l34-has-upgrade? ctx 'frenzy))
                  (let* ([u-buffs (hash-ref u 'buffs '())]
                         [already-frenzied?
                          (and (list? u-buffs)
                               (or (memq 'hydralisk-frenzy u-buffs)
                                   (memq 'frenzy u-buffs)
                                   (memv 298 u-buffs)))]
                         [fux-h (exact->inexact ux)]
                         [fuy-h (exact->inexact uy)]
                         [eff-list (or (combat-micro-ctx-effects ctx) '())]
                         [shroud-ht
                          (and (hash? p5-splash-st-root)
                               (hash-ref! p5-splash-st-root 'hydra-shroud-until-ht make-hasheqv))]
                         [in-shroud-now?
                          (or (and (list? u-buffs)
                                   (or (memq 'microbial-shroud u-buffs)
                                       (memq 'amorphous-armorcloud u-buffs)
                                       (memv 297 u-buffs)
                                       (memv 299 u-buffs)))
                              (for/or ([ef (in-list eff-list)])
                                (and (hash? ef)
                                     (let ([et (hash-ref ef 'type (hash-ref ef 'effect-id #f))])
                                       (or (memq et '(microbial-shroud amorphous-armorcloud))
                                           (memv et '(12 4111))))
                                     (real? (hash-ref ef 'x #f))
                                     (real? (hash-ref ef 'y #f))
                                     (fl<= (fast-dist2d fux-h fuy-h
                                                        (exact->inexact (hash-ref ef 'x 9999.0))
                                                        (exact->inexact (hash-ref ef 'y 9999.0)))
                                           (exact->inexact (hash-ref ef 'radius 3.6))))))]
                         [_ (when (and in-shroud-now? shroud-ht)
                              (hash-set! shroud-ht uid (+ frame (SC2-SECONDS->FRAMES 3.6))))]
                         [shroud-covered?
                          (or in-shroud-now?
                              (and shroud-ht
                                   (<= frame (hash-ref shroud-ht uid -10))))]
                         [splash-hazard-pt
                          (or (for/or ([eu (in-list enemy-units)])
                                (and (hash? eu)
                                     (memq (unit-type-sym eu) '(disruptor-phased purification-nova))
                                     (real? (hash-ref eu 'x #f))
                                     (real? (hash-ref eu 'y #f))
                                     (let ([hx (exact->inexact (hash-ref eu 'x 9999.0))]
                                           [hy (exact->inexact (hash-ref eu 'y 9999.0))])
                                       (and (fl<= (fast-dist2d fux-h fuy-h hx hy) 3.8)
                                            (cons hx hy)))))
                              (for/or ([ef (in-list eff-list)])
                                (and (hash? ef)
                                     (let ([et (hash-ref ef 'type (hash-ref ef 'effect-id #f))])
                                       (or (memq et '(psi-storm psionic-storm corrosive-bile purification-nova nuke-persistent))
                                           (memv et '(1 7 10 11))))
                                     (real? (hash-ref ef 'x #f))
                                     (real? (hash-ref ef 'y #f))
                                     (let ([hx (exact->inexact (hash-ref ef 'x 9999.0))]
                                           [hy (exact->inexact (hash-ref ef 'y 9999.0))]
                                           [hr (exact->inexact (hash-ref ef 'radius 1.75))])
                                       (and (fl<= (fast-dist2d fux-h fuy-h hx hy) (fl+ hr 1.25))
                                            (cons hx hy))))))]
                         [eff-hr (fl+ 5.0 (if (l34-has-upgrade? ctx 'grooved-spines) 1.0 0.0))]
                         [d-tgt-h (fast-dist2d fux-h fuy-h (exact->inexact ex) (exact->inexact ey))]
                         [est-h (fast-unit-combat-stats etype)]
                         [tgt-ranged?
                          (and (hash? est-h)
                               (or (fl> (exact->inexact (hash-ref est-h 'ground-range 0.0)) 2.0)
                                   (fl> (exact->inexact (hash-ref est-h 'air-range 0.0)) 2.0)))]
                         [heavy-splash-cnt
                          (for/sum ([eu (in-list enemy-units)]
                                    #:when (and (hash? eu)
                                                (not (p5-snapshot-entity? eu))
                                                (or (memq (unit-type-sym eu)
                                                          '(siege-tank-sieged colossus lurker-burrowed
                                                            lurker-mp-burrowed archon baneling))
                                                    (memq (fast-canonical-unit-sym (unit-type-sym eu))
                                                          '(colossus archon baneling)))
                                                (real? (hash-ref eu 'x #f))
                                                (real? (hash-ref eu 'y #f))
                                                (fl<= (fast-dist2d (exact->inexact ex) (exact->inexact ey)
                                                                   (exact->inexact (hash-ref eu 'x 9999.0))
                                                                   (exact->inexact (hash-ref eu 'y 9999.0)))
                                                      15.5)))
                            1)]
                         [shroud-gap-close-ok?
                          (and shroud-covered?
                               unit-should-engage-target?
                               (not suppress-attack?)
                               (not p5-l64-defensive-muster?)
                               tgt-ranged?
                               (fl> d-tgt-h eff-hr)
                               (fl<= d-tgt-h (fl+ eff-hr 4.5))
                               (fl>= (exact->inexact local-val-ratio) 0.95)
                               (l34-no-local-enemy-pf? enemy-pf-list ux uy 14.0)
                               (or (< heavy-splash-cnt 2)
                                   (fl>= (exact->inexact local-val-ratio) 1.55)))])
                    (cond
                      [already-frenzied? #f]
                      [(and splash-hazard-pt
                            ((combat-micro-ctx-allow-action?! ctx)
                             (list 'hydra-frenzy uid) frame (SC2-SECONDS->FRAMES 14.0)))
                       (l34-emit-preserved! ctx (list 'cast-spell uid 'hydralisk-frenzy))
                       (define-values (dx0 dy0)
                         (compute-kite-vector ux uy (car splash-hazard-pt) (cdr splash-hazard-pt) 3.5))
                       (l34-emit-preserved! ctx (list 'move uid (safe-coord dx0 ux) (safe-coord dy0 uy)))
                       #t]
                      [(and shroud-gap-close-ok?
                            ((combat-micro-ctx-allow-action?! ctx)
                             (list 'hydra-frenzy uid) frame (SC2-SECONDS->FRAMES 14.0)))
                       (l34-emit! ctx (list 'cast-spell uid 'hydralisk-frenzy))
                       #f]
                      [else #f]))))
           ;; Loop 65D (`#1891`/`#1892` Gap C3): Restore `(not (combat-micro-ctx-enemy-within-14-of-th? ctx))`
           ;; so `<= 14t` TownHall home defense uses direct `(attack-unit ...)` focus-fire while all
           ;; mid-map concave, front-to-back layering, Colossus rear-leash, and uphill-brake wins stay active!
           (define (else-pos-emit! act)
             (if (combat-micro-ctx-enemy-within-14-of-th? ctx)
                 (l34-emit-preserved! ctx act)
                 (l34-emit! ctx act)))
           (define else-pos-handled?
             (or hydra-dodge-handled?
                 (and live-obs?
                      p5-pos-ctx
                      unit-should-engage-target?
                      (eq? p5-carrier-mode 'none)
                      (not (combat-micro-ctx-enemy-within-14-of-th? ctx))
                      (not p5-l64-defensive-muster?)
                      (not used-peel-tgt?)
                      (not detector-snipe-override?)
                      (not nearest-enemy-tank)
                      (not tank-supporting-vs-static?)
                      (not zergling-hold-off-pf-siege?)
                      (let* ([st-e (fast-unit-combat-stats ut)]
                             [wr-e (if (hash? st-e)
                                       (flmax (exact->inexact (or (hash-ref u 'ground-range #f)
                                                                  (hash-ref st-e 'ground-range 0.0)))
                                              (exact->inexact (hash-ref st-e 'air-range 0.0)))
                                       5.0)]
                             [d-tgt-e (fast-dist2d (exact->inexact ux) (exact->inexact uy)
                                                   (exact->inexact ex) (exact->inexact ey))]
                             [protoss-mid-tbrain?
                              (and has-tbrain-acts?
                                   (memq ut '(stalker adept immortal sentry))
                                   (fl<= d-tgt-e (fl+ wr-e 4.5)) ; physics: wr + 4.5t mid-contact window
                                   (pair? (hash-ref tbrain-unit-actions uid '())))])
                        (if protoss-mid-tbrain?
                            #f
                            (let ()
                              (define-values (uh-x uh-y) (all-race-uphill-ramp-hold-pt p5-pos-ctx u))
                              (cond
                                [(and uh-x uh-y)
                                 (else-pos-emit! (list 'attack-pos uid (safe-coord uh-x ux) (safe-coord uh-y uy)))
                                 #t]
                                [(and can-hit-target? (hash-ref p5-wounded-focus-tags uid #f))
                                 #f]
                                [else
                                 (define else-melee-sync?
                                   (and (fl> wr-e 1.5)
                                        (l34-friendly-melee-engaged-near? ctx ux uy 14.0) ; physics: 14.0t friendly melee sync radius
                                        (fl> d-tgt-e (flmax 2.5 (fl- wr-e 0.5)))))
                                 (define-values (ftb-x ftb-y)
                                   (if (or else-melee-sync?
                                           (and (memq ut '(stalker adept))
                                                (fl<= d-tgt-e (fl+ wr-e 2.0))))
                                       (values #f #f)
                                       (compute-front-to-back-advance-pt p5-pos-ctx u ex ey wr-e)))
                                 (cond
                                   [(and ftb-x ftb-y)
                                    (else-pos-emit! (list 'attack-pos uid (safe-coord ftb-x ux) (safe-coord ftb-y uy)))
                                    #t]
                                   [(and (eq? ut 'colossus)
                                         (not can-hit-target?)
                                         (fl> d-tgt-e 9.5) ; physics: 9.5t Extended Thermal Lance range
                                         (>= (max (combat-pos-ctx-p-front-cnt p5-pos-ctx)
                                                  (combat-pos-ctx-p-core-cnt p5-pos-ctx))
                                             2)
                                         (let-values ([(clx cly) (compute-caster-rear-leash-pt p5-pos-ctx u #:rear-dist 2.5)])
                                           (and clx cly
                                                (begin
                                                  (else-pos-emit! (list 'attack-pos uid (safe-coord clx ux) (safe-coord cly uy)))
                                                  #t))))
                                    #t]
                                   [else
                                    (define-values (lb-x lb-y _lb-move?)
                                      (compute-ling-bane-two-corridor-flank-pt
                                       p5-pos-ctx u enemy-units
                                       #:pathable? (lambda (px py) (l34-wing-point-pathable? ctx px py))))
                                    (cond
                                      [(and lb-x lb-y)
                                       (else-pos-emit! (list 'attack-pos uid (safe-coord lb-x ux) (safe-coord lb-y uy)))
                                       #t]
                                      [else
                                       (define-values (zw-x zw-y _zw-move?) (compute-zerg-surround-wing-pt p5-pos-ctx u enemy-units))
                                       (cond
                                         [(and zw-x zw-y (l34-wing-point-pathable? ctx zw-x zw-y))
                                          (else-pos-emit! (list 'attack-pos uid (safe-coord zw-x ux) (safe-coord zw-y uy)))
                                          #t]
                                         [else
                                          (define-values (sp-x sp-y)
                                            (if else-melee-sync?
                                                (values #f #f)
                                                (compute-pre-contact-splash-arc-pt p5-pos-ctx u ex ey wr-e)))
                                          (cond
                                            [(and sp-x sp-y (l34-wing-point-pathable? ctx sp-x sp-y))
                                             (else-pos-emit! (list 'attack-pos uid (safe-coord sp-x ux) (safe-coord sp-y uy)))
                                             #t]
                                            [else
                                             (define-values (cc-x cc-y)
                                               (let-values ([(x1 y1) (compute-lateral-concave-spread-pt p5-pos-ctx u ex ey wr-e)])
                                                 (if (and x1 y1)
                                                     (values x1 y1)
                                                     (compute-in-combat-concave-step-pt p5-pos-ctx u ex ey wr-e))))
                                             (define cc-in-range-ok?
                                               (or (not else-melee-sync?)
                                                   (and cc-x cc-y
                                                        (fl<= (fast-dist2d cc-x cc-y (exact->inexact ex) (exact->inexact ey))
                                                              (flmax 3.0 (fl- wr-e 0.5)))))) ; physics: wr - 0.5t firing envelope
                                             (if (and cc-x cc-y cc-in-range-ok? (l34-wing-point-pathable? ctx cc-x cc-y))
                                                 (begin
                                                   (else-pos-emit! (list 'attack-pos uid (safe-coord cc-x ux) (safe-coord cc-y uy)))
                                                   #t)
                                                 #f)])])])])])))))))
           (define mirrored-acts
             (if (and (not else-pos-handled?)
                      has-tbrain-acts?
                      (eq? p5-carrier-mode 'none)
                      (not used-peel-tgt?)
                      (not (hash-ref p5-wounded-focus-tags uid #f))
                      (not detector-snipe-override?)
                      (not nearest-enemy-tank)
                      (not tank-supporting-vs-static?)
                      (not zergling-hold-off-pf-siege?)
                      unit-should-engage-target?)
                 (let ([raw-ma (hash-ref tbrain-unit-actions uid '())])
                   (if (null? raw-ma)
                       '()
                       (let* ([stats (fast-unit-combat-stats ut)]
                              [has-weap? (and (hash? stats)
                                              (or (> (hash-ref stats 'ground-dps 0.0) 0.0)
                                                  (> (hash-ref stats 'air-dps 0.0) 0.0)))]
                              [t-fly? (or (eq? (hash-ref target-enemy 'flying #f) #t)
                                          (eq? (hash-ref target-enemy 'flying? #f) #t)
                                          (eq? (hash-ref target-enemy 'is-flying #f) #t)
                                          (fast-unit-is-flying-sym? etype))]
                              [gr (if has-weap?
                                      (exact->inexact (or (hash-ref u 'ground-range #f)
                                                          (hash-ref stats 'ground-range 0.0)))
                                      0.0)]
                              [ar (if has-weap? (exact->inexact (hash-ref stats 'air-range 0.0)) 0.0)]
                              [r0 (if t-fly? ar gr)]
                              [eff-r (if has-weap? (if (fl> r0 0.0) r0 (flmax gr ar)) 0.0)]
                              [raw-cd (hash-ref u 'weapon-cooldown (hash-ref u 'weapon_cooldown 0.0))]
                              [fw-cd (if (real? raw-cd) (exact->inexact raw-cd) 0.0)]
                              [w-period (flmax 0.16 (exact->inexact (if (hash? stats) (hash-ref stats 'weapon-period 1.0) 1.0)))]
                              [kite-cd-min (flmax 0.22 (fl* 0.38 w-period))]
                              [fed2 (if (flonum? edist2) edist2 (exact->inexact edist2))]
                              [non-free? (not (free-summon-unit-sym? etype))]
                              ;; L27-P0-3 (`t11`/`p11`/`t02` Self-Play Gap 4): Compute enemy weapon range
                              ;; against our unit, plus slow air/siege & friendly Sieged Tank screen guard!
                              [u-fly? (or (eq? (hash-ref u 'flying #f) #t)
                                          (eq? (hash-ref u 'is-flying #f) #t)
                                          (fast-unit-is-flying-sym? ut))]
                              [estats (fast-unit-combat-stats etype)]
                              [egr (if (hash? estats) (exact->inexact (hash-ref estats 'ground-range 0.0)) 0.0)]
                              [ear (if (hash? estats) (exact->inexact (hash-ref estats 'air-range 0.0)) 0.0)]
                              [enemy-eff-r (if u-fly? (if (fl> ear 0.0) ear egr) (if (fl> egr 0.0) egr ear))]
                              [outranged-forbid-kite?
                               (and has-weap? can-hit-target? non-free?
                                    (fl> eff-r 1.5)
                                    (or (fl> enemy-eff-r eff-r)
                                        (and (>= (length combat-units) 4)
                                             (fl<= fed2 90.25)
                                             (fl> enemy-eff-r 1.5)
                                             (fl>= enemy-eff-r eff-r))))]
                              [slow-air-forbid-kite?
                               (and has-weap? can-hit-target? non-free?
                                    (or (memq ut '(brood-lord broodlord))
                                        (and (eq? ut 'corruptor) t-fly?)))]
                              [bio-tank-screen-forbid-kite?
                               (and has-weap? can-hit-target? non-free?
                                    (memq ut '(marine marauder hellbat))
                                    (let ([fux (exact->inexact ux)] [fuy (exact->inexact uy)])
                                      (for/or ([au (in-list combat-units)])
                                        (and (memq (fast-canonical-unit-sym (unit-type-sym au)) '(siege-tank siege-tank-sieged))
                                             (let ([ax (hash-ref au 'x #f)] [ay (hash-ref au 'y #f)])
                                               (and (real? ax) (real? ay)
                                                    (let ([dx (fl- fux (exact->inexact ax))]
                                                          [dy (fl- fuy (exact->inexact ay))])
                                                      (fl<= (fl+ (fl* dx dx) (fl* dy dy)) 49.0))))))))]
                              [forbid-kite?
                               (or (combat-micro-ctx-enemy-within-14-of-th? ctx)
                                   outranged-forbid-kite?
                                   slow-air-forbid-kite?
                                   bio-tank-screen-forbid-kite?
                                   (and (combat-micro-ctx-live-obs? ctx)
                                        has-weap? can-hit-target? non-free?
                                        (l34-point-in-owned-territory? ctx ux uy))
                                   (and has-weap? can-hit-target? non-free?
                                        (if (fl<= eff-r 1.5)
                                            (fl<= fed2 72.25)
                                            (and (fl<= fed2 (fl* (fl+ eff-r 2.5) (fl+ eff-r 2.5)))
                                                 (fl< fw-cd kite-cd-min)))))])
                         (let* ([ma-k (if forbid-kite?
                                          (filter (lambda (ma) (not (and (pair? ma) (eq? (car ma) 'kite)))) raw-ma)
                                          raw-ma)]
                                [cliff-lim2 (fl* (fl+ ar 1.0) (fl+ ar 1.0))])
                           ;; L55-T1 (`#75`): Filter unreachable cliff-decoy flyer `attack-unit`
                           ;; from `tbrain` for ground AA units (Hydralisk/Queen/Thor/Cyclone)
                           ;; so fallback uses the reachable `target-enemy`!
                           (if (and (not u-fly?) eng-enemy-by-id (pair? ma-k))
                               (filter
                                (lambda (ma)
                                  (not (and (pair? ma)
                                            (eq? (car ma) 'attack-unit)
                                            (>= (length ma) 3)
                                            (let ([te (hash-ref eng-enemy-by-id (caddr ma) #f)])
                                              (and (hash? te)
                                                   (eq? (hash-ref te 'over-unpathable-airspace? #f) #t)
                                                   (or (eq? (hash-ref te 'flying #f) #t)
                                                       (eq? (hash-ref te 'is-flying #f) #t)
                                                       (fast-unit-is-flying-sym? (unit-type-sym te)))
                                                   (fl> (l34-safe-coord-dist2 ux uy
                                                                              (hash-ref te 'x nat-x)
                                                                              (hash-ref te 'y nat-y))
                                                        cliff-lim2))))))
                                ma-k)
                               ma-k)))))
                 '()))
           (unless else-pos-handled?
             (if (not (null? mirrored-acts))
                 (for ([ma (in-list mirrored-acts)])
                   (if (and (combat-micro-ctx-enemy-within-14-of-th? ctx)
                            (pair? ma)
                            (memq (car ma) '(attack-unit attack-pos)))
                       (l34-emit-preserved! ctx ma)
                       (l34-emit! ctx ma)))
                 (l34-emit-engage-or-rally! ctx uid ux uy ex ey eid nearest-enemy-tank zergling-hold-off-pf-siege? tank-supporting-vs-static? unit-should-engage-target? u ut can-hit-target? edist2 target-enemy)))])]))]))))
  (void))
