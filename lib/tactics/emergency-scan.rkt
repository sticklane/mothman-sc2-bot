#lang racket/base

(require (only-in "../sc2-common.rkt" unit-type-sym)
         "../perception/frame-perception.rkt"
         "../sc2-game-constants.rkt")

(provide emergency-scan? spine-scan-point record-reveal-scan!)

;; A burrowed Lurker can be absent from the unit list while its attack
;; remains visible. A spine is an impact location, not a known unit position.
(define (spine? e)
  (and (hash? e)
       (or (eqv? (hash-ref e 'effect-id #f) 12) ; sc2-constant: Lurker Spines
           (eq? (hash-ref e 'type #f) 'lurker-spines))
       (not (hash-ref e 'friendly? #f))
       (memq (hash-ref e 'alliance 4) '(4 enemy)) ; sc2-constant: Alliance.Enemy
       (rational? (hash-ref e 'x #f))
       (rational? (hash-ref e 'y #f))))

(define (hostile-spine-at? effects tx ty)
  (for/or ([e (in-list effects)])
    (and (spine? e) (= tx (hash-ref e 'x)) (= ty (hash-ref e 'y)))))

(define (near? x y tx ty radius)
  (and (rational? tx) (rational? ty)
       (<= (+ (* (- x tx) (- x tx)) (* (- y ty) (- y ty))) (* radius radius))))

(define (already-covered? fp effects x y)
  (or (fp-grid-ormap-within
       (frame-perception-ally-all-grid fp) x y 10.5 ; physics: detector sight minus edge margin
       (lambda (a _)
         (and (memq (fp-entry-sym a) '(missile-turret raven))
              (>= (hash-ref (fp-entry-unit a) 'build-progress 1.0) 1.0))))
      (fp-grid-ormap-within
       (frame-perception-enemy-ground-grid fp) x y 10.0 ; physics: Lurker weapon range
       (lambda (a _)
         (and (memq (fp-entry-sym a) '(lurker lurker-mp lurker-burrowed lurker-mp-burrowed))
              (let ([u (fp-entry-unit a)])
                (or (eq? (hash-ref u 'detected? #f) #t)
                    (eqv? (hash-ref u 'cloak 0) 2)))))) ; sc2-constant: CloakedDetected
      (for/or ([e (in-list effects)])
        (and (hash? e)
             (or (eqv? (hash-ref e 'effect-id #f) 6) ; sc2-constant: Scanner Sweep
                 (eq? (hash-ref e 'type #f) 'scanner-sweep))
             (or (hash-ref e 'friendly? #f) (memq (hash-ref e 'alliance #f) '(1 2 self ally)))
             (near? x y (hash-ref e 'x #f) (hash-ref e 'y #f) 12.5))))) ; physics: scan radius minus edge margin

(define (spine-scan-point fp effects frame state)
  (for/or ([e (in-list effects)] #:when (spine? e))
    (define x (exact->inexact (hash-ref e 'x)))
    (define y (exact->inexact (hash-ref e 'y)))
    (and (not (for/or ([scan (in-list (hash-ref state 'recent-reveal-scans '()))])
                (and (active-scan? frame scan)
                     (near? x y (cadr scan) (caddr scan) 12.5)))) ; physics: one scan covers neighboring spines
         (fp-grid-ormap-within
          (frame-perception-ally-ground-grid fp) x y 13.0 ; physics: siege tank range
          (lambda (a _)
            (and (fp-entry-combat? a)
                 (not (fp-entry-hallucination? a))
                 (hash-has-key? SC2-UNIT-COMBAT-STATS-TABLE (fp-entry-sym a))
                 (sc2-unit-can-attack-ground? (fp-entry-sym a))))
          #:include-bldgs? #f)
         (not (already-covered? fp effects x y))
         (cons x y))))

(define (active-scan? frame scan)
  (<= 0 (- frame (car scan)) 224)) ; physics: 10 seconds of detection

;; Count scans that made it through the action governor. A dropped request
;; must not mask the next impact, and scans on other fronts stay independent.
(define (record-reveal-scan! state frame x y)
  (hash-update! state 'recent-reveal-scans
                (lambda (old)
                  (cons (list frame x y)
                        (filter (lambda (scan) (active-scan? frame scan)) old)))
                '()))

(define (emergency-scan? fp effects nuke-alert? nuke-points tx ty)
  (or (hostile-spine-at? effects tx ty)
      (and nuke-alert? (pair? nuke-points))
      (for/or ([np (in-list nuke-points)])
        (near? tx ty (car np) (cdr np) 16.0)) ; physics: Ghost approach envelope
      (for/or ([u (in-list (frame-perception-enemy-cloaked-or-burrowed fp))] #:when (hash? u))
        (define x (hash-ref u 'x #f))
        (define y (hash-ref u 'y #f))
        (and (not (memq (unit-type-sym u) '(creep-tumor creep-tumor-burrowed creep-tumor-queen larva)))
             (or (eqv? (hash-ref u 'cloak 0) 1)
                 (for/or ([flag '(cloaked? burrowed burrowed? is-burrowed)])
                   (eq? (hash-ref u flag #f) #t)))
             (not (eq? (hash-ref u 'detected? #f) #t))
             (near? tx ty x y 14.0) ; physics: existing scan reveal envelope
             (not (for/or ([d (in-list (frame-perception-ally-detectors fp))] #:when (hash? d))
                    (near? x y (hash-ref d 'x #f) (hash-ref d 'y #f) 10.5))))))) ; physics: detector sight minus edge margin
