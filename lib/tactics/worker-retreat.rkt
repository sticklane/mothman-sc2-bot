#lang racket/base

(require racket/promise
         racket/list
         racket/set
         "../perception/frame-perception.rkt"
         "../perception/worker-route.rkt"
         "../sc2-game-constants.rkt"
         racket/math
         "mineral-line-defense.rkt")

(provide onscreen-patches return-patch-options released-worker-orders visible-return-patches worker-surround-orders)

(define (distance x y a b)
  (sqrt (+ (sqr (- x a)) (sqr (- y b)))))

;; A wounded defender and a released miner share the same target restrictions.
;; Scan only if either actually needs a patch on this frame.
(define (return-patch-options patches legal? nukes effects mines)
  (delay
    (for/list ([mp (in-list patches)]
               #:when (and (exact-positive-integer? (hash-ref mp 'id #f))
                           (real? (hash-ref mp 'x #f)) (real? (hash-ref mp 'y #f)))
               #:do [(define x (exact->inexact (hash-ref mp 'x)))
                     (define y (exact->inexact (hash-ref mp 'y)))
                     (define minerals (or (hash-ref mp 'mineral-contents #f)
                                          (hash-ref mp 'minerals 1500)))] ; physics: full mineral patch
               #:when (and (real? minerals) (legal? x y minerals)
                           (not (mineral-patch-in-hostile-effect-zone? x y effects))
                           (not (for/or ([n (in-list nukes)])
                                  (<= (distance x y (car n) (cdr n)) 13.0))) ; physics: nuke keep-out
                           (not (for/or ([m (in-list mines)])
                                  (<= (distance x y (car m) (cdr m)) 8.5))))) ; physics: mine quarantine
      mp)))

(define (visible? mp cam-x cam-y in-view?)
  (in-view? cam-x cam-y (hash-ref mp 'x) (hash-ref mp 'y)
            23.5 16.5)) ; physics: inside target viewport

(define (visible-return-patches patches legal? nukes effects mines cam-x cam-y in-view?)
  (define options (return-patch-options patches legal? nukes effects mines))
  (onscreen-patches options cam-x cam-y in-view?))

(define (onscreen-patches options cam-x cam-y in-view?)
  (delay (filter (lambda (mp) (visible? mp cam-x cam-y in-view?)) (force options))))

;; The same defense group can span two bases. In replay df22d673 the
;; camera was at the natural when ten Drones were sent there to mine.
;; Resume locally and leave transfers to saturation. Hidden patches
;; can guide a camera request but cannot receive an order.
(define (released-worker-orders fp tags selectable halls patches base-id cam-x cam-y in-view?
                                #:our-ground-bfs [terrain #f])
  (define exposed? (make-worker-route-check fp terrain))
  (define (worker tag) (fp-ally-unit-by-tag fp tag))
  (define (dist u x y) (distance (hash-ref u 'x) (hash-ref u 'y) x y))
  (define (closest u)
    (and (pair? halls)
         (argmin (lambda (h) (dist u (car h) (cdr h))) halls)))
  (define (home tag) (closest (worker tag)))
  (define options (make-hash))
  (for ([mp (in-list patches)])
    (hash-update! options (closest mp) (lambda (xs) (cons mp xs)) '()))
  (define focus #f)
  (define orders '())
  (define ready (list->seteqv selectable))
  (for ([group (in-list (group-by home tags))])
    (define lead (worker (car group)))
    (define hall (home (car group)))
    (define local
      (sort (reverse (hash-ref options hall '())) <
            #:key (lambda (mp) (dist lead (hash-ref mp 'x) (hash-ref mp 'y)))
            #:cache-keys? #t))
    (define seen (filter (lambda (mp) (visible? mp cam-x cam-y in-view?)) local))
    (define selected (filter (lambda (tag) (set-member? ready tag)) group))
    (define (clear? tag mp)
      (define w (worker tag))
      (define x (hash-ref mp 'x))
      (define y (hash-ref mp 'y))
      ;; A defender can mineral walk without a grounded hall. Check the
      ;; approach in every case. Only a working line has a return leg.
      (define (safe-return?)
        (define dx (- x (car hall)))
        (define dy (- y (cdr hall)))
        (define span (max (abs dx) (abs dy)))
        (define edge 2.5) ; physics: half the five-tile town hall footprint
        (or (<= span edge)
            (not (exposed? x y (+ (car hall) (* dx (/ edge span)))
                               (+ (cdr hall) (* dy (/ edge span)))
                           #:threat? (make-worker-volley-check w)))))
      (and (not (exposed? (hash-ref w 'x) (hash-ref w 'y) x y))
           (or (not hall)
               (not (eqv? (hash-ref w 'order-ability-id #f) 16)) ; physics: MOVE
               (safe-return?))))
    (define (request-view! tag)
      (define w (worker tag))
      (define wx (hash-ref w 'x))
      (define wy (hash-ref w 'y))
      (set! focus
            (for/first ([mp (in-list local)]
                        #:do [(define cx (* 0.5 (+ wx (hash-ref mp 'x))))
                              (define cy (* 0.5 (+ wy (hash-ref mp 'y))))]
                        #:when (and (in-view? cx cy wx wy 22.0 14.0) ; physics: inset camera
                                    (not (and (set-member? ready tag)
                                              (visible? mp cam-x cam-y in-view?)))
                                    (clear? tag mp)))
              (cons cx cy))))
    (when (and hall (not focus) (null? selected)) (request-view! (car group)))
    ;; An exposed route for one defender must not hold up the whole batch.
    (let loop ([rest selected] [choices seen])
      (when (pair? rest)
        (define-values (batch more) (split-at rest (min 4 (length rest)))) ; governor-param: four workers per click
        (define (destination tag)
          ;; Check the approach even at the last remaining hall.
          (for/first ([mp (in-list choices)] #:when (clear? tag mp)) mp))
        (define assignments (for/list ([tag (in-list batch)]) (cons tag (destination tag))))
        (for ([subset (in-list (group-by cdr assignments))])
          (define mp (cdar subset))
          (cond
            [mp
             (define x (exact->inexact (hash-ref mp 'x)))
             (define y (exact->inexact (hash-ref mp 'y)))
             (set! orders
                   (cons (mld-intent-spec 'macro-ability 1 (base-id x y) (map car subset)
                                          3666 'unit x y (hash-ref mp 'id)) ; physics: HARVEST_GATHER
                         orders))]
            [(and hall (not focus)) (request-view! (caar subset))]))
        (loop more (if (pair? choices) (append (cdr choices) (list (car choices))) '())))))
  (values orders focus))

;; The mineral order lets a wounded group move through a worker surround.
;; Keep the planned direction and the original MOVE if no clear patch fits.
(define (escape-patch fp order patches bx by exposed?)
  (define tags (mld-intent-spec-unit-tags order))
  (define workers (filter-map (lambda (id) (fp-ally-unit-by-tag fp id)) tags))
  (define tx (mld-intent-spec-target-x order))
  (define ty (mld-intent-spec-target-y order))
  (define grid (frame-perception-enemy-ground-grid fp))
  (define (score mp)
    (distance (hash-ref mp 'x) (hash-ref mp 'y) tx ty))
  (define candidates
    (for/list ([mp (in-list (force patches))]
               #:do [(define x (hash-ref mp 'x))
                     (define y (hash-ref mp 'y))]
               #:when (and (<= (distance x y bx by) SC2-BASE-RESOURCE-RADIUS)
                           (not (fp-grid-nearest grid x y 2.25 ; physics: three worker diameters
                                                 #:include-bldgs? #f #:pred fp-entry-true-worker?))
                           (for/and ([w (in-list workers)])
                             (define wx (hash-ref w 'x))
                             (define wy (hash-ref w 'y))
                             (positive? (+ (* (- tx wx) (- x wx))
                                           (* (- ty wy) (- y wy)))))))
      mp))
  ;; Mineral walking bypasses collisions but still allows melee hits.
  ;; Prefer a clear lane for the whole group. If surrounded, allow passage
  ;; through workers while still rejecting combat units and static defense.
  (define (first-clear ranked include-workers?)
    (for/first ([mp (in-list ranked)]
                #:when (for/and ([w (in-list workers)])
                         (not (exposed?
                               (hash-ref w 'x) (hash-ref w 'y)
                               (hash-ref mp 'x) (hash-ref mp 'y)
                               #:include-workers? include-workers?))))
      mp))
  (and (pair? workers) (= (length workers) (length tags))
       (let ([ranked (sort candidates < #:key score #:cache-keys? #t)])
         (or (first-clear ranked #t) (first-clear ranked #f)))))

(define (worker-surround-orders result fp worker-melee? patches bx by #:our-ground-bfs [terrain #f])
  (define exposed? (make-worker-route-check fp terrain))
  (define orders (worker-rush-surround-result-intents result))
  (define injured (worker-rush-surround-result-injured-pull-wset result))
  (if (or (not worker-melee?) (null? orders) (set-empty? injured))
      orders
      (for/list ([order (in-list orders)])
        (define mp
          (and (= (mld-intent-spec-ability-id order) 16) ; physics: MOVE
               (for/and ([tag (in-list (mld-intent-spec-unit-tags order))])
                 (set-member? injured tag))
               (escape-patch fp order patches bx by exposed?)))
        (if mp
            (struct-copy mld-intent-spec order
                         [ability-id 3666] [target-kind 'unit] ; physics: HARVEST_GATHER
                         [target-unit-tag (hash-ref mp 'id)]
                         [target-x (exact->inexact (hash-ref mp 'x))]
                         [target-y (exact->inexact (hash-ref mp 'y))])
            order))))
