#lang racket/base

;; =============================================================================
;; `tests/w40-combat-sim-turtle-test.rkt`
;; Wave 40 Lane 2 Regression Suite:
;;   1. Outer-structure 34.0t attack-ray horizon & elimination of losing
;;      `[else 'commit]` dives / 0.95 timing discount vs fortified turtles
;;   2. Forward vanguard-medoid split-army filter & >18.0t walk-in delay filter
;;   3. ShieldBattery 150/150 (300 EHP) + energy + Nexus Battery Overcharge
;;      (150 SPS), manned Bunker (+200 loaded bio value), repairing SCV HPS,
;;      Carrier 12.5t leash + Interceptor/summon dedup, & Zerg armor aliases
;; =============================================================================

(require rackunit
         rackunit/text-ui
         racket/flonum
         racket/list
         racket/math
         "../lib/sc2-game-constants.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/tactics-types.rkt"
         "../lib/tactics/combat-sim.rkt")

(define next-id 40000)
(define (fresh-id!)
  (set! next-id (add1 next-id))
  next-id)

(define (mk-u sym x y
              #:id [id #f]
              #:hp [hp #f]
              #:max-hp [max-hp #f]
              #:shield [sh #f]
              #:max-shield [max-sh #f]
              #:energy [en #f]
              #:flying? [fly? #f]
              #:burrowed? [bur? #f]
              #:cargo [cargo #f]
              #:buffs [buffs '()])
  (define p (lookup-sim-unit-profile sym))
  (define mhp (or max-hp (sim-unit-profile-max-hp p)))
  (define msh (or max-sh (sim-unit-profile-max-shield p)))
  (define tag (or id (fresh-id!)))
  (define h0
    (hasheq 'id tag
            'tag tag
            'type sym
            'unit-type sym
            'x (exact->inexact x)
            'y (exact->inexact y)
            'z 8.0
            'health (exact->inexact (or hp mhp))
            'max-health (exact->inexact mhp)
            'shield (exact->inexact (or sh msh))
            'max-shield (exact->inexact msh)
            'build-progress 1.0
            'flying? (or fly? (sim-unit-profile-flying? p))
            'is-burrowed bur?
            'weapon-cooldown 0.0
            'orders '()
            'buffs buffs))
  (define h1 (if en (hash-set h0 'energy (exact->inexact en)) h0))
  (if cargo (hash-set h1 'cargo-space-taken cargo) h1))

(define (mk-many sym n cx cy [spread 2.5]
                 #:hp [hp #f]
                 #:max-hp [max-hp #f]
                 #:energy [en #f]
                 #:cargo [cargo #f]
                 #:buffs [buffs '()])
  (for/list ([i (in-range n)])
    (define ang (* i 0.75))
    (define r (* spread (sqrt (/ (exact->inexact (add1 i)) (exact->inexact (max 1 n))))))
    (mk-u sym (+ cx (* r (cos ang))) (+ cy (* r (sin ang)))
          #:hp hp #:max-hp max-hp #:energy en #:cargo cargo #:buffs buffs)))

(define w40-combat-sim-turtle-suite
  (test-suite
   "Wave 40 Combat-Sim Anti-Turtle, Vanguard Medoid, Sustain & Upgrade Physics"

   (test-case "1. Unit profiles: ShieldBattery 150/150 (300 EHP), Carrier 12.5t leash, manned Bunker 300 val"
     (define sb-stats (hash-ref SC2-UNIT-COMBAT-STATS-TABLE 'shield-battery #f))
     (check-not-false sb-stats "shield-battery must exist in SC2-UNIT-COMBAT-STATS-TABLE")
     (define sb-p (lookup-sim-unit-profile 'shield-battery))
     (check-= (sim-unit-profile-max-hp sb-p) 150.0 1e-6)
     (check-= (sim-unit-profile-max-shield sb-p) 150.0 1e-6)
     (check-= (sim-unit-profile-armor sb-p) 1.0 1e-6)
     (check-= (sim-unit-profile-value sb-p) 100.0 1e-6)

     (define ca-p (lookup-sim-unit-profile 'carrier))
     (check-true (fl>= (sim-unit-profile-gnd-range ca-p) 12.5))
     (check-true (fl>= (sim-unit-profile-air-range ca-p) 12.5))

     (define bk-p (lookup-sim-unit-profile 'bunker))
     (check-= (sim-unit-profile-gnd-range bk-p) 6.0 1e-6)
     (check-= (sim-unit-profile-air-range bk-p) 6.0 1e-6)
     (check-= (sim-unit-profile-value bk-p) 300.0 1e-6))

   (test-case "2. Interceptor & parent-hull summon dedup + Carrier 12.5t retreat pursuit (Extra B-1 & B-2)"
     (define carriers-6 (mk-many 'carrier 6 150.0 150.0 2.0))
     (define interceptors-48 (mk-many 'interceptor 48 142.0 142.0 3.0))
     (define archons-3 (mk-many 'archon 3 148.0 148.0 1.5))
     (define turtle-bldgs
       (append (list (mk-u 'nexus 153.0 153.0 #:hp 1000.0 #:max-hp 1000.0 #:shield 1000.0 #:max-shield 1000.0 #:energy 100.0))
               (mk-many 'photon-cannon 8 148.5 148.5 2.5)
               (mk-many 'shield-battery 6 149.5 149.5 2.5 #:energy 100.0)))
     (define zerg-84
       (append (mk-many 'hydralisk 20 141.5 141.5 2.5)
               (mk-many 'roach 14 142.0 142.0 2.5)
               (mk-many 'corruptor 8 141.5 141.5 2.5)))
     (define v-with-int
       (simulate-squad-engagement zerg-84 (append carriers-6 interceptors-48 archons-3)
                                  #:enemy-buildings turtle-bldgs #:timing-commit? #t))
     (define v-no-int
       (simulate-squad-engagement zerg-84 (append carriers-6 archons-3)
                                  #:enemy-buildings turtle-bldgs #:timing-commit? #t))
     ;; 48 Interceptors must be 100% deduplicated on top of Carrier 8-Interceptor DPS
     (check-= (sim-verdict-trade-ratio v-with-int) (sim-verdict-trade-ratio v-no-int) 1e-6)
     (check-= (sim-verdict-commit-net-delta v-with-int) (sim-verdict-commit-net-delta v-no-int) 1e-6)
     (check-= (sim-verdict-retreat-net-delta v-with-int) (sim-verdict-retreat-net-delta v-no-int) 1e-6)

     ;; Brood Lords account for Broodling damage. Orphaned Locusts still force kiting.
     (define bls (mk-many 'brood-lord 4 120.0 120.0 1.5))
     (define blings (mk-many 'broodling 16 114.0 114.0 2.0))
     (define stalkers-12 (mk-many 'stalker 12 112.0 112.0 2.0))
     (define v-bl-dup (simulate-squad-engagement stalkers-12 (append bls blings)))
     (define v-bl-clean (simulate-squad-engagement stalkers-12 bls))
     (check-= (sim-verdict-commit-net-delta v-bl-dup) (sim-verdict-commit-net-delta v-bl-clean) 1e-6)

     (define marines-10 (mk-many 'marine 10 92.0 92.0 1.2 #:hp 55.0 #:max-hp 55.0))
     (define orphan-locusts (mk-many 'locust 12 104.0 104.0 1.5))
     (check-equal? (sim-verdict-recommended-action (simulate-squad-engagement marines-10 orphan-locusts))
                   'retreat)

     ;; Probe Extra B-1: 20 Hydras at 11.6t from 6 Carriers + 4 Cannons + 4 Batteries
     (define cannons-4 (mk-many 'photon-cannon 4 150.0 150.0 1.5))
     (define batteries-4 (mk-many 'shield-battery 4 150.5 150.5 1.5 #:energy 100.0))
     (define hydras-20 (mk-many 'hydralisk 20 141.8 141.8 1.5))
     (define v-b1
       (simulate-squad-engagement hydras-20 carriers-6
                                  #:enemy-buildings (append cannons-4 batteries-4)
                                  #:timing-commit? #f))
     (check-equal? (sim-verdict-recommended-action v-b1) 'retreat)
     (check-true (fl< (sim-verdict-retreat-net-delta v-b1) -50.0)
                 "Carrier 12.5t leash must inflict non-zero pursuit damage at 11.6t")

     ;; Probe Extra B-2: 24 Hydras at 7.5t vs 5 Carriers + 4 Batteries (timing=#f & timing=#t both reject 0.95 dive!)
     (define hydras-24 (mk-many 'hydralisk 24 144.8 144.8 1.5))
     (define carriers-5 (mk-many 'carrier 5 150.0 150.0 1.5))
     (define v-b2-f (simulate-squad-engagement hydras-24 carriers-5 #:enemy-buildings batteries-4 #:timing-commit? #f))
     (define v-b2-t (simulate-squad-engagement hydras-24 carriers-5 #:enemy-buildings batteries-4 #:timing-commit? #t))
     (check-not-equal? (sim-verdict-recommended-action v-b2-f) 'commit)
     (check-not-equal? (sim-verdict-recommended-action v-b2-t) 'commit))

   (test-case "3. Vanguard-medoid split-army filter & >18.0t walk-in delay exclusion (Probes 1A-3 & 1A-4)"
     (define enemy-army
       (append (mk-many 'siege-tank-sieged 8 148.0 148.0 3.0)
               (mk-many 'marine 20 145.0 145.0 2.5)
               (mk-many 'marauder 8 145.0 145.0 2.0)
               (mk-many 'medivac 3 147.0 147.0 2.0)))
     (define enemy-bldgs
       (append (mk-many 'bunker 3 144.0 144.0 2.0 #:cargo 4)
               (list (mk-u 'planetary-fortress 147.0 147.0 #:hp 1500.0 #:max-hp 1500.0))))
     (define depleted-vanguard
       (append (mk-many 'stalker 8 136.0 136.0 2.0)
               (mk-many 'immortal 3 136.5 136.5 1.5)
               (mk-many 'zealot 3 137.5 137.5 1.5)))
     (define home-reinforcements-far
       (append (mk-many 'stalker 14 56.0 56.0 2.5)
               (mk-many 'zealot 10 58.0 58.0 2.5)
               (mk-many 'immortal 2 55.0 55.0 1.5)))
     (define midmap-reinforcements-40t
       (append (mk-many 'stalker 12 108.0 108.0 2.5)
               (mk-many 'zealot 8 109.0 109.0 2.5)))

     (define v-vang-alone
       (simulate-squad-engagement depleted-vanguard enemy-army
                                  #:enemy-buildings enemy-bldgs #:timing-commit? #t))
     (define v-1a3
       (simulate-squad-engagement (append depleted-vanguard home-reinforcements-far) enemy-army
                                  #:enemy-buildings enemy-bldgs #:timing-commit? #t))
     (define v-1a4
       (simulate-squad-engagement (append depleted-vanguard midmap-reinforcements-40t) enemy-army
                                  #:enemy-buildings enemy-bldgs #:timing-commit? #t))

     ;; 1A-3 must NOT drop 100% of allied units (commit-net != -300 sentinel, prio-etag > 0!)
     (check-true (> (sim-verdict-priority-enemy-tag v-1a3) 0)
                 "Split >52t army must anchor on vanguard medoid and select valid priority-enemy-tag > 0")
     (check-equal? (sim-verdict-recommended-action v-1a3) 'retreat)
     (check-= (sim-verdict-commit-net-delta v-1a3) (sim-verdict-commit-net-delta v-vang-alone) 1e-6)

     ;; 1A-4 must NOT pool 39.6t-distant reinforcements at midpoint (-5650 hallucination)
     (check-true (> (sim-verdict-priority-enemy-tag v-1a4) 0))
     (check-equal? (sim-verdict-recommended-action v-1a4) 'retreat)
     (check-= (sim-verdict-commit-net-delta v-1a4) (sim-verdict-commit-net-delta v-vang-alone) 1e-6))

   (test-case "4. Outer-Pylon 34.0t horizon, losing [else 'commit] elimination (Probe 2A-3) & siege-breaker standoff"
     (define protoss-76
       (append (mk-many 'stalker 18 143.0 143.0 2.5)
               (mk-many 'zealot 10 143.5 143.5 2.5)
               (mk-many 'immortal 3 142.5 142.5 1.5)
               (mk-many 'archon 2 143.0 143.0 1.5)))
     (define interceptors-48 (mk-many 'interceptor 48 142.0 142.0 3.0))
     (define far-carriers (mk-many 'carrier 6 156.0 156.0 2.0))
     (define outer-pylon (mk-u 'pylon 136.0 136.0 #:hp 200.0 #:max-hp 200.0 #:shield 200.0 #:max-shield 200.0))
     (define far-bldgs
       (append (list outer-pylon)
               (mk-many 'photon-cannon 8 155.0 155.0 2.5)
               (mk-many 'shield-battery 6 156.0 156.0 2.5 #:energy 100.0)))
     (define fp-2a3
       (build-frame-perception 28000 protoss-76 '() (append far-carriers interceptors-48) far-bldgs
                               #:minerals 1000 #:vespene 500 #:supply-used 176 #:supply-cap 200 #:race 'Protoss))
     (define v-2a3
       (evaluate-perception-engagement
        fp-2a3 (map (lambda (u) (hash-ref u 'id)) protoss-76)
        136.0 136.0 #:timing-commit? #t))
     (check-not-equal? (sim-verdict-recommended-action v-2a3) 'commit
                       "Probe 2A-3 must NEVER fall through to [else 'commit] on losing trade behind outer Pylon")
     (check-true (not (not (memq (sim-verdict-recommended-action v-2a3) '(standoff retreat)))))
     (check-true (fl>= (sim-verdict-standoff-radius v-2a3) 18.0)
                 "Backline Carriers 27.6t behind outer Pylon must be included, raising standoff-radius >= 18.0t")
     (check-true (> (sim-verdict-priority-enemy-tag v-2a3) 0))

     ;; Inside danger ring WITH Tempest siege-breakers at perimeter (~13.5t from Carriers) -> 'standoff poke!
     (define tempest-poke-squad
       (append (mk-many 'tempest 4 146.2 146.2 1.0)
               (mk-many 'stalker 8 145.5 145.5 1.2)))
     (define v-poke
       (simulate-squad-engagement tempest-poke-squad far-carriers #:enemy-buildings (cdr far-bldgs)))
     (check-equal? (sim-verdict-recommended-action v-poke) 'standoff
                   "Siege-breaker squad at perimeter of fortification must hold 'standoff to poke"))

   (test-case "5. ShieldBattery energy + Nexus Overcharge (150 SPS) & repairing enemy SCV HPS"
     (define stalkers-10 (mk-many 'stalker 10 80.0 80.0 1.5))
     (define defenders (mk-many 'immortal 3 85.0 80.0 1.0))
     (define bat-dry (list (mk-u 'shield-battery 86.0 80.0 #:energy 0.0)))
     (define bat-full (list (mk-u 'shield-battery 86.0 80.0 #:energy 100.0)))
     (define bat-oc
       (list (mk-u 'shield-battery 86.0 80.0 #:energy 20.0)
             (mk-u 'nexus 89.0 80.0 #:hp 1000.0 #:max-hp 1000.0 #:shield 1000.0 #:max-shield 1000.0 #:energy 100.0)))
     (define v-dry  (simulate-squad-engagement stalkers-10 defenders #:enemy-buildings bat-dry))
     (define v-full (simulate-squad-engagement stalkers-10 defenders #:enemy-buildings bat-full))
     (define v-oc   (simulate-squad-engagement stalkers-10 defenders #:enemy-buildings bat-oc))
     (check-true (fl> (sim-verdict-commit-net-delta v-dry) (sim-verdict-commit-net-delta v-full))
                 "100e ShieldBattery must sustain strictly more shields than 0e battery")
     (check-true (fl> (sim-verdict-commit-net-delta v-full) (sim-verdict-commit-net-delta v-oc))
                 "Nexus Battery Overcharge (150 SPS) must sustain strictly more shields than un-overcharged battery")

     ;; Repairing enemy SCVs around PlanetaryFortress + Bunkers
     (define pf-bunkers
       (list (mk-u 'planetary-fortress 100.0 100.0 #:hp 1500.0 #:max-hp 1500.0)
             (mk-u 'bunker 98.5 100.0 #:cargo 4)))
     (define roaches-16 (mk-many 'roach 16 93.0 100.0 1.8))
     (define repair-scvs (mk-many 'scv 10 100.5 100.0 1.2))
     (define v-no-scv (simulate-squad-engagement roaches-16 '() #:enemy-buildings pf-bunkers))
     (define v-scv    (simulate-squad-engagement roaches-16 repair-scvs #:enemy-buildings pf-bunkers))
     (check-true (fl< (sim-verdict-commit-net-delta v-scv) (sim-verdict-commit-net-delta v-no-scv))
                 "10 repairing SCVs on PlanetaryFortress/Bunker must reduce attacker commit-net-delta"))

   (test-case "6. Zerg ground/flyer armor & carapace upgrade symbol aliases"
     (for ([tier (in-list '((1.0 zerg-ground-armor-1 zerg-ground-carapace-1
                                 zerg-flyer-armor-1 zerg-flyer-carapace-1)
                            (2.0 zerg-ground-armor-2 zerg-ground-carapace-2
                                 zerg-flyer-armor-2 zerg-flyer-carapace-2)
                            (3.0 zerg-ground-armor-3 zerg-ground-carapace-3
                                 zerg-flyer-armor-3 zerg-flyer-carapace-3)))])
       (define expected (first tier))
       (define ga (second tier))
       (define gc (third tier))
       (define fa (fourth tier))
       (define fc (fifth tier))
       (define-values (_gw1 ga-lvl) (upgrade-levels-for-unit 'roach (list ga)))
       (define-values (_gw2 gc-lvl) (upgrade-levels-for-unit 'roach (list gc)))
       (define-values (_fw1 fa-lvl) (upgrade-levels-for-unit 'corruptor (list fa)))
       (define-values (_fw2 fc-lvl) (upgrade-levels-for-unit 'corruptor (list fc)))
       (define-values (_xw1 cross-fly) (upgrade-levels-for-unit 'corruptor (list ga)))
       (define-values (_xw2 cross-gnd) (upgrade-levels-for-unit 'roach (list fa)))
       (check-= ga-lvl expected 1e-6)
       (check-= gc-lvl expected 1e-6)
       (check-= fa-lvl expected 1e-6)
       (check-= fc-lvl expected 1e-6)
       (check-= cross-fly 0.0 1e-6)
       (check-= cross-gnd 0.0 1e-6))

     ;; End-to-end rollout equivalence between zerg-ground-armor-3 and zerg-ground-carapace-3
     (define roaches (mk-many 'roach 10 70.0 70.0 1.5))
     (define marines (mk-many 'marine 18 75.0 70.0 1.5))
     (define v-ga3 (simulate-squad-engagement roaches marines #:ally-upgrades '(zerg-ground-armor-3)))
     (define v-gc3 (simulate-squad-engagement roaches marines #:ally-upgrades '(zerg-ground-carapace-3)))
     (define v-ga0 (simulate-squad-engagement roaches marines #:ally-upgrades '()))
     (check-= (sim-verdict-trade-ratio v-ga3) (sim-verdict-trade-ratio v-gc3) 1e-6)
     (check-true (fl> (sim-verdict-trade-ratio v-ga3) (sim-verdict-trade-ratio v-ga0))))

   (test-case "7. Fast NORM-SYM-CACHE 16-step rollout latency (< 0.12 ms on 60-unit mixed armies)"
     (define allies
       (append (mk-many 'roach 14 60.0 60.0 1.5)
               (mk-many 'ravager 6 58.0 59.0 1.2)
               (mk-many 'hydralisk 10 57.0 61.0 1.5)
               (list (mk-u 'queen 56.0 60.0 #:energy 100.0))))
     (define enemies
       (append (mk-many 'marine 18 72.0 60.0 1.5)
               (mk-many 'marauder 6 71.0 61.0 1.2)
               (mk-many 'siege-tank-sieged 3 75.0 60.0 1.5)
               (mk-many 'medivac 2 74.0 60.0 1.0 #:energy 80.0)))
     (for ([_ (in-range 40)])
       (simulate-squad-engagement allies enemies
                                  #:ally-upgrades '(glial-reconstitution grooved-spines zerg-missile-weapons-1)
                                  #:enemy-upgrades '(stimpack terran-infantry-weapons-1)))
     (define t0 (current-inexact-milliseconds))
     (for ([_ (in-range 400)])
       (simulate-squad-engagement allies enemies
                                  #:ally-upgrades '(glial-reconstitution grooved-spines zerg-missile-weapons-1)
                                  #:enemy-upgrades '(stimpack terran-infantry-weapons-1)))
     (define mean-ms (/ (- (current-inexact-milliseconds) t0) 400.0))
     (check-true (< mean-ms 0.12)
                 (format "Expected < 0.12 ms per 16-step rollout, got ~a ms" mean-ms)))

   (test-case "8. W68-P0-2: Narrow single-angle frontal ground charges penalized vs multi-angle flanks against Sieged Tanks, Burrowed Lurkers & Liberator-AG"
     ;; (a) Entrenched Sieged Tanks: narrow frontal Roach column vs 2-angle north/south surround at identical 12.0t range
     (define tanks-4 (append (mk-many 'siege-tank-sieged 4 112.0 100.0 1.2)
                             (mk-many 'marine 6 111.0 100.0 1.2)))
     (define roach-front (mk-many 'roach 16 100.0 100.0 1.2))
     (define roach-flank (append (mk-many 'roach 8 112.0 88.0 1.2)
                                 (mk-many 'roach 8 112.0 112.0 1.2)))
     (define v-tk-front (simulate-squad-engagement roach-front tanks-4))
     (define v-tk-flank (simulate-squad-engagement roach-flank tanks-4))
     (check-true (fl< (sim-verdict-trade-ratio v-tk-front) (sim-verdict-trade-ratio v-tk-flank))
                 (format "W68-P0-2: Narrow frontal Roach charge into Sieged Tanks (tr=~a) must trade strictly worse than 2-angle flank (tr=~a)"
                         (sim-verdict-trade-ratio v-tk-front) (sim-verdict-trade-ratio v-tk-flank)))
     (check-true (fl< (sim-verdict-commit-net-delta v-tk-front) (sim-verdict-commit-net-delta v-tk-flank))
                 "W68-P0-2: Narrow frontal Roach charge into Sieged Tanks must have strictly worse commit-net-delta than 2-angle flank")

     ;; (b) Entrenched Burrowed Lurkers: narrow frontal Bio column vs 2-angle surround at identical 10.5t range
     (define lurkers-4 (append (for/list ([i (in-range 4)])
                                 (mk-u 'lurker-burrowed (+ 110.5 (* 0.4 i)) (+ 99.5 (* 0.3 i)) #:burrowed? #t))
                               (mk-many 'hydralisk 6 111.5 100.0 1.2)))
     (define bio-front (append (mk-many 'marine 14 100.0 100.0 1.2)
                               (mk-many 'marauder 6 99.5 100.0 1.2)))
     (define bio-flank (append (mk-many 'marine 7 110.5 89.5 1.2)
                               (mk-many 'marauder 3 110.5 89.0 1.2)
                               (mk-many 'marine 7 110.5 110.5 1.2)
                               (mk-many 'marauder 3 110.5 111.0 1.2)))
     (define v-lk-front (simulate-squad-engagement bio-front lurkers-4))
     (define v-lk-flank (simulate-squad-engagement bio-flank lurkers-4))
     (check-true (fl< (sim-verdict-trade-ratio v-lk-front) (sim-verdict-trade-ratio v-lk-flank))
                 (format "W68-P0-2: Narrow frontal Bio charge into Burrowed Lurkers (tr=~a) must trade strictly worse than 2-angle flank (tr=~a)"
                         (sim-verdict-trade-ratio v-lk-front) (sim-verdict-trade-ratio v-lk-flank)))
     (check-true (fl< (sim-verdict-commit-net-delta v-lk-front) (sim-verdict-commit-net-delta v-lk-flank))
                 "W68-P0-2: Narrow frontal Bio charge into Burrowed Lurkers must have strictly worse commit-net-delta than 2-angle flank")

     ;; (c) Entrenched Liberator-AG freedom zone: narrow frontal Stalker column vs 2-angle surround at identical 10.0t range
     (define libs-4 (append (mk-many 'liberator-ag 4 110.0 100.0 1.2)
                            (mk-many 'marine 6 110.5 100.0 1.2)))
     (define stk-front (mk-many 'stalker 14 100.0 100.0 1.2))
     (define stk-flank (append (mk-many 'stalker 7 110.0 90.0 1.2)
                               (mk-many 'stalker 7 110.0 110.0 1.2)))
     (define v-lb-front (simulate-squad-engagement stk-front libs-4))
     (define v-lb-flank (simulate-squad-engagement stk-flank libs-4))
     (check-true (fl< (sim-verdict-trade-ratio v-lb-front) (sim-verdict-trade-ratio v-lb-flank))
                 (format "W68-P0-2: Narrow frontal Stalker charge into Liberator-AG (tr=~a) must trade strictly worse than 2-angle flank (tr=~a)"
                         (sim-verdict-trade-ratio v-lb-front) (sim-verdict-trade-ratio v-lb-flank)))
     (check-true (fl< (sim-verdict-commit-net-delta v-lb-front) (sim-verdict-commit-net-delta v-lb-flank))
                 "W68-P0-2: Narrow frontal Stalker charge into Liberator-AG must have strictly worse commit-net-delta than 2-angle flank"))))

(define fail-cnt (run-tests w40-combat-sim-turtle-suite))
(unless (zero? fail-cnt)
  (exit 1))
(printf "w40-combat-sim-turtle-test: ALL PASSED\n")
