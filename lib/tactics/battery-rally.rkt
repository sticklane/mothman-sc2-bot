#lang racket/base

(require racket/math
         "../perception/frame-perception.rkt"
         "rally-point.rkt"
         (only-in "retreat-route.rkt" clear-kite-step? covered-kite-waypoint))

(provide finishing-battery-step? battery-kite-waypoint battery-rally battery-line-outnumbered? ready-battery?)

(define (ready-battery? u)
  (and (hash-ref u 'powered? (hash-ref u 'is-powered #t))
       (positive? (hash-ref u 'energy 0.0))))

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
                         (rally-point fp x y nx ny)))
         (if pt (values pt d) (values best dist)))))

(define (battery-line-outnumbered? fp natural)
  (define nx (car natural))
  (define ny (cdr natural))
  (define wave (fp-combat-supply-within fp nx ny 30.0 #t)) ; physics: wave approaching the natural
  (and (>= wave 6.0) ; governor-param: ignore scouts and light harassment
       (> wave (fp-combat-supply-within fp nx ny 14.0 #f)))) ; physics: defenders in immediate support

;; A muster point needs clear ground. During contact only steer a
;; cooldown step, keeping the squad free to fire on the next beat.
(define (battery-kite-waypoint fp entries x y tx ty stride #:from-hold? [from-hold? #f])
  (and (pair? (frame-perception-ally-static-def fp))
       (let ()
         (define-values (battery dist)
           (for/fold ([best #f] [dist +inf.0])
                     ([b (in-list (fp-grid-query-radius (frame-perception-ally-all-grid fp) x y 18.0))] ; physics: one base approach
                      #:when (and (eq? (fp-entry-sym b) 'shield-battery)
                                  (fp-entry-ready-ally? b)
                                  (ready-battery? (fp-entry-unit b))))
             (define d (+ (sqr (- x (fp-entry-x b))) (sqr (- y (fp-entry-y b)))))
             (if (< d dist) (values b d) (values best dist))))
         ;; When the usual order is to stand and shoot, only step for
         ;; nearby support. A normal kite can still bend toward a distant one.
         (and battery
              (if from-hold?
                  (< (sqr 6.0) dist (sqr (+ 6.0 stride stride))) ; physics: two reload strides outside recharge range
                  (> dist (sqr 5.0))) ; physics: leave room inside recharge range
              (covered-kite-waypoint fp entries x y tx ty stride
                                     (fp-entry-x battery) (fp-entry-y battery)
                                     #:from-hold? from-hold?)))))

;; Keep an observed short Move into live beam range through the reload.
;; A new threat across the path or a lost Battery releases the order.
(define (finishing-battery-step? fp u stride)
  (define tx (hash-ref u 'order-target-x #f))
  (define ty (hash-ref u 'order-target-y #f))
  (and (eqv? (hash-ref u 'order-ability-id 0) 16)
       (real? tx) (real? ty)
       (let* ([x (hash-ref u 'x)] [y (hash-ref u 'y)]
              [dx (- tx x)] [dy (- ty y)])
         (and (< 0 (+ (sqr dx) (sqr dy)) (sqr stride))
              (fp-grid-ormap-within (frame-perception-ally-all-grid fp) tx ty
                (+ 6.0 (hash-ref u 'radius 0.0)) ; physics: beam reaches the near edge of the guard
                (lambda (e d2)
                  (and (eq? (fp-entry-sym e) 'shield-battery)
                       (fp-entry-ready-ally? e) (ready-battery? (fp-entry-unit e))
                       (< d2 (+ (sqr (- x (fp-entry-x e))) (sqr (- y (fp-entry-y e))))))))
              (clear-kite-step? fp x y dx dy stride)))))
