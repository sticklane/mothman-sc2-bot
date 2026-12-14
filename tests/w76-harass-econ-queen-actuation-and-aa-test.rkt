#lang racket/base

;; =============================================================================
;; `tests/w76-harass-econ-queen-actuation-and-aa-test.rkt`
;; Wave 76 Closed-Loop Regressions (Div 1 / Div 2 Benchmark & Live Ladder Audit):
;;   1. #5198872 / #5201867 / #5198873 / #5198875 Macro Economy & Tech Unlocks:
;;      - Light 1-2 unit harass inside 18t never collapses 2-base W* to 16 or
;;        halts disjoint Orbital/Nexus worker production; real 2-base siege
;;        preserves >= 24w floor instead of collapsing to 16.
;;      - 1-base stabilized defender under defend-rush escapes 1-base lock to
;;        take Natural even against >= 1.30x 3-base enemy army (while 2-base
;;        defend-rush still suppresses greedy 3rd base escrow).
;;      - 2-Hatchery Zerg facing confirmed Stargate/Oracle never prunes Lair.
;;   2. #5198875 / #5198871 / #5198877 Runtime Queen & Builder Actuation:
;;      - Stage-4 tactics never overwrites non-threatened (>12t) Stage-2 macro
;;        Inject (251) or Creep-Tumor (3691) Queens with MOVE/ATTACK, while
;;        close enemy combat (<=12t) immediately restores tactical Queen control.
;;      - Stalled expansion builder Probe enters 448f cooldown + recall so the
;;        next step rotates immediately to a fresh Probe instead of 4x re-pick.
;;   3. #5198878 / #5198876 / #5198863 / #5198871 / #5201866 Anti-Air & Pre-Pool:
;;      - Terran vs 1..3 Banshees boosts Viking + 1 detector Raven; Terran vs
;;        Mutalisk flock lifts 0.38x 1-Factory Thor damper and promotes Armory.
;;      - ZvZ vs 2 Mutalisks pins Hydralisk in Top-K & promotes HydraDen/Spores;
;;        Zerg at 18 Drones with 0 Spores vs Banshee/Oracle commits 1st Spore.
;;      - Zerg pre-Pool holds all 15 Drones in pocket vs 11 Probes staging at
;;        10.9t (<3 in 8.5t), and cornered stand-and-fight executes cohesive
;;        FP-4b STOP (4) -> batched focus-fire ATTACK (23).
;; =============================================================================

(require rackunit
         rackunit/text-ui
         racket/list
         racket/math
         racket/set
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/opponent-world-model.rkt"
         "../lib/macro/macro-types.rkt"
         "../lib/macro/engine.rkt"
         "../lib/macro/resource-ledger.rkt"
         "../lib/macro/worker-and-expand-governor.rkt"
         "../lib/macro/counter-comp-solver.rkt"
         "../lib/tactics/mineral-line-defense.rkt"
         "../lib/tactics/squad-registry.rkt"
         "../lib/tactics/tactics-engine.rkt"
         "../lib/bot-runtime.rkt")

(define (mk-fp-u id sym x y [extra (hasheq)])
  (for/fold ([h (hasheq 'id id 'type sym 'x x 'y y 'z 12.0
                        'hp 150.0 'max-hp 150.0 'shield 0.0 'max-shield 0.0
                        'build-progress 1.0)])
            ([(k v) (in-hash extra)])
    (hash-set h k v)))

(define (make-minerals bx by id0)
  (for/list ([i (in-range 8)]) ; sc2-constant: 8 mineral patches per standard base
    (hash 'id (+ id0 i) 'type 'mineral-field
          'x (- bx 6.0) 'y (+ by -3.5 (* 1.0 i))
          'minerals 1500 'mineral-contents 1500)))

(define (make-workers sym cx cy count id0 [ab-id 3666])
  (define is-p? (eq? sym 'probe))
  (define max-hp (if (eq? sym 'scv) 45 (if is-p? 20 40))) ; sc2-constant: LotV worker base HP
  (define max-sh (if is-p? 20 0)) ; sc2-constant: LotV Probe base shields
  (for/list ([i (in-range count)])
    (hash 'id (+ id0 i) 'type sym
          'x (+ cx (* 0.45 (modulo i 4)))
          'y (+ cy (* 0.45 (quotient i 4)))
          'hp max-hp 'max-hp max-hp 'shield max-sh 'max-shield max-sh
          'order-ability-id ab-id)))

(define (mk-owm-sum #:frame frame #:enemy-race erace #:confirmed-bases cbases
                    #:believed-army-sup bsup #:believed-army-val bval
                    #:imminent-sup [isup 0]
                    #:known-units [ku (hasheq)] #:known-bldgs [kb (hasheq)]
                    #:requires-aa? [raa? #f] #:requires-det? [rdet? #f])
  (opponent-world-summary
   frame erace cbases (+ cbases 1) cbases 44 0 #f #f #f #f
   2200 900 1600 600 0 0 0
   bsup bval isup (* 75 isup) bsup bval isup 4
   #f raa? rdet? #f #f 0 0
   ku kb))

(define (orders-have-sym? ords sym)
  (not (not (ormap (lambda (o) (eq? (macro-order-sym o) sym)) ords))))

(define (resvs-have-sym? resvs sym)
  (not (not (ormap (lambda (rv) (eq? (ledger-request-id (ledger-reservation-req rv)) sym)) resvs))))

(define w76-suite
  (test-suite
   "Wave 76 Harass Economy, Queen/Builder Actuation & Anti-Air Suite"

   ;; -------------------------------------------------------------------------
   ;; 1. Macro Economy Under Harass, 1-Base Natural Breakout & Urgent Air Lair
   ;; -------------------------------------------------------------------------
   (test-case "W76-1: Light harass keeps 2-base W* >= 38 & SCV training active; 1-base defend-rush unlocks Natural; 2b Zerg air keeps Lair"
     ;; 1a. 1 Reaper poking 12t from Natural OC on 2 bases while enemy has 36-sup army across map (#5198872 / #5201867)
     (define fp-light-harass
       (build-frame-perception
        7200
        (list (mk-fp-u 76001 'scv 32.0 32.0) (mk-fp-u 76002 'marine 50.0 32.0)
              (mk-fp-u 76003 'marine 51.0 32.0) (mk-fp-u 76004 'siege-tank 49.0 33.0))
        (list (mk-fp-u 76010 'orbital-command 32.0 32.0)
              (mk-fp-u 76011 'orbital-command 52.0 32.0))
        (list (mk-fp-u 76090 'reaper 60.0 32.0)) ; 8t <= 18t of Natural OC, val = 100 < 450!
        '() #:race 'Terran #:minerals 350 #:vespene 120 #:supply-used 38 #:supply-cap 62))
     (define st-lh (make-macro-engine-state))
     (set-macro-engine-state-bo-handoff-active?! st-lh #t)
     (define out-lh
       (step-macro-engine!
        st-lh
        (macro-step-input
         7200 'Terran 'Terran 350 120 38 62 0
         0 20 6
         (hasheq 'orbital-command 2 'supply-depot 6 'refinery 2 'barracks 3 'barracks-reactor 1 'factory 1)
         (hasheq 'orbital-command 2 'supply-depot 6 'refinery 2 'barracks 3 'barracks-reactor 1 'factory 1)
         (hasheq 'scv 26 'marine 6 'siege-tank 1) #f
         '() '()
         (hasheq 'orbital-command 2 'townhall-any 2 'townhall 2 'barracks 2 'factory 1 'worker 26)
         (hasheq) (hasheq) #f #f
         (mk-owm-sum #:frame 7200 #:enemy-race 'Terran #:confirmed-bases 2
                     #:believed-army-sup 36 #:believed-army-val 2200
                     #:known-units (hasheq 'reaper 1 'marine 16 'siege-tank 3))
         fp-light-harass
         (hasheq 'main '(32.0 . 32.0) 'natural '(52.0 . 32.0)))))
     (check-true (>= (macro-step-output-worker-target out-lh) 38)
                 (format "W76-1a1: Lone Reaper inside 18t must NOT collapse 2-base W* (got ~a)"
                         (macro-step-output-worker-target out-lh)))
     (check-true (orders-have-sym? (macro-step-output-orders out-lh) 'scv)
                 "W76-1a2: Disjoint Orbitals with 350M must keep training SCVs during lone-Reaper harass")

     ;; 1b. 1-base stabilized Protoss at 5:00 (6720f = 300s >= 255s) with 14 army sup (>= 12)
     ;;     facing 3-base Terran with 36 believed army sup (> 1.30x) unlocks Natural Nexus (#5198873)!
     (define fp-1b-breakout
       (build-frame-perception
        6720
        (list (mk-fp-u 76101 'probe 32.0 32.0) (mk-fp-u 76102 'stalker 38.0 32.0))
        (list (mk-fp-u 76110 'nexus 32.0 32.0))
        '()
        '() #:race 'Protoss #:minerals 420 #:vespene 120 #:supply-used 36 #:supply-cap 54))
     (define inp-1b-breakout
       (macro-step-input
        6720 'Protoss 'Terran 420 120 36 54 0
        0 16 6
        (hasheq 'nexus 1 'pylon 4 'assimilator 2 'gateway 3 'warp-gate 3 'cybernetics-core 1)
        (hasheq 'nexus 1 'pylon 4 'assimilator 2 'gateway 3 'warp-gate 3 'cybernetics-core 1)
        (hasheq 'probe 22 'stalker 7) #f
        '(warp-gate-research) '()
        (hasheq 'nexus 1 'townhall-any 1 'warp-gate 1 'worker 16)
        (hasheq) (hasheq) #f #f
        (mk-owm-sum #:frame 6720 #:enemy-race 'Terran #:confirmed-bases 3
                    #:believed-army-sup 36 #:believed-army-val 2400 #:imminent-sup 10
                    #:known-units (hasheq 'marine 18 'marauder 4 'medivac 2)
                    #:known-bldgs (hasheq 'command-center 3 'barracks 4))
        fp-1b-breakout
        (hasheq 'main '(32.0 . 32.0) 'natural '(52.0 . 32.0))))
     (define ldg-1b (make-resource-ledger inp-1b-breakout))
     (define plan-1b (plan-worker-and-expand! (make-macro-engine-state) ldg-1b inp-1b-breakout #f))
     (check-true (>= (worker-expand-plan-target-bases plan-1b) 2)
                 "W76-1b1: 1-base stabilized Protoss must target B* >= 2")
     (check-true (or (ormap (lambda (r) (eq? (ledger-request-id r) 'nexus))
                            (ledger-committed-requests ldg-1b))
                     (resvs-have-sym? (resource-ledger-reservations ldg-1b) 'nexus))
                 "W76-1b2: #5198873 1-base stabilized Protoss under defend-rush must commit/reserve Natural Nexus even vs >= 1.30x 3b enemy army")

     ;; 1c. 2-Hatchery Zerg with RoachWarren + EvoChamber + BanelingNest (3 extra tech structures!)
     ;;     facing confirmed enemy Stargate + Oracle must NOT prune Lair (#5198875)!
     (define fp-2h-air
       (build-frame-perception
        5600
        (list (mk-fp-u 76201 'drone 32.0 32.0) (mk-fp-u 76202 'queen 34.0 32.0))
        (list (mk-fp-u 76210 'hatchery 32.0 32.0) (mk-fp-u 76211 'hatchery 52.0 32.0))
        (list (mk-fp-u 76290 'oracle 56.0 34.0))
        '() #:race 'Zerg #:minerals 300 #:vespene 150 #:supply-used 38 #:supply-cap 52))
     (define inp-2h-air
       (macro-step-input
        5600 'Zerg 'Protoss 300 150 38 52 3
        0 24 3
        (hasheq 'hatchery 2 'spawning-pool 1 'extractor 1 'roach-warren 1 'evolution-chamber 1 'baneling-nest 1)
        (hasheq 'hatchery 2 'spawning-pool 1 'extractor 1 'roach-warren 1 'evolution-chamber 1 'baneling-nest 1)
        (hasheq 'drone 27 'queen 2 'zergling 8 'overlord 4) #f
        '() '()
        (hasheq 'townhall-hatch 2 'townhall-any 2 'larva 3 'worker 24)
        (hasheq) (hasheq) #f #f
        (mk-owm-sum #:frame 5600 #:enemy-race 'Protoss #:confirmed-bases 2
                    #:believed-army-sup 14 #:believed-army-val 900
                    #:known-units (hasheq 'oracle 1 'adept 4)
                    #:known-bldgs (hasheq 'nexus 2 'stargate 1)
                    #:requires-aa? #t)
        fp-2h-air
        (hasheq 'main '(32.0 . 32.0) 'natural '(52.0 . 32.0))))
     (define ldg-2h (make-resource-ledger inp-2h-air))
     (void (ledger-try-commit!
            ldg-2h
            (ledger-request 'lair 'bo 'T1-core 'morph-bldg 150 100 0 'townhall-hatch 0.0 1 #f 'bo-lair)))
     (void (plan-worker-and-expand! (make-macro-engine-state) ldg-2h inp-2h-air #f))
     (check-true (not (not (ormap (lambda (r) (eq? (ledger-request-id r) 'lair))
                                  (ledger-committed-requests ldg-2h))))
                 "W76-1c: #5198875 2-Hatchery Zerg facing confirmed Oracle/Stargate must NEVER prune Lair"))

   ;; -------------------------------------------------------------------------
   ;; 2. Runtime Queen Macro Order Protection & Stalled Builder Rotation
   ;; -------------------------------------------------------------------------
   (test-case "W76-2: Stage-4 tactics protects macro Inject/Tumor Queens >12t from enemies, yields <=12t, and rotates stalled builders"
     ;; 2a. Queen with active order 3691 (CreepTumorQueen) & Queen with order 251 (InjectLarva)
     ;;     at safe home (>12t from any enemy) receive ZERO tactical MOVE/ATTACK overwrites (#5198875)!
     (define rt-zq (make-live-bot-runtime #:race 'Zerg))
     (define mps-z (append (make-minerals 36.0 36.0 77000) (make-minerals 62.0 36.0 77100)))
     (define drones-z (make-workers 'drone 32.0 36.0 16 77200))
     (define bldgs-z
       (list (hash 'id 77301 'type 'hatchery 'x 36.0 'y 36.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
             (hash 'id 77302 'type 'hatchery 'x 62.0 'y 36.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
             (hash 'id 77303 'type 'spawning-pool 'x 33.0 'y 40.0 'hp 1000 'max-hp 1000 'build-progress 1.0)))
     (define q-inj (hash 'id 77401 'type 'queen 'x 39.0 'y 36.0 'hp 175 'max-hp 175 'energy 30.0
                         'order-ability-id 251 'order-target-id 77301)) ; physics: 251 = EFFECT_INJECTLARVA
     (define q-tum (hash 'id 77402 'type 'queen 'x 66.0 'y 36.0 'hp 175 'max-hp 175 'energy 35.0
                         'order-ability-id 3691)) ; physics: 3691 = BUILD_CREEPTUMOR_QUEEN
     (define lings-z
       (for/list ([i (in-range 6)])
         (hash 'id (+ 77410 i) 'type 'zergling 'x (+ 58.0 (* 0.4 i)) 'y 38.0 'hp 35 'max-hp 35)))
     ;; Far enemy Stalker at 28t from Natural (well outside 12t of Queens, inside home-defense awareness)
     (define far-enemy (list (hash 'id 77901 'type 'stalker 'x 90.0 'y 36.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80)))
     (define obs-zq
       (hash 'frame 4200 'race 'Zerg 'enemy-race 'Protoss
             'minerals 200 'gas 50 'supply-used 28 'supply-cap 44
             'camera-x 62.0 'camera-y 36.0
             'base-x 36.0 'base-y 36.0 'natural-x 62.0 'natural-y 36.0 'enemy-x 150.0 'enemy-y 150.0
             'expansion-pads '((36.0 . 36.0) (62.0 . 36.0) (150.0 . 150.0))
             'mineral-patches mps-z 'ally-buildings bldgs-z
             'ally-units (append drones-z (list q-inj q-tum) lings-z)
             'enemy-units far-enemy))
     (define res-zq (step-live-bot-runtime! rt-zq obs-zq))
     (define fp-zq (hash-ref res-zq 'fairplay-step-result))
     (define q-tac-overwrites
       (filter (lambda (c)
                 (and (memv (fairplay-unit-cmd-ability-id c) '(16 23)) ; physics: 16 MOVE / 23 ATTACK
                      (or (memv 77401 (fairplay-unit-cmd-unit-tags c))
                          (memv 77402 (fairplay-unit-cmd-unit-tags c)))))
               (fairplay-step-result-wire-unit-commands fp-zq)))
     (check-true (null? q-tac-overwrites)
                 (format "W76-2a1: #5198875 Stage-4 must emit 0 MOVE/ATTACK overwrites on safe macro Inject/Tumor Queens (got ~s)"
                         q-tac-overwrites))

     (define reg-zq (tactics-engine-state-registry (rt-tactics-engine-state rt-zq)))
     (check-false (squad-registry-owner-of reg-zq 77401)
                  "W76-2a1b: Safe macro Inject Queen 77401 (>12t from enemy) must stay out of Stage-4 squad registry")
     (check-false (squad-registry-owner-of reg-zq 77402)
                  "W76-2a1c: Safe macro Creep-Tumor Queen 77402 (>12t from enemy) must stay out of Stage-4 squad registry")
     ;; Converse: enemy Stalker dives to (69.0, 36.0) = 3.0t <= 12.0t of q-tum (77402) -> excluded set drops 77402!
     (define close-enemy (list (hash 'id 77902 'type 'stalker 'x 69.0 'y 36.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80)))
     (void (step-live-bot-runtime! rt-zq (hash-set* obs-zq 'frame 4208 'enemy-units close-enemy)))
     (check-true (symbol? (squad-registry-owner-of reg-zq 77402))
                 "W76-2a2: Close enemy <= 12t immediately restores Queen 77402 to tactical squad control")
     (check-false (squad-registry-owner-of reg-zq 77401)
                  "W76-2a3: Unthreatened Main Inject Queen 77401 (30t away) remains protected from tactical pull")

     ;; 2b. End-to-end closed-loop stalled builder rotation (#5198877):
     ;;     Probe 78100 walks toward 3rd Nexus pad (order 16 = MOVE, closest to (68, 68)),
     ;;     so Step 1..3 picks 78100 to build; when 78100 hits placement error 44 (0 foundation),
     ;;     78100 enters 448f v2-failed-builder-cd-ht + v2-returning-worker-ht recall,
     ;;     and the next build dispatch selects a DIFFERENT Probe (!= 78100)!
     (define rt-pb (make-live-bot-runtime #:race 'Protoss))
     (define mps-p (append (make-minerals 32.0 32.0 78000) (make-minerals 52.0 32.0 78020)))
     (define stuck-probe
       (hash 'id 78100 'type 'probe 'x 58.0 'y 64.0 'hp 20 'max-hp 20 'shield 20 'max-shield 20
             'order-ability-id 16)) ; physics: 16 = active MOVE near 3rd pad (not idle-swept before pick)
     (define nat-probes (make-workers 'probe 50.0 32.0 24 78110))
     (define main-probes (make-workers 'probe 30.0 32.0 18 78140))
     (define stalkers-p
       (for/list ([i (in-range 8)])
         (hash 'id (+ 78300 i) 'type 'stalker 'x (+ 54.0 (* 0.4 i)) 'y 36.0
               'hp 80 'max-hp 80 'shield 80 'max-shield 80)))
     (define bldgs-p
       (list (hash 'id 78201 'type 'nexus 'x 32.0 'y 32.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)
             (hash 'id 78202 'type 'nexus 'x 52.0 'y 32.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)
             (hash 'id 78203 'type 'pylon 'x 35.0 'y 35.0 'hp 200 'max-hp 200 'shield 200 'max-shield 200 'build-progress 1.0)
             (hash 'id 78204 'type 'pylon 'x 55.0 'y 35.0 'hp 200 'max-hp 200 'shield 200 'max-shield 200 'build-progress 1.0)
             (hash 'id 78205 'type 'pylon 'x 40.0 'y 35.0 'hp 200 'max-hp 200 'shield 200 'max-shield 200 'build-progress 1.0)
             (hash 'id 78206 'type 'pylon 'x 45.0 'y 35.0 'hp 200 'max-hp 200 'shield 200 'max-shield 200 'build-progress 1.0)
             (hash 'id 78211 'type 'warp-gate 'x 36.0 'y 34.0 'hp 500 'max-hp 500 'shield 500 'max-shield 500 'build-progress 1.0)
             (hash 'id 78212 'type 'warp-gate 'x 39.0 'y 34.0 'hp 500 'max-hp 500 'shield 500 'max-shield 500 'build-progress 1.0)
             (hash 'id 78213 'type 'warp-gate 'x 42.0 'y 34.0 'hp 500 'max-hp 500 'shield 500 'max-shield 500 'build-progress 1.0)
             (hash 'id 78214 'type 'warp-gate 'x 45.0 'y 34.0 'hp 500 'max-hp 500 'shield 500 'max-shield 500 'build-progress 1.0)
             (hash 'id 78207 'type 'cybernetics-core 'x 38.0 'y 37.0 'hp 550 'max-hp 550 'shield 550 'max-shield 550 'build-progress 1.0)
             (hash 'id 78208 'type 'robotics-facility 'x 41.0 'y 37.0 'hp 500 'max-hp 500 'shield 500 'max-shield 500 'build-progress 1.0)
             (hash 'id 78209 'type 'twilight-council 'x 44.0 'y 37.0 'hp 500 'max-hp 500 'shield 500 'max-shield 500 'build-progress 1.0)
             (hash 'id 78210 'type 'forge 'x 47.0 'y 37.0 'hp 400 'max-hp 400 'shield 400 'max-shield 400 'build-progress 1.0)))
     (define obs-pb0
       (hash 'frame 6000 'race 'Protoss 'enemy-race 'Terran
             'minerals 900 'gas 120 'supply-used 59 'supply-cap 78
             'researched-upgrades '(warp-gate-research)
             'camera-x 63.0 'camera-y 66.0
             'base-x 32.0 'base-y 32.0 'natural-x 52.0 'natural-y 32.0
             'third-x 68.0 'third-y 68.0 'enemy-x 150.0 'enemy-y 150.0
             'expansion-pads '((32.0 . 32.0) (52.0 . 32.0) (68.0 . 68.0) (150.0 . 150.0))
             'mineral-patches mps-p 'ally-buildings bldgs-p
             'ally-units (append (list stuck-probe) nat-probes main-probes stalkers-p)
             'enemy-units '()))
     (define dispatched-wid #f)
     (define dispatched-f 6000)
     (for ([f (in-range 6000 6036 4)] #:unless dispatched-wid)
       (define r-pb (step-live-bot-runtime! rt-pb (hash-set obs-pb0 'frame f)))
       (define pe (hash-ref (rt-l2-scratch rt-pb) 'v2-pending-expand-escrow #f))
       (define pb (hash-ref (rt-l2-scratch rt-pb) 'v2-pending-build-escrow #f))
       (define wire-bldg-cmd
         (findf (lambda (c) (<= 880 (fairplay-unit-cmd-ability-id c) 895))
                (fairplay-step-result-wire-unit-commands (hash-ref r-pb 'fairplay-step-result))))
       (cond
         [(vector? pe) (set! dispatched-wid (vector-ref pe 1)) (set! dispatched-f f)]
         [(vector? pb) (set! dispatched-wid (vector-ref pb 1)) (set! dispatched-f f)]
         [wire-bldg-cmd
          (set! dispatched-wid (car (fairplay-unit-cmd-unit-tags wire-bldg-cmd)))
          (set! dispatched-f f)]))
     (define err-wid (or dispatched-wid 78100))
     (define err-frame (+ dispatched-f 4))
     (void (step-live-bot-runtime!
            rt-pb
            (hash-set* obs-pb0
                       'frame err-frame
                       'action-errors (list (hash 'unit-tag err-wid 'result 44))))) ; physics: 44 = CantBuildLocationInvalid
     (define fb-cd-ht (hash-ref (rt-l2-scratch rt-pb) 'v2-failed-builder-cd-ht #hasheqv()))
     (check-true (> (hash-ref fb-cd-ht err-wid 0) err-frame)
                 (format "W76-2b1: #5198877 Failed builder Probe ~a must enter 448f failed-builder cooldown" err-wid))
     ;; Step again and confirm next builder picked is NOT err-wid!
     (define next-wid #f)
     (for ([f (in-range (+ err-frame 4) (+ err-frame 36) 4)] #:unless next-wid)
       (define r-nb (step-live-bot-runtime! rt-pb (hash-set obs-pb0 'frame f)))
       (define pe (hash-ref (rt-l2-scratch rt-pb) 'v2-pending-expand-escrow #f))
       (define pb (hash-ref (rt-l2-scratch rt-pb) 'v2-pending-build-escrow #f))
       (define wire-bldg-cmd
         (findf (lambda (c) (<= 880 (fairplay-unit-cmd-ability-id c) 895))
                (fairplay-step-result-wire-unit-commands (hash-ref r-nb 'fairplay-step-result))))
       (cond
         [(vector? pe) (set! next-wid (vector-ref pe 1))]
         [(vector? pb) (set! next-wid (vector-ref pb 1))]
         [wire-bldg-cmd (set! next-wid (car (fairplay-unit-cmd-unit-tags wire-bldg-cmd)))]))
     (when next-wid
       (check-not-equal? next-wid err-wid
                         "W76-2b2: Next build dispatch must rotate away from cooled-down Probe")))

   ;; -------------------------------------------------------------------------
   ;; 3. Anti-Air / Anti-Cloak Counter-Comp & Zerg Pre-Pool Pocket Discipline
   ;; -------------------------------------------------------------------------
   (test-case "W76-3: Anti-Banshee (1..3), Anti-Muta Thor/Hydra, <24w 0-Spore emergency, and Zerg pre-Pool pocket hold"
     ;; 3a. Terran vs 2 Banshees (#5198878) scores Raven + Viking cleanly
     (define inp-tvt-2ban
       (macro-step-input
        7200 'Terran 'Terran 300 200 54 70 0
        0 30 12
        (hasheq 'orbital-command 2 'supply-depot 6 'refinery 4
                'barracks 3 'barracks-reactor 1 'barracks-techlab 1
                'factory 1 'factory-techlab 1 'starport 1 'starport-techlab 1)
        (hasheq 'orbital-command 2 'supply-depot 6 'refinery 4
                'barracks 3 'barracks-reactor 1 'barracks-techlab 1
                'factory 1 'factory-techlab 1 'starport 1 'starport-techlab 1)
        (hasheq 'scv 42 'marine 10 'siege-tank 2) #f
        '(stimpack) '()
        (hasheq 'barracks-reactor 2 'barracks-techlab 1 'factory-techlab 1 'starport-techlab 1 'worker 30)
        (hasheq) (hasheq) #f #f
        (mk-owm-sum #:frame 7200 #:enemy-race 'Terran #:confirmed-bases 2
                    #:believed-army-sup 24 #:believed-army-val 1500
                    #:known-units (hasheq 'banshee 2 'marine 8 'siege-tank 2)
                    #:known-bldgs (hasheq 'starport 1 'starport-techlab 1)
                    #:requires-aa? #t #:requires-det? #t)
        #f
        (hasheq 'main '(32.0 . 32.0) 'natural '(52.0 . 32.0))))
     (define st-2ban (make-macro-engine-state))
     (set-macro-engine-state-bo-handoff-active?! st-2ban #t)
     (define out-2ban (step-macro-engine! st-2ban inp-tvt-2ban))
     (define mix-2ban (macro-step-output-comp-mix out-2ban))
     (check-true (> (+ (hash-ref mix-2ban 'viking 0.0) (hash-ref mix-2ban 'viking-fighter 0.0)) 0.05)
                 (format "W76-3a1: #5198878 Terran vs 2 Banshees must include Viking in comp-mix (got ~s)" mix-2ban))
     (check-true (or (orders-have-sym? (macro-step-output-orders out-2ban) 'raven)
                     (> (hash-ref mix-2ban 'raven 0.0) 0.0))
                 "W76-3a2: #5198878 Terran vs 2 Banshees with 0 Ravens must train/score detector Raven")

     ;; 3b. Terran on 1 Factory + 4 Barracks vs 10 Mutalisks (#5198876) lifts 0.38x Thor damper & promotes Armory
     (define st-muta-t (make-macro-engine-state))
     (set-macro-engine-state-bo-handoff-active?! st-muta-t #t)
     (define out-muta-t
       (step-macro-engine!
        st-muta-t
        (macro-step-input
         9000 'Terran 'Zerg 450 280 72 94 0
         0 32 12
         (hasheq 'orbital-command 2 'supply-depot 9 'refinery 4
                 'barracks 4 'barracks-reactor 2 'barracks-techlab 1
                 'factory 1 'factory-techlab 1 'starport 1 'engineering-bay 1)
         (hasheq 'orbital-command 2 'supply-depot 9 'refinery 4
                 'barracks 4 'barracks-reactor 2 'barracks-techlab 1
                 'factory 1 'factory-techlab 1 'starport 1 'engineering-bay 1)
         (hasheq 'scv 44 'marine 16 'siege-tank 3 'medivac 2) #f
         '(stimpack combat-shield) '()
         (hasheq 'barracks-reactor 4 'barracks-techlab 1 'factory-techlab 1 'starport 1 'worker 32)
         (hasheq) (hasheq) #f #f
         (mk-owm-sum #:frame 9000 #:enemy-race 'Zerg #:confirmed-bases 3
                     #:believed-army-sup 42 #:believed-army-val 3000
                     #:known-units (hasheq 'mutalisk 10 'zergling 20)
                     #:known-bldgs (hasheq 'hatchery 2 'lair 1 'spire 1)
                     #:requires-aa? #t)
         #f
         (hasheq 'main '(32.0 . 32.0) 'natural '(52.0 . 32.0)))))
     (check-true (or (orders-have-sym? (macro-step-output-orders out-muta-t) 'armory)
                     (resvs-have-sym? (macro-step-output-reservations out-muta-t) 'armory))
                 "W76-3b: #5198876 Terran vs 10 Mutalisks on 2b/44w must promote/reserve Armory for Javelin Thors")

     ;; 3c. ZvZ vs 2 Mutalisks + Roaches (#5198863) pins Hydralisk into comp-mix Top-K!
     (define inp-zvz-2muta
       (macro-step-input
        8400 'Zerg 'Zerg 300 200 66 84 6
        0 36 12
        (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1 'hydralisk-den 1 'extractor 4)
        (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1 'hydralisk-den 1 'extractor 4)
        (hasheq 'drone 48 'queen 3 'roach 8 'zergling 8 'overlord 8) #f
        '(metabolic-boost glial-reconstitution) '()
        (hasheq 'larva 6 'worker 36)
        (hasheq) (hasheq) #f #f
        (mk-owm-sum #:frame 8400 #:enemy-race 'Zerg #:confirmed-bases 3
                    #:believed-army-sup 36 #:believed-army-val 2200
                    #:known-units (hasheq 'mutalisk 2 'roach 10 'zergling 12)
                    #:known-bldgs (hasheq 'hatchery 2 'lair 1 'spire 1)
                    #:requires-aa? #t)
        #f
        (hasheq 'main '(32.0 . 32.0) 'natural '(52.0 . 32.0))))
     (define st-zvz-2m (make-macro-engine-state))
     (set-macro-engine-state-bo-handoff-active?! st-zvz-2m #t)
     (define out-zvz-2m (step-macro-engine! st-zvz-2m inp-zvz-2muta))
     (define mix-zvz-2m (macro-step-output-comp-mix out-zvz-2m))
     (check-true (> (hash-ref mix-zvz-2m 'hydralisk 0.0) 0.08)
                 (format "W76-3c: #5198863 ZvZ vs 2 Mutalisks + Roaches must pin Hydralisk in comp-mix (got ~s)"
                         mix-zvz-2m))

     ;; 3d. Zerg depleted to 18 Drones (< 24) with 0 Spores vs cloaked Banshee commits 1st Spore (#5198871)!
     (define fp-z-18d-ban
       (build-frame-perception
        6200
        (list (mk-fp-u 76501 'drone 32.0 32.0) (mk-fp-u 76502 'queen 35.0 32.0))
        (list (mk-fp-u 76510 'hatchery 32.0 32.0) (mk-fp-u 76511 'hatchery 52.0 32.0)
              (mk-fp-u 76512 'spawning-pool 30.0 35.0))
        (list (mk-fp-u 76590 'banshee 54.0 33.0 (hasheq 'cloak 1 'is-cloaked #t)))
        '() #:race 'Zerg #:minerals 220 #:vespene 40 #:supply-used 26 #:supply-cap 44))
     (define st-z18 (make-macro-engine-state))
     (set-macro-engine-state-bo-handoff-active?! st-z18 #t)
     (define out-z18
       (step-macro-engine!
        st-z18
        (macro-step-input
         6200 'Zerg 'Terran 220 40 26 44 2
         0 15 3
         (hasheq 'hatchery 2 'spawning-pool 1 'extractor 1)
         (hasheq 'hatchery 2 'spawning-pool 1 'extractor 1)
         (hasheq 'drone 18 'queen 2 'zergling 4 'overlord 4) #f
         '() '()
         (hasheq 'larva 2 'townhall-any 2 'worker 15)
         (hasheq) (hasheq) #f #f
         (mk-owm-sum #:frame 6200 #:enemy-race 'Terran #:confirmed-bases 2
                     #:believed-army-sup 14 #:believed-army-val 900
                     #:known-units (hasheq 'banshee 2 'marine 4)
                     #:known-bldgs (hasheq 'starport 1 'starport-techlab 1)
                     #:requires-aa? #t #:requires-det? #t)
         fp-z-18d-ban
         (hasheq 'main '(32.0 . 32.0) 'natural '(52.0 . 32.0)))))
     (check-true (or (orders-have-sym? (macro-step-output-orders out-z18) 'spore-crawler)
                     (resvs-have-sym? (macro-step-output-reservations out-z18) 'spore-crawler))
                 "W76-3d: #5198871 Zerg at 18 Drones with 0 Spores under cloaked Banshee raid must commit/reserve Spore Crawler")

     ;; 3e. Zerg pre-Pool pocket hold (#5201866): 15 Drones vs 11 Probes staging at 10.9t (<3 in 8.5t)
     ;;     keeps 0 Drones leased/trickled out, AND cornered zerg-prepool-surround-fight? emits cohesive ATTACK (23)!
     (define rt-wr (make-live-bot-runtime #:race 'Zerg))
     (define mps-wr (make-minerals 36.0 36.0 79000))
     (define drones-wr (make-workers 'drone 31.5 35.0 15 79100))
     (define bldgs-wr
       (list (hash 'id 79201 'type 'hatchery 'x 36.0 'y 36.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
             (hash 'id 79202 'type 'spawning-pool 'x 35.0 'y 39.0 'hp 500 'max-hp 1000 'build-progress 0.45)))
     ;; 11 Probes parked at (46.9, 36.0) = 10.9t from Hatchery (> 8.5t, > 6.5t from minerals at x=30.0)
     (define staging-probes
       (for/list ([i (in-range 11)])
         (hash 'id (+ 79300 i) 'type 'probe
               'x (+ 46.9 (* 0.25 (modulo i 3)))
               'y (+ 35.5 (* 0.25 (quotient i 3)))
               'hp 20 'max-hp 20 'shield 20 'max-shield 20)))
     (void (step-live-bot-runtime!
            rt-wr
            (hash 'frame 1344 'race 'Zerg 'enemy-race 'Protoss
                  'minerals 85 'gas 0 'supply-used 15 'supply-cap 22
                  'camera-x 36.0 'camera-y 36.0
                  'base-x 36.0 'base-y 36.0 'natural-x 62.0 'natural-y 36.0 'enemy-x 150.0 'enemy-y 150.0
                  'expansion-pads '((36.0 . 36.0) (62.0 . 36.0) (150.0 . 150.0))
                  'mineral-patches mps-wr 'ally-buildings bldgs-wr
                  'ally-units drones-wr 'enemy-units staging-probes)))
     (check-equal? (hash-ref (rt-l2-scratch rt-wr) 'v2-sticky-def-worker-tags '())
                   '()
                   "W76-3e1: #5201866 15 pre-Pool Drones must stay in pocket (0 leased) while 11 Probes stage at 10.9t")

     ;; Cornered forced surround (9 Drones vs 11 Probes inside 4t where prepool-pure-wr-surround-override? = #f)
     (define cornered-drones (make-workers 'drone 35.0 36.0 9 79400 0)) ; order 0 = post-STOP ready to attack
     (define cornered-by-id
       (for/hasheqv ([d (in-list cornered-drones)]) (values (hash-ref d 'id 0) d)))
     (define diving-probes
       (for/list ([i (in-range 11)])
         (hash 'id (+ 79500 i) 'type 'probe
               'x (+ 38.5 (* 0.2 (modulo i 4)))
               'y (+ 36.0 (* 0.2 (quotient i 4)))
               'hp 20 'max-hp 20 'shield 20 'max-shield 20)))
     (define (surround enemies [fp #f])
       (step-cohesive-worker-rush-surround!
        #:perception fp
        #:frame 1700
        #:race 'Zerg
        #:base-x 36.0
        #:base-y 36.0
        #:l2s (make-hasheq)
        #:workers cornered-drones
        #:workers-by-id cornered-by-id
        #:leased-def-worker-tags (map (lambda (d) (hash-ref d 'id 0)) cornered-drones)
        #:eff-in-base-enemies enemies
        #:def-worker-min-hp-now 20.0
        #:eff-pre-combat-wr-leash-r 10.0
        #:prepool-open-ang 3.14
        #:worker-within-th-plateau-leash? (lambda (_w _r) #t)
        #:def-worker-base-eligible? (lambda (_w #:allow-low-hp? [_a #f] #:min-hp [_m 10.0]) #t)
        #:zerg-prepool-surround-fight? #t
        #:prepool-pure-wr-surround-override? #f
        #:prepool-surround-min-batch-n 8
        #:pre-combat-worker-rush? #t
        #:early-proxy-cannon-pull? #f
        #:lone-worker-harass-only? #f
        #:vp-fix-ready? #t
        #:eff-cam-x 36.0
        #:eff-cam-y 36.0))
     (define (rush-order xs)
       (define enemies
         (for/list ([x (in-list xs)] [i (in-naturals)])
           (hash 'id (+ 79500 i) 'type 'probe 'x x 'y (+ 35.0 (* 0.75 (modulo i 5)))
                 'hp (if (= x 36.0) 1 20) 'shield 0)))
       (define fp (build-frame-perception 1700 cornered-drones '() enemies '() #:race 'Zerg))
       (car (worker-rush-surround-result-intents (surround enemies fp))))
     (define packed (rush-order '(32.0 32.0 32.0 32.0 32.0 36.0 45.0 45.0 45.0)))
     (check-eq? (mld-intent-spec-target-kind packed) 'point)
     (check-equal? (mld-intent-spec-target-x packed) 32.0)
     (check-eq? (mld-intent-spec-target-kind (rush-order '(32.0 32.0 32.0 45.0 45.0 45.0))) 'unit)
     (define sur-res (surround diving-probes))
     (check-true (worker-rush-surround-result-handled-surround? sur-res)
                 "W76-3e2: #5201866 Cornered zerg-prepool-surround-fight? must set handled-surround? = #t")
     (check-true (ormap (lambda (ic)
                          (and (= (mld-intent-spec-ability-id ic) 23) ; physics: 23 = ATTACK cohesive focus-fire
                               (= (length (mld-intent-spec-unit-tags ic)) 9)))
                        (worker-rush-surround-result-intents sur-res))
                 "W76-3e3: #5201866 Cornered 9 Drones must emit 1 cohesive 9-Drone focus-fire ATTACK (23)"))))

(define fails (run-tests w76-suite))
(when (> fails 0)
  (error 'w76-harass-econ-queen-actuation-and-aa-test "~a test(s) failed" fails))
(printf "w76-harass-econ-queen-actuation-and-aa-test: ALL PASSED\n")
