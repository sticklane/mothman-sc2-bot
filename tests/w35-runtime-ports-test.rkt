#lang racket/base

(require rackunit
         racket/list
         racket/math
         racket/path
         racket/runtime-path
         racket/set
         racket/string
         "../lib/bot-runtime.rkt"
         (prefix-in fp2: "../lib/fairplay/human-attention-controller.rkt")
         (only-in "../ladder/build-aiarena-zip.rkt" PRUNED-DEAD-RUNTIME-MODULES))

(define-runtime-path HERE ".")
(define REPO-ROOT (simplify-path (build-path HERE "..")))

;; -----------------------------------------------------------------------------
;; (a) Protoss Nexus Strategic MASS_RECALL (3757): Wipe-Save, Base-Trade,
;;     True 2.5t Disc Optimization, Undetected DT Exclusion, & 108f Stun Guard
;; -----------------------------------------------------------------------------
(test-case "Nexus Strategic MASS_RECALL (3757) Mode A wipe-save + 2.5t disc optimization"
  (define home-nx
    (hash 'id 100 'type 'nexus 'x 40.0 'y 40.0 'energy 65.0 'build-progress 1.0 'hp 1000.0 'shield 1000.0))
  (define nat-nx
    (hash 'id 101 'type 'nexus 'x 58.0 'y 44.0 'energy 30.0 'build-progress 1.0 'hp 1000.0 'shield 1000.0))
  ;; 4 Immortals (16 supply, 1500 val) tightly clustered within 2.5t at (120, 120) + 1 Stalker 9t away
  (define main-allies
    (list (hash 'id 201 'type 'immortal 'x 120.0 'y 120.0 'hp 200.0 'shield 100.0 'build-progress 1.0)
          (hash 'id 202 'type 'immortal 'x 121.5 'y 120.0 'hp 200.0 'shield 100.0 'build-progress 1.0)
          (hash 'id 203 'type 'immortal 'x 120.0 'y 121.8 'hp 200.0 'shield 100.0 'build-progress 1.0)
          (hash 'id 204 'type 'immortal 'x 118.5 'y 120.0 'hp 200.0 'shield 100.0 'build-progress 1.0)
          (hash 'id 205 'type 'stalker  'x 129.0 'y 120.0 'hp 80.0  'shield 80.0  'build-progress 1.0)))
  ;; Overwhelming enemy force (9 Colossi = 4500 val within 18t -> ratio < 0.45)
  (define overwhelming-enemies
    (for/list ([i (in-range 9)])
      (hash 'id (+ 900 i) 'type 'colossus 'x (+ 126.0 (* 0.5 i)) 'y 122.0 'hp 200.0 'shield 150.0)))

  (define dec
    (evaluate-protoss-nexus-strategic-recall
     #:loop 5000
     #:last-recall-loop -9999
     #:base-x 40.0 #:base-y 40.0
     #:nat-x 58.0 #:nat-y 44.0
     #:ally-bldgs (list home-nx nat-nx)
     #:ally-units main-allies
     #:enemy-units overwhelming-enemies
     #:bound-cg4-tags '(100 101)))
  (check-true (nexus-recall-decision? dec))
  (check-equal? (nexus-recall-decision-nexus-tag dec) 100)
  (check-equal? (nexus-recall-decision-mode dec) 'wipe-save)
  (check-equal? (nexus-recall-decision-target-x dec) 120.0)
  (check-equal? (nexus-recall-decision-target-y dec) 120.0)
  ;; 2.5t disc captures the 4 Immortals (201..204 = 16 supply) and NOT the outlier Stalker 9t away (205)
  (check-equal? (sort (nexus-recall-decision-captured-tags dec) <) '(201 202 203 204))
  (check-true (>= (nexus-recall-decision-captured-supply dec) 16.0))

  ;; Cooldown guard: blocked within 2912f, re-enabled at +2912f
  (check-false
   (evaluate-protoss-nexus-strategic-recall
    #:loop 6500 #:last-recall-loop 5000
    #:base-x 40.0 #:base-y 40.0 #:ally-bldgs (list home-nx)
    #:ally-units main-allies #:enemy-units overwhelming-enemies
    #:bound-cg4-tags '(100)))
  (check-true
   (nexus-recall-decision?
    (evaluate-protoss-nexus-strategic-recall
     #:loop 7912 #:last-recall-loop 5000
     #:base-x 40.0 #:base-y 40.0 #:ally-bldgs (list home-nx)
     #:ally-units main-allies #:enemy-units overwhelming-enemies
     #:bound-cg4-tags '(100))))

  ;; Active DisruptorPhased (733) within 14t suppresses Recall mid-shot
  (define nova-ball (hash 'id 777 'type 'disruptor-phased 'type-id 733 'x 125.0 'y 121.0 'hp 1.0))
  (check-false
   (evaluate-protoss-nexus-strategic-recall
    #:loop 5000 #:last-recall-loop -9999
    #:base-x 40.0 #:base-y 40.0 #:ally-bldgs (list home-nx)
    #:ally-units (cons nova-ball main-allies)
    #:enemy-units overwhelming-enemies
    #:bound-cg4-tags '(100))))

(test-case "Nexus Strategic MASS_RECALL (3757) undetected DT exclusion + Mode B base-trade + 108f stun filter"
  (define home-nx
    (hash 'id 100 'type 'nexus 'x 40.0 'y 40.0 'energy 70.0 'build-progress 1.0 'hp 1000.0 'shield 1000.0))
  (define nat-nx
    (hash 'id 101 'type 'nexus 'x 62.0 'y 42.0 'energy 20.0 'build-progress 1.0 'hp 1000.0 'shield 1000.0))
  ;; 8 Dark Templars (16 supply) deep on map with 0 enemy detectors -> excluded (no false wipe recall!)
  (define dt-pack
    (for/list ([i (in-range 8)])
      (hash 'id (+ 300 i) 'type 'dark-templar 'x (+ 130.0 (* 0.3 i)) 'y 130.0 'hp 40.0 'shield 80.0 'build-progress 1.0)))
  (define no-det-enemies
    (for/list ([i (in-range 10)])
      (hash 'id (+ 920 i) 'type 'roach 'x 134.0 'y 130.0 'hp 145.0)))
  (check-false
   (evaluate-protoss-nexus-strategic-recall
    #:loop 5000 #:base-x 40.0 #:base-y 40.0
    #:ally-bldgs (list home-nx) #:ally-units dt-pack #:enemy-units no-det-enemies
    #:bound-cg4-tags '(100)))
  ;; Add 1 enemy Overseer within 24t + overwhelming 12 Colossi -> DTs are detected & <0.45x -> Recall fires!
  (define with-det-enemies
    (cons (hash 'id 999 'type 'overseer 'x 138.0 'y 132.0 'hp 200.0 'flying? #t)
          (for/list ([i (in-range 12)])
            (hash 'id (+ 960 i) 'type 'colossus 'x (+ 134.0 (* 0.4 i)) 'y 130.0 'hp 200.0 'shield 150.0))))
  (check-true
   (nexus-recall-decision?
    (evaluate-protoss-nexus-strategic-recall
     #:loop 5000 #:base-x 40.0 #:base-y 40.0
     #:ally-bldgs (list home-nx) #:ally-units dt-pack #:enemy-units with-det-enemies
     #:bound-cg4-tags '(100))))

  ;; Mode B: Natural Nexus #101 invaded by 4 Marauders (500 val >= 250), Main Nexus #100 safe & CG 4 bound,
  ;; main-army > 45t away at (110, 110) with 0 enemy TownHalls within 12t -> Base-Trade Recall fires!
  (define stalker-army
    (for/list ([i (in-range 8)])
      (hash 'id (+ 400 i) 'type 'stalker 'x (+ 110.0 (* 0.4 i)) 'y 110.0 'hp 80.0 'shield 80.0 'build-progress 1.0)))
  (define nat-invaders
    (for/list ([i (in-range 4)])
      (hash 'id (+ 950 i) 'type 'marauder 'x (+ 64.0 (* 0.5 i)) 'y 43.0 'hp 125.0)))
  (define dec-b
    (evaluate-protoss-nexus-strategic-recall
     #:loop 6000 #:base-x 40.0 #:base-y 40.0 #:nat-x 62.0 #:nat-y 42.0
     #:ally-bldgs (list home-nx nat-nx)
     #:ally-units stalker-army
     #:enemy-units nat-invaders
     #:enemy-bldgs '()
     #:bound-cg4-tags '(100 101)))
  (check-true (nexus-recall-decision? dec-b))
  (check-equal? (nexus-recall-decision-mode dec-b) 'base-trade)
  (check-equal? (nexus-recall-decision-nexus-tag dec-b) 100)

  ;; Suppress Mode B when main-army IS actively damaging an enemy CommandCenter within 12t
  (check-false
   (evaluate-protoss-nexus-strategic-recall
    #:loop 6000 #:base-x 40.0 #:base-y 40.0 #:nat-x 62.0 #:nat-y 42.0
    #:ally-bldgs (list home-nx nat-nx)
    #:ally-units stalker-army
    #:enemy-units nat-invaders
    #:enemy-bldgs (list (hash 'id 1900 'type 'command-center 'x 116.0 'y 112.0 'hp 900.0 'build-progress 1.0))
    #:bound-cg4-tags '(100 101)))

  ;; 108f arrival-stun filter suppresses intents on stunned tags and expires cleanly at loop + 108
  (define stun-ht (make-hasheqv (list (cons 400 6108) (cons 401 6108))))
  (define move-cmd
    (fp2:make-intent-cmd #:source 'tactical-viewport #:priority 1 #:squad-or-group-id 'main-army
                         #:unit-tags '(400 401 402) #:ability-id 16 #:target-kind 'point #:target-x 90.0 #:target-y 90.0))
  (define move-stun-only
    (fp2:make-intent-cmd #:source 'tactical-viewport #:priority 1 #:squad-or-group-id 'main-army
                         #:unit-tags '(400 401) #:ability-id 16 #:target-kind 'point #:target-x 90.0 #:target-y 90.0))
  (define filtered-mid (filter-intents-by-recall-stun (list move-cmd move-stun-only) stun-ht 6050))
  (check-equal? (length filtered-mid) 1)
  (check-equal? (fp2:intent-cmd-unit-tags (car filtered-mid)) '(402))
  (define filtered-after (filter-intents-by-recall-stun (list move-stun-only) stun-ht 6108))
  (check-equal? (length filtered-after) 1)
  (check-equal? (fp2:intent-cmd-unit-tags (car filtered-after)) '(400 401)))

;; -----------------------------------------------------------------------------
;; (b) Combat Tank Hallucinations Stay in 'main-army vs Flyer/Out-of-Combat Recon
;; -----------------------------------------------------------------------------
(test-case "Restrict recon-scout hallucination capture to flyers and out-of-combat probe/stalker"
  (define h-phoenix (hash 'id 501 'type 'phoenix 'x 80.0 'y 80.0 'hp 120.0 'shield 60.0 'is-hallucination #t 'flying? #t))
  (define h-archon  (hash 'id 502 'type 'archon  'x 80.0 'y 80.0 'hp 10.0  'shield 350.0 'is-hallucination #t 'energy 50.0))
  (define h-zealot  (hash 'id 503 'type 'zealot  'x 80.0 'y 80.0 'hp 100.0 'shield 50.0  'is-hallucination #t))
  (define h-stalker (hash 'id 504 'type 'stalker 'x 80.0 'y 80.0 'hp 80.0  'shield 80.0  'is-hallucination #t))
  (define near-enemy (list (hash 'id 801 'type 'stalker 'x 90.0 'y 80.0 'hp 80.0 'shield 80.0)))

  ;; Out of combat (0 enemies in 18t): Phoenix & Stalker -> recon-scout; Archon & Zealot -> main-army (#f)
  (check-true  (hallucination-recon-scout-unit? h-phoenix '()))
  (check-true  (hallucination-recon-scout-unit? h-stalker '()))
  (check-false (hallucination-recon-scout-unit? h-archon '()))
  (check-false (hallucination-recon-scout-unit? h-zealot '()))

  ;; In combat (enemy at 10t <= 18t): Phoenix still recon-scout; Stalker, Archon, Zealot -> combat (#f)
  (check-true  (hallucination-recon-scout-unit? h-phoenix near-enemy))
  (check-false (hallucination-recon-scout-unit? h-stalker near-enemy))
  (check-false (hallucination-recon-scout-unit? h-archon near-enemy))

  (define prepped (prepare-ally-units-for-tactics (list h-phoenix h-archon h-zealot h-stalker) near-enemy))
  (define by-id (for/hasheqv ([u (in-list prepped)]) (values (hash-ref u 'id) u)))
  (check-true  (eq? (hash-ref (hash-ref by-id 501) 'is-hallucination #f) #t))
  (check-false (eq? (hash-ref (hash-ref by-id 502) 'is-hallucination #f) #t))
  (check-equal? (hash-ref (hash-ref by-id 502) 'energy -1.0) 0.0)
  (check-false (eq? (hash-ref (hash-ref by-id 503) 'is-hallucination #f) #t))
  (check-false (eq? (hash-ref (hash-ref by-id 504) 'is-hallucination #f) #t)))

;; -----------------------------------------------------------------------------
;; (c) Xel'Naga Watchtower (type_id = 149) CG 9 Scout Hold & Enemy Release
;; -----------------------------------------------------------------------------
(test-case "XelNaga Watchtower CG 9 light scout hold and immediate 16t enemy/crisis release"
  (define towers
    (list (hash 'id 9001 'type 'xelnaga-tower 'type-id 149 'x 75.0 'y 75.0)
          (hash 'id 9002 'type 'xelnaga-tower 'type-id 149 'x 95.0 'y 55.0)
          (hash 'id 9003 'type 'xelnaga-tower 'type-id 149 'x 55.0 'y 95.0)))
  ;; 6 Siege Tanks (18 supply, non-eligible heavy tech) + 2 Marines (eligible fast light ground)
  (define terran-army
    (append
     (for/list ([i (in-range 6)])
       (hash 'id (+ 600 i) 'type 'siege-tank 'x 60.0 'y 60.0 'hp 175.0 'build-progress 1.0))
     (list (hash 'id 650 'type 'marine 'x 62.0 'y 62.0 'hp 45.0 'build-progress 1.0)
           (hash 'id 651 'type 'marine 'x 63.0 'y 61.0 'hp 45.0 'build-progress 1.0))))

  ;; Pre-2:00 (< 2688f): 0 scouts assigned
  (define-values (pre-ht pre-mvs)
    (evaluate-xelnaga-watchtower-scout-holds
     #:loop 2000 #:base-x 32.0 #:base-y 32.0 #:enemy-x 168.0 #:enemy-y 168.0
     #:neutral-units towers #:ally-units terran-army #:enemy-units '()))
  (check-equal? (hash-count pre-ht) 0)
  (check-true (null? pre-mvs))

  ;; At 2:15 (3000f), >= 12 supply, 0 enemies in 20t -> assigns only Marines (650, 651), capped at <= 2 towers
  (define-values (hold-ht hold-mvs)
    (evaluate-xelnaga-watchtower-scout-holds
     #:loop 3000 #:base-x 32.0 #:base-y 32.0 #:enemy-x 168.0 #:enemy-y 168.0
     #:neutral-units towers #:ally-units terran-army #:enemy-units '()))
  (check-equal? (hash-count hold-ht) 2)
  (check-equal? (sort (hash-keys hold-ht) <) '(650 651))
  (check-equal? (length hold-mvs) 2)

  ;; Enemy enters within 16t of tower #1 (75, 75) on a 2-tower map -> Marine at (75, 75) released immediately!
  (define two-towers (take towers 2))
  (define-values (rel-ht _rel-mvs)
    (evaluate-xelnaga-watchtower-scout-holds
     #:loop 3100 #:base-x 32.0 #:base-y 32.0 #:enemy-x 168.0 #:enemy-y 168.0
     #:neutral-units two-towers #:ally-units terran-army
     #:enemy-units (list (hash 'id 999 'type 'stalker 'x 78.0 'y 78.0 'hp 80.0 'shield 80.0))
     #:existing-assignments hold-ht))
  (check-equal? (hash-count rel-ht) 1)

  ;; Global crisis defense releases all Watchtower scouts immediately
  (define-values (crisis-ht _crisis-mvs)
    (evaluate-xelnaga-watchtower-scout-holds
     #:loop 3150 #:base-x 32.0 #:base-y 32.0 #:enemy-x 168.0 #:enemy-y 168.0
     #:neutral-units towers #:ally-units terran-army #:enemy-units '()
     #:crisis-defense? #t #:existing-assignments hold-ht))
  (check-equal? (hash-count crisis-ht) 0))

;; -----------------------------------------------------------------------------
;; (d) Zerg Spine (1725 -> Move 16 -> 1729) & Spore (1727 -> Move 16 -> 1731)
;; -----------------------------------------------------------------------------
(test-case "Zerg Spine (1725 -> 16 -> 1729) and Spore (1727 -> 16 -> 1731) 3-stage state machine"
  (define zerg-ths
    (list (hash 'id 701 'type 'lair     'x 40.0 'y 40.0 'hp 2000.0 'build-progress 1.0)
          (hash 'id 702 'type 'hatchery 'x 60.0 'y 45.0 'hp 1500.0 'build-progress 1.0)
          (hash 'id 703 'type 'hatchery 'x 88.0 'y 68.0 'hp 1500.0 'build-progress 1.0)))
  (define main-spine
    (hash 'id 710 'type 'spine-crawler 'x 44.0 'y 43.0 'hp 300.0 'build-progress 1.0))
  (define creep-grids
    (hash 'creep-ref (lambda (_x _y) 1)
          'placement-ref (lambda (_x _y) 1)
          'pathing-ref (lambda (_x _y) 1)))

  ;; A rooted town hall can block its center and the two inner rings.
  (define (try-pad approach)
    (define distances (make-vector (* 100 100) #f))
    (when approach (vector-set! distances (+ approach (* 68 100)) 550))
    (evaluate-zerg-crawler-reposition
     #:loop 6000 #:base-x 40.0 #:base-y 40.0 #:nat-x 60.0 #:nat-y 45.0
     #:enemy-x 160.0 #:enemy-y 160.0 #:spm 24.0
     #:ally-bldgs (cons main-spine zerg-ths)
     #:map-grids (hash-set creep-grids 'our-ground-bfs
                           (hash 'width 100 'height 100 'dists distances))))
  (check-false (try-pad #f))
  (check-false (try-pad 92))
  (check-equal? (zerg-crawler-reposition-decision-stage (try-pad 91)) 'uproot)

  ;; Stage 1: Surplus Main Spine -> Uproot 1725 (P3, salience 0.40)
  (define s1
    (evaluate-zerg-crawler-reposition
     #:loop 6000 #:base-x 40.0 #:base-y 40.0 #:nat-x 60.0 #:nat-y 45.0
     #:enemy-x 160.0 #:enemy-y 160.0 #:spm 24.0
     #:ally-bldgs (cons main-spine zerg-ths) #:map-grids creep-grids))
  (check-true (zerg-crawler-reposition-decision? s1))
  (check-equal? (zerg-crawler-reposition-decision-stage s1) 'uproot)
  (check-equal? (zerg-crawler-reposition-decision-crawler-tag s1) 710)
  (check-equal? (zerg-crawler-reposition-decision-ability-id s1) 1725)
  (check-equal? (zerg-crawler-reposition-decision-priority s1) 3)

  ;; Stage 2: Uprooted Spine in transit (> 3.5t from 3rd) -> Move 16 (at most 1 uprooted even if Main has another Spine!)
  (define up-spine-mid
    (hash 'id 710 'type 'spine-crawler-uprooted 'x 66.0 'y 55.0 'hp 300.0 'build-progress 1.0))
  (define extra-main-spine
    (hash 'id 711 'type 'spine-crawler 'x 42.0 'y 44.0 'hp 300.0 'build-progress 1.0))
  (define up-ht (make-hasheqv (list (cons 710 (vector 6000 -1000 88.0 68.0)))))
  (define s2
    (evaluate-zerg-crawler-reposition
     #:loop 6060 #:base-x 40.0 #:base-y 40.0 #:nat-x 60.0 #:nat-y 45.0
     #:enemy-x 160.0 #:enemy-y 160.0 #:spm 24.0
     #:ally-bldgs (append (list up-spine-mid extra-main-spine) zerg-ths)
     #:map-grids creep-grids #:uproot-state-ht up-ht))
  (check-true (zerg-crawler-reposition-decision? s2))
  (check-equal? (zerg-crawler-reposition-decision-stage s2) 'transit)
  (check-equal? (zerg-crawler-reposition-decision-crawler-tag s2) 710)
  (check-equal? (zerg-crawler-reposition-decision-ability-id s2) 16)
  (define rx (zerg-crawler-reposition-decision-target-x s2))
  (define ry (zerg-crawler-reposition-decision-target-y s2))

  ;; Stage 3: Uprooted Spine arrives <= 3.5t of (rx, ry) -> Root 1729 (P2, salience 0.65)
  (define up-spine-near
    (hash 'id 710 'type 'spine-crawler-uprooted 'x (- rx 1.5) 'y (- ry 1.0) 'hp 300.0 'build-progress 1.0))
  (define s3
    (evaluate-zerg-crawler-reposition
     #:loop 6200 #:base-x 40.0 #:base-y 40.0 #:nat-x 60.0 #:nat-y 45.0
     #:enemy-x 160.0 #:enemy-y 160.0 #:spm 24.0
     #:ally-bldgs (cons up-spine-near zerg-ths)
     #:map-grids creep-grids #:uproot-state-ht up-ht))
  (check-true (zerg-crawler-reposition-decision? s3))
  (check-equal? (zerg-crawler-reposition-decision-stage s3) 'root)
  (check-equal? (zerg-crawler-reposition-decision-ability-id s3) 1729)
  (check-equal? (zerg-crawler-reposition-decision-priority s3) 2)

  ;; Emergency Root: enemy enters <= 12t of uprooted Spine mid-transit -> immediate 1729 root!
  (define s-emerg
    (evaluate-zerg-crawler-reposition
     #:loop 6080 #:base-x 40.0 #:base-y 40.0 #:nat-x 60.0 #:nat-y 45.0
     #:enemy-x 160.0 #:enemy-y 160.0 #:spm 24.0
     #:ally-bldgs (cons up-spine-mid zerg-ths)
     #:enemy-units (list (hash 'id 888 'type 'zergling 'x 70.0 'y 58.0 'hp 35.0))
     #:map-grids creep-grids #:uproot-state-ht up-ht))
  (check-true (zerg-crawler-reposition-decision? s-emerg))
  (check-equal? (zerg-crawler-reposition-decision-stage s-emerg) 'emergency-root)
  (check-equal? (zerg-crawler-reposition-decision-ability-id s-emerg) 1729)

  ;; Spore full cycle: 2 Spores in Main + 2 Spines already at 3rd + 0 Spores at 3rd -> 1727 -> 16 -> 1731
  (define fwd-spines
    (list (hash 'id 720 'type 'spine-crawler 'x 93.0 'y 72.0 'hp 300.0 'build-progress 1.0)
          (hash 'id 721 'type 'spine-crawler 'x 91.0 'y 74.0 'hp 300.0 'build-progress 1.0)))
  (define main-spores
    (list (hash 'id 730 'type 'spore-crawler 'x 36.0 'y 38.0 'hp 400.0 'build-progress 1.0)
          (hash 'id 731 'type 'spore-crawler 'x 38.0 'y 36.0 'hp 400.0 'build-progress 1.0)))
  (define sp1
    (evaluate-zerg-crawler-reposition
     #:loop 6500 #:base-x 40.0 #:base-y 40.0 #:nat-x 60.0 #:nat-y 45.0
     #:enemy-x 160.0 #:enemy-y 160.0 #:spm 24.0
     #:ally-bldgs (append main-spores fwd-spines zerg-ths) #:map-grids creep-grids))
  (check-true (zerg-crawler-reposition-decision? sp1))
  (check-equal? (zerg-crawler-reposition-decision-stage sp1) 'uproot)
  (check-equal? (zerg-crawler-reposition-decision-ability-id sp1) 1727)

  (define up-spore-near
    (hash 'id 730 'type 'spore-crawler-uprooted 'x 84.0 'y 65.0 'hp 400.0 'build-progress 1.0))
  (define sp3
    (evaluate-zerg-crawler-reposition
     #:loop 6700 #:base-x 40.0 #:base-y 40.0 #:nat-x 60.0 #:nat-y 45.0
     #:enemy-x 160.0 #:enemy-y 160.0 #:spm 24.0
     #:ally-bldgs (append (list up-spore-near) fwd-spines zerg-ths) #:map-grids creep-grids))
  (check-true (zerg-crawler-reposition-decision? sp3))
  (check-equal? (zerg-crawler-reposition-decision-stage sp3) 'root)
  (check-equal? (zerg-crawler-reposition-decision-ability-id sp3) 1731))

;; -----------------------------------------------------------------------------
;; (e) Transitive Module Graph Check: Zero Load of Pruned Dead Modules
;; -----------------------------------------------------------------------------
(test-case "bot-runtime.rkt and build-aiarena-zip.rkt decouple dead Loop 1..98 modules"
  (define rt-path (simplify-path (build-path REPO-ROOT "lib" "bot-runtime.rkt")))
  (define loaded-paths (mutable-set))
  (parameterize ([current-namespace (make-base-namespace)])
    (define orig-res (current-module-name-resolver))
    (current-module-name-resolver
     (case-lambda
       [(mod ns) (orig-res mod ns)]
       [(mod rel stx load?)
        (define rmp (orig-res mod rel stx load?))
        (define nm (resolved-module-path-name rmp))
        (when (path? nm)
          (set-add! loaded-paths (path->string (simplify-path nm))))
        rmp]))
    (dynamic-require rt-path #f))

  (define forbidden-suffixes
    '("lib/plan-sim.rkt"
      "lib/tactics-sim.rkt"
      "lib/tactics/arena-minimax.rkt"
      "lib/plan/situational-counter.rkt"
      "lib/plan/multitask-harass-and-proxy.rkt"
      "lib/plan/creep-and-changeling.rkt"
      "lib/plan/static-defense.rkt"
      "lib/plan/terran-addon-swap.rkt"
      "lib/plan/map-elements-and-experiments.rkt"
      "lib/tactics/stealth-shimmer-response.rkt"))

  (for ([suf (in-list forbidden-suffixes)])
    (check-false
     (for/or ([lp (in-set loaded-paths)])
       (string-suffix? lp suf))
     (format "Expected 0 transitive load of ~a in bot-runtime.rkt" suf))
    (check-not-false
     (member suf PRUNED-DEAD-RUNTIME-MODULES)
     (format "Expected ~a in PRUNED-DEAD-RUNTIME-MODULES" suf))))

;; -----------------------------------------------------------------------------
;; (f) End-to-End step-live-bot-runtime! Wiring Check (Recall + Hallucinations)
;; -----------------------------------------------------------------------------
(test-case "End-to-end step-live-bot-runtime! Recall wire confirmation and combat hallucination squad routing"
  (define rt (make-live-bot-runtime #:race 'Protoss))
  (define nx (hash 'id 100 'type 'nexus 'x 40.0 'y 40.0 'energy 75.0 'build-progress 1.0 'hp 1000.0 'shield 1000.0))
  (define allies
    (list (hash 'id 201 'type 'immortal 'x 120.0 'y 120.0 'hp 200.0 'shield 100.0 'build-progress 1.0)
          (hash 'id 202 'type 'immortal 'x 121.0 'y 120.0 'hp 200.0 'shield 100.0 'build-progress 1.0)
          (hash 'id 203 'type 'immortal 'x 120.0 'y 121.0 'hp 200.0 'shield 100.0 'build-progress 1.0)
          (hash 'id 204 'type 'immortal 'x 119.0 'y 120.0 'hp 200.0 'shield 100.0 'build-progress 1.0)
          ;; No unit center can cover all five. The edge unit still fits
          ;; when the target moves into the gap between the two groups.
          (hash 'id 205 'type 'immortal 'x 124.5 'y 120.0 'hp 200.0 'shield 100.0 'build-progress 1.0)
          (hash 'id 210 'type 'archon   'x 120.5 'y 120.5 'hp 10.0  'shield 350.0 'build-progress 1.0 'is-hallucination #t)
          (hash 'id 211 'type 'phoenix  'x 120.0 'y 120.0 'hp 120.0 'shield 60.0  'build-progress 1.0 'is-hallucination #t 'flying? #t)
          (hash 'id 212 'type 'archon   'x 110.0 'y 120.0 'hp 10.0  'shield 350.0 'build-progress 1.0 'is-hallucination #t)))
  (define enemies
    (for/list ([i (in-range 10)])
      (hash 'id (+ 900 i) 'type 'colossus 'x (+ 126.0 (* 0.4 i)) 'y 121.0 'hp 200.0 'shield 150.0)))
  (define recall-fired? #f)
  ;; Opening frames bind home Nexus 100 into CG 4 while camera starts on Main (40, 40)
  (for ([init-fr (in-list '(0 4 8 12))])
    (step-live-bot-runtime!
     rt
     (hash 'frame init-fr 'race 'Protoss 'enemy-race 'Protoss
           'minerals 50 'gas 0 'supply-used 12 'supply-cap 15
           'base-x 40.0 'base-y 40.0 'natural-x 58.0 'natural-y 44.0
           'enemy-x 160.0 'enemy-y 160.0
           'ally-buildings (list nx) 'ally-units '()
           'enemy-units '() 'enemy-buildings '())))
  (for ([step-idx (in-range 12)])
    (define fr (+ 5000 (* step-idx 4)))
    (define res
      (step-live-bot-runtime!
       rt
       (hash 'frame fr 'race 'Protoss 'enemy-race 'Protoss
             'minerals 100 'gas 50 'supply-used 40 'supply-cap 54
             'base-x 40.0 'base-y 40.0 'natural-x 58.0 'natural-y 44.0
             'enemy-x 160.0 'enemy-y 160.0
             'ally-buildings (list nx)
             'ally-units allies
             'enemy-units enemies
             'enemy-buildings '())))
    (define acts (hash-ref res 'actions '()))
    (when (ormap (lambda (a) (and (list? a) (>= (length a) 3) (eq? (car a) 'cast-spell) (eq? (third a) 'mass-recall))) acts)
      (set! recall-fired? #t)))
  (check-true recall-fired? "Expected Nexus 100 to emit mass-recall (3757)")
  (define l2s (rt-l2-scratch rt))
  (define cast-loop (hash-ref l2s 'v2-last-nexus-recall-loop -1))
  (check-true (>= cast-loop 5000))
  (define stun-ht (hash-ref l2s 'v2-active-recall-stun-until-by-tag (hasheqv)))
  ;; The cast reserves every passenger in the disc, including the two
  ;; hallucinations inside it. The distant Archon remains free to move.
  (check-equal? (sort (hash-keys stun-ht) <) '(201 202 203 204 205 210 211))
  (for ([until (in-hash-values stun-ht)])
    (check-equal? until (+ cast-loop 108)))
  ;; Only real units contribute to the decision to cast and its target.
  (define (plan units)
    (evaluate-protoss-nexus-strategic-recall
     #:loop 5000 #:base-x 40.0 #:base-y 40.0 #:ally-bldgs (list nx)
     #:ally-units units #:enemy-units enemies #:bound-cg4-tags '(100)))
  (define planned (plan allies))
  (check-equal? planned (plan (filter (lambda (u) (not (hash-ref u 'is-hallucination #f))) allies)))
  (check-equal? (sort (nexus-recall-decision-captured-tags planned) <) '(201 202 203 204 205))
  (check-equal? (nexus-recall-decision-captured-supply planned) 20.0)
  ;; A Nova near the shifted center leaves the original cast available.
  (define nova (hash 'id 777 'type 'disruptor-phased 'type-id 733 'x 135.0 'y 120.0 'hp 1.0))
  (define guarded (plan (cons nova allies)))
  (check-equal? (sort (nexus-recall-decision-captured-tags guarded) <) '(201 202 203 204)))

(test-case "End-to-end step-live-bot-runtime! Zerg Spine uproot (1725) and XelNaga Watchtower scout hold"
  (define rt (make-live-bot-runtime #:race 'Zerg))
  (define zerg-bldgs
    (list (hash 'id 701 'type 'lair          'x 40.0 'y 40.0 'hp 2000.0 'build-progress 1.0)
          (hash 'id 702 'type 'hatchery      'x 60.0 'y 45.0 'hp 1500.0 'build-progress 1.0)
          (hash 'id 703 'type 'hatchery      'x 88.0 'y 68.0 'hp 1500.0 'build-progress 1.0)
          (hash 'id 710 'type 'spine-crawler 'x 44.0 'y 43.0 'hp 300.0  'build-progress 1.0)))
  (define zerg-allies
    (for/list ([i (in-range 28)])
      (hash 'id (+ 800 i) 'type 'zergling 'x (+ 62.0 (* 0.2 i)) 'y 52.0 'hp 35.0 'build-progress 1.0)))
  (define tower (list (hash 'id 9001 'type 'xelnaga-tower 'type-id 149 'x 74.0 'y 60.0)))
  (define uproot-emitted? #f)
  (for ([step-idx (in-range 10)])
    (define fr (+ 6000 (* step-idx 4)))
    (define res
      (step-live-bot-runtime!
       rt
       (hash 'frame fr 'race 'Zerg 'enemy-race 'Terran
             'minerals 100 'gas 50 'supply-used 44 'supply-cap 66
             'base-x 40.0 'base-y 40.0 'natural-x 60.0 'natural-y 45.0 'third-x 88.0 'third-y 68.0
             'enemy-x 160.0 'enemy-y 160.0
             'ally-buildings zerg-bldgs
             'ally-units zerg-allies
             'neutral-units tower
             'enemy-units '()
             'enemy-buildings '())))
    (define acts (hash-ref res 'actions '()))
    (when (ormap (lambda (a) (and (list? a) (>= (length a) 3) (eq? (car a) 'cast-spell) (eq? (third a) 'spine-crawler-uproot))) acts)
      (set! uproot-emitted? #t)))
  (check-true uproot-emitted? "Expected surplus Main Spine 710 to emit spine-crawler-uproot (1725)")
  (define wt-ht (hash-ref (rt-l2-scratch rt) 'v2-watchtower-scouts-ht (hasheqv)))
  (check-equal? (hash-count wt-ht) 1))


