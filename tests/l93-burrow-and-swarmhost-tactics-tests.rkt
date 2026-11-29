#lang racket/base

;; =============================================================================
;; `tests/l93-burrow-and-swarmhost-tactics-tests.rkt`
;; Loop 93 Layer-3 / Layer-4 Tactical Verification Suite:
;;   1. Rank 3: Detector-Aware & Taking-Damage Roach Burrow-Escape
;;      (`lib/tactics/zerg-burrow-micro.rkt`)
;;   2. Rank 5: Swarm Host 43s Locust-Cooldown Counter-Push / Flank Strike
;;      (`lib/tactics/operation-controller.rkt`)
;; =============================================================================

(require racket/list
         racket/math
         "../lib/tactics/zerg-burrow-micro.rkt"
         "../lib/tactics/operation-controller.rkt"
         "../lib/opponent-world-model.rkt")

(define tests-run 0)
(define tests-passed 0)
(define tests-failed 0)

(define (check-true name cond-val [detail ""])
  (set! tests-run (add1 tests-run))
  (if cond-val
      (begin
        (set! tests-passed (add1 tests-passed))
        (printf "  [PASS] ~a\n" name))
      (begin
        (set! tests-failed (add1 tests-failed))
        (printf "  [FAIL] ~a :: ~a\n" name detail))))

(define (mk-u id sym x y
              #:hp [hp 100.0]
              #:max-hp [max-hp hp]
              #:shield [sh 0.0]
              #:flying [fly? #f]
              #:burrowed [bur? #f]
              #:is-building [bldg? #f]
              #:bp [bp 1.0])
  (hash 'id id 'tag id 'type sym 'x (exact->inexact x) 'y (exact->inexact y) 'z 10.0
        'hp (exact->inexact hp) 'max-hp (exact->inexact max-hp)
        'shield (exact->inexact sh) 'shields (exact->inexact sh)
        'max-shield (exact->inexact sh) 'max-shields (exact->inexact sh)
        'flying fly? 'flying? fly? 'burrowed bur? 'is-burrowed? bur?
        'is-building bldg? 'build-progress bp
        'display-type 1 'snapshot? #f 'order-count 0 'order-ability-id 0))

(define (mk-th id sym x y)
  (mk-u id sym x y #:hp 1500.0 #:max-hp 1500.0 #:is-building #t))

(printf "=== Loop 93 Roach Burrow Detection & Swarm Host Cooldown Tactics Suite ===\n")

;; -----------------------------------------------------------------------------
;; Section 1: Detector-Aware & Taking-Damage Roach Burrow-Escape
;; -----------------------------------------------------------------------------
(let ()
  (define wounded-roach (mk-u 101 'roach 60.0 60.0 #:hp 45.0 #:max-hp 145.0))
  (define enemy-roach   (mk-u 201 'roach 66.0 60.0 #:hp 145.0 #:max-hp 145.0))
  (define far-overseer  (mk-u 202 'overseer 75.0 60.0 #:hp 200.0 #:flying #t)) ;; 15.0t > 13.0t

  ;; (1a) Safe burrow-down when NO enemy detector within 13.0t (Overseer at 15.0t > 13.0t)
  (define acts-safe
    (execute-roach-tunneling-burrow-micro
     (hash 'frame 5000 'researched-upgrades '(burrow tunneling-claws)
           'base-x 32 'base-y 32
           'ally-units (list wounded-roach)
           'enemy-units (list enemy-roach far-overseer))))
  (check-true "L93-B1a-wounded-roach-burrows-safely-when-detector-gt-13t"
              (and (pair? (assq 'burrow-down acts-safe))
                   (pair? (assq 'roach-tunnel-move acts-safe)))
              (format "acts=~a" acts-safe))

  ;; (1b) Suppress burrow-down within 13.0t of EVERY enemy detector class + Scanner Sweep!
  (define detector-cases
    (list (list 'overseer       (list (mk-u 211 'overseer 72.0 60.0 #:hp 200.0 #:flying #t)) '() '())
          (list 'observer       (list (mk-u 212 'observer 72.0 60.0 #:hp 40.0 #:shield 20.0 #:flying #t)) '() '())
          (list 'raven          (list (mk-u 213 'raven 72.0 60.0 #:hp 140.0 #:flying #t)) '() '())
          (list 'missile-turret '() (list (mk-u 214 'missile-turret 72.0 60.0 #:hp 250.0 #:is-building #t)) '())
          (list 'photon-cannon  '() (list (mk-u 215 'photon-cannon 72.0 60.0 #:hp 150.0 #:shield 150.0 #:is-building #t)) '())
          (list 'spore-crawler  '() (list (mk-u 216 'spore-crawler 72.0 60.0 #:hp 400.0 #:is-building #t)) '())
          (list 'scanner-sweep  '() '() (list (hasheq 'type 'scanner-sweep 'x 71.5 'y 60.0)))))
  (define all-suppressed?
    (for/and ([dc (in-list detector-cases)])
      (define acts
        (execute-roach-tunneling-burrow-micro
         (hash 'frame 5020 'researched-upgrades '(burrow tunneling-claws)
               'base-x 32 'base-y 32
               'ally-units (list wounded-roach)
               'enemy-units (cons enemy-roach (second dc))
               'enemy-buildings (third dc)
               'effects (fourth dc))))
      (not (assq 'burrow-down acts))))
  (check-true "L93-B1b-burrow-down-suppressed-within-13t-of-all-detectors-and-scan"
              all-suppressed?
              "at least one detector class failed to suppress burrow-down")

  ;; (1c) Burrowed Roach (< 82% HP) immediately unburrows (1388) when Overseer or Scan enters <= 13.0t!
  (define bur-roach (mk-u 102 'roach-burrowed 60.0 60.0 #:hp 80.0 #:max-hp 145.0 #:burrowed #t))
  (define near-overseer (mk-u 221 'overseer 71.0 60.0 #:hp 200.0 #:flying #t)) ;; 11.0t <= 13.0t
  (define acts-unbur-ov
    (execute-roach-tunneling-burrow-micro
     (hash 'frame 5100 'researched-upgrades '(burrow tunneling-claws)
           'base-x 32 'base-y 32
           'ally-units (list bur-roach)
           'enemy-units (list enemy-roach near-overseer))))
  (define acts-unbur-scan
    (execute-roach-tunneling-burrow-micro
     (hash 'frame 5108 'researched-upgrades '(burrow tunneling-claws)
           'base-x 32 'base-y 32
           'ally-units (list bur-roach)
           'enemy-units (list enemy-roach)
           'effects (list (hasheq 'type 'scanner-sweep 'x 68.0 'y 60.0)))))
  (check-true "L93-B1c-burrowed-roach-immediately-unburrows-1388-under-overseer-or-scan"
              (and (equal? acts-unbur-ov '((burrow-up 102 roach-detected-emergency-unburrow 1388)))
                   (equal? acts-unbur-scan '((burrow-up 102 roach-detected-emergency-unburrow 1388))))
              (format "ov=~a scan=~a" acts-unbur-ov acts-unbur-scan))

  ;; (1d) Burrowed Roach losing HP across frames with NO visible detector immediately unburrows (1388)!
  (define bur-dmg-f1 (mk-u 103 'roach-burrowed 60.0 60.0 #:hp 95.0 #:max-hp 145.0 #:burrowed #t))
  (define bur-dmg-f2 (mk-u 103 'roach-burrowed 60.0 60.0 #:hp 79.0 #:max-hp 145.0 #:burrowed #t))
  (void (execute-roach-tunneling-burrow-micro
         (hash 'frame 6000 'researched-upgrades '(burrow tunneling-claws)
               'base-x 32 'base-y 32
               'ally-units (list bur-dmg-f1)
               'enemy-units (list enemy-roach))))
  (define acts-unbur-dmg
    (execute-roach-tunneling-burrow-micro
     (hash 'frame 6008 'researched-upgrades '(burrow tunneling-claws)
           'base-x 32 'base-y 32
           'ally-units (list bur-dmg-f2)
           'enemy-units (list enemy-roach))))
  (check-true "L93-B1d-burrowed-roach-taking-damage-unburrows-1388-even-without-visible-detector"
              (equal? acts-unbur-dmg '((burrow-up 103 roach-detected-emergency-unburrow 1388)))
              (format "acts=~a" acts-unbur-dmg))

  ;; (1e) Undetected burrowed Roach regenerating HP (60 -> 68 HP) stays burrowed & tunnel-moves!
  (define bur-heal-f1 (mk-u 104 'roach-burrowed 60.0 60.0 #:hp 60.0 #:max-hp 145.0 #:burrowed #t))
  (define bur-heal-f2 (mk-u 104 'roach-burrowed 60.0 60.0 #:hp 68.0 #:max-hp 145.0 #:burrowed #t))
  (void (execute-roach-tunneling-burrow-micro
         (hash 'frame 6100 'researched-upgrades '(burrow tunneling-claws)
               'base-x 32 'base-y 32
               'ally-units (list bur-heal-f1)
               'enemy-units (list enemy-roach))))
  (define acts-heal
    (execute-roach-tunneling-burrow-micro
     (hash 'frame 6108 'researched-upgrades '(burrow tunneling-claws)
           'base-x 32 'base-y 32
           'ally-units (list bur-heal-f2)
           'enemy-units (list enemy-roach))))
  (check-true "L93-B1e-undetected-regenerating-burrowed-roach-stays-burrowed-and-tunnels"
              (and (not (assq 'burrow-up acts-heal))
                   (pair? (assq 'roach-tunnel-move acts-heal)))
              (format "acts=~a" acts-heal))

  ;; (1f) Reactive burrow-dodge (`execute-zerg-reactive-burrow-dodge-micro`) enforces 13.0t
  ;;      detector radius AND unburrows immediately when burrowed Roach takes damage!
  (define tr (make-burrow-dodge-tracker))
  (define ov-12t (mk-u 230 'overseer 72.0 60.0 #:hp 200.0 #:flying #t)) ;; 12.0t (> 11t, <= 13t!)
  (void (execute-zerg-reactive-burrow-dodge-micro
         (hash 'frame 7000 'researched-upgrades '(burrow)
               'base-x 32 'base-y 32
               'ally-units (list (mk-u 105 'roach 60.0 60.0 #:hp 95.0 #:max-hp 145.0))
               'enemy-units (list enemy-roach ov-12t))
         #:tracker tr))
  (define acts-rd-block
    (execute-zerg-reactive-burrow-dodge-micro
     (hash 'frame 7008 'researched-upgrades '(burrow)
           'base-x 32 'base-y 32
           'ally-units (list (mk-u 105 'roach 60.0 60.0 #:hp 45.0 #:max-hp 145.0))
           'enemy-units (list enemy-roach ov-12t))
     #:tracker tr))
  (define tr2 (make-burrow-dodge-tracker))
  (void (execute-zerg-reactive-burrow-dodge-micro
         (hash 'frame 7100 'researched-upgrades '(burrow)
               'base-x 32 'base-y 32
               'ally-units (list (mk-u 106 'roach-burrowed 60.0 60.0 #:hp 85.0 #:max-hp 145.0 #:burrowed #t))
               'enemy-units (list enemy-roach))
         #:tracker tr2))
  (define acts-rd-dmg-pop
    (execute-zerg-reactive-burrow-dodge-micro
     (hash 'frame 7108 'researched-upgrades '(burrow)
           'base-x 32 'base-y 32
           'ally-units (list (mk-u 106 'roach-burrowed 60.0 60.0 #:hp 70.0 #:max-hp 145.0 #:burrowed #t))
           'enemy-units (list enemy-roach))
     #:tracker tr2))
  (check-true "L93-B1f-reactive-dodge-enforces-13t-detector-and-pops-up-on-burrowed-damage"
              (and (null? acts-rd-block)
                   (pair? (assq 'burrow-up acts-rd-dmg-pop)))
              (format "block=~a dmg-pop=~a" acts-rd-block acts-rd-dmg-pop)))

;; -----------------------------------------------------------------------------
;; Section 2: Swarm Host 43s Locust-Cooldown Counter-Push (`operation-controller.rkt`)
;; -----------------------------------------------------------------------------
(let ()
  (define z-3ths (list (mk-th 1 'hatchery 32.0 32.0)
                       (mk-th 2 'hatchery 56.0 32.0)
                       (mk-th 3 'hatchery 82.0 32.0)))
  ;; Dispersed Zerg army (`cohesion < 0.65`, 34 supply, `2850` val vs `4500` inflated OWM SH val -> ~0.63x)
  (define z-army-sh-counter
    (append (for/list ([i (in-range 10)])
              (mk-u (+ 300 i) 'mutalisk (+ 88.0 (* 0.4 i)) 72.0 #:hp 120.0 #:flying #t))
            (for/list ([i (in-range 7)])
              (mk-u (+ 320 i) 'roach (+ 40.0 (* 0.4 i)) 34.0 #:hp 145.0))))
  (define live-locusts-12
    (for/list ([i (in-range 12)])
      (mk-u (+ 400 i) 'locust-mp (+ 94.0 (* 0.3 i)) 74.0 #:hp 50.0)))
  (define live-sh-6
    (for/list ([i (in-range 6)])
      (mk-u (+ 450 i) 'swarm-host-burrowed (+ 125.0 (* 0.8 i)) 95.0 #:hp 160.0 #:burrowed #t)))
  (define owm-wave-active
    (owm-control-signals
     3 3 3 #f #f #f #f 4 4 1400 500 14000 5000
     50 2 6 6 4 0 0 #f #f #f 0.0 #f #f
     36 4500 36 4500 10 #t #f 12 0 0 0 'MacroStandard))
  (define owm-sh-cd
    (owm-control-signals
     3 3 3 #f #f #f #f 4 4 1400 500 14000 5000
     50 2 6 6 4 0 0 #f #f #f 0.0 #f #f
     36 4500 36 4500 10 #f #t 0 0 0 0 'MacroStandard))

  ;; (2a) Active Locust wave (`locust-mp` present) -> holds/kites instead of charging Locusts!
  ;; (2b) Next frame, Locusts drop to 0 (`owm-sh-cooldown?=#t`, stale `pullback-active?=#t`,
  ;;      dispersed army, inflated `4500` OWM val, `owm-siege-cnt=10`) -> IMMEDIATELY fires
  ;;      `'commit-push` (`'swarm-host-cooldown-counter-push`) bypassing 67f hysteresis!
  (define op-st (make-tactical-op-state))
  (define p-wave
    (evaluate-tactical-operation
     #:frame 12000 #:race 'Zerg #:live-obs? #t
     #:combat-units z-army-sh-counter
     #:enemy-units live-locusts-12
     #:owm-signals owm-wave-active
     #:ally-buildings z-3ths
     #:base-x 32.0 #:base-y 32.0 #:nat-x 56.0 #:nat-y 32.0
     #:pullback-active? #t
     #:locust-kite-override? #t
     #:our-bases 3 #:state op-st))
  (define p-cd-push
    (evaluate-tactical-operation
     #:frame 12016 #:race 'Zerg #:live-obs? #t
     #:combat-units z-army-sh-counter
     #:enemy-units '()
     #:owm-signals owm-sh-cd
     #:ally-buildings z-3ths
     #:base-x 32.0 #:base-y 32.0 #:nat-x 56.0 #:nat-y 32.0
     #:pullback-active? #t
     #:combat-pred-ht (hasheq 'should-engage? #f)
     #:our-bases 3 #:state op-st))
  (check-true "L93-SH2a-active-locust-wave-does-not-commit-push-into-free-locusts"
              (not (eq? (tactical-op-plan-op-mode p-wave) 'commit-push))
              (format "mode=~a rat=~a" (tactical-op-plan-op-mode p-wave) (tactical-op-plan-rationale p-wave)))
  (check-true "L93-SH2b-locust-drop-to-zero-immediately-triggers-counter-push-past-pullback-and-hysteresis"
              (and (eq? (tactical-op-plan-op-mode p-cd-push) 'commit-push)
                   (eq? (tactical-op-plan-rationale p-cd-push) 'swarm-host-cooldown-counter-push)
                   (not (tactical-op-plan-suppress-main-attack? p-cd-push))
                   (tactical-op-plan-should-engage-local? p-cd-push))
              (format "mode=~a rat=~a sup=~a eng=~a"
                      (tactical-op-plan-op-mode p-cd-push)
                      (tactical-op-plan-rationale p-cd-push)
                      (tactical-op-plan-suppress-main-attack? p-cd-push)
                      (tactical-op-plan-should-engage-local? p-cd-push)))

  ;; (2c) Cooldown window WITH `choke-hold-active? = #t` and `choke-redirect-xy` -> `'flank-rotate`!
  (define p-cd-flank
    (evaluate-tactical-operation
     #:frame 12032 #:race 'Zerg #:live-obs? #t
     #:combat-units z-army-sh-counter
     #:enemy-units '()
     #:owm-signals owm-sh-cd
     #:ally-buildings z-3ths
     #:base-x 32.0 #:base-y 32.0 #:nat-x 56.0 #:nat-y 32.0
     #:choke-hold-active? #t
     #:choke-redirect-xy (cons 140.0 45.0)
     #:our-bases 3 #:state op-st))
  (check-true "L93-SH2c-locust-cooldown-with-choke-redirect-triggers-flanking-strike"
              (and (eq? (tactical-op-plan-op-mode p-cd-flank) 'flank-rotate)
                   (eq? (tactical-op-plan-rationale p-cd-flank) 'swarm-host-cooldown-flank)
                   (equal? (tactical-op-plan-redirect-target-pt p-cd-flank) (cons 140.0 45.0)))
              (format "mode=~a rat=~a redir=~a"
                      (tactical-op-plan-op-mode p-cd-flank)
                      (tactical-op-plan-rationale p-cd-flank)
                      (tactical-op-plan-redirect-target-pt p-cd-flank)))

  ;; (2d) Direct visible `>= 4` Swarm Hosts with `0` Locusts (even without OWM cooldown flag!)
  ;;      AND stateful Locust wave (`>= 8` Locusts -> `0` Locusts) both trigger counter-push!
  (define p-vis-sh
    (evaluate-tactical-operation
     #:frame 12200 #:race 'Zerg #:live-obs? #t
     #:combat-units z-army-sh-counter
     #:enemy-units live-sh-6
     #:ally-buildings z-3ths
     #:base-x 32.0 #:base-y 32.0 #:nat-x 56.0 #:nat-y 32.0
     #:pullback-active? #t
     #:our-bases 3))
  (define st-drop (make-tactical-op-state))
  (void (evaluate-tactical-operation
         #:frame 13000 #:race 'Zerg #:live-obs? #t
         #:combat-units z-army-sh-counter
         #:enemy-units live-locusts-12
         #:ally-buildings z-3ths
         #:base-x 32.0 #:base-y 32.0 #:nat-x 56.0 #:nat-y 32.0
         #:our-bases 3 #:state st-drop))
  (define p-state-drop
    (evaluate-tactical-operation
     #:frame 13040 #:race 'Zerg #:live-obs? #t
     #:combat-units z-army-sh-counter
     #:enemy-units '()
     #:ally-buildings z-3ths
     #:base-x 32.0 #:base-y 32.0 #:nat-x 56.0 #:nat-y 32.0
     #:pullback-active? #t
     #:our-bases 3 #:state st-drop))
  (check-true "L93-SH2d-visible-4plus-sh-and-stateful-locust-drop-to-zero-both-counter-push"
              (and (eq? (tactical-op-plan-op-mode p-vis-sh) 'commit-push)
                   (eq? (tactical-op-plan-rationale p-vis-sh) 'swarm-host-cooldown-counter-push)
                   (eq? (tactical-op-plan-op-mode p-state-drop) 'commit-push)
                   (eq? (tactical-op-plan-rationale p-state-drop) 'swarm-host-cooldown-counter-push))
              (format "vis=~a/~a drop=~a/~a"
                      (tactical-op-plan-op-mode p-vis-sh) (tactical-op-plan-rationale p-vis-sh)
                      (tactical-op-plan-op-mode p-state-drop) (tactical-op-plan-rationale p-state-drop)))

  ;; (2e) Safety invariants:
  ;;      - < 4 Swarm Hosts (`2` SHs, low ratio 0.60x) does NOT bypass pullback/hold;
  ;;      - Active home threat still chooses `'defend-home` first;
  ;;      - Real `>= 4` visible `siege-tank-sieged` wall still holds `'pre-arc-hold`!
  (define owm-only-2sh
    (owm-control-signals
     3 3 3 #f #f #f #f 4 4 1400 500 14000 5000
     50 2 6 6 4 0 0 #f #f #f 0.0 #f #f
     36 4500 36 4500 2 #f #t 0 0 0 0 'MacroStandard))
  (define p-2sh-no-bypass
    (evaluate-tactical-operation
     #:frame 12400 #:race 'Zerg #:live-obs? #t
     #:combat-units z-army-sh-counter
     #:enemy-units '()
     #:owm-signals owm-only-2sh
     #:ally-buildings z-3ths
     #:base-x 32.0 #:base-y 32.0 #:nat-x 56.0 #:nat-y 32.0
     #:pullback-active? #t
     #:our-bases 3))
  (define home-raiders
    (for/list ([i (in-range 8)])
      (mk-u (+ 480 i) 'roach (+ 36.0 (* 0.4 i)) 34.0 #:hp 145.0)))
  (define p-home-first
    (evaluate-tactical-operation
     #:frame 12420 #:race 'Zerg #:live-obs? #t
     #:combat-units z-army-sh-counter
     #:enemy-units home-raiders
     #:owm-signals owm-sh-cd
     #:ally-buildings z-3ths
     #:base-x 32.0 #:base-y 32.0 #:nat-x 56.0 #:nat-y 32.0
     #:under-home-attack? #t
     #:our-bases 3))
  (define vis-4tanks
    (append (for/list ([i (in-range 4)])
              (mk-u (+ 490 i) 'siege-tank-sieged (+ 124.0 (* 1.5 i)) 110.0 #:hp 175.0))
            (for/list ([i (in-range 16)])
              (mk-u (+ 500 i) 'marine (+ 122.0 (* 0.3 i)) 108.0 #:hp 55.0))))
  (define p-real-tanks-hold
    (evaluate-tactical-operation
     #:frame 12440 #:race 'Zerg #:live-obs? #t
     #:combat-units z-army-sh-counter
     #:enemy-units (append live-sh-6 vis-4tanks)
     #:owm-signals owm-sh-cd
     #:ally-buildings z-3ths
     #:base-x 32.0 #:base-y 32.0 #:nat-x 56.0 #:nat-y 32.0
     #:our-bases 3))
  (check-true "L93-SH2e-safety-invariants-lt4sh-home-defense-and-real-tank-wall-preserved"
              (and (not (eq? (tactical-op-plan-op-mode p-2sh-no-bypass) 'commit-push))
                   (eq? (tactical-op-plan-op-mode p-home-first) 'defend-home)
                   (eq? (tactical-op-plan-op-mode p-real-tanks-hold) 'pre-arc-hold))
              (format "2sh=~a home=~a tanks=~a"
                      (tactical-op-plan-op-mode p-2sh-no-bypass)
                      (tactical-op-plan-op-mode p-home-first)
                      (tactical-op-plan-op-mode p-real-tanks-hold))))

(printf "\n=== Loop 93 Burrow & Swarm Host Tactics Summary: ~a/~a passed, ~a failed ===\n"
        tests-passed tests-run tests-failed)
(when (> tests-failed 0)
  (exit 1))
