#lang racket/base

(require "../perception/frame-perception.rkt"
         (only-in "../sc2-common.rkt" dist2d)
         (only-in "../sc2-geometry.rkt" point-to-segment-dist)
         (only-in "../sc2-game-constants.rkt"
                  SC2-SECONDS->FRAMES SC2-SIEGE-TANK-SIEGE-RANGE
                  sc2-unit-can-attack-ground?))

(provide (struct-out hall-flight) select-hall-flight clear-hall-flight?
         confirm-hall-landing! hall-landing-status!)

(struct hall-flight (tag x y pad urgent?) #:transparent)

;; One entry per flying hall in the game's existing landing reservations.
;; An order waiting for its camera visit must keep bidding, even if the hall
;; is still flying toward a previously selected, now unsafe destination.
(struct approach (frame distance) #:transparent)

(define (confirm-hall-landing! reservations tag frame)
  (hash-ref! reservations (cons 'hall-approach tag) (lambda () (approach frame +inf.0))))

(define (hall-landing-status! reservations tag frame x y pad idle?)
  (define key (cons 'hall-approach tag))
  (define prior (hash-ref reservations key #f))
  (cond
    [(not prior) 'pending]
    [else
     (define remaining (dist2d x y (car pad) (cdr pad)))
     (define elapsed (- frame (approach-frame prior)))
     (cond
       [(or (negative? elapsed)
            (<= remaining (- (approach-distance prior) 1.0))) ; physics: one tile of forward travel
        (hash-set! reservations key (approach frame remaining))
        'approaching]
       [(> elapsed (SC2-SECONDS->FRAMES
                    (if idle? 2.2 7.2))) ; physics: allow for turn, flight and touchdown
        'stalled]
       [else 'approaching])]))

(define (airborne? b)
  (or (hash-ref b 'flying? #f) (hash-ref b 'is-flying #f)
      (memq (hash-ref b 'type #f) '(command-center-flying orbital-command-flying))))

;; Keep the flight clear of known anti-air between the two pads as well.
(define (clear-hall-flight? fp hall tx ty)
  (define x (hash-ref hall 'x))
  (define y (hash-ref hall 'y))
  (define clearance 16.0) ; physics: Tempest air range plus the flying hall radius
  (not (fp-grid-ormap-within
        (frame-perception-enemy-all-grid fp)
        (* 0.5 (+ x tx)) (* 0.5 (+ y ty))
        (+ clearance (* 0.5 (dist2d x y tx ty)))
        (lambda (e _)
          (and (fp-entry-anti-air? e)
               (not (fp-entry-hallucination? e))
               (let* ([px (fp-entry-x e)] [py (fp-entry-y e)]
                      [closest (point-to-segment-dist px py x y tx ty)])
                 ;; A flying hall overtaken by anti-air can still move away.
                 (and (<= closest clearance)
                      (or (not (airborne? hall))
                          (< closest (dist2d x y px py))))))))))

;; A damaged hall alone is no reason to leave. Require a recent hit on an
;; evacuated line, with the attacker still present and another base ready.
(define (under-fire? fp b x y last-hit)
  (define hit (hash-ref last-hit (hash-ref b 'id) #f))
  (and hit
       (<= 0 (- (frame-perception-frame fp) hit)
           (SC2-SECONDS->FRAMES 3.0)) ; physics: one sieged Tank firing cycle
       (equal? (hash-ref b 'assigned-harvesters #f) 0)
       (< 0.0 (fp-unit-total-hp b)
          (* 0.65 (fp-unit-max-total-hp b))) ; pro-data: 5211044 and 5207731 lost evacuated halls below 975 HP
       (fp-grid-ormap-within
        (frame-perception-enemy-all-grid fp) x y
        (+ SC2-SIEGE-TANK-SIEGE-RANGE 2.5) ; physics: include the hall footprint
        (lambda (e _)
          (and (fp-entry-combat? e) (not (fp-entry-hallucination? e))
               (sc2-unit-can-attack-ground? (fp-entry-sym e))))
        #:include-bldgs? #f)
       (not (fp-enemy-aa-within? fp x y 18.0)))) ; physics: landing exclusion perimeter

(define (gas-remaining? fp x y geysers depleted?)
  (define grid (frame-perception-ally-all-grid fp))
  (define (has-gas? g)
    (define gas (or (hash-ref g 'vespene-contents #f) (hash-ref g 'vespene #f)))
    (or (not (real? gas)) (positive? gas)))
  (define (refinery? e)
    (and (fp-entry-bldg? e) (memq (fp-entry-sym e) '(refinery refinery-rich))))
  (or (fp-grid-ormap-within
       grid x y 11.0 ; physics: base geyser ring
       (lambda (e _)
         (and (refinery? e) (not (depleted? (fp-entry-unit e))) (has-gas? (fp-entry-unit e)))))
      (for/or ([g (in-list geysers)] #:when (hash? g))
        (define gx (hash-ref g 'x #f))
        (define gy (hash-ref g 'y #f))
        (and (real? gx) (real? gy) (<= (dist2d x y gx gy) 11.0)
             (has-gas? g)
             (not (fp-grid-ormap-within grid gx gy 2.5 ; physics: Refinery footprint
                                        (lambda (e _) (refinery? e))))))))

;; Give rescue priority over routine depletion. Keep the same producer and
;; destination reservations for both, including the one-flight limit.
(define (select-hall-flight fp last-hit available? admissible? pad-for
                            minerals-at geysers depleted?)
  (define halls (frame-perception-ally-ths fp))
  (define ready (frame-perception-ally-completed-ths fp))
  (define (pick urgent?)
    (for/or ([b (in-list ready)]
             #:when (and (memq (hash-ref b 'type #f) '(command-center orbital-command))
                         (not (hash-ref b 'in-transit? #f))
                         (exact-positive-integer? (hash-ref b 'id #f))
                         (available? b)))
      (define x (hash-ref b 'x #f))
      (define y (hash-ref b 'y #f))
      (and (real? x) (real? y)
           (if urgent?
               (under-fire? fp b x y last-hit)
               (and (admissible? b)
                    (<= (minerals-at x y) 50) ; physics: at most one SCV of minerals
                    (not (gas-remaining? fp x y geysers depleted?))))
           (let* ([tag (hash-ref b 'id)]
                  [pad (pad-for tag)])
             (and pad (hall-flight tag (exact->inexact x) (exact->inexact y) pad urgent?))))))
  (and (not (ormap airborne? halls))
       (or (and (>= (length ready) 2) (pick #t))
           (and (>= (frame-perception-frame fp)
                    (SC2-SECONDS->FRAMES 600.0)) ; pro-data: late-game depletion window
                (or (>= (length halls) 3)
                    (and (pair? ready) (not (fp-enemy-near-th-26? fp))
                         (for/and ([b (in-list halls)])
                           (zero? (minerals-at (hash-ref b 'x) (hash-ref b 'y))))))
                (pick #f)))))
