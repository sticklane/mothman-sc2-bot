#lang racket/base

;; =============================================================================
;; Loop 89 Track 4 Verification Suite:
;;   1. Late-game step-latency perf (`l2-phase8-macro-escrow!`, pre-filtered
;;      Queen Transfuse / active-combat spatial lists, `16f` softest-base cache)
;;   2. Addon strike-#1 `224f` rebuild cooldown + cheese addon guard + Nydus
;;      Worm exclusion from illegal `314` save-cancel
;;   3. Raven Interference Matrix SC2 `4.10` default-on vs `5.0.14` upgrade gate
;;   4. Detection-snipe frontline suicide guard + mobile-detector `16.5t->18t` DT staging
;;   5. Harass backside fog sweep (Oracle, Banshee, Hellion, Adept) + Reaper KD8/kite
;;   6. `--no-macro` Nexus Mass Recall gate + `nc-07` barrier crossing w/ Pylon beacon
;; =============================================================================

(require racket/list
         racket/math
         "../lib/bot-runtime.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/sc2-game-constants.rkt")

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

(define (mk-u id sym x y
              #:hp [hp 100.0]
              #:max-hp [max-hp hp]
              #:shield [sh 0.0]
              #:max-shield [max-sh sh]
              #:energy [en 0.0]
              #:build-progress [bp 1.0]
              #:order-count [oc 0]
              #:order-ability-id [oab 0]
              #:addon [addon #f]
              #:add-on-tag [atag 0]
              #:flying [fly? #f]
              #:cloak [cloak #f]
              #:buffs [buffs '()]
              #:weapon-cooldown [wcd 0.0]
              #:assigned-harvesters [ah #f]
              #:ideal-harvesters [ih #f]
              #:vespene-contents [vc #f])
  (define h0
    (hash 'id id 'type sym 'x x 'y y 'z 10.0
          'hp hp 'max-hp max-hp 'shield sh 'max-shield max-sh 'energy en
          'build-progress bp 'order-count oc 'order-ability-id oab
          'display-type 1 'snapshot? #f 'flying fly? 'buffs buffs
          'weapon-cooldown wcd))
  (define h1 (if addon (hash-set h0 'addon addon) h0))
  (define h2 (if (> atag 0) (hash-set h1 'add-on-tag atag) h1))
  (define h3 (if cloak (hash-set h2 'cloak cloak) h2))
  (define h4 (if ah (hash-set h3 'assigned-harvesters ah) h3))
  (define h5 (if ih (hash-set h4 'ideal-harvesters ih) h4))
  (if vc (hash-set h5 'vespene-contents vc) h5))

(define (mk-live-obs #:race race
                     #:enemy-race enemy-race
                     #:frame frame
                     #:minerals [minerals 250]
                     #:gas [gas 150]
                     #:supply-used [sup-used 40]
                     #:supply-cap [sup-cap 70]
                     #:army-supply [army-sup 14]
                     #:mineral-harvesters [mharv 24]
                     #:vespene-harvesters [vharv 6]
                     #:base-x [bx 32.5]
                     #:base-y [by 32.5]
                     #:enemy-x [ex 136.0]
                     #:enemy-y [ey 136.0]
                     #:ally-units [au '()]
                     #:ally-buildings [ab '()]
                     #:enemy-units [eu '()]
                     #:enemy-buildings [eb '()]
                     #:neutral-units [nu '()]
                     #:mineral-patches [mps '()]
                     #:researched-upgrades [upgs '()]
                     #:extra [extra (hasheq)])
  (define base
    (hash 'frame frame
          'race race 'enemy-race enemy-race
          'minerals minerals 'gas gas
          'supply-used sup-used 'supply-cap sup-cap 'supply-left (max 0 (- sup-cap sup-used))
          'army-supply army-sup
          'mineral-harvesters mharv 'vespene-harvesters vharv
          'base-x bx 'base-y by
          'natural-x (+ bx 30.0) 'natural-y by
          'third-x (+ bx 30.0) 'third-y (+ by 30.0)
          'enemy-x ex 'enemy-y ey
          'enemy-expand-x (- ex 18.0) 'enemy-expand-y ey
          'map-width 176.0 'map-height 176.0
          'expansion-locations (list (cons (+ bx 30.0) by) (cons (+ bx 30.0) (+ by 30.0)))
          'ally-units au 'ally-buildings ab
          'enemy-units eu 'enemy-buildings eb
          'neutral-units nu
          'researched-upgrades upgs
          'live-upgrades-tracked? #t
          'mineral-patches (if (pair? mps)
                               mps
                               (list (hasheq 'id 9901 'type 'mineral-field
                                             'x (- bx 6.0) 'y by 'mineral-contents 1500)))))
  (for/fold ([h base]) ([(k v) (in-hash extra)])
    (hash-set h k v)))

(printf "=== Loop 89 Track 4 Runtime Perf & Micro Tests ===\n")

;; -----------------------------------------------------------------------------
;; T1: Late-Game Perf (`l2-phase8`, Queen Transfuse pre-filter, `16f` softest-base cache)
;; -----------------------------------------------------------------------------
(let ()
  (define rt (make-live-bot-runtime #:bot-name 'Mothman-Z #:race 'Zerg))
  (define bldgs
    (list (mk-u 1001 'hive 32.5 32.5 #:hp 2500.0)
          (mk-u 1002 'hatchery 62.5 32.5 #:hp 1500.0)
          (mk-u 1003 'hatchery 62.5 62.5 #:hp 1500.0)
          (mk-u 1004 'spawning-pool 36.0 34.0 #:hp 1000.0)
          (mk-u 1005 'roach-warren 36.0 37.0 #:hp 850.0)))
  (define ally-u
    (append
     (for/list ([i (in-range 60)]) (mk-u (+ 1100 i) 'drone (+ 29.0 (* 0.15 (modulo i 12))) (+ 30.0 (* 0.2 (quotient i 12))) #:hp 40.0))
     (for/list ([i (in-range 10)]) (mk-u (+ 1200 i) 'queen (+ 94.0 (* 0.4 i)) 96.0 #:hp 175.0 #:energy 75.0))
     (list (mk-u 1250 'ultralisk 96.0 96.0 #:hp 180.0 #:max-hp 500.0))
     (for/list ([i (in-range 40)]) (mk-u (+ 1300 i) 'roach (+ 95.0 (* 0.25 (modulo i 10))) (+ 95.0 (* 0.25 (quotient i 10))) #:hp 145.0))))
  (define enemy-u
    (for/list ([i (in-range 40)]) (mk-u (+ 1800 i) 'roach (+ 116.0 (* 0.25 (modulo i 10))) (+ 116.0 (* 0.25 (quotient i 10))) #:hp 145.0)))
  (define enemy-b
    (list (mk-u 1901 'hatchery 136.0 136.0 #:hp 1500.0)
          (mk-u 1902 'hatchery 118.0 136.0 #:hp 1500.0)
          (mk-u 1903 'spine-crawler 120.0 134.0 #:hp 300.0)
          (mk-u 1904 'spine-crawler 121.0 135.0 #:hp 300.0)))
  (define obs1
    (mk-live-obs #:race 'Zerg #:enemy-race 'Zerg #:frame 14000
                 #:minerals 600 #:gas 400 #:supply-used 186 #:supply-cap 200 #:army-supply 126
                 #:mineral-harvesters 48 #:vespene-harvesters 12
                 #:ally-units ally-u #:ally-buildings bldgs
                 #:enemy-units enemy-u #:enemy-buildings enemy-b))
  (define res1 (step-live-bot-runtime! rt obs1))
  (define ds (rt-door-state rt))
  (define sb1 (hash-ref ds 'l89-softest-base-cache #f))
  (define t0 (current-inexact-milliseconds))
  (define res2 (step-live-bot-runtime! rt (hash-set obs1 'frame 14004)))
  (define dt (- (current-inexact-milliseconds) t0))
  (define sb2 (hash-ref ds 'l89-softest-base-cache #f))
  (define soft2 (hash-ref ds 'l86-soft-target-pt #f))
  ;; Invalidate softest-base cache when enemy-buildings count changes (new building discovered)
  (step-live-bot-runtime! rt (hash-set* obs1 'frame 14008
                                        'enemy-buildings (cons (mk-u 1905 'spine-crawler 122.0 136.0 #:hp 300.0) enemy-b)))
  (define sb3 (hash-ref ds 'l89-softest-base-cache #f))
  (define transfused?
    (ormap (lambda (a) (and (pair? a) (memq (car a) '(cast cast-spell)) (>= (length a) 3)
                            (memq (third a) '(transfuse transfusion))))
           (hash-ref res1 'actions '())))
  (check-test "T1-late-game-200sup-perf-queen-transfuse-and-16f-softest-base-cache"
              (and (vector? sb1)
                   (= (vector-ref sb1 0) 14000)
                   (vector? sb2)
                   (= (vector-ref sb2 0) 14000)
                   (pair? soft2)
                   (vector? sb3)
                   (= (vector-ref sb3 0) 14008)
                   (= (vector-ref sb3 1) 5)
                   transfused?
                   (< dt 250.0))
              (format "sb1=~a sb2=~a soft2=~a sb3=~a transfuse=~a dt=~ams" sb1 sb2 soft2 sb3 transfused? dt)))

;; -----------------------------------------------------------------------------
;; T2: Addon Strike-#1 `224f` Cooldown + Cheese Guard + Nydus Illegal Cancel Exclusion
;; -----------------------------------------------------------------------------
(let ()
  ;; T2a: Strike-#1 save-cancelled FactoryTechLab stays blocked at +100f (< 224f) even after enemies leave,
  ;; and resumes cleanly at +240f (>= 224f)!
  (define rt-sc (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define bldgs-base
    (list (mk-u 2501 'orbital-command 32.5 32.5 #:hp 1500.0 #:order-count 1)
          (mk-u 2502 'orbital-command 62.5 32.5 #:hp 1500.0 #:order-count 1)
          (mk-u 2503 'supply-depot 42.0 34.0 #:hp 400.0)
          (mk-u 2504 'supply-depot 45.0 34.0 #:hp 400.0)
          (mk-u 2505 'barracks 44.0 36.0 #:hp 1000.0 #:order-count 1 #:addon 'reactor #:add-on-tag 2506)
          (mk-u 2506 'barracks-reactor 46.5 35.5 #:hp 400.0)
          (mk-u 2511 'starport 34.0 40.0 #:hp 1300.0 #:order-count 1 #:addon 'reactor #:add-on-tag 2512)
          (mk-u 2512 'starport-reactor 36.5 39.5 #:hp 400.0)
          (mk-u 2513 'engineering-bay 30.0 38.0 #:hp 850.0 #:order-count 1)
          (mk-u 2509 'refinery 28.5 36.5 #:hp 500.0 #:assigned-harvesters 3 #:ideal-harvesters 3 #:vespene-contents 1800)
          (mk-u 2510 'refinery 36.5 28.5 #:hp 500.0 #:assigned-harvesters 3 #:ideal-harvesters 3 #:vespene-contents 1800)))
  (define units-t
    (append (for/list ([i (in-range 30)]) (mk-u (+ 2600 i) 'scv 30.0 32.0 #:hp 45.0))
            (for/list ([i (in-range 14)]) (mk-u (+ 2700 i) 'marine 52.0 34.0 #:hp 45.0))))
  (define stalkers-near (for/list ([i (in-range 3)]) (mk-u (+ 2800 i) 'stalker 46.5 (+ 37.0 (* 0.5 i)) #:hp 80.0 #:shield 80.0)))
  (define stalkers-far  (for/list ([i (in-range 3)]) (mk-u (+ 2800 i) 'stalker 115.0 (+ 115.0 (* 0.5 i)) #:hp 80.0 #:shield 80.0)))
  (define acts1
    (step-layer2-economy!
     rt-sc
     (mk-live-obs #:race 'Terran #:enemy-race 'Protoss #:frame 10000
                  #:minerals 250 #:gas 180 #:supply-used 44 #:supply-cap 70 #:army-supply 14
                  #:ally-buildings (append bldgs-base
                                           (list (mk-u 2507 'factory 38.0 38.0 #:hp 1250.0 #:order-count 1 #:addon 'techlab #:add-on-tag 2508)
                                                 (mk-u 2508 'factory-techlab 40.5 37.5 #:hp 20.0 #:max-hp 400.0 #:build-progress 0.40)))
                  #:ally-units units-t #:enemy-units stalkers-near)))
  (define bldgs-bare (append bldgs-base (list (mk-u 2507 'factory 38.0 38.0 #:hp 1250.0 #:order-count 0))))
  (define acts-100f
    (step-layer2-economy!
     rt-sc
     (mk-live-obs #:race 'Terran #:enemy-race 'Protoss #:frame 10100
                  #:minerals 250 #:gas 180 #:supply-used 44 #:supply-cap 70 #:army-supply 14
                  #:ally-buildings bldgs-bare #:ally-units units-t #:enemy-units stalkers-far)))
  (define acts-240f
    (step-layer2-economy!
     rt-sc
     (mk-live-obs #:race 'Terran #:enemy-race 'Protoss #:frame 10240
                  #:minerals 250 #:gas 180 #:supply-used 44 #:supply-cap 70 #:army-supply 14
                  #:ally-buildings bldgs-bare #:ally-units units-t #:enemy-units stalkers-far)))
  (define cancel? (ormap (lambda (a) (and (pair? a) (eq? (car a) 'cancel) (= (second a) 2508))) acts1))
  (define reb-100? (ormap (lambda (a) (and (pair? a) (eq? (car a) 'build) (eq? (second a) 'factory-techlab))) acts-100f))
  (define reb-240? (ormap (lambda (a) (and (pair? a) (eq? (car a) 'build) (eq? (second a) 'factory-techlab))) acts-240f))
  (check-test "T2a-addon-strike1-enforces-224f-rebuild-cooldown-and-resumes-after"
              (and cancel? (not reb-100?) reb-240?)
              (format "cancel=~a reb100=~a reb240=~a" cancel? reb-100? reb-240?))

  ;; T2b: Emerging Nydus Canal / Nydus Worm NEVER emits illegal `314` save-cancel under fire,
  ;; while a dying Spawning Pool under the exact same fire DOES save-cancel!
  (define rt-nyd (make-live-bot-runtime #:bot-name 'Mothman-Z #:race 'Zerg))
  (define marines-at-worm (for/list ([i (in-range 5)]) (mk-u (+ 2900 i) 'marine 122.0 (+ 120.0 (* 0.4 i)) #:hp 45.0)))
  (define acts-nyd
    (step-layer2-economy!
     rt-nyd
     (mk-live-obs #:race 'Zerg #:enemy-race 'Terran #:frame 6000
                  #:ally-buildings (list (mk-u 2951 'lair 32.5 32.5 #:hp 2000.0)
                                         (mk-u 2952 'nydus-canal 120.0 120.0 #:hp 15.0 #:max-hp 200.0 #:build-progress 0.45)
                                         (mk-u 2953 'spawning-pool 119.0 121.0 #:hp 30.0 #:max-hp 1000.0 #:build-progress 0.45))
                  #:ally-units (for/list ([i (in-range 16)]) (mk-u (+ 2960 i) 'drone 30.0 32.0 #:hp 40.0))
                  #:enemy-units marines-at-worm)))
  (define canceled-nydus? (ormap (lambda (a) (and (pair? a) (eq? (car a) 'cancel) (= (second a) 2952))) acts-nyd))
  (define canceled-pool?  (ormap (lambda (a) (and (pair? a) (eq? (car a) 'cancel) (= (second a) 2953))) acts-nyd))
  (check-test "T2b-nydus-worm-excluded-from-illegal-save-cancel-while-pool-cancels"
              (and (not canceled-nydus?) canceled-pool?)
              (format "cancelNydus=~a cancelPool=~a acts=~a" canceled-nydus? canceled-pool? acts-nyd)))

;; -----------------------------------------------------------------------------
;; T3a: Raven Interference Matrix (`3747`) allowed on SC2 `4.10`, upgrade-gated on `5.0.14`
;; -----------------------------------------------------------------------------
(let ()
  (define (raven-casts-im? obs)
    (define rt (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran #:skip-build-order? #t))
    (define res (step-live-bot-runtime! rt obs))
    (ormap (lambda (a) (and (pair? a) (memq (car a) '(cast cast-spell)) (>= (length a) 3)
                            (eq? (third a) 'interference-matrix)))
           (hash-ref res 'actions '())))
  (define im-obs
    (mk-live-obs #:race 'Terran #:enemy-race 'Terran #:frame 400
                 #:ally-units (list (mk-u 3101 'raven 70.0 70.0 #:hp 140.0 #:energy 100.0 #:flying #t)
                                    (mk-u 3102 'marine 69.0 70.0 #:hp 45.0))
                 #:enemy-units (list (mk-u 3901 'siege-tank-sieged 77.0 70.0 #:hp 175.0))
                 #:researched-upgrades '()))
  (define-values (im-410? im-5014-no-upg? im-5014-with-upg?)
    (dynamic-wind
      void
      (lambda ()
        ;; Simulate SC2 4.10 ResponseData (live data loaded, NO interference-matrix upgrade defined)
        (reset-sc2-live-availability-tables!)
        (set-sc2-live-data-loaded! #t)
        (register-sc2-live-defined-upgrade! 'stimpack 15)
        (define r410 (raven-casts-im? im-obs))
        ;; Simulate SC2 5.0.14 ResponseData (interference-matrix upgrade 307 IS defined)
        (register-sc2-live-defined-upgrade! 'interference-matrix 307)
        (define r5014-no (raven-casts-im? im-obs))
        (define r5014-yes (raven-casts-im? (hash-set im-obs 'researched-upgrades '(interference-matrix))))
        (values r410 r5014-no r5014-yes))
      (lambda ()
        (reset-sc2-live-availability-tables!))))
  (check-test "T3a-raven-interference-matrix-default-on-410-and-upgrade-gated-on-5014"
              (and im-410? (not im-5014-no-upg?) im-5014-with-upg?)
              (format "4.10=~a 5.0.14-noUpg=~a 5.0.14-withUpg=~a" im-410? im-5014-no-upg? im-5014-with-upg?)))

;; -----------------------------------------------------------------------------
;; T3b: Detection-Snipe Frontline Suicide Guard + Mobile-Detector `16.5t->18t` DT Staging
;; -----------------------------------------------------------------------------
(let ()
  ;; Non-Blink ground ranged Marine at (60, 60) actively engaged by 4 frontline Zealots (`<= 5t`)
  ;; MUST shoot a frontline Zealot instead of suicide-pulling toward rear Photon Cannon + sole Pylon at `14t`!
  (define enemies-suicide
    (list (mk-u 4101 'zealot 64.0 59.0 #:hp 100.0 #:shield 50.0)
          (mk-u 4102 'zealot 64.0 60.0 #:hp 100.0 #:shield 50.0)
          (mk-u 4103 'zealot 64.0 61.0 #:hp 100.0 #:shield 50.0)
          (mk-u 4104 'zealot 64.5 60.5 #:hp 100.0 #:shield 50.0)
          (mk-u 4901 'photon-cannon 74.0 58.5 #:hp 150.0 #:shield 150.0)
          (mk-u 4902 'photon-cannon 74.0 61.5 #:hp 150.0 #:shield 150.0)
          (mk-u 4903 'pylon 74.5 60.0 #:hp 200.0 #:shield 200.0)))
  (define marine-tgt-far
    (select-target-enemy-for-unit 60.0 60.0 enemies-suicide 'marine #t))
  ;; Once within range (`<= 7t`), Marine STILL snipes the detector/sole-power Pylon!
  (define marine-tgt-in-range
    (select-target-enemy-for-unit 68.5 60.0 enemies-suicide 'marine #t))
  (define no-suicide-pull?
    (and (hash? marine-tgt-far) (memv (hash-ref marine-tgt-far 'id -1) '(4101 4102 4103 4104))))
  (define snipes-when-in-range?
    (and (hash? marine-tgt-in-range) (memv (hash-ref marine-tgt-in-range 'id -1) '(4901 4902 4903))))

  ;; Non-Blink DT at `14.5t` from mobile Overseer (`12.2t < 14.5t < 16.5t`) with 2 Phoenixes + 2 Roaches
  ;; MUST stage back past `17t` instead of idling in Overseer chase range!
  (define rt-dt (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss #:skip-build-order? #t))
  (define acts-dt
    (hash-ref
     (step-live-bot-runtime!
      rt-dt
      (mk-live-obs #:race 'Protoss #:enemy-race 'Zerg #:frame 400
                   #:ally-units (list (mk-u 4201 'dark-templar 65.5 80.0 #:hp 40.0 #:shield 80.0 #:cloak 4)
                                      (mk-u 4202 'phoenix 72.0 79.0 #:hp 120.0 #:shield 60.0 #:flying #t)
                                      (mk-u 4203 'phoenix 72.0 81.0 #:hp 120.0 #:shield 60.0 #:flying #t))
                   #:enemy-units (list (mk-u 4801 'overseer 80.0 80.0 #:hp 200.0 #:flying #t)
                                       (mk-u 4802 'roach 76.0 79.0 #:hp 145.0)
                                       (mk-u 4803 'roach 76.0 81.0 #:hp 145.0))))
     'actions '()))
  (define dt-staged-past-17?
    (ormap (lambda (a) (and (pair? a) (eq? (car a) 'move) (= (second a) 4201) (<= (third a) 62.5))) acts-dt))
  (check-test "T3b-detection-snipe-no-frontline-suicide-and-mobile-det-dt-staging"
              (and no-suicide-pull? snipes-when-in-range? dt-staged-past-17?)
              (format "farTgt=~a inRangeTgt=~a dtStaged=~a acts=~a"
                      (and marine-tgt-far (hash-ref marine-tgt-far 'id))
                      (and marine-tgt-in-range (hash-ref marine-tgt-in-range 'id))
                      dt-staged-past-17? acts-dt)))

;; -----------------------------------------------------------------------------
;; T3c: Harass Backside Fog Sweep (Hellion w/ 0 blockers, Banshee, Low-E Oracle, Adept)
;; -----------------------------------------------------------------------------
(let ()
  (define enemy-th (mk-u 5900 'hatchery 40.0 130.0 #:hp 1500.0))
  (define (pushes-behind-th? race enemy-race u-list [ab '()])
    (define rt (make-live-bot-runtime #:bot-name 'Mothman-X #:race race #:skip-build-order? #t))
    (define acts
      (hash-ref
       (step-live-bot-runtime!
        rt
        (mk-live-obs #:race race #:enemy-race enemy-race #:frame 400
                     #:base-x 140.0 #:base-y 35.0 #:enemy-x 40.0 #:enemy-y 130.0
                     #:ally-units u-list #:ally-buildings ab
                     #:enemy-units '() #:enemy-buildings (list enemy-th)))
       'actions '()))
    (ormap (lambda (a) (and (pair? a) (eq? (car a) 'move) (< (third a) 37.5))) acts))
  ;; 1. Hellions after clearing guards (0 blockers, 0 visible workers) push behind Hatchery!
  (define hel-ok?
    (pushes-behind-th? 'Terran 'Zerg
                       (list (mk-u 5101 'hellion 48.0 130.0 #:hp 90.0)
                             (mk-u 5102 'hellion 48.5 130.5 #:hp 90.0))))
  ;; 2. Cloaked Banshees right near Hatchery (`3.0t` away, previously blocked by `b-fog-d > 3.5`!) push behind!
  (define ban-ok?
    (pushes-behind-th? 'Terran 'Zerg
                       (list (mk-u 5201 'banshee 43.0 130.0 #:hp 140.0 #:flying #t #:cloak 4)
                             (mk-u 5202 'banshee 43.5 130.5 #:hp 140.0 #:flying #t #:cloak 4))))
  ;; 3. Low-energy (`28e`, previously blocked by `o-en >= 35.0`!) Oracle pushes behind Hatchery!
  (define ora-ok?
    (pushes-behind-th? 'Protoss 'Zerg
                       (list (mk-u 5301 'oracle 47.0 130.0 #:hp 100.0 #:shield 60.0 #:energy 28.0 #:flying #t))))
  ;; 4. `--no-macro` Adepts (with anchor Nexus!) stay in Phase 5b and sweep behind Hatchery!
  (define adp-ok?
    (pushes-behind-th? 'Protoss 'Zerg
                       (list (mk-u 5401 'adept 47.0 130.0 #:hp 70.0 #:shield 70.0)
                             (mk-u 5402 'adept 47.5 130.5 #:hp 70.0 #:shield 70.0))
                       (list (mk-u 5499 'nexus 140.0 35.0 #:hp 1000.0 #:shield 1000.0))))
  (check-test "T3c-harass-backside-fog-sweep-hellion-banshee-oracle-adept"
              (and hel-ok? ban-ok? ora-ok? adp-ok?)
              (format "hel=~a ban=~a ora=~a adp=~a" hel-ok? ban-ok? ora-ok? adp-ok?)))

;; -----------------------------------------------------------------------------
;; T3d: Reaper KD8 Priority Over Attack-Swing Lock + Melee Weapon-CD Kite
;; -----------------------------------------------------------------------------
(let ()
  (define rt-rp (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran #:skip-build-order? #t))
  ;; Step 1: Reaper attacking Zergling at `4.2t` (with active attack-swing order_ability_id=23) casts KD8 (`2588`)!
  (define rp-u1 (mk-u 6101 'reaper 70.0 70.0 #:hp 60.0 #:order-count 1 #:order-ability-id 23 #:weapon-cooldown 0.20))
  (define ling1 (mk-u 6901 'zergling 74.0 70.0 #:hp 35.0))
  (define acts1
    (hash-ref
     (step-live-bot-runtime!
      rt-rp
      (mk-live-obs #:race 'Terran #:enemy-race 'Zerg #:frame 400
                   #:ally-units (list rp-u1) #:enemy-units (list ling1)))
     'actions '()))
  (define cast-kd8?
    (ormap (lambda (a) (and (pair? a) (memq (car a) '(cast cast-spell)) (>= (length a) 3)
                            (= (second a) 6101) (eq? (third a) 'kd8-charge)))
           acts1))
  ;; Step 2 (+8f, KD8 on 314f CD, weapon on CD, Zergling closing to `2.5t`): Reaper kites away!
  (define rp-u2 (mk-u 6101 'reaper 70.0 70.0 #:hp 60.0 #:order-count 1 #:order-ability-id 23 #:weapon-cooldown 0.45))
  (define ling2 (mk-u 6901 'zergling 72.5 70.0 #:hp 35.0))
  (define acts2
    (hash-ref
     (step-live-bot-runtime!
      rt-rp
      (mk-live-obs #:race 'Terran #:enemy-race 'Zerg #:frame 408
                   #:ally-units (list rp-u2) #:enemy-units (list ling2)))
     'actions '()))
  (define kited-away?
    (ormap (lambda (a) (and (pair? a) (eq? (car a) 'move) (= (second a) 6101) (< (third a) 69.0))) acts2))
  (check-test "T3d-reaper-kd8-bypasses-attack-swing-and-kites-on-weapon-cooldown"
              (and cast-kd8? kited-away?)
              (format "kd8=~a kite=~a acts1=~a acts2=~a" cast-kd8? kited-away? acts1 acts2)))

;; -----------------------------------------------------------------------------
;; T3e: `--no-macro` Mass Recall Gate + `nc-07` Barrier Crossing With Pylon Beacon
;; -----------------------------------------------------------------------------
(let ()
  ;; 1. Isolated `--no-macro` Arena skirmish with anchor Nexus at (32, 32) and dying Stalkers at (110, 110):
  ;;    MUST NOT emit `mass-recall` / `nexus-mass-recall` (`3757`)!
  (define rt-mr (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss #:skip-build-order? #t))
  (define acts-mr
    (hash-ref
     (step-live-bot-runtime!
      rt-mr
      (mk-live-obs #:race 'Protoss #:enemy-race 'Terran #:frame 400
                   #:ally-buildings (list (mk-u 7001 'nexus 32.5 32.5 #:hp 1000.0 #:shield 1000.0 #:energy 100.0))
                   #:ally-units (for/list ([i (in-range 4)]) (mk-u (+ 7100 i) 'stalker (+ 110.0 (* 0.3 i)) 110.0 #:hp 20.0 #:max-hp 80.0 #:shield 0.0 #:max-shield 80.0))
                   #:enemy-units (for/list ([i (in-range 12)]) (mk-u (+ 7900 i) 'marauder (+ 114.0 (* 0.3 i)) 110.0 #:hp 125.0))))
     'actions '()))
  (define recalled-in-arena?
    (ormap (lambda (a) (and (pair? a) (memq (car a) '(cast cast-spell)) (>= (length a) 3)
                            (memq (third a) '(mass-recall nexus-mass-recall))))
           acts-mr))

  ;; 2. `nc-07` mineral-wall clear follow-through with Pylon beacon in `enemy-buildings` + anchor Nexus:
  ;;    Both Probes AND Stalkers MUST march across the cleared gap toward the Pylon beacon!
  (define rt-nc (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss #:skip-build-order? #t))
  (define anchor-nex (mk-u 7500 'nexus 20.0 20.0 #:hp 1000.0 #:shield 1000.0))
  (define nc-units
    (append (list (mk-u 7501 'probe 65.5 80.0 #:hp 20.0 #:shield 20.0)
                  (mk-u 7502 'probe 65.5 81.0 #:hp 20.0 #:shield 20.0))
            (for/list ([i (in-range 4)]) (mk-u (+ 7510 i) 'stalker 64.0 (+ 79.0 (* 0.5 i)) #:hp 80.0 #:shield 80.0))))
  (define thin-wall
    (list (hasheq 'id 7601 'tag 7601 'type 'mineral-field-450 'x 70.0 'y 80.0 'mineral-contents 5 'hp 0.0)
          (hasheq 'id 7602 'tag 7602 'type 'mineral-field-450 'x 70.0 'y 81.0 'mineral-contents 5 'hp 0.0)))
  (define goal-pylon (mk-u 7701 'pylon 77.0 80.5 #:hp 200.0 #:shield 200.0))
  ;; Frame 100: wall present -> records `l59-prev-barrier-cnt` + `l59-barrier-goal-pt`
  (step-live-bot-runtime!
   rt-nc
   (mk-live-obs #:race 'Protoss #:enemy-race 'Protoss #:frame 100
                #:ally-buildings (list anchor-nex) #:ally-units nc-units
                #:enemy-buildings (list goal-pylon) #:neutral-units thin-wall))
  ;; Frame 104 (+4f): wall cleared (`neutral-units = '()`), Pylon beacon STILL visible in `enemy-buildings`!
  (define acts-cross
    (hash-ref
     (step-live-bot-runtime!
      rt-nc
      (mk-live-obs #:race 'Protoss #:enemy-race 'Protoss #:frame 104
                   #:ally-buildings (list anchor-nex) #:ally-units nc-units
                   #:enemy-buildings (list goal-pylon) #:neutral-units '()))
     'actions '()))
  (define probes-crossing
    (for/sum ([a (in-list acts-cross)]
              #:when (and (pair? a) (memq (car a) '(attack-pos move)) (>= (length a) 4)
                          (real? (third a)) (>= (third a) 75.0)))
      (define tgt (second a))
      (cond
        [(list? tgt) (count (lambda (id) (memv id '(7501 7502))) tgt)]
        [(memv tgt '(7501 7502)) 1]
        [else 0])))
  (check-test "T3e-no-macro-blocks-mass-recall-and-nc07-probes-cross-gap-to-pylon"
              (and (not recalled-in-arena?) (>= probes-crossing 2))
              (format "recalled=~a probesCrossing=~a actsCross=~a" recalled-in-arena? probes-crossing acts-cross))

  ;; T3f: Solo loaded Medivac over enemy workers emits `unload-all-at` ONCE, then locks the unload
  ;; channel on `frame + 4` instead of resetting SC2's unload channel every 4 frames!
  (define rt-tr (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran #:skip-build-order? #t))
  (define pax-2 (list (mk-u 8101 'widow-mine 120.0 120.0 #:hp 90.0)
                      (mk-u 8102 'widow-mine 120.0 120.0 #:hp 90.0)))
  (define med-loaded
    (hash-set* (mk-u 8100 'medivac 120.0 120.0 #:hp 150.0 #:flying #t)
               'cargo-space-taken 4 'cargo-space-max 8 'passengers pax-2))
  (define drones-6
    (for/list ([i (in-range 6)]) (mk-u (+ 8900 i) 'drone (+ 120.0 (* 0.4 i)) 120.5 #:hp 40.0)))
  (define tr-obs1
    (mk-live-obs #:race 'Terran #:enemy-race 'Zerg #:frame 400
                 #:ally-units (list med-loaded) #:enemy-units drones-6))
  (define tr-acts1 (hash-ref (step-live-bot-runtime! rt-tr tr-obs1) 'actions '()))
  (define tr-acts2 (hash-ref (step-live-bot-runtime! rt-tr (hash-set tr-obs1 'frame 404)) 'actions '()))
  (define (has-unload? acts)
    (ormap (lambda (a) (and (pair? a) (eq? (car a) 'unload-all-at) (= (second a) 8100))) acts))
  (define (has-abort-move? acts)
    (ormap (lambda (a) (and (pair? a) (memq (car a) '(move attack-pos multi-prong-drop)) (= (second a) 8100))) acts))
  (check-test "T3f-solo-loaded-transport-locks-unload-channel-without-4f-reset-or-escort-abort"
              (and (has-unload? tr-acts1) (not (has-unload? tr-acts2)) (not (has-abort-move? tr-acts2)))
              (format "u1=~a u2=~a abort2=~a acts2=~a"
                      (has-unload? tr-acts1) (has-unload? tr-acts2) (has-abort-move? tr-acts2) tr-acts2)))

;; -----------------------------------------------------------------------------
;; T4: Loop 89P Unified Layer 1 `frame-perception` End-to-End Wiring (L1->L2->L3->L4)
;; -----------------------------------------------------------------------------
(let ()
  ;; Live Terran macro step with Sieged Tanks + Ravens + home threat within 38t of Natural CC
  (define rt-fp (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define bldgs-fp
    (list (mk-u 9001 'orbital-command 32.5 32.5 #:hp 1500.0)
          (mk-u 9002 'command-center 62.5 32.5 #:hp 1500.0)
          (mk-u 9003 'factory 36.0 36.0 #:hp 1250.0)
          (mk-u 9004 'starport 39.0 36.0 #:hp 1300.0)))
  (define units-fp
    (append
     (for/list ([i (in-range 12)]) (mk-u (+ 9100 i) 'scv (+ 29.0 (* 0.3 i)) 32.5 #:hp 45.0))
     (list (mk-u 9201 'siege-tank-sieged 72.0 32.5 #:hp 175.0)
           (mk-u 9202 'siege-tank-sieged 72.0 34.5 #:hp 175.0)
           (mk-u 9203 'marine 81.5 32.5 #:hp 45.0)
           (mk-u 9204 'marine 81.8 33.0 #:hp 45.0)
           (mk-u 9205 'raven 74.0 33.0 #:hp 140.0 #:energy 125.0 #:flying #t))))
  (define enemies-fp
    (list (mk-u 9801 'zealot 82.0 32.5 #:hp 100.0 #:shield 50.0)
          (mk-u 9802 'stalker 84.0 33.0 #:hp 80.0 #:shield 80.0)
          (mk-u 9803 'colossus 86.0 33.5 #:hp 200.0 #:shield 150.0)))
  (define ebldgs-fp (list (mk-u 9901 'nexus 136.0 136.0 #:hp 1000.0 #:shield 1000.0)))
  (define res-fp
    (step-live-bot-runtime!
     rt-fp
     (mk-live-obs #:race 'Terran #:enemy-race 'Protoss #:frame 8400
                  #:minerals 400 #:gas 200 #:supply-used 46 #:supply-cap 62 #:army-supply 10
                  #:mineral-harvesters 10 #:vespene-harvesters 2
                  #:ally-buildings bldgs-fp #:ally-units units-fp
                  #:enemy-units enemies-fp #:enemy-buildings ebldgs-fp)))
  (define fp1 (rt-frame-perception rt-fp))
  (define ds-fp (rt-door-state rt-fp))
  (define sig1 (and (frame-perception? fp1) (frame-perception-cache-signature fp1)))
  ;; Arena (`--no-macro`) anchor-TH step sets `has-home-economy-base? = #f` and clears on reset!
  (define rt-ar (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss #:skip-build-order? #t))
  (step-live-bot-runtime!
   rt-ar
   (mk-live-obs #:race 'Protoss #:enemy-race 'Terran #:frame 400
                #:ally-buildings (list (mk-u 9501 'nexus 32.5 32.5 #:hp 1000.0 #:shield 1000.0))
                #:ally-units (list (mk-u 9502 'stalker 80.0 80.0 #:hp 80.0 #:shield 80.0))
                #:enemy-units (list (mk-u 9599 'marine 85.0 80.0 #:hp 45.0))))
  (define fp-ar (rt-frame-perception rt-ar))
  (reset-tactics-arena-runtime-state! rt-ar)
  (define fp-after-reset (rt-frame-perception rt-ar))
  (check-test "T4-loop89p-frame-perception-single-build-and-l2-l3-l4-wiring"
              (and (frame-perception? fp1)
                   (= (frame-perception-frame fp1) 8400)
                   (= (fp-ally-count fp1 'siege-tank-sieged) 2)
                   (= (fp-ally-count fp1 'raven) 1)
                   (= (fp-enemy-count fp1 'colossus) 1)
                   (= (length (frame-perception-ally-ths fp1)) 2)
                   (= (length (frame-perception-enemy-ths fp1)) 1)
                   (frame-perception-has-home-economy-base? fp1)
                   (frame-perception-enemy-near-th-38? fp1)
                   (vector? sig1)
                   (hash-ref ds-fp 'l88-tactical-op-plan #f)
                   (pair? (hash-ref res-fp 'actions '()))
                   (frame-perception? fp-ar)
                   (not (frame-perception-has-home-economy-base? fp-ar))
                   (not fp-after-reset))
              (format "fp1?=~a tanks=~a ths=~a near38=~a homeEcon=~a arEcon=~a reset=~a"
                      (frame-perception? fp1)
                      (and (frame-perception? fp1) (fp-ally-count fp1 'siege-tank-sieged))
                      (and (frame-perception? fp1) (length (frame-perception-ally-ths fp1)))
                      (and (frame-perception? fp1) (frame-perception-enemy-near-th-38? fp1))
                      (and (frame-perception? fp1) (frame-perception-has-home-economy-base? fp1))
                      (and (frame-perception? fp-ar) (frame-perception-has-home-economy-base? fp-ar))
                      fp-after-reset)))

;; -----------------------------------------------------------------------------
;; T5: Loop 89P-Prod (`#3110` 2B + 2C) Cheese Save-Cancel Cooldown + 8-Gate Supply/Chargelot
;; -----------------------------------------------------------------------------
(let ()
  ;; (a) Item 2C: After a proxy Pylon save-cancel in `pvt-proxy-4gate-zealot-stalker`, cheese macro
  ;;     MUST NOT immediately rebuild proxy Pylon inside the 60f save-cancel rebuild cooldown!
  (define rt-sc (make-live-bot-runtime #:bot-name 'Mothman-PC #:race 'Protoss
                                       #:cheese-mode? #t #:cheese-profile 'pvt-proxy-4gate-zealot-stalker))
  (hash-set! (rt-cheese-state rt-sc) 'proxy-xy (cons 115.0 115.0))
  (hash-set! (rt-cheese-state rt-sc) 'proxy-wp (cons 95.0 95.0))
  (hash-set! (rt-cheese-state rt-sc) 'proxy-worker-tags (list 9610))
  (define sc-obs-cancel
    (mk-live-obs #:race 'Protoss #:enemy-race 'Terran #:frame 1400
                 #:minerals 200 #:gas 0 #:supply-used 16 #:supply-cap 23
                 #:ally-buildings (list (mk-u 9601 'nexus 32.5 32.5 #:hp 1000.0 #:shield 1000.0)
                                        (mk-u 9602 'pylon 36.0 34.0 #:hp 200.0 #:shield 200.0)
                                        (mk-u 9603 'pylon 115.0 115.0 #:hp 15.0 #:max-hp 200.0 #:shield 0.0 #:max-shield 200.0 #:build-progress 0.45))
                 #:ally-units (append (for/list ([i (in-range 14)]) (mk-u (+ 9610 i) 'probe (+ 114.0 (* 0.1 i)) 115.0 #:hp 20.0 #:shield 20.0)))
                 #:enemy-units (for/list ([i (in-range 4)]) (mk-u (+ 9690 i) 'scv (+ 115.5 (* 0.2 i)) 115.0 #:hp 45.0))))
  (define acts-cancel (hash-ref (step-live-bot-runtime! rt-sc sc-obs-cancel) 'actions '()))
  (define canceled-py?
    (ormap (lambda (a) (and (pair? a) (eq? (car a) 'cancel) (= (second a) 9603))) acts-cancel))
  ;; +16f later (inside 60f cooldown), proxy Pylon is gone -> MUST NOT rebuild proxy Pylon yet!
  (define sc-obs-cd
    (hash-set* sc-obs-cancel 'frame 1416
               'ally-buildings (list (mk-u 9601 'nexus 32.5 32.5 #:hp 1000.0 #:shield 1000.0)
                                     (mk-u 9602 'pylon 36.0 34.0 #:hp 200.0 #:shield 200.0))))
  (define acts-cd (hash-ref (step-live-bot-runtime! rt-sc sc-obs-cd) 'actions '()))
  (define rebuilt-proxy-py-during-cd?
    (ormap (lambda (a) (and (pair? a) (eq? (car a) 'build-proxy) (eq? (second a) 'pylon))) acts-cd))

  ;; (b) Item 2B: `pvz-32p-8gate-chargelot-prism` with 8 ready Gateways & `supply-left = 10`
  ;;     (`sup-thresh = 12` > 6!) proactively builds Pylon; and once committed at `elapsed >= 300s`
  ;;     with `minerals = 220` (`120M` left after Pylon) & 0 Prisms, trains Zealot instead of locking behind `prism-res-min = 250`!
  (define rt-8g (make-live-bot-runtime #:bot-name 'Mothman-PC #:race 'Protoss
                                       #:cheese-mode? #t #:cheese-profile 'pvz-32p-8gate-chargelot-prism))
  (hash-set! (rt-cheese-state rt-8g) 'committed? #t)
  (define g8-bldgs
    (append (list (mk-u 9701 'nexus 32.5 32.5 #:hp 1000.0 #:shield 1000.0)
                  (mk-u 9702 'nexus 62.5 32.5 #:hp 1000.0 #:shield 1000.0)
                  (mk-u 9703 'pylon 36.0 34.0 #:hp 200.0 #:shield 200.0)
                  (mk-u 9707 'pylon 36.0 38.0 #:hp 200.0 #:shield 200.0)
                  (mk-u 9708 'assimilator 28.0 36.0 #:hp 450.0 #:shield 450.0)
                  (mk-u 9709 'assimilator 36.0 28.0 #:hp 450.0 #:shield 450.0)
                  (mk-u 9704 'cybernetics-core 38.0 34.0 #:hp 550.0 #:shield 550.0)
                  (mk-u 9705 'twilight-council 40.0 34.0 #:hp 500.0 #:shield 500.0)
                  (mk-u 9706 'robotics-facility 42.0 34.0 #:hp 450.0 #:shield 450.0))
            (for/list ([i (in-range 8)]) (mk-u (+ 9710 i) 'gateway (+ 44.0 (* 2.0 i)) 36.0 #:hp 500.0 #:shield 500.0))))
  (define g8-units
    (for/list ([i (in-range 42)]) (mk-u (+ 9730 i) 'probe (+ 29.0 (* 0.2 (modulo i 8))) (+ 31.0 (* 0.2 (quotient i 8))) #:hp 20.0 #:shield 20.0)))
  (define acts-8g-sup
    (hash-ref (step-live-bot-runtime!
               rt-8g
               (mk-live-obs #:race 'Protoss #:enemy-race 'Zerg #:frame 7200
                            #:minerals 220 #:gas 0 #:supply-used 60 #:supply-cap 70
                            #:ally-buildings g8-bldgs #:ally-units g8-units
                            #:researched-upgrades '(warp-gate-research charge)))
              'actions '()))
  (define built-8g-pylon?
    (ormap (lambda (a) (and (pair? a) (eq? (car a) 'build) (eq? (second a) 'pylon))) acts-8g-sup))
  (define trained-committed-zealot?
    (ormap (lambda (a) (and (pair? a) (eq? (car a) 'train) (eq? (second a) 'zealot))) acts-8g-sup))
  (check-test "T5-cheese-save-cancel-all-bldgs-8gate-sup-thresh-and-committed-chargelots"
              (and canceled-py? (not rebuilt-proxy-py-during-cd?) built-8g-pylon? trained-committed-zealot?)
              (format "canceledPy=~a rebuiltDuringCd=~a py8g=~a zealot8g=~a"
                      canceled-py? rebuilt-proxy-py-during-cd? built-8g-pylon? trained-committed-zealot?)))

;; -----------------------------------------------------------------------------
;; T6a: Loop 89B (`#3128`) Zerg Anti-Tank Spire Unlock & Viper 100M/200G Reserve
;; -----------------------------------------------------------------------------
(let ()
  ;; (1) 3-base Zerg vs Terran with 3 sieged Tanks + ready Hydralisk Den unlocks Spire (not blocked by Terran gate or defer-spire-for-hydra?)
  (define rt-sp (make-live-bot-runtime #:bot-name 'Mothman-Z #:race 'Zerg))
  (define z-bldgs-sp
    (list (mk-u 9801 'lair 32.5 32.5 #:hp 2000.0)
          (mk-u 9802 'hatchery 62.5 32.5 #:hp 1500.0)
          (mk-u 9803 'hatchery 32.5 62.5 #:hp 1500.0)
          (mk-u 9804 'spawning-pool 36.0 34.0 #:hp 1000.0)
          (mk-u 9805 'roach-warren 38.0 34.0 #:hp 850.0)
          (mk-u 9806 'hydralisk-den 40.0 34.0 #:hp 850.0)
          (mk-u 9807 'infestation-pit 42.0 34.0 #:hp 450.0 #:max-hp 850.0 #:build-progress 0.5)
          (mk-u 9808 'evolution-chamber 44.0 34.0 #:hp 750.0)
          (mk-u 9809 'evolution-chamber 46.0 34.0 #:hp 750.0)
          (mk-u 9880 'baneling-nest 48.0 34.0 #:hp 850.0)
          (mk-u 9881 'extractor 28.0 34.0 #:hp 500.0)
          (mk-u 9882 'extractor 34.0 28.0 #:hp 500.0)
          (mk-u 9883 'extractor 60.0 36.0 #:hp 500.0)
          (mk-u 9884 'extractor 64.0 28.0 #:hp 500.0)
          (mk-u 9885 'extractor 36.0 60.0 #:hp 500.0)
          (mk-u 9886 'extractor 28.0 64.0 #:hp 500.0)))
  (define z-units-sp
    (append (for/list ([i (in-range 54)]) (mk-u (+ 9810 i) 'drone (+ 29.0 (* 0.2 (modulo i 8))) (+ 31.0 (* 0.2 (quotient i 8))) #:hp 40.0))
            (for/list ([i (in-range 4)]) (mk-u (+ 9865 i) 'queen (+ 33.0 (* 1.0 i)) 34.0 #:hp 175.0))
            (for/list ([i (in-range 14)]) (mk-u (+ 9870 i) 'roach (+ 48.0 (* 0.5 i)) 48.0 #:hp 145.0))
            (for/list ([i (in-range 8)]) (mk-u (+ 9890 i) 'hydralisk (+ 48.0 (* 0.5 i)) 50.0 #:hp 90.0))
            (list (mk-u 9748 'overseer 44.0 46.0 #:hp 200.0 #:flying #t)
                  (mk-u 9749 'overseer 46.0 46.0 #:hp 200.0 #:flying #t))
            (for/list ([i (in-range 16)]) (mk-u (+ 9750 i) 'overlord (+ 35.0 (* 0.5 i)) 35.0 #:hp 200.0 #:flying #t))))
  (define e-tanks
    (list (mk-u 9901 'siege-tank-sieged 105.0 105.0 #:hp 175.0)
          (mk-u 9902 'siege-tank-sieged 107.0 105.0 #:hp 175.0)
          (mk-u 9903 'siege-tank-sieged 109.0 105.0 #:hp 175.0)
          (mk-u 9904 'marine 104.0 104.0 #:hp 45.0)))
  (define e-bldgs-t (list (mk-u 9905 'command-center 136.0 136.0 #:hp 1500.0)))
  (define acts-sp
    (hash-ref (step-live-bot-runtime!
               rt-sp
               (mk-live-obs #:race 'Zerg #:enemy-race 'Terran #:frame 9400
                            #:minerals 450 #:gas 300 #:supply-used 112 #:supply-cap 170 #:army-supply 44
                            #:ally-buildings z-bldgs-sp #:ally-units z-units-sp
                            #:enemy-units e-tanks #:enemy-buildings e-bldgs-t
                            #:researched-upgrades '(metabolic-boost glial-reconstitution grooved-spines muscular-augments)))
              'actions '()))
  (define built-spire?
    (ormap (lambda (a) (and (pair? a) (eq? (car a) 'build) (eq? (second a) 'spire))) acts-sp))

  ;; (2) Hive ready with 0 Vipers vs 3 Tanks: at 250M/160G holds Roach/Hydra/Lurker so Viper 100M/200G gas isn't drained; at 250M/210G trains Viper!
  (define rt-vp (make-live-bot-runtime #:bot-name 'Mothman-Z #:race 'Zerg))
  (define z-bldgs-vp
    (list (mk-u 9911 'hive 32.5 32.5 #:hp 2500.0)
          (mk-u 9912 'hatchery 62.5 32.5 #:hp 1500.0)
          (mk-u 9913 'hatchery 32.5 62.5 #:hp 1500.0)
          (mk-u 9914 'spawning-pool 36.0 34.0 #:hp 1000.0)
          (mk-u 9915 'roach-warren 38.0 34.0 #:hp 850.0)
          (mk-u 9916 'hydralisk-den 40.0 34.0 #:hp 850.0)
          (mk-u 9917 'lurker-den 42.0 34.0 #:hp 850.0)
          (mk-u 9918 'infestation-pit 44.0 34.0 #:hp 850.0)
          (mk-u 9919 'greater-spire 46.0 34.0 #:hp 1000.0)
          (mk-u 9931 'ultralisk-cavern 48.0 34.0 #:hp 850.0)
          (mk-u 9932 'spine-crawler 60.0 34.0 #:hp 300.0)))
  (define z-units-vp
    (append z-units-sp
            (for/list ([i (in-range 4)]) (mk-u (+ 9920 i) 'larva (+ 32.0 (* 0.3 i)) 34.0 #:hp 25.0))))
  (define obs-vp-hold
    (mk-live-obs #:race 'Zerg #:enemy-race 'Terran #:frame 11200
                 #:minerals 250 #:gas 160 #:supply-used 116 #:supply-cap 170 #:army-supply 44
                 #:ally-buildings z-bldgs-vp #:ally-units z-units-vp
                 #:enemy-units e-tanks #:enemy-buildings e-bldgs-t
                 #:researched-upgrades '(metabolic-boost glial-reconstitution grooved-spines muscular-augments adaptive-talons seismic-spines zergling-attackspeed chitinous-plating anabolic-synthesis)))
  (define acts-vp-hold (hash-ref (step-live-bot-runtime! rt-vp obs-vp-hold) 'actions '()))
  (define drained-viper-gas?
    (ormap (lambda (a)
             (and (pair? a)
                  (or (and (eq? (car a) 'morph) (eq? (second a) 'lurker))
                      (and (eq? (car a) 'train) (memq (second a) '(roach hydralisk infestor))))))
           acts-vp-hold))
  (define acts-vp-go
    (hash-ref (step-live-bot-runtime! rt-vp (hash-set* obs-vp-hold 'frame 11216 'minerals 250 'gas 210))
              'actions '()))
  (define trained-viper?
    (ormap (lambda (a) (and (pair? a) (eq? (car a) 'train) (eq? (second a) 'viper))) acts-vp-go))
  (check-test "T6a-zerg-anti-tank-spire-unlock-and-viper-100m-200g-reserve"
              (and built-spire? (not drained-viper-gas?) trained-viper?)
              (format "spire?=~a drainedGas?=~a trainedViper?=~a actsSp=~v actsVpGo=~v"
                      built-spire? drained-viper-gas? trained-viper?
                      (filter (lambda (a) (and (pair? a) (memq (car a) '(build morph train research expand)))) acts-sp)
                      (filter (lambda (a) (and (pair? a) (memq (car a) '(build morph train research expand)))) acts-vp-go))))

;; -----------------------------------------------------------------------------
;; T6b: Loop 89B (`#3128`) Version C Cloak Detection (T/P/Z)
;; -----------------------------------------------------------------------------
(let ()
  ;; (1) Terran cheese vs Banshee: OC@65e holds MULE (reserves 50e for scan), OC@105e calls MULE; builds E-Bay -> Missile Turret!
  (define rt-tc (make-live-bot-runtime #:bot-name 'Mothman-TC #:race 'Terran
                                       #:cheese-mode? #t #:cheese-profile 'tvp-1base-2gas-cyclone))
  (define tc-mineral (list (hash 'id 9940 'type 'mineral-field 'x 27.0 'y 32.5 'hp 10000.0)))
  (define tc-obs-65
    (hash-set
     (mk-live-obs #:race 'Terran #:enemy-race 'Terran #:frame 4500
                  #:minerals 250 #:gas 50 #:supply-used 24 #:supply-cap 39
                  #:ally-buildings (list (hash-set (mk-u 9941 'orbital-command 32.5 32.5 #:hp 1500.0) 'energy 65.0)
                                         (mk-u 9942 'barracks 37.0 34.0 #:hp 1000.0)
                                         (mk-u 9943 'factory 41.0 34.0 #:hp 1250.0))
                  #:ally-units (for/list ([i (in-range 18)]) (mk-u (+ 9950 i) 'scv (+ 29.0 (* 0.2 i)) 32.5 #:hp 45.0))
                  #:enemy-units (list (hash-set* (mk-u 9970 'banshee 44.0 36.0 #:hp 140.0 #:flying #t) 'cloaked #t)))
     'mineral-patches tc-mineral))
  (define acts-tc-65 (hash-ref (step-live-bot-runtime! rt-tc tc-obs-65) 'actions '()))
  (define mule-at-65? (ormap (lambda (a) (and (pair? a) (eq? (car a) 'cast-spell) (eq? (third a) 'calldown-mule))) acts-tc-65))
  (define built-ebay? (ormap (lambda (a) (and (pair? a) (eq? (car a) 'build) (eq? (second a) 'engineering-bay))) acts-tc-65))
  (define tc-obs-105
    (hash-set* tc-obs-65 'frame 4560 'minerals 250
               'ally-buildings (list (hash-set (mk-u 9941 'orbital-command 32.5 32.5 #:hp 1500.0) 'energy 105.0)
                                     (mk-u 9942 'barracks 37.0 34.0 #:hp 1000.0)
                                     (mk-u 9943 'factory 41.0 34.0 #:hp 1250.0)
                                     (mk-u 9944 'engineering-bay 36.0 38.0 #:hp 850.0))))
  (define acts-tc-105 (hash-ref (step-live-bot-runtime! rt-tc tc-obs-105) 'actions '()))
  (define mule-at-105? (ormap (lambda (a) (and (pair? a) (eq? (car a) 'cast-spell) (eq? (third a) 'calldown-mule))) acts-tc-105))
  (define built-turret? (ormap (lambda (a) (and (pair? a) (eq? (car a) 'build) (eq? (second a) 'missile-turret))) acts-tc-105))

  ;; (2) Protoss cheese vs Banshee: ready Robo trains Observer #1 FIRST ahead of Warp Prism; 0 Robo + ready Cyber builds Robo!
  (define rt-pc (make-live-bot-runtime #:bot-name 'Mothman-PC #:race 'Protoss
                                       #:cheese-mode? #t #:cheese-profile 'pvz-32p-8gate-chargelot-prism))
  (define pc-obs-robo
    (mk-live-obs #:race 'Protoss #:enemy-race 'Terran #:frame 5400
                 #:minerals 275 #:gas 100 #:supply-used 42 #:supply-cap 70
                 #:ally-buildings (list (mk-u 10001 'nexus 32.5 32.5 #:hp 1000.0 #:shield 1000.0)
                                        (mk-u 10002 'pylon 36.0 34.0 #:hp 200.0 #:shield 200.0)
                                        (mk-u 10003 'gateway 39.0 34.0 #:hp 500.0 #:shield 500.0)
                                        (mk-u 10004 'cybernetics-core 41.0 34.0 #:hp 550.0 #:shield 550.0)
                                        (mk-u 10005 'robotics-facility 43.0 34.0 #:hp 450.0 #:shield 450.0))
                 #:ally-units (for/list ([i (in-range 28)]) (mk-u (+ 10010 i) 'probe (+ 29.0 (* 0.2 (modulo i 8))) (+ 31.0 (* 0.2 (quotient i 8))) #:hp 20.0 #:shield 20.0))
                 #:enemy-units (list (hash-set* (mk-u 10070 'banshee 62.0 42.0 #:hp 140.0 #:flying #t) 'cloaked #t))))
  (define acts-pc-obs (hash-ref (step-live-bot-runtime! rt-pc pc-obs-robo) 'actions '()))
  (define trained-obs? (ormap (lambda (a) (equal? a '(train observer))) acts-pc-obs))
  (define trained-wp-instead? (ormap (lambda (a) (equal? a '(train warp-prism))) acts-pc-obs))
  (define rt-pc2 (make-live-bot-runtime #:bot-name 'Mothman-PC #:race 'Protoss
                                        #:cheese-mode? #t #:cheese-profile 'pvt-proxy-4gate-zealot-stalker))
  (define acts-pc-norobo
    (hash-ref (step-live-bot-runtime!
               rt-pc2
               (hash-set pc-obs-robo 'ally-buildings
                         (list (mk-u 10001 'nexus 32.5 32.5 #:hp 1000.0 #:shield 1000.0)
                               (mk-u 10002 'pylon 36.0 34.0 #:hp 200.0 #:shield 200.0)
                               (mk-u 10003 'gateway 39.0 34.0 #:hp 500.0 #:shield 500.0)
                               (mk-u 10004 'cybernetics-core 41.0 34.0 #:hp 550.0 #:shield 550.0))))
              'actions '()))
  (define built-robo? (ormap (lambda (a) (and (pair? a) (eq? (car a) 'build) (eq? (second a) 'robotics-facility))) acts-pc-norobo))

  ;; (3) Zerg cheese vs Banshee: ready Pool builds Spore Crawler + ready Lair morphs Overseer!
  (define rt-zc (make-live-bot-runtime #:bot-name 'Mothman-ZC #:race 'Zerg
                                       #:cheese-mode? #t #:cheese-profile 'zvt-42d-queen-ling-nydus))
  (define acts-zc
    (hash-ref (step-live-bot-runtime!
               rt-zc
               (mk-live-obs #:race 'Zerg #:enemy-race 'Terran #:frame 5400
                            #:minerals 250 #:gas 100 #:supply-used 44 #:supply-cap 70
                            #:ally-buildings (list (mk-u 10101 'lair 32.5 32.5 #:hp 2000.0)
                                                   (mk-u 10102 'spawning-pool 36.0 34.0 #:hp 1000.0))
                            #:ally-units (append (for/list ([i (in-range 32)]) (mk-u (+ 10110 i) 'drone (+ 29.0 (* 0.2 (modulo i 8))) (+ 31.0 (* 0.2 (quotient i 8))) #:hp 40.0))
                                                 (list (mk-u 10150 'overlord 35.0 35.0 #:hp 200.0 #:flying #t)))
                            #:enemy-units (list (hash-set* (mk-u 10170 'banshee 44.0 36.0 #:hp 140.0 #:flying #t) 'cloaked #t))))
              'actions '()))
  (define built-spore? (ormap (lambda (a) (and (pair? a) (eq? (car a) 'build) (eq? (second a) 'spore-crawler))) acts-zc))
  (define morphed-ov? (ormap (lambda (a) (and (pair? a) (eq? (car a) 'morph) (eq? (second a) 'overseer))) acts-zc))

  (check-test "T6b-version-c-cloak-detection-terran-protoss-zerg"
              (and (not mule-at-65?) built-ebay? mule-at-105? built-turret?
                   trained-obs? (not trained-wp-instead?) built-robo?
                   built-spore? morphed-ov?)
              (format "m65=~a ebay=~a m105=~a turr=~a obs=~a wp=~a robo=~a spore=~a ov=~a"
                      mule-at-65? built-ebay? mule-at-105? built-turret?
                      trained-obs? trained-wp-instead? built-robo? built-spore? morphed-ov?)))

;; -----------------------------------------------------------------------------
;; T6c: Loop 89B (`#3128`) Version C Enemy-Home-Cheese / Cannon-Rush Abort
;; -----------------------------------------------------------------------------
(let ()
  (define base-tc-bldgs (list (mk-u 10201 'command-center 32.5 32.5 #:hp 1500.0)
                              (mk-u 10202 'barracks 37.0 34.0 #:hp 1000.0)))
  (define scvs-16 (for/list ([i (in-range 16)]) (mk-u (+ 10210 i) 'scv (+ 29.0 (* 0.2 i)) 32.5 #:hp 45.0)))
  ;; (1) Enemy Photon Cannon <= 38t of own main at 100s -> immediate fallback!
  (define rt-cr (make-live-bot-runtime #:bot-name 'Mothman-TC #:race 'Terran
                                       #:cheese-mode? #t #:cheese-profile 'tvp-1base-2gas-cyclone))
  (step-live-bot-runtime!
   rt-cr
   (mk-live-obs #:race 'Terran #:enemy-race 'Protoss #:frame 2240
                #:minerals 200 #:gas 50 #:supply-used 18 #:supply-cap 23
                #:ally-buildings base-tc-bldgs #:ally-units scvs-16
                #:enemy-buildings (list (mk-u 10250 'photon-cannon 46.0 36.0 #:hp 150.0 #:shield 150.0))))
  (define cr-aborted? (and (eq? (rt-cheese-phase rt-cr) 'fallback) (not (cheese-mode-active? rt-cr))))

  ;; (2) Negative guard: enemy Photon Cannon at enemy base (140, 140) does NOT abort cheese!
  (define rt-far (make-live-bot-runtime #:bot-name 'Mothman-TC #:race 'Terran
                                        #:cheese-mode? #t #:cheese-profile 'tvp-1base-2gas-cyclone))
  (step-live-bot-runtime!
   rt-far
   (mk-live-obs #:race 'Terran #:enemy-race 'Protoss #:frame 2240
                #:minerals 200 #:gas 50 #:supply-used 18 #:supply-cap 23
                #:ally-buildings base-tc-bldgs #:ally-units scvs-16
                #:enemy-buildings (list (mk-u 10251 'photon-cannon 140.0 140.0 #:hp 150.0 #:shield 150.0))))
  (define far-stayed-active? (cheese-mode-active? rt-far))

  ;; (3) 2 enemy Pylons <= 38t of own natural at 100s -> immediate fallback!
  (define rt-py2 (make-live-bot-runtime #:bot-name 'Mothman-TC #:race 'Terran
                                        #:cheese-mode? #t #:cheese-profile 'tvp-1base-2gas-cyclone))
  (step-live-bot-runtime!
   rt-py2
   (mk-live-obs #:race 'Terran #:enemy-race 'Protoss #:frame 2240
                #:minerals 200 #:gas 50 #:supply-used 18 #:supply-cap 23
                #:ally-buildings base-tc-bldgs #:ally-units scvs-16
                #:enemy-buildings (list (mk-u 10252 'pylon 56.0 34.0 #:hp 200.0 #:shield 200.0)
                                        (mk-u 10253 'pylon 58.0 36.0 #:hp 200.0 #:shield 200.0))))
  (define py2-aborted? (and (eq? (rt-cheese-phase rt-py2) 'fallback) (not (cheese-mode-active? rt-py2))))

  ;; (4) Severe home worker collapse (>= 90s, <= 10 workers, army-val < 400) -> immediate fallback!
  (define rt-wc (make-live-bot-runtime #:bot-name 'Mothman-TC #:race 'Terran
                                       #:cheese-mode? #t #:cheese-profile 'tvp-1base-2gas-cyclone))
  (step-live-bot-runtime!
   rt-wc
   (mk-live-obs #:race 'Terran #:enemy-race 'Protoss #:frame 2240
                #:minerals 200 #:gas 50 #:supply-used 8 #:supply-cap 23
                #:ally-buildings base-tc-bldgs
                #:ally-units (for/list ([i (in-range 8)]) (mk-u (+ 10260 i) 'scv (+ 29.0 (* 0.2 i)) 32.5 #:hp 45.0))))
  (define wc-aborted? (and (eq? (rt-cheese-phase rt-wc) 'fallback) (not (cheese-mode-active? rt-wc))))

  (check-test "T6c-version-c-enemy-home-cheese-cannon-rush-and-worker-collapse-abort"
              (and cr-aborted? far-stayed-active? py2-aborted? wc-aborted?)
              (format "crAbort=~a farActive=~a py2Abort=~a wcAbort=~a"
                      cr-aborted? far-stayed-active? py2-aborted? wc-aborted?)))

;; -----------------------------------------------------------------------------
;; T7: Loop 90 Wave 1 Runtime Perception Migration (L2 P2..6, Terran L2, L34 P4a/4b)
;; -----------------------------------------------------------------------------
(let ()
  ;; T7a: L2 Phase 1/4/6 via `fp-dying-in-progress-bldgs` + `fp-pad-contest-metrics` + `fp-threat-summary`
  (define rt-p6 (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss))
  (define acts-p6
    (hash-ref
     (step-live-bot-runtime!
      rt-p6
      (mk-live-obs #:race 'Protoss #:enemy-race 'Protoss #:frame 4032
                   #:minerals 450 #:gas 150 #:supply-used 34 #:supply-cap 54 #:army-supply 12
                   #:ally-buildings (list (mk-u 11001 'nexus 32.5 32.5 #:hp 1000.0 #:shield 1000.0)
                                          (mk-u 11002 'pylon 36.0 34.0 #:hp 200.0 #:shield 200.0)
                                          (mk-u 11003 'gateway 39.0 34.0 #:hp 500.0 #:shield 500.0)
                                          (mk-u 11004 'cybernetics-core 41.0 34.0 #:hp 550.0 #:shield 550.0)
                                          (mk-u 11005 'robotics-facility 43.0 34.0 #:hp 450.0 #:shield 450.0)
                                          ;; Critically damaged in-progress Twilight Council under Stalker fire -> cancels!
                                          (mk-u 11006 'twilight-council 46.0 34.0 #:hp 15.0 #:max-hp 500.0 #:shield 0.0 #:max-shield 500.0 #:build-progress 0.45)
                                          ;; Healthy in-progress Forge -> must NOT cancel!
                                          (mk-u 11007 'forge 34.0 38.0 #:hp 260.0 #:max-hp 400.0 #:shield 260.0 #:max-shield 400.0 #:build-progress 0.45))
                   #:ally-units (append (for/list ([i (in-range 22)]) (mk-u (+ 11010 i) 'probe (+ 29.0 (* 0.2 (modulo i 8))) (+ 31.0 (* 0.2 (quotient i 8))) #:hp 20.0 #:shield 20.0))
                                        (list (mk-u 11040 'observer 35.0 35.0 #:hp 40.0 #:shield 20.0 #:flying #t)
                                              (mk-u 11041 'observer 65.0 65.0 #:hp 40.0 #:shield 20.0 #:flying #t)))
                   #:enemy-units (list (mk-u 11080 'stalker 50.0 34.0 #:hp 80.0 #:shield 80.0))
                   #:enemy-buildings (list (mk-u 11090 'dark-shrine 136.0 136.0 #:hp 500.0 #:shield 500.0)
                                           (mk-u 11091 'photon-cannon 62.5 32.5 #:hp 150.0 #:shield 150.0))))
     'actions '()))
  (define fp-p6 (rt-frame-perception rt-p6))
  (define canceled-tc? (ormap (lambda (a) (and (pair? a) (eq? (car a) 'cancel) (= (second a) 11006))) acts-p6))
  (define canceled-forge? (ormap (lambda (a) (and (pair? a) (eq? (car a) 'cancel) (= (second a) 11007))) acts-p6))
  (define hijacked-obs-scout? (ormap (lambda (a) (and (pair? a) (eq? (car a) 'periodic-scout) (memv (second a) '(11040 11041)))) acts-p6))
  (check-test "T7a-l90w1-l2-dying-bldg-cancel-pad-contest-and-cloak-threat-observer-hold"
              (and (frame-perception? fp-p6)
                   (threat-summary-cloak? (fp-threat-summary fp-p6))
                   (fp-pad-contested? fp-p6 62.5 32.5 11.5)
                   canceled-tc?
                   (not canceled-forge?)
                   (not hijacked-obs-scout?))
              (format "cloak=~a pad=~a cTC=~a cForge=~a obsScout=~a"
                      (and (frame-perception? fp-p6) (threat-summary-cloak? (fp-threat-summary fp-p6)))
                      (and (frame-perception? fp-p6) (fp-pad-contested? fp-p6 62.5 32.5 11.5))
                      canceled-tc? canceled-forge? hijacked-obs-scout?))

  ;; T7b: Terran L2 ramp Supply Depot raise/lower via `enemy-ground-grid` & `ally-ground-grid`
  (define rt-td (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define td-base-bldgs
    (list (mk-u 11201 'orbital-command 32.5 32.5 #:hp 1500.0)
          (mk-u 11202 'barracks 42.0 34.0 #:hp 1000.0)))
  (define td-scvs (for/list ([i (in-range 16)]) (mk-u (+ 11210 i) 'scv (+ 29.0 (* 0.2 i)) 32.5 #:hp 45.0)))
  ;; Lowered depot at (45, 35) with approaching enemy Zergling at (54, 35) (9t <= 16t) -> raises!
  (define acts-raise
    (hash-ref (step-live-bot-runtime!
               rt-td
               (mk-live-obs #:race 'Terran #:enemy-race 'Zerg #:frame 2200
                            #:ally-buildings (cons (mk-u 11203 'supply-depot-lowered 45.0 35.0 #:hp 400.0) td-base-bldgs)
                            #:ally-units td-scvs
                            #:enemy-units (list (mk-u 11280 'zergling 54.0 35.0 #:hp 35.0))))
              'actions '()))
  ;; Raised depot at (45, 35) with transiting Marine at (43.5, 35) and Zergling far away at (120, 120) -> lowers!
  (define acts-lower
    (hash-ref (step-live-bot-runtime!
               rt-td
               (mk-live-obs #:race 'Terran #:enemy-race 'Zerg #:frame 2240
                            #:ally-buildings (cons (mk-u 11203 'supply-depot 45.0 35.0 #:hp 400.0) td-base-bldgs)
                            #:ally-units (cons (mk-u 11250 'marine 43.5 35.0 #:hp 45.0) td-scvs)
                            #:enemy-units (list (mk-u 11280 'zergling 120.0 120.0 #:hp 35.0))))
              'actions '()))
  (define raised-depot? (ormap (lambda (a) (and (pair? a) (eq? (car a) 'cast-spell) (= (second a) 11203) (eq? (third a) 'morph-supply-depot-raise))) acts-raise))
  (define lowered-depot? (ormap (lambda (a) (and (pair? a) (eq? (car a) 'cast-spell) (= (second a) 11203) (eq? (third a) 'morph-supply-depot-lower))) acts-lower))
  (check-test "T7b-l90w1-terran-l2-depot-door-spatial-grid-raise-and-lower"
              (and raised-depot? lowered-depot?)
              (format "raised=~a lowered=~a" raised-depot? lowered-depot?))

  ;; T7c: L34 phase4a/4b Widow Mine lock-on split (`fp-ally-unit-by-tag` + `ally-all-grid`)
  ;;      and Baneling light pre-split (`enemy-ground-grid` `fp-grid-nearest`)
  (define rt-hz (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss #:skip-build-order? #t))
  (define acts-wm
    (hash-ref (step-live-bot-runtime!
               rt-hz
               (mk-live-obs #:race 'Protoss #:enemy-race 'Terran #:frame 500
                            #:ally-units (list (mk-u 11301 'zealot 70.0 70.0 #:hp 100.0 #:shield 50.0)
                                               (mk-u 11302 'zealot 71.2 70.0 #:hp 100.0 #:shield 50.0)
                                               (mk-u 11303 'zealot 85.0 85.0 #:hp 100.0 #:shield 50.0))
                            #:enemy-units (list (hash-set* (mk-u 11390 'widow-mine-burrowed 73.0 70.0 #:hp 90.0)
                                                           'engaged-target-tag 11301 'cloak 2))))
              'actions '()))
  (define wm-split-11301? (ormap (lambda (a) (and (pair? a) (eq? (car a) 'kite) (= (second a) 11301))) acts-wm))
  (define wm-split-11302? (ormap (lambda (a) (and (pair? a) (eq? (car a) 'kite) (= (second a) 11302))) acts-wm))
  (define wm-split-11303? (ormap (lambda (a) (and (pair? a) (eq? (car a) 'kite) (= (second a) 11303))) acts-wm))
  (define rt-bn (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran #:skip-build-order? #t))
  (define acts-bn
    (hash-ref (step-live-bot-runtime!
               rt-bn
               (mk-live-obs #:race 'Terran #:enemy-race 'Zerg #:frame 500
                            #:ally-units (list (mk-u 11401 'marine 70.0 70.0 #:hp 45.0))
                            #:enemy-units (list (mk-u 11490 'baneling 73.0 70.0 #:hp 30.0))))
              'actions '()))
  (define bn-split-11401? (ormap (lambda (a) (and (pair? a) (eq? (car a) 'kite) (= (second a) 11401))) acts-bn))
  (check-test "T7c-l90w1-l34-phase4a-wm-lock-split-and-phase4b-baneling-grid-split"
              (and wm-split-11301? wm-split-11302? (not wm-split-11303?) bn-split-11401?)
              (format "wm1=~a wm2=~a wm3=~a bn1=~a" wm-split-11301? wm-split-11302? wm-split-11303? bn-split-11401?)))

;; -----------------------------------------------------------------------------
;; T8: Pure >= 8-Worker Rush Clump & Surround (No Outer-Ramp 16t Trickle Pull)
;; -----------------------------------------------------------------------------
(let ()
  (define (worker-attack-acts acts)
    (filter (lambda (a) (and (pair? a) (memq (car a) '(pull-workers-attack worker-drill-stack-attack attack attack-pos)))) acts))
  (define (worker-attack-count acts)
    (for/sum ([a (in-list (worker-attack-acts acts))])
      (if (and (>= (length a) 2) (list? (second a))) (length (second a)) 1)))
  (define (worker-recall-act? acts wid)
    (ormap (lambda (a) (and (pair? a) (memq (car a) '(mineral-walk move)) (= (second a) wid))) acts))
  ;; (a) Terran with 14 SCVs near CC (32.5,32.5) + 1 stray SCV at 13t + uncompleted outer ramp
  ;;     Depot at 16t (48.5,32.5) under attack by 12 Drones at 16t: MUST NOT trickle SCVs out to 16t,
  ;;     AND MUST mineral-walk recall stray SCV (> 8.5t) back to TH clump!
  (define rt-t (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define scvs-clump
    (cons (mk-u 12199 'scv 45.5 32.5 #:hp 45.0)
          (for/list ([i (in-range 14)])
            (mk-u (+ 12100 i) 'scv (+ 29.0 (* 0.25 (modulo i 5))) (+ 31.5 (* 0.25 (quotient i 5))) #:hp 45.0))))
  (define drones-12-ramp
    (for/list ([i (in-range 12)])
      (mk-u (+ 12900 i) 'drone (+ 48.0 (* 0.2 (modulo i 4))) (+ 31.8 (* 0.2 (quotient i 4))) #:hp 40.0)))
  (define acts-t-ramp
    (step-layer2-economy!
     rt-t
     (mk-live-obs #:race 'Terran #:enemy-race 'Zerg #:frame 1080
                  #:minerals 80 #:gas 0 #:supply-used 15 #:supply-cap 15 #:army-supply 0
                  #:mineral-harvesters 14 #:vespene-harvesters 0
                  #:ally-buildings (list (mk-u 12001 'command-center 32.5 32.5 #:hp 1500.0)
                                         (mk-u 12002 'supply-depot 48.5 32.5 #:hp 220.0 #:max-hp 400.0 #:build-progress 0.65))
                  #:ally-units scvs-clump #:enemy-units drones-12-ramp)))
  (define t-no-ramp-trickle? (null? (worker-attack-acts acts-t-ramp)))
  (define t-recalled-stray? (worker-recall-act? acts-t-ramp 12199))
  ;; (b) Protoss with 14 Probes near Nexus + 1 stray Probe at 13t + uncompleted outer ramp Pylon at 16t
  ;;     under attack by 12 Drones: MUST stay clumped near Nexus and mineral-walk recall stray Probe!
  (define rt-p (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss))
  (define probes-clump
    (cons (mk-u 12299 'probe 45.5 32.5 #:hp 20.0 #:shield 20.0)
          (for/list ([i (in-range 14)])
            (mk-u (+ 12200 i) 'probe (+ 29.0 (* 0.25 (modulo i 5))) (+ 31.5 (* 0.25 (quotient i 5))) #:hp 20.0 #:shield 20.0))))
  (define acts-p-ramp
    (step-layer2-economy!
     rt-p
     (mk-live-obs #:race 'Protoss #:enemy-race 'Zerg #:frame 1080
                  #:minerals 80 #:gas 0 #:supply-used 15 #:supply-cap 15 #:army-supply 0
                  #:mineral-harvesters 14 #:vespene-harvesters 0
                  #:ally-buildings (list (mk-u 12011 'nexus 32.5 32.5 #:hp 1000.0 #:shield 1000.0)
                                         (mk-u 12012 'pylon 48.5 32.5 #:hp 120.0 #:max-hp 200.0 #:shield 40.0 #:max-shield 200.0 #:build-progress 0.65))
                  #:ally-units probes-clump #:enemy-units drones-12-ramp)))
  (define p-no-ramp-trickle? (null? (worker-attack-acts acts-p-ramp)))
  (define p-recalled-stray? (worker-recall-act? acts-p-ramp 12299))
  ;; (c) Once the 12 Drones enter <= 6.5t of TH (38.0,32.5), clumped workers engage together!
  (define drones-12-th
    (for/list ([i (in-range 12)])
      (mk-u (+ 12900 i) 'drone (+ 37.5 (* 0.2 (modulo i 4))) (+ 31.8 (* 0.2 (quotient i 4))) #:hp 40.0)))
  (define acts-t-engage
    (step-layer2-economy!
     rt-t
     (mk-live-obs #:race 'Terran #:enemy-race 'Zerg #:frame 1120
                  #:minerals 100 #:gas 0 #:supply-used 15 #:supply-cap 15 #:army-supply 0
                  #:mineral-harvesters 14 #:vespene-harvesters 0
                  #:ally-buildings (list (mk-u 12001 'command-center 32.5 32.5 #:hp 1500.0))
                  #:ally-units (cdr scvs-clump) #:enemy-units drones-12-th)))
  (define t-engages-near-th? (>= (worker-attack-count acts-t-engage) 12))
  (check-test "T8-pure-worker-rush-suppresses-outer-ramp-chase-and-clumps-near-th"
              (and t-no-ramp-trickle? t-recalled-stray? p-no-ramp-trickle? p-recalled-stray? t-engages-near-th?)
              (format "tNoTrickle=~a tRecall=~a pNoTrickle=~a pRecall=~a tEngageCnt=~a"
                      t-no-ramp-trickle? t-recalled-stray? p-no-ramp-trickle? p-recalled-stray? (worker-attack-count acts-t-engage))))

;; -----------------------------------------------------------------------------
;; T9: Terran Confirmed Cloak on Bare Starport #1 Builds Starport-TechLab for Raven
;; -----------------------------------------------------------------------------
(let ()
  (define (has-build-sym? acts sym)
    (ormap (lambda (a) (and (pair? a) (eq? (car a) 'build) (eq? (second a) sym))) acts))
  (define bldgs-bare-sp1
    (list (mk-u 13001 'orbital-command 32.5 32.5 #:hp 1500.0 #:order-count 1)
          (mk-u 13002 'orbital-command 62.5 32.5 #:hp 1500.0 #:order-count 1)
          (mk-u 13003 'supply-depot 38.0 30.0 #:hp 400.0)
          (mk-u 13004 'supply-depot 40.0 30.0 #:hp 400.0)
          (mk-u 13005 'barracks 42.0 34.0 #:hp 1000.0 #:order-count 1)
          (mk-u 13006 'factory 46.0 34.0 #:hp 1250.0 #:order-count 1 #:add-on-tag 13007 #:addon 'techlab)
          (mk-u 13007 'factory-techlab 48.5 33.5 #:hp 400.0)
          (mk-u 13008 'starport 52.0 34.0 #:hp 1300.0)
          (mk-u 13009 'engineering-bay 38.0 38.0 #:hp 850.0 #:order-count 1)
          (mk-u 13010 'missile-turret 30.0 34.0 #:hp 250.0)
          (mk-u 13011 'missile-turret 60.0 34.0 #:hp 250.0)
          (mk-u 13012 'refinery 28.5 36.5 #:hp 500.0)
          (mk-u 13013 'refinery 36.5 28.5 #:hp 500.0)))
  (define units-bare-sp1
    (append (for/list ([i (in-range 30)])
              (mk-u (+ 13100 i) 'scv 29.0 (+ 28.0 (* 0.2 i)) #:hp 45.0))
            (for/list ([i (in-range 10)])
              (mk-u (+ 13140 i) 'marine 52.0 (+ 28.0 (* 0.35 i)) #:hp 45.0))))
  ;; (a) Confirmed enemy DTs with 1 bare Starport, 0 Reactors, 0 Vikings, 0 Ravens -> MUST build starport-techlab (NOT starport-reactor)!
  (define rt-dt (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define obs-dt
    (mk-live-obs #:race 'Terran #:enemy-race 'Protoss #:frame 6000
                 #:minerals 200 #:gas 125 #:supply-used 42 #:supply-cap 78 #:army-supply 10
                 #:mineral-harvesters 24 #:vespene-harvesters 6
                 #:ally-buildings bldgs-bare-sp1 #:ally-units units-bare-sp1
                 #:enemy-units (list (mk-u 13901 'dark-templar 68.0 34.0 #:hp 40.0 #:shield 80.0 #:cloak 2)
                                     (mk-u 13902 'dark-templar 70.0 34.0 #:hp 40.0 #:shield 80.0 #:cloak 2))))
  (step-layer1-perception! rt-dt obs-dt)
  (define acts-dt (step-layer2-economy! rt-dt obs-dt))
  (define dt-builds-tl? (has-build-sym? acts-dt 'starport-techlab))
  (define dt-no-rx? (not (has-build-sym? acts-dt 'starport-reactor)))
  ;; (b) Immediate combat-air urgency (3 Banshees) on 1 bare Starport -> MUST NOT steal Starport #1 for TechLab ahead of Vikings/Reactor!
  (define rt-b3 (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define obs-b3
    (mk-live-obs #:race 'Terran #:enemy-race 'Terran #:frame 6000
                 #:minerals 200 #:gas 125 #:supply-used 42 #:supply-cap 78 #:army-supply 10
                 #:mineral-harvesters 24 #:vespene-harvesters 6
                 #:ally-buildings bldgs-bare-sp1 #:ally-units units-bare-sp1
                 #:enemy-units (list (mk-u 13911 'banshee 90.0 70.0 #:hp 140.0 #:flying #t)
                                     (mk-u 13912 'banshee 92.0 72.0 #:hp 140.0 #:flying #t)
                                     (mk-u 13913 'banshee 94.0 74.0 #:hp 140.0 #:flying #t))))
  (step-layer1-perception! rt-b3 obs-b3)
  (define acts-b3 (step-layer2-economy! rt-b3 obs-b3))
  (define b3-no-tl? (not (has-build-sym? acts-b3 'starport-techlab)))
  ;; (c) Burrowed Widow Mine on 1 bare Starport -> MUST NOT suppress Medivac #1 or divert Starport #1 to TechLab!
  (define rt-wm (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define obs-wm
    (mk-live-obs #:race 'Terran #:enemy-race 'Terran #:frame 6000
                 #:minerals 200 #:gas 125 #:supply-used 42 #:supply-cap 78 #:army-supply 10
                 #:mineral-harvesters 24 #:vespene-harvesters 6
                 #:ally-buildings bldgs-bare-sp1 #:ally-units units-bare-sp1
                 #:enemy-buildings (list (mk-u 13999 'command-center 120.0 120.0 #:hp 1500.0))
                 #:enemy-units (list (hash-set (mk-u 13921 'widow-mine-burrowed 88.0 64.0 #:hp 90.0 #:cloak 2) 'burrowed #t))))
  (step-layer1-perception! rt-wm obs-wm)
  (define acts-wm (step-layer2-economy! rt-wm obs-wm))
  (define wm-trains-medivac? (ormap (lambda (a) (and (pair? a) (eq? (car a) 'train) (eq? (second a) 'medivac))) acts-wm))
  (define wm-no-tl? (not (has-build-sym? acts-wm 'starport-techlab)))
  (check-test "T9-terran-confirmed-cloak-on-bare-starport-builds-techlab-for-raven"
              (and dt-builds-tl? dt-no-rx? b3-no-tl? wm-trains-medivac? wm-no-tl?)
              (format "dtTL=~a dtNoRx=~a b3NoTL=~a wmMed=~a wmNoTL=~a wmActs=~a"
                      dt-builds-tl? dt-no-rx? b3-no-tl? wm-trains-medivac? wm-no-tl?
                      (filter (lambda (a) (and (pair? a) (memq (car a) '(build train)))) acts-wm))))

;; -----------------------------------------------------------------------------
;; T10: Zerg ZvZ Brain-Scheduled Overseer Morphs Reliably (No 0-Overseer Stall)
;; -----------------------------------------------------------------------------
(let ()
  (define (has-morph-sym? acts sym)
    (ormap (lambda (a) (and (pair? a) (eq? (car a) 'morph) (eq? (second a) sym))) acts))
  (define rt-zvz (make-live-bot-runtime #:bot-name 'Mothman-Z #:race 'Zerg))
  (define z-bldgs
    (list (mk-u 14001 'lair 32.5 32.5 #:hp 2000.0 #:assigned-harvesters 16 #:ideal-harvesters 16)
          (mk-u 14002 'hatchery 62.5 32.5 #:hp 1500.0 #:assigned-harvesters 16 #:ideal-harvesters 16)
          (mk-u 14003 'hatchery 32.5 64.5 #:hp 1500.0 #:assigned-harvesters 8 #:ideal-harvesters 16)
          (mk-u 14004 'spawning-pool 36.0 36.0 #:hp 1000.0)
          (mk-u 14005 'roach-warren 38.0 34.0 #:hp 850.0)
          (mk-u 14006 'extractor 28.5 36.5 #:hp 500.0 #:assigned-harvesters 3 #:ideal-harvesters 3)
          (mk-u 14007 'extractor 36.5 28.5 #:hp 500.0 #:assigned-harvesters 3 #:ideal-harvesters 3)))
  (define z-units
    (append (for/list ([i (in-range 40)]) (mk-u (+ 14100 i) 'drone 29.0 (+ 28.0 (* 0.15 i)) #:hp 40.0))
            (for/list ([i (in-range 8)]) (mk-u (+ 14200 i) 'roach 46.0 (+ 30.0 (* 0.3 i)) #:hp 145.0))
            (list (mk-u 14301 'queen 34.0 32.0 #:hp 175.0)
                  (mk-u 14302 'queen 60.0 32.0 #:hp 175.0)
                  (mk-u 14303 'queen 34.0 62.0 #:hp 175.0)
                  (mk-u 14311 'overlord 35.0 35.0 #:hp 200.0 #:flying #t)
                  (mk-u 14312 'overlord 37.0 35.0 #:hp 200.0 #:flying #t)
                  (mk-u 14321 'larva 33.0 31.0 #:hp 25.0)
                  (mk-u 14322 'larva 33.5 31.0 #:hp 25.0))))
  ;; ZvZ with ready Lair, 3 Hatcheries, 60M/65G, 0 Overseers, enemy Queen/Overlord -> MUST morph Overseer #1!
  (define obs-zvz
    (mk-live-obs #:race 'Zerg #:enemy-race 'Zerg #:frame 6524
                 #:minerals 60 #:gas 65 #:supply-used 62 #:supply-cap 84 #:army-supply 16
                 #:mineral-harvesters 34 #:vespene-harvesters 6
                 #:ally-buildings z-bldgs #:ally-units z-units
                 #:enemy-units (list (mk-u 14901 'queen 110.0 110.0 #:hp 175.0)
                                     (mk-u 14902 'overlord 112.0 112.0 #:hp 200.0 #:flying #t)
                                     (mk-u 14903 'roach 108.0 108.0 #:hp 145.0))))
  (step-layer1-perception! rt-zvz obs-zvz)
  (define acts-zvz (step-layer2-economy! rt-zvz obs-zvz))
  (check-test "T10-zerg-zvz-brain-scheduled-overseer-morphs-reliably"
              (has-morph-sym? acts-zvz 'overseer)
              (format "acts=~a" (filter (lambda (a) (and (pair? a) (memq (car a) '(morph train build)))) acts-zvz))))

;; -----------------------------------------------------------------------------
;; T11: Protoss Gateway Stalkers Respect Brain saving_for=immortal Escrow Floor
;; -----------------------------------------------------------------------------
(let ()
  (define (has-train-sym? acts sym)
    (ormap (lambda (a) (and (pair? a) (eq? (car a) 'train) (eq? (second a) sym))) acts))
  (define p-bldgs
    (list (mk-u 15001 'nexus 32.5 32.5 #:hp 1000.0 #:shield 1000.0 #:order-count 1 #:assigned-harvesters 16 #:ideal-harvesters 16)
          (mk-u 15002 'nexus 62.5 32.5 #:hp 1000.0 #:shield 1000.0 #:order-count 1 #:assigned-harvesters 16 #:ideal-harvesters 16)
          (mk-u 15003 'pylon 38.0 32.0 #:hp 200.0 #:shield 200.0)
          (mk-u 15004 'pylon 44.0 34.0 #:hp 200.0 #:shield 200.0)
          (mk-u 15005 'gateway 42.0 34.0 #:hp 500.0 #:shield 500.0)
          (mk-u 15006 'gateway 42.0 38.0 #:hp 500.0 #:shield 500.0)
          (mk-u 15007 'cybernetics-core 46.0 34.0 #:hp 550.0 #:shield 550.0 #:order-count 1)
          (mk-u 15008 'robotics-facility 46.0 38.0 #:hp 450.0 #:shield 450.0)
          (mk-u 15009 'assimilator 28.5 36.5 #:hp 300.0 #:shield 300.0 #:assigned-harvesters 3 #:ideal-harvesters 3)
          (mk-u 15010 'assimilator 36.5 28.5 #:hp 300.0 #:shield 300.0 #:assigned-harvesters 3 #:ideal-harvesters 3)
          (mk-u 15011 'assimilator 58.5 36.5 #:hp 300.0 #:shield 300.0 #:assigned-harvesters 3 #:ideal-harvesters 3)))
  (define p-units
    (append (for/list ([i (in-range 34)]) (mk-u (+ 15100 i) 'probe 29.0 (+ 28.0 (* 0.15 i)) #:hp 20.0 #:shield 20.0))
            (for/list ([i (in-range 6)]) (mk-u (+ 15200 i) 'stalker 48.0 (+ 30.0 (* 0.35 i)) #:hp 80.0 #:shield 80.0))
            (list (mk-u 15220 'observer 50.0 34.0 #:hp 40.0 #:shield 20.0 #:flying #t))))
  ;; (a) Peaceful PvP with idle Robotics Facility, 0 Immortals, 145M/120G -> Brain saves for Immortal; Stalkers MUST NOT drain!
  (define rt-p1 (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss))
  (define obs-p145
    (mk-live-obs #:race 'Protoss #:enemy-race 'Protoss #:frame 7200
                 #:minerals 145 #:gas 120 #:supply-used 47 #:supply-cap 70 #:army-supply 12
                 #:mineral-harvesters 25 #:vespene-harvesters 9
                 #:ally-buildings p-bldgs #:ally-units p-units
                 #:enemy-units (list (mk-u 15901 'stalker 110.0 110.0 #:hp 80.0 #:shield 80.0)
                                     (mk-u 15902 'stalker 112.0 110.0 #:hp 80.0 #:shield 80.0)
                                     (mk-u 15903 'immortal 114.0 110.0 #:hp 200.0 #:shield 100.0))))
  (step-layer1-perception! rt-p1 obs-p145)
  (define acts-p145 (step-layer2-economy! rt-p1 obs-p145))
  ;; (b) Once bank reaches 260M/120G -> MUST train Immortal #1!
  (define rt-p2 (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss))
  (define obs-p260 (hash-set obs-p145 'minerals 260))
  (step-layer1-perception! rt-p2 obs-p260)
  (define acts-p260 (step-layer2-economy! rt-p2 obs-p260))
  (check-test "T11-protoss-stalker-respects-brain-saving-for-immortal-escrow"
              (and (not (has-train-sym? acts-p145 'stalker))
                   (has-train-sym? acts-p260 'immortal))
              (format "acts145=~a acts260=~a"
                      (filter (lambda (a) (and (pair? a) (memq (car a) '(train build)))) acts-p145)
                      (filter (lambda (a) (and (pair? a) (memq (car a) '(train build)))) acts-p260))))

(printf "\n=== Summary: ~a passed, ~a failed ===\n" pass-count fail-count)
(unless (= fail-count 0) (exit 1))
