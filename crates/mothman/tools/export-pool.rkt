#lang racket/base

(require json
         racket/match
         "../../../builds/cheese/zvp-12pool-ling-flood.rkt"
         "../../../builds/schema.rkt"
         (only-in "../../../lib/sc2-game-constants.rkt" SC2-SECONDS->FRAMES))

(define (incompatible section value)
  (raise-arguments-error 'export-pool
                         "unsupported ZvP 12 Pool definition"
                         "section" section
                         "value" value))

(define (positive-u32? value)
  (and (exact-positive-integer? value) (<= value #xffffffff)))

(define (seconds->tick section seconds)
  (unless (and (real? seconds) (<= 0 seconds #xffffffff))
    (incompatible section seconds))
  (define ticks (SC2-SECONDS->FRAMES seconds))
  (unless (positive-u32? ticks)
    (incompatible section seconds))
  ticks)

(define (step-fields step)
  (match step
    [(bo-step _ kind unit count basis trigger _ _ (bo-directives #f 0 #f 'auto #f parallel?))
     (define when
       (match trigger
         [(bo-trigger 'supply (? positive-u32? supply) #f #f) supply]
         [(bo-trigger 'milestone-ready (? zero?) 'spawning-pool #f) 'pool-ready]
         [_ (incompatible 'step-trigger trigger)]))
     (list kind unit count basis when parallel?)]
    [_ (incompatible 'step step)]))

(define (export-pool build)
  (match-define (bo-playbook 'zvp-12pool-ling-flood 'ZvP 'Zerg _ 'one-base-all-in _
                            steps energy branches handoff cheese)
    build)
  (define fields (map step-fields steps))
  (match-define
    (list (list 'build 'spawning-pool 1 'live-or-in-progress pool #f)
          (list 'train 'overlord 2 'live-or-in-progress overlord #f)
          (list 'train 'zergling (? positive-u32? first-lings) 'produced-or-retire 'pool-ready #t)
          (list 'expand 'hatchery 2 'live-or-in-progress 'pool-ready #f)
          (list 'build 'extractor 1 'live-or-in-progress gas #f)
          (list 'train 'queen 1 'live-or-in-progress queen #f)
          (list 'research 'metabolic-boost 1 'live-or-in-progress speed #f)
          (list 'train 'zergling (? positive-u32? total-lings) 'produced-or-retire speed #f))
    fields)
  (match-define
    (list (bo-branch-rule '(enemy-worker-rush?) 'abort-to-handoff #f 'defend-worker-rush)
          (bo-branch-rule '(enemy-cannon-rush?) 'abort-to-handoff #f 'defend-rush)
          (bo-branch-rule (list 'and (list 'time>= unsafe-sec) '(not (natural-safe?)))
                          'abort-to-handoff #f 'defend-rush)
          (bo-branch-rule (list 'and (list 'time>= rush-sec) '(enemy-rush-detected?))
                          'abort-to-handoff #f 'defend-rush))
    branches)
  (match-define
    (bo-cheese-meta (? positive-u32? worker-cap) 2 'none (? zero?) 0 '()
                    hit-trigger 0 fallback-sec 'ZvP-16-HATCH-ROACH-HYDRA)
    cheese)
  (match-define
    (hash-table ('key-unit-req 'zergling) ('key-upgrade-req #f)
                ('min-combat-supply (? real? launch-supply)) ('min-sec launch-sec))
    hit-trigger)
  (define launch-halves (* 2 launch-supply))
  (unless (and (integer? launch-halves) (<= 1 launch-halves #xffffffff))
    (incompatible 'launch-supply launch-supply))
  (unless (and (eq? 'inject-first-then-creep (bo-energy-hints-queen-policy energy))
               (equal? '(all-steps-started?) (bo-handoff-spec-at-sexp handoff))
               (equal? worker-cap (bo-handoff-spec-worker-cap handoff))
               (equal? 2 (bo-handoff-spec-max-bases handoff))
               (= fallback-sec (bo-handoff-spec-worker-cap-release-sec handoff)))
    (incompatible 'handoff handoff))
  (hasheq 'pool_supply pool
          'overlord_supply overlord
          'first_lings first-lings
          'gas_supply gas
          'queen_supply queen
          'speed_supply speed
          'total_lings total-lings
          'worker_cap worker-cap
          'launch_halves (inexact->exact launch-halves)
          'launch_tick (seconds->tick 'launch launch-sec)
          'unsafe_tick (seconds->tick 'unsafe unsafe-sec)
          'rush_tick (seconds->tick 'rush rush-sec)
          'fallback_tick (seconds->tick 'fallback fallback-sec)))

(write-json (export-pool zvp-12pool-ling-flood))
(newline)
