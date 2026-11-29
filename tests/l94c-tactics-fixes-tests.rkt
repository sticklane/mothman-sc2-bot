#lang racket/base

;; =============================================================================
;; `tests/l94c-tactics-fixes-tests.rkt`
;; Loop 94C Lane 3 Tactics Fixes Unit & Regression Suite
;;   T1: Nydus Worm / Phasing Prism / Proxy Static-D home-breach immediate recall
;;       (`operation-controller.rkt`) + emerging Nydus focus-fire (`unit-combat-micro.rkt`)
;;   T2: Slow/capital + Bio escort cohort cohesion & 2-base Protoss Natural choke
;;       staging (`staging-groups.rkt`)
;;   T3: Raising lowered wall Depot forward-attack guard (`unit-combat-micro.rkt`)
;; =============================================================================

(require racket/list
         racket/math
         racket/set
         "../lib/sc2-game-constants.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/operation-controller.rkt"
         "../lib/tactics/staging-groups.rkt"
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

(define (dist2d x1 y1 x2 y2)
  (sqrt (+ (sqr (- x1 x2)) (sqr (- y1 y2)))))

(define (mk-u id sym x y
              #:hp [hp 100.0]
              #:max-hp [max-hp hp]
              #:shield [sh 0.0]
              #:max-shield [max-sh sh]
              #:flying [fly? #f]
              #:structure? [struct? #f]
              #:build-progress [bp 1.0])
  (hasheq 'id id 'tag id 'type sym
          'x x 'y y 'z 10.0
          'hp hp 'health hp 'max-hp max-hp 'health-max max-hp
          'shield sh 'shields sh 'max-shield max-sh 'shield-max max-sh
          'flying fly? 'is-flying fly?
          'structure? struct?
          'build-progress bp 'display-type 1))

(printf "=== Loop 94C Lane 3 Tactics Fixes Test Suite ===\n")

;; -----------------------------------------------------------------------------
;; T1: Nydus Main-Breach Immediate Recall + Emerging Nydus Focus-Fire
;; -----------------------------------------------------------------------------
(let ()
  (define z-ths
    (list (mk-u 10 'hatchery 155.0 133.0 #:hp 1500.0 #:structure? #t)
          (mk-u 11 'hatchery 130.0 133.0 #:hp 1500.0 #:structure? #t)))
  (define roaches-5
    (for/list ([i (in-range 5)])
      (mk-u (+ 100 i) 'roach (+ 121.0 (* 0.5 i)) 111.0 #:hp 145.0)))
  (define nydus-in-main
    (mk-u 901 'nydus-canal 142.0 144.0 #:hp 200.0 #:structure? #t #:build-progress 0.35))
  (define f0 (SC2-SECONDS->FRAMES 375))

  ;; T1a: Emerging Nydus Canal inside main mineral line (17t from main TH, ZERO combat units unloaded!)
  ;;      IMMEDIATELY triggers `defend-home` (`home-defense-commit`) aimed directly at (142, 144)!
  (define op-nydus
    (evaluate-tactical-operation
     #:frame f0 #:race 'Zerg
     #:combat-units roaches-5 #:enemy-units '()
     #:ally-buildings z-ths #:enemy-buildings (list nydus-in-main)
     #:base-x 155.0 #:base-y 133.0 #:nat-x 130.0 #:nat-y 133.0
     #:enemy-x 42.0 #:enemy-y 40.0
     #:state (make-tactical-op-state)))
  (define rpt (tactical-op-plan-regroup-pt op-nydus))
  (check-test "T1a: Emerging Nydus Worm inside 32t of owned TH triggers immediate defend-home recall"
              (and (eq? (tactical-op-plan-op-mode op-nydus) 'defend-home)
                   (eq? (tactical-op-plan-rationale op-nydus) 'home-defense-commit)
                   (not (tactical-op-plan-delay-harass-allowed? op-nydus))
                   (pair? rpt)
                   (< (dist2d (car rpt) (cdr rpt) 142.0 144.0) 1.0))
              (format "mode=~a reason=~a rpt=~a dh=~a"
                      (tactical-op-plan-op-mode op-nydus)
                      (tactical-op-plan-rationale op-nydus)
                      rpt
                      (tactical-op-plan-delay-harass-allowed? op-nydus)))

  ;; T1b: Phasing Warp Prism & proxy Cannon <= 32t trigger defend-home; far enemy Nydus/Cannon do NOT!
  (define prism-main (mk-u 902 'warp-prism-phasing 146.0 138.0 #:hp 80.0 #:shield 100.0 #:flying #t))
  (define op-prism
    (evaluate-tactical-operation
     #:frame f0 #:race 'Zerg
     #:combat-units roaches-5 #:enemy-units (list prism-main)
     #:ally-buildings z-ths #:enemy-buildings '()
     #:base-x 155.0 #:base-y 133.0 #:nat-x 130.0 #:nat-y 133.0
     #:enemy-x 42.0 #:enemy-y 40.0
     #:state (make-tactical-op-state)))
  (define proxy-can (mk-u 903 'photon-cannon 135.0 130.0 #:hp 150.0 #:shield 150.0 #:structure? #t))
  (define op-proxy-can
    (evaluate-tactical-operation
     #:frame f0 #:race 'Zerg
     #:combat-units roaches-5 #:enemy-units '()
     #:ally-buildings z-ths #:enemy-buildings (list proxy-can)
     #:base-x 155.0 #:base-y 133.0 #:nat-x 130.0 #:nat-y 133.0
     #:enemy-x 42.0 #:enemy-y 40.0
     #:state (make-tactical-op-state)))
  (define far-nydus (mk-u 904 'nydus-canal 50.0 45.0 #:hp 200.0 #:structure? #t))
  (define op-far-nydus
    (evaluate-tactical-operation
     #:frame f0 #:race 'Zerg
     #:combat-units roaches-5 #:enemy-units '()
     #:ally-buildings z-ths #:enemy-buildings (list far-nydus)
     #:base-x 155.0 #:base-y 133.0 #:nat-x 130.0 #:nat-y 133.0
     #:enemy-x 42.0 #:enemy-y 40.0
     #:state (make-tactical-op-state)))
  (check-test "T1b: Phasing Prism & proxy Cannon trigger defend-home; enemy-base Nydus does not"
              (and (eq? (tactical-op-plan-op-mode op-prism) 'defend-home)
                   (eq? (tactical-op-plan-op-mode op-proxy-can) 'defend-home)
                   (not (eq? (tactical-op-plan-op-mode op-far-nydus) 'defend-home)))
              (format "prism=~a can=~a far=~a"
                      (tactical-op-plan-op-mode op-prism)
                      (tactical-op-plan-op-mode op-proxy-can)
                      (tactical-op-plan-op-mode op-far-nydus)))

  ;; T1c: Nearby Roaches (<= 26t) immediately target-fire emerging home Nydus Worm (`attack-unit uid 901`, fp/#f parity!)
  (define (run-nydus-ucm use-fp?)
    (define acts '())
    (define roaches-near
      (for/list ([i (in-range 4)])
        (mk-u (+ 120 i) 'roach (+ 145.0 (* 0.5 i)) 136.0 #:hp 145.0)))
    (define e-queen (mk-u 910 'queen 143.0 139.0 #:hp 175.0))
    (define obs (hasheq 'race 'Zerg 'frame 8400 'map-width 180.0 'map-height 180.0
                        'ally-units roaches-near 'ally-buildings z-ths
                        'enemy-units (list e-queen) 'enemy-buildings (list nydus-in-main)
                        'base-x 155.0 'base-y 133.0 'nat-x 130.0 'nat-y 133.0))
    (define fp (and use-fp? (build-frame-perception 8400 roaches-near z-ths (list e-queen) (list nydus-in-main) #:race 'Zerg)))
    (run-unit-combat-micro!
     (make-combat-micro-ctx
      #:obs obs #:fp fp #:frame 8400 #:live-obs? #t #:live-upgrades-tracked? #t
      #:base-x 155.0 #:base-y 133.0 #:nat-x 130.0 #:nat-y 133.0
      #:ally-units roaches-near #:combat-units roaches-near #:ally-bldgs z-ths
      #:enemy-units (list e-queen) #:enemy-bldgs (list nydus-in-main)
      #:engagement-enemies (list e-queen nydus-in-main)
      #:emit! (lambda (a) (set! acts (cons a acts)))
      #:emit-preserved! (lambda (a) (set! acts (cons a acts)))))
    (reverse acts))
  (define nw-fp (run-nydus-ucm #t))
  (define nw-no (run-nydus-ucm #f))
  (define nw-atks
    (count (lambda (a) (and (pair? a) (eq? (car a) 'attack-unit) (= (caddr a) 901))) nw-fp))
  (check-test "T1c: Nearby defenders prioritize target-firing emerging home Nydus Worm (fp/#f parity)"
              (and (= nw-atks 4) (equal? nw-fp nw-no))
              (format "nw-atks=~a acts=~a parity=~a" nw-atks nw-fp (equal? nw-fp nw-no))))

;; -----------------------------------------------------------------------------
;; T2: Bio/Tank Cohort Cohesion + Protoss 2-Base Natural Choke Staging
;; -----------------------------------------------------------------------------
(let ()
  (define t-bldgs
    (list (mk-u 200 'orbital-command 32.5 32.5 #:hp 1500.0 #:structure? #t)
          (mk-u 201 'orbital-command 62.5 32.5 #:hp 1500.0 #:structure? #t)
          (mk-u 202 'factory 36.0 35.0 #:hp 1250.0 #:structure? #t)
          (mk-u 203 'barracks 38.0 35.0 #:hp 1000.0 #:structure? #t)))
  (define t-scv (list (mk-u 205 'scv 28.0 32.5 #:hp 45.0)))
  (define far-e (list (mk-u 290 'roach 140.0 140.0 #:hp 145.0)))

  ;; T2a: 3 Siege Tanks + 2 Marines (< 3 escorts) at Main under `combat-suppress-attack? #t`:
  ;;      BOTH Tanks AND Marines batch TOGETHER into `'main-reinforce` (zero Bio/Tank split!),
  ;;      then once Marines #3-#4 join at the staging anchor (`escort-cnt = 4 >= 3`) they dispatch TOGETHER!
  (define mgr-bt (make-staging-group-manager))
  (define bio-tanks-2m
    (append (for/list ([i (in-range 3)]) (mk-u (+ 210 i) 'siege-tank (+ 34.0 (* 0.8 i)) 32.5 #:hp 175.0))
            (for/list ([i (in-range 2)]) (mk-u (+ 220 i) 'marine (+ 35.0 (* 0.5 i)) 33.5 #:hp 45.0))))
  (define r-bt-1
    (step-staging-groups! mgr-bt #:frame 7000 #:live-obs? #t
                          #:ally-units (append t-scv bio-tanks-2m) #:combat-units bio-tanks-2m
                          #:ally-buildings t-bldgs #:enemy-units far-e
                          #:base-x 32.5 #:base-y 32.5 #:nat-x 62.5 #:nat-y 32.5
                          #:enemy-anchor-x 167.5 #:enemy-anchor-y 167.5
                          #:combat-suppress-attack? #t))
  ;; Marines #3-#4 finish at Main alongside the Tanks & Marines #1-#2 -> cohort dispatches TOGETHER!
  (define bio-tanks-4m
    (append (for/list ([i (in-range 3)]) (mk-u (+ 210 i) 'siege-tank (+ 34.0 (* 0.8 i)) 32.5 #:hp 175.0))
            (for/list ([i (in-range 4)]) (mk-u (+ 220 i) 'marine (+ 35.0 (* 0.5 i)) 33.5 #:hp 45.0))))
  (define r-bt-2
    (step-staging-groups! mgr-bt #:frame 7060 #:live-obs? #t
                          #:ally-units (append t-scv bio-tanks-4m) #:combat-units bio-tanks-4m
                          #:ally-buildings t-bldgs #:enemy-units far-e
                          #:base-x 32.5 #:base-y 32.5 #:nat-x 62.5 #:nat-y 32.5
                          #:enemy-anchor-x 167.5 #:enemy-anchor-y 167.5
                          #:combat-suppress-attack? #t))
  (check-test "T2a: Under hold/regroup, Bio escorts batch WITH Siege Tanks and dispatch together"
              (and (set-member? (staging-step-result-handled-tags r-bt-1) 210)
                   (set-member? (staging-step-result-handled-tags r-bt-1) 220)
                   (set-member? (staging-step-result-handled-tags r-bt-1) 221)
                   (memq 'main-reinforce (staging-step-result-dispatched-groups r-bt-2)))
              (format "h1=~a disp2=~a stg2=~a"
                      (staging-step-result-handled-tags r-bt-1)
                      (staging-step-result-dispatched-groups r-bt-2)
                      (staging-step-result-staging-groups r-bt-2)))

  ;; T2b: 3 Siege Tanks at Factory with 8 already-advancing Marines mid-map (`front-cnt = 8 >= 6`)
  ;;      under `combat-suppress-attack? #t` are NOT pinned forever behind advancing Bio!
  (define mgr-adv (make-staging-group-manager))
  (define front-bio-8
    (for/list ([i (in-range 8)])
      (mk-u (+ 240 i) 'marine (+ 105.0 (* 0.4 i)) 105.0 #:hp 45.0)))
  (define tanks-3
    (for/list ([i (in-range 3)])
      (mk-u (+ 250 i) 'siege-tank (+ 35.0 (* 0.8 i)) 32.5 #:hp 175.0)))
  (define r-adv-1
    (step-staging-groups! mgr-adv #:frame 8000 #:live-obs? #t
                          #:ally-units (append t-scv front-bio-8 tanks-3)
                          #:combat-units (append front-bio-8 tanks-3)
                          #:ally-buildings t-bldgs #:enemy-units far-e
                          #:base-x 32.5 #:base-y 32.5 #:nat-x 62.5 #:nat-y 32.5
                          #:enemy-anchor-x 167.5 #:enemy-anchor-y 167.5
                          #:combat-suppress-attack? #t))
  ;; Even if staged on frame 1 (far from anchor), once Tanks reach anchor they dispatch cleanly (not pinned)!
  (define adv-pt (hash-ref (staging-step-result-anchors r-adv-1) 'main-reinforce (cons 68.0 36.0)))
  (define tanks-at-pt
    (for/list ([i (in-range 3)])
      (mk-u (+ 250 i) 'siege-tank (+ (car adv-pt) (* 0.5 i)) (cdr adv-pt) #:hp 175.0)))
  (define r-adv-2
    (step-staging-groups! mgr-adv #:frame 8180 #:live-obs? #t
                          #:ally-units (append t-scv front-bio-8 tanks-at-pt)
                          #:combat-units (append front-bio-8 tanks-at-pt)
                          #:ally-buildings t-bldgs #:enemy-units far-e
                          #:base-x 32.5 #:base-y 32.5 #:nat-x 62.5 #:nat-y 32.5
                          #:enemy-anchor-x 167.5 #:enemy-anchor-y 167.5
                          #:combat-suppress-attack? #t))
  (check-test "T2b: Siege Tanks are not pinned behind an already-advancing >= 6-unit Bio frontline"
              (and (or (memq 'main-reinforce (staging-step-result-dispatched-groups r-adv-1))
                       (memq 'main-reinforce (staging-step-result-dispatched-groups r-adv-2)))
                   (not (memq 'main-reinforce (staging-step-result-staging-groups r-adv-2))))
              (format "disp1=~a stg1=~a disp2=~a stg2=~a"
                      (staging-step-result-dispatched-groups r-adv-1)
                      (staging-step-result-staging-groups r-adv-1)
                      (staging-step-result-dispatched-groups r-adv-2)
                      (staging-step-result-staging-groups r-adv-2)))

  ;; T2c: 2-base Protoss defenders facing a Natural poke (11t from Natural Nexus) stage at
  ;;      Natural choke rather than falling back behind the 1-tile Main ramp door!
  (define p-ths
    (list (mk-u 260 'nexus 32.5 140.0 #:hp 1000.0 #:shield 1000.0 #:structure? #t)
          (mk-u 261 'nexus 53.0 134.0 #:hp 1000.0 #:shield 1000.0 #:structure? #t)))
  (define nat-poke
    (list (mk-u 295 'stalker 63.0 130.0 #:hp 80.0 #:shield 80.0)
          (mk-u 296 'stalker 63.5 131.0 #:hp 80.0 #:shield 80.0)))
  (define p-stg-pt
    (pick-safe-staging-point
     #:domain 'ground-front
     #:ally-townhalls p-ths #:ally-buildings p-ths
     #:enemy-units nat-poke
     #:enemy-anchor-x 150.0 #:enemy-anchor-y 32.0
     #:base-x 32.5 #:base-y 140.0 #:nat-x 53.0 #:nat-y 134.0
     #:prefer-natural-choke? #t))
  (define d-to-nat (dist2d (car p-stg-pt) (cdr p-stg-pt) 53.0 134.0))
  (define d-to-main (dist2d (car p-stg-pt) (cdr p-stg-pt) 32.5 140.0))
  (check-test "T2c: 2-base Protoss under Natural poke stages at Natural choke, not behind Main ramp"
              (< d-to-nat d-to-main)
              (format "stg=~a d-nat=~a d-main=~a" p-stg-pt d-to-nat d-to-main)))

;; -----------------------------------------------------------------------------
;; T3: Raising Wall Depot Forward-Attack Guard
;; -----------------------------------------------------------------------------
(let ()
  (define (run-depot-ucm marines bldgs enemies #:use-fp? [use-fp? #t])
    (define acts '())
    (define obs (hasheq 'race 'Terran 'frame 1200 'map-width 180.0 'map-height 180.0
                        'ally-units marines 'ally-buildings bldgs 'enemy-units enemies
                        'base-x 32.0 'base-y 32.0 'nat-x 56.0 'nat-y 32.0))
    (define fp (and use-fp? (build-frame-perception 1200 marines bldgs enemies '() #:race 'Terran)))
    (run-unit-combat-micro!
     (make-combat-micro-ctx
      #:obs obs #:fp fp #:frame 1200 #:live-obs? #t #:live-upgrades-tracked? #t
      #:base-x 32.0 #:base-y 32.0 #:nat-x 56.0 #:nat-y 32.0
      #:ally-units marines #:combat-units marines #:ally-bldgs bldgs
      #:enemy-units enemies #:engagement-enemies enemies
      #:local-val-ratio 1.5
      #:emit! (lambda (a) (set! acts (cons a acts)))
      #:emit-preserved! (lambda (a) (set! acts (cons a acts)))))
    (reverse acts))

  (define dep-low (mk-u 300 'supply-depot-lowered 44.0 32.0 #:hp 400.0 #:structure? #t))
  (define dep-up  (mk-u 300 'supply-depot 44.0 32.0 #:hp 400.0 #:structure? #t))
  (define cc-main (mk-u 301 'command-center 32.0 32.0 #:hp 1500.0 #:structure? #t))
  ;; Marine 310 overlaps 2x2 lowered Depot [43..45] (x=42.8, |42.8-44.0|=1.2 <= 1.45 -> step back home!);
  ;; Marines 311..314 are 3.8t behind Depot (d_ling = 12.7t > 5.0t -> hold-position, zero forward attack!)
  (define wall-marines
    (list (mk-u 310 'marine 42.8 32.0 #:hp 45.0)
          (mk-u 311 'marine 40.2 31.5 #:hp 45.0)
          (mk-u 312 'marine 40.2 32.0 #:hp 45.0)
          (mk-u 313 'marine 40.2 32.5 #:hp 45.0)
          (mk-u 314 'marine 40.0 32.0 #:hp 45.0)))
  (define rush-lings
    (for/list ([i (in-range 6)])
      (mk-u (+ 350 i) 'zergling 52.9 (+ 31.0 (* 0.4 i)) #:hp 35.0)))

  ;; T3a: Lowered wall Depot + Speedlings at 8.9t -> Marine 310 steps back (< 42.2), Marines 311..314 hold-position!
  (define a-low-fp (run-depot-ucm wall-marines (list cc-main dep-low) rush-lings #:use-fp? #t))
  (define a-low-no (run-depot-ucm wall-marines (list cc-main dep-low) rush-lings #:use-fp? #f))
  (define act-310 (findf (lambda (a) (and (pair? a) (= (cadr a) 310))) a-low-fp))
  (define hold-cnt
    (count (lambda (a) (and (pair? a) (eq? (car a) 'hold-position) (<= 311 (cadr a) 314))) a-low-fp))
  (define fwd-atk-cnt
    (count (lambda (a) (and (pair? a) (memq (car a) '(attack-pos attack-unit attack-move)))) a-low-fp))
  (check-test "T3a: Lowered wall Depot vs rushing Lings steps blocking Marine back & holds wall defenders (fp/#f parity)"
              (and act-310 (eq? (car act-310) 'move) (< (caddr act-310) 42.0)
                   (= hold-cnt 4)
                   (= fwd-atk-cnt 0)
                   (equal? a-low-fp a-low-no))
              (format "act310=~a holds=~a atks=~a parity=~a"
                      act-310 hold-cnt fwd-atk-cnt (equal? a-low-fp a-low-no)))

  ;; T3b: Negative guards:
  ;;   (1) Once Depot is RAISED (`supply-depot`), Marines attack normally (0 holds)!
  ;;   (2) When enemies are far (> 12t away, e.g. 20t), Marines march out over lowered Depot (0 holds)!
  ;;   (3) Lone enemy scout Drone at 8t does NOT trigger raising wall Depot hold!
  (define a-raised (run-depot-ucm wall-marines (list cc-main dep-up) rush-lings #:use-fp? #t))
  (define raised-holds (count (lambda (a) (and (pair? a) (eq? (car a) 'hold-position))) a-raised))
  (define far-lings (list (mk-u 360 'zergling 66.0 32.0 #:hp 35.0)))
  (define a-far (run-depot-ucm wall-marines (list cc-main dep-low) far-lings #:use-fp? #t))
  (define far-holds (count (lambda (a) (and (pair? a) (eq? (car a) 'hold-position))) a-far))
  (define scout-drone (list (mk-u 361 'drone 52.0 32.0 #:hp 40.0)))
  (define a-drone (run-depot-ucm wall-marines (list cc-main dep-low) scout-drone #:use-fp? #t))
  (define drone-holds (count (lambda (a) (and (pair? a) (eq? (car a) 'hold-position))) a-drone))
  (check-test "T3b: Raised Depot, far enemies (>12t), and lone scout Drone emit 0 wall-raise holds"
              (and (= raised-holds 0) (= far-holds 0) (= drone-holds 0))
              (format "raised-holds=~a far-holds=~a drone-holds=~a"
                      raised-holds far-holds drone-holds)))

(printf "\nl94c-tactics-fixes-tests: ~a passed, ~a failed\n" pass-cnt fail-cnt)
(when (> fail-cnt 0)
  (exit 1))
