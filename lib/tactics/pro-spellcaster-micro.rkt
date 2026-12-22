#lang typed/racket/base

;; =============================================================================
;; `lib/tactics/pro-spellcaster-micro.rkt`
;; Pro-Corpus-Calibrated Spellcaster Micro Module (Zerg / Terran / Protoss)
;;
;; Empirically grounded in the #115 pro replay corpus audit (278 LotV games /
;; 556 trajectories / 4,300+ combat spell casts):
;;   1. Universal delta-f = 0 overkill prevention via spatial (`point-claim`)
;;      and single/HP-capped (`unit-claim`) reservation + Disruptor `28f-32f`
;;      (`med=31f`) army-wide Nova stagger.
;;   2. Zerg: Queen Transfusion (`<110` missing = 1 caster, `>=110` = 2) & safe
;;      Creep Tumor; Ravager Fungal->Bile combo, Siege/Static/ForceField shatter,
;;      velocity-led clumps with `0.75`-tile multi-Ravager stagger; Infestor
;;      `0.5`-tile velocity-led Fungal, Neural Parasite w/ nearby army,
;;      Microbial Shroud vs air, non-channeling `<70` energy retreat; Viper
;;      Blinding Cloud, Abduct into `>=4` allies, Parasitic Bomb anti-`824`
;;      stack guard, safe Consume `<60` (`hp > 450`); Corruptor Caustic Spray
;;      when clear of air/AA threats within `11.0` tiles.
;;   3. Terran: Ghost EMP, close-threat-guarded (`0` enemies `<4.5`) HP-capped
;;      Snipe + `34f` channel movement/kite lockout, detector-guarded Cloak;
;;      Raven Interference Matrix, Anti-Armor Missile (`>=5` clump & `>=6`
;;      allies), Auto-Turret; Battlecruiser HP-capped Yamato & `<32%` emergency
;;      Tactical Jump home.
;;   4. Protoss: Sentry `246f` Guardian Shield, `~27f` post-GS Force Field
;;      avoiding `<1.8`-tile ally traps, early `4:00-4:15` Hallucination
;;      Phoenix scout / Archon tank; High Templar Psi Storm (`<=1` ally in `1.5`),
;;      Feedback priority (`Infestor->Viper->Ghost->Medivac->HT->Raven->Oracle`),
;;      post-storm dry-HT `<50` Archon pair merge vs unpaired kite; Oracle
;;      strict 1-command/frame mutex (Revelation -> Pulsar Beam ON w/ `>=60f`
;;      minimum dwell before OFF -> Stasis Ward only when beam OFF).
;;
;; Architecture Boundary:
;;   Depends ONLY on typed Racket stdlib and `../sc2-game-constants.rkt`
;;   (plus local `dyn-hash-ops` typed bridge). Never requires `tactics-sim.rkt`,
;;   `bot-runtime.rkt`, `unit-mode-micro.rkt`, or `transport-drop-micro.rkt`.
;; =============================================================================

(require racket/fixnum
         racket/flonum
         racket/list
         racket/math
         racket/string
         racket/vector
         typed/racket/unsafe
         "../sc2-game-constants.rkt"
         "../perception/frame-perception-typed.rkt")

;; Safe bridge for inspecting heterogeneous untyped/mutable/immutable hashes.
(module dyn-hash-ops racket/base
  (require racket/flonum
           racket/string
           "../perception/frame-perception.rkt")
  (provide dyn-hash-ref
           dyn-hash-has-key?
           dyn-u-raw-type
           dyn-u-raw-tag
           dyn-u-x
           dyn-u-y
           dyn-u-energy
           dyn-u-shields
           dyn-u-has-buff?
           dyn-u-flying-flag
           dyn-u-hallucination-flag
           dyn-u-cloak-state
           dyn-u-snapshot-flag
           dyn-u-burrowed-flag
           dyn-u-has-order-ability?
           dyn-units-xy-batch
           dyn-fp-count-within
           dyn-fp-any-within?
           dyn-fp-count-at-most?
           dyn-fp-best-unit-target
           dyn-fp-for-each-within
           dyn-fp-cluster-agg)
  (define (dyn-hash-ref h k default)
    (if (hash? h)
        (hash-ref h k (lambda () default))
        default))
  (define (dyn-hash-has-key? h k)
    (and (hash? h) (hash-has-key? h k)))
  (define (dyn-u-raw-type u)
    (if (hash? u)
        (let ([v (hash-ref u 'type 'unknown)])
          (cond
            [(symbol? v) v]
            [(string? v)
             (let ([t (string-trim v)])
               (if (zero? (string-length t)) 'unknown (string->symbol (string-downcase t))))]
            [else 'unknown]))
        'unknown))
  (define (dyn-u-raw-tag u)
    (if (hash? u)
        (let ([tid (hash-ref u 'id #f)])
          (cond
            [(and (exact-integer? tid) (> tid 0)) tid]
            [else
             (let ([t2 (hash-ref u 'tag 0)])
               (cond
                 [(exact-integer? t2) t2]
                 [(and (real? t2) (< -inf.0 t2 +inf.0)) (inexact->exact (round t2))]
                 [else 0]))]))
        0))
  (define (to-fl v default)
    (cond
      [(flonum? v) (if (and (< -inf.0 v +inf.0)) v default)]
      [(and (real? v) (< -inf.0 v +inf.0)) (exact->inexact v)]
      [else default]))
  (define (dyn-u-x u)
    (if (hash? u) (to-fl (hash-ref u 'x 0.0) 0.0) 0.0))
  (define (dyn-u-y u)
    (if (hash? u) (to-fl (hash-ref u 'y 0.0) 0.0) 0.0))
  (define (dyn-u-energy u)
    (if (hash? u) (to-fl (hash-ref u 'energy 0.0) 0.0) 0.0))
  (define (dyn-u-shields u)
    (if (hash? u)
        (let ([s1 (hash-ref u 'shield #f)])
          (if (not (eq? s1 #f))
              (to-fl s1 0.0)
              (to-fl (hash-ref u 'shields 0.0) 0.0)))
        0.0))
  (define (buff-match? b target)
    (cond
      [(eq? b target) #t]
      [(symbol? b)
       (or (and (eq? target 'interference-matrix) (eq? b 'interference-matrix-carrier))
           (and (eq? target 'anti-armor-missile) (eq? b 'raven-shredder-missile-tint))
           (and (eq? target 'oracle-weapon) (eq? b 'pulsar-beam))
           (and (eq? target 'microbial-shroud) (eq? b 'amorphous-armorcloud))
           (and (eq? target 'banshee-cloak) (eq? b 'cloak-banshee)))]
      [(exact-integer? b)
       (case b
         [(5) (eq? target 'graviton-beam)]
         [(6) (eq? target 'ghost-cloak)]
         [(7) (or (eq? target 'banshee-cloak) (eq? target 'cloak-banshee))]
         [(17) (eq? target 'fungal-growth)]
         [(18) (eq? target 'guardian-shield)]
         [(22) (eq? target 'neural-parasite)]
         [(28) (eq? target 'psi-storm)]
         [(36) (eq? target 'contaminate)]
         [(49) (eq? target 'oracle-revelation)]
         [(72) (eq? target 'stasis)]
         [(83) (eq? target 'blinding-cloud)]
         [(89) (eq? target 'medivac-speed-boost)]
         [(99) (or (eq? target 'oracle-weapon) (eq? target 'pulsar-beam))]
         [(116) (eq? target 'lock-on)]
         [(122) (eq? target 'void-ray-prismatic-alignment)]
         [(129) (or (eq? target 'oracle-stasis-trap-target) (eq? target 'stasis-ward-target))]
         [(132) (eq? target 'parasitic-bomb)]
         [(277 300) (or (eq? target 'interference-matrix) (eq? target 'interference-matrix-carrier))]
         [(279 280) (or (eq? target 'anti-armor-missile) (eq? target 'raven-shredder-missile-tint))]
         [(288) (eq? target 'transfusion)]
         [(297) (or (eq? target 'microbial-shroud) (eq? target 'amorphous-armorcloud))]
         [(302) (eq? target 'hydralisk-frenzy)]
         [else #f])]
      [(string? b)
       (let ([t (string-trim b)])
         (and (not (zero? (string-length t)))
              (eq? (string->symbol (string-downcase t)) target)))]
      [else #f]))
  (define (dyn-u-has-buff? u target)
    (if (hash? u)
        (let ([raw (hash-ref u 'buffs '())])
          (cond
            [(null? raw) #f]
            [(list? raw)
             (let loop ([rem raw])
               (and (pair? rem)
                    (or (buff-match? (car rem) target)
                        (loop (cdr rem)))))]
            [(vector? raw)
             (let ([n (vector-length raw)])
               (let loop ([i 0])
                 (and (< i n)
                      (or (buff-match? (vector-ref raw i) target)
                          (loop (+ i 1))))))]
            [else #f]))
        #f))
  (define (dyn-u-flying-flag u)
    (and (hash? u)
         (or (eq? (hash-ref u 'flying? #f) #t)
             (eq? (hash-ref u 'is-flying #f) #t))))
  (define (dyn-u-hallucination-flag u)
    (and (hash? u)
         (or (eq? (hash-ref u 'is-hallucination #f) #t)
             (eq? (hash-ref u 'hallucination? #f) #t)
             (eq? (hash-ref u 'hallucination #f) #t))))
  ;; Returns 'undetected (cloak=1/4), 'detected (cloak=2), 'not-cloaked (cloak=3), or 'unknown
  (define (dyn-u-cloak-state u)
    (if (hash? u)
        (let ([cv (hash-ref u 'cloak #f)])
          (cond
            [(or (eqv? cv 1) (eqv? cv 4) (eq? cv 'cloaked) (eq? cv 'cloaked-allied)) 'undetected]
            [(or (eqv? cv 2) (eq? cv 'cloaked-detected)) 'detected]
            [(or (eqv? cv 3) (eq? cv 'not-cloaked) (eq? cv 'not-cloaked-unknown)) 'not-cloaked]
            [(eq? (hash-ref u 'cloaked #f) #t) 'undetected]
            [else 'unknown]))
        'unknown))
  (define (dyn-u-snapshot-flag u)
    (and (hash? u)
         (or (eq? (hash-ref u 'snapshot? #f) #t)
             (eqv? (hash-ref u 'display-type 1) 2))))
  (define (dyn-u-burrowed-flag u)
    (and (hash? u)
         (or (eq? (hash-ref u 'burrowed #f) #t)
             (eq? (hash-ref u 'burrowed? #f) #t)
             (eq? (hash-ref u 'is-burrowed #f) #t)
             (eq? (hash-ref u 'is-burrowed? #f) #t))))
  (define (dyn-u-has-order-ability? u target-ab-id)
    (and (hash? u)
         (or (eqv? (hash-ref u 'order-ability-id 0) target-ab-id)
             (let ([ords (hash-ref u 'orders '())])
               (and (list? ords)
                    (let loop ([rem ords])
                      (and (pair? rem)
                           (let ([o (car rem)])
                             (or (eqv? o target-ab-id)
                                 (and (hash? o)
                                      (or (eqv? (hash-ref o 'ability-id 0) target-ab-id)
                                          (eqv? (hash-ref o 'ability_id 0) target-ab-id)))
                                 (loop (cdr rem)))))))))))
  (define (dyn-units-xy-batch units)
    (define max-n (length units))
    (define xs (make-flvector max-n 0.0))
    (define ys (make-flvector max-n 0.0))
    (define us (make-vector max-n #f))
    (let loop ([rem units] [k 0])
      (cond
        [(null? rem) (values xs ys us k)]
        [else
         (define u (car rem))
         (if (hash? u)
             (begin
               (flvector-set! xs k (to-fl (hash-ref u 'x 0.0) 0.0))
               (flvector-set! ys k (to-fl (hash-ref u 'y 0.0) 0.0))
               (vector-set! us k u)
               (loop (cdr rem) (+ k 1)))
             (loop (cdr rem) k))])))

  ;; Loop 89P: Zero-allocation, zero-contract Layer 1 `SpatialGrid` queries for spellcaster hot paths.
  (define (dyn-fp-count-within grid cx cy radius inc-bldgs? pred)
    (define n 0)
    (fp-grid-for-each-within
     grid cx cy radius
     (lambda (ee _d2)
       (when (pred (fp-entry-unit ee))
         (set! n (+ n 1))))
     #:include-bldgs? inc-bldgs?)
    n)

  (define (dyn-fp-any-within? grid cx cy radius inc-bldgs? pred)
    (let/ec return
      (fp-grid-for-each-within
       grid cx cy radius
       (lambda (ee _d2)
         (when (pred (fp-entry-unit ee))
           (return #t)))
       #:include-bldgs? inc-bldgs?)
      #f))

  (define (dyn-fp-count-at-most? grid cx cy radius limit inc-bldgs? pred)
    (let/ec return
      (define n 0)
      (fp-grid-for-each-within
       grid cx cy radius
       (lambda (ee _d2)
         (when (pred (fp-entry-unit ee))
           (set! n (+ n 1))
           (when (> n limit)
             (return #f))))
       #:include-bldgs? inc-bldgs?)
      #t))

  (define (dyn-fp-best-unit-target grid cx cy cast-range inc-bldgs? pred weight-fn)
    (define found? #f)
    (define best-u #f)
    (define best-w 0.0)
    (fp-grid-for-each-within
     grid cx cy cast-range
     (lambda (ee _d2)
       (when (> (fp-entry-tag ee) 0)
         (define u (fp-entry-unit ee))
         (when (pred u)
           (define w (weight-fn u))
           (when (fl> w best-w)
             (set! found? #t)
             (set! best-u u)
             (set! best-w w)))))
     #:include-bldgs? inc-bldgs?)
    (values found? best-u best-w))

  (define (dyn-fp-for-each-within grid cx cy radius inc-bldgs? proc)
    (fp-grid-for-each-within
     grid cx cy radius
     (lambda (ee d2)
       (proc (fp-entry-unit ee) (fp-entry-x ee) (fp-entry-y ee) d2))
     #:include-bldgs? inc-bldgs?))

  (define (dyn-fp-cluster-agg grid sx sy aoe-radius inc-bldgs? targetable? vx-fn vy-fn)
    (define cl '())
    (define sx-acc 0.0)
    (define sy-acc 0.0)
    (define svx-acc 0.0)
    (define svy-acc 0.0)
    (define n 0)
    (fp-grid-for-each-within
     grid sx sy aoe-radius
     (lambda (ee _d2)
       (define e (fp-entry-unit ee))
       (when (targetable? e)
         (set! cl (cons e cl))
         (set! sx-acc (fl+ sx-acc (fp-entry-x ee)))
         (set! sy-acc (fl+ sy-acc (fp-entry-y ee)))
         (set! svx-acc (fl+ svx-acc (vx-fn e)))
         (set! svy-acc (fl+ svy-acc (vy-fn e)))
         (set! n (+ n 1))))
     #:include-bldgs? inc-bldgs?)
    (values cl sx-acc sy-acc svx-acc svy-acc n)))

(unsafe-require/typed "../perception/worker-route.rkt"
  [melee-blocks-repair? (-> Any Float Float Symbol Float Float Boolean)])

(unsafe-require/typed (submod "." dyn-hash-ops)
  [dyn-hash-ref (-> Any Any Any Any)]
  [dyn-hash-has-key? (-> Any Any Boolean)]
  [dyn-u-raw-type (-> Any Symbol)]
  [dyn-u-raw-tag (-> Any Integer)]
  [dyn-u-x (-> Any Float)]
  [dyn-u-y (-> Any Float)]
  [dyn-u-energy (-> Any Float)]
  [dyn-u-shields (-> Any Float)]
  [dyn-u-has-buff? (-> Any Symbol Boolean)]
  [dyn-u-flying-flag (-> Any Boolean)]
  [dyn-u-hallucination-flag (-> Any Boolean)]
  [dyn-u-cloak-state (-> Any Symbol)]
  [dyn-u-snapshot-flag (-> Any Boolean)]
  [dyn-u-burrowed-flag (-> Any Boolean)]
  [dyn-u-has-order-ability? (-> Any Integer Boolean)]
  [dyn-units-xy-batch (-> (Listof Any) (Values FlVector FlVector (Vectorof Any) Integer))]
  [dyn-fp-count-within (-> SpatialGrid Float Float Float Boolean (-> Any Boolean) Integer)]
  [dyn-fp-any-within? (-> SpatialGrid Float Float Float Boolean (-> Any Boolean) Boolean)]
  [dyn-fp-count-at-most? (-> SpatialGrid Float Float Float Integer Boolean (-> Any Boolean) Boolean)]
  [dyn-fp-best-unit-target (-> SpatialGrid Float Float Float Boolean (-> Any Boolean) (-> Any Float) (Values Boolean Any Float))]
  [dyn-fp-for-each-within (-> SpatialGrid Float Float Float Boolean (-> Any Float Float Float Void) Void)]
  [dyn-fp-cluster-agg
   (-> SpatialGrid Float Float Float Boolean (-> Any Boolean) (-> Any Float) (-> Any Float)
       (Values (Listof Any) Float Float Float Float Integer))])

(provide
 ;; Pro-calibrated constants
 PSI-STORM-CLAIM-RADIUS
 PSI-STORM-CLAIM-TTL
 EMP-CLAIM-RADIUS
 EMP-CLAIM-TTL
 FUNGAL-CLAIM-RADIUS
 FUNGAL-CLAIM-TTL
 BLINDING-CLOUD-CLAIM-RADIUS
 BLINDING-CLOUD-CLAIM-TTL
 GUARDIAN-SHIELD-CLAIM-RADIUS
 GUARDIAN-SHIELD-CLAIM-TTL
 ORACLE-REVELATION-CLAIM-RADIUS
 ORACLE-REVELATION-CLAIM-TTL
 FORCE-FIELD-CLAIM-RADIUS
 FORCE-FIELD-CLAIM-TTL
 CORROSIVE-BILE-CLAIM-RADIUS
 CORROSIVE-BILE-CLAIM-TTL
 CORROSIVE-BILE-STAGGER-OFFSET
 CORROSIVE-BILE-COOLDOWN-FRAMES
 CORROSIVE-BILE-FF-CHECK-RADIUS
 bile-worker-at-risk?
 bile-approach-at-risk?
 corrosive-bile-target-safe?
 ANTI-ARMOR-CLAIM-RADIUS
 ANTI-ARMOR-CLAIM-TTL
 MICROBIAL-SHROUD-CLAIM-RADIUS
 MICROBIAL-SHROUD-CLAIM-TTL
 STASIS-WARD-CLAIM-RADIUS
 STASIS-WARD-CLAIM-TTL
 UNIT-SPELL-CLAIM-TTL
 SNIPE-CHANNEL-LOCKOUT-FRAMES
 SNIPE-BASE-DAMAGE
 SNIPE-PSIONIC-BONUS
 SNIPE-DAMAGE
 VIPER-ABDUCT-LOCK-FRAMES
 YAMATO-DAMAGE
 DISRUPTOR-NOVA-STAGGER-MIN-FRAMES
 DISRUPTOR-NOVA-STAGGER-MAX-FRAMES
 DISRUPTOR-NOVA-STAGGER-DEFAULT-FRAMES
 ORACLE-PULSAR-BEAM-MIN-DWELL-FRAMES
 ORACLE-PULSAR-BEAM-ZERO-TARGET-DWELL-FRAMES
 SENTRY-FORCE-FIELD-POST-GS-DELAY-FRAMES
 HT-POST-STORM-ARCHON-MERGE-WINDOW-FRAMES

 ;; Data structures
 (struct-out spell-directive)
 (struct-out point-claim)
 (struct-out unit-claim)
 (struct-out spell-claims)
 make-spell-claims

 ;; Claim, lockout & stagger primitives
 prune-spell-claims!
 clone-spell-claims
 commit-admitted-spell-directive!
 spell-point-claimed?
 spell-claim-point?!
 spell-unit-claim-count
 unit-claim-effective-cap
 spell-claim-unit?!
 viper-abduct-weight
 disruptor-nova-stagger-ready?
 record-disruptor-nova-cast!
 lock-ghost-snipe-channel!
 snipe-channel-locked?
 bc-yamato-channel-locked?
 observe-bc-yamato!
 spellcaster-channel-protected?
 oracle-pulsar-beam-active?
 lurker-seismic-spines-researched?

 ;; Race planners & top-level orchestrators
 plan-zerg-spellcaster-micro
 plan-terran-spellcaster-micro
 plan-protoss-spellcaster-micro
 step-pro-spellcaster-micro!

 ;; L38-P0-1a / 1b & L39-P0-1b / 1e: DT ShadowStride PF Snipe, Widow Mine Detection & Mutalisk Magic-Box
 SHADOW-STRIDE-COOLDOWN-FRAMES
 SHADOW-STRIDE-MAX-RANGE
 PF-PERIMETER-BLINK-INNER-RADIUS
 PF-PERIMETER-BLINK-OUTER-RADIUS
 PF-BLINK-MAX-APPROACH-DIST
 MUTA-MAGIC-BOX-MIN-COUNT
 WIDOW-MINE-TRIGGER-RADIUS
 WIDOW-MINE-MELEE-SAFE-RADIUS
 shadow-stride-researched?
 plan-dt-blink-pf-snipe
 plan-mutalisk-magic-box
 widow-mine-detected-targetable?
 ;; L43-P0-1b: Stalker Blink-Back & Coordinated Blink-Forward High-Value Snipe
 STALKER-BLINK-COOLDOWN-FRAMES
 STALKER-BLINK-MAX-RANGE
 stalker-blink-researched?
 plan-stalker-blink-micro
 ;; W68-P0-3: CG 3 Pure-Caster Rear-Standoff & Post-Cast Pullback Exports
 CASTER-REAR-STANDOFF-MIN-TILES
 CASTER-REAR-STANDOFF-DEFAULT-TILES
 CASTER-REAR-STANDOFF-SPENT-TILES
 PURE-CASTER-STANDOFF-SYMS
 pure-caster-standoff-sym?
 caster-cast-spent?
 compute-pure-caster-rear-standoff)

;; -----------------------------------------------------------------------------
;; 1. Calibrated Constants (#115 Pro Corpus)
;; -----------------------------------------------------------------------------

(define PSI-STORM-CLAIM-RADIUS : Float (sc2-spell-claim-radius 'psi-storm 2.0))
(define PSI-STORM-CLAIM-TTL : Integer (sc2-spell-claim-ttl 'psi-storm 56))

(define EMP-CLAIM-RADIUS : Float (sc2-spell-claim-radius 'emp-round 1.5))
(define EMP-CLAIM-TTL : Integer (sc2-spell-claim-ttl 'emp-round 24))

(define FUNGAL-CLAIM-RADIUS : Float (sc2-spell-claim-radius 'fungal-growth 2.25))
(define FUNGAL-CLAIM-TTL : Integer (sc2-spell-claim-ttl 'fungal-growth 32))

(define BLINDING-CLOUD-CLAIM-RADIUS : Float (sc2-spell-claim-radius 'blinding-cloud 2.0))
(define BLINDING-CLOUD-CLAIM-TTL : Integer (sc2-spell-claim-ttl 'blinding-cloud 48))

(define GUARDIAN-SHIELD-CLAIM-RADIUS : Float (sc2-spell-claim-radius 'guardian-shield 5.0))
(define GUARDIAN-SHIELD-CLAIM-TTL : Integer (sc2-spell-claim-ttl 'guardian-shield 246))

(define ORACLE-REVELATION-CLAIM-RADIUS : Float (sc2-spell-claim-radius 'revelation 6.0))
(define ORACLE-REVELATION-CLAIM-TTL : Integer (sc2-spell-claim-ttl 'revelation 448))

(define FORCE-FIELD-CLAIM-RADIUS : Float (sc2-spell-claim-radius 'force-field 1.5))
(define FORCE-FIELD-CLAIM-TTL : Integer (sc2-spell-claim-ttl 'force-field 32))

(define CORROSIVE-BILE-CLAIM-RADIUS : Float (sc2-spell-claim-radius 'corrosive-bile 0.55))
(define CORROSIVE-BILE-CLAIM-TTL : Nonnegative-Integer (sc2-spell-claim-ttl 'corrosive-bile 36))
(define CORROSIVE-BILE-STAGGER-OFFSET : Float 0.75)
(define CORROSIVE-BILE-COOLDOWN-FRAMES : Nonnegative-Integer (sc2-spell-cooldown-frames 'corrosive-bile 157))
;; Loop 62B: SC2 Corrosive Bile splash radius is 0.50t; 0.85t guards true friendly-fire overlap
;; without starving ~70% of close-range ZvZ/ZvT Biles (1.75t was 3.5x wider than Bile splash!).
(define CORROSIVE-BILE-FF-CHECK-RADIUS : Float 0.85)
;; W10-TAC-1 / W10-TAC-2 / W10-TAC-5: Exact SC2 live per-unit ability cooldowns (22.4 fps).
(define MEDIVAC-BOOST-COOLDOWN-FRAMES : Integer (sc2-spell-cooldown-frames 'medivac-boost 320))
(define CYCLONE-LOCK-ON-COOLDOWN-FRAMES : Integer (sc2-spell-cooldown-frames 'lock-on 196))
(define BC-TACTICAL-JUMP-COOLDOWN-FRAMES : Integer (sc2-spell-cooldown-frames 'tactical-jump 1590))
(define BC-YAMATO-COOLDOWN-FRAMES : Integer (sc2-spell-cooldown-frames 'yamato-cannon 1590))
(define CORRUPTOR-CAUSTIC-SPRAY-COOLDOWN-FRAMES : Integer (sc2-spell-cooldown-frames 'caustic-spray 1008))
;; L38-P0-1a / 1b: DT ShadowStride (`2700`, upg `141`) PF snipe & Widow Mine standoff constants
;; Use `7.65t` clamp so even after `0.5`-tile `safe-coord` rounding, cast range stays strictly `<= 8.0t`!
(define SHADOW-STRIDE-COOLDOWN-FRAMES : Integer (sc2-spell-cooldown-frames 'shadow-stride 314))
(define SHADOW-STRIDE-MAX-RANGE : Float 7.65)
(define PF-PERIMETER-BLINK-INNER-RADIUS : Float 3.0)
(define PF-PERIMETER-BLINK-OUTER-RADIUS : Float 3.5)
;; L39-P0-1b: Maximum DT->PF center distance before blinking onto the `3.0t` PF perimeter ring
;; (`3.0 + 7.65 = 10.65`, with `0.30t` tolerance for spawn-arc spread -> `10.95t`); DTs farther
;; than `10.95t` cloaked-walk (`move`) into range before blinking so zero DTs land short in Bio!
(define PF-BLINK-MAX-APPROACH-DIST : Float 10.95)
;; L39-P0-1e + L42-P0-1c: Minimum Mutalisk squad size for Magic-Box spread over splash AA Thors
;; (lowered 6 -> 2 so surviving 2-5 Mutalisks stay spread-locked on HOLD 18 vs last Thor!)
(define MUTA-MAGIC-BOX-MIN-COUNT : Integer 2)
(define WIDOW-MINE-TRIGGER-RADIUS : Float 5.0)
(define WIDOW-MINE-MELEE-SAFE-RADIUS : Float 6.0)

(define ANTI-ARMOR-CLAIM-RADIUS : Float (sc2-spell-claim-radius 'anti-armor-missile 2.5))
(define ANTI-ARMOR-CLAIM-TTL : Integer (sc2-spell-claim-ttl 'anti-armor-missile 48))

(define MICROBIAL-SHROUD-CLAIM-RADIUS : Float (sc2-spell-claim-radius 'microbial-shroud 3.5))
(define MICROBIAL-SHROUD-CLAIM-TTL : Integer (sc2-spell-claim-ttl 'microbial-shroud 48))

(define STASIS-WARD-CLAIM-RADIUS : Float (sc2-spell-claim-radius 'stasis-ward 2.5))
(define STASIS-WARD-CLAIM-TTL : Integer (sc2-spell-claim-ttl 'stasis-ward 64))

(define UNIT-SPELL-CLAIM-TTL : Integer 36)

(define SNIPE-CHANNEL-LOCKOUT-FRAMES : Nonnegative-Integer (sc2-spell-lockout-frames 'steady-targeting 34))
;; SC2 5.0.14 Steady Targeting (Snipe): 130 base + 40 vs Psionic (170 vs Psionic, 130 vs non-Psionic).
(define SNIPE-BASE-DAMAGE : Float (sc2-spell-base-damage 'steady-targeting 130.0))
(define SNIPE-PSIONIC-BONUS : Float (sc2-spell-bonus-damage 'steady-targeting 40.0))
(define SNIPE-DAMAGE : Float (sc2-spell-base-damage 'steady-targeting 130.0))
;; SC2 5.0.14 Viper Abduct: 0.57s (`13` frames at 22.4 fps) post-cast lock on the casting Viper.
(define VIPER-ABDUCT-LOCK-FRAMES : Nonnegative-Integer (sc2-spell-lockout-frames 'abduct 13))
(define YAMATO-DAMAGE : Float (sc2-spell-base-damage 'yamato-cannon 240.0))

(define DISRUPTOR-NOVA-STAGGER-MIN-FRAMES : Integer 28)
(define DISRUPTOR-NOVA-STAGGER-MAX-FRAMES : Integer 32)
(define DISRUPTOR-NOVA-STAGGER-DEFAULT-FRAMES : Integer 31)

(define ORACLE-PULSAR-BEAM-MIN-DWELL-FRAMES : Integer 60)
(define ORACLE-PULSAR-BEAM-ZERO-TARGET-DWELL-FRAMES : Integer 111)
(define SENTRY-FORCE-FIELD-POST-GS-DELAY-FRAMES : Integer 27)
(define HT-POST-STORM-ARCHON-MERGE-WINDOW-FRAMES : Integer 33)

;; -----------------------------------------------------------------------------
;; 2. Typed Directives & Claim Registry
;; -----------------------------------------------------------------------------

;; Typed spellcaster tactical order (`target-mode`: `'none` `'point` `'unit` `'pair` `'move` `'kite`).
(struct spell-directive
  ([caster-tag : Integer]
   [caster-type : Symbol]
   [ability : Symbol]
   [target-mode : Symbol]
   [target-tag : Integer]
   [target-x : Float]
   [target-y : Float]
   [pattern-name : Symbol])
  #:transparent)

;; Spatial AoE reservation record preventing delta-f = 0 overlapping casts.
(struct point-claim
  ([ability : Symbol]
   [x : Float]
   [y : Float]
   [radius : Float]
   [frame : Integer]
   [expires-frame : Integer])
  #:transparent)

;; Single-target reservation record preventing delta-f = 0 overkill casts.
(struct unit-claim
  ([ability : Symbol]
   [target-tag : Integer]
   [caster-tag : Integer]
   [frame : Integer]
   [expires-frame : Integer])
  #:transparent)

;; Mutable army-wide spell claim, cooldown, channel-lockout, and dwell state.
(struct spell-claims
  ([point-claims : (Listof point-claim)]
   [unit-claims : (Listof unit-claim)]
   [last-disruptor-nova-frame : Integer]
   [last-guardian-shield-frame : Integer]
   [last-hallucination-phoenix-frame : Integer]
   [ghost-snipe-unlock : (HashTable Integer Integer)]
   [oracle-beam-start : (HashTable Integer Integer)]
   [ravager-bile-ready-frame : (HashTable Integer Integer)]
   [ht-storm-frame : (HashTable Integer Integer)]
   [ht-merge-lock-until : (HashTable Integer Integer)]
   [ghost-cloak-frame : (HashTable Integer Integer)]
   [medivac-boost-ready-frame : (HashTable Integer Integer)]
   [cyclone-lock-on-ready-frame : (HashTable Integer Integer)]
   [bc-jump-ready-frame : (HashTable Integer Integer)]
   [bc-yamato-ready-frame : (HashTable Integer Integer)]
   [corruptor-spray-ready-frame : (HashTable Integer Integer)]
   [dt-blink-ready-frame : (HashTable Integer Integer)]
   [dt-blink-issue-state : (HashTable Integer (Vector Integer Float Float))]
   [bc-yamato-issue-frame : (HashTable Integer Integer)]
   [stalker-blink-ready-frame : (HashTable Integer Integer)]
   [viper-abduct-lock-frame : (HashTable Integer Integer)])
  #:mutable
  #:transparent)

;; Construct an empty `spell-claims` state for multi-frame micro tracking.
(: make-spell-claims (-> spell-claims))
(define (make-spell-claims)
  (spell-claims
   '()
   '()
   -10000
   -10000
   -10000
   (make-hasheqv)
   (make-hasheqv)
   (make-hasheqv)
   (make-hasheqv)
   (make-hasheqv)
   (make-hasheqv)
   (make-hasheqv)
   (make-hasheqv)
   (make-hasheqv)
   (make-hasheqv)
   (make-hasheqv)
   (make-hasheqv)
   ((inst make-hasheqv Integer (Vector Integer Float Float)))
   (make-hasheqv)
   (make-hasheqv)
   (make-hasheqv)))

;; Zero-ABI-change weak side-tables on `spell-claims` for per-Sentry Guardian Shield
;; stagger (`27f` per caster, never locking out sister Sentries!) and per-Disruptor
;; Purification Nova (`2346`) cooldown tracking (`480f` = 21.4s).
(define sentry-gs-frame-table : (HashTable spell-claims (HashTable Integer Integer))
  ((inst make-weak-hasheq spell-claims (HashTable Integer Integer))))

(: get-sentry-gs-table (-> spell-claims (HashTable Integer Integer)))
(define (get-sentry-gs-table claims)
  (or (hash-ref sentry-gs-frame-table claims (lambda () #f))
      (let ([ht : (HashTable Integer Integer) ((inst make-hasheqv Integer Integer))])
        (hash-set! sentry-gs-frame-table claims ht)
        ht)))

(define disruptor-nova-ready-table : (HashTable spell-claims (HashTable Integer Integer))
  ((inst make-weak-hasheq spell-claims (HashTable Integer Integer))))

(: get-disruptor-nova-ready-table (-> spell-claims (HashTable Integer Integer)))
(define (get-disruptor-nova-ready-table claims)
  (or (hash-ref disruptor-nova-ready-table claims (lambda () #f))
      (let ([ht : (HashTable Integer Integer) ((inst make-hasheqv Integer Integer))])
        (hash-set! disruptor-nova-ready-table claims ht)
        ht)))

(define oracle-rev-retreat-table : (HashTable spell-claims (HashTable Integer (Vector Integer Float Float)))
  ((inst make-weak-hasheq spell-claims (HashTable Integer (Vector Integer Float Float)))))

(: get-oracle-rev-retreat-table (-> spell-claims (HashTable Integer (Vector Integer Float Float))))
(define (get-oracle-rev-retreat-table claims)
  (or (hash-ref oracle-rev-retreat-table claims (lambda () #f))
      (let ([ht : (HashTable Integer (Vector Integer Float Float))
                  ((inst make-hasheqv Integer (Vector Integer Float Float)))])
        (hash-set! oracle-rev-retreat-table claims ht)
        ht)))

(define oracle-beam-cmd-cd-table : (HashTable spell-claims (HashTable Integer Integer))
  ((inst make-weak-hasheq spell-claims (HashTable Integer Integer))))

(: get-oracle-beam-cmd-cd-table (-> spell-claims (HashTable Integer Integer)))
(define (get-oracle-beam-cmd-cd-table claims)
  (or (hash-ref oracle-beam-cmd-cd-table claims (lambda () #f))
      (let ([ht : (HashTable Integer Integer) ((inst make-hasheqv Integer Integer))])
        (hash-set! oracle-beam-cmd-cd-table claims ht)
        ht)))

;; SC2 4.10 (`Base75689`) lacks 5.0.14-only abilities such as Microbial Shroud (`4111`):
;; when live ResponseData is loaded, require the ability to be explicitly present and `#t`.
(: live-ability-explicitly-present? (-> Integer Boolean))
(define (live-ability-explicitly-present? ab-id)
  (if (unbox SC2-LIVE-DATA-LOADED?)
      (hash-ref SC2-LIVE-AVAILABLE-ABILITIES ab-id (lambda () #f))
      #t))

;; -----------------------------------------------------------------------------
;; 3. Internal Math, Normalization & Safe Unit Hash Inspectors
;; -----------------------------------------------------------------------------

(: safe-fl (-> Any Float Float))
(define (safe-fl v default)
  (cond
    [(flonum? v) (if (fl= (fl- v v) 0.0) v default)]
    [(real? v)
     (let ([f (real->double-flonum v)])
       (if (fl= (fl- f f) 0.0) f default))]
    [else default]))

(: safe-int (-> Any Integer Integer))
(define (safe-int v default)
  (cond
    [(exact-integer? v) v]
    [(real? v)
     (let ([f (real->double-flonum v)])
       (if (or (nan? f) (infinite? f))
           default
           (exact-round f)))]
    [else default]))

(: safe-sym (-> Any Symbol Symbol))
(define (safe-sym v default)
  (cond
    [(symbol? v) v]
    [(string? v)
     (let ([t (string-trim v)])
       (if (zero? (string-length t))
           default
           (string->symbol (string-downcase t))))]
    [else default]))

(: ->float (-> Real Float))
(define (->float x)
  (real->double-flonum x))

(: dist2 (-> Float Float Float Float Float))
(define (dist2 x1 y1 x2 y2)
  (define dx (- x1 x2))
  (define dy (- y1 y2))
  (flsqrt (+ (* dx dx) (* dy dy))))

(: clamp-coord (-> Float Float))
(define (clamp-coord c)
  (min SC2-MAP-SAFE-MAX-COORD (max SC2-MAP-SAFE-MIN-COORD c)))

(: safe-ceil-div (-> Float Float Integer))
(define (safe-ceil-div num den)
  (define d (max 1.0 den))
  (define n (max 0.0 num))
  (if (<= n 0.0)
      1
      (let* ([q (/ n d)]
             [i (exact-floor q)])
        (max 1 (if (< (* d (->float i)) n) (+ i 1) i)))))

(: sum-units-fl (-> (Listof Any) (-> Any Float) Float))
(define (sum-units-fl units fn)
  (for/fold ([tot : Float 0.0])
            ([u (in-list units)])
    (+ tot (fn u))))

;; 4.0-tile spatial hash grid helpers for O(1) spellcaster target & cluster lookups.
(: spell-grid-key (-> Integer Integer Integer))
(define (spell-grid-key gx gy)
  (bitwise-ior (arithmetic-shift (bitwise-and (+ gx 2048) #xfff) 12)
               (bitwise-and (+ gy 2048) #xfff)))

(: spell-coord->cell (-> Float Integer))
(define (spell-coord->cell v)
  (fl->exact-integer (flfloor (* v 0.25))))

(struct spell-xy-index
  ([xs : FlVector]
   [ys : FlVector]
   [us : (Vectorof Any)]
   [n : Integer]
   [grid : (Option (HashTable Integer (Listof Integer)))]))

(define current-spell-xy-table : (Parameterof (Option (HashTable Any spell-xy-index)))
  (make-parameter #f))

;; Loop 89P: Optional Layer 1 `FramePerception` spatial-grid binding for zero-rebuild
;; O(1) spatial neighborhood queries across Zerg, Terran, and Protoss spellcasters.
(struct spell-fp-ctx
  ([fp : FramePerception]
   [ally-units : Any]
   [enemy-units : Any]
   [all-enemies : Any]
   [all-allies : Any]))

(define current-spell-fp-ctx : (Parameterof (Option spell-fp-ctx))
  (make-parameter #f))

(: lookup-fp-grid (-> (Listof Any) (Values (Option SpatialGrid) Boolean)))
(define (lookup-fp-grid units)
  (define ctx (current-spell-fp-ctx))
  (cond
    [(not ctx) (values #f #f)]
    [(eq? units (spell-fp-ctx-enemy-units ctx))
     (values (frame-perception-enemy-all-grid (spell-fp-ctx-fp ctx)) #f)]
    [(eq? units (spell-fp-ctx-ally-units ctx))
     (values (frame-perception-ally-all-grid (spell-fp-ctx-fp ctx)) #f)]
    [(eq? units (spell-fp-ctx-all-enemies ctx))
     (values (frame-perception-enemy-all-grid (spell-fp-ctx-fp ctx)) #t)]
    [(eq? units (spell-fp-ctx-all-allies ctx))
     (values (frame-perception-ally-all-grid (spell-fp-ctx-fp ctx)) #t)]
    [else (values #f #f)]))

(: list-at-least-8? (-> (Listof Any) Boolean))
(define (list-at-least-8? lst)
  (let ([p lst])
    (and (pair? p)
         (let ([p1 (cdr p)])
           (and (pair? p1)
                (let ([p2 (cdr p1)])
                  (and (pair? p2)
                       (let ([p3 (cdr p2)])
                         (and (pair? p3)
                              (let ([p4 (cdr p3)])
                                (and (pair? p4)
                                     (let ([p5 (cdr p4)])
                                       (and (pair? p5)
                                            (let ([p6 (cdr p5)])
                                              (and (pair? p6)
                                                   (pair? (cdr p6)))))))))))))))))

(: get-spell-xy-index (-> (Listof Any) (Option spell-xy-index)))
(define (get-spell-xy-index units)
  (define tbl (current-spell-xy-table))
  (cond
    [(or (not tbl) (not (list-at-least-8? units))) #f]
    [else
     (or (hash-ref tbl units (lambda () #f))
         (let-values ([(xs ys us n) (dyn-units-xy-batch units)])
           (define g : (Option (HashTable Integer (Listof Integer)))
             (if (>= n 24)
                 (let ([ht : (HashTable Integer (Listof Integer))
                           ((inst make-hasheqv Integer (Listof Integer)))])
                   (for ([i (in-range n)])
                     (define k (spell-grid-key (spell-coord->cell (flvector-ref xs i))
                                               (spell-coord->cell (flvector-ref ys i))))
                     (hash-set! ht k (cons i (hash-ref ht k (lambda () '())))))
                   ht)
                 #f))
           (define idx (spell-xy-index xs ys us n g))
           (hash-set! tbl units idx)
           idx))]))

(: sum-hp-within (-> (Listof Any) Float Float Float Float))
(define (sum-hp-within units cx cy rad)
  (if (< rad 0.0)
      0.0
      (let ([r2 (* rad rad)]
            [idx (get-spell-xy-index units)])
        (if idx
            (let ([xs (spell-xy-index-xs idx)]
                  [ys (spell-xy-index-ys idx)]
                  [us (spell-xy-index-us idx)]
                  [n (spell-xy-index-n idx)])
              (for/fold ([tot : Float 0.0])
                        ([i (in-range n)])
                (define dx (- cx (flvector-ref xs i)))
                (if (<= (flabs dx) rad)
                    (let ([dy (- cy (flvector-ref ys i))])
                      (if (and (<= (flabs dy) rad)
                               (<= (+ (* dx dx) (* dy dy)) r2))
                          (+ tot (uh-total-hp (vector-ref us i)))
                          tot))
                    tot)))
            (for/fold ([tot : Float 0.0])
                      ([e (in-list units)])
              (if (hash? e)
                  (let ([dx (- cx (uh-x e))])
                    (if (<= (flabs dx) rad)
                        (let ([dy (- cy (uh-y e))])
                          (if (and (<= (flabs dy) rad)
                                   (<= (+ (* dx dx) (* dy dy)) r2))
                              (+ tot (uh-total-hp e))
                              tot))
                        tot))
                  tot))))))

(: canonical-spell-key (-> Symbol Symbol))
(define (canonical-spell-key ab)
  (case ab
    [(emp) 'emp-round]
    [(psistorm) 'psi-storm]
    [(forcefield) 'force-field]
    [(snipe) 'steady-targeting]
    [(yamato yamato-gun) 'yamato-cannon]
    [(transfuse) 'transfusion]
    [(consume viper-consume-structure) 'viper-consume]
    [(revelation) 'oracle-revelation]
    [(oracle-stasis-ward build-stasis-trap) 'stasis-ward]
    [(pulsar-beam) 'pulsar-beam-on]
    [(spread-creep-tumor build-creep-tumor) 'spawn-creep-tumor]
    [(build-auto-turret) 'auto-turret]
    [else ab]))

(: uh-tag (-> Any Integer))
(define (uh-tag u)
  (dyn-u-raw-tag u))

(define *spell-canon-sym-cache* : (Mutable-HashTable Symbol Symbol) (make-hasheq))

(: uh-type (-> Any Symbol))
(define (uh-type u)
  (define raw (dyn-u-raw-type u))
  (or (hash-ref *spell-canon-sym-cache* raw (lambda () #f))
      (let ([canon (sc2-canonical-unit-sym raw)])
        (hash-set! *spell-canon-sym-cache* raw canon)
        canon)))

(: uh-raw-type (-> Any Symbol))
(define (uh-raw-type u)
  (dyn-u-raw-type u))

(: uh-mode-sym (-> Any Symbol))
(define (uh-mode-sym u)
  (define raw (uh-raw-type u))
  (case raw
    [(siege-tank-sieged liberator-ag lurker-burrowed lurker-mp-burrowed warp-prism-phasing)
     raw]
    [else
     (define canon (uh-type u))
     (if (and (eq? canon 'siege-tank) (eq? (dyn-hash-ref u 'sieged #f) #t))
         'siege-tank-sieged
         canon)]))

(: uh-x (-> Any Float))
(define (uh-x u)
  (dyn-u-x u))

(: uh-y (-> Any Float))
(define (uh-y u)
  (dyn-u-y u))

(: uh-z (-> Any (Option Float)))
(define (uh-z u)
  (define raw (or (dyn-hash-ref u 'z #f) (dyn-hash-ref u 'pos-z #f)))
  (if (and (real? raw) (< -inf.0 raw +inf.0))
      (real->double-flonum raw)
      #f))

(: uh-vx (-> Any Float))
(define (uh-vx u)
  (safe-fl (dyn-hash-ref u 'vx 0.0) 0.0))

(: uh-vy (-> Any Float))
(define (uh-vy u)
  (safe-fl (dyn-hash-ref u 'vy 0.0) 0.0))

(: uh-energy (-> Any Float))
(define (uh-energy u)
  (dyn-u-energy u))

(: uh-shields (-> Any Float))
(define (uh-shields u)
  (dyn-u-shields u))

;; Extract total current HP (hull + shields) supporting both live combined
;; `sc2-protobuf-ws` hashes (`'hull-hp` + combined `'hp`) and synthetic split hashes.
(define *spell-combat-stats-cache* :
  (Mutable-HashTable Symbol (Immutable-HashTable Symbol (U Real Boolean Symbol)))
  (make-hasheq))

(: cached-unit-combat-stats (-> Symbol (Immutable-HashTable Symbol (U Real Boolean Symbol))))
(define (cached-unit-combat-stats sym)
  (or (hash-ref *spell-combat-stats-cache* sym (lambda () #f))
      (let ([st (sc2-unit-combat-stats sym)])
        (hash-set! *spell-combat-stats-cache* sym st)
        st)))

(: uh-total-hp (-> Any Float))
(define (uh-total-hp u)
  (cond
    [(dyn-hash-has-key? u 'hull-hp)
     (if (dyn-hash-has-key? u 'hp)
         (safe-fl (dyn-hash-ref u 'hp 0.0) 0.0)
         (+ (safe-fl (dyn-hash-ref u 'hull-hp 0.0) 0.0) (uh-shields u)))]
    [else
     (define raw-hp (safe-fl (dyn-hash-ref u 'hp 0.0) 0.0))
     (define sh (uh-shields u))
     (if (<= sh 0.0)
         raw-hp
         (let* ([stats (cached-unit-combat-stats (uh-type u))]
                [t-hull (safe-fl (hash-ref stats 'max-hp (lambda () 0.0)) 0.0)]
                [has-max? (dyn-hash-has-key? u 'max-hp)]
                [raw-max (if has-max? (safe-fl (dyn-hash-ref u 'max-hp 0.0) 0.0) 0.0)]
                [already-combined?
                 (or (and (> t-hull 0.0) (> raw-hp (+ t-hull 0.5)))
                     (and (<= t-hull 0.0) has-max? (> raw-max (+ sh 0.5)) (>= raw-hp sh)))])
           (if already-combined? raw-hp (+ raw-hp sh))))]))

(: uh-max-total-hp (-> Any Float))
(define (uh-max-total-hp u)
  (define stats (cached-unit-combat-stats (uh-type u)))
  (define t-hull (safe-fl (hash-ref stats 'max-hp (lambda () 0.0)) 0.0))
  (define t-shield (safe-fl (hash-ref stats 'max-shield (lambda () 0.0)) 0.0))
  (define table-tot (+ t-hull t-shield))
  (cond
    [(dyn-hash-has-key? u 'hull-hp)
     (define raw-max (safe-fl (dyn-hash-ref u 'max-hp 0.0) 0.0))
     (if (> raw-max 0.0) raw-max table-tot)]
    [(dyn-hash-has-key? u 'max-hp)
     (define raw-max (safe-fl (dyn-hash-ref u 'max-hp 0.0) 0.0))
     (define sh (uh-shields u))
     (if (and (> (+ t-shield sh) 0.0)
              (> t-hull 0.0)
              (<= raw-max (+ t-hull 0.5)))
         (+ raw-max (max t-shield sh))
         (max raw-max (uh-total-hp u)))]
    [(> table-tot 0.0) (max table-tot (uh-total-hp u))]
    [else (uh-total-hp u)]))

(: uh-missing-hp (-> Any Float))
(define (uh-missing-hp u)
  (max 0.0 (- (uh-max-total-hp u) (uh-total-hp u))))

(: uh-hp-ratio (-> Any Float))
(define (uh-hp-ratio u)
  (define m (uh-max-total-hp u))
  (if (<= m 0.0) 1.0 (min 1.0 (max 0.0 (/ (uh-total-hp u) m)))))

(: buff-entry->sym (-> Any (Option Symbol)))
(define (buff-entry->sym b)
  (cond
    [(symbol? b) b]
    [(string? b) (string->symbol (string-downcase (string-trim b)))]
    [(exact-integer? b)
     (case b
       [(5) 'graviton-beam]
       [(6) 'ghost-cloak]
       [(7) 'banshee-cloak]
       [(17) 'fungal-growth]
       [(18) 'guardian-shield]
       [(22) 'neural-parasite]
       [(28) 'psi-storm]
       [(36) 'contaminate]
       [(49) 'oracle-revelation]
       [(72) 'stasis]
       [(83) 'blinding-cloud]
       [(89) 'medivac-speed-boost]
       [(99) 'oracle-weapon]
       [(116) 'lock-on]
       [(122) 'void-ray-prismatic-alignment]
       [(129) 'oracle-stasis-trap-target]
       [(132) 'parasitic-bomb]
       [(277) 'interference-matrix]
       [(279) 'raven-shredder-missile-tint]
       [(280) 'anti-armor-missile]
       [(288) 'transfusion]
       [(297) 'microbial-shroud]
       [(300) 'interference-matrix-carrier]
       [(302) 'hydralisk-frenzy]
       [else #f])]
    [else #f]))

(: uh-buffs (-> Any (Listof Symbol)))
(define (uh-buffs u)
  (define raw (dyn-hash-ref u 'buffs '()))
  (define items : (Listof Any)
    (cond
      [(list? raw) raw]
      [(vector? raw) (vector->list raw)]
      [else '()]))
  (for/fold ([acc : (Listof Symbol) '()])
            ([b (in-list items)])
    (define s (buff-entry->sym b))
    (if s (cons s acc) acc)))

(: uh-has-buff? (-> Any Symbol Boolean))
(define (uh-has-buff? u target-buff)
  (dyn-u-has-buff? u target-buff))

(: uh-cloaked? (-> Any Boolean))
(define (uh-cloaked? u)
  (or (eq? (dyn-hash-ref u 'cloaked #f) #t)
      (let ([cv (dyn-hash-ref u 'cloak 0)])
        (or (eq? cv #t)
            (and (exact-integer? cv) (or (= cv 1) (= cv 2) (= cv 4)))
            (and (memq (safe-sym cv 'unknown) '(cloaked cloaked-detected cloaked-allied)) #t)))))

(: uh-burrowed? (-> Any Boolean))
(define (uh-burrowed? u)
  (or (eq? (dyn-hash-ref u 'is-burrowed #f) #t)
      (eq? (dyn-hash-ref u 'burrowed #f) #t)
      (and (memq (uh-raw-type u)
                 '(lurker-burrowed lurker-mp-burrowed widow-mine-burrowed
                   infestor-burrowed roach-burrowed zergling-burrowed
                   baneling-burrowed hydralisk-burrowed ultralisk-burrowed
                   queen-burrowed drone-burrowed swarm-host-burrowed))
           #t)))

(: uh-hallucination? (-> Any Boolean))
(define (uh-hallucination? u)
  (dyn-u-hallucination-flag u))

(: current-spell-flying-cache (Parameterof (Option (HashTable Any Symbol))))
(define current-spell-flying-cache (make-parameter #f))

(: uh-flying? (-> Any Boolean))
(define (uh-flying? u)
  (define ht (current-spell-flying-cache))
  (cond
    [ht
     (define cached (hash-ref ht u #f))
     (cond
       [(eq? cached 'yes) #t]
       [(eq? cached 'no) #f]
       [else
        (define res
          (or (dyn-u-flying-flag u)
              (sc2-unit-is-flying-sym? (uh-type u))))
        (hash-set! ht u (if res 'yes 'no))
        res])]
    [else
     (or (dyn-u-flying-flag u)
         (sc2-unit-is-flying-sym? (uh-type u)))]))

(: uh-detector? (-> Any Boolean))
(define (uh-detector? u)
  (or (eq? (dyn-hash-ref u 'is-detector #f) #t)
      (eq? (dyn-hash-ref u 'detector? #f) #t)
      (sc2-unit-is-detector-sym? (uh-type u))
      (and (memq (uh-type u) SC2-MOBILE-DETECTOR-SYMS) #t)
      (and (memq (uh-type u) SC2-STATIC-DETECTOR-SYMS) #t)))

(: uh-order-ids (-> Any (Listof Integer)))
(define (uh-order-ids u)
  (define top-ab (safe-int (dyn-hash-ref u 'order-ability-id 0) 0))
  (define orders-raw (dyn-hash-ref u 'orders '()))
  (define lst : (Listof Any)
    (cond
      [(list? orders-raw) orders-raw]
      [(vector? orders-raw) (vector->list orders-raw)]
      [else '()]))
  (define order-ids
    (for/fold ([acc : (Listof Integer) '()])
              ([ord (in-list lst)])
      (define ab
        (cond
          [(exact-integer? ord) ord]
          [(hash? ord)
           (let ([id1 (safe-int (dyn-hash-ref ord 'ability-id 0) 0)])
             (if (> id1 0) id1 (safe-int (dyn-hash-ref ord 'ability_id 0) 0)))]
          [else 0]))
      (if (> ab 0) (cons ab acc) acc)))
  (if (> top-ab 0) (cons top-ab order-ids) order-ids))

;; Returns `#t` if unit is currently executing a protected channel or Archon morph order.
(: spellcaster-channel-protected? (-> Any Boolean))
(define (spellcaster-channel-protected? u)
  (for/or : Boolean ([ab (in-list (uh-order-ids u))])
    (define cls (sc2-order-protection-class ab))
    (or (eq? cls 'channel) (eq? cls 'morph) (= ab 2324) (= ab 1825) (= ab 290)))) ; physics: 290/2069/2073 ViperConsume channel

(: velocity-lead-xy (-> Any Float (Values Float Float)))
(define (velocity-lead-xy u max-lead)
  (define vx (uh-vx u))
  (define vy (uh-vy u))
  (define spd2 (+ (* vx vx) (* vy vy)))
  (if (<= spd2 0.0625) ;; speed <= 0.25 tiles/sec
      (values (uh-x u) (uh-y u))
      (let* ([spd (flsqrt spd2)]
             [lead (min max-lead (* 0.25 spd))])
        (values (clamp-coord (+ (uh-x u) (* lead (/ vx spd))))
                (clamp-coord (+ (uh-y u) (* lead (/ vy spd))))))))

;; -----------------------------------------------------------------------------
;; 4. Universal delta-f = 0 Claims, Lockouts & Disruptor Stagger Primitives
;; -----------------------------------------------------------------------------

(: spell-point-default-radius (-> Symbol Float))
(define (spell-point-default-radius ab)
  (define key (canonical-spell-key ab))
  (case key
    [(spawn-creep-tumor) 3.5]
    [(auto-turret) 2.0]
    [else (sc2-spell-claim-radius key 2.0)]))

(: spell-point-default-ttl (-> Symbol Integer))
(define (spell-point-default-ttl ab)
  (case (canonical-spell-key ab)
    [(psi-storm) PSI-STORM-CLAIM-TTL]
    [(emp-round) EMP-CLAIM-TTL]
    [(fungal-growth) FUNGAL-CLAIM-TTL]
    [(blinding-cloud) BLINDING-CLOUD-CLAIM-TTL]
    [(guardian-shield) GUARDIAN-SHIELD-CLAIM-TTL]
    [(oracle-revelation) ORACLE-REVELATION-CLAIM-TTL]
    [(force-field) FORCE-FIELD-CLAIM-TTL]
    [(corrosive-bile) CORROSIVE-BILE-CLAIM-TTL]
    [(anti-armor-missile) ANTI-ARMOR-CLAIM-TTL]
    [(microbial-shroud) MICROBIAL-SHROUD-CLAIM-TTL]
    [(stasis-ward) STASIS-WARD-CLAIM-TTL]
    [(spawn-creep-tumor auto-turret) 64]
    [else 32]))

(: prune-hash-below! (-> (HashTable Integer Integer) Integer Void))
(define (prune-hash-below! ht frame)
  (define stale
    (for/fold ([ks : (Listof Integer) '()])
              ([(k v) (in-hash ht)])
      (if (<= v frame) (cons k ks) ks)))
  (for ([k (in-list stale)])
    (hash-remove! ht k)))

;; Prune all expired spatial point claims, unit claims, and temporary windows.
(: prune-spell-claims! (-> spell-claims Integer Void))
(define (prune-spell-claims! claims current-frame)
  (set-spell-claims-point-claims!
   claims
   (for/list : (Listof point-claim)
             ([c (in-list (spell-claims-point-claims claims))]
              #:when (> (point-claim-expires-frame c) current-frame))
     c))
  (set-spell-claims-unit-claims!
   claims
   (for/list : (Listof unit-claim)
             ([c (in-list (spell-claims-unit-claims claims))]
              #:when (> (unit-claim-expires-frame c) current-frame))
     c))
  (prune-hash-below! (spell-claims-ghost-snipe-unlock claims) current-frame)
  (prune-hash-below! (spell-claims-ht-merge-lock-until claims) current-frame)
  (prune-hash-below! (spell-claims-ravager-bile-ready-frame claims) current-frame)
  (prune-hash-below! (spell-claims-medivac-boost-ready-frame claims) current-frame)
  (prune-hash-below! (spell-claims-cyclone-lock-on-ready-frame claims) current-frame)
  (prune-hash-below! (spell-claims-bc-jump-ready-frame claims) current-frame)
  (prune-hash-below! (spell-claims-bc-yamato-ready-frame claims) current-frame)
  (prune-hash-below! (spell-claims-corruptor-spray-ready-frame claims) current-frame)
  (prune-hash-below! (spell-claims-dt-blink-ready-frame claims) current-frame)
  (prune-hash-below! (spell-claims-bc-yamato-issue-frame claims) (- current-frame 64))
  (prune-hash-below! (spell-claims-stalker-blink-ready-frame claims) current-frame)
  (prune-hash-below! (spell-claims-viper-abduct-lock-frame claims) current-frame)
  (let ([st (spell-claims-dt-blink-issue-state claims)])
    (define stale-dt
      (for/fold ([ks : (Listof Integer) '()])
                ([(k v) (in-hash st)])
        (if (<= (+ (vector-ref v 0) 64) current-frame) (cons k ks) ks)))
    (for ([k (in-list stale-dt)])
      (hash-remove! st k))))

;; Returns `#t` if an active claim of `ability` covers `(x, y)` at `current-frame`.
;; Supports `(claims ability x y frame)` and `(claims ability x y radius frame)`.
(: spell-point-claimed? (->* (spell-claims Symbol Real Real Real) ((Option Real) #:radius (Option Real)) Boolean))
(define (spell-point-claimed? claims ability x y arg5 [arg6 #f] #:radius [kw-radius #f])
  (define ab (canonical-spell-key ability))
  (define fx (safe-fl x 0.0))
  (define fy (safe-fl y 0.0))
  (define-values (rad frame)
    (cond
      [arg6 (values (safe-fl arg5 (spell-point-default-radius ab)) (safe-int arg6 0))]
      [(exact-integer? arg5)
       (values (if kw-radius (safe-fl kw-radius (spell-point-default-radius ab)) (spell-point-default-radius ab))
               arg5)]
      [else (values (spell-point-default-radius ab) (safe-int arg5 0))]))
  (for/or : Boolean ([c (in-list (spell-claims-point-claims claims))])
    (and (eq? (point-claim-ability c) ab)
         (> (point-claim-expires-frame c) frame)
         (< (dist2 fx fy (point-claim-x c) (point-claim-y c))
            (max rad (point-claim-radius c))))))

;; Atomically reserve an AoE cast point `(x, y)` if no active claim overlaps.
;; Supports 5-arg `(claims ab x y frame)`, 6-arg `(claims ab x y radius frame)`,
;; 7-arg `(claims ab x y radius frame ttl)`, or keyword overrides.
(: spell-claim-point?!
   (->* (spell-claims Symbol Real Real)
        ((Option Real) (Option Real) (Option Integer) #:radius (Option Real) #:frame (Option Integer) #:ttl (Option Integer))
        Boolean))
(define (spell-claim-point?! claims ability x y [arg5 #f] [arg6 #f] [arg7 #f]
                             #:radius [kw-radius #f] #:frame [kw-frame #f] #:ttl [kw-ttl #f])
  (define ab (canonical-spell-key ability))
  (define fx (safe-fl x 0.0))
  (define fy (safe-fl y 0.0))
  (define-values (rad frame ttl)
    (cond
      [(and arg5 arg6 arg7)
       (values (safe-fl arg5 (spell-point-default-radius ab))
               (safe-int arg6 0)
               (max 1 (safe-int arg7 (spell-point-default-ttl ab))))]
      [(and arg5 arg6)
       (values (safe-fl arg5 (spell-point-default-radius ab))
               (safe-int arg6 0)
               (if kw-ttl (max 1 kw-ttl) (spell-point-default-ttl ab)))]
      [arg5
       (values (if kw-radius (safe-fl kw-radius (spell-point-default-radius ab)) (spell-point-default-radius ab))
               (if kw-frame kw-frame (safe-int arg5 0))
               (if kw-ttl (max 1 kw-ttl) (spell-point-default-ttl ab)))]
      [else
       (values (if kw-radius (safe-fl kw-radius (spell-point-default-radius ab)) (spell-point-default-radius ab))
               (or kw-frame 0)
               (if kw-ttl (max 1 kw-ttl) (spell-point-default-ttl ab)))]))
  (cond
    [(spell-point-claimed? claims ab fx fy rad frame) #f]
    [else
     (define active
       (for/list : (Listof point-claim)
                 ([c (in-list (spell-claims-point-claims claims))]
                  #:when (> (point-claim-expires-frame c) frame))
         c))
     (set-spell-claims-point-claims!
      claims
      (cons (point-claim ab fx fy rad frame (+ frame ttl)) active))
     (when (eq? ab 'guardian-shield)
       (set-spell-claims-last-guardian-shield-frame! claims frame))
     #t]))

;; Count active unit-target claims for `(ability, target-tag)` at `current-frame`.
(: spell-unit-claim-count (-> spell-claims Symbol Integer Integer Integer))
(define (spell-unit-claim-count claims ability target-tag current-frame)
  (define ab (canonical-spell-key ability))
  (for/sum : Integer ([c (in-list (spell-claims-unit-claims claims))])
    (if (and (eq? (unit-claim-ability c) ab)
             (= (unit-claim-target-tag c) target-tag)
             (> (unit-claim-expires-frame c) current-frame))
        1
        0)))

;; L40-P0-1e (`z14`): Distinguish ANOTHER caster's claim vs THIS caster's own active claim so
;; an approaching Infestor never self-blocks on tick 2 of its own `neural-approach` reservation!
(: spell-unit-claimed-by-other? (-> spell-claims Symbol Integer Integer Integer Boolean))
(define (spell-unit-claimed-by-other? claims ability target-tag caster-tag current-frame)
  (define ab (canonical-spell-key ability))
  (for/or : Boolean ([c (in-list (spell-claims-unit-claims claims))])
    (and (eq? (unit-claim-ability c) ab)
         (= (unit-claim-target-tag c) target-tag)
         (> (unit-claim-expires-frame c) current-frame)
         (not (= (unit-claim-caster-tag c) caster-tag)))))

(: spell-unit-claimed-by-self? (-> spell-claims Symbol Integer Integer Integer Boolean))
(define (spell-unit-claimed-by-self? claims ability target-tag caster-tag current-frame)
  (define ab (canonical-spell-key ability))
  (for/or : Boolean ([c (in-list (spell-claims-unit-claims claims))])
    (and (eq? (unit-claim-ability c) ab)
         (= (unit-claim-target-tag c) target-tag)
         (> (unit-claim-expires-frame c) current-frame)
         (= (unit-claim-caster-tag c) caster-tag))))

(: spell-renew-unit-claim! (-> spell-claims Symbol Integer Integer Integer Integer Boolean))
(define (spell-renew-unit-claim! claims ability target-tag caster-tag current-frame ttl)
  (define ab (canonical-spell-key ability))
  (define renewed? : Boolean #f)
  (define updated
    (for/list : (Listof unit-claim)
              ([c (in-list (spell-claims-unit-claims claims))]
               #:when (> (unit-claim-expires-frame c) current-frame))
      (if (and (eq? (unit-claim-ability c) ab)
               (= (unit-claim-target-tag c) target-tag)
               (= (unit-claim-caster-tag c) caster-tag))
          (begin
            (set! renewed? #t)
            (unit-claim ab target-tag caster-tag (unit-claim-frame c) (+ current-frame (max 1 ttl))))
          c)))
  (when renewed?
    (set-spell-claims-unit-claims! claims updated))
  renewed?)

;; Determine effective concurrent caster cap on `target-tag` per #115/#117 & SC2 5.0.14 rules.
(: unit-claim-effective-cap
   (->* (Symbol Real Real (Option Positive-Integer) Boolean)
        (#:target-sym (Option Symbol))
        Positive-Integer))
(define (unit-claim-effective-cap ab target-hp missing-hp explicit-max allow-multi?
                                  #:target-sym [target-sym #f])
  (cond
    [explicit-max explicit-max]
    [(eq? ab 'steady-targeting)
     ;; SC2 5.0.14 Steady Targeting: 130 base + 40 vs Psionic (170 vs Psionic, 130 vs non-Psionic).
     (define snipe-base (sc2-spell-base-damage 'steady-targeting SNIPE-BASE-DAMAGE))
     (define snipe-bonus (sc2-spell-bonus-damage 'steady-targeting SNIPE-PSIONIC-BONUS))
     (define snipe-dmg : Float
       (if (and target-sym (unit-attr-has-any? target-sym SC2-UNIT-ATTR-PSIONIC))
           (+ snipe-base snipe-bonus)
           snipe-base))
     (define eff (if (> (safe-fl target-hp 0.0) 0.0) (safe-fl target-hp snipe-dmg) snipe-dmg))
     (define c (safe-ceil-div eff snipe-dmg))
     (if (> c 0) c 1)]
    [(eq? ab 'yamato-cannon)
     (define eff (if (> (safe-fl target-hp 0.0) 0.0) (safe-fl target-hp YAMATO-DAMAGE) YAMATO-DAMAGE))
     (define c (safe-ceil-div eff YAMATO-DAMAGE))
     (if (> c 0) c 1)]
    [(eq? ab 'transfusion)
     (if (and allow-multi? (>= (safe-fl missing-hp 0.0) 110.0)) 2 1)]
    [else 1]))

;; Atomically reserve a single/HP-capped unit-target spell cast on `target-tag`.
;; Enforces `target-tag > 0` and delta-f = 0 / overkill limits.
(: spell-claim-unit?!
   (->* (spell-claims Symbol Integer Integer)
        (Integer #:caster-tag Integer #:max-casters (Option Positive-Integer) #:target-hp Real #:missing-hp Real #:allow-multi? Boolean #:target-sym (Option Symbol))
        Boolean))
(define (spell-claim-unit?! claims ability target-tag current-frame
                            [ttl UNIT-SPELL-CLAIM-TTL]
                            #:caster-tag [caster-tag 0]
                            #:max-casters [max-casters #f]
                            #:target-hp [target-hp 0.0]
                            #:missing-hp [missing-hp 0.0]
                            #:allow-multi? [allow-multi? #t]
                            #:target-sym [target-sym #f])
  (define ab (canonical-spell-key ability))
  (cond
    [(<= target-tag 0) #f]
    [else
     (define active
       (for/list : (Listof unit-claim)
                 ([c (in-list (spell-claims-unit-claims claims))]
                  #:when (> (unit-claim-expires-frame c) current-frame))
         c))
     (define matching
       (for/list : (Listof unit-claim)
                 ([c (in-list active)]
                  #:when (and (eq? (unit-claim-ability c) ab)
                              (= (unit-claim-target-tag c) target-tag)))
         c))
     (define cap (unit-claim-effective-cap ab target-hp missing-hp max-casters allow-multi?
                                           #:target-sym target-sym))
     (define same-caster-this-frame?
       (and (> caster-tag 0)
            (for/or : Boolean ([c (in-list matching)])
              (and (= (unit-claim-caster-tag c) caster-tag)
                   (= (unit-claim-frame c) current-frame)))))
     (cond
       [same-caster-this-frame? #f]
       [(>= (length matching) cap) #f]
       [else
        (set-spell-claims-unit-claims!
         claims
         (cons (unit-claim ab target-tag caster-tag current-frame (+ current-frame (max 1 ttl)))
               active))
        #t])]))

;; Record an army-wide Disruptor Purification Nova cast at `current-frame`.
(: record-disruptor-nova-cast! (-> spell-claims Integer Void))
(define (record-disruptor-nova-cast! claims current-frame)
  (set-spell-claims-last-disruptor-nova-frame! claims current-frame))

(: clone-int-int-ht (-> (HashTable Integer Integer) (HashTable Integer Integer)))
(define (clone-int-int-ht src)
  (define dst : (HashTable Integer Integer) ((inst make-hasheqv Integer Integer)))
  (for ([(k v) (in-hash src)])
    (hash-set! dst k v))
  dst)

(: clone-int-vec-ht
   (-> (HashTable Integer (Vector Integer Float Float))
       (HashTable Integer (Vector Integer Float Float))))
(define (clone-int-vec-ht src)
  (define dst : (HashTable Integer (Vector Integer Float Float))
    ((inst make-hasheqv Integer (Vector Integer Float Float))))
  (for ([(k v) (in-hash src)])
    (hash-set! dst k (vector (vector-ref v 0) (vector-ref v 1) (vector-ref v 2))))
  dst)

;; Deep-clone `spell-claims` (including weak side-tables) so planners can evaluate
;; intra-tick delta-f = 0 spatial/unit dedup on a trial copy and commit ONLY those
;; directives that pass fair-play batch admission (`emit-batch!`).
(: clone-spell-claims (-> spell-claims spell-claims))
(define (clone-spell-claims src)
  (define dst
    (spell-claims
     (spell-claims-point-claims src)
     (spell-claims-unit-claims src)
     (spell-claims-last-disruptor-nova-frame src)
     (spell-claims-last-guardian-shield-frame src)
     (spell-claims-last-hallucination-phoenix-frame src)
     (clone-int-int-ht (spell-claims-ghost-snipe-unlock src))
     (clone-int-int-ht (spell-claims-oracle-beam-start src))
     (clone-int-int-ht (spell-claims-ravager-bile-ready-frame src))
     (clone-int-int-ht (spell-claims-ht-storm-frame src))
     (clone-int-int-ht (spell-claims-ht-merge-lock-until src))
     (clone-int-int-ht (spell-claims-ghost-cloak-frame src))
     (clone-int-int-ht (spell-claims-medivac-boost-ready-frame src))
     (clone-int-int-ht (spell-claims-cyclone-lock-on-ready-frame src))
     (clone-int-int-ht (spell-claims-bc-jump-ready-frame src))
     (clone-int-int-ht (spell-claims-bc-yamato-ready-frame src))
     (clone-int-int-ht (spell-claims-corruptor-spray-ready-frame src))
     (clone-int-int-ht (spell-claims-dt-blink-ready-frame src))
     (clone-int-vec-ht (spell-claims-dt-blink-issue-state src))
     (clone-int-int-ht (spell-claims-bc-yamato-issue-frame src))
     (clone-int-int-ht (spell-claims-stalker-blink-ready-frame src))
     (clone-int-int-ht (spell-claims-viper-abduct-lock-frame src))))
  (hash-set! sentry-gs-frame-table dst (clone-int-int-ht (get-sentry-gs-table src)))
  (hash-set! disruptor-nova-ready-table dst (clone-int-int-ht (get-disruptor-nova-ready-table src)))
  (hash-set! oracle-rev-retreat-table dst (clone-int-vec-ht (get-oracle-rev-retreat-table src)))
  (hash-set! oracle-beam-cmd-cd-table dst (clone-int-int-ht (get-oracle-beam-cmd-cd-table src)))
  dst)

(: sync-int-key! (-> (HashTable Integer Integer) (HashTable Integer Integer) Integer Void))
(define (sync-int-key! dst src k)
  (when (> k 0)
    (if (hash-has-key? src k)
        (hash-set! dst k (hash-ref src k (lambda () 0)))
        (hash-remove! dst k))))

(: sync-vec-key!
   (-> (HashTable Integer (Vector Integer Float Float))
       (HashTable Integer (Vector Integer Float Float))
       Integer
       Void))
(define (sync-vec-key! dst src k)
  (when (> k 0)
    (define v (hash-ref src k (lambda () #f)))
    (if v
        (hash-set! dst k (vector (vector-ref v 0) (vector-ref v 1) (vector-ref v 2)))
        (hash-remove! dst k))))

;; Commit per-caster cooldowns, channel locks, unit claims, and spatial point claims
;; from `trial` into `dst` strictly for an admitted `spell-directive` `d`.
(: commit-admitted-spell-directive! (-> spell-claims spell-claims spell-directive Integer Void))
(define (commit-admitted-spell-directive! dst trial d current-frame)
  (define ctag (spell-directive-caster-tag d))
  (define ttag (spell-directive-target-tag d))
  (define mode (spell-directive-target-mode d))
  (define raw-ab (spell-directive-ability d))
  (define ab (canonical-spell-key raw-ab))
  (define tx (spell-directive-target-x d))
  (define ty (spell-directive-target-y d))
  ;; Sync per-caster cooldown / channel / state entries
  (sync-int-key! (spell-claims-ghost-snipe-unlock dst) (spell-claims-ghost-snipe-unlock trial) ctag)
  (sync-int-key! (spell-claims-oracle-beam-start dst) (spell-claims-oracle-beam-start trial) ctag)
  (sync-int-key! (spell-claims-ravager-bile-ready-frame dst) (spell-claims-ravager-bile-ready-frame trial) ctag)
  (sync-int-key! (spell-claims-ht-storm-frame dst) (spell-claims-ht-storm-frame trial) ctag)
  (sync-int-key! (spell-claims-ht-merge-lock-until dst) (spell-claims-ht-merge-lock-until trial) ctag)
  (when (eq? mode 'pair)
    (sync-int-key! (spell-claims-ht-merge-lock-until dst) (spell-claims-ht-merge-lock-until trial) ttag))
  (sync-int-key! (spell-claims-ghost-cloak-frame dst) (spell-claims-ghost-cloak-frame trial) ctag)
  (sync-int-key! (spell-claims-medivac-boost-ready-frame dst) (spell-claims-medivac-boost-ready-frame trial) ctag)
  (sync-int-key! (spell-claims-cyclone-lock-on-ready-frame dst) (spell-claims-cyclone-lock-on-ready-frame trial) ctag)
  (sync-int-key! (spell-claims-bc-jump-ready-frame dst) (spell-claims-bc-jump-ready-frame trial) ctag)
  (sync-int-key! (spell-claims-bc-yamato-ready-frame dst) (spell-claims-bc-yamato-ready-frame trial) ctag)
  (sync-int-key! (spell-claims-corruptor-spray-ready-frame dst) (spell-claims-corruptor-spray-ready-frame trial) ctag)
  (sync-int-key! (spell-claims-dt-blink-ready-frame dst) (spell-claims-dt-blink-ready-frame trial) ctag)
  (sync-vec-key! (spell-claims-dt-blink-issue-state dst) (spell-claims-dt-blink-issue-state trial) ctag)
  (sync-int-key! (spell-claims-bc-yamato-issue-frame dst) (spell-claims-bc-yamato-issue-frame trial) ctag)
  (sync-int-key! (spell-claims-stalker-blink-ready-frame dst) (spell-claims-stalker-blink-ready-frame trial) ctag)
  (sync-int-key! (spell-claims-viper-abduct-lock-frame dst) (spell-claims-viper-abduct-lock-frame trial) ctag)
  (sync-int-key! (get-sentry-gs-table dst) (get-sentry-gs-table trial) ctag)
  (sync-int-key! (get-disruptor-nova-ready-table dst) (get-disruptor-nova-ready-table trial) ctag)
  (sync-vec-key! (get-oracle-rev-retreat-table dst) (get-oracle-rev-retreat-table trial) ctag)
  (sync-int-key! (get-oracle-beam-cmd-cd-table dst) (get-oracle-beam-cmd-cd-table trial) ctag)
  ;; Sync army-wide timestamps when matching ability was admitted
  (when (eq? ab 'guardian-shield)
    (set-spell-claims-last-guardian-shield-frame! dst (spell-claims-last-guardian-shield-frame trial)))
  (when (or (memq raw-ab '(hallucination-phoenix hallucination-oracle))
            (memq ab '(hallucination-phoenix hallucination-oracle)))
    (set-spell-claims-last-hallucination-phoenix-frame! dst (spell-claims-last-hallucination-phoenix-frame trial)))
  (when (eq? ab 'purification-nova)
    (set-spell-claims-last-disruptor-nova-frame! dst (spell-claims-last-disruptor-nova-frame trial)))
  ;; Commit any unit-claims added or renewed by `ctag` in `trial`
  (when (> ctag 0)
    (define base-ucs
      (for/list : (Listof unit-claim)
                ([uc (in-list (spell-claims-unit-claims dst))]
                 #:when (> (unit-claim-expires-frame uc) current-frame))
        (define renewed-match
          (for/or : (Option unit-claim) ([tc (in-list (spell-claims-unit-claims trial))])
            (and (= (unit-claim-caster-tag tc) ctag)
                 (eq? (unit-claim-ability tc) (unit-claim-ability uc))
                 (= (unit-claim-target-tag tc) (unit-claim-target-tag uc))
                 (> (unit-claim-expires-frame tc) (unit-claim-expires-frame uc))
                 tc)))
        (or renewed-match uc)))
    (define fresh-ucs
      (for/list : (Listof unit-claim)
                ([tc (in-list (spell-claims-unit-claims trial))]
                 #:when (and (= (unit-claim-caster-tag tc) ctag)
                             (= (unit-claim-frame tc) current-frame)
                             (not (for/or : Boolean ([uc (in-list base-ucs)])
                                    (and (= (unit-claim-caster-tag uc) ctag)
                                         (eq? (unit-claim-ability uc) (unit-claim-ability tc))
                                         (= (unit-claim-target-tag uc) (unit-claim-target-tag tc))
                                         (= (unit-claim-frame uc) current-frame))))))
        tc))
    (set-spell-claims-unit-claims! dst (append fresh-ucs base-ucs)))
  ;; Commit any spatial point-claims added at `current-frame` for this directive
  (define base-pcs
    (for/list : (Listof point-claim)
              ([pc (in-list (spell-claims-point-claims dst))]
               #:when (> (point-claim-expires-frame pc) current-frame))
      pc))
  (define fresh-pcs
    (for/list : (Listof point-claim)
              ([tc (in-list (spell-claims-point-claims trial))]
               #:when (and (= (point-claim-frame tc) current-frame)
                           (or (eq? (point-claim-ability tc) ab)
                               (and (eq? ab 'parasitic-bomb)
                                    (eq? (point-claim-ability tc) 'parasitic-bomb-zone)))
                           (<= (dist2 (point-claim-x tc) (point-claim-y tc) tx ty) 0.35)
                           (not (for/or : Boolean ([pc (in-list base-pcs)])
                                  (and (eq? (point-claim-ability pc) (point-claim-ability tc))
                                       (= (point-claim-frame pc) current-frame)
                                       (<= (dist2 (point-claim-x pc) (point-claim-y pc)
                                                  (point-claim-x tc) (point-claim-y tc))
                                           0.05))))))
      tc))
  (when (pair? fresh-pcs)
    (set-spell-claims-point-claims! dst (append fresh-pcs base-pcs))))

;; Check #115 `28f-32f` (`med=31f`) army-wide Disruptor Purification Nova stagger gate.
;; When `#:commit? #t` is passed and ready, atomically advances the Nova timestamp.
(: disruptor-nova-stagger-ready? (->* (spell-claims Integer) (Integer #:commit? Boolean) Boolean))
(define (disruptor-nova-stagger-ready? claims current-frame
                                       [stagger-frames DISRUPTOR-NOVA-STAGGER-DEFAULT-FRAMES]
                                       #:commit? [commit? #f])
  (define last-f (spell-claims-last-disruptor-nova-frame claims))
  (define ready?
    (or (< last-f -5000)
        (>= (- current-frame last-f) stagger-frames)))
  (when (and ready? commit?)
    (set-spell-claims-last-disruptor-nova-frame! claims current-frame))
  ready?)

;; Lock a Ghost out of movement/kiting/recasting for `duration-frames` (`34f` per #115).
(: lock-ghost-snipe-channel! (->* (spell-claims Integer Integer) (Integer) Void))
(define (lock-ghost-snipe-channel! claims caster-tag current-frame
                                   [duration-frames SNIPE-CHANNEL-LOCKOUT-FRAMES])
  (when (> caster-tag 0)
    (hash-set! (spell-claims-ghost-snipe-unlock claims)
               caster-tag
               (+ current-frame (max 1 duration-frames)))))

;; Returns `#t` if Ghost (`tag` or unit hash) is inside its `34f` Snipe channel lockout.
(: snipe-channel-locked? (-> spell-claims Any Integer Boolean))
(define (snipe-channel-locked? claims caster-or-tag current-frame)
  (define tag : Integer
    (if (exact-integer? caster-or-tag)
        caster-or-tag
        (uh-tag caster-or-tag)))
  (define unlock-f (hash-ref (spell-claims-ghost-snipe-unlock claims) tag (lambda () -1)))
  (or (< current-frame unlock-f)
      (and (hash? caster-or-tag)
           (for/or : Boolean ([ab (in-list (uh-order-ids caster-or-tag))])
             (= ab 2714)))))

;; L40-P0-1d (`t15`): Returns `#t` if Battlecruiser (`tag` or unit hash) is actively channeling
;; Yamato Cannon (`order == 401` / `2358` Tactical Jump) OR inside its `52f` (`48`-loop channel +
;; `4f` margin) Yamato cast lock with `yamato-cooldown <= 0` so NO `attack-unit`/`move`/`401`
;; overwrites can cancel the beam mid-channel!
(: bc-yamato-channel-locked? (-> spell-claims Any Integer Boolean))
(define (bc-yamato-channel-locked? claims caster-or-tag current-frame)
  (define tag : Integer
    (if (exact-integer? caster-or-tag)
        caster-or-tag
        (uh-tag caster-or-tag)))
  (define obs-cd : Integer
    (if (hash? caster-or-tag)
        (safe-int (dyn-hash-ref caster-or-tag 'yamato-cooldown 0) 0)
        0))
  (define ord-chan? : Boolean
    (and (hash? caster-or-tag)
         (for/or : Boolean ([ab (in-list (uh-order-ids caster-or-tag))])
           (or (= ab 401) (= ab 2358)))))
  (define f0 : (Option Integer)
    (hash-ref (spell-claims-bc-yamato-issue-frame claims) tag (lambda () #f)))
  (or ord-chan?
      (and (integer? f0)
           (<= obs-cd 0)
           (>= current-frame f0)
           (< (- current-frame f0) 52))))

;; A request alone reserves the channel briefly. Only an observed cast
;; or cooldown should commit the full cooldown on the live claims.
(: observe-bc-yamato! (-> spell-claims Any Integer Void))
(define (observe-bc-yamato! claims u current-frame)
  (define cd (safe-int (dyn-hash-ref u 'yamato-cooldown 0) 0))
  (define primary (safe-int (dyn-hash-ref u 'order-ability-id 0) 0))
  (when (or (> cd 0) (= primary 401)
            (and (= primary 0) (dyn-u-has-order-ability? u 401)))
    (define tag (uh-tag u))
    (define issued (spell-claims-bc-yamato-issue-frame claims))
    (define ready (spell-claims-bc-yamato-ready-frame claims))
    (define prior (hash-ref ready tag (lambda () -1)))
    (define start (hash-ref issued tag (lambda () #f)))
    (when (or start (<= prior current-frame))
      (hash-set! ready tag (max prior (+ (or start current-frame) BC-YAMATO-COOLDOWN-FRAMES))))
    (when (> cd 0) (hash-remove! issued tag))))

;; Returns `(values active? dwell-frames)` for an Oracle's Pulsar Beam mutex tracker.
(: oracle-pulsar-beam-active? (-> spell-claims Any Integer (Values Boolean Integer)))
(define (oracle-pulsar-beam-active? claims oracle-u current-frame)
  (define o-tag (if (exact-integer? oracle-u) oracle-u (uh-tag oracle-u)))
  (define start-ht (spell-claims-oracle-beam-start claims))
  (define explicit-off?
    (and (hash? oracle-u)
         (dyn-hash-has-key? oracle-u 'pulsar-beam-on?)
         (not (eq? (dyn-hash-ref oracle-u 'pulsar-beam-on? #t) #t))))
  (define buff-on?
    (and (hash? oracle-u)
         (or (uh-has-buff? oracle-u 'oracle-weapon)
             (uh-has-buff? oracle-u 'pulsar-beam)
             (eq? (dyn-hash-ref oracle-u 'pulsar-beam-on? #f) #t)
             (eq? (dyn-hash-ref oracle-u 'pulsar-beam? #f) #t))))
  ;; Loop 89P-T1 (`#3130` `sc2-runby-ro09`): When live obs carries `'buffs` and `oracle-weapon`
  ;; (`99`) is NOT active, only trust `start-ht` for a 12f in-flight grace window instead of
  ;; latching a phantom beam-on state for 450f when `2375` did not activate!
  (define has-live-buffs?
    (and (hash? oracle-u)
         (or (dyn-hash-has-key? oracle-u 'buffs)
             (dyn-hash-has-key? oracle-u 'buff-ids))))
  (cond
    [explicit-off?
     (hash-remove! start-ht o-tag)
     (values #f 0)]
    [buff-on?
     (define st
       (or (hash-ref start-ht o-tag (lambda () #f))
           (begin (hash-set! start-ht o-tag current-frame) current-frame)))
     (values #t (max 0 (- current-frame st)))]
    [(hash-ref start-ht o-tag (lambda () #f))
     => (lambda ([st : Integer])
          (define dwell (max 0 (- current-frame st)))
          (define max-stale (if has-live-buffs? 12 450))
          (if (or (< current-frame st) (> dwell max-stale))
              (begin (hash-remove! start-ht o-tag) (values #f 0))
              (values #t dwell)))]
    [else (values #f 0)]))

;; -----------------------------------------------------------------------------
;; 5. Shared Spatial Scoring, Cluster Selection & Effect Helpers
;; -----------------------------------------------------------------------------

(: unit-combat-relevant? (-> Any Boolean))
(define (unit-combat-relevant? u)
  (define t (uh-type u))
  (and (not (memq t '(larva egg cocoon baneling-cocoon ravager-cocoon
                      brood-lord-cocoon overlord-cocoon overlord
                      overlord-transport changeling changeling-zealot
                      changeling-marine changeling-marine-shield
                      changeling-zergling changeling-zergling-wings
                      adept-phase-shift disruptor-phased kd8-charge
                      parasitic-bomb-dummy mule broodling broodling-escort
                      creep-tumor creep-tumor-burrowed creep-tumor-queen)))
       (not (memq t '(scv probe drone)))
       (not (uh-hallucination? u))))

(: count-units-within (-> (Listof Any) Float Float Float (-> Any Boolean) Integer))
(define (count-units-within units cx cy radius pred)
  (cond
    [(or (< radius 0.0) (null? units)) 0]
    [else
     (define-values (fp-grid fp-inc-bldgs?) (lookup-fp-grid units))
     (cond
       [fp-grid
        (dyn-fp-count-within fp-grid cx cy radius fp-inc-bldgs? pred)]
       [else
     (define r2 (* radius radius))
     (define idx (get-spell-xy-index units))
     (if idx
         (let ([xs (spell-xy-index-xs idx)]
               [ys (spell-xy-index-ys idx)]
               [us (spell-xy-index-us idx)]
               [n (spell-xy-index-n idx)]
               [g (spell-xy-index-grid idx)])
           (if (and g (<= radius 18.0))
               (let ([gx0 (spell-coord->cell (- cx radius))]
                     [gx1 (spell-coord->cell (+ cx radius))]
                     [gy0 (spell-coord->cell (- cy radius))]
                     [gy1 (spell-coord->cell (+ cy radius))])
                 (for*/fold ([cnt : Integer 0])
                            ([gx (in-range gx0 (+ gx1 1))]
                             [gy (in-range gy0 (+ gy1 1))])
                   (define bucket (hash-ref g (spell-grid-key gx gy) (lambda () '())))
                   (if (null? bucket)
                       cnt
                       (for/fold ([c : Integer cnt]) ([i (in-list bucket)])
                         (define dx (- cx (flvector-ref xs i)))
                         (if (<= (flabs dx) radius)
                             (let ([dy (- cy (flvector-ref ys i))])
                               (if (and (<= (flabs dy) radius)
                                        (<= (+ (* dx dx) (* dy dy)) r2)
                                        (pred (vector-ref us i)))
                                   (+ c 1)
                                   c))
                             c)))))
               (for/sum : Integer ([i (in-range n)])
                 (define dx (- cx (flvector-ref xs i)))
                 (if (<= (flabs dx) radius)
                     (let ([dy (- cy (flvector-ref ys i))])
                       (if (and (<= (flabs dy) radius)
                                (<= (+ (* dx dx) (* dy dy)) r2)
                                (pred (vector-ref us i)))
                           1
                           0))
                     0))))
         (for/sum : Integer ([u (in-list units)])
           (if (hash? u)
               (let ([dx (- cx (uh-x u))])
                 (if (<= (flabs dx) radius)
                     (let ([dy (- cy (uh-y u))])
                       (if (and (<= (flabs dy) radius)
                                (<= (+ (* dx dx) (* dy dy)) r2)
                                (pred u))
                           1
                           0))
                     0))
               0)))])]))

(: any-unit-within? (-> (Listof Any) Float Float Float (-> Any Boolean) Boolean))
(define (any-unit-within? units cx cy radius pred)
  (cond
    [(or (< radius 0.0) (null? units)) #f]
    [else
     (define-values (fp-grid fp-inc-bldgs?) (lookup-fp-grid units))
     (cond
       [fp-grid
        (dyn-fp-any-within? fp-grid cx cy radius fp-inc-bldgs? pred)]
       [else
     (define r2 (* radius radius))
     (define idx (get-spell-xy-index units))
     (if idx
         (let ([xs (spell-xy-index-xs idx)]
               [ys (spell-xy-index-ys idx)]
               [us (spell-xy-index-us idx)]
               [n (spell-xy-index-n idx)]
               [g (spell-xy-index-grid idx)])
           (if (and g (<= radius 18.0))
               (let ([gx0 (spell-coord->cell (- cx radius))]
                     [gx1 (spell-coord->cell (+ cx radius))]
                     [gy0 (spell-coord->cell (- cy radius))]
                     [gy1 (spell-coord->cell (+ cy radius))])
                 (let loop-x : Boolean ([gx : Integer gx0])
                   (if (> gx gx1)
                       #f
                       (or (let loop-y : Boolean ([gy : Integer gy0])
                             (if (> gy gy1)
                                 #f
                                 (or (let loop-b : Boolean ([rem : (Listof Integer)
                                                             (hash-ref g (spell-grid-key gx gy) (lambda () '()))])
                                       (cond
                                         [(null? rem) #f]
                                         [else
                                          (define i (car rem))
                                          (define dx (- cx (flvector-ref xs i)))
                                          (if (<= (flabs dx) radius)
                                              (let ([dy (- cy (flvector-ref ys i))])
                                                (if (and (<= (flabs dy) radius)
                                                         (<= (+ (* dx dx) (* dy dy)) r2)
                                                         (pred (vector-ref us i)))
                                                    #t
                                                    (loop-b (cdr rem))))
                                              (loop-b (cdr rem)))]))
                                     (loop-y (+ gy 1)))))
                           (loop-x (+ gx 1))))))
               (let loop : Boolean ([i : Integer 0])
                 (cond
                   [(>= i n) #f]
                   [else
                    (define dx (- cx (flvector-ref xs i)))
                    (if (<= (flabs dx) radius)
                        (let ([dy (- cy (flvector-ref ys i))])
                          (if (and (<= (flabs dy) radius)
                                   (<= (+ (* dx dx) (* dy dy)) r2)
                                   (pred (vector-ref us i)))
                              #t
                              (loop (+ i 1))))
                        (loop (+ i 1)))]))))
         (for/or : Boolean ([u (in-list units)])
           (and (hash? u)
                (let ([dx (- cx (uh-x u))])
                  (and (<= (flabs dx) radius)
                       (let ([dy (- cy (uh-y u))])
                         (and (<= (flabs dy) radius)
                              (<= (+ (* dx dx) (* dy dy)) r2)
                              (pred u))))))))])]))

(: count-within-at-most? (-> (Listof Any) Float Float Float Integer (-> Any Boolean) Boolean))
(define (count-within-at-most? units cx cy radius limit pred)
  (cond
    [(< radius 0.0) (>= limit 0)]
    [(< limit 0) #f]
    [(null? units) #t]
    [else
     (define-values (fp-grid fp-inc-bldgs?) (lookup-fp-grid units))
     (cond
       [fp-grid
        (dyn-fp-count-at-most? fp-grid cx cy radius limit fp-inc-bldgs? pred)]
       [else
     (define r2 (* radius radius))
     (define idx (get-spell-xy-index units))
     (if idx
         (let ([xs (spell-xy-index-xs idx)]
               [ys (spell-xy-index-ys idx)]
               [us (spell-xy-index-us idx)]
               [n (spell-xy-index-n idx)]
               [g (spell-xy-index-grid idx)])
           (if (and g (<= radius 18.0))
               (let ([gx0 (spell-coord->cell (- cx radius))]
                     [gx1 (spell-coord->cell (+ cx radius))]
                     [gy0 (spell-coord->cell (- cy radius))]
                     [gy1 (spell-coord->cell (+ cy radius))])
                 (let loop-x : Boolean ([gx : Integer gx0] [cnt : Integer 0])
                   (if (> gx gx1)
                       #t
                       (let ([row-c
                              (let loop-y : (Option Integer) ([gy : Integer gy0] [c : Integer cnt])
                                (cond
                                  [(> gy gy1) c]
                                  [else
                                   (define bucket (hash-ref g (spell-grid-key gx gy) (lambda () '())))
                                   (define next-c : (Option Integer)
                                     (let loop-b : (Option Integer) ([rem : (Listof Integer) bucket] [bc : Integer c])
                                       (cond
                                         [(null? rem) bc]
                                         [else
                                          (define i (car rem))
                                          (define dx (- cx (flvector-ref xs i)))
                                          (if (<= (flabs dx) radius)
                                              (let ([dy (- cy (flvector-ref ys i))])
                                                (if (and (<= (flabs dy) radius)
                                                         (<= (+ (* dx dx) (* dy dy)) r2)
                                                         (pred (vector-ref us i)))
                                                    (let ([nxt (+ bc 1)])
                                                      (if (> nxt limit) #f (loop-b (cdr rem) nxt)))
                                                    (loop-b (cdr rem) bc)))
                                              (loop-b (cdr rem) bc))])))
                                   (if next-c (loop-y (+ gy 1) next-c) #f)]))])
                         (if row-c (loop-x (+ gx 1) row-c) #f)))))
               (let loop : Boolean ([i : Integer 0] [cnt : Integer 0])
                 (cond
                   [(>= i n) #t]
                   [else
                    (define dx (- cx (flvector-ref xs i)))
                    (if (<= (flabs dx) radius)
                        (let ([dy (- cy (flvector-ref ys i))])
                          (if (and (<= (flabs dy) radius)
                                   (<= (+ (* dx dx) (* dy dy)) r2)
                                   (pred (vector-ref us i)))
                              (let ([nxt (+ cnt 1)])
                                (if (> nxt limit) #f (loop (+ i 1) nxt)))
                              (loop (+ i 1) cnt)))
                        (loop (+ i 1) cnt))]))))
         (let loop : Boolean ([rem : (Listof Any) units] [cnt : Integer 0])
           (cond
             [(null? rem) #t]
             [else
              (define u (car rem))
              (if (hash? u)
                  (let ([dx (- cx (uh-x u))])
                    (if (<= (flabs dx) radius)
                        (let ([dy (- cy (uh-y u))])
                          (if (and (<= (flabs dy) radius)
                                   (<= (+ (* dx dx) (* dy dy)) r2)
                                   (pred u))
                              (let ([nxt (+ cnt 1)])
                                (if (> nxt limit) #f (loop (cdr rem) nxt)))
                              (loop (cdr rem) cnt)))
                        (loop (cdr rem) cnt)))
                  (loop (cdr rem) cnt))])))])]))

(: count-all-allies-within (-> (Listof Any) (Listof Any) Float Float Float (-> Any Boolean) Integer))
(define (count-all-allies-within units bldgs cx cy radius pred)
  (+ (count-units-within units cx cy radius pred)
     (count-units-within bldgs cx cy radius pred)))

(: enemy-ground-range (-> Any Float))
(define (enemy-ground-range u)
  (safe-fl (hash-ref (cached-unit-combat-stats (uh-type u)) 'ground-range (lambda () 0.0)) 0.0))

(: enemy-ranged-threat? (-> Any Boolean))
(define (enemy-ranged-threat? u)
  (define st (cached-unit-combat-stats (uh-type u)))
  (define gr (safe-fl (hash-ref st 'ground-range (lambda () 0.0)) 0.0))
  (define ar (safe-fl (hash-ref st 'air-range (lambda () 0.0)) 0.0))
  (or (>= gr 2.0) (>= ar 2.0) (eq? (uh-raw-type u) 'viking-assault)))

(: uh-snapshot? (-> Any Boolean))
(define (uh-snapshot? u)
  (dyn-u-snapshot-flag u))

(: sentry-gs-combat-ally? (-> Integer (-> Any Boolean)))
(define (sentry-gs-combat-ally? self-tag)
  (lambda ([a : Any]) : Boolean
    (and (not (= (uh-tag a) self-tag))
         (unit-combat-relevant? a)
         (not (unit-attr-has-any? (uh-type a) SC2-UNIT-ATTR-STRUCTURE))
         (not (eq? (dyn-hash-ref a 'is-building (dyn-hash-ref a 'structure? #f)) #t))
         (not (memq (uh-type a) '(observer observer-siege-mode overseer overseer-siege-mode))))))

(: sentry-gs-ranged-attacker? (-> Any Boolean))
(define (sentry-gs-ranged-attacker? e)
  (and (hash? e)
       (not (uh-snapshot? e))
       (not (uh-hallucination? e))
       (let ([t (uh-type e)]
             [rt (uh-raw-type e)])
         (or (not (not (memq t '(marine marauder hydralisk stalker roach adept queen
                                 viking-assault reaper cyclone sentry ghost))))
             (eq? rt 'viking-assault)
             (and (sc2-enemy-unit-targetable? e)
                  (enemy-ranged-threat? e))))))

(: sentry-gs-high-burst-threat? (-> Any Boolean))
(define (sentry-gs-high-burst-threat? e)
  (and (hash? e)
       (not (uh-snapshot? e))
       (not (uh-hallucination? e))
       (let ([t (uh-type e)]
             [rt (uh-raw-type e)]
             [ms (uh-mode-sym e)])
         (cond
           [(eq? t 'bunker)
            (and (not (eq? rt 'bunker-empty))
                 (>= (safe-fl (dyn-hash-ref e 'build-progress 1.0) 1.0) 0.99)
                 (not (eq? (dyn-hash-ref e 'empty? #f) #t))
                 (not (eq? (dyn-hash-ref e 'manned? #t) #f)))]
           [(memq t '(photon-cannon planetary-fortress auto-turret spine-crawler))
            (>= (safe-fl (dyn-hash-ref e 'build-progress 1.0) 1.0) 0.99)]
           [else
            (and (sc2-enemy-unit-targetable? e)
                 (not (not (memq ms '(cyclone siege-tank siege-tank-sieged immortal colossus
                                      thor thor-ap battlecruiser carrier tempest liberator-ag
                                      banshee void-ray)))))]))))

(: enemy-armed-combat-threat? (-> Any Boolean))
(define (enemy-armed-combat-threat? e)
  (and (hash? e)
       (not (uh-snapshot? e))
       (not (uh-hallucination? e))
       (let ([t (uh-type e)]
             [rt (uh-raw-type e)])
         (cond
           [(eq? t 'bunker)
            (and (not (eq? rt 'bunker-empty))
                 (>= (safe-fl (dyn-hash-ref e 'build-progress 1.0) 1.0) 0.99)
                 (not (eq? (dyn-hash-ref e 'empty? #f) #t))
                 (not (eq? (dyn-hash-ref e 'manned? #t) #f)))]
           [(memq t '(photon-cannon planetary-fortress auto-turret spine-crawler missile-turret spore-crawler))
            (>= (safe-fl (dyn-hash-ref e 'build-progress 1.0) 1.0) 0.99)]
           [else
            (and (sc2-enemy-unit-targetable? e)
                 (unit-combat-relevant? e)
                 (not (unit-attr-has-any? t SC2-UNIT-ATTR-STRUCTURE))
                 (not (eq? (dyn-hash-ref e 'is-building (dyn-hash-ref e 'structure? #f)) #t))
                 (not (memq t '(observer observer-siege-mode overseer overseer-siege-mode))))]))))

(: enemy-anti-air-or-air-threat? (-> Any Boolean))
(define (enemy-anti-air-or-air-threat? u)
  (define t (uh-type u))
  (and (not (memq t '(overlord overlord-transport observer observer-siege-mode
                      overseer overseer-siege-mode scv probe drone larva egg
                      parasitic-bomb-dummy kd8-charge)))
       (or (uh-flying? u)
           (sc2-unit-can-attack-air? t))))

(define MEDIVAC-HEAL-UNDER-FIRE : Float 4.2) ; physics: existing short heal scan under AA

;; Accelerate an existing escape before a second volley or when separated
;; from the wounded troops we are moving back to. A point beyond
;; another gun is unsafe even if neither endpoint lies in its firing arc.
(: medivac-escaping-fire? (-> Any (Listof Any) (Listof Any) Boolean))
(define (medivac-escaping-fire? u allies enemies)
  (define tx (dyn-hash-ref u 'order-target-x #f))
  (define ty (dyn-hash-ref u 'order-target-y #f))
  (define (injured? [a : Any]) : Boolean
    (and (memq (uh-type a) '(marine marauder reaper ghost hellbat scv))
         (not (uh-hallucination? a))
         (< (uh-hp-ratio a) 1.0)))
  (and (memv (dyn-hash-ref u 'order-ability-id 0) '(16 3794)) ; sc2-constant: Move
       (real? tx) (real? ty)
       (let* ([x (uh-x u)] [y (uh-y u)]
              [dx (- (safe-fl tx x) x)] [dy (- (safe-fl ty y) y)]
              [len2 (+ (* dx dx) (* dy dy))])
         (and (> len2 0.0)
              (or (< (uh-hp-ratio u) 1.0)
                  (and (not (any-unit-within? allies x y MEDIVAC-HEAL-UNDER-FIRE injured?))
                       (any-unit-within? allies (+ x dx) (+ y dy) MEDIVAC-HEAL-UNDER-FIRE injured?)))
              (for/fold ([exposed? : Boolean #f] [clear? : Boolean #t]
                         #:result (and exposed? clear?))
                        ([e (in-list enemies)]
                         #:break (not clear?)
                         #:when (and (eqv? (dyn-hash-ref e 'display-type 1) 1)
                                     (not (uh-snapshot? e)) (not (uh-hallucination? e))
                                     (sc2-unit-can-attack-air? (uh-type e))
                                     (>= (safe-fl (dyn-hash-ref e 'build-progress 1.0) 1.0) 1.0)
                                     (not (eq? (dyn-hash-ref e 'powered?
                                                             (dyn-hash-ref e 'is-powered #t)) #f))))
                (define sym (uh-type e))
                (define reach (+ (safe-fl (hash-ref (cached-unit-combat-stats sym) 'air-range
                                                    (lambda () 0.0)) 0.0)
                                 (unit-collision-radius sym) (unit-collision-radius 'medivac)))
                (define ex (- (uh-x e) x))
                (define ey (- (uh-y e) y))
                (define dot (+ (* ex dx) (* ey dy)))
                (define k (max 0.0 (min 1.0 (/ dot len2))))
                (define inside? (<= (+ (* ex ex) (* ey ey)) (* reach reach)))
                (values (or exposed? inside?)
                        (if inside?
                            (and (< dot 0.0) (> (dist2 (+ x dx) (+ y dy) (uh-x e) (uh-y e)) reach))
                            (> (dist2 (* k dx) (* k dy) ex ey) reach))))))))

(: enemy-detector-within? (-> (Listof Any) (Listof Any) Float Float Float Boolean))
(define (enemy-detector-within? enemy-units enemy-bldgs cx cy radius)
  (or (any-unit-within? enemy-units cx cy radius uh-detector?)
      (any-unit-within? enemy-bldgs cx cy radius uh-detector?)))

(: safe-retreat-point (-> Float Float (Listof Any) Float Float Float (Values Float Float)))
(define (safe-retreat-point ux uy threats home-x home-y step-dist)
  (define-values (tx ty n)
    (for/fold ([sx : Float 0.0]
               [sy : Float 0.0]
               [cnt : Integer 0])
              ([e (in-list threats)]
               #:when (and (hash? e) (<= (dist2 ux uy (uh-x e) (uh-y e)) 14.0)))
      (values (+ sx (uh-x e)) (+ sy (uh-y e)) (+ cnt 1))))
  (define raw-dx
    (if (> n 0)
        (- ux (/ tx (->float n)))
        (- home-x ux)))
  (define raw-dy
    (if (> n 0)
        (- uy (/ ty (->float n)))
        (- home-y uy)))
  ;; Blend 65% away from immediate threats + 35% toward home base
  (define hdx (- home-x ux))
  (define hdy (- home-y uy))
  (define hlen (max 0.01 (flsqrt (+ (* hdx hdx) (* hdy hdy)))))
  (define rlen (max 0.01 (flsqrt (+ (* raw-dx raw-dx) (* raw-dy raw-dy)))))
  (define vx (+ (* 0.65 (/ raw-dx rlen)) (* 0.35 (/ hdx hlen))))
  (define vy (+ (* 0.65 (/ raw-dy rlen)) (* 0.35 (/ hdy hlen))))
  (define vlen (max 0.01 (flsqrt (+ (* vx vx) (* vy vy)))))
  (values (clamp-coord (+ ux (* step-dist (/ vx vlen))))
          (clamp-coord (+ uy (* step-dist (/ vy vlen))))))

(: centroid-and-velocity (-> (Listof Any) (Values Float Float Float Float Integer)))
(define (centroid-and-velocity members)
  (define-values (sx sy svx svy n)
    (for/fold ([ax : Float 0.0]
               [ay : Float 0.0]
               [avx : Float 0.0]
               [avy : Float 0.0]
               [cnt : Integer 0])
              ([u (in-list members)])
      (values (+ ax (uh-x u))
              (+ ay (uh-y u))
              (+ avx (uh-vx u))
              (+ avy (uh-vy u))
              (+ cnt 1))))
  (if (= n 0)
      (values 0.0 0.0 0.0 0.0 0)
      (let ([fn (->float n)])
        (values (/ sx fn) (/ sy fn) (/ svx fn) (/ svy fn) n))))

;; Generic cluster evaluator: returns `(values best-x best-y best-score)`.
;; Evaluates candidate cluster centered on each eligible seed unit in `seeds`
;; within `cast-range` of `(caster-x, caster-y)`, aggregating nearby enemies
;; within `aoe-radius`, applying optional velocity lead (`max-lead`), and calling
;; `score-fn : (cluster-cx cluster-cy cluster-members -> Float)`.
(struct cluster-pt ([x : Float] [y : Float] [vx : Float] [vy : Float] [u : Any]))

(: best-enemy-cluster
   (-> Float Float Float (Listof Any) Float Float (-> Float Float (Listof Any) Float)
       (Values Boolean Float Float Float)))
(define (best-enemy-cluster caster-x caster-y cast-range enemies aoe-radius max-lead score-fn)
  (cond
    [(or (< cast-range 0.0) (< aoe-radius 0.0) (null? enemies))
     (values #f 0.0 0.0 0.0)]
    [else
     (define r-outer (+ cast-range aoe-radius 1e-6))
     (define r-outer-sq (* r-outer r-outer))
     (define cast-r2 (* cast-range cast-range))
     (define aoe-r2 (* aoe-radius aoe-radius))
     (define-values (fp-grid fp-inc-bldgs?) (lookup-fp-grid enemies))
     (cond
       [(and fp-grid
             (= (fp-grid-count-within fp-grid caster-x caster-y cast-range #:include-bldgs? fp-inc-bldgs?) 0))
        (values #f 0.0 0.0 0.0)]
       [else
     (define idx (if fp-grid #f (get-spell-xy-index enemies)))
     (define-values (nearby seeds)
       (if fp-grid
           (let ([nb : (Listof cluster-pt) '()]
                 [sd : (Listof cluster-pt) '()])
             (dyn-fp-for-each-within
              fp-grid caster-x caster-y r-outer fp-inc-bldgs?
              (lambda ([e : Any] [ex : Float] [ey : Float] [d2 : Float])
                (when (sc2-enemy-unit-targetable? e)
                  (define pt (cluster-pt ex ey (uh-vx e) (uh-vy e) e))
                  (set! nb (cons pt nb))
                  (when (<= d2 cast-r2)
                    (set! sd (cons pt sd))))))
             (values nb (reverse sd)))
       (if idx
           (let ([xs (spell-xy-index-xs idx)]
                 [ys (spell-xy-index-ys idx)]
                 [us (spell-xy-index-us idx)]
                 [n (spell-xy-index-n idx)]
                 [g (spell-xy-index-grid idx)])
             (if (and g (<= r-outer 20.0))
                 (let ([gx0 (spell-coord->cell (- caster-x r-outer))]
                       [gx1 (spell-coord->cell (+ caster-x r-outer))]
                       [gy0 (spell-coord->cell (- caster-y r-outer))]
                       [gy1 (spell-coord->cell (+ caster-y r-outer))])
                   (for*/fold ([nb : (Listof cluster-pt) '()]
                               [sd : (Listof cluster-pt) '()]
                               #:result (values nb (reverse sd)))
                              ([gx (in-range gx0 (+ gx1 1))]
                               [gy (in-range gy0 (+ gy1 1))])
                     (define bucket (hash-ref g (spell-grid-key gx gy) (lambda () '())))
                     (if (null? bucket)
                         (values nb sd)
                         (for/fold ([nb2 : (Listof cluster-pt) nb]
                                    [sd2 : (Listof cluster-pt) sd])
                                   ([i (in-list bucket)])
                           (define ex (flvector-ref xs i))
                           (define dx (- caster-x ex))
                           (if (<= (flabs dx) r-outer)
                               (let* ([ey (flvector-ref ys i)]
                                      [dy (- caster-y ey)])
                                 (if (<= (flabs dy) r-outer)
                                     (let ([d2 (+ (* dx dx) (* dy dy))])
                                       (if (<= d2 r-outer-sq)
                                           (let ([e (vector-ref us i)])
                                             (if (sc2-enemy-unit-targetable? e)
                                                 (let ([pt (cluster-pt ex ey (uh-vx e) (uh-vy e) e)])
                                                   (values (cons pt nb2)
                                                           (if (and (<= (flabs dx) cast-range)
                                                                    (<= (flabs dy) cast-range)
                                                                    (<= d2 cast-r2))
                                                               (cons pt sd2)
                                                               sd2)))
                                                 (values nb2 sd2)))
                                           (values nb2 sd2)))
                                     (values nb2 sd2)))
                               (values nb2 sd2))))))
                 (for/fold ([nb : (Listof cluster-pt) '()]
                            [sd : (Listof cluster-pt) '()]
                            #:result (values nb (reverse sd)))
                           ([i (in-range n)])
                   (define ex (flvector-ref xs i))
                   (define dx (- caster-x ex))
                   (if (<= (flabs dx) r-outer)
                       (let* ([ey (flvector-ref ys i)]
                              [dy (- caster-y ey)])
                         (if (<= (flabs dy) r-outer)
                             (let ([d2 (+ (* dx dx) (* dy dy))])
                               (if (<= d2 r-outer-sq)
                                   (let ([e (vector-ref us i)])
                                     (if (sc2-enemy-unit-targetable? e)
                                         (let ([pt (cluster-pt ex ey (uh-vx e) (uh-vy e) e)])
                                           (values (cons pt nb)
                                                   (if (and (<= (flabs dx) cast-range)
                                                            (<= (flabs dy) cast-range)
                                                            (<= d2 cast-r2))
                                                       (cons pt sd)
                                                       sd)))
                                         (values nb sd)))
                                   (values nb sd)))
                             (values nb sd)))
                       (values nb sd)))))
           (for/fold ([nb : (Listof cluster-pt) '()]
                      [sd : (Listof cluster-pt) '()]
                      #:result (values nb (reverse sd)))
                     ([e (in-list enemies)]
                      #:when (hash? e))
             (define ex (uh-x e))
             (define dx (- caster-x ex))
             (if (<= (flabs dx) r-outer)
                 (let* ([ey (uh-y e)]
                        [dy (- caster-y ey)])
                   (if (<= (flabs dy) r-outer)
                       (let ([d2 (+ (* dx dx) (* dy dy))])
                         (if (and (<= d2 r-outer-sq)
                                  (sc2-enemy-unit-targetable? e))
                             (let ([pt (cluster-pt ex ey (uh-vx e) (uh-vy e) e)])
                               (values (cons pt nb)
                                       (if (and (<= (flabs dx) cast-range)
                                                (<= (flabs dy) cast-range)
                                                (<= d2 cast-r2))
                                           (cons pt sd)
                                           sd)))
                             (values nb sd)))
                       (values nb sd)))
                 (values nb sd))))))
     (if (null? seeds)
         (values #f 0.0 0.0 0.0)
         (let* ([eval-seeds
                 (if (null? (list-tail seeds (min 16 (length seeds))))
                     seeds
                     (let ([inv-step (/ 1.0 (max 0.85 (* 0.65 aoe-radius)))]
                           [seen : (HashTable Fixnum Boolean) ((inst make-hasheq Fixnum Boolean))])
                       (for/fold ([acc : (Listof cluster-pt) '()]
                                  #:result (reverse acc))
                                 ([s (in-list seeds)])
                         (define gx (fxand (fx+ 2048 (fl->exact-integer (flround (* (cluster-pt-x s) inv-step)))) #xfff))
                         (define gy (fxand (fx+ 2048 (fl->exact-integer (flround (* (cluster-pt-y s) inv-step)))) #xfff))
                         (define k (fxior (fxlshift gx 12) gy))
                         (if (hash-has-key? seen k)
                             acc
                             (begin
                               (hash-set! seen k #t)
                               (cons s acc))))))]
                ;; 4.0-tile local spatial grid over pre-filtered `nearby` (`cluster-pt`s with cached vx/vy)
                ;; eliminates O(|eval-seeds| * |nearby|) scans AND avoids re-checking `targetable?`/vx/vy!
                [nb-grid : (Option (HashTable Integer (Listof cluster-pt)))
                 (if (and (> (length nearby) 16) (<= aoe-radius 8.0))
                     (let ([ht : (HashTable Integer (Listof cluster-pt))
                               ((inst make-hasheqv Integer (Listof cluster-pt)))])
                       (for ([p (in-list nearby)])
                         (define k (spell-grid-key (spell-coord->cell (cluster-pt-x p))
                                                   (spell-coord->cell (cluster-pt-y p))))
                         (hash-set! ht k (cons p (hash-ref ht k (lambda () '())))))
                       ht)
                     #f)])
           (for/fold ([f? : Boolean #f]
                      [best-x : Float 0.0]
                      [best-y : Float 0.0]
                      [best-s : Float 0.0])
                     ([s (in-list eval-seeds)])
           (define sx (cluster-pt-x s))
           (define sy (cluster-pt-y s))
           (define-values (cluster ax ay avx avy cnt)
             (cond
               [nb-grid
                 (let ([gx0 (spell-coord->cell (- sx aoe-radius))]
                       [gx1 (spell-coord->cell (+ sx aoe-radius))]
                       [gy0 (spell-coord->cell (- sy aoe-radius))]
                       [gy1 (spell-coord->cell (+ sy aoe-radius))])
                   (for*/fold ([cl : (Listof Any) '()]
                               [sx-acc : Float 0.0]
                               [sy-acc : Float 0.0]
                               [svx-acc : Float 0.0]
                               [svy-acc : Float 0.0]
                               [n : Integer 0])
                              ([gx (in-range gx0 (+ gx1 1))]
                               [gy (in-range gy0 (+ gy1 1))])
                     (define bucket (hash-ref nb-grid (spell-grid-key gx gy) (lambda () '())))
                     (if (null? bucket)
                         (values cl sx-acc sy-acc svx-acc svy-acc n)
                         (for/fold ([cl2 : (Listof Any) cl]
                                    [sx2 : Float sx-acc]
                                    [sy2 : Float sy-acc]
                                    [svx2 : Float svx-acc]
                                    [svy2 : Float svy-acc]
                                    [n2 : Integer n])
                                   ([p (in-list bucket)])
                           (define px (cluster-pt-x p))
                           (define py (cluster-pt-y p))
                           (define dx (- sx px))
                           (define dy (- sy py))
                           (if (and (<= (abs dx) aoe-radius)
                                    (<= (abs dy) aoe-radius)
                                    (<= (+ (* dx dx) (* dy dy)) aoe-r2))
                               (values (cons (cluster-pt-u p) cl2)
                                       (+ sx2 px)
                                       (+ sy2 py)
                                       (+ svx2 (cluster-pt-vx p))
                                       (+ svy2 (cluster-pt-vy p))
                                       (+ n2 1))
                               (values cl2 sx2 sy2 svx2 svy2 n2))))))]
               [else
                 (for/fold ([cl : (Listof Any) '()]
                            [sx-acc : Float 0.0]
                            [sy-acc : Float 0.0]
                            [svx-acc : Float 0.0]
                            [svy-acc : Float 0.0]
                            [n : Integer 0])
                           ([p (in-list nearby)])
                   (define px (cluster-pt-x p))
                   (define py (cluster-pt-y p))
                   (define dx (- sx px))
                   (define dy (- sy py))
                   (if (and (<= (abs dx) aoe-radius)
                            (<= (abs dy) aoe-radius)
                            (<= (+ (* dx dx) (* dy dy)) aoe-r2))
                       (values (cons (cluster-pt-u p) cl)
                               (+ sx-acc px)
                               (+ sy-acc py)
                               (+ svx-acc (cluster-pt-vx p))
                               (+ svy-acc (cluster-pt-vy p))
                               (+ n 1))
                       (values cl sx-acc sy-acc svx-acc svy-acc n)))]))
           (cond
             [(= cnt 0) (values f? best-x best-y best-s)]
             [else
              (define fn (->float cnt))
              (define cx (/ ax fn))
              (define cy (/ ay fn))
              (define vx (/ avx fn))
              (define vy (/ avy fn))
              (define-values (lx ly)
                (if (<= max-lead 0.0)
                    (values cx cy)
                    (let ([spd2 (+ (* vx vx) (* vy vy))])
                      (if (<= spd2 0.0625)
                          (values cx cy)
                          (let* ([spd (flsqrt spd2)]
                                 [lead (min max-lead (* 0.25 spd))])
                            (values (clamp-coord (+ cx (* lead (/ vx spd))))
                                    (clamp-coord (+ cy (* lead (/ vy spd))))))))))
              (define ldx (- caster-x lx))
              (define ldy (- caster-y ly))
              (define sc (if (<= (+ (* ldx ldx) (* ldy ldy)) cast-r2)
                             (score-fn lx ly cluster)
                             0.0))
              (if (> sc best-s)
                  (values #t lx ly sc)
                  (values f? best-x best-y best-s))]))))])]))

(: effect-type (-> Any Symbol))
(define (effect-type eff)
  (safe-sym (dyn-hash-ref eff 'type 'unknown) 'unknown))

(: effect-friendly? (-> Any Boolean))
(define (effect-friendly? eff)
  (or (eq? (dyn-hash-ref eff 'friendly? #f) #t)
      (let ([al (dyn-hash-ref eff 'alliance #f)])
        (or (eqv? al 1)
            (eq? al 'self)
            (eq? al 'ally)
            (equal? al "Self")
            (equal? al "Ally")))))

(: any-effect-within? (-> (Listof Any) Symbol Float Float Float (-> Any Boolean) Boolean))
(define (any-effect-within? effects target-type cx cy radius extra-pred)
  (for/or : Boolean ([eff (in-list effects)])
    (and (hash? eff)
         (eq? (effect-type eff) target-type)
         (<= (dist2 cx cy (uh-x eff) (uh-y eff)) radius)
         (extra-pred eff))))

(: unit-inside-point-claim? (-> spell-claims Symbol Float Float Float Integer Boolean))
(define (unit-inside-point-claim? claims ab ux uy extra-rad frame)
  (for/or : Boolean ([c (in-list (spell-claims-point-claims claims))])
    (and (eq? (point-claim-ability c) ab)
         (> (point-claim-expires-frame c) frame)
         (<= (dist2 ux uy (point-claim-x c) (point-claim-y c))
             (+ (point-claim-radius c) extra-rad)))))

;; Pick highest-priority target unit within `cast-range` matching `pred` & `weight-fn`.
(: best-unit-target
   (-> Float Float Float (Listof Any) (-> Any Boolean) (-> Any Float)
       (Values Boolean Any Float)))
(define (best-unit-target cx cy cast-range candidates pred weight-fn)
  (cond
    [(or (< cast-range 0.0) (null? candidates))
     (values #f #f 0.0)]
    [else
     (define-values (fp-grid fp-inc-bldgs?) (lookup-fp-grid candidates))
     (cond
       [fp-grid
        (dyn-fp-best-unit-target fp-grid cx cy cast-range fp-inc-bldgs? pred weight-fn)]
       [else
     (define r2 (* cast-range cast-range))
     (define idx (get-spell-xy-index candidates))
     (if idx
         (let ([xs (spell-xy-index-xs idx)]
               [ys (spell-xy-index-ys idx)]
               [us (spell-xy-index-us idx)]
               [n (spell-xy-index-n idx)]
               [g (spell-xy-index-grid idx)])
           (if (and g (<= cast-range 18.0))
               (let ([gx0 (spell-coord->cell (- cx cast-range))]
                     [gx1 (spell-coord->cell (+ cx cast-range))]
                     [gy0 (spell-coord->cell (- cy cast-range))]
                     [gy1 (spell-coord->cell (+ cy cast-range))])
                 (for*/fold ([found? : Boolean #f]
                             [best-u : Any #f]
                             [best-w : Float 0.0])
                            ([gx (in-range gx0 (+ gx1 1))]
                             [gy (in-range gy0 (+ gy1 1))])
                   (define bucket (hash-ref g (spell-grid-key gx gy) (lambda () '())))
                   (if (null? bucket)
                       (values found? best-u best-w)
                       (for/fold ([f2 : Boolean found?]
                                  [bu2 : Any best-u]
                                  [bw2 : Float best-w])
                                 ([i (in-list bucket)])
                         (define dx (- cx (flvector-ref xs i)))
                         (if (<= (flabs dx) cast-range)
                             (let ([dy (- cy (flvector-ref ys i))])
                               (if (and (<= (flabs dy) cast-range)
                                        (<= (+ (* dx dx) (* dy dy)) r2))
                                   (let ([u (vector-ref us i)])
                                     (if (and (> (uh-tag u) 0) (pred u))
                                         (let ([w (weight-fn u)])
                                           (if (> w bw2)
                                               (values #t u w)
                                               (values f2 bu2 bw2)))
                                         (values f2 bu2 bw2)))
                                   (values f2 bu2 bw2)))
                             (values f2 bu2 bw2))))))
               (for/fold ([found? : Boolean #f]
                          [best-u : Any #f]
                          [best-w : Float 0.0])
                         ([i (in-range n)])
                 (define dx (- cx (flvector-ref xs i)))
                 (if (<= (flabs dx) cast-range)
                     (let ([dy (- cy (flvector-ref ys i))])
                       (if (and (<= (flabs dy) cast-range)
                                (<= (+ (* dx dx) (* dy dy)) r2))
                           (let ([u (vector-ref us i)])
                             (if (and (> (uh-tag u) 0) (pred u))
                                 (let ([w (weight-fn u)])
                                   (if (> w best-w)
                                       (values #t u w)
                                       (values found? best-u best-w)))
                                 (values found? best-u best-w)))
                           (values found? best-u best-w)))
                     (values found? best-u best-w)))))
         (for/fold ([found? : Boolean #f]
                    [best-u : Any #f]
                    [best-w : Float 0.0])
                   ([u (in-list candidates)]
                    #:when (hash? u))
           (define dx (- cx (uh-x u)))
           (if (<= (flabs dx) cast-range)
               (let ([dy (- cy (uh-y u))])
                 (if (and (<= (flabs dy) cast-range)
                          (<= (+ (* dx dx) (* dy dy)) r2)
                          (> (uh-tag u) 0)
                          (pred u))
                     (let ([w (weight-fn u)])
                       (if (> w best-w)
                           (values #t u w)
                           (values found? best-u best-w)))
                     (values found? best-u best-w)))
               (values found? best-u best-w))))])]))

;; -----------------------------------------------------------------------------
;; 6. Attribute, Size & Spell Targetability Helpers + Zerg Spellcaster Patterns
;; -----------------------------------------------------------------------------

;; W68-P0-3: Unified CG 3 Pure-Caster Rear-Standoff & Immediate Post-Cast Pullback
(define CASTER-REAR-STANDOFF-MIN-TILES : Float 3.5) ; physics: minimum 3.5t rear standoff behind frontline centroid
(define CASTER-REAR-STANDOFF-DEFAULT-TILES : Float 4.2) ; physics: 4.2t (3.5..5.0t band) ready caster rear standoff
(define CASTER-REAR-STANDOFF-SPENT-TILES : Float 5.0) ; physics: 5.0t rear standoff for cast-spent (<50e or on-cooldown) casters
(define GHOST-TARGETED-REAR-PULLBACK-TILES : Float 5.5) ; pro-data: 5.5t Ghost rear pullback when targeted or <80% HP
(define GHOST-HURT-HP-RATIO-MAX : Float 0.80) ; pro-data: <0.80 Ghost HP ratio triggers cloak / 5.5t rear pullback
(define DISRUPTOR-NOVA-LEAD-SEC : Float 1.1) ; pro-data: 1.1s lead-velocity intercept for 2.1s Purification Nova
(define DISRUPTOR-NOVA-MAX-REACH-TILES : Float 13.0) ; physics: 13.0t maximum Purification Nova travel reach

(define PURE-CASTER-STANDOFF-SYMS : (Listof Symbol)
  '(ghost high-templar infestor infestor-burrowed viper raven disruptor))

(: pure-caster-standoff-sym? (-> Symbol Boolean))
(define (pure-caster-standoff-sym? sym)
  (not (not (memq sym PURE-CASTER-STANDOFF-SYMS))))

;; True when a pure caster is cast-spent (<50e for Ghost/HT/Raven, <75e for Viper/Infestor, or on Nova cooldown).
(: caster-cast-spent? (-> Any Boolean))
(define (caster-cast-spent? u)
  (cond
    [(not (hash? u)) #f]
    [else
     (define sym (uh-type u))
     (define en (uh-energy u))
     (case sym
       [(ghost high-templar raven) (< en 50.0)] ; physics: <50.0e lacks EMP/Snipe/Storm/Feedback/Matrix/Turret
       [(viper infestor infestor-burrowed) (< en 75.0)] ; physics: <75.0e lacks Abduct/BlindingCloud/Fungal/Neural
       [(disruptor)
        (or (eq? (dyn-hash-ref u 'nova-ready? #t) #f)
            (> (safe-int (dyn-hash-ref u 'nova-cooldown 0) 0) 0))]
       [else #f])]))

;; Computes unified 3.5..5.0t rear-of-centroid standoff anchor directly away from nearest enemy combat threat.
;; Returns (values valid? anchor-x anchor-y caster-proj-along-threat-axis).
(: compute-pure-caster-rear-standoff
   (->* (Any (Listof Any) (Listof Any))
        (#:home-x Float
         #:home-y Float
         #:standoff-tiles (Option Float))
        (Values Boolean Float Float Float)))
(define (compute-pure-caster-rear-standoff caster ally-units enemy-units
                                           #:home-x [home-x SC2-DEFAULT-HOME-BASE-X]
                                           #:home-y [home-y SC2-DEFAULT-HOME-BASE-Y]
                                           #:standoff-tiles [standoff-arg #f])
  (cond
    [(not (hash? caster)) (values #f 0.0 0.0 0.0)]
    [else
     (define ctag (uh-tag caster))
     (define ux (uh-x caster))
     (define uy (uh-y caster))
     (define spent? (caster-cast-spent? caster))
     (define standoff : Float
       (if standoff-arg
           (max CASTER-REAR-STANDOFF-MIN-TILES (min 6.5 standoff-arg)) ; physics: 3.5..6.5t configurable rear caster standoff
           (if spent? CASTER-REAR-STANDOFF-SPENT-TILES CASTER-REAR-STANDOFF-DEFAULT-TILES)))
     ;; Frontline combat centroid (non-caster combat allies within 20.0t)
     (define-values (fsx fsy fcnt)
       (for/fold ([sx : Float 0.0] [sy : Float 0.0] [n : Integer 0])
                 ([a (in-list ally-units)]
                  #:when (and (hash? a)
                              (not (= (uh-tag a) ctag))
                              (not (uh-hallucination? a))
                              (unit-combat-relevant? a)
                              (not (pure-caster-standoff-sym? (uh-type a)))
                              (not (memq (uh-type a) '(medivac warp-prism warp-prism-phasing
                                                       observer observer-siege-mode
                                                       overseer overseer-siege-mode
                                                       overlord overlord-transport oracle)))
                              (<= (dist2 ux uy (uh-x a) (uh-y a)) 20.0))) ; physics: 20.0t frontline army cohesion radius
         (values (+ sx (uh-x a)) (+ sy (uh-y a)) (+ n 1))))
     (define has-front? (> fcnt 0))
     (define fcx (if has-front? (/ fsx (->float fcnt)) ux))
     (define fcy (if has-front? (/ fsy (->float fcnt)) uy))
     ;; Nearest enemy combat threat to frontline centroid (within 26.0t)
     (define-values (e-hit? ex ey ed)
       (for/fold ([hit? : Boolean #f] [bx : Float 0.0] [by : Float 0.0] [bd : Float 26.001]) ; physics: 26.0t tactical engagement horizon
                 ([e (in-list enemy-units)]
                  #:when (and (hash? e)
                              (sc2-enemy-unit-targetable? e)
                              (unit-combat-relevant? e)))
         (define d (dist2 fcx fcy (uh-x e) (uh-y e)))
         (if (< d bd)
             (values #t (uh-x e) (uh-y e) d)
             (values hit? bx by bd))))
     (cond
       [(not e-hit?) (values #f 0.0 0.0 0.0)]
       [has-front?
        (define dx (- ex fcx))
        (define dy (- ey fcy))
        (define dn (flsqrt (+ (* dx dx) (* dy dy))))
        (define-values (tux tuy)
          (if (> dn 0.05)
              (values (/ dx dn) (/ dy dn))
              (let* ([hx (- fcx home-x)]
                     [hy (- fcy home-y)]
                     [hn (max 0.05 (flsqrt (+ (* hx hx) (* hy hy))))])
                (values (/ hx hn) (/ hy hn)))))
        (define eff-standoff : Float
          (if (or spent?
                  (and (eq? (uh-type caster) 'high-templar) (< (uh-energy caster) 75.0))) ; physics: <75e HT / spent caster stays >=10.8t from closest armed enemy
              (max standoff (- 10.8 ed)) ; physics: >=10.8t clearance from armed enemy when frontline closes inside 5.8t
              standoff))
        (define ax (clamp-coord (- fcx (* eff-standoff tux))))
        (define ay (clamp-coord (- fcy (* eff-standoff tuy))))
        (define proj (+ (* (- ux fcx) tux) (* (- uy fcy) tuy)))
        (values #t ax ay proj)]
       [(and (or spent?
                 (and standoff-arg (>= standoff-arg GHOST-TARGETED-REAR-PULLBACK-TILES)))
             (<= ed 16.0)) ; physics: isolated cast-spent or targeted/<80% HP caster within 16.0t enemy threat pulls back
        (define dx (- ux ex))
        (define dy (- uy ey))
        (define dn (flsqrt (+ (* dx dx) (* dy dy))))
        (define hdx (- home-x ux))
        (define hdy (- home-y uy))
        (define hdn (max 0.05 (flsqrt (+ (* hdx hdx) (* hdy hdy)))))
        (define bx (if (> dn 0.05) (+ (* 0.70 (/ dx dn)) (* 0.30 (/ hdx hdn))) (/ hdx hdn))) ; physics: 70% away from threat + 30% homeward
        (define by (if (> dn 0.05) (+ (* 0.70 (/ dy dn)) (* 0.30 (/ hdy hdn))) (/ hdy hdn)))
        (define bn (max 0.05 (flsqrt (+ (* bx bx) (* by by)))))
        (values #t
                (clamp-coord (+ ux (* standoff (/ bx bn))))
                (clamp-coord (+ uy (* standoff (/ by bn))))
                0.0)]
       [else (values #f 0.0 0.0 0.0)])]))

;; Computes Purification Nova lead-velocity target `enemy_cluster_centroid + 1.1s * enemy_mean_velocity_vec`
;; clamped strictly within 13.0t reach of Disruptor `(ux, uy)`.
(: compute-disruptor-lead-nova-target (-> Float Float (Listof Any) (Values Float Float)))
(define (compute-disruptor-lead-nova-target ux uy ground-cl)
  (cond
    [(null? ground-cl) (values ux uy)]
    [else
     (define fn (->float (length ground-cl)))
     (define-values (sx sy svx svy)
       (for/fold ([ax : Float 0.0] [ay : Float 0.0] [avx : Float 0.0] [avy : Float 0.0])
                 ([e (in-list ground-cl)])
         (define vx0 : Float
           (if (dyn-hash-has-key? e 'vx)
               (uh-vx e)
               (safe-fl (dyn-hash-ref e 'vel-x 0.0) 0.0)))
         (define vy0 : Float
           (if (dyn-hash-has-key? e 'vy)
               (uh-vy e)
               (safe-fl (dyn-hash-ref e 'vel-y 0.0) 0.0)))
         (values (+ ax (uh-x e)) (+ ay (uh-y e)) (+ avx vx0) (+ avy vy0))))
     (define gcx (/ sx fn))
     (define gcy (/ sy fn))
     (define mvx (/ svx fn))
     (define mvy (/ svy fn))
     (define raw-lx (clamp-coord (+ gcx (* DISRUPTOR-NOVA-LEAD-SEC mvx))))
     (define raw-ly (clamp-coord (+ gcy (* DISRUPTOR-NOVA-LEAD-SEC mvy))))
     (define dx (- raw-lx ux))
     (define dy (- raw-ly uy))
     (define d (flsqrt (+ (* dx dx) (* dy dy))))
     (if (<= d DISRUPTOR-NOVA-MAX-REACH-TILES)
         (values raw-lx raw-ly)
         (let ([cl-r (- DISRUPTOR-NOVA-MAX-REACH-TILES 0.01)]) ; physics: 12.99t <= 13.0t strict Nova reach clamp
           (values (clamp-coord (+ ux (* cl-r (/ dx d))))
                   (clamp-coord (+ uy (* cl-r (/ dy d)))))))]))

(: enemy-unit-targeting-tag? (-> Any Integer Boolean))
(define (enemy-unit-targeting-tag? e target-tag)
  (and (hash? e)
       (or (= (safe-int (dyn-hash-ref e 'engaged-target-tag 0) 0) target-tag)
           (= (safe-int (dyn-hash-ref e 'engaged_target_tag 0) 0) target-tag)
           (= (safe-int (dyn-hash-ref e 'order-target-tag 0) 0) target-tag)
           (let ([ords (dyn-hash-ref e 'orders '())])
             (and (list? ords)
                  (for/or : Boolean ([o (in-list ords)])
                    (and (hash? o)
                         (or (= (safe-int (dyn-hash-ref o 'target-tag 0) 0) target-tag)
                             (= (safe-int (dyn-hash-ref o 'target_unit_tag 0) 0) target-tag)
                             (= (safe-int (dyn-hash-ref o 'target-unit-tag 0) 0) target-tag)))))))))

(: unit-attr-has-any? (-> Symbol Fixnum Boolean))
(define (unit-attr-has-any? sym mask)
  (fx> (fxand (unit-attribute-mask sym) mask) 0))

(: multi-hit-ally-attacker? (-> Any Boolean))
(define (multi-hit-ally-attacker? u)
  (and (not (uh-hallucination? u))
       (not (eq? (memq (uh-type u)
                       '(marine viking viking-fighter zealot zergling
                         hydralisk mutalisk cyclone thor thor-ap
                         battlecruiser carrier interceptor phoenix reaper
                         hellion hellbat adept marauder))
                 #f))))

(: ally-repair-target-valid? (-> Any Boolean))
(define (ally-repair-target-valid? a)
  (define sym (uh-type a))
  (define cur-hp (uh-total-hp a))
  (define max-hp (uh-max-total-hp a))
  (define is-fort? (and (memq sym '(planetary-fortress bunker missile-turret)) #t))
  (and (spell-valid-for-target-attrs? 'repair sym)
       (not (uh-hallucination? a))
       (> max-hp 0.0)
       (< cur-hp (- max-hp 0.5))
       (if is-fort?
           (and (< (uh-hp-ratio a) 0.98)
                (>= (- max-hp cur-hp) 5.0))
           (and (< (uh-hp-ratio a) 0.90)
                (>= (- max-hp cur-hp) 15.0)))))

(: scv-repair-priority (-> Symbol Float))
(define (scv-repair-priority sym)
  (cond
    [(not (spell-valid-for-target-attrs? 'repair sym)) 0.0]
    [else
     (case sym
       [(battlecruiser thor thor-ap siege-tank-sieged siege-tank) 130.0]
       [(liberator-ag liberator viking viking-fighter banshee raven cyclone medivac) 115.0]
       [(planetary-fortress bunker missile-turret) 105.0]
       [(hellbat hellion widow-mine widow-mine-burrowed) 95.0]
       [(command-center orbital-command barracks factory starport supply-depot supply-depot-lowered armory engineering-bay fusion-core) 80.0]
       [(scv) 65.0]
       [else 70.0])]))

(: queen-transfuse-priority (-> Symbol Float))
(define (queen-transfuse-priority sym)
  (if (not (spell-valid-for-target-attrs? 'transfusion sym))
      0.0
      (case sym
        [(ultralisk ultralisk-burrowed) 100.0]
        [(brood-lord) 95.0]
        [(queen queen-burrowed) 92.0]
        [(lurker lurker-burrowed lurker-mp lurker-mp-burrowed) 88.0]
        [(viper) 85.0]
        [(infestor infestor-burrowed) 82.0]
        [(ravager ravager-burrowed) 78.0]
        [(hydralisk hydralisk-burrowed) 72.0]
        [(roach roach-burrowed) 68.0]
        [(spine-crawler) 64.0]
        [(spore-crawler) 60.0]
        [(hatchery lair hive) 58.0]
        [else 0.0])))

(define ZERG-BILE-SIEGE-STATIC-SYMS : (Listof Symbol)
  '(siege-tank-sieged liberator-ag lurker-burrowed lurker-mp-burrowed
    widow-mine-burrowed planetary-fortress
    warp-prism-phasing photon-cannon bunker shield-battery
    spine-crawler spore-crawler missile-turret pylon))

(: zerg-bile-siege-or-static? (-> Any Boolean))
(define (zerg-bile-siege-or-static? e)
  (or (and (memq (uh-raw-type e) ZERG-BILE-SIEGE-STATIC-SYMS) #t)
      (and (memq (uh-type e) ZERG-BILE-SIEGE-STATIC-SYMS) #t)
      (eq? (dyn-hash-ref e 'sieged #f) #t)))

(define current-bile-allies : (Parameterof (Listof Any)) (make-parameter '()))

(define BILE-IMMOBILE-OR-BURROWED-SYMS : (Listof Symbol)
  '(siege-tank-sieged liberator-ag warp-prism-phasing
    observer-siege-mode overseer-siege-mode
    zergling-burrowed baneling-burrowed drone-burrowed
    roach-burrowed hydralisk-burrowed infestor-burrowed
    infestor-terran-burrowed queen-burrowed
    lurker-burrowed lurker-mp-burrowed
    ravager-burrowed swarm-host-burrowed swarm-host-mp-burrowed
    widow-mine-burrowed
    creep-tumor creep-tumor-burrowed creep-tumor-queen
    spine-crawler spore-crawler
    larva egg baneling-cocoon ravager-cocoon
    lurker-cocoon lurker-mp-egg overlord-cocoon transport-overlord-cocoon))

(: ally-immobile-or-burrowed? (-> Any Boolean))
(define (ally-immobile-or-burrowed? a)
  (define ut (uh-type a))
  (define uraw (uh-raw-type a))
  (or (uh-burrowed? a)
      (eq? (dyn-hash-ref a 'burrowed #f) #t)
      (eq? (dyn-hash-ref a 'is-burrowed #f) #t)
      (eq? (dyn-hash-ref a 'sieged #f) #t)
      (eq? (dyn-hash-ref a 'immobile? #f) #t)
      (eq? (dyn-hash-ref a 'is-building #f) #t)
      (and (memq ut BILE-IMMOBILE-OR-BURROWED-SYMS) #t)
      (and (memq uraw BILE-IMMOBILE-OR-BURROWED-SYMS) #t)
      (and (memq ut SC2-ALL-STRUCTURE-SYMS) #t)
      (and (memq uraw SC2-ALL-STRUCTURE-SYMS) #t)))

(: live-bile-ally? (-> Any Boolean))
(define (live-bile-ally? a)
  (and (hash? a)
       (or (> (uh-total-hp a) 0.0)
           (and (not (dyn-hash-has-key? a 'hp))
                (not (dyn-hash-has-key? a 'hull-hp))))
       (not (uh-hallucination? a))))

;; Miners need not be in the caster's squad. Check their collision discs
;; against the impact point using the full frame, including viewport adjustments.
(: bile-worker-at-risk? (-> Float Float Any (Listof Any) Boolean))
(define (bile-worker-at-risk? tx ty fp allies)
  (define radius (+ (sc2-spell-effect-radius 'corrosive-bile 0.5)
                    (unit-collision-radius 'drone)))
  (define (worker? [a : Any]) : Boolean
    (and (live-bile-ally? a) (memq (uh-type a) '(drone drone-burrowed probe scv mule)) #t))
  (if (frame-perception? fp)
      (dyn-fp-any-within? (frame-perception-ally-all-grid fp) tx ty radius #f worker?)
      (any-unit-within? allies tx ty radius worker?)))

;; Bile can land on the melee wave chasing the target. Use observed
;; commands, including allies outside the caster's selection. A single
;; scout or a nearby group fighting elsewhere should not veto the shot.
(: bile-approach-at-risk? (-> Float Float Any (Listof Any) Boolean))
(define (bile-approach-at-risk? tx ty fp allies)
  (define flight (/ (->float (sc2-spell-duration-frames 'corrosive-bile)) SC2-FASTER-FPS))
  (define splash (sc2-spell-effect-radius 'corrosive-bile))
  ;; Bound arrival by upgraded running speed. A packed group can fill
  ;; one more body width around a shared destination.
  (define ling-run (* flight 6.58)) ; physics: Metabolic Boost
  (define bane-run (* flight 4.13)) ; physics: Centrifugal Hooks
  (define radius (unit-collision-radius 'zergling))
  (define reach (+ splash radius))
  (define search (+ ling-run reach))
  (define (incoming? [a : Any]) : Boolean
    (define sym (uh-type a))
    (and (memq sym '(zergling baneling))
         (live-bile-ally? a)
         (memv (dyn-hash-ref a 'order-ability-id 0) '(16 23 3674)) ; physics: move and attack
         (let* ([tag (safe-int (dyn-hash-ref a 'order-target-id 0) 0)]
                [enemy (and (positive? tag) (frame-perception? fp) (fp-enemy-unit-by-tag fp tag))]
                [px (if enemy (uh-x enemy) (dyn-hash-ref a 'order-target-x #f))]
                [py (if enemy (uh-y enemy) (dyn-hash-ref a 'order-target-y #f))])
           (and (real? px) (real? py)
                (or (not enemy) (and (not (uh-flying? enemy))
                                     (eqv? (dyn-hash-ref enemy 'display-type 1) 1)))
                (let* ([x (uh-x a)] [y (uh-y a)]
                       [dx (- (->float px) x)] [dy (- (->float py) y)]
                       [length (flsqrt (+ (* dx dx) (* dy dy)))]
                       [run (if (eq? sym 'zergling) ling-run bane-run)]
                       [along (+ (* dx (- tx x)) (* dy (- ty y)))])
                  (and (> along 0.0)
                       (<= (dist2 x y tx ty) (+ run reach))
                       ;; Keep the landing point near the end of the
                       ;; approach, not a crossing passed long before impact.
                       (<= (dist2 (->float px) (->float py) tx ty)
                           (+ reach (* 2.0 radius) (if enemy (unit-collision-radius (uh-type enemy)) radius)))
                       (let ([t (min 1.0 (/ along (* length length)))])
                         (<= (dist2 (+ x (* t dx)) (+ y (* t dy)) tx ty)
                             (+ reach radius)))))))))
  (if (frame-perception? fp)
      (not (dyn-fp-count-at-most? (frame-perception-ally-ground-grid fp) tx ty search 1 #f incoming?))
      (>= (count-units-within allies tx ty search incoming?) 2)))

(: corrosive-bile-target-safe?
   (->* (Float Float (Listof Any))
        (#:ignore-expendable-lings? Boolean)
        Boolean))
(define (corrosive-bile-target-safe? tx ty allies #:ignore-expendable-lings? [ignore-lings? #f])
  (define ctx (current-spell-fp-ctx))
  (cond
    [(bile-worker-at-risk? tx ty (and ctx (spell-fp-ctx-fp ctx)) allies) #f]
    [(bile-approach-at-risk? tx ty (and ctx (spell-fp-ctx-fp ctx)) allies) #f]
    [(null? allies) #t]
    [else
     (let loop ([rem : (Listof Any) allies]
                [ground-cnt : Integer 0])
       (cond
         [(null? rem) #t]
         [else
          (define a (car rem))
          (cond
            [(not (live-bile-ally? a))
             (loop (cdr rem) ground-cnt)]
            [(> (dist2 tx ty (uh-x a) (uh-y a)) CORROSIVE-BILE-FF-CHECK-RADIUS)
             (loop (cdr rem) ground-cnt)]
            [(ally-immobile-or-burrowed? a)
             #f]
            [(and ignore-lings? (eq? (uh-type a) 'zergling))
             (loop (cdr rem) ground-cnt)]
            [(not (uh-flying? a))
             (define next-cnt (+ ground-cnt 1))
             (if (>= next-cnt 2)
                 #f
                 (loop (cdr rem) next-cnt))]
            [else
             (loop (cdr rem) ground-cnt)])]))]))

(: bile-high-value-enemy? (-> Any Boolean))
(define (bile-high-value-enemy? e)
  (and (hash? e)
       (sc2-enemy-unit-targetable? e)
       (not (memq (uh-type e)
                  '(zergling larva egg cocoon baneling-cocoon ravager-cocoon
                    lurker-cocoon lurker-mp-egg overlord-cocoon transport-overlord-cocoon
                    broodling locust locust-flying interceptor
                    changeling changeling-zealot changeling-zergling
                    changeling-zergling-wings changeling-marine changeling-marine-shield
                    drone probe scv)))
       (>= (uh-total-hp e) 45.0)))

(: count-high-value-enemies-in (-> (Listof Any) Integer))
(define (count-high-value-enemies-in units)
  (for/sum : Integer ([e (in-list units)])
    (if (bile-high-value-enemy? e) 1 0)))

(: bile-single-high-hp-ground-target? (-> Any Boolean))
(define (bile-single-high-hp-ground-target? e)
  (and (hash? e)
       (not (uh-flying? e))
       (sc2-enemy-unit-targetable? e)
       (let ([t (uh-type e)])
         (and (not (memq t SC2-ALL-STRUCTURE-SYMS))
              (not (memq t '(drone probe scv larva egg cocoon
                             baneling-cocoon ravager-cocoon lurker-cocoon lurker-mp-egg
                             overlord-cocoon transport-overlord-cocoon
                             broodling locust changeling changeling-zealot
                             changeling-zergling changeling-zergling-wings
                             changeling-marine changeling-marine-shield)))))
       (>= (uh-total-hp e) 120.0)))

(: count-active-bile-claims-near (-> spell-claims Float Float Integer Integer))
(define (count-active-bile-claims-near claims bx by current-frame)
  (for/sum : Integer ([c (in-list (spell-claims-point-claims claims))])
    (if (and (eq? (point-claim-ability c) 'corrosive-bile)
             (> (point-claim-expires-frame c) current-frame)
             (<= (dist2 bx by (point-claim-x c) (point-claim-y c)) 1.6))
        1
        0)))

(: ravager-try-bile-point!
   (->* (spell-claims Integer Float Float Float Float Float Boolean Integer Symbol)
        (#:allies (Listof Any) #:ignore-expendable-lings? Boolean #:max-volley Integer)
        (Option spell-directive)))
(define (ravager-try-bile-point! claims r-tag rx ry bx by cluster-hp force-field? current-frame pattern
                               #:allies [allies (current-bile-allies)]
                               #:ignore-expendable-lings? [ignore-lings? #f]
                               #:max-volley [max-volley 3])
  (define eff-cap (max 1 max-volley))
  (define max-biles : Integer
    (if force-field?
        1
        (min eff-cap (max 1 (safe-ceil-div (max 60.0 cluster-hp) 60.0)))))
  (define existing-near (count-active-bile-claims-near claims bx by current-frame))
  (cond
    [(or (>= existing-near max-biles)
         (not (corrosive-bile-target-safe? bx by allies #:ignore-expendable-lings? ignore-lings?)))
     #f]
    [else
     (define d-off CORROSIVE-BILE-STAGGER-OFFSET)
     (define offsets : (Listof (Pairof Float Float))
       (list (cons 0.0 0.0)
             (cons d-off 0.0)
             (cons (- d-off) 0.0)
             (cons 0.0 d-off)
             (cons 0.0 (- d-off))
             (cons (* 0.707 d-off) (* 0.707 d-off))
             (cons (* -0.707 d-off) (* 0.707 d-off))
             (cons (* 0.707 d-off) (* -0.707 d-off))
             (cons (* -0.707 d-off) (* -0.707 d-off))))
     (define bile-rng (sc2-spell-cast-range 'corrosive-bile 9.0))
     (define bile-claim-r (sc2-spell-claim-radius 'corrosive-bile CORROSIVE-BILE-CLAIM-RADIUS))
     (define bile-ttl (sc2-spell-claim-ttl 'corrosive-bile CORROSIVE-BILE-CLAIM-TTL))
     (define bile-cd (sc2-spell-cooldown-frames 'corrosive-bile CORROSIVE-BILE-COOLDOWN-FRAMES))
     (for/or : (Option spell-directive) ([off (in-list offsets)])
       (define cx (clamp-coord (+ bx (car off))))
       (define cy (clamp-coord (+ by (cdr off))))
       (and (<= (dist2 rx ry cx cy) bile-rng)
            (corrosive-bile-target-safe? cx cy allies #:ignore-expendable-lings? ignore-lings?)
            (spell-claim-point?! claims 'corrosive-bile cx cy
                                 bile-claim-r
                                 current-frame
                                 bile-ttl)
            (begin
              (hash-set! (spell-claims-ravager-bile-ready-frame claims)
                         r-tag
                         (+ current-frame bile-cd))
              (spell-directive r-tag 'ravager 'corrosive-bile 'point 0 cx cy pattern))))]))

(: infestor-neural-weight (-> Symbol Float))
(define (infestor-neural-weight sym)
  ;; Strictly requires not 'frenzied (rejects Ultralisk) and not 'heroic/'structure (rejects Mothership)
  (if (not (spell-valid-for-target-attrs? 'neural-parasite sym))
      0.0
      (case sym
        [(carrier) 130.0] ; governor-param: high-value capital Neural Parasite target weights
        [(battlecruiser) 125.0]
        [(tempest) 118.0]
        [(thor thor-ap) 115.0]
        [(colossus) 112.0]
        [(siege-tank-sieged siege-tank) 108.0]
        [(archon) 105.0]
        [(immortal) 104.0]
        [(brood-lord broodlord) 103.0]
        [(lurker-burrowed lurker-mp-burrowed lurker lurker-mp) 102.0]
        [(liberator-ag liberator) 96.0]
        [(void-ray) 92.0]
        [(disruptor) 90.0]
        [(high-templar ghost viper) 88.0]
        [else 0.0])))

(: enemy-fungal-value-weight (-> Symbol Float))
(define (enemy-fungal-value-weight sym)
  (define base
    (case sym
      [(mutalisk phoenix) 1.6]
      [(immortal warp-prism warp-prism-phasing void-ray marauder) 1.5]
      [(stalker blink-stalker adept hellion reaper) 1.45]
      [(marine zergling baneling medivac viking viking-fighter banshee) 1.3]
      [(high-templar ghost oracle hydralisk dark-templar) 1.25]
      [else 1.0]))
  (define attr-boost
    (+ 1.0
       (if (unit-attr-has-any? sym SC2-UNIT-ATTR-LIGHT) 0.25 0.0)
       (if (unit-attr-has-any? sym SC2-UNIT-ATTR-BIOLOGICAL) 0.15 0.0)))
  (define pack (aoe-radius-packing-multiplier (unit-collision-radius sym) 2.25))
  (* base attr-boost pack))

(: enemy-air-capital-or-ranged? (-> Any Boolean))
(define (enemy-air-capital-or-ranged? e)
  (and (uh-flying? e)
       (not (memq (uh-type e)
                  '(overlord overlord-transport observer observer-siege-mode
                    overseer overseer-siege-mode parasitic-bomb-dummy
                    interceptor medivac warp-prism warp-prism-phasing)))
       (sc2-enemy-unit-targetable? e)))

(: shroud-center
   (-> (Listof Any) (Listof Any) Float Float Float Float spell-claims Float Integer
       (Values Boolean Float Float)))
(define (shroud-center allies enemies ux uy reach radius claims claim-r frame)
  (define (ground? [a : Any])
    (and (not (uh-flying? a)) (unit-combat-relevant? a)))
  ;; Find a cluster which needs protection now.
  (define-values (found? x y count)
    (for/fold ([ok? : Boolean #f] [bx : Float 0.0] [by : Float 0.0] [most : Integer 2])
              ([a (in-list allies)]
               #:when (and (hash? a) (ground? a) (<= (dist2 ux uy (uh-x a) (uh-y a)) reach)))
      (define ax (uh-x a))
      (define ay (uh-y a))
      (define n (count-units-within allies ax ay radius ground?))
      (if (and (> n most)
               (not (spell-point-claimed? claims 'microbial-shroud ax ay claim-r frame)))
          (values #t ax ay n)
          (values ok? bx by most))))
  ;; Split the distance between the current formation and the first
  ;; firing position. Do not walk the caster forward or uncover most
  ;; of the formation to reach it.
  (cond
    [(not found?) (values #f x y)]
    [else
     (define (proximity [u : Any]) (/ 1.0 (+ 1.0 (dist2 x y (uh-x u) (uh-y u)))))
     (define-values (armed? gun _gun-score)
       (best-unit-target x y radius allies
                         (lambda ([a : Any]) (and (ground? a) (sc2-unit-can-attack-air? (uh-type a))))
                         proximity))
     (define-values (threat? ship _ship-score)
       (best-unit-target x y 16.0 enemies enemy-air-capital-or-ranged? proximity))
     (cond
       [(and armed? threat?)
        (define sym (uh-type gun))
        (define range (+ (safe-fl (hash-ref (cached-unit-combat-stats sym) 'air-range (lambda () 0.0)) 0.0)
                         (unit-collision-radius sym) (unit-collision-radius (uh-type ship))))
        (define d (dist2 x y (uh-x ship) (uh-y ship)))
        (define step (if (> d range) (/ (min radius (- d range)) (* 2.0 d)) 0.0))
        (define px (+ x (* step (- (uh-x ship) x))))
        (define py (+ y (* step (- (uh-y ship) y))))
        (if (and (> step 0.0) (<= (dist2 ux uy px py) reach)
                 (not (spell-point-claimed? claims 'microbial-shroud px py claim-r frame))
                 (> (* 2 (count-units-within allies px py radius ground?)) count))
            (values #t px py)
            (values #t x y))]
       [else (values #t x y)])]))

;; Loop 79 A3: Leaf-pure binary Anti-Carrier commitment helper matching `arena-minimax.rkt`
;; (`evaluate-carrier-engagement-mode`), gating Psi Storm / Parasitic Bomb / Fungal Growth
;; on dense Interceptor clouds (`>= 4`) strictly to `'interceptor-burn` mode!
(: spellcaster-carrier-engagement-mode (-> (Listof Any) (Listof Any) Symbol))
(define (spellcaster-carrier-engagement-mode ally-units enemy-units)
  (define-values (live-carriers live-interceptors)
    (for/fold ([cc : Integer 0] [ic : Integer 0])
              ([e (in-list enemy-units)]
               #:when (and (hash? e) (sc2-enemy-unit-targetable? e)))
      (define sym (uh-type e))
      (cond
        [(eq? sym 'carrier) (values (add1 cc) ic)]
        [(eq? sym 'interceptor) (values cc (add1 ic))]
        [else (values cc ic)])))
  (cond
    [(and (= live-carriers 0) (< live-interceptors 4))
     'none]
    [else
     (define-values (burst-sc burn-sc)
       (for/fold ([bst : Float 0.0] [brn : Float 0.0])
                 ([a (in-list ally-units)]
                  #:when (and (hash? a) (not (uh-hallucination? a)) (> (uh-total-hp a) 0.0)))
         (define raw (uh-raw-type a))
         (define sym (uh-type a))
         (cond
           [(eq? raw 'thor-ap) (values (+ bst (/ 1.0 3.0)) brn)]
           [(eq? raw 'thor)    (values bst (+ brn (/ 1.0 3.0)))]
           [(eq? sym 'corruptor) (values (+ bst (/ 1.0 8.0)) brn)]
           [(memq raw '(viking-fighter viking)) (values (+ bst (/ 1.0 8.0)) brn)]
           [(eq? sym 'tempest) (values (+ bst (/ 1.0 4.0)) brn)]
           [(memq sym '(void-ray voidray)) (values (+ bst (/ 1.0 5.0)) brn)]
           [(eq? sym 'stalker) (values (+ bst (/ 1.0 16.0)) brn)]
           [(eq? sym 'battlecruiser) (values (+ bst (/ 1.0 3.0)) brn)]
           [(eq? sym 'marine) (values bst (+ brn (/ 1.0 12.0)))]
           [(eq? sym 'hydralisk) (values bst (+ brn (/ 1.0 10.0)))]
           [(eq? sym 'archon) (values bst (+ brn (/ 1.0 3.0)))]
           [(eq? sym 'high-templar) (values bst (+ brn (/ 1.0 2.0)))]
           [(eq? sym 'viper) (values bst (+ brn (/ 1.0 1.5)))]
           [(eq? sym 'infestor) (values bst (+ brn (/ 1.0 2.0)))]
           [(memq raw '(liberator liberator-ag)) (values bst (+ brn (/ 1.0 3.0)))]
           [else (values bst brn)])))
     (cond
       [(and (> live-carriers 0)
             (or (>= burst-sc 0.85)
                 (<= live-interceptors (* 2 live-carriers))
                 (< burn-sc 0.75)))
        'carrier-snipe]
       [(and (>= live-interceptors 4)
             (>= burn-sc 0.75))
        'interceptor-burn]
       [else
        'carrier-snipe])]))

(: viper-abduct-weight (-> Symbol Float))
(define (viper-abduct-weight sym)
  ;; Strictly requires not 'frenzied, not 'heroic (SC2 5.0.14 Mothership is Heroic -> immune to Abduct),
  ;; and 'armored or 'massive.
  (if (not (and (spell-valid-for-target-attrs? 'abduct sym)
                (not (unit-attr-has-any? sym SC2-UNIT-ATTR-HEROIC))
                (unit-attr-has-any? sym (fxior SC2-UNIT-ATTR-ARMORED SC2-UNIT-ATTR-MASSIVE))))
      0.0
      (case sym
        [(siege-tank-sieged) 130.0]
        [(colossus) 125.0]
        [(thor thor-ap) 120.0]
        [(tempest) 115.0]
        [(carrier) 112.0]
        [(battlecruiser) 110.0]
        [(lurker-burrowed lurker-mp-burrowed lurker lurker-mp) 106.0]
        [(liberator-ag liberator) 102.0]
        [(immortal) 108.0]
        [(viper) 95.0]
        [(siege-tank) 90.0]
        [(archon brood-lord broodlord disruptor void-ray voidray) 88.0]
        [else 0.0])))

(: viper-ranged-ground? (-> Any Boolean))
(define (viper-ranged-ground? e)
  (and (not (uh-flying? e))
       (>= (enemy-ground-range e) 2.0)
       (sc2-enemy-unit-targetable? e)))

(: zerg-structure-max-hp (-> Any Float))
(define (zerg-structure-max-hp b)
  (define raw-max
    (max (safe-fl (dyn-hash-ref b 'max-hp 0.0) 0.0)
         (max (safe-fl (dyn-hash-ref b 'max-health 0.0) 0.0)
              (safe-fl (dyn-hash-ref b 'health-max 0.0) 0.0))))
  (if (> raw-max 0.0)
      (max raw-max (uh-total-hp b))
      (case (uh-type b)
        [(hatchery) 1500.0] ; sc2-constant: LotV Zerg structure max HP
        [(lair) 1800.0]
        [(hive) 2500.0]
        [(spawning-pool greater-spire) 1000.0]
        [(roach-warren baneling-nest hydralisk-den infestation-pit lurker-den lurker-den-mp spire ultralisk-cavern nydus-network) 850.0]
        [(evolution-chamber) 750.0]
        [(extractor extractor-rich) 500.0]
        [(spore-crawler) 400.0]
        [else (max 1.0 (uh-max-total-hp b))])))

(: zerg-consume-structure-weight (-> Any Float))
(define (zerg-consume-structure-weight b)
  (define t (uh-type b))
  (define hp (uh-total-hp b))
  (define mhp (max 1.0 (zerg-structure-max-hp b)))
  (define prog (safe-fl (dyn-hash-ref b 'build-progress (dyn-hash-ref b 'progress 1.0)) 1.0))
  (cond
    [(or (< prog 0.999)
         (<= hp 350.0) ; physics: >350.0 HP healthy Zerg Consume floor (200 HP drain leaves >150 HP)
         (< (/ hp mhp) 0.60)) ; governor-param: >=0.60 HP ratio prevents starving damaged Zerg structures
     0.0]
    [(memq t '(creep-tumor creep-tumor-burrowed creep-tumor-queen
               larva egg cocoon
               spine-crawler-uprooted spore-crawler-uprooted nydus-worm nydus-canal))
     0.0]
    [(memq t '(hatchery lair hive evolution-chamber extractor extractor-rich spawning-pool roach-warren))
     (+ 135.0 (* 0.04 hp))]
    [(memq t '(baneling-nest hydralisk-den infestation-pit lurker-den lurker-den-mp
               spire greater-spire ultralisk-cavern nydus-network))
     (+ 75.0 (* 0.03 hp))]
    [(and (memq t '(spine-crawler spore-crawler))
          (> hp 350.0)) ; physics: healthy >350 HP Spore Crawler (400 max HP) safe fallback Consume target
     (+ 55.0 (* 0.02 hp))]
    [else 0.0]))

(: zerg-consume-structure-max-casters (-> Any Positive-Integer))
(define (zerg-consume-structure-max-casters b)
  (define hp (uh-total-hp b))
  (define mhp (max 1.0 (zerg-structure-max-hp b)))
  (define safe-floor (max 350.0 (* 0.60 mhp))) ; physics: preserve >350 HP and >=60% max HP after Consume drain
  (define extra (max 0 (exact-floor (/ (max 0.0 (- hp safe-floor)) 200.0)))) ; physics: 200.0 HP max drain per Viper Consume
  (define tot (+ 1 extra))
  (if (> tot 0) tot 1))

(define ZERG-CASTER-SYMS : (Listof Symbol)
  '(queen ravager infestor infestor-burrowed viper corruptor
    overseer overseer-siege-mode swarm-host swarm-host-mp
    lurker lurker-mp lurker-burrowed lurker-mp-burrowed))

(define TERRAN-CASTER-SYMS : (Listof Symbol)
  '(ghost raven battlecruiser medivac cyclone scv))

(define PROTOSS-CASTER-SYMS : (Listof Symbol)
  '(sentry high-templar oracle phoenix disruptor))

(: zerg-upgrade-ready? (-> (Listof Any) Symbol Boolean Boolean))
(define (zerg-upgrade-ready? upgrades target-sym fallback-flag)
  (if (null? upgrades)
      fallback-flag
      (or fallback-flag
          (for/or : Boolean ([up (in-list upgrades)])
            (or (eq? (safe-sym up 'unknown) target-sym)
                (and (eq? target-sym 'neural-parasite)
                     (or (eqv? up 101) ; sc2-constant: NeuralParasite upgrade ID 101
                         (eqv? up 1455) ; sc2-constant: ResearchNeuralParasite ability ID 1455
                         (eq? (safe-sym up 'unknown) 'research-neural-parasite)
                         (eq? (safe-sym up 'unknown) 'neural))))))))

(: lurker-seismic-spines-researched? (-> (Listof Any) Boolean))
(define (lurker-seismic-spines-researched? upgrades)
  (for/or : Boolean ([up (in-list upgrades)])
    (or (eqv? up 292)
        (let ([s (safe-sym up 'unknown)])
          (and (memq s '(seismic-spines lurker-range)) #t)))))

(: protoss-pylon-powers-defense-or-artosis? (-> Float Float Integer (Listof Any) Boolean))
(define (protoss-pylon-powers-defense-or-artosis? px py ptag all-enemies)
  (define other-pylon-near?
    (any-unit-within?
     all-enemies px py 6.5 ; physics: 6.5t Protoss Pylon power matrix radius
     (lambda ([o : Any])
       (and (not (= (uh-tag o) ptag))
            (eq? (uh-mode-sym o) 'pylon)))))
  (and (not other-pylon-near?)
       (or (any-unit-within?
            all-enemies px py 6.5 ; physics: 6.5t Pylon power radius on static defense
            (lambda ([o : Any])
              (and (memq (uh-mode-sym o) '(photon-cannon shield-battery)) #t)))
           (>= (count-units-within
                all-enemies px py 6.5 ; physics: 6.5t Pylon power radius on production/tech
                (lambda ([o : Any])
                  (and (memq (uh-mode-sym o)
                             '(gateway warp-gate robotics-facility stargate
                               cybernetics-core twilight-council forge
                               templar-archive dark-shrine robotics-bay fleet-beacon))
                       #t)))
               2))))

(: run-zerg-spellcaster-micro
   (->* ((Listof Any) (Listof Any) (Listof Any) spell-claims Integer
         (Listof Any) (Listof Any) (Listof Any) Float Float Float Float
         (Listof Integer) (Listof Integer))
        ((Listof Any) Boolean Boolean Float Symbol #:perception Any)
        (Listof spell-directive)))
(define (run-zerg-spellcaster-micro
         caster-units ally-units enemy-units
         claims current-frame ally-buildings enemy-buildings effects
         home-x home-y enemy-base-x enemy-base-y
         inject-queen-tags exclude-tags
         [researched-upgrades '()]
         [neural-parasite-researched? #t]
         [microbial-shroud-ok? #t]
         [microbial-shroud-energy 75.0]
         [carrier-mode-arg 'auto]
         #:perception [fp #f])
  (define all-enemies (if (null? enemy-buildings) enemy-units (append enemy-units enemy-buildings)))
  (define all-allies (if (null? ally-buildings) ally-units (append ally-units ally-buildings)))
  ;; W8-TAC-2: Gate Infestor Neural Parasite (249) on 'neural-parasite upgrade
  (define neural-ok? (zerg-upgrade-ready? researched-upgrades 'neural-parasite neural-parasite-researched?))
  ;; The canonical number can belong to a different ability in the live game.
  (define shroud-id (unbox SC2-LIVE-SHROUD-ID))
  (define eff-microbial-shroud-ok?
    (and microbial-shroud-ok? shroud-id (live-ability-explicitly-present? shroud-id)))
  (define eff-carrier-mode : Symbol
    (if (eq? carrier-mode-arg 'auto)
        (spellcaster-carrier-engagement-mode ally-units enemy-units)
        carrier-mode-arg))
  (define interceptor-burn-mode? : Boolean (eq? eff-carrier-mode 'interceptor-burn))

  (define-values (dirs-rev _)
    (parameterize ([current-bile-allies all-allies]
                   [current-spell-fp-ctx
                    (if (frame-perception? fp)
                        (spell-fp-ctx fp ally-units enemy-units all-enemies all-allies)
                        (current-spell-fp-ctx))]
                   [current-spell-xy-table
                    (or (current-spell-xy-table) ((inst make-hasheq Any spell-xy-index)))])
      (for/fold ([acc : (Listof spell-directive) '()]
                 [used-tags : (Listof Integer) exclude-tags])
                ([u (in-list caster-units)])
      (define tag (if (hash? u) (uh-tag u) 0))
      (define sym (if (hash? u) (uh-type u) 'unknown))
      (cond
        [(or (<= tag 0) (memv tag used-tags) (uh-hallucination? u))
         (values acc used-tags)]
        [else
         (define ux (uh-x u))
         (define uy (uh-y u))
         (define en (uh-energy u))
         (define dir : (Option spell-directive)
           (case sym
             ;; --- QUEEN ---
             [(queen)
              ;; Use the same injury test for picking a priority target and
              ;; reserving energy for one just outside immediate cast range.
              (define (needs-transfusion? [a : Any]) : Boolean
                (and (not (= (uh-tag a) tag))
                     (not (uh-hallucination? a))
                     (> (queen-transfuse-priority (uh-type a)) 0.0)
                     (>= (uh-missing-hp a)
                         (if (memq (uh-type a) '(hydralisk hydralisk-burrowed)) 35.0 50.0))
                     (< (uh-hp-ratio a) 0.72)
                     (< (spell-unit-claim-count claims 'transfusion (uh-tag a) current-frame)
                        (unit-claim-effective-cap 'transfusion 0.0 (uh-missing-hp a) #f #t))))
              (define (attacker? [e : Any]) : Boolean
                (and (sc2-enemy-unit-targetable? e)
                     (not (uh-hallucination? e))
                     (sc2-unit-can-attack-ground? (uh-type e))))
              (define transfuse-d : (Option spell-directive)
                (and (>= en SC2-QUEEN-TRANSFUSION-ENERGY)
                     (or
                      (let-values ([(ok? tgt _w)
                                    (best-unit-target
                                     ux uy (if (>= current-frame 5376) 13.5 9.5) all-allies
                                     needs-transfusion?
                                     (lambda ([a : Any])
                                       (- (+ (queen-transfuse-priority (uh-type a))
                                             (* 30.0 (- 1.0 (uh-hp-ratio a)))
                                             (min 40.0 (* 0.25 (uh-missing-hp a))))
                                          (* 25.0 (->float (spell-unit-claim-count claims 'transfusion (uh-tag a) current-frame))))))])
                        (and ok?
                             (let ([ttag (uh-tag tgt)])
                               (and (spell-claim-unit?!
                                     claims 'transfusion ttag current-frame UNIT-SPELL-CLAIM-TTL
                                     #:caster-tag tag #:missing-hp (uh-missing-hp tgt))
                                    (spell-directive tag 'queen 'transfusion 'unit ttag
                                                     (uh-x tgt) (uh-y tgt) 'queen-transfuse)))))
                      ;; A healthy Hatchery should not prevent an emergency
                      ;; heal on a wounded defender during a local rush.
                      (and (>= (count-units-within enemy-units ux uy 8.0 attacker?) 4) ; physics: existing rush threshold
                           (not (any-unit-within? all-allies ux uy 14.0 needs-transfusion?))
                           (let-values ([(ok? tgt _w)
                                         (best-unit-target
                                          ux uy 7.0 ally-units
                                          (lambda ([a : Any])
                                            (and (not (= (uh-tag a) tag))
                                                 (memq (uh-type a) '(zergling drone baneling))
                                                 (>= (uh-missing-hp a) 15.0)
                                                 (< (uh-hp-ratio a) 0.58)
                                                 (= (spell-unit-claim-count claims 'transfusion (uh-tag a) current-frame) 0)))
                                          (lambda ([a : Any])
                                            (+ (if (eq? (uh-type a) 'zergling) 40.0 25.0)
                                               (* 40.0 (- 1.0 (uh-hp-ratio a))))))])
                             (and ok?
                                  (let ([ttag (uh-tag tgt)])
                                    (and (spell-claim-unit?!
                                          claims 'transfusion ttag current-frame UNIT-SPELL-CLAIM-TTL
                                          #:caster-tag tag #:missing-hp (uh-missing-hp tgt))
                                         (spell-directive tag 'queen 'transfusion 'unit ttag
                                                          (uh-x tgt) (uh-y tgt) 'queen-transfuse)))))))))
              ;; Keep the Queen fighting while a local attacker can interrupt
              ;; the walk to inject. Other Queens can still service their bases.
              (define in-combat?
                (if (frame-perception? fp)
                    (fp-active-enemy-combat-within? fp ux uy 10.0) ; physics: macro Queen combat radius
                    (any-unit-within? enemy-units ux uy 10.0 attacker?)))
              (or transfuse-d
                  ;; W52-P0-2: Unified LotV Queen Inject (uninjected >= 25e AND stacked <= 2 at >= 50e)
                  ;; + strict Creep Tumor energy protection whenever any ready Hatchery <= 24t is
                  ;; uninjected or has < 2 queued inject stacks!
                  (let* ([ready-zerg-hatch? : (-> Any Boolean)
                          (lambda ([b : Any]) : Boolean
                            (and (not (not (memq (uh-type b) '(hatchery lair hive))))
                                 (>= (safe-fl (dyn-hash-ref b 'build-progress (dyn-hash-ref b 'progress 1.0)) 1.0) 0.999)))]
                         [hatch-injected? : (-> Any Boolean)
                          (lambda ([b : Any]) : Boolean
                            (or (uh-has-buff? b 'queen-spawn-larva-timer)
                                (uh-has-buff? b 'inject-larva)
                                (uh-has-buff? b 'queen-spawn-larva)
                                (> (safe-fl (dyn-hash-ref b 'queen-spawn-larva-timer 0.0) 0.0) 0.0)))]
                         [hatch-larva-cnt : (-> Any Integer)
                          (lambda ([b : Any]) : Integer
                            (define exp-l (safe-int (dyn-hash-ref b 'larva-count -1) -1))
                            (if (>= exp-l 0)
                                exp-l
                                (count-units-within ally-units (uh-x b) (uh-y b) 8.0 ; physics: 8.0t Hatchery larva ring
                                                    (lambda ([a : Any]) (eq? (uh-type a) 'larva)))))]
                         [hatch-stack-cnt : (-> Any Integer)
                          (lambda ([b : Any]) : Integer
                            (define base-st
                              (max (if (hatch-injected? b) 1 0) ; physics: active buff = >=1 queued inject
                                   (safe-int (dyn-hash-ref b 'inject-stack-count 0) 0)))
                            (+ base-st (spell-unit-claim-count claims 'inject-larva (uh-tag b) current-frame)))]
                         [pinned-inject-queen? : Boolean
                          (or (and (memv tag inject-queen-tags) #t)
                              (any-unit-within? ally-buildings ux uy 14.0 ready-zerg-hatch?))] ; physics: <=14.0t home Hatchery inject Queen tether
                         [any-nearby-hatch-needs-inject-or-stack? : Boolean
                          (any-unit-within?
                           ally-buildings ux uy 24.0 ; physics: <=24.0t cross-base inject protection horizon
                           (lambda ([b : Any])
                             (and (ready-zerg-hatch? b)
                                  (< (hatch-larva-cnt b) 19) ; sc2-constant: LotV 19-larva per Hatchery cap
                                  (< (hatch-stack-cnt b) 2))))] ; sc2-constant: LotV <=2 queued inject stacks
                         [already-injecting? : Boolean
                          (dyn-u-has-order-ability? u 251)] ; physics: 251 = EFFECT_INJECTLARVA
                         [any-queen-enroute-to-hatch? : (-> Integer Boolean)
                          (lambda ([htag : Integer]) : Boolean
                            (for/or : Boolean ([a (in-list ally-units)])
                              (and (eq? (uh-type a) 'queen)
                                   (dyn-u-has-order-ability? a 251) ; physics: 251 = EFFECT_INJECTLARVA
                                   (let ([tid0 (safe-int (dyn-hash-ref a 'order-target-id
                                                                       (dyn-hash-ref a 'order-target-tag 0))
                                                         0)])
                                     (= tid0 htag)))))]
                         [inject-walk-ttl : (-> Any Integer)
                          (lambda ([th : Any]) : Integer
                            (define d (dist2 ux uy (uh-x th) (uh-y th)))
                            (min 168 (max 48 (+ (exact-ceiling (/ d 0.14)) 32))))]) ; physics: 0.14t/f creep Queen speed + 32f cast margin, clamped [48f, 168f]
                    (or
                     ;; 2a. Priority Uninjected Ready Hatchery (`>= 25.0e`, `<= 24.0t`, `< 19` larvae)
                     (and (not in-combat?) (not already-injecting?)
                          (>= en 25.0) ; sc2-constant: 25.0e Inject Larva cost
                          (let-values ([(ok? th _w)
                                        (best-unit-target
                                         ux uy 24.0 ally-buildings ; physics: <=24.0t assist inject reach
                                         (lambda ([b : Any])
                                           (define bt (uh-tag b))
                                           (and (ready-zerg-hatch? b)
                                                (< (hatch-larva-cnt b) 19) ; sc2-constant: <19 larva cap
                                                (not (hatch-injected? b))
                                                (not (any-queen-enroute-to-hatch? bt))
                                                (= (spell-unit-claim-count claims 'inject-larva bt current-frame) 0)))
                                         (lambda ([b : Any])
                                           (- 100.0 (dist2 ux uy (uh-x b) (uh-y b)))))])
                            (and ok?
                                 (let ([btag (uh-tag th)])
                                   (and (spell-claim-unit?! claims 'inject-larva btag current-frame (inject-walk-ttl th) #:caster-tag tag)
                                        (spell-directive tag 'queen 'inject-larva 'unit btag
                                                         (uh-x th) (uh-y th) 'queen-inject-larva))))))
                     ;; 2b. LotV Stacked Inject (`<= 2` stacks) when Queen has `>= 50.0e` and Hatchery has `< 19` larvae
                     (and (not in-combat?) (not already-injecting?)
                          pinned-inject-queen?
                          (>= en 50.0) ; sc2-constant: >=50.0e allows LotV stacked inject without starving Transfuse/next cycle
                          (let-values ([(ok? th _w)
                                        (best-unit-target
                                         ux uy (if (memv tag inject-queen-tags) 24.0 14.0) ally-buildings ; physics: 14.0t home stack vs 24.0t assigned inject Queen
                                         (lambda ([b : Any])
                                           (and (ready-zerg-hatch? b)
                                                (< (hatch-larva-cnt b) 19) ; sc2-constant: <19 larva cap
                                                (hatch-injected? b)
                                                (< (hatch-stack-cnt b) 2) ; sc2-constant: <=2 LotV stacked inject cap
                                                (= (spell-unit-claim-count claims 'inject-larva (uh-tag b) current-frame) 0)))
                                         (lambda ([b : Any])
                                           (- 100.0 (dist2 ux uy (uh-x b) (uh-y b)))))])
                            (and ok?
                                 (let ([btag (uh-tag th)])
                                   (and (spell-claim-unit?! claims 'inject-larva btag current-frame (inject-walk-ttl th) #:caster-tag tag)
                                        (spell-directive tag 'queen 'inject-larva 'unit btag
                                                         (uh-x th) (uh-y th) 'queen-inject-larva))))))
                     ;; 3. Creep Tumor spread: Pinned Inject Queens MUST keep >=50e and yield completely
                     ;;    whenever ANY ready Hatchery <=24t is uninjected or <2 inject stacks; only surplus
                     ;;    creep Queens (or Queens with >=75e after all nearby Hatcheries are injected+stacked)
                     ;;    drop Creep Tumors!
                     (let* ([creep-ok?
                             (cond
                               [pinned-inject-queen?
                                (and (not any-nearby-hatch-needs-inject-or-stack?)
                                     (>= en 75.0))] ; sc2-constant: >=75.0e keeps >=50.0e reserve after 25e tumor
                               [any-nearby-hatch-needs-inject-or-stack?
                                (>= en 75.0)] ; sc2-constant: roaming Queen <=24t from unstacked Hatchery keeps >=50.0e
                               [else
                                (>= en (->float SC2-QUEEN-TUMOR-ENERGY))])])
                       (and (not in-combat?) (not already-injecting?)
                            creep-ok?
                            (not (any-unit-within? all-enemies ux uy 14.0 sc2-enemy-unit-targetable?))
                            (let* ([dx (- enemy-base-x ux)]
                                   [dy (- enemy-base-y uy)]
                                   [dlen (max 0.01 (flsqrt (+ (* dx dx) (* dy dy))))]
                                   [tx (clamp-coord (+ ux (* 3.0 (/ dx dlen))))]
                                   [ty (clamp-coord (+ uy (* 3.0 (/ dy dlen))))]
                                   [tumor-nearby?
                                    (any-unit-within?
                                     all-allies tx ty 2.8
                                     (lambda ([b : Any])
                                       (and (memq (uh-type b)
                                                  '(creep-tumor creep-tumor-burrowed creep-tumor-queen))
                                            #t)))])
                              (and (not tumor-nearby?)
                                   (spell-claim-point?! claims 'spawn-creep-tumor tx ty 3.5 current-frame 64)
                                   (spell-directive tag 'queen 'spawn-creep-tumor 'point 0 tx ty
                                                    'queen-creep-tumor))))))))]

             ;; --- RAVAGER ---
             [(ravager)
              (define bile-unlock (hash-ref (spell-claims-ravager-bile-ready-frame claims) tag (lambda () -1)))
              (define explicit-ready? (not (eq? (dyn-hash-ref u 'bile-ready? #t) #f)))
              (define explicit-cd (safe-int (dyn-hash-ref u 'corrosive-bile-cooldown 0) 0))
              (define ready? (and explicit-ready? (<= explicit-cd 0) (>= current-frame bile-unlock)))
              (define bile-rng (sc2-spell-cast-range 'corrosive-bile 9.0))
              (define ground-enemies
                (if ready?
                    (filter (lambda ([e : Any]) (and (hash? e) (not (uh-flying? e)))) enemy-units)
                    '()))
              (and ready?
                   ;; Priority 1: Fungal -> Bile guaranteed 60-damage combo
                   (or (let-values ([(ok? fx fy _s)
                                     (best-enemy-cluster
                                      ux uy bile-rng enemy-units 1.5 0.0
                                      (lambda ([cx : Float] [cy : Float] [cl : (Listof Any)])
                                        (define fungal-cnt
                                          (for/sum : Integer ([e (in-list cl)])
                                            (if (or (uh-has-buff? e 'fungal-growth)
                                                    (unit-inside-point-claim? claims 'fungal-growth (uh-x e) (uh-y e) 0.5 current-frame)
                                                    (any-effect-within? effects 'fungal-growth (uh-x e) (uh-y e) 2.5 (lambda ([_ef : Any]) #t)))
                                                1 0)))
                                        (define hv-cnt (count-high-value-enemies-in cl))
                                        (if (and (> fungal-cnt 0)
                                                 (corrosive-bile-target-safe? cx cy all-allies
                                                                              #:ignore-expendable-lings? (>= hv-cnt 2)))
                                            (+ (* 100.0 (->float fungal-cnt)) (* 10.0 (->float (length cl))))
                                            0.0)))])
                         (and ok?
                              (let ([hp-sum (sum-hp-within enemy-units fx fy 1.6)]
                                    [ign-lings? (>= (count-units-within enemy-units fx fy 2.0 bile-high-value-enemy?) 2)])
                                (ravager-try-bile-point! claims tag ux uy fx fy hp-sum #f current-frame
                                                         'ravager-fungal-bile-combo
                                                         #:ignore-expendable-lings? ign-lings?))))
                       ;; Priority 2: Enemy Force Fields
                       (for/or : (Option spell-directive) ([eff (in-list effects)])
                         (and (hash? eff)
                              (eq? (effect-type eff) 'force-field)
                              (not (effect-friendly? eff))
                              (<= (dist2 ux uy (uh-x eff) (uh-y eff)) bile-rng)
                              (ravager-try-bile-point! claims tag ux uy (uh-x eff) (uh-y eff) 60.0 #t current-frame
                                                       'ravager-force-field-shatter)))
                       ;; Priority 2b: Enemy Siege / Static Defense targets
                       ;; Preserves raw siege mode (`uh-mode-sym`), skips already-saturated
                       ;; targets (`>= max-biles`, so Ravager #4+ cleanly kills Tank #2 instead
                       ;; of falling through to moving bio!), focus-fires in-progress kills,
                       ;; allows up to 5-Bile volleys on high-HP static structures (PF/Bunker/
                       ;; Cannon/Battery/Pylon) & 4-Bile volleys on 200 HP Lurkers, and ignores
                       ;; expendable Zerglings next to high-value stationary siege units.
                       (let-values ([(ok? tgt _w)
                                     (best-unit-target
                                      ux uy bile-rng all-enemies
                                      (lambda ([e : Any])
                                        (and (zerg-bile-siege-or-static? e)
                                             (let* ([ex0 (uh-x e)]
                                                    [ey0 (uh-y e)]
                                                    [msym (uh-mode-sym e)]
                                                    [pylon-ok?
                                                     (or (not (eq? msym 'pylon))
                                                         (protoss-pylon-powers-defense-or-artosis? ex0 ey0 (uh-tag e) all-enemies)
                                                         (< (count-units-within ground-enemies ux uy bile-rng sc2-enemy-unit-targetable?) 2))]
                                                    [hv-siege? (and (memq msym '(siege-tank-sieged liberator-ag lurker-burrowed lurker-mp-burrowed)) #t)]
                                                    [static-cap : Integer
                                                     (cond
                                                       [(memq msym '(planetary-fortress bunker photon-cannon shield-battery pylon)) 5] ; physics: 300..1500 EHP static structures take up to 5-Bile volley
                                                       [(memq msym '(lurker-burrowed lurker-mp-burrowed)) 4] ; physics: 200 HP Lurker takes 4 Biles (240 dmg)
                                                       [else 3])] ; physics: 175 HP Tank / 180 HP Lib takes 3 Biles (180 dmg)
                                                    [max-b (min static-cap (max 1 (safe-ceil-div (max 60.0 (uh-total-hp e)) 60.0)))]
                                                    [cur-b (count-active-bile-claims-near claims ex0 ey0 current-frame)])
                                               (and pylon-ok?
                                                    (< cur-b max-b)
                                                    (corrosive-bile-target-safe?
                                                     ex0 ey0 all-allies
                                                     #:ignore-expendable-lings?
                                                     (or hv-siege?
                                                         (>= (count-units-within all-enemies ex0 ey0 1.6 bile-high-value-enemy?) 2)))))))
                                      (lambda ([e : Any])
                                        (define msym (uh-mode-sym e))
                                        (define base-w
                                          (case msym
                                            [(siege-tank-sieged) 140.0]
                                            [(liberator-ag) 132.0]
                                            [(lurker-burrowed lurker-mp-burrowed) 128.0]
                                            [(warp-prism-phasing) 115.0]
                                            [(pylon)
                                             (if (protoss-pylon-powers-defense-or-artosis? (uh-x e) (uh-y e) (uh-tag e) all-enemies)
                                                 112.0
                                                 85.0)]
                                            [(bunker photon-cannon shield-battery planetary-fortress) 104.0]
                                            [else 85.0]))
                                        (define cur-b (count-active-bile-claims-near claims (uh-x e) (uh-y e) current-frame))
                                        (define finish-bonus (if (> cur-b 0) 18.0 0.0))
                                        (+ base-w finish-bonus (- (* 0.25 (dist2 ux uy (uh-x e) (uh-y e)))))))])
                         (and ok?
                              (let* ([tx (uh-x tgt)]
                                     [ty (uh-y tgt)]
                                     [msym (uh-mode-sym tgt)]
                                     [hv-siege? (and (memq msym '(siege-tank-sieged liberator-ag lurker-burrowed lurker-mp-burrowed)) #t)]
                                     [static-cap : Integer
                                      (cond
                                        [(memq msym '(planetary-fortress bunker photon-cannon shield-battery pylon)) 5]
                                        [(memq msym '(lurker-burrowed lurker-mp-burrowed)) 4]
                                        [else 3])]
                                     [ign-lings? (or hv-siege?
                                                     (>= (count-units-within all-enemies tx ty 1.6 bile-high-value-enemy?) 2))])
                                (ravager-try-bile-point! claims tag ux uy tx ty (uh-total-hp tgt) #f
                                                         current-frame 'ravager-siege-static-bile
                                                         #:ignore-expendable-lings? ign-lings?
                                                         #:max-volley static-cap))))
                       ;; Priority 3: Velocity-led clumps (>= 2 within 1.5 tiles, ground or air!)
                       ;; Captures real cluster HP/size directly (fixing un-led sum-hp=0 on moving packs)
                       ;; and skips already-saturated clusters so >=4 ready Ravagers split volleys cleanly.
                       (let ([best-cl-hp : Float 0.0]
                             [best-cl-hv : Integer 0]
                             [best-cl-cnt : Integer 0]
                             [best-cl-sc : Float 0.0])
                         (let-values ([(ok? bx by _s)
                                       (best-enemy-cluster
                                        ux uy bile-rng enemy-units 1.5 1.1 ; physics: <=1.1t velocity lead hits moving ranged clumps inside 9.0t
                                        (lambda ([cx : Float] [cy : Float] [cl : (Listof Any)])
                                          (define cl-cnt (length cl))
                                          (define hv-cnt (count-high-value-enemies-in cl))
                                          (define ranged-cnt
                                            (for/sum : Integer ([e (in-list cl)])
                                              (if (memq (uh-type e)
                                                        '(marine marauder stalker blink-stalker roach hydralisk
                                                          immortal ravager adept ghost high-templar cyclone))
                                                  1 0)))
                                          (define cl-hp (sum-units-fl cl uh-total-hp))
                                          (define cl-volley : Integer (if (>= cl-cnt 3) 5 3)) ; pro-data: >=3-unit clump supports up to 5 staggered Biles
                                          (define cl-max-b (min cl-volley (max 1 (safe-ceil-div (max 60.0 cl-hp) 60.0))))
                                          (define sc
                                            (if (and (>= cl-cnt 2)
                                                     (< (count-active-bile-claims-near claims cx cy current-frame) cl-max-b)
                                                     (corrosive-bile-target-safe? cx cy all-allies
                                                                                  #:ignore-expendable-lings? (>= hv-cnt 2)))
                                                (+ (* 30.0 (->float cl-cnt))
                                                   (* 10.0 (->float hv-cnt))
                                                   (* 8.0 (->float ranged-cnt))
                                                   (* 0.1 cl-hp))
                                                0.0))
                                          (when (> sc best-cl-sc)
                                            (set! best-cl-sc sc)
                                            (set! best-cl-hp cl-hp)
                                            (set! best-cl-hv hv-cnt)
                                            (set! best-cl-cnt cl-cnt))
                                          sc))])
                           (and ok?
                                (let ([hp-sum (max best-cl-hp (sum-hp-within enemy-units bx by 1.6))]
                                      [ign-lings? (or (>= best-cl-hv 2)
                                                      (>= (count-units-within enemy-units bx by 2.6 bile-high-value-enemy?) 2))]
                                      [cl-volley : Integer (if (>= best-cl-cnt 3) 5 3)])
                                  (ravager-try-bile-point! claims tag ux uy bx by hp-sum #f current-frame
                                                           'ravager-clump-bile
                                                           #:ignore-expendable-lings? ign-lings?
                                                           #:max-volley cl-volley)))))
                       ;; Priority 4 (Loop 62B): Single high-HP ground target (`hp >= 120`:
                       ;; Roach/Ravager/Stalker/Immortal/Tank/Queen) when no `>= 2`-unit clump exists!
                       (let-values ([(ok? tgt _w)
                                     (best-unit-target
                                      ux uy bile-rng ground-enemies
                                      (lambda ([e : Any])
                                        (and (bile-single-high-hp-ground-target? e)
                                             (corrosive-bile-target-safe? (uh-x e) (uh-y e) all-allies
                                                                          #:ignore-expendable-lings? #t)))
                                      (lambda ([e : Any])
                                        (+ (case (uh-type e)
                                             [(immortal colossus archon thor thor-ap siege-tank siege-tank-sieged lurker lurker-mp) 140.0]
                                             [(ravager stalker blink-stalker marauder queen cyclone ultralisk disruptor) 120.0]
                                             [(roach zealot adept hellbat swarm-host swarm-host-mp) 100.0]
                                             [else 85.0])
                                           (* 0.15 (uh-total-hp e))
                                           (- (* 2.0 (dist2 ux uy (uh-x e) (uh-y e)))))))])
                         (and ok?
                              (let* ([ex0 (uh-x tgt)]
                                     [ey0 (uh-y tgt)]
                                     [evx (uh-vx tgt)]
                                     [evy (uh-vy tgt)]
                                     [spd2 (+ (* evx evx) (* evy evy))]
                                     [tx0 (if (<= spd2 0.0625)
                                              ex0
                                              (let* ([spd (flsqrt spd2)]
                                                     [lead (min 1.0 (* 0.25 spd))])
                                                (clamp-coord (+ ex0 (* lead (/ evx spd))))))]
                                     [ty0 (if (<= spd2 0.0625)
                                              ey0
                                              (let* ([spd (flsqrt spd2)]
                                                     [lead (min 1.0 (* 0.25 spd))])
                                                (clamp-coord (+ ey0 (* lead (/ evy spd))))))]
                                     [use-led? (and (<= (dist2 ux uy tx0 ty0) bile-rng)
                                                    (corrosive-bile-target-safe? tx0 ty0 all-allies
                                                                                 #:ignore-expendable-lings? #t))]
                                     [fx (if use-led? tx0 ex0)]
                                     [fy (if use-led? ty0 ey0)])
                                (ravager-try-bile-point! claims tag ux uy fx fy (uh-total-hp tgt) #f
                                                         current-frame 'ravager-single-target-bile
                                                         #:ignore-expendable-lings? #t))))
                       ;; Priority 4a (W46 Pro Bile Parity): Velocity-led cooldown volley onto any engaged
                       ;; combat unit <= 9.0t with >= 1 neighbor in 1.8t or high-HP/armored priority,
                       ;; or frontline static structure, ignoring expendable Zerglings wrapping targets.
                       (let-values ([(ok? tgt _w)
                                     (best-unit-target
                                      ux uy bile-rng all-enemies
                                      (lambda ([e : Any])
                                        (define ms (uh-mode-sym e))
                                        (define esym (uh-type e))
                                        (define ex0 (uh-x e))
                                        (define ey0 (uh-y e))
                                        (define evx (uh-vx e))
                                        (define evy (uh-vy e))
                                        (define spd2 (+ (* evx evx) (* evy evy)))
                                        (define-values (bx by)
                                          (if (<= spd2 0.0625)
                                              (values ex0 ey0)
                                              (let* ([spd (flsqrt spd2)]
                                                     [lead (min 1.0 (* 0.25 spd))] ; physics: velocity-led impact prediction
                                                     [lx (clamp-coord (+ ex0 (* lead (/ evx spd))))]
                                                     [ly (clamp-coord (+ ey0 (* lead (/ evy spd))))])
                                                (if (<= (dist2 ux uy lx ly) bile-rng)
                                                    (values lx ly)
                                                    (values ex0 ey0)))))
                                        (define wall-or-static?
                                          (and (memq ms '(supply-depot supply-depot-lowered barracks factory starport
                                                          gateway warp-gate cybernetics-core planetary-fortress
                                                          bunker photon-cannon shield-battery spine-crawler spore-crawler))
                                               #t))
                                        (define has-neighbor-18?
                                          (>= (count-units-within
                                               enemy-units ex0 ey0 1.8 ; physics: 1.8t engaged enemy clump neighbor check
                                               (lambda ([o : Any])
                                                 (and (not (= (uh-tag o) (uh-tag e)))
                                                      (sc2-enemy-unit-targetable? o))))
                                              1))
                                        (define high-hp-armored-prio?
                                          (or (and (memq esym '(stalker blink-stalker immortal roach marauder
                                                                siege-tank siege-tank-sieged colossus
                                                                lurker lurker-mp lurker-burrowed lurker-mp-burrowed
                                                                ravager thor thor-ap archon ultralisk cyclone disruptor queen))
                                                   #t)
                                              (and (unit-attr-has-any? esym (fxior SC2-UNIT-ATTR-ARMORED SC2-UNIT-ATTR-MASSIVE))
                                                   (>= (uh-total-hp e) 100.0))))
                                        (define engaged-combat?
                                          (and (sc2-enemy-unit-targetable? e)
                                               (bile-high-value-enemy? e)
                                               (or has-neighbor-18? high-hp-armored-prio? (<= spd2 2.25))))
                                        (define ally-clear-12?
                                          (not (any-unit-within?
                                                all-allies bx by 1.2 ; physics: 1.2t non-ling ally clearance for cooldown volley
                                                (lambda ([a : Any])
                                                  (and (hash? a)
                                                       (not (uh-hallucination? a))
                                                       (not (uh-flying? a))
                                                       (not (eq? (uh-type a) 'zergling)))))))
                                        (define cl-hp (max (uh-total-hp e) (sum-hp-within enemy-units ex0 ey0 1.8)))
                                        (define cl-cap : Integer (if wall-or-static? 5 3))
                                        (and (or engaged-combat? wall-or-static?)
                                             ally-clear-12?
                                             (corrosive-bile-target-safe? bx by all-allies #:ignore-expendable-lings? #t)
                                             (< (count-active-bile-claims-near claims bx by current-frame)
                                                (min cl-cap (max 1 (safe-ceil-div (max 60.0 cl-hp) 60.0))))))
                                      (lambda ([e : Any])
                                        (define ex0 (uh-x e))
                                        (define ey0 (uh-y e))
                                        (+ (if (unit-combat-relevant? e) 110.0 75.0)
                                           (* 12.0 (->float (count-units-within enemy-units ex0 ey0 1.8 sc2-enemy-unit-targetable?)))
                                           (* 0.10 (uh-total-hp e))
                                           (- (* 1.5 (dist2 ux uy ex0 ey0))))))])
                         (and ok?
                              (let* ([ex0 (uh-x tgt)]
                                     [ey0 (uh-y tgt)]
                                     [evx (uh-vx tgt)]
                                     [evy (uh-vy tgt)]
                                     [spd2 (+ (* evx evx) (* evy evy))]
                                     [tx0 (if (<= spd2 0.0625)
                                              ex0
                                              (let* ([spd (flsqrt spd2)]
                                                     [lead (min 1.0 (* 0.25 spd))])
                                                (clamp-coord (+ ex0 (* lead (/ evx spd))))))]
                                     [ty0 (if (<= spd2 0.0625)
                                              ey0
                                              (let* ([spd (flsqrt spd2)]
                                                     [lead (min 1.0 (* 0.25 spd))])
                                                (clamp-coord (+ ey0 (* lead (/ evy spd))))))]
                                     [use-led? (and (<= (dist2 ux uy tx0 ty0) bile-rng)
                                                    (corrosive-bile-target-safe? tx0 ty0 all-allies
                                                                                 #:ignore-expendable-lings? #t))]
                                     [fx (if use-led? tx0 ex0)]
                                     [fy (if use-led? ty0 ey0)]
                                     [cl-hp (max (uh-total-hp tgt) (sum-hp-within enemy-units ex0 ey0 1.8))]
                                     [cl-cap : Integer
                                      (if (memq (uh-mode-sym tgt)
                                                '(supply-depot supply-depot-lowered barracks factory starport
                                                  gateway warp-gate cybernetics-core planetary-fortress
                                                  bunker photon-cannon shield-battery spine-crawler spore-crawler))
                                          5
                                          3)])
                                (ravager-try-bile-point! claims tag ux uy fx fy cl-hp #f
                                                         current-frame 'ravager-cooldown-volley-bile
                                                         #:ignore-expendable-lings? #t
                                                         #:max-volley cl-cap))))
                       ;; Priority 4b: Remaining enemy Pylons in range once ground combat clumps/targets are handled
                       (let-values ([(ok? tgt _w)
                                     (best-unit-target
                                      ux uy bile-rng all-enemies
                                      (lambda ([e : Any])
                                        (and (eq? (uh-mode-sym e) 'pylon)
                                             (let* ([ex0 (uh-x e)]
                                                    [ey0 (uh-y e)]
                                                    [max-b (min 3 (max 1 (safe-ceil-div (max 60.0 (uh-total-hp e)) 60.0)))]
                                                    [cur-b (count-active-bile-claims-near claims ex0 ey0 current-frame)])
                                               (and (< cur-b max-b)
                                                    (corrosive-bile-target-safe? ex0 ey0 all-allies
                                                                                 #:ignore-expendable-lings? #t)))))
                                      (lambda ([e : Any])
                                        (- 85.0 (* 0.25 (dist2 ux uy (uh-x e) (uh-y e))))))])
                         (and ok?
                              (ravager-try-bile-point! claims tag ux uy (uh-x tgt) (uh-y tgt) (uh-total-hp tgt) #f
                                                       current-frame 'ravager-siege-static-bile
                                                       #:ignore-expendable-lings? #t)))))]

             ;; --- INFESTOR ---
             [(infestor infestor-burrowed)
              (cond
                [(spellcaster-channel-protected? u) #f]
                [(eq? sym 'infestor-burrowed)
                 ;; Burrowed Infestor can still safely channel Neural Parasite
                 (define neural-rng (max 9.0 SC2-INFESTOR-NEURAL-CAST-RANGE)) ; physics: 9.0t LotV Neural Parasite cast range
                 (define friendly-army-near?
                   (any-unit-within? ally-units ux uy 22.0 ; physics: <=22.0t friendly army cover supports standoff-excursion Neural
                                     (lambda ([a : Any]) (and (not (= (uh-tag a) tag)) (unit-combat-relevant? a)))))
                 (and neural-ok?
                      (>= en SC2-INFESTOR-NEURAL-ENERGY)
                      (let-values ([(ok? tgt _w)
                                    (best-unit-target
                                     ux uy neural-rng enemy-units
                                     (lambda ([e : Any])
                                       (and (not (uh-has-buff? e 'neural-parasite))
                                            (= (spell-unit-claim-count claims 'neural-parasite (uh-tag e) current-frame) 0)
                                            (> (infestor-neural-weight (uh-mode-sym e)) 0.0)
                                            (or friendly-army-near?
                                                (any-unit-within? ally-units (uh-x e) (uh-y e) 14.0 ; physics: <=14.0t friendly army engaging Neural target
                                                                  (lambda ([a : Any]) (and (not (= (uh-tag a) tag)) (unit-combat-relevant? a)))))))
                                     (lambda ([e : Any]) (infestor-neural-weight (uh-mode-sym e))))])
                        (and ok?
                             (spell-claim-unit?! claims 'neural-parasite (uh-tag tgt) current-frame UNIT-SPELL-CLAIM-TTL
                                                 #:caster-tag tag)
                             (spell-directive tag sym 'neural-parasite 'unit (uh-tag tgt)
                                              (uh-x tgt) (uh-y tgt) 'infestor-neural))))]
                [else
                 (define neural-rng (max 9.0 SC2-INFESTOR-NEURAL-CAST-RANGE)) ; physics: 9.0t LotV Neural Parasite cast range
                 (define friendly-army-near?
                   (any-unit-within? ally-units ux uy 22.0 ; physics: <=22.0t friendly army cover supports standoff-excursion Neural
                                     (lambda ([a : Any]) (and (not (= (uh-tag a) tag)) (unit-combat-relevant? a)))))
                 ;; L39-P0-1d + L40-P0-1e (`z14` + `novel-116`): If ANOTHER Infestor already claimed a
                 ;; Neural (or Neural-approach) on this tick AND THIS Infestor does NOT already hold an
                 ;; active `neural-approach` reservation AND no Fungal has been claimed yet AND a
                 ;; `>= 3`-unit un-fungaled enemy cluster is in Fungal range, let THIS Infestor open
                 ;; with Fungal Growth first so mixed packs get BOTH Neural + Fungal simultaneously
                 ;; while approaching Infestors keep walking uninterrupted to fire NeuralParasite!
                 (when (< en SC2-INFESTOR-NEURAL-ENERGY)
                   ;; Release stale `neural-approach` reservation if THIS Infestor dropped < 100e
                   ;; (e.g. EMP or Fungal) so another loaded Infestor immediately takes over!
                   (set-spell-claims-unit-claims!
                    claims
                    (for/list : (Listof unit-claim)
                              ([c (in-list (spell-claims-unit-claims claims))]
                               #:unless (and (eq? (unit-claim-ability c) 'neural-approach)
                                             (= (unit-claim-caster-tag c) tag)))
                      c)))
                 (define self-has-neural-approach?
                   (for/or : Boolean ([c (in-list (spell-claims-unit-claims claims))])
                     (and (eq? (unit-claim-ability c) 'neural-approach)
                          (= (unit-claim-caster-tag c) tag)
                          (> (unit-claim-expires-frame c) current-frame))))
                 (define neural-already-claimed-now?
                   (for/or : Boolean ([c (in-list (spell-claims-unit-claims claims))])
                     (and (memq (unit-claim-ability c) '(neural-parasite neural-approach))
                          (not (= (unit-claim-caster-tag c) tag))
                          (> (unit-claim-expires-frame c) current-frame)
                          (or (= (unit-claim-frame c) current-frame)
                              (eq? (unit-claim-ability c) 'neural-approach)))))
                 (define fungal-already-claimed-now?
                   (for/or : Boolean ([c (in-list (spell-claims-point-claims claims))])
                     (and (eq? (point-claim-ability c) 'fungal-growth)
                          (> (point-claim-expires-frame c) current-frame))))
                 (define defer-second-neural-for-opening-fungal?
                   (and (not self-has-neural-approach?)
                        neural-already-claimed-now?
                        (not fungal-already-claimed-now?)
                        (>= en SC2-INFESTOR-FUNGAL-ENERGY)
                        (let-values ([(ok? _fx _fy _s)
                                      (best-enemy-cluster
                                       ux uy (+ SC2-INFESTOR-FUNGAL-CAST-RANGE 2.0) enemy-units 2.25 0.5 ; physics: 10.0t Fungal + 2.0t approach
                                       (lambda ([_cx : Float] [_cy : Float] [cl : (Listof Any)])
                                         (define-values (unb cval)
                                           (for/fold ([cnt : Integer 0] [vsum : Integer 0]) ([e (in-list cl)])
                                             (if (or (uh-has-buff? e 'fungal-growth) (eq? (uh-type e) 'interceptor))
                                                 (values cnt vsum)
                                                 (let ([es (uh-mode-sym e)])
                                                   (values (add1 cnt)
                                                           (+ vsum (+ (sc2-min-cost es 50) (sc2-gas-cost es 0))))))))
                                         (if (or (and (>= unb 3) (<= (dist2 ux uy _cx _cy) SC2-INFESTOR-FUNGAL-CAST-RANGE))
                                                 (and (>= unb 2) (>= cval 180))) ; governor-param: >=180 combined value unlocks 2-unit Fungal
                                             (->float (+ (* 20 unb) cval))
                                             0.0)))])
                          ok?)))
                 (or
                  ;; 1. L39-P0-1d + W56-P1-5C: Evaluate Neural Parasite (`100e`, ab `249`, range `8.5..9.0t`,
                  ;;    requires 'neural-parasite upgrade + friendly army support <= 16t or <= 12t of target)
                  ;;    STRICTLY BEFORE Fungal Growth so loaded Infestors hijack Sieged Tanks/Thors/Colossi/Capitals
                  ;;    instead of dropping below 100e on an opening Bio Fungal!
                  (and neural-ok?
                       (not defer-second-neural-for-opening-fungal?)
                       (>= en SC2-INFESTOR-NEURAL-ENERGY)
                       (let-values ([(ok? tgt _w)
                                     (best-unit-target
                                      ux uy neural-rng enemy-units
                                      (lambda ([e : Any])
                                        (and (not (uh-has-buff? e 'neural-parasite))
                                             (= (spell-unit-claim-count claims 'neural-parasite (uh-tag e) current-frame) 0)
                                             (> (infestor-neural-weight (uh-mode-sym e)) 0.0)
                                             (or friendly-army-near?
                                                 (any-unit-within? ally-units (uh-x e) (uh-y e) 14.0 ; physics: <=14.0t friendly army engaging Neural target
                                                                   (lambda ([a : Any]) (and (not (= (uh-tag a) tag)) (unit-combat-relevant? a)))))))
                                      (lambda ([e : Any]) (infestor-neural-weight (uh-mode-sym e))))])
                         (and ok?
                              (spell-claim-unit?! claims 'neural-parasite (uh-tag tgt) current-frame UNIT-SPELL-CLAIM-TTL
                                                  #:caster-tag tag)
                              (spell-directive tag 'infestor 'neural-parasite 'unit (uh-tag tgt)
                                               (uh-x tgt) (uh-y tgt) 'infestor-neural))))
                  ;; 1b. L39-P0-1d + L40-P0-1e (`z14`): When an unclaimed (or self-claimed!) high-value
                  ;;     Neural target (`>= 102.0`: SiegeTankSieged/Thor/Colossus/Carrier/BC/Tempest/Archon/Immortal)
                  ;;     sits just outside cast range (`9.0..14.5t`), reserve 1 approaching Infestor per target
                  ;;     and ALLOW the same `caster-tag` to renew and continue its own `neural-approach` claim
                  ;;     on tick 2..N instead of self-blocking and falling through to Fungal!
                  (and neural-ok?
                       (not defer-second-neural-for-opening-fungal?)
                       (>= en SC2-INFESTOR-NEURAL-ENERGY)
                       friendly-army-near?
                       (not (any-unit-within? enemy-units ux uy (if (< (uh-hp-ratio u) 0.60) 4.5 3.5) sc2-enemy-unit-targetable?))
                       (let-values ([(ok? tgt _w)
                                     (best-unit-target
                                      ux uy 14.5 enemy-units ; physics: 9.0t Neural cast + 5.5t standoff excursion approach
                                      (lambda ([e : Any])
                                        (and (not (uh-has-buff? e 'neural-parasite))
                                             (= (spell-unit-claim-count claims 'neural-parasite (uh-tag e) current-frame) 0)
                                             (not (spell-unit-claimed-by-other? claims 'neural-approach (uh-tag e) tag current-frame))
                                             (>= (infestor-neural-weight (uh-mode-sym e)) 102.0))) ; governor-param: >=102.0 capital/siege anchor threshold
                                      (lambda ([e : Any])
                                        (+ (infestor-neural-weight (uh-mode-sym e))
                                           (if (spell-unit-claimed-by-self? claims 'neural-approach (uh-tag e) tag current-frame)
                                               50.0 ; governor-param: +50.0 sticky self-claim renewal bonus
                                               0.0))))])
                         (and ok?
                              (or (spell-renew-unit-claim! claims 'neural-approach (uh-tag tgt) tag current-frame 12)
                                  (spell-claim-unit?! claims 'neural-approach (uh-tag tgt) current-frame 12
                                                      #:caster-tag tag #:max-casters 1))
                              (let* ([ex (uh-x tgt)]
                                     [ey (uh-y tgt)]
                                     [dx (- ex ux)]
                                     [dy (- ey uy)]
                                     [d (max 0.01 (flsqrt (+ (* dx dx) (* dy dy))))]
                                     [step (max 0.5 (- d 8.2))]
                                     [ax (clamp-coord (+ ux (* step (/ dx d))))]
                                     [ay (clamp-coord (+ uy (* step (/ dy d))))])
                                (spell-directive tag 'infestor 'move 'move 0 ax ay 'infestor-neural-approach)))))
                  ;; Protect the ground army before spending energy on Fungal,
                  ;; unless the caster is reserved for a Neural opening.
                  (let ([shroud-rng (sc2-spell-cast-range 'microbial-shroud 9.0)]
                        [shroud-rad (sc2-spell-effect-radius 'microbial-shroud 3.5)]
                        [shroud-claim-r (sc2-spell-claim-radius 'microbial-shroud MICROBIAL-SHROUD-CLAIM-RADIUS)]
                        [fungal-rng (sc2-spell-cast-range 'fungal-growth 10.0)]
                        [fungal-rad (sc2-spell-effect-radius 'fungal-growth 2.25)]
                        [fungal-claim-r (sc2-spell-claim-radius 'fungal-growth FUNGAL-CLAIM-RADIUS)]
                        [fungal-en (sc2-spell-energy 'fungal-growth 75.0)])
                    (define (try-shroud)
                      (and eff-microbial-shroud-ok?
                           (>= en microbial-shroud-energy)
                           (>= (count-units-within enemy-units ux uy 16.0 enemy-air-capital-or-ranged?) 3)
                           (let-values ([(ok? sx sy)
                                         (shroud-center ally-units enemy-units ux uy shroud-rng shroud-rad
                                                        claims shroud-claim-r current-frame)])
                             (and ok?
                                  (spell-claim-point?! claims 'microbial-shroud sx sy shroud-claim-r current-frame MICROBIAL-SHROUD-CLAIM-TTL)
                                  (spell-directive tag 'infestor 'microbial-shroud 'point 0 sx sy 'infestor-microbial-shroud)))))
                    (or
                     (and (not defer-second-neural-for-opening-fungal?) (not neural-ok?) (try-shroud))
                     ;; 3. Fungal Growth (`0.5`-tile velocity lead, live-hydrated cast range & radius)
                     ;;    Loop 79 A3: Allow scoring dense Interceptor clouds (`>= 4`) ONLY in `'interceptor-burn` mode!
                     (and (>= en fungal-en)
                          (let-values ([(ok? fx fy _s)
                                        (best-enemy-cluster
                                         ux uy (+ fungal-rng 2.0) enemy-units fungal-rad 0.5 ; physics: 10.0t Fungal cast + 2.0t approach on >=180-val clumps
                                         (lambda ([cx : Float] [cy : Float] [cl : (Listof Any)])
                                           (define-values (unbuffed-non-int int-cnt clump-val)
                                             (for/fold ([non-i : (Listof Any) '()] [ic : Integer 0] [cv : Integer 0])
                                                       ([e (in-list cl)]
                                                        #:when (not (uh-has-buff? e 'fungal-growth)))
                                               (if (eq? (uh-type e) 'interceptor)
                                                   (values non-i (add1 ic) cv)
                                                   (let ([es (uh-mode-sym e)])
                                                     (values (cons e non-i)
                                                             ic
                                                             (+ cv (+ (sc2-min-cost es 50) (sc2-gas-cost es 0))))))))
                                           (define non-i-cnt (length unbuffed-non-int))
                                           (define high-val-2plus? (and (>= non-i-cnt 2) (>= clump-val 180))) ; governor-param: >=180 combined value air/Medivac/Immortal/Bio clump
                                           (define in-direct-rng? (<= (dist2 ux uy cx cy) fungal-rng))
                                           (define burn-int-ok? (and interceptor-burn-mode? (>= int-cnt 4) in-direct-rng?))
                                           (if (and (or high-val-2plus?
                                                        (and (>= non-i-cnt 2) in-direct-rng?)
                                                        burn-int-ok?)
                                                    (not (spell-point-claimed? claims 'fungal-growth cx cy fungal-claim-r current-frame)))
                                               (+ (sum-units-fl unbuffed-non-int
                                                                (lambda ([e : Any])
                                                                  (* 25.0 (enemy-fungal-value-weight (uh-type e)))))
                                                  (if high-val-2plus? (* 0.12 (->float clump-val)) 0.0)
                                                  (if burn-int-ok? (* 24.0 (->float int-cnt)) 0.0))
                                               0.0)))])
                            (and ok?
                                 (spell-claim-point?! claims 'fungal-growth fx fy fungal-claim-r current-frame FUNGAL-CLAIM-TTL)
                                 (spell-directive tag 'infestor 'fungal-growth 'point 0 fx fy 'infestor-fungal))))
                     ;; 3b. Microbial Shroud fallback when Neural IS researched and no Fungal target is in range
                     (and neural-ok? (try-shroud))))
                  ;; 4. W68-P0-3: Cast-spent (<75e, non-channeling) immediate 5.0t rear standoff pullback
                  ;;    (falling back to 10.0t safe retreat if isolated) + ready Infestor 4.2t rear standoff leash
                  (and (< en 75.0) ; physics: <75.0e Infestor lacks Fungal/Shroud/Neural
                       (any-unit-within? all-enemies ux uy 14.0 sc2-enemy-unit-targetable?)
                       (let-values ([(ok-r? rx ry proj)
                                     (compute-pure-caster-rear-standoff u ally-units enemy-units
                                                                        #:home-x home-x #:home-y home-y
                                                                        #:standoff-tiles CASTER-REAR-STANDOFF-SPENT-TILES)])
                         (if (and ok-r? (> proj -4.5)) ; physics: pull cast-spent Infestor back to 5.0t rear pocket
                             (spell-directive tag 'infestor 'move 'kite 0 rx ry 'infestor-low-energy-retreat)
                             (and (< en 70.0)
                                  (any-unit-within? all-enemies ux uy 12.0 sc2-enemy-unit-targetable?)
                                  (let-values ([(rx2 ry2) (safe-retreat-point ux uy all-enemies home-x home-y 10.0)])
                                    (spell-directive tag 'infestor 'move 'kite 0 rx2 ry2 'infestor-low-energy-retreat))))))
                  (let-values ([(ok-s? rx ry proj)
                                (compute-pure-caster-rear-standoff u ally-units enemy-units
                                                                   #:home-x home-x #:home-y home-y
                                                                   #:standoff-tiles CASTER-REAR-STANDOFF-DEFAULT-TILES)])
                    (and ok-s?
                         (not (and (>= en 75.0) ; physics: >=75.0e spell-ready Infestor stays in 6.5..15.5t excursion cast window
                                   (>= (uh-hp-ratio u) 0.60) ; physics: >=60% HP healthy excursion caster
                                   (not (any-unit-within? enemy-units ux uy 6.5 unit-combat-relevant?))
                                   (any-unit-within? enemy-units ux uy 15.5
                                                     (lambda ([e : Any])
                                                       (or (and neural-ok?
                                                                (>= en SC2-INFESTOR-NEURAL-ENERGY)
                                                                (> (infestor-neural-weight (uh-mode-sym e)) 0.0))
                                                           (unit-combat-relevant? e))))))
                         (> proj (- 0.0 CASTER-REAR-STANDOFF-MIN-TILES)) ; physics: pull Infestor drifted ahead of -3.5t behind frontline
                         (any-unit-within? enemy-units ux uy 18.0 unit-combat-relevant?)
                         (spell-directive tag 'infestor 'move 'kite 0 rx ry 'infestor-rear-standoff-leash))))])]

             ;; --- VIPER ---
             [(viper)
              (cond
                [(or (spellcaster-channel-protected? u)
                     (> (hash-ref (spell-claims-viper-abduct-lock-frame claims) tag (lambda () -10000))
                        current-frame))
                 #f]
                [else
                 (define allies-12-cnt : Integer
                   (count-units-within
                    ally-units ux uy 12.0 ; physics: <=12.0t friendly allied DPS kill-box behind Viper
                    (lambda ([a : Any]) (and (not (= (uh-tag a) tag)) (unit-combat-relevant? a)))))
                 (define aa-allies-12-cnt : Integer
                   (count-units-within
                    ally-units ux uy 12.0 ; physics: <=12.0t anti-air DPS kill-box behind Viper
                    (lambda ([a : Any])
                      (and (not (= (uh-tag a) tag))
                           (unit-combat-relevant? a)
                           (sc2-unit-can-attack-air? (uh-type a))))))
                 (define allies-145-cnt : Integer
                   (count-units-within
                    ally-units ux uy 14.5 ; physics: 14.5t standoff siege-breaker ally pull horizon
                    (lambda ([a : Any]) (and (not (= (uh-tag a) tag)) (unit-combat-relevant? a)))))
                 (define aa-allies-145-cnt : Integer
                   (count-units-within
                    ally-units ux uy 14.5 ; physics: 14.5t anti-air killer pull support horizon
                    (lambda ([a : Any])
                      (and (not (= (uh-tag a) tag))
                           (unit-combat-relevant? a)
                           (sc2-unit-can-attack-air? (uh-type a))))))
                 (define allies-22-cnt : Integer
                   (count-units-within
                    ally-units ux uy 22.0 ; physics: 22.0t standoff spell-excursion friendly army backing horizon
                    (lambda ([a : Any]) (and (not (= (uh-tag a) tag)) (unit-combat-relevant? a)))))
                 (define aa-allies-22-cnt : Integer
                   (count-units-within
                    ally-units ux uy 22.0 ; physics: 22.0t standoff spell-excursion anti-air backing horizon
                    (lambda ([a : Any])
                      (and (not (= (uh-tag a) tag))
                           (unit-combat-relevant? a)
                           (sc2-unit-can-attack-air? (uh-type a))))))
                 (define excursion-backed? : Boolean
                   (or (>= allies-12-cnt 2)
                       (>= allies-145-cnt 2)
                       (>= allies-22-cnt 3))) ; governor-param: >=2 close or >=3 standoff-excursion allies within 22.0t
                 (define excursion-aa-backed? : Boolean
                   (or (>= aa-allies-12-cnt 1)
                       (>= aa-allies-145-cnt 1)
                       (>= aa-allies-22-cnt 2))) ; governor-param: >=1 close or >=2 standoff-excursion AA allies within 22.0t
                 (define w52-hv-abduct-syms : (Listof Symbol)
                   '(siege-tank-sieged colossus immortal tempest carrier battlecruiser
                     thor thor-ap liberator-ag lurker-burrowed lurker-mp-burrowed
                     disruptor archon brood-lord broodlord))
                 (define high-val-cap-ship? : (-> Any Boolean)
                   (lambda ([e : Any]) : Boolean
                     (and (uh-flying? e)
                          (sc2-enemy-unit-targetable? e)
                          (not (not (memq (uh-type e)
                                          '(tempest carrier void-ray voidray battlecruiser)))))))
                 (define solo-175e-cap-ship? : (-> Any Boolean)
                   (lambda ([e : Any]) : Boolean
                     (and (>= en 175.0) ; governor-param: >=175.0e high-energy Viper solo capital Parasitic Bomb threshold
                          (uh-flying? e)
                          (sc2-enemy-unit-targetable? e)
                          (not (not (memq (uh-type e) '(tempest carrier battlecruiser))))
                          (let ([ew (viper-abduct-weight (uh-mode-sym e))])
                            (not (any-unit-within?
                                  enemy-units ux uy 13.0 ; physics: 9.0t Abduct + 4.0t approach check for higher-value pull
                                  (lambda ([o : Any])
                                    (define oms (uh-mode-sym o))
                                    (and (sc2-enemy-unit-targetable? o)
                                         (not (unit-attr-has-any? oms SC2-UNIT-ATTR-HEROIC))
                                         (> (viper-abduct-weight oms) ew)
                                         (if (and (uh-flying? o) (not (eq? oms 'colossus)))
                                             (>= aa-allies-145-cnt 3) ; governor-param: >=3 AA killers required for air Abduct
                                             (>= allies-145-cnt 2)) ; governor-param: >=2 ground killers required for ground Abduct
                                         (not (uh-has-buff? o 'blinding-cloud))
                                         (= (spell-unit-claim-count claims 'abduct (uh-tag o) current-frame) 0)))))))))
                 (define cap-ship-pbomb-ready? : Boolean
                   (and (>= en 125.0) ; physics: 125.0e Parasitic Bomb energy cost
                        (any-unit-within?
                         enemy-units ux uy 15.5 ; physics: 15.5t covers 14.0t Tempest / Carrier standoff fleet
                         (lambda ([e : Any])
                           (and (not (uh-has-buff? e 'parasitic-bomb))
                                (or (and (high-val-cap-ship? e)
                                         (>= (count-units-within enemy-units (uh-x e) (uh-y e) 4.0 high-val-cap-ship?) 2)) ; physics: <=4.0t capital ship clump
                                    (solo-175e-cap-ship? e)))))))
                 (define entrenched-siege-nearby? : Boolean
                   (or (any-unit-within?
                        enemy-units ux uy 16.0 ; physics: 16.0t entrenched Siege Tank / Lurker / artillery scan
                        (lambda ([e : Any])
                          (and (sc2-enemy-unit-targetable? e)
                               (memq (uh-mode-sym e)
                                     '(siege-tank-sieged siege-tank lurker-burrowed lurker-mp-burrowed
                                       colossus tempest brood-lord liberator-ag))
                               #t)))
                       (any-unit-within?
                        enemy-buildings ux uy 16.0 ; physics: 16.0t entrenched Planetary Fortress / Bunker scan
                        (lambda ([b : Any])
                          (and (memq (uh-type b) '(planetary-fortress bunker)) #t)))))
                 (define enemy-aa-screen-within-11t? : (-> Float Float Boolean)
                   (lambda ([px : Float] [py : Float]) : Boolean
                     (any-unit-within?
                      all-enemies px py 11.0 ; physics: 11.0t enemy anti-air screen radius around transport/siege
                      (lambda ([a : Any])
                        (define asym (uh-mode-sym a))
                        (define tsym (uh-type a))
                        (and (hash? a)
                             (or (not (not (memq asym '(viking-fighter viking ghost thor thor-ap marine
                                                        stalker blink-stalker archon hydralisk queen corruptor
                                                        phoenix void-ray voidray tempest carrier battlecruiser
                                                        cyclone missile-turret spore-crawler photon-cannon))))
                                 (not (not (memq tsym '(viking-fighter ghost thor thor-ap marine stalker archon
                                                        missile-turret spore-crawler))))))))))
                 (define cap-ship-abduct-ready? : Boolean
                   (let ([abduct-en0 (sc2-spell-energy 'abduct 75.0)]
                         [abduct-rng0 (sc2-spell-cast-range 'abduct 9.0)])
                     (and (>= en abduct-en0)
                          (or (>= allies-145-cnt 3) (>= allies-22-cnt 4)) ; governor-param: >=3 close or >=4 excursion combat allies to focus abducted capital ship
                          (any-unit-within?
                           enemy-units ux uy (+ abduct-rng0 4.0) ; physics: Abduct 9.0t cast + 4.0t approach
                           (lambda ([e : Any])
                             (define ms (uh-mode-sym e))
                             (define val (+ (sc2-min-cost ms 0) (sc2-gas-cost ms 0)))
                             (and (sc2-enemy-unit-targetable? e)
                                  (not (unit-attr-has-any? ms SC2-UNIT-ATTR-HEROIC))
                                  (>= val 250) ; physics: >= 250 resource value capital ship threshold
                                  (or (uh-flying? e)
                                      (and (memq ms '(tempest carrier battlecruiser brood-lord liberator-ag liberator colossus)) #t))
                                  (> (viper-abduct-weight ms) 0.0)
                                  (not (uh-has-buff? e 'blinding-cloud))
                                  (= (spell-unit-claim-count claims 'abduct (uh-tag e) current-frame) 0)))))))
                 ;; W43/W45/W52-P1-5: >=75e Viper Abduct priority on high-value siege/capital/armored units
                 ;; (SiegeTankSieged, Colossus, Immortal, Tempest, Carrier, Battlecruiser, Thor, LiberatorAG,
                 ;;  LurkerBurrowed, Disruptor, Archon, BroodLord) with allied DPS <= 12t/14.5t/22.0t excursion!
                 (define protoss-abduct-anchor-ready? : Boolean
                   (let ([abduct-en0 (sc2-spell-energy 'abduct 75.0)]
                         [abduct-rng0 (sc2-spell-cast-range 'abduct 9.0)])
                     (and (>= en abduct-en0)
                          excursion-backed? ; governor-param: allied DPS backing within 12t/14.5t/22t excursion for anchor pull
                          (any-unit-within?
                           enemy-units ux uy (+ abduct-rng0 5.5) ; physics: 9.0t Abduct + 5.5t standoff approach (14.5t)
                           (lambda ([e : Any])
                             (define ms (uh-mode-sym e))
                             (and (sc2-enemy-unit-targetable? e)
                                  (> (viper-abduct-weight ms) 0.0)
                                  (memq ms w52-hv-abduct-syms)
                                  (or (not (uh-flying? e))
                                      (eq? ms 'colossus)
                                      excursion-aa-backed?) ; governor-param: anti-air ally backing required for air capital pull
                                  (not (uh-has-buff? e 'blinding-cloud))
                                  (= (spell-unit-claim-count claims 'abduct (uh-tag e) current-frame) 0)))))))
                 (: try-viper-immediate-9t-abduct! (-> (Option spell-directive)))
                 (define (try-viper-immediate-9t-abduct!)
                   ;; W52-P1-5 / W55-P1-5B: Aggressive 12.0t scan-envelope Abduct onto high-value siege/capital/armored
                   ;; units whenever friendly allied DPS sits behind the Viper (including 22.0t standoff excursion),
                   ;; yielding 9.01..12.0t solo engaged Siege Tanks to Priority 1 Blinding Cloud when >=100e
                   ;; & >=4 ground allies engage (preserving W41-P0-4b).
                   (define abduct-en0 (sc2-spell-energy 'abduct 75.0))
                   (define abduct-rng0 (sc2-spell-cast-range 'abduct 9.0))
                   (define abduct-scan-r (+ abduct-rng0 3.0)) ; physics: 12.0t standoff-excursion high-value Tank/Colossus/Tempest Abduct scan envelope
                   (and (>= en abduct-en0)
                        excursion-backed?
                        (not cap-ship-pbomb-ready?)
                        (let-values ([(ok? tgt _w)
                                      (best-unit-target
                                       ux uy abduct-scan-r enemy-units
                                       (lambda ([e : Any])
                                         (define ms (uh-mode-sym e))
                                         (define d-e (dist2 ux uy (uh-x e) (uh-y e)))
                                         (define yield-solo-tank-to-bc?
                                           (and (eq? ms 'siege-tank-sieged)
                                                (> d-e abduct-rng0) ; physics: >9.0t outside instant Abduct cast range
                                                (>= en 100.0) ; sc2-constant: Blinding Cloud 100.0e cost
                                                (>= (count-units-within
                                                     ally-units (uh-x e) (uh-y e) 13.0 ; physics: 13.0t Sieged Tank active engagement radius
                                                     (lambda ([a : Any])
                                                       (and (not (= (uh-tag a) tag))
                                                            (not (uh-flying? a))
                                                            (unit-combat-relevant? a))))
                                                    4) ; pro-data: >=4 allied ground combat units actively engaging solo Tank
                                                (or (< en 125.0)
                                                    (enemy-aa-screen-within-11t? (uh-x e) (uh-y e)))))
                                         (and (sc2-enemy-unit-targetable? e)
                                              (> (viper-abduct-weight ms) 0.0)
                                              (memq ms w52-hv-abduct-syms)
                                              (not yield-solo-tank-to-bc?)
                                              (or (not (uh-flying? e))
                                                  (eq? ms 'colossus)
                                                  excursion-aa-backed?)
                                              (not (uh-has-buff? e 'blinding-cloud))
                                              (not (spell-point-claimed? claims 'parasitic-bomb-zone (uh-x e) (uh-y e) 3.5 current-frame))
                                              (= (spell-unit-claim-count claims 'abduct (uh-tag e) current-frame) 0)))
                                       (lambda ([e : Any])
                                         (- (viper-abduct-weight (uh-mode-sym e))
                                            (* 0.35 (dist2 ux uy (uh-x e) (uh-y e))))))])
                          (and ok?
                               (spell-claim-unit?! claims 'abduct (uh-tag tgt) current-frame UNIT-SPELL-CLAIM-TTL
                                                   #:caster-tag tag)
                               (begin
                                 (hash-set! (spell-claims-viper-abduct-lock-frame claims)
                                            tag (+ current-frame (sc2-spell-lockout-frames 'abduct VIPER-ABDUCT-LOCK-FRAMES)))
                                 (spell-directive tag 'viper 'abduct 'unit (uh-tag tgt)
                                                  (uh-x tgt) (uh-y tgt) 'viper-abduct))))))
                 (define viper-behind-army? : Boolean
                   (or (>= allies-12-cnt 2) (>= allies-145-cnt 2))) ; physics: >=2 friendly combat units screening Viper behind army
                 (define viper-consume-aa-clear-r : Float
                   (if viper-behind-army? 8.5 10.0)) ; physics: >8.5t AA clearance when screened by friendly army vs >10.0t solo
                 (: try-viper-safe-consume! (->* (Float) (Float) (Option spell-directive)))
                 (define (try-viper-safe-consume! max-search-r [min-hp 350.0])
                   (let-values ([(ok? bldg _w)
                                 (best-unit-target
                                  ux uy max-search-r all-allies ; physics: energy-gated Consume structure search radius
                                  (lambda ([b : Any])
                                    (and (> (zerg-consume-structure-weight b) 0.0)
                                         (> (uh-total-hp b) min-hp)
                                         (not (any-unit-within? all-enemies (uh-x b) (uh-y b) viper-consume-aa-clear-r enemy-anti-air-or-air-threat?))
                                         (< (spell-unit-claim-count claims 'viper-consume (uh-tag b) current-frame)
                                            (zerg-consume-structure-max-casters b))))
                                  (lambda ([b : Any])
                                    (max 1.0
                                         (- (+ 300.0 (zerg-consume-structure-weight b))
                                            (* 1.5 (dist2 ux uy (uh-x b) (uh-y b)))
                                            (* 160.0 (->float (spell-unit-claim-count claims 'viper-consume (uh-tag b) current-frame)))))))]) ; governor-param: +300 baseline keeps 36..52t Spores positive while -160 spreads Vipers
                     (and ok?
                          (let* ([d-b (dist2 ux uy (uh-x bldg) (uh-y bldg))]
                                 [c-ttl (min 112 (max UNIT-SPELL-CLAIM-TTL (+ (exact-ceiling (/ d-b 0.18)) 36)))]) ; physics: 0.18t/f Viper speed flight+channel claim TTL [36f, 112f]
                            (and (spell-claim-unit?! claims 'viper-consume (uh-tag bldg) current-frame c-ttl
                                                     #:caster-tag tag
                                                     #:max-casters (zerg-consume-structure-max-casters bldg))
                                 (spell-directive tag 'viper 'viper-consume 'unit (uh-tag bldg)
                                                  (uh-x bldg) (uh-y bldg) 'viper-safe-consume))))))
                 (or
                  ;; 0. Safe Consume FIRST strictly when energy < 75.0 (0 castable offensive spells)
                  ;;    and clear of enemy anti-air threats (>8.5t behind friendly army / >10.0t solo).
                  (and (< en 75.0) ; physics: <75.0e Viper lacks Abduct (75e), BlindingCloud (100e) & ParasiticBomb (125e)
                       (not (any-unit-within? all-enemies ux uy viper-consume-aa-clear-r enemy-anti-air-or-air-threat?))
                       (try-viper-safe-consume! 64.0 350.0))
                  ;; 0b. W45 Pro Abduct Priority: Immediate <=9.0t Abduct on SiegeTankSieged / Colossus /
                  ;;     Carrier / Tempest / Thor / Immortal before generic Blinding Cloud (yielding only to
                  ;;     >=2 clumped stationary siege units for multi-Tank Blinding Cloud!).
                  (and (let ([siege-clump-2?
                              (and (>= en 100.0)
                                   (any-unit-within?
                                    enemy-units ux uy 14.5
                                    (lambda ([e : Any])
                                      (and (sc2-enemy-unit-targetable? e)
                                           (not (uh-has-buff? e 'blinding-cloud))
                                           (memq (uh-mode-sym e) '(siege-tank-sieged lurker-burrowed lurker-mp-burrowed))
                                           (>= (count-units-within
                                                enemy-units (uh-x e) (uh-y e) 4.2
                                                (lambda ([o : Any])
                                                  (and (sc2-enemy-unit-targetable? o)
                                                       (not (uh-has-buff? o 'blinding-cloud))
                                                       (not (not (memq (uh-mode-sym o) '(siege-tank-sieged lurker-burrowed lurker-mp-burrowed)))))))
                                               2)))))])
                         (not siege-clump-2?))
                       (try-viper-immediate-9t-abduct!))
                  ;; 1. Blinding Cloud on >= 2 ground ranged clumps, strictly prioritizing stationary
                  ;;    `siege-tank-sieged` / `lurker-burrowed` lines (including Tanks spaced up to
                  ;;    `4.2t` apart whose midpoint covers both radii inside `2.0t + 0.875t`) above
                  ;;    moving bio balls!
                  (let ([bc-rng (sc2-spell-cast-range 'blinding-cloud 11.0)]
                        [bc-rad (sc2-spell-effect-radius 'blinding-cloud 2.0)]
                        [bc-claim-r (sc2-spell-claim-radius 'blinding-cloud BLINDING-CLOUD-CLAIM-RADIUS)]
                        [bc-en (sc2-spell-energy 'blinding-cloud 100.0)])
                    (and (>= en bc-en)
                         (let* ([bc-approach (+ bc-rng 1.5)] ; physics: 11.0t cast + 1.5t generic approach
                                [bc-siege-approach (if excursion-backed? (+ bc-rng 3.5) bc-approach)] ; physics: 14.5t standoff-excursion siege-clump approach
                                [siege-cands
                                 (filter (lambda ([e : Any])
                                           (and (hash? e)
                                                (sc2-enemy-unit-targetable? e)
                                                (not (uh-has-buff? e 'blinding-cloud))
                                                (memq (uh-mode-sym e) '(siege-tank-sieged lurker-burrowed lurker-mp-burrowed))
                                                (<= (dist2 ux uy (uh-x e) (uh-y e)) (+ bc-siege-approach 2.2)))) ; physics: +2.2t covers 4.2t-spaced midpoint inside bc-siege-approach
                                         enemy-units)])
                           (define abduct-rng-bc (sc2-spell-cast-range 'abduct 9.0))
                           (define-values (s-ok? scx scy s-sc)
                             (for/fold ([bok? : Boolean #f]
                                        [bx : Float 0.0]
                                        [by : Float 0.0]
                                        [bsc : Float 0.0])
                                       ([s (in-list siege-cands)])
                               (define sx (uh-x s))
                               (define sy (uh-y s))
                               (define members
                                 (filter (lambda ([o : Any])
                                           (<= (dist2 sx sy (uh-x o) (uh-y o)) 4.2))
                                         siege-cands))
                               (if (< (length members) 2)
                                   (let ([d-s (dist2 ux uy sx sy)])
                                     (if (and (not cap-ship-pbomb-ready?)
                                              (eq? (uh-mode-sym s) 'siege-tank-sieged)
                                              (<= d-s bc-siege-approach)
                                              (not (spell-point-claimed? claims 'blinding-cloud sx sy bc-claim-r current-frame))
                                              (>= (count-units-within
                                                   ally-units sx sy 14.5 ; physics: 14.5t pre-contact + active Sieged Tank engagement radius
                                                   (lambda ([a : Any])
                                                     (and (not (= (uh-tag a) tag))
                                                          (not (uh-flying? a))
                                                          (unit-combat-relevant? a))))
                                                  (if (< en 125.0) 2 4)) ; pro-data: >=2 approaching ground allies at 100..124e or >=4 at >=125e
                                              (or (< en 125.0) ; governor-param: 100..124e prefers Blinding Cloud on engaged solo Tank
                                                  (> d-s abduct-rng-bc) ; physics: >9.0t outside immediate Abduct cast range
                                                  (< allies-145-cnt 2) ; governor-param: <2 pull-killers within 14.5t of Viper
                                                  (> (spell-unit-claim-count claims 'abduct (uh-tag s) current-frame) 0)
                                                  (spell-point-claimed? claims 'parasitic-bomb-zone sx sy 3.5 current-frame)
                                                  (enemy-aa-screen-within-11t? sx sy)))
                                         (let ([sc (- 6.3 (* 0.05 d-s))])
                                           (if (> sc bsc) (values #t sx sy sc) (values bok? bx by bsc)))
                                         (values bok? bx by bsc)))
                                   (let* ([n (->float (length members))]
                                          [mx (/ (for/fold ([ax : Float 0.0]) ([m (in-list members)]) (+ ax (uh-x m))) n)]
                                          [my (/ (for/fold ([ay : Float 0.0]) ([m (in-list members)]) (+ ay (uh-y m))) n)]
                                          [covered
                                           (filter (lambda ([m : Any])
                                                     (<= (dist2 mx my (uh-x m) (uh-y m)) 2.75))
                                                   members)])
                                     (if (and (>= (length covered) 2)
                                              (<= (dist2 ux uy mx my) bc-siege-approach)
                                              (not (spell-point-claimed? claims 'blinding-cloud mx my bc-claim-r current-frame)))
                                         (let ([sc (for/fold ([acc : Float 0.0]) ([m (in-list covered)])
                                                     (+ acc (if (eq? (uh-mode-sym m) 'siege-tank-sieged) 6.3 5.4)))])
                                           (if (> sc bsc)
                                               (values #t mx my sc)
                                               (values bok? bx by bsc)))
                                         (values bok? bx by bsc))))))
                           (define-values (g-ok? gcx gcy g-sc)
                             (best-enemy-cluster
                              ux uy bc-siege-approach enemy-units bc-rad 0.0
                              (lambda ([px : Float] [py : Float] [cl : (Listof Any)])
                                (define-values (rcnt score siege-in-cl?)
                                  (for/fold ([cnt : Integer 0] [sc : Float 0.0] [has-s? : Boolean #f])
                                            ([e (in-list cl)])
                                    (if (and (viper-ranged-ground? e)
                                             (not (uh-has-buff? e 'blinding-cloud)))
                                        (let* ([esym (uh-type e)]
                                               [msym (uh-mode-sym e)]
                                               [pack (aoe-radius-packing-multiplier
                                                      (unit-collision-radius esym) bc-rad)]
                                               [siege-bonus
                                                (case msym
                                                  [(siege-tank-sieged) 4.5]
                                                  [(lurker-burrowed lurker-mp-burrowed) 3.8]
                                                  [else 0.0])]
                                               [w (+ siege-bonus
                                                     (* pack
                                                        (+ 1.0
                                                           (if (unit-attr-has-any? esym SC2-UNIT-ATTR-ARMORED) 0.40 0.0)
                                                           (if (unit-attr-has-any? esym SC2-UNIT-ATTR-MECHANICAL) 0.40 0.0))))])
                                          (values (+ cnt 1) (+ sc w) (or has-s? (> siege-bonus 0.0))))
                                        (values cnt sc has-s?))))
                                (define perim-tank-abduct-prio?
                                  (and (not s-ok?) (>= en 125.0) (>= allies-145-cnt 2) entrenched-siege-nearby?)) ; governor-param: prefer 75e perimeter Tank Abduct over 2-3 unit generic bcloud
                                (define zvp-abduct-suppress-bc?
                                  (and (not siege-in-cl?) protoss-abduct-anchor-ready? (< en 175.0))) ; governor-param: reserve <175e Viper energy for ZvP Immortal/Colossus/Tempest/Carrier Abduct
                                (if (and (not zvp-abduct-suppress-bc?)
                                         (>= rcnt (if (or cap-ship-abduct-ready? cap-ship-pbomb-ready? protoss-abduct-anchor-ready?)
                                                      4
                                                      (if perim-tank-abduct-prio?
                                                          (if siege-in-cl? 3 4) ; pro-data: >=3 ranged cluster w/ Sieged Tank triggers Blinding Cloud ahead of perimeter Abduct
                                                          2))) ; governor-param: skip 2-unit generic bcloud when capital/Tank/Protoss Abduct is ready
                                         (or siege-in-cl? (<= (dist2 ux uy px py) bc-approach))
                                         (not (spell-point-claimed? claims 'blinding-cloud px py bc-claim-r current-frame)))
                                    score
                                    0.0))))
                           (define-values (ok? cx cy)
                             (cond
                               [(and s-ok? (or (not g-ok?) (>= s-sc g-sc)))
                                (values #t scx scy)]
                               [g-ok?
                                (values #t gcx gcy)]
                               [else
                                (values #f 0.0 0.0)]))
                           (and ok?
                                (spell-claim-point?! claims 'blinding-cloud cx cy bc-claim-r current-frame BLINDING-CLOUD-CLAIM-TTL)
                                (spell-directive tag 'viper 'blinding-cloud 'point 0 cx cy 'viper-blinding-cloud)))))
                  ;; 2. L27-P0-3 / L28-P0-3 / L29-P0-3 + Wave 40:
                  ;;    Prioritize Parasitic Bomb (`energy >= 125`, `r=8.5`, `>= 2` capital ships within `4.0t`,
                  ;;    `>= 2` air within `4.5t`, `1` Tempest/Carrier/BC at `>= 175e` w/ 0 higher-value Abduct angle,
                  ;;    OR `>= 4` Interceptors within `3.5t` strictly in `'interceptor-burn` mode) ABOVE Abduct!
                  (let* ([pbomb-air-target?
                          (lambda ([e : Any]) : Boolean
                            (or (enemy-air-capital-or-ranged? e)
                                (and (uh-flying? e)
                                     (sc2-enemy-unit-targetable? e)
                                     (not (not (memq (uh-type e) '(medivac warp-prism warp-prism-phasing))))
                                     (not entrenched-siege-nearby?)
                                     (not (enemy-aa-screen-within-11t? (uh-x e) (uh-y e))))))]
                         [pbomb-unbombed-clump-unit?
                          (lambda ([e : Any]) : Boolean
                            (and (not (uh-has-buff? e 'parasitic-bomb))
                                 (or (and (high-val-cap-ship? e)
                                          (>= (count-units-within enemy-units (uh-x e) (uh-y e) 4.0 high-val-cap-ship?) 2)) ; physics: <=4.0t high-value capital ship splash cluster
                                     (solo-175e-cap-ship? e)
                                     (and (pbomb-air-target? e)
                                          (>= (count-units-within enemy-units (uh-x e) (uh-y e) 4.5 pbomb-air-target?) 2)) ; physics: <=4.5t ranged/unscreened air splash cluster
                                     (and interceptor-burn-mode?
                                          (eq? (uh-type e) 'interceptor)
                                          (sc2-enemy-unit-targetable? e)
                                          (>= (count-units-within enemy-units (uh-x e) (uh-y e) 3.5
                                                                  (lambda ([o : Any])
                                                                    (and (eq? (uh-type o) 'interceptor)
                                                                         (sc2-enemy-unit-targetable? o))))
                                              4)))
                                 (not (any-unit-within?
                                       enemy-units (uh-x e) (uh-y e) 4.0
                                       (lambda ([d : Any])
                                         (or (eq? (uh-type d) 'parasitic-bomb-dummy)
                                             (= (safe-int (dyn-hash-ref d 'unit-type-id 0) 0) 824)
                                             (= (safe-int (dyn-hash-ref d 'type 0) 0) 824)
                                             (uh-has-buff? d 'parasitic-bomb)))))))]
                         [pbomb-eligible?
                          (lambda ([e : Any]) : Boolean
                            (and (pbomb-unbombed-clump-unit? e)
                                 (not (spell-point-claimed? claims 'parasitic-bomb-zone (uh-x e) (uh-y e) 3.5 current-frame))))]
                         [bombed-aa-at
                          (lambda ([px : Float] [py : Float])
                            (best-unit-target
                             px py 16.0 enemy-units ; physics: Tempest AA range plus collision radii
                             (lambda ([e : Any])
                               (and (enemy-air-capital-or-ranged? e)
                                    (or (uh-has-buff? e 'parasitic-bomb)
                                        (spell-point-claimed? claims 'parasitic-bomb-zone
                                                              (uh-x e) (uh-y e) 3.5 current-frame))
                                    (sc2-unit-can-attack-air? (uh-type e))))
                             (lambda ([e : Any])
                               (define sym (uh-type e))
                               (define stats (cached-unit-combat-stats sym))
                               (- (+ (safe-fl (hash-ref stats 'air-range (lambda () 0.0)) 0.0)
                                     (unit-collision-radius sym)
                                     (unit-collision-radius 'viper))
                                  (dist2 px py (uh-x e) (uh-y e))))))]
                         [pbomb-score-fn
                          (lambda ([e : Any]) : Float
                            (define d-e (dist2 ux uy (uh-x e) (uh-y e)))
                            (if (eq? (uh-type e) 'interceptor)
                                (let ([int-cnt (count-units-within enemy-units (uh-x e) (uh-y e) 3.5
                                                                   (lambda ([o : Any])
                                                                     (and (eq? (uh-type o) 'interceptor)
                                                                          (sc2-enemy-unit-targetable? o))))])
                                  (- (* 22.0 (->float int-cnt)) (* 0.01 d-e)))
                                (let ([air-cnt (count-units-within enemy-units (uh-x e) (uh-y e) 4.5 pbomb-air-target?)]
                                      [cap-cnt (if (high-val-cap-ship? e)
                                                   (count-units-within enemy-units (uh-x e) (uh-y e) 4.0 high-val-cap-ship?)
                                                   0)]
                                      [pack (aoe-radius-packing-multiplier (unit-collision-radius (uh-type e)) 3.0)])
                                  (- (+ (* 20.0 pack (->float air-cnt))
                                        (if (>= cap-cnt 2) 45.0 (if (high-val-cap-ship? e) 25.0 0.0)) ; governor-param: capital ship Parasitic Bomb priority bonus
                                        (min 100.0 (* 0.2 (uh-total-hp e))))
                                     (* 0.01 d-e)))))])
                    (or
                     (and (>= en 125.0)
                          (let-values ([(ok? tgt _w)
                                        (best-unit-target ux uy 8.5 enemy-units pbomb-eligible? pbomb-score-fn)])
                            (and ok?
                                 (spell-claim-unit?! claims 'parasitic-bomb (uh-tag tgt) current-frame UNIT-SPELL-CLAIM-TTL
                                                     #:caster-tag tag)
                                 (begin
                                   (spell-claim-point?! claims 'parasitic-bomb-zone (uh-x tgt) (uh-y tgt) 3.5 current-frame 64)
                                   (spell-directive tag 'viper 'parasitic-bomb 'unit (uh-tag tgt)
                                                    (uh-x tgt) (uh-y tgt) 'viper-parasitic-bomb)))))
                     ;; A claimed flock can still shoot. Keep reserve Vipers
                     ;; outside its firing arc instead of chasing a second
                     ;; cluster behind it. An in-range cast above still wins.
                     (let-values ([(exposed? threat depth) (bombed-aa-at ux uy)])
                       (and exposed?
                            (let-values ([(ax ay)
                                          (safe-retreat-point ux uy (list threat) home-x home-y
                                                              (+ depth (unit-collision-radius 'viper)))])
                              (spell-directive tag 'viper 'move 'kite 0 ax ay 'viper-wait-for-bomb))))
                     ;; 2b. Eliminate [8.51t .. 15.5t] deadzone at >=125e: either Abduct an in-range (<=9.0t)
                     ;;     capital ship/Colossus/Tank immediately OR approach toward 8.3t Parasitic Bomb range!
                     (and (>= en 125.0)
                          (let-values ([(pb13-ok? pb-tgt _pbw)
                                        (best-unit-target ux uy (if cap-ship-pbomb-ready? 15.5 13.0) ; physics: 15.5t capital standoff vs 13.0t air clump horizon
                                                          enemy-units pbomb-eligible? pbomb-score-fn)])
                            (and pb13-ok?
                                 (or (and excursion-backed?
                                          (not (solo-175e-cap-ship? pb-tgt))
                                          (or protoss-abduct-anchor-ready?
                                              (not (and (high-val-cap-ship? pb-tgt)
                                                        (>= (count-units-within enemy-units (uh-x pb-tgt) (uh-y pb-tgt) 4.0 high-val-cap-ship?) 2)))) ; physics: preserve >=125e for >=2 capital PBomb unless ZvP anchor ready
                                          (let* ([abduct-rng0 (sc2-spell-cast-range 'abduct 9.0)]
                                                 [abduct-r2b (if protoss-abduct-anchor-ready? (+ abduct-rng0 5.5) abduct-rng0)]) ; physics: 14.5t ZvP Protoss anchor pull vs 9.0t immediate pull
                                            (let-values ([(a-ok? a-tgt _aw)
                                                          (best-unit-target
                                                           ux uy abduct-r2b enemy-units
                                                           (lambda ([e : Any])
                                                             (define ms (uh-mode-sym e))
                                                             (and (not (unit-attr-has-any? ms SC2-UNIT-ATTR-HEROIC))
                                                                  (> (viper-abduct-weight ms) 0.0)
                                                                  (or (not (uh-flying? e))
                                                                      (eq? ms 'colossus)
                                                                      excursion-aa-backed?) ; governor-param: AA ally backing for air pull
                                                                  (not (uh-has-buff? e 'blinding-cloud))
                                                                  (not (spell-point-claimed? claims 'parasitic-bomb-zone (uh-x e) (uh-y e) 3.5 current-frame))
                                                                  (= (spell-unit-claim-count claims 'abduct (uh-tag e) current-frame) 0)))
                                                           (lambda ([e : Any])
                                                             (- (viper-abduct-weight (uh-mode-sym e))
                                                                (* 0.35 (dist2 ux uy (uh-x e) (uh-y e))))))])
                                              (and a-ok?
                                                   (spell-claim-unit?! claims 'abduct (uh-tag a-tgt) current-frame UNIT-SPELL-CLAIM-TTL
                                                                       #:caster-tag tag)
                                                   (begin
                                                     (hash-set! (spell-claims-viper-abduct-lock-frame claims)
                                                                tag (+ current-frame (sc2-spell-lockout-frames 'abduct VIPER-ABDUCT-LOCK-FRAMES)))
                                                     (spell-directive tag 'viper 'abduct 'unit (uh-tag a-tgt)
                                                                      (uh-x a-tgt) (uh-y a-tgt) 'viper-abduct))))))
                                     (let* ([tx (uh-x pb-tgt)]
                                            [ty (uh-y pb-tgt)]
                                            [dx (- tx ux)]
                                            [dy (- ty uy)]
                                            [d (max 0.01 (flsqrt (+ (* dx dx) (* dy dy))))]
                                            [step (min d (max 0.6 (- d 8.2)))] ; physics: close inside 8.3t Parasitic Bomb range
                                            [ax (clamp-coord (+ ux (* step (/ dx d))))]
                                            [ay (clamp-coord (+ uy (* step (/ dy d))))])
                                       ;; Once clear, do not step back into the same firing arc.
                                       (define-values (blocked? _enemy _depth) (bombed-aa-at ax ay))
                                       (if blocked?
                                           (spell-directive tag 'viper 'move 'kite 0 ux uy 'viper-wait-for-bomb)
                                           (spell-directive tag 'viper 'move 'move 0 ax ay 'viper-approach-parasitic-bomb)))))))
                     ;; 3. Abduct into friendly combat units (`energy >= 75`, approach up to 14.5t vs entrenched
                     ;;    Siege Tanks/PFs when allies sit within 14.5t..22.0t excursion, even when `en >= 100`!).
                     ;;    Blinding Cloud (`<= 14.5t` siege clumps) and Parasitic Bomb (`<= 13.0t` air clumps)
                     ;;    already ran above, so zero `[8.51..13.0t]` or `[12.51..15.0t]` deadzone remains.
                     (let* ([en-below-100? (< en 100.0)]
                            [standoff-breaker? (or en-below-100? cap-ship-abduct-ready? entrenched-siege-nearby? protoss-abduct-anchor-ready?)]
                            [ally-r (if standoff-breaker? 22.0 12.0)] ; physics: 22.0t standoff-excursion siege/Protoss-anchor ally pull horizon
                            [ally-min (if (or en-below-100? entrenched-siege-nearby? protoss-abduct-anchor-ready?) 2 3)]) ; governor-param: >=2 allies within pull horizon for Tank/Protoss Abduct
                       (and (>= en (sc2-spell-energy 'abduct 75.0))
                            (or excursion-backed?
                                (>= (count-units-within ally-units ux uy ally-r
                                                        (lambda ([a : Any]) (and (not (= (uh-tag a) tag)) (unit-combat-relevant? a))))
                                    ally-min))
                            (let* ([abduct-rng (sc2-spell-cast-range 'abduct 9.0)]
                                   [abduct-search-r (if (or entrenched-siege-nearby? protoss-abduct-anchor-ready?)
                                                        (+ abduct-rng 5.5)
                                                        (+ abduct-rng 4.0))]) ; physics: 14.5t perimeter Tank/Protoss-anchor pull vs 13.0t capital pull
                              (let-values ([(ok? tgt _w)
                                            (best-unit-target
                                             ux uy abduct-search-r enemy-units
                                             (lambda ([e : Any])
                                               (define ms (uh-mode-sym e))
                                               (define d-e (dist2 ux uy (uh-x e) (uh-y e)))
                                               (define max-d-e
                                                 (if (or (memq ms w52-hv-abduct-syms)
                                                         (eq? ms 'siege-tank))
                                                     (if excursion-backed? (+ abduct-rng 5.5) (+ abduct-rng 2.5)) ; physics: 14.5t standoff perimeter Tank/Thor/Capital/Protoss pull
                                                     (+ abduct-rng 4.0))) ; physics: 13.0t capital/artillery pull
                                               (and (not (unit-attr-has-any? ms SC2-UNIT-ATTR-HEROIC))
                                                    (> (viper-abduct-weight ms) 0.0)
                                                    (<= d-e max-d-e)
                                                    (or (not (uh-flying? e))
                                                        (eq? ms 'colossus)
                                                        excursion-aa-backed?) ; governor-param: AA ally backing required for air pull
                                                    (not (uh-has-buff? e 'blinding-cloud))
                                                    (not (spell-point-claimed? claims 'parasitic-bomb-zone (uh-x e) (uh-y e) 3.5 current-frame))
                                                    (= (spell-unit-claim-count claims 'abduct (uh-tag e) current-frame) 0)))
                                             (lambda ([e : Any])
                                               (define ms (uh-mode-sym e))
                                               (define d-e (dist2 ux uy (uh-x e) (uh-y e)))
                                               (define base-w (- (viper-abduct-weight ms) (* 0.35 d-e))) ; physics: pull nearest perimeter Tank first
                                               (if (and cap-ship-abduct-ready?
                                                        (>= (+ (sc2-min-cost ms 0) (sc2-gas-cost ms 0)) 250) ; physics: >= 250 resource value capital ship
                                                        (or (uh-flying? e)
                                                            (and (memq ms '(tempest carrier battlecruiser brood-lord broodlord liberator-ag)) #t)))
                                                   (+ base-w 30.0) ; governor-param: prioritize capital ship pull ahead of ground targets
                                                   base-w)))])
                                (and ok?
                                     (spell-claim-unit?! claims 'abduct (uh-tag tgt) current-frame UNIT-SPELL-CLAIM-TTL
                                                         #:caster-tag tag)
                                     (begin
                                       (hash-set! (spell-claims-viper-abduct-lock-frame claims)
                                                  tag (+ current-frame (sc2-spell-lockout-frames 'abduct VIPER-ABDUCT-LOCK-FRAMES)))
                                       (spell-directive tag 'viper 'abduct 'unit (uh-tag tgt)
                                                        (uh-x tgt) (uh-y tgt) 'viper-abduct)))))))))
                  ;; 4. W52-P1-5 / W55-P1-5B Proactive Out-of-Combat Consume: whenever energy < 165.0
                  ;;    and clear of enemy AA (>8.5t behind friendly army / >10.0t solo) with no live
                  ;;    Abduct/BC/PBomb target in range, immediately Consume a distinct healthy (HP > 350)
                  ;;    friendly Zerg structure within <=52t so 3-4 Vipers sustain >=5.0 Consume/built!
                  (or (and (< en 165.0) ; governor-param: <165.0e proactive recharge keeps 2x Abduct / BC+Abduct ready
                           (or (< en 75.0) ; physics: >=75.0e spell-ready Viper never abandons live <=16.0t high-value/air standoff excursion
                               (not (any-unit-within? enemy-units ux uy 16.0 ; physics: 16.0t standoff-excursion siege/capital target horizon
                                                      (lambda ([e : Any])
                                                        (and (sc2-enemy-unit-targetable? e)
                                                             (or (> (viper-abduct-weight (uh-mode-sym e)) 0.0)
                                                                 (uh-flying? e)))))))
                           (not (any-unit-within? all-enemies ux uy viper-consume-aa-clear-r enemy-anti-air-or-air-threat?))
                           (try-viper-safe-consume! 52.0 350.0)) ; physics: <=52.0t healthy >350 HP Zerg structure recharge
                      (and (< en 185.0) ; physics: <185.0e full-tank home top-up toward 200e Pro cadence
                           (not (any-unit-within? all-enemies ux uy 18.0 enemy-armed-combat-threat?)) ; physics: 18.0t safe-home recharge clearance
                           (try-viper-safe-consume!
                            (if (any-unit-within? all-enemies ux uy 28.0 enemy-armed-combat-threat?) 10.0 64.0) ; physics: 64.0t peacetime recharge vs 10.0t adjacent-only near combat
                            350.0)))
                  ;; 5. W68-P0-3: Immediate cast-spent (<75e) 5.0t rear pullback & ready 4.2t rear standoff behind frontline
                  (and (< en 75.0) ; physics: <75.0e Viper cannot Abduct/Cloud/PBomb
                       (any-unit-within? all-enemies ux uy 16.0 enemy-armed-combat-threat?)
                       (let-values ([(ok-r? rx ry proj)
                                     (compute-pure-caster-rear-standoff u ally-units enemy-units
                                                                        #:home-x home-x #:home-y home-y
                                                                        #:standoff-tiles CASTER-REAR-STANDOFF-SPENT-TILES)])
                         (and ok-r?
                              (> proj -4.5) ; physics: pull cast-spent Viper back to 5.0t rear standoff
                              (spell-directive tag 'viper 'move 'kite 0 rx ry 'viper-post-cast-rear-standoff))))
                  (let-values ([(ok-s? rx ry proj)
                                (compute-pure-caster-rear-standoff u ally-units enemy-units
                                                                   #:home-x home-x #:home-y home-y
                                                                   #:standoff-tiles CASTER-REAR-STANDOFF-DEFAULT-TILES)])
                    (and ok-s?
                         (or (< en 75.0) ; physics: >=75.0e spell-ready Viper stays in 6.8..16.5t standoff-excursion cast window
                             (any-unit-within? enemy-units ux uy 6.8 unit-combat-relevant?) ; physics: <=6.8t close enemy threat peel boundary
                             (not (any-unit-within? enemy-units ux uy 16.5 unit-combat-relevant?))) ; physics: 16.5t standoff-excursion horizon
                         (> proj (- 0.0 CASTER-REAR-STANDOFF-MIN-TILES)) ; physics: keep Viper >=3.5t behind frontline centroid
                         (any-unit-within? enemy-units ux uy 18.0 unit-combat-relevant?)
                         (spell-directive tag 'viper 'move 'kite 0 rx ry 'viper-rear-standoff-leash))))])]

             ;; --- CORRUPTOR ---
             [(corruptor)
              (define spray-unlock (hash-ref (spell-claims-corruptor-spray-ready-frame claims) tag (lambda () -1)))
              (define spray-ready?
                (and (not (eq? (dyn-hash-ref u 'caustic-spray-ready? #t) #f))
                     (<= (safe-int (dyn-hash-ref u 'caustic-spray-cooldown 0) 0) 0)
                     (>= current-frame spray-unlock)))
              (cond
                [(or (spellcaster-channel-protected? u) (not spray-ready?)) #f]
                [else
                 (define local-corruptor-ehp : Float
                   (for/fold ([ehp : Float 0.0])
                             ([a (in-list ally-units)]
                              #:when (and (hash? a)
                                          (eq? (uh-type a) 'corruptor)
                                          (<= (dist2 ux uy (uh-x a) (uh-y a)) 14.0))) ; physics: 14.0t coordinated Corruptor wing radius
                     (+ ehp (max 1.0 (uh-total-hp a)))))
                 (define local-aa-dps : Float
                   (for/fold ([dps : Float 0.0])
                             ([e (in-list all-enemies)]
                              #:when (and (hash? e)
                                          (<= (dist2 ux uy (uh-x e) (uh-y e)) 11.5) ; physics: 11.5t local anti-air threat fire envelope
                                          (enemy-anti-air-or-air-threat? e)))
                     (define st (cached-unit-combat-stats (uh-type e)))
                     (+ dps (max 0.0 (safe-fl (hash-ref st 'air-dps (lambda () 0.0)) 0.0)))))
                 (define corruptor-ehp-overmatch? : Boolean
                   (>= local-corruptor-ehp (* 2.5 (* local-aa-dps 6.0)))) ; governor-param: >= 2.5x 6.0s local AA DPS EHP overmatch unlocks Caustic Spray
                 (define active-air-or-col-in-weapon-11t? : Boolean
                   (any-unit-within?
                    enemy-units ux uy 11.0 ; physics: 11.0t immediate Corruptor AA combat engagement radius
                    (lambda ([e : Any])
                      (and (sc2-enemy-unit-targetable? e)
                           (not (memq (uh-type e)
                                      '(overlord overlord-transport observer observer-siege-mode
                                        overseer overseer-siege-mode interceptor parasitic-bomb-dummy)))
                           (or (uh-flying? e)
                               (eq? (uh-type e) 'colossus))))))
                 (define air-or-col-threat-near?
                   (any-unit-within? enemy-units ux uy 28.0 ; physics: 28.0t wide air/Colossus scan when Corruptors lack EHP overmatch
                                     (lambda ([e : Any])
                                       (and (sc2-enemy-unit-targetable? e)
                                            (or (uh-flying? e)
                                                (eq? (uh-type e) 'colossus))))))
                 (define aa-threat-near?
                   (any-unit-within? all-enemies ux uy 11.0 enemy-anti-air-or-air-threat?)) ; physics: 11.0t solo Corruptor AA avoidance radius
                 (and (not active-air-or-col-in-weapon-11t?)
                      (or corruptor-ehp-overmatch?
                          (and (not aa-threat-near?)
                               (not air-or-col-threat-near?)))
                      (let-values ([(ok? tgt _w)
                                    (best-unit-target
                                     ux uy 28.0 all-enemies ; physics: 28.0t structure acquisition horizon
                                     (lambda ([e : Any])
                                       (define et (uh-type e))
                                       (and (or (memq et SC2-TOWNHALL-STRUCTURE-SYMS)
                                                (memq et '(robotics-facility stargate starport factory
                                                           gateway warp-gate barracks spire greater-spire
                                                           robotics-bay fleet-beacon twilight-council
                                                           templar-archive dark-shrine forge cybernetics-core
                                                           engineering-bay armory fusion-core ghost-academy
                                                           spawning-pool roach-warren baneling-nest
                                                           hydralisk-den infestation-pit lurker-den lurker-den-mp
                                                           ultralisk-cavern evolution-chamber
                                                           pylon supply-depot supply-depot-lowered
                                                           bunker spine-crawler spore-crawler photon-cannon
                                                           missile-turret shield-battery
                                                           assimilator extractor refinery))
                                                (eq? (dyn-hash-ref e 'structure? #f) #t))
                                            #t))
                                     (lambda ([e : Any])
                                       (define et (uh-type e))
                                       (define mult
                                         (cond
                                           [(memq et SC2-TOWNHALL-STRUCTURE-SYMS) 2.8] ; governor-param: Nexus / PlanetaryFortress / TownHall top melt priority
                                           [(memq et '(fleet-beacon greater-spire fusion-core)) 2.2] ; governor-param: T3 capital air tech beacon snipe priority
                                           [(memq et '(photon-cannon missile-turret spore-crawler bunker
                                                       robotics-facility robotics-bay stargate starport factory
                                                       gateway warp-gate barracks spire))
                                            1.6] ; governor-param: active AA static defense & production facility priority
                                           [else 1.0]))
                                       (- (* mult (max 100.0 (uh-total-hp e)))
                                          (* 20.0 (dist2 ux uy (uh-x e) (uh-y e))))))])
                        (and ok?
                             (begin
                               (hash-set! (spell-claims-corruptor-spray-ready-frame claims)
                                          tag
                                          (+ current-frame CORRUPTOR-CAUSTIC-SPRAY-COOLDOWN-FRAMES))
                               (spell-directive tag 'corruptor 'caustic-spray 'unit (uh-tag tgt)
                                                (uh-x tgt) (uh-y tgt) 'corruptor-caustic-spray)))))])]

             ;; --- OVERSEER (Contaminate 1825/182, SpawnChangeling 181, Oversight 3743/1912) ---
             [(overseer overseer-siege-mode)
              ;; Use `uh-raw-type` because `uh-type` canonicalizes `'overseer-siege-mode` and
              ;; `'overlord-cocoon` to `'overseer`; raw type preserves rooted vs mobile mode!
              (define raw-sym (uh-raw-type u))
              (define is-overseer-siege? (eq? raw-sym 'overseer-siege-mode))
              (define is-overseer-mobile? (eq? raw-sym 'overseer))
              (define aa-near? (any-unit-within? all-enemies ux uy 10.8 enemy-anti-air-or-air-threat?))
              (define oversight-wanted? (eq? (dyn-hash-ref u 'oversight-desired? #f) #t))
              ;; Loop 68 C1: Map-wide cloak/burrow/stealth threat detection across ALL enemies
              ;; (excluding Creep Tumors) so Overseers never root into static Oversight while
              ;; mobile detection is needed anywhere on the map and immediately unmorph if rooted.
              (define any-enemy-cloak-or-burrow?
                (for/or : Boolean ([e (in-list all-enemies)])
                  (define raw-et (uh-raw-type e))
                  (define et (uh-type e))
                  (and (not (memq raw-et '(creep-tumor creep-tumor-burrowed creep-tumor-queen)))
                       (not (memq et '(creep-tumor creep-tumor-burrowed creep-tumor-queen)))
                       (or (and (memq raw-et '(banshee dark-templar ghost widow-mine widow-mine-burrowed
                                               lurker lurker-burrowed lurker-mp lurker-mp-burrowed
                                               roach-burrowed infestor-burrowed swarm-host-burrowed
                                               zergling-burrowed baneling-burrowed hydralisk-burrowed
                                               ravager-burrowed ultralisk-burrowed queen-burrowed drone-burrowed
                                               observer observer-siege-mode mothership))
                                #t)
                           (and (memq et '(banshee dark-templar ghost widow-mine lurker observer mothership))
                                #t)
                           (eq? (dyn-hash-ref e 'cloaked #f) #t)
                           (eq? (dyn-hash-ref e 'cloaked? #f) #t)
                           (dyn-u-burrowed-flag e)
                           (and (memv (dyn-hash-ref e 'cloak 0) '(1 2 cloaked cloaked-detected)) #t)
                           (= (safe-int (dyn-hash-ref e 'display-type 1) 1) 3)))))
              (: contam-weight (-> Any Float))
              (define (contam-weight b)
                (define bt (uh-type b))
                (cond
                  [(memq bt '(twilight-council forge cybernetics-core robotics-bay templar-archive
                              fleet-beacon dark-shrine engineering-bay armory fusion-core
                              ghost-academy barracks-techlab factory-techlab starport-techlab
                              evolution-chamber spire greater-spire infestation-pit baneling-nest
                              roach-warren spawning-pool hydralisk-den lurker-den lurker-den-mp))
                   160.0]
                  [(memq bt '(robotics-facility stargate starport factory gateway warp-gate barracks))
                   125.0]
                  [(memq bt SC2-TOWNHALL-STRUCTURE-SYMS) 90.0]
                  [else 0.0]))
              (define-values (contam-cand-ok? contam-cand _contam-w)
                (if (>= en 100.0)
                    (best-unit-target
                     ux uy 28.0 enemy-buildings
                     (lambda ([b : Any])
                       (and (> (contam-weight b) 0.0)
                            (not (uh-has-buff? b 'contaminate))
                            (= (spell-unit-claim-count claims 'contaminate (uh-tag b) current-frame) 0)))
                     (lambda ([b : Any])
                       (- (contam-weight b) (* 2.5 (dist2 ux uy (uh-x b) (uh-y b))))))
                    (values #f #f 0.0)))
              (cond
                [(or (not (or is-overseer-mobile? is-overseer-siege?))
                     (spellcaster-channel-protected? u))
                 #f]
                [(and is-overseer-siege?
                      (or aa-near? any-enemy-cloak-or-burrow? (not oversight-wanted?)))
                 (spell-directive tag raw-sym 'morph-overseer-mode 'none 0 ux uy 'overseer-unmorph-mobile-follow)]
                [else
                 (define nydus-needs-changeling?
                   (and (>= en 50.0)
                        (for/or : Boolean ([b (in-list ally-buildings)])
                          (and (hash? b) (eq? (uh-type b) 'nydus-network)))
                        (not (for/or : Boolean ([a (in-list ally-units)])
                               (and (hash? a)
                                    (memq (uh-type a) '(changeling changeling-zealot changeling-marine
                                                        changeling-marine-shield changeling-zergling
                                                        changeling-zergling-wings))
                                    #t)))))
                 (or
                  ;; 0. L59-P2 (`sc2-trn-n20`): When ally owns a Nydus Network with 0 Changelings,
                  ;;    immediately cast Spawn Changeling (`181`) for Nydus vision scouting!
                  (and nydus-needs-changeling?
                       (spell-claim-unit?! claims 'spawn-changeling tag current-frame 336 #:caster-tag tag)
                       (spell-directive tag raw-sym 'spawn-changeling 'none 0 ux uy 'overseer-changeling-nydus-vision))
                  ;; Explicit opt-in Oversight only (never when AA is near or any cloak/burrow threat is active).
                  (and oversight-wanted?
                       is-overseer-mobile?
                       (not aa-near?)
                       (not any-enemy-cloak-or-burrow?)
                       (spell-directive tag raw-sym 'morph-oversight-mode 'none 0 ux uy 'overseer-oversight-ring-watch))
                  ;; 1. Contaminate enemy upgrade / tech / production building (`en >= 125`, approach up to `22.0t`)
                  (and (>= en 125.0)
                       contam-cand-ok?
                       (let ([btag (uh-tag contam-cand)])
                         (and (spell-claim-unit?! claims 'contaminate btag current-frame 64 #:caster-tag tag)
                              (spell-directive tag raw-sym 'contaminate 'unit btag
                                               (uh-x contam-cand) (uh-y contam-cand) 'overseer-contaminate-upgrade-tech))))
                  ;; 2. Spawn Changeling (`en >= 50`, `336f` per-Overseer cooldown), held back when
                  ;;    `>= 100e` next to an uncontaminated production/tech building OR active frontline
                  ;;    combat (`<= 16t`) so Overseers preserve energy for Contaminate (`1825`)!
                  (and (>= en 50.0)
                       (not contam-cand-ok?)
                       (not (and (>= en 100.0)
                                 (any-unit-within? all-enemies ux uy 16.0 unit-combat-relevant?)))
                       (spell-claim-unit?! claims 'spawn-changeling tag current-frame 336 #:caster-tag tag)
                       (spell-directive tag raw-sym 'spawn-changeling 'none 0 ux uy 'overseer-changeling-ramp-block)))])]

             ;; --- SWARM HOST (Spawn Locusts 2704) ---
             [(swarm-host swarm-host-mp)
              (define ready?
                (and (not (spellcaster-channel-protected? u))
                     (not (eq? (dyn-hash-ref u 'locusts-ready? #t) #f))
                     (<= (safe-int (dyn-hash-ref u 'spawn-locusts-cooldown 0) 0) 0)))
              (and ready?
                   (let-values ([(ok? lx ly _s)
                                 (best-enemy-cluster
                                  ux uy 24.0 all-enemies 4.0 0.0
                                  (lambda ([cx : Float] [cy : Float] [cl : (Listof Any)])
                                    (if (spell-point-claimed? claims 'spawn-locusts cx cy 4.0 current-frame)
                                        0.0
                                        (+ (* 20.0 (->float (length cl)))
                                           (* 0.05 (sum-units-fl cl uh-total-hp))))))])
                     (and ok?
                          (spell-claim-point?! claims 'spawn-locusts lx ly 4.0 current-frame 32)
                          (spell-directive tag sym 'spawn-locusts 'point 0 lx ly 'swarm-host-locust-wave-base))))]

             ;; --- LURKER (Burrow 2108 / Unburrow 2110) ---
             [(lurker lurker-mp lurker-burrowed lurker-mp-burrowed)
              (: ground-enemy? (-> Any Boolean))
              (define (ground-enemy? e)
                (and (sc2-enemy-unit-targetable? e) (not (uh-flying? e))))
              (define raw-sym (uh-raw-type u))
              (define lurker-is-burrowed?
                (or (memq raw-sym '(lurker-burrowed lurker-mp-burrowed))
                    (eq? (dyn-hash-ref u 'burrowed #f) #t)
                    (eq? (dyn-hash-ref u 'is-burrowed #f) #t)))
              (define luz (uh-z u))
              (define cliff-ladder-ready?
                (and luz
                     (any-unit-within?
                      ally-units ux uy 11.0
                      (lambda ([a : Any])
                        (or (eq? (uh-raw-type a) 'overlord-transport)
                            (= (safe-int (dyn-hash-ref a 'unit-type-id 0) 0) 893))))
                     (any-unit-within?
                      enemy-units ux uy 16.0
                      (lambda ([e : Any])
                        (define ez (uh-z e))
                        ;; L59-P3 (`n16` fix): Strictly UPHILL enemies (`ez - luz >= 1.5`), never downhill
                        ;; once the Lurker has already been dropped on high ground!
                        (and (ground-enemy? e) ez (>= (- ez luz) 1.5))))
                     (not (any-unit-within?
                           enemy-units ux uy 9.5
                           (lambda ([e : Any])
                             (define ez (uh-z e))
                             (and (ground-enemy? e) (or (not ez) (< (- ez luz) 1.5))))))))
              (define seismic-ok? (lurker-seismic-spines-researched? researched-upgrades))
              (define lurker-burrow-rng : Float
                (if seismic-ok? 9.8 7.8)) ; physics: 8.0t base vs 10.0t Seismic Spines Lurker weapon range
              (define lurker-unburrow-rng : Float
                (if seismic-ok? 11.5 9.5)) ; physics: unburrow slack above 8.0t/10.0t Lurker weapon range
              (cond
                [(and (not lurker-is-burrowed?) (memq sym '(lurker lurker-mp)))
                 (and (not cliff-ladder-ready?)
                      (not (spellcaster-channel-protected? u))
                      (not (= (safe-int (dyn-hash-ref u 'order-ability-id 0) 0) 2108))
                      (any-unit-within? enemy-units ux uy lurker-burrow-rng ground-enemy?)
                      (spell-directive tag sym 'burrow-lurker 'none 0 ux uy 'lurker-burrow-choke-siege))]
                [else
                 (define hazard?
                   (or (any-effect-within? effects 'purification-nova ux uy 3.5 (lambda ([_ef : Any]) #t))
                       (any-effect-within? effects 'psi-storm ux uy 3.0 (lambda ([_ef : Any]) #t))
                       (any-effect-within? effects 'corrosive-bile ux uy 2.5 (lambda ([_ef : Any]) #t))))
                 (define idle-frames (safe-int (dyn-hash-ref u 'burrowed-idle-frames 0) 0))
                 (and (not (= (safe-int (dyn-hash-ref u 'order-ability-id 0) 0) 2110))
                      (or hazard?
                          cliff-ladder-ready?
                          (and (>= idle-frames 16)
                               (not (any-unit-within? enemy-units ux uy lurker-unburrow-rng ground-enemy?))))
                      (spell-directive tag sym 'unburrow-lurker 'none 0 ux uy 'lurker-unburrow-reposition))])]

             [else #f]))
         (if dir
             (values (cons dir acc) (cons tag used-tags))
             (values acc used-tags))]))))
  (reverse dirs-rev))

;; Plan #115-calibrated Zerg spellcaster micro (`queen`, `ravager`, `infestor`,
;; `viper`, `corruptor`) while preserving delta-f = 0 invariants via `claims`.
(: plan-zerg-spellcaster-micro
   (->* ((Listof Any) (Listof Any))
        (#:claims spell-claims
         #:current-frame Integer
         #:ally-buildings (Listof Any)
         #:enemy-buildings (Listof Any)
         #:effects (Listof Any)
         #:researched-upgrades (Listof Any)
         #:neural-parasite-researched? Boolean
         #:microbial-shroud-ok? Boolean
         #:microbial-shroud-energy Float
         #:home-x Float
         #:home-y Float
         #:enemy-base-x Float
         #:enemy-base-y Float
         #:inject-queen-tags (Listof Integer)
         #:exclude-tags (Listof Integer)
         #:carrier-mode Symbol
         #:perception Any)
        (Listof spell-directive)))
(define (plan-zerg-spellcaster-micro
         ally-units enemy-units
         #:claims [claims (make-spell-claims)]
         #:current-frame [current-frame 0]
         #:ally-buildings [ally-buildings '()]
         #:enemy-buildings [enemy-buildings '()]
         #:effects [effects '()]
         #:researched-upgrades [researched-upgrades '()]
         #:neural-parasite-researched? [neural-parasite-researched? #t]
         #:microbial-shroud-ok? [microbial-shroud-ok? #t]
         #:microbial-shroud-energy [microbial-shroud-energy 75.0]
         #:home-x [home-x SC2-DEFAULT-HOME-BASE-X]
         #:home-y [home-y SC2-DEFAULT-HOME-BASE-Y]
         #:enemy-base-x [enemy-base-x SC2-DEFAULT-ENEMY-BASE-X]
         #:enemy-base-y [enemy-base-y SC2-DEFAULT-ENEMY-BASE-Y]
         #:inject-queen-tags [inject-queen-tags '()]
         #:exclude-tags [exclude-tags '()]
         #:carrier-mode [carrier-mode 'auto]
         #:perception [fp #f])
  (define casters
    (for/fold ([acc : (Listof Any) '()] #:result (reverse acc))
              ([u (in-list ally-units)]
               #:when (hash? u))
      (define sym (uh-type u))
      (if (memq sym ZERG-CASTER-SYMS)
          (let ([t (uh-tag u)])
            (if (and (> t 0) (not (memv t exclude-tags)))
                (cons u acc)
                acc))
          acc)))
  (if (null? casters)
      '()
      (run-zerg-spellcaster-micro
       casters ally-units enemy-units claims current-frame
       ally-buildings enemy-buildings effects home-x home-y
       enemy-base-x enemy-base-y inject-queen-tags exclude-tags
       researched-upgrades neural-parasite-researched?
       microbial-shroud-ok? microbial-shroud-energy carrier-mode
       #:perception fp)))

;; -----------------------------------------------------------------------------
;; 7. Terran Spellcaster Patterns (Ghost, Raven, Battlecruiser)
;; -----------------------------------------------------------------------------

(: ghost-emp-target-bonus (-> Any Float))
(define (ghost-emp-target-bonus e)
  (define sym (uh-type e))
  (define sh (uh-shields e))
  (define en (uh-energy e))
  (cond
    [(not (spell-valid-for-target-attrs? 'emp-round sym en sh)) 0.0]
    [else
     (define psi? (unit-attr-has-any? sym SC2-UNIT-ATTR-PSIONIC))
     (define shielded? (or (> sh 0.0) (unit-attr-has-any? sym SC2-UNIT-ATTR-SHIELDED)))
     (define pack (aoe-radius-packing-multiplier (unit-collision-radius sym) 1.5))
     (define sh-score (if shielded? (min 100.0 sh) 0.0))
     (define psi-score (+ (if psi? 60.0 0.0) (min 100.0 en)))
     ;; W68-P0-3: Pre-contact EMP priority bonus on Protoss HT/Archon/Immortal/Stalker clumps
     (define protoss-core-bonus
       (if (and (memq sym '(high-templar archon immortal stalker))
                (or (> sh 0.0) (> en 0.0)))
           25.0 ; governor-param: prioritize Protoss HT/Archon/Immortal/Stalker opening EMP clump
           0.0))
     (* pack (+ sh-score psi-score protoss-core-bonus))]))

(: ghost-snipe-weight (-> Any Float))
(define (ghost-snipe-weight e)
  ;; Steady Targeting strictly requires 'biological and rejects Mechanical & Archon ('psionic+'massive)
  (define sym (uh-type e))
  (if (or (not (spell-valid-for-target-attrs? 'steady-targeting sym))
          (unit-attr-has-any? sym SC2-UNIT-ATTR-MECHANICAL))
      0.0
      (case sym
        [(lurker-burrowed lurker-mp-burrowed lurker lurker-mp) 130.0]
        [(viper) 128.0]
        [(ultralisk ultralisk-burrowed) 126.0]
        [(brood-lord broodlord) 125.0]
        [(infestor infestor-burrowed)
         (if (or (>= (uh-energy e) 50.0) (>= (uh-total-hp e) 110.0)) 122.0 80.0)]
        [(ravager ravager-burrowed) 105.0]
        [(high-templar ghost) 100.0]
        [(overseer overseer-siege-mode) 98.0]
        [(queen queen-burrowed) 95.0]
        [(corruptor swarm-host swarm-host-mp swarm-host-burrowed) 85.0]
        [(mutalisk marauder) 75.0]
        [else
         (if (and (<= (uh-shields e) 0.0) (>= (uh-total-hp e) 120.0)) ; physics: >=120 HP unshielded Zerg bio (Roach/etc.)
             72.0
             0.0)])))

;; Interceptor orders drew rejections even with enough Raven energy.
;; Do not aim at one or count it toward a group worth spending energy on.
(: raven-missile-target? (-> Any Boolean))
(define (raven-missile-target? e)
  (and (not (eq? (uh-type e) 'interceptor))
       (sc2-enemy-unit-targetable? e)))

(: raven-matrix-weight (-> Any Float))
(define (raven-matrix-weight e)
  ;; Interference Matrix strictly requires 'mechanical or 'psionic and not 'frenzied (rejects Ultralisk/Roach/Lurker)
  (define sym (uh-type e))
  (if (not (spell-valid-for-target-attrs? 'interference-matrix sym))
      0.0
      (case sym
        [(colossus) 130.0]
        [(siege-tank-sieged) 128.0]
        [(carrier mothership tempest) 124.0]
        [(battlecruiser) 122.0]
        [(thor thor-ap) 118.0]
        [(immortal) 114.0]
        [(infestor infestor-burrowed viper high-templar) 112.0]
        [(archon) 106.0]
        [(siege-tank liberator-ag liberator cyclone void-ray) 98.0]
        [(raven ghost warp-prism warp-prism-phasing oracle disruptor banshee) 92.0]
        [else 0.0])))

(: bc-yamato-weight (-> Any Float))
(define (bc-yamato-weight e)
  (case (uh-type e)
    [(carrier mothership) 130.0]
    [(battlecruiser) 126.0]
    [(tempest) 122.0]
    [(planetary-fortress) 120.0]
    [(thor thor-ap) 118.0]
    [(viper) 116.0]
    [(corruptor) 112.0]
    [(viking viking-fighter) 106.0]
    [(infestor archon) 102.0]
    [(high-templar) 96.0]
    [(queen) 94.0]
    [(spore-crawler) 92.0]
    [(missile-turret photon-cannon) 90.0]
    [(stalker bunker) 88.0]
    [else 0.0]))

(: terran-upgrade-ready? (-> (Listof Any) Symbol Boolean Boolean))
(define (terran-upgrade-ready? upgrades target-sym fallback-flag)
  (if (null? upgrades)
      fallback-flag
      (or fallback-flag
          (for/or : Boolean ([up (in-list upgrades)])
            (eq? (safe-sym up 'unknown) target-sym)))))

(: run-terran-spellcaster-micro
   (->* ((Listof Any) (Listof Any) (Listof Any) spell-claims Integer
         (Listof Any) (Listof Any) (Listof Any) (Listof Any) Boolean Float Float
         (Listof Integer))
        ((Option (Listof Any)) Boolean Boolean #:perception Any)
        (Listof spell-directive)))
(define (run-terran-spellcaster-micro
         caster-units ally-units enemy-units
         claims current-frame ally-buildings enemy-buildings _effects
         researched-upgrades yamato-researched? home-x home-y exclude-tags
         [precomputed-repair-targets #f]
         [ghost-cloak-researched? #t]
         [interference-matrix-researched? #t]
         #:perception [fp #f])
  ;; Loop 89 Track 2 + 89P: Bind Layer 1 `FramePerception` grid & 4.0t spatial fallback.
  (define all-enemies (if (null? enemy-buildings) enemy-units (append enemy-units enemy-buildings)))
  (parameterize ([current-spell-fp-ctx
                  (if (frame-perception? fp)
                      (spell-fp-ctx fp ally-units enemy-units all-enemies #f)
                      (current-spell-fp-ctx))]
                 [current-spell-xy-table (or (current-spell-xy-table) (make-hasheq))])
  ;; L40-P0-1d (`#918/#919`, `t15`): SC2 4.10/5.0 still requires Fusion Core `WeaponRefit`
  ;; (upgrade ID `76`, `'weapon-refit`) to unlock Battlecruiser Yamato Cannon (`401`).
  (define yamato-ok?
    (or yamato-researched?
        (for/or : Boolean ([up (in-list researched-upgrades)])
          (or (eq? (safe-sym up 'unknown) 'weapon-refit)
              (and (exact-integer? up) (= up 76))))))
  (define ghost-cloak-ok? (terran-upgrade-ready? researched-upgrades 'personal-cloaking ghost-cloak-researched?))
  ;; A match can grant Matrix at spawn or require Starport Tech Lab research.
  ;; The upgrade ID shifts between rulesets. Ability 807 only starts research.
  (define matrix-id
    (and (unbox SC2-LIVE-DATA-LOADED?)
         (hash-ref SC2-LIVE-DEFINED-UPGRADES 'interference-matrix (lambda () #f))))
  (define interference-matrix-ok?
    (and (live-ability-explicitly-present? (sc2-spell-ability-id 'interference-matrix 3747))
         (or (and (not matrix-id) interference-matrix-researched?)
             (for/or : Boolean ([up (in-list researched-upgrades)])
               (or (eq? (safe-sym up 'unknown) 'interference-matrix)
                   (and matrix-id (exact-integer? up) (= up matrix-id)))))))

  (define-values (dirs-rev _)
    (for/fold ([acc : (Listof spell-directive) '()]
               [used-tags : (Listof Integer) exclude-tags])
              ([u (in-list caster-units)])
      (define tag (if (hash? u) (uh-tag u) 0))
      (define sym (if (hash? u) (uh-type u) 'unknown))
      (cond
        [(or (<= tag 0) (memv tag used-tags) (uh-hallucination? u))
         (values acc used-tags)]
        [else
         (define ux (uh-x u))
         (define uy (uh-y u))
         (define en (uh-energy u))
         (define dir : (Option spell-directive)
           (case sym
             ;; --- GHOST ---
             [(ghost)
              (cond
                [(snipe-channel-locked? claims u current-frame) #f]
                [(spellcaster-channel-protected? u) #f]
                [else
                 ;; W4-TAC-1 + W4-TAC-5 + L30/L31/L32-P0-3 (`t04` Ghost Snipe Priority): When an unshielded
                 ;; heavy-biological Snipe target (Ultralisk/BroodLord/Lurker) is in range (<= 10t),
                 ;; evaluate Snipe BEFORE non-shield EMP regardless of energy, only casting EMP first if
                 ;; `>= 160` shields or `>= 2` shielded psionics exist; hold `snipe-danger-r = 1.8t` when
                 ;; Bio-screened OR `2.0t` when heavy-bio target is in range & Ghost cannot cloak (preserving
                 ;; `novel-62` cloak-first when Personal Cloaking is ready!), and let solo Ghosts step `2.2t`
                 ;; away/home when melee closes `< snipe-danger-r` so Ghosts land `6-8` Snipes (`2714`)!
                 (define ghost-bio-screened?
                   (>= (count-units-within
                        ally-units ux uy 5.5 ; physics: <=5.5t Bio screen behind Marines/Marauders
                        (lambda ([a : Any])
                          (and (not (= (uh-tag a) tag))
                               (not (eq? (uh-type a) 'medivac))
                               (unit-combat-relevant? a))))
                       2))
                 (define heavy-bio-target-in-10? : Boolean
                   (and (>= en 50.0)
                        (any-unit-within?
                         enemy-units ux uy 10.0
                         (lambda ([e : Any])
                           (and (not (uh-hallucination? e))
                                (<= (uh-shields e) 0.0)
                                (or (not (eq? (memq (uh-type e)
                                                    '(ultralisk ultralisk-burrowed brood-lord broodlord
                                                      lurker lurker-burrowed lurker-mp lurker-mp-burrowed
                                                      ravager ravager-burrowed viper infestor infestor-burrowed
                                                      queen queen-burrowed overseer overseer-siege-mode
                                                      corruptor swarm-host swarm-host-mp swarm-host-burrowed))
                                              #f))
                                    (and (>= (uh-total-hp e) 120.0) (> (ghost-snipe-weight e) 0.0)))
                                (< (spell-unit-claim-count claims 'steady-targeting (uh-tag e) current-frame)
                                   (unit-claim-effective-cap 'steady-targeting (uh-total-hp e) 0.0 #f #t
                                                             #:target-sym (uh-type e))))))))
                 (define ghost-can-cloak-now? : Boolean
                   (and ghost-cloak-ok?
                        (>= en 50.0)
                        (not (uh-cloaked? u))
                        (> (- current-frame (hash-ref (spell-claims-ghost-cloak-frame claims) tag (lambda () -10000))) 20)
                        (not (enemy-detector-within? enemy-units enemy-buildings ux uy 10.999))))
                 (define snipe-danger-r : Float
                   (cond
                     [ghost-bio-screened? 1.8]
                     [(and heavy-bio-target-in-10? (not ghost-can-cloak-now?)) 2.0]
                     [else 4.499]))
                 (define (enemy-snipe-interrupter? [e : Any]) : Boolean
                   (and (sc2-enemy-unit-targetable? e)
                        (not (memq (uh-type e)
                                   '(scv probe drone drone-burrowed mule larva egg
                                     overlord overlord-transport observer observer-siege-mode
                                     overseer overseer-siege-mode changeling changeling-zealot
                                     changeling-zergling changeling-zergling-wings
                                     changeling-marine changeling-marine-shield)))
                        (not (memq (uh-type e) SC2-ALL-STRUCTURE-SYMS))
                        (let ([st (cached-unit-combat-stats (uh-type e))])
                          (> (safe-fl (hash-ref st 'ground-dps (lambda () 0.0)) 0.0) 0.0))))
                 (define (enemy-melee-threat? [e : Any]) : Boolean
                   (and (sc2-enemy-unit-targetable? e)
                        (let ([st (cached-unit-combat-stats (uh-type e))])
                          (and (> (safe-fl (hash-ref st 'ground-dps (lambda () 0.0)) 0.0) 0.0)
                               (<= (safe-fl (hash-ref st 'ground-range (lambda () 0.0)) 0.0) 1.5)))))
                 (define (try-ghost-melee-step-back) : (Option spell-directive)
                   (define step-trigger-r : Float (if ghost-bio-screened? 1.8 2.0))
                   (and (>= en 50.0)
                        (let-values ([(m-hit? mx my md)
                                      (for/fold ([hit? : Boolean #f]
                                                 [bx : Float 0.0]
                                                 [by : Float 0.0]
                                                 [bd : Float step-trigger-r])
                                                ([e (in-list enemy-units)])
                                        (if (and (hash? e) (enemy-melee-threat? e))
                                            (let* ([ex (uh-x e)]
                                                   [ey (uh-y e)]
                                                   [d (dist2 ux uy ex ey)])
                                              (if (< d bd)
                                                  (values #t ex ey d)
                                                  (values hit? bx by bd)))
                                            (values hit? bx by bd)))])
                          (and m-hit?
                               (let-values ([(bsx bsy bcnt)
                                             (for/fold ([sx : Float 0.0]
                                                        [sy : Float 0.0]
                                                        [c : Integer 0])
                                                       ([a (in-list ally-units)])
                                               (if (and (hash? a)
                                                        (not (= (uh-tag a) tag))
                                                        (not (eq? (memq (uh-type a) '(marine marauder)) #f))
                                                        (<= (dist2 ux uy (uh-x a) (uh-y a)) 8.0))
                                                   (values (+ sx (uh-x a)) (+ sy (uh-y a)) (+ c 1))
                                                   (values sx sy c)))])
                                 (let* ([use-bio-anchor?
                                         (and (> bcnt 0)
                                              (> (dist2 (/ bsx (->float bcnt)) (/ bsy (->float bcnt)) mx my) md))]
                                        [ax (if use-bio-anchor? (/ bsx (->float bcnt)) ux)]
                                        [ay (if use-bio-anchor? (/ bsy (->float bcnt)) uy)]
                                        [dx0 (- ax mx)]
                                        [dy0 (- ay my)]
                                        [d0 (flsqrt (+ (* dx0 dx0) (* dy0 dy0)))]
                                        [dx1 (if (> d0 0.05) dx0 (- home-x ux))]
                                        [dy1 (if (> d0 0.05) dy0 (- home-y uy))]
                                        [d1 (flsqrt (+ (* dx1 dx1) (* dy1 dy1)))])
                                   (and (> d1 0.05)
                                        (let ([rx (max 2.0 (min 250.0 (+ ax (* 2.2 (/ dx1 d1)))))]
                                              [ry (max 2.0 (min 250.0 (+ ay (* 2.2 (/ dy1 d1)))))])
                                          (spell-directive tag 'ghost 'move 'move 0 rx ry
                                                           'ghost-melee-step-back)))))))))
                 (define heavy-bio-snipe-near?
                   (and heavy-bio-target-in-10?
                        (not (any-unit-within? enemy-units ux uy snipe-danger-r enemy-snipe-interrupter?))))
                 (define (try-ghost-emp [require-heavy-shields? : Boolean]) : (Option spell-directive)
                   (define emp-rng (sc2-spell-cast-range 'emp-round 10.0))
                   (define emp-scan-rng (+ emp-rng 1.5)) ; physics: 10.0t EMP cast + 1.5t pre-contact approach envelope (11.5t)
                   (define emp-rad (sc2-spell-effect-radius 'emp-round 1.5))
                   (define emp-claim-r (sc2-spell-claim-radius 'emp-round EMP-CLAIM-RADIUS))
                   (define emp-en (sc2-spell-energy 'emp-round 75.0))
                   (and (>= en emp-en)
                        (let-values ([(ok? ex ey _s)
                                      (best-enemy-cluster
                                       ux uy emp-scan-rng enemy-units emp-rad 0.25
                                       (lambda ([cx : Float] [cy : Float] [cl : (Listof Any)])
                                         (define-values (shield-sum energy-sum score-sum prio? sh-psi-cnt)
                                           (for/fold ([sh-s : Float 0.0]
                                                      [en-s : Float 0.0]
                                                      [sc-s : Float 0.0]
                                                      [has-p? : Boolean #f]
                                                      [sp-c : Integer 0])
                                                     ([e (in-list cl)])
                                             (define sym (uh-type e))
                                             (define esh (uh-shields e))
                                             (define een (uh-energy e))
                                             (define val (ghost-emp-target-bonus e))
                                             (define is-psi?
                                               (or (unit-attr-has-any? sym SC2-UNIT-ATTR-PSIONIC)
                                                   (not (eq? (memq sym '(high-templar sentry oracle archon infestor infestor-burrowed viper ghost raven queen)) #f))))
                                             (define p?
                                               (and (spell-valid-for-target-attrs? 'emp-round sym een esh)
                                                    is-psi?
                                                    (>= (+ een esh) 40.0)))
                                             (values (+ sh-s esh)
                                                     (+ en-s (if (> een 0.0) een 0.0))
                                                     (+ sc-s val)
                                                     (or has-p? p?)
                                                     (if (and is-psi? (> esh 0.0)) (+ sp-c 1) sp-c))))
                                         (if (and (> score-sum 0.0)
                                                  (if require-heavy-shields?
                                                      (or (>= shield-sum 160.0) (>= sh-psi-cnt 2))
                                                      (or (>= shield-sum 120.0)
                                                          (>= energy-sum 100.0)
                                                          prio?))
                                                  (not (spell-point-claimed? claims 'emp-round cx cy emp-claim-r current-frame)))
                                             score-sum
                                             0.0)))])
                          (and ok?
                               (spell-claim-point?! claims 'emp-round ex ey emp-claim-r current-frame EMP-CLAIM-TTL)
                               (spell-directive tag 'ghost 'emp-round 'point 0 ex ey 'ghost-emp)))))
                 (define (try-ghost-snipe) : (Option spell-directive)
                   (define snipe-rng (sc2-spell-cast-range 'steady-targeting 10.0))
                   (define snipe-en (sc2-spell-energy 'steady-targeting 50.0))
                   (define snipe-base (sc2-spell-base-damage 'steady-targeting SNIPE-BASE-DAMAGE))
                   (define snipe-bonus (sc2-spell-bonus-damage 'steady-targeting SNIPE-PSIONIC-BONUS))
                   (define snipe-lock (sc2-spell-lockout-frames 'steady-targeting SNIPE-CHANNEL-LOCKOUT-FRAMES))
                   (and (>= en snipe-en)
                        (not (any-unit-within? enemy-units ux uy snipe-danger-r enemy-snipe-interrupter?))
                        (let-values ([(ok? tgt _w)
                                      (best-unit-target
                                       ux uy snipe-rng enemy-units
                                       (lambda ([e : Any])
                                         (and (not (uh-hallucination? e))
                                              (> (ghost-snipe-weight e) 0.0)
                                              (< (spell-unit-claim-count claims 'steady-targeting (uh-tag e) current-frame)
                                                 (unit-claim-effective-cap 'steady-targeting (uh-total-hp e) 0.0 #f #t
                                                                           #:target-sym (uh-type e)))))
                                       (lambda ([e : Any])
                                         ;; L58-P3 (`sc2-real-t04`) + L60/L61 SC2 5.0.14+: Focus-fire multi-Snipe targets
                                         ;; (`> snipe-base` non-psionic or `> snipe-base + snipe-bonus` psionic)
                                         ;; already claimed below cap so primary target drops fast, while 1-shot targets
                                         ;; (`cap = 1`, e.g. Infestor/Viper/Ravager) still split cleanly via `< cap`!
                                         (define cur-cl (spell-unit-claim-count claims 'steady-targeting (uh-tag e) current-frame))
                                         (define one-shot-hp : Float
                                           (if (unit-attr-has-any? (uh-type e) SC2-UNIT-ATTR-PSIONIC)
                                               (+ snipe-base snipe-bonus)
                                               snipe-base))
                                         (if (and (> cur-cl 0) (> (uh-total-hp e) one-shot-hp))
                                             (+ (ghost-snipe-weight e) 12.0)
                                             (- (ghost-snipe-weight e) (* 8.0 (->float cur-cl))))))])
                          (and ok?
                               (spell-claim-unit?!
                                claims 'steady-targeting (uh-tag tgt) current-frame snipe-lock
                                #:caster-tag tag #:target-hp (uh-total-hp tgt) #:target-sym (uh-type tgt))
                               (begin
                                 (lock-ghost-snipe-channel! claims tag current-frame snipe-lock)
                                 (spell-directive tag 'ghost 'steady-targeting 'unit (uh-tag tgt)
                                                  (uh-x tgt) (uh-y tgt) 'ghost-snipe))))))
                 (define ghost-targeted-or-hurt? : Boolean
                   (or (< (uh-hp-ratio u) GHOST-HURT-HP-RATIO-MAX)
                       (eq? (dyn-hash-ref u 'targeted? #f) #t)
                       (any-unit-within?
                        enemy-units ux uy 16.0
                        (lambda ([e : Any]) (enemy-unit-targeting-tag? e tag)))))
                 (define (try-ghost-survival-cloak) : (Option spell-directive)
                   (and ghost-cloak-ok?
                        (>= en 50.0)
                        (not (uh-cloaked? u))
                        (> (- current-frame (hash-ref (spell-claims-ghost-cloak-frame claims) tag (lambda () -10000))) 20)
                        (or ghost-targeted-or-hurt?
                            (any-unit-within? enemy-units ux uy 11.0 sc2-enemy-unit-targetable?))
                        (let* ([mobile-det-near?
                                (any-unit-within?
                                 enemy-units ux uy 10.999
                                 (lambda ([e : Any])
                                   (and (memq (uh-type e) '(observer observer-siege-mode overseer overseer-siege-mode raven)) #t)))]
                               [static-det-11?
                                (or (any-unit-within?
                                     enemy-units ux uy 10.999
                                     (lambda ([e : Any])
                                       (and (memq (uh-type e) '(missile-turret photon-cannon spore-crawler)) #t)))
                                    (any-unit-within?
                                     enemy-buildings ux uy 10.999
                                     (lambda ([e : Any])
                                       (and (memq (uh-type e) '(missile-turret photon-cannon spore-crawler)) #t))))]
                               [static-det-8?
                                (or (any-unit-within?
                                     enemy-units ux uy 8.0
                                     (lambda ([e : Any])
                                       (and (memq (uh-type e) '(missile-turret photon-cannon spore-crawler)) #t)))
                                    (any-unit-within?
                                     enemy-buildings ux uy 8.0
                                     (lambda ([e : Any])
                                       (and (memq (uh-type e) '(missile-turret photon-cannon spore-crawler)) #t))))]
                               [friendly-squad-clearing?
                                (and static-det-11?
                                     (not static-det-8?)
                                     (>= (count-units-within
                                          ally-units ux uy 12.0
                                          (lambda ([a : Any])
                                            (and (not (= (uh-tag a) tag))
                                                 (not (memq (uh-type a) '(scv probe drone mule medivac raven)))
                                                 (unit-combat-relevant? a))))
                                         6))])
                          (and (not mobile-det-near?)
                               (or (not static-det-11?)
                                   friendly-squad-clearing?)))
                        (begin
                          (hash-set! (spell-claims-ghost-cloak-frame claims) tag current-frame)
                          (spell-directive tag 'ghost 'cloak-ghost 'none 0 ux uy 'ghost-cloak))))
                 (define (try-ghost-targeted-pullback) : (Option spell-directive)
                   (and ghost-targeted-or-hurt?
                        (any-unit-within? enemy-units ux uy 18.0 sc2-enemy-unit-targetable?)
                        (let-values ([(ok-t? rx ry proj)
                                      (compute-pure-caster-rear-standoff u ally-units enemy-units
                                                                         #:home-x home-x #:home-y home-y
                                                                         #:standoff-tiles GHOST-TARGETED-REAR-PULLBACK-TILES)])
                          (and ok-t?
                               (> proj -5.0) ; pro-data: pull targeted/<80% HP Ghost back to 5.5t rear standoff
                               (spell-directive tag 'ghost 'move 'kite 0 rx ry 'ghost-targeted-or-hurt-pullback)))))
                 (or
                  ;; Priority 0: Targeted or <80% HP Ghost immediately cloaks or pulls back 5.5t behind frontline!
                  (and ghost-targeted-or-hurt?
                       (or (try-ghost-survival-cloak)
                           (try-ghost-targeted-pullback)))
                  (if heavy-bio-snipe-near?
                      (or (try-ghost-emp #t)
                          (try-ghost-snipe)
                          (try-ghost-emp #f))
                      (or (try-ghost-emp #f)
                          (try-ghost-snipe)))
                  ;; 3. Ghost Cloak (W6-TAC-1 + L46-P0-1b `d12`: requires 'personal-cloaking upgrade,
                  ;;    `energy >= 50`, engaging `<= 11.0t`, no mobile enemy detector `< 11.0t`, and no
                  ;;    static enemy detector `< 11.0t` unless backed by `>= 6` combat allies actively
                  ;;    clearing outer-rim static detectors `>= 8.0t` away!)
                  (try-ghost-survival-cloak)
                  ;; 4. L31-P0-3 (`t04`): Step `2.2t` behind Marines ONLY if melee threat closes `< 1.8t`!
                  (try-ghost-melee-step-back)
                  ;; 4b. Targeted / <80% HP 5.5t rear pullback safety net
                  (try-ghost-targeted-pullback)
                  ;; 5. W68-P0-3: Immediate cast-spent (<50e) 5.0t rear pullback & ready 4.2t rear standoff behind frontline
                  (and (< en 50.0) ; physics: <50.0e Ghost cannot EMP or Snipe
                       (any-unit-within? enemy-units ux uy 16.0 unit-combat-relevant?)
                       (let-values ([(ok-r? rx ry proj)
                                     (compute-pure-caster-rear-standoff u ally-units enemy-units
                                                                        #:home-x home-x #:home-y home-y
                                                                        #:standoff-tiles CASTER-REAR-STANDOFF-SPENT-TILES)])
                         (and ok-r?
                              (> proj -4.5) ; physics: pull cast-spent Ghost back to 5.0t rear standoff
                              (spell-directive tag 'ghost 'move 'kite 0 rx ry 'ghost-post-cast-rear-standoff))))
                  (let-values ([(ok-s? rx ry proj)
                                (compute-pure-caster-rear-standoff u ally-units enemy-units
                                                                   #:home-x home-x #:home-y home-y
                                                                   #:standoff-tiles CASTER-REAR-STANDOFF-DEFAULT-TILES)])
                    (and ok-s?
                         (not (and (>= en 75.0) ; physics: >=75.0e EMP/Snipe-ready Ghost holds 7.0..15.0t standoff-excursion window
                                   (not ghost-targeted-or-hurt?)
                                   (not (any-unit-within? enemy-units ux uy 7.0 unit-combat-relevant?))
                                   (any-unit-within? enemy-units ux uy 15.0 ; physics: 15.0t Ghost EMP/Snipe standoff-excursion horizon
                                                     (lambda ([e : Any])
                                                       (or (> (uh-shields e) 0.0)
                                                           (> (uh-energy e) 0.0)
                                                           (> (ghost-snipe-weight e) 0.0))))))
                         (> proj (- 0.0 CASTER-REAR-STANDOFF-MIN-TILES)) ; physics: keep Ghost >=3.5t behind frontline centroid
                         (any-unit-within? enemy-units ux uy 18.0 unit-combat-relevant?)
                         (spell-directive tag 'ghost 'move 'kite 0 rx ry 'ghost-rear-standoff-leash))))])]

             ;; --- RAVEN ---
             [(raven)
              ;; L51-2D (`t14`) + W68-P0-3: Prioritize Interference Matrix (3747) on high-value mechanical
              ;; targets (`<= 10.5t` general = 9.0t cast + 1.5t approach, `<= 14.0t` for Colossus/SiegedTank/
              ;; Tank/Carrier/Tempest/Immortal/Disruptor/Thor/BC/LiberatorAG) FIRST when `en >= 75`, and never
              ;; spend energy below `75` on Auto-Turret while an unclaimed HV mech target is `<= 14.0t`!
              (define (raven-hv-mech-matrix-target? [e : Any]) : Boolean
                (and (memq (uh-type e)
                           '(colossus siege-tank-sieged siege-tank carrier tempest immortal disruptor
                             thor thor-ap battlecruiser mothership liberator-ag))
                     (not (uh-hallucination? e))
                     (not (uh-has-buff? e 'interference-matrix))
                     (= (spell-unit-claim-count claims 'interference-matrix (uh-tag e) current-frame) 0)
                     (> (raven-matrix-weight e) 0.0)))
              (define hv-matrix-tgt-near?
                (and interference-matrix-ok?
                     (any-unit-within? enemy-units ux uy 14.0 raven-hv-mech-matrix-target?))) ; physics: 14.0t pre-contact HV mech Matrix envelope
              (or
               ;; 1. Interference Matrix (`energy >= 75`, `<= 10.5t` general / `<= 14.0t` HV mech, 1/target)
               (and interference-matrix-ok?
                    (>= en 75.0)
                    (let-values ([(ok? tgt _w)
                                  (best-unit-target
                                   ux uy 14.0 enemy-units ; physics: 14.0t pre-contact HV mech Matrix acquisition from rear standoff
                                   (lambda ([e : Any])
                                     (and (not (uh-hallucination? e))
                                          (not (uh-has-buff? e 'interference-matrix))
                                          (= (spell-unit-claim-count claims 'interference-matrix (uh-tag e) current-frame) 0)
                                          (> (raven-matrix-weight e) 0.0)
                                          (or (<= (dist2 ux uy (uh-x e) (uh-y e)) 10.5) ; physics: 9.0t Matrix cast + 1.5t pre-contact approach
                                              (raven-hv-mech-matrix-target? e))))
                                   (lambda ([e : Any]) (raven-matrix-weight e)))])
                      (and ok?
                           (spell-claim-unit?! claims 'interference-matrix (uh-tag tgt) current-frame UNIT-SPELL-CLAIM-TTL
                                               #:caster-tag tag)
                           (spell-directive tag 'raven 'interference-matrix 'unit (uh-tag tgt)
                                            (uh-x tgt) (uh-y tgt) 'raven-interference-matrix))))
               ;; 2. Anti-Armor Missile (`energy >= 75`, targets 'armored/'massive or >= 4 clumps w/ multi-hit attackers in range)
               (and (>= en 75.0)
                    (live-ability-explicitly-present? (sc2-spell-ability-id 'anti-armor-missile 3753))
                    (let ([ally-idx (get-spell-xy-index ally-units)]
                          [enemy-idx (get-spell-xy-index enemy-units)]
                          [cached-aam-score : Float 0.0])
                      (: count-ally-pair (-> Float Float Float (Values Integer Integer)))
                      (define (count-ally-pair cx cy rad)
                        (define r2 (* rad rad))
                        (if ally-idx
                            (let ([xs (spell-xy-index-xs ally-idx)]
                                  [ys (spell-xy-index-ys ally-idx)]
                                  [us (spell-xy-index-us ally-idx)]
                                  [n (spell-xy-index-n ally-idx)])
                              (for/fold ([mc : Integer 0] [cc : Integer 0])
                                        ([i (in-range n)])
                                (define dx (- cx (flvector-ref xs i)))
                                (if (<= (flabs dx) rad)
                                    (let ([dy (- cy (flvector-ref ys i))])
                                      (if (and (<= (flabs dy) rad) (<= (+ (* dx dx) (* dy dy)) r2))
                                          (let ([a (vector-ref us i)])
                                            (values (+ mc (if (multi-hit-ally-attacker? a) 1 0))
                                                    (+ cc (if (unit-combat-relevant? a) 1 0))))
                                          (values mc cc)))
                                    (values mc cc))))
                            (values (count-units-within ally-units cx cy rad multi-hit-ally-attacker?)
                                    (count-units-within ally-units cx cy rad unit-combat-relevant?))))
                      (: count-enemy-aam-pair (-> Float Float Float (Values Integer Integer)))
                      (define (count-enemy-aam-pair cx cy rad)
                        (define r2 (* rad rad))
                        (if enemy-idx
                            (let ([xs (spell-xy-index-xs enemy-idx)]
                                  [ys (spell-xy-index-ys enemy-idx)]
                                  [us (spell-xy-index-us enemy-idx)]
                                  [n (spell-xy-index-n enemy-idx)])
                              (for/fold ([tc : Integer 0] [hc : Integer 0])
                                        ([i (in-range n)])
                                (define dx (- cx (flvector-ref xs i)))
                                (if (<= (flabs dx) rad)
                                    (let ([dy (- cy (flvector-ref ys i))])
                                      (if (and (<= (flabs dy) rad) (<= (+ (* dx dx) (* dy dy)) r2))
                                          (let ([x (vector-ref us i)])
                                            (if (raven-missile-target? x)
                                                (values (+ tc 1)
                                                        (+ hc (if (unit-attr-has-any?
                                                                   (uh-type x)
                                                                   (fxior SC2-UNIT-ATTR-ARMORED SC2-UNIT-ATTR-MASSIVE))
                                                                  1 0)))
                                                (values tc hc)))
                                          (values tc hc)))
                                    (values tc hc))))
                            (values (count-units-within enemy-units cx cy rad raven-missile-target?)
                                    (count-units-within
                                     enemy-units cx cy rad
                                     (lambda ([x : Any])
                                       (and (raven-missile-target? x)
                                            (unit-attr-has-any? (uh-type x)
                                                                (fxior SC2-UNIT-ATTR-ARMORED SC2-UNIT-ATTR-MASSIVE))))))))
                      (define-values (near-mc near-cc) (count-ally-pair ux uy 24.0)) ; physics: 11.0t AAM approach + 14.0t ally skirmish geometry
                      (and (or (>= near-mc 2) (>= near-cc 4))
                           (let-values ([(ok? tgt _w)
                                         (best-unit-target
                                          ux uy 11.0 enemy-units ; physics: 10.0t AAM cast + 1.0t standoff-excursion approach
                                          (lambda ([e : Any])
                                            (define ex (uh-x e))
                                            (define ey (uh-y e))
                                            (define esym (uh-type e))
                                            (cond
                                              [(or (not (raven-missile-target? e))
                                                   (uh-has-buff? e 'anti-armor-missile)
                                                   (spell-point-claimed? claims 'anti-armor-missile ex ey ANTI-ARMOR-CLAIM-RADIUS current-frame))
                                               #f]
                                              [else
                                               (define-values (multi-cnt combat-cnt) (count-ally-pair ex ey 14.0)) ; physics: 14.0t Viking 9t + Tempest 14t skirmish spacing
                                               (and (or (>= multi-cnt 2) (>= combat-cnt 4))
                                                    (let-values ([(clump-cnt heavy-cnt) (count-enemy-aam-pair ex ey 2.88)])
                                                      (define valid?
                                                        (or (>= clump-cnt 4)
                                                            (and (unit-attr-has-any? esym (fxior SC2-UNIT-ATTR-ARMORED SC2-UNIT-ATTR-MASSIVE))
                                                                 (or (>= heavy-cnt 2)
                                                                     (unit-attr-has-any? esym SC2-UNIT-ATTR-MASSIVE))
                                                                 (>= (+ multi-cnt combat-cnt) 4))))
                                                      (when valid?
                                                        (define pack (aoe-radius-packing-multiplier (unit-collision-radius esym) 2.88))
                                                        (set! cached-aam-score
                                                              (+ (* 18.0 pack (->float clump-cnt))
                                                                 (if (unit-attr-has-any? esym SC2-UNIT-ATTR-MASSIVE) 30.0 0.0)
                                                                 (if (unit-attr-has-any? esym SC2-UNIT-ATTR-ARMORED) 18.0 0.0)
                                                                 (* 5.0 (->float multi-cnt)))))
                                                      valid?))]))
                                          (lambda ([_e : Any]) cached-aam-score))])
                             (and ok?
                                  (spell-claim-unit?! claims 'anti-armor-missile (uh-tag tgt) current-frame ANTI-ARMOR-CLAIM-TTL
                                                      #:caster-tag tag)
                                  (spell-claim-point?! claims 'anti-armor-missile (uh-x tgt) (uh-y tgt)
                                                       ANTI-ARMOR-CLAIM-RADIUS current-frame ANTI-ARMOR-CLAIM-TTL)
                                  (spell-directive tag 'raven 'anti-armor-missile 'unit (uh-tag tgt)
                                                   (uh-x tgt) (uh-y tgt) 'raven-anti-armor-missile))))))
               ;; 3. Auto-Turret (`energy >= 50`, harass workers / melee / engaged zone;
               ;;    L54-2E: allow 50..64e Ravens to drop Auto-Turret; hold energy for Matrix only
               ;;    when `65 <= en < 125` and an unclaimed un-Matrixed HV mech target is <= 13.5t!)
               (and (>= en 50.0)
                    (or (not hv-matrix-tgt-near?)
                        (< en 65.0)
                        (>= en 125.0))
                    (let-values ([(ok? tgt _w)
                                  (best-unit-target
                                   ux uy 8.0 enemy-units
                                   (lambda ([e : Any])
                                     (or (and (memq (uh-type e) '(scv probe drone zergling zealot adept baneling dark-templar)) #t)
                                         (>= (count-units-within enemy-units (uh-x e) (uh-y e) 3.5 sc2-enemy-unit-targetable?) 2)))
                                   (lambda ([e : Any])
                                     (if (memq (uh-type e) '(scv probe drone))
                                         110.0
                                         (->float (* 20 (count-units-within enemy-units (uh-x e) (uh-y e) 3.5 sc2-enemy-unit-targetable?))))))])
                      (and ok?
                           (let* ([dx (- (uh-x tgt) ux)]
                                  [dy (- (uh-y tgt) uy)]
                                  [d (max 0.01 (flsqrt (+ (* dx dx) (* dy dy))))]
                                  [cast-d (min 2.0 (max 0.5 (- d 0.75)))]
                                  [tx (clamp-coord (+ ux (* cast-d (/ dx d))))]
                                  [ty (clamp-coord (+ uy (* cast-d (/ dy d))))])
                             (and (spell-claim-point?! claims 'auto-turret tx ty 2.5 current-frame 64)
                                  (spell-directive tag 'raven 'auto-turret 'point 0 tx ty 'raven-auto-turret))))))
                ;; 4. W68-P0-3: Immediate cast-spent (<50e/<75e) 5.0t rear pullback & ready 4.2t rear standoff behind frontline
                ;;    (yields ONLY when Raven is AA-clear detecting a cloaked/burrowed enemy like burrowed Lurker/DT!)
                (let ([aa-clear-stealth-detect?
                       (and (any-unit-within? enemy-units ux uy 18.0
                                              (lambda ([e : Any])
                                                (or (uh-cloaked? e)
                                                    (uh-burrowed? e)
                                                    (not (not (memq (uh-type e)
                                                                    '(lurker-burrowed lurker-mp-burrowed
                                                                      widow-mine-burrowed dark-templar banshee)))))))
                            (not (any-unit-within? all-enemies ux uy 16.0 enemy-anti-air-or-air-threat?)))])
                  (and (not aa-clear-stealth-detect?)
                       (or
                        (and (< en 50.0) ; sc2-constant: <50.0e Raven lacks Matrix (50e), Auto-Turret (50e), and AAM (75e)
                             (any-unit-within? enemy-units ux uy 16.0 unit-combat-relevant?)
                             (let-values ([(ok-r? rx ry proj)
                                           (compute-pure-caster-rear-standoff u ally-units enemy-units
                                                                              #:home-x home-x #:home-y home-y
                                                                              #:standoff-tiles CASTER-REAR-STANDOFF-SPENT-TILES)])
                               (and ok-r?
                                    (> proj -4.5) ; physics: pull cast-spent Raven back to 5.0t rear standoff
                                    (spell-directive tag 'raven 'move 'kite 0 rx ry 'raven-post-cast-rear-standoff))))
                        (let-values ([(ok-s? rx ry proj)
                                      (compute-pure-caster-rear-standoff u ally-units enemy-units
                                                                         #:home-x home-x #:home-y home-y
                                                                         #:standoff-tiles CASTER-REAR-STANDOFF-DEFAULT-TILES)])
                          (and ok-s?
                               (not (and (>= en 50.0) ; sc2-constant: >=50.0e Matrix/AAM-ready Raven holds 7.0..16.5t standoff/vanguard window
                                         (>= (uh-hp-ratio u) 0.65) ; physics: >=65% HP healthy excursion Raven
                                         (not (any-unit-within? enemy-units ux uy 7.0 enemy-anti-air-or-air-threat?))
                                         (or hv-matrix-tgt-near?
                                             (any-unit-within? enemy-units ux uy 16.5 ; physics: 16.5t Matrix/AAM air-vanguard approach horizon
                                                               (lambda ([e : Any])
                                                                 (and (sc2-enemy-unit-targetable? e)
                                                                      (unit-attr-has-any?
                                                                       (uh-type e)
                                                                       (fxior SC2-UNIT-ATTR-ARMORED SC2-UNIT-ATTR-MASSIVE))))))))
                               (> proj (- 0.0 CASTER-REAR-STANDOFF-MIN-TILES)) ; physics: keep Raven >=3.5t behind frontline centroid
                               (any-unit-within? enemy-units ux uy 18.0 unit-combat-relevant?)
                               (spell-directive tag 'raven 'move 'kite 0 rx ry 'raven-rear-standoff-leash)))))))]

             ;; --- BATTLECRUISER ---
             [(battlecruiser)
              (define yam-issue-ht (spell-claims-bc-yamato-issue-frame claims))
              (define yam-ready-ht (spell-claims-bc-yamato-ready-frame claims))
              (observe-bc-yamato! claims u current-frame)
              (define yam-obs-cd (safe-int (dyn-hash-ref u 'yamato-cooldown 0) 0))
              (cond
                [(spellcaster-channel-protected? u) #f]
                [else
                 (define jump-unlock (hash-ref (spell-claims-bc-jump-ready-frame claims) tag (lambda () -1)))
                 (define yam-unlock (hash-ref yam-ready-ht tag (lambda () -1)))
                 (define jump-ready?
                   (and (not (eq? (dyn-hash-ref u 'tactical-jump-ready? #t) #f))
                        (<= (safe-int (dyn-hash-ref u 'tactical-jump-cooldown 0) 0) 0)
                        (>= current-frame jump-unlock)))
                 (define yam-ready?
                   (and yamato-ok?
                        (not (eq? (dyn-hash-ref u 'yamato-ready? #t) #f))
                        (<= yam-obs-cd 0)
                        (>= current-frame yam-unlock)))
                 (or
                  ;; 1. Emergency Tactical Jump home when HP ratio < 0.32
                  (and jump-ready?
                       (< (uh-hp-ratio u) 0.32)
                       (> (dist2 ux uy home-x home-y) 12.0)
                       (begin
                         (hash-set! (spell-claims-bc-jump-ready-frame claims)
                                    tag
                                    (+ current-frame BC-TACTICAL-JUMP-COOLDOWN-FRAMES))
                         (spell-directive tag 'battlecruiser 'tactical-jump 'point 0 home-x home-y
                                          'bc-emergency-tactical-jump)))
                  ;; 2. L40-P0-1d (`t15`) + L58-P1 (`y06`): Single-emitter Yamato Cannon (`401`, `ceil(hp/240)`
                  ;;    claim cap, strictly `<= 10.0t` cast range over `all-enemies` incl. Spores/Turrets/PF/Queens!)
                  (and yam-ready?
                       (let-values ([(ok? tgt _w)
                                     (best-unit-target
                                      ux uy 10.0 all-enemies
                                      (lambda ([e : Any])
                                        (and (not (uh-hallucination? e))
                                             (< (spell-unit-claim-count claims 'yamato-cannon (uh-tag e) current-frame)
                                                (unit-claim-effective-cap 'yamato-cannon (uh-total-hp e) 0.0 #f #t))
                                             (> (bc-yamato-weight e) 0.0)))
                                      (lambda ([e : Any])
                                        (define cc (spell-unit-claim-count claims 'yamato-cannon (uh-tag e) current-frame))
                                        (- (bc-yamato-weight e) (* 15.0 (->float cc)))))])
                         (and ok?
                              (spell-claim-unit?! claims 'yamato-cannon (uh-tag tgt) current-frame 52
                                                  #:caster-tag tag #:target-hp (uh-total-hp tgt))
                              (begin
                                (hash-set! yam-issue-ht tag current-frame)
                                (hash-set! yam-ready-ht tag (+ current-frame 52))
                                (spell-directive tag 'battlecruiser 'yamato-cannon 'unit (uh-tag tgt)
                                                 (uh-x tgt) (uh-y tgt) 'bc-yamato-snipe)))))
                  ;; 3. Offensive Tactical Jump onto undefended remote worker line when healthy (>=85% HP, no threat <16)
                  (and jump-ready?
                       (>= (uh-hp-ratio u) 0.85)
                       (not (any-unit-within? all-enemies ux uy 16.0 sc2-enemy-unit-targetable?))
                       (let-values ([(ok? jx jy _s)
                                     (best-enemy-cluster
                                      ux uy 220.0 enemy-units 4.0 0.0
                                      (lambda ([cx : Float] [cy : Float] [cl : (Listof Any)])
                                        (define workers
                                          (for/sum : Integer ([e (in-list cl)])
                                            (if (memq (uh-type e) '(scv probe drone)) 1 0)))
                                        (if (and (>= workers 3)
                                                 (> (dist2 ux uy cx cy) 25.0)
                                                 (not (any-unit-within? all-enemies cx cy 11.0 enemy-anti-air-or-air-threat?))
                                                 (not (spell-point-claimed? claims 'tactical-jump cx cy 6.0 current-frame)))
                                            (->float workers)
                                            0.0)))])
                         (and ok?
                              (spell-claim-point?! claims 'tactical-jump jx jy 6.0 current-frame 64)
                              (begin
                                (hash-set! (spell-claims-bc-jump-ready-frame claims)
                                           tag
                                           (+ current-frame BC-TACTICAL-JUMP-COOLDOWN-FRAMES))
                                (spell-directive tag 'battlecruiser 'tactical-jump 'point 0 jx jy
                                                 'bc-tactical-jump-backstab))))))])]

             ;; --- MEDIVAC (Boost 2116 / Heal 386 / Low-HP Retreat) ---
             [(medivac)
              (define boost-unlock (hash-ref (spell-claims-medivac-boost-ready-frame claims) tag (lambda () -1)))
              (define boost-ready?
                (and (not (eq? (dyn-hash-ref u 'boost-ready? #t) #f))
                     (<= (safe-int (dyn-hash-ref u 'boost-cooldown 0) 0) 0)
                     (not (uh-has-buff? u 'medivac-speed-boost))
                     (>= current-frame boost-unlock)))
              (define cargo-cnt (safe-int (dyn-hash-ref u 'cargo-count 0) 0))
              (define hp-rat (uh-hp-ratio u))
              (define danger-near? (any-unit-within? all-enemies ux uy 9.5 enemy-anti-air-or-air-threat?))
              (or
               (and boost-ready?
                    (or (> cargo-cnt 0)
                        (and (< hp-rat 0.45) danger-near?)
                        (medivac-escaping-fire? u ally-units all-enemies))
                    (begin
                      (hash-set! (spell-claims-medivac-boost-ready-frame claims)
                                 tag
                                 (+ current-frame MEDIVAC-BOOST-COOLDOWN-FRAMES))
                      (spell-directive tag 'medivac 'medivac-boost 'none 0 ux uy
                                       (if (> cargo-cnt 0) 'medivac-boost-loaded-drop 'medivac-boost-rescue-evac))))
               (and (< hp-rat 0.45)
                    (= cargo-cnt 0)
                    danger-near?
                    (let-values ([(rx ry) (safe-retreat-point ux uy all-enemies home-x home-y 9.0)])
                      (spell-directive tag 'medivac 'move 'kite 0 rx ry 'medivac-retreat-low-hp-empty)))
               ;; Loop 93: Prevent unloaded Medivacs from drifting ahead over enemy AA (`<= 7.5t`)
               ;; and tether them 3.0-4.5t behind friendly Bio centroid; cap heal scan to true 4.2t
               ;; heal beam range when enemy AA is nearby so Heal never drags Medivacs over Stalkers!
               (let-values ([(bio-cnt bio-sx bio-sy)
                             (if (= cargo-cnt 0)
                                 (for/fold ([bc : Integer 0] [bsx : Float 0.0] [bsy : Float 0.0])
                                           ([a (in-list ally-units)]
                                            #:when (and (hash? a)
                                                        (memq (uh-type a) '(marine marauder ghost reaper hellbat))
                                                        (<= (dist2 ux uy (uh-x a) (uh-y a)) 16.0)))
                                   (values (add1 bc) (+ bsx (uh-x a)) (+ bsy (uh-y a))))
                                 (values 0 0.0 0.0))])
                 (define-values (near-aa? aa-x aa-y)
                   (if (and (= cargo-cnt 0) (>= bio-cnt 2))
                       (for/fold ([hit? : Boolean #f] [bx : Float 0.0] [by : Float 0.0] [bd : Float 7.51]
                                  #:result (values hit? bx by))
                                 ([e (in-list all-enemies)]
                                  #:when (and (hash? e)
                                              (not (dyn-u-snapshot-flag e))
                                              (enemy-anti-air-or-air-threat? e)))
                         (define d (dist2 ux uy (uh-x e) (uh-y e)))
                         (if (< d bd) (values #t (uh-x e) (uh-y e) d) (values hit? bx by bd)))
                       (values #f 0.0 0.0)))
                 (define pull-dir : (Option spell-directive)
                   (if (and near-aa? (>= bio-cnt 2))
                       (let* ([bcx (/ bio-sx (exact->inexact bio-cnt))]
                              [bcy (/ bio-sy (exact->inexact bio-cnt))]
                              [dx (- aa-x bcx)]
                              [dy (- aa-y bcy)]
                              [dn (max 0.1 (flsqrt (+ (* dx dx) (* dy dy))))]
                              [fux (/ dx dn)]
                              [fuy (/ dy dn)]
                              [proj (+ (* (- ux bcx) fux) (* (- uy bcy) fuy))])
                         (if (> proj -2.5)
                             (let ([tx (clamp-coord (- bcx (* 3.8 fux)))]
                                   [ty (clamp-coord (- bcy (* 3.8 fuy)))])
                               (spell-directive tag 'medivac 'move 'move 0 tx ty 'medivac-rear-tether-pull))
                             #f))
                       #f))
                 (or pull-dir
                     ;; W5-TAC-4: SC2 permits strictly 1 Medivac heal beam per target (`#:max-casters 1`)
                     (let ([heal-scan-r : Float (if danger-near? MEDIVAC-HEAL-UNDER-FIRE 5.5)])
                       (let-values ([(ok? tgt _w)
                                     (best-unit-target
                                      ux uy heal-scan-r ally-units
                                      (lambda ([a : Any])
                                        (and (not (= (uh-tag a) tag))
                                             (not (uh-hallucination? a))
                                             (spell-valid-for-target-attrs? 'heal (uh-type a))
                                             (memq (uh-type a) '(marine marauder reaper ghost hellbat scv))
                                             (< (uh-hp-ratio a) 0.92)
                                             (= (spell-unit-claim-count claims 'heal (uh-tag a) current-frame) 0)))
                                      (lambda ([a : Any])
                                        (+ (* 100.0 (- 1.0 (uh-hp-ratio a)))
                                           (case (uh-type a) [(ghost) 25.0] [(marauder) 15.0] [(marine) 12.0] [else 5.0]))))])
                         (and ok?
                              (let ([ttag (uh-tag tgt)])
                                (and (spell-claim-unit?! claims 'heal ttag current-frame 16 #:caster-tag tag #:max-casters 1)
                                     (spell-directive tag 'medivac 'heal 'unit ttag
                                                      (uh-x tgt) (uh-y tgt) 'medivac-heal-injured-bio)))))))))]

             ;; --- CYCLONE (Lock-On 2350) ---
             [(cyclone)
              (define lock-unlock (hash-ref (spell-claims-cyclone-lock-on-ready-frame claims) tag (lambda () -1)))
              (define lock-ready?
                (and (not (spellcaster-channel-protected? u))
                     (not (eq? (dyn-hash-ref u 'lock-on-ready? #t) #f))
                     (<= (safe-int (dyn-hash-ref u 'lock-on-cooldown 0) 0) 0)
                     (>= current-frame lock-unlock)))
              (: cyclone-lock-weight (-> Any Float))
              (define (cyclone-lock-weight e)
                (define base-w : Float
                  (case (uh-type e)
                    [(oracle warp-prism warp-prism-phasing medivac banshee liberator) 140.0]
                    [(void-ray phoenix tempest battlecruiser carrier corruptor overlord-transport overseer) 130.0]
                    [(stalker immortal ravager roach siege-tank colossus cyclone) 110.0]
                    [else (if (sc2-enemy-unit-targetable? e) 60.0 0.0)]))
                ;; Strictly spread 1 Lock-On per distinct target first; only stack a 2nd Lock-On
                ;; onto >=200-EHP armored targets when no unclaimed target remains in 8.2t range.
                (if (> (spell-unit-claim-count claims 'lock-on (uh-tag e) current-frame) 0)
                    (* 0.1 base-w)
                    base-w))
              (and lock-ready?
                   (let-values ([(ok? tgt _w)
                                 (best-unit-target
                                  ux uy 8.2 enemy-units
                                  (lambda ([e : Any])
                                    (define max-c (if (>= (uh-total-hp e) 200.0) 2 1))
                                    (and (sc2-enemy-unit-targetable? e)
                                         (not (uh-hallucination? e))
                                         (not (uh-has-buff? e 'lock-on))
                                         (< (spell-unit-claim-count claims 'lock-on (uh-tag e) current-frame) max-c)
                                         (> (cyclone-lock-weight e) 0.0)))
                                  cyclone-lock-weight)])
                     (and ok?
                          (let* ([ttag (uh-tag tgt)]
                                 [max-c (if (>= (uh-total-hp tgt) 200.0) 2 1)])
                            (and (spell-claim-unit?! claims 'lock-on ttag current-frame 36 #:caster-tag tag #:max-casters max-c)
                                 (begin
                                   (hash-set! (spell-claims-cyclone-lock-on-ready-frame claims)
                                              tag
                                              (+ current-frame CYCLONE-LOCK-ON-COOLDOWN-FRAMES))
                                   (spell-directive tag 'cyclone 'lock-on 'unit ttag
                                                    (uh-x tgt) (uh-y tgt) 'cyclone-lock-on-high-value)))))))]

             ;; --- SCV (Repair 3685: strictly 'mechanical units/structures) ---
             [(scv)
              (define busy-or-carrying?
                (or (eq? (dyn-hash-ref u 'constructing? #f) #t)
                    (eq? (dyn-hash-ref u 'repairing? #f) #t)
                    (> (safe-int (dyn-hash-ref u 'cargo-count 0) 0) 0)
                    (eq? (dyn-hash-ref u 'carrying? #f) #t)))
              (and (not busy-or-carrying?)
                   (let ([repair-pool (or precomputed-repair-targets
                                          (if (null? ally-buildings)
                                              ally-units
                                              (append ally-units ally-buildings)))])
                     (and (pair? repair-pool)
                          (let-values ([(ok? tgt _w)
                                        (best-unit-target
                                         ux uy (if (< current-frame 6048) 22.0 14.0) repair-pool
                                         (lambda ([a : Any])
                                           (define asym (uh-type a))
                                           (define ax (uh-x a))
                                           (define ay (uh-y a))
                                           (define max-rep-casters
                                             (case asym
                                               [(planetary-fortress) 6]
                                               [(bunker) 4]
                                               [(thor thor-ap battlecruiser siege-tank-sieged) 3]
                                               [else 2]))
                                           ;; L39-P0-1a / 1f + L41-P0-1b + L48-W2 + L64 P2 #5 (`< 4:30` 22.0t Bunker repair):
                                           ;; - Never pull SCVs to repair another SCV under active enemy combat harass (`<= 6.5t`,
                                           ;;   e.g. Adepts/Lings) or enemy worker rush (`>= 6` workers, OR `>= 3` pure workers w/ 0
                                           ;;   enemy combat units).
                                           ;; - Under a `>= 6`-worker pure worker rush (0 enemy combat units within `24t`, e.g. `r15`),
                                           ;;   ALSO suppress SCV `3685` repair of non-fortification buildings (CC/Barracks/Depot/etc.)
                                           ;;   so SCVs fight/mine instead of burning 38-47 ticks on repair -- while strictly preserving
                                           ;;   combat Mech/Siege Tank/Bunker/Planetary Fortress/Missile Turret repair (`L39-T1b`)!
                                           (define near-ew-cnt-24
                                             (count-units-within
                                              enemy-units ax ay 24.0
                                              (lambda ([e : Any])
                                                (and (memq (uh-type e) '(scv probe drone)) #t))))
                                           (define any-enemy-combat-24?
                                             (any-unit-within?
                                              enemy-units ax ay 24.0
                                              (lambda ([e : Any])
                                                (and (sc2-enemy-unit-targetable? e)
                                                     (not (memq (uh-type e) '(scv probe drone)))
                                                     (unit-combat-relevant? e)))))
                                           (define max-rep-r : Float
                                             (cond
                                               [(and (eq? asym 'bunker) (< current-frame 6048) any-enemy-combat-24?) 22.0]
                                               [(memq asym '(planetary-fortress bunker missile-turret)) 14.0]
                                               [else 10.0]))
                                           (define pure-worker-rush-noncombat-bldg-repair?
                                             (and (>= near-ew-cnt-24 6)
                                                  (not any-enemy-combat-24?)
                                                  (memq asym '(scv command-center orbital-command
                                                               barracks supply-depot supply-depot-lowered
                                                               refinery engineering-bay factory starport
                                                               armory ghost-academy fusion-core
                                                               tech-lab reactor
                                                               barracks-techlab barracks-reactor
                                                               factory-techlab factory-reactor
                                                               starport-techlab starport-reactor))))
                                           (define unsafe-scv-on-scv?
                                             (or pure-worker-rush-noncombat-bldg-repair?
                                                 (and (eq? asym 'scv)
                                                      (let ([near-combat?
                                                             (any-unit-within?
                                                              enemy-units ax ay 6.5
                                                              (lambda ([e : Any])
                                                                (and (sc2-enemy-unit-targetable? e)
                                                                     (not (memq (uh-type e) '(scv probe drone)))
                                                                     (unit-combat-relevant? e))))]
                                                            [near-ew-cnt
                                                             (count-units-within
                                                              enemy-units ax ay 14.0
                                                              (lambda ([e : Any])
                                                                (and (memq (uh-type e) '(scv probe drone)) #t)))]
                                                            [any-enemy-combat-14?
                                                             (any-unit-within?
                                                              enemy-units ax ay 14.0
                                                              (lambda ([e : Any])
                                                                (and (sc2-enemy-unit-targetable? e)
                                                                     (not (memq (uh-type e) '(scv probe drone)))
                                                                     (unit-combat-relevant? e))))])
                                                        (or near-combat?
                                                            (>= near-ew-cnt 6)
                                                            (and (>= near-ew-cnt 3)
                                                                 (not any-enemy-combat-14?)))))))
                                           (and (not (= (uh-tag a) tag))
                                                (<= (dist2 ux uy ax ay) max-rep-r)
                                                (not unsafe-scv-on-scv?)
                                                (ally-repair-target-valid? a)
                                                (not (and (frame-perception? fp)
                                                          (melee-blocks-repair? fp ux uy asym ax ay)))
                                                (< (spell-unit-claim-count claims 'repair (uh-tag a) current-frame) max-rep-casters)))
                                         (lambda ([a : Any])
                                           (+ (scv-repair-priority (uh-type a))
                                              (* 35.0 (- 1.0 (uh-hp-ratio a)))
                                              (- (* 1.5 (dist2 ux uy (uh-x a) (uh-y a)))))))])
                            (and ok?
                                 (let* ([ttag (uh-tag tgt)]
                                        [tsym (uh-type tgt)]
                                        [mcap (case tsym
                                                [(planetary-fortress) 6]
                                                [(bunker) 4]
                                                [(thor thor-ap battlecruiser siege-tank-sieged) 3]
                                                [else 2])])
                                   (and (spell-claim-unit?! claims 'repair ttag current-frame 16 #:caster-tag tag #:max-casters mcap)
                                   (spell-directive tag 'scv 'repair 'unit ttag
                                                    (uh-x tgt) (uh-y tgt) 'scv-repair-mechanical))))))))]

             [else #f]))
         (if dir
             (values (cons dir acc) (cons tag used-tags))
             (values acc used-tags))])))
  (reverse dirs-rev)))

;; Plan #115-calibrated Terran spellcaster micro (`ghost`, `raven`, `battlecruiser`)
;; enforcing Ghost `34f` Snipe channel lockout, close-range `<4.5` guard, and detector Cloak check.
(: plan-terran-spellcaster-micro
   (->* ((Listof Any) (Listof Any))
        (#:claims spell-claims
         #:current-frame Integer
         #:ally-buildings (Listof Any)
         #:enemy-buildings (Listof Any)
         #:effects (Listof Any)
         #:researched-upgrades (Listof Any)
         #:yamato-researched? Boolean
         #:ghost-cloak-researched? Boolean
         #:interference-matrix-researched? Boolean
         #:home-x Float
         #:home-y Float
         #:exclude-tags (Listof Integer)
         #:perception Any)
        (Listof spell-directive)))
(define (plan-terran-spellcaster-micro
         ally-units enemy-units
         #:claims [claims (make-spell-claims)]
         #:current-frame [current-frame 0]
         #:ally-buildings [ally-buildings '()]
         #:enemy-buildings [enemy-buildings '()]
         #:effects [effects '()]
         #:researched-upgrades [researched-upgrades '()]
         #:yamato-researched? [yamato-researched? #t]
         #:ghost-cloak-researched? [ghost-cloak-researched? #t]
         #:interference-matrix-researched? [interference-matrix-researched? #t]
         #:home-x [home-x SC2-DEFAULT-HOME-BASE-X]
         #:home-y [home-y SC2-DEFAULT-HOME-BASE-Y]
         #:exclude-tags [exclude-tags '()]
         #:perception [fp #f])
  (define-values (casters scvs dmg-units)
    (for/fold ([acc : (Listof Any) '()]
               [scv-acc : (Listof Any) '()]
               [dmgs : (Listof Any) '()]
               #:result (values (reverse acc) (reverse scv-acc) (reverse dmgs)))
              ([u (in-list ally-units)]
               #:when (hash? u))
      (define sym (uh-type u))
      (define next-dmgs (if (ally-repair-target-valid? u) (cons u dmgs) dmgs))
      (cond
        [(eq? sym 'scv)
         (let ([t (uh-tag u)])
           (if (and (> t 0) (not (memv t exclude-tags)))
               (values acc (cons u scv-acc) next-dmgs)
               (values acc scv-acc next-dmgs)))]
        [(memq sym TERRAN-CASTER-SYMS)
         (let ([t (uh-tag u)])
           (if (and (> t 0) (not (memv t exclude-tags)))
               (values (cons u acc) scv-acc next-dmgs)
               (values acc scv-acc next-dmgs)))]
        [else (values acc scv-acc next-dmgs)])))
  (define repair-targets
    (if (null? scvs)
        '()
        (for/fold ([acc : (Listof Any) dmg-units]
                   #:result acc)
                  ([b (in-list ally-buildings)]
                   #:when (hash? b))
          (if (ally-repair-target-valid? b) (cons b acc) acc))))
  (define effective-casters
    (if (and (pair? scvs) (pair? repair-targets))
        (if (null? casters) scvs (append casters scvs))
        casters))
  (if (null? effective-casters)
      '()
      (run-terran-spellcaster-micro
       effective-casters ally-units enemy-units claims current-frame
       ally-buildings enemy-buildings effects researched-upgrades
       yamato-researched? home-x home-y exclude-tags repair-targets
       ghost-cloak-researched? interference-matrix-researched?
       #:perception fp)))

;; -----------------------------------------------------------------------------
;; 8. Protoss Spellcaster Patterns (Sentry, High Templar, Oracle)
;; -----------------------------------------------------------------------------

(: ht-feedback-priority (-> Any Float))
(define (ht-feedback-priority e)
  ;; Feedback strictly requires non-structure target with energy >= 50
  (define sym (uh-type e))
  (define en (uh-energy e))
  (if (not (spell-valid-for-target-attrs? 'feedback sym en))
      0.0
      (let ([base (case sym
                    [(infestor infestor-burrowed) 200.0]
                    [(viper) 185.0]
                    [(ghost) 165.0]
                    [(medivac) 145.0]
                    [(high-templar) 130.0]
                    [(raven) 120.0]
                    [(oracle) 110.0]
                    [(queen queen-burrowed) 95.0]
                    [(sentry banshee battlecruiser mothership) 80.0]
                    [else 50.0])])
        (+ base (* 0.35 en)))))

(: force-field-splitter-target? (-> Any Boolean))
(define (force-field-splitter-target? e)
  (and (not (uh-flying? e))
       (not (memq (uh-type e) '(ultralisk ultralisk-burrowed archon colossus thor thor-ap)))
       ;; Loop 89 Track 2: Range `<= 4.5` catches range-4.0 Roaches alongside melee!
       (<= (enemy-ground-range e) 4.5)
       (sc2-enemy-unit-targetable? e)))

(: force-field-ramp-defender-target? (-> Any Boolean))
(define (force-field-ramp-defender-target? e)
  (and (not (uh-flying? e))
       (not (memq (uh-type e) '(ultralisk ultralisk-burrowed archon colossus thor thor-ap)))
       (<= (enemy-ground-range e) 6.5) ; physics: <=6.5t ground army (Marine 5t, Marauder 6t, Roach 4t, Hydra 6t, Stalker 6t)
       (sc2-enemy-unit-targetable? e)))

(: enemy-aa-dps-vs-oracle (-> Any Float))
(define (enemy-aa-dps-vs-oracle e)
  (cond
    [(not (and (hash? e)
               (not (uh-hallucination? e))
               (not (dyn-u-snapshot-flag e))
               (>= (safe-fl (dyn-hash-ref e 'build-progress 1.0) 1.0) 0.99))) ; physics: completed unit/structure required to fire
     0.0]
    [else
     (define raw (uh-raw-type e))
     (define sym (uh-type e))
     (case sym
       [(queen queen-burrowed)
        ;; The Queen's two-hit ground attack does not apply to air targets.
        (if (or (eq? raw 'queen-burrowed) (uh-burrowed? e))
            0.0
            (safe-fl (hash-ref (cached-unit-combat-stats 'queen) 'air-dps) 0.0))]
       [(spore-crawler)
        (if (eq? raw 'spore-crawler-uprooted) 0.0 24.6)] ; physics: LotV Spore Crawler 15 / 0.61s = 24.6 AA DPS
       [(missile-turret) 39.3] ; physics: LotV Missile Turret 2x12 / 0.61s = 39.3 AA DPS
       [(photon-cannon) 22.4] ; physics: LotV Photon Cannon 20 / 0.89s = 22.4 AA DPS
       [(auto-turret) 31.5] ; physics: LotV Auto-Turret 18 / 0.57s = 31.5 AA DPS
       [(bunker) 19.6] ; physics: nominal 2-Marine Bunker 19.6 AA DPS
       [(marine) 9.8] ; physics: LotV Marine 6 / 0.61s = 9.8 AA DPS
       [(hydralisk hydralisk-burrowed)
        (if (uh-burrowed? e) 0.0 20.4)] ; physics: LotV Hydralisk 12 / 0.59s = 20.4 AA DPS
       [(stalker) 13.4] ; physics: LotV Stalker 13 / 0.97s = 13.4 AA DPS
       [(phoenix) 25.3] ; physics: LotV Phoenix 2x10 vs Light / 0.79s = 25.3 AA DPS
       [(viking viking-fighter)
        (if (eq? raw 'viking-assault) 0.0 14.0)] ; physics: LotV Viking Fighter 2x10 / 1.43s = 14.0 AA DPS
       [(corruptor) 10.3] ; physics: LotV Corruptor 14 / 1.36s = 10.3 AA DPS
       [(mutalisk) 8.3] ; physics: LotV Mutalisk 9 / 1.09s = 8.3 AA DPS
       [(void-ray) 16.8] ; physics: LotV Void Ray 6 / 0.36s = 16.8 AA DPS
       [(cyclone) 22.4] ; physics: LotV Cyclone AA 22.4 DPS
       [(thor thor-ap) 27.5] ; physics: LotV Thor Javelin vs Light air 27.5 AA DPS
       [(archon) 28.0] ; physics: LotV Archon 28.0 AA DPS
       [(battlecruiser) 31.1] ; physics: LotV Battlecruiser ATS 31.1 AA DPS
       [(carrier) 29.9] ; physics: LotV Carrier 8 Interceptors 29.9 AA DPS
       [(tempest) 16.9] ; physics: LotV Tempest 30 / 1.78s = 16.9 AA DPS
       [(widow-mine-burrowed) 50.0] ; physics: LotV Sentinel Missile 160 Light air burst threat
       [else
        (safe-fl (hash-ref (cached-unit-combat-stats sym) 'air-dps (lambda () 0.0)) 0.0)])]))

(: oracle-revelation-priority-target? (-> Any Boolean))
(define (oracle-revelation-priority-target? e)
  (and (not (uh-has-buff? e 'oracle-revelation))
       (or (uh-cloaked? e)
           (uh-burrowed? e)
           (and (memq (uh-type e)
                      '(lurker-burrowed lurker-mp-burrowed widow-mine-burrowed
                        banshee ghost dark-templar))
                #t))))

(: oracle-pulsar-victim? (-> Any Boolean))
(define (oracle-pulsar-victim? e)
  (and (not (uh-flying? e))
       (sc2-enemy-unit-targetable? e)
       (or (eq? (dyn-hash-ref e 'light? #f) #t)
           (eq? (safe-sym (dyn-hash-ref e 'attribute 'unknown) 'unknown) 'light)
           (and (memq (uh-type e)
                      '(scv probe drone marine zergling baneling zealot adept
                        high-templar dark-templar ghost reaper hellion hydralisk
                        sentry widow-mine locust swarm-host))
                #t))))

(: oracle-pulsar-non-aa-victim? (-> Any Boolean))
(define (oracle-pulsar-non-aa-victim? e)
  (and (oracle-pulsar-victim? e)
       (not (enemy-anti-air-or-air-threat? e))))

(: ht-dry-for-archon? (-> Any Boolean))
(define (ht-dry-for-archon? u)
  (and (hash? u)
       (eq? (uh-type u) 'high-templar)
       (> (uh-tag u) 0)
       (not (uh-hallucination? u))
       (< (uh-energy u) 50.0)
       (not (spellcaster-channel-protected? u))))

(: run-protoss-spellcaster-micro
   (->* ((Listof Any) (Listof Any) (Listof Any) (Listof Any)
         spell-claims Integer (Listof Any) (Listof Any) (Listof Any) (Listof Any)
         Boolean Float Float Float Float Float Float (Listof (Pairof Real Real)) (Listof Integer))
        (Symbol #:perception Any #:owm-tech-entropy Real #:owm-enemy-staleness-sec Real
                #:enemy-ranged-known? Boolean #:combat-squad-active? Boolean)
        (Listof spell-directive)))
(define (run-protoss-spellcaster-micro
         caster-units friendly-hts ally-units enemy-units
         claims current-frame ally-buildings enemy-buildings effects
         researched-upgrades psi-storm-researched?
         home-x home-y natural-x natural-y enemy-base-x enemy-base-y
         choke-points exclude-tags
         [carrier-mode-arg 'auto]
         #:perception [fp #f]
         #:owm-tech-entropy [owm-tech-entropy 0.0]
         #:owm-enemy-staleness-sec [owm-enemy-staleness-sec -1.0]
         #:enemy-ranged-known? [enemy-ranged-known? #f]
         #:combat-squad-active? [combat-squad-active? #f])
  (define all-enemies (if (null? enemy-buildings) enemy-units (append enemy-units enemy-buildings)))
  (define all-allies (if (null? ally-buildings) ally-units (append ally-units ally-buildings)))
  (parameterize ([current-spell-fp-ctx
                  (if (frame-perception? fp)
                      (spell-fp-ctx fp ally-units enemy-units all-enemies all-allies)
                      (current-spell-fp-ctx))]
                 [current-spell-xy-table
                  (or (current-spell-xy-table) ((inst make-hasheq Any spell-xy-index)))])
  (define eff-carrier-mode : Symbol
    (if (eq? carrier-mode-arg 'auto)
        (spellcaster-carrier-engagement-mode ally-units enemy-units)
        carrier-mode-arg))
  (define interceptor-burn-mode? : Boolean (eq? eff-carrier-mode 'interceptor-burn))
  (define storm-ok?
    (or psi-storm-researched?
        (for/or : Boolean ([up (in-list researched-upgrades)])
          (and (memq (safe-sym up 'unknown) '(psi-storm psistorm psi-storm-tech psistorm-tech psionic-storm)) #t))))

  ;; Per-step cache for unit total-hp lookups during cluster scoring
  (define protoss-hp-cache : (Mutable-HashTable Integer Float) (make-hasheqv))
  (: protoss-cached-hp (-> Any Float))
  (define (protoss-cached-hp e)
    (define t (uh-tag e))
    (if (> t 0)
        (or (hash-ref protoss-hp-cache t (lambda () #f))
            (let ([v (uh-total-hp e)])
              (hash-set! protoss-hp-cache t v)
              v))
        (uh-total-hp e)))

  ;; Resource value for Psi Storm friendly-fire vs enemy-value trade checks
  ;; (minerals + 1.5 * gas so gas-heavy Archons/HTs/Immortals are strictly protected).
  (: storm-unit-resource-value (-> Symbol Float))
  (define (storm-unit-resource-value sym)
    (case sym
      [(archon) 550.0]
      [(high-templar) 275.0]
      [(dark-templar) 312.5]
      [(immortal) 425.0]
      [(colossus) 600.0]
      [(disruptor disruptor-phased) 375.0]
      [else (+ (exact->inexact (sc2-min-cost sym 50))
               (* 1.5 (exact->inexact (sc2-gas-cost sym 0))))]))

  ;; Fast O(1)-grid spatial query returning `(values cnt val high-val-hit? ax-sum ay-sum)`
  ;; for non-hallucinated friendly units within `radius` of `(cx, cy)`.
  (: storm-ally-ff-stats (-> Float Float Float (Values Integer Float Boolean Float Float)))
  (define (storm-ally-ff-stats cx cy radius)
    (define r2 (* radius radius))
    (define-values (fp-grid fp-inc-bldgs?) (lookup-fp-grid ally-units))
    (define cnt : Integer 0)
    (define val : Float 0.0)
    (define hv? : Boolean #f)
    (define sx : Float 0.0)
    (define sy : Float 0.0)
    (: add-ally! (-> Any Float Float Void))
    (define (add-ally! a ax ay)
      (unless (uh-hallucination? a)
        (define asym (uh-type a))
        (set! cnt (add1 cnt))
        (set! val (+ val (storm-unit-resource-value asym)))
        (when (memq asym '(archon high-templar dark-templar immortal colossus disruptor))
          (set! hv? #t))
        (set! sx (+ sx ax))
        (set! sy (+ sy ay))))
    (cond
      [fp-grid
       (dyn-fp-for-each-within
        fp-grid cx cy radius fp-inc-bldgs?
        (lambda ([a : Any] [ax : Float] [ay : Float] [_d2 : Float])
          (add-ally! a ax ay)))]
      [else
       (define idx (get-spell-xy-index ally-units))
       (if idx
           (let ([xs (spell-xy-index-xs idx)]
                 [ys (spell-xy-index-ys idx)]
                 [us (spell-xy-index-us idx)]
                 [n (spell-xy-index-n idx)]
                 [g (spell-xy-index-grid idx)])
             (if (and g (<= radius 18.0))
                 (let ([gx0 (spell-coord->cell (- cx radius))]
                       [gx1 (spell-coord->cell (+ cx radius))]
                       [gy0 (spell-coord->cell (- cy radius))]
                       [gy1 (spell-coord->cell (+ cy radius))])
                   (for* ([gx (in-range gx0 (+ gx1 1))]
                          [gy (in-range gy0 (+ gy1 1))])
                     (for ([i (in-list (hash-ref g (spell-grid-key gx gy) (lambda () '())))])
                       (define ax (flvector-ref xs i))
                       (define dx (- cx ax))
                       (when (<= (flabs dx) radius)
                         (define ay (flvector-ref ys i))
                         (define dy (- cy ay))
                         (when (and (<= (flabs dy) radius)
                                    (<= (+ (* dx dx) (* dy dy)) r2))
                           (add-ally! (vector-ref us i) ax ay))))))
                 (for ([i (in-range n)])
                   (define ax (flvector-ref xs i))
                   (define dx (- cx ax))
                   (when (<= (flabs dx) radius)
                     (define ay (flvector-ref ys i))
                     (define dy (- cy ay))
                     (when (and (<= (flabs dy) radius)
                                (<= (+ (* dx dx) (* dy dy)) r2))
                       (add-ally! (vector-ref us i) ax ay))))))
           (for ([a (in-list ally-units)] #:when (hash? a))
             (define ax (uh-x a))
             (define dx (- cx ax))
             (when (<= (flabs dx) radius)
               (define ay (uh-y a))
               (define dy (- cy ay))
               (when (and (<= (flabs dy) radius)
                          (<= (+ (* dx dx) (* dy dy)) r2))
                 (add-ally! a ax ay)))))])
    (values cnt val hv? sx sy))

  ;; Fast O(1)-grid spatial query returning `(values non-int-cnt int-cnt enemy-val raw-score)`
  ;; for living targetable enemies strictly within `storm-rad` of `(cx, cy)`.
  (: storm-enemy-point-score (-> Float Float Float (Values Integer Integer Float Float)))
  (define (storm-enemy-point-score cx cy storm-rad)
    (define r2 (* storm-rad storm-rad))
    (define-values (fp-grid fp-inc-bldgs?) (lookup-fp-grid enemy-units))
    (define ni-cnt : Integer 0)
    (define int-cnt : Integer 0)
    (define eval-sum : Float 0.0)
    (define raw-sc : Float 0.0)
    (: add-enemy! (-> Any Void))
    (define (add-enemy! e)
      (when (sc2-enemy-unit-targetable? e)
        (define esym (uh-type e))
        (cond
          [(eq? esym 'interceptor)
           (set! int-cnt (add1 int-cnt))]
          [else
           (set! ni-cnt (add1 ni-cnt))
           (set! eval-sum (+ eval-sum (storm-unit-resource-value esym)))
           (define pack (aoe-radius-packing-multiplier (unit-collision-radius esym) storm-rad))
           (define priority
             (if (memq esym '(marine marauder ghost hydralisk lurker lurker-mp
                              lurker-burrowed lurker-mp-burrowed baneling zergling))
                 15.0 ; governor-param: prioritize Bio/Hydra/Lurker opening Storm cluster
                 0.0))
           (set! raw-sc (+ raw-sc (* 35.0 pack) priority (* 0.08 (protoss-cached-hp e))))])))
    (cond
      [fp-grid
       (dyn-fp-for-each-within
        fp-grid cx cy storm-rad fp-inc-bldgs?
        (lambda ([e : Any] [_ex : Float] [_ey : Float] [_d2 : Float])
          (add-enemy! e)))]
      [else
       (define idx (get-spell-xy-index enemy-units))
       (if idx
           (let ([xs (spell-xy-index-xs idx)]
                 [ys (spell-xy-index-ys idx)]
                 [us (spell-xy-index-us idx)]
                 [n (spell-xy-index-n idx)]
                 [g (spell-xy-index-grid idx)])
             (if (and g (<= storm-rad 18.0))
                 (let ([gx0 (spell-coord->cell (- cx storm-rad))]
                       [gx1 (spell-coord->cell (+ cx storm-rad))]
                       [gy0 (spell-coord->cell (- cy storm-rad))]
                       [gy1 (spell-coord->cell (+ cy storm-rad))])
                   (for* ([gx (in-range gx0 (+ gx1 1))]
                          [gy (in-range gy0 (+ gy1 1))])
                     (for ([i (in-list (hash-ref g (spell-grid-key gx gy) (lambda () '())))])
                       (define ex (flvector-ref xs i))
                       (define dx (- cx ex))
                       (when (<= (flabs dx) storm-rad)
                         (define ey (flvector-ref ys i))
                         (define dy (- cy ey))
                         (when (and (<= (flabs dy) storm-rad)
                                    (<= (+ (* dx dx) (* dy dy)) r2))
                           (add-enemy! (vector-ref us i)))))))
                 (for ([i (in-range n)])
                   (define ex (flvector-ref xs i))
                   (define dx (- cx ex))
                   (when (<= (flabs dx) storm-rad)
                     (define ey (flvector-ref ys i))
                     (define dy (- cy ey))
                     (when (and (<= (flabs dy) storm-rad)
                                (<= (+ (* dx dx) (* dy dy)) r2))
                       (add-enemy! (vector-ref us i)))))))
           (for ([e (in-list enemy-units)] #:when (hash? e))
             (define ex (uh-x e))
             (define dx (- cx ex))
             (when (<= (flabs dx) storm-rad)
               (define ey (uh-y e))
               (define dy (- cy ey))
               (when (and (<= (flabs dy) storm-rad)
                          (<= (+ (* dx dx) (* dy dy)) r2))
                 (add-enemy! e)))))])
    (values ni-cnt int-cnt eval-sum raw-sc))

  ;; Phase A: Per-unit primary spell actions (`sentry`, `high-templar` Storm/Feedback, `oracle`)
  (define sentry-gs-ht (get-sentry-gs-table claims))
  (define disruptor-nova-ht (get-disruptor-nova-ready-table claims))
  (define oracle-rev-ht (get-oracle-rev-retreat-table claims))
  (define oracle-beam-cmd-cd-ht (get-oracle-beam-cmd-cd-table claims))
  (define high-tech-entropy? : Boolean (>= (real->double-flonum owm-tech-entropy) 0.85))
  (define own-ready-nexuses : (Listof Any)
    (for/list : (Listof Any)
              ([b (in-list ally-buildings)]
               #:when (and (hash? b)
                           (eq? (uh-type b) 'nexus)
                           (>= (safe-fl (dyn-hash-ref b 'build-progress 1.0) 1.0) 0.99)))
      b))
  (define under-home-nexus-attack? : Boolean
    (and (pair? own-ready-nexuses)
         (for/or : Boolean ([nx (in-list own-ready-nexuses)])
           (any-unit-within? enemy-units (uh-x nx) (uh-y nx) 22.0 unit-combat-relevant?))))
  (define disruptor-nova-cd-frames : Integer
    (sc2-spell-cooldown-frames 'purification-nova 480))
  (: ready-75e-sentry-unit? (-> Any Boolean))
  (define (ready-75e-sentry-unit? au)
    (and (hash? au)
         (eq? (uh-type au) 'sentry)
         (> (uh-tag au) 0)
         (not (uh-hallucination? au))
         (>= (uh-energy au) SC2-SENTRY-GUARDIAN-SHIELD-ENERGY)))
  (define list-75e-sentry-cnt : Integer
    (for/sum : Integer ([au (in-list ally-units)])
      (if (ready-75e-sentry-unit? au) 1 0)))
  (define-values (dirs-rev used-tags)
    (parameterize ([current-spell-xy-table
                    (or (current-spell-xy-table) ((inst make-hasheq Any spell-xy-index)))])
    (for/fold ([acc : (Listof spell-directive) '()]
               [used : (Listof Integer) exclude-tags])
              ([u (in-list caster-units)])
      (define tag (if (hash? u) (uh-tag u) 0))
      (define sym (if (hash? u) (uh-type u) 'unknown))
      (cond
        [(or (<= tag 0) (memv tag used) (uh-hallucination? u))
         (values acc used)]
        [else
         (define ux (uh-x u))
         (define uy (uh-y u))
         (define en (uh-energy u))
         (define sh (uh-shields u))
         (define dir : (Option spell-directive)
           (case sym
             ;; --- SENTRY ---
             [(sentry)
              (define (near-home-or-nat-18? [px : Float] [py : Float]) : Boolean
                (or (<= (dist2 px py home-x home-y) 18.0) ; physics: <=18.0t Main base ramp/choke defense perimeter
                    (<= (dist2 px py natural-x natural-y) 18.0) ; physics: <=18.0t Natural base ramp/choke defense perimeter
                    (for/or : Boolean ([nx (in-list own-ready-nexuses)])
                      (<= (dist2 px py (uh-x nx) (uh-y nx)) 18.0))
                    (for/or : Boolean ([cp (in-list choke-points)])
                      (let ([cpx (real->double-flonum (car cp))]
                            [cpy (real->double-flonum (cdr cp))])
                        (and (<= (dist2 px py cpx cpy) 6.0) ; physics: <=6.0t from map choke center
                             (or (<= (dist2 cpx cpy home-x home-y) 22.0)
                                 (<= (dist2 cpx cpy natural-x natural-y) 22.0)))))))
              (define sentry-at-home-choke? : Boolean (near-home-or-nat-18? ux uy))
              (define gs-already-active? : Boolean
                (or (uh-has-buff? u 'guardian-shield)
                    (any-effect-within? effects 'guardian-shield ux uy 7.5 effect-friendly?) ; physics: avoid overlapping 4.5t+4.5t=9.0t friendly Guardian Shield bubbles
                    (any-unit-within? ally-units ux uy 4.2 ; physics: 4.5t active friendly Guardian Shield overlap
                                      (lambda ([a : Any]) (uh-has-buff? a 'guardian-shield)))))
              (define ally-near-5? : Boolean
                (any-unit-within? ally-units ux uy 5.0 (sentry-gs-combat-ally? tag))) ; physics: >=1 other combat ally inside/entering 4.5t aura
              (define combat-allies-in-9t : (Listof Any)
                (for/list : (Listof Any)
                          ([a (in-list ally-units)]
                           #:when (and ((sentry-gs-combat-ally? tag) a)
                                       (<= (dist2 ux uy (uh-x a) (uh-y a)) 9.0))) ; physics: <=9.0t allied frontline cohort covered by Sentry GS step
                  a))
              (define engaged-3-allies-in-11t? : Boolean
                (and (>= (length combat-allies-in-9t) 3) ; governor-param: >=3 allied combat units engaged by ranged fire
                     (or (any-unit-within? all-enemies ux uy 11.0 ; physics: <=11.0t enemy ranged attacker engaging Sentry/cohort
                                           (lambda ([e : Any])
                                             (or (sentry-gs-ranged-attacker? e)
                                                 (sentry-gs-high-burst-threat? e))))
                         (>= (for/sum : Integer ([a (in-list combat-allies-in-9t)])
                               (if (any-unit-within? all-enemies (uh-x a) (uh-y a) 11.0 ; physics: <=11.0t enemy ranged fire hitting allied combat unit
                                                     (lambda ([e : Any])
                                                       (or (sentry-gs-ranged-attacker? e)
                                                           (sentry-gs-high-burst-threat? e))))
                                   1 0))
                             3)))) ; governor-param: >=3 allied combat units within 11.0t of enemy ranged attackers
              (define ranged-14-cnt : Integer
                (count-units-within enemy-units ux uy 14.0 sentry-gs-ranged-attacker?)) ; physics: <=14.0t pre-impact ranged combat cohort horizon
              (define burst-14? : Boolean
                (any-unit-within? all-enemies ux uy 14.0 sentry-gs-high-burst-threat?)) ; physics: <=14.0t high-burst ranged threat horizon
              (define cohort-ranged-14? : Boolean
                (or (>= ranged-14-cnt 2)
                    burst-14?
                    (and ally-near-5?
                         (any-unit-within?
                          ally-units ux uy 5.0
                          (lambda ([a : Any])
                            (and ((sentry-gs-combat-ally? tag) a)
                                 (or (>= (count-units-within enemy-units (uh-x a) (uh-y a) 14.0 sentry-gs-ranged-attacker?) 2)
                                     (any-unit-within? all-enemies (uh-x a) (uh-y a) 14.0 sentry-gs-high-burst-threat?))))))))
              (define defer-gs-for-150e-archon-tank? : Boolean
                (and (>= en 150.0) ; physics: >=150.0e affords both Hallucination Archon soak (75e) + GS reserve (75e)
                     (not (any-unit-within? all-enemies ux uy 11.5 ; physics: outside 11.5t immediate volley allows pre-fight Hallucination Archon first
                                            (lambda ([e : Any])
                                              (or (sentry-gs-ranged-attacker? e)
                                                  (sentry-gs-high-burst-threat? e)))))
                     (any-unit-within? enemy-units ux uy 16.0 ; physics: 16.0t heavy siege/armored approach soak window
                                       (lambda ([e : Any])
                                         (and (memq (uh-type e) '(siege-tank siege-tank-sieged immortal thor thor-ap
                                                                  marauder colossus lurker-burrowed lurker-mp-burrowed
                                                                  disruptor widow-mine widow-mine-burrowed))
                                              #t)))))
              (or
               ;; 1. Pre-impact Guardian Shield (r=4.5t ttl=246f: >=1 other combat ally <=5.0t or >=3 engaged allies in <=11.0t,
               ;;    W51-P1-3: fires cleanly whenever ranged enemies are within <=14.0t of Sentry or allied cohort)
               (and (>= en SC2-SENTRY-GUARDIAN-SHIELD-ENERGY)
                    (not gs-already-active?)
                    (or (and engaged-3-allies-in-11t?
                             (not defer-gs-for-150e-archon-tank?))
                        (and ally-near-5?
                             (or (>= (count-units-within enemy-units ux uy 11.5 sentry-gs-ranged-attacker?) 2) ; physics: 11.5t pre-impact trigger (1.5t ahead of Stim Marine volley)
                                 (any-unit-within? enemy-units ux uy 7.5 ; physics: <=7.5t active ranged weapon fire from >=2-supply combat unit
                                                   (lambda ([e : Any])
                                                     (and (sentry-gs-ranged-attacker? e)
                                                          (not (memq (uh-type e) '(marine reaper))))))
                                 (any-unit-within? all-enemies ux uy 11.5 sentry-gs-high-burst-threat?)
                                 (any-unit-within? enemy-units ux uy 13.5 ; physics: <=13.5t pre-impact trigger vs long-range Tempest/Tank/Colossus/Stalker volleys
                                                   (lambda ([e : Any])
                                                     (and (sentry-gs-ranged-attacker? e)
                                                          (and (memq (uh-type e) '(tempest siege-tank siege-tank-sieged colossus stalker blink-stalker)) #t))))
                                 (and (any-unit-within? enemy-units ux uy 11.5 ; physics: lead Hydralisk of >=2-unit ranged pack entering 11.5t
                                                        (lambda ([e : Any])
                                                          (and (sentry-gs-ranged-attacker? e)
                                                               (eq? (uh-type e) 'hydralisk))))
                                      (>= (count-units-within enemy-units ux uy 14.5 sentry-gs-ranged-attacker?) 2))
                                 (and cohort-ranged-14?
                                      (not defer-gs-for-150e-archon-tank?)))))
                    (spell-claim-point?! claims 'guardian-shield ux uy
                                         (flmax GUARDIAN-SHIELD-CLAIM-RADIUS 7.5) current-frame GUARDIAN-SHIELD-CLAIM-TTL)
                    (begin
                      (set-spell-claims-last-guardian-shield-frame! claims current-frame)
                      (hash-set! sentry-gs-ht tag current-frame)
                      (spell-directive tag 'sentry 'guardian-shield 'none 0 ux uy 'sentry-guardian-shield)))
               ;; 2. Force Field (`energy >= 50`, `~27f` PER-SENTRY post-GS stagger; includes defensive
               ;;    Main/Natural ramp/choke block vs `<= 6.5t`-range Marine/Marauder/Roach/Hydra pushes!
               ;;    W51-P1-3: open-field 50..74.9e Sentry facing >=2 ranged threats without close melee dive holds for 75e GS!)
               (let* ([last-self-gs (hash-ref sentry-gs-ht tag (lambda () -10000))]
                      [gs-stagger-ok? (or (< last-self-gs 0)
                                          (< current-frame last-self-gs)
                                          (>= (- current-frame last-self-gs) SENTRY-FORCE-FIELD-POST-GS-DELAY-FRAMES))]
                      [hold-ff-for-gs-75e?
                       (and (< en SC2-SENTRY-GUARDIAN-SHIELD-ENERGY)
                            (not sentry-at-home-choke?)
                            (not gs-already-active?)
                            (or ally-near-5? (>= (length combat-allies-in-9t) 3)) ; governor-param: >=3 cohort allies also holds 50..74e for GS
                            (or (>= ranged-14-cnt 2) burst-14? engaged-3-allies-in-11t?)
                            (not (any-unit-within? enemy-units ux uy 6.5 ; physics: <=6.5t melee dive keeps emergency ForceField wall
                                                   (lambda ([e : Any])
                                                     (and (sc2-enemy-unit-targetable? e)
                                                          (not (enemy-ranged-threat? e)))))))])
                 (and (>= en SC2-SENTRY-FORCE-FIELD-ENERGY)
                      gs-stagger-ok?
                      (not hold-ff-for-gs-75e?)
                      (let-values ([(ok? mx my _s)
                                    (best-enemy-cluster
                                     ux uy 10.5 enemy-units 3.5 0.0
                                     (lambda ([_cx : Float] [_cy : Float] [cl : (Listof Any)])
                                       (define home-def-ff? (or sentry-at-home-choke? (near-home-or-nat-18? _cx _cy)))
                                       (define mcnt
                                         (count-units-within
                                          cl _cx _cy 3.5
                                          (if home-def-ff? force-field-ramp-defender-target? force-field-splitter-target?)))
                                       (define cd (dist2 ux uy _cx _cy))
                                       (if (or (>= mcnt 3)
                                               (and (>= mcnt 2) (<= cd (if home-def-ff? 8.5 6.5)))) ; physics: <=8.5t ramp block vs <=6.5t open-field split
                                           (->float mcnt)
                                           0.0)))])
                        (and ok?
                             (let* ([dx (- ux mx)]
                                    [dy (- uy my)]
                                    [d (max 0.01 (flsqrt (+ (* dx dx) (* dy dy))))])
                               (for/or : (Option spell-directive) ([off (in-list '(1.6 0.8 0.0 -0.8 -1.6))]) ; physics: front-edge wall or mid/rear-ball split when allies engage front row
                                 (define fx (clamp-coord (+ mx (* off (/ dx d)))))
                                 (define fy (clamp-coord (+ my (* off (/ dy d)))))
                                 (define ally-trapped?
                                   (any-unit-within? ally-units fx fy 1.799
                                                     (lambda ([a : Any])
                                                       (and (not (uh-flying? a))
                                                            (not (memq (uh-type a) '(adept-phase-shift disruptor-phased))))))) ; physics: intangible shades/novas phase through Force Fields
                                 (define existing-ff?
                                   (any-effect-within? effects 'force-field fx fy 2.2 (lambda ([_e : Any]) #t)))
                                 (and (<= (dist2 ux uy fx fy) 9.0)
                                      (not ally-trapped?)
                                      (not existing-ff?)
                                      (spell-claim-point?! claims 'force-field fx fy FORCE-FIELD-CLAIM-RADIUS current-frame FORCE-FIELD-CLAIM-TTL)
                                      (spell-directive tag 'sentry 'force-field 'point 0 fx fy 'sentry-force-field))))))))
               ;; 3. Hallucination Archon (tank soak vs siege/armored/combat <= 16.0t) /
               ;;    Peacetime air-recon scout (>= 155.0s, 0 armed enemies <= 20.0t, 2016f / 90s Pro cooldown,
               ;;    W51-P1-3: strict 75e GuardianShield reserve ahead of Hallucination whenever ranged <=16.0t or active commit/home-defense!)
               (and (>= en 75.0)
                    (let* ([last-halluc-f (spell-claims-last-hallucination-phoenix-frame claims)]
                           [peacetime-recon-cd-ok?
                            (>= (- current-frame last-halluc-f) 2016)] ; pro-data: 90.0s (2016f, Pro 88.7s) peacetime Hallucination: Oracle (2114) cadence
                           [entropy-phoenix-ready?
                            (and high-tech-entropy?
                                 (> (- current-frame last-halluc-f)
                                    (SC2-SECONDS->FRAMES 25.0)))]
                           [ready-75e-sentry-cnt
                            (max list-75e-sentry-cnt
                                 (count-units-within ally-units ux uy 28.0 ready-75e-sentry-unit?))] ; physics: 28.0t local army Sentry pool
                           [ranged-known-now?
                            (or enemy-ranged-known?
                                (any-unit-within? all-enemies ux uy 250.0 enemy-ranged-threat?))]
                           [enemy-combat-16?
                            (any-unit-within? enemy-units ux uy 16.0
                                              (lambda ([e : Any])
                                                (and (sc2-enemy-unit-targetable? e)
                                                     (unit-combat-relevant? e))))]
                           [armed-enemy-20?
                            (or under-home-nexus-attack?
                                enemy-combat-16?
                                (any-unit-within? all-enemies ux uy 20.0 enemy-armed-combat-threat?) ; physics: 20.0t peacetime armed-enemy clearance
                                (>= (count-units-within
                                     enemy-units ux uy 20.0
                                     (lambda ([e : Any])
                                       (and (not (uh-snapshot? e))
                                            (not (not (memq (uh-type e) '(scv probe drone)))))))
                                    3))] ; physics: >=3 enemy workers within 20.0t = worker rush
                           [enemy-ranged-16?
                            (any-unit-within? all-enemies ux uy 16.0 ; physics: 16.0t ranged combat approach horizon
                                              (lambda ([e : Any])
                                                (and (sc2-enemy-unit-targetable? e)
                                                     (or (sentry-gs-ranged-attacker? e)
                                                         (sentry-gs-high-burst-threat? e)
                                                         (enemy-ranged-threat? e)))))]
                           [gs-active-45?
                            (or (uh-has-buff? u 'guardian-shield)
                                (any-effect-within? effects 'guardian-shield ux uy 4.5 effect-friendly?) ; physics: 4.5t Guardian Shield aura
                                (any-unit-within? ally-units ux uy 4.5 ; physics: 4.5t Guardian Shield aura
                                                  (lambda ([a : Any]) (uh-has-buff? a 'guardian-shield))))]
                           [active-home-defense?
                            (or under-home-nexus-attack?
                                (and armed-enemy-20? sentry-at-home-choke?))]
                           [gs-reserve-halluc-ok?
                            (or (and (not ranged-known-now?)
                                     (not enemy-ranged-16?)
                                     (not combat-squad-active?)
                                     (not active-home-defense?))
                                (and (not enemy-ranged-16?)
                                     (not combat-squad-active?)
                                     (not active-home-defense?)
                                     (>= ready-75e-sentry-cnt 2)) ; governor-param: >=2 >=75e peacetime Sentries keeps 1 GuardianShield reserved
                                (>= en 150.0))] ; physics: >=150e leaves 75e GuardianShield reserve on Sentry
                           [peacetime-recon-energy-ok?
                            (and gs-reserve-halluc-ok?
                                 (or (>= en 100.0) ; physics: >=100.0e solo Sentry leaves >=25.0e regenerating toward ForceField/GS
                                     (and (>= en 75.0)
                                          (not combat-squad-active?)
                                          (>= ready-75e-sentry-cnt 2))))]
                           [owm-stale-75s?
                            (let ([st-sec (real->double-flonum owm-enemy-staleness-sec)])
                              (or (< st-sec 0.0) (> st-sec 75.0)))] ; pro-data: >75.0s OWM enemy main/natural staleness trigger
                           [def-energy-reserve
                            (cond
                              [(and (or enemy-ranged-16? combat-squad-active? active-home-defense?)
                                    (not gs-active-45?))
                               SC2-SENTRY-GUARDIAN-SHIELD-ENERGY] ; physics: 75.0e strict Guardian Shield reserve
                              [active-home-defense?
                               SC2-SENTRY-FORCE-FIELD-ENERGY] ; physics: 50.0e Force Field reserve during active home defense once GS active
                              [else 0.0])]
                           [combat-halluc-gs-ok?
                            (>= en (+ 75.0 def-energy-reserve))] ; physics: 75.0e Hallucination + defensive GS/FF reserve
                           [heavy-siege-armored-16?
                            (any-unit-within?
                             enemy-units ux uy 16.0
                             (lambda ([e : Any])
                               (and (memq (uh-type e) '(siege-tank siege-tank-sieged immortal thor thor-ap
                                                        marauder colossus lurker-burrowed lurker-mp-burrowed
                                                        disruptor widow-mine widow-mine-burrowed))
                                    #t)))])
                      (cond
                        [(and enemy-combat-16?
                              combat-halluc-gs-ok?
                              (or (and heavy-siege-armored-16? (>= en 75.0))
                                  (>= en 125.0))
                              (spell-claim-unit?! claims 'hallucination-archon tag current-frame 24 #:caster-tag tag))
                         (spell-directive tag 'sentry 'hallucination-archon 'none 0 ux uy 'sentry-hallucination-archon-tank)]
                        [(and entropy-phoenix-ready?
                              peacetime-recon-energy-ok?
                              (not combat-squad-active?)
                              (not armed-enemy-20?))
                         (set-spell-claims-last-hallucination-phoenix-frame! claims current-frame)
                         (spell-directive tag 'sentry 'hallucination-oracle 'none 0 ux uy 'sentry-owm-entropy-hallucination-scout)]
                        [(and (>= current-frame (SC2-SECONDS->FRAMES 155.0)) ; pro-data: >=155.0s (3472f) post-opener midgame Hallucination recon
                              peacetime-recon-cd-ok?
                              peacetime-recon-energy-ok?
                              owm-stale-75s?
                              (not combat-squad-active?)
                              (not armed-enemy-20?))
                         (set-spell-claims-last-hallucination-phoenix-frame! claims current-frame)
                         (spell-directive tag 'sentry 'hallucination-oracle 'none 0 ux uy 'sentry-hallucination-oracle-scout)]
                        [(and enemy-combat-16?
                              combat-halluc-gs-ok?
                              heavy-siege-armored-16?
                              (spell-claim-unit?! claims 'hallucination-zealot tag current-frame 24 #:caster-tag tag))
                         (spell-directive tag 'sentry 'hallucination-zealot 'none 0 ux uy 'sentry-hallucination-bait-fire)]
                        [else #f]))))]

             ;; --- HIGH TEMPLAR (Primary spells: Storm & Feedback) ---
             [(high-templar)
              (cond
                [(spellcaster-channel-protected? u) #f]
                [else
                 (or
                  ;; 1. Psi Storm (W51-P1-3: scan up to 10.5t approach envelope so rear-leashed >=75e HTs step <=1.5t
                  ;;    to Storm clusters of >=2-3 enemy ground combat units BEFORE Feedback/Archon/retreat;
                  ;;    protects high-value allies while allowing backline 1.55..2.25t shift onto enemy ranged units!)
                  (let* ([storm-rng (sc2-spell-cast-range 'psi-storm 9.0)]
                         [storm-scan-rng (max storm-rng 10.5)] ; physics: 10.5t step-in approach envelope for 9.0t Psi Storm (#5186379)
                         [storm-rad (sc2-spell-effect-radius 'psi-storm 1.5)]
                         [storm-claim-r (sc2-spell-claim-radius 'psi-storm PSI-STORM-CLAIM-RADIUS)]
                         ;; Non-stacking SC2 Psi Storm diameter is 2 * 1.5t = 3.0t
                         [eff-storm-claim-r (max 3.0 (+ storm-claim-r 1.0))]
                         [ff-rad (max 1.75 (+ storm-rad 0.25))]
                         [storm-en (sc2-spell-energy 'psi-storm 75.0)])
                    (and storm-ok?
                         (>= en storm-en)
                         (let ([shift-best-ok? : Boolean #f]
                               [shift-best-x : Float 0.0]
                               [shift-best-y : Float 0.0]
                               [shift-best-s : Float 0.0])
                           ;; Search seeds suggest a center. Count targets again after
                           ;; centering and leading, using the actual damage radius.
                           (: score-storm (-> Float Float (Listof Any) Float))
                           (define (score-storm cx cy _seeds)
                             (define-values (non-int int-cnt e-val direct-score)
                               (storm-enemy-point-score cx cy storm-rad))
                             (define burn-int-ok? (and interceptor-burn-mode? (>= int-cnt 4)))
                             (cond
                               [(not (or (>= non-int 2) burn-int-ok?))
                                0.0]
                               [else
                                (define-values (acnt aval ahv? asx asy)
                                  (storm-ally-ff-stats cx cy ff-rad))
                                (define eff-ev (+ e-val (if burn-int-ok? (* 25.0 (->float int-cnt)) 0.0)))
                                (define direct-ff-ok?
                                  (and (not ahv?)
                                       (or (and (<= acnt 1)
                                                (<= aval (* 0.50 eff-ev)))
                                           (and (>= non-int 3) ; pro-data: >=3 enemy ground cluster overrides <=2 cheap ally FF
                                                (<= acnt 2)
                                                (<= aval (* 0.35 eff-ev))))))
                                (define direct-unclaimed?
                                  (and (not (spell-point-claimed? claims 'psi-storm cx cy eff-storm-claim-r current-frame))
                                       (not (any-effect-within? effects 'psi-storm cx cy eff-storm-claim-r
                                                                (lambda ([_ef : Any]) #t)))))
                                (cond
                                  [(and direct-ff-ok? direct-unclaimed?)
                                   (+ direct-score
                                      (if burn-int-ok? (* 28.0 (->float int-cnt)) 0.0))]
                                  [(> acnt 0)
                                   ;; Friendly melee/Archons sit inside 1.75t -> try shifting Storm 1.55..2.25t
                                   ;; away from friendly centroid onto backline enemy ranged units!
                                   (define acx (/ asx (exact->inexact acnt)))
                                   (define acy (/ asy (exact->inexact acnt)))
                                   (define sdx0 (- cx acx))
                                   (define sdy0 (- cy acy))
                                   (define sdn0 (flsqrt (+ (* sdx0 sdx0) (* sdy0 sdy0))))
                                   (define fdx0 (- cx ux))
                                   (define fdy0 (- cy uy))
                                   (define fdn0 (max 0.1 (flsqrt (+ (* fdx0 fdx0) (* fdy0 fdy0)))))
                                   (define fux0 (/ fdx0 fdn0))
                                   (define fuy0 (/ fdy0 fdn0))
                                   (define-values (sux suy)
                                     (if (> sdn0 0.1)
                                         (values (/ sdx0 sdn0) (/ sdy0 sdn0))
                                         (values fux0 fuy0)))
                                   (for* ([dir : (Pairof Float Float)
                                               (list (cons sux suy) (cons fux0 fuy0))]
                                          [off : Float (in-list '(1.55 1.85 2.25))]) ; physics: 1.55..2.25t backline Storm shift clears 1.75t melee edge
                                     (define sx2 (clamp-coord (+ cx (* off (car dir)))))
                                     (define sy2 (clamp-coord (+ cy (* off (cdr dir)))))
                                     (when (and (<= (dist2 ux uy sx2 sy2) storm-scan-rng)
                                                (not (spell-point-claimed? claims 'psi-storm sx2 sy2 eff-storm-claim-r current-frame))
                                                (not (any-effect-within? effects 'psi-storm sx2 sy2 eff-storm-claim-r
                                                                         (lambda ([_ef : Any]) #t))))
                                       (define-values (ni2 ic2 ev2 sc2)
                                         (storm-enemy-point-score sx2 sy2 storm-rad))
                                       (define burn2? (and interceptor-burn-mode? (>= ic2 4)))
                                       (when (or (>= ni2 2) burn2?)
                                         (define-values (ac2 av2 ahv2? _asx2 _asy2)
                                           (storm-ally-ff-stats sx2 sy2 ff-rad))
                                         (define eff-ev2 (+ ev2 (if burn2? (* 25.0 (->float ic2)) 0.0)))
                                         (when (and (not ahv2?)
                                                    (or (and (<= ac2 1)
                                                             (<= av2 (* 0.50 eff-ev2)))
                                                        (and (>= ni2 3)
                                                             (<= ac2 2)
                                                             (<= av2 (* 0.35 eff-ev2)))))
                                           (define tot-sc2 (+ sc2 (if burn2? (* 28.0 (->float ic2)) 0.0)))
                                           (when (> tot-sc2 shift-best-s)
                                             (set! shift-best-ok? #t)
                                             (set! shift-best-x sx2)
                                             (set! shift-best-y sy2)
                                             (set! shift-best-s tot-sc2))))))
                                   0.0]
                                  [else 0.0])]))
                           ;; Keep centers from the original search neighborhood and
                           ;; consider pairs up to one full diameter apart as well.
                           (define-values (tight? tx ty tight-score)
                             (best-enemy-cluster ux uy storm-scan-rng enemy-units
                                                 storm-claim-r 0.25 score-storm))
                           (define-values (wide? wx wy wide-score)
                             (best-enemy-cluster ux uy storm-scan-rng enemy-units
                                                 (* 2.0 storm-rad) 0.25 score-storm))
                           (let-values ([(pick-ok? pick-x pick-y)
                                         (cond
                                           [(and shift-best-ok? (> shift-best-s (max tight-score wide-score)))
                                            (values #t shift-best-x shift-best-y)]
                                           [(and wide? (> wide-score tight-score)) (values #t wx wy)]
                                           [else (values tight? tx ty)])])
                             (and pick-ok?
                                  (spell-claim-point?! claims 'psi-storm pick-x pick-y eff-storm-claim-r current-frame PSI-STORM-CLAIM-TTL)
                                  (begin
                                    (hash-set! (spell-claims-ht-storm-frame claims) tag current-frame)
                                    (spell-directive tag 'high-templar 'psi-storm 'point 0 pick-x pick-y 'ht-psi-storm)))))))
                  ;; 2. Feedback (`Infestor -> Viper -> Ghost -> Medivac -> HT -> Raven -> Oracle`, 1/target)
                  ;; W51-P1-3 (#5186379): Reserve 75e for imminent Psi Storm when >=3 enemy ground combat units
                  ;; sit within 12.5t and en < 125e, unless the Feedback target is a lethal spellcaster (Ghost/HT/Infestor/Viper)!
                  (and (>= en (sc2-spell-energy 'feedback 50.0))
                       (let* ([hold-storm-over-medivac-fb?
                               (and storm-ok?
                                    (>= en 75.0) ; physics: >=75.0e Storm-ready HT
                                    (< en 125.0) ; physics: <125.0e cannot cast both 50e Feedback + 75e Storm
                                    (>= (count-units-within
                                         enemy-units ux uy 12.5 ; physics: 12.5t approaching ground combat pack
                                         (lambda ([e : Any])
                                           (and (sc2-enemy-unit-targetable? e)
                                                (not (uh-flying? e))
                                                (unit-combat-relevant? e))))
                                        3))] ; pro-data: >=3 enemy ground combat units approaching -> preserve Storm over Medivac Feedback
                              [fb-ok-target?
                               (lambda ([e : Any])
                                 (and (> (ht-feedback-priority e) 0.0)
                                      (= (spell-unit-claim-count claims 'feedback (uh-tag e) current-frame) 0)
                                      (or (not hold-storm-over-medivac-fb?)
                                          (and (memq (uh-type e) '(ghost high-templar infestor infestor-burrowed viper)) #t))))])
                         (let-values ([(ok? tgt _w)
                                       (best-unit-target
                                        ux uy (+ (sc2-spell-cast-range 'feedback 10.0) 3.0) enemy-units
                                        fb-ok-target?
                                        (lambda ([e : Any]) (ht-feedback-priority e)))])
                           (and ok?
                                (spell-claim-unit?! claims 'feedback (uh-tag tgt) current-frame UNIT-SPELL-CLAIM-TTL
                                                    #:caster-tag tag)
                                (spell-directive tag 'high-templar 'feedback 'unit (uh-tag tgt)
                                                 (uh-x tgt) (uh-y tgt) 'ht-feedback)))))
                  ;; 3. W68-P0-3: Ready (>=50e) High Templar rear-standoff leash (4.2t ready / 5.0t <75e charging),
                  ;;    yielding pre-Storm HTs (`not storm-ok?`) and excess <75e HTs (`>=4` HTs) to Phase B Archon merge!
                  (and (or (>= en 75.0) ; physics: >=75.0e Storm-ready HT always holds rear standoff
                           (and storm-ok? (>= en 50.0) (< (length friendly-hts) 4))) ; physics: charging Storm HT holds rear standoff
                       (any-unit-within? enemy-units ux uy 18.0 unit-combat-relevant?)
                       (let-values ([(ok-s? rx ry proj)
                                     (compute-pure-caster-rear-standoff
                                      u ally-units enemy-units
                                      #:home-x home-x #:home-y home-y
                                      #:standoff-tiles (if (< en 75.0)
                                                           CASTER-REAR-STANDOFF-SPENT-TILES
                                                           CASTER-REAR-STANDOFF-DEFAULT-TILES))])
                         (and ok-s?
                              (> proj (if (< en 75.0) -4.5 (- 0.0 CASTER-REAR-STANDOFF-MIN-TILES))) ; physics: pull <75e HT to 5.0t / ready HT behind -3.5t
                              (spell-directive tag 'high-templar 'move 'kite 0 rx ry 'ht-rear-standoff-leash)))))] )]

             ;; --- ORACLE (#115 [P0] Strict 1-command-per-frame mutex + >=60f Pulsar dwell) ---
             [(oracle)
              (define-values (beam-on? dwell) (oracle-pulsar-beam-active? claims u current-frame))
              ;; Law 2 + W68-P0-3: Immediate Oracle AA firing-arc survival disengage:
              ;; flee outside `air_range + 1.5t` when >=3 AA units target Oracle, shields drop <55% (<33/60)
              ;; or hull damaged inside AA arc, or 2.5s AA burst >= 55% remaining Oracle EHP.
              (: enemy-aa-range-vs-oracle (-> Any Float))
              (define (enemy-aa-range-vs-oracle e)
                (define d0 (enemy-aa-dps-vs-oracle e))
                (if (<= d0 0.0)
                    0.0
                    (case (uh-type e)
                      [(marine) 5.0] ; sc2-constant: Marine AA range 5.0t
                      [(hydralisk stalker bunker auto-turret corruptor void-ray ghost battlecruiser) 6.0] ; sc2-constant: 6.0t AA range
                      [(missile-turret spore-crawler photon-cannon cyclone) 7.0] ; sc2-constant: 7.0t AA range
                      [(carrier) 8.0] ; sc2-constant: Carrier 8.0t leash
                      [(viking viking-fighter) 9.0] ; sc2-constant: Viking Fighter 9.0t AA range
                      [(thor) 10.0] ; sc2-constant: Thor 10.0t AA range
                      [(thor-ap) 11.0] ; sc2-constant: Thor High-Impact 11.0t AA range
                      [(tempest) 14.0] ; sc2-constant: Tempest 14.0t AA range
                      [(phoenix sentry liberator widow-mine widow-mine-burrowed) 5.0] ; sc2-constant: 5.0t AA range
                      [(archon mutalisk) 3.0] ; sc2-constant: 3.0t AA range
                      [else (max 5.0 (safe-fl (hash-ref (cached-unit-combat-stats (uh-type e)) 'air-range (lambda () 6.0)) 6.0))])))
              (define-values (aa-dps-in-9t aa-threats-9t aa-arc-cnt aa-arc-threats ranged-aa-threats-105 static-aa-list-14)
                (for/fold ([dps-sum : Float 0.0]
                           [ths : (Listof Any) '()]
                           [acnt : Integer 0]
                           [aths : (Listof Any) '()]
                           [th105 : (Listof Any) '()]
                           [st14 : (Listof Any) '()])
                          ([e (in-list all-enemies)]
                           #:when (hash? e))
                  (define d0 (enemy-aa-dps-vs-oracle e))
                  (if (> d0 0.0)
                      (let* ([dist-e (dist2 ux uy (uh-x e) (uh-y e))]
                             [in-9t? (<= dist-e 9.0)] ; physics: 9.0t Queen/Turret AA lethality horizon
                             [in-105? (<= dist-e 10.5)] ; physics: 10.5t AA-contested approach horizon
                             [in-14? (<= dist-e 14.0)] ; physics: 14.0t static AA flank-ward clearance horizon
                             [static-aa? (not (not (memq (uh-type e)
                                                         '(spore-crawler missile-turret photon-cannon bunker auto-turret))))]
                             [in-arc? (<= dist-e (+ (enemy-aa-range-vs-oracle e) 1.5))]) ; physics: air_range + 1.5t firing-arc envelope
                        (values (if (or in-9t? in-arc?) (+ dps-sum d0) dps-sum)
                                (if in-9t? (cons e ths) ths)
                                (if in-arc? (+ acnt 1) acnt)
                                (if in-arc? (cons e aths) aths)
                                (if in-105? (cons e th105) th105)
                                (if (and in-14? static-aa?) (cons e st14) st14)))
                      (values dps-sum ths acnt aths th105 st14))))
              (define static-aa-105? : Boolean
                (for/or : Boolean ([s (in-list static-aa-list-14)])
                  (<= (dist2 ux uy (uh-x s) (uh-y s)) 10.5))) ; physics: <=10.5t static Spore/Turret/Cannon/Bunker contest
              (define aa-contested-105? : Boolean
                (or (>= (length ranged-aa-threats-105) 2) ; governor-param: >=2 ranged AA shooters within 10.5t
                    static-aa-105?))
              ;; Two beams can kill a Drone before the second shot. Both
              ;; aircraft must be able to reach the same visible worker.
              (define paired-beam? : Boolean
                (and aa-contested-105? (null? static-aa-list-14)
                     (= (length ranged-aa-threats-105) 2)
                     (>= sh 45.0) (>= en 35.0) ; physics: beam reserve under fire
                     (any-unit-within? ally-units ux uy 4.0 ; physics: beam reach
                       (lambda ([a : Any])
                         (and (eq? (uh-type a) 'oracle) (not (= (uh-tag a) tag))
                              (>= (uh-shields a) 45.0) (>= (uh-energy a) 35.0) ; physics: partner reserve
                              (any-unit-within? enemy-units ux uy 9.0 ; physics: beam approach
                                (lambda ([e : Any])
                                  (and (memq (uh-type e) '(drone probe scv))
                                       (not (dyn-u-snapshot-flag e)) (sc2-enemy-unit-targetable? e)
                                       (<= (dist2 (uh-x a) (uh-y a) (uh-x e) (uh-y e))
                                           9.0))))))))) ; physics: partner must reach the same worker
              (define aa-fallback-active? : Boolean
                (and aa-contested-105? (not paired-beam?)
                     (or (>= en 75.0) ; pro-data: charged Oracle can convert energy to vision
                         (< sh 45.0)))) ; physics: avoid another pass on low shields
              (define global-stasis-cd-ready-top? : Boolean
                (and (= (spell-unit-claim-count claims 'oracle-stasis-global-cd 1 current-frame) 0)
                     (= (spell-unit-claim-count claims 'oracle-stasis-cd tag current-frame) 0)))
              (define oracle-ehp (max 1.0 (uh-total-hp u)))
              (define oracle-max-sh (max 1.0 (safe-fl (dyn-hash-ref u 'max-shield (dyn-hash-ref u 'max-shields 60.0)) 60.0)))
              (define oracle-max-hp (max 1.0 (safe-fl (dyn-hash-ref u 'max-hp 100.0) 100.0)))
              (define oracle-cur-hp (safe-fl (dyn-hash-ref u 'hp 100.0) 100.0))
              (define oracle-sh-dropped?
                (or (< (/ sh oracle-max-sh) 0.55) ; physics: <55% shields (<33/60) inside AA firing arc
                    (< oracle-cur-hp (* 0.99 oracle-max-hp)))) ; physics: hull damaged inside AA firing arc
              (define aa-flee-threats (if (pair? aa-arc-threats) aa-arc-threats aa-threats-9t))
              (define aa-lethal-flee-dir : (Option spell-directive)
                (and (pair? aa-flee-threats)
                     (or (>= aa-arc-cnt 3) ; physics: >=3 enemy AA units inside air_range + 1.5t firing arc
                         (and (>= aa-arc-cnt 2) (not paired-beam?)
                              (>= (* aa-dps-in-9t 2.5) sh)) ; physics: projected shield break
                         (and (> aa-arc-cnt 0) oracle-sh-dropped?) ; physics: shields/hull dropped inside AA firing arc
                         (and (>= (* aa-dps-in-9t 2.5) (* 0.55 oracle-ehp)) ; physics: 2.5s AA burst >= 55% remaining Oracle EHP
                              (or (> aa-arc-cnt 0)
                                  beam-on?
                                  (< en 25.0)))) ; physics: outside firing arc with >=25e casts Revelation/Stasis before peeling
                     (let-values ([(rx ry) (safe-retreat-point ux uy aa-flee-threats home-x home-y 9.5)]) ; physics: 9.5t disengage cleanly outside AA arc
                       (spell-directive tag 'oracle 'move 'kite 0 rx ry 'oracle-aa-lethality-flee))))
              ;; Branch (a): Oracle Revelation (`energy >= 25`, `r=6.0 ttl=448`).
              ;; Loop 89 Track 2: Check Revelation EVEN while Pulsar Beam is ON and even when
              ;; `friendly-hts` is empty (e.g. Adept/Immortal armies vs burrowed Lurkers!),
              ;; including direct `lurker-spines` effect detection when Lurkers are undetected!
              ;; At a threatened Nexus, arm at Revelation range. Waiting for
              ;; normal activation range lets the unarmed caster step back.
              ;; Both targets must be inside the same mineral line.
              (define beam-ready? (and (>= en 40.0) (>= sh 35.0))) ; physics: existing beam energy and shield reserve
              (define defend-line? : Boolean
                (and under-home-nexus-attack?
                     (or beam-on? beam-ready?)
                     (null? ranged-aa-threats-105)
                     (zero? aa-arc-cnt)
                     (for/or : Boolean ([nx (in-list own-ready-nexuses)])
                       (and (<= (dist2 ux uy (uh-x nx) (uh-y nx))
                                (+ SC2-BASE-RESOURCE-RADIUS 9.5)) ; physics: mineral line plus Revelation reach
                            (>= (count-units-within
                                 enemy-units ux uy 9.5 ; physics: army Revelation search radius
                                 (lambda ([e : Any])
                                   (and (oracle-pulsar-non-aa-victim? e)
                                        (unit-combat-relevant? e)
                                        (<= (dist2 (uh-x e) (uh-y e) (uh-x nx) (uh-y nx))
                                            SC2-BASE-RESOURCE-RADIUS))))
                                2))))) ; physics: minimum group for Pulsar Beam
              (define near-raid-workers-rev
                (count-units-within enemy-units ux uy 14.0
                                    (lambda ([e : Any])
                                      (and (memq (uh-type e) '(scv probe drone mule)) #t))))
              (define unrev-aa-defenders-14 : (Listof Any)
                (if (and aa-fallback-active? (not beam-on?))
                    (for/list : (Listof Any)
                              ([e (in-list enemy-units)]
                               #:when (and (hash? e)
                                           (sc2-enemy-unit-targetable? e)
                                           (not (uh-has-buff? e 'oracle-revelation))
                                           (not (memq (uh-type e) SC2-ALL-STRUCTURE-SYMS))
                                           (<= (dist2 ux uy (uh-x e) (uh-y e)) 14.2) ; physics: 9.0t cast + 5.2t inside 6.0t Revelation radius
                                           (or (unit-combat-relevant? e)
                                               (> (enemy-aa-dps-vs-oracle e) 0.0)
                                               (not (not (memq (uh-type e) '(scv probe drone mule)))))))
                      e)
                    '()))
              (define has-unrev-mobile-combat-14? : Boolean
                (for/or : Boolean ([e (in-list unrev-aa-defenders-14)])
                  (or (unit-combat-relevant? e)
                      (> (enemy-aa-dps-vs-oracle e) 0.0))))
              (define prefer-static-aa-flank-stasis? : Boolean
                (and aa-fallback-active?
                     (not beam-on?)
                     (= aa-arc-cnt 0)
                     static-aa-105?
                     (not has-unrev-mobile-combat-14?)
                     (>= en 50.0) ; sc2-constant: 50.0e Stasis Ward energy cost
                     global-stasis-cd-ready-top?
                     (not (any-unit-within? all-allies ux uy 16.0 ; pro-data: <=1 live OracleStasisTrap per 16.0t region
                                            (lambda ([a : Any])
                                              (and (memq (uh-type a) '(oracle-stasis-trap stasis-ward)) #t))))))
              (define rev-dir : (Option spell-directive)
                (and (not aa-lethal-flee-dir)
                     (>= en 25.0)
                     (or
                      ;; (a1) Cloaked / burrowed priority threat
                      (let-values ([(ok? tgt _w)
                                    (best-unit-target
                                     ux uy 10.5 enemy-units oracle-revelation-priority-target?
                                     (lambda ([e : Any])
                                       (if (memq (uh-type e) '(lurker-burrowed lurker-mp-burrowed))
                                           120.0 95.0)))]) ; governor-param: burrowed Lurker > stealth Revelation priority
                        (and ok?
                             (spell-claim-point?! claims 'oracle-revelation (uh-x tgt) (uh-y tgt)
                                                  ORACLE-REVELATION-CLAIM-RADIUS current-frame ORACLE-REVELATION-CLAIM-TTL)
                             (spell-directive tag 'oracle 'oracle-revelation 'point 0
                                              (uh-x tgt) (uh-y tgt) 'oracle-revelation-stealth)))
                      ;; (a1b) Active enemy burrowed-Lurker spines effect (`effect-id = 12`) when
                      ;;       Lurkers are undetected and absent from `enemy-units`!
                      (let ([lurker-eff
                             (for/or : (Option Any) ([eff (in-list effects)])
                               (and (hash? eff)
                                    (not (effect-friendly? eff))
                                    (memq (effect-type eff) '(lurker-spines lurker-mp lurker))
                                    (<= (dist2 ux uy (uh-x eff) (uh-y eff)) 10.5)
                                    (not (spell-point-claimed? claims 'oracle-revelation
                                                               (uh-x eff) (uh-y eff)
                                                               ORACLE-REVELATION-CLAIM-RADIUS current-frame))
                                    eff))])
                        (and lurker-eff
                             (let ([lx (uh-x lurker-eff)]
                                   [ly (uh-y lurker-eff)])
                               (and (spell-claim-point?! claims 'oracle-revelation lx ly
                                                         ORACLE-REVELATION-CLAIM-RADIUS current-frame ORACLE-REVELATION-CLAIM-TTL)
                                    (spell-directive tag 'oracle 'oracle-revelation 'point 0 lx ly
                                                     'oracle-revelation-stealth)))))
                      ;; (a2) Unrevealed enemy combat army ahead of friendly HTs OR ahead of a
                      ;;      friendly combat army (`>= 3` non-Oracle allies, 0 Observers nearby)
                      ;;      (skipped during pure worker raids so Pulsar Beam energy stays focused!)
                      (and (not defend-line?)
                           (< near-raid-workers-rev 4)
                           (let-values ([(ok? rx ry _s)
                                         (best-enemy-cluster
                                          ux uy 9.5 enemy-units 4.5 0.0
                                          (lambda ([cx : Float] [cy : Float] [cl : (Listof Any)])
                                            (define unrev-combat
                                              (for/sum : Integer ([e (in-list cl)])
                                                (if (and (not (uh-has-buff? e 'oracle-revelation))
                                                         (unit-combat-relevant? e))
                                                    1 0)))
                                            (define key-unrev?
                                              (for/or : Boolean ([e (in-list cl)])
                                                (and (not (uh-has-buff? e 'oracle-revelation))
                                                     (memq (uh-type e)
                                                           '(siege-tank-sieged colossus disruptor high-templar ghost immortal tempest liberator-ag lurker lurker-mp corruptor viper brood-lord broodlord))
                                                     #t)))
                                            (define ht-near?
                                              (any-unit-within? friendly-hts cx cy 16.0 (lambda ([_h : Any]) #t)))
                                            (define ally-army-needs-vision?
                                              (and (not ht-near?)
                                                   (>= (count-units-within
                                                        ally-units cx cy 16.0
                                                        (lambda ([a : Any])
                                                          (and (unit-combat-relevant? a)
                                                               (not (eq? (uh-type a) 'oracle)))))
                                                       3)
                                                   (not (any-unit-within?
                                                         ally-units cx cy 12.0
                                                         (lambda ([a : Any])
                                                           (and (memq (uh-type a) '(observer observer-siege-mode)) #t))))))
                                            (define solo-scout-army-spot?
                                              (>= unrev-combat 3)) ; pro-data: solo scouting Oracle spotting >=3 unrevealed combat units casts Revelation
                                            (if (and (or ht-near? ally-army-needs-vision? solo-scout-army-spot?)
                                                     (or (>= unrev-combat 2) key-unrev?)
                                                     (not (spell-point-claimed? claims 'oracle-revelation cx cy
                                                                                 ORACLE-REVELATION-CLAIM-RADIUS current-frame)))
                                                (+ (->float unrev-combat) (if key-unrev? 2.0 0.0))
                                                0.0)))])
                             (and ok?
                                  (spell-claim-point?! claims 'oracle-revelation rx ry
                                                       ORACLE-REVELATION-CLAIM-RADIUS current-frame ORACLE-REVELATION-CLAIM-TTL)
                                  (spell-directive tag 'oracle 'oracle-revelation 'point 0 rx ry
                                                   'oracle-revelation-army))))
                      ;; (a3) AA-contested fallback (`>=2` AA shooters or static Spore/Turret/Bunker/Cannon <=10.5t
                      ;;      with `en >= 75` or `sh < 45`): cast `oracle-revelation` (`2146`, range 9.0 + radius 6.0)
                      ;;      onto defending army / mineral edge before peeling out of AA range!
                      (and aa-fallback-active?
                           (not beam-on?)
                           (pair? unrev-aa-defenders-14)
                           (not prefer-static-aa-flank-stasis?)
                           (let-values ([(wsx wsy wsum)
                                         (for/fold ([sx : Float 0.0] [sy : Float 0.0] [ws : Float 0.0])
                                                   ([e (in-list unrev-aa-defenders-14)])
                                           (define w : Float
                                             (if (or (unit-combat-relevant? e) (> (enemy-aa-dps-vs-oracle e) 0.0))
                                                 3.0 ; governor-param: prioritize tagging mobile AA/combat defenders
                                                 1.0))
                                           (values (+ sx (* w (uh-x e))) (+ sy (* w (uh-y e))) (+ ws w)))])
                             (and (> wsum 0.0)
                                  (let* ([cx (/ wsx wsum)]
                                         [cy (/ wsy wsum)]
                                         [dx (- cx ux)]
                                         [dy (- cy uy)]
                                         [d (flsqrt (+ (* dx dx) (* dy dy)))]
                                         [tx (if (<= d 8.9) ; physics: 8.9t <= 9.0t Revelation cast range avoids flying closer to AA
                                                 cx
                                                 (clamp-coord (+ ux (* 8.9 (/ dx (max 0.01 d))))))]
                                         [ty (if (<= d 8.9)
                                                 cy
                                                 (clamp-coord (+ uy (* 8.9 (/ dy (max 0.01 d))))))])
                                    (and (for/or : Boolean ([e (in-list unrev-aa-defenders-14)])
                                           (<= (dist2 tx ty (uh-x e) (uh-y e)) 5.8)) ; physics: <=5.8t inside 6.0t Revelation radius
                                         (not (spell-point-claimed? claims 'oracle-revelation tx ty
                                                                     ORACLE-REVELATION-CLAIM-RADIUS current-frame))
                                         (spell-claim-point?! claims 'oracle-revelation tx ty
                                                              ORACLE-REVELATION-CLAIM-RADIUS current-frame ORACLE-REVELATION-CLAIM-TTL)
                                         (spell-directive tag 'oracle 'oracle-revelation 'point 0 tx ty
                                                          'oracle-aa-contested-revelation)))))))))
              (define post-rev-retreat-dir : (Option spell-directive)
                (and (not rev-dir)
                     (not defend-line?)
                     (not beam-on?)
                     (let ([rec (hash-ref oracle-rev-ht tag (lambda () #f))])
                       (and rec
                            (let* ([rf (vector-ref rec 0)]
                                   [rx (vector-ref rec 1)]
                                   [ry (vector-ref rec 2)]
                                   [dt (- current-frame rf)]
                                   [max-dt (SC2-SECONDS->FRAMES (if aa-contested-105? 1.50 1.07))] ; physics: 1.50s AA-contested peel window vs 1.07s default
                                   [peel-r (if aa-contested-105? 13.0 12.0)] ; physics: 13.0t AA-contested peel outside 10.5t AA
                                   [d-rev (dist2 ux uy rx ry)])
                              (and (>= dt 1)
                                   (<= dt max-dt)
                                   (or (<= d-rev peel-r) aa-contested-105?)
                                   (let-values ([(px py)
                                                 (if (and aa-contested-105? (pair? ranged-aa-threats-105))
                                                     (safe-retreat-point ux uy ranged-aa-threats-105 home-x home-y 13.0) ; physics: 13.0t peel away from AA shooters
                                                     (let* ([vx0 (- ux rx)]
                                                            [vy0 (- uy ry)]
                                                            [vn0 (flsqrt (+ (* vx0 vx0) (* vy0 vy0)))]
                                                            [hx0 (- home-x rx)]
                                                            [hy0 (- home-y ry)]
                                                            [hn0 (max 0.01 (flsqrt (+ (* hx0 hx0) (* hy0 hy0))))]
                                                            [ax (if (> vn0 0.25) (/ vx0 vn0) (/ hx0 hn0))]
                                                            [ay (if (> vn0 0.25) (/ vy0 vn0) (/ hy0 hn0))])
                                                       (values (clamp-coord (+ rx (* 12.5 ax)))
                                                               (clamp-coord (+ ry (* 12.5 ay))))))])
                                     (spell-directive tag 'oracle 'move 'kite 0 px py
                                                      'oracle-post-revelation-retreat-12t))))))))
              (cond
                [aa-lethal-flee-dir aa-lethal-flee-dir]
                [rev-dir
                 (hash-set! oracle-rev-ht tag
                            (vector current-frame
                                    (spell-directive-target-x rev-dir)
                                    (spell-directive-target-y rev-dir)))
                 rev-dir]
                [post-rev-retreat-dir post-rev-retreat-dir]
                ;; When Pulsar Beam is ON: ONLY permit OFF after >= 60f minimum dwell.
                ;; Hold Pulsar Beam ON while near a visible enemy TownHall (`beam-enemy-th-near-22?`)
                ;; so fogged mineral-line workers (`> 8.0t`) NEVER trigger premature beam-off!
                [beam-on?
                 (define near-light-victims
                   (count-units-within enemy-units ux uy 9.5 oracle-pulsar-victim?))
                 (define beam-enemy-th-near-22?
                   (any-unit-within?
                    enemy-buildings ux uy 22.0
                    (lambda ([b : Any])
                      (and (memq (uh-type b) SC2-TOWNHALL-STRUCTURE-SYMS) #t))))
                 (define worker-raid-hold?
                   (or (>= near-raid-workers-rev 4)
                       (>= near-light-victims 4)
                       beam-enemy-th-near-22?))
                 (define min-sh-off (if worker-raid-hold? 10.0 25.0))
                 (define min-en-off (if worker-raid-hold? 10.0 15.0))
                 (and (>= dwell ORACLE-PULSAR-BEAM-MIN-DWELL-FRAMES)
                      (or (< en min-en-off)
                          (< sh min-sh-off)
                          (and (not beam-enemy-th-near-22?)
                               (>= dwell ORACLE-PULSAR-BEAM-ZERO-TARGET-DWELL-FRAMES)
                               (= (count-units-within all-enemies ux uy 8.0 sc2-enemy-unit-targetable?) 0)))
                      (begin
                        (hash-remove! (spell-claims-oracle-beam-start claims) tag)
                        (spell-directive tag 'oracle 'pulsar-beam-off 'none 0 ux uy
                                         'oracle-pulsar-beam-off)))]
                [else
                 (or
                     ;; Branch (b): Pulsar Beam ON (`energy >= 40`, `shields >= 35`, `>= 2` light/workers in `7.5t`,
                     ;; or `>= 4` workers in `9.0t` with `energy >= 35` & `shields >= 25`, or full mineral line
                     ;; `>= 8` workers in `10.0t` / active AA-contested worker raid down to `shields >= 15`),
                     ;; gated by a 44f (2.0s) per-Oracle command cooldown and suppressed under `aa-fallback-active?`
                     ;; so >=75e / <45sh AA-contested Oracles plant flank Stasis Ward or peel instead of dying!
                     (and (or (not aa-contested-105?) paired-beam?)
                          (let ([last-beam-cmd-f (hash-ref oracle-beam-cmd-cd-ht tag (lambda () -10000))])
                            (or (< last-beam-cmd-f 0)
                                (< current-frame last-beam-cmd-f)
                                (>= (- current-frame last-beam-cmd-f) 44))) ; physics: 44f (2.0s) per-Oracle pulsar-beam-on cooldown
                          (let* ([ew-10 (count-units-within enemy-units ux uy 10.0
                                                            (lambda ([e : Any])
                                                              (and (memq (uh-type e) '(scv probe drone mule)) #t)))]
                                 [ew-9 (count-units-within enemy-units ux uy 9.0
                                                           (lambda ([e : Any])
                                                             (and (memq (uh-type e) '(scv probe drone mule)) #t)))]
                                 [aa-near? (any-unit-within? all-enemies ux uy 10.5 enemy-anti-air-or-air-threat?)])
                            (or paired-beam? (and defend-line? beam-ready?)
                                (and beam-ready?
                                     (>= (count-units-within enemy-units ux uy 7.5 oracle-pulsar-victim?) 2))
                                (and (>= en 35.0)
                                     (>= sh 25.0)
                                     (>= ew-9 4))
                                (and (>= en 35.0)
                                     (>= sh 15.0)
                                     (or (>= ew-10 8)
                                         (and (>= ew-9 4) aa-near?)))))
                          (begin
                            (hash-set! (spell-claims-oracle-beam-start claims) tag current-frame)
                            (hash-set! oracle-beam-cmd-cd-ht tag current-frame)
                            (spell-directive tag 'oracle 'pulsar-beam-on 'none 0 ux uy
                                             'oracle-pulsar-beam-on)))
                     ;; Branch (c): Stasis Ward (`beam OFF` & `energy >= 50` at enemy mineral line / AA flank
                     ;; or `>= 55` at choke/approach).
                     ;; When `aa-fallback-active?` is true (`aa-contested-105?` with `en >= 75` or `sh < 45`),
                     ;; `save-for-pulsar-raid?` is disabled so the Oracle plants a flank `stasis-ward` (`2505`)
                     ;; at `10.0..13.0t` outside static AA and peels back out of AA range!
                     (and (>= en 50.0)
                          (let* ([ew-14 (count-units-within enemy-units ux uy 14.0
                                                            (lambda ([e : Any])
                                                              (and (memq (uh-type e) '(scv probe drone mule)) #t)))]
                                 [aa-near-10? (any-unit-within? all-enemies ux uy 10.5 enemy-anti-air-or-air-threat?)]
                                 [aa-in-lethal-range? (any-unit-within? all-enemies ux uy 6.5 enemy-anti-air-or-air-threat?)]
                                 [enemy-th-near-22?
                                  (any-unit-within?
                                   enemy-buildings ux uy 22.0
                                   (lambda ([b : Any])
                                     (and (memq (uh-type b) SC2-TOWNHALL-STRUCTURE-SYMS) #t)))]
                                 [save-for-pulsar-raid?
                                  (and (not aa-fallback-active?)
                                       (or (and (>= sh 25.0)
                                                (or enemy-th-near-22?
                                                    (>= (count-units-within enemy-units ux uy 14.0 oracle-pulsar-non-aa-victim?) 2)))
                                           (and (>= ew-14 4)
                                                (or (>= ew-14 8)
                                                    aa-near-10?
                                                    (>= sh 25.0)))))]
                                 [main-breached-18?
                                  (any-unit-within?
                                   all-enemies home-x home-y 18.0
                                   (lambda ([e : Any])
                                     (and (sc2-enemy-unit-targetable? e)
                                          (unit-combat-relevant? e))))]
                                 [outside-main-ban?
                                  (lambda ([wx : Float] [wy : Float]) : Boolean
                                    (or main-breached-18?
                                        (> (dist2 home-x home-y wx wy) 18.0)))] ; physics: >18.0t clear of own Main Nexus unless Main breached
                                 [ally-ground-clear-28t?
                                  (lambda ([wx : Float] [wy : Float]) : Boolean
                                    (not (any-unit-within?
                                          ally-units wx wy 2.8 ; physics: >=2.8t friendly ground unit clearance for OracleStasisTrap
                                          (lambda ([a : Any])
                                            (and (not (= (uh-tag a) tag))
                                                 (not (uh-flying? a))
                                                 (not (memq (uh-type a) '(oracle-stasis-trap stasis-ward probe observer observer-siege-mode))))))))]
                                 [region-stasis-trap-exists?
                                  (lambda ([wx : Float] [wy : Float]) : Boolean
                                    (any-unit-within?
                                     all-allies wx wy 16.0 ; pro-data: <=1 live OracleStasisTrap per 16.0t region
                                     (lambda ([a : Any])
                                       (and (memq (uh-type a) '(oracle-stasis-trap stasis-ward)) #t))))]
                                 [global-stasis-cd-ready? : Boolean global-stasis-cd-ready-top?]
                                 [safe-site?
                                  (lambda ([wx : Float] [wy : Float])
                                    (and (<= (dist2 ux uy wx wy) 8.0)
                                         (outside-main-ban? wx wy)
                                         (ally-ground-clear-28t? wx wy)
                                         (not (any-unit-within? all-enemies wx wy 4.5 sc2-enemy-unit-targetable?))
                                         (not (region-stasis-trap-exists? wx wy))
                                         (not (spell-point-claimed? claims 'stasis-ward wx wy STASIS-WARD-CLAIM-RADIUS current-frame))))]
                                 [aa-flank-trap-pt : (Option (Pairof Float Float))
                                  (and aa-fallback-active?
                                       (not aa-in-lethal-range?)
                                       (= aa-arc-cnt 0)
                                       global-stasis-cd-ready?
                                       (let* ([anch-list (if (pair? static-aa-list-14) static-aa-list-14 ranged-aa-threats-105)]
                                              [n-an (max 1 (length anch-list))]
                                              [ax0 (/ (for/fold ([s : Float 0.0]) ([a (in-list anch-list)]) (+ s (uh-x a)))
                                                      (exact->inexact n-an))]
                                              [ay0 (/ (for/fold ([s : Float 0.0]) ([a (in-list anch-list)]) (+ s (uh-y a)))
                                                      (exact->inexact n-an))]
                                              [rdx (- ux ax0)]
                                              [rdy (- uy ay0)]
                                              [rd (max 0.01 (flsqrt (+ (* rdx rdx) (* rdy rdy))))]
                                              [rux (/ rdx rd)]
                                              [ruy (/ rdy rd)]
                                              [tux (- 0.0 ruy)]
                                              [tuy rux])
                                         (for/or : (Option (Pairof Float Float))
                                                 ([r-aa : Float (in-list '(11.0 10.2 12.2 12.9))]) ; physics: 10.0..13.0t flank ward distance outside static AA
                                           (for/or : (Option (Pairof Float Float))
                                                   ([lat : Float (in-list '(3.2 -3.2 0.0 4.8 -4.8))]) ; physics: lateral flank offsets along mineral/approach edge
                                             (define wx (clamp-coord (+ ax0 (* r-aa rux) (* lat tux))))
                                             (define wy (clamp-coord (+ ay0 (* r-aa ruy) (* lat tuy))))
                                             (define static-clear-10-13?
                                               (for/and : Boolean ([s (in-list static-aa-list-14)])
                                                 (define ds (dist2 (uh-x s) (uh-y s) wx wy))
                                                 (and (>= ds 10.0) (<= ds 13.0)))) ; physics: 10.0..13.0t strictly outside static AA range
                                             (and (<= (dist2 ux uy wx wy) 8.0) ; sc2-constant: <=8.0t Stasis Ward cast range
                                                  static-clear-10-13?
                                                  (outside-main-ban? wx wy)
                                                  (ally-ground-clear-28t? wx wy)
                                                  (not (any-unit-within? all-enemies wx wy 3.5 sc2-enemy-unit-targetable?)) ; physics: >=3.5t enemy clearance on flank ward
                                                  (not (region-stasis-trap-exists? wx wy))
                                                  (not (spell-point-claimed? claims 'stasis-ward wx wy STASIS-WARD-CLAIM-RADIUS current-frame))
                                                  (cons wx wy))))))]
                                 [mineral-trap-pt : (Option (Pairof Float Float))
                                  (if (or save-for-pulsar-raid?
                                          (and (< en 100.0) (not aa-fallback-active?)) ; physics: >=50.0e reserve unless AA-contested fallback
                                          (not global-stasis-cd-ready?)
                                          static-aa-105?)
                                      #f
                                      (let* ([near-ew
                                              (for/list : (Listof Any) ([e (in-list enemy-units)]
                                                                        #:when (and (memq (uh-type e) '(scv probe drone mule))
                                                                                    (<= (dist2 ux uy (uh-x e) (uh-y e)) 11.0)))
                                                e)]
                                             [n-ew (length near-ew)])
                                        (if (>= n-ew 3)
                                            (let* ([wcx (/ (for/fold ([s : Float 0.0]) ([e (in-list near-ew)]) (+ s (uh-x e)))
                                                           (exact->inexact n-ew))]
                                                   [wcy (/ (for/fold ([s : Float 0.0]) ([e (in-list near-ew)]) (+ s (uh-y e)))
                                                           (exact->inexact n-ew))]
                                                   [rot (modulo (quotient (max 0 current-frame) 16) 4)]
                                                   [ox (case rot [(0) 2.2] [(1) -2.2] [(2) 0.0] [else 0.0])]
                                                   [oy (case rot [(0) 0.0] [(1) 0.0] [(2) 2.2] [else -2.2])]
                                                   [bx (clamp-coord (+ wcx ox))]
                                                   [by (clamp-coord (+ wcy oy))]
                                                   [d-wc (dist2 ux uy bx by)]
                                                   [tx (if (<= d-wc 8.0) bx (clamp-coord (+ ux (* 7.2 (/ (- bx ux) (max 0.01 d-wc))))))]
                                                   [ty (if (<= d-wc 8.0) by (clamp-coord (+ uy (* 7.2 (/ (- by uy) (max 0.01 d-wc))))))])
                                              (and global-stasis-cd-ready?
                                                   (outside-main-ban? tx ty)
                                                   (ally-ground-clear-28t? tx ty)
                                                   (not (region-stasis-trap-exists? tx ty))
                                                   (not (spell-point-claimed? claims 'stasis-ward tx ty STASIS-WARD-CLAIM-RADIUS current-frame))
                                                   (cons tx ty)))
                                            #f)))]
                                 [under-fire-low-sh?
                                  (and (< sh 35.0)
                                       (any-unit-within? all-enemies ux uy 12.0 unit-combat-relevant?))]
                                 [near-gnd-enemies : (Listof Any)
                                  (if (= ew-14 0)
                                      (for/list : (Listof Any)
                                                ([e (in-list enemy-units)]
                                                 #:when (and (not (uh-flying? e))
                                                             (unit-combat-relevant? e)
                                                             (<= (dist2 ux uy (uh-x e) (uh-y e)) 18.0))) ; physics: 18.0t approaching ground enemy ward horizon
                                        e)
                                      '())]
                                 [peacetime-ward-energy-ok? : Boolean
                                  (and (>= en 100.0) ; governor-param: >=100.0e Stasis Ward surplus preserves >=50.0e for Revelation/Pulsar Beam
                                       global-stasis-cd-ready?)]
                                 [defensive-ramp-emergency? : Boolean
                                  (and (>= (length near-gnd-enemies) 3)
                                       (>= en 55.0) ; physics: 50.0e Stasis Ward cost + 5.0e margin for urgent base-ramp defense
                                       (for/or : Boolean ([nx (in-list own-ready-nexuses)])
                                         (<= (dist2 ux uy (uh-x nx) (uh-y nx)) 14.0)))]
                                 [stasis-energy-ok? : Boolean
                                  (or (>= en 100.0) ; physics: 50.0e Stasis Ward cost + >=50.0e reserve for Revelation/PulsarBeam
                                      defensive-ramp-emergency?
                                      aa-fallback-active?)]
                                 [choke-pt : (Option (Pairof Float Float))
                                  (and (not save-for-pulsar-raid?)
                                       (not aa-in-lethal-range?)
                                       (not under-fire-low-sh?)
                                       global-stasis-cd-ready?
                                       stasis-energy-ok?
                                       (or (pair? near-gnd-enemies) peacetime-ward-energy-ok?)
                                       (for/or : (Option (Pairof Float Float)) ([cp (in-list choke-points)])
                                         (define cx (safe-fl (car cp) 0.0))
                                         (define cy (safe-fl (cdr cp) 0.0))
                                         (and (<= (dist2 ux uy cx cy) 6.5)
                                              (let* ([rot (modulo (quotient (max 0 current-frame) 16) 4)]
                                                     [ox (case rot [(0) 0.0] [(1) 1.6] [(2) -1.6] [else 0.0])]
                                                     [oy (case rot [(0) 0.0] [(1) 0.0] [(2) 0.0] [else 1.6])]
                                                     [wx (clamp-coord (+ cx ox))]
                                                     [wy (clamp-coord (+ cy oy))])
                                                (cond
                                                  [(safe-site? cx cy) (cons cx cy)]
                                                  [(safe-site? wx wy) (cons wx wy)]
                                                  [else #f])))))]
                                 [default-pt : (Option (Pairof Float Float))
                                  (and (not save-for-pulsar-raid?)
                                       (not aa-in-lethal-range?)
                                       (not under-fire-low-sh?)
                                       global-stasis-cd-ready?
                                       stasis-energy-ok?
                                       (pair? near-gnd-enemies)
                                       (let* ([n-ng (exact->inexact (length near-gnd-enemies))]
                                              [aim-x (/ (for/fold ([s : Float 0.0]) ([e (in-list near-gnd-enemies)]) (+ s (uh-x e))) n-ng)]
                                              [aim-y (/ (for/fold ([s : Float 0.0]) ([e (in-list near-gnd-enemies)]) (+ s (uh-y e))) n-ng)]
                                              [dx (- aim-x ux)]
                                              [dy (- aim-y uy)]
                                              [d (max 0.01 (flsqrt (+ (* dx dx) (* dy dy))))]
                                              [step-fwd (min 3.0 (max 1.5 (- d 5.5)))]
                                              [bx0 (+ ux (* step-fwd (/ dx d)))]
                                              [by0 (+ uy (* step-fwd (/ dy d)))]
                                              [rot (modulo (quotient (max 0 current-frame) 16) 4)]
                                              [rox (case rot [(0) 0.0] [(1) (* -2.6 (/ dx d))] [(2) (* -2.6 (/ dy d))] [else (* 2.6 (/ dy d))])]
                                              [roy (case rot [(0) 0.0] [(1) (* -2.6 (/ dy d))] [(2) (* 2.6 (/ dx d))] [else (* -2.6 (/ dx d))])]
                                              [wx (clamp-coord (+ bx0 rox))]
                                              [wy (clamp-coord (+ by0 roy))])
                                         (and (safe-site? wx wy) (cons wx wy))))]
                                 [proactive-home-macro? : Boolean
                                  (and (>= (length own-ready-nexuses) 2)
                                       peacetime-ward-energy-ok?
                                       (not under-home-nexus-attack?)
                                       (not save-for-pulsar-raid?)
                                       (not aa-in-lethal-range?)
                                       (not under-fire-low-sh?)
                                       (= ew-14 0)
                                       (not (any-unit-within? enemy-units ux uy 18.0 unit-combat-relevant?))
                                       (for/or : Boolean ([nx (in-list own-ready-nexuses)])
                                         (<= (dist2 ux uy (uh-x nx) (uh-y nx)) 34.0)))]
                                 [proactive-unwarded-site : (Option (Pairof Float Float))
                                  (and proactive-home-macro?
                                       (let* ([near-nexuses : (Listof Any)
                                               (for/list : (Listof Any) ([nx (in-list own-ready-nexuses)]
                                                                         #:when (<= (dist2 ux uy (uh-x nx) (uh-y nx)) 36.0)) ; physics: <= 36.0t local Nexus horizon avoids cross-map routing
                                                 nx)]
                                              [third-site : (Listof (Pairof Float Float))
                                               (if (and (>= (length own-ready-nexuses) 3)
                                                        (pair? near-nexuses))
                                                   (let* ([nx3
                                                           (for/fold ([bn : Any (car near-nexuses)]
                                                                      [bd : Float -1.0]
                                                                      #:result bn)
                                                                     ([nx (in-list near-nexuses)])
                                                             (define d (dist2 home-x home-y (uh-x nx) (uh-y nx)))
                                                             (if (> d bd) (values nx d) (values bn bd)))]
                                                          [n3x (uh-x nx3)]
                                                          [n3y (uh-y nx3)]
                                                          [vdx (- enemy-base-x n3x)]
                                                          [vdy (- enemy-base-y n3y)]
                                                          [vd (max 0.01 (flsqrt (+ (* vdx vdx) (* vdy vdy))))])
                                                     (list (cons (clamp-coord (+ n3x (* 3.2 (/ vdx vd))))
                                                                 (clamp-coord (+ n3y (* 3.2 (/ vdy vd)))))))
                                                   '())]
                                              [choke-site : (Pairof Float Float)
                                               (if (pair? choke-points)
                                                   (cons (safe-fl (car (car choke-points)) natural-x)
                                                         (safe-fl (cdr (car choke-points)) natural-y))
                                                   (let* ([vdx (- enemy-base-x natural-x)]
                                                          [vdy (- enemy-base-y natural-y)]
                                                          [vd (max 0.01 (flsqrt (+ (* vdx vdx) (* vdy vdy))))])
                                                     (cons (clamp-coord (+ natural-x (* 5.5 (/ vdx vd))))
                                                           (clamp-coord (+ natural-y (* 5.5 (/ vdy vd)))))))]
                                              [sites (append third-site (list choke-site))])
                                         (for/or : (Option (Pairof Float Float)) ([st (in-list sites)])
                                           (define sx0 (car st))
                                           (define sy0 (cdr st))
                                           (and (outside-main-ban? sx0 sy0)
                                                (ally-ground-clear-28t? sx0 sy0)
                                                (not (region-stasis-trap-exists? sx0 sy0))
                                                (not (spell-point-claimed? claims 'stasis-ward sx0 sy0 STASIS-WARD-CLAIM-RADIUS current-frame))
                                                st))))]
                                 [proactive-cast-pt : (Option (Pairof Float Float))
                                  (and proactive-unwarded-site
                                       (let* ([sx0 (car proactive-unwarded-site)]
                                              [sy0 (cdr proactive-unwarded-site)])
                                         (and (<= (dist2 ux uy sx0 sy0) 6.5)
                                              (let* ([rot (modulo (quotient (max 0 current-frame) 16) 4)]
                                                     [ox (case rot [(0) 0.0] [(1) 1.6] [(2) -1.6] [else 0.0])]
                                                     [oy (case rot [(0) 0.0] [(1) 0.0] [(2) 0.0] [else 1.6])]
                                                     [wx (clamp-coord (+ sx0 ox))]
                                                     [wy (clamp-coord (+ sy0 oy))])
                                                (cond
                                                  [(safe-site? sx0 sy0) (cons sx0 sy0)]
                                                  [(safe-site? wx wy) (cons wx wy)]
                                                  [else #f])))))]
                                 [chosen
                                  (if proactive-home-macro?
                                      (or aa-flank-trap-pt mineral-trap-pt proactive-cast-pt choke-pt)
                                      (or aa-flank-trap-pt mineral-trap-pt choke-pt default-pt))])
                            (cond
                              [(and chosen
                                    (not (memv 2505 (uh-order-ids u)))
                                    global-stasis-cd-ready?
                                    (spell-claim-point?! claims 'stasis-ward (car chosen) (cdr chosen)
                                                         STASIS-WARD-CLAIM-RADIUS current-frame STASIS-WARD-CLAIM-TTL))
                               (spell-claim-unit?! claims 'oracle-stasis-global-cd 1 current-frame 1008 #:caster-tag tag) ; pro-data: >=45s (1008f) global Stasis Ward cooldown
                               (spell-claim-unit?! claims 'oracle-stasis-cd tag current-frame 1008 #:caster-tag tag) ; pro-data: >=45s (1008f) per-Oracle Stasis Ward cooldown
                               (when aa-fallback-active?
                                 (hash-set! oracle-rev-ht tag (vector current-frame (car chosen) (cdr chosen))))
                               (spell-directive tag 'oracle 'stasis-ward 'point 0
                                                (car chosen) (cdr chosen) 'oracle-stasis-ward)]
                              [(and aa-fallback-active?
                                    (>= en 25.0) ; sc2-constant: 25.0e Oracle Revelation energy cost
                                    (pair? unrev-aa-defenders-14))
                               ;; Fallback when prefer-static-aa-flank-stasis? had no fitting 10..13t ward site:
                               ;; cast Revelation onto unrevealed mineral-edge workers and peel back!
                               (let* ([n-u (exact->inexact (length unrev-aa-defenders-14))]
                                      [cx (/ (for/fold ([s : Float 0.0]) ([e (in-list unrev-aa-defenders-14)]) (+ s (uh-x e))) n-u)]
                                      [cy (/ (for/fold ([s : Float 0.0]) ([e (in-list unrev-aa-defenders-14)]) (+ s (uh-y e))) n-u)]
                                      [dx (- cx ux)]
                                      [dy (- cy uy)]
                                      [d (flsqrt (+ (* dx dx) (* dy dy)))]
                                      [tx (if (<= d 8.9) cx (clamp-coord (+ ux (* 8.9 (/ dx (max 0.01 d))))))] ; physics: <=8.9t inside 9.0t Revelation cast range
                                      [ty (if (<= d 8.9) cy (clamp-coord (+ uy (* 8.9 (/ dy (max 0.01 d))))))])
                                 (and (not (spell-point-claimed? claims 'oracle-revelation tx ty
                                                                 ORACLE-REVELATION-CLAIM-RADIUS current-frame))
                                      (spell-claim-point?! claims 'oracle-revelation tx ty
                                                           ORACLE-REVELATION-CLAIM-RADIUS current-frame ORACLE-REVELATION-CLAIM-TTL)
                                      (begin
                                        (hash-set! oracle-rev-ht tag (vector current-frame tx ty))
                                        (spell-directive tag 'oracle 'oracle-revelation 'point 0 tx ty
                                                         'oracle-aa-contested-revelation))))]
                              [(and proactive-unwarded-site
                                    global-stasis-cd-ready?
                                    (> (dist2 ux uy (car proactive-unwarded-site) (cdr proactive-unwarded-site)) 6.5)
                                    (not (memv 2505 (uh-order-ids u))))
                               (spell-directive tag 'oracle 'move 'move 0
                                                (car proactive-unwarded-site)
                                                (cdr proactive-unwarded-site)
                                                'oracle-route-proactive-stasis-ward)]
                              [else #f])))
                     ;; Branch (d): AA-contested peel safety net when defenders are already revealed
                     ;; and Stasis Ward is on global cooldown / <50e so Oracle peels out of AA range!
                     (and aa-fallback-active?
                          (pair? ranged-aa-threats-105)
                          (let-values ([(px py) (safe-retreat-point ux uy ranged-aa-threats-105 home-x home-y 12.5)]) ; physics: 12.5t peel outside 10.5t AA contest
                            (spell-directive tag 'oracle 'move 'kite 0 px py
                                             'oracle-aa-contested-peel))))])]

             ;; --- PHOENIX (Graviton Beam 173/176) ---
             [(phoenix)
              (define ally-air-cnt
                (count-units-within ally-units ux uy 9.0
                                    (lambda ([a : Any]) (and (uh-flying? a) (unit-combat-relevant? a)))))
              (define enemy-aa-cnt (count-units-within all-enemies ux uy 8.5 enemy-anti-air-or-air-threat?))
              (define safe-lift? (or (>= ally-air-cnt 2) (< enemy-aa-cnt 2)))
              (: phoenix-lift-weight (-> Any Float))
              (define (phoenix-lift-weight e)
                (if (or (uh-flying? e) (not (sc2-enemy-unit-targetable? e)) (uh-hallucination? e))
                    0.0
                    (case (uh-type e)
                      [(siege-tank-sieged siege-tank) 150.0]
                      [(lurker lurker-mp lurker-burrowed lurker-mp-burrowed disruptor) 140.0]
                      [(immortal high-templar ghost infestor infestor-burrowed ravager) 130.0]
                      [(queen swarm-host swarm-host-mp cyclone) 115.0]
                      [(scv probe drone) 95.0]
                      [else 0.0])))
              (and (>= en 50.0)
                   (not (spellcaster-channel-protected? u))
                   safe-lift?
                   (let-values ([(ok? tgt _w)
                                 (best-unit-target
                                  ux uy 5.5 enemy-units
                                  (lambda ([e : Any])
                                    (and (> (phoenix-lift-weight e) 0.0)
                                         (not (uh-has-buff? e 'graviton-beam))
                                         (= (spell-unit-claim-count claims 'graviton-beam (uh-tag e) current-frame) 0)))
                                  phoenix-lift-weight)])
                     (and ok?
                          (let ([ttag (uh-tag tgt)])
                            (and (spell-claim-unit?! claims 'graviton-beam ttag current-frame 36 #:caster-tag tag #:max-casters 1)
                                 (spell-directive tag 'phoenix 'graviton-beam 'unit ttag
                                                  (uh-x tgt) (uh-y tgt) 'phoenix-graviton-lift-siege-lurker))))))]

             ;; --- DISRUPTOR (Purification Nova 2346 w/ 28-32f `31f` stagger + per-Disruptor 480f CD) ---
             [(disruptor)
              (define tracked-ready-f (hash-ref disruptor-nova-ht tag (lambda () -1)))
              ;; Reset per-Disruptor CD cleanly on frame rewind (`current-frame` jumped backwards > 600f)
              (define self-cd-ok?
                (or (< tracked-ready-f 0)
                    (>= current-frame tracked-ready-f)
                    (< current-frame (- tracked-ready-f (+ disruptor-nova-cd-frames 120)))))
              (define nova-ready?
                (and self-cd-ok?
                     (not (spellcaster-channel-protected? u))
                     (not (eq? (dyn-hash-ref u 'nova-ready? #t) #f))
                     (<= (safe-int (dyn-hash-ref u 'nova-cooldown 0) 0) 0)))
              (or
               (and nova-ready?
                    (disruptor-nova-stagger-ready? claims current-frame DISRUPTOR-NOVA-STAGGER-DEFAULT-FRAMES #:commit? #f)
                    (let ([best-seen-sc : Float 0.0]
                          [lead-nx : Float 0.0]
                          [lead-ny : Float 0.0])
                      (let-values ([(ok? _cx0 _cy0 _s)
                                    (best-enemy-cluster
                                     ux uy 13.5 enemy-units 1.5 0.0 ; physics: 13.0t Purification Nova reach + 0.5t cluster margin, 1.1s lead computed on ground-cl
                                     (lambda ([_cx : Float] [_cy : Float] [cl : (Listof Any)])
                                       (define ground-cl
                                         (for/list : (Listof Any) ([e (in-list cl)]
                                                                   #:when (not (uh-flying? e)))
                                           e))
                                       (define n-gr (length ground-cl))
                                       (define hv?
                                         (and (< n-gr 2)
                                              (for/or : Boolean ([e (in-list ground-cl)])
                                                (and (memq (uh-type e) '(siege-tank-sieged lurker-burrowed lurker-mp-burrowed colossus ravager marauder stalker))
                                                     #t))))
                                       (cond
                                         [(not (or (>= n-gr 2) hv?)) 0.0]
                                         [else
                                          (define-values (tx ty)
                                            (compute-disruptor-lead-nova-target ux uy ground-cl))
                                          (if (and (not (spell-point-claimed? claims 'purification-nova tx ty 2.0 current-frame))
                                                   (count-within-at-most?
                                                    ally-units tx ty 1.5 1
                                                    (lambda ([a : Any]) (and (not (uh-flying? a)) (not (uh-hallucination? a))))))
                                              (let ([sc (+ (* 40.0 (->float n-gr))
                                                           (* 0.1 (sum-units-fl ground-cl protoss-cached-hp)))])
                                                (when (> sc best-seen-sc)
                                                  (set! best-seen-sc sc)
                                                  (set! lead-nx tx)
                                                  (set! lead-ny ty))
                                                sc)
                                              0.0)])))])
                        (and ok?
                             (> best-seen-sc 0.0)
                             (disruptor-nova-stagger-ready? claims current-frame DISRUPTOR-NOVA-STAGGER-DEFAULT-FRAMES #:commit? #t)
                             (spell-claim-point?! claims 'purification-nova lead-nx lead-ny 2.0 current-frame 31)
                             (begin
                               (hash-set! disruptor-nova-ht tag (+ current-frame disruptor-nova-cd-frames))
                               (spell-directive tag 'disruptor 'purification-nova 'point 0 lead-nx lead-ny
                                                'disruptor-nova-stagger-clump))))))
               ;; W68-P0-3: On-cooldown Disruptor immediate 5.0t rear pullback & ready 4.2t rear standoff
               (and (not nova-ready?)
                    (not (spellcaster-channel-protected? u))
                    (any-unit-within? enemy-units ux uy 16.0 unit-combat-relevant?)
                    (let-values ([(ok-r? rx ry proj)
                                  (compute-pure-caster-rear-standoff u ally-units enemy-units
                                                                     #:home-x home-x #:home-y home-y
                                                                     #:standoff-tiles CASTER-REAR-STANDOFF-SPENT-TILES)])
                      (and ok-r?
                           (> proj -4.5) ; physics: pull on-cooldown Disruptor back to 5.0t rear standoff
                           (spell-directive tag 'disruptor 'move 'kite 0 rx ry 'disruptor-post-cast-rear-standoff))))
               (and (not (spellcaster-channel-protected? u))
                    (any-unit-within? enemy-units ux uy 18.0 unit-combat-relevant?)
                    (let-values ([(ok-s? rx ry proj)
                                  (compute-pure-caster-rear-standoff u ally-units enemy-units
                                                                     #:home-x home-x #:home-y home-y
                                                                     #:standoff-tiles CASTER-REAR-STANDOFF-DEFAULT-TILES)])
                      (and ok-s?
                           (> proj (- 0.0 CASTER-REAR-STANDOFF-MIN-TILES)) ; physics: keep Disruptor >=3.5t behind frontline centroid
                           (spell-directive tag 'disruptor 'move 'kite 0 rx ry 'disruptor-rear-standoff-leash)))))]

             [else #f]))
         (if dir
             (values (cons dir acc) (cons tag used))
             (values acc used))]))))

  ;; Phase B: Post-storm dry High Templars (< 50 energy) -> Hold merge if a friendly ready Nexus
  ;; (`>= 50e`, off `4126` Energy Recharge cooldown) is within `rech-approach-rng` (`max 18.0, +3.5t`)
  ;; and can recharge for Psi Storm; otherwise Archon pair merge vs unpaired kite.
  (define rech-rng (sc2-spell-cast-range 'nexus-energy-recharge 14.5))
  (define rech-approach-rng (max 18.0 (+ rech-rng 3.5)))
  (define rech-cd (sc2-spell-cooldown-frames 'nexus-energy-recharge 1344))
  (define recharge-ready-nexuses : (Listof Any)
    (if (and storm-ok?
             (= (spell-unit-claim-count claims 'nexus-energy-recharge 1 current-frame) 0))
        (for/list : (Listof Any)
                  ([b (in-list ally-buildings)]
                   #:when (and (hash? b)
                               (eq? (uh-type b) 'nexus)
                               (>= (safe-fl (dyn-hash-ref b 'build-progress 1.0) 1.0) 1.0)
                               (>= (uh-energy b) 50.0)))
          b)
        '()))
  (define (ht-awaiting-nexus-recharge? [u : Any]) : Any
    (and (pair? recharge-ready-nexuses)
         (let ([ux (uh-x u)] [uy (uh-y u)])
           (let loop-nx : Any ([rem : (Listof Any) recharge-ready-nexuses])
             (cond
               [(null? rem) #f]
               [(<= (dist2 ux uy (uh-x (car rem)) (uh-y (car rem))) rech-approach-rng) (car rem)]
               [else (loop-nx (cdr rem))])))))
  ;; True when Psi Storm is genuinely unresearched (excluding bare-Nexus synthetic arena skirmishes
  ;; that pre-spawn High Templars without tech structures or explicit upgrade lists).
  (define real-unresearched-storm? : Boolean
    (and (not storm-ok?)
         (or (null? ally-buildings)
             (for/or : Boolean ([b (in-list ally-buildings)])
               (and (hash? b)
                    (not (memq (uh-type b) '(nexus assimilator pylon))))))))
  (: ht-melee-threat-45t? (-> Any Boolean))
  (define (ht-melee-threat-45t? u)
    (any-unit-within?
     all-enemies (uh-x u) (uh-y u) 4.5 ; physics: <=4.5t melee Zealot/Ling dive threat on fragile HT
     (lambda ([e : Any])
       (and (sc2-enemy-unit-targetable? e)
            (not (not (memq (uh-type e)
                            '(zealot zergling baneling dark-templar ultralisk broodling hellbat))))))))
  (define total-live-ht-cnt : Integer (length friendly-hts))
  (define high-en-ht-cnt : Integer
    (for/fold ([c : Integer 0]) ([u (in-list friendly-hts)])
      (if (>= (uh-energy u) 75.0) (add1 c) c))) ; physics: >=75.0e Psi Storm cast-ready HTs
  (define enemy-tank-cnt-ht : Integer
    (for/fold ([tc : Integer 0]) ([e (in-list all-enemies)])
      (if (memq (uh-type e) '(siege-tank siege-tank-sieged)) (add1 tc) tc)))
  (define storm-ht-floor-cnt : Integer (if (>= enemy-tank-cnt-ht 4) 4 2)) ; pro-data: >=4 Siege Tanks preserves 4 Storm HTs (9t Storm outranges 3t Archon)
  (define excess-ht-stockpile? : Boolean (>= total-live-ht-cnt (+ storm-ht-floor-cnt 2))) ; pro-data: >=4 live HTs (>=6 vs Tank wall) unlocks <75e excess Archon merge
  (define excess-reserve-cnt : Integer (max 0 (- storm-ht-floor-cnt high-en-ht-cnt))) ; pro-data: reserve Storm HT floor before Archon merge
  (: ht-feedback-threat-9t? (-> Any Float Boolean))
  (define (ht-feedback-threat-9t? u en)
    (and (>= en 50.0) ; physics: >=50.0e retains HT when enemy Feedback caster is within 9.0t
         (any-unit-within? enemy-units (uh-x u) (uh-y u) 9.0
                           (lambda ([e : Any]) (> (ht-feedback-priority e) 0.0)))))
  (: ht-merge-eligible? (-> Any Boolean))
  (define (ht-merge-eligible? u)
    (and (hash? u)
         (eq? (uh-type u) 'high-templar)
         (> (uh-tag u) 0)
         (not (uh-hallucination? u))
         (not (spellcaster-channel-protected? u))
         (let* ([en (uh-energy u)]
                [healthy? (>= (uh-hp-ratio u) 0.50)] ; physics: >=50% HP+shield healthy HT
                [melee-45t? (ht-melee-threat-45t? u)]
                [combat-85t?
                 (any-unit-within?
                  all-enemies (uh-x u) (uh-y u) 8.5 ; physics: <=8.5t close gunfire combat envelope
                  (lambda ([e : Any])
                    (and (sc2-enemy-unit-targetable? e)
                         (unit-combat-relevant? e))))])
           (and
            ;; W48-OPEN-2: Never prematurely merge healthy >=50e HTs (or >=35e HTs with Storm researched
            ;; when no melee Zealot/Ling is within 4.5t) -- preserve Psi Storm casts!
            (or (< en 35.0) ; physics: <35.0e genuinely dry/EMP'd HT merges cleanly into Archon
                (and (< en 50.0) ; physics: 35..49.9e HT only merges if wounded, melee-dove <=4.5t, or Storm unresearched
                     (or (not storm-ok?)
                         (not healthy?)
                         melee-45t?))
                (and real-unresearched-storm?
                     combat-85t? ; physics: active <=8.5t combat emergency merge for pre-Storm HTs (<=74e)
                     (<= en 74.0))) ; physics: <=74.0e pre-Storm HT in close combat merges into Archon
            (not (and (not (and real-unresearched-storm? combat-85t? (<= en 74.0)))
                      (ht-feedback-threat-9t? u en)))))))
  (define dry-hts : (Listof Any)
    (if (null? friendly-hts)
        '()
        (let* ([base-dry
                (for/list : (Listof Any)
                          ([u (in-list friendly-hts)]
                           #:when (and (ht-merge-eligible? u)
                                       (not (memv (uh-tag u) used-tags))))
                  u)]
               [base-tags (map uh-tag base-dry)]
               [excess-cands
                (if (not excess-ht-stockpile?)
                    '()
                    (sort
                     (for/list : (Listof Any)
                               ([u (in-list friendly-hts)]
                                #:when (and (hash? u)
                                            (eq? (uh-type u) 'high-templar)
                                            (> (uh-tag u) 0)
                                            (not (uh-hallucination? u))
                                            (not (spellcaster-channel-protected? u))
                                            (not (memv (uh-tag u) used-tags))
                                            (not (memv (uh-tag u) base-tags))
                                            (< (uh-energy u) 75.0) ; physics: <75.0e cannot cast Psi Storm
                                            (not (ht-feedback-threat-9t? u (uh-energy u)))))
                       u)
                     (lambda ([a : Any] [b : Any]) (< (uh-energy a) (uh-energy b)))))]
               [excess-take (max 0 (- (length excess-cands) excess-reserve-cnt))])
          (append base-dry (take excess-cands excess-take)))))
  (define dry-lt50-cnt : Integer
    (for/fold ([c : Integer 0]) ([u (in-list dry-hts)])
      (if (< (uh-energy u) (if excess-ht-stockpile? 75.0 50.0)) (add1 c) c))) ; physics: <50e (or <75e excess) mergeable HT count
  (define-values (recharge-dirs-rev mergeable-dry-hts)
    (if (or (null? recharge-ready-nexuses)
            under-home-nexus-attack?
            (and (>= dry-lt50-cnt 2) (even? dry-lt50-cnt))) ; physics: never split an even < 50e Templar Archon merge pair
        (values dirs-rev dry-hts)
        (let loop-r : (Values (Listof spell-directive) (Listof Any))
             ([rem : (Listof Any) dry-hts]
              [acc : (Listof spell-directive) dirs-rev]
              [keep-rev : (Listof Any) '()]
              [recharged? : Boolean #f])
          (cond
            [(null? rem) (values acc (reverse keep-rev))]
            [else
             (define ht (car rem))
             (define nx
               (and (not recharged?)
                    (not (any-unit-within? all-enemies (uh-x ht) (uh-y ht) 18.0 unit-combat-relevant?)) ; physics: 18.0t combat guard prioritizes Archon warp
                    (ht-awaiting-nexus-recharge? ht)))
             (cond
               [nx
                (define d-nx (dist2 (uh-x ht) (uh-y ht) (uh-x nx) (uh-y nx)))
                (if (<= d-nx rech-rng)
                    (begin
                      (spell-claim-unit?! claims 'nexus-energy-recharge 1 current-frame rech-cd #:caster-tag (uh-tag nx))
                      (loop-r (cdr rem)
                              (cons (spell-directive (uh-tag nx) 'nexus 'nexus-energy-recharge 'unit (uh-tag ht)
                                                     (uh-x ht) (uh-y ht) 'nexus-energy-recharge-ht)
                                    acc)
                              keep-rev
                              #t))
                    (loop-r (cdr rem)
                            (cons (spell-directive (uh-tag ht) 'high-templar 'move 'move 0
                                                   (uh-x nx) (uh-y nx) 'ht-approach-nexus-recharge)
                                  acc)
                            keep-rev
                            #t))]
               [else
                (loop-r (cdr rem) acc (cons ht keep-rev) recharged?)])]))))

  (define-values (phase-b-rev phase-b-seen)
    (if (null? mergeable-dry-hts)
        (values recharge-dirs-rev used-tags)
        (let loop : (Values (Listof spell-directive) (Listof Integer))
             ([rem : (Listof Any) mergeable-dry-hts]
              [acc : (Listof spell-directive) recharge-dirs-rev]
              [seen : (Listof Integer) used-tags])
          (cond
            [(null? rem) (values acc seen)]
            [else
             (define ht1 (car rem))
             (define t1 (uh-tag ht1))
             (cond
               [(memv t1 seen) (loop (cdr rem) acc seen)]
               [else
                (define x1 (uh-x ht1))
                (define y1 (uh-y ht1))
                ;; Find closest mergeable HT partner within 20.0 tiles
                (define-values (partner best-d)
                  (for/fold ([best : Any #f]
                             [bd : Float 20.001])
                            ([cand (in-list (cdr rem))])
                    (define ctag (uh-tag cand))
                    (if (memv ctag seen)
                        (values best bd)
                        (let ([d (dist2 x1 y1 (uh-x cand) (uh-y cand))])
                          (if (< d bd)
                              (values cand d)
                              (values best bd))))))
                (cond
                  [(and (hash? partner)
                        (or (and (<= best-d 14.0) ; physics: <= 14.0t EMP'd / post-Storm (< 50e) Templars merge promptly in all postures
                                 (< (uh-energy ht1) 50.0) ; physics: < 50.0 energy dry Templar
                                 (< (uh-energy partner) 50.0)) ; physics: < 50.0 energy dry partner
                            (and excess-ht-stockpile? ; W58-P1-4A: excess >=4 HT stockpile merges <75e pairs promptly
                                 (<= best-d 14.0) ; physics: <= 14.0t Archon pair merge radius
                                 (< (uh-energy ht1) 75.0)
                                 (< (uh-energy partner) 75.0))
                            (and real-unresearched-storm? ; physics: pre-Storm (<= 74e) HT pair merges in <= 8.5t combat
                                 (<= (uh-energy ht1) 74.0)
                                 (<= (uh-energy partner) 74.0))
                            (let ([mx (* 0.5 (+ x1 (uh-x partner)))]
                                  [my (* 0.5 (+ y1 (uh-y partner)))])
                              (not (any-unit-within?
                                    all-enemies mx my 8.5
                                    (lambda ([e : Any])
                                      (and (sc2-enemy-unit-targetable? e)
                                           (unit-combat-relevant? e))))))))
                   (define t2 (uh-tag partner))
                   (define mx (* 0.5 (+ x1 (uh-x partner))))
                   (define my (* 0.5 (+ y1 (uh-y partner))))
                   (hash-set! (spell-claims-ht-merge-lock-until claims) t1 (+ current-frame HT-POST-STORM-ARCHON-MERGE-WINDOW-FRAMES))
                   (hash-set! (spell-claims-ht-merge-lock-until claims) t2 (+ current-frame HT-POST-STORM-ARCHON-MERGE-WINDOW-FRAMES))
                   (loop (cdr rem)
                         (cons (spell-directive t1 'high-templar 'morph-archon 'pair t2 mx my
                                                'ht-post-storm-archon-merge)
                               acc)
                         (cons t1 (cons t2 seen)))]
                  [else
                   ;; Unpaired dry HT: pull back to 5.0t rear standoff behind frontline (or safe retreat if isolated)
                   (define merge-until (hash-ref (spell-claims-ht-merge-lock-until claims) t1 (lambda () -1)))
                   (define threatened? (any-unit-within? all-enemies x1 y1 14.0 sc2-enemy-unit-targetable?)) ; physics: 14.0t threat pullback horizon
                   (if (and (>= current-frame merge-until) threatened?)
                       (let-values ([(ok-r? rx ry proj)
                                     (compute-pure-caster-rear-standoff ht1 ally-units enemy-units
                                                                        #:home-x home-x #:home-y home-y
                                                                        #:standoff-tiles CASTER-REAR-STANDOFF-SPENT-TILES)])
                         (if (and ok-r? (> proj -4.5)) ; physics: pull spent HT back to 5.0t rear standoff
                             (loop (cdr rem)
                                   (cons (spell-directive t1 'high-templar 'move 'kite 0 rx ry
                                                          'ht-post-cast-rear-standoff)
                                         acc)
                                   (cons t1 seen))
                             (if (any-unit-within? all-enemies x1 y1 10.0 sc2-enemy-unit-targetable?)
                                 (let-values ([(rx2 ry2) (safe-retreat-point x1 y1 all-enemies home-x home-y 8.0)])
                                   (loop (cdr rem)
                                         (cons (spell-directive t1 'high-templar 'move 'kite 0 rx2 ry2
                                                                'ht-unpaired-dry-kite)
                                               acc)
                                         (cons t1 seen)))
                                 (loop (cdr rem) acc (cons t1 seen)))))
                       (loop (cdr rem) acc (cons t1 seen)))])])]))))
  ;; W68-P0-3: Any remaining unmerged cast-spent (<50e, incl. 35..49.9e post-Storm) HT pulls back immediately to 5.0t rear standoff
  (define final-with-spent-ht-rev
    (for/fold ([acc : (Listof spell-directive) phase-b-rev])
              ([ht (in-list friendly-hts)]
               #:when (and (hash? ht)
                           (> (uh-tag ht) 0)
                           (not (memv (uh-tag ht) phase-b-seen))
                           (not (uh-hallucination? ht))
                           (not (spellcaster-channel-protected? ht))
                           (< (uh-energy ht) 50.0))) ; physics: <50.0e cast-spent HT cannot Storm or Feedback
      (define tid (uh-tag ht))
      (define merge-until (hash-ref (spell-claims-ht-merge-lock-until claims) tid (lambda () -1)))
      (if (and (>= current-frame merge-until)
               (any-unit-within? enemy-units (uh-x ht) (uh-y ht) 16.0 unit-combat-relevant?))
          (let-values ([(ok-r? rx ry proj)
                        (compute-pure-caster-rear-standoff ht ally-units enemy-units
                                                           #:home-x home-x #:home-y home-y
                                                           #:standoff-tiles CASTER-REAR-STANDOFF-SPENT-TILES)])
            (if (and ok-r? (> proj -4.5)) ; physics: pull cast-spent HT back to 5.0t rear standoff
                (cons (spell-directive tid 'high-templar 'move 'kite 0 rx ry 'ht-post-cast-rear-standoff) acc)
                acc))
          acc)))
  (reverse final-with-spent-ht-rev)))

;; Plan #115-calibrated Protoss spellcaster micro (`sentry`, `high-templar`, `oracle`)
;; enforcing Sentry `246f` GS / `~27f` Force Field stagger / `<1.8` ally trap guard,
;; HT `<=1` FF / Feedback priority / paired dry-HT `morph-archon`, and Oracle `[P0]`
;; strict 1-command-per-frame mutex + `>=60f` Pulsar Beam dwell.
(: plan-protoss-spellcaster-micro
   (->* ((Listof Any) (Listof Any))
        (#:claims spell-claims
         #:current-frame Integer
         #:ally-buildings (Listof Any)
         #:enemy-buildings (Listof Any)
         #:effects (Listof Any)
         #:researched-upgrades (Listof Any)
         #:psi-storm-researched? Boolean
         #:home-x Float
         #:home-y Float
         #:natural-x Float
         #:natural-y Float
         #:enemy-base-x Float
         #:enemy-base-y Float
         #:choke-points (Listof (Pairof Real Real))
         #:exclude-tags (Listof Integer)
         #:carrier-mode Symbol
         #:perception Any
         #:owm-tech-entropy Real
         #:owm-enemy-staleness-sec Real
         #:enemy-ranged-known? Boolean
         #:combat-squad-active? Boolean)
        (Listof spell-directive)))
(define (plan-protoss-spellcaster-micro
         ally-units enemy-units
         #:claims [claims (make-spell-claims)]
         #:current-frame [current-frame 0]
         #:ally-buildings [ally-buildings '()]
         #:enemy-buildings [enemy-buildings '()]
         #:effects [effects '()]
         #:researched-upgrades [researched-upgrades '()]
         #:psi-storm-researched? [psi-storm-researched? #t]
         #:home-x [home-x SC2-DEFAULT-HOME-BASE-X]
         #:home-y [home-y SC2-DEFAULT-HOME-BASE-Y]
         #:natural-x [natural-x SC2-DEFAULT-NATURAL-X]
         #:natural-y [natural-y SC2-DEFAULT-NATURAL-Y]
         #:enemy-base-x [enemy-base-x SC2-DEFAULT-ENEMY-BASE-X]
         #:enemy-base-y [enemy-base-y SC2-DEFAULT-ENEMY-BASE-Y]
         #:choke-points [choke-points '()]
         #:exclude-tags [exclude-tags '()]
         #:carrier-mode [carrier-mode 'auto]
         #:perception [fp #f]
         #:owm-tech-entropy [owm-tech-entropy 0.0]
         #:owm-enemy-staleness-sec [owm-enemy-staleness-sec -1.0]
         #:enemy-ranged-known? [enemy-ranged-known? #f]
         #:combat-squad-active? [combat-squad-active? #f])
  (define-values (casters friendly-hts)
    (for/fold ([cs : (Listof Any) '()]
               [hts : (Listof Any) '()]
               #:result (values (reverse cs) (reverse hts)))
              ([u (in-list ally-units)]
               #:when (hash? u))
      (define sym (uh-type u))
      (define next-hts (if (eq? sym 'high-templar) (cons u hts) hts))
      (if (memq sym PROTOSS-CASTER-SYMS)
          (let ([t (uh-tag u)])
            (values (if (and (> t 0) (not (memv t exclude-tags))) (cons u cs) cs)
                    next-hts))
          (values cs next-hts))))
  (if (null? casters)
      '()
      (run-protoss-spellcaster-micro
       casters friendly-hts ally-units enemy-units claims current-frame
       ally-buildings enemy-buildings effects researched-upgrades psi-storm-researched?
       home-x home-y natural-x natural-y enemy-base-x enemy-base-y
       choke-points exclude-tags carrier-mode
       #:perception fp
       #:owm-tech-entropy owm-tech-entropy
       #:owm-enemy-staleness-sec owm-enemy-staleness-sec
       #:enemy-ranged-known? enemy-ranged-known?
       #:combat-squad-active? combat-squad-active?)))

;; -----------------------------------------------------------------------------
;; 9. Unified Multi-Race Spellcaster Entrypoints
;; -----------------------------------------------------------------------------

;; Plan pro-calibrated spellcaster micro across Zerg, Terran, and Protoss casters
;; in a single pass after pruning expired `spell-claims`.
(: step-pro-spellcaster-micro!
   (->* ((Listof Any) (Listof Any))
        (#:claims spell-claims
         #:current-frame Integer
         #:ally-buildings (Listof Any)
         #:enemy-buildings (Listof Any)
         #:effects (Listof Any)
         #:researched-upgrades (Listof Any)
         #:psi-storm-researched? Boolean
         #:yamato-researched? Boolean
         #:ghost-cloak-researched? Boolean
         #:interference-matrix-researched? Boolean
         #:neural-parasite-researched? Boolean
         #:microbial-shroud-ok? Boolean
         #:microbial-shroud-energy Float
         #:home-x Float
         #:home-y Float
         #:natural-x Float
         #:natural-y Float
         #:enemy-base-x Float
         #:enemy-base-y Float
         #:inject-queen-tags (Listof Integer)
         #:choke-points (Listof (Pairof Real Real))
         #:exclude-tags (Listof Integer)
         #:carrier-mode Symbol
         #:perception Any
         #:owm-tech-entropy Real
         #:owm-enemy-staleness-sec Real
         #:enemy-ranged-known? Boolean
         #:combat-squad-active? Boolean)
        (Listof spell-directive)))
(define (step-pro-spellcaster-micro!
         ally-units enemy-units
         #:claims [claims (make-spell-claims)]
         #:current-frame [current-frame 0]
         #:ally-buildings [ally-buildings '()]
         #:enemy-buildings [enemy-buildings '()]
         #:effects [effects '()]
         #:researched-upgrades [researched-upgrades '()]
         #:psi-storm-researched? [psi-storm-researched? #t]
         #:yamato-researched? [yamato-researched? #t]
         #:ghost-cloak-researched? [ghost-cloak-researched? #t]
         #:interference-matrix-researched? [interference-matrix-researched? #t]
         #:neural-parasite-researched? [neural-parasite-researched? #t]
         #:microbial-shroud-ok? [microbial-shroud-ok? #t]
         #:microbial-shroud-energy [microbial-shroud-energy 75.0]
         #:home-x [home-x SC2-DEFAULT-HOME-BASE-X]
         #:home-y [home-y SC2-DEFAULT-HOME-BASE-Y]
         #:natural-x [natural-x SC2-DEFAULT-NATURAL-X]
         #:natural-y [natural-y SC2-DEFAULT-NATURAL-Y]
         #:enemy-base-x [enemy-base-x SC2-DEFAULT-ENEMY-BASE-X]
         #:enemy-base-y [enemy-base-y SC2-DEFAULT-ENEMY-BASE-Y]
         #:inject-queen-tags [inject-queen-tags '()]
         #:choke-points [choke-points '()]
         #:exclude-tags [exclude-tags '()]
         #:carrier-mode [carrier-mode 'auto]
         #:perception [fp #f]
         #:owm-tech-entropy [owm-tech-entropy 0.0]
         #:owm-enemy-staleness-sec [owm-enemy-staleness-sec -1.0]
         #:enemy-ranged-known? [enemy-ranged-known? #f]
         #:combat-squad-active? [combat-squad-active? #f])
  (prune-spell-claims! claims current-frame)
  (define-values (z-casters z-mutas t-casters t-scvs dmg-units p-casters p-hts p-dts)
    (for/fold ([zs : (Listof Any) '()]
               [zms : (Listof Any) '()]
               [ts : (Listof Any) '()]
               [scvs : (Listof Any) '()]
               [dmgs : (Listof Any) '()]
               [ps : (Listof Any) '()]
               [hts : (Listof Any) '()]
               [dts : (Listof Any) '()]
               #:result (values (reverse zs) (reverse zms) (reverse ts) (reverse scvs)
                                (reverse dmgs) (reverse ps) (reverse hts) (reverse dts)))
              ([u (in-list ally-units)]
               #:when (hash? u))
      (define sym (uh-type u))
      (define next-dmgs (if (ally-repair-target-valid? u) (cons u dmgs) dmgs))
      (cond
        [(memq sym ZERG-CASTER-SYMS)
         (define t (uh-tag u))
         (values (if (and (> t 0) (not (memv t exclude-tags))) (cons u zs) zs) zms ts scvs next-dmgs ps hts dts)]
        [(eq? sym 'mutalisk)
         (define t (uh-tag u))
         (values zs (if (and (> t 0) (not (uh-hallucination? u)) (not (memv t exclude-tags))) (cons u zms) zms)
                 ts scvs next-dmgs ps hts dts)]
        [(eq? sym 'scv)
         (define t (uh-tag u))
         (values zs zms ts (if (and (> t 0) (not (memv t exclude-tags))) (cons u scvs) scvs) next-dmgs ps hts dts)]
        [(memq sym TERRAN-CASTER-SYMS)
         (define t (uh-tag u))
         (values zs zms (if (and (> t 0) (not (memv t exclude-tags))) (cons u ts) ts) scvs next-dmgs ps hts dts)]
        [(memq sym PROTOSS-CASTER-SYMS)
         (define t (uh-tag u))
         (define next-hts (if (eq? sym 'high-templar) (cons u hts) hts))
         (values zs zms ts scvs next-dmgs (if (and (> t 0) (not (memv t exclude-tags))) (cons u ps) ps) next-hts dts)]
        [(eq? sym 'dark-templar)
         (define t (uh-tag u))
         (values zs zms ts scvs next-dmgs ps hts
                 (if (and (> t 0) (not (uh-hallucination? u)) (not (memv t exclude-tags))) (cons u dts) dts))]
        [else
         (values zs zms ts scvs next-dmgs ps hts dts)])))
  (define t-repair-targets
    (if (null? t-scvs)
        '()
        (for/fold ([acc : (Listof Any) dmg-units]
                   #:result acc)
                  ([b (in-list ally-buildings)]
                   #:when (hash? b))
          (if (ally-repair-target-valid? b) (cons b acc) acc))))
  (define eff-t-casters
    (if (and (pair? t-scvs) (pair? t-repair-targets))
        (if (null? t-casters) t-scvs (append t-casters t-scvs))
        t-casters))
  (define full-ally-units : (Listof Any)
    (if (and (or (pair? z-casters) (pair? z-mutas) (pair? p-dts))
             (frame-perception? fp)
             (pair? (frame-perception-ally-combat-units fp)))
        (let ([seen ((inst make-hasheqv Integer Boolean))]
              [acc : (Listof Any) '()])
          (for ([u (in-list ally-units)] #:when (hash? u))
            (define t (uh-tag u))
            (when (> t 0) (hash-set! seen t #t))
            (set! acc (cons u acc)))
          (for ([u (in-list (frame-perception-ally-combat-units fp))] #:when (hash? u))
            (define t (uh-tag u))
            (unless (and (> t 0) (hash-has-key? seen t))
              (when (> t 0) (hash-set! seen t #t))
              (set! acc (cons u acc))))
          (for ([u (in-list (frame-perception-ally-detectors fp))] #:when (hash? u))
            (define t (uh-tag u))
            (unless (and (> t 0) (hash-has-key? seen t))
              (when (> t 0) (hash-set! seen t #t))
              (set! acc (cons u acc))))
          (reverse acc))
        ally-units))
  (cond
    [(and (null? z-casters) (null? z-mutas) (null? eff-t-casters) (null? p-casters) (null? p-dts)) '()]
    [else
     (parameterize ([current-spell-xy-table
                     (or (current-spell-xy-table) ((inst make-hasheq Any spell-xy-index)))])
       (define-values (z-dirs t-dirs p-dirs)
         (parameterize ([current-spell-flying-cache ((inst make-hasheq Any Symbol))])
           (define z-caster-dirs
             (if (null? z-casters)
                 '()
                 (run-zerg-spellcaster-micro
                  z-casters full-ally-units enemy-units claims current-frame
                  ally-buildings enemy-buildings effects home-x home-y
                  enemy-base-x enemy-base-y inject-queen-tags exclude-tags
                  researched-upgrades neural-parasite-researched?
                  microbial-shroud-ok? microbial-shroud-energy carrier-mode
                  #:perception fp)))
           (define z-muta-dirs
             (if (< (length z-mutas) MUTA-MAGIC-BOX-MIN-COUNT)
                 '()
                 (plan-mutalisk-magic-box
                  z-mutas enemy-units
                  #:exclude-tags exclude-tags
                  #:ally-entities (if (null? ally-buildings)
                                      full-ally-units
                                      (append full-ally-units ally-buildings)))))
           (define p-caster-dirs
             (if (null? p-casters)
                 '()
                 (run-protoss-spellcaster-micro
                  p-casters p-hts full-ally-units enemy-units claims current-frame
                  ally-buildings enemy-buildings effects researched-upgrades psi-storm-researched?
                  home-x home-y natural-x natural-y enemy-base-x enemy-base-y
                  choke-points exclude-tags carrier-mode
                  #:perception fp
                  #:owm-tech-entropy owm-tech-entropy
                  #:owm-enemy-staleness-sec owm-enemy-staleness-sec
                  #:enemy-ranged-known? enemy-ranged-known?
                  #:combat-squad-active? combat-squad-active?)))
           (define p-dt-dirs
             (if (null? p-dts)
                 '()
                 (plan-dt-blink-pf-snipe
                  p-dts enemy-units enemy-buildings claims current-frame
                  #:researched-upgrades researched-upgrades
                  #:exclude-tags exclude-tags)))
           (values
            (cond [(null? z-muta-dirs) z-caster-dirs]
                  [(null? z-caster-dirs) z-muta-dirs]
                  [else (append z-caster-dirs z-muta-dirs)])
            (if (null? eff-t-casters)
                '()
                (run-terran-spellcaster-micro
                 eff-t-casters full-ally-units enemy-units claims current-frame
                 ally-buildings enemy-buildings effects researched-upgrades
                 yamato-researched? home-x home-y exclude-tags t-repair-targets
                 ghost-cloak-researched? interference-matrix-researched?
                 #:perception fp))
            (cond [(null? p-dt-dirs) p-caster-dirs]
                  [(null? p-caster-dirs) p-dt-dirs]
                  [else (append p-caster-dirs p-dt-dirs)]))))
       (cond
         [(and (null? z-dirs) (null? t-dirs)) p-dirs]
         [(and (null? t-dirs) (null? p-dirs)) z-dirs]
         [(and (null? z-dirs) (null? p-dirs)) t-dirs]
         [else (append z-dirs t-dirs p-dirs)]))]))

;; -----------------------------------------------------------------------------
;; 9. L38-P0-1a / 1b: DT ShadowStride PF Snipe & Burrowed Widow Mine Helpers
;; -----------------------------------------------------------------------------

(: shadow-stride-researched? (-> (Listof Any) Boolean))
(define (shadow-stride-researched? researched-upgrades)
  (for/or : Boolean ([up (in-list researched-upgrades)])
    (or (eqv? up 141)
        (let ([s (safe-sym up 'unknown)])
          (and (memq s '(shadow-stride shadow-strike effect-shadow-stride dark-templar-blink)) #t)))))

(: detector-unit-or-bldg-sym? (-> Symbol Boolean))
(define (detector-unit-or-bldg-sym? s)
  (and (memq s '(observer observer-siege-mode overseer overseer-siege-mode raven
                 photon-cannon missile-turret spore-crawler))
       #t))

;; Exact detection check for `widow-mine-burrowed`: NEVER target `cloak=1` undetected mines;
;; targetable iff unburrowed, explicitly detected (`cloak=2/3/4`), or within `11.0t` of a
;; friendly mobile/static detector when the observation omits `cloak`.
(: widow-mine-detected-targetable? (-> Any (Listof Any) Boolean))
(define (widow-mine-detected-targetable? wm ally-entities)
  (cond
    [(not (hash? wm)) #f]
    [(dyn-u-snapshot-flag wm) #f]
    [else
     (define raw-t (uh-raw-type wm))
     (define burrowed?
       (or (eq? raw-t 'widow-mine-burrowed)
           (dyn-u-burrowed-flag wm)))
     (cond
       [(not burrowed?) #t]
       [else
        (define cs (dyn-u-cloak-state wm))
        (cond
          [(eq? cs 'undetected) #f]
          [(or (eq? cs 'detected) (eq? cs 'not-cloaked)) #t]
          [else
           (define wmx (uh-x wm))
           (define wmy (uh-y wm))
           (for/or : Boolean ([a (in-list ally-entities)]
                              #:when (and (hash? a)
                                          (detector-unit-or-bldg-sym? (uh-raw-type a))))
             (define dx (- wmx (uh-x a)))
             (define dy (- wmy (uh-y a)))
             (<= (+ (* dx dx) (* dy dy)) 121.0))])])]))

(: dt-angle-diff (-> Float Float Float))
(define (dt-angle-diff a b)
  (define raw (- a b))
  (define pi-fl (exact->inexact pi))
  (define two-pi (* 2.0 pi-fl))
  (let loop ([v raw])
    (cond
      [(> v pi-fl) (loop (- v two-pi))]
      [(< v (- pi-fl)) (loop (+ v two-pi))]
      [else v])))

(: dt-clamp-blink-target (-> Float Float Float Float Float Float Float (Values Float Float)))
(define (dt-clamp-blink-target ux uy rx0 ry0 cx cy min-center-r)
  (define dx (- rx0 ux))
  (define dy (- ry0 uy))
  (define d (flsqrt (+ (* dx dx) (* dy dy))))
  (define-values (tx1 ty1)
    (if (> d SHADOW-STRIDE-MAX-RANGE)
        (let ([scale (/ SHADOW-STRIDE-MAX-RANGE (max 1e-4 d))])
          (values (+ ux (* scale dx)) (+ uy (* scale dy))))
        (values rx0 ry0)))
  (define pdx (- tx1 cx))
  (define pdy (- ty1 cy))
  (define pd (flsqrt (+ (* pdx pdx) (* pdy pdy))))
  (if (< pd min-center-r)
      (let* ([ox (if (> pd 0.05) pdx (- ux cx))]
             [oy (if (> pd 0.05) pdy (- uy cy))]
             [od (max 1e-4 (flsqrt (+ (* ox ox) (* oy oy))))]
             [px (+ cx (* min-center-r (/ ox od)))]
             [py (+ cy (* min-center-r (/ oy od)))]
             [cdx (- px ux)]
             [cdy (- py uy)]
             [cd (flsqrt (+ (* cdx cdx) (* cdy cdy)))])
        (if (> cd SHADOW-STRIDE-MAX-RANGE)
            (let ([s (/ SHADOW-STRIDE-MAX-RANGE (max 1e-4 cd))])
              (values (+ ux (* s cdx)) (+ uy (* s cdy))))
            (values px py)))
      (values tx1 ty1)))

(: dt-pf-ring-blink-target
   (-> Float Float Float Float Float Float Float Float Float Float (Values Float Float)))
(define (dt-pf-ring-blink-target ux uy tx0 ty0 th ring-r outer-r min-center-r d-tgt is-pf-flag)
  (define rx0 (+ tx0 (* ring-r (flcos th))))
  (define ry0 (+ ty0 (* ring-r (flsin th))))
  (define d-slot (dist2 ux uy rx0 ry0))
  (cond
    [(<= d-slot SHADOW-STRIDE-MAX-RANGE)
     (dt-clamp-blink-target ux uy rx0 ry0 tx0 ty0 min-center-r)]
    [(and (> is-pf-flag 0.5) (> d-tgt 0.1))
     ;; Exact circle-circle intersection on PF perimeter ring so every DT lands directly on the
     ;; 3.0..3.5t PF perimeter ring (instant melee swing, wide arc spread) rather than landing short
     ;; in the screening Marines/Hellbats!
     (define u-th (real->double-flonum (atan (- uy ty0) (- ux tx0))))
     (define r-cand (max ring-r outer-r))
     (define r-use
       (if (<= (- d-tgt r-cand) SHADOW-STRIDE-MAX-RANGE)
           r-cand
           (max min-center-r (- d-tgt SHADOW-STRIDE-MAX-RANGE))))
     (define denom (max 1e-4 (* 2.0 d-tgt r-use)))
     (define raw-cos (/ (- (+ (* d-tgt d-tgt) (* r-use r-use))
                           (* SHADOW-STRIDE-MAX-RANGE SHADOW-STRIDE-MAX-RANGE))
                        denom))
     (define clamped-cos (max -1.0 (min 1.0 raw-cos)))
     (define alpha-max (flacos clamped-cos))
     (define delta (dt-angle-diff th u-th))
     (define clamped-delta (max (- alpha-max) (min alpha-max delta)))
     (define final-th (+ u-th clamped-delta))
     (define rx1 (+ tx0 (* r-use (flcos final-th))))
     (define ry1 (+ ty0 (* r-use (flsin final-th))))
     (dt-clamp-blink-target ux uy rx1 ry1 tx0 ty0 min-center-r)]
    [else
     (dt-clamp-blink-target ux uy rx0 ry0 tx0 ty0 min-center-r)]))

;; L38-P0-1a + L39-P0-1b + L40-P0-1c: Coordinated Dark Templar `ShadowStride` (`2700`, upg `141`)
;; Planetary Fortress 1-shot perimeter-ring snipe + immediate PF focus-fire, followed by post-PF
;; static detector snipe (`missile-turret`/`photon-cannon`/`spore-crawler`) so surviving DTs go dark!
;; L40-P0-1c upgrades:
;;   1. Compute enemy ground-combat screen centroid near the PF (`<= 12.0t`); when a Bio/Hellbat
;;      screen blocks the direct approach side, bias PF perimeter slots onto the N/S/E flanking arcs
;;      STRICTLY away from the screen (`safe-th = threat-th + pi`, wings `[-2.00,-1.15]` & `[+1.15,+2.00]`)
;;      so DTs never blink straight onto the front edge into Hellbat/Bio splash!
;;   2. Whenever `dist(DT, assigned-slot) > SHADOW-STRIDE-MAX-RANGE (7.65t)`, emit cloaked flanking
;;      `move (16)` toward the lateral blink-launch point (bypassing the front screen cloaked!)
;;      rather than letting DTs blink short or fall through to `23` Attack-Move into Hellbats!
;;   3. Once `dist(DT, assigned-slot) <= 7.65t`, synchronized `ShadowStride (2700)` lands directly
;;      on the `3.0..3.45t` PF melee ring, with execution-confirmed `12f -> 314f` cooldown promotion.
(: plan-dt-blink-pf-snipe
   (->* ((Listof Any) (Listof Any) (Listof Any) spell-claims Integer)
        (#:researched-upgrades (Listof Any)
         #:shadow-stride-ok? (U Boolean 'auto)
         #:exclude-tags (Listof Integer))
        (Listof spell-directive)))
(define (plan-dt-blink-pf-snipe
         ally-units enemy-units enemy-buildings claims current-frame
         #:researched-upgrades [researched-upgrades '()]
         #:shadow-stride-ok? [shadow-stride-override 'auto]
         #:exclude-tags [exclude-tags '()])
  (define dts
    (for/list : (Listof Any) ([u (in-list ally-units)]
                              #:when (and (hash? u)
                                          (eq? (uh-type u) 'dark-templar)
                                          (not (uh-hallucination? u))
                                          (> (uh-tag u) 0)
                                          (not (memv (uh-tag u) exclude-tags))))
      u))
  (cond
    [(null? dts) '()]
    [else
     (define ss-ok?
       (if (boolean? shadow-stride-override)
           shadow-stride-override
           (shadow-stride-researched? researched-upgrades)))
     (define dt-blink-ht (spell-claims-dt-blink-ready-frame claims))
     (define dt-issue-ht (spell-claims-dt-blink-issue-state claims))
     (define all-enemies
       (if (null? enemy-buildings) enemy-units (append enemy-buildings enemy-units)))
     (define n-dts (exact->inexact (length dts)))
     (define dt-cx
       (/ (for/fold ([s : Float 0.0]) ([u (in-list dts)]) (+ s (uh-x u))) n-dts))
     (define dt-cy
       (/ (for/fold ([s : Float 0.0]) ([u (in-list dts)]) (+ s (uh-y u))) n-dts))
     ;; L43-P0-1a (`p15` Detection-First Priority Inversion + Simultaneous Multi-Detector Blitz!):
     ;; Priority 1: ALL live visible enemy static detectors (`missile-turret`, `photon-cannon`,
     ;; `spore-crawler`) within `<= 20.0t` of the DT squad -- EVEN WHEN a Planetary Fortress is
     ;; present! When `>= 2` static detectors exist (like `p15`'s North & South Turrets), split the
     ;; North & South DT wings to blink onto BOTH turrets simultaneously so both evaporate in
     ;; `< 0.25s`, blinding the PF + 6 Sieged Tanks + Bio; once `0` detectors remain, Priority 2
     ;; sweeps the Planetary Fortress -> Tanks -> SCVs -> Bio while permanently cloaked!
     (define live-detectors
       (let ([raw
              (for/list : (Listof Any)
                        ([e (in-list all-enemies)]
                         #:when (and (hash? e)
                                     (memq (uh-raw-type e) '(missile-turret photon-cannon spore-crawler))
                                     (not (dyn-u-snapshot-flag e))
                                     (> (uh-tag e) 0)
                                     (<= (dist2 (uh-x e) (uh-y e) dt-cx dt-cy) 20.01)))
                e)])
         (sort raw
               (lambda ([a : Any] [b : Any])
                 (define da (dist2 (uh-x a) (uh-y a) dt-cx dt-cy))
                 (define db (dist2 (uh-x b) (uh-y b) dt-cx dt-cy))
                 (if (= da db) (< (uh-tag a) (uh-tag b)) (< da db))))))
     ;; Priority 2 (when 0 static detectors remain): Live visible enemy Planetary Fortress `<= 19.0t`
     (define-values (best-pf _best-pf-d)
       (if (pair? live-detectors)
           (values #f 999.0)
           (for/fold ([bp : Any #f] [bd : Float 19.01])
                     ([e (in-list all-enemies)]
                      #:when (and (hash? e)
                                  (eq? (uh-raw-type e) 'planetary-fortress)
                                  (not (dyn-u-snapshot-flag e))
                                  (> (uh-tag e) 0)))
             (define ex (uh-x e))
             (define ey (uh-y e))
             (define d (flsqrt (+ (* (- ex dt-cx) (- ex dt-cx))
                                  (* (- ey dt-cy) (- ey dt-cy)))))
             (if (< d bd) (values e d) (values bp bd)))))
     ;; Priority 3 (when 0 static detectors and 0 PF remain, with >= 2 DTs):
     ;; Shadow Stride ring surround on key enemy tech structures and exposed non-PF TownHalls <= 18.0t!
     (define best-tech : Any
       (if (or (pair? live-detectors) best-pf (< (length dts) 2))
           #f
           (for/fold ([bt : Any #f] [bsc : Float -1.0e9] #:result bt)
                     ([e (in-list all-enemies)]
                      #:when (and (hash? e)
                                  (not (dyn-u-snapshot-flag e))
                                  (> (uh-tag e) 0)))
             (define rt (uh-raw-type e))
             (define pri : Float
               (case rt
                 [(dark-shrine templar-archives fleet-beacon robotics-bay fusion-core ghost-academy
                   greater-spire ultralisk-cavern lurker-den-mp lurker-den infestation-pit)
                  120.0] ; governor-param: T3/T2.5 high-tech structure snipe priority
                 [(robotics-facility stargate twilight-council armory starport-tech-lab
                   factory-tech-lab barracks-tech-lab tech-lab spire baneling-nest)
                  105.0] ; governor-param: core tech/addon snipe priority
                 [(starport factory cybernetics-core spawning-pool)
                  92.0] ; governor-param: tech-enabling production snipe priority
                 [(orbital-command command-center nexus hatchery lair hive)
                  85.0] ; governor-param: exposed TownHall ring-surround snipe priority
                 [else 0.0]))
             (if (> pri 0.0)
                 (let ([d (dist2 dt-cx dt-cy (uh-x e) (uh-y e))])
                   (if (<= d 18.0) ; physics: <=18.0t DT Shadow Stride approach + cast envelope
                       (let ([sc (- pri (* 2.5 d) (* 0.01 (uh-total-hp e)))])
                         (if (> sc bsc) (values e sc) (values bt bsc)))
                       (values bt bsc)))
                 (values bt bsc)))))
     (define primary-tgt
       (cond [(pair? live-detectors) (car live-detectors)]
             [best-pf best-pf]
             [else best-tech]))
     (define is-det? (pair? live-detectors))
     (define is-pf? (and (not is-det?) best-pf #t))
     (cond
       [(not primary-tgt) '()]
       [is-det?
        ;; Priority 1: Static Detector Blitz (supports 1 detector OR simultaneous 2-wing dual-turret split!)
        (define det-pair : (Listof Any)
          (if (>= (length live-detectors) 2)
              (list (car live-detectors) (cadr live-detectors))
              (list (car live-detectors))))
        (define det-a (car det-pair))
        (define det-b (if (>= (length det-pair) 2) (cadr det-pair) #f))
        (define mx (if det-b (* 0.5 (+ (uh-x det-a) (uh-x det-b))) (uh-x det-a)))
        (define my (if det-b (* 0.5 (+ (uh-y det-a) (uh-y det-b))) (uh-y det-a)))
        (define max-part-dist 20.5)
        (define active-dts
          (for/list : (Listof Any)
                    ([u (in-list dts)]
                     #:when (for/or : Boolean ([det (in-list det-pair)])
                              (<= (dist2 (uh-x u) (uh-y u) (uh-x det) (uh-y det)) max-part-dist)))
            u))
        (if (null? active-dts)
            '()
            (let* ([an (exact->inexact (length active-dts))]
                   [acx (/ (for/fold ([s : Float 0.0]) ([u (in-list active-dts)]) (+ s (uh-x u))) an)]
                   [acy (/ (for/fold ([s : Float 0.0]) ([u (in-list active-dts)]) (+ s (uh-y u))) an)]
                   [theta0 (real->double-flonum (atan (- acy my) (- acx mx)))]
                   [d-ac-m (dist2 acx acy mx my)]
                   [screen-enemies
                    (for/list : (Listof Any)
                              ([e (in-list enemy-units)]
                               #:when (and (hash? e)
                                           (not (dyn-u-snapshot-flag e))
                                           (not (uh-hallucination? e))
                                           (not (uh-flying? e))
                                           (not (memq (uh-type e) '(scv probe drone)))
                                           (unit-combat-relevant? e)
                                           (<= (dist2 mx my (uh-x e) (uh-y e)) 14.5)
                                           (<= (dist2 acx acy (uh-x e) (uh-y e)) (+ d-ac-m 1.0))))
                      e)]
                   [n-screen (length screen-enemies)]
                   [screen-cx
                    (if (>= n-screen 3)
                        (/ (for/fold ([s : Float 0.0]) ([e (in-list screen-enemies)]) (+ s (uh-x e)))
                           (exact->inexact n-screen))
                        acx)]
                   [screen-cy
                    (if (>= n-screen 3)
                        (/ (for/fold ([s : Float 0.0]) ([e (in-list screen-enemies)]) (+ s (uh-y e)))
                           (exact->inexact n-screen))
                        acy)]
                   [threat-th (real->double-flonum (atan (- screen-cy my) (- screen-cx mx)))]
                   [screen-blocks-approach?
                    (and (>= (length active-dts) 4)
                         (>= n-screen 3)
                         (> (flcos (dt-angle-diff threat-th theta0)) 0.20))]
                   [safe-th (if screen-blocks-approach? (+ threat-th (exact->inexact pi)) theta0)]
                   [safe-dx (flcos safe-th)]
                   [safe-dy (flsin safe-th)]
                   [perp-dx (- safe-dy)]
                   [perp-dy safe-dx]
                   ;; Order dual detectors cleanly onto negative (`-1`) vs positive (`+1`) perp wing
                   [det-neg : Any
                    (if det-b
                        (let ([pa (+ (* (- (uh-x det-a) mx) perp-dx) (* (- (uh-y det-a) my) perp-dy))]
                              [pb (+ (* (- (uh-x det-b) mx) perp-dx) (* (- (uh-y det-b) my) perp-dy))])
                          (if (<= pa pb) det-a det-b))
                        det-a)]
                   [det-pos : Any
                    (if det-b
                        (if (eq? det-neg det-a) det-b det-a)
                        det-a)]
                   [sorted-dts
                    (sort active-dts
                          (lambda ([a : Any] [b : Any])
                            (define pa (+ (* (- (uh-x a) mx) perp-dx) (* (- (uh-y a) my) perp-dy)))
                            (define pb (+ (* (- (uh-x b) mx) perp-dx) (* (- (uh-y b) my) perp-dy)))
                            (if (= pa pb) (< (uh-tag a) (uh-tag b)) (< pa pb))))]
                   [n-act (length sorted-dts)]
                   [neg-side-cnt
                    (for/sum : Integer ([u (in-list sorted-dts)])
                      (if (< (+ (* (- (uh-x u) mx) perp-dx) (* (- (uh-y u) my) perp-dy)) 0.0) 1 0))]
                   [half-n
                    (if (and det-b (> neg-side-cnt 0) (< neg-side-cnt n-act))
                        neg-side-cnt
                        (quotient n-act 2))]
                   [in-melee-r 2.4]
                   [inner-r 1.45]
                   [outer-r 1.75]
                   [min-center-r 1.30]
                   [dt-plans
                    (for/list : (Listof (Vector Any Integer Float Float Float Boolean Integer Float Float Float Float Float Float Boolean Boolean Boolean Integer Float Float))
                              ([u (in-list sorted-dts)]
                               [i (in-naturals)])
                      (define tag (uh-tag u))
                      (define ux (uh-x u))
                      (define uy (uh-y u))
                      (define wing-neg? (or (not det-b) (< i half-n)))
                      (define my-det (if wing-neg? det-neg det-pos))
                      (define my-tid (uh-tag my-det))
                      (define dtx (uh-x my-det))
                      (define dty (uh-y my-det))
                      (define d-tgt (dist2 ux uy dtx dty))
                      (define in-flight? (dyn-u-has-order-ability? u 2700))
                      (define prev-iss (hash-ref dt-issue-ht tag (lambda () #f)))
                      (when (and prev-iss (> current-frame (vector-ref prev-iss 0)))
                        (define f0 (vector-ref prev-iss 0))
                        (define disp (dist2 ux uy (vector-ref prev-iss 1) (vector-ref prev-iss 2)))
                        (cond
                          [(or in-flight? (>= disp 3.0))
                           (hash-set! dt-blink-ht tag (max (hash-ref dt-blink-ht tag (lambda () -10000))
                                                           (+ f0 SHADOW-STRIDE-COOLDOWN-FRAMES)))
                           (hash-remove! dt-issue-ht tag)]
                          [(>= current-frame (+ f0 12))
                           (hash-remove! dt-issue-ht tag)]))
                      (define ready-f (hash-ref dt-blink-ht tag (lambda () -10000)))
                      (define wing-sign
                        (cond
                          [det-b (if wing-neg? -1.0 1.0)]
                          [(< (+ (* (- ux dtx) perp-dx) (* (- uy dty) perp-dy)) 0.0) -1.0]
                          [else 1.0]))
                      (define wf
                        (if wing-neg?
                            (/ (exact->inexact i) (exact->inexact (max 1 (- (if det-b half-n n-act) 1))))
                            (let ([hi-n (max 1 (- n-act half-n))])
                              (/ (exact->inexact (- i half-n)) (exact->inexact (max 1 (- hi-n 1)))))))
                      ;; Safe flank rim slot (`1.55..1.95t`) around each detector, slightly biased toward
                      ;; the outer N/S flank so DTs reach `<= 7.65t` blink range BEFORE Bio intercepts!
                      (define ang-off
                        (if screen-blocks-approach?
                            (* wing-sign (+ 1.60 (* 0.65 wf)))
                            (+ -1.20 (* 2.40 wf))))
                      (define ring-r (if (even? i) inner-r outer-r))
                      (define th (+ safe-th ang-off))
                      (define slot-x (clamp-coord (+ dtx (* ring-r (flcos th)))))
                      (define slot-y (clamp-coord (+ dty (* ring-r (flsin th)))))
                      (define d-slot (dist2 ux uy slot-x slot-y))
                      (define can-blink? (and ss-ok? (not in-flight?) (> d-tgt in-melee-r) (>= current-frame ready-f)))
                      (define in-range? (and can-blink? (or (not screen-blocks-approach?) (<= d-slot SHADOW-STRIDE-MAX-RANGE))))
                      (define damaged? (< (uh-hp-ratio u) 0.88))
                      (vector u tag ux uy d-tgt in-flight? ready-f wing-sign ring-r th slot-x slot-y d-slot
                              can-blink? in-range? damaged? my-tid dtx dty))]
                   [ready-tot (for/sum : Integer ([p (in-list dt-plans)]) (if (vector-ref p 13) 1 0))]
                   [ready-in-range-cnt (for/sum : Integer ([p (in-list dt-plans)]) (if (vector-ref p 14) 1 0))]
                   [damaged-ready-cnt (for/sum : Integer ([p (in-list dt-plans)])
                                        (if (and (vector-ref p 13) (vector-ref p 15)) 1 0))]
                   [any-already-on-det? (for/or : Boolean ([p (in-list dt-plans)]) (<= (vector-ref p 4) in-melee-r))]
                   [sync-thresh (max 2 (exact-floor (* 0.65 (exact->inexact ready-tot))))]
                   [squad-blink-go?
                    (or (not screen-blocks-approach?)
                        any-already-on-det?
                        (< ready-tot 4)
                        (>= ready-in-range-cnt sync-thresh)
                        (and (>= ready-in-range-cnt (max 2 (exact-floor (* 0.30 (exact->inexact ready-tot)))))
                             (>= damaged-ready-cnt 1)))])
              (for/list : (Listof spell-directive) ([p (in-list dt-plans)])
                (define tag (vector-ref p 1))
                (define ux (vector-ref p 2))
                (define uy (vector-ref p 3))
                (define d-tgt (vector-ref p 4))
                (define in-flight? (vector-ref p 5))
                (define wing-sign (vector-ref p 7))
                (define ring-r (vector-ref p 8))
                (define th (vector-ref p 9))
                (define slot-x (vector-ref p 10))
                (define slot-y (vector-ref p 11))
                (define can-blink? (vector-ref p 13))
                (define in-range? (vector-ref p 14))
                (define my-tid (vector-ref p 16))
                (define dtx (vector-ref p 17))
                (define dty (vector-ref p 18))
                ;; Cloaked outer-flank staging waypoint (`6.0t` back + `2.2t` wide => `6.39t <= 7.65t`!)
                (define-values (wp-x wp-y)
                  (if screen-blocks-approach?
                      (values (clamp-coord (+ slot-x (* -6.0 safe-dx) (* 2.2 wing-sign perp-dx)))
                              (clamp-coord (+ slot-y (* -6.0 safe-dy) (* 2.2 wing-sign perp-dy))))
                      (values slot-x slot-y)))
                (cond
                  [in-flight?
                   (spell-directive tag 'dark-templar 'shadow-stride 'hold 0 ux uy 'dt-blink-in-flight)]
                  [(and can-blink? screen-blocks-approach? (not in-range?))
                   (spell-directive tag 'dark-templar 'move 'move 0 wp-x wp-y 'dt-detector-cloaked-approach)]
                  [(and can-blink? screen-blocks-approach? (not squad-blink-go?))
                   (spell-directive tag 'dark-templar 'move 'move 0 wp-x wp-y 'dt-detector-sync-stage)]
                  [can-blink?
                   (define-values (bx by)
                     (dt-pf-ring-blink-target ux uy dtx dty th ring-r outer-r min-center-r d-tgt 0.0))
                   (hash-set! dt-blink-ht tag (+ current-frame 12))
                   (hash-set! dt-issue-ht tag (vector current-frame ux uy))
                   (spell-directive tag 'dark-templar 'shadow-stride 'point 0 bx by 'dt-blink-detector-snipe)]
                  [else
                   (spell-directive tag 'dark-templar 'attack-unit 'attack-unit my-tid dtx dty 'dt-detector-focus-fire)]))))]
       [else
        ;; Priority 2 & 3 (0 live static detectors): Synchronized PF / Key Tech Structure Rim Alpha Strike!
        (define tgt-id (uh-tag primary-tgt))
        (define tx0 (uh-x primary-tgt))
        (define ty0 (uh-y primary-tgt))
        (define tgt-rt (uh-raw-type primary-tgt))
        (define is-tech-th?
          (and (not is-pf?)
               (memq tgt-rt '(orbital-command command-center nexus hatchery lair hive))
               #t))
        (define max-part-dist (if is-pf? 19.5 18.5))
        (define min-dt-cohort : Integer (if is-pf? 4 2)) ; pro-data: >=4 DTs for PF alpha-strike, >=2 DTs for tech/TH snipe
        (define active-dts
          (for/list : (Listof Any) ([u (in-list dts)]
                                    #:when (let ([dx (- (uh-x u) tx0)]
                                                 [dy (- (uh-y u) ty0)])
                                             (<= (+ (* dx dx) (* dy dy))
                                                 (* max-part-dist max-part-dist))))
            u))
        (if (< (length active-dts) min-dt-cohort)
            '()
            (let* ([an (exact->inexact (length active-dts))]
                   [acx (/ (for/fold ([s : Float 0.0]) ([u (in-list active-dts)]) (+ s (uh-x u))) an)]
                   [acy (/ (for/fold ([s : Float 0.0]) ([u (in-list active-dts)]) (+ s (uh-y u))) an)]
                   [theta0 (real->double-flonum (atan (- acy ty0) (- acx tx0)))]
                   ;; Detect screening ground-combat wall in front of the PF/structure (`<= 12.0t`
                   ;; and not behind the structure relative to the approaching DT centroid)
                   [d-ac-pf (dist2 acx acy tx0 ty0)]
                   [screen-enemies
                    (for/list : (Listof Any)
                              ([e (in-list enemy-units)]
                               #:when (and (hash? e)
                                           (not (dyn-u-snapshot-flag e))
                                           (not (uh-hallucination? e))
                                           (not (uh-flying? e))
                                           (not (memq (uh-type e) '(scv probe drone)))
                                           (unit-combat-relevant? e)
                                           (<= (dist2 tx0 ty0 (uh-x e) (uh-y e)) 12.0)
                                           (<= (dist2 acx acy (uh-x e) (uh-y e)) (+ d-ac-pf 1.0))))
                      e)]
                   [n-screen (length screen-enemies)]
                   [screen-cx
                    (if (>= n-screen 3)
                        (/ (for/fold ([s : Float 0.0]) ([e (in-list screen-enemies)]) (+ s (uh-x e)))
                           (exact->inexact n-screen))
                        acx)]
                   [screen-cy
                    (if (>= n-screen 3)
                        (/ (for/fold ([s : Float 0.0]) ([e (in-list screen-enemies)]) (+ s (uh-y e)))
                           (exact->inexact n-screen))
                        acy)]
                   [threat-th (real->double-flonum (atan (- screen-cy ty0) (- screen-cx tx0)))]
                   [screen-blocks-approach?
                    (and (>= n-screen 3)
                         (> (flcos (dt-angle-diff threat-th theta0)) 0.20))]
                   [safe-th
                    (if screen-blocks-approach?
                        (+ threat-th (exact->inexact pi))
                        theta0)]
                   [safe-dx (flcos safe-th)]
                   [safe-dy (flsin safe-th)]
                   [perp-dx (- safe-dy)]
                   [perp-dy safe-dx]
                   [sorted-dts
                    (sort active-dts
                          (lambda ([a : Any] [b : Any])
                            (define pa (+ (* (- (uh-x a) tx0) perp-dx) (* (- (uh-y a) ty0) perp-dy)))
                            (define pb (+ (* (- (uh-x b) tx0) perp-dx) (* (- (uh-y b) ty0) perp-dy)))
                            (if (= pa pb) (< (uh-tag a) (uh-tag b)) (< pa pb))))]
                   [n-act (length sorted-dts)]
                   ;; Split flanking wings strictly by each DT's geometric side (`pa < 0` vs `pa >= 0`)
                   ;; when both sides are populated so a 14/13 split NEVER sends the 14th DT across the screen!
                   [neg-side-cnt
                    (for/sum : Integer ([u (in-list sorted-dts)])
                      (if (< (+ (* (- (uh-x u) tx0) perp-dx) (* (- (uh-y u) ty0) perp-dy)) 0.0) 1 0))]
                   [half-n
                    (if (and (> neg-side-cnt 0) (< neg-side-cnt n-act))
                        neg-side-cnt
                        (quotient n-act 2))]
                   [in-melee-r (cond [is-pf? 4.2] [is-tech-th? 3.9] [else 2.6])]
                   [inner-r (cond [is-pf? PF-PERIMETER-BLINK-INNER-RADIUS] [is-tech-th? 2.85] [else 1.75])]
                   [outer-r (cond [is-pf? PF-PERIMETER-BLINK-OUTER-RADIUS] [is-tech-th? 3.25] [else 2.15])]
                   [min-center-r (cond [is-pf? 2.9] [is-tech-th? 2.65] [else 1.50])]
                   [blink-pat (if is-pf? 'dt-blink-pf-snipe 'dt-blink-tech-snipe)]
                   [focus-pat (if is-pf? 'dt-pf-focus-fire 'dt-tech-focus-fire)]
                   [pf-flag 1.0]
                   ;; L41-P0-1a (`p15` Synchronized 20+-DT Alpha Strike):
                   ;; Pass 1 pre-computes every DT's assigned N/S/E rim slot, blink readiness,
                   ;; and range status so lead DTs HOLD on the wide cloaked staging arc (outside
                   ;; Hellbat/Marine agro!) until >= 70% of ready DTs are simultaneously <= 7.65t
                   ;; of their rim slots -- then fire ONE synchronized ShadowStride!
                   [dt-plans
                    (for/list : (Listof (Vector Any Integer Float Float Float Boolean Integer Float Float Float Float Float Float Boolean Boolean Boolean))
                              ([u (in-list sorted-dts)]
                               [i (in-naturals)])
                      (define tag (uh-tag u))
                      (define ux (uh-x u))
                      (define uy (uh-y u))
                      (define d-tgt (flsqrt (+ (* (- ux tx0) (- ux tx0))
                                               (* (- uy ty0) (- uy ty0)))))
                      (define in-flight? (dyn-u-has-order-ability? u 2700))
                      ;; Execution-confirmed cooldown promotion (`12f` pending -> `314f` confirmed)
                      (define prev-iss (hash-ref dt-issue-ht tag (lambda () #f)))
                      (when (and prev-iss (> current-frame (vector-ref prev-iss 0)))
                        (define f0 (vector-ref prev-iss 0))
                        (define disp (dist2 ux uy (vector-ref prev-iss 1) (vector-ref prev-iss 2)))
                        (cond
                          [(or in-flight? (>= disp 3.0))
                           (hash-set! dt-blink-ht tag (max (hash-ref dt-blink-ht tag (lambda () -10000))
                                                           (+ f0 SHADOW-STRIDE-COOLDOWN-FRAMES)))
                           (hash-remove! dt-issue-ht tag)]
                          [(>= current-frame (+ f0 12))
                           (hash-remove! dt-issue-ht tag)]))
                      (define ready-f (hash-ref dt-blink-ht tag (lambda () -10000)))
                      (define-values (ang-off wing-sign)
                        (cond
                          [screen-blocks-approach?
                           (if (< i half-n)
                               (let ([wf (/ (exact->inexact i) (exact->inexact (max 1 (- half-n 1))))])
                                 (values (+ -2.05 (* 0.73 wf)) -1.0))
                               (let* ([hi-n (max 1 (- n-act half-n))]
                                      [wf (/ (exact->inexact (- i half-n)) (exact->inexact (max 1 (- hi-n 1))))])
                                 (values (+ 1.32 (* 0.73 wf)) 1.0)))]
                          [else
                           (let ([frac (if (<= n-act 1)
                                           0.0
                                           (/ (exact->inexact i) (exact->inexact (- n-act 1))))])
                             (values (+ -1.45 (* 2.90 frac)) (if (< frac 0.5) -1.0 1.0)))]))
                      (define ring-r (if (even? i) inner-r outer-r))
                      (define th (+ safe-th ang-off))
                      (define slot-x (clamp-coord (+ tx0 (* ring-r (flcos th)))))
                      (define slot-y (clamp-coord (+ ty0 (* ring-r (flsin th)))))
                      (define d-slot (dist2 ux uy slot-x slot-y))
                      (define can-blink? (and ss-ok? (not in-flight?) (> d-tgt in-melee-r) (>= current-frame ready-f)))
                      (define in-range? (and can-blink? (<= d-slot SHADOW-STRIDE-MAX-RANGE)))
                      (define damaged? (< (uh-hp-ratio u) 0.88))
                      (vector u tag ux uy d-tgt in-flight? ready-f wing-sign ring-r th slot-x slot-y d-slot can-blink? in-range? damaged?))]
                   [ready-tot
                    (for/sum : Integer ([p (in-list dt-plans)])
                      (if (vector-ref p 13) 1 0))]
                   [ready-in-range-cnt
                    (for/sum : Integer ([p (in-list dt-plans)])
                      (if (vector-ref p 14) 1 0))]
                   [damaged-ready-cnt
                    (for/sum : Integer ([p (in-list dt-plans)])
                      (if (and (vector-ref p 13) (vector-ref p 15)) 1 0))]
                   [any-already-on-pf?
                    (for/or : Boolean ([p (in-list dt-plans)])
                      (<= (vector-ref p 4) in-melee-r))]
                   [sync-thresh (max min-dt-cohort (exact-floor (* 0.70 (exact->inexact ready-tot))))]
                   [squad-blink-go?
                    (or (not screen-blocks-approach?)
                        any-already-on-pf?
                        (< ready-tot 4)
                        (>= ready-in-range-cnt sync-thresh)
                        (and (>= ready-in-range-cnt (max min-dt-cohort (exact-floor (* 0.35 (exact->inexact ready-tot)))))
                             (>= damaged-ready-cnt 1)))])
              (for/list : (Listof spell-directive)
                        ([p (in-list dt-plans)])
                (define tag (vector-ref p 1))
                (define ux (vector-ref p 2))
                (define uy (vector-ref p 3))
                (define d-tgt (vector-ref p 4))
                (define in-flight? (vector-ref p 5))
                (define wing-sign (vector-ref p 7))
                (define ring-r (vector-ref p 8))
                (define th (vector-ref p 9))
                (define slot-x (vector-ref p 10))
                (define slot-y (vector-ref p 11))
                (define can-blink? (vector-ref p 13))
                (define in-range? (vector-ref p 14))
                ;; Wide cloaked staging arc (`6.2t` back along -safe + `2.8t` wide along wing*perp
                ;; => `6.80t <= 7.65t` from rim slot, staying clear of Hellbat/Marine corners!)
                (define-values (wp-x wp-y)
                  (if screen-blocks-approach?
                      (values (clamp-coord (+ slot-x (* -6.2 safe-dx) (* 2.8 wing-sign perp-dx)))
                              (clamp-coord (+ slot-y (* -6.2 safe-dy) (* 2.8 wing-sign perp-dy))))
                      (values slot-x slot-y)))
                (cond
                  [in-flight?
                   (spell-directive tag 'dark-templar 'shadow-stride 'hold 0 ux uy 'dt-blink-in-flight)]
                  [(and can-blink? (not in-range?))
                   (spell-directive tag 'dark-templar 'move 'move 0 wp-x wp-y
                                    (if is-pf? 'dt-pf-cloaked-approach 'dt-tech-cloaked-approach))]
                  [(and can-blink? (not squad-blink-go?))
                   (spell-directive tag 'dark-templar 'move 'move 0 wp-x wp-y
                                    (if is-pf? 'dt-pf-sync-stage 'dt-tech-sync-stage))]
                  [can-blink?
                   (define-values (bx by)
                     (dt-pf-ring-blink-target ux uy tx0 ty0 th ring-r outer-r min-center-r d-tgt pf-flag))
                   (hash-set! dt-blink-ht tag (+ current-frame 12))
                   (hash-set! dt-issue-ht tag (vector current-frame ux uy))
                   (spell-directive tag 'dark-templar 'shadow-stride 'point 0 bx by blink-pat)]
                  [else
                   (spell-directive tag 'dark-templar 'attack-unit 'attack-unit tgt-id tx0 ty0 focus-pat)]))))])]))

;; L39-P0-1e + W73-L2 (`z16` Mutalisk Magic-Box vs Thors / Archons / Liberators / Widow Mines):
;; When `>= 2` Mutalisks close within `<= 11.5t` of enemy AA splash threats (`thor`, `thor-ap`,
;; `archon`, `liberator`, `liberator-ag`, or detected `widow-mine`/`widow-mine-burrowed`),
;; fly parallel-offset Magic-Box approach vectors (`MOVE 16`, zero attack-move boid convergence!)
;; into non-crossing concentric splash-proof slots (`>= 1.5..1.9t` spacing inside `3.0t` Muta
;; weapon reach) and lock `HOLD_POSITION (18)` once spread over the target!
(: plan-mutalisk-magic-box
   (->* ((Listof Any) (Listof Any))
        (#:exclude-tags (Listof Integer)
         #:ally-entities (Listof Any))
        (Listof spell-directive)))
(define (plan-mutalisk-magic-box
         ally-units enemy-units
         #:exclude-tags [exclude-tags '()]
         #:ally-entities [ally-entities '()])
  (define mutas
    (for/list : (Listof Any) ([u (in-list ally-units)]
                              #:when (and (hash? u)
                                          (eq? (uh-type u) 'mutalisk)
                                          (not (uh-hallucination? u))
                                          (> (uh-tag u) 0)
                                          (not (memv (uh-tag u) exclude-tags))))
      u))
  (cond
    [(< (length mutas) MUTA-MAGIC-BOX-MIN-COUNT) '()]
    [else
     (define eff-allies (if (null? ally-entities) ally-units ally-entities))
     (define n-mutas (exact->inexact (length mutas)))
     (define mcx (/ (for/fold ([s : Float 0.0]) ([u (in-list mutas)]) (+ s (uh-x u))) n-mutas))
     (define mcy (/ (for/fold ([s : Float 0.0]) ([u (in-list mutas)]) (+ s (uh-y u))) n-mutas))
     (define-values (best-threat _best-td _best-sc)
       (for/fold ([bt : Any #f] [bd : Float 11.51] [bsc : Float +inf.0])
                 ([e (in-list enemy-units)]
                  #:when (and (hash? e)
                              (not (dyn-u-snapshot-flag e))
                              (not (uh-hallucination? e))
                              (> (uh-tag e) 0)))
         (define rt (uh-raw-type e))
         (define ct (uh-type e))
         (define is-mine?
           (or (memq rt '(widow-mine widow-mine-burrowed))
               (memq ct '(widow-mine widow-mine-burrowed))))
         (define splash-aa?
           (or (memq rt '(thor thor-ap archon liberator liberator-ag))
               (memq ct '(thor thor-ap archon liberator liberator-ag))
               (and is-mine? (widow-mine-detected-targetable? e eff-allies))))
         (if (not splash-aa?)
             (values bt bd bsc)
             (let* ([ex (uh-x e)]
                    [ey (uh-y e)]
                    [dc (dist2 mcx mcy ex ey)]
                    [dv (for/fold ([md : Float dc]) ([u (in-list mutas)])
                          (min md (dist2 (uh-x u) (uh-y u) ex ey)))]
                    [d-eff (min dc dv)])
               (if (<= d-eff 11.5) ; physics: <=11.5t AA splash Magic-Box activation envelope
                   (let* ([pri-bonus : Float
                           (cond [(eq? rt 'thor) -4.5] ; governor-param: Explosive-Payload Javelin Thor top priority
                                 [(or (eq? ct 'thor) (eq? rt 'thor-ap)) -3.2]
                                 [(eq? ct 'archon) -3.0]
                                 [(or (eq? rt 'liberator) (eq? ct 'liberator)) -2.2]
                                 [is-mine? -2.5]
                                 [else -1.2])]
                          [sc (+ d-eff pri-bonus (* 0.012 (uh-total-hp e)))])
                     (if (< sc bsc) (values e d-eff sc) (values bt bd bsc)))
                   (values bt bd bsc))))))
     (cond
       [(not best-threat) '()]
       [else
        (define tx0 (uh-x best-threat))
        (define ty0 (uh-y best-threat))
        (define trt (uh-raw-type best-threat))
        (define tct (uh-type best-threat))
        (define wide-splash?
          (or (memq trt '(archon liberator liberator-ag widow-mine widow-mine-burrowed))
              (memq tct '(archon liberator liberator-ag widow-mine widow-mine-burrowed))))
        (define is-mine-tgt?
          (or (memq trt '(widow-mine widow-mine-burrowed))
              (memq tct '(widow-mine widow-mine-burrowed))))
        (define n (length mutas))
        (define two-pi (* 2.0 (exact->inexact pi)))
        ;; Splash-proof Magic-Box lattice strictly inside 3.0t Muta weapon range (`<= 2.95t`)
        ;; and outside AA splash radius (0.5t Thor, 1.0t Archon, 1.5t Liberator, 1.75t Widow Mine):
        (define r1-rad : Float (cond [is-mine-tgt? 1.90] [wide-splash? 1.68] [else 1.45]))
        (define r2-rad : Float (cond [is-mine-tgt? 2.95] [wide-splash? 2.92] [else 2.90]))
        (define r3-rad : Float 4.35)
        (define min-hold-sep : Float (cond [is-mine-tgt? 1.80] [wide-splash? 1.52] [else 1.38]))
        (define m1 (min n 5))
        (define m2 (min (max 0 (- n 5)) 11))
        (define m3 (max 0 (- n 16)))
        (define slots-r1 : (Listof (Pairof Float Float))
          (for/list : (Listof (Pairof Float Float)) ([k (in-range m1)])
            (define ang (* two-pi (/ (exact->inexact k) (exact->inexact (max 1 m1)))))
            (cons (clamp-coord (+ tx0 (* r1-rad (flcos ang))))
                  (clamp-coord (+ ty0 (* r1-rad (flsin ang)))))))
        (define slots-r2 : (Listof (Pairof Float Float))
          (for/list : (Listof (Pairof Float Float)) ([k (in-range m2)])
            (define ang (+ 0.2856 (* two-pi (/ (exact->inexact k) (exact->inexact (max 1 m2))))))
            (cons (clamp-coord (+ tx0 (* r2-rad (flcos ang))))
                  (clamp-coord (+ ty0 (* r2-rad (flsin ang)))))))
        (define slots-r3 : (Listof (Pairof Float Float))
          (for/list : (Listof (Pairof Float Float)) ([k (in-range m3)])
            (define ang (+ 0.52 (* two-pi (/ (exact->inexact k) (exact->inexact (max 1 m3))))))
            (cons (clamp-coord (+ tx0 (* r3-rad (flcos ang))))
                  (clamp-coord (+ ty0 (* r3-rad (flsin ang)))))))
        ;; Split by distance to threat and sort each ring by signed angle relative to squad approach axis
        (define app-th (real->double-flonum (atan (- mcy ty0) (- mcx tx0))))
        ;; Forward unit vector from Mutas toward threat (`fwd-ux, fwd-uy`) and lateral (`lat-px, lat-py`)
        (define fwd-ux (- (flcos app-th)))
        (define fwd-uy (- (flsin app-th)))
        (define lat-px (- fwd-uy))
        (define lat-py fwd-ux)
        (define d-mc (dist2 mcx mcy tx0 ty0))
        (define by-thor-dist
          (sort mutas
                (lambda ([a : Any] [b : Any])
                  (define da (dist2 (uh-x a) (uh-y a) tx0 ty0))
                  (define db (dist2 (uh-x b) (uh-y b) tx0 ty0))
                  (if (= da db) (< (uh-tag a) (uh-tag b)) (< da db)))))
        (: sort-ring-mutas (-> (Listof Any) (Listof Any)))
        (define (sort-ring-mutas ring)
          (sort ring
                (lambda ([a : Any] [b : Any])
                  (define aa (dt-angle-diff (real->double-flonum (atan (- (uh-y a) ty0) (- (uh-x a) tx0))) app-th))
                  (define ab (dt-angle-diff (real->double-flonum (atan (- (uh-y b) ty0) (- (uh-x b) tx0))) app-th))
                  (if (= aa ab) (< (uh-tag a) (uh-tag b)) (< aa ab)))))
        (: sort-ring-slots (-> (Listof (Pairof Float Float)) (Listof (Pairof Float Float))))
        (define (sort-ring-slots ring)
          (sort ring
                (lambda ([a : (Pairof Float Float)] [b : (Pairof Float Float)])
                  (define aa (dt-angle-diff (real->double-flonum (atan (- (cdr a) ty0) (- (car a) tx0))) app-th))
                  (define ab (dt-angle-diff (real->double-flonum (atan (- (cdr b) ty0) (- (car b) tx0))) app-th))
                  (< aa ab))))
        (define r1-mutas (sort-ring-mutas (take by-thor-dist m1)))
        (define after-r1 (drop by-thor-dist m1))
        (define r2-mutas (sort-ring-mutas (take after-r1 m2)))
        (define r3-mutas (sort-ring-mutas (drop after-r1 m2)))
        (define sorted-mutas (append r1-mutas r2-mutas r3-mutas))
        (define sorted-slots
          (append (sort-ring-slots slots-r1)
                  (sort-ring-slots slots-r2)
                  (sort-ring-slots slots-r3)))
        (define healthy-cnt
          (for/sum : Integer ([u (in-list sorted-mutas)])
            (if (>= (uh-total-hp u) 32.0) 1 0)))
        (define n-denom (exact->inexact (max 1 (- n 1))))
        (for/list : (Listof spell-directive)
                  ([u (in-list sorted-mutas)]
                   [slot (in-list sorted-slots)]
                   [idx (in-naturals)])
          (define tag (uh-tag u))
          (define ux (uh-x u))
          (define uy (uh-y u))
          (define sx0 (car slot))
          (define sy0 (cdr slot))
          ;; Parallel-offset Magic-Box approach vector while closing from > 4.2t so air boids fly
          ;; parallel offset lanes past the target instead of converging on its center point!
          (define-values (sx sy)
            (if (> d-mc 4.2)
                (let* ([frac (- (* 2.0 (/ (exact->inexact idx) n-denom)) 1.0)]
                       [lat-off (* 2.75 frac)]
                       [depth-off (if (even? idx) 0.95 -0.85)])
                  (values (clamp-coord (+ tx0 (* depth-off fwd-ux) (* lat-off lat-px)))
                          (clamp-coord (+ ty0 (* depth-off fwd-uy) (* lat-off lat-py)))))
                (values sx0 sy0)))
          (define d-thor (dist2 ux uy tx0 ty0))
          (define min-ally-sep
            (for/fold ([m : Float 999.0]) ([other (in-list sorted-mutas)])
              (if (= (uh-tag other) tag)
                  m
                  (min m (dist2 ux uy (uh-x other) (uh-y other))))))
          (define ready-to-hold?
            (and (>= min-ally-sep min-hold-sep)
                 (<= d-thor 3.65)))
          (cond
            [(and (< (uh-total-hp u) 32.0) (>= healthy-cnt 4))
             (define dx (- ux tx0))
             (define dy (- uy ty0))
             (define d (max 0.01 (flsqrt (+ (* dx dx) (* dy dy)))))
             (define kx (clamp-coord (+ tx0 (* 7.2 (/ dx d)))))
             (define ky (clamp-coord (+ ty0 (* 7.2 (/ dy d)))))
             (spell-directive tag 'mutalisk 'move 'kite 0 kx ky 'muta-magicbox-wounded-pull)]
            [ready-to-hold?
             (spell-directive tag 'mutalisk 'hold-position 'hold-position 0 sx sy 'muta-magicbox-hold-fire)]
            [else
             (spell-directive tag 'mutalisk 'move 'move 0 sx sy 'muta-magicbox-spread-move)]))])]))

;; =============================================================================
;; L43-P0-1b: Stalker Blink-Back & Coordinated Blink-Forward High-Value Snipe
;;   1. Blink-Back: Injured Stalker (`shields < 25.0` OR `hp < 55% max-hp`) under fire
;;      (`enemy ground-shooter <= 11.5t`) blinks `5.5t` (`4.5-6.5t`) back behind healthy
;;      friendly Stalkers (or away from nearest enemy threat) to drop aggro & preserve DPS!
;;   2. Blink-Forward Snipe: `>= 5` Blink-ready healthy Stalkers (`shields >= 40`, `hp >= 60`)
;;      within `<= 13.5t` of a high-value siege/splash/capital target (`siege-tank-sieged`,
;;      `colossus`, `liberator-ag`, `brood-lord`, `high-templar`, `disruptor`, `tempest`)
;;      coordinate a spread forward blink into Tank `1.75t` dead-zone / `2.8t` under Colossi &
;;      Liberators (clamped `<= 7.5t` cast range!) to focus-fire snipe them!
;; =============================================================================

(define STALKER-BLINK-COOLDOWN-FRAMES : Integer (sc2-spell-cooldown-frames 'blink))
(define STALKER-BLINK-MAX-RANGE : Float 7.95)

(: stalker-blink-researched? (-> (Listof Any) Boolean))
(define (stalker-blink-researched? upgrades)
  (for/or : Boolean ([u (in-list upgrades)])
    (or (eq? u 'blink)
        (eq? u 'blink-tech)
        (eq? u 'stalker-blink)
        (eqv? u 87)
        (and (string? u)
             (or (string=? u "blink")
                 (string=? u "BlinkTech")
                 (string=? u "87"))))))

(: stalker-snipe-hv-priority (-> Symbol Float))
(define (stalker-snipe-hv-priority et)
  (case et
    [(siege-tank-sieged) 140.0] ; governor-param: Sieged Tank deadzone snipe priority
    [(colossus) 135.0] ; governor-param: Colossus splash snipe priority
    [(liberator-ag) 130.0] ; governor-param: Liberator Defender Zone snipe priority
    [(disruptor) 125.0] ; governor-param: Disruptor snipe priority
    [(battlecruiser) 124.0] ; governor-param: Battlecruiser pre-Tactical-Jump forward-Blink priority
    [(carrier) 122.0] ; governor-param: Carrier forward-Blink hull focus priority
    [(tempest) 121.0] ; governor-param: range-14 Tempest forward-Blink dive priority
    [(high-templar) 120.0] ; governor-param: High Templar snipe priority
    [(brood-lord broodlord) 118.0] ; governor-param: Brood Lord forward-Blink dive priority
    [else 0.0]))

;; Normalize unit terrain elevation across both live s2clientprotocol observations (where
;; flying units report `pos.z = terrain_z + 3.75`, fractional part ~0.75) and synthetic /
;; canary worlds (where flying units report exact terrain height `8.0`, `10.0`, `12.0`).
(: stalker-entity-terrain-z (-> Any (Option Float)))
(define (stalker-entity-terrain-z u)
  (define explicit-tz (dyn-hash-ref u 'terrain-z #f))
  (cond
    [(and (real? explicit-tz) (< -inf.0 explicit-tz +inf.0))
     (real->double-flonum explicit-tz)]
    [else
     (define raw-z (uh-z u))
     (cond
       [(not raw-z) #f]
       [(or (uh-flying? u)
            (and (memq (uh-raw-type u)
                       '(observer observer-siege-mode warp-prism warp-prism-phasing
                         oracle phoenix void-ray tempest carrier mothership
                         overlord overseer overseer-siege-mode medivac viking-fighter
                         raven banshee liberator liberator-ag mutalisk corruptor viper brood-lord))
                 #t))
        (define frac (- raw-z (flfloor raw-z)))
        (if (and (>= raw-z 10.5) (>= frac 0.60) (<= frac 0.90)) ; physics: +3.75 Blizzard flyer hover offset above terrain
            (- raw-z 3.75)
            raw-z)]
       [else raw-z])]))

(: stalker-spotter-sight-radius (-> Any Float))
(define (stalker-spotter-sight-radius sp)
  (case (uh-raw-type sp)
    [(observer-siege-mode overseer-siege-mode) 13.5] ; physics: Surveillance/Oversight +25% sight radius
    [(observer overseer raven) 11.0] ; physics: 11.0t detector sight radius
    [(oracle phoenix warp-prism warp-prism-phasing void-ray tempest carrier mothership) 10.0] ; physics: 10.0t Protoss air sight
    [else (if (uh-flying? sp) 10.0 9.0)]))

(: stalker-fanned-wing-offset (-> Integer Integer Float))
(define (stalker-fanned-wing-offset idx n)
  ;; Split landing slots into Left Wing [-2.80 .. -1.20t] and Right Wing [+1.20 .. +2.80t]
  ;; so front Stalkers clear the [-1.20, +1.20] cliff-lip entry chute for trailing rows!
  (cond
    [(<= n 1) 1.45]
    [(= n 2) (if (= idx 0) -1.55 1.55)]
    [else
     (define half-n (quotient (+ n 1) 2))
     (if (< idx half-n)
         (let ([f (if (<= half-n 1)
                      0.5
                      (/ (exact->inexact idx) (exact->inexact (- half-n 1))))])
           (+ -2.80 (* 1.60 f)))
         (let* ([rem-n (max 1 (- n half-n))]
                [j (- idx half-n)]
                [f (if (<= rem-n 1)
                       0.5
                       (/ (exact->inexact j) (exact->inexact (- rem-n 1))))])
           (+ 1.20 (* 1.60 f))))]))

(: high-ground-landing-revealed? (-> Float Float Float (Listof Any) (Listof Any) Boolean))
(define (high-ground-landing-revealed? lx ly dest-z spotters effects)
  (or (for/or : Boolean ([sp (in-list spotters)]
                         #:when (and (hash? sp)
                                     (not (dyn-u-snapshot-flag sp))))
        (define rt (uh-raw-type sp))
        (define is-air-spotter?
          (or (uh-flying? sp)
              (and (memq rt '(observer observer-siege-mode warp-prism warp-prism-phasing
                              oracle phoenix void-ray tempest carrier mothership
                              overlord overseer overseer-siege-mode medivac viking-fighter raven))
                   #t)
              (and (uh-hallucination? sp)
                   (let ([sz0 (stalker-entity-terrain-z sp)])
                     (or (uh-flying? sp) (and sz0 (>= sz0 (- dest-z 0.85))))))))
        (define is-hg-ally?
          (and (not is-air-spotter?)
               (let ([sz0 (stalker-entity-terrain-z sp)])
                 (and sz0 (>= sz0 (- dest-z 0.85))))))
        (and (or is-air-spotter? is-hg-ally?)
             (<= (dist2 (uh-x sp) (uh-y sp) lx ly) (stalker-spotter-sight-radius sp))))
      (for/or : Boolean ([ef (in-list effects)]
                         #:when (hash? ef))
        (define esym (safe-sym (or (dyn-hash-ref ef 'type #f)
                                   (dyn-hash-ref ef 'effect-id #f)
                                   (dyn-hash-ref ef 'name #f))
                               'unknown))
        (and (memq esym '(scanner-sweep scan oracle-revelation revelation))
             (let ([ex0 (safe-fl (dyn-hash-ref ef 'x 0.0) 0.0)]
                   [ey0 (safe-fl (dyn-hash-ref ef 'y 0.0) 0.0)]
                   [er0 (max 6.0 (safe-fl (dyn-hash-ref ef 'radius 6.0) 6.0))])
               (<= (dist2 ex0 ey0 lx ly) er0))))))

(: stalker-enemy-combat-power (-> Any Float))
(define (stalker-enemy-combat-power e)
  (define rt (uh-raw-type e))
  (define ct (uh-type e))
  (cond
    [(memq ct '(scv probe drone mule overlord overseer observer larva egg
                medivac warp-prism warp-prism-phasing))
     0.0]
    [else
     (define mult : Float
       (cond
         [(or (memq rt '(immortal siege-tank-sieged lurker-mp-burrowed lurker-burrowed))
              (eq? ct 'immortal))
          1.45] ; physics: anti-armored heavy bonus multiplier vs Stalkers
         [(memq ct '(marauder siege-tank lurker-mp archon thor ultralisk))
          1.25]
         [else 1.0]))
     (* mult (max 40.0 (uh-total-hp e)))]))

(: plan-stalker-blink-micro
   (->* ((Listof Any) (Listof Any) spell-claims Integer)
        (#:researched-upgrades (Listof Any)
         #:blink-ok? (U Boolean 'auto)
         #:allow-forward? Boolean
         #:exclude-tags (Listof Integer)
         #:spotter-units (Listof Any)
         #:enemy-buildings (Listof Any)
         #:effects (Listof Any)
         #:perception Any
         #:posture Symbol
         #:trade-ratio Real
         #:push-target-xy (Option (Pairof Real Real))
         #:retreat-anchor-xy (Option (Pairof Real Real))
         #:include-waterfall-moves? Boolean)
        (Listof spell-directive)))
(define (plan-stalker-blink-micro
         ally-units enemy-units claims current-frame
         #:researched-upgrades [researched-upgrades '()]
         #:blink-ok? [blink-override 'auto]
         #:allow-forward? [allow-forward? #t]
         #:exclude-tags [exclude-tags '()]
         #:spotter-units [spotter-units '()]
         #:enemy-buildings [enemy-buildings '()]
         #:effects [effects '()]
         #:perception [fp #f]
         #:posture [posture 'commit]
         #:trade-ratio [trade-ratio 1.0]
         #:push-target-xy [push-target-xy #f]
         #:retreat-anchor-xy [retreat-anchor-xy #f]
         #:include-waterfall-moves? [include-waterfall-moves? #t])
  (define blink-ok?
    (if (boolean? blink-override)
        blink-override
        (stalker-blink-researched? researched-upgrades)))
  (cond
    [(not blink-ok?) '()]
    [else
     (define stalkers
       (for/list : (Listof Any)
                 ([u (in-list ally-units)]
                  #:when (and (hash? u)
                              (eq? (uh-type u) 'stalker)
                              (not (uh-hallucination? u))
                              (> (uh-tag u) 0)
                              (not (memv (uh-tag u) exclude-tags))))
         u))
     (cond
       [(null? stalkers) '()]
       [else
        (define vis-enemies
          (for/list : (Listof Any)
                    ([e (in-list enemy-units)]
                     #:when (and (hash? e)
                                 (not (dyn-u-snapshot-flag e))
                                 (not (uh-hallucination? e))
                                 (sc2-enemy-unit-targetable? e)
                                 (unit-combat-relevant? e)
                                 (> (uh-tag e) 0)))
            e))
        (define vis-enemy-bldgs
          (for/list : (Listof Any)
                    ([b (in-list enemy-buildings)]
                     #:when (and (hash? b)
                                 (not (dyn-u-snapshot-flag b))
                                 (> (uh-tag b) 0)))
            b))
        (define all-spotters : (Listof Any)
          (let ([seen ((inst make-hasheqv Integer Boolean))]
                [acc : (Listof Any) '()])
            (define (add-sp! [lst : (Listof Any)]) : Void
              (for ([u (in-list lst)] #:when (hash? u))
                (define t (uh-tag u))
                (unless (and (> t 0) (hash-has-key? seen t))
                  (when (> t 0) (hash-set! seen t #t))
                  (set! acc (cons u acc)))))
            (add-sp! ally-units)
            (add-sp! spotter-units)
            (when (frame-perception? fp)
              (add-sp! (frame-perception-ally-detectors fp))
              (add-sp! (frame-perception-ally-transports fp))
              (add-sp! (frame-perception-ally-air-combat fp))
              (add-sp! (frame-perception-ally-ground-combat fp)))
            (reverse acc)))
        (define eff-trade-ratio : Float (safe-fl trade-ratio 1.0))
        (define blink-ht (spell-claims-stalker-blink-ready-frame claims))
        ;; An order from observation N first reaches the game on loop N+1.
        ;; At N+160 the game can still reject the next Blink. Include the
        ;; dispatch loop once, independently of the observation step size.
        (define (reserve-blink! [tag : Integer]) : Void
          (hash-set! blink-ht tag (+ (add1 current-frame) STALKER-BLINK-COOLDOWN-FRAMES)))
        ;; Partition into healthy vs injured Stalkers
        (define healthy-stalkers
          (for/list : (Listof Any)
                    ([s (in-list stalkers)]
                     #:when (and (>= (uh-shields s) 35.0)
                                 (>= (- (uh-total-hp s) (uh-shields s)) 55.0)))
            s))
        (define out : (Listof spell-directive) '())
        (define handled-tags : (HashTable Integer Boolean) (make-hasheqv))
        ;; Check if a coordinated forward-blink strike squad is within strike reach of a Sieged Tank,
        ;; Colossus, or flying capital ship so Pass 1 Blink-Back does not peel lightly-hit Stalkers
        ;; backward right as Pass 2 blinks the whole squad forward!
        (define forward-strike-imminent? : Boolean
          (and allow-forward?
               (not (eq? posture 'retreat))
               (for/or : Boolean ([e (in-list vis-enemies)])
                 (define rtype (uh-raw-type e))
                 (define cap-air-hv?
                   (and (memq rtype '(tempest battlecruiser carrier brood-lord broodlord liberator-ag)) #t))
                 (and (or (memq rtype '(siege-tank-sieged colossus)) cap-air-hv?)
                      (let ([ex (uh-x e)]
                            [ey (uh-y e)]
                            [reach-r (if cap-air-hv? 14.5 11.6)] ; physics: 8t Blink + 6t Stalker range = 14t capital dive reach
                            [min-n (if cap-air-hv? 4 5)]) ; pro-data: >=4 Stalker cohort for capital-ship dive
                        (>= (for/sum : Integer
                                     ([s (in-list stalkers)]
                                      #:when (and (>= (uh-total-hp s) 70.0)
                                                  (>= current-frame (hash-ref blink-ht (uh-tag s) (lambda () -10000)))
                                                  (<= (dist2 (uh-x s) (uh-y s) ex ey) reach-r)))
                              1)
                            min-n))))))
        ;; A retreat verdict alone does not establish a cliff. Check for a
        ;; grounded ally below the retreating line before reserving group Blink.
        ;; Compare levels relative to this squad. Absolute map heights vary.
        (define upper-z
          (for/fold ([z : Float -inf.0]) ([s (in-list stalkers)])
            (max z (or (stalker-entity-terrain-z s) -inf.0))))
        (define hg-stalkers
          (for/list : (Listof Any)
                    ([s (in-list stalkers)]
                     #:when (let ([sz (stalker-entity-terrain-z s)])
                              (and sz (< (- upper-z sz) 1.35))))
            s))
        (define squad-retreat-or-losing? : Boolean
          (or (eq? posture 'retreat)
              (and (> eff-trade-ratio 0.0) (< eff-trade-ratio 0.72)))) ; pro-data: <0.72x losing trade triggers downhill escape
        (define hn (exact->inexact (max 1 (length hg-stalkers))))
        (define hcx (/ (for/fold ([s : Float 0.0]) ([u (in-list hg-stalkers)]) (+ s (uh-x u))) hn))
        (define hcy (/ (for/fold ([s : Float 0.0]) ([u (in-list hg-stalkers)]) (+ s (uh-y u))) hn))
        (define hcz (/ (for/fold ([s : Float 0.0]) ([u (in-list hg-stalkers)])
                         (+ s (or (stalker-entity-terrain-z u) 10.0)))
                       hn))
        (define-values (hg-esx hg-esy hg-ecnt hg-epow)
          (for/fold ([sx : Float 0.0] [sy : Float 0.0] [cnt : Integer 0] [ep : Float 0.0])
                    ([e (in-list vis-enemies)])
            (define ez (stalker-entity-terrain-z e))
            (if (and ez
                     (< (abs (- ez hcz)) 1.35)
                     (<= (dist2 hcx hcy (uh-x e) (uh-y e)) 11.0))
                (values (+ sx (uh-x e)) (+ sy (uh-y e)) (add1 cnt) (+ ep (stalker-enemy-combat-power e)))
                (values sx sy cnt ep))))
        (define hg-spow : Float
          (for/fold ([sp : Float 0.0]) ([u (in-list hg-stalkers)])
            (+ sp (max 40.0 (uh-total-hp u)))))
        (define local-losing-hg? : Boolean
          (and (> hg-ecnt 0)
               (> hg-epow 0.0)
               (< (/ hg-spow hg-epow) 0.72))) ; pro-data: <0.72x local plateau power ratio
        (define-values (dx dy)
          (cond
            [(positive? hg-ecnt)
             (values (- (* hcx hg-ecnt) hg-esx) (- (* hcy hg-ecnt) hg-esy))]
            [retreat-anchor-xy
             (values (- (safe-fl (car retreat-anchor-xy) hcx) hcx)
                     (- (safe-fl (cdr retreat-anchor-xy) hcy) hcy))]
            [else (values 0.0 0.0)]))
        (define best-low-xy : (Option (Pairof Float Float))
          (and (pair? hg-stalkers)
               (or squad-retreat-or-losing? local-losing-hg?)
               (for/fold ([best : (Option (Pairof Float Float)) #f]
                          [bd : Float +inf.0] #:result best)
                         ([sp (in-list all-spotters)])
                 (define z (fp-unit-ground-z sp))
                 (define x (uh-x sp))
                 (define y (uh-y sp))
                 (define d (dist2 hcx hcy x y))
                 (if (and z (<= z (- hcz 1.5)) ; physics: height difference between cliff levels
                          (< d bd)
                          (> (+ (* (- x hcx) dx) (* (- y hcy) dy)) 0.0)
                          (for/or : Boolean ([s (in-list hg-stalkers)])
                            (<= (dist2 (uh-x s) (uh-y s) x y) STALKER-BLINK-MAX-RANGE)))
                     (values (cons x y) d)
                     (values best bd)))))
        ;; A closing melee line can pin the squad before an injured unit
        ;; can Blink back. Keep a group exit for multiple nearby attackers.
        (define melee-exit? : Boolean
          (and (or squad-retreat-or-losing? local-losing-hg?)
               (>= (length hg-stalkers) 2)
               (or (not (= dx 0.0)) (not (= dy 0.0)))
               (>= (for/sum : Integer ([e (in-list vis-enemies)])
                     (define stats (cached-unit-combat-stats (uh-type e)))
                     (define ez (stalker-entity-terrain-z e))
                     (if (and (> (safe-fl (hash-ref stats 'ground-dps (lambda () 0.0)) 0.0) 0.0)
                              (<= (enemy-ground-range e) 1.5) ; physics: melee weapon range
                              (for/or : Boolean ([s (in-list hg-stalkers)])
                                (define sz (stalker-entity-terrain-z s))
                                (and sz ez (< (abs (- sz ez)) 1.35)
                                     (<= (dist2 (uh-x s) (uh-y s) (uh-x e) (uh-y e))
                                         STALKER-BLINK-MAX-RANGE))))
                         1 0))
                   2)))
        (define group-exit? (or melee-exit? (and best-low-xy (>= (length hg-stalkers) 2))))
        ;; Pass 1: Injured Stalker Blink-Back (`shields < 25.0` OR `hull-hp < 44.0` OR `total-hp-ratio < 0.55`)
        (when (pair? vis-enemies)
          (for ([s (in-list stalkers)]
                #:unless (and group-exit? (memq s hg-stalkers)))
            (define tag (uh-tag s))
            (define ready-f (hash-ref blink-ht tag (lambda () -10000)))
            (when (>= current-frame ready-f)
              (define sh (uh-shields s))
              (define hull-hp (max 0.0 (- (uh-total-hp s) sh)))
              (define injured?
                (and (not (and forward-strike-imminent? (>= (uh-total-hp s) 70.0)))
                     (or (< sh 25.0) (< hull-hp 44.0) (< (uh-hp-ratio s) 0.55))))
              (when injured?
                (define ux (uh-x s))
                (define uy (uh-y s))
                (define-values (near-e near-d)
                  (for/fold ([be : Any #f] [bd : Float 11.51]) ([e (in-list vis-enemies)])
                    (define d (dist2 ux uy (uh-x e) (uh-y e)))
                    (if (< d bd) (values e d) (values be bd))))
                (when near-e
                  (define ex (uh-x near-e))
                  (define ey (uh-y near-e))
                  (define raw-dx (- ux ex))
                  (define raw-dy (- uy ey))
                  (define raw-d (max 0.01 (flsqrt (+ (* raw-dx raw-dx) (* raw-dy raw-dy)))))
                  (define away-x (/ raw-dx raw-d))
                  (define away-y (/ raw-dy raw-d))
                  (define-values (h-sx h-sy h-cnt max-back-off)
                    (for/fold ([sx : Float 0.0] [sy : Float 0.0] [cnt : Integer 0] [mbo : Float 0.0])
                              ([hs (in-list healthy-stalkers)]
                               #:when (and (not (= (uh-tag hs) tag))
                                           (<= (dist2 ux uy (uh-x hs) (uh-y hs)) 8.0)
                                           (>= (dist2 (uh-x hs) (uh-y hs) ex ey) (- near-d 0.5))))
                      (define back-proj (+ (* (- (uh-x hs) ux) away-x) (* (- (uh-y hs) uy) away-y)))
                      (values (+ sx (uh-x hs)) (+ sy (uh-y hs)) (add1 cnt)
                              (max mbo (max 0.0 (min 3.0 back-proj))))))
                  (define-values (dir-x dir-y)
                    (if (> h-cnt 0)
                        (let* ([hcx (/ h-sx (exact->inexact h-cnt))]
                               [hcy (/ h-sy (exact->inexact h-cnt))]
                               [tx (+ hcx (* 2.8 away-x))]
                               [ty (+ hcy (* 2.8 away-y))]
                               [vx (- tx ux)]
                               [vy (- ty uy)]
                               [vd (max 0.01 (flsqrt (+ (* vx vx) (* vy vy))))])
                          (if (> (+ (* (/ vx vd) away-x) (* (/ vy vd) away-y)) 0.25)
                              (values (/ vx vd) (/ vy vd))
                              (values away-x away-y)))
                        (values away-x away-y)))
                  (define step-dist : Float
                    (cond
                      [(and (> h-cnt 0) (<= near-d 4.5) (>= hull-hp 36.0))
                       (max 2.2 (min 3.0 (max 2.2 (- 5.8 near-d))))]
                      [(> h-cnt 0)
                       (min 6.0 (+ max-back-off (if (< hull-hp 36.0) 3.4 2.7)))]
                      [else
                       (if (< hull-hp 36.0) 3.8 3.4)]))
                  (define bx (clamp-coord (+ ux (* step-dist dir-x))))
                  (define by (clamp-coord (+ uy (* step-dist dir-y))))
                  (reserve-blink! tag)
                  (hash-set! handled-tags tag #t)
                  (set! out (cons (spell-directive tag 'stalker 'blink 'point 0 bx by 'stalker-blink-back) out)))))))
        ;; Both exits share the wing spacing and per-unit cooldown.
        (when (pair? hg-stalkers)
          (define low-escaped-stalker-cnt : Integer
            (for/sum : Integer ([s (in-list stalkers)])
              (define sz0 (stalker-entity-terrain-z s))
              (if (and sz0 (<= sz0 (- hcz 1.5))) 1 0)))
          (cond
            [(or best-low-xy melee-exit?)
             (define away-distance (max 0.01 (flsqrt (+ (* dx dx) (* dy dy)))))
             (define away-ux (/ dx away-distance))
             (define away-uy (/ dy away-distance))
             (define-values (esc-ux esc-uy)
               (cond
                 [best-low-xy
                  (let* ([lx (car best-low-xy)]
                         [ly (cdr best-low-xy)]
                         [dx (- lx hcx)]
                         [dy (- ly hcy)]
                         [dn (max 0.01 (flsqrt (+ (* dx dx) (* dy dy))))])
                    (values (/ dx dn) (/ dy dn)))]
                 [retreat-anchor-xy
                  (let* ([rx (safe-fl (car retreat-anchor-xy) hcx)]
                         [ry (safe-fl (cdr retreat-anchor-xy) hcy)]
                         [rdx (- rx hcx)]
                         [rdy (- ry hcy)]
                         [rdn (max 0.01 (flsqrt (+ (* rdx rdx) (* rdy rdy))))]
                         [rux (/ rdx rdn)]
                         [ruy (/ rdy rdn)]
                         [bx0 (+ (* 0.55 away-ux) (* 0.45 rux))]
                         [by0 (+ (* 0.55 away-uy) (* 0.45 ruy))]
                         [bn (max 0.01 (flsqrt (+ (* bx0 bx0) (* by0 by0))))])
                    (if (> (+ (* (/ bx0 bn) away-ux) (* (/ by0 bn) away-uy)) 0.15)
                        (values (/ bx0 bn) (/ by0 bn))
                        (values away-ux away-uy)))]
                 [else (values away-ux away-uy)]))
             (define esc-px (- esc-uy))
             (define esc-py esc-ux)
             (define hg-ready
               (for/list : (Listof Any)
                         ([s (in-list hg-stalkers)]
                          #:when (and (not (hash-has-key? handled-tags (uh-tag s)))
                                      (>= current-frame (hash-ref blink-ht (uh-tag s) (lambda () -10000)))))
                 s))
             (when (pair? hg-ready)
               (define lip-x (if best-low-xy (clamp-coord (- (car best-low-xy) (* 2.4 esc-ux))) hcx))
               (define lip-y (if best-low-xy (clamp-coord (- (cdr best-low-xy) (* 2.4 esc-uy))) hcy))
               (define-values (dh-blinkers dh-trailers)
                 (for/fold ([bs : (Listof Any) '()] [ts : (Listof Any) '()]
                            #:result (values (reverse bs) (reverse ts)))
                           ([s (in-list hg-ready)])
                   (define behind-lip
                     (+ (* (- lip-x (uh-x s)) esc-ux)
                        (* (- lip-y (uh-y s)) esc-uy)))
                   ;; Stalkers within <= 4.2t of the downhill cliff lip can clear the cliff in one 7.5t Blink;
                   ;; Stalkers 4.2..10.5t back behind the lip advance to the lip first when low ground is known!
                   (if (and best-low-xy (> behind-lip 4.2) (<= behind-lip 10.5))
                       (values bs (cons s ts))
                       (values (cons s bs) ts))))
               (define sorted-dh
                 (sort dh-blinkers
                       (lambda ([a : Any] [b : Any])
                         (define la (+ (* (- (uh-x a) hcx) esc-px) (* (- (uh-y a) hcy) esc-py)))
                         (define lb (+ (* (- (uh-x b) hcx) esc-px) (* (- (uh-y b) hcy) esc-py)))
                         (or (< la lb) (and (= la lb) (< (uh-tag a) (uh-tag b)))))))
               (define n-dh (length sorted-dh))
               (for ([s (in-list sorted-dh)]
                     [idx (in-naturals)])
                 (define tag (uh-tag s))
                 (define ux (uh-x s))
                 (define uy (uh-y s))
                 (define lat-off (stalker-fanned-wing-offset idx n-dh))
                 (define goal-x
                   (if best-low-xy
                       (clamp-coord (+ lip-x (* 3.4 esc-ux) (* lat-off esc-px)))
                       (clamp-coord (+ ux (* 6.8 esc-ux) (* (* 0.55 lat-off) esc-px)))))
                 (define goal-y
                   (if best-low-xy
                       (clamp-coord (+ lip-y (* 3.4 esc-uy) (* lat-off esc-py)))
                       (clamp-coord (+ uy (* 6.8 esc-uy) (* (* 0.55 lat-off) esc-py)))))
                 (define dg (dist2 ux uy goal-x goal-y))
                 (define-values (bx by)
                   (if (<= dg STALKER-BLINK-MAX-RANGE)
                       (values goal-x goal-y)
                       (let ([r (/ STALKER-BLINK-MAX-RANGE (max 0.01 dg))])
                         (values (clamp-coord (+ ux (* (- goal-x ux) r)))
                                 (clamp-coord (+ uy (* (- goal-y uy) r)))))))
                 (reserve-blink! tag)
                 (hash-set! handled-tags tag #t)
                 (set! out (cons (spell-directive tag 'stalker 'blink 'point 0 bx by
                                                  (if best-low-xy 'stalker-blink-downhill-escape
                                                      'stalker-blink-melee-escape)) out)))
               (when (and include-waterfall-moves?
                          (pair? dh-trailers)
                          (or (pair? sorted-dh) (> low-escaped-stalker-cnt 0)))
                 (define n-tr (length dh-trailers))
                 (for ([s (in-list dh-trailers)]
                       [idx (in-naturals)])
                   (define tag (uh-tag s))
                   (define lat (* 0.45 (stalker-fanned-wing-offset idx n-tr)))
                   (define mx (clamp-coord (+ lip-x (* -0.5 esc-ux) (* lat esc-px))))
                   (define my (clamp-coord (+ lip-y (* -0.5 esc-uy) (* lat esc-py))))
                   (hash-set! handled-tags tag #t)
                   (set! out (cons (spell-directive tag 'stalker 'move 'move 0 mx my 'stalker-waterfall-lip-advance) out)))))]
            [else
             ;; Legacy Pass 1b: isolated <= 2 high-ground cliff scouts outnumbered >= 2:1 with shields < 35.0
             (for ([s (in-list hg-stalkers)])
               (define tag (uh-tag s))
               (define sz (stalker-entity-terrain-z s))
               (when (and sz
                          (>= sz 10.0)
                          (not (hash-has-key? handled-tags tag))
                          (>= current-frame (hash-ref blink-ht tag (lambda () -10000)))
                          (< (uh-shields s) 35.0))
                 (define ux (uh-x s))
                 (define uy (uh-y s))
                 (define-values (esx esy ecnt)
                   (for/fold ([sx : Float 0.0] [sy : Float 0.0] [cnt : Integer 0])
                             ([e (in-list vis-enemies)])
                     (define ez (stalker-entity-terrain-z e))
                     (if (and ez
                              (< (abs (- ez sz)) 1.2)
                              (<= (dist2 ux uy (uh-x e) (uh-y e)) 6.5))
                         (values (+ sx (uh-x e)) (+ sy (uh-y e)) (add1 cnt))
                         (values sx sy cnt))))
                 (define local-ally-cnt
                   (for/sum : Integer ([a (in-list stalkers)]
                                       #:when (<= (dist2 ux uy (uh-x a) (uh-y a)) 6.5))
                     1))
                 (when (and (<= local-ally-cnt 2)
                            (>= ecnt (* 2 local-ally-cnt)))
                   (define ecx (/ esx (exact->inexact ecnt)))
                   (define ecy (/ esy (exact->inexact ecnt)))
                   (define dx (- ux ecx))
                   (define dy (- uy ecy))
                   (define dn (max 0.01 (flsqrt (+ (* dx dx) (* dy dy)))))
                   (define bx (clamp-coord (+ ux (* 6.5 (/ dx dn)))))
                   (define by (clamp-coord (+ uy (* 6.5 (/ dy dn)))))
                   (reserve-blink! tag)
                   (hash-set! handled-tags tag #t)
                   (set! out (cons (spell-directive tag 'stalker 'blink 'point 0 bx by 'stalker-blink-downhill-escape) out)))))]))
        ;; Pass 2: Coordinated Blink-Forward Snipe (`>= 5` vs ground HV or `>= 4` vs capital air HV)
        (define ready-healthy
          (for/list : (Listof Any)
                    ([s (in-list stalkers)]
                     #:when (and (not (hash-has-key? handled-tags (uh-tag s)))
                                 (>= (uh-total-hp s) 75.0) ; governor-param: >=75 EHP forward-Blink Stalker threshold
                                 (>= current-frame (hash-ref blink-ht (uh-tag s) (lambda () -10000)))))
            s))
        (when (and allow-forward?
                   (not (eq? posture 'retreat))
                   (pair? vis-enemies)
                   (>= (length ready-healthy) 4)) ; pro-data: >=4 Stalker cohort forward-Blink floor
          (define rn (exact->inexact (length ready-healthy)))
          (define scx (/ (for/fold ([s : Float 0.0]) ([u (in-list ready-healthy)]) (+ s (uh-x u))) rn))
          (define scy (/ (for/fold ([s : Float 0.0]) ([u (in-list ready-healthy)]) (+ s (uh-y u))) rn))
          (define scz-opt : (Option Float)
            (let ([zs (filter real? (map stalker-entity-terrain-z ready-healthy))])
              (if (null? zs)
                  #f
                  (/ (for/fold ([s : Float 0.0]) ([z (in-list zs)]) (+ s z))
                     (exact->inexact (length zs))))))
          ;; Find highest-priority high-value siege/splash/capital target within strike scan range
          ;; (skip uphill ground HV targets `ez - scz >= 1.5` here so Pass 2b handles cliff waterfall Blink
          ;; with spotter validation and trailing-row lip advance!)
          (define best-hv : Any
            (for/fold ([bt : Any #f] [bsc : Float 0.0] #:result bt)
                      ([e (in-list vis-enemies)])
              (define raw-et (uh-raw-type e))
              (define cap-air-e?
                (and (memq raw-et '(tempest battlecruiser carrier brood-lord broodlord liberator-ag)) #t))
              (define ez0 (stalker-entity-terrain-z e))
              (define uphill-gnd-hv?
                (and (not cap-air-e?) scz-opt ez0 (>= (- ez0 scz-opt) 1.5)))
              (if uphill-gnd-hv?
                  (values bt bsc)
                  (let* ([max-scan-d (if cap-air-e? 14.8 13.5)] ; physics: 14.8t covers range-14 Tempest standoff
                         [pri0 (stalker-snipe-hv-priority raw-et)]
                         [pri (if (> pri0 0.0) pri0 (stalker-snipe-hv-priority (uh-type e)))])
                    (if (> pri 0.0)
                        (let ([d (dist2 scx scy (uh-x e) (uh-y e))])
                          (if (<= d max-scan-d)
                              (let ([sc (- pri (* 4.0 d) (* 0.05 (uh-total-hp e)))])
                                (if (> sc bsc) (values e sc) (values bt bsc)))
                              (values bt bsc)))
                        (values bt bsc))))))
          (when best-hv
            (define hv-x (uh-x best-hv))
            (define hv-y (uh-y best-hv))
            (define hv-tag (uh-tag best-hv))
            (define hv-type (uh-raw-type best-hv))
            (define cap-air-hv?
              (and (memq hv-type '(tempest battlecruiser carrier brood-lord broodlord liberator-ag)) #t))
            (define strike-max-d : Float
              (cond [(eq? hv-type 'siege-tank-sieged) 11.6]
                    [(eq? hv-type 'colossus) 11.2]
                    [cap-air-hv? 14.5] ; physics: 8t Blink + 6t Stalker range + 0.5t margin
                    [else 11.5]))
            (define core-in-strike : (Listof Any)
              (for/list : (Listof Any)
                        ([s (in-list ready-healthy)]
                         #:when (and (or cap-air-hv? (>= (uh-total-hp s) 85.0))
                                     (<= (dist2 (uh-x s) (uh-y s) hv-x hv-y) strike-max-d)))
                s))
            (define hv-centroid-d : Float
              (if (pair? core-in-strike)
                  (let* ([cn (exact->inexact (length core-in-strike))]
                         [ccx (/ (for/fold ([s : Float 0.0]) ([u (in-list core-in-strike)]) (+ s (uh-x u))) cn)]
                         [ccy (/ (for/fold ([s : Float 0.0]) ([u (in-list core-in-strike)]) (+ s (uh-y u))) cn)])
                    (dist2 ccx ccy hv-x hv-y))
                  (dist2 scx scy hv-x hv-y)))
            (define centroid-in-range?
              (cond [(eq? hv-type 'siege-tank-sieged) (<= hv-centroid-d 10.6)]
                    [(eq? hv-type 'colossus) (<= hv-centroid-d 10.15)]
                    [cap-air-hv? (<= hv-centroid-d 14.2)] ; physics: 8.0t Blink + 6.0t Stalker range = 14.0t instant fire
                    [else (<= hv-centroid-d 11.5)]))
            (define strike-stalkers
              (if centroid-in-range? core-in-strike '()))
            (define local-enemy-cnt
              (for/sum : Integer ([e (in-list vis-enemies)]
                                  #:when (and (not (memq (uh-type e)
                                                         '(scv probe drone mule overlord overseer observer
                                                           larva egg medivac warp-prism warp-prism-phasing)))
                                              (<= (dist2 hv-x hv-y (uh-x e) (uh-y e)) 10.0)))
                1))
            (define other-sieged-tanks-in-range
              (for/sum : Integer ([e (in-list vis-enemies)]
                                  #:when (and (not (= (uh-tag e) hv-tag))
                                              (eq? (uh-raw-type e) 'siege-tank-sieged)
                                              (<= (dist2 hv-x hv-y (uh-x e) (uh-y e)) 13.0)))
                1))
            (define n-strike (length strike-stalkers))
            (define min-strike-n : Integer (if cap-air-hv? 4 5)) ; pro-data: >=4 Stalkers vs capital air, >=5 vs ground siege
            (define tank-overlap-safe?
              (or (< other-sieged-tanks-in-range 2)
                  (and (>= n-strike 7)
                       (<= local-enemy-cnt (* n-strike 2)))))
            (when (and (>= n-strike min-strike-n)
                       (<= local-enemy-cnt (* n-strike 2))
                       tank-overlap-safe?)
              (define join-max-d : Float (if cap-air-hv? 16.5 15.5)) ; physics: 16.5t back-row Stalker join window
              (define all-join-stalkers : (Listof Any)
                (for/list : (Listof Any)
                          ([s (in-list stalkers)]
                           #:when (and (not (hash-has-key? handled-tags (uh-tag s)))
                                       (>= (uh-total-hp s) 70.0)
                                       (>= current-frame (hash-ref blink-ht (uh-tag s) (lambda () -10000)))
                                       (<= (dist2 (uh-x s) (uh-y s) hv-x hv-y) join-max-d)))
                  s))
              (define n-join (length all-join-stalkers))
              (define land-r : Float
                (cond [(eq? hv-type 'siege-tank-sieged) 1.25]
                      [(eq? hv-type 'colossus) 2.6]
                      [else 2.8]))
              (define base-ray-th : Float
                (real->double-flonum (atan (- scy hv-y) (- scx hv-x))))
              (define ray-ux : Float (flcos base-ray-th))
              (define ray-uy : Float (flsin base-ray-th))
              (define ray-px : Float (- ray-uy))
              (define ray-py : Float ray-ux)
              (define sorted-blinkers : (Listof Any)
                (sort all-join-stalkers
                      (lambda ([a : Any] [b : Any])
                        (define la : Float (+ (* (- (uh-x a) hv-x) ray-px) (* (- (uh-y a) hv-y) ray-py)))
                        (define lb : Float (+ (* (- (uh-x b) hv-x) ray-px) (* (- (uh-y b) hv-y) ray-py)))
                        (or (< la lb) (and (= la lb) (< (uh-tag a) (uh-tag b)))))))
              (define fan-half-ang : Float
                (if (eq? hv-type 'siege-tank-sieged) 0.38 0.65))
              (define n-blinkers-denom : Float (exact->inexact (max 1 (sub1 n-join))))
              (for ([s (in-list sorted-blinkers)]
                    [idx (in-naturals)])
                (define tag (uh-tag s))
                (define ux (uh-x s))
                (define uy (uh-y s))
                (define angle-off : Float
                  (if (> n-join 1)
                      (+ (- fan-half-ang) (* (* 2.0 fan-half-ang) (/ (exact->inexact idx) n-blinkers-denom)))
                      0.0))
                (define ang : Float (+ base-ray-th angle-off))
                (define goal-x (clamp-coord (+ hv-x (* land-r (flcos ang)))))
                (define goal-y (clamp-coord (+ hv-y (* land-r (flsin ang)))))
                (define d-goal (dist2 ux uy goal-x goal-y))
                (when (> (dist2 ux uy hv-x hv-y) (+ land-r 1.5))
                  (define-values (bx by)
                    (if (<= d-goal STALKER-BLINK-MAX-RANGE)
                        (values goal-x goal-y)
                        (let ([ratio (/ STALKER-BLINK-MAX-RANGE (max 0.01 d-goal))])
                          (values (clamp-coord (+ ux (* (- goal-x ux) ratio)))
                                  (clamp-coord (+ uy (* (- goal-y uy) ratio)))))))
                  (reserve-blink! tag)
                  (hash-set! handled-tags tag #t)
                  (set! out (cons (spell-directive tag 'stalker 'blink 'point hv-tag bx by 'stalker-blink-forward-snipe) out)))))))
        ;; Pass 2b (W73-L2 True Sequential Spotter-Guided Uphill Waterfall Blink + Fanned Rim Arc + Lip-Advance):
        ;; 1. Works on BOTH undefended/flank high-ground cliff rims (`z_dest - z_self >= 1.5`) revealed by any
        ;;    friendly air/high-ground spotter (`observer`, `warp-prism`, `warp-prism-phasing`, `oracle`, `phoenix`,
        ;;    `hallucination`, or already-blinked allied HG Stalker) AND defended high-ground targets when local
        ;;    high-ground vision is live and destination local enemy power `<= 1.05 * squad_power`.
        ;; 2. Fans landing slots across Left/Right wings (`+/- 1.2..2.8t` lateral spread, leaving the central
        ;;    `[-1.2, +1.2]` cliff-lip entry corridor open!) so front Stalkers never body-block rear Stalkers.
        ;; 3. Cascades trailing Blink-ready rows (`3.5..9.5t` behind the cliff lip, beyond `7.95t` Blink reach)
        ;;    forward to the cliff lip (`Move 16`, `'stalker-waterfall-lip-advance`) and counts already-blinked
        ;;    HG Stalkers toward cohort completion so multi-row squads reach 100% plateau completion!
        (when (and allow-forward? (not (eq? posture 'retreat)))
          (define z-stalkers
            (for/list : (Listof Any)
                      ([s (in-list stalkers)]
                       #:when (and (not (hash-has-key? handled-tags (uh-tag s)))
                                   (stalker-entity-terrain-z s)))
              s))
          (when (pair? z-stalkers)
            (define min-sz : Float
              (for/fold ([mz : Float 999.0]) ([s (in-list z-stalkers)])
                (min mz (or (stalker-entity-terrain-z s) 999.0))))
            (define low-ready
              (for/list : (Listof Any)
                        ([s (in-list z-stalkers)]
                         #:when (let ([sz (or (stalker-entity-terrain-z s) 999.0)])
                                  (and (< (- sz min-sz) 1.2)
                                       (>= (uh-total-hp s) 70.0) ; governor-param: >=70 EHP uphill Blink Stalker floor
                                       (>= current-frame (hash-ref blink-ht (uh-tag s) (lambda () -10000))))))
                s))
            (when (pair? low-ready)
              (define ln (exact->inexact (length low-ready)))
              (define lcx (/ (for/fold ([s : Float 0.0]) ([u (in-list low-ready)]) (+ s (uh-x u))) ln))
              (define lcy (/ (for/fold ([s : Float 0.0]) ([u (in-list low-ready)]) (+ s (uh-y u))) ln))
              (define lcz (/ (for/fold ([s : Float 0.0]) ([u (in-list low-ready)])
                               (+ s (or (stalker-entity-terrain-z u) min-sz)))
                             ln))
              ;; Candidate 1: Friendly high-ground spotters (`sp_z - lcz >= 1.5`) within <= 14.0t of low-ground Stalkers
              (define-values (best-sp-x best-sp-y best-sp-z best-sp-found? best-sp-sc)
                (for/fold ([bx : Float 0.0] [by : Float 0.0] [bz : Float 0.0] [bf? : Boolean #f] [bsc : Float 1.0e9])
                          ([sp (in-list all-spotters)]
                           #:when (and (hash? sp)
                                       (not (dyn-u-snapshot-flag sp))))
                  (define spz (stalker-entity-terrain-z sp))
                  (if (and spz (>= (- spz lcz) 1.5))
                      (let* ([spx (uh-x sp)]
                             [spy (uh-y sp)]
                             [dc (dist2 lcx lcy spx spy)]
                             [dv (for/fold ([md : Float dc]) ([s (in-list low-ready)])
                                   (min md (dist2 (uh-x s) (uh-y s) spx spy)))])
                        (if (<= dv 12.5) ; physics: <=12.5t vanguard-to-spotter cliff waterfall reach
                            (let* ([obj-pen
                                    (if push-target-xy
                                        (* 0.35 (dist2 spx spy
                                                       (safe-fl (car push-target-xy) spx)
                                                       (safe-fl (cdr push-target-xy) spy)))
                                        0.0)]
                                   ;; Prefer dedicated air/hallucination spotters slightly ahead of already-blinked Stalkers
                                   [sp-bonus (if (eq? (uh-type sp) 'stalker) 1.5 0.0)]
                                   [sc (+ dv (* 0.25 dc) obj-pen sp-bonus)])
                              (if (< sc bsc)
                                  (values spx spy spz #t sc)
                                  (values bx by bz bf? bsc)))
                            (values bx by bz bf? bsc)))
                      (values bx by bz bf? bsc))))
              ;; Candidate 2: Visible uphill enemy unit or structure (`ez - lcz >= 1.5`) within <= 12.0t
              (define-values (best-eu-x best-eu-y best-eu-z best-eu-tag best-eu-found?)
                (for/fold ([bx : Float 0.0] [by : Float 0.0] [bz : Float 0.0] [bt : Integer 0]
                           [bf? : Boolean #f] [bd : Float 12.01]
                           #:result (values bx by bz bt bf?))
                          ([e (in-list (if (null? vis-enemy-bldgs) vis-enemies (append vis-enemies vis-enemy-bldgs)))])
                  (define ez (stalker-entity-terrain-z e))
                  (if (and ez (not (uh-flying? e)) (>= (- ez lcz) 1.5))
                      (let ([dv (for/fold ([md : Float 999.0]) ([s (in-list low-ready)])
                                  (min md (dist2 (uh-x s) (uh-y s) (uh-x e) (uh-y e))))])
                        (if (< dv bd)
                            (values (uh-x e) (uh-y e) ez (uh-tag e) #t dv)
                            (values bx by bz bt bf? bd)))
                      (values bx by bz bt bf? bd))))
              (define use-enemy-anchor?
                (and best-eu-found?
                     (or (not best-sp-found?)
                         (<= (dist2 best-sp-x best-sp-y best-eu-x best-eu-y) 8.5))))
              (define anc-found? (or best-sp-found? best-eu-found?))
              (when anc-found?
                (define anc-x : Float (if use-enemy-anchor? best-eu-x best-sp-x))
                (define anc-y : Float (if use-enemy-anchor? best-eu-y best-sp-y))
                (define anc-z : Float (if use-enemy-anchor? best-eu-z best-sp-z))
                (define anc-tag : Integer (if use-enemy-anchor? best-eu-tag 0))
                ;; Forward unit vector from low-ground Stalkers across the cliff onto the high-ground plateau
                (define raw-fdx (- anc-x lcx))
                (define raw-fdy (- anc-y lcy))
                (define raw-fd (max 0.01 (flsqrt (+ (* raw-fdx raw-fdx) (* raw-fdy raw-fdy)))))
                (define fdx (/ raw-fdx raw-fd))
                (define fdy (/ raw-fdy raw-fd))
                (define pdx (- fdy))
                (define pdy fdx)
                ;; Vanguard low-ground Stalker distance to high-ground anchor
                (define d-front : Float
                  (for/fold ([md : Float raw-fd]) ([s (in-list low-ready)])
                    (min md (dist2 (uh-x s) (uh-y s) anc-x anc-y))))
                ;; Estimate low-ground cliff lip (`lip-x, lip-y`) and high-ground rim center (`rim-x, rim-y`)
                (define lip-backoff : Float (min 3.0 (max 1.3 (* 0.45 d-front))))
                (define lip-x : Float (clamp-coord (- anc-x (* lip-backoff fdx))))
                (define lip-y : Float (clamp-coord (- anc-y (* lip-backoff fdy))))
                (define rim-x : Float
                  (if use-enemy-anchor?
                      (clamp-coord (- anc-x (* (min 2.1 (* 0.32 d-front)) fdx)))
                      (clamp-coord (+ lip-x (* 2.4 fdx)))))
                (define rim-y : Float
                  (if use-enemy-anchor?
                      (clamp-coord (- anc-y (* (min 2.1 (* 0.32 d-front)) fdy)))
                      (clamp-coord (+ lip-y (* 2.4 fdy)))))
                ;; Require local high-ground vision at `(rim-x, rim-y)` (friendly air/HG spotter, active scan/revelation,
                ;; or visible uphill enemy within <= 2.6t revealing its own cliff-rim firing tile).
                (define rim-revealed? : Boolean
                  (or (high-ground-landing-revealed? rim-x rim-y anc-z all-spotters effects)
                      (and use-enemy-anchor? (<= (dist2 rim-x rim-y best-eu-x best-eu-y) 2.65))))
                ;; Count allied Stalkers already on the high-ground plateau within 12.5t of `(rim-x, rim-y)`
                (define hg-allied-stalkers
                  (for/list : (Listof Any)
                            ([a (in-list ally-units)]
                             #:when (and (hash? a)
                                         (eq? (uh-type a) 'stalker)
                                         (not (uh-hallucination? a))
                                         (let ([az (stalker-entity-terrain-z a)])
                                           (and az
                                                (>= az (- anc-z 0.85))
                                                (<= (dist2 (uh-x a) (uh-y a) rim-x rim-y) 12.5)))))
                    a))
                (define nearby-low-ready
                  (for/list : (Listof Any)
                            ([s (in-list low-ready)]
                             #:when (<= (dist2 (uh-x s) (uh-y s) lip-x lip-y) 11.0))
                    s))
                ;; Compare destination local high-ground enemy power vs full participating Stalker cohort power
                (define dest-enemy-power : Float
                  (for/fold ([ep : Float 0.0]) ([e (in-list vis-enemies)])
                    (define ez (stalker-entity-terrain-z e))
                    (if (and (or (not ez) (>= ez (- anc-z 1.0)))
                             (<= (dist2 rim-x rim-y (uh-x e) (uh-y e)) 9.5))
                        (+ ep (stalker-enemy-combat-power e))
                        ep)))
                (define cohort-stalkers (append nearby-low-ready hg-allied-stalkers))
                (define squad-power : Float
                  (for/fold ([sp : Float 0.0]) ([s (in-list cohort-stalkers)])
                    (+ sp (max 50.0 (uh-total-hp s)))))
                (define total-cohort-n : Integer (length cohort-stalkers))
                (define cohort-size-ok? : Boolean
                  (or (>= total-cohort-n 3)
                      (and (>= total-cohort-n 1) (<= dest-enemy-power 1.0))))
                (when (and rim-revealed?
                           cohort-size-ok?
                           (<= dest-enemy-power (* 1.05 squad-power)))
                  ;; Sort low-ground ready Stalkers laterally so fanned wing slots never cross paths
                  (define sorted-low
                    (sort nearby-low-ready
                          (lambda ([a : Any] [b : Any])
                            (define la (+ (* (- (uh-x a) rim-x) pdx) (* (- (uh-y a) rim-y) pdy)))
                            (define lb (+ (* (- (uh-x b) rim-x) pdx) (* (- (uh-y b) rim-y) pdy)))
                            (or (< la lb) (and (= la lb) (< (uh-tag a) (uh-tag b)))))))
                  (define n-low (length sorted-low))
                  ;; First classify which Stalkers can reach their fanned plateau slot within <= 7.95t Blink range
                  ;; vs trailing rows 3.5..9.5t behind the lip that must step forward to the lip first!
                  (define blink-candidates : (Listof (Vector Any Float Float Float)) '())
                  (define trail-candidates : (Listof Any) '())
                  (for ([s (in-list sorted-low)]
                        [idx (in-naturals)])
                    (define ux (uh-x s))
                    (define uy (uh-y s))
                    (define lat-off (stalker-fanned-wing-offset idx n-low))
                    (define depth-step : Float (if (even? idx) 0.75 0.0))
                    (define gx (clamp-coord (+ rim-x (* depth-step fdx) (* lat-off pdx))))
                    (define gy (clamp-coord (+ rim-y (* depth-step fdy) (* lat-off pdy))))
                    (define dg (dist2 ux uy gx gy))
                    ;; Fallback closer rim slot (`1.65t` past lip + lateral wing) before declaring out-of-range
                    (define gx-near (clamp-coord (+ lip-x (* 1.65 fdx) (* lat-off pdx))))
                    (define gy-near (clamp-coord (+ lip-y (* 1.65 fdy) (* lat-off pdy))))
                    (define dg-near (dist2 ux uy gx-near gy-near))
                    (cond
                      [(<= dg STALKER-BLINK-MAX-RANGE)
                       (set! blink-candidates (cons (vector s gx gy lat-off) blink-candidates))]
                      [(<= dg-near STALKER-BLINK-MAX-RANGE)
                       (set! blink-candidates (cons (vector s gx-near gy-near lat-off) blink-candidates))]
                      [else
                       (define d-lip (dist2 ux uy lip-x lip-y))
                       (when (and (>= d-lip 1.2) (<= d-lip 10.5)) ; physics: covers 3.5..9.5t trailing waterfall rows
                         (set! trail-candidates (cons s trail-candidates)))]))
                  (define blink-vec-list (reverse blink-candidates))
                  (define trail-list (reverse trail-candidates))
                  (for ([bv (in-list blink-vec-list)])
                    (define s (vector-ref bv 0))
                    (define bx (vector-ref bv 1))
                    (define by (vector-ref bv 2))
                    (define tag (uh-tag s))
                    (reserve-blink! tag)
                    (hash-set! handled-tags tag #t)
                    (set! out (cons (spell-directive tag 'stalker 'blink 'point anc-tag bx by 'stalker-blink-uphill-in) out)))
                  (when (and include-waterfall-moves?
                             (pair? trail-list)
                             (or (pair? blink-vec-list) (pair? hg-allied-stalkers)))
                    (define n-tr (length trail-list))
                    (for ([s (in-list trail-list)]
                          [idx (in-naturals)])
                      (define tag (uh-tag s))
                      (define lat (* 0.45 (stalker-fanned-wing-offset idx n-tr)))
                      (define mx (clamp-coord (+ lip-x (* -0.55 fdx) (* lat pdx))))
                      (define my (clamp-coord (+ lip-y (* -0.55 fdy) (* lat pdy))))
                      (hash-set! handled-tags tag #t)
                      (set! out (cons (spell-directive tag 'stalker 'move 'move 0 mx my 'stalker-waterfall-lip-advance) out)))))))))
        (reverse out)])]))
