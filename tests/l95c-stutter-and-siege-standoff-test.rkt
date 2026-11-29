#lang racket/base

;; =============================================================================
;; `tests/l95c-stutter-and-siege-standoff-test.rkt`
;; Verification Suite for Speed-Aware Stutter-Fire Before Disengage &
;; Non-Commit Siege-Arc Standoff Clearance:
;;   1. `should-fire-ready-shot-before-disengage?` pure physics & negative guards
;;      (wcd <= 0.05s in-range shot, wcd <= 0.08s vs faster/equal pursuers Reaper/
;;       Zergling/Stim Bio within enemy_range + 1.0t, wcd > 0.08s peel-back #f,
;;       domain compatibility, cloak=1 exclusion, urgent-aoe-or-survival? & unit
;;       exemption set)
;;   2. Live `run-unit-combat-micro!` two-step stutter-fire integration across
;;      both `compute-local-outnumbered-disengage-pt` and `suppress-attack?`
;;      retreats (ready shot -> cooldown peel-back, AoE Storm/Bile/Nova & low-HP
;;      Blink override, fp/#f exact parity)
;;   3. `compute-enemy-siege-standoff-clearance-pt` pure geometry & guards
;;      (15.5t vs Sieged Tank, 16.5t vs Tempest, 11.5t vs Colossus/Lurker,
;;       committing?=#t guard, <= 28.0t own-TH guard, <= max(6.5, range+1.0)
;;       dive preservation, outrange guard, immobile/support & air-vs-ground-siege
;;       exemptions, map-bounds clamping)
;;   4. Live `run-unit-combat-micro!` & `evaluate-tactical-operation` non-commit
;;      siege standoff (>= 16.5t anchor clearance in regroup-stage, pre-arc-hold,
;;      and vanguard-cohesion-converge vs <= 28t own-TH & commit-push preservation)
;; =============================================================================

(require racket/list
         racket/math
         racket/set
         "../lib/sc2-game-constants.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/operation-controller.rkt"
         "../lib/tactics/unit-combat-micro.rkt")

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

(define (pt-dist x1 y1 x2 y2)
  (sqrt (+ (sqr (- x1 x2)) (sqr (- y1 y2)))))

(define (mk-u id sym x y
              #:hp [hp 100.0]
              #:max-hp [max-hp hp]
              #:shield [sh 0.0]
              #:max-shield [max-sh sh]
              #:flying [fly? #f]
              #:sieged [sieged? #f]
              #:burrowed [bur? #f]
              #:structure? [struct? #f]
              #:wcd [wcd 0.0]
              #:buffs [buffs '()]
              #:cloak [clk #f])
  (define h0
    (hasheq 'id id 'tag id 'type sym
            'x (exact->inexact x) 'y (exact->inexact y) 'z 10.0
            'hp (exact->inexact hp) 'health (exact->inexact hp)
            'max-hp (exact->inexact max-hp) 'health-max (exact->inexact max-hp)
            'shield (exact->inexact sh) 'shields (exact->inexact sh)
            'max-shield (exact->inexact max-sh) 'shield-max (exact->inexact max-sh)
            'flying fly? 'flying? fly? 'is-flying fly?
            'sieged sieged? 'burrowed bur? 'is-burrowed bur?
            'structure? struct?
            'weapon-cooldown (exact->inexact wcd)
            'weapon_cooldown (exact->inexact wcd)
            'buffs buffs
            'build-progress 1.0
            'display-type 1 'snapshot? #f))
  (if clk (hash-set h0 'cloak clk) h0))

(printf "=== L95C Speed-Aware Stutter-Fire & Non-Commit Siege Standoff Suite ===\n")

;; -----------------------------------------------------------------------------
;; Section 1: Pure `should-fire-ready-shot-before-disengage?` Physics & Guards
;; -----------------------------------------------------------------------------
(let ()
  (define reaper-in-rng (mk-u 201 'reaper 103.8 100.0 #:hp 60.0))
  (define reaper-pursuing-5.8 (mk-u 202 'reaper 105.8 100.0 #:hp 60.0))
  (define zergling-pursuing-1.0 (mk-u 203 'zergling 101.0 100.0 #:hp 35.0))
  (define stim-marine-5.8 (mk-u 204 'marine 105.8 100.0 #:hp 35.0 #:buffs '(stimpack)))
  (define slow-thor-5.5 (mk-u 205 'thor 105.5 100.0 #:hp 400.0))
  (define flying-banshee-3.5 (mk-u 206 'banshee 103.5 100.0 #:hp 140.0 #:flying #t))
  (define cloaked-dt-0.8 (mk-u 207 'dark-templar 100.8 100.0 #:hp 40.0 #:shield 80.0 #:cloak 1))

  ;; T1a: Ready weapon (<= 0.05s) with armed enemy inside unit-range fires immediately
  (check-test "T1a: wcd <= 0.05s with armed enemy inside unit-range returns #t"
              (and (should-fire-ready-shot-before-disengage?
                    'roach 100.0 100.0 0.04 4.0 3.15 (list reaper-in-rng))
                   (should-fire-ready-shot-before-disengage?
                    'marine 100.0 100.0 0.0 5.0 3.15 (list slow-thor-5.5
                                                            (mk-u 208 'roach 104.8 100.0 #:hp 145.0))))
              "expected #t for wcd <= 0.05s inside unit-range")

  ;; T1b: Near-ready (wcd <= 0.08s) vs faster/equal pursuer already inside unit-range returns #t,
  ;; while out-of-range enemy (5.8t > 4.0t Roach range) returns #f so unit NEVER walks forward into enemy ball!
  (define stim-marine-3.9 (mk-u 209 'marine 103.9 100.0 #:hp 35.0 #:buffs '(stimpack)))
  (check-test "T1b: wcd <= 0.08s vs in-range faster/equal pursuers returns #t while out-of-range (5.8t > 4.0t) returns #f"
              (and (should-fire-ready-shot-before-disengage?
                    'roach 100.0 100.0 0.07 4.0 3.15 (list reaper-in-rng))
                   (should-fire-ready-shot-before-disengage?
                    'marine 100.0 100.0 0.08 5.0 3.15 (list zergling-pursuing-1.0))
                   (should-fire-ready-shot-before-disengage?
                    'roach 100.0 100.0 0.06 4.0 3.15 (list stim-marine-3.9))
                   (not (should-fire-ready-shot-before-disengage?
                         'roach 100.0 100.0 0.0 4.0 3.15 (list reaper-pursuing-5.8)))
                   (not (should-fire-ready-shot-before-disengage?
                         'roach 100.0 100.0 0.0 4.0 3.15 (list stim-marine-5.8))))
              "expected #t for in-range pursuers and #f for out-of-range 5.8t > 4.0t anti-drip-feed guard")

  ;; T1c: Slower enemy outside unit-range (Thor speed 2.62 < 0.98 * 3.15) does NOT force turnaround shot
  (check-test "T1c: Slower enemy outside unit-range (enemy_speed < 0.98 * unit_speed) returns #f so unit outruns cleanly"
              (not (should-fire-ready-shot-before-disengage?
                    'roach 100.0 100.0 0.0 4.0 3.15 (list slow-thor-5.5)))
              "expected #f against slower out-of-range Thor")

  ;; T1d: Cooldown > 0.08s returns #f so unit peels back between shots
  (check-test "T1d: Cooldown > 0.08s returns #f for clean stutter-back move phase"
              (and (not (should-fire-ready-shot-before-disengage?
                         'roach 100.0 100.0 0.09 4.0 3.15 (list reaper-in-rng)))
                   (not (should-fire-ready-shot-before-disengage?
                         'marine 100.0 100.0 0.45 5.0 3.15 (list zergling-pursuing-1.0))))
              "expected #f when wcd > 0.08s")

  ;; T1e: Domain compatibility & cloak=1 exclusion: Roach ignores Banshee; Marine shoots Banshee; cloak=1 ignored
  (check-test "T1e: Domain-incompatible air enemy and undetected cloak=1 enemy return #f; AA Marine vs Banshee returns #t"
              (and (not (should-fire-ready-shot-before-disengage?
                         'roach 100.0 100.0 0.0 4.0 3.15 (list flying-banshee-3.5)))
                   (should-fire-ready-shot-before-disengage?
                    'marine 100.0 100.0 0.0 5.0 3.15 (list flying-banshee-3.5))
                   (not (should-fire-ready-shot-before-disengage?
                         'marine 100.0 100.0 0.0 5.0 3.15 (list cloaked-dt-0.8))))
              "domain or cloak=1 mismatch")

  ;; T1f: Urgent AoE/survival flag returns #f immediately
  (check-test "T1f: #:urgent-aoe-or-survival? #t overrides ready shot and returns #f"
              (not (should-fire-ready-shot-before-disengage?
                    'marine 100.0 100.0 0.0 5.0 3.15 (list zergling-pursuing-1.0)
                    #:urgent-aoe-or-survival? #t))
              "expected #f under urgent survival")

  ;; T1g: All exempt non-stutter / support / worker / baneling unit symbols return #f
  (define exempt-syms
    '(baneling medivac warp-prism warp-prism-phasing observer overseer
      raven viper infestor queen scv probe drone overlord))
  (define any-exempt-fired?
    (for/or ([s (in-list exempt-syms)])
      (should-fire-ready-shot-before-disengage?
       s 100.0 100.0 0.0 5.0 3.15 (list zergling-pursuing-1.0 reaper-in-rng))))
  (check-test "T1g: Exempt baneling/transport/detector/caster/queen/worker/overlord symbols always return #f"
              (not any-exempt-fired?)
              (format "any-exempt-fired?=~a" any-exempt-fired?)))

;; -----------------------------------------------------------------------------
;; Section 2: Live `run-unit-combat-micro!` Stutter-Back Integration
;; -----------------------------------------------------------------------------
(let ()
  (define home-ths
    (list (mk-u 10 'hatchery 32.5 32.5 #:hp 1500.0 #:structure? #t)
          (mk-u 11 'hatchery 56.5 32.5 #:hp 1500.0 #:structure? #t)))

  (define (run-ucm allies enemies
                   #:race [race 'Zerg]
                   #:ally-bldgs [bldgs home-ths]
                   #:suppress? [sup? #f]
                   #:commit? [commit? #t]
                   #:op-mode [op-mode #f]
                   #:upgs [upgs '()]
                   #:effects [effs '()]
                   #:use-fp? [use-fp? #t])
    (define acts '())
    (define w3-tags (mutable-seteqv))
    (define sc (make-hasheq))
    (when op-mode
      (hash-set! sc 'l88-op-mode op-mode))
    (define obs (hasheq 'race race 'frame 9000 'map-width 180.0 'map-height 180.0
                        'ally-units allies 'ally-buildings bldgs
                        'enemy-units enemies 'enemy-buildings '()
                        'base-x 32.5 'base-y 32.5 'nat-x 56.5 'nat-y 32.5))
    (define fp (and use-fp? (build-frame-perception 9000 allies bldgs enemies '() #:race race)))
    (run-unit-combat-micro!
     (make-combat-micro-ctx
      #:obs obs #:fp fp #:frame 9000 #:live-obs? #t #:live-tactics-obs? #t #:live-upgrades-tracked? #t
      #:researched-upgs upgs #:effects effs
      #:base-x 32.5 #:base-y 32.5 #:nat-x 56.5 #:nat-y 32.5
      #:enemy-x 160.0 #:enemy-y 160.0
      #:ally-units allies #:combat-units allies #:ally-bldgs bldgs
      #:enemy-units enemies #:enemy-bldgs '()
      #:engagement-enemies enemies
      #:live-owned-townhalls (length bldgs)
      #:suppress-attack? sup?
      #:eff-wave-commit? commit?
      #:l34-sc sc
      #:wave3-handled-tags w3-tags
      #:emit! (lambda (a) (set! acts (cons a acts)))
      #:emit-preserved! (lambda (a) (set! acts (cons a acts)))))
    (reverse acts))

  ;; T2a: Outnumbered Roach (wcd=0.0, range=4.0, speed=3.15) pursued by 8 Reapers (speed=5.25) at 3.8t..5.5t
  ;;      fires instant `attack-unit` on step 1 (fp/#f parity), then peels back >= 8t on step 2 (wcd=1.20 > 0.08)!
  (define roach-ready (list (mk-u 301 'roach 100.0 100.0 #:hp 145.0 #:wcd 0.0)))
  (define roach-cd    (list (mk-u 301 'roach 100.0 100.0 #:hp 145.0 #:wcd 1.20)))
  (define reapers-8
    (for/list ([i (in-range 8)])
      (mk-u (+ 350 i) 'reaper (+ 103.6 (* 0.25 i)) 100.0 #:hp (if (= i 1) 25.0 60.0) #:max-hp 60.0)))
  (define acts-r-s1-fp (run-ucm roach-ready reapers-8 #:use-fp? #t))
  (define acts-r-s1-no (run-ucm roach-ready reapers-8 #:use-fp? #f))
  (define acts-r-s2    (run-ucm roach-cd reapers-8 #:use-fp? #t))
  (define r-atk (findf (lambda (a) (and (pair? a) (eq? (car a) 'attack-unit) (= (cadr a) 301))) acts-r-s1-fp))
  (define r-mv  (findf (lambda (a) (and (pair? a) (eq? (car a) 'move) (= (cadr a) 301))) acts-r-s2))
  (check-test "T2a: Outnumbered Roach vs pursuing Reapers stutter-fires at wcd=0.0 (fp/#f parity) and peels back at wcd=1.20"
              (and r-atk
                   (= (caddr r-atk) 351) ;; focuses injured 25-HP Reaper in range!
                   (equal? acts-r-s1-fp acts-r-s1-no)
                   r-mv
                   (>= (pt-dist 100.0 100.0 (caddr r-mv) (cadddr r-mv)) 8.0))
              (format "s1=~a s2=~a" acts-r-s1-fp acts-r-s2))

  ;; T2b: `suppress-attack? = #t` retreat move when primary `target-enemy` is 13t away while fast Zerglings
  ;;      are at 1.0t: ready Marine (wcd=0.0) shoots Zergling instead of 0-DPS `move`, then moves/kites at wcd=0.45!
  (define t-ths
    (list (mk-u 12 'command-center 32.5 32.5 #:hp 1500.0 #:structure? #t)
          (mk-u 13 'orbital-command 56.5 32.5 #:hp 1500.0 #:structure? #t)
          (mk-u 14 'barracks 38.5 34.5 #:hp 1000.0 #:structure? #t)))
  (define sup-marine-ready (list (mk-u 310 'marine 100.0 100.0 #:hp 45.0 #:wcd 0.0)))
  (define sup-marine-cd    (list (mk-u 310 'marine 100.0 100.0 #:hp 45.0 #:wcd 0.45)))
  (define close-lings-and-far-roach
    (list (mk-u 360 'zergling 101.0 100.0 #:hp 35.0)
          (mk-u 361 'zergling 101.2 100.3 #:hp 35.0)
          (mk-u 362 'roach 113.5 100.0 #:hp 145.0)))
  ;; Force prepped target to far Roach 362 (13.5t > threat-r 11.0t) so old code emitted pure `move` at 0 DPS!
  (define acts-sup-ready '())
  (define acts-sup-cd '())
  (for ([pair-in (in-list (list (cons sup-marine-ready (lambda (a) (set! acts-sup-ready (cons a acts-sup-ready))))
                                (cons sup-marine-cd    (lambda (a) (set! acts-sup-cd (cons a acts-sup-cd))))))])
    (define mus (car pair-in))
    (define emit-fn (cdr pair-in))
    (define sc0 (make-hasheq))
    (hash-set! sc0 'l65f-strength-ratio 0.40)
    (run-unit-combat-micro!
     (make-combat-micro-ctx
      #:obs (hasheq 'race 'Terran 'frame 9000 'map-width 180.0 'map-height 180.0)
      #:frame 9000 #:live-obs? #t #:live-tactics-obs? #t #:live-upgrades-tracked? #t
      #:base-x 32.5 #:base-y 32.5 #:nat-x 56.5 #:nat-y 32.5 #:enemy-x 160.0 #:enemy-y 160.0
      #:ally-units mus #:combat-units mus #:ally-bldgs t-ths
      #:enemy-units close-lings-and-far-roach #:engagement-enemies close-lings-and-far-roach
      #:live-owned-townhalls 2 #:suppress-attack? #t #:eff-wave-commit? #f
      #:l34-sc sc0
      #:select-target-from-prepped (lambda (_ux _uy _pr _at _st) (values (last close-lings-and-far-roach) #t))
      #:emit! emit-fn #:emit-preserved! emit-fn)))
  (set! acts-sup-ready (reverse acts-sup-ready))
  (set! acts-sup-cd (reverse acts-sup-cd))
  (check-test "T2b: Under suppress-attack? retreat with distant primary target, ready Marine shoots 1.0t Zergling at wcd=0.0 and retreats at wcd=0.45"
              (and (findf (lambda (a) (and (pair? a) (eq? (car a) 'attack-unit) (= (cadr a) 310) (= (caddr a) 360))) acts-sup-ready)
                   (findf (lambda (a) (and (pair? a) (memq (car a) '(move kite)) (= (cadr a) 310))) acts-sup-cd))
              (format "ready=~a cd=~a" acts-sup-ready acts-sup-cd))

  ;; T2c: Live Psi Storm AoE hazard overrides ready stutter-fire so outnumbered unit peels back immediately!
  (define storm-eff (list (hasheq 'type 'psi-storm 'x 100.2 'y 100.0 'radius 1.5)))
  (define acts-storm (run-ucm roach-ready reapers-8 #:effects storm-eff #:use-fp? #t))
  (check-test "T2c: Active Psi Storm AoE overrides stutter-fire and emits immediate peel-back move"
              (and (findf (lambda (a) (and (pair? a) (eq? (car a) 'move) (= (cadr a) 301))) acts-storm)
                   (not (findf (lambda (a) (and (pair? a) (eq? (car a) 'attack-unit))) acts-storm)))
              (format "acts-storm=~a" acts-storm))

  ;; T2d: Critical low-HP (< 25% EHP) Blink Stalker overrides stutter-fire so survival retreat/Blink wins
  (define crit-stalker (list (mk-u 320 'stalker 100.0 100.0 #:hp 30.0 #:max-hp 80.0 #:shield 0.0 #:max-shield 80.0 #:wcd 0.0)))
  (define acts-crit-st (run-ucm crit-stalker reapers-8 #:race 'Protoss #:upgs '(blink) #:use-fp? #t))
  (check-test "T2d: Critical < 25% EHP Blink Stalker skips stutter-shot and executes survival peel/Blink"
              (not (findf (lambda (a) (and (pair? a) (eq? (car a) 'attack-unit) (= (cadr a) 320))) acts-crit-st))
              (format "acts-crit-st=~a" acts-crit-st)))

;; -----------------------------------------------------------------------------
;; Section 3: Pure `compute-enemy-siege-standoff-clearance-pt` Geometry & Guards
;; -----------------------------------------------------------------------------
(let ()
  (define home-ths '((32.5 . 32.5) (56.5 . 32.5)))
  (define anchor-x 56.5)
  (define anchor-y 32.5)
  (define enemy-tank    (list (mk-u 501 'siege-tank-sieged 110.0 100.0 #:hp 175.0 #:sieged #t)))
  (define enemy-tempest (list (mk-u 502 'tempest 110.0 100.0 #:hp 200.0 #:shield 100.0 #:flying #t)))
  (define enemy-col     (list (mk-u 503 'colossus 110.0 100.0 #:hp 200.0 #:shield 150.0)))
  (define enemy-lurker  (list (mk-u 504 'lurker-burrowed 110.0 100.0 #:hp 200.0 #:burrowed #t)))

  ;; T3a: Non-commit Marine (range 5.0) at 12.0t from Sieged Tank (13.0t) steps out to >= 15.5t toward anchor
  (define cpt-tank
    (compute-enemy-siege-standoff-clearance-pt
     98.0 100.0 'marine 5.0 enemy-tank anchor-x anchor-y
     #:committing? #f #:owned-th-pts home-ths))
  (define d-tank (and (pair? cpt-tank) (pt-dist (car cpt-tank) (cdr cpt-tank) 110.0 100.0)))
  (check-test "T3a: Non-commit Marine at 12.0t from Sieged Tank steps cleanly out to >= 15.5t toward anchor"
              (and (pair? cpt-tank)
                   (>= d-tank 15.5)
                   (<= d-tank 15.7)
                   (< (pt-dist (car cpt-tank) (cdr cpt-tank) anchor-x anchor-y)
                      (pt-dist 98.0 100.0 anchor-x anchor-y)))
              (format "cpt=~a d-tank=~a" cpt-tank d-tank))

  ;; T3b: Non-commit Stalker (range 6.0) at 13.5t from Tempest (14.0t) steps out to >= 16.5t toward anchor
  (define cpt-tempest
    (compute-enemy-siege-standoff-clearance-pt
     96.5 100.0 'stalker 6.0 enemy-tempest anchor-x anchor-y
     #:committing? #f #:owned-th-pts home-ths))
  (define d-tempest (and (pair? cpt-tempest) (pt-dist (car cpt-tempest) (cdr cpt-tempest) 110.0 100.0)))
  (check-test "T3b: Non-commit Stalker at 13.5t from Tempest steps cleanly out to >= 16.5t toward anchor"
              (and (pair? cpt-tempest)
                   (>= d-tempest 16.5)
                   (<= d-tempest 16.7)
                   (< (pt-dist (car cpt-tempest) (cdr cpt-tempest) anchor-x anchor-y)
                      (pt-dist 96.5 100.0 anchor-x anchor-y)))
              (format "cpt=~a d-tempest=~a" cpt-tempest d-tempest))

  ;; T3c: Non-commit Roach (range 4.0) at 9.8t from Colossus & Lurker (9.0t) steps out to >= 11.5t
  (define cpt-col
    (compute-enemy-siege-standoff-clearance-pt
     100.2 100.0 'roach 4.0 enemy-col anchor-x anchor-y
     #:committing? #f #:owned-th-pts home-ths))
  (define cpt-lurker
    (compute-enemy-siege-standoff-clearance-pt
     100.2 100.0 'roach 4.0 enemy-lurker anchor-x anchor-y
     #:committing? #f #:owned-th-pts home-ths))
  (check-test "T3c: Non-commit Roach at 9.8t from Colossus & Burrowed Lurker steps out to >= 11.5t"
              (and (pair? cpt-col)
                   (>= (pt-dist (car cpt-col) (cdr cpt-col) 110.0 100.0) 11.5)
                   (pair? cpt-lurker)
                   (>= (pt-dist (car cpt-lurker) (cdr cpt-lurker) 110.0 100.0) 11.5))
              (format "col=~a lurker=~a" cpt-col cpt-lurker))

  ;; T3d: NEGATIVE GUARD -- `#:committing? #t` returns #f (preserves commit-push!)
  (check-test "T3d: NEGATIVE GUARD -- committing?=#t returns #f so commit-push charges cleanly"
              (and (not (compute-enemy-siege-standoff-clearance-pt
                         98.0 100.0 'marine 5.0 enemy-tank anchor-x anchor-y
                         #:committing? #t #:owned-th-pts home-ths))
                   (not (compute-enemy-siege-standoff-clearance-pt
                         96.5 100.0 'stalker 6.0 enemy-tempest anchor-x anchor-y
                         #:committing? #t #:owned-th-pts home-ths)))
              "expected #f when committing?=#t")

  ;; T3e: NEGATIVE GUARD -- Already inside dive range `dist <= (max 6.5 (+ unit-range 1.0))` returns #f!
  (check-test "T3e: NEGATIVE GUARD -- Unit already inside point-blank dive range (<= 6.5t / range+1.0t) returns #f"
              (and (not (compute-enemy-siege-standoff-clearance-pt
                         103.6 100.0 'marine 5.0 enemy-tank anchor-x anchor-y
                         #:committing? #f #:owned-th-pts home-ths)) ;; d = 6.4t <= 6.5t!
                   (not (compute-enemy-siege-standoff-clearance-pt
                         103.2 100.0 'stalker 6.0 enemy-tempest anchor-x anchor-y
                         #:committing? #f #:owned-th-pts home-ths))) ;; d = 6.8t <= 6.0 + 1.0 = 7.0t!
              "expected #f inside dive range")

  ;; T3f: NEGATIVE GUARD -- Within <= 28.0t of any owned Town Hall returns #f!
  (check-test "T3f: NEGATIVE GUARD -- Unit within <= 28.0t of owned Town Hall NEVER backs away from siege arc"
              (not (compute-enemy-siege-standoff-clearance-pt
                    78.0 34.0 'marine 5.0
                    (list (mk-u 505 'siege-tank-sieged 90.0 34.0 #:hp 175.0 #:sieged #t))
                    anchor-x anchor-y
                    #:committing? #f #:owned-th-pts home-ths))
              "expected #f within <= 28t of Nat (56.5, 32.5)")

  ;; T3g: NEGATIVE GUARD -- Outranging/equal-range siege unit (`unit-range >= enemy_siege_range`),
  ;;      immobile/support units, and flying units over ground-only Tank/Lurker return #f!
  (check-test "T3g: NEGATIVE GUARD -- Outranging units, immobile/support units, and flyers over ground-only Tanks return #f"
              (and (not (compute-enemy-siege-standoff-clearance-pt
                         98.0 100.0 'tempest 14.0 enemy-tank anchor-x anchor-y
                         #:committing? #f #:owned-th-pts home-ths))
                   (not (compute-enemy-siege-standoff-clearance-pt
                         98.0 100.0 'siege-tank-sieged 13.0 enemy-tank anchor-x anchor-y
                         #:committing? #f #:owned-th-pts home-ths))
                   (not (compute-enemy-siege-standoff-clearance-pt
                         98.0 100.0 'medivac 0.0 enemy-tempest anchor-x anchor-y
                         #:committing? #f #:owned-th-pts home-ths))
                   (not (compute-enemy-siege-standoff-clearance-pt
                         98.0 100.0 'mutalisk 3.0 enemy-tank anchor-x anchor-y
                         #:committing? #f #:owned-th-pts home-ths)))
              "expected #f for outrange / immobile / support / flyer-over-tank")

  ;; T3h: Map-bounds clamping keeps standoff point strictly inside `[4.0, map_w - 4.0]`
  (define cpt-edge
    (compute-enemy-siege-standoff-clearance-pt
     8.0 10.0 'roach 4.0
     (list (mk-u 506 'tempest 19.0 10.0 #:hp 200.0 #:shield 100.0 #:flying #t))
     2.0 2.0
     #:committing? #f #:owned-th-pts '((150.0 . 150.0))
     #:map-width 180.0 #:map-height 180.0))
  (check-test "T3h: Standoff clearance vector clamps cleanly inside playable map bounds"
              (and (pair? cpt-edge)
                   (>= (car cpt-edge) 4.0) (<= (car cpt-edge) 176.0)
                   (>= (cdr cpt-edge) 4.0) (<= (cdr cpt-edge) 176.0))
              (format "cpt-edge=~a" cpt-edge)))

;; -----------------------------------------------------------------------------
;; Section 4: Live `run-unit-combat-micro!` & `operation-controller.rkt` Standoff
;; -----------------------------------------------------------------------------
(let ()
  (define z-ths
    (list (mk-u 20 'hatchery 32.5 32.5 #:hp 1500.0 #:structure? #t)
          (mk-u 21 'hatchery 56.5 32.5 #:hp 1500.0 #:structure? #t)))
  (define p-ths
    (list (mk-u 30 'nexus 32.5 32.5 #:hp 1000.0 #:shield 1000.0 #:structure? #t)
          (mk-u 31 'nexus 56.5 32.5 #:hp 1000.0 #:shield 1000.0 #:structure? #t)))

  ;; T4a: Live `run-unit-combat-micro!` under `'regroup-stage` clears ground-only Roaches at 12.5t
  ;;      under enemy Tempests cleanly out to >= 16.5t (with exact fp/#f parity), while `'commit-push`
  ;;      preserves forward engagement!
  (define roaches-16
    (for/list ([i (in-range 16)])
      (mk-u (+ 601 i) 'roach (+ 97.5 (* 0.12 i)) (+ 99.5 (* 0.25 (modulo i 4))) #:hp 145.0)))
  (define tempests-4
    (for/list ([i (in-range 4)])
      (mk-u (+ 650 i) 'tempest (+ 110.0 (* 0.5 i)) 100.0 #:hp 200.0 #:shield 100.0 #:flying #t)))
  (define enemy-stalker-rear (list (mk-u 660 'stalker 118.0 100.0 #:hp 80.0 #:shield 80.0)))
  (define (run-siege-ucm allies enemies op-mode suppress? commit? use-fp?)
    (define acts '())
    (define sc (make-hasheq))
    (hash-set! sc 'l88-op-mode op-mode)
    (define obs (hasheq 'race 'Zerg 'frame 10000 'map-width 180.0 'map-height 180.0
                        'ally-units allies 'ally-buildings z-ths
                        'enemy-units enemies 'enemy-buildings '()
                        'base-x 32.5 'base-y 32.5 'nat-x 56.5 'nat-y 32.5))
    (define fp (and use-fp? (build-frame-perception 10000 allies z-ths enemies '() #:race 'Zerg)))
    (run-unit-combat-micro!
     (make-combat-micro-ctx
      #:obs obs #:fp fp #:frame 10000 #:live-obs? #t #:live-tactics-obs? #t #:live-upgrades-tracked? #t
      #:base-x 32.5 #:base-y 32.5 #:nat-x 56.5 #:nat-y 32.5 #:enemy-x 160.0 #:enemy-y 160.0
      #:ally-units allies #:combat-units allies #:ally-bldgs z-ths
      #:enemy-units enemies #:engagement-enemies enemies
      #:live-owned-townhalls 2 #:suppress-attack? suppress? #:eff-wave-commit? commit?
      #:l34-sc sc
      #:emit! (lambda (a) (set! acts (cons a acts)))
      #:emit-preserved! (lambda (a) (set! acts (cons a acts)))))
    (reverse acts))
  (define acts-rg-fp (run-siege-ucm roaches-16 (append tempests-4 enemy-stalker-rear) 'regroup-stage #t #f #t))
  (define acts-rg-no (run-siege-ucm roaches-16 (append tempests-4 enemy-stalker-rear) 'regroup-stage #t #f #f))
  (define mv-601 (findf (lambda (a) (and (pair? a) (eq? (car a) 'move) (= (cadr a) 601))) acts-rg-fp))
  (define acts-cp (run-siege-ucm roaches-16 (append tempests-4 enemy-stalker-rear) 'commit-push #f #t #t))
  (check-test "T4a: Live run-unit-combat-micro! clears non-commit Roaches >= 16.5t from Tempests (fp/#f parity) & preserves commit-push"
              (and mv-601
                   (>= (pt-dist (caddr mv-601) (cadddr mv-601) 110.0 100.0) 16.5)
                   (equal? acts-rg-fp acts-rg-no)
                   (not (findf (lambda (a) (and (pair? a) (eq? (car a) 'move) (< (caddr a) 96.0))) acts-cp)))
              (format "rg=~a cp=~a" mv-601 acts-cp))

  ;; T4b: `operation-controller.rkt` `'pre-arc-hold` anchor maintains >= 16.5t clearance from visible Tempests
  ;;      even when `mining-frontier-anchor` sits 12.0t inside Tempest range (outside 28t of own THs)!
  (define stalkers-10
    (for/list ([i (in-range 10)])
      (mk-u (+ 701 i) 'stalker (+ 84.0 (* 0.3 i)) 100.0 #:hp 80.0 #:shield 80.0)))
  (define tempests-4-wall
    (for/list ([i (in-range 4)])
      (mk-u (+ 750 i) 'tempest (+ 110.0 (* 0.5 i)) 100.0 #:hp 200.0 #:shield 100.0 #:flying #t)))
  (define p-tempest-hold
    (evaluate-tactical-operation
     #:frame 12000 #:race 'Protoss #:live-obs? #t
     #:combat-units stalkers-10 #:enemy-units tempests-4-wall
     #:ally-buildings p-ths #:supply-used 56
     #:base-x 32.5 #:base-y 32.5 #:nat-x 56.5 #:nat-y 32.5
     #:mining-frontier-anchor (cons 98.0 100.0) ;; 12.0t from Tempest at (110, 100), > 28t from Nat!
     #:enemy-x 160.0 #:enemy-y 160.0))
  (define tp-anc (tactical-op-plan-pre-arc-anchor-pt p-tempest-hold))
  (define tp-min-d
    (and (pair? tp-anc)
         (for/fold ([md +inf.0]) ([te (in-list tempests-4-wall)])
           (min md (pt-dist (car tp-anc) (cdr tp-anc) (hash-ref te 'x) (hash-ref te 'y))))))
  (check-test "T4b: operation-controller pre-arc-hold anchor maintains >= 16.5t clearance from visible Tempests"
              (and (eq? (tactical-op-plan-op-mode p-tempest-hold) 'pre-arc-hold)
                   (pair? tp-anc)
                   (>= tp-min-d 16.5))
              (format "mode=~a anc=~a min-d=~a"
                      (tactical-op-plan-op-mode p-tempest-hold) tp-anc tp-min-d))

  ;; T4c: `operation-controller.rkt` `'regroup-stage` / `'vanguard-cohesion-converge`
  ;;      maintains >= 16.5t clearance from visible `siege-tank-sieged` outside 28t of own THs!
  (define strung-out-32
    (append (for/list ([i (in-range 12)])
              (mk-u (+ 801 i) 'stalker (+ 100.0 (* 0.2 i)) 100.0 #:hp 80.0 #:shield 80.0))
            (for/list ([i (in-range 10)])
              (mk-u (+ 821 i) 'stalker (+ 68.0 (* 0.2 i)) 70.0 #:hp 80.0 #:shield 80.0))
            (for/list ([i (in-range 10)])
              (mk-u (+ 841 i) 'stalker (+ 42.0 (* 0.2 i)) 70.0 #:hp 80.0 #:shield 80.0))))
  (define vanguard-enemies-with-forward-tank
    (append (for/list ([i (in-range 25)])
              (mk-u (+ 860 i) 'stalker (+ 123.0 (* 0.2 i)) 100.0 #:hp 80.0 #:shield 80.0))
            ;; Flank Sieged Tank at (72.0, 95.5): > 26t from vanguard (100,100), > 25t from mid (68,70),
            ;; > 28t from Nat, and 14.25t < 16.5t from ally centroid (71.9, 81.25)!
            (list (mk-u 899 'siege-tank-sieged 72.0 95.5 #:hp 175.0 #:sieged #t))))
  (define p-vg-tank
    (evaluate-tactical-operation
     #:frame 9408 #:race 'Protoss #:live-obs? #t
     #:combat-units strung-out-32 #:enemy-units vanguard-enemies-with-forward-tank
     #:ally-buildings p-ths #:supply-used 112
     #:base-x 32.5 #:base-y 32.5 #:nat-x 56.5 #:nat-y 32.5
     #:enemy-x 167.5 #:enemy-y 167.5))
  (define vg-anc (tactical-op-plan-regroup-pt p-vg-tank))
  (define vg-tk-d (and (pair? vg-anc) (pt-dist (car vg-anc) (cdr vg-anc) 72.0 95.5)))
  (check-test "T4c: vanguard-cohesion-converge regroup-pt maintains >= 16.5t clearance from visible Sieged Tank"
              (and (eq? (tactical-op-plan-op-mode p-vg-tank) 'regroup-stage)
                   (eq? (tactical-op-plan-rationale p-vg-tank) 'vanguard-cohesion-converge)
                   (pair? vg-anc)
                   (>= vg-tk-d 16.5))
              (format "mode=~a rat=~a anc=~a tk-d=~a"
                      (tactical-op-plan-op-mode p-vg-tank)
                      (tactical-op-plan-rationale p-vg-tank)
                      vg-anc vg-tk-d))

  ;; T4d: NEGATIVE GUARD in `operation-controller.rkt` -- When staging anchor is <= 28.0t of own Town Hall,
  ;;      `enforce-staging-siege-arc-clearance` preserves our Natural/home anchor (never retreats behind own base)!
  (define p-nat-anchor
    (evaluate-tactical-operation
     #:frame 12000 #:race 'Protoss #:live-obs? #t
     #:combat-units (for/list ([i (in-range 4)])
                      (mk-u (+ 901 i) 'stalker (+ 56.0 (* 0.3 i)) 33.0 #:hp 80.0 #:shield 80.0))
     #:enemy-units (for/list ([i (in-range 4)])
                     ;; 4 Tempests at (70.0, 32.5): 13.5t from Nat (56.5, 32.5), where Nat is 0.0t <= 28.0t of own TH!
                     (mk-u (+ 950 i) 'tempest (+ 70.0 (* 0.5 i)) 32.5 #:hp 200.0 #:shield 100.0 #:flying #t))
     #:ally-buildings p-ths #:supply-used 40
     #:base-x 32.5 #:base-y 32.5 #:nat-x 56.5 #:nat-y 32.5
     #:pullback-active? #t
     #:enemy-x 160.0 #:enemy-y 160.0))
  (define nat-anc (tactical-op-plan-pre-arc-anchor-pt p-nat-anchor))
  (check-test "T4d: NEGATIVE GUARD -- Staging anchor within <= 28t of own Town Hall never retreats off home base"
              (and (pair? nat-anc)
                   (<= (pt-dist (car nat-anc) (cdr nat-anc) 56.5 32.5) 28.0))
              (format "mode=~a anc=~a" (tactical-op-plan-op-mode p-nat-anchor) nat-anc)))

(printf "\nl95c-stutter-and-siege-standoff-test: ~a passed, ~a failed\n" pass-cnt fail-cnt)
(when (> fail-cnt 0)
  (exit 1))
