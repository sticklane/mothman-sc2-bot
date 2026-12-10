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
         "../lib/opponent-world-model.rkt"
         "../lib/macro/macro-types.rkt"
         "../lib/macro/tech-dag.rkt"
         "../lib/macro/resource-ledger.rkt"
         "../lib/macro/worker-and-expand-governor.rkt"
         "../lib/macro/infra-scaler.rkt")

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
         #:mineral-harvesters [mineral-harvesters 48]
         #:gas-harvesters [gas-harvesters 18]
         #:ready-bldgs [ready-bldgs (hasheq)]
         #:total-bldgs [total-bldgs #f]
         #:units [units (hasheq)]
         #:researched-upgrades [researched-upgrades '()]
         #:open-slots [open-slots (hasheq)]
         #:owm [owm #f])
  (macro-step-input
   frame race enemy-race minerals gas supply-used supply-cap 0
   0 mineral-harvesters gas-harvesters ready-bldgs
   (or total-bldgs ready-bldgs) units #f researched-upgrades
   '() open-slots (hasheq) (hasheq) #f #f owm #f
   (hasheq 'main (cons 32.0 32.0) 'natural (cons 52.0 32.0)
           'wall (cons 44.0 34.0) 'third (cons 72.0 32.0))))

(define (mk-we-plan #:posture [posture 'macro]
                    #:worker-target [worker-target 66]
                    #:target-bases [target-bases 4]
                    #:ally-sup [ally-sup 40.0]
                    #:s-safe [s-safe 30.0])
  (worker-expand-plan posture worker-target target-bases s-safe ally-sup 0.0 #t 0.0 (hasheq 'infra 0.85)))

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

(printf "infra-scaler-test: ~a/~a passed (~a failed)\n"
        *is-test-passed*
        (+ *is-test-passed* *is-test-failed*)
        *is-test-failed*)
(when (> *is-test-failed* 0)
  (exit 1))
