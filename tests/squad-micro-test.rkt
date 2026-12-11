#lang racket/base

;; =============================================================================
;; `tests/squad-micro-test.rkt`
;; Wave 63 Phase 2 Lane `W63-P1-3` Unit Tests for `lib/tactics/squad-micro.rkt`:
;;   1. `#5188634` 45m Winning-Tie Convoy-Pace & `bio-tank-sync-vec` Bypass
;;      (43-unit Terran Bio+Tank at f=54000 vs 0 enemy mobile army + 2 OCs + 3 Turrets)
;;   2. Explicit `zero-army-endgame-cleanup?` bypass and midgame/intact-army guards
;; =============================================================================

(require rackunit
         rackunit/text-ui
         racket/flonum
         racket/list
         racket/math
         "../lib/perception/frame-perception.rkt"
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/tactics/tactics-types.rkt"
         "../lib/tactics/combat-sim.rkt"
         "../lib/tactics/squad-registry.rkt"
         "../lib/tactics/squad-abilities.rkt"
         "../lib/tactics/unit-mode-micro.rkt"
         "../lib/tactics/squad-micro.rkt"
         "../lib/tactics/order-ledger.rkt")

(define (mk-unit id sym x y
                 #:hp [hp #f]
                 #:shield [sh #f]
                 #:energy [en 0.0]
                 #:z [z 8.0]
                 #:cd [cd 0.0]
                 #:flying? [fly? #f])
  (define p (lookup-sim-unit-profile sym))
  (define mhp (sim-unit-profile-max-hp p))
  (define msh (sim-unit-profile-max-shield p))
  (hasheq 'id id
          'tag id
          'type sym
          'unit-type sym
          'x (exact->inexact x)
          'y (exact->inexact y)
          'z (exact->inexact z)
          'hp (exact->inexact (or hp mhp))
          'health (exact->inexact (or hp mhp))
          'max-hp (exact->inexact mhp)
          'shield (exact->inexact (or sh msh))
          'max-shield (exact->inexact msh)
          'energy (exact->inexact en)
          'weapon-cooldown-frames (exact->inexact cd)
          'flying? (or fly? (sim-unit-profile-flying? p))
          'display-type 1
          'build-progress 1.0))

(define (mk-bldg id sym x y #:hp [hp 1500.0] #:sh [sh 0.0] #:z [z 8.0])
  (hasheq 'id id
          'tag id
          'type sym
          'unit-type sym
          'x (exact->inexact x)
          'y (exact->inexact y)
          'z (exact->inexact z)
          'hp (exact->inexact hp)
          'health (exact->inexact hp)
          'max-hp (exact->inexact hp)
          'shield (exact->inexact sh)
          'max-shield (exact->inexact sh)
          'display-type 1
          'build-progress 1.0
          'assigned-harvesters 16
          'ideal-harvesters 16))

(define (d2 x1 y1 x2 y2)
  (sqrt (+ (sqr (- x1 x2)) (sqr (- y1 y2)))))

(define w63-squad-micro-suite
  (test-suite
   "Wave 63 Lane W63-P1-3 Squad Micro Convoy-Pace & Closeout Suite"

   (test-case "W63-P1-3 (#5188634): 43-unit Terran Bio+Tank at f=54000 vs 0 mobile army + 2 OCs + 3 Turrets bypasses bio-tank-sync-vec with 0 back-moves"
     ;; 43-unit ground army: 6 Sieged Tanks @(86, 65) + 25 Marines + 12 Marauders @(94, 70) -> 67 supply >= 60.0
     (define tanks-6
       (for/list ([i (in-range 6)])
         (mk-unit (+ 63001 i) 'siege-tank-sieged (+ 85.0 (* 0.4 i)) (+ 64.5 (* 0.2 i)))))
     (define marines-25
       (for/list ([i (in-range 25)])
         (mk-unit (+ 63101 i) 'marine (+ 92.0 (* 0.25 (modulo i 5))) (+ 68.0 (* 0.35 (quotient i 5))))))
     (define marauders-12
       (for/list ([i (in-range 12)])
         (mk-unit (+ 63201 i) 'marauder (+ 93.5 (* 0.3 (modulo i 4))) (+ 69.0 (* 0.4 (quotient i 4))))))
     (define army-43 (append tanks-6 marines-25 marauders-12))
     (define tags-43 (map (lambda (u) (hash-ref u 'id)) army-43))
     (check-equal? (length army-43) 43)

     (define ally-ths
       (list (mk-bldg 63000 'orbital-command 32.0 32.0)
             (mk-bldg 63999 'orbital-command 54.0 32.0)))
     ;; 0 enemy mobile army, 0 SCVs, only 2 OCs + 3 Missile Turrets alive!
     (define enemy-bldgs
       (list (mk-bldg 63901 'orbital-command 132.0 118.0 #:hp 1500.0)
             (mk-bldg 63902 'orbital-command 148.0 134.0 #:hp 1500.0)
             (mk-bldg 63903 'missile-turret 128.0 116.0 #:hp 250.0)
             (mk-bldg 63904 'missile-turret 134.0 114.0 #:hp 250.0)
             (mk-bldg 63905 'missile-turret 146.0 130.0 #:hp 250.0)))
     (define fp-54k
       (build-frame-perception 54000 army-43 ally-ths '() enemy-bldgs
                               #:supply-used 196 #:supply-cap 200 #:race 'Terran))

     ;; 1. Direct compute-convoy-anchor-paced-target check (even WITHOUT nav-meta!)
     (check-false
      (compute-convoy-anchor-paced-target fp-54k 'main-army 'commit tags-43 132.0 118.0 32.0 32.0)
      "W63-P1-3 (#5188634): f=54000 >=60-sup Bio+Tank vs 0 mobile army + 2 OCs + 3 Turrets bypasses convoy-pace & bio-tank-sync-vec")

     ;; 2. Explicit zero-army-endgame-cleanup? nav-meta bypass (even with stale believed-enemy-army-supply!)
     (check-false
      (compute-convoy-anchor-paced-target
       fp-54k 'main-army 'commit tags-43 132.0 118.0 32.0 32.0
       #:nav-meta (hasheq 'zero-army-endgame-cleanup? #t
                          'believed-enemy-army-supply 18.0))
      "W63-P1-3: Explicit zero-army-endgame-cleanup?=#t bypasses convoy-pace regardless of stale OWM belief")

     ;; 3. Off-screen step-squad-micro! check: direct attack onto OC @(132, 118), ZERO back-moves toward Tanks @(86, 65)!
     (define reg-off (make-squad-registry))
     (for ([t (in-list tags-43)])
       (hash-set! (squad-registry-tag-owner reg-off) t 'main-army))
     (define sq-off (hash-ref (squad-registry-squads reg-off) 'main-army))
     (set-squad-record-state! sq-off 'commit)
     (set-squad-record-state-entered-frame! sq-off 53900)
     (set-squad-record-objective-x! sq-off 132.0)
     (set-squad-record-objective-y! sq-off 118.0)
     (define sv-off (squad-view 'main-army 'commit tags-43 #f 92.0 68.5 67.0 #f))
     (define bs-off
       (step-squad-micro! reg-off (make-squad-ability-state) fp-54k (list sv-off)
                          (make-default-fairplay-tactical-budget
                           #:frame 54000 #:cam-x 32.0 #:cam-y 32.0 #:camera-fixated? #t
                           #:focused-squad-id 'home-defense #:max-onscreen-batches 2 #:max-offscreen-batches 2)
                          (make-order-ledger)))
     (define back-moves-off
       (filter (lambda (b)
                 (and (eq? (tactical-command-batch-kind b) 'batch-move)
                      (< (d2 (tactical-command-batch-target-x b) (tactical-command-batch-target-y b) 86.0 65.0) 15.0)))
               bs-off))
     (check-equal? (length back-moves-off) 0
                   "W63-P1-3 (#5188634): Off-screen closeout emits ZERO back-moves toward sieged Tanks @(86, 65)")
     (define atk-oc-off
       (findf (lambda (b)
                (and (eq? (tactical-command-batch-kind b) 'batch-attack-pos)
                     (< (d2 (tactical-command-batch-target-x b) (tactical-command-batch-target-y b) 132.0 118.0) 5.0)))
              bs-off))
     (check-not-false atk-oc-off
                      "W63-P1-3 (#5188634): Off-screen closeout emits direct batch-attack-pos onto enemy OC @(132, 118)")

     ;; 4. On-screen step-squad-micro! check: Bio advances onto enemy OC @(132, 118), ZERO back-moves toward Tanks @(86, 65)!
     (define reg-on (make-squad-registry))
     (for ([t (in-list tags-43)])
       (hash-set! (squad-registry-tag-owner reg-on) t 'main-army))
     (define sq-on (hash-ref (squad-registry-squads reg-on) 'main-army))
     (set-squad-record-state! sq-on 'commit)
     (set-squad-record-state-entered-frame! sq-on 53900)
     (set-squad-record-objective-x! sq-on 132.0)
     (set-squad-record-objective-y! sq-on 118.0)
     (define bs-on
       (step-squad-micro! reg-on (make-squad-ability-state) fp-54k (list sv-off)
                          (make-default-fairplay-tactical-budget
                           #:frame 54000 #:cam-x 93.0 #:cam-y 69.0 #:camera-fixated? #t
                           #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 1)
                          (make-order-ledger)))
     (define back-moves-on
       (filter (lambda (b)
                 (and (eq? (tactical-command-batch-kind b) 'batch-move)
                      (< (d2 (tactical-command-batch-target-x b) (tactical-command-batch-target-y b) 86.0 65.0) 15.0)))
               bs-on))
     (check-equal? (length back-moves-on) 0
                   "W63-P1-3 (#5188634): On-screen closeout emits ZERO back-moves toward sieged Tanks @(86, 65)"))

   (test-case "W63-P1-3 negative guard: Late-game Bio+Tank vs intact mobile enemy army (>=8 mobile sup) preserves bio-tank-sync-vec"
     (define tanks-6
       (for/list ([i (in-range 6)])
         (mk-unit (+ 63501 i) 'siege-tank 75.0 (+ 78.5 (* 0.5 i)))))
     (define bio-24
       (append (for/list ([i (in-range 16)]) (mk-unit (+ 63511 i) 'marine 93.0 (+ 78.0 (* 0.35 i))))
               (for/list ([i (in-range 8)])  (mk-unit (+ 63541 i) 'marauder 93.5 (+ 78.5 (* 0.4 i))))))
     (define all-u (append tanks-6 bio-24))
     (define all-tags (map (lambda (u) (hash-ref u 'id)) all-u))
     (define ally-ths (list (mk-bldg 63500 'orbital-command 32.0 32.0)))
     ;; Intact enemy mobile army (6 Sieged Tanks + 12 Marines = 30 mobile supply >= 8.0)
     (define enemy-intact
       (append (for/list ([i (in-range 6)]) (mk-unit (+ 63951 i) 'siege-tank-sieged 108.0 (+ 78.5 (* 0.5 i))))
               (for/list ([i (in-range 12)]) (mk-unit (+ 63961 i) 'marine 106.0 (+ 78.0 (* 0.4 i))))))
     (define fp-intact
       (build-frame-perception 54000 all-u ally-ths enemy-intact '()
                               #:supply-used 120 #:supply-cap 200 #:race 'Terran))
     (define pace-vec
       (compute-convoy-anchor-paced-target fp-intact 'main-army 'commit all-tags 108.0 80.0 32.0 32.0))
     (check-not-false pace-vec
                      "W63-P1-3 negative guard: Intact mobile enemy army (>=8 mobile sup) keeps bio-tank-sync-vec active")
     (check-true (<= (abs (- (vector-ref pace-vec 0) 75.0)) 10.5)
                 "W63-P1-3 negative guard: Bio stays tethered <=10.5t of friendly Tank centroid vs intact enemy army"))

   ;; --------------------------------------------------------------------------
   ;; 3. W64-P1-4 (#5188635/#5188724): VikingAssault Fog/OWM & Frontline Guard
   ;; --------------------------------------------------------------------------
   (test-case "W64-P1-4 (#5188635/#5188724): VikingAssault landing blocked by OWM/90s-memory Colossi/air, missing friendly ground <=12t, or <2.0x ground supply superiority"
     (define vk-1 (mk-unit 64001 'viking-fighter 80.0 80.0 #:flying? #t))
     (define vks-4
       (for/list ([i (in-range 4)])
         (mk-unit (+ 64001 i) 'viking-fighter 80.0 (+ 78.5 (* 0.8 i)) #:flying? #t)))
     (define ally-mar-5-near
       (for/list ([i (in-range 5)])
         (mk-unit (+ 64011 i) 'marauder 78.0 (+ 78.0 (* 0.8 i))))) ; 10 sup within 12t
     (define ally-mar-6-far
       (for/list ([i (in-range 6)])
         (mk-unit (+ 64021 i) 'marauder 60.0 (+ 78.0 (* 0.8 i))))) ; 20t away (> 12.0t!)
     (define ally-marine-3-near
       (for/list ([i (in-range 3)])
         (mk-unit (+ 64031 i) 'marine 79.0 (+ 79.0 (* 0.6 i))))) ; 3 sup (< 2.0x of 4 sup!)
     (define e-nx-iso (list (mk-bldg 64901 'nexus 89.0 80.0 #:hp 1000.0 #:sh 1000.0)))
     (define e-stk-2 (list (mk-unit 64911 'stalker 90.0 79.5)
                           (mk-unit 64912 'stalker 90.0 80.5))) ; 4 sup (< 8.0 bio-aa block)

     ;; (a) OWM >=2 Colossi blocks landing even with 0 visible air & 10-sup friendly Marauders within 12t
     (check-false
      (evaluate-viking-mode vk-1 e-nx-iso (cons vk-1 ally-mar-5-near)
                            #:current-frame 20000
                            #:owm-enemy-counts (hasheq 'colossus 2))
      "W64-P1-4: OWM >=2 Colossi blocks VikingAssault landing")

     ;; (b) OWM >=4.0 enemy air supply blocks landing across capital air & AA air types
     (for ([owm-ht (in-list (list (hasheq 'tempest 1)
                                  (hasheq 'carrier 1)
                                  (hasheq 'void-ray 1)
                                  (hasheq 'brood-lord 1)
                                  (hasheq 'battlecruiser 1)
                                  (hasheq 'viper 2)
                                  (hasheq 'corruptor 2)
                                  (hasheq 'viking-fighter 2)))])
       (check-false
        (evaluate-viking-mode vk-1 e-nx-iso (cons vk-1 ally-mar-5-near)
                              #:current-frame 20000
                              #:owm-enemy-counts owm-ht)
        (format "W64-P1-4: OWM enemy air ~a (>=4 sup) blocks VikingAssault landing" owm-ht)))

     ;; (c) 90-second fog memory blocks landing 60s (1344f) after Colossi/Corruptors step into fog,
     ;;     and releases cleanly after >90s (2100f > 2016f TTL)
     (define tr-mem (make-unit-mode-tracker))
     (define e-col-2 (list (mk-unit 64921 'colossus 95.0 79.0)
                           (mk-unit 64922 'colossus 95.0 81.0)))
     (check-equal?
      (plan-viking-modes (cons vk-1 ally-mar-5-near) e-col-2 #:tracker tr-mem #:current-frame 20000)
      '()
      "W64-P1-4: Visible Colossi block landing and populate 90s fog memory")
     (check-equal?
      (plan-viking-modes (cons vk-1 ally-mar-5-near) e-nx-iso #:tracker tr-mem #:current-frame 21344)
      '()
      "W64-P1-4: 60s (1344f <= 2016f) after 2 Colossi enter fog, VikingAssault landing stays blocked")
     (define dirs-after-90s
       (plan-viking-modes (cons vk-1 ally-mar-5-near) e-nx-iso #:tracker tr-mem #:current-frame 22100))
     (check-equal? (length dirs-after-90s) 1
                   "W64-P1-4: After >90s (2100f > 2016f) with 0 OWM/visible air, supported Viking lands cleanly")

     ;; (d) Frontline support (<=12t) and >=2.0x local ground combat supply superiority
     (check-equal?
      (plan-viking-modes vks-4 e-stk-2 #:current-frame 20000)
      '()
      "W64-P1-4: 4 Vikings with 0 friendly ground within 12t refuse landing into 2 Stalkers")
     (check-equal?
      (plan-viking-modes (append vks-4 ally-mar-6-far) e-stk-2 #:current-frame 20000)
      '()
      "W64-P1-4: 4 Vikings refuse landing ahead of friendly ground frontline (Marauders 20t > 12t behind)")
     (check-false
      (evaluate-viking-mode vk-1 e-nx-iso (list vk-1)
                            #:current-frame 20000
                            #:owm-enemy-counts (hasheq 'stalker 8))
      "W64-P1-4: Unsupported Viking refuses landing on Nexus when OWM shows enemy mobile ground army")
     (check-false
      (evaluate-viking-mode vk-1 e-stk-2 (cons vk-1 ally-marine-3-near) #:current-frame 20000)
      "W64-P1-4: 3 Marines (3 sup) vs 2 Stalkers (4 sup) fails >=2.0x local ground combat supply superiority")
     (define d-sup-ok
       (evaluate-viking-mode vk-1 e-stk-2 (cons vk-1 ally-mar-5-near) #:current-frame 20000))
     (check-true (and d-sup-ok (eq? (unit-mode-directive-ability d-sup-ok) 'morph-viking-assault))
                 "W64-P1-4 positive control: 5 Marauders (10 sup >= 2.0x of 4 sup) within 12t & 0 air/Colossus allows landing")

     ;; (e) End-to-end step-squad-micro! syncs nav-meta 'owm-enemy-unit-counts onto ability-st tracker
     (define reg-sync (make-squad-registry))
     (hash-set! (squad-registry-tether-map reg-sync) 0
                (hasheq 'base-x 32.0 'base-y 32.0 'nat-x 52.0 'nat-y 32.0
                        'owm-enemy-unit-counts (hasheq 'tempest 2)))
     (define ab-sync (make-squad-ability-state))
     (define fp-sync (build-frame-perception 20500 (cons vk-1 ally-mar-5-near)
                                             (list (mk-bldg 64000 'orbital-command 32.0 32.0))
                                             '() e-nx-iso #:race 'Terran))
     (step-squad-micro! reg-sync ab-sync fp-sync
                        (list (squad-view 'main-army 'commit '(64001) #f 80.0 80.0 2.0 #f))
                        (make-default-fairplay-tactical-budget
                         #:frame 20500 #:cam-x 32.0 #:cam-y 32.0 #:camera-fixated? #t
                         #:focused-squad-id 'home-defense #:max-onscreen-batches 2 #:max-offscreen-batches 1)
                        (make-order-ledger))
     (check-false
      (evaluate-viking-mode vk-1 e-nx-iso (cons vk-1 ally-mar-5-near)
                            #:tracker (squad-ability-state-mode-tracker ab-sync)
                            #:current-frame 20500)
      "W64-P1-4 end-to-end: step-squad-micro! syncs OWM enemy air counts to mode-tracker blocking Viking landing"))

   ;; --------------------------------------------------------------------------
   ;; 4. W64-P1-4: Off-Base Reinforcement Staging & Muster Cohesion Micro
   ;; --------------------------------------------------------------------------
   (test-case "W64-P1-4 (#5190052/#5190053): Off-screen reinforce-staging & drip-feed muster hold regroup via batch-move outside <=14t enemy fire while home-defense stays unblocked"
     (define ally-ths (list (mk-bldg 64500 'nexus 32.0 32.0 #:hp 1000.0 #:sh 1000.0)))
     (define reinf-4 (for/list ([i (in-range 4)])
                       (mk-unit (+ 64511 i) 'stalker 72.0 (+ 71.0 (* 0.6 i)))))
     (define rtags-4 (map (lambda (u) (hash-ref u 'id)) reinf-4))
     (define e-ball (for/list ([i (in-range 8)])
                      (mk-unit (+ 64601 i) 'roach 106.0 (+ 105.0 (* 0.6 i)))))
     (define fp-re (build-frame-perception 10200 reinf-4 ally-ths e-ball '() #:supply-used 64 #:supply-cap 90 #:race 'Protoss))

     ;; (a) Off-screen 'reinforce-staging in 'stage with hot anchor @(98, 98) (~11.3t <= 14t from Roaches @(106, 106)):
     ;;     clamps target >=14t outside enemy fire AND emits batch-move (not batch-attack-pos)!
     (define reg-re (make-squad-registry))
     (for ([t (in-list rtags-4)]) (hash-set! (squad-registry-tag-owner reg-re) t 'reinforce-staging))
     (define sq-re (hash-ref (squad-registry-squads reg-re) 'reinforce-staging))
     (set-squad-record-state! sq-re 'stage)
     (set-squad-record-state-entered-frame! sq-re 10200)
     (set-squad-record-anchor-x! sq-re 98.0)
     (set-squad-record-anchor-y! sq-re 98.0)
     (define bs-re
       (step-squad-micro! reg-re (make-squad-ability-state) fp-re
                          (list (squad-view 'reinforce-staging 'stage rtags-4 #f 72.0 72.0 8.0 #f))
                          (make-default-fairplay-tactical-budget
                           #:frame 10200 #:cam-x 32.0 #:cam-y 32.0 #:camera-fixated? #t
                           #:focused-squad-id 'home-defense #:max-onscreen-batches 2 #:max-offscreen-batches 2)
                          (make-order-ledger)))
     (define b-re (findf (lambda (b) (eq? (tactical-command-batch-squad-id b) 'reinforce-staging)) bs-re))
     (check-not-false b-re "W64-P1-4: Off-screen reinforce-staging emits muster command")
     (check-equal? (tactical-command-batch-kind b-re) 'batch-move
                   "W64-P1-4: Off-base reinforce-staging regroups via batch-move instead of streaming A-move into enemy fire")
     (check-true (>= (d2 (tactical-command-batch-target-x b-re) (tactical-command-batch-target-y b-re) 106.0 106.0) 13.0)
                 "W64-P1-4: Clamped reinforce-staging muster target stays clear of enemy weapon range")

     ;; (b) Off-screen 'main-army in 'stage with 'offbase-drip-feed-muster-hold? #t emits batch-move (not A-move)!
     (define reg-dm (make-squad-registry))
     (hash-set! (squad-registry-tether-map reg-dm) 0
                (hasheq 'base-x 32.0 'base-y 32.0 'nat-x 52.0 'nat-y 32.0
                        'offbase-drip-feed-muster-hold? #t))
     (for ([t (in-list rtags-4)]) (hash-set! (squad-registry-tag-owner reg-dm) t 'main-army))
     (define sq-dm (hash-ref (squad-registry-squads reg-dm) 'main-army))
     (set-squad-record-state! sq-dm 'stage)
     (set-squad-record-state-entered-frame! sq-dm 10200)
     (set-squad-record-anchor-x! sq-dm 94.0)
     (set-squad-record-anchor-y! sq-dm 94.0)
     (define bs-dm
       (step-squad-micro! reg-dm (make-squad-ability-state) fp-re
                          (list (squad-view 'main-army 'stage rtags-4 #f 72.0 72.0 8.0 #f))
                          (make-default-fairplay-tactical-budget
                           #:frame 10200 #:cam-x 32.0 #:cam-y 32.0 #:camera-fixated? #t
                           #:focused-squad-id 'home-defense #:max-onscreen-batches 2 #:max-offscreen-batches 2)
                          (make-order-ledger)))
     (define b-dm (findf (lambda (b) (eq? (tactical-command-batch-squad-id b) 'main-army)) bs-dm))
     (check-not-false b-dm)
     (check-equal? (tactical-command-batch-kind b-dm) 'batch-move
                   "W64-P1-4: Drip-feed muster-held main-army regroups via batch-move instead of flipping to A-move")

     ;; (c) Negative guard: Home-defense crisis (enemy 14t from home base) still emits batch-attack-pos immediately!
     (define e-home (for/list ([i (in-range 6)]) (mk-unit (+ 64701 i) 'roach 44.0 (+ 31.0 (* 0.5 i)))))
     (define hd-4 (for/list ([i (in-range 4)]) (mk-unit (+ 64711 i) 'stalker 36.0 (+ 31.0 (* 0.5 i)))))
     (define hd-tags (map (lambda (u) (hash-ref u 'id)) hd-4))
     (define fp-hd (build-frame-perception 10200 hd-4 ally-ths e-home '() #:supply-used 64 #:supply-cap 90 #:race 'Protoss))
     (define reg-hd (make-squad-registry))
     (for ([t (in-list hd-tags)]) (hash-set! (squad-registry-tag-owner reg-hd) t 'home-defense))
     (define sq-hd (hash-ref (squad-registry-squads reg-hd) 'home-defense))
     (set-squad-record-state! sq-hd 'commit)
     (set-squad-record-state-entered-frame! sq-hd 10200)
     (set-squad-record-objective-x! sq-hd 44.0)
     (set-squad-record-objective-y! sq-hd 32.0)
     (define bs-hd
       (step-squad-micro! reg-hd (make-squad-ability-state) fp-hd
                          (list (squad-view 'home-defense 'commit hd-tags #f 36.0 32.0 8.0 #f))
                          (make-default-fairplay-tactical-budget
                           #:frame 10200 #:cam-x 120.0 #:cam-y 120.0 #:camera-fixated? #t
                           #:focused-squad-id 'main-army #:max-onscreen-batches 2 #:max-offscreen-batches 2)
                          (make-order-ledger)))
     (define b-hd (findf (lambda (b) (eq? (tactical-command-batch-squad-id b) 'home-defense)) bs-hd))
     (check-not-false b-hd)
     (check-equal? (tactical-command-batch-kind b-hd) 'batch-attack-pos
                   "W64-P1-4 negative guard: Home-defense crisis remains 100% unblocked and emits batch-attack-pos"))

   ;; --------------------------------------------------------------------------
   ;; 5. W68-P0-2: Clean Group Retreat Engine (On-Screen & Off-Screen Unified Move)
   ;; --------------------------------------------------------------------------
   (test-case "W68-P0-2: On-screen & off-screen cohort retreat emits unified batch-move (0 stop-and-turn attacks, 0 peels) clamped outside Tank 15.5t & Lurker 12.5t fire rings"
     (define ally-ths
       (list (mk-bldg 68000 'orbital-command 32.0 32.0)
             (mk-bldg 68001 'orbital-command 54.0 32.0)
             (mk-bldg 68002 'orbital-command 82.0 32.0)))
     (define cohort-u
       (append (for/list ([i (in-range 8)]) (mk-unit (+ 68101 i) 'marine 98.0 (+ 78.5 (* 0.5 i))))
               (for/list ([i (in-range 4)]) (mk-unit (+ 68121 i) 'marauder 97.5 (+ 79.0 (* 0.6 i))))))
     (define cohort-tags (map (lambda (u) (hash-ref u 'id)) cohort-u))
     (define e-tanks-4
       (for/list ([i (in-range 4)]) (mk-unit (+ 68201 i) 'siege-tank-sieged 110.0 (+ 79.0 (* 0.6 i)))))
     (define fp-tk (build-frame-perception 14000 cohort-u ally-ths e-tanks-4 '()
                                           #:supply-used 72 #:supply-cap 110 #:race 'Terran))

     ;; (a) On-screen cohort retreat vs Sieged Tanks @(110, 80) with hot anchor @(98, 80) (12t < 15.5t):
     ;;     emits pure unified batch-move covering all 12 tags, 0 attacks, clamped >=15.5t outside Tanks!
     (define reg-on (make-squad-registry))
     (hash-set! (squad-registry-tether-map reg-on) 0
                (hasheq 'base-x 32.0 'base-y 32.0 'nat-x 54.0 'nat-y 32.0
                        'cohort-retreat-sids '(main-army)
                        'cohort-retreat-latched? #t))
     (for ([t (in-list cohort-tags)]) (hash-set! (squad-registry-tag-owner reg-on) t 'main-army))
     (define sq-on (hash-ref (squad-registry-squads reg-on) 'main-army))
     (set-squad-record-state! sq-on 'retreat)
     (set-squad-record-state-entered-frame! sq-on 14000)
     (set-squad-record-anchor-x! sq-on 98.0)
     (set-squad-record-anchor-y! sq-on 80.0)
     (define bs-on
       (step-squad-micro! reg-on (make-squad-ability-state) fp-tk
                          (list (squad-view 'main-army 'retreat cohort-tags #f 97.8 80.0 16.0 #f))
                          (make-default-fairplay-tactical-budget
                           #:frame 14000 #:cam-x 98.0 #:cam-y 80.0 #:camera-fixated? #t
                           #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 2)
                          (make-order-ledger)))
     (define atk-on
       (filter (lambda (b) (memq (tactical-command-batch-kind b) '(batch-attack-pos batch-attack-unit))) bs-on))
     (define mov-on
       (filter (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-move)) bs-on))
     (check-equal? (length atk-on) 0
                   "W68-P0-2: On-screen cohort retreat emits ZERO stop-and-turn attack commands")
     (check-equal? (length mov-on) 1
                   "W68-P0-2: On-screen cohort retreat emits ONE unified batch-move (zero straggler peels)")
     (check-equal? (length (tactical-command-batch-unit-tags (first mov-on))) (length cohort-tags)
                   "W68-P0-2: Unified on-screen batch-move moves the entire cohort together")
     (define tk-clear-on
       (d2 (tactical-command-batch-target-x (first mov-on))
           (tactical-command-batch-target-y (first mov-on))
           110.0 79.9))
     (check-true (>= tk-clear-on 15.0)
                 (format "W68-P0-2: On-screen cohort retreat clamps target >=15.5t outside Sieged Tank fire ring, got ~a" tk-clear-on))

     ;; (b) Off-screen 'home-defense cohort retreat near outer 3rd vs Lurkers @(96, 32) (14t <= 22t):
     ;;     NEVER flips to batch-attack-pos despite nearby enemy, emits pure batch-move clamped >=12.5t clear of Lurkers!
     (define hd-u
       (append (for/list ([i (in-range 6)]) (mk-unit (+ 68301 i) 'marine 85.0 (+ 31.0 (* 0.5 i))))
               (for/list ([i (in-range 3)]) (mk-unit (+ 68321 i) 'marauder 84.5 (+ 31.5 (* 0.5 i))))))
     (define hd-tags (map (lambda (u) (hash-ref u 'id)) hd-u))
     (define e-lurk-4
       (for/list ([i (in-range 4)]) (mk-unit (+ 68401 i) 'lurker-burrowed 96.0 (+ 31.5 (* 0.4 i)))))
     (define fp-lk (build-frame-perception 14500 hd-u ally-ths e-lurk-4 '()
                                           #:supply-used 72 #:supply-cap 110 #:race 'Terran))
     (define reg-off (make-squad-registry))
     (hash-set! (squad-registry-tether-map reg-off) 0
                (hasheq 'base-x 32.0 'base-y 32.0 'nat-x 54.0 'nat-y 32.0
                        'cohort-retreat-sids '(home-defense)
                        'cohort-retreat-latched? #t))
     (for ([t (in-list hd-tags)]) (hash-set! (squad-registry-tag-owner reg-off) t 'home-defense))
     (define sq-off (hash-ref (squad-registry-squads reg-off) 'home-defense))
     (set-squad-record-state! sq-off 'retreat)
     (set-squad-record-state-entered-frame! sq-off 14500)
     (set-squad-record-anchor-x! sq-off 88.0) ; hot anchor 8t from Lurkers -> must clamp >=12.5t!
     (set-squad-record-anchor-y! sq-off 32.0)
     (define bs-off
       (step-squad-micro! reg-off (make-squad-ability-state) fp-lk
                          (list (squad-view 'home-defense 'retreat hd-tags #f 84.8 32.0 12.0 #f))
                          (make-default-fairplay-tactical-budget
                           #:frame 14500 #:cam-x 130.0 #:cam-y 130.0 #:camera-fixated? #t
                           #:focused-squad-id 'main-army #:max-onscreen-batches 2 #:max-offscreen-batches 2)
                          (make-order-ledger)))
     (define b-off (findf (lambda (b) (eq? (tactical-command-batch-squad-id b) 'home-defense)) bs-off))
     (check-not-false b-off "W68-P0-2: Off-screen cohort retreat emits command")
     (check-equal? (tactical-command-batch-kind b-off) 'batch-move
                   "W68-P0-2: Off-screen home-defense cohort retreat emits pure batch-move (never flips to A-move on <=22t enemy)")
     (check-true (>= (d2 (tactical-command-batch-target-x b-off)
                         (tactical-command-batch-target-y b-off)
                         96.0 32.1)
                     12.0)
                 "W68-P0-2: Off-screen cohort retreat clamps target >=12.5t outside Burrowed Lurker fire ring")

     ;; (c) Off-screen outer-base wave-muster hold on 'home-defense emits batch-move (never A-moves while mustering)
     (define reg-om (make-squad-registry))
     (hash-set! (squad-registry-tether-map reg-om) 0
                (hasheq 'base-x 32.0 'base-y 32.0 'nat-x 54.0 'nat-y 32.0
                        'outer-base-wave-muster-hold? #t))
     (for ([t (in-list hd-tags)]) (hash-set! (squad-registry-tag-owner reg-om) t 'home-defense))
     (define sq-om (hash-ref (squad-registry-squads reg-om) 'home-defense))
     (set-squad-record-state! sq-om 'stage)
     (set-squad-record-state-entered-frame! sq-om 14600)
     (set-squad-record-anchor-x! sq-om 64.0)
     (set-squad-record-anchor-y! sq-om 32.0)
     (define bs-om
       (step-squad-micro! reg-om (make-squad-ability-state) fp-lk
                          (list (squad-view 'home-defense 'stage hd-tags #f 84.8 32.0 12.0 #f))
                          (make-default-fairplay-tactical-budget
                           #:frame 14600 #:cam-x 130.0 #:cam-y 130.0 #:camera-fixated? #t
                           #:focused-squad-id 'main-army #:max-onscreen-batches 2 #:max-offscreen-batches 2)
                          (make-order-ledger)))
     (define b-om (findf (lambda (b) (eq? (tactical-command-batch-squad-id b) 'home-defense)) bs-om))
     (check-not-false b-om)
     (check-equal? (tactical-command-batch-kind b-om) 'batch-move
                   "W68-P0-2: Off-screen outer-base wave-muster hold regroups home-defense via batch-move"))

   ;; --------------------------------------------------------------------------
   ;; 5. W69-P0-1: Viewport Salience Balance (0.87 < 1.08) & Batched Drop Intercept
   ;; --------------------------------------------------------------------------
   (test-case "W69-P0-1: Local 'home-defense drop intercept yields 0.87 (<1.08 active mid-map battle lock) and emits crisp off-screen batched attack-move (>=4 FP8 batch)"
     (define ally-ths-69
       (list (mk-bldg 69001 'nexus 32.0 32.0 #:hp 1000.0 #:sh 1000.0)
             (mk-bldg 69002 'nexus 54.0 32.0 #:hp 1000.0 #:sh 1000.0)
             (mk-bldg 69003 'nexus 94.0 32.0 #:hp 1000.0 #:sh 1000.0)))
     ;; Mid-map 'main-army actively fighting enemy army @(106, 106)
     (define main-u69
       (for/list ([i (in-range 16)])
         (mk-unit (+ 69101 i) 'stalker (+ 102.0 (* 0.3 (modulo i 4))) (+ 102.0 (* 0.3 (quotient i 4))))))
     (define main-tags69 (map (lambda (u) (hash-ref u 'id)) main-u69))
     ;; Bounded local drop intercept squad (6 Stalkers = 12 sup) defending 3rd base @(92, 32)
     (define hd-u69
       (for/list ([i (in-range 6)])
         (mk-unit (+ 69201 i) 'stalker (+ 90.0 (* 0.4 i)) 32.0)))
     (define hd-tags69 (map (lambda (u) (hash-ref u 'id)) hd-u69))
     (define e-mid-69
       (for/list ([i (in-range 12)])
         (mk-unit (+ 69301 i) 'marauder (+ 110.0 (* 0.4 (modulo i 4))) (+ 104.0 (* 0.4 (quotient i 4))))))
     (define e-drop-69
       (cons (mk-unit 69401 'medivac 95.0 33.0 #:flying? #t)
             (for/list ([i (in-range 6)])
               (mk-unit (+ 69402 i) 'marine (+ 95.2 (* 0.3 i)) 33.2))))
     (define fp-69
       (build-frame-perception 16000 (append main-u69 hd-u69) ally-ths-69 (append e-mid-69 e-drop-69) '()
                               #:supply-used 110 #:supply-cap 150 #:race 'Protoss))
     (define sv-main69 (squad-view 'main-army 'commit main-tags69 #f 102.5 102.5 32.0 #f))
     (define sv-hd69 (squad-view 'home-defense 'commit hd-tags69 #f 91.0 32.0 12.0 #f))
     ;; (a) Viewport salience balance: 'main-army active battle lock >=1.08, local 'home-defense drop glance = 0.87 (<1.08, non-crisis)
     (define cam-reqs69 (compute-squad-camera-requests fp-69 (list sv-main69 sv-hd69) #t))
     (define main-bid69 (findf (lambda (r) (eq? (camera-salience-request-squad-id r) 'main-army)) cam-reqs69))
     (define hd-bid69 (findf (lambda (r) (eq? (camera-salience-request-squad-id r) 'home-defense)) cam-reqs69))
     (check-not-false main-bid69 "W69-P0-1: Active mid-map 'main-army emits camera request")
     (check-not-false hd-bid69 "W69-P0-1: Local 'home-defense intercept emits camera request")
     (check-true (>= (camera-salience-request-salience main-bid69) 1.08)
                 "W69-P0-1: Active mid-map battle holds >=1.08 camera lock")
     (check-true (< (camera-salience-request-salience hd-bid69) 1.08)
                 "W69-P0-1: Local 'home-defense drop glance stays strictly below 1.08 mid-map battle lock")
     (check-true (< (abs (- (camera-salience-request-salience hd-bid69) 0.87)) 1e-6)
                 (format "W69-P0-1: Local 'home-defense drop glance emits 0.87 salience (got ~a)"
                         (camera-salience-request-salience hd-bid69)))
     (check-false (camera-salience-request-urgent-crisis? hd-bid69)
                  "W69-P0-1: Local 'home-defense drop glance is non-crisis so FP7 mid-map dwell never breaks")

     ;; (b) Crisp off-screen batched attack-move intercept while camera stays locked on mid-map 'main-army!
     (define reg-69 (make-squad-registry))
     (for ([t (in-list main-tags69)]) (hash-set! (squad-registry-tag-owner reg-69) t 'main-army))
     (for ([t (in-list hd-tags69)]) (hash-set! (squad-registry-tag-owner reg-69) t 'home-defense))
     (define hsq-69 (hash-ref (squad-registry-squads reg-69) 'home-defense))
     (set-squad-record-state! hsq-69 'commit)
     (set-squad-record-state-entered-frame! hsq-69 16000)
     (set-squad-record-objective-x! hsq-69 95.2)
     (set-squad-record-objective-y! hsq-69 33.2)
     (define batches-69
       (step-squad-micro! reg-69 (make-squad-ability-state) fp-69 (list sv-main69 sv-hd69)
                          (make-default-fairplay-tactical-budget
                           #:frame 16000 #:cam-x 102.5 #:cam-y 102.5 #:camera-fixated? #t
                           #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 2)
                          (make-order-ledger)))
     (define hd-atk-69
       (findf (lambda (b)
                (and (eq? (tactical-command-batch-squad-id b) 'home-defense)
                     (eq? (tactical-command-batch-kind b) 'batch-attack-pos)))
              batches-69))
     (check-not-false hd-atk-69 "W69-P0-1: Off-screen 'home-defense emits crisp batched attack-move intercept")
     (check-true (>= (length (tactical-command-batch-unit-tags hd-atk-69)) 4)
                 "W69-P0-1: Off-screen 'home-defense intercept preserves >=4 FP8 batch size")

     ;; (c) Negative guard: Full-army home defense (main-army recalled / empty) STILL emits >=1.08 crisis salience!
     (define cam-reqs-full (compute-squad-camera-requests fp-69 (list sv-hd69) #t))
     (define hd-bid-full (findf (lambda (r) (eq? (camera-salience-request-squad-id r) 'home-defense)) cam-reqs-full))
     (check-not-false hd-bid-full)
     (check-true (>= (camera-salience-request-salience hd-bid-full) 1.08)
                 "W69-P0-1 negative guard: Full-army home breach with no separate main-army keeps >=1.08 crisis lock"))))

(define fails (run-tests w63-squad-micro-suite))
(if (= fails 0)
    (displayln "squad-micro-test: ALL PASSED")
    (exit 1))
