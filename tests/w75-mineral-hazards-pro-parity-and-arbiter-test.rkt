#lang racket/base

;; =============================================================================
;; `tests/w75-mineral-hazards-pro-parity-and-arbiter-test.rkt`
;; Wave 75 Closed-Loop Regressions (Anti-1500 Defense, Pro-Curve Parity & Arbiter):
;;   1. #5193731 Widow Mine Drop Pre-Pull & Burrowed Mine Quarantine:
;;      Medivac + Widow Mine mineral-line drop pre-pulls workers, and once mines
;;      burrow out of sight without detection, `v2-mine-quarantine-ht` holds the
;;      mineral line closed (0 premature worker return) until Observer detection
;;      verifies the pocket is clear.
;;   2. #5197580 / #5198868 / #5198874 FP-4b-Safe 3-Race Worker-Rush Surround:
;;      Defending Drones and SCVs inside the <=20f post-gather window emit STOP (4)
;;      instead of getting trimmed to 2 suicide attackers by FP-4b, then strike
;;      as one cohesive >=8-worker ATTACK (23) batch on frame >20 with 0 FP-4/FP-8
;;      violations, and incoming columns with >=3 rushers in 8.5..11.0t do NOT
;;      falsely un-latch `v2-prepool-surround-latched?`.
;;   3. `sc2-def-rd21` 1-Base Hostile `obs 'effects` Circle Dodge & #5197582
;;      Pre-Breach Natural Wall Evacuation:
;;      On 1 base, Probes inside a 5.0t Liberator Defender Zone (`effect-id 9`)
;;      displace laterally to unzoned patches while keeping `v2-raid-evac-state-ht`
;;      empty (W58-P0-1D preserved); on 2+ bases, a <45% HP Natural wall under
;;      >1.05x enemy bust fire pre-evacuates Natural workers before breach.
;;   4. #5197581 Pro-Curve Army-Parity & Primary-Backbone Gating + Consolidated
;;      Continuous Twin-IQL + CVaR + Spatial/Timing Tactical Arbiter `J(s, m)`.
;; =============================================================================

(require rackunit
         rackunit/text-ui
         racket/flonum
         racket/list
         racket/math
         racket/set
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/fairplay/human-attention-controller.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/opponent-world-model.rkt"
         "../lib/plan/pro-curves.rkt"
         "../lib/neural/goal-cortex.rkt"
         "../lib/macro/macro-types.rkt"
         "../lib/macro/resource-ledger.rkt"
         "../lib/macro/worker-and-expand-governor.rkt"
         "../lib/macro/infra-scaler.rkt"
         "../lib/tactics/mineral-line-defense.rkt"
         "../lib/bot-runtime.rkt"
         "../tools/audit-human-fairplay.rkt")

(define (dist2 x1 y1 x2 y2)
  (sqrt (+ (sqr (- x1 x2)) (sqr (- y1 y2)))))

(define (make-minerals base-x base-y id0)
  (for/list ([i (in-range 8)])
    (hash 'id (+ id0 i) 'type 'mineral-field
          'x (- base-x 6.0) 'y (+ base-y -3.5 (* 1.0 i))
          'minerals 1500 'mineral-contents 1500)))

(define (make-workers sym cx cy count id0 [ab-id 3666])
  (define is-p? (eq? sym 'probe))
  (define max-hp (if (eq? sym 'scv) 45 (if is-p? 20 40)))
  (define max-sh (if is-p? 20 0))
  (for/list ([i (in-range count)])
    (hash 'id (+ id0 i) 'type sym
          'x (+ cx (* 0.45 (modulo i 4)))
          'y (+ cy (* 0.45 (quotient i 4)))
          'hp max-hp 'max-hp max-hp 'shield max-sh 'max-shield max-sh
          'order-ability-id ab-id)))

(define w75-suite
  (test-suite
   "Wave 75 Anti-1500 Mineral Hazards, Pro-Curve Parity & Tactical Arbiter Suite"

   ;; -------------------------------------------------------------------------
   ;; 1. #5193731: Medivac + Widow Mine Drop Pre-Pull & Burrowed Mine Quarantine
   ;; -------------------------------------------------------------------------
   (test-case "W75-1: #5193731 Widow Mine drop evacuates Probes and holds burrowed-mine quarantine until Observer clears site"
     (define rt (make-live-bot-runtime #:race 'Protoss))
     (define mps (append (make-minerals 37.0 34.0 87000) (make-minerals 65.0 30.0 87020)))
     (define main-probes (make-workers 'probe 33.0 34.0 14 87100))
     (define nat-probes  (make-workers 'probe 61.0 30.0 12 87140))
     (define nat-probe-ids (for/seteqv ([p (in-list nat-probes)]) (hash-ref p 'id)))
     (define ths
       (list (hash 'id 87201 'type 'nexus 'x 37.0 'y 34.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)
             (hash 'id 87202 'type 'nexus 'x 65.0 'y 30.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)))
     (define base-obs
       (hash 'frame 9800 'race 'Protoss 'enemy-race 'Terran
             'minerals 350 'gas 150 'supply-used 56 'supply-cap 78
             'base-x 37.0 'base-y 34.0 'natural-x 65.0 'natural-y 30.0 'enemy-x 150.0 'enemy-y 150.0
             'expansion-pads '((37.0 . 34.0) (65.0 . 30.0) (150.0 . 150.0))
             'mineral-patches mps 'ally-buildings ths
             'ally-units (append main-probes nat-probes)
             'enemy-units '()))
     (void (step-live-bot-runtime! rt base-obs))

     ;; Phase A (f=9820..9880): Medivac + 1 Widow Mine unloads at Natural mineral line (60.5, 30.0) -> pre-pull evac!
     (define mine-drop-enemies
       (list (hash 'id 87301 'type 'medivac 'x 61.0 'y 30.5 'hp 150 'max-hp 150 'flying? #t)
             (hash 'id 87302 'type 'widow-mine 'x 60.5 'y 30.0 'hp 90 'max-hp 90)))
     (define saw-evac-move? #f)
     (for ([f (in-range 9820 9884 4)])
       (define r (step-live-bot-runtime! rt (hash-set* base-obs 'frame f 'enemy-units mine-drop-enemies)))
       (define fp-r (hash-ref r 'fairplay-step-result))
       (for ([c (in-list (fairplay-step-result-wire-unit-commands fp-r))])
         (when (and (= (fairplay-unit-cmd-ability-id c) 16)
                    (ormap (lambda (t) (set-member? nat-probe-ids t)) (fairplay-unit-cmd-unit-tags c))
                    (<= (dist2 (fairplay-unit-cmd-target-x c) (fairplay-unit-cmd-target-y c) 37.0 34.0) 8.0))
           (set! saw-evac-move? #t))))
     (check-true saw-evac-move? "W75-1a: Medivac + Widow Mine drop at Natural must immediately evacuate Probes to Main")
     (define q-ht (hash-ref (rt-l2-scratch rt) 'v2-mine-quarantine-ht (hasheqv)))
     (check-true (pair? (hash-ref q-ht 87202 '()))
                 "W75-1a: Sighted Widow Mine at Natural must register per-base burrowed mine quarantine")

     ;; Phase B (f=9888..9980, >48f!): Medivac leaves and Widow Mine burrows invisible (`enemy-units = '()`, 0 Observer yet).
     ;; Evacuated Natural Probes now standing safely near Main must NOT be recalled back onto Natural mineral patches!
     (define nat-probes-at-main
       (for/list ([p (in-list nat-probes)] [i (in-naturals)])
         (hash-set* p 'x (+ 39.0 (* 0.3 (modulo i 4))) 'y (+ 35.0 (* 0.3 (quotient i 4))) 'order-ability-id 0)))
     (define nat-mp-ids (for/seteqv ([i (in-range 8)]) (+ 87020 i)))
     (define premature-nat-gather-hits 0)
     (for ([f (in-range 9888 9980 4)])
       (define r
         (step-live-bot-runtime!
          rt
          (hash-set* base-obs 'frame f
                     'ally-units (append main-probes nat-probes-at-main)
                     'enemy-units '())))
       (define fp-r (hash-ref r 'fairplay-step-result))
       (for ([c (in-list (fairplay-step-result-wire-unit-commands fp-r))])
         (when (and (= (fairplay-unit-cmd-ability-id c) 3666)
                    (set-member? nat-mp-ids (fairplay-unit-cmd-target-unit-tag c)))
           (set! premature-nat-gather-hits (add1 premature-nat-gather-hits)))))
     (check-true (pair? (hash-ref (hash-ref (rt-l2-scratch rt) 'v2-mine-quarantine-ht (hasheqv)) 87202 '()))
                 "W75-1b: Quarantine must stay active after Medivac leaves & Widow Mine vanishes underground without detection")
     (check-equal? premature-nat-gather-hits 0
                   "W75-1b: Zero Probes may be sent to gather on quarantined Natural patches before detection clears mines")

     ;; Phase C (f=9984..10032): Allied Observer sweeps (60.5, 30.0) with 0 mines remaining -> quarantine clears after >=24f!
     (define obs-detector (hash 'id 87299 'type 'observer 'x 60.5 'y 30.0 'hp 40 'max-hp 40 'shield 20 'max-shield 20 'flying? #t))
     (for ([f (in-range 9984 10036 4)])
       (void (step-live-bot-runtime!
              rt
              (hash-set* base-obs 'frame f
                         'ally-units (append main-probes nat-probes-at-main (list obs-detector))
                         'enemy-units '()))))
     (check-false (pair? (hash-ref (hash-ref (rt-l2-scratch rt) 'v2-mine-quarantine-ht (hasheqv)) 87202 '()))
                  "W75-1c: Allied Observer sweep confirming 0 burrowed mines must clear quarantine cleanly"))

   ;; -------------------------------------------------------------------------
   ;; 2. #5197580 / #5198868 / #5198874: FP-4b-Safe 3-Race Worker-Rush Surround
   ;; -------------------------------------------------------------------------
   (test-case "W75-2: #5197580 / #5198868 FP-4b post-gather guard emits STOP (4) instead of 2-unit trickle, then strikes as cohesive >=8 batch"
     (define rt-t (make-live-bot-runtime #:race 'Terran))
     (define mps-t (make-minerals 38.0 34.0 88000))
     (define scvs-14 (make-workers 'scv 33.5 34.0 14 88100 295))
     (define scv-ids (for/seteqv ([w (in-list scvs-14)]) (hash-ref w 'id)))
     (define cc-bldg
       (list (hash 'id 88201 'type 'command-center 'x 38.0 'y 34.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
             (hash 'id 88202 'type 'barracks 'x 41.0 'y 37.0 'hp 400 'max-hp 1000 'build-progress 0.35)))
     (define probe-rush-12
       (for/list ([i (in-range 12)])
         (hash 'id (+ 88300 i) 'type 'probe 'x (+ 33.0 (* 0.25 (modulo i 4))) 'y (+ 33.5 (* 0.25 (quotient i 4)))
               'hp 20 'max-hp 20 'shield 20 'max-shield 20)))
     ;; Prime camera on Main at f=1100
     (define init-t-obs
       (hash 'frame 1100 'race 'Terran 'enemy-race 'Protoss
             'minerals 65 'gas 0 'supply-used 14 'supply-cap 15
             'base-x 38.0 'base-y 34.0 'natural-x 64.0 'natural-y 34.0 'enemy-x 148.0 'enemy-y 148.0
             'expansion-pads '((38.0 . 34.0) (64.0 . 34.0) (148.0 . 148.0))
             'mineral-patches mps-t 'ally-buildings cc-bldg
             'ally-units scvs-14 'enemy-units '()))
     (void (step-live-bot-runtime! rt-t init-t-obs))
     ;; Stamp 10 SCVs as having just received wire HARVEST_GATHER at f=1116 (inside 20f FP-4b window!)
     (define lg-ht (hash-ref! (rt-l2-scratch rt-t) 'v2-worker-last-wire-gather-ht (lambda () (make-hasheqv))))
     (for ([i (in-range 10)])
       (hash-set! lg-ht (+ 88100 i) 1116))

     (define trickle-2u-atk-during-guard 0)
     (define cohesive-8plus-atk-after-guard 0)
     (define trace-pairs '())
     (for ([f (in-range 1120 1168 4)])
       (define r (step-live-bot-runtime! rt-t (hash-set* init-t-obs 'frame f 'enemy-units probe-rush-12)))
       (define fp-r (hash-ref r 'fairplay-step-result))
       (set! trace-pairs (cons (cons f fp-r) trace-pairs))
       (for ([c (in-list (fairplay-step-result-wire-unit-commands fp-r))])
         (when (= (fairplay-unit-cmd-ability-id c) 23)
           (define n-def (count (lambda (t) (set-member? scv-ids t)) (fairplay-unit-cmd-unit-tags c)))
           (when (and (<= (- f 1116) 20) (> n-def 0) (<= n-def 3))
             (set! trickle-2u-atk-during-guard (add1 trickle-2u-atk-during-guard)))
           (when (>= n-def 8)
             (set! cohesive-8plus-atk-after-guard (add1 cohesive-8plus-atk-after-guard))))))
     (check-equal? trickle-2u-atk-during-guard 0
                   "W75-2a: Zero 2-SCV FP-4b-trimmed suicide trickles during <=20f post-gather window")
     (check-true (>= cohesive-8plus-atk-after-guard 1)
                 "W75-2b: Terran SCVs engage 12-Probe rush as one cohesive >=8-SCV ATTACK (23) batch once >20f post-gather")
     (define aud-wr
       (audit-event-trace-fairplay
        (controller-step-results->trace-events (reverse trace-pairs) #:initial-cam-xy '(38.0 . 34.0))
        1172 #:initial-cam-xy '(38.0 . 34.0) #:worker-tags scv-ids #:strict-bot? #t))
     (check-equal? (hash-ref (hash-ref aud-wr 'metrics) 'drill_stack_violations 99) 0
                   "W75-2c: 0 FP-4 drill-stack violations during worker-rush defense"))

   (test-case "A wounded straggler cannot drag the whole defense past a worker rush"
     (define (first-order race worker hall rusher side [split? #f] [defender-x 33.5])
       (define rt (make-live-bot-runtime #:race race))
       (define (x dx) (+ 38.0 (* side dx)))
       (define defenders (make-workers worker defender-x 34.0 15 88100))
       (define group
         (for/list ([w (in-list (make-workers rusher 0.0 33.0 11 88300))] [i (in-naturals)])
           (define flank (if (and split? (>= i 6)) -1 1))
           (hash-set w 'x (x (* flank (+ 4.0 (hash-ref w 'x)))))))
       (define bait (hash 'id 88400 'type rusher 'x (x -6.0) 'y 36.0 'hp 5 'max-hp 40))
       (define base
         (hash 'race race 'enemy-race (case rusher [(scv) 'Terran] [(probe) 'Protoss] [else 'Zerg])
               'minerals 75 'gas 0 'supply-used 15 'supply-cap 23
               'base-x 38.0 'base-y 34.0 'natural-x 64.0 'natural-y 34.0 'enemy-x 148.0 'enemy-y 148.0
               'mineral-patches (make-minerals 38.0 34.0 88000)
               'ally-buildings (list (hash 'id 88201 'type hall 'x 38.0 'y 34.0
                                           'hp 1500 'max-hp 1500 'build-progress 1.0))
               'ally-units defenders))
       (for*/first ([f (in-range 928 1060 4)]
                    [cmd (in-list
                          (fairplay-step-result-wire-unit-commands
                           (hash-ref (step-live-bot-runtime!
                                      rt (hash-set* base 'frame f 'enemy-units
                                                    (if (< f 960) '() (cons bait group))))
                                     'fairplay-step-result)))]
                    #:when (and (= (fairplay-unit-cmd-ability-id cmd) 23)
                                (>= (length (fairplay-unit-cmd-unit-tags cmd)) 8)))
         cmd))
     (for* ([spec '((Zerg drone hatchery scv) (Terran scv command-center probe)
                    (Protoss probe nexus drone))]
            [side '(-1 1)])
       (with-check-info (['defense spec] ['side side])
         (define cmd (apply first-order (append spec (list side))))
         (check-not-false cmd)
         (check-eq? (fairplay-unit-cmd-target-kind cmd) 'point)
         (check-equal? (fairplay-unit-cmd-target-unit-tag cmd) 0)
         (check-true (<= 4.0 (* side (- (fairplay-unit-cmd-target-x cmd) 38.0)) 5.36))
         (check-true (<= 33.0 (fairplay-unit-cmd-target-y cmd) 34.0))))
     ;; The left flank is already in melee with the defenders. Attack its
     ;; occupied position even though neither flank has a majority.
     (define close (first-order 'Zerg 'drone 'hatchery 'scv 1 #t))
     (check-eq? (fairplay-unit-cmd-target-kind close) 'point)
     (check-equal? (fairplay-unit-cmd-target-unit-tag close) 0)
     (check-true (<= 32.65 (fairplay-unit-cmd-target-x close) 34.0))
     (check-true (<= 33.0 (fairplay-unit-cmd-target-y close) 34.0))
     ;; With the defenders between the flanks, neither group is in contact.
     (define split (first-order 'Zerg 'drone 'hatchery 'scv 1 #t 37.5))
     (check-eq? (fairplay-unit-cmd-target-kind split) 'unit)
     (check-equal? (fairplay-unit-cmd-target-unit-tag split) 88400))

   (test-case "Workers leave a completed Cannon together and mine the safe side of the base"
     ;; Replay geometry. The first Cannon is behind three Pylons beside the
     ;; mineral arc. A new Pylon on the other side competes for defenders.
     (define patches
       (for/list ([p '((37 27) (30 33) (31 30) (35 28) (32 29) (31 32) (38 28) (31 34))]
                  [id (in-naturals 1000)])
         (hash 'id id 'type 'mineral-field 'x (car p) 'y (cadr p) 'mineral-contents 1500)))
     (define wall
       (for/list ([x '(25 26 25 49)] [y '(32 34 36 34)] [tag (in-naturals 4001)])
         (hash 'id tag 'type 'pylon 'x x 'y y 'hp 200 'shield 200 'build-progress 1.0)))
     (for ([race '(Terran Protoss Zerg)] [worker '(scv probe drone)]
           [hall '(command-center nexus hatchery)] [gas '(refinery assimilator extractor)])
       (define rt (make-live-bot-runtime #:race race))
       (define at-risk
         (append (make-workers worker 26.7 33.0 8 2000 23)
                 (make-workers worker 31.0 34.5 4 2010)))
       (define exposed (for/seteqv ([w (in-list at-risk)]) (hash-ref w 'id)))
       (define idle (make-workers worker 36.0 36.0 5 2020 0))
       (define obs
         (hash 'frame 2600 'race race 'enemy-race 'Protoss
               'minerals 30 'gas 0 'supply-used 17 'supply-cap 23
               'base-x 37.0 'base-y 34.0 'natural-x 55.0 'natural-y 34.0 'enemy-x 150.0 'enemy-y 150.0
               'expansion-pads '((37.0 . 34.0) (55.0 . 34.0) (150.0 . 150.0))
               'mineral-patches patches 'ally-units (append at-risk idle) 'enemy-units '()
               'ally-buildings
               (list (hash 'id 3000 'type hall 'x 37.0 'y 34.0 'hp 1400 'build-progress 1.0)
                     (hash 'id 3001 'type gas 'x 30.0 'y 31.0 'hp 400 'build-progress 1.0 'vespene-contents 1600))))
       (define fought? #f)
       ;; Probe pressure also activates the worker-rush controller.
       (define attackers (make-workers 'probe 40.0 33.0 3 5000 23))
       (define escaped (mutable-seteqv))
       (define mined? #f)
       (define reopened? #f)
       (void (step-live-bot-runtime! rt obs))
       (for ([f (in-range 2604 3072 4)])
         (define powered? (< f 2940))
         (define cannon
           (hash 'id 4000 'type 'photon-cannon 'x 24.0 'y 36.0 'hp 150 'shield 150
                 'powered? powered? 'build-progress (min 1.0 (+ 1.0 (/ (- f 2828) 640.0)))))
         (define miners
           (if (< f 2892) at-risk
               (for/list ([w (in-list at-risk)])
                 (hash-set* w 'x 36.5 'y 30.0 'order-ability-id 0))))
         (define out
           (step-live-bot-runtime!
            rt (hash-set* obs 'frame f 'enemy-buildings (cons cannon wall)
                          'enemy-units (if (and (not (eq? race 'Terran)) (<= 2828 f 2860)) attackers '())
                          'ally-units (append miners idle))))
         (for ([cmd (in-list (fairplay-step-result-wire-unit-commands (hash-ref out 'fairplay-step-result)))])
           (define tags (fairplay-unit-cmd-unit-tags cmd))
           (define target (fairplay-unit-cmd-target-unit-tag cmd))
           (define ability (fairplay-unit-cmd-ability-id cmd))
           (cond
             [(< f 2828)
              (when (and (= ability 23) (= target 4000)) (set! fought? #t))]
             [(and powered? (= ability 16) (<= f 2840))
              (for ([tag tags] #:when (set-member? exposed tag))
                (check-true (> (dist2 24 36 (fairplay-unit-cmd-target-x cmd) (fairplay-unit-cmd-target-y cmd)) 8.375))
                (set-add! escaped tag))]
             [(and powered? (memv ability '(316 3685))) (check-not-equal? target 3001)]
             [(memv ability '(295 298 1183 3666))
              (cond
                [powered?
                 (check-false (memv target '(1001 1002 1005 1007 3001)))
                 (when (memv target '(1000 1003 1004 1006)) (set! mined? #t))]
                [(memv target '(1001 1005 1007)) (set! reopened? #t)])])))
       (with-check-info (['race race])
         (check-true fought?)
         (check-equal? (set-count escaped) (set-count exposed))
         (check-true mined?)
         (check-true reopened?))))

   ;; -------------------------------------------------------------------------
   ;; 3. `sc2-def-rd21` 1-Base Liberator Zone Dodge & #5197582 Pre-Breach Wall Evac
   ;; -------------------------------------------------------------------------
   (test-case "Miners avoid incoming friendly Bile even after the caster has gone"
     (define (dodge effect-id sym alliance)
       (define rt (make-live-bot-runtime #:race 'Zerg))
       (define workers
         (for/list ([w (in-list (make-workers 'drone 31.5 37.0 12 89100))])
           (case (hash-ref w 'id)
             [(89100) (hash-set* w 'x 31.5 'y 30.5 'order-target-id 89000)]
             [(89101) (hash-set w 'order-target-id 89000)]
             [else (hash-set w 'order-target-id 89007)])))
       (define obs
         (hash 'frame 5600 'race 'Zerg 'enemy-race 'Zerg
               'minerals 0 'gas 0 'supply-used 12 'supply-cap 22
               'base-x 37.0 'base-y 34.0 'natural-x 65.0 'natural-y 30.0 'enemy-x 150.0 'enemy-y 150.0
               'mineral-patches (make-minerals 37.0 34.0 89000)
               'ally-buildings (list (hash 'id 89201 'type 'hatchery 'x 37.0 'y 34.0
                                           'hp 1500 'max-hp 1500 'build-progress 1.0))
               'ally-units workers 'enemy-units '()))
       (define eff (hash 'effect-id effect-id 'type sym 'alliance alliance
                         'x 31.0 'y 30.5 'radius 0.5))
       (void (step-live-bot-runtime! rt obs))
       (for*/seteqv ([f (in-range 5612 5652 4)]
                     [cmd (in-list (fairplay-step-result-wire-unit-commands
                                    (hash-ref (step-live-bot-runtime!
                                               rt (hash-set* obs 'frame f 'effects (list eff)))
                                              'fairplay-step-result)))]
                     #:when (= 16 (fairplay-unit-cmd-ability-id cmd))
                     [id (in-list (fairplay-unit-cmd-unit-tags cmd))])
         (check-true (> (dist2 (fairplay-unit-cmd-target-x cmd) (fairplay-unit-cmd-target-y cmd)
                               31.0 30.5) 1.0))
         id))
     (define moved (seteqv 89100 89101))
     (check-equal? (dodge 11 'corrosive-bile 4) moved)
     (check-equal? (dodge 11 'none 1) moved)
     (check-equal? (dodge 0 'corrosive-bile 1) moved)
     (check-equal? (dodge 9 'liberator-defender-zone 1) (seteqv)))

   (test-case "W75-3: 1-base Liberator Defender Zone dodges Probes laterally onto safe patches; <45% Natural wall pre-evacuates"
     ;; 3a. 1-base Liberator Defender Zone (`effect-id 9`, r=5.0) at (31.0, 31.0) covers lower patches y=30.5..33.5
     (define rt-lib (make-live-bot-runtime #:race 'Protoss))
     (define mps-1b (make-minerals 37.0 34.0 89000)) ; patches at x=31.0, y=30.5..37.5
     (define zoned-probes (make-workers 'probe 31.5 31.5 6 89100)) ; inside r=5.0 of (31,31)
     ;; Both groups start outside the circle. Only the first is gathering into it.
     (define safe-probes
       (for/list ([p (in-list (make-workers 'probe 31.5 37.2 6 89120))])
         (hash-set p 'order-target-id (if (< (hash-ref p 'id) 89123) 89000 89007))))
     (define moved (mutable-seteqv))
     (define zoned-pids (for/seteqv ([p (in-list zoned-probes)]) (hash-ref p 'id)))
     (define zoned-mp-ids (for/seteqv ([mp (in-list mps-1b)]
                                       #:when (<= (dist2 (hash-ref mp 'x) (hash-ref mp 'y) 31.0 31.0) 6.1))
                            (hash-ref mp 'id)))
     (define nexus-1b
       (list (hash 'id 89201 'type 'nexus 'x 37.0 'y 34.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)))
     (define lib-eff
       (list (hash 'type 'liberator-defender-zone 'effect-id 9 'x 31.0 'y 31.0 'radius 5.0 'alliance 4 'friendly? #f)))
     (define lib-enemy
       (list (hash 'id 89301 'type 'liberator-ag 'x 27.0 'y 29.0 'hp 180 'max-hp 180 'flying? #t)))
     (define obs-1b
       (hash 'frame 5600 'race 'Protoss 'enemy-race 'Terran
             'minerals 200 'gas 100 'supply-used 24 'supply-cap 39
             'base-x 37.0 'base-y 34.0 'natural-x 65.0 'natural-y 30.0 'enemy-x 150.0 'enemy-y 150.0
             'expansion-pads '((37.0 . 34.0) (65.0 . 30.0) (150.0 . 150.0))
             'mineral-patches mps-1b 'ally-buildings nexus-1b
             'ally-units (append zoned-probes safe-probes) 'enemy-units '()))
     (void (step-live-bot-runtime! rt-lib obs-1b))
     (define dodge-moves '())
     (define gather-into-zone 0)
     (for ([f (in-range 5612 5660 4)])
       (define r (step-live-bot-runtime! rt-lib (hash-set* obs-1b 'frame f 'enemy-units lib-enemy 'effects lib-eff)))
       (define fp-r (hash-ref r 'fairplay-step-result))
       (for ([c (in-list (fairplay-step-result-wire-unit-commands fp-r))])
         (when (= (fairplay-unit-cmd-ability-id c) 16)
           (for ([id (in-list (fairplay-unit-cmd-unit-tags c))]) (set-add! moved id)))
         (when (and (= (fairplay-unit-cmd-ability-id c) 16)
                    (ormap (lambda (t) (set-member? zoned-pids t)) (fairplay-unit-cmd-unit-tags c)))
           (set! dodge-moves (cons (cons (fairplay-unit-cmd-target-x c) (fairplay-unit-cmd-target-y c)) dodge-moves)))
         (when (and (= (fairplay-unit-cmd-ability-id c) 3666)
                    (set-member? zoned-mp-ids (fairplay-unit-cmd-target-unit-tag c)))
           (set! gather-into-zone (add1 gather-into-zone)))))
     (for ([id (in-range 89120 89126)])
       (check-equal? (set-member? moved id) (< id 89123)
                     "Interrupt existing gathers into danger and leave safe miners working"))
     (check-true (pair? dodge-moves)
                 "W75-3a: Probes inside 1-base Liberator Defender Zone must dodge laterally via MOVE (16)")
     (for ([pt (in-list dodge-moves)])
       (check-true (> (dist2 (car pt) (cdr pt) 31.0 31.0) 5.5)
                   (format "W75-3a: Lateral dodge target ~s must lie outside the 5.0t Liberator circle" pt)))
     (check-equal? gather-into-zone 0
                   "W75-3a: Saturation must NEVER assign workers onto mineral patches inside active Liberator circle")
     (check-false (hash-has-key? (hash-ref (rt-l2-scratch rt-lib) 'v2-raid-evac-state-ht (hasheqv)) 89201)
                  "W75-3a: W58-P0-1D 1-base contract preserved (`v2-raid-evac-state-ht` stays unlatched on 1 base)")

     ;; 3b. #5197582 Pre-breach Natural wall collapse (<45% HP wall taking fire from >1.05x Roach/Ravager bust at 15t)
     (define rt-wall (make-live-bot-runtime #:race 'Protoss))
     (define mps-2b (append (make-minerals 37.0 34.0 89400) (make-minerals 65.0 30.0 89420)))
     (define main-ps (make-workers 'probe 33.0 34.0 14 89500))
     (define nat-ps  (make-workers 'probe 61.0 30.0 10 89530))
     (define nat-pids (for/seteqv ([p (in-list nat-ps)]) (hash-ref p 'id)))
     (define bldgs-healthy
       (list (hash 'id 89601 'type 'nexus 'x 37.0 'y 34.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)
             (hash 'id 89602 'type 'nexus 'x 65.0 'y 30.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)
             (hash 'id 89603 'type 'gateway 'x 75.0 'y 34.0 'hp 500 'max-hp 500 'shield 500 'max-shield 500 'build-progress 1.0)))
     (define bldgs-dying-wall
       (list (first bldgs-healthy)
             (second bldgs-healthy)
             (hash 'id 89603 'type 'gateway 'x 75.0 'y 34.0 'hp 250 'max-hp 500 'shield 50 'max-shield 500 'build-progress 1.0)))
     ;; Roaches at (78, 34): 13.6t from Natural Nexus (outside 10t standard raid enter!), hammering the dying wall Gateway!
     (define roach-bust
       (for/list ([i (in-range 8)])
         (hash 'id (+ 89700 i) 'type 'roach 'x (+ 78.0 (* 0.3 (modulo i 4))) 'y (+ 34.0 (* 0.3 (quotient i 4)))
               'hp 145 'max-hp 145)))
     (define obs-w0
       (hash 'frame 6400 'race 'Protoss 'enemy-race 'Zerg
             'minerals 250 'gas 100 'supply-used 42 'supply-cap 62
             'base-x 37.0 'base-y 34.0 'natural-x 65.0 'natural-y 30.0 'enemy-x 150.0 'enemy-y 150.0
             'expansion-pads '((37.0 . 34.0) (65.0 . 30.0) (150.0 . 150.0))
             'mineral-patches mps-2b 'ally-buildings bldgs-healthy
             'ally-units (append main-ps nat-ps) 'enemy-units '()))
     (void (step-live-bot-runtime! rt-wall obs-w0))
     (define pre-breach-evac-hits 0)
     (for ([f (in-range 6408 6472 4)])
       (define r
         (step-live-bot-runtime!
          rt-wall
          (hash-set* obs-w0 'frame f 'ally-buildings bldgs-dying-wall 'enemy-units roach-bust)))
       (define fp-r (hash-ref r 'fairplay-step-result))
       (for ([c (in-list (fairplay-step-result-wire-unit-commands fp-r))])
         (when (and (= (fairplay-unit-cmd-ability-id c) 16)
                    (ormap (lambda (t) (set-member? nat-pids t)) (fairplay-unit-cmd-unit-tags c))
                    (<= (dist2 (fairplay-unit-cmd-target-x c) (fairplay-unit-cmd-target-y c) 37.0 34.0) 8.0))
           (set! pre-breach-evac-hits (add1 pre-breach-evac-hits)))))
     ;; Siege outside the usual raid radius can break the main's ramp.
     (define (main-escape? shield guards tank-y [attackers #f])
       (define rt (make-live-bot-runtime #:race 'Protoss))
       (define (structures sh)
         (list (first bldgs-healthy) (second bldgs-healthy)
               (hash 'id 89604 'type 'forge 'x 37.0 'y 24.0 'hp 300 'max-hp 400
                     'shield sh 'max-shield 400 'build-progress 1.0)))
       (define start (hash-set* obs-w0 'ally-buildings (structures 400)
                                'ally-units (append guards main-ps nat-ps)))
       (void (step-live-bot-runtime! rt start))
       (define siege
         (for/list ([x '(36.0 38.0)] [i (in-naturals 89710)])
           (hash 'id i 'type 'siege-tank-sieged 'x x 'y tank-y 'hp 175 'max-hp 175)))
       (for*/or ([f (in-range 6408 6472 4)]
                 [c (in-list
                     (fairplay-step-result-wire-unit-commands
                      (hash-ref (step-live-bot-runtime!
                                 rt (hash-set* start 'frame f 'ally-buildings (structures shield)
                                               'enemy-units (or attackers siege)))
                                'fairplay-step-result)))])
         (and (= (fairplay-unit-cmd-ability-id c) 16)
              (>= (length (filter (lambda (id) (<= 89500 id 89513))
                                  (fairplay-unit-cmd-unit-tags c))) 2)
              (<= (dist2 (fairplay-unit-cmd-target-x c) (fairplay-unit-cmd-target-y c) 65.0 30.0) 8.0))))
     (define guards
       (for/list ([x '(35.0 37.0 39.0)] [i (in-naturals 89720)])
         (hash 'id i 'type 'immortal 'x x 'y 29.0 'hp 200 'max-hp 200)))
     (check-true (main-escape? 0 '() 16.0) "Unprotected main under siege")
     (check-false (main-escape? 400 '() 16.0) "Intact Forge")
     (check-false (main-escape? 0 guards 16.0) "Local defenders outweigh the siege")
     (check-false (main-escape? 0 '() 7.0) "Tanks outside firing range of the Forge")
     (define infantry
       (for/list ([x '(36.0 37.0 38.0)] [i (in-naturals 89730)])
         (hash 'id i 'type 'marine 'x x 'y 19.0 'hp 45 'max-hp 45)))
     (check-true (main-escape? 0 '() 0 infantry) "Marines firing from outside the raid radius")
     (check-false (main-escape? 0 '() 0 (take infantry 1)) "One Marine cannot empty the main")
     (check-true (>= pre-breach-evac-hits 1)
                 "W75-3b: #5197582 Dying <45% Natural wall under 8-Roach bust must pre-evacuate Natural Probes before breach"))

   ;; -------------------------------------------------------------------------
   ;; 4. #5197581 Pro-Curve Parity Gating & Consolidated Tactical Arbiter J(s,m)
   ;; -------------------------------------------------------------------------
   (test-case "W75-4: #5197581 Pro-curve dual-upgrade-bay gating on <5 Rax / <0.85x parity + continuous J(s,m) arbitration"
     ;; 4a. pro-desired-upgrade-bays & run-infra-scaler! gating
     (check-equal? (pro-desired-upgrade-bays 'Terran 3 48 #:threat-covered? #t #:army-parity-ratio 0.55 #:primary-prod-cnt 5)
                   1
                   "W75-4a1: <0.85x army parity caps pro-desired-upgrade-bays at 1 on 3 bases")
     (check-equal? (pro-desired-upgrade-bays 'Terran 3 48 #:threat-covered? #t #:army-parity-ratio 1.05 #:primary-prod-cnt 3)
                   1
                   "W75-4a2: 3 Barracks (<5 Rax backbone) caps pro-desired-upgrade-bays at 1 on 3 bases (#5197581)")
     (check-equal? (pro-desired-upgrade-bays 'Terran 3 48 #:threat-covered? #t #:army-parity-ratio 1.05 #:primary-prod-cnt 5)
                   2
                   "W75-4a3: >=5 Barracks + >=0.85x parity unlocks 2 parallel upgrade bays on 3 bases")

     (define owm-3b
       (opponent-world-summary
        9184 'Protoss 2 4 2 48 0 #f #f #f #f
        3000 1200 1400 700 200 0 0
        32 2400 0 0 32 2400 10 5
        #f #f #f #f #f 0 0
        (hasheq 'stalker 10 'immortal 2 'zealot 6)
        (hasheq 'nexus 2 'gateway 6 'robotics-facility 1)))
     (define inp-3rax
       (macro-step-input
        9184 'Terran 'Protoss 320 180 68 94 0
        0 36 12
        (hasheq 'orbital-command 3 'supply-depot 9 'refinery 4
                'barracks 3 'barracks-reactor 2 'barracks-techlab 1
                'factory 1 'factory-techlab 1 'starport 1
                'engineering-bay 1 'armory 1)
        (hasheq 'orbital-command 3 'supply-depot 9 'refinery 4
                'barracks 3 'barracks-reactor 2 'barracks-techlab 1
                'factory 1 'factory-techlab 1 'starport 1
                'engineering-bay 1 'armory 1)
        (hasheq 'scv 48 'marine 8 'marauder 2) #f
        '(stimpack) '(terran-infantry-weapons-1)
        (hasheq 'worker 48) (hasheq) (hasheq) #f #f owm-3b #f
        (hasheq 'main '(32.0 . 32.0) 'natural '(52.0 . 32.0) 'wall '(44.0 . 34.0) 'third '(72.0 . 32.0))))
     (define ldg-3rax (make-resource-ledger inp-3rax))
     (run-infra-scaler! ldg-3rax inp-3rax #f
                        (worker-expand-plan 'macro-expand 52 3 28.0 12.0 1.0 #t 0.0 #f)
                        (hasheq 'marine 0.50 'marauder 0.25 'medivac 0.15 'viking-fighter 0.10))
     (check-false (ormap (lambda (r) (memq (ledger-request-id r) '(engineering-bay armory)))
                         (ledger-committed-requests ldg-3rax))
                  "W75-4a4: #5197581 3-Barracks Terran at 12 vs 28 army supply must NOT spend on EBay #2 or Armory #2")

     ;; 4b. Consolidated Twin-IQL + CVaR + Spatial/Timing continuous arbiter J(s,m)
     (define iql-neutral (flvector 0.0 0.0 0.0 0.15 0.05 -0.20 0.0))
     (define-values (m-open _sc-open)
       (evaluate-tactical-arbiter-utilities
        #:iql-adv-vec iql-neutral #:r-eff-cvar 1.25 #:r-vis 1.25 #:r-req-commit-base 1.00
        #:s-surv 0.65 #:first-loss-f 0.10 #:raw-rec 'commit #:local-vis-enemy-val 1200.0
        #:safe-outside-danger-standoff? #t #:vanguard-enemy-dist 16.0
        #:context (make-tactical-arbiter-context)))
     (check-equal? m-open 'commit "W75-4b1: Cohesive 1.25x open-field advantage commits cleanly")

     (define-values (m-frag _sc-frag)
       (evaluate-tactical-arbiter-utilities
        #:iql-adv-vec iql-neutral #:r-eff-cvar 1.25 #:r-vis 1.25 #:r-req-commit-base 1.00
        #:s-surv 0.65 #:first-loss-f 0.10 #:raw-rec 'commit #:local-vis-enemy-val 1200.0
        #:safe-outside-danger-standoff? #t #:vanguard-enemy-dist 16.0
        #:context (make-tactical-arbiter-context #:reinf-linkup-eta-sec 12.0)))
     (check-equal? m-frag 'standoff "W75-4b2: 12s reinforcement linkup ETA smoothly shifts J(s,m) to 'standoff")

     (define-values (m-fog _sc-fog)
       (evaluate-tactical-arbiter-utilities
        #:iql-adv-vec iql-neutral #:r-eff-cvar 1.15 #:r-vis 1.15 #:r-req-commit-base 1.00
        #:s-surv 0.60 #:first-loss-f 0.10 #:raw-rec 'commit #:local-vis-enemy-val 400.0
        #:safe-outside-danger-standoff? #t #:vanguard-enemy-dist 18.0
        #:context (make-tactical-arbiter-context #:undetected-hazard-risk 0.90)))
     (check-equal? m-fog 'standoff "W75-4b3: High P80 fog/undetected hazard risk smoothly shifts blind push to 'standoff")

     (define-values (m-dis _sc-dis)
       (evaluate-tactical-arbiter-utilities
        #:iql-adv-vec (flvector 0.0 0.0 0.0 0.0 0.25 -0.20 0.0)
        #:r-eff-cvar 0.96 #:r-vis 0.96 #:r-req-commit-base 1.00
        #:s-surv 0.50 #:first-loss-f 0.15 #:raw-rec 'standoff #:local-vis-enemy-val 1800.0
        #:safe-outside-danger-standoff? #t #:vanguard-enemy-dist 15.0
        #:context (make-tactical-arbiter-context #:disabled-siege-bonus 1.0)))
     (check-equal? m-dis 'commit "W75-4b4: Disabled enemy siege anchors smoothly surge J(s,m) into 'commit")

     (define-values (m-amb _sc-amb)
       (evaluate-tactical-arbiter-utilities
        #:iql-adv-vec iql-neutral #:r-eff-cvar 0.40 #:r-vis 0.40 #:r-req-commit-base 1.00
        #:s-surv 0.12 #:first-loss-f 0.45 #:raw-rec 'retreat #:local-vis-enemy-val 2200.0
        #:can-retreat-here? #t #:vanguard-enemy-dist 8.5 #:bleed-prefers-retreat? #t
        #:context (make-tactical-arbiter-context #:recent-bleed-severity 1.0)))
     (check-equal? m-amb 'retreat "W75-4b5: Close-range ambush wipeout bleed smoothly shifts J(s,m) into 'retreat"))))

(define fails (run-tests w75-suite))
(when (> fails 0)
  (error 'w75-mineral-hazards-pro-parity-and-arbiter-test "~a test(s) failed" fails))
(printf "w75-mineral-hazards-pro-parity-and-arbiter-test: ALL PASSED\n")
