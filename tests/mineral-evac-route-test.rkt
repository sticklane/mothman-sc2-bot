#lang racket/base

(require racket/list rackunit rackunit/text-ui
         "../lib/bot-runtime.rkt"
         (only-in "../lib/fairplay/human-attention-controller.rkt" current-attention-observer reset-human-attention-controller!)
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/perception/worker-route.rkt"
         (only-in "../lib/sc2-protobuf-ws.rkt" sc2-image-grid compute-ground-bfs-distances)
         "../lib/plan/worker-saturation-policy.rkt")

;; Workers at the west edge of the main. The nearest spare Hatchery lies
;; east. Vary the side of the attack without changing either base.
(define (escape-orders pack-x #:third? [third? #f] #:building [building #f] #:home [home #f]
                       #:defenders [defenders '()] #:expect-move? [expect-move? #t]
                       #:free-camera? [free? #t] #:pack [pack #f] #:observe [observe #f] #:split? [split? #f] #:wire [wire void])
  (define rt (make-live-bot-runtime #:race 'Zerg))
  (define pads (append '((40.0 . 40.0) (90.0 . 40.0)) (if third? '((35.0 . 104.0)) '())))
  (define bases
    (for/list ([p (in-list pads)] [i (in-naturals)])
      (hash 'id (+ 200 i) 'type 'hatchery 'x (car p) 'y (cdr p)
            'hp 1500 'max-hp 1500 'build-progress 1.0)))
  (define workers
    (for/list ([i (in-range 12)])
      (hash 'id (+ 100 i) 'type 'drone 'x 35.0 'y (if split? (if (< i 6) 38.5 41.5) (+ 37.25 (* 0.5 i)))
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
          'ally-units (append workers defenders) 'enemy-units '()))
  (void (step-live-bot-runtime! rt obs #:free-camera? free?))
  (define targets
    (for*/list ([f (in-range 11020 (if observe 11236 11140) 4)]
                #:do [(define scene (hash-set* obs 'frame f 'enemy-units (or pack enemies)
                                               'enemy-buildings (if building (list building) '())))]
                [cmd (in-list
                      (fairplay-step-result-wire-unit-commands
                       (hash-ref (step-live-bot-runtime! rt (if observe (observe rt f scene) scene)
                                                           #:free-camera? free?)
                                 'fairplay-step-result)))]
                #:when (= (fairplay-unit-cmd-ability-id cmd) 16)
                #:do [(wire cmd)]
                #:when (and (pair? (cdr (fairplay-unit-cmd-unit-tags cmd)))
                            (ormap (lambda (tag) (<= 100 tag 111))
                                   (fairplay-unit-cmd-unit-tags cmd))))
      (cons (fairplay-unit-cmd-target-x cmd) (fairplay-unit-cmd-target-y cmd))))
  (when expect-move? (check-not-equal? targets '() "A raid must still trigger a batched escape"))
  targets)

;; The attention controller snaps MOVE targets to its command grid.
(define (near? pt x y)
  (and (< (abs (- x (car pt))) 2.0) (< (abs (- y (cdr pt))) 2.0)))

;; An offline line can also get a HARVEST_GATHER without any MOVE.
(define (gather-targets blocker #:third? [third? #f] #:state [state (make-worker-sat-state)]
                        #:home [home #f] #:siege-zones [zones null]
                        #:loop [frame 11000] #:previous [prev #f] #:idle? [idle? #f] #:split? [split? #f])
  (define fp (build-frame-perception frame '() '() (if blocker (list blocker) '()) '() #:race 'Zerg #:previous prev))
  (define ws
    (for/list ([i (in-range 16)])
      (define x (cond [(and split? (even? i)) 91.0] [(and split? third?) 53.0] [else 35.0]))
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
     state #:perception fp #:our-ground-bfs home #:siege-zones zones #:loop frame #:race 'Zerg #:minerals 200 #:gas 50
     #:workers ws #:bases bases #:gas-buildings '() #:minerals-fields patches #:closed-loop? #t))
  (for*/list ([d (in-list dirs)] #:when (eq? (sat-directive-kind d) 'harvest-gather)
              [tag (in-list (sat-directive-unit-tags d))])
    (sat-directive-target-tag d)))

(define stalker (hash 'id 600 'type 'stalker 'x 62.0 'y 40.0 'hp 80))

;; A cliff separates the two bases. Its only crossing is north of the direct line.
(define (terrain gap-y [origin-x 40.0] [origin-y 40.0] #:pocket? [pocket? #f] #:pad? [pad? #f])
  (define cells (make-bytes (* 128 128) 1))
  (for ([y (in-range 128)] #:unless (<= (abs (- gap-y y)) 1))
    (bytes-set! cells (+ 62 (* y 128)) 0))
  (when pad?
    ;; The initial grid can include the starting hall even after a
    ;; different hall becomes the origin for ground distances.
    (for* ([x (in-range 88 93)] [y (in-range 38 43)])
      (bytes-set! cells (+ x (* y 128)) 0)))
  ;; A resource sits between workers. Only the group average is blocked.
  (when pocket? (bytes-set! cells (+ 35 (* 40 128)) 0))
  ;; The destination mineral occupies two cells excluded by the wire grid.
  (for ([x '(94 95)]) (bytes-set! cells (+ x (* 40 128)) 0))
  (compute-ground-bfs-distances (sc2-image-grid 8 128 128 cells #f #f) origin-x origin-y))
(define detour (terrain 65))
(define crossing (hash-set stalker 'y 65.0))

;; Two outlying workers need different destinations. Inspect every emitted
;; order so an initial MOVE to the average of the two bases cannot pass.
(define (check-returns blocker first second #:lost-base? [lost-base? #f] #:fog? [fog? #f])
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
  (for ([f (in-range 11000 (if fog? 11176 11064) 4)])
    (define obs
      (hash 'frame f 'race 'Zerg 'enemy-race (if fog? 'Terran 'Protoss)
            'enable-opponent-world-model fog?
            'base-x 40.0 'base-y 40.0 'enemy-x 140.0 'enemy-y 140.0 'expansion-pads pads
            'natural-x 100.0 'natural-y 110.0 'minerals 80 'gas 0 'supply-used 14 'supply-cap 23
            'mineral-patches patches 'ally-buildings (if (and lost-base? (>= f 11020)) (list (car bases)) bases)
            'ally-units (append miners (if (< f 11020) '() away))
            'enemy-units (if (and lost-base? (>= f 11040)) '() enemies)))
    (define step (hash-ref (step-live-bot-runtime! rt obs) 'fairplay-step-result))
    (define returning (hash-ref (rt-scout-state rt) 'v2-returning-worker-ht #f))
    (for* ([cmd (in-list (fairplay-step-result-wire-unit-commands step))]
           [id (in-list (fairplay-unit-cmd-unit-tags cmd))]
           #:when (memv id '(701 702)))
      (define pt (cons (fairplay-unit-cmd-target-x cmd) (fairplay-unit-cmd-target-y cmd)))
      (when (and lost-base? (= id 701)) (check-true (>= f (if fog? 11136 11040)) "Wait for the only crossing to clear"))
      (define expected (list-ref pads (if (= id 701) first second)))
      (check-equal? (fairplay-unit-cmd-ability-id cmd) 16)
      (check-true (near? pt (car expected) (cdr expected)))
      (check-equal? (hash-ref returning id) f)
      (hash-set! sent id pt)))
  (check-equal? (hash-count sent) 2))

(define suite
  (test-suite
   "Worker escape routes"
   (test-case "Wait out a briefly hidden siege line on the only return crossing"
     (check-returns (hash-set stalker 'type 'siege-tank-sieged) 0 0 #:lost-base? #t #:fog? #t))
   (test-case "A hidden tank covers a terrain turn without trapping workers moving away"
     (define tank (hash-set* crossing 'type 'siege-tank-sieged 'last-seen-frame 10980))
     (define zones (worker-siege-zones (list tank) 11000))
     (define fp (build-frame-perception 11000 '() '() '() '()))
     (define exposed? (make-worker-route-check fp #f #:siege-zones zones))
     (check-false (exposed? 35.0 40.0 90.0 40.0))
     (check-true (exposed? 35.0 65.0 90.0 65.0))
     (check-false (exposed? 58.0 65.0 56.0 65.0))
     (check-equal? (gather-targets #f #:home detour #:siege-zones zones) '())
     (check-equal? (gather-targets #f #:home detour #:siege-zones zones #:third? #t) (make-list 16 503))
     (check-equal? (worker-siege-zones (list tank) 11112) '()))
   (test-case "Idle workers on opposite sides of a threat get separate safe destinations"
     (check-equal? (sort (gather-targets stalker #:idle? #t #:split? #t #:third? #t) <)
                   (append (make-list 8 502) (make-list 8 503))))
   (test-case "Return orders stay separate unless the workers share a destination"
     (check-returns stalker 0 0 #:lost-base? #t)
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
     (check-equal? (targets (list main) detour 11112) '())
     (check-equal? (targets (list main) (terrain 40) 11112) (list (list main 11 12 13)))
     (define second (struct-copy sat-base-info main [tag 3] [x 36.0]))
     (check-equal? (targets (list main second) detour 11112) '()))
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
   (test-case "A blocked spawn pad still routes through the ramp after the other hall falls"
     (define attack
       (for/list ([i (in-range 5)])
         (hash 'id (+ 300 i) 'type 'stalker 'x 30.0 'y (+ 34.0 i)
               'hp 80 'max-hp 80 'shield 80 'max-shield 80)))
     (define pad (terrain 65 #:pad? #t))
     (define hatch (hash 'id 201 'type 'hatchery 'x 90.0 'y 40.0 'hp 1500 'build-progress 1.0))
     (define main (sat-base-info 201 'hatchery 90.0 40.0 #t #f 12 16 #f '(802)))
     (define miner (sat-worker-info 11 'drone 35.0 40.0 0 0 #f #f #t #t))
     (define (scene halls pack)
       (build-frame-perception 11000 '() halls pack '() #:race 'Zerg))
     (check-false (rational? (pad 90 40)))
     (for ([guard (list crossing #f crossing)])
       (define fp (scene (list hatch) (if guard (list guard) '())))
       (define hazard? (make-worker-route-check fp pad))
       (check-equal? (hazard? 35.0 40.0 90.0 40.0) (and guard #t))
       (check-equal? (hazard? 90.0 40.0 35.0 40.0) (and guard #t))
       (check-equal? (worker-return-batches (list miner) (list main) (hasheqv 11 11000) 11112 fp pad)
                     (if guard '() (list (list main 11))))
       (for ([pt (in-list (escape-orders #f #:home pad #:pack attack #:third? #t
                                         #:building (and guard (hash-set guard 'type 'photon-cannon))))])
         (check-true (if guard (near? pt 35.0 104.0) (near? pt 90.0 40.0)))))
     ;; Cached terrain cannot make a vanished hall or an isolated
     ;; destination accessible just because the straight line looks clear.
     (check-true ((make-worker-route-check (scene '() '()) pad) 35.0 40.0 90.0 40.0))
     (define island (terrain 180 #:pad? #t))
     (check-true ((make-worker-route-check (scene (list hatch) '()) island) 35.0 40.0 90.0 40.0)))
   (test-case "A guarded ramp matters even when both expansions are far from home"
     ;; The original spawn is north of both bases. Distances from it are
     ;; nearly equal although the only crossing is far from the straight line.
     (define remote (terrain 65 54.0 105.0))
     (define fp (build-frame-perception 11000 '() '() (list crossing) '() #:race 'Zerg))
     (define exposed? (make-worker-route-check fp remote))
     (check-true (exposed? 35.0 40.0 90.0 40.0))
     (check-true (exposed? 90.0 40.0 35.0 40.0))
     (check-true (exposed? 35.0 40.0 95.0 40.0))
     (check-equal? (gather-targets crossing #:home remote) '())
     (check-equal? (gather-targets #f #:home remote) (make-list 16 502))
     (check-equal? (gather-targets crossing #:third? #t #:home remote) (make-list 16 503))
     (define attack
       (for/list ([i (in-range 5)])
         (hash 'id (+ 300 i) 'type 'stalker 'x 30.0 'y (+ 34.0 i)
               'hp 80 'max-hp 80 'shield 80 'max-shield 80)))
     (for ([terrain (list remote (terrain 40 54.0 105.0))] [guarded? '(#t #f)])
       (for ([pt (in-list (escape-orders #f #:home terrain #:third? #t #:pack attack
                                         #:building (hash-set crossing 'type 'photon-cannon)))])
         (check-true (if guarded? (near? pt 35.0 104.0) (near? pt 90.0 40.0)) (format "~a" pt)))))
   (test-case "Pull before a closing wave can enter the mineral line"
     (define (moves start #:gap? [gap? #f] #:count [n 5] #:cover [cover '()])
       (define (wave x)
         (for/list ([i (in-range n)])
           (hash 'id (+ 300 i) 'type 'marine 'x x 'y (+ 38.0 i) 'hp 45 'max-hp 45)))
       (escape-orders #f #:expect-move? #f #:defenders cover
                      #:observe
                      (lambda (_ f scene)
                        (hash-set scene 'enemy-units
                                  (cond [(= f 11020) (wave start)]
                                        [(and gap? (= f 11024)) '()]
                                        [else (wave 22.5)])))))
     (define retreat (moves 22.0))
     (check-not-equal? retreat '())
     (for ([pt (in-list retreat)]) (check-true (near? pt 90.0 40.0)))
     (check-equal? (moves 22.5) '() "stationary")
     (check-equal? (moves 23.0) '() "moving away")
     (check-equal? (moves 22.0 #:gap? #t) '() "lost vision")
     (check-equal? (moves 22.0 #:count 2) '() "small raid")
     (define cover
       (for/list ([i (in-range 5)])
         (hash 'id (+ 450 i) 'type 'roach 'x 32.0 'y (+ 38.0 i) 'hp 145 'max-hp 145)))
     (check-equal? (moves 22.0 #:cover cover) '() "covered"))
   (test-case "Once miners are in range count the approaching wave before the first death"
     (define defenders
       (for/list ([i (in-range 2)])
         (hash 'id (+ 450 i) 'type 'roach 'x 32.0 'y (+ 39.0 i) 'hp 145 'max-hp 145)))
     (define (wave front rear-count)
       (for/list ([i (in-range (+ 3 rear-count))])
         (hash 'id (+ 300 i) 'type 'marine 'x (if (< i 3) front 22.0)
               'y (+ 37.0 (modulo i 7)) 'hp 45 'max-hp 45)))
     (define (orders front rear-count [expect? #f])
       (escape-orders #f #:defenders defenders #:pack (wave front rear-count)
                      #:expect-move? expect?))
     ;; The front is outside weapon range, but the miners will be in
     ;; range before their next order. Nearby cover can hold only the lead.
     (define (closing start rear-count)
       (escape-orders #f #:defenders defenders #:expect-move? #f
                      #:observe (lambda (_ f scene)
                                  (hash-set scene 'enemy-units
                                            (wave (if (= f 11020) start 27.5) rear-count)))))
     (check-not-equal? (closing 27.0 8) '())
     (check-equal? (closing 27.0 0) '())
     (check-equal? (closing 28.0 8) '())
     (check-equal? (orders 30.0 0) '() "local cover can hold the lead group")
     (define distant (map (lambda (u) (hash-set u 'x 43.0)) defenders))
     (escape-orders #f #:defenders distant #:pack (wave 30.0 0))
     (check-equal? (orders 27.0 8) '() "no worker in range yet")
     (for ([pt (in-list (orders 30.0 8 #t))])
       (check-true (near? pt 90.0 40.0))))
   (test-case "Use a reachable group member even when a straggler shifts the center"
     (define pocket (terrain 65 #:pocket? #t))
     (define workers
       (list (hash 'id 1 'x 35.0 'y 40.1) (hash 'id 2 'x 35.0 'y 39.0)
             (hash 'id 3 'x 35.0 'y 38.0) (hash 'id 4 'x 35.0 'y 44.0)))
     (for ([ws (list workers (reverse workers))])
       (define-values (x y) (worker-group-origin pocket ws))
       (check-equal? (cons x y) (cons 35.0 39.0)))
     (define-values (x y) (worker-group-origin detour workers))
     (check-= y 40.275 0.001))
   (test-case "A blocked group center cannot hide the guarded crossing from either half"
     (define pocket (terrain 65 40.0 40.0 #:pocket? #t))
     (define attack
       (for/list ([i (in-range 5)])
         (hash 'id (+ 300 i) 'type 'stalker 'x 30.0 'y (+ 34.0 i)
               'hp 80 'max-hp 80 'shield 80 'max-shield 80)))
     (define guard (hash-set crossing 'type 'photon-cannon))
     (check-false (rational? (pocket 35.0 40.0)))
     (for ([b (list guard #f)])
       (for ([pt (in-list (escape-orders #f #:home pocket #:third? #t #:pack attack
                                         #:split? #t #:building b))])
         (check-true (if b (near? pt 35.0 104.0) (near? pt 90.0 40.0)) (format "~a" pt)))))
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
   (test-case "Idle recovery checks the final few tiles of a local return"
     (define state (make-worker-sat-state))
     (define raider (hash-set* stalker 'type 'banshee 'x 98.0))
     (check-equal? (gather-targets raider #:state state #:idle? #t #:split? #t) '())
     (check-equal? (gather-targets #f #:state state #:loop 11004 #:idle? #t #:split? #t)
                   (make-list 16 502)))
   (test-case "Transfer to another line when the preferred patch is cut off"
     (check-equal? (gather-targets stalker #:third? #t) (make-list 16 503)))
   (test-case "An empty worker approach only clears nearby patches on this frame"
     (define (check-routes enemy)
       (make-worker-route-check
        (build-frame-perception 11000 '() '() (list enemy) '() #:race 'Zerg) #f))
     (define risk? (check-routes stalker))
     (check-false (risk? 20.0 40.0 25.0 40.0))
     (check-false (risk? 20.0 40.0 30.0 40.0))
     (check-true (risk? 20.0 40.0 64.0 40.0))
     (check-true (risk? 56.0 40.0 64.0 40.0))
     (check-false (risk? 56.0 40.0 53.0 40.0))
     (check-true ((check-routes (hash-set stalker 'x 28.0)) 20.0 40.0 25.0 40.0)))
   (test-case "A mobile Widow Mine can deploy before a distant crossing"
     (define mine (hash-set* stalker 'type 'widow-mine 'x 64.0 'y 40.0))
     (check-equal? (gather-targets mine) '())
     (define fp (build-frame-perception 11000 '() '() (list mine) '() #:race 'Zerg))
     (check-true (worker-route-exposed? fp 60.0 40.0 66.0 40.0)
                 "Stopping inside the future firing circle is unsafe")
     (check-false (worker-route-exposed? fp 60.0 40.0 59.0 40.0)
                  "Keep the exit away from the mine open")
     (check-false (worker-route-exposed? fp 35.0 40.0 90.0 40.0 #:threat? (lambda (_) #f)))
     (check-equal? (gather-targets mine #:third? #t) (make-list 16 503))
     (check-equal? (gather-targets (hash-set mine 'y 65.0) #:home detour) '())
     (for ([safe (list (hash-set mine 'x 36.0) (hash-set mine 'x 34.0)
                       (hash-set mine 'y 49.0) (hash-set mine 'hallucination? #t))])
       (check-equal? (gather-targets safe) (make-list 16 502)))
     (check-equal? (gather-targets (hash-set* mine 'type 'widow-mine-burrowed 'x 36.0)) '()))
   (test-case "Mineral walks avoid a Baneling beside the route without trapping workers"
     (for ([side '(-1.0 1.0)])
       (define (offset dy)
         (hash-set* stalker 'type 'baneling 'x 78.0 'y (+ 40.0 (* side dy))))
       (define near (offset 2.0))
       (check-equal? (gather-targets near #:third? #t) (make-list 16 503))
       (check-equal? (gather-targets (hash-set near 'type 'baneling-burrowed) #:third? #t)
                     (make-list 16 503))
       (check-equal? (gather-targets (offset 4.0)) (make-list 16 502))
       (check-equal? (gather-targets (hash-set near 'type 'zergling)) (make-list 16 502))
       (check-equal? (gather-targets (hash-set near 'hallucination? #t)) (make-list 16 502))
       (check-equal? (gather-targets (hash-set near 'x 34.0)) (make-list 16 502))))
   (test-case "Hallucinations, air-only units and distant attackers allow mining"
     (for ([e (list (hash-set stalker 'hallucination? #t) (hash-set stalker 'type 'phoenix)
                    (hash-set stalker 'y 48.0))])
       (check-equal? (gather-targets e) (make-list 16 502))))
   (test-case "Travel time to the second corner exposes a crossing to an advancing Marine"
     (define cells (make-bytes (* 128 128) 1))
     (for* ([i (in-range 35 50)] [j (in-range 26 38)])
       (bytes-set! cells (+ i (* 128 j)) 0))
     (define home (compute-ground-bfs-distances (sc2-image-grid 8 128 128 cells #f #f) 40 40))
     (define (scene x y [old #f])
       (build-frame-perception
        (if old 44 40) '() '()
        (list (hash 'id 411 'type 'marine 'x x 'y y 'buffs '(stimpack))) '() #:previous old))
     (define (blocked? fp [grid home])
       ((make-worker-route-check fp grid) 40.5 40.5 40.5 15.5 #:escaping? #t))
     (define moving (scene 28.0 45.0 (scene 27.2 45.25)))
     (check-false (blocked? moving #f))
     (check-false (blocked? (scene 28.0 45.0)))
     (check-true (blocked? moving))
     (check-true (blocked? (scene 28.0 45.0 moving)))
     (check-false (blocked? (scene 28.0 45.0 (scene 28.8 44.75))))
     (check-false (blocked? (scene 28.0 45.0 (scene 28.0 45.0))))
     (check-false (blocked? (scene 28.0 45.0 (scene 12.0 50.0)))))
   (test-case "Transfers respect observed motion only while both sightings remain reliable"
     (define marine (hash 'id 401 'type 'marine 'x 41.0 'y 49.0))
     (define approaching (hash-set marine 'y 49.55))
     (define (seen u [f 10996])
       (build-frame-perception f '() '() (list u) '() #:race 'Zerg))
     (check-equal? (gather-targets marine #:previous (seen approaching)) '())
     (for ([prev (list (seen (hash-set approaching 'id 402))
                       (seen (hash-set approaching 'type 'stalker))
                       (seen (hash-set approaching 'display-type 2))
                       (seen (hash-set approaching 'is-hallucination #t))
                       (seen approaching 11004)
                       (seen (hash-set marine 'y 50.1) 10992)
                       (seen (hash-set marine 'y 48.45)))])
       (check-equal? (gather-targets marine #:previous prev) (make-list 16 502))))
   (test-case "Stim lets infantry cut off a crossing outside current attack range"
     (for ([sym '(marine marauder)] [buff '(stimpack stimpack-marauder)])
       (define (escape buffs support [wire void])
         (escape-orders
          #f #:wire wire #:pack
          (append support
                  (for/list ([i (in-range 5)])
                    (hash 'id (+ 300 i) 'type sym 'x (+ 38.0 i) 'y 48.0 'buffs buffs
                          'hp 35 'max-hp 45)))))
       (define tank (hash 'id 310 'type 'siege-tank-sieged 'x 33.0 'y 52.0 'hp 175))
       (for ([support (in-list (list '() (list tank)))])
         ;; Without Stim, only the near flank is already in range.
         ;; The far flank can still reach the base before interception.
         (define seen (make-hash))
         (define (record cmd)
           (define pt (cons (fairplay-unit-cmd-target-x cmd) (fairplay-unit-cmd-target-y cmd)))
           (for ([tag (in-list (fairplay-unit-cmd-unit-tags cmd))] #:when (<= 100 tag 111))
             (hash-set! seen tag pt)
             (when (<= tag 107) (check-true (near? pt 90.0 40.0)))
             (when (= tag 111) (check-true (< (cdr pt) 40.0)))))
         (escape '() support record)
         (check-equal? (hash-count seen) 12)
         (for ([pt (in-list (escape (list buff) support))])
           (check-false (near? pt 90.0 40.0))
           (check-true (< (cdr pt) 40.0))))))
   (test-case "A visible Mine beside a packed line sends workers down separate escape lanes"
     (for ([kind '(widow-mine widow-mine-burrowed)])
       (define mine (hash 'id 310 'type kind 'x 38.0 'y 40.0 'hp 90 'max-hp 90))
       (define exits (escape-orders #f #:pack (list mine)))
       (check-true (ormap (lambda (p) (and (< (car p) 35.0) (> (cdr p) 44.0))) exits))
       (check-true (ormap (lambda (p) (and (< (car p) 35.0) (< (cdr p) 36.0))) exits))))
   (test-case "Near a Mine prefer the outward click when both terrain routes are clear"
     ;; The eastern crossing bends north at the ramp. The initial click
     ;; can still drag the middle worker toward the Mine beside the line.
     (define mine (hash 'id 310 'type 'widow-mine-burrowed 'x 36.25 'y 36.5 'hp 90 'max-hp 90))
     (define first-moves (make-hasheqv))
     (define (record cmd)
       (define pt (cons (fairplay-unit-cmd-target-x cmd) (fairplay-unit-cmd-target-y cmd)))
       (for ([tag (fairplay-unit-cmd-unit-tags cmd)])
         (hash-ref! first-moves tag (lambda () pt))))
     (escape-orders #f #:pack (list mine) #:third? #t #:home detour #:wire record)
     (check-true (near? (hash-ref first-moves 105) 35.0 104.0))
     ;; A worker beyond trigger range keeps its original clear route.
     (check-true (near? (hash-ref first-moves 111) 90.0 40.0)))
   (test-case "Two exits include the outside miner when the entire flank can take its route"
     (define mine (hash 'id 310 'type 'widow-mine-burrowed 'x 34.5 'y 40.5 'hp 90 'max-hp 90))
     (define (spread rt frame obs)
       (hash-update obs 'ally-units
                    (lambda (ws)
                      (for/list ([w ws] [i (in-naturals)])
                        (hash-set* w 'x (+ 33.0 (modulo i 4)) 'y (+ 39.0 (quotient i 4)))))))
     ;; The eastern crossing is open to only three of the four northern
     ;; workers. A single click toward the northern hall takes all four.
     (define groups '())
     (define (record cmd)
       (define tags (filter (lambda (tag) (<= 100 tag 111)) (fairplay-unit-cmd-unit-tags cmd)))
       (when (and (pair? tags) (< (length groups) 2))
         (set! groups (cons (cons (sort tags <) (fairplay-unit-cmd-target-y cmd)) groups))))
     (escape-orders #f #:pack (list mine) #:third? #t #:home detour #:observe spread #:wire record)
     (check-equal? (sort (append-map car groups) <) (range 100 112))
     (check-true (for/or ([g groups])
                   (and (equal? (car g) '(108 109 110 111)) (> (cdr g) 100.0)))))
   (test-case "Workers straddling a buried Mine leave on their own side"
     (define mine (hash 'id 310 'type 'widow-mine-burrowed 'x 35.0 'y 40.0 'hp 90 'max-hp 90))
     (define moved (make-hasheqv))
     (define (spread rt frame obs)
       (hash-update obs 'ally-units
                    (lambda (ws)
                      (for/list ([w ws] [i (in-naturals)])
                        (hash-set w 'y (if (< i 6)
                                           (- 38.75 (* i 0.875))
                                           (+ 41.25 (* (- i 6) 0.875))))))))
     (define (record cmd)
       (for ([tag (fairplay-unit-cmd-unit-tags cmd)] #:when (<= 100 tag 111))
         (hash-ref! moved tag (lambda () (fairplay-unit-cmd-target-y cmd)))))
     (escape-orders #f #:pack (list mine) #:observe spread #:wire record)
     (check-equal? (hash-count moved) 12)
     (for ([tag (in-range 100 112)])
       (define y (hash-ref moved tag))
       (check-true (if (< tag 106) (< y 35.0) (> y 45.0)))))
   (test-case "A Mine escape cannot split workers into an occupied exit"
     (define mine (hash 'id 310 'type 'widow-mine-burrowed 'x 38.0 'y 40.0 'hp 90 'max-hp 90))
     (for ([y '(31.0 49.0)])
       (define blocker (hash-set* stalker 'x 29.0 'y y))
       (for ([pt (in-list (escape-orders #f #:pack (list mine blocker)))])
         (check-false (near? pt 29.0 y)))))
   (test-case "The evacuation order avoids a deploying mine between two bases"
     (define (orders x [y 34.0])
       (escape-orders #f #:third? #t #:pack
                      (cons (hash 'id 310 'type 'widow-mine 'x x 'y 40.0 'hp 90 'max-hp 90)
                            (for/list ([i (in-range 5)])
                              (hash 'id (+ 300 i) 'type 'stalker 'x 30.0 'y (+ y i)
                                    'hp 80 'max-hp 80 'shield 80 'max-shield 80)))))
     (for ([pt (in-list (orders 64.0 38.0))])
       (check-false (near? pt 90.0 40.0))
       (check-false (near? pt 35.0 104.0)))
     (for ([pt (in-list (orders 64.0))]) (check-true (near? pt 35.0 104.0) (format "~a" pt)))
     (for ([pt (in-list (orders 130.0))]) (check-true (near? pt 90.0 40.0))))
   (test-case "A lone spare Hatchery behind the Stalkers is unsafe"
     (for ([pt (in-list (escape-orders 44.0))]) (check-true (< (car pt) 35.0))))
   (test-case "Workers can run out of range toward the spare base"
     (for ([pt (in-list (escape-orders 30.0))]) (check-true (near? pt 90.0 40.0))))
   (test-case "Take the longer clear route when a third base is available"
     (for ([pt (in-list (escape-orders 44.0 #:third? #t))]) (check-true (near? pt 35.0 104.0))))
   (test-case "Passing beside a flier already overhead only applies when escaping"
     (define (route type)
       (define enemy (hash 'id 300 'type type 'x 36.0 'y 42.0 'hp 100))
       (make-worker-route-check (build-frame-perception 11020 '() '() (list enemy) '() #:race 'Zerg) #f))
     (define air (route 'oracle))
     (check-true (air 35.5 40.0 65.0 40.0))
     (check-false (air 35.5 40.0 65.0 40.0 #:escaping? #t))
     (check-true (air 35.5 40.0 36.0 40.0 #:escaping? #t))
     (check-true (air 31.0 40.0 65.0 40.0 #:escaping? #t))
     (check-true ((route 'stalker) 35.5 40.0 65.0 40.0 #:escaping? #t)))
   (test-case "A clear group center cannot send the exposed flank through a cannon"
     (define pack
       (for/list ([i (in-range 5)])
         (hash 'id (+ 300 i) 'type 'stalker 'x 30.0 'y (+ 34.0 (* i 0.5))
               'hp 80 'max-hp 80 'shield 80 'max-shield 80)))
     (define cannon (hash 'id 450 'type 'photon-cannon 'x 47.0 'y 31.2 'build-progress 1.0))
     (define moves (make-hash))
     (define (record cmd)
       (for ([tag (in-list (fairplay-unit-cmd-unit-tags cmd))] #:when (<= 100 tag 111))
         (hash-set! moves tag (cons (fairplay-unit-cmd-target-x cmd) (fairplay-unit-cmd-target-y cmd)))))
     (escape-orders 30.0 #:third? #t #:split? #t #:pack pack #:building cannon #:wire record)
     (for ([tag (in-range 100 112)])
       (define pt (hash-ref moves tag))
       (check-true (if (< tag 106) (near? pt 35.0 104.0) (near? pt 90.0 40.0))
                   (format "worker ~a sent to ~a" tag pt)))
     (define (follow-direct rt frame obs)
       (define orders (hash-ref (rt-l2-scratch rt) 'v2-raid-evac-worker-ht #hasheqv()))
       (define prior (hash-ref orders 111 #f))
       (if (and prior (>= (vector-ref prior 1) 0))
           (hash-update obs 'ally-units
                        (lambda (ws)
                          (for/list ([w ws])
                            (if (< (hash-ref w 'id) 106) w
                                (hash-set* w 'order-ability-id 16 'order-target-x 90.0 'order-target-y 40.0)))))
           obs))
     ;; When only the direct group follows its order, the other flank
     ;; can be proposed alone. It must retain its own minimap cooldown.
     (define split-group #f)
     (define retried? #f)
     (define (inspect frame x y ready? intents explicit orders sync tours result)
       (define (escape tag)
         (for/first ([i intents]
                     #:when (and (= (intent-cmd-ability-id i) 16)
                                 (memv tag (intent-cmd-unit-tags i))))
           (intent-cmd-squad-or-group-id i)))
       (define alternate (escape 100))
       (define direct (escape 111))
       (cond [(and alternate direct)
              (check-not-equal? alternate direct)
              (set! split-group alternate)]
             [(and alternate split-group)
              (check-equal? alternate split-group)
              (set! retried? #t)]))
     (parameterize ([current-attention-observer inspect])
       (escape-orders 30.0 #:third? #t #:split? #t #:pack pack #:building cannon #:observe follow-direct))
     (check-true retried?)
     ;; Only one exposed worker is still following its confirmed exit.
     ;; Keep that command while issuing new orders to both flanks.
     (define held #f)
     (define (observe rt frame obs)
       (define orders (hash-ref (rt-l2-scratch rt) 'v2-raid-evac-worker-ht #hasheqv()))
       (define prior (hash-ref orders 100 #f))
       (when (and prior (>= (vector-ref prior 1) 0))
         (unless held
           (set! held (vector-ref prior 1))
           (hash-clear! moves))
         (check-equal? (vector-ref prior 1) held))
       (if held
           (hash-update obs 'ally-units
                        (lambda (ws)
                          (cons (hash-set* (car ws) 'order-ability-id 16
                                           'order-target-x 35.0 'order-target-y 104.0)
                                (cdr ws))))
           obs))
     (escape-orders 30.0 #:third? #t #:split? #t #:pack pack #:building cannon
                    #:wire record #:observe observe)
     (check-not-false held)
     (check-false (hash-has-key? moves 100))
     (check-true (near? (hash-ref moves 101) 35.0 104.0))
     (check-true (near? (hash-ref moves 111) 90.0 40.0)))
   (test-case "A cannon beside the rounded minimap route rules out the distant hall"
     (define pack
       (cons (hash 'id 350 'type 'stalker 'x 65.0 'y 40.0 'hp 80)
             (for/list ([i (in-range 5)])
               (hash 'id (+ 300 i) 'type 'stalker 'x 30.0 'y (+ 34.0 (* i 0.5))
                     'hp 80 'max-hp 80 'shield 80 'max-shield 80))))
     (define cannon (hash 'id 450 'type 'photon-cannon 'x 43.7 'y 85.0 'build-progress 1.0))
     (define fp (build-frame-perception 11000 '() '() pack (list cannon)))
     (define exposed? (make-worker-route-check fp #f))
     (check-false (exposed? 35.0 40.0 35.0 104.0))
     (check-true (exposed? 35.0 40.0 36.0 105.0))
     ;; A direct command can take the exact safe crossing. The legacy
     ;; minimap click rounds toward the cannon and must take another exit.
     (for ([free? '(#t #f)])
       (define pts (escape-orders #f #:third? #t #:pack pack #:building cannon #:free-camera? free?))
       (for ([pt (in-list pts)])
         (check-false (exposed? 35.0 40.0 (car pt) (cdr pt))))
       (check-equal? (ormap (lambda (pt) (near? pt 35.0 104.0)) pts) free?)))
   (test-case "Trapped workers do not rejoin a rejected batch and move once an exit opens"
     (define open? #f)
     (define (observe rt f obs)
       (set! open? (>= f 11080))
       (if open? obs
           (hash-set obs 'enemy-units
                     (for/list ([pt '((30.0 . 40.0) (40.0 . 40.0) (35.0 . 35.0) (35.0 . 45.0))]
                                [tag (in-naturals 300)])
                       (hash 'id tag 'type 'stalker 'x (car pt) 'y (cdr pt)
                             'hp 80 'max-hp 80 'shield 80 'max-shield 80)))))
     (define pts (escape-orders 30.0 #:observe observe #:wire (lambda (_) (check-true open?))))
     (check-true (near? (car pts) 90.0 40.0)))
   (test-case "New fire across a confirmed escape triggers a turn before the group retry"
     (define first-order #f)
     (define turned #f)
     (define (observe rt f obs)
       (define table (hash-ref (rt-l2-scratch rt) 'v2-raid-evac-worker-ht #hasheqv()))
       (define prior (hash-ref table 100 #f))
       (when (and prior (>= (vector-ref prior 1) 0))
         (unless first-order (set! first-order (vector-ref prior 1)))
         (when (and (not turned) (= (vector-ref prior 3) 104.0))
           (set! turned (vector-ref prior 1))))
       (if (not first-order) obs
           (hash-set* obs 'enemy-buildings
                      (list (hash 'id 450 'type 'photon-cannon 'build-progress 1.0 'x 61.0 'y 40.0))
                      'ally-units
                      (for/list ([w (in-list (hash-ref obs 'ally-units))])
                        (hash-set* w 'order-ability-id 16 'order-target-x 90.0 'order-target-y 40.0)))))
     (define pack
       (for/list ([i (in-range 5)])
         (hash 'id (+ 300 i) 'type 'stalker 'x 30.0 'y (+ 34.0 (* i 0.5))
               'hp 80 'max-hp 80 'shield 80 'max-shield 80)))
     (define pts (escape-orders 30.0 #:third? #t #:observe observe #:pack pack))
     (check-true (near? (car pts) 90.0 40.0))
     (check-true (and turned (< first-order turned (+ first-order 48)))))
   (test-case "Leave a temporary escape when the crossing opens before the group retry"
     (for ([mining? '(#t #f #t)] [remote? '(#f #f #t)])
       (define sent #f)
       (define redirected #f)
       (define checked? #f)
       (define (inspect frame x y ready? intents explicit orders sync tours result)
         (when (and remote? sent (= frame (+ sent 12)))
           (set! checked? #t)
           (check-false (for/or ([bid explicit]) (eq? (camera-bid-region-id bid) 'raid-evac)))))
       (define cannon
         (hash 'id 450 'type 'photon-cannon 'build-progress 1.0 'x 61.0 'y 40.0))
       (define (observe rt f obs)
         (define table (hash-ref (rt-l2-scratch rt) 'v2-raid-evac-worker-ht #hasheqv()))
         (define prior (hash-ref table 100 #f))
         (when (and prior (>= (vector-ref prior 1) 0))
           (unless sent (set! sent (vector-ref prior 1)))
           (when (and (not redirected) (= (vector-ref prior 2) 90.0))
             (set! redirected (vector-ref prior 1))))
         ;; An optional shortcut can wait for the next visit to the miners.
         (when (and sent remote? (memv (- f sent) '(12 20)))
           (define cx (if (= (- f sent) 12) 90.0 35.0))
           (reset-human-attention-controller! (rt-attention-controller rt)
                                              #:initial-cam-x cx #:initial-cam-y 40.0))
         ;; Keep the corridor guarded for the first two observations after
         ;; the temporary move. Echo only orders confirmed on the wire.
         (hash-set* obs
                    'enemy-buildings (if (and sent (>= f (+ sent 12))) '() (list cannon))
                    'mineral-patches
                    (if mining?
                        (cons (hash 'id 9000 'type 'mineral-field 'x 96.0 'y 40.0
                                    'minerals 1500 'mineral-contents 1500)
                              (hash-ref obs 'mineral-patches))
                        (hash-ref obs 'mineral-patches))
                    'ally-units
                    (for/list ([w (in-list (hash-ref obs 'ally-units))])
                      (define cmd (hash-ref table (hash-ref w 'id) #f))
                      (if (and cmd (>= (vector-ref cmd 1) 0))
                          (hash-set* w 'order-ability-id 16 'order-target-x (vector-ref cmd 2)
                                     'order-target-y (vector-ref cmd 3))
                          w))))
       (define pts
         (parameterize ([current-attention-observer inspect])
           (escape-orders 30.0 #:observe observe #:free-camera? (not remote?))))
       (when remote? (check-true checked?))
       (check-false (near? (car pts) 90.0 40.0))
       (check-not-false (ormap (lambda (p) (near? p 90.0 40.0)) (cdr pts)))
       (check-true (and sent redirected (<= (+ sent 12) redirected)))
       (check-equal? (< redirected (+ sent 48)) mining?)))
   (test-case "A newly open shortcut must not turn back a group already escaping safely"
     (define (exercise interrupted-ids hazard expect-early?)
       (define sent #f)
       (define rerouted #f)
       (define (observe rt frame obs)
         (define table (hash-ref (rt-l2-scratch rt) 'v2-raid-evac-worker-ht #hasheqv()))
         (define prior (hash-ref table 100 #f))
         (when (and prior (>= (vector-ref prior 1) 0))
           (unless sent (set! sent (vector-ref prior 1)))
           ;; Coordinates and the frame must always belong to the same wire order.
           (when (= sent (vector-ref prior 1))
             (check-equal? (vector-ref prior 3) 104.0))
           (when (= (vector-ref prior 2) 90.0)
             (unless rerouted (set! rerouted (vector-ref prior 1)))))
         (define cannon
           (cond [(not sent) '(63.0 . 40.0)]
                 [(and (eq? hazard 'cannon) (>= frame (+ sent 100))) '(35.0 . 75.0)]
                 [else #f]))
         (hash-set* obs 'enemy-buildings
                    (if cannon
                        (list (hash 'id 450 'type 'photon-cannon 'build-progress 1.0
                                    'x (car cannon) 'y (cdr cannon)))
                        '())
                    'effects
                    (if (and sent (eq? hazard 'liberator) (>= frame (+ sent 100)))
                        (list (hash 'type 'liberator-defender-zone 'effect-id 9 'alliance 4
                                    'x 35.0 'y 104.0 'radius 5.0 'friendly? #f))
                        '())
                    'ally-units
                    (for/list ([w (in-list (hash-ref obs 'ally-units))])
                      (if (and sent (not (member (hash-ref w 'id) interrupted-ids)))
                          (hash-set* w 'order-ability-id 16 'order-target-x 35.0
                                     'order-target-y 104.0 'y (+ 3.0 (hash-ref w 'y)))
                          w))))
       ;; The attack comes from the southwest. Both routes lead away from it.
       (define pack
         (for/list ([i (in-range 5)])
           (hash 'id (+ 300 i) 'type 'stalker 'x 30.0 'y (+ 34.0 (* i 0.5))
                 'hp 80 'max-hp 80 'shield 80 'max-shield 80)))
       (define pts (escape-orders 30.0 #:third? #t #:observe observe #:pack pack))
       (check-true (near? (car pts) 35.0 104.0))
       (check-true (near? (last pts) 90.0 40.0))
       (check-true (and sent rerouted (if expect-early?
                                         (< rerouted (+ sent 100))
                                         (>= rerouted (+ sent 100))))))
     (exercise '() 'cannon #f)
     (exercise '() 'liberator #f)
     ;; An interrupted order on either end of the selection must not
     ;; reverse the other eleven workers while their route remains safe.
     (exercise '(100) 'cannon #f)
     (exercise '(111) 'liberator #f)
     ;; One remaining move cannot keep eleven workers on a longer route.
     (exercise (range 101 112) 'cannon #t)
     (exercise (range 100 112) 'cannon #t))
   (test-case "An evacuation interrupted between bases can finish or take a safer route"
     (define (exercise order hazard)
       (define moved #f)
       (define later '())
       (define frame 0)
       (define (observe rt f obs)
         (set! frame f)
         (define travelling? (and moved (>= (- frame moved) 128)))
         (hash-set* obs
                    'enemy-units
                    (if (and travelling? (eq? hazard 'occupied))
                        (cons (hash 'id 451 'type 'stalker 'x 90.0 'y 40.0 'hp 80)
                              (hash-ref obs 'enemy-units))
                        (hash-ref obs 'enemy-units))
                    'enemy-buildings
                    (if (and travelling? (eq? hazard 'crossing))
                        (list (hash 'id 450 'type 'photon-cannon 'build-progress 1.0
                                    'x 77.0 'y 40.0))
                        '())
                    'mineral-patches
                    (append (hash-ref obs 'mineral-patches)
                            (list (hash 'id 9001 'type 'mineral-field 'x 95.0 'y 40.0 'minerals 1500)
                                  (hash 'id 9002 'type 'mineral-field 'x 35.0 'y 109.0 'minerals 1500)))
                    'ally-units
                    (for/list ([w (in-list (hash-ref obs 'ally-units))])
                      (if moved
                          (hash-set* w 'x (min 56.0 (+ 35.0 (* 0.17 (- frame moved))))
                                     'order-ability-id (if (and travelling? (eq? order 'idle)) 0 16)
                                     'order-target-x 90.0 'order-target-y 40.0)
                          w))))
       (define (wire cmd)
         (when (member 100 (fairplay-unit-cmd-unit-tags cmd))
           (define pt (cons (fairplay-unit-cmd-target-x cmd) (fairplay-unit-cmd-target-y cmd)))
           (cond
             [(not moved) (check-true (near? pt 90.0 40.0)) (set! moved frame)]
             [(>= (- frame moved) 128) (set! later (cons pt later))])))
       (escape-orders 30.0 #:third? #t #:observe observe #:wire wire)
       (check-not-false moved)
       later)
     (check-equal? (exercise 'moving #f) '())
     (for ([order '(idle moving moving idle)] [hazard '(#f crossing occupied occupied)])
       (define points (exercise order hazard))
       (check-not-equal? points '() (symbol->string order))
       (for ([pt (in-list points)])
         (check-true (if hazard (near? pt 35.0 104.0) (near? pt 90.0 40.0)) (format "~a" pt)))))
   (test-case "Only active ground defenses intercept workers between bases"
     (for ([t '(photon-cannon photon-cannon missile-turret)] [progress '(1.0 0.5 1.0)]
           [blocked? '(#t #f #f)])
       (define b (hash 'id 400 'type t 'x 63.0 'y 40.0 'build-progress progress))
       (for ([pt (in-list (escape-orders 30.0 #:building b))])
         (check-equal? (near? pt 90.0 40.0) (not blocked?)))))))

(unless (zero? (run-tests suite)) (error 'mineral-evac-route "failed"))
