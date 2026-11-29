#lang racket/base

;; =============================================================================
;; `tests/l92-siege-and-crisis-tactics-tests.rkt`
;; Loop 92 Layer-3 / Layer-4 Tactical Verification Suite:
;;   1. Ground Siege-Wall Hold/Contain (`lib/tactics/operation-controller.rkt`)
;;   2. Ravager Corrosive Bile & Viper Priority on `siege-tank-sieged`
;;      (`lib/tactics/pro-spellcaster-micro.rkt`)
;;   3. Solo Early Protoss Zealot Melee-Flood Tether
;;      (`lib/tactics/unit-combat-micro.rkt`)
;; =============================================================================

(require racket/list
         racket/math
         racket/set
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/operation-controller.rkt"
         "../lib/tactics/pro-spellcaster-micro.rkt"
         "../lib/tactics/unit-combat-micro.rkt"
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

(define (dist2d x1 y1 x2 y2)
  (sqrt (+ (sqr (- x1 x2)) (sqr (- y1 y2)))))

(define (mk-u id sym x y
              #:hp [hp 100.0]
              #:max-hp [max-hp hp]
              #:shield [sh 0.0]
              #:max-shield [max-sh sh]
              #:energy [en 0.0]
              #:flying [fly? #f]
              #:is-building [bldg? #f]
              #:bp [bp 1.0])
  (hash 'id id 'tag id 'type sym 'x (exact->inexact x) 'y (exact->inexact y) 'z 10.0
        'hp (exact->inexact hp) 'max-hp (exact->inexact max-hp)
        'shield (exact->inexact sh) 'shields (exact->inexact sh)
        'max-shield (exact->inexact max-sh) 'max-shields (exact->inexact max-sh)
        'energy (exact->inexact en) 'flying fly? 'flying? fly?
        'is-building bldg? 'build-progress bp
        'display-type 1 'snapshot? #f 'order-count 0 'order-ability-id 0))

(define (mk-th id sym x y)
  (mk-u id sym x y #:hp 1500.0 #:max-hp 1500.0 #:is-building #t))

(printf "=== Loop 92 Siege-Wall, Spellcaster & Early Defender Tactics Suite ===\n")

;; -----------------------------------------------------------------------------
;; Section 1: Ground Siege-Wall Hold/Contain (`operation-controller.rkt`)
;; -----------------------------------------------------------------------------
(let ()
  (define z-4ths (list (mk-th 1 'hatchery 32.0 32.0)
                       (mk-th 2 'hatchery 56.0 32.0)
                       (mk-th 3 'hatchery 82.0 32.0)
                       (mk-th 4 'hatchery 32.0 64.0)))
  (define p-3ths (list (mk-th 11 'nexus 32.0 32.0)
                       (mk-th 12 'nexus 56.0 32.0)
                       (mk-th 13 'nexus 82.0 32.0)))
  (define t-3ths (list (mk-th 21 'orbital-command 32.0 32.0)
                       (mk-th 22 'orbital-command 56.0 32.0)
                       (mk-th 23 'orbital-command 82.0 32.0)))

  ;; 4 visible sieged Tanks + 24 Marines + 4 Medivacs + 6 Marauders at (125, 110) (`4450` val)
  ;; so a 107-supply Roach+Hydra+11-Ravager Zerg army (`7187` val) sits at `1.61x` (`>= 1.18x` AND
  ;; `>= 105` supply, which previously bypassed into frontal suicide, yet `< 2.20x` overwhelming!)
  (define vis-4tanks-bio
    (append (for/list ([i (in-range 4)])
              (mk-u (+ 500 i) 'siege-tank-sieged (+ 124.0 (* 1.5 i)) 110.0 #:hp 175.0))
            (for/list ([i (in-range 24)])
              (mk-u (+ 520 i) 'marine (+ 121.0 (* 0.3 i)) 108.0 #:hp 55.0))
            (for/list ([i (in-range 6)])
              (mk-u (+ 545 i) 'marauder (+ 120.5 (* 0.4 i)) 107.0 #:hp 125.0))
            (for/list ([i (in-range 4)])
              (mk-u (+ 552 i) 'medivac (+ 122.0 (* 0.8 i)) 109.0 #:hp 150.0 #:flying #t))))
  ;; 6 visible sieged Tanks + 16 Marines at (125, 110)
  (define vis-6tanks-bio
    (append (for/list ([i (in-range 6)])
              (mk-u (+ 560 i) 'siege-tank-sieged (+ 123.0 (* 1.5 i)) 110.0 #:hp 175.0))
            (for/list ([i (in-range 16)])
              (mk-u (+ 570 i) 'marine (+ 121.0 (* 0.4 i)) 108.0 #:hp 55.0))))

  ;; (1a) Zerg 108-supply Roach + Hydra + 11 Ravagers (0 Vipers/Brood Lords) vs 4 visible
  ;;      sieged Tanks + Marines -> `'pre-arc-hold` (`'unanswered-ground-siege-wall`),
  ;;      suppresses main attack AND local charge, and holds contain anchor >= 14.5t (> 13t) from Tanks!
  (define z-roach-hydra-rav11
    (append (for/list ([i (in-range 26)])
              (mk-u (+ 100 i) 'roach (+ 92.0 (* 0.3 i)) 88.0 #:hp 145.0))
            (for/list ([i (in-range 11)])
              (mk-u (+ 140 i) 'ravager (+ 93.0 (* 0.3 i)) 87.0 #:hp 120.0))
            (for/list ([i (in-range 11)])
              (mk-u (+ 160 i) 'hydralisk (+ 91.0 (* 0.3 i)) 86.0 #:hp 90.0))))
  (define p-z-hold
    (evaluate-tactical-operation
     #:frame 11800 #:race 'Zerg #:live-obs? #t
     #:combat-units z-roach-hydra-rav11 #:enemy-units vis-4tanks-bio
     #:ally-buildings z-4ths
     #:base-x 32.0 #:base-y 32.0 #:nat-x 56.0 #:nat-y 32.0
     #:our-bases 4))
  (define anc (tactical-op-plan-pre-arc-anchor-pt p-z-hold))
  (define min-tank-d
    (if (pair? anc)
        (for/fold ([md +inf.0]) ([e (in-list vis-4tanks-bio)]
                                 #:when (eq? (hash-ref e 'type) 'siege-tank-sieged))
          (min md (dist2d (car anc) (cdr anc) (hash-ref e 'x) (hash-ref e 'y))))
        0.0))
  (check-true "L92-S1a-zerg-ravager-roach-hydra-holds-outside-13t-vs-4-sieged-tanks"
              (and (eq? (tactical-op-plan-op-mode p-z-hold) 'pre-arc-hold)
                   (eq? (tactical-op-plan-rationale p-z-hold) 'unanswered-ground-siege-wall)
                   (tactical-op-plan-suppress-main-attack? p-z-hold)
                   (not (tactical-op-plan-should-engage-local? p-z-hold))
                   (pair? anc)
                   (>= min-tank-d 14.4))
              (format "mode=~a rat=~a sup=~a eng=~a anc=~a minD=~a"
                      (tactical-op-plan-op-mode p-z-hold)
                      (tactical-op-plan-rationale p-z-hold)
                      (tactical-op-plan-suppress-main-attack? p-z-hold)
                      (tactical-op-plan-should-engage-local? p-z-hold)
                      anc min-tank-d))

  ;; (1b) Same army WITH soft-base redirect -> `'flank-rotate` around Tank wall!
  (define p-z-flank
    (evaluate-tactical-operation
     #:frame 11800 #:race 'Zerg #:live-obs? #t
     #:combat-units z-roach-hydra-rav11 #:enemy-units vis-4tanks-bio
     #:ally-buildings z-4ths
     #:base-x 32.0 #:base-y 32.0 #:nat-x 56.0 #:nat-y 32.0
     #:choke-redirect-xy (cons 135.0 45.0)
     #:our-bases 4))
  (check-true "L92-S1b-unanswered-4-sieged-tanks-with-redirect-flank-rotates"
              (eq? (tactical-op-plan-op-mode p-z-flank) 'flank-rotate)
              (format "mode=~a rat=~a" (tactical-op-plan-op-mode p-z-flank) (tactical-op-plan-rationale p-z-flank)))

  ;; (1c) Low win probability (`win-prob = 0.25 < 0.45`) vs 4 known Siege Tanks in fog
  ;;      holds `'pre-arc-hold` (`'unanswered-ground-siege-wall`) instead of suiciding!
  (define owm-4tanks-fog
    (owm-control-signals
     3 3 3 #f #f #f #f 4 4 1400 500 12000 4000
     50 2 6 6 4 0 0 #f #f #f 0.0 #f #f
     36 4200 40 4600 4 #f #f 0 0 0 0 'MacroStandard))
  (define p-low-wp
    (evaluate-tactical-operation
     #:frame 11200 #:race 'Zerg #:live-obs? #t
     #:combat-units z-roach-hydra-rav11 #:enemy-units '()
     #:owm-signals owm-4tanks-fog
     #:combat-pred-ht (hasheq 'win-prob 0.25 'should-engage? #t)
     #:ally-buildings z-4ths
     #:base-x 32.0 #:base-y 32.0 #:nat-x 56.0 #:nat-y 32.0
     #:our-bases 4))
  (check-true "L92-S1c-low-win-prob-vs-4-known-tanks-holds-instead-of-suicide-attack"
              (and (eq? (tactical-op-plan-op-mode p-low-wp) 'pre-arc-hold)
                   (eq? (tactical-op-plan-rationale p-low-wp) 'unanswered-ground-siege-wall))
              (format "mode=~a rat=~a" (tactical-op-plan-op-mode p-low-wp) (tactical-op-plan-rationale p-low-wp)))

  ;; (1d) Heavy ground siege-breakers commit cleanly across all 3 races:
  ;;      - Zerg: 2 Vipers + 2 Brood Lords + Roaches vs 6 visible sieged Tanks + Marines
  ;;      - Terran: 4 Siege Tanks + Marines vs 4 visible sieged Tanks + Marines
  ;;      - Protoss: 3 Immortals + 2 Disruptors + Stalkers vs 6 visible sieged Tanks + Marines
  (define z-viper-bl
    (append (for/list ([i (in-range 2)]) (mk-u (+ 200 i) 'viper (+ 92.0 i) 88.0 #:hp 150.0 #:flying #t))
            (for/list ([i (in-range 2)]) (mk-u (+ 210 i) 'brood-lord (+ 93.0 i) 89.0 #:hp 225.0 #:flying #t))
            (for/list ([i (in-range 26)]) (mk-u (+ 220 i) 'roach (+ 92.0 (* 0.3 i)) 87.0 #:hp 145.0))))
  (define t-tanks-bio
    (append (for/list ([i (in-range 4)]) (mk-u (+ 260 i) 'siege-tank (+ 92.0 i) 88.0 #:hp 175.0))
            (for/list ([i (in-range 28)]) (mk-u (+ 270 i) 'marine (+ 93.0 (* 0.2 i)) 87.0 #:hp 55.0))))
  (define p-imm-dis
    (append (for/list ([i (in-range 3)]) (mk-u (+ 310 i) 'immortal (+ 92.0 i) 88.0 #:hp 200.0 #:shield 100.0))
            (for/list ([i (in-range 2)]) (mk-u (+ 320 i) 'disruptor (+ 91.0 i) 87.0 #:hp 100.0 #:shield 100.0))
            (for/list ([i (in-range 22)]) (mk-u (+ 330 i) 'stalker (+ 93.0 (* 0.3 i)) 87.0 #:hp 80.0 #:shield 80.0))))
  (define p-z-vbl-commit
    (evaluate-tactical-operation
     #:frame 12500 #:race 'Zerg #:live-obs? #t
     #:combat-units z-viper-bl #:enemy-units vis-6tanks-bio
     #:ally-buildings z-4ths #:base-x 32.0 #:base-y 32.0 #:nat-x 56.0 #:nat-y 32.0 #:our-bases 4))
  (define vis-4tanks-parity
    (append (for/list ([i (in-range 4)])
              (mk-u (+ 595 i) 'siege-tank-sieged (+ 124.0 (* 1.5 i)) 110.0 #:hp 175.0))
            (for/list ([i (in-range 16)])
              (mk-u (+ 605 i) 'marine (+ 121.0 (* 0.4 i)) 108.0 #:hp 55.0))))
  (define p-t-tk-commit
    (evaluate-tactical-operation
     #:frame 11800 #:race 'Terran #:live-obs? #t
     #:combat-units t-tanks-bio #:enemy-units vis-4tanks-parity
     #:ally-buildings t-3ths #:base-x 32.0 #:base-y 32.0 #:nat-x 56.0 #:nat-y 32.0 #:our-bases 3))
  (define p-p-id-commit
    (evaluate-tactical-operation
     #:frame 12500 #:race 'Protoss #:live-obs? #t
     #:combat-units p-imm-dis #:enemy-units vis-6tanks-bio
     #:ally-buildings p-3ths #:base-x 32.0 #:base-y 32.0 #:nat-x 56.0 #:nat-y 32.0 #:our-bases 3))
  (check-true "L92-S1d-all-3-races-with-heavy-siege-breakers-commit-push"
              (and (eq? (tactical-op-plan-op-mode p-z-vbl-commit) 'commit-push)
                   (eq? (tactical-op-plan-op-mode p-t-tk-commit) 'commit-push)
                   (eq? (tactical-op-plan-op-mode p-p-id-commit) 'commit-push))
              (format "z=~a t=~a p=~a"
                      (tactical-op-plan-op-mode p-z-vbl-commit)
                      (tactical-op-plan-op-mode p-t-tk-commit)
                      (tactical-op-plan-op-mode p-p-id-commit)))

  ;; (1e) Overwhelming >= 2.20x advantage crushes 4 bare unsupported sieged Tanks cleanly!
  (define vis-4tanks-bare
    (for/list ([i (in-range 4)])
      (mk-u (+ 590 i) 'siege-tank-sieged (+ 124.0 (* 1.5 i)) 110.0 #:hp 175.0)))
  (define p-z-overwhelm
    (evaluate-tactical-operation
     #:frame 11800 #:race 'Zerg #:live-obs? #t
     #:combat-units z-roach-hydra-rav11 #:enemy-units vis-4tanks-bare
     #:ally-buildings z-4ths #:base-x 32.0 #:base-y 32.0 #:nat-x 56.0 #:nat-y 32.0 #:our-bases 4))
  (check-true "L92-S1e-overwhelming-2.2x-advantage-commits-vs-4-bare-sieged-tanks"
              (and (eq? (tactical-op-plan-op-mode p-z-overwhelm) 'commit-push)
                   (>= (tactical-op-plan-eff-power-ratio p-z-overwhelm) 2.20))
              (format "mode=~a ratio=~a"
                      (tactical-op-plan-op-mode p-z-overwhelm)
                      (tactical-op-plan-eff-power-ratio p-z-overwhelm))))

;; -----------------------------------------------------------------------------
;; Section 2: Ravager Corrosive Bile & Viper Priority (`pro-spellcaster-micro.rkt`)
;; -----------------------------------------------------------------------------
(let ()
  ;; (2a) Ravager prioritizes `siege-tank-sieged` strictly above Bunker and moving Marine clump!
  (define rav1 (mk-u 2001 'ravager 50.0 50.0 #:hp 120.0))
  (define tk-s1 (mk-u 2501 'siege-tank-sieged 58.0 50.0 #:hp 175.0))
  (define bnk1  (mk-u 2502 'bunker 56.0 50.0 #:hp 400.0 #:is-building #t))
  (define marines-clump
    (for/list ([i (in-range 6)])
      (mk-u (+ 2510 i) 'marine (+ 55.0 (* 0.2 i)) (+ 52.0 (* 0.1 i)) #:hp 55.0)))
  (define d-rav-prio
    (plan-zerg-spellcaster-micro (list rav1) (cons tk-s1 marines-clump)
                                 #:enemy-buildings (list bnk1)
                                 #:current-frame 6000))
  (define r1 (and (= (length d-rav-prio) 1) (first d-rav-prio)))
  (check-true "L92-S2a-ravager-bile-prioritizes-siege-tank-sieged-over-bunker-and-marines"
              (and r1
                   (eq? (spell-directive-ability r1) 'corrosive-bile)
                   (eq? (spell-directive-pattern-name r1) 'ravager-siege-static-bile)
                   (<= (dist2d (spell-directive-target-x r1) (spell-directive-target-y r1) 58.0 50.0) 0.9))
              (format "dirs=~a" d-rav-prio))

  ;; (2b) 6 Ravagers vs 2 `siege-tank-sieged` (175 HP each) + 6 Marines:
  ;;      3 Biles (`180` dmg instant kill) focus Tank #1 AND 3 Biles focus Tank #2 (0 wasted on Marines!)
  (define ravs6
    (for/list ([i (in-range 6)])
      (mk-u (+ 2100 i) 'ravager 50.0 (+ 48.0 (* 0.8 i)) #:hp 120.0)))
  (define tk-a (mk-u 2601 'siege-tank-sieged 57.5 49.0 #:hp 175.0))
  (define tk-b (mk-u 2602 'siege-tank-sieged 57.5 53.0 #:hp 175.0))
  (define d-rav6
    (plan-zerg-spellcaster-micro ravs6 (append (list tk-a tk-b) marines-clump)
                                 #:current-frame 6200))
  (define near-a
    (count (lambda (d)
             (and (eq? (spell-directive-pattern-name d) 'ravager-siege-static-bile)
                  (<= (dist2d (spell-directive-target-x d) (spell-directive-target-y d) 57.5 49.0) 1.0)))
           d-rav6))
  (define near-b
    (count (lambda (d)
             (and (eq? (spell-directive-pattern-name d) 'ravager-siege-static-bile)
                  (<= (dist2d (spell-directive-target-x d) (spell-directive-target-y d) 57.5 53.0) 1.0)))
           d-rav6))
  (check-true "L92-S2b-6-ravagers-focus-3-biles-each-on-2-sieged-tanks-zero-bio-spill"
              (and (= (length d-rav6) 6)
                   (= near-a 3)
                   (= near-b 3))
              (format "total=~a nearA=~a nearB=~a dirs=~a" (length d-rav6) near-a near-b d-rav6))

  ;; (2c) 2 expendable friendly Zerglings biting a `siege-tank-sieged` do NOT block Ravager Bile!
  (define ling-ff1 (mk-u 2151 'zergling 57.8 50.0 #:hp 35.0))
  (define ling-ff2 (mk-u 2152 'zergling 58.2 50.1 #:hp 35.0))
  (define d-rav-ling
    (plan-zerg-spellcaster-micro (list rav1 ling-ff1 ling-ff2) (list tk-s1)
                                 #:current-frame 6400))
  (check-true "L92-S2c-expendable-zerglings-do-not-block-ravager-bile-on-sieged-tank"
              (and (= (length d-rav-ling) 1)
                   (eq? (spell-directive-ability (first d-rav-ling)) 'corrosive-bile)
                   (eq? (spell-directive-pattern-name (first d-rav-ling)) 'ravager-siege-static-bile))
              (format "dirs=~a" d-rav-ling))

  ;; (2d) Viper Blinding Cloud (`110e`) prioritizes 2 spaced `siege-tank-sieged` (`3.4t` apart)
  ;;      over a tight ball of 6 moving Marines, landing right on the Tank midpoint!
  (define vip-bc (mk-u 2201 'viper 50.0 50.0 #:hp 150.0 #:energy 110.0 #:flying #t))
  (define tk-sp1 (mk-u 2701 'siege-tank-sieged 60.0 48.0 #:hp 175.0))
  (define tk-sp2 (mk-u 2702 'siege-tank-sieged 60.0 51.4 #:hp 175.0)) ;; 3.4t apart!
  (define bio-6
    (for/list ([i (in-range 6)])
      (mk-u (+ 2710 i) 'marine (+ 56.0 (* 0.2 i)) (+ 55.0 (* 0.1 i)) #:hp 55.0)))
  (define d-vip-bc
    (plan-zerg-spellcaster-micro (list vip-bc) (append (list tk-sp1 tk-sp2) bio-6)
                                 #:current-frame 6600))
  (define bc1 (and (= (length d-vip-bc) 1) (first d-vip-bc)))
  (check-true "L92-S2d-viper-blinding-cloud-prefers-2-spaced-sieged-tanks-over-6-marines"
              (and bc1
                   (eq? (spell-directive-ability bc1) 'blinding-cloud)
                   (<= (dist2d (spell-directive-target-x bc1) (spell-directive-target-y bc1) 60.0 49.7) 0.5))
              (format "dirs=~a" d-vip-bc))

  ;; (2e) Viper Abduct (`80e`, `< 100e`) prioritizes `siege-tank-sieged` (`130.0`) strictly above
  ;;      Thor (`120.0`) and unsieged `siege-tank` (`90.0`)!
  (define vip-abd (mk-u 2202 'viper 50.0 50.0 #:hp 150.0 #:energy 80.0 #:flying #t))
  (define rch1 (mk-u 2211 'roach 44.0 50.0 #:hp 145.0))
  (define rch2 (mk-u 2212 'roach 44.0 51.0 #:hp 145.0))
  (define e-thor  (mk-u 2801 'thor 58.0 49.0 #:hp 400.0))
  (define e-tkmob (mk-u 2802 'siege-tank 58.0 50.0 #:hp 175.0))
  (define e-tksgd (mk-u 2803 'siege-tank-sieged 58.5 51.0 #:hp 175.0))
  (define d-vip-abd
    (plan-zerg-spellcaster-micro (list vip-abd rch1 rch2) (list e-thor e-tkmob e-tksgd)
                                 #:current-frame 6800))
  (define abd1 (and (= (length d-vip-abd) 1) (first d-vip-abd)))
  (check-true "L92-S2e-viper-abduct-prioritizes-siege-tank-sieged-over-thor-and-unsieged-tank"
              (and abd1
                   (eq? (spell-directive-ability abd1) 'abduct)
                   (= (spell-directive-target-tag abd1) 2803))
              (format "dirs=~a" d-vip-abd))

  ;; (2f) `110e` Viper holds Abduct (`bcloud-clump-in-15t?`) when 2 spaced `siege-tank-sieged`
  ;;      (`3.4t` apart) sit `13.5t` away (`> 12.5t` approach, `<= 15.0t`) instead of wasting Abduct!
  (define vip-hold (mk-u 2203 'viper 50.0 50.0 #:hp 150.0 #:energy 110.0 #:flying #t))
  (define rch3 (mk-u 2213 'roach 45.0 49.0 #:hp 145.0))
  (define rch4 (mk-u 2214 'roach 45.0 51.0 #:hp 145.0))
  (define tk-far1 (mk-u 2851 'siege-tank-sieged 63.5 48.5 #:hp 175.0))
  (define tk-far2 (mk-u 2852 'siege-tank-sieged 63.5 51.9 #:hp 175.0))
  (define col-near (mk-u 2853 'colossus 58.0 50.0 #:hp 200.0 #:shield 150.0))
  (define d-vip-hold
    (plan-zerg-spellcaster-micro (list vip-hold rch1 rch2 rch3 rch4) (list tk-far1 tk-far2 col-near)
                                 #:current-frame 7000))
  (check-true "L92-S2f-110e-viper-holds-abduct-for-spaced-sieged-tank-blinding-cloud-within-15t"
              (not (ormap (lambda (d) (eq? (spell-directive-ability d) 'abduct)) d-vip-hold))
              (format "dirs=~a" d-vip-hold)))

;; -----------------------------------------------------------------------------
;; Section 3: Solo Early Protoss Zealot Melee-Flood Tether (`unit-combat-micro.rkt`)
;; -----------------------------------------------------------------------------
(let ()
  (define p-nexus (mk-th 3001 'nexus 32.0 32.0))
  (define p-probes
    (for/list ([i (in-range 12)])
      (mk-u (+ 3010 i) 'probe (+ 27.5 (* 0.15 i)) (+ 30.0 (* 0.35 i)) #:hp 20.0 #:shield 20.0)))
  (define ramp-lings-6
    (for/list ([i (in-range 6)])
      (mk-u (+ 3500 i) 'zergling (+ 44.0 (* 0.4 i)) (+ 39.0 (* 0.3 i)) #:hp 35.0)))

  (define (run-zealot-step combat-us ally-us enemies #:use-fp? [use-fp? #t])
    (define emitted '())
    (define fp (and use-fp? (build-frame-perception 2750 ally-us (list p-nexus) enemies '())))
    (define ctx
      (make-combat-micro-ctx
       #:fp fp
       #:obs (hasheq 'frame 2750 'supply-used 22 'map-width 160.0 'map-height 160.0)
       #:frame 2750
       #:live-obs? #t
       #:live-tactics-obs? #t
       #:ally-units ally-us
       #:ally-bldgs (list p-nexus)
       #:combat-units combat-us
       #:enemy-units enemies
       #:engagement-enemies enemies
       #:base-x 32.0 #:base-y 32.0
       #:nat-x 52.0 #:nat-y 46.0
       #:enemy-x 140.0 #:enemy-y 140.0
       #:prelim-army-cx 34.0 #:prelim-army-cy 34.0
       #:ground-army-cx 34.0 #:ground-army-cy 34.0
       #:live-combat-supply (* 2.0 (length combat-us))
       #:live-owned-townhalls 1
       #:emit! (lambda (a) (set! emitted (cons a emitted)))
       #:emit-preserved! (lambda (a) (set! emitted (cons a emitted)))))
    (run-unit-combat-micro! ctx)
    (reverse emitted))

  ;; (3a) Solo Zealot #1 spawned at ramp Gateway (40, 38) vs 6 ramp Zerglings -> retreats into
  ;;      mineral-line pocket (`move` near Probes <= 6t of Nexus), exact `fp` vs `#f` parity!
  (define z1-ramp (mk-u 3101 'zealot 40.0 38.0 #:hp 100.0 #:shield 50.0))
  (define acts-3a-fp (run-zealot-step (list z1-ramp) (cons z1-ramp p-probes) ramp-lings-6 #:use-fp? #t))
  (define acts-3a-no (run-zealot-step (list z1-ramp) (cons z1-ramp p-probes) ramp-lings-6 #:use-fp? #f))
  (define m3a (and (= (length acts-3a-fp) 1) (first acts-3a-fp)))
  (check-true "L92-S3a-solo-zealot-pulls-back-to-mineral-line-vs-6-ramp-lings-fp-parity"
              (and (equal? acts-3a-fp acts-3a-no)
                   m3a
                   (eq? (first m3a) 'move)
                   (= (second m3a) 3101)
                   (<= (dist2d (third m3a) (fourth m3a) 32.0 32.0) 6.0))
              (format "fp=~a no=~a" acts-3a-fp acts-3a-no))

  ;; (3b) Solo Zealot #1 already inside mineral-line pocket (28.5, 32.0) vs 6 ramp Zerglings -> `hold-position`!
  (define z1-home (mk-u 3101 'zealot 28.5 32.0 #:hp 100.0 #:shield 50.0))
  (define acts-3b (run-zealot-step (list z1-home) (cons z1-home p-probes) ramp-lings-6 #:use-fp? #t))
  (check-true "L92-S3b-solo-zealot-in-mineral-line-holds-position-instead-of-chasing-ramp-lings"
              (equal? acts-3b '((hold-position 3101)))
              (format "acts=~a" acts-3b))

  ;; (3c) Once Zerglings breach inside `<= 7.5t` of Nexus, solo Zealot #1 engages immediately!
  (define min-lings-6
    (for/list ([i (in-range 6)])
      (mk-u (+ 3550 i) 'zergling (+ 35.5 (* 0.3 i)) (+ 32.0 (* 0.2 i)) #:hp 35.0)))
  (define acts-3c (run-zealot-step (list z1-home) (cons z1-home p-probes) min-lings-6 #:use-fp? #t))
  (check-true "L92-S3c-solo-zealot-engages-immediately-when-lings-enter-mineral-line-7.5t"
              (and (pair? acts-3c)
                   (eq? (first (first acts-3c)) 'attack-unit)
                   (= (second (first acts-3c)) 3101))
              (format "acts=~a" acts-3c))

  ;; (3d) Once Zealot #2 pops (`>= 2` defenders), leash releases and BOTH Zealots engage!
  (define z2-home (mk-u 3102 'zealot 39.0 37.5 #:hp 100.0 #:shield 50.0))
  (define acts-3d (run-zealot-step (list z1-ramp z2-home) (append (list z1-ramp z2-home) p-probes) ramp-lings-6 #:use-fp? #t))
  (define atk-tags
    (for/list ([a (in-list acts-3d)]
               #:when (and (pair? a) (memq (first a) '(attack-unit attack-pos))))
      (second a)))
  (check-true "L92-S3d-two-zealots-release-solo-tether-and-engage-together"
              (and (memv 3101 atk-tags) (memv 3102 atk-tags) #t)
              (format "acts=~a" acts-3d)))

(printf "\n=== Loop 92 Siege & Crisis Tactics Summary: ~a/~a passed, ~a failed ===\n"
        tests-passed tests-run tests-failed)
(when (> tests-failed 0)
  (exit 1))
