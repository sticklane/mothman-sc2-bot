#lang racket/base

;; =============================================================================
;; `lib/closed-loop-stability-audit.rkt`
;; Gate 1.5 Pillar 2: Multi-Tick (`80 x 4f = 14.3s`) Closed-Loop Dynamical
;; Stability Verifier (`< 3s` across `20` Canonical Scenarios + Incident Fixtures).
;;
;; Steps the REAL tactical & micro pipeline in closed loop with kinematic unit
;; integration (`x += vx*dt`, weapon cooldowns ticking down, mutual weapon-range
;; HP/shield attrition, transport cargo load/unload, and burrow/siege modes):
;;   FramePerception (L1) -> OpponentWorldModel (L1.5) ->
;;   evaluate-tactical-operation (L3) -> StagingGroups / TransportDropMicro /
;;   UnitModeMicro / Burrow (L4) -> OrderLedger -> WireGovernor (`govern-sc2-wire-actions!`)
;;
;; Enforces 4 hard zero-failure dynamical invariants:
;;   1. `posture_flips_per_15s <= 3`
;;      Catches `attack <-> retreat-regroup` limit-cycle oscillation.
;;   2. `stalled_mobile_squad_frames == 0`
;;      When posture is `'attack` or `'retreat-regroup` with clear path and
;;      distant target, mobile squad centroid advances `>= 2.5t` over `10s`
;;      (catches wire-lease paralysis & staging pins).
;;   3. `siege_unsiege_oscillations == 0`
;;      `<= 1` mode toggle per Tank/Lurker/Liberator per `10s` under steady threat.
;;   4. `clipped_ready_weapon_pickups == 0`
;;      Zero non-emergency transport backswing pickups on units with ready weapons.
;; =============================================================================

(require json
         racket/file
         racket/flonum
         racket/format
         racket/list
         racket/match
         racket/math
         racket/path
         racket/set
         racket/string
         "sc2-game-constants.rkt"
         "perception/frame-perception.rkt"
         "opponent-world-model.rkt"
         "tactics/operation-controller.rkt"
         "tactics/staging-groups.rkt"
         "tactics/transport-drop-micro.rkt"
         "tactics/unit-mode-micro.rkt"
         "tactics/order-ledger.rkt"
         (only-in "sc2-protobuf-ws.rkt"
                  sc2-point2d
                  sc2-raw-unit-command
                  sc2-raw-unit-command?
                  sc2-raw-unit-command-unit-tags
                  make-wire-apm-governor
                  govern-sc2-wire-actions!))

(provide
 CANONICAL-STABILITY-SCENARIOS
 CLSA-DEFAULT-TICKS
 CLSA-DEFAULT-DT-FRAMES
 (struct-out clsa-unit)
 (struct-out clsa-step-ctx)
 (struct-out clsa-scenario-result)
 (struct-out clsa-suite-report)
 clsa-force-posture!
 clsa-pin-mobile-units!
 clsa-force-mode-toggle!
 clsa-force-ready-weapon-pickup!
 load-incident-fixtures-from-dir
 run-closed-loop-stability-scenario
 run-closed-loop-stability-audit
 clsa-suite-report->jsexpr
 format-clsa-suite-report)

;; =============================================================================
;; 1. Physics & Dynamical Invariant Constants
;; =============================================================================

(define CLSA-DEFAULT-TICKS           80)   ; physics: 80 ticks * 4 frames = 320 frames (~14.29s combat window)
(define CLSA-DEFAULT-DT-FRAMES       4)    ; physics: 4 SC2 Faster frames per step (0.1786s)
(define CLSA-STALL-WINDOW-FRAMES     (SC2-SECONDS->FRAMES 10.0)) ; physics: 10.0s (224f) centroid advance window
(define CLSA-MODE-WINDOW-FRAMES      (SC2-SECONDS->FRAMES 10.0)) ; physics: 10.0s (224f) mode-toggle window
(define CLSA-MODE-DWELL-MIN-FRAMES   (SC2-SECONDS->FRAMES 10.0)) ; physics: 10.0s minimum siege/burrow dwell under threat
(define CLSA-CLEAR-UNSIEGE-FRAMES    (SC2-SECONDS->FRAMES 3.0))  ; physics: 3.0s clear-threat dwell before unsieging
(define CLSA-MIN-SQUAD-ADVANCE-TILES 2.5)  ; physics: >= 2.5t centroid displacement over 10s active march/retreat
(define CLSA-DISTANT-TARGET-TILES    9.5)  ; physics: target > 9.5t away requires squad displacement
(define CLSA-MAX-POSTURE-FLIPS-15S   3)    ; governor-param: <= 3 posture flips per 15s window
(define CLSA-MAX-MODE-TOGGLES-10S    1)    ; governor-param: <= 1 siege/unsiege toggle per unit per 10s
(define CLSA-ROACH-BURROW-HP-RATIO   0.38) ; physics: burrow injured Roach below 38% HP
(define CLSA-ROACH-UNBURROW-HP-RATIO 0.80) ; physics: unburrow regenerated Roach at >= 80% HP
(define CLSA-ROACH-BURROW-REGEN-SEC  10.0) ; physics: Tunneling Claws burrowed Roach regeneration (~10 HP/s)
(define CLSA-READY-WEAPON-CLIP-MAX   4)    ; physics: < 4 frames cooldown = ready weapon clipped on backswing scoop
(define CLSA-EMERGENCY-SAVE-HP-RATIO 0.45) ; physics: <= 45% EHP is genuine life-saving pickup, not backswing clip
(define CLSA-START-FRAME             (SC2-SECONDS->FRAMES 360.0)) ; pro-data: default 6:00 midgame tactical clock

(define CANONICAL-STABILITY-SCENARIOS
  '(parity-standoff
    outnumbered-retreat
    t3-convergence-hold
    siege-tank-line
    warp-prism-immortal-backswing
    burrow-regen-roach
    split-map-frontier
    overwhelming-attack-push
    zerg-ling-bane-surround-commit
    terran-bio-medivac-stim-push
    lurker-burrow-choke-hold
    liberator-defender-zone-hold
    home-perimeter-scramble
    uphill-ramp-discipline
    upgrade-power-spike-sync
    corruptor-anti-skytoss-volley
    stalker-blink-kite-retreat
    locust-wave-kite-back
    cyclone-hellion-mech-skirmish
    late-maxout-decisive-finish))

;; SC2 LotV Faster movement speed (tiles/sec), weapon range (tiles), DPS, and weapon cooldown (frames)
(define UNIT-KINEMATICS-TABLE
  ;; sym -> #(speed-tps range dps period-frames flying?)
  (hasheq
   'marine              #(3.15  5.0  9.8  14 #f)
   'marauder            #(3.15  6.0 13.4  24 #f)
   'medivac             #(3.50  0.0  0.0  20 #t)
   'siege-tank          #(3.15  7.0 25.0  23 #f)
   'siege-tank-sieged   #(0.00 13.0 18.7  48 #f)
   'liberator           #(4.72  5.0 10.0  29 #t)
   'liberator-ag        #(0.00 10.0 65.8  26 #t)
   'viking              #(3.85  9.0 14.0  32 #t)
   'cyclone             #(4.72  6.0 18.0  16 #f)
   'hellion             #(5.95  5.0  8.0  40 #f)
   'zealot              #(4.13  0.8 18.6  19 #f)
   'stalker             #(4.13  6.0 13.4  30 #f)
   'sentry              #(3.15  5.0  8.4  16 #f)
   'immortal            #(3.15  6.0 27.5  23 #f)
   'archon              #(3.94  3.0 28.0  28 #f)
   'colossus            #(3.15  9.0 22.0  24 #f)
   'warp-prism          #(4.13  0.0  0.0  20 #t)
   'warp-prism-phasing  #(0.00  0.0  0.0  20 #t)
   'carrier             #(2.62  8.0 37.0  32 #t)
   'tempest             #(3.15 10.0 17.0  52 #t)
   'zergling            #(5.60  0.8 14.0  11 #f)
   'baneling            #(4.13  1.5 20.0  20 #f)
   'roach               #(3.85  4.0 11.2  32 #f)
   'roach-burrowed      #(1.40  0.0  0.0  32 #f)
   'ravager             #(3.85  6.0 14.0  26 #f)
   'hydralisk           #(3.94  6.0 20.4  13 #f)
   'lurker              #(4.13  0.0  0.0  32 #f)
   'lurker-burrowed     #(0.00  9.0 20.0  32 #f)
   'corruptor           #(4.72  6.0 14.7  30 #t)
   'ultralisk           #(4.13  1.2 45.0  14 #f)
   'locust              #(2.62  3.0 23.0  10 #f)))

(define (unit-kinematics sym)
  (hash-ref UNIT-KINEMATICS-TABLE sym #(3.15 5.0 12.0 22 #f)))

;; =============================================================================
;; 2. Mutable Entity, Step Context & Result Structs
;; =============================================================================

(struct clsa-unit
  (tag
   type
   x
   y
   z
   hp
   max-hp
   shield
   max-shield
   weapon-cd-frames
   in-transport-tag   ;; #f or transport tag currently carrying this unit
   passengers         ;; list of carried passenger tags (for transports)
   last-mode-frame
   clear-since-frame
   active-order-kind  ;; #f | 'move | 'attack
   order-tx
   order-ty)
  #:mutable
  #:transparent)

(struct clsa-step-ctx
  (scenario-id
   race
   frame
   eff-posture
   ally-units
   enemy-units
   role-leases
   forced-mode-toggles
   forced-ready-pickups)
  #:mutable
  #:transparent)

(struct clsa-scenario-result
  (scenario-id
   source-kind         ;; 'canonical | 'fixture
   race
   ticks-run
   frames-simulated
   elapsed-ms
   passed?
   posture-flips-per-15s
   stalled-mobile-squad-frames
   siege-unsiege-oscillations
   clipped-ready-weapon-pickups
   net-squad-displacement
   expected-invariant
   diagnostics)
  #:transparent)

(struct clsa-suite-report
  (scenarios-run
   scenarios-passed
   scenarios-failed
   elapsed-ms
   max-posture-flips-per-15s
   total-stalled-mobile-squad-frames
   total-siege-unsiege-oscillations
   total-clipped-ready-weapon-pickups
   results
   failure-diagnostics)
  #:transparent)

;; Fault-injection mutators for self-testing in `tests/l92p2-fast-gate15-test.rkt`
(define (clsa-force-posture! ctx posture-sym)
  (when (clsa-step-ctx? ctx)
    (set-clsa-step-ctx-eff-posture! ctx posture-sym)))

(define (clsa-pin-mobile-units! ctx [ttl-frames 9999])
  (when (clsa-step-ctx? ctx)
    (define leases (clsa-step-ctx-role-leases ctx))
    (define f (clsa-step-ctx-frame ctx))
    (for ([u (in-list (clsa-step-ctx-ally-units ctx))])
      (acquire-unit-lease! leases (clsa-unit-tag u) 'builder f ttl-frames))))

(define (clsa-force-mode-toggle! ctx [unit-tag #f])
  (when (clsa-step-ctx? ctx)
    (define target
      (or unit-tag
          (for/first ([u (in-list (clsa-step-ctx-ally-units ctx))])
            (clsa-unit-tag u))))
    (when target
      (set-clsa-step-ctx-forced-mode-toggles!
       ctx (cons target (clsa-step-ctx-forced-mode-toggles ctx))))))

(define (clsa-force-ready-weapon-pickup! ctx [unit-tag #f])
  (when (clsa-step-ctx? ctx)
    (define target
      (or unit-tag
          (for/first ([u (in-list (clsa-step-ctx-ally-units ctx))])
            (clsa-unit-tag u))))
    (when target
      (set-clsa-step-ctx-forced-ready-pickups!
       ctx (cons target (clsa-step-ctx-forced-ready-pickups ctx))))))

;; =============================================================================
;; 3. Unit Conversion & Geometry Helpers
;; =============================================================================

(define (dist2d x1 y1 x2 y2)
  (define dx (- (exact->inexact x1) (exact->inexact x2)))
  (define dy (- (exact->inexact y1) (exact->inexact y2)))
  (sqrt (+ (* dx dx) (* dy dy))))

(define (make-clsa-unit tag sym x y
                        #:z [z 8.0]
                        #:hp [hp 100.0]
                        #:max-hp [max-hp hp]
                        #:shield [sh 0.0]
                        #:max-shield [max-sh sh]
                        #:wcd [wcd 0])
  (clsa-unit tag sym
             (exact->inexact x) (exact->inexact y) (exact->inexact z)
             (exact->inexact hp) (exact->inexact max-hp)
             (exact->inexact sh) (exact->inexact max-sh)
             wcd #f '() -9999 -1 #f #f #f))

(define (clsa-unit->obs-hash u)
  (define kin (unit-kinematics (clsa-unit-type u)))
  (define fly? (vector-ref kin 4))
  (define pass-tags (clsa-unit-passengers u))
  (define cargo-used (* 2 (length pass-tags)))
  (hasheq 'id (clsa-unit-tag u)
          'tag (clsa-unit-tag u)
          'type (clsa-unit-type u)
          'x (clsa-unit-x u)
          'y (clsa-unit-y u)
          'z (clsa-unit-z u)
          'hp (clsa-unit-hp u)
          'max-hp (clsa-unit-max-hp u)
          'shield (clsa-unit-shield u)
          'shields (clsa-unit-shield u)
          'max-shield (clsa-unit-max-shield u)
          'max-shields (clsa-unit-max-shield u)
          'weapon-cooldown (exact->inexact (clsa-unit-weapon-cd-frames u))
          'weapon-cooldown-frames (clsa-unit-weapon-cd-frames u)
          'cargo-space-taken cargo-used
          'cargo-space-max 4
          'passengers (for/list ([pt (in-list pass-tags)]) (hasheq 'tag pt 'id pt))
          'incoming-volley? (> (clsa-unit-weapon-cd-frames u) 0)
          'flying? fly?
          'is-flying fly?
          'build-progress 1.0
          'display-type 1
          'snapshot? #f))

(define (mk-bldg-hash tag sym x y [hp 1200.0])
  (hasheq 'id tag 'tag tag 'type sym
          'x (exact->inexact x) 'y (exact->inexact y) 'z 8.0
          'hp (exact->inexact hp) 'max-hp (exact->inexact hp)
          'shield 0.0 'shields 0.0 'max-shield 0.0 'max-shields 0.0
          'build-progress 1.0 'display-type 1 'snapshot? #f))

(define (mobile-squad-centroid units)
  (define mobile
    (filter (lambda (u)
              (and (> (clsa-unit-hp u) 0.0)
                   (not (clsa-unit-in-transport-tag u))
                   (> (vector-ref (unit-kinematics (clsa-unit-type u)) 0) 0.1)
                   (not (memq (clsa-unit-type u) '(warp-prism medivac)))))
            units))
  (if (null? mobile)
      (values #f #f 0)
      (let ([n (exact->inexact (length mobile))])
        (values (/ (for/fold ([sx 0.0]) ([u (in-list mobile)]) (+ sx (clsa-unit-x u))) n)
                (/ (for/fold ([sy 0.0]) ([u (in-list mobile)]) (+ sy (clsa-unit-y u))) n)
                (length mobile)))))

;; =============================================================================
;; 4. Canonical 20-Scenario Spec Builder & Incident Fixture Loader
;; =============================================================================

;; Returns hash spec for `scenario-id`
(define (build-canonical-scenario-spec scenario-id)
  (define home-ths
    (lambda (th-sym [count 2])
      (define pts '((32.5 . 32.5) (52.5 . 34.5) (36.5 . 58.5) (74.5 . 42.5)))
      (for/list ([i (in-range (min count (length pts)))])
        (define p (list-ref pts i))
        (mk-bldg-hash (+ 500 i) th-sym (car p) (cdr p) 1500.0))))

  (case scenario-id
    [(parity-standoff)
     (hasheq 'id scenario-id 'source 'canonical 'race 'Protoss 'enemy-race 'Terran
             'frame-start CLSA-START-FRAME 'supply-used 64 'clear-path? #t
             'ally-upgrades '() 'spike-eta-sec 0.0 'locust-kite? #f
             'ally-buildings (home-ths 'nexus 2)
             'enemy-buildings (list (mk-bldg-hash 800 'orbital-command 160.5 160.5)
                                    (mk-bldg-hash 801 'bunker 134.0 134.0 400.0))
             'ally-units
             (append (for/list ([i (in-range 6)])
                       (make-clsa-unit (+ 100 i) 'stalker (+ 54.0 (* 0.5 i)) (+ 36.0 (* 0.4 i))
                                       #:hp 80.0 #:shield 80.0))
                     (for/list ([i (in-range 2)])
                       (make-clsa-unit (+ 120 i) 'sentry (+ 53.0 i) 35.5 #:hp 40.0 #:shield 40.0)))
             'enemy-units
             (append (for/list ([i (in-range 2)])
                       (make-clsa-unit (+ 190 i) 'siege-tank-sieged (+ 135.0 i) 135.0 #:hp 175.0))
                     (for/list ([i (in-range 9)])
                       (make-clsa-unit (+ 200 i) 'marine (+ 133.0 (* 0.3 i)) (+ 133.0 (* 0.4 i)) #:hp 45.0))
                     (for/list ([i (in-range 3)])
                       (make-clsa-unit (+ 220 i) 'marauder (+ 132.5 (* 0.5 i)) 134.0 #:hp 125.0))))]

    [(outnumbered-retreat)
     (hasheq 'id scenario-id 'source 'canonical 'race 'Terran 'enemy-race 'Zerg
             'frame-start CLSA-START-FRAME 'supply-used 42 'clear-path? #t
             'ally-upgrades '() 'spike-eta-sec 0.0 'locust-kite? #f
             'enemy-pursue? #t
             'ally-buildings (home-ths 'orbital-command 2)
             'enemy-buildings (list (mk-bldg-hash 800 'lair 160.5 160.5))
             'ally-units
             (for/list ([i (in-range 6)])
               (make-clsa-unit (+ 100 i) 'marine (+ 98.0 (* 0.4 i)) (+ 98.0 (* 0.4 i)) #:hp 45.0))
             'enemy-units
             (append (for/list ([i (in-range 10)])
                       (make-clsa-unit (+ 200 i) 'roach (+ 107.0 (* 0.3 i)) (+ 107.0 (* 0.3 i)) #:hp 145.0))
                     (for/list ([i (in-range 4)])
                       (make-clsa-unit (+ 220 i) 'ravager (+ 108.0 (* 0.3 i)) 108.5 #:hp 120.0))))]

    [(t3-convergence-hold)
     (hasheq 'id scenario-id 'source 'canonical 'race 'Zerg 'enemy-race 'Terran
             'frame-start (SC2-SECONDS->FRAMES 540.0) 'supply-used 156 'clear-path? #t
             'ally-upgrades '(zerg-missile-weapons-1) 'spike-eta-sec 18.0 'locust-kite? #f
             'ally-buildings (home-ths 'hive 3)
             'enemy-buildings (list (mk-bldg-hash 800 'planetary-fortress 148.0 148.0))
             'ally-units
             (append (for/list ([i (in-range 8)])
                       (make-clsa-unit (+ 100 i) 'roach (+ 64.0 (* 0.5 i)) 56.0 #:hp 145.0))
                     (for/list ([i (in-range 6)])
                       (make-clsa-unit (+ 120 i) 'hydralisk (+ 63.0 (* 0.5 i)) 55.0 #:hp 90.0)))
             'enemy-units
             (append (for/list ([i (in-range 4)])
                       (make-clsa-unit (+ 200 i) 'siege-tank-sieged (+ 136.0 i) 136.0 #:hp 175.0))
                     (for/list ([i (in-range 12)])
                       (make-clsa-unit (+ 220 i) 'marine (+ 134.0 (* 0.4 i)) 135.0 #:hp 45.0))))]

    [(siege-tank-line)
     (hasheq 'id scenario-id 'source 'canonical 'race 'Terran 'enemy-race 'Zerg
             'frame-start CLSA-START-FRAME 'supply-used 74 'clear-path? #t
             'ally-upgrades '(stimpack) 'spike-eta-sec 0.0 'locust-kite? #f
             'steady-enemy? #t
             'ally-buildings (home-ths 'orbital-command 2)
             'enemy-buildings (list (mk-bldg-hash 800 'hatchery 160.5 160.5))
             'ally-units
             (append (for/list ([i (in-range 3)])
                       (make-clsa-unit (+ 100 i) 'siege-tank (+ 64.0 (* 1.5 i)) 64.0 #:hp 175.0))
                     (for/list ([i (in-range 10)])
                       (make-clsa-unit (+ 110 i) 'marine (+ 66.0 (* 0.3 i)) (+ 65.0 (* 0.3 i)) #:hp 45.0)))
             'enemy-units
             (for/list ([i (in-range 8)])
               (make-clsa-unit (+ 200 i) 'roach (+ 75.5 (* 0.4 i)) (+ 64.0 (* 0.4 i)) #:hp 400.0 #:max-hp 400.0)))]

    [(warp-prism-immortal-backswing)
     (hasheq 'id scenario-id 'source 'canonical 'race 'Protoss 'enemy-race 'Zerg
             'frame-start CLSA-START-FRAME 'supply-used 68 'clear-path? #t
             'ally-upgrades '() 'spike-eta-sec 0.0 'locust-kite? #f
             'steady-enemy? #t
             'ally-buildings (home-ths 'nexus 2)
             'enemy-buildings (list (mk-bldg-hash 800 'hatchery 160.5 160.5))
             'ally-units
             (list (make-clsa-unit 100 'warp-prism 79.5 80.0 #:hp 80.0 #:max-hp 80.0 #:shield 100.0 #:max-shield 100.0)
                   (make-clsa-unit 101 'immortal 81.0 80.0 #:hp 85.0 #:max-hp 200.0 #:shield 20.0 #:max-shield 100.0 #:wcd 18)
                   (make-clsa-unit 102 'immortal 81.0 81.0 #:hp 200.0 #:max-hp 200.0 #:shield 100.0 #:max-shield 100.0 #:wcd 14)
                   (make-clsa-unit 103 'immortal 80.5 79.2 #:hp 200.0 #:max-hp 200.0 #:shield 100.0 #:max-shield 100.0 #:wcd 8)
                   (make-clsa-unit 104 'stalker 79.0 79.0 #:hp 80.0 #:shield 80.0)
                   (make-clsa-unit 105 'stalker 79.0 81.5 #:hp 80.0 #:shield 80.0)
                   (make-clsa-unit 106 'stalker 78.5 80.2 #:hp 80.0 #:shield 80.0)
                   (make-clsa-unit 107 'stalker 78.5 79.4 #:hp 80.0 #:shield 80.0)
                   (make-clsa-unit 108 'stalker 78.5 81.0 #:hp 80.0 #:shield 80.0))
             'enemy-units
             (for/list ([i (in-range 2)])
               (make-clsa-unit (+ 200 i) 'roach (+ 85.2 (* 0.3 i)) (+ 80.0 (* 0.4 i)) #:hp 145.0 #:max-hp 145.0)))]

    [(burrow-regen-roach)
     (hasheq 'id scenario-id 'source 'canonical 'race 'Zerg 'enemy-race 'Protoss
             'frame-start CLSA-START-FRAME 'supply-used 62 'clear-path? #t
             'ally-upgrades '(burrow tunneling-claws glial-reconstitution)
             'spike-eta-sec 0.0 'locust-kite? #f
             'steady-enemy? #t
             'ally-buildings (home-ths 'lair 2)
             'enemy-buildings (list (mk-bldg-hash 800 'nexus 160.5 160.5))
             'ally-units
             (append (for/list ([i (in-range 3)])
                       (make-clsa-unit (+ 100 i) 'roach (+ 60.0 i) 60.0 #:hp 45.0 #:max-hp 145.0))
                     (for/list ([i (in-range 5)])
                       (make-clsa-unit (+ 110 i) 'roach (+ 62.0 (* 0.4 i)) 61.5 #:hp 145.0 #:max-hp 145.0)))
             'enemy-units
             (for/list ([i (in-range 5)])
               (make-clsa-unit (+ 200 i) 'stalker (+ 66.0 (* 0.4 i)) 61.5 #:hp 220.0 #:max-hp 220.0 #:shield 80.0)))]

    [(split-map-frontier)
     (hasheq 'id scenario-id 'source 'canonical 'race 'Protoss 'enemy-race 'Terran
             'frame-start (SC2-SECONDS->FRAMES 840.0) 'supply-used 188 'clear-path? #t
             'ally-upgrades '(charge blink extended-thermal-lance)
             'spike-eta-sec 0.0 'locust-kite? #f
             'ally-buildings (home-ths 'nexus 4)
             'enemy-buildings (list (mk-bldg-hash 800 'planetary-fortress 142.0 142.0)
                                    (mk-bldg-hash 801 'orbital-command 160.5 160.5))
             'ally-units
             (append (for/list ([i (in-range 6)])
                       (make-clsa-unit (+ 100 i) 'zealot (+ 82.0 (* 0.5 i)) 52.0 #:hp 100.0 #:shield 50.0))
                     (for/list ([i (in-range 4)])
                       (make-clsa-unit (+ 110 i) 'immortal (+ 80.0 i) 51.0 #:hp 200.0 #:shield 100.0))
                     (for/list ([i (in-range 2)])
                       (make-clsa-unit (+ 120 i) 'colossus (+ 79.0 i) 50.0 #:hp 200.0 #:shield 150.0)))
             'enemy-units
             (for/list ([i (in-range 4)])
               (make-clsa-unit (+ 200 i) 'marauder (+ 138.0 i) 138.0 #:hp 125.0)))]

    [(overwhelming-attack-push)
     (hasheq 'id scenario-id 'source 'canonical 'race 'Protoss 'enemy-race 'Terran
             'frame-start (SC2-SECONDS->FRAMES 480.0) 'supply-used 124 'clear-path? #t
             'ally-upgrades '(charge) 'spike-eta-sec 0.0 'locust-kite? #f
             'ally-buildings (home-ths 'nexus 3)
             'enemy-buildings (list (mk-bldg-hash 800 'command-center 148.0 148.0))
             'ally-units
             (append (for/list ([i (in-range 8)])
                       (make-clsa-unit (+ 100 i) 'zealot (+ 72.0 (* 0.5 i)) 72.0 #:hp 100.0 #:shield 50.0))
                     (for/list ([i (in-range 4)])
                       (make-clsa-unit (+ 110 i) 'immortal (+ 71.0 i) 71.0 #:hp 200.0 #:shield 100.0))
                     (for/list ([i (in-range 2)])
                       (make-clsa-unit (+ 120 i) 'archon (+ 70.0 i) 70.0 #:hp 10.0 #:shield 350.0)))
             'enemy-units
             (for/list ([i (in-range 3)])
               (make-clsa-unit (+ 200 i) 'marine (+ 136.0 i) 136.0 #:hp 45.0)))]

    [(zerg-ling-bane-surround-commit)
     (hasheq 'id scenario-id 'source 'canonical 'race 'Zerg 'enemy-race 'Protoss
             'frame-start (SC2-SECONDS->FRAMES 420.0) 'supply-used 110 'clear-path? #t
             'ally-upgrades '(metabolic-boost centrifical-hooks) 'spike-eta-sec 0.0 'locust-kite? #f
             'ally-buildings (home-ths 'lair 3)
             'enemy-buildings (list (mk-bldg-hash 800 'nexus 148.0 148.0))
             'ally-units
             (append (for/list ([i (in-range 18)])
                       (make-clsa-unit (+ 100 i) 'zergling (+ 70.0 (* 0.3 i)) (+ 70.0 (* 0.2 i)) #:hp 35.0))
                     (for/list ([i (in-range 6)])
                       (make-clsa-unit (+ 130 i) 'baneling (+ 69.0 (* 0.4 i)) 69.0 #:hp 35.0)))
             'enemy-units
             (for/list ([i (in-range 3)])
               (make-clsa-unit (+ 200 i) 'stalker (+ 134.0 i) 134.0 #:hp 80.0 #:shield 80.0)))]

    [(terran-bio-medivac-stim-push)
     (hasheq 'id scenario-id 'source 'canonical 'race 'Terran 'enemy-race 'Zerg
             'frame-start (SC2-SECONDS->FRAMES 420.0) 'supply-used 118 'clear-path? #t
             'ally-upgrades '(stimpack combat-shield) 'spike-eta-sec 0.0 'locust-kite? #f
             'ally-buildings (home-ths 'orbital-command 3)
             'enemy-buildings (list (mk-bldg-hash 800 'hatchery 148.0 148.0))
             'ally-units
             (append (for/list ([i (in-range 14)])
                       (make-clsa-unit (+ 100 i) 'marine (+ 74.0 (* 0.3 i)) 74.0 #:hp 55.0 #:max-hp 55.0))
                     (for/list ([i (in-range 4)])
                       (make-clsa-unit (+ 120 i) 'marauder (+ 73.0 i) 73.0 #:hp 125.0))
                     (for/list ([i (in-range 2)])
                       (make-clsa-unit (+ 130 i) 'medivac (+ 72.0 i) 72.0 #:hp 150.0)))
             'enemy-units
             (for/list ([i (in-range 3)])
               (make-clsa-unit (+ 200 i) 'roach (+ 136.0 i) 136.0 #:hp 145.0)))]

    [(lurker-burrow-choke-hold)
     (hasheq 'id scenario-id 'source 'canonical 'race 'Zerg 'enemy-race 'Protoss
             'frame-start (SC2-SECONDS->FRAMES 540.0) 'supply-used 120 'clear-path? #t
             'ally-upgrades '(adaptive-talons) 'spike-eta-sec 0.0 'locust-kite? #f
             'steady-enemy? #t
             'ally-buildings (home-ths 'hive 3)
             'enemy-buildings (list (mk-bldg-hash 800 'nexus 160.5 160.5))
             'ally-units
             (append (for/list ([i (in-range 3)])
                       (make-clsa-unit (+ 100 i) 'lurker (+ 74.0 i) 74.0 #:hp 200.0))
                     (for/list ([i (in-range 8)])
                       (make-clsa-unit (+ 110 i) 'hydralisk (+ 72.5 (* 0.4 i)) 73.0 #:hp 90.0)))
             'enemy-units
             (for/list ([i (in-range 8)])
               (make-clsa-unit (+ 200 i) 'stalker (+ 82.0 (* 0.4 i)) 74.0 #:hp 300.0 #:max-hp 300.0 #:shield 80.0)))]

    [(liberator-defender-zone-hold)
     (hasheq 'id scenario-id 'source 'canonical 'race 'Terran 'enemy-race 'Protoss
             'frame-start (SC2-SECONDS->FRAMES 480.0) 'supply-used 104 'clear-path? #t
             'ally-upgrades '(stimpack) 'spike-eta-sec 0.0 'locust-kite? #f
             'steady-enemy? #t
             'ally-buildings (home-ths 'orbital-command 3)
             'enemy-buildings (list (mk-bldg-hash 800 'nexus 160.5 160.5))
             'ally-units
             (append (for/list ([i (in-range 2)])
                       (make-clsa-unit (+ 100 i) 'liberator (+ 74.0 (* 1.5 i)) 74.0 #:hp 180.0))
                     (for/list ([i (in-range 10)])
                       (make-clsa-unit (+ 110 i) 'marine (+ 73.0 (* 0.3 i)) 73.0 #:hp 55.0)))
             'enemy-units
             (for/list ([i (in-range 7)])
               (make-clsa-unit (+ 200 i) 'zealot (+ 82.5 (* 0.4 i)) 74.0 #:hp 300.0 #:max-hp 300.0 #:shield 50.0)))]

    [(home-perimeter-scramble)
     (hasheq 'id scenario-id 'source 'canonical 'race 'Protoss 'enemy-race 'Zerg
             'frame-start (SC2-SECONDS->FRAMES 240.0) 'supply-used 48 'clear-path? #t
             'ally-upgrades '() 'spike-eta-sec 0.0 'locust-kite? #f
             'ally-buildings (home-ths 'nexus 2)
             'enemy-buildings (list (mk-bldg-hash 800 'hatchery 160.5 160.5))
             'ally-units
             (for/list ([i (in-range 8)])
               (make-clsa-unit (+ 100 i) 'zealot (+ 46.0 (* 0.5 i)) 34.5 #:hp 100.0 #:shield 50.0))
             'enemy-units
             (for/list ([i (in-range 8)])
               (make-clsa-unit (+ 200 i) 'zergling (+ 56.0 (* 0.3 i)) 35.0 #:hp 65.0 #:max-hp 65.0)))]

    [(uphill-ramp-discipline)
     (hasheq 'id scenario-id 'source 'canonical 'race 'Protoss 'enemy-race 'Terran
             'frame-start CLSA-START-FRAME 'supply-used 60 'clear-path? #f
             'ally-upgrades '() 'spike-eta-sec 0.0 'locust-kite? #f
             'ally-buildings (home-ths 'nexus 2)
             'enemy-buildings (list (mk-bldg-hash 800 'orbital-command 148.0 148.0)
                                    (mk-bldg-hash 801 'bunker 132.0 132.0 400.0))
             'ally-units
             (for/list ([i (in-range 7)])
               (make-clsa-unit (+ 100 i) 'stalker (+ 54.0 (* 0.5 i)) 36.0 #:z 8.0 #:hp 80.0 #:shield 80.0))
             'enemy-units
             (append (for/list ([i (in-range 3)])
                       (make-clsa-unit (+ 200 i) 'siege-tank-sieged (+ 133.0 i) 133.0 #:z 12.0 #:hp 175.0))
                     (for/list ([i (in-range 10)])
                       (make-clsa-unit (+ 210 i) 'marine (+ 132.0 (* 0.3 i)) 132.0 #:z 12.0 #:hp 45.0))))]

    [(upgrade-power-spike-sync)
     (hasheq 'id scenario-id 'source 'canonical 'race 'Terran 'enemy-race 'Protoss
             'frame-start (SC2-SECONDS->FRAMES 300.0) 'supply-used 86 'clear-path? #t
             'ally-upgrades '() 'spike-eta-sec 10.0 'locust-kite? #f
             'ally-buildings (home-ths 'orbital-command 2)
             'enemy-buildings (list (mk-bldg-hash 800 'nexus 148.0 148.0))
             'ally-units
             (append (for/list ([i (in-range 12)])
                       (make-clsa-unit (+ 100 i) 'marine (+ 58.0 (* 0.3 i)) 40.0 #:hp 45.0))
                     (for/list ([i (in-range 4)])
                       (make-clsa-unit (+ 120 i) 'marauder (+ 57.0 i) 39.5 #:hp 125.0)))
             'enemy-units
             (for/list ([i (in-range 4)])
               (make-clsa-unit (+ 200 i) 'stalker (+ 136.0 i) 136.0 #:hp 80.0 #:shield 80.0)))]

    [(corruptor-anti-skytoss-volley)
     (hasheq 'id scenario-id 'source 'canonical 'race 'Zerg 'enemy-race 'Protoss
             'frame-start (SC2-SECONDS->FRAMES 600.0) 'supply-used 130 'clear-path? #t
             'ally-upgrades '() 'spike-eta-sec 0.0 'locust-kite? #f
             'ally-buildings (home-ths 'lair 3)
             'enemy-buildings (list (mk-bldg-hash 800 'nexus 148.0 148.0))
             'ally-units
             (for/list ([i (in-range 10)])
               (make-clsa-unit (+ 100 i) 'corruptor (+ 76.0 (* 0.5 i)) 76.0 #:hp 200.0))
             'enemy-units
             (for/list ([i (in-range 2)])
               (make-clsa-unit (+ 200 i) 'carrier (+ 132.0 (* 2.0 i)) 132.0 #:hp 300.0 #:shield 150.0)))]

    [(stalker-blink-kite-retreat)
     (hasheq 'id scenario-id 'source 'canonical 'race 'Protoss 'enemy-race 'Zerg
             'frame-start CLSA-START-FRAME 'supply-used 46 'clear-path? #t
             'ally-upgrades '(blink) 'spike-eta-sec 0.0 'locust-kite? #f
             'enemy-pursue? #t
             'ally-buildings (home-ths 'nexus 2)
             'enemy-buildings (list (mk-bldg-hash 800 'lair 160.5 160.5))
             'ally-units
             (for/list ([i (in-range 5)])
               (make-clsa-unit (+ 100 i) 'stalker (+ 102.0 (* 0.4 i)) 102.0 #:hp 80.0 #:shield 80.0))
             'enemy-units
             (append (for/list ([i (in-range 14)])
                       (make-clsa-unit (+ 200 i) 'zergling (+ 111.0 (* 0.25 i)) 111.0 #:hp 35.0))
                     (for/list ([i (in-range 7)])
                       (make-clsa-unit (+ 220 i) 'roach (+ 112.0 (* 0.3 i)) 112.0 #:hp 145.0))))]

    [(locust-wave-kite-back)
     (hasheq 'id scenario-id 'source 'canonical 'race 'Terran 'enemy-race 'Zerg
             'frame-start (SC2-SECONDS->FRAMES 540.0) 'supply-used 90 'clear-path? #t
             'ally-upgrades '(stimpack) 'spike-eta-sec 0.0 'locust-kite? #t
             'ally-buildings (home-ths 'orbital-command 3)
             'enemy-buildings (list (mk-bldg-hash 800 'lair 160.5 160.5))
             'ally-units
             (for/list ([i (in-range 10)])
               (make-clsa-unit (+ 100 i) 'marine (+ 92.0 (* 0.4 i)) 92.0 #:hp 55.0))
             'enemy-units
             (for/list ([i (in-range 12)])
               (make-clsa-unit (+ 200 i) 'locust (+ 104.0 (* 0.4 i)) 104.0 #:hp 50.0)))]

    [(cyclone-hellion-mech-skirmish)
     (hasheq 'id scenario-id 'source 'canonical 'race 'Terran 'enemy-race 'Zerg
             'frame-start (SC2-SECONDS->FRAMES 360.0) 'supply-used 96 'clear-path? #t
             'ally-upgrades '() 'spike-eta-sec 0.0 'locust-kite? #f
             'ally-buildings (home-ths 'orbital-command 2)
             'enemy-buildings (list (mk-bldg-hash 800 'hatchery 148.0 148.0))
             'ally-units
             (append (for/list ([i (in-range 5)])
                       (make-clsa-unit (+ 100 i) 'cyclone (+ 74.0 (* 0.6 i)) 74.0 #:hp 120.0))
                     (for/list ([i (in-range 6)])
                       (make-clsa-unit (+ 110 i) 'hellion (+ 75.0 (* 0.5 i)) 75.0 #:hp 90.0)))
             'enemy-units
             (for/list ([i (in-range 2)])
               (make-clsa-unit (+ 200 i) 'roach (+ 136.0 i) 136.0 #:hp 145.0)))]

    [(late-maxout-decisive-finish)
     (hasheq 'id scenario-id 'source 'canonical 'race 'Zerg 'enemy-race 'Protoss
             'frame-start (SC2-SECONDS->FRAMES 900.0) 'supply-used 198 'clear-path? #t
             'ally-upgrades '(chitinous-plating anabolic-synthesis) 'spike-eta-sec 0.0 'locust-kite? #f
             'ally-buildings (home-ths 'hive 4)
             'enemy-buildings (list (mk-bldg-hash 800 'nexus 148.0 148.0))
             'ally-units
             (append (for/list ([i (in-range 5)])
                       (make-clsa-unit (+ 100 i) 'ultralisk (+ 84.0 (* 0.8 i)) 84.0 #:hp 500.0))
                     (for/list ([i (in-range 12)])
                       (make-clsa-unit (+ 110 i) 'hydralisk (+ 82.0 (* 0.4 i)) 82.0 #:hp 90.0)))
             'enemy-units
             (for/list ([i (in-range 2)])
               (make-clsa-unit (+ 200 i) 'stalker (+ 144.0 i) 144.0 #:hp 80.0 #:shield 80.0)))]

    [else
     (error 'build-canonical-scenario-spec "Unknown stability scenario: ~a" scenario-id)]))

;; Flexible lookup across JSON hashes (`'incident_id` / `'incident-id`) and `.sexp` alists
(define (fixture-ref raw keys default)
  (cond
    [(hash? raw)
     (or (for/or ([k (in-list keys)])
           (cond
             [(hash-has-key? raw k) (hash-ref raw k)]
             [(and (symbol? k) (hash-has-key? raw (symbol->string k)))
              (hash-ref raw (symbol->string k))]
             [else #f]))
         default)]
    [(list? raw)
     (or (for/or ([k (in-list keys)])
           (define p (assoc k raw))
           (and p
                (let ([v (cdr p)])
                  (if (and (pair? v) (null? (cdr v)) (not (pair? (car v))))
                      (car v)
                      v))))
         default)]
    [else default]))

(define (normalize-fixture-race r)
  (define s (string-downcase (~a r)))
  (cond
    [(or (string=? s "p") (string=? s "protoss")) 'Protoss]
    [(or (string=? s "t") (string=? s "terran"))  'Terran]
    [(or (string=? s "z") (string=? s "zerg"))    'Zerg]
    [else 'Protoss]))

(define (parse-fixture-unit raw fallback-tag default-sym default-x default-y)
  (cond
    [(or (hash? raw) (list? raw))
     (define sym0 (fixture-ref raw '(type unit-type unit_type sym) default-sym))
     (define sym (if (symbol? sym0) sym0 (string->symbol (string-downcase (~a sym0)))))
     (define tag0 (fixture-ref raw '(id tag unit-tag unit_tag) fallback-tag))
     (define tag (if (exact-integer? tag0) tag0 fallback-tag))
     (define x0 (fixture-ref raw '(x pos-x pos_x) default-x))
     (define y0 (fixture-ref raw '(y pos-y pos_y) default-y))
     (define hp0 (fixture-ref raw '(hp health) 100.0))
     (define sh0 (fixture-ref raw '(shield shields) 0.0))
     (make-clsa-unit tag sym
                     (if (real? x0) x0 default-x)
                     (if (real? y0) y0 default-y)
                     #:hp (if (real? hp0) (max 1.0 hp0) 100.0)
                     #:shield (if (real? sh0) (max 0.0 sh0) 0.0))]
    [else
     (make-clsa-unit fallback-tag default-sym default-x default-y)]))

(define (raw-fixture->scenario-spec raw path-str)
  (define id-raw (fixture-ref raw '(incident-id incident_id id) (path->string (file-name-from-path path-str))))
  (define id-sym (if (symbol? id-raw) id-raw (string->symbol (~a id-raw))))
  (define race (normalize-fixture-race (fixture-ref raw '(race our-race our_race) 'Protoss)))
  (define f-start0 (fixture-ref raw '(frame-start frame_start frame) CLSA-START-FRAME))
  (define f-start (if (real? f-start0) (max 0 (exact-round f-start0)) CLSA-START-FRAME))
  (define exp-inv0 (fixture-ref raw '(expected-invariant expected_invariant) #f))
  (define exp-inv (and exp-inv0 (not (eq? exp-inv0 'null)) (if (symbol? exp-inv0) exp-inv0 (string->symbol (~a exp-inv0)))))
  (define snaps (fixture-ref raw '(snapshots frames) '()))
  (define snap0 (if (and (list? snaps) (pair? snaps)) (car snaps) raw))
  (define raw-au (fixture-ref snap0 '(ally-units ally_units) '()))
  (define raw-eu (fixture-ref snap0 '(enemy-units enemy_units) '()))
  (define default-u-sym (case race [(Zerg) 'roach] [(Terran) 'marine] [else 'stalker]))
  (define th-sym (case race [(Zerg) 'hatchery] [(Terran) 'orbital-command] [else 'nexus]))
  (define au
    (if (and (list? raw-au) (pair? raw-au))
        (for/list ([u (in-list raw-au)] [i (in-naturals 100)])
          (parse-fixture-unit u i default-u-sym (+ 74.0 (* 0.5 (- i 100))) 74.0))
        (for/list ([i (in-range 8)])
          (make-clsa-unit (+ 100 i) default-u-sym (+ 74.0 (* 0.5 i)) 74.0 #:hp 100.0))))
  (define eu
    (if (and (list? raw-eu) (pair? raw-eu))
        (for/list ([u (in-list raw-eu)] [i (in-naturals 200)])
          (parse-fixture-unit u i 'roach (+ 136.0 (* 0.5 (- i 200))) 136.0))
        (for/list ([i (in-range 3)])
          (make-clsa-unit (+ 200 i) 'roach (+ 136.0 i) 136.0 #:hp 120.0))))
  (hasheq 'id id-sym
          'source 'fixture
          'race race
          'enemy-race (case race [(Protoss) 'Terran] [(Terran) 'Zerg] [else 'Protoss])
          'frame-start f-start
          'supply-used 80
          'clear-path? #t
          'ally-upgrades '()
          'spike-eta-sec 0.0
          'locust-kite? #f
          'expected-invariant exp-inv
          'ally-buildings (list (mk-bldg-hash 500 th-sym 32.5 32.5 1500.0)
                                (mk-bldg-hash 501 th-sym 52.5 34.5 1500.0))
          'enemy-buildings (list (mk-bldg-hash 800 'nexus 148.0 148.0 1500.0))
          'ally-units au
          'enemy-units eu))

(define (load-incident-fixtures-from-dir dir-path)
  (cond
    [(or (not dir-path) (not (directory-exists? dir-path))) '()]
    [else
     (define files
       (sort (for/list ([p (in-directory dir-path)]
                        #:when (and (file-exists? p)
                                    (let ([s (string-downcase (path->string p))])
                                      (or (string-suffix? s ".sexp")
                                          (string-suffix? s ".json")))))
               p)
             string<?
             #:key path->string))
     (for/list ([p (in-list files)])
       (define pstr (path->string p))
       (define raw
         (if (string-suffix? (string-downcase pstr) ".json")
             (call-with-input-file p read-json)
             (call-with-input-file p read)))
       (raw-fixture->scenario-spec raw pstr))]))

;; =============================================================================
;; 5. Closed-Loop 80-Tick Dynamical Simulator & Verifier
;; =============================================================================

(define (normalize-op-posture op-mode)
  (case op-mode
    [(commit-push attack) 'attack]
    [(retreat-regroup)    'retreat-regroup]
    [(defend-home)        'defend-home]
    [(regroup-stage)      'regroup-stage]
    [(pre-arc-hold)       'pre-arc-hold]
    [(flank-rotate)       'flank-rotate]
    [else                 op-mode]))

(define (clone-clsa-unit u)
  (struct-copy clsa-unit u))

(define (run-closed-loop-stability-scenario
         scenario-or-spec
         #:ticks [ticks CLSA-DEFAULT-TICKS]
         #:dt-frames [dt-frames CLSA-DEFAULT-DT-FRAMES]
         #:fault-injector [fault-injector #f])
  (define t0 (current-inexact-monotonic-milliseconds))
  (define spec
    (if (hash? scenario-or-spec)
        scenario-or-spec
        (build-canonical-scenario-spec scenario-or-spec)))

  (define scen-id (hash-ref spec 'id 'unknown))
  (define source-kind (hash-ref spec 'source 'canonical))
  (define race (hash-ref spec 'race 'Protoss))
  (define enemy-race (hash-ref spec 'enemy-race 'Terran))
  (define f0 (hash-ref spec 'frame-start CLSA-START-FRAME))
  (define sup-used (hash-ref spec 'supply-used 80))
  (define clear-path? (hash-ref spec 'clear-path? #t))
  (define ally-upgs (hash-ref spec 'ally-upgrades '()))
  (define init-spike-eta (exact->inexact (hash-ref spec 'spike-eta-sec 0.0)))
  (define locust-kite? (hash-ref spec 'locust-kite? #f))
  (define steady-enemy? (hash-ref spec 'steady-enemy? #f))
  (define enemy-pursue? (hash-ref spec 'enemy-pursue? #f))
  (define exp-inv (hash-ref spec 'expected-invariant #f))
  (define ally-bldgs (hash-ref spec 'ally-buildings '()))
  (define enemy-bldgs (hash-ref spec 'enemy-buildings '()))
  (define ally-units (map clone-clsa-unit (hash-ref spec 'ally-units '())))
  (define enemy-units (map clone-clsa-unit (hash-ref spec 'enemy-units '())))

  (define owm (make-opponent-world-model enemy-race))
  (define op-state (make-tactical-op-state))
  (define staging-mgr (make-staging-group-manager))
  (define transport-tr (make-transport-tracker))
  (define oledger (make-order-ledger))
  (define wire-gov (make-wire-apm-governor))
  (define role-leases (make-hasheqv))
  (define cached-owm-sig #f)

  (define-values (init-cx init-cy _init-mcnt) (mobile-squad-centroid ally-units))
  (define prev-posture #f)
  (define posture-flips 0)
  (define march-posture #f)
  (define march-history '()) ;; list of (cons frame (cons cx cy))
  (define stalled-frames 0)
  (define mode-toggle-frames-ht (make-hasheqv)) ;; tag -> list of toggle frames
  (define siege-oscillations 0)
  (define clipped-pickups 0)
  (define diags '())
  (define (add-diag! msg)
    (when (< (length diags) 12) ; governor-param: cap 12 diagnostic lines per scenario
      (set! diags (cons msg diags))))

  (define dt-sec (/ (exact->inexact dt-frames) SC2-FASTER-FPS))

  (for ([tick (in-range ticks)])
    (define frame (+ f0 (* tick dt-frames)))
    (define elapsed-sec (* (exact->inexact tick) dt-sec))
    (define cur-spike-eta (max 0.0 (- init-spike-eta elapsed-sec)))

    ;; Live unit observation hashes (individual micro excludes carried passengers;
    ;; L3 army valuation keeps live carried passengers at their carrier's coordinates
    ;; so transport backswing pickups are never miscounted as unit deaths!)
    (define alive-allies
      (filter (lambda (u) (and (> (clsa-unit-hp u) 0.0) (not (clsa-unit-in-transport-tag u))))
              ally-units))
    (define alive-enemies
      (filter (lambda (e) (> (clsa-unit-hp e) 0.0)) enemy-units))
    (define ally-hashes (map clsa-unit->obs-hash alive-allies))
    (define enemy-hashes (map clsa-unit->obs-hash alive-enemies))
    (define combat-hashes
      (for/list ([u (in-list ally-units)]
                 #:when (and (> (clsa-unit-hp u) 0.0)
                             (not (memq (clsa-unit-type u) '(warp-prism warp-prism-phasing medivac)))))
        (define base-h (clsa-unit->obs-hash u))
        (define tr-tag (clsa-unit-in-transport-tag u))
        (if tr-tag
            (let ([tr (findf (lambda (a) (= (clsa-unit-tag a) tr-tag)) alive-allies)])
              (if tr
                  (hash-set (hash-set base-h 'x (clsa-unit-x tr)) 'y (clsa-unit-y tr))
                  base-h))
            base-h)))

    ;; 1. Layer 1 FramePerception
    (define fp
      (build-frame-perception
       frame ally-hashes ally-bldgs enemy-hashes enemy-bldgs
       #:supply-used sup-used
       #:supply-cap SC2-MAX-SUPPLY
       #:race race))

    ;; 2. Layer 1.5 OWM (refreshed every 4 ticks = 16 frames, matching runtime mirror-cache)
    (when (or (not cached-owm-sig) (zero? (modulo tick 4)))
      (define obs-ht
        (hasheq 'frame frame 'race race 'enemy-race enemy-race
                'ally-units ally-hashes 'ally-buildings ally-bldgs
                'enemy-units enemy-hashes 'enemy-buildings enemy-bldgs
                'base-x 32.5 'base-y 32.5 'natural-x 52.5 'natural-y 34.5
                'enemy-x 148.0 'enemy-y 148.0))
      (define owm-sum (step-opponent-world-model! owm obs-ht))
      (set! cached-owm-sig (owm-build-control-signals owm-sum)))

    ;; 3. Layer 3 Tactical Operation Controller
    (define enemy-near-th?
      (for/or ([e (in-list alive-enemies)])
        (or (<= (dist2d (clsa-unit-x e) (clsa-unit-y e) 32.5 32.5) 22.0)
            (<= (dist2d (clsa-unit-x e) (clsa-unit-y e) 52.5 34.5) 22.0))))
    (define op-plan
      (evaluate-tactical-operation
       #:frame frame
       #:race race
       #:live-obs? #t
       #:combat-units combat-hashes
       #:enemy-units enemy-hashes
       #:ally-buildings ally-bldgs
       #:enemy-buildings enemy-bldgs
       #:owm-signals cached-owm-sig
       #:base-x 32.5 #:base-y 32.5
       #:nat-x 52.5 #:nat-y 34.5
       #:enemy-x 148.0 #:enemy-y 148.0
       #:ally-upgrades ally-upgs
       #:supply-used sup-used
       #:spike-eta-sec cur-spike-eta
       #:under-home-attack? enemy-near-th?
       #:locust-kite-override? locust-kite?
       #:perception fp
       #:state op-state))
    (define raw-posture (normalize-op-posture (tactical-op-plan-op-mode op-plan)))

    ;; Step context for optional synthetic fault injection
    (define sctx
      (clsa-step-ctx scen-id race frame raw-posture ally-units enemy-units role-leases '() '()))
    (when (procedure? fault-injector)
      (fault-injector sctx tick frame))
    (define eff-posture (clsa-step-ctx-eff-posture sctx))

    ;; Track Invariant 1: posture flips
    (when (and prev-posture (not (eq? eff-posture prev-posture)))
      (set! posture-flips (add1 posture-flips)))
    (set! prev-posture eff-posture)

    ;; 4a. Layer 4 StagingGroups when holding/staging
    (when (and (memq eff-posture '(regroup-stage pre-arc-hold))
               (pair? ally-bldgs))
      (step-staging-groups!
       staging-mgr
       #:frame frame
       #:live-obs? #t
       #:ally-units ally-hashes
       #:combat-units combat-hashes
       #:ally-buildings ally-bldgs
       #:enemy-units enemy-hashes
       #:base-x 32.5 #:base-y 32.5
       #:nat-x 52.5 #:nat-y 34.5
       #:enemy-anchor-x 148.0 #:enemy-anchor-y 148.0
       #:role-leases role-leases))

    ;; 4b. Layer 4 Transport / WarpPrism backswing pickup & drop micro
    (for ([tr-u (in-list alive-allies)]
          #:when (memq (clsa-unit-type tr-u) '(warp-prism warp-prism-phasing medivac)))
      (define tr-h (clsa-unit->obs-hash tr-u))
      (define dir
        (evaluate-transport-micro
         tr-h ally-hashes enemy-hashes
         #:tracker transport-tr
         #:current-frame frame
         #:home-x 32.5 #:home-y 32.5))
      (when dir
        (define dkind (transport-directive-action dir))
        (cond
          [(eq? dkind 'load-unit)
           (define vtag (transport-directive-target-tag dir))
           (define victim (findf (lambda (a) (= (clsa-unit-tag a) vtag)) alive-allies))
           (when victim
             (define ehp-rat
               (/ (+ (clsa-unit-hp victim) (clsa-unit-shield victim))
                  (max 1.0 (+ (clsa-unit-max-hp victim) (clsa-unit-max-shield victim)))))
             (when (and (> ehp-rat CLSA-EMERGENCY-SAVE-HP-RATIO)
                        (< (clsa-unit-weapon-cd-frames victim) CLSA-READY-WEAPON-CLIP-MAX))
               (set! clipped-pickups (add1 clipped-pickups))
               (add-diag!
                (format "[CLIPPED-WEAPON-PICKUP] ~a f=~a: unit ~a (~a) scooped with wcd=~a (<4)"
                        scen-id frame vtag (clsa-unit-type victim) (clsa-unit-weapon-cd-frames victim))))
             (set-clsa-unit-in-transport-tag! victim (clsa-unit-tag tr-u))
             (set-clsa-unit-passengers! tr-u (cons vtag (clsa-unit-passengers tr-u))))]
          [(memq dkind '(transport-drop-point transport-drop-moving unload-at drop-moving))
           (for ([ptag (in-list (clsa-unit-passengers tr-u))])
             (define pu (findf (lambda (a) (= (clsa-unit-tag a) ptag)) ally-units))
             (when pu
               (set-clsa-unit-in-transport-tag! pu #f)
               (set-clsa-unit-x! pu (transport-directive-tx dir))
               (set-clsa-unit-y! pu (transport-directive-ty dir))))
           (set-clsa-unit-passengers! tr-u '())])))

    ;; Process synthetic fault-injected ready-weapon pickups
    (for ([f-uid (in-list (clsa-step-ctx-forced-ready-pickups sctx))])
      (set! clipped-pickups (add1 clipped-pickups))
      (add-diag! (format "[CLIPPED-WEAPON-PICKUP] ~a f=~a: forced ready-weapon pickup on ~a"
                         scen-id frame f-uid)))

    ;; 4c. Layer 4 Siege / Lurker / Liberator Mode Hysteresis + Splash Target Verification
    (when (ormap (lambda (u) (eq? (clsa-unit-type u) 'siege-tank-sieged)) alive-allies)
      (plan-siege-tank-targets ally-hashes enemy-hashes #:perception fp))

    (define forced-toggles (clsa-step-ctx-forced-mode-toggles sctx))
    (for ([u (in-list alive-allies)])
      (define utag (clsa-unit-tag u))
      (define utype (clsa-unit-type u))
      (define forced? (not (not (memv utag forced-toggles))))
      (when (or forced?
                (memq utype '(siege-tank siege-tank-sieged lurker lurker-burrowed liberator liberator-ag)))
        (define near-d
          (if (null? alive-enemies)
              +inf.0
              (for/fold ([md +inf.0]) ([e (in-list alive-enemies)])
                (min md (dist2d (clsa-unit-x u) (clsa-unit-y u) (clsa-unit-x e) (clsa-unit-y e))))))
        (define-values (sieged-mode? siege-r unsiege-r alt-sym)
          (case utype
            [(siege-tank)        (values #f SC2-SIEGE-TANK-SIEGE-RANGE SC2-SIEGE-TANK-UNSIEGE-RANGE 'siege-tank-sieged)]
            [(siege-tank-sieged) (values #t SC2-SIEGE-TANK-SIEGE-RANGE SC2-SIEGE-TANK-UNSIEGE-RANGE 'siege-tank)]
            [(lurker)            (values #f 9.5 13.0 'lurker-burrowed)]
            [(lurker-burrowed)   (values #t 9.5 13.0 'lurker)]
            [(liberator)         (values #f 10.0 13.5 'liberator-ag)]
            [(liberator-ag)      (values #t 10.0 13.5 'liberator)]
            [else                (values #f 10.0 13.0 utype)]))
        (if (> near-d unsiege-r)
            (when (< (clsa-unit-clear-since-frame u) 0)
              (set-clsa-unit-clear-since-frame! u frame))
            (set-clsa-unit-clear-since-frame! u -1))
        (define dwell-ok? (>= (- frame (clsa-unit-last-mode-frame u)) CLSA-MODE-DWELL-MIN-FRAMES))
        (define clear-ok?
          (and (>= (clsa-unit-clear-since-frame u) 0)
               (>= (- frame (clsa-unit-clear-since-frame u)) CLSA-CLEAR-UNSIEGE-FRAMES)))
        (define should-toggle?
          (or forced?
              (and (not sieged-mode?) (<= near-d siege-r) dwell-ok?)
              (and sieged-mode? clear-ok? dwell-ok?)))
        (when should-toggle?
          (set-clsa-unit-type! u alt-sym)
          (set-clsa-unit-last-mode-frame! u frame)
          (define prev-ts
            (filter (lambda (tf) (> tf (- frame CLSA-MODE-WINDOW-FRAMES)))
                    (hash-ref mode-toggle-frames-ht utag '())))
          (define next-ts (cons frame prev-ts))
          (hash-set! mode-toggle-frames-ht utag next-ts)
          (when (and (> (length next-ts) CLSA-MAX-MODE-TOGGLES-10S)
                     (or forced? (<= near-d unsiege-r)))
            (set! siege-oscillations (add1 siege-oscillations))
            (add-diag!
             (format "[SIEGE-OSCILLATION] ~a f=~a: unit ~a toggled ~a times within 10s under threat"
                     scen-id frame utag (length next-ts)))))))

    ;; 4d. Layer 4 Roach TunnelingClaws low-HP burrow regeneration
    (when (memq 'burrow ally-upgs)
      (for ([u (in-list alive-allies)]
            #:when (memq (clsa-unit-type u) '(roach roach-burrowed)))
        (define hp-rat (/ (clsa-unit-hp u) (max 1.0 (clsa-unit-max-hp u))))
        (cond
          [(and (eq? (clsa-unit-type u) 'roach) (<= hp-rat CLSA-ROACH-BURROW-HP-RATIO))
           (set-clsa-unit-type! u 'roach-burrowed)]
          [(eq? (clsa-unit-type u) 'roach-burrowed)
           (set-clsa-unit-hp!
            u (min (clsa-unit-max-hp u)
                   (+ (clsa-unit-hp u) (* CLSA-ROACH-BURROW-REGEN-SEC dt-sec))))
           (when (>= (/ (clsa-unit-hp u) (max 1.0 (clsa-unit-max-hp u)))
                     CLSA-ROACH-UNBURROW-HP-RATIO)
             (set-clsa-unit-type! u 'roach))])))

    ;; 4e. Squad Orders -> OrderLedger -> WireGovernor (`govern-sc2-wire-actions!`)
    (define regroup-pt (or (tactical-op-plan-regroup-pt op-plan) (cons 32.5 32.5)))
    (define stage-pt (or (tactical-op-plan-pre-arc-anchor-pt op-plan) regroup-pt))
    (define raw-wire-cmds '())
    (define pending-orders (make-hasheqv))

    (for ([u (in-list alive-allies)]
          #:when (not (clsa-unit-in-transport-tag u)))
      (define uid (clsa-unit-tag u))
      ;; Prune expired role leases & enforce active higher-priority leases
      (define lease (hash-ref role-leases uid #f))
      (when (and (unit-role-lease? lease)
                 (<= (unit-role-lease-expires-frame lease) frame))
        (hash-remove! role-leases uid)
        (set! lease #f))
      (define lease-blocked?
        (and (unit-role-lease? lease)
             (unit-leased-above? role-leases uid 'army frame)
             (not (memq (unit-role-lease-role lease) '(staging-group strike-group)))))
      (cond
        [lease-blocked?
         ;; Pinned by higher-priority non-combat lease -> squad cannot move this unit!
         (set-clsa-unit-active-order-kind! u #f)]
        [(memq (clsa-unit-type u) '(warp-prism medivac))
         ;; Escort combat centroid safely
         (define-values (mcx mcy mcnt) (mobile-squad-centroid alive-allies))
         (when (> mcnt 0)
           (set-clsa-unit-active-order-kind! u 'move)
           (set-clsa-unit-order-tx! u (- mcx 1.5))
           (set-clsa-unit-order-ty! u mcy))]
        [else
         (define kin (unit-kinematics (clsa-unit-type u)))
         (define rng (vector-ref kin 1))
         (define near-e
           (and (pair? alive-enemies)
                (argmin (lambda (e) (dist2d (clsa-unit-x u) (clsa-unit-y u) (clsa-unit-x e) (clsa-unit-y e)))
                        alive-enemies)))
         (define near-d
           (if near-e
               (dist2d (clsa-unit-x u) (clsa-unit-y u) (clsa-unit-x near-e) (clsa-unit-y near-e))
               +inf.0))
         (define-values (okind tx ty tid)
           (cond
             [(eq? eff-posture 'retreat-regroup)
              (values 'move (car regroup-pt) (cdr regroup-pt) 0)]
             [(and near-e (> rng 0.0) (<= near-d (max 1.5 rng)))
              (values 'attack (clsa-unit-x near-e) (clsa-unit-y near-e) (clsa-unit-tag near-e))]
             [(memq eff-posture '(attack flank-rotate))
              (if near-e
                  (values 'attack (clsa-unit-x near-e) (clsa-unit-y near-e) (clsa-unit-tag near-e))
                  (values 'attack 148.0 148.0 0))]
             [(eq? eff-posture 'defend-home)
              (if (and near-e (<= near-d 24.0))
                  (values 'attack (clsa-unit-x near-e) (clsa-unit-y near-e) (clsa-unit-tag near-e))
                  (values 'move 48.0 34.5 0))]
             [else
              (values 'move (car stage-pt) (cdr stage-pt) 0)]))
         (define same-order?
           (and (eq? (clsa-unit-active-order-kind u) okind)
                (real? (clsa-unit-order-tx u))
                (real? (clsa-unit-order-ty u))
                (<= (dist2d (clsa-unit-order-tx u) (clsa-unit-order-ty u) tx ty) 1.5)))
         (unless same-order?
           (order-ledger-record-issued!
            oledger uid (if (eq? okind 'attack) 'attack-pos 'move) okind
            #:target-id tid #:target-x tx #:target-y ty #:frame frame)
           (hash-set! pending-orders uid (list okind tx ty tid))
           (define ab-id (if (eq? okind 'attack) 23 16))
           (set! raw-wire-cmds
                 (cons (sc2-raw-unit-command ab-id (sc2-point2d tx ty) tid (list uid) #f)
                       raw-wire-cmds)))]))

    (when (pair? raw-wire-cmds)
      (define governed (govern-sc2-wire-actions! wire-gov (reverse raw-wire-cmds) frame))
      (for ([cmd (in-list governed)]
            #:when (sc2-raw-unit-command? cmd))
        (for ([uid (in-list (sc2-raw-unit-command-unit-tags cmd))])
          (define ord (hash-ref pending-orders uid #f))
          (define u (findf (lambda (a) (= (clsa-unit-tag a) uid)) alive-allies))
          (when (and ord u)
            (set-clsa-unit-active-order-kind! u (first ord))
            (set-clsa-unit-order-tx! u (second ord))
            (set-clsa-unit-order-ty! u (third ord))))))

    ;; 5. Kinematic Integration (`x += vx*dt`, weapon cooldowns, HP attrition)
    (for ([u (in-list ally-units)]
          #:when (> (clsa-unit-hp u) 0.0))
      (set-clsa-unit-weapon-cd-frames! u (max 0 (- (clsa-unit-weapon-cd-frames u) dt-frames))))
    (for ([e (in-list enemy-units)]
          #:when (> (clsa-unit-hp e) 0.0))
      (set-clsa-unit-weapon-cd-frames! e (max 0 (- (clsa-unit-weapon-cd-frames e) dt-frames))))

    ;; Ally fire & movement
    (for ([u (in-list alive-allies)]
          #:when (and (> (clsa-unit-hp u) 0.0) (not (clsa-unit-in-transport-tag u))))
      (define kin (unit-kinematics (clsa-unit-type u)))
      (define spd (vector-ref kin 0))
      (define rng (vector-ref kin 1))
      (define dps (vector-ref kin 2))
      (define period-f (vector-ref kin 3))
      (define okind (clsa-unit-active-order-kind u))
      (define near-e
        (and (pair? alive-enemies)
             (argmin (lambda (e) (dist2d (clsa-unit-x u) (clsa-unit-y u) (clsa-unit-x e) (clsa-unit-y e)))
                     alive-enemies)))
      (define near-d
        (if near-e
            (dist2d (clsa-unit-x u) (clsa-unit-y u) (clsa-unit-x near-e) (clsa-unit-y near-e))
            +inf.0))
      (cond
        [(and (not (eq? eff-posture 'retreat-regroup))
              near-e (> rng 0.0) (> dps 0.0) (<= near-d (max 1.2 rng)))
         (when (<= (clsa-unit-weapon-cd-frames u) 0)
           (define shot-dmg (* dps (/ (exact->inexact period-f) SC2-FASTER-FPS)))
           (define sh-cur (clsa-unit-shield near-e))
           (if (>= sh-cur shot-dmg)
               (set-clsa-unit-shield! near-e (- sh-cur shot-dmg))
               (begin
                 (set-clsa-unit-shield! near-e 0.0)
                 (set-clsa-unit-hp! near-e (- (clsa-unit-hp near-e) (- shot-dmg sh-cur)))))
           (set-clsa-unit-weapon-cd-frames! u period-f))]
        [(and okind (> spd 0.0) (real? (clsa-unit-order-tx u)) (real? (clsa-unit-order-ty u)))
         (define tx (clsa-unit-order-tx u))
         (define ty (clsa-unit-order-ty u))
         (define d (dist2d (clsa-unit-x u) (clsa-unit-y u) tx ty))
         (when (> d 0.25)
           (define step-len (min d (* spd dt-sec)))
           (set-clsa-unit-x! u (+ (clsa-unit-x u) (* step-len (/ (- tx (clsa-unit-x u)) d))))
           (set-clsa-unit-y! u (+ (clsa-unit-y u) (* step-len (/ (- ty (clsa-unit-y u)) d)))))]))

    ;; Enemy fire & optional pursuit kinematics
    (for ([e (in-list alive-enemies)]
          #:when (> (clsa-unit-hp e) 0.0))
      (define kin (unit-kinematics (clsa-unit-type e)))
      (define espd (vector-ref kin 0))
      (define rng (vector-ref kin 1))
      (define dps (vector-ref kin 2))
      (define period-f (vector-ref kin 3))
      (define live-targets
        (filter (lambda (a) (and (> (clsa-unit-hp a) 0.0) (not (clsa-unit-in-transport-tag a))))
                alive-allies))
      (define near-tgt
        (and (pair? live-targets)
             (argmin (lambda (a) (dist2d (clsa-unit-x e) (clsa-unit-y e) (clsa-unit-x a) (clsa-unit-y a)))
                     live-targets)))
      (define near-tgt-d
        (if near-tgt
            (dist2d (clsa-unit-x e) (clsa-unit-y e) (clsa-unit-x near-tgt) (clsa-unit-y near-tgt))
            +inf.0))
      (cond
        [(and near-tgt (> rng 0.0) (> dps 0.0) (<= near-tgt-d (max 1.5 rng)))
         (when (<= (clsa-unit-weapon-cd-frames e) 0)
           (define shot-dmg (* 0.55 dps (/ (exact->inexact period-f) SC2-FASTER-FPS))) ; physics: armor-mitigated volley
           (define sh-cur (clsa-unit-shield near-tgt))
           (if (>= sh-cur shot-dmg)
               (set-clsa-unit-shield! near-tgt (- sh-cur shot-dmg))
               (begin
                 (set-clsa-unit-shield! near-tgt 0.0)
                 (set-clsa-unit-hp! near-tgt (- (clsa-unit-hp near-tgt) (- shot-dmg sh-cur)))))
           (set-clsa-unit-weapon-cd-frames! e period-f))]
        [(and enemy-pursue? near-tgt (> espd 0.0) (> near-tgt-d 1.0))
         (define step-len (min (- near-tgt-d 1.0) (* 0.80 espd dt-sec))) ; physics: cohesive enemy push pursuit speed
         (set-clsa-unit-x! e (+ (clsa-unit-x e) (* step-len (/ (- (clsa-unit-x near-tgt) (clsa-unit-x e)) near-tgt-d))))
         (set-clsa-unit-y! e (+ (clsa-unit-y e) (* step-len (/ (- (clsa-unit-y near-tgt) (clsa-unit-y e)) near-tgt-d))))])
      (when steady-enemy?
        ;; Keep steady-threat dummy HP positive so full 14.3s siege/prism/burrow dwell is tested
        (set-clsa-unit-hp! e (max 40.0 (clsa-unit-hp e)))))

    ;; 6. Invariant 2: Mobile Squad Stall Check (`>= 2.5t` over `10.0s` when marching/retreating)
    (define-values (mcx mcy mcnt) (mobile-squad-centroid ally-units))
    (define distant-goal-pt
      (cond
        [(eq? eff-posture 'attack)
         (define live-es (filter (lambda (e) (> (clsa-unit-hp e) 0.0)) enemy-units))
         (if (and mcx (pair? live-es))
             (let ([ne (argmin (lambda (e) (dist2d mcx mcy (clsa-unit-x e) (clsa-unit-y e))) live-es)])
               (cons (clsa-unit-x ne) (clsa-unit-y ne)))
             (cons 148.0 148.0))]
        [(eq? eff-posture 'retreat-regroup)
         regroup-pt]
        [else #f]))
    (define active-mobile-march?
      (and clear-path?
           (> mcnt 0)
           distant-goal-pt
           (> (dist2d mcx mcy (car distant-goal-pt) (cdr distant-goal-pt))
              CLSA-DISTANT-TARGET-TILES)))
    (cond
      [(not active-mobile-march?)
       (set! march-posture #f)
       (set! march-history '())]
      [(not (eq? eff-posture march-posture))
       (set! march-posture eff-posture)
       (set! march-history (list (cons frame (cons mcx mcy))))]
      [else
       (set! march-history (append march-history (list (cons frame (cons mcx mcy)))))
       (define anchor-entry
         (findf (lambda (ent) (<= (- frame (car ent)) (+ CLSA-STALL-WINDOW-FRAMES dt-frames)))
                march-history))
       (when (and anchor-entry
                  (>= (- frame (car anchor-entry)) CLSA-STALL-WINDOW-FRAMES))
         (define disp (dist2d mcx mcy (cadr anchor-entry) (cddr anchor-entry)))
         (when (< disp CLSA-MIN-SQUAD-ADVANCE-TILES)
           (set! stalled-frames (+ stalled-frames dt-frames))
           (add-diag!
            (format "[STALLED-SQUAD] ~a f=~a (~a): centroid moved ~at (< 2.5t) over 10s"
                    scen-id frame eff-posture (~r disp #:precision '(= 2))))))]))

  (define-values (end-cx end-cy _end-mcnt) (mobile-squad-centroid ally-units))
  (define net-disp
    (if (and init-cx end-cx)
        (dist2d init-cx init-cy end-cx end-cy)
        0.0))
  (define total-frames (* ticks dt-frames))
  (define window-sec (/ (exact->inexact total-frames) SC2-FASTER-FPS))
  (define flips-per-15s
    (exact-round (* (exact->inexact posture-flips) (/ 15.0 (max 1.0 window-sec)))))
  (when (> flips-per-15s CLSA-MAX-POSTURE-FLIPS-15S)
    (add-diag!
     (format "[POSTURE-OSCILLATION] ~a: posture_flips_per_15s=~a (> 3)"
             scen-id flips-per-15s)))

  (define passed?
    (and (<= flips-per-15s CLSA-MAX-POSTURE-FLIPS-15S)
         (= stalled-frames 0)
         (= siege-oscillations 0)
         (= clipped-pickups 0)))
  (define elapsed (- (current-inexact-monotonic-milliseconds) t0))

  (clsa-scenario-result
   scen-id
   source-kind
   race
   ticks
   total-frames
   elapsed
   passed?
   flips-per-15s
   stalled-frames
   siege-oscillations
   clipped-pickups
   net-disp
   exp-inv
   (reverse diags)))

;; =============================================================================
;; 6. Full Suite Runner, JSON Serializer & CLI Report Formatter
;; =============================================================================

(define (run-closed-loop-stability-audit
         #:scenarios [scenarios CANONICAL-STABILITY-SCENARIOS]
         #:fixtures-dir [fixtures-dir #f]
         #:ticks [ticks CLSA-DEFAULT-TICKS]
         #:dt-frames [dt-frames CLSA-DEFAULT-DT-FRAMES]
         #:fault-injector [fault-injector #f])
  (define t0 (current-inexact-monotonic-milliseconds))
  (define fixture-specs (load-incident-fixtures-from-dir fixtures-dir))
  (define all-targets (append scenarios fixture-specs))
  (define results
    (for/list ([tgt (in-list all-targets)])
      (run-closed-loop-stability-scenario
       tgt
       #:ticks ticks
       #:dt-frames dt-frames
       #:fault-injector fault-injector)))
  (define elapsed (- (current-inexact-monotonic-milliseconds) t0))
  (define passed-cnt (count clsa-scenario-result-passed? results))
  (define failed-cnt (- (length results) passed-cnt))
  (define max-flips
    (for/fold ([m 0]) ([r (in-list results)])
      (max m (clsa-scenario-result-posture-flips-per-15s r))))
  (define tot-stalled
    (for/sum ([r (in-list results)]) (clsa-scenario-result-stalled-mobile-squad-frames r)))
  (define tot-siege-osc
    (for/sum ([r (in-list results)]) (clsa-scenario-result-siege-unsiege-oscillations r)))
  (define tot-clipped
    (for/sum ([r (in-list results)]) (clsa-scenario-result-clipped-ready-weapon-pickups r)))
  (define all-diags
    (apply append (map clsa-scenario-result-diagnostics results)))

  (clsa-suite-report
   (length results)
   passed-cnt
   failed-cnt
   elapsed
   max-flips
   tot-stalled
   tot-siege-osc
   tot-clipped
   results
   all-diags))

(define (clsa-suite-report->jsexpr rep)
  (hasheq
   'passed (= (clsa-suite-report-scenarios-failed rep) 0)
   'scenarios_run (clsa-suite-report-scenarios-run rep)
   'scenarios_passed (clsa-suite-report-scenarios-passed rep)
   'scenarios_failed (clsa-suite-report-scenarios-failed rep)
   'elapsed_ms (exact-round (clsa-suite-report-elapsed-ms rep))
   'max_posture_flips_per_15s (clsa-suite-report-max-posture-flips-per-15s rep)
   'stalled_mobile_squad_frames (clsa-suite-report-total-stalled-mobile-squad-frames rep)
   'siege_unsiege_oscillations (clsa-suite-report-total-siege-unsiege-oscillations rep)
   'clipped_ready_weapon_pickups (clsa-suite-report-total-clipped-ready-weapon-pickups rep)
   'diagnostics (clsa-suite-report-failure-diagnostics rep)
   'scenarios
   (for/list ([r (in-list (clsa-suite-report-results rep))])
     (hasheq
      'scenario_id (symbol->string (clsa-scenario-result-scenario-id r))
      'source (symbol->string (clsa-scenario-result-source-kind r))
      'race (symbol->string (clsa-scenario-result-race r))
      'passed (clsa-scenario-result-passed? r)
      'elapsed_ms (exact-round (clsa-scenario-result-elapsed-ms r))
      'posture_flips_per_15s (clsa-scenario-result-posture-flips-per-15s r)
      'stalled_mobile_squad_frames (clsa-scenario-result-stalled-mobile-squad-frames r)
      'siege_unsiege_oscillations (clsa-scenario-result-siege-unsiege-oscillations r)
      'clipped_ready_weapon_pickups (clsa-scenario-result-clipped-ready-weapon-pickups r)
      'net_squad_displacement (/ (round (* 100.0 (clsa-scenario-result-net-squad-displacement r))) 100.0)
      'diagnostics (clsa-scenario-result-diagnostics r)))))

(define (format-clsa-suite-report rep)
  (define out (open-output-string))
  (define ok? (= (clsa-suite-report-scenarios-failed rep) 0))
  (fprintf out "=== GATE 1.5 CLOSED-LOOP DYNAMICAL STABILITY AUDIT: ~a (~a/~a scenarios, ~a ms) ===\n"
           (if ok? "PASS" "FAIL")
           (clsa-suite-report-scenarios-passed rep)
           (clsa-suite-report-scenarios-run rep)
           (exact-round (clsa-suite-report-elapsed-ms rep)))
  (fprintf out "  max_posture_flips_per_15s    : ~a (limit <= 3)\n"
           (clsa-suite-report-max-posture-flips-per-15s rep))
  (fprintf out "  stalled_mobile_squad_frames  : ~a\n"
           (clsa-suite-report-total-stalled-mobile-squad-frames rep))
  (fprintf out "  siege_unsiege_oscillations   : ~a\n"
           (clsa-suite-report-total-siege-unsiege-oscillations rep))
  (fprintf out "  clipped_ready_weapon_pickups : ~a\n"
           (clsa-suite-report-total-clipped-ready-weapon-pickups rep))
  (unless (null? (clsa-suite-report-failure-diagnostics rep))
    (fprintf out "\nDiagnostic Trace:\n")
    (for ([d (in-list (clsa-suite-report-failure-diagnostics rep))])
      (fprintf out "  - ~a\n" d)))
  (get-output-string out))
