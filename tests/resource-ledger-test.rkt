#lang racket/base

;; =============================================================================
;; Wave 65 Lane W65-P0-3 Focused Unit Tests (`tests/resource-ledger-test.rkt`)
;;
;; Covers all 3 W65-P0-3 fixes:
;;   1. Single-Producer Per-Unit Escrow Cap (`#5188737`):
;;      Multi-unit training/morphing reservations cap active batch size to
;;      `min(remaining-count, max(1, live-idle-or-soon-producer-slots))` across
;;      all races and producers (Stargate, Robo, Gateway, Barracks, Factory,
;;      Starport, Hatchery-Larva, High Templar -> Archon).
;;   2. Single Dead Proxy Probe Resilience (`#5187628`):
;;      Single dead proxy builder at 79s (1:19, < 105s) dispatches 1 replacement
;;      proxy worker without 2:13 abort (capped to 1 replacement), and >= 105s
;;      (or after replacement dies) gracefully redirects to in-base placement.
;;   3. `pvt-proxy-stargate-voidray.rkt` step ordering:
;;      Stalker #1 and Shield Battery #1 build while Stargate warps so Chrono
;;      Void Ray #1 starts immediately upon Stargate completion at 250M/150G.
;; =============================================================================

(require rackunit
         racket/list
         racket/math
         "../builds/schema.rkt"
         "../builds/registry.rkt"
         "../lib/neural/goal-cortex.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/macro/macro-types.rkt"
         "../lib/macro/resource-ledger.rkt"
         "../lib/macro/engine.rkt"
         "../lib/fairplay/human-attention-controller.rkt"
         "../lib/bot-runtime.rkt")

(define (mk-ledger-input #:frame [frame 4000]
                         #:race [race 'Protoss]
                         #:enemy-race [enemy-race 'Terran]
                         #:minerals [minerals 200]
                         #:gas [gas 120]
                         #:supply-used [supply-used 24]
                         #:supply-cap [supply-cap 39]
                         #:larva [larva 0]
                         #:mineral-harvesters [mw 16]
                         #:gas-harvesters [gw 6]
                         #:ready-bldgs [rdy (hasheq 'nexus 1 'pylon 2 'gateway 1 'assimilator 2 'cybernetics-core 1 'stargate 1)]
                         #:total-bldgs [tot #f]
                         #:units [units (hasheq 'probe 22)]
                         #:open-slots [open-slots (hasheq)]
                         #:slot-next-free-sec [next-free (hasheq)]
                         #:in-progress-etas [etas (hasheq)]
                         #:perception [fp #f]
                         #:override-playbook [pb #f]
                         #:anchors-xy [anchors (hasheq 'main '(37.0 . 34.0) 'natural '(65.0 . 30.0) 'proxy '(37.0 . 103.0))])
  (macro-step-input
   frame race enemy-race minerals gas supply-used supply-cap 0 larva mw gw
   rdy (or tot rdy) units #f '() '()
   open-slots next-free etas #f fp #f pb anchors))

(define (mk-fp-unit id sym x y #:hp [hp 40.0] #:max-hp [max-hp 40.0] #:bp [bp 1.0])
  (hasheq 'id id 'type sym 'x x 'y y 'z 12.0
          'hp hp 'max-hp max-hp 'shield 0.0 'max-shield 0.0 'build-progress bp))

(test-case "A producer can wait for minerals only when its other inputs are ready"
  (for* ([gas '(99 100)] [supply '(1 2)] [slots '(0 1)] [refused? '(#t #f)])
    (define input
      (mk-ledger-input #:minerals 0 #:gas gas #:supply-used 24 #:supply-cap (+ 24 supply)
                       #:open-slots (hasheq 'stargate slots)))
    (define ledger
      (make-resource-ledger
       (struct-copy macro-step-input input [physical-refusals (hasheq 'phoenix refused?)])))
    (check-equal? (ledger-ready-except-minerals? ledger 'phoenix 'stargate 100 2)
                  (and (= gas 100) (= supply 2) (= slots 1) (not refused?)))
    (check-false (ledger-try-commit! ledger (ledger-request 'phoenix 'counter-comp 'T1-core 'train
                                                           150 100 2 'stargate 25 1 #f 'counter-comp-train)))))

(test-case "Checking the affordable batch preserves funds, slots and reservations"
  (for* ([bank '(35 125 250)] [supply '(0 1 5)] [slots '(1 4)] [reserve? '(#f #t)])
    (define ledger
      (make-resource-ledger
       (mk-ledger-input #:race 'Zerg #:minerals bank #:larva slots
                        #:supply-used 24 #:supply-cap (+ 24 supply)
                        #:ready-bldgs (hasheq 'hatchery 2 'spawning-pool 1)
                        #:units (hasheq 'drone 22)
                        #:open-slots (hasheq 'worker 22 'townhall-any 2 'larva slots))))
    (when reserve?
      (ledger-reserve! ledger (ledger-request 'queen 'bo 'T0-survival 'train 150 0 2
                                              'townhall-any 36.0 1 #f 'defense)))
    (define req (ledger-request 'drone 'worker-expand 'T1-core 'train 200 0 4
                                'larva 12.0 4 #f 'worker-saturation))
    (define (snapshot)
      (list (resource-ledger-avail-min ledger) (resource-ledger-avail-gas ledger)
            (resource-ledger-avail-supply ledger) (hash-copy (resource-ledger-open-slots ledger))
            (ledger-committed-requests ledger)
            (map ledger-reservation-eta-fund-sec (resource-ledger-reservations ledger))))
    (define before (snapshot))
    (define n (ledger-max-committable-count ledger req))
    (check-equal? (ledger-max-committable-count ledger req) n)
    (check-equal? (snapshot) before)
    (define committed (ledger-try-commit! ledger req))
    (check-equal? n (if committed (ledger-request-count committed) 0))
    (unless reserve?
      (check-equal? n (min (quotient bank 50) supply slots)))))

(test-case "Research spends once per upgrade across controllers and parallel Tech Labs"
  (define input
    (mk-ledger-input #:race 'Terran #:minerals 207 #:gas 200
                     #:ready-bldgs (hasheq 'barracks 4 'barracks-techlab 4)
                     #:units (hasheq 'scv 22)))
  (define slot 'barracks-techlab-research)
  (define stim (ledger-request 'stimpack 'bo 'T1-core 'research 100 100 0 slot 100.0 1 #f 'test))
  (define retry (struct-copy ledger-request stim [controller 'counter-comp] [tier 'T2-macro]))
  (define shield (struct-copy ledger-request retry [id 'combat-shield] [slot-duration-sec 78.6]))
  (define (check-blocked ledger req)
    (check-false (ledger-can-commit-without-delay? ledger req))
    (check-equal? (ledger-max-committable-count ledger req) 0)
    (check-false (ledger-try-commit! ledger req))
    (check-false (ledger-reserve! ledger req)))
  (define ledger (make-resource-ledger input))
  (check-blocked ledger (struct-copy ledger-request stim [count 2] [min-cost 200] [gas-cost 200]))
  (check-not-false (ledger-reserve! ledger stim))
  (check-blocked ledger retry)
  (check-equal? (length (resource-ledger-reservations ledger)) 1)
  (ledger-prune! ledger (lambda (req) (eq? (ledger-request-id req) 'stimpack)))
  (check-equal? (ledger-try-commit! ledger retry) retry)
  (check-blocked ledger stim)
  (check-equal? (resource-ledger-reservations ledger) '())
  (check-equal? (ledger-committed-requests ledger) (list retry))
  (check-equal? (resource-ledger-avail-min ledger) 107)
  (check-equal? (resource-ledger-avail-gas ledger) 100)
  (check-equal? (ledger-open-slot-count ledger slot) 3)
  (check-equal? (ledger-try-commit! ledger shield) shield)
  (check-equal? (ledger-open-slot-count ledger slot) 2)
  (for ([observed (list (struct-copy macro-step-input input [pending-upgrades '(stimpack)])
                        (struct-copy macro-step-input input [researched-upgrades '(stimpack)]))]
        [available '(3 4)])
    (define fresh (make-resource-ledger observed))
    (check-blocked fresh stim)
    (check-equal? (ledger-open-slot-count fresh slot) available)
    (check-equal? (ledger-try-commit! fresh shield) shield))
  (define (with-open-bays n)
    (make-resource-ledger (struct-copy macro-step-input input [open-slots (hasheq slot n)])))
  (check-blocked (with-open-bays 0) stim)
  (for ([n '(1 2)])
    (define fresh (with-open-bays n))
    (check-not-false (ledger-reserve! fresh stim))
    (check-equal? (ledger-try-commit! fresh shield) (and (= n 2) shield))))

(test-case "A cancelled building can fund workers without delaying the reserved Queen"
  (define ledger
    (make-resource-ledger
     (mk-ledger-input #:race 'Zerg #:minerals 175 #:larva 2
                      #:ready-bldgs (hasheq 'hatchery 2 'spawning-pool 1)
                      #:units (hasheq 'drone 22)
                      #:open-slots (hasheq 'worker 22 'townhall-any 2 'larva 2))))
  (define nest (ledger-request 'baneling-nest 'bo 'T1-core 'build 100 50 0
                               'worker 0.0 1 #f 'test))
  (define queen (ledger-request 'queen 'bo 'T1-core 'train 150 0 2
                                'townhall-any 36.0 1 #f 'test))
  (define drones (ledger-request 'drone 'worker-expand 'T2-macro 'train 100 0 2
                                 'larva 12.0 2 #f 'test))
  (check-not-false (ledger-try-commit! ledger nest))
  (check-not-false (ledger-reserve! ledger queen))
  (define (deadline)
    (ledger-reservation-eta-fund-sec (car (resource-ledger-reservations ledger))))
  (define promised (deadline))
  (ledger-prune! ledger (lambda (rq) (eq? (ledger-request-id rq) 'baneling-nest)))
  (check-equal? (ledger-try-commit! ledger drones) drones)
  (check-true (<= (deadline) promised)))

(test-case "Removing a Factory add-on restores all linked production slots exactly once"
  (define ledger
    (make-resource-ledger
     (mk-ledger-input #:race 'Terran #:ready-bldgs (hasheq 'factory 1 'barracks 1)
                      #:open-slots (hasheq 'factory-bare 1 'factory-naked 1 'factory 1
                                           'barracks-naked 1 'barracks 1))))
  (define lab (ledger-request 'factory-techlab 'bo 'T1-core 'addon 50 25 0
                              'factory-bare 18.0 1 #f 'test))
  (define marine (ledger-request 'marine 'bo 'T1-core 'train 50 0 1
                                 'barracks-naked 18.0 1 #f 'test))
  (check-not-false (ledger-try-commit! ledger marine))
  (define before (hash-copy (resource-ledger-open-slots ledger)))
  (check-not-false (ledger-try-commit! ledger lab))
  (check-equal? (ledger-open-slot-count ledger 'factory-naked) 0)
  (check-exn exn:fail? (lambda () (ledger-retain-orders! ledger (list marine marine))))
  (for ([i (in-range 2)])
    (ledger-prune! ledger (lambda (rq) (eq? (ledger-request-id rq) 'factory-techlab)))
    (check-equal? (resource-ledger-open-slots ledger) before)
    (check-equal? (resource-ledger-avail-min ledger) 150)
    (check-equal? (resource-ledger-avail-gas ledger) 120)
    (check-equal? (resource-ledger-avail-supply ledger) 14)
    (check-equal? (resource-ledger-committed-orders ledger) (list marine)))
  (check-not-false (ledger-try-commit! ledger lab)))

;; =============================================================================
;; 1. Single-Producer Per-Unit Escrow Cap (#5188737)
;; =============================================================================
(test-case "W65-P0-3 (1a): 1 Stargate reserves strictly 250M/150G for void-ray count=2, while 2 Stargates reserve 500M/300G"
  ;; 1 Stargate idle: void-ray count=2 (500M/300G/8sup) MUST cap to count=1 (250M/150G/4sup)!
  (define led-1sg
    (make-resource-ledger
     (mk-ledger-input #:minerals 200 #:gas 120
                      #:ready-bldgs (hasheq 'nexus 1 'pylon 2 'gateway 1 'assimilator 2 'cybernetics-core 1 'stargate 1)
                      #:open-slots (hasheq 'worker 16 'gateway 1 'stargate 1))))
  (define vr2-req
    (ledger-request 'void-ray 'bo 'T1-core 'train 500 300 8 'stargate 43.0 2 #f 'bo-step))
  (define res-1sg (ledger-reserve! led-1sg vr2-req))
  (check-not-false res-1sg "1-Stargate void-ray count=2 reservation must succeed")
  (check-equal? (ledger-request-count (ledger-reservation-req res-1sg)) 1
                "1-Stargate escrow must cap batch count to 1")
  (check-equal? (ledger-request-min-cost (ledger-reservation-req res-1sg)) 250
                "1-Stargate escrow min-cost must be strictly 250M (never 500M)")
  (check-equal? (ledger-request-gas-cost (ledger-reservation-req res-1sg)) 150
                "1-Stargate escrow gas-cost must be strictly 150G (never 300G)")
  (check-equal? (ledger-request-supply-cost (ledger-reservation-req res-1sg)) 4
                "1-Stargate escrow supply-cost must be strictly 4 (never 8)")
  (check-= (ledger-reservation-cum-min-needed res-1sg) 250.0 1e-6
           "1-Stargate cum-min-needed must be 250.0")
  (check-= (ledger-reservation-cum-gas-needed res-1sg) 150.0 1e-6
           "1-Stargate cum-gas-needed must be 150.0")

  ;; Surplus minerals above 250M (360M/120G): 100M Shield Battery commits without blocking Void Ray #1!
  (define led-1sg-surplus
    (make-resource-ledger
     (mk-ledger-input #:minerals 360 #:gas 120
                      #:ready-bldgs (hasheq 'nexus 1 'pylon 2 'gateway 1 'assimilator 2 'cybernetics-core 1 'stargate 1)
                      #:open-slots (hasheq 'worker 16 'gateway 1 'stargate 1))))
  (check-not-false (ledger-reserve! led-1sg-surplus vr2-req))
  (define bat-req
    (ledger-request 'shield-battery 'bo 'T1-core 'build 100 0 0 'worker 0.0 1 #f 'bo-step))
  (check-not-false (ledger-try-commit! led-1sg-surplus bat-req)
                   "360M with 250M Void Ray #1 escrow must allow 100M Shield Battery immediately")

  ;; Instant 250M/150G is reached on 1 Stargate: ledger-try-commit! starts Void Ray #1 immediately!
  (define led-1sg-ready
    (make-resource-ledger
     (mk-ledger-input #:minerals 250 #:gas 150
                      #:ready-bldgs (hasheq 'nexus 1 'pylon 2 'gateway 1 'assimilator 2 'cybernetics-core 1 'stargate 1)
                      #:open-slots (hasheq 'worker 16 'gateway 1 'stargate 1))))
  (define vr-commit (ledger-try-commit! led-1sg-ready vr2-req))
  (check-not-false vr-commit "1 Stargate at exact 250M/150G must commit Void Ray #1 immediately")
  (check-equal? (ledger-request-count vr-commit) 1)

  ;; 0 idle Stargates, 1 Stargate finishing in 5.0s: still caps to count=1 (250M/150G)!
  (define led-1sg-soon
    (make-resource-ledger
     (mk-ledger-input #:minerals 200 #:gas 120
                      #:ready-bldgs (hasheq 'nexus 1 'pylon 2 'gateway 1 'assimilator 2 'cybernetics-core 1)
                      #:total-bldgs (hasheq 'nexus 1 'pylon 2 'gateway 1 'assimilator 2 'cybernetics-core 1 'stargate 1)
                      #:open-slots (hasheq 'worker 16 'gateway 1 'stargate 0)
                      #:slot-next-free-sec (hasheq 'stargate 5.0))))
  (define res-soon (ledger-reserve! led-1sg-soon vr2-req))
  (check-not-false res-soon "Soon-free Stargate (s-wait=5.0s) must reserve Void Ray #1")
  (check-equal? (ledger-request-count (ledger-reservation-req res-soon)) 1)
  (check-= (ledger-reservation-cum-min-needed res-soon) 250.0 1e-6)
  (check-= (ledger-reservation-cum-gas-needed res-soon) 150.0 1e-6)

  ;; 2 Stargates idle with enough bank/income to fund 500M/300G within 32s: reserves full 500M/300G!
  (define led-2sg
    (make-resource-ledger
     (mk-ledger-input #:minerals 300 #:gas 200
                      #:mineral-harvesters 28 #:gas-harvesters 9
                      #:ready-bldgs (hasheq 'nexus 2 'pylon 4 'gateway 2 'assimilator 3 'cybernetics-core 1 'stargate 2)
                      #:open-slots (hasheq 'worker 28 'gateway 2 'stargate 2))))
  (define res-2sg (ledger-reserve! led-2sg vr2-req))
  (check-not-false res-2sg "2-Stargate void-ray count=2 reservation must succeed")
  (check-equal? (ledger-request-count (ledger-reservation-req res-2sg)) 2
                "2 idle Stargates must reserve full count=2 (500M/300G)")
  (check-= (ledger-reservation-cum-min-needed res-2sg) 500.0 1e-6
           "2 idle Stargates must reserve 500M")
  (check-= (ledger-reservation-cum-gas-needed res-2sg) 300.0 1e-6
           "2 idle Stargates must reserve 300G")

  ;; 2 Stargates idle with low gas bank where 300G exceeds 32s horizon, but 150G fits: steps down to 1!
  (define led-2sg-tight
    (make-resource-ledger
     (mk-ledger-input #:minerals 200 #:gas 50
                      #:mineral-harvesters 16 #:gas-harvesters 6
                      #:ready-bldgs (hasheq 'nexus 1 'pylon 3 'gateway 1 'assimilator 2 'cybernetics-core 1 'stargate 2)
                      #:open-slots (hasheq 'worker 16 'gateway 1 'stargate 2))))
  (define res-2sg-tight (ledger-reserve! led-2sg-tight vr2-req))
  (check-not-false res-2sg-tight "2 Stargates with tight gas bank must step down to count=1 instead of dropping escrow")
  (check-equal? (ledger-request-count (ledger-reservation-req res-2sg-tight)) 1)
  (check-= (ledger-reservation-cum-min-needed res-2sg-tight) 250.0 1e-6)
  (check-= (ledger-reservation-cum-gas-needed res-2sg-tight) 150.0 1e-6))

(test-case "W65-P0-3 (1b): Multi-unit escrow cap works uniformly across all races & producers (Robo, Gateway, Barracks, Factory, Starport, Larva, Archon)"
  ;; Protoss 1 Robo (immortal count=2 = 550M/200G -> 275M/100G)
  (define led-robo
    (make-resource-ledger
     (mk-ledger-input #:minerals 200 #:gas 80
                      #:ready-bldgs (hasheq 'nexus 1 'pylon 2 'gateway 1 'assimilator 2 'cybernetics-core 1 'robotics-facility 1)
                      #:open-slots (hasheq 'worker 16 'robotics-facility 1))))
  (define res-imm (ledger-reserve! led-robo (ledger-request 'immortal 'bo 'T1-core 'train 550 200 8 'robotics-facility 39.0 2 #f 'bo-step)))
  (check-equal? (ledger-request-count (ledger-reservation-req res-imm)) 1)
  (check-= (ledger-reservation-cum-min-needed res-imm) 275.0 1e-6)
  (check-= (ledger-reservation-cum-gas-needed res-imm) 100.0 1e-6)

  ;; Protoss 1 Gateway (stalker count=2 = 250M/100G -> 125M/50G)
  (define led-gw
    (make-resource-ledger
     (mk-ledger-input #:minerals 80 #:gas 40
                      #:open-slots (hasheq 'worker 16 'gateway 1))))
  (define res-stk (ledger-reserve! led-gw (ledger-request 'stalker 'bo 'T1-core 'train 250 100 4 'gateway 30.0 2 #f 'bo-step)))
  (check-equal? (ledger-request-count (ledger-reservation-req res-stk)) 1)
  (check-= (ledger-reservation-cum-min-needed res-stk) 125.0 1e-6)
  (check-= (ledger-reservation-cum-gas-needed res-stk) 50.0 1e-6)

  ;; Terran 1 Reactor Barracks (2 open slots -> caps marine count=4 to 2 = 100M) vs 1 Naked Barracks (1 open slot -> caps to 1 = 50M)
  (define led-rax-rx
    (make-resource-ledger
     (mk-ledger-input #:race 'Terran #:enemy-race 'Protoss #:minerals 30 #:gas 0
                      #:ready-bldgs (hasheq 'command-center 1 'supply-depot 1 'barracks 1 'barracks-reactor 1)
                      #:open-slots (hasheq 'worker 16 'barracks-reactor 2 'barracks-naked 0))))
  (define res-mar-rx (ledger-reserve! led-rax-rx (ledger-request 'marine 'bo 'T1-core 'train 200 0 4 'barracks-reactor 18.0 4 #f 'bo-step)))
  (check-equal? (ledger-request-count (ledger-reservation-req res-mar-rx)) 2)
  (check-= (ledger-reservation-cum-min-needed res-mar-rx) 100.0 1e-6)

  (define led-rax-nk
    (make-resource-ledger
     (mk-ledger-input #:race 'Terran #:enemy-race 'Protoss #:minerals 30 #:gas 0
                      #:ready-bldgs (hasheq 'command-center 1 'supply-depot 1 'barracks 1)
                      #:open-slots (hasheq 'worker 16 'barracks-naked 1))))
  (define res-mar-nk (ledger-reserve! led-rax-nk (ledger-request 'marine 'bo 'T1-core 'train 200 0 4 'barracks-naked 18.0 4 #f 'bo-step)))
  (check-equal? (ledger-request-count (ledger-reservation-req res-mar-nk)) 1)
  (check-= (ledger-reservation-cum-min-needed res-mar-nk) 50.0 1e-6)

  ;; Terran 1 TechLab Factory (siege-tank count=2 = 300M/250G -> 150M/125G) & 1 Naked Starport (medivac count=2 = 200M/200G -> 100M/100G)
  (define led-fac-sp
    (make-resource-ledger
     (mk-ledger-input #:race 'Terran #:enemy-race 'Zerg #:minerals 100 #:gas 80
                      #:ready-bldgs (hasheq 'command-center 1 'refinery 2 'barracks 1 'factory 1 'factory-techlab 1 'starport 1)
                      #:open-slots (hasheq 'worker 16 'factory-techlab 1 'starport-naked 1))))
  (define res-tank (ledger-reserve! led-fac-sp (ledger-request 'siege-tank 'bo 'T1-core 'train 300 250 6 'factory-techlab 32.0 2 #f 'bo-step)))
  (check-equal? (ledger-request-count (ledger-reservation-req res-tank)) 1)
  (check-= (ledger-reservation-cum-min-needed res-tank) 150.0 1e-6)
  (check-= (ledger-reservation-cum-gas-needed res-tank) 125.0 1e-6)

  (define res-med (ledger-reserve! led-fac-sp (ledger-request 'medivac 'bo 'T1-core 'train 200 200 4 'starport-naked 30.0 2 #f 'bo-step)))
  (check-equal? (ledger-request-count (ledger-reservation-req res-med)) 1)
  (check-= (ledger-reservation-cum-min-needed res-med) 250.0 1e-6) ; 150M tank + 100M medivac
  (check-= (ledger-reservation-cum-gas-needed res-med) 225.0 1e-6) ; 125G tank + 100G medivac

  ;; Zerg Hatchery-Larva: 1 larva caps roach count=4 to 1 (75M/25G); 3 larva caps to 3 (225M/75G); 0 larva caps to 1 (75M/25G)
  (define led-z1
    (make-resource-ledger
     (mk-ledger-input #:race 'Zerg #:enemy-race 'Terran #:minerals 50 #:gas 20 #:larva 1
                      #:ready-bldgs (hasheq 'hatchery 1 'extractor 1 'spawning-pool 1 'roach-warren 1)
                      #:open-slots (hasheq 'worker 16 'larva 1))))
  (define res-z1 (ledger-reserve! led-z1 (ledger-request 'roach 'bo 'T1-core 'train 300 100 8 'larva 19.0 4 #f 'bo-step)))
  (check-equal? (ledger-request-count (ledger-reservation-req res-z1)) 1)
  (check-= (ledger-reservation-cum-min-needed res-z1) 75.0 1e-6)

  (define led-z3
    (make-resource-ledger
     (mk-ledger-input #:race 'Zerg #:enemy-race 'Terran #:minerals 100 #:gas 40 #:larva 3
                      #:ready-bldgs (hasheq 'hatchery 2 'extractor 2 'spawning-pool 1 'roach-warren 1)
                      #:open-slots (hasheq 'worker 22 'larva 3))))
  (define res-z3 (ledger-reserve! led-z3 (ledger-request 'roach 'bo 'T1-core 'train 300 100 8 'larva 19.0 4 #f 'bo-step)))
  (check-equal? (ledger-request-count (ledger-reservation-req res-z3)) 3)
  (check-= (ledger-reservation-cum-min-needed res-z3) 225.0 1e-6)

  (define led-z0
    (make-resource-ledger
     (mk-ledger-input #:race 'Zerg #:enemy-race 'Terran #:minerals 50 #:gas 20 #:larva 0
                      #:ready-bldgs (hasheq 'hatchery 1 'extractor 1 'spawning-pool 1 'roach-warren 1)
                      #:open-slots (hasheq 'worker 16 'larva 0))))
  (define res-z0 (ledger-reserve! led-z0 (ledger-request 'roach 'bo 'T1-core 'train 300 100 8 'larva 19.0 4 #f 'bo-step)))
  (check-equal? (ledger-request-count (ledger-reservation-req res-z0)) 1)
  (check-= (ledger-reservation-cum-min-needed res-z0) 75.0 1e-6)

  ;; Archon morph (2 High Templar per Archon): 2 HT caps archon count=2 to 1; 4 HT keeps 2!
  (define led-ht2
    (make-resource-ledger
     (mk-ledger-input #:minerals 0 #:gas 0
                      #:units (hasheq 'probe 22 'high-templar 2)
                      #:open-slots (hasheq 'worker 22 'high-templar 2))))
  (define res-ar1 (ledger-reserve! led-ht2 (ledger-request 'archon 'counter-comp 'T1-core 'morph-unit 0 0 0 'high-templar 8.6 2 #f 'test-archon)))
  (check-equal? (ledger-request-count (ledger-reservation-req res-ar1)) 1)

  (define led-ht4
    (make-resource-ledger
     (mk-ledger-input #:minerals 0 #:gas 0
                      #:units (hasheq 'probe 22 'high-templar 4)
                      #:open-slots (hasheq 'worker 22 'high-templar 4))))
  (define res-ar2 (ledger-reserve! led-ht4 (ledger-request 'archon 'counter-comp 'T1-core 'morph-unit 0 0 0 'high-templar 8.6 2 #f 'test-archon)))
  (check-equal? (ledger-request-count (ledger-reservation-req res-ar2)) 2))

;; =============================================================================
;; 2. Proxy staging, construction and single-builder replacement (#5187628)
;; =============================================================================
(define (check-cannon-rush profile enemy [minerals '()])
  (define rt (make-live-bot-runtime #:race 'Protoss #:cheese-mode? #t #:cheese-profile profile))
  (define (creep x y)
    (if (and (eq? enemy 'Zerg) (<= (+ (sqr (- x 134.5)) (sqr (- y 160.5))) 49)) 1 0))
  (define grids
    (hash 'width 192 'height 192 'placement-ref (lambda (x y) 1)
          'pathing-ref (lambda (x y) 1) 'height-ref (lambda (x y) 128)))
  (define (building id sym x y)
    (hash 'id id 'type sym 'x x 'y y 'build-progress 1.0))
  (define (tick f funds buildings)
    (define target (rt-cheese-proxy-xy rt))
    (define result
      (step-live-bot-runtime!
       rt
       (hash 'frame f 'race 'Protoss 'enemy-race enemy 'minerals funds 'gas 0
             'supply-used (if (< f 1100) 13 17) 'supply-cap 23
             'map-grids (if (< f 1100) grids (hash-set grids 'creep-ref creep))
             'our-ground-bfs (and (> f 0) (lambda (x y) (+ x y)))
             'base-x 32.0 'base-y 32.0 'natural-x 54.0 'natural-y 34.0
             'enemy-x 160.0 'enemy-y 160.0
             'enemy-natural-x (if (zero? f) 145.0 134.5)
             'enemy-natural-y (if (zero? f) 145.0 160.5)
             'mineral-patches minerals
             'expansion-pads (if (zero? f) '() '((134.5 . 160.5)))
             'ally-buildings (cons (building 401 'nexus 32.0 32.0) buildings)
             'ally-units
             (for/list ([id (in-range 500 517)])
               (define pt (if (and target (memv id (hash-ref (rt-cheese-state rt) 'proxy-worker-tags '())))
                              target '(32.0 . 32.0)))
               (hash 'id id 'type 'probe 'x (car pt) 'y (cdr pt) 'hp 20 'shield 20)))))
    (fairplay-step-result-wire-unit-commands (hash-ref result 'fairplay-step-result)))
  (for ([f '(0 4 404 408 412 416 420)]) (tick f 0 '()))
  (define (dist a b) (sqrt (+ (sqr (- (car a) (car b))) (sqr (- (cdr a) (cdr b))))))
  (define enemy-nat '(134.5 . 160.5))
  (define staged (rt-cheese-proxy-xy rt))
  (check-true (< (dist staged enemy-nat) 13.5))
  (define (first-order start funds bs ability)
    (for*/first ([f (in-range start (+ start 128) 4)] [cmd (in-list (tick f funds bs))]
                 #:when (= ability (fairplay-unit-cmd-ability-id cmd)))
      (cons (fairplay-unit-cmd-target-x cmd) (fairplay-unit-cmd-target-y cmd))))
  (define home (list (building 402 'pylon 39.0 33.0) (building 403 'forge 40.5 36.5)))
  (define pylon (first-order 1200 100 home 881))
  (check-true (pair? pylon))
  (when (eq? enemy 'Protoss) (check-equal? pylon staged))
  (define cannon (first-order 1700 150 (cons (building 404 'pylon (car pylon) (cdr pylon)) home) 887))
  (check-true (pair? cannon))
  (for* ([pt (in-list (list pylon cannon))] [dx '(-1 0)] [dy '(-1 0)])
    (check-equal? (creep (+ (car pt) dx) (+ (cdr pt) dy)) 0))
  (check-true (or (<= (dist cannon enemy-nat) 9.5)
                  (for/or ([m (in-list minerals)])
                    (<= (dist cannon (cons (hash-ref m 'x) (hash-ref m 'y))) 7.0))))
  (check-true (<= 2.0 (dist pylon cannon) 6.0)))

(test-case "PvP Cannon threatens the expansion after deferred terrain analysis"
  (check-cannon-rush 'pvp-cannon-rush 'Protoss))

(test-case "The reserved PvP Pylon site is buildable beside the enemy mineral line"
  (check-cannon-rush 'pvp-cannon-rush 'Protoss
                     (for/list ([id (in-naturals 600)] [dx (in-range -6 7 2)])
                       (hash 'id id 'x (+ 134.5 dx) 'y 167.5))))

(test-case "PvZ avoids newly revealed creep while keeping the Hatchery in range"
  (check-cannon-rush 'pvz-cannon-rush 'Zerg))

(test-case "Proxy SCVs leave on schedule before funding and build with the same workers"
  (define rt (make-live-bot-runtime #:race 'Terran #:cheese-mode? #t #:cheese-profile 'tvt-proxy-2rax-reaper))
  (define grids
    (hash 'width 192 'height 192 'placement-ref (lambda (x y) 1)
          'pathing-ref (lambda (x y) 1) 'height-ref (lambda (x y) 128)))
  (define (tick f [forward '()] [funded? #f])
    (define target (hash-ref (rt-cheese-state rt) 'proxy-xy #f))
    (define result
      (step-live-bot-runtime!
       rt
       (hash 'frame f 'race 'Terran 'enemy-race 'Terran
             'minerals (if funded? 160 0) 'gas 0 'supply-used (if funded? 15 13) 'supply-cap (if funded? 23 15)
             'map-grids grids 'our-ground-bfs (and (> f 0) (lambda (x y) (and (> x y) (+ x y))))
             'base-x 32.0 'base-y 32.0 'natural-x 54.0 'natural-y 34.0 'enemy-x 160.0 'enemy-y 160.0
             'ally-buildings
             (cons (hash 'id 401 'type 'command-center 'x 32.0 'y 32.0 'build-progress 1.0)
                   (if funded?
                       (list (hash 'id 402 'type 'supply-depot 'x 42.0 'y 32.0 'build-progress 1.0)
                             (hash 'id 403 'type 'refinery 'x 32.0 'y 25.0 'build-progress 1.0))
                       '()))
             'ally-units
             (for/list ([id (in-range 500 513)])
               (define xy (if (memv id forward) target '(32.0 . 32.0)))
               (hash 'id id 'type 'scv 'x (car xy) 'y (cdr xy) 'hp 45 'max-hp 45)))))
    (fairplay-step-result-wire-unit-commands (hash-ref result 'fairplay-step-result)))
  (define (tags) (hash-ref (rt-cheese-state rt) 'proxy-worker-tags '()))
  (for ([f '(0 44 88)]) (tick f))
  (check-equal? (tags) '() "No workers leave before four seconds")
  (define sent
    (for*/list ([f (in-range 92 148 4)] [cmd (in-list (tick f))]
                #:when (and (= (fairplay-unit-cmd-ability-id cmd) 16)
                            (> (fairplay-unit-cmd-target-x cmd) (fairplay-unit-cmd-target-y cmd))
                            (> (fairplay-unit-cmd-target-x cmd) 100.0))
                [id (in-list (fairplay-unit-cmd-unit-tags cmd))])
      id))
  (check-equal? (length sent) 2)
  (check-equal? (length (remove-duplicates sent)) 2)
  (check-equal? (sort (tags) <) (sort sent <))
  (check-equal? (hash-ref (rt-cheese-state rt) 'proxy-replacement-dispatched-cnt 0) 0)
  (define builders
    (for*/list ([f (in-range 980 1052 4)] [cmd (in-list (tick f sent #t))]
                #:when (= (fairplay-unit-cmd-ability-id cmd) 321)
                [id (in-list (fairplay-unit-cmd-unit-tags cmd))])
      id))
  (check-true (pair? builders))
  (check-true (andmap (lambda (id) (and (memv id sent) #t)) builders)))

(for ([scenario '((Protoss Terran pvt-proxy-stargate-voidray nexus probe 944 1)
                  (Protoss Protoss pvp-cannon-rush nexus probe 404 2)
                  (Zerg Zerg zvz-12pool-proxy-spine hatchery drone 1168 2)
                  (Terran Protoss tvp-proxy-2rax-marauder command-center scv 92 2)
                  (Terran Terran tvt-1base-111-tank-bunker command-center scv 92 0))])
  (define-values (race enemy profile base worker start n) (apply values scenario))
  (test-case (format "~a only reserves the scheduled proxy crew" profile)
    (define rt (make-live-bot-runtime #:race race #:cheese-mode? #t #:cheese-profile profile))
    (define (tags) (hash-ref (rt-cheese-state rt) 'proxy-worker-tags '()))
    (define (tick f [threat '()])
      (define result
        (step-live-bot-runtime!
         rt
         (hash 'frame f 'race race 'enemy-race enemy 'minerals 0 'gas 0 'supply-used 13 'supply-cap 15
               'base-x 32.0 'base-y 32.0 'natural-x 54.0 'natural-y 34.0 'enemy-x 160.0 'enemy-y 160.0
               'enemy-buildings threat
               'ally-buildings (list (hash 'id 401 'type base 'x 32.0 'y 32.0 'build-progress 1.0))
               'ally-units (for/list ([id (in-range 500 513)])
                             (define xy (if (memv id (tags)) 92.0 32.0))
                             (hash 'id id 'type worker 'x xy 'y xy 'hp 40 'max-hp 40)))))
      (fairplay-step-result-wire-unit-commands (hash-ref result 'fairplay-step-result)))
    (tick 0)
    (tick (- start 4))
    (check-equal? (tags) '())
    (for ([f (in-range start (+ start 80) 4)]) (tick f))
    (check-equal? (length (remove-duplicates (tags))) n)
    (when (eq? profile 'tvp-proxy-2rax-marauder)
      (define crew (tags))
      (define orders
        (tick 1748 (list (hash 'id 601 'type 'pylon 'x 40.0 'y 34.0 'build-progress 1.0)
                         (hash 'id 602 'type 'photon-cannon 'x 41.5 'y 34.0 'build-progress 0.7))))
      (check-equal? (rt-cheese-phase rt) 'fallback)
      (check-equal? (tags) '())
      (for ([id (in-list crew)])
        (check-true
         (for/or ([cmd (in-list orders)])
           (and (= (fairplay-unit-cmd-ability-id cmd) 16)
                (memv id (fairplay-unit-cmd-unit-tags cmd))
                (< (fairplay-unit-cmd-target-x cmd) 54.0))))))))

(test-case "W65-P0-3 (2a): Single dead proxy Probe at 79s (1:19) dispatches 1 replacement without 2:13 abort and caps replacements at 1"
  (define mps-p
    (for/list ([i (in-range 6)])
      (hash 'id (+ 65100 i) 'type 'mineral-field 'x (+ 28.0 (* 0.9 i)) 'y 32.0 'minerals 1500)))
  (define base-bldgs-cyber-warping
    (list (hash 'id 65110 'type 'nexus 'x 37.0 'y 34.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)
          (hash 'id 65111 'type 'pylon 'x 41.0 'y 44.0 'hp 200 'max-hp 200 'shield 200 'max-shield 200 'build-progress 1.0)
          (hash 'id 65112 'type 'gateway 'x 46.0 'y 42.0 'hp 500 'max-hp 500 'shield 500 'max-shield 500 'build-progress 1.0)
          (hash 'id 65113 'type 'assimilator 'x 31.0 'y 38.0 'hp 300 'max-hp 300 'shield 300 'max-shield 300 'build-progress 1.0)
          (hash 'id 65114 'type 'cybernetics-core 'x 35.0 'y 45.0 'hp 250 'max-hp 550 'shield 250 'max-shield 550 'build-progress 0.45)))
  (define probes-alive-19
    (for/list ([i (in-range 19)])
      (hash 'id (+ 65130 i) 'type 'probe 'x (+ 34.0 (* 0.25 i)) 'y 33.0
            'hp 20 'max-hp 20 'shield 20 'max-shield 20 'order-ability-id 3666)))

  (define rt (make-live-bot-runtime #:race 'Protoss #:cheese-mode? #t #:cheese-profile 'pvt-proxy-stargate-voidray))
  ;; Seed Probe #1 (tag 65199) as previously dispatched proxy builder, now killed at 79s (f=1770)
  (hash-set! (rt-cheese-state rt) 'dispatched-proxy-builder-tags '(65199))
  (hash-set! (rt-cheese-state rt) 'proxy-worker-tags '(65199))
  (hash-set! (rt-cheese-state rt) 'proxy-xy '(37.0 . 103.0))

  ;; Step at 79.0s (f=1770, exact #5187628 1:19 death frame) with < 100M (70M) so BO cannot place Pylon yet:
  ;; runtime must stay in 'build and dispatch exactly 1 replacement proxy Probe!
  (void (step-live-bot-runtime!
         rt
         (hash 'frame 1770 'race 'Protoss 'enemy-race 'Terran
               'minerals 70 'gas 40 'supply-used 19 'supply-cap 23
               'base-x 37.0 'base-y 34.0 'natural-x 65.0 'natural-y 30.0 'enemy-x 37.0 'enemy-y 145.0
               'ally-buildings base-bldgs-cyber-warping
               'ally-units probes-alive-19
               'enemy-units '()
               'mineral-patches mps-p)))
  (define cst (rt-cheese-state rt))
  (check-true (cheese-mode-active? rt)
              "W65-P0-3: Single dead proxy Probe at 79s (1:19) must NOT abort cheese mode")
  (check-equal? (rt-cheese-phase rt) 'build
                "W65-P0-3: Single dead proxy Probe at 79s must remain in 'build")
  (check-equal? (hash-ref cst 'proxy-builder-deaths 0) 1)
  (check-false (hash-ref cst 'proxy-in-base-redirect? #f)
               "W65-P0-3: At 79s (< 105s) must dispatch replacement rather than abandoning proxy immediately")
  (check-equal? (hash-ref cst 'proxy-replacement-dispatched-cnt 0) 1
                "W65-P0-3: Exactly 1 replacement proxy Probe must be dispatched at 79s")
  (define repl-tags (hash-ref cst 'proxy-worker-tags '()))
  (check-equal? (length repl-tags) 1
                "W65-P0-3: proxy-worker-tags must contain the 1 dispatched replacement Probe")
  (define repl-wid (car repl-tags))
  (check-true (not (= repl-wid 65199))
              "W65-P0-3: Replacement tag must be a fresh live Probe")

  ;; Step forward to 2:13 (f=2979, exact #5187628 abort timestamp) with replacement Probe alive:
  ;; must stay in 'build (NO 2:13 :fallback abort) and never dispatch a 2nd replacement!
  (define base-bldgs-cyber-done
    (list (hash 'id 65110 'type 'nexus 'x 37.0 'y 34.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)
          (hash 'id 65111 'type 'pylon 'x 41.0 'y 44.0 'hp 200 'max-hp 200 'shield 200 'max-shield 200 'build-progress 1.0)
          (hash 'id 65112 'type 'gateway 'x 46.0 'y 42.0 'hp 500 'max-hp 500 'shield 500 'max-shield 500 'build-progress 1.0)
          (hash 'id 65113 'type 'assimilator 'x 31.0 'y 38.0 'hp 300 'max-hp 300 'shield 300 'max-shield 300 'build-progress 1.0)
          (hash 'id 65115 'type 'assimilator 'x 31.0 'y 30.0 'hp 300 'max-hp 300 'shield 300 'max-shield 300 'build-progress 1.0)
          (hash 'id 65114 'type 'cybernetics-core 'x 35.0 'y 45.0 'hp 550 'max-hp 550 'shield 550 'max-shield 550 'build-progress 1.0)))
  (define probes-with-repl-near
    (map (lambda (u)
           (if (= (hash-ref u 'id 0) repl-wid)
               (hash-set (hash-set (hash-set u 'x 37.0) 'y 95.0) 'order-ability-id 16)
               u))
         probes-alive-19))
  (void (step-live-bot-runtime!
         rt
         (hash 'frame 2979 'race 'Protoss 'enemy-race 'Terran
               'minerals 160 'gas 155 'supply-used 21 'supply-cap 23
               'base-x 37.0 'base-y 34.0 'natural-x 65.0 'natural-y 30.0 'enemy-x 37.0 'enemy-y 145.0
               'ally-buildings base-bldgs-cyber-done
               'ally-units probes-with-repl-near
               'enemy-units '()
               'mineral-patches mps-p)))
  (check-true (cheese-mode-active? rt)
              "W65-P0-3: At 2:13 (f=2979) with replacement Probe alive, must NOT abort to :fallback")
  (check-equal? (rt-cheese-phase rt) 'build)
  (check-equal? (hash-ref cst 'proxy-replacement-dispatched-cnt 0) 1
                "W65-P0-3: Replacement count must stay capped at 1")

  ;; Now kill the replacement Probe too (dead-proxy-builders = 2): must NOT feed a 3rd Probe,
  ;; and must gracefully redirect to in-base Stargate placement without aborting!
  (define probes-after-2nd-death
    (filter (lambda (u) (not (= (hash-ref u 'id 0) repl-wid))) probes-alive-19))
  (void (step-live-bot-runtime!
         rt
         (hash 'frame 3000 'race 'Protoss 'enemy-race 'Terran
               'minerals 200 'gas 160 'supply-used 20 'supply-cap 23
               'base-x 37.0 'base-y 34.0 'natural-x 65.0 'natural-y 30.0 'enemy-x 37.0 'enemy-y 145.0
               'ally-buildings base-bldgs-cyber-done
               'ally-units probes-after-2nd-death
               'enemy-units '()
               'mineral-patches mps-p)))
  (check-true (cheese-mode-active? rt)
              "W65-P0-3: After replacement dies, must redirect in-base rather than aborting with 0 Stargates")
  (check-equal? (rt-cheese-phase rt) 'build)
  (check-true (hash-ref cst 'proxy-in-base-redirect? #f)
              "W65-P0-3: 2nd proxy builder death must latch proxy-in-base-redirect? = #t")
  (check-equal? (hash-ref cst 'proxy-replacement-dispatched-cnt 0) 1
                "W65-P0-3: Must NEVER dispatch a 2nd replacement Probe")
  (check-equal? (hash-ref cst 'proxy-worker-tags '()) '()
                "W65-P0-3: In-base redirect must clear proxy-worker-tags"))

(test-case "W65-P0-3 (2b): Single dead proxy Probe at >= 105s redirects Stargate cleanly to in-base placement without 2:13 abort"
  (define mps-p
    (for/list ([i (in-range 6)])
      (hash 'id (+ 65200 i) 'type 'mineral-field 'x (+ 28.0 (* 0.9 i)) 'y 32.0 'minerals 1500)))
  (define base-bldgs-p
    (list (hash 'id 65210 'type 'nexus 'x 37.0 'y 34.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)
          (hash 'id 65211 'type 'pylon 'x 41.0 'y 44.0 'hp 200 'max-hp 200 'shield 200 'max-shield 200 'build-progress 1.0)
          (hash 'id 65212 'type 'gateway 'x 46.0 'y 42.0 'hp 500 'max-hp 500 'shield 500 'max-shield 500 'build-progress 1.0)
          (hash 'id 65213 'type 'assimilator 'x 31.0 'y 38.0 'hp 300 'max-hp 300 'shield 300 'max-shield 300 'build-progress 1.0)
          (hash 'id 65214 'type 'assimilator 'x 31.0 'y 30.0 'hp 300 'max-hp 300 'shield 300 'max-shield 300 'build-progress 1.0)
          (hash 'id 65215 'type 'cybernetics-core 'x 35.0 'y 45.0 'hp 550 'max-hp 550 'shield 550 'max-shield 550 'build-progress 1.0)))
  (define probes-20
    (for/list ([i (in-range 20)])
      (hash 'id (+ 65230 i) 'type 'probe 'x (+ 34.0 (* 0.25 i)) 'y 33.0
            'hp 20 'max-hp 20 'shield 20 'max-shield 20 'order-ability-id 3666)))

  (define rt-late (make-live-bot-runtime #:race 'Protoss #:cheese-mode? #t #:cheese-profile 'pvt-proxy-stargate-voidray))
  (hash-set! (rt-cheese-state rt-late) 'dispatched-proxy-builder-tags '(65299))
  (hash-set! (rt-cheese-state rt-late) 'proxy-worker-tags '(65299))
  (hash-set! (rt-cheese-state rt-late) 'proxy-xy '(37.0 . 103.0))

  ;; Step at 110.0s (f=2464 >= 105s) with CyberCore ready and 280M/160G (covers Pylon #2 + Stargate):
  ;; Must redirect to in-base placement (proxy-in-base-redirect? = #t), stay in 'build, and issue BUILD_STARGATE in Main!
  (define res-110
    (step-live-bot-runtime!
     rt-late
     (hash 'frame 2464 'race 'Protoss 'enemy-race 'Terran
           'minerals 280 'gas 160 'supply-used 20 'supply-cap 23
           'base-x 37.0 'base-y 34.0 'natural-x 65.0 'natural-y 30.0 'enemy-x 37.0 'enemy-y 145.0
           'ally-buildings base-bldgs-p
           'ally-units probes-20
           'enemy-units '()
           'mineral-patches mps-p)))
  (define cst-late (rt-cheese-state rt-late))
  (check-true (cheese-mode-active? rt-late)
              "W65-P0-3: Single dead proxy Probe at >= 105s must NOT abort opening")
  (check-equal? (rt-cheese-phase rt-late) 'build)
  (check-true (hash-ref cst-late 'proxy-in-base-redirect? #f)
              "W65-P0-3: Single dead proxy Probe at >= 105s must set proxy-in-base-redirect? = #t")
  (check-equal? (hash-ref cst-late 'proxy-replacement-dispatched-cnt 0) 0
                "W65-P0-3: At >= 105s must not feed a cross-map replacement Probe")

  ;; Verify wire BUILD_STARGATE and BUILD_PYLON commands are issued in-base (near Main 37,34, NOT forward proxy 37,103)
  (define fp-110 (hash-ref res-110 'fairplay-step-result #f))
  (check-true (fairplay-step-result? fp-110))
  (define sg-aid (resolve-symbol-ability-id 'build 'stargate))
  (define pyl-aid (resolve-symbol-ability-id 'build 'pylon))
  (define sg-wcmds
    (filter (lambda (c) (= (fairplay-unit-cmd-ability-id c) sg-aid))
            (fairplay-step-result-wire-unit-commands fp-110)))
  (define pyl-wcmds
    (filter (lambda (c) (= (fairplay-unit-cmd-ability-id c) pyl-aid))
            (fairplay-step-result-wire-unit-commands fp-110)))
  (check-true (pair? sg-wcmds)
              "W65-P0-3: In-base redirect must emit wire BUILD_STARGATE immediately when CyberCore is ready")
  (for ([wc (in-list (append sg-wcmds pyl-wcmds))])
    (define sx (fairplay-unit-cmd-target-x wc))
    (define sy (fairplay-unit-cmd-target-y wc))
    (define d-main (sqrt (+ (sqr (- sx 37.0)) (sqr (- sy 34.0)))))
    (define d-proxy (sqrt (+ (sqr (- sx 37.0)) (sqr (- sy 103.0)))))
    (check-true (< d-main d-proxy)
                (format "W65-P0-3: Redirected structure (~a,~a) must be placed in-base (d-main=~a < d-proxy=~a)"
                        sx sy d-main d-proxy)))

  ;; Verify at 2:13 (f=2979) with in-base Stargate warping, opening stays alive with >= 0.68 viability!
  (define inbase-sg
    (hash 'id 65216 'type 'stargate 'x 42.0 'y 40.0 'hp 300 'max-hp 600 'shield 300 'max-shield 600 'build-progress 0.45))
  (void (step-live-bot-runtime!
         rt-late
         (hash 'frame 2979 'race 'Protoss 'enemy-race 'Terran
               'minerals 220 'gas 120 'supply-used 22 'supply-cap 31
               'base-x 37.0 'base-y 34.0 'natural-x 65.0 'natural-y 30.0 'enemy-x 37.0 'enemy-y 145.0
               'ally-buildings (append base-bldgs-p (list inbase-sg))
               'ally-units probes-20
               'enemy-units '()
               'mineral-patches mps-p)))
  (check-true (cheese-mode-active? rt-late)
              "W65-P0-3: Warping in-base Stargate at 2:13 must stay active")
  (check-equal? (rt-cheese-phase rt-late) 'build)
  (check-true (>= (rt-cheese-opening-viability rt-late) 0.68)
              "W65-P0-3: Started in-base Stargate must hold >= 0.68 opening-viability"))

;; =============================================================================
;; 3. Tightened `pvt-proxy-stargate-voidray.rkt` Step Ordering
;; =============================================================================
(test-case "W65-P0-3 (3): pvt-proxy-stargate-voidray schedules Stalker #1 & Battery #1 before Void Ray #1 and starts Chrono Void Ray #1 immediately at 250M/150G"
  (define pb (lookup-playbook-by-id 'pvt-proxy-stargate-voidray))
  (define steps (bo-playbook-steps pb))
  (define (step-idx-of sym [cnt #f])
    (define st
      (findf (lambda (s)
               (and (eq? (bo-step-target-sym s) sym)
                    (or (not cnt) (= (bo-step-target-count s) cnt))))
             steps))
    (and st (bo-step-index st)))
  (define sg-i (step-idx-of 'stargate))
  (define stk1-i (step-idx-of 'stalker 1))
  (define bat1-i (step-idx-of 'shield-battery 1))
  (define vr1-i (step-idx-of 'void-ray 1))
  (define wg-i (step-idx-of 'warp-gate-research))
  (define stk2-i (step-idx-of 'stalker 2))
  (define vr2-i (step-idx-of 'void-ray 2))
  (check-true (and sg-i stk1-i bat1-i vr1-i vr2-i wg-i
                   (not stk2-i)
                   (< sg-i stk1-i)
                   (< sg-i bat1-i)
                   (< stk1-i vr1-i)
                   (< bat1-i vr1-i)
                   (< vr1-i vr2-i)
                   (< vr2-i wg-i))
              "W74/W65-P0-3: Stargate -> Stalker #1 & Battery #1 -> Void Ray #1 -> Void Ray #2 -> WarpGate (no gas-stealing Stalker #2)")

  ;; End-to-end macro-engine check: when Stargate finishes with Stalker #1 & Battery #1 done and exact 250M/150G,
  ;; Void Ray #1 commits IMMEDIATELY with #:chrono #t (never blocked by Stalker #2 or 500M/300G escrow)!
  (define fp-sg-done
    (build-frame-perception
     4010
     (list (mk-fp-unit 65301 'probe 37.0 100.0) (mk-fp-unit 65302 'stalker 42.0 42.0))
     (list (mk-fp-unit 65310 'nexus 37.0 34.0)
           (mk-fp-unit 65311 'pylon 41.0 44.0)
           (mk-fp-unit 65312 'gateway 46.0 42.0)
           (mk-fp-unit 65313 'assimilator 31.0 38.0)
           (mk-fp-unit 65314 'assimilator 31.0 30.0)
           (mk-fp-unit 65315 'cybernetics-core 35.0 45.0)
           (mk-fp-unit 65316 'pylon 37.0 103.0)
           (mk-fp-unit 65317 'stargate 40.0 103.0)
           (mk-fp-unit 65318 'shield-battery 37.0 106.0))
     '() '() #:race 'Protoss #:minerals 250 #:vespene 150 #:supply-used 24 #:supply-cap 31))
  (define st-m (make-macro-engine-state))
  (define out-vr1
    (step-macro-engine!
     st-m
     (mk-ledger-input #:frame 4010 #:minerals 250 #:gas 150
                      #:supply-used 24 #:supply-cap 31
                      #:mineral-harvesters 16 #:gas-harvesters 6
                      #:ready-bldgs (hasheq 'nexus 1 'pylon 2 'gateway 1 'assimilator 2
                                            'cybernetics-core 1 'stargate 1 'shield-battery 1)
                      #:units (hasheq 'probe 22 'stalker 1)
                      #:open-slots (hasheq 'worker 16 'townhall-any 1 'gateway 1 'stargate 1 'cybernetics-core 1)
                      #:perception fp-sg-done
                      #:override-playbook pb)))
  (define vr-ords
    (filter (lambda (o) (eq? (macro-order-sym o) 'void-ray))
            (macro-step-output-orders out-vr1)))
  (check-true (pair? vr-ords)
              "W65-P0-3: At exact 250M/150G on Stargate completion, Void Ray #1 must commit immediately")
  (check-equal? (macro-order-count (car vr-ords)) 1)
  (check-true (macro-order-chrono? (car vr-ords))
              "W65-P0-3: Void Ray #1 order must carry #:chrono #t"))

;; -----------------------------------------------------------------------------
;; Wave 70 Lane W70-P0-2: Non-0-Gas Neural Stoichiometry & Simplex Escrow Arbitration
;; -----------------------------------------------------------------------------
(let ()
  ;; (1) Non-0-gas composition (`comp-mix` uses gas AND `g-fac-sec > 0.0`):
  ;;     Counterfactual shift from low-gas mineral-army directive to high tech+upgrade gas directive
  ;;     genuinely lifts `gas-demand-rate` and `target-gas-workers` (`G*`)!
  (define inp-gas3b
    (mk-ledger-input #:frame 8064 #:minerals 280 #:gas 110
                     #:supply-used 84 #:supply-cap 110
                     #:mineral-harvesters 36 #:gas-harvesters 6
                     #:ready-bldgs (hasheq 'nexus 3 'pylon 7 'gateway 3 'assimilator 3
                                           'cybernetics-core 1 'twilight-council 1 'forge 1)
                     #:units (hasheq 'probe 42 'zealot 8 'stalker 4)
                     #:open-slots (hasheq 'worker 36 'townhall-any 3 'gateway 2 'forge 1 'twilight-council 1)))
  (define mix-gas (hasheq 'zealot 0.65 'stalker 0.35))
  (define goals-min-focus (goal-activations 0.70 0.65 0.04 0.04 0.55 0.35 0.25 0.65 0.05 0.15))
  (define goals-gas-focus (goal-activations 0.35 0.15 0.96 0.96 0.30 0.85 0.60 0.30 0.05 0.20))
  (define ldg-lo (make-resource-ledger inp-gas3b))
  (define ldg-hi (make-resource-ledger inp-gas3b))
  (set-ledger-neural-directive! ldg-lo (evaluate-canonical-goal-directive goals-min-focus))
  (set-ledger-neural-directive! ldg-hi (evaluate-canonical-goal-directive goals-gas-focus))
  (define rep-lo (compute-flow-stoichiometry ldg-lo inp-gas3b #:comp-mix mix-gas #:goals goals-min-focus))
  (define rep-hi (compute-flow-stoichiometry ldg-hi inp-gas3b #:comp-mix mix-gas #:goals goals-gas-focus))
  (check-true (> (flow-stoichiometry-report-gas-demand-rate rep-hi)
                 (+ (flow-stoichiometry-report-gas-demand-rate rep-lo) 90.0))
              (format "W70-P0-2: Non-0-gas neural tech/upgrade directive lifts gas-demand-rate by >90 G/min (lo=~a hi=~a)"
                      (flow-stoichiometry-report-gas-demand-rate rep-lo)
                      (flow-stoichiometry-report-gas-demand-rate rep-hi)))
  (check-true (> (flow-stoichiometry-report-target-gas-workers rep-hi)
                 (flow-stoichiometry-report-target-gas-workers rep-lo))
              (format "W70-P0-2: Non-0-gas neural tech/upgrade directive lifts G* (lo=~a hi=~a)"
                      (flow-stoichiometry-report-target-gas-workers rep-lo)
                      (flow-stoichiometry-report-target-gas-workers rep-hi)))

  ;; (2) `ledger-reserve!` expansion horizon arbitration from `goal-flow-simplex` + `nabla Phi_theta`:
  ;;     At 210M bank (~7.2s missing @ ~26 M/s), active neural army+tech spike rejects premature 400M Nexus
  ;;     freeze while high neural expand directive reserves the 400M Nexus cleanly!
  (define inp-exp-arb
    (mk-ledger-input #:frame 8064 #:minerals 210 #:gas 140
                     #:supply-used 84 #:supply-cap 110
                     #:mineral-harvesters 27 #:gas-harvesters 6
                     #:ready-bldgs (hasheq 'nexus 3 'pylon 7 'gateway 6 'assimilator 3 'cybernetics-core 1)
                     #:units (hasheq 'probe 33 'stalker 12)
                     #:open-slots (hasheq 'worker 27 'townhall-any 3 'gateway 4)))
  (define exp-req
    (ledger-request 'nexus 'worker-expand 'T1-core 'expand 400 0 0 'worker 0.0 1 #f 'expand-pro-curve))
  (define ldg-spike (make-resource-ledger inp-exp-arb))
  (set-ledger-neural-directive!
   ldg-spike
   (evaluate-canonical-goal-directive (goal-activations 0.20 0.03 0.90 0.88 0.30 0.96 0.80 0.15 0.05 0.20)))
  (define ldg-expand (make-resource-ledger inp-exp-arb))
  (set-ledger-neural-directive!
   ldg-expand
   (evaluate-canonical-goal-directive (goal-activations 0.75 0.95 0.25 0.25 0.35 0.25 0.20 0.70 0.05 0.20)))
  (check-true (not (ledger-reserve! ldg-spike exp-req))
              "W70-P0-2: Active neural army+tech timing spike defers 400M Nexus escrow at 210M bank")
  (check-true (ledger-reservation? (ledger-reserve! ldg-expand exp-req))
              "W70-P0-2: High neural expand directive reserves 400M Nexus cleanly at 210M bank"))

;; -----------------------------------------------------------------------------
;; Wave 72 Lane W72-P0-2.1: Cross-Resource Gas-Locking-Minerals Escrow Bypass &
;; Supply-Provider Escrow Protection
;; -----------------------------------------------------------------------------
(test-case "W72-P0-2 (1): Strictly gas-bottlenecked ahead reservation unblocks 0-gas combat & infra commits and >=2 multi-slot pools"
  ;; Protoss: 240M / 20G, 36 mineral Probes (~25 M/s), 6 gas Probes (~3.8 G/s).
  ;; Reserve Stalker (125M / 50G on warp-gate, wg ~ 7.9s > max(3.5, 0 + 2.5)) AND Colossus (300M / 200G on robotics-facility, wg ~ 47s).
  ;; With 4 open WarpGates (>= 2 multi-slot pool), 0-gas Zealot (100M/0G) and Gateway (150M/0G) commit WITHOUT delay,
  ;; while 0-gas + >0-gas Sentry (50M/100G) is still blocked!
  (define ldg-p
    (make-resource-ledger
     (mk-ledger-input #:frame 9000 #:minerals 260 #:gas 20
                      #:supply-used 96 #:supply-cap 140
                      #:mineral-harvesters 36 #:gas-harvesters 9
                      #:ready-bldgs (hasheq 'nexus 3 'pylon 10 'warp-gate 4 'assimilator 3
                                            'cybernetics-core 1 'robotics-facility 1 'robotics-bay 1)
                      #:open-slots (hasheq 'worker 36 'warp-gate 4 'gateway 4 'robotics-facility 1))))
  (check-true (ledger-reservation?
               (ledger-reserve! ldg-p (ledger-request 'stalker 'counter-comp 'T1-core 'train 125 50 2 'warp-gate 20.0 1 #f 'test-stk))))
  (check-true (ledger-reservation?
               (ledger-reserve! ldg-p (ledger-request 'colossus 'counter-comp 'T1-core 'train 300 200 6 'robotics-facility 54.0 1 #f 'test-col))))
  ;; Gas-spending candidate (`gb > 0`) when gas becomes available or checked is NOT eligible for 0-gas bypass
  (define ldg-p-gas-cand
    (make-resource-ledger
     (mk-ledger-input #:frame 9000 #:minerals 260 #:gas 60
                      #:supply-used 96 #:supply-cap 140
                      #:mineral-harvesters 36 #:gas-harvesters 6
                      #:ready-bldgs (hasheq 'nexus 3 'pylon 10 'warp-gate 4 'assimilator 2
                                            'cybernetics-core 1 'robotics-facility 1 'robotics-bay 1)
                      #:open-slots (hasheq 'worker 36 'warp-gate 4 'gateway 4 'robotics-facility 1))))
  (void (ledger-reserve! ldg-p-gas-cand (ledger-request 'colossus 'counter-comp 'T1-core 'train 300 200 6 'robotics-facility 54.0 1 #f 'test-col)))
  (check-false (ledger-can-commit-without-delay?
                ldg-p-gas-cand
                (ledger-request 'sentry 'counter-comp 'T2-macro 'train 50 50 2 'warp-gate 23.0 1 #f 'test-sen))
               "W72-P0-2: Gas-spending candidate (gb > 0) must NOT bypass gas-bottlenecked Colossus escrow")
  ;; 0-gas Zealot (100M) commits cleanly on multi-slot WarpGate pool (4 open >= 2) while Stalker + Colossus wait on gas!
  (define com-zealot
    (ledger-try-commit! ldg-p (ledger-request 'zealot 'counter-comp 'T2-macro 'train 100 0 2 'warp-gate 20.0 1 #f 'test-zlt)))
  (check-true (ledger-request? com-zealot)
              "W72-P0-2: 0-gas Zealot must bypass gas-bottlenecked Stalker+Colossus mineral & >=2 WarpGate locks")
  ;; Remaining 160M also funds a 150M 0-gas Gateway because 36 mineral harvesters replenish 425M well before 47s Vespene wait!
  (define com-gw
    (ledger-try-commit! ldg-p (ledger-request 'gateway 'infra 'T2-macro 'build 150 0 0 'worker 0.0 1 #f 'test-gw)))
  (check-true (ledger-request? com-gw)
              "W72-P0-2: 0-gas Gateway macro sink must commit instead of stalling minerals behind 47s gas wait"))

(test-case "W72-P0-2 (2): Singleton TechLab slot stays reserved when free=1, while non-gas-bottlenecked Nexus & supply escrows stay protected"
  ;; (a) Singleton TechLab (`barracks-techlab = 1` open): gas-bottlenecked Marauder (wg ~ 9.5s) still reserves the 1 TechLab against a 21s Marine on TechLab
  (define ldg-tl1
    (make-resource-ledger
     (mk-ledger-input #:race 'Terran #:enemy-race 'Protoss #:frame 7000 #:minerals 200 #:gas 5
                      #:supply-used 70 #:supply-cap 100
                      #:mineral-harvesters 28 #:gas-harvesters 3
                      #:ready-bldgs (hasheq 'orbital-command 2 'supply-depot 6 'refinery 1 'barracks 2 'barracks-techlab 1 'barracks-reactor 1)
                      #:open-slots (hasheq 'worker 28 'barracks-techlab 1 'barracks-reactor 2))))
  (check-true (ledger-reservation?
               (ledger-reserve! ldg-tl1 (ledger-request 'marauder 'counter-comp 'T1-core 'train 100 25 2 'barracks-techlab 21.0 1 #f 'test-mar))))
  (check-false (ledger-can-commit-without-delay?
                ldg-tl1
                (ledger-request 'marine 'counter-comp 'T2-macro 'train 50 0 1 'barracks-techlab 18.0 1 #f 'test-m-tl))
               "W72-P0-2: Singleton 1-open TechLab slot remains reserved for gas-waiting Marauder when db (18s) > tau_j")
  (check-true (ledger-request?
               (ledger-try-commit! ldg-tl1 (ledger-request 'marine 'counter-comp 'T2-macro 'train 100 0 2 'barracks-reactor 18.0 2 #f 'test-m-rx)))
              "W72-P0-2: Disjoint >=2 Reactor Marines commit freely while Marauder waits on gas")

  ;; (b) Non-gas-bottlenecked 400M/0G Nexus reservation is NEVER bypassed by 0-gas Gateway
  (define ldg-nx
    (make-resource-ledger
     (mk-ledger-input #:frame 6000 #:minerals 300 #:gas 100
                      #:supply-used 60 #:supply-cap 86
                      #:mineral-harvesters 28 #:gas-harvesters 6
                      #:open-slots (hasheq 'worker 28))))
  (check-true (ledger-reservation?
               (ledger-reserve! ldg-nx (ledger-request 'nexus 'worker-expand 'T1-core 'expand 400 0 0 'worker 0.0 1 #f 'expand-pro-curve))))
  (check-false (ledger-can-commit-without-delay?
                ldg-nx
                (ledger-request 'gateway 'infra 'T2-macro 'build 150 0 0 'worker 0.0 1 #f 'test-gw-block))
               "W72-P0-2: Mineral-bottlenecked 400M/0G Nexus escrow must NOT be bypassed by 150M Gateway")

  ;; (c) Supply-provider reservation (`controller = 'supply`) is protected from T0-survival supply-consuming unit raid when free supply <= 4
  (define ldg-sup
    (make-resource-ledger
     (mk-ledger-input #:race 'Zerg #:enemy-race 'Zerg #:frame 3100 #:minerals 75 #:gas 40
                      #:supply-used 28 #:supply-cap 30
                      #:mineral-harvesters 16 #:gas-harvesters 3
                      #:ready-bldgs (hasheq 'hatchery 2 'spawning-pool 1 'extractor 1)
                      #:open-slots (hasheq 'worker 16 'larva 3))))
  (check-true (ledger-reservation?
               (ledger-reserve! ldg-sup (ledger-request 'overlord 'supply 'T1-core 'train 100 0 0 'larva 18.0 1 #f 'proactive-supply))))
  (check-false (ledger-can-commit-without-delay?
                ldg-sup
                (ledger-request 'zergling 'counter-comp 'T0-survival 'train 50 0 1 'larva 17.0 1 #f 'emergency-ling))
               "W72-P0-2: T0-survival supply-consuming unit leaving <= 4 free supply must preserve Overlord mineral escrow"))



;; Low-worker defenses can lose the mineral line while a staffed gas
;; building keeps mining gas that already covers the next production window.
(define (defensive-flow race #:gas [gas 268] #:minerals [mins 85]
                        #:crisis? [crisis? #t] #:workers [w 15] #:state [key #f]
                        #:reserve? [reserve? #f] #:paid? [paid? #f] #:tech? [tech? #f])
  (define-values (rdy mix)
    (case race
      [(Zerg) (values (hasheq 'hatchery 1 'extractor 1 'spawning-pool 1)
                      (hasheq 'zergling 1.0))]
      [(Terran) (values (hasheq 'command-center 1 'refinery 1 'barracks 1)
                        (hasheq 'marine 1.0))]
      [(Protoss) (values (hasheq 'nexus 1 'assimilator 1 'gateway 1 'cybernetics-core 1)
                         (hasheq 'stalker 1.0))]))
  (define input
    (mk-ledger-input #:frame 4480 #:race race #:enemy-race 'Zerg
                     #:minerals mins #:gas gas #:mineral-harvesters (- w 3) #:gas-harvesters 3
                     #:units (hasheq (case race [(Zerg) 'drone] [(Protoss) 'probe] [else 'scv]) w)
                     #:ready-bldgs rdy #:total-bldgs (if tech? (hash-set* rdy 'stargate 1 'robotics-facility 1) rdy)
                     #:in-progress-etas (if tech? (hasheq 'stargate 10.0 'robotics-facility 12.0) (hasheq))
                     #:open-slots (hasheq 'worker 1 'gateway 1)))
  (define ledger (make-resource-ledger input))
  (set-ledger-crisis-preempt?! ledger crisis?)
  (when reserve?
    (check-not-false
     (ledger-reserve! ledger (ledger-request 'stargate 'bo 'T1-core 'build
                                             150 150 0 'worker 0.0 1 #f 'test))))
  (when paid?
    (check-not-false
     (ledger-try-commit! ledger (ledger-request 'stalker 'counter-comp 'T0-survival 'train
                                                125 50 2 'gateway 30.0 1 #f 'test))))
  (flow-stoichiometry-report-target-gas-workers
   (compute-flow-stoichiometry ledger input #:comp-mix mix #:hysteresis-key key
                               #:posture 'defend-rush #:bo-saturate-geysers? #t)))

(for ([race '(Zerg Terran Protoss)])
  (test-case (format "~a returns gas workers to an understrength home defense" race)
    (define st (gensym))
    (check-equal? (defensive-flow race #:state st #:crisis? #f) 3)
    (check-equal? (defensive-flow race #:state st) 1)
    (check-equal? (defensive-flow race #:state st #:gas 90) 3)
    (check-equal? (defensive-flow race #:minerals 450) 3)
    (check-equal? (defensive-flow race #:workers 22) 3)))

(test-case "Gas already spent, reserved or needed for finishing tech cannot fund defense twice"
  (check-equal? (defensive-flow 'Protoss #:minerals 155 #:gas 215 #:paid? #t) 3)
  (check-equal? (defensive-flow 'Protoss #:gas 210 #:reserve? #t) 3)
  (check-equal? (defensive-flow 'Protoss #:gas 205 #:tech? #t) 3))

;; Approaching Lings trigger the engine's own crisis signal. The first
;; three workers have gas orders. Check actions as well as the target.
(define (defense-orders r g n)
  (define rt (make-live-bot-runtime #:race r))
  (define-values (worker th site prod)
    (case r [(Zerg) (values 'drone 'hatchery 'extractor 'spawning-pool)]
          [(Terran) (values 'scv 'command-center 'refinery 'barracks)]
          [else (values 'probe 'nexus 'assimilator 'gateway)]))
  (define (u id type x y [hp 45])
    (hash 'id id 'type type 'x x 'y y 'hp hp 'max-hp hp 'build-progress 1.0))
  (define obs
    (hash 'race r 'enemy-race 'Zerg 'enable-opponent-world-model #t
          'base-x 40.0 'base-y 40.0 'enemy-x 140.0 'enemy-y 140.0
          'natural-x 55.0 'natural-y 50.0 'minerals 85 'gas g
          'supply-used 15 'supply-cap 30 'gas-harvesters 3 'mineral-harvesters 12
          'ally-buildings (list (hash-set* (u 1 th 40.0 40.0 1500) 'assigned-harvesters 12 'ideal-harvesters 16)
                                (hash-set* (u 2 site 39.0 46.0 500) 'assigned-harvesters 3 'ideal-harvesters 3 'vespene-contents 1600)
                                (u 3 prod 41.0 34.0 900))
          'ally-units (for/list ([i (in-range 15)])
                 (hash-set* (u (+ 10 i) worker (if (< i 3) 39.0 36.0) (if (< i 3) 44.0 40.0))
                        'order-ability-id 3666 'order-target-id (if (< i 3) 2 (+ 500 (modulo i 8)))))
          'mineral-patches (for/list ([i (in-range 8)])
                             (hash-set (u (+ 500 i) 'mineral-field 34.0 (+ i 36.0)) 'mineral-contents 1500))
          'enemy-buildings (list (u 301 'hatchery 140.0 140.0 1500))
          'enemy-units (for/list ([i (in-range n)]) (u (+ 400 i) 'zergling 60.0 (+ 37.0 (* 0.5 i))))))
  (define step (step-live-bot-runtime! rt (hash-set obs 'frame 4480)))
  (for/list ([a (in-list (hash-ref step 'actions))]
             #:when (and (eq? (car a) 'harvest-mineral) (<= 10 (cadr a) 12)))
    (cadr a)))

(for ([race '(Zerg Terran Protoss)])
  (test-case (format "~a sends two gas miners to minerals only under funded pressure" race)
    (check-equal? (length (remove-duplicates (defense-orders race 268 12))) 2)
    (check-equal? (defense-orders race 90 12) '())
    (check-equal? (defense-orders race 268 0) '())))
