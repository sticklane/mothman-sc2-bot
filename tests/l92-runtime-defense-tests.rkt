#lang racket/base

;; =============================================================================
;; Loop 92 Runtime Defense Verification Suite (`lib/bot-runtime.rkt`):
;;   1. Rank 2A: Terran ramp wall lock extended to 336s w/ OWM + 1-base flood,
;;               blocking CC-lower & transit lowering; 1-base Bunker anchored
;;               3.5t behind ramp-wall centroid toward main CC
;;   2. Rank 2B: Zerg Queen #1 unblocked in early survival crisis; Spine anchor
;;               kept tucked at Main during breach / natural threat <= 14t
;;   3. Rank 2C: Protoss `safe-headroom >= 8` suppresses `supply-at-risk?` Pylon
;;               spam; `hold-proactive-pylon-for-breach-zealot?` drops idle-GW
;;               gate when `supply-left >= 6` & `< 4` combat units; solo Zealot
;;               #1 holds mineral pocket during unsealed-wall melee flood
;;   4. Rank 3 : No blind pre-Queen #1 Spines without breach / threat <= 36t;
;;               ZvT Spire unblocked vs >= 4 Siege Tanks before Hive
;; =============================================================================

(require racket/list
         racket/math
         "../lib/bot-runtime.rkt"
         "../lib/opponent-world-model.rkt"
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
              #:build-progress [bp 1.0]
              #:order-count [oc 0]
              #:order-ability-id [oab 0]
              #:flying [fly? #f]
              #:under-attack [ua? #f]
              #:powered? [pow? #t])
  (hash 'id id 'type sym 'x x 'y y 'z 10.0
        'hp hp 'max-hp max-hp 'shield sh 'max-shield max-sh
        'build-progress bp 'order-count oc 'order-ability-id oab
        'display-type 1 'snapshot? #f 'flying fly?
        'under-attack ua? 'powered? pow?))

(define (mk-live-obs #:race race
                     #:enemy-race enemy-race
                     #:frame frame
                     #:minerals [minerals 250]
                     #:gas [gas 150]
                     #:supply-used [sup-used 24]
                     #:supply-cap [sup-cap 38]
                     #:army-supply [army-sup 6]
                     #:mineral-harvesters [mharv 16]
                     #:vespene-harvesters [vharv 3]
                     #:base-x [bx 32.5]
                     #:base-y [by 32.5]
                     #:nat-x [nx 62.5]
                     #:nat-y [ny 32.5]
                     #:enemy-x [ex 136.0]
                     #:enemy-y [ey 136.0]
                     #:ally-units [au '()]
                     #:ally-buildings [ab '()]
                     #:enemy-units [eu '()]
                     #:enemy-buildings [eb '()]
                     #:mineral-patches [mps '()]
                     #:extra [extra (hasheq)])
  (define base
    (hash 'frame frame
          'race race 'enemy-race enemy-race
          'minerals minerals 'gas gas
          'supply-used sup-used 'supply-cap sup-cap 'supply-left (max 0 (- sup-cap sup-used))
          'army-supply army-sup
          'mineral-harvesters mharv 'vespene-harvesters vharv
          'base-x bx 'base-y by 'natural-x nx 'natural-y ny 'enemy-x ex 'enemy-y ey
          'ally-units au 'ally-buildings ab
          'enemy-units eu 'enemy-buildings eb
          'mineral-patches mps))
  (for/fold ([h base]) ([(k v) (in-hash extra)])
    (hash-set h k v)))

(define (dist2d x1 y1 x2 y2)
  (sqrt (+ (sqr (- x1 x2)) (sqr (- y1 y2)))))

(define (mk-workers race count bx by [start-id 100])
  (define wsym (case race [(Zerg) 'drone] [(Protoss) 'probe] [else 'scv]))
  (for/list ([i (in-range count)])
    (mk-u (+ start-id i) wsym (- bx 3.0 (* 0.2 (modulo i 4))) (+ by (* 0.3 (quotient i 4))) #:hp 40.0)))

(define (mk-min-patches bx by [start-id 9000])
  (for/list ([i (in-range 6)])
    (hash 'id (+ start-id i) 'type 'mineral-field 'x (- bx 6.5) 'y (+ (- by 3.0) (* 1.2 i)) 'mineral-contents 1200)))

(printf "=== Loop 92 Runtime Defense Verification Suite ===\n")

;; ---------------------------------------------------------------------------
;; T1a & T1b: Terran Ramp Wall Lock Extended to 336s via OWM + 1-Base Flood
;; ---------------------------------------------------------------------------
(let ()
  (define rt (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define bx 32.5) (define by 32.5) (define nx 62.5) (define ny 32.5)
  (define wall-dep-raised (mk-u 1001 'supply-depot 42.0 32.5 #:hp 400.0))
  (define wall-dep-lowered (mk-u 1002 'supply-depot-lowered 42.0 34.5 #:hp 400.0))
  (define scv-transit (mk-u 1010 'scv 40.5 32.5 #:hp 45.0))
  (define bldgs (list (mk-u 1000 'orbital-command bx by #:hp 1500.0)
                      (mk-u 1003 'barracks 42.0 30.0 #:hp 1000.0)
                      wall-dep-raised wall-dep-lowered))
  (define marines-4
    (for/list ([i (in-range 4)]) (mk-u (+ 1020 i) 'marine 38.0 (+ 31.0 (* 0.5 i)) #:hp 45.0)))
  (define lings-8
    (for/list ([i (in-range 8)]) (mk-u (+ 2000 i) 'zergling 46.0 (+ 31.0 (* 0.4 i)) #:hp 35.0)))
  ;; Seed OWM at f=4800 with 8 Zerglings so OWM knows about the melee flood
  (step-layer2-economy!
   rt (mk-live-obs #:race 'Terran #:enemy-race 'Zerg #:frame 4800
                   #:minerals 150 #:gas 50 #:supply-used 24 #:supply-cap 39 #:army-supply 4
                   #:base-x bx #:base-y by #:nat-x nx #:nat-y ny
                   #:ally-units (cons scv-transit (append (mk-workers 'Terran 14 bx by 1100) marines-4))
                   #:ally-buildings bldgs #:enemy-units lings-8
                   #:mineral-patches (mk-min-patches bx by)
                   #:extra (hasheq 'enable-opponent-world-model #t)))
  ;; At f=5200 (232s > old 178.6s!) between waves (0 visible Lings!), with CC depot lower req + transiting SCV:
  ;; Wall MUST stay locked (NO lower on 1001, and RAISE 1002!).
  (hash-set! (rt-door-state rt) 'terran-cc-needs-depot-lower-until 5400)
  (define acts-locked
    (step-layer2-economy!
     rt (mk-live-obs #:race 'Terran #:enemy-race 'Zerg #:frame 5200
                     #:minerals 150 #:gas 50 #:supply-used 24 #:supply-cap 39 #:army-supply 4
                     #:base-x bx #:base-y by #:nat-x nx #:nat-y ny
                     #:ally-units (cons scv-transit (append (mk-workers 'Terran 14 bx by 1100) marines-4))
                     #:ally-buildings bldgs #:enemy-units '()
                     #:mineral-patches (mk-min-patches bx by)
                     #:extra (hasheq 'enable-opponent-world-model #t))))
  (define lowered-1001?
    (ormap (lambda (a) (equal? a '(cast-spell 1001 morph-supply-depot-lower))) acts-locked))
  (define raised-1002?
    (ormap (lambda (a) (equal? a '(cast-spell 1002 morph-supply-depot-raise))) acts-locked))
  (check-test "T1a-terran-wall-lock-extended-past-178s-via-owm"
              (and (not lowered-1001?) raised-1002?)
              (format "lowered1001?=~a raised1002?=~a acts=~a" lowered-1001? raised-1002? acts-locked))

  ;; Once Terran has >= 18 army supply and 0 visible Lings at f=5300, depot lowering releases cleanly!
  (define marines-18
    (for/list ([i (in-range 18)]) (mk-u (+ 1200 i) 'marine 37.0 (+ 29.0 (* 0.3 i)) #:hp 45.0)))
  (define acts-open
    (step-layer2-economy!
     rt (mk-live-obs #:race 'Terran #:enemy-race 'Zerg #:frame 5300
                     #:minerals 150 #:gas 50 #:supply-used 38 #:supply-cap 47 #:army-supply 18
                     #:base-x bx #:base-y by #:nat-x nx #:nat-y ny
                     #:ally-units (cons scv-transit (append (mk-workers 'Terran 14 bx by 1100) marines-18))
                     #:ally-buildings (list (mk-u 1000 'orbital-command bx by #:hp 1500.0)
                                            (mk-u 1003 'barracks 42.0 30.0 #:hp 1000.0)
                                            wall-dep-raised)
                     #:enemy-units '()
                     #:mineral-patches (mk-min-patches bx by)
                     #:extra (hasheq 'enable-opponent-world-model #t))))
  (define opened-1001?
    (ormap (lambda (a) (equal? a '(cast-spell 1001 morph-supply-depot-lower))) acts-open))
  (check-test "T1b-terran-wall-lock-releases-when-army-strong"
              opened-1001?
              (format "opened1001?=~a acts=~a" opened-1001? acts-open)))

;; ---------------------------------------------------------------------------
;; T2: 1-Base Terran Bunker Anchors 3.5t Behind Ramp-Wall Centroid Toward CC
;; ---------------------------------------------------------------------------
(let ()
  (define rt (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define bx 141.0) (define by 137.0) (define nx 148.0) (define ny 158.0)
  (define rw-hash (hasheq 'depot-1 (cons 126.0 131.0)
                          'barracks (cons 127.5 132.5)
                          'depot-2 (cons 129.0 134.0)))
  ;; Warm up frame 0 so match-reset does not wipe wall-st, then inject our Persephone-style ramp wall
  (step-layer2-economy!
   rt (mk-live-obs #:race 'Terran #:enemy-race 'Zerg #:frame 0
                   #:minerals 50 #:gas 0 #:supply-used 12 #:supply-cap 15 #:army-supply 0
                   #:base-x bx #:base-y by #:nat-x nx #:nat-y ny #:enemy-x 30.0 #:enemy-y 30.0
                   #:ally-units (mk-workers 'Terran 12 bx by 2700)
                   #:ally-buildings (list (mk-u 2800 'command-center bx by #:hp 1500.0))
                   #:mineral-patches (mk-min-patches bx by 9100)))
  (define wall-st (rt-wall-state rt))
  (hash-set! wall-st 'cached-terran-wall
             (cons (list bx by nx ny (eq-hash-code #f)) rw-hash))
  (define lings-10
    (for/list ([i (in-range 10)]) (mk-u (+ 2500 i) 'zergling 123.0 (+ 129.0 (* 0.4 i)) #:hp 35.0)))
  (define marines-4
    (for/list ([i (in-range 4)]) (mk-u (+ 2600 i) 'marine 132.0 (+ 133.0 (* 0.4 i)) #:hp 45.0)))
  (define acts-bk
    (step-layer2-economy!
     rt (mk-live-obs #:race 'Terran #:enemy-race 'Zerg #:frame 2700
                     #:minerals 250 #:gas 0 #:supply-used 22 #:supply-cap 31 #:army-supply 4
                     #:base-x bx #:base-y by #:nat-x nx #:nat-y ny
                     #:enemy-x 30.0 #:enemy-y 30.0
                     #:ally-units (append (mk-workers 'Terran 16 bx by 2700) marines-4)
                     #:ally-buildings (list (mk-u 2800 'orbital-command bx by #:hp 1500.0)
                                            (mk-u 2801 'supply-depot 126.0 131.0 #:hp 400.0)
                                            (mk-u 2802 'barracks 127.5 132.5 #:hp 1000.0)
                                            (mk-u 2803 'supply-depot 129.0 134.0 #:hp 400.0))
                     #:enemy-units lings-10
                     #:mineral-patches (mk-min-patches bx by 9100)
                     #:extra (hasheq 'under-attack? #t))))
  (define bk-act (findf (lambda (a) (and (pair? a) (eq? (car a) 'build) (eq? (second a) 'bunker))) acts-bk))
  ;; Ramp centroid=(127.5,132.5); 3.5t toward (141,137) => ~(130.82, 133.61) (resolved clear of Barracks/Depot to ~(131.5, 136.5))
  (define bk-near-ramp?
    (and bk-act
         (<= (dist2d (third bk-act) (fourth bk-act) 130.82 133.61) 3.5)
         (<= (dist2d (third bk-act) (fourth bk-act) 127.5 132.5) 6.0)
         (< (third bk-act) 136.0)))
  (check-test "T2-terran-1base-bunker-anchors-3.5t-behind-ramp-wall"
              bk-near-ramp?
              (format "bk-act=~a all-acts=~a" bk-act acts-bk)))

;; ---------------------------------------------------------------------------
;; T3a: Zerg Queen #1 Unblocked in Early Survival Crisis (< 4 army, < 250M)
;; ---------------------------------------------------------------------------
(let ()
  (define rt (make-live-bot-runtime #:bot-name 'Mothman-Z #:race 'Zerg))
  (define bx 32.5) (define by 32.5) (define nx 62.5) (define ny 32.5)
  (define lings-4 (for/list ([i (in-range 4)]) (mk-u (+ 3100 i) 'zergling 35.0 (+ 31.0 (* 0.4 i)) #:hp 35.0)))
  (define larvae-3 (for/list ([i (in-range 3)]) (mk-u (+ 3120 i) 'larva 32.5 (+ 30.0 (* 0.3 i)) #:hp 25.0)))
  (define elings-10 (for/list ([i (in-range 10)]) (mk-u (+ 3200 i) 'zergling 46.0 (+ 31.0 (* 0.3 i)) #:hp 35.0)))
  (define acts-q1
    (step-layer2-economy!
     rt (mk-live-obs #:race 'Zerg #:enemy-race 'Zerg #:frame 3600
                     #:minerals 200 #:gas 60 #:supply-used 18 #:supply-cap 28 #:army-supply 2
                     #:base-x bx #:base-y by #:nat-x nx #:nat-y ny
                     #:ally-units (append (mk-workers 'Zerg 14 bx by 3000) lings-4 larvae-3)
                     #:ally-buildings (list (mk-u 3300 'hatchery bx by #:hp 1500.0)
                                            (mk-u 3301 'spawning-pool 36.0 35.0 #:hp 1000.0)
                                            (mk-u 3302 'spine-crawler 35.5 32.5 #:hp 300.0))
                     #:enemy-units elings-10
                     #:mineral-patches (mk-min-patches bx by 9200)
                     #:extra (hasheq 'under-attack? #t))))
  (define trained-q1? (ormap (lambda (a) (equal? a '(train queen))) acts-q1))
  (check-test "T3a-zerg-queen1-unblocked-in-early-survival-crisis"
              trained-q1?
              (format "trained-q1?=~a acts=~a" trained-q1? acts-q1)))

;; ---------------------------------------------------------------------------
;; T3b: Zerg Spine Anchor Kept Tucked at Main When Natural Threatened <= 14t
;; ---------------------------------------------------------------------------
(let ()
  (define rt (make-live-bot-runtime #:bot-name 'Mothman-Z #:race 'Zerg))
  (define bx 32.5) (define by 32.5) (define nx 62.5) (define ny 32.5)
  (define elings-10 (for/list ([i (in-range 10)]) (mk-u (+ 3500 i) 'zergling 60.0 (+ 31.0 (* 0.3 i)) #:hp 35.0)))
  (define acts-sp
    (step-layer2-economy!
     rt (mk-live-obs #:race 'Zerg #:enemy-race 'Zerg #:frame 4200
                     #:minerals 300 #:gas 0 #:supply-used 22 #:supply-cap 36 #:army-supply 2
                     #:base-x bx #:base-y by #:nat-x nx #:nat-y ny
                     #:ally-units (append (mk-workers 'Zerg 16 bx by 3400)
                                          (list (mk-u 3450 'queen 33.5 32.5 #:hp 175.0)))
                     #:ally-buildings (list (mk-u 3460 'hatchery bx by #:hp 1500.0)
                                            (mk-u 3461 'hatchery nx ny #:hp 1500.0)
                                            (mk-u 3462 'spawning-pool 36.0 35.0 #:hp 1000.0))
                     #:enemy-units elings-10
                     #:mineral-patches (mk-min-patches bx by 9300)
                     #:extra (hasheq 'under-attack? #t))))
  (define sp-act (findf (lambda (a) (and (pair? a) (eq? (car a) 'build) (eq? (second a) 'spine-crawler))) acts-sp))
  (define tucked-main?
    (and sp-act
         (< (dist2d (third sp-act) (fourth sp-act) bx by) 12.0)
         (> (dist2d (third sp-act) (fourth sp-act) nx ny) 15.0)))
  (check-test "T3b-zerg-spine-anchor-tucked-at-main-during-natural-breach"
              tucked-main?
              (format "sp-act=~a acts=~a" sp-act acts-sp)))

;; ---------------------------------------------------------------------------
;; T4a, T4b, T4c: Protoss Safe-Headroom Supply-at-Risk & Breach Zealot Hold
;; ---------------------------------------------------------------------------
(let ()
  (define bx 32.5) (define by 32.5) (define nx 62.5) (define ny 32.5)
  (define elings-8 (for/list ([i (in-range 8)]) (mk-u (+ 4200 i) 'zergling 48.0 (+ 31.0 (* 0.4 i)) #:hp 35.0)))
  ;; T4a: 20/39 supply (supply-left=19, 1 threatened ramp Pylon => safe-headroom=11 >= 8): NO replacement Pylon!
  (define rt-a (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss))
  (define acts-a
    (step-layer2-economy!
     rt-a (mk-live-obs #:race 'Protoss #:enemy-race 'Zerg #:frame 2800
                       #:minerals 160 #:gas 0 #:supply-used 20 #:supply-cap 39 #:army-supply 2
                       #:base-x bx #:base-y by #:nat-x nx #:nat-y ny
                       #:ally-units (append (mk-workers 'Protoss 16 bx by 4000)
                                            (list (mk-u 4050 'zealot 35.0 32.5 #:hp 100.0 #:shield 50.0)))
                       #:ally-buildings (list (mk-u 4100 'nexus bx by #:hp 1000.0 #:shield 1000.0)
                                              (mk-u 4101 'pylon 44.0 32.5 #:hp 80.0 #:max-hp 200.0 #:shield 0.0 #:max-shield 200.0 #:under-attack #t)
                                              (mk-u 4102 'pylon 36.0 35.0 #:hp 200.0 #:shield 200.0)
                                              (mk-u 4103 'pylon 30.0 37.0 #:hp 200.0 #:shield 200.0)
                                              (mk-u 4104 'gateway 37.0 33.0 #:hp 500.0 #:shield 500.0 #:order-count 1))
                       #:enemy-units elings-8
                       #:mineral-patches (mk-min-patches bx by 9400)
                       #:extra (hasheq 'under-attack? #t))))
  (define built-pylon-a? (ormap (lambda (a) (and (pair? a) (eq? (car a) 'build) (eq? (second a) 'pylon))) acts-a))
  (check-test "T4a-protoss-supply-at-risk-suppressed-when-safe-headroom-ge-8"
              (not built-pylon-a?)
              (format "built-pylon-a?=~a acts=~a" built-pylon-a? acts-a))

  ;; T4b: 19/23 supply (supply-left=4, 1 threatened Pylon => safe-headroom=-4 < 8): MUST build replacement Pylon!
  (define rt-b (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss))
  (define acts-b
    (step-layer2-economy!
     rt-b (mk-live-obs #:race 'Protoss #:enemy-race 'Zerg #:frame 2800
                       #:minerals 160 #:gas 0 #:supply-used 19 #:supply-cap 23 #:army-supply 2
                       #:base-x bx #:base-y by #:nat-x nx #:nat-y ny
                       #:ally-units (append (mk-workers 'Protoss 15 bx by 4300)
                                            (list (mk-u 4350 'zealot 35.0 32.5 #:hp 100.0 #:shield 50.0)))
                       #:ally-buildings (list (mk-u 4400 'nexus bx by #:hp 1000.0 #:shield 1000.0)
                                              (mk-u 4401 'pylon 36.0 35.0 #:hp 80.0 #:max-hp 200.0 #:shield 0.0 #:max-shield 200.0 #:under-attack #t)
                                              (mk-u 4402 'gateway 37.0 33.0 #:hp 500.0 #:shield 500.0 #:order-count 1))
                       #:enemy-units elings-8
                       #:mineral-patches (mk-min-patches bx by 9410)
                       #:extra (hasheq 'under-attack? #t))))
  (define built-pylon-b? (ormap (lambda (a) (and (pair? a) (eq? (car a) 'build) (eq? (second a) 'pylon))) acts-b))
  (check-test "T4b-protoss-supply-at-risk-replaces-when-safe-headroom-lt-8"
              built-pylon-b?
              (format "built-pylon-b?=~a acts=~a" built-pylon-b? acts-b))

  ;; T4c: 17/23 supply (supply-left=6 >= 6), < 4 combat units, busy Gateway, < 200M during crisis: NO proactive Pylon!
  (define rt-c (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss))
  (define acts-c
    (step-layer2-economy!
     rt-c (mk-live-obs #:race 'Protoss #:enemy-race 'Zerg #:frame 2800
                       #:minerals 140 #:gas 0 #:supply-used 17 #:supply-cap 23 #:army-supply 2
                       #:base-x bx #:base-y by #:nat-x nx #:nat-y ny
                       #:ally-units (append (mk-workers 'Protoss 15 bx by 4500)
                                            (list (mk-u 4550 'zealot 35.0 32.5 #:hp 100.0 #:shield 50.0)))
                       #:ally-buildings (list (mk-u 4600 'nexus bx by #:hp 1000.0 #:shield 1000.0)
                                              (mk-u 4601 'pylon 36.0 35.0 #:hp 200.0 #:shield 200.0)
                                              (mk-u 4602 'gateway 37.0 33.0 #:hp 500.0 #:shield 500.0 #:order-count 1))
                       #:enemy-units elings-8
                       #:mineral-patches (mk-min-patches bx by 9420)
                       #:extra (hasheq 'under-attack? #t))))
  (define built-pylon-c? (ormap (lambda (a) (and (pair? a) (eq? (car a) 'build) (eq? (second a) 'pylon))) acts-c))
  (check-test "T4c-protoss-defers-proactive-pylon-during-crisis-even-with-busy-gw"
              (not built-pylon-c?)
              (format "built-pylon-c?=~a acts=~a" built-pylon-c? acts-c)))

;; ---------------------------------------------------------------------------
;; T5: Protoss Solo Zealot #1 Holds Mineral Pocket Until Reinforced
;; ---------------------------------------------------------------------------
(let ()
  (define bx 32.5) (define by 32.5) (define nx 62.5) (define ny 32.5)
  (define bldgs-unsealed
    (list (mk-u 5000 'nexus bx by #:hp 1000.0 #:shield 1000.0)
          (mk-u 5001 'pylon 44.0 34.0 #:hp 200.0 #:shield 200.0)
          (mk-u 5002 'gateway 46.0 36.0 #:hp 500.0 #:shield 500.0)))
  (define elings-outer
    (for/list ([i (in-range 8)]) (mk-u (+ 5200 i) 'zergling 52.0 (+ 31.0 (* 0.4 i)) #:hp 35.0)))
  ;; (a) Solo Zealot #1 out near ramp (46.0, 32.5) -> leased & pulled back to main mineral pocket
  (define rt-z1 (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss))
  (define acts-z1
    (step-layer2-economy!
     rt-z1 (mk-live-obs #:race 'Protoss #:enemy-race 'Zerg #:frame 2800
                        #:minerals 80 #:gas 0 #:supply-used 18 #:supply-cap 23 #:army-supply 2
                        #:base-x bx #:base-y by #:nat-x nx #:nat-y ny
                        #:ally-units (append (mk-workers 'Protoss 15 bx by 5100)
                                             (list (mk-u 5150 'zealot 46.0 32.5 #:hp 100.0 #:shield 50.0)))
                        #:ally-buildings bldgs-unsealed
                        #:enemy-units elings-outer
                        #:mineral-patches (mk-min-patches bx by 9500)
                        #:extra (hasheq 'under-attack? #t))))
  (define move-z1 (findf (lambda (a) (and (pair? a) (eq? (car a) 'move) (= (second a) 5150))) acts-z1))
  (define lease-z1 (hash-ref (rt-role-leases rt-z1) 5150 #f))
  (define z1-pulled-to-pocket?
    (and move-z1
         (< (third move-z1) bx)
         (unit-role-lease? lease-z1)
         (eq? (unit-role-lease-role lease-z1) 'door-guard)))
  ;; (b) Enemy Ling breaches into mineral pocket <= 7.0t of Nexus -> Zealot #1 attacks that Ling!
  (define rt-z1b (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss))
  (define acts-z1b
    (step-layer2-economy!
     rt-z1b (mk-live-obs #:race 'Protoss #:enemy-race 'Zerg #:frame 2810
                         #:minerals 80 #:gas 0 #:supply-used 18 #:supply-cap 23 #:army-supply 2
                         #:base-x bx #:base-y by #:nat-x nx #:nat-y ny
                         #:ally-units (append (mk-workers 'Protoss 15 bx by 5100)
                                              (list (mk-u 5150 'zealot 30.0 32.5 #:hp 100.0 #:shield 50.0)))
                         #:ally-buildings bldgs-unsealed
                         #:enemy-units (cons (mk-u 5299 'zergling 34.5 32.5 #:hp 35.0) elings-outer)
                         #:mineral-patches (mk-min-patches bx by 9500)
                         #:extra (hasheq 'under-attack? #t))))
  (define z1-fought-breacher?
    (ormap (lambda (a) (equal? a '(attack-unit 5150 5299))) acts-z1b))
  ;; (c) Zealot #2 arrives (2 Zealots) -> solo hold releases (NO mineral-pocket move on 5150)!
  (define rt-z2 (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss))
  (define acts-z2
    (step-layer2-economy!
     rt-z2 (mk-live-obs #:race 'Protoss #:enemy-race 'Zerg #:frame 2850
                        #:minerals 80 #:gas 0 #:supply-used 20 #:supply-cap 23 #:army-supply 4
                        #:base-x bx #:base-y by #:nat-x nx #:nat-y ny
                        #:ally-units (append (mk-workers 'Protoss 15 bx by 5100)
                                             (list (mk-u 5150 'zealot 46.0 32.5 #:hp 100.0 #:shield 50.0)
                                                   (mk-u 5151 'zealot 45.0 33.0 #:hp 100.0 #:shield 50.0)))
                        #:ally-buildings bldgs-unsealed
                        #:enemy-units elings-outer
                        #:mineral-patches (mk-min-patches bx by 9500)
                        #:extra (hasheq 'under-attack? #t))))
  (define z2-released?
    (not (ormap (lambda (a) (and (pair? a) (eq? (car a) 'move) (= (second a) 5150) (< (third a) bx))) acts-z2)))
  (check-test "T5-protoss-solo-zealot1-holds-mineral-pocket-until-reinforced"
              (and z1-pulled-to-pocket? z1-fought-breacher? z2-released?)
              (format "pulled?=~a fought?=~a rel?=~a move=~a" z1-pulled-to-pocket? z1-fought-breacher? z2-released? move-z1)))

;; ---------------------------------------------------------------------------
;; T6a: Zerg Never Fires Blind Pre-Queen #1 Spines Without Breach / Threat <= 36t
;; ---------------------------------------------------------------------------
(let ()
  (define rt (make-live-bot-runtime #:bot-name 'Mothman-Z #:race 'Zerg))
  (define bx 32.5) (define by 32.5) (define nx 62.5) (define ny 32.5)
  ;; Peaceful 2:00 ZvT, Pool just finished, 0 Queens, 0 enemies within 36t, even with loss-recovery boost-sd
  (define acts-no-spine
    (step-layer2-economy!
     rt (mk-live-obs #:race 'Zerg #:enemy-race 'Terran #:frame 2700
                     #:minerals 225 #:gas 0 #:supply-used 20 #:supply-cap 28 #:army-supply 0
                     #:base-x bx #:base-y by #:nat-x nx #:nat-y ny
                     #:ally-units (mk-workers 'Zerg 18 bx by 6000)
                     #:ally-buildings (list (mk-u 6100 'hatchery bx by #:hp 1500.0)
                                            (mk-u 6101 'hatchery nx ny #:hp 1500.0)
                                            (mk-u 6102 'spawning-pool 36.0 35.0 #:hp 1000.0))
                     #:enemy-units '()
                     #:mineral-patches (mk-min-patches bx by 9600)
                     #:extra (hasheq 'under-early-cheese? #t
                                     'loss-recovery-state (hasheq 'boost-static-defense? #t)))))
  (define built-blind-spine?
    (ormap (lambda (a) (and (pair? a) (eq? (car a) 'build) (eq? (second a) 'spine-crawler))) acts-no-spine))
  (check-test "T6a-zerg-no-blind-pre-queen1-spines"
              (not built-blind-spine?)
              (format "built-blind-spine?=~a acts=~a" built-blind-spine? acts-no-spine)))

;; ---------------------------------------------------------------------------
;; T6b: ZvT Spire Unblocked vs >= 4 Siege Tanks Even Before Hive Starts
;; ---------------------------------------------------------------------------
(let ()
  (define rt (make-live-bot-runtime #:bot-name 'Mothman-Z #:race 'Zerg))
  (define bx 32.5) (define by 32.5) (define nx 62.5) (define ny 32.5)
  (define tanks-4
    (for/list ([i (in-range 4)]) (mk-u (+ 7200 i) 'siege-tank-sieged 100.0 (+ 80.0 (* 2.0 i)) #:hp 175.0)))
  (define roaches-14
    (for/list ([i (in-range 14)]) (mk-u (+ 7100 i) 'roach 66.0 (+ 31.0 (* 0.3 i)) #:hp 145.0)))
  (define acts-spire
    (step-layer2-economy!
     rt (mk-live-obs #:race 'Zerg #:enemy-race 'Terran #:frame 12000
                     #:minerals 450 #:gas 350 #:supply-used 76 #:supply-cap 110 #:army-supply 28
                     #:mineral-harvesters 36 #:vespene-harvesters 12
                     #:base-x bx #:base-y by #:nat-x nx #:nat-y ny
                     #:ally-units (append (mk-workers 'Zerg 42 bx by 7000)
                                          (list (mk-u 7090 'queen 34.0 32.5 #:hp 175.0)
                                                (mk-u 7091 'queen 64.0 32.5 #:hp 175.0)
                                                (mk-u 7092 'overlord 32.5 30.0 #:hp 200.0 #:flying #t))
                                          roaches-14)
                     #:ally-buildings (list (mk-u 7300 'lair bx by #:hp 2000.0)
                                            (mk-u 7301 'hatchery nx ny #:hp 1500.0)
                                            (mk-u 7310 'hatchery 32.5 62.5 #:hp 1500.0)
                                            (mk-u 7302 'spawning-pool 36.0 35.0 #:hp 1000.0)
                                            (mk-u 7303 'roach-warren 38.0 34.0 #:hp 850.0)
                                            (mk-u 7304 'hydralisk-den 38.0 37.0 #:hp 850.0)
                                            (mk-u 7305 'infestation-pit 34.0 37.0 #:hp 850.0 #:build-progress 0.5)
                                            (mk-u 7306 'extractor 30.0 36.0 #:hp 500.0)
                                            (mk-u 7307 'extractor 35.0 29.0 #:hp 500.0)
                                            (mk-u 7308 'extractor 60.0 36.0 #:hp 500.0)
                                            (mk-u 7309 'extractor 65.0 29.0 #:hp 500.0))
                     #:enemy-units tanks-4
                     #:mineral-patches (mk-min-patches bx by 9700)
                     #:extra (hasheq 'researched-upgrades '(metabolic-boost)))))
  (define built-spire?
    (ormap (lambda (a) (and (pair? a) (eq? (car a) 'build) (eq? (second a) 'spire))) acts-spire))
  (check-test "T6b-zerg-zvt-spire-unblocked-vs-4-siege-tanks-before-hive"
              built-spire?
              (format "built-spire?=~a acts=~a" built-spire? acts-spire)))

;; ---------------------------------------------------------------------------
;; T7 (#3249/#3250): Protoss 1-Base Zealot Dump Respects Natural Nexus Escrow
;; ---------------------------------------------------------------------------
(let ()
  (define rt (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss))
  (define bx 32.5) (define by 32.5) (define nx 62.5) (define ny 32.5)
  (define acts-nx-save
    (step-layer2-economy!
     rt (mk-live-obs #:race 'Protoss #:enemy-race 'Protoss #:frame 3128
                     #:minerals 335 #:gas 150 #:supply-used 24 #:supply-cap 39 #:army-supply 4
                     #:mineral-harvesters 16 #:vespene-harvesters 6
                     #:base-x bx #:base-y by #:nat-x nx #:nat-y ny
                     #:ally-units (append (mk-workers 'Protoss 20 bx by 8000)
                                          (list (mk-u 8050 'stalker 38.0 32.5 #:hp 80.0 #:shield 80.0)
                                                (mk-u 8051 'stalker 39.0 32.5 #:hp 80.0 #:shield 80.0)))
                     #:ally-buildings (list (mk-u 8100 'nexus bx by #:hp 1000.0 #:shield 1000.0)
                                            (mk-u 8101 'pylon 36.0 35.0 #:hp 200.0 #:shield 200.0)
                                            (mk-u 8102 'pylon 30.0 36.0 #:hp 200.0 #:shield 200.0)
                                            (mk-u 8103 'gateway 37.0 33.0 #:hp 500.0 #:shield 500.0)
                                            (mk-u 8104 'cybernetics-core 35.0 37.0 #:hp 550.0 #:shield 550.0))
                     #:enemy-units '()
                     #:mineral-patches (mk-min-patches bx by 9800))))
  (define trained-zealot? (ormap (lambda (a) (equal? a '(train zealot))) acts-nx-save))
  (check-test "T7-protoss-1base-zealot-dump-respects-natural-nexus-escrow"
              (not trained-zealot?)
              (format "trained-zealot?=~a acts=~a" trained-zealot? acts-nx-save)))

;; ---------------------------------------------------------------------------
;; T8a & T8b (#3249/#3250): Zerg Ready HydraDen Trains Hydralisks vs Phoenix
;; and Crisis Roaches Never Drain AA Gas When Phoenixes Dip Into Fog
;; ---------------------------------------------------------------------------
(let ()
  (define bx 32.5) (define by 32.5) (define nx 62.5) (define ny 32.5)
  (define z-bldgs
    (list (mk-u 8200 'lair bx by #:hp 2000.0)
          (mk-u 8201 'hatchery nx ny #:hp 1500.0)
          (mk-u 8202 'hatchery 32.5 62.5 #:hp 1500.0)
          (mk-u 8203 'spawning-pool 36.0 35.0 #:hp 1000.0)
          (mk-u 8204 'roach-warren 38.0 34.0 #:hp 850.0)
          (mk-u 8205 'hydralisk-den 38.0 37.0 #:hp 850.0)
          (mk-u 8206 'extractor 30.0 36.0 #:hp 500.0)
          (mk-u 8207 'extractor 35.0 29.0 #:hp 500.0)
          (mk-u 8208 'extractor 60.0 36.0 #:hp 500.0)
          (mk-u 8209 'extractor 65.0 29.0 #:hp 500.0)
          (mk-u 8215 'spore-crawler 31.0 32.5 #:hp 400.0)
          (mk-u 8216 'spore-crawler 61.0 32.5 #:hp 400.0)
          (mk-u 8217 'spore-crawler 31.0 62.5 #:hp 400.0)))
  (define larvae-5 (for/list ([i (in-range 5)]) (mk-u (+ 8220 i) 'larva 32.5 (+ 30.0 (* 0.3 i)) #:hp 25.0)))
  (define roaches-14 (for/list ([i (in-range 14)]) (mk-u (+ 8240 i) 'roach 56.0 (+ 31.0 (* 0.3 i)) #:hp 145.0)))
  (define phoenix-5 (for/list ([i (in-range 5)]) (mk-u (+ 8300 i) 'phoenix 85.0 (+ 40.0 (* 1.5 i)) #:hp 120.0 #:shield 60.0 #:flying #t)))
  (define rt-a (make-live-bot-runtime #:bot-name 'Mothman-Z #:race 'Zerg))
  (define acts-hydra
    (step-layer2-economy!
     rt-a (mk-live-obs #:race 'Zerg #:enemy-race 'Protoss #:frame 7200
                       #:minerals 250 #:gas 100 #:supply-used 72 #:supply-cap 110 #:army-supply 28
                       #:mineral-harvesters 36 #:vespene-harvesters 12
                       #:base-x bx #:base-y by #:nat-x nx #:nat-y ny
                       #:ally-units (append (mk-workers 'Zerg 42 bx by 8260)
                                            (list (mk-u 8210 'queen 34.0 32.5 #:hp 175.0)
                                                  (mk-u 8211 'queen 64.0 32.5 #:hp 175.0)
                                                  (mk-u 8212 'overlord 32.5 30.0 #:hp 200.0 #:flying #t)
                                                  (mk-u 8213 'overseer 33.5 30.0 #:hp 200.0 #:flying #t))
                                            roaches-14 larvae-5)
                       #:ally-buildings z-bldgs
                       #:enemy-units phoenix-5
                       #:mineral-patches (mk-min-patches bx by 9810)
                       #:extra (hasheq 'enable-opponent-world-model #t))))
  (define trained-hydra? (ormap (lambda (a) (equal? a '(train hydralisk))) acts-hydra))
  (check-test "T8a-zerg-ready-hydraden-trains-hydralisk-vs-phoenix-not-spire-deadlock"
              trained-hydra?
              (format "trained-hydra?=~a acts=~a" trained-hydra? acts-hydra))

  ;; T8b: Phoenixes dip into fog while ground crisis triggers -> crisis Roaches MUST NOT drain gas from Hydralisks!
  (define rt-b (make-live-bot-runtime #:bot-name 'Mothman-Z #:race 'Zerg))
  ;; Frame 7200: seed OWM with 5 Phoenixes (plus 2 Mutalisks/VoidRays? No, 5 Phoenixes = real AA!)
  ;; Use 3 VoidRays + 3 Phoenixes so `zerg-real-anti-air-threat?` persists cleanly via OWM when fogged!
  (define air-owm
    (append (for/list ([i (in-range 3)]) (mk-u (+ 8350 i) 'void-ray 85.0 (+ 40.0 (* 1.5 i)) #:hp 150.0 #:shield 100.0 #:flying #t))
            (for/list ([i (in-range 3)]) (mk-u (+ 8360 i) 'phoenix 85.0 (+ 46.0 (* 1.5 i)) #:hp 120.0 #:shield 60.0 #:flying #t))))
  (step-layer2-economy!
   rt-b (mk-live-obs #:race 'Zerg #:enemy-race 'Protoss #:frame 7200
                     #:minerals 200 #:gas 95 #:supply-used 52 #:supply-cap 90 #:army-supply 6
                     #:mineral-harvesters 30 #:vespene-harvesters 9
                     #:base-x bx #:base-y by #:nat-x nx #:nat-y ny
                     #:ally-units (append (mk-workers 'Zerg 36 bx by 8370)
                                          (list (mk-u 8310 'queen 34.0 32.5 #:hp 175.0)
                                                (mk-u 8311 'overlord 32.5 30.0 #:hp 200.0 #:flying #t))
                                          larvae-5)
                     #:ally-buildings z-bldgs
                     #:enemy-units air-owm
                     #:mineral-patches (mk-min-patches bx by 9820)
                     #:extra (hasheq 'enable-opponent-world-model #t)))
  ;; Frame 7260: air units fogged, 4 ground Stalkers attacking natural (early-survival-crisis / ground threat)
  (define stalks-4 (for/list ([i (in-range 4)]) (mk-u (+ 8390 i) 'stalker 66.0 (+ 31.0 (* 0.5 i)) #:hp 80.0 #:shield 80.0)))
  (define acts-fog
    (step-layer2-economy!
     rt-b (mk-live-obs #:race 'Zerg #:enemy-race 'Protoss #:frame 7260
                       #:minerals 200 #:gas 95 #:supply-used 52 #:supply-cap 90 #:army-supply 6
                       #:mineral-harvesters 30 #:vespene-harvesters 9
                       #:base-x bx #:base-y by #:nat-x nx #:nat-y ny
                       #:ally-units (append (mk-workers 'Zerg 36 bx by 8370)
                                            (list (mk-u 8310 'queen 34.0 32.5 #:hp 175.0)
                                                  (mk-u 8311 'overlord 32.5 30.0 #:hp 200.0 #:flying #t))
                                            larvae-5)
                       #:ally-buildings z-bldgs
                       #:enemy-units stalks-4
                       #:mineral-patches (mk-min-patches bx by 9820)
                       #:extra (hasheq 'enable-opponent-world-model #t 'under-attack? #t))))
  (define trained-roach-fog? (ormap (lambda (a) (equal? a '(train roach))) acts-fog))
  (check-test "T8b-zerg-crisis-roach-does-not-drain-aa-gas-when-air-fogged"
              (not trained-roach-fog?)
              (format "trained-roach?=~a acts=~a" trained-roach-fog? acts-fog)))

;; ---------------------------------------------------------------------------
;; T9a & T9b (#3249/#3250): Protoss 1-Base Blocked-Nat Reserve Early Release
;; and Light-Attack Immortal Escrow Protection vs Armored Ground
;; ---------------------------------------------------------------------------
(let ()
  (define bx 32.5) (define by 32.5) (define nx 62.5) (define ny 32.5)
  ;; T9a: 1-base Protoss issued Nexus at f=3700, Probe dropped 880 & oledger expired by f=3760 (+60f >= 48f)
  (define rt-nat (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss))
  (step-layer2-economy!
   rt-nat (mk-live-obs #:race 'Protoss #:enemy-race 'Protoss #:frame 3700
                       #:minerals 420 #:gas 50 #:supply-used 22 #:supply-cap 31 #:army-supply 2
                       #:base-x bx #:base-y by #:nat-x nx #:nat-y ny
                       #:ally-units (mk-workers 'Protoss 18 bx by 8500)
                       #:ally-buildings (list (mk-u 8550 'nexus bx by #:hp 1000.0 #:shield 1000.0)
                                              (mk-u 8551 'pylon 36.0 35.0 #:hp 200.0 #:shield 200.0)
                                              (mk-u 8552 'gateway 37.0 33.0 #:hp 500.0 #:shield 500.0))
                       #:mineral-patches (mk-min-patches bx by 9830)))
  (hash-set! (rt-wall-state rt-nat) 'l86c-nexus-issue-frame 3700)
  (hash-set! (rt-wall-state rt-nat) 'l86c-nexus-issue-base-cnt 1)
  (step-layer2-economy!
   rt-nat (mk-live-obs #:race 'Protoss #:enemy-race 'Protoss #:frame 3760
                       #:minerals 420 #:gas 50 #:supply-used 22 #:supply-cap 31 #:army-supply 2
                       #:base-x bx #:base-y by #:nat-x nx #:nat-y ny
                       #:ally-units (mk-workers 'Protoss 18 bx by 8500)
                       #:ally-buildings (list (mk-u 8550 'nexus bx by #:hp 1000.0 #:shield 1000.0)
                                              (mk-u 8551 'pylon 36.0 35.0 #:hp 200.0 #:shield 200.0)
                                              (mk-u 8552 'gateway 37.0 33.0 #:hp 500.0 #:shield 500.0))
                       #:mineral-patches (mk-min-patches bx by 9830)))
  (define res-at-60f (hash-ref (rt-door-state rt-nat) 'l86c-nexus-inflight-reserve-min 999))
  (check-test "T9a-protoss-1base-blocked-nat-releases-inflight-reserve-at-48f"
              (= res-at-60f 0)
              (format "res-at-60f=~a" res-at-60f))

  ;; T9b: Light under-attack with army-supply >= 16 vs >= 3 enemy Immortals keeps Immortal escrow active!
  (define rt-imm (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss))
  (define stalkers-10 (for/list ([i (in-range 10)]) (mk-u (+ 8600 i) 'stalker 56.0 (+ 30.0 (* 0.4 i)) #:hp 80.0 #:shield 80.0)))
  (define e-imms-4 (for/list ([i (in-range 4)]) (mk-u (+ 8700 i) 'immortal 74.0 (+ 31.0 (* 0.8 i)) #:hp 200.0 #:shield 100.0)))
  (define acts-imm
    (step-layer2-economy!
     rt-imm (mk-live-obs #:race 'Protoss #:enemy-race 'Protoss #:frame 9000
                         #:minerals 220 #:gas 120 #:supply-used 60 #:supply-cap 94 #:army-supply 20
                         #:mineral-harvesters 32 #:vespene-harvesters 12
                         #:base-x bx #:base-y by #:nat-x nx #:nat-y ny
                         #:ally-units (append (mk-workers 'Protoss 36 bx by 8630)
                                              (list (mk-u 8620 'observer 54.0 32.5 #:hp 40.0 #:shield 20.0 #:flying #t))
                                              stalkers-10)
                         #:ally-buildings (list (mk-u 8750 'nexus bx by #:hp 1000.0 #:shield 1000.0)
                                                (mk-u 8751 'nexus nx ny #:hp 1000.0 #:shield 1000.0)
                                                (mk-u 8752 'pylon 36.0 35.0 #:hp 200.0 #:shield 200.0)
                                                (mk-u 8753 'warp-gate 37.0 33.0 #:hp 500.0 #:shield 500.0)
                                                (mk-u 8754 'warp-gate 40.0 33.0 #:hp 500.0 #:shield 500.0)
                                                (mk-u 8755 'cybernetics-core 35.0 37.0 #:hp 550.0 #:shield 550.0)
                                                (mk-u 8756 'twilight-council 33.0 39.0 #:hp 500.0 #:shield 500.0)
                                                (mk-u 8757 'robotics-facility 39.0 37.0 #:hp 450.0 #:shield 450.0))
                         #:enemy-units e-imms-4
                         #:mineral-patches (mk-min-patches bx by 9840)
                         #:extra (hasheq 'under-attack? #t 'researched-upgrades '(warp-gate-research blink)))))
  (define drained-stalker?
    (ormap (lambda (a) (and (pair? a) (memq (car a) '(train warp-in)) (eq? (second a) 'stalker))) acts-imm))
  (check-test "T9b-protoss-light-attack-keeps-immortal-escrow-vs-armored-ground"
              (not drained-stalker?)
              (format "drained-stalker?=~a acts=~a" drained-stalker? acts-imm)))

;; ---------------------------------------------------------------------------
;; T10 (#3256/#3257): Terran 1-Base Never Drops Proxy Engineering Bay Nat-Block
;; ---------------------------------------------------------------------------
(let ()
  (define rt (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define bx 32.5) (define by 32.5) (define nx 62.5) (define ny 32.5)
  (define scout-scv (mk-u 9010 'scv 110.0 136.0 #:hp 45.0))
  (define acts-t1b
    (step-layer2-economy!
     rt (mk-live-obs #:race 'Terran #:enemy-race 'Protoss #:frame 1500
                     #:minerals 250 #:gas 0 #:supply-used 18 #:supply-cap 23 #:army-supply 0
                     #:mineral-harvesters 16 #:vespene-harvesters 0
                     #:base-x bx #:base-y by #:nat-x nx #:nat-y ny
                     #:ally-units (cons scout-scv (mk-workers 'Terran 16 bx by 9020))
                     #:ally-buildings (list (mk-u 9050 'command-center bx by #:hp 1500.0)
                                            (mk-u 9051 'supply-depot 42.0 32.5 #:hp 400.0)
                                            (mk-u 9052 'barracks 42.0 30.0 #:hp 1000.0))
                     #:enemy-buildings (list (mk-u 9090 'nexus 136.0 136.0 #:hp 1000.0 #:shield 1000.0))
                     #:mineral-patches (mk-min-patches bx by 9850)
                     #:extra (hasheq 'enemy-natural-x 110.0 'enemy-natural-y 136.0))))
  (define built-ebay?
    (ormap (lambda (a) (and (pair? a) (eq? (car a) 'build) (eq? (second a) 'engineering-bay))) acts-t1b))
  (check-test "T10-terran-1base-no-proxy-ebay-nat-block"
              (not built-ebay?)
              (format "built-ebay?=~a acts=~a" built-ebay? acts-t1b)))

;; ---------------------------------------------------------------------------
;; T11 (#3256/#3257): Terran Liberator Not Deadlocked by sp-tank-gas-ok?
;; ---------------------------------------------------------------------------
(let ()
  (define rt (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define bx 32.5) (define by 32.5) (define nx 62.5) (define ny 32.5)
  (define e-tanks-6 (for/list ([i (in-range 6)]) (mk-u (+ 9200 i) 'siege-tank-sieged 105.0 (+ 80.0 (* 2.0 i)) #:hp 175.0)))
  (define e-libs-2 (list (mk-u 9380 'liberator 106.0 80.0 #:hp 180.0 #:flying #t)
                         (mk-u 9381 'liberator 108.0 80.0 #:hp 180.0 #:flying #t)))
  (define marines-12 (for/list ([i (in-range 12)]) (mk-u (+ 9220 i) 'marine 58.0 (+ 30.0 (* 0.3 i)) #:hp 45.0)))
  (define ally-viks-6 (for/list ([i (in-range 6)]) (mk-u (+ 9280 i) 'viking-fighter 54.0 (+ 32.5 (* 1.0 i)) #:hp 135.0 #:flying #t)))
  (define acts-lib
    (step-layer2-economy!
     rt (mk-live-obs #:race 'Terran #:enemy-race 'Terran #:frame 9500
                     #:minerals 200 #:gas 150 #:supply-used 96 #:supply-cap 140 #:army-supply 44
                     #:mineral-harvesters 48 #:vespene-harvesters 12
                     #:base-x bx #:base-y by #:nat-x nx #:nat-y ny
                     #:ally-units (append (mk-workers 'Terran 56 bx by 9240)
                                          marines-12 ally-viks-6
                                          (list (mk-u 9210 'siege-tank 56.0 32.5 #:hp 175.0)
                                                (mk-u 9211 'siege-tank 57.0 34.5 #:hp 175.0)
                                                (mk-u 9212 'medivac 55.0 32.5 #:hp 150.0 #:flying #t)
                                                (mk-u 9213 'medivac 55.0 34.5 #:hp 150.0 #:flying #t)))
                     #:ally-buildings (list (mk-u 9300 'orbital-command bx by #:hp 1500.0 #:order-count 1)
                                            (mk-u 9301 'orbital-command nx ny #:hp 1500.0 #:order-count 1)
                                            (mk-u 9302 'orbital-command 32.5 62.5 #:hp 1500.0 #:order-count 1)
                                            (mk-u 9321 'orbital-command 62.5 62.5 #:hp 1500.0 #:order-count 1)
                                            (hash-set (mk-u 9303 'barracks 40.0 32.0 #:hp 1000.0) 'addon 'barracks-techlab)
                                            (mk-u 9322 'barracks-techlab 42.5 32.0 #:hp 400.0)
                                            (hash-set (mk-u 9317 'barracks 40.0 29.0 #:hp 1000.0) 'addon 'barracks-reactor)
                                            (mk-u 9323 'barracks-reactor 42.5 29.0 #:hp 400.0)
                                            (hash-set (mk-u 9318 'barracks 40.0 26.0 #:hp 1000.0) 'addon 'barracks-reactor)
                                            (mk-u 9324 'barracks-reactor 42.5 26.0 #:hp 400.0)
                                            (hash-set (mk-u 9304 'factory 40.0 36.0 #:hp 1250.0 #:order-count 0) 'addon 'factory-techlab)
                                            (mk-u 9305 'factory-techlab 42.5 36.0 #:hp 400.0)
                                            (hash-set (mk-u 9325 'factory 40.0 40.0 #:hp 1250.0 #:order-count 1) 'addon 'factory-techlab)
                                            (mk-u 9326 'factory-techlab 42.5 40.0 #:hp 400.0)
                                            (hash-set (mk-u 9306 'starport 38.0 44.0 #:hp 1300.0) 'addon 'starport-reactor)
                                            (mk-u 9307 'starport-reactor 40.5 44.0 #:hp 400.0)
                                            (mk-u 9308 'fusion-core 34.0 38.0 #:hp 750.0 #:order-count 1)
                                            (mk-u 9309 'armory 34.0 41.0 #:hp 750.0 #:order-count 1)
                                            (mk-u 9310 'engineering-bay 30.0 38.0 #:hp 850.0 #:order-count 1)
                                            (mk-u 9311 'refinery 30.0 36.0 #:hp 500.0)
                                            (mk-u 9312 'refinery 35.0 29.0 #:hp 500.0)
                                            (mk-u 9313 'refinery 60.0 36.0 #:hp 500.0)
                                            (mk-u 9314 'refinery 65.0 29.0 #:hp 500.0)
                                            (mk-u 9315 'refinery 30.0 66.0 #:hp 500.0)
                                            (mk-u 9316 'refinery 35.0 59.0 #:hp 500.0))
                     #:enemy-units (append e-tanks-6 e-libs-2)
                     #:enemy-buildings (list (mk-u 9390 'command-center 136.0 136.0 #:hp 1500.0))
                     #:mineral-patches (mk-min-patches bx by 9860))))
  (define trained-lib? (ormap (lambda (a) (equal? a '(train liberator))) acts-lib))
  (check-test "T11-terran-liberator-not-deadlocked-by-sp-tank-gas-guard"
              trained-lib?
              (format "trained-lib?=~a acts=~a" trained-lib? acts-lib)))

;; ---------------------------------------------------------------------------
;; T12 (#3256/#3257): Protoss Crisis Immortal Does Not Drain 165G Colossus Save
;; ---------------------------------------------------------------------------
(let ()
  (define rt (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss))
  (define bx 32.5) (define by 32.5) (define nx 62.5) (define ny 32.5)
  (define e-bio (for/list ([i (in-range 18)]) (mk-u (+ 9400 i) 'marine 72.0 (+ 30.0 (* 0.3 i)) #:hp 45.0)))
  (define stalkers-6 (for/list ([i (in-range 6)]) (mk-u (+ 9430 i) 'stalker 58.0 (+ 31.0 (* 0.4 i)) #:hp 80.0 #:shield 80.0)))
  (define acts-col
    (step-layer2-economy!
     rt (mk-live-obs #:race 'Protoss #:enemy-race 'Terran #:frame 12316
                     #:minerals 355 #:gas 165 #:supply-used 62 #:supply-cap 94 #:army-supply 16
                     #:mineral-harvesters 32 #:vespene-harvesters 12
                     #:base-x bx #:base-y by #:nat-x nx #:nat-y ny
                     #:ally-units (append (mk-workers 'Protoss 36 bx by 9440)
                                          (list (mk-u 9420 'observer 56.0 32.5 #:hp 40.0 #:shield 20.0 #:flying #t)
                                                (mk-u 9421 'immortal 57.0 32.5 #:hp 200.0 #:shield 100.0))
                                          stalkers-6)
                     #:ally-buildings (list (mk-u 9500 'nexus bx by #:hp 1000.0 #:shield 1000.0)
                                            (mk-u 9501 'nexus nx ny #:hp 1000.0 #:shield 1000.0)
                                            (mk-u 9502 'pylon 36.0 35.0 #:hp 200.0 #:shield 200.0)
                                            (mk-u 9503 'warp-gate 37.0 33.0 #:hp 500.0 #:shield 500.0)
                                            (mk-u 9504 'cybernetics-core 35.0 37.0 #:hp 550.0 #:shield 550.0)
                                            (mk-u 9505 'robotics-facility 39.0 37.0 #:hp 450.0 #:shield 450.0)
                                            (mk-u 9506 'robotics-bay 42.0 37.0 #:hp 500.0 #:shield 500.0))
                     #:enemy-units e-bio
                     #:mineral-patches (mk-min-patches bx by 9870)
                     #:extra (hasheq 'under-attack? #t 'researched-upgrades '(warp-gate-research)))))
  (define trained-imm? (ormap (lambda (a) (equal? a '(train immortal))) acts-col))
  (check-test "T12-protoss-crisis-immortal-does-not-drain-colossus-165g-escrow"
              (not trained-imm?)
              (format "trained-imm?=~a acts=~a" trained-imm? acts-col)))

;; ---------------------------------------------------------------------------
;; T13 (#3256/#3257): Zerg 2-Base >=5 Queens Caps air-queen-surge? for 3rd Hatch
;; ---------------------------------------------------------------------------
(let ()
  (define rt (make-live-bot-runtime #:bot-name 'Mothman-Z #:race 'Zerg))
  (define bx 32.5) (define by 32.5) (define nx 62.5) (define ny 32.5)
  (define queens-5 (for/list ([i (in-range 5)]) (mk-u (+ 9600 i) 'queen (+ 34.0 (* 1.0 i)) 32.5 #:hp 175.0)))
  (define banshees-2 (list (mk-u 9650 'banshee 95.0 70.0 #:hp 140.0 #:flying #t)
                           (mk-u 9651 'banshee 97.0 72.0 #:hp 140.0 #:flying #t)))
  (define acts-q5
    (step-layer2-economy!
     rt (mk-live-obs #:race 'Zerg #:enemy-race 'Terran #:frame 6500
                     #:minerals 260 #:gas 100 #:supply-used 52 #:supply-cap 78 #:army-supply 12
                     #:mineral-harvesters 32 #:vespene-harvesters 6
                     #:base-x bx #:base-y by #:nat-x nx #:nat-y ny
                     #:ally-units (append (mk-workers 'Zerg 36 bx by 9610)
                                          queens-5
                                          (list (mk-u 9660 'hydralisk 56.0 32.5 #:hp 90.0)
                                                (mk-u 9661 'hydralisk 57.0 32.5 #:hp 90.0)
                                                (mk-u 9662 'overlord 32.5 30.0 #:hp 200.0 #:flying #t)
                                                (mk-u 9663 'overseer 33.5 30.0 #:hp 200.0 #:flying #t)))
                     #:ally-buildings (list (mk-u 9700 'lair bx by #:hp 2000.0)
                                            (mk-u 9701 'hatchery nx ny #:hp 1500.0)
                                            (mk-u 9702 'spawning-pool 36.0 35.0 #:hp 1000.0)
                                            (mk-u 9703 'hydralisk-den 38.0 37.0 #:hp 850.0)
                                            (mk-u 9704 'extractor 30.0 36.0 #:hp 500.0)
                                            (mk-u 9705 'extractor 35.0 29.0 #:hp 500.0))
                     #:enemy-units banshees-2
                     #:mineral-patches (mk-min-patches bx by 9880))))
  (define trained-q6? (ormap (lambda (a) (equal? a '(train queen))) acts-q5))
  (check-test "T13-zerg-2base-5queens-caps-air-queen-surge-for-3rd-hatch"
              (not trained-q6?)
              (format "trained-q6?=~a acts=~a" trained-q6? acts-q5)))

(printf "=== Loop 92 Runtime Defense Summary: ~a/~a passed, ~a failed ===\n"
        pass-count (+ pass-count fail-count) fail-count)
(when (> fail-count 0) (exit 1))
