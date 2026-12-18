#lang racket/base

;; =============================================================================
;; Stage 5 Infrastructure Scaler Unit Test Suite (`tests/infra-scaler-test.rkt`)
;;
;; Directly exercises `run-infra-scaler!` and `detect-early-tvp-3gate-chargelot-rush?`
;; for Wave 63 Lane 2 (`W63-P0-2`) invariants:
;;   1. Protoss 3-4 base defend-rush WarpGate scaling & protoss-tech-heavy? floor + amortization
;;   2. Early PvT anti-Tank FleetBeacon direct commit/reserve & bloat-pruner exemption
;;   3. Widened < 5:45 TvP 3-Gate Chargelot detector, greedy 3rd CC deferral, & Bunker/Rax floor
;; =============================================================================

(require rackunit
         racket/list
         "../lib/sc2-game-constants.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/opponent-world-model.rkt"
         "../lib/neural/goal-cortex.rkt"
         "../lib/macro/macro-types.rkt"
         "../lib/macro/tech-dag.rkt"
         "../lib/macro/resource-ledger.rkt"
         "../lib/macro/worker-and-expand-governor.rkt"
         "../lib/macro/infra-scaler.rkt"
         (only-in "../lib/macro/engine.rkt" make-macro-engine-state))

(define *is-test-passed* 0)
(define *is-test-failed* 0)
(define *orig-check-around* (current-check-around))
(current-check-around
 (lambda (chk)
   (with-handlers ([exn:test:check?
                    (lambda (e)
                      (set! *is-test-failed* (add1 *is-test-failed*))
                      (*orig-check-around* (lambda () (raise e))))]
                   [exn:fail?
                    (lambda (e)
                      (set! *is-test-failed* (add1 *is-test-failed*))
                      (raise e))])
     (chk)
     (set! *is-test-passed* (add1 *is-test-passed*)))))

(define (mk-owm
         #:frame [frame 9000]
         #:enemy-race [enemy-race 'Terran]
         #:confirmed-bases [confirmed-bases 3]
         #:confirmed-geysers [confirmed-geysers 4]
         #:believed-army-sup [believed-army-sup 40]
         #:believed-army-val [believed-army-val 2600]
         #:imminent-sup [imminent-sup 12]
         #:prod-cnt [prod-cnt 5]
         #:known-units [known-units (hasheq)]
         #:known-bldgs [known-bldgs (hasheq)])
  (opponent-world-summary
   frame enemy-race confirmed-bases confirmed-geysers confirmed-bases 50
   0 #f #f #f #f
   3000 1200 1400 700 200 0 0
   believed-army-sup believed-army-val 0 0
   believed-army-sup believed-army-val imminent-sup prod-cnt
   #f #f #f #f #f 0 0
   known-units known-bldgs))

(define (mk-input
         #:frame [frame 9000]
         #:race [race 'Protoss]
         #:enemy-race [enemy-race 'Terran]
         #:minerals [minerals 1000]
         #:gas [gas 200]
         #:supply-used [supply-used 110]
         #:supply-cap [supply-cap 160]
         #:larva-count [larva-count 0]
         #:mineral-harvesters [mineral-harvesters 48]
         #:gas-harvesters [gas-harvesters 18]
         #:ready-bldgs [ready-bldgs (hasheq)]
         #:total-bldgs [total-bldgs #f]
         #:units [units (hasheq)]
         #:researched-upgrades [researched-upgrades '()]
         #:pending-upgrades [pending-upgrades '()]
         #:open-slots [open-slots (hasheq)]
         #:owm [owm #f]
         #:perception [perception #f])
  (macro-step-input
   frame race enemy-race minerals gas supply-used supply-cap larva-count
   0 mineral-harvesters gas-harvesters ready-bldgs
   (or total-bldgs ready-bldgs) units #f researched-upgrades
   pending-upgrades open-slots (hasheq) (hasheq) #f perception owm #f
   (hasheq 'main (cons 32.0 32.0) 'natural (cons 52.0 32.0)
           'wall (cons 44.0 34.0) 'third (cons 72.0 32.0) 'fourth (cons 96.0 32.0))))

(define (mk-we-plan #:posture [posture 'macro]
                    #:worker-target [worker-target 66]
                    #:target-bases [target-bases 4]
                    #:ally-sup [ally-sup 40.0]
                    #:s-safe [s-safe 30.0]
                    #:goals [goals (hasheq 'infra 0.85)])
  (worker-expand-plan posture worker-target target-bases s-safe ally-sup 0.0 #t 0.0 goals))

(define (ledger-has-commit? ledger sym)
  (not (not (findf (lambda (r) (eq? (ledger-request-id r) sym))
                   (ledger-committed-requests ledger)))))

(define (ledger-has-resv? ledger sym)
  (not (not (findf (lambda (rv) (eq? (ledger-request-id (ledger-reservation-req rv)) sym))
                   (resource-ledger-reservations ledger)))))

;; -----------------------------------------------------------------------------
;; 1. Protoss 3-4 Base defend-rush & protoss-tech-heavy? Gateway Scaling
;; -----------------------------------------------------------------------------
(let ()
  (define (run-gw-check #:posture posture #:r-bases r-bases #:workers workers
                        #:gw-cnt gw-cnt #:minerals min-amt #:supply sup
                        #:enemy-race [enemy-race 'Zerg]
                        #:comp-mix [comp-mix (hasheq 'stalker 0.35 'immortal 0.35 'tempest 0.20 'zealot 0.10)]
                        #:fleet-beacon [fb 1])
    (define mh (max 16 (- workers (* 3 (min 6 (* 2 r-bases))))))
    (define gh (max 0 (- workers mh)))
    (define bldgs (hasheq 'nexus r-bases 'pylon 14 'gateway gw-cnt
                          'cybernetics-core 1 'robotics-facility 1 'stargate 1
                          'fleet-beacon fb 'twilight-council 1 'forge 2 'assimilator 6))
    (define inp (mk-input #:frame 12500 #:race 'Protoss #:enemy-race enemy-race
                          #:minerals min-amt #:gas 200 #:supply-used sup #:supply-cap 200
                          #:mineral-harvesters mh #:gas-harvesters gh
                          #:ready-bldgs bldgs
                          #:units (hasheq 'probe workers 'stalker 10 'immortal 3 'zealot 6)
                          #:researched-upgrades '(warp-gate-research blink charge)
                          #:open-slots (hasheq 'warp-gate 0 'robotics-facility 0 'stargate 0 'worker workers)
                          #:owm (mk-owm #:frame 12500 #:enemy-race enemy-race #:confirmed-bases r-bases)))
    (define ledger (make-resource-ledger inp))
    (run-infra-scaler! ledger inp #f (mk-we-plan #:posture posture #:target-bases r-bases) comp-mix)
    ledger)

  ;; 3b 50w defend-rush at 6 Gateways scales toward 7
  (define l-3b-dr (run-gw-check #:posture 'defend-rush #:r-bases 3 #:workers 50 #:gw-cnt 6 #:minerals 700 #:supply 98))
  (check-true (ledger-has-commit? l-3b-dr 'gateway)
              "is-gw1: 3-base 50-Probe Protoss defend-rush scales past 6 Gateways toward 7")

  ;; 4b 70w defend-rush at 8 Gateways scales toward 9 (also works in PvP!)
  (define l-4b-dr (run-gw-check #:posture 'defend-rush #:r-bases 4 #:workers 70 #:gw-cnt 8 #:minerals 1050 #:supply 128 #:enemy-race 'Protoss))
  (check-true (ledger-has-commit? l-4b-dr 'gateway)
              "is-gw2: 4-base 70-Probe Protoss defend-rush (PvP) scales past 8 Gateways toward 9")

  ;; 4b protoss-tech-heavy? (sg-share=0.20 < 0.40) at 8 Gateways with 1,050M banked & supply 130 < 188 amortizes 9th Gateway
  (define l-4b-th-amort (run-gw-check #:posture 'macro #:r-bases 4 #:workers 68 #:gw-cnt 8 #:minerals 1050 #:supply 130))
  (check-true (ledger-has-commit? l-4b-th-amort 'gateway)
              "is-gw3: 4-base protoss-tech-heavy? (sg-share < 0.40) with 1,050M banked amortizes 9th Gateway")

  ;; 4b protoss-tech-heavy? near maxout (supply 194 >= 188) with 10 Gateways does NOT amortize extra Gateways
  (define l-4b-maxout (run-gw-check #:posture 'macro #:r-bases 4 #:workers 68 #:gw-cnt 10 #:minerals 1400 #:supply 194))
  (check-false (ledger-has-commit? l-4b-maxout 'gateway)
               "is-gw4: Negative control - near-maxout (supply 194 >= 188) halts Gateway bank amortization"))

;; -----------------------------------------------------------------------------
;; 2. Faster PvT Anti-Tank FleetBeacon Direct Commit/Reserve & Bloat Exemption
;; -----------------------------------------------------------------------------
(let ()
  (define inp-pvt-fb
    (mk-input #:frame 9600 #:race 'Protoss #:enemy-race 'Terran
              #:minerals 420 #:gas 260 #:supply-used 94 #:supply-cap 130
              #:mineral-harvesters 36 #:gas-harvesters 12
              #:ready-bldgs (hasheq 'nexus 3 'pylon 12 'gateway 5
                                    'cybernetics-core 1 'robotics-facility 1 'stargate 1 'assimilator 4)
              #:units (hasheq 'probe 48 'stalker 8 'zealot 6 'immortal 2)
              #:researched-upgrades '(warp-gate-research)
              #:open-slots (hasheq 'warp-gate 0 'robotics-facility 0 'stargate 0 'worker 48)
              #:owm (mk-owm #:frame 9600 #:enemy-race 'Terran #:confirmed-bases 3
                            #:believed-army-sup 54 #:believed-army-val 4400
                            #:known-units (hasheq 'siege-tank-sieged 6 'marine 18)
                            #:known-bldgs (hasheq 'orbital-command 3 'barracks 4 'factory 2))))
  (define l-fb (make-resource-ledger inp-pvt-fb))
  (run-infra-scaler! l-fb inp-pvt-fb #f (mk-we-plan #:posture 'macro #:target-bases 3 #:ally-sup 26.0)
                     (hasheq 'stalker 0.35 'immortal 0.25 'tempest 0.25 'zealot 0.15))
  (check-true (or (ledger-has-commit? l-fb 'fleet-beacon)
                  (ledger-has-resv? l-fb 'fleet-beacon))
              "is-fb1: PvT at 7:08 (9600f) with 1 ready Stargate vs 6 Siege Tanks commits/reserves FleetBeacon even with < 6 Gates"))

;; -----------------------------------------------------------------------------
;; 3. Early TvP 3-Gate Chargelot Detector & Greedy 3rd CC Pruner + Bunker Floor
;; -----------------------------------------------------------------------------
(let ()
  (define inp-tvp-cc
    (mk-input #:frame 6384 #:race 'Terran #:enemy-race 'Protoss
              #:minerals 500 #:gas 120 #:supply-used 52 #:supply-cap 78
              #:mineral-harvesters 28 #:gas-harvesters 6
              #:ready-bldgs (hasheq 'orbital-command 2 'supply-depot 7 'barracks 2 'barracks-techlab 1
                                    'barracks-reactor 1 'factory 1 'factory-techlab 1 'refinery 2)
              #:units (hasheq 'scv 34 'marine 6 'marauder 2)
              #:open-slots (hasheq 'barracks-techlab 0 'barracks-reactor 0 'factory-techlab 0 'worker 34)
              #:owm (mk-owm #:frame 6384 #:enemy-race 'Protoss #:confirmed-bases 3
                            #:known-units (hasheq 'zealot 2 'stalker 2)
                            #:known-bldgs (hasheq 'nexus 3 'gateway 3 'twilight-council 1))))
  (check-true (detect-early-tvp-3gate-chargelot-rush? inp-tvp-cc)
              "is-tvp1: Canonical detector triggers on fast-3rd (conf-b=3) 3-Gate + Twilight at 4:45")
  (define l-cc (make-resource-ledger inp-tvp-cc))
  ;; Simulate Stage 3 plan-worker-and-expand! committing a greedy 3rd CC before infra-scaler runs
  (ledger-try-commit! l-cc (ledger-request 'command-center 'expand 'T1-core 'expand 400 0 0 'worker 0.0 1 #f 'test-3rd-cc))
  (run-infra-scaler! l-cc inp-tvp-cc #f (mk-we-plan #:posture 'macro #:target-bases 3 #:ally-sup 10.0)
                     (hasheq 'marine 0.35 'marauder 0.35 'widow-mine 0.30))
  (check-false (or (ledger-has-commit? l-cc 'command-center)
                   (ledger-has-resv? l-cc 'command-center))
               "is-tvp2: infra-scaler prunes greedy 3rd CC when Terran lacks 3 Rax + 1 Fac + 1 Bunker")
  (check-true (and (ledger-has-commit? l-cc 'barracks)
                   (ledger-has-commit? l-cc 'bunker))
              "is-tvp3: Refunded 400M immediately commits 3rd Barracks and front Bunker")

  ;; Once defensive floor (3 Rax + 1 Fac + 1 Bunker) IS met, 3rd CC is NOT pruned!
  (define inp-tvp-safe
    (struct-copy macro-step-input inp-tvp-cc
                 [ready-bldg-counts (hasheq 'orbital-command 2 'supply-depot 7 'barracks 3 'barracks-techlab 2
                                            'barracks-reactor 1 'factory 1 'factory-techlab 1 'bunker 1 'refinery 2)]
                 [total-bldg-counts (hasheq 'orbital-command 2 'supply-depot 7 'barracks 3 'barracks-techlab 2
                                            'barracks-reactor 1 'factory 1 'factory-techlab 1 'bunker 1 'refinery 2)]))
  (define l-cc-safe (make-resource-ledger inp-tvp-safe))
  (ledger-try-commit! l-cc-safe (ledger-request 'command-center 'expand 'T1-core 'expand 400 0 0 'worker 0.0 1 #f 'test-3rd-cc))
  (run-infra-scaler! l-cc-safe inp-tvp-safe #f (mk-we-plan #:posture 'macro #:target-bases 3 #:ally-sup 14.0)
                     (hasheq 'marine 0.35 'marauder 0.35 'widow-mine 0.30))
  (check-true (ledger-has-commit? l-cc-safe 'command-center)
              "is-tvp4: Negative control - 3rd CC is preserved once 3 Rax + 1 Fac + 1 Bunker floor is met"))

;; -----------------------------------------------------------------------------
;; 4. Wave 64 Lane 3 (W64-P0-3): Terran Rax 3-5 Unblock, GhostAcademy >= 2 TechLab,
;;    >= 2000M Burst Production, Protoss <= 2 Early Tech Throttle, & ZvZ/ZvP Tech
;; -----------------------------------------------------------------------------
(let ()
  ;; 4a. Terran Rax 3..5 unblock on >= 2 bases with >= 36 SCVs and >= 400M banked
  ;;     (even with modest Bio share or while defend-rush clears)
  (define inp-t-rax35
    (mk-input #:frame 8400 #:race 'Terran #:enemy-race 'Protoss
              #:minerals 480 #:gas 140 #:supply-used 74 #:supply-cap 102
              #:mineral-harvesters 28 #:gas-harvesters 10
              #:ready-bldgs (hasheq 'orbital-command 2 'supply-depot 10 'barracks 2
                                    'barracks-techlab 1 'barracks-reactor 1
                                    'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1
                                    'refinery 3)
              #:units (hasheq 'scv 38 'marine 12 'marauder 4 'siege-tank 2 'medivac 2)
              #:open-slots (hasheq 'barracks-techlab 0 'barracks-reactor 0 'factory-techlab 0 'worker 28)
              #:owm (mk-owm #:frame 8400 #:enemy-race 'Protoss #:confirmed-bases 3)))
  (define l-rax35 (make-resource-ledger inp-t-rax35))
  (run-infra-scaler! l-rax35 inp-t-rax35 #f (mk-we-plan #:posture 'macro #:target-bases 3 #:ally-sup 28.0)
                     (hasheq 'marine 0.20 'marauder 0.15 'siege-tank 0.35 'medivac 0.15 'viking-fighter 0.15))
  (check-true (ledger-has-commit? l-rax35 'barracks)
              "w64-is1: Terran on 2b with 38 SCVs & 480M immediately unblocks 3rd..5th Barracks")

  ;; Also unblocks 5th Barracks when stalled at 4 Barracks on 2b/38w with >= 400M under defend-rush
  (define inp-t-rax4
    (struct-copy macro-step-input inp-t-rax35
                 [ready-bldg-counts (hasheq 'orbital-command 2 'supply-depot 10 'barracks 4
                                            'barracks-techlab 2 'barracks-reactor 2
                                            'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1
                                            'refinery 3)]
                 [total-bldg-counts (hasheq 'orbital-command 2 'supply-depot 10 'barracks 4
                                            'barracks-techlab 2 'barracks-reactor 2
                                            'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1
                                            'refinery 3)]))
  (define l-rax4 (make-resource-ledger inp-t-rax4))
  (run-infra-scaler! l-rax4 inp-t-rax4 #f (mk-we-plan #:posture 'defend-rush #:target-bases 2 #:ally-sup 26.0)
                     (hasheq 'marine 0.35 'marauder 0.25 'siege-tank 0.25 'medivac 0.15))
  (check-true (ledger-has-commit? l-rax4 'barracks)
              "w64-is2: Terran stalled at 4 Barracks with 38 SCVs & 480M unblocks 5th Barracks")

  ;; 4b. Guarantee >= 2 BarracksTechLab once GhostAcademy is started/completed
  (define inp-t-ga
    (mk-input #:frame 13440 #:race 'Terran #:enemy-race 'Protoss
              #:minerals 350 #:gas 150 #:supply-used 98 #:supply-cap 130
              #:mineral-harvesters 40 #:gas-harvesters 12
              #:ready-bldgs (hasheq 'orbital-command 3 'supply-depot 12 'barracks 3
                                    'barracks-techlab 1 'barracks-reactor 1
                                    'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1
                                    'refinery 4)
              #:total-bldgs (hasheq 'orbital-command 3 'supply-depot 12 'barracks 3
                                    'barracks-techlab 1 'barracks-reactor 1 'ghost-academy 1
                                    'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1
                                    'refinery 4)
              #:units (hasheq 'scv 52 'marine 20 'marauder 4 'siege-tank 2 'medivac 3)
              #:open-slots (hasheq 'barracks-bare 1 'barracks-techlab 0 'barracks-reactor 0 'worker 40)
              #:owm (mk-owm #:frame 13440 #:enemy-race 'Protoss #:confirmed-bases 3)))
  (define l-ga (make-resource-ledger inp-t-ga))
  (define addons-ga (plan-terran-addons! l-ga inp-t-ga (hasheq 'marine 0.55 'marauder 0.10 'ghost 0.05 'medivac 0.15 'siege-tank 0.15) #t))
  (check-true (>= (hash-ref addons-ga 'barracks-techlab 0) 2)
              "w64-is3: GhostAcademy guarantees target >= 2 BarracksTechLab even on Marine-heavy 3-Rax Bio")
  (check-true (ledger-has-commit? l-ga 'barracks-techlab)
              "w64-is4: GhostAcademy immediately commits 2nd BarracksTechLab on bare Barracks")

  ;; 4c. High-mineral-bank burst production scaling (>= 2,000M banked & supply < 192)
  ;;     Even with low mineral-harvesters (mined-out bases) & 6 Barracks / 2 Starports, bursts both!
  (define inp-t-burst
    (mk-input #:frame 36000 #:race 'Terran #:enemy-race 'Protoss
              #:minerals 4500 #:gas 800 #:supply-used 164 #:supply-cap 200
              #:mineral-harvesters 20 #:gas-harvesters 12
              #:ready-bldgs (hasheq 'orbital-command 2 'planetary-fortress 2 'supply-depot 20
                                    'barracks 6 'barracks-techlab 3 'barracks-reactor 3
                                    'factory 2 'factory-techlab 2 'starport 2 'starport-reactor 2
                                    'ghost-academy 1 'engineering-bay 2 'armory 2 'refinery 6)
              #:units (hasheq 'scv 32 'marine 20 'marauder 10 'ghost 4 'siege-tank 6 'viking-fighter 8 'liberator 6 'medivac 4)
              #:open-slots (hasheq 'barracks 0 'barracks-techlab 0 'barracks-reactor 0 'starport 0 'worker 20)
              #:owm (mk-owm #:frame 36000 #:enemy-race 'Protoss #:confirmed-bases 5)))
  (define l-burst (make-resource-ledger inp-t-burst))
  (run-infra-scaler! l-burst inp-t-burst #f (mk-we-plan #:posture 'macro #:target-bases 4 #:ally-sup 128.0)
                     (hasheq 'marine 0.25 'marauder 0.20 'ghost 0.15 'siege-tank 0.15 'liberator 0.15 'medivac 0.10))
  (check-true (ledger-has-commit? l-burst 'barracks)
              "w64-is5: >= 2000M bank at supply 164 (< 192) bursts additional Barracks despite mined-out SCV count")
  (check-true (ledger-has-commit? l-burst 'starport)
              "w64-is6: >= 2000M / 800G bank at supply 164 (< 192) bursts additional Starport past 2-Starport cap")

  ;; 4d. Protoss early tech-building throttle (<= 2 non-GW tech before 6:30 when army < 24.0)
  (define inp-p-early
    (mk-input #:frame 6720 #:race 'Protoss #:enemy-race 'Zerg
              #:minerals 450 #:gas 350 #:supply-used 58 #:supply-cap 78
              #:mineral-harvesters 32 #:gas-harvesters 12
              #:ready-bldgs (hasheq 'nexus 2 'pylon 7 'gateway 4 'cybernetics-core 1
                                    'stargate 1 'robotics-facility 1 'assimilator 4)
              #:units (hasheq 'probe 44 'oracle 3 'adept 2)
              #:open-slots (hasheq 'gateway 4 'stargate 1 'robotics-facility 1 'worker 32)
              #:owm (mk-owm #:frame 6720 #:enemy-race 'Zerg #:confirmed-bases 3
                            #:known-units (hasheq 'roach 10 'zergling 14)
                            #:known-bldgs (hasheq 'hatchery 3 'spawning-pool 1 'roach-warren 1))))
  (define l-p-early (make-resource-ledger inp-p-early))
  ;; Simulate Stage 4 committing a 3rd & 4th tech building (twilight-council + templar-archive)
  (ledger-try-commit! l-p-early (ledger-request 'twilight-council 'counter-comp 'T1-core 'build 150 100 0 'worker 0.0 1 #f 'test-tc))
  (ledger-reserve! l-p-early (ledger-request 'templar-archive 'counter-comp 'T1-core 'build 150 200 0 'worker 0.0 1 #f 'test-ta))
  (run-infra-scaler! l-p-early inp-p-early #f (mk-we-plan #:posture 'macro #:target-bases 3 #:ally-sup 13.0)
                     (hasheq 'stalker 0.35 'zealot 0.25 'immortal 0.25 'oracle 0.15))
  (check-false (or (ledger-has-commit? l-p-early 'twilight-council)
                   (ledger-has-resv? l-p-early 'twilight-council)
                   (ledger-has-commit? l-p-early 'templar-archive)
                   (ledger-has-resv? l-p-early 'templar-archive)
                   (ledger-has-commit? l-p-early 'robotics-facility))
               "w64-is7: Protoss < 6:30 with < 24 combat supply & SG+Robo already active prunes 3rd+ tech buildings (TC/TA/2nd Robo)")

  ;; Emergency exception: confirmed Cloaked threat (Dark Templar) with TC+TA allows SINGLE detector Robo!
  (define inp-p-cloak
    (mk-input #:frame 6720 #:race 'Protoss #:enemy-race 'Protoss
              #:minerals 450 #:gas 350 #:supply-used 58 #:supply-cap 78
              #:mineral-harvesters 32 #:gas-harvesters 12
              #:ready-bldgs (hasheq 'nexus 2 'pylon 7 'gateway 4 'cybernetics-core 1
                                    'twilight-council 1 'templar-archive 1 'assimilator 4)
              #:units (hasheq 'probe 44 'stalker 6)
              #:open-slots (hasheq 'gateway 4 'worker 32)
              #:owm (mk-owm #:frame 6720 #:enemy-race 'Protoss #:confirmed-bases 2
                            #:known-units (hasheq 'dark-templar 2 'stalker 4)
                            #:known-bldgs (hasheq 'nexus 2 'dark-shrine 1))))
  (define l-p-cloak (make-resource-ledger inp-p-cloak))
  (ledger-try-commit! l-p-cloak (ledger-request 'robotics-facility 'counter-comp 'T1-core 'build 150 100 0 'worker 0.0 1 #f 'test-det-robo))
  (run-infra-scaler! l-p-cloak inp-p-cloak #f (mk-we-plan #:posture 'macro #:target-bases 2 #:ally-sup 12.0)
                     (hasheq 'stalker 0.60 'zealot 0.40))
  (check-true (ledger-has-commit? l-p-cloak 'robotics-facility)
              "w64-is8: Confirmed Cloaked threat allows single emergency detector Robotics Facility even < 6:30 with < 24 army supply")

  ;; Negative control: once live Protoss combat supply >= 24.0, 3rd tech structure is preserved!
  (define l-p-army24 (make-resource-ledger inp-p-early))
  (ledger-try-commit! l-p-army24 (ledger-request 'twilight-council 'counter-comp 'T1-core 'build 150 100 0 'worker 0.0 1 #f 'test-tc-ok))
  (run-infra-scaler! l-p-army24 inp-p-early #f (mk-we-plan #:posture 'macro #:target-bases 3 #:ally-sup 26.0)
                     (hasheq 'stalker 0.45 'zealot 0.30 'immortal 0.25))
  (check-true (ledger-has-commit? l-p-army24 'twilight-council)
              "w64-is9: Negative control - Protoss with >= 24.0 combat supply preserves 3rd tech structure before 6:30")

  ;; 4e. ZvZ early Roach Warren & Lair acceleration at >= 200G banked gas (even after Baneling Nest!)
  (define inp-zvz-rw
    (mk-input #:frame 5488 #:race 'Zerg #:enemy-race 'Zerg
              #:minerals 280 #:gas 260 #:supply-used 38 #:supply-cap 52
              #:mineral-harvesters 18 #:gas-harvesters 6
              #:ready-bldgs (hasheq 'hatchery 2 'spawning-pool 1 'extractor 2 'baneling-nest 1)
              #:units (hasheq 'drone 24 'zergling 14 'baneling 2 'queen 2)
              #:open-slots (hasheq 'worker 18 'larva 3 'townhall-any 2)
              #:owm (mk-owm #:frame 5488 #:enemy-race 'Zerg #:confirmed-bases 2
                            #:known-units (hasheq 'roach 6 'zergling 10)
                            #:known-bldgs (hasheq 'hatchery 2 'spawning-pool 1 'roach-warren 1))))
  (define l-zvz-rw (make-resource-ledger inp-zvz-rw))
  (run-infra-scaler! l-zvz-rw inp-zvz-rw #f (mk-we-plan #:posture 'macro #:target-bases 2 #:ally-sup 12.0)
                     (hasheq 'zergling 0.40 'baneling 0.30 'roach 0.30))
  (check-true (or (ledger-has-commit? l-zvz-rw 'roach-warren)
                  (ledger-has-resv? l-zvz-rw 'roach-warren))
              "w64-is10: ZvZ at 4:05 with >= 200G banked accelerates Roach Warren immediately even with Baneling Nest")

  ;; Once Roach Warren exists and >= 200G banked, accelerates Lair <= 5:00!
  (define inp-zvz-lair
    (struct-copy macro-step-input inp-zvz-rw
                 [frame 6272]
                 [ready-bldg-counts (hasheq 'hatchery 2 'spawning-pool 1 'extractor 2 'baneling-nest 1 'roach-warren 1)]
                 [total-bldg-counts (hasheq 'hatchery 2 'spawning-pool 1 'extractor 2 'baneling-nest 1 'roach-warren 1)]))
  (define l-zvz-lair (make-resource-ledger inp-zvz-lair))
  (run-infra-scaler! l-zvz-lair inp-zvz-lair #f (mk-we-plan #:posture 'macro #:target-bases 2 #:ally-sup 18.0)
                     (hasheq 'roach 0.60 'ravager 0.25 'zergling 0.15))
  (check-true (or (ledger-has-commit? l-zvz-lair 'lair)
                  (ledger-has-resv? l-zvz-lair 'lair))
              "w64-is11: ZvZ with Roach Warren & >= 200G banked accelerates Lair <= 5:00")

  ;; 4f. ZvP 2-base Zerg with 3 extra tech structures prunes 4th tech structure before 3rd Hatchery!
  (define inp-zvp-cap
    (mk-input #:frame 7056 #:race 'Zerg #:enemy-race 'Protoss
              #:minerals 350 #:gas 250 #:supply-used 52 #:supply-cap 66
              #:mineral-harvesters 24 #:gas-harvesters 9
              #:ready-bldgs (hasheq 'hatchery 1 'lair 1 'spawning-pool 1 'extractor 3
                                    'roach-warren 1 'baneling-nest 1)
              #:units (hasheq 'drone 33 'roach 7 'ravager 2 'queen 2)
              #:open-slots (hasheq 'worker 24 'larva 4 'townhall-any 2)
              #:owm (mk-owm #:frame 7056 #:enemy-race 'Protoss #:confirmed-bases 2
                            #:known-units (hasheq 'stalker 8 'immortal 1)
                            #:known-bldgs (hasheq 'nexus 2 'gateway 4 'robotics-facility 1))))
  (define l-zvp-cap (make-resource-ledger inp-zvp-cap))
  (ledger-try-commit! l-zvp-cap (ledger-request 'hydralisk-den 'counter-comp 'T1-core 'build 100 100 0 'worker 0.0 1 #f 'test-hd))
  (ledger-reserve! l-zvp-cap (ledger-request 'spire 'counter-comp 'T1-core 'build 200 200 0 'worker 0.0 1 #f 'test-spire))
  (run-infra-scaler! l-zvp-cap inp-zvp-cap #f (mk-we-plan #:posture 'macro #:target-bases 3 #:ally-sup 20.0)
                     (hasheq 'roach 0.45 'ravager 0.30 'hydralisk 0.25))
  (check-false (or (ledger-has-commit? l-zvp-cap 'hydralisk-den)
                   (ledger-has-resv? l-zvp-cap 'hydralisk-den)
                   (ledger-has-commit? l-zvp-cap 'spire)
                   (ledger-has-resv? l-zvp-cap 'spire))
               "w64-is12: 2-base Zerg with 3 extra tech structures (RW+BN+Lair) prunes 4th+ tech (HD/Spire) before 3rd Hatchery"))

;; -----------------------------------------------------------------------------
;; 5. Wave 65 Lane W65-P0-2: 3-Rax Mass Reaper Hard-Counter & Per-Base Midgame
;;    Anti-Drop / Anti-Banshee Static Defense Scaling (+ Negative Controls!)
;; -----------------------------------------------------------------------------
(let ()
  ;; 5a. Terran 3-Rax Mass Reaper: plan-terran-addons! targets FactoryReactor (NOT FactoryTechLab)
  ;;     and run-infra-scaler! prunes Starport / Viking / Medivac / friendly Reaper / non-Cyclone FactoryTechLab
  ;;     until >= 6 Marines + >= 4 Hellions (or >= 1 Cyclone) stand!
  (define owm-3rax-is
    (mk-owm #:frame 4100 #:enemy-race 'Terran #:confirmed-bases 1
            #:believed-army-sup 6 #:believed-army-val 500
            #:known-units (hasheq 'reaper 3)
            #:known-bldgs (hasheq 'barracks 3)))
  (define inp-t-3rax
    (mk-input #:frame 4100 #:race 'Terran #:enemy-race 'Terran
              #:minerals 400 #:gas 150 #:supply-used 28 #:supply-cap 47
              #:mineral-harvesters 18 #:gas-harvesters 4
              #:ready-bldgs (hasheq 'orbital-command 1 'supply-depot 3 'refinery 2 'barracks 1 'factory 1)
              #:units (hasheq 'scv 20 'marine 3 'hellion 1)
              #:open-slots (hasheq 'worker 18 'factory-bare 1 'barracks-naked 1)
              #:owm owm-3rax-is))
  (define l-t-3rax (make-resource-ledger inp-t-3rax))
  (ledger-try-commit! l-t-3rax (ledger-request 'starport 'counter-comp 'T1-core 'build 150 100 0 'worker 0.0 1 #f 'test-sp-greed))
  (ledger-try-commit! l-t-3rax (ledger-request 'reaper 'counter-comp 'T0-survival 'train 50 50 1 'barracks-naked 32.0 1 #f 'test-rpr-feed))
  (ledger-reserve! l-t-3rax (ledger-request 'factory-techlab 'counter-comp 'T1-core 'addon 50 25 0 'factory-bare 18.0 1 #f 'test-ftl-greed))
  (define addons-t-3rax
    (run-infra-scaler! l-t-3rax inp-t-3rax #f (mk-we-plan #:posture 'defend-rush #:target-bases 1 #:ally-sup 5.0)
                       (hasheq 'marine 0.45 'hellion 0.30 'siege-tank 0.15 'medivac 0.10)))
  (check-equal? (hash-ref addons-t-3rax 'factory-techlab 0) 0
                "w65-is1: Terran 3-Rax Reaper sets factory-techlab target=0 before 6 Marines + 4 Hellions")
  (check-equal? (hash-ref addons-t-3rax 'factory-reactor 0) 1
                "w65-is2: Terran 3-Rax Reaper accelerates factory-reactor target=1 for double Hellion lockdown")
  (check-false (or (ledger-has-commit? l-t-3rax 'starport)
                   (ledger-has-resv? l-t-3rax 'starport)
                   (ledger-has-commit? l-t-3rax 'reaper)
                   (ledger-has-commit? l-t-3rax 'factory-techlab)
                   (ledger-has-resv? l-t-3rax 'factory-techlab))
               "w65-is3: run-infra-scaler! prunes Starport, friendly Reaper, and non-Cyclone FactoryTechLab under 3-Rax Reaper")
  (check-true (and (ledger-has-commit? l-t-3rax 'bunker)
                   (ledger-has-commit? l-t-3rax 'barracks)
                   (ledger-has-commit? l-t-3rax 'factory-reactor))
              "w65-is4: Terran 3-Rax Reaper commits Main Bunker, 2nd Barracks, and Factory Reactor")

  ;; Positive control: once >= 1 Cyclone stands, Starport and FactoryTechLab are preserved!
  (define inp-t-cyc
    (struct-copy macro-step-input inp-t-3rax
                 [unit-counts (hasheq 'scv 20 'marine 3 'hellion 1 'cyclone 1)]
                 [ready-bldg-counts (hasheq 'orbital-command 1 'supply-depot 4 'refinery 2 'barracks 2 'factory 1 'bunker 1)]
                 [total-bldg-counts (hasheq 'orbital-command 1 'supply-depot 4 'refinery 2 'barracks 2 'factory 1 'bunker 1)]))
  (define l-t-cyc (make-resource-ledger inp-t-cyc))
  (ledger-try-commit! l-t-cyc (ledger-request 'starport 'counter-comp 'T1-core 'build 150 100 0 'worker 0.0 1 #f 'test-sp-ok))
  (run-infra-scaler! l-t-cyc inp-t-cyc #f (mk-we-plan #:posture 'defend-rush #:target-bases 2 #:ally-sup 8.0)
                     (hasheq 'marine 0.45 'cyclone 0.30 'medivac 0.25))
  (check-true (ledger-has-commit? l-t-cyc 'starport)
              "w65-is5: Positive control - Terran with >= 1 standing Cyclone preserves Starport")

  ;; 5b. Protoss >= 3 early Reapers (< 5:00): schedules Main Shield Battery and prunes greedy Stargate/Nexus
  (define inp-p-3rax
    (mk-input #:frame 4200 #:race 'Protoss #:enemy-race 'Terran
              #:minerals 450 #:gas 180 #:supply-used 28 #:supply-cap 39
              #:mineral-harvesters 18 #:gas-harvesters 4
              #:ready-bldgs (hasheq 'nexus 1 'pylon 3 'assimilator 2 'gateway 1 'cybernetics-core 1)
              #:units (hasheq 'probe 22 'stalker 2)
              #:open-slots (hasheq 'worker 18 'gateway 1)
              #:owm owm-3rax-is))
  (define l-p-3rax (make-resource-ledger inp-p-3rax))
  (ledger-try-commit! l-p-3rax (ledger-request 'stargate 'counter-comp 'T1-core 'build 150 150 0 'worker 0.0 1 #f 'test-sg-greed))
  (ledger-try-commit! l-p-3rax (ledger-request 'nexus 'worker-expand 'T1-core 'expand 400 0 0 'worker 0.0 1 #f 'test-nx-greed))
  (run-infra-scaler! l-p-3rax inp-p-3rax #f (mk-we-plan #:posture 'defend-rush #:target-bases 1 #:ally-sup 4.0)
                     (hasheq 'stalker 0.70 'adept 0.30))
  (check-true (ledger-has-commit? l-p-3rax 'shield-battery)
              "w65-is6: Protoss schedules Main mineral-line Shield Battery under >= 3 early Reapers")
  (check-false (or (ledger-has-commit? l-p-3rax 'stargate)
                   (ledger-has-commit? l-p-3rax 'nexus))
               "w65-is7: Protoss prunes greedy Stargate and Nexus expand until >= 6 Stalkers/Adepts stand")

  ;; 5c. Midgame 3rd/4th Base Per-Base Anti-Drop & Anti-Banshee Static Defense Scaling (T / Z / P)
  ;;     + Strict Negative Control (0 premature Turrets/Spores when opponent has 0 drop/air/cloak threat!)
  (define (mk-u id sym x y) (hasheq 'id id 'type sym 'x x 'y y 'z 12.0 'hp 500.0 'max-hp 500.0 'build-progress 1.0))
  (define fp-t-4b
    (build-frame-perception
     13000 (list (mk-u 65201 'scv 32.0 32.0))
     (list (mk-u 65210 'orbital-command 32.0 32.0) (mk-u 65211 'orbital-command 52.0 32.0)
           (mk-u 65212 'orbital-command 72.0 32.0) (mk-u 65213 'planetary-fortress 96.0 32.0)
           (mk-u 65214 'missile-turret 33.0 34.0) (mk-u 65215 'missile-turret 53.0 34.0)
           (mk-u 65216 'engineering-bay 30.0 36.0))
     '() '() #:race 'Terran #:minerals 650 #:vespene 180 #:supply-used 130 #:supply-cap 170))
  (define owm-t-harass
    (mk-owm #:frame 13000 #:enemy-race 'Terran #:confirmed-bases 4
            #:believed-army-sup 60 #:believed-army-val 4200
            #:known-units (hasheq 'marine 20 'siege-tank 4 'medivac 4 'banshee 2 'widow-mine 4)
            #:known-bldgs (hasheq 'orbital-command 4 'starport 2 'starport-techlab 1)))
  (define inp-t-4b-harass
    (mk-input #:frame 13000 #:race 'Terran #:enemy-race 'Terran
              #:minerals 650 #:gas 180 #:supply-used 130 #:supply-cap 170
              #:mineral-harvesters 54 #:gas-harvesters 12
              #:ready-bldgs (hasheq 'orbital-command 3 'planetary-fortress 1 'supply-depot 18 'refinery 6
                                    'barracks 8 'barracks-reactor 5 'barracks-techlab 3
                                    'factory 3 'factory-techlab 3 'starport 2 'starport-reactor 2
                                    'engineering-bay 2 'armory 2 'missile-turret 2)
              #:units (hasheq 'scv 66 'marine 24 'marauder 8 'siege-tank 6 'medivac 6)
              #:open-slots (hasheq 'worker 54 'barracks 0 'factory-techlab 0 'starport 0)
              #:owm owm-t-harass #:perception fp-t-4b))
  (define l-t-4b (make-resource-ledger inp-t-4b-harass))
  (run-infra-scaler! l-t-4b inp-t-4b-harass #f (mk-we-plan #:posture 'macro #:target-bases 4 #:ally-sup 64.0)
                     (hasheq 'marine 0.40 'marauder 0.20 'siege-tank 0.25 'medivac 0.15))
  (define t-turret-reqs
    (filter (lambda (r) (eq? (ledger-request-id r) 'missile-turret)) (ledger-committed-requests l-t-4b)))
  (check-true (and (>= (length t-turret-reqs) 1)
                   (ormap (lambda (r)
                            (define h (ledger-request-hint-xy r))
                            (and (pair? h) (>= (car h) 70.0))) ; 3rd (72,32) or 4th (96,32) base!
                          t-turret-reqs))
              "w65-is8: 4-base Terran with 2 Main/Nat Turrets scales Missile Turrets to uncovered 3rd/4th bases vs Medivac/Banshee/Mine harass")

  ;; Negative control: 4-base Terran vs pure ground Bio-Tank (0 Medivacs, 0 Banshees, 0 Mines, 0 Cloak) builds 0 Turrets!
  (define owm-t-clean
    (mk-owm #:frame 13000 #:enemy-race 'Terran #:confirmed-bases 4
            #:believed-army-sup 60 #:believed-army-val 4200
            #:known-units (hasheq 'marine 24 'marauder 10 'siege-tank 6)
            #:known-bldgs (hasheq 'orbital-command 4 'barracks 6 'factory 2)))
  (define l-t-clean (make-resource-ledger (struct-copy macro-step-input inp-t-4b-harass [owm owm-t-clean])))
  (run-infra-scaler! l-t-clean (struct-copy macro-step-input inp-t-4b-harass [owm owm-t-clean]) #f
                     (mk-we-plan #:posture 'macro #:target-bases 4 #:ally-sup 64.0)
                     (hasheq 'marine 0.40 'marauder 0.20 'siege-tank 0.25 'medivac 0.15))
  (check-false (ledger-has-commit? l-t-clean 'missile-turret)
               "w65-is9: Negative control - 4-base Terran builds 0 premature Turrets when opponent has 0 drop/air/cloak threat")

  ;; Zerg 4-base (post-6:00) vs 4 Widow Mines + 2 Banshees scales Spores to uncovered 3rd/4th bases (<= 1/base),
  ;; and builds 0 Spores on pure ground negative control!
  (define fp-z-4b
    (build-frame-perception
     12000 (list (mk-u 65301 'drone 32.0 32.0))
     (list (mk-u 65310 'lair 32.0 32.0) (mk-u 65311 'hatchery 52.0 32.0)
           (mk-u 65312 'hatchery 72.0 32.0) (mk-u 65313 'hatchery 96.0 32.0)
           (mk-u 65314 'spore-crawler 33.0 34.0) (mk-u 65315 'spore-crawler 53.0 34.0)
           (mk-u 65316 'spawning-pool 30.0 36.0))
     '() '() #:race 'Zerg #:minerals 520 #:vespene 180 #:supply-used 130 #:supply-cap 170))
  (define inp-z-4b-harass
    (mk-input #:frame 12000 #:race 'Zerg #:enemy-race 'Terran
              #:minerals 520 #:gas 180 #:supply-used 130 #:supply-cap 170
              #:mineral-harvesters 54 #:gas-harvesters 12
              #:ready-bldgs (hasheq 'lair 1 'hatchery 3 'spawning-pool 1 'roach-warren 1
                                    'hydralisk-den 1 'evolution-chamber 2 'extractor 6 'spore-crawler 2)
              #:units (hasheq 'drone 66 'queen 5 'roach 12 'ravager 4 'hydralisk 10)
              #:open-slots (hasheq 'worker 54 'larva 2)
              #:owm owm-t-harass #:perception fp-z-4b))
  (define l-z-4b (make-resource-ledger inp-z-4b-harass))
  (run-infra-scaler! l-z-4b inp-z-4b-harass #f (mk-we-plan #:posture 'macro #:target-bases 4 #:ally-sup 60.0)
                     (hasheq 'roach 0.40 'ravager 0.25 'hydralisk 0.35))
  (define z-spore-reqs
    (filter (lambda (r) (eq? (ledger-request-id r) 'spore-crawler)) (ledger-committed-requests l-z-4b)))
  (check-true (and (>= (length z-spore-reqs) 1)
                   (<= (+ 2 (length z-spore-reqs)) 4) ; W61 post-6m <= 1 Spore per active base
                   (ormap (lambda (r)
                            (define h (ledger-request-hint-xy r))
                            (and (pair? h) (>= (car h) 70.0)))
                          z-spore-reqs))
              "w65-is10: 4-base Zerg scales Spore Crawlers to uncovered 3rd/4th bases (<= 1/base) vs Mine/Banshee harass")
  (define l-z-clean (make-resource-ledger (struct-copy macro-step-input inp-z-4b-harass [owm owm-t-clean])))
  (run-infra-scaler! l-z-clean (struct-copy macro-step-input inp-z-4b-harass [owm owm-t-clean]) #f
                     (mk-we-plan #:posture 'macro #:target-bases 4 #:ally-sup 60.0)
                     (hasheq 'roach 0.40 'ravager 0.25 'hydralisk 0.35))
  (check-false (ledger-has-commit? l-z-clean 'spore-crawler)
               "w65-is11: Negative control - 4-base Zerg builds 0 premature Spores when opponent has 0 drop/air/cloak threat")

  ;; Protoss 3-base vs 4 Widow Mines + 4 Medivacs scales Photon Cannon + Shield Battery to uncovered 3rd base,
  ;; and builds 0 Cannons on pure ground negative control!
  (define fp-p-3b
    (build-frame-perception
     12000 (list (mk-u 65401 'probe 32.0 32.0))
     (list (mk-u 65410 'nexus 32.0 32.0) (mk-u 65411 'nexus 52.0 32.0) (mk-u 65412 'nexus 72.0 32.0)
           (mk-u 65413 'pylon 33.0 33.0) (mk-u 65414 'pylon 53.0 33.0) (mk-u 65415 'pylon 73.0 33.0)
           (mk-u 65416 'photon-cannon 33.0 34.0) (mk-u 65417 'photon-cannon 53.0 34.0)
           (mk-u 65418 'shield-battery 34.0 34.0) (mk-u 65419 'shield-battery 54.0 34.0)
           (mk-u 65420 'forge 30.0 35.0) (mk-u 65421 'cybernetics-core 31.0 36.0))
     '() '() #:race 'Protoss #:minerals 620 #:vespene 180 #:supply-used 118 #:supply-cap 160))
  (define inp-p-3b-harass
    (mk-input #:frame 12000 #:race 'Protoss #:enemy-race 'Terran
              #:minerals 620 #:gas 180 #:supply-used 118 #:supply-cap 160
              #:mineral-harvesters 44 #:gas-harvesters 12
              #:ready-bldgs (hasheq 'nexus 3 'pylon 12 'gateway 8 'warp-gate 8
                                    'cybernetics-core 1 'forge 2 'twilight-council 1
                                    'robotics-facility 2 'robotics-bay 1 'assimilator 6
                                    'photon-cannon 2 'shield-battery 2)
              #:units (hasheq 'probe 56 'zealot 10 'stalker 8 'immortal 4 'colossus 2)
              #:open-slots (hasheq 'worker 44 'warp-gate 0 'robotics-facility 0 'stargate 0)
              #:owm owm-t-harass #:perception fp-p-3b))
  (define l-p-3b (make-resource-ledger inp-p-3b-harass))
  (run-infra-scaler! l-p-3b inp-p-3b-harass #f (mk-we-plan #:posture 'macro #:target-bases 3 #:ally-sup 58.0)
                     (hasheq 'zealot 0.30 'stalker 0.25 'immortal 0.25 'colossus 0.20))
  (check-true (and (ledger-has-commit? l-p-3b 'photon-cannon)
                   (ledger-has-commit? l-p-3b 'shield-battery))
              "w65-is12: 3-base Protoss scales Photon Cannon + Shield Battery to uncovered 3rd base vs Mine/Medivac/Banshee harass")
  (define l-p-clean (make-resource-ledger (struct-copy macro-step-input inp-p-3b-harass [owm owm-t-clean])))
  (run-infra-scaler! l-p-clean (struct-copy macro-step-input inp-p-3b-harass [owm owm-t-clean]) #f
                     (mk-we-plan #:posture 'macro #:target-bases 3 #:ally-sup 58.0)
                     (hasheq 'zealot 0.30 'stalker 0.25 'immortal 0.25 'colossus 0.20))
  (check-false (or (ledger-has-commit? l-p-clean 'photon-cannon)
                   (ledger-has-commit? l-p-clean 'shield-battery))
               "w65-is13: Negative control - 3-base Protoss builds 0 premature Cannons/Batteries when opponent has 0 drop/air/cloak threat"))

;; -----------------------------------------------------------------------------
;; 6. Wave 66 Lane W66-P1-4: TvT 4-Base Dual-Starport Scaling (1 Reactor + 1 TechLab)
;;    & defend-rush >= 1.30x Enemy Army Expansion Escrow Suppression (#5187394 / #5190069)
;; -----------------------------------------------------------------------------
(let ()
  ;; 6a. TvT on >= 4 bases with healthy gas income scales cleanly from 1 -> 2 Starports
  ;;     even without enemy Viking air-war, and configures 1 StarportReactor + 1 StarportTechLab!
  (define owm-tvt-4b-gnd
    (mk-owm #:frame 14500 #:enemy-race 'Terran #:confirmed-bases 4
            #:believed-army-sup 68 #:believed-army-val 5200
            #:known-units (hasheq 'marine 28 'marauder 10 'siege-tank-sieged 6 'medivac 4)
            #:known-bldgs (hasheq 'orbital-command 4 'barracks 6 'factory 2 'starport 1)))
  (define inp-tvt-4b-1sp
    (mk-input #:frame 14500 #:race 'Terran #:enemy-race 'Terran
              #:minerals 520 #:gas 260 #:supply-used 132 #:supply-cap 170
              #:mineral-harvesters 48 #:gas-harvesters 18
              #:ready-bldgs (hasheq 'orbital-command 3 'planetary-fortress 1 'supply-depot 18 'refinery 6
                                    'barracks 8 'barracks-reactor 5 'barracks-techlab 3
                                    'factory 2 'factory-techlab 2 'starport 1 'starport-reactor 1
                                    'engineering-bay 2 'armory 2)
              #:units (hasheq 'scv 66 'marine 26 'marauder 10 'siege-tank 6 'medivac 4 'raven 2)
              #:open-slots (hasheq 'worker 48 'barracks 0 'factory-techlab 0 'starport 0)
              #:owm owm-tvt-4b-gnd))
  (define l-tvt-1sp (make-resource-ledger inp-tvt-4b-1sp))
  (run-infra-scaler! l-tvt-1sp inp-tvt-4b-1sp #f (mk-we-plan #:posture 'macro #:target-bases 4 #:ally-sup 66.0)
                     (hasheq 'marine 0.35 'marauder 0.20 'siege-tank 0.30 'medivac 0.15))
  (check-true (or (ledger-has-commit? l-tvt-1sp 'starport)
                  (ledger-has-resv? l-tvt-1sp 'starport))
              "w66-is1: 4-base TvT with healthy gas scales cleanly from 1 to >= 2 Starports (#5187394)")

  (define inp-tvt-4b-2sp
    (struct-copy macro-step-input inp-tvt-4b-1sp
                 [ready-bldg-counts (hasheq 'orbital-command 3 'planetary-fortress 1 'supply-depot 18 'refinery 6
                                            'barracks 8 'barracks-reactor 5 'barracks-techlab 3
                                            'factory 2 'factory-techlab 2 'starport 2 'starport-reactor 1
                                            'engineering-bay 2 'armory 2)]
                 [total-bldg-counts (hasheq 'orbital-command 3 'planetary-fortress 1 'supply-depot 18 'refinery 6
                                            'barracks 8 'barracks-reactor 5 'barracks-techlab 3
                                            'factory 2 'factory-techlab 2 'starport 2 'starport-reactor 1
                                            'engineering-bay 2 'armory 2)]
                 [open-slots (hasheq 'worker 48 'starport-bare 1 'barracks 0 'factory-techlab 0)]))
  (define l-tvt-2sp (make-resource-ledger inp-tvt-4b-2sp))
  (define addons-tvt-2sp
    (plan-terran-addons! l-tvt-2sp inp-tvt-4b-2sp
                         (hasheq 'marine 0.35 'marauder 0.20 'siege-tank 0.30 'medivac 0.15) #t))
  (check-true (and (= (hash-ref addons-tvt-2sp 'starport-reactor 0) 1)
                   (= (hash-ref addons-tvt-2sp 'starport-techlab 0) 1)
                   (ledger-has-commit? l-tvt-2sp 'starport-techlab))
              (format "w66-is2: 4-base TvT with 2 ready Starports configures 1 Reactor + 1 TechLab (addons=~a)"
                      addons-tvt-2sp))

  ;; 6b. defend-rush >= 1.30x enemy army suppresses command-center / nexus / hatchery expansion escrow (#5190069)!
  (define (mk-fp-u id sym x y) (hasheq 'id id 'type sym 'x x 'y y 'z 12.0 'hp 200.0 'max-hp 200.0 'build-progress 1.0))
  (define fp-t-defend-outnum
    (build-frame-perception
     12000
     (list (mk-fp-u 66101 'marine 48.0 32.0) (mk-fp-u 66102 'marauder 49.0 32.0))
     (list (mk-fp-u 66110 'orbital-command 32.0 32.0) (mk-fp-u 66111 'orbital-command 52.0 32.0))
     (list (mk-fp-u 66201 'colossus 70.0 32.0) (mk-fp-u 66202 'colossus 71.0 33.0)
           (mk-fp-u 66203 'tempest 72.0 34.0) (mk-fp-u 66204 'tempest 73.0 34.0)
           (mk-fp-u 66205 'high-templar 71.0 35.0) (mk-fp-u 66206 'high-templar 72.0 35.0))
     '() #:race 'Terran #:minerals 280 #:vespene 140 #:supply-used 68 #:supply-cap 94))
  (define owm-t-defend-outnum
    (mk-owm #:frame 12000 #:enemy-race 'Protoss #:confirmed-bases 4
            #:believed-army-sup 64 #:believed-army-val 5200
            #:imminent-sup 48
            #:known-units (hasheq 'tempest 6 'colossus 3 'high-templar 6)
            #:known-bldgs (hasheq 'nexus 4 'stargate 2 'robotics-facility 1)))
  (define inp-t-defend-outnum
    (mk-input #:frame 12000 #:race 'Terran #:enemy-race 'Protoss
              #:minerals 280 #:gas 140 #:supply-used 68 #:supply-cap 94
              #:mineral-harvesters 28 #:gas-harvesters 10
              #:ready-bldgs (hasheq 'orbital-command 2 'supply-depot 10 'refinery 3
                                    'barracks 4 'barracks-reactor 2 'barracks-techlab 2
                                    'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1)
              #:units (hasheq 'scv 38 'marine 14 'marauder 6 'medivac 2) ; 30 army sup (~1850 val) vs 64 sup / 5200 val (> 2.1x!)
              #:open-slots (hasheq 'worker 28 'townhall-any 2 'barracks-reactor 2 'starport-reactor 1)
              #:owm owm-t-defend-outnum #:perception fp-t-defend-outnum))
  (define l-t-dr (make-resource-ledger inp-t-defend-outnum))
  ;; Even if Stage-2 BO pre-placed a command-center reservation, Stage 3 suppresses & evicts it!
  (ledger-reserve! l-t-dr (ledger-request 'command-center 'bo 'T1-core 'expand 400 0 0 'worker 0.0 1 #f 'bo-3rd-cc))
  (define plan-t-dr (plan-worker-and-expand! (make-macro-engine-state) l-t-dr inp-t-defend-outnum #f))
  (check-true (and (eq? (worker-expand-plan-posture plan-t-dr) 'defend-rush)
                   (not (ledger-has-resv? l-t-dr 'command-center)))
              (format "w66-is3: Terran defend-rush with >= 1.30x enemy army suppresses all command-center escrow (post=~a, resv=~a)"
                      (worker-expand-plan-posture plan-t-dr) (resource-ledger-reservations l-t-dr)))

  ;; Also verify Protoss nexus escrow suppression under defend-rush >= 1.30x enemy army!
  (define fp-p-defend-outnum
    (build-frame-perception
     12000
     (list (mk-fp-u 66301 'stalker 48.0 32.0))
     (list (mk-fp-u 66310 'nexus 32.0 32.0) (mk-fp-u 66311 'nexus 52.0 32.0))
     (list (mk-fp-u 66401 'roach 70.0 32.0) (mk-fp-u 66402 'roach 71.0 33.0)
           (mk-fp-u 66403 'hydralisk 72.0 34.0) (mk-fp-u 66404 'hydralisk 73.0 34.0))
     '() #:race 'Protoss #:minerals 280 #:vespene 140 #:supply-used 68 #:supply-cap 94))
  (define inp-p-defend-outnum
    (mk-input #:frame 12000 #:race 'Protoss #:enemy-race 'Zerg
              #:minerals 280 #:gas 140 #:supply-used 68 #:supply-cap 94
              #:mineral-harvesters 28 #:gas-harvesters 10
              #:ready-bldgs (hasheq 'nexus 2 'pylon 10 'assimilator 3 'gateway 5 'warp-gate 5
                                    'cybernetics-core 1 'robotics-facility 1)
              #:units (hasheq 'probe 38 'stalker 8 'immortal 2) ; 24 army sup vs 64 sup (> 2.6x!)
              #:open-slots (hasheq 'worker 28 'warp-gate 3 'robotics-facility 1)
              #:owm (mk-owm #:frame 12000 #:enemy-race 'Zerg #:confirmed-bases 4
                            #:believed-army-sup 64 #:believed-army-val 4800 #:imminent-sup 48
                            #:known-units (hasheq 'roach 16 'hydralisk 16))
              #:perception fp-p-defend-outnum))
  (define l-p-dr (make-resource-ledger inp-p-defend-outnum))
  (ledger-reserve! l-p-dr (ledger-request 'nexus 'bo 'T1-core 'expand 400 0 0 'worker 0.0 1 #f 'bo-3rd-nx))
  (define plan-p-dr (plan-worker-and-expand! (make-macro-engine-state) l-p-dr inp-p-defend-outnum #f))
  (check-true (and (eq? (worker-expand-plan-posture plan-p-dr) 'defend-rush)
                   (not (ledger-has-resv? l-p-dr 'nexus)))
              (format "w66-is4: Protoss defend-rush with >= 1.30x enemy army suppresses all nexus escrow (post=~a, resv=~a)"
                      (worker-expand-plan-posture plan-p-dr) (resource-ledger-reservations l-p-dr)))

  ;; Also verify Zerg hatchery escrow suppression under defend-rush >= 1.30x enemy army!
  (define fp-z-defend-outnum
    (build-frame-perception
     12000
     (list (mk-fp-u 66501 'roach 48.0 32.0))
     (list (mk-fp-u 66510 'lair 32.0 32.0) (mk-fp-u 66511 'hatchery 52.0 32.0))
     (list (mk-fp-u 66601 'marine 70.0 32.0) (mk-fp-u 66602 'marauder 71.0 33.0)
           (mk-fp-u 66603 'siege-tank-sieged 72.0 34.0) (mk-fp-u 66604 'medivac 73.0 34.0))
     '() #:race 'Zerg #:minerals 220 #:vespene 120 #:supply-used 68 #:supply-cap 94))
  (define inp-z-defend-outnum
    (mk-input #:frame 12000 #:race 'Zerg #:enemy-race 'Terran
              #:minerals 220 #:gas 120 #:supply-used 68 #:supply-cap 94
              #:mineral-harvesters 28 #:gas-harvesters 10
              #:ready-bldgs (hasheq 'lair 1 'hatchery 1 'extractor 3 'spawning-pool 1 'roach-warren 1)
              #:units (hasheq 'drone 38 'queen 4 'roach 8 'zergling 12) ; 22 army sup vs 64 sup (> 2.9x!)
              #:open-slots (hasheq 'larva 6 'worker 28)
              #:owm (mk-owm #:frame 12000 #:enemy-race 'Terran #:confirmed-bases 4
                            #:believed-army-sup 64 #:believed-army-val 4800 #:imminent-sup 48
                            #:known-units (hasheq 'marine 24 'marauder 10 'siege-tank-sieged 4 'medivac 4))
              #:perception fp-z-defend-outnum))
  (define l-z-dr (make-resource-ledger inp-z-defend-outnum))
  (ledger-reserve! l-z-dr (ledger-request 'hatchery 'bo 'T1-core 'expand 300 0 0 'worker 0.0 1 #f 'bo-3rd-hatch))
  (define plan-z-dr (plan-worker-and-expand! (make-macro-engine-state) l-z-dr inp-z-defend-outnum #f))
  (check-true (and (eq? (worker-expand-plan-posture plan-z-dr) 'defend-rush)
                   (not (ledger-has-resv? l-z-dr 'hatchery)))
              (format "w66-is5: Zerg defend-rush with >= 1.30x enemy army suppresses all hatchery escrow (post=~a, resv=~a)"
                      (worker-expand-plan-posture plan-z-dr) (resource-ledger-reservations l-z-dr))))

;; -----------------------------------------------------------------------------
;; 7. Wave 67 Lane W67-P0-2: PvT Bio Robotics-Bay Promotion & Midgame Bloat Exemption
;;    (#5189377) + Marine-Dominant Anti-Tank Stargate Cap (#5187404)
;; -----------------------------------------------------------------------------
(let ()
  ;; 7a. 3b Protoss with templar-archive + 10 HT/Archons + 5 Gateways (< 6, midgame window)
  ;;     vs 30 Marines + 20 Marauders + 6 Medivacs promotes robotics-bay at T1-core and never prunes it!
  (define owm-w67-is-bio
    (mk-owm #:frame 11200 #:enemy-race 'Terran #:confirmed-bases 3
            #:believed-army-sup 82 #:believed-army-val 5200
            #:known-units (hasheq 'marine 30 'marauder 20 'medivac 6)
            #:known-bldgs (hasheq 'orbital-command 3 'barracks 6 'starport 1)))
  (define inp-w67-is-bio
    (mk-input #:frame 11200 #:race 'Protoss #:enemy-race 'Terran
              #:minerals 420 #:gas 260 #:supply-used 118 #:supply-cap 156
              #:mineral-harvesters 40 #:gas-harvesters 14
              #:ready-bldgs (hasheq 'nexus 3 'pylon 12 'gateway 5 'warp-gate 5
                                    'cybernetics-core 1 'twilight-council 1 'templar-archive 1
                                    'robotics-facility 1 'forge 2 'assimilator 6)
              #:units (hasheq 'probe 54 'zealot 8 'stalker 6 'high-templar 4 'archon 6)
              #:open-slots (hasheq 'worker 54 'warp-gate 0 'robotics-facility 0)
              #:owm owm-w67-is-bio))
  (define l-w67-bio (make-resource-ledger inp-w67-is-bio))
  (run-infra-scaler! l-w67-bio inp-w67-is-bio #f (mk-we-plan #:posture 'macro #:target-bases 3 #:ally-sup 60.0)
                     (hasheq 'zealot 0.25 'archon 0.25 'high-templar 0.20 'colossus 0.20 'stalker 0.10))
  (check-true (or (ledger-has-commit? l-w67-bio 'robotics-bay)
                  (ledger-has-resv? l-w67-bio 'robotics-bay))
              "w67-is1: 3b PvT with existing templar-archive + 10 HT/Archons promotes robotics-bay at T1-core unpruned (#5189377)")

  ;; 7b. 5b Protoss vs 40 Marines + 15 Marauders + 10 Tanks keeps 1 Stargate (does not force 2nd Stargate);
  ;;     negative control vs pure Mech (12 Tanks + 4 Thors + 0 Marines) STILL scales 2nd Stargate!
  (define inp-w67-is-bt
    (mk-input #:frame 18000 #:race 'Protoss #:enemy-race 'Terran
              #:minerals 520 #:gas 320 #:supply-used 150 #:supply-cap 190
              #:mineral-harvesters 48 #:gas-harvesters 18
              #:ready-bldgs (hasheq 'nexus 5 'pylon 20 'gateway 10 'warp-gate 10
                                    'cybernetics-core 1 'twilight-council 1 'templar-archive 1
                                    'robotics-facility 2 'robotics-bay 1
                                    'stargate 1 'fleet-beacon 1 'forge 2 'assimilator 8)
              #:units (hasheq 'probe 66 'zealot 12 'immortal 3 'colossus 2 'high-templar 4 'tempest 2)
              #:open-slots (hasheq 'worker 66 'warp-gate 0 'robotics-facility 0 'stargate 0)
              #:owm (mk-owm #:frame 18000 #:enemy-race 'Terran #:confirmed-bases 5
                            #:believed-army-sup 112 #:believed-army-val 7800
                            #:known-units (hasheq 'marine 40 'marauder 15 'siege-tank-sieged 8 'siege-tank 2 'medivac 6)
                            #:known-bldgs (hasheq 'orbital-command 5 'barracks 8 'factory 3 'starport 2))))
  (define l-w67-bt (make-resource-ledger inp-w67-is-bt))
  (run-infra-scaler! l-w67-bt inp-w67-is-bt #f (mk-we-plan #:posture 'macro #:target-bases 5 #:ally-sup 84.0)
                     (hasheq 'colossus 0.25 'disruptor 0.20 'high-templar 0.20 'zealot 0.25 'tempest 0.10))
  (check-false (or (ledger-has-commit? l-w67-bt 'stargate)
                   (ledger-has-resv? l-w67-bt 'stargate))
               "w67-is2: 5b PvT vs 40 Marines + 10 Tanks with 1 Stargate does not force dual-Stargate Tempest scaling (#5187404)")

  (define inp-w67-is-mech
    (struct-copy macro-step-input inp-w67-is-bt
                 [owm (mk-owm #:frame 18000 #:enemy-race 'Terran #:confirmed-bases 5
                              #:believed-army-sup 60 #:believed-army-val 5300
                              #:known-units (hasheq 'siege-tank-sieged 10 'siege-tank 2 'thor 4)
                              #:known-bldgs (hasheq 'orbital-command 5 'factory 5 'armory 2))]))
  (define l-w67-mech (make-resource-ledger inp-w67-is-mech))
  (run-infra-scaler! l-w67-mech inp-w67-is-mech #f (mk-we-plan #:posture 'macro #:target-bases 5 #:ally-sup 84.0)
                     (hasheq 'tempest 0.28 'immortal 0.22 'disruptor 0.20 'zealot 0.20 'high-templar 0.10))
  (check-true (or (ledger-has-commit? l-w67-mech 'stargate)
                  (ledger-has-resv? l-w67-mech 'stargate))
              "w67-is3: Negative control - 5b PvT vs pure Mech (12 Tanks + 4 Thors + 0 Marines) still scales 2nd Stargate"))

;; -----------------------------------------------------------------------------
;; 7. Wave 68 Lane W68-P1-4: 6:00..9:30 (> 450M, < 185 sup) Max-Out Production
;;    Tightening across Barracks, Factory, Gateway, and Zerg Macro-Hatchery
;; -----------------------------------------------------------------------------
(let ()
  ;; 7a. Pure gate & negative controls (<= 450M, >= 185 supply, low worker saturation)
  (check-true (and (maxout-midgame-prod-accel-active? 450.0 520.0 112 48 3 'macro-expand)
                   (>= (compute-maxout-prod-accel-steps 450.0 520.0 112 48 3 'macro-expand) 1)
                   (>= (compute-maxout-prod-accel-steps 450.0 780.0 112 48 3 'macro-expand) 2)
                   (not (maxout-midgame-prod-accel-active? 450.0 420.0 112 48 3 'macro-expand))
                   (not (maxout-midgame-prod-accel-active? 450.0 620.0 186 58 3 'macro-expand))
                   (not (maxout-midgame-prod-accel-active? 450.0 620.0 80 24 3 'macro-expand))
                   (not (maxout-midgame-prod-accel-active? 300.0 620.0 80 48 3 'macro-expand)))
              "w68-is1: 6:00..9:30 max-out accel fires strictly on >450M, <185 sup, balanced workers, and 6:00..9:30 window")

  ;; 7b. Terran 7:30 (10080f) on 3 bases, 520M/240G, 48 SCVs, supply 112, 4 Rax + 1 Fac -> accelerates Barracks & 2nd Factory!
  (define inp-w68-t
    (mk-input #:frame 10080 #:race 'Terran #:enemy-race 'Protoss
              #:minerals 520 #:gas 240 #:supply-used 112 #:supply-cap 154
              #:mineral-harvesters 36 #:gas-harvesters 12
              #:ready-bldgs (hasheq 'orbital-command 3 'supply-depot 12 'refinery 4
                                    'barracks 4 'barracks-reactor 2 'barracks-techlab 2
                                    'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1
                                    'engineering-bay 2 'armory 1)
              #:units (hasheq 'scv 48 'marine 22 'marauder 8 'siege-tank 4 'medivac 2)
              #:open-slots (hasheq 'worker 48 'barracks-reactor 0 'barracks-techlab 0 'factory-techlab 0 'starport-reactor 0)
              #:researched-upgrades '(stimpack combat-shield terran-infantry-weapons-1)
              #:owm (mk-owm #:frame 10080 #:enemy-race 'Protoss #:confirmed-bases 3
                            #:believed-army-sup 60 #:believed-army-val 4600
                            #:known-units (hasheq 'stalker 14 'zealot 10 'immortal 3))))
  (define l-w68-t (make-resource-ledger inp-w68-t))
  (run-infra-scaler! l-w68-t inp-w68-t #f (mk-we-plan #:posture 'macro-expand #:target-bases 3 #:ally-sup 64.0)
                     (hasheq 'marine 0.35 'marauder 0.25 'siege-tank 0.25 'medivac 0.15))
  (check-true (and (ledger-has-commit? l-w68-t 'barracks)
                   (ledger-has-commit? l-w68-t 'factory))
              (format "w68-is2: Terran 7:30 >450M (<185 sup) accelerates both Barracks & 2nd Factory (ords=~a)"
                      (map ledger-request-id (ledger-committed-requests l-w68-t))))

  ;; 7c. Protoss 8:00 (10752f) on 3 bases, 540M/160G, 52 Probes, supply 118, 5 Gateways -> accelerates Gateway!
  (define inp-w68-p
    (mk-input #:frame 10752 #:race 'Protoss #:enemy-race 'Zerg
              #:minerals 540 #:gas 160 #:supply-used 118 #:supply-cap 162
              #:mineral-harvesters 38 #:gas-harvesters 14
              #:ready-bldgs (hasheq 'nexus 3 'pylon 14 'assimilator 5 'warp-gate 5
                                    'cybernetics-core 1 'robotics-facility 1 'robotics-bay 1
                                    'twilight-council 1 'forge 2)
              #:units (hasheq 'probe 52 'zealot 12 'stalker 10 'immortal 3 'colossus 1 'observer 1)
              #:open-slots (hasheq 'worker 52 'warp-gate 0 'robotics-facility 0)
              #:researched-upgrades '(warp-gate-research charge blink protoss-ground-weapons-1)
              #:owm (mk-owm #:frame 10752 #:enemy-race 'Zerg #:confirmed-bases 4
                            #:believed-army-sup 68 #:believed-army-val 5100
                            #:known-units (hasheq 'roach 16 'hydralisk 14))))
  (define l-w68-p (make-resource-ledger inp-w68-p))
  (run-infra-scaler! l-w68-p inp-w68-p #f (mk-we-plan #:posture 'macro-expand #:target-bases 3 #:ally-sup 66.0)
                     (hasheq 'zealot 0.30 'stalker 0.25 'immortal 0.25 'colossus 0.20))
  (check-true (ledger-has-commit? l-w68-p 'gateway)
              (format "w68-is3: Protoss 8:00 >450M (<185 sup) accelerates Gateway production (ords=~a)"
                      (map ledger-request-id (ledger-committed-requests l-w68-p))))

  ;; 7d. Zerg 7:30 (10080f) on 3 Hatcheries, 520M/160G, 52 Drones, supply 116, 5 open Larvae -> commits Macro-Hatchery!
  (define inp-w68-z
    (mk-input #:frame 10080 #:race 'Zerg #:enemy-race 'Terran
              #:minerals 520 #:gas 160 #:supply-used 116 #:supply-cap 154 #:larva-count 5
              #:mineral-harvesters 40 #:gas-harvesters 12
              #:ready-bldgs (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'extractor 4
                                    'roach-warren 1 'hydralisk-den 1 'evolution-chamber 2)
              #:units (hasheq 'drone 52 'queen 4 'zergling 20 'roach 12 'hydralisk 10 'overlord 16)
              #:open-slots (hasheq 'worker 52 'larva 5 'townhall-any 3)
              #:researched-upgrades '(metabolic-boost grooved-spines muscular-augments zerg-missile-weapons-1)
              #:owm (mk-owm #:frame 10080 #:enemy-race 'Terran #:confirmed-bases 3
                            #:believed-army-sup 66 #:believed-army-val 4900
                            #:known-units (hasheq 'marine 26 'marauder 8 'siege-tank 4))))
  (define l-w68-z (make-resource-ledger inp-w68-z))
  (run-infra-scaler! l-w68-z inp-w68-z #f (mk-we-plan #:posture 'macro-expand #:worker-target 62 #:target-bases 4 #:ally-sup 64.0)
                     (hasheq 'hydralisk 0.40 'roach 0.30 'zergling 0.30))
  (check-true (ledger-has-commit? l-w68-z 'hatchery)
              (format "w68-is4: Zerg 7:30 >450M (<185 sup, 5 Larvae) on 3 Hatcheries commits Macro-Hatchery (ords=~a)"
                      (map ledger-request-id (ledger-committed-requests l-w68-z)))))

;; -----------------------------------------------------------------------------
;; 8. Wave 69 Lane W69-P0-2: 3-4b Protoss Gateway Throughput (7..8 / 10..12 Gates),
;;    Concurrent Bank-Drain Scaling, & 3b Terran 7..8 Barracks Floor
;; -----------------------------------------------------------------------------
(let ()
  ;; 8a. 3-base / 55-Probe Protoss at 7:15 scales cleanly from 5 -> 7..8 Gateways
  (define sim-p3-gw 5)
  (for ([step-i (in-range 6)])
    (define inp-p3
      (mk-input #:frame (+ 9744 (* step-i 44)) #:race 'Protoss #:enemy-race 'Protoss
                #:minerals 640 #:gas 180 #:supply-used 118 #:supply-cap 162
                #:mineral-harvesters 41 #:gas-harvesters 14
                #:ready-bldgs (hasheq 'nexus 3 'pylon 14 'assimilator 5 'warp-gate sim-p3-gw
                                      'cybernetics-core 1 'robotics-facility 1 'robotics-bay 1
                                      'twilight-council 1 'forge 2)
                #:units (hasheq 'probe 55 'zealot 10 'stalker 8 'immortal 3 'colossus 1)
                #:researched-upgrades '(warp-gate-research charge blink protoss-ground-weapons-1)
                #:open-slots (hasheq 'worker 55 'warp-gate 0 'robotics-facility 0)
                #:owm (mk-owm #:frame (+ 9744 (* step-i 44)) #:enemy-race 'Protoss #:confirmed-bases 3)))
    (define l-p3 (make-resource-ledger inp-p3))
    (run-infra-scaler! l-p3 inp-p3 #f (mk-we-plan #:posture 'macro-expand #:worker-target 68 #:target-bases 3 #:ally-sup 60.0)
                       (hasheq 'zealot 0.30 'stalker 0.25 'immortal 0.25 'colossus 0.20))
    (for ([r (in-list (ledger-committed-requests l-p3))] #:when (eq? (ledger-request-id r) 'gateway))
      (set! sim-p3-gw (+ sim-p3-gw (ledger-request-count r)))))
  (check-true (and (>= sim-p3-gw 7) (<= sim-p3-gw 9))
              (format "w69-is1: 3b/55-Probe Protoss scales smoothly from 5 to >= 7..8 Gateways (got ~a)" sim-p3-gw))

  ;; 8b. 4-base / 70-Probe Protoss at 9:00 with 1,180M float drains concurrently (>= 2 Gates tick 1)
  ;;     and scales cleanly from 5 -> 10..12 Gateways!
  (define sim-p4-gw 5)
  (define tick1-p4-commits 0)
  (for ([step-i (in-range 6)])
    (define inp-p4
      (mk-input #:frame (+ 12096 (* step-i 44)) #:race 'Protoss #:enemy-race 'Terran
                #:minerals (if (= step-i 0) 1180 820) #:gas 240 #:supply-used 142 #:supply-cap 186
                #:mineral-harvesters 52 #:gas-harvesters 18
                #:ready-bldgs (hasheq 'nexus 4 'pylon 18 'assimilator 6 'warp-gate sim-p4-gw
                                      'cybernetics-core 1 'robotics-facility 2 'robotics-bay 1
                                      'twilight-council 1 'templar-archive 1 'forge 2)
                #:units (hasheq 'probe 70 'zealot 14 'stalker 8 'immortal 3 'colossus 2 'high-templar 2)
                #:researched-upgrades '(warp-gate-research charge blink extended-thermal-lance psi-storm)
                #:open-slots (hasheq 'worker 70 'warp-gate 0 'robotics-facility 0)
                #:owm (mk-owm #:frame (+ 12096 (* step-i 44)) #:enemy-race 'Terran #:confirmed-bases 4)))
    (define l-p4 (make-resource-ledger inp-p4))
    (run-infra-scaler! l-p4 inp-p4 #f (mk-we-plan #:posture 'macro-expand #:worker-target 72 #:target-bases 4 #:ally-sup 72.0)
                       (hasheq 'zealot 0.25 'stalker 0.20 'immortal 0.20 'colossus 0.20 'high-templar 0.15))
    (define step-gw
      (for/sum ([r (in-list (ledger-committed-requests l-p4))] #:when (eq? (ledger-request-id r) 'gateway))
        (ledger-request-count r)))
    (when (= step-i 0) (set! tick1-p4-commits step-gw))
    (set! sim-p4-gw (+ sim-p4-gw step-gw)))
  (check-true (and (>= tick1-p4-commits 2) (>= sim-p4-gw 10) (<= sim-p4-gw 14))
              (format "w69-is2: 4b/70-Probe Protoss drains 1,180M float concurrently (>=2/tick) & scales to >= 10 Gateways (tick1=~a total=~a)"
                      tick1-p4-commits sim-p4-gw))

  ;; 8c. 3-base / 54-SCV Terran at 7:30 scales smoothly from 4 -> 7..8 Barracks without 4..5 Rax stall
  (define sim-t3-rax 4)
  (for ([step-i (in-range 6)])
    (define inp-t3
      (mk-input #:frame (+ 10080 (* step-i 44)) #:race 'Terran #:enemy-race 'Protoss
                #:minerals 420 #:gas 180 #:supply-used 116 #:supply-cap 154
                #:mineral-harvesters 38 #:gas-harvesters 16
                #:ready-bldgs (hasheq 'orbital-command 3 'supply-depot 14 'refinery 5
                                      'barracks sim-t3-rax 'barracks-reactor 2 'barracks-techlab 2
                                      'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1
                                      'engineering-bay 2 'armory 1)
                #:units (hasheq 'scv 54 'marine 24 'marauder 10 'siege-tank 4 'medivac 4)
                #:researched-upgrades '(stimpack combat-shield terran-infantry-weapons-1)
                #:open-slots (hasheq 'worker 54 'barracks 0 'barracks-reactor 0 'barracks-techlab 0
                                     'factory-techlab 0 'starport-reactor 0)
                #:owm (mk-owm #:frame (+ 10080 (* step-i 44)) #:enemy-race 'Protoss #:confirmed-bases 3)))
    (define l-t3 (make-resource-ledger inp-t3))
    (run-infra-scaler! l-t3 inp-t3 #f (mk-we-plan #:posture 'macro-expand #:worker-target 70 #:target-bases 3 #:ally-sup 62.0)
                       (hasheq 'marine 0.40 'marauder 0.25 'siege-tank 0.20 'medivac 0.15))
    (for ([r (in-list (ledger-committed-requests l-t3))] #:when (eq? (ledger-request-id r) 'barracks))
      (set! sim-t3-rax (+ sim-t3-rax (ledger-request-count r)))))
  (check-true (and (>= sim-t3-rax 7) (<= sim-t3-rax 9))
              (format "w69-is3: 3b/54-SCV Terran scales smoothly from 4 to >= 7..8 Barracks (got ~a)" sim-t3-rax))

  ;; 8d. Negative control: 4b/70-Probe Protoss near maxout (supply 194 >= 192, 10 Gates) adds 0 extra Gateways
  (define inp-p4-max
    (mk-input #:frame 14000 #:race 'Protoss #:enemy-race 'Terran
              #:minerals 1400 #:gas 400 #:supply-used 194 #:supply-cap 200
              #:mineral-harvesters 52 #:gas-harvesters 18
              #:ready-bldgs (hasheq 'nexus 4 'pylon 22 'assimilator 6 'warp-gate 10
                                    'cybernetics-core 1 'robotics-facility 2 'robotics-bay 1
                                    'twilight-council 1 'forge 2)
              #:units (hasheq 'probe 70 'zealot 24 'stalker 18 'immortal 6 'colossus 3)
              #:researched-upgrades '(warp-gate-research charge blink extended-thermal-lance)
              #:open-slots (hasheq 'worker 70 'warp-gate 0 'robotics-facility 0)
              #:owm (mk-owm #:frame 14000 #:enemy-race 'Terran #:confirmed-bases 4)))
  (define l-p4-max (make-resource-ledger inp-p4-max))
  (run-infra-scaler! l-p4-max inp-p4-max #f (mk-we-plan #:posture 'macro-expand #:worker-target 70 #:target-bases 4 #:ally-sup 124.0)
                     (hasheq 'zealot 0.30 'stalker 0.25 'immortal 0.25 'colossus 0.20))
  (check-false (ledger-has-commit? l-p4-max 'gateway)
               "w69-is4: Negative control - 4b/70-Probe Protoss at supply 194 with 10 Gates adds 0 Gateways"))

;; -----------------------------------------------------------------------------
;; 9. Wave 70 Lane 3 (W70-P0-3): Terran Dual-EBay + 7:30..8:15 Bio Armory,
;;    Unshadowed `g-upg-bay` Neural Trigger, & OWM Fog-Persistent Air-Tech Checks
;; -----------------------------------------------------------------------------
(let ()
  (define st-ho (make-macro-engine-state))
  ;; 9a. 3-base Terran Bio (48 SCVs, +1 Infantry Weapons in progress) builds 2nd Engineering Bay
  ;;     immediately at >= 125M, and reserves 2nd Engineering Bay at < 125M (80M) so Marines never starve it!
  (define (mk-tvz-dual-eb-inp min-amt #:armory-cnt [arm-cnt 0] #:ebay-cnt [eb-cnt 1] #:gas-amt [gas-amt 120])
    (mk-input #:frame 9184 #:race 'Terran #:enemy-race 'Zerg
              #:minerals min-amt #:gas gas-amt #:supply-used 96 #:supply-cap 134
              #:mineral-harvesters 36 #:gas-harvesters 12
              #:ready-bldgs (hasheq 'orbital-command 3 'supply-depot 11 'refinery 4
                                    'barracks 5 'barracks-reactor 3 'barracks-techlab 2
                                    'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1
                                    'engineering-bay eb-cnt 'armory arm-cnt)
              #:units (hasheq 'scv 48 'marine 20 'marauder 6 'siege-tank 2 'medivac 2)
              #:researched-upgrades '(stimpack combat-shield)
              #:pending-upgrades '(terran-infantry-weapons-1)
              #:open-slots (hasheq 'worker 48)
              #:owm (mk-owm #:frame 9184 #:enemy-race 'Zerg #:confirmed-bases 3
                            #:known-units (hasheq 'zergling 24 'baneling 8 'queen 4))))
  (define bio-mix-w70 (hasheq 'marine 0.45 'marauder 0.25 'siege-tank 0.15 'medivac 0.15))
  (define l-eb2-commit (make-resource-ledger (mk-tvz-dual-eb-inp 160 #:armory-cnt 1)))
  (run-infra-scaler! l-eb2-commit (mk-tvz-dual-eb-inp 160 #:armory-cnt 1) #f
                     (mk-we-plan #:posture 'macro #:worker-target 66 #:target-bases 3 #:ally-sup 42.0)
                     bio-mix-w70)
  (check-true (ledger-has-commit? l-eb2-commit 'engineering-bay)
              "w70-is1: 3-base 48-SCV Terran Bio (+1 Weapons researching) commits 2nd Engineering Bay")

  (define l-eb2-resv (make-resource-ledger (mk-tvz-dual-eb-inp 80 #:armory-cnt 1)))
  (run-infra-scaler! l-eb2-resv (mk-tvz-dual-eb-inp 80 #:armory-cnt 1) #f
                     (mk-we-plan #:posture 'macro #:worker-target 66 #:target-bases 3 #:ally-sup 42.0)
                     bio-mix-w70)
  (check-true (ledger-has-resv? l-eb2-resv 'engineering-bay)
              "w70-is2: 3-base 48-SCV Terran Bio at 80M (< 125M) places T1-core escrow for 2nd Engineering Bay")

  ;; 9b. 3-base Terran Bio at 6:50 (9184f, 48 SCVs, +1 Weapons researching) starts Armory #1
  ;;     so 46s Armory finishes by ~7:36 ahead of parallel +2/+2!
  (define inp-bio-arm (mk-tvz-dual-eb-inp 220 #:armory-cnt 0 #:ebay-cnt 2 #:gas-amt 140))
  (define l-bio-arm (make-resource-ledger inp-bio-arm))
  (run-infra-scaler! l-bio-arm inp-bio-arm #f
                     (mk-we-plan #:posture 'macro #:worker-target 66 #:target-bases 3 #:ally-sup 42.0)
                     bio-mix-w70)
  (check-true (or (ledger-has-commit? l-bio-arm 'armory)
                  (ledger-has-resv? l-bio-arm 'armory))
              "w70-is3: 3-base 48-SCV Terran Bio at 6:50 (+1 Weapons active) schedules Armory for <= 7:45 readiness")

  ;; 9c. Unshadowed `g-upg-bay` neural trigger: 2-base 33-SCV Terran at 3:43 (5000f, ahead of 4:15 / 5712f static cadence)
  ;;     at 80M (< 125M) reserves 1st Engineering Bay when neural `upgrades = 0.85`, and skips when `upgrades = 0.05`!
  (define inp-neural-bay
    (mk-input #:frame 5000 #:race 'Terran #:enemy-race 'Zerg
              #:minerals 80 #:gas 60 #:supply-used 52 #:supply-cap 70
              #:mineral-harvesters 27 #:gas-harvesters 6
              #:ready-bldgs (hasheq 'orbital-command 2 'supply-depot 5 'refinery 2
                                    'barracks 3 'barracks-reactor 1 'barracks-techlab 1 'factory 1)
              #:units (hasheq 'scv 33 'marine 12 'hellion 2)
              #:researched-upgrades '(stimpack)
              #:open-slots (hasheq 'worker 33)
              #:owm (mk-owm #:frame 5000 #:enemy-race 'Zerg #:confirmed-bases 2)))
  (define goals-hi-upg (goal-activations 0.50 0.40 0.50 0.85 0.50 0.50 0.40 0.40 0.10 0.30))
  (define goals-lo-upg (goal-activations 0.50 0.40 0.50 0.05 0.50 0.50 0.40 0.40 0.10 0.30))
  (define l-nbay-hi (make-resource-ledger inp-neural-bay))
  (run-infra-scaler! l-nbay-hi inp-neural-bay #f
                     (mk-we-plan #:posture 'macro #:worker-target 50 #:target-bases 2
                                 #:ally-sup 20.0 #:s-safe 16.0 #:goals goals-hi-upg)
                     bio-mix-w70)
  (check-true (ledger-has-resv? l-nbay-hi 'engineering-bay)
              "w70-is4: Unshadowed g-upg-bay=0.85 triggers 1st Engineering Bay escrow at 33w (< 36w static floor)")

  (define l-nbay-lo (make-resource-ledger inp-neural-bay))
  (run-infra-scaler! l-nbay-lo inp-neural-bay #f
                     (mk-we-plan #:posture 'macro #:worker-target 50 #:target-bases 2
                                 #:ally-sup 20.0 #:s-safe 16.0 #:goals goals-lo-upg)
                     bio-mix-w70)
  (check-false (or (ledger-has-commit? l-nbay-lo 'engineering-bay)
                   (ledger-has-resv? l-nbay-lo 'engineering-bay))
               "w70-is5: Negative control - g-upg-bay=0.05 at 33w & 80M holds off early Engineering Bay escrow")

  ;; 9d. Fog-persistent OWM air-tech witness: when live `frame-perception` has 0 visible enemy buildings,
  ;;     OWM remembered `stargate` + `fleet-beacon` still drives anti-air Queen scaling (vs 0-air OWM control)!
  (define (mk-u id sym x y)
    (hasheq 'id id 'type sym 'x x 'y y 'z 12.0 'hp 500.0 'max-hp 500.0 'build-progress 1.0))
  (define (run-zerg-fog-air-queen owm-arg [bank 320] [supply 28] [slots 2] [reserve? #f]
                                  #:spire? [spire? #f] #:larvae [larvae 2]
                                  #:gas [gas 100] #:corruptors? [corruptors? #f])
    (define fp-empty-fog
      (build-frame-perception
       7600
       (list (mk-u 1 'drone 32.0 32.0) (mk-u 2 'queen 34.0 32.0))
       (list (mk-u 10 'hatchery 32.0 32.0) (mk-u 11 'hatchery 52.0 32.0) (mk-u 12 'spawning-pool 36.0 34.0))
       '() '() #:race 'Zerg #:minerals bank #:vespene gas #:supply-used 56 #:supply-cap (+ 56 supply)))
    (define inp-z-fog
      (mk-input #:frame 7600 #:race 'Zerg #:enemy-race 'Protoss
                #:minerals bank #:gas gas #:supply-used 56 #:supply-cap (+ 56 supply) #:larva-count larvae
                #:mineral-harvesters 26 #:gas-harvesters 6
                #:ready-bldgs (hasheq 'hatchery 1 'lair 1 'spawning-pool 1 'roach-warren 1 'extractor 2
                                      'spire (if spire? 1 0))
                #:units (hasheq 'drone 32 'queen 3 'roach 4 'overlord 10)
                #:researched-upgrades '(metabolic-boost)
                #:open-slots (hasheq 'townhall-any slots 'worker 32 'larva larvae)
                #:perception fp-empty-fog
                #:owm owm-arg))
    (define l-zf (make-resource-ledger inp-z-fog))
    (when reserve?
      (check-not-false
       (ledger-reserve! l-zf (ledger-request 'overlord 'bo 'T0-survival 'train 100 0 0
                                             'larva 18.0 1 #f 'supply-unblock))))
    (run-infra-scaler! l-zf inp-z-fog #f
                       (mk-we-plan #:posture 'macro #:worker-target 44 #:target-bases 2 #:ally-sup 14.0 #:s-safe 14.0)
                       (if corruptors?
                           (hasheq 'corruptor 1.0)
                           (hasheq 'roach 0.60 'queen 0.25 'zergling 0.15)))
    l-zf)
  (define fog-air
    (mk-owm #:frame 7600 #:enemy-race 'Protoss #:confirmed-bases 2
            #:known-units (hasheq 'void-ray 2 'oracle 1)
            #:known-bldgs (hasheq 'nexus 2 'stargate 2 'fleet-beacon 1)))
  (check-true (ledger-has-commit? (run-zerg-fog-air-queen fog-air) 'queen)
              "w70-is6: OWM remembered Stargate/FleetBeacon scales defensive AA Queens even when 0 enemy buildings are in live vision")

  ;; A partial batch must still pay the full cost of each Queen.
  (define price (sc2-tech-node-min-cost (lookup-sc2-tech-node 'queen)))
  (define (check-batch expected bank supply slots [reserve? #f])
    (define ledger (run-zerg-fog-air-queen fog-air bank supply slots reserve?))
    (define orders (ledger-committed-requests ledger))
    (define queens (filter (lambda (req) (eq? (ledger-request-id req) 'queen)) orders))
    (check-equal? (apply + (map ledger-request-count queens)) expected)
    (check-equal? (apply + (map ledger-request-min-cost queens)) (* price expected))
    (check-equal? (apply + (map ledger-request-supply-cost queens)) (* 2 expected))
    (check-equal? (ledger-open-slot-count ledger 'townhall-any) (- slots expected))
    (check-equal? (resource-ledger-avail-min ledger)
                  (- bank (apply + (map ledger-request-min-cost orders))))
    (check-equal? (resource-ledger-avail-supply ledger) (- supply (* 2 expected)))
    (when reserve?
      (check-true (ledger-has-resv? ledger 'overlord))
      (check-true (>= (resource-ledger-avail-min ledger) 100))))
  (check-batch 2 (* 2 price) 4 2)
  (check-batch 1 (sub1 (* 2 price)) 4 2)
  (check-batch 1 price 4 2)
  (check-batch 0 (sub1 price) 4 2)
  (check-batch 1 (* 2 price) 3 2)
  (check-batch 1 (* 2 price) 4 1)
  (check-batch 1 (* 2 price) 4 2 #t)

  ;; With a ready mobile counter, the second Queen needs room for both.
  (define counter (lookup-sc2-tech-node 'corruptor))
  (define both (+ (* 2 price) (sc2-tech-node-min-cost counter)))
  (define (queen-count bank supply #:spire? [spire? #t] #:larvae [larvae 2]
                       #:gas [gas 100] #:corruptors? [corruptors? #t])
    (define ledger
      (run-zerg-fog-air-queen fog-air bank supply 2 #f #:spire? spire? #:larvae larvae
                              #:gas gas #:corruptors? corruptors?))
    (for/sum ([req (in-list (ledger-committed-requests ledger))]
              #:when (eq? (ledger-request-id req) 'queen))
      (ledger-request-count req)))
  (check-equal? (queen-count both 6) 2)
  (check-equal? (queen-count (sub1 both) 6) 1)
  (check-equal? (queen-count both 5) 1)
  (check-equal? (queen-count both 5 #:spire? #f) 2)
  (check-equal? (queen-count both 5 #:larvae 0) 2)
  (check-equal? (queen-count both 5 #:gas 0) 2)
  (check-equal? (queen-count both 5 #:corruptors? #f) 2))

;; -----------------------------------------------------------------------------
;; 10. Wave 71 Lane W71-P0-C: 3-4b 7..8 Rax / 8..10 Gate Scaling & Backbone
;;     Reservation, Redundant Cluster Power Pylons, 0-HT TvP Addon Ratio, &
;;     Pending Probe-Order CyberCore Deduplication
;; -----------------------------------------------------------------------------
(let ()
  ;; 10a. Bio-Tank Terran (`rax-share = 0.29`, `< 0.35` old cliff) on 3b / 54 SCVs scales past 5 Rax to 7..8 Rax,
  ;;      and places `sav=barracks` when `< 150M` (`85M`) with `allow-backbone-reserve? = #t`!
  (define bio-tank-mix-w71 (hasheq 'marine 0.19 'marauder 0.10 'siege-tank 0.31 'medivac 0.16 'viking-fighter 0.12 'liberator 0.12))
  (define (mk-bt-rax-inp min-amt rax-cnt)
    (mk-input #:frame 11424 #:race 'Terran #:enemy-race 'Terran
              #:minerals min-amt #:gas 140 #:supply-used 124 #:supply-cap 162
              #:mineral-harvesters 40 #:gas-harvesters 14
              #:ready-bldgs (hasheq 'orbital-command 3 'supply-depot 14 'refinery 5
                                    'barracks rax-cnt 'barracks-reactor 3 'barracks-techlab 2
                                    'factory 2 'factory-techlab 2 'starport 2 'starport-reactor 1 'starport-techlab 1
                                    'engineering-bay 2 'armory 1)
              #:units (hasheq 'scv 54 'marine 22 'marauder 6 'siege-tank 5 'medivac 4)
              #:researched-upgrades '(stimpack combat-shield terran-infantry-weapons-1)
              #:open-slots (hasheq 'worker 54)
              #:owm (mk-owm #:frame 11424 #:enemy-race 'Terran #:confirmed-bases 3
                            #:known-units (hasheq 'marine 20 'siege-tank 4 'medivac 2))))
  (define l-bt-rax6 (make-resource-ledger (mk-bt-rax-inp 320 5)))
  (run-infra-scaler! l-bt-rax6 (mk-bt-rax-inp 320 5) #f
                     (mk-we-plan #:posture 'macro-expand #:worker-target 68 #:target-bases 3 #:ally-sup 68.0)
                     bio-tank-mix-w71)
  (define l-bt-rax-resv (make-resource-ledger (mk-bt-rax-inp 85 6)))
  (run-infra-scaler! l-bt-rax-resv (mk-bt-rax-inp 85 6) #f
                     (mk-we-plan #:posture 'macro-expand #:worker-target 68 #:target-bases 3 #:ally-sup 68.0)
                     bio-tank-mix-w71
                     #:allow-backbone-reserve? #t)
  (check-true (and (ledger-has-commit? l-bt-rax6 'barracks)
                   (ledger-has-resv? l-bt-rax-resv 'barracks))
              "w71-is1: 3b/54w Bio-Tank Terran (0.29 rax-share) commits Rax #6+ past old 5-Rax cap and reserves sav=barracks at 85M")

  ;; 10b. 3b / 54-Probe Protoss with 6 WarpGates + 1 open Robo commits Gateway #7 at 440M (< 600M old block)
  ;;      and places `sav=gateway` at 90M/40G when `allow-backbone-reserve? = #t`!
  (define (mk-p-gw7-inp min-amt gas-amt)
    (mk-input #:frame 11200 #:race 'Protoss #:enemy-race 'Terran
              #:minerals min-amt #:gas gas-amt #:supply-used 118 #:supply-cap 158
              #:mineral-harvesters 40 #:gas-harvesters 14
              #:ready-bldgs (hasheq 'nexus 3 'pylon 14 'assimilator 5 'warp-gate 6
                                    'cybernetics-core 1 'robotics-facility 1 'robotics-bay 1
                                    'twilight-council 1 'forge 2)
              #:units (hasheq 'probe 54 'zealot 10 'stalker 8 'immortal 2 'colossus 1)
              #:researched-upgrades '(warp-gate-research charge extended-thermal-lance)
              #:open-slots (hasheq 'worker 54 'robotics-facility 1)
              #:owm (mk-owm #:frame 11200 #:enemy-race 'Terran #:confirmed-bases 3)))
  (define l-pgw7-com (make-resource-ledger (mk-p-gw7-inp 440 120)))
  (run-infra-scaler! l-pgw7-com (mk-p-gw7-inp 440 120) #f
                     (mk-we-plan #:posture 'macro-expand #:worker-target 68 #:target-bases 3 #:ally-sup 64.0)
                     (hasheq 'zealot 0.28 'stalker 0.24 'immortal 0.24 'colossus 0.24))
  (define l-pgw7-res (make-resource-ledger (mk-p-gw7-inp 90 40)))
  (run-infra-scaler! l-pgw7-res (mk-p-gw7-inp 90 40) #f
                     (mk-we-plan #:posture 'macro-expand #:worker-target 68 #:target-bases 3 #:ally-sup 64.0)
                     (hasheq 'zealot 0.28 'stalker 0.24 'immortal 0.24 'colossus 0.24)
                     #:allow-backbone-reserve? #t)
  (check-true (and (ledger-has-commit? l-pgw7-com 'gateway)
                   (ledger-has-resv? l-pgw7-res 'gateway))
              "w71-is2: 3b/54-Probe Protoss commits Gateway #7 at 440M (<600M) alongside open Robo and reserves sav=gateway at 90M")

  ;; 10c. Redundant Cluster Power Pylons (#5191537, #5191547, #5191548):
  ;;      Single-pylon >= 4-facility cluster at >= 38 Probes commits a 2nd Pylon (even at 200/200 cap where supply needs 0 Pylons),
  ;;      and emits 0 redundant Pylons once 2 Pylons cover the cluster or 1 WIP Pylon is building within 10.0t!
  (define (mk-b-w71 id sym x y [bp 1.0])
    (hasheq 'id id 'tag id 'type sym 'unit-type sym 'x x 'y y 'z 12.0
            'hp 400.0 'health 400.0 'max-hp 400.0 'health-max 400.0
            'build-progress bp 'powered? #t 'is-powered #t))
  (define cluster-bldgs-base
    (list (mk-b-w71 10 'nexus 32.0 32.0)
          (mk-b-w71 11 'nexus 56.0 32.0)
          (mk-b-w71 12 'nexus 80.0 32.0)
          (mk-b-w71 20 'warp-gate 40.0 40.0)
          (mk-b-w71 21 'warp-gate 43.0 40.0)
          (mk-b-w71 22 'warp-gate 40.0 43.0)
          (mk-b-w71 23 'robotics-facility 43.0 43.0)
          (mk-b-w71 24 'cybernetics-core 41.0 39.0)
          (mk-b-w71 30 'pylon 41.5 41.5))) ; ONLY 1 Pylon powering all 5 cluster structures!
  (define fp-1pylon
    (build-frame-perception 11000 (list (mk-b-w71 1 'probe 32.0 32.0)) cluster-bldgs-base
                            '() '() #:race 'Protoss #:minerals 320 #:vespene 140 #:supply-used 140 #:supply-cap 200))
  (define fp-2pylons
    (build-frame-perception 11000 (list (mk-b-w71 1 'probe 32.0 32.0))
                            (append cluster-bldgs-base (list (mk-b-w71 31 'pylon 44.0 41.5 1.0)))
                            '() '() #:race 'Protoss #:minerals 320 #:vespene 140 #:supply-used 140 #:supply-cap 200))
  (define fp-wip-pylon
    (build-frame-perception 11000 (list (mk-b-w71 1 'probe 32.0 32.0))
                            (append cluster-bldgs-base (list (mk-b-w71 32 'pylon 46.0 41.5 0.40)))
                            '() '() #:race 'Protoss #:minerals 320 #:vespene 140 #:supply-used 140 #:supply-cap 200))
  (define (run-pylon-cluster-step fp-arg)
    (define inp-py
      (mk-input #:frame 11000 #:race 'Protoss #:enemy-race 'Terran
                #:minerals 320 #:gas 140 #:supply-used 140 #:supply-cap 200
                #:mineral-harvesters 32 #:gas-harvesters 10
                #:ready-bldgs (hasheq 'nexus 3 'pylon 10 'warp-gate 8 'cybernetics-core 1
                                      'robotics-facility 2 'robotics-bay 1 'twilight-council 1 'forge 2 'assimilator 5)
                #:units (hasheq 'probe 42 'zealot 12 'stalker 10 'immortal 4 'colossus 2)
                #:researched-upgrades '(warp-gate-research charge blink extended-thermal-lance)
                #:open-slots (hasheq 'worker 42)
                #:perception fp-arg
                #:owm (mk-owm #:frame 11000 #:enemy-race 'Terran #:confirmed-bases 3)))
    (define l-py (make-resource-ledger inp-py))
    (run-infra-scaler! l-py inp-py #f (mk-we-plan #:posture 'macro-expand #:worker-target 66 #:target-bases 3 #:ally-sup 98.0)
                       (hasheq 'zealot 0.30 'stalker 0.25 'immortal 0.25 'colossus 0.20))
    l-py)
  (define l-py-1 (run-pylon-cluster-step fp-1pylon))
  (define l-py-2 (run-pylon-cluster-step fp-2pylons))
  (define l-py-wip (run-pylon-cluster-step fp-wip-pylon))
  (check-true (and (ledger-has-commit? l-py-1 'pylon)
                   (not (ledger-has-commit? l-py-2 'pylon))
                   (not (ledger-has-commit? l-py-wip 'pylon)))
              "w71-is3: Redundant cluster power Pylon commits on single-pylon >=4-fac cluster and skips when 2 Pylons or WIP Pylon cover it")

  ;; 10d. 0-HT TvP `plan-terran-addons!` enforces Reactor >= TechLab (#5190962, #5191220):
  ;;      On 2 ready Barracks (1 TechLab + 1 bare) vs scouted 0-HT Protoss, attaches `barracks-reactor` (never 2nd TechLab at 0 Reactors!),
  ;;      and on 5 ready Barracks (2 TechLab + 2 Reactor + 1 bare) attaches 3rd `barracks-reactor` (3 RX : 2 TL)!
  (define owm-0ht-protoss
    (mk-owm #:frame 9408 #:enemy-race 'Protoss #:confirmed-bases 3
            #:believed-army-sup 36 #:believed-army-val 2400
            #:known-units (hasheq 'zealot 8 'stalker 8 'immortal 1)
            #:known-bldgs (hasheq 'nexus 3 'gateway 5 'twilight-council 1 'robotics-facility 1)))
  (define inp-addon-2rax
    (mk-input #:frame 9408 #:race 'Terran #:enemy-race 'Protoss
              #:minerals 200 #:gas 150 #:supply-used 64 #:supply-cap 94
              #:mineral-harvesters 30 #:gas-harvesters 8
              #:ready-bldgs (hasheq 'orbital-command 2 'barracks 2 'barracks-techlab 1 'ghost-academy 1)
              #:units (hasheq 'scv 38 'marine 8 'marauder 4)
              #:open-slots (hasheq 'barracks-bare 1 'barracks-techlab 1 'worker 38)
              #:owm owm-0ht-protoss))
  (define l-ad-2rax (make-resource-ledger inp-addon-2rax))
  (plan-terran-addons! l-ad-2rax inp-addon-2rax (hasheq 'marine 0.30 'marauder 0.45 'medivac 0.15 'ghost 0.10) #t)
  (define inp-addon-5rax
    (mk-input #:frame 10800 #:race 'Terran #:enemy-race 'Protoss
              #:minerals 200 #:gas 150 #:supply-used 98 #:supply-cap 134
              #:mineral-harvesters 38 #:gas-harvesters 12
              #:ready-bldgs (hasheq 'orbital-command 3 'barracks 5 'barracks-techlab 2 'barracks-reactor 2 'ghost-academy 1)
              #:units (hasheq 'scv 50 'marine 18 'marauder 8)
              #:open-slots (hasheq 'barracks-bare 1 'barracks-techlab 2 'barracks-reactor 4 'worker 50)
              #:owm owm-0ht-protoss))
  (define l-ad-5rax (make-resource-ledger inp-addon-5rax))
  (plan-terran-addons! l-ad-5rax inp-addon-5rax (hasheq 'marine 0.30 'marauder 0.45 'medivac 0.15 'ghost 0.10) #t)
  (check-true (and (ledger-has-commit? l-ad-2rax 'barracks-reactor)
                   (not (ledger-has-commit? l-ad-2rax 'barracks-techlab))
                   (ledger-has-commit? l-ad-5rax 'barracks-reactor)
                   (not (ledger-has-commit? l-ad-5rax 'barracks-techlab)))
              "w71-is4: 0-HT TvP plan-terran-addons! interleaves Reactor >= TechLab (1:1 on 2 Rax, 3 RX : 2 TL on 5 Rax)")

  ;; 10e. Pending Probe worker-order 894 (`PROTOSSBUILD_CYBERNETICSCORE`) deduplicates CyberCore in `perception-aware-total-bldgs`!
  (define probe-building-cyber
    (hasheq 'id 501 'tag 501 'type 'probe 'unit-type 'probe 'x 38.0 'y 36.0 'z 12.0
            'hp 20.0 'health 20.0 'max-hp 20.0 'health-max 20.0 'build-progress 1.0
            'orders (list (hasheq 'ability-id 894))))
  (define fp-probe-cyber
    (build-frame-perception 2100 (list probe-building-cyber)
                            (list (mk-b-w71 10 'nexus 32.0 32.0) (mk-b-w71 11 'gateway 38.0 34.0))
                            '() '() #:race 'Protoss #:minerals 220 #:vespene 50 #:supply-used 20 #:supply-cap 23))
  (define inp-probe-cyber
    (mk-input #:frame 2100 #:race 'Protoss #:enemy-race 'Zerg
              #:minerals 220 #:gas 50 #:supply-used 20 #:supply-cap 23
              #:mineral-harvesters 16 #:gas-harvesters 3
              #:ready-bldgs (hasheq 'nexus 1 'pylon 1 'gateway 1 'assimilator 1)
              #:units (hasheq 'probe 19)
              #:perception fp-probe-cyber))
  (check-equal? (hash-ref (perception-aware-total-bldgs inp-probe-cyber) 'cybernetics-core 0) 1
                "w71-is5: perception-aware-total-bldgs counts in-flight Probe AbilityId 894 order as 1 pending cybernetics-core"))

;; -----------------------------------------------------------------------------
;; 11. Wave 72 Lane W72-P0-2.2: >= 900M & < 184-Supply Macro Production Sinks
;;     (< 2.5 Barracks/Gateways per Active Base up to 8..10 Rax / 10..12 Gates &
;;      Zerg Macro Hatchery Float Sink)
;; -----------------------------------------------------------------------------
(let ()
  ;; 11a. 4-base Protoss at 1060M / 60G (< 184 supply, 6 WarpGates < 2.5/base, even with 2 Stargates + 1 Robo)
  ;;      commits additional Gateway macro sinks toward 10..12 Gateways!
  (define inp-p4-sink
    (mk-input #:frame 14500 #:race 'Protoss #:enemy-race 'Zerg
              #:minerals 1060 #:gas 60 #:supply-used 146 #:supply-cap 186
              #:mineral-harvesters 56 #:gas-harvesters 18
              #:ready-bldgs (hasheq 'nexus 4 'pylon 18 'assimilator 6 'warp-gate 6
                                    'cybernetics-core 1 'stargate 2 'robotics-facility 1
                                    'twilight-council 1 'templar-archive 1 'forge 2)
              #:units (hasheq 'probe 74 'zealot 12 'archon 3 'immortal 2 'oracle 2 'void-ray 2)
              #:researched-upgrades '(warp-gate-research charge psi-storm)
              #:open-slots (hasheq 'worker 56 'warp-gate 0 'stargate 0 'robotics-facility 0)
              #:owm (mk-owm #:frame 14500 #:enemy-race 'Zerg #:confirmed-bases 4)))
  (define l-p4-sink (make-resource-ledger inp-p4-sink))
  (run-infra-scaler! l-p4-sink inp-p4-sink #f
                     (mk-we-plan #:posture 'macro-expand #:worker-target 76 #:target-bases 4 #:ally-sup 72.0)
                     (hasheq 'zealot 0.20 'high-templar 0.25 'archon 0.20 'immortal 0.20 'void-ray 0.15))
  (define p4-gw-added
    (for/sum ([r (in-list (ledger-committed-requests l-p4-sink))] #:when (eq? (ledger-request-id r) 'gateway))
      (ledger-request-count r)))
  (check-true (>= p4-gw-added 2)
              (format "w72-is1: 4b Protoss at 1060M/60G & 146 sup (<2.5 Gates/base) commits >=2 Gateway sinks (got ~a)" p4-gw-added))

  ;; 11b. 5-base Protoss at 1280M / 80G (< 184 supply, 9 WarpGates < 2.5/base) scales up toward 12 Gateways!
  (define inp-p5-sink
    (mk-input #:frame 17000 #:race 'Protoss #:enemy-race 'Zerg
              #:minerals 1280 #:gas 80 #:supply-used 158 #:supply-cap 200
              #:mineral-harvesters 62 #:gas-harvesters 20
              #:ready-bldgs (hasheq 'nexus 5 'pylon 22 'assimilator 8 'warp-gate 9
                                    'cybernetics-core 1 'robotics-facility 2 'robotics-bay 1
                                    'twilight-council 1 'templar-archive 1 'forge 2)
              #:units (hasheq 'probe 82 'zealot 16 'stalker 8 'immortal 4 'colossus 2 'archon 2)
              #:researched-upgrades '(warp-gate-research charge blink extended-thermal-lance)
              #:open-slots (hasheq 'worker 62 'warp-gate 0 'robotics-facility 0)
              #:owm (mk-owm #:frame 17000 #:enemy-race 'Zerg #:confirmed-bases 5)))
  (define l-p5-sink (make-resource-ledger inp-p5-sink))
  (run-infra-scaler! l-p5-sink inp-p5-sink #f
                     (mk-we-plan #:posture 'macro-expand #:worker-target 84 #:target-bases 5 #:ally-sup 76.0)
                     (hasheq 'zealot 0.30 'stalker 0.20 'immortal 0.20 'colossus 0.15 'archon 0.15))
  (define p5-gw-added
    (for/sum ([r (in-list (ledger-committed-requests l-p5-sink))] #:when (eq? (ledger-request-id r) 'gateway))
      (ledger-request-count r)))
  (check-true (and (>= p5-gw-added 2) (<= (+ 9 p5-gw-added) 12))
              (format "w72-is2: 5b Protoss at 1280M/80G & 158 sup scales 9 -> 11..12 Gateways (added=~a)" p5-gw-added))

  ;; 11c. 4-base TvT Tank-Marine-Viking Terran at 1050M / 70G (< 184 supply, 5 Barracks < 2.5/base)
  ;;      authorizes additional Barracks macro sinks toward 8..10 Barracks!
  (define inp-t4-sink
    (mk-input #:frame 15000 #:race 'Terran #:enemy-race 'Terran
              #:minerals 1050 #:gas 70 #:supply-used 148 #:supply-cap 190
              #:mineral-harvesters 50 #:gas-harvesters 18
              #:ready-bldgs (hasheq 'orbital-command 3 'planetary-fortress 1 'supply-depot 18 'refinery 7
                                    'barracks 5 'barracks-reactor 3 'barracks-techlab 2
                                    'factory 2 'factory-techlab 2 'starport 2 'starport-reactor 2
                                    'engineering-bay 2 'armory 2)
              #:units (hasheq 'scv 68 'marine 26 'siege-tank 7 'viking-fighter 6 'medivac 4)
              #:researched-upgrades '(stimpack combat-shield terran-infantry-weapons-2)
              #:open-slots (hasheq 'worker 50 'barracks 0 'barracks-reactor 0 'barracks-techlab 0
                                   'factory-techlab 0 'starport-reactor 0)
              #:owm (mk-owm #:frame 15000 #:enemy-race 'Terran #:confirmed-bases 4)))
  (define l-t4-sink (make-resource-ledger inp-t4-sink))
  (run-infra-scaler! l-t4-sink inp-t4-sink #f
                     (mk-we-plan #:posture 'macro-expand #:worker-target 72 #:target-bases 4 #:ally-sup 80.0)
                     (hasheq 'marine 0.24 'siege-tank 0.36 'viking-fighter 0.22 'medivac 0.18))
  (define t4-rax-added
    (for/sum ([r (in-list (ledger-committed-requests l-t4-sink))] #:when (eq? (ledger-request-id r) 'barracks))
      (ledger-request-count r)))
  (check-true (>= t4-rax-added 2)
              (format "w72-is3: 4b TvT Tank-Marine-Viking at 1050M/70G & 148 sup commits >=2 Barracks sinks (got ~a)" t4-rax-added))

  ;; 11d. 4-base Zerg at 1080M / 55G (< 184 supply, 6 open Larvae <= 8) commits a Macro Hatchery production sink!
  (define inp-z4-sink
    (mk-input #:frame 14800 #:race 'Zerg #:enemy-race 'Terran
              #:minerals 1080 #:gas 55 #:supply-used 144 #:supply-cap 188 #:larva-count 6
              #:mineral-harvesters 56 #:gas-harvesters 18
              #:ready-bldgs (hasheq 'hatchery 3 'hive 1 'extractor 7 'spawning-pool 1
                                    'baneling-nest 1 'hydralisk-den 1 'lurker-den 1 'evolution-chamber 2)
              #:units (hasheq 'drone 74 'queen 6 'zergling 28 'baneling 10 'hydralisk 10 'lurker 4 'overlord 20)
              #:researched-upgrades '(metabolic-boost centrifical-hooks grooved-spines)
              #:open-slots (hasheq 'worker 56 'larva 6 'townhall-any 0)
              #:owm (mk-owm #:frame 14800 #:enemy-race 'Terran #:confirmed-bases 4)))
  (define l-z4-sink (make-resource-ledger inp-z4-sink))
  (run-infra-scaler! l-z4-sink inp-z4-sink #f
                     (mk-we-plan #:posture 'macro-expand #:worker-target 78 #:target-bases 4 #:ally-sup 70.0)
                     (hasheq 'zergling 0.25 'baneling 0.25 'hydralisk 0.25 'lurker 0.25))
  (check-true (ledger-has-commit? l-z4-sink 'hatchery)
              "w72-is4: 4b Zerg at 1080M/55G & 144 sup (6 open Larvae <= 8) commits Macro Hatchery production sink")

  ;; 11e. Negative control: >= 184 supply (supply 188) with 8 Barracks on 4 bases does NOT add extra >=900M macro sink Barracks
  (define inp-t4-sup188
    (mk-input #:frame 16000 #:race 'Terran #:enemy-race 'Zerg
              #:minerals 1300 #:gas 90 #:supply-used 188 #:supply-cap 200
              #:mineral-harvesters 50 #:gas-harvesters 18
              #:ready-bldgs (hasheq 'orbital-command 3 'planetary-fortress 1 'supply-depot 20 'refinery 7
                                    'barracks 8 'barracks-reactor 5 'barracks-techlab 3
                                    'factory 2 'factory-techlab 2 'starport 2 'starport-reactor 2
                                    'engineering-bay 2 'armory 2)
              #:units (hasheq 'scv 68 'marine 48 'marauder 12 'siege-tank 8 'medivac 6)
              #:researched-upgrades '(stimpack combat-shield terran-infantry-weapons-2)
              #:open-slots (hasheq 'worker 50 'barracks 0 'barracks-reactor 0 'barracks-techlab 0)
              #:owm (mk-owm #:frame 16000 #:enemy-race 'Zerg #:confirmed-bases 4)))
  (define l-t4-sup188 (make-resource-ledger inp-t4-sup188))
  (run-infra-scaler! l-t4-sup188 inp-t4-sup188 #f
                     (mk-we-plan #:posture 'macro-expand #:worker-target 68 #:target-bases 4 #:ally-sup 120.0)
                     (hasheq 'marine 0.45 'marauder 0.20 'siege-tank 0.20 'medivac 0.15))
  (check-false (ledger-has-commit? l-t4-sup188 'barracks)
               "w72-is5: Negative control - 4b Terran at supply 188 (>=184) with 8 Barracks adds 0 extra macro sink Barracks"))

(printf "infra-scaler-test: ~a/~a passed (~a failed)\n"
        *is-test-passed*
        (+ *is-test-passed* *is-test-failed*)
        *is-test-failed*)
(when (> *is-test-failed* 0)
  (exit 1))
