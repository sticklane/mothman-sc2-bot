#lang racket/base

;; =============================================================================
;; Unit Tests: `lib/plan/endgame-supply-cycling.rkt`
;;
;; Verifies:
;;   1. Unit & composition value-per-supply / gas-per-supply physics (including
;;      0.5-supply Zerglings/Banelings and morphed Lurkers/BroodLords/Archons).
;;   2. Dynamic 4-base peak saturation (`74-84` workers) -> smooth post-maxout
;;      banked worker trim (`58-64`), Terran `-3.5` SCVs per surplus Orbital > 3,
;;      poor-bank / sub-188 negative guards, and Zerg Drone -> Spine/Spore morphs.
;;   3. Post-190-supply quality ratchet: L2 low-density T1 production freeze,
;;      L3 `8-16` supply lowest-gas/sup expendable runby selection, Layer 1
;;      `frame-perception` wiring, non-weapon scout immunity, and STRICT
;;      Main-Army Negative Guards (`<= 28t` of army and `<= 38t` of own bases).
;;   4. 4th-7th+ base pre-expansion (`minerals >= 1200` or `< 16` full patches),
;;      `+2/+2` ground -> `+1/+2/+3` air upgrade chaining, and `>= 1800M` remax
;;      production / Orbital / Macro-Hatchery / static-shell scaling.
;; =============================================================================

(require rackunit
         rackunit/text-ui
         racket/list
         racket/math
         "../lib/perception/frame-perception.rkt"
         "../lib/plan/endgame-supply-cycling.rkt")

(define (mk-unit id sym x y [extra '()])
  (for/fold ([h (hasheq 'id id 'tag id 'unit-type sym 'type sym 'x x 'y y 'hp 100.0 'max-hp 100.0)])
            ([kv (in-list extra)])
    (hash-set h (car kv) (cdr kv))))

(define endgame-supply-cycling-suite
  (test-suite
   "Endgame 4-7+ Base Scaling, Worker Trim & Post-200 Supply Cycling"

   ;; -------------------------------------------------------------------------
   ;; 1. Unit & Composition Value-Per-Supply Physics
   ;; -------------------------------------------------------------------------
   (test-case "Cumulative unit physics accurately distinguish low-density T1 from Tier-3"
     ;; Mineral-only T1/T2 expendables have 0.0 gas/sup and 50.0 weighted val/sup
     (check-= (unit-gas-per-supply 'zergling) 0.0 1e-6)
     (check-= (unit-value-per-supply 'zergling) 50.0 1e-6)
     (check-= (unit-gas-per-supply 'zealot) 0.0 1e-6)
     (check-= (unit-value-per-supply 'zealot) 50.0 1e-6)
     (check-= (unit-gas-per-supply 'marine) 0.0 1e-6)
     (check-= (unit-gas-per-supply 'hellion) 0.0 1e-6)

     ;; Roach has low density (56.25 val/sup, 12.5 gas/sup) vs Zerg T3/Lurker
     (check-= (unit-value-per-supply 'roach) 56.25 1e-6)
     (check-= (unit-gas-per-supply 'roach) 12.5 1e-6)
     (check-true (> (unit-value-per-supply 'lurker) 120.0))
     (check-true (> (unit-value-per-supply 'brood-lord) 160.0))
     (check-true (> (unit-value-per-supply 'viper) 130.0))
     (check-true (> (unit-value-per-supply 'ultralisk) (unit-value-per-supply 'roach)))

     ;; Protoss & Terran T3 densities exceed T1 fillers
     (check-true (> (unit-value-per-supply 'archon) (unit-value-per-supply 'stalker)))
     (check-true (> (unit-value-per-supply 'carrier) (unit-value-per-supply 'stalker)))
     (check-true (> (unit-value-per-supply 'ghost) (unit-value-per-supply 'marine)))
     (check-true (> (unit-value-per-supply 'battlecruiser) (unit-value-per-supply 'marauder)))

     ;; Live army value-per-supply vs target T3 composition value-per-supply
     (define roach-ling-army
       (append (for/list ([i (in-range 20)]) (mk-unit (+ 100 i) 'zergling 50.0 50.0))
               (for/list ([i (in-range 15)]) (mk-unit (+ 200 i) 'roach 52.0 52.0))))
     (define live-vps (compute-army-value-per-supply roach-ling-army))
     (define t3-vps
       (compute-composition-value-per-supply
        (hasheq 'ultralisk 0.4 'brood-lord 0.3 'viper 0.3)
        #:race 'Zerg))
     (check-true (< live-vps 56.0))
     (check-true (> t3-vps 120.0)))

   ;; -------------------------------------------------------------------------
   ;; 2. Dynamic Late-Game Worker Cap & Post-Maxout Trim
   ;; -------------------------------------------------------------------------
   (test-case "4-base saturation peaks in 74-84 workers and never trims when poor or sub-maxout"
     (define t-peak (compute-endgame-worker-cap 'Terran #:active-bases 4 #:supply-used 150 #:minerals 600 #:gas 300))
     (define p-peak (compute-endgame-worker-cap 'Protoss #:active-bases 4 #:supply-used 160 #:minerals 800 #:gas 400))
     (define z-peak (compute-endgame-worker-cap 'Zerg #:active-bases 4 #:supply-used 165 #:minerals 900 #:gas 400))
     (check-true (<= 74 t-peak 84))
     (check-true (<= 74 p-peak 84))
     (check-true (<= 74 z-peak 84))

     ;; Negative guards: at 196 supply on 4 bases, if mineral or gas bank is poor, DO NOT trim!
     (check-equal? (compute-endgame-worker-cap 'Zerg #:active-bases 4 #:supply-used 196 #:minerals 800 #:gas 1200)
                   z-peak)
     (check-equal? (compute-endgame-worker-cap 'Protoss #:active-bases 4 #:supply-used 196 #:minerals 2000 #:gas 400)
                   p-peak)
     ;; Negative guard: banked at 3 bases or below 188 supply -> DO NOT trim!
     (check-equal? (compute-endgame-worker-cap 'Zerg #:active-bases 4 #:supply-used 180 #:minerals 2500 #:gas 1500)
                   z-peak)
     (check-true (> (compute-endgame-worker-cap 'Protoss #:active-bases 3 #:pending-bases 1 #:supply-used 194 #:minerals 2500 #:gas 1500)
                    66))

     ;; Version C cheese worker cap passthrough
     (check-equal? (compute-endgame-worker-cap 'Zerg #:active-bases 4 #:supply-used 195 #:minerals 3000 #:gas 2000
                                               #:cheese-worker-cap 26)
                   26))

   (test-case "Banked maxout smoothly trims ceiling to 58-64, deducts 3.5/OC for Terran, and morphs Zerg Spines/Spores"
     (define z-trim-lo
       (evaluate-endgame-worker-trim-policy 'Zerg #:active-bases 4 #:supply-used 188 #:minerals 1500 #:gas 800 #:live-workers 82))
     (define z-trim-hi
       (evaluate-endgame-worker-trim-policy 'Zerg #:active-bases 5 #:supply-used 199 #:minerals 3200 #:gas 1800 #:live-workers 82))
     (check-true (endgame-worker-trim-plan-trim-active? z-trim-lo))
     (check-true (<= 58 (endgame-worker-trim-plan-worker-cap z-trim-lo) 64))
     (check-true (<= 58 (endgame-worker-trim-plan-worker-cap z-trim-hi) 64))
     ;; Smooth monotone decrease from onset (188, 1500/800) to deep bank (199, 3200/1800)
     (check-true (< (endgame-worker-trim-plan-worker-cap z-trim-hi)
                    (endgame-worker-trim-plan-worker-cap z-trim-lo)))
     ;; Frees +16..+26 combat supply from 84 peak
     (check-true (>= (endgame-worker-trim-plan-freed-combat-supply z-trim-hi) 20))
     ;; Zerg over-cap Drone-to-Spine/Spore static defense preference active!
     (check-true (endgame-worker-trim-plan-prefer-drone-static-defense? z-trim-hi))
     (check-true (> (endgame-worker-trim-plan-recommended-spines z-trim-hi) 0))
     (check-true (> (endgame-worker-trim-plan-recommended-spores z-trim-hi) 0))

     ;; Protoss banked maxout trim into 58-64
     (define p-trim
       (compute-endgame-worker-cap 'Protoss #:active-bases 5 #:supply-used 196 #:minerals 2400 #:gas 1200))
     (check-true (<= 58 p-trim 64))

     ;; Terran MULE offset: each surplus Orbital > 3 lowers worker ceiling by 3.5 SCVs
     (define t-3oc
       (compute-endgame-worker-cap 'Terran #:active-bases 4 #:supply-used 194 #:minerals 2200 #:gas 1200 #:orbital-count 3))
     (define t-5oc
       (compute-endgame-worker-cap 'Terran #:active-bases 5 #:supply-used 194 #:minerals 2200 #:gas 1200 #:orbital-count 5))
     (define t-7oc
       (compute-endgame-worker-cap 'Terran #:active-bases 6 #:supply-used 194 #:minerals 2200 #:gas 1200 #:orbital-count 7))
     (check-true (<= 58 t-3oc 64))
     ;; 2 surplus OCs * 3.5 = 7 fewer SCVs (matches empirical Pro Terran p50 = 53 SCVs!)
     (check-equal? (- t-3oc t-5oc) 7)
     (check-equal? (- t-3oc t-7oc) 14)
     (check-true (>= t-7oc SC2-ENDGAME-TERRAN-TRIM-FLOOR)))

   ;; -------------------------------------------------------------------------
   ;; 3. Post-190-Supply Quality Ratchet & Supply-Cycling Raids + Negative Guards
   ;; -------------------------------------------------------------------------
   (test-case "Zerg at 196/200 freezes Roach/Ling production and peels 8-16 supply of 0-gas Lings before Roaches"
     (define lings
       (for/list ([i (in-range 24)]) ; 24 lings = 12.0 supply, 0 gas/sup
         (mk-unit (+ 1000 i) 'zergling (+ 70.0 (* 0.2 i)) 70.0)))
     (define roaches
       (for/list ([i (in-range 12)]) ; 12 roaches = 24.0 supply, 12.5 gas/sup
         (mk-unit (+ 2000 i) 'roach 65.0 65.0)))
     (define own-ths
       (list (mk-unit 10 'hive 32.0 32.0)
             (mk-unit 11 'hatchery 55.0 38.0)))
     ;; Enemy army is far away at (140, 140), enemy main at (160, 160), exposed 4th at (110, 155)
     (define enemy-army (list (mk-unit 9001 'siege-tank-sieged 140.0 140.0)))
     (define enemy-bases (list '(160.0 . 160.0) '(145.0 . 150.0) '(110.0 . 155.0)))

     (define dir
       (evaluate-maxout-supply-cycling
        'Zerg
        #:supply-used 196.0
        #:minerals 900.0
        #:gas 650.0
        #:ally-units (append roaches lings)
        #:enemy-units enemy-army
        #:ally-ths own-ths
        #:enemy-base-pts enemy-bases
        #:enemy-main-x 160.0
        #:enemy-main-y 160.0
        #:desired-t3-units '(ultralisk viper brood-lord)
        #:ready-bldg-counts (hasheq 'hive 1 'ultralisk-cavern 1 'greater-spire 1)))

     (check-true (maxout-cycling-directive-active? dir))
     (check-false (maxout-cycling-directive-main-army-guard-blocked? dir))
     (check-not-false (memq 'ultralisk (maxout-cycling-directive-blocked-t3-units dir)))
     ;; (a) L2 T1 suppression freezes roach and zergling while supply-left < 8 & gas >= 400
     (check-true (maxout-cycling-directive-suppress-t1-fillers? dir))
     (check-true (suppress-low-density-t1-filler? dir 'roach))
     (check-true (suppress-low-density-t1-filler? dir 'zergling))
     (check-false (suppress-low-density-t1-filler? dir 'ultralisk))
     (check-false (suppress-low-density-t1-filler? dir 'viper))

     ;; (b) L3 raid detachment peels 8..16 supply, picking 0-gas Zerglings (tags 1000..) ahead of Roaches!
     (check-true (maxout-cycling-directive-cycling-raid-active? dir))
     (define raid-sup (maxout-cycling-directive-cycling-raid-supply dir))
     (define raid-tags (maxout-cycling-directive-cycling-raid-tags dir))
     (check-true (<= 8.0 raid-sup 16.0))
     ;; All 24 Zerglings (12.0 supply) must be selected before any Roach (tags 2000+)
     (define selected-ling-cnt (count (lambda (t) (< t 2000)) raid-tags))
     (check-equal? selected-ling-cnt 24)
     ;; Targets outermost enemy 4th base (110.0 . 155.0) farthest from enemy main (160, 160)
     (check-equal? (maxout-cycling-directive-cycling-raid-target-pt dir) '(110.0 . 155.0)))

   (test-case "Protoss and Terran cycling preserves core Bio Marines while peeling Zealots/Hellions"
     ;; Protoss at 196/200 with 6 Zealots (12 sup) + 10 Stalkers (20 sup), Carrier/HT waiting
     (define p-units
       (append (for/list ([i (in-range 6)]) (mk-unit (+ 300 i) 'zealot 75.0 75.0))
               (for/list ([i (in-range 10)]) (mk-unit (+ 400 i) 'stalker 70.0 70.0))))
     (define p-dir
       (evaluate-maxout-supply-cycling
        'Protoss
        #:supply-used 196.0
        #:minerals 800.0
        #:gas 600.0
        #:ally-units p-units
        #:enemy-units (list (mk-unit 8001 'roach 150.0 150.0))
        #:ally-ths (list (mk-unit 20 'nexus 35.0 35.0))
        #:enemy-base-pts (list '(160.0 . 160.0) '(120.0 . 155.0))
        #:enemy-main-x 160.0
        #:enemy-main-y 160.0
        #:desired-t3-units '(carrier high-templar mothership)
        #:researched-upgrades '(charge)))
     (check-true (maxout-cycling-directive-cycling-raid-active? p-dir))
     (check-true (<= 8.0 (maxout-cycling-directive-cycling-raid-supply p-dir) 16.0))
     (check-true (suppress-low-density-t1-filler? p-dir 'stalker))
     (check-true (suppress-low-density-t1-filler? p-dir 'zealot))
     ;; Every Zealot (0 gas/sup, tags 300..305) is peeled before Stalkers (25 gas/sup)
     (for ([zt (in-range 300 306)])
       (check-not-false (memv zt (maxout-cycling-directive-cycling-raid-tags p-dir))))

     ;; Terran at 195/200 with 16 Marines (only 4 peelable beyond 12-Marine floor) + 4 Hellions (8 sup)
     (define t-units
       (append (for/list ([i (in-range 16)]) (mk-unit (+ 500 i) 'marine 70.0 70.0))
               (for/list ([i (in-range 4)]) (mk-unit (+ 600 i) 'hellion 72.0 72.0))))
     (define t-dir
       (evaluate-maxout-supply-cycling
        'Terran
        #:supply-used 195.0
        #:minerals 1000.0
        #:gas 700.0
        #:ally-units t-units
        #:enemy-units '()
        #:ally-ths (list (mk-unit 30 'orbital-command 32.0 32.0))
        #:enemy-base-pts (list '(155.0 . 155.0))
        #:desired-t3-units '(battlecruiser thor ghost)))
     (check-true (maxout-cycling-directive-cycling-raid-active? t-dir))
     (check-true (<= 8.0 (maxout-cycling-directive-cycling-raid-supply t-dir) 12.0))
     ;; Never peels more than 4 Marines so >= 12 core Marines remain with Bio
     (define peeled-marines
       (count (lambda (tg) (and (>= tg 500) (< tg 600)))
              (maxout-cycling-directive-cycling-raid-tags t-dir)))
     (check-true (<= peeled-marines 4)))

   (test-case "STRICT Main-Army Negative Guards block raids within 28t of army or 38t of bases (incl. frame-perception)"
     (define ally-army
       (for/list ([i (in-range 20)])
         (mk-unit (+ 700 i) 'zergling 80.0 80.0)))
     (define ally-ths
       (list (mk-unit 40 'hive 32.0 32.0)
             (mk-unit 41 'hatchery 60.0 35.0)))

     ;; Guard 1: Enemy Marauder at (104, 80) -> 24.0t <= 28.0t from our army at (80, 80) -> MUST NOT PEEL!
     (define dir-army-near
       (evaluate-maxout-supply-cycling
        'Zerg
        #:supply-used 196.0
        #:minerals 900.0
        #:gas 600.0
        #:ally-units ally-army
        #:enemy-units (list (mk-unit 9101 'marauder 104.0 80.0))
        #:ally-ths ally-ths
        #:desired-t3-units '(ultralisk viper)))
     (check-true (maxout-cycling-directive-main-army-guard-blocked? dir-army-near))
     (check-false (maxout-cycling-directive-cycling-raid-active? dir-army-near))
     (check-pred null? (maxout-cycling-directive-cycling-raid-tags dir-army-near))
     ;; L2 T1 production suppression still stays active so combat casualties free supply for Ultras!
     (check-true (maxout-cycling-directive-suppress-t1-fillers? dir-army-near))

     ;; Guard 2: Enemy Tank at (60, 70) -> 35.0t <= 38.0t from our 4th Hatchery (60, 35), > 28t from army (80, 110)
     (define far-army
       (for/list ([i (in-range 20)])
         (mk-unit (+ 800 i) 'zergling 80.0 115.0)))
     (define fp-base-threat
       (build-frame-perception
        18000 far-army ally-ths
        (list (mk-unit 9201 'siege-tank 60.0 70.0))
        (list (mk-unit 9301 'command-center 155.0 155.0))
        #:minerals 900 #:vespene 600 #:supply-used 196.0 #:supply-cap 200.0 #:race 'Zerg))
     (define dir-base-near
       (evaluate-maxout-supply-cycling
        'Zerg
        #:supply-used 196.0
        #:minerals 900.0
        #:gas 600.0
        #:desired-t3-units '(ultralisk)
        #:perception fp-base-threat))
     (check-true (maxout-cycling-directive-main-army-guard-blocked? dir-base-near))
     (check-false (maxout-cycling-directive-cycling-raid-active? dir-base-near))
     (check-pred null? (maxout-cycling-directive-cycling-raid-tags dir-base-near))

     ;; Non-weapon scout check: a lone unarmed enemy Overlord within 20t does NOT falsely block the raid!
     (define dir-scout-only
       (evaluate-maxout-supply-cycling
        'Zerg
        #:supply-used 196.0
        #:minerals 900.0
        #:gas 600.0
        #:ally-units ally-army
        #:enemy-units (list (mk-unit 9401 'overlord 85.0 80.0))
        #:ally-ths ally-ths
        #:enemy-base-pts (list '(150.0 . 150.0))
        #:desired-t3-units '(ultralisk)))
     (check-false (maxout-cycling-directive-main-army-guard-blocked? dir-scout-only))
     (check-true (maxout-cycling-directive-cycling-raid-active? dir-scout-only))

     ;; Below 190 supply negative guard
     (define dir-sub190
       (evaluate-maxout-supply-cycling
        'Zerg #:supply-used 184.0 #:minerals 1200.0 #:gas 900.0
        #:ally-units ally-army #:desired-t3-units '(ultralisk)))
     (check-false (maxout-cycling-directive-active? dir-sub190))
     (check-false (maxout-cycling-directive-cycling-raid-active? dir-sub190)))

   ;; -------------------------------------------------------------------------
   ;; 4. 4th-7th Base Expansion, Air Upgrade Chaining & >= 1800M Remax Scaling
   ;; -------------------------------------------------------------------------
   (test-case "Pre-expands 5th/6th/7th bases on >=1200M or <16 full patches, chains Air +1/+2/+3, and scales remax facilities"
     ;; 1) Protoss on 4 bases with < 16 full mineral patches + +2/+2 ground underway + 2700M bank
     (define p-split
       (plan-endgame-split-map-goals
        'Protoss
        #:active-bases 4
        #:total-bases 4
        #:remaining-full-mineral-patches 12
        #:minerals 2700
        #:gas 1100
        #:supply-used 192
        #:workers 76
        #:ready-bldg-counts (hasheq 'cybernetics-core 1 'fleet-beacon 1 'gateway 8 'stargate 1 'robotics-facility 1)
        #:total-bldg-counts (hasheq 'cybernetics-core 1 'fleet-beacon 1 'gateway 8 'stargate 1 'robotics-facility 1)
        #:researched-upgrades '(protoss-ground-weapons-2 protoss-air-weapons-1)
        #:pending-upgrades '(protoss-ground-armor-2)))
     (check-true (endgame-split-map-plan-pre-expand-due? p-split))
     (check-equal? (endgame-split-map-plan-desired-total-bases p-split) 5)
     ;; Air Weapons-1 is done + Fleet Beacon ready -> chains Air Weapons-2 & Air Armor-1!
     (check-equal? (endgame-split-map-plan-chained-air-upgrades p-split)
                   '(protoss-air-weapons-2 protoss-air-armor-1))
     ;; Remax scaling at 2700M -> 16 WarpGates, 3 Stargates, 2 Robos
     (check-equal? (hash-ref (endgame-split-map-plan-desired-remax-facilities p-split) 'gateway) 16)
     (check-equal? (hash-ref (endgame-split-map-plan-desired-remax-facilities p-split) 'stargate) 3)
     (check-equal? (hash-ref (endgame-split-map-plan-desired-remax-facilities p-split) 'robotics-facility) 2)
     (check-true (pair? (endgame-split-map-plan-goal-specs p-split)))
     (check-equal? (length (endgame-goal-spec->list (car (endgame-split-map-plan-goal-specs p-split)))) 6)

     ;; 2) Terran on 5 bases with 1900M bank + +2/+2 Bio complete -> 6th CC, Ship +1/+1, 12 Rax, 2-3 Starports, 5 OCs, outer PFs
     (define t-split
       (plan-endgame-split-map-goals
        'Terran
        #:active-bases 5
        #:total-bases 5
        #:minerals 1900
        #:gas 900
        #:supply-used 190
        #:workers 68
        #:ready-bldg-counts (hasheq 'armory 1 'barracks 7 'starport 1 'orbital-command 3)
        #:total-bldg-counts (hasheq 'armory 1 'barracks 7 'starport 1 'orbital-command 3)
        #:researched-upgrades '(terran-infantry-weapons-2 terran-infantry-armor-2)))
     (check-equal? (endgame-split-map-plan-desired-total-bases t-split) 6)
     (check-equal? (endgame-split-map-plan-chained-air-upgrades t-split)
                   '(terran-ship-weapons-1 terran-vehicle-and-ship-plating-1))
     (check-equal? (hash-ref (endgame-split-map-plan-desired-remax-facilities t-split) 'barracks) 12)
     (check-true (<= 2 (hash-ref (endgame-split-map-plan-desired-remax-facilities t-split) 'starport) 3))
     (check-true (>= (endgame-split-map-plan-desired-orbitals t-split) 5))
     (check-true (>= (hash-ref (endgame-split-map-plan-desired-outer-static-defense t-split) 'planetary-fortress) 2))

     ;; 3) Zerg on 6 bases -> pre-expands 7th Hatchery, chains Flyer +3 with Hive, adds Macro Hatcheries & Spine/Spore forest
     (define z-split
       (plan-endgame-split-map-goals
        'Zerg
        #:active-bases 6
        #:total-bases 6
        #:minerals 2000
        #:gas 1000
        #:supply-used 198
        #:workers 62
        #:ready-bldg-counts (hasheq 'hive 1 'greater-spire 1 'hatchery 5)
        #:total-bldg-counts (hasheq 'hive 1 'greater-spire 1 'hatchery 5)
        #:researched-upgrades '(zerg-flyer-weapons-1 zerg-flyer-weapons-2 zerg-flyer-armor-1)))
     (check-equal? (endgame-split-map-plan-desired-total-bases z-split) 7)
     (check-equal? (endgame-split-map-plan-chained-air-upgrades z-split)
                   '(zerg-flyer-weapons-3 zerg-flyer-armor-2))
     (check-true (>= (endgame-split-map-plan-desired-macro-hatcheries z-split) 2))
     (check-true (>= (hash-ref (endgame-split-map-plan-desired-remax-facilities z-split) 'hatchery) 9))
     (check-true (> (hash-ref (endgame-split-map-plan-desired-outer-static-defense z-split) 'spine-crawler) 0))

     ;; Negative guard: crisis defense on 2 bases emits zero endgame split-map bloat
     (define crisis-split
       (plan-endgame-split-map-goals 'Terran #:active-bases 2 #:minerals 2000 #:under-rush-crisis? #t))
     (check-false (endgame-split-map-plan-pre-expand-due? crisis-split))
     (check-pred null? (endgame-split-map-plan-goal-specs crisis-split)))))

(define failures (run-tests endgame-supply-cycling-suite))
(unless (zero? failures)
  (exit 1))
(printf "l91-endgame-supply-cycling-test: ALL TESTS PASSED\n")
