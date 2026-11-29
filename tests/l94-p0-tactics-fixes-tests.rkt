#lang racket/base

;; =============================================================================
;; `tests/l94-p0-tactics-fixes-tests.rkt`
;; Loop 94B P0/P1 Tactics Fixes Unit & Regression Suite
;;   T1 (P0-1):  `operation-controller.rkt` attrition circuit-breaker anti-spiral
;;               (winning push guard, morph/transport false-death filter, refractory)
;;   T2 (P0-3a): `unit-combat-micro.rkt` Siege Tank leapfrog worker/scout exclusion
;;               & home-spawn guard (exact fp vs #f parity)
;;   T3 (P0-4):  `unit-mode-micro.rkt` defensive Widow Mine `hold-def?` anti-oscillation
;;   T4 (P1-1b): `staging-groups.rkt` slow/capital ground escort-cohort hold under
;;               hold/regroup posture (`combat-suppress-attack? #t`)
;; =============================================================================

(require racket/list
         racket/set
         "../lib/sc2-game-constants.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/operation-controller.rkt"
         "../lib/tactics/unit-combat-micro.rkt"
         "../lib/tactics/unit-mode-micro.rkt"
         "../lib/tactics/staging-groups.rkt")

(define pass-cnt 0)
(define fail-cnt 0)

(define (check-test name ok? [detail ""])
  (if ok?
      (begin
        (set! pass-cnt (add1 pass-cnt))
        (printf "  [PASS] ~a\n" name))
      (begin
        (set! fail-cnt (add1 fail-cnt))
        (printf "  [FAIL] ~a -- ~a\n" name detail))))

(define (mk-u id sym x y
              #:hp [hp 100.0]
              #:max-hp [max-hp hp]
              #:shield [sh 0.0]
              #:max-shield [max-sh sh]
              #:flying [fly? #f]
              #:sieged [sieged? #f]
              #:burrowed [bur? #f]
              #:cargo-space [cspace 0]
              #:passengers [pax '()])
  (hasheq 'id id 'tag id 'type sym
          'x x 'y y 'z 10.0
          'hp hp 'health hp 'max-hp max-hp 'health-max max-hp
          'shield sh 'shields sh 'max-shield max-sh 'shield-max max-sh
          'flying fly? 'is-flying fly?
          'sieged sieged? 'burrowed bur? 'is-burrowed bur?
          'build-progress 1.0 'display-type 1
          'cargo-space-taken cspace 'passengers pax))

(printf "=== Loop 94B P0/P1 Tactics Fixes Test Suite ===\n")

;; -----------------------------------------------------------------------------
;; T1 (P0-1): Attrition Circuit-Breaker Anti-Spiral & False-Death Filtering
;; -----------------------------------------------------------------------------
(let ()
  (define own-ths
    (list (mk-u 10 'hatchery 32.5 32.5 #:hp 1500.0)
          (mk-u 11 'hatchery 62.5 32.5 #:hp 1500.0)))
  (define f0 (SC2-SECONDS->FRAMES 400))

  ;; T1a: Winning mid-map push (16 Roaches + 6 Ravagers crushing 4 Roaches -> eff-power-ratio >> 1.05)
  ;;      NEVER trips `'attrition-circuit-breaker` even when 4 Roaches (400 >= 350) die!
  (define op-win (make-tactical-op-state))
  (define big-zerg
    (append (for/list ([i (in-range 16)])
              (mk-u (+ 100 i) 'roach (+ 105.0 (* 0.4 (modulo i 4))) (+ 105.0 (* 0.4 (quotient i 4))) #:hp 145.0))
            (for/list ([i (in-range 6)])
              (mk-u (+ 130 i) 'ravager (+ 103.0 (* 0.5 i)) 106.0 #:hp 120.0))))
  (define small-enemy
    (for/list ([i (in-range 4)])
      (mk-u (+ 200 i) 'roach (+ 112.0 (* 0.5 i)) 106.0 #:hp 145.0)))
  (void (evaluate-tactical-operation
         #:frame f0 #:race 'Zerg
         #:combat-units big-zerg #:enemy-units small-enemy
         #:ally-buildings own-ths
         #:base-x 32.5 #:base-y 32.5 #:nat-x 62.5 #:nat-y 32.5
         #:enemy-x 167.5 #:enemy-y 167.5 #:state op-win))
  (define op-win-after
    (evaluate-tactical-operation
     #:frame (+ f0 60) #:race 'Zerg
     #:combat-units (drop big-zerg 4) #:enemy-units small-enemy
     #:ally-buildings own-ths
     #:base-x 32.5 #:base-y 32.5 #:nat-x 62.5 #:nat-y 32.5
     #:enemy-x 167.5 #:enemy-y 167.5 #:state op-win))
  (check-test "T1a: Winning mid-map push (>= 1.05x power) never trips attrition-circuit-breaker"
              (and (not (eq? (tactical-op-plan-op-mode op-win-after) 'retreat-regroup))
                   (not (eq? (tactical-op-plan-rationale op-win-after) 'attrition-circuit-breaker)))
              (format "mode=~a reason=~a"
                      (tactical-op-plan-op-mode op-win-after)
                      (tactical-op-plan-rationale op-win-after)))

  ;; T1b: Morphing cocoons (present in ally-src / FramePerception) & Medivac cargo pickups
  ;;      (both tagged passengers and untagged cargo-space-taken delta) NEVER count as deaths!
  (define op-morph (make-tactical-op-state))
  (define roaches-8
    (for/list ([i (in-range 8)])
      (mk-u (+ 300 i) 'roach (+ 106.0 (* 0.5 i)) 106.0 #:hp 145.0)))
  (define enemy-even
    (for/list ([i (in-range 8)])
      (mk-u (+ 350 i) 'roach (+ 114.0 (* 0.5 i)) 106.0 #:hp 145.0)))
  (void (evaluate-tactical-operation
         #:frame f0 #:race 'Zerg
         #:combat-units roaches-8 #:enemy-units enemy-even
         #:ally-buildings own-ths
         #:base-x 32.5 #:base-y 32.5 #:nat-x 62.5 #:nat-y 32.5
         #:enemy-x 167.5 #:enemy-y 167.5 #:state op-morph))
  ;; 4 Roaches (300..303) morph into `ravager-cocoon` keeping their tags in FramePerception!
  (define morphed-cocoons
    (for/list ([i (in-range 4)])
      (mk-u (+ 300 i) 'ravager-cocoon (+ 106.0 (* 0.5 i)) 106.0 #:hp 200.0)))
  (define fp-morph
    (build-frame-perception (+ f0 40)
                            (append (drop roaches-8 4) morphed-cocoons)
                            own-ths enemy-even '() #:race 'Zerg))
  (define op-morph-after
    (evaluate-tactical-operation
     #:frame (+ f0 40) #:race 'Zerg
     #:combat-units (drop roaches-8 4) #:enemy-units enemy-even
     #:ally-buildings own-ths
     #:base-x 32.5 #:base-y 32.5 #:nat-x 62.5 #:nat-y 32.5
     #:enemy-x 167.5 #:enemy-y 167.5
     #:perception fp-morph #:state op-morph))

  ;; Medivac untagged cargo-space-taken pickup of 8 Marines (400M value, cargo 0 -> 8)
  (define op-med (make-tactical-op-state))
  (define t-ths (list (mk-u 12 'command-center 32.5 32.5 #:hp 1500.0)
                      (mk-u 13 'command-center 62.5 32.5 #:hp 1500.0)))
  (define marines-12
    (for/list ([i (in-range 12)])
      (mk-u (+ 400 i) 'marine (+ 106.0 (* 0.3 i)) 106.0 #:hp 45.0)))
  (define med-empty (mk-u 450 'medivac 105.0 106.0 #:hp 150.0 #:flying #t #:cargo-space 0))
  (define med-full  (mk-u 450 'medivac 105.0 106.0 #:hp 150.0 #:flying #t #:cargo-space 8))
  (define stalkers-5
    (for/list ([i (in-range 5)])
      (mk-u (+ 460 i) 'stalker (+ 114.0 (* 0.5 i)) 106.0 #:hp 80.0 #:shield 80.0)))
  (void (evaluate-tactical-operation
         #:frame f0 #:race 'Terran
         #:combat-units (cons med-empty marines-12) #:enemy-units stalkers-5
         #:ally-buildings t-ths
         #:base-x 32.5 #:base-y 32.5 #:nat-x 62.5 #:nat-y 32.5
         #:enemy-x 167.5 #:enemy-y 167.5 #:state op-med))
  (define op-med-after
    (evaluate-tactical-operation
     #:frame (+ f0 40) #:race 'Terran
     #:combat-units (cons med-full (drop marines-12 8)) #:enemy-units stalkers-5
     #:ally-buildings t-ths
     #:base-x 32.5 #:base-y 32.5 #:nat-x 62.5 #:nat-y 32.5
     #:enemy-x 167.5 #:enemy-y 167.5 #:state op-med))
  (check-test "T1b: Ravager cocoon morphs & Medivac pickups never count as attrition deaths"
              (and (not (eq? (tactical-op-plan-rationale op-morph-after) 'attrition-circuit-breaker))
                   (not (eq? (tactical-op-plan-rationale op-med-after) 'attrition-circuit-breaker)))
              (format "morph=~a/~a med=~a/~a"
                      (tactical-op-plan-op-mode op-morph-after)
                      (tactical-op-plan-rationale op-morph-after)
                      (tactical-op-plan-op-mode op-med-after)
                      (tactical-op-plan-rationale op-med-after)))

  ;; T1c + T1d: Genuine losing mid-map bleed trips ONCE, fleeing losses during latch/refractory
  ;;            NEVER re-latch, and routing the enemy clears retreat immediately!
  (define op-spiral (make-tactical-op-state))
  (define p-ths (list (mk-u 14 'nexus 32.5 32.5 #:hp 1000.0 #:shield 1000.0)
                      (mk-u 15 'nexus 62.5 32.5 #:hp 1000.0 #:shield 1000.0)))
  (define stalkers-12
    (for/list ([i (in-range 12)])
      (mk-u (+ 500 i) 'stalker (+ 108.0 (* 0.4 i)) 108.0 #:hp 80.0 #:shield 80.0)))
  (define tanks-4
    (for/list ([i (in-range 4)])
      (mk-u (+ 550 i) 'siege-tank-sieged (+ 118.0 (* 1.0 i)) 118.0 #:hp 175.0)))
  ;; Tick 0: initial contact
  (void (evaluate-tactical-operation
         #:frame f0 #:race 'Protoss
         #:combat-units stalkers-12 #:enemy-units tanks-4
         #:ally-buildings p-ths
         #:base-x 32.5 #:base-y 32.5 #:nat-x 62.5 #:nat-y 32.5
         #:enemy-x 167.5 #:enemy-y 167.5 #:state op-spiral))
  ;; Tick 1 (+40f): 3 Stalkers die (600 >= 350, > 2.0x) -> TRIPS circuit-breaker ONCE!
  (define op-trip1
    (evaluate-tactical-operation
     #:frame (+ f0 40) #:race 'Protoss
     #:combat-units (drop stalkers-12 3) #:enemy-units tanks-4
     #:ally-buildings p-ths
     #:base-x 32.5 #:base-y 32.5 #:nat-x 62.5 #:nat-y 32.5
     #:enemy-x 167.5 #:enemy-y 167.5 #:state op-spiral))
  ;; Tick 2 (+100f, mid-latch): 3 MORE fleeing Stalkers picked off -> MUST NOT extend latch!
  (void (evaluate-tactical-operation
         #:frame (+ f0 100) #:race 'Protoss
         #:combat-units (drop stalkers-12 6) #:enemy-units tanks-4
         #:ally-buildings p-ths
         #:base-x 32.5 #:base-y 32.5 #:nat-x 62.5 #:nat-y 32.5
         #:enemy-x 167.5 #:enemy-y 167.5 #:state op-spiral))
  ;; Tick 3 (+180f, past 134f latch, inside 9.0s refractory): 2 MORE die -> MUST NOT re-latch!
  (define op-after-latch
    (evaluate-tactical-operation
     #:frame (+ f0 180) #:race 'Protoss
     #:combat-units (drop stalkers-12 8) #:enemy-units tanks-4
     #:ally-buildings p-ths
     #:base-x 32.5 #:base-y 32.5 #:nat-x 62.5 #:nat-y 32.5
     #:enemy-x 167.5 #:enemy-y 167.5 #:state op-spiral))
  ;; Tick 4: On fresh trip, if enemy cluster vanishes mid-latch, retreat cancels immediately!
  (define op-routed (make-tactical-op-state))
  (void (evaluate-tactical-operation
         #:frame f0 #:race 'Protoss #:combat-units stalkers-12 #:enemy-units tanks-4
         #:ally-buildings p-ths #:base-x 32.5 #:base-y 32.5 #:nat-x 62.5 #:nat-y 32.5
         #:enemy-x 167.5 #:enemy-y 167.5 #:state op-routed))
  (void (evaluate-tactical-operation
         #:frame (+ f0 40) #:race 'Protoss #:combat-units (drop stalkers-12 3) #:enemy-units tanks-4
         #:ally-buildings p-ths #:base-x 32.5 #:base-y 32.5 #:nat-x 62.5 #:nat-y 32.5
         #:enemy-x 167.5 #:enemy-y 167.5 #:state op-routed))
  (define op-routed-clear
    (evaluate-tactical-operation
     #:frame (+ f0 60) #:race 'Protoss #:combat-units (drop stalkers-12 3) #:enemy-units '()
     #:ally-buildings p-ths #:base-x 32.5 #:base-y 32.5 #:nat-x 62.5 #:nat-y 32.5
     #:enemy-x 167.5 #:enemy-y 167.5 #:state op-routed))
  (check-test "T1c: Attrition breaker trips once, refractory blocks fleeing-loss re-latch, clears on rout"
              (and (eq? (tactical-op-plan-op-mode op-trip1) 'retreat-regroup)
                   (eq? (tactical-op-plan-rationale op-trip1) 'attrition-circuit-breaker)
                   (not (eq? (tactical-op-plan-rationale op-after-latch) 'attrition-circuit-breaker))
                   (not (eq? (tactical-op-plan-rationale op-routed-clear) 'attrition-circuit-breaker)))
              (format "trip1=~a/~a after=~a/~a routed=~a/~a"
                      (tactical-op-plan-op-mode op-trip1) (tactical-op-plan-rationale op-trip1)
                      (tactical-op-plan-op-mode op-after-latch) (tactical-op-plan-rationale op-after-latch)
                      (tactical-op-plan-op-mode op-routed-clear) (tactical-op-plan-rationale op-routed-clear))))

;; -----------------------------------------------------------------------------
;; T2 (P0-3a): Siege Tank Leapfrog Excludes Workers/Scouts & Home-Spawn Tanks
;; -----------------------------------------------------------------------------
(let ()
  (define (run-tanks tanks enemies #:use-fp? [use-fp? #t]
                     #:base-x [bx 32.0] #:base-y [by 140.0]
                     #:nat-x [nx 48.0] #:nat-y [ny 138.0])
    (define acts '())
    (define obs (hasheq 'race 'Terran 'frame 8500 'map-width 180.0 'map-height 180.0
                        'ally-units tanks 'enemy-units enemies
                        'base-x bx 'base-y by 'nat-x nx 'nat-y ny))
    (define fp (and use-fp? (build-frame-perception 8500 tanks '() enemies '() #:race 'Terran)))
    (run-unit-combat-micro!
     (make-combat-micro-ctx
      #:obs obs #:fp fp #:frame 8500 #:live-obs? #t #:live-upgrades-tracked? #t
      #:base-x bx #:base-y by #:nat-x nx #:nat-y ny
      #:ally-units tanks #:combat-units tanks
      #:enemy-units enemies #:engagement-enemies enemies
      #:local-val-ratio 2.0
      #:emit! (lambda (a) (set! acts (cons a acts)))
      #:emit-preserved! (lambda (a) (set! acts (cons a acts)))))
    (reverse acts))

  ;; T2a: Home-spawn Siege Tanks at (39, 138) vs lone enemy Drone at (58, 128) (d=21.47t <= 22t)
  ;;      -> ZERO `'siege-mode` emitted (exact fp vs #f parity)!
  (define home-tanks-3
    (list (mk-u 601 'siege-tank 38.5 138.0 #:hp 175.0)
          (mk-u 602 'siege-tank 39.5 138.0 #:hp 175.0)
          (mk-u 603 'siege-tank 40.5 138.0 #:hp 175.0)))
  (define lone-drone (list (mk-u 650 'drone 58.0 128.0 #:hp 40.0)))
  (define a-drone-fp (run-tanks home-tanks-3 lone-drone #:use-fp? #t))
  (define a-drone-no (run-tanks home-tanks-3 lone-drone #:use-fp? #f))
  (define siege-drone-cnt
    (count (lambda (a) (and (pair? a) (eq? (car a) 'cast-spell) (eq? (caddr a) 'siege-mode))) a-drone-fp))
  (check-test "T2a: Lone scouting Drone at 21.5t never triggers Tank leapfrog siege (fp/#f parity)"
              (and (= siege-drone-cnt 0) (equal? a-drone-fp a-drone-no))
              (format "siege-cnt=~a acts=~a parity=~a" siege-drone-cnt a-drone-fp (equal? a-drone-fp a-drone-no)))

  ;; T2b: Freshly spawned unsieged Tanks in own Main/Nat (39, 138) vs distant Roach at (60, 138) (21t > 16t)
  ;;      -> ZERO leapfrog `'siege-mode` inside own main/natural!
  (define far-roach (list (mk-u 651 'roach 60.0 138.0 #:hp 145.0)))
  (define a-home-fp (run-tanks home-tanks-3 far-roach #:use-fp? #t))
  (define a-home-no (run-tanks home-tanks-3 far-roach #:use-fp? #f))
  (define siege-home-cnt
    (count (lambda (a) (and (pair? a) (eq? (car a) 'cast-spell) (eq? (caddr a) 'siege-mode))) a-home-fp))
  (check-test "T2b: Home-spawn unsieged Tanks (> 16t from combat enemies) stay mobile, never siege in main"
              (and (= siege-home-cnt 0) (equal? a-home-fp a-home-no))
              (format "siege-cnt=~a acts=~a parity=~a" siege-home-cnt a-home-fp (equal? a-home-fp a-home-no)))

  ;; T2c: Advancing mid-map Tanks (> 24t from home) at 14-18t from real Stalkers STILL leapfrog cleanly!
  (define mid-tanks-3
    (list (mk-u 611 'siege-tank-sieged 84.0 70.0 #:hp 175.0 #:sieged #t)
          (mk-u 612 'siege-tank-sieged 87.5 70.0 #:hp 175.0 #:sieged #t)
          (mk-u 613 'siege-tank-sieged 88.0 71.0 #:hp 175.0 #:sieged #t)))
  (define mid-stalkers (list (mk-u 660 'stalker 100.0 70.0 #:hp 80.0 #:shield 80.0)))
  (define a-mid-fp (run-tanks mid-tanks-3 mid-stalkers #:use-fp? #t))
  (define a-mid-no (run-tanks mid-tanks-3 mid-stalkers #:use-fp? #f))
  (define unsiege-mid-ids
    (for/list ([a (in-list a-mid-fp)]
               #:when (and (pair? a) (eq? (car a) 'cast-spell) (eq? (caddr a) 'unsiege-mode)))
      (cadr a)))
  (check-test "T2c: Advancing mid-map Tanks vs real Stalkers still run 2/3 leapfrog (fp/#f parity)"
              (and (= (length unsiege-mid-ids) 1)
                   (memv 611 unsiege-mid-ids)
                   (equal? a-mid-fp a-mid-no))
              (format "unsiege=~a acts=~a parity=~a" unsiege-mid-ids a-mid-fp (equal? a-mid-fp a-mid-no))))

;; -----------------------------------------------------------------------------
;; T3 (P0-4): Defensive Widow Mine Anti-Oscillation (`not hold-def?`)
;; -----------------------------------------------------------------------------
(let ()
  (define tr-wm (make-unit-mode-tracker))
  ;; Burrowed Widow Mine guarding home base/nat anchor (36, 36) while Bio army pushes mid-map (100, 100)
  (define home-wm-bur (mk-u 701 'widow-mine-burrowed 36.0 36.0 #:hp 90.0 #:burrowed #t))
  (define far-bio
    (for/list ([i (in-range 6)])
      (mk-u (+ 710 i) 'marine (+ 100.0 (* 0.5 i)) 100.0 #:hp 45.0)))
  (define home-anchors (list (cons 32.5 32.5) (cons 48.0 32.5)))
  (define unbur-cnt
    (for/sum ([f (in-range 1000 1600 48)])
      (define d (evaluate-widow-mine-mode home-wm-bur (cons home-wm-bur far-bio) '()
                                          #:tracker tr-wm #:current-frame f
                                          #:defensive-anchors home-anchors))
      (if (and d (eq? (unit-mode-directive-ability d) 'widow-mine-unburrow)) 1 0)))

  ;; Positive guard: Field burrowed Widow Mine at (68, 68) (far from home anchors, > 18t behind army at 100,100)
  ;;                 unburrows cleanly when clear > 15.5t & army > 18t away!
  (define tr-field (make-unit-mode-tracker))
  (define field-wm-bur (mk-u 702 'widow-mine-burrowed 68.0 68.0 #:hp 90.0 #:burrowed #t))
  (define d-field
    (evaluate-widow-mine-mode field-wm-bur (cons field-wm-bur far-bio) '()
                              #:tracker tr-field #:current-frame 1000
                              #:defensive-anchors home-anchors))
  (check-test "T3: Home defensive burrowed Widow Mine stays burrowed (0 oscillation); field mine unburrows"
              (and (= unbur-cnt 0)
                   d-field
                   (eq? (unit-mode-directive-ability d-field) 'widow-mine-unburrow))
              (format "home-unbur-cnt=~a d-field=~a" unbur-cnt d-field)))

;; -----------------------------------------------------------------------------
;; T4 (P1-1b): Slow/Capital Ground Units Hold With Escort Under Hold/Regroup
;; -----------------------------------------------------------------------------
(let ()
  (define p-bldgs
    (list (mk-u 800 'nexus 32.5 32.5 #:hp 1000.0 #:shield 1000.0)
          (mk-u 801 'nexus 62.5 32.5 #:hp 1000.0 #:shield 1000.0)
          (mk-u 802 'robotics-facility 36.0 35.0 #:hp 450.0 #:shield 450.0)))
  (define p-probes (list (mk-u 805 'probe 28.0 32.5 #:hp 20.0 #:shield 20.0)))
  (define nat-besiegers
    (for/list ([i (in-range 14)])
      (mk-u (+ 880 i) 'roach (+ 68.0 (* 0.4 i)) 32.5 #:hp 145.0)))

  ;; T4a: Under hold/regroup (`combat-suppress-attack? #t`) + `home-pocket-hold?`,
  ;;      Colossus + Immortal + Siege Tank + Thor are ALL captured & stay staging (even after 200f)!
  (define mgr-hold (make-staging-group-manager))
  (define solo-col (list (mk-u 811 'colossus 34.0 32.5 #:hp 200.0 #:shield 150.0)
                         (mk-u 812 'immortal 35.0 32.5 #:hp 200.0 #:shield 100.0)))
  (define r-hold-1
    (step-staging-groups! mgr-hold #:frame 9000 #:live-obs? #t
                          #:ally-units (append p-probes solo-col) #:combat-units solo-col
                          #:ally-buildings p-bldgs #:enemy-units nat-besiegers
                          #:base-x 32.5 #:base-y 32.5 #:nat-x 62.5 #:nat-y 32.5
                          #:enemy-anchor-x 167.5 #:enemy-anchor-y 167.5
                          #:under-home-attack? #f #:combat-suppress-attack? #t))
  ;; Even after 200f (exceeds normal anti-stall!), unescorted Colossus + Immortal STILL hold under suppress!
  (define r-hold-2
    (step-staging-groups! mgr-hold #:frame 9200 #:live-obs? #t
                          #:ally-units (append p-probes solo-col) #:combat-units solo-col
                          #:ally-buildings p-bldgs #:enemy-units nat-besiegers
                          #:base-x 32.5 #:base-y 32.5 #:nat-x 62.5 #:nat-y 32.5
                          #:enemy-anchor-x 167.5 #:enemy-anchor-y 167.5
                          #:under-home-attack? #f #:combat-suppress-attack? #t))

  ;; T4b: Even WITHOUT `home-pocket-hold?` (no home siege, enemy far across map), under
  ;;      `combat-suppress-attack? #t`, unescorted Colossus/Tank/Thor at home are held until escorted!
  (define mgr-open (make-staging-group-manager))
  (define far-enemies (list (mk-u 895 'stalker 130.0 130.0 #:hp 80.0 #:shield 80.0)))
  (define cap-units
    (list (mk-u 821 'colossus 34.0 32.5 #:hp 200.0 #:shield 150.0)
          (mk-u 822 'siege-tank 35.0 32.5 #:hp 175.0)
          (mk-u 823 'thor 36.0 32.5 #:hp 400.0)))
  (define r-open-1
    (step-staging-groups! mgr-open #:frame 9500 #:live-obs? #t
                          #:ally-units (append p-probes cap-units) #:combat-units cap-units
                          #:ally-buildings p-bldgs #:enemy-units far-enemies
                          #:base-x 32.5 #:base-y 32.5 #:nat-x 62.5 #:nat-y 32.5
                          #:enemy-anchor-x 167.5 #:enemy-anchor-y 167.5
                          #:under-home-attack? #f #:combat-suppress-attack? #t))

  ;; T4c: Negative guard (`l87c-1f` invariant): when `under-home-attack? #t` and `combat-suppress-attack? #f`,
  ;;      Colossus stays excluded from `home-pocket-hold?` so it reinforces Natural defense immediately!
  (define mgr-def (make-staging-group-manager))
  (define def-mix
    (list (mk-u 831 'colossus 34.0 32.5 #:hp 200.0 #:shield 150.0)
          (mk-u 832 'stalker 35.0 32.5 #:hp 80.0 #:shield 80.0)))
  (define r-def
    (step-staging-groups! mgr-def #:frame 9600 #:live-obs? #t
                          #:ally-units (append p-probes def-mix) #:combat-units def-mix
                          #:ally-buildings p-bldgs #:enemy-units nat-besiegers
                          #:base-x 32.5 #:base-y 32.5 #:nat-x 62.5 #:nat-y 32.5
                          #:enemy-anchor-x 167.5 #:enemy-anchor-y 167.5
                          #:under-home-attack? #t #:combat-suppress-attack? #f))

  (check-test "T4: Slow/capital ground units hold with escort under hold/regroup; Natural defense unaffected"
              (and (set-member? (staging-step-result-handled-tags r-hold-1) 811)
                   (set-member? (staging-step-result-handled-tags r-hold-1) 812)
                   (set-member? (staging-step-result-handled-tags r-hold-2) 811)
                   (set-member? (staging-step-result-handled-tags r-open-1) 821)
                   (set-member? (staging-step-result-handled-tags r-open-1) 822)
                   (set-member? (staging-step-result-handled-tags r-open-1) 823)
                   (not (set-member? (staging-step-result-handled-tags r-def) 831))
                   (set-member? (staging-step-result-handled-tags r-def) 832))
              (format "hold1=~a hold2=~a open1=~a def=~a"
                      (staging-step-result-handled-tags r-hold-1)
                      (staging-step-result-handled-tags r-hold-2)
                      (staging-step-result-handled-tags r-open-1)
                      (staging-step-result-handled-tags r-def))))

(printf "\nl94-p0-tactics-fixes-tests: ~a passed, ~a failed\n" pass-cnt fail-cnt)
(when (> fail-cnt 0)
  (exit 1))
