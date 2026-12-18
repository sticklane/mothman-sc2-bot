#lang racket/base

(require racket/flonum
         "../perception/frame-perception.rkt"
         (only-in "disruptor-micro.rkt" DISRUPTOR-NOVA-SPEED-PER-FRAME DISRUPTOR-NOVA-LIFETIME-FRAMES)
         (only-in "../sc2-game-constants.rkt" SC2-SECONDS->FRAMES
                  sc2-spell-effect-radius sc2-unit-combat-stats unit-collision-radius))

(provide projectile-hazards incoming-projectile-focus live-hazard-type live-hazard-radius disruptor-phased-fp-entry?
         GROUND-ONLY-HAZARD-SYMS AIR-ONLY-HAZARD-SYMS)

(define LIVE-HAZARD-EFFECT-SYMS
  (hasheq 'psi-storm #t 'psionic-storm #t
          'purification-nova #t 'disruptor-nova #t 'purification-nova-explosion #t
          'corrosive-bile #t 'blinding-cloud #t 'nuke-persistent #t
          'liberator-defender-zone #t 'liberator-defender-zone-setup #t
          'lurker-spines #t 'parasitic-bomb #t
          'guardian-shield #t))

(define GROUND-ONLY-HAZARD-SYMS
  (hasheq 'liberator-defender-zone #t 'liberator-defender-zone-setup #t
          'blinding-cloud #t 'purification-nova #t 'disruptor-nova #t
          'purification-nova-explosion #t 'lurker-spines #t 'baneling #t 'kd8-charge #t))

(define AIR-ONLY-HAZARD-SYMS
  (hasheq 'parasitic-bomb #t))

(define (effect-friendly-in-micro? ef)
  (or (eq? (hash-ref ef 'friendly? #f) #t)
      (let ([al (hash-ref ef 'alliance #f)])
        (or (eqv? al 1) (eqv? al 2) (eq? al 'self) (eq? al 'ally) ; physics: Alliance.Self and Alliance.Ally
            (equal? al "Self") (equal? al "Ally")))))

(define (default-hazard-effect-radius et)
  (case et
    [(liberator-defender-zone liberator-defender-zone-setup) 5.0] ; physics: 5.0t Liberator Defender Zone radius
    [(nuke-persistent) 8.0] ; physics: 8.0t Tactical Nuke blast radius
    [(parasitic-bomb) 3.0]  ; physics: 3.0t SC2 Parasitic Bomb air splash radius
    [(corrosive-bile) 1.5]  ; physics: 0.5t splash + 1.0t step buffer
    [else 2.0]))            ; physics: 2.0t Psi Storm / Blinding Cloud radius

;; Cover the visible ball and its path during the time a Marine needs to
;; clear the blast and its own radius. Never extrapolate beyond the spell
;; lifetime. A first sighting supplies no direction, even if facing is set.
(define nova-radius (sc2-spell-effect-radius 'purification-nova))
(define nova-warning (+ nova-radius 0.7)) ; physics: unit radius and steering margin
(define nova-horizon
  (SC2-SECONDS->FRAMES (/ (+ nova-warning 1.25) ; physics: same clearance as the squad dodge
                          (hash-ref (sc2-unit-combat-stats 'marine) 'speed))))

(define (nova-hazards fp #:enemy-only? [enemy-only? #f])
  (for/fold ([out '()]) ([(tag n) (in-hash (frame-perception-nova-tracks fp))]
                         #:when (or (not enemy-only?) (hash-has-key? (frame-perception-enemy-by-tag fp) tag)))
    (define vx (fp-nova-vx n))
    (define vy (fp-nova-vy n))
    (define speed (sqrt (+ (* vx vx) (* vy vy))))
    (define remaining (- DISRUPTOR-NOVA-LIFETIME-FRAMES
                         (- (frame-perception-frame fp) (fp-nova-first n))))
    (define reach (* (min speed DISRUPTOR-NOVA-SPEED-PER-FRAME) (min nova-horizon (max 0 remaining))))
    (define direction (and (> reach (unit-collision-radius 'marine))
                           (cons (/ vx speed) (/ vy speed))))
    (define steps (if direction (inexact->exact (ceiling (/ reach (* 2.0 nova-radius)))) 0))
    (for/fold ([zones out]) ([i (in-range (add1 steps))])
      (define dt (if direction (* (/ reach speed) (/ i steps)) 0.0))
      (cons (list (+ (fp-nova-x n) (* dt vx)) (+ (fp-nova-y n) (* dt vy))
                  nova-warning 'purification-nova direction tag)
            zones))))

(define (projectile-hazards fp #:enemy-only? [enemy-only? #f])
  (append (nova-hazards fp #:enemy-only? enemy-only?)
          (for/list ([e (in-list (frame-perception-enemy-grenades fp))])
            (list (fp-entry-x e) (fp-entry-y e) 2.0 'kd8-charge #f (fp-entry-tag e))))) ; physics: KD8 blast radius

;; Focus the threatened group, which can be far from its base or squad
;; centroid. Count each sample independently so the same unit along the
;; flight does not increase the score of a longer path.
(define (incoming-projectile-focus fp)
  (define (can-dodge? e)
    (and (fp-entry-ready-ally? e)
         (or (fp-entry-true-worker? e)
             (and (fp-entry-combat? e) (not (disruptor-phased-fp-entry? e))
                  (positive? (hash-ref (sc2-unit-combat-stats (fp-entry-sym e)) 'speed))))))
  (for/fold ([best #f] [most 0] #:result best)
            ([hz (in-list (projectile-hazards fp #:enemy-only? #t))])
    (define x (car hz))
    (define y (cadr hz))
    (define count
      (fp-grid-count-within (frame-perception-ally-ground-grid fp) x y
                            (+ (caddr hz) 1.25) ; physics: squad and worker dodge clearance
                            #:include-bldgs? #f #:pred can-dodge?))
    (if (> count most) (values (cons x y) count) (values best most))))

(define (live-hazard-type ef)
  (define raw (hash-ref ef 'type (hash-ref ef 'name 'none)))
  (define kind
    (if (and (eq? raw 'none) (eqv? (hash-ref ef 'effect-id (hash-ref ef 'id 0)) 7)) ; sc2-constant: NukePersistent
        'nuke-persistent
        raw))
  (and (hash-ref LIVE-HAZARD-EFFECT-SYMS kind #f)
       (not (eq? kind 'guardian-shield))
       (not (and (effect-friendly-in-micro? ef)
                 (memq kind '(blinding-cloud liberator-defender-zone liberator-defender-zone-setup
                              parasitic-bomb lurker-spines))))
       kind))

(define (live-hazard-radius ef kind)
  (define r (hash-ref ef 'radius #f))
  (flmax 1.2 ; physics: minimum dodge radius
         (if (and (rational? r) (positive? r)) (exact->inexact r)
             (default-hazard-effect-radius kind))))
