#lang racket/base

;; =============================================================================
;; Loop 89 Track 3 Verification Suite
;;   1. Transport Unload-Channel Lock & Wired Unload Cooldown (`transport-drop-micro.rkt`)
;;   2. Fog-Aware Enemy-TownHall Offensive Mineral Drops (`transport-drop-micro.rkt`)
;;   3. Dropperlord & Cliff-Ladder Anti-Spam Unload Locks (`transport-drop-micro.rkt`)
;;   4. Nydus Unload Cargo+Cooldown Gating & Dying/Burrowed Safety (`nydus.rkt`)
;;   5. Arena Anchor-TH Destructible Rock / Rockslide Gate (`map-elements-and-experiments.rkt`)
;; =============================================================================

(require racket/list
         "../lib/tactics/transport-drop-micro.rkt"
         "../lib/plan/nydus.rkt"
         "../lib/plan/map-elements-and-experiments.rkt")

(define pass-count 0)
(define fail-count 0)

(define (check! cond-val msg)
  (if cond-val
      (set! pass-count (add1 pass-count))
      (begin
        (set! fail-count (add1 fail-count))
        (eprintf "FAIL: ~a\n" msg))))

;; -----------------------------------------------------------------------------
;; 1. Transport Unload-Channel Lock & Wired Unload Cooldown
;; -----------------------------------------------------------------------------
(let ()
  (define (unit tag kind hp max-hp x)
    (hasheq 'tag tag 'type kind 'x x 'y 50.0 'hp hp 'max-hp max-hp
            'flying? (eq? kind 'medivac)))
  (define (rescued x victims)
    (define ships (list (unit 1 'medivac 150 150 x) (unit 2 'medivac 150 150 x)))
    (sort (for/list ([dir (in-list (plan-transport-fleet-micro
                                    (append ships victims) '() #:current-frame 200))]
                     #:when (memq (transport-directive-action dir) '(load-unit approach-save-pickup)))
            (transport-directive-target-tag dir)) <))
  (define tank (unit 3 'siege-tank 15 175 50.0))
  (define second (unit 4 'siege-tank 35 175 50.0))
  (for ([x '(50.0 53.0)])
    (check! (equal? (rescued x (list tank)) '(3)) "Only one transport claims a rescue")
    (check! (equal? (rescued x (list tank second)) '(3 4)) "The next ship saves the other tank")))

(let ()
  ;; 1a: Medivac emits ONE unload at t=40, then stays locked across t=44..80 (<44f)
  ;;     even when obs `order-ability-id` momentarily reads 16 (MOVE) or 0!
  (define tr (make-transport-tracker))
  (define mv-8
    (hasheq 'tag 91001 'type 'medivac 'x 128.0 'y 130.0 'hp 140.0 'max-hp 150.0
            'flying? #t 'cargo-space-taken 8 'passengers '(91101 91102 91103 91104 91105 91106 91107 91108)))
  (define workers-8
    (for/list ([i (in-range 8)])
      (hasheq 'tag (+ 91900 i) 'type 'probe 'x 126.8 'y (+ 128.0 (* 0.4 i)) 'hp 20.0 'shield 20.0)))
  (sync-transport-tracker! tr (list mv-8) 40)
  (define d1 (evaluate-transport-drop mv-8 (list mv-8) workers-8 #:tracker tr #:current-frame 40 #:home-x 32.5 #:home-y 32.5))
  ;; This proposal reached the wire. Preserve the channel through order lag.
  (transport-tracker-record-unload! tr (transport-directive-transport-tag d1) 40)
  (define mv-move-lag (hash-set mv-8 'order-ability-id 16))
  (define d2 (evaluate-transport-drop mv-move-lag (list mv-move-lag) workers-8 #:tracker tr #:current-frame 44 #:home-x 32.5 #:home-y 32.5))
  (define d3 (evaluate-transport-drop mv-move-lag (list mv-move-lag) workers-8 #:tracker tr #:current-frame 76 #:home-x 32.5 #:home-y 32.5))
  (check! (and d1
               (memq (transport-directive-action d1) '(transport-drop-moving transport-drop-point))
               (not d2)
               (not d3))
          (format "1a. Medivac unload channel must lock across 44f without resetting: d1=~s d2=~s d3=~s" d1 d2 d3))

  ;; 1b: Active cargo decrease (8 -> 7 -> 6) extends unload lock beyond 44f, then unlocks once stalled >=44f!
  (define mv-7 (hasheq 'tag 91001 'type 'medivac 'x 128.0 'y 130.0 'hp 140.0 'max-hp 150.0
                       'flying? #t 'cargo-space-taken 7 'passengers '(91102 91103 91104 91105 91106 91107 91108)))
  (sync-transport-tracker! tr (list mv-7) 60)
  (define mv-6 (hasheq 'tag 91001 'type 'medivac 'x 128.0 'y 130.0 'hp 140.0 'max-hp 150.0
                       'flying? #t 'cargo-space-taken 6 'passengers '(91103 91104 91105 91106 91107 91108)))
  (sync-transport-tracker! tr (list mv-6) 80)
  (define d-draining (evaluate-transport-drop mv-6 (list mv-6) workers-8 #:tracker tr #:current-frame 96 #:home-x 32.5 #:home-y 32.5))
  ;; After 48f of no further cargo drop (80 -> 128) and order cleared, retry cleanly ONCE!
  (define d-retry (evaluate-transport-drop mv-6 (list mv-6) workers-8 #:tracker tr #:current-frame 128 #:home-x 32.5 #:home-y 32.5))
  (check! (and (not d-draining)
               d-retry
               (memq (transport-directive-action d-retry) '(transport-drop-moving transport-drop-point)))
          (format "1b. Active cargo drain must hold lock and retry once stalled >=44f: drain=~s retry=~s" d-draining d-retry))

  ;; 1c: Queued unload order inside `orders` list (e.g. MOVE followed by UNLOADUNIT 397/915/1410) is locked!
  (define mv-queued
    (hash-set mv-8 'orders (list (hasheq 'ability-id 16) (hasheq 'ability-id 397))))
  (check! (transport-unload-channel-locked? mv-queued #f 91001 500)
          "1c. Queued SC2 unload order (397) inside `orders` must lock unload channel")

  ;; 1d: `evaluate-transport-micro` must NOT fall through to WarpPrism phasing or save-pickup while unloading!
  (define tr-wp (make-transport-tracker))
  (define wp-loaded
    (hasheq 'tag 91010 'type 'warp-prism 'x 128.0 'y 130.0 'hp 80.0 'max-hp 80.0
            'shield 100.0 'max-shield 100.0 'flying? #t
            'cargo-space-taken 4 'passengers '(91111 91112)))
  (define bruised-ally
    (hasheq 'tag 91119 'type 'immortal 'x 129.0 'y 130.0 'hp 40.0 'max-hp 200.0 'shield 10.0 'max-shield 100.0))
  (sync-transport-tracker! tr-wp (list wp-loaded) 100)
  (transport-tracker-record-unload! tr-wp 91010 100)
  (define wp-mid-unload
    (evaluate-transport-micro wp-loaded (list wp-loaded bruised-ally) workers-8
                              #:tracker tr-wp #:current-frame 112 #:home-x 32.5 #:home-y 32.5
                              #:warp-in-requested? #t))
  (check! (not wp-mid-unload)
          (format "1d. Loaded WarpPrism mid-unload must NOT fall through to pickup/phasing: ~s" wp-mid-unload))

  ;; 1e: Wired `transport-tracker-unload-cooldown` blocks premature unload right after load!
  (define tr-cd (make-transport-tracker))
  (transport-tracker-record-load! tr-cd 91020 200)
  (define mv-fresh
    (hasheq 'tag 91020 'type 'medivac 'x 128.0 'y 130.0 'hp 140.0 'max-hp 150.0
            'flying? #t 'cargo-space-taken 4 'passengers '(91121 91122)))
  (define d-early (evaluate-transport-drop mv-fresh (list mv-fresh) workers-8 #:tracker tr-cd #:current-frame 210 #:home-x 32.5 #:home-y 32.5))
  (define d-ready (evaluate-transport-drop mv-fresh (list mv-fresh) workers-8 #:tracker tr-cd #:current-frame 248 #:home-x 32.5 #:home-y 32.5))
  (check! (and (> (transport-tracker-unload-cooldown tr-cd 91020 210) 0)
               d-early
               (not (memq (transport-directive-action d-early) '(transport-drop-moving transport-drop-point)))
               d-ready
               (memq (transport-directive-action d-ready) '(transport-drop-moving transport-drop-point)))
          (format "1e. Wired unload-cooldown must block drop at t+10 and drop cleanly at t+48: early=~s ready=~s" d-early d-ready)))

;; -----------------------------------------------------------------------------
;; 2. Fog-Aware Enemy-TownHall Offensive Mineral Drops
;; -----------------------------------------------------------------------------
(let ()
  ;; 2a: Loaded Medivac at dx=+9.2 from visible enemy Nexus (0 visible workers because
  ;;     workers sit fogged at dx=-3.2 outside 11t sight) flies PAST TH toward dx=-3.2!
  (define tr (make-transport-tracker))
  (define mv-fog
    (hasheq 'tag 92001 'type 'medivac 'x 139.2 'y 130.0 'hp 150.0 'max-hp 150.0
            'flying? #t 'cargo-space-taken 8 'passengers '(92101 92102 92103 92104)))
  (define enemy-nexus
    (list (hasheq 'tag 92901 'type 'nexus 'x 130.0 'y 130.0 'hp 1000.0 'shield 1000.0)))
  (sync-transport-tracker! tr (list mv-fog) 20)
  (define d-fog-boost (evaluate-transport-drop mv-fog (list mv-fog) enemy-nexus #:tracker tr #:current-frame 24 #:home-x 32.5 #:home-y 32.5))
  ;; Simulate the accepted boost between these planner calls.
  (transport-tracker-record-boost! tr (transport-directive-transport-tag d-fog-boost) 24)
  (define d-fog-move  (evaluate-transport-drop mv-fog (list mv-fog) enemy-nexus #:tracker tr #:current-frame 28 #:home-x 32.5 #:home-y 32.5))
  ;; 2b: Same check when enemy TH uses raw SC2 unit-type-id 18 (command-center)
  (define enemy-cc-id
    (list (hasheq 'tag 92902 'unit-type-id 18 'x 130.0 'y 130.0 'hp 1500.0)))
  (define d-fog-id (evaluate-transport-drop mv-fog (list mv-fog) enemy-cc-id #:tracker (make-transport-tracker) #:current-frame 24 #:home-x 32.5 #:home-y 32.5))
  (check! (and d-fog-boost
               (eq? (transport-directive-action d-fog-boost) 'medivac-boost)
               (eq? (transport-directive-reason d-fog-boost) 'offensive-drop-medivac-boost)
               (< (transport-directive-tx d-fog-boost) 128.0)
               d-fog-move
               (eq? (transport-directive-action d-fog-move) 'move-to-drop)
               (eq? (transport-directive-reason d-fog-move) 'offensive-drop-transit-mineral-line)
               (< (transport-directive-tx d-fog-move) 128.0)
               d-fog-id
               (eq? (transport-directive-reason d-fog-id) 'offensive-drop-medivac-boost)
               (< (transport-directive-tx d-fog-id) 128.0))
          (format "2a/2b. Fog-aware offensive drop must fly past visible enemy TH into mineral arc (<128.0): boost=~s move=~s id=~s" d-fog-boost d-fog-move d-fog-id)))

;; -----------------------------------------------------------------------------
;; 3. Dropperlord & Cliff-Ladder Anti-Spam Unload Locks
;; -----------------------------------------------------------------------------
(let ()
  ;; 3a: Dropperlord mini-drop emits ONE 1408 unload at t=100, then stays locked at t=104..136!
  (define tr-dl (make-transport-tracker))
  (define dl
    (hasheq 'tag 93001 'type 'overlord-transport 'x 130.5 'y 130.0 'hp 200.0 'flying? #t
            'cargo-space-taken 8 'cargo-types '(zergling) 'passengers '(93101 93102 93103 93104)))
  (define dl-d1 (plan-multi-angle-mini-overlord-drops (list dl) '() #:tracker tr-dl #:current-frame 100
                                                      #:home-x 32.5 #:home-y 32.5
                                                      #:enemy-targets (list (cons 130.0 130.0))))
  ;; This proposal reached the wire. Preserve the channel through order lag.
  (transport-tracker-record-unload! tr-dl (transport-directive-transport-tag (car dl-d1)) 100)
  (define dl-d2 (plan-multi-angle-mini-overlord-drops (list dl) '() #:tracker tr-dl #:current-frame 108
                                                      #:home-x 32.5 #:home-y 32.5
                                                      #:enemy-targets (list (cons 130.0 130.0))))
  (define dl-d3 (plan-multi-angle-mini-overlord-drops (list dl) '() #:tracker tr-dl #:current-frame 136
                                                      #:home-x 32.5 #:home-y 32.5
                                                      #:enemy-targets (list (cons 130.0 130.0))))
  (check! (and (= (length dl-d1) 1)
               (eq? (transport-directive-action (car dl-d1)) 'transport-drop-point)
               (null? dl-d2)
               (null? dl-d3))
          (format "3a. Dropperlord must emit 1 unload then lock across 44f: d1=~s d2=~s d3=~s" dl-d1 dl-d2 dl-d3))

  ;; 3b: Cliff-ladder shuttle emits ONE 396 unload on plateau at t=200, then stays locked at t=204..236!
  (define tr-cl (make-transport-tracker))
  (define mv-cl
    (hasheq 'tag 93010 'type 'medivac 'x 60.0 'y 50.5 'hp 150.0 'flying? #t
            'cargo-space-taken 8 'passengers '(93110 93111)))
  (define cl-d1 (plan-cliff-ladder-shuttle (list mv-cl) '() #:dest-x 60.0 #:dest-y 50.0 #:dest-z 10.0
                                           #:tracker tr-cl #:current-frame 200))
  ;; This proposal reached the wire. Preserve the channel through order lag.
  (transport-tracker-record-unload! tr-cl (transport-directive-transport-tag (car cl-d1)) 200)
  (define cl-d2 (plan-cliff-ladder-shuttle (list mv-cl) '() #:dest-x 60.0 #:dest-y 50.0 #:dest-z 10.0
                                           #:tracker tr-cl #:current-frame 208))
  (define cl-d3 (plan-cliff-ladder-shuttle (list mv-cl) '() #:dest-x 60.0 #:dest-y 50.0 #:dest-z 10.0
                                           #:tracker tr-cl #:current-frame 236))
  (check! (and (= (length cl-d1) 1)
               (eq? (transport-directive-action (car cl-d1)) 'transport-drop-point)
               (null? cl-d2)
               (null? cl-d3))
          (format "3b. Cliff-ladder shuttle must emit 1 unload then lock across 44f: d1=~s d2=~s d3=~s" cl-d1 cl-d2 cl-d3)))

;; A transport headed uphill may see the defenders only after boarding.
;; Check the fleet decision as well as the individual shuttle plan.
(for ([ship '(medivac warp-prism overlord-transport)]
      [passenger '(marine stalker roach)])
  (define (unit tag type x y height)
    (hasheq 'tag tag 'type type 'x x 'y y 'terrain-z height 'hp 100.0 'max-hp 100.0))
  (define empty (hash-set (unit 10 ship 68.0 96.0 8.0) 'flying? #t))
  (define low (for/list ([i (in-range 5)]) (unit (+ 100 i) passenger (- 68.0 i) 96.0 8.0)))
  (define scout (hash-set (unit 11 'observer 72.0 92.0 10.0) 'flying? #t))
  (define team (cons empty (cons scout low)))
  (define loaded (hash-set* empty 'cargo-space-taken 2 'passengers '(100 101)))
  (define (shuttle tr group enemies frame)
    (plan-cliff-ladder-shuttle group enemies #:home-x 33.5 #:home-y 138.5
                              #:tracker tr #:current-frame frame))
  (define (start)
    (define tr (make-transport-tracker))
    (define order (car (shuttle tr team '() 380)))
    (check! (and (eq? (transport-directive-reason order) 'cliff-ladder-load)
                 (= (transport-directive-target-tag order) 100))
            (format "~a boards the nearest unit for a clear upper ledge" ship))
    tr)
  (define tr (start))
  (define transit (car (shuttle tr (list loaded) '() 392)))
  (define x (transport-directive-tx transit))
  (define y (transport-directive-ty transit))
  (define arrived (hash-set* loaded 'x x 'y y 'terrain-z 10.0))
  (define stalker (unit 20 'stalker (+ x 3.0) y 10.0))
  (define (lands? defender)
    (define plan (shuttle (start) (list arrived) (list defender) 480))
    (and (pair? plan) (eq? (transport-directive-reason (car plan)) 'cliff-ladder-unload)))
  (check! (null? (shuttle (make-transport-tracker) team (list stalker) 380))
          (format "~a keeps the squad on the ground when the landing is covered" ship))
  (define retreat
    (plan-transport-fleet-micro (cons arrived (cddr low)) (list stalker)
                                #:tracker tr #:current-frame 480 #:home-x 33.5 #:home-y 138.5))
  (check! (and (pair? retreat)
               (eq? (transport-directive-action (car retreat)) 'move-to-drop)
               (< (transport-directive-tx (car retreat)) x))
          (format "~a turns back toward the squad when a Stalker arrives" ship))
  (check! (null? (shuttle tr (list arrived) '() 484))
          (format "~a discards the old destination even if vision is lost" ship))
  (check! (not (lands? (hash-set stalker 'type 'missile-turret)))
          (format "~a rechecks static defenses during transit" ship))
  (for ([safe (list (hash-set stalker 'type 'zealot) (hash-set stalker 'x (+ x 8.5))
                    (hash-set* stalker 'hp 0.0 'shield 0.0) (hash-set stalker 'snapshot? #t))])
    (check! (lands? safe) (format "~a preserves a safe landing with ~a" ship safe)))
  (check! (null? (shuttle (make-transport-tracker) (cons loaded (cdr team)) '() 400))
          (format "~a leaves preloaded cargo to the existing drop plan" ship))
  (check! (null? (shuttle (start) (list (hash-set arrived 'passengers '(301 302))) '() 480))
          (format "~a cannot reuse a proposed pickup for different passengers" ship))
  (define delayed (start))
  (void (shuttle delayed (list loaded) '() 620))
  (check! (null? (shuttle delayed (list arrived) '() 684))
          (format "~a transit orders do not extend the ferry timeout" ship)))

;; -----------------------------------------------------------------------------
;; 4. Nydus Unload Cargo+Cooldown Gating & Dying/Burrowed/Fighting Safety
;; -----------------------------------------------------------------------------
(let ()
  ;; 4a: Empty completed Nydus Worm (0 cargo on Worm & Network) emits ZERO nydus-unload!
  (reset-nydus-unload-tracker!)
  (define empty-obs
    (hasheq 'frame 300 'base-x 32.5 'base-y 32.5 'enemy-x 130.0 'enemy-y 130.0
            'ally-buildings (list (hasheq 'id 94001 'type 'nydus-network 'x 35.0 'y 35.0 'hp 850.0 'max-hp 850.0 'build-progress 1.0 'cargo-space-taken 0)
                                  (hasheq 'id 94002 'type 'nydus-canal 'x 138.0 'y 132.0 'hp 300.0 'max-hp 300.0 'build-progress 1.0 'cargo-space-taken 0))
            'ally-units (list (hasheq 'id 94101 'type 'roach 'x 137.0 'y 132.0 'hp 145.0))
            'enemy-units (list (hasheq 'id 94901 'type 'marine 'x 133.0 'y 130.0 'hp 45.0))))
  (define empty-acts (plan-nydus-worm-tactics empty-obs))
  (check! (not (ormap (lambda (a) (and (pair? a) (eq? (car a) 'nydus-unload))) empty-acts))
          (format "4a. Empty Nydus Worm must emit 0 nydus-unload: acts=~s" empty-acts))

  ;; 4b: Loaded Worm emits ONE nydus-unload at f=320, suppresses spam at f=324..344,
  ;;     skips when order-ability-id=2371, and retries cleanly at f=352!
  (reset-nydus-unload-tracker!)
  (define (mk-loaded-obs f [order-ab 0] [worm-c 16] [net-c 0])
    (hasheq 'frame f 'base-x 32.5 'base-y 32.5 'enemy-x 130.0 'enemy-y 130.0
            'ally-buildings (list (hasheq 'id 94001 'type 'nydus-network 'x 35.0 'y 35.0 'hp 850.0 'max-hp 850.0 'build-progress 1.0 'cargo-space-taken net-c)
                                  (hasheq 'id 94002 'type 'nydus-canal 'x 138.0 'y 132.0 'hp 300.0 'max-hp 300.0 'build-progress 1.0 'cargo-space-taken worm-c 'order-ability-id order-ab))
            'ally-units '()
            'enemy-units (list (hasheq 'id 94901 'type 'scv 'x 128.0 'y 130.0 'hp 45.0))))
  (define a-320 (plan-nydus-worm-tactics (mk-loaded-obs 320)))
  (define a-324 (plan-nydus-worm-tactics (mk-loaded-obs 324)))
  (define a-344 (plan-nydus-worm-tactics (mk-loaded-obs 344)))
  (define a-352-busy (plan-nydus-worm-tactics (mk-loaded-obs 352 2371)))
  (define a-352-free (plan-nydus-worm-tactics (mk-loaded-obs 352 0)))
  ;; 4c: Cargo reported on Network (net-c=12, worm-c=0) also triggers unload cleanly!
  (reset-nydus-unload-tracker!)
  (define a-net-cargo (plan-nydus-worm-tactics (mk-loaded-obs 400 0 0 12)))
  (check! (and (ormap (lambda (a) (equal? a '(nydus-unload 94002))) a-320)
               (not (ormap (lambda (a) (equal? a '(nydus-unload 94002))) a-324))
               (not (ormap (lambda (a) (equal? a '(nydus-unload 94002))) a-344))
               (not (ormap (lambda (a) (equal? a '(nydus-unload 94002))) a-352-busy))
               (ormap (lambda (a) (equal? a '(nydus-unload 94002))) a-352-free)
               (ormap (lambda (a) (equal? a '(nydus-unload 94002))) a-net-cargo))
          (format "4b/4c. Nydus unload cooldown + shared network cargo failed: 320=~s 324=~s busy=~s free=~s net=~s"
                  a-320 a-324 a-352-busy a-352-free a-net-cargo))

  ;; 4d: Dying Worm (<35% HP) OR Worm without completed Network NEVER loads fighting ground units!
  ;; 4e: Burrowed Lurkers, SwarmHosts & actively fighting Roaches NEVER receive `nydus-load`,
  ;;     while idle mobile allies catastrophically outnumbered (>= 3x+3) beside a healthy Worm
  ;;     WITH completed Network and 0 cargo cleanly evacuate!
  (reset-nydus-unload-tracker!)
  (define enemy-15-marines
    (for/list ([i (in-range 15)])
      (hasheq 'id (+ 94920 i) 'type 'marine 'x 133.0 'y (+ 129.0 (* 0.3 i)) 'hp 45.0)))
  (define dying-worm-obs
    (hasheq 'frame 500 'base-x 32.5 'base-y 32.5 'enemy-x 130.0 'enemy-y 130.0
            'ally-buildings (list (hasheq 'id 94001 'type 'nydus-network 'x 35.0 'y 35.0 'hp 850.0 'max-hp 850.0 'build-progress 1.0)
                                  (hasheq 'id 94002 'type 'nydus-canal 'x 138.0 'y 132.0 'hp 75.0 'max-hp 300.0 'build-progress 1.0 'cargo-space-taken 0))
            'ally-units (list (hasheq 'id 94111 'type 'roach 'x 137.0 'y 132.0 'hp 145.0)
                              (hasheq 'id 94112 'type 'roach 'x 137.5 'y 132.5 'hp 145.0)
                              (hasheq 'id 94113 'type 'roach 'x 136.5 'y 132.0 'hp 145.0))
            'enemy-units enemy-15-marines))
  (define dying-acts (plan-nydus-worm-tactics dying-worm-obs))
  (define mixed-evac-obs
    (hasheq 'frame 520 'base-x 32.5 'base-y 32.5 'enemy-x 130.0 'enemy-y 130.0
            'ally-buildings (list (hasheq 'id 94001 'type 'nydus-network 'x 35.0 'y 35.0 'hp 850.0 'max-hp 850.0 'build-progress 1.0)
                                  (hasheq 'id 94002 'type 'nydus-canal 'x 138.0 'y 132.0 'hp 260.0 'max-hp 300.0 'build-progress 1.0 'cargo-space-taken 0))
            'ally-units (list (hasheq 'id 94121 'type 'lurker-mp-burrowed 'x 137.0 'y 132.0 'hp 200.0 'burrowed #t)
                              (hasheq 'id 94122 'type 'swarm-host-mp 'x 137.5 'y 132.5 'hp 160.0)
                              (hasheq 'id 94123 'type 'roach 'x 136.5 'y 132.0 'hp 145.0 'weapon-cooldown 0.8 'engaged-target-tag 94920)
                              (hasheq 'id 94124 'type 'roach 'x 137.0 'y 133.0 'hp 145.0)
                              (hasheq 'id 94125 'type 'roach 'x 137.5 'y 133.0 'hp 145.0)
                              (hasheq 'id 94126 'type 'roach 'x 138.0 'y 133.0 'hp 145.0))
            'enemy-units enemy-15-marines))
  (define mixed-acts (plan-nydus-worm-tactics mixed-evac-obs))
  (define worm-loads (filter (lambda (a) (and (pair? a) (eq? (car a) 'nydus-load) (= (cadr a) 94002))) mixed-acts))
  (define loaded-ids (map caddr worm-loads))
  (check! (and (not (ormap (lambda (a) (and (pair? a) (eq? (car a) 'nydus-load) (= (cadr a) 94002))) dying-acts))
               (not (memv 94121 loaded-ids)) ;; burrowed Lurker excluded
               (not (memv 94122 loaded-ids)) ;; SwarmHost excluded
               (not (memv 94123 loaded-ids)) ;; actively fighting Roach excluded
               (not (not (memv 94124 loaded-ids)))) ;; idle overwhelmed Roach safely evacuates
          (format "4d/4e. Nydus dying/burrowed/fighting guard failed: dying=~s loaded=~s" dying-acts loaded-ids)))

;; -----------------------------------------------------------------------------
;; 5. Arena Anchor-TH Destructible Rock / Rockslide Gate (`has-live-econ-th?`)
;; -----------------------------------------------------------------------------
(let ()
  (define anchor-cc (hasheq 'tag 95001 'id 95001 'type 'command-center 'x 32.0 'y 32.0 'hp 1500.0))
  (define bio-6
    (for/list ([i (in-range 6)])
      (hasheq 'tag (+ 95100 i) 'id (+ 95100 i) 'type 'marine 'x 66.0 'y (+ 112.0 (* 0.4 i)) 'hp 45.0)))
  (define rock-639
    (hasheq 'tag 95501 'id 95501 'type 'destructible-rock-ex1-6x6 'unit-type-id 639 'x 72.0 'y 114.0 'hp 2000.0 'max-hp 2000.0))
  ;; 5a: Isolated Arena keeping 1 anchor CC (0 workers, 0 other buildings) MUST attack rock-639!
  (define arena-res
    (step-map-elements-tactical-micro! bio-6 (list anchor-cc) '() (list rock-639)
                                       #:frame 100 #:home-x 32.0 #:home-y 32.0 #:enemy-x 140.0 #:enemy-y 140.0))
  (define arena-rock-hits
    (count (lambda (a) (and (pair? a) (eq? (car a) 'attack-unit) (= (caddr a) 95501)))
           (hash-ref arena-res 'actions '())))
  ;; 5b: Live macro match (same CC + 12 SCVs near CC) MUST NOT hijack combat units onto rock-639!
  (define live-scvs
    (for/list ([i (in-range 12)])
      (hasheq 'tag (+ 95200 i) 'id (+ 95200 i) 'type 'scv 'x 29.0 'y (+ 29.0 (* 0.4 i)) 'hp 45.0)))
  (define live-res
    (step-map-elements-tactical-micro! (append bio-6 live-scvs) (list anchor-cc) '() (list rock-639)
                                       #:frame 100 #:home-x 32.0 #:home-y 32.0 #:enemy-x 140.0 #:enemy-y 140.0))
  (define live-rock-hits
    (count (lambda (a) (and (pair? a) (eq? (car a) 'attack-unit) (= (caddr a) 95501)))
           (hash-ref live-res 'actions '())))
  (check! (and (>= arena-rock-hits 4) (= live-rock-hits 0))
          (format "5a/5b. Arena anchor-TH rock clear vs live macro guard failed: arena=~a live=~a" arena-rock-hits live-rock-hits)))

(let ()
  (define tower (hasheq 'tag 50 'type 'unknown 'unit-type-id 882 'x 72.0 'y 70.0
                        'hp 400.0 'max-hp 400.0))
  (define bane (hasheq 'tag 51 'type 'baneling 'x 68.0 'y 70.0 'hp 30.0))
  (define roach (hasheq 'tag 52 'type 'roach 'x 66.0 'y 70.0 'hp 145.0))
  (define air-only (hasheq 'tag 53 'type 'corruptor 'x 65.0 'y 70.0 'hp 200.0))
  (define enemies
    (for/list ([i (in-range 3)])
      (hasheq 'tag (+ 60 i) 'type 'marine 'x 73.0 'y (+ 69.5 (* i 0.5)) 'hp 45.0)))
  (define (orders target wave)
    (for/list ([d (in-list (plan-destructible-rocks-and-rockslides
                            (list bane roach air-only) (list target) wave))])
      (list (MapElementDirective-kind d) (MapElementDirective-actor-tag d))))
  (check! (equal? (orders tower '()) '((pre-damage-rockslide-tower 52)))
          "Only reusable ground attackers may prepare an intact tower")
  (check! (equal? (orders tower enemies) '((trigger-rockslide-trap 52)))
          "A real trap still fires without sacrificing a Baneling")
  (check! (equal? (orders (hash-set tower 'unit-type-id 747) '()) '((clear-destructible-rocks 52)))
          "Fallen tower debris can be cleared like ordinary rocks")
  (check! (equal? (orders (hash-set tower 'unit-type-id 602) '()) '())
          "Walkable bricks are never collapse targets")
  (check! (equal? (orders (hash-set* tower 'x 69.0 'hp 5.0) '()) '((avoid-enemy-rockslide-zone 51)
                                                                   (avoid-enemy-rockslide-zone 52)))
          "Banelings remain eligible for rockslide evacuation"))

(printf "l89-transport-nydus-test: ~a passed, ~a failed\n" pass-count fail-count)
(unless (= fail-count 0)
  (exit 1))
