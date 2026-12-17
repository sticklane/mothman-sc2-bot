#lang racket/base

(require racket/math
         "../perception/frame-perception.rkt"
         (only-in "../sc2-pathing.rkt" grid-cell-positive?)
         "retreat-route.rkt")

(provide battery-rally battery-line-outnumbered? ready-battery?)

(define (ready-battery? u)
  (and (hash-ref u 'powered? (hash-ref u 'is-powered #t))
       (positive? (hash-ref u 'energy 0.0))))

;; Pick the same ground for viewport and minimap orders. Keep the
;; landing clear of structures even when the pathing grid is static.
(define (landing fp bx by nx ny)
  (define walk (frame-perception-pathing-ref fp))
  (define grid (frame-perception-ally-all-grid fp))
  (define (blocked? e d2)
    (and (fp-entry-bldg? e) (not (fp-entry-air? e))
         (< d2 (sqr (if (memq (fp-entry-sym e) '(shield-battery photon-cannon pylon))
                        2.0 3.5))))) ; physics: building footprint plus room for a defender
  (define snap-x (quantize-minimap bx))
  (define snap-y (quantize-minimap by))
  (for*/fold ([best #f] [score +inf.0] #:result best)
             ([i (in-range -1 2)] [j (in-range -1 2)]) ; geometry: adjacent minimap cells
    (define x (+ snap-x (* i OFFSCREEN-MINIMAP-GRID-TILES)))
    (define y (+ snap-y (* j OFFSCREEN-MINIMAP-GRID-TILES)))
    (define d (+ (sqr (- x nx)) (sqr (- y ny))))
    (if (and (< d score)
             (<= (+ (sqr (- x bx)) (sqr (- y by))) (sqr 5.0)) ; physics: inside battery range with room to spread
             (or (not walk) (grid-cell-positive? (walk (exact-floor x) (exact-floor y))))
             (not (fp-grid-ormap-within grid x y 3.5 blocked?)) ; physics: largest clearance above
             (not (fp-active-enemy-combat-within? fp x y 14.0))) ; physics: rear muster clearance
        (values (cons x y) d)
        (values best score))))

;; Only keep a slow core already defending this line here. Count its
;; actual screen against the incoming wave, even if the squad also owns
;; reinforcements out of contact. Release for close fire or another raid.
(define (battery-rally fp natural ents)
  (define nx (car natural))
  (define ny (cdr natural))
  (define ag (frame-perception-ally-all-grid fp))
  (and (pair? (frame-perception-ally-static-def fp))
       (for/or ([e (in-list ents)])
         (and (memq (fp-entry-sym e) '(immortal colossus))
              (<= (+ (sqr (- (fp-entry-x e) nx)) (sqr (- (fp-entry-y e) ny)))
                  (sqr 18.0)))) ; physics: defender within one natural approach
       (fp-grid-ormap-within ag nx ny 1.0 ; physics: match the completed natural center
         (lambda (e _d2) (and (eq? (fp-entry-sym e) 'nexus) (fp-entry-ready-ally? e))))
       (not (for/or ([th (in-list (frame-perception-ally-completed-ths fp))])
              (fp-active-enemy-combat-within? fp (hash-ref th 'x) (hash-ref th 'y) 12.0))) ; physics: mineral line breach
       (for/fold ([best #f] [dist +inf.0] #:result best)
                 ([b (in-list (fp-grid-query-radius ag nx ny 10.0))] ; physics: battery at this mineral line
                  #:when (and (eq? (fp-entry-sym b) 'shield-battery)
                              (fp-entry-ready-ally? b)
                              (ready-battery? (fp-entry-unit b))))
         (define x (fp-entry-x b))
         (define y (fp-entry-y b))
         (define d (+ (sqr (- x nx)) (sqr (- y ny))))
         (define pt (and (< d dist)
                         (not (fp-active-enemy-combat-within? fp x y 10.0)) ; physics: contact at battery line
                         (landing fp x y nx ny)))
         (if pt (values pt d) (values best dist)))))

(define (battery-line-outnumbered? fp natural)
  (define nx (car natural))
  (define ny (cdr natural))
  (define wave (fp-combat-supply-within fp nx ny 30.0 #t)) ; physics: wave approaching the natural
  (and (>= wave 6.0) ; governor-param: ignore scouts and light harassment
       (> wave (fp-combat-supply-within fp nx ny 14.0 #f)))) ; physics: defenders in immediate support
