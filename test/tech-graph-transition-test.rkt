#lang racket/base

;; =============================================================================
;; Unit & Conservation Invariant Suite for `SC2-TRANSITION-GRAPH`
;; (`test/tech-graph-transition-test.rkt`)
;; =============================================================================

(require rackunit
         racket/list
         "../lib/sc2-tech-graph.rkt")

(define *tg-passed* 0)
(define *tg-failed* 0)
(define *orig-check-around* (current-check-around))
(current-check-around
 (lambda (chk)
   (with-handlers ([exn:test:check?
                    (lambda (e)
                      (set! *tg-failed* (add1 *tg-failed*))
                      (*orig-check-around* (lambda () (raise e))))]
                   [exn:fail?
                    (lambda (e)
                      (set! *tg-failed* (add1 *tg-failed*))
                      (raise e))])
     (chk)
     (set! *tg-passed* (add1 *tg-passed*)))))

(define (mk-ent tag sym x y [bp 1.0] [m 0] [g 0])
  (sc2-obs-entity tag sym x y bp m g))

;; -----------------------------------------------------------------------------
;; 1. Structural & Backward-Compatibility Checks
;; -----------------------------------------------------------------------------

(check-true (hash? SC2-TECH-GRAPH))
(check-true (sc2-tech-node? (lookup-sc2-tech-node 'spawning-pool)))
(check-equal? (sc2-unit-spawn-count 'zergling) 2)
(check-equal? (sc2-unit-spawn-count 'roach) 1)
(check-equal? (sc2-combat-unit-resource-value 'zergling) 25)
(check-equal? (sc2-combat-unit-resource-value 'baneling) 75)
(check-equal? (sc2-combat-unit-resource-value 'ravager) 200)
(check-equal? (sc2-combat-unit-resource-value 'archon) 400)

(check-true (hash? SC2-TRANSITION-GRAPH))
(check-true (> (hash-count SC2-TRANSITION-GRAPH) 120))

(define VALID-TRANSITION-KINDS
  '(train build expand addon morph-unit morph-bldg cocoon merge mode-toggle summon))

(for ([(sym edge) (in-hash SC2-TRANSITION-GRAPH)])
  (check-true (sc2-transition-edge? edge))
  (check-eq? (sc2-transition-edge-id edge) sym)
  (check-not-false (memq (sc2-transition-edge-kind edge) VALID-TRANSITION-KINDS))
  (check-true (>= (sc2-transition-edge-delta-min edge) 0))
  (check-true (>= (sc2-transition-edge-delta-gas edge) 0))
  (check-true (>= (sc2-transition-edge-build-frames edge) 0)))

;; -----------------------------------------------------------------------------
;; 2. `tracker-unit-str->canonical-sym` Coverage
;; -----------------------------------------------------------------------------

(check-eq? (tracker-unit-str->canonical-sym "SpawningPool") 'spawning-pool)
(check-eq? (tracker-unit-str->canonical-sym "LurkerMPEgg") 'lurker-mp-egg)
(check-eq? (tracker-unit-str->canonical-sym "RavagerCocoon") 'ravager-cocoon)
(check-eq? (tracker-unit-str->canonical-sym "BanelingCocoon") 'baneling-cocoon)
(check-eq? (tracker-unit-str->canonical-sym "BroodLordCocoon") 'brood-lord-cocoon)
(check-eq? (tracker-unit-str->canonical-sym "OverlordCocoon") 'overlord-cocoon)
(check-eq? (tracker-unit-str->canonical-sym "TransportOverlordCocoon") 'transport-overlord-cocoon)
(check-eq? (tracker-unit-str->canonical-sym "HellionTank") 'hellbat)
(check-eq? (tracker-unit-str->canonical-sym "SiegeTankSieged") 'siege-tank-sieged)
(check-eq? (tracker-unit-str->canonical-sym "SupplyDepotLowered") 'supply-depot-lowered)
(check-eq? (tracker-unit-str->canonical-sym "WarpPrismPhasing") 'warp-prism-phasing)
(check-eq? (tracker-unit-str->canonical-sym "ObserverSiegeMode") 'observer-siege-mode)
(check-eq? (tracker-unit-str->canonical-sym "OverseerSiegeMode") 'overseer-siege-mode)
(check-eq? (tracker-unit-str->canonical-sym "CommandCenterFlying") 'command-center-flying)
(check-eq? (tracker-unit-str->canonical-sym "OrbitalCommandFlying") 'orbital-command-flying)
(check-eq? (tracker-unit-str->canonical-sym "SpineCrawlerUprooted") 'spine-crawler-uprooted)
(check-eq? (tracker-unit-str->canonical-sym "SporeCrawlerUprooted") 'spore-crawler-uprooted)
(check-eq? (tracker-unit-str->canonical-sym "DroneBurrowed") 'drone-burrowed)
(check-eq? (tracker-unit-str->canonical-sym "SCV") 'scv)
(check-eq? (tracker-unit-str->canonical-sym "MULE") 'mule)
(check-eq? (tracker-unit-str->canonical-sym "KD8Charge") 'kd8-charge)
(check-eq? (tracker-unit-str->canonical-sym "ThorAP") 'thor-ap)
(check-eq? (tracker-unit-str->canonical-sym "LiberatorAG") 'liberator-ag)
(check-eq? (tracker-unit-str->canonical-sym "WarpGate") 'warp-gate)
(check-eq? (tracker-unit-str->canonical-sym "NydusCanal") 'nydus-worm)
(check-eq? (tracker-unit-str->canonical-sym #"RavagerCocoon") 'ravager-cocoon)
(check-eq? (tracker-unit-str->canonical-sym 'lurker-egg) 'lurker-mp-egg)
(check-eq? (tracker-unit-str->canonical-sym 'dropperlord) 'overlord-transport)
(check-eq? (tracker-unit-str->canonical-sym 'broodlord) 'brood-lord)
(check-eq? (tracker-unit-str->canonical-sym 687) 'ravager-cocoon)
(check-eq? (tracker-unit-str->canonical-sym 501) 'lurker-mp-egg)

;; -----------------------------------------------------------------------------
;; 3. Incremental & Cumulative Valuation + Worker Lineage Invariants
;; -----------------------------------------------------------------------------

(define (cum-list sym [inc-wk? #f])
  (define-values (m g unw w) (sc2-entity-cumulative-cost sym inc-wk?))
  (list m g unw w))

(define (inc-list sym)
  (define-values (m g) (sc2-entity-incremental-cost sym))
  (list m g))

(check-equal? (inc-list 'zergling) '(25 0))
(check-equal? (cum-list 'zergling) '(25 0 25 25))
(check-equal? (inc-list 'baneling-cocoon) '(25 25))
(check-equal? (cum-list 'baneling-cocoon) '(50 25 75 88))
(check-equal? (inc-list 'baneling) '(0 0))
(check-equal? (cum-list 'baneling) '(50 25 75 88))
(check-equal? (cum-list 'ravager-cocoon) '(100 100 200 250))
(check-equal? (cum-list 'ravager) '(100 100 200 250))
(check-equal? (cum-list 'lurker-mp-egg) '(150 150 300 375))
(check-equal? (cum-list 'lurker-egg) '(150 150 300 375))
(check-equal? (cum-list 'lurker) '(150 150 300 375))
(check-equal? (cum-list 'lurker-mp) '(150 150 300 375))
(check-equal? (cum-list 'brood-lord-cocoon) '(300 250 550 675))
(check-equal? (cum-list 'brood-lord) '(300 250 550 675))
(check-equal? (cum-list 'overlord-cocoon) '(150 50 200 225))
(check-equal? (cum-list 'overseer) '(150 50 200 225))
(check-equal? (cum-list 'transport-overlord-cocoon) '(125 25 150 162))
(check-equal? (cum-list 'overlord-transport) '(125 25 150 162))
(check-equal? (cum-list 'archon) '(100 300 400 550))
(check-equal? (cum-list 'nydus-worm) '(75 75 150 188))
(check-equal? (cum-list 'nydus-canal) '(75 75 150 188))

;; Structure cumulative costs with `include-consumed-worker?` = #f vs #t
(check-equal? (cum-list 'hatchery #f) '(275 0 275 275))
(check-equal? (cum-list 'hatchery #t) '(325 0 325 325))
(check-equal? (cum-list 'spawning-pool #f) '(200 0 200 200))
(check-equal? (cum-list 'spawning-pool #t) '(250 0 250 250))
(check-equal? (cum-list 'spine-crawler #f) '(100 0 100 100))
(check-equal? (cum-list 'spine-crawler #t) '(150 0 150 150))
(check-equal? (cum-list 'lair #f) '(425 100 525 575))
(check-equal? (cum-list 'lair #t) '(475 100 575 625))
(check-equal? (cum-list 'hive #f) '(625 250 875 1000))
(check-equal? (cum-list 'hive #t) '(675 250 925 1050))
(check-equal? (cum-list 'spire #f) '(200 200 400 500))
(check-equal? (cum-list 'greater-spire #f) '(300 350 650 825))
(check-equal? (cum-list 'greater-spire #t) '(350 350 700 875))
(check-equal? (cum-list 'orbital-command #f) '(550 0 550 550))
(check-equal? (cum-list 'planetary-fortress #f) '(550 150 700 775))

;; Worker consumption & ancestor worker counts
(for ([b '(hatchery extractor extractor-rich spawning-pool roach-warren baneling-nest
           evolution-chamber hydralisk-den lurker-den lurker-den-mp infestation-pit
           spire nydus-network ultralisk-cavern spine-crawler spore-crawler)])
  (check-true (sc2-foundation-consumes-worker? b))
  (check-equal? (sc2-entity-ancestor-workers b) 1))

(for ([u '(lair hive greater-spire spine-crawler-uprooted spore-crawler-uprooted)])
  (check-false (sc2-foundation-consumes-worker? u))
  (check-equal? (sc2-entity-ancestor-workers u) 1))

(for ([non-z-wk '(drone scv probe command-center orbital-command planetary-fortress
                  nexus pylon gateway nydus-worm creep-tumor roach ravager archon)])
  (check-false (sc2-foundation-consumes-worker? non-z-wk))
  (check-equal? (sc2-entity-ancestor-workers non-z-wk) 0))

;; -----------------------------------------------------------------------------
;; 4. Friendly & Enemy Drone -> Foundation Morphs + Simultaneous Worker Raid Kill
;; -----------------------------------------------------------------------------

(for ([fnd '((hatchery 275 0 expand)
             (spawning-pool 200 0 build)
             (extractor 25 0 build)
             (spine-crawler 100 0 build)
             (spore-crawler 75 0 build))])
  (define bsym (first fnd))
  (define bmin (second fnd))
  (define bgas (third fnd))
  (define bkind (fourth fnd))
  (define-values (deaths trs net-wk cancel-fee)
    (match-sc2-state-transitions
     (list (mk-ent 10 'drone 40.0 40.0 1.0 50 0))
     (list (mk-ent 20 bsym 40.5 40.0 0.05 bmin bgas))))
  (check-equal? (length deaths) 0)
  (check-equal? (length trs) 1)
  (check-eq? (sc2-matched-transition-kind (first trs)) bkind)
  (check-equal? (sc2-matched-transition-carried-min (first trs)) (+ 50 bmin))
  (check-equal? (sc2-matched-transition-carried-gas (first trs)) bgas)
  (check-equal? (sc2-matched-transition-worker-delta (first trs)) -1)
  (check-equal? net-wk 1)
  (check-equal? cancel-fee 0))

;; Simultaneous Drone -> Pool morph at (30, 30) + real Drone kill 12.0t away at (42, 30)
(let-values ([(deaths trs net-wk cancel-fee)
              (match-sc2-state-transitions
               (list (mk-ent 101 'drone 30.2 30.0 1.0 50 0)
                     (mk-ent 102 'drone 42.2 30.0 1.0 50 0))
               (list (mk-ent 201 'spawning-pool 30.0 30.0 0.02 200 0)))])
  (check-equal? (length deaths) 1)
  (check-equal? (sc2-obs-entity-tag (first deaths)) 102)
  (check-equal? (length trs) 1)
  (check-equal? (sc2-obs-entity-tag (first (sc2-matched-transition-consumed-entities (first trs)))) 101)
  (check-equal? net-wk 1)
  (check-equal? cancel-fee 0))

;; -----------------------------------------------------------------------------
;; 5. In-Place Structure Upgrades: Hatchery -> Lair -> Hive & Spire -> GreaterSpire
;; -----------------------------------------------------------------------------

;; Hatchery -> Lair (0 extra Drones consumed; nearby killed Drone is NOT absorbed!)
(let-values ([(deaths trs net-wk cancel-fee)
              (match-sc2-state-transitions
               (list (mk-ent 300 'hatchery 50.0 50.0 1.0 275 0)
                     (mk-ent 301 'drone 51.0 50.0 1.0 50 0))
               (list (mk-ent 302 'lair 50.0 50.0 0.10 150 100)))])
  (check-equal? (length deaths) 1)
  (check-equal? (sc2-obs-entity-tag (first deaths)) 301)
  (check-equal? (length trs) 1)
  (check-eq? (sc2-matched-transition-kind (first trs)) 'morph-bldg)
  (check-equal? (sc2-matched-transition-carried-min (first trs)) 425)
  (check-equal? (sc2-matched-transition-carried-gas (first trs)) 100)
  (check-equal? (sc2-matched-transition-worker-delta (first trs)) 0)
  (check-equal? net-wk 0)
  (check-equal? cancel-fee 0))

;; Lair -> Hive
(let-values ([(deaths trs net-wk _cf)
              (match-sc2-state-transitions
               (list (mk-ent 302 'lair 50.0 50.0 1.0 425 100))
               (list (mk-ent 303 'hive 50.0 50.0 0.10 200 150)))])
  (check-equal? (length deaths) 0)
  (check-equal? (length trs) 1)
  (check-equal? (sc2-matched-transition-carried-min (first trs)) 625)
  (check-equal? (sc2-matched-transition-carried-gas (first trs)) 250)
  (check-equal? net-wk 0))

;; Transitive fog skip: Hatchery -> Hive directly
(let-values ([(deaths trs net-wk _cf)
              (match-sc2-state-transitions
               (list (mk-ent 304 'hatchery 140.0 140.0 1.0 275 0))
               (list (mk-ent 305 'hive 140.0 140.0 1.0 200 150)))])
  (check-equal? (length deaths) 0)
  (check-equal? (length trs) 1)
  (check-equal? (sc2-matched-transition-carried-min (first trs)) 625)
  (check-equal? (sc2-matched-transition-carried-gas (first trs)) 250)
  (check-equal? net-wk 0))

;; Spire -> GreaterSpire
(let-values ([(deaths trs net-wk _cf)
              (match-sc2-state-transitions
               (list (mk-ent 310 'spire 60.0 60.0 1.0 200 200))
               (list (mk-ent 311 'greater-spire 60.0 60.0 0.20 100 150)))])
  (check-equal? (length deaths) 0)
  (check-equal? (length trs) 1)
  (check-equal? (sc2-matched-transition-carried-min (first trs)) 300)
  (check-equal? (sc2-matched-transition-carried-gas (first trs)) 350)
  (check-equal? net-wk 0))

;; -----------------------------------------------------------------------------
;; 6. 2 -> 1 Protoss Templar -> Archon Merges
;; -----------------------------------------------------------------------------

;; 2x HighTemplar -> 1x Archon (100M/300G)
(let-values ([(deaths trs net-wk _cf)
              (match-sc2-state-transitions
               (list (mk-ent 401 'high-templar 80.0 80.0 1.0 50 150)
                     (mk-ent 402 'high-templar 80.8 80.0 1.0 50 150))
               (list (mk-ent 410 'archon 80.4 80.0 0.10 0 0)))])
  (check-equal? (length deaths) 0)
  (check-equal? (length trs) 1)
  (check-eq? (sc2-matched-transition-kind (first trs)) 'merge)
  (check-equal? (length (sc2-matched-transition-consumed-entities (first trs))) 2)
  (check-equal? (sc2-matched-transition-carried-min (first trs)) 100)
  (check-equal? (sc2-matched-transition-carried-gas (first trs)) 300)
  (check-equal? net-wk 0))

;; 2x DarkTemplar -> 1x Archon (250M/250G)
(let-values ([(deaths trs _nw _cf)
              (match-sc2-state-transitions
               (list (mk-ent 403 'dark-templar 80.0 80.0 1.0 125 125)
                     (mk-ent 404 'dark-templar 80.6 80.0 1.0 125 125))
               (list (mk-ent 411 'archon 80.3 80.0 0.10 0 0)))])
  (check-equal? (length deaths) 0)
  (check-equal? (sc2-matched-transition-carried-min (first trs)) 250)
  (check-equal? (sc2-matched-transition-carried-gas (first trs)) 250))

;; 1x HighTemplar + 1x DarkTemplar -> 1x Archon (175M/275G)
(let-values ([(deaths trs _nw _cf)
              (match-sc2-state-transitions
               (list (mk-ent 405 'high-templar 80.0 80.0 1.0 50 150)
                     (mk-ent 406 'dark-templar 80.6 80.0 1.0 125 125))
               (list (mk-ent 412 'archon 80.3 80.0 0.10 0 0)))])
  (check-equal? (length deaths) 0)
  (check-equal? (sc2-matched-transition-carried-min (first trs)) 175)
  (check-equal? (sc2-matched-transition-carried-gas (first trs)) 275))

;; Single visible DarkTemplar merging with fogged partner -> conserved 2x (250M/250G)
(let-values ([(deaths trs _nw _cf)
              (match-sc2-state-transitions
               (list (mk-ent 407 'dark-templar 80.0 80.0 1.0 125 125))
               (list (mk-ent 413 'archon 80.2 80.0 0.10 0 0)))])
  (check-equal? (length deaths) 0)
  (check-equal? (sc2-matched-transition-carried-min (first trs)) 250)
  (check-equal? (sc2-matched-transition-carried-gas (first trs)) 250))

;; 4x HighTemplar -> 2x Archon simultaneously (0 deaths across all 4 Templars!)
(let-values ([(deaths trs _nw _cf)
              (match-sc2-state-transitions
               (list (mk-ent 421 'high-templar 70.0 70.0 1.0 50 150)
                     (mk-ent 422 'high-templar 70.5 70.0 1.0 50 150)
                     (mk-ent 423 'high-templar 73.0 70.0 1.0 50 150)
                     (mk-ent 424 'high-templar 73.5 70.0 1.0 50 150))
               (list (mk-ent 430 'archon 70.2 70.0 0.05 0 0)
                     (mk-ent 431 'archon 73.2 70.0 0.05 0 0)))])
  (check-equal? (length deaths) 0)
  (check-equal? (length trs) 2)
  (check-equal? (sc2-matched-transition-carried-min (first trs)) 100)
  (check-equal? (sc2-matched-transition-carried-gas (first trs)) 300)
  (check-equal? (sc2-matched-transition-carried-min (second trs)) 100)
  (check-equal? (sc2-matched-transition-carried-gas (second trs)) 300))

;; 3x HighTemplar where 2 merge into 1 Archon and 1 dies to Marines -> 1 genuine death!
(let-values ([(deaths trs _nw _cf)
              (match-sc2-state-transitions
               (list (mk-ent 441 'high-templar 70.0 70.0 1.0 50 150)
                     (mk-ent 442 'high-templar 70.4 70.0 1.0 50 150)
                     (mk-ent 443 'high-templar 72.5 70.0 1.0 50 150))
               (list (mk-ent 450 'archon 70.2 70.0 0.05 0 0)))])
  (check-equal? (length deaths) 1)
  (check-equal? (sc2-obs-entity-tag (first deaths)) 443)
  (check-equal? (length trs) 1)
  (check-equal? (sc2-matched-transition-carried-min (first trs)) 100)
  (check-equal? (sc2-matched-transition-carried-gas (first trs)) 300))

;; -----------------------------------------------------------------------------
;; 7. Zerg Unit Cocoons, Free Summons & Sniped Cocoon Full-Value Conservation
;; -----------------------------------------------------------------------------

(for ([coc '(baneling-cocoon ravager-cocoon lurker-mp-egg brood-lord-cocoon
             overlord-cocoon transport-overlord-cocoon)])
  (check-true (sc2-is-morph-cocoon? coc))
  (check-false (sc2-is-true-free-summon? coc)))

(for ([sum '(locust locust-mp locustmp locust-flying locust-mp-flying locust-precursor
             broodling broodling-escort interceptor auto-turret autoturret
             point-defense-drone raven-repair-drone kd8-charge changeling
             changeling-zealot changeling-marine changeling-marine-shield
             changeling-zergling changeling-zergling-wings oracle-stasis-trap
             stasis-ward force-field parasitic-bomb-dummy adept-phase-shift
             disruptor-phased mule larva egg cocoon hallucination
             creep-tumor creep-tumor-burrowed creep-tumor-queen)])
  (check-true (sc2-is-true-free-summon? sum))
  (check-false (sc2-is-morph-cocoon? sum))
  (check-equal? (cum-list sum) '(0 0 0 0)))

;; Free summons vanishing produce 0 genuine deaths
(let-values ([(deaths trs _nw _cf)
              (match-sc2-state-transitions
               (list (mk-ent 501 'locust-mp 90.0 90.0 1.0 0 0)
                     (mk-ent 502 'broodling 91.0 90.0 1.0 0 0)
                     (mk-ent 503 'auto-turret 92.0 90.0 1.0 0 0)
                     (mk-ent 504 'egg 30.0 30.0 1.0 0 0)
                     (mk-ent 505 'adept-phase-shift 85.0 85.0 1.0 0 0))
               '())])
  (check-equal? (length deaths) 0)
  (check-equal? (length trs) 0))

;; 2-step sequential Roach -> RavagerCocoon -> Ravager (0 deaths, carried 100/100)
(let*-values ([(d1 tr1 _nw1 _cf1)
               (match-sc2-state-transitions
                (list (mk-ent 510 'roach 60.0 60.0 1.0 75 25))
                (list (mk-ent 511 'ravager-cocoon 60.0 60.0 0.05 25 75)))]
              [(coc-carried-m) (sc2-matched-transition-carried-min (first tr1))]
              [(coc-carried-g) (sc2-matched-transition-carried-gas (first tr1))]
              [(d2 tr2 _nw2 _cf2)
               (match-sc2-state-transitions
                (list (mk-ent 511 'ravager-cocoon 60.0 60.0 0.99 coc-carried-m coc-carried-g))
                (list (mk-ent 512 'ravager 60.0 60.0 1.0 100 100)))])
  (check-equal? (length d1) 0)
  (check-equal? coc-carried-m 100)
  (check-equal? coc-carried-g 100)
  (check-equal? (length d2) 0)
  (check-equal? (sc2-matched-transition-carried-min (first tr2)) 100)
  (check-equal? (sc2-matched-transition-carried-gas (first tr2)) 100))

;; 1-step fog skip across unobserved cocoons for all 6 Zerg unit morphs
(for ([mcase '((zergling 25 0 baneling 50 25)
               (roach 75 25 ravager 100 100)
               (hydralisk 100 50 lurker 150 150)
               (corruptor 150 100 brood-lord 300 250)
               (overlord 100 0 overseer 150 50)
               (overlord 100 0 overlord-transport 125 25))])
  (define psym (first mcase))
  (define pm (second mcase))
  (define pg (third mcase))
  (define osym (fourth mcase))
  (define exp-m (fifth mcase))
  (define exp-g (sixth mcase))
  (define-values (deaths trs _nw _cf)
    (match-sc2-state-transitions
     (list (mk-ent 520 psym 65.0 65.0 1.0 pm pg))
     (list (mk-ent 521 osym 65.5 65.0 1.0 0 0))))
  (check-equal? (length deaths) 0)
  (check-equal? (length trs) 1)
  (check-equal? (sc2-matched-transition-carried-min (first trs)) exp-m)
  (check-equal? (sc2-matched-transition-carried-gas (first trs)) exp-g))

;; Sniped RavagerCocoon & BroodLordCocoon with NO hatched output -> 1 genuine death at full cumulative cost!
(let-values ([(deaths trs _nw _cf)
              (match-sc2-state-transitions
               (list (mk-ent 530 'ravager-cocoon 75.0 75.0 0.60 25 75))
               '())])
  (check-equal? (length trs) 0)
  (check-equal? (length deaths) 1)
  (check-equal? (sc2-obs-entity-min-cost (first deaths)) 100)
  (check-equal? (sc2-obs-entity-gas-cost (first deaths)) 100))

(let-values ([(deaths trs _nw _cf)
              (match-sc2-state-transitions
               (list (mk-ent 531 'brood-lord-cocoon 95.0 95.0 0.40 0 0))
               '())])
  (check-equal? (length trs) 0)
  (check-equal? (length deaths) 1)
  (check-equal? (sc2-obs-entity-min-cost (first deaths)) 300)
  (check-equal? (sc2-obs-entity-gas-cost (first deaths)) 250))

;; -----------------------------------------------------------------------------
;; 8. Unfinished Zerg Building Cancels vs Completed Structure Deaths
;; -----------------------------------------------------------------------------

;; Unfinished Zerg Hatchery (bp = 0.45) + emerging Drone at 1.5t -> 'cancel (fee = 69, worker-delta = +1)
(let-values ([(deaths trs net-wk cancel-fee)
              (match-sc2-state-transitions
               (list (mk-ent 601 'hatchery 52.0 32.0 0.45 275 0))
               (list (mk-ent 602 'drone 53.5 32.0 1.0 50 0)))])
  (check-equal? (length deaths) 0)
  (check-equal? (length trs) 1)
  (check-eq? (sc2-matched-transition-kind (first trs)) 'cancel)
  (check-equal? (sc2-matched-transition-worker-delta (first trs)) 1)
  (check-equal? (sc2-matched-transition-cancel-fee-min (first trs)) 69)
  (check-equal? net-wk -1)
  (check-equal? cancel-fee 69))

;; Completed Zerg Hatchery (bp = 1.0) dying next to a Drone at 1.5t -> genuine structure death!
(let-values ([(deaths trs net-wk cancel-fee)
              (match-sc2-state-transitions
               (list (mk-ent 603 'hatchery 52.0 32.0 1.0 275 0))
               (list (mk-ent 604 'drone 53.5 32.0 1.0 50 0)))])
  (check-equal? (length deaths) 1)
  (check-equal? (sc2-obs-entity-tag (first deaths)) 603)
  (check-equal? (length trs) 0)
  (check-equal? net-wk 0)
  (check-equal? cancel-fee 0))

;; -----------------------------------------------------------------------------
;; 9. Reversible Mode Toggles & Identity Families (Bidirectional, 0 Deaths)
;; -----------------------------------------------------------------------------

(for ([pair '((siege-tank siege-tank-sieged 150 125)
              (gateway warp-gate 150 0)
              (viking-fighter viking-assault 150 75)
              (hellion hellbat 100 0)
              (liberator liberator-ag 150 125)
              (thor thor-ap 300 200)
              (widow-mine widow-mine-burrowed 75 25)
              (supply-depot supply-depot-lowered 100 0)
              (warp-prism warp-prism-phasing 250 0)
              (observer observer-siege-mode 25 75)
              (overseer overseer-siege-mode 150 50)
              (command-center command-center-flying 400 0)
              (orbital-command orbital-command-flying 550 0)
              (barracks barracks-flying 150 0)
              (factory factory-flying 150 100)
              (starport starport-flying 150 100)
              (spine-crawler spine-crawler-uprooted 100 0)
              (spore-crawler spore-crawler-uprooted 75 0)
              (drone drone-burrowed 50 0)
              (zergling zergling-burrowed 25 0)
              (baneling baneling-burrowed 50 25)
              (roach roach-burrowed 75 25)
              (ravager ravager-burrowed 100 100)
              (hydralisk hydralisk-burrowed 100 50)
              (lurker lurker-burrowed 150 150)
              (infestor infestor-burrowed 100 150)
              (swarm-host swarm-host-burrowed 100 75)
              (queen queen-burrowed 175 0)
              (ultralisk ultralisk-burrowed 275 200))])
  (define a (first pair))
  (define b (second pair))
  (define cm (third pair))
  (define cg (fourth pair))
  (check-true (sc2-same-identity-family? a b))
  (check-true (sc2-same-identity-family? b a))
  ;; Forward toggle a -> b
  (define-values (d-fwd tr-fwd nw-fwd _cf-fwd)
    (match-sc2-state-transitions
     (list (mk-ent 701 a 100.0 100.0 1.0 cm cg))
     (list (mk-ent 702 b 100.5 100.0 1.0 cm cg))))
  (check-equal? (length d-fwd) 0)
  (check-equal? (length tr-fwd) 1)
  (check-eq? (sc2-matched-transition-kind (first tr-fwd)) 'mode-toggle)
  (check-equal? (sc2-matched-transition-carried-min (first tr-fwd)) cm)
  (check-equal? (sc2-matched-transition-carried-gas (first tr-fwd)) cg)
  (check-equal? nw-fwd 0)
  ;; Reverse toggle b -> a
  (define-values (d-rev tr-rev nw-rev _cf-rev)
    (match-sc2-state-transitions
     (list (mk-ent 703 b 100.0 100.0 1.0 cm cg))
     (list (mk-ent 704 a 100.5 100.0 1.0 cm cg))))
  (check-equal? (length d-rev) 0)
  (check-equal? (length tr-rev) 1)
  (check-eq? (sc2-matched-transition-kind (first tr-rev)) 'mode-toggle)
  (check-equal? (sc2-matched-transition-carried-min (first tr-rev)) cm)
  (check-equal? (sc2-matched-transition-carried-gas (first tr-rev)) cg)
  (check-equal? nw-rev 0))

;; Upgrade family checks & distinct-family negative checks
(check-true (sc2-same-identity-family? 'hatchery 'lair))
(check-true (sc2-same-identity-family? 'lair 'hive))
(check-true (sc2-same-identity-family? 'spire 'greater-spire))
(check-true (sc2-same-identity-family? 'command-center 'orbital-command))
(check-true (sc2-same-identity-family? 'command-center 'planetary-fortress))
(check-false (sc2-same-identity-family? 'roach 'ravager))
(check-false (sc2-same-identity-family? 'zergling 'baneling))
(check-false (sc2-same-identity-family? 'high-templar 'archon))
(check-false (sc2-same-identity-family? 'drone 'hatchery))

(printf "TECH_GRAPH_TRANSITION_TEST_PASS passed=~a failed=~a\n" *tg-passed* *tg-failed*)
(when (> *tg-failed* 0)
  (exit 1))
