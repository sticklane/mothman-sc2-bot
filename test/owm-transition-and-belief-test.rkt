#lang racket/base

;; =============================================================================
;; Bilateral State-Transition Graph, Zerg Harvester Drain, Scouting Worker
;; Snapshot Dedup & Learned Opponent-State Belief Suite
;; (`test/owm-transition-and-belief-test.rkt`)
;; =============================================================================

(require racket/list
         racket/math
         racket/set
         "../builds/schema.rkt"
         "../builds/registry.rkt"
         "../lib/opponent-world-model.rkt"
         "../lib/sc2-tech-graph.rkt"
         "../lib/neural/owm-state-net.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/macro/macro-types.rkt"
         "../lib/macro/resource-ledger.rkt"
         "../lib/macro/bo-executor.rkt"
         "../lib/macro/worker-and-expand-governor.rkt")

(define pass-count 0)
(define fail-msgs '())

(define (check-true! ok? msg)
  (if ok?
      (set! pass-count (add1 pass-count))
      (begin
        (printf "  [FAIL] ~a\n" msg)
        (set! fail-msgs (cons msg fail-msgs)))))

(define (check-eq! a b msg)
  (check-true! (equal? a b)
               (format "~a (got ~s, expected ~s)" msg a b)))

(define (check-approx! a b eps msg)
  (check-true! (<= (abs (- (exact->inexact a) (exact->inexact b))) eps)
               (format "~a (got ~a vs ~a, eps=~a)" msg a b eps)))

(define (mk-obs frame
                #:our-race [our-race 'Zerg]
                #:enemy-race [enemy-race 'Terran]
                #:ally-units [ally-units '()]
                #:ally-buildings [ally-buildings '()]
                #:enemy-units [enemy-units '()]
                #:enemy-buildings [enemy-buildings '()]
                #:dead-tags [dead-tags '()]
                #:our-workers [our-workers #f]
                #:our-bases [our-bases #f]
                #:our-army-val-weighted [our-army-val #f]
                #:scouted-main? [scouted-main? #f])
  (define ht0
    (hasheq 'frame frame
            'our-race our-race
            'enemy-race enemy-race
            'base-x 32.0 'base-y 32.0
            'natural-x 50.0 'natural-y 32.0
            'enemy-x 160.0 'enemy-y 160.0
            'enemy-exp-x 140.0 'enemy-exp-y 144.0
            'enemy-third-x 118.0 'enemy-third-y 152.0
            'ally-units ally-units
            'ally-buildings ally-buildings
            'enemy-units enemy-units
            'enemy-buildings enemy-buildings
            'dead-unit-tags dead-tags
            'scouted-enemy-main? scouted-main?))
  (define ht1 (if our-workers (hash-set ht0 'our-workers our-workers) ht0))
  (define ht2 (if our-bases (hash-set ht1 'our-bases our-bases) ht1))
  (if our-army-val (hash-set ht2 'our-army-val-weighted our-army-val) ht2))

;; -----------------------------------------------------------------------------
;; 1. Zerg Morph Cocoons Excluded from Free Summons & Cumulative Valuation
;; -----------------------------------------------------------------------------
(printf "[1/9] Zerg morph cocoons vs free summons & cumulative valuation...\n")
(let ()
  (for ([csym (in-list '(baneling-cocoon ravager-cocoon lurker-egg lurker-mp-egg
                         brood-lord-cocoon overlord-cocoon transport-overlord-cocoon))])
    (check-true! (not (free-summon-unit-sym? csym))
                 (format "cocoon ~a is NOT a free summon" csym)))
  (for ([ssym (in-list '(locust-mp broodling interceptor auto-turret changeling-zealot mule egg))])
    (check-true! (free-summon-unit-sym? ssym)
                 (format "~a remains a true free summon" ssym)))

  (define owm (make-opponent-world-model 'Zerg))
  (step-opponent-world-model!
   owm
   (mk-obs 2400 #:our-race 'Terran #:enemy-race 'Zerg
           #:enemy-units
           (list (hasheq 'id 101 'type 'zergling                  'x 130.0 'y 130.0 'hp 35)
                 (hasheq 'id 102 'type 'baneling-cocoon           'x 131.0 'y 130.0 'hp 50  'burrowed? #t)
                 (hasheq 'id 103 'type 'ravager-cocoon            'x 132.0 'y 130.0 'hp 100)
                 (hasheq 'id 104 'type 'lurker-mp-egg             'x 133.0 'y 130.0 'hp 200)
                 (hasheq 'id 105 'type 'brood-lord-cocoon         'x 134.0 'y 130.0 'hp 225)
                 (hasheq 'id 106 'type 'overlord-cocoon           'x 135.0 'y 130.0 'hp 200)
                 (hasheq 'id 107 'type 'transport-overlord-cocoon 'x 136.0 'y 130.0 'hp 200))))
  (define ku (opponent-world-model-known-units owm))
  (define (cost-pair tid)
    (define r (hash-ref ku tid))
    (cons (tracked-enemy-unit-min-cost r) (tracked-enemy-unit-gas-cost r)))
  (check-eq! (cost-pair 101) '(25 . 0)    "individual zergling = 25M/0G")
  (check-eq! (cost-pair 102) '(50 . 25)   "baneling-cocoon = 50M/25G")
  (check-eq! (cost-pair 103) '(100 . 100) "ravager-cocoon = 100M/100G")
  (check-eq! (cost-pair 104) '(150 . 150) "lurker-mp-egg = 150M/150G")
  (check-eq! (cost-pair 105) '(300 . 250) "brood-lord-cocoon = 300M/250G")
  (check-eq! (cost-pair 106) '(150 . 50)  "overlord-cocoon = 150M/50G")
  (check-eq! (cost-pair 107) '(125 . 25)  "transport-overlord-cocoon = 125M/25G")
  (check-true! (not (set-member? (opponent-world-model-observed-upgrades-set owm) 'burrow))
               "morphing cocoon with burrowed flag does not trigger false burrow upgrade"))

;; -----------------------------------------------------------------------------
;; 2. Bilateral `Drone -> Structure` Foundations (Friendly & Enemy)
;; -----------------------------------------------------------------------------
(printf "[2/9] Bilateral Drone -> Zerg foundation morphs vs genuine Drone kills...\n")
(let ()
  (define owm (make-opponent-world-model 'Zerg))
  (define ally-drones
    (list (hasheq 'id 201 'type 'drone 'x 50.0 'y 32.0 'hp 40)
          (hasheq 'id 202 'type 'drone 'x 36.0 'y 36.0 'hp 40)
          (hasheq 'id 203 'type 'drone 'x 38.0 'y 30.0 'hp 40)
          (hasheq 'id 204 'type 'drone 'x 46.0 'y 34.0 'hp 40)
          (hasheq 'id 205 'type 'drone 'x 48.0 'y 34.0 'hp 40)
          (hasheq 'id 206 'type 'drone 'x 90.0 'y 90.0 'hp 40)))
  (define enemy-drones
    (list (hasheq 'id 301 'type 'drone 'x 140.0 'y 144.0 'hp 40)
          (hasheq 'id 302 'type 'drone 'x 156.0 'y 164.0 'hp 40)
          (hasheq 'id 303 'type 'drone 'x 154.0 'y 156.0 'hp 40)
          (hasheq 'id 304 'type 'drone 'x 144.0 'y 146.0 'hp 40)
          (hasheq 'id 305 'type 'drone 'x 146.0 'y 146.0 'hp 40)
          (hasheq 'id 306 'type 'drone 'x 100.0 'y 100.0 'hp 40)))
  (step-opponent-world-model!
   owm
   (mk-obs 1800 #:our-race 'Zerg #:enemy-race 'Zerg
           #:ally-units ally-drones
           #:enemy-units enemy-drones))

  ;; Step +16f: 5 Drones on each side morph into Hatchery/Extractor/Pool/Spine/Spore;
  ;; the 6th distant Drone on each side (`206` and `306`) is genuinely killed in combat!
  (define s2
    (step-opponent-world-model!
     owm
     (mk-obs 1816 #:our-race 'Zerg #:enemy-race 'Zerg
             #:ally-buildings
             (list (hasheq 'id 211 'type 'hatchery      'x 50.5 'y 32.0 'hp 200 'build-progress 0.05)
                   (hasheq 'id 212 'type 'extractor     'x 36.0 'y 36.2 'hp 100 'build-progress 0.10)
                   (hasheq 'id 213 'type 'spawning-pool 'x 38.2 'y 30.0 'hp 150 'build-progress 0.08)
                   (hasheq 'id 214 'type 'spine-crawler 'x 46.0 'y 34.1 'hp 100 'build-progress 0.12)
                   (hasheq 'id 215 'type 'spore-crawler 'x 48.0 'y 34.1 'hp 100 'build-progress 0.15))
             #:enemy-buildings
             (list (hasheq 'id 311 'type 'hatchery      'x 140.2 'y 144.0 'hp 200 'build-progress 0.05)
                   (hasheq 'id 312 'type 'extractor     'x 156.0 'y 164.2 'hp 100 'build-progress 0.10)
                   (hasheq 'id 313 'type 'spawning-pool 'x 154.2 'y 156.0 'hp 150 'build-progress 0.08)
                   (hasheq 'id 314 'type 'spine-crawler 'x 144.0 'y 146.1 'hp 100 'build-progress 0.12)
                   (hasheq 'id 315 'type 'spore-crawler 'x 146.0 'y 146.1 'hp 100 'build-progress 0.15))
             #:dead-tags '(201 202 203 204 205 206 301 302 303 304 305 306))))
  (define attr (owm-bilateral-attrition s2))
  (check-eq! (hash-ref attr 'own-workers-lost) 1 "5 friendly Drone morphs absorbed; only 1 combat death")
  (check-eq! (hash-ref attr 'own-total-resources-lost) 50 "friendly lost value = 50M for 1 combat Drone")
  (check-eq! (opponent-world-summary-workers-killed s2) 1 "5 enemy Drone morphs absorbed; only 1 combat kill")
  (check-eq! (opponent-world-summary-destroyed-min s2) 50 "enemy destroyed min = 50M for 1 combat Drone")
  (check-eq! (hash-ref attr 'enemy-total-resources-lost) 50 "enemy total lost = 50M"))

;; -----------------------------------------------------------------------------
;; 3. Bilateral `2x HT/DT -> Archon` Merges (Friendly & Enemy)
;; -----------------------------------------------------------------------------
(printf "[3/9] Bilateral 2x HT/DT -> Archon merges & carried Archon valuation...\n")
(let ()
  (define owm (make-opponent-world-model 'Protoss))
  (step-opponent-world-model!
   owm
   (mk-obs 4000 #:our-race 'Protoss #:enemy-race 'Protoss
           #:ally-units
           (list (hasheq 'id 401 'type 'high-templar 'x 40.0 'y 40.0 'hp 40)
                 (hasheq 'id 402 'type 'high-templar 'x 41.0 'y 40.0 'hp 40)
                 (hasheq 'id 403 'type 'dark-templar 'x 46.0 'y 40.0 'hp 40)
                 (hasheq 'id 404 'type 'dark-templar 'x 47.0 'y 40.0 'hp 40)
                 (hasheq 'id 405 'type 'high-templar 'x 52.0 'y 40.0 'hp 40)
                 (hasheq 'id 406 'type 'dark-templar 'x 53.0 'y 40.0 'hp 40))
           #:enemy-units
           (list (hasheq 'id 501 'type 'high-templar 'x 130.0 'y 130.0 'hp 40)
                 (hasheq 'id 502 'type 'high-templar 'x 131.0 'y 130.0 'hp 40)
                 (hasheq 'id 503 'type 'dark-templar 'x 138.0 'y 130.0 'hp 40)
                 (hasheq 'id 504 'type 'dark-templar 'x 139.0 'y 130.0 'hp 40))))
  ;; Merge all Templars into Archons on both sides -> ZERO combat losses!
  (define s-merged
    (step-opponent-world-model!
     owm
     (mk-obs 4016 #:our-race 'Protoss #:enemy-race 'Protoss
             #:ally-units
             (list (hasheq 'id 411 'type 'archon 'x 40.5 'y 40.0 'hp 10 'build-progress 0.10)
                   (hasheq 'id 412 'type 'archon 'x 46.5 'y 40.0 'hp 10 'build-progress 0.10)
                   (hasheq 'id 413 'type 'archon 'x 52.5 'y 40.0 'hp 10 'build-progress 0.10))
             #:enemy-units
             (list (hasheq 'id 511 'type 'archon 'x 130.5 'y 130.0 'hp 10 'build-progress 0.10)
                   (hasheq 'id 512 'type 'archon 'x 138.5 'y 130.0 'hp 10 'build-progress 0.10))
             #:dead-tags '(401 402 403 404 405 406 501 502 503 504))))
  (define attr-m (owm-bilateral-attrition s-merged))
  (check-eq! (hash-ref attr-m 'own-army-val-lost) 0 "6 friendly Templars -> 3 Archons logs 0 army lost")
  (check-eq! (hash-ref attr-m 'enemy-army-val-killed) 0 "4 enemy Templars -> 2 Archons logs 0 army killed")
  (check-eq! (opponent-world-summary-destroyed-min s-merged) 0 "enemy Archon merge logs 0 destroyed min")
  (check-eq! (opponent-world-summary-destroyed-gas s-merged) 0 "enemy Archon merge logs 0 destroyed gas")

  ;; Now kill the merged Archons -> exact carried Templar costs (`400 + 500 + 450 = 1350` own, `400 + 500 = 900` enemy)!
  (define s-killed
    (step-opponent-world-model!
     owm
     (mk-obs 4080 #:our-race 'Protoss #:enemy-race 'Protoss
             #:dead-tags '(411 412 413 511 512))))
  (define attr-k (owm-bilateral-attrition s-killed))
  (check-eq! (hash-ref attr-k 'own-army-val-lost) 1350 "killed friendly Archons carry 400+500+450 = 1350")
  (check-eq! (hash-ref attr-k 'enemy-army-val-killed) 900 "killed enemy Archons carry 400+500 = 900")
  (check-eq! (opponent-world-summary-destroyed-min s-killed) 350 "killed 2xHT(100M)+2xDT(250M) = 350M")
  (check-eq! (opponent-world-summary-destroyed-gas s-killed) 550 "killed 2xHT(300G)+2xDT(250G) = 550G"))

;; -----------------------------------------------------------------------------
;; 4. Zerg Cocoons: Morph Completion (0 Losses) vs Sniped Cocoons (Full Cost)
;; -----------------------------------------------------------------------------
(printf "[4/9] Zerg cocoons morphing cleanly vs sniped cocoons at full cumulative cost...\n")
(let ()
  (define owm (make-opponent-world-model 'Zerg))
  (step-opponent-world-model!
   owm
   (mk-obs 5000 #:our-race 'Zerg #:enemy-race 'Zerg
           #:ally-units
           (list (hasheq 'id 601 'type 'roach     'x 45.0 'y 45.0 'hp 145)
                 (hasheq 'id 602 'type 'roach     'x 48.0 'y 45.0 'hp 145))
           #:enemy-units
           (list (hasheq 'id 701 'type 'roach     'x 130.0 'y 130.0 'hp 145)
                 (hasheq 'id 702 'type 'roach     'x 134.0 'y 130.0 'hp 145)
                 (hasheq 'id 703 'type 'corruptor 'x 138.0 'y 130.0 'hp 200)
                 (hasheq 'id 704 'type 'hydralisk 'x 142.0 'y 130.0 'hp 90)
                 (hasheq 'id 705 'type 'zergling  'x 146.0 'y 130.0 'hp 35))))
  ;; Step 2: Morph all into cocoons -> 0 losses!
  (define s-cocoon
    (step-opponent-world-model!
     owm
     (mk-obs 5016 #:our-race 'Zerg #:enemy-race 'Zerg
             #:ally-units
             (list (hasheq 'id 611 'type 'ravager-cocoon    'x 45.0 'y 45.0 'hp 100)
                   (hasheq 'id 612 'type 'ravager-cocoon    'x 48.0 'y 45.0 'hp 100))
             #:enemy-units
             (list (hasheq 'id 711 'type 'ravager-cocoon    'x 130.0 'y 130.0 'hp 100)
                   (hasheq 'id 712 'type 'ravager-cocoon    'x 134.0 'y 130.0 'hp 100)
                   (hasheq 'id 713 'type 'brood-lord-cocoon 'x 138.0 'y 130.0 'hp 225)
                   (hasheq 'id 714 'type 'lurker-mp-egg     'x 142.0 'y 130.0 'hp 200)
                   (hasheq 'id 715 'type 'baneling-cocoon   'x 146.0 'y 130.0 'hp 50))
             #:dead-tags '(601 602 701 702 703 704 705))))
  (check-eq! (hash-ref (owm-bilateral-attrition s-cocoon) 'own-army-val-lost) 0
             "friendly Roach -> RavagerCocoon logs 0 army lost")
  (check-eq! (hash-ref (owm-bilateral-attrition s-cocoon) 'enemy-army-val-killed) 0
             "enemy unit -> cocoon morphs log 0 army killed")

  ;; Step 3: `611` & `711` finish morphing into `ravager` (`0` losses), while
  ;; friendly `612` (`200`) and enemy `712` (`200`), `713` (`550`), `714` (`300`), `715` (`75`) are SNIPED!
  (define s-sniped
    (step-opponent-world-model!
     owm
     (mk-obs 5060 #:our-race 'Zerg #:enemy-race 'Zerg
             #:ally-units  (list (hasheq 'id 621 'type 'ravager 'x 45.0 'y 45.0 'hp 120))
             #:enemy-units (list (hasheq 'id 721 'type 'ravager 'x 130.0 'y 130.0 'hp 120))
             #:dead-tags '(611 612 711 712 713 714 715))))
  (define attr-s (owm-bilateral-attrition s-sniped))
  (check-eq! (hash-ref attr-s 'own-army-val-lost) 200
             "sniped friendly RavagerCocoon logs full 200 (100M+100G) while completed Ravager logs 0")
  (check-eq! (hash-ref attr-s 'enemy-army-val-killed) (+ 200 550 300 75)
             "sniped enemy RavagerCocoon(200)+BroodLordCocoon(550)+LurkerEgg(300)+BaneCocoon(75) = 1125")
  (check-eq! (opponent-world-summary-destroyed-min s-sniped) (+ 100 300 150 50)
             "sniped enemy cocoons log 600 cumulative destroyed minerals")
  (check-eq! (opponent-world-summary-destroyed-gas s-sniped) (+ 100 250 150 25)
             "sniped enemy cocoons log 525 cumulative destroyed gas"))

;; -----------------------------------------------------------------------------
;; 5. Unfinished Zerg Building Cancels (`25%` Cancel Fee vs `100%` Combat Kill)
;; -----------------------------------------------------------------------------
(printf "[5/9] Unfinished Zerg building cancels (25% fee, 0 tech loss) vs completed kill...\n")
(let ()
  (define owm (make-opponent-world-model 'Zerg))
  (step-opponent-world-model!
   owm
   (mk-obs 3000 #:our-race 'Zerg #:enemy-race 'Zerg
           #:ally-buildings
           (list (hasheq 'id 801 'type 'hatchery      'x 50.0 'y 32.0 'hp 600 'build-progress 0.40))
           #:enemy-buildings
           (list (hasheq 'id 851 'type 'hatchery      'x 140.0 'y 144.0 'hp 500 'build-progress 0.35)
                 (hasheq 'id 852 'type 'spawning-pool 'x 152.0 'y 156.0 'hp 400 'build-progress 0.50)
                 (hasheq 'id 853 'type 'roach-warren  'x 156.0 'y 152.0 'hp 850 'build-progress 1.0))))
  ;; Cancel `801`, `851`, `852` (emerging Drones `811`, `861`, `862`) and destroy completed `853` (no Drone)!
  (define s-cancel
    (step-opponent-world-model!
     owm
     (mk-obs 3016 #:our-race 'Zerg #:enemy-race 'Zerg
             #:ally-units  (list (hasheq 'id 811 'type 'drone 'x 50.5 'y 32.0 'hp 40))
             #:enemy-units (list (hasheq 'id 861 'type 'drone 'x 140.5 'y 144.0 'hp 40)
                                 (hasheq 'id 862 'type 'drone 'x 152.4 'y 156.0 'hp 40))
             #:dead-tags '(801 851 852 853))))
  (define attr-c (owm-bilateral-attrition s-cancel))
  (define expected-hatch-fee (exact-round (* 0.25 275))) ; 69M
  (define expected-pool-fee  (exact-round (* 0.25 200))) ; 50M
  (check-eq! (hash-ref attr-c 'own-workers-lost) 0 "friendly Hatchery cancel logs 0 workers lost")
  (check-eq! (hash-ref attr-c 'own-struct-val-lost) expected-hatch-fee
             "friendly Hatchery cancel logs 25% fee (69M), not 275M")
  (check-eq! (opponent-world-summary-workers-killed s-cancel) 0 "enemy cancels log 0 workers killed")
  (check-eq! (opponent-world-summary-destroyed-min s-cancel)
             (+ expected-hatch-fee expected-pool-fee 150)
             "enemy Hatch+Pool cancels log 69+50=119M plus destroyed RoachWarren 150M = 269M")
  (check-true! (not (set-member? (opponent-world-model-destroyed-tech-set owm) 'spawning-pool))
               "cancelled unfinished SpawningPool is NOT added to destroyed-tech")
  (check-true! (set-member? (opponent-world-model-destroyed-tech-set owm) 'roach-warren)
               "genuinely destroyed RoachWarren IS added to destroyed-tech"))

;; -----------------------------------------------------------------------------
;; 6. Mode Toggles, Identity Families & Incremental TownHall Upgrade Sunk Costs
;; -----------------------------------------------------------------------------
(printf "[6/9] Mode toggles, identity families & incremental TownHall sunk costs...\n")
(let ()
  (define owm-m (make-opponent-world-model 'Terran))
  (step-opponent-world-model!
   owm-m
   (mk-obs 3600 #:our-race 'Protoss #:enemy-race 'Terran
           #:ally-buildings (list (hasheq 'id 901 'type 'gateway 'x 36.0 'y 36.0 'hp 500 'build-progress 1.0))
           #:enemy-units    (list (hasheq 'id 911 'type 'siege-tank 'x 135.0 'y 135.0 'hp 175))
           #:enemy-buildings (list (hasheq 'id 921 'type 'barracks 'x 152.0 'y 152.0 'hp 1000 'build-progress 1.0))))
  (define s-tog
    (step-opponent-world-model!
     owm-m
     (mk-obs 3616 #:our-race 'Protoss #:enemy-race 'Terran
             #:ally-buildings (list (hasheq 'id 902 'type 'warp-gate 'x 36.0 'y 36.0 'hp 500 'build-progress 1.0))
             #:enemy-units    (list (hasheq 'id 912 'type 'siege-tank-sieged 'x 135.0 'y 135.0 'hp 175))
             #:enemy-buildings (list (hasheq 'id 922 'type 'barracks-flying 'x 152.5 'y 152.0 'hp 1000 'build-progress 1.0))
             #:dead-tags '(901 911 921))))
  (define attr-t (owm-bilateral-attrition s-tog))
  (check-eq! (hash-ref attr-t 'own-struct-val-lost) 0 "Gateway -> WarpGate logs 0 struct lost")
  (check-eq! (hash-ref attr-t 'enemy-army-val-killed) 0 "SiegeTank -> SiegeTankSieged logs 0 army killed")
  (check-eq! (hash-ref attr-t 'enemy-struct-val-destroyed) 0 "Barracks -> BarracksFlying logs 0 struct destroyed")
  (check-true! (sc2-same-identity-family? 'hatchery 'hive) "Hatchery and Hive share identity family")
  (check-true! (sc2-same-identity-family? 'command-center 'planetary-fortress) "CC and PF share identity family")
  (check-true! (sc2-same-identity-family? 'gateway 'warp-gate) "Gateway and WarpGate share identity family")

  ;; Incremental TownHall upgrade sunk costs (`Lair +150/100`, `Hive +350/250`, `PF +150/150`)
  (define (th-sunk race th-sym extra-bldgs)
    (define m (make-opponent-world-model race))
    (define s
      (step-opponent-world-model!
       m
       (mk-obs 1344 #:our-race 'Protoss #:enemy-race race
               #:enemy-buildings
               (cons (hasheq 'id 950 'type th-sym 'x 160.0 'y 160.0 'hp 1500 'build-progress 1.0)
                     extra-bldgs))))
    (cons (opponent-world-summary-sunk-tech-min s)
          (opponent-world-summary-sunk-tech-gas s)))
  (define base-z (th-sunk 'Zerg 'hatchery (list (hasheq 'id 951 'type 'spawning-pool 'x 154.0 'y 156.0 'build-progress 1.0))))
  (define lair-z (th-sunk 'Zerg 'lair     (list (hasheq 'id 951 'type 'spawning-pool 'x 154.0 'y 156.0 'build-progress 1.0))))
  (define hive-z (th-sunk 'Zerg 'hive     (list (hasheq 'id 951 'type 'spawning-pool 'x 154.0 'y 156.0 'build-progress 1.0)
                                                (hasheq 'id 952 'type 'infestation-pit 'x 150.0 'y 156.0 'build-progress 1.0))))
  (define base-t (th-sunk 'Terran 'command-center     (list (hasheq 'id 961 'type 'engineering-bay 'x 154.0 'y 156.0 'build-progress 1.0))))
  (define pf-t   (th-sunk 'Terran 'planetary-fortress (list (hasheq 'id 961 'type 'engineering-bay 'x 154.0 'y 156.0 'build-progress 1.0))))
  (check-eq! (- (car lair-z) (car base-z)) 150 "Lair adds +150M sunk tech above Hatchery")
  (check-eq! (- (cdr lair-z) (cdr base-z)) 100 "Lair adds +100G sunk tech above Hatchery")
  (check-eq! (- (car hive-z) (+ (car base-z) 100)) 350 "Hive adds +350M sunk tech above Hatchery (+100M InfestationPit)")
  (check-eq! (- (cdr hive-z) (+ (cdr base-z) 100)) 250 "Hive adds +250G sunk tech above Hatchery (+100G InfestationPit)")
  (check-eq! (- (car pf-t) (car base-t)) 150 "Planetary Fortress adds +150M sunk tech above CC")
  (check-eq! (- (cdr pf-t) (cdr base-t)) 150 "Planetary Fortress adds +150G sunk tech above CC"))

;; -----------------------------------------------------------------------------
;; 7. Enemy Zerg Harvester Drain in `integrate-opponent-economy/rates`
;; -----------------------------------------------------------------------------
(printf "[7/9] Enemy Zerg Drone -> foundation harvester dip with workers-killed = 0...\n")
(let ()
  (define morph-evs '((900 . 1) (1200 . 1) (1500 . 1) (1900 . 1) (2200 . 2)))
  (define-values (cm0 _cg0 _cu0 w0 _wb0 mr0 _gr0)
    (integrate-opponent-economy/rates 'Zerg 2464 '(0 2100) '((1100 2464 2000)) 0 '() 0 #f '()))
  (define-values (cm1 _cg1 _cu1 w1 _wb1 mr1 _gr1)
    (integrate-opponent-economy/rates 'Zerg 2464 '(0 2100) '((1100 2464 2000)) 0 '() 0 #f morph-evs))
  (define-values (_cm2 _cg2 _cu2 w-regrown _wb2 _mr2 _gr2)
    (integrate-opponent-economy/rates 'Zerg 6000 '(0 2100) '((1100 6000 1400)) 0 '() 0 #f morph-evs))
  (check-true! (<= (+ w1 3) w0)
               (format "6 Zerg building morphs dip active Drones (~a vs ~a)" w1 w0))
  (check-true! (< mr1 mr0)
               (format "Zerg building wave dips instantaneous mineral rate (~a vs ~a)" mr1 mr0))
  (check-true! (< cm1 cm0)
               (format "Zerg building wave lowers cumulative minerals (~a vs ~a)" cm1 cm0))
  (check-true! (> w-regrown (+ w1 12))
               (format "Zerg Larva rebuild regrows active Drones afterward (~a > ~a + 12)" w-regrown w1))

  ;; End-to-end `step-opponent-world-model!` check: `workers-killed` stays strictly 0!
  (define owm-z0 (make-opponent-world-model 'Zerg))
  (define owm-z6 (make-opponent-world-model 'Zerg))
  (define s-z0
    (step-opponent-world-model!
     owm-z0
     (mk-obs 2688 #:our-race 'Terran #:enemy-race 'Zerg
             #:enemy-buildings
             (list (hasheq 'id 1001 'type 'hatchery 'x 160.0 'y 160.0 'build-progress 1.0)))))
  (define s-z6
    (step-opponent-world-model!
     owm-z6
     (mk-obs 2688 #:our-race 'Terran #:enemy-race 'Zerg
             #:enemy-buildings
             (list (hasheq 'id 1001 'type 'hatchery      'x 160.0 'y 160.0 'build-progress 1.0)
                   (hasheq 'id 1002 'type 'hatchery      'x 140.0 'y 144.0 'build-progress 0.50)
                   (hasheq 'id 1003 'type 'extractor     'x 156.0 'y 164.0 'build-progress 1.0)
                   (hasheq 'id 1004 'type 'extractor     'x 164.0 'y 156.0 'build-progress 1.0)
                   (hasheq 'id 1005 'type 'spawning-pool 'x 152.0 'y 156.0 'build-progress 1.0)
                   (hasheq 'id 1006 'type 'roach-warren  'x 150.0 'y 152.0 'build-progress 0.80)
                   (hasheq 'id 1007 'type 'spine-crawler 'x 142.0 'y 146.0 'build-progress 0.60)))))
  (check-true! (< (opponent-world-summary-estimated-workers s-z6)
                  (opponent-world-summary-estimated-workers s-z0))
               "6 Zerg structures dip estimated-workers in step-opponent-world-model!")
  (check-eq! (opponent-world-summary-workers-killed s-z6) 0
             "Zerg Drone->foundation drain keeps workers-killed strictly 0"))

;; -----------------------------------------------------------------------------
;; 8. Single Scouting Probe Snapshot Tag-Churn (#5178442) vs 5 Rushing Probes
;; -----------------------------------------------------------------------------
(printf "[8/9] Single scouting Probe 5x Snapshot tag-churn vs 5 simultaneous rushing Probes...\n")
(let ()
  (define owm-scout (make-opponent-world-model 'Protoss))
  (define scout-steps
    '((900  701 38.0 34.0)
      (922  702 40.5 35.0)
      (944  703 42.5 33.5)
      (966  704 40.0 32.0)
      (988  705 37.5 33.0)))
  (define last-scout-sum #f)
  (for ([st (in-list scout-steps)])
    (set! last-scout-sum
          (step-opponent-world-model!
           owm-scout
           (mk-obs (first st) #:our-race 'Terran #:enemy-race 'Protoss
                   #:enemy-units
                   (list (hasheq 'id (second st) 'type 'probe
                                 'x (third st) 'y (fourth st) 'hp 20))))))
  (check-eq! (opponent-world-summary-enemy-workers-near-us last-scout-sum) 1
             "1 scouting Probe refreshing 5 Snapshot tags in 4s yields enemy-workers-near-us = 1")
  (check-eq! (opponent-world-summary-early-worker-rush-active? last-scout-sum) #f
             "1 scouting Probe refreshing 5 Snapshot tags does NOT trigger early-worker-rush-active?")
  (check-approx! (apply-worker-rush-posterior-floor 0.08 last-scout-sum) 0.08 1e-6
                 "1 scouting Probe leaves rush posterior unfloored (0.08)")

  ;; Step 0.5s into fog (`frame = 1000`, `enemy-units = '()`) -> still 1 unseen worker, `#f`!
  (define fog-scout-sum
    (step-opponent-world-model!
     owm-scout
     (mk-obs 1000 #:our-race 'Terran #:enemy-race 'Protoss #:enemy-units '())))
  (check-eq! (opponent-world-summary-enemy-workers-near-us fog-scout-sum) 1
             "unseen scouting Probe in fog still deduplicates to 1")
  (check-eq! (opponent-world-summary-early-worker-rush-active? fog-scout-sum) #f
             "unseen scouting Probe in fog keeps early-worker-rush-active? = #f")

  ;; Contrast: 5 real rushing Probes simultaneously visible near our main!
  (define owm-rush (make-opponent-world-model 'Protoss))
  (define rush-probes
    (for/list ([i (in-range 5)])
      (hasheq 'id (+ 801 i) 'type 'probe 'x (+ 35.0 (* 0.8 i)) 'y 33.0 'hp 20)))
  (define rush-sum
    (step-opponent-world-model!
     owm-rush
     (mk-obs 1200 #:our-race 'Terran #:enemy-race 'Protoss #:enemy-units rush-probes)))
  (check-eq! (opponent-world-summary-enemy-workers-near-us rush-sum) 5
             "5 simultaneous rushing Probes yield enemy-workers-near-us = 5")
  (check-eq! (opponent-world-summary-early-worker-rush-active? rush-sum) #t
             "5 simultaneous rushing Probes trigger early-worker-rush-active? = #t")
  (check-approx! (apply-worker-rush-posterior-floor 0.12 rush-sum) 0.91 1e-6
                 "5 rushing Probes floor rush posterior at 0.91")

  ;; Next frame all 5 step into fog simultaneously (`same last-seen-frame = 1200`) -> still 5!
  (define rush-fog-sum
    (step-opponent-world-model!
     owm-rush
     (mk-obs 1216 #:our-race 'Terran #:enemy-race 'Protoss #:enemy-units '())))
  (check-eq! (opponent-world-summary-enemy-workers-near-us rush-fog-sum) 5
             "5 rushing Probes seen on same prior frame remain 5 distinct workers in fog")
  (check-eq! (opponent-world-summary-early-worker-rush-active? rush-fog-sum) #t
             "5 rushing Probes remain active on immediate fog step"))

;; -----------------------------------------------------------------------------
;; 9. Live Forensics (#5176680, #5176681, #5179075) 7:00-8:00 Belief & Boundaries
;; -----------------------------------------------------------------------------
(printf "[9/9] #5176680, #5176681, #5179075 7:00-8:00 belief lift, decay & ABI guards...\n")
(let ()
  ;; (a) #5176680: Zerg vs Terran @ 8:00 (`frame = 10752`), 69 Drones, 5 Hatcheries,
  ;; 3200 own army, 1 confirmed CC + 1 Refinery + 3 Rax + Factory + Starport, 0 visible enemy units
  (define owm-680 (make-opponent-world-model 'Terran))
  (define sum-680
    (step-opponent-world-model!
     owm-680
     (mk-obs 10752 #:our-race 'Zerg #:enemy-race 'Terran
             #:our-workers 69 #:our-bases 5 #:our-army-val-weighted 3200.0
             #:scouted-main? #t
             #:enemy-buildings
             (list (hasheq 'id 2001 'type 'orbital-command 'x 160.0 'y 160.0 'build-progress 1.0)
                   (hasheq 'id 2002 'type 'refinery        'x 156.0 'y 164.0 'build-progress 1.0)
                   (hasheq 'id 2003 'type 'barracks        'x 152.0 'y 154.0 'build-progress 1.0)
                   (hasheq 'id 2004 'type 'barracks        'x 152.0 'y 150.0 'build-progress 1.0)
                   (hasheq 'id 2005 'type 'barracks        'x 148.0 'y 154.0 'build-progress 1.0)
                   (hasheq 'id 2006 'type 'factory         'x 148.0 'y 150.0 'build-progress 1.0)
                   (hasheq 'id 2007 'type 'starport        'x 144.0 'y 154.0 'build-progress 1.0))
             #:enemy-units '())))
  (define pred-680 (owm-learned-state-prediction sum-680))
  (define uq-680 (owm-upper-quantile-fog-army-value sum-680))
  (check-true! (owm-state-prediction? pred-680)
               "#5176680 populates owm-learned-state-prediction")
  (check-true! (>= (opponent-world-summary-believed-total-army-value sum-680) 3000)
               (format "#5176680 ZvT @8:00 believed-total-army-value >= 3000 (got ~a)"
                       (opponent-world-summary-believed-total-army-value sum-680)))
  (check-true! (>= uq-680 4000.0)
               (format "#5176680 ZvT @8:00 upper-quantile >= 4000 (got ~a)" uq-680))

  ;; (b) #5176681: Protoss vs Terran @ 7:35 (`10192`) -> 8:01 (`10780`, spotting 2nd CC!)
  (define owm-681 (make-opponent-world-model 'Terran))
  (define sum-681-a
    (step-opponent-world-model!
     owm-681
     (mk-obs 10192 #:our-race 'Protoss #:enemy-race 'Terran
             #:our-workers 56 #:our-bases 3 #:our-army-val-weighted 3400.0
             #:scouted-main? #t
             #:enemy-buildings
             (list (hasheq 'id 2101 'type 'orbital-command 'x 160.0 'y 160.0 'build-progress 1.0)
                   (hasheq 'id 2102 'type 'refinery        'x 156.0 'y 164.0 'build-progress 1.0)
                   (hasheq 'id 2103 'type 'barracks        'x 152.0 'y 154.0 'build-progress 1.0)
                   (hasheq 'id 2104 'type 'barracks        'x 152.0 'y 150.0 'build-progress 1.0)
                   (hasheq 'id 2105 'type 'barracks        'x 148.0 'y 154.0 'build-progress 1.0)
                   (hasheq 'id 2106 'type 'factory         'x 148.0 'y 150.0 'build-progress 1.0)
                   (hasheq 'id 2107 'type 'starport        'x 144.0 'y 154.0 'build-progress 1.0))
             #:enemy-units '())))
  (define sum-681-b
    (step-opponent-world-model!
     owm-681
     (mk-obs 10780 #:our-race 'Protoss #:enemy-race 'Terran
             #:our-workers 59 #:our-bases 4 #:our-army-val-weighted 3800.0
             #:scouted-main? #t
             #:enemy-buildings
             (list (hasheq 'id 2101 'type 'orbital-command 'x 160.0 'y 160.0 'build-progress 1.0)
                   (hasheq 'id 2108 'type 'orbital-command 'x 140.0 'y 144.0 'build-progress 1.0)
                   (hasheq 'id 2102 'type 'refinery        'x 156.0 'y 164.0 'build-progress 1.0)
                   (hasheq 'id 2103 'type 'barracks        'x 152.0 'y 154.0 'build-progress 1.0)
                   (hasheq 'id 2104 'type 'barracks        'x 152.0 'y 150.0 'build-progress 1.0)
                   (hasheq 'id 2106 'type 'factory         'x 148.0 'y 150.0 'build-progress 1.0)
                   (hasheq 'id 2107 'type 'starport        'x 144.0 'y 154.0 'build-progress 1.0))
             #:enemy-units '())))
  (define uq-681-b (owm-upper-quantile-fog-army-value sum-681-b))
  (check-true! (>= (opponent-world-summary-believed-total-army-value sum-681-a) 3200)
               (format "#5176681 PvT @7:35 believed-total-army-value >= 3200 (got ~a)"
                       (opponent-world-summary-believed-total-army-value sum-681-a)))
  (check-true! (>= (opponent-world-summary-believed-total-army-value sum-681-b) 3800)
               (format "#5176681 PvT @8:01 spotting 2nd CC lifts >= 3800 instead of crashing to 746 (got ~a)"
                       (opponent-world-summary-believed-total-army-value sum-681-b)))
  (check-true! (>= uq-681-b 4500.0)
               (format "#5176681 PvT @8:01 upper-quantile >= 4500 (got ~a)" uq-681-b))

  ;; (c) #5179075: Zerg vs Protoss @ 7:00 (`9408`) -> 7:20 (`9856`), 2-base 4-Gate + 4-Assimilator timing
  (define owm-075 (make-opponent-world-model 'Protoss))
  (define p-2base-4gate
    (list (hasheq 'id 2201 'type 'nexus       'x 160.0 'y 160.0 'build-progress 1.0)
          (hasheq 'id 2202 'type 'nexus       'x 140.0 'y 144.0 'build-progress 1.0)
          (hasheq 'id 2203 'type 'assimilator 'x 156.0 'y 164.0 'build-progress 1.0)
          (hasheq 'id 2204 'type 'assimilator 'x 164.0 'y 156.0 'build-progress 1.0)
          (hasheq 'id 2205 'type 'assimilator 'x 136.0 'y 148.0 'build-progress 1.0)
          (hasheq 'id 2206 'type 'assimilator 'x 144.0 'y 140.0 'build-progress 1.0)
          (hasheq 'id 2211 'type 'warp-gate   'x 152.0 'y 154.0 'build-progress 1.0)
          (hasheq 'id 2212 'type 'warp-gate   'x 152.0 'y 150.0 'build-progress 1.0)
          (hasheq 'id 2213 'type 'warp-gate   'x 148.0 'y 154.0 'build-progress 1.0)
          (hasheq 'id 2214 'type 'warp-gate   'x 148.0 'y 150.0 'build-progress 1.0)))
  (define sum-075
    (step-opponent-world-model!
     owm-075
     (mk-obs 9856 #:our-race 'Zerg #:enemy-race 'Protoss
             #:our-workers 58 #:our-bases 4 #:our-army-val-weighted 2100.0
             #:scouted-main? #t
             #:enemy-buildings p-2base-4gate
             #:enemy-units '())))
  (define uq-075 (owm-upper-quantile-fog-army-value sum-075))
  (check-true! (>= (opponent-world-summary-believed-total-army-value sum-075) 2200)
               (format "#5179075 ZvP @7:20 2-base 4-Gate believed-total-army-value >= 2200 (got ~a)"
                       (opponent-world-summary-believed-total-army-value sum-075)))
  (check-true! (>= uq-075 2800.0)
               (format "#5179075 ZvP @7:20 upper-quantile >= 2800 (got ~a)" uq-075))

  ;; (d) Wiped-remnant decay guard (`scouted-enemy-main? = #t`, main sight-cleared empty, 0 prod)
  (define owm-wiped (make-opponent-world-model 'Terran))
  (define sum-wiped
    (step-opponent-world-model!
     owm-wiped
     (mk-obs 10752 #:our-race 'Zerg #:enemy-race 'Terran
             #:our-workers 60 #:our-bases 4 #:our-army-val-weighted 3200.0
             #:scouted-main? #t
             #:ally-units (list (hasheq 'id 91 'type 'mutalisk 'x 160.0 'y 160.0 'hp 120 'flying #t))
             #:enemy-buildings '()
             #:enemy-units '())))
  (check-true! (< (opponent-world-summary-believed-total-army-value sum-wiped) 400)
               (format "wiped enemy main (0 bases, 0 prod) decays believed army < 400 (got ~a)"
                       (opponent-world-summary-believed-total-army-value sum-wiped)))

  ;; (e) Clade shares simplex + zero-gas / zero-beacon `capital-air = 0.0` guard
  (define owm-lowgas (make-opponent-world-model 'Terran))
  (define sum-lowgas
    (step-opponent-world-model!
     owm-lowgas
     (mk-obs 6720 #:our-race 'Protoss #:enemy-race 'Terran
             #:our-workers 48 #:our-bases 3 #:our-army-val-weighted 1600.0
             #:scouted-main? #t
             #:ally-units (list (hasheq 'id 95 'type 'observer 'x 160.0 'y 160.0 'hp 40 'flying #t))
             #:enemy-buildings
             (list (hasheq 'id 2301 'type 'orbital-command 'x 160.0 'y 160.0 'build-progress 1.0)
                   (hasheq 'id 2302 'type 'barracks        'x 154.0 'y 156.0 'build-progress 1.0)
                   (hasheq 'id 2303 'type 'barracks        'x 150.0 'y 156.0 'build-progress 1.0))
             #:enemy-units '())))
  (define cs-lowgas (owm-observed-clade-shares sum-lowgas #:our-race 'Protoss))
  (check-approx! (apply + (hash-values cs-lowgas)) 1.0 1e-6 "clade shares sum to 1.0")
  (check-approx! (hash-ref cs-lowgas 'capital-air) 0.0 1e-9
                 "0-gas / 0-beacon clade shares enforce strict capital-air = 0.0")

  ;; (f) Public struct arity preservation contracts
  (define sig-680 (owm-build-control-signals sum-680))
  (check-eq! (owm-learned-state-prediction sig-680) pred-680
             "owm-control-signals preserves owm-learned-state-prediction link")
  (check-eq! (owm-learned-state-prediction #f) #f
             "owm-learned-state-prediction returns #f on #f")
  (check-eq! (sub1 (vector-length (struct->vector (tracked-enemy-unit 1 'marine 0.0 0.0 45 0 4.2 1 50 0)))) 10
             "tracked-enemy-unit arity = 10")
  (check-eq! (sub1 (vector-length (struct->vector (tracked-enemy-bldg 1 'barracks 'barracks 0.0 0.0 1000 1.0 0 1000 0 #t #f 0 150 0)))) 15
             "tracked-enemy-bldg arity = 15")
  (check-eq! (sub1 (vector-length (struct->vector sum-680))) 35
             "opponent-world-summary arity = 35")
  (check-eq! (sub1 (vector-length (struct->vector sig-680))) 38
             "owm-control-signals arity = 38")
  (check-eq! (sub1 (vector-length (struct->vector owm-680))) 20
             "opponent-world-model arity = 20")

  ;; (g) Wave 32: Mass-Reaper rush posterior calibration (>= 0.78 on 6 Reapers vs 0.0 on lone FE Reaper)
  (define owm-1reaper (make-opponent-world-model 'Terran))
  (define sum-1reaper
    (step-opponent-world-model!
     owm-1reaper
     (mk-obs 3584 #:our-race 'Zerg #:enemy-race 'Terran
             #:our-workers 24 #:our-bases 2 #:our-army-val-weighted 200.0
             #:enemy-buildings
             (list (hasheq 'id 3101 'type 'orbital-command 'x 160.0 'y 160.0 'build-progress 1.0)
                   (hasheq 'id 3102 'type 'command-center  'x 140.0 'y 148.0 'build-progress 1.0)
                   (hasheq 'id 3103 'type 'barracks        'x 152.0 'y 156.0 'build-progress 1.0))
             #:enemy-units
             (list (hasheq 'id 3201 'type 'reaper 'x 62.0 'y 42.0 'hp 60)))))
  (check-approx! (owm-inferred-proxy-rush-floor sum-1reaper) 0.0 1e-6
                 "w32-a1: lone 1-Reaper 2-CC FE scout keeps Reaper rush floor at 0.0")

  (define owm-6reaper (make-opponent-world-model 'Terran))
  (define six-reapers
    (for/list ([i (in-range 6)])
      (hasheq 'id (+ 3300 i) 'type 'reaper 'x (+ 58.0 (* 0.5 i)) 'y 40.0 'hp 60)))
  (define sum-6reaper
    (step-opponent-world-model!
     owm-6reaper
     (mk-obs 4032 #:our-race 'Protoss #:enemy-race 'Terran
             #:our-workers 26 #:our-bases 2 #:our-army-val-weighted 300.0
             #:enemy-buildings
             (list (hasheq 'id 3110 'type 'command-center 'x 160.0 'y 160.0 'build-progress 1.0))
             #:enemy-units six-reapers)))
  (define floor-6reaper (owm-inferred-proxy-rush-floor sum-6reaper))
  (define sum-floor-6reaper (opponent-world-summary-rush-posterior-floor sum-6reaper))
  (define branch-6reaper (owm-timing-branch-posteriors sum-6reaper #:our-race 'Protoss))
  (check-true! (and (>= floor-6reaper 0.78) (<= floor-6reaper 0.96))
               (format "w32-a2: 6-Reaper rush inferred floor in [0.78, 0.96] (got ~a)" floor-6reaper))
  (check-true! (>= sum-floor-6reaper 0.78)
               (format "w32-a3: 6-Reaper summary rush-posterior-floor >= 0.78 (got ~a)" sum-floor-6reaper))
  (check-true! (>= (apply-worker-rush-posterior-floor 0.05 sum-6reaper) 0.78)
               "w32-a4: apply-worker-rush-posterior-floor lifts 0.05 peaceful prior to >= 0.78 on 6 Reapers")
  (check-true! (>= (hash-ref branch-6reaper 'proxy-aggro 0.0) 0.65)
               (format "w32-a5: 6-Reaper timing branch posterior assigns dominant proxy-aggro (got ~a)"
                       (hash-ref branch-6reaper 'proxy-aggro 0.0))))

;; -----------------------------------------------------------------------------
;; 10. Wave 36: Deep-Fog 1-Base 2-Gas Expiry (#5180723) & Peaceful Pool-First
;;     Latch / Emergency-Grad / 3rd-Base Recovery (#5180030)
;; -----------------------------------------------------------------------------
(printf "[10/10] Wave 36 deep-fog 1b-2gas expiry, peaceful Pool-first clear & 3rd-base recovery...\n")
(let ()
  ;; (a) #5180723: 1-base double-gas spotted early (f=4200 -> stopped-expanding?=#t),
  ;;     then un-scouted in deep fog at f=12000 (8:55) & f=21252 (15:49) -> MUST NOT
  ;;     lock stopped-expanding?=#t or freeze eB=1/1!
  (define owm-723 (make-opponent-world-model 'Terran))
  (define t-main-2gas
    (list (hasheq 'id 4001 'type 'orbital-command 'x 160.0 'y 160.0 'build-progress 1.0)
          (hasheq 'id 4002 'type 'refinery        'x 156.0 'y 164.0 'build-progress 1.0)
          (hasheq 'id 4003 'type 'refinery        'x 164.0 'y 156.0 'build-progress 1.0)
          (hasheq 'id 4004 'type 'barracks        'x 152.0 'y 154.0 'build-progress 1.0)
          (hasheq 'id 4005 'type 'factory         'x 148.0 'y 150.0 'build-progress 1.0)))
  (define sum-723-early
    (step-opponent-world-model!
     owm-723
     (mk-obs 4200 #:our-race 'Terran #:enemy-race 'Terran
             #:our-workers 28 #:our-bases 2 #:our-army-val-weighted 550.0
             #:scouted-main? #t #:enemy-buildings t-main-2gas)))
  (define sum-723-12k
    (step-opponent-world-model!
     owm-723
     (mk-obs 12000 #:our-race 'Terran #:enemy-race 'Terran
             #:our-workers 52 #:our-bases 3 #:our-army-val-weighted 2800.0
             #:enemy-buildings '() #:enemy-units '())))
  (define sum-723-16m
    (step-opponent-world-model!
     owm-723
     (mk-obs 21252 #:our-race 'Terran #:enemy-race 'Terran
             #:our-workers 55 #:our-bases 3 #:our-army-val-weighted 3200.0
             #:enemy-buildings '() #:enemy-units '())))
  (check-eq! (opponent-world-summary-stopped-expanding? sum-723-early) #t
             "w36-a1: 1-base 2-gas at f=4200 (<=6384f) still sets stopped-expanding?=#t")
  (check-eq! (opponent-world-summary-stopped-expanding? sum-723-12k) #f
             "w36-a2: 1-base 2-gas at f=12000 with stale Nat/3rd pads clears stopped-expanding?=#f")
  (check-true! (>= (owm-estimated-enemy-bases sum-723-12k) 3)
               (format "w36-a3: f=12000 stale-fog estimated enemy bases >= 3 (got ~a)"
                       (owm-estimated-enemy-bases sum-723-12k)))
  (check-true! (>= (opponent-world-summary-estimated-workers sum-723-12k) 40)
               (format "w36-a4: f=12000 stale-fog estimated workers >= 40, not 22 (got ~a)"
                       (opponent-world-summary-estimated-workers sum-723-12k)))
  (check-true! (>= (owm-estimated-enemy-bases sum-723-16m) 4)
               (format "w36-a5: f=21252 (15:49) stale-fog estimated enemy bases >= 4 (got ~a)"
                       (owm-estimated-enemy-bases sum-723-16m)))

  ;; (b) #5180030: 29s Pool (f=650) + 77s Natural Hatchery (f=1725) + 0 Zerglings
  ;;     latches on 1-base Pool at f=1048, then clears BEFORE 2:00 (f < 2688)!
  (define owm-030 (make-opponent-world-model 'Zerg))
  (define sum-030-pool
    (step-opponent-world-model!
     owm-030
     (mk-obs 1048 #:our-race 'Protoss #:enemy-race 'Zerg
             #:ally-units (list (hasheq 'id 11 'type 'probe 'x 158.0 'y 158.0 'hp 20))
             #:enemy-buildings
             (list (hasheq 'id 4101 'type 'hatchery      'x 160.0 'y 160.0 'build-progress 1.0)
                   (hasheq 'id 4102 'type 'spawning-pool 'x 156.0 'y 158.0 'build-progress 0.39)))))
  (define sum-030-nat
    (step-opponent-world-model!
     owm-030
     (mk-obs 1800 #:our-race 'Protoss #:enemy-race 'Zerg
             #:ally-units (list (hasheq 'id 11 'type 'probe 'x 141.0 'y 145.0 'hp 20))
             #:enemy-buildings
             (list (hasheq 'id 4101 'type 'hatchery      'x 160.0 'y 160.0 'build-progress 1.0)
                   (hasheq 'id 4102 'type 'spawning-pool 'x 156.0 'y 158.0 'build-progress 1.0)
                   (hasheq 'id 4103 'type 'hatchery      'x 140.0 'y 144.0 'build-progress 0.05)))))
  (define sum-030-fog
    (step-opponent-world-model!
     owm-030
     (mk-obs 2240 #:our-race 'Protoss #:enemy-race 'Zerg
             #:enemy-buildings '() #:enemy-units '())))
  (check-eq! (owm-early-pool-latched? sum-030-pool) #t
             "w36-b1: 29s Pool on 1 base at f=1048 initially latches early-pool-latched?=#t")
  (check-eq! (owm-early-pool-latched? sum-030-nat) #f
             "w36-b2: spotting 77s Natural Hatchery + 0 Lings at f=1800 (<2688) clears early-pool-latched?")
  (check-eq! (owm-early-pool-latched? sum-030-fog) #f
             "w36-b3: peaceful Pool-first clear persists across fog at f=2240 (<2688)")
  (check-approx! (owm-inferred-proxy-rush-floor sum-030-fog) 0.0 1e-6
                 "w36-b4: peaceful Pool-first clears inferred-proxy-rush-floor to 0.0")

  ;; (c) #5180030 BO executor + Governor: no double-branch into PvZ-ANTI-EARLY-POOL on
  ;;     peaceful 2-base Pool-first, 'cheese-rush-defend catchup, & 3rd Nexus at 44w/500M!
  (define cheese-pb (lookup-playbook-by-id 'pvz-32p-8gate-chargelot-prism))
  (define st-bo (macro-engine-state #f #f #f (make-hasheq) (hasheq) 'macro-expand #f #f (hasheq) #f))
  (define inp-bo
    (macro-step-input
     2240 'Protoss 'Zerg 250 50 22 31 0 0 19 3
     (hasheq 'nexus 1 'pylon 2 'gateway 1 'assimilator 1)
     (hasheq 'nexus 2 'pylon 2 'gateway 1 'cybernetics-core 1 'assimilator 1)
     (hasheq 'probe 22) #f '() '() (hasheq) (hasheq) (hasheq) '() #f owm-030 cheese-pb
     (hasheq 'rush-posterior 0.91)))
  (define led-bo (make-resource-ledger inp-bo))
  (define-values (w-bo sc-bo) (build-bo-eval-world-and-scouts st-bo inp-bo))
  (define out-bo (run-bo-executor! st-bo led-bo inp-bo w-bo sc-bo))
  (define active-id-bo (bo-playbook-id (bo-front-result-active-playbook (bo-exec-outcome-front-result out-bo))))
  (check-eq! active-id-bo 'pvz-32p-8gate-chargelot-prism
             "w36-c1: peaceful 2-base Pool-first does NOT emergency-abort into PvZ-ANTI-EARLY-POOL")

  ;; 'cheese-rush-defend catch-up worker scaling + 3rd Nexus commit under outer poke (no inner breach)
  (define st-we (macro-engine-state #f 'cheese-rush-defend #t (make-hasheq) (hasheq) 'defend-rush #f #f (hasheq) #f))
  (define fp-outer-poke
    (build-frame-perception
     8500
     (list (hasheq 'id 3 'type 'immortal 'x 52.0 'y 34.0 'hp 200 'shield 100 'build-progress 1.0))
     (list (hasheq 'id 1 'type 'nexus 'x 32.0 'y 32.0 'hp 1000 'max-hp 1000 'build-progress 1.0)
           (hasheq 'id 2 'type 'nexus 'x 50.0 'y 32.0 'hp 1000 'max-hp 1000 'build-progress 1.0))
     (list (hasheq 'id 91 'type 'roach 'x 80.0 'y 32.0 'hp 145 'build-progress 1.0)
           (hasheq 'id 92 'type 'roach 'x 81.0 'y 32.0 'hp 145 'build-progress 1.0)
           (hasheq 'id 93 'type 'roach 'x 82.0 'y 32.0 'hp 145 'build-progress 1.0))
     '()
     #:race 'Protoss))
  (define inp-we
    (macro-step-input
     8500 'Protoss 'Zerg 500 150 58 78 0 0 38 6
     (hasheq 'nexus 2 'pylon 6 'warp-gate 4 'cybernetics-core 1 'robotics-facility 1 'assimilator 2)
     (hasheq 'nexus 2 'pylon 6 'warp-gate 4 'cybernetics-core 1 'robotics-facility 1 'assimilator 2)
     (hasheq 'probe 44 'immortal 2 'stalker 3) #f '(warp-gate-research) '()
     (hasheq) (hasheq) (hasheq) '() fp-outer-poke #f #f (hasheq 'third (cons 32.0 56.0))))
  (define led-we (make-resource-ledger inp-we))
  (define front-we (bo-front-result #f 'cheese-rush-defend #t 'defend-rush '() 0 '() #f))
  (define plan-we (plan-worker-and-expand! st-we led-we inp-we front-we))
  (define committed-3rd?
    (for/or ([r (in-list (ledger-committed-requests led-we))])
      (and (eq? (ledger-request-action-kind r) 'expand) (eq? (ledger-request-id r) 'nexus))))
  (check-true! committed-3rd?
               "w36-c2: 2-base 44w/500M Protoss under defend-rush outer poke immediately commits 3rd Nexus")
  (check-true! (>= (worker-expand-plan-target-bases plan-we) 3)
               "w36-c3: target-bases >= 3 on saturated 2-base cheese-rush-defend recovery"))

(printf "\nOWM Transition & Belief Suite: ~a passed, ~a failed.\n"
        pass-count (length fail-msgs))
(when (pair? fail-msgs)
  (error 'owm-transition-and-belief-test "~a check(s) failed" (length fail-msgs)))
