#lang racket/base

(require "../../builds/schema.rkt"
         (only-in "../perception/frame-perception.rkt" frame-perception-ally-ground-grid
                  fp-grid-query-radius fp-entry-tag)
         (only-in "../sc2-placement.rkt" compute-off-path-proxy-candidates solve-hidden-proxy-site
                  sc2-ground-bfs-dist-at gateway-proxy-site
                  solve-spine-creep-spot solve-cannon-rush-wall-spots extract-simcity-creep-ref footprint-free-of-creep?))

(provide proxy-spine-site prepare-proxy-staging! proxy-dispatch-due? record-proxy-builder!
         redirect-failed-proxy! resume-builder-pool
         cancel-unplaced-proxies! (struct-out proxy-move))

;; Only wire-confirmed dispatches contribute to builder deaths. A build
;; with no staging crew can still issue a forward construction order.
;; It has no replacement budget, so losing that worker ends the attempt.
;; Dedicated proxies retain their early replacement and foundation rules.
(define (redirect-failed-proxy! state kind seconds
                                #:home-safe? safe? #:placed? placed?
                                #:active? active?)
  (define dead (hash-ref state 'proxy-builder-deaths 0))
  (when (and (positive? dead)
             (or (eq? kind 'none)
                 (and (not (memq kind '(close-cannon nydus-main)))
                      (not placed?) safe?
                      (or (>= dead 2) ; pro-data: replacement builder lost
                          (and (>= seconds 105.0) ; pro-data: existing 1:45 proxy recovery deadline
                               (not active?))))))
    (hash-set! state 'proxy-in-base-redirect? #t))
  (hash-ref state 'proxy-in-base-redirect? #f))

;; Resuming a halted forward Bunker is also a builder dispatch. After the
;; approach fails, leave repairs to SCVs already with the forward force.
(define (resume-builder-pool redirected? sym x y home-distance fp workers by-id)
  (if (and redirected? (eq? sym 'bunker)
           (> home-distance 32.0)) ; physics: beyond the home construction perimeter
      (for/list ([e (in-list (fp-grid-query-radius (frame-perception-ally-ground-grid fp)
                                                   x y 18.0 ; physics: local Bunker repair radius
                                                   #:include-bldgs? #f))]
                 #:when (hash-has-key? by-id (fp-entry-tag e)))
        (hash-ref by-id (fp-entry-tag e)))
      workers))

;; Distance alone cannot distinguish an expansion from a proxy. Preserve
;; expansion orders and workers already constructing a real foundation.
(define (cancel-unplaced-proxies! construction proxy-site? recall!)
  (for ([key (in-list (hash-keys construction))])
    (define order (hash-ref construction key))
    (when (and (vector? order)
               (memq (vector-ref order 0) '(walking-to-reveal issued-build))
               (eq? (vector-ref order 2) 'build)
               (or (and (> (vector-length order) 11) (vector-ref order 11))
                   (proxy-site? (vector-ref order 1) (vector-ref order 5) (vector-ref order 6))))
      (recall! (vector-ref order 3))
      (hash-remove! construction key))))

;; Walking does not reserve minerals or count as starting a structure.
;; Only an admitted command can claim a worker across frames.
(struct proxy-move (worker point) #:transparent)

(define (proxy-spine-site grids enemy enemy-natural home minerals clear?)
  ;; The generic placement search can fall back to a friendly Hatchery.
  ;; Check live creep and reservations again for every new foundation.
  (and (hash? grids) (extract-simcity-creep-ref grids)
       (solve-spine-creep-spot grids grids grids enemy enemy-natural home
                               #:minerals minerals #:site-ok? clear?)))

;; Keep placement and movement on the same side of the map.
(define (prepare-proxy-staging! state kind buildings obs home natural enemy enemy-natural)
  (define grids (hash-ref obs 'map-grids #f))
  (define bfs (hash-ref obs 'our-ground-bfs #f))
  (define pads (hash-ref obs 'expansion-candidates (hash-ref obs 'expansion-pads '())))
  ;; Scout the approach to the enemy main even before we see creep.
  ;; Only an actual foundation should lock the proxy location.
  (when (and (eq? kind 'proxy-spine)
             (not (hash-ref state 'proxy-xy-resolved #f)))
    (define dx (- (car enemy-natural) (car enemy)))
    (define dy (- (cdr enemy-natural) (cdr enemy)))
    (define scale (/ 8.5 (max 1.0 (sqrt (+ (* dx dx) (* dy dy)))))) ; physics: same main creep ring as solve-spine-creep-spot
    (hash-set! state 'proxy-xy (cons (+ (car enemy) (* dx scale))
                                     (+ (cdr enemy) (* dy scale)))))
  (define (blocked-wall?)
    (define walls (hash-ref state 'cannon-wall-spots '()))
    (and (eq? kind 'close-cannon) (pair? walls)
         (let ([creep (extract-simcity-creep-ref grids)]
               [wall (car walls)])
           (and creep
                (for/or ([pt (in-list (cons (hash-ref wall 'cannon-pt) (hash-ref wall 'pylon-pts)))])
                  (not (footprint-free-of-creep? (car pt) (cdr pt) 1.0 1.0 creep))))))) ; physics: 2x2
  ;; Frame zero can contain only an estimated natural and no distance field.
  (when (and (memq kind '(off-path-mid close-cannon)) (hash? grids) bfs
             (not (hash-ref state 'proxy-xy-resolved #f))
             (or (and (not (hash-ref state 'proxy-xy-used-bfs? #f))
                      (null? (tags state 'dispatched-proxy-builder-tags)))
                 (blocked-wall?)))
    (define pt
      (case kind
        [(close-cannon)
         (define creep (extract-simcity-creep-ref grids))
         (define walls
           (solve-cannon-rush-wall-spots
            grids grids grids enemy enemy-natural home
            #:minerals (hash-ref obs 'mineral-patches '())
            #:geysers (hash-ref obs 'geysers '())
            #:expansion-pads (if (list? pads) pads '())
            #:prefer-natural? #t
            #:site-ok? (lambda (x y)
                         (and (sc2-ground-bfs-dist-at bfs x y)
                              (or (not creep)
                                  (footprint-free-of-creep? x y 1.0 1.0 creep)))))) ; physics: 2x2 footprint
         (hash-set! state 'cannon-wall-spots walls)
         (and (pair? walls) (car (hash-ref (car walls) 'pylon-pts)))]
        [else
         ;; Check reachability before ranking. A buildable island can
         ;; otherwise displace every reachable site in the relaxed set.
         (define (reachable? x y) (sc2-ground-bfs-dist-at bfs x y))
         (define addon? (and (memq 'barracks buildings) #t))
         (define expansions (if (list? pads) pads '()))
         (define candidates
           (compute-off-path-proxy-candidates
            (car home) (cdr home) (car natural) (cdr natural)
            (car enemy) (cdr enemy) (car enemy-natural) (cdr enemy-natural)
            #:map-grids grids #:expansion-pads expansions
            #:require-east-addon? addon? #:site-ok? reachable?))
         ;; Search the full production footprint if both sides of
         ;; the usual approach are blocked. Keep that site in the ranking.
         (define sites
           (if (pair? candidates)
               candidates
               (let ([site (solve-hidden-proxy-site
                            grids grids grids enemy enemy-natural home
                            #:all-expansions expansions #:require-east-addon? addon?
                            #:site-ok? reachable?)])
                 (if site (list (hash-ref site 'proxy-pt)) '()))))
         (define enemy-bfs (hash-ref obs 'enemy-ground-bfs #f))
         (or (and enemy-bfs (memq 'gateway buildings)
                  (andmap (lambda (b) (memq b '(pylon gateway))) buildings)
                  (gateway-proxy-site sites home natural enemy enemy-natural
                                      grids expansions bfs enemy-bfs))
             (and (pair? sites) (car sites)))]))
    (when (and (eq? kind 'off-path-mid) (not pt))
      ;; No legal forward site. Use the existing home build and release
      ;; the worker instead of walking toward an unverified midpoint.
      (hash-set! state 'proxy-in-base-redirect? #t))
    (hash-set! state 'proxy-xy-used-bfs? #t)
    ;; Newly revealed creep can invalidate a wall before the first Pylon.
    ;; Keep the movement target stable for Probes already on their way.
    (when (and pt (null? (tags state 'dispatched-proxy-builder-tags)))
      (hash-set! state 'proxy-xy pt))))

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
