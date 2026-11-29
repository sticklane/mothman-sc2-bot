#lang typed/racket/base

;; =============================================================================
;; `lib/tactics/stealth-shimmer-response.rkt`
;; Cloaked Shimmer & Burrowed Movement Ripple Detection + Detector / Scan /
;; Blind AoE Skillshot Response (`execute-shimmer-and-burrow-ripple-response`).
;; =============================================================================

(require racket/list
         racket/math
         typed/racket/unsafe
         "../sc2-types.rkt"
         "../sc2-game-constants.rkt")

(module dyn-hash-ops racket/base
  (provide dyn-hash-ref)
  (define (dyn-hash-ref h k default)
    (if (hash? h)
        (hash-ref h k (lambda () default))
        default)))

(unsafe-require/typed (submod "." dyn-hash-ops)
  [dyn-hash-ref (-> Any Any Any Any)])

(provide
 shimmer-target-unit?
 mobile-or-static-detector-nearby?
 execute-shimmer-and-burrow-ripple-response)

(define SHIMMER-RAVEN-CLOSE-MAX-DIST 5.0)       ; physics: <= 5.0t closure keeps entire 6-7t mineral line inside 11.0t Raven detection
(define SHIMMER-RAVEN-CLOSE-TARGET 3.5)         ; physics: nominal 3.5t closure standoff over breached mineral line or shimmer (0 AA)
(define SHIMMER-RAVEN-REAR-ANCHOR 8.0)          ; physics: 8.0t rear anchor behind screening frontline defenders inside 11.0t detection
(define SHIMMER-RAVEN-REAR-MIN 6.8)             ; physics: minimum safe rear standoff behind screening defenders
(define SHIMMER-RAVEN-REAR-MAX 9.2)             ; physics: maximum rear anchor distance keeping threats inside 11.0t detection
(define SHIMMER-RAVEN-AA-STANDOFF 9.5)          ; sc2-constant: >= 9.5t Raven safety margin outside enemy anti-air weapons
(define SHIMMER-RAVEN-AA-NUDGE 9.6)             ; physics: 0.1t hysteresis buffer outside 9.5t anti-air standoff
(define SHIMMER-RAVEN-SCAN-COVER-DIST 8.0)      ; physics: Raven only suppresses Scanner Sweep once <= 8.0t (margin inside 11.0t)
(define SHIMMER-TURRET-SCAN-COVER-DIST 9.5)     ; physics: stationary Missile Turret covers moving cloaked units within <= 9.5t
(define SHIMMER-MINERAL-BREACH-RADIUS 7.5)      ; physics: cloaked threat inside 7.5t of mineral-line workers triggers close closure
(define SHIMMER-MINERAL-LINE-RADIUS 12.0)       ; sc2-constant: worker mineral-line pocket radius around owned TownHall
(define SHIMMER-UNSEEN-ENEMY-CLEAR-RADIUS 10.0) ; physics: no visible non-cloaked combat enemy within 10.0t implies unseen cloak damage
(define SHIMMER-SCAN-FRIENDLY-RADIUS 13.0)      ; sc2-constant: Scanner Sweep 13.0t vision radius around friendly units

(: shimmer-target-unit? (-> Any Boolean))
(define (shimmer-target-unit? e)
  (and (hash? e)
       (not (not (or (dyn-hash-ref e 'is-shimmer? #f)
                     (= (safe-exact-int (dyn-hash-ref e 'display-type 1) 1)
                        SC2-SHIMMER-DISPLAY-TYPE-HIDDEN)
                     (let ([cs (dyn-hash-ref e 'cloak-state 0)])
                       (or (eqv? cs 1) (eqv? cs 2)
                           (eq? cs 'cloaked) (eq? cs 'cloaked-detected)))
                     (let ([ck (dyn-hash-ref e 'cloak 0)])
                       (or (eqv? ck 1) (eqv? ck 2)
                           (eq? ck 'cloaked) (eq? ck 'cloaked-detected)))
                     (dyn-hash-ref e 'cloaked #f)
                     (dyn-hash-ref e 'is-cloaked? #f)
                     (dyn-hash-ref e 'burrowed #f)
                     (dyn-hash-ref e 'is-burrowed #f))))))

(: hash-has-xy? (-> Any Boolean))
(define (hash-has-xy? h)
  (and (hash? h)
       (real? (dyn-hash-ref h 'x #f))
       (real? (dyn-hash-ref h 'y #f))))

(: worker-unit-sym? (-> Any Boolean))
(define (worker-unit-sym? sym)
  (and (memq sym '(scv probe drone drone-burrowed)) #t))

(: raven-active-spell-order? (-> Any Boolean))
(define (raven-active-spell-order? u)
  (and (hash? u)
       (let ([oab (dyn-hash-ref u 'order-ability-id 0)]
             [osym (dyn-hash-ref u 'order-ability-sym #f)]
             [ords (dyn-hash-ref u 'orders '())])
         (or (and (exact-integer? oab)
                  (memv oab '(3747 3753 1764 349))
                  #t)
             (and (memq osym '(interference-matrix anti-armor-missile auto-turret)) #t)
             (and (list? ords)
                  (pair? ords)
                  (hash? (car ords))
                  (let* ([o0 (car ords)]
                         [a1 (dyn-hash-ref o0 'ability-id (dyn-hash-ref o0 'ability_id 0))]
                         [s1 (dyn-hash-ref o0 'ability-sym (dyn-hash-ref o0 'ability #f))])
                    (or (and (exact-integer? a1) (memv a1 '(3747 3753 1764 349)) #t)
                        (and (memq s1 '(interference-matrix anti-armor-missile auto-turret)) #t))))))))

(: clamp-coord (-> Float Float Float Float))
(define (clamp-coord v lo hi)
  (max lo (min hi v)))

(: pts-centroid (-> (Listof (Pairof Float Float)) (Values (Option Float) (Option Float))))
(define (pts-centroid pts)
  (let-values ([(sx sy n)
                (for/fold ([sx : Float 0.0] [sy : Float 0.0] [n : Exact-Nonnegative-Integer 0])
                          ([p (in-list pts)])
                  (values (+ sx (car p)) (+ sy (cdr p)) (+ n 1)))])
    (if (= n 0)
        (values #f #f)
        (let ([fn (->float n)])
          (values (/ sx fn) (/ sy fn))))))

(: push-outside-aa (-> Float Float Float Float (Listof (Pairof Float Float)) Float Float Float Float
                       (Values Float Float)))
(define (push-outside-aa x0 y0 fb-rx fb-ry aa-pts min-x max-x min-y max-y)
  (if (null? aa-pts)
      (values x0 y0)
      (let loop : (Values Float Float) ([ax : Float x0] [ay : Float y0] [iter : Integer 0])
        (if (>= iter 4)
            (values ax ay)
            (let-values ([(px py moved?)
                          (for/fold ([sx : Float 0.0] [sy : Float 0.0] [mv? : Boolean #f])
                                    ([ap (in-list aa-pts)])
                            (define d (dist2d ax ay (car ap) (cdr ap)))
                            (if (< d SHIMMER-RAVEN-AA-STANDOFF)
                                (let* ([need (- SHIMMER-RAVEN-AA-NUDGE d)]
                                       [ad (max 0.05 d)]
                                       [vx (if (> d 0.05) (/ (- ax (car ap)) ad) fb-rx)]
                                       [vy (if (> d 0.05) (/ (- ay (cdr ap)) ad) fb-ry)])
                                  (values (+ sx (* need vx)) (+ sy (* need vy)) #t))
                                (values sx sy mv?)))])
              (if (not moved?)
                  (values ax ay)
                  (loop (clamp-coord (+ ax px) min-x max-x)
                        (clamp-coord (+ ay py) min-y max-y)
                        (+ iter 1))))))))

(: find-unseen-damaged-mineral-line-targets
   (-> (Listof Any) (Listof Any) (Listof Any) (Listof Any) (Listof Any) (Listof (HashTable Any Any))))
(define (find-unseen-damaged-mineral-line-targets ally-units ally-bldgs enemy-units enemy-bldgs explicit-pts)
  (define th-pts : (Listof (Pairof Float Float))
    (for/list : (Listof (Pairof Float Float)) ([b (in-list ally-bldgs)]
                                              #:when (and (hash-has-xy? b)
                                                          (not (dyn-hash-ref b 'flying? #f))
                                                          (not (dyn-hash-ref b 'is-flying #f))
                                                          (memq (sc2-canonical-structure-sym (dyn-hash-ref b 'type 'unknown))
                                                                SC2-TOWNHALL-STRUCTURE-SYMS)))
      (cons (safe-real (dyn-hash-ref b 'x 0.0) 0.0)
            (safe-real (dyn-hash-ref b 'y 0.0) 0.0))))
  (define visible-noncloak-combat-pts : (Listof (Pairof Float Float))
    (append
     (for/list : (Listof (Pairof Float Float)) ([e (in-list enemy-units)]
                                               #:when (and (hash-has-xy? e)
                                                           (not (= (safe-exact-int (dyn-hash-ref e 'display-type 1) 1) 4))
                                                           (not (shimmer-target-unit? e))
                                                           (let ([et (sc2-canonical-unit-sym (dyn-hash-ref e 'type 'unknown))])
                                                             (and (not (worker-unit-sym? et))
                                                                  (not (sc2-non-combat-or-summon-sym? et))))))
       (cons (safe-real (dyn-hash-ref e 'x 9999.0) 9999.0)
             (safe-real (dyn-hash-ref e 'y 9999.0) 9999.0)))
     (for/list : (Listof (Pairof Float Float)) ([eb (in-list enemy-bldgs)]
                                               #:when (and (hash-has-xy? eb)
                                                           (not (= (safe-exact-int (dyn-hash-ref eb 'display-type 1) 1) 4))
                                                           (memq (sc2-canonical-structure-sym (dyn-hash-ref eb 'type 'unknown))
                                                                 '(photon-cannon bunker spine-crawler planetary-fortress))))
       (cons (safe-real (dyn-hash-ref eb 'x 9999.0) 9999.0)
             (safe-real (dyn-hash-ref eb 'y 9999.0) 9999.0)))))
  (: no-visible-enemy-near? (-> Float Float Boolean))
  (define (no-visible-enemy-near? wx wy)
    (not (for/or : Boolean ([ep (in-list visible-noncloak-combat-pts)])
           (<= (dist2d wx wy (car ep) (cdr ep)) SHIMMER-UNSEEN-ENEMY-CLEAR-RADIUS))))
  (define damaged-worker-pts : (Listof (Pairof Float Float))
    (for/list : (Listof (Pairof Float Float))
              ([u (in-list ally-units)]
               #:when (and (hash-has-xy? u)
                           (worker-unit-sym? (dyn-hash-ref u 'type 'unknown))
                           (let* ([wx (safe-real (dyn-hash-ref u 'x 0.0) 0.0)]
                                  [wy (safe-real (dyn-hash-ref u 'y 0.0) 0.0)]
                                  [ua? (not (not (or (dyn-hash-ref u 'under-attack? #f)
                                                     (dyn-hash-ref u 'under-attack #f))))]
                                  [hp-raw (dyn-hash-ref u 'hp (dyn-hash-ref u 'health #f))]
                                  [mhp-raw (dyn-hash-ref u 'max-hp (dyn-hash-ref u 'health-max #f))]
                                  [dmg? (and (real? hp-raw) (real? mhp-raw)
                                             (> (->float mhp-raw) 0.0)
                                             (< (->float hp-raw) (- (->float mhp-raw) 0.5)))]
                                  [near-th? (or (null? th-pts)
                                                (for/or : Boolean ([th (in-list th-pts)])
                                                  (<= (dist2d wx wy (car th) (cdr th))
                                                      SHIMMER-MINERAL-LINE-RADIUS)))])
                             (and near-th?
                                  (or ua? dmg?)
                                  (no-visible-enemy-near? wx wy)))))
      (cons (safe-real (dyn-hash-ref u 'x 0.0) 0.0)
            (safe-real (dyn-hash-ref u 'y 0.0) 0.0))))
  (define under-attack-th-pts : (Listof (Pairof Float Float))
    (for/list : (Listof (Pairof Float Float))
              ([b (in-list ally-bldgs)]
               #:when (and (hash-has-xy? b)
                           (not (dyn-hash-ref b 'flying? #f))
                           (not (dyn-hash-ref b 'is-flying #f))
                           (memq (sc2-canonical-structure-sym (dyn-hash-ref b 'type 'unknown))
                                 SC2-TOWNHALL-STRUCTURE-SYMS)
                           (or (dyn-hash-ref b 'under-attack? #f)
                               (dyn-hash-ref b 'under-attack #f))
                           (no-visible-enemy-near? (safe-real (dyn-hash-ref b 'x 0.0) 0.0)
                                                   (safe-real (dyn-hash-ref b 'y 0.0) 0.0))))
      (cons (safe-real (dyn-hash-ref b 'x 0.0) 0.0)
            (safe-real (dyn-hash-ref b 'y 0.0) 0.0))))
  (define explicit-damage-pts : (Listof (Pairof Float Float))
    (for/fold ([acc : (Listof (Pairof Float Float)) '()]) ([pt (in-list explicit-pts)])
      (cond
        [(and (pair? pt) (real? (car pt)) (real? (cdr pt)))
         (cons (cons (->float (car pt)) (->float (cdr pt))) acc)]
        [(hash-has-xy? pt)
         (cons (cons (safe-real (dyn-hash-ref pt 'x 0.0) 0.0)
                     (safe-real (dyn-hash-ref pt 'y 0.0) 0.0))
               acc)]
        [else acc])))
  (define all-pts : (Listof (Pairof Float Float))
    (append damaged-worker-pts under-attack-th-pts (reverse explicit-damage-pts)))
  (cond
    [(null? all-pts) '()]
    [(null? th-pts)
     (let-values ([(cx cy) (pts-centroid all-pts)])
       (if (and cx cy)
           (list (hasheq 'x cx 'y cy 'indicator-kind 'unseen-mineral-damage 'is-mineral-line-damage? #t))
           '()))]
    [else
     ;; Group unseen-damaged points by nearest owned TownHall so multi-base raids get distinct targets.
     (define out : (Listof (HashTable Any Any)) '())
     (for ([th (in-list th-pts)])
       (define near-pts : (Listof (Pairof Float Float))
         (for/list : (Listof (Pairof Float Float)) ([p (in-list all-pts)]
                                                   #:when (<= (dist2d (car p) (cdr p) (car th) (cdr th))
                                                              SHIMMER-MINERAL-LINE-RADIUS))
           p))
       (when (pair? near-pts)
         (let-values ([(cx cy) (pts-centroid near-pts)])
           (when (and cx cy)
             (set! out
                   (cons (hasheq 'x cx 'y cy 'indicator-kind 'unseen-mineral-damage 'is-mineral-line-damage? #t)
                         out))))))
     (reverse out)]))

(: mobile-or-static-detector-nearby? (-> Any Any Real Real Real Boolean))
(define (mobile-or-static-detector-nearby? ally-units ally-bldgs tx ty radius)
  (define u-list : (Listof Any) (if (list? ally-units) ally-units '()))
  (define b-list : (Listof Any) (if (list? ally-bldgs) ally-bldgs '()))
  (define r (max 0.0 (safe-finite-real radius 10.0)))
  (or (for/or : Boolean ([u (in-list u-list)])
        (and (hash? u)
             (let ([ut (dyn-hash-ref u 'type 'unknown)])
               (and (memq ut SC2-MOBILE-DETECTOR-SYMS) #t))
             (<= (dist2d (safe-real (dyn-hash-ref u 'x 999.0) 999.0)
                         (safe-real (dyn-hash-ref u 'y 999.0) 999.0)
                         tx ty)
                 r)))
      (for/or : Boolean ([b (in-list b-list)])
        (and (hash? b)
             (let ([bt (dyn-hash-ref b 'type 'unknown)])
               (and (memq bt SC2-STATIC-DETECTOR-SYMS) #t))
             (>= (safe-real (dyn-hash-ref b 'build-progress 1.0) 1.0)
                 SC2-BUILD-COMPLETE-PROGRESS)
             (<= (dist2d (safe-real (dyn-hash-ref b 'x 999.0) 999.0)
                         (safe-real (dyn-hash-ref b 'y 999.0) 999.0)
                         tx ty)
                 r)))))

;; Blind AoE Skillshot, Living Raven Mineral-Line Closure & Emergency Detector Response:
;; When an enemy unit is observed cloaked/burrowed/shimmering (`display-type = 2`,
;; `cloak = 1|2`, `is-shimmer? = #t`, `shimmer-and-burrow-ripples`) OR an owned mineral
;; line takes unseen damage with zero visible non-cloaked combat threats nearby:
;;   1. Emit `emergency-detector-response` prioritizing threatened mineral lines first.
;;   2. Fly living Ravens (not casting an active spell) directly to <= 5.0t over breached
;;      mineral lines / shimmers / unseen worker damage, while preserving rear anchoring
;;      behind screening frontline defenders and >= 9.5t anti-air standoff.
;;   3. Fire blind AoE / reveal spells on confirmed shimmers (never friendly-fire AoE on
;;      unseen mineral-line damage) and emit Scanner Sweep when no Raven (<= 8.0t) or
;;      Missile Turret (<= 9.5t) already covers the threat.
(: execute-shimmer-and-burrow-ripple-response (-> Any (Listof (Listof Any))))
(define (execute-shimmer-and-burrow-ripple-response obs)
  (define sanitized-obs : Any (if (hash? obs) obs (hash)))
  (define ally-raw (dyn-hash-ref sanitized-obs 'ally-units '()))
  (define bldg-raw (dyn-hash-ref sanitized-obs 'ally-buildings '()))
  (define enemy-raw (dyn-hash-ref sanitized-obs 'enemy-units '()))
  (define ebldg-raw (dyn-hash-ref sanitized-obs 'enemy-buildings '()))
  (define ripple-raw (dyn-hash-ref sanitized-obs 'shimmer-and-burrow-ripples
                                   (dyn-hash-ref sanitized-obs 'shimmer-ripples '())))
  (define unseen-pts-raw (dyn-hash-ref sanitized-obs 'unseen-damaged-mineral-pts
                                       (dyn-hash-ref sanitized-obs 'under-attack-mineral-pts '())))
  (define ally-units : (Listof Any) (if (list? ally-raw) ally-raw '()))
  (define ally-bldgs : (Listof Any) (if (list? bldg-raw) bldg-raw '()))
  (define enemy-units : (Listof Any) (if (list? enemy-raw) enemy-raw '()))
  (define enemy-bldgs : (Listof Any) (if (list? ebldg-raw) ebldg-raw '()))
  (define explicit-ripples : (Listof Any) (if (list? ripple-raw) ripple-raw '()))
  (define explicit-unseen-pts : (Listof Any) (if (list? unseen-pts-raw) unseen-pts-raw '()))
  (define map-w (max 64.0 (safe-finite-real (dyn-hash-ref sanitized-obs 'map-width 200.0) 200.0)))
  (define map-h (max 64.0 (safe-finite-real (dyn-hash-ref sanitized-obs 'map-height 200.0) 200.0)))
  (define min-x 4.0)
  (define min-y 4.0)
  (define max-x (- map-w 4.0))
  (define max-y (- map-h 4.0))

  (define explicit-shimmer-hashes : (Listof Any)
    (for/list : (Listof Any) ([r (in-list explicit-ripples)] #:when (hash? r)) r))
  (define enemy-shimmer-hashes : (Listof Any)
    (for/list : (Listof Any) ([e (in-list enemy-units)] #:when (shimmer-target-unit? e)) e))
  (define unseen-mineral-hashes : (Listof Any)
    (find-unseen-damaged-mineral-line-targets
     ally-units ally-bldgs enemy-units enemy-bldgs explicit-unseen-pts))

  (define all-targets : (Listof Any)
    (append explicit-shimmer-hashes enemy-shimmer-hashes unseen-mineral-hashes))
  (cond
    [(null? all-targets) '()]
    [else
     (define own-worker-pts : (Listof (Pairof Float Float))
       (for/list : (Listof (Pairof Float Float)) ([u (in-list ally-units)]
                                                 #:when (and (hash-has-xy? u)
                                                             (worker-unit-sym? (dyn-hash-ref u 'type 'unknown))))
         (cons (safe-real (dyn-hash-ref u 'x 0.0) 0.0)
               (safe-real (dyn-hash-ref u 'y 0.0) 0.0))))
     (define own-th-pts : (Listof (Pairof Float Float))
       (for/list : (Listof (Pairof Float Float)) ([b (in-list ally-bldgs)]
                                                 #:when (and (hash-has-xy? b)
                                                             (not (dyn-hash-ref b 'flying? #f))
                                                             (not (dyn-hash-ref b 'is-flying #f))
                                                             (memq (sc2-canonical-structure-sym (dyn-hash-ref b 'type 'unknown))
                                                                   SC2-TOWNHALL-STRUCTURE-SYMS)))
         (cons (safe-real (dyn-hash-ref b 'x 0.0) 0.0)
               (safe-real (dyn-hash-ref b 'y 0.0) 0.0))))
     (define home-anchor-pts : (Listof (Pairof Float Float))
       (if (pair? own-worker-pts) own-worker-pts own-th-pts))
     (: target-home-dist (-> Any Float))
     (define (target-home-dist t)
       (if (or (null? home-anchor-pts) (not (hash-has-xy? t)))
           1000.0
           (let ([tx0 (safe-real (dyn-hash-ref t 'x 160.0) 160.0)]
                 [ty0 (safe-real (dyn-hash-ref t 'y 160.0) 160.0)])
             (for/fold ([md : Float +inf.0]) ([hp (in-list home-anchor-pts)])
               (min md (dist2d tx0 ty0 (car hp) (cdr hp)))))))
     ;; Prioritize threats closest to owned workers/TownHalls so mineral-line raids
     ;; never get eclipsed by a distant mid-map shimmer or burrowed unit.
     (define primary-tgt : Any
       (if (null? home-anchor-pts)
           (car all-targets)
           (let-values ([(best _bd)
                         (for/fold ([b : Any (car all-targets)]
                                    [bd : Float (target-home-dist (car all-targets))])
                                   ([cand (in-list (cdr all-targets))])
                           (define cd (target-home-dist cand))
                           (if (< cd bd)
                               (values cand cd)
                               (values b bd)))])
             best)))

     (define tx (safe-exact-int (dyn-hash-ref primary-tgt 'x 160) 160))
     (define ty (safe-exact-int (dyn-hash-ref primary-tgt 'y 160) 160))
     (define tx-f (safe-real (dyn-hash-ref primary-tgt 'x (->float tx)) (->float tx)))
     (define ty-f (safe-real (dyn-hash-ref primary-tgt 'y (->float ty)) (->float ty)))
     (define kind (dyn-hash-ref primary-tgt 'indicator-kind 'cloaked-shimmer))
     (define unseen-damage-only?
       (not (not (or (eq? kind 'unseen-mineral-damage)
                     (dyn-hash-ref primary-tgt 'is-mineral-line-damage? #f)))))
     (define actions : (Listof (Listof Any))
       (list (list 'emergency-detector-response kind tx ty)))
     (: emit! (-> (Listof Any) Void))
     (define (emit! a) (set! actions (cons a actions)))

     ;; Check friendly AoE casters / revealers.
     ;; Never fire friendly-fire AoE spells onto an unseen-mineral-damage worker cluster.
     (for ([u (in-list ally-units)]
           #:when (hash? u))
       (define uid (dyn-hash-ref u 'id 0))
       (define utype (dyn-hash-ref u 'type 'unknown))
       (define energy (safe-real (dyn-hash-ref u 'energy 75.0) 75.0))
       (case utype
         [(ravager)
          (unless unseen-damage-only?
            (emit! (list 'blind-skillshot-shimmer uid 'corrosive-bile tx ty)))]
         [(high-templar)
          (when (and (not unseen-damage-only?) (>= energy 75.0))
            (emit! (list 'blind-skillshot-shimmer uid 'psi-storm tx ty)))]
         [(infestor infestor-burrowed)
          (when (and (not unseen-damage-only?) (>= energy 75.0))
            (emit! (list 'blind-skillshot-shimmer uid 'fungal-growth tx ty)))]
         [(disruptor)
          (unless unseen-damage-only?
            (emit! (list 'blind-skillshot-shimmer uid 'purification-nova tx ty)))]
         [(ghost)
          (when (and (not unseen-damage-only?) (>= energy 75.0))
            (emit! (list 'blind-skillshot-shimmer uid 'emp-round tx ty)))]
         [(oracle)
          (when (>= energy 25.0)
            (emit! (list 'blind-skillshot-shimmer uid 'oracle-revelation tx ty)))]))

     ;; Living Raven mineral-line closure (<= 5.0t over breached mineral lines / shimmers /
     ;; unseen worker damage) preserving screened rear-anchor, >= 9.5t AA standoff, and
     ;; active-spell guards.
     (define living-ravens : (Listof Any)
       (for/list : (Listof Any)
                 ([u (in-list ally-units)]
                  #:when (and (hash-has-xy? u)
                              (eq? (sc2-canonical-unit-sym (dyn-hash-ref u 'type 'unknown)) 'raven)
                              (not (dyn-hash-ref u 'is-hallucination #f))
                              (not (dyn-hash-ref u 'hallucination #f))
                              (let ([uid (dyn-hash-ref u 'id 0)])
                                (and (exact-integer? uid) (> uid 0)))
                              (not (raven-active-spell-order? u))))
         u))
     (when (pair? living-ravens)
       (define enemy-aa-pts : (Listof (Pairof Float Float))
         (append
          (for/list : (Listof (Pairof Float Float))
                    ([e (in-list enemy-units)]
                     #:when (and (hash-has-xy? e)
                                 (not (= (safe-exact-int (dyn-hash-ref e 'display-type 1) 1) 4))
                                 (sc2-unit-can-attack-air? (sc2-canonical-unit-sym (dyn-hash-ref e 'type 'unknown)))))
            (cons (safe-real (dyn-hash-ref e 'x 9999.0) 9999.0)
                  (safe-real (dyn-hash-ref e 'y 9999.0) 9999.0)))
          (for/list : (Listof (Pairof Float Float))
                    ([eb (in-list enemy-bldgs)]
                     #:when (and (hash-has-xy? eb)
                                 (not (= (safe-exact-int (dyn-hash-ref eb 'display-type 1) 1) 4))
                                 (memq (sc2-canonical-structure-sym (dyn-hash-ref eb 'type 'unknown))
                                       '(missile-turret photon-cannon spore-crawler bunker))))
            (cons (safe-real (dyn-hash-ref eb 'x 9999.0) 9999.0)
                  (safe-real (dyn-hash-ref eb 'y 9999.0) 9999.0)))))
       ;; Collect distinct threat coordinates (primary + any secondary mineral-line raid > 14t away),
       ;; ignoring passive enemy creep tumors / larvae so Ravens never chase tumors across the map.
       (: raven-relevant-shimmer? (-> Any Boolean))
       (define (raven-relevant-shimmer? cand)
         (not (memq (sc2-canonical-unit-sym (dyn-hash-ref cand 'type 'unknown))
                    '(creep-tumor creep-tumor-burrowed creep-tumor-queen larva))))
       (define distinct-threat-pts : (Listof (List Float Float Boolean))
         (let ([base-acc : (Listof (List Float Float Boolean))
                         (if (raven-relevant-shimmer? primary-tgt)
                             (list (list tx-f ty-f unseen-damage-only?))
                             '())])
           (for/fold ([acc : (Listof (List Float Float Boolean)) base-acc]
                      #:result (reverse acc))
                     ([cand (in-list all-targets)])
             (if (and (hash-has-xy? cand) (raven-relevant-shimmer? cand))
                 (let* ([cx0 (safe-real (dyn-hash-ref cand 'x tx-f) tx-f)]
                        [cy0 (safe-real (dyn-hash-ref cand 'y ty-f) ty-f)]
                        [near-home? (<= (target-home-dist cand) SHIMMER-MINERAL-LINE-RADIUS)]
                        [far-from-acc?
                         (for/and : Boolean ([p (in-list acc)])
                           (> (dist2d cx0 cy0 (car p) (cadr p)) 14.0))])
                   (if (and (or (null? acc) near-home?) far-from-acc?)
                       (cons (list cx0 cy0
                                   (not (not (or (eq? (dyn-hash-ref cand 'indicator-kind #f) 'unseen-mineral-damage)
                                                 (dyn-hash-ref cand 'is-mineral-line-damage? #f)))))
                             acc)
                       acc))
                 acc))))
       (define used-raven-ids : (Listof Integer) '())
       (for ([tinfo (in-list distinct-threat-pts)])
         (define cur-tx (car tinfo))
         (define cur-ty (cadr tinfo))
         (define cur-unseen? (caddr tinfo))
         (define avail-ravens : (Listof Any)
           (for/list : (Listof Any)
                     ([rv (in-list living-ravens)]
                      #:when (let ([rid (safe-exact-int (dyn-hash-ref rv 'id 0) 0)])
                               (and (> rid 0) (not (memv rid used-raven-ids)))))
             rv))
         (when (pair? avail-ravens)
           (define best-rv : Any
             (let-values ([(b _bd)
                           (for/fold ([b : Any (car avail-ravens)]
                                      [bd : Float (dist2d (safe-real (dyn-hash-ref (car avail-ravens) 'x cur-tx) cur-tx)
                                                          (safe-real (dyn-hash-ref (car avail-ravens) 'y cur-ty) cur-ty)
                                                          cur-tx cur-ty)])
                                     ([rv (in-list (cdr avail-ravens))])
                             (define d (dist2d (safe-real (dyn-hash-ref rv 'x cur-tx) cur-tx)
                                               (safe-real (dyn-hash-ref rv 'y cur-ty) cur-ty)
                                               cur-tx cur-ty))
                             (if (< d bd) (values rv d) (values b bd)))])
               b))
           (define rtag (safe-exact-int (dyn-hash-ref best-rv 'id 0) 0))
           (define rvx (safe-real (dyn-hash-ref best-rv 'x cur-tx) cur-tx))
           (define rvy (safe-real (dyn-hash-ref best-rv 'y cur-ty) cur-ty))
           (set! used-raven-ids (cons rtag used-raven-ids))
           (define def-pts : (Listof (Pairof Float Float))
             (for/list : (Listof (Pairof Float Float))
                       ([au (in-list ally-units)]
                        #:when (and (hash-has-xy? au)
                                    (not (eqv? (dyn-hash-ref au 'id -1) rtag))
                                    (not (dyn-hash-ref au 'is-hallucination #f))
                                    (let ([aut (sc2-canonical-unit-sym (dyn-hash-ref au 'type 'unknown))])
                                      (and (not (eq? aut 'raven))
                                           (not (worker-unit-sym? aut))
                                           (not (sc2-non-combat-or-summon-sym? aut))
                                           (<= (dist2d (safe-real (dyn-hash-ref au 'x 9999.0) 9999.0)
                                                       (safe-real (dyn-hash-ref au 'y 9999.0) 9999.0)
                                                       cur-tx cur-ty)
                                               22.0)))))
               (cons (safe-real (dyn-hash-ref au 'x cur-tx) cur-tx)
                     (safe-real (dyn-hash-ref au 'y cur-ty) cur-ty))))
           (define near-min-pts : (Listof (Pairof Float Float))
             (for/list : (Listof (Pairof Float Float))
                       ([mp (in-list home-anchor-pts)]
                        #:when (<= (dist2d (car mp) (cdr mp) cur-tx cur-ty) 24.0))
               mp))
           (define-values (dcx dcy) (pts-centroid def-pts))
           (define-values (mcx mcy) (pts-centroid near-min-pts))
           (define min-worker-d : Float
             (for/fold ([md : Float +inf.0]) ([mp (in-list near-min-pts)])
               (min md (dist2d cur-tx cur-ty (car mp) (cdr mp)))))
           (define d-def : Float (if (and dcx dcy) (dist2d cur-tx cur-ty dcx dcy) +inf.0))
           (define d-min : Float (if (and mcx mcy) (dist2d cur-tx cur-ty mcx mcy) +inf.0))
           ;; Keep 8.0t rear anchor behind screening defenders ONLY when defenders screen
           ;; in front of an unbreached mineral line; close to <= 5.0t on mineral breaches,
           ;; unscreened raids, shimmers, or unseen mineral-line damage!
           (define screened-rear-anchor? : Boolean
             (and (not cur-unseen?)
                  (pair? def-pts)
                  (pair? near-min-pts)
                  (> min-worker-d SHIMMER-MINERAL-BREACH-RADIUS)
                  (< d-def d-min)))
           (define-values (ref-x ref-y)
             (cond
               [(and screened-rear-anchor? dcx dcy mcx mcy)
                (values (+ (* 0.65 mcx) (* 0.35 dcx))
                        (+ (* 0.65 mcy) (* 0.35 dcy)))]
               [(and mcx mcy) (values mcx mcy)]
               [(and dcx dcy) (values dcx dcy)]
               [else (values rvx rvy)]))
           (define vdx (- ref-x cur-tx))
           (define vdy (- ref-y cur-ty))
           (define vd (dist2d cur-tx cur-ty ref-x ref-y))
           (define-values (rx ry)
             (if (> vd 0.1)
                 (values (/ vdx vd) (/ vdy vd))
                 (values -1.0 0.0)))
           (define standoff : Float
             (if screened-rear-anchor?
                 SHIMMER-RAVEN-REAR-ANCHOR
                 (min SHIMMER-RAVEN-CLOSE-TARGET (if (and mcx mcy) d-min (* 0.4 vd)))))
           (define raw-tx (clamp-coord (+ cur-tx (* standoff rx)) min-x max-x))
           (define raw-ty (clamp-coord (+ cur-ty (* standoff ry)) min-y max-y))
           (define-values (rtx rty)
             (push-outside-aa raw-tx raw-ty rx ry enemy-aa-pts min-x max-x min-y max-y))
           (define rv-aa-safe? : Boolean
             (not (for/or : Boolean ([ap (in-list enemy-aa-pts)])
                    (< (dist2d rvx rvy (car ap) (cdr ap)) SHIMMER-RAVEN-AA-STANDOFF))))
           (define d-rv-tgt (dist2d rvx rvy cur-tx cur-ty))
           (define rear-proj (+ (* (- rvx cur-tx) rx) (* (- rvy cur-ty) ry)))
           (define already-positioned? : Boolean
             (if screened-rear-anchor?
                 (and rv-aa-safe?
                      (>= d-rv-tgt SHIMMER-RAVEN-REAR-MIN)
                      (<= d-rv-tgt SHIMMER-RAVEN-REAR-MAX)
                      (> rear-proj 0.0)
                      (<= (dist2d rvx rvy rtx rty) 2.2))
                 (and rv-aa-safe?
                      (or (<= d-rv-tgt SHIMMER-RAVEN-CLOSE-MAX-DIST)
                          (and (pair? enemy-aa-pts)
                               (<= (dist2d rvx rvy rtx rty) 2.0)))
                      (<= (dist2d rvx rvy rtx rty) 2.0))))
           (unless already-positioned?
             (emit! (list 'move rtag rtx rty))))))

     ;; Emit Scanner Sweep from AT MOST ONE Orbital Command (highest energy >= 50),
     ;; when friendly combat units (or workers taking unseen mineral-line damage /
     ;; mineral-line breach with nearby home forces) are within 13.0 tiles and no
     ;; Raven (<= 8.0t) or completed Missile Turret (<= 9.5t) already covers the spot!
     (define friendly-combat-within-13? : Boolean
       (for/or : Boolean ([u (in-list ally-units)])
         (and (hash? u)
              (let ([ut (dyn-hash-ref u 'type 'unknown)])
                (and (not (worker-unit-sym? ut))
                     (not (sc2-non-combat-or-summon-sym? ut))
                     (not (dyn-hash-ref u 'is-hallucination #f))
                     (<= (dist2d (safe-real (dyn-hash-ref u 'x 999.0) 999.0)
                                 (safe-real (dyn-hash-ref u 'y 999.0) 999.0)
                                 tx-f ty-f)
                         SHIMMER-SCAN-FRIENDLY-RADIUS))))))
     (define mineral-line-workers-threatened? : Boolean
       (or unseen-damage-only?
           (for/or : Boolean ([wp (in-list own-worker-pts)])
             (<= (dist2d (car wp) (cdr wp) tx-f ty-f) SHIMMER-MINERAL-BREACH-RADIUS))))
     (define raven-or-turret-covering? : Boolean
       (or (for/or : Boolean ([u (in-list ally-units)])
             (and (hash? u)
                  (eq? (sc2-canonical-unit-sym (dyn-hash-ref u 'type 'unknown)) 'raven)
                  (<= (dist2d (safe-real (dyn-hash-ref u 'x 999.0) 999.0)
                              (safe-real (dyn-hash-ref u 'y 999.0) 999.0)
                              tx-f ty-f)
                      SHIMMER-RAVEN-SCAN-COVER-DIST)))
           (for/or : Boolean ([b (in-list ally-bldgs)])
             (and (hash? b)
                  (eq? (sc2-canonical-structure-sym (dyn-hash-ref b 'type 'unknown)) 'missile-turret)
                  (>= (safe-real (dyn-hash-ref b 'build-progress 1.0) 1.0)
                      SC2-BUILD-COMPLETE-PROGRESS)
                  (<= (dist2d (safe-real (dyn-hash-ref b 'x 999.0) 999.0)
                              (safe-real (dyn-hash-ref b 'y 999.0) 999.0)
                              tx-f ty-f)
                      SHIMMER-TURRET-SCAN-COVER-DIST)))))
     (when (and (or friendly-combat-within-13? mineral-line-workers-threatened?)
                (not raven-or-turret-covering?))
       (define best-oc : Any #f)
       (define best-energy : Flonum -inf.0)
       (for ([b (in-list ally-bldgs)]
             #:when (and (hash? b)
                         (eq? (dyn-hash-ref b 'type 'unknown) 'orbital-command)
                         (>= (safe-real (dyn-hash-ref b 'build-progress 1.0) 1.0)
                             SC2-BUILD-COMPLETE-PROGRESS)))
         (define en (safe-real (dyn-hash-ref b 'energy 50.0) 50.0))
         (when (and (>= en 50.0) (> en best-energy))
           (set! best-energy en)
           (set! best-oc b)))
       (when best-oc
         (emit! (list 'blind-skillshot-shimmer (dyn-hash-ref best-oc 'id 0) 'scanner-sweep tx ty))))

     (reverse actions)]))
