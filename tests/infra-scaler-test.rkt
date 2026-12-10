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

(printf "infra-scaler-test: ~a/~a passed (~a failed)\n"
        *is-test-passed*
        (+ *is-test-passed* *is-test-failed*)
        *is-test-failed*)
(when (> *is-test-failed* 0)
  (exit 1))
