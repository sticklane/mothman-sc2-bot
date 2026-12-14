#lang racket/base

(require "../../builds/schema.rkt"
         (only-in "../sc2-placement.rkt" compute-off-path-proxy-candidates sc2-ground-bfs-dist-at))

(provide proxy-staging-site proxy-dispatch-due? record-proxy-builder! (struct-out proxy-move))

;; Walking does not reserve minerals or count as starting a structure.
;; Only an admitted command can claim a worker across frames.
(struct proxy-move (worker point) #:transparent)

;; Choose once, before sending the first worker. Keep placement and movement
;; on the same side of the map, away from the opponent's scouting route.
(define (proxy-staging-site kind buildings obs home natural enemy enemy-natural)
  (define grids (hash-ref obs 'map-grids #f))
  (define bfs (hash-ref obs 'our-ground-bfs #f))
  (define pads (hash-ref obs 'expansion-candidates (hash-ref obs 'expansion-pads '())))
  (and (eq? kind 'off-path-mid) (hash? grids) bfs
       (for/first ([pt (in-list
                        (compute-off-path-proxy-candidates
                         (car home) (cdr home) (car natural) (cdr natural)
                         (car enemy) (cdr enemy) (car enemy-natural) (cdr enemy-natural)
                         #:map-grids grids #:expansion-pads (if (list? pads) pads '())
                         #:require-east-addon? (and (memq 'barracks buildings) #t)))]
                   #:when (sc2-ground-bfs-dist-at bfs (car pt) (cdr pt)))
         pt)))

(define (tags state key)
  (define ids (hash-ref state key '()))
  (if (list? ids) ids '()))

(define (proxy-dispatch-due? meta state seconds phase posture)
  (and meta
       (eq? phase 'build)
       (not (memq posture '(defend-rush defend-worker-rush)))
       (not (hash-ref state 'proxy-in-base-redirect? #f))
       (positive? (bo-cheese-meta-proxy-worker-count meta))
       (cond
         ;; A dead builder must go through the existing replacement decision.
         [(positive? (hash-ref state 'proxy-builder-deaths 0))
          (and (hash-ref state 'proxy-replacement-needed? #f)
               (zero? (hash-ref state 'proxy-replacement-dispatched-cnt 0)))]
         [else
          (and (>= seconds (bo-cheese-meta-proxy-dispatch-sec meta))
               (not (hash-ref state 'proxy-built-any? #f))
               (< (length (tags state 'dispatched-proxy-builder-tags))
                  (bo-cheese-meta-proxy-worker-count meta)))])))

(define (record-proxy-builder! state worker)
  (define dispatched (tags state 'dispatched-proxy-builder-tags))
  (unless (memv worker dispatched)
    (hash-set! state 'dispatched-proxy-builder-tags (cons worker dispatched))
    (when (positive? (hash-ref state 'proxy-builder-deaths 0))
      (hash-update! state 'proxy-replacement-dispatched-cnt add1 0)
      (hash-set! state 'proxy-replacement-needed? #f)))
  (define active (tags state 'proxy-worker-tags))
  (unless (memv worker active)
    (hash-set! state 'proxy-worker-tags (cons worker active))))
