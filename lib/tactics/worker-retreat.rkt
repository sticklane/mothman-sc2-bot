#lang racket/base

(require racket/promise
         racket/list
         racket/set
         "../perception/frame-perception.rkt"
         "../perception/worker-route.rkt"
         "../sc2-game-constants.rkt"
         racket/math
         "mineral-line-defense.rkt")

(provide visible-return-patches worker-surround-orders)

(define (distance x y a b)
  (sqrt (+ (sqr (- x a)) (sqr (- y b)))))

;; A wounded defender and a released miner share the same target restrictions.
;; Scan only if either actually needs a patch on this frame.
(define (visible-return-patches patches legal? nukes effects mines cam-x cam-y in-viewport?)
  (delay
    (for/list ([mp (in-list patches)]
               #:when (and (exact-positive-integer? (hash-ref mp 'id #f))
                           (real? (hash-ref mp 'x #f)) (real? (hash-ref mp 'y #f)))
               #:do [(define x (exact->inexact (hash-ref mp 'x)))
                     (define y (exact->inexact (hash-ref mp 'y)))
                     (define minerals (or (hash-ref mp 'mineral-contents #f)
                                          (hash-ref mp 'minerals 1500)))] ; physics: full mineral patch
               #:when (and (in-viewport? cam-x cam-y x y 23.5 16.5) ; physics: inside target viewport
                           (real? minerals) (legal? x y minerals)
                           (not (mineral-patch-in-hostile-effect-zone? x y effects))
                           (not (for/or ([n (in-list nukes)])
                                  (<= (distance x y (car n) (cdr n)) 13.0))) ; physics: nuke keep-out
                           (not (for/or ([m (in-list mines)])
                                  (<= (distance x y (car m) (cdr m)) 8.5))))) ; physics: mine quarantine
      mp)))

;; The mineral order lets a wounded group move through a worker surround.
;; Keep the planned direction and the original MOVE if no clear patch fits.
(define (escape-patch fp order patches bx by)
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
                         (not (worker-route-exposed?
                               fp (hash-ref w 'x) (hash-ref w 'y)
                               (hash-ref mp 'x) (hash-ref mp 'y)
                               #:include-workers? include-workers?))))
      mp))
  (and (pair? workers) (= (length workers) (length tags))
       (let ([ranked (sort candidates < #:key score #:cache-keys? #t)])
         (or (first-clear ranked #t) (first-clear ranked #f)))))

(define (worker-surround-orders result fp worker-melee? patches bx by)
  (define orders (worker-rush-surround-result-intents result))
  (define injured (worker-rush-surround-result-injured-pull-wset result))
  (if (or (not worker-melee?) (null? orders) (set-empty? injured))
      orders
      (for/list ([order (in-list orders)])
        (define mp
          (and (= (mld-intent-spec-ability-id order) 16) ; physics: MOVE
               (for/and ([tag (in-list (mld-intent-spec-unit-tags order))])
                 (set-member? injured tag))
               (escape-patch fp order patches bx by)))
        (if mp
            (struct-copy mld-intent-spec order
                         [ability-id 3666] [target-kind 'unit] ; physics: HARVEST_GATHER
                         [target-unit-tag (hash-ref mp 'id)]
                         [target-x (exact->inexact (hash-ref mp 'x))]
                         [target-y (exact->inexact (hash-ref mp 'y))])
            order))))
