#lang racket/base

(require racket/list rackunit rackunit/text-ui
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/perception/worker-route.rkt"
         (only-in "../lib/sc2-protobuf-ws.rkt" sc2-image-grid compute-ground-bfs-distances)
         "../lib/plan/worker-saturation-policy.rkt")

;; Workers at the west edge of the main. The nearest spare Hatchery lies
;; east. Vary the side of the attack without changing either base.
(define (escape-orders pack-x #:third? [third? #f] #:building [building #f] #:home [home #f])
  (define rt (make-live-bot-runtime #:race 'Zerg))
  (define pads (append '((40.0 . 40.0) (90.0 . 40.0)) (if third? '((35.0 . 104.0)) '())))
  (define bases
    (for/list ([p (in-list pads)] [i (in-naturals)])
      (hash 'id (+ 200 i) 'type 'hatchery 'x (car p) 'y (cdr p)
            'hp 1500 'max-hp 1500 'build-progress 1.0)))
  (define workers
    (for/list ([i (in-range 12)])
      (hash 'id (+ 100 i) 'type 'drone 'x 35.0 'y (+ 37.25 (* 0.5 i))
            'hp 40 'max-hp 40 'order-ability-id 3666 'order-target-tag 8000)))
  (define enemies
    (for/list ([i (in-range 5)])
      (hash 'id (+ 300 i) 'type 'stalker 'x pack-x 'y (+ 38.0 i)
            'hp 80 'max-hp 80 'shield 80 'max-shield 80)))
  (define minerals
    (for/list ([i (in-range 8)])
      (hash 'id (+ 8000 i) 'type 'mineral-field 'x 34.0 'y (+ 36.5 i)
            'minerals 1500 'mineral-contents 1500)))
  (define obs
    (hash 'frame 11000 'race 'Zerg 'enemy-race 'Protoss
          'base-x 40.0 'base-y 40.0 'enemy-x 140.0 'enemy-y 140.0
          'natural-x 90.0 'natural-y 40.0 'minerals 80 'gas 0 'supply-used 12 'supply-cap 40
          'expansion-pads pads 'mineral-patches minerals 'ally-buildings bases
          'our-ground-bfs home 'map-grids (and home (hash 'our-ground-bfs home))
          'ally-units workers 'enemy-units '()))
  (void (step-live-bot-runtime! rt obs))
  (define targets
    (for*/list ([f (in-range 11020 11140 4)]
                [cmd (in-list
                      (fairplay-step-result-wire-unit-commands
                       (hash-ref (step-live-bot-runtime!
                                  rt (hash-set* obs 'frame f 'enemy-units enemies
                                                'enemy-buildings (if building (list building) '())))
                                 'fairplay-step-result)))]
                #:when (and (= (fairplay-unit-cmd-ability-id cmd) 16)
                            (pair? (cdr (fairplay-unit-cmd-unit-tags cmd)))))
      (cons (fairplay-unit-cmd-target-x cmd) (fairplay-unit-cmd-target-y cmd))))
  (check-not-equal? targets '() "A raid must still trigger a batched escape")
  targets)

;; The attention controller snaps MOVE targets to its command grid.
(define (near? pt x y)
  (and (< (abs (- x (car pt))) 2.0) (< (abs (- y (cdr pt))) 2.0)))

;; An offline line can also get a HARVEST_GATHER without any MOVE.
(define (gather-targets blocker #:third? [third? #f] #:state [state (make-worker-sat-state)]
                        #:home [home #f]
                        #:loop [frame 11000] #:idle? [idle? #f] #:split? [split? #f])
  (define fp (build-frame-perception frame '() '() (if blocker (list blocker) '()) '() #:race 'Zerg))
  (define ws
    (for/list ([i (in-range 16)])
      (define x (if (and split? (even? i)) 91.0 35.0))
      (sat-worker-info (+ 100 i) 'drone x (+ 38.5 (* 0.2 i))
                       (if idle? 0 1183) (if idle? 0 501) #f #f #f #f)))
  (define bases
    (append (list (sat-base-info 1 'hatchery 40.0 40.0 #t #f 16 16 #t '(501))
                  (sat-base-info 2 'hatchery 90.0 40.0 #t #f 0 16 #f '(502)))
            (if third? (list (sat-base-info 3 'hatchery 35.0 104.0 #t #f 8 16 #f '(503))) '())))
  (define patches
    (append (list (sat-mineral-info 501 34.0 40.0 1500 1 #t)
                  (sat-mineral-info 502 95.0 40.0 1500 2 #t))
            (if third? (list (sat-mineral-info 503 35.0 109.0 1500 3 #t)) '())))
  (define dirs
    (evaluate-worker-saturation-policy!
     state #:perception fp #:our-ground-bfs home #:loop frame #:race 'Zerg #:minerals 200 #:gas 50
     #:workers ws #:bases bases #:gas-buildings '() #:minerals-fields patches #:closed-loop? #t))
  (for*/list ([d (in-list dirs)] #:when (eq? (sat-directive-kind d) 'harvest-gather)
              [tag (in-list (sat-directive-unit-tags d))])
    (sat-directive-target-tag d)))

(define stalker (hash 'id 600 'type 'stalker 'x 62.0 'y 40.0 'hp 80))

;; A cliff separates the two bases. Its only crossing is north of the direct line.
(define (terrain gap-y)
  (define cells (make-bytes (* 128 128) 1))
  (for ([y (in-range 128)] #:unless (<= (abs (- gap-y y)) 1))
    (bytes-set! cells (+ 62 (* y 128)) 0))
  ;; The destination mineral occupies two cells excluded by the wire grid.
  (for ([x '(94 95)]) (bytes-set! cells (+ x (* 40 128)) 0))
  (compute-ground-bfs-distances (sc2-image-grid 8 128 128 cells #f #f) 40.0 40.0))
(define detour (terrain 65))
(define crossing (hash-set stalker 'y 65.0))

;; Two outlying workers need different destinations. Inspect every emitted
;; order so an initial MOVE to the average of the two bases cannot pass.
(define (check-returns blocker first second)
  (define rt (make-live-bot-runtime #:race 'Zerg))
  (define pads '((40.0 . 40.0) (100.0 . 110.0)))
  (define bases
    (for/list ([p pads] [i (in-naturals)])
      (hash 'id (+ i 50) 'type 'hatchery 'x (car p) 'y (cdr p) 'hp 1500 'max-hp 1500 'build-progress 1.0)))
  (define patches
    (for/list ([i (in-range 8)])
      (hash 'id (+ 8000 i) 'type 'mineral-field 'x 34.0 'y (+ 36.5 i)
            'minerals 1500 'mineral-contents 1500)))
  (define miners
    (for/list ([i (in-range 12)])
      (hash 'id (+ 100 i) 'type 'drone 'x 35.0 'y (+ 40.0 (* 0.4 i))
            'hp 40 'max-hp 40 'order-ability-id 3666)))
  (define enemies
    (if blocker (list blocker) '()))
  (define away
    (for/list ([p '((100.0 . 40.0) (40.0 . 110.0))] [i (in-naturals)])
      (hash 'id (+ i 701) 'type 'drone 'x (car p) 'y (cdr p) 'hp 40 'max-hp 40 'order-ability-id 0)))
  (define sent (make-hasheqv))
  (for ([f (in-range 11000 11064 4)])
    (define obs
      (hash 'frame f 'race 'Zerg 'enemy-race 'Protoss
            'base-x 40.0 'base-y 40.0 'enemy-x 140.0 'enemy-y 140.0 'expansion-pads pads
            'natural-x 100.0 'natural-y 110.0 'minerals 80 'gas 0 'supply-used 14 'supply-cap 23
            'mineral-patches patches 'ally-buildings bases
            'ally-units (append miners (if (< f 11020) '() away))
            'enemy-units enemies))
    (define step (hash-ref (step-live-bot-runtime! rt obs) 'fairplay-step-result))
    (define returning (hash-ref (rt-scout-state rt) 'v2-returning-worker-ht #f))
    (for* ([cmd (in-list (fairplay-step-result-wire-unit-commands step))]
           [id (in-list (fairplay-unit-cmd-unit-tags cmd))]
           #:when (memv id '(701 702)))
      (define pt (cons (fairplay-unit-cmd-target-x cmd) (fairplay-unit-cmd-target-y cmd)))
      (define expected (list-ref pads (if (= id 701) first second)))
      (check-equal? (fairplay-unit-cmd-ability-id cmd) 16)
      (check-true (near? pt (car expected) (cdr expected)))
      (check-equal? (hash-ref returning id) f)
      (hash-set! sent id pt)))
  (check-equal? (hash-count sent) 2))

(define suite
  (test-suite
   "Worker escape routes"
   (test-case "Return orders stay separate unless the workers share a destination"
     (check-returns #f 0 1)
     (check-returns stalker 1 1)
     (check-returns (hash-set stalker 'y 110.0) 0 0)
     (check-returns (hash-set stalker 'x 44.0) 1 1))
   (test-case "Stranded miners and scouts check the ramp and wait out lethal conditions"
     (define fp (build-frame-perception 11000 '() '() (list crossing) '() #:race 'Zerg))
     (define main (sat-base-info 1 'hatchery 40.0 40.0 #t #f 12 16 #f '(801)))
     (define spare (sat-base-info 2 'hatchery 100.0 110.0 #t #f 12 16 #f '(802)))
     (define workers
       (for/list ([id '(11 12 13 14)] [ab '(0 16 0 0)])
         (sat-worker-info id 'drone 90.0 40.0 ab 0 #f #f #t #t)))
     (define (targets bases home frame)
       (worker-return-batches workers bases (hasheqv 11 11000 12 11000 13 11001) frame fp home))
     (define ready (list main spare))
     (check-equal? (targets ready detour 11047) '())
     (check-equal? (targets ready detour 11048) (list (list spare 11)))
     (check-equal? (targets ready detour 11112) (list (list spare 11 12 13)))
     (check-equal? (targets ready (terrain 40) 11112) (list (list main 11 12 13)))
     (define lethal (struct-copy sat-base-info main [enemy-threat-near? 'lethal]))
     (define flying (struct-copy sat-base-info spare [flying? #t]))
     (define unfinished (struct-copy sat-base-info spare [ready? #f]))
     (check-equal? (targets (list lethal flying unfinished) #f 11112) '())
     (check-equal? (targets (list lethal spare) #f 11112) (list (list spare 11 12 13)))
     (check-equal? (targets (list main) detour 11112) (list (list main 11 12 13))))
   (test-case "Same-size grids with different ramp positions keep distinct distance fields"
     (define open (terrain 40))
     (check-equal? (open 90 40) 50.0)
     (check-true (> (detour 90 40) (open 90 40)))
     (check-eq? (terrain 65) detour))
   (test-case "Check the actual crossing in both travel directions"
     (define fp (build-frame-perception 11000 '() '() (list crossing) '() #:race 'Zerg))
     (for ([home (list detour (terrain 40) #f)] [unsafe? '(#t #f #f)])
       (define exposed? (make-worker-route-check fp home))
       (check-equal? (exposed? 35.0 40.0 90.0 40.0) unsafe?)
       (check-equal? (exposed? 90.0 40.0 35.0 40.0) unsafe?)))
   (test-case "A mineral transfer waits until the guarded ramp opens"
     (check-equal? (gather-targets crossing #:home detour) '())
     (check-equal? (gather-targets #f #:home detour) (make-list 16 502)))
   (test-case "Evacuation avoids a cannon guarding the only crossing"
     (define b (hash 'id 400 'type 'photon-cannon 'x 62.0 'y 65.0 'build-progress 1.0))
     (for ([pt (in-list (escape-orders 30.0 #:building b #:home detour))])
       (check-false (near? pt 90.0 40.0))))
   (test-case "An intercepted mineral walk is retried once the route opens"
     (define state (make-worker-sat-state))
     (check-equal? (gather-targets stalker #:state state) '())
     (check-equal? (gather-targets #f #:state state #:loop 11004) (make-list 16 502)))
   (test-case "Idle recovery must not send the same group into fire"
     (check-equal? (gather-targets stalker #:idle? #t) '()))
   (test-case "Idle workers at the destination can mine while the others wait"
     (check-equal? (gather-targets stalker #:idle? #t #:split? #t) (make-list 8 502)))
   (test-case "Transfer to another line when the preferred patch is cut off"
     (check-equal? (gather-targets stalker #:third? #t) (make-list 16 503)))
   (test-case "Hallucinations, air-only units and distant attackers allow mining"
     (for ([e (list (hash-set stalker 'hallucination? #t) (hash-set stalker 'type 'phoenix)
                    (hash-set stalker 'y 48.0))])
       (check-equal? (gather-targets e) (make-list 16 502))))
   (test-case "A lone spare Hatchery behind the Stalkers is unsafe"
     (for ([pt (in-list (escape-orders 44.0))]) (check-true (< (car pt) 35.0))))
   (test-case "Workers can run out of range toward the spare base"
     (for ([pt (in-list (escape-orders 30.0))]) (check-true (near? pt 90.0 40.0))))
   (test-case "Take the longer clear route when a third base is available"
     (for ([pt (in-list (escape-orders 44.0 #:third? #t))]) (check-true (near? pt 35.0 104.0))))
   (test-case "Only active ground defenses intercept workers between bases"
     (for ([t '(photon-cannon photon-cannon missile-turret)] [progress '(1.0 0.5 1.0)]
           [blocked? '(#t #f #f)])
       (define b (hash 'id 400 'type t 'x 63.0 'y 40.0 'build-progress progress))
       (for ([pt (in-list (escape-orders 30.0 #:building b))])
         (check-equal? (near? pt 90.0 40.0) (not blocked?)))))))

(unless (zero? (run-tests suite)) (error 'mineral-evac-route "failed"))
