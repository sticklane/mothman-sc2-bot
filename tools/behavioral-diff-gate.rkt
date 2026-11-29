#!/usr/bin/env racket
#lang racket/base

;; =============================================================================
;; `tools/behavioral-diff-gate.rkt`
;; Gate 1.5 Pillar 3: Deterministic 450-State Cross-Race Behavioral Fingerprint
;; & Collateral Drift Gate (`< 2s` across `150 Protoss + 150 Terran + 150 Zerg`).
;;
;; Evaluates 450 deterministic states (`3 Races x 5 Pro Strategic Scenarios x
;; 30 Time Checkpoints` spanning `1:00..20:00` and all 9 matchups `PvT..ZvZ`),
;; capturing per `(race, scenario, frame)`:
;;   `(top3-pmb-ids escrow-locked-ids l3-posture worker-cap)`
;;
;; CLI Modes:
;;   racket tools/behavioral-diff-gate.rkt --write-baseline <path.sexp>
;;   racket tools/behavioral-diff-gate.rkt --check-baseline <path.sexp> \
;;       [--expect-races P,T,Z] [--max-unexpected-drift 0.0] [--json <out.json>]
;; =============================================================================

(require json
         racket/cmdline
         racket/file
         racket/format
         racket/list
         racket/match
         racket/math
         racket/path
         racket/place
         racket/pretty
         racket/runtime-path
         racket/string
         "../lib/sc2-game-constants.rkt"
         "../lib/econ-ledger.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/econ/escrow-engine.rkt"
         (except-in "../lib/plan/pro-scenario-buckets.rkt" SC2-SECONDS->FRAMES)
         "../lib/plan/macro-game-plan.rkt"
         "../lib/tactics/operation-controller.rkt"
         "../lib/priority-macro-brain.rkt")

(provide
 BDG-RACES
 BDG-SCENARIOS
 BDG-CHECKPOINT-COUNT
 BDG-TOTAL-STATES
 (struct-out bdg-entry)
 (struct-out bdg-race-drift)
 (struct-out bdg-check-report)
 parse-bdg-expect-races
 bdg-time-checkpoints-frames
 evaluate-bdg-state
 bdg-place-worker
 compute-behavioral-fingerprint
 write-behavioral-baseline!
 read-behavioral-baseline
 check-behavioral-baseline
 format-bdg-check-report
 bdg-check-report->jsexpr)

(define-runtime-path BDG-SELF-MODULE-PATH "behavioral-diff-gate.rkt")

;; =============================================================================
;; 1. Canonical 450-State Lattice Constants & Structs
;; =============================================================================

(define BDG-RACES '(Protoss Terran Zerg))
(define BDG-SCENARIOS PRO-SCENARIO-IDS) ;; 5 scenarios
(define BDG-CHECKPOINT-COUNT 30)        ;; 30 time knots from 1:00..20:00
(define BDG-TOTAL-STATES (* (length BDG-RACES) (length BDG-SCENARIOS) BDG-CHECKPOINT-COUNT)) ;; 450

(struct bdg-entry
  (race
   scenario
   frame
   top3-pmb-ids
   escrow-locked-ids
   l3-posture
   worker-cap)
  #:prefab)

(struct bdg-race-drift
  (race
   expected?
   total-states
   changed-states
   top3-pmb-changed
   escrow-locked-changed
   l3-posture-changed
   worker-cap-changed
   state-drift-ratio
   sample-diffs)
  #:transparent)

(struct bdg-check-report
  (passed?
   elapsed-ms
   total-states
   expect-races
   max-unexpected-drift
   race-drifts
   failure-reasons)
  #:transparent)

;; 30 deterministic SC2 frame checkpoints uniformly spanning 60.0s (1:00) .. 1200.0s (20:00)
(define (bdg-time-checkpoints-frames)
  (for/list ([k (in-range BDG-CHECKPOINT-COUNT)])
    (define sec (+ 60.0 (* (exact->inexact k) (/ 1140.0 29.0))))
    (SC2-SECONDS->FRAMES sec)))

(define (parse-bdg-expect-races raw)
  (cond
    [(list? raw)
     (remove-duplicates
      (filter values
              (for/list ([x (in-list raw)])
                (case (string-downcase (~a x))
                  [("p" "protoss") 'Protoss]
                  [("t" "terran")  'Terran]
                  [("z" "zerg")    'Zerg]
                  [else #f])))
      eq?)]
    [(string? raw)
     (define trimmed (string-trim raw))
     (if (or (string=? trimmed "")
             (string-ci=? trimmed "none")
             (string-ci=? trimmed "-"))
         '()
         (parse-bdg-expect-races
          (filter (lambda (s) (not (string=? s "")))
                  (map string-trim (string-split trimmed ",")))))]
    [else '()]))

;; =============================================================================
;; 2. Deterministic World-State & Tactical Synthesis Across 3x5x30 = 450 States
;; =============================================================================

(define (bdg-enemy-race-for race idx)
  (case race
    [(Protoss) (list-ref '(Terran Zerg Protoss) (modulo idx 3))]
    [(Terran)  (list-ref '(Zerg Protoss Terran) (modulo idx 3))]
    [else      (list-ref '(Protoss Terran Zerg) (modulo idx 3))]))

(define (mk-bdg-ent tag sym x y [hp 150.0])
  (hasheq 'id tag 'tag tag 'type sym
          'x (exact->inexact x) 'y (exact->inexact y) 'z 8.0
          'hp (exact->inexact hp) 'max-hp (exact->inexact hp)
          'shield 0.0 'shields 0.0 'max-shield 0.0 'max-shields 0.0
          'build-progress 1.0 'display-type 1 'snapshot? #f))

(define (synthesize-bdg-state-inputs race scenario frame idx)
  (define sec (/ (exact->inexact frame) SC2-FASTER-FPS))
  (define curve-sec (min PRO-SCENARIO-GRID-MAX-SEC sec))
  (define enemy-race (bdg-enemy-race-for race idx))
  (define matchup (pro-scenario-matchup-key race enemy-race))
  (define late-extra-sec (max 0.0 (- sec PRO-SCENARIO-GRID-MAX-SEC)))

  (define base-est0 (pro-scenario-expected-bases-at matchup scenario curve-sec))
  (define active-bases
    (min 6 (max 1 (exact-round (+ base-est0 (* (/ late-extra-sec 220.0)
                                               (if (eq? scenario 'one-base-pressure-or-cheese) 0.3 1.0)))))))
  (define workers0 (pro-scenario-workers-at matchup scenario curve-sec))
  (define workers
    (min 84 (max 12 (exact-round (+ workers0 (* (/ late-extra-sec 180.0) 4.0))))))
  (define army-band (pro-scenario-army-supply-band-at matchup scenario curve-sec))
  (define army-sup0 (pro-scenario-band-p50 army-band))
  (define army-sup
    (min 120 (max 0 (exact-round (+ army-sup0 (* (/ late-extra-sec 360.0) 38.0))))))

  ;; Deterministic resource bank cycling across mineral-lean, balanced, gas-tech, and split-map states
  (define bank-mode (modulo (+ idx (case scenario
                                     [(macro-3base) 0]
                                     [(tech-harass-expand) 1]
                                     [(two-base-timing) 2]
                                     [(one-base-pressure-or-cheese) 3]
                                     [else 4]))
                            5))
  (define minerals
    (case bank-mode
      [(0) (+ 180 (* 12 idx))]
      [(1) (+ 95 (* 6 idx))]
      [(2) (+ 340 (* 10 idx))]
      [(3) (+ 130 (* 5 idx))]
      [else (if (>= sec 840.0) 420 (+ 240 (* 8 idx)))]))
  (define gas
    (case bank-mode
      [(0) (if (< sec 150.0) 40 (+ 110 (* 8 idx)))]
      [(1) (if (< sec 120.0) 60 (+ 185 (* 10 idx)))]
      [(2) (if (< sec 140.0) 35 (+ 90 (* 6 idx)))]
      [(3) (+ 50 (* 4 idx))]
      [else (if (>= sec 840.0) 980 (+ 150 (* 9 idx)))]))

  (define ready-b (make-hasheq))
  (define units (make-hasheq))
  (define upgs '())
  (define open-slots (make-hasheq))

  (define gas-cnt (min (* 2 active-bases) (max 0 (exact-floor (/ (- workers 13) 8)))))
  (define gas-w (min workers (* 3 gas-cnt)))
  (define min-w (max 0 (- workers gas-w)))

  (case race
    [(Protoss)
     (hash-set! ready-b 'nexus active-bases)
     (hash-set! ready-b 'pylon (max 1 (quotient (+ workers army-sup) 7)))
     (when (> gas-cnt 0) (hash-set! ready-b 'assimilator gas-cnt))
     (when (>= sec 85.0)
       (hash-set! ready-b 'gateway (min 8 (max 1 (+ 1 (quotient idx 4))))))
     (when (>= sec 135.0) (hash-set! ready-b 'cybernetics-core 1))
     (when (and (>= sec 210.0) (memq scenario '(macro-3base two-base-timing defensive-anti-allin)))
       (hash-set! ready-b 'robotics-facility 1))
     (when (and (>= sec 200.0) (eq? scenario 'tech-harass-expand))
       (hash-set! ready-b 'stargate 1))
     (when (>= sec 260.0) (hash-set! ready-b 'twilight-council 1))
     (when (>= sec 320.0) (hash-set! ready-b 'forge 1))
     (when (>= sec 460.0) (hash-set! ready-b 'robotics-bay 1))
     (when (>= sec 620.0) (hash-set! ready-b 'templar-archive 1))
     (when (>= sec 230.0) (set! upgs (cons 'warp-gate upgs)))
     (when (>= sec 340.0) (set! upgs (cons 'blink upgs)))
     (when (>= sec 450.0) (set! upgs (cons 'charge upgs)))
     (hash-set! units 'probe workers)
     (define stlk-n (quotient army-sup 4))
     (define zlt-n (quotient (max 0 (- army-sup (* 2 stlk-n))) 2))
     (when (> stlk-n 0) (hash-set! units 'stalker stlk-n))
     (when (> zlt-n 0) (hash-set! units 'zealot zlt-n))
     (when (and (>= sec 320.0) (> (hash-ref ready-b 'robotics-facility 0) 0))
       (hash-set! units 'immortal (max 1 (quotient idx 8)))
       (hash-set! units 'observer 1))
     (hash-set! open-slots 'townhall (max 1 (sub1 active-bases)))
     (hash-set! open-slots 'gateway (hash-ref ready-b 'gateway 0))
     (hash-set! open-slots 'robotics-facility (hash-ref ready-b 'robotics-facility 0))
     (hash-set! open-slots 'stargate (hash-ref ready-b 'stargate 0))
     (hash-set! open-slots 'cybernetics-core (hash-ref ready-b 'cybernetics-core 0))
     (hash-set! open-slots 'twilight-council (hash-ref ready-b 'twilight-council 0))
     (hash-set! open-slots 'forge (hash-ref ready-b 'forge 0))
     (hash-set! open-slots 'robotics-bay (hash-ref ready-b 'robotics-bay 0))]

    [(Terran)
     (define oc-cnt (min active-bases (if (>= sec 115.0) active-bases 0)))
     (define cc-cnt (max 0 (- active-bases oc-cnt)))
     (when (> cc-cnt 0) (hash-set! ready-b 'command-center cc-cnt))
     (when (> oc-cnt 0) (hash-set! ready-b 'orbital-command oc-cnt))
     (hash-set! ready-b 'supply-depot (max 1 (quotient (+ workers army-sup) 7)))
     (when (> gas-cnt 0) (hash-set! ready-b 'refinery gas-cnt))
     (when (>= sec 80.0)
       (hash-set! ready-b 'barracks (min 7 (max 1 (+ 1 (quotient idx 5))))))
     (when (>= sec 150.0) (hash-set! ready-b 'barracks-techlab 1))
     (when (>= sec 175.0) (hash-set! ready-b 'factory 1))
     (when (>= sec 230.0)
       (hash-set! ready-b 'starport 1)
       (hash-set! ready-b 'factory-techlab 1))
     (when (>= sec 290.0) (hash-set! ready-b 'engineering-bay 1))
     (when (>= sec 440.0) (hash-set! ready-b 'armory 1))
     (when (>= sec 600.0) (hash-set! ready-b 'ghost-academy 1))
     (when (>= sec 260.0) (set! upgs (cons 'stimpack upgs)))
     (when (>= sec 340.0) (set! upgs (cons 'combat-shield upgs)))
     (hash-set! units 'scv workers)
     (define mar-n (max 0 (quotient army-sup 2)))
     (define mrd-n (quotient (max 0 (- army-sup mar-n)) 2))
     (when (> mar-n 0) (hash-set! units 'marine mar-n))
     (when (> mrd-n 0) (hash-set! units 'marauder mrd-n))
     (when (>= sec 280.0)
       (hash-set! units 'siege-tank (max 1 (quotient idx 9)))
       (hash-set! units 'medivac (max 1 (quotient idx 10))))
     (hash-set! open-slots 'townhall (max 1 (sub1 active-bases)))
     (hash-set! open-slots 'barracks (hash-ref ready-b 'barracks 0))
     (hash-set! open-slots 'barracks-techlab (hash-ref ready-b 'barracks-techlab 0))
     (hash-set! open-slots 'factory (hash-ref ready-b 'factory 0))
     (hash-set! open-slots 'factory-techlab (hash-ref ready-b 'factory-techlab 0))
     (hash-set! open-slots 'starport (hash-ref ready-b 'starport 0))
     (hash-set! open-slots 'engineering-bay (hash-ref ready-b 'engineering-bay 0))
     (hash-set! open-slots 'armory (hash-ref ready-b 'armory 0))]

    [else ;; Zerg
     (cond
       [(>= sec 520.0)
        (hash-set! ready-b 'hive 1)
        (when (> active-bases 1) (hash-set! ready-b 'hatchery (sub1 active-bases)))]
       [(>= sec 250.0)
        (hash-set! ready-b 'lair 1)
        (when (> active-bases 1) (hash-set! ready-b 'hatchery (sub1 active-bases)))]
       [else
        (hash-set! ready-b 'hatchery active-bases)])
     (when (> gas-cnt 0) (hash-set! ready-b 'extractor gas-cnt))
     (when (>= sec 75.0) (hash-set! ready-b 'spawning-pool 1))
     (when (and (>= sec 165.0) (not (eq? scenario 'tech-harass-expand)))
       (hash-set! ready-b 'roach-warren 1))
     (when (and (>= sec 195.0) (eq? scenario 'one-base-pressure-or-cheese))
       (hash-set! ready-b 'baneling-nest 1))
     (when (>= sec 310.0)
       (if (eq? scenario 'tech-harass-expand)
           (hash-set! ready-b 'spire 1)
           (hash-set! ready-b 'hydralisk-den 1)))
     (when (>= sec 360.0) (hash-set! ready-b 'evolution-chamber 1))
     (when (>= sec 460.0) (hash-set! ready-b 'infestation-pit 1))
     (when (>= sec 620.0) (hash-set! ready-b 'lurker-den 1))
     (when (>= sec 185.0) (set! upgs (cons 'metabolic-boost upgs)))
     (when (>= sec 330.0) (set! upgs (cons 'glial-reconstitution upgs)))
     (hash-set! units 'drone workers)
     (hash-set! units 'overlord (max 2 (quotient (+ workers army-sup 14) 8)))
     (hash-set! units 'queen (min 5 active-bases))
     (define rch-n (quotient army-sup 3))
     (define lng-n (max 0 (- army-sup (* 2 rch-n))))
     (when (> rch-n 0) (hash-set! units 'roach rch-n))
     (when (> lng-n 0) (hash-set! units 'zergling lng-n))
     (hash-set! open-slots 'larva (max 3 (* 3 active-bases)))
     (hash-set! open-slots 'townhall (max 1 (sub1 active-bases)))
     (hash-set! open-slots 'spawning-pool (hash-ref ready-b 'spawning-pool 0))
     (hash-set! open-slots 'roach-warren (hash-ref ready-b 'roach-warren 0))
     (hash-set! open-slots 'hydralisk-den (hash-ref ready-b 'hydralisk-den 0))
     (hash-set! open-slots 'spire (hash-ref ready-b 'spire 0))
     (hash-set! open-slots 'evolution-chamber (hash-ref ready-b 'evolution-chamber 0))
     (hash-set! open-slots 'roach rch-n)
     (hash-set! open-slots 'zergling lng-n)])

  (define sup-used (min SC2-MAX-SUPPLY (+ workers army-sup)))
  (define sup-cap (min SC2-MAX-SUPPLY (max 15 (+ sup-used (if (= (modulo idx 7) 0) 2 10)))))
  (define sup-left (max 0 (- sup-cap sup-used)))

  ;; Scenario-specific threat & enemy army context
  (define under-attack?
    (or (and (eq? scenario 'defensive-anti-allin) (>= sec 150.0) (<= sec 480.0))
        (and (eq? scenario 'one-base-pressure-or-cheese) (>= sec 120.0) (<= sec 300.0) (even? idx))))
  (define req-det? (and (eq? scenario 'tech-harass-expand) (>= sec 210.0) (<= sec 420.0)))
  (define req-aa?  (and (eq? scenario 'tech-harass-expand) (>= sec 330.0)))
  (define threat-sup
    (cond
      [(eq? scenario 'defensive-anti-allin) (max 8 (exact-round (* 1.25 army-sup)))]
      [(eq? scenario 'two-base-timing)      (max 4 (exact-round (* 0.90 army-sup)))]
      [(eq? scenario 'one-base-pressure-or-cheese) (max 6 (exact-round (* 1.05 army-sup)))]
      [else                                 (max 0 (exact-round (* 0.75 army-sup)))]))
  (define enemy-u-cnts
    (cond
      [req-det? (hasheq 'dark-templar 2 'stalker 4)]
      [req-aa?  (hasheq 'mutalisk 6 'zergling 10)]
      [else     (case enemy-race
                  [(Terran)  (hasheq 'marine (max 2 (quotient threat-sup 2)) 'siege-tank (quotient idx 8))]
                  [(Zerg)    (hasheq 'roach (max 1 (quotient threat-sup 2)))]
                  [else      (hasheq 'stalker (max 1 (quotient threat-sup 2)))])]))
  (define enemy-b-cnts
    (case enemy-race
      [(Terran) (hasheq 'command-center (max 1 (sub1 active-bases)) 'barracks 3)]
      [(Zerg)   (hasheq 'hatchery active-bases 'spawning-pool 1)]
      [else     (hasheq 'nexus active-bases 'gateway 3)]))

  (define depleting-cnt (if (>= sec 720.0) (min 2 (quotient (- idx 16) 5)) 0))
  (define wstate
    (make-macro-world-state
     #:race race
     #:enemy-race enemy-race
     #:frame frame
     #:minerals minerals
     #:gas gas
     #:supply-used sup-used
     #:supply-cap sup-cap
     #:supply-left sup-left
     #:pending-supply (if (<= sup-left 2) 1 0)
     #:workers workers
     #:active-bases active-bases
     #:gas-harvesters gas-w
     #:mineral-harvesters min-w
     #:ready-building-counts (for/hasheq ([(k v) (in-hash ready-b)] #:when (> v 0)) (values k v))
     #:total-building-counts (for/hasheq ([(k v) (in-hash ready-b)] #:when (> v 0)) (values k v))
     #:unit-counts (for/hasheq ([(k v) (in-hash units)] #:when (> v 0)) (values k v))
     #:researched-upgrades upgs
     #:pending-upgrades '()
     #:open-facility-slots (for/hasheq ([(k v) (in-hash open-slots)]) (values k v))
     #:army-supply army-sup
     #:enemy-threat-supply threat-sup
     #:under-attack? under-attack?
     #:requires-anti-air? req-aa?
     #:requires-detection? req-det?
     #:supply-at-risk? (<= sup-left 2)
     #:peak-supply-reached sup-used
     #:enemy-unit-counts enemy-u-cnts
     #:enemy-building-counts enemy-b-cnts
     #:depleting-bases depleting-cnt
     #:natural-blocked? (and (eq? scenario 'one-base-pressure-or-cheese) (< sec 180.0))))

  ;; Synthesize compact tactical entities for L3 `evaluate-tactical-operation`
  (define th-sym (case race [(Zerg) 'hatchery] [(Terran) 'orbital-command] [else 'nexus]))
  (define ally-bldgs
    (for/list ([bi (in-range (min 3 active-bases))])
      (mk-bdg-ent (+ 500 bi) th-sym (+ 32.5 (* 20.0 bi)) (+ 32.5 (* 2.0 bi)) 1500.0)))
  (define c-sym (case race [(Zerg) 'roach] [(Terran) 'marine] [else 'stalker]))
  (define c-cnt (max 1 (min 14 (quotient (max 2 army-sup) 2))))
  (define ally-combat
    (for/list ([ci (in-range c-cnt)])
      (mk-bdg-ent (+ 100 ci) c-sym (+ 64.0 (* 0.5 ci)) 64.0 100.0)))
  (define e-sym (case enemy-race [(Zerg) 'roach] [(Terran) 'marine] [else 'stalker]))
  (define e-cnt (max 1 (min 14 (quotient (max 2 threat-sup) 2))))
  (define ex (if under-attack? 48.0 (if (= (modulo idx 4) 0) 78.0 138.0)))
  (define ey (if under-attack? 36.0 (if (= (modulo idx 4) 0) 78.0 138.0)))
  (define enemy-combat
    (for/list ([ei (in-range e-cnt)])
      (mk-bdg-ent (+ 200 ei) e-sym (+ ex (* 0.5 ei)) ey 100.0)))
  (define enemy-bldgs (list (mk-bdg-ent 800 'nexus 148.0 148.0 1500.0)))

  (values wstate ally-combat ally-bldgs enemy-combat enemy-bldgs upgs sup-used under-attack?))

(define (evaluate-bdg-state race scenario frame idx #:perturber [perturber #f])
  (reset-macro-escrow-tracker!)
  (define-values (wstate ally-combat ally-bldgs enemy-combat enemy-bldgs upgs sup-used under-attack?)
    (synthesize-bdg-state-inputs race scenario frame idx))
  (define dec (step-priority-macro-brain wstate))
  (define psched (macro-brain-decision-priority-schedule dec))
  (define dtrace
    (if (priority-schedule-result? psched)
        (hash-ref (priority-schedule-result-category-utilities psched) 'decision-trace '())
        '()))
  (define sorted-trace
    (sort (filter priority-decision-entry? dtrace)
          <
          #:key priority-decision-entry-rank))
  (define top3-pmb
    (let ([from-trace (map priority-decision-entry-id
                           (take sorted-trace (min 3 (length sorted-trace))))])
      (if (pair? from-trace)
          from-trace
          (let ([sched (macro-brain-decision-scheduled-ids dec)])
            (take sched (min 3 (length sched)))))))
  (define saving-id (macro-brain-decision-saving-for dec))
  (define blocked-escrow-ids
    (for/list ([ent (in-list sorted-trace)]
               #:when (eq? (priority-decision-entry-outcome ent) 'blocked-by-escrow))
      (priority-decision-entry-id ent)))
  (define escrow-locked
    (remove-duplicates
     (append (if (eq? saving-id 'none) '() (list saving-id))
             blocked-escrow-ids)
     eq?))
  (define gplan (macro-brain-decision-game-plan dec))
  (define worker-cap
    (if (macro-game-plan? gplan)
        (macro-game-plan-worker-target-cap gplan)
        0))

  (define fp
    (build-frame-perception
     frame ally-combat ally-bldgs enemy-combat enemy-bldgs
     #:supply-used sup-used
     #:supply-cap SC2-MAX-SUPPLY
     #:race race))
  (define op-plan
    (evaluate-tactical-operation
     #:frame frame
     #:race race
     #:live-obs? #t
     #:combat-units ally-combat
     #:enemy-units enemy-combat
     #:ally-buildings ally-bldgs
     #:enemy-buildings enemy-bldgs
     #:base-x 32.5 #:base-y 32.5
     #:nat-x 52.5 #:nat-y 34.5
     #:enemy-x 148.0 #:enemy-y 148.0
     #:ally-upgrades upgs
     #:supply-used sup-used
     #:under-home-attack? under-attack?
     #:perception fp))
  (define l3-posture (tactical-op-plan-op-mode op-plan))

  (define base-entry
    (bdg-entry race scenario frame top3-pmb escrow-locked l3-posture worker-cap))
  (if (procedure? perturber)
      (perturber base-entry)
      base-entry))

;; =============================================================================
;; 3. Parallel 3-Place Fingerprint Computation & Baseline Serialization
;; =============================================================================

(define (bdg-place-worker pch)
  (with-handlers ([exn:fail?
                   (lambda (e)
                     (place-channel-put pch (cons 'error (exn-message e))))])
    (match-define (list race scenarios frames) (place-channel-get pch))
    (define entries
      (for*/list ([scen (in-list scenarios)]
                  [(fr idx) (in-indexed (in-list frames))])
        (evaluate-bdg-state race scen fr idx)))
    (place-channel-put pch entries)))

(define (compute-behavioral-fingerprint
         #:races [races BDG-RACES]
         #:perturber [perturber #f]
         #:parallel? [parallel? #t])
  (define frames (bdg-time-checkpoints-frames))
  (if (and parallel?
           (not perturber)
           (place-enabled?)
           (>= (length races) 2))
      (let* ([places
              (for/list ([r (in-list races)])
                (define p (dynamic-place BDG-SELF-MODULE-PATH 'bdg-place-worker))
                (place-channel-put p (list r BDG-SCENARIOS frames))
                p)]
             [per-race-lists
              (for/list ([p (in-list places)])
                (define res (place-channel-get p))
                (place-wait p)
                (when (and (pair? res) (eq? (car res) 'error))
                  (error 'compute-behavioral-fingerprint "Place worker error: ~a" (cdr res)))
                res)])
        (apply append per-race-lists))
      (for*/list ([r (in-list races)]
                  [scen (in-list BDG-SCENARIOS)]
                  [(fr idx) (in-indexed (in-list frames))])
        (evaluate-bdg-state r scen fr idx #:perturber perturber))))

(define (bdg-entry->sexp e)
  (list (list (bdg-entry-race e) (bdg-entry-scenario e) (bdg-entry-frame e))
        (list (bdg-entry-top3-pmb-ids e)
              (bdg-entry-escrow-locked-ids e)
              (bdg-entry-l3-posture e)
              (bdg-entry-worker-cap e))))

(define (sexp->bdg-entry s)
  (match s
    [(list (list race scen frame)
           (list top3 escrow posture wcap))
     (bdg-entry race scen frame top3 escrow posture wcap)]
    [_ (error 'sexp->bdg-entry "Malformed behavioral baseline entry: ~s" s)]))

(define (write-behavioral-baseline! out-path
                                    #:perturber [perturber #f]
                                    #:parallel? [parallel? #t])
  (define t0 (current-inexact-monotonic-milliseconds))
  (define entries (compute-behavioral-fingerprint #:perturber perturber #:parallel? parallel?))
  (define payload
    (list 'mothman-behavioral-baseline-v1
          (cons 'state-count (length entries))
          (cons 'entries (map bdg-entry->sexp entries))))
  (define parent (path-only out-path))
  (when parent (make-directory* parent))
  (call-with-output-file out-path
    (lambda (port)
      (fprintf port ";; Deterministic 450-State Behavioral Fingerprint Baseline\n")
      (pretty-write payload port))
    #:exists 'replace)
  (values entries (- (current-inexact-monotonic-milliseconds) t0)))

(define (read-behavioral-baseline in-path)
  (unless (file-exists? in-path)
    (error 'read-behavioral-baseline "Baseline file does not exist: ~a" in-path))
  (define raw (call-with-input-file in-path read))
  (match raw
    [(list 'mothman-behavioral-baseline-v1
           (cons 'state-count _cnt)
           (cons 'entries raw-entries))
     (map sexp->bdg-entry raw-entries)]
    [_ (error 'read-behavioral-baseline "Unrecognized behavioral baseline format in ~a" in-path)]))

;; =============================================================================
;; 4. Cross-Race Behavioral Drift Comparison & Matrix Formatter
;; =============================================================================

(define (check-behavioral-baseline baseline-or-path
                                   #:expect-races [expect-races '()]
                                   #:max-unexpected-drift [max-unexpected-drift 0.0]
                                   #:perturber [perturber #f]
                                   #:parallel? [parallel? #t])
  (define t0 (current-inexact-monotonic-milliseconds))
  (define exp-set (parse-bdg-expect-races expect-races))
  (define base-entries
    (if (list? baseline-or-path)
        baseline-or-path
        (read-behavioral-baseline baseline-or-path)))
  (define cur-entries
    (compute-behavioral-fingerprint #:perturber perturber #:parallel? parallel?))

  (define base-ht
    (for/hash ([e (in-list base-entries)])
      (values (list (bdg-entry-race e) (bdg-entry-scenario e) (bdg-entry-frame e)) e)))

  (define race-drifts
    (for/list ([r (in-list BDG-RACES)])
      (define r-cur (filter (lambda (e) (eq? (bdg-entry-race e) r)) cur-entries))
      (define tot (max 1 (length r-cur)))
      (define chg-any 0)
      (define chg-pmb 0)
      (define chg-esc 0)
      (define chg-pos 0)
      (define chg-wcap 0)
      (define samples '())
      (for ([ce (in-list r-cur)])
        (define key (list (bdg-entry-race ce) (bdg-entry-scenario ce) (bdg-entry-frame ce)))
        (define be (hash-ref base-ht key #f))
        (cond
          [(not be)
           (set! chg-any (add1 chg-any))
           (when (< (length samples) 5)
             (set! samples (cons (format "~a/~a@f=~a missing in baseline" r (bdg-entry-scenario ce) (bdg-entry-frame ce)) samples)))]
          [else
           (define d-pmb? (not (equal? (bdg-entry-top3-pmb-ids be) (bdg-entry-top3-pmb-ids ce))))
           (define d-esc? (not (equal? (bdg-entry-escrow-locked-ids be) (bdg-entry-escrow-locked-ids ce))))
           (define d-pos? (not (equal? (bdg-entry-l3-posture be) (bdg-entry-l3-posture ce))))
           (define d-wcp? (not (equal? (bdg-entry-worker-cap be) (bdg-entry-worker-cap ce))))
           (when d-pmb? (set! chg-pmb (add1 chg-pmb)))
           (when d-esc? (set! chg-esc (add1 chg-esc)))
           (when d-pos? (set! chg-pos (add1 chg-pos)))
           (when d-wcp? (set! chg-wcap (add1 chg-wcap)))
           (when (or d-pmb? d-esc? d-pos? d-wcp?)
             (set! chg-any (add1 chg-any))
             (when (< (length samples) 5)
               (set! samples
                     (cons (format "~a/~a@f=~a: base=(~a ~a ~a ~a) -> cur=(~a ~a ~a ~a)"
                                   r (bdg-entry-scenario ce) (bdg-entry-frame ce)
                                   (bdg-entry-top3-pmb-ids be) (bdg-entry-escrow-locked-ids be)
                                   (bdg-entry-l3-posture be) (bdg-entry-worker-cap be)
                                   (bdg-entry-top3-pmb-ids ce) (bdg-entry-escrow-locked-ids ce)
                                   (bdg-entry-l3-posture ce) (bdg-entry-worker-cap ce))
                           samples))))]))
      (define drift-ratio (/ (exact->inexact chg-any) (exact->inexact tot)))
      (bdg-race-drift
       r
       (not (not (memq r exp-set)))
       (length r-cur)
       chg-any
       chg-pmb
       chg-esc
       chg-pos
       chg-wcap
       drift-ratio
       (reverse samples))))

  ;; Support both fraction (e.g. 0.02) and percent if > 1.0 (e.g. 2.0 -> 0.02)
  (define max-frac
    (let ([v (exact->inexact max-unexpected-drift)])
      (if (> v 1.0) (/ v 100.0) (max 0.0 v))))

  (define failures
    (apply append
           (for/list ([rd (in-list race-drifts)])
             (if (and (not (bdg-race-drift-expected? rd))
                      (> (bdg-race-drift-state-drift-ratio rd) max-frac))
                 (cons (format "[UNEXPECTED-DRIFT] ~a changed ~a/~a states (~a% > max ~a%)"
                               (bdg-race-drift-race rd)
                               (bdg-race-drift-changed-states rd)
                               (bdg-race-drift-total-states rd)
                               (~r (* 100.0 (bdg-race-drift-state-drift-ratio rd)) #:precision '(= 1))
                               (~r (* 100.0 max-frac) #:precision '(= 1)))
                       (bdg-race-drift-sample-diffs rd))
                 '()))))

  (define elapsed (- (current-inexact-monotonic-milliseconds) t0))
  (bdg-check-report
   (null? failures)
   elapsed
   (length cur-entries)
   exp-set
   max-frac
   race-drifts
   failures))

(define (pct-str num den)
  (if (<= den 0)
      "  0.0%"
      (~a (~r (* 100.0 (/ (exact->inexact num) (exact->inexact den))) #:precision '(= 1))
          "%"
          #:min-width 6
          #:align 'right)))

(define (format-bdg-check-report rep)
  (define out (open-output-string))
  (define ok? (bdg-check-report-passed? rep))
  (fprintf out "=== GATE 1.5 BEHAVIORAL DIFF & CROSS-RACE DRIFT GATE: ~a (~a states, ~a ms) ===\n"
           (if ok? "PASS" "FAIL")
           (bdg-check-report-total-states rep)
           (exact-round (bdg-check-report-elapsed-ms rep)))
  (fprintf out "  expect-races: ~a | max-unexpected-drift: ~a%\n\n"
           (if (null? (bdg-check-report-expect-races rep))
               "none"
               (string-join (map symbol->string (bdg-check-report-expect-races rep)) ","))
           (~r (* 100.0 (bdg-check-report-max-unexpected-drift rep)) #:precision '(= 1)))
  (fprintf out "  Race     | Expected | top3-pmb | escrow   | posture  | work-cap | any-state\n")
  (fprintf out "  ---------+----------+----------+----------+----------+----------+----------\n")
  (for ([rd (in-list (bdg-check-report-race-drifts rep))])
    (define n (bdg-race-drift-total-states rd))
    (fprintf out "  ~a | ~a | ~a   | ~a   | ~a   | ~a   | ~a (~a/~a)\n"
             (~a (bdg-race-drift-race rd) #:min-width 8)
             (~a (if (bdg-race-drift-expected? rd) "yes" "no") #:min-width 8)
             (pct-str (bdg-race-drift-top3-pmb-changed rd) n)
             (pct-str (bdg-race-drift-escrow-locked-changed rd) n)
             (pct-str (bdg-race-drift-l3-posture-changed rd) n)
             (pct-str (bdg-race-drift-worker-cap-changed rd) n)
             (pct-str (bdg-race-drift-changed-states rd) n)
             (bdg-race-drift-changed-states rd)
             n))
  (unless (null? (bdg-check-report-failure-reasons rep))
    (fprintf out "\nCollateral Drift Violations:\n")
    (for ([msg (in-list (bdg-check-report-failure-reasons rep))])
      (fprintf out "  - ~a\n" msg)))
  (get-output-string out))

(define (bdg-check-report->jsexpr rep)
  (hasheq
   'passed (bdg-check-report-passed? rep)
   'elapsed_ms (exact-round (bdg-check-report-elapsed-ms rep))
   'total_states (bdg-check-report-total-states rep)
   'expect_races (map symbol->string (bdg-check-report-expect-races rep))
   'max_unexpected_drift (bdg-check-report-max-unexpected-drift rep)
   'failures (bdg-check-report-failure-reasons rep)
   'races
   (for/list ([rd (in-list (bdg-check-report-race-drifts rep))])
     (define n (max 1 (bdg-race-drift-total-states rd)))
     (hasheq
      'race (symbol->string (bdg-race-drift-race rd))
      'expected (bdg-race-drift-expected? rd)
      'total_states (bdg-race-drift-total-states rd)
      'changed_states (bdg-race-drift-changed-states rd)
      'state_drift_ratio (bdg-race-drift-state-drift-ratio rd)
      'top3_pmb_pct (/ (round (* 1000.0 (/ (bdg-race-drift-top3-pmb-changed rd) n))) 10.0)
      'escrow_locked_pct (/ (round (* 1000.0 (/ (bdg-race-drift-escrow-locked-changed rd) n))) 10.0)
      'l3_posture_pct (/ (round (* 1000.0 (/ (bdg-race-drift-l3-posture-changed rd) n))) 10.0)
      'worker_cap_pct (/ (round (* 1000.0 (/ (bdg-race-drift-worker-cap-changed rd) n))) 10.0)))))

;; =============================================================================
;; 5. CLI Entrypoint (`(module+ main ...)`)
;; =============================================================================

(module+ main
  (define write-path #f)
  (define check-path #f)
  (define expect-races-str "")
  (define max-drift-num 0.0)
  (define json-out #f)
  (define sequential? #f)

  (command-line
   #:program "behavioral-diff-gate.rkt"
   #:once-each
   [("--write-baseline") p "Write 450-state deterministic fingerprint to <path.sexp>"
                         (set! write-path p)]
   [("--check-baseline") p "Compare current code against baseline <path.sexp>"
                         (set! check-path p)]
   [("--expect-races") r "Comma-separated races allowed to change (e.g. P,T,Z or Z)"
                       (set! expect-races-str r)]
   [("--max-unexpected-drift") d "Max allowed state-drift fraction on unexpected races (default: 0.0)"
                               (let ([n (string->number d)])
                                 (unless (real? n)
                                   (eprintf "Invalid --max-unexpected-drift value: ~a\n" d)
                                   (exit 2))
                                 (set! max-drift-num (exact->inexact n)))]
   [("--json") jp "Optional JSON report output path"
               (set! json-out jp)]
   [("--sequential") "Disable parallel places"
                     (set! sequential? #t)])

  (when (and (not write-path) (not check-path))
    (eprintf "Usage: racket tools/behavioral-diff-gate.rkt --write-baseline <path.sexp> | --check-baseline <path.sexp> [--expect-races P,T,Z] [--max-unexpected-drift 0.0]\n")
    (exit 2))

  (when write-path
    (define-values (entries elapsed)
      (write-behavioral-baseline! write-path #:parallel? (not sequential?)))
    (printf "[behavioral-diff-gate] Wrote ~a deterministic state fingerprints to ~a (~a ms)\n"
            (length entries) write-path (exact-round elapsed)))

  (when check-path
    (define rep
      (check-behavioral-baseline
       check-path
       #:expect-races expect-races-str
       #:max-unexpected-drift max-drift-num
       #:parallel? (not sequential?)))
    (display (format-bdg-check-report rep))
    (when json-out
      (define jparent (path-only json-out))
      (when jparent (make-directory* jparent))
      (call-with-output-file json-out
        (lambda (port) (write-json (bdg-check-report->jsexpr rep) port))
        #:exists 'replace))
    (unless (bdg-check-report-passed? rep)
      (exit 1))))
