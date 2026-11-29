#lang racket/base

;; =============================================================================
;; `tests/l91-terran-multiprong-leapfrog-micro-test.rkt`
;; Comprehensive regression & Main-Army Negative Guard suite for:
;;   1. `lib/plan/terran-addon-swap.rkt` (readiness-driven 2:37 Factory-Reactor + Starport TechLab swap)
;;   2. `lib/plan/static-defense.rkt` (zero unescrowed PF morph leak + 4.10/5.0.14 Battery Overcharge gate)
;;      & `lib/plan/map-elements-and-experiments.rkt` (1-spotter Watchtower capture + negative guards)
;;   3. `lib/tactics/multiprong-coordinator.rkt` (OWM dim5 parity gate, Terran Medivac Drop Prong +
;;      healing reserve negative guard, <= 8-sup move-out counterattack)
;;      & `lib/plan/multitask-harass-and-proxy.rkt` (home Widow Mine load-transport 3668, fast-only runby,
;;      >= 20t flank waypoint, 4-6 forward out-of-vision Baneling morphs)
;;   4. `lib/tactics/concave-positioning.rkt`, `lib/tactics/unit-mode-micro.rkt`,
;;      & `lib/tactics/unit-combat-micro.rkt` (2/3 Tank & 50% Lurker leapfrog + defending/outnumbered
;;      negative guard, Viper 2.5t Lurker-arc tether & <= 15t forward Consume, Tempest domain-exact
;;      10.0t ground range + Revelation weighting, <= 11.0t Bio splash micro-arc, >= 24-sup 65%/35%
;;      >= 60 deg Ling-Bane 2-corridor split, >= 3.8t Widow Mine stagger at <= 13.5t, cloaked >= 75e
;;      Ghost forward EMP/Snipe lead, and dual-patch 4.10/5.0.14 Hydralisk Lunge 4109 + 3.6s lingering
;;      Microbial Shroud 4111 + outnumbered/Tank-line negative guard).
;; =============================================================================

(require racket/list
         racket/math
         racket/set
         "../lib/sc2-game-constants.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/plan/terran-addon-swap.rkt"
         "../lib/plan/static-defense.rkt"
         "../lib/plan/map-elements-and-experiments.rkt"
         (only-in "../lib/plan/multitask-harass-and-proxy.rkt"
                  plan-widow-mine-drop-and-runby
                  widow-mine-runby-plan-directives
                  plan-coordinated-runby-tactics
                  harass-directive->sexp)
         "../lib/tactics/multiprong-coordinator.rkt"
         "../lib/tactics/concave-positioning.rkt"
         (only-in "../lib/tactics/unit-mode-micro.rkt"
                  WIDOW-MINE-MIN-STAGGER-SPACING
                  plan-widow-mine-modes
                  unit-mode-directive->sexp)
         "../lib/tactics/unit-combat-micro.rkt")

(define pass-cnt 0)
(define fail-cnt 0)

(define (check-true label ok? [detail ""])
  (if ok?
      (set! pass-cnt (add1 pass-cnt))
      (begin
        (set! fail-cnt (add1 fail-cnt))
        (eprintf "FAIL [~a]: ~a\n" label detail))))

(define (pt-dist x1 y1 x2 y2)
  (sqrt (+ (sqr (- x1 x2)) (sqr (- y1 y2)))))

(define (mk-u id type x y
              #:hp [hp 100.0]
              #:max-hp [max-hp #f]
              #:shield [sh 0.0]
              #:max-shield [max-sh #f]
              #:energy [en 0.0]
              #:flying [fly? #f]
              #:cloak [clk #f]
              #:w-cd [wcd 0.0]
              #:buffs [buffs '()]
              #:cargo-used [cargo 0]
              #:cargo-max [cmax 8]
              #:sieged [sieged? #f]
              #:burrowed [burrowed? #f]
              #:revealed [rev? #f])
  (define eff-max-sh (or max-sh (if (> sh 0.0) (max sh 80.0) 0.0)))
  (define h0
    (hash 'id id 'tag id 'type type 'unit-type type
          'x x 'y y 'z 10.0
          'hp hp 'health hp 'max-hp (or max-hp hp) 'health-max (or max-hp hp)
          'shields sh 'shield sh 'max-shields eff-max-sh 'shield-max eff-max-sh
          'energy en 'max-energy 200.0
          'flying fly? 'is-flying fly?
          'weapon-cooldown wcd 'weapon_cooldown wcd
          'buffs buffs 'build-progress 1.0
          'cargo-space-taken cargo 'cargo-space-max cmax
          'sieged sieged? 'burrowed burrowed? 'is-burrowed burrowed?
          'revealed? rev?
          'alliance 1))
  (if clk (hash-set h0 'cloak clk) h0))

;; =============================================================================
;; 1. Readiness-Driven Addon Swap (2:37 Factory-Reactor + Starport TechLab + Negative Guard)
;; =============================================================================
(let ()
  (reset-terran-addon-swap-locks!)
  (define f-237 (SC2-SECONDS->FRAMES 157.0)) ; 2:37 < old 3:18.6 gate!
  (define rax-rx
    (hash 'id 101 'type 'barracks 'x 36.0 'y 32.0 'build-progress 1.0
          'has-addon? #t 'addon-type 'barracks-reactor 'addon-tag 102
          'addon-x 38.5 'addon-y 31.5 'busy? #f 'order-count 0))
  (define rx-ad
    (hash 'id 102 'type 'barracks-reactor 'x 38.5 'y 31.5 'build-progress 1.0))
  (define bare-fac
    (hash 'id 103 'type 'factory 'x 36.0 'y 37.0 'build-progress 1.0
          'has-addon? #f 'busy? #f 'order-count 0))
  (define obs-237
    (hash 'race 'Terran 'frame f-237
          'base-x 32.0 'base-y 32.0 'nat-x 48.0 'nat-y 48.0
          'ally-buildings (list rax-rx rx-ad bare-fac)
          'enemy-units '()
          'desired-addons (hash 'factory-reactor? #t)))
  (define acts-237 (plan-terran-addon-swap obs-237))
  (check-true "addon-swap-readiness-2m37-fires-before-3m18"
              (and (pair? acts-237)
                   (equal? (car acts-237) '(terran-addon-swap 101 103 38.5 31.5)))
              (format "acts-237=~a" acts-237))

  ;; Starport TechLab donation when targeting Raven / Banshee Cloak
  (reset-terran-addon-swap-locks!)
  (define fac-tl
    (hash 'id 201 'type 'factory 'x 40.0 'y 32.0 'build-progress 1.0
          'has-addon? #t 'addon-type 'factory-techlab 'addon-tag 202
          'addon-x 42.5 'addon-y 31.5 'busy? #f 'order-count 0))
  (define tl-ad
    (hash 'id 202 'type 'factory-techlab 'x 42.5 'y 31.5 'build-progress 1.0))
  (define bare-sp
    (hash 'id 203 'type 'starport 'x 40.0 'y 37.0 'build-progress 1.0
          'has-addon? #f 'busy? #f 'order-count 0))
  (define obs-sp-tl
    (hash 'race 'Terran 'frame (SC2-SECONDS->FRAMES 210.0)
          'base-x 32.0 'base-y 32.0 'nat-x 48.0 'nat-y 48.0
          'ally-buildings (list fac-tl tl-ad bare-sp)
          'enemy-units '()
          'target-units '(raven)))
  (define acts-sp-tl (plan-terran-addon-swap obs-sp-tl))
  (check-true "addon-swap-starport-techlab-for-raven"
              (and (pair? acts-sp-tl)
                   (equal? (car acts-sp-tl) '(terran-addon-swap 201 203 42.5 31.5)))
              (format "acts-sp-tl=~a" acts-sp-tl))

  ;; Negative Guard: Do NOT strip Barracks TechLab onto bare Starport when no Starport TechLab is targeted
  (reset-terran-addon-swap-locks!)
  (define rax-tl
    (hash 'id 301 'type 'barracks 'x 40.0 'y 32.0 'build-progress 1.0
          'has-addon? #t 'addon-type 'barracks-techlab 'addon-tag 302
          'addon-x 42.5 'addon-y 31.5 'busy? #f 'order-count 0))
  (define btl-ad
    (hash 'id 302 'type 'barracks-techlab 'x 42.5 'y 31.5 'build-progress 1.0))
  (define obs-no-sp-tl
    (hash 'race 'Terran 'frame (SC2-SECONDS->FRAMES 210.0)
          'base-x 32.0 'base-y 32.0 'nat-x 48.0 'nat-y 48.0
          'ally-buildings (list rax-tl btl-ad bare-sp)
          'enemy-units '()
          'target-units '(medivac marine)))
  (define acts-no-sp-tl (plan-terran-addon-swap obs-no-sp-tl))
  (check-true "addon-swap-neg-guard-preserves-rax-techlab-when-medivac-only"
              (null? acts-no-sp-tl)
              (format "acts-no-sp-tl=~a" acts-no-sp-tl)))

;; =============================================================================
;; 2. Static Defense Escrow Hygiene + 4.10/5.0.14 Battery Gate + Watchtower Spotter
;; =============================================================================
(let ()
  ;; (a) Zero unescrowed `(morph ... planetary-fortress)` leak from `plan-planetary-fortress-tactics`
  (define pf-obs
    (hash 'race 'Terran 'minerals 600 'gas 400
          'base-x 32.0 'base-y 32.0 'nat-x 48.0 'nat-y 48.0
          'ally-buildings
          (list (hash 'id 401 'type 'command-center 'x 64.0 'y 48.0 'hp 1500.0 'max-hp 1500.0 'build-progress 1.0)
                (hash 'id 402 'type 'engineering-bay 'x 35.0 'y 35.0 'hp 850.0 'max-hp 850.0 'build-progress 1.0)
                (hash 'id 403 'type 'planetary-fortress 'x 80.0 'y 48.0 'hp 900.0 'max-hp 1500.0 'build-progress 1.0))
          'ally-units
          (list (mk-u 410 'scv 82.0 48.0 #:hp 45.0))
          'enemy-units
          (list (mk-u 420 'zergling 83.0 48.0 #:hp 35.0)
                (mk-u 421 'zergling 83.5 48.5 #:hp 35.0))))
  (define pf-acts (plan-planetary-fortress-tactics pf-obs))
  (define any-pf-morph?
    (ormap (lambda (a) (and (pair? a) (eq? (car a) 'morph))) pf-acts))
  (define any-pf-repair?
    (ormap (lambda (a) (and (pair? a) (eq? (car a) 'repair))) pf-acts))
  (check-true "static-def-zero-unescrowed-pf-morph-retains-repair"
              (and (not any-pf-morph?) any-pf-repair?)
              (format "pf-acts=~a" pf-acts))

  ;; (b) Dual-patch `4107` (`battery-overcharge`) vs `4126` (`nexus-energy-recharge`)
  (define sb-obs
    (hash 'race 'Protoss 'base-x 32.0 'base-y 32.0
          'ally-buildings
          (list (hash 'id 501 'type 'nexus 'x 48.0 'y 48.0 'hp 1000.0 'max-hp 1000.0
                      'energy 75.0 'max-energy 200.0 'build-progress 1.0)
                (hash 'id 502 'type 'shield-battery 'x 51.0 'y 48.0 'hp 150.0 'max-hp 150.0
                      'energy 100.0 'max-energy 100.0 'build-progress 1.0))
          'ally-units
          (list (mk-u 510 'stalker 52.0 48.0 #:hp 60.0 #:max-hp 80.0 #:shield 10.0)
                (mk-u 511 'high-templar 47.0 48.0 #:hp 40.0 #:shield 40.0 #:energy 50.0))
          'enemy-units
          (list (mk-u 520 'marauder 55.0 48.0 #:hp 125.0))))
  (set-sc2-live-data-loaded! #t)
  (register-sc2-live-ability-availability! 4107 #t)
  (define sb-410 (plan-shield-battery-and-nexus-overcharge-tactics sb-obs))
  (register-sc2-live-ability-availability! 4107 #f)
  (define sb-5014 (plan-shield-battery-and-nexus-overcharge-tactics sb-obs))
  (reset-sc2-live-availability-tables!)
  (check-true "static-def-dual-patch-4107-vs-4126-switch"
              (and (ormap (lambda (a) (equal? a '(cast-spell 501 battery-overcharge 502))) sb-410)
                   (not (ormap (lambda (a) (and (pair? a) (eq? (caddr a) 'battery-overcharge))) sb-5014))
                   (ormap (lambda (a) (equal? a '(cast-spell 501 nexus-energy-recharge 511))) sb-5014))
              (format "sb-410=~a sb-5014=~a" sb-410 sb-5014))

  ;; (c) Watchtower 1-spotter capture + Negative Guards
  (define tower (hash 'id 601 'type-id 149 'x 90.0 'y 90.0))
  (define squad-ok
    (for/list ([i (in-range 8)])
      (mk-u (+ 610 i) 'marine (+ 50.0 i) 50.0 #:hp 45.0)))
  (define ths (list (hash 'id 600 'type 'command-center 'x 32.0 'y 32.0 'hp 1500.0)))
  (define wt-ok (plan-watchtower-spotter-capture squad-ok (list tower) '() #:ally-townhalls ths))
  ;; Negative guard 1: < 6 combat supply -> 0 peeled
  (define wt-low-sup (plan-watchtower-spotter-capture (take squad-ok 3) (list tower) '() #:ally-townhalls ths))
  ;; Negative guard 2: enemy within <= 14t of tower -> 0 peeled
  (define wt-contested
    (plan-watchtower-spotter-capture squad-ok (list tower)
                                     (list (mk-u 690 'stalker 95.0 90.0 #:hp 80.0))
                                     #:ally-townhalls ths))
  ;; Negative guard 3: home TownHall under attack -> 0 peeled
  (define wt-home-atk
    (plan-watchtower-spotter-capture squad-ok (list tower)
                                     (list (mk-u 691 'roach 38.0 32.0 #:hp 145.0))
                                     #:ally-townhalls ths))
  (check-true "watchtower-1-spotter-and-negative-guards"
              (and (= (length wt-ok) 1)
                   (MapElementDirective? (car wt-ok))
                   (eq? (car (MapElementDirective-sexp (car wt-ok))) 'move)
                   (null? wt-low-sup)
                   (null? wt-contested)
                   (null? wt-home-atk))
              (format "ok=~a low=~a cont=~a home=~a" wt-ok wt-low-sup wt-contested wt-home-atk)))

;; =============================================================================
;; 3. Multiprong Coordinator (OWM dim5, Medivac Drop Prong, <= 8-sup Counterattack,
;;    Widow Mine Home Load 3668, Fast-Only Runby + Forward Baneling Morph)
;; =============================================================================
(let ()
  ;; (a) Terran Medivac Drop Prong lifecycle + Healing Reserve Negative Guard
  (define drop-st (make-hasheq))
  (define bio-8
    (for/list ([i (in-range 8)])
      (mk-u (+ 710 i) 'marine (+ 33.0 (* 0.4 i)) 33.0 #:hp 45.0)))
  (define med-1 (mk-u 701 'medivac 34.0 34.0 #:hp 150.0 #:energy 60.0 #:flying #t))
  (define med-2 (mk-u 702 'medivac 35.0 34.0 #:hp 150.0 #:energy 60.0 #:flying #t))
  (define med-3 (mk-u 703 'medivac 36.0 34.0 #:hp 150.0 #:energy 60.0 #:flying #t))

  ;; Negative Guard: Only 2 Medivacs + Bio (0 Widow Mines) -> reserve both healers for main Bio (`#f`)!
  (define drop-neg-2med
    (plan-terran-medivac-drop-prong
     #:medivacs (list med-1 med-2)
     #:combat-units bio-8
     #:enemy-units '()
     #:enemy-base-pts '((150.0 . 150.0))
     #:enemy-army-cx 100.0 #:enemy-army-cy 100.0
     #:base-x 32.0 #:base-y 32.0
     #:frame (SC2-SECONDS->FRAMES 300.0)
     #:drop-state drop-st))
  ;; With 3 Medivacs, 1 raids while >= 2 healers stay with main Bio -> emits `load-transport`!
  (define drop-load
    (plan-terran-medivac-drop-prong
     #:medivacs (list med-1 med-2 med-3)
     #:combat-units bio-8
     #:enemy-units '()
     #:enemy-base-pts '((150.0 . 150.0))
     #:enemy-army-cx 100.0 #:enemy-army-cy 100.0
     #:base-x 32.0 #:base-y 32.0
     #:frame (SC2-SECONDS->FRAMES 300.0)
     #:drop-state drop-st))
  ;; Loaded Medivac in flight routes along dead-space map edge away from center enemy army (100, 100)
  (define med-loaded (mk-u 701 'medivac 60.0 40.0 #:hp 150.0 #:energy 60.0 #:flying #t #:cargo-used 8))
  (define drop-flight
    (plan-terran-medivac-drop-prong
     #:medivacs (list med-loaded med-2 med-3)
     #:combat-units bio-8
     #:enemy-units '()
     #:enemy-base-pts '((150.0 . 150.0))
     #:enemy-army-cx 95.0 #:enemy-army-cy 95.0
     #:base-x 32.0 #:base-y 32.0
     #:map-width 180.0 #:map-height 180.0
     #:frame (SC2-SECONDS->FRAMES 305.0)
     #:drop-state drop-st))
  ;; Loaded Medivac arriving at enemy mineral line -> `medivac-boost` + `unload-all-at`!
  (define med-arrive (mk-u 701 'medivac 150.5 150.5 #:hp 150.0 #:energy 60.0 #:flying #t #:cargo-used 8))
  (define drop-unload
    (plan-terran-medivac-drop-prong
     #:medivacs (list med-arrive med-2 med-3)
     #:combat-units bio-8
     #:enemy-units (list (mk-u 790 'drone 150.0 150.0 #:hp 40.0))
     #:enemy-base-pts '((150.0 . 150.0))
     #:enemy-army-cx 95.0 #:enemy-army-cy 95.0
     #:base-x 32.0 #:base-y 32.0
     #:frame (SC2-SECONDS->FRAMES 325.0)
     #:drop-state drop-st))
  (check-true "medivac-drop-prong-load-edge-boost-unload-and-healer-reserve"
              (and (not drop-neg-2med)
                   (hash? drop-load)
                   (eq? (hash-ref drop-load 'stage) 'load-transport)
                   (ormap (lambda (a) (and (pair? a) (eq? (car a) 'load-transport)))
                          (hash-ref drop-load 'actions))
                   (hash? drop-flight)
                   (eq? (hash-ref drop-flight 'stage) 'dead-space-edge-flight)
                   (hash? drop-unload)
                   (eq? (hash-ref drop-unload 'stage) 'boost-unload)
                   (ormap (lambda (a) (equal? a '(cast-spell 701 medivac-boost 701)))
                          (hash-ref drop-unload 'actions))
                   (ormap (lambda (a) (and (pair? a) (eq? (car a) 'unload-all-at)))
                          (hash-ref drop-unload 'actions)))
              (format "neg=~a load=~a flight=~a unload=~a"
                      drop-neg-2med drop-load drop-flight drop-unload))

  ;; (b) OWM `dim5` (`#:imminent-enemy-supply`) blocks premature Mode 4 (`'two-prong-sync`) push when enemy wave is imminent
  (define mp-st1 (make-multiprong-state))
  (define mp-st2 (make-multiprong-state))
  (define core-stalkers
    (append (for/list ([i (in-range 16)])
              (mk-u (+ 800 i) 'stalker (+ 120.0 (* 0.2 i)) 140.0 #:hp 80.0 #:shield 80.0))
            (for/list ([i (in-range 4)])
              (mk-u (+ 830 i) 'zealot (+ 142.0 (* 0.2 i)) 108.0 #:hp 100.0 #:shield 50.0))))
  (define vis-enemy
    (for/list ([i (in-range 8)])
      (mk-u (+ 850 i) 'marauder (+ 154.0 (* 0.2 i)) 154.0 #:hp 125.0)))
  (define ally-ths-mp
    (list (hash 'id 880 'type 'nexus 'x 30.0 'y 30.0 'hp 1000.0 'build-progress 1.0)
          (hash 'id 881 'type 'nexus 'x 55.0 'y 34.0 'hp 1000.0 'build-progress 1.0)))
  (define enemy-ths-mp
    (list (hash 'id 890 'type 'command-center 'x 155.0 'y 155.0 'hp 1500.0 'build-progress 1.0)
          (hash 'id 891 'type 'command-center 'x 155.0 'y 110.0 'hp 1500.0 'build-progress 1.0)))
  (define r-no-dim5
    (step-multiprong-coordinator!
     mp-st1
     #:frame (SC2-SECONDS->FRAMES 360.0)
     #:live-obs? #t
     #:race 'Protoss
     #:ally-units core-stalkers
     #:combat-units core-stalkers
     #:ally-townhalls ally-ths-mp
     #:enemy-units vis-enemy
     #:enemy-townhalls enemy-ths-mp
     #:enemy-buildings enemy-ths-mp
     #:base-x 30.0 #:base-y 30.0
     #:enemy-x 155.0 #:enemy-y 155.0
     #:imminent-enemy-supply 0.0))
  (define r-high-dim5
    (step-multiprong-coordinator!
     mp-st2
     #:frame (SC2-SECONDS->FRAMES 360.0)
     #:live-obs? #t
     #:race 'Protoss
     #:ally-units core-stalkers
     #:combat-units core-stalkers
     #:ally-townhalls ally-ths-mp
     #:enemy-units vis-enemy
     #:enemy-townhalls enemy-ths-mp
     #:enemy-buildings enemy-ths-mp
     #:base-x 30.0 #:base-y 30.0
     #:enemy-x 155.0 #:enemy-y 155.0
     #:imminent-enemy-supply 52.0))
  (check-true "multiprong-owm-dim5-imminent-enemy-supply-gates-parity"
              (and (eq? (multiprong-result-mode r-no-dim5) 'two-prong-sync)
                   (not (eq? (multiprong-result-mode r-high-dim5) 'two-prong-sync)))
              (format "no-dim5=~a high-dim5=~a"
                      (multiprong-result-mode r-no-dim5)
                      (multiprong-result-mode r-high-dim5)))

  ;; (c) <= 8-supply Ling counterattack fires when enemy moves out > 28t from natural even at < 0.90x ratio
  (define mp-st3 (make-multiprong-state))
  (define z-lings
    (append
     (for/list ([i (in-range 14)])
       (mk-u (+ 900 i) 'zergling (+ 60.0 (* 0.3 i)) 60.0 #:hp 35.0))
     (for/list ([i (in-range 6)])
       (mk-u (+ 920 i) 'roach (+ 55.0 (* 0.5 i)) 55.0 #:hp 145.0))))
  (define big-moved-out-enemy
    (for/list ([i (in-range 24)])
      (mk-u (+ 950 i) 'marine (+ 85.0 (* 0.3 i)) 85.0 #:hp 45.0)))
  (define z-ally-ths
    (list (hash 'id 980 'type 'hatchery 'x 30.0 'y 30.0 'hp 1500.0 'build-progress 1.0)
          (hash 'id 981 'type 'hatchery 'x 55.0 'y 34.0 'hp 1500.0 'build-progress 1.0)))
  (define z-enemy-ths
    (list (hash 'id 990 'type 'command-center 'x 150.0 'y 150.0 'hp 1500.0 'build-progress 1.0)
          (hash 'id 991 'type 'command-center 'x 132.0 'y 140.0 'hp 1500.0 'build-progress 1.0)))
  (define r-moveout-bs
    (step-multiprong-coordinator!
     mp-st3
     #:frame (SC2-SECONDS->FRAMES 330.0)
     #:live-obs? #t
     #:race 'Zerg
     #:ally-units z-lings
     #:combat-units z-lings
     #:ally-townhalls z-ally-ths
     #:enemy-units big-moved-out-enemy
     #:enemy-townhalls z-enemy-ths
     #:enemy-buildings z-enemy-ths
     #:base-x 30.0 #:base-y 30.0
     #:enemy-x 150.0 #:enemy-y 150.0
     #:imminent-enemy-supply 6.0))
  (check-true "multiprong-8sup-ling-counterattack-on-enemy-moveout-under-090x"
              (and (eq? (multiprong-result-mode r-moveout-bs) 'counter-backstab)
                   (> (set-count (multiprong-result-handled-tags r-moveout-bs)) 0)
                   (<= (set-count (multiprong-result-handled-tags r-moveout-bs)) 16))
              (format "mode=~a handled=~a"
                      (multiprong-result-mode r-moveout-bs)
                      (set-count (multiprong-result-handled-tags r-moveout-bs))))

  ;; (d) Home Widow Mine boards Medivac via `load-transport` (3668) instead of walking across map
  (define wm-home1 (mk-u 1001 'widow-mine 35.0 34.0 #:hp 90.0))
  (define wm-home2 (mk-u 1002 'widow-mine 36.0 34.0 #:hp 90.0))
  (define wm-med (mk-u 1003 'medivac 35.5 34.5 #:hp 150.0 #:flying #t #:cargo-used 0))
  (define wm-hellion1 (mk-u 1004 'hellion 90.0 60.0 #:hp 90.0))
  (define wm-hellion2 (mk-u 1005 'hellion 91.0 60.0 #:hp 90.0))
  (define wm-dirs
    (plan-widow-mine-drop-and-runby
     (list wm-home1 wm-home2 wm-med wm-hellion1 wm-hellion2)
     (list (mk-u 1050 'drone 148.0 148.0 #:hp 40.0))
     #:home-x 32.0 #:home-y 32.0
     #:enemy-main-x 150.0 #:enemy-main-y 150.0
     #:enemy-targets '((150.0 . 150.0) (130.0 . 145.0))))
  (define wm-sexps (map harass-directive->sexp (widow-mine-runby-plan-directives wm-dirs)))
  (check-true "widow-mine-drop-loads-transport-3668-at-home-never-walks"
              (and (ormap (lambda (s) (equal? s '(load-transport 1003 1001))) wm-sexps)
                   (not (ormap (lambda (s)
                                 (and (pair? s)
                                      (eq? (car s) 'move)
                                      (memv (cadr s) '(1001 1002))
                                      (> (caddr s) 80.0)))
                               wm-sexps)))
              (format "wm-sexps=~a" wm-sexps))

  ;; (e) Fast-only runby (0 Roaches/Banelings pulled) + >= 20t flank + 4-6 forward out-of-vision Baneling morphs
  (define rb-lings-far
    (append
     (for/list ([i (in-range 8)])
       (mk-u (+ 1100 i) 'zergling (+ 60.0 (* 0.2 i)) 60.0 #:hp 35.0))
     (list (mk-u 1150 'roach 60.0 61.0 #:hp 145.0)
           (mk-u 1151 'baneling 60.0 62.0 #:hp 30.0))))
  (define rb-enemy-mid (list (mk-u 1180 'immortal 95.0 95.0 #:hp 200.0 #:shield 100.0)))
  (define rb-far-dirs
    (plan-coordinated-runby-tactics
     rb-lings-far rb-enemy-mid
     #:home-x 32.0 #:home-y 32.0
     #:enemy-main-x 150.0 #:enemy-main-y 150.0
     #:enemy-targets '((130.0 . 130.0))))
  (define rb-far-sexps (map harass-directive->sexp rb-far-dirs))
  (define roach-or-bane-pulled?
    (ormap (lambda (s) (and (pair? s) (memv (cadr s) '(1150 1151)))) rb-far-sexps))
  (define flank-clears-20t?
    (and (pair? rb-far-sexps)
         (let ([s0 (car rb-far-sexps)])
           (and (memq (car s0) '(move attack-pos))
                (>= (pt-dist (caddr s0) (cadddr s0) 95.0 95.0) 19.9)))))

  ;; Forward Lings at d = 16.0t (`14..18t`) out of enemy vision -> morph 4-6 Banelings!
  (define rb-lings-fwd
    (for/list ([i (in-range 10)])
      (mk-u (+ 1200 i) 'zergling 114.0 (+ 130.0 (* 0.2 i)) #:hp 35.0)))
  (define rb-fwd-dirs
    (plan-coordinated-runby-tactics
     rb-lings-fwd
     (list (mk-u 1290 'probe 130.0 130.0 #:hp 20.0 #:shield 20.0))
     #:home-x 32.0 #:home-y 32.0
     #:enemy-main-x 150.0 #:enemy-main-y 150.0
     #:enemy-targets '((130.0 . 130.0))
     #:force-commit? #t
     #:baneling-nest-ready? #t
     #:minerals 300 #:gas 200))
  (define morph-bane-cnt
    (count (lambda (s) (and (pair? s) (eq? (car s) 'cast-spell) (eq? (caddr s) 'morph-baneling)))
           (map harass-directive->sexp rb-fwd-dirs)))
  (check-true "runby-fast-only-20t-flank-and-4to6-forward-baneling-morph"
              (and (not roach-or-bane-pulled?)
                   flank-clears-20t?
                   (>= morph-bane-cnt 4)
                   (<= morph-bane-cnt 6))
              (format "pulled-slow=~a flank-ok=~a morph-cnt=~a"
                      roach-or-bane-pulled? flank-clears-20t? morph-bane-cnt)))

;; =============================================================================
;; 4. Leapfrog (Tanks & Lurkers), Viper Lurker Tether, Tempest Domain Range &
;;    Revelation, Splash Arc, 2-Corridor Ling-Bane, Widow Mine Stagger, Ghost Lead,
;;    and Dual-Patch 4.10/5.0.14 Hydralisk Lunge + Lingering Shroud
;; =============================================================================
(let ()
  ;; (a) 2/3 Siege Tank Leapfrog + Defending/Outnumbered Negative Guards
  (define lf-st (make-hasheq))
  (define tanks-3
    (list (mk-u 2001 'siege-tank-sieged 84.0 69.0 #:hp 175.0 #:sieged #t)
          (mk-u 2002 'siege-tank-sieged 87.5 70.0 #:hp 175.0 #:sieged #t)
          (mk-u 2003 'siege-tank-sieged 88.0 71.0 #:hp 175.0 #:sieged #t)))
  (define lf-tanks
    (plan-fractional-siege-leapfrog
     tanks-3 100.0 70.0 (SC2-SECONDS->FRAMES 200.0)
     #:sieged-pred (lambda (u) (eq? (hash-ref u 'type) 'siege-tank-sieged))
     #:anchor-fraction (/ 2.0 3.0)
     #:step-dist 4.5
     #:min-leapfrog-dist 11.0
     #:max-leapfrog-dist 22.0
     #:state-ht lf-st))
  ;; Negative Guards: defending home OR outnumbered -> empty hash (0 unsieges!)
  (define lf-defending
    (plan-fractional-siege-leapfrog
     tanks-3 100.0 70.0 (SC2-SECONDS->FRAMES 210.0)
     #:sieged-pred (lambda (u) (eq? (hash-ref u 'type) 'siege-tank-sieged))
     #:defending-home? #t))
  (define lf-outnumbered
    (plan-fractional-siege-leapfrog
     tanks-3 100.0 70.0 (SC2-SECONDS->FRAMES 210.0)
     #:sieged-pred (lambda (u) (eq? (hash-ref u 'type) 'siege-tank-sieged))
     #:outnumbered? #t))
  (check-true "siege-tank-2of3-leapfrog-and-negative-guards"
              (and (eq? (hash-ref lf-tanks 2001 #f) 'unsiege)
                   (eq? (hash-ref lf-tanks 2002 #f) 'hold-sieged)
                   (eq? (hash-ref lf-tanks 2003 #f) 'hold-sieged)
                   (zero? (hash-count lf-defending))
                   (zero? (hash-count lf-outnumbered)))
              (format "lf-tanks=~a def=~a outnum=~a" lf-tanks lf-defending lf-outnumbered))

  ;; Live `run-unit-combat-micro!` Lurker 50% Leapfrog (2 rear unburrow, 2 front hold burrowed at 10t)
  (define lurkers-4
    (list (mk-u 2101 'lurker-mp-burrowed 88.0 69.0 #:hp 200.0 #:burrowed #t)
          (mk-u 2102 'lurker-mp-burrowed 88.5 71.0 #:hp 200.0 #:burrowed #t)
          (mk-u 2103 'lurker-mp-burrowed 91.5 69.5 #:hp 200.0 #:burrowed #t)
          (mk-u 2104 'lurker-mp-burrowed 92.0 70.5 #:hp 200.0 #:burrowed #t)))
  (define lurk-enemies (list (mk-u 2150 'stalker 100.0 70.0 #:hp 80.0 #:shield 80.0)))
  (define lurk-acts '())
  (define lurk-ctx
    (make-combat-micro-ctx
     #:obs (hasheq 'race 'Zerg 'frame (SC2-SECONDS->FRAMES 300.0) 'map-width 180.0 'map-height 180.0)
     #:frame (SC2-SECONDS->FRAMES 300.0)
     #:live-obs? #t
     #:live-upgrades-tracked? #t
     #:researched-upgs '(seismic-spines)
     #:ally-units lurkers-4
     #:combat-units lurkers-4
     #:enemy-units lurk-enemies
     #:engagement-enemies lurk-enemies
     #:local-val-ratio 1.25
     #:emit! (lambda (a) (set! lurk-acts (cons a lurk-acts)))
     #:emit-preserved! (lambda (a) (set! lurk-acts (cons a lurk-acts)))))
  (run-unit-combat-micro! lurk-ctx)
  (define unburrow-ids
    (for/list ([a (in-list lurk-acts)]
               #:when (and (pair? a) (eq? (car a) 'cast-spell) (eq? (caddr a) 'unburrow-lurker)))
      (cadr a)))
  (define firing-ids
    (for/list ([a (in-list lurk-acts)]
               #:when (and (pair? a) (eq? (car a) 'attack-unit)))
      (cadr a)))
  (check-true "lurker-50pct-leapfrog-unburrows-rear-keeps-front-covering"
              (and (= (length unburrow-ids) 2)
                   (memv 2101 unburrow-ids)
                   (memv 2102 unburrow-ids)
                   (memv 2103 firing-ids)
                   (memv 2104 firing-ids))
              (format "lurk-acts=~a" lurk-acts))

  ;; (b) Viper 2.5t Lurker-arc tether + forward <= 15.0t non-TH Consume preference
  (define viper-u (mk-u 2201 'viper 96.0 70.0 #:hp 150.0 #:energy 50.0 #:flying #t))
  (define v-pos-ctx (build-combat-positioning-context (cons viper-u lurkers-4) lurk-enemies))
  (define-values (vlx vly) (compute-caster-rear-leash-pt v-pos-ctx viper-u #:rear-dist 2.5))
  (define consume-ctx
    (make-combat-micro-ctx
     #:ally-bldgs (list (hash 'id 2210 'type 'hatchery 'x 80.0 'y 70.0 'hp 1500.0 'build-progress 1.0)
                        (hash 'id 2211 'type 'evolution-chamber 'x 82.0 'y 70.0 'hp 750.0 'build-progress 1.0))
     #:base-x 32.0 #:base-y 32.0))
  (define best-cb (l34-viper-find-consume-bldg consume-ctx 90.0 70.0))
  (check-true "viper-tethers-behind-lurker-arc-and-prefers-forward-non-th-consume"
              (and vlx vly (< vlx 89.0)
                   (hash? best-cb) (= (hash-ref best-cb 'id) 2211))
              (format "vlx=~a vly=~a best-cb=~a" vlx vly best-cb))

  ;; (c) Domain-Exact Tempest range (10.0t ground, <= 9.7t kite cap) + Oracle Revelation target priority
  (define tp-cd (mk-u 2301 'tempest 92.0 70.0 #:hp 200.0 #:shield 100.0 #:flying #t #:w-cd 1.5))
  (define tp-ready (mk-u 2302 'tempest 90.5 70.0 #:hp 200.0 #:shield 100.0 #:flying #t #:w-cd 0.0))
  (define tp-enemies
    (list (mk-u 2350 'marine 99.5 70.0 #:hp 45.0)
          (mk-u 2351 'siege-tank-sieged 103.0 70.0 #:hp 175.0 #:sieged #t #:buffs '(oracle-revelation))))
  ;; Tempest on cooldown vs ground Marine at x=99.5 (d=7.5t < 8.8t): kites strictly <= 9.7t from Marine (x >= 89.8)!
  (define tp-kite-acts '())
  (run-unit-combat-micro!
   (make-combat-micro-ctx
    #:obs (hasheq 'race 'Protoss 'frame 2000 'map-width 180.0 'map-height 180.0)
    #:frame 2000 #:live-obs? #t
    #:ally-units (list tp-cd) #:combat-units (list tp-cd)
    #:enemy-units (list (car tp-enemies)) #:engagement-enemies (list (car tp-enemies))
    #:emit! (lambda (a) (set! tp-kite-acts (cons a tp-kite-acts)))
    #:emit-preserved! (lambda (a) (set! tp-kite-acts (cons a tp-kite-acts)))))
  (define tp-k-act (and (pair? tp-kite-acts) (car tp-kite-acts)))
  ;; Tempest ready with Revealed Sieged Tank at d=12.5t vs unrevealed Marine at d=9.0t -> prioritizes Revealed Tank (2351)!
  (define tp-rev-acts '())
  (run-unit-combat-micro!
   (make-combat-micro-ctx
    #:obs (hasheq 'race 'Protoss 'frame 2000 'map-width 180.0 'map-height 180.0)
    #:frame 2000 #:live-obs? #t
    #:ally-units (list tp-ready) #:combat-units (list tp-ready)
    #:enemy-units tp-enemies #:engagement-enemies tp-enemies
    #:emit! (lambda (a) (set! tp-rev-acts (cons a tp-rev-acts)))
    #:emit-preserved! (lambda (a) (set! tp-rev-acts (cons a tp-rev-acts)))))
  (check-true "tempest-domain-exact-ground-kite-and-revelation-priority"
              (and (pair? tp-k-act)
                   (eq? (car tp-k-act) 'kite)
                   (>= (caddr tp-k-act) 89.7) ; <= 9.8t from ground target at 99.5 (never 14t!)
                   (ormap (lambda (a) (equal? a '(attack-unit 2302 2351))) tp-rev-acts))
              (format "kite=~a rev=~a" tp-k-act tp-rev-acts))

  ;; (d) Pre-contact <= 11.0t Bio splash micro-arc + >= 24-supply Ling-Bane 2-corridor (>= 60 deg) split
  (define bio-clump
    (cons (mk-u 2400 'marauder 92.0 70.0 #:hp 125.0)
          (for/list ([i (in-range 5)])
            (mk-u (+ 2401 i) 'marine 91.5 (+ 69.8 (* 0.1 i)) #:hp 45.0 #:w-cd 0.3))))
  (define col-splash (list (mk-u 2450 'colossus 100.0 70.0 #:hp 200.0 #:shield 150.0)))
  (define sp-ctx (build-combat-positioning-context bio-clump col-splash))
  (define sp-ys
    (filter values
            (for/list ([m (in-list (cdr bio-clump))])
              (define-values (sx sy) (compute-pre-contact-splash-arc-pt sp-ctx m 100.0 70.0 5.0))
              sy)))
  (define sp-span (if (>= (length sp-ys) 2) (- (apply max sp-ys) (apply min sp-ys)) 0.0))

  ;; >= 24 supply Ling-Bane (40 Lings + 8 Banelings = 24.0 supply) at d = 12t from enemy center (100, 70)
  (define lb-48
    (append
     (for/list ([i (in-range 40)])
       (mk-u (+ 2500 i) 'zergling 88.0 (+ 68.0 (* 0.1 i)) #:hp 35.0))
     (for/list ([i (in-range 8)])
       (mk-u (+ 2550 i) 'baneling 87.5 (+ 69.0 (* 0.2 i)) #:hp 30.0))))
  (define lb-enemies (list (mk-u 2590 'siege-tank-sieged 100.0 70.0 #:hp 175.0 #:sieged #t)))
  (define lb-ctx (build-combat-positioning-context lb-48 lb-enemies))
  (define lb-angles
    (filter values
            (for/list ([u (in-list lb-48)])
              (define-values (fx fy _mv?) (compute-ling-bane-two-corridor-flank-pt lb-ctx u lb-enemies))
              (and fx fy (* (/ 180.0 pi) (atan (- fy 70.0) (- fx 100.0)))))))
  (define lb-angle-sep
    (if (>= (length lb-angles) 2)
        (- (apply max lb-angles) (apply min lb-angles))
        0.0))
  (check-true "splash-arc-3t-spread-and-ling-bane-24sup-60deg-two-corridor"
              (and (>= (length sp-ys) 3)
                   (>= sp-span 6.0)
                   (>= (length lb-angles) 40)
                   (>= lb-angle-sep 60.0))
              (format "sp-span=~a lb-cnt=~a lb-sep=~a" sp-span (length lb-angles) lb-angle-sep))

  ;; (e) Widow Mine stagger (`>= 3.8t` spacing inside `<= 13.5t`) + Cloaked `>= 75e` Ghost forward lead
  (define clumped-wms
    (list (mk-u 2601 'widow-mine 88.0 70.0 #:hp 90.0)
          (mk-u 2602 'widow-mine 88.2 70.1 #:hp 90.0)))
  (define wm-modes
    (plan-widow-mine-modes clumped-wms (list (mk-u 2650 'stalker 100.0 70.0 #:hp 80.0 #:shield 80.0))
                           #:current-frame 1000))
  (define wm-sexps2 (map unit-mode-directive->sexp wm-modes))
  ;; Ghost cloaked (`cloak=1`, `energy=100`) 2.8t ahead of Marines at d=10.5t (`7..13.5t`) -> holds forward (`#f`)!
  (define g-marines
    (for/list ([i (in-range 5)])
      (mk-u (+ 2701 i) 'marine 87.0 (+ 69.0 (* 0.5 i)) #:hp 45.0)))
  (define ghost-clk (mk-u 2710 'ghost 89.8 70.0 #:hp 100.0 #:energy 100.0 #:cloak 1))
  (define ghost-low (mk-u 2711 'ghost 89.8 70.0 #:hp 100.0 #:energy 25.0))
  (define g-enemies (list (mk-u 2750 'high-templar 100.0 70.0 #:hp 40.0 #:shield 40.0 #:energy 100.0)))
  (define g-ctx1 (build-combat-positioning-context (cons ghost-clk g-marines) g-enemies))
  (define g-ctx2 (build-combat-positioning-context (cons ghost-low g-marines) g-enemies))
  (define-values (gx1 gy1) (compute-caster-rear-leash-pt g-ctx1 ghost-clk))
  (define-values (gx2 gy2) (compute-caster-rear-leash-pt g-ctx2 ghost-low))
  (check-true "widow-mine-135t-stagger-and-cloaked-75e-ghost-forward-emp-window"
              (and (= (length wm-sexps2) 2)
                   (ormap (lambda (s) (and (pair? s) (eq? (car s) 'cast-spell) (eq? (caddr s) 'widow-mine-burrow))) wm-sexps2)
                   (ormap (lambda (s) (and (pair? s) (eq? (car s) 'move))) wm-sexps2)
                   (not gx1) (not gy1) ; cloaked >= 75e Ghost holds forward EMP/Snipe lead!
                   gx2 gy2 (< gx2 86.0)) ; uncloaked low-energy Ghost pulls back behind Bio!
              (format "wm=~a gx1=~a gx2=~a" wm-sexps2 gx1 gx2))

  ;; (f) Dual-Patch (4.10 vs 5.0.14) Hydralisk Lunge (4109) + 3.6s Lingering Shroud (4111) + Negative Guards
  (define hydras-4
    (for/list ([i (in-range 4)])
      (mk-u (+ 2801 i) 'hydralisk 91.5 (+ 69.5 (* 0.3 i)) #:hp 90.0)))
  (define h-ranged-enemies
    (for/list ([i (in-range 3)])
      (mk-u (+ 2850 i) 'stalker 100.0 (+ 69.5 (* 0.5 i)) #:hp 80.0 #:shield 80.0)))
  (define shared-splash-st (make-hasheq))

  ;; Patch 4.10 (`4109` unavailable): ZERO `hydralisk-frenzy` casts even inside Psi Storm & Shroud!
  (set-sc2-live-data-loaded! #t)
  (register-sc2-live-ability-availability! 4109 #f)
  (define acts-410 '())
  (run-unit-combat-micro!
   (make-combat-micro-ctx
    #:obs (hasheq 'race 'Zerg 'frame 1000 'map-width 180.0 'map-height 180.0)
    #:frame 1000 #:live-obs? #t #:live-upgrades-tracked? #t
    #:researched-upgs '(grooved-spines hydralisk-frenzy)
    #:effects (list (hash 'type 'psi-storm 'x 91.5 'y 69.8 'radius 1.75)
                    (hash 'type 'microbial-shroud 'x 91.5 'y 70.0 'radius 3.5))
    #:ally-units hydras-4 #:combat-units hydras-4
    #:enemy-units h-ranged-enemies #:engagement-enemies h-ranged-enemies
    #:local-val-ratio 1.30
    #:emit! (lambda (a) (set! acts-410 (cons a acts-410)))
    #:emit-preserved! (lambda (a) (set! acts-410 (cons a acts-410)))))

  ;; Patch 5.0.14 (`4109` available):
  ;; Step A (frame 1000): Hydras stand in Microbial Shroud (`4111`) -> stamp 3.6s lingering coverage!
  ;; Step B (frame 1000 + 2.0s = 1045, Shroud cloud gone, within 3.6s linger window!): gap-close lunge fires!
  (register-sc2-live-ability-availability! 4109 #t)
  (define acts-shroud-t0 '())
  (run-unit-combat-micro!
   (make-combat-micro-ctx
    #:obs (hasheq 'race 'Zerg 'frame 1000 'map-width 180.0 'map-height 180.0)
    #:frame 1000 #:live-obs? #t #:live-upgrades-tracked? #t
    #:researched-upgs '(grooved-spines hydralisk-frenzy)
    #:effects (list (hash 'type 'microbial-shroud 'x 91.5 'y 70.0 'radius 3.5))
    #:ally-units hydras-4 #:combat-units hydras-4
    #:enemy-units (list (mk-u 2860 'stalker 112.0 70.0 #:hp 80.0 #:shield 80.0)) ; d=20.5t > 10.5t so no lunge at t0
    #:engagement-enemies (list (mk-u 2860 'stalker 112.0 70.0 #:hp 80.0 #:shield 80.0))
    #:splash-st shared-splash-st
    #:local-val-ratio 1.25
    #:emit! (lambda (a) (set! acts-shroud-t0 (cons a acts-shroud-t0)))
    #:emit-preserved! (lambda (a) (set! acts-shroud-t0 (cons a acts-shroud-t0)))))

  ;; 2.0s later (`< 3.6s` linger), cloud effect gone (`effects = '()`), ranged Stalkers at d = 8.5t (`6.0 < 8.5 <= 10.5`):
  (define acts-linger '())
  (run-unit-combat-micro!
   (make-combat-micro-ctx
    #:obs (hasheq 'race 'Zerg 'frame (+ 1000 (SC2-SECONDS->FRAMES 2.0)) 'map-width 180.0 'map-height 180.0)
    #:frame (+ 1000 (SC2-SECONDS->FRAMES 2.0))
    #:live-obs? #t #:live-upgrades-tracked? #t
    #:researched-upgs '(grooved-spines hydralisk-frenzy)
    #:effects '()
    #:ally-units hydras-4 #:combat-units hydras-4
    #:enemy-units h-ranged-enemies #:engagement-enemies h-ranged-enemies
    #:splash-st shared-splash-st
    #:local-val-ratio 1.25
    #:emit! (lambda (a) (set! acts-linger (cons a acts-linger)))
    #:emit-preserved! (lambda (a) (set! acts-linger (cons a acts-linger)))))

  ;; Splash Dodge (`purification-nova` on top of Hydra): casts `hydralisk-frenzy` + lateral dodge `move`!
  (define acts-nova-dodge '())
  (run-unit-combat-micro!
   (make-combat-micro-ctx
    #:obs (hasheq 'race 'Zerg 'frame 2000 'map-width 180.0 'map-height 180.0)
    #:frame 2000 #:live-obs? #t #:live-upgrades-tracked? #t
    #:researched-upgs '(grooved-spines hydralisk-frenzy)
    #:ally-units (list (car hydras-4)) #:combat-units (list (car hydras-4))
    #:enemy-units (cons (mk-u 2890 'disruptor-phased 92.0 69.5 #:hp 1.0) h-ranged-enemies)
    #:engagement-enemies h-ranged-enemies
    #:local-val-ratio 0.80 ; splash dodge works even when outnumbered!
    #:emit! (lambda (a) (set! acts-nova-dodge (cons a acts-nova-dodge)))
    #:emit-preserved! (lambda (a) (set! acts-nova-dodge (cons a acts-nova-dodge)))))

  ;; Main-Army Negative Guard: Outnumbered (`local-val-ratio = 0.70`) OR facing 2 Sieged Tanks at parity -> 0 lunges!
  (define acts-neg-outnum '())
  (run-unit-combat-micro!
   (make-combat-micro-ctx
    #:obs (hasheq 'race 'Zerg 'frame 3000 'map-width 180.0 'map-height 180.0)
    #:frame 3000 #:live-obs? #t #:live-upgrades-tracked? #t
    #:researched-upgs '(grooved-spines hydralisk-frenzy)
    #:effects (list (hash 'type 'microbial-shroud 'x 91.5 'y 70.0 'radius 3.5))
    #:ally-units hydras-4 #:combat-units hydras-4
    #:enemy-units h-ranged-enemies #:engagement-enemies h-ranged-enemies
    #:local-val-ratio 0.70
    #:emit! (lambda (a) (set! acts-neg-outnum (cons a acts-neg-outnum)))
    #:emit-preserved! (lambda (a) (set! acts-neg-outnum (cons a acts-neg-outnum)))))

  (define acts-neg-tanks '())
  (define tank-line
    (list (mk-u 2870 'siege-tank-sieged 100.0 69.0 #:hp 175.0 #:sieged #t)
          (mk-u 2871 'siege-tank-sieged 100.0 71.0 #:hp 175.0 #:sieged #t)))
  (run-unit-combat-micro!
   (make-combat-micro-ctx
    #:obs (hasheq 'race 'Zerg 'frame 3000 'map-width 180.0 'map-height 180.0)
    #:frame 3000 #:live-obs? #t #:live-upgrades-tracked? #t
    #:researched-upgs '(grooved-spines hydralisk-frenzy)
    #:effects (list (hash 'type 'microbial-shroud 'x 91.5 'y 70.0 'radius 3.5))
    #:ally-units hydras-4 #:combat-units hydras-4
    #:enemy-units tank-line #:engagement-enemies tank-line
    #:local-val-ratio 1.05
    #:emit! (lambda (a) (set! acts-neg-tanks (cons a acts-neg-tanks)))
    #:emit-preserved! (lambda (a) (set! acts-neg-tanks (cons a acts-neg-tanks)))))

  (reset-sc2-live-availability-tables!)
  (define (has-frenzy? acts)
    (ormap (lambda (a) (and (pair? a) (eq? (car a) 'cast-spell) (eq? (caddr a) 'hydralisk-frenzy))) acts))
  (check-true "hydralisk-frenzy-dual-patch-lingering-shroud-dodge-and-negative-guards"
              (and (not (has-frenzy? acts-410))
                   (not (has-frenzy? acts-shroud-t0))
                   (has-frenzy? acts-linger)
                   (has-frenzy? acts-nova-dodge)
                   (ormap (lambda (a) (and (pair? a) (eq? (car a) 'move))) acts-nova-dodge)
                   (not (has-frenzy? acts-neg-outnum))
                   (not (has-frenzy? acts-neg-tanks)))
              (format "410=~a t0=~a linger=~a nova=~a outnum=~a tanks=~a"
                      acts-410 acts-shroud-t0 acts-linger acts-nova-dodge acts-neg-outnum acts-neg-tanks)))

(printf "l91-terran-multiprong-leapfrog-micro-test: ~a/~a passed (~a failed)\n"
        pass-cnt (+ pass-cnt fail-cnt) fail-cnt)
(when (> fail-cnt 0)
  (exit 1))
