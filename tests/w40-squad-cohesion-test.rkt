#lang racket/base

;; =============================================================================
;; `tests/w40-squad-cohesion-test.rkt`
;; Wave 40 Lane 1 (`w40-squad-cohesion`) Standalone Verification Suite:
;;   1. Macro-scaled `regroup-sup-floor` (0.68 * believed-enemy-front-sup up to
;;      72..84 supply when workers >= 44 and not home-breach?, releasing at >=184).
;;   2. Block >16.0t `'reinforce-staging -> 'main-army` merges during active
;;      `'commit`/`'retreat` or <=22.0t engagement; cohesive 20..26t rear convoy.
;;   3. Replace global `sup-used >= 165..170` commit locks with local cohesive
;;      vanguard supply + post-casualty `'commit -> 'regroup` link-up pullback.
;;   4. 1st `WarpPrism` `'main-army` escort (2nd to `'harass-prong-a`, forward
;;      escort warps into `'main-army`) + 34.0t armed-cluster sim target behind
;;      isolated outer `Pylon`/`SupplyDepot`.
;; =============================================================================

(require rackunit
         rackunit/text-ui
         racket/list
         racket/math
         "../lib/sc2-game-constants.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/opponent-world-model.rkt"
         "../lib/macro/macro-types.rkt"
         "../lib/tactics/tactics-types.rkt"
         "../lib/tactics/combat-sim.rkt"
         "../lib/tactics/squad-registry.rkt"
         (only-in "../lib/tactics/transport-drop-micro.rkt"
                  COUNTER-DROP-DEFENSE-POWER-MULT
                  plan-counter-drop-defense
                  counter-drop-plan-orders
                  counter-drop-order-unit-type)
         (only-in "../lib/tactics/order-ledger.rkt" make-order-ledger)
         (only-in "../lib/tactics/squad-abilities.rkt" make-squad-ability-state step-squad-abilities!)
         (only-in "../lib/tactics/squad-micro.rkt"
                  sanitize-disjoint-squad-batches
                  step-squad-micro!)
         (only-in "../lib/tactics/tactics-engine.rkt"
                  assert-disjoint-squad-commands!)
         "../lib/tactics/overlord-vision-network.rkt"
         "../lib/plan/endgame-supply-cycling.rkt")

(define next-id 500000)
(define (fresh-id!)
  (set! next-id (add1 next-id))
  next-id)

(define (mk-unit sym x y
                 #:id [id #f]
                 #:hp [hp #f]
                 #:shield [sh #f]
                 #:energy [en 0.0]
                 #:flying? [fly? #f]
                 #:cargo [cargo 0])
  (define p (lookup-sim-unit-profile sym))
  (define mhp (sim-unit-profile-max-hp p))
  (define msh (sim-unit-profile-max-shield p))
  (hasheq 'id (or id (fresh-id!))
          'type sym
          'unit-type sym
          'x (exact->inexact x)
          'y (exact->inexact y)
          'hp (exact->inexact (or hp mhp))
          'health (exact->inexact (or hp mhp))
          'max-hp (exact->inexact mhp)
          'max-health (exact->inexact mhp)
          'shield (exact->inexact (or sh msh))
          'max-shield (exact->inexact msh)
          'energy (exact->inexact en)
          'build-progress 1.0
          'flying? (or fly? (sim-unit-profile-flying? p))
          'is-burrowed #f
          'cargo-space-taken cargo
          'weapon-cooldown 0.0
          'orders '()
          'buffs '()))

(define (mk-bldg sym x y #:id [id #f] #:hp [hp 1000.0] #:sh [sh 1000.0] #:cargo [cargo 0])
  (hasheq 'id (or id (fresh-id!))
          'type sym
          'unit-type sym
          'x (exact->inexact x)
          'y (exact->inexact y)
          'hp (exact->inexact hp)
          'health (exact->inexact hp)
          'max-hp (exact->inexact hp)
          'max-health (exact->inexact hp)
          'shield (exact->inexact sh)
          'max-shield (exact->inexact sh)
          'energy 0.0
          'build-progress 1.0
          'flying? #f
          'is-burrowed #f
          'cargo-space-taken cargo
          'assigned-harvesters 16
          'ideal-harvesters 16
          'orders '()
          'buffs '()))

(define (mk-many sym n cx cy [spread 2.0] #:flying? [fly? #f] #:cargo [cargo 0])
  (for/list ([i (in-range n)])
    (define ang (* i 0.75))
    (define r (* spread (sqrt (/ (exact->inexact (add1 i)) (exact->inexact (max 1 n))))))
    (mk-unit sym (+ cx (* r (cos ang))) (+ cy (* r (sin ang)))
             #:flying? fly? #:cargo cargo)))

(define (dist2d x1 y1 x2 y2)
  (sqrt (+ (sqr (- x1 x2)) (sqr (- y1 y2)))))

(define (mk-owm-summary frame erace bel-sup bel-val [bldg-counts (hasheq)] [siege-cnt 0])
  (opponent-world-summary
   frame erace 4 8 4 68 0 #f #f #f #f
   18000 7000 2600 1800 1200 0 0
   (exact->inexact bel-sup) (exact->inexact bel-val)
   400.0 200.0
   (exact->inexact bel-sup) (exact->inexact bel-val)
   (exact->inexact (* 0.5 bel-sup))
   10 #f #f #f #f #f 0 siege-cnt
   (hasheq) bldg-counts))

;; -----------------------------------------------------------------------------
;; 1. P0 Macro-Scaled `regroup-sup-floor` vs 110+ Supply Enemy Deathball
;; -----------------------------------------------------------------------------
(define w40-squad-cohesion-suite
  (test-suite
   "Wave 40 Lane 1 Squad Cohesion & Convoy Suite"

(test-case "A new flank cannot alternate a withdrawing army between retreat and commit"
  (for* ([gap '(10 11 12 13 14 15 16 18)] [tanks '(5 10)] [reserve? '(#t #f)])
    (define reg (make-squad-registry))
    (define bases (list (mk-bldg 'hatchery 32.0 32.0 #:hp 1500.0 #:sh 0.0)
                        (mk-bldg 'hatchery 52.0 32.0 #:hp 1500.0 #:sh 0.0)))
    (define army (mk-many 'roach 10 105.0 100.0 1.2))
    (define reserve (mk-many 'roach (if reserve? 10 0) 62.0 62.0 1.5))
    (define allies (append (mk-many 'drone 44 34.0 34.0 2.0) army reserve))
    (for ([u (in-list reserve)])
      (hash-set! (squad-registry-tag-owner reg) (hash-ref u 'id) 'reinforce-staging))
    (for ([u (in-list army)])
      (hash-set! (squad-registry-tag-owner reg) (hash-ref u 'id) 'main-army))
    (define main (hash-ref (squad-registry-squads reg) 'main-army))
    (set-squad-record-state! main 'commit)
    (set-squad-record-state-entered-frame! main 15000)
    (define wall (append (mk-many 'siege-tank-sieged tanks (+ 105.0 gap) 100.0 1.4)
                         (mk-many 'marine 12 (+ 105.0 gap) 100.0 1.5)))
    (define targets (list (mk-bldg 'command-center 122.0 100.0 #:hp 1500.0 #:sh 0.0)
                          (mk-bldg 'command-center 120.0 50.0 #:hp 1500.0 #:sh 0.0)))
    (define intent
      (make-default-macro-tactical-intent
       #:posture 'counter-timing #:timing-attack-ready? #t #:harass-enabled? #f
       #:primary-objective-xy '(150.0 . 150.0)
       #:defend-bases-xy '((32.0 . 32.0) (52.0 . 32.0))))
    (define (observe frame units enemies buildings)
      (define-values (views _n _h)
        (step-squad-registry!
         reg (build-frame-perception frame units bases enemies buildings
                                     #:supply-used 96 #:supply-cap 130 #:race 'Zerg)
         (mk-owm-summary frame 'Terran 27.0 1975.0 (hasheq 'orbital-command 2) 2) intent))
      (define meta (hash-ref (squad-registry-tether-map reg) 0))
      (define view (findf (lambda (v) (eq? (squad-view-id v) 'main-army)) views))
      (list (squad-view-state view)
            (and (memq 'main-army (hash-ref meta 'cohort-retreat-sids '())) #t)
            (squad-record-state-entered-frame main)))
    ;; The scouting update arrives one step into the retreat.
    (define trace
      (for/list ([frame (in-range 15040 15064 4)])
        (observe frame allies wall (if (= frame 15040) '() targets))))
    (define label (format "gap ~a, tanks ~a, reserve ~a" gap tanks reserve?))
    (check-true (second (car trace)) label)
    (for ([tick (in-list trace)] #:when (second tick))
      (check-not-equal? (first tick) 'commit label))
    ;; With no further inputs changing, neither state nor entry time should
    ;; keep switching once the scouting update has been processed.
    (check-equal? (cdr trace) (make-list 5 (second trace)) label)
    (when (and (= gap 14) (= tanks 5) (not reserve?))
      (check-equal? trace (make-list 6 '(retreat #t 15040)))
      (define clear (for/list ([u (in-list allies)])
                      (if (memq u army) (hash-update u 'x (lambda (x) (- x 6.0))) u)))
      (check-equal? (observe 15156 clear wall targets) '(commit #f 15156))
      (check-= (squad-record-objective-y main) 50.0 1.0))))

(test-case "W40-1: Macro regroup-sup-floor holds 24..48-sup waves vs 115-sup enemy deathball until >=78 sup or >=184 total sup"
  (define nexuses-5
    (for/list ([bidx (in-range 5)])
      (mk-bldg 'nexus (+ 34.0 (* bidx 12.0)) (+ 34.0 (* bidx 10.0)))))
  (define probes-70
    (apply append
           (for/list ([bidx (in-range 5)])
             (mk-many 'probe 14 (+ 34.0 (* bidx 12.0)) (+ 34.0 (* bidx 10.0)) 1.8))))
  (define base-pts
    (for/list ([bidx (in-range 5)])
      (cons (+ 34.0 (* bidx 12.0)) (+ 34.0 (* bidx 10.0)))))
  (define intent
    (make-default-macro-tactical-intent
     #:posture 'macro-expand
     #:harass-enabled? #f
     #:primary-objective-xy '(152.0 . 152.0)
     #:defend-bases-xy base-pts))
  ;; Enemy deathball: 8,400 believed army value (~120 supply -> 0.68 * 120 = 81.6, capped by 70-worker cap = 84.0)
  (define owm-heavy (mk-owm-summary 18000 'Terran 120.0 8400.0 (hasheq 'orbital-command 4 'barracks 8) 6))

  ;; 1a. 24-supply wave (8 Stalkers + 4 Zealots) MUST NOT promote out of 'reinforce-staging!
  (define reg (make-squad-registry))
  (define wave-24 (append (mk-many 'stalker 8 58.0 54.0 1.5)
                          (mk-many 'zealot 4 59.0 54.5 1.5)))
  (define fp-24
    (build-frame-perception 18000 (append probes-70 wave-24) nexuses-5 '() '()
                            #:minerals 900 #:vespene 450 #:supply-used 94 #:supply-cap 200 #:race 'Protoss))
  (step-squad-registry! reg fp-24 owm-heavy intent)
  (check-equal? (length (squad-registry-tags-for reg 'main-army)) 0
                "24-supply wave on 5 bases (70 Probes) must hold in reinforce-staging against 120-sup enemy")
  (check-equal? (length (squad-registry-tags-for reg 'reinforce-staging)) 12)

  ;; 1b. 48-supply wave (16 Stalkers + 8 Zealots < 81.6 floor) STILL holds cohesively in reinforce-staging!
  (define wave-48 (append wave-24
                          (mk-many 'stalker 8 58.5 55.0 1.5)
                          (mk-many 'zealot 4 59.5 55.0 1.5)))
  (define fp-48
    (build-frame-perception 18040 (append probes-70 wave-48) nexuses-5 '() '()
                            #:minerals 900 #:vespene 450 #:supply-used 118 #:supply-cap 200 #:race 'Protoss))
  (step-squad-registry! reg fp-48 owm-heavy intent)
  (check-equal? (length (squad-registry-tags-for reg 'main-army)) 0
                "48-supply wave must still hold for cohesive deathball mass against 120-sup enemy")

  ;; 1c. Under Wave 41 200/200 maxout deathball parity (70w >= 60, 120e >= 100 -> 0.82 * 120 = 98.4 floor, cap 116),
  ;;     84-supply (154/200) still holds, and 100-supply (170/200 >= 98.4) promotes cohesively to 'main-army!
  (define wave-84 (append wave-48
                          (mk-many 'immortal 5 57.5 54.0 1.5)
                          (mk-many 'archon 4 58.0 53.5 1.5))) ; 48 + 20 + 16 = 84 supply
  (define fp-84
    (build-frame-perception 18080 (append probes-70 wave-84) nexuses-5 '() '()
                            #:minerals 600 #:vespene 300 #:supply-used 154 #:supply-cap 200 #:race 'Protoss))
  (step-squad-registry! reg fp-84 owm-heavy intent)
  (check-equal? (length (squad-registry-tags-for reg 'main-army)) 0
                "84-supply (154/200) holds against 120-sup maxout deathball until >= 98.4 army supply")
  (define wave-100 (append wave-84
                           (mk-many 'immortal 2 57.2 53.8 1.5)
                           (mk-many 'archon 2 58.2 53.2 1.5))) ; 84 + 8 + 8 = 100 supply (>= 98.4 floor)
  (define fp-100
    (build-frame-perception 18090 (append probes-70 wave-100) nexuses-5 '() '()
                            #:minerals 400 #:vespene 200 #:supply-used 170 #:supply-cap 200 #:race 'Protoss))
  (step-squad-registry! reg fp-100 owm-heavy intent)
  (check-equal? (length (squad-registry-tags-for reg 'main-army)) (length wave-100)
                "100-supply (170/200) cohesive deathball promotes together into main-army")
  (check-equal? (length (squad-registry-tags-for reg 'reinforce-staging)) 0)

  ;; 1d. Near-maxout release (>= 184 supply-used) immediately releases even a 24-supply cohort
  (define reg-max (make-squad-registry))
  (define fp-184
    (build-frame-perception 18100 (append probes-70 wave-24) nexuses-5 '() '()
                            #:minerals 1200 #:vespene 600 #:supply-used 184 #:supply-cap 200 #:race 'Protoss))
  (step-squad-registry! reg-max fp-184 owm-heavy intent)
  (check-equal? (length (squad-registry-tags-for reg-max 'main-army)) 12
                "supply-used >= 184 releases regroup immediately")

  ;; 1e. Negative Guard: Small enemy army (< 24 supply, e.g. 14 supply = 980 val) releases 24-sup army immediately!
  (define reg-small-e (make-squad-registry))
  (define owm-small (mk-owm-summary 18100 'Terran 14.0 980.0))
  (step-squad-registry! reg-small-e fp-24 owm-small intent)
  (check-equal? (length (squad-registry-tags-for reg-small-e 'main-army)) 12
                "Enemy army < 24 supply releases 24-sup cohort immediately even with 70 workers"))

;; -----------------------------------------------------------------------------
;; 2. P0 Block >16t Merges Into Active 'commit & Cohesive 20..26t Rear Convoy
;; -----------------------------------------------------------------------------
(test-case "A forward reinforcement joins the approaching vanguard from its own side"
  (define nexus (list (mk-bldg 'nexus 142.5 33.5)))
  (define intent
    (make-default-macro-tactical-intent
     #:posture 'cheese-commit #:timing-attack-ready? #t #:harass-enabled? #f
     #:primary-objective-xy '(33.5 . 138.5)
     #:defend-bases-xy '((142.5 . 33.5))))
  (define escort (mk-many 'stalker 2 92.0 84.0 1.0))
  (define ray (mk-unit 'void-ray 85.0 128.0))
  (define (meet enemies)
    (define reg (make-squad-registry))
    (define (step tick additions)
      (define fp
        (build-frame-perception tick (append escort additions) nexus enemies '()
                                #:supply-used (if (null? additions) 26 30)
                                #:supply-cap 39 #:race 'Protoss))
      (define-values (views _nd _hb) (step-squad-registry! reg fp #f intent))
      (void))
    (step 4960 '())
    (step 4988 (list ray))
    (define sq (hash-ref (squad-registry-squads reg) 'reinforce-staging))
    (check-equal? (squad-registry-owner-of reg (hash-ref ray 'id)) 'reinforce-staging)
    (define x (squad-record-anchor-x sq))
    (define y (squad-record-anchor-y sq))
    (when (null? enemies)
      (check-equal? (squad-record-state sq) 'stage)
      (check-true (< (dist2d x y 92.0 84.0) CONVOY-LINK-DIST-TILES))
      (step 5112 (list (hash-set* ray 'x x 'y y)))
      (check-equal? (squad-registry-owner-of reg (hash-ref ray 'id)) 'main-army))
    y)
  (check-true (> (meet '()) 84.0))
  (check-true (< (meet (mk-many 'marine 4 89.0 109.0 1.0)) 84.0)))

(test-case "Only an idle forward fighter gets a clear route to the advancing squad"
  (define nexus (list (mk-bldg 'nexus 142.5 33.5)))
  (define intent
    (make-default-macro-tactical-intent
     #:posture 'cheese-commit #:timing-attack-ready? #t #:harass-enabled? #f
     #:primary-objective-xy '(33.5 . 138.5)
     #:defend-bases-xy '((142.5 . 33.5))))
  (define escort (mk-many 'stalker 3 92.0 84.0 1.0))
  (define rear (mk-unit 'adept 139.0 35.0))
  (define ray (mk-unit 'void-ray 85.0 128.0))
  (define ground (mk-unit 'stalker 85.0 128.0))
  (define (march unit #:walk [walk (lambda (x y) #t)] #:turrets [turrets '()]
                 #:wave [wave '()])
    (define reg (make-squad-registry))
    (define (step frame additions)
      (define fp
        (build-frame-perception frame (append escort additions) nexus '() turrets
                                #:supply-used (if (null? additions) 26 32)
                                #:supply-cap 39 #:race 'Protoss
                                #:map-grids (hasheq 'pathing-ref walk)))
      (define-values (views _nd _hb) (step-squad-registry! reg fp #f intent))
      (define budget
        (make-default-fairplay-tactical-budget #:frame frame #:cam-x 92.0 #:cam-y 84.0))
      (findf (lambda (b) (and (eq? (tactical-command-batch-squad-id b) 'reinforce-staging)
                              (memv (hash-ref unit 'id) (tactical-command-batch-unit-tags b))))
             (step-squad-micro! reg (make-squad-ability-state) fp views budget (make-order-ledger))))
    (void (step 4960 '()))
    (step 4988 (cons unit wave)))
  (define (cliff x y) (not (= y 110)))
  (for ([unit (in-list (list ray ground))])
    (define move (if (eq? unit ray) (march unit #:walk cliff #:wave (list rear)) (march unit)))
    (check-not-false move)
    (check-equal? (tactical-command-batch-unit-tags move) (list (hash-ref unit 'id)))
    (check-equal? (tactical-command-batch-kind move) 'batch-move)
    (check-true (<= (dist2d (tactical-command-batch-target-x move)
                            (tactical-command-batch-target-y move) 92.0 84.0)
                    CONVOY-LINK-DIST-TILES)))
  (check-false (march ground #:walk cliff))
  (check-false (march ray #:turrets (list (mk-bldg 'missile-turret 88.0 110.0))))
  (check-false (march (hash-set ray 'orders (list (hasheq 'ability-id 16))))))

(test-case "W40-2: Active commit blocks >16t mid-map merges (even at 174 sup) & stages convoy 20..26t behind front"
  (define nexuses-6
    (for/list ([bidx (in-range 6)])
      (mk-bldg 'nexus (+ 34.0 (* bidx 10.0)) (+ 34.0 (* bidx 8.0)))))
  (define probes-74
    (apply append
           (for/list ([bidx (in-range 6)])
             (mk-many 'probe (if (< bidx 2) 13 12) (+ 34.0 (* bidx 10.0)) (+ 34.0 (* bidx 8.0)) 1.8))))
  (define base-pts
    (for/list ([bidx (in-range 6)])
      (cons (+ 34.0 (* bidx 10.0)) (+ 34.0 (* bidx 8.0)))))
  (define intent
    (make-default-macro-tactical-intent
     #:posture 'counter-timing
     #:timing-attack-ready? #t
     #:harass-enabled? #f
     #:primary-objective-xy '(150.0 . 150.0)
     #:defend-bases-xy base-pts))
  ;; Healthy 88-sup vanguard winning in 'commit at (136, 136) vs small 18-sup enemy force (with >=4 siege structures)
  (define vanguard-88
    (append (mk-many 'stalker 22 136.0 136.0 2.0)
            (mk-many 'immortal 6 136.5 136.5 1.5)
            (mk-many 'archon 5 137.0 137.0 1.5)))
  (define light-enemy
    (append (mk-many 'marine 8 146.0 146.0 1.5)
            (mk-many 'siege-tank-sieged 2 148.0 148.0 1.5)))
  (define enemy-cannons-2 (list (mk-bldg 'bunker 147.0 147.0 #:hp 400.0 #:sh 0.0 #:cargo 2)))
  (define reg (make-squad-registry))
  (define fp1
    (build-frame-perception 20000 (append probes-74 vanguard-88) nexuses-6 light-enemy enemy-cannons-2
                            #:supply-used 162 #:supply-cap 200 #:race 'Protoss))
  (define-values (svs1 _nd1 _hb1) (step-squad-registry! reg fp1 #f intent))
  (define mv1 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs1))
  (check-equal? (squad-view-state mv1) 'commit)

  ;; Spawn 24-supply reinforcement wave 30.0t behind vanguard at (115, 115) (dist ~29.7t <= old 34t/48t, > 16.0t!)
  ;; at global supply 176/200 (>= 168)!
  (define reinf-30t
    (append (mk-many 'stalker 6 115.0 115.0 1.2)
            (mk-many 'zealot 6 115.5 115.5 1.2)))
  (define fp2
    (build-frame-perception 20024 (append probes-74 vanguard-88 reinf-30t) nexuses-6 light-enemy enemy-cannons-2
                            #:supply-used 176 #:supply-cap 200 #:race 'Protoss))
  (define-values (svs2 _nd2 _hb2) (step-squad-registry! reg fp2 #f intent))
  (define rv2 (findf (lambda (sv) (eq? (squad-view-id sv) 'reinforce-staging)) svs2))
  (check-not-false rv2 "Reinforcements 29.7t (>16t) behind active commit vanguard must NOT merge into CG 1")
  (check-equal? (length (squad-view-unit-tags rv2)) 12)
  (check-equal? (squad-view-state rv2) 'stage
                "Cohesive convoy >16t behind active commit holds 'stage at rear staging pocket")
  (define rs-rec (hash-ref (squad-registry-squads reg) 'reinforce-staging))
  (define d-pocket-to-vg
    (dist2d (squad-record-anchor-x rs-rec) (squad-record-anchor-y rs-rec) 136.3 136.3))
  (check-true (and (>= d-pocket-to-vg 19.5) (<= d-pocket-to-vg 26.5))
              (format "Expected convoy rear staging anchor 20..26t behind vanguard, got ~a" d-pocket-to-vg))

  ;; Once convoy walks within <=16.0t of vanguard (at (127, 127), dist ~13.1t <= 16.0t), it merges cleanly into CG 1!
  (define reinf-arrived
    (for/list ([u (in-list reinf-30t)] [idx (in-naturals)])
      (hash-set* u 'x (+ 127.0 (* 0.2 (modulo idx 4))) 'y (+ 127.0 (* 0.2 (quotient idx 4))))))
  (define fp3
    (build-frame-perception 20060 (append probes-74 vanguard-88 reinf-arrived) nexuses-6 light-enemy enemy-cannons-2
                            #:supply-used 176 #:supply-cap 200 #:race 'Protoss))
  (step-squad-registry! reg fp3 #f intent)
  (check-equal? (length (squad-registry-tags-for reg 'reinforce-staging)) 0
                "Convoy arrived within <=16.0t merges cleanly into main-army")
  (check-equal? (length (squad-registry-tags-for reg 'main-army)) (+ (length vanguard-88) (length reinf-arrived))))

;; -----------------------------------------------------------------------------
;; 3. P0 Local Vanguard Commit Locks & Post-Casualty 'commit -> 'regroup (Probe 1C)
;; -----------------------------------------------------------------------------
(test-case "W40-3: Depleted 34-sup vanguard at 170/200 global supply pulls back commit -> regroup to link up with 60-sup rear wave"
  (define probes
    (apply append
           (for/list ([bidx (in-range 6)])
             (mk-many 'probe (if (< bidx 4) 13 12) (+ 36.0 (* bidx 12.0)) (+ 36.0 (* bidx 10.0)) 2.0))))
  (define ally-nexuses
    (for/list ([bidx (in-range 6)])
      (mk-bldg 'nexus (+ 36.0 (* bidx 12.0)) (+ 36.0 (* bidx 10.0)))))
  (define intent1
    (macro-tactical-intent 'counter-timing #t 30.0 (cons 148.0 148.0) #f
                           (list (cons 36.0 36.0) (cons 48.0 46.0)) '() #f #f #f))
  (define vanguard-34-close
    (append (mk-many 'stalker 8 139.0 139.0 2.0)
            (mk-many 'immortal 3 139.5 139.5 1.5)
            (mk-many 'zealot 3 140.5 140.5 1.5)))
  (define full-90-vanguard
    (append vanguard-34-close
            (mk-many 'stalker 14 138.0 138.0 2.0)
            (mk-many 'immortal 4 138.5 138.5 1.5)
            (mk-many 'archon 3 139.0 139.0 1.5)))
  (define screen-enemy
    (append (mk-many 'siege-tank-sieged 2 148.0 148.0 2.0)
            (mk-many 'marine 10 145.0 145.0 2.0)
            (mk-many 'marauder 4 145.0 145.0 1.5)))
  (define reg-c (make-squad-registry))
  (define fp-c1
    (build-frame-perception 21000 (append probes full-90-vanguard) ally-nexuses screen-enemy '()
                            #:minerals 800 #:vespene 400 #:supply-used 166 #:supply-cap 200 #:race 'Protoss))
  (define-values (vc1 _ndc1 _hbc1) (step-squad-registry! reg-c fp-c1 #f intent1))
  (define mv-c1 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) vc1))
  (check-equal? (squad-view-state mv-c1) 'commit "90-supply cohesive main-army commits vs forward screen")

  ;; Vanguard drops 90 -> 34 sup at (139, 139) while 60 sup warps 45.3t behind at (107, 107) at 170/200 total supply!
  (define warp-wave-45t
    (append (mk-many 'stalker 15 107.0 107.0 2.0)
            (mk-many 'zealot 15 108.0 108.0 2.0)))
  (define enemy-42sup
    (append screen-enemy
            (mk-many 'siege-tank-sieged 1 149.0 149.0 1.0)
            (mk-many 'marine 4 145.5 145.5 1.5)
            (mk-many 'marauder 2 145.5 145.5 1.5)))
  (define fp-c2
    (build-frame-perception 21080 (append probes vanguard-34-close warp-wave-45t) ally-nexuses enemy-42sup
                            (list (mk-bldg 'bunker 145.0 145.0 #:hp 400.0 #:sh 0.0 #:cargo 4))
                            #:minerals 600 #:vespene 300 #:supply-used 170 #:supply-cap 200 #:race 'Protoss))
  (define-values (vc2 _ndc2 _hbc2) (step-squad-registry! reg-c fp-c2 #f intent1))
  (define mv-c2 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) vc2))
  (define rv-c2 (findf (lambda (sv) (eq? (squad-view-id sv) 'reinforce-staging)) vc2))
  (check-not-false mv-c2)
  (check-not-false rv-c2 "60-sup wave 45.3t behind must stay in reinforce-staging")
  (check-equal? (length (squad-view-unit-tags mv-c2)) 14 "Main-army keeps only the 14 vanguard units (34 sup)")
  (check-equal? (length (squad-view-unit-tags rv-c2)) 30 "Reinforce-staging holds all 30 rear units (60 sup)")
  (check-equal? (squad-view-state mv-c2) 'regroup
                "Depleted 34-sup vanguard at 170/200 global supply must pull back commit -> regroup to link up!")
  (define msq-c2 (hash-ref (squad-registry-squads reg-c) 'main-army))
  (check-true (< (dist2d (squad-record-anchor-x msq-c2) (squad-record-anchor-y msq-c2) 107.5 107.5) 5.0)
              "Regrouping vanguard anchors directly toward safe reinforce-staging rendezvous")

  ;; Once depleted vanguard walks back to (112, 112) (out of 22t enemy engagement & within 24t of (107.5, 107.5)),
  ;; reinforce-staging merges cleanly into main-army (94 supply)!
  (define vanguard-pulled-back
    (for/list ([u (in-list vanguard-34-close)] [idx (in-naturals)])
      (hash-set* u 'x (+ 112.0 (* 0.3 (modulo idx 4))) 'y (+ 112.0 (* 0.3 (quotient idx 4))))))
  (define fp-c3
    (build-frame-perception 21160 (append probes vanguard-pulled-back warp-wave-45t) ally-nexuses enemy-42sup
                            (list (mk-bldg 'bunker 145.0 145.0 #:hp 400.0 #:sh 0.0 #:cargo 4))
                            #:minerals 600 #:vespene 300 #:supply-used 170 #:supply-cap 200 #:race 'Protoss))
  (define-values (vc3 _ndc3 _hbc3) (step-squad-registry! reg-c fp-c3 #f intent1))
  (define mv-c3 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) vc3))
  (check-equal? (length (squad-view-unit-tags mv-c3)) 44
                "Pulled-back vanguard links up with 60-sup reinforce-staging into a single 94-sup deathball")
  (check-equal? (length (squad-registry-tags-for reg-c 'reinforce-staging)) 0))

(test-case "A staged wave retries a missed march while the camera stays with the vanguard"
  (define reg (make-squad-registry))
  (define bases (list (mk-bldg 'hatchery 124.5 46.5) (mk-bldg 'hatchery 97.5 45.5)))
  (define front (mk-many 'zergling 12 87.0 143.0))
  (define enemy (mk-many 'stalker 2 89.0 146.0))
  (define wave (append (mk-many 'ravager 2 96.0 54.0) (mk-many 'roach 2 98.0 54.0)))
  (define intent
    (make-default-macro-tactical-intent
     #:posture 'cheese-commit #:timing-attack-ready? #t
     #:primary-objective-xy '(95.5 . 158.5)
     #:defend-bases-xy '((124.5 . 46.5) (97.5 . 45.5))))
  (define abilities (make-squad-ability-state))
  (define ledger (make-order-ledger))
  (define (march frame rear)
    (define fp (build-frame-perception frame (append front rear) bases enemy '()
                                       #:supply-used 39 #:supply-cap 52 #:race 'Zerg))
    (define-values (views _needs _breach) (step-squad-registry! reg fp #f intent))
    (define budget
      (make-default-fairplay-tactical-budget #:frame frame #:cam-x 87.0 #:cam-y 143.0))
    (findf (lambda (b) (eq? (tactical-command-batch-squad-id b) 'reinforce-staging))
           (step-squad-micro! reg abilities fp views budget ledger)))
  (void (march 4200 '()))
  (define initial (march 4924 wave))
  (check-not-false initial)
  (check-equal? (tactical-command-batch-kind initial) 'batch-move)
  (define x (tactical-command-batch-target-x initial))
  (define y (tactical-command-batch-target-y initial))
  (check-true (< 100.0 y 136.0))
  (check-false (march 4928 wave) "Respect the minimap command cadence")
  (check-equal? (march 5016 wave) initial "The first command never reached the idle wave")
  (define moving
    (for/list ([u wave])
      (hash-set u 'orders (list (hasheq 'ability-id 16 'target-x x 'target-y y)))))
  (check-false (march 5100 moving))
  (check-false (march 5200 (cons (car wave) (cdr moving))) "One straggler cannot redirect the wave")
  (define (at x y) (for/list ([u wave]) (hash-set* u 'x x 'y y)))
  (define guard enemy)
  (set! enemy (cons (mk-unit 'stalker 91.0 105.0) guard))
  (define blocked (march 5300 (at 94.0 79.0)))
  (check-not-false blocked)
  (check-true (< (tactical-command-batch-target-y blocked) 79.0)
              "Fall back if a Stalker cuts off the approach itself")
  (set! enemy guard)
  (check-equal? (march 5400 (at 93.0 96.0)) initial
                "Resume the march once the route clears despite contact ahead")
  (check-false (march 5600 (at x y)) "Wait in place while the last leg is unsafe")
  (set! enemy (for/list ([u enemy]) (hash-set u 'y 155.0)))
  (define link (march 5700 (at x y)))
  (check-not-false link)
  (define lx (tactical-command-batch-target-x link))
  (define ly (tactical-command-batch-target-y link))
  (check-true (< y ly 141.0))
  (void (march 5820 (at lx ly)))
  (for ([u wave])
    (check-equal? (squad-registry-owner-of reg (hash-ref u 'id)) 'main-army)))

;; -----------------------------------------------------------------------------
;; 4. P1 First WarpPrism Main-Army Escort & 34t Armed-Cluster Sim Target
;; -----------------------------------------------------------------------------
(test-case "A committed ground wave escorts the empty Prism before the full warp-in"
  (define ths (list (mk-bldg 'nexus 32.0 32.0) (mk-bldg 'nexus 54.0 32.0)))
  (define (prism-owner posture count cargo [tech '(warp-gate-research)] [kind 'zealot] [enemies '()])
    (define intent
      (make-default-macro-tactical-intent
       #:posture posture
       #:primary-objective-xy '(150.0 . 150.0)
       #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
    (define reg (make-squad-registry))
    (define prism (mk-unit 'warp-prism 54.0 34.0 #:id 900001 #:flying? #t #:cargo cargo))
    (define fp
      (build-frame-perception 6800 (cons prism (mk-many kind count 96.0 96.0 1.5))
                              ths enemies '() #:supply-used 50 #:supply-cap 70 #:race 'Protoss))
    (step-squad-registry! reg fp #f intent #:ally-upgrades tech)
    (squad-registry-owner-of reg 900001))
  (check-equal? (prism-owner 'cheese-commit 8 0) 'main-army)
  (check-equal? (prism-owner 'cheese-commit 4 0) 'main-army)
  (check-not-equal? (prism-owner 'cheese-commit 3 0) 'main-army)
  (check-not-equal? (prism-owner 'cheese-commit 8 0 '()) 'main-army)
  (check-not-equal? (prism-owner 'cheese-commit 4 0 '(warpgate) 'void-ray) 'main-army)
  (check-not-equal? (prism-owner 'cheese-commit 8 2) 'main-army)
  (check-not-equal? (prism-owner 'cheese-commit 8 0 '(warp-gate) 'zealot
                                 (mk-many 'zergling 14 32.0 34.0)) 'main-army)
  (check-not-equal? (prism-owner 'macro-expand 8 0) 'main-army))

(test-case "The registry's early Prism escort can phase behind the advancing wave"
  (define reg (make-squad-registry))
  (define wave (append (mk-many 'zealot 2 90.0 80.0 0.5)
                       (list (mk-unit 'adept 90.0 79.0) (mk-unit 'stalker 90.0 81.0))))
  (define ths (list (mk-bldg 'nexus 32.0 32.0) (mk-bldg 'nexus 54.0 32.0)))
  (define intent
    (make-default-macro-tactical-intent
     #:posture 'cheese-commit #:timing-attack-ready? #t
     #:primary-objective-xy '(125.0 . 80.0)
     #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
  (define (observation frame x y)
    (define prism (mk-unit 'warp-prism x y #:id 900001 #:flying? #t))
    (build-frame-perception frame (cons prism wave) ths '() '()
                            #:supply-used 42 #:supply-cap 70 #:race 'Protoss))
  (step-squad-registry! reg (observation 6800 54.0 34.0) #f intent #:ally-upgrades '(warpgate))
  (define fp (observation 7050 83.0 80.0))
  (define-values (views _needs _breach)
    (step-squad-registry! reg fp #f intent #:ally-upgrades '(warpgate)))
  (define main (findf (lambda (v) (eq? (squad-view-id v) 'main-army)) views))
  (check-equal? (squad-registry-owner-of reg 900001) 'main-army)
  (define budget (make-default-fairplay-tactical-budget #:frame 7050 #:cam-x 88.0 #:cam-y 80.0))
  (define-values (batches _remaining)
    (step-squad-abilities! (make-squad-ability-state) fp main budget (make-order-ledger)
                           #:push-target-xy '(125.0 . 80.0)
                           #:owner-lookup (lambda (id) (squad-registry-owner-of reg id))
                           #:main-squad-view main))
  (check-not-false
   (for/or ([b (in-list batches)])
     (and (eq? (tactical-command-batch-ability-sym b) 'morph-warp-prism-phasing)
          (equal? (tactical-command-batch-unit-tags b) '(900001))))))

(test-case "A forward Prism stays with the nearby ground wave through the follow-up attack"
  (define (follow-up #:posture [posture 'counter-timing] #:cargo [cargo 0]
                     #:tech [tech '(warp-gate-research)] #:x [x 83.0]
                     #:count [count 4] #:enemy [enemy '()] #:extra [extra '()]
                     #:second? [second? #f])
    (define reg (make-squad-registry))
    (define wave (append (mk-many 'stalker count 90.0 80.0 0.5) extra))
    (define ths (list (mk-bldg 'nexus 32.0 32.0) (mk-bldg 'nexus 54.0 32.0)))
    (define (step frame units mode)
      (define fp (build-frame-perception frame units ths enemy '()
                                         #:supply-used 42 #:supply-cap 70 #:race 'Protoss))
      (define intent
        (make-default-macro-tactical-intent
         #:posture mode #:timing-attack-ready? #t #:harass-enabled? #t
         #:primary-objective-xy '(125.0 . 80.0) #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
      (define-values (views _needs _breach)
        (step-squad-registry! reg fp #f intent #:ally-upgrades tech))
      (values fp (findf (lambda (v) (eq? (squad-view-id v) 'main-army)) views)))
    (step 6000 wave 'cheese-commit)
    (define prism (mk-unit 'warp-prism x 80.0 #:id 900001 #:flying? #t #:cargo cargo))
    (define initial (cons prism wave))
    (when second? (step 6020 initial posture))
    (define units
      (if second?
          (cons (mk-unit 'warp-prism 83.0 81.0 #:id 900002 #:flying? #t) initial)
          initial))
    (define-values (fp main) (step 6040 units posture))
    (when second?
      (check-not-equal? (squad-registry-owner-of reg 900002) 'main-army))
    (define owner (squad-registry-owner-of reg 900001))
    (define budget (make-default-fairplay-tactical-budget #:frame 6040 #:cam-x 88.0 #:cam-y 80.0))
    (define-values (bs _acted)
      (if main
          (step-squad-abilities! (make-squad-ability-state) fp main budget (make-order-ledger)
                                 #:push-target-xy '(125.0 . 80.0)
                                 #:owner-lookup (lambda (id) (squad-registry-owner-of reg id))
                                 #:main-squad-view main)
          (values '() #f)))
    (list owner
          (for/or ([b (in-list bs)])
            (and (eq? (tactical-command-batch-ability-sym b) 'morph-warp-prism-phasing)
                 (equal? (tactical-command-batch-unit-tags b) '(900001))))))
  (check-equal? (follow-up) '(main-army #t))
  (check-equal? (follow-up #:second? #t) '(main-army #t))
  (check-not-equal? (car (follow-up #:enemy (mk-many 'zergling 14 32.0 34.0))) 'main-army)
  (check-not-equal? (car (follow-up #:cargo 2)) 'main-army)
  (check-not-equal? (car (follow-up #:tech '())) 'main-army)
  (check-equal? (follow-up #:x 72.0) '(main-army #f)
                "A Prism behind the wave joins it before entering deployment range")
  (check-not-equal? (car (follow-up #:x 63.0)) 'main-army)
  (check-not-equal? (car (follow-up #:count 3 #:extra (mk-many 'stalker 2 35.0 35.0))) 'main-army)
  (check-not-equal? (car (follow-up #:posture 'defend-rush)) 'main-army)
  (check-equal? (follow-up #:enemy (mk-many 'stalker 2 78.0 80.0)) '(main-army #f)))

(test-case "An escort Prism powers the whole batch before following the army"
  (define (unphase? focused? progress #:x [x 83.0] #:danger? [danger? #f]
                    #:other [other '()] #:state [st (make-squad-ability-state)] #:frame [f 11929])
    (define prism (mk-unit 'warp-prism-phasing 80.0 80.0 #:id 850 #:flying? #t))
    (define active (hash-set (mk-unit 'zealot x 80.0 #:id 851) 'build-progress progress))
    (define army (mk-many 'zealot 10 103.0 80.0 0.4))
    (define fp
      (build-frame-perception f (list* prism active (append other army))
                              (list (mk-bldg 'nexus 32.0 32.0))
                              (if danger? (list (mk-unit 'marine 84.0 81.0)) '()) '() #:race 'Protoss))
    (define main (squad-view 'main-army 'commit (cons 850 (map (lambda (u) (hash-ref u 'id)) army))
                             #f 103.0 80.0 20.0 #f))
    (define cam (if focused? 80.0 30.0))
    (define budget (make-default-fairplay-tactical-budget #:frame f #:cam-x cam #:cam-y cam))
    (define-values (batches _rem)
      (step-squad-abilities! st fp main budget (make-order-ledger)
                             #:push-target-xy '(125.0 . 80.0)
                             #:owner-lookup (lambda (id) 'main-army) #:main-squad-view main))
    (for/or ([b (in-list batches)])
      (and (memv 850 (tactical-command-batch-unit-tags b))
           (eq? (tactical-command-batch-ability-sym b) 'morph-warp-prism-transport))))
  (for ([focused? '(#t #f)])
    (define st (make-squad-ability-state))
    (define second (hash-set (mk-unit 'stalker 78.0 80.0) 'build-progress 0.95))
    (check-false (unphase? focused? 0.05 #:state st))
    (check-false (unphase? focused? 1.0 #:other (list second) #:state st #:frame 12009))
    (check-true (unphase? focused? 1.0 #:state st #:frame 12013))
    (check-false (unphase? focused? 0.94 #:x 83.75))
    (check-true (unphase? focused? 0.05 #:x 84.0))
    (check-true (unphase? focused? 0.05 #:danger? #t))
    (check-true (unphase? focused? 1.0 #:other (list (hash-set second 'hallucination? #t))))))

(test-case "Group attacks leave a deploying Prism alone unless it needs to escape"
  (define (run camera-home? danger?)
    (define reg (make-squad-registry))
    (define abilities (make-squad-ability-state))
    (define ledger (make-order-ledger))
    (define wave (append (mk-many 'zealot 2 90.0 80.0 0.5)
                         (list (mk-unit 'adept 90.0 79.0) (mk-unit 'stalker 90.0 81.0))))
    (define bases (list (mk-bldg 'nexus 32.0 32.0) (mk-bldg 'nexus 54.0 32.0)))
    (define intent
      (make-default-macro-tactical-intent
       #:posture 'cheese-commit #:timing-attack-ready? #t
       #:primary-objective-xy '(125.0 . 80.0)
       #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
    (define (step frame x y order [enemies '()])
      (define prism (hash-set (mk-unit 'warp-prism x y #:id 900001 #:flying? #t)
                              'order-ability-id order))
      (define fp (build-frame-perception frame (cons prism wave) bases enemies '()
                                         #:supply-used 42 #:supply-cap 70 #:race 'Protoss))
      (define-values (views _needs _breach)
        (step-squad-registry! reg fp #f intent #:ally-upgrades '(warpgate)))
      (define budget
        (make-default-fairplay-tactical-budget #:frame frame
                                              #:cam-x (if camera-home? 32.0 88.0)
                                              #:cam-y (if camera-home? 32.0 80.0)))
      (step-squad-micro! reg abilities fp views budget ledger #:ally-upgrades '(warpgate)))
    (define (orders-for-prism batches)
      (for/list ([b batches] #:when (memv 900001 (tactical-command-batch-unit-tags b)))
        (tactical-command-batch-ability-sym b)))
    (void (step 6800 54.0 34.0 0))
    (check-equal? (orders-for-prism (step 7050 83.0 80.0 0)) '(morph-warp-prism-phasing))
    (define next (step 7054 83.0 80.0 1528 (if danger? (list (mk-unit 'stalker 86.0 81.0)) '())))
    (cond
      [danger? (check-equal? (orders-for-prism next) '(move))]
      [else
       (check-equal? (orders-for-prism next) '())
       (check-not-false (findf (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-attack-pos)) next))
       (check-not-false (pair? (orders-for-prism (step 7078 83.0 80.0 0)))
                        "A canceled deployment must not leave an idle Prism locked")]))
  (run #f #f)
  (run #t #f)
  (run #f #t))

(test-case "W40-4: 1st WarpPrism escorts >=26-sup main-army (2nd to harass-prong-a, warps join main-army) & 34t cluster eval-xy"
  (define ths (list (mk-bldg 'nexus 32.0 32.0) (mk-bldg 'nexus 54.0 32.0)))
  (define intent-h
    (make-default-macro-tactical-intent
     #:posture 'macro-expand
     #:harass-enabled? #t
     #:primary-objective-xy '(150.0 . 150.0)
     #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
  ;; 28-supply Protoss core (10 Stalkers + 4 Zealots) + 1st WarpPrism
  (define core-28
    (append (mk-many 'stalker 10 96.0 96.0 1.8)
            (mk-many 'zealot 4 97.0 97.0 1.5)))
  (define prism-1 (mk-unit 'warp-prism 92.0 92.0 #:id 900001 #:flying? #t))
  (define reg-p (make-squad-registry))
  (define fp-p1
    (build-frame-perception 12000 (cons prism-1 core-28) ths '() '()
                            #:supply-used 84 #:supply-cap 114 #:race 'Protoss))
  (step-squad-registry! reg-p fp-p1 #f intent-h)
  (check-equal? (squad-registry-owner-of reg-p 900001) 'main-army
                "1st WarpPrism must attach to main-army when main-army has >=26 combat supply")
  (check-equal? (length (squad-registry-tags-for reg-p 'harass-prong-a)) 0)

  ;; 2nd WarpPrism spawns + 4 Zealots warp in near 1st escort Prism at (93, 93) (>32t from home bases!)
  (define prism-2 (mk-unit 'warp-prism 56.0 34.0 #:id 900002 #:flying? #t))
  (define prism1-phased (hash-set* prism-1 'type 'warp-prism-phasing 'unit-type 'warp-prism-phasing))
  (define warped-zealots
    (for/list ([i (in-range 4)])
      (mk-unit 'zealot (+ 93.0 (* 0.5 i)) 93.0 #:id (+ 900100 i))))
  (define fp-p2
    (build-frame-perception 12040 (append (list prism1-phased prism-2) core-28 warped-zealots) ths '() '()
                            #:supply-used 94 #:supply-cap 122 #:race 'Protoss))
  (step-squad-registry! reg-p fp-p2 #f intent-h)
  (check-equal? (squad-registry-owner-of reg-p 900001) 'main-army
                "1st WarpPrism stays attached to main-army after phasing")
  (check-equal? (squad-registry-owner-of reg-p 900002) 'harass-prong-a
                "2nd WarpPrism routes to harass-prong-a")
  (for ([zid (in-list '(900100 900101 900102 900103))])
    (check-equal? (squad-registry-owner-of reg-p zid) 'main-army
                  "Units warped near main-army escort Prism must join main-army, never harass-prong-a or staging"))

  ;; 4b. Cluster-centered sim target behind isolated outer Pylon (Probe 2A-3 geometry):
  ;;     Squad at (134, 134), outer Pylon at (136, 136), 48 Interceptors at (142, 142),
  ;;     and 6 Carriers + 8 PhotonCannons + 6 ShieldBatteries at (155, 155) (26.9t <= 34.0t behind Pylon!).
  (define reg-cl (make-squad-registry))
  (define p-army
    (append (mk-many 'stalker 18 134.0 134.0 2.0)
            (mk-many 'zealot 8 134.5 134.5 1.8)
            (mk-many 'archon 2 134.0 134.0 1.2)))
  (define outer-pylon (mk-bldg 'pylon 136.0 136.0 #:hp 200.0 #:sh 200.0))
  (define interceptors-48 (mk-many 'interceptor 48 142.0 142.0 2.5 #:flying? #t))
  (define backline-carriers (mk-many 'carrier 6 155.5 155.5 1.8 #:flying? #t))
  (define backline-forts
    (append (mk-many 'photon-cannon 8 154.5 154.5 2.0)
            (mk-many 'shield-battery 6 155.5 155.5 2.0)))
  (define fp-cl
    (build-frame-perception 24000 p-army ths
                            (append interceptors-48 backline-carriers)
                            (cons outer-pylon backline-forts)
                            #:supply-used 140 #:supply-cap 200 #:race 'Protoss))
  (step-squad-registry! reg-cl fp-cl #f intent-h)
  (define msq-cl (hash-ref (squad-registry-squads reg-cl) 'main-army))
  ;; Against 6 Carriers + 8 Cannons + 6 Batteries now included in sim horizon (not clipped at outer Pylon!),
  ;; 60-sup Stalker/Zealot/Archon squad MUST NOT commit onto the outer Pylon!
  (check-not-equal? (squad-record-state msq-cl) 'commit
                    "Centering sim on backline Carrier+Cannon cluster (not outer Pylon) prevents losing horizon-clipped dive")

  ;; 4c. Negative Guard: Unarmed structure mop-up (0 armed threats within 34t) preserves exact nearest structure target!
  (define reg-unarmed (make-squad-registry))
  (define bio-mopup (append (mk-many 'marine 12 110.0 110.0 1.2)
                            (mk-many 'marauder 4 111.0 111.0 1.0)))
  (define unarmed-bldgs (list (mk-bldg 'barracks 155.0 35.0 #:hp 1000.0 #:sh 0.0)
                              (mk-bldg 'supply-depot-lowered 118.0 114.0 #:hp 400.0 #:sh 0.0)))
  (define fp-unarmed
    (build-frame-perception 26000 bio-mopup
                            (list (mk-bldg 'orbital-command 32.0 32.0 #:sh 0.0))
                            '() unarmed-bldgs
                            #:supply-used 90 #:supply-cap 130 #:race 'Terran))
  (step-squad-registry! reg-unarmed fp-unarmed #f
                        (make-default-macro-tactical-intent
                         #:posture 'macro-expand
                         #:primary-objective-xy '(160.0 . 160.0)
                         #:defend-bases-xy '((32.0 . 32.0))))
  (define msq-un (hash-ref (squad-registry-squads reg-unarmed) 'main-army))
  (check-true (< (dist2d (squad-record-objective-x msq-un) (squad-record-objective-y msq-un) 118.0 114.0) 1.0)
              "Unarmed structure mop-up without armed backline keeps nearest structure (118, 114)"))

;; -----------------------------------------------------------------------------
;; 5. W42-BUG-7A: outer-siege-regroup? Holds Past 18 Supply vs 100-Sup Outer Siege
;; -----------------------------------------------------------------------------
(test-case "W42-1: outer-siege-regroup? holds 18..48-sup waves vs 100-sup outer siege until >=75 sup or >=188 total sup"
  (define ths-3
    (list (mk-bldg 'nexus 32.0 32.0)
          (mk-bldg 'nexus 54.0 32.0)
          (mk-bldg 'nexus 92.0 36.0)))
  (define probes-60 (mk-many 'probe 60 34.0 34.0 3.0))
  (define intent-os
    (make-default-macro-tactical-intent
     #:posture 'macro-expand
     #:harass-enabled? #f
     #:primary-objective-xy '(156.0 . 156.0)
     #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0) (92.0 . 36.0))))
  ;; 100-supply enemy outer siege camping 3rd base at (98, 36): 10 Sieged Tanks (30) + 20 Marauders (40) + 30 Marines (30)
  (define siege-100
    (append (mk-many 'siege-tank-sieged 10 98.0 36.0 2.0)
            (mk-many 'marauder 20 96.5 36.0 2.5)
            (mk-many 'marine 30 96.0 35.5 2.5)))
  (define reg-os (make-squad-registry))
  ;; 20-supply wave (>= old 18.0 threshold!) MUST stay in reinforce-staging without trickling into home-defense!
  (define wave-20 (append (mk-many 'stalker 6 50.0 32.0 1.2)
                          (mk-many 'zealot 4 51.0 32.0 1.2)))
  (define fp-os20
    (build-frame-perception 15000 (append probes-60 wave-20) ths-3 siege-100 '()
                            #:supply-used 80 #:supply-cap 200 #:race 'Protoss))
  (step-squad-registry! reg-os fp-os20 #f intent-os)
  (check-equal? (length (squad-registry-tags-for reg-os 'reinforce-staging)) 10
                "20-sup wave (>=18) must stay pooled in reinforce-staging against 100-sup outer siege")
  (check-equal? (length (squad-registry-tags-for reg-os 'home-defense)) 0)
  ;; 48-supply wave (< 0.75 * 100 = 75.0) STILL holds outer-siege-regroup? = #t!
  (define wave-48 (append wave-20
                          (mk-many 'stalker 10 50.5 32.5 1.5)
                          (mk-many 'zealot 4 51.5 32.5 1.5)))
  (define fp-os48
    (build-frame-perception 15040 (append probes-60 wave-48) ths-3 siege-100 '()
                            #:supply-used 108 #:supply-cap 200 #:race 'Protoss))
  (step-squad-registry! reg-os fp-os48 #f intent-os)
  (check-equal? (length (squad-registry-tags-for reg-os 'reinforce-staging)) 24
                "48-sup wave (<75.0 = 0.75 * 100) must still hold in reinforce-staging")
  ;; 80-supply wave (>= max(56.0, 0.75 * 100.0) = 75.0) releases cohesively as one counter-siege ball!
  (define wave-80 (append wave-48
                          (mk-many 'immortal 4 50.0 33.0 1.2)
                          (mk-many 'archon 4 51.0 33.0 1.2)))
  (define fp-os80
    (build-frame-perception 15080 (append probes-60 wave-80) ths-3 siege-100 '()
                            #:supply-used 140 #:supply-cap 200 #:race 'Protoss))
  (define-values (svs-80 _nd80 _hb80) (step-squad-registry! reg-os fp-os80 #f intent-os))
  (check-equal? (length (squad-registry-tags-for reg-os 'reinforce-staging)) 0
                "80-sup ball (>=75.0) releases outer-siege-regroup? together into home-defense")
  (define hdv-80 (findf (lambda (sv) (eq? (squad-view-id sv) 'home-defense)) svs-80))
  (check-not-false hdv-80)
  (check-equal? (length (squad-view-unit-tags hdv-80)) (length wave-80)))

;; -----------------------------------------------------------------------------
;; 6. W42-BUG-1: Cliff-Geyser Inward Snap, Core-Tech Priority, 160f Spotter & 448f Stall Rotation
;; -----------------------------------------------------------------------------
(test-case "W42-2: Band 2c/3c prioritizes core tech over geyser, snaps geyser 3..4t inward, spots at >=160f & rotates stalled fog bldg at >=448f"
  (define t-ths (list (mk-bldg 'orbital-command 32.0 32.0 #:sh 0.0)))
  (define bio-army (append (mk-many 'marauder 10 162.6 68.0 1.2)
                           (mk-many 'marine 12 162.2 68.4 1.2)))
  (define medivac-spot (mk-unit 'medivac 76.0 154.0 #:id 910501 #:flying? #t #:cargo 0))
  (define fog-ext
    (hash-set* (mk-bldg 'extractor 171.0 69.0 #:id 910601 #:hp 500.0 #:sh 0.0)
               'display-type 2 'snapshot? #t))
  (define fog-pool
    (hash-set* (mk-bldg 'spawning-pool 174.5 78.0 #:id 910602 #:hp 1000.0 #:sh 0.0)
               'display-type 2 'snapshot? #t))
  (define alt-fog-bax
    (hash-set* (mk-bldg 'barracks 115.0 140.0 #:id 910603 #:hp 1000.0 #:sh 0.0)
               'display-type 2 'snapshot? #t))
  (define intent-fog
    (make-default-macro-tactical-intent
     #:posture 'macro-expand
     #:primary-objective-xy '(175.0 . 76.0)
     #:defend-bases-xy '((32.0 . 32.0))))
  ;; 2a. When SpawningPool (174.5, 78) and closer cliff-edge Extractor (171, 69) both exist, SpawningPool wins!
  (define reg-prio (make-squad-registry))
  (step-squad-registry! reg-prio
                        (build-frame-perception 30000 bio-army t-ths '() (list fog-ext fog-pool)
                                                #:supply-used 140 #:supply-cap 200 #:race 'Terran)
                        #f intent-fog)
  (define msq-prio (hash-ref (squad-registry-squads reg-prio) 'main-army))
  (check-true (< (dist2d (squad-record-objective-x msq-prio) (squad-record-objective-y msq-prio) 174.5 78.0) 1.0)
              "Core tech (SpawningPool) must score strictly ahead of closer cliff-edge Extractor")
  ;; 2b. When cliff-edge Extractor (171, 69) IS selected, snap 3.0..4.0t inward toward (175, 76), spot at >=160f, rotate at >=448f!
  (define reg-st (make-squad-registry))
  (define (step-st! f)
    (step-squad-registry! reg-st
                          (build-frame-perception f (cons medivac-spot bio-army) t-ths '() (list fog-ext alt-fog-bax)
                                                  #:supply-used 140 #:supply-cap 200 #:race 'Terran)
                          #f intent-fog))
  (step-st! 30000)
  (define msq-0 (hash-ref (squad-registry-squads reg-st) 'main-army))
  (define d-snap (dist2d (squad-record-objective-x msq-0) (squad-record-objective-y msq-0) 171.0 69.0))
  (check-true (and (>= d-snap 3.0) (<= d-snap 4.0))
              (format "Expected 3.0..4.0t inward geyser snap from (171, 69), got ~a" d-snap))
  (check-true (< (dist2d (squad-record-objective-x msq-0) (squad-record-objective-y msq-0) 175.0 76.0)
                 (dist2d 171.0 69.0 175.0 76.0)))
  (step-st! 30165)
  (check-equal? (squad-registry-owner-of reg-st 910501) 'recon-scout
                ">=160f blind stall <15.5t from fog-snapshot structure dispatches 1 flying Medivac spotter")
  (step-st! 30460)
  (define msq-rot (hash-ref (squad-registry-squads reg-st) 'main-army))
  (check-true (> (dist2d (squad-record-objective-x msq-rot) (squad-record-objective-y msq-rot) 171.0 69.0) 20.0)
              ">=448f stalled fog-snapshot Extractor with <2.5t move and 0 damage must rotate away for 672f")
  (step-st! 30800)
  (check-true (> (dist2d (squad-record-objective-x msq-rot) (squad-record-objective-y msq-rot) 171.0 69.0) 20.0)
              "Stalled fog-snapshot Extractor stays deprioritized across the 672f cooldown window")
  ;; 2c. Negative Guard: Active HP damage resets stall timer so a structure taking damage is NEVER rotated away!
  (define reg-dmg (make-squad-registry))
  (for ([step-i (in-range 6)])
    (define f (+ 32000 (* step-i 100)))
    (define dmg-ext (hash-set fog-ext 'hp (- 500.0 (* step-i 40.0))))
    (step-squad-registry! reg-dmg
                          (build-frame-perception f bio-army t-ths '() (list dmg-ext alt-fog-bax)
                                                  #:supply-used 140 #:supply-cap 200 #:race 'Terran)
                          #f intent-fog))
  (define msq-dmg (hash-ref (squad-registry-squads reg-dmg) 'main-army))
  (check-true (< (dist2d (squad-record-objective-x msq-dmg) (squad-record-objective-y msq-dmg) 171.0 69.0) 4.5)
              "Structure actively losing HP must NOT stall-rotate even after 500f"))

;; -----------------------------------------------------------------------------
;; 7. W42-BUG-6B: <72e HighTemplar Rear Energy-Charge Staging Until >=72e
;; -----------------------------------------------------------------------------
(test-case "W42-3: 50..71e HighTemplar holds in detectors-support (never contaminating reinforce-staging) until >=72e (except last-stand)"
  (define p-bldgs
    (list (mk-bldg 'nexus 32.0 32.0)
          (mk-bldg 'nexus 54.0 32.0)
          (mk-bldg 'templar-archive 36.0 35.0)))
  (define intent-ht
    (make-default-macro-tactical-intent
     #:posture 'macro-expand
     #:harass-enabled? #f
     #:primary-objective-xy '(150.0 . 150.0)
     #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
  (define core-32 (append (mk-many 'stalker 10 88.0 88.0 1.5)
                          (mk-many 'zealot 6 89.0 88.5 1.5)))
  (define escort-pr (mk-unit 'warp-prism 86.0 86.0 #:id 920001 #:flying? #t))
  (define ht-50 (mk-unit 'high-templar 85.5 85.5 #:id 920101 #:energy 50.0))
  (define ht-68 (mk-unit 'high-templar 55.0 33.0 #:id 920102 #:energy 68.0))
  (define reg-ht (make-squad-registry))
  (step-squad-registry! reg-ht
                        (build-frame-perception 22000 (append (list escort-pr ht-50 ht-68) core-32) p-bldgs '() '()
                                                #:supply-used 186 #:supply-cap 200 #:race 'Protoss)
                        #f intent-ht #:ally-upgrades '(psi-storm))
  (check-equal? (squad-registry-owner-of reg-ht 920101) 'detectors-support
                "50e HT (even warped near escort Prism at 186/200 sup) routes to detectors-support, keeping reinforce-staging clean")
  (check-equal? (squad-registry-owner-of reg-ht 920102) 'detectors-support
                "68e HT (<72e) routes to detectors-support until >=72e, never pinning reinforce-staging")
  ;; Once charged to >=75e (>=72e), both HighTemplars merge cleanly into main-army!
  (define ht-75a (hash-set ht-50 'energy 75.0))
  (define ht-75b (hash-set* ht-68 'energy 75.0 'x 86.0 'y 86.0))
  (step-squad-registry! reg-ht
                        (build-frame-perception 22320 (append (list escort-pr ht-75a ht-75b) core-32) p-bldgs '() '()
                                                #:supply-used 186 #:supply-cap 200 #:race 'Protoss)
                        #f intent-ht #:ally-upgrades '(psi-storm))
  (check-equal? (squad-registry-owner-of reg-ht 920101) 'main-army ">=72e charged HT promotes into main-army")
  (check-equal? (squad-registry-owner-of reg-ht 920102) 'main-army ">=72e charged HT promotes into main-army")
  ;; Last-stand crisis (<14t of Main Nexus): 55e HT immediately joins emergency home-defense!
  (define reg-ls (make-squad-registry))
  (define ht-ls (mk-unit 'high-templar 34.0 33.0 #:id 920201 #:energy 55.0))
  (define breach-mar (mk-many 'marauder 4 38.0 34.0 1.0))
  (step-squad-registry! reg-ls
                        (build-frame-perception 23000 (list ht-ls) p-bldgs breach-mar '()
                                                #:supply-used 60 #:supply-cap 100 #:race 'Protoss)
                        #f intent-ht #:ally-upgrades '(psi-storm))
  (check-equal? (squad-registry-owner-of reg-ls 920201) 'home-defense
                "Main-base last-stand breach (<14t) releases <72e HT immediately into home-defense"))

;; -----------------------------------------------------------------------------
;; 8. W43-P0-1a: <75e Viper Consume/Staging Hold (>=100e Release) & <75e Infestor Hold
;; -----------------------------------------------------------------------------
(test-case "W43-1: <75e Viper routes to detectors-support Consume (>=100e release) or staging; <75e Infestor holds until >=75e"
  (define z-bldgs
    (list (mk-bldg 'hive 32.0 32.0 #:hp 2500.0 #:sh 0.0)
          (mk-bldg 'hatchery 54.0 32.0 #:hp 1500.0 #:sh 0.0)))
  (define intent-z
    (make-default-macro-tactical-intent
     #:posture 'macro-expand
     #:harass-enabled? #f
     #:primary-objective-xy '(150.0 . 150.0)
     #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
  (define roach-core (mk-many 'roach 18 92.0 92.0 1.8))
  (define vpr-50 (mk-unit 'viper 52.0 34.0 #:id 930101 #:energy 50.0 #:flying? #t))
  (define vpr-72 (mk-unit 'viper 90.0 90.0 #:id 930102 #:energy 72.0 #:flying? #t))
  (define inf-50 (mk-unit 'infestor 91.0 91.0 #:id 930201 #:energy 50.0))
  (define reg-v (make-squad-registry))
  (step-squad-registry! reg-v
                        (build-frame-perception 24000 (append (list vpr-50 vpr-72 inf-50) roach-core) z-bldgs '() '()
                                                #:supply-used 186 #:supply-cap 200 #:race 'Zerg)
                        #f intent-z)
  (check-equal? (squad-registry-owner-of reg-v 930101) 'detectors-support
                "Fresh 50e Viper must route to detectors-support for Consume recharge, never main-army")
  (check-equal? (squad-registry-owner-of reg-v 930102) 'detectors-support
                "72e Viper (<75e Abduct floor) must route to detectors-support for Consume")
  (check-equal? (squad-registry-owner-of reg-v 930201) 'detectors-support
                "50e Infestor (<75e FungalGrowth floor) holds in detectors-support, never polluting reinforce-staging")
  ;; Hysteresis hold at 90e for recharging Viper, while 76e Infestor promotes to main-army
  (step-squad-registry! reg-v
                        (build-frame-perception 24100
                                                (append (list (hash-set vpr-50 'energy 90.0)
                                                              (hash-set vpr-72 'energy 102.0)
                                                              (hash-set inf-50 'energy 76.0))
                                                        roach-core)
                                                z-bldgs '() '()
                                                #:supply-used 186 #:supply-cap 200 #:race 'Zerg)
                        #f intent-z)
  (check-equal? (squad-registry-owner-of reg-v 930101) 'detectors-support
                "Recharging Viper at 90e holds hysteresis in detectors-support until >=100e")
  (check-equal? (squad-registry-owner-of reg-v 930102) 'main-army
                ">=100e Viper releases from Consume hold into main-army")
  (check-equal? (squad-registry-owner-of reg-v 930201) 'main-army
                ">=75e Infestor promotes into main-army")
  ;; Without any >500 HP safe Zerg building, <75e Viper holds in detectors-support (not main-army or reinforce-staging)
  (define low-hp-hat (list (mk-bldg 'hatchery 32.0 32.0 #:hp 350.0 #:sh 0.0)))
  (define reg-v2 (make-squad-registry))
  (step-squad-registry! reg-v2
                        (build-frame-perception 24200 (cons vpr-50 roach-core) low-hp-hat '() '()
                                                #:supply-used 186 #:supply-cap 200 #:race 'Zerg)
                        #f intent-z)
  (check-equal? (squad-registry-owner-of reg-v2 930101) 'detectors-support
                "50e Viper without >500 HP Consume building holds in detectors-support instead of suiciding or polluting reinforce-staging"))

;; -----------------------------------------------------------------------------
;; 9. W43-P0-1b: Pre-Morph Corruptor Staging (<4 BroodLords + GreaterSpire >=50% + Air Share <0.25)
;; -----------------------------------------------------------------------------
(test-case "W43-2: Stages up to (4 - BL_count) morph-parent Corruptors when GreaterSpire ready/>=50% & enemy-air-share <0.25"
  (define morphing-spire
    (hash-set (mk-bldg 'spire 35.0 35.0 #:hp 850.0 #:sh 0.0)
              'orders (list (hasheq 'ability-id 1220 'progress 0.62))))
  (define z-bldgs
    (list (mk-bldg 'hive 32.0 32.0 #:hp 2500.0 #:sh 0.0)
          (mk-bldg 'hatchery 54.0 32.0 #:hp 1500.0 #:sh 0.0)
          morphing-spire))
  (define intent-bl
    (make-default-macro-tactical-intent
     #:posture 'macro-expand
     #:harass-enabled? #f
     #:primary-objective-xy '(152.0 . 152.0)
     #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
  (define gnd-core (mk-many 'roach 16 96.0 96.0 1.8))
  (define bl-1 (mk-unit 'brood-lord 94.0 94.0 #:id 940001 #:flying? #t))
  (define corrs-5
    (for/list ([i (in-range 5)])
      (mk-unit 'corruptor (+ 94.0 (* i 0.5)) 95.0 #:id (+ 940100 i) #:flying? #t)))
  (define enemy-gnd (mk-many 'marauder 10 148.0 148.0 1.8))
  (define reg-bl (make-squad-registry))
  (step-squad-registry! reg-bl
                        (build-frame-perception 25000 (append (cons bl-1 corrs-5) gnd-core) z-bldgs enemy-gnd '()
                                                #:supply-used 170 #:supply-cap 200 #:race 'Zerg)
                        #f intent-bl)
  ;; With 1 live BroodLord, 4 - 1 = 3 nearest Corruptors hold in reinforce-staging; 2 surplus join main-army!
  (define staged-corrs
    (filter (lambda (cid) (eq? (squad-registry-owner-of reg-bl cid) 'reinforce-staging))
            '(940100 940101 940102 940103 940104)))
  (define main-corrs
    (filter (lambda (cid) (eq? (squad-registry-owner-of reg-bl cid) 'main-army))
            '(940100 940101 940102 940103 940104)))
  (check-equal? (length staged-corrs) 3 "Holds exactly (4 - 1) = 3 morph-parent Corruptors in reinforce-staging")
  (check-equal? (length main-corrs) 2 "Surplus Corruptors beyond 4-BL parent quota join main-army")
  ;; Once 4 BroodLords/cocoons exist, all remaining Corruptors release into main-army
  (define bls-4 (cons bl-1 (mk-many 'brood-lord 3 93.0 93.0 1.2 #:flying? #t)))
  (define corrs-at-front
    (for/list ([c (in-list corrs-5)]) (hash-set* c 'x 95.0 'y 95.0)))
  (step-squad-registry! reg-bl
                        (build-frame-perception 25120 (append bls-4 corrs-at-front gnd-core) z-bldgs enemy-gnd '()
                                                #:supply-used 182 #:supply-cap 200 #:race 'Zerg)
                        #f intent-bl)
  (for ([cid (in-list '(940100 940101 940102 940103 940104))])
    (check-equal? (squad-registry-owner-of reg-bl cid) 'main-army
                  "Once >=4 BroodLords exist, all Corruptors release to main-army")))

;; -----------------------------------------------------------------------------
;; 10. W43-P0-2a: 2688f 'cleared Pad Expiry & Zero-Army Multi-Prong + Air-Corner Cleanup
;; -----------------------------------------------------------------------------
(test-case "W43-3a: 2688f 'cleared pad expiry, zero-army air-corner sweep with known ground bldg & >20-sup 3-prong sweep"
  (define t-ths (list (mk-bldg 'orbital-command 32.0 32.0 #:sh 0.0)))
  (define sweep-bio (append (mk-many 'marine 30 92.0 92.0 2.0)
                            (mk-many 'marauder 12 93.0 92.5 2.0))) ; 54.0 combat supply (>=40.0)
  (define spot-med (mk-unit 'medivac 90.0 90.0 #:id 950001 #:flying? #t #:cargo 0))
  (define intent-swp
    (make-default-macro-tactical-intent
     #:posture 'macro-expand
     #:harass-enabled? #t
     #:primary-objective-xy '(152.0 . 152.0)
     #:defend-bases-xy '((32.0 . 32.0))))
  (define owm-zero (mk-owm-summary 35000 'Terran 0.0 0.0 (hasheq 'supply-depot 1) 0))
  (define reg-swp (make-squad-registry))
  ;; 1. Zero-army cleanup (<6 enemy army sup, >=40 ally sup) activates air-corner sweep EVEN with known ground depot
  ;;    AND splits >20.0 total supply across harass-prong-a and harass-prong-b simultaneously!
  (define depot-ne (mk-bldg 'supply-depot 152.0 152.0 #:id 950101 #:hp 400.0 #:sh 0.0))
  (step-squad-registry! reg-swp
                        (build-frame-perception 34900 (cons spot-med sweep-bio) t-ths '() (list depot-ne)
                                                #:supply-used 120 #:supply-cap 200 #:race 'Terran)
                        owm-zero intent-swp)
  (define-values (svs-z _ndz _hbz)
    (step-squad-registry! reg-swp
                          (build-frame-perception 35000 (cons spot-med sweep-bio) t-ths '() (list depot-ne)
                                                  #:supply-used 120 #:supply-cap 200 #:race 'Terran)
                          owm-zero intent-swp))
  (define rsq-z (hash-ref (squad-registry-squads reg-swp) 'recon-scout))
  (check-true (or (<= (squad-record-objective-x rsq-z) 12.0) (>= (squad-record-objective-x rsq-z) 188.0)
                  (<= (squad-record-objective-y rsq-z) 12.0) (>= (squad-record-objective-y rsq-z) 188.0))
              "Zero-army cleanup activates 12-pt air-corner sweep on recon flyer even while ground bldg is known")
  (define ha-z (findf (lambda (sv) (eq? (squad-view-id sv) 'harass-prong-a)) svs-z))
  (define hb-z (findf (lambda (sv) (eq? (squad-view-id sv) 'harass-prong-b)) svs-z))
  (check-not-false ha-z "Zero-army cleanup populates single harass-prong-a cleanly")
  (check-false hb-z "Single harass role never populates harass-prong-b (no CG 0 eviction!)")
  (check-true (> (squad-view-supply ha-z) 20.0)
              "Zero-army cleanup lifts the <=20.0-supply sweep prong cleanly on harass-prong-a")
  ;; 2. Stamp (152, 152) 'cleared at f=35100; before 2688f (f=37000) it stays cleared, after >2688f (f=37900) it expires!
  (define bio-at-ne (for/list ([u (in-list sweep-bio)]) (hash-set* u 'x 151.0 'y 151.0)))
  (define fp-clear
    (build-frame-perception 35100 (cons spot-med bio-at-ne) t-ths '() '()
                            #:supply-used 120 #:supply-cap 200 #:race 'Terran))
  (step-squad-registry! reg-swp fp-clear owm-zero intent-swp)
  (define bio-mid (for/list ([u (in-list sweep-bio)]) (hash-set* u 'x 95.0 'y 95.0)))
  (define fp-37000
    (build-frame-perception 37000 bio-mid t-ths '() '() #:supply-used 120 #:supply-cap 200 #:race 'Terran))
  (define v-ht (squad-registry-visited-sweep-pads reg-swp))
  (check-false (let ([p (select-exposed-outer-enemy-expansion fp-37000 owm-zero '((32.0 . 32.0)) 152.0 152.0 152.0 40.0 #:visited-ht v-ht)])
                 (and p (< (dist2d (car p) (cdr p) 152.0 152.0) 8.0)))
               "Before 2688f TTL, 'cleared enemy-main pad remains excluded")
  (define fp-37900
    (build-frame-perception 37900 bio-mid t-ths '() '() #:supply-used 120 #:supply-cap 200 #:race 'Terran))
  (step-squad-registry! reg-swp fp-37900 owm-zero intent-swp)
  (define exp-after-ttl
    (select-exposed-outer-enemy-expansion fp-37900 owm-zero '((32.0 . 32.0)) 152.0 152.0 152.0 40.0 #:visited-ht v-ht))
  (check-true (and exp-after-ttl (< (dist2d (car exp-after-ttl) (cdr exp-after-ttl) 152.0 152.0) 8.0))
              "After 2688f (120s) TTL, 'cleared enemy-main pad expires and is re-targeted"))

;; -----------------------------------------------------------------------------
;; 11. W43-P0-2b/c/d: 672f Live-Visible Stall Rotation, Void/AA Ground Filter & Home Re-Anchor
;; -----------------------------------------------------------------------------
(test-case "W43-3b: 672f live-visible ramp stall rotates to alt base; ground squad skips void/<4-AA air; dead Main re-anchors home-xy"
  (define t-ths (list (mk-bldg 'orbital-command 32.0 32.0 #:sh 0.0)))
  (define ramp-army (append (mk-many 'marauder 10 130.0 130.0 1.2)
                            (mk-many 'marine 14 129.5 129.5 1.2)))
  (define live-ramp-depot (mk-bldg 'supply-depot 140.0 140.0 #:id 960101 #:hp 400.0 #:sh 0.0))
  (define live-main-cc (mk-bldg 'orbital-command 146.0 146.0 #:id 960102 #:hp 1500.0 #:sh 0.0))
  (define alt-outer-oc (mk-bldg 'orbital-command 86.0 28.0 #:id 960103 #:hp 1500.0 #:sh 0.0))
  (define intent-ramp
    (make-default-macro-tactical-intent
     #:posture 'macro-expand
     #:harass-enabled? #f
     #:primary-objective-xy '(146.0 . 146.0)
     #:defend-bases-xy '((32.0 . 32.0))))
  (define reg-ramp (make-squad-registry))
  (define (step-ramp! f)
    (step-squad-registry! reg-ramp
                          (build-frame-perception f ramp-army t-ths '() (list live-ramp-depot live-main-cc alt-outer-oc)
                                                  #:supply-used 130 #:supply-cap 200 #:race 'Terran)
                          #f intent-ramp))
  (step-ramp! 40000)
  (define msq-r0 (hash-ref (squad-registry-squads reg-ramp) 'main-army))
  (check-true (< (dist2d (squad-record-objective-x msq-r0) (squad-record-objective-y msq-r0) 140.0 140.0) 12.0)
              "Initially targets live-visible enemy ramp/main cluster")
  (step-ramp! 40700) ; >= 672f (30s) with <2.5t vanguard progress & 0 enemy damage on LIVE-VISIBLE ramp!
  (define msq-r1 (hash-ref (squad-registry-squads reg-ramp) 'main-army))
  (check-true (< (dist2d (squad-record-objective-x msq-r1) (squad-record-objective-y msq-r1) 86.0 28.0) 4.0)
              ">=672f stalled live-visible ramp objective rotates cleanly to undefended outer OrbitalCommand @(86, 28)")
  ;; 3c. Ground squad (5 Marauders + 2 Marines = 2.0 < 4.0 AA sup, plus Medivac healer) ignores void-edge enemy Medivac!
  (define reg-void (make-squad-registry))
  (define marauders-low-aa
    (append (mk-many 'marauder 5 110.0 110.0 1.0)
            (mk-many 'marine 2 110.5 110.5 0.8)
            (list (mk-unit 'medivac 109.0 109.0 #:flying? #t))))
  (define void-medivac (hash-set (mk-unit 'medivac 2.0 150.0 #:id 960201 #:flying? #t) 'pathable? #f))
  (step-squad-registry! reg-void
                        (build-frame-perception 41000 marauders-low-aa t-ths (list void-medivac) (list alt-outer-oc)
                                                #:supply-used 90 #:supply-cap 200 #:race 'Terran)
                        #f intent-ramp)
  (define msq-vd (hash-ref (squad-registry-squads reg-void) 'main-army))
  (check-true (< (dist2d (squad-record-objective-x msq-vd) (squad-record-objective-y msq-vd) 86.0 28.0) 4.0)
              "Ground squad (<4 AA sup / void terrain) ignores void-edge Medivac and targets playable ground base")
  ;; 3d. Dynamic home-xy re-anchor when starting Main @(32, 32) is dead and oldest living TownHall is @(92, 36)!
  (define reg-reanch (make-squad-registry))
  (define th-start (mk-bldg 'orbital-command 32.0 32.0 #:id 960301 #:sh 0.0))
  (define th-exp (mk-bldg 'orbital-command 92.0 36.0 #:id 960302 #:sh 0.0))
  (define intent-re (make-default-macro-tactical-intent #:primary-objective-xy '(150.0 . 150.0) #:defend-bases-xy '((92.0 . 36.0))))
  (step-squad-registry! reg-reanch
                        (build-frame-perception 1000 ramp-army (list th-start th-exp) '() '() #:supply-used 90 #:supply-cap 200 #:race 'Terran)
                        #f intent-re)
  ;; Now starting Main @(32, 32) is destroyed; an enemy Marine stranded at dead Main @(33, 33) must NOT trigger home-breach?!
  (define-values (_svr _ndr hb-dead-main?)
    (step-squad-registry! reg-reanch
                          (build-frame-perception 5000 ramp-army (list th-exp) (list (mk-unit 'marine 33.0 33.0)) '()
                                                  #:supply-used 90 #:supply-cap 200 #:race 'Terran)
                          #f intent-re))
  (check-false hb-dead-main? "Dead starting Main with 0 living allied buildings within 18t re-anchors home-xy to living TownHall"))

;; -----------------------------------------------------------------------------
;; 12. W43-P0-5: >=4 Heavy-Ground 56-Sup Regroup, Home-Camp Counter-Wave & >=14-Sup Wave Batching
;; -----------------------------------------------------------------------------
(test-case "W43-4: >=4 Immortal/Archon/Lurker 56-sup regroup, >=18..24-sup home-camp counter-wave & >=14-sup >22t wave batching"
  (define z-ths
    (list (mk-bldg 'hive 32.0 32.0 #:hp 2500.0 #:sh 0.0)
          (mk-bldg 'hatchery 54.0 32.0 #:hp 1500.0 #:sh 0.0)
          (mk-bldg 'hatchery 92.0 36.0 #:hp 1500.0 #:sh 0.0)))
  (define drones-52 (mk-many 'drone 52 34.0 34.0 3.0))
  (define intent-z3
    (make-default-macro-tactical-intent
     #:posture 'macro-expand
     #:harass-enabled? #f
     #:primary-objective-xy '(154.0 . 154.0)
     #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0) (92.0 . 36.0))))
  ;; 4a. >=4 Immortal + Archon heavy-ground anchors (36 enemy front sup -> old floor 24.5) holds 36-sup Roach wave until >=56 sup!
  (define immo-archon-ball
    (append (mk-many 'immortal 3 146.0 146.0 1.5)
            (mk-many 'archon 2 147.0 147.0 1.5)
            (mk-many 'stalker 8 145.0 145.0 1.8)))
  (define reg-hg (make-squad-registry))
  (define roach-36 (mk-many 'roach 18 52.0 33.0 1.8))
  (step-squad-registry! reg-hg
                        (build-frame-perception 19000 (append drones-52 roach-36) z-ths immo-archon-ball '()
                                                #:supply-used 90 #:supply-cap 200 #:race 'Zerg)
                        #f intent-z3)
  (check-equal? (length (squad-registry-tags-for reg-hg 'main-army)) 0
                "36-sup wave must hold in reinforce-staging for >=56-sup floor against >=4 Immortal/Archon anchors")
  (define roach-58 (append roach-36 (mk-many 'roach 11 53.0 33.5 1.8)))
  (step-squad-registry! reg-hg
                        (build-frame-perception 19050 (append drones-52 roach-58) z-ths immo-archon-ball '()
                                                #:supply-used 112 #:supply-cap 200 #:race 'Zerg)
                        #f intent-z3)
  (check-equal? (length (squad-registry-tags-for reg-hg 'main-army)) 29 ">=56-sup wave promotes together against Immortal/Archon ball")
  ;; 4b. Outer 3rd-base camp (@(96, 36)) with >=2 safe bases (@(32, 32) & @(54, 32)) stages >=18..24-sup counter-wave!
  (define camp-enemy (append (mk-many 'stalker 8 96.0 36.0 1.5) (mk-many 'zealot 4 95.0 36.0 1.5))) ; 24 enemy sup at 3rd base
  (define reg-cw (make-squad-registry))
  (define hatch-10 (mk-many 'roach 5 52.0 32.0 1.2))
  (step-squad-registry! reg-cw
                        (build-frame-perception 19200 (append drones-52 hatch-10) z-ths camp-enemy '()
                                                #:supply-used 64 #:supply-cap 200 #:race 'Zerg)
                        #f intent-z3)
  (check-equal? (length (squad-registry-tags-for reg-cw 'home-defense)) 0
                "10-sup trickle must NOT drip-feed 1-by-1 into outer 3rd-base camp while >=2 safe bases remain")
  (check-equal? (length (squad-registry-tags-for reg-cw 'reinforce-staging)) 5)
  (define hatch-24 (append hatch-10 (mk-many 'roach 7 52.5 32.5 1.5)))
  (step-squad-registry! reg-cw
                        (build-frame-perception 19240 (append drones-52 hatch-24) z-ths camp-enemy '()
                                                #:supply-used 78 #:supply-cap 200 #:race 'Zerg)
                        #f intent-z3)
  (check-equal? (length (squad-registry-tags-for reg-cw 'reinforce-staging)) 0 "24-sup counter-wave unleashes cohesively")
  ;; 4c. Long-distance (>22.0t from main-army) + enemy_val >= 2200 holds <14.0-sup reinforce-staging in 'regroup until >=14.0 sup!
  (define reg-ld (make-squad-registry))
  (define fwd-64 (mk-many 'roach 32 124.0 124.0 2.0))
  (define owm-2600 (mk-owm-summary 20000 'Protoss 38.0 2600.0))
  (step-squad-registry! reg-ld (build-frame-perception 20000 (append drones-52 fwd-64) z-ths '() '() #:supply-used 118 #:supply-cap 200 #:race 'Zerg) owm-2600 intent-z3)
  (define rear-10 (mk-many 'roach 5 36.0 36.0 1.0)) ; 10.0 sup (>=6.0 old floor, <14.0!), >22.0t from (124, 124)
  (define-values (sv-ld10 _nd10 _hb10)
    (step-squad-registry! reg-ld (build-frame-perception 20030 (append drones-52 fwd-64 rear-10) z-ths '() '() #:supply-used 128 #:supply-cap 200 #:race 'Zerg) owm-2600 intent-z3))
  (check-equal? (squad-view-state (findf (lambda (sv) (eq? (squad-view-id sv) 'reinforce-staging)) sv-ld10)) 'regroup
                "10.0-sup (<14.0) rear spawn >22t from main-army vs >=2200 enemy val holds 'regroup at stage-anchor")
  (define rear-14 (append rear-10 (mk-many 'roach 2 36.5 36.5 0.8))) ; 14.0 sup -> releases convoy!
  (define-values (sv-ld14 _nd14 _hb14)
    (step-squad-registry! reg-ld (build-frame-perception 20060 (append drones-52 fwd-64 rear-14) z-ths '() '() #:supply-used 132 #:supply-cap 200 #:race 'Zerg) owm-2600 intent-z3))
  (check-not-equal? (squad-view-state (findf (lambda (sv) (eq? (squad-view-id sv) 'reinforce-staging)) sv-ld14)) 'regroup
                    ">=14.0-sup batch releases out of 'regroup to march as cohesive convoy"))

;; -----------------------------------------------------------------------------
;; 13. W44-P0-2 & W44-P1-3: Proportional Vanguard Pullback & <8:30 >90s Blind Push Caution
;; -----------------------------------------------------------------------------
(test-case "W44-1: Proportional vanguard-pullback-to-reinforce? (<20 sup rear wave) & <8:30 >90s staleness >=44-sup push caution"
  (define ths-2 (list (mk-bldg 'nexus 32.0 32.0) (mk-bldg 'nexus 54.0 32.0)))
  (define intent-p
    (make-default-macro-tactical-intent
     #:posture 'counter-timing
     #:timing-attack-ready? #t
     #:harass-enabled? #f
     #:primary-objective-xy '(150.0 . 150.0)
     #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
  ;; 1a. Outnumbered 16-sup vanguard (4 Immortals @(132,132)) vs 24-sup Marauders @(144,144) pulls back for 8-sup rear Immortals!
  (define vg-16 (mk-many 'immortal 4 132.0 132.0 1.2))
  (define e-24 (mk-many 'marauder 12 144.0 144.0 1.8))
  (define (linkup rear cam)
    (define reg (make-squad-registry))
    (step-squad-registry! reg
                          (build-frame-perception 14000 (append vg-16 (mk-many 'immortal 5 131.0 131.0 1.2))
                                                  ths-2 '() '() #:supply-used 76 #:supply-cap 114 #:race 'Protoss)
                          #f intent-p)
    (define fp (build-frame-perception 14080 (append vg-16 rear) ths-2 e-24 '()
                                       #:supply-used 64 #:supply-cap 114 #:race 'Protoss))
    (define-values (views _nd _hb) (step-squad-registry! reg fp #f intent-p))
    (define main (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) views))
    (check-equal? (squad-view-state main) 'regroup
                  "An outnumbered vanguard still withdraws when its rear wave is split")
    (define budget
      (make-default-fairplay-tactical-budget #:frame 14080 #:cam-x cam #:cam-y cam
                                            #:assigned-control-groups (hasheq 'main-army 1)))
    (define orders
      (step-squad-micro! reg (make-squad-ability-state) fp views budget (make-order-ledger)))
    (define move
      (findf (lambda (b) (and (eq? (tactical-command-batch-squad-id b) 'main-army)
                              (eq? (tactical-command-batch-kind b) 'batch-move)))
             orders))
    (check-not-false move)
    (list (tactical-command-batch-target-x move) (tactical-command-batch-target-y move)))
  (define rear-8 (mk-many 'immortal 2 56.0 34.0 0.8))
  (check-true (< (cadr (linkup rear-8 132.0)) 40.0) "Link up with the eight-supply rear wave")
  ;; Same center and total supply. One Immortal alone cannot cover the meeting point.
  (define together (list (mk-unit 'immortal 49.0 60.0) (mk-unit 'immortal 51.0 60.0)))
  (define apart (list (hash-set (car together) 'y 36.0) (hash-set (cadr together) 'y 84.0)))
  (for ([cam '(32.0 132.0)])
    (check-true (< (cadr (linkup apart cam)) 40.0) "Fall back toward the natural")
    (check-true (< (cadr (linkup (cons (mk-unit 'immortal 50.0 60.0) apart) cam)) 40.0)
                "Do not count stragglers on either route")
    (define target (linkup together cam))
    (check-true (< (dist2d (car target) (cadr target) 50.0 60.0) 3.0)
                "Meet the wave once it has arrived"))
  ;; 1b. Pre-8:30 (frame=8000 < 11424) vs >=2-base enemy with >90s production staleness blocks <44-sup blind cross-map commit!
  (define owm-stale (make-opponent-world-model 'Terran))
  (hash-set! (opponent-world-model-known-bldgs owm-stale) 77001
             (tracked-enemy-bldg 77001 'command-center 'command-center 150.0 150.0 1500.0 1.0 0 0 0 #t #f 400 400 0))
  (hash-set! (opponent-world-model-known-bldgs owm-stale) 77002
             (tracked-enemy-bldg 77002 'command-center 'command-center 128.0 150.0 1500.0 1.0 200 200 0 #t #f 400 400 0))
  (set-opponent-world-model-last-summary! owm-stale (mk-owm-summary 8000 'Terran 18.0 1100.0 (hasheq 'command-center 2) 0))
  (define reg-f90 (make-squad-registry))
  (define army-32 (append (mk-many 'stalker 12 90.0 90.0 1.5) (mk-many 'zealot 4 91.0 90.0 1.5))) ; 32.0 < 44.0 sup
  (define-values (sv-32 _nd32 _hb32)
    (step-squad-registry! reg-f90
                          (build-frame-perception 8000 army-32 ths-2 '() '() #:supply-used 72 #:supply-cap 114 #:race 'Protoss)
                          owm-stale intent-p))
  (check-not-equal? (squad-view-state (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) sv-32)) 'commit
                    "<44-sup main-army holds pre-8:30 blind cross-map commit when 2+ base enemy prod staleness >90s")
  (define army-46 (append army-32 (mk-many 'stalker 7 89.5 90.5 1.5))) ; 46.0 >= 44.0 sup
  (define-values (sv-46 _nd46 _hb46)
    (step-squad-registry! reg-f90
                          (build-frame-perception 8040 army-46 ths-2 '() '() #:supply-used 86 #:supply-cap 114 #:race 'Protoss)
                          owm-stale intent-p))
  (check-equal? (squad-view-state (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) sv-46)) 'commit
                ">=44-sup main-army satisfies midgame blind push caution floor and commits"))

;; -----------------------------------------------------------------------------
;; 14. W44-P0-3, W44-P1-2 & W44-P1-3: <75e Viper/Corruptor Staging, >75s Recon & <=18t/Spore Home Leash
;; -----------------------------------------------------------------------------
(test-case "W44-2: <75e Viper home tether, <4 Corruptor BL staging at >=0.25 air share, >75s outer recon & <=18t/Spore leash"
  ;; 2a. <75e Viper w/ safe >500 HP Hive holds out of main-army (home-defense tether), & <4 Corruptors stage even at >=0.25 air share
  (define z-bldgs
    (list (mk-bldg 'hive 32.0 32.0 #:hp 2500.0 #:sh 0.0)
          (mk-bldg 'greater-spire 36.0 35.0 #:hp 1000.0 #:sh 0.0)))
  (define intent-z
    (make-default-macro-tactical-intent #:posture 'macro-expand #:harass-enabled? #f
                                        #:primary-objective-xy '(150.0 . 150.0)
                                        #:defend-bases-xy '((32.0 . 32.0))))
  (define vpr-50 (mk-unit 'viper 38.0 38.0 #:id 970101 #:energy 50.0 #:flying? #t))
  (define corrs-2 (list (mk-unit 'corruptor 40.0 40.0 #:id 970201 #:flying? #t)
                        (mk-unit 'corruptor 41.0 40.0 #:id 970202 #:flying? #t)))
  (define roach-12 (mk-many 'roach 12 90.0 90.0 1.5))
  (define e-voids (mk-many 'void-ray 4 148.0 148.0 1.5 #:flying? #t)) ; enemy-air-share = 1.0 >= 0.25!
  (define reg-z (make-squad-registry))
  (step-squad-registry! reg-z
                        (build-frame-perception 20000 (append (cons vpr-50 corrs-2) roach-12) z-bldgs e-voids '()
                                                #:supply-used 150 #:supply-cap 200 #:race 'Zerg)
                        #f intent-z)
  (check-equal? (squad-registry-owner-of reg-z 970101) 'detectors-support)
  (check-equal? (hash-ref (squad-registry-tether-map reg-z) 970101 #f) 'home-defense
                "<75e Viper with Consume building tethers safely to home-defense, never frontline main-army")
  (check-equal? (squad-registry-owner-of reg-z 970201) 'reinforce-staging
                "<4 live Corruptors under ready GreaterSpire stage for BL morph even when enemy-air-share >= 0.25")
  (check-equal? (squad-registry-owner-of reg-z 970202) 'reinforce-staging)

  ;; 2b. Observer #2 routes to outer 3rd/4th expansion-pad recon when OWM staleness >75s despite confirmed enemy Main Cannon
  (define owm-aa (make-opponent-world-model 'Protoss))
  (hash-set! (opponent-world-model-known-bldgs owm-aa) 78001
             (tracked-enemy-bldg 78001 'photon-cannon 'photon-cannon 150.0 150.0 150.0 1.0 0 0 0 #t #f 500 150 0))
  (set-opponent-world-model-last-summary! owm-aa (mk-owm-summary 9000 'Protoss 24.0 1600.0 (hasheq 'photon-cannon 1) 1))
  (define obs-1 (mk-unit 'observer 90.0 90.0 #:id 970301 #:flying? #t))
  (define obs-2 (mk-unit 'observer 50.0 50.0 #:id 970302 #:flying? #t))
  (define reg-obs (make-squad-registry))
  (step-squad-registry! reg-obs
                        (build-frame-perception 9000 (append (list obs-1 obs-2) (mk-many 'stalker 10 90.0 90.0 1.5))
                                                (list (mk-bldg 'nexus 32.0 32.0)) '() '()
                                                #:supply-used 70 #:supply-cap 114 #:race 'Protoss)
                        owm-aa intent-z)
  (check-equal? (squad-registry-owner-of reg-obs 970302) 'recon-scout
                "Observer #2 activates outer-pad perimeter recon when OWM staleness >75s despite Main static AA")
  (define rsq-obs (hash-ref (squad-registry-squads reg-obs) 'recon-scout))
  (check-true (> (dist2d (squad-record-objective-x rsq-obs) (squad-record-objective-y rsq-obs) 152.0 152.0) 22.0)
              "Outer recon routes to 3rd/4th pads (>22t clear of enemy Main static AA)"))

;; -----------------------------------------------------------------------------
;; 15. W45-1: 15s (336f) Post-Retreat Rally-Hold, Abandoned-Proxy Auto-Retreat & Battery Leash
;; -----------------------------------------------------------------------------
(test-case "W45-1: 336f post-retreat rally-hold, abandoned-proxy auto-retreat & W45-OPEN-2 Battery leash"
  ;; 1a. Abandoned-proxy 'reinforce-staging (>30t from owned THs, 0 grounded producers <=18t) immediately enters 'retreat
  (define reg-prx (make-squad-registry))
  (define prx-marines (list (mk-unit 'marine 85.0 85.0 #:id 980101)
                            (mk-unit 'marine 85.5 85.2 #:id 980102)
                            (mk-unit 'marine 86.0 85.0 #:id 980103))) ; 3.0 sup < 6.0 CONVOY-MIN-SUPPLY
  (define prx-th (list (mk-bldg 'command-center 32.0 32.0 #:sh 0.0)
                       (mk-bldg 'barracks-flying 45.0 45.0 #:hp 1000.0 #:sh 0.0)))
  (define intent-t (make-default-macro-tactical-intent #:posture 'macro-expand #:harass-enabled? #f
                                                       #:primary-objective-xy '(150.0 . 150.0)
                                                       #:defend-bases-xy '((32.0 . 32.0))))
  (define-values (svs-prx _ndp _hbp)
    (step-squad-registry! reg-prx (build-frame-perception 6000 prx-marines prx-th '() '() #:supply-used 40 #:supply-cap 62 #:race 'Terran)
                          #f intent-t))
  (define rv-prx (findf (lambda (sv) (eq? (squad-view-id sv) 'reinforce-staging)) svs-prx))
  (check-not-false rv-prx "3 orphaned proxy Marines stay in reinforce-staging")
  (check-equal? (squad-view-state rv-prx) 'retreat
                "Abandoned-proxy reinforce-staging (>30t from THs, 0 nearby grounded producers) immediately retreats home")

  ;; 1b. 15s (336f) post-retreat/wipe lock holds reinforce-staging at stage-anchor after forward main-army wipe
  (define reg-lock (make-squad-registry))
  (define main-fwd (mk-many 'marine 10 110.0 110.0 1.5))
  (for ([u (in-list main-fwd)]) (hash-set! (squad-registry-tag-owner reg-lock) (hash-ref u 'id) 'main-army))
  (step-squad-registry! reg-lock (build-frame-perception 10000 main-fwd (list (mk-bldg 'orbital-command 32.0 32.0 #:sh 0.0)) '() '()
                                                         #:supply-used 60 #:supply-cap 100 #:race 'Terran)
                        #f intent-t)
  ;; Main army wiped at f=10040; 8 fresh Marines spawn at home -> must hold in reinforce-staging for 336f (until 10376)
  (define fresh-8 (mk-many 'marine 8 36.0 36.0 1.2))
  (step-squad-registry! reg-lock (build-frame-perception 10040 fresh-8 (list (mk-bldg 'orbital-command 32.0 32.0 #:sh 0.0)) '() '()
                                                         #:supply-used 48 #:supply-cap 100 #:race 'Terran)
                        #f intent-t)
  (check-equal? (length (squad-registry-tags-for reg-lock 'main-army)) 0
                "Post-wipe 336f rally-hold locks fresh reinforcements in reinforce-staging at stage-anchor")
  (check-equal? (length (squad-registry-tags-for reg-lock 'reinforce-staging)) 8)

  ;; 1c. W45-OPEN-2: Battery-leashed home-defense under 'defend-rush keeps low-escort Immortal within <=10t of ShieldBattery
  (define reg-bat (make-squad-registry))
  (define p-ths-bat (list (mk-bldg 'nexus 32.0 32.0)
                          (mk-bldg 'nexus 52.0 32.0)
                          (hash-set (mk-bldg 'shield-battery 58.0 36.0 #:hp 150.0 #:sh 150.0) 'energy 100.0)))
  (define imm-solo (list (mk-unit 'immortal 57.0 35.5 #:id 980201)
                         (mk-unit 'stalker 56.5 35.0 #:id 980202))) ; escort = 2.0 < 8.0 sup
  (define far-roaches (mk-many 'roach 4 76.0 42.0 1.5)) ; 19t from ShieldBattery (58,36), <=38t from Natural (52,32)
  (define intent-dr (make-default-macro-tactical-intent #:posture 'defend-rush #:harass-enabled? #f
                                                        #:primary-objective-xy '(150.0 . 150.0)
                                                        #:defend-bases-xy '((32.0 . 32.0) (52.0 . 32.0))))
  (define-values (svs-bat _ndb _hbb)
    (step-squad-registry! reg-bat (build-frame-perception 7200 imm-solo p-ths-bat far-roaches '()
                                                          #:supply-used 46 #:supply-cap 70 #:race 'Protoss)
                          #f intent-dr))
  (define hd-bat (findf (lambda (sv) (eq? (squad-view-id sv) 'home-defense)) svs-bat))
  (check-not-false hd-bat)
  (check-equal? (squad-view-state hd-bat) 'stage
                "Low-escort (<8 sup) home-defense Immortal holds 'stage at ShieldBattery instead of chasing 19t solo")
  (define hd-sq-bat (hash-ref (squad-registry-squads reg-bat) 'home-defense))
  (check-true (<= (dist2d (squad-record-anchor-x hd-sq-bat) (squad-record-anchor-y hd-sq-bat) 58.0 36.0) 10.0)
              "Battery-leashed home-defense anchor stays strictly <=10.0t from front ShieldBattery"))

;; -----------------------------------------------------------------------------
;; 16. W45-2: Endgame Standoff Unlock (W45-T1), Mined-Out Worker Cycling, Base-Switch, Obs#2 & Post-4:15 Overlords
;; -----------------------------------------------------------------------------
(test-case "W45-2: W45-T1 standoff unlock + mined-out >=6-worker cycling + Obs#2 map-spread + post-4:15 Overlord outer ring"
  ;; 2a. W45-T1: Uncontested air superiority (12 Liberators vs 10 Sieged Tanks, 0 mobile AA) unlocks heavy-turtle standoff!
  (define reg-t1 (make-squad-registry))
  (define t-bases-4 (list (mk-bldg 'orbital-command 32.0 32.0 #:sh 0.0)
                          (mk-bldg 'orbital-command 52.0 32.0 #:sh 0.0)
                          (mk-bldg 'orbital-command 72.0 32.0 #:sh 0.0)
                          (mk-bldg 'orbital-command 92.0 32.0 #:sh 0.0)))
  (define scvs-74 (mk-many 'scv 74 34.0 34.0 3.0))
  (define libs-12 (mk-many 'liberator 12 85.0 85.0 2.0 #:flying? #t)) ; 36 sup + 50 bio = 86 vanguard sup (< 92!)
  (define bio-50 (append (mk-many 'marauder 15 84.0 84.0 2.0) (mk-many 'hellbat 10 85.0 84.0 2.0)))
  (for ([u (in-list (append libs-12 bio-50))])
    (hash-set! (squad-registry-tag-owner reg-t1) (hash-ref u 'id) 'main-army))
  (define enemy-tanks-10 (mk-many 'siege-tank-sieged 10 140.0 140.0 2.5)) ; 30 sup, 0 mobile AA!
  (define enemy-t-bldgs (list (mk-bldg 'orbital-command 146.0 146.0 #:sh 0.0)
                              (mk-bldg 'missile-turret 142.0 142.0 #:hp 250.0 #:sh 0.0)))
  (define owm-t1 (mk-owm-summary 54000 'Terran 30.0 2750.0 (hasheq 'orbital-command 1 'missile-turret 3) 10))
  (define intent-t1 (make-default-macro-tactical-intent #:posture 'anti-turtle #:harass-enabled? #f
                                                        #:primary-objective-xy '(146.0 . 146.0)
                                                        #:defend-bases-xy '((32.0 . 32.0) (52.0 . 32.0) (72.0 . 32.0) (92.0 . 32.0))))
  (step-squad-registry! reg-t1 (build-frame-perception 54000 (append scvs-74 libs-12 bio-50) t-bases-4 enemy-tanks-10 enemy-t-bldgs
                                                       #:minerals 1793 #:vespene 0 #:supply-used 176 #:supply-cap 200 #:race 'Terran)
                        owm-t1 intent-t1)
  (check-false (hash-ref (squad-registry-visited-sweep-pads reg-t1) 'sub-critical-turtle-active? #t)
               "Uncontested air superiority (>=2x sup, 0 mobile AA, Liberators AG DPS > 0) decays can-reinforce-army? and unlocks standoff")
  ;; Also verify 672f (30s) army-supply stagnation decays can-reinforce-army? even when mobile enemy AA exists!
  (define reg-stag (make-squad-registry))
  (for ([u (in-list bio-50)]) (hash-set! (squad-registry-tag-owner reg-stag) (hash-ref u 'id) 'main-army))
  (define e-tanks-vik (append enemy-tanks-10 (mk-many 'viking 4 140.0 142.0 1.5 #:flying? #t)))
  (define owm-stag (mk-owm-summary 54000 'Terran 38.0 3400.0 (hasheq 'orbital-command 1 'missile-turret 3) 10))
  (step-squad-registry! reg-stag (build-frame-perception 54000 (append scvs-74 bio-50) t-bases-4 e-tanks-vik enemy-t-bldgs
                                                         #:minerals 1793 #:vespene 0 #:supply-used 176 #:supply-cap 200 #:race 'Terran)
                        owm-stag intent-t1)
  (check-true (hash-ref (squad-registry-visited-sweep-pads reg-stag) 'sub-critical-turtle-active? #f)
              "Before 672f stagnation, sub-critical ground army holds standoff vs 10 Tanks + 4 Vikings")
  (step-squad-registry! reg-stag (build-frame-perception 54700 (append scvs-74 bio-50) t-bases-4 e-tanks-vik enemy-t-bldgs
                                                         #:minerals 1793 #:vespene 0 #:supply-used 176 #:supply-cap 200 #:race 'Terran)
                        owm-stag intent-t1)
  (check-false (hash-ref (squad-registry-visited-sweep-pads reg-stag) 'sub-critical-turtle-active? #t)
               "After >=672f (30s) with <2.0 army supply growth, can-reinforce-army? decays to #f and unlocks standoff")

  ;; 2b. W45-T1: Mined-out surplus worker cycling activates at supply=176 (>=160) on gas-depleted economy with >=6-worker cohort!
  (define cyc-dir
    (evaluate-maxout-supply-cycling
     'Terran #:supply-used 176 #:supply-cap 200 #:minerals 1793 #:gas 0 #:gas-rate 0.0
     #:workers 74 #:worker-target 15 #:live-mining-bases 1 #:ally-workers scvs-74
     #:enemy-main-x 146.0 #:enemy-main-y 146.0))
  (check-true (maxout-cycling-directive-cycling-raid-active? cyc-dir)
              "Mined-out surplus worker cycling activates at supply=176 (workers=74 >= W*+12, 0G gas)")
  (check-true (>= (length (maxout-cycling-directive-cycling-raid-tags cyc-dir)) 6)
              "Mined-out surplus worker cycling dispatches >=6-worker fair-play cohort (0 FP4 violations)")
  (check-equal? (maxout-cycling-directive-reason cyc-dir) 'mined-out-surplus-worker-cycle)

  ;; 2c. Observer #2+ map-spread NOT blocked solely because enemy Marines/Stalkers exist!
  (define owm-mid (make-opponent-world-model 'Terran))
  (hash-set! (opponent-world-model-known-bldgs owm-mid) 79001
             (tracked-enemy-bldg 79001 'missile-turret 'missile-turret 150.0 150.0 150.0 1.0 0 0 0 #t #f 5000 150 0))
  (define reg-ob2 (make-squad-registry))
  (define obs-a (mk-unit 'observer 85.0 85.0 #:id 980401 #:flying? #t))
  (define obs-b (mk-unit 'observer 50.0 50.0 #:id 980402 #:flying? #t))
  (step-squad-registry! reg-ob2
                        (build-frame-perception 6000 (append (list obs-a obs-b) (mk-many 'stalker 8 85.0 85.0 1.5))
                                                (list (mk-bldg 'nexus 32.0 32.0))
                                                (mk-many 'marine 6 120.0 120.0 1.5) '()
                                                #:supply-used 70 #:supply-cap 114 #:race 'Protoss)
                        owm-mid intent-t1)
  (check-equal? (squad-registry-owner-of reg-ob2 980402) 'recon-scout
                "Observer #2 deploys to map-spread watch even when enemy Marines exist and turret is confirmed")

  ;; 2d. Post-4:15 Overlord outer-ring perimeter spreads past 26t when safe (no enemy air-AA), while fleeing confirmed air-AA
  (define ov-fleet (for/list ([i (in-range 8)]) (mk-unit 'overlord (+ 34.0 i) 34.0 #:id (+ 980500 i) #:flying? #t)))
  (define ov-plan-post
    (plan-overlord-vision-network ov-fleet #:frame 7200 #:base-x 32.0 #:base-y 32.0 #:nat-x 54.0 #:nat-y 32.0
                                  #:enemy-x 150.0 #:enemy-y 150.0 #:expansion-pads '((32.0 . 72.0) (72.0 . 68.0))))
  (check-true (ormap (lambda (a)
                       (and (eq? (overlord-vision-assignment-role a) 'drop-perimeter)
                            (> (min (dist2d (overlord-vision-assignment-target-x a) (overlord-vision-assignment-target-y a) 32.0 32.0)
                                    (dist2d (overlord-vision-assignment-target-x a) (overlord-vision-assignment-target-y a) 54.0 32.0))
                               26.5)))
                     (overlord-vision-plan-assignments ov-plan-post))
              "Post-4:15 Overlord network extends outer-ring / expansion-pad coverage beyond 26t when air-AA is absent")

  ;; 2e. Pro base-switch rotation: >=10s (224f) stall outside fortified choke rotates main-army to exposed alt base!
  (define reg-bsw (make-squad-registry))
  (define bsw-army (append (mk-many 'stalker 10 128.0 128.0 1.4) (mk-many 'zealot 6 128.5 128.0 1.4)))
  (for ([u (in-list bsw-army)]) (hash-set! (squad-registry-tag-owner reg-bsw) (hash-ref u 'id) 'main-army))
  (define choke-fort (list (mk-bldg 'bunker 140.0 140.0 #:id 980601 #:hp 400.0 #:sh 0.0)
                           (mk-bldg 'missile-turret 141.0 140.0 #:id 980602 #:hp 250.0 #:sh 0.0)
                           (mk-bldg 'orbital-command 146.0 146.0 #:id 980603 #:hp 1500.0 #:sh 0.0)
                           (mk-bldg 'orbital-command 92.0 34.0 #:id 980604 #:hp 1500.0 #:sh 0.0)))
  (define choke-tanks (mk-many 'siege-tank-sieged 2 141.0 141.0 1.2))
  (define intent-bsw (make-default-macro-tactical-intent #:posture 'macro-expand #:harass-enabled? #f
                                                         #:primary-objective-xy '(146.0 . 146.0)
                                                         #:defend-bases-xy '((32.0 . 32.0))))
  (define (step-bsw! f)
    (step-squad-registry! reg-bsw
                          (build-frame-perception f bsw-army (list (mk-bldg 'nexus 32.0 32.0)) choke-tanks choke-fort
                                                  #:supply-used 90 #:supply-cap 120 #:race 'Protoss)
                          #f intent-bsw))
  (step-bsw! 18000)
  (step-bsw! 18240) ; >= 224f (10s) stalled outside fortified choke with exposed alt OC @(92, 34)
  (define msq-bsw (hash-ref (squad-registry-squads reg-bsw) 'main-army))
  (check-true (< (dist2d (squad-record-objective-x msq-bsw) (squad-record-objective-y msq-bsw) 92.0 34.0) 8.0)
              ">=224f (10s) stall outside fortified choke triggers cohesive base-switch rotation to exposed alt base @(92, 34)"))

;; -----------------------------------------------------------------------------
;; 17. W46-1: O3 Greed Punish, W46-OPEN-5b 14t Obs Spread, O8a >=6-Sup Proxy Recall & O7a Silence Sweep
;; -----------------------------------------------------------------------------
(test-case "W46-1: O3 enemy-greed-index timing punish + W46-OPEN-5b 14t Observer spread + O8a >=6-sup proxy recall + O7a mined-out silence sweep"
  ;; 1a. O3: Pre-9:00 confirmed 2x Stargate / FleetBeacon with light ground army bypasses blind push caution at 32 sup!
  (define ths-2g (list (mk-bldg 'nexus 32.0 32.0) (mk-bldg 'nexus 54.0 32.0)))
  (define intent-g
    (make-default-macro-tactical-intent #:posture 'macro-expand #:harass-enabled? #f
                                        #:primary-objective-xy '(150.0 . 150.0)
                                        #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
  (define owm-greed (make-opponent-world-model 'Protoss))
  (hash-set! (opponent-world-model-known-bldgs owm-greed) 88001
             (tracked-enemy-bldg 88001 'nexus 'nexus 150.0 150.0 1000.0 1.0 0 0 0 #t #f 400 400 0))
  (hash-set! (opponent-world-model-known-bldgs owm-greed) 88002
             (tracked-enemy-bldg 88002 'nexus 'nexus 128.0 150.0 1000.0 1.0 200 200 0 #t #f 400 400 0))
  (hash-set! (opponent-world-model-known-bldgs owm-greed) 88003
             (tracked-enemy-bldg 88003 'stargate 'stargate 148.0 148.0 600.0 1.0 0 0 0 #t #f 400 400 0))
  (hash-set! (opponent-world-model-known-bldgs owm-greed) 88004
             (tracked-enemy-bldg 88004 'fleet-beacon 'fleet-beacon 146.0 148.0 500.0 1.0 0 0 0 #t #f 400 400 0))
  (set-opponent-world-model-last-summary!
   owm-greed (mk-owm-summary 8000 'Protoss 14.0 900.0 (hasheq 'nexus 2 'stargate 2 'fleet-beacon 1) 0))
  (define reg-gr (make-squad-registry))
  (define army-32g (append (mk-many 'stalker 12 90.0 90.0 1.5) (mk-many 'zealot 4 91.0 90.0 1.5))) ; 32.0 cohesive sup
  (define-values (sv-gr _ndgr _hbgr)
    (step-squad-registry! reg-gr (build-frame-perception 8000 army-32g ths-2g '() '() #:supply-used 72 #:supply-cap 114 #:race 'Protoss)
                          owm-greed intent-g))
  (check-equal? (squad-view-state (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) sv-gr)) 'commit
                "Cohesive 32-sup army bypasses midgame-blind-push-caution? to punish pre-9:00 confirmed FleetBeacon/2-SG greed")
  (check-true (> (hash-ref (squad-registry-visited-sweep-pads reg-gr) 'last-enemy-greed-index 0.0) 0.5)
              "Continuous enemy-greed-index records >0.5 against confirmed pre-9:00 FleetBeacon greed")

  ;; 1b. W46-OPEN-5b: Observer #2 deploys to 'recon-scout when enemy Viking is 20t away (>14t, <old 34t), held at 10t!
  (define owm-obs14 (make-opponent-world-model 'Terran))
  (hash-set! (opponent-world-model-known-bldgs owm-obs14) 88101
             (tracked-enemy-bldg 88101 'command-center 'command-center 150.0 150.0 1500.0 1.0 0 0 0 #t #f 2000 2000 0))
  (define obs-m1 (mk-unit 'observer 85.0 85.0 #:id 990101 #:flying? #t))
  (define obs-m2 (mk-unit 'observer 50.0 50.0 #:id 990102 #:flying? #t))
  (define reg-obs20 (make-squad-registry))
  (step-squad-registry! reg-obs20
                        (build-frame-perception 6000 (append (list obs-m1 obs-m2) (mk-many 'stalker 8 85.0 85.0 1.5))
                                                (list (mk-bldg 'nexus 32.0 32.0))
                                                (list (mk-unit 'viking-fighter 70.0 50.0 #:flying? #t)) '() ; 20.0t > 14.0t!
                                                #:supply-used 70 #:supply-cap 114 #:race 'Protoss)
                        owm-obs14 intent-g)
  (check-equal? (squad-registry-owner-of reg-obs20 990102) 'recon-scout
                "Observer #2 deploys to outer map-spread when enemy Viking is 20t away (>14.0t AA radius)")
  (define reg-obs10 (make-squad-registry))
  (step-squad-registry! reg-obs10
                        (build-frame-perception 6000 (append (list obs-m1 obs-m2) (mk-many 'stalker 8 85.0 85.0 1.5))
                                                (list (mk-bldg 'nexus 32.0 32.0))
                                                (list (mk-unit 'viking-fighter 60.0 50.0 #:flying? #t)) '() ; 10.0t <= 14.0t!
                                                #:supply-used 70 #:supply-cap 114 #:race 'Protoss)
                        owm-obs14 intent-g)
  (check-equal? (squad-registry-owner-of reg-obs10 990102) 'detectors-support
                "Observer #2 stays in detectors-support when enemy Viking is within <=14.0t weapon threat envelope")

  ;; 1c. O8a (#5183215): >=6.0-sup (9.0 sup = 4 Marauders + 1 Marine) abandoned proxy recalls when posture != 'cheese-commit!
  (define reg-prx9 (make-squad-registry))
  (define home-main-m (mk-many 'marine 8 36.0 36.0 1.2))
  (for ([u (in-list home-main-m)]) (hash-set! (squad-registry-tag-owner reg-prx9) (hash-ref u 'id) 'main-army))
  (define prx-9sup
    (list (mk-unit 'marauder 95.0 95.0 #:id 990201)
          (mk-unit 'marauder 95.5 95.0 #:id 990202)
          (mk-unit 'marauder 96.0 95.0 #:id 990203)
          (mk-unit 'marauder 95.0 95.5 #:id 990204)
          (mk-unit 'marine   95.5 95.5 #:id 990205))) ; 9.0 sup >= 6.0 CONVOY-MIN-SUPPLY!
  (for ([u (in-list prx-9sup)]) (hash-set! (squad-registry-tag-owner reg-prx9) (hash-ref u 'id) 'reinforce-staging))
  (define th-prx9 (list (mk-bldg 'orbital-command 32.0 32.0 #:sh 0.0)
                        (mk-bldg 'barracks-flying 48.0 48.0 #:hp 1000.0 #:sh 0.0)))
  (define intent-m9 (make-default-macro-tactical-intent #:posture 'macro-expand #:harass-enabled? #f
                                                        #:primary-objective-xy '(150.0 . 150.0)
                                                        #:defend-bases-xy '((32.0 . 32.0))))
  (define-values (svs-p9 _ndp9 _hbp9)
    (step-squad-registry! reg-prx9 (build-frame-perception 9000 (append home-main-m prx-9sup) th-prx9 '() '()
                                                           #:supply-used 60 #:supply-cap 100 #:race 'Terran)
                          #f intent-m9))
  (define rv-p9 (findf (lambda (sv) (eq? (squad-view-id sv) 'reinforce-staging)) svs-p9))
  (check-not-false rv-p9 "9.0-sup abandoned proxy remains in reinforce-staging")
  (check-equal? (squad-view-state rv-p9) 'retreat
                "O8a: 9.0-sup abandoned proxy (>30t from THs, 0 grounded producers <=18t, posture!=cheese-commit) recalls via 'retreat")
  ;; Negative guard: active reinforcement convoy en route between home and farther-forward main-army does NOT retreat!
  (define reg-enr (make-squad-registry))
  (define fwd-main-m (mk-many 'marine 12 140.0 140.0 1.5))
  (for ([u (in-list fwd-main-m)]) (hash-set! (squad-registry-tag-owner reg-enr) (hash-ref u 'id) 'main-army))
  (define mid-wave-10 (mk-many 'marauder 5 80.0 80.0 1.2))
  (for ([u (in-list mid-wave-10)]) (hash-set! (squad-registry-tag-owner reg-enr) (hash-ref u 'id) 'reinforce-staging))
  (define-values (svs-enr _ndenr _hbenr)
    (step-squad-registry! reg-enr (build-frame-perception 9000 (append fwd-main-m mid-wave-10) th-prx9 '() '()
                                                          #:supply-used 70 #:supply-cap 100 #:race 'Terran)
                          #f intent-m9))
  (define rv-enr (findf (lambda (sv) (eq? (squad-view-id sv) 'reinforce-staging)) svs-enr))
  (when rv-enr
    (check-not-equal? (squad-view-state rv-enr) 'retreat
                      "Active 10-sup reinforcement convoy en route to farther-forward main-army must NOT retreat"))

  ;; 1d. O7a (#5183106): >=90s (2016f) enemy combat silence on mined-out economy unlocks endgame sweep even with 16-sup strike force!
  (define reg-sil (make-squad-registry))
  (define oc-mined (hash-set (mk-bldg 'orbital-command 32.0 32.0 #:sh 0.0) 'ideal-harvesters 0))
  (define strike-16
    (append (mk-many 'marine 4 40.0 40.0 1.0)
            (mk-many 'medivac 3 39.0 40.0 1.0 #:flying? #t)
            (mk-many 'raven 2 38.5 40.0 1.0 #:flying? #t)
            (list (mk-unit 'viking-fighter 40.5 40.0 #:flying? #t)))) ; 16.0 sup (< 24.0!)
  (for ([u (in-list strike-16)]) (hash-set! (squad-registry-tag-owner reg-sil) (hash-ref u 'id) 'main-army))
  (define owm-stale-bc (mk-owm-summary 52000 'Terran 90.0 7292.0 (hasheq 'orbital-command 9 'starport 4) 10))
  (define intent-sil (make-default-macro-tactical-intent #:posture 'macro-expand #:harass-enabled? #f
                                                         #:primary-objective-xy '(150.0 . 150.0)
                                                         #:defend-bases-xy '((32.0 . 32.0))))
  ;; Step 11 times x 200f = 2200f >= 2016f (90s) combat silence on mined-out OC (ideal-harvesters=0)
  (define last-svs-sil '())
  (for ([step-i (in-range 12)])
    (define f (+ 52000 (* step-i 200)))
    (define-values (svs _nd _hb)
      (step-squad-registry! reg-sil
                            (build-frame-perception f strike-16 (list oc-mined) '() '()
                                                    #:minerals 6 #:vespene 285 #:supply-used 49 #:supply-cap 100 #:race 'Terran)
                            owm-stale-bc intent-sil))
    (set! last-svs-sil svs))
  (define tmeta-sil (hash-ref (squad-registry-tether-map reg-sil) 0 (hasheq)))
  (check-true (hash-ref tmeta-sil 'zero-army-endgame-cleanup? #f)
              "O7a: >=90s (2016f) combat silence on mined-out economy unlocks zero-army-endgame-cleanup? even at 16 sup")
  (check-true (< (hash-ref tmeta-sil 'believed-enemy-army-supply 99.0) 6.0)
              "O7a: Stale OWM unseen army belief decays <6.0 supply after >=90s mined-out combat silence")
  (check-equal? (squad-view-state (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) last-svs-sil)) 'commit
                "O7a: Surviving 16-sup mined-out strike force unlocks from 'hold into 'commit endgame sweep"))

;; -----------------------------------------------------------------------------
;; 18. W47-OPEN-6: Defensive Trickle-Muster Hold (iso2), Straggler Re-Staging & #5187191 OWN_BASE_RETREAT Fix
;; -----------------------------------------------------------------------------
(test-case "W47-1: Outnumbered home-defense muster hold + cohesive parity push + core TH breach + straggler re-stage + #5187191 OWN_BASE_RETREAT fix"
  ;; 1a. #5187189 PvZ defend-rush: lone warp-in & outnumbered home-defense hold at rear-muster-anchor instead of trickling 1-by-1!
  (define p-ths-dr
    (list (mk-bldg 'nexus 32.0 32.0 #:hp 1000.0 #:sh 1000.0)
          (mk-bldg 'nexus 54.0 32.0 #:hp 1000.0 #:sh 1000.0)
          (mk-bldg 'gateway 48.0 34.0 #:hp 500.0 #:sh 500.0)))
  (define probes-38 (mk-many 'probe 38 34.0 34.0 2.5))
  (define intent-dr47
    (make-default-macro-tactical-intent
     #:posture 'defend-rush
     #:harass-enabled? #f
     #:primary-objective-xy '(150.0 . 150.0)
     #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
  ;; 44.0-supply Zerg Roach/Hydra army pressing Natural @(56, 32)
  (define zerg-44
    (append (mk-many 'roach 12 56.0 32.0 2.0)
            (mk-many 'hydralisk 10 57.5 32.0 2.0)))
  (define reg-dr (make-squad-registry))
  ;; Existing 1 Immortal in home-defense @(46, 32) + 2 freshly warped-in Zealots @(36, 32) = 8.0 sup vs 44.0 sup (0.18x < 0.55x)!
  (define imm-1 (mk-unit 'immortal 46.0 32.0 #:id 991001))
  (hash-set! (squad-registry-tag-owner reg-dr) 991001 'home-defense)
  (define zealots-2 (list (mk-unit 'zealot 36.0 32.0 #:id 991002)
                          (mk-unit 'zealot 36.5 32.5 #:id 991003)))
  (define fp-dr8
    (build-frame-perception 9000 (append probes-38 (cons imm-1 zealots-2)) p-ths-dr zerg-44 '()
                            #:minerals 250 #:vespene 120 #:supply-used 46 #:supply-cap 78 #:race 'Protoss))
  (define-values (svs-dr8 _nd8 _hb8) (step-squad-registry! reg-dr fp-dr8 #f intent-dr47))
  (check-equal? (length (squad-registry-tags-for reg-dr 'reinforce-staging)) 2
                "W47-OPEN-6: Fresh 2-Zealot warp-in holds in reinforce-staging instead of suicide-trickling into 44-sup Roach/Hydra")
  (define hd-dr8 (findf (lambda (sv) (eq? (squad-view-id sv) 'home-defense)) svs-dr8))
  (check-not-false hd-dr8)
  (check-true (and (memq (squad-view-state hd-dr8) '(regroup stage)) #t)
              "W47-OPEN-6: Outnumbered 1-Immortal home-defense pulls back/holds at rear muster instead of committing solo")
  (define hd-sq-dr (hash-ref (squad-registry-squads reg-dr) 'home-defense))
  (check-true (< (squad-record-anchor-x hd-sq-dr) 32.0)
              "W47-OPEN-6: Rear muster anchor sits behind Main Nexus (x < 32.0) away from Natural siege @(56, 32)")

  ;; 1b. Cohesive defensive push releases cleanly once pooled supply reaches >= 0.65x (30.0 / 44.0 = 0.68x)!
  (define cohort-30
    (append (list imm-1)
            zealots-2
            (mk-many 'immortal 3 30.0 32.0 1.2)
            (mk-many 'zealot 5 31.0 32.5 1.5))) ; 30.0 sup >= 0.65 * 44.0 = 28.6!
  (define fp-dr30
    (build-frame-perception 9200 (append probes-38 cohort-30) p-ths-dr zerg-44 '()
                            #:minerals 200 #:vespene 100 #:supply-used 68 #:supply-cap 94 #:race 'Protoss))
  (define-values (svs-dr30 _nd30 _hb30) (step-squad-registry! reg-dr fp-dr30 #f intent-dr47))
  (check-equal? (length (squad-registry-tags-for reg-dr 'reinforce-staging)) 0
                "W47-OPEN-6: Pooled >=0.65x cohort merges out of reinforce-staging together in one tick")
  (define hd-dr30 (findf (lambda (sv) (eq? (squad-view-id sv) 'home-defense)) svs-dr30))
  (check-not-false hd-dr30)
  (check-equal? (squad-view-state hd-dr30) 'commit
                "W47-OPEN-6: Cohesive >=0.65x defensive cohort commits cleanly into Natural push")

  ;; 1c. Core Main TH critical breach (<=8t AND HP+shield < 60%) immediately bypasses muster hold even at 4.0 sup!
  (define reg-crit (make-squad-registry))
  (define p-ths-crit
    (list (mk-bldg 'nexus 32.0 32.0 #:hp 400.0 #:sh 0.0) ; 400 / 2000 = 20% < 60%!
          (mk-bldg 'nexus 54.0 32.0 #:hp 1000.0 #:sh 1000.0)
          (mk-bldg 'gateway 38.0 34.0 #:hp 500.0 #:sh 500.0)))
  (define zerg-main-breach (mk-many 'roach 10 36.0 32.0 1.5)) ; 4t <= 8.0t from Main Nexus!
  (define zealots-crit (list (mk-unit 'zealot 34.0 32.0 #:id 991101)
                             (mk-unit 'zealot 34.5 32.5 #:id 991102)))
  (define-values (svs-crit _ndc _hbc)
    (step-squad-registry! reg-crit
                          (build-frame-perception 9400 (append probes-38 zealots-crit) p-ths-crit zerg-main-breach '()
                                                  #:minerals 200 #:vespene 50 #:supply-used 42 #:supply-cap 78 #:race 'Protoss)
                          #f intent-dr47))
  (define hd-crit (findf (lambda (sv) (eq? (squad-view-id sv) 'home-defense)) svs-crit))
  (check-not-false hd-crit "Core Main TH breach routes defenders immediately into home-defense")
  (check-equal? (squad-view-state hd-crit) 'commit
                "Core Main TH critical breach (<=8t & HP<60%) commits immediately without muster hold")

  ;; 1d. Isolated rear main-army straggler (>14t behind vanguard, <6.0 local sup, contested corridor) demotes to reinforce-staging!
  (define reg-str (make-squad-registry))
  (define main-fwd-str (mk-many 'stalker 10 120.0 120.0 1.5)) ; 20.0 sup forward vanguard
  (define lone-strag (mk-unit 'zealot 40.0 40.0 #:id 991201)) ; 2.0 sup (<6.0), >14t behind in own territory
  (for ([u (in-list (cons lone-strag main-fwd-str))])
    (hash-set! (squad-registry-tag-owner reg-str) (hash-ref u 'id) 'main-army))
  (define corridor-raiders (mk-many 'zergling 8 80.0 80.0 1.5)) ; contesting midpoint (50% corridor)
  (define intent-str (make-default-macro-tactical-intent #:posture 'macro-expand #:harass-enabled? #f
                                                         #:primary-objective-xy '(150.0 . 150.0)
                                                         #:defend-bases-xy '((32.0 . 32.0))))
  (step-squad-registry! reg-str
                        (build-frame-perception 11000 (cons lone-strag main-fwd-str) (list (mk-bldg 'nexus 32.0 32.0))
                                                corridor-raiders '() #:supply-used 72 #:supply-cap 114 #:race 'Protoss)
                        #f intent-str)
  (check-equal? (squad-registry-owner-of reg-str 991201) 'reinforce-staging
                "W47-OPEN-6: Isolated rear main-army straggler facing contested corridor re-stages into reinforce-staging")

  ;; 1e. #5187191 m7 OWN_BASE_RETREAT fix: winning/equal Zerg army + Overseer near active 3rd base (<=18t) vs cloaked Banshees never false-retreats!
  (define reg-obr (make-squad-registry))
  (define z-ths-obr
    (list (mk-bldg 'hive 32.0 32.0 #:hp 2500.0 #:sh 0.0)
          (mk-bldg 'hatchery 54.0 32.0 #:hp 1500.0 #:sh 0.0)
          (mk-bldg 'hatchery 92.0 36.0 #:hp 1500.0 #:sh 0.0)))
  (define z-army-obr
    (append (mk-many 'hydralisk 10 90.0 38.0 1.8)
            (mk-many 'roach 8 91.0 37.0 1.8))) ; 36.0 sup right next to 3rd Hatch @(92, 36) (<=18t!)
  (define z-ovsr (mk-unit 'overseer 90.0 37.0 #:id 991301 #:flying? #t))
  (for ([u (in-list z-army-obr)]) (hash-set! (squad-registry-tag-owner reg-obr) (hash-ref u 'id) 'main-army))
  (hash-set! (squad-registry-tag-owner reg-obr) 991301 'detectors-support)
  (define msq-obr (hash-ref (squad-registry-squads reg-obr) 'main-army))
  ;; Even if main-army previously entered 'retreat, winning/equal near own active TH (<=18t) MUST immediately exit 'retreat!
  (set-squad-record-state! msq-obr 'retreat)
  (set-squad-record-state-entered-frame! msq-obr 8050)
  (define cloaked-banshees
    (for/list ([i (in-range 4)])
      (hash-set (mk-unit 'banshee (+ 96.0 (* 0.5 i)) 36.0 #:id (+ 991401 i) #:flying? #t) 'cloak 1))) ; 12 sup cloaked Banshees
  (define intent-obr
    (make-default-macro-tactical-intent #:posture 'macro-expand #:harass-enabled? #f
                                        #:primary-objective-xy '(154.0 . 154.0)
                                        #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0) (92.0 . 36.0))))
  (define-values (svs-obr _ndobr _hbobr)
    (step-squad-registry! reg-obr
                          (build-frame-perception 8060 (cons z-ovsr z-army-obr) z-ths-obr cloaked-banshees '()
                                                  #:supply-used 90 #:supply-cap 130 #:race 'Zerg)
                          #f intent-obr))
  (define main-obr (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-obr))
  (when main-obr
    (check-not-equal? (squad-view-state main-obr) 'retreat
                      "#5187191 m7 fix: Winning/equal Zerg army + Overseer within <=18t of own 3rd Hatch must NOT falsely stay/enter 'retreat"))
  (check-false (hash-ref (squad-registry-visited-sweep-pads reg-obr) 'outer-siege-regroup? #f)
               "#5187191 m7 fix: Pooled parity includes mobile Overseer so 4 cloaked Banshees do not trigger outer-siege-regroup?"))

  ;; ---------------------------------------------------------------------------
  ;; 19. Wave 48 Lane 4: Cheese-Commit Launch (#5186470), Anti-Tank-Line (#5185911)
  ;;     & Anti-Cannon-Wall Ling Suicide Guards (#5186147)
  ;; ---------------------------------------------------------------------------
  (test-case "W48-OPEN-1: 12-Pool cheese-commit unblocks main-army from pos=hold into 'commit attack (#5186470)"
    ;; 1a. 8 Zerglings (4.0 supply) at home with OWM unscouted fog reserve and posture='cheese-commit
    ;; must immediately promote into main-army and transition straight to 'commit attacking enemy Natural/Main!
    (define reg-ch (make-squad-registry))
    (define z-ths-ch (list (mk-bldg 'hatchery 32.0 32.0 #:hp 1500.0 #:sh 0.0)
                           (mk-bldg 'spawning-pool 36.0 34.0 #:hp 1000.0 #:sh 0.0)))
    (define drones-13 (mk-many 'drone 13 31.0 31.0 2.0))
    (define lings-8 (mk-many 'zergling 8 38.0 36.0 1.5)) ; 4.0 combat supply (< 10.0 standard regroup floor!)
    ;; Unscouted Protoss OWM belief (400 value fog reserve, 1 base) that previously trapped 12-Pool in 'stage!
    (define owm-ch (mk-owm-summary 2260 'Protoss 6.0 450.0 (hasheq 'nexus 1 'gateway 1) 0))
    (define intent-ch
      (make-default-macro-tactical-intent
       #:posture 'cheese-commit
       #:timing-attack-ready? #t
       #:harass-enabled? #f
       #:primary-objective-xy '(148.0 . 148.0)
       #:defend-bases-xy '((32.0 . 32.0))))
    (define fp-ch
      (build-frame-perception 2260 (append drones-13 lings-8) z-ths-ch '() '()
                              #:minerals 100 #:vespene 0 #:supply-used 17 #:supply-cap 22 #:race 'Zerg))
    (define-values (svs-ch _nd-ch _hb-ch) (step-squad-registry! reg-ch fp-ch owm-ch intent-ch))
    (check-equal? (length (squad-registry-tags-for reg-ch 'main-army)) 8
                  "W48-OPEN-1: 8 Zerglings (4.0 sup) during cheese-commit immediately promote into main-army")
    (define main-ch (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-ch))
    (check-not-false main-ch)
    (check-equal? (squad-view-state main-ch) 'commit
                  "W48-OPEN-1 (#5186470): active cheese-commit immediately transitions main-army to 'commit instead of pos=hold/'stage")
    (define msq-ch (hash-ref (squad-registry-squads reg-ch) 'main-army))
    (check-true (> (squad-record-objective-x msq-ch) 120.0)
                "W48-OPEN-1: committed 12-Pool main-army targets enemy Natural/Main"))

  (test-case "W48-OPEN-4B & W48-OPEN-2: Anti-Tank-Line (#5185911) & Anti-Cannon-Wall Ling (#5186147) suicide guards"
    ;; 1a. Sub-parity Protoss ground army facing >=5 visible Sieged Tanks within 16t with NO undefended outer base
    ;; holds safely at >=15t standoff instead of frontal-feeding into 20 Sieged Tanks!
    (define reg-tk (make-squad-registry))
    (define p-ths-tk (list (mk-bldg 'nexus 32.0 32.0 #:hp 1000.0 #:sh 1000.0)
                           (mk-bldg 'nexus 54.0 32.0 #:hp 1000.0 #:sh 1000.0)))
    (define probes-44 (mk-many 'probe 44 34.0 34.0 2.5))
    (define p-gnd-sub
      (append (mk-many 'stalker 8 100.0 100.0 1.8)
              (mk-many 'zealot 6 101.0 100.5 1.8)
              (mk-many 'immortal 2 99.5 100.0 1.2))) ; 36 sup ground army, 0 air/siege-breakers
    (for ([u (in-list p-gnd-sub)]) (hash-set! (squad-registry-tag-owner reg-tk) (hash-ref u 'id) 'main-army))
    (define msq-tk (hash-ref (squad-registry-squads reg-tk) 'main-army))
    (set-squad-record-state! msq-tk 'commit)
    (set-squad-record-state-entered-frame! msq-tk 12000)
    (define tanks-10
      (append (mk-many 'siege-tank-sieged 10 118.0 100.0 3.0)
              (mk-many 'marauder 6 116.0 100.0 2.0)))
    (define e-cc-fort (list (mk-bldg 'command-center 122.0 100.0 #:hp 1500.0 #:sh 0.0)))
    (define intent-tk
      (make-default-macro-tactical-intent
       #:posture 'counter-timing
       #:timing-attack-ready? #t
       #:harass-enabled? #f
       #:primary-objective-xy '(122.0 . 100.0)
       #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
    (define fp-tk
      (build-frame-perception 12050 (append probes-44 p-gnd-sub) p-ths-tk tanks-10 e-cc-fort
                              #:minerals 400 #:vespene 200 #:supply-used 80 #:supply-cap 110 #:race 'Protoss))
    (define-values (svs-tk _nd-tk _hb-tk) (step-squad-registry! reg-tk fp-tk #f intent-tk))
    (define main-tk (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-tk))
    (check-not-false main-tk)
    (check-true (and (memq (squad-view-state main-tk) '(stage retreat)) #t)
                "W48-OPEN-4B (#5185911): sub-parity ground army does NOT stay in 'commit frontal-feeding >=5 Sieged Tanks")
    (check-true (>= (sim-verdict-standoff-radius (squad-view-verdict main-tk)) 15.0)
                "W48-OPEN-4B: Tank-line guard enforces >=15.0t standoff outside 13.0t Tank range")

    ;; 1b. Same Tank line from safe staging distance (>15t clear), with an undefended outer Terran expansion @(120, 50) >=20t away -> redirects!
    (define reg-tk2 (make-squad-registry))
    (define p-gnd-safe
      (append (mk-many 'stalker 8 96.0 100.0 1.5)
              (mk-many 'zealot 6 96.5 100.5 1.5)
              (mk-many 'immortal 2 95.5 100.0 1.2)))
    (for ([u (in-list p-gnd-safe)]) (hash-set! (squad-registry-tag-owner reg-tk2) (hash-ref u 'id) 'main-army))
    (define msq-tk2 (hash-ref (squad-registry-squads reg-tk2) 'main-army))
    (set-squad-record-state! msq-tk2 'stage)
    (set-squad-record-state-entered-frame! msq-tk2 12050)
    (define e-cc-both (list (mk-bldg 'command-center 122.0 100.0 #:hp 1500.0 #:sh 0.0)
                            (mk-bldg 'command-center 120.0 50.0 #:hp 1500.0 #:sh 0.0)))
    (define fp-tk2
      (build-frame-perception 12100 (append probes-44 p-gnd-safe) p-ths-tk tanks-10 e-cc-both
                              #:minerals 400 #:vespene 200 #:supply-used 80 #:supply-cap 110 #:race 'Protoss))
    (define-values (svs-tk2 _nd-tk2 _hb-tk2) (step-squad-registry! reg-tk2 fp-tk2 #f intent-tk))
    (define main-tk2 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-tk2))
    (check-not-false main-tk2)
    (check-equal? (squad-view-state main-tk2) 'commit
                  "W48-OPEN-4B: With an undefended outer base available, ground army redirects instead of frontal-feeding")
    (check-true (< (abs (- (squad-record-objective-y msq-tk2) 50.0)) 5.0)
                "W48-OPEN-4B: Redirected commit objective targets undefended outer CC @(120, 50)")

    ;; 2a. Pure melee Zerglings charging >=4 Photon Cannons within 12t with NO unprotected expansion -> holds out!
    (define reg-cn (make-squad-registry))
    (define z-ths-cn (list (mk-bldg 'hatchery 32.0 32.0 #:hp 1500.0 #:sh 0.0)
                           (mk-bldg 'hatchery 54.0 32.0 #:hp 1500.0 #:sh 0.0)))
    (define drones-44 (mk-many 'drone 44 34.0 34.0 2.5))
    (define lings-16 (mk-many 'zergling 16 104.0 100.0 1.8)) ; 8 sup pure melee Zerglings, 0 siege-breakers
    (for ([u (in-list lings-16)]) (hash-set! (squad-registry-tag-owner reg-cn) (hash-ref u 'id) 'main-army))
    (define msq-cn (hash-ref (squad-registry-squads reg-cn) 'main-army))
    (set-squad-record-state! msq-cn 'commit)
    (set-squad-record-state-entered-frame! msq-cn 14000)
    (define cannons-6
      (cons (mk-bldg 'nexus 122.0 100.0 #:hp 1000.0 #:sh 1000.0)
            (for/list ([i (in-range 6)])
              (mk-bldg 'photon-cannon (+ 118.0 (* 0.5 (modulo i 3))) (+ 98.0 (* 1.5 (quotient i 3))) #:hp 150.0 #:sh 150.0))))
    (define intent-cn
      (make-default-macro-tactical-intent
       #:posture 'counter-timing
       #:timing-attack-ready? #t
       #:harass-enabled? #f
       #:primary-objective-xy '(122.0 . 100.0)
       #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
    (define fp-cn
      (build-frame-perception 14050 (append drones-44 lings-16) z-ths-cn '() cannons-6
                              #:minerals 400 #:vespene 200 #:supply-used 52 #:supply-cap 80 #:race 'Zerg))
    (define-values (svs-cn _nd-cn _hb-cn) (step-squad-registry! reg-cn fp-cn #f intent-cn))
    (define main-cn (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-cn))
    (check-not-false main-cn)
    (check-true (and (memq (squad-view-state main-cn) '(stage retreat)) #t)
                "W48-OPEN-2 (#5186147): Pure melee Zerglings do NOT suicide-commit into >=4 Photon Cannons")

    ;; 2b. With an unprotected outer Protoss Nexus @(120, 48) available, Lings redirect to runby!
    (define cannons-plus-outer
      (cons (mk-bldg 'nexus 120.0 48.0 #:hp 1000.0 #:sh 1000.0) cannons-6))
    (define fp-cn2
      (build-frame-perception 14100 (append drones-44 lings-16) z-ths-cn '() cannons-plus-outer
                              #:minerals 400 #:vespene 200 #:supply-used 52 #:supply-cap 80 #:race 'Zerg))
    (define-values (svs-cn2 _nd-cn2 _hb-cn2) (step-squad-registry! reg-cn fp-cn2 #f intent-cn))
    (define main-cn2 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-cn2))
    (check-not-false main-cn2)
    (check-false (memq 'main-army
                       (hash-ref (hash-ref (squad-registry-tether-map reg-cn) 0)
                                 'cohort-retreat-sids '())))
    (check-equal? (squad-view-state main-cn2) 'commit
                  "W48-OPEN-2: Pure melee Zerglings redirect to unprotected outer Nexus runby instead of Cannon wall")
    (check-true (< (abs (- (squad-record-objective-y msq-cn) 48.0)) 5.0)
                "W48-OPEN-2: Redirected Ling runby targets unprotected outer Nexus @(120, 48)"))

  ;; ---------------------------------------------------------------------------
  ;; 20. Wave 49 Lane 4: Anti-PF Melee Suicide Guard (#5186380), Winning-Endgame
  ;;     Sweep (#5186446), Midgame Runby Prong & Offensive Rally Muster Guard
  ;; ---------------------------------------------------------------------------
  (test-case "W49-OPEN-1 (#5186380): Pure melee Ling/Bane cohort holds outside Planetary Fortress 7t range or redirects to unprotected base"
    (define reg-pf (make-squad-registry))
    (define z-ths-pf (list (mk-bldg 'hatchery 32.0 32.0 #:hp 1500.0 #:sh 0.0)
                           (mk-bldg 'hatchery 54.0 32.0 #:hp 1500.0 #:sh 0.0)))
    (define drones-44 (mk-many 'drone 44 34.0 34.0 2.5))
    ;; Pure melee light cohort: 16 Zerglings + 4 Banelings (10 sup, 0 Roach/Ravager/Lurker/BL backing)
    (define ling-bane-pf
      (append (mk-many 'zergling 16 106.0 100.0 1.8)
              (mk-many 'baneling 4 105.0 100.0 1.5)))
    (for ([u (in-list ling-bane-pf)]) (hash-set! (squad-registry-tag-owner reg-pf) (hash-ref u 'id) 'main-army))
    (define msq-pf (hash-ref (squad-registry-squads reg-pf) 'main-army))
    (set-squad-record-state! msq-pf 'commit)
    (set-squad-record-state-entered-frame! msq-pf 13000)
    ;; Single Planetary Fortress with repairing SCVs at (120, 100)
    (define pf-fort (list (mk-bldg 'planetary-fortress 120.0 100.0 #:hp 1500.0 #:sh 0.0)))
    (define pf-scvs (mk-many 'scv 6 121.0 100.0 1.5))
    (define intent-pf
      (make-default-macro-tactical-intent
       #:posture 'counter-timing
       #:timing-attack-ready? #t
       #:harass-enabled? #f
       #:primary-objective-xy '(120.0 . 100.0)
       #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
    (define fp-pf
      (build-frame-perception 13050 (append drones-44 ling-bane-pf) z-ths-pf pf-scvs pf-fort
                              #:minerals 400 #:vespene 200 #:supply-used 54 #:supply-cap 80 #:race 'Zerg))
    (define-values (svs-pf _nd-pf _hb-pf) (step-squad-registry! reg-pf fp-pf #f intent-pf))
    (define main-pf (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-pf))
    (check-not-false main-pf)
    (check-true (and (memq (squad-view-state main-pf) '(stage retreat)) #t)
                "W49-OPEN-1 (#5186380): Pure melee Zergling/Baneling cohort does NOT suicide-commit into Planetary Fortress")
    (check-true (>= (sim-verdict-standoff-radius (squad-view-verdict main-pf)) 10.5)
                "W49-OPEN-1: Anti-PF guard enforces >=10.5t standoff safely outside PF 7t range")

    ;; With an unprotected enemy expansion @(120, 48) available, melee Lings redirect instead of hitting PF!
    (define pf-plus-outer
      (cons (mk-bldg 'orbital-command 120.0 48.0 #:hp 1500.0 #:sh 0.0) pf-fort))
    (define fp-pf2
      (build-frame-perception 13100 (append drones-44 ling-bane-pf) z-ths-pf pf-scvs pf-plus-outer
                              #:minerals 400 #:vespene 200 #:supply-used 54 #:supply-cap 80 #:race 'Zerg))
    (define-values (svs-pf2 _nd-pf2 _hb-pf2) (step-squad-registry! reg-pf fp-pf2 #f intent-pf))
    (define main-pf2 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-pf2))
    (check-not-false main-pf2)
    (check-equal? (squad-view-state main-pf2) 'commit
                  "W49-OPEN-1: Pure melee Lings redirect to unprotected outer expansion instead of Planetary Fortress")
    (check-true (< (abs (- (squad-record-objective-y msq-pf) 48.0)) 5.0)
                "W49-OPEN-1: Redirected runby targets unprotected outer OC @(120, 48)")

    ;; Positive control: Zerg cohort WITH heavy BroodLord/Ravager siege backing IS allowed to siege Planetary Fortress!
    (define reg-pf-heavy (make-squad-registry))
    (define heavy-zerg
      (append (mk-many 'brood-lord 6 106.0 100.0 1.8 #:flying? #t)
              (mk-many 'ravager 6 105.0 100.0 1.8))) ; 42 sup pure siege/anti-armor backing!
    (for ([u (in-list heavy-zerg)]) (hash-set! (squad-registry-tag-owner reg-pf-heavy) (hash-ref u 'id) 'main-army))
    (define msq-pfh (hash-ref (squad-registry-squads reg-pf-heavy) 'main-army))
    (set-squad-record-state! msq-pfh 'commit)
    (set-squad-record-state-entered-frame! msq-pfh 13000)
    (define fp-pfh
      (build-frame-perception 13050 (append drones-44 heavy-zerg) z-ths-pf pf-scvs pf-fort
                              #:minerals 400 #:vespene 200 #:supply-used 86 #:supply-cap 120 #:race 'Zerg))
    (define-values (svs-pfh _nd-pfh _hb-pfh) (step-squad-registry! reg-pf-heavy fp-pfh #f intent-pf))
    (define main-pfh (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-pfh))
    (check-equal? (squad-view-state main-pfh) 'commit
                  "W49-OPEN-1 positive control: BroodLord/Ravager heavy siege backing commits cleanly against Planetary Fortress"))

  (test-case "W49-OPEN-3 (#5186446): Winning-endgame 199-sup army with 0 visible enemies deterministically rotates pads -> 4 corners -> fog sectors in 'commit"
    (define reg-ws (make-squad-registry))
    (define t-ths-ws (list (mk-bldg 'orbital-command 32.0 32.0 #:hp 1500.0 #:sh 0.0)
                           (mk-bldg 'orbital-command 54.0 32.0 #:hp 1500.0 #:sh 0.0)))
    (define scvs-58 (mk-many 'scv 58 34.0 34.0 2.5))
    ;; 100+ army supply (~199 total supply) stuck at (80, 120) with 0 visible enemies
    (define army-ws
      (append (mk-many 'marauder 20 80.0 120.0 2.0)
              (mk-many 'marine 30 82.0 120.0 2.0)
              (mk-many 'siege-tank 10 78.0 120.0 2.0))) ; 100 army sup >= 80.0
    (for ([u (in-list army-ws)]) (hash-set! (squad-registry-tag-owner reg-ws) (hash-ref u 'id) 'main-army))
    (define msq-ws (hash-ref (squad-registry-squads reg-ws) 'main-army))
    (set-squad-record-state! msq-ws 'stage)
    (set-squad-record-state-entered-frame! msq-ws 30000)
    ;; Stale OWM with 1 confirmed base at (150, 150) + expansion pads (simulating #5186446 eB=1/2 deadlock!)
    (define owm-ws (make-opponent-world-model 'Terran))
    (set-opponent-world-model-pads!
     owm-ws
     (list (pad-belief-entry 'enemy-main 150.0 150.0 'confirmed-base #f -9999 10000)
           (pad-belief-entry 'enemy-natural 120.0 150.0 'unscouted #f -9999 -9999)
           (pad-belief-entry 'enemy-third 34.0 74.0 'unscouted #f -9999 -9999)))
    (set-opponent-world-model-pads-initialized?! owm-ws #t)
    (set-opponent-world-model-last-summary! owm-ws (mk-owm-summary 30000 'Terran 0.0 0.0 (hasheq 'command-center 1) 0))
    (define intent-ws
      (make-default-macro-tactical-intent
       #:posture 'counter-timing
       #:harass-enabled? #f
       #:primary-objective-xy '(150.0 . 150.0)
       #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
    ;; Tick 1 (f=30000): starts zero-visible-enemy timer
    (step-squad-registry! reg-ws
                          (build-frame-perception 30000 (append scvs-58 army-ws) t-ths-ws '() '()
                                                  #:supply-used 199 #:supply-cap 200 #:race 'Terran)
                          owm-ws intent-ws)
    ;; Tick 2 (f=30460, +460f >= 448f = 20s): winning-endgame-sweep activates, forces 'commit onto Stage 1 pad!
    (define-values (svs-ws1 _nd-ws1 _hb-ws1)
      (step-squad-registry! reg-ws
                            (build-frame-perception 30460 (append scvs-58 army-ws) t-ths-ws '() '()
                                                    #:supply-used 199 #:supply-cap 200 #:race 'Terran)
                            owm-ws intent-ws))
    (define main-ws1 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-ws1))
    (check-equal? (squad-view-state main-ws1) 'commit
                  "W49-OPEN-3 (#5186446): Winning 199-sup army with >=20s 0-visible enemies forces 'commit sweep (never 'stage)")
    (define tmeta-ws1 (hash-ref (squad-registry-tether-map reg-ws) 0 (hasheq)))
    (check-true (hash-ref tmeta-ws1 'winning-endgame-sweep-active? #f)
                "W49-OPEN-3: nav-meta publishes winning-endgame-sweep-active? = #t")
    (define wp1 (cons (squad-record-objective-x msq-ws) (squad-record-objective-y msq-ws)))
    ;; Tick 3 (f=30920, +460f >= 448f dwell without sighting): MUST deterministically advance to a DIFFERENT waypoint!
    (step-squad-registry! reg-ws
                          (build-frame-perception 30920 (append scvs-58 army-ws) t-ths-ws '() '()
                                                  #:supply-used 199 #:supply-cap 200 #:race 'Terran)
                          owm-ws intent-ws)
    (define wp2 (cons (squad-record-objective-x msq-ws) (squad-record-objective-y msq-ws)))
    (check-true (> (dist2d (car wp1) (cdr wp1) (car wp2) (cdr wp2)) 8.0)
                "W49-OPEN-3: After 20s (448f) zero-sighting dwell, sweep deterministically rotates to next unvisited pad")
    ;; Tick 4 (f=30960, army unit arrives within <=14t of wp2): MUST immediately advance without waiting 20s!
    (define arrived-army
      (cons (mk-unit 'marine (car wp2) (cdr wp2) #:id (hash-ref (car army-ws) 'id))
            (cdr army-ws)))
    (step-squad-registry! reg-ws
                          (build-frame-perception 30960 (append scvs-58 arrived-army) t-ths-ws '() '()
                                                  #:supply-used 199 #:supply-cap 200 #:race 'Terran)
                          owm-ws intent-ws)
    (define wp3 (cons (squad-record-objective-x msq-ws) (squad-record-objective-y msq-ws)))
    (check-true (> (dist2d (car wp2) (cdr wp2) (car wp3) (cdr wp3)) 8.0)
                "W49-OPEN-3: Squad arrival within <=14t immediately advances sweep waypoint")
    ;; Advance through remaining pads -> verify sweep reaches 4 playable map corners!
    (define visited-pts (list wp1 wp2 wp3))
    (for ([k (in-range 6)])
      (define fk (+ 31420 (* k 460)))
      (step-squad-registry! reg-ws
                            (build-frame-perception fk (append scvs-58 army-ws) t-ths-ws '() '()
                                                    #:supply-used 199 #:supply-cap 200 #:race 'Terran)
                            owm-ws intent-ws)
      (set! visited-pts (cons (cons (squad-record-objective-x msq-ws) (squad-record-objective-y msq-ws)) visited-pts)))
    (check-true (ormap (lambda (pt) (and (<= (dist2d (car pt) (cdr pt) 34.0 74.0) 8.0))) visited-pts)
                "W49-OPEN-3: Sweep deterministically visits hidden outer base pad (34, 74)")
    (check-true (ormap (lambda (pt) (or (< (car pt) 35.0) (> (car pt) 150.0))) visited-pts)
                "W49-OPEN-3: Sweep cycles onward into map corner / fog-sector waypoints"))

  (test-case "W49-OPEN-5: Midgame 5:30-11:30 batched runby prong onto enemy 3rd/4th & offensive rally muster guard for Zerg iso2"
    ;; 1a. Midgame (frame=10000 in 7392..15456) >=34-sup Zerg army with >=8 Lings + unbreached home detaches ONE batched runby prong!
    (define reg-rb (make-squad-registry))
    (define z-ths-rb (list (mk-bldg 'hatchery 32.0 32.0 #:hp 1500.0 #:sh 0.0)
                           (mk-bldg 'hatchery 54.0 32.0 #:hp 1500.0 #:sh 0.0)
                           (mk-bldg 'hatchery 32.0 60.0 #:hp 1500.0 #:sh 0.0)))
    (define drones-54 (mk-many 'drone 54 34.0 34.0 2.5))
    (define roaches-16 (mk-many 'roach 16 62.0 36.0 2.0)) ; 32.0 sup core
    (define lings-16-rb (mk-many 'zergling 16 64.0 38.0 1.8)) ; 8.0 sup fast mobile runby pool -> total 40.0 >= 34.0!
    (for ([u (in-list (append roaches-16 lings-16-rb))])
      (hash-set! (squad-registry-tag-owner reg-rb) (hash-ref u 'id) 'main-army))
    (define owm-rb (make-opponent-world-model 'Terran))
    (set-opponent-world-model-pads!
     owm-rb
     (list (pad-belief-entry 'enemy-main 150.0 150.0 'confirmed-base #f -9999 8000)
           (pad-belief-entry 'enemy-natural 126.0 150.0 'confirmed-base #f -9999 8000)
           (pad-belief-entry 'enemy-third 150.0 100.0 'confirmed-base #f -9999 8000))) ; exposed enemy 3rd @(150, 100)!
    (set-opponent-world-model-pads-initialized?! owm-rb #t)
    (set-opponent-world-model-last-summary! owm-rb (mk-owm-summary 10000 'Terran 36.0 2500.0 (hasheq 'command-center 3) 2))
    (define intent-rb
      (make-default-macro-tactical-intent
       #:posture 'macro-expand
       #:harass-enabled? #t
       #:primary-objective-xy '(150.0 . 150.0)
       #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0) (32.0 . 60.0))))
    (define enemy-nat-def (append (mk-many 'marine 10 126.0 150.0 1.8)
                                  (mk-many 'marauder 4 125.0 149.0 1.5))) ; enemy main army guarding Natural @(126, 150)
    (define-values (svs-rb _nd-rb _hb-rb)
      (step-squad-registry! reg-rb
                            (build-frame-perception 10000 (append drones-54 roaches-16 lings-16-rb) z-ths-rb enemy-nat-def '()
                                                    #:supply-used 94 #:supply-cap 120 #:race 'Zerg)
                            owm-rb intent-rb))
    (define hp-rb (findf (lambda (sv) (eq? (squad-view-id sv) 'harass-prong-a)) svs-rb))
    (check-not-false hp-rb "W49-OPEN-5: Midgame >=34-sup Zerg army detaches batched 'harass-prong-a runby prong")
    (check-true (>= (length (squad-view-unit-tags hp-rb)) 8)
                "W49-OPEN-5: Detached Zergling runby prong has >=8 units (>=4 FP-8 compliant)")
    (check-true (and (>= (squad-view-supply hp-rb) 4.0) (<= (squad-view-supply hp-rb) 8.0))
                "W49-OPEN-5: Detached runby prong stays bounded within 4..8 supply")
    (define main-rb (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-rb))
    (check-true (>= (squad-view-supply main-rb) 24.0)
                "W49-OPEN-5: Main army retains >=24 supply core after detaching runby prong")
    (define hsq-rb (hash-ref (squad-registry-squads reg-rb) 'harass-prong-a))
    (check-true (< (dist2d (squad-record-objective-x hsq-rb) (squad-record-objective-y hsq-rb) 150.0 100.0) 10.0)
                "W49-OPEN-5: Runby prong targets enemy's exposed 3rd expansion @(150, 100) away from enemy army")
    ;; Verify runby prong retreats cleanly when encountering heavily outnumbering defenders (<0.50x local parity)!
    (define hp-tags-rb (squad-view-unit-tags hp-rb))
    (define moved-runby-lings
      (for/list ([t (in-list hp-tags-rb)] [i (in-naturals)])
        (mk-unit 'zergling (+ 144.0 (* 0.3 i)) 100.0 #:id t)))
    (define heavy-3rd-def (append (mk-many 'hellbat 6 149.0 100.0 1.5)
                                  (mk-many 'marine 10 150.0 101.0 1.8)))
    (define-values (svs-rb-ret _nd-rbr _hb-rbr)
      (step-squad-registry! reg-rb
                            (build-frame-perception 10100 (append drones-54 roaches-16 moved-runby-lings) z-ths-rb
                                                    (append enemy-nat-def heavy-3rd-def) '()
                                                    #:supply-used 94 #:supply-cap 120 #:race 'Zerg)
                            owm-rb intent-rb))
    (define hp-rb-ret (findf (lambda (sv) (eq? (squad-view-id sv) 'harass-prong-a)) svs-rb-ret))
    (check-not-false hp-rb-ret)
    (check-equal? (squad-view-state hp-rb-ret) 'retreat
                  "W49-OPEN-5: Runby prong retreats cleanly when heavily outnumbered (<0.50x local parity)")

    ;; 1b. Offensive Rally Muster Guard: when main-army is forward (>26t from stage-anchor), <6.0-sup fresh spawns
    ;; MUST hold in 'reinforce-staging ('regroup) instead of trickling solo across map!
    (define reg-om (make-squad-registry))
    (define fwd-main-z (mk-many 'roach 12 120.0 120.0 2.0)) ; 24 sup forward (>26t from home ~(54, 32))
    (for ([u (in-list fwd-main-z)]) (hash-set! (squad-registry-tag-owner reg-om) (hash-ref u 'id) 'main-army))
    (define msq-om (hash-ref (squad-registry-squads reg-om) 'main-army))
    (set-squad-record-state! msq-om 'commit)
    (set-squad-record-state-entered-frame! msq-om 10500)
    (define fresh-4-sup (append (mk-many 'zergling 4 50.0 34.0 1.2)
                                (mk-many 'hydralisk 1 51.0 34.0 1.0))) ; 4.0 sup < 6.0 CONVOY-MIN-SUPPLY!
    (define intent-om
      (make-default-macro-tactical-intent
       #:posture 'macro-expand
       #:harass-enabled? #f
       #:primary-objective-xy '(150.0 . 150.0)
       #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
    (define-values (svs-om _nd-om _hb-om)
      (step-squad-registry! reg-om
                            (build-frame-perception 10600 (append drones-54 fwd-main-z fresh-4-sup) z-ths-rb '() '()
                                                    #:supply-used 82 #:supply-cap 110 #:race 'Zerg)
                            #f intent-om))
    (define reinf-om (findf (lambda (sv) (eq? (squad-view-id sv) 'reinforce-staging)) svs-om))
    (check-not-false reinf-om "W49-OPEN-5: <6.0-sup fresh spawns stay in 'reinforce-staging when main-army is >26t forward")
    (check-equal? (squad-view-state reinf-om) 'regroup
                  "W49-OPEN-5: Offensive rally muster guard holds <6.0-sup spawns in 'regroup at stage-anchor (no solo cross-map trickle)")
    ;; Once cohesive >=6.0-sup convoy forms (add 2 more Hydras -> 8.0 sup >= 6.0), muster guard releases!
    (define fresh-8-sup (append fresh-4-sup (mk-many 'hydralisk 2 50.5 34.5 1.0)))
    (step-squad-registry! reg-om
                          (build-frame-perception 10680 (append drones-54 fwd-main-z fresh-8-sup) z-ths-rb '() '()
                                                  #:supply-used 86 #:supply-cap 110 #:race 'Zerg)
                          #f intent-om)
    (check-false (hash-ref (squad-registry-visited-sweep-pads reg-om) 'offensive-rally-muster-hold? #t)
                 "W49-OPEN-5: Offensive rally muster hold releases cleanly once cohesive >=6.0-sup convoy forms"))

  ;; ---------------------------------------------------------------------------
  ;; 21. Wave 50 Lane 4: TvT Tank-Backed Hold (#5186369), 6s Early-Wipe
  ;;     Hard-Disengage (#5187141), & Zerg Anti-Deathball Hold (#5186971)
  ;; ---------------------------------------------------------------------------
  (test-case "W50-P1-4 (#5186369): TvT Tank-backed army holds 'stage at 14.5t pre-siege line instead of snapping into 'retreat churn"
    (define reg-tvt (make-squad-registry))
    (define t-ths (list (mk-bldg 'orbital-command 32.0 32.0 #:hp 1500.0 #:sh 0.0)
                        (mk-bldg 'orbital-command 54.0 32.0 #:hp 1500.0 #:sh 0.0)))
    (define scvs-44 (mk-many 'scv 44 34.0 34.0 2.5))
    ;; Tank-backed Terran army (4 Siege Tanks + 12 Marines + 4 Marauders) at 13.0t from 7 enemy Sieged Tanks
    (define my-tvt-army
      (append (mk-many 'siege-tank-sieged 4 105.0 100.0 1.2)
              (mk-many 'marine 12 105.5 100.0 1.8)
              (mk-many 'marauder 4 105.5 100.5 1.5)))
    (for ([u (in-list my-tvt-army)]) (hash-set! (squad-registry-tag-owner reg-tvt) (hash-ref u 'id) 'main-army))
    (define msq-tvt (hash-ref (squad-registry-squads reg-tvt) 'main-army))
    (set-squad-record-state! msq-tvt 'commit)
    (set-squad-record-state-entered-frame! msq-tvt 15000)
    (define enemy-tvt-line
      (append (mk-many 'siege-tank-sieged 7 118.0 100.0 2.5)
              (mk-many 'marauder 10 116.5 100.0 2.0)
              (mk-many 'marine 12 116.0 100.5 2.0)))
    (define e-cc-tvt (list (mk-bldg 'command-center 122.0 100.0 #:hp 1500.0 #:sh 0.0)))
    (define intent-tvt
      (make-default-macro-tactical-intent
       #:posture 'counter-timing
       #:timing-attack-ready? #t
       #:harass-enabled? #f
       #:primary-objective-xy '(122.0 . 100.0)
       #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
    (define fp-tvt
      (build-frame-perception 15050 (append scvs-44 my-tvt-army) t-ths enemy-tvt-line e-cc-tvt
                              #:minerals 400 #:vespene 200 #:supply-used 76 #:supply-cap 110 #:race 'Terran))
    (define-values (svs-tvt _nd-tvt _hb-tvt) (step-squad-registry! reg-tvt fp-tvt #f intent-tvt))
    (define main-tvt (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-tvt))
    (check-not-false main-tvt)
    (check-equal? (squad-view-state main-tvt) 'stage
                  "W50-P1-4 (#5186369): Tank-backed TvT army holds 'stage at pre-siege line instead of snapping into 'retreat unsiege churn")
    (check-true (>= (sim-verdict-standoff-radius (squad-view-verdict main-tvt)) 14.5)
                "W50-P1-4: Tank-backed TvT line stages at >=14.5t pre-siege standoff"))

  (test-case "W50-P1-5A (#5187141): Committed squad losing >=30% value in 6s at <0.50x exchange triggers 'retreat hard-disengage unless core Main TH <=10t breached"
    ;; 1a. Equal-army mid-map fight (~3200 vs ~3325): losing >=30% value in 3.6s (80f <= 134f) at <0.50x kills triggers 'retreat!
    (define reg-wp (make-squad-registry))
    (define p-ths-wp (list (mk-bldg 'nexus 32.0 32.0 #:hp 1000.0 #:sh 1000.0)
                           (mk-bldg 'nexus 54.0 32.0 #:hp 1000.0 #:sh 1000.0)))
    (define probes-44 (mk-many 'probe 44 34.0 34.0 2.5))
    (define stks-12 (mk-many 'stalker 12 95.0 95.0 1.8))  ; 12 * 175 = 2100
    (define imms-3  (mk-many 'immortal 3 94.5 95.0 1.2))  ; 3 * 375 = 1125 -> total 3225
    (define my-p-start (append stks-12 imms-3))
    (for ([u (in-list my-p-start)]) (hash-set! (squad-registry-tag-owner reg-wp) (hash-ref u 'id) 'main-army))
    (define msq-wp (hash-ref (squad-registry-squads reg-wp) 'main-army))
    (set-squad-record-state! msq-wp 'commit)
    (set-squad-record-state-entered-frame! msq-wp 10000)
    (define e-p-start
      (append (mk-many 'stalker 11 102.0 95.0 1.8)   ; 1925
              (mk-many 'immortal 3 102.5 95.0 1.2)   ; 1125
              (mk-many 'zealot 3 101.0 95.0 1.2)))   ; 300 -> total 3350
    (define intent-wp
      (make-default-macro-tactical-intent
       #:posture 'counter-timing
       #:timing-attack-ready? #t
       #:harass-enabled? #f
       #:primary-objective-xy '(102.0 . 95.0)
       #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
    (step-squad-registry! reg-wp
                          (build-frame-perception 10000 (append probes-44 my-p-start) p-ths-wp e-p-start '()
                                                  #:supply-used 80 #:supply-cap 110 #:race 'Protoss)
                          #f intent-wp)
    ;; At f=10080 (+80f = 3.6s <= 134f): lose 5 Stalkers + 1 Immortal (1250 / 3225 = 38.8% >= 30%) while killing only 1 Zealot (100 / 1250 = 0.08x < 0.50x)!
    (define my-p-after (append (drop stks-12 5) (drop imms-3 1)))
    (define e-p-after (take e-p-start (- (length e-p-start) 1)))
    (define-values (svs-wp _nd-wp _hb-wp)
      (step-squad-registry! reg-wp
                            (build-frame-perception 10080 (append probes-44 my-p-after) p-ths-wp e-p-after '()
                                                    #:supply-used 66 #:supply-cap 110 #:race 'Protoss)
                            #f intent-wp))
    (define main-wp (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-wp))
    (check-not-false main-wp)
    (check-equal? (squad-view-state main-wp) 'retreat
                  "W50-P1-5A (#5187141): >=30% value lost in 6s at <0.50x exchange immediately triggers 'retreat hard-disengage")
    (check-true (> (hash-ref (squad-registry-visited-sweep-pads reg-wp) '(early-wipe-disengage-until . main-army) -9999) 10150)
                "W50-P1-5A: Hard-disengage latches >=4-5s (112f) retreat hysteresis")
    ;; At f=10140 (+60f < 112f): stays cleanly in 'retreat hysteresis!
    (define-values (svs-wp-hyst _nd-wph _hb-wph)
      (step-squad-registry! reg-wp
                            (build-frame-perception 10140 (append probes-44 my-p-after) p-ths-wp e-p-after '()
                                                    #:supply-used 66 #:supply-cap 110 #:race 'Protoss)
                            #f intent-wp))
    (define main-wp-hyst (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-wp-hyst))
    (check-equal? (squad-view-state main-wp-hyst) 'retreat
                  "W50-P1-5A: Squad holds 'retreat during 5.0s hard-disengage hysteresis")

    ;; 1b. Critically breached core Main TH (enemy <=10t from Main @(32, 32)): must STILL fight ('commit), NOT disengage!
    (define reg-br (make-squad-registry))
    (define br-stks (mk-many 'stalker 12 36.0 34.0 1.5))
    (define br-imms (mk-many 'immortal 3 35.5 34.0 1.2))
    (define br-start (append br-stks br-imms))
    (for ([u (in-list br-start)]) (hash-set! (squad-registry-tag-owner reg-br) (hash-ref u 'id) 'main-army))
    (define msq-br (hash-ref (squad-registry-squads reg-br) 'main-army))
    (set-squad-record-state! msq-br 'commit)
    (set-squad-record-state-entered-frame! msq-br 10000)
    (define e-br (append (mk-many 'stalker 11 38.0 34.0 1.5)
                         (mk-many 'immortal 3 38.5 34.0 1.2))) ; 6.3t <= 10.0t from Main Nexus @(32, 32)!
    (step-squad-registry! reg-br
                          (build-frame-perception 10000 (append probes-44 br-start) p-ths-wp e-br '()
                                                  #:supply-used 80 #:supply-cap 110 #:race 'Protoss)
                          #f intent-wp)
    (define br-after (append (drop br-stks 5) (drop br-imms 1)))
    (define-values (svs-br _nd-br _hb-br)
      (step-squad-registry! reg-br
                            (build-frame-perception 10080 (append probes-44 br-after) p-ths-wp e-br '()
                                                    #:supply-used 66 #:supply-cap 110 #:race 'Protoss)
                            #f intent-wp))
    (define main-br
      (or (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-br)
          (findf (lambda (sv) (eq? (squad-view-id sv) 'home-defense)) svs-br)))
    (check-not-false main-br)
    (check-equal? (squad-view-state main-br) 'commit
                  "W50-P1-5A: Critically breached Main TH (<=10t) forbids early-wipe disengage and keeps army fighting")
    (check-false (hash-has-key? (squad-registry-visited-sweep-pads reg-br) '(early-wipe-disengage-until . main-army))
                 "W50-P1-5A: Critically breached Main TH (<=10t) must NOT latch early-wipe-disengage-until"))

  (test-case "W50-P1-5B (#5186971): Fragmented or <0.75x Zerg army holds 'stage >=15t outside Protoss deathball instead of streaming piecemeal"
    (define reg-db (make-squad-registry))
    (define z-ths-db (list (mk-bldg 'hatchery 32.0 32.0 #:hp 1500.0 #:sh 0.0)
                           (mk-bldg 'hatchery 54.0 32.0 #:hp 1500.0 #:sh 0.0)))
    (define drones-54 (mk-many 'drone 54 34.0 34.0 2.5))
    ;; Protoss Stalker/Immortal/Colossus deathball (~6750 val) at (120, 100)
    (define p-deathball
      (append (mk-many 'colossus 3 121.0 100.0 1.5)   ; 1500
              (mk-many 'immortal 6 120.0 100.0 1.8)   ; 2250
              (mk-many 'stalker 16 119.0 100.0 2.2)   ; 2800
              (mk-many 'archon 2 118.5 100.0 1.2)))   ; 700 -> total ~7250
    (define p-nex-db (list (mk-bldg 'nexus 125.0 100.0 #:hp 1000.0 #:sh 1000.0)))
    (define intent-db
      (make-default-macro-tactical-intent
       #:posture 'macro-expand
       #:timing-attack-ready? #t
       #:harass-enabled? #f
       #:primary-objective-xy '(125.0 . 100.0)
       #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
    ;; 1a. Sub-0.75x fragmented Zerg stream (~2600 val spread 34t across map: cohesion <0.55 & parity ~0.36x < 0.75x) -> holds 'stage >=15t!
    (define z-stream
      (append (mk-many 'roach 8 102.0 100.0 1.5)
              (mk-many 'hydralisk 8 82.0 100.0 1.5)
              (mk-many 'zergling 16 68.0 100.0 1.5)))
    (for ([u (in-list z-stream)]) (hash-set! (squad-registry-tag-owner reg-db) (hash-ref u 'id) 'main-army))
    (define msq-db (hash-ref (squad-registry-squads reg-db) 'main-army))
    (set-squad-record-state! msq-db 'commit)
    (set-squad-record-state-entered-frame! msq-db 14000)
    (define-values (svs-db _nd-db _hb-db)
      (step-squad-registry! reg-db
                            (build-frame-perception 14050 (append drones-54 z-stream) z-ths-db p-deathball p-nex-db
                                                    #:supply-used 94 #:supply-cap 130 #:race 'Zerg)
                            #f intent-db))
    (define main-db (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-db))
    (check-not-false main-db)
    (check-true (and (memq (squad-view-state main-db) '(stage retreat)) #t)
                "W50-P1-5B (#5186971): Fragmented <0.75x Zerg cohort does NOT stay in 'commit streaming into Protoss deathball")
    (check-true (>= (sim-verdict-standoff-radius (squad-view-verdict main-db)) 15.0)
                "W50-P1-5B: Anti-deathball hold enforces >=15.0t safe staging standoff")

    ;; 1b. Even with >=1.0x value, a severely fragmented Zerg stream (<55% within 10t of centroid) holds 'stage to group concave!
    (define reg-frag (make-squad-registry))
    (define z-big-frag
      (append (mk-many 'roach 16 104.0 100.0 1.5)
              (mk-many 'hydralisk 16 80.0 100.0 1.5)
              (mk-many 'ravager 12 62.0 100.0 1.5))) ; ~7200 val, but 3 dispersed clusters >10t from centroid!
    (for ([u (in-list z-big-frag)]) (hash-set! (squad-registry-tag-owner reg-frag) (hash-ref u 'id) 'main-army))
    (define msq-frag (hash-ref (squad-registry-squads reg-frag) 'main-army))
    (set-squad-record-state! msq-frag 'commit)
    (set-squad-record-state-entered-frame! msq-frag 14100)
    (define-values (svs-frag _nd-fr _hb-fr)
      (step-squad-registry! reg-frag
                            (build-frame-perception 14150 (append drones-54 z-big-frag) z-ths-db p-deathball p-nex-db
                                                    #:supply-used 154 #:supply-cap 200 #:race 'Zerg)
                            #f intent-db))
    (define main-frag (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-frag))
    (check-not-false main-frag)
    (check-equal? (squad-view-state main-frag) 'stage
                  "W50-P1-5B: Fragmented (<0.55 cohesion within 10t) Zerg army holds 'stage to form concave before engaging deathball"))

  ;; ---------------------------------------------------------------------------
  ;; 22. Wave 51 Lane 4: Generalized Anti-PF (#5186464/#5186744), >=3 Sieged
  ;;     Tank Wall Guard (#5185904), & Terran Bio-Tank Push Sync (#5185645/#5186376)
  ;; ---------------------------------------------------------------------------
  (test-case "W51-P0-2 (#5186464/#5186744/#5185904): Mixed Roach/Ling/Bane cohort holds/redirects vs SCV-repaired PF and >=3 Sieged Tanks"
    ;; 1a. Mixed Zerg cohort (8 Roaches + 16 Zerglings + 4 Banelings -> only 38% melee-light, NOT >=70%, and 0% >=9t siege-breakers!)
    ;; facing an SCV-repaired Planetary Fortress holds >=10.5t standoff instead of feeding into PF splash!
    (define reg-mpf (make-squad-registry))
    (define z-ths-mpf (list (mk-bldg 'hatchery 32.0 32.0 #:hp 1500.0 #:sh 0.0)
                            (mk-bldg 'hatchery 54.0 32.0 #:hp 1500.0 #:sh 0.0)))
    (define drones-48 (mk-many 'drone 48 34.0 34.0 2.5))
    (define mixed-zerg-pf
      (append (mk-many 'roach 8 106.0 100.0 1.8)
              (mk-many 'zergling 16 105.5 100.0 1.8)
              (mk-many 'baneling 4 105.0 100.0 1.5))) ; 26 sup ground, <70% melee-light, 0% >=9t siege-breakers
    (for ([u (in-list mixed-zerg-pf)]) (hash-set! (squad-registry-tag-owner reg-mpf) (hash-ref u 'id) 'main-army))
    (define msq-mpf (hash-ref (squad-registry-squads reg-mpf) 'main-army))
    (set-squad-record-state! msq-mpf 'commit)
    (set-squad-record-state-entered-frame! msq-mpf 15000)
    (define pf-repaired (list (mk-bldg 'planetary-fortress 120.0 100.0 #:hp 1400.0 #:sh 0.0)))
    (define pf-scv-bio
      (append (mk-many 'scv 6 121.0 100.0 1.5)
              (mk-many 'marine 12 119.0 100.0 1.8)
              (mk-many 'marauder 4 119.5 100.5 1.5)))
    (define intent-mpf
      (make-default-macro-tactical-intent
       #:posture 'counter-timing
       #:timing-attack-ready? #t
       #:harass-enabled? #f
       #:primary-objective-xy '(120.0 . 100.0)
       #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
    (define fp-mpf
      (build-frame-perception 15050 (append drones-48 mixed-zerg-pf) z-ths-mpf pf-scv-bio pf-repaired
                              #:minerals 400 #:vespene 200 #:supply-used 74 #:supply-cap 110 #:race 'Zerg))
    (define-values (svs-mpf _nd-mpf _hb-mpf) (step-squad-registry! reg-mpf fp-mpf #f intent-mpf))
    (define main-mpf (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-mpf))
    (check-not-false main-mpf)
    (check-true (and (memq (squad-view-state main-mpf) '(stage retreat)) #t)
                "W51-P0-2 (#5186464/#5186744): Mixed Roach/Ling/Bane cohort holds/backs off from SCV-repaired PF instead of suicide-committing")
    (check-true (>= (sim-verdict-standoff-radius (squad-view-verdict main-mpf)) 10.5)
                "W51-P0-2: Generalized Anti-PF guard enforces >=10.5t standoff outside PF 7t splash range")

    ;; 1b. With an unprotected outer Terran OC @(120, 48) available, mixed Zerg cohort redirects cleanly!
    (define pf-plus-outer-mpf
      (cons (mk-bldg 'orbital-command 120.0 48.0 #:hp 1500.0 #:sh 0.0) pf-repaired))
    (define fp-mpf2
      (build-frame-perception 15100 (append drones-48 mixed-zerg-pf) z-ths-mpf pf-scv-bio pf-plus-outer-mpf
                              #:minerals 400 #:vespene 200 #:supply-used 74 #:supply-cap 110 #:race 'Zerg))
    (define-values (svs-mpf2 _nd-mpf2 _hb-mpf2) (step-squad-registry! reg-mpf fp-mpf2 #f intent-mpf))
    (define main-mpf2 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-mpf2))
    (check-equal? (squad-view-state main-mpf2) 'commit
                  "W51-P0-2: Mixed Zerg cohort redirects to unprotected outer OC instead of feeding into SCV-repaired PF")
    (check-true (< (abs (- (squad-record-objective-y msq-mpf) 48.0)) 5.0)
                "W51-P0-2: Redirected mixed Zerg cohort targets unprotected outer OC @(120, 48)")

    ;; 2a. Non-Tank Zerg ground cohort (10 Banelings + 16 Zerglings + 6 Roaches) facing 3 Sieged Tanks within 16t (#5185904)
    ;; holds >=15.5t standoff instead of frontal-feeding (extended from >=5 down to >=3 Sieged Tanks)!
    (define reg-tk3 (make-squad-registry))
    (define z-bane-tk3
      (append (mk-many 'baneling 10 103.0 100.0 1.8)
              (mk-many 'zergling 16 102.5 100.0 1.8)
              (mk-many 'roach 6 102.0 100.0 1.5)))
    (for ([u (in-list z-bane-tk3)]) (hash-set! (squad-registry-tag-owner reg-tk3) (hash-ref u 'id) 'main-army))
    (define msq-tk3 (hash-ref (squad-registry-squads reg-tk3) 'main-army))
    (set-squad-record-state! msq-tk3 'commit)
    (set-squad-record-state-entered-frame! msq-tk3 16000)
    (define tanks-3-wall
      (append (mk-many 'siege-tank-sieged 3 118.0 100.0 2.0)
              (mk-many 'marine 12 116.5 100.0 2.0)
              (mk-many 'marauder 4 116.5 100.5 1.5)))
    (define e-cc-tk3 (list (mk-bldg 'command-center 122.0 100.0 #:hp 1500.0 #:sh 0.0)))
    (define intent-tk3
      (make-default-macro-tactical-intent
       #:posture 'counter-timing
       #:timing-attack-ready? #t
       #:harass-enabled? #f
       #:primary-objective-xy '(122.0 . 100.0)
       #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
    (define fp-tk3
      (build-frame-perception 16050 (append drones-48 z-bane-tk3) z-ths-mpf tanks-3-wall e-cc-tk3
                              #:minerals 400 #:vespene 200 #:supply-used 73 #:supply-cap 110 #:race 'Zerg))
    (define-values (svs-tk3 _nd-tk3 _hb-tk3) (step-squad-registry! reg-tk3 fp-tk3 #f intent-tk3))
    (define main-tk3 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-tk3))
    (check-not-false main-tk3)
    (check-true (and (memq (squad-view-state main-tk3) '(stage retreat)) #t)
                "W51-P0-2 (#5185904): Non-Tank Zerg Baneling/Roach cohort does NOT feed into >=3 Sieged Tanks")
    (check-true (>= (sim-verdict-standoff-radius (squad-view-verdict main-tk3)) 15.5)
                "W51-P0-2: >=3 Sieged Tank wall guard enforces >=15.5t standoff outside Tank fire"))

  (test-case "W51-P1-5 (#5185645/#5186376): Terran Bio+6 Tank 'main-army caps commit objective <=10.5t of friendly Tank centroid"
    (define reg-bt (make-squad-registry))
    (define t-ths-bt (list (mk-bldg 'orbital-command 32.0 32.0 #:hp 1500.0 #:sh 0.0)
                           (mk-bldg 'orbital-command 54.0 32.0 #:hp 1500.0 #:sh 0.0)))
    (define scvs-52 (mk-many 'scv 52 34.0 34.0 2.5))
    ;; 6 Siege Tanks @(80, 80) + 12 Marines + 8 Marauders stretched 15t ahead @(95, 80) facing Protoss @(108, 80)!
    (define t-bio-tank
      (append (mk-many 'siege-tank 6 80.0 80.0 1.2)
              (mk-many 'marine 12 95.0 80.0 1.5)
              (mk-many 'marauder 8 95.5 80.5 1.5)))
    (for ([u (in-list t-bio-tank)]) (hash-set! (squad-registry-tag-owner reg-bt) (hash-ref u 'id) 'main-army))
    (define msq-bt (hash-ref (squad-registry-squads reg-bt) 'main-army))
    (set-squad-record-state! msq-bt 'commit)
    (set-squad-record-state-entered-frame! msq-bt 17000)
    (define p-army-bt
      (append (mk-many 'stalker 8 108.0 80.0 1.5)
              (mk-many 'immortal 2 108.5 80.5 1.2)))
    (define intent-bt
      (make-default-macro-tactical-intent
       #:posture 'counter-timing
       #:timing-attack-ready? #t
       #:harass-enabled? #f
       #:primary-objective-xy '(108.0 . 80.0)
       #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
    (define fp-bt
      (build-frame-perception 17050 (append scvs-52 t-bio-tank) t-ths-bt p-army-bt '()
                              #:minerals 400 #:vespene 200 #:supply-used 98 #:supply-cap 130 #:race 'Terran))
    (define-values (svs-bt _nd-bt _hb-bt) (step-squad-registry! reg-bt fp-bt #f intent-bt))
    (define main-bt (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-bt))
    (check-not-false main-bt)
    (check-equal? (squad-view-state main-bt) 'commit
                  "W51-P1-5: Dominant 1.5x+ Bio+6 Tank army stays in 'commit while synchronizing advance")
    (check-true (<= (abs (- (squad-record-objective-x msq-bt) 80.0)) 10.5)
                "W51-P1-5 (#5185645/#5186376): Commit objective is tethered <=10.5t of friendly 6-Tank centroid @(80, 80)"))

  ;; --------------------------------------------------------------------------
  ;; Wave 52 Lane 4 (W52-P0-3): Close 'defend-rush/'home-defense Wipe Disengage
  ;; Bypass & Fix #5186444 Dominant-Army OWN_TERR_RETREAT / ENDGAME_STALL
  ;; --------------------------------------------------------------------------
  (test-case "W52-P0-3 (1): 'defend-rush 'home-defense losing >=30% in 6s at outer 3rd triggers 5s hard-disengage behind Main (while last-stand <=10t Main still fights)"
    (define reg-dr (make-squad-registry))
    (define t-ths-3 (list (mk-bldg 'orbital-command 32.0 32.0 #:hp 1500.0 #:sh 0.0)
                          (mk-bldg 'orbital-command 54.0 32.0 #:hp 1500.0 #:sh 0.0)
                          (mk-bldg 'orbital-command 78.0 32.0 #:hp 1500.0 #:sh 0.0)))
    (define scvs-50 (mk-many 'scv 50 34.0 34.0 2.5))
    (define hd-mars (mk-many 'marine 14 75.0 32.0 1.5))
    (define hd-mrds (mk-many 'marauder 8 75.5 33.0 1.5))
    (define hd-start (append hd-mars hd-mrds))
    (for ([u (in-list hd-start)]) (hash-set! (squad-registry-tag-owner reg-dr) (hash-ref u 'id) 'home-defense))
    (define hsq-dr (hash-ref (squad-registry-squads reg-dr) 'home-defense))
    (set-squad-record-state! hsq-dr 'commit)
    (set-squad-record-state-entered-frame! hsq-dr 12000)
    (define e-outer (mk-many 'stalker 8 80.0 32.0 1.8)) ; attacking 3rd @(78, 32), 48t from Main @(32, 32) (favorable parity -> fights on tick 1)
    (define intent-dr
      (make-default-macro-tactical-intent
       #:posture 'defend-rush
       #:harass-enabled? #f
       #:primary-objective-xy '(150.0 . 150.0)
       #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0) (78.0 . 32.0))))
    (define-values (svs-dr0 _nd-dr0 _hb-dr0)
      (step-squad-registry! reg-dr
                            (build-frame-perception 12000 (append scvs-50 hd-start) t-ths-3 e-outer '()
                                                    #:supply-used 74 #:supply-cap 110 #:race 'Terran)
                            #f intent-dr))
    (define hd-sv0 (findf (lambda (sv) (eq? (squad-view-id sv) 'home-defense)) svs-dr0))
    (check-not-false hd-sv0)
    (check-equal? (squad-view-state hd-sv0) 'commit
                  "W52-P0-3: 'defend-rush 'home-defense initially commits at ~equal parity on outer 3rd")
    ;; Lose 6 Marines + 3 Marauders (~675/1350 = 50% >= 30%) in 80f (3.6s <= 6s) with 0 enemy kills (<0.50x)!
    (define hd-after (append (drop hd-mars 6) (drop hd-mrds 3)))
    (define-values (svs-dr _nd-dr _hb-dr)
      (step-squad-registry! reg-dr
                            (build-frame-perception 12080 (append scvs-50 hd-after) t-ths-3 e-outer '()
                                                    #:supply-used 62 #:supply-cap 110 #:race 'Terran)
                            #f intent-dr))
    (define hd-sv (findf (lambda (sv) (eq? (squad-view-id sv) 'home-defense)) svs-dr))
    (check-not-false hd-sv)
    (check-equal? (squad-view-state hd-sv) 'retreat
                  "W52-P0-3 (#5186383/#5186386): 'defend-rush 'home-defense losing >=30% in 6s at outer 3rd must hard-disengage ('retreat)")
    (check-true (> (hash-ref (squad-registry-visited-sweep-pads reg-dr) '(early-wipe-disengage-until . home-defense) -9999) 12150)
                "W52-P0-3: 'home-defense hard-disengage latches 5.0s (112f) retreat hysteresis")
    (check-true (< (squad-record-anchor-x hsq-dr) 55.0)
                "W52-P0-3: 'home-defense pullback targets safe rear muster behind intact inner Main/Nat, not doomed 3rd @(78, 32)")

    ;; Last-stand negative guard: final grounded Main TH breached at 9.0t (<=10.0t) MUST still fight ('commit)!
    (define reg-ls (make-squad-registry))
    (define t-th-1 (list (mk-bldg 'orbital-command 32.0 32.0 #:hp 1500.0 #:sh 0.0))) ; final grounded TH!
    (define ls-mars (mk-many 'marine 12 36.0 32.0 1.2))
    (define ls-mrds (mk-many 'marauder 6 36.5 33.0 1.2))
    (define ls-start (append ls-mars ls-mrds))
    (for ([u (in-list ls-start)]) (hash-set! (squad-registry-tag-owner reg-ls) (hash-ref u 'id) 'home-defense))
    (define hsq-ls (hash-ref (squad-registry-squads reg-ls) 'home-defense))
    (set-squad-record-state! hsq-ls 'commit)
    (set-squad-record-state-entered-frame! hsq-ls 12000)
    (define e-main9 (append (mk-many 'stalker 12 41.0 32.0 1.5) (mk-many 'immortal 3 41.5 32.5 1.2))) ; 9.0t <= 10.0t from final Main TH!
    (define intent-ls
      (make-default-macro-tactical-intent
       #:posture 'defend-rush #:harass-enabled? #f
       #:primary-objective-xy '(150.0 . 150.0) #:defend-bases-xy '((32.0 . 32.0))))
    (step-squad-registry! reg-ls
                          (build-frame-perception 12000 (append scvs-50 ls-start) t-th-1 e-main9 '()
                                                  #:supply-used 74 #:supply-cap 110 #:race 'Terran)
                          #f intent-ls)
    (define ls-after (append (drop ls-mars 6) (drop ls-mrds 3)))
    (define-values (svs-ls _nd-ls _hb-ls)
      (step-squad-registry! reg-ls
                            (build-frame-perception 12080 (append scvs-50 ls-after) t-th-1 e-main9 '()
                                                    #:supply-used 62 #:supply-cap 110 #:race 'Terran)
                            #f intent-ls))
    (define hd-ls (findf (lambda (sv) (eq? (squad-view-id sv) 'home-defense)) svs-ls))
    (check-not-false hd-ls)
    (check-equal? (squad-view-state hd-ls) 'commit
                  "W52-P0-3: Final grounded Main TH breached <=10.0t bypasses wipe disengage and keeps fighting")
    (check-false (hash-has-key? (squad-registry-visited-sweep-pads reg-ls) '(early-wipe-disengage-until . home-defense))
                 "W52-P0-3: Final grounded Main TH last-stand must NOT latch early-wipe-disengage-until"))

  (test-case "W52-P0-3 (3): Dominant >=2.5x high-supply army (#5186444) breaks 'reinforce-staging vs 'retreat deadlock and never latches OWN_TERR_RETREAT"
    (define reg-dom (make-squad-registry))
    (define t-ths-dom (list (mk-bldg 'orbital-command 32.0 32.0 #:hp 1500.0 #:sh 0.0)
                            (mk-bldg 'orbital-command 54.0 32.0 #:hp 1500.0 #:sh 0.0)
                            (mk-bldg 'orbital-command 78.0 32.0 #:hp 1500.0 #:sh 0.0)))
    (define scvs-64 (mk-many 'scv 64 34.0 34.0 2.5))
    ;; Tiny 6-sup main-army remnant stuck in 'retreat across map @(120, 120), while 80-sup army waits in 'reinforce-staging at home!
    (define rem-main (mk-many 'marauder 3 120.0 120.0 1.0)) ; 6 supply
    (define big-reinf (append (mk-many 'marine 32 42.0 36.0 3.0)
                              (mk-many 'marauder 16 44.0 36.0 3.0)
                              (mk-many 'siege-tank 6 43.0 38.0 2.0))) ; 82 supply waiting at home
    (for ([u (in-list rem-main)]) (hash-set! (squad-registry-tag-owner reg-dom) (hash-ref u 'id) 'main-army))
    (for ([u (in-list big-reinf)]) (hash-set! (squad-registry-tag-owner reg-dom) (hash-ref u 'id) 'reinforce-staging))
    (define msq-dom (hash-ref (squad-registry-squads reg-dom) 'main-army))
    (set-squad-record-state! msq-dom 'retreat)
    (set-squad-record-state-entered-frame! msq-dom 28688)
    (define owm-weak (mk-owm-summary 29000 'Terran 10.0 675.0 (hasheq 'command-center 2 'barracks 5) 2))
    (define e-small (list (mk-unit 'siege-tank-sieged 142.0 142.0) (mk-unit 'marine 143.0 142.0)))
    (define intent-dom
      (make-default-macro-tactical-intent
       #:posture 'counter-timing
       #:timing-attack-ready? #t
       #:harass-enabled? #f
       #:primary-objective-xy '(142.0 . 142.0)
       #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0) (78.0 . 32.0))))
    (define-values (svs-dom _nd-dom _hb-dom)
      (step-squad-registry! reg-dom
                            (build-frame-perception 29000 (append scvs-64 rem-main big-reinf) t-ths-dom e-small '()
                                                    #:minerals 4000 #:vespene 1500 #:supply-used 196 #:supply-cap 200 #:race 'Terran)
                            owm-weak intent-dom))
    (define main-dom (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-dom))
    (check-not-false main-dom)
    (check-true (> (length (squad-view-unit-tags main-dom)) 40)
                "W52-P0-3 (#5186444): Waiting 82-sup 'reinforce-staging merges into stalled 'retreat main-army instead of 10m home stall")
    (check-true (not (eq? (squad-view-state main-dom) 'retreat))
                "W52-P0-3 (#5186444): Dominant >=2.5x high-supply army immediately exits 'retreat instead of latching OWN_TERR_RETREAT"))

  ;; ---------------------------------------------------------------------------
  ;; 24. Wave 53 Lane 3 (W53-P0-3): Roach+Hydra+Queen Anti-Siege-Tank (#5186374)
  ;;     & Anti-PF (#5186449) True >=9t Siege-Breaker & >=1.45x Surround Guards
  ;; ---------------------------------------------------------------------------
  (test-case "W53-P0-3 (1): #5186374 Roach+Hydra+Queen army without >=9t siege-breakers holds >=15.5t or redirects vs >=4 Sieged Tanks; Viper/Ravager/BL or >=1.5x surround engages"
    ;; 1a. Roach+Hydra+Queen + Overseer/Corruptor (0 true >=9t siege-breakers; Overseer/Corruptor must NOT count as siege-breakers!)
    ;; facing 4 Sieged Tanks + Bio (even near an outer 4th Hatchery within 38t!) holds >=15.5t standoff instead of feeding!
    (define reg-rhq (make-squad-registry))
    (define z-ths-rhq (list (mk-bldg 'hatchery 32.0 32.0 #:hp 1500.0 #:sh 0.0)
                            (mk-bldg 'hatchery 54.0 32.0 #:hp 1500.0 #:sh 0.0)
                            (mk-bldg 'hatchery 86.0 96.0 #:hp 1500.0 #:sh 0.0))) ; outer 3rd within 38t of Tank line!
    (define drones-54 (mk-many 'drone 54 34.0 34.0 2.5))
    (define rhq-no-sb
      (append (mk-many 'roach 14 102.0 100.0 2.0)
              (mk-many 'hydralisk 8 101.0 100.0 2.0)
              (mk-many 'queen 4 100.5 100.0 1.5)
              (map (lambda (u) (hash-set u 'flying? #t)) (mk-many 'overseer 2 101.0 100.0 1.0))
              (map (lambda (u) (hash-set u 'flying? #t)) (mk-many 'corruptor 2 101.5 100.0 1.0))))
    (for ([u (in-list rhq-no-sb)])
      (unless (eq? (hash-ref u 'type) 'overseer)
        (hash-set! (squad-registry-tag-owner reg-rhq) (hash-ref u 'id) 'main-army)))
    (define msq-rhq (hash-ref (squad-registry-squads reg-rhq) 'main-army))
    (set-squad-record-state! msq-rhq 'commit)
    (set-squad-record-state-entered-frame! msq-rhq 18000)
    (define tanks-4-wall
      (append (mk-many 'siege-tank-sieged 4 118.0 100.0 2.0)
              (mk-many 'marine 14 116.5 100.0 2.0)
              (mk-many 'marauder 6 116.5 100.5 1.5)))
    (define e-cc-rhq (list (mk-bldg 'command-center 122.0 100.0 #:hp 1500.0 #:sh 0.0)))
    (define intent-rhq
      (make-default-macro-tactical-intent
       #:posture 'counter-timing
       #:timing-attack-ready? #t
       #:harass-enabled? #f
       #:primary-objective-xy '(122.0 . 100.0)
       #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0) (86.0 . 96.0))))
    (define fp-rhq
      (build-frame-perception 18050 (append drones-54 rhq-no-sb) z-ths-rhq tanks-4-wall e-cc-rhq
                              #:minerals 500 #:vespene 250 #:supply-used 110 #:supply-cap 140 #:race 'Zerg))
    (define-values (svs-rhq _nd-rhq _hb-rhq) (step-squad-registry! reg-rhq fp-rhq #f intent-rhq))
    (define main-rhq (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-rhq))
    (check-not-false main-rhq)
    (check-true (and (memq (squad-view-state main-rhq) '(stage retreat)) #t)
                "W53-P0-3 (#5186374): Roach+Hydra+Queen army without >=9t siege-breakers holds/backs off from >=4 Sieged Tanks (even near outer 3rd)")
    (check-true (>= (sim-verdict-standoff-radius (squad-view-verdict main-rhq)) 15.5)
                "W53-P0-3: Anti-Tank guard enforces >=15.5t standoff outside 13t Sieged Tank range")

    ;; 1b. With an unprotected outer Terran OC @(120, 48), Roach+Hydra+Queen redirects cleanly!
    (define e-cc-plus-outer
      (cons (mk-bldg 'orbital-command 120.0 48.0 #:hp 1500.0 #:sh 0.0) e-cc-rhq))
    (define fp-rhq-redir
      (build-frame-perception 18100 (append drones-54 rhq-no-sb) z-ths-rhq tanks-4-wall e-cc-plus-outer
                              #:minerals 500 #:vespene 250 #:supply-used 110 #:supply-cap 140 #:race 'Zerg))
    (define-values (svs-rhq-r _nd-rhq-r _hb-rhq-r) (step-squad-registry! reg-rhq fp-rhq-redir #f intent-rhq))
    (define main-rhq-r (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-rhq-r))
    (check-equal? (squad-view-state main-rhq-r) 'commit
                  "W53-P0-3: Roach+Hydra+Queen redirects to unprotected outer expansion instead of feeding into 4 Sieged Tanks")
    (check-true (< (abs (- (squad-record-objective-y msq-rhq) 48.0)) 5.0)
                "W53-P0-3: Redirected Roach+Hydra+Queen targets unprotected outer OC @(120, 48)")

    ;; 1c. Positive Control A: Viper + Ravager + Brood Lord siege-breaker backing engages cleanly!
    (define z-ths-off (list (mk-bldg 'hatchery 32.0 32.0 #:hp 1500.0 #:sh 0.0)
                            (mk-bldg 'hatchery 54.0 32.0 #:hp 1500.0 #:sh 0.0)))
    (define intent-rhq-off
      (make-default-macro-tactical-intent
       #:posture 'counter-timing
       #:timing-attack-ready? #t
       #:harass-enabled? #f
       #:primary-objective-xy '(122.0 . 100.0)
       #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
    (define reg-sb (make-squad-registry))
    (define z-with-sb
      (append (mk-many 'roach 10 102.0 100.0 1.8)
              (mk-many 'ravager 8 101.5 100.0 1.8)
              (map (lambda (u) (hash-set (hash-set u 'flying? #t) 'energy 125.0))
                   (mk-many 'viper 2 100.5 100.0 1.2))
              (map (lambda (u) (hash-set u 'flying? #t))
                   (mk-many 'brood-lord 4 100.0 100.0 1.5))))
    (for ([u (in-list z-with-sb)]) (hash-set! (squad-registry-tag-owner reg-sb) (hash-ref u 'id) 'main-army))
    (define msq-sb (hash-ref (squad-registry-squads reg-sb) 'main-army))
    (set-squad-record-state! msq-sb 'commit)
    (set-squad-record-state-entered-frame! msq-sb 18000)
    (define fp-sb
      (build-frame-perception 18050 (append drones-54 z-with-sb) z-ths-off tanks-4-wall e-cc-rhq
                              #:minerals 500 #:vespene 250 #:supply-used 120 #:supply-cap 150 #:race 'Zerg))
    (define-values (svs-sb _nd-sb _hb-sb) (step-squad-registry! reg-sb fp-sb #f intent-rhq-off))
    (define main-sb (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-sb))
    (check-not-false main-sb)
    (check-equal? (squad-view-state main-sb) 'commit
                  "W53-P0-3 positive control: Viper+Ravager+BroodLord siege-breaker army commits cleanly against 4 Sieged Tanks")

    ;; 1d. Positive Control B: Cohesive overwhelming (>=1.85x value / >=1.5x surround) breaks 4 Sieged Tanks cleanly!
    (define reg-sur (make-squad-registry))
    (define z-surround
      (append (mk-many 'roach 24 108.0 100.0 2.5)
              (mk-many 'hydralisk 16 107.5 100.0 2.5)
              (mk-many 'zergling 24 109.0 100.0 2.5)))
    (for ([u (in-list z-surround)]) (hash-set! (squad-registry-tag-owner reg-sur) (hash-ref u 'id) 'main-army))
    (define msq-sur (hash-ref (squad-registry-squads reg-sur) 'main-army))
    (set-squad-record-state! msq-sur 'commit)
    (set-squad-record-state-entered-frame! msq-sur 18000)
    (define tanks-4-light
      (append (mk-many 'siege-tank-sieged 4 118.0 100.0 2.0)
              (mk-many 'marine 6 116.5 100.0 1.5)))
    (define fp-sur
      (build-frame-perception 18050 (append drones-54 z-surround) z-ths-off tanks-4-light e-cc-rhq
                              #:minerals 500 #:vespene 250 #:supply-used 158 #:supply-cap 200 #:race 'Zerg))
    (define-values (svs-sur _nd-sur _hb-sur) (step-squad-registry! reg-sur fp-sur #f intent-rhq-off))
    (define main-sur (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-sur))
    (check-not-false main-sur)
    (check-equal? (squad-view-state main-sur) 'commit
                  "W53-P0-3 positive control: Cohesive >=1.5x surround commits cleanly against 4 Sieged Tanks"))

  (test-case "W53-P0-3 (2): #5186449 Roach+Hydra+Queen cohort holds >=10.5t or redirects vs SCV-repaired PF, while Ravager/BL/Viper commits cleanly"
    (define reg-pfz (make-squad-registry))
    (define z-ths-pfz (list (mk-bldg 'hatchery 32.0 32.0 #:hp 1500.0 #:sh 0.0)
                            (mk-bldg 'hatchery 54.0 32.0 #:hp 1500.0 #:sh 0.0)))
    (define drones-52 (mk-many 'drone 52 34.0 34.0 2.5))
    (define rhq-pf
      (append (mk-many 'roach 12 106.0 100.0 1.8)
              (mk-many 'hydralisk 8 105.0 100.0 1.8)
              (mk-many 'queen 4 104.5 100.0 1.5)))
    (for ([u (in-list rhq-pf)]) (hash-set! (squad-registry-tag-owner reg-pfz) (hash-ref u 'id) 'main-army))
    (define msq-pfz (hash-ref (squad-registry-squads reg-pfz) 'main-army))
    (set-squad-record-state! msq-pfz 'commit)
    (set-squad-record-state-entered-frame! msq-pfz 19000)
    (define pf-bldg (list (mk-bldg 'planetary-fortress 120.0 100.0 #:hp 1500.0 #:sh 0.0)))
    (define pf-defenders
      (append (mk-many 'scv 8 121.0 100.0 1.5)
              (mk-many 'marine 12 119.0 100.0 1.8)
              (mk-many 'marauder 6 119.5 100.5 1.5)))
    (define intent-pfz
      (make-default-macro-tactical-intent
       #:posture 'counter-timing
       #:timing-attack-ready? #t
       #:harass-enabled? #f
       #:primary-objective-xy '(120.0 . 100.0)
       #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
    (define fp-pfz
      (build-frame-perception 19050 (append drones-52 rhq-pf) z-ths-pfz pf-defenders pf-bldg
                              #:minerals 400 #:vespene 200 #:supply-used 100 #:supply-cap 130 #:race 'Zerg))
    (define-values (svs-pfz _nd-pfz _hb-pfz) (step-squad-registry! reg-pfz fp-pfz #f intent-pfz))
    (define main-pfz (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-pfz))
    (check-not-false main-pfz)
    (check-true (and (memq (squad-view-state main-pfz) '(stage retreat)) #t)
                "W53-P0-3 (#5186449): Roach+Hydra+Queen army without >=9t siege-breakers holds/backs off from SCV-repaired PF")
    (check-true (>= (sim-verdict-standoff-radius (squad-view-verdict main-pfz)) 10.5)
                "W53-P0-3 (#5186449): Anti-PF guard enforces >=10.5t standoff outside PF 7t splash range")

    ;; Redirect to unprotected outer OC @(120, 48)
    (define pf-plus-oc (cons (mk-bldg 'orbital-command 120.0 48.0 #:hp 1500.0 #:sh 0.0) pf-bldg))
    (define fp-pfz2
      (build-frame-perception 19100 (append drones-52 rhq-pf) z-ths-pfz pf-defenders pf-plus-oc
                              #:minerals 400 #:vespene 200 #:supply-used 100 #:supply-cap 130 #:race 'Zerg))
    (define-values (svs-pfz2 _nd-pfz2 _hb-pfz2) (step-squad-registry! reg-pfz fp-pfz2 #f intent-pfz))
    (define main-pfz2 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-pfz2))
    (check-equal? (squad-view-state main-pfz2) 'commit
                  "W53-P0-3 (#5186449): Roach+Hydra+Queen redirects to unprotected outer OC instead of feeding into SCV-repaired PF")
    (check-true (< (abs (- (squad-record-objective-y msq-pfz) 48.0)) 5.0)
                "W53-P0-3 (#5186449): Redirected squad targets unprotected outer OC @(120, 48)")

    ;; Positive Control: Ravager + Brood Lord siege-breaker backing commits cleanly vs PF!
    (define (pf-assault-state artillery-x)
      (define reg-pfsb (make-squad-registry))
      (define z-pf-sb
        (append (mk-many 'roach 8 106.0 100.0 1.8)
                (mk-many 'ravager 8 105.5 100.0 1.8)
                (mk-many 'brood-lord 4 artillery-x 100.0 1.5 #:flying? #t)))
      (for ([u (in-list z-pf-sb)])
        (hash-set! (squad-registry-tag-owner reg-pfsb) (hash-ref u 'id) 'main-army))
      (define msq-pfsb (hash-ref (squad-registry-squads reg-pfsb) 'main-army))
      (set-squad-record-state! msq-pfsb 'commit)
      (set-squad-record-state-entered-frame! msq-pfsb 19000)
      (define fp-pfsb
        (build-frame-perception 19050 (append drones-52 z-pf-sb) z-ths-pfz pf-defenders pf-bldg
                                #:minerals 400 #:vespene 200 #:supply-used 108 #:supply-cap 140 #:race 'Zerg))
      (define-values (svs _nd _hb) (step-squad-registry! reg-pfsb fp-pfsb #f intent-pfz))
      (squad-view-state (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs)))
    (check-equal? (pf-assault-state 104.5) 'commit
                  "Brood Lords at the front sustain pressure on a repaired Planetary")
    (check-not-equal? (pf-assault-state 75.0) 'commit
                      "The same army must wait if its Brood Lords have yet to arrive"))

  ;; ---------------------------------------------------------------------------
  ;; 25. Wave 54 Lane 4 (W54-P0-2A/2B, W54-P1-5A/5B):
  ;;     Outnumbered defend-rush/home-defense Retreat (<0.68x & 25%/<0.60x 6s),
  ;;     Upgrade-Deficit Commit Margin (+0.30x at -4 vs Terran Mech/Bio-Tank),
  ;;     >=22:00 Ahead-Army TvT Closeout Push (#5186466), & Rally/Counter Cohesion
  ;; ---------------------------------------------------------------------------
  (test-case "W54-P0-2A (#5185655/#5186745/#5186451): Outnumbered (<0.68x or 25%/<0.60x 6s) defend-rush/home-defense retreats behind intact inner base until >=0.78x (core Main TH last-stand still fights)"
    ;; 1a. Outnumbered (<0.68x local parity) home-defense at Natural @(54, 32) immediately transitions to 'retreat behind intact Main @(32, 32)!
    (define reg-on (make-squad-registry))
    (define p-ths-on (list (mk-bldg 'nexus 32.0 32.0 #:hp 1000.0 #:sh 1000.0)
                           (mk-bldg 'nexus 54.0 32.0 #:hp 1000.0 #:sh 1000.0)))
    (define probes-44 (mk-many 'probe 44 34.0 34.0 2.5))
    ;; 6 Stalkers + 1 Immortal = 1400v (16 sup) vs 14 Stalkers + 3 Immortals = 3500v (40 sup) -> 0.40x < 0.68x!
    (define hd-outnum (append (mk-many 'stalker 6 54.0 32.0 1.5)
                              (mk-many 'immortal 1 53.5 32.5 1.0)))
    (for ([u (in-list hd-outnum)]) (hash-set! (squad-registry-tag-owner reg-on) (hash-ref u 'id) 'home-defense))
    (define hsq-on (hash-ref (squad-registry-squads reg-on) 'home-defense))
    (set-squad-record-state! hsq-on 'commit)
    (set-squad-record-state-entered-frame! hsq-on 11000)
    (define e-nat-push (append (mk-many 'stalker 14 58.0 32.0 2.0)
                               (mk-many 'immortal 3 59.0 32.5 1.5)))
    (define intent-on
      (make-default-macro-tactical-intent
       #:posture 'defend-rush #:harass-enabled? #f
       #:primary-objective-xy '(150.0 . 150.0)
       #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
    (define-values (svs-on1 _ndon1 _hbon1)
      (step-squad-registry! reg-on
                            (build-frame-perception 11040 (append probes-44 hd-outnum) p-ths-on e-nat-push '()
                                                    #:supply-used 60 #:supply-cap 90 #:race 'Protoss)
                            #f intent-on))
    (define hd-on1 (findf (lambda (sv) (eq? (squad-view-id sv) 'home-defense)) svs-on1))
    (check-not-false hd-on1)
    (check-equal? (squad-view-state hd-on1) 'retreat
                  "W54-P0-2A: Outnumbered (<0.68x) home-defense at Natural must immediately transition to 'retreat")
    (check-true (< (squad-record-anchor-x hsq-on) 32.0)
                "W54-P0-2A: Retreat anchor targets rear pocket behind intact inner Main Nexus (x < 32.0)")
    ;; Reinforcements restore >=0.78x parity (add 10 Stalkers + 4 Immortals -> 4550v / 3500v = 1.30x >= 0.78x) -> commits!
    (define reinf-restore (append (mk-many 'stalker 10 30.0 32.0 1.8)
                                  (mk-many 'immortal 4 30.5 32.5 1.5)))
    (define-values (svs-on2 _ndon2 _hbon2)
      (step-squad-registry! reg-on
                            (build-frame-perception 11200 (append probes-44 hd-outnum reinf-restore) p-ths-on e-nat-push '()
                                                    #:supply-used 96 #:supply-cap 120 #:race 'Protoss)
                            #f intent-on))
    (define hd-on2 (findf (lambda (sv) (eq? (squad-view-id sv) 'home-defense)) svs-on2))
    (check-not-false hd-on2)
    (check-equal? (squad-view-state hd-on2) 'commit
                  "W54-P0-2A: Once pooled reinforcements restore >=0.78x parity, home-defense cleanly re-commits")

    ;; 1b. Tightened 6s early-wipe disengage: losing 27% (>=25%!) in 6s at 0.55x (<0.60x!) exchange triggers 'retreat!
    (define reg-25 (make-squad-registry))
    (define t-ths-25 (list (mk-bldg 'orbital-command 32.0 32.0 #:hp 1500.0 #:sh 0.0)
                           (mk-bldg 'orbital-command 54.0 32.0 #:hp 1500.0 #:sh 0.0)
                           (mk-bldg 'orbital-command 78.0 32.0 #:hp 1500.0 #:sh 0.0)))
    (define scvs-46 (mk-many 'scv 46 34.0 34.0 2.5))
    ;; 16 Marines (800v) + 10 Marauders (1250v) = 2050v vs 10 Stalkers (1750v) -> starts favorable (1.17x) and commits!
    (define hd-m16 (mk-many 'marine 16 75.0 32.0 1.8))
    (define hd-r10 (mk-many 'marauder 10 75.5 33.0 1.8))
    (for ([u (in-list (append hd-m16 hd-r10))])
      (hash-set! (squad-registry-tag-owner reg-25) (hash-ref u 'id) 'home-defense))
    (define hsq-25 (hash-ref (squad-registry-squads reg-25) 'home-defense))
    (set-squad-record-state! hsq-25 'commit)
    (set-squad-record-state-entered-frame! hsq-25 13000)
    (define e-stk10 (mk-many 'stalker 10 80.0 32.0 1.8))
    (define intent-25
      (make-default-macro-tactical-intent
       #:posture 'defend-rush #:harass-enabled? #f
       #:primary-objective-xy '(150.0 . 150.0)
       #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0) (78.0 . 32.0))))
    (step-squad-registry! reg-25
                          (build-frame-perception 13000 (append scvs-46 hd-m16 hd-r10) t-ths-25 e-stk10 '()
                                                  #:supply-used 82 #:supply-cap 110 #:race 'Terran)
                          #f intent-25)
    ;; Lose 6 Marines + 2 Marauders = 550 / 2050 = 26.8% (>=25%, <30%!) while killing 1 Stalker (175 / 550 = 0.32x < 0.60x)!
    (define-values (svs-25 _nd25 _hb25)
      (step-squad-registry! reg-25
                            (build-frame-perception 13090 (append scvs-46 (drop hd-m16 6) (drop hd-r10 2))
                                                    t-ths-25 (drop e-stk10 1) '()
                                                    #:supply-used 72 #:supply-cap 110 #:race 'Terran)
                            #f intent-25))
    (define hd-25 (findf (lambda (sv) (eq? (squad-view-id sv) 'home-defense)) svs-25))
    (check-equal? (squad-view-state hd-25) 'retreat
                  "W54-P0-2A: Losing 26.8% (>=25%) in 6s at <0.60x exchange triggers 'retreat at outer 3rd")

    ;; 1c. Core Main TH last-stand guard: enemy at 7.5t <=10t of Main Nexus STILL fights ('commit) even at 0.40x!
    (define reg-ls54 (make-squad-registry))
    (define p-th-main (list (mk-bldg 'nexus 32.0 32.0 #:hp 1000.0 #:sh 1000.0)))
    (define ls-def (mk-many 'stalker 5 34.0 32.0 1.2))
    (for ([u (in-list ls-def)]) (hash-set! (squad-registry-tag-owner reg-ls54) (hash-ref u 'id) 'home-defense))
    (define e-main-75 (append (mk-many 'stalker 12 39.5 32.0 1.5) (mk-many 'immortal 2 40.0 32.5 1.0)))
    (define-values (svs-ls54 _ndls _hbls)
      (step-squad-registry! reg-ls54
                            (build-frame-perception 11500 (append probes-44 ls-def) p-th-main e-main-75 '()
                                                    #:supply-used 54 #:supply-cap 90 #:race 'Protoss)
                            #f (make-default-macro-tactical-intent
                                #:posture 'defend-rush #:harass-enabled? #f
                                #:primary-objective-xy '(150.0 . 150.0)
                                #:defend-bases-xy '((32.0 . 32.0)))))
    (define hd-ls54 (findf (lambda (sv) (eq? (squad-view-id sv) 'home-defense)) svs-ls54))
    (check-equal? (squad-view-state hd-ls54) 'commit
                  "W54-P0-2A negative guard: Core Main TH breached <=10t MUST stay in 'commit last-stand"))

  (test-case "W54-P0-2B (#5186745): -4 upgrade deficit vs Terran Mech/Bio-Tank adds +0.30x commit parity margin (holds 1.25x, commits at parity or >=1.55x)"
    (define reg-up (make-squad-registry))
    (define p-ths-up (list (mk-bldg 'nexus 32.0 32.0 #:hp 1000.0 #:sh 1000.0)
                           (mk-bldg 'nexus 54.0 32.0 #:hp 1000.0 #:sh 1000.0)
                           (mk-bldg 'nexus 78.0 32.0 #:hp 1000.0 #:sh 1000.0)))
    (define probes-58 (mk-many 'probe 58 34.0 34.0 2.5))
    ;; Protoss army ~3700v (1.28x of Terran 2900v Marine+Thor+Tank) at 0/0 upgrades vs Terran 2/2 (-4 deficit -> requires >=1.35x!)
    (define p-army-128
      (append (mk-many 'stalker 8 112.0 100.0 1.8)      ; 1400v
              (mk-many 'immortal 4 111.5 100.0 1.5)     ; 1400v
              (mk-many 'colossus 2 111.0 100.0 1.2)))   ; 1000v -> total 3800v (44 sup)
    (for ([u (in-list p-army-128)]) (hash-set! (squad-registry-tag-owner reg-up) (hash-ref u 'id) 'main-army))
    (define msq-up (hash-ref (squad-registry-squads reg-up) 'main-army))
    (set-squad-record-state! msq-up 'commit)
    (set-squad-record-state-entered-frame! msq-up 14500)
    (define (with-terran-22 u) (hash-set (hash-set u 'attack-upgrade-level 2) 'armor-upgrade-level 2))
    (define t-mech-22
      (map with-terran-22
           (append (mk-many 'marine 24 126.0 100.0 2.0)        ; 1200v
                   (mk-many 'siege-tank 2 127.0 100.0 1.2)     ; 550v
                   (mk-many 'thor 2 127.5 100.5 1.5))))        ; 1000v -> total 2750v (wait: 3800/2950 = 1.29x with 28 Marines)
    (define t-mech-22-full
      (append t-mech-22 (map with-terran-22 (mk-many 'marine 4 126.5 100.5 1.2)))) ; total 2950v -> 3800/2950 = 1.29x (<1.35x at -4!)
    (define e-cc-up (list (mk-bldg 'orbital-command 132.0 100.0 #:hp 1500.0 #:sh 0.0)))
    (define intent-up
      (make-default-macro-tactical-intent
       #:posture 'counter-timing #:timing-attack-ready? #t #:harass-enabled? #f
       #:primary-objective-xy '(132.0 . 100.0)
       #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0) (78.0 . 32.0))))
    (define fp-up-lag
      (build-frame-perception 14560 (append probes-58 p-army-128) p-ths-up t-mech-22-full e-cc-up
                              #:minerals 600 #:vespene 300 #:supply-used 108 #:supply-cap 150 #:race 'Protoss))
    (define-values (svs-uplag _ndul _hbul)
      (step-squad-registry! reg-up fp-up-lag #f intent-up #:ally-upgrades '()))
    (define main-uplag (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-uplag))
    (check-not-false main-uplag)
    (check-true (and (memq (squad-view-state main-uplag) '(stage retreat)) #t)
                "W54-P0-2B (#5186745): 1.29x Protoss army at -4 upgrade deficit holds 'stage instead of suiciding into 2/2 Marine+Thor+Tank")

    ;; Positive control: Same 1.29x Protoss army WITH 2/2 upgrades (deficit = 0) commits cleanly!
    (define reg-upeq (make-squad-registry))
    (for ([u (in-list p-army-128)]) (hash-set! (squad-registry-tag-owner reg-upeq) (hash-ref u 'id) 'main-army))
    (define msq-upeq (hash-ref (squad-registry-squads reg-upeq) 'main-army))
    (set-squad-record-state! msq-upeq 'commit)
    (set-squad-record-state-entered-frame! msq-upeq 14500)
    (define-values (svs-upeq _ndue _hbue)
      (step-squad-registry! reg-upeq fp-up-lag #f intent-up
                            #:ally-upgrades '(protoss-ground-weapons-1 protoss-ground-weapons-2
                                              protoss-ground-armor-1 protoss-ground-armor-2)))
    (define main-upeq (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-upeq))
    (check-equal? (squad-view-state main-upeq) 'commit
                  "W54-P0-2B positive control: Once upgrades catch up (deficit 0), 1.29x Protoss army commits cleanly"))

  (test-case "W54-P1-5A (#5186466): >=22:00 (29568f) TvT ahead army (>=1.35x & >=60 sup) breaks passive standoff into active closeout push with Bio-Tank tether"
    (define reg-co (make-squad-registry))
    (define t-ths-co (list (mk-bldg 'orbital-command 32.0 32.0 #:hp 1500.0 #:sh 0.0)
                           (mk-bldg 'orbital-command 54.0 32.0 #:hp 1500.0 #:sh 0.0)
                           (mk-bldg 'orbital-command 78.0 32.0 #:hp 1500.0 #:sh 0.0)))
    (define scvs-55 (mk-many 'scv 55 34.0 34.0 2.5))
    ;; Decisive 2.2x TvT lead (~4900v, 72 sup): 8 Siege Tanks + 16 Marauders + 16 Marines (cohesive <=9.5t)
    (define xc-army
      (append (mk-many 'siege-tank-sieged 4 98.0 100.0 1.5)
              (mk-many 'siege-tank 4 99.0 100.0 1.5)
              (mk-many 'marauder 16 101.0 100.0 2.0)
              (mk-many 'marine 16 102.0 100.0 2.0)))
    (for ([u (in-list xc-army)]) (hash-set! (squad-registry-tag-owner reg-co) (hash-ref u 'id) 'main-army))
    (define msq-co (hash-ref (squad-registry-squads reg-co) 'main-army))
    (set-squad-record-state! msq-co 'stage)
    (set-squad-record-state-entered-frame! msq-co 30000)
    ;; Smaller enemy TvT army (~2150v): 5 Sieged Tanks + 12 Marines + 2 Marauders defending enemy CC @(124, 100)
    (define opp-tvt
      (append (mk-many 'siege-tank-sieged 5 117.0 100.0 1.8)
              (mk-many 'marine 12 115.5 100.0 1.8)
              (mk-many 'marauder 2 116.0 100.5 1.2)))
    (define opp-bldgs (list (mk-bldg 'orbital-command 124.0 100.0 #:hp 1500.0 #:sh 0.0)
                            (mk-bldg 'barracks 122.0 104.0 #:hp 1000.0 #:sh 0.0)))
    (define owm-tvt (mk-owm-summary 30200 'Terran 34.0 2150.0 (hasheq 'orbital-command 3 'barracks 6 'factory 2) 3))
    (define intent-co
      (make-default-macro-tactical-intent
       #:posture 'anti-turtle #:harass-enabled? #f
       #:primary-objective-xy '(148.0 . 148.0)
       #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0) (78.0 . 32.0))))
    ;; Past 22:00 (f=30200 >= 29568): breaks passive 'stage / tvt-tank-line-stage-hold? into 'commit!
    (define-values (svs-co _ndco _hbco)
      (step-squad-registry! reg-co
                            (build-frame-perception 30200 (append scvs-55 xc-army) t-ths-co opp-tvt opp-bldgs
                                                    #:minerals 900 #:vespene 450 #:supply-used 130 #:supply-cap 170 #:race 'Terran)
                            owm-tvt intent-co))
    (define main-co (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-co))
    (check-not-false main-co)
    (check-equal? (squad-view-state main-co) 'commit
                  "W54-P1-5A (#5186466): >=22:00 ahead TvT army (>=1.35x, >=60 sup) breaks passive standoff into 'commit closeout push")
    (check-true (<= (abs (- (squad-record-objective-x msq-co) 98.5)) 10.5)
                "W54-P1-5A: Bio-Tank closeout push keeps commit objective tethered <=10.5t inside friendly Tank cover"))

  (test-case "W54-P1-5B: Strung-out Terran rally/counter-attack (>9.5t p80 at 16..28t from target in fog) holds 'stage to group before contact"
    (define reg-rc (make-squad-registry))
    (define t-ths-rc (list (mk-bldg 'orbital-command 32.0 32.0 #:hp 1500.0 #:sh 0.0)
                           (mk-bldg 'orbital-command 54.0 32.0 #:hp 1500.0 #:sh 0.0)))
    (define scvs-44 (mk-many 'scv 44 34.0 34.0 2.5))
    ;; Counter-attacking Terran Bio+Tank army approaching fog target @(112, 80):
    ;; Tanks @(72, 80) + Marauders @(74, 80) + fast Marines stretched 16t ahead @(90, 80) -> vg-target-dist = 22t (in 16..28t!), 0 visible enemies!
    (define t-rally-spread
      (append (mk-many 'siege-tank 3 72.0 80.0 1.2)
              (mk-many 'marauder 6 74.0 80.0 1.5)
              (mk-many 'marine 8 90.0 80.0 1.5)))
    (for ([u (in-list t-rally-spread)]) (hash-set! (squad-registry-tag-owner reg-rc) (hash-ref u 'id) 'main-army))
    (define msq-rc (hash-ref (squad-registry-squads reg-rc) 'main-army))
    (set-squad-record-state! msq-rc 'commit)
    (set-squad-record-state-entered-frame! msq-rc 16000)
    (define intent-rc
      (make-default-macro-tactical-intent
       #:posture 'counter-timing #:timing-attack-ready? #t #:harass-enabled? #f
       #:primary-objective-xy '(112.0 . 80.0)
       #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
    (define-values (svs-rc1 _ndrc1 _hbrc1)
      (step-squad-registry! reg-rc
                            (build-frame-perception 16060 (append scvs-44 t-rally-spread) t-ths-rc '() '()
                                                    #:supply-used 74 #:supply-cap 110 #:race 'Terran)
                            #f intent-rc))
    (define main-rc1 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-rc1))
    (check-not-false main-rc1)
    (check-equal? (squad-view-state main-rc1) 'stage
                  "W54-P1-5B: Strung-out Terran counter-attack (>9.5t p80 at 22t from fog target) stages to group before entering enemy fire")
    ;; Once Tanks & Marauders catch up within <=9.5t of cohort median @(82, 80) -> commits cleanly!
    (define t-rally-tight
      (append (mk-many 'siege-tank 3 80.0 80.0 1.2)
              (mk-many 'marauder 6 82.0 80.0 1.5)
              (mk-many 'marine 8 84.0 80.0 1.5)))
    (for ([u (in-list t-rally-tight)]) (hash-set! (squad-registry-tag-owner reg-rc) (hash-ref u 'id) 'main-army))
    (define-values (svs-rc2 _ndrc2 _hbrc2)
      (step-squad-registry! reg-rc
                            (build-frame-perception 16120 (append scvs-44 t-rally-tight) t-ths-rc '() '()
                                                    #:supply-used 74 #:supply-cap 110 #:race 'Terran)
                            #f intent-rc))
    (define main-rc2 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-rc2))
    (check-equal? (squad-view-state main-rc2) 'commit
                  "W54-P1-5B: Tightened Terran counter-attack (<=9.5t p80) commits cleanly onto target"))

  ;; ---------------------------------------------------------------------------
  ;; 26. Wave 55 Lane 4 (W55-P0-2A, W55-P0-2B, W55-P0-3):
  ;;     Multi-Base Main-TH <0.55x Muster Retreat & OWN_BASE_RETREAT Dwell Clamp,
  ;;     Universal All-Race <=18t Pre-Contact Muster Gate + 5.0s Timeout, &
  ;;     Late-Game (>=8:00, no 11:30 cutoff) 6-8 Supply Batched Counter-Harass
  ;; ---------------------------------------------------------------------------
  (test-case "W55-P0-2A (#5186458): Multi-base >=2 THs <0.55x Main-TH breach retreats to intact base & exits OWN_BASE_RETREAT cleanly; final TH still fights"
    ;; 1a. 4-Nexus Protoss defending Main Nexus @(32, 32) at 0.30x parity (<0.55x, enemy 7.0t <=10t from Main!)
    ;; MUST retreat toward intact adjacent base (NOT feed 5 straight 100% wipes!) and keep fresh spawns pooled!
    (define reg-mb (make-squad-registry))
    (define p-ths-4 (list (mk-bldg 'nexus 32.0 32.0 #:hp 1000.0 #:sh 1000.0)
                          (mk-bldg 'nexus 54.0 32.0 #:hp 1000.0 #:sh 1000.0)
                          (mk-bldg 'nexus 78.0 32.0 #:hp 1000.0 #:sh 1000.0)
                          (mk-bldg 'nexus 32.0 82.0 #:hp 1000.0 #:sh 1000.0)))
    (define probes-52 (mk-many 'probe 52 78.0 34.0 2.5))
    ;; 6 Stalkers + 1 Immortal = 1400v vs 24 Marines + 16 Marauders + 4 Siege Tanks = 4300v (0.32x < 0.55x!)
    (define hd-mb (append (mk-many 'stalker 6 35.0 32.0 1.4)
                          (mk-many 'immortal 1 34.5 32.5 1.0)))
    (for ([u (in-list hd-mb)]) (hash-set! (squad-registry-tag-owner reg-mb) (hash-ref u 'id) 'home-defense))
    (define hsq-mb (hash-ref (squad-registry-squads reg-mb) 'home-defense))
    (set-squad-record-state! hsq-mb 'commit)
    (set-squad-record-state-entered-frame! hsq-mb 17000)
    (define fresh-mb (mk-many 'stalker 3 78.0 34.0 1.2))
    (for ([u (in-list fresh-mb)]) (hash-set! (squad-registry-tag-owner reg-mb) (hash-ref u 'id) 'reinforce-staging))
    (define hubert-main
      (append (mk-many 'marine 24 39.0 32.0 1.8) ; 7.0t <= 10.0t from Main Nexus @(32, 32)!
              (mk-many 'marauder 16 39.5 32.5 1.8)
              (mk-many 'siege-tank 4 40.0 32.0 1.2)))
    (define intent-mb
      (make-default-macro-tactical-intent
       #:posture 'defend-rush #:harass-enabled? #f
       #:primary-objective-xy '(150.0 . 150.0)
       #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0) (78.0 . 32.0) (32.0 . 82.0))))
    (define-values (svs-mb1 _ndmb1 _hbmb1)
      (step-squad-registry! reg-mb
                            (build-frame-perception 17060 (append probes-52 hd-mb fresh-mb) p-ths-4 hubert-main '()
                                                    #:supply-used 74 #:supply-cap 120 #:race 'Protoss)
                            #f intent-mb))
    (define hd-mb1 (findf (lambda (sv) (eq? (squad-view-id sv) 'home-defense)) svs-mb1))
    (check-not-false hd-mb1)
    (check-equal? (squad-view-state hd-mb1) 'retreat
                  "W55-P0-2A (#5186458): Multi-base (>=2 THs) <0.55x defense near Main TH transitions cleanly to 'retreat")
    (check-true (> (dist2d (squad-record-anchor-x hsq-mb) (squad-record-anchor-y hsq-mb) 32.0 32.0) 30.0)
                "W55-P0-2A: Multi-base Main breach retreat anchor targets farthest intact Nexus away from breached Main")
    (check-equal? (length (squad-registry-tags-for reg-mb 'reinforce-staging)) 3
                  "W55-P0-2A: Fresh reinforcements remain pooled in 'reinforce-staging while outnumbered retreat is latched")

    ;; 1b. OWN_BASE_RETREAT exit check: once retreating squad arrives <=10t of intact muster anchor with zero lethal fire
    ;; (no enemy <=10t), it exits 'retreat -> 'stage cleanly instead of oscillating 468f!
    (define anc-x-mb (squad-record-anchor-x hsq-mb))
    (define anc-y-mb (squad-record-anchor-y hsq-mb))
    (define hd-mb-arrived
      (for/list ([u (in-list hd-mb)] [i (in-naturals)])
        (hash-set (hash-set u 'x (+ anc-x-mb (* 0.3 i))) 'y anc-y-mb)))
    (define-values (svs-mb2 _ndmb2 _hbmb2)
      (step-squad-registry! reg-mb
                            (build-frame-perception 17120 (append probes-52 hd-mb-arrived fresh-mb) p-ths-4 hubert-main '()
                                                    #:supply-used 74 #:supply-cap 120 #:race 'Protoss)
                            #f intent-mb))
    (define hd-mb2 (findf (lambda (sv) (eq? (squad-view-id sv) 'home-defense)) svs-mb2))
    (check-not-false hd-mb2)
    (check-equal? (squad-view-state hd-mb2) 'stage
                  "W55-P0-2A: Arriving <=10t of intact inner muster with zero lethal fire exits 'retreat -> 'stage (no 468f OWN_BASE_RETREAT)")

    ;; 1c. Once pooled reinforcements restore >=0.72x parity (add 14 Stalkers + 4 Immortals + 2 Colossi), re-commits cleanly!
    (define pooled-reinf-mb
      (append (mk-many 'stalker 14 anc-x-mb anc-y-mb 2.0)
              (mk-many 'immortal 4 anc-x-mb (+ anc-y-mb 1.0) 1.5)
              (mk-many 'colossus 2 anc-x-mb (- anc-y-mb 1.0) 1.2)))
    (define-values (svs-mb3 _ndmb3 _hbmb3)
      (step-squad-registry! reg-mb
                            (build-frame-perception 17200 (append probes-52 hd-mb-arrived fresh-mb pooled-reinf-mb) p-ths-4 hubert-main '()
                                                    #:supply-used 130 #:supply-cap 160 #:race 'Protoss)
                            #f intent-mb))
    (define hd-mb3 (findf (lambda (sv) (eq? (squad-view-id sv) 'home-defense)) svs-mb3))
    (check-not-false hd-mb3)
    (check-equal? (squad-view-state hd-mb3) 'commit
                  "W55-P0-2A: Once pooled parity recovers >=0.72x, home-defense cleanly transitions to 'commit")

    ;; 1d. True last-TownHall existential breach (grounded-th-cnt = 1 & enemy <=10t) MUST still fight ('commit) even at 0.30x!
    (define reg-final (make-squad-registry))
    (define p-th-final (list (mk-bldg 'nexus 32.0 32.0 #:hp 1000.0 #:sh 1000.0)))
    (define hd-final (append (mk-many 'stalker 6 35.0 32.0 1.4) (mk-many 'immortal 1 34.5 32.5 1.0)))
    (for ([u (in-list hd-final)]) (hash-set! (squad-registry-tag-owner reg-final) (hash-ref u 'id) 'home-defense))
    (define hsq-final (hash-ref (squad-registry-squads reg-final) 'home-defense))
    (set-squad-record-state! hsq-final 'commit)
    (set-squad-record-state-entered-frame! hsq-final 17000)
    (define-values (svs-final _ndf _hbf)
      (step-squad-registry! reg-final
                            (build-frame-perception 17060 (append probes-52 hd-final) p-th-final hubert-main '()
                                                    #:supply-used 68 #:supply-cap 100 #:race 'Protoss)
                            #f (make-default-macro-tactical-intent
                                #:posture 'defend-rush #:harass-enabled? #f
                                #:primary-objective-xy '(150.0 . 150.0)
                                #:defend-bases-xy '((32.0 . 32.0)))))
    (define hd-fsv (findf (lambda (sv) (eq? (squad-view-id sv) 'home-defense)) svs-final))
    (check-not-false hd-fsv)
    (check-equal? (squad-view-state hd-fsv) 'commit
                  "W55-P0-2A negative guard: Final grounded TH (cnt=1) breached <=10t MUST still fight ('commit)"))

  (test-case "W55-P0-2B: Universal <=18t diameter pre-contact muster gate across Protoss, Zerg, & Terran (+ 5.0s / 112f max-wait timeout)"
    ;; 1a. Strung-out Protoss main-army (diameter >18t, p80 >9t) in 14..28t approach band holds 'stage, then commits once compressed!
    (define reg-pc (make-squad-registry))
    (define p-ths-pc (list (mk-bldg 'nexus 32.0 32.0 #:hp 1000.0 #:sh 1000.0)
                           (mk-bldg 'nexus 54.0 32.0 #:hp 1000.0 #:sh 1000.0)))
    (define probes-48 (mk-many 'probe 48 34.0 34.0 2.5))
    (define p-spread
      (append (mk-many 'colossus 2 70.0 80.0 1.0)
              (mk-many 'immortal 3 72.0 80.0 1.2)
              (mk-many 'stalker 8 92.0 80.0 1.5))) ; 40 sup, p80 > 9.0t (22t spread!), lead 20t from target @(112, 80)
    (for ([u (in-list p-spread)]) (hash-set! (squad-registry-tag-owner reg-pc) (hash-ref u 'id) 'main-army))
    (define msq-pc (hash-ref (squad-registry-squads reg-pc) 'main-army))
    (set-squad-record-state! msq-pc 'commit)
    (set-squad-record-state-entered-frame! msq-pc 15000)
    (define e-pc (mk-many 'marine 12 112.0 80.0 1.5)) ; 20t from lead Stalkers (in 14..28t band)
    (define intent-pc
      (make-default-macro-tactical-intent
       #:posture 'counter-timing #:timing-attack-ready? #t #:harass-enabled? #f
       #:primary-objective-xy '(112.0 . 80.0)
       #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
    (define-values (svs-pc1 _ndpc1 _hbpc1)
      (step-squad-registry! reg-pc
                            (build-frame-perception 15040 (append probes-48 p-spread) p-ths-pc e-pc '()
                                                    #:supply-used 88 #:supply-cap 130 #:race 'Protoss)
                            #f intent-pc))
    (define main-pc1 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-pc1))
    (check-equal? (squad-view-state main-pc1) 'stage
                  "W55-P0-2B: Strung-out Protoss main-army (p80 >9t, 20t approach) holds 'stage to compress <=18t")
    (define p-tight
      (append (mk-many 'colossus 2 80.0 80.0 1.0)
              (mk-many 'immortal 3 82.0 80.0 1.2)
              (mk-many 'stalker 8 84.0 80.0 1.5))) ; compressed <= 4t!
    (for ([u (in-list p-tight)]) (hash-set! (squad-registry-tag-owner reg-pc) (hash-ref u 'id) 'main-army))
    (define-values (svs-pc2 _ndpc2 _hbpc2)
      (step-squad-registry! reg-pc
                            (build-frame-perception 15080 (append probes-48 p-tight) p-ths-pc e-pc '()
                                                    #:supply-used 88 #:supply-cap 130 #:race 'Protoss)
                            #f intent-pc))
    (define main-pc2 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-pc2))
    (check-equal? (squad-view-state main-pc2) 'commit
                  "W55-P0-2B: Compressed Protoss main-army (<=18t diameter) commits cleanly in one concave")

    ;; 1b. Strung-out Zerg main-army (diameter >18t) in 14..28t approach band holds 'stage, then timeout releases!
    (define reg-zc (make-squad-registry))
    (define z-ths-zc (list (mk-bldg 'hatchery 32.0 32.0 #:hp 1500.0 #:sh 0.0)
                           (mk-bldg 'hatchery 54.0 32.0 #:hp 1500.0 #:sh 0.0)))
    (define drones-48 (mk-many 'drone 48 34.0 34.0 2.5))
    (define e-zc (mk-many 'marine 8 112.0 80.0 1.5)) ; 20t from lead Roaches (in 14..28t band)
    (define z-spread
      (append (mk-many 'hydralisk 6 70.0 80.0 1.2)
              (mk-many 'roach 6 72.0 80.0 1.5)
              (mk-many 'roach 8 92.0 80.0 1.5))) ; 40 sup, p80 > 9.0t (20t spread!), strong vanguard wins sim
    (for ([u (in-list z-spread)]) (hash-set! (squad-registry-tag-owner reg-zc) (hash-ref u 'id) 'main-army))
    (define msq-zc (hash-ref (squad-registry-squads reg-zc) 'main-army))
    (set-squad-record-state! msq-zc 'commit)
    (set-squad-record-state-entered-frame! msq-zc 15000)
    (define-values (svs-zc1 _ndzc1 _hbzc1)
      (step-squad-registry! reg-zc
                            (build-frame-perception 15040 (append drones-48 z-spread) z-ths-zc e-zc '()
                                                    #:supply-used 88 #:supply-cap 130 #:race 'Zerg)
                            #f intent-pc))
    (define main-zc1 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-zc1))
    (check-equal? (squad-view-state main-zc1) 'stage
                  "W55-P0-2B: Strung-out Zerg main-army (p80 >9t, 20t approach) holds 'stage to compress <=18t")
    ;; 1c. Timeout guard: if Zerg army remains spread past 5.0s (112f), timeout releases cleanly into 'commit!
    (define-values (svs-zc-to _ndzct _hbzct)
      (step-squad-registry! reg-zc
                            (build-frame-perception 15160 (append drones-48 z-spread) z-ths-zc e-zc '()
                                                    #:supply-used 88 #:supply-cap 130 #:race 'Zerg)
                            #f intent-pc))
    (define main-zc-to (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-zc-to))
    (check-equal? (squad-view-state main-zc-to) 'commit
                  "W55-P0-2B: 5.0s (112f) max-wait timeout cleanly releases pre-contact hold so armies never freeze"))

  (test-case "W55-P0-3: Late-game (>=8:00, 14:00 past 11:30 cutoff) >=44-sup unbreached army detaches 6-8 sup batched CG 2 counter-harass onto enemy outer expansion"
    (define owm-lh (make-opponent-world-model 'Terran))
    (set-opponent-world-model-pads!
     owm-lh
     (list (pad-belief-entry 'enemy-main 150.0 150.0 'confirmed-base #f -9999 16000)
           (pad-belief-entry 'enemy-natural 126.0 150.0 'confirmed-base #f -9999 16000)
           (pad-belief-entry 'enemy-third 150.0 100.0 'confirmed-base #f -9999 16000)
           (pad-belief-entry 'enemy-fourth 110.0 150.0 'confirmed-base #f -9999 16000)))
    (set-opponent-world-model-pads-initialized?! owm-lh #t)
    ;; Strong 4-base macro opponent (92 sup / 7200v) where Cortex push < 0.58 so W55-P0-3 low-commitment 6-8 sup counter-harass fires!
    (set-opponent-world-model-last-summary! owm-lh (mk-owm-summary 18816 'Terran 92.0 7200.0 (hasheq 'command-center 4) 4))
    (define e-nat-lh (append (mk-many 'marine 12 126.0 150.0 1.8) (mk-many 'marauder 6 125.0 149.0 1.5)))
    (define intent-lh
      (make-default-macro-tactical-intent
       #:posture 'macro-expand #:harass-enabled? #t
       #:primary-objective-xy '(150.0 . 150.0)
       #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0) (78.0 . 32.0))))

    ;; 1a. Protoss @ 14:00 (18816f > 15456f 11:30 cutoff!), 52 sup army -> detaches 4 Zealot/Adept/DT (8.0 sup, >=4 FP-8 batched)!
    (define reg-plh (make-squad-registry))
    (define p-ths-lh (list (mk-bldg 'nexus 32.0 32.0 #:hp 1000.0 #:sh 1000.0)
                           (mk-bldg 'nexus 54.0 32.0 #:hp 1000.0 #:sh 1000.0)
                           (mk-bldg 'nexus 78.0 32.0 #:hp 1000.0 #:sh 1000.0)))
    (define p-army-lh
      (append (mk-many 'stalker 12 64.0 38.0 2.0)  ; 24 sup
              (mk-many 'immortal 4 63.0 38.0 1.5)  ; 16 sup
              (mk-many 'zealot 4 65.0 39.0 1.5)    ; 8 sup
              (mk-many 'dark-templar 2 65.5 39.5 1.0))) ; 4 sup -> total 52 sup >= 44.0!
    (for ([u (in-list p-army-lh)]) (hash-set! (squad-registry-tag-owner reg-plh) (hash-ref u 'id) 'main-army))
    (define-values (svs-plh _ndplh _hbplh)
      (step-squad-registry! reg-plh
                            (build-frame-perception 18816 (append (mk-many 'probe 66 34.0 34.0 2.5) p-army-lh)
                                                    p-ths-lh e-nat-lh '()
                                                    #:supply-used 118 #:supply-cap 150 #:race 'Protoss)
                            owm-lh intent-lh))
    (define hp-plh (findf (lambda (sv) (eq? (squad-view-id sv) 'harass-prong-a)) svs-plh))
    (check-not-false hp-plh "W55-P0-3: Late-game 14:00 Protoss >=48-sup army detaches batched 'harass-prong-a counter-harass")
    (check-true (>= (length (squad-view-unit-tags hp-plh)) 4)
                "W55-P0-3: Protoss late counter-harass has >=4 units (100% FP-8 batched)")
    (check-true (and (>= (squad-view-supply hp-plh) 6.0) (<= (squad-view-supply hp-plh) 8.0))
                "W55-P0-3: Protoss late counter-harass is bounded within 6..8 supply")
    (define hsq-plh (hash-ref (squad-registry-squads reg-plh) 'harass-prong-a))
    (check-true (< (dist2d (squad-record-objective-x hsq-plh) (squad-record-objective-y hsq-plh) 150.0 100.0) 10.0)
                "W55-P0-3: Protoss late counter-harass targets enemy's exposed outer expansion @(150, 100)")

    ;; 1b. Terran Bio @ 14:00 (18816f), 50 sup army -> detaches 6..8 Marines (6..8 sup, >=4 FP-8 batched)!
    (define reg-tlh (make-squad-registry))
    (define t-ths-lh (list (mk-bldg 'orbital-command 32.0 32.0 #:hp 1500.0 #:sh 0.0)
                           (mk-bldg 'orbital-command 54.0 32.0 #:hp 1500.0 #:sh 0.0)
                           (mk-bldg 'orbital-command 78.0 32.0 #:hp 1500.0 #:sh 0.0)))
    (define t-army-lh
      (append (mk-many 'siege-tank 4 62.0 38.0 1.5) ; 12 sup
              (mk-many 'marauder 10 63.0 38.0 2.0)  ; 20 sup
              (mk-many 'marine 18 65.0 39.0 2.0)))  ; 18 sup -> total 50 sup >= 44.0!
    (for ([u (in-list t-army-lh)]) (hash-set! (squad-registry-tag-owner reg-tlh) (hash-ref u 'id) 'main-army))
    (define-values (svs-tlh _ndtlh _hbtlh)
      (step-squad-registry! reg-tlh
                            (build-frame-perception 18816 (append (mk-many 'scv 64 34.0 34.0 2.5) t-army-lh)
                                                    t-ths-lh e-nat-lh '()
                                                    #:supply-used 114 #:supply-cap 150 #:race 'Terran)
                            owm-lh intent-lh))
    (define hp-tlh (findf (lambda (sv) (eq? (squad-view-id sv) 'harass-prong-a)) svs-tlh))
    (check-not-false hp-tlh "W55-P0-3: Late-game 14:00 Terran Bio >=48-sup army detaches batched 'harass-prong-a counter-harass")
    (check-true (>= (length (squad-view-unit-tags hp-tlh)) 6)
                "W55-P0-3: Terran late Bio counter-harass detaches >=6 Marines (>=4 FP-8 batched)")
    (check-true (and (>= (squad-view-supply hp-tlh) 6.0) (<= (squad-view-supply hp-tlh) 8.0))
                "W55-P0-3: Terran late counter-harass is bounded within 6..8 supply")

    ;; 1c. Zerg @ 14:00 (18816f), 50 sup army -> detaches 12..16 Zerglings (6..8 sup, >=4 FP-8 batched)!
    (define reg-zlh (make-squad-registry))
    (define z-ths-lh (list (mk-bldg 'hive 32.0 32.0 #:hp 2500.0 #:sh 0.0)
                           (mk-bldg 'hatchery 54.0 32.0 #:hp 1500.0 #:sh 0.0)
                           (mk-bldg 'hatchery 78.0 32.0 #:hp 1500.0 #:sh 0.0)))
    (define z-army-lh
      (append (mk-many 'roach 12 62.0 38.0 2.0)      ; 24 sup
              (mk-many 'hydralisk 8 63.0 38.0 1.8)   ; 16 sup
              (mk-many 'zergling 20 65.0 39.0 1.8))) ; 10 sup -> total 50 sup >= 44.0!
    (for ([u (in-list z-army-lh)]) (hash-set! (squad-registry-tag-owner reg-zlh) (hash-ref u 'id) 'main-army))
    (define-values (svs-zlh _ndzlh _hbzlh)
      (step-squad-registry! reg-zlh
                            (build-frame-perception 18816 (append (mk-many 'drone 66 34.0 34.0 2.5) z-army-lh)
                                                    z-ths-lh e-nat-lh '()
                                                    #:supply-used 116 #:supply-cap 150 #:race 'Zerg)
                            owm-lh intent-lh))
    (define hp-zlh (findf (lambda (sv) (eq? (squad-view-id sv) 'harass-prong-a)) svs-zlh))
    (check-not-false hp-zlh "W55-P0-3: Late-game 14:00 Zerg >=48-sup army detaches batched 'harass-prong-a counter-harass")
    (check-true (>= (length (squad-view-unit-tags hp-zlh)) 12)
                "W55-P0-3: Zerg late counter-harass detaches >=12 Zerglings (>=4 FP-8 batched)")
    (check-true (and (>= (squad-view-supply hp-zlh) 6.0) (<= (squad-view-supply hp-zlh) 8.0))
                "W55-P0-3: Zerg late counter-harass is bounded within 6..8 supply"))

  ;; ---------------------------------------------------------------------------
  ;; 27. Wave 56 Lane 3 (W56-P0-2B): Stop #5185188 Winning-Army Home-Recall Yo-Yo
  ;; ---------------------------------------------------------------------------
  (test-case "W56-P0-2B (#5185188): Decisive >=1.5x late-game closeout 'main-army does NOT recall home for <=12-sup perimeter poke; fresh spawns defend"
    (define reg-co (make-squad-registry))
    (define t-ths-co
      (list (mk-bldg 'orbital-command 32.0 32.0 #:hp 1500.0 #:sh 0.0)
            (mk-bldg 'orbital-command 54.0 32.0 #:hp 1500.0 #:sh 0.0)
            (mk-bldg 'orbital-command 78.0 32.0 #:hp 1500.0 #:sh 0.0)
            (mk-bldg 'orbital-command 32.0 82.0 #:hp 1500.0 #:sh 0.0))) ; 4 grounded THs (>=3)
    (define scvs-co (mk-many 'scv 62 34.0 34.0 2.5))
    ;; Decisive 76-sup main-army pushing enemy base @(145, 145)
    (define main-co
      (append (mk-many 'siege-tank 12 126.0 132.0 2.5) ; 36 sup
              (mk-many 'marine 24 128.0 134.0 2.5)     ; 24 sup
              (mk-many 'marauder 8 127.0 133.0 2.0)))  ; 16 sup -> 76 sup (>=60)
    (define reinf-co (mk-many 'marine 6 44.0 36.0 1.5)) ; 6 fresh spawns at home in 'reinforce-staging
    (for ([u (in-list main-co)]) (hash-set! (squad-registry-tag-owner reg-co) (hash-ref u 'id) 'main-army))
    (for ([u (in-list reinf-co)]) (hash-set! (squad-registry-tag-owner reg-co) (hash-ref u 'id) 'reinforce-staging))
    (define msq-co (hash-ref (squad-registry-squads reg-co) 'main-army))
    (set-squad-record-state! msq-co 'commit)
    (set-squad-record-state-entered-frame! msq-co 31800)
    (set-squad-record-objective-x! msq-co 145.0)
    (set-squad-record-objective-y! msq-co 145.0)
    ;; Small 6-Marine outer perimeter poke (4 at 4th @(32, 82) + 2 at 3rd @(78, 32), triggering secondary-home-breach-pt too!)
    ;; plus 14 Marines sitting at enemy Main @(145, 145) (total enemy ~20 Marines = 1000v vs ally ~6000v -> 6x parity!)
    (define e-poke-6
      (append (mk-many 'marine 4 36.0 82.0 1.0)
              (mk-many 'marine 2 79.0 37.0 1.0)))
    (define e-home-def (mk-many 'marine 14 145.0 145.0 2.0))
    (define e-th-co (list (mk-bldg 'orbital-command 148.0 148.0 #:hp 1500.0 #:sh 0.0)))
    (define owm-co (mk-owm-summary 32000 'Terran 20.0 1000.0 (hasheq 'orbital-command 2 'barracks 4) 2))
    (define intent-co
      (make-default-macro-tactical-intent
       #:posture 'counter-timing
       #:timing-attack-ready? #t
       #:harass-enabled? #f
       #:primary-objective-xy '(145.0 . 145.0)
       #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0) (78.0 . 32.0) (32.0 . 82.0))))
    (define fp-co
      (build-frame-perception 32000 (append scvs-co main-co reinf-co) t-ths-co (append e-poke-6 e-home-def) e-th-co
                              #:minerals 4000 #:vespene 1500 #:supply-used 144 #:supply-cap 200 #:race 'Terran))
    (define-values (svs-co _ndco hb-co) (step-squad-registry! reg-co fp-co owm-co intent-co))
    (check-true hb-co "W56-P0-2B: Outer base poke still flags home-breach? for fresh home spawns")
    (define main-sv-co (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-co))
    (define hd-sv-co (findf (lambda (sv) (eq? (squad-view-id sv) 'home-defense)) svs-co))
    (check-not-false main-sv-co)
    (check-equal? (length (squad-view-unit-tags main-sv-co)) (length main-co)
                  "W56-P0-2B: Decisive closeout 'main-army must NOT lose a single unit to 'home-defense for a 6-Marine poke")
    (check-equal? (squad-view-state main-sv-co) 'commit
                  "W56-P0-2B: tvt-late-closeout-push? stays in 'commit instead of aborting on 6-Marine perimeter poke")
    (check-true (> (squad-record-objective-x msq-co) 120.0)
                "W56-P0-2B: 'main-army objective remains on enemy base @(145, 145), NOT yanked to secondary-home-breach-pt")
    (check-not-false hd-sv-co "W56-P0-2B: Fresh 'reinforce-staging spawns route to 'home-defense to clear the 6-Marine poke")
    (check-equal? (length (squad-view-unit-tags hd-sv-co)) (length reinf-co)
                  "W56-P0-2B: All 6 home spawns route into 'home-defense without pulling from 'main-army")

    ;; Negative control: large 24-sup army attacking Main TH DOES trigger normal home defense response!
    (define e-heavy-poke (mk-many 'marauder 12 36.0 34.0 2.0)) ; 24 sup directly on Main TH!
    (define fp-co-big
      (build-frame-perception 32060 (append scvs-co main-co reinf-co) t-ths-co (append e-heavy-poke e-home-def) e-th-co
                              #:minerals 4000 #:vespene 1500 #:supply-used 144 #:supply-cap 200 #:race 'Terran))
    (define-values (svs-big _ndbig _hbbig) (step-squad-registry! reg-co fp-co-big owm-co intent-co))
    (define hd-big (findf (lambda (sv) (eq? (squad-view-id sv) 'home-defense)) svs-big))
    (check-true (and hd-big (> (length (squad-view-unit-tags hd-big)) (length reinf-co)))
                "W56-P0-2B negative control: 24-sup Main TH breach (>12-sup cap) still peels defenders from 'main-army"))

  ;; ---------------------------------------------------------------------------
  ;; 28. Wave 57 Lane 4 (W57-P0-1, W57-P0-2, W57-P1-5):
  ;;     - Universal <0.55x outnumbered 'main-army disengage regardless of posture
  ;;     - Generalized capital-air Viking standoff gate in squad-registry
  ;;     - >=5.0x overwhelming army sweep (<12 vis enemy sup) & undefended CG 2 runby target
  ;; ---------------------------------------------------------------------------
  (test-case "W57-P0-2: Outnumbered <0.55x 'main-army under 'macro, 'defend, and 'attack postures on >=2 bases cleanly disengages behind intact inner base"
    (for ([post (in-list '(macro defend attack))])
      (define reg-u57 (make-squad-registry))
      ;; 3 grounded Terran TownHalls: Main @(32, 32), Nat @(54, 32), 3rd @(32, 54)
      (define t-ths-u57
        (list (mk-bldg 'orbital-command 32.0 32.0 #:hp 1500.0 #:sh 0.0)
              (mk-bldg 'orbital-command 54.0 32.0 #:hp 1500.0 #:sh 0.0)
              (mk-bldg 'orbital-command 32.0 54.0 #:hp 1500.0 #:sh 0.0)))
      ;; Outnumbered 10-Marine 'main-army (500v) under active combat at @(85, 75) vs huge enemy army (20 Stalkers + 4 Immortals = 4600v -> 0.11x < 0.55x!)
      (define allies-u57 (mk-many 'marine 10 85.0 75.0 1.5))
      (for ([u (in-list allies-u57)]) (hash-set! (squad-registry-tag-owner reg-u57) (hash-ref u 'id) 'main-army))
      (define msq-u57 (hash-ref (squad-registry-squads reg-u57) 'main-army))
      (set-squad-record-state! msq-u57 'commit)
      (set-squad-record-state-entered-frame! msq-u57 12000)
      (define enemies-u57
        (append (mk-many 'stalker 20 95.0 75.0 2.0)
                (mk-many 'immortal 4 95.0 73.0 1.5)))
      (define intent-u57
        (make-default-macro-tactical-intent
         #:posture post
         #:primary-objective-xy '(150.0 . 150.0)
         #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0) (32.0 . 54.0))))
      (define fp-u57
        (build-frame-perception 12060 (append (mk-many 'scv 48 34.0 34.0 2.0) allies-u57)
                                t-ths-u57 enemies-u57 '()
                                #:supply-used 58 #:supply-cap 90 #:race 'Terran))
      (define-values (svs-u57 _ndu _hbu) (step-squad-registry! reg-u57 fp-u57 #f intent-u57))
      (define msv-u57 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-u57))
      (check-not-false msv-u57 (format "W57-P0-2 (~a): 'main-army view exists" post))
      (check-equal? (squad-view-state msv-u57) 'retreat
                    (format "W57-P0-2 (~a): Outnumbered <0.55x 'main-army on >=2 bases cleanly transitions to 'retreat" post))
      (check-true (< (squad-record-anchor-x msq-u57) 65.0)
                  (format "W57-P0-2 (~a): Retreat anchor pulls behind intact inner base (<65.0), not drip-feeding at @(85, 75)" post)))

    ;; Negative guard: single final grounded TH (cnt=1) breached <=10t STILL fights ('commit)
    (define reg-last57 (make-squad-registry))
    (define t-th-1 (list (mk-bldg 'orbital-command 32.0 32.0 #:hp 1500.0 #:sh 0.0)))
    (define allies-last (mk-many 'marine 10 34.0 34.0 1.5))
    (for ([u (in-list allies-last)]) (hash-set! (squad-registry-tag-owner reg-last57) (hash-ref u 'id) 'main-army))
    (set-squad-record-state! (hash-ref (squad-registry-squads reg-last57) 'main-army) 'commit)
    (define enemies-last (append (mk-many 'stalker 18 37.0 36.0 1.5) (mk-many 'immortal 3 38.0 37.0 1.0)))
    (define fp-last57
      (build-frame-perception 12100 (append (mk-many 'scv 16 32.0 34.0 1.5) allies-last)
                              t-th-1 enemies-last '()
                              #:supply-used 26 #:supply-cap 40 #:race 'Terran))
    (define-values (svs-last _ndl _hbl)
      (step-squad-registry! reg-last57 fp-last57 #f
                            (make-default-macro-tactical-intent
                             #:posture 'macro
                             #:defend-bases-xy '((32.0 . 32.0)))))
    (define def-last
      (or (findf (lambda (sv) (eq? (squad-view-id sv) 'home-defense)) svs-last)
          (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-last)))
    (check-equal? (squad-view-state def-last) 'commit
                  "W57-P0-2 negative guard: Final grounded TH (cnt=1) breached <=10t MUST still fight ('commit)"))

  (test-case "W57-P0-1 (registry): Small <12 Viking pack holds >=16t standoff vs 4 Tempests (0 Cannons) instead of drip-feeding"
    (define reg-vk-r (make-squad-registry))
    (define t-ths-vk (list (mk-bldg 'orbital-command 32.0 32.0 #:hp 1500.0 #:sh 0.0)
                           (mk-bldg 'orbital-command 54.0 32.0 #:hp 1500.0 #:sh 0.0)))
    (define vks-6 (for/list ([i (in-range 6)])
                    (mk-unit 'viking-fighter 78.0 (+ 78.0 (* 0.6 i)) #:flying? #t)))
    (for ([u (in-list vks-6)]) (hash-set! (squad-registry-tag-owner reg-vk-r) (hash-ref u 'id) 'main-army))
    (define msq-vk (hash-ref (squad-registry-squads reg-vk-r) 'main-army))
    (set-squad-record-state! msq-vk 'commit)
    (set-squad-record-state-entered-frame! msq-vk 18000)
    (define e-temps-4 (for/list ([i (in-range 4)])
                        (mk-unit 'tempest 95.0 (+ 78.0 (* 1.0 i)) #:flying? #t)))
    (define fp-vk-r
      (build-frame-perception 18060 (append (mk-many 'scv 44 34.0 34.0 2.0) vks-6)
                              t-ths-vk e-temps-4 '() #:supply-used 56 #:supply-cap 90 #:race 'Terran))
    (define-values (svs-vk-r _ndv _hbv)
      (step-squad-registry! reg-vk-r fp-vk-r #f
                            (make-default-macro-tactical-intent
                             #:posture 'attack
                             #:primary-objective-xy '(95.0 . 80.0)
                             #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0)))))
    (define msv-vk (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-vk-r))
    (check-true (not (not (memq (squad-view-state msv-vk) '(stage retreat))))
                "W57-P0-1: 6 outnumbered Vikings hold 'stage/'retreat vs 4 Tempests (0 Cannons), never drip-feeding in 'commit")
    (check-true (>= (sim-verdict-standoff-radius (squad-view-verdict msv-vk)) 16.0)
                "W57-P0-1: Viking standoff radius is >=16.0t outside 14.0t Tempest range"))

  (test-case "W57-P1-5: >=5.0x overwhelming army (<12 vis enemy sup) triggers winning-endgame-sweep-active? AND CG 2 picks undefended outer expansion"
    ;; Part A: >=80-sup allied army with 1 stray visible Marine + 1 SCV (<12 vis combat sup, >=5.0x value ratio)
    ;; activates winning-endgame-sweep-active? after >=448f (20s) and forces 'commit!
    (define reg-sw57 (make-squad-registry))
    (define t-ths-sw (list (mk-bldg 'orbital-command 32.0 32.0 #:hp 1500.0 #:sh 0.0)
                           (mk-bldg 'orbital-command 54.0 32.0 #:hp 1500.0 #:sh 0.0)))
    (define army-84
      (append (mk-many 'siege-tank 14 70.0 70.0 2.5) ; 42 sup
              (mk-many 'marine 30 72.0 72.0 2.5)     ; 30 sup
              (mk-many 'marauder 6 71.0 71.0 2.0)))  ; 12 sup -> 84 sup (>=80), >5000v!
    (for ([u (in-list army-84)]) (hash-set! (squad-registry-tag-owner reg-sw57) (hash-ref u 'id) 'main-army))
    (define stray-enemy (list (mk-unit 'marine 140.0 140.0)
                              (mk-unit 'scv 142.0 140.0))) ; 1.0 vis combat sup < 12.0, ~50v (<< 5000/5)
    (define stale-owm (mk-owm-summary 35000 'Terran 40.0 2500.0 (hasheq 'orbital-command 4 'barracks 4) 4))
    (define intent-sw57
      (make-default-macro-tactical-intent
       #:posture 'macro
       #:primary-objective-xy '(150.0 . 150.0)
       #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
    ;; Tick 1 (f=35000): starts overwhelming-sweep timer
    (step-squad-registry! reg-sw57
                          (build-frame-perception 35000 (append (mk-many 'scv 50 34.0 34.0 2.0) army-84)
                                                  t-ths-sw stray-enemy '()
                                                  #:supply-used 134 #:supply-cap 200 #:race 'Terran)
                          stale-owm intent-sw57)
    ;; Tick 2 (f=35460, +460f >= 448f = 20s): winning-endgame-sweep-active? activates EVEN WITH 1 stray Marine + 1 SCV visible!
    (define-values (svs-sw57 _ndsw _hbsw)
      (step-squad-registry! reg-sw57
                            (build-frame-perception 35460 (append (mk-many 'scv 50 34.0 34.0 2.0) army-84)
                                                    t-ths-sw stray-enemy '()
                                                    #:supply-used 134 #:supply-cap 200 #:race 'Terran)
                            stale-owm intent-sw57))
    (define tmeta-sw57 (hash-ref (squad-registry-tether-map reg-sw57) 0 (hasheq)))
    (check-true (hash-ref tmeta-sw57 'winning-endgame-sweep-active? #f)
                "W57-P1-5: >=5.0x overwhelming >=80-sup army (<12 vis enemy sup) activates winning-endgame-sweep-active? despite 1 stray Marine+SCV")
    (define msv-sw57 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-sw57))
    (check-equal? (squad-view-state msv-sw57) 'commit
                  "W57-P1-5: Overwhelming sweep forces 'main-army into 'commit to close out game")

    ;; Part B: CG 2 counter-harass (midgame-runby-target-xy) picks undefended outer expansion (0 static def & >=18t from enemy army)
    ;; over a defended 3rd base with Photon Cannons + main enemy army!
    (define reg-cg2 (make-squad-registry))
    (define p-ths-cg2 (list (mk-bldg 'nexus 32.0 32.0 #:hp 1000.0 #:sh 1000.0)
                            (mk-bldg 'nexus 52.0 32.0 #:hp 1000.0 #:sh 1000.0)
                            (mk-bldg 'nexus 32.0 62.0 #:hp 1000.0 #:sh 1000.0)))
    (define p-army-cg2
      (append (mk-many 'stalker 18 62.0 38.0 2.0) ; 36 sup
              (mk-many 'zealot 8 65.0 39.0 1.5))) ; 16 sup -> 52 sup (>=48)
    (for ([u (in-list p-army-cg2)]) (hash-set! (squad-registry-tag-owner reg-cg2) (hash-ref u 'id) 'main-army))
    ;; Enemy Main @(155, 155), defended 3rd @(120, 150) with 2 Photon Cannons + enemy army @(120, 145),
    ;; AND undefended 4th outer expansion @(150, 95) with 0 static defense and >55t from enemy army!
    (define e-bldgs-cg2
      (list (mk-bldg 'nexus 155.0 155.0 #:hp 1000.0 #:sh 1000.0)
            (mk-bldg 'nexus 120.0 150.0 #:hp 1000.0 #:sh 1000.0)
            (mk-bldg 'photon-cannon 120.0 148.0 #:hp 150.0 #:sh 150.0)
            (mk-bldg 'photon-cannon 122.0 150.0 #:hp 150.0 #:sh 150.0)
            (mk-bldg 'nexus 150.0 95.0 #:hp 1000.0 #:sh 1000.0)))
    (define e-units-cg2
      (append (mk-many 'stalker 10 120.0 145.0 2.0) ; main enemy army guarding 3rd @(120, 150)
              (mk-many 'probe 8 150.0 93.0 1.5)))   ; undefended workers at outer 4th @(150, 95)
    (define owm-cg2 (mk-owm-summary 18816 'Protoss 20.0 1750.0 (hasheq 'nexus 3 'gateway 6) 3))
    (define intent-cg2
      (make-default-macro-tactical-intent
       #:posture 'macro
       #:harass-enabled? #t
       #:primary-objective-xy '(155.0 . 155.0)
       #:defend-bases-xy '((32.0 . 32.0) (52.0 . 32.0) (32.0 . 62.0))))
    (define-values (svs-cg2 _ndcg _hbcg)
      (step-squad-registry! reg-cg2
                            (build-frame-perception 18816 (append (mk-many 'probe 66 34.0 34.0 2.5) p-army-cg2)
                                                    p-ths-cg2 e-units-cg2 e-bldgs-cg2
                                                    #:supply-used 118 #:supply-cap 160 #:race 'Protoss)
                            owm-cg2 intent-cg2))
    (define hp-cg2 (findf (lambda (sv) (eq? (squad-view-id sv) 'harass-prong-a)) svs-cg2))
    (check-not-false hp-cg2 "W57-P1-5: CG 2 counter-harass prong detaches cleanly")
    (define hsq-cg2 (hash-ref (squad-registry-squads reg-cg2) 'harass-prong-a))
    (define ox-cg2 (squad-record-objective-x hsq-cg2))
    (define oy-cg2 (squad-record-objective-y hsq-cg2))
    (check-true (< (sqrt (+ (sqr (- ox-cg2 150.0)) (sqr (- oy-cg2 95.0)))) 10.0)
                (format "W57-P1-5: CG 2 counter-harass targets undefended 4th @(150, 95) (got ~a, ~a), NOT Cannon/army-defended 3rd @(120, 150)"
                        ox-cg2 oy-cg2)))

  ;; ---------------------------------------------------------------------------
  ;; 29. Wave 58 Lane 2 (W58-P0-2A, W58-P0-3A):
  ;;     - Zerg Corruptor capital-air muster standoff in squad-registry
  ;;     - Close live W57 pos_ret=0 disengage bypasses (<0.48x sim override,
  ;;       hd-has-leased-workers? main-army carveout, muster-10t shift behind Main)
  ;; ---------------------------------------------------------------------------
  (test-case "W58-P0-2A (registry): Outnumbered Zerg Corruptor pack (<12) holds >=16.5t standoff vs >=3 BCs; >=12 unlocks commit"
    (define reg-cr (make-squad-registry))
    (define z-ths-cr (list (mk-bldg 'hive 32.0 32.0 #:hp 2500.0 #:sh 0.0)
                           (mk-bldg 'hatchery 54.0 32.0 #:hp 1500.0 #:sh 0.0)))
    (define corrs-6 (for/list ([i (in-range 6)])
                      (mk-unit 'corruptor 78.0 (+ 78.0 (* 0.6 i)) #:flying? #t)))
    (define bcs-4 (for/list ([i (in-range 4)])
                    (mk-unit 'battlecruiser 95.0 (+ 78.0 (* 1.0 i)) #:flying? #t)))
    (for ([u (in-list corrs-6)]) (hash-set! (squad-registry-tag-owner reg-cr) (hash-ref u 'id) 'main-army))
    (define-values (svs-cr _ndcr _hbcr)
      (step-squad-registry! reg-cr
                            (build-frame-perception 17000 (append (mk-many 'drone 55 34.0 34.0 2.5) corrs-6)
                                                    z-ths-cr bcs-4 '()
                                                    #:supply-used 67 #:supply-cap 110 #:race 'Zerg)
                            #f
                            (make-default-macro-tactical-intent
                             #:posture 'attack
                             #:primary-objective-xy '(95.0 . 80.0)
                             #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0)))))
    (define msv-cr (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-cr))
    (check-true (and msv-cr (not (not (memq (squad-view-state msv-cr) '(stage retreat)))))
                "W58-P0-2A: 6 outnumbered Corruptors hold 'stage/'retreat vs 4 BCs instead of drip-feeding in 'commit"))

  (test-case "W58-P0-3A: Close all 3 live W57 pos_ret=0 disengage bypasses (<0.48x sim override, leased-workers carveout, muster-10t Main shift)"
    ;; (a) <0.48x raw value deficit overrides optimistic Immortal/Zealot sim-trade-ratio >=0.72 vs 37 Roaches (#5187317)
    (define reg-ov (make-squad-registry))
    (define p-ths-ov (list (mk-bldg 'nexus 32.0 32.0 #:hp 1000.0 #:sh 1000.0)
                           (mk-bldg 'nexus 54.0 32.0 #:hp 1000.0 #:sh 1000.0)
                           (mk-bldg 'nexus 32.0 54.0 #:hp 1000.0 #:sh 1000.0)))
    (define p-small (append (mk-many 'immortal 3 92.0 75.0 1.0)
                            (mk-many 'stalker 2 91.5 75.5 1.0))) ; 1475v vs 37 Roaches = 3700v (~0.40x < 0.48x!)
    (define e-roaches-37 (mk-many 'roach 37 99.0 75.0 2.8))
    (for ([u (in-list p-small)]) (hash-set! (squad-registry-tag-owner reg-ov) (hash-ref u 'id) 'main-army))
    ;; Also lease 4 Probes to 'home-defense to verify hd-has-leased-workers? never blocks 'main-army disengage!
    (define pulled-probes (mk-many 'probe 4 53.0 32.0 0.8))
    (for ([u (in-list pulled-probes)]) (hash-set! (squad-registry-tag-owner reg-ov) (hash-ref u 'id) 'home-defense))
    (define msq-ov (hash-ref (squad-registry-squads reg-ov) 'main-army))
    (set-squad-record-state! msq-ov 'commit)
    (set-squad-record-state-entered-frame! msq-ov 9000)
    (define-values (svs-ov _ndov _hbov)
      (step-squad-registry! reg-ov
                            (build-frame-perception 9060 (append (mk-many 'probe 40 34.0 34.0 2.5) pulled-probes p-small)
                                                    p-ths-ov e-roaches-37 '()
                                                    #:supply-used 60 #:supply-cap 90 #:race 'Protoss)
                            #f
                            (make-default-macro-tactical-intent
                             #:posture 'macro
                             #:primary-objective-xy '(150.0 . 150.0)
                             #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0) (32.0 . 54.0)))))
    (define msv-ov (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-ov))
    (check-not-false msv-ov)
    (check-equal? (squad-view-state msv-ov) 'retreat
                  "W58-P0-3A: <0.48x Immortal+Stalker force vs 37 Roaches retreats despite optimistic sim & leased home-defense workers")

    ;; (b) Squad sitting <=10t from Natural muster anchor while taking close enemy fire (<=14t) shifts rear muster
    ;; behind intact inner Main TH @(32, 32) and stays 'retreat instead of dropping to 'stage; 180f cap still exits!
    (define reg-sh (make-squad-registry))
    (define z-ths-sh (list (mk-bldg 'hive 32.0 32.0 #:hp 2500.0 #:sh 0.0)
                           (mk-bldg 'hatchery 54.0 32.0 #:hp 1500.0 #:sh 0.0)))
    (define z-sub-sh (mk-many 'roach 8 53.0 32.0 1.2)) ; sitting at Natural @(53, 32)
    (define e-stks-sh (mk-many 'stalker 24 64.0 32.0 2.0)) ; 11.0t <= 14.0t close fire, 800v vs 4200v (0.19x!)
    (for ([u (in-list z-sub-sh)]) (hash-set! (squad-registry-tag-owner reg-sh) (hash-ref u 'id) 'home-defense))
    (define hsq-sh (hash-ref (squad-registry-squads reg-sh) 'home-defense))
    (set-squad-record-state! hsq-sh 'commit)
    (set-squad-record-state-entered-frame! hsq-sh 12000)
    (define intent-sh (make-default-macro-tactical-intent
                       #:posture 'macro
                       #:primary-objective-xy '(150.0 . 150.0)
                       #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
    (define-values (svs-sh1 _ndsh1 _hbsh1)
      (step-squad-registry! reg-sh
                            (build-frame-perception 12040 (append (mk-many 'drone 40 34.0 34.0 2.5) z-sub-sh)
                                                    z-ths-sh e-stks-sh '()
                                                    #:supply-used 56 #:supply-cap 90 #:race 'Zerg)
                            #f intent-sh))
    (define msv-sh1 (findf (lambda (sv) (eq? (squad-view-id sv) 'home-defense)) svs-sh1))
    (check-not-false msv-sh1)
    (check-equal? (squad-view-state msv-sh1) 'retreat
                  "W58-P0-3A: Outnumbered squad at Natural taking <=14t enemy fire shifts behind Main TH in 'retreat (not 'stage)")
    (check-true (< (squad-record-anchor-x hsq-sh) 32.0)
                "W58-P0-3A: Shifted rear muster anchor sits behind intact inner Main TH (x < 32.0)")
    ;; After >=180f OWN_BASE_RETREAT dwell, cap exits 'retreat -> 'stage cleanly
    (define-values (svs-sh2 _ndsh2 _hbsh2)
      (step-squad-registry! reg-sh
                            (build-frame-perception 12260 (append (mk-many 'drone 40 34.0 34.0 2.5) z-sub-sh)
                                                    z-ths-sh e-stks-sh '()
                                                    #:supply-used 56 #:supply-cap 90 #:race 'Zerg)
                            #f intent-sh))
    (define msv-sh2 (findf (lambda (sv) (eq? (squad-view-id sv) 'home-defense)) svs-sh2))
    (check-not-false msv-sh2)
    (check-equal? (squad-view-state msv-sh2) 'stage
                  "W58-P0-3A: Preserves 180f OWN_BASE_RETREAT dwell cap cleanly"))

  ;; ---------------------------------------------------------------------------
  ;; 30. Wave 59 Phase 2 Lane 1 (W59-P0-1A, W59-P0-1B, W59-P0-1C):
  ;;     - W59-P0-1A: Zerg Roach/Ling & pure Roach CG 2 outer-base runbys
  ;;     - W59-P0-1B: Terran active CG 9 recon scout (Reaper <6:00, Hellion/2nd+ Viking >=6:00)
  ;;     - W59-P0-1C: Pooled-28t OWN_TERR_RETREAT guard & 3.0x 1-base closeout sweep past 20:00
  ;; ---------------------------------------------------------------------------
  (test-case "W59-P0-1A: Zerg Roach/Ling and pure Roach armies detach CG 2 outer runbys targeting undefended enemy expansions"
    ;; (a) Pure Roach/Hydra (0 Zerglings) at 14:00 detaches 4 Roaches (8 sup) onto undefended outer 4th
    (define reg-zr (make-squad-registry))
    (define z-ths-zr (list (mk-bldg 'hive 32.0 32.0 #:hp 2500.0 #:sh 0.0)
                           (mk-bldg 'hatchery 52.0 32.0 #:hp 1500.0 #:sh 0.0)
                           (mk-bldg 'hatchery 32.0 62.0 #:hp 1500.0 #:sh 0.0)))
    (define z-army-zr (append (mk-many 'hydralisk 10 60.0 38.0 2.0) ; 20 sup
                              (mk-many 'roach 16 64.0 39.0 2.0)))   ; 32 sup -> 52 sup, 0 Zerglings!
    (for ([u (in-list z-army-zr)]) (hash-set! (squad-registry-tag-owner reg-zr) (hash-ref u 'id) 'main-army))
    (define e-bldgs-zr (list (mk-bldg 'nexus 155.0 155.0 #:hp 1000.0 #:sh 1000.0)
                             (mk-bldg 'nexus 120.0 150.0 #:hp 1000.0 #:sh 1000.0)
                             (mk-bldg 'photon-cannon 122.0 148.0 #:hp 150.0 #:sh 150.0)
                             (mk-bldg 'nexus 150.0 95.0 #:hp 1000.0 #:sh 1000.0)))
    (define e-units-zr (append (mk-many 'stalker 12 120.0 145.0 2.0)
                               (mk-many 'probe 12 152.0 95.0 1.5)))
    (define owm-zr (make-opponent-world-model 'Protoss))
    (set-opponent-world-model-last-summary! owm-zr (mk-owm-summary 18816 'Protoss 66.0 2400.0 (hasheq 'nexus 3) 3))
    (define intent-zr
      (make-default-macro-tactical-intent #:posture 'macro #:harass-enabled? #t
                                          #:primary-objective-xy '(155.0 . 155.0)
                                          #:defend-bases-xy '((32.0 . 32.0) (52.0 . 32.0) (32.0 . 62.0))))
    (define-values (svs-zr _ndzr _hbzr)
      (step-squad-registry! reg-zr
                            (build-frame-perception 18816 (append (mk-many 'drone 66 34.0 34.0 2.5) z-army-zr)
                                                    z-ths-zr e-units-zr e-bldgs-zr
                                                    #:supply-used 118 #:supply-cap 160 #:race 'Zerg)
                            owm-zr intent-zr))
    (define hp-zr (findf (lambda (sv) (eq? (squad-view-id sv) 'harass-prong-a)) svs-zr))
    (check-not-false hp-zr "W59-P0-1A: Pure Roach/Hydra Zerg (0 Lings) detaches CG 2 Roach runby prong")
    (check-true (>= (length (squad-view-unit-tags hp-zr)) 4) "W59-P0-1A: Roach runby cohort has >=4 units (FP-8b compliant)")
    (define hsq-zr (hash-ref (squad-registry-squads reg-zr) 'harass-prong-a))
    (check-true (< (dist2d (squad-record-objective-x hsq-zr) (squad-record-objective-y hsq-zr) 150.0 95.0) 10.0)
                "W59-P0-1A: Zerg Roach runby targets undefended outer 4th @(150, 95)")
    ;; (b) Midgame (7:00) mixed 6 Lings (3 sup < 4 sup solo) + 16 Roaches detaches Roach+Ling runby
    (define reg-zm (make-squad-registry))
    (define z-army-zm (append (mk-many 'zergling 6 65.0 39.0 1.2) ; 3 sup
                              (mk-many 'roach 16 63.0 39.0 2.0))) ; 32 sup -> 35 sup (>=34 midgame)
    (for ([u (in-list z-army-zm)]) (hash-set! (squad-registry-tag-owner reg-zm) (hash-ref u 'id) 'main-army))
    (define-values (svs-zm _ndzm _hbzm)
      (step-squad-registry! reg-zm
                            (build-frame-perception 9408 (append (mk-many 'drone 52 34.0 34.0 2.5) z-army-zm)
                                                    z-ths-zr e-units-zr e-bldgs-zr
                                                    #:supply-used 87 #:supply-cap 120 #:race 'Zerg)
                            owm-zr intent-zr))
    (define hp-zm (findf (lambda (sv) (eq? (squad-view-id sv) 'harass-prong-a)) svs-zm))
    (check-not-false hp-zm "W59-P0-1A: Midgame mixed Ling+Roach Zerg detaches CG 2 runby cleanly")
    (check-true (>= (length (squad-view-unit-tags hp-zm)) 4) "W59-P0-1A: Midgame mixed runby has >=4 units"))

  (test-case "W59-P0-1B: Terran assigns active CG 9 recon scout (Reaper <6:00, Hellion/2nd+ Viking >=6:00) with AA & sole-unit guards"
    (define t-ths-rc (list (mk-bldg 'orbital-command 32.0 32.0 #:hp 1500.0 #:sh 0.0)
                           (mk-bldg 'orbital-command 54.0 32.0 #:hp 1500.0 #:sh 0.0)))
    (define intent-rc
      (make-default-macro-tactical-intent #:posture 'macro #:harass-enabled? #t
                                          #:primary-objective-xy '(150.0 . 150.0)
                                          #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
    (define (mk-stale-owm f-now f-seen)
      (define owm0 (make-opponent-world-model 'Zerg))
      (hash-set! (opponent-world-model-known-bldgs owm0) 9901
                 (tracked-enemy-bldg 9901 'hatchery 'hatchery 150.0 150.0 1500.0 1.0 0 0 0 #t #f f-seen f-seen 0))
      (set-opponent-world-model-last-summary! owm0 (mk-owm-summary f-now 'Zerg 40.0 1200.0 (hasheq 'hatchery 2) 2))
      owm0)
    ;; (a) <6:00 (f=4500) with stale OWM (>=25s) + Reaper + 4 Marines -> Reaper enters 'recon-scout (CG 9)
    (define reg-r1 (make-squad-registry))
    (define rep-u (mk-unit 'reaper 50.0 34.0))
    (define rep-tag (hash-ref rep-u 'id))
    (step-squad-registry! reg-r1
                          (build-frame-perception 4500 (cons rep-u (mk-many 'marine 4 46.0 32.0 1.2))
                                                  t-ths-rc '() '() #:supply-used 28 #:supply-cap 46 #:race 'Terran)
                          (mk-stale-owm 4500 3800) intent-rc)
    (check-equal? (squad-registry-owner-of reg-r1 rep-tag) 'recon-scout
                  "W59-P0-1B: <6:00 Terran Reaper enters 'recon-scout when OWM stale >=25s and not sole combat unit")
    ;; (b) Sole early combat unit (1 Reaper, 0 Marines) OR acute home-breach MUST NOT enter 'recon-scout
    (define reg-rsole (make-squad-registry))
    (step-squad-registry! reg-rsole
                          (build-frame-perception 4500 (list rep-u) t-ths-rc '() '()
                                                  #:supply-used 20 #:supply-cap 31 #:race 'Terran)
                          (mk-stale-owm 4500 3800) intent-rc)
    (check-not-equal? (squad-registry-owner-of reg-rsole rep-tag) 'recon-scout
                      "W59-P0-1B guard: Sole early combat unit never pulled into 'recon-scout")
    ;; (c) >=6:00 (f=10000) with 2 Hellions + Marines -> 1 Hellion enters 'recon-scout
    (define reg-r2 (make-squad-registry))
    (define h1 (mk-unit 'hellion 52.0 34.0))
    (define h2 (mk-unit 'hellion 53.0 34.0))
    (step-squad-registry! reg-r2
                          (build-frame-perception 10000 (append (list h1 h2) (mk-many 'marine 10 46.0 32.0 1.5))
                                                  t-ths-rc '() '() #:supply-used 62 #:supply-cap 90 #:race 'Terran)
                          (mk-stale-owm 10000 9200) intent-rc)
    (check-equal? (length (squad-registry-tags-for reg-r2 'recon-scout)) 1
                  "W59-P0-1B: >=6:00 Terran assigns exactly 1 Hellion to 'recon-scout")
    ;; (d) >=6:00 (0 Hellions): 1 Viking stays in army (<10 Marines -> 0 recon; >=10 Marines -> spare Marine, NOT sole Viking!)
    (define reg-v1 (make-squad-registry))
    (define v1 (mk-unit 'viking-fighter 52.0 34.0 #:flying? #t))
    (define v2 (mk-unit 'viking-fighter 54.0 34.0 #:flying? #t))
    (step-squad-registry! reg-v1
                          (build-frame-perception 10000 (cons v1 (mk-many 'marine 6 46.0 32.0 1.5))
                                                  t-ths-rc '() '() #:supply-used 56 #:supply-cap 90 #:race 'Terran)
                          (mk-stale-owm 10000 9200) intent-rc)
    (check-equal? (squad-registry-tags-for reg-v1 'recon-scout) '()
                  "W59-P0-1B guard: Sole Viking-Fighter is NOT pulled into 'recon-scout when <10 Marines")
    (define reg-v2 (make-squad-registry))
    (step-squad-registry! reg-v2
                          (build-frame-perception 10000 (append (list v1 v2) (mk-many 'marine 10 46.0 32.0 1.5))
                                                  t-ths-rc '() '() #:supply-used 62 #:supply-cap 90 #:race 'Terran)
                          (mk-stale-owm 10000 9200) intent-rc)
    (check-equal? (squad-registry-tags-for reg-v2 'recon-scout) (list (hash-ref v2 'id))
                  "W59-P0-1B: 2nd+ Viking-Fighter enters 'recon-scout when clear of local air-AA")
    (define reg-vaa (make-squad-registry))
    (step-squad-registry! reg-vaa
                          (build-frame-perception 10000 (append (list v1 v2) (mk-many 'marine 10 46.0 32.0 1.5))
                                                  t-ths-rc (list (mk-unit 'corruptor 70.0 34.0 #:flying? #t)) '()
                                                  #:supply-used 62 #:supply-cap 90 #:race 'Terran)
                          (mk-stale-owm 10000 9200) intent-rc)
    (check-equal? (squad-registry-tags-for reg-vaa 'recon-scout) '()
                  "W59-P0-1B air-AA guard: 2nd Viking-Fighter stays out of 'recon-scout when enemy Corruptor is within 24t"))

  (test-case "W59-P0-1C (1): Pooled-28t >=0.85x allied value suppresses 'main-army OWN_TERR_RETREAT while preserving <0.48x/<0.55x retreats"
    (define p-ths-ot (list (mk-bldg 'nexus 32.0 32.0 #:hp 1000.0 #:sh 1000.0)
                           (mk-bldg 'nexus 54.0 32.0 #:hp 1000.0 #:sh 1000.0)
                           (mk-bldg 'nexus 32.0 54.0 #:hp 1000.0 #:sh 1000.0)))
    (define intent-ot
      (make-default-macro-tactical-intent #:posture 'macro #:harass-enabled? #f
                                          #:primary-objective-xy '(150.0 . 150.0)
                                          #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0) (32.0 . 54.0))))
    ;; (a) Main-army slice (4 Stalkers = 700v) inside own-terr @(86, 32) (32t <=38t from Nat @(54, 32)) vs 16 Roaches (1600v = 0.44x narrow),
    ;;     BUT pooled allies (8 Stalkers + 2 Immortals = 2150v) sit 16t away @(70, 32) -> pooled 28t = 2850/1600 = 1.78x >= 0.85x!
    (define reg-pool (make-squad-registry))
    (define ma-slice (mk-many 'stalker 4 86.0 32.0 1.2))
    (define hd-pool (append (mk-many 'stalker 8 70.0 32.0 1.5) (mk-many 'immortal 2 69.0 33.0 1.0)))
    (for ([u (in-list ma-slice)]) (hash-set! (squad-registry-tag-owner reg-pool) (hash-ref u 'id) 'main-army))
    (for ([u (in-list hd-pool)]) (hash-set! (squad-registry-tag-owner reg-pool) (hash-ref u 'id) 'reinforce-staging))
    (define msq-pool (hash-ref (squad-registry-squads reg-pool) 'main-army))
    (set-squad-record-state! msq-pool 'commit)
    (set-squad-record-state-entered-frame! msq-pool 11000)
    (define e-r16 (mk-many 'roach 16 93.0 32.0 1.8))
    (define-values (svs-pool _ndp _hbp)
      (step-squad-registry! reg-pool
                            (build-frame-perception 11060 (append (mk-many 'probe 44 34.0 34.0 2.5) ma-slice hd-pool)
                                                    p-ths-ot e-r16 '() #:supply-used 76 #:supply-cap 120 #:race 'Protoss)
                            #f intent-ot))
    (define msv-pool (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-pool))
    (check-not-false msv-pool)
    (check-not-equal? (squad-view-state msv-pool) 'retreat
                      "W59-P0-1C: Pooled 28t >=0.85x allied combat value suppresses 'main-army OWN_TERR_RETREAT oscillation")
    ;; (b) Negative guard: Without pooled 28t allies (genuine 0.44x < 0.48x outnumbered!), 'main-army MUST still retreat!
    (define reg-out (make-squad-registry))
    (for ([u (in-list ma-slice)]) (hash-set! (squad-registry-tag-owner reg-out) (hash-ref u 'id) 'main-army))
    (define msq-out (hash-ref (squad-registry-squads reg-out) 'main-army))
    (set-squad-record-state! msq-out 'commit)
    (set-squad-record-state-entered-frame! msq-out 11000)
    (define-values (svs-out _ndo _hbo)
      (step-squad-registry! reg-out
                            (build-frame-perception 11060 (append (mk-many 'probe 44 34.0 34.0 2.5) ma-slice)
                                                    p-ths-ot e-r16 '() #:supply-used 52 #:supply-cap 90 #:race 'Protoss)
                            #f intent-ot))
    (define msv-out (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-out))
    (check-not-false msv-out)
    (check-equal? (squad-view-state msv-out) 'retreat
                  "W59-P0-1C negative guard: Genuine <0.48x outnumbered 'main-army with no pooled 28t allies still retreats"))

  (test-case "W59-P0-1C (2): Past 20:00 (26880f) vs <=1-base enemy lowers overwhelming sweep ratio from 5.0x to 3.0x"
    (define t-ths-co (list (mk-bldg 'orbital-command 32.0 32.0 #:hp 1500.0 #:sh 0.0)
                           (mk-bldg 'orbital-command 54.0 32.0 #:hp 1500.0 #:sh 0.0)))
    (define army-86 (append (mk-many 'siege-tank 14 70.0 70.0 2.5) ; 42 sup, 3850v
                            (mk-many 'marine 32 72.0 72.0 2.5)     ; 32 sup, 1600v
                            (mk-many 'marauder 6 71.0 71.0 2.0)))  ; 12 sup, 750v -> 86 sup, ~6200v (or >6200v)
    (define e-1base-turt (append (mk-many 'siege-tank-sieged 4 148.0 148.0 2.0) ; 12 sup, 1100v
                                 (mk-many 'marine 12 146.0 148.0 2.0)))         ; 12 sup, 600v -> 24 sup, 1700v (~3.65x >= 3.0x, < 5.0x!)
    (define e-th-1 (list (mk-bldg 'orbital-command 150.0 150.0 #:hp 1500.0 #:sh 0.0)))
    (define e-th-2 (list (mk-bldg 'orbital-command 150.0 150.0 #:hp 1500.0 #:sh 0.0)
                         (mk-bldg 'orbital-command 125.0 150.0 #:hp 1500.0 #:sh 0.0)))
    (define intent-co
      (make-default-macro-tactical-intent #:posture 'macro #:primary-objective-xy '(150.0 . 150.0)
                                          #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
    ;; (a) Past 20:00 (30000 -> 30460) vs 1-base turtle at ~3.65x (>=3.0x, <5.0x) activates winning-endgame-sweep-active?
    (define reg-1b (make-squad-registry))
    (for ([u (in-list army-86)]) (hash-set! (squad-registry-tag-owner reg-1b) (hash-ref u 'id) 'main-army))
    (define owm-1b (struct-copy opponent-world-summary (mk-owm-summary 30000 'Terran 18.0 1700.0 (hasheq 'orbital-command 1) 1) [confirmed-bases 1]))
    (step-squad-registry! reg-1b
                          (build-frame-perception 30000 (append (mk-many 'scv 50 34.0 34.0 2.0) army-86)
                                                  t-ths-co e-1base-turt e-th-1 #:supply-used 136 #:supply-cap 200 #:race 'Terran)
                          owm-1b intent-co)
    (define-values (svs-1b _nd1b _hb1b)
      (step-squad-registry! reg-1b
                            (build-frame-perception 30460 (append (mk-many 'scv 50 34.0 34.0 2.0) army-86)
                                                    t-ths-co e-1base-turt e-th-1 #:supply-used 136 #:supply-cap 200 #:race 'Terran)
                            owm-1b intent-co))
    (define tmeta-1b (hash-ref (squad-registry-tether-map reg-1b) 0 (hasheq)))
    (check-true (hash-ref tmeta-1b 'winning-endgame-sweep-active? #f)
                "W59-P0-1C: Past 20:00 vs 1-base turtle at 3.65x (>=3.0x) activates winning-endgame-sweep-active?")
    (define msv-1b (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-1b))
    (check-equal? (squad-view-state msv-1b) 'commit "W59-P0-1C: 3.0x 1-base closeout sweep forces 'main-army into 'commit")
    ;; (b) Negative guard: Enemy with 2 active bases at same 3.65x (<5.0x) does NOT trigger 1-base sweep!
    (define reg-2b (make-squad-registry))
    (for ([u (in-list army-86)]) (hash-set! (squad-registry-tag-owner reg-2b) (hash-ref u 'id) 'main-army))
    (define owm-2b (struct-copy opponent-world-summary (mk-owm-summary 30000 'Terran 36.0 1700.0 (hasheq 'orbital-command 2) 2) [confirmed-bases 2]))
    (step-squad-registry! reg-2b
                          (build-frame-perception 30000 (append (mk-many 'scv 50 34.0 34.0 2.0) army-86)
                                                  t-ths-co e-1base-turt e-th-2 #:supply-used 136 #:supply-cap 200 #:race 'Terran)
                          owm-2b intent-co)
    (step-squad-registry! reg-2b
                          (build-frame-perception 30460 (append (mk-many 'scv 50 34.0 34.0 2.0) army-86)
                                                  t-ths-co e-1base-turt e-th-2 #:supply-used 136 #:supply-cap 200 #:race 'Terran)
                          owm-2b intent-co)
    (define tmeta-2b (hash-ref (squad-registry-tether-map reg-2b) 0 (hasheq)))
    (check-false (hash-ref tmeta-2b 'winning-endgame-sweep-active? #f)
                 "W59-P0-1C negative guard: 2-base enemy at 3.65x (<5.0x) keeps 5.0x sweep threshold"))

  (test-case "W60-P1-4A (#5189593): Past 28:00 (37632f) >=3.0x multi-base Cannon turtle (<12 mobile sup or <=1500 mobile val) activates sweep"
    (define p-ths-60 (list (mk-bldg 'nexus 32.0 32.0 #:hp 1000.0 #:sh 1000.0)
                           (mk-bldg 'nexus 54.0 32.0 #:hp 1000.0 #:sh 1000.0)))
    (define army-p90 (append (mk-many 'tempest 10 70.0 70.0 2.5)   ; 50 sup, 4250v
                             (mk-many 'stalker 20 72.0 72.0 2.5))) ; 40 sup, 3500v -> 90 sup, 7750v
    (define e-3base-ths (list (mk-bldg 'nexus 150.0 150.0 #:hp 1000.0 #:sh 1000.0)
                              (mk-bldg 'nexus 125.0 150.0 #:hp 1000.0 #:sh 1000.0)
                              (mk-bldg 'nexus 150.0 120.0 #:hp 1000.0 #:sh 1000.0)))
    (define e-8-cannons
      (for/list ([i (in-range 8)]) (mk-bldg 'photon-cannon (+ 144.0 (* 1.0 i)) 144.0 #:hp 150.0 #:sh 150.0))) ; 16 static sup, 1200v, 0 mobile!
    (define intent-60
      (make-default-macro-tactical-intent #:posture 'macro #:primary-objective-xy '(150.0 . 150.0)
                                          #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
    (define owm-3b (struct-copy opponent-world-summary (mk-owm-summary 38000 'Protoss 0.0 1000.0 (hasheq 'nexus 3) 3) [confirmed-bases 3]))
    ;; (a) Positive: >=28:00 (38000->38460), 3 Nexuses + 8 Cannons + 0 mobile combat units -> MUST activate sweep!
    (define reg-mb1 (make-squad-registry))
    (for ([u (in-list army-p90)]) (hash-set! (squad-registry-tag-owner reg-mb1) (hash-ref u 'id) 'main-army))
    (step-squad-registry! reg-mb1
                          (build-frame-perception 38000 (append (mk-many 'probe 50 34.0 34.0 2.0) army-p90)
                                                  p-ths-60 '() (append e-3base-ths e-8-cannons) #:supply-used 140 #:supply-cap 200 #:race 'Protoss)
                          owm-3b intent-60)
    (define-values (svs-mb1 _nd1 _hb1)
      (step-squad-registry! reg-mb1
                            (build-frame-perception 38460 (append (mk-many 'probe 50 34.0 34.0 2.0) army-p90)
                                                    p-ths-60 '() (append e-3base-ths e-8-cannons) #:supply-used 140 #:supply-cap 200 #:race 'Protoss)
                            owm-3b intent-60))
    (check-true (hash-ref (hash-ref (squad-registry-tether-map reg-mb1) 0 (hasheq)) 'winning-endgame-sweep-active? #f)
                "W60-P1-4A: >=28:00 3-base Cannon turtle (0 mobile units, >=3.0x) activates winning-endgame-sweep-active?")
    (check-equal? (squad-view-state (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-mb1)) 'commit
                  "W60-P1-4A: Multi-base closeout sweep commits 'main-army")
    ;; (b) Positive: >=28:00 with 14 Marines (14 sup >=12, 700 val <=1500) on 3 bases -> MUST activate sweep!
    (define reg-mb2 (make-squad-registry))
    (for ([u (in-list army-p90)]) (hash-set! (squad-registry-tag-owner reg-mb2) (hash-ref u 'id) 'main-army))
    (define e-14-m (mk-many 'marine 14 146.0 146.0 2.0))
    (for ([f '(38000 38460)])
      (step-squad-registry! reg-mb2
                            (build-frame-perception f (append (mk-many 'probe 50 34.0 34.0 2.0) army-p90)
                                                    p-ths-60 e-14-m e-3base-ths #:supply-used 140 #:supply-cap 200 #:race 'Protoss)
                            owm-3b intent-60))
    (check-true (hash-ref (hash-ref (squad-registry-tether-map reg-mb2) 0 (hasheq)) 'winning-endgame-sweep-active? #f)
                "W60-P1-4A: >=28:00 3-base turtle with <=1500 mobile val (14 Marines = 700v) activates 3.0x sweep")
    ;; (c) Negative guard: >=28:00 with intact mobile army (24 sup >=12 AND 2200v > 1500v, 3.5x < 5.0x) on 3 bases must NOT sweep!
    (define reg-mb-neg (make-squad-registry))
    (for ([u (in-list army-p90)]) (hash-set! (squad-registry-tag-owner reg-mb-neg) (hash-ref u 'id) 'main-army))
    (define e-intact (append (mk-many 'siege-tank-sieged 6 146.0 146.0 2.0) (mk-many 'marine 12 145.0 145.0 2.0))) ; 30 sup, 2250v (>1500v)
    (for ([f '(38000 38460)])
      (step-squad-registry! reg-mb-neg
                            (build-frame-perception f (append (mk-many 'probe 50 34.0 34.0 2.0) army-p90)
                                                    p-ths-60 e-intact e-3base-ths #:supply-used 140 #:supply-cap 200 #:race 'Protoss)
                            owm-3b intent-60))
    (check-false (hash-ref (hash-ref (squad-registry-tether-map reg-mb-neg) 0 (hasheq)) 'winning-endgame-sweep-active? #f)
                 "W60-P1-4A negative guard: >=28:00 3-base enemy with >1500 mobile val and >=12 mobile sup does NOT falsely sweep"))

  (test-case "W61-P1-3D: Terran CG 9 post-6m Marine/Medivac fallback & Zerg 3+ base >=40-sup CG 2 pooled Roach/Ling runbys"
    (define t-ths61 (list (mk-bldg 'orbital-command 32.0 32.0 #:hp 1500.0 #:sh 0.0)
                          (mk-bldg 'orbital-command 54.0 32.0 #:hp 1500.0 #:sh 0.0)))
    (define intent-t61
      (make-default-macro-tactical-intent #:posture 'macro #:harass-enabled? #t
                                          #:primary-objective-xy '(150.0 . 150.0)
                                          #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
    (define owm-t61 (make-opponent-world-model 'Zerg))
    (hash-set! (opponent-world-model-known-bldgs owm-t61) 9961
               (tracked-enemy-bldg 9961 'hatchery 'hatchery 150.0 150.0 1500.0 1.0 0 0 0 #t #f 9200 9200 0))
    (set-opponent-world-model-last-summary! owm-t61 (mk-owm-summary 10000 'Zerg 50.0 1600.0 (hasheq 'hatchery 3) 3))
    ;; (a) Terran Bio-Tank post-6m (0 Hellions, 1 Viking, 10 Marines): assigns 1 spare Marine to 'recon-scout (NOT the sole Viking!)
    (define reg-tm (make-squad-registry))
    (define v-sole (mk-unit 'viking-fighter 52.0 34.0 #:flying? #t))
    (define m-10 (mk-many 'marine 10 46.0 32.0 1.2))
    (step-squad-registry! reg-tm
                          (build-frame-perception 10000 (cons v-sole m-10) t-ths61 '() '()
                                                  #:supply-used 62 #:supply-cap 90 #:race 'Terran)
                          owm-t61 intent-t61)
    (define rc-tm (squad-registry-tags-for reg-tm 'recon-scout))
    (check-equal? (length rc-tm) 1 "W61-P1-3D: Post-6m Terran Bio-Tank assigns 1 spare Marine to CG 9 'recon-scout")
    (check-not-equal? (car rc-tm) (hash-ref v-sole 'id)
                      "W61-P1-3D: Sole Viking stays in army while spare Marine takes CG 9 recon")
    ;; (b) Terran post-6m with 3 unloaded Medivacs + 6 Marines: assigns 3rd unloaded Medivac to 'recon-scout
    (define reg-tmed (make-squad-registry))
    (define meds-3 (mk-many 'medivac 3 48.0 34.0 1.2 #:flying? #t))
    (step-squad-registry! reg-tmed
                          (build-frame-perception 10000 (append meds-3 (mk-many 'marine 6 46.0 32.0 1.2)) t-ths61 '() '()
                                                  #:supply-used 58 #:supply-cap 90 #:race 'Terran)
                          owm-t61 intent-t61)
    (define rc-tmed (squad-registry-tags-for reg-tmed 'recon-scout))
    (check-equal? (length rc-tmed) 1 "W61-P1-3D: Post-6m Terran with >=3 unloaded Medivacs assigns 3rd Medivac to CG 9")
    (check-true (not (not (memv (car rc-tmed) (map (lambda (u) (hash-ref u 'id)) meds-3))))
                "W61-P1-3D: Chosen CG 9 scout is one of the unloaded Medivacs")
    ;; (c) Acute defense ('defend-rush) MUST NOT pull Marine or Medivac into 'recon-scout
    (define reg-tdef (make-squad-registry))
    (step-squad-registry! reg-tdef
                          (build-frame-perception 10000 (append meds-3 m-10) t-ths61 '() '()
                                                  #:supply-used 68 #:supply-cap 90 #:race 'Terran)
                          owm-t61 (struct-copy macro-tactical-intent intent-t61 [posture 'defend-rush]))
    (check-equal? (squad-registry-tags-for reg-tdef 'recon-scout) '()
                  "W61-P1-3D guard: Acute defense never pulls spare Marine/Medivac into 'recon-scout")
    ;; (d) Unbreached 3-base Zerg (>=40 combat sup: 32 in main + 8 in staging, frame 18816) detaches 4-Roach / 2-Roach+4-Ling / 8-Ling CG 2 raid!
    (define z-ths61 (list (mk-bldg 'hive 32.0 32.0 #:hp 2500.0 #:sh 0.0)
                          (mk-bldg 'hatchery 52.0 32.0 #:hp 1500.0 #:sh 0.0)
                          (mk-bldg 'hatchery 32.0 62.0 #:hp 1500.0 #:sh 0.0)))
    (define e-bldgs61 (list (mk-bldg 'nexus 155.0 155.0 #:hp 1000.0 #:sh 1000.0)
                            (mk-bldg 'nexus 120.0 150.0 #:hp 1000.0 #:sh 1000.0)
                            (mk-bldg 'photon-cannon 122.0 148.0 #:hp 150.0 #:sh 150.0)
                            (mk-bldg 'nexus 150.0 95.0 #:hp 1000.0 #:sh 1000.0)))
    (define e-units61 (append (mk-many 'stalker 10 120.0 145.0 2.0) (mk-many 'probe 12 152.0 95.0 1.5)))
    (define owm-z61 (make-opponent-world-model 'Protoss))
    (set-opponent-world-model-last-summary! owm-z61 (mk-owm-summary 18816 'Protoss 66.0 2400.0 (hasheq 'nexus 3) 3))
    (define intent-z61
      (make-default-macro-tactical-intent #:posture 'macro #:harass-enabled? #t
                                          #:primary-objective-xy '(155.0 . 155.0)
                                          #:defend-bases-xy '((32.0 . 32.0) (52.0 . 32.0) (32.0 . 62.0))))
    ;; (d1) 32 sup Hydras in main + 8 sup (4 Roaches) newly hatched in staging -> 40 sup detaches 4-Roach CG 2 raid!
    (define reg-z4r (make-squad-registry))
    (define z-main-h (mk-many 'hydralisk 16 80.0 80.0 1.5)) ; 32 sup
    (define z-stg-4r (mk-many 'roach 4 54.0 34.0 1.2))     ; 8 sup in staging -> 40 total
    (for ([u (in-list z-main-h)]) (hash-set! (squad-registry-tag-owner reg-z4r) (hash-ref u 'id) 'main-army))
    (for ([u (in-list z-stg-4r)]) (hash-set! (squad-registry-tag-owner reg-z4r) (hash-ref u 'id) 'reinforce-staging))
    (define-values (svs-z4r _ndz1 _hbz1)
      (step-squad-registry! reg-z4r
                            (build-frame-perception 18816 (append (mk-many 'drone 66 34.0 34.0 2.5) z-main-h z-stg-4r)
                                                    z-ths61 e-units61 e-bldgs61 #:supply-used 106 #:supply-cap 160 #:race 'Zerg)
                            owm-z61 intent-z61))
    (define hp-z4r (findf (lambda (sv) (eq? (squad-view-id sv) 'harass-prong-a)) svs-z4r))
    (check-not-false hp-z4r "W61-P1-3D: 3+ base Zerg at 40 combat sup detaches 4-Roach CG 2 raid from pooled main+staging")
    (check-equal? (length (squad-view-unit-tags hp-z4r)) 4 "W61-P1-3D: 4-Roach CG 2 raid has 4 units")
    ;; (d2) 34 sup Hydras + 3 closer Roaches + 4 Zerglings (6 sup budget): knapsack prefers Lings so 2-Roach+4-Ling detaches!
    (define reg-z2r4l (make-squad-registry))
    (define z-m34 (mk-many 'hydralisk 16 78.0 78.0 1.5))  ; 32 sup
    (define z-mix (append (mk-many 'roach 3 64.0 42.0 1.0) (mk-many 'zergling 4 60.0 40.0 1.0))) ; 8 sup -> 40 total
    (for ([u (in-list z-m34)]) (hash-set! (squad-registry-tag-owner reg-z2r4l) (hash-ref u 'id) 'main-army))
    (for ([u (in-list z-mix)]) (hash-set! (squad-registry-tag-owner reg-z2r4l) (hash-ref u 'id) 'reinforce-staging))
    (define-values (svs-z2r4l _ndz2 _hbz2)
      (step-squad-registry! reg-z2r4l
                            (build-frame-perception 18816 (append (mk-many 'drone 66 34.0 34.0 2.5) z-m34 z-mix)
                                                    z-ths61 e-units61 e-bldgs61 #:supply-used 106 #:supply-cap 160 #:race 'Zerg)
                            owm-z61 intent-z61))
    (define hp-z2r4l (findf (lambda (sv) (eq? (squad-view-id sv) 'harass-prong-a)) svs-z2r4l))
    (check-not-false hp-z2r4l "W61-P1-3D: 3+ base Zerg detaches 2-Roach+4-Ling CG 2 raid cleanly (no 3-Roach knapsack stall)")
    (check-true (>= (length (squad-view-unit-tags hp-z2r4l)) 4) "W61-P1-3D: Mixed Roach+Ling raid has >=4 units")
    ;; (d3) Late-game (14:00) 8 Zerglings (4 sup) + 36 sup Hydras (40 sup total) detaches 8-Ling CG 2 raid!
    (define reg-z8l (make-squad-registry))
    (define z-m36 (mk-many 'hydralisk 18 78.0 78.0 1.5)) ; 36 sup
    (define z-8l (mk-many 'zergling 8 54.0 34.0 1.0))    ; 4 sup -> 40 total
    (for ([u (in-list z-m36)]) (hash-set! (squad-registry-tag-owner reg-z8l) (hash-ref u 'id) 'main-army))
    (for ([u (in-list z-8l)]) (hash-set! (squad-registry-tag-owner reg-z8l) (hash-ref u 'id) 'reinforce-staging))
    (define-values (svs-z8l _ndz3 _hbz3)
      (step-squad-registry! reg-z8l
                            (build-frame-perception 18816 (append (mk-many 'drone 66 34.0 34.0 2.5) z-m36 z-8l)
                                                    z-ths61 e-units61 e-bldgs61 #:supply-used 106 #:supply-cap 160 #:race 'Zerg)
                            owm-z61 intent-z61))
    (define hp-z8l (findf (lambda (sv) (eq? (squad-view-id sv) 'harass-prong-a)) svs-z8l))
    (check-not-false hp-z8l "W61-P1-3D: Late-game 3+ base Zerg detaches 8-Ling (4 sup) CG 2 raid cleanly")
    (check-equal? (length (squad-view-unit-tags hp-z8l)) 8 "W61-P1-3D: 8-Ling CG 2 raid has 8 units"))

  (test-case "W62-P1-4A & W62-P1-4C: Protoss anti-cloak multi-Observer standoff/outer-base patrol & CG 2/CG 9 dispatch telemetry"
    ;; (1) W62-P1-4A (#5187477): 3 Protoss Observers on 4 bases vs enemy Ghosts/GhostAcademy
    (define reg-p62 (make-squad-registry))
    (define p-ths62 (list (mk-bldg 'nexus 32.0 32.0 #:hp 1000.0 #:sh 1000.0)
                          (mk-bldg 'nexus 54.0 32.0 #:hp 1000.0 #:sh 1000.0)
                          (mk-bldg 'nexus 32.0 64.0 #:hp 1000.0 #:sh 1000.0)
                          (mk-bldg 'nexus 64.0 68.0 #:hp 1000.0 #:sh 1000.0)))
    (define p-main62 (mk-many 'stalker 14 96.0 96.0 1.5))
    (define obs1 (mk-unit 'observer 92.0 92.0 #:flying? #t))
    (define obs2 (mk-unit 'observer 90.0 90.0 #:flying? #t))
    (define obs3 (mk-unit 'observer 88.0 88.0 #:flying? #t))
    (for ([u (in-list p-main62)]) (hash-set! (squad-registry-tag-owner reg-p62) (hash-ref u 'id) 'main-army))
    (hash-set! (squad-registry-tag-owner reg-p62) (hash-ref obs1 'id) 'detectors-support)
    (define e-ghosts62 (mk-many 'ghost 4 114.0 114.0 1.2))
    (define e-bldgs62 (list (mk-bldg 'command-center 155.0 155.0 #:hp 1500.0 #:sh 0.0)
                            (mk-bldg 'ghost-academy 150.0 150.0 #:hp 1250.0 #:sh 0.0)))
    (define owm-p62 (make-opponent-world-model 'Terran))
    (set-opponent-world-model-last-summary! owm-p62 (mk-owm-summary 14000 'Terran 50.0 2400.0 (hasheq 'ghost-academy 1) 4))
    (define int-p62
      (make-default-macro-tactical-intent #:posture 'macro #:harass-enabled? #t
                                          #:primary-objective-xy '(155.0 . 155.0)
                                          #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0) (32.0 . 64.0) (64.0 . 68.0))))
    (step-squad-registry! reg-p62
                          (build-frame-perception 14000 (append (list obs1 obs2 obs3) p-main62) p-ths62 e-ghosts62 e-bldgs62
                                                  #:supply-used 110 #:supply-cap 160 #:race 'Protoss)
                          owm-p62 int-p62)
    (check-equal? (squad-registry-owner-of reg-p62 (hash-ref obs1 'id)) 'detectors-support
                  "W62-P1-4A: Observer #1 stays pinned to 'detectors-support covering frontline")
    (check-equal? (squad-registry-owner-of reg-p62 (hash-ref obs2 'id)) 'home-defense
                  "W62-P1-4A: Observer #2 splits to 'home-defense covering exposed outer mineral lines")
    (check-equal? (squad-registry-owner-of reg-p62 (hash-ref obs3 'id)) 'home-defense
                  "W62-P1-4A: Observer #3 splits to 'home-defense covering exposed outer mineral lines")
    (define tm-p62 (hash-ref (squad-registry-tether-map reg-p62) 0 (hasheq)))
    (check-true (>= (hash-ref tm-p62 'observer-cloak-standoff-tiles 0.0) 8.5)
                "W62-P1-4A: Observer anti-cloak standoff is >= 8.5t behind frontline")
    (define det-sq62 (hash-ref (squad-registry-squads reg-p62) 'detectors-support))
    (define dx-so (- (squad-record-objective-x det-sq62) 96.0))
    (define dy-so (- (squad-record-objective-y det-sq62) 96.0))
    (check-true (>= (sqrt (+ (* dx-so dx-so) (* dy-so dy-so))) 8.0)
                "W62-P1-4A: detectors-support objective stands >= 8.5t behind main-army frontline away from Ghosts")
    (define patrols62 (hash-ref tm-p62 'outer-base-observer-patrols '()))
    (check-equal? (length patrols62) 2
                  "W62-P1-4A: 2nd and 3rd Observers receive explicit outer-base patrol coordinates")
    ;; Persistence across > HOME-CLEAR-MERGE-FRAMES with 0 home enemies: Obs #2/#3 must NOT merge into 'main-army!
    (step-squad-registry! reg-p62
                          (build-frame-perception 14200 (append (list obs1 obs2 obs3) p-main62) p-ths62 e-ghosts62 e-bldgs62
                                                  #:supply-used 110 #:supply-cap 160 #:race 'Protoss)
                          owm-p62 int-p62)
    (check-equal? (squad-registry-owner-of reg-p62 (hash-ref obs2 'id)) 'home-defense
                  "W62-P1-4A: Outer-base Observer #2 stays in 'home-defense past HOME-CLEAR-MERGE-FRAMES")
    ;; A fourth detector must not trade places with a patrol every step.
    (define spare (mk-unit 'observer 80.0 80.0 #:flying? #t))
    (define (dispatch f observers)
      (step-squad-registry! reg-p62
                            (build-frame-perception f (append observers p-main62)
                                                    p-ths62 e-ghosts62 e-bldgs62
                                                    #:supply-used 110 #:supply-cap 160 #:race 'Protoss)
                            owm-p62 int-p62)
      (squad-registry-observer-patrols reg-p62))
    (for ([f (in-range 14204 14224 4)])
      (check-equal? (dispatch f (list spare obs3 obs2 obs1)) patrols62))
    (define replaced (dispatch 14224 (list spare obs3 obs1)))
    (check-equal? (assv (hash-ref obs3 'id) replaced) (assv (hash-ref obs3 'id) patrols62))
    (check-equal? (cdr (assv (hash-ref spare 'id) replaced))
                  (cdr (assv (hash-ref obs2 'id) patrols62)))
    ;; (2) W62-P1-4C: Direct cumulative CG 2 & CG 9 dispatch telemetry
    (define reg-tel (make-squad-registry))
    (check-equal? (squad-registry-dispatch-counts reg-tel)
                  (hasheq 'cg2-runby-dispatches 0 'cg9-recon-dispatches 0)
                  "W62-P1-4C: Fresh registry initializes CG 2 & CG 9 dispatch counts to 0")
    (define t-ths62 (list (mk-bldg 'orbital-command 32.0 32.0 #:hp 1500.0 #:sh 0.0)
                          (mk-bldg 'orbital-command 54.0 32.0 #:hp 1500.0 #:sh 0.0)))
    (define owm-t62 (make-opponent-world-model 'Zerg))
    (hash-set! (opponent-world-model-known-bldgs owm-t62) 9962
               (tracked-enemy-bldg 9962 'hatchery 'hatchery 150.0 150.0 1500.0 1.0 0 0 0 #t #f 9200 9200 0))
    (set-opponent-world-model-last-summary! owm-t62 (mk-owm-summary 10000 'Zerg 50.0 1600.0 (hasheq 'hatchery 3) 3))
    (define int-t62 (make-default-macro-tactical-intent #:posture 'macro #:harass-enabled? #t
                                                        #:primary-objective-xy '(150.0 . 150.0)
                                                        #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
    (define t-units62 (append (mk-many 'marine 10 46.0 32.0 1.2) (mk-many 'hellion 4 50.0 36.0 1.0)))
    (step-squad-registry! reg-tel
                          (build-frame-perception 10000 t-units62 t-ths62 '() '() #:supply-used 62 #:supply-cap 90 #:race 'Terran)
                          owm-t62 int-t62)
    (check-equal? (hash-ref (squad-registry-dispatch-counts reg-tel) 'cg9-recon-dispatches) 1
                  "W62-P1-4C: Terran CG 9 recon dispatch increments cg9-recon-dispatches to 1")
    ;; Second tick with same scout in recon-scout must NOT double-count
    (step-squad-registry! reg-tel
                          (build-frame-perception 10020 t-units62 t-ths62 '() '() #:supply-used 62 #:supply-cap 90 #:race 'Terran)
                          owm-t62 int-t62)
    (check-equal? (hash-ref (squad-registry-dispatch-counts reg-tel) 'cg9-recon-dispatches) 1
                  "W62-P1-4C: Sustained CG 9 recon scout does not double-count on subsequent frames")
    ;; Zerg CG 2 runby wave increments cg2-runby-dispatches cleanly by 1 per wave
    (define reg-z62 (make-squad-registry))
    (define z-ths62 (list (mk-bldg 'hive 32.0 32.0 #:hp 2500.0 #:sh 0.0)
                          (mk-bldg 'hatchery 52.0 32.0 #:hp 1500.0 #:sh 0.0)
                          (mk-bldg 'hatchery 32.0 62.0 #:hp 1500.0 #:sh 0.0)))
    (define e-b62 (list (mk-bldg 'nexus 155.0 155.0 #:hp 1000.0 #:sh 1000.0)
                        (mk-bldg 'nexus 120.0 150.0 #:hp 1000.0 #:sh 1000.0)
                        (mk-bldg 'nexus 150.0 95.0 #:hp 1000.0 #:sh 1000.0)))
    (define z-main62 (mk-many 'hydralisk 16 80.0 80.0 1.5))
    (define z-stg62 (mk-many 'roach 4 54.0 34.0 1.2))
    (for ([u (in-list z-main62)]) (hash-set! (squad-registry-tag-owner reg-z62) (hash-ref u 'id) 'main-army))
    (for ([u (in-list z-stg62)]) (hash-set! (squad-registry-tag-owner reg-z62) (hash-ref u 'id) 'reinforce-staging))
    (define owm-z62 (make-opponent-world-model 'Protoss))
    (set-opponent-world-model-last-summary! owm-z62 (mk-owm-summary 18816 'Protoss 66.0 2400.0 (hasheq 'nexus 3) 3))
    (define int-z62 (make-default-macro-tactical-intent #:posture 'macro #:harass-enabled? #t
                                                        #:primary-objective-xy '(155.0 . 155.0)
                                                        #:defend-bases-xy '((32.0 . 32.0) (52.0 . 32.0) (32.0 . 62.0))))
    (step-squad-registry! reg-z62
                          (build-frame-perception 18816 (append (mk-many 'drone 66 34.0 34.0 2.5) z-main62 z-stg62)
                                                  z-ths62 (append (mk-many 'stalker 10 120.0 145.0 2.0) (mk-many 'probe 12 152.0 95.0 1.5))
                                                  e-b62 #:supply-used 106 #:supply-cap 160 #:race 'Zerg)
                          owm-z62 int-z62)
    (check-equal? (hash-ref (squad-registry-dispatch-counts reg-z62) 'cg2-runby-dispatches) 1
                  "W62-P1-4C: 4-Roach CG 2 runby wave increments cg2-runby-dispatches by 1")
    (check-equal? (hash-ref (hash-ref (squad-registry-tether-map reg-z62) 0 (hasheq)) 'cg2-runby-dispatches 0) 1
                  "W62-P1-4C: tether-map[0] publishes cg2-runby-dispatches telemetry")
    (reset-squad-registry! reg-tel)
    (check-equal? (squad-registry-dispatch-counts reg-tel)
                  (hasheq 'cg2-runby-dispatches 0 'cg9-recon-dispatches 0)
                  "W62-P1-4C: reset-squad-registry! clears CG 2 & CG 9 dispatch counters"))

  (test-case "W65-P0-1: Unloaded Medivac de-inflation, un-backed WidowMine stealth bypass, universal stalemate closeout & off-base drip-feed hold"
    ;; (1) 120-sup Scan/Raven-backed Terran army vs 20 unloaded enemy Medivacs + 2 un-backed burrowed Widow Mines:
    ;;     Unloaded Medivacs do NOT inflate armed enemy value, and un-backed mines do NOT stealth-freeze the army!
    (define reg-m65 (make-squad-registry))
    (define t-oc65 (list (mk-bldg 'orbital-command 32.0 32.0 #:hp 1500.0 #:sh 0.0)
                         (mk-bldg 'orbital-command 54.0 32.0 #:hp 1500.0 #:sh 0.0)))
    (define t-army-120
      (append (mk-many 'marauder 24 95.0 95.0 2.0)       ; 48 sup
              (mk-many 'marine 36 96.0 95.0 2.0)         ; 36 sup
              (mk-many 'siege-tank 8 94.0 94.0 1.8)      ; 24 sup
              (mk-many 'viking-fighter 6 95.0 96.0 1.5 #:flying? #t) ; 12 sup
              (list (mk-unit 'raven 94.0 95.0 #:flying? #t)))) ; 2 sup + detector backing -> 122 sup total
    (for ([u (in-list t-army-120)])
      (hash-set! (squad-registry-tag-owner reg-m65) (hash-ref u 'id) 'main-army))
    (define e-empty-meds-20
      (for/list ([i (in-range 20)])
        (hash-set (mk-unit 'medivac (+ 142.0 (* 0.5 i)) 142.0 #:flying? #t) 'cargo-space-taken 0)))
    (define e-unbacked-mines-2
      (list (hash-set (mk-unit 'widow-mine-burrowed 138.0 140.0) 'burrowed? #t)
            (hash-set (mk-unit 'widow-mine-burrowed 139.0 141.0) 'burrowed? #t)))
    (define e-cc-last (list (mk-bldg 'orbital-command 152.0 152.0 #:hp 1500.0 #:sh 0.0)))
    (define int-m65 (make-default-macro-tactical-intent #:posture 'macro #:harass-enabled? #f
                                                        #:primary-objective-xy '(152.0 . 152.0)
                                                        #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
    (define owm-m65 (mk-owm-summary 36000 'Terran 4.0 300.0 (hasheq 'orbital-command 1) 1))
    (define-values (svs-m65 _nd65 _hb65)
      (step-squad-registry! reg-m65
                            (build-frame-perception 36000 t-army-120 t-oc65
                                                    (append e-empty-meds-20 e-unbacked-mines-2) e-cc-last
                                                    #:supply-used 180 #:supply-cap 200 #:race 'Terran)
                            owm-m65 int-m65))
    (define mv-m65 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-m65))
    (check-not-false mv-m65 "W65-P0-1: 120-sup main-army present")
    (check-equal? (squad-view-state mv-m65) 'commit
                  "W65-P0-1: 20 unloaded enemy Medivacs + 2 un-backed burrowed Widow Mines never freeze a Scan/Raven-backed 120-sup army")

    ;; Negative control: 0-detector Protoss army facing enemy Dark Templar (true stealth!) does NOT bypass stealth gating
    (define reg-dt65 (make-squad-registry))
    (define p-nodet-th (list (mk-bldg 'nexus 32.0 32.0)))
    (define p-nodet-army (mk-many 'stalker 14 95.0 95.0 1.8)) ; 28 sup, 0 detectors
    (for ([u (in-list p-nodet-army)])
      (hash-set! (squad-registry-tag-owner reg-dt65) (hash-ref u 'id) 'main-army))
    (define e-dts-6
      (for/list ([i (in-range 6)])
        (hash-set* (mk-unit 'dark-templar (+ 102.0 (* 0.5 i)) 102.0) 'cloak 1 'cloaked? #t)))
    (define e-dt-nex (list (mk-bldg 'nexus 150.0 150.0)))
    (define int-dt65 (make-default-macro-tactical-intent #:posture 'macro #:harass-enabled? #f
                                                         #:allow-orbital-scan? #f
                                                         #:primary-objective-xy '(150.0 . 150.0)
                                                         #:defend-bases-xy '((32.0 . 32.0))))
    (define-values (svs-dt65 _nddt65 _hbdt65)
      (step-squad-registry! reg-dt65
                            (build-frame-perception 12000 p-nodet-army p-nodet-th e-dts-6 e-dt-nex
                                                    #:supply-used 70 #:supply-cap 100 #:race 'Protoss)
                            #f int-dt65))
    (define mv-dt65 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-dt65))
    (check-true (and mv-dt65
                     (sim-verdict? (squad-view-verdict mv-dt65))
                     (sim-verdict-blocked-by-stealth? (squad-view-verdict mv-dt65)))
                "W65-P0-1 negative control: 0-detector army facing cloaked Dark Templars reports blocked-by-stealth?")
    (check-not-equal? (squad-view-state mv-dt65) 'commit
                      "W65-P0-1 negative control: 0-detector army facing cloaked Dark Templars stays stealth-gated")

    ;; (2) Universal all-race stalemate closeout breaker (>=25:00, >=60 sup, >=1.80x parity, >=0.85 win-prob, >=120s in 'stage)
    (define reg-uc65 (make-squad-registry))
    (define p-ths65 (list (mk-bldg 'nexus 32.0 32.0) (mk-bldg 'nexus 54.0 32.0)))
    (define p-army-80
      (append (mk-many 'stalker 24 92.0 92.0 2.0)       ; 48 sup
              (mk-many 'immortal 6 91.0 92.0 1.6)       ; 24 sup
              (mk-many 'colossus 2 90.0 92.0 1.2)       ; 12 sup -> 84 sup total
              (list (mk-unit 'observer 92.0 92.0 #:flying? #t))))
    (for ([u (in-list p-army-80)])
      (hash-set! (squad-registry-tag-owner reg-uc65) (hash-ref u 'id) 'main-army))
    (set-squad-record-state! (hash-ref (squad-registry-squads reg-uc65) 'main-army) 'stage)
    (define e-bldg-surv (list (mk-bldg 'hatchery 150.0 150.0 #:hp 1500.0 #:sh 0.0)))
    (define e-small-10 (mk-many 'roach 5 144.0 144.0 1.5)) ; 10 sup vs 84 sup (>= 8x parity!)
    (define owm-uc65 (mk-owm-summary 36800 'Zerg 12.0 700.0 (hasheq 'hatchery 1) 1))
    (define int-uc65 (make-default-macro-tactical-intent #:posture 'defend-macro #:harass-enabled? #f
                                                         #:primary-objective-xy '(150.0 . 150.0)
                                                         #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
    ;; Seed main-stage-stall-since 2700f (> 2688f = 120s) earlier so stalemate breaker fires immediately at f=36800!
    (hash-set! (squad-registry-visited-sweep-pads reg-uc65) 'main-stage-stall-since 34000)
    (define-values (svs-uc65 _nduc65 _hbuc65)
      (step-squad-registry! reg-uc65
                            (build-frame-perception 36800 p-army-80 p-ths65 e-small-10 e-bldg-surv
                                                    #:supply-used 150 #:supply-cap 200 #:race 'Protoss)
                            owm-uc65 int-uc65))
    (define mv-uc65 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-uc65))
    (define tmeta-uc65 (hash-ref (squad-registry-tether-map reg-uc65) 0 (hasheq)))
    (check-true (hash-ref tmeta-uc65 'universal-stalemate-closeout? #f)
                "W65-P0-1: Universal stalemate closeout breaker latches after >=120s stage stall past 25:00 with >=60 sup & >=1.80x parity")
    (check-equal? (squad-view-state mv-uc65) 'commit
                  "W65-P0-1: Universal stalemate closeout breaker transitions stalled non-Terran main-army into 'commit")

    ;; (3) Off-base drip-feed cohesion guard: fragmented off-base Zerg front vs enemy Tanks/Mines (>=4 sup within 28t) holds 'stage!
    (define reg-df65 (make-squad-registry))
    (define z-ths65 (list (mk-bldg 'hatchery 32.0 32.0 #:hp 1500.0 #:sh 0.0)
                          (mk-bldg 'hatchery 52.0 32.0 #:hp 1500.0 #:sh 0.0)))
    ;; 10 Roaches (20 sup) at front @(105, 105), 8 Roaches (16 sup) trailing 16t behind @(89, 89) -> local frac = 20/36 = 0.556 < 0.75!
    (define z-front-20 (mk-many 'roach 10 105.0 105.0 1.4))
    (define z-trail-16 (mk-many 'roach 8 89.0 89.0 1.4))
    (for ([u (in-list (append z-front-20 z-trail-16))])
      (hash-set! (squad-registry-tag-owner reg-df65) (hash-ref u 'id) 'main-army))
    (set-squad-record-state! (hash-ref (squad-registry-squads reg-df65) 'main-army) 'commit)
    (define e-siege-6
      (list (mk-unit 'siege-tank-sieged 122.0 122.0) ; 3 sup, 24.0t <= 28.0t from front @(105,105)
            (mk-unit 'cyclone 121.0 122.0)))         ; 2 sup -> 5.0 sup >= 4.0 siege/mine threat floor!
    (define owm-df65 (mk-owm-summary 12000 'Terran 12.0 900.0 (hasheq 'command-center 2) 2))
    (define int-df65 (make-default-macro-tactical-intent #:posture 'macro #:harass-enabled? #f
                                                         #:primary-objective-xy '(150.0 . 150.0)
                                                         #:defend-bases-xy '((32.0 . 32.0) (52.0 . 32.0))))
    (define-values (svs-df65 _nddf65 _hbdf65)
      (step-squad-registry! reg-df65
                            (build-frame-perception 12000 (append z-front-20 z-trail-16) z-ths65 e-siege-6 '()
                                                    #:supply-used 90 #:supply-cap 130 #:race 'Zerg)
                            owm-df65 int-df65))
    (define mv-df65 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-df65))
    (check-equal? (squad-view-state mv-df65) 'stage
                  "W65-P0-1: Fragmented off-base army (<0.75 local frac, 16t trail) vs Tank/Cyclone within 28t holds 'stage to muster"))

  (test-case "W66-P0-1: Off-base >=65% siege-approach regroup hold, 3.5s/78f timeout release, clean commit once grouped & bypass preservation"
    ;; (1) Fragmented off-base main-army (50% < 65% within 10.0t) approaching confirmed Siege Tank + Cyclone
    ;;     (even when front 20 sup > 1.35 * 5 sup!) MUST hold 'stage outside 15.0t siege weapon range!
    (define reg-sr66 (make-squad-registry))
    (define z-ths66 (list (mk-bldg 'hatchery 32.0 32.0 #:hp 1500.0 #:sh 0.0)
                          (mk-bldg 'hatchery 52.0 32.0 #:hp 1500.0 #:sh 0.0)))
    ;; 10 Roaches (20 sup) at front @(108, 108) + 10 Roaches (20 sup) trailing 22.6t behind @(92, 92) -> 50% < 65% within 10.0t
    (define z-front-66 (mk-many 'roach 10 108.0 108.0 1.2))
    (define z-rear-66  (mk-many 'roach 10 92.0 92.0 1.2))
    (for ([u (in-list (append z-front-66 z-rear-66))])
      (hash-set! (squad-registry-tag-owner reg-sr66) (hash-ref u 'id) 'main-army))
    (set-squad-record-state! (hash-ref (squad-registry-squads reg-sr66) 'main-army) 'commit)
    (define e-siege-66
      (list (mk-unit 'siege-tank-sieged 122.0 122.0) ; 3 sup, ~19.8t from front
            (mk-unit 'cyclone 121.0 122.0)))         ; 2 sup -> 5.0 sup total (front 20 sup > 1.35 * 5!)
    (define owm-sr66 (mk-owm-summary 12000 'Terran 12.0 800.0 (hasheq 'command-center 2) 2))
    (define int-sr66 (make-default-macro-tactical-intent #:posture 'macro #:harass-enabled? #f
                                                         #:primary-objective-xy '(150.0 . 150.0)
                                                         #:defend-bases-xy '((32.0 . 32.0) (52.0 . 32.0))))
    (define-values (svs-sr66-1 _nd1 _hb1)
      (step-squad-registry! reg-sr66
                            (build-frame-perception 12000 (append z-front-66 z-rear-66) z-ths66 e-siege-66 '()
                                                    #:supply-used 100 #:supply-cap 140 #:race 'Zerg)
                            owm-sr66 int-sr66))
    (define mv-sr66-1 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-sr66-1))
    (define tmeta-sr66-1 (hash-ref (squad-registry-tether-map reg-sr66) 0 (hasheq)))
    (define sq-sr66 (hash-ref (squad-registry-squads reg-sr66) 'main-army))
    (define anchor-dist-siege
      (sqrt (+ (expt (- (squad-record-anchor-x sq-sr66) 122.0) 2)
               (expt (- (squad-record-anchor-y sq-sr66) 122.0) 2))))
    (check-true (hash-ref tmeta-sr66-1 'siege-approach-regroup-hold? #f)
                "W66-P0-1: <65% within 10.0t off-base army vs confirmed Siege Tank/Cyclone activates siege-approach-regroup-hold?")
    (check-equal? (squad-view-state mv-sr66-1) 'stage
                  "W66-P0-1: Fragmented off-base army (<65% within 10.0t) drops from 'commit into 'stage outside siege fire")
    (check-true (>= anchor-dist-siege 15.0)
                (format "W66-P0-1: Siege-approach staging rally (~a t from Sieged Tank) stands strictly outside >=15.0t siege weapon range"
                        anchor-dist-siege))

    ;; (2) Once trailing Roaches group within 10.0t (>=65% mobile combat supply), main-army commits cleanly!
    (define z-rear-grouped-66
      (for/list ([u (in-list z-rear-66)] [i (in-naturals)])
        (hash-set* u 'x (+ 105.0 (* 0.25 (modulo i 4))) 'y (+ 105.0 (* 0.25 (quotient i 4))))))
    (define-values (svs-sr66-2 _nd2 _hb2)
      (step-squad-registry! reg-sr66
                            (build-frame-perception 12024 (append z-front-66 z-rear-grouped-66) z-ths66 e-siege-66 '()
                                                    #:supply-used 100 #:supply-cap 140 #:race 'Zerg)
                            owm-sr66 int-sr66))
    (define mv-sr66-2 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-sr66-2))
    (define tmeta-sr66-2 (hash-ref (squad-registry-tether-map reg-sr66) 0 (hasheq)))
    (check-false (hash-ref tmeta-sr66-2 'siege-approach-regroup-hold? #f)
                 "W66-P0-1: Grouped army (100% >= 65% within 10.0t) immediately clears siege-approach-regroup-hold?")
    (check-equal? (squad-view-state mv-sr66-2) 'commit
                  "W66-P0-1: Grouped army (>=65% within 10.0t) cleanly transitions from 'stage into 'commit")

    ;; (3) 3.5s (78f) timeout releases hold cleanly so a stuck/slow straggler never freezes main-army permanently
    (define reg-to66 (make-squad-registry))
    (for ([u (in-list (append z-front-66 z-rear-66))])
      (hash-set! (squad-registry-tag-owner reg-to66) (hash-ref u 'id) 'main-army))
    (set-squad-record-state! (hash-ref (squad-registry-squads reg-to66) 'main-army) 'commit)
    (step-squad-registry! reg-to66
                          (build-frame-perception 12000 (append z-front-66 z-rear-66) z-ths66 e-siege-66 '()
                                                  #:supply-used 100 #:supply-cap 140 #:race 'Zerg)
                          owm-sr66 int-sr66)
    (define-values (svs-to-mid _ndm _hbm)
      (step-squad-registry! reg-to66
                            (build-frame-perception 12040 (append z-front-66 z-rear-66) z-ths66 e-siege-66 '()
                                                    #:supply-used 100 #:supply-cap 140 #:race 'Zerg)
                            owm-sr66 int-sr66))
    (check-equal? (squad-view-state (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-to-mid)) 'stage
                  "W66-P0-1: Still holds 'stage at +40f (<78f / 3.5s) while fragmented outside siege line")
    (define-values (svs-to-rel _ndr _hbr)
      (step-squad-registry! reg-to66
                            (build-frame-perception 12080 (append z-front-66 z-rear-66) z-ths66 e-siege-66 '()
                                                    #:supply-used 100 #:supply-cap 140 #:race 'Zerg)
                            owm-sr66 int-sr66))
    (define mv-to-rel (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-to-rel))
    (define tmeta-to-rel (hash-ref (squad-registry-tether-map reg-to66) 0 (hasheq)))
    (check-false (hash-ref tmeta-to-rel 'siege-approach-regroup-hold? #f)
                 "W66-P0-1: 3.5s (78f) timeout cleanly releases siege-approach-regroup-hold?")
    (check-equal? (squad-view-state mv-to-rel) 'commit
                  "W66-P0-1: After 3.5s (78f) regroup hold timeout, main-army commits cleanly instead of stalling")

    ;; (4) Bypass preservation: cheese-commit is 100% unblocked by siege-approach-regroup-hold?
    (define reg-ch66 (make-squad-registry))
    (for ([u (in-list (append z-front-66 z-rear-66))])
      (hash-set! (squad-registry-tag-owner reg-ch66) (hash-ref u 'id) 'main-army))
    (set-squad-record-state! (hash-ref (squad-registry-squads reg-ch66) 'main-army) 'commit)
    (define int-ch66 (make-default-macro-tactical-intent #:posture 'cheese-commit #:harass-enabled? #f
                                                         #:primary-objective-xy '(150.0 . 150.0)
                                                         #:defend-bases-xy '((32.0 . 32.0) (52.0 . 32.0))))
    (define-values (svs-ch66 _ndc _hbc)
      (step-squad-registry! reg-ch66
                            (build-frame-perception 6000 (append z-front-66 z-rear-66) z-ths66 e-siege-66 '()
                                                    #:supply-used 60 #:supply-cap 80 #:race 'Zerg)
                            owm-sr66 int-ch66))
    (define tmeta-ch66 (hash-ref (squad-registry-tether-map reg-ch66) 0 (hasheq)))
    (check-false (hash-ref tmeta-ch66 'siege-approach-regroup-hold? #f)
                 "W66-P0-1 bypass preservation: cheese-commit never activates siege-approach-regroup-hold?")
    (check-equal? (squad-view-state (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-ch66)) 'commit
                  "W66-P0-1 bypass preservation: cheese-commit stays in 'commit"))

;; -----------------------------------------------------------------------------
;; W67-P1-3: Splash-Adaptive 2-Wing Concaves & Permanent Disjoint-Batch Safety Net
;; -----------------------------------------------------------------------------
(test-case "W67-P1-3A: 16-Marine TvT (vs Siege Tank) & 14-Stalker PvP (vs Colossus) fan into 2 wide concave wings (>=6.5t lat-span, >=4 tags/wing) even after front 4 enter rng - 0.5"
  ;; (1) 16-Marine TvT with front 4 at d = 4.0 (< 4.5 = rng - 0.5) vs 4 Marines + 2 Sieged Tanks
  (define reg-tvt (make-squad-registry))
  (define m-front4
    (for/list ([i (in-range 4)]) (mk-unit 'marine 96.0 (+ 78.5 (* 1.0 i)) #:id (+ 710001 i))))
  (define m-back12
    (append (for/list ([i (in-range 6)]) (mk-unit 'marine 93.5 (+ 78.0 (* 0.8 i)) #:id (+ 710011 i)))
            (for/list ([i (in-range 6)]) (mk-unit 'marine 91.5 (+ 78.0 (* 0.8 i)) #:id (+ 710021 i)))))
  (define tvt-marines (append m-front4 m-back12))
  (define tvt-tags (map (lambda (u) (hash-ref u 'id)) tvt-marines))
  (for ([t (in-list tvt-tags)])
    (hash-set! (squad-registry-tag-owner reg-tvt) t 'main-army))
  (define sq-tvt (hash-ref (squad-registry-squads reg-tvt) 'main-army))
  (set-squad-record-state! sq-tvt 'commit)
  (set-squad-record-objective-x! sq-tvt 100.0)
  (set-squad-record-objective-y! sq-tvt 80.0)
  (define e-tvt
    (append (for/list ([i (in-range 4)]) (mk-unit 'marine 100.0 (+ 78.5 (* 1.0 i)) #:id (+ 719001 i)))
            (list (mk-unit 'siege-tank-sieged 103.0 79.0 #:id 719011)
                  (mk-unit 'siege-tank-sieged 103.0 81.0 #:id 719012))))
  (define sv-tvt (squad-view 'main-army 'commit tvt-tags #f 93.5 80.0 16.0 #f))
  (define fp-tvt (build-frame-perception 12000 tvt-marines '() e-tvt '()
                                         #:supply-used 60 #:supply-cap 90 #:race 'Terran))
  (define bud-tvt (make-default-fairplay-tactical-budget
                   #:frame 12000 #:cam-x 96.0 #:cam-y 80.0 #:camera-fixated? #t
                   #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 2))
  (define bs-tvt (step-squad-micro! reg-tvt (make-squad-ability-state) fp-tvt (list sv-tvt) bud-tvt (make-order-ledger)))
  (define wing-bs-tvt (filter (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-attack-pos)) bs-tvt))
  (check-equal? (length wing-bs-tvt) 2
                "W67-P1-3A: 16-Marine TvT with front 4 already inside rng - 0.5 still fans back-row into 2 concave wings")
  (check-true (and (>= (length (tactical-command-batch-unit-tags (first wing-bs-tvt))) 4)
                   (>= (length (tactical-command-batch-unit-tags (second wing-bs-tvt))) 4))
              "W67-P1-3A: Each TvT concave wing keeps >= 4 tags (FP8 safe)")
  (define tvt-lat-span
    (* 0.5 (abs (- (tactical-command-batch-target-y (first wing-bs-tvt))
                   (tactical-command-batch-target-y (second wing-bs-tvt))))))
  (check-true (>= tvt-lat-span 6.5)
              (format "W67-P1-3A: TvT vs Siege Tank splash widens lat-span >= 6.5t, got ~a" tvt-lat-span))
  (check-true (assert-disjoint-squad-commands! reg-tvt bs-tvt))

  ;; (2) 14-Stalker PvP with front 4 at d = 5.0 (< 5.5 = rng - 0.5) vs 4 Stalkers + 1 Colossus
  (define reg-pvp (make-squad-registry))
  (define s-front4
    (for/list ([i (in-range 4)]) (mk-unit 'stalker 95.0 (+ 78.5 (* 1.0 i)) #:id (+ 720001 i))))
  (define s-back10
    (append (for/list ([i (in-range 5)]) (mk-unit 'stalker 92.5 (+ 78.0 (* 1.0 i)) #:id (+ 720011 i)))
            (for/list ([i (in-range 5)]) (mk-unit 'stalker 90.5 (+ 78.0 (* 1.0 i)) #:id (+ 720021 i)))))
  (define pvp-stalkers (append s-front4 s-back10))
  (define pvp-tags (map (lambda (u) (hash-ref u 'id)) pvp-stalkers))
  (for ([t (in-list pvp-tags)])
    (hash-set! (squad-registry-tag-owner reg-pvp) t 'main-army))
  (define sq-pvp (hash-ref (squad-registry-squads reg-pvp) 'main-army))
  (set-squad-record-state! sq-pvp 'commit)
  (set-squad-record-objective-x! sq-pvp 100.0)
  (set-squad-record-objective-y! sq-pvp 80.0)
  (define e-pvp
    (append (for/list ([i (in-range 4)]) (mk-unit 'stalker 100.0 (+ 78.5 (* 1.0 i)) #:id (+ 729001 i)))
            (list (mk-unit 'colossus 102.0 80.0 #:id 729011))))
  (define sv-pvp (squad-view 'main-army 'commit pvp-tags #f 92.5 80.0 28.0 #f))
  (define fp-pvp (build-frame-perception 12500 pvp-stalkers '() e-pvp '()
                                         #:supply-used 78 #:supply-cap 110 #:race 'Protoss))
  (define bud-pvp (make-default-fairplay-tactical-budget
                   #:frame 12500 #:cam-x 95.0 #:cam-y 80.0 #:camera-fixated? #t
                   #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 2))
  (define bs-pvp (step-squad-micro! reg-pvp (make-squad-ability-state) fp-pvp (list sv-pvp) bud-pvp (make-order-ledger)))
  (define wing-bs-pvp (filter (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-attack-pos)) bs-pvp))
  (check-equal? (length wing-bs-pvp) 2
                "W67-P1-3A: 14-Stalker PvP with front 4 already inside rng - 0.5 still fans back-row into 2 concave wings")
  (check-true (and (>= (length (tactical-command-batch-unit-tags (first wing-bs-pvp))) 4)
                   (>= (length (tactical-command-batch-unit-tags (second wing-bs-pvp))) 4))
              "W67-P1-3A: Each PvP concave wing keeps >= 4 tags (FP8 safe)")
  (define pvp-lat-span
    (* 0.5 (abs (- (tactical-command-batch-target-y (first wing-bs-pvp))
                   (tactical-command-batch-target-y (second wing-bs-pvp))))))
  (check-true (>= pvp-lat-span 6.5)
              (format "W67-P1-3A: PvP vs Colossus splash widens lat-span >= 6.5t, got ~a" pvp-lat-span))
  (check-true (assert-disjoint-squad-commands! reg-pvp bs-pvp)))

(test-case "W67-P1-3B: sanitize-disjoint-squad-batches strips cross-owner & duplicate tags while passing clean batches untouched"
  (define reg-dj (make-squad-registry))
  (for ([t (in-list '(730001 730002 730003 730004))])
    (hash-set! (squad-registry-tag-owner reg-dj) t 'main-army))
  (hash-set! (squad-registry-tag-owner reg-dj) 730050 'detectors-support)
  (hash-set! (squad-registry-tag-owner reg-dj) 730099 'recon-scout)

  ;; (1) Clean batches pass through completely untouched with zero stderr drops
  (define b-clean-1 (tactical-command-batch 'main-army 'viewport-box #t 'batch-attack-pos 'attack '(730001 730002 730003 730004) 0 100.0 80.0 #f))
  (define b-clean-2 (tactical-command-batch 'detectors-support 'viewport-box #t 'batch-move 'move '(730050) 0 94.0 80.0 #f))
  (define clean-err (open-output-string))
  (define clean-out
    (parameterize ([current-error-port clean-err])
      (sanitize-disjoint-squad-batches reg-dj (list b-clean-1 b-clean-2))))
  (check-equal? (length clean-out) 2)
  (check-true (and (eq? (first clean-out) b-clean-1) (eq? (second clean-out) b-clean-2))
              "W67-P1-3B: Clean batches pass through untouched without struct copies")
  (check-equal? (get-output-string clean-err) ""
                "W67-P1-3B: Clean batches emit zero [TACTICS_DISJOINT_DROP] logs")
  (check-true (assert-disjoint-squad-commands! reg-dj clean-out))

  ;; (2) Cross-owner theft (#5187637 class: detectors-support commanding recon-scout tag 730099) & duplicate tags
  (define b-dup-1   (tactical-command-batch 'main-army 'viewport-box #t 'batch-attack-pos 'attack '(730001 730002) 0 100.0 74.0 #f))
  (define b-dup-2   (tactical-command-batch 'main-army 'viewport-box #t 'batch-attack-pos 'attack '(730002 730003 730004) 0 100.0 86.0 #f))
  (define b-dup-3   (tactical-command-batch 'main-army 'control-group #f 'batch-move 'move '(730001) 0 90.0 80.0 #f))
  (define b-mixed   (tactical-command-batch 'detectors-support 'viewport-box #t 'batch-move 'move '(730050 730099) 0 94.0 80.0 #f))
  (define b-stolen  (tactical-command-batch 'detectors-support 'viewport-box #t 'batch-move 'move '(730099) 0 95.0 80.0 #f))
  (define b-archon  (tactical-command-batch 'main-army 'viewport-box #t 'batch-ability-no-target 'archon-warp '(730004 730099) 0 #f #f #f))
  (define dirty-err (open-output-string))
  (define dirty-out
    (parameterize ([current-error-port dirty-err])
      (sanitize-disjoint-squad-batches reg-dj (list b-dup-1 b-dup-2 b-dup-3 b-mixed b-stolen b-archon))))
  (check-equal? (length dirty-out) 3
                "W67-P1-3B: Empty all-duplicate, all-stolen, and incomplete archon-warp batches are dropped cleanly")
  (check-equal? (tactical-command-batch-unit-tags (first dirty-out)) '(730001 730002))
  (check-equal? (tactical-command-batch-unit-tags (second dirty-out)) '(730003 730004)
                "W67-P1-3B: Duplicate tag 730002 stripped while preserving valid tags 730003, 730004")
  (check-equal? (tactical-command-batch-unit-tags (third dirty-out)) '(730050)
                "W67-P1-3B: Cross-owner recon-scout tag 730099 stripped while preserving detectors-support tag 730050")
  (check-true (regexp-match? #rx"\\[TACTICS_DISJOINT_DROP\\]" (get-output-string dirty-err))
              "W67-P1-3B: Dropped invalid tags log [TACTICS_DISJOINT_DROP] to stderr")
  (check-true (assert-disjoint-squad-commands! reg-dj dirty-out)
              "W67-P1-3B: Sanitized output satisfies strict assert-disjoint-squad-commands! invariant"))

;; -----------------------------------------------------------------------------
;; W68-P0-2: Universal Wave-Muster Cohesion Gate & Clean Group Retreat Engine
;; -----------------------------------------------------------------------------
(test-case "W68-P0-2A: Outer 3rd-base wave-muster hold (own-terr? blind spot closed), Main/Nat core breach bypass & broadened >=6-sup non-siege regroup hold"
  ;; (1) Outer 3rd-base fragmented defense: 3 bases (Main 32,32; Nat 54,32; 3rd 94,32).
  ;;     Enemy 16-sup Roach force attacks outer 3rd @(102, 32) (>22t from Main/Nat).
  ;;     Only 4 Stalkers (8 sup, 700v) are at 3rd @(92, 32) while 10 Stalkers (20 sup) rally at @(56, 32) (36t away):
  ;;     local parity = 700 / 1600 = 0.44 < 0.72 and within-10t frac = 8/28 = 0.29 < 0.70 -> MUST hold outer-base muster!
  (define reg-ob68 (make-squad-registry))
  (define p-ths-3b
    (list (mk-bldg 'nexus 32.0 32.0 #:hp 1000.0 #:sh 1000.0)
          (mk-bldg 'nexus 54.0 32.0 #:hp 1000.0 #:sh 1000.0)
          (mk-bldg 'nexus 94.0 32.0 #:hp 1000.0 #:sh 1000.0)))
  (define probes-50 (mk-many 'probe 50 34.0 34.0 2.5))
  (define stk-front-4 (mk-many 'stalker 4 92.0 32.0 1.2))
  (define stk-rear-10 (mk-many 'stalker 10 56.0 32.0 1.8))
  (for ([u (in-list stk-front-4)])
    (hash-set! (squad-registry-tag-owner reg-ob68) (hash-ref u 'id) 'home-defense))
  (for ([u (in-list stk-rear-10)])
    (hash-set! (squad-registry-tag-owner reg-ob68) (hash-ref u 'id) 'reinforce-staging))
  (set-squad-record-state! (hash-ref (squad-registry-squads reg-ob68) 'home-defense) 'commit)
  (set-squad-record-state-entered-frame! (hash-ref (squad-registry-squads reg-ob68) 'home-defense) 12000)
  (define e-roach-8 (mk-many 'roach 8 102.0 32.0 1.6)) ; 16 sup, 800v (Wait: 8*100=800v -> let's use 12 Roaches = 1200v, 24 sup!)
  (define e-roach-12 (mk-many 'roach 12 102.0 32.0 1.8)) ; 24 sup, 1200v -> 700/1200 = 0.58x < 0.72!
  (define owm-ob68 (mk-owm-summary 12040 'Zerg 24.0 1200.0 (hasheq 'hatchery 3) 3))
  (define int-ob68
    (make-default-macro-tactical-intent
     #:posture 'defend-macro #:harass-enabled? #f
     #:primary-objective-xy '(150.0 . 150.0)
     #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0) (94.0 . 32.0))))
  (define-values (svs-ob1 _ndob1 _hbob1)
    (step-squad-registry! reg-ob68
                          (build-frame-perception 12040 (append probes-50 stk-front-4 stk-rear-10)
                                                  p-ths-3b e-roach-12 '()
                                                  #:supply-used 98 #:supply-cap 140 #:race 'Protoss)
                          owm-ob68 int-ob68))
  (define tmeta-ob1 (hash-ref (squad-registry-tether-map reg-ob68) 0 (hasheq)))
  (define hd-ob1 (findf (lambda (sv) (eq? (squad-view-id sv) 'home-defense)) svs-ob1))
  (define sq-re-ob1 (hash-ref (squad-registry-squads reg-ob68) 'reinforce-staging))
  (check-true (hash-ref tmeta-ob1 'outer-base-wave-muster-hold? #f)
              "W68-P0-2A: Fragmented outer 3rd-base defense activates outer-base-wave-muster-hold?")
  (check-not-false hd-ob1)
  (check-true (and (memq (squad-view-state hd-ob1) '(stage retreat regroup)) #t)
              (format "W68-P0-2A: Fragmented outer 3rd-base home-defense holds/backs off to muster instead of trickle-committing (got ~a)"
                      (squad-view-state hd-ob1)))
  (define re-dist-enemy
    (sqrt (+ (expt (- (squad-record-anchor-x sq-re-ob1) 102.0) 2)
             (expt (- (squad-record-anchor-y sq-re-ob1) 32.0) 2))))
  (check-true (>= re-dist-enemy 14.0)
              (format "W68-P0-2A: Outer-base wave-muster anchor (~a t from enemies) clamps strictly outside 14.0t weapon range"
                      re-dist-enemy))

  ;; Five more Stalkers reach the leading four before they reach the
  ;; attack. The other five remain at the natural. Test both sides of
  ;; the arrival boundary without changing group size or enemy strength.
  (define (outer-hold? frame x #:split? [split? #f])
    (define group
      (for/list ([u (in-list (append stk-front-4 stk-rear-10))] [i (in-naturals)])
        (hash-set* u 'x (if split?
                            (cond [(< i 3) 90.0] [(< i 10) x] [else 70.0])
                            (cond [(< i 4) 96.0] [(< i 9) x] [else 56.0]))
                     'y (+ 30.0 (modulo i 5)))))
    (define-values (views _new _breach)
      (step-squad-registry! reg-ob68
                            (build-frame-perception frame (append probes-50 group)
                                                    p-ths-3b e-roach-12 '()
                                                    #:supply-used 98 #:supply-cap 140 #:race 'Protoss)
                            owm-ob68 int-ob68))
    (define hold? (hash-ref (hash-ref (squad-registry-tether-map reg-ob68) 0)
                            'outer-base-wave-muster-hold? #f))
    (when hold?
      (define hd (findf (lambda (s) (eq? (squad-view-id s) 'home-defense)) views))
      (check-not-false (memq (squad-view-state hd) '(stage retreat regroup))))
    hold?)
  ;; Each grouping circle contains at least ten of fourteen Stalkers.
  ;; Only the seven in the middle belong to both.
  (check-true (outer-hold? 12060 78.5 #:split? #t))
  (check-true (outer-hold? 12080 88.0))
  (check-true (outer-hold? 12084 88.5))
  (check-false (outer-hold? 12124 94.0))

  ;; Once the 10 Stalkers physically group with the 4 Stalkers (28 sup / 2450v >= 2.0x > 0.72x & 100% within 10t),
  ;; outer-base-wave-muster-hold? clears and the unified wave commits!
  (define stk-rear-grouped
    (for/list ([u (in-list stk-rear-10)] [i (in-naturals)])
      (hash-set* u 'x (+ 90.0 (* 0.3 (modulo i 5))) 'y (+ 31.0 (* 0.4 (quotient i 5))))))
  (for ([u (in-list stk-rear-grouped)])
    (hash-set! (squad-registry-tag-owner reg-ob68) (hash-ref u 'id) 'home-defense))
  (define-values (svs-ob2 _ndob2 _hbob2)
    (step-squad-registry! reg-ob68
                          (build-frame-perception 12260 (append probes-50 stk-front-4 stk-rear-grouped)
                                                  p-ths-3b e-roach-12 '()
                                                  #:supply-used 98 #:supply-cap 140 #:race 'Protoss)
                          owm-ob68 int-ob68))
  (define tmeta-ob2 (hash-ref (squad-registry-tether-map reg-ob68) 0 (hasheq)))
  (define hd-ob2 (findf (lambda (sv) (eq? (squad-view-id sv) 'home-defense)) svs-ob2))
  (check-false (hash-ref tmeta-ob2 'outer-base-wave-muster-hold? #f)
               "W68-P0-2A: Grouped outer-base wave (>=72% parity & >=70% within 10t) releases outer-base-wave-muster-hold?")
  (check-equal? (squad-view-state hd-ob2) 'commit
                "W68-P0-2A: Released unified outer-base wave commits together")

  ;; (2) Negative guard: Main/Natural core breach (enemies 6t from Natural @(54, 32)) bypasses outer-base-wave-muster-hold?!
  (define reg-core68 (make-squad-registry))
  (for ([u (in-list stk-front-4)])
    (hash-set! (squad-registry-tag-owner reg-core68) (hash-ref u 'id) 'home-defense))
  (define e-nat-breach (mk-many 'roach 8 60.0 32.0 1.5)) ; 6t <= 18t of Natural Nexus @(54, 32)!
  (step-squad-registry! reg-core68
                        (build-frame-perception 12040 (append probes-50 stk-front-4 stk-rear-10)
                                                p-ths-3b e-nat-breach '()
                                                #:supply-used 98 #:supply-cap 140 #:race 'Protoss)
                        owm-ob68 int-ob68)
  (define tmeta-core68 (hash-ref (squad-registry-tether-map reg-core68) 0 (hasheq)))
  (check-false (hash-ref tmeta-core68 'outer-base-wave-muster-hold? #f)
               "W68-P0-2A negative guard: Natural/Main core breach immediately bypasses outer-base-wave-muster-hold?")

  ;; (3) Broadened siege-approach-regroup-hold?: triggers on ANY >=6.0-sup non-siege enemy combat group within 28.0t
  ;;     (Bio/Stalkers/Roaches with ZERO Tanks/Mines/Cyclones/Lurkers) when <65% mobile supply within 10.0t!
  (define reg-ns68 (make-squad-registry))
  (define z-ths68 (list (mk-bldg 'hatchery 32.0 32.0 #:hp 1500.0 #:sh 0.0)
                        (mk-bldg 'hatchery 52.0 32.0 #:hp 1500.0 #:sh 0.0)))
  (define z-f68 (mk-many 'roach 10 106.0 106.0 1.2)) ; 20 sup at front
  (define z-r68 (mk-many 'roach 10 88.0 88.0 1.2))   ; 20 sup 25.4t behind -> 50% < 65% within 10t
  (for ([u (in-list (append z-f68 z-r68))])
    (hash-set! (squad-registry-tag-owner reg-ns68) (hash-ref u 'id) 'main-army))
  (set-squad-record-state! (hash-ref (squad-registry-squads reg-ns68) 'main-army) 'commit)
  ;; Pure Bio (8 Marines + 4 Marauders = 16.0 sup >= 6.0, ZERO Tanks/Cyclones/Mines/Lurkers!) at 21.2t <= 28.0t!
  (define e-bio-16 (append (mk-many 'marine 8 121.0 121.0 1.5)
                           (mk-many 'marauder 4 121.5 120.5 1.5)))
  (define owm-ns68 (mk-owm-summary 12500 'Terran 16.0 900.0 (hasheq 'command-center 2) 2))
  (define int-ns68 (make-default-macro-tactical-intent #:posture 'macro #:harass-enabled? #f
                                                       #:primary-objective-xy '(150.0 . 150.0)
                                                       #:defend-bases-xy '((32.0 . 32.0) (52.0 . 32.0))))
  (define-values (svs-ns68 _ndns _hbns)
    (step-squad-registry! reg-ns68
                          (build-frame-perception 12500 (append z-f68 z-r68) z-ths68 e-bio-16 '()
                                                  #:supply-used 100 #:supply-cap 140 #:race 'Zerg)
                          owm-ns68 int-ns68))
  (define mv-ns68 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-ns68))
  (define tmeta-ns68 (hash-ref (squad-registry-tether-map reg-ns68) 0 (hasheq)))
  (check-true (hash-ref tmeta-ns68 'siege-approach-regroup-hold? #f)
              "W68-P0-2A: Broadened siege-approach-regroup-hold? activates vs >=6.0-sup non-siege Bio group within 28.0t")
  (check-equal? (squad-view-state mv-ns68) 'stage
                "W68-P0-2A: Fragmented army (<65% within 10t) vs non-siege >=6-sup enemy holds 'stage to muster"))

(test-case "W68-P0-2B: Clean Group Retreat Engine latch (losing frontal siege charge <0.65 & parity collapse <0.62), >=15.5t Tank clearance, 112..180f dwell & <=14t link-up wave merge"
  ;; (1) Losing frontal ground charge into entrenched Sieged Tanks triggers cohort-retreat-latched? with >=15.5t clearance
  (define reg-cr68 (make-squad-registry))
  (define z-ths-cr (list (mk-bldg 'hatchery 32.0 32.0 #:hp 1500.0 #:sh 0.0)
                         (mk-bldg 'hatchery 52.0 32.0 #:hp 1500.0 #:sh 0.0)))
  (define drones-44 (mk-many 'drone 44 34.0 34.0 2.0))
  (define roach-charge (mk-many 'roach 10 105.0 100.0 1.2)) ; 20 sup narrow frontal charge at 11t from 5 Sieged Tanks!
  (define reinf-wave   (mk-many 'roach 10 62.0 62.0 1.5))   ; 20 sup waiting in reinforce-staging at safe rear!
  (for ([u (in-list roach-charge)])
    (hash-set! (squad-registry-tag-owner reg-cr68) (hash-ref u 'id) 'main-army))
  (for ([u (in-list reinf-wave)])
    (hash-set! (squad-registry-tag-owner reg-cr68) (hash-ref u 'id) 'reinforce-staging))
  (define msq-cr (hash-ref (squad-registry-squads reg-cr68) 'main-army))
  (set-squad-record-state! msq-cr 'commit)
  (set-squad-record-state-entered-frame! msq-cr 15000)
  (define e-tank-wall (append (mk-many 'siege-tank-sieged 5 116.0 100.0 1.4)
                              (mk-many 'marine 12 114.5 100.0 1.5)))
  (define owm-cr68 (mk-owm-summary 15040 'Terran 27.0 1975.0 (hasheq 'orbital-command 2) 2))
  (define int-cr68 (make-default-macro-tactical-intent #:posture 'counter-timing #:timing-attack-ready? #t #:harass-enabled? #f
                                                       #:primary-objective-xy '(150.0 . 150.0)
                                                       #:defend-bases-xy '((32.0 . 32.0) (52.0 . 32.0))))
  (define-values (svs-cr1 _ndcr1 _hbcr1)
    (step-squad-registry! reg-cr68
                          (build-frame-perception 15040 (append drones-44 roach-charge reinf-wave)
                                                  z-ths-cr e-tank-wall '()
                                                  #:supply-used 96 #:supply-cap 130 #:race 'Zerg)
                          owm-cr68 int-cr68))
  (define mv-cr1 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-cr1))
  (define rv-cr1 (findf (lambda (sv) (eq? (squad-view-id sv) 'reinforce-staging)) svs-cr1))
  (define tmeta-cr1 (hash-ref (squad-registry-tether-map reg-cr68) 0 (hasheq)))
  (check-true (hash-ref tmeta-cr1 'cohort-retreat-latched? #f)
              "W68-P0-2B: Losing frontal ground charge into Sieged Tanks latches cohort-retreat-latched?")
  (check-true (and (memq 'main-army (hash-ref tmeta-cr1 'cohort-retreat-sids '())) #t)
              "W68-P0-2B: main-army is published in cohort-retreat-sids")
  (check-equal? (squad-view-state mv-cr1) 'retreat
                "W68-P0-2B: main-army enters unified 'retreat on losing frontal siege charge")
  (check-not-false rv-cr1
                   "W68-P0-2B: Distant waiting reinforce-staging wave stays staged (does NOT trickle forward into Tanks)")
  (define cr-anc-tank-dist
    (sqrt (+ (expt (- (squad-record-anchor-x msq-cr) 116.0) 2)
             (expt (- (squad-record-anchor-y msq-cr) 100.0) 2))))
  (check-true (>= cr-anc-tank-dist 15.5)
              (format "W68-P0-2B: Cohort retreat anchor (~a t from Sieged Tanks) stands strictly outside 15.5t Tank fire ring"
                      cr-anc-tank-dist))

  ;; (2) Dwell persistence inside 112f window: +60f later while pulling back at (98, 94) (19t from Tanks), still latched!
  (define roach-mid-ret
    (for/list ([u (in-list roach-charge)] [i (in-naturals)])
      (hash-set* u 'x (+ 98.0 (* 0.25 (modulo i 5))) 'y (+ 94.0 (* 0.25 (quotient i 5))))))
  (define-values (svs-cr2 _ndcr2 _hbcr2)
    (step-squad-registry! reg-cr68
                          (build-frame-perception 15100 (append drones-44 roach-mid-ret reinf-wave)
                                                  z-ths-cr e-tank-wall '()
                                                  #:supply-used 96 #:supply-cap 130 #:race 'Zerg)
                          owm-cr68 int-cr68))
  (define mv-cr2 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-cr2))
  (check-equal? (squad-view-state mv-cr2) 'retreat
                "W68-P0-2B: Cohort retreat dwell holds 'retreat across 112f minimum escape window")

  ;; (3) Physical <=14t link-up merge: once retreating survivors reach (68, 68) (8.5t <= 14.0t from reinforce-staging @(62, 62)),
  ;;     Step 4 Convoy Merge Law merges reinforce-staging cleanly into main-army as ONE unified wave!
  (define roach-linked
    (for/list ([u (in-list roach-charge)] [i (in-naturals)])
      (hash-set* u 'x (+ 68.0 (* 0.25 (modulo i 5))) 'y (+ 68.0 (* 0.25 (quotient i 5))))))
  (define-values (svs-cr3 _ndcr3 _hbcr3)
    (step-squad-registry! reg-cr68
                          (build-frame-perception 15140 (append drones-44 roach-linked reinf-wave)
                                                  z-ths-cr e-tank-wall '()
                                                  #:supply-used 96 #:supply-cap 130 #:race 'Zerg)
                          owm-cr68 int-cr68))
  (define mv-cr3 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-cr3))
  (define rv-cr3 (findf (lambda (sv) (eq? (squad-view-id sv) 'reinforce-staging)) svs-cr3))
  (check-false rv-cr3
               "W68-P0-2B: Once retreating cohort physically reaches <=14t of waiting reinforce-staging wave, waves merge cleanly")
  (check-equal? (length (squad-view-unit-tags mv-cr3)) 20
                "W68-P0-2B: Merged unified wave contains all 20 Roaches (10 survivors + 10 staged reinforcements)")

  ;; (4) Local parity collapse (<0.62) without siege units also latches Clean Group Retreat Engine!
  (define reg-pc68 (make-squad-registry))
  (define p-ths-pc (list (mk-bldg 'nexus 32.0 32.0 #:hp 1000.0 #:sh 1000.0)
                         (mk-bldg 'nexus 54.0 32.0 #:hp 1000.0 #:sh 1000.0)))
  (define p-small-4 (mk-many 'stalker 4 100.0 100.0 1.2)) ; 700v, 8 sup
  (for ([u (in-list p-small-4)])
    (hash-set! (squad-registry-tag-owner reg-pc68) (hash-ref u 'id) 'main-army))
  (set-squad-record-state! (hash-ref (squad-registry-squads reg-pc68) 'main-army) 'commit)
  (define e-big-28 (append (mk-many 'stalker 10 110.0 100.0 1.8)
                           (mk-many 'immortal 2 110.5 100.5 1.2))) ; 2450v -> 700/2450 = 0.29x < 0.62!
  (define owm-pc68 (mk-owm-summary 15500 'Protoss 28.0 2450.0 (hasheq 'nexus 2) 2))
  (define int-pc68 (make-default-macro-tactical-intent #:posture 'macro #:harass-enabled? #f
                                                       #:primary-objective-xy '(150.0 . 150.0)
                                                       #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
  (define-values (svs-pc _ndpc _hbpc)
    (step-squad-registry! reg-pc68
                          (build-frame-perception 15500 (append (mk-many 'probe 44 34.0 34.0 2.0) p-small-4)
                                                  p-ths-pc e-big-28 '()
                                                  #:supply-used 60 #:supply-cap 90 #:race 'Protoss)
                          owm-pc68 int-pc68))
  (define mv-pc (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-pc))
  (define tmeta-pc (hash-ref (squad-registry-tether-map reg-pc68) 0 (hasheq)))
  (check-true (hash-ref tmeta-pc 'cohort-retreat-latched? #f)
              "W68-P0-2B: Local parity collapse (<0.62) without siege units latches Clean Group Retreat Engine")
  (check-equal? (squad-view-state mv-pc) 'retreat
                "W68-P0-2B: Parity-collapsed squad immediately enters unified 'retreat"))

;; -----------------------------------------------------------------------------
;; W69-P0-1: Forward-Staging <=38t Proportional Peel, Zero Muster Deadlock &
;;           Zero Slow-Siege Pull (Terran Bio-Tank vs Multi-Prong Drop/Runby)
;; -----------------------------------------------------------------------------
(test-case "W69-P0-1: Forward-staging Terran Bio-Tank (<=38t from Main, >22t from breached 3rd) carves 1.30x mobile Bio without pulling Siege Tanks, deadlocking muster, or hijacking main-army"
  (define reg-t69 (make-squad-registry))
  (define t-ths-3
    (list (mk-bldg 'orbital-command 32.0 32.0 #:hp 1500.0 #:sh 0.0)
          (mk-bldg 'orbital-command 54.0 32.0 #:hp 1500.0 #:sh 0.0)
          (mk-bldg 'orbital-command 94.0 32.0 #:hp 1500.0 #:sh 0.0)))
  (define scvs-69
    (append (mk-many 'scv 16 32.0 30.0 2.0)
            (mk-many 'scv 16 54.0 30.0 2.0)
            (mk-many 'scv 16 94.0 30.0 2.0)))
  ;; Main-army at forward staging (52, 62): 36.1t <= 38.0t from Main (old >38t Main-only gate FAILED!),
  ;; yet 30.1t > 22.0t from Natural @(54, 32) and 51.6t > 22.0t from breached 3rd base @(94, 32)!
  (define tanks-6 (mk-many 'siege-tank 6 52.0 62.0 1.5)) ; 18 sup, 1650v (SLOW SIEGE: NEVER PULL!)
  (define mars-24 (mk-many 'marine 24 53.0 61.0 2.0))    ; 24 sup, 1200v
  (define mara-8 (mk-many 'marauder 8 51.5 61.5 1.8))    ; 16 sup, 1000v -> main-army = 58 sup, 3850v
  (define main-t69 (append tanks-6 mars-24 mara-8))
  (define reinf-t69 (mk-many 'marine 6 48.0 34.0 1.5))   ; 6 sup, 300v fresh staging at Natural
  (for ([u (in-list main-t69)])
    (hash-set! (squad-registry-tag-owner reg-t69) (hash-ref u 'id) 'main-army)
    (hash-set! (squad-registry-tag-assigned-frame reg-t69) (hash-ref u 'id) 13000))
  (for ([u (in-list reinf-t69)])
    (hash-set! (squad-registry-tag-owner reg-t69) (hash-ref u 'id) 'reinforce-staging)
    (hash-set! (squad-registry-tag-assigned-frame reg-t69) (hash-ref u 'id) 13000))
  (define msq-t69 (hash-ref (squad-registry-squads reg-t69) 'main-army))
  (set-squad-record-state! msq-t69 'commit)
  (set-squad-record-state-entered-frame! msq-t69 13000)
  (set-squad-record-objective-x! msq-t69 148.0)
  (set-squad-record-objective-y! msq-t69 148.0)
  ;; Loaded 1-Medivac drop (cargo=8 -> 200+400 = 600v) hitting 3rd base @(94, 34) + 3-Zealot runby @(56, 33) [300v] -> 900v total (<=0.45 * 3850 = 1732v)!
  (define loaded-drop (list (mk-unit 'medivac 94.0 34.0 #:flying? #t #:cargo 8)))
  (define runby-3z (mk-many 'zealot 3 56.0 33.0 1.2))
  (define owm-t69 (mk-owm-summary 13200 'Protoss 32.0 2200.0 (hasheq 'nexus 3) 3))
  (define int-t69
    (make-default-macro-tactical-intent
     #:posture 'counter-timing #:timing-attack-ready? #t #:harass-enabled? #f
     #:primary-objective-xy '(148.0 . 148.0)
     #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0) (94.0 . 32.0))))
  (define-values (svs-t69 _ndt69 hb-t69)
    (step-squad-registry! reg-t69
                          (build-frame-perception 13200 (append scvs-69 main-t69 reinf-t69)
                                                  t-ths-3 (append loaded-drop runby-3z)
                                                  (list (mk-bldg 'nexus 148.0 148.0))
                                                  #:supply-used 112 #:supply-cap 150 #:race 'Terran)
                          owm-t69 int-t69))
  (check-true hb-t69)
  (define tmeta-t69 (hash-ref (squad-registry-tether-map reg-t69) 0 (hasheq)))
  (check-true (hash-ref tmeta-t69 'proportional-home-peel? #f)
              "W69-P0-1: Forward-staging main-army <=38t from Main (>22t from breached 3rd) activates proportional-home-peel?")
  (check-false (hash-ref tmeta-t69 'outer-base-wave-muster-hold? #f)
               "W69-P0-1: Bounded <=0.45x base drop/runby is NEVER deadlocked by outer-base-wave-muster-hold?")
  (define ma-t69 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-t69))
  (define hd-t69 (findf (lambda (sv) (eq? (squad-view-id sv) 'home-defense)) svs-t69))
  (check-not-false ma-t69)
  (check-not-false hd-t69)
  (check-true (>= (squad-view-supply ma-t69) (* 0.65 58.0))
              (format "W69-P0-1: 'main-army retains >=65%% supply (got ~a of 58.0)" (squad-view-supply ma-t69)))
  (check-true (and (> (squad-record-objective-x msq-t69) 55.0)
                   (> (squad-record-objective-y msq-t69) 64.0))
              (format "W69-P0-1: 'main-army objective advances forward toward (148,148) (got ~a, ~a), not hijacked south to y=33 breach"
                      (squad-record-objective-x msq-t69) (squad-record-objective-y msq-t69)))
  (define tank-tags (map (lambda (u) (hash-ref u 'id)) tanks-6))
  (check-false (ormap (lambda (tt) (memv tt (squad-view-unit-tags hd-t69))) tank-tags)
               "W69-P0-1: Zero Siege Tanks pulled into 'home-defense")
  (check-true (>= (length (squad-view-unit-tags hd-t69)) 4)
              "W69-P0-1: Local Bio intercept satisfies >=4 FP8 batch floor")
  (check-equal? (squad-view-state hd-t69) 'commit
                "W69-P0-1: Local Bio intercept commits immediately against loaded drop/runby")

  ;; Also verify transport-drop-micro plan-counter-drop-defense uses 1.30x multiplier and excludes slow siege units!
  (define cdp (plan-counter-drop-defense (append main-t69 reinf-t69 t-ths-3) loaded-drop))
  (check-true (< (abs (- COUNTER-DROP-DEFENSE-POWER-MULT 1.30)) 1e-6))
  (check-true (pair? (counter-drop-plan-orders cdp))
              "W69-P0-1: plan-counter-drop-defense assigns mobile interceptors")
  (check-false (ormap (lambda (ord) (memq (counter-drop-order-unit-type ord) '(siege-tank siege-tank-sieged)))
                      (counter-drop-plan-orders cdp))
               "W69-P0-1: plan-counter-drop-defense excludes slow siege units"))

;; -----------------------------------------------------------------------------
;; Wave 70 Cohesion Integration: 1:11 Pro Snowball Finisher & Early 4s
;; Negative-Slope Cohort Retreat + Reinforcement Muster Hold
;; -----------------------------------------------------------------------------
(test-case "Cohesion: 1:11 Pro Snowball Finisher bypasses pre-contact 'stage stalls; 4s negative-slope breakoff holds reinforcements at muster"
  ;; (1) 1:11 Pro Snowball Finisher (>=9:00, >=1.60x army, >=1.25x income, sup>=55) drives spread main-army
  ;;     directly into 'commit onto newest enemy mining expansion while cg2 clamps opposite outer base!
  (define reg-sb70 (make-squad-registry))
  (define z-ths-sb70
    (list (mk-bldg 'hive 32.0 32.0 #:hp 2500.0 #:sh 0.0)
          (mk-bldg 'hatchery 54.0 32.0 #:hp 1500.0 #:sh 0.0)
          (mk-bldg 'hatchery 32.0 62.0 #:hp 1500.0 #:sh 0.0)))
  (define drones-sb70 (mk-many 'drone 66 34.0 34.0 2.5))
  (define main-sb70
    (append (mk-many 'roach 20 112.0 96.0 3.5) ; 40 sup, 2000v
            (mk-many 'hydralisk 14 102.0 96.0 3.5) ; 28 sup, 2100v (spread >9t to test precontact bypass!)
            (mk-many 'zergling 12 114.0 96.0 1.5))) ; 6 sup, 300v -> 74 sup, 4400v >= 1.60 * 1600v!
  (for ([u (in-list main-sb70)])
    (hash-set! (squad-registry-tag-owner reg-sb70) (hash-ref u 'id) 'main-army))
  (define msq-sb70 (hash-ref (squad-registry-squads reg-sb70) 'main-army))
  (set-squad-record-state! msq-sb70 'stage)
  (set-squad-record-state-entered-frame! msq-sb70 13000)
  (define owm-sb70 (make-opponent-world-model 'Terran))
  (hash-set! (opponent-world-model-known-bldgs owm-sb70) 9701
             (tracked-enemy-bldg 9701 'orbital-command 'orbital-command 155.0 155.0 1500.0 1.0 0 0 0 #t #f 1500 13100 0))
  (hash-set! (opponent-world-model-known-bldgs owm-sb70) 9702
             (tracked-enemy-bldg 9702 'orbital-command 'orbital-command 132.0 155.0 1500.0 1.0 0 0 0 #t #f 4500 13100 0))
  (hash-set! (opponent-world-model-known-bldgs owm-sb70) 9703
             (tracked-enemy-bldg 9703 'orbital-command 'orbital-command 96.0 155.0 1500.0 1.0 0 0 0 #t #f 8200 13100 0))
  (hash-set! (opponent-world-model-known-bldgs owm-sb70) 9704
             (tracked-enemy-bldg 9704 'orbital-command 'orbital-command 155.0 96.0 1500.0 1.0 0 0 0 #t #f 12200 13180 0))
  (set-opponent-world-model-last-summary!
   owm-sb70 (mk-owm-summary 13200 'Terran 26.0 1600.0 (hasheq 'orbital-command 4) 4))
  (define int-sb70
    (make-default-macro-tactical-intent
     #:posture 'macro #:harass-enabled? #t
     #:primary-objective-xy '(155.0 . 155.0)
     #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0) (32.0 . 62.0))))
  (define-values (svs-sb70 _ndsb70 _hbsb70)
    (step-squad-registry! reg-sb70
                          (build-frame-perception 13200 (append drones-sb70 main-sb70) z-ths-sb70 '() '()
                                                  #:supply-used 140 #:supply-cap 180 #:race 'Zerg)
                          owm-sb70 int-sb70
                          #:ally-upgrades '(zerglingmovementspeed)))
  (define mv-sb70 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-sb70))
  (define hv-sb70 (findf (lambda (sv) (eq? (squad-view-id sv) 'harass-prong-a)) svs-sb70))
  (check-not-false mv-sb70)
  (check-not-false hv-sb70)
  (check-equal? (squad-view-state mv-sb70) 'commit
                "Snowball finisher bypasses pre-contact cohesion 'stage stall into immediate 'commit")

  ;; (2) Early 4.0s (90f) negative-slope breakoff latches cohort 'retreat AND holds reinforce-staging in 'regroup!
  (define reg-ns70 (make-squad-registry))
  (define front-10 (mk-many 'stalker 10 118.0 118.0 1.4)) ; 1750v
  (define reinf-6  (mk-many 'stalker 6 52.0 34.0 1.2))    ; 12 sup waiting at Natural
  (for ([u (in-list front-10)]) (hash-set! (squad-registry-tag-owner reg-ns70) (hash-ref u 'id) 'main-army))
  (for ([u (in-list reinf-6)])  (hash-set! (squad-registry-tag-owner reg-ns70) (hash-ref u 'id) 'reinforce-staging))
  (define msq-ns70 (hash-ref (squad-registry-squads reg-ns70) 'main-army))
  (set-squad-record-state! msq-ns70 'commit)
  (set-squad-record-state-entered-frame! msq-ns70 14000)
  (define p-ths-ns70 (list (mk-bldg 'nexus 32.0 32.0 #:hp 1000.0 #:sh 1000.0)
                           (mk-bldg 'nexus 54.0 32.0 #:hp 1000.0 #:sh 1000.0)))
  (define probes-ns70 (mk-many 'probe 44 34.0 34.0 2.0))
  (define e-imm-6 (mk-many 'immortal 6 125.0 118.0 1.4)) ; 1650v anti-armor wall
  (define owm-ns70 (mk-owm-summary 14020 'Protoss 24.0 1650.0 (hasheq 'nexus 2) 2))
  (define int-ns70 (make-default-macro-tactical-intent #:posture 'macro #:harass-enabled? #f
                                                       #:primary-objective-xy '(150.0 . 150.0)
                                                       #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
  (step-squad-registry! reg-ns70
                        (build-frame-perception 14020 (append probes-ns70 front-10 reinf-6) p-ths-ns70 e-imm-6 '()
                                                #:supply-used 76 #:supply-cap 110 #:race 'Protoss)
                        owm-ns70 int-ns70)
  ;; +50f (<90f): 3 Stalkers die (525v lost vs 0v enemy lost), 7 of 10 Stalkers survive (70% >= 60%, 1225/1650 = 0.742 < 0.80!)
  (define-values (svs-ns70-2 _ndns70 _hbns70)
    (step-squad-registry! reg-ns70
                          (build-frame-perception 14070 (append probes-ns70 (drop front-10 3) reinf-6) p-ths-ns70 e-imm-6 '()
                                                  #:supply-used 70 #:supply-cap 110 #:race 'Protoss)
                          owm-ns70 int-ns70))
  (define mv-ns70-2 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-ns70-2))
  (define rv-ns70-2 (findf (lambda (sv) (eq? (squad-view-id sv) 'reinforce-staging)) svs-ns70-2))
  (check-equal? (squad-view-state mv-ns70-2) 'retreat
                "4s negative-slope breakoff pulls main-army into unified 'retreat at 70% retention")
  (check-not-false rv-ns70-2)
  (check-equal? (squad-view-state rv-ns70-2) 'regroup
                "reinforce-staging holds in 'regroup at rear muster instead of streaming into retreating fight"))

;; -----------------------------------------------------------------------------
;; Anti-Tempest 16.5t Muster-Then-Dive Cohesion & Combat-Sim Poke-Bleed Penalty
;; -----------------------------------------------------------------------------
(test-case "Cohesion: Anti-Tempest 16.5t standoff muster blocks <80% trickle/poke-bleed and dives cleanly once >=80% cohesive"
  ;; (1) combat-sim poke-bleed check: fragmented <80% Stalkers in 11..15t Tempest+Battery deadzone
  ;;     receive >=16.5t standoff-radius and strictly worse trade-ratio than >=80% cohesive dive pack
  (define e-tempests-3
    (list (mk-unit 'tempest 130.0 100.0 #:flying? #t)
          (mk-unit 'tempest 130.5 101.2 #:flying? #t)
          (mk-unit 'tempest 130.5 98.8 #:flying? #t)))
  (define e-bats-2
    (list (mk-bldg 'shield-battery 131.5 100.5 #:hp 150.0 #:sh 150.0)
          (mk-bldg 'shield-battery 131.5 99.5 #:hp 150.0 #:sh 150.0)))
  (define stks-frag-12
    (append (mk-many 'stalker 5 117.5 100.0 1.0)   ; 41.7% in 12.5t Tempest poke zone
            (mk-many 'stalker 7 104.0 100.0 1.2))) ; 58.3% trailing 13.5t behind
  (define stks-cohesive-12
    (mk-many 'stalker 12 117.5 100.0 1.2))         ; 100% >= 80% cohesive dive pack
  (define v-frag-tp
    (simulate-squad-engagement stks-frag-12 e-tempests-3 #:enemy-buildings e-bats-2))
  (define v-coh-tp
    (simulate-squad-engagement stks-cohesive-12 e-tempests-3 #:enemy-buildings e-bats-2))
  (check-true (>= (sim-verdict-standoff-radius v-frag-tp) 16.5)
              "combat-sim enforces >=16.5t standoff radius against 14.0t Tempests")
  (check-true (< (sim-verdict-trade-ratio v-frag-tp) (sim-verdict-trade-ratio v-coh-tp))
              "combat-sim penalizes fragmented <80% Tempest poke-bleed trickle vs cohesive dive")

  ;; (2) squad-registry: even at 70% front cohesion (>=65% standard floor, <80% Tempest floor!),
  ;;     Corruptor cohort holds 'stage >=16.5t outside Tempests, then commits once >=80% grouped!
  (define reg-tp (make-squad-registry))
  (define z-ths-tp
    (list (mk-bldg 'hive 32.0 32.0 #:hp 2500.0 #:sh 0.0)
          (mk-bldg 'hatchery 54.0 32.0 #:hp 1500.0 #:sh 0.0)
          (mk-bldg 'hatchery 32.0 62.0 #:hp 1500.0 #:sh 0.0)))
  (define drones-tp (mk-many 'drone 54 34.0 34.0 2.0))
  ;; 7 Corruptors @(116, 100) + 3 Corruptors trailing @(100, 100) -> 70% < 80% Tempest cohesion floor!
  (define corr-front-7 (mk-many 'corruptor 7 116.0 100.0 1.2 #:flying? #t))
  (define corr-trail-3 (mk-many 'corruptor 3 100.0 100.0 1.0 #:flying? #t))
  (for ([u (in-list (append corr-front-7 corr-trail-3))])
    (hash-set! (squad-registry-tag-owner reg-tp) (hash-ref u 'id) 'main-army))
  (define msq-tp (hash-ref (squad-registry-squads reg-tp) 'main-army))
  (set-squad-record-state! msq-tp 'commit)
  (set-squad-record-state-entered-frame! msq-tp 14900)
  (define owm-tp (mk-owm-summary 15000 'Protoss 15.0 1100.0 (hasheq 'nexus 3 'fleet-beacon 1) 3))
  (define int-tp
    (make-default-macro-tactical-intent
     #:posture 'macro #:timing-attack-ready? #t #:harass-enabled? #f
     #:primary-objective-xy '(145.0 . 100.0)
     #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0) (32.0 . 62.0))))
  (define-values (svs-tp1 _ndtp1 _hbtp1)
    (step-squad-registry! reg-tp
                          (build-frame-perception 15000 (append drones-tp corr-front-7 corr-trail-3)
                                                  z-ths-tp e-tempests-3 e-bats-2
                                                  #:supply-used 94 #:supply-cap 140 #:race 'Zerg)
                          owm-tp int-tp))
  (define mv-tp1 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-tp1))
  (define tm-tp1 (hash-ref (squad-registry-tether-map reg-tp) 0 (hasheq)))
  (check-true (or (hash-ref tm-tp1 'siege-approach-regroup-hold? #f)
                  (hash-ref tm-tp1 'offbase-drip-feed-muster-hold? #f))
              "70% (<80%) Corruptor cohort activates anti-Tempest wave-muster hold")
  (check-equal? (squad-view-state mv-tp1) 'stage
                "70% (<80%) Corruptor cohort drops from 'commit to 'stage to muster outside Tempests")
  (define anc-dist-tp
    (dist2d (squad-record-anchor-x msq-tp) (squad-record-anchor-y msq-tp) 130.0 100.0))
  (check-true (>= anc-dist-tp 16.4)
              (format "Anti-Tempest muster anchor (~at) stands >=16.5t outside 14.0t Tempest range" anc-dist-tp))

  ;; Once trailing 3 Corruptors close in (10/10 = 100% >= 80% cohesion), muster clears & squad commits to dive!
  (define corr-grouped-3
    (for/list ([u (in-list corr-trail-3)] [i (in-naturals)])
      (hash-set* u 'x (+ 115.2 (* 0.4 i)) 'y 100.4)))
  (define-values (svs-tp2 _ndtp2 _hbtp2)
    (step-squad-registry! reg-tp
                          (build-frame-perception 15030 (append drones-tp corr-front-7 corr-grouped-3)
                                                  z-ths-tp e-tempests-3 e-bats-2
                                                  #:supply-used 94 #:supply-cap 140 #:race 'Zerg)
                          owm-tp int-tp))
  (define mv-tp2 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-tp2))
  (define tm-tp2 (hash-ref (squad-registry-tether-map reg-tp) 0 (hasheq)))
  (check-false (hash-ref tm-tp2 'siege-approach-regroup-hold? #f))
  (check-false (hash-ref tm-tp2 'offbase-drip-feed-muster-hold? #f))
  (check-equal? (squad-view-state mv-tp2) 'commit
                ">=80% cohesive Corruptor cohort immediately transitions into 'commit dive onto Tempests"))

;; -----------------------------------------------------------------------------
;; On-Base (own-terr? = #t) >=5-Siege-Tank Synchronized Break & <45% TH Save Bypass
;; -----------------------------------------------------------------------------
(test-case "Cohesion: On-base >=5-Siege-Tank muster eliminates single-file trickle, releases after 90f/cohesion with concave flag, and bypasses when TH HP <45%"
  (define z-ths-tk
    (list (mk-bldg 'lair 32.0 32.0 #:hp 2000.0 #:sh 0.0)
          (mk-bldg 'hatchery 54.0 32.0 #:hp 1350.0 #:sh 0.0) ; 90% HP >= 45%
          (mk-bldg 'hatchery 32.0 62.0 #:hp 1500.0 #:sh 0.0)))
  (define drones-tk (mk-many 'drone 48 33.0 33.0 2.0))
  ;; 5 Sieged Tanks + 6 Marines entrenched 13.5t outside Natural @(67.5, 32.0) (inside own-terr? <=38t of Main & Nat!)
  (define e-siege-nat
    (append (mk-many 'siege-tank-sieged 5 67.5 32.0 1.2)
            (mk-many 'marine 6 65.5 32.0 1.2)))
  ;; Split defenders: 5 Roaches @(53, 32) (<0.75x vanguard parity vs 5 Tanks + 6 Marines) + 12 Ravagers/Roaches 22t behind @(32, 34)
  (define def-front-5 (mk-many 'roach 5 53.0 32.0 1.0))
  (define def-rear-12
    (append (mk-many 'ravager 6 32.0 34.0 1.2)
            (mk-many 'roach 6 33.0 35.0 1.2)))
  (define owm-tk (mk-owm-summary 14000 'Terran 26.0 1750.0 (hasheq 'orbital-command 2) 5))
  (define int-tk
    (make-default-macro-tactical-intent
     #:posture 'defend-rush #:harass-enabled? #f
     #:primary-objective-xy '(67.5 . 32.0)
     #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0) (32.0 . 62.0))))

  ;; (1) Split defenders (<0.75x vanguard parity, Nat Hatchery at 90% HP >= 45%) activate onbase-tank-sync-muster-hold?
  (define reg-tk1 (make-squad-registry))
  (define-values (svs-tk1 _ndtk1 _hbtk1)
    (step-squad-registry! reg-tk1
                          (build-frame-perception 14000 (append drones-tk def-front-5 def-rear-12)
                                                  z-ths-tk e-siege-nat '()
                                                  #:supply-used 94 #:supply-cap 130 #:race 'Zerg)
                          owm-tk int-tk))
  (define tm-tk1 (hash-ref (squad-registry-tether-map reg-tk1) 0 (hasheq)))
  (check-true (>= (hash-ref tm-tk1 'onbase-sieged-tank-cnt 0) 5)
              "Detects >=5 sieged enemy Tanks entrenched inside own-base territory")
  (check-true (hash-ref tm-tk1 'onbase-tank-sync-muster-hold? #f)
              "On-base 5-Tank siege with <0.75x vanguard parity & >=45% TH HP activates onbase-tank-sync-muster-hold?")
  (define (unit-price sym) (sim-unit-profile-value (lookup-sim-unit-profile sym)))
  (define enemy-price (+ (* 5 (unit-price 'siege-tank-sieged)) (* 6 (unit-price 'marine))))
  (check-= (hash-ref tm-tk1 'onbase-tank-vg-parity)
           (/ (* 5 (unit-price 'roach)) enemy-price) 0.0001
           "Only the five forward Roaches can fight at first contact")
  (define hd-tk1 (findf (lambda (sv) (eq? (squad-view-id sv) 'home-defense)) svs-tk1))
  (define ma-tk1 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-tk1))
  (for ([sv (in-list (filter values (list hd-tk1 ma-tk1)))])
    (check-true (not (eq? (squad-view-state sv) 'commit))
                "Split defenders hold muster outside 15.5t Tank fire instead of feeding 1-by-1"))

  ;; Replay the split independently to separate timeout from convergence.
  (define reg-timeout (make-squad-registry))
  (for ([frame '(14000 14080 14096)])
    (step-squad-registry! reg-timeout
                          (build-frame-perception frame (append drones-tk def-front-5 def-rear-12)
                                                  z-ths-tk e-siege-nat '()
                                                  #:supply-used 94 #:supply-cap 130 #:race 'Zerg)
                          owm-tk int-tk)
    (define tm (hash-ref (squad-registry-tether-map reg-timeout) 0))
    (check-equal? (hash-ref tm 'onbase-tank-sync-muster-hold?) (< frame 14090)
                  "Waiting for reinforcements is bounded even when they never arrive"))

  ;; Grouping before the timeout should suffice for release.
  (define def-grouped-17
    (append (mk-many 'ravager 6 51.5 31.0 1.2)
            (mk-many 'roach 11 52.0 33.0 1.4)))
  (define-values (svs-tk2 _ndtk2 _hbtk2)
    (step-squad-registry! reg-tk1
                          (build-frame-perception 14032 (append drones-tk def-grouped-17)
                                                  z-ths-tk e-siege-nat '()
                                                  #:supply-used 94 #:supply-cap 130 #:race 'Zerg)
                          owm-tk int-tk))
  (define tm-tk2 (hash-ref (squad-registry-tether-map reg-tk1) 0 (hasheq)))
  (check-false (hash-ref tm-tk2 'onbase-tank-sync-muster-hold? #f)
               "Convergence clears the hold before timeout")
  (check-true (hash-ref tm-tk2 'onbase-tank-sync-concave? #f)
              "Synchronized on-base >=5-Tank break publishes onbase-tank-sync-concave? = #t")

  ;; (3) Emergency save bypass: if threatened Natural Hatchery HP is <45% (450 / 1500 = 30%), hold immediately clears!
  (define z-ths-low
    (list (mk-bldg 'lair 32.0 32.0 #:hp 2000.0 #:sh 0.0)
          (hash-set* (mk-bldg 'hatchery 54.0 32.0 #:hp 1500.0 #:sh 0.0) 'hp 450.0 'health 450.0)
          (mk-bldg 'hatchery 32.0 62.0 #:hp 1500.0 #:sh 0.0)))
  (define reg-tk-save (make-squad-registry))
  (step-squad-registry! reg-tk-save
                        (build-frame-perception 14000 (append drones-tk def-front-5 def-rear-12)
                                                z-ths-low e-siege-nat '()
                                                #:supply-used 94 #:supply-cap 130 #:race 'Zerg)
                        owm-tk int-tk)
  (check-false (hash-ref (hash-ref (squad-registry-tether-map reg-tk-save) 0 (hasheq))
                         'onbase-tank-sync-muster-hold? #f)
               "Threatened TownHall HP <45% immediately bypasses on-base Tank muster wait for emergency save"))

;; -----------------------------------------------------------------------------
;; W72-P0-3.1A & P0-3.1B: Outer-Expansion Abandon & Parity-Gated Inner Regroup Unlatch
;; -----------------------------------------------------------------------------
(test-case "W72-P0-3.1: Losing outer-base fight (>26t from Main/Nat on >=3 bases, <0.72 parity, >1.55x 4s loss) breaks off to inner muster and holds 'stage past 8.0s until >=0.82x parity, 18.0s timeout, or core TH <50% HP"
  (define z-ths-4b
    (list (mk-bldg 'hive 32.0 32.0 #:hp 2500.0 #:sh 0.0)
          (mk-bldg 'hatchery 54.0 32.0 #:hp 1500.0 #:sh 0.0)
          (mk-bldg 'hatchery 32.0 64.0 #:hp 1500.0 #:sh 0.0)
          (mk-bldg 'hatchery 96.0 36.0 #:hp 1500.0 #:sh 0.0))) ; 4th base >42t from Nat & >64t from Main!
  (define drones-4b (mk-many 'drone 56 34.0 33.0 2.0))
  ;; Initial 14 Roaches (1400v) defending 4th base @(94, 36) against overwhelming 8 Immortals + 8 Stalkers (3600v -> ~0.39x < 0.72x parity!)
  (define roaches-14 (mk-many 'roach 14 94.0 36.0 1.2))
  (define e-push-4th
    (append (mk-many 'immortal 8 99.0 36.0 1.1)
            (mk-many 'stalker 8 100.0 37.0 1.2)))
  (define owm-4b (mk-owm-summary 15000 'Protoss 48.0 3600.0 (hasheq 'nexus 3 'robotics-facility 2) 3))
  (define int-4b
    (make-default-macro-tactical-intent
     #:posture 'macro #:harass-enabled? #f
     #:primary-objective-xy '(150.0 . 150.0)
     #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0) (32.0 . 64.0) (96.0 . 36.0))))
  (define reg-ob (make-squad-registry))
  (for ([u (in-list roaches-14)])
    (hash-set! (squad-registry-tag-owner reg-ob) (hash-ref u 'id) 'main-army))

  ;; Step 1 (f=15000): Seed 4s combat-loss tracker with 14 Roaches alive at 4th base
  (define-values (_svs-ob1 _ndob1 _hbob1)
    (step-squad-registry! reg-ob
                          (build-frame-perception 15000 (append drones-4b roaches-14)
                                                  z-ths-4b e-push-4th '()
                                                  #:supply-used 108 #:supply-cap 150 #:race 'Zerg)
                          owm-4b int-4b))
  ;; Step 2 (f=15040, +1.8s): 4 Roaches killed (400v lost vs 0v enemy lost -> >1.55x loss ratio, 10/14 = 71% >= 40% alive!)
  (define roaches-10-surv (take roaches-14 10))
  (define-values (svs-ob2 _ndob2 _hbob2)
    (step-squad-registry! reg-ob
                          (build-frame-perception 15040 (append drones-4b roaches-10-surv)
                                                  z-ths-4b e-push-4th '()
                                                  #:supply-used 100 #:supply-cap 150 #:race 'Zerg)
                          owm-4b int-4b))
  (define mv-ob2
    (or (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-ob2)
        (findf (lambda (sv) (eq? (squad-view-id sv) 'home-defense)) svs-ob2)))
  (check-not-false mv-ob2)
  (check-equal? (squad-view-state mv-ob2) 'retreat
                "P0-3.1A: Losing outer-expansion fight (>26t from Main/Nat, <0.72 parity, >1.55x 4s loss) breaks off in 'retreat")

  ;; Step 3 (f=15240, +200f > old 180f = 8.0s dwell!): Outer 4th Hatchery falls and survivors have retreated
  ;; to inner Natural muster @(50, 32) (re-merged into 'main-army), while pooled parity is still 1000v / 3600v = 0.28x < 0.82x!
  ;; Must hold in 'stage at inner muster ring, NEVER unlatching into 'commit at 8.0s!
  (define z-ths-3b-rem (take z-ths-4b 3))
  (define int-3b-rem
    (make-default-macro-tactical-intent
     #:posture 'macro #:harass-enabled? #f
     #:primary-objective-xy '(99.0 . 36.0)
     #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0) (32.0 . 64.0))))
  (define roaches-10-inner
    (for/list ([r (in-list roaches-10-surv)] [i (in-naturals)])
      (hash-set* r 'x (+ 49.0 (* 0.3 (modulo i 4))) 'y (+ 32.0 (* 0.3 (quotient i 4))))))
  (define-values (svs-ob3 _ndob3 _hbob3)
    (step-squad-registry! reg-ob
                          (build-frame-perception 15240 (append drones-4b roaches-10-inner)
                                                  z-ths-3b-rem e-push-4th '()
                                                  #:supply-used 100 #:supply-cap 150 #:race 'Zerg)
                          owm-4b int-3b-rem))
  (define mv-ob3
    (or (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-ob3)
        (findf (lambda (sv) (eq? (squad-view-id sv) 'home-defense)) svs-ob3)))
  (check-equal? (squad-view-state mv-ob3) 'stage
                "P0-3.1B: Past 8.0s (200f > 180f) with <0.82x pooled parity, retreated army holds 'stage at inner muster")
  (define msq-ob3 (hash-ref (squad-registry-squads reg-ob) (squad-view-id mv-ob3)))
  (check-true (> (sqrt (+ (sqr (- (squad-record-anchor-x msq-ob3) 96.0))
                          (sqr (- (squad-record-anchor-y msq-ob3) 36.0))))
                 30.0)
              "P0-3.1B: Inner regroup 'stage anchor stays >30t inside safe Main/Natural core instead of marching back to 4th base")

  ;; Step 4 (f=15280): Fresh reinforcement wave brings pooled army >= 0.82x parity -> inner regroup parity hold clears!
  (define big-reinf
    (append (mk-many 'hydralisk 16 50.0 33.0 1.4)
            (mk-many 'ravager 8 51.0 32.0 1.2)))
  (for ([u (in-list big-reinf)])
    (hash-set! (squad-registry-tag-owner reg-ob) (hash-ref u 'id) 'main-army))
  (define-values (_svs-ob4 _ndob4 _hbob4)
    (step-squad-registry! reg-ob
                          (build-frame-perception 15280 (append drones-4b roaches-10-inner big-reinf)
                                                  z-ths-3b-rem e-push-4th '()
                                                  #:supply-used 156 #:supply-cap 180 #:race 'Zerg)
                          owm-4b int-3b-rem))
  (check-false (hash-ref (squad-registry-visited-sweep-pads reg-ob) 'inner-regroup-parity-hold-shared #f)
               "P0-3.1B: Reaching >=0.82x pooled army parity immediately unlatches inner-regroup-parity-hold")

  ;; Step 5: Core Natural TownHall HP <50% under enemy attack immediately releases inner regroup hold for last-stand save!
  (define reg-emg (make-squad-registry))
  (for ([u (in-list roaches-10-inner)])
    (hash-set! (squad-registry-tag-owner reg-emg) (hash-ref u 'id) 'main-army))
  (hash-set! (squad-registry-visited-sweep-pads reg-emg)
             '(inner-regroup-parity-hold . main-army)
             (vector 15040 15443 '(48.0 . 32.0)))
  (define z-ths-nat-low
    (list (mk-bldg 'hive 32.0 32.0 #:hp 2500.0 #:sh 0.0)
          (hash-set* (mk-bldg 'hatchery 54.0 32.0 #:hp 1500.0 #:sh 0.0) 'hp 600.0 'health 600.0) ; 40% < 50%!
          (mk-bldg 'hatchery 32.0 64.0 #:hp 1500.0 #:sh 0.0)))
  (define e-at-nat (mk-many 'immortal 6 58.0 32.0 1.0))
  (define-values (_svs-ob5 _ndob5 _hbob5)
    (step-squad-registry! reg-emg
                          (build-frame-perception 15150 (append drones-4b roaches-10-inner)
                                                  z-ths-nat-low e-at-nat '()
                                                  #:supply-used 100 #:supply-cap 150 #:race 'Zerg)
                          owm-4b int-4b))
  (check-false (hash-ref (squad-registry-visited-sweep-pads reg-emg) '(inner-regroup-parity-hold . main-army) #f)
               "P0-3.1B: Main/Natural core TownHall HP <50% under attack immediately releases inner regroup hold")))
)

(define fail-cnt (run-tests w40-squad-cohesion-suite))
(unless (zero? fail-cnt)
  (exit 1))
(printf "w40-squad-cohesion-test: ALL PASSED\n")
