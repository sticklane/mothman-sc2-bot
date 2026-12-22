#lang racket/base
(require racket/list rackunit
         (only-in "../lib/sc2-protobuf-ws.rkt" sc2-image-grid compute-ground-bfs-distances)
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/fairplay/human-attention-controller.rkt")

(define (unit id type x y hp)
  (hash 'id id 'tag id 'type type 'x x 'y y 'hp hp 'max-hp hp 'build-progress 1.0))

;; Hostiles cover the crossing and the workers have only a narrow walkable
;; shelf on their side. Advance observations after a real MOVE is admitted.
(define (escape x y first-foes next-foes walkable? #:order [order 'idle] #:offset [offset 2.5]
                #:terrain [terrain #f] #:targets [targets #f])
  (define rt (make-live-bot-runtime #:race 'Protoss))
  (define (nexus id dx dy) (unit id 'nexus (+ x dx) (+ y dy) 1000))
  (define bases
    (cons (nexus 200 offset 2.5)
          (if targets
              (for/list ([p targets] [id (in-naturals 201)])
                (unit id 'nexus (car p) (cdr p) 1000))
              (list (nexus 201 -0.5 38.5)))))
  (define obs
    (hash 'race 'Protoss 'enemy-race 'Terran 'base-x (+ x offset) 'base-y (+ y 2.5)
          'natural-x (- x 0.5) 'natural-y (+ y 38.5) 'enemy-x 130.0 'enemy-y 150.0
          'map-width 160 'map-height 176 'minerals 4 'gas 2 'supply-used 32 'supply-cap 64
          'our-ground-bfs terrain 'map-grids (hash 'pathing-ref walkable? 'our-ground-bfs terrain) 'ally-buildings bases))
  (define (step f workers enemies)
    (define out (step-live-bot-runtime!
                 rt (hash-set* obs 'frame f 'ally-units workers 'enemy-units enemies)
                 #:skip-sexp-roundtrip? #t))
    (for/list ([cmd (fairplay-step-result-wire-unit-commands (hash-ref out 'fairplay-step-result))]
               #:when (and (= 16 (fairplay-unit-cmd-ability-id cmd))
                           (ormap (lambda (id) (<= 100 id 115)) (fairplay-unit-cmd-unit-tags cmd))))
      (list (fairplay-unit-cmd-target-x cmd) (fairplay-unit-cmd-target-y cmd)
            (length (fairplay-unit-cmd-unit-tags cmd)))))
  (define workers
    (for/list ([i (in-range 16)])
      (hash-set (unit (+ 100 i) 'probe x (+ y (* 0.1 (- i 7.5))) 40) 'order-ability-id 298)))
  (step 13448 workers '())
  (reset-human-attention-controller! (rt-attention-controller rt) #:initial-cam-x x #:initial-cam-y y)
  (define initial (append* (for/list ([f (in-range 13452 13472 4)]) (step f workers first-foes))))
  (define moved
    (for/list ([u workers])
      (if (eq? order 'stalled)
          (hash-set u 'order-ability-id 0)
          (hash-set* u 'x 35.7 'y (+ 39.5 (- (hash-ref u 'y) y))
                     'order-ability-id (if (eq? order 'idle) 0 16)
                     'order-target-x (if (eq? order 'interrupted) 55.0 35.7) 'order-target-y 39.5))))
  (define later
    (append* (for/list ([f (in-range 13472 (if next-foes (if (eq? order 'stalled) 13616 13548) 13472) 4)]) (step f moved next-foes))))
  (list initial later))

(define (pack x y)
  (for/list ([i (in-range 10)])
    (unit (+ 300 i) 'marauder (+ x (* 0.2 (- i 4.5))) y 125)))
(define (pocket? x y)
  (or (and (<= 35 x 36) (= y 39))
      (and (<= 40 x 43) (<= 35 y 38))))

(define (wall x y) (cons (unit 399 'marauder 39.0 58.0 125) (pack x y)))
(define (shelf? x y)
  (and (<= 113 x 119) (<= 44 y 47) (or (< x 119) (= y 45))))
(define crossing
  (list (unit 301 'marauder 105.1 51.7 125) (unit 302 'marauder 106.5 53.6 125)
        (unit 303 'marauder 105.5 52.8 125) (unit 304 'marauder 105.5 55.1 125)
        (unit 305 'marauder 115.0 64.5 125)))
(test-case "Keep confirmed local shelter while all routes to the second base remain unsafe"
  ;; Replay 5208046. A clump moved back and forth between two corners.
  (define (run mode foes)
    (define result (escape 40.0 44.0 (wall 45.0 51.1) foes pocket? #:order mode))
    (check-equal? (length (car result)) 1)
    (check-true (< (caar (car result)) 37.0))
    (cadr result))
  (define shifted (wall 45.0 51.5))
  (for ([mode '(idle moving)])
    (check-equal? (run mode shifted) '())
    (define threatened (run mode (cons (unit 398 'marine 31.0 39.0 45) shifted)))
    (check-true (pair? threatened))
    (for ([move threatened]) (check-true (> (car move) 40.0))))
  (check-true (pair? (run 'interrupted shifted))))

(test-case "A worker charge dislodges a confirmed shelter behind a guarded crossing"
  ;; In replay 5208853 workers pursued the miners behind their own
  ;; minerals while the ranged army stayed at the town hall.
  (define (run foes #:walkable? [walkable? pocket?] #:order [order 'idle])
    (define result
      (escape 40.0 44.0 (wall 45.0 51.1) (append foes (wall 45.0 51.5)) walkable?
              #:order order))
    (check-equal? (length (car result)) 1)
    (check-true (< (caar (car result)) 37.0))
    (cadr result))
  (define pursuers
    (list (unit 380 'scv 35.5 39.5 45) (unit 381 'scv 34.5 39.5 45)))
  (for ([order '(idle moving)])
    (define moves (run pursuers #:order order))
    (check-true (pair? moves))
    (for ([move moves])
      (check-true (> (car move) 40.0))))
  (check-equal? (run (list (unit 380 'scv 28.0 39.5 45))) '())
  (check-equal? (run (list (hash-set (car pursuers) 'hallucination? #t))) '())
  ;; No safe tile remains. An unchecked fallback must not put the
  ;; entire mineral line on top of the pursuers.
  (check-equal? (run pursuers #:walkable? (lambda (x y) (and (<= 35 x 36) (= y 39)))) '()))

(test-case "A group can leave the mineral pocket when the first exit falls inside it"
  ;; Replay 5207688. The next base is cut off. A point far from the
  ;; attackers can still land among the miners. The side lane is optional.
  (define (pocket x y) (and (<= 96 x 103) (<= 31 y 37)))
  (define (lane x y) (and (<= 103 x 110) (<= 38 y 48)))
  (define (open x y) (or (pocket x y) (lane x y)))
  (for ([x '(89.0 90.0 91.0)])
    (define raid (cons (unit 399 'marauder 100.0 56.0 125) (pack x 40.0)))
    (define (first-click pathable?)
      (define clicks (car (escape 100.0 34.0 raid #f pathable? #:offset -2.5)))
      (check-equal? (length clicks) 1)
      (check-equal? (caddar clicks) 16)
      (map floor (take (car clicks) 2)))
    (check-true (apply lane (first-click open)))
    (check-true (apply pocket (first-click pocket)))))

(test-case "A confirmed MOVE that made no progress gets a different destination"
  (define attack (wall 45.0 51.1))
  (define result (escape 40.0 44.0 attack attack pocket? #:order 'stalled))
  (check-equal? (length (car result)) 1)
  (check-true (< (caar (car result)) 37.0))
  (check-true (pair? (cadr result)))
  (for ([move (in-list (cadr result))]) (check-true (> (car move) 40.0))))

(test-case "A local escape can interrupt a short mining shuttle"
  ;; Replay 5208742. A synthetic blocker represents the exposed crossing.
  (define moves (car (escape 115.7 45.7 crossing #f shelf? #:offset -2.2)))
  (check-true (pair? moves))
  (define move (car moves))
  (check-true (> (car move) 115.7))
  (check-true (shelf? (floor (car move)) (floor (cadr move))))
  (check-equal? (caddr move) 16))

(test-case "Look for local cover between the rays from the hostile formation"
  (define (narrow? x y)
    (or (and (<= 115 x 119) (= y 45) (not (= x 116)))
        (and (<= 115 x 117) (= y 46))))
  (define result (escape 115.7 45.7 crossing #f narrow? #:offset -2.2))
  (check-equal? (car result) '((119.5 45.5 16))))

(test-case "Two town halls below a cliff share one exposed crossing"
  ;; Simplified geometry from 5208742. Neither straight line to the south
  ;; crosses the Marauders. Both ground routes start by moving northwest.
  (define cells (make-bytes (* 160 176) 1))
  (for* ([x (in-range 101 160)] [y (in-range 42 48)])
    (unless (shelf? x y) (bytes-set! cells (+ x (* y 160)) 0)))
  (define terrain (compute-ground-bfs-distances (sc2-image-grid 8 160 176 cells #f #f) 123.5 24.5))
  (define (run home)
    (car (escape 115.7 45.7 (take crossing 4) #f shelf? #:offset -2.2
                 #:terrain home #:targets '((96.5 . 25.5) (123.5 . 24.5)))))
  (define direct (run #f))
  (define routed (run terrain))
  (check-not-equal? direct '())
  (check-not-equal? routed '())
  (for ([move direct]) (check-true (< (cadr move) 30.0)))
  (for ([move routed])
    (check-true (shelf? (floor (car move)) (floor (cadr move))) (format "~a" move))
    (check-equal? (caddr move) 16)))

(test-case "Prefer a reachable nearby shelf over a longer detour under fire"
  ;; A wall separates workers from the first fallback point. The unguarded
  ;; point below the line is still within the wider raid perimeter.
  (define cells (make-bytes (* 160 176) 1))
  (for ([y (in-range 65)])
    (bytes-set! cells (+ 119 (* y 160)) 0))
  (define terrain (compute-ground-bfs-distances (sc2-image-grid 8 160 176 cells #f #f) 115.5 45.5))
  (define (candidates x y)
    (or (and (= x 122) (= y 45))
        (and (<= 114 x 115) (<= 36 y 37))))
  (define attackers (cons (unit 399 'marauder 119.0 65.0 125) (pack 107.7 45.7)))
  (define orders (car (escape 115.7 45.7 attackers #f candidates #:offset -2.5
                              #:terrain terrain #:targets '((145.5 . 40.5)))))
  (check-true (pair? orders))
  (for ([move orders])
    (check-true (< (car move) 119.0) (format "~a" move))
    (check-true (< (cadr move) 40.0))))

(test-case "An isolated pursuer keeps stopped evacuees moving beyond the source line"
  ;; 5211054-1. The bulk of the raid stayed at the Nexus. A few Marines
  ;; followed workers past the point where the line and raid center were far away.
  (define raid
    (for/list ([i (in-range 16)])
      (unit (+ 300 i) 'marine (+ 49.0 (* i 0.25)) 44.5 45)))
  (define pursuit (cons (unit 399 'marine 43.0 42.0 45) raid))
  (define (run foes order [walkable? (lambda (x y) #t)])
    (define result
      (escape 47.0 45.5 raid foes walkable? #:order order
              #:targets '((21.5 . 49.5))))
    (check-true (pair? (car result)))
    (cadr result))
  (check-equal? (run raid 'idle) '())
  (check-equal? (run pursuit 'moving) '())
  ;; With the receiving base cut off, all distant exits on this shelf
  ;; would send workers back into the pursuer.
  (define blocked
    (list* (unit 399 'marine 39.5 39.5 45) (unit 398 'marine 29.5 43.5 45) raid))
  (check-equal? (run blocked 'idle (lambda (x y) (>= x 40))) '())
  (define moves (run pursuit 'idle))
  (check-true (pair? moves))
  (for ([move moves])
    (check-true (< (car move) 27.0))
    (check-equal? (caddr move) 16)))

(test-case "Trapped miners release the camera until a safe escape opens"
  ;; A ring of Reapers covers every route. Then the same attackers
  ;; bunch up west of the mineral line, leaving the east side open.
  (define trapped
    (for/list ([p '((45.0 33.0) (51.0 33.0) (48.0 36.0) (48.0 30.0) (46.0 31.0) (50.0 35.0))]
               [id (in-naturals 300)])
      (unit id 'reaper (car p) (cadr p) 60)))
  (define open
    (for/list ([i (in-range 6)]) (unit (+ 300 i) 'reaper 45.0 (+ 32.0 (* i 0.4)) 60)))
  (define obs
    (hash 'race 'Terran 'enemy-race 'Terran 'base-x 42.5 'base-y 33.5
          'natural-x 85.5 'natural-y 33.5 'enemy-x 130.0 'enemy-y 138.5
          'map-width 176 'map-height 176 'minerals 4 'gas 2 'supply-used 10 'supply-cap 30
          'ally-units (for/list ([i (in-range 10)])
                        (unit (+ 100 i) 'scv 48.0 (+ 32.5 (* i 0.1)) 45))
          'mineral-patches (for/list ([i (in-range 8)])
                             (hash 'id (+ 8000 i) 'type 'mineral-field 'x 49.0 'y (+ 29.5 i)
                                   'minerals 1500 'mineral-contents 1500))
          'ally-buildings (list (unit 200 'command-center 42.5 33.5 1500)
                                (unit 201 'command-center 85.5 33.5 1500))))
  (for ([cam-x '(48.0 85.5)])
    (define rt (make-live-bot-runtime #:race 'Terran))
    (define (step f enemies)
      (hash-ref (step-live-bot-runtime! rt (hash-set* obs 'frame f 'enemy-units enemies)
                                        #:skip-sexp-roundtrip? #t) 'fairplay-step-result))
    (define (escape? r)
      (for/or ([cmd (fairplay-step-result-wire-unit-commands r)])
        (and (= 16 (fairplay-unit-cmd-ability-id cmd))
             (ormap (lambda (id) (<= 100 id 109)) (fairplay-unit-cmd-unit-tags cmd)))))
    (step 13448 '())
    (reset-human-attention-controller! (rt-attention-controller rt) #:initial-cam-x cam-x #:initial-cam-y 33.0)
    (for ([f (in-range 13452 13552 4)])
      (define r (step f trapped))
      (check-false (escape? r))
      (check-not-equal? (attention-feedback-focused-region-id (fairplay-step-result-feedback r)) 'raid-evac))
    (check-true (for/or ([f (in-range 13552 13652 4)]) (escape? (step f open))))))
