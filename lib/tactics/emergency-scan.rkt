#lang racket/base

(require (only-in racket/math exact-floor)
         (only-in "../sc2-common.rkt" unit-type-sym)
         "../perception/frame-perception.rkt"
         "../sc2-game-constants.rkt")

(provide siege-sight-points emergency-scan? spine-scan-point record-reveal-scan!)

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
                (fp-explicitly-detected? u)))))
      (for/or ([e (in-list effects)])
        (and (eq? (fp-scan-side e) 'ally)
             (near? x y (hash-ref e 'x) (hash-ref e 'y)
                    (max 0.0 (- (fp-scan-radius e) 0.5))))))) ; physics: half-tile edge margin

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

;; A ground unit may still be listed as visible after its tile goes foggy.
;; Let a closer ground force establish sight while it is still in front.
(define (screen-ahead? fp x y ex ey)
  (fp-grid-ormap-within
   (frame-perception-ally-ground-grid fp) ex ey
   (sqrt (+ (* (- ex x) (- ex x)) (* (- ey y) (- ey y))))
   (lambda (ally _)
     (and (fp-entry-combat? ally) (fp-entry-ready-ally? ally)
          (not (eq? (fp-entry-sym ally) 'siege-tank-sieged))))
   #:include-bldgs? #f))

(define (blocked-shot fp vis gun)
  (define z (fp-unit-ground-z gun))
  (define x (hash-ref gun 'x #f))
  (define y (hash-ref gun 'y #f))
  (and z (rational? x) (rational? y)
       (not (or (hash-ref gun 'hallucination? #f) (hash-ref gun 'is-hallucination #f)
                (hash-ref gun 'hallucination #f)))
       (let/ec clear-shot
         (define enemies (frame-perception-enemy-ground-grid fp))
         (for/fold ([point #f])
                   ([e (in-list (fp-grid-query-radius enemies x y 13.0))] ; physics: sieged weapon range
                    #:when (and (fp-entry-combat? e) (not (fp-entry-hallucination? e))))
           (define u (fp-entry-unit e))
           (define ex (fp-entry-x e))
           (define ey (fp-entry-y e))
           (define ez (fp-unit-ground-z u))
           (define tile (vis (exact-floor ex) (exact-floor ey)))
           (cond
             [(or (not (eqv? (hash-ref u 'display-type #f) 1)) ; sc2-constant: Visible
                  (near? x y ex ey 2.0)) point] ; physics: minimum siege range
             [(eqv? tile 2) (clear-shot #f)] ; sc2-constant: visible tile
             [(and (not point) (eqv? tile 1) ez (>= (- ez z) 1.5) ; physics: fogged elevated surface
                   (not (screen-ahead? fp x y ex ey)))
              (cons ex ey)]
             [else point])))))

;; Keep separate fronts available to the existing camera and scan selector.
(define (siege-sight-points fp)
  (define vis (frame-perception-visibility-ref fp))
  (if (and vis (positive? (fp-ally-count fp 'siege-tank-sieged)))
      (for/fold ([points '()] #:result (reverse points))
                ([gun (in-list (frame-perception-ally-combat-units fp))]
                 #:when (eq? (unit-type-sym gun) 'siege-tank-sieged))
        (define pt (blocked-shot fp vis gun))
        (if (and pt (not (member pt points))) (cons pt points) points))
      '()))
