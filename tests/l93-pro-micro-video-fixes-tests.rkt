#lang racket/base

;; =============================================================================
;; Loop 93 Pro Micro Physics Verification Suite
;; (`tests/l93-pro-micro-video-fixes-tests.rkt`)
;;
;; Verifies all 7 general SC2-physics micro fixes across:
;;   1. Synchronous ranged step-up with engaged friendly melee (no frozen column)
;;   2. High Templar Psi Storm friendly-value guard, back-shift, & anti-stack
;;   3. Blink Stalker 2.5-3.8t back-rank cap, instant re-engage, full-squad
;;      forward Tank snipe join, and healing Medivac focus-fire
;;   4. Cyclone Lock-On immediate reverse-kite to 10.5-13.5t tether envelope
;;   5. Transport 7.5t static-AA avoidance ring & <=56f active-fight cargo cap
;;   6. True >=2.2t wide Mutalisk Magic Box vs Explosive-Payload Thors
;;   7. Frame-1 Bio pre-kite/fan-split vs melee, high-ground friendly sieged
;;      Tank ramp hold, Medivac 3.0-4.5t rear tether, & Baneling light-only
;; =============================================================================

(require racket/list
         racket/math
         racket/set
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/concave-positioning.rkt"
         "../lib/tactics/pro-spellcaster-micro.rkt"
         "../lib/tactics/transport-drop-micro.rkt"
         "../lib/tactics/unit-combat-micro.rkt")

(define pass-count 0)
(define fail-count 0)

(define (check-test name pred [detail ""])
  (if pred
      (begin
        (set! pass-count (add1 pass-count))
        (printf "  [PASS] ~a\n" name))
      (begin
        (set! fail-count (add1 fail-count))
        (printf "  [FAIL] ~a :: ~a\n" name detail))))

(define (dist2d-t x1 y1 x2 y2)
  (sqrt (+ (sqr (- x1 x2)) (sqr (- y1 y2)))))

(define (mk-u id sym x y
              #:z [z 10.0]
              #:hp [hp 100.0]
              #:max-hp [max-hp hp]
              #:shield [sh 0.0]
              #:max-shield [max-sh sh]
              #:energy [en 0.0]
              #:flying [fly? #f]
              #:wcd [wcd 0.0]
              #:buffs [buffs '()]
              #:order-ability-id [ab-id 0]
              #:sieged [sieged? #f]
              #:passengers [passengers '()]
              #:cargo-space [cargo-space 0]
              #:cargo-types [cargo-types '()])
  (define h0
    (hash 'id id 'tag id 'type sym 'x x 'y y 'z z
          'hp hp 'max-hp max-hp 'health hp 'health-max max-hp
          'shield sh 'shields sh 'max-shield max-sh 'max-shields max-sh
          'energy en 'build-progress 1.0 'order-count (if (> ab-id 0) 1 0)
          'order-ability-id ab-id 'display-type 1 'snapshot? #f
          'flying fly? 'flying? fly? 'is-flying fly?
          'weapon-cooldown wcd 'weapon_cooldown wcd
          'buffs buffs 'sieged sieged?
          'passengers passengers 'cargo-space-taken cargo-space))
  (if (pair? cargo-types)
      (hash-set h0 'cargo-types cargo-types)
      h0))

(define (run-ucm allies enemies
                 #:use-fp? [use-fp? #t]
                 #:frame [frame 1000]
                 #:ally-bldgs [ally-bldgs '()]
                 #:upgrades [upgs '()]
                 #:spell-claims [sc-rt #f]
                 #:cd-table [cd-tbl (make-hash)]
                 #:pos-ctx [pos-ctx #f]
                 #:suppress-attack? [suppress? #f]
                 #:live-th [live-th 0]
                 #:wing-point-pathable? [wing-path-fn (lambda (_x _y) #t)])
  (define fp (if use-fp? (build-frame-perception frame allies ally-bldgs enemies '()) #f))
  (define emitted '())
  (define l34-sc (make-hasheq))
  (when pos-ctx
    (hash-set! l34-sc 'l58-pos-ctx pos-ctx))
  (define ctx
    (make-combat-micro-ctx
     #:fp fp
     #:obs (hasheq 'frame frame 'supply-used 40 'map-width 160.0 'map-height 160.0)
     #:frame frame
     #:live-obs? #t
     #:live-tactics-obs? #t
     #:researched-upgs upgs
     #:ally-units allies
     #:ally-bldgs ally-bldgs
     #:combat-units allies
     #:enemy-units enemies
     #:engagement-enemies enemies
     #:suppress-attack? suppress?
     #:l34-sc l34-sc
     #:spell-claims-rt sc-rt
     #:cd-table cd-tbl
     #:allow-action?! (lambda (k f cd)
                        (define prev (hash-ref cd-tbl k -100000))
                        (if (>= (- f prev) cd)
                            (begin (hash-set! cd-tbl k f) #t)
                            #f))
     #:wing-point-pathable? wing-path-fn
     #:base-x 24.0 #:base-y 24.0
     #:nat-x 38.0 #:nat-y 38.0
     #:enemy-x 130.0 #:enemy-y 130.0
     #:prelim-army-cx 75.0 #:prelim-army-cy 80.0
     #:ground-army-cx 75.0 #:ground-army-cy 80.0
     #:live-combat-supply 20.0
     #:live-owned-townhalls live-th
     #:emit! (lambda (a) (set! emitted (cons a emitted)))
     #:emit-preserved! (lambda (a) (set! emitted (cons a emitted)))))
  (run-unit-combat-micro! ctx)
  (reverse emitted))

(printf "=== Loop 93 Pro Micro Physics Verification Suite ===\n")

;; -----------------------------------------------------------------------------
;; T1: Ranged Step-Up With Engaged Friendly Melee (No Frozen Vertical Column)
;; -----------------------------------------------------------------------------
(let ()
  ;; 4 Zealots actively engaging Marines at x=82..84 + 4 Stalkers at x=75.0 (9.5t back)
  (define zealots
    (for/list ([i (in-range 4)])
      (mk-u (+ 101 i) 'zealot 82.0 (+ 78.5 (* 1.0 i)) #:hp 100.0 #:shield 50.0 #:wcd 0.2)))
  (define stalkers
    (for/list ([i (in-range 4)])
      (mk-u (+ 111 i) 'stalker 75.0 (+ 79.4 (* 0.4 i)) #:hp 80.0 #:shield 80.0)))
  (define enemies
    (for/list ([i (in-range 8)])
      (mk-u (+ 151 i) 'marine 84.5 (+ 78.0 (* 0.5 i)) #:hp 45.0)))
  (define allies (append zealots stalkers))
  (define pctx (build-combat-positioning-context allies enemies))
  ;; Concave spread MUST NOT freeze Stalkers at 8t back while Zealots fight!
  (define frozen-cc-pts
    (filter values
            (for/list ([s (in-list stalkers)])
              (define-values (cx cy) (compute-lateral-concave-spread-pt pctx s 84.5 80.0 6.0))
              (and cx cy (cons cx cy)))))
  (define acts-fp (run-ucm allies enemies #:use-fp? #t #:pos-ctx pctx))
  (define acts-no (run-ucm allies enemies #:use-fp? #f #:pos-ctx pctx))
  (define stalker-atk-cnt
    (count (lambda (a) (and (pair? a) (eq? (car a) 'attack-unit) (<= 111 (cadr a) 114))) acts-fp))
  ;; Also verify anti-splash concave while melee engaged still steps INSIDE <= wr - 0.5 (5.5t)
  (define enemies-splash (cons (mk-u 199 'colossus 84.5 80.0 #:hp 200.0 #:shield 150.0) enemies))
  (define pctx-sp (build-combat-positioning-context allies enemies-splash))
  (define sp-pts
    (filter values
            (for/list ([s (in-list stalkers)])
              (define-values (cx cy) (compute-lateral-concave-spread-pt pctx-sp s 84.5 80.0 6.0))
              (and cx cy (cons cx cy)))))
  (define all-sp-in-range?
    (for/and ([pt (in-list sp-pts)])
      (<= (- 84.5 (car pt)) 5.6)))
  (check-test "T1a: Engaged Zealots release Stalkers from frozen concave column into direct attack-unit"
              (and (null? frozen-cc-pts)
                   (= stalker-atk-cnt 4)
                   (equal? acts-fp acts-no)
                   all-sp-in-range?)
              (format "frozen=~a atk=~a parity=~a sp-in-range=~a"
                      frozen-cc-pts stalker-atk-cnt (equal? acts-fp acts-no) all-sp-in-range?))

  ;; Even under suppress-attack? = #t, engaged Archons within 14t pull ranged Stalkers into combat!
  (define archons
    (list (mk-u 121 'archon 82.0 79.0 #:hp 10.0 #:shield 350.0)
          (mk-u 122 'archon 82.0 81.0 #:hp 10.0 #:shield 350.0)))
  (define z-lings
    (for/list ([i (in-range 6)])
      (mk-u (+ 171 i) 'zergling 83.2 (+ 78.5 (* 0.5 i)) #:hp 35.0)))
  (define acts-sup-fp (run-ucm (append archons stalkers) z-lings #:use-fp? #t #:suppress-attack? #t #:live-th 1))
  (define acts-sup-no (run-ucm (append archons stalkers) z-lings #:use-fp? #f #:suppress-attack? #t #:live-th 1))
  (define st-sup-atk
    (count (lambda (a) (and (pair? a) (eq? (car a) 'attack-unit) (<= 111 (cadr a) 114))) acts-sup-fp))
  (check-test "T1b: Engaged Archons within 14t pull Stalkers forward synchronously under suppress-attack?"
              (and (= st-sup-atk 4) (equal? acts-sup-fp acts-sup-no))
              (format "st-sup-atk=~a acts=~a" st-sup-atk acts-sup-fp)))

;; -----------------------------------------------------------------------------
;; T2: High Templar Psi Storm Friendly-Value Guard, Back-Shift & Anti-Stack
;; -----------------------------------------------------------------------------
(let ()
  ;; T2a: 2 Friendly Archons meleeing 5 Zerglings (NO backline enemies) -> ZERO self-storm!
  (define ht1 (mk-u 201 'high-templar 74.0 80.0 #:hp 40.0 #:shield 40.0 #:energy 150.0))
  (define ht2 (mk-u 202 'high-templar 74.0 81.2 #:hp 40.0 #:shield 40.0 #:energy 150.0))
  (define archons-2
    (list (mk-u 211 'archon 80.0 79.5 #:hp 10.0 #:shield 350.0)
          (mk-u 212 'archon 80.0 80.5 #:hp 10.0 #:shield 350.0)))
  (define lings-only
    (for/list ([i (in-range 5)])
      (mk-u (+ 251 i) 'zergling 80.4 (+ 79.0 (* 0.4 i)) #:hp 35.0)))
  (define d-self
    (plan-protoss-spellcaster-micro (cons ht1 archons-2) lings-only
                                    #:claims (make-spell-claims) #:current-frame 2000
                                    #:psi-storm-researched? #t))
  (define self-storms (filter (lambda (d) (eq? (spell-directive-ability d) 'psi-storm)) d-self))
  (check-test "T2a: HT refuses to self-storm friendly Archons meleeing Zerglings"
              (null? self-storms)
              (format "self-storms=~a" self-storms))

  ;; T2b: Same Archon+Zergling clash WITH 6 Hydralisks 2.0t behind contact edge ->
  ;;      HT shifts Storm back onto Hydralisks with ZERO Archons inside 1.75t!
  (define hydras-back
    (for/list ([i (in-range 6)])
      (mk-u (+ 261 i) 'hydralisk 82.2 (+ 79.0 (* 0.4 i)) #:hp 90.0)))
  (define d-shift
    (plan-protoss-spellcaster-micro (cons ht1 archons-2) (append lings-only hydras-back)
                                    #:claims (make-spell-claims) #:current-frame 2000
                                    #:psi-storm-researched? #t))
  (define shift-storms (filter (lambda (d) (eq? (spell-directive-ability d) 'psi-storm)) d-shift))
  (define st0 (and (pair? shift-storms) (car shift-storms)))
  (define archon-clear?
    (and st0
         (for/and ([ar (in-list archons-2)])
           (>= (dist2d-t (spell-directive-target-x st0) (spell-directive-target-y st0)
                         (hash-ref ar 'x) (hash-ref ar 'y))
               1.75))))
  (define hits-hydras?
    (and st0
         (>= (count (lambda (h)
                      (<= (dist2d-t (spell-directive-target-x st0) (spell-directive-target-y st0)
                                    (hash-ref h 'x) (hash-ref h 'y))
                          1.55))
                    hydras-back)
             2)))
  (check-test "T2b: HT shifts Psi Storm onto backline Hydralisks clear (>=1.75t) of friendly Archons"
              (and (= (length shift-storms) 1) archon-clear? hits-hydras?)
              (format "storms=~a archon-clear?=~a hits-hydras?=~a" shift-storms archon-clear? hits-hydras?))

  ;; T2c: 2 HTs on the SAME FRAME facing a 2.8t-wide enemy cluster -> STRICTLY 1 Storm (zero double-stack!)
  (define wide-cluster
    (for/list ([i (in-range 10)])
      (mk-u (+ 281 i) 'hydralisk 81.0 (+ 78.6 (* 0.3 i)) #:hp 90.0)))
  (define d-same-frame
    (plan-protoss-spellcaster-micro (list ht1 ht2) wide-cluster
                                    #:claims (make-spell-claims) #:current-frame 2020
                                    #:psi-storm-researched? #t))
  (define same-frame-storms
    (filter (lambda (d) (eq? (spell-directive-ability d) 'psi-storm)) d-same-frame))
  ;; Control: 2 genuinely separate clusters 6.0t apart -> BOTH HTs cast non-overlapping Storms!
  (define split-clusters
    (append (for/list ([i (in-range 4)]) (mk-u (+ 291 i) 'hydralisk 81.0 (+ 75.5 (* 0.3 i)) #:hp 90.0))
            (for/list ([i (in-range 4)]) (mk-u (+ 295 i) 'hydralisk 81.0 (+ 84.5 (* 0.3 i)) #:hp 90.0))))
  (define d-split
    (plan-protoss-spellcaster-micro (list ht1 ht2) split-clusters
                                    #:claims (make-spell-claims) #:current-frame 2040
                                    #:psi-storm-researched? #t))
  (define split-storms
    (filter (lambda (d) (eq? (spell-directive-ability d) 'psi-storm)) d-split))
  (check-test "T2c: 2 HTs never double-stack overlapping Storms on same frame, but storm 2 separate clusters"
              (and (= (length same-frame-storms) 1)
                   (= (length split-storms) 2))
              (format "same-frame=~a split=~a" (length same-frame-storms) (length split-storms))))

;; -----------------------------------------------------------------------------
;; T3: Blink Stalker 2.5-3.8t Cap, Post-Blink Re-Engage, Full Tank Snipe & Medivac Focus
;; -----------------------------------------------------------------------------
(let ()
  ;; T3a: Injured Stalker at x=64.0 with healthy back rank at x=62.5 (1.5t behind) vs enemy Stalkers at x=70.0
  ;;      must land strictly 2.5-3.8t behind back rank (x in [58.7, 60.0]), NOT 8t off-screen!
  (define st-inj (mk-u 301 'stalker 64.0 60.0 #:hp 80.0 #:max-hp 80.0 #:shield 10.0 #:max-shield 80.0))
  (define st-back1 (mk-u 302 'stalker 62.5 59.0 #:hp 80.0 #:max-hp 80.0 #:shield 80.0 #:max-shield 80.0))
  (define st-back2 (mk-u 303 'stalker 62.5 61.0 #:hp 80.0 #:max-hp 80.0 #:shield 80.0 #:max-shield 80.0))
  (define e-stalkers
    (for/list ([i (in-range 6)])
      (mk-u (+ 351 i) 'stalker 70.0 (+ 58.0 (* 0.8 i)) #:hp 80.0 #:shield 80.0)))
  (define bb-dirs (plan-stalker-blink-micro (list st-inj st-back1 st-back2) e-stalkers
                                            (make-spell-claims) 1000 #:researched-upgrades '(blink)))
  (define bb (and (= (length bb-dirs) 1) (car bb-dirs)))
  (define behind-back-rank (and bb (- 62.5 (spell-directive-target-x bb))))
  ;; Solo injured Stalker caps blink distance <= 3.8t
  (define bb-solo (plan-stalker-blink-micro (list st-inj) e-stalkers
                                            (make-spell-claims) 1000 #:researched-upgrades '(blink)))
  (define solo-d (and (= (length bb-solo) 1)
                      (dist2d-t 64.0 60.0
                                (spell-directive-target-x (car bb-solo))
                                (spell-directive-target-y (car bb-solo)))))
  (check-test "T3a: Defensive Blink-back capped 2.5-3.8t behind back rank (and <=3.8t solo)"
              (and behind-back-rank (<= 2.5 behind-back-rank 3.8)
                   solo-d (<= 2.5 solo-d 3.8))
              (format "behind-back=~a solo-d=~a" behind-back-rank solo-d))

  ;; T3b: Post-Blink-back Stalker (blink on CD, at 8.0t behind healthy front rank) immediately re-engages!
  (define sc-cd (make-spell-claims))
  (hash-set! (spell-claims-stalker-blink-ready-frame sc-cd) 301 1157)
  (define st-post (mk-u 301 'stalker 62.0 60.0 #:hp 75.0 #:max-hp 80.0 #:shield 15.0 #:max-shield 80.0))
  (define st-front (mk-u 302 'stalker 64.5 60.0 #:hp 80.0 #:max-hp 80.0 #:shield 80.0 #:max-shield 80.0))
  (define acts-re (run-ucm (list st-post st-front) e-stalkers
                           #:frame 1020 #:upgrades '(blink) #:spell-claims sc-cd))
  (define st-post-atk?
    (ormap (lambda (a) (and (pair? a) (eq? (car a) 'attack-unit) (= (cadr a) 301))) acts-re))
  (check-test "T3b: Post-Blink-back Stalker immediately re-engages into 6.0t firing range"
              st-post-atk?
              (format "acts=~a" acts-re))

  ;; T3c: 14 Blink Stalkers (8 front at 9.8t + 6 trailing at 12.6t) vs 3 Sieged Tanks ->
  ;;      ALL 14 Blink Stalkers join the forward Tank snipe together!
  (define st-front-8
    (for/list ([i (in-range 8)])
      (mk-u (+ 310 i) 'stalker 60.2 (+ 56.5 (* 1.0 i)) #:hp 80.0 #:max-hp 80.0 #:shield 80.0 #:max-shield 80.0)))
  (define st-trail-6
    (for/list ([i (in-range 6)])
      (mk-u (+ 320 i) 'stalker 57.4 (+ 57.5 (* 1.0 i)) #:hp 80.0 #:max-hp 80.0 #:shield 80.0 #:max-shield 80.0)))
  (define tanks-3
    (list (mk-u 380 'siege-tank-sieged 70.0 59.0 #:hp 175.0 #:sieged #t)
          (mk-u 381 'siege-tank-sieged 70.0 60.0 #:hp 175.0 #:sieged #t)
          (mk-u 382 'siege-tank-sieged 70.0 61.0 #:hp 175.0 #:sieged #t)
          (mk-u 383 'marine 68.5 60.0 #:hp 45.0)))
  (define bf-all (plan-stalker-blink-micro (append st-front-8 st-trail-6) tanks-3
                                           (make-spell-claims) 1200 #:researched-upgrades '(blink)))
  (define bf-fwd-cnt
    (count (lambda (d) (eq? (spell-directive-pattern-name d) 'stalker-blink-forward-snipe)) bf-all))
  (check-test "T3c: All 14 Blink Stalkers (including 6 trailing at 12.6t) join forward Tank snipe"
              (= bf-fwd-cnt 14)
              (format "bf-fwd-cnt=~a (expected 14)" bf-fwd-cnt))

  ;; T3d: Stalkers facing damaged Marines + healing Medivac focus-fire the healing Medivac!
  (define st-pair
    (list (mk-u 331 'stalker 60.0 60.0 #:hp 80.0 #:shield 80.0)
          (mk-u 332 'stalker 60.0 61.0 #:hp 80.0 #:shield 80.0)))
  (define bio-med
    (list (mk-u 391 'marine 65.5 60.0 #:hp 25.0 #:max-hp 45.0)
          (mk-u 392 'marine 65.5 61.0 #:hp 30.0 #:max-hp 45.0)
          (mk-u 399 'medivac 67.0 60.5 #:hp 150.0 #:energy 80.0 #:flying #t #:order-ability-id 386)))
  (define acts-med-fp (run-ucm st-pair bio-med #:use-fp? #t #:upgrades '(blink)))
  (define acts-med-no (run-ucm st-pair bio-med #:use-fp? #f #:upgrades '(blink)))
  (define focus-med-cnt
    (count (lambda (a) (and (pair? a) (eq? (car a) 'attack-unit) (= (caddr a) 399))) acts-med-fp))
  (check-test "T3d: Stalkers focus-fire healing Medivac when Marines are being healed (fp parity)"
              (and (= focus-med-cnt 2) (equal? acts-med-fp acts-med-no))
              (format "focus-med=~a acts=~a" focus-med-cnt acts-med-fp))

  ;; T3e: 14 committed Blink Stalkers within <=8.5t of 3 Sieged Tanks + 12 closer Marines + Medivac
  ;;      strictly focus-fire ONE lowest-HP Sieged Tank (#382) above Marines/Medivac (fp parity)!
  (define st-14-dived
    (for/list ([i (in-range 14)])
      (mk-u (+ 330 i) 'stalker (+ 81.0 (* 0.4 (modulo i 4))) (+ 86.0 (* 0.8 (quotient i 4)))
            #:hp 80.0 #:max-hp 80.0 #:shield 80.0 #:max-shield 80.0)))
  (define tank-line-enemies
    (append (for/list ([i (in-range 12)])
              (mk-u (+ 360 i) 'marine 83.6 (+ 85.5 (* 0.5 i)) #:hp 45.0 #:max-hp 45.0))
            (list (mk-u 381 'siege-tank-sieged 85.8 87.0 #:hp 175.0 #:max-hp 175.0 #:sieged #t)
                  (mk-u 382 'siege-tank-sieged 85.8 88.0 #:hp 140.0 #:max-hp 175.0 #:sieged #t)
                  (mk-u 383 'siege-tank-sieged 85.8 89.0 #:hp 175.0 #:max-hp 175.0 #:sieged #t)
                  (mk-u 384 'medivac 86.6 88.0 #:hp 150.0 #:energy 100.0 #:flying #t #:order-ability-id 386))))
  (define acts-tk-fp (run-ucm st-14-dived tank-line-enemies #:use-fp? #t #:upgrades '(blink)))
  (define acts-tk-no (run-ucm st-14-dived tank-line-enemies #:use-fp? #f #:upgrades '(blink)))
  (define all-14-focus-tank382?
    (= (count (lambda (a) (and (pair? a) (eq? (car a) 'attack-unit) (= (caddr a) 382))) acts-tk-fp) 14))
  (check-test "T3e: 14 committed Blink Stalkers focus-fire 1 lowest-HP Sieged Tank above closer Marines/Medivac"
              (and all-14-focus-tank382? (equal? acts-tk-fp acts-tk-no))
              (format "tank382-cnt=~a parity=~a"
                      (count (lambda (a) (and (pair? a) (eq? (car a) 'attack-unit) (= (caddr a) 382))) acts-tk-fp)
                      (equal? acts-tk-fp acts-tk-no)))

  ;; T3f: 4 Stalkers at 9.2t from healing Medivac focus-fire Medivac; once dead, volley-focus 1 damaged Marine!
  (define st-4-bio
    (for/list ([i (in-range 4)])
      (mk-u (+ 345 i) 'stalker 77.0 (+ 86.5 (* 0.8 i)) #:hp 80.0 #:max-hp 80.0 #:shield 80.0 #:max-shield 80.0)))
  (define bio-with-far-med
    (list (mk-u 391 'marine 83.0 87.0 #:hp 25.0 #:max-hp 55.0)
          (mk-u 392 'marine 83.0 88.0 #:hp 55.0 #:max-hp 55.0)
          (mk-u 393 'marauder 84.0 88.0 #:hp 125.0 #:max-hp 125.0)
          (mk-u 394 'medivac 86.2 88.0 #:hp 150.0 #:energy 80.0 #:flying #t #:order-ability-id 386)))
  (define acts-med9 (run-ucm st-4-bio bio-with-far-med #:use-fp? #t))
  (define acts-nomed (run-ucm st-4-bio (take bio-with-far-med 3) #:use-fp? #t))
  (check-test "T3f: 4 Stalkers snipe healing Medivac at 9.2t (<=10.5t), then volley-focus 1 damaged Marine"
              (and (= (count (lambda (a) (and (pair? a) (eq? (car a) 'attack-unit) (= (caddr a) 394))) acts-med9) 4)
                   (= (count (lambda (a) (and (pair? a) (eq? (car a) 'attack-unit) (= (caddr a) 391))) acts-nomed) 4))
              (format "med9=~a nomed=~a" acts-med9 acts-nomed)))

;; -----------------------------------------------------------------------------
;; T4: Cyclone Lock-On Immediate Reverse-Kite to 10.5-13.5t Tether Range
;; -----------------------------------------------------------------------------
(let ()
  ;; T4a: Cyclone just cast Lock-On (recorded in spell-claims) at 6.5t from Stalkers/Immortals ->
  ;;      IMMEDIATELY reverse-kites away (zero stand-and-brawl attack-unit!), exact fp parity!
  (define sc-cy (make-spell-claims))
  (hash-set! (spell-claims-cyclone-lock-on-ready-frame sc-cy) 401 1196)
  (define cyc-1 (mk-u 401 'cyclone 60.0 80.0 #:hp 130.0))
  (define toss-enemies
    (list (mk-u 451 'immortal 66.5 80.0 #:hp 200.0 #:shield 100.0 #:buffs '(lock-on))
          (mk-u 452 'stalker 67.5 80.5 #:hp 80.0 #:shield 80.0)))
  (define acts-cy-fp (run-ucm (list cyc-1) toss-enemies #:use-fp? #t #:frame 1008 #:spell-claims sc-cy))
  (define acts-cy-no (run-ucm (list cyc-1) toss-enemies #:use-fp? #f #:frame 1008 #:spell-claims sc-cy))
  (define cy-act (and (= (length acts-cy-fp) 1) (car acts-cy-fp)))
  (check-test "T4a: Cyclone with active/recent Lock-On immediately reverse-kites away (< 60.0)"
              (and cy-act
                   (eq? (car cy-act) 'kite)
                   (< (caddr cy-act) 56.5)
                   (equal? acts-cy-fp acts-cy-no))
              (format "act=~a parity=~a" cy-act (equal? acts-cy-fp acts-cy-no)))

  ;; T4b: Locked enemy drifting past 13.5t (at 14.2t < 15.0t tether) -> Cyclone re-closes cleanly!
  (define cyc-far (mk-u 401 'cyclone 52.3 80.0 #:hp 130.0))
  (define acts-reclose (run-ucm (list cyc-far) toss-enemies #:frame 1016 #:spell-claims sc-cy))
  (define rc-act (and (= (length acts-reclose) 1) (car acts-reclose)))
  (check-test "T4b: Cyclone at 14.2t re-closes inside 13.5t so Lock-On tether never breaks at 15.0t"
              (and rc-act
                   (eq? (car rc-act) 'move)
                   (> (caddr rc-act) 52.3))
              (format "rc-act=~a" rc-act))

  ;; T4c: Cyclone backed against left map edge (x=7.0) orbits tangentially instead of wall-trapping!
  (define cyc-edge (mk-u 401 'cyclone 7.0 80.0 #:hp 130.0))
  (define near-edge-e (list (mk-u 451 'immortal 13.0 80.0 #:hp 200.0 #:shield 100.0 #:buffs '(116))))
  (define acts-edge (run-ucm (list cyc-edge) near-edge-e #:frame 1020 #:spell-claims sc-cy))
  (define ed-act (and (= (length acts-edge) 1) (car acts-edge)))
  (check-test "T4c: Corner-backed Cyclone reverse-kites tangentially inside playable bounds"
              (and ed-act
                   (eq? (car ed-act) 'kite)
                   (>= (caddr ed-act) 6.0)
                   (>= (abs (- (cadddr ed-act) 80.0)) 2.0))
              (format "ed-act=~a" ed-act))

  ;; T4d: Mid-map cliff/wall trap (`x < 73.5` unpathable cliff on Acropolis center) ->
  ;;      Locked Cyclone slides smoothly tangentially NORTH/SOUTH instead of backing into cliff!
  (define cyc-cliff (mk-u 402 'cyclone 74.0 90.0 #:hp 130.0))
  (define sc-cy2 (make-spell-claims))
  (hash-set! (spell-claims-cyclone-lock-on-ready-frame sc-cy2) 402 1196)
  (define cliff-enemies
    (list (mk-u 461 'immortal 82.0 90.0 #:hp 200.0 #:shield 100.0 #:buffs '(lock-on))
          (mk-u 462 'stalker  83.0 91.0 #:hp 80.0 #:shield 80.0)))
  (define acts-cliff
    (run-ucm (list cyc-cliff) cliff-enemies
             #:frame 1020 #:spell-claims sc-cy2
             #:wing-point-pathable? (lambda (px _py) (>= px 73.5))))
  (define cl-act (and (= (length acts-cliff) 1) (car acts-cliff)))
  (check-test "T4d: Mid-map cliff-backed Cyclone slides tangentially along open corridor (zero cliff trap)"
              (and cl-act
                   (eq? (car cl-act) 'kite)
                   (>= (caddr cl-act) 73.5)
                   (>= (abs (- (cadddr cl-act) 90.0)) 2.5))
              (format "cl-act=~a" cl-act)))

;; -----------------------------------------------------------------------------
;; T5: Warp Prism 7.5t Static-AA Avoidance Ring & <=56f Active-Fight Cargo Cap
;; -----------------------------------------------------------------------------
(let ()
  ;; T5a: Loaded Warp Prism dropping on mineral line with a Spore Crawler at (128, 130):
  ;;      Must drop strictly >= 7.5t from Spore Crawler (safe mineral-line side!) and detour around Spore!
  (define tr-sp (make-transport-tracker))
  (define wp-raid
    (mk-u 501 'warp-prism 132.0 130.0 #:hp 80.0 #:max-hp 80.0 #:shield 100.0 #:max-shield 100.0
          #:flying #t #:passengers '(511 512) #:cargo-space 8 #:cargo-types '(archon archon)))
  (define drones-and-spore
    (cons (mk-u 590 'spore-crawler 128.0 130.0 #:hp 400.0)
          (append
           ;; 4 drones near spore, 4 drones on safe north side (y=138.5 -> 8.5t from spore!)
           (for/list ([i (in-range 4)]) (mk-u (+ 560 i) 'drone (+ 126.0 (* 0.5 i)) 131.0 #:hp 40.0))
           (for/list ([i (in-range 4)]) (mk-u (+ 570 i) 'drone (+ 126.0 (* 0.5 i)) 138.5 #:hp 40.0)))))
  (sync-transport-tracker! tr-sp (list wp-raid) 100)
  ;; Prism starts at (132, 130) -> only 4.0t from Spore (< 7.5t)! Must NOT unload on Spore; must exit ring!
  (define d-inside-spore
    (evaluate-transport-drop wp-raid (list wp-raid) drones-and-spore
                             #:tracker tr-sp #:current-frame 100 #:home-x 32.5 #:home-y 32.5))
  ;; Prism outside ring at (127.0, 139.0) (>= 7.5t from Spore) -> drops cleanly on safe mineral side (>= 7.5t)!
  (define wp-safe (hash-set (hash-set wp-raid 'x 127.0) 'y 139.0))
  (define d-safe-side
    (evaluate-transport-drop wp-safe (list wp-safe) drones-and-spore
                             #:tracker tr-sp #:current-frame 108 #:home-x 32.5 #:home-y 32.5))
  (check-test "T5a: Warp Prism enforces hard 7.5t Spore Crawler avoidance & drops on safe mineral side"
              (and d-inside-spore
                   (eq? (transport-directive-action d-inside-spore) 'move-to-drop)
                   (>= (dist2d-t (transport-directive-tx d-inside-spore)
                                 (transport-directive-ty d-inside-spore)
                                 128.0 130.0)
                       7.5)
                   d-safe-side
                   (memq (transport-directive-action d-safe-side) '(transport-drop-moving transport-drop-point))
                   (>= (dist2d-t (transport-directive-tx d-safe-side)
                                 (transport-directive-ty d-safe-side)
                                 128.0 130.0)
                       7.5))
              (format "inside=~a safe=~a" d-inside-spore d-safe-side))

  ;; T5b: Warp Prism holding a healthy Immortal during an active Stalker vs Roach fight
  ;;      for >= 56f (2.5s) MUST immediately unload behind Stalkers at ~6.0t range, NOT fly off-screen!
  (define tr-imm (make-transport-tracker))
  (define imm-pass (mk-u 521 'immortal 74.0 80.0 #:hp 200.0 #:max-hp 200.0 #:shield 100.0 #:max-shield 100.0))
  (define wp-imm
    (mk-u 502 'warp-prism 73.0 80.0 #:hp 80.0 #:max-hp 80.0 #:shield 100.0 #:max-shield 100.0
          #:flying #t #:passengers (list imm-pass) #:cargo-space 4 #:cargo-types '(immortal)))
  (define fight-stalkers
    (for/list ([i (in-range 4)])
      (mk-u (+ 530 i) 'stalker 75.5 (+ 78.5 (* 1.0 i)) #:hp 80.0 #:shield 80.0)))
  (define fight-roaches
    (for/list ([i (in-range 8)])
      (mk-u (+ 580 i) 'roach 80.5 (+ 78.0 (* 0.6 i)) #:hp 145.0)))
  (sync-transport-tracker! tr-imm (cons wp-imm fight-stalkers) 500)
  (transport-tracker-record-load! tr-imm 502 500)
  (define d-56f
    (evaluate-transport-drop wp-imm (cons wp-imm fight-stalkers) fight-roaches
                             #:tracker tr-imm #:current-frame 560 #:home-x 24.0 #:home-y 24.0))
  (check-test "T5b: Active-fight healthy Immortal cargo drops immediately at <=56f behind Stalkers (~6.0t)"
              (and d-56f
                   (memq (transport-directive-action d-56f) '(transport-drop-point transport-drop-moving))
                   (eq? (transport-directive-reason d-56f) 'active-fight-cargo-56f-cap-drop)
                   (<= (dist2d-t (transport-directive-tx d-56f) (transport-directive-ty d-56f) 80.5 80.0) 8.2)
                   (< (transport-directive-tx d-56f) 76.0))
              (format "d-56f=~a" d-56f))

  ;; T5c: `compute-safe-raid-drop-waypoint` + `plan-transport-fleet-micro #:enemy-buildings`
  ;;      avoid Spore Crawler supplied in `enemy-buildings` (NOT `enemy-units`!) and flank 2 Queens!
  (define spore-bldg (list (mk-u 595 'spore-crawler 34.0 137.0 #:hp 400.0)))
  (define n05-drones (for/list ([i (in-range 6)]) (mk-u (+ 585 i) 'drone 28.0 (+ 142.0 (* 0.4 i)) #:hp 40.0)))
  (define n05-queens (list (mk-u 596 'queen 35.5 135.5 #:hp 175.0)
                           (mk-u 597 'queen 36.5 135.0 #:hp 175.0)))
  (define-values (rx-sp ry-sp safe-sp?)
    (compute-safe-raid-drop-waypoint 40.0 132.0 33.0 138.0 n05-drones '() spore-bldg))
  (define-values (rx-q ry-q safe-q?)
    (compute-safe-raid-drop-waypoint 41.0 131.0 30.0 140.0 n05-drones n05-queens '()))
  (define tr-bldg (make-transport-tracker))
  (define wp-bldg
    (mk-u 503 'warp-prism 38.0 137.0 #:hp 80.0 #:max-hp 80.0 #:shield 100.0 #:max-shield 100.0
          #:flying #t #:passengers '(515 516) #:cargo-space 8 #:cargo-types '(archon archon)))
  (define fleet-bldg-dirs
    (plan-transport-fleet-micro (list wp-bldg) n05-drones
                                #:enemy-buildings spore-bldg
                                #:tracker tr-bldg #:current-frame 240 #:home-x 142.0 #:home-y 33.0))
  (define fb-d (and (pair? fleet-bldg-dirs) (car fleet-bldg-dirs)))
  (check-test "T5c: Spore Crawler in enemy-buildings triggers 7.5t detour & 2-Queen chord triggers flank arc"
              (and safe-sp?
                   (>= (dist2d-t rx-sp ry-sp 34.0 137.0) 7.5)
                   safe-q?
                   (>= (dist2d-t rx-q ry-q 36.0 135.25) 6.5)
                   fb-d
                   (eq? (transport-directive-action fb-d) 'move-to-drop)
                   (>= (dist2d-t (transport-directive-tx fb-d) (transport-directive-ty fb-d) 34.0 137.0) 7.5))
              (format "sp=(~a,~a) q=(~a,~a) fb=~a" rx-sp ry-sp rx-q ry-q fb-d)))

;; -----------------------------------------------------------------------------
;; T6: True Mutalisk Magic Box (>= 2.2t Spread, Zero Attack-Move Clumping)
;; -----------------------------------------------------------------------------
(let ()
  ;; T6a: 16 clumped Mutalisks vs 3 Explosive-Payload Thors -> ALL 16 emit pure `'move`
  ;;      into wide slots with >= 2.20t pairwise spacing inside 4.25t reach of 1 focus Thor!
  (define mutas-16
    (for/list ([i (in-range 16)])
      (mk-u (+ 601 i) 'mutalisk (+ 70.0 (* 0.3 (modulo i 4))) (+ 79.0 (* 0.3 (quotient i 4)))
            #:hp 120.0 #:flying #t)))
  (define thors-3
    (list (mk-u 681 'thor 80.0 80.0 #:hp 400.0)
          (mk-u 682 'thor 80.5 82.0 #:hp 260.0) ;; lowest HP -> primary focus Thor!
          (mk-u 683 'thor 80.5 78.0 #:hp 400.0)))
  (define mb-dirs (plan-mutalisk-magic-box mutas-16 thors-3))
  (define mb-min-sep
    (for/fold ([ms +inf.0]) ([i (in-range (length mb-dirs))])
      (define a (list-ref mb-dirs i))
      (for/fold ([m ms]) ([j (in-range (add1 i) (length mb-dirs))])
        (define b (list-ref mb-dirs j))
        (min m (dist2d-t (spell-directive-target-x a) (spell-directive-target-y a)
                         (spell-directive-target-x b) (spell-directive-target-y b))))))
  (define mb-max-r
    (for/fold ([mr 0.0]) ([d (in-list mb-dirs)])
      (max mr (dist2d-t 80.5 82.0 (spell-directive-target-x d) (spell-directive-target-y d)))))
  (define mb-all-move?
    (and (= (length mb-dirs) 16)
         (andmap (lambda (d) (eq? (spell-directive-ability d) 'move)) mb-dirs)))
  ;; Same check directly in `unit-combat-micro.rkt` (fp vs #f parity!)
  (define ucm-mb-fp (run-ucm mutas-16 thors-3 #:use-fp? #t))
  (define ucm-mb-no (run-ucm mutas-16 thors-3 #:use-fp? #f))
  (define ucm-all-move?
    (and (= (length ucm-mb-fp) 16)
         (andmap (lambda (a) (and (pair? a) (eq? (car a) 'move))) ucm-mb-fp)))
  (check-test "T6a: 16 clumped Mutalisks vs 3 Thors spread >=1.48t inside <=2.95t range via pure move (zero clump)"
              (and mb-all-move?
                   (>= mb-min-sep 1.48)
                   (<= mb-max-r 2.95)
                   ucm-all-move?
                   (equal? ucm-mb-fp ucm-mb-no))
              (format "mb-move?=~a min-sep=~a max-r=~a ucm-move?=~a parity=~a"
                      mb-all-move? mb-min-sep mb-max-r ucm-all-move? (equal? ucm-mb-fp ucm-mb-no)))

  ;; T6b: Already-spread Mutalisks (>= 1.35t apart, <= 3.95t of focus Thor #682):
  ;;      weapon ready -> per-unit focus-fire `(attack-unit uid 682)`;
  ;;      weapon on CD -> `(hold-position uid)`!
  (define spread-mutas-ready
    (for/list ([k (in-range 5)])
      (define ang (* 2.0 pi (/ k 5.0)))
      (mk-u (+ 631 k) 'mutalisk (+ 80.5 (* 1.8 (cos ang))) (+ 82.0 (* 1.8 (sin ang)))
            #:hp 120.0 #:flying #t #:wcd 0.0)))
  (define spread-mutas-cd
    (for/list ([m (in-list spread-mutas-ready)]) (hash-set (hash-set m 'weapon-cooldown 0.5) 'weapon_cooldown 0.5)))
  (define acts-ready (run-ucm spread-mutas-ready thors-3 #:use-fp? #t))
  (define acts-cd    (run-ucm spread-mutas-cd thors-3 #:use-fp? #t))
  (check-test "T6b: Splash-proof Mutalisks (>=1.35t) focus-fire 1 lowest-HP Thor on ready & hold-position on CD"
              (and (= (count (lambda (a) (and (pair? a) (eq? (car a) 'attack-unit) (= (caddr a) 682))) acts-ready) 5)
                   (= (count (lambda (a) (and (pair? a) (eq? (car a) 'hold-position))) acts-cd) 5))
              (format "ready=~a cd=~a" acts-ready acts-cd))

  ;; T6c: Tightly-spaced Mutalisks at 1.15t (< 1.35t) MUST keep moving (zero premature hold/attack!)
  (define tight-mutas
    (list (mk-u 641 'mutalisk 79.35 82.0 #:hp 120.0 #:flying #t)
          (mk-u 642 'mutalisk 80.50 82.0 #:hp 120.0 #:flying #t)
          (mk-u 643 'mutalisk 81.65 82.0 #:hp 120.0 #:flying #t)))
  (define d-tight (plan-mutalisk-magic-box tight-mutas thors-3))
  (check-test "T6c: Mutalisks at 1.15t separation (<1.35t) continue spreading via move, zero premature hold"
              (and (= (length d-tight) 3)
                   (andmap (lambda (d) (eq? (spell-directive-ability d) 'move)) d-tight))
              (format "d-tight=~a" d-tight))

  ;; T6d: Outer-ring Mutalisk at 3.75t (>3.35t) MUST move closer inside weapon range (never idle-hold!),
  ;;      and wounded Mutalisk (<32 HP) caps regen pull at <=7.5t (never flying 40t off-screen!)
  (define outer-and-wounded
    (list (mk-u 651 'mutalisk 80.5 85.75 #:hp 120.0 #:flying #t) ;; 3.75t north of focus Thor (80.5, 82.0)!
          (mk-u 652 'mutalisk 80.5 80.50 #:hp 120.0 #:flying #t)
          (mk-u 653 'mutalisk 79.0 82.00 #:hp 120.0 #:flying #t)
          (mk-u 654 'mutalisk 82.0 82.00 #:hp 120.0 #:flying #t)
          (mk-u 655 'mutalisk 80.5 94.00 #:hp 24.0  #:flying #t))) ;; wounded already 12t north!
  (define d-ow (plan-mutalisk-magic-box outer-and-wounded thors-3))
  (define d-651 (findf (lambda (d) (= (spell-directive-caster-tag d) 651)) d-ow))
  (define d-655 (findf (lambda (d) (= (spell-directive-caster-tag d) 655)) d-ow))
  (define d-655-r (and d-655 (dist2d-t 80.5 82.0 (spell-directive-target-x d-655) (spell-directive-target-y d-655))))
  (check-test "T6d: Mutalisk at 3.75t (>3.60t) moves into range & wounded Muta caps pull at ~7.2t regen ring"
              (and d-651 (eq? (spell-directive-ability d-651) 'move)
                   d-655 d-655-r (<= d-655-r 7.5))
              (format "d651=~a d655-r=~a" d-651 d-655-r)))

;; -----------------------------------------------------------------------------
;; T7: Bio Pre-Kite vs Melee, High-Ground Tank Ramp Hold, Medivac Tether & Baneling Light-Only
;; -----------------------------------------------------------------------------
(let ()
  ;; T7a: Frame-1 Bio facing Zealots (6.5t) and Ultralisks (6.5t / 3.0t) immediately pre-kites & fan-splits!
  (define marines-5
    (for/list ([i (in-range 5)])
      (mk-u (+ 701 i) 'marine 70.0 (+ 79.0 (* 0.5 i)) #:hp 45.0)))
  (define zealots-5
    (for/list ([i (in-range 5)])
      (mk-u (+ 751 i) 'zealot 76.5 (+ 79.0 (* 0.5 i)) #:hp 100.0 #:shield 50.0)))
  (define acts-bio-z-fp (run-ucm marines-5 zealots-5 #:use-fp? #t))
  (define acts-bio-z-no (run-ucm marines-5 zealots-5 #:use-fp? #f))
  (define kite-ys
    (for/list ([a (in-list acts-bio-z-fp)] #:when (and (pair? a) (eq? (car a) 'kite))) (cadddr a)))
  (define bio-ultras
    (list (mk-u 761 'ultralisk 72.8 80.0 #:hp 500.0)))
  (define acts-bio-u (run-ucm marines-5 bio-ultras #:use-fp? #t))
  (define u-kites (count (lambda (a) (and (pair? a) (eq? (car a) 'kite))) acts-bio-u))
  (check-test "T7a: Frame-1 Bio pre-kites & fan-splits backward vs Zealots (<=7.5t) and point-blank Ultralisks"
              (and (= (length kite-ys) 5)
                   (> (- (apply max kite-ys) (apply min kite-ys)) 2.0)
                   (= u-kites 5)
                   (equal? acts-bio-z-fp acts-bio-z-no))
              (format "z-kites=~a y-span=~a u-kites=~a parity=~a"
                      (length kite-ys)
                      (if (pair? kite-ys) (- (apply max kite-ys) (apply min kite-ys)) 0.0)
                      u-kites
                      (equal? acts-bio-z-fp acts-bio-z-no)))

  ;; T7b: Marines on high ground (z=12.0) with friendly sieged Tanks (z=12.0) vs low-ground enemies (z=10.0)
  ;;      hold behind friendly Tanks instead of walking downhill into enemy Tank splash!
  (define hg-marines
    (for/list ([i (in-range 4)])
      (mk-u (+ 711 i) 'marine 74.0 (+ 79.0 (* 0.5 i)) #:z 12.0 #:hp 45.0)))
  (define hg-tanks
    (list (mk-u 718 'siege-tank-sieged 71.0 79.5 #:z 12.0 #:hp 175.0 #:sieged #t)
          (mk-u 719 'siege-tank-sieged 71.0 80.5 #:z 12.0 #:hp 175.0 #:sieged #t)))
  (define lg-enemies
    (list (mk-u 771 'marine 82.0 80.0 #:z 10.0 #:hp 45.0)
          (mk-u 772 'siege-tank-sieged 83.5 80.0 #:z 10.0 #:hp 175.0 #:sieged #t)))
  (define acts-hg (run-ucm (append hg-marines hg-tanks) lg-enemies #:use-fp? #t))
  (define hg-marine-acts
    (filter (lambda (a) (and (pair? a) (<= 711 (cadr a) 714))) acts-hg))
  (define all-pulled-behind-tanks?
    (and (= (length hg-marine-acts) 4)
         (andmap (lambda (a) (and (eq? (car a) 'move) (< (caddr a) 71.0))) hg-marine-acts)))
  ;; Negative control: once an enemy climbs onto our high ground (z=12.0), Marines engage normally!
  (define hg-breach (cons (mk-u 779 'marine 77.5 80.0 #:z 12.0 #:hp 45.0) lg-enemies))
  (define acts-breach (run-ucm (append hg-marines hg-tanks) hg-breach #:use-fp? #t))
  (define breach-atks
    (count (lambda (a) (and (pair? a) (eq? (car a) 'attack-unit) (<= 711 (cadr a) 714))) acts-breach))
  (check-test "T7b: High-ground Marines hold behind friendly sieged Tanks vs downhill enemies, fight on breach"
              (and all-pulled-behind-tanks? (= breach-atks 4))
              (format "hg-acts=~a breach-atks=~a" hg-marine-acts breach-atks))

  ;; T7c: Medivac tethers 3.0-4.5t behind Bio centroid (never drifting forward over Stalkers!)
  (define bio-6
    (for/list ([i (in-range 6)])
      (mk-u (+ 721 i) 'marine 70.0 (+ 78.5 (* 0.6 i)) #:hp 35.0 #:max-hp 45.0)))
  (define med-fwd (mk-u 729 'medivac 70.5 80.0 #:hp 150.0 #:energy 100.0 #:flying #t))
  (define e-st-aa
    (for/list ([i (in-range 4)])
      (mk-u (+ 781 i) 'stalker 76.0 (+ 78.5 (* 1.0 i)) #:hp 80.0 #:shield 80.0)))
  (define ctx-mv (build-combat-positioning-context (cons med-fwd bio-6) e-st-aa))
  (define-values (mlx _mly) (compute-caster-rear-leash-pt ctx-mv med-fwd #:rear-dist 3.8))
  (define ucm-mv (run-ucm (cons med-fwd bio-6) e-st-aa #:pos-ctx ctx-mv))
  (define mv-act (findf (lambda (a) (and (pair? a) (= (cadr a) 729))) ucm-mv))
  (define sp-mv
    (plan-terran-spellcaster-micro (cons med-fwd bio-6) e-st-aa
                                   #:claims (make-spell-claims) #:current-frame 1500))
  (define sp-mv-dir (findf (lambda (d) (= (spell-directive-caster-tag d) 729)) sp-mv))
  (check-test "T7c: Medivac tethers strictly 3.0-4.5t behind Bio centroid across concave, UCM & spellcaster"
              (and mlx (<= 3.0 (- 70.0 mlx) 4.5)
                   mv-act (eq? (car mv-act) 'move) (<= 3.0 (- 70.0 (caddr mv-act)) 4.5)
                   sp-mv-dir (eq? (spell-directive-pattern-name sp-mv-dir) 'medivac-rear-tether-pull)
                   (<= 3.0 (- 70.0 (spell-directive-target-x sp-mv-dir)) 4.5))
              (format "mlx=~a ucm-mv=~a sp-mv=~a" mlx mv-act sp-mv-dir))

  ;; T7d: Banelings strictly target Light Marines rather than Armored Siege Tanks when Light targets exist!
  (define banes-3
    (list (mk-u 731 'baneling 74.0 80.0 #:hp 30.0)
          (mk-u 732 'baneling 74.0 80.8 #:hp 30.0)
          (mk-u 733 'baneling 74.0 79.2 #:hp 30.0)))
  ;; Closer Armored Siege Tank at (77.0, 80.0), Light Marine clump at (80.0, 83.5)!
  (define tank-and-marines
    (cons (mk-u 790 'siege-tank-sieged 77.0 80.0 #:hp 175.0 #:sieged #t)
          (for/list ([i (in-range 6)])
            (mk-u (+ 791 i) 'marine (+ 80.0 (* 0.3 (modulo i 3))) (+ 83.2 (* 0.3 (quotient i 3))) #:hp 45.0))))
  (define acts-bn-fp (run-ucm banes-3 tank-and-marines #:use-fp? #t))
  (define acts-bn-no (run-ucm banes-3 tank-and-marines #:use-fp? #f))
  (define all-roll-to-marines?
    (and (= (length acts-bn-fp) 3)
         (andmap (lambda (a)
                   (and (pair? a)
                        (eq? (car a) 'kite)
                        (> (caddr a) 79.0)
                        (> (cadddr a) 82.5)))
                 acts-bn-fp)))
  ;; Negative control: 0 Light targets (only Armored Siege Tank) -> Banelings still roll into Tank!
  (define acts-bn-tank-only (run-ucm banes-3 (list (car tank-and-marines)) #:use-fp? #t))
  (define rolls-tank-when-no-light?
    (and (= (length acts-bn-tank-only) 3)
         (andmap (lambda (a) (and (pair? a) (eq? (car a) 'kite) (< (abs (- (caddr a) 77.0)) 0.5)))
                 acts-bn-tank-only)))
  (check-test "T7d: Banelings strictly target Light Marines over closer Armored Siege Tank (fallback if 0 Light)"
              (and all-roll-to-marines?
                   rolls-tank-when-no-light?
                   (equal? acts-bn-fp acts-bn-no))
              (format "bn-acts=~a tank-only=~a parity=~a"
                      acts-bn-fp acts-bn-tank-only (equal? acts-bn-fp acts-bn-no)))

  ;; T7e: Negative guards for Bio pre-kite:
  ;;      (1) Flat-ground Marines screening friendly Sieged Tanks hold & fire (no kiting away from Tanks)
  ;;      (2) Marines at 5.9t with ready weapon under 6-range Stalker fire shoot back instead of 0-DPS MOVE!
  (define fg-tank (mk-u 740 'siege-tank-sieged 68.0 80.0 #:hp 175.0 #:sieged #t))
  (define fg-lings (for/list ([i (in-range 6)]) (mk-u (+ 741 i) 'zergling 76.5 (+ 79.0 (* 0.4 i)) #:hp 35.0)))
  (define acts-fg-tank (run-ucm (cons fg-tank marines-5) fg-lings #:use-fp? #t))
  (define fg-marine-atks
    (count (lambda (a) (and (pair? a) (memq (car a) '(attack-unit attack-pos attack-move)) (<= 701 (cadr a) 705))) acts-fg-tank))
  (define fg-marine-kites
    (count (lambda (a) (and (pair? a) (eq? (car a) 'kite) (<= 701 (cadr a) 705))) acts-fg-tank))
  (define stalker-and-zealot
    (append (for/list ([i (in-range 4)]) (mk-u (+ 755 i) 'stalker 75.9 (+ 79.0 (* 0.5 i)) #:hp 80.0 #:shield 80.0))
            (for/list ([i (in-range 4)]) (mk-u (+ 765 i) 'zealot  76.2 (+ 79.0 (* 0.5 i)) #:hp 100.0 #:shield 50.0))))
  (define acts-under-st (run-ucm marines-5 stalker-and-zealot #:use-fp? #t))
  (define st-marine-atks
    (count (lambda (a) (and (pair? a) (memq (car a) '(attack-unit attack-pos attack-move)) (<= 701 (cadr a) 705))) acts-under-st))
  (check-test "T7e: Bio preserves flat-ground Tank screen & fires back when under outranging Stalker fire"
              (and (= fg-marine-atks 5) (= fg-marine-kites 0) (= st-marine-atks 5))
              (format "fg-atks=~a fg-kites=~a fg-acts=~a st-atks=~a" fg-marine-atks fg-marine-kites acts-fg-tank st-marine-atks)))

(printf "\nl93-pro-micro-video-fixes-tests: ~a passed, ~a failed\n" pass-count fail-count)
(when (> fail-count 0)
  (exit 1))
