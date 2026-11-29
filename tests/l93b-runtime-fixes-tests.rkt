#lang racket/base

;; =============================================================================
;; Loop 93B Lane 1 Runtime Verification Suite (`lib/bot-runtime.rkt`):
;;   T1a-T1f : Terran Medivac-2 / Viking-cap fix (pure Bio+Medivac & ground Hydras
;;             scale Medivacs without Viking spam; TvT Factory/Tank/Viking restores
;;             Viking air control >= max(6, enemy+2); `cap-air-vik-floor` preserves
;;             Test 34 co-production vs 1 BC and prioritizes Vikings vs 6 Tempests).
;;   T2a-T2b : Protoss `crisis-inmain-gate?` routes through in-main-only SimCity
;;             with >=2.0t building gap, non-ramp-wall Pylon preference & clear egress.
;;   T3a-T3f : Terran wall Depot raise pulls/holds nearby Marines without L3/L4
;;             attack overwrite (`sc2-nc-11`), preserves `novel-56` behind-wall fire,
;;             and ignores <3 non-rush scouting workers while raising vs >=3 or combat.
;;   T4a-T4b : Protoss `fleet-beacon` exempt from `l2-crisis-tech-bldg-deferred?`
;;             under attack vs enemy Tempests; Terran `factory-techlab` bypasses
;;             `l2-terran-protect-oc1-min?` during ground Cannon Rush breakout.
;; =============================================================================

(require racket/list
         racket/math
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

(define (dist2d ax ay bx by)
  (sqrt (+ (sqr (- ax bx)) (sqr (- ay by)))))

(define (pt-seg-dist px py ax ay bx by)
  (define dx (- bx ax)) (define dy (- by ay))
  (define len2 (+ (* dx dx) (* dy dy)))
  (define t (if (<= len2 1e-6) 0.0 (max 0.0 (min 1.0 (/ (+ (* (- px ax) dx) (* (- py ay) dy)) len2)))))
  (dist2d px py (+ ax (* t dx)) (+ ay (* t dy))))

(define (mk-u id sym x y
              #:hp [hp 100.0]
              #:shield [sh 0.0]
              #:build-progress [bp 1.0]
              #:order-count [oc 0]
              #:flying [fly? #f]
              #:under-attack [ua? #f])
  (hash 'id id 'type sym 'x x 'y y 'z 10.0
        'hp hp 'max-hp hp 'shield sh 'max-shield sh
        'build-progress bp 'order-count oc 'order-ability-id 0
        'display-type 1 'snapshot? #f 'flying fly?
        'under-attack ua? 'powered? #t))

(define (mk-workers n bx by id0 [utype 'scv])
  (for/list ([i (in-range n)])
    (mk-u (+ id0 i) utype (+ bx (* 0.25 (modulo i 6))) (+ by (* 0.25 (quotient i 6))) #:hp 45.0)))

(define (mk-min-patches bx by id0)
  (for/list ([i (in-range 8)])
    (hash 'id (+ id0 i) 'type 'mineral-field
          'x (- bx 5.0) 'y (+ by (- (* i 1.1) 4.0)) 'mineral-contents 1500)))

(define (mk-live-obs #:race race #:enemy-race enemy-race #:frame frame
                     #:minerals [minerals 250] #:gas [gas 150]
                     #:supply-used [sup-used 40] #:supply-cap [sup-cap 70]
                     #:army-supply [army-sup 10]
                     #:mineral-harvesters [mharv 20] #:vespene-harvesters [vharv 6]
                     #:base-x [bx 32.5] #:base-y [by 32.5]
                     #:nat-x [nx 62.5] #:nat-y [ny 32.5]
                     #:ally-units [au '()] #:ally-buildings [ab '()]
                     #:enemy-units [eu '()] #:enemy-buildings [eb '()]
                     #:mineral-patches [mps '()]
                     #:extra [extra (hasheq)])
  (define base
    (hash 'frame frame 'race race 'enemy-race enemy-race
          'minerals minerals 'gas gas
          'supply-used sup-used 'supply-cap sup-cap 'supply-left (max 0 (- sup-cap sup-used))
          'army-supply army-sup
          'mineral-harvesters mharv 'vespene-harvesters vharv
          'base-x bx 'base-y by 'natural-x nx 'natural-y ny 'enemy-x 136.0 'enemy-y 136.0
          'ally-units au 'ally-buildings ab
          'enemy-units eu 'enemy-buildings eb
          'mineral-patches mps))
  (for/fold ([h base]) ([(k v) (in-hash extra)])
    (hash-set h k v)))

(define (has-train? acts sym)
  (ormap (lambda (a) (and (pair? a) (eq? (car a) 'train) (eq? (second a) sym))) acts))

(define (has-build? acts sym)
  (ormap (lambda (a) (and (pair? a) (eq? (car a) 'build) (eq? (second a) sym))) acts))

(define (has-depot-spell? acts spell-sym)
  (ormap (lambda (a)
           (and (pair? a) (eq? (car a) 'cast-spell) (>= (length a) 3) (eq? (third a) spell-sym)))
         acts))

(printf "=== Loop 93B Lane 1 Runtime Verification Suite ===\n")

;; ---------------------------------------------------------------------------
;; T1a-T1f: Terran Medivac-2 / Viking-Cap, TvT Air Control & `cap-air-vik-floor`
;; ---------------------------------------------------------------------------
(let ()
  (define bx 32.5) (define by 32.5) (define nx 62.5) (define ny 32.5)
  (define t-bldgs
    (list (mk-u 30001 'orbital-command bx by #:hp 1500.0 #:order-count 1)
          (mk-u 30002 'orbital-command nx ny #:hp 1500.0 #:order-count 1)
          (mk-u 30003 'orbital-command 32.5 62.5 #:hp 1500.0 #:order-count 1)
          (mk-u 30004 'orbital-command 62.5 62.5 #:hp 1500.0 #:order-count 1)
          (hash-set (mk-u 30005 'barracks 40.0 32.0 #:hp 1000.0 #:order-count 1) 'addon 'barracks-techlab)
          (mk-u 30006 'barracks-techlab 42.5 32.0 #:hp 400.0)
          (hash-set (mk-u 30007 'barracks 40.0 29.0 #:hp 1000.0 #:order-count 2) 'addon 'barracks-reactor)
          (mk-u 30008 'barracks-reactor 42.5 29.0 #:hp 400.0)
          (hash-set (mk-u 30009 'factory 40.0 36.0 #:hp 1250.0 #:order-count 1) 'addon 'factory-techlab)
          (mk-u 30010 'factory-techlab 42.5 36.0 #:hp 400.0)
          (hash-set (mk-u 30021 'factory 40.0 43.0 #:hp 1250.0 #:order-count 1) 'addon 'factory-techlab)
          (mk-u 30022 'factory-techlab 42.5 43.0 #:hp 400.0)
          (hash-set (mk-u 30011 'starport 38.0 40.0 #:hp 1300.0) 'addon 'starport-reactor)
          (mk-u 30012 'starport-reactor 40.5 40.0 #:hp 400.0)
          (hash-set (mk-u 30023 'starport 38.0 46.0 #:hp 1300.0 #:order-count 2) 'addon 'starport-reactor)
          (mk-u 30024 'starport-reactor 40.5 46.0 #:hp 400.0)
          (mk-u 30013 'engineering-bay 30.0 38.0 #:hp 850.0 #:order-count 1)
          (mk-u 30025 'engineering-bay 30.0 44.0 #:hp 850.0 #:order-count 1)
          (mk-u 30014 'armory 30.0 41.0 #:hp 750.0 #:order-count 1)
          (mk-u 30026 'missile-turret 28.0 32.0 #:hp 250.0)
          (mk-u 30027 'missile-turret 60.0 32.0 #:hp 250.0)
          (mk-u 30015 'refinery 30.0 36.0 #:hp 500.0)
          (mk-u 30016 'refinery 35.0 29.0 #:hp 500.0)
          (mk-u 30017 'refinery 60.0 36.0 #:hp 500.0)
          (mk-u 30018 'refinery 65.0 29.0 #:hp 500.0)
          (mk-u 30019 'refinery 30.0 66.0 #:hp 500.0)
          (mk-u 30020 'refinery 35.0 59.0 #:hp 500.0)))
  (define ally-bio-2med
    (append (mk-workers 56 bx by 30100 'scv)
            (for/list ([i (in-range 24)]) (mk-u (+ 30200 i) 'marine 56.0 (+ 28.0 (* 0.3 i)) #:hp 45.0))
            (for/list ([i (in-range 4)]) (mk-u (+ 30240 i) 'marauder 55.0 (+ 30.0 (* 0.5 i)) #:hp 125.0))
            (for/list ([i (in-range 4)]) (mk-u (+ 30250 i) 'siege-tank 54.0 (+ 32.0 (* 1.0 i)) #:hp 175.0))
            (list (mk-u 30260 'medivac 53.0 32.0 #:hp 150.0 #:flying #t)
                  (mk-u 30261 'medivac 53.0 34.0 #:hp 150.0 #:flying #t))))

  ;; T1a: TvT vs pure Bio+Medivac (0 Factory/Tank/combat-air) -> scales Medivacs past 2, NO Viking spam!
  (define e-bio-medivac
    (append (for/list ([i (in-range 18)]) (mk-u (+ 30300 i) 'marine 112.0 (+ 90.0 (* 0.3 i)) #:hp 45.0))
            (for/list ([i (in-range 4)]) (mk-u (+ 30330 i) 'medivac 114.0 (+ 90.0 (* 0.8 i)) #:hp 150.0 #:flying #t))))
  (define rt-1a (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define acts-1a
    (step-layer2-economy!
     rt-1a (mk-live-obs #:race 'Terran #:enemy-race 'Terran #:frame 11200
                        #:minerals 520 #:gas 260 #:supply-used 112 #:supply-cap 160 #:army-supply 56
                        #:mineral-harvesters 44 #:vespene-harvesters 12
                        #:ally-units ally-bio-2med #:ally-buildings t-bldgs
                        #:enemy-units e-bio-medivac
                        #:enemy-buildings (list (mk-u 30390 'command-center 136.0 136.0 #:hp 1500.0)
                                                (mk-u 30391 'starport 132.0 132.0 #:hp 1300.0))
                        #:mineral-patches (mk-min-patches bx by 30900)
                        #:extra (hasheq 'researched-upgrades '(stimpack combat-shield concussive-shells)))))
  (check-test "T1a-tvt-vs-pure-bio-medivac-scales-medivacs-past-2-and-no-viking-spam"
              (and (has-train? acts-1a 'medivac) (not (has-train? acts-1a 'viking)))
              (format "medivac?=~a viking?=~a acts=~a"
                      (has-train? acts-1a 'medivac) (has-train? acts-1a 'viking) acts-1a))

  ;; T1b: TvZ vs ground Hydras (0 air, 0 Spire) -> caps Vikings at <=2 and scales Medivac #5!
  (define ally-bio-4med-2vik
    (append ally-bio-2med
            (list (mk-u 30262 'medivac 53.0 36.0 #:hp 150.0 #:flying #t)
                  (mk-u 30263 'medivac 53.0 38.0 #:hp 150.0 #:flying #t)
                  (mk-u 30264 'viking-fighter 52.0 32.0 #:hp 135.0 #:flying #t)
                  (mk-u 30265 'viking-fighter 52.0 34.0 #:hp 135.0 #:flying #t))))
  (define e-zerg-ground
    (append (for/list ([i (in-range 14)]) (mk-u (+ 30400 i) 'hydralisk 112.0 (+ 90.0 (* 0.4 i)) #:hp 90.0))
            (for/list ([i (in-range 10)]) (mk-u (+ 30430 i) 'roach 110.0 (+ 90.0 (* 0.5 i)) #:hp 145.0))))
  (define rt-1b (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define acts-1b
    (step-layer2-economy!
     rt-1b (mk-live-obs #:race 'Terran #:enemy-race 'Zerg #:frame 12400
                        #:minerals 520 #:gas 260 #:supply-used 132 #:supply-cap 170 #:army-supply 76
                        #:mineral-harvesters 44 #:vespene-harvesters 12
                        #:ally-units ally-bio-4med-2vik #:ally-buildings t-bldgs
                        #:enemy-units e-zerg-ground
                        #:enemy-buildings (list (mk-u 30490 'hatchery 136.0 136.0 #:hp 1500.0))
                        #:mineral-patches (mk-min-patches bx by 30910)
                        #:extra (hasheq 'researched-upgrades '(stimpack combat-shield concussive-shells)))))
  (check-test "T1b-tvz-vs-ground-hydras-caps-vikings-at-2-and-scales-medivacs"
              (and (not (has-train? acts-1b 'viking)) (has-train? acts-1b 'medivac))
              (format "viking?=~a medivac?=~a acts=~a"
                      (has-train? acts-1b 'viking) (has-train? acts-1b 'medivac) acts-1b))

  ;; T1c: Terran vs 4 enemy Banshees (real combat air) -> trains Vikings!
  (define rt-1c (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define acts-1c
    (step-layer2-economy!
     rt-1c (mk-live-obs #:race 'Terran #:enemy-race 'Terran #:frame 11200
                        #:minerals 820 #:gas 450 #:supply-used 112 #:supply-cap 160 #:army-supply 56
                        #:mineral-harvesters 44 #:vespene-harvesters 12
                        #:ally-units ally-bio-2med #:ally-buildings t-bldgs
                        #:enemy-units (for/list ([i (in-range 4)])
                                        (mk-u (+ 30500 i) 'banshee 105.0 (+ 80.0 (* 1.0 i)) #:hp 140.0 #:flying #t))
                        #:enemy-buildings (list (mk-u 30590 'command-center 136.0 136.0 #:hp 1500.0))
                        #:mineral-patches (mk-min-patches bx by 30920)
                        #:extra (hasheq 'researched-upgrades '(stimpack combat-shield concussive-shells)))))
  (check-test "T1c-terran-vs-4-enemy-banshees-trains-vikings"
              (has-train? acts-1c 'viking)
              (format "viking?=~a acts=~a" (has-train? acts-1c 'viking) acts-1c))

  ;; T1d: TvT vs enemy Factory + 1 Siege Tank (2 Medivacs + 2 Vikings) -> scales Vikings past 2!
  (define ally-tvt-2med-2vik
    (append ally-bio-2med
            (list (mk-u 30270 'viking-fighter 52.0 32.0 #:hp 135.0 #:flying #t)
                  (mk-u 30271 'viking-fighter 52.0 34.0 #:hp 135.0 #:flying #t))))
  (define rt-1d (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define acts-1d
    (step-layer2-economy!
     rt-1d (mk-live-obs #:race 'Terran #:enemy-race 'Terran #:frame 11200
                        #:minerals 520 #:gas 260 #:supply-used 116 #:supply-cap 160 #:army-supply 60
                        #:mineral-harvesters 44 #:vespene-harvesters 12
                        #:ally-units ally-tvt-2med-2vik #:ally-buildings t-bldgs
                        #:enemy-units (append (for/list ([i (in-range 10)])
                                                (mk-u (+ 30600 i) 'marine 112.0 (+ 90.0 (* 0.3 i)) #:hp 45.0))
                                              (list (mk-u 30620 'siege-tank-sieged 114.0 90.0 #:hp 175.0)))
                        #:enemy-buildings (list (mk-u 30690 'command-center 136.0 136.0 #:hp 1500.0)
                                                (mk-u 30691 'factory 132.0 132.0 #:hp 1250.0))
                        #:mineral-patches (mk-min-patches bx by 30930)
                        #:extra (hasheq 'researched-upgrades '(stimpack combat-shield concussive-shells)))))
  (check-test "T1d-tvt-vs-enemy-factory-and-1tank-scales-vikings-past-2"
              (has-train? acts-1d 'viking)
              (format "viking?=~a acts=~a" (has-train? acts-1d 'viking) acts-1d))

  ;; T1e: TvT vs 9 enemy Vikings (with 8 own Vikings) -> scales past 8 to outcount!
  (define ally-tvt-2med-8vik
    (append ally-bio-2med
            (for/list ([i (in-range 8)])
              (mk-u (+ 30280 i) 'viking-fighter 52.0 (+ 30.0 (* 0.6 i)) #:hp 135.0 #:flying #t))))
  (define rt-1e (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define acts-1e
    (step-layer2-economy!
     rt-1e (mk-live-obs #:race 'Terran #:enemy-race 'Terran #:frame 13000
                        #:minerals 520 #:gas 260 #:supply-used 128 #:supply-cap 170 #:army-supply 72
                        #:mineral-harvesters 44 #:vespene-harvesters 12
                        #:ally-units ally-tvt-2med-8vik #:ally-buildings t-bldgs
                        #:enemy-units (append (for/list ([i (in-range 9)])
                                                (mk-u (+ 30700 i) 'viking-fighter 108.0 (+ 86.0 (* 0.7 i)) #:hp 135.0 #:flying #t))
                                              (for/list ([i (in-range 4)])
                                                (mk-u (+ 30720 i) 'siege-tank-sieged 114.0 (+ 88.0 (* 1.0 i)) #:hp 175.0)))
                        #:enemy-buildings (list (mk-u 30790 'command-center 136.0 136.0 #:hp 1500.0)
                                                (mk-u 30791 'factory 132.0 132.0 #:hp 1250.0))
                        #:mineral-patches (mk-min-patches bx by 30940)
                        #:extra (hasheq 'researched-upgrades '(stimpack combat-shield concussive-shells)))))
  (check-test "T1e-tvt-vs-9-enemy-vikings-scales-past-8-to-outcount"
              (has-train? acts-1e 'viking)
              (format "viking?=~a acts=~a" (has-train? acts-1e 'viking) acts-1e))

  ;; T1f: `cap-air-vik-floor` parity: 1 BC + 2 Vikings + 0 Medivacs co-produces Medivac (Test 34),
  ;; while 6 Tempests + 4 Vikings + 0 Medivacs prioritizes Viking ahead of Medivac/Thor!
  (define (mk-1bc-obs vik-cnt med-cnt)
    (mk-live-obs #:race 'Terran #:enemy-race 'Terran #:frame 6200
                 #:minerals 300 #:gas 200 #:supply-used 60 #:supply-cap 90 #:army-supply 16
                 #:mineral-harvesters 34 #:vespene-harvesters 6
                 #:ally-units (append (mk-workers 36 bx by 30800 'scv)
                                      (for/list ([m (in-range 8)]) (mk-u (+ 30840 m) 'marine 54.0 32.5 #:hp 45.0))
                                      (for/list ([v (in-range vik-cnt)]) (mk-u (+ 30860 v) 'viking-fighter 54.0 34.0 #:hp 135.0 #:flying #t))
                                      (for/list ([md (in-range med-cnt)]) (mk-u (+ 30870 md) 'medivac 53.0 32.5 #:hp 150.0 #:flying #t)))
                 #:ally-buildings (list (mk-u 30881 'orbital-command bx by #:hp 1500.0)
                                        (mk-u 30882 'orbital-command nx ny #:hp 1500.0)
                                        (mk-u 30883 'barracks 38.5 32.5 #:hp 1000.0 #:order-count 1)
                                        (mk-u 30884 'factory 44.5 32.5 #:hp 1250.0 #:order-count 1)
                                        (mk-u 30885 'starport 44.5 36.5 #:hp 1300.0))
                 #:enemy-units (list (mk-u 30891 'battlecruiser 110.0 110.0 #:hp 550.0 #:flying #t)
                                     (mk-u 30892 'viking-fighter 112.0 110.0 #:hp 135.0 #:flying #t))
                 #:enemy-buildings (list (mk-u 30899 'command-center 130.0 130.0 #:hp 1500.0))
                 #:mineral-patches (mk-min-patches bx by 30950)
                 #:extra (hasheq 'researched-upgrades '(stimpack combat-shield))))
  (define acts-1f-bc20 (step-layer2-economy! (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran) (mk-1bc-obs 2 0)))
  (define acts-1f-temp6
    (step-layer2-economy!
     (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran)
     (mk-live-obs #:race 'Terran #:enemy-race 'Protoss #:frame 9400
                  #:minerals 320 #:gas 200 #:supply-used 84 #:supply-cap 140 #:army-supply 36
                  #:mineral-harvesters 36 #:vespene-harvesters 10
                  #:ally-units (append (mk-workers 48 bx by 30960 'scv)
                                       (for/list ([i (in-range 14)]) (mk-u (+ 31010 i) 'marine 56.0 (+ 30.0 (* 0.3 i)) #:hp 45.0))
                                       (for/list ([i (in-range 4)]) (mk-u (+ 31040 i) 'viking-fighter 54.0 (+ 30.0 (* 0.6 i)) #:hp 135.0 #:flying #t)))
                  #:ally-buildings t-bldgs
                  #:enemy-units (for/list ([i (in-range 6)])
                                  (mk-u (+ 31060 i) 'tempest 108.0 (+ 85.0 (* 0.8 i)) #:hp 200.0 #:shield 100.0 #:flying #t))
                  #:enemy-buildings (list (mk-u 31090 'nexus 136.0 136.0 #:hp 1000.0 #:shield 1000.0)
                                          (mk-u 31091 'fleet-beacon 132.0 132.0 #:hp 500.0 #:shield 500.0))
                  #:mineral-patches (mk-min-patches bx by 30955)
                  #:extra (hasheq 'researched-upgrades '(stimpack combat-shield)))))
  (check-test "T1f-cap-air-vik-floor-coproduces-medivac-vs-1bc-and-prioritizes-viking-vs-6tempests"
              (and (has-train? acts-1f-bc20 'medivac)
                   (has-train? acts-1f-temp6 'viking)
                   (not (has-train? acts-1f-temp6 'medivac)))
              (format "bc20-med=~a temp6-vik=~a temp6-med=~a"
                      (has-train? acts-1f-bc20 'medivac)
                      (has-train? acts-1f-temp6 'viking)
                      (has-train? acts-1f-temp6 'medivac))))

;; ---------------------------------------------------------------------------
;; T2a-T2b: Protoss `crisis-inmain-gate?` Routes Through In-Main SimCity
;; ---------------------------------------------------------------------------
(let ()
  (define bx 32.5) (define by 32.5) (define nx 62.5) (define ny 32.5)
  (define ramp-pyl (mk-u 31002 'pylon 42.0 32.0 #:hp 200.0 #:shield 200.0))
  (define ramp-gw1 (mk-u 31003 'gateway 44.5 30.5 #:hp 500.0 #:shield 500.0 #:order-count 1))
  (define ramp-cc  (mk-u 31004 'cybernetics-core 44.5 34.5 #:hp 550.0 #:shield 550.0 #:order-count 1))
  (define open-pyl (mk-u 31005 'pylon 36.0 41.0 #:hp 200.0 #:shield 200.0))
  (define base-bldgs
    (list (mk-u 31001 'nexus bx by #:hp 1000.0 #:shield 1000.0 #:order-count 1)
          ramp-pyl ramp-gw1 ramp-cc
          (mk-u 31007 'shield-battery 40.0 35.5 #:hp 150.0 #:shield 150.0)
          (mk-u 31006 'assimilator 30.0 36.0 #:hp 300.0 #:shield 300.0)))
  (define p-units
    (append (mk-workers 20 bx by 31100 'probe)
            (list (mk-u 31150 'zealot 40.0 32.5 #:hp 100.0 #:shield 50.0)
                  (mk-u 31151 'stalker 39.0 33.5 #:hp 80.0 #:shield 80.0))))
  (define e-marines-5
    (for/list ([i (in-range 5)])
      (mk-u (+ 31200 i) 'marine 52.0 (+ 31.0 (* 0.5 i)) #:hp 45.0)))
  (define (find-gw-build acts)
    (findf (lambda (a) (and (pair? a) (eq? (car a) 'build) (eq? (second a) 'gateway) (>= (length a) 4))) acts))

  (define rt-2a (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss))
  (define acts-2a
    (step-layer2-economy!
     rt-2a (mk-live-obs #:race 'Protoss #:enemy-race 'Terran #:frame 3600
                        #:minerals 380 #:gas 40 #:supply-used 24 #:supply-cap 39 #:army-supply 4
                        #:mineral-harvesters 17 #:vespene-harvesters 3
                        #:ally-units p-units
                        #:ally-buildings (cons open-pyl base-bldgs)
                        #:enemy-units e-marines-5
                        #:enemy-buildings (list (mk-u 31290 'command-center 136.0 136.0 #:hp 1500.0))
                        #:mineral-patches (mk-min-patches bx by 31900)
                        #:extra (hasheq 'under-attack? #t))))
  (define gw-act-2a (find-gw-build acts-2a))
  (define ok-2a?
    (and gw-act-2a
         (let* ([gx (exact->inexact (third gw-act-2a))]
                [gy (exact->inexact (fourth gw-act-2a))]
                [d-base (dist2d gx gy bx by)]
                [d-nat  (dist2d gx gy nx ny)]
                [d-rpyl (dist2d gx gy 42.0 32.0)]
                [d-rgw1 (dist2d gx gy 44.5 30.5)]
                [d-rcc  (dist2d gx gy 44.5 34.5)]
                [d-egr  (pt-seg-dist gx gy bx by 42.1 32.5)])
           (and (<= d-base 20.0) (< d-base d-nat)
                (>= d-rpyl 4.49) (>= d-rgw1 4.99) (>= d-rcc 4.99) (>= d-egr 2.99)))))
  (check-test "T2a-protoss-crisis-inmain-gate-uses-simcity-inmain-with-2t-gap-and-clear-egress"
              ok-2a?
              (format "gw-act=~a acts=~a" gw-act-2a acts-2a))

  (define rt-2b (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss))
  (define acts-2b
    (step-layer2-economy!
     rt-2b (mk-live-obs #:race 'Protoss #:enemy-race 'Terran #:frame 3600
                        #:minerals 380 #:gas 40 #:supply-used 24 #:supply-cap 31 #:army-supply 4
                        #:mineral-harvesters 17 #:vespene-harvesters 3
                        #:ally-units p-units
                        #:ally-buildings base-bldgs
                        #:enemy-units e-marines-5
                        #:enemy-buildings (list (mk-u 31291 'command-center 136.0 136.0 #:hp 1500.0))
                        #:mineral-patches (mk-min-patches bx by 31910)
                        #:extra (hasheq 'under-attack? #t))))
  (define gw-act-2b (find-gw-build acts-2b))
  (define ok-2b?
    (and gw-act-2b
         (let* ([gx (exact->inexact (third gw-act-2b))]
                [gy (exact->inexact (fourth gw-act-2b))]
                [d-base (dist2d gx gy bx by)]
                [d-nat  (dist2d gx gy nx ny)]
                [d-rpyl (dist2d gx gy 42.0 32.0)]
                [d-rgw1 (dist2d gx gy 44.5 30.5)]
                [d-rcc  (dist2d gx gy 44.5 34.5)])
           (and (<= d-base 20.0) (< d-base d-nat)
                (>= d-rpyl 4.49) (>= d-rgw1 4.99) (>= d-rcc 4.99)))))
  (check-test "T2b-protoss-crisis-inmain-gate-single-ramp-pylon-never-traps-ramp-door"
              ok-2b?
              (format "gw-act=~a acts=~a" gw-act-2b acts-2b)))

;; ---------------------------------------------------------------------------
;; T3a-T3f: Wall Depot Ally Hold (`sc2-nc-11` / `novel-56`) & Worker Filter
;; ---------------------------------------------------------------------------
(let ()
  (define bx 32.5) (define by 32.5) (define nx 62.5) (define ny 32.5)
  (define wall-bldgs
    (list (mk-u 33001 'command-center bx by #:hp 1500.0 #:order-count 1)
          (mk-u 33002 'supply-depot-lowered 43.4 34.3 #:hp 400.0)
          (mk-u 33003 'barracks 41.3 35.1 #:hp 1000.0)
          (mk-u 33004 'supply-depot-lowered 40.0 32.9 #:hp 400.0)))
  (define marines-35t
    (for/list ([i (in-range 8)])
      (mk-u (+ 33100 i) 'marine (+ 37.0 (* 0.15 (modulo i 4))) (+ 34.7 (* 0.15 (quotient i 4))) #:hp 45.0)))
  (define lings-8
    (for/list ([i (in-range 8)])
      (mk-u (+ 33200 i) 'zergling (+ 50.5 (* 0.2 (modulo i 4))) (+ 29.0 (* 0.2 (quotient i 4))) #:hp 35.0)))
  (define (raised-id? acts did)
    (ormap (lambda (a)
             (and (pair? a) (eq? (car a) 'cast-spell) (= (second a) did) (eq? (third a) 'morph-supply-depot-raise)))
           acts))
  (define (unit-has-action? acts uid heads)
    (ormap (lambda (a)
             (and (pair? a) (memq (car a) heads) (pair? (cdr a))
                  (or (and (exact-integer? (cadr a)) (= (cadr a) uid))
                      (and (list? (cadr a)) (memv uid (cadr a))))))
           acts))

  ;; T3a: `sc2-nc-11` frame 0 raises both Depots & holds Marines without attack overwrite
  (define rt-3a (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define acts-3a
    (hash-ref (step-live-bot-runtime!
               rt-3a (mk-live-obs #:race 'Terran #:enemy-race 'Zerg #:frame 100
                                  #:minerals 50 #:gas 0 #:supply-used 16 #:supply-cap 31 #:army-supply 8
                                  #:mineral-harvesters 0 #:vespene-harvesters 0
                                  #:base-x bx #:base-y by #:nat-x nx #:nat-y ny
                                  #:ally-units marines-35t #:ally-buildings wall-bldgs
                                  #:enemy-units lings-8
                                  #:enemy-buildings (list (mk-u 33290 'evolution-chamber 54.0 29.0 #:hp 750.0))))
              'actions '()))
  (define pulled-or-held-m0? (unit-has-action? acts-3a 33100 '(move hold-position)))
  (define any-marine-attack-overwrite?
    (for/or ([i (in-range 8)])
      (unit-has-action? acts-3a (+ 33100 i) '(attack attack-unit attack-pos))))
  (check-test "T3a-sc2-nc11-frame0-raises-both-depots-and-holds-marines-without-attack-overwrite"
              (and (raised-id? acts-3a 33002) (raised-id? acts-3a 33004)
                   pulled-or-held-m0? (not any-marine-attack-overwrite?))
              (format "r1=~a r2=~a pull0=~a atkOverwrite=~a"
                      (raised-id? acts-3a 33002) (raised-id? acts-3a 33004)
                      pulled-or-held-m0? any-marine-attack-overwrite?))

  ;; T3b: Blocking Marine on Depot (`1.45t` Chebyshev) waits `558` and pulls off without attack overwrite
  (define rt-3b (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define marines-blocking (cons (mk-u 33199 'marine 40.5 32.9 #:hp 45.0) (cdr marines-35t)))
  (define acts-3b
    (hash-ref (step-live-bot-runtime!
               rt-3b (mk-live-obs #:race 'Terran #:enemy-race 'Zerg #:frame 100
                                  #:minerals 50 #:gas 0 #:supply-used 16 #:supply-cap 31 #:army-supply 8
                                  #:mineral-harvesters 0 #:vespene-harvesters 0
                                  #:base-x bx #:base-y by #:nat-x nx #:nat-y ny
                                  #:ally-units marines-blocking #:ally-buildings wall-bldgs
                                  #:enemy-units lings-8
                                  #:enemy-buildings (list (mk-u 33291 'evolution-chamber 54.0 29.0 #:hp 750.0))))
              'actions '()))
  (check-test "T3b-sc2-nc11-blocking-marine-on-depot-waits-558-and-pulls-off-without-attack-overwrite"
              (and (raised-id? acts-3b 33002) (not (raised-id? acts-3b 33004))
                   (unit-has-action? acts-3b 33199 '(move))
                   (not (unit-has-action? acts-3b 33199 '(attack attack-unit attack-pos))))
              (format "r1=~a r2=~a pullBlk=~a atkBlk=~a"
                      (raised-id? acts-3b 33002) (raised-id? acts-3b 33004)
                      (unit-has-action? acts-3b 33199 '(move))
                      (unit-has-action? acts-3b 33199 '(attack attack-unit attack-pos))))

  ;; T3c: `novel-56` behind-wall Marines within 5.0t firing range keep firing while Depot raises
  (define rt-3c (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define marines-inrange
    (for/list ([i (in-range 4)]) (mk-u (+ 33300 i) 'marine 38.5 (+ 32.0 (* 0.5 i)) #:hp 45.0)))
  (define lings-close
    (for/list ([i (in-range 4)]) (mk-u (+ 33350 i) 'zergling 42.2 (+ 32.0 (* 0.5 i)) #:hp 35.0)))
  (define acts-3c
    (hash-ref (step-live-bot-runtime!
               rt-3c (mk-live-obs #:race 'Terran #:enemy-race 'Zerg #:frame 2200
                                  #:minerals 50 #:gas 0 #:supply-used 16 #:supply-cap 31 #:army-supply 4
                                  #:mineral-harvesters 0 #:vespene-harvesters 0
                                  #:base-x bx #:base-y by #:nat-x nx #:nat-y ny
                                  #:ally-units marines-inrange #:ally-buildings wall-bldgs
                                  #:enemy-units lings-close
                                  #:enemy-buildings (list (mk-u 33390 'hatchery 136.0 136.0 #:hp 1500.0))))
              'actions '()))
  (define inrange-attacking?
    (for/or ([i (in-range 4)]) (unit-has-action? acts-3c (+ 33300 i) '(attack attack-unit attack-pos))))
  (check-test "T3c-novel56-inrange-behind-wall-marines-keep-firing-while-depot-raises"
              (and (raised-id? acts-3c 33004) inrange-attacking?)
              (format "r2=~a inRangeAtk=~a" (raised-id? acts-3c 33004) inrange-attacking?))

  ;; T3d-T3f: Depot ignores <3 scouting workers, lowers past 1 Drone, raises vs >=3 workers or combat unit
  (define (mk-depot-bldgs depot-sym)
    (list (mk-u 20001 'orbital-command bx by #:hp 1500.0 #:order-count 1)
          (mk-u 20002 'barracks 42.0 34.0 #:hp 1000.0 #:order-count 1)
          (mk-u 20003 depot-sym 42.0 31.5 #:hp 400.0)
          (mk-u 20004 'refinery 30.0 36.0 #:hp 500.0)))
  (define z-ebldgs (list (mk-u 20990 'hatchery 136.0 136.0 #:hp 1500.0)))
  (define acts-3d
    (step-layer2-economy!
     (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran)
     (mk-live-obs #:race 'Terran #:enemy-race 'Zerg #:frame 2600
                  #:minerals 200 #:gas 40 #:supply-used 22 #:supply-cap 31 #:army-supply 4
                  #:mineral-harvesters 16 #:vespene-harvesters 3
                  #:ally-units (append (mk-workers 19 bx by 20100 'scv)
                                       (list (mk-u 20140 'marine 39.0 32.5 #:hp 45.0)))
                  #:ally-buildings (mk-depot-bldgs 'supply-depot-lowered)
                  #:enemy-units (list (mk-u 20180 'drone 46.0 32.5 #:hp 40.0)
                                      (mk-u 20181 'drone 47.0 33.0 #:hp 40.0))
                  #:enemy-buildings z-ebldgs #:mineral-patches (mk-min-patches bx by 20900))))
  (check-test "T3d-depot-ignores-2-nonrush-scouting-workers"
              (not (has-depot-spell? acts-3d 'morph-supply-depot-raise))
              (format "raise?=~a" (has-depot-spell? acts-3d 'morph-supply-depot-raise)))

  (define acts-3e
    (step-layer2-economy!
     (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran)
     (mk-live-obs #:race 'Terran #:enemy-race 'Zerg #:frame 2800
                  #:minerals 200 #:gas 40 #:supply-used 22 #:supply-cap 31 #:army-supply 4
                  #:mineral-harvesters 16 #:vespene-harvesters 3
                  #:ally-units (append (mk-workers 18 bx by 20200 'scv)
                                       (list (mk-u 20230 'scv 40.5 32.5 #:hp 45.0)
                                             (mk-u 20240 'marine 38.0 32.5 #:hp 45.0)))
                  #:ally-buildings (mk-depot-bldgs 'supply-depot)
                  #:enemy-units (list (mk-u 20280 'drone 47.0 32.5 #:hp 40.0))
                  #:enemy-buildings z-ebldgs #:mineral-patches (mk-min-patches bx by 20910))))
  (check-test "T3e-raised-depot-lowers-past-lone-scouting-drone-for-transiting-unit"
              (has-depot-spell? acts-3e 'morph-supply-depot-lower)
              (format "lower?=~a" (has-depot-spell? acts-3e 'morph-supply-depot-lower)))

  (define acts-3f-w3
    (step-layer2-economy!
     (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran)
     (mk-live-obs #:race 'Terran #:enemy-race 'Zerg #:frame 2600
                  #:minerals 200 #:gas 40 #:supply-used 22 #:supply-cap 31 #:army-supply 4
                  #:mineral-harvesters 16 #:vespene-harvesters 3
                  #:ally-units (append (mk-workers 19 bx by 20300 'scv)
                                       (list (mk-u 20340 'marine 38.0 32.5 #:hp 45.0)))
                  #:ally-buildings (mk-depot-bldgs 'supply-depot-lowered)
                  #:enemy-units (list (mk-u 20380 'drone 46.0 32.0 #:hp 40.0)
                                      (mk-u 20381 'drone 46.5 32.5 #:hp 40.0)
                                      (mk-u 20382 'drone 47.0 33.0 #:hp 40.0))
                  #:enemy-buildings z-ebldgs #:mineral-patches (mk-min-patches bx by 20920))))
  (define acts-3f-ling
    (step-layer2-economy!
     (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran)
     (mk-live-obs #:race 'Terran #:enemy-race 'Zerg #:frame 2600
                  #:minerals 200 #:gas 40 #:supply-used 22 #:supply-cap 31 #:army-supply 4
                  #:mineral-harvesters 16 #:vespene-harvesters 3
                  #:ally-units (append (mk-workers 19 bx by 20400 'scv)
                                       (list (mk-u 20440 'marine 38.0 32.5 #:hp 45.0)))
                  #:ally-buildings (mk-depot-bldgs 'supply-depot-lowered)
                  #:enemy-units (list (mk-u 20480 'zergling 48.0 32.5 #:hp 35.0))
                  #:enemy-buildings z-ebldgs #:mineral-patches (mk-min-patches bx by 20930))))
  (check-test "T3f-depot-raises-vs-3plus-workers-or-single-combat-unit"
              (and (has-depot-spell? acts-3f-w3 'morph-supply-depot-raise)
                   (has-depot-spell? acts-3f-ling 'morph-supply-depot-raise))
              (format "w3=~a ling=~a"
                      (has-depot-spell? acts-3f-w3 'morph-supply-depot-raise)
                      (has-depot-spell? acts-3f-ling 'morph-supply-depot-raise))))

;; ---------------------------------------------------------------------------
;; T4a-T4b: FleetBeacon Crisis Exemption & Cannon-Rush Factory-TechLab Bypass
;; ---------------------------------------------------------------------------
(let ()
  (define bx 32.5) (define by 32.5) (define nx 62.5) (define ny 32.5)
  ;; T4a: Protoss under attack vs 6 enemy Tempests builds FleetBeacon (exempt from crisis defer)
  (define p-bldgs
    (list (mk-u 40001 'nexus bx by #:hp 1000.0 #:shield 1000.0 #:order-count 1)
          (mk-u 40002 'nexus nx ny #:hp 1000.0 #:shield 1000.0 #:order-count 1)
          (mk-u 40003 'pylon 36.0 38.0 #:hp 200.0 #:shield 200.0)
          (mk-u 40004 'pylon 40.0 38.0 #:hp 200.0 #:shield 200.0)
          (mk-u 40005 'gateway 38.0 33.0 #:hp 500.0 #:shield 500.0 #:order-count 1)
          (mk-u 40006 'gateway 42.0 33.0 #:hp 500.0 #:shield 500.0 #:order-count 1)
          (mk-u 40007 'cybernetics-core 35.0 35.0 #:hp 550.0 #:shield 550.0 #:order-count 1)
          (mk-u 40008 'stargate 40.0 42.0 #:hp 600.0 #:shield 600.0 #:order-count 1)
          (mk-u 40009 'assimilator 30.0 36.0 #:hp 300.0 #:shield 300.0)
          (mk-u 40010 'assimilator 35.0 29.0 #:hp 300.0 #:shield 300.0)
          (mk-u 40011 'assimilator 60.0 36.0 #:hp 300.0 #:shield 300.0)
          (mk-u 40012 'assimilator 65.0 29.0 #:hp 300.0 #:shield 300.0)))
  (define p-units
    (append (mk-workers 38 bx by 40100 'probe)
            (for/list ([i (in-range 6)]) (mk-u (+ 40200 i) 'stalker 56.0 (+ 30.0 (* 0.5 i)) #:hp 80.0 #:shield 80.0))
            (for/list ([i (in-range 2)]) (mk-u (+ 40220 i) 'void-ray 52.0 (+ 31.0 (* 1.0 i)) #:hp 150.0 #:shield 100.0 #:flying #t))))
  (define rt-4a (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss))
  (define acts-4a
    (step-layer2-economy!
     rt-4a (mk-live-obs #:race 'Protoss #:enemy-race 'Protoss #:frame 9200
                        #:minerals 380 #:gas 260 #:supply-used 62 #:supply-cap 110 #:army-supply 20
                        #:mineral-harvesters 28 #:vespene-harvesters 10
                        #:ally-units p-units #:ally-buildings p-bldgs
                        #:enemy-units (for/list ([i (in-range 6)])
                                        (mk-u (+ 40300 i) 'tempest 72.0 (+ 30.0 (* 0.8 i)) #:hp 200.0 #:shield 100.0 #:flying #t))
                        #:enemy-buildings (list (mk-u 40390 'nexus 136.0 136.0 #:hp 1000.0 #:shield 1000.0)
                                                (mk-u 40391 'fleet-beacon 132.0 132.0 #:hp 500.0 #:shield 500.0))
                        #:mineral-patches (mk-min-patches bx by 40900)
                        #:extra (hasheq 'under-attack? #t 'researched-upgrades '(warp-gate-research)))))
  (check-test "T4a-protoss-builds-fleet-beacon-under-attack-vs-enemy-tempests"
              (has-build? acts-4a 'fleet-beacon)
              (format "fleet-beacon?=~a acts=~a" (has-build? acts-4a 'fleet-beacon) acts-4a))

  ;; T4b: Terran Cannon Rush (0 OC, 0 enemy air) attaches `factory-techlab` despite `l2-terran-protect-oc1-min?`
  (define rt-4b (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define acts-4b
    (step-layer2-economy!
     rt-4b (mk-live-obs #:race 'Terran #:enemy-race 'Protoss #:frame 4100
                        #:minerals 180 #:gas 85 #:supply-used 24 #:supply-cap 31 #:army-supply 4
                        #:mineral-harvesters 16 #:vespene-harvesters 4
                        #:ally-units (append (mk-workers 20 bx by 32100 'scv)
                                             (for/list ([i (in-range 4)])
                                               (mk-u (+ 32140 i) 'marine 36.0 (+ 31.0 (* 0.4 i)) #:hp 45.0)))
                        #:ally-buildings (list (mk-u 32001 'command-center bx by #:hp 1500.0 #:order-count 1)
                                               (mk-u 32002 'barracks 36.0 34.0 #:hp 1000.0 #:order-count 1)
                                               (mk-u 32003 'factory 28.0 41.0 #:hp 1250.0)
                                               (mk-u 32004 'bunker 39.0 32.5 #:hp 400.0)
                                               (mk-u 32005 'supply-depot 40.0 30.0 #:hp 400.0)
                                               (mk-u 32006 'refinery 30.0 36.0 #:hp 500.0)
                                               (mk-u 32007 'refinery 35.0 29.0 #:hp 500.0))
                        #:enemy-units (list (mk-u 32200 'probe 47.0 32.5 #:hp 20.0 #:shield 20.0))
                        #:enemy-buildings (list (mk-u 32210 'pylon 46.0 32.5 #:hp 200.0 #:shield 200.0)
                                                (mk-u 32211 'photon-cannon 45.0 31.5 #:hp 150.0 #:shield 150.0)
                                                (mk-u 32212 'photon-cannon 45.0 34.0 #:hp 150.0 #:shield 150.0))
                        #:mineral-patches (mk-min-patches bx by 32900)
                        #:extra (hasheq 'under-attack? #t))))
  (check-test "T4b-terran-cannon-rush-0-oc-attaches-factory-techlab-despite-oc1-min-protect"
              (has-build? acts-4b 'factory-techlab)
              (format "fac-tl?=~a acts=~a" (has-build? acts-4b 'factory-techlab) acts-4b)))

(printf "=== Loop 93B Lane 1 Runtime Summary: ~a/~a passed, ~a failed ===\n"
        pass-count (+ pass-count fail-count) fail-count)
(when (> fail-count 0) (exit 1))
