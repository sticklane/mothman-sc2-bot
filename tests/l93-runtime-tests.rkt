#lang racket/base

;; =============================================================================
;; Loop 93 Runtime Verification Suite (`lib/bot-runtime.rkt`):
;;   T1a/T1b (Rank 2)  : Terran heavy-ground Siege Tank gas floor (idle FacTL,
;;                       < 4 Tanks or < 6 vs >= 8 Roaches/Tanks/Stalkers/Marauders,
;;                       gas >= 50) reserves 125G from Armory/upgrades/Medivac#3+/
;;                       Marauder; busy Factory allows upgrades; 130G trains Tank #3.
;;   T2a/T2b (Rank 4A) : 3/4-base Terran CC escrow generalizes beyond 2-base
;;                       when saving_for=command-center (u >= 600) & home safe;
;;                       releases immediately under home attack.
;;   T3a/T3b (Rank 4B) : OWM fogged Queens (>= 4) trigger Ghost training;
;;                       heavy enemy AA (>= 10) + gas escrow caps suicidal
;;                       Medivac rebuilds so Ghost trains cleanly.
;; =============================================================================

(require racket/list
         "../lib/bot-runtime.rkt"
         "../lib/opponent-world-model.rkt")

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

(define (mk-live-obs #:race [race 'Terran]
                     #:enemy-race enemy-race
                     #:frame frame
                     #:minerals [minerals 250]
                     #:gas [gas 150]
                     #:supply-used [sup-used 80]
                     #:supply-cap [sup-cap 130]
                     #:army-supply [army-sup 30]
                     #:mineral-harvesters [mharv 44]
                     #:vespene-harvesters [vharv 12]
                     #:base-x [bx 32.5]
                     #:base-y [by 32.5]
                     #:nat-x [nx 62.5]
                     #:nat-y [ny 32.5]
                     #:ally-units [au '()]
                     #:ally-buildings [ab '()]
                     #:enemy-units [eu '()]
                     #:enemy-buildings [eb '()]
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

(printf "=== Loop 93 Runtime Verification Suite ===\n")

;; ---------------------------------------------------------------------------
;; T1a & T1b (Rank 2): Heavy-Ground Siege Tank Gas Floor (50..124G Hold & 130G Train)
;; ---------------------------------------------------------------------------
(let ()
  (define bx 32.5) (define by 32.5) (define nx 62.5) (define ny 32.5)
  (define e-roaches-12
    (for/list ([i (in-range 12)])
      (mk-u (+ 10100 i) 'roach 108.0 (+ 80.0 (* 0.8 i)) #:hp 145.0)))
  (define marines-12
    (for/list ([i (in-range 12)])
      (mk-u (+ 10130 i) 'marine 58.0 (+ 30.0 (* 0.3 i)) #:hp 45.0)))
  (define ally-base-units
    (append (mk-workers 44 bx by 10150)
            marines-12
            (list (mk-u 10120 'siege-tank 56.0 32.5 #:hp 175.0)
                  (mk-u 10121 'siege-tank 57.0 34.5 #:hp 175.0)
                  (mk-u 10122 'medivac 55.0 32.5 #:hp 150.0 #:flying #t)
                  (mk-u 10123 'medivac 55.0 34.5 #:hp 150.0 #:flying #t))))
  (define (mk-bldgs fac-oc)
    (list (mk-u 10200 'orbital-command bx by #:hp 1500.0 #:order-count 1)
          (mk-u 10201 'orbital-command nx ny #:hp 1500.0 #:order-count 1)
          (mk-u 10202 'orbital-command 32.5 62.5 #:hp 1500.0 #:order-count 1)
          (hash-set (mk-u 10203 'barracks 40.0 32.0 #:hp 1000.0) 'addon 'barracks-techlab)
          (mk-u 10204 'barracks-techlab 42.5 32.0 #:hp 400.0)
          (hash-set (mk-u 10205 'barracks 40.0 29.0 #:hp 1000.0) 'addon 'barracks-reactor)
          (mk-u 10206 'barracks-reactor 42.5 29.0 #:hp 400.0)
          (hash-set (mk-u 10207 'factory 40.0 36.0 #:hp 1250.0 #:order-count fac-oc) 'addon 'factory-techlab)
          (mk-u 10208 'factory-techlab 42.5 36.0 #:hp 400.0)
          (hash-set (mk-u 10209 'starport 38.0 40.0 #:hp 1300.0) 'addon 'starport-reactor)
          (mk-u 10210 'starport-reactor 40.5 40.0 #:hp 400.0)
          (mk-u 10211 'engineering-bay 30.0 38.0 #:hp 850.0)
          (mk-u 10212 'refinery 30.0 36.0 #:hp 500.0)
          (mk-u 10213 'refinery 35.0 29.0 #:hp 500.0)
          (mk-u 10214 'refinery 60.0 36.0 #:hp 500.0)
          (mk-u 10215 'refinery 65.0 29.0 #:hp 500.0)))

  ;; T1a: Idle FacTL at 110G (< 125G) with 2 Tanks vs 12 Roaches holds gas from Armory/Medivac#3/upgrades/Marauder.
  (define rt-hold (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define acts-hold
    (step-layer2-economy!
     rt-hold (mk-live-obs #:enemy-race 'Zerg #:frame 8200
                          #:minerals 350 #:gas 110 #:supply-used 76 #:supply-cap 125 #:army-supply 26
                          #:ally-units ally-base-units #:ally-buildings (mk-bldgs 0)
                          #:enemy-units e-roaches-12
                          #:enemy-buildings (list (mk-u 10290 'hatchery 136.0 136.0 #:hp 1500.0))
                          #:mineral-patches (mk-min-patches bx by 10900))))
  (define drained-gas?
    (ormap (lambda (a)
             (and (pair? a)
                  (or (and (eq? (car a) 'build) (eq? (second a) 'armory))
                      (and (eq? (car a) 'train) (memq (second a) '(medivac marauder)))
                      (and (eq? (car a) 'research)
                           (memq (second a) '(stimpack combat-shield terran-infantry-weapons-1 terran-infantry-armor-1))))))
           acts-hold))
  (check-test "T1a-terran-heavy-ground-tank-gas-floor-blocks-armory-medivac3-upg-marauder"
              (not drained-gas?)
              (format "drained-gas?=~a acts=~a" drained-gas? acts-hold))

  ;; T1b1: Same idle FacTL at 130G immediately trains Siege Tank #3 (floor=6 vs >= 8 Roaches).
  (define rt-train (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define acts-train
    (step-layer2-economy!
     rt-train (mk-live-obs #:enemy-race 'Zerg #:frame 8200
                           #:minerals 350 #:gas 130 #:supply-used 76 #:supply-cap 125 #:army-supply 26
                           #:ally-units ally-base-units #:ally-buildings (mk-bldgs 0)
                           #:enemy-units e-roaches-12
                           #:enemy-buildings (list (mk-u 10290 'hatchery 136.0 136.0 #:hp 1500.0))
                           #:mineral-patches (mk-min-patches bx by 10910))))
  (define trained-tank3? (ormap (lambda (a) (equal? a '(train siege-tank))) acts-train))
  (check-test "T1b1-terran-heavy-ground-130g-trains-siege-tank-3-vs-12-roaches"
              trained-tank3?
              (format "trained-tank3?=~a acts=~a" trained-tank3? acts-train))

  ;; T1b2: When Factory is BUSY (order-count=1), 110G is NOT held and gas upgrade/Armory proceeds freely.
  (define rt-busy (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define acts-busy
    (step-layer2-economy!
     rt-busy (mk-live-obs #:enemy-race 'Zerg #:frame 8200
                          #:minerals 350 #:gas 110 #:supply-used 76 #:supply-cap 125 #:army-supply 26
                          #:ally-units ally-base-units #:ally-buildings (mk-bldgs 1)
                          #:enemy-units e-roaches-12
                          #:enemy-buildings (list (mk-u 10290 'hatchery 136.0 136.0 #:hp 1500.0))
                          #:mineral-patches (mk-min-patches bx by 10920))))
  (define spent-gas-while-busy?
    (ormap (lambda (a)
             (and (pair? a)
                  (or (eq? (car a) 'research)
                      (and (eq? (car a) 'build) (eq? (second a) 'armory))
                      (and (eq? (car a) 'train) (memq (second a) '(medivac marauder))))))
           acts-busy))
  (check-test "T1b2-terran-busy-factory-releases-tank-gas-floor-for-upgrades"
              spent-gas-while-busy?
              (format "spent-gas-while-busy?=~a acts=~a" spent-gas-while-busy? acts-busy)))

;; ---------------------------------------------------------------------------
;; T2a & T2b (Rank 4A): 3-Base Terran CC Escrow Holds Minerals Safely & Releases Under Attack
;; ---------------------------------------------------------------------------
(let ()
  (define bx 32.5) (define by 32.5) (define nx 62.5) (define ny 32.5)
  (define marines-20 (for/list ([i (in-range 20)]) (mk-u (+ 10300 i) 'marine 58.0 (+ 30.0 (* 0.3 i)) #:hp 45.0)))
  (define tanks-4 (for/list ([i (in-range 4)]) (mk-u (+ 10330 i) 'siege-tank 56.0 (+ 32.5 (* 1.0 i)) #:hp 175.0)))
  (define ally-u
    (append (mk-workers 56 bx by 10340) marines-20 tanks-4
            (list (mk-u 10336 'medivac 55.0 32.5 #:hp 150.0 #:flying #t)
                  (mk-u 10337 'medivac 55.0 34.5 #:hp 150.0 #:flying #t))))
  (define ally-b
    (list (mk-u 10400 'orbital-command bx by #:hp 1500.0)
          (mk-u 10401 'orbital-command nx ny #:hp 1500.0)
          (mk-u 10402 'orbital-command 32.5 62.5 #:hp 1500.0)
          (hash-set (mk-u 10403 'barracks 40.0 32.0 #:hp 1000.0) 'addon 'barracks-techlab)
          (mk-u 10404 'barracks-techlab 42.5 32.0 #:hp 400.0)
          (hash-set (mk-u 10405 'barracks 40.0 29.0 #:hp 1000.0) 'addon 'barracks-reactor)
          (mk-u 10406 'barracks-reactor 42.5 29.0 #:hp 400.0)
          (hash-set (mk-u 10407 'barracks 40.0 26.0 #:hp 1000.0) 'addon 'barracks-reactor)
          (mk-u 10408 'barracks-reactor 42.5 26.0 #:hp 400.0)
          (hash-set (mk-u 10409 'factory 40.0 36.0 #:hp 1250.0 #:order-count 1) 'addon 'factory-techlab)
          (mk-u 10410 'factory-techlab 42.5 36.0 #:hp 400.0)
          (hash-set (mk-u 10411 'starport 38.0 40.0 #:hp 1300.0) 'addon 'starport-reactor)
          (mk-u 10412 'starport-reactor 40.5 40.0 #:hp 400.0)
          (mk-u 10413 'engineering-bay 30.0 38.0 #:hp 850.0 #:order-count 1)
          (mk-u 10414 'armory 30.0 41.0 #:hp 750.0 #:order-count 1)
          (mk-u 10421 'ghost-academy 34.0 38.0 #:hp 1250.0 #:order-count 1)
          (mk-u 10415 'refinery 30.0 36.0 #:hp 500.0)
          (mk-u 10416 'refinery 35.0 29.0 #:hp 500.0)
          (mk-u 10417 'refinery 60.0 36.0 #:hp 500.0)
          (mk-u 10418 'refinery 65.0 29.0 #:hp 500.0)
          (mk-u 10419 'refinery 30.0 66.0 #:hp 500.0)
          (mk-u 10420 'refinery 35.0 59.0 #:hp 500.0)))

  ;; T2a: Safe 3-base Terran at 260M with PMB saving_for=command-center holds minerals (no Marine/SCV drain).
  (define rt-3b (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define acts-3b
    (step-layer2-economy!
     rt-3b (mk-live-obs #:enemy-race 'Zerg #:frame 11800
                        #:minerals 260 #:gas 90 #:supply-used 96 #:supply-cap 140 #:army-supply 36
                        #:mineral-harvesters 48 #:vespene-harvesters 12
                        #:ally-units ally-u #:ally-buildings ally-b
                        #:enemy-buildings (list (mk-u 10490 'hatchery 136.0 136.0 #:hp 1500.0))
                        #:mineral-patches (mk-min-patches bx by 10930)
                        #:extra (hasheq 'researched-upgrades '(stimpack combat-shield terran-infantry-weapons-1 personal-cloaking)))))
  (define drained-for-4th-cc?
    (ormap (lambda (a) (and (pair? a) (eq? (car a) 'train) (memq (second a) '(marine marauder medivac scv)))) acts-3b))
  (check-test "T2a-terran-3base-cc-escrow-holds-minerals-for-4th-cc"
              (not drained-for-4th-cc?)
              (format "drained=~a prio=~a acts=~a"
                      drained-for-4th-cc?
                      (hash-ref (live-bot-runtime-last-telemetry rt-3b) 'priority-log-line #f)
                      acts-3b))

  ;; T2b: Under immediate home attack (6 Roaches at Main), 3-base CC escrow releases immediately!
  (define rt-3b-atk (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define home-roaches-6 (for/list ([i (in-range 6)]) (mk-u (+ 10450 i) 'roach 44.0 (+ 31.0 (* 0.5 i)) #:hp 145.0)))
  (define acts-3b-atk
    (step-layer2-economy!
     rt-3b-atk (mk-live-obs #:enemy-race 'Zerg #:frame 11800
                            #:minerals 260 #:gas 90 #:supply-used 96 #:supply-cap 140 #:army-supply 36
                            #:mineral-harvesters 48 #:vespene-harvesters 12
                            #:ally-units ally-u #:ally-buildings ally-b
                            #:enemy-units home-roaches-6
                            #:enemy-buildings (list (mk-u 10490 'hatchery 136.0 136.0 #:hp 1500.0))
                            #:mineral-patches (mk-min-patches bx by 10940)
                            #:extra (hasheq 'under-attack? #t 'researched-upgrades '(stimpack combat-shield terran-infantry-weapons-1 personal-cloaking)))))
  (define trained-defense?
    (ormap (lambda (a)
             (and (pair? a)
                  (or (and (eq? (car a) 'train) (memq (second a) '(marine marauder siege-tank viking)))
                      (and (eq? (car a) 'build) (eq? (second a) 'bunker)))))
           acts-3b-atk))
  (check-test "T2b-terran-3base-cc-escrow-releases-under-home-attack"
              trained-defense?
              (format "trained-defense?=~a acts=~a" trained-defense? acts-3b-atk)))

;; ---------------------------------------------------------------------------
;; T3a & T3b (Rank 4B): OWM Fogged Queens Trigger Ghost & AA >= 10 Caps Suicidal Medivac
;; ---------------------------------------------------------------------------
(let ()
  (define bx 32.5) (define by 32.5) (define nx 62.5) (define ny 32.5)
  (define marines-12 (for/list ([i (in-range 12)]) (mk-u (+ 10500 i) 'marine 58.0 (+ 30.0 (* 0.3 i)) #:hp 45.0)))
  (define tanks-4 (for/list ([i (in-range 4)]) (mk-u (+ 10520 i) 'siege-tank 56.0 (+ 32.5 (* 1.0 i)) #:hp 175.0)))
  (define libs-8 (for/list ([i (in-range 8)]) (mk-u (+ 10590 i) 'liberator 54.0 (+ 32.5 (* 0.8 i)) #:hp 180.0 #:flying #t)))
  (define ally-u-nomed (append (mk-workers 56 bx by 10530) marines-12 tanks-4 libs-8))
  (define ally-b
    (list (mk-u 10600 'orbital-command bx by #:hp 1500.0 #:order-count 1)
          (mk-u 10601 'orbital-command nx ny #:hp 1500.0 #:order-count 1)
          (mk-u 10602 'orbital-command 32.5 62.5 #:hp 1500.0 #:order-count 1)
          (mk-u 10603 'orbital-command 62.5 62.5 #:hp 1500.0 #:order-count 1)
          (hash-set (mk-u 10604 'barracks 40.0 32.0 #:hp 1000.0) 'addon 'barracks-techlab)
          (mk-u 10605 'barracks-techlab 42.5 32.0 #:hp 400.0)
          (hash-set (mk-u 10606 'barracks 40.0 29.0 #:hp 1000.0) 'addon 'barracks-techlab)
          (mk-u 10607 'barracks-techlab 42.5 29.0 #:hp 400.0)
          (hash-set (mk-u 10608 'factory 40.0 36.0 #:hp 1250.0 #:order-count 1) 'addon 'factory-techlab)
          (mk-u 10609 'factory-techlab 42.5 36.0 #:hp 400.0)
          (hash-set (mk-u 10610 'starport 38.0 40.0 #:hp 1300.0) 'addon 'starport-reactor)
          (mk-u 10611 'starport-reactor 40.5 40.0 #:hp 400.0)
          (mk-u 10612 'ghost-academy 34.0 38.0 #:hp 1250.0 #:order-count 1)
          (mk-u 10613 'engineering-bay 30.0 38.0 #:hp 850.0 #:order-count 1)
          (mk-u 10621 'missile-turret 30.0 34.0 #:hp 250.0)
          (mk-u 10614 'armory 30.0 41.0 #:hp 750.0 #:order-count 1)
          (mk-u 10615 'refinery 30.0 36.0 #:hp 500.0)
          (mk-u 10616 'refinery 35.0 29.0 #:hp 500.0)
          (mk-u 10617 'refinery 60.0 36.0 #:hp 500.0)
          (mk-u 10618 'refinery 65.0 29.0 #:hp 500.0)
          (mk-u 10619 'refinery 30.0 66.0 #:hp 500.0)
          (mk-u 10620 'refinery 35.0 59.0 #:hp 500.0)))
  (define e-queens-14 (for/list ([i (in-range 14)]) (mk-u (+ 10650 i) 'queen 120.0 (+ 100.0 (* 0.8 i)) #:hp 175.0)))

  ;; T3a: Seed OWM with 14 Queens at f=11000, then step f=11120 with 0 visible enemies (all Queens in Nydus/fog).
  ;; Even with 0 Medivacs & 140G (< 225G), AA Medivac cap blocks suicidal Medivac rebuild & trains Ghost!
  (define rt-g (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (step-layer2-economy!
   rt-g (mk-live-obs #:enemy-race 'Zerg #:frame 11000
                     #:minerals 50 #:gas 20 #:supply-used 90 #:supply-cap 140 #:army-supply 30
                     #:ally-units ally-u-nomed #:ally-buildings ally-b
                     #:enemy-units e-queens-14
                     #:enemy-buildings (list (mk-u 10690 'hatchery 136.0 136.0 #:hp 1500.0))
                     #:mineral-patches (mk-min-patches bx by 10950)
                     #:extra (hasheq 'enable-opponent-world-model #t
                                     'researched-upgrades '(stimpack combat-shield concussive-shells personal-cloaking))))
  (define acts-fog-ghost
    (step-layer2-economy!
     rt-g (mk-live-obs #:enemy-race 'Zerg #:frame 11120
                       #:minerals 220 #:gas 140 #:supply-used 90 #:supply-cap 140 #:army-supply 30
                       #:ally-units ally-u-nomed #:ally-buildings ally-b
                       #:enemy-units '()
                       #:enemy-buildings (list (mk-u 10690 'hatchery 136.0 136.0 #:hp 1500.0))
                       #:mineral-patches (mk-min-patches bx by 10950)
                       #:extra (hasheq 'enable-opponent-world-model #t
                                       'researched-upgrades '(stimpack combat-shield concussive-shells personal-cloaking)))))
  (define trained-ghost? (ormap (lambda (a) (equal? a '(train ghost))) acts-fog-ghost))
  (define trained-medivac? (ormap (lambda (a) (equal? a '(train medivac))) acts-fog-ghost))
  (check-test "T3a-owm-fogged-queens-trigger-ghost-training"
              trained-ghost?
              (format "trained-ghost?=~a prio=~a acts=~a"
                      trained-ghost?
                      (hash-ref (live-bot-runtime-last-telemetry rt-g) 'priority-log-line #f)
                      acts-fog-ghost))
  (check-test "T3b-heavy-enemy-aa-and-ghost-escrow-caps-suicidal-medivac-rebuild"
              (and trained-ghost? (not trained-medivac?))
              (format "trained-ghost?=~a trained-medivac?=~a acts=~a"
                      trained-ghost? trained-medivac? acts-fog-ghost))

  ;; T3c: On 3 bases with 14 distant OWM Queens & PMB saving_for=command-center (u=705),
  ;; 3-base CC escrow holds cleanly (no Medivac/Marine drain while home is safe!).
  (define rt-g3 (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define ally-b-3cc (filter (lambda (b) (not (= (hash-ref b 'id 0) 10603))) ally-b))
  (step-layer2-economy!
   rt-g3 (mk-live-obs #:enemy-race 'Zerg #:frame 11000
                      #:minerals 50 #:gas 20 #:supply-used 110 #:supply-cap 160 #:army-supply 50
                      #:ally-units ally-u-nomed #:ally-buildings ally-b-3cc
                      #:enemy-units e-queens-14
                      #:enemy-buildings (list (mk-u 10690 'hatchery 136.0 136.0 #:hp 1500.0))
                      #:mineral-patches (mk-min-patches bx by 10960)
                      #:extra (hasheq 'enable-opponent-world-model #t
                                      'researched-upgrades '(stimpack combat-shield concussive-shells personal-cloaking))))
  (define acts-g3
    (step-layer2-economy!
     rt-g3 (mk-live-obs #:enemy-race 'Zerg #:frame 11120
                        #:minerals 220 #:gas 140 #:supply-used 110 #:supply-cap 160 #:army-supply 50
                        #:ally-units ally-u-nomed #:ally-buildings ally-b-3cc
                        #:enemy-units '()
                        #:enemy-buildings (list (mk-u 10690 'hatchery 136.0 136.0 #:hp 1500.0))
                        #:mineral-patches (mk-min-patches bx by 10960)
                        #:extra (hasheq 'enable-opponent-world-model #t
                                        'researched-upgrades '(stimpack combat-shield concussive-shells personal-cloaking)))))
  (define drained-g3?
    (ormap (lambda (a) (and (pair? a) (eq? (car a) 'train) (memq (second a) '(medivac marine marauder)))) acts-g3))
  (check-test "T3c-3base-cc-escrow-holds-even-with-distant-owm-queens"
              (not drained-g3?)
              (format "drained-g3?=~a prio=~a acts=~a"
                      drained-g3?
                      (hash-ref (live-bot-runtime-last-telemetry rt-g3) 'priority-log-line #f)
                      acts-g3)))

;; ---------------------------------------------------------------------------
;; T4a & T4b (#3271 #1): Protoss Under-Attack Robo Escrow Near-Ready & 0-Gas Zealot
;; ---------------------------------------------------------------------------
(let ()
  (define bx 32.5) (define by 32.5) (define nx 62.5) (define ny 32.5)
  (define stalkers-10 (for/list ([i (in-range 10)]) (mk-u (+ 11000 i) 'stalker 56.0 (+ 30.0 (* 0.4 i)) #:hp 80.0 #:shield 80.0)))
  (define e-roaches-10 (for/list ([i (in-range 10)]) (mk-u (+ 11050 i) 'roach 68.0 (+ 30.0 (* 0.6 i)) #:hp 145.0)))
  (define p-bldgs
    (list (mk-u 11100 'nexus bx by #:hp 1000.0 #:shield 1000.0 #:order-count 1)
          (mk-u 11101 'nexus nx ny #:hp 1000.0 #:shield 1000.0 #:order-count 1)
          (mk-u 11102 'nexus 32.5 62.5 #:hp 1000.0 #:shield 1000.0 #:order-count 1)
          (mk-u 11103 'pylon 36.0 35.0 #:hp 200.0 #:shield 200.0)
          (mk-u 11104 'gateway 38.0 33.0 #:hp 500.0 #:shield 500.0)
          (mk-u 11105 'gateway 41.0 33.0 #:hp 500.0 #:shield 500.0)
          (mk-u 11106 'gateway 44.0 33.0 #:hp 500.0 #:shield 500.0)
          (mk-u 11107 'cybernetics-core 35.0 37.0 #:hp 550.0 #:shield 550.0)
          (mk-u 11108 'robotics-facility 39.0 37.0 #:hp 450.0 #:shield 450.0)
          (mk-u 11109 'robotics-bay 42.0 37.0 #:hp 500.0 #:shield 500.0)
          (mk-u 11110 'twilight-council 33.0 39.0 #:hp 500.0 #:shield 500.0)
          (mk-u 11111 'assimilator 30.0 36.0 #:hp 300.0 #:shield 300.0)
          (mk-u 11112 'assimilator 35.0 29.0 #:hp 300.0 #:shield 300.0)
          (mk-u 11113 'assimilator 60.0 36.0 #:hp 300.0 #:shield 300.0)
          (mk-u 11114 'assimilator 65.0 29.0 #:hp 300.0 #:shield 300.0)))
  (define p-units
    (append (mk-workers 44 bx by 11020 'probe)
            (list (mk-u 11015 'observer 54.0 32.5 #:hp 40.0 #:shield 20.0 #:flying #t))
            stalkers-10))

  ;; T4a: Under base attack with gas-short Colossus (139G < 200G-50G), Gateway releases Stalker/Zealot!
  (define rt-p1 (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss))
  (define acts-p1
    (step-layer2-economy!
     rt-p1 (mk-live-obs #:race 'Protoss #:enemy-race 'Zerg #:frame 15008
                        #:minerals 345 #:gas 139 #:supply-used 74 #:supply-cap 110 #:army-supply 20
                        #:mineral-harvesters 36 #:vespene-harvesters 12
                        #:ally-units p-units #:ally-buildings p-bldgs #:enemy-units e-roaches-10
                        #:enemy-buildings (list (mk-u 11190 'hatchery 136.0 136.0 #:hp 1500.0))
                        #:mineral-patches (mk-min-patches bx by 11900)
                        #:extra (hasheq 'under-attack? #t 'researched-upgrades '(charge blink)))))
  (define trained-gw-p1?
    (ormap (lambda (a) (and (pair? a) (memq (car a) '(train warp-in)) (memq (second a) '(stalker zealot)))) acts-p1))
  (check-test "T4a-protoss-under-attack-gas-short-colossus-releases-gateway-defense"
              trained-gw-p1?
              (format "trained-gw?=~a prio=~a acts=~a"
                      trained-gw-p1?
                      (hash-ref (live-bot-runtime-last-telemetry rt-p1) 'priority-log-line #f)
                      acts-p1))

  ;; T4b: Under base attack with near-ready Colossus (165G < 200G), 0-gas Zealot is STILL not blocked!
  (define rt-p2 (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss))
  (define acts-p2
    (step-layer2-economy!
     rt-p2 (mk-live-obs #:race 'Protoss #:enemy-race 'Zerg #:frame 15008
                        #:minerals 345 #:gas 165 #:supply-used 74 #:supply-cap 110 #:army-supply 20
                        #:mineral-harvesters 36 #:vespene-harvesters 12
                        #:ally-units p-units #:ally-buildings p-bldgs #:enemy-units e-roaches-10
                        #:enemy-buildings (list (mk-u 11190 'hatchery 136.0 136.0 #:hp 1500.0))
                        #:mineral-patches (mk-min-patches bx by 11910)
                        #:extra (hasheq 'under-attack? #t 'researched-upgrades '(charge blink)))))
  (define trained-zealot-p2?
    (ormap (lambda (a) (and (pair? a) (memq (car a) '(train warp-in)) (eq? (second a) 'zealot))) acts-p2))
  (check-test "T4b-protoss-under-attack-colossus-gas-short-never-blocks-0gas-zealot"
              trained-zealot-p2?
              (format "trained-zealot?=~a prio=~a acts=~a"
                      trained-zealot-p2?
                      (hash-ref (live-bot-runtime-last-telemetry rt-p2) 'priority-log-line #f)
                      acts-p2)))

;; ---------------------------------------------------------------------------
;; T5 (#3271 #2): Zerg HydraliskDen Escrow Blocks Evo/Lair Upgrades & Ravager Theft
;; ---------------------------------------------------------------------------
(let ()
  (define bx 32.5) (define by 32.5) (define nx 62.5) (define ny 32.5)
  (define roaches-8 (for/list ([i (in-range 8)]) (mk-u (+ 11200 i) 'roach 56.0 (+ 30.0 (* 0.5 i)) #:hp 145.0)))
  (define e-imm-stalk
    (append (for/list ([i (in-range 4)]) (mk-u (+ 11250 i) 'immortal 110.0 (+ 90.0 (* 0.8 i)) #:hp 200.0 #:shield 100.0))
            (for/list ([i (in-range 10)]) (mk-u (+ 11260 i) 'stalker 112.0 (+ 90.0 (* 0.5 i)) #:hp 80.0 #:shield 80.0))
            (list (mk-u 11280 'void-ray 114.0 92.0 #:hp 150.0 #:shield 100.0 #:flying #t)
                  (mk-u 11281 'void-ray 115.0 94.0 #:hp 150.0 #:shield 100.0 #:flying #t))))
  (define rt-z (make-live-bot-runtime #:bot-name 'Mothman-Z #:race 'Zerg))
  (define acts-z
    (step-layer2-economy!
     rt-z (mk-live-obs #:race 'Zerg #:enemy-race 'Protoss #:frame 11440
                       #:minerals 130 #:gas 105 #:supply-used 76 #:supply-cap 110 #:army-supply 22
                       #:mineral-harvesters 40 #:vespene-harvesters 12
                       #:ally-units (append (mk-workers 48 bx by 11210 'drone)
                                            (list (mk-u 11208 'queen 34.0 32.5 #:hp 175.0)
                                                  (mk-u 11209 'queen 64.0 32.5 #:hp 175.0)
                                                  (mk-u 11295 'overseer 54.0 32.5 #:hp 200.0 #:flying #t))
                                            roaches-8)
                       #:ally-buildings (list (mk-u 11300 'lair bx by #:hp 2000.0)
                                              (mk-u 11301 'hatchery nx ny #:hp 1500.0)
                                              (mk-u 11302 'hatchery 32.5 62.5 #:hp 1500.0)
                                              (mk-u 11303 'spawning-pool 36.0 35.0 #:hp 1000.0)
                                              (mk-u 11304 'roach-warren 38.0 35.0 #:hp 850.0)
                                              (mk-u 11305 'evolution-chamber 34.0 38.0 #:hp 750.0)
                                              (mk-u 11306 'extractor 30.0 36.0 #:hp 500.0)
                                              (mk-u 11307 'extractor 35.0 29.0 #:hp 500.0)
                                              (mk-u 11308 'extractor 60.0 36.0 #:hp 500.0)
                                              (mk-u 11309 'extractor 65.0 29.0 #:hp 500.0))
                       #:enemy-units e-imm-stalk
                       #:enemy-buildings (list (mk-u 11390 'nexus 136.0 136.0 #:hp 1000.0 #:shield 1000.0)
                                               (mk-u 11391 'stargate 132.0 132.0 #:hp 600.0 #:shield 600.0))
                       #:mineral-patches (mk-min-patches bx by 11920))))
  (define built-hydra-den? (ormap (lambda (a) (and (pair? a) (eq? (car a) 'build) (eq? (second a) 'hydralisk-den))) acts-z))
  (define stole-gas?
    (ormap (lambda (a) (and (pair? a) (or (eq? (car a) 'research) (and (eq? (car a) 'morph) (eq? (second a) 'ravager))))) acts-z))
  (check-test "T5-zerg-hydraden-escrow-blocks-evo-lair-upg-and-ravager-theft-and-builds-den"
              (and built-hydra-den? (not stole-gas?))
              (format "built-den?=~a stole-gas?=~a prio=~a acts=~a"
                      built-hydra-den? stole-gas?
                      (hash-ref (live-bot-runtime-last-telemetry rt-z) 'priority-log-line #f)
                      acts-z)))

;; ---------------------------------------------------------------------------
;; T6 (#3271 #3): Protoss vs Reapers Never Lets Sentry Steal Stalker #2 Gas
;; ---------------------------------------------------------------------------
(let ()
  (define bx 32.5) (define by 32.5) (define nx 62.5) (define ny 32.5)
  (define e-reapers-6 (for/list ([i (in-range 6)]) (mk-u (+ 11400 i) 'reaper 38.0 (+ 31.0 (* 0.5 i)) #:hp 60.0)))
  (define rt-rep (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss))
  (define acts-rep
    (step-layer2-economy!
     rt-rep (mk-live-obs #:race 'Protoss #:enemy-race 'Terran #:frame 4588
                         #:minerals 100 #:gas 122 #:supply-used 28 #:supply-cap 46 #:army-supply 4
                         #:mineral-harvesters 20 #:vespene-harvesters 6
                         #:ally-units (append (mk-workers 24 bx by 11410 'probe)
                                              (list (mk-u 11408 'stalker 35.0 32.5 #:hp 80.0 #:shield 80.0)
                                                    (mk-u 11409 'zealot 36.0 33.5 #:hp 100.0 #:shield 50.0)))
                         #:ally-buildings (list (mk-u 11450 'nexus bx by #:hp 1000.0 #:shield 1000.0 #:order-count 1)
                                                (mk-u 11451 'pylon 36.0 35.0 #:hp 200.0 #:shield 200.0)
                                                (mk-u 11452 'gateway 38.0 33.0 #:hp 500.0 #:shield 500.0)
                                                (mk-u 11453 'cybernetics-core 35.0 37.0 #:hp 550.0 #:shield 550.0)
                                                (mk-u 11454 'assimilator 30.0 36.0 #:hp 300.0 #:shield 300.0)
                                                (mk-u 11455 'assimilator 35.0 29.0 #:hp 300.0 #:shield 300.0))
                         #:enemy-units e-reapers-6
                         #:enemy-buildings (list (mk-u 11490 'command-center 136.0 136.0 #:hp 1500.0))
                         #:mineral-patches (mk-min-patches bx by 11930))))
  (define trained-sentry?
    (ormap (lambda (a) (and (pair? a) (memq (car a) '(train warp-in)) (eq? (second a) 'sentry))) acts-rep))
  (check-test "T6-protoss-vs-reapers-never-trains-sentry-before-4-stalkers"
              (not trained-sentry?)
              (format "trained-sentry?=~a prio=~a acts=~a"
                      trained-sentry?
                      (hash-ref (live-bot-runtime-last-telemetry rt-rep) 'priority-log-line #f)
                      acts-rep)))

;; ---------------------------------------------------------------------------
;; T7 (#3278/#3279): Protoss Anti-Colossus Air Pivot + Tempest & TemplarArchive
;; ---------------------------------------------------------------------------
(let ()
  (define bx 32.5) (define by 32.5) (define nx 62.5) (define ny 32.5)
  (define (mk-p-bldgs #:robo-busy? [robo-busy? #f] #:with-sg? [with-sg? #f])
    (append
     (list (mk-u 12000 'nexus bx by #:hp 1000.0 #:shield 1000.0 #:order-count 1)
           (mk-u 12001 'nexus nx ny #:hp 1000.0 #:shield 1000.0 #:order-count 1)
           (mk-u 12002 'nexus 32.5 62.5 #:hp 1000.0 #:shield 1000.0 #:order-count 1)
           (mk-u 12003 'pylon 36.0 35.0 #:hp 200.0 #:shield 200.0)
           (mk-u 12004 'pylon 38.0 37.0 #:hp 200.0 #:shield 200.0)
           (mk-u 12005 'warp-gate 38.0 33.0 #:hp 500.0 #:shield 500.0)
           (mk-u 12006 'warp-gate 40.0 33.0 #:hp 500.0 #:shield 500.0)
           (mk-u 12007 'cybernetics-core 35.0 37.0 #:hp 550.0 #:shield 550.0)
           (mk-u 12008 'twilight-council 37.0 39.0 #:hp 500.0 #:shield 500.0)
           (mk-u 12009 'robotics-facility 40.0 37.0 #:hp 450.0 #:shield 450.0 #:order-count (if robo-busy? 1 0))
           (mk-u 12010 'robotics-bay 42.0 39.0 #:hp 500.0 #:shield 500.0)
           (mk-u 12011 'assimilator 30.0 36.0 #:hp 300.0 #:shield 300.0)
           (mk-u 12012 'assimilator 35.0 29.0 #:hp 300.0 #:shield 300.0)
           (mk-u 12013 'assimilator 60.0 36.0 #:hp 300.0 #:shield 300.0)
           (mk-u 12014 'assimilator 65.0 29.0 #:hp 300.0 #:shield 300.0))
     (if with-sg?
         (list (mk-u 12015 'stargate 44.0 35.0 #:hp 600.0 #:shield 600.0)
               (mk-u 12016 'fleet-beacon 46.0 37.0 #:hp 500.0 #:shield 500.0))
         '())))
  (define (mk-p-army #:colossi [colossi 0])
    (append (mk-workers 56 bx by 12100 'probe)
            (list (mk-u 12190 'observer 50.0 34.0 #:hp 40.0 #:shield 20.0 #:flying #t))
            (for/list ([i (in-range 10)]) (mk-u (+ 12200 i) 'stalker 56.0 (+ 30.0 (* 0.5 i)) #:hp 80.0 #:shield 80.0))
            (for/list ([i (in-range 6)]) (mk-u (+ 12220 i) 'zealot 57.5 (+ 30.0 (* 0.5 i)) #:hp 100.0 #:shield 50.0))
            (for/list ([i (in-range colossi)]) (mk-u (+ 12240 i) 'colossus 54.0 (+ 31.0 i) #:hp 200.0 #:shield 150.0))))
  (define (mk-t-enemies #:vikings [viks 12] #:tanks [tanks 6] #:marines [mars 10])
    (append (for/list ([i (in-range viks)]) (mk-u (+ 12300 i) 'viking-fighter 112.0 (+ 90.0 (* 0.4 i)) #:hp 135.0 #:flying #t))
            (for/list ([i (in-range tanks)]) (mk-u (+ 12330 i) 'siege-tank-sieged 114.0 (+ 90.0 (* 0.6 i)) #:hp 175.0))
            (for/list ([i (in-range mars)]) (mk-u (+ 12350 i) 'marine 115.0 (+ 88.0 (* 0.4 i)) #:hp 45.0))))
  (define t-bldgs (list (mk-u 12390 'command-center 136.0 136.0 #:hp 1500.0)
                        (mk-u 12391 'starport 132.0 132.0 #:hp 1300.0)))
  (define (trained? acts sym)
    (ormap (lambda (a) (and (pair? a) (eq? (car a) 'train) (eq? (second a) sym))) acts))
  (define (built? acts sym)
    (ormap (lambda (a) (and (pair? a) (eq? (car a) 'build) (eq? (second a) sym))) acts))

  ;; T7a: >=10 Vikings -> colossus cap=0, releases Colossus escrow, pivots Robo to Disruptor/Immortal
  (define rt-7a (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss))
  (define acts-7a
    (step-layer2-economy!
     rt-7a (mk-live-obs #:race 'Protoss #:enemy-race 'Terran #:frame 14000
                        #:minerals 340 #:gas 220 #:supply-used 108 #:supply-cap 150 #:army-supply 34
                        #:mineral-harvesters 44 #:vespene-harvesters 12
                        #:ally-units (mk-p-army #:colossi 0)
                        #:ally-buildings (mk-p-bldgs)
                        #:enemy-units (mk-t-enemies #:vikings 12 #:tanks 6 #:marines 18)
                        #:enemy-buildings t-bldgs
                        #:mineral-patches (mk-min-patches bx by 12900))))
  (check-test "T7a-protoss-12-vikings-caps-colossus-0-and-pivots-robo-to-disruptor-or-immortal"
              (and (not (trained? acts-7a 'colossus))
                   (or (trained? acts-7a 'disruptor) (trained? acts-7a 'immortal)))
              (format "prio=~a acts=~a"
                      (hash-ref (live-bot-runtime-last-telemetry rt-7a) 'priority-log-line #f)
                      acts-7a))

  ;; T7b: 7 Vikings (6..9 band) w/ 1 Colossus -> caps at 1 (no 2nd Colossus), pivots Robo to Disruptor/Immortal
  (define rt-7b (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss))
  (define acts-7b
    (step-layer2-economy!
     rt-7b (mk-live-obs #:race 'Protoss #:enemy-race 'Terran #:frame 14000
                        #:minerals 420 #:gas 260 #:supply-used 114 #:supply-cap 150 #:army-supply 40
                        #:mineral-harvesters 44 #:vespene-harvesters 12
                        #:ally-units (mk-p-army #:colossi 1)
                        #:ally-buildings (cons (mk-u 12018 'stargate 44.0 35.0 #:hp 600.0 #:shield 600.0 #:order-count 1)
                                               (mk-p-bldgs))
                        #:enemy-units (mk-t-enemies #:vikings 7 #:tanks 4 #:marines 18)
                        #:enemy-buildings t-bldgs
                        #:extra (hasheq 'researched-upgrades '(warp-gate-research charge))
                        #:mineral-patches (mk-min-patches bx by 12910))))
  (check-test "T7b-protoss-7-vikings-caps-colossus-1-and-pivots-robo-to-disruptor-or-immortal"
              (and (not (trained? acts-7b 'colossus))
                   (or (trained? acts-7b 'disruptor) (trained? acts-7b 'immortal)))
              (format "prio=~a acts=~a"
                      (hash-ref (live-bot-runtime-last-telemetry rt-7b) 'priority-log-line #f)
                      acts-7b))

  ;; T7c: Control (<6 Vikings: 2 Vikings + 18 Marines) w/ 0 Colossi -> still trains Colossus!
  (define rt-7c (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss))
  (define acts-7c
    (step-layer2-economy!
     rt-7c (mk-live-obs #:race 'Protoss #:enemy-race 'Terran #:frame 14000
                        #:minerals 340 #:gas 220 #:supply-used 108 #:supply-cap 150 #:army-supply 34
                        #:mineral-harvesters 44 #:vespene-harvesters 12
                        #:ally-units (mk-p-army #:colossi 0)
                        #:ally-buildings (mk-p-bldgs)
                        #:enemy-units (mk-t-enemies #:vikings 2 #:tanks 2 #:marines 18)
                        #:enemy-buildings t-bldgs
                        #:mineral-patches (mk-min-patches bx by 12920))))
  (check-test "T7c-control-protoss-2-vikings-vs-bio-still-trains-colossus"
              (trained? acts-7c 'colossus)
              (format "prio=~a acts=~a"
                      (hash-ref (live-bot-runtime-last-telemetry rt-7c) 'priority-log-line #f)
                      acts-7c))

  ;; T7d: Mass Vikings + Siege Tanks w/ Fleet Beacon + Stargate + Twilight Council (busy Robo, 4 bases):
  ;; trains Tempest cleanly AND builds TemplarArchive without Colossus/BO-reserve paralysis!
  (define rt-7d (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss))
  (define acts-7d
    (step-layer2-economy!
     rt-7d (mk-live-obs #:race 'Protoss #:enemy-race 'Terran #:frame 22000
                        #:minerals 520 #:gas 420 #:supply-used 120 #:supply-cap 160 #:army-supply 44
                        #:mineral-harvesters 44 #:vespene-harvesters 12
                        #:ally-units (mk-p-army #:colossi 0)
                        #:ally-buildings (cons (mk-u 12017 'nexus 62.5 62.5 #:hp 1000.0 #:shield 1000.0 #:order-count 1)
                                               (mk-p-bldgs #:robo-busy? #t #:with-sg? #t))
                        #:enemy-units (mk-t-enemies #:vikings 12 #:tanks 6 #:marines 18)
                        #:enemy-buildings t-bldgs
                        #:extra (hasheq 'researched-upgrades '(warp-gate-research charge blink))
                        #:mineral-patches (mk-min-patches bx by 12930))))
  (check-test "T7d-protoss-mass-vikings-trains-tempest-and-builds-templar-archive"
              (and (trained? acts-7d 'tempest) (built? acts-7d 'templar-archive))
              (format "tempest?=~a ta?=~a prio=~a acts=~a"
                      (trained? acts-7d 'tempest) (built? acts-7d 'templar-archive)
                      (hash-ref (live-bot-runtime-last-telemetry rt-7d) 'priority-log-line #f)
                      acts-7d))

  ;; T7e: Exact q1617 f=29568 bank (305M/189G) w/ Fleet Beacon + Stargate vs Siege Tanks + Vikings:
  ;; PMB-scheduled Tempest trains cleanly despite tight bank & BO reserve!
  (define rt-7e (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss))
  (define acts-7e
    (step-layer2-economy!
     rt-7e (mk-live-obs #:race 'Protoss #:enemy-race 'Terran #:frame 29568
                        #:minerals 305 #:gas 189 #:supply-used 120 #:supply-cap 160 #:army-supply 44
                        #:mineral-harvesters 44 #:vespene-harvesters 12
                        #:ally-units (mk-p-army #:colossi 0)
                        #:ally-buildings (mk-p-bldgs #:robo-busy? #t #:with-sg? #t)
                        #:enemy-units (mk-t-enemies #:vikings 12 #:tanks 8 #:marines 18)
                        #:enemy-buildings t-bldgs
                        #:mineral-patches (mk-min-patches bx by 12940))))
  (check-test "T7e-protoss-305m-189g-fleet-beacon-trains-scheduled-tempest"
              (trained? acts-7e 'tempest)
              (format "tempest?=~a prio=~a acts=~a"
                      (trained? acts-7e 'tempest)
                      (hash-ref (live-bot-runtime-last-telemetry rt-7e) 'priority-log-line #f)
                      acts-7e)))

;; ---------------------------------------------------------------------------
;; T8 (#3283/#3284): 3-Race Early Ling-Rush Defense Fixes (12PoolBot Flip)
;; ---------------------------------------------------------------------------
(let ()
  (define bx 32.5) (define by 32.5) (define nx 62.5) (define ny 32.5)
  (define e-lings-8
    (for/list ([i (in-range 8)])
      (mk-u (+ 13000 i) 'zergling 42.0 (+ 31.0 (* 0.4 i)) #:hp 35.0)))
  (define z-enemy-bldgs
    (list (mk-u 13090 'hatchery 136.0 136.0 #:hp 1500.0)
          (mk-u 13091 'spawning-pool 132.0 132.0 #:hp 1000.0)))

  ;; T8a: Terran 1-Factory Reactor attaches on lone Factory vs Ling flood (does NOT attach FactoryTechLab)
  (define rt-8a (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define acts-8a
    (step-layer2-economy!
     rt-8a (mk-live-obs #:race 'Terran #:enemy-race 'Zerg #:frame 4032
                        #:minerals 160 #:gas 100 #:supply-used 34 #:supply-cap 46 #:army-supply 10
                        #:mineral-harvesters 18 #:vespene-harvesters 6
                        #:ally-units (append (mk-workers 24 bx by 13100 'scv)
                                             (for/list ([i (in-range 8)])
                                               (mk-u (+ 13140 i) 'marine 38.0 (+ 31.0 (* 0.3 i)) #:hp 45.0)))
                        #:ally-buildings (list (mk-u 13160 'orbital-command bx by #:hp 1500.0 #:order-count 1)
                                               (mk-u 13161 'supply-depot 39.0 30.0 #:hp 400.0 #:under-attack #t)
                                               (mk-u 13162 'supply-depot 39.0 34.0 #:hp 400.0)
                                               (mk-u 13163 'barracks 36.0 32.0 #:hp 1000.0 #:order-count 1)
                                               (mk-u 13164 'factory 28.0 41.0 #:hp 1250.0)
                                               (mk-u 13165 'refinery 30.0 36.0 #:hp 500.0)
                                               (mk-u 13166 'refinery 35.0 29.0 #:hp 500.0))
                        #:enemy-units e-lings-8
                        #:enemy-buildings z-enemy-bldgs
                        #:mineral-patches (mk-min-patches bx by 13900))))
  (define built-fac-rx?
    (ormap (lambda (a) (and (pair? a) (eq? (car a) 'build) (eq? (second a) 'factory-reactor))) acts-8a))
  (define built-fac-tl?
    (ormap (lambda (a) (and (pair? a) (eq? (car a) 'build) (eq? (second a) 'factory-techlab))) acts-8a))
  (check-test "T8a-terran-1factory-attaches-factory-reactor-not-techlab-vs-ling-flood"
              (and built-fac-rx? (not built-fac-tl?))
              (format "fac-rx?=~a fac-tl?=~a prio=~a acts=~a"
                      built-fac-rx? built-fac-tl?
                      (hash-ref (live-bot-runtime-last-telemetry rt-8a) 'priority-log-line #f)
                      acts-8a))

  ;; T8b: Terran Bunker builds at 0 Marines when Barracks ready & Lings hit at 102s (f=2284)
  (define rt-8b (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define acts-8b
    (step-layer2-economy!
     rt-8b (mk-live-obs #:race 'Terran #:enemy-race 'Zerg #:frame 2284
                        #:minerals 140 #:gas 20 #:supply-used 18 #:supply-cap 31 #:army-supply 0
                        #:mineral-harvesters 15 #:vespene-harvesters 3
                        #:ally-units (mk-workers 18 bx by 13200 'scv)
                        #:ally-buildings (list (mk-u 13250 'command-center bx by #:hp 1500.0 #:order-count 1)
                                               (mk-u 13251 'supply-depot 39.0 30.0 #:hp 400.0)
                                               (mk-u 13254 'supply-depot 39.0 34.0 #:hp 400.0)
                                               (mk-u 13252 'barracks 36.0 32.0 #:hp 1000.0 #:order-count 1 #:under-attack #t)
                                               (mk-u 13253 'refinery 30.0 36.0 #:hp 500.0))
                        #:enemy-units (take e-lings-8 6)
                        #:enemy-buildings z-enemy-bldgs
                        #:mineral-patches (mk-min-patches bx by 13910))))
  (define built-bunker-8b?
    (ormap (lambda (a) (and (pair? a) (eq? (car a) 'build) (eq? (second a) 'bunker))) acts-8b))
  (check-test "T8b-terran-builds-bunker-at-0-marines-under-102s-ling-rush"
              built-bunker-8b?
              (format "bunker?=~a prio=~a acts=~a"
                      built-bunker-8b?
                      (hash-ref (live-bot-runtime-last-telemetry rt-8b) 'priority-log-line #f)
                      acts-8b))

  ;; T8c: Protoss Emergency Wall-Off does NOT double-fire Pylons while Pylon in-progress or 0 Zealots (<200M)
  (define rt-8c (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss))
  (define acts-8c
    (step-layer2-economy!
     rt-8c (mk-live-obs #:race 'Protoss #:enemy-race 'Zerg #:frame 2657
                        #:minerals 130 #:gas 0 #:supply-used 19 #:supply-cap 31 #:army-supply 0
                        #:mineral-harvesters 19 #:vespene-harvesters 0
                        #:ally-units (mk-workers 19 bx by 13300 'probe)
                        #:ally-buildings (list (mk-u 13350 'nexus bx by #:hp 1000.0 #:shield 1000.0 #:order-count 1)
                                               (mk-u 13351 'pylon 36.0 34.0 #:hp 200.0 #:shield 200.0)
                                               (mk-u 13352 'pylon 37.0 36.0 #:hp 200.0 #:shield 200.0)
                                               (mk-u 13353 'pylon 40.0 33.0 #:hp 100.0 #:shield 100.0 #:build-progress 0.4)
                                               (mk-u 13354 'gateway 41.0 31.0 #:hp 500.0 #:shield 500.0)
                                               (mk-u 13355 'cybernetics-core 41.0 35.0 #:hp 550.0 #:shield 550.0))
                        #:enemy-units e-lings-8
                        #:enemy-buildings z-enemy-bldgs
                        #:extra (hasheq 'door-pos (cons 42.0 33.0))
                        #:mineral-patches (mk-min-patches bx by 13920))))
  (define built-pylon-8c?
    (ormap (lambda (a) (and (pair? a) (eq? (car a) 'build) (eq? (second a) 'pylon))) acts-8c))
  (check-test "T8c-protoss-emergency-walloff-never-double-fires-pylon-over-zealot"
              (not built-pylon-8c?)
              (format "pylon?=~a prio=~a acts=~a"
                      built-pylon-8c?
                      (hash-ref (live-bot-runtime-last-telemetry rt-8c) 'priority-log-line #f)
                      acts-8c))

  ;; T8d: Protoss never drops duplicate Pylon #2 at 35s while Pylon #1 is warping in & 0 Gateways
  (define rt-8d (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss))
  (define acts-8d
    (step-layer2-economy!
     rt-8d (mk-live-obs #:race 'Protoss #:enemy-race 'Zerg #:frame 760
                        #:minerals 130 #:gas 0 #:supply-used 15 #:supply-cap 15 #:army-supply 0
                        #:mineral-harvesters 15 #:vespene-harvesters 0
                        #:ally-units (mk-workers 15 bx by 13400 'probe)
                        #:ally-buildings (list (mk-u 13450 'nexus bx by #:hp 1000.0 #:shield 1000.0)
                                               (mk-u 13451 'pylon 37.0 33.0 #:hp 180.0 #:shield 180.0 #:build-progress 0.85))
                        #:enemy-units '()
                        #:enemy-buildings z-enemy-bldgs
                        #:mineral-patches (mk-min-patches bx by 13930))))
  (define built-pylon-8d?
    (ormap (lambda (a) (and (pair? a) (eq? (car a) 'build) (eq? (second a) 'pylon))) acts-8d))
  (check-test "T8d-protoss-no-dup-pylon2-while-pylon1-in-progress-and-0-gateways"
              (not built-pylon-8d?)
              (format "pylon?=~a prio=~a acts=~a"
                      built-pylon-8d?
                      (hash-ref (live-bot-runtime-last-telemetry rt-8d) 'priority-log-line #f)
                      acts-8d))

  ;; T8e: Zerg queen1-crisis-bypass trains Queen #1 at 200M under early Ling attack (breaking Queen/Spine deadlock)
  (define rt-8e (make-live-bot-runtime #:bot-name 'Mothman-Z #:race 'Zerg))
  (define acts-8e
    (step-layer2-economy!
     rt-8e (mk-live-obs #:race 'Zerg #:enemy-race 'Zerg #:frame 2400
                        #:minerals 200 #:gas 0 #:supply-used 16 #:supply-cap 22 #:army-supply 4
                        #:mineral-harvesters 14 #:vespene-harvesters 0
                        #:ally-units (append (mk-workers 14 bx by 13500 'drone)
                                             (for/list ([i (in-range 4)])
                                               (mk-u (+ 13530 i) 'zergling 36.0 (+ 31.0 (* 0.4 i)) #:hp 35.0)))
                        #:ally-buildings (list (mk-u 13550 'hatchery bx by #:hp 1500.0 #:under-attack #t)
                                               (mk-u 13551 'spawning-pool 35.0 36.0 #:hp 1000.0)
                                               (mk-u 13552 'spine-crawler 37.0 33.0 #:hp 300.0))
                        #:enemy-units (for/list ([i (in-range 6)])
                                        (mk-u (+ 13570 i) 'zergling 35.0 (+ 31.0 (* 0.4 i)) #:hp 35.0))
                        #:enemy-buildings z-enemy-bldgs
                        #:mineral-patches (mk-min-patches bx by 13940))))
  (define trained-queen-8e?
    (ormap (lambda (a) (and (pair? a) (eq? (car a) 'train) (eq? (second a) 'queen))) acts-8e))
  (check-test "T8e-zerg-queen1-crisis-bypass-trains-queen1-under-12pool-attack-at-200m"
              trained-queen-8e?
              (format "queen?=~a prio=~a acts=~a"
                      trained-queen-8e?
                      (hash-ref (live-bot-runtime-last-telemetry rt-8e) 'priority-log-line #f)
                      acts-8e)))

;; ---------------------------------------------------------------------------
;; T9 (#3306/#3307): blk-b06 Blink Stalker Siege-Flank Exclusion + trn-n05 Safe Raid Detour
;; ---------------------------------------------------------------------------
(let ()
  ;; T9a: 14 Blink Stalkers already <= 9.5t of 3 sieged Tanks + 12 Marines must NOT be swept
  ;; into 3-wing attack-pos by siege-flank-wings and must focus-fire siege-tank-sieged!
  (define rt-9a (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss))
  (define stalks-14
    (for/list ([i (in-range 14)])
      (hash-set (mk-u (+ 14000 i) 'stalker (+ 68.0 (* 0.4 (modulo i 4))) (+ 58.0 (* 0.5 (quotient i 4)))
                      #:hp 80.0 #:shield 80.0)
                'weapon-cooldown 0.0)))
  (define tanks-3
    (for/list ([i (in-range 3)])
      (mk-u (+ 14100 i) 'siege-tank-sieged 72.0 (+ 58.5 (* 1.5 i)) #:hp 175.0)))
  (define mars-12
    (for/list ([i (in-range 12)])
      (mk-u (+ 14200 i) 'marine 70.5 (+ 57.5 (* 0.4 i)) #:hp 45.0)))
  (define-values (acts-9a-dive _m9a0 _p9a0)
    (step-layer3-and-4-tactics!
     rt-9a
     (mk-live-obs #:race 'Protoss #:enemy-race 'Terran #:frame 260
                  #:minerals 0 #:gas 0 #:supply-used 28 #:supply-cap 40 #:army-supply 28
                  #:mineral-harvesters 0 #:vespene-harvesters 0
                  #:ally-units stalks-14
                  #:ally-buildings '()
                  #:enemy-units (append tanks-3 mars-12)
                  #:enemy-buildings '()
                  #:extra (hasheq 'researched-upgrades '(blink) 'no-macro #t 'skip-build-order #t
                                  'enemy-x 72.0 'enemy-y 60.0))
     1.0))
  ;; Step 2 (post-blink frame 264, Blink on cooldown): siege-flank-wings must NOT sweep
  ;; the 14 Stalkers into 3-wing attack-pos and must focus-fire siege-tank-sieged!
  (define stalks-14-post
    (for/list ([i (in-range 14)])
      (hash-set* (mk-u (+ 14000 i) 'stalker (+ 70.0 (* 0.3 (modulo i 4))) (+ 58.0 (* 0.4 (quotient i 4)))
                       #:hp 80.0 #:shield 80.0)
                 'weapon-cooldown 0.0 'blink-cooldown 120)))
  (define-values (acts-9a _m9a _p9a)
    (step-layer3-and-4-tactics!
     rt-9a
     (mk-live-obs #:race 'Protoss #:enemy-race 'Terran #:frame 264
                  #:minerals 0 #:gas 0 #:supply-used 28 #:supply-cap 40 #:army-supply 28
                  #:mineral-harvesters 0 #:vespene-harvesters 0
                  #:ally-units stalks-14-post
                  #:ally-buildings '()
                  #:enemy-units (append tanks-3 mars-12)
                  #:enemy-buildings '()
                  #:extra (hasheq 'researched-upgrades '(blink) 'no-macro #t 'skip-build-order #t
                                  'enemy-x 72.0 'enemy-y 60.0))
     1.0))
  (define tank-ids '(14100 14101 14102))
  (define wing-attack-pos?
    (ormap (lambda (a)
             (and (pair? a) (eq? (car a) 'attack-pos) (list? (second a))
                  (ormap (lambda (id) (and (exact-integer? id) (>= id 14000) (< id 14014))) (second a))))
           acts-9a))
  (define focus-tank-cnt
    (count (lambda (a)
             (and (pair? a) (eq? (car a) 'attack-unit)
                  (let ([tgt (last a)]) (and (exact-integer? tgt) (memv tgt tank-ids)))))
           acts-9a))
  (check-test "T9a-blk-b06-blink-stalkers-in-9.5t-never-swept-by-siege-flank-wings"
              (and (pair? acts-9a-dive) (not wing-attack-pos?) (> focus-tank-cnt 0))
              (format "wing-attack-pos?=~a focus-tank-cnt=~a acts=~a" wing-attack-pos? focus-tank-cnt acts-9a))

  ;; T9b: Solo Warp Prism carrying 2 Archons approaching Zerg mineral line (Drones in Fog)
  ;; with front Queens/Roaches/Lings + Spore Crawler MUST NOT drop onto the front army
  ;; and MUST route a safe detour waypoint outside the 7.5t Spore ring!
  (define rt-9b (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss))
  (define prism-loaded
    (hash-set* (mk-u 14500 'warp-prism 80.0 60.0 #:hp 80.0 #:shield 100.0 #:flying #t)
               'cargo-space-taken 8 'cargo-space-max 8
               'passengers (list (hash 'id 14501 'type 'archon 'hp 10.0 'max-hp 10.0 'shield 350.0 'max-shield 350.0)
                                 (hash 'id 14502 'type 'archon 'hp 10.0 'max-hp 10.0 'shield 350.0 'max-shield 350.0))))
  (define front-zerg
    (append (list (mk-u 14600 'queen 88.0 60.0 #:hp 175.0)
                  (mk-u 14601 'queen 88.5 61.5 #:hp 175.0))
            (for/list ([i (in-range 6)]) (mk-u (+ 14610 i) 'roach 87.0 (+ 58.0 (* 0.7 i)) #:hp 145.0))
            (for/list ([i (in-range 8)]) (mk-u (+ 14620 i) 'zergling 86.0 (+ 58.0 (* 0.5 i)) #:hp 35.0))))
  (define zerg-bldgs-spore
    (list (mk-u 14700 'hatchery 100.0 60.0 #:hp 1500.0)
          (mk-u 14701 'spore-crawler 93.0 60.0 #:hp 400.0)))
  (define-values (acts-9b _m9b _p9b)
    (step-layer3-and-4-tactics!
     rt-9b
     (mk-live-obs #:race 'Protoss #:enemy-race 'Zerg #:frame 260
                  #:minerals 0 #:gas 0 #:supply-used 10 #:supply-cap 20 #:army-supply 10
                  #:mineral-harvesters 0 #:vespene-harvesters 0
                  #:ally-units (list prism-loaded)
                  #:ally-buildings '()
                  #:enemy-units front-zerg
                  #:enemy-buildings zerg-bldgs-spore
                  #:extra (hasheq 'no-macro #t 'skip-build-order #t
                                  'enemy-x 104.0 'enemy-y 60.0))
     1.0))
  (define unloaded-on-front?
    (ormap (lambda (a) (and (pair? a) (eq? (car a) 'unload-all-at) (eqv? (second a) 14500))) acts-9b))
  (define move-act-9b
    (findf (lambda (a) (and (pair? a) (eq? (car a) 'move) (eqv? (second a) 14500))) acts-9b))
  (define safe-detour?
    (and move-act-9b
         (let* ([mx (exact->inexact (third move-act-9b))]
                [my (exact->inexact (fourth move-act-9b))]
                [d-spore (sqrt (+ (expt (- mx 93.0) 2) (expt (- my 60.0) 2)))])
           (>= d-spore 7.4))))
  (check-test "T9b-trn-n05-solo-archon-prism-detours-around-spore-and-front-queens"
              (and (not unloaded-on-front?) safe-detour?)
              (format "unloaded?=~a move=~a acts=~a" unloaded-on-front? move-act-9b acts-9b)))

(printf "=== Loop 93 Runtime Summary: ~a/~a passed, ~a failed ===\n"
        pass-count (+ pass-count fail-count) fail-count)
(when (> fail-count 0) (exit 1))
