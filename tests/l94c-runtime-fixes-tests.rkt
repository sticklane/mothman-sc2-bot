#lang racket/base

;; =============================================================================
;; Loop 94C Lane 1 Runtime Verification Suite (`lib/bot-runtime.rkt`):
;;   T1a-T1c : L93 Medivac cap & Viking spam fix (q2081 T vs AxeFighter,
;;             q2088 T vs Z-Base) while preserving real combat-air Viking response.
;;   T2a-T2b : Protoss `crisis-inmain-gate?` routes through in-main-only SimCity
;;             (q2079 P vs AxeFighter) with >=2.0t building gap & clear ramp egress.
;;   T3      : Terran `factory-techlab` bypasses `l2-terran-protect-oc1-min?`
;;             during Cannon Rush breakout (q2087 T vs Creepy, 0 OC yet).
;;   T4a-T4b : Terran lowered wall Depot raise holds/pulls nearby Marines (<=4.0t)
;;             to home side without L3/L4 attack overwrite while firing `558` on
;;             frame 0 when footprint (<=1.55t) is clear (sc2-nc-11).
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

(printf "=== Loop 94C Lane 1 Runtime Verification Suite ===\n")

;; ---------------------------------------------------------------------------
;; T1a-T1c: L93 Medivac Cap & Viking Spam Fix (`q2081`, `q2088`)
;; ---------------------------------------------------------------------------
(let ()
  (define bx 32.5) (define by 32.5) (define nx 62.5) (define ny 32.5)
  (define (trained? acts sym)
    (ormap (lambda (a) (and (pair? a) (eq? (car a) 'train) (eq? (second a) sym))) acts))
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
  ;; T1a (q2081 T vs AxeFighter): 18 enemy Marines + 4 Medivacs + enemy Starport (0 combat air, 0 Tanks).
  ;; Must scale Medivacs past 2 (3rd/4th Medivac!) and train ZERO Vikings!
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
              (and (trained? acts-1a 'medivac) (not (trained? acts-1a 'viking)))
              (format "medivac?=~a viking?=~a acts=~a"
                      (trained? acts-1a 'medivac) (trained? acts-1a 'viking) acts-1a))

  ;; T1b (q2088 T vs Z-Base): 4 Medivacs + 2 Vikings already present vs 14 enemy Hydras + 10 Roaches
  ;; (0 combat air, 0 Spire): caps Vikings at <= 2 (NO 3rd Viking) and scales Medivac #5!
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
              (and (not (trained? acts-1b 'viking)) (trained? acts-1b 'medivac))
              (format "viking?=~a medivac?=~a acts=~a"
                      (trained? acts-1b 'viking) (trained? acts-1b 'medivac) acts-1b))

  ;; T1c: Positive anti-air check: 4 enemy Banshees (real combat air) DOES train Vikings!
  (define rt-1c (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define acts-1c
    (step-layer2-economy!
     rt-1c (mk-live-obs #:race 'Terran #:enemy-race 'Terran #:frame 11200
                        #:minerals 820 #:gas 450 #:supply-used 112 #:supply-cap 160 #:army-supply 56
                        #:mineral-harvesters 44 #:vespene-harvesters 12
                        #:ally-units ally-bio-2med #:ally-buildings t-bldgs
                        #:enemy-units (for/list ([i (in-range 4)])
                                        (mk-u (+ 30500 i) 'banshee 110.0 (+ 90.0 (* 0.8 i)) #:hp 140.0 #:flying #t))
                        #:enemy-buildings (list (mk-u 30590 'command-center 136.0 136.0 #:hp 1500.0))
                        #:mineral-patches (mk-min-patches bx by 30920)
                        #:extra (hasheq 'researched-upgrades '(stimpack combat-shield concussive-shells)))))
  (check-test "T1c-terran-vs-4-enemy-banshees-still-trains-vikings"
              (trained? acts-1c 'viking)
              (format "viking?=~a acts=~a" (trained? acts-1c 'viking) acts-1c)))

;; ---------------------------------------------------------------------------
;; T2a-T2b: Protoss `crisis-inmain-gate?` Routes Through In-Main SimCity (`q2079`)
;; ---------------------------------------------------------------------------
(let ()
  (define bx 32.5) (define by 32.5) (define nx 62.5) (define ny 32.5)
  ;; Ramp midpoint lies around (42.1, 32.5) along (32.5,32.5) -> (62.5,32.5).
  ;; Place ramp-wall Pylon at (42.0, 32.0), Gateway #1 at (44.5, 30.5), CyberCore at (44.5, 34.5).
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

  ;; T2a: With open-main Pylon + ramp-wall Pylon under <4m attack -> Gateway #2 placed in-main via SimCity
  ;; with >=2.0t building gap (center dist >=4.5t to 2x2 Pylon, >=5.0t to 3x3 Gateway/CyberCore) and clear of ramp egress!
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

  ;; T2b: Even with ONLY the ramp-wall Pylon (no open-main Pylon yet), crisis Gateway #2 NEVER drops
  ;; at 0.00t gap (-2.5, +0.5) into the ramp door!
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
;; T3: Terran `factory-techlab` Bypasses `l2-terran-protect-oc1-min?` (`q2087`)
;; ---------------------------------------------------------------------------
(let ()
  (define bx 32.5) (define by 32.5)
  ;; Exact q2087 Cannon Rush state: unmorphed `command-center` (0 OC, order-count=1),
  ;; minerals=180 (< 250 OC1 protect floor!), bare Factory ready, 2 enemy Cannons at ramp.
  (define rt-3 (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define acts-3
    (step-layer2-economy!
     rt-3 (mk-live-obs #:race 'Terran #:enemy-race 'Protoss #:frame 4100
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
  (define built-fac-tl?
    (ormap (lambda (a) (and (pair? a) (eq? (car a) 'build) (eq? (second a) 'factory-techlab))) acts-3))
  (check-test "T3-terran-cannon-rush-0-oc-attaches-factory-techlab-despite-oc1-min-protect"
              built-fac-tl?
              (format "fac-tl?=~a prio=~a acts=~a"
                      built-fac-tl?
                      (hash-ref (live-bot-runtime-last-telemetry rt-3) 'priority-log-line #f)
                      acts-3)))

;; ---------------------------------------------------------------------------
;; T4a-T4b: Terran Lowered Wall Depot Raise Pulls/Holds Nearby Allies (`sc2-nc-11`)
;; ---------------------------------------------------------------------------
(let ()
  (define bx 32.5) (define by 32.5) (define nx 62.5) (define ny 32.5)
  ;; sc2-nc-11 geometry: 2 lowered wall Depots + Barracks + 8 Marines at 3.5t from Depot #2 + 8 Speedlings at 11.2t.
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

  ;; T4a: Frame 0 with Marines at 3.5t (clear of 1.55t Depot footprint):
  ;;   1. Both Depots (33002, 33004) immediately emit `morph-supply-depot-raise` (`558`)!
  ;;   2. Marines at <=4.0t of Depot #2 (33004) are pulled/held on home side!
  ;;   3. ZERO L3/L4 forward `attack`/`attack-unit`/`attack-pos` orders overwrite held Marines!
  (define rt-4a (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define res-4a
    (step-live-bot-runtime!
     rt-4a (mk-live-obs #:race 'Terran #:enemy-race 'Zerg #:frame 100
                        #:minerals 50 #:gas 0 #:supply-used 16 #:supply-cap 31 #:army-supply 8
                        #:mineral-harvesters 0 #:vespene-harvesters 0
                        #:base-x bx #:base-y by #:nat-x nx #:nat-y ny
                        #:ally-units marines-35t #:ally-buildings wall-bldgs
                        #:enemy-units lings-8
                        #:enemy-buildings (list (mk-u 33290 'evolution-chamber 54.0 29.0 #:hp 750.0)))))
  (define acts-4a (hash-ref res-4a 'actions '()))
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
  (define pulled-or-held-m0? (unit-has-action? acts-4a 33100 '(move hold-position)))
  (define any-marine-attack-overwrite?
    (for/or ([i (in-range 8)])
      (unit-has-action? acts-4a (+ 33100 i) '(attack attack-unit attack-pos))))
  (check-test "T4a-sc2-nc11-frame0-raises-both-depots-and-holds-marines-without-attack-overwrite"
              (and (raised-id? acts-4a 33002)
                   (raised-id? acts-4a 33004)
                   pulled-or-held-m0?
                   (not any-marine-attack-overwrite?))
              (format "r1=~a r2=~a pull0=~a atkOverwrite=~a acts=~a"
                      (raised-id? acts-4a 33002) (raised-id? acts-4a 33004)
                      pulled-or-held-m0? any-marine-attack-overwrite? acts-4a))

  ;; T4b: Marine physically ON Depot #2 footprint (0.5t <= 1.55t) blocks `558` on Depot #2,
  ;; gets pulled off to home side (`move`), and has NO L3/L4 `attack` overwrite!
  (define rt-4b (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define marines-blocking (cons (mk-u 33199 'marine 40.5 32.9 #:hp 45.0) (cdr marines-35t)))
  (define res-4b
    (step-live-bot-runtime!
     rt-4b (mk-live-obs #:race 'Terran #:enemy-race 'Zerg #:frame 100
                        #:minerals 50 #:gas 0 #:supply-used 16 #:supply-cap 31 #:army-supply 8
                        #:mineral-harvesters 0 #:vespene-harvesters 0
                        #:base-x bx #:base-y by #:nat-x nx #:nat-y ny
                        #:ally-units marines-blocking #:ally-buildings wall-bldgs
                        #:enemy-units lings-8
                        #:enemy-buildings (list (mk-u 33291 'evolution-chamber 54.0 29.0 #:hp 750.0)))))
  (define acts-4b (hash-ref res-4b 'actions '()))
  (check-test "T4b-sc2-nc11-blocking-marine-on-depot-waits-558-and-pulls-off-without-attack-overwrite"
              (and (raised-id? acts-4b 33002)
                   (not (raised-id? acts-4b 33004))
                   (unit-has-action? acts-4b 33199 '(move))
                   (not (unit-has-action? acts-4b 33199 '(attack attack-unit attack-pos))))
              (format "r1=~a r2=~a pullBlk=~a atkBlk=~a acts=~a"
                      (raised-id? acts-4b 33002) (raised-id? acts-4b 33004)
                      (unit-has-action? acts-4b 33199 '(move))
                      (unit-has-action? acts-4b 33199 '(attack attack-unit attack-pos))
                      acts-4b))

  ;; T4c (novel-56 alignment): Non-overlapping Marines behind lowered Depot (|dx|=1.50 > 1.45 Chebyshev)
  ;; already within 4.0t <= 5.0t firing range of Zerglings keep firing while Depot raises immediately!
  (define rt-4c (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define marines-inrange
    (for/list ([i (in-range 4)])
      (mk-u (+ 33300 i) 'marine 38.5 (+ 32.0 (* 0.5 i)) #:hp 45.0)))
  (define lings-close
    (for/list ([i (in-range 4)])
      (mk-u (+ 33350 i) 'zergling 42.2 (+ 32.0 (* 0.5 i)) #:hp 35.0)))
  (define res-4c
    (step-live-bot-runtime!
     rt-4c (mk-live-obs #:race 'Terran #:enemy-race 'Zerg #:frame 2200
                        #:minerals 50 #:gas 0 #:supply-used 16 #:supply-cap 31 #:army-supply 4
                        #:mineral-harvesters 0 #:vespene-harvesters 0
                        #:base-x bx #:base-y by #:nat-x nx #:nat-y ny
                        #:ally-units marines-inrange #:ally-buildings wall-bldgs
                        #:enemy-units lings-close
                        #:enemy-buildings (list (mk-u 33390 'hatchery 136.0 136.0 #:hp 1500.0)))))
  (define acts-4c (hash-ref res-4c 'actions '()))
  (define inrange-attacking?
    (for/or ([i (in-range 4)])
      (unit-has-action? acts-4c (+ 33300 i) '(attack attack-unit attack-pos))))
  (check-test "T4c-novel56-inrange-behind-wall-marines-keep-firing-while-depot-raises"
              (and (raised-id? acts-4c 33004) inrange-attacking?)
              (format "r2=~a inRangeAtk=~a acts=~a" (raised-id? acts-4c 33004) inrange-attacking? acts-4c)))

(printf "=== Loop 94C Lane 1 Runtime Summary: ~a/~a passed, ~a failed ===\n"
        pass-count (+ pass-count fail-count) fail-count)
(when (> fail-count 0) (exit 1))
