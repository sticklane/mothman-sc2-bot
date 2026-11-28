#lang racket/base

;; =============================================================================
;; Loop 90 Wave 5A Verification Suite (`tests/l90-unit-combat-micro-test.rkt`):
;;   1. Standalone Layer-4 `lib/tactics/unit-combat-micro.rkt` execution &
;;      FramePerception (`fp` vs `#f`) exact parity across Protoss, Terran, Zerg
;;   2. Extracted spell target finders & cohesive Stalker kite helpers
;;   3. Standalone Layer-4 `plan-mobile-detector-cloak-and-home-escort`
;;      (`lib/tactics/mode-and-stealth-safety.rkt`) with & without `fp`
;;   4. End-to-end `step-live-bot-runtime!` `'frame-perception` attachment &
;;      Phase 5b / Phase 7 integration
;; =============================================================================

(require racket/list
         racket/math
         racket/set
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/unit-combat-micro.rkt"
         "../lib/tactics/mode-and-stealth-safety.rkt"
         "../lib/bot-runtime.rkt")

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
              #:flying [fly? #f]
              #:cloak [cloak #f]
              #:weapon-cooldown [wcd 0.0])
  (define h0
    (hash 'id id 'tag id 'type sym 'x x 'y y 'z 10.0
          'hp hp 'max-hp max-hp 'shield sh 'max-shield max-sh 'energy en
          'build-progress bp 'order-count 0 'order-ability-id 0
          'display-type 1 'snapshot? #f 'flying fly?
          'weapon-cooldown wcd))
  (if cloak (hash-set h0 'cloak cloak) h0))

(printf "=== Loop 90 Wave 5A: unit-combat-micro + mode-and-stealth-safety Suite ===\n")

;; -----------------------------------------------------------------------------
;; T1: Standalone Protoss combat micro (`run-unit-combat-micro!`) -- `fp` vs `#f` parity
;; -----------------------------------------------------------------------------
(let ()
  (define allies
    (list (mk-u 101 'stalker 60.0 60.0 #:hp 80.0 #:shield 80.0)
          (mk-u 102 'stalker 61.0 60.0 #:hp 80.0 #:shield 80.0)
          (mk-u 103 'high-templar 58.0 60.0 #:hp 40.0 #:shield 40.0 #:energy 100.0)
          (mk-u 104 'zealot 62.0 60.0 #:hp 100.0 #:shield 50.0)))
  (define ally-b (list (mk-u 201 'nexus 32.0 32.0 #:hp 1000.0 #:shield 1000.0)))
  (define enemies
    (list (mk-u 301 'marine 66.0 60.0 #:hp 45.0)
          (mk-u 302 'marine 66.5 60.5 #:hp 45.0)
          (mk-u 303 'marine 66.2 59.5 #:hp 45.0)
          (mk-u 304 'medivac 67.0 60.0 #:hp 150.0 #:energy 100.0 #:flying #t)))
  (define fp (build-frame-perception 500 allies ally-b enemies '()))
  (define (run-with use-fp?)
    (define emitted '())
    (define ctx
      (make-combat-micro-ctx
       #:fp (if use-fp? fp #f)
       #:obs (hasheq 'frame 500 'supply-used 60 'map-width 160.0 'map-height 160.0)
       #:frame 500
       #:live-obs? #t
       #:live-tactics-obs? #t
       #:researched-upgs '(psi-storm blink)
       #:ally-units allies
       #:ally-bldgs ally-b
       #:combat-units allies
       #:enemy-units enemies
       #:engagement-enemies enemies
       #:base-x 32.0 #:base-y 32.0
       #:nat-x 44.0 #:nat-y 44.0
       #:enemy-x 140.0 #:enemy-y 140.0
       #:prelim-army-cx 60.0 #:prelim-army-cy 60.0
       #:ground-army-cx 60.0 #:ground-army-cy 60.0
       #:live-combat-supply 10.0
       #:live-owned-townhalls 1
       #:emit! (lambda (a) (set! emitted (cons a emitted)))
       #:emit-preserved! (lambda (a) (set! emitted (cons a emitted)))))
    (run-unit-combat-micro! ctx)
    (reverse emitted))
  (define acts-fp (run-with #t))
  (define acts-no-fp (run-with #f))
  (check-test "T1a: Standalone Protoss run-unit-combat-micro! emits combat actions"
              (and (pair? acts-fp)
                   (ormap (lambda (a) (and (pair? a) (memq (car a) '(attack-unit attack-pos cast-spell)))) acts-fp))
              (format "acts=~a" acts-fp))
  (check-test "T1b: Protoss run-unit-combat-micro! exact parity (fp vs #f)"
              (equal? acts-fp acts-no-fp)
              (format "fp=~a no-fp=~a" acts-fp acts-no-fp)))

;; -----------------------------------------------------------------------------
;; T2: Standalone Terran combat micro (Marine + Marauder + Siege Tank) -- `fp` vs `#f` parity
;; -----------------------------------------------------------------------------
(let ()
  (define allies
    (list (mk-u 401 'marine 70.0 70.0 #:hp 45.0)
          (mk-u 402 'marauder 70.0 71.0 #:hp 125.0)
          (mk-u 403 'siege-tank 66.0 70.0 #:hp 175.0)
          (mk-u 404 'reaper 72.0 70.0 #:hp 60.0)))
  (define ally-b (list (mk-u 450 'command-center 32.0 32.0 #:hp 1500.0)))
  (define enemies
    (list (mk-u 501 'roach 76.0 70.0 #:hp 145.0)
          (mk-u 502 'zergling 75.0 71.0 #:hp 35.0)))
  (define fp (build-frame-perception 800 allies ally-b enemies '()))
  (define (run-with use-fp?)
    (define emitted '())
    (define ctx
      (make-combat-micro-ctx
       #:fp (if use-fp? fp #f)
       #:obs (hasheq 'frame 800 'supply-used 50 'map-width 160.0 'map-height 160.0)
       #:frame 800
       #:live-obs? #t
       #:live-tactics-obs? #t
       #:researched-upgs '(stimpack)
       #:ally-units allies
       #:ally-bldgs ally-b
       #:combat-units allies
       #:enemy-units enemies
       #:engagement-enemies enemies
       #:base-x 32.0 #:base-y 32.0
       #:nat-x 44.0 #:nat-y 44.0
       #:enemy-x 140.0 #:enemy-y 140.0
       #:prelim-army-cx 70.0 #:prelim-army-cy 70.0
       #:ground-army-cx 70.0 #:ground-army-cy 70.0
       #:live-combat-supply 7.0
       #:live-owned-townhalls 1
       #:emit! (lambda (a) (set! emitted (cons a emitted)))
       #:emit-preserved! (lambda (a) (set! emitted (cons a emitted)))))
    (run-unit-combat-micro! ctx)
    (reverse emitted))
  (define acts-fp (run-with #t))
  (define acts-no-fp (run-with #f))
  (check-test "T2a: Standalone Terran run-unit-combat-micro! emits stim/siege/attack actions"
              (and (pair? acts-fp)
                   (ormap (lambda (a) (and (pair? a) (memq (car a) '(cast-spell attack-unit attack-pos)))) acts-fp))
              (format "acts=~a" acts-fp))
  (check-test "T2b: Terran run-unit-combat-micro! exact parity (fp vs #f)"
              (equal? acts-fp acts-no-fp)
              (format "fp=~a no-fp=~a" acts-fp acts-no-fp)))

;; -----------------------------------------------------------------------------
;; T3: Standalone Zerg combat micro (Ravager + Lurker + Zergling worker-rush hold)
;; -----------------------------------------------------------------------------
(let ()
  (define allies
    (list (mk-u 601 'zergling 34.0 34.0 #:hp 35.0)
          (mk-u 602 'zergling 35.0 34.0 #:hp 35.0)))
  (define ally-b (list (mk-u 650 'hatchery 32.0 32.0 #:hp 1500.0)))
  ;; 6 enemy Probes hovering at ramp (~15t from Hatchery) -> Zerglings hold perimeter instead of trickling
  (define enemies
    (for/list ([i (in-range 6)])
      (mk-u (+ 700 i) 'probe (+ 44.0 (* 0.5 i)) (+ 44.0 (* 0.2 i)) #:hp 20.0 #:shield 20.0)))
  (define fp (build-frame-perception 1200 allies ally-b enemies '()))
  (define (run-with use-fp?)
    (define emitted '())
    (define ctx
      (make-combat-micro-ctx
       #:fp (if use-fp? fp #f)
       #:obs (hasheq 'frame 1200 'supply-used 18 'map-width 160.0 'map-height 160.0)
       #:frame 1200
       #:live-obs? #t
       #:live-tactics-obs? #t
       #:ally-units allies
       #:ally-bldgs ally-b
       #:combat-units allies
       #:enemy-units enemies
       #:engagement-enemies enemies
       #:base-x 32.0 #:base-y 32.0
       #:nat-x 48.0 #:nat-y 48.0
       #:enemy-x 140.0 #:enemy-y 140.0
       #:prelim-army-cx 34.5 #:prelim-army-cy 34.0
       #:ground-army-cx 34.5 #:ground-army-cy 34.0
       #:live-combat-supply 1.0
       #:live-owned-townhalls 1
       #:emit! (lambda (a) (set! emitted (cons a emitted)))
       #:emit-preserved! (lambda (a) (set! emitted (cons a emitted)))))
    (run-unit-combat-micro! ctx)
    (reverse emitted))
  (define acts-fp (run-with #t))
  (define acts-no-fp (run-with #f))
  (check-test "T3a: Zerg <6 Zerglings hold perimeter against 6-Probe rush"
              (and (= (length acts-fp) 2)
                   (andmap (lambda (a) (and (pair? a) (eq? (car a) 'move))) acts-fp))
              (format "acts=~a" acts-fp))
  (check-test "T3b: Zerg run-unit-combat-micro! exact parity (fp vs #f)"
              (equal? acts-fp acts-no-fp)
              (format "fp=~a no-fp=~a" acts-fp acts-no-fp)))

;; -----------------------------------------------------------------------------
;; T4: Extracted spell target finders & cohesive Stalker kite helper
;; -----------------------------------------------------------------------------
(let ()
  (define enemies
    (list (mk-u 801 'marine 50.0 50.0 #:hp 45.0)
          (mk-u 802 'marine 50.5 50.2 #:hp 45.0)
          (mk-u 803 'marine 50.2 49.7 #:hp 45.0)
          (mk-u 804 'medivac 53.0 50.0 #:hp 150.0 #:energy 90.0 #:flying #t)
          (mk-u 805 'colossus 54.0 50.0 #:hp 200.0 #:shield 150.0)))
  (define ctx
    (make-combat-micro-ctx
     #:obs (hasheq 'map-width 160.0 'map-height 160.0)
     #:enemy-units enemies
     #:engagement-enemies enemies))
  (define storm-t (l34-ht-find-storm-tgt ctx 45.0 50.0))
  (define fb-t (l34-ht-find-feedback-tgt ctx 45.0 50.0))
  (define fungal-t (l34-infestor-find-fungal-tgt ctx 45.0 50.0))
  (define abduct-t (l34-viper-find-abduct-tgt ctx 46.0 50.0))
  (define-values (kx ky) (l34-cohesive-stalker-kite-pt ctx 45.0 50.0 50.0 50.0 2.0))
  (check-test "T4a: l34-ht-find-storm-tgt finds 3-Marine cluster"
              (and (hash? storm-t) (= (hash-ref storm-t 'id 0) 801))
              (format "storm-t=~a" storm-t))
  (check-test "T4b: l34-ht-find-feedback-tgt finds 90-energy Medivac"
              (and (hash? fb-t) (= (hash-ref fb-t 'id 0) 804))
              (format "fb-t=~a" fb-t))
  (check-test "T4c: l34-infestor-find-fungal-tgt & l34-viper-find-abduct-tgt"
              (and (hash? fungal-t) (= (hash-ref fungal-t 'id 0) 801)
                   (hash? abduct-t) (= (hash-ref abduct-t 'id 0) 805))
              (format "fungal=~a abduct=~a" fungal-t abduct-t))
  (check-test "T4d: l34-cohesive-stalker-kite-pt retreats cleanly inside map bounds"
              (and (real? kx) (real? ky) (< kx 45.0) (>= kx 8.0) (<= kx 152.0))
              (format "kx=~a ky=~a" kx ky)))

;; -----------------------------------------------------------------------------
;; T5: `plan-mobile-detector-cloak-and-home-escort` (undetected cloak + AA standoff)
;; -----------------------------------------------------------------------------
(let ()
  ;; Overseer at (50, 50), undetected cloaked Banshee at (68, 50) escorted by enemy Marine AA at (70, 50)
  (define allies
    (list (mk-u 901 'overseer 50.0 50.0 #:hp 200.0 #:flying #t)
          (mk-u 902 'hydralisk 52.0 50.0 #:hp 90.0)
          (mk-u 903 'hydralisk 52.0 51.0 #:hp 90.0)
          (mk-u 904 'hydralisk 52.0 49.0 #:hp 90.0)))
  (define ally-b (list (mk-u 950 'hatchery 32.0 32.0 #:hp 1500.0)))
  (define enemies
    (list (mk-u 960 'banshee 68.0 50.0 #:hp 140.0 #:flying #t #:cloak 1)
          (mk-u 961 'marine 70.0 50.0 #:hp 45.0)))
  (define fp (build-frame-perception 3000 allies ally-b enemies '()))
  (define-values (cmds-fp cids-fp eids-fp)
    (plan-mobile-detector-cloak-and-home-escort
     #:perception fp
     #:ally-units allies #:ally-buildings ally-b
     #:combat-units (cdr allies)
     #:enemy-units enemies #:enemy-buildings '()
     #:base-x 32.0 #:base-y 32.0 #:enemy-x 140.0 #:enemy-y 140.0
     #:frame 3000 #:enemy-race 'Terran #:requires-detection? #t))
  (define-values (cmds-no cids-no eids-no)
    (plan-mobile-detector-cloak-and-home-escort
     #:perception #f
     #:ally-units allies #:ally-buildings ally-b
     #:combat-units (cdr allies)
     #:enemy-units enemies #:enemy-buildings '()
     #:base-x 32.0 #:base-y 32.0 #:enemy-x 140.0 #:enemy-y 140.0
     #:frame 3000 #:enemy-race 'Terran #:requires-detection? #t))
  (define move-cmd (and (pair? cmds-fp) (car cmds-fp)))
  (define tx (and (pair? move-cmd) (caddr move-cmd)))
  (check-test "T5a: Overseer advances to 9.5t AA standoff of cloaked Banshee (target x ~ 58.5)"
              (and (pair? move-cmd) (eq? (car move-cmd) 'move) (= (cadr move-cmd) 901)
                   (real? tx) (> tx 57.5) (< tx 59.5)
                   (memv 901 cids-fp))
              (format "cmds=~a cids=~a" cmds-fp cids-fp))
  (check-test "T5b: plan-mobile-detector-cloak-and-home-escort exact parity (fp vs #f)"
              (and (equal? cmds-fp cmds-no)
                   (equal? cids-fp cids-no)
                   (equal? eids-fp eids-no))
              (format "fp=~a/~a no=~a/~a" cmds-fp cids-fp cmds-no cids-no)))

;; -----------------------------------------------------------------------------
;; T6: `plan-mobile-detector-cloak-and-home-escort` (Multi-base Protoss Observer split + escort)
;; -----------------------------------------------------------------------------
(let ()
  ;; 2 Nexuses at (32, 32) & (55, 32); 2 Observers at (40, 32) & (85, 85); 5 Stalkers forward at (90, 90);
  ;; Dark Templar attacking main Nexus at (35, 35) -> Obs #1 covers main DT, Obs #2 escorts army!
  (define obs1 (mk-u 1001 'observer 42.0 35.0 #:hp 40.0 #:shield 20.0 #:flying #t))
  (define obs2 (mk-u 1002 'observer 84.0 84.0 #:hp 40.0 #:shield 20.0 #:flying #t))
  (define stalkers
    (for/list ([i (in-range 5)])
      (mk-u (+ 1010 i) 'stalker (+ 90.0 (* 0.5 i)) 90.0 #:hp 80.0 #:shield 80.0)))
  (define allies (cons obs1 (cons obs2 stalkers)))
  (define ally-b
    (list (mk-u 1050 'nexus 32.0 32.0 #:hp 1000.0 #:shield 1000.0)
          (mk-u 1051 'nexus 55.0 32.0 #:hp 1000.0 #:shield 1000.0)))
  (define enemies
    (list (mk-u 1060 'dark-templar 35.0 35.0 #:hp 40.0 #:shield 80.0 #:cloak 1)))
  (define fp (build-frame-perception 5000 allies ally-b enemies '()))
  (define-values (cmds-fp cids-fp eids-fp)
    (plan-mobile-detector-cloak-and-home-escort
     #:perception fp
     #:ally-units allies #:ally-buildings ally-b
     #:combat-units stalkers
     #:enemy-units enemies #:enemy-buildings '()
     #:base-x 32.0 #:base-y 32.0 #:enemy-x 140.0 #:enemy-y 140.0
     #:frame 5000 #:enemy-race 'Protoss #:requires-detection? #t))
  (define-values (cmds-no cids-no eids-no)
    (plan-mobile-detector-cloak-and-home-escort
     #:perception #f
     #:ally-units allies #:ally-buildings ally-b
     #:combat-units stalkers
     #:enemy-units enemies #:enemy-buildings '()
     #:base-x 32.0 #:base-y 32.0 #:enemy-x 140.0 #:enemy-y 140.0
     #:frame 5000 #:enemy-race 'Protoss #:requires-detection? #t))
  (check-test "T6a: Obs #1 claims home DT while Obs #2 escorts forward Stalker army"
              (and (memv 1001 cids-fp)
                   (set-member? eids-fp 1002))
              (format "cmds=~a cids=~a eids=~a" cmds-fp cids-fp eids-fp))
  (check-test "T6b: Multi-base Observer split exact parity (fp vs #f)"
              (and (equal? cmds-fp cmds-no)
                   (equal? cids-fp cids-no)
                   (equal? eids-fp eids-no))
              (format "fp=~a no=~a" cmds-fp cmds-no)))

;; -----------------------------------------------------------------------------
;; T7: End-to-end `step-live-bot-runtime!` integration (Z/T/P + `'frame-perception` wiring)
;; -----------------------------------------------------------------------------
(let ()
  (for ([cfg (in-list
              (list (list 'Protoss 'Terran 'nexus 'stalker 'observer)
                    (list 'Terran 'Zerg 'command-center 'marine 'raven)
                    (list 'Zerg 'Protoss 'hatchery 'hydralisk 'overseer)))])
    (define race (first cfg))
    (define erace (second cfg))
    (define th-sym (third cfg))
    (define unit-sym (fourth cfg))
    (define det-sym (fifth cfg))
    (define rt (make-live-bot-runtime #:race race))
    (define obs
      (hash 'frame 4500 'race race 'enemy-race erace
            'minerals 400 'gas 200 'supply-used 40 'supply-cap 60
            'mineral-harvesters 20 'gas-harvesters 6
            'base-x 32.0 'base-y 32.0 'natural-x 48.0 'natural-y 48.0
            'enemy-x 140.0 'enemy-y 140.0 'map-width 160.0 'map-height 160.0
            'ally-units (list (mk-u 2001 unit-sym 60.0 60.0)
                              (mk-u 2002 unit-sym 61.0 60.0)
                              (mk-u 2003 unit-sym 62.0 60.0)
                              (mk-u 2004 det-sym 55.0 55.0 #:flying #t))
            'ally-buildings (list (mk-u 2100 th-sym 32.0 32.0 #:hp 1500.0))
            'enemy-units (list (mk-u 2201 'dark-templar 68.0 60.0 #:hp 40.0 #:shield 80.0 #:cloak 1)
                               (mk-u 2202 'stalker 69.0 60.0 #:hp 80.0 #:shield 80.0))
            'enemy-buildings (list (mk-u 2300 'nexus 140.0 140.0 #:hp 1000.0 #:shield 1000.0))
            'researched-upgrades '()))
    (define res (step-live-bot-runtime! rt obs))
    (define acts (if (hash? res) (hash-ref res 'actions '()) '()))
    (check-test (format "T7 (~a vs ~a): step-live-bot-runtime! runs extracted L4 combat + detector escort cleanly"
                        race erace)
                (and (hash? res) (list? acts) (pair? acts))
                (format "acts-len=~a" (length acts)))))

(printf "\n=== SUMMARY: ~a PASS / ~a FAIL ===\n" pass-count fail-count)
(unless (= fail-count 0)
  (exit 1))
