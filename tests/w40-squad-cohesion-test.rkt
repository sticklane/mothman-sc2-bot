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
         "../lib/tactics/squad-registry.rkt")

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

;; -----------------------------------------------------------------------------
;; 4. P1 First WarpPrism Main-Army Escort & 34t Armed-Cluster Sim Target
;; -----------------------------------------------------------------------------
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
(test-case "W42-3: 50..71e HighTemplar holds in reinforce-staging with Storm/TemplarArchive until >=72e (except last-stand)"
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
  (check-equal? (squad-registry-owner-of reg-ht 920101) 'reinforce-staging
                "50e HT (even warped near escort Prism at 186/200 sup) must hold in reinforce-staging to charge Storm")
  (check-equal? (squad-registry-owner-of reg-ht 920102) 'reinforce-staging
                "68e HT (<72e) must stay in reinforce-staging until >=72e")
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
))

(define fail-cnt (run-tests w40-squad-cohesion-suite))
(unless (zero? fail-cnt)
  (exit 1))
(printf "w40-squad-cohesion-test: ALL PASSED\n")
