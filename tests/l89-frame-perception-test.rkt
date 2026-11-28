#lang racket/base

;; =============================================================================
;; `tests/l89-frame-perception-test.rkt`
;; Unit, Exact-Equivalence, Typed-Bridge & 200-Supply Performance Tests for
;; Layer 1 Unified Frame Perception (`lib/perception/frame-perception.rkt` &
;; `lib/perception/frame-perception-typed.rkt`).
;; =============================================================================

(require racket/list
         racket/math
         racket/set
         "../lib/perception/frame-perception.rkt"
         (only-in "../lib/plan/creep-and-changeling.rkt"
                  make-creep-spread-tracker
                  plan-dropperlord-queen-creep-expedition))

;; Typed Racket consumer verification submodule (zero-chaperone opaque bridge)
(module typed-bridge-check typed/racket/base
  (require "../lib/perception/frame-perception-typed.rkt")
  (provide run-typed-bridge-checks)

  (: run-typed-bridge-checks (-> Boolean))
  (define (run-typed-bridge-checks)
    (define a-units : (Listof Any)
      (list (hasheq 'tag 101 'type 'siege-tank-sieged 'x 50.0 'y 50.0 'hp 175.0 'max-hp 175.0)
            (hasheq 'tag 102 'type 'marine 'x 60.0 'y 50.5 'hp 45.0 'max-hp 45.0)
            (hasheq 'tag 103 'type 'scv 'x 30.0 'y 30.0 'hp 45.0 'max-hp 45.0)
            (hasheq 'tag 104 'type 'scv 'x 31.0 'y 30.0 'hp 45.0 'max-hp 45.0)
            (hasheq 'tag 105 'type 'scv 'x 32.0 'y 30.0 'hp 45.0 'max-hp 45.0)))
    (define a-bldgs : (Listof Any)
      (list (hasheq 'tag 201 'type 'command-center 'x 32.0 'y 32.0 'hp 1500.0 'max-hp 1500.0)))
    (define e-units : (Listof Any)
      (list (hasheq 'tag 301 'type 'zergling 'x 60.0 'y 50.0 'hp 35.0 'max-hp 35.0)
            (hasheq 'tag 302 'type 'roach 'x 66.0 'y 50.0 'hp 145.0 'max-hp 145.0)
            (hasheq 'tag 303 'type 'roach 'x 66.8 'y 50.4 'hp 145.0 'max-hp 145.0)))
    (define e-bldgs : (Listof Any)
      (list (hasheq 'tag 401 'type 'hatchery 'x 130.0 'y 130.0 'hp 1500.0 'max-hp 1500.0)))
    (define fp : FramePerception
      (build-frame-perception 500 a-units a-bldgs e-units e-bldgs
                              #:minerals 350 #:vespene 150
                              #:supply-used 10.0 #:supply-cap 23.0
                              #:race 'Terran))
    (define eg : SpatialGrid (frame-perception-enemy-ground-grid fp))
    (define near : (Option FpEntry) (fp-grid-nearest eg 66.1 50.0 3.0))
    (define-values (cx cy csc ctag)
      (fp-best-enemy-cluster-values fp 58.0 50.0 12.0 2.0 #:ground-only? #t #:mode 'value))
    (define ts : ThreatSummary (fp-threat-summary fp))
    (define-values (camp-b? camp-e camp-a) (fp-pad-contest-metrics fp 60.0 50.0 11.5 14.0))
    (and (frame-perception? fp)
         (spatial-grid? eg)
         (threat-summary? ts)
         (= (frame-perception-frame fp) 500)
         (eq? (frame-perception-race fp) 'Terran)
         (= (fp-ally-count fp 'marine) 1)
         (= (fp-ally-count fp 'scv) 3)
         (= (fp-enemy-count fp 'roach) 2)
         (fp-has-home-economy-base? fp)
         (fp-enemy-near-th-38? fp)
         (not (fp-enemy-near-th-14? fp))
         (null? (fp-dying-in-progress-bldgs fp))
         (not (threat-summary-cloak? ts))
         (= (threat-summary-air-combat-cnt ts) 0)
         (fp-enemy-hostile-near? fp 60.0 50.0 12.0)
         (fp-enemy-weapon-attacker-within? fp 60.0 50.0 8.5)
         (= (fp-combat-supply-within fp 60.0 50.0 10.0 #t) 4.5) ;; 1 ling (0.5) + 2 roaches (4.0)
         (= (fp-combat-supply-within fp 60.0 50.0 12.0 #f) 4.0) ;; 1 marine (1.0) + 1 tank (3.0)
         (fp-active-enemy-combat-within? fp 60.0 50.0 10.0)
         (fp-pad-contested? fp 60.0 50.0 11.5)
         (not camp-b?)
         (= camp-e 3)
         (= camp-a 2)
         ;; 301 is a Zergling (0.5 sup) next to ally Marine (1.0 sup) -> unsafe splash (#f)
         (not (fp-enemy-splash-safe? fp 301 #:exclude-ally-tag 101))
         ;; 302 is a Roach with 0 nearby allies -> safe splash (#t)
         (fp-enemy-splash-safe? fp 302 #:exclude-ally-tag 101)
         (= (fp-grid-count eg) 3)
         (= (fp-grid-count-within eg 66.0 50.0 2.0) 2)
         (if near (= (fp-entry-tag near) 302) #f)
         (= (fp-grid-cluster-score eg 66.0 50.0 2.0 #:mode 'value) 200.0)
         (> ctag 0)
         (= csc 200.0)
         (> cx 65.0)
         (> cy 49.0))))

(require 'typed-bridge-check)

(define pass-count 0)
(define fail-count 0)

(define (check! pred msg)
  (if pred
      (set! pass-count (+ pass-count 1))
      (begin
        (set! fail-count (+ fail-count 1))
        (eprintf "FAIL: ~a\n" msg))))

(define (dist2 x1 y1 x2 y2)
  (define dx (- x1 x2))
  (define dy (- y1 y2))
  (+ (* dx dx) (* dy dy)))

;; -----------------------------------------------------------------------------
;; 1. Single-Pass Partitions, Exact Counts (Completed/In-Prog/Total) & Tag Maps
;; -----------------------------------------------------------------------------
(let ()
  (define ally-units
    (list
     ;; Completed combat (ground + air), raw unit-type-id, alias, spellcaster, detector, transport, queen
     (hasheq 'tag 1001 'type 'marine 'x 40.0 'y 40.0 'hp 45.0 'max-hp 45.0)
     (hasheq 'tag 1002 'unit-type-id 48 'x 41.0 'y 40.0 'hp 45.0 'max-hp 45.0) ;; raw ID 48 = marine
     (hasheq 'tag 1003 'type 'marine 'x 42.0 'y 40.0 'hp 45.0 'max-hp 45.0 'build-progress 0.5) ;; in-progress
     (hasheq 'tag 1004 'type 'marine 'x 42.5 'y 40.0 'hp 0.0 'max-hp 45.0) ;; dead -> ignored
     (hasheq 'tag 1005 'type 'medivac 'x 43.0 'y 40.0 'hp 150.0 'max-hp 150.0 'flying? #t)
     (hasheq 'tag 1006 'type 'raven 'x 44.0 'y 40.0 'hp 140.0 'max-hp 140.0 'flying? #t)
     (hasheq 'tag 1007 'type 'queen 'x 36.0 'y 36.0 'hp 90.0 'max-hp 175.0) ;; deficit=85 >= 75 -> transfuse!
     (hasheq 'tag 1008 'type 'lurker-mp 'x 45.0 'y 40.0 'hp 110.0 'max-hp 200.0) ;; <60% -> transfuse, alias -> 'lurker
     (hasheq 'tag 1009 'type 'scv 'x 31.0 'y 31.0 'hp 10.0 'max-hp 45.0) ;; worker: never in transfuse/combat
     (hasheq 'tag 1010 'type 'scv 'x 31.5 'y 31.0 'hp 45.0 'max-hp 45.0)
     (hasheq 'tag 1011 'type 'scv 'x 32.0 'y 31.0 'hp 45.0 'max-hp 45.0)))
  (define ally-bldgs
    (list
     (hasheq 'tag 2001 'type 'command-center 'x 32.0 'y 32.0 'hp 1500.0 'max-hp 1500.0 'build-progress 1.0)
     (hasheq 'tag 2002 'type 'hatchery 'x 55.0 'y 32.0 'hp 800.0 'max-hp 1500.0 'build-progress 1.0) ;; <65% -> transfuse!
     (hasheq 'tag 2003 'type 'command-center 'x 75.0 'y 32.0 'hp 750.0 'max-hp 1500.0 'build-progress 0.4) ;; in-prog TH
     (hasheq 'tag 2004 'type 'refinery 'x 28.0 'y 32.0 'hp 500.0 'max-hp 500.0)
     (hasheq 'tag 2005 'type 'barracks 'x 38.0 'y 32.0 'hp 1000.0 'max-hp 1000.0)
     (hasheq 'tag 2006 'type 'engineering-bay 'x 39.0 'y 36.0 'hp 850.0 'max-hp 850.0)
     (hasheq 'tag 2007 'type 'missile-turret 'x 34.0 'y 38.0 'hp 250.0 'max-hp 250.0)))
  (define enemy-units
    (list
     (hasheq 'tag 3001 'type 'stalker 'x 110.0 'y 110.0 'hp 80.0 'shield 80.0)
     (hasheq 'tag 3002 'type 'phoenix 'x 112.0 'y 110.0 'hp 120.0 'shield 60.0 'flying? #t)
     (hasheq 'tag 3003 'type 'probe 'x 130.0 'y 130.0 'hp 20.0 'shield 20.0)
     (hasheq 'tag 3004 'type 'observer 'x 115.0 'y 110.0 'hp 40.0 'shield 20.0 'flying? #t)
     (hasheq 'tag 3005 'type 'ghost 'x 116.0 'y 110.0 'hp 100.0 'cloak 4) ;; CloakState=4 recognized!
     (hasheq 'tag 3006 'type 'lurker-mp-burrowed 'x 117.0 'y 110.0 'hp 200.0)))
  (define enemy-bldgs
    (list
     (hasheq 'tag 4001 'type 'nexus 'x 132.0 'y 132.0 'hp 1000.0 'shield 1000.0)
     (hasheq 'tag 4002 'type 'photon-cannon 'x 129.0 'y 130.0 'hp 150.0 'shield 150.0)))

  (define fp
    (build-frame-perception 300 ally-units ally-bldgs enemy-units enemy-bldgs
                            #:minerals 420 #:vespene 180
                            #:supply-used 22.0 #:supply-cap 46.0
                            #:race 'Terran))

  (check! (and (= (fp-ally-count fp 'marine) 2)
               (= (fp-ally-in-prog-count fp 'marine) 1)
               (= (fp-ally-total-count fp 'marine) 3)
               (= (fp-ally-count fp 'lurker) 1)
               (= (fp-ally-count fp 'lurker-mp) 1) ;; alias resolution in accessor!
               (= (fp-ally-count fp 'command-center) 1)
               (= (fp-ally-in-prog-count fp 'command-center) 1)
               (= (fp-ally-total-count fp 'command-center) 2)
               (= (fp-enemy-count fp 'stalker) 1)
               (= (fp-enemy-count fp 'lurker-burrowed) 1))
          "1a. Exact completed/in-progress/total ally & enemy counts with alias & dead filtering")

  (check! (and (= (length (frame-perception-ally-combat-units fp)) 6) ;; 2 marines + medivac + raven + queen + lurker
               (= (length (frame-perception-ally-ground-combat fp)) 4)
               (= (length (frame-perception-ally-air-combat fp)) 2)
               (= (length (frame-perception-ally-workers fp)) 3)
               (= (length (frame-perception-ally-queens fp)) 1)
               (= (length (frame-perception-ally-spellcasters fp)) 4) ;; medivac + raven + queen + lurker
               (= (length (frame-perception-ally-detectors fp)) 2) ;; raven + missile-turret
               (= (length (frame-perception-ally-transports fp)) 1)
               (= (length (frame-perception-ally-injured-transfuse fp)) 3) ;; queen + lurker + damaged hatchery
               (= (length (frame-perception-ally-ths fp)) 3)
               (= (length (frame-perception-ally-completed-ths fp)) 2)
               (= (length (frame-perception-ally-gas-bldgs fp)) 1)
               (= (length (frame-perception-ally-prod-bldgs fp)) 2) ;; barracks + hatchery
               (= (length (frame-perception-ally-tech-bldgs fp)) 1)
               (= (length (frame-perception-ally-static-def fp)) 1))
          (format "1b. Ally unit & building partitions mismatch: combat=~a g=~a a=~a w=~a q=~a sp=~a det=~a tr=~a inj=~a"
                  (length (frame-perception-ally-combat-units fp))
                  (length (frame-perception-ally-ground-combat fp))
                  (length (frame-perception-ally-air-combat fp))
                  (length (frame-perception-ally-workers fp))
                  (length (frame-perception-ally-queens fp))
                  (length (frame-perception-ally-spellcasters fp))
                  (length (frame-perception-ally-detectors fp))
                  (length (frame-perception-ally-transports fp))
                  (length (frame-perception-ally-injured-transfuse fp))))

  (check! (and (= (length (frame-perception-enemy-combat-units fp)) 4) ;; stalker + phoenix + ghost + lurker-burrowed
               (= (length (frame-perception-enemy-ground-combat fp)) 3)
               (= (length (frame-perception-enemy-air-combat fp)) 1)
               (= (length (frame-perception-enemy-workers fp)) 1)
               (= (length (frame-perception-enemy-detectors fp)) 2) ;; observer + photon-cannon
               (= (length (frame-perception-enemy-cloaked-or-burrowed fp)) 3) ;; observer + cloak=4 ghost + lurker-burrowed
               (= (length (frame-perception-enemy-ths fp)) 1)
               (hash? (fp-ally-unit-by-tag fp 1007))
               (not (fp-ally-unit-by-tag fp 1004)) ;; dead unit absent
               (hash? (fp-enemy-unit-by-tag fp 4001)))
          "1c. Enemy partitions, CloakState=4 detection & O(1) tag lookups")

  ;; Cache signature stability & invalidation
  (define fp-same
    (build-frame-perception 304 ally-units ally-bldgs enemy-units enemy-bldgs
                            #:minerals 424 #:vespene 180
                            #:supply-used 22.0 #:supply-cap 46.0
                            #:race 'Terran))
  (define fp-diff-min
    (build-frame-perception 304 ally-units ally-bldgs enemy-units enemy-bldgs
                            #:minerals 450 #:vespene 180
                            #:supply-used 22.0 #:supply-cap 46.0
                            #:race 'Terran))
  (check! (and (= (fp-ally-army-supply fp) 11.0) ;; 2*1 + 2 + 2 + 2 + 3
               (= (fp-ally-army-val fp) 1050.0)  ;; 100 + 200 + 300 + 150 + 300
               (= (fp-enemy-visible-army-val fp) 1000.0) ;; 175 + 250 + 275 + 300
               (equal? (frame-perception-cache-signature fp)
                       (frame-perception-cache-signature fp-same))
               (not (equal? (frame-perception-cache-signature fp)
                            (frame-perception-cache-signature fp-diff-min))))
          "1d. Army supply/value aggregates and cache-signature invalidation"))

;; -----------------------------------------------------------------------------
;; 2. 4.0t Spatial Grid Queries vs Brute-Force Reference (Boundary & Negative Coords)
;; -----------------------------------------------------------------------------
(let ()
  (define e-units
    (list
     (hasheq 'tag 5001 'type 'marine 'x -4.0 'y -0.01 'hp 45.0)
     (hasheq 'tag 5002 'type 'marauder 'x 0.0 'y 0.0 'hp 125.0)
     (hasheq 'tag 5003 'type 'marine 'x 3.999 'y 4.0 'hp 45.0)
     (hasheq 'tag 5004 'type 'stalker 'x 4.0 'y 4.0 'hp 80.0 'shield 80.0)
     (hasheq 'tag 5005 'type 'immortal 'x 4.001 'y 4.001 'hp 200.0 'shield 100.0)
     (hasheq 'tag 5006 'type 'zergling 'x 7.99 'y 8.01 'hp 35.0)
     (hasheq 'tag 5007 'type 'mutalisk 'x 4.0 'y 4.0 'hp 120.0 'flying? #t)
     (hasheq 'tag 5008 'type 'colossus 'x 196.0 'y 192.0 'hp 200.0 'shield 150.0)))
  (define e-bldgs
    (list
     (hasheq 'tag 5101 'type 'photon-cannon 'x 4.0 'y 3.5 'hp 150.0 'shield 150.0)))
  (define fp (build-frame-perception 100 '() '() e-units e-bldgs))
  (define g-all (frame-perception-enemy-all-grid fp))
  (define g-gnd (frame-perception-enemy-ground-grid fp))

  ;; Brute-force helper over raw entries vector
  (define (bf-within grid x y r inc-bldgs?)
    (define r2 (* r r))
    (for/list ([e (in-vector (spatial-grid-entries grid))]
               #:when (and (or inc-bldgs? (not (fp-entry-bldg? e)))
                           (<= (dist2 (fp-entry-x e) (fp-entry-y e) x y) r2)))
      e))

  (define test-queries
    (list (list 0.0 0.0 0.5 #t)
          (list 0.0 0.0 4.01 #t)
          (list -2.0 0.0 2.5 #t)
          (list 4.0 4.0 0.01 #f)
          (list 4.0 4.0 0.6 #t)
          (list 4.0 4.0 0.6 #f)
          (list 4.0 4.0 6.0 #t)
          (list 4.0 4.0 6.0 #f)
          (list 4.0 4.0 300.0 #t) ;; triggers flat vector fallback
          (list 195.5 192.0 2.0 #f)))

  (define all-eq?
    (for/and ([q (in-list test-queries)])
      (define qx (first q))
      (define qy (second q))
      (define qr (third q))
      (define ib (fourth q))
      (for/and ([grid (in-list (list g-all g-gnd))])
        (define bf (bf-within grid qx qy qr ib))
        (define got (fp-grid-query-radius grid qx qy qr #:include-bldgs? ib))
        (define bf-tags (list->set (map fp-entry-tag bf)))
        (define got-tags (list->set (map fp-entry-tag got)))
        (define cnt-ok? (= (fp-grid-count-within grid qx qy qr #:include-bldgs? ib) (length bf)))
        (define val-bf (for/sum ([e (in-list bf)]) (fp-entry-val e)))
        (define sup-bf (for/sum ([e (in-list bf)]) (fp-entry-sup e)))
        (define val-ok? (< (abs (- (fp-grid-cluster-score grid qx qy qr #:mode 'value #:include-bldgs? ib) val-bf)) 1e-6))
        (define sup-ok? (< (abs (- (fp-grid-cluster-score grid qx qy qr #:mode 'supply #:include-bldgs? ib) sup-bf)) 1e-6))
        (define near-got (fp-grid-nearest grid qx qy qr #:include-bldgs? ib))
        (define near-ok?
          (if (null? bf)
              (not near-got)
              (let ([min-d2 (apply min (map (lambda (e) (dist2 (fp-entry-x e) (fp-entry-y e) qx qy)) bf))])
                (and near-got
                     (<= (abs (- (dist2 (fp-entry-x near-got) (fp-entry-y near-got) qx qy) min-d2)) 1e-9)))))
        (and (equal? bf-tags got-tags) cnt-ok? val-ok? sup-ok? near-ok?))))

  (define best-cl (fp-best-enemy-cluster fp 4.0 4.0 10.0 1.5 #:ground-only? #t #:mode 'value))
  (check! (and all-eq?
               (vector? best-cl)
               (= (vector-ref best-cl 2) 600.0)) ;; marine(50) + stalker(175) + immortal(375) = 600.0 (excludes flying mutalisk & cannon)
          (format "2. 4.0t spatial grid exact brute-force equivalence failed: all-eq=~a best-cl=~s" all-eq? best-cl)))

;; -----------------------------------------------------------------------------
;; 3. Per-Frame Memoized Splash Safety (`fp-enemy-splash-safe?`)
;; -----------------------------------------------------------------------------
(let ()
  (define a-units
    (list
     (hasheq 'tag 6001 'type 'siege-tank-sieged 'x 50.0 'y 50.0 'hp 175.0)
     (hasheq 'tag 6002 'type 'marauder 'x 60.0 'y 50.5 'hp 125.0) ;; 2.0 sup near enemy 6101
     (hasheq 'tag 6003 'type 'marine 'x 60.5 'y 50.0 'hp 45.0)    ;; +1.0 = 3.0 sup near 6101
     (hasheq 'tag 6004 'type 'marine 'x 68.0 'y 50.5 'hp 45.0)    ;; 1.0 sup near enemy 6102 (2.0 sup)
     (hasheq 'tag 6005 'type 'medivac 'x 75.0 'y 50.0 'hp 150.0 'flying? #t))) ;; flying -> never splashed
  (define e-units
    (list
     (hasheq 'tag 6101 'type 'zergling 'x 60.0 'y 50.0 'hp 35.0) ;; 0.5 sup vs 3.0 ally -> UNSAFE (#f)
     (hasheq 'tag 6102 'type 'marauder 'x 68.0 'y 50.0 'hp 125.0) ;; 2.0 sup vs 1.0 ally -> SAFE (#t)
     (hasheq 'tag 6103 'type 'roach 'x 75.0 'y 50.0 'hp 145.0))) ;; only flying Medivac nearby -> SAFE (#t)
  (define fp (build-frame-perception 200 a-units '() e-units '()))
  (define s1 (fp-enemy-splash-safe? fp 6101 #:exclude-ally-tag 6001))
  (define s2 (fp-enemy-splash-safe? fp 6102 #:exclude-ally-tag 6001))
  (define s3 (fp-enemy-splash-safe? fp 6103 #:exclude-ally-tag 6001))
  (define cache-n1 (hash-count (frame-perception-splash-safe-cache fp)))
  ;; Repeat 20 queries across different Tanks outside 1.75t -> hits shared memo cache!
  (for ([t (in-range 20)])
    (fp-enemy-splash-safe? fp 6101 #:exclude-ally-tag (+ 6900 t))
    (fp-enemy-splash-safe? fp 6102 #:exclude-ally-tag (+ 6900 t)))
  (define cache-n2 (hash-count (frame-perception-splash-safe-cache fp)))
  ;; Excluding an ally that IS inside splash (6002 Marauder, 2.0 sup) still leaves 6003 (1.0 > 0.5) -> #f,
  ;; while excluding 6004 (1.0 sup) around 6102 stays #t; point check matches!
  (define s-excl-in (fp-enemy-splash-safe? fp 6101 #:exclude-ally-tag 6002))
  (define s-at-unsafe (fp-enemy-splash-safe-at? fp 60.0 50.0))
  (check! (and (not s1) s2 s3
               (= cache-n1 3)
               (= cache-n2 3)
               (not s-excl-in)
               (not s-at-unsafe))
          (format "3. Memoized splash safety failed: s1=~a s2=~a s3=~a c1=~a c2=~a" s1 s2 s3 cache-n1 cache-n2)))

;; -----------------------------------------------------------------------------
;; 4. Canonical Home-Perimeter Threat Signals, Arena vs Macro Base & Softest Base
;; -----------------------------------------------------------------------------
(let ()
  ;; 4a: 0-TH Arena
  (define fp-0th (build-frame-perception 100 '() '() (list (hasheq 'tag 7001 'type 'marine 'x 50.0 'y 50.0 'hp 45.0)) '()))
  ;; 4b: 1-Anchor-TH Arena (1 CC, 0 workers, 0 other bldgs) -> NOT a live economy base!
  (define cc1 (hasheq 'tag 7101 'type 'command-center 'x 32.0 'y 32.0 'hp 1500.0))
  (define fp-anchor (build-frame-perception 100 '() (list cc1) '() '()))
  ;; 4c: skip-build-order? #t overrides even multi-base + workers
  (define scvs-4 (for/list ([i (in-range 4)]) (hasheq 'tag (+ 7110 i) 'type 'scv 'x 30.0 'y (+ 30.0 i) 'hp 45.0)))
  (define fp-skip (build-frame-perception 100 scvs-4 (list cc1) '() '() #:skip-build-order? #t))
  ;; 4d: Live 1-base macro (1 CC + 4 nearby SCVs) -> has-home-economy-base? = #t
  (define fp-live (build-frame-perception 100 scvs-4 (list cc1) '() '()))
  ;; 4e: Multi-base perimeter rings + softest-enemy-base-hint
  (define nx1 (hasheq 'tag 7201 'type 'nexus 'x 32.0 'y 32.0 'hp 1000.0 'shield 1000.0))
  (define nx2 (hasheq 'tag 7202 'type 'nexus 'x 60.0 'y 32.0 'hp 1000.0 'shield 1000.0))
  (define e-main (hasheq 'tag 7301 'type 'hatchery 'x 150.0 'y 150.0 'hp 1500.0))
  (define e-nat  (hasheq 'tag 7302 'type 'hatchery 'x 125.0 'y 150.0 'hp 1500.0))
  (define e-def-main
    (list (hasheq 'tag 7311 'type 'spine-crawler 'x 148.0 'y 148.0 'hp 300.0)
          (hasheq 'tag 7312 'type 'spine-crawler 'x 152.0 'y 148.0 'hp 300.0)))
  (define e-def-units
    (list (hasheq 'tag 7321 'type 'roach 'x 149.0 'y 149.0 'hp 145.0) ;; guards main
          (hasheq 'tag 7322 'type 'roach 'x 149.5 'y 149.0 'hp 145.0) ;; guards main
          (hasheq 'tag 7323 'type 'zergling 'x 124.0 'y 150.0 'hp 35.0) ;; tiny guard at nat
          (hasheq 'tag 7324 'type 'roach 'x 99.0 'y 32.0 'hp 145.0))) ;; 39t from nx2 -> 40? only!
  (define fp-r39 (build-frame-perception 400 '() (list nx1 nx2) e-def-units (cons e-main (cons e-nat e-def-main))))
  (define fp-r10 (build-frame-perception 400 '() (list nx1 nx2)
                                         (cons (hasheq 'tag 7325 'type 'roach 'x 70.0 'y 32.0 'hp 145.0) e-def-units)
                                         (cons e-main (cons e-nat e-def-main))))
  (define soft-hint (frame-perception-softest-enemy-base-hint fp-r39))
  (check! (and (not (fp-has-home-economy-base? fp-0th))
               (not (fp-enemy-near-th-40? fp-0th))
               (= (fp-nearest-enemy-to-own-th-dist fp-0th) +inf.0)
               (not (fp-has-home-economy-base? fp-anchor))
               (not (fp-has-home-economy-base? fp-skip))
               (fp-has-home-economy-base? fp-live)
               (fp-enemy-near-th-40? fp-r39)
               (not (fp-enemy-near-th-38? fp-r39))
               (= (length (frame-perception-enemies-within-38-of-th fp-r39)) 0)
               (< (abs (- (fp-nearest-enemy-to-own-th-dist fp-r39) 39.0)) 1e-6)
               (fp-enemy-near-th-14? fp-r10)
               (fp-enemy-near-th-26? fp-r10)
               (fp-enemy-near-th-38? fp-r10)
               (= (length (frame-perception-enemies-within-38-of-th fp-r10)) 1)
               (< (abs (- (fp-nearest-enemy-to-own-th-dist fp-r10) 10.0)) 1e-6)
               (vector? soft-hint)
               (= (vector-ref soft-hint 3) 7302) ;; softer Natural Hatchery chosen over fortified Main!
               (= (vector-ref soft-hint 2) 25.0)) ;; 1 zergling = 25.0 def value
          (format "4. Home perimeter / economy / softest-base checks failed: hint=~s" soft-hint))

  ;; 4f (Loop 89B): Worker-rush TH perimeter detection:
  ;;     1-4 scouting enemy workers within 26t must NOT trigger perimeter panic,
  ;;     whereas >= 5 enemy workers within 26t (e.g. 12-Probe rush) MUST set
  ;;     enemy-near-th-{14,26,38,40}? & populate enemies-within-38-of-th!
  (define scout-probes-2
    (list (hasheq 'tag 7401 'type 'probe 'x 40.0 'y 32.0 'hp 20.0 'shield 20.0)
          (hasheq 'tag 7402 'type 'probe 'x 42.0 'y 32.0 'hp 20.0 'shield 20.0)))
  (define fp-worker-scout (build-frame-perception 500 scvs-4 (list cc1) scout-probes-2 '()))
  (define rush-probes-12
    (for/list ([i (in-range 12)])
      (hasheq 'tag (+ 7500 i) 'type 'probe
              'x (+ 40.0 (* 1.0 i)) 'y 32.0 'hp 20.0 'shield 20.0)))
  (define fp-worker-rush (build-frame-perception 500 scvs-4 (list cc1) rush-probes-12 '()))
  (check! (and (not (fp-enemy-near-th-14? fp-worker-scout))
               (not (fp-enemy-near-th-26? fp-worker-scout))
               (not (fp-enemy-near-th-38? fp-worker-scout))
               (not (fp-enemy-near-th-40? fp-worker-scout))
               (= (length (frame-perception-enemies-within-38-of-th fp-worker-scout)) 0)
               (fp-enemy-near-th-14? fp-worker-rush)
               (fp-enemy-near-th-26? fp-worker-rush)
               (fp-enemy-near-th-38? fp-worker-rush)
               (fp-enemy-near-th-40? fp-worker-rush)
               (= (length (frame-perception-enemies-within-38-of-th fp-worker-rush)) 12)
               (<= (fp-nearest-enemy-to-own-th-dist fp-worker-rush) 8.5))
          (format "4f. Worker-rush TH perimeter detection failed: scout=(~a,~a) rush=(~a,~a,~a,n=~a,d=~a)"
                  (fp-enemy-near-th-26? fp-worker-scout)
                  (length (frame-perception-enemies-within-38-of-th fp-worker-scout))
                  (fp-enemy-near-th-14? fp-worker-rush)
                  (fp-enemy-near-th-26? fp-worker-rush)
                  (fp-enemy-near-th-38? fp-worker-rush)
                  (length (frame-perception-enemies-within-38-of-th fp-worker-rush))
                  (fp-nearest-enemy-to-own-th-dist fp-worker-rush)))

  ;; 4g (Loop 89C): Enemy Nydus Canal / Nydus Worm emerging near own TH MUST trigger
  ;;     enemy-near-th-{14,26,38,40}? & enemies-within-38-of-th, while ordinary enemy
  ;;     buildings or distant Nydus Worms (> 40t) do not!
  (define e-nydus-near (hasheq 'tag 7601 'type 'nydus-canal 'x 42.0 'y 32.0 'hp 200.0))
  (define e-nydus-worm-20 (hasheq 'tag 7602 'type 'nydus-worm 'x 52.0 'y 32.0 'hp 200.0))
  (define e-nydus-far (hasheq 'tag 7603 'type 'nydus-canal 'x 110.0 'y 32.0 'hp 200.0))
  (define e-hatch-near (hasheq 'tag 7604 'type 'hatchery 'x 42.0 'y 32.0 'hp 1500.0))
  (define fp-nydus-10 (build-frame-perception 600 scvs-4 (list cc1) '() (list e-nydus-near)))
  (define fp-nydus-20 (build-frame-perception 600 scvs-4 (list cc1) '() (list e-nydus-worm-20)))
  (define fp-nydus-far (build-frame-perception 600 scvs-4 (list cc1) '() (list e-nydus-far)))
  (define fp-hatch-only (build-frame-perception 600 scvs-4 (list cc1) '() (list e-hatch-near)))
  (check! (and (fp-enemy-near-th-14? fp-nydus-10)
               (fp-enemy-near-th-26? fp-nydus-10)
               (fp-enemy-near-th-38? fp-nydus-10)
               (fp-enemy-near-th-40? fp-nydus-10)
               (= (length (frame-perception-enemies-within-38-of-th fp-nydus-10)) 1)
               (< (abs (- (fp-nearest-enemy-to-own-th-dist fp-nydus-10) 10.0)) 1e-6)
               (not (fp-enemy-near-th-14? fp-nydus-20))
               (fp-enemy-near-th-26? fp-nydus-20)
               (fp-enemy-near-th-38? fp-nydus-20)
               (= (length (frame-perception-enemies-within-38-of-th fp-nydus-20)) 1)
               (< (abs (- (fp-nearest-enemy-to-own-th-dist fp-nydus-20) 20.0)) 1e-6)
               (not (fp-enemy-near-th-40? fp-nydus-far))
               (not (fp-enemy-near-th-40? fp-hatch-only)))
          (format "4g. Nydus TH perimeter perception failed: n10=(~a,~a,~a) n20=(~a,~a,~a) far=~a hatch=~a"
                  (fp-enemy-near-th-14? fp-nydus-10)
                  (length (frame-perception-enemies-within-38-of-th fp-nydus-10))
                  (fp-nearest-enemy-to-own-th-dist fp-nydus-10)
                  (fp-enemy-near-th-14? fp-nydus-20)
                  (fp-enemy-near-th-26? fp-nydus-20)
                  (fp-nearest-enemy-to-own-th-dist fp-nydus-20)
                  (fp-enemy-near-th-40? fp-nydus-far)
                  (fp-enemy-near-th-40? fp-hatch-only)))

  ;; 4h (Loop 89C): `plan-dropperlord-queen-creep-expedition` with live obs hash `'passengers`
  ;;     at target MUST emit `transport-juggle` + `overlord-generate-creep` with ZERO invalid
  ;;     `cast-spell` on loaded cargo (and all actor tags strictly exact integers), while an
  ;;     unloaded ground Queen beside the Dropperlord STILL casts `spawn-creep-tumor`!
  (define exp-loaded-cmds
    (plan-dropperlord-queen-creep-expedition
     (hasheq 'frame 8000 'base-x 32.0 'base-y 32.0 'enemy-x 140.0 'enemy-y 140.0
             'natural-x 50.0 'natural-y 32.0 'third-x 60.0 'third-y 50.0
             'ally-buildings (list (hasheq 'id 9001 'type 'hatchery 'x 32.0 'y 32.0))
             'ally-units (list (hasheq 'id 9010 'type 'overlord-transport
                                       'x 60.0 'y 50.0
                                       'cargo-space-taken 2
                                       'passengers (list (hasheq 'id 9020 'type 'queen 'energy 50.0)))))
     #:tracker (make-creep-spread-tracker)))
  ;; Unloaded Queen on site near Dropperlord at the expedition target still casts tumor cleanly
  (define first-juggle
    (findf (lambda (a) (and (pair? a) (eq? (first a) 'transport-juggle))) exp-loaded-cmds))
  (define tgt-x (if first-juggle (third first-juggle) 60.0))
  (define tgt-y (if first-juggle (fourth first-juggle) 50.0))
  (define exp-at-tgt-loaded
    (plan-dropperlord-queen-creep-expedition
     (hasheq 'frame 8020 'base-x 32.0 'base-y 32.0 'enemy-x 140.0 'enemy-y 140.0
             'natural-x 50.0 'natural-y 32.0 'third-x 60.0 'third-y 50.0
             'ally-buildings (list (hasheq 'id 9001 'type 'hatchery 'x 32.0 'y 32.0))
             'ally-units (list (hasheq 'id 9010 'type 'overlord-transport
                                       'x tgt-x 'y tgt-y
                                       'cargo-space-taken 2
                                       'passengers (list (hasheq 'id 9020 'type 'queen 'energy 50.0)))))
     #:tracker (make-creep-spread-tracker)))
  (define exp-unloaded-queen
    (plan-dropperlord-queen-creep-expedition
     (hasheq 'frame 8040 'base-x 32.0 'base-y 32.0 'enemy-x 140.0 'enemy-y 140.0
             'natural-x 50.0 'natural-y 32.0 'third-x 60.0 'third-y 50.0
             'ally-buildings (list (hasheq 'id 9001 'type 'hatchery 'x 32.0 'y 32.0))
             'ally-units (list (hasheq 'id 9010 'type 'overlord-transport
                                       'x tgt-x 'y tgt-y 'cargo-space-taken 0 'passengers '())
                               (hasheq 'id 9020 'type 'queen
                                       'x tgt-x 'y tgt-y 'energy 50.0 'on-creep? #t)))
     #:tracker (make-creep-spread-tracker)))
  (define loaded-tumor-casts
    (filter (lambda (a) (and (pair? a) (eq? (first a) 'cast-spell) (eq? (third a) 'spawn-creep-tumor)))
            exp-at-tgt-loaded))
  (define loaded-all-int-actors?
    (andmap (lambda (a) (and (pair? a) (>= (length a) 2) (exact-integer? (second a)) (> (second a) 0)))
            exp-at-tgt-loaded))
  (define unloaded-tumor-cast
    (findf (lambda (a) (and (pair? a) (eq? (first a) 'cast-spell)
                            (eqv? (second a) 9020) (eq? (third a) 'spawn-creep-tumor)))
           exp-unloaded-queen))
  (check! (and (pair? exp-at-tgt-loaded)
               (not (not (findf (lambda (a) (eq? (first a) 'transport-juggle)) exp-at-tgt-loaded)))
               (not (not (findf (lambda (a) (and (eq? (first a) 'cast-spell) (eq? (third a) 'overlord-generate-creep)))
                                exp-at-tgt-loaded)))
               (null? loaded-tumor-casts)
               loaded-all-int-actors?
               (not (not unloaded-tumor-cast)))
          (format "4h. Dropperlord hash-passenger wire-reject fix failed: loaded=~s unloaded=~s"
                  exp-at-tgt-loaded exp-unloaded-queen)))

;; -----------------------------------------------------------------------------
;; 5. Zero-Chaperone Typed Racket Bridge (`frame-perception-typed.rkt`)
;; -----------------------------------------------------------------------------
(check! (run-typed-bridge-checks)
        "5. Typed Racket opaque bridge (`frame-perception-typed.rkt`) checks failed")

;; -----------------------------------------------------------------------------
;; 6. 200-Supply Performance Benchmark (150 ally + 150 enemy + 50 bldgs)
;; -----------------------------------------------------------------------------
(let ()
  (define ally-types '#(marine marauder siege-tank-sieged medivac viking scv scv))
  (define enemy-types '#(zergling roach hydralisk ravager lurker-mp-burrowed corruptor drone))
  (define bldg-types '#(command-center barracks factory starport supply-depot refinery missile-turret))

  (define bench-a-units
    (for/list ([i (in-range 150)])
      (define sym (vector-ref ally-types (remainder i 7)))
      (hasheq 'tag (+ 10000 i) 'type sym
              'x (+ 40.0 (* 0.5 (remainder i 30)))
              'y (+ 40.0 (* 1.2 (quotient i 30)))
              'hp (if (= (remainder i 11) 0) 60.0 140.0)
              'max-hp 150.0)))
  (define bench-e-units
    (for/list ([i (in-range 150)])
      (define sym (vector-ref enemy-types (remainder i 7)))
      (hasheq 'tag (+ 20000 i) 'type sym
              'x (+ 48.0 (* 0.5 (remainder i 30)))
              'y (+ 40.0 (* 1.2 (quotient i 30)))
              'hp 100.0 'max-hp 145.0)))
  (define bench-a-bldgs
    (for/list ([i (in-range 25)])
      (define sym (vector-ref bldg-types (remainder i 7)))
      (hasheq 'tag (+ 30000 i) 'type sym
              'x (+ 25.0 (* 4.0 (remainder i 5)))
              'y (+ 25.0 (* 4.0 (quotient i 5)))
              'hp 1000.0 'max-hp 1000.0)))
  (define bench-e-bldgs
    (for/list ([i (in-range 25)])
      (define sym (if (< i 4) 'hatchery 'spine-crawler))
      (hasheq 'tag (+ 40000 i) 'type sym
              'x (+ 125.0 (* 5.0 (remainder i 5)))
              'y (+ 125.0 (* 5.0 (quotient i 5)))
              'hp 1500.0 'max-hp 1500.0)))

  ;; Warmup (stabilize JIT/GC)
  (define fp0
    (for/last ([_ (in-range 10)])
      (build-frame-perception 5000 bench-a-units bench-a-bldgs bench-e-units bench-e-bldgs
                              #:minerals 800 #:vespene 400 #:supply-used 200.0 #:supply-cap 200.0 #:race 'Terran)))

  ;; Benchmark build-frame-perception over best of 3 x 100-frame trials (filters OS preemption / GC spikes)
  (define n-iters 100)
  (define last-fp fp0)
  (define build-ms
    (for/fold ([best +inf.0]) ([_ (in-range 3)])
      (define t0 (current-inexact-milliseconds))
      (for ([k (in-range n-iters)])
        (set! last-fp
              (build-frame-perception (+ 5000 (* k 4))
                                      bench-a-units bench-a-bldgs bench-e-units bench-e-bldgs
                                      #:minerals 800 #:vespene 400
                                      #:supply-used 200.0 #:supply-cap 200.0
                                      #:race 'Terran)))
      (min best (/ (- (current-inexact-milliseconds) t0) n-iters))))

  ;; Benchmark spatial queries (30 grid queries + 20x40=800 memoized Tank splash checks)
  (define eg (frame-perception-enemy-ground-grid last-fp))
  (define (run-query-batch!)
    (for ([j (in-range 10)])
      (define qx (+ 48.0 (* 1.2 j)))
      (define qy 42.0)
      (fp-grid-count-within eg qx qy 4.0)
      (fp-grid-cluster-score eg qx qy 2.25 #:mode 'value)
      (fp-grid-nearest eg qx qy 6.0))
    (for ([tk (in-range 20)])
      (for ([ei (in-range 40)])
        (fp-enemy-splash-safe? last-fp (+ 20000 ei) #:exclude-ally-tag (+ 10000 tk)))))
  ;; Warmup query loop & memoized splash cache
  (for ([_ (in-range 10)]) (run-query-batch!))
  (define q-iters 100)
  (define query-batch-ms
    (for/fold ([best +inf.0]) ([_ (in-range 5)])
      (define t1 (current-inexact-milliseconds))
      (for ([_ (in-range q-iters)])
        (run-query-batch!))
      (min best (/ (- (current-inexact-milliseconds) t1) q-iters))))

  (printf "200-supply perf (150A+150E+50B): build=~a ms/frame, query-batch(30 grid + 800 tank-splash)=~a ms\n"
          (/ (round (* build-ms 1000.0)) 1000.0)
          (/ (round (* query-batch-ms 1000.0)) 1000.0))

  (check! (< build-ms 0.5)
          (format "6a. 200-supply build-frame-perception exceeded 0.5 ms/frame target: ~a ms" build-ms))
  (check! (< query-batch-ms 0.1)
          (format "6b. 200-supply spatial query batch (30 grid + 800 splash checks) exceeded 0.1 ms target: ~a ms" query-batch-ms))

  ;; 6c (Loop 90 Wave 1): Benchmark new SpatialGrid-backed L2/L4 queries on 200-supply snapshot
  (define (run-l90-spatial-batch!)
    (for ([j (in-range 10)])
      (define qx (+ 48.0 (* 1.2 j)))
      (define qy 42.0)
      (fp-enemy-hostile-near? last-fp qx qy 16.0)
      (fp-enemy-weapon-attacker-within? last-fp qx qy 8.5)
      (fp-combat-supply-within last-fp qx qy 14.0 #t)
      (fp-active-enemy-combat-within? last-fp qx qy 12.0)
      (fp-pad-contested? last-fp qx qy 11.5)
      (fp-pad-contest-metrics last-fp qx qy 11.5 14.0)))
  (for ([_ (in-range 10)]) (run-l90-spatial-batch!))
  (define l90-spatial-ms
    (for/fold ([best +inf.0]) ([_ (in-range 5)])
      (define t2 (current-inexact-milliseconds))
      (for ([_ (in-range q-iters)]) (run-l90-spatial-batch!))
      (min best (/ (- (current-inexact-milliseconds) t2) q-iters))))
  (printf "200-supply L90 spatial batch (60 queries: hostile/weapon/supply/active/pad): ~a ms\n"
          (/ (round (* l90-spatial-ms 1000.0)) 1000.0))
  (check! (< l90-spatial-ms 0.25)
          (format "6c. 200-supply L90 spatial query batch exceeded 0.25 ms target: ~a ms" l90-spatial-ms)))

;; -----------------------------------------------------------------------------
;; 7. Loop 90 Wave 1: `fp-threat-summary`, `fp-dying-in-progress-bldgs`, Spatial Queries
;; -----------------------------------------------------------------------------
(let ()
  ;; 7a: Canonical single-pass `fp-threat-summary` across proxy/cloak/air/siege/worker-rush/drop
  (define a-bldgs
    (list (hasheq 'tag 8001 'type 'command-center 'x 32.0 'y 32.0 'hp 1500.0 'max-hp 1500.0 'under-attack #t)
          (hasheq 'tag 8002 'type 'barracks 'x 38.0 'y 32.0 'hp 18.0 'max-hp 1000.0 'build-progress 0.45) ;; dying!
          (hasheq 'tag 8003 'type 'factory 'x 42.0 'y 32.0 'hp 600.0 'max-hp 1250.0 'build-progress 0.50) ;; healthy in-prog
          (hasheq 'tag 8004 'type 'pylon 'x 44.0 'y 32.0 'hp 15.0 'max-hp 200.0 'shield 0.0 'max-shield 200.0 'build-progress 0.45) ;; dying shield-inclusive!
          (hasheq 'tag 8005 'type 'pylon 'x 46.0 'y 32.0 'hp 15.0 'max-hp 200.0 'shield 180.0 'max-shield 200.0 'build-progress 0.45) ;; shield saves it!
          (hasheq 'tag 8006 'type 'pylon 'x 48.0 'y 32.0 'hp 15.0 'max-hp 200.0 'hull-hp 15.0 'shield 180.0 'max-shield 200.0 'build-progress 0.45))) ;; hull-hp ignores shield -> dying!
  (define a-units
    (list (hasheq 'tag 8101 'type 'marine 'x 60.0 'y 32.0 'hp 45.0 'max-hp 45.0)
          (hasheq 'tag 8102 'type 'queen 'x 61.0 'y 32.0 'hp 175.0 'max-hp 175.0)
          (hasheq 'tag 8103 'type 'stalker 'x 62.0 'y 32.0 'hp 80.0 'shield 80.0 'hallucination #t) ;; excluded!
          (hasheq 'tag 8104 'type 'zealot 'x 63.0 'y 32.0 'hp 100.0 'shield 50.0 'build-progress 0.4))) ;; warping-in!
  (define e-units
    (append
     (list (hasheq 'tag 8201 'type 'banshee 'x 70.0 'y 32.0 'hp 140.0 'flying? #t 'cloaked #t)
           (hasheq 'tag 8202 'type 'carrier 'x 75.0 'y 32.0 'hp 300.0 'shield 150.0 'flying? #t)
           (hasheq 'tag 8203 'type 'siege-tank-sieged 'x 80.0 'y 32.0 'hp 175.0)
           (hasheq 'tag 8204 'type 'warp-prism 'x 85.0 'y 32.0 'hp 80.0 'shield 100.0 'flying? #t)
           (hasheq 'tag 8205 'type 'high-templar 'x 90.0 'y 32.0 'hp 40.0 'shield 40.0)
           (hasheq 'tag 8206 'type 'creep-tumor-burrowed 'x 95.0 'y 32.0 'hp 50.0) ;; must NOT count as cloak threat!
           (hasheq 'tag 8207 'type 'phoenix 'x 100.0 'y 32.0 'hp 120.0 'flying? #t 'hallucination #t) ;; hallucination!
           (hasheq 'tag 8208 'type 'adept-phase-shift 'x 120.0 'y 32.0 'hp 1.0) ;; untargetable!
           (hasheq 'tag 8209 'type 'widow-mine 'x 130.0 'y 32.0 'hp 90.0) ;; unburrowed -> no weapon!
           (hasheq 'tag 8210 'type 'widow-mine-burrowed 'x 140.0 'y 32.0 'hp 90.0)) ;; burrowed -> weapon + cloak!
     ;; 5 rushing enemy probes within 26t of CC (32, 32)
     (for/list ([i (in-range 5)])
       (hasheq 'tag (+ 8220 i) 'type 'probe 'x (+ 40.0 (* 0.5 i)) 'y 32.0 'hp 20.0 'shield 20.0))))
  (define e-bldgs
    (list (hasheq 'tag 8301 'type 'photon-cannon 'x 52.0 'y 32.0 'hp 150.0 'shield 150.0) ;; proxy <= 38t + camp + AA!
          (hasheq 'tag 8302 'type 'dark-shrine 'x 150.0 'y 150.0 'hp 500.0 'shield 500.0) ;; cloak bldg!
          (hasheq 'tag 8303 'type 'gateway 'x 152.0 'y 150.0 'hp 500.0 'shield 500.0) ;; enemy prod!
          (hasheq 'tag 8304 'type 'assimilator 'x 154.0 'y 150.0 'hp 450.0 'shield 450.0) ;; enemy gas!
          (hasheq 'tag 8305 'type 'robotics-support-bay 'x 156.0 'y 150.0 'hp 500.0 'shield 500.0))) ;; alias -> robotics-bay!

  (define fp (build-frame-perception 900 a-units a-bldgs e-units e-bldgs #:race 'Terran))
  (define ts (fp-threat-summary fp))
  (define dying-tags (list->seteqv (map (lambda (b) (hash-ref b 'tag 0)) (fp-dying-in-progress-bldgs fp))))
  (define-values (pad-b? pad-e pad-a) (fp-pad-contest-metrics fp 58.0 32.0 11.5 14.0))

  (check! (and (threat-summary? ts)
               (threat-summary-cloak? ts)
               (= (threat-summary-cloak-unit-cnt ts) 2) ;; banshee + widow-mine-burrowed (excludes creep-tumor!)
               (= (threat-summary-cloak-bldg-cnt ts) 1) ;; dark-shrine
               (= (threat-summary-air-combat-cnt ts) 2) ;; banshee + carrier (excludes hallucinated phoenix!)
               (= (threat-summary-ground-atk-air-cnt ts) 1) ;; banshee
               (= (threat-summary-capital-air-cnt ts) 1) ;; carrier
               (threat-summary-capital-air? ts)
               (= (threat-summary-siege-cnt ts) 1) ;; siege-tank-sieged
               (threat-summary-siege? ts)
               (= (threat-summary-worker-rush-cnt ts) 5)
               (threat-summary-worker-rush? ts)
               (= (threat-summary-drop-cnt ts) 1) ;; warp-prism
               (threat-summary-drop? ts)
               (= (threat-summary-proxy-bldg-cnt ts) 1) ;; photon-cannon <= 38t
               (threat-summary-proxy? ts)
               (= (threat-summary-enemy-prod-bldg-cnt ts) 1) ;; gateway
               (= (threat-summary-enemy-gas-bldg-cnt ts) 1) ;; assimilator
               (threat-summary-enemy-caster-nonqueen? ts) ;; high-templar
               (threat-summary-ally-bldg-under-attack? ts)
               (= (fp-enemy-count fp 'robotics-bay) 1)) ;; robotics-support-bay alias!
          (format "7a. fp-threat-summary mismatch: ~s" ts))

  (check! (and (= (length (fp-ally-in-prog-bldgs fp)) 5)
               (equal? dying-tags (seteqv 8002 8004 8006)))
          (format "7b. fp-dying-in-progress-bldgs mismatch: dying=~s inprog=~a"
                  dying-tags (length (fp-ally-in-prog-bldgs fp))))

  (check! (and ;; Hostile near: 5 probes at (40..42, 32) -> #t; with min-rush-workers=6 -> #f;
               ;; hallucinated phoenix at (100, 32) -> #f; untargetable shade at (120, 32) -> #f; banshee at (70, 32) -> #t!
               (fp-enemy-hostile-near? fp 41.0 32.0 5.0 #:min-rush-workers 5)
               (not (fp-enemy-hostile-near? fp 41.0 32.0 5.0 #:min-rush-workers 6))
               (not (fp-enemy-hostile-near? fp 100.0 32.0 4.0))
               (not (fp-enemy-hostile-near? fp 120.0 32.0 4.0))
               (fp-enemy-hostile-near? fp 70.0 32.0 4.0)
               ;; Weapon attacker: probes at (41, 32) -> #t; shade at (120, 32) -> #f;
               ;; unburrowed WM at (130, 32) -> #f; burrowed WM at (140, 32) -> #t!
               (fp-enemy-weapon-attacker-within? fp 41.0 32.0 3.0)
               (not (fp-enemy-weapon-attacker-within? fp 120.0 32.0 3.0))
               (not (fp-enemy-weapon-attacker-within? fp 130.0 32.0 3.0))
               (fp-enemy-weapon-attacker-within? fp 140.0 32.0 3.0)
               ;; Combat supply: enemy around (75, 32) r=6 -> banshee(3) + carrier(6) + tank(3) = 12.0;
               ;; ally around (61, 32) r=5 -> marine(1) + queen(2) + zealot(2) = 5.0 (excl. hallucinated stalker!)
               (= (fp-combat-supply-within fp 75.0 32.0 6.0 #t) 12.0)
               (= (fp-combat-supply-within fp 61.0 32.0 5.0 #f) 5.0)
               ;; Active enemy combat: ignores probes & hallucination & shade; sees tank/banshee!
               (not (fp-active-enemy-combat-within? fp 41.0 32.0 4.0))
               (not (fp-active-enemy-combat-within? fp 100.0 32.0 4.0))
               (fp-active-enemy-combat-within? fp 80.0 32.0 4.0)
               ;; Pad contest metrics at (58, 32) r=11.5: cannon at 52 (camp-bldg=#t), 0 enemy combat (banshee at 70 is 12t > 11.5),
               ;; ally within 14t = 1 completed non-queen marine (excludes queen, hallucination, and warping zealot!)
               (fp-pad-contested? fp 58.0 32.0 11.5)
               pad-b?
               (= pad-e 0)
               (= pad-a 1))
          (format "7c. SpatialGrid-backed query parity failed: pad=(~a,~a,~a) esup=~a asup=~a"
                  pad-b? pad-e pad-a
                  (fp-combat-supply-within fp 75.0 32.0 6.0 #t)
                  (fp-combat-supply-within fp 61.0 32.0 5.0 #f))))

(printf "l89-frame-perception-test: ~a passed, ~a failed\n" pass-count fail-count)
(unless (= fail-count 0)
  (exit 1))
