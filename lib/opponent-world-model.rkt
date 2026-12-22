#lang racket/base

;; =============================================================================
;; Holistic Constraint-Narrowing Opponent World Model (`lib/opponent-world-model.rkt`)
;;
;; Models what a rational StarCraft II opponent *could* have across all 6 dimensions:
;;   1. Bases & Expansion Pad Sightings (`Confirmed-Base` | `Confirmed-Empty(t)` | `Unscouted`)
;;   2. Geysers, Gas Timings & Exact Vespene Depletion Anchors (`2250 - vespene_contents`)
;;   3. Worker Trajectory & Cumulative Resource Integral (`M_cum(t), G_cum(t)`) -- without
;;      needing to see enemy workers mining!
;;   4. Tech & Upgrade DAG Closure (observed buildings/units/spells + weapon/armor/shield
;;      upgrade levels + active structure research, persisted across fog until destroyed)
;;   5. Production Throughput & Happy-Path Deviation Meta:
;;      - Macroing/expanding along the pro happy path is the default.
;;      - Stopping expansions (`B_opp < B*_happy(t)`) means the opponent is deliberately
;;        funneling saved TownHall + worker resources + ongoing income into Army/Tech
;;        (never plan for "opponent is just bad"; if they are bad, playing sound defense +
;;        our own macro game wins automatically).
;;      - Unaccounted minerals/gas (`M_cum - SunkCosts`, `G_cum - SunkCosts`) are treated
;;        as potentially threatening unseen Army/Tech narrowed by gas ratio & tech DAG.
;;   6. Persistent Tag Registry & Spatio-Temporal Reachability Cones + Free-Summon Split
;;      (`locust`, `broodling`, `auto-turret`, `hallucination`, `changeling` separated from
;;      standing army value so temporary summons trigger lifespan kiting + cooldown punish).
;; =============================================================================

(require racket/list
         racket/math
         racket/flonum
         racket/set
         racket/string
         "sc2-game-constants.rkt"
         (only-in "perception/frame-perception.rkt"
                  frame-perception? fp-scan-side fp-scan-radius
                  fp-graviton-beam? fp-psi-storm?
                  frame-perception-enemy-near-th-38?
                  fp-ally-army-supply
                  fp-ally-combat-centroid
                  fp-enemy-count)
         (only-in "pro-corpus-data.rkt"
                  lookup-pro-matchup-curve
                  pro-matchup-curve-nat-sec
                  pro-matchup-curve-third-sec
                  pro-matchup-curve-tech1-sec
                  pro-scenario-matchup-key
                  infer-owm-scenario-weights
                  select-committed-scenario-regime
                  owm-detect-scenario-anomaly)
         (only-in "sc2-tech-graph.rkt"
                  lookup-sc2-tech-node sc2-tech-node-build-frames
                  SC2-TRANSITION-GRAPH sc2-transition-edge-build-frames
                  tracker-unit-str->canonical-sym
                  sc2-entity-incremental-cost
                  sc2-entity-cumulative-cost
                  sc2-foundation-consumes-worker?
                  sc2-is-morph-cocoon?
                  sc2-is-true-free-summon?
                  sc2-same-identity-family?
                  sc2-obs-entity
                  sc2-obs-entity-tag
                  sc2-obs-entity-sym
                  sc2-obs-entity-x
                  sc2-obs-entity-y
                  sc2-obs-entity-build-progress
                  sc2-obs-entity-min-cost
                  sc2-obs-entity-gas-cost
                  sc2-matched-transition-kind
                  sc2-matched-transition-out-entity
                  sc2-matched-transition-carried-min
                  sc2-matched-transition-carried-gas
                  sc2-matched-transition-worker-delta
                  sc2-matched-transition-cancel-fee-min
                  match-sc2-state-transitions)
         "neural/owm-training-frame.rkt"
         (only-in "neural/owm-state-net.rkt"
                  make-owm-obs-features
                  compute-causal-physics-unaccounted
                  evaluate-owm-state-net-flvec
                  owm-obs-features->flvector
                  owm-state-prediction
                  owm-state-prediction?
                  owm-state-prediction-workers
                  owm-state-prediction-bases
                  owm-state-prediction-gases
                  owm-state-prediction-army-val-p50
                  owm-state-prediction-army-val-p80
                  owm-state-prediction-army-val-unweighted-p50
                  owm-state-prediction-upgrades
                  owm-state-prediction-clade-shares))

(provide (struct-out tracked-enemy-unit)
         (struct-out tracked-enemy-bldg)
         (struct-out pad-belief-entry)
         (struct-out opponent-world-summary)
         (struct-out opponent-world-model)
         opponent-world-summary-enemy-workers-near-us
         opponent-world-summary-early-worker-rush-active?
         opponent-world-summary-rush-posterior-floor
         owm-home-prod-count
         owm-natural-verified-empty?
         owm-early-two-rax-gas?
         owm-home-tech-count
         owm-scouted-enemy-main?
         owm-early-pool-latched?
         owm-enemy-1base-double-gas?
         owm-inferred-proxy-rush-floor
         owm-next-stale-ring-pad
         owm-stale-ring-pad-count
         owm-expansion-ring-pad-entries
         owm-confirmed-enemy-base-pts
         owm-enemy-turtle-breakdown
         owm-estimated-enemy-bases
         owm-estimated-enemy-gases
         owm-estimated-min-rate
         owm-estimated-gas-rate
         owm-belief-telemetry-snapshot
         (struct-out owm-control-signals)
         owm-build-control-signals
         owm-signals-enemy-air-share
         owm-signals-capital-air-share
         owm-calibrated-upgrades
         owm-planning-upgrades
         owm-calibrated-unit-counts
         owm-recent-unit-peak-count
         owm-hidden-siege-tanks
         owm-recent-hidden-contacts
         owm-reported-death?
         owm-tech-posterior-entropy
         owm-offensive-map-pin?
         owm-scenario-weights
         owm-scenario-anomaly
         owm-committed-scenario-regime
         owm-enemy-remaining-mining-value
         owm-economic-horizon-ratio
         owm-anti-counter-t3-recommendation
         owm-epistemic-fog-uncertainty
         owm-upper-quantile-fog-army-value
         owm-enemy-production-staleness-sec
         owm-real-phoenix-verified?
         owm-capital-and-siege-breakdown
         owm-causal-timing-residuals
         owm-forward-threat-etas
         owm-timing-branch-posteriors
         owm-observed-clade-shares
         owm-calibrated-clade-shares
         owm-or-fp-enemy-count
         owm-bilateral-attrition
         owm-learned-state-prediction
         integrate-opponent-economy/rates
         make-opponent-world-model
         reset-opponent-world-model!
         free-summon-unit-sym?
         happy-path-expected-bases
         apply-worker-rush-posterior-floor
         step-opponent-world-model!)

;; -----------------------------------------------------------------------------
;; 1. Core Data Structures
;; -----------------------------------------------------------------------------

(struct tracked-enemy-unit
  (tag
   type
   x
   y
   hp
   last-seen-frame
   speed-tps
   supply
   min-cost
   gas-cost)
  #:transparent)

(struct tracked-enemy-bldg
  (tag
   type
   canon-type
   x
   y
   hp
   build-progress
   start-frame
   ready-frame
   vespene-contents
   active?
   is-proxy?
   last-seen-frame
   min-cost
   gas-cost)
  #:transparent)

(struct pad-belief-entry
  (label               ; 'enemy-main | 'enemy-natural | 'enemy-third | 'enemy-fourth
   x
   y
   state               ; 'confirmed-base | 'confirmed-empty | 'unscouted
   base-tag            ; integer or #f
   last-cleared-frame  ; integer (-9999 if never cleared)
   last-seen-frame)    ; integer (-9999 if never seen)
  #:mutable
  #:transparent)

(struct opponent-world-summary
  (frame
   enemy-race
   confirmed-bases
   confirmed-geysers
   happy-expected-bases
   estimated-workers
   workers-killed
   stopped-expanding?
   unscouted-expansion-ambiguity?
   confirmed-early-greed?
   urgent-scout-pad              ; (cons x y) or #f
   cum-minerals-mined
   cum-gas-mined
   sunk-econ-min
   sunk-tech-min
   sunk-tech-gas
   destroyed-min
   destroyed-gas
   known-army-supply
   known-army-value
   unaccounted-minerals
   unaccounted-gas
   believed-total-army-supply
   believed-total-army-value
   imminent-reachable-supply
   production-facility-count
   hidden-gas-tech-risk?
   requires-anti-air?
   requires-detection?
   locust-wave-active?
   swarm-host-cooldown-window?
   active-summon-count
   enemy-siege-or-turtle-count
   known-unit-counts             ; immutable hasheq: sym -> count
   known-bldg-counts)            ; immutable hasheq: canon-sym -> count
  #:transparent)

;; L48-WR: ABI-preserving weak side-tables for early worker-rush tracking
;; (keeps `opponent-world-summary` at 35 fields and `opponent-world-model` unchanged
;; so existing compiled `.zo` dependents never suffer struct-arity linklet mismatches!).
(define owm-summary-worker-rush-table (make-weak-hasheq))
(define owm-last-worker-rush-frame-table (make-weak-hasheq))

;; L85 Gap B: ABI-preserving weak side-tables for remembered enemy main-scout,
;; home prod/tech counts, early-pool latch, 1-base double-gas, and inferred proxy rush floor.
;; Vector layout: #(home-prod-cnt home-tech-cnt scouted-main? early-pool-latched?
;;                  enemy-1base-double-gas? inferred-proxy-rush-floor)
(define owm-proxy-state-table (make-weak-hasheq))
(define owm-summary-proxy-state-table (make-weak-hasheq))

(define (owm-proxy-state-vec x)
  (cond
    [(opponent-world-model? x) (hash-ref owm-proxy-state-table x #f)]
    [(opponent-world-summary? x) (hash-ref owm-summary-proxy-state-table x #f)]
    [else #f]))

;; A sighting in the main cannot establish that the natural is empty.
(define (owm-natural-verified-empty? x)
  (define ring (owm-l86-ring-state x))
  (and ring (hash-ref ring 'natural-verified-empty? #f)))

;; A production tell, never a count of unseen combat units.
(define (owm-early-two-rax-gas? x)
  (define ring (owm-l86-ring-state x))
  (and ring (hash-ref ring 'early-two-rax-gas? #f)))

(define (owm-home-prod-count x)
  (define v (owm-proxy-state-vec x))
  (if (vector? v) (vector-ref v 0) 0))

(define (owm-home-tech-count x)
  (define v (owm-proxy-state-vec x))
  (if (vector? v) (vector-ref v 1) 0))

(define (owm-scouted-enemy-main? x)
  (define v (owm-proxy-state-vec x))
  (and (vector? v) (vector-ref v 2) #t))

(define (owm-early-pool-latched? x)
  (define v (owm-proxy-state-vec x))
  (and (vector? v) (vector-ref v 3) #t))

(define (owm-enemy-1base-double-gas? x)
  (define v (owm-proxy-state-vec x))
  (and (vector? v) (vector-ref v 4) #t))

(define (owm-inferred-proxy-rush-floor x)
  (define v (owm-proxy-state-vec x))
  (define base-fl (if (vector? v) (vector-ref v 5) 0.0))
  (cond
    [(opponent-world-summary? x)
     (max base-fl
          (compute-reaper-rush-posterior-floor
           (opponent-world-summary-known-unit-counts x)
           (opponent-world-summary-frame x)
           #f))]
    [(opponent-world-model? x)
     (define ls (opponent-world-model-last-summary x))
     (if ls
         (max base-fl
              (compute-reaper-rush-posterior-floor
               (opponent-world-summary-known-unit-counts ls)
               (opponent-world-summary-frame ls)
               #f))
         base-fl)]
    [else base-fl]))

;; L86 Track 1: ABI-preserving weak side-tables for full map expansion-ring tracking,
;; confirmed enemy base positions, and static-defense/siege/mine turtle breakdown.
;; Zero changes to the 35-field `opponent-world-summary` struct ABI.
(define DEFAULT-TURTLE-BREAKDOWN
  (hasheq 'static-ground-count 0
          'pf-count 0
          'static-aa-count 0
          'burrow-mine-count 0
          'siege-zone-count 0))

(define (make-l86-ring-state)
  (define ht (make-hasheq))
  (hash-set! ht 'ring-pads '())
  (hash-set! ht 'confirmed-enemy-base-pts '())
  (hash-set! ht 'turtle-breakdown DEFAULT-TURTLE-BREAKDOWN)
  (hash-set! ht 'raw-unit-types (make-hasheqv))
  (hash-set! ht 'deployed-tanks (make-hasheqv))
  (hash-set! ht 'combat-sightings (make-hasheqv))
  (hash-set! ht 'transport-cargo-ht (make-hasheqv))
  (hash-set! ht 'estimated-enemy-bases 1)
  (hash-set! ht 'estimated-enemy-gases 0)
  (hash-set! ht 'min-rate-per-min 0)
  (hash-set! ht 'gas-rate-per-min 0)
  (hash-set! ht 'seen-workers 0)
  (hash-set! ht 'prod-counts (hasheq))
  (hash-set! ht 'combat-unit-counts (hasheq))
  (hash-set! ht 'owm-upgrades '())
  (hash-set! ht 'believed-army-val-unweighted 0)
  (hash-set! ht 'worker-kill-events '())
  (hash-set! ht 'last-recorded-workers-killed 0)
  (hash-set! ht 'recent-comp-weights (make-hasheq))
  (hash-set! ht 'kinematic-anchors (make-hasheqv))
  (hash-set! ht 'kinematic-hits (make-hasheq))
  (hash-set! ht 'unupg-seen-frame (make-hasheq))
  (hash-set! ht 'tech-first-seen-frame (make-hasheq))
  (hash-set! ht 'recent-destroyed-min 0.0) ; physics: initial rolling destroyed mineral envelope
  (hash-set! ht 'recent-destroyed-gas 0.0) ; physics: initial rolling destroyed gas envelope
  (hash-set! ht 'recent-destroyed-last-frame -1) ; physics: uninitialized frame sentinel
  (hash-set! ht 'killed-unit-counts (make-hasheq))
  (hash-set! ht 'destroyed-struct-min 0) ; physics: confirmed destroyed enemy structure minerals
  (hash-set! ht 'destroyed-struct-gas 0) ; physics: confirmed destroyed enemy structure vespene
  (hash-set! ht 'exact-gas-depleted 0) ; physics: exact observed geyser depletion sum(2250 - vespene_contents)
  (hash-set! ht 'any-geyser-vcont-obs? #f)
  (hash-set! ht 'rush-dist-tiles 118.0) ; physics: natural-to-natural rush distance in tiles
  (hash-set! ht 'air-rush-dist-tiles 128.0) ; physics: main-to-main air distance in tiles
  (hash-set! ht 'known-ally-units (make-hasheqv))
  (hash-set! ht 'known-ally-bldgs (make-hasheqv))
  (hash-set! ht 'dead-ally-tags (mutable-seteqv))
  (hash-set! ht 'own-workers-lost 0) ; physics: cumulative permanent friendly worker deaths
  (hash-set! ht 'own-army-val-lost 0) ; physics: cumulative permanent friendly combat/support value lost
  (hash-set! ht 'own-struct-val-lost 0) ; physics: cumulative permanent friendly structure value lost
  (hash-set! ht 'own-loss-events '()) ; physics: sliding timestamped (frame . val) friendly losses
  (hash-set! ht 'enemy-army-val-killed 0) ; physics: cumulative confirmed enemy combat/support value killed
  (hash-set! ht 'enemy-struct-val-destroyed 0) ; physics: cumulative confirmed enemy structure value destroyed
  (hash-set! ht 'enemy-kill-events '()) ; physics: sliding timestamped (frame . val) enemy losses
  (hash-set! ht 'last-attrition-enemy-wk 0) ; physics: last reconciled enemy worker kill count
  (hash-set! ht 'own-recent-60s-lost-val 0) ; physics: rolling 60s (1344f) friendly resource losses
  (hash-set! ht 'enemy-recent-60s-killed-val 0) ; physics: rolling 60s (1344f) confirmed enemy resource losses
  (hash-set! ht 'owm-state-pred #f)
  (hash-set! ht 'owm-net-blend 0.0) ; governor-param: initial 0.0 neural opponent-state blend
  (hash-set! ht 'owm-unseen-decay-mult 1.0) ; physics: initial 1.0 unseen decay multiplier
  (hash-set! ht 'last-home-seen-frame -9999) ; physics: uninitialized enemy home sighting sentinel
  (hash-set! ht 'last-combat-seen-frame -9999) ; physics: uninitialized enemy combat sighting sentinel
  (hash-set! ht 'dt-home-stale-sec 0.0) ; physics: initial enemy home fog staleness in seconds
  (hash-set! ht 'dt-prod-stale-sec 0.0) ; physics: initial enemy production fog staleness in seconds
  (hash-set! ht 'ally-flyer-hp-ht (make-hasheqv))
  (hash-set! ht 'real-phoenix-verified? #f)
  (hash-set! ht 'unverified-lone-phoenix? #f)
  (hash-set! ht 'ever-completed-th-pts '())
  (hash-set! ht 'ghost-nat-cancelled-1base? #f)
  (hash-set! ht 'ghost-decayed-pad-labels '())
  (hash-set! ht 'decayed-ghost-th-pts '())
  (hash-set! ht 'base-worker-obs '())
  ht)

(define owm-l86-ring-state-table (make-weak-hasheq))
(define owm-summary-l86-ring-state-table (make-weak-hasheq))

(define (owm-l86-ring-state x)
  (cond
    [(opponent-world-model? x) (hash-ref owm-l86-ring-state-table x #f)]
    [(opponent-world-summary? x) (hash-ref owm-summary-l86-ring-state-table x #f)]
    [else #f]))

(define (owm-reported-death? model frame tag)
  (define st (owm-l86-ring-state model))
  (and st (equal? frame (hash-ref st 'frame #f))
       (set-member? (hash-ref st 'reported-deaths (seteqv)) tag)))

(define (owm-recent-hidden-contacts model frame)
  (define st (owm-l86-ring-state model))
  (if (and st (equal? frame (hash-ref st 'frame #f)))
      (hash-ref st 'hidden-contacts '())
      '()))

(define CONTACT-DEPTH 12.0) ; physics: one vanguard depth in tiles

(define (mobile-cloak-attacker? sym)
  (and (memq sym '(banshee ghost dark-templar)) #t))

(define (owm-hidden-siege-tanks model)
  (define st (and (opponent-world-model? model) (owm-l86-ring-state model)))
  (if st
      (for/list ([u (in-hash-values (hash-ref st 'deployed-tanks))]
                 #:when (< (hash-ref u 'last-seen-frame) (hash-ref st 'frame)))
        u)
      '()))

;; Decayed recent observed/killed unit peak for `unit-sym` (retains multi-Reaper
;; rush recognition across waves before 5:00 even when earlier waves are killed).
(define (owm-recent-unit-peak-count x unit-sym [max-age-sec 180.0])
  (define st (owm-l86-ring-state x))
  (define rc (and (hash? st) (hash-ref st 'recent-comp-weights #f)))
  (define p (and (hash? rc) (hash-ref rc unit-sym #f)))
  (define killed-ht (and (hash? st) (hash-ref st 'killed-unit-counts #f)))
  (define killed-cnt (if (hash? killed-ht) (hash-ref killed-ht unit-sym 0) 0))
  (define fr
    (cond
      [(opponent-world-summary? x) (opponent-world-summary-frame x)]
      [(opponent-world-model? x)
       (define ls (opponent-world-model-last-summary x))
       (if ls (opponent-world-summary-frame ls) 0)]
      [else 0]))
  (define decayed-peak
    (if (and (pair? p) (real? (car p)) (exact-integer? (cdr p)))
        (let ([age-s (/ (exact->inexact (max 0 (- fr (cdr p)))) 22.4)]) ; physics: 22.4 Faster loops/sec
          (if (<= age-s max-age-sec)
              (inexact->exact (floor (* (max 0.0 (exact->inexact (car p)))
                                        (expt 0.5 (/ age-s 150.0))))) ; physics: 150s fog decay half-life
              0))
        0))
  (max decayed-peak (if (<= fr 6720) killed-cnt 0))) ; pro-data: <= 5:00 early rush retains cumulative killed rushers across waves

(define (extract-pad-xy p)
  (cond
    [(and (hash? p) (real? (hash-ref p 'x #f)) (real? (hash-ref p 'y #f)))
     (values (exact->inexact (hash-ref p 'x)) (exact->inexact (hash-ref p 'y)))]
    [(and (pair? p) (real? (car p)) (real? (cdr p)))
     (values (exact->inexact (car p)) (exact->inexact (cdr p)))]
    [(and (pair? p) (real? (car p)) (pair? (cdr p)) (real? (cadr p)))
     (values (exact->inexact (car p)) (exact->inexact (cadr p)))]
    [(and (vector? p) (>= (vector-length p) 2) (real? (vector-ref p 0)) (real? (vector-ref p 1)))
     (values (exact->inexact (vector-ref p 0)) (exact->inexact (vector-ref p 1)))]
    [else (values #f #f)]))

(define (pad-near-own-base? px py own-base-pts)
  (for/or ([ob (in-list own-base-pts)])
    (define-values (ox oy) (extract-pad-xy ob))
    (and ox oy (< (dist2 px py ox oy) 256.0))))

(define (pad-is-stale? rp frame min-stale)
  (define lv (vector-ref rp 2))
  (or (< lv 0) (>= (- frame lv) min-stale)))

(define (owm-next-stale-ring-pad owm frame
                                 #:own-base-pts [own-base-pts '()]
                                 #:min-stale-frames [min-stale 1344])
  (define st (owm-l86-ring-state owm))
  (define pads (if (hash? st) (hash-ref st 'ring-pads '()) '()))
  (define f (if (exact-integer? frame) frame (if (real? frame) (exact-round frame) 0)))
  (define ms (if (real? min-stale) (max 0 (exact-round min-stale)) 1344))
  (define ob-list (if (list? own-base-pts) own-base-pts '()))
  (define best-rp
    (for/fold ([best #f])
              ([rp (in-list pads)]
               #:when (and (vector? rp)
                           (>= (vector-length rp) 6)
                           (not (pad-near-own-base? (vector-ref rp 0) (vector-ref rp 1) ob-list))
                           (pad-is-stale? rp f ms)))
      (cond
        [(not best) rp]
        [(< (vector-ref rp 2) (vector-ref best 2)) rp]
        [(and (= (vector-ref rp 2) (vector-ref best 2))
              (< (vector-ref rp 5) (vector-ref best 5)))
         rp]
        [else best])))
  (and best-rp (cons (vector-ref best-rp 0) (vector-ref best-rp 1))))

(define (owm-stale-ring-pad-count owm frame
                                  #:own-base-pts [own-base-pts '()]
                                  #:min-stale-frames [min-stale 1344])
  (define st (owm-l86-ring-state owm))
  (define pads (if (hash? st) (hash-ref st 'ring-pads '()) '()))
  (define f (if (exact-integer? frame) frame (if (real? frame) (exact-round frame) 0)))
  (define ms (if (real? min-stale) (max 0 (exact-round min-stale)) 1344))
  (define ob-list (if (list? own-base-pts) own-base-pts '()))
  (for/sum ([rp (in-list pads)])
    (if (and (vector? rp)
             (>= (vector-length rp) 6)
             (not (pad-near-own-base? (vector-ref rp 0) (vector-ref rp 1) ob-list))
             (pad-is-stale? rp f ms))
        1
        0)))

(define (owm-expansion-ring-pad-entries owm)
  (define st (owm-l86-ring-state owm))
  (define pads (if (hash? st) (hash-ref st 'ring-pads '()) '()))
  (for/list ([rp (in-list pads)]
             #:when (and (vector? rp) (>= (vector-length rp) 3)))
    (vector (vector-ref rp 0) (vector-ref rp 1) (vector-ref rp 2))))

(define (owm-confirmed-enemy-base-pts owm)
  (define st (owm-l86-ring-state owm))
  (if (hash? st) (hash-ref st 'confirmed-enemy-base-pts '()) '()))

(define (owm-enemy-turtle-breakdown owm)
  (define st (owm-l86-ring-state owm))
  (if (hash? st) (hash-ref st 'turtle-breakdown DEFAULT-TURTLE-BREAKDOWN) DEFAULT-TURTLE-BREAKDOWN))

(define (owm-estimated-enemy-bases owm)
  (define st (owm-l86-ring-state owm))
  (if (hash? st) (hash-ref st 'estimated-enemy-bases 1) 1))

(define (owm-estimated-enemy-gases owm)
  (define st (owm-l86-ring-state owm))
  (if (hash? st) (hash-ref st 'estimated-enemy-gases 0) 0))

(define (owm-estimated-min-rate owm)
  (define st (owm-l86-ring-state owm))
  (if (hash? st) (hash-ref st 'min-rate-per-min 0) 0))

(define (owm-estimated-gas-rate owm)
  (define st (owm-l86-ring-state owm))
  (if (hash? st) (hash-ref st 'gas-rate-per-min 0) 0))

(define (opponent-world-summary-enemy-workers-near-us s)
  (define rec (and (opponent-world-summary? s) (hash-ref owm-summary-worker-rush-table s #f)))
  (if (vector? rec) (vector-ref rec 0) 0))

(define (opponent-world-summary-early-worker-rush-active? s)
  (define rec (and (opponent-world-summary? s) (hash-ref owm-summary-worker-rush-table s #f)))
  (and (vector? rec) (vector-ref rec 1) #t))

(define (opponent-world-summary-rush-posterior-floor s)
  (define rec (and (opponent-world-summary? s) (hash-ref owm-summary-worker-rush-table s #f)))
  (if (vector? rec) (vector-ref rec 2) 0.0))

(struct opponent-world-model
  (enemy-race
   known-units                   ; mutable hasheqv: tag -> tracked-enemy-unit
   known-bldgs                   ; mutable hasheqv: tag -> tracked-enemy-bldg
   dead-tags                     ; mutable seteqv of confirmed dead tags
   implied-tech-set              ; mutable seteq of implied tech building symbols
   destroyed-tech-set            ; mutable seteq of confirmed destroyed tech symbols
   observed-upgrades-set         ; mutable seteq of inferred/observed upgrade symbols
   max-atk-upg                   ; exact nonnegative integer (0..3)
   max-arm-upg                   ; exact nonnegative integer (0..3)
   max-shd-upg                   ; exact nonnegative integer (0..3)
   confirmed-destroyed-min       ; exact nonnegative integer (units + structures killed)
   confirmed-destroyed-gas       ; exact nonnegative integer
   expired-sunk-min              ; exact nonnegative integer (aged-out unseen units)
   expired-sunk-gas              ; exact nonnegative integer
   workers-killed                ; exact nonnegative integer
   pads                          ; list of pad-belief-entry
   pads-initialized?             ; boolean
   last-locust-wave-frame        ; integer (-9999 if none)
   last-frame                    ; integer
   last-summary)                 ; opponent-world-summary or #f
  #:mutable
  #:transparent)

(define (make-opponent-world-model [enemy-race 'Unknown])
  (define owm
    (opponent-world-model
     enemy-race
     (make-hasheqv)
     (make-hasheqv)
     (mutable-seteqv)
     (mutable-seteq)
     (mutable-seteq)
     (mutable-seteq)
     0 0 0
     0 0
     0 0
     0
     '()
     #f
     -9999
     -1
     #f))
  (hash-set! owm-last-worker-rush-frame-table owm -9999)
  (hash-set! owm-proxy-state-table owm (vector 0 0 #f #f #f 0.0 'none 0.0 -9999))
  (hash-set! owm-l86-ring-state-table owm (make-l86-ring-state))
  owm)

(define (reset-opponent-world-model! owm [enemy-race 'Unknown])
  (set-opponent-world-model-enemy-race! owm enemy-race)
  (hash-clear! (opponent-world-model-known-units owm))
  (hash-clear! (opponent-world-model-known-bldgs owm))
  (set-clear! (opponent-world-model-dead-tags owm))
  (set-clear! (opponent-world-model-implied-tech-set owm))
  (set-clear! (opponent-world-model-destroyed-tech-set owm))
  (set-clear! (opponent-world-model-observed-upgrades-set owm))
  (set-opponent-world-model-max-atk-upg! owm 0)
  (set-opponent-world-model-max-arm-upg! owm 0)
  (set-opponent-world-model-max-shd-upg! owm 0)
  (set-opponent-world-model-confirmed-destroyed-min! owm 0)
  (set-opponent-world-model-confirmed-destroyed-gas! owm 0)
  (set-opponent-world-model-expired-sunk-min! owm 0)
  (set-opponent-world-model-expired-sunk-gas! owm 0)
  (set-opponent-world-model-workers-killed! owm 0)
  (set-opponent-world-model-pads! owm '())
  (set-opponent-world-model-pads-initialized?! owm #f)
  (set-opponent-world-model-last-locust-wave-frame! owm -9999)
  (set-opponent-world-model-last-frame! owm -1)
  (set-opponent-world-model-last-summary! owm #f)
  (hash-set! owm-last-worker-rush-frame-table owm -9999)
  (hash-set! owm-proxy-state-table owm (vector 0 0 #f #f #f 0.0 'none 0.0 -9999))
  (hash-set! owm-l86-ring-state-table owm (make-l86-ring-state))
  owm)

;; Prevents premature rush-posterior decay (e.g. 0.91 -> 0.45 at 137.5s) while >= 4
;; enemy workers remain actively attacking/threatening our base during an early worker rush,
;; AND applies Loop 85 remembered proxy / 1-base double-gas / latched early-pool rush floor.
(define (apply-worker-rush-posterior-floor raw-rush-prob owm-sum)
  (define base-p (if (real? raw-rush-prob) (exact->inexact raw-rush-prob) 0.0))
  (cond
    [(opponent-world-summary? owm-sum)
     (define wr-floor
       (if (opponent-world-summary-early-worker-rush-active? owm-sum)
           (opponent-world-summary-rush-posterior-floor owm-sum)
           0.0))
     (define proxy-floor (owm-inferred-proxy-rush-floor owm-sum))
     (define rp-floor (opponent-world-summary-rush-posterior-floor owm-sum))
     (max base-p wr-floor proxy-floor rp-floor)]
    [(opponent-world-model? owm-sum)
     (max base-p (owm-inferred-proxy-rush-floor owm-sum))]
    [else base-p]))

;; -----------------------------------------------------------------------------
;; 2. Domain Constants: Summons, Speeds, Build Times, DAG Prereqs & Happy Path
;; -----------------------------------------------------------------------------

(define OWM-NEG-SCOUT-NAT-MIN-FRAME        6048) ; pro-data: >= 4:30 (6048f) empty Natural anchors 1-base belief
(define OWM-NEG-SCOUT-THIRD-MIN-FRAME      9408) ; pro-data: >= 7:00 (9408f) empty 3rd anchors <= 2-base belief
(define OWM-NEG-SCOUT-FRESH-FRAMES         2016) ; physics: 90.0s (2016f at 22.4 fps) negative-scout pad-clear freshness
(define OWM-BASE-WORKER-SCOUT-FRESH-FRAMES 1344) ; physics: 60.0s (1344f at 22.4 fps) direct mineral-line worker sighting freshness
(define OWM-BASE-WORKER-SCOUT-MIN-FRAME    4032) ; pro-data: >= 3:00 (4032f) post-opening empty-mineral-line check horizon
(define OWM-RECENT-WIPE-WK-WINDOW-FRAMES   4032) ; physics: 180.0s (4032f at 22.4 fps) rolling heavy worker-kill wipe window
(define OWM-HEAVY-WIPE-WK-MIN              25)   ; pro-data: >= 25 enemy workers killed in 180s confirms economy wipe
(define OWM-CUM-WIPE-WK-MIN                40)   ; pro-data: >= 40 cumulative enemy workers killed with 0 visible confirms wipe
(define OWM-EARLY-T1-RUSH-MAX-FRAME        10752) ; pro-data: < 8:00 (10752f) early single-branch T1 rush horizon
(define OWM-EARLY-T1-RUSH-MIN-UNITS        6)     ; pro-data: >= 6 units in one T1 rush branch confirms dedicated T1 rush
(define OWM-HYPER-MACRO-SCOUTED-BASES-MIN  6)     ; pro-data: >= 6 scouted enemy TownHalls confirms hyper-macro regime
(define OWM-HYPER-MACRO-MAX-BASES          10)    ; pro-data: 10-base hyper-macro base belief ceiling
(define OWM-HYPER-MACRO-MAX-WORKERS        100.0) ; pro-data: 100-worker hyper-macro harvester ceiling

(define FREE-SUMMON-SET
  (hasheq 'locust #t 'locust-mp #t 'locustmp #t 'locust-flying #t 'locust-mp-flying #t
          'locust-precursor #t 'locustmpprecursor #t
          'broodling #t 'broodling-escort #t
          'interceptor #t
          'auto-turret #t 'autoturret #t
          'point-defense-drone #t 'raven-repair-drone #t 'kd8-charge #t
          'changeling #t 'changeling-zealot #t 'changeling-marine #t
          'changeling-marine-shield #t 'changeling-zergling #t 'changeling-zergling-wings #t
          'oracle-stasis-trap #t 'stasis-ward #t 'force-field #t
          'parasitic-bomb-dummy #t 'adept-phase-shift #t 'disruptor-phased #t
          'mule #t 'larva #t 'egg #t 'cocoon #t))

(define ATTRITION-EXCLUDED-SUMMON-SET
  (for/fold ([ht (hasheq 'hallucination #t
                         'creep-tumor #t 'creep-tumor-burrowed #t 'creep-tumor-queen #t)])
            ([k (in-hash-keys FREE-SUMMON-SET)])
    (hash-set ht k #t)))

(define (free-summon-unit-sym? sym)
  (and (not (sc2-is-morph-cocoon? sym))
       (hash-has-key? FREE-SUMMON-SET sym)))

(define (attrition-excluded-sym? sym)
  (and (not (sc2-is-morph-cocoon? sym))
       (or (hash-has-key? ATTRITION-EXCLUDED-SUMMON-SET sym)
           (free-summon-unit-sym? sym))))

(define (attrition-excluded-unit-hash? u utype)
  (and (not (sc2-is-morph-cocoon? utype))
       (or (attrition-excluded-sym? utype)
           (attrition-excluded-sym? (sc2-canonical-unit-sym utype))
           (and (hash? u)
                (or (eq? (hash-ref u 'is-hallucination #f) #t)
                    (eq? (hash-ref u 'hallucination #f) #t)
                    (eq? (hash-ref u 'hallucination? #f) #t)
                    (eq? (hash-ref u 'changeling? #f) #t)
                    (eq? (hash-ref u 'summoned? #f) #t))))))

;; Canonical LotV cumulative `(values min-cost gas-cost)` via `lib/sc2-tech-graph.rkt`
;; (`zergling = 25/0`, `baneling[-cocoon] = 50/25`, `ravager[-cocoon] = 100/100`,
;;  `lurker[-mp-egg] = 150/150`, `brood-lord[-cocoon] = 300/250`,
;;  `overseer/overlord-cocoon = 150/50`, `overlord-transport/transport-overlord-cocoon = 125/25`,
;;  `warp-gate = 150/0`, `archon = 100/300`, `greater-spire = 300/350`).
(define ENTITY-CUM-COST-MEMO-HT (make-hasheq))
(define entity-cost-revision (sc2-current-unit-cost-revision))

(define (entity-cumulative-min-gas sym)
  (define revision (sc2-current-unit-cost-revision))
  (unless (= revision entity-cost-revision)
    (hash-clear! ENTITY-CUM-COST-MEMO-HT)
    (set! entity-cost-revision revision))
  (define cached (and (symbol? sym) (hash-ref ENTITY-CUM-COST-MEMO-HT sym #f)))
  (cond
    [cached (values (car cached) (cdr cached))]
    [else
     (define-values (rm rg)
       (cond
         [(attrition-excluded-sym? sym) (values 0 0)] ; physics: 0 cost for temporary/free summons
         [else
          (define canon (tracker-unit-str->canonical-sym sym))
          (cond
            [(or (attrition-excluded-sym? canon) (sc2-is-true-free-summon? canon))
             (values 0 0)] ; physics: 0 cost for true free summons
            [else
             (define-values (cm cg _unw _w) (sc2-entity-cumulative-cost canon #f))
             (if (> (+ cm cg) 0)
                 (values cm cg)
                 (values (max 0 (sc2-min-cost sym))
                         (max 0 (sc2-gas-cost sym))))])]))
     (when (symbol? sym)
       (hash-set! ENTITY-CUM-COST-MEMO-HT sym (cons rm rg)))
     (values rm rg)]))

(define (entity-cumulative-supply sym)
  (define canon (tracker-unit-str->canonical-sym sym))
  (case canon
    [(baneling-cocoon) 1]          ; physics: 0.5 rounded / 1 supply Baneling cocoon
    [(ravager ravager-burrowed ravager-cocoon) 3] ; physics: 2 Roach + 1 morph = 3 supply Ravager
    [(lurker lurker-mp lurker-burrowed lurker-mp-burrowed lurker-egg lurker-mp-egg) 3] ; physics: 2 Hydra + 1 morph = 3 supply Lurker
    [(brood-lord broodlord brood-lord-cocoon) 4] ; physics: 2 Corruptor + 2 morph = 4 supply Brood Lord
    [(overlord-cocoon transport-overlord-cocoon) 0] ; physics: 0 supply cost for Overlord morph cocoons
    [else (max 0 (sc2-supply-cost sym))]))

(define (attrition-entity-resource-val sym)
  (cond
    [(attrition-excluded-sym? sym) 0] ; physics: 0 lost resource value for temporary/free summons
    [else
     (define-values (cm cg) (entity-cumulative-min-gas sym))
     (if (> (+ cm cg) 0)
         (+ cm cg)
         (max 0 (sc2-unit-total-value sym 0)))])) ; physics: exact LotV cumulative mineral+gas cost

(define LOCUST-SUMMON-SET
  (hasheq 'locust #t 'locust-mp #t 'locustmp #t 'locust-flying #t
          'locust-precursor #t 'locustmpprecursor #t))

(define NONCOMBAT-UNIT-SET
  (hasheq 'drone #t 'probe #t 'scv #t 'overlord #t
          'overseer #t 'overseer-siege-mode #t 'overseer-cocoon #t
          'observer #t 'observer-siege-mode #t
          'overlord-cocoon #t 'transport-overlord-cocoon #t
          'overlord-transport #t 'dropperlord #t 'warp-prism #t 'warp-prism-phasing #t
          'medivac #t))

(define WEAPONLESS-TRANSPORT-SET
  (hasheq 'medivac #t 'warp-prism #t 'warp-prism-phasing #t
          'overlord-transport #t 'dropperlord #t))

(define (enemy-unit-cargo-taken u)
  (if (not (hash? u))
      0
      (let* ([c0 (or (hash-ref u 'cargo-space-taken #f)
                     (hash-ref u 'cargo_space_taken #f)
                     0)]
             [c-num (if (real? c0) (max 0 (exact-round c0)) 0)]
             [ps (hash-ref u 'passengers #f)]
             [p-num (if (list? ps) (length ps) 0)])
        (max c-num p-num))))

(define WORKER-SYM-SET
  (hasheq 'drone #t 'probe #t 'scv #t 'drone-burrowed #t))

(define TOWNHALL-SYM-SET
  (hasheq 'hatchery #t 'lair #t 'hive #t
          'nexus #t
          'command-center #t 'orbital-command #t 'planetary-fortress #t
          'command-center-flying #t 'orbital-command-flying #t))

(define GEYSER-BLDG-SYM-SET
  (hasheq 'extractor #t 'extractor-rich #t
          'assimilator #t 'assimilator-rich #t
          'refinery #t 'refinery-rich #t))

(define PROD-FACILITY-SYM-SET
  (hasheq 'barracks #t 'factory #t 'starport #t
          'gateway #t 'warp-gate #t 'robotics-facility #t 'stargate #t))

;; L85 Gap B: Tech structures beyond Gateway/CyberCore, Barracks, or SpawningPool
;; used to distinguish normal in-base tech from off-path Proxy Stargate/Robo/Factory.
(define HOME-TECH-BLDG-SYM-SET
  (hasheq 'twilight-council #t 'robotics-facility #t 'stargate #t 'forge #t
          'robotics-bay #t 'templar-archive #t 'dark-shrine #t 'fleet-beacon #t
          'factory #t 'starport #t 'armory #t 'ghost-academy #t 'engineering-bay #t 'fusion-core #t
          'roach-warren #t 'baneling-nest #t 'lair #t 'hive #t 'spire #t
          'hydralisk-den #t 'infestation-pit #t 'nydus-network #t 'lurker-den #t 'ultralisk-cavern #t))

(define RACE-DETECTION-HT
  (hasheq
   'probe 'Protoss 'zealot 'Protoss 'stalker 'Protoss 'sentry 'Protoss 'adept 'Protoss
   'high-templar 'Protoss 'dark-templar 'Protoss 'archon 'Protoss 'immortal 'Protoss
   'colossus 'Protoss 'disruptor 'Protoss 'void-ray 'Protoss 'carrier 'Protoss 'tempest 'Protoss
   'mothership 'Protoss 'oracle 'Protoss 'phoenix 'Protoss 'observer 'Protoss 'warp-prism 'Protoss
   'nexus 'Protoss 'pylon 'Protoss 'gateway 'Protoss 'warp-gate 'Protoss 'cybernetics-core 'Protoss
   'photon-cannon 'Protoss 'shield-battery 'Protoss 'stargate 'Protoss 'robotics-facility 'Protoss
   'fleet-beacon 'Protoss 'robotics-bay 'Protoss 'templar-archive 'Protoss 'twilight-council 'Protoss 'dark-shrine 'Protoss
   'scv 'Terran 'marine 'Terran 'marauder 'Terran 'reaper 'Terran 'ghost 'Terran
   'hellion 'Terran 'hellbat 'Terran 'widow-mine 'Terran 'cyclone 'Terran 'siege-tank 'Terran
   'siege-tank-sieged 'Terran 'thor 'Terran 'viking 'Terran 'viking-fighter 'Terran
   'viking-assault 'Terran 'medivac 'Terran 'liberator 'Terran 'raven 'Terran
   'banshee 'Terran 'battlecruiser 'Terran 'mule 'Terran
   'command-center 'Terran 'orbital-command 'Terran 'planetary-fortress 'Terran
   'supply-depot 'Terran 'barracks 'Terran 'factory 'Terran 'armory 'Terran
   'starport 'Terran 'fusion-core 'Terran 'bunker 'Terran 'missile-turret 'Terran 'ghost-academy 'Terran
   'drone 'Zerg 'zergling 'Zerg 'baneling 'Zerg 'baneling-cocoon 'Zerg
   'queen 'Zerg 'roach 'Zerg 'ravager 'Zerg 'ravager-cocoon 'Zerg
   'hydralisk 'Zerg 'lurker 'Zerg 'lurker-egg 'Zerg 'lurker-mp-egg 'Zerg
   'mutalisk 'Zerg 'corruptor 'Zerg 'ultralisk 'Zerg
   'brood-lord 'Zerg 'brood-lord-cocoon 'Zerg 'viper 'Zerg 'infestor 'Zerg 'swarm-host 'Zerg
   'overlord 'Zerg 'overlord-cocoon 'Zerg 'transport-overlord-cocoon 'Zerg 'overseer 'Zerg
   'locust 'Zerg 'locust-mp 'Zerg 'broodling 'Zerg
   'hatchery 'Zerg 'lair 'Zerg 'hive 'Zerg 'extractor 'Zerg
   'spawning-pool 'Zerg 'roach-warren 'Zerg 'baneling-nest 'Zerg 'hydralisk-den 'Zerg 'lurker-den 'Zerg
   'spire 'Zerg 'greater-spire 'Zerg 'infestation-pit 'Zerg 'ultralisk-cavern 'Zerg
   'nydus-network 'Zerg 'nydus-canal 'Zerg 'nydus-worm 'Zerg
   'spine-crawler 'Zerg 'spore-crawler 'Zerg))

(define (unit-type-sym u)
  (if (hash? u)
      (let ([t (hash-ref u 'type
                         (lambda ()
                           (hash-ref u 'unit-type
                                     (lambda ()
                                       (hash-ref u 'unit-type-id 'unknown)))))])
        (cond
          [(symbol? t) t]
          [(or (exact-integer? t) (string? t)) (canonical-unit-type-sym t)]
          [else 'unknown]))
      'unknown))

(define (unit-speed-tps sym)
  (case sym
    [(baneling-cocoon ravager-cocoon lurker-egg lurker-mp-egg
      brood-lord-cocoon overlord-cocoon transport-overlord-cocoon) 0.0] ; physics: immobile morphing cocoons
    [(zergling reaper hellion mutalisk phoenix oracle banshee) 5.6]
    [(stalker adept roach hydralisk marine marauder medivac warp-prism corruptor void-ray viking-fighter) 4.2]
    [(siege-tank immortal colossus archon thor ultralisk lurker ravager queen zealot) 3.15]
    [(carrier tempest battlecruiser brood-lord mothership) 2.65]
    [else 3.8]))

;; A scout and the production planner see the same match data. Standalone
;; add-ons have transition records even when they lack production nodes.
(define (structure-build-frames canon-sym)
  (define id (if (eq? canon-sym 'nydus-canal) 'nydus-worm canon-sym))
  (define node (lookup-sc2-tech-node id))
  (cond
    [node (sc2-tech-node-build-frames node)]
    [else
     (define edge (hash-ref SC2-TRANSITION-GRAPH id #f))
     (define fallback
       (if edge (sc2-transition-edge-build-frames edge)
           (SC2-SECONDS->FRAMES 35.0))) ; physics: previous estimate for unknown structures
     (sc2-unit-build-frames id fallback)]))

(define (remaining-build-frames sym progress)
  (exact-round (* (- 1.0 progress) (structure-build-frames sym))))

(define (implied-tech-prereqs sym)
  (case sym
    [(zergling queen spine-crawler spore-crawler) '(spawning-pool)]
    [(baneling baneling-cocoon baneling-nest) '(spawning-pool baneling-nest extractor)]
    [(roach ravager ravager-cocoon roach-warren) '(spawning-pool roach-warren extractor)]
    [(overseer overlord-cocoon overlord-transport transport-overlord-cocoon) '(spawning-pool lair extractor)]
    [(hydralisk hydralisk-den) '(spawning-pool lair hydralisk-den extractor)]
    [(lurker lurker-mp lurker-egg lurker-mp-egg lurker-burrowed lurker-den lurker-den-mp) '(spawning-pool lair hydralisk-den lurker-den extractor)]
    [(mutalisk corruptor spire) '(spawning-pool lair spire extractor)]
    ;; Never infer `greater-spire` from `broodling` --
    ;; every destroyed Zerg structure spawns death Broodlings in SC2!
    [(brood-lord broodlord brood-lord-cocoon greater-spire) '(spawning-pool lair infestation-pit hive spire greater-spire extractor)]
    [(swarm-host swarm-host-burrowed locust locust-mp locust-flying infestor) '(spawning-pool lair infestation-pit extractor)]
    [(nydus-network nydus-canal nydus-worm) '(spawning-pool lair nydus-network extractor)]
    [(viper) '(spawning-pool lair infestation-pit hive extractor)]
    [(ultralisk ultralisk-cavern) '(spawning-pool lair infestation-pit hive ultralisk-cavern extractor)]
    [(marine) '(barracks)]
    [(planetary-fortress) '(engineering-bay)]
    [(reaper) '(barracks refinery)]
    [(marauder) '(barracks barracks-techlab refinery)]
    [(ghost) '(barracks barracks-techlab ghost-academy refinery)]
    [(hellion hellbat widow-mine widow-mine-burrowed cyclone) '(barracks factory refinery)]
    [(siege-tank siege-tank-sieged) '(barracks factory factory-techlab refinery)]
    [(thor thor-ap) '(barracks factory factory-techlab armory refinery)]
    [(medivac viking viking-fighter viking-assault liberator liberator-ag) '(barracks factory starport refinery)]
    [(banshee raven auto-turret) '(barracks factory starport starport-techlab refinery)]
    [(battlecruiser) '(barracks factory starport starport-techlab fusion-core refinery)]
    [(zealot) '(gateway)]
    [(stalker adept sentry warp-gate) '(gateway cybernetics-core assimilator)]
    [(observer warp-prism warp-prism-phasing immortal) '(gateway cybernetics-core robotics-facility assimilator)]
    [(colossus disruptor) '(gateway cybernetics-core robotics-facility robotics-bay assimilator)]
    [(oracle phoenix void-ray voidray) '(gateway cybernetics-core stargate assimilator)]
    [(carrier interceptor tempest mothership) '(gateway cybernetics-core stargate fleet-beacon assimilator)]
    [(high-templar archon) '(gateway cybernetics-core twilight-council templar-archive assimilator)]
    [(dark-templar) '(gateway cybernetics-core twilight-council dark-shrine assimilator)]
    [else '()]))

;; Empirically calibrated pro happy-path base schedule (22.4 loops/sec) derived
;; directly from `lib/pro-corpus-data.rkt` for `(enemy-race, our-race)`:
;; Past these deadlines, a rational macro player has STARTED their 2nd..6th base.
;; Using matchup-exact pro curves prevents false early PvP `stopped-expanding?`
;; alarms (PvP pro median natural = 194.2s) while catching 2-base all-ins 90s+
;; earlier in PvZ/PvT/TvZ (pro median 3rd = 235.8s..257.1s).
(define (happy-path-expected-bases enemy-race frame [our-race #f])
  (define sec (/ (exact->inexact (max 0 frame)) 22.4))
  (define matchup-known?
    (and (memq enemy-race '(Protoss Terran Zerg))
         (memq our-race '(Protoss Terran Zerg))))
  (define-values (nat-dl third-dl)
    (cond
      [matchup-known?
       (define c (lookup-pro-matchup-curve enemy-race our-race))
       (define base-nat (pro-matchup-curve-nat-sec c))
       (define nat-margin (if (> base-nat 170.0) 10.0 20.0)) ; pro-data: realistic ladder variance above pro median natural (preserves PvP 204.2s)
       (define raw-3rd (+ (pro-matchup-curve-third-sec c) 35.0)) ; pro-data: median 3rd + 35s ladder variance
       (values (+ base-nat nat-margin)
               (case enemy-race
                 [(Protoss) (min 355.0 raw-3rd)]
                 [(Terran)  (min 375.0 raw-3rd)]
                 [else      (min 215.0 raw-3rd)]))]
      [else
       (case enemy-race
         [(Zerg)    (values 78.0 215.0)]
         [(Protoss) (values 120.0 355.0)]
         [else      (values 135.0 375.0)])]))
  (define-values (fourth-dl fifth-dl sixth-dl)
    (case enemy-race
      [(Zerg)    (values (max 420.0 (+ third-dl 90.0)) 570.0 720.0)]
      [(Protoss) (values (max 540.0 (+ third-dl 90.0)) 690.0 840.0)]
      [else      (values (max 570.0 (+ third-dl 90.0)) 720.0 870.0)]))
  (cond
    [(>= sec sixth-dl)  6]
    [(>= sec fifth-dl)  5]
    [(>= sec fourth-dl) 4]
    [(>= sec third-dl)  3]
    [(>= sec nat-dl)    2]
    [else               1]))

;; -----------------------------------------------------------------------------
;; 3. Cumulative Resource Integrator (No Worker Visibility Required!)
;; -----------------------------------------------------------------------------
;; Integrates opponent mineral & gas collection from `0 .. frame` given their
;; active/inferred base ready frames, geyser ready frames (+ exact depletion
;; overrides when geyser `vespene-contents` was observed!), and worker kills.
;; Returns 5 values:
;;   1. `cum-min`         : calibrated cumulative minerals mined (LotV 22.4 loops/sec)
;;   2. `cum-gas`         : cumulative gas mined from confirmed/implied geysers (+ depletion anchors)
;;   3. `est-unobs-gas`   : estimated gas mined by baseline unobserved gas workers (conserved for
;;                          army-value estimation without triggering false hidden-gas-tech-risk!)
;;   4. `est-workers`     : estimated alive workers
;;   5. `est-workers-born`: estimated cumulative workers produced
;; Internal 7-value integrator returning cumulative totals + instantaneous
;; final-step `min-rate-per-min` (`M/min`) and `gas-rate-per-min` (`G/min`).
;; Loop 87B Calibration:
;;   - Models worker-kill attrition inside the integration loop so active TownHalls
;;     rebuild killed workers naturally over time (no permanent cumulative subtraction!).
;;   - Calibrated SC2 Faster gas harvest rate (`0.87 G/worker-sec` = `156.6 G/min/geyser`,
;;     avg `2.65` effective gas-workers per active geyser) and earlier `baseline-g` ramp
;;     starting at `55s` (suppressed when main was swept gas-free early).
;; Public `integrate-opponent-economy` preserves its exact 5-value return arity.
(define OWM-DEFAULT-ECON-CACHE-BOX (box #f))

(define (integrate-opponent-economy/rates enemy-race frame base-ready-frames geyser-entries workers-killed
                                          [kill-events '()]
                                          [seen-workers 0]
                                          [main-gas-free? #f]
                                          [zerg-morph-events '()]
                                          #:econ-cache-box [econ-cache-box #f]
                                          #:confirmed-bases [confirmed-bases #f])
  (define f-sec (/ (exact->inexact (max 0 frame)) 22.4)) ; physics: 22.4 Faster loops/sec
  (define w-cap-race
    (case enemy-race
      [(Zerg) 70.0] ; pro-data: Zerg macro drone ceiling
      [(Protoss) 68.0] ; pro-data: Protoss macro probe ceiling
      [else 64.0])) ; pro-data: Terran macro SCV ceiling (with MULEs)
  (define hyper-scouted-bases
    (if (exact-integer? confirmed-bases)
        confirmed-bases
        (length base-ready-frames)))
  (define hyper-macro-econ?
    (>= hyper-scouted-bases OWM-HYPER-MACRO-SCOUTED-BASES-MIN))
  (define w-rate-mult
    (case enemy-race
      ;; Zerg shares Larva across Drones/Overlords/Army and consumes Drones into structures,
      ;; so net sustained worker growth is lower than parallel Nexus/CC production.
      [(Zerg) 0.90]
      [(Protoss) 0.96]
      [else 0.92]))
  ;; Separate geysers with exact observed vespene depletion (`2250 - vespene_contents` at `t_seen`)
  ;; from geysers estimated purely by ready-frame integration!
  (define geyser-ready-secs
    (for/list ([ge (in-list geyser-entries)])
      (/ (exact->inexact (car ge)) 22.4)))
  (define kill-sec-events
    (for/list ([ke (in-list kill-events)]
               #:when (and (pair? ke) (real? (car ke)) (real? (cdr ke)) (> (cdr ke) 0)))
      (cons (/ (exact->inexact (max 0 (car ke))) 22.4)
            (exact->inexact (cdr ke)))))
  (define zerg-morph-sec-events
    (if (eq? enemy-race 'Zerg)
        (for/list ([me (in-list zerg-morph-events)]
                   #:when (and (pair? me) (real? (car me)) (real? (cdr me)) (> (cdr me) 0))) ; physics: positive Zerg Drone->foundation count
          (cons (/ (exact->inexact (max 0 (car me))) 22.4) ; physics: 22.4 Faster loops/sec
                (exact->inexact (cdr me))))
        '()))
  (define has-kill-events? (pair? kill-sec-events))
  (define has-morph-events? (pair? zerg-morph-sec-events))
  (define recent-kills-90s
    (if has-kill-events?
        (for/sum ([ks (in-list kill-sec-events)]
                  #:when (<= (- f-sec (car ks)) 90.0))
          (cdr ks))
        (exact->inexact (max 0 workers-killed))))
  (define recent-morphs-60s
    (if has-morph-events?
        (for/sum ([ms (in-list zerg-morph-sec-events)]
                  #:when (and (<= (car ms) f-sec) (<= (- f-sec (car ms)) 60.0))) ; physics: 60.0s Zerg building-wave rebuild horizon
          (cdr ms))
        0.0))
  (define s-grid (* 5.0 (floor (/ f-sec 5.0)))) ; physics: 5.0s integration grid boundary <= f-sec
  (define s-chk-target
    (if (and (eq? enemy-race 'Zerg) has-morph-events?)
        (* 5.0 (floor (/ (max 0.0 (- f-sec 45.0)) 5.0))) ; physics: 45.0s margin ahead of 40.0s implied Zerg foundation window
        s-grid))
  (define can-checkpoint? (or (= workers-killed 0) has-kill-events? has-morph-events?))
  (define cbox (and can-checkpoint? (or econ-cache-box OWM-DEFAULT-ECON-CACHE-BOX)))
  (define cache-sig
    (and cbox
         (list enemy-race base-ready-frames geyser-ready-secs main-gas-free? kill-sec-events
               hyper-macro-econ?
               (if (and (eq? enemy-race 'Zerg) has-morph-events?)
                   (filter (lambda (ms) (< (car ms) s-chk-target)) zerg-morph-sec-events)
                   '()))))
  (define prev-chk (and cbox (unbox cbox)))
  (define reuse-chk?
    (and (vector? prev-chk) (= (vector-length prev-chk) 14)
         (equal? (vector-ref prev-chk 0) cache-sig)
         (<= (vector-ref prev-chk 1) s-chk-target)))
  (let loop ([s (if reuse-chk? (vector-ref prev-chk 1) 0.0)]
             [w (if reuse-chk? (vector-ref prev-chk 2) 12.0)]
             [w-born (if reuse-chk? (vector-ref prev-chk 3) 12.0)]
             [cum-m (if reuse-chk? (vector-ref prev-chk 4) 50.0)]
             [cum-g-rate (if reuse-chk? (vector-ref prev-chk 5) 0.0)]
             [cum-g-unobs (if reuse-chk? (vector-ref prev-chk 6) 0.0)]
             [last-b (if reuse-chk? (vector-ref prev-chk 7) 1)]
             [last-g (if reuse-chk? (vector-ref prev-chk 8) 0)]
             [last-eff-g (if reuse-chk? (vector-ref prev-chk 9) 0.0)]
             [last-sat-cap (if reuse-chk? (vector-ref prev-chk 10) 18.0)]
             [last-opt-rate (if reuse-chk? (vector-ref prev-chk 11) 0.0)]
             [last-mule-bonus (if reuse-chk? (vector-ref prev-chk 12) 0.0)]
             [saved-chk? (and reuse-chk? (= (vector-ref prev-chk 1) s-chk-target))])
    (when (and cbox (not saved-chk?) (= s s-chk-target))
      (set-box! cbox (vector cache-sig s w w-born cum-m cum-g-rate cum-g-unobs
                             last-b last-g last-eff-g last-sat-cap last-opt-rate last-mule-bonus #t)))
    (if (>= s f-sec)
        (let* (;; Apply kills and Zerg Drone->foundation morphs occurring at exact current frame (`>= f-sec`),
               ;; or stateless decayed kill debt when caller didn't pass timestamped `kill-events`.
               [end-kills
                (if has-kill-events?
                    (for/sum ([ks (in-list kill-sec-events)]
                              #:when (>= (car ks) f-sec))
                      (cdr ks))
                    (let* ([wk-fl (exact->inexact (max 0 workers-killed))]
                           ;; Stateless fallback: old kills recover slowly over elapsed time
                           [max-debt (max 0.0 (- w 4.0))])
                      (min max-debt wk-fl)))]
               [end-morphs
                (if has-morph-events?
                    (for/sum ([ms (in-list zerg-morph-sec-events)]
                              #:when (>= (car ms) f-sec))
                      (cdr ms))
                    0.0)]
               [w-floor (if (or has-kill-events? has-morph-events?) 1.0 4.0)] ; physics: >=1 surviving worker floor under timestamped drains
               [w-after-end (max w-floor (- w end-kills end-morphs))]
               [eff-w-raw (max (if (or has-kill-events? has-morph-events?) 1 4) seen-workers (exact-round w-after-end))]
               ;; Multi-base macro saturation floor when opponent has >= 2 bases past 5:00
               ;; and suffered < 6 worker kills in the last 90s (old kills have been rebuilt!).
               [sat-floor-morph-dip
                (min 8 (exact-round (* 0.65 recent-morphs-60s)))] ; physics: recent Zerg building morphs dip active Drone count
               [b-now
                (max last-b (count (lambda (rf) (<= (/ (exact->inexact rf) 22.4) f-sec)) base-ready-frames))]
               [hyper-sat-floor
                (if (and hyper-macro-econ?
                         (>= b-now OWM-HYPER-MACRO-SCOUTED-BASES-MIN)
                         (>= f-sec 300.0)
                         (< recent-kills-90s 6.0))
                    (let ([cap-now (min OWM-HYPER-MACRO-MAX-WORKERS
                                        (+ w-cap-race (* 10.0 (exact->inexact (- b-now 5)))))]) ; pro-data: 6..10b hyper-macro worker saturation floor
                      (exact-round (* 0.95 cap-now))) ; pro-data: newly-scouted completed 6..10b hyper-macro saturation ratio
                    0)]
               [eff-w
                (if (and (>= b-now 2) (>= f-sec 300.0) (< recent-kills-90s 6.0))
                    (max eff-w-raw
                         hyper-sat-floor
                         (max 1 (- (exact-round (* 0.70 last-sat-cap)) sat-floor-morph-dip)))
                    eff-w-raw)]
               ;; Reconcile gas against exact observed geyser depletion anchors when available!
               ;; SC2 Faster 3-worker saturated geyser harvests ~2.61 G/sec (~156.6 G/min).
               [anchored-gas
                (for/sum ([ge (in-list geyser-entries)])
                  (define rdy-s (/ (exact->inexact (car ge)) 22.4))
                  (define seen-s (/ (exact->inexact (cadr ge)) 22.4))
                  (define v-rem (caddr ge))
                  (cond
                    [(and (exact-integer? v-rem) (> v-rem 0) (<= v-rem 2250))
                     ;; Exact gas mined up to `seen-s` is `2250 - v-rem`, plus rate after `seen-s`!
                     (define mined-at-seen (max 0 (- 2250 v-rem)))
                     (define post-sec (max 0.0 (- f-sec seen-s)))
                     (min 2250 (+ mined-at-seen (exact-round (* 2.61 post-sec))))]
                    [(< rdy-s f-sec)
                     (min 2250 (exact-round (* 2.61 (- f-sec rdy-s))))]
                    [else 0]))]
               [final-gas (max (exact-round cum-g-rate) anchored-gas)]
               [eff-w-fl (exact->inexact eff-w)]
               [eff-g-now
                (if (and hyper-macro-econ? (> b-now last-b))
                    (max last-eff-g (* (min 1.65 (+ 1.05 (* 0.0014 (max 0.0 (- f-sec 180.0)))))
                                       (exact->inexact b-now))) ; pro-data: scale active geysers with newly-scouted hyper-macro bases
                    last-eff-g)]
               [mule-bonus-now
                (if (and hyper-macro-econ? (eq? enemy-race 'Terran) (>= b-now OWM-HYPER-MACRO-SCOUTED-BASES-MIN))
                    (* 1.7 (exact->inexact (min 6 b-now))) ; pro-data: up to 6 Terran Orbitals on >= 6b hyper-macro
                    last-mule-bonus)]
               [wg-tot-now (max 0.0 (min (* 2.65 eff-g-now) (- eff-w-fl 10.0)))]
               [wg-conf-now (max 0.0 (min (* 2.85 (exact->inexact last-g)) (- eff-w-fl 8.0)))]
               [wg-now (max wg-tot-now wg-conf-now)]
               [wm-now (max 0.0 (- eff-w-fl wg-now))]
               [wm-opt-now (min wm-now (* 16.0 (exact->inexact b-now)))]
               [wm-ovr-now (max 0.0 (min (- wm-now wm-opt-now) (* 6.0 (exact->inexact b-now))))]
               [min-rate-per-min
                (if (< f-sec 5.0)
                    0
                    (max 0 (exact-round (* 60.0 (+ (* last-opt-rate wm-opt-now)
                                                   (* 0.38 wm-ovr-now)
                                                   mule-bonus-now)))))]
               [gas-rate-per-min
                (if (< f-sec 5.0)
                    0
                    (max 0 (exact-round (* 60.0 (* 0.87 wg-now)))))])
          (values (exact-round cum-m)
                  final-gas
                  (exact-round cum-g-unobs)
                  eff-w
                  (exact-round w-born)
                  min-rate-per-min
                  gas-rate-per-min))
        (let* ([dt (min 5.0 (- f-sec s))]
               [s-next (+ s dt)]
               [b (max 1 (count (lambda (rf) (<= (/ (exact->inexact rf) 22.4) s)) base-ready-frames))]
               [g (min (* 2 b) (count (lambda (gs) (<= gs s)) geyser-ready-secs))]
               ;; Earlier baseline gas ramp (`s >= 55s`, ~1.1 by 1:50, ~1.5 by 2:15, scaling
               ;; smoothly to ~1.05..1.65 gases/base midgame; 0 if main was swept gas-free early).
               [baseline-g
                (cond
                  [(and main-gas-free? (< s 180.0)) 0.0]
                  [(< s 55.0) 0.0]
                  [(< s 135.0) (min (* 2.0 b) (+ 0.25 (* 1.25 (/ (- s 55.0) 80.0))))]
                  [else
                   (define g-per-b (min 1.65 (+ 1.05 (* 0.0014 (max 0.0 (- s 180.0))))))
                   (min (* 2.0 b) (* g-per-b (exact->inexact b)))])]
               [eff-g (max (exact->inexact g) baseline-g)]
               ;; W58-P1-5B: Scale worker ceiling smoothly up to 100w when >= 6 enemy TownHalls are scouted
               [eff-w-cap
                (if (and hyper-macro-econ? (>= b OWM-HYPER-MACRO-SCOUTED-BASES-MIN))
                    (min OWM-HYPER-MACRO-MAX-WORKERS
                         (+ w-cap-race (* 10.0 (exact->inexact (- b 5))))) ; pro-data: +10w/base hyper-macro ramp across 6..10 bases
                    w-cap-race)]
               [sat-cap (min eff-w-cap (+ (* 16.0 b) (* 3.0 eff-g) 2.0))]
               ;; Subtract combat kills AND Zerg Drone->foundation morphs occurring in `[s, s + dt)`
               ;; BEFORE applying TownHall/Larva worker rebuild (keeps `workers-killed` combat-only)!
               [step-kills
                (if has-kill-events?
                    (for/sum ([ks (in-list kill-sec-events)]
                              #:when (and (>= (car ks) s) (< (car ks) s-next)))
                      (cdr ks))
                    0.0)]
               [step-zerg-morphs
                (if has-morph-events?
                    (for/sum ([ms (in-list zerg-morph-sec-events)]
                              #:when (and (>= (car ms) s) (< (car ms) s-next)))
                      (cdr ms))
                    0.0)]
               [w-post-kill (max (if (or has-kill-events? has-morph-events?) 1.0 4.0)
                                 (- w step-kills step-zerg-morphs))] ; physics: timestamped worker kill + Zerg morph drain
               ;; Opening worker-production efficiency ramp (supply/tech/expand build windows)
               [ramp-eff (cond [(< s 90.0) 0.82] [(< s 180.0) 0.92] [else 1.00])]
               [th-train-cap
                (if (and hyper-macro-econ? (>= b OWM-HYPER-MACRO-SCOUTED-BASES-MIN)) 8.0 3.5)] ; physics: >=6 scouted THs train up to 8 concurrent workers
               [dw (max 0.0 (min (- sat-cap w-post-kill)
                                 (* dt ramp-eff w-rate-mult (/ (min th-train-cap (exact->inexact b)) 12.0))))]
               [w-next (+ w-post-kill dw)]
               [w-mid (if (or has-kill-events? has-morph-events?)
                          (max 1.0 (* 0.5 (+ w-post-kill w-next))) ; physics: midpoint active harvesters post-drain
                          (max 4.0 (- (* 0.5 (+ w-post-kill w-next))
                                      (if (>= s (* 0.5 f-sec)) (* 0.5 (exact->inexact workers-killed)) 0.0))))]
               [wg-tot (max 0.0 (min (* 2.65 eff-g) (- w-mid 10.0)))]
               [wg-conf (max 0.0 (min (* 2.85 g) (- w-mid 8.0)))]
               [wg-unobs (max 0.0 (- wg-tot wg-conf))]
               [wm (max 0.0 (- w-mid wg-tot))]
               [wm-opt (min wm (* 16.0 b))]
               [wm-ovr (max 0.0 (min (- wm wm-opt) (* 6.0 b)))]
               ;; Terran Orbitals morph ~120s for main and ~30s after extra CCs complete (3 normal, up to 6 on >=6b hyper-macro)
               [max-orbitals
                (if (and hyper-macro-econ? (>= b OWM-HYPER-MACRO-SCOUTED-BASES-MIN)) 6 3)] ; pro-data: hyper-macro Terran Orbital ceiling
               [orbital-cnt
                (if (eq? enemy-race 'Terran)
                    (min max-orbitals (count (lambda (rf)
                                               (define rsec (/ (exact->inexact rf) 22.4))
                                               (<= (if (<= rsec 1.0) 120.0 (+ rsec 30.0)) s))
                                             base-ready-frames))
                    0)]
               [mule-bonus (* 1.7 (exact->inexact orbital-cnt))]
               ;; Empirically calibrated LotV Faster-speed (22.4 loops/sec) harvest rates:
               ;; 0 for opening 5s walk; 0.84 min/mineral-worker-sec tapering to 0.76 late,
               ;; 0.38 oversaturated, 0.87 gas/worker-sec (~156.6 G/min/geyser).
               [opt-rate
                (cond
                  [(< s 5.0) 0.0]
                  [(<= s 420.0) 0.84]
                  [else (max 0.76 (- 0.84 (* 0.08 (/ (- s 420.0) 360.0))))])]
               [dm (* dt (+ (* opt-rate wm-opt) (* 0.38 wm-ovr) mule-bonus))]
               [dg-conf (* dt 0.87 wg-conf)]
               [dg-unobs (* dt 0.87 wg-unobs)])
          (loop s-next w-next (+ w-born dw) (+ cum-m dm) (+ cum-g-rate dg-conf) (+ cum-g-unobs dg-unobs)
                b g eff-g sat-cap opt-rate mule-bonus
                (or saved-chk? (= s s-chk-target)))))))

;; -----------------------------------------------------------------------------
;; 4. Main Step Update (`step-opponent-world-model!`)
;; -----------------------------------------------------------------------------

(define (dist2 x1 y1 x2 y2)
  (define dx (- (exact->inexact x1) (exact->inexact x2)))
  (define dy (- (exact->inexact y1) (exact->inexact y2)))
  (+ (* dx dx) (* dy dy)))

;; Cliff-elevation & unit-sight gated visibility check:
;; Ground units at lower elevation (`u-z < pad-z - 0.5`) CANNOT see up SC2 cliffs
;; to sight-clear high-ground expansion pads, and explicit unit `'sight-range` caps `r2`.
(define (ally-unit-flying-for-sight? u)
  (or (eq? (hash-ref u 'flying #f) #t)
      (eq? (hash-ref u 'flying? #f) #t)
      (eq? (hash-ref u 'is-flying #f) #t)
      (eq? (hash-ref u 'is-flying? #f) #t)
      (sc2-unit-is-flying-sym? (unit-type-sym u))))

(define (ally-unit-default-sight-r2 u fly?)
  (cond
    [fly? 121.0] ; physics: standard flying scout sight 11.0t^2
    [else
     (case (unit-type-sym u)
       [(probe scv drone zergling zealot adept baneling roach) 64.0] ; physics: 8.0t^2 worker/melee ground sight
       [(stalker immortal colossus ghost siege-tank siege-tank-sieged thor) 100.0] ; physics: 10.0t^2
       [else 81.0])])) ; physics: 9.0t^2 standard ground sight

(define (sc2-image-grid-vis-ref vg ix iy)
  (define gv (and vg (struct? vg) (struct->vector vg)))
  (cond
    [(not (and (vector? gv) (= (vector-length gv) 7) (eq? (vector-ref gv 0) 'struct:sc2-image-grid))) 0] ; physics: 0 Hidden
    [else
     (define bpp (vector-ref gv 1))
     (define w (vector-ref gv 2))
     (define h (vector-ref gv 3))
     (define data (vector-ref gv 4))
     (define yflip? (vector-ref gv 5))
     (if (and (= bpp 8) (bytes? data) (>= ix 0) (< ix w) (>= iy 0) (< iy h)) ; physics: 8-bpp MapState.visibility
         (let ([pidx (+ ix (* (if yflip? (- h 1 iy) iy) w))])
           (if (< pidx (bytes-length data)) (bytes-ref data pidx) 0))
         0)]))

;; A unit can cross the edge of sight while its previous tile is still
;; visible. Check only the adjacent cells it could enter by this frame.
(define (contact-cleared? grid x y travel)
  (define ix (exact-floor x))
  (define iy (exact-floor y))
  (and (= 2 (sc2-image-grid-vis-ref grid ix iy))
       (or (not (positive? travel))
           (let ([v (struct->vector grid)])
             (for*/and ([tx (in-range (max 0 (sub1 ix)) (min (vector-ref v 2) (+ ix 2)))]
                        [ty (in-range (max 0 (sub1 iy)) (min (vector-ref v 3) (+ iy 2)))]
                        #:unless (and (= tx ix) (= ty iy)))
               (define dx (max 0.0 (- tx x) (- x (add1 tx))))
               (define dy (max 0.0 (- ty y) (- y (add1 ty))))
               (or (> (+ (* dx dx) (* dy dy)) (* travel travel))
                   (= 2 (sc2-image-grid-vis-ref grid tx ty))))))))

(define (step-opponent-world-model! owm raw-obs)
  (define obs (if (hash? raw-obs) raw-obs (hash)))
  (define frame (max 0 (let ([f (hash-ref obs 'frame 0)]) (if (exact-integer? f) f (exact-round f)))))
  ;; Reset cleanly if reused across matches (`frame < last-frame`)
  (when (and (>= (opponent-world-model-last-frame owm) 0)
             (< frame (opponent-world-model-last-frame owm)))
    (reset-opponent-world-model! owm (hash-ref obs 'enemy-race 'Unknown)))
  (set-opponent-world-model-last-frame! owm frame)

  (define ally-units (let ([xs (hash-ref obs 'ally-units '())]) (if (list? xs) xs '())))
  (define ally-bldgs
    (let ([xs (hash-ref obs 'ally-buildings '())])
      (if (list? xs)
          (filter (lambda (ab)
                    (not (and (hash? ab)
                              (memq (unit-type-sym ab)
                                    '(creep-tumor creep-tumor-burrowed creep-tumor-queen)))))
                  xs)
          '())))
  (define enemy-units (let ([xs (hash-ref obs 'enemy-units '())]) (if (list? xs) xs '())))
  (define enemy-bldgs (let ([xs (hash-ref obs 'enemy-buildings '())]) (if (list? xs) xs '())))
  (define dead-tags-now (let ([xs (hash-ref obs 'dead-unit-tags '())]) (if (list? xs) xs '())))

  (define base-x (exact->inexact (hash-ref obs 'base-x 32.0)))
  (define base-y (exact->inexact (hash-ref obs 'base-y 32.0)))
  (define nat-x (exact->inexact (hash-ref obs 'natural-x 50.0)))
  (define nat-y (exact->inexact (hash-ref obs 'natural-y 50.0)))
  (define enemy-x (exact->inexact (hash-ref obs 'enemy-x 160.0)))
  (define enemy-y (exact->inexact (hash-ref obs 'enemy-y 160.0)))
  (define enemy-nat-x (exact->inexact (hash-ref obs 'enemy-exp-x (hash-ref obs 'enemy-expand-x (* 0.85 enemy-x)))))
  (define enemy-nat-y (exact->inexact (hash-ref obs 'enemy-exp-y (hash-ref obs 'enemy-expand-y (* 0.85 enemy-y)))))
  (define enemy-third-x (exact->inexact (hash-ref obs 'enemy-third-x (* 0.72 enemy-x))))
  (define enemy-third-y (exact->inexact (hash-ref obs 'enemy-third-y (* 0.72 enemy-y))))
  (define enemy-fourth-x (exact->inexact (hash-ref obs 'enemy-fourth-x (* 0.62 enemy-x))))
  (define enemy-fourth-y (exact->inexact (hash-ref obs 'enemy-fourth-y (* 0.62 enemy-y))))

  ;; Initialize (or re-anchor if enemy spawn moved on multi-spawn map) 4 primary opponent expansion pads
  (define cur-pads (opponent-world-model-pads owm))
  (define pads-reanchored?
    (or (not (opponent-world-model-pads-initialized? owm))
        (null? cur-pads)
        (> (dist2 enemy-x enemy-y
                  (pad-belief-entry-x (car cur-pads))
                  (pad-belief-entry-y (car cur-pads)))
           144.0)))
  (when pads-reanchored?
    (set-opponent-world-model-pads!
     owm
     (list (pad-belief-entry 'enemy-main enemy-x enemy-y 'confirmed-base -1 -9999 0)
           (pad-belief-entry 'enemy-natural enemy-nat-x enemy-nat-y 'unscouted #f -9999 -9999)
           (pad-belief-entry 'enemy-third enemy-third-x enemy-third-y 'unscouted #f -9999 -9999)
           (pad-belief-entry 'enemy-fourth enemy-fourth-x enemy-fourth-y 'unscouted #f -9999 -9999)))
    (set-opponent-world-model-pads-initialized?! owm #t))

  ;; L86 Track 1: Lazy ingestion & deduplication (`>= 8.0t`) of full map expansion ring pads
  (define ring-st
    (or (hash-ref owm-l86-ring-state-table owm #f)
        (let ([s (make-l86-ring-state)])
          (hash-set! owm-l86-ring-state-table owm s)
          s)))
  (define raw-exp-pads
    (let ([p1 (hash-ref obs 'expansion-pads #f)])
      (if (and (list? p1) (pair? p1))
          p1
          (let ([p2 (hash-ref obs 'expansion-candidates #f)])
            (if (and (list? p2) (pair? p2)) p2 '())))))
  (define cur-ring-pads (hash-ref ring-st 'ring-pads '()))
  (when (and pads-reanchored? (pair? cur-ring-pads))
    (for ([rp (in-list cur-ring-pads)])
      (vector-set! rp 5 (sqrt (dist2 (vector-ref rp 0) (vector-ref rp 1) enemy-x enemy-y))))
    (set! cur-ring-pads (sort cur-ring-pads < #:key (lambda (rp) (vector-ref rp 5))))
    (hash-set! ring-st 'ring-pads cur-ring-pads))
  ;; The first observation can defer expansion solving. Replace its
  ;; projected natural with the terrain solver's site once it arrives.
  ;; Never move a scouting observation to a different location.
  (when (and (not pads-reanchored?) (null? cur-ring-pads) (pair? raw-exp-pads)
             (hash-has-key? obs 'enemy-exp-x) (hash-has-key? obs 'enemy-exp-y)
             (for/or ([raw (in-list raw-exp-pads)])
               (define-values (x y) (extract-pad-xy raw))
               (and x y (= x enemy-nat-x) (= y enemy-nat-y))))
    (for ([pad (in-list cur-pads)]
          #:when (and (eq? (pad-belief-entry-label pad) 'enemy-natural)
                      (eq? (pad-belief-entry-state pad) 'unscouted)))
      (set-pad-belief-entry-x! pad enemy-nat-x)
      (set-pad-belief-entry-y! pad enemy-nat-y)))
  (when (pair? raw-exp-pads)
    (define added? #f)
    (define acc (reverse cur-ring-pads))
    (for ([raw-p (in-list raw-exp-pads)])
      (define-values (px py) (extract-pad-xy raw-p))
      (when (and px py
                 (not (for/or ([existing (in-list acc)])
                        (< (dist2 px py (vector-ref existing 0) (vector-ref existing 1)) 64.0))))
        (define d-em (sqrt (dist2 px py enemy-x enemy-y)))
        (set! acc (cons (vector px py -9999 #f -9999 d-em) acc))
        (set! added? #t)))
    (when added?
      (set! cur-ring-pads (sort acc < #:key (lambda (rp) (vector-ref rp 5))))
      (hash-set! ring-st 'ring-pads cur-ring-pads)))

  ;; Detect / refine enemy race from obs or any observed enemy entity
  (define obs-erace (hash-ref obs 'enemy-race #f))
  (when (and (memq obs-erace '(Zerg Terran Protoss))
             (not (memq (opponent-world-model-enemy-race owm) '(Zerg Terran Protoss))))
    (set-opponent-world-model-enemy-race! owm obs-erace))
  (unless (memq (opponent-world-model-enemy-race owm) '(Zerg Terran Protoss))
    (define det
      (or (for/or ([u (in-list enemy-units)]) (hash-ref RACE-DETECTION-HT (unit-type-sym u) #f))
          (for/or ([b (in-list enemy-bldgs)]) (hash-ref RACE-DETECTION-HT (unit-type-sym b) #f))))
    (when det (set-opponent-world-model-enemy-race! owm det)))
  (define erace (opponent-world-model-enemy-race owm))

  (define known-units (opponent-world-model-known-units owm))
  (define known-bldgs (opponent-world-model-known-bldgs owm))
  (define dead-tags (opponent-world-model-dead-tags owm))
  (define implied-set (opponent-world-model-implied-tech-set owm))
  (define destroyed-tech (opponent-world-model-destroyed-tech-set owm))
  (define observed-upgs (opponent-world-model-observed-upgrades-set owm))

  ;; Step A: Process explicit `dead-unit-tags` from wire
  (define deployed-tanks (hash-ref ring-st 'deployed-tanks))
  (define combat-sightings (hash-ref ring-st 'combat-sightings))
  (define raw-unit-types
    (or (hash-ref ring-st 'raw-unit-types #f)
        (let ([ht (make-hasheqv)])
          (hash-set! ring-st 'raw-unit-types ht)
          ht)))
  (define transport-cargo-ht
    (or (hash-ref ring-st 'transport-cargo-ht #f)
        (let ([ht (make-hasheqv)])
          (hash-set! ring-st 'transport-cargo-ht ht)
          ht)))
  (define kinematic-anchors
    (or (hash-ref ring-st 'kinematic-anchors #f)
        (let ([ht (make-hasheqv)])
          (hash-set! ring-st 'kinematic-anchors ht)
          ht)))
  (define kinematic-hits
    (or (hash-ref ring-st 'kinematic-hits #f)
        (let ([ht (make-hasheq)])
          (hash-set! ring-st 'kinematic-hits ht)
          ht)))
  (define unupg-seen-ht
    (or (hash-ref ring-st 'unupg-seen-frame #f)
        (let ([ht (make-hasheq)])
          (hash-set! ring-st 'unupg-seen-frame ht)
          ht)))
  (define tech-first-seen-ht
    (or (hash-ref ring-st 'tech-first-seen-frame #f)
        (let ([ht (make-hasheq)])
          (hash-set! ring-st 'tech-first-seen-frame ht)
          ht)))
  (define (record-tech-first-seen! sym f)
    (define prev (hash-ref tech-first-seen-ht sym #f))
    (when (or (not (exact-integer? prev)) (< f prev))
      (hash-set! tech-first-seen-ht sym f)))
  (define killed-unit-counts-ht
    (let ([h (hash-ref ring-st 'killed-unit-counts #f)])
      (if (and (hash? h) (not (immutable? h)))
          h
          (let ([nh (make-hasheq)])
            (hash-set! ring-st 'killed-unit-counts nh)
            nh))))
  (define prev-dest-f (hash-ref ring-st 'recent-destroyed-last-frame -1)) ; physics: prior step frame
  (define dest-dt-sec
    (if (and (>= prev-dest-f 0) (> frame prev-dest-f)) ; physics: nonnegative elapsed frame delta
        (/ (exact->inexact (- frame prev-dest-f)) 22.4) ; physics: 22.4 Faster loops/sec
        0.0)) ; physics: zero elapsed time
  (define dest-decay-mult
    (if (> dest-dt-sec 0.0) ; physics: exponential decay over elapsed time
        (exp (- (/ dest-dt-sec 45.0))) ; physics: 45.0s rebuild-adjusted combat-loss decay time constant
        1.0)) ; physics: identity decay at dt=0
  (define cur-rec-dest-min
    (* dest-decay-mult (exact->inexact (hash-ref ring-st 'recent-destroyed-min 0.0)))) ; physics: decayed mineral losses
  (define cur-rec-dest-gas
    (* dest-decay-mult (exact->inexact (hash-ref ring-st 'recent-destroyed-gas 0.0)))) ; physics: decayed vespene losses
  (define known-ally-units
    (or (hash-ref ring-st 'known-ally-units #f)
        (let ([ht (make-hasheqv)])
          (hash-set! ring-st 'known-ally-units ht)
          ht)))
  (define known-ally-bldgs
    (or (hash-ref ring-st 'known-ally-bldgs #f)
        (let ([ht (make-hasheqv)])
          (hash-set! ring-st 'known-ally-bldgs ht)
          ht)))
  (define dead-ally-tags
    (or (hash-ref ring-st 'dead-ally-tags #f)
        (let ([st (mutable-seteqv)])
          (hash-set! ring-st 'dead-ally-tags st)
          st)))
  (define cur-own-wk-lost (hash-ref ring-st 'own-workers-lost 0)) ; physics: cumulative friendly worker deaths
  (define cur-own-army-lost (hash-ref ring-st 'own-army-val-lost 0)) ; physics: cumulative friendly army value lost
  (define cur-own-struct-lost (hash-ref ring-st 'own-struct-val-lost 0)) ; physics: cumulative friendly structure value lost
  (define cur-own-loss-evs (hash-ref ring-st 'own-loss-events '())) ; physics: sliding 60s friendly loss events
  (define cur-enemy-army-killed (hash-ref ring-st 'enemy-army-val-killed 0)) ; physics: cumulative enemy army value killed
  (define cur-enemy-struct-dest (hash-ref ring-st 'enemy-struct-val-destroyed 0)) ; physics: cumulative enemy structure value destroyed
  (define cur-enemy-kill-evs (hash-ref ring-st 'enemy-kill-events '())) ; physics: sliding 60s enemy kill events
  ;; Bilateral graph-based transition & morph/merge/cancel reconciliation (`lib/sc2-tech-graph.rkt`):
  ;; Uses `match-sc2-state-transitions` symmetrically on BOTH friendly and enemy entities so:
  ;;   - `Drone -> Zerg foundation`, `2x HT/DT -> Archon`, Zerg cocoons, building upgrades, and
  ;;     reversible mode toggles log ZERO false worker/army/structure deaths on both sides;
  ;;   - Unfinished Zerg building cancels (`bp < 0.99` + emerging `Drone`) log ONLY the 25%
  ;;     `cancel-fee-min` (`0` worker deaths, NOT added to `destroyed-tech`);
  ;;   - Sniped Zerg cocoons and genuine combat kills log full cumulative LotV costs.
  (define (ally-sym-is-structure? ctype)
    (or (hash-has-key? TOWNHALL-SYM-SET ctype)
        (hash-has-key? GEYSER-BLDG-SYM-SET ctype)
        (hash-has-key? PROD-FACILITY-SYM-SET ctype)
        (hash-has-key? HOME-TECH-BLDG-SYM-SET ctype)
        (not (not (memq ctype '(pylon supply-depot supply-depot-lowered bunker photon-cannon
                                shield-battery missile-turret spine-crawler spore-crawler
                                spine-crawler-uprooted spore-crawler-uprooted
                                barracks-flying factory-flying starport-flying
                                evolution-chamber engineering-bay
                                sensor-tower barracks-techlab barracks-reactor
                                factory-techlab factory-reactor starport-techlab starport-reactor))))))
  (define (resolve-obs-canon-sym raw-sym is-bldg?)
    (define gc (tracker-unit-str->canonical-sym raw-sym))
    (cond
      [(sc2-is-morph-cocoon? gc) gc]
      [(not (eq? gc 'unknown)) gc]
      [is-bldg? (sc2-canonical-structure-sym raw-sym)]
      [else (sc2-canonical-unit-sym raw-sym)]))
  (define dead-tags-this-step (mutable-seteqv))
  (define vanished-ally-list '())
  (define vanished-enemy-list '())
  (define vanished-ally-kind-ht (make-hasheqv))
  (define vanished-enemy-kind-ht (make-hasheqv))
  (for ([dtag (in-list dead-tags-now)]
        #:when (and (exact-integer? dtag) (> dtag 0))) ; physics: valid SC2 positive tag
    (set-add! dead-tags-this-step dtag)
    ;; Collect vanished friendly entities from `known-ally-units` / `known-ally-bldgs`
    (when (and (not (set-member? dead-ally-tags dtag))
               (or (hash-has-key? known-ally-units dtag)
                   (hash-has-key? known-ally-bldgs dtag)))
      (set-add! dead-ally-tags dtag)
      (cond
        [(hash-has-key? known-ally-units dtag)
         (define arec (hash-ref known-ally-units dtag))
         (define actype (vector-ref arec 0))
         (define aux (vector-ref arec 1))
         (define auy (vector-ref arec 2))
         (define amin (if (>= (vector-length arec) 7) (vector-ref arec 5) (vector-ref arec 3))) ; physics: stored unit mineral cost
         (define agas (if (>= (vector-length arec) 7) (vector-ref arec 6) 0)) ; physics: stored unit gas cost
         (hash-remove! known-ally-units dtag)
         (unless (attrition-excluded-sym? actype)
           (hash-set! vanished-ally-kind-ht dtag (cons 'unit arec))
           (set! vanished-ally-list
                 (cons (sc2-obs-entity dtag actype aux auy 1.0 amin agas) ; physics: 1.0 completed unit progress
                       vanished-ally-list)))]
        [(hash-has-key? known-ally-bldgs dtag)
         (define brec (hash-ref known-ally-bldgs dtag))
         (define sct (vector-ref brec 0))
         (define abx (vector-ref brec 1))
         (define aby (vector-ref brec 2))
         (define abprog (if (>= (vector-length brec) 5) (vector-ref brec 4) 1.0)) ; physics: stored build progress
         (define bmin (if (>= (vector-length brec) 7) (vector-ref brec 5) (vector-ref brec 3))) ; physics: stored structure mineral cost
         (define bgas (if (>= (vector-length brec) 7) (vector-ref brec 6) 0)) ; physics: stored structure gas cost
         (hash-remove! known-ally-bldgs dtag)
         (unless (attrition-excluded-sym? sct)
           (hash-set! vanished-ally-kind-ht dtag (cons 'bldg brec))
           (set! vanished-ally-list
                 (cons (sc2-obs-entity dtag sct abx aby abprog bmin bgas)
                       vanished-ally-list)))]))
    ;; Collect vanished enemy entities from `known-units` / `known-bldgs`
    (unless (set-member? dead-tags dtag)
      (set-add! dead-tags dtag)
      (hash-remove! kinematic-anchors dtag)
      (cond
        [(hash-has-key? known-units dtag)
         (define rec (hash-ref known-units dtag))
         (define raw-ut (hash-ref raw-unit-types dtag (tracked-enemy-unit-type rec)))
         (define ut (tracked-enemy-unit-type rec))
         (define ecanon (resolve-obs-canon-sym raw-ut #f))
         (hash-remove! known-units dtag)
         (hash-remove! raw-unit-types dtag)
         (hash-remove! transport-cargo-ht dtag)
         (unless (or (attrition-excluded-sym? ut) (attrition-excluded-sym? ecanon))
           (hash-set! vanished-enemy-kind-ht dtag (cons 'unit rec))
           (set! vanished-enemy-list
                 (cons (sc2-obs-entity dtag
                                       ecanon
                                       (tracked-enemy-unit-x rec)
                                       (tracked-enemy-unit-y rec)
                                       1.0 ; physics: 1.0 unit progress
                                       (tracked-enemy-unit-min-cost rec)
                                       (tracked-enemy-unit-gas-cost rec))
                       vanished-enemy-list)))]
        [(hash-has-key? known-bldgs dtag)
         (define rec (hash-ref known-bldgs dtag))
         (define ct (tracked-enemy-bldg-canon-type rec))
         (define bt (tracked-enemy-bldg-type rec))
         (define ecanon (resolve-obs-canon-sym bt #t))
         (hash-remove! known-bldgs dtag)
         (unless (or (attrition-excluded-sym? ct) (attrition-excluded-sym? bt) (attrition-excluded-sym? ecanon))
           (hash-set! vanished-enemy-kind-ht dtag (cons 'bldg rec))
           (set! vanished-enemy-list
                 (cons (sc2-obs-entity dtag
                                       ecanon
                                       (tracked-enemy-bldg-x rec)
                                       (tracked-enemy-bldg-y rec)
                                       (tracked-enemy-bldg-build-progress rec)
                                       (tracked-enemy-bldg-min-cost rec)
                                       (tracked-enemy-bldg-gas-cost rec))
                       vanished-enemy-list)))])))

  (define any-vanished-uprooted-ally?
    (for/or ([ve (in-list vanished-ally-list)])
      (memq (sc2-obs-entity-sym ve) '(spine-crawler-uprooted spore-crawler-uprooted))))
  (define any-vanished-uprooted-enemy?
    (for/or ([ve (in-list vanished-enemy-list)])
      (memq (sc2-obs-entity-sym ve) '(spine-crawler-uprooted spore-crawler-uprooted))))

  ;; Candidate newly appearing or type-changed entities for transition matching
  (define new-ally-cands
    (if (null? vanished-ally-list)
        '()
        (let ([seen-cand-tags (mutable-seteqv)]
              [acc '()])
          (for ([au (in-list ally-units)] #:when (hash? au))
            (define atag (hash-ref au 'id 0))
            (define autype (unit-type-sym au))
            (when (and (exact-integer? atag)
                       (> atag 0) ; physics: valid positive SC2 tag
                       (not (set-member? dead-tags-this-step atag))
                       (not (set-member? seen-cand-tags atag))
                       (not (attrition-excluded-unit-hash? au autype)))
              (define is-b? (ally-sym-is-structure? (sc2-canonical-structure-sym autype)))
              (define csym (resolve-obs-canon-sym autype is-b?))
              (define prev-u (hash-ref known-ally-units atag #f))
              (define prev-b (hash-ref known-ally-bldgs atag #f))
              (define prev-sym
                (cond [prev-u (vector-ref prev-u 0)]
                      [prev-b (vector-ref prev-b 0)]
                      [else #f]))
              (define bp (max 0.0 (min 1.0 (exact->inexact (hash-ref au 'build-progress 1.0))))) ; physics: [0,1] build progress
              (when (and (or (not prev-sym) (not (eq? prev-sym csym)))
                         (or (not (sc2-foundation-consumes-worker? csym))
                             (< bp 0.55) ; physics: newly started Zerg foundation progress guard
                             (and any-vanished-uprooted-ally?
                                  (memq csym '(spine-crawler spore-crawler)))))
                (set-add! seen-cand-tags atag)
                (define-values (cm cg) (entity-cumulative-min-gas csym))
                (set! acc
                      (cons (sc2-obs-entity atag
                                            csym
                                            (exact->inexact (hash-ref au 'x base-x))
                                            (exact->inexact (hash-ref au 'y base-y))
                                            bp cm cg)
                            acc)))))
          (for ([ab (in-list ally-bldgs)] #:when (hash? ab))
            (define atag (hash-ref ab 'id 0))
            (define abtype (unit-type-sym ab))
            (when (and (exact-integer? atag)
                       (> atag 0) ; physics: valid positive SC2 tag
                       (not (eq? abtype 'creep-tumor-burrowed))
                       (not (eq? abtype 'creep-tumor))
                       (not (eq? abtype 'creep-tumor-queen))
                       (not (set-member? dead-tags-this-step atag))
                       (not (set-member? seen-cand-tags atag))
                       (not (attrition-excluded-unit-hash? ab abtype)))
              (define csym (resolve-obs-canon-sym abtype #t))
              (define prev-b (hash-ref known-ally-bldgs atag #f))
              (define prev-sym (and prev-b (vector-ref prev-b 0)))
              (define bp (max 0.0 (min 1.0 (exact->inexact (hash-ref ab 'build-progress 1.0))))) ; physics: [0,1] build progress
              (when (and (or (not prev-sym) (not (eq? prev-sym csym)))
                         (or (not (sc2-foundation-consumes-worker? csym))
                             (< bp 0.55) ; physics: newly started Zerg foundation progress guard
                             (and any-vanished-uprooted-ally?
                                  (memq csym '(spine-crawler spore-crawler)))))
                (set-add! seen-cand-tags atag)
                (define-values (cm cg) (entity-cumulative-min-gas csym))
                (set! acc
                      (cons (sc2-obs-entity atag
                                            csym
                                            (exact->inexact (hash-ref ab 'x base-x))
                                            (exact->inexact (hash-ref ab 'y base-y))
                                            bp cm cg)
                            acc)))))
          (reverse acc))))

  (define new-enemy-cands
    (if (null? vanished-enemy-list)
        '()
        (let ([seen-cand-tags (mutable-seteqv)]
              [acc '()])
          (for ([eu (in-list enemy-units)] #:when (hash? eu))
            (define etag (hash-ref eu 'id 0))
            (define eutype (unit-type-sym eu))
            (define halluc? (or (hash-ref eu 'is-hallucination #f) (hash-ref eu 'hallucination #f)))
            (when (and (exact-integer? etag)
                       (> etag 0) ; physics: valid positive SC2 tag
                       (not halluc?)
                       (not (set-member? dead-tags-this-step etag))
                       (not (set-member? seen-cand-tags etag))
                       (not (attrition-excluded-unit-hash? eu eutype)))
              (define csym (resolve-obs-canon-sym eutype #f))
              (define prev-u (hash-ref known-units etag #f))
              (define prev-raw (and prev-u (hash-ref raw-unit-types etag (tracked-enemy-unit-type prev-u))))
              (define prev-sym (and prev-raw (resolve-obs-canon-sym prev-raw #f)))
              (define bp (max 0.0 (min 1.0 (exact->inexact (hash-ref eu 'build-progress 1.0))))) ; physics: [0,1] build progress
              (when (and (or (not prev-sym) (not (eq? prev-sym csym)))
                         (or (not (sc2-foundation-consumes-worker? csym))
                             (< bp 0.65) ; physics: in-progress enemy Zerg foundation guard
                             (and any-vanished-uprooted-enemy?
                                  (memq csym '(spine-crawler spore-crawler)))))
                (set-add! seen-cand-tags etag)
                (define-values (cm cg) (entity-cumulative-min-gas csym))
                (set! acc
                      (cons (sc2-obs-entity etag
                                            csym
                                            (exact->inexact (hash-ref eu 'x enemy-x))
                                            (exact->inexact (hash-ref eu 'y enemy-y))
                                            bp cm cg)
                            acc)))))
          (for ([eb (in-list enemy-bldgs)] #:when (hash? eb))
            (define etag (hash-ref eb 'id 0))
            (define ebtype (unit-type-sym eb))
            (define halluc?
              (or (eq? (hash-ref eb 'is-hallucination #f) #t)
                  (eq? (hash-ref eb 'hallucination #f) #t)
                  (eq? (hash-ref eb 'hallucination? #f) #t)
                  (eq? ebtype 'hallucination)))
            (when (and (exact-integer? etag)
                       (> etag 0) ; physics: valid positive SC2 tag
                       (not halluc?)
                       (not (set-member? dead-tags-this-step etag))
                       (not (set-member? seen-cand-tags etag))
                       (not (free-summon-unit-sym? ebtype)))
              (define csym (resolve-obs-canon-sym ebtype #t))
              (define prev-b (hash-ref known-bldgs etag #f))
              (define prev-sym (and prev-b (resolve-obs-canon-sym (tracked-enemy-bldg-type prev-b) #t)))
              (define bp (max 0.0 (min 1.0 (exact->inexact (hash-ref eb 'build-progress 1.0))))) ; physics: [0,1] build progress
              (when (and (or (not prev-sym) (not (eq? prev-sym csym)))
                         (or (not (sc2-foundation-consumes-worker? csym))
                             (< bp 0.65) ; physics: in-progress enemy Zerg foundation guard
                             (and any-vanished-uprooted-enemy?
                                  (memq csym '(spine-crawler spore-crawler)))))
                (set-add! seen-cand-tags etag)
                (define-values (cm cg) (entity-cumulative-min-gas csym))
                (set! acc
                      (cons (sc2-obs-entity etag
                                            csym
                                            (exact->inexact (hash-ref eb 'x enemy-x))
                                            (exact->inexact (hash-ref eb 'y enemy-y))
                                            bp cm cg)
                            acc)))))
          (reverse acc))))

  ;; Execute friendly state-transition matching & genuine-death attribution
  (define carried-ally-cost-ht (make-hasheqv))
  (when (pair? vanished-ally-list)
    (define-values (ally-genuine-deaths ally-transitions _ally-wcons _ally-cfee)
      (match-sc2-state-transitions (reverse vanished-ally-list) new-ally-cands))
    (for ([tr (in-list ally-transitions)])
      (define tkind (sc2-matched-transition-kind tr))
      (define out-e (sc2-matched-transition-out-entity tr))
      (when (eq? tkind 'merge)
        (hash-set! carried-ally-cost-ht
                   (sc2-obs-entity-tag out-e)
                   (cons (sc2-matched-transition-carried-min tr)
                         (sc2-matched-transition-carried-gas tr))))
      (when (eq? tkind 'cancel)
        (define fee (sc2-matched-transition-cancel-fee-min tr))
        (when (> fee 0) ; physics: positive 25% Zerg building cancel mineral penalty
          (set! cur-own-struct-lost (+ cur-own-struct-lost fee))
          (set! cur-own-loss-evs (cons (cons frame fee) cur-own-loss-evs)))))
    (for ([gd (in-list ally-genuine-deaths)])
      (define gtag (sc2-obs-entity-tag gd))
      (define info (hash-ref vanished-ally-kind-ht gtag #f))
      (define gkind (if info (car info) 'unit))
      (define gm (sc2-obs-entity-min-cost gd))
      (define gg (sc2-obs-entity-gas-cost gd))
      (define gcost (+ gm gg))
      (cond
        [(eq? gkind 'bldg)
         (when (> gcost 0) ; physics: positive friendly structure cost
           (set! cur-own-struct-lost (+ cur-own-struct-lost gcost))
           (set! cur-own-loss-evs (cons (cons frame gcost) cur-own-loss-evs)))]
        [else
         (define arec (and info (cdr info)))
         (define actype (if arec (vector-ref arec 0) (sc2-obs-entity-sym gd)))
         (define ais-w? (if arec (vector-ref arec 4) (hash-has-key? WORKER-SYM-SET actype)))
         (cond
           [ais-w?
            (set! cur-own-wk-lost (add1 cur-own-wk-lost))
            (set! cur-own-loss-evs (cons (cons frame 50) cur-own-loss-evs))] ; physics: 50M friendly worker cost
           [(eq? actype 'overlord)
            (when (> gcost 0) ; physics: positive Overlord supply cost
              (set! cur-own-struct-lost (+ cur-own-struct-lost gcost))
              (set! cur-own-loss-evs (cons (cons frame gcost) cur-own-loss-evs)))]
           [(> gcost 0) ; physics: positive friendly combat/cocoon/support cost
            (set! cur-own-army-lost (+ cur-own-army-lost gcost))
            (set! cur-own-loss-evs (cons (cons frame gcost) cur-own-loss-evs))])])))

  ;; Execute enemy state-transition matching & genuine-death attribution
  (define carried-enemy-cost-ht (make-hasheqv))
  (when (pair? vanished-enemy-list)
    (define-values (enemy-genuine-deaths enemy-transitions _enemy-wcons _enemy-cfee)
      (match-sc2-state-transitions (reverse vanished-enemy-list) new-enemy-cands))
    (for ([tr (in-list enemy-transitions)])
      (define tkind (sc2-matched-transition-kind tr))
      (define out-e (sc2-matched-transition-out-entity tr))
      (when (eq? tkind 'merge)
        (hash-set! carried-enemy-cost-ht
                   (sc2-obs-entity-tag out-e)
                   (cons (sc2-matched-transition-carried-min tr)
                         (sc2-matched-transition-carried-gas tr))))
      (when (eq? tkind 'cancel)
        (define fee (sc2-matched-transition-cancel-fee-min tr))
        (when (> fee 0) ; physics: positive 25% enemy Zerg building cancel mineral penalty
          (set! cur-enemy-struct-dest (+ cur-enemy-struct-dest fee))
          (set! cur-enemy-kill-evs (cons (cons frame fee) cur-enemy-kill-evs))
          (hash-update! ring-st 'destroyed-struct-min (lambda (v) (+ v fee)) 0)
          (set-opponent-world-model-confirmed-destroyed-min!
           owm (+ (opponent-world-model-confirmed-destroyed-min owm) fee)))))
    (for ([gd (in-list enemy-genuine-deaths)])
      (define gtag (sc2-obs-entity-tag gd))
      (define gsym (sc2-obs-entity-sym gd))
      (define gm (sc2-obs-entity-min-cost gd))
      (define gg (sc2-obs-entity-gas-cost gd))
      (define gval (+ gm gg))
      (define info (hash-ref vanished-enemy-kind-ht gtag #f))
      (define gkind (if info (car info) 'unit))
      (cond
        [(eq? gkind 'bldg)
         (define rec (cdr info))
         (define ct (tracked-enemy-bldg-canon-type rec))
         (set-add! destroyed-tech ct)
         (when (> gval 0) ; physics: positive destroyed enemy structure value
           (set! cur-enemy-struct-dest (+ cur-enemy-struct-dest gval))
           (set! cur-enemy-kill-evs (cons (cons frame gval) cur-enemy-kill-evs)))
         (hash-update! ring-st 'destroyed-struct-min (lambda (v) (+ v gm)) 0) ; physics: verified destroyed structure minerals
         (hash-update! ring-st 'destroyed-struct-gas (lambda (v) (+ v gg)) 0) ; physics: verified destroyed structure vespene
         (set-opponent-world-model-confirmed-destroyed-min!
          owm (+ (opponent-world-model-confirmed-destroyed-min owm) gm))
         (set-opponent-world-model-confirmed-destroyed-gas!
          owm (+ (opponent-world-model-confirmed-destroyed-gas owm) gg))]
        [else
         (define rec (and info (cdr info)))
         (define ut (if rec (tracked-enemy-unit-type rec) gsym))
         (set-opponent-world-model-confirmed-destroyed-min!
          owm (+ (opponent-world-model-confirmed-destroyed-min owm) gm))
         (set-opponent-world-model-confirmed-destroyed-gas!
          owm (+ (opponent-world-model-confirmed-destroyed-gas owm) gg))
         (cond
           [(hash-has-key? WORKER-SYM-SET ut)
            (set-opponent-world-model-workers-killed!
             owm (add1 (opponent-world-model-workers-killed owm)))]
           [(eq? ut 'overlord)
            (set! cur-enemy-struct-dest (+ cur-enemy-struct-dest 100)) ; physics: 100M enemy Overlord supply cost
            (set! cur-enemy-kill-evs (cons (cons frame 100) cur-enemy-kill-evs))] ; physics: 100M enemy Overlord kill event
           [else
            (when (> gval 0) ; physics: positive killed enemy combat/cocoon/support value
              (set! cur-enemy-army-killed (+ cur-enemy-army-killed gval))
              (set! cur-enemy-kill-evs (cons (cons frame gval) cur-enemy-kill-evs)))
            (unless (memq ut '(overlord-transport dropperlord transport-overlord-cocoon))
              (hash-update! killed-unit-counts-ht ut add1 0) ; physics: cumulative killed unit count by type
              (unless (memq ut '(observer overseer overlord-cocoon))
                (set! cur-rec-dest-min (+ cur-rec-dest-min (exact->inexact gm)))
                (set! cur-rec-dest-gas (+ cur-rec-dest-gas (exact->inexact gg)))))])])))

  ;; Register currently alive friendly units and structures (4-frame/4-step cadence position refresh, 0 steady-state vec allocs!)
  (define raw-ally-sym-ht
    (hash-ref! ring-st 'raw-ally-sym-ht (lambda () (make-hasheqv))))
  (define last-ally-vec-sync-f (hash-ref ring-st 'last-ally-vec-sync-f -1000))
  (define refresh-ally-pos?
    (or (pair? dead-tags-now)
        (< frame last-ally-vec-sync-f)
        (>= (- frame last-ally-vec-sync-f) 16))) ; governor-param: 16f (4 ladder steps @ 4f/step) ally vec refresh cadence
  (when refresh-ally-pos?
    (hash-set! ring-st 'last-ally-vec-sync-f frame))
  (define detectors '())
  (define (record-detector! u)
    (when (and (>= (hash-ref u 'build-progress 1.0) SC2-BUILD-COMPLETE-PROGRESS)
               (hash-ref u 'powered? #t)
               (not (or (hash-ref u 'is-hallucination #f)
                        (hash-ref u 'hallucination #f)
                        (hash-ref u 'hallucination? #f)))
               (real? (hash-ref u 'x #f)) (real? (hash-ref u 'y #f)))
      (set! detectors (cons u detectors))))
  (for ([au (in-list ally-units)] #:when (hash? au))
    (define atag (hash-ref au 'id 0))
    (define autype (unit-type-sym au))
    (when (memq autype SC2-MOBILE-DETECTOR-SYMS) (record-detector! au))
    (when (and (exact-integer? atag) (> atag 0) ; physics: valid positive SC2 tag
               (not (memq autype '(creep-tumor-burrowed creep-tumor creep-tumor-queen larva egg))))
      (define prev-u (hash-ref known-ally-units atag #f))
      (define carried (hash-ref carried-ally-cost-ht atag #f))
      (cond
        [(and prev-u (not carried)
              (eq? (hash-ref raw-ally-sym-ht atag #f) autype)
              (not (set-member? dead-tags-this-step atag))
              (not (set-member? dead-ally-tags atag)))
         (when refresh-ally-pos?
           (vector-set! prev-u 1 (exact->inexact (hash-ref au 'x base-x)))
           (vector-set! prev-u 2 (exact->inexact (hash-ref au 'y base-y))))]
        [(and (not (set-member? dead-tags-this-step atag))
              (not (set-member? dead-ally-tags atag))
              (not (attrition-excluded-unit-hash? au autype)))
         (hash-set! raw-ally-sym-ht atag autype)
         (define aux (exact->inexact (hash-ref au 'x base-x)))
         (define auy (exact->inexact (hash-ref au 'y base-y)))
         (cond
           [(ally-sym-is-structure? (sc2-canonical-structure-sym autype))
            (define sct (resolve-obs-canon-sym autype #t))
            (define abprog (max 0.0 (min 1.0 (exact->inexact (hash-ref au 'build-progress 1.0))))) ; physics: [0,1] progress
            (define-values (bm bg) (entity-cumulative-min-gas sct))
            (hash-set! known-ally-bldgs atag (vector sct aux auy (+ bm bg) abprog bm bg))]
           [else
            (define actype (resolve-obs-canon-sym autype #f))
            (define ais-w? (hash-has-key? WORKER-SYM-SET actype))
            (define-values (um ug)
              (cond
                [ais-w? (values 50 0)] ; physics: 50M/0G worker cost
                [carried (values (car carried) (cdr carried))]
                [(and prev-u (eq? (vector-ref prev-u 0) actype) (>= (vector-length prev-u) 7))
                 (values (vector-ref prev-u 5) (vector-ref prev-u 6))]
                [else (entity-cumulative-min-gas actype)]))
            (hash-set! known-ally-units atag (vector actype aux auy (+ um ug) ais-w? um ug))])])))
  (for ([ab (in-list ally-bldgs)] #:when (hash? ab))
    (define atag (hash-ref ab 'id 0))
    (define abtype (unit-type-sym ab))
    (when (memq abtype SC2-STATIC-DETECTOR-SYMS) (record-detector! ab))
    (when (and (exact-integer? atag) (> atag 0) ; physics: valid positive SC2 tag
               (not (memq abtype '(creep-tumor-burrowed creep-tumor creep-tumor-queen))))
      (define prev-b (hash-ref known-ally-bldgs atag #f))
      (cond
        [(and prev-b (eq? (hash-ref raw-ally-sym-ht atag #f) abtype)
              (not (set-member? dead-tags-this-step atag))
              (not (set-member? dead-ally-tags atag)))
         (when refresh-ally-pos?
           (vector-set! prev-b 1 (exact->inexact (hash-ref ab 'x base-x)))
           (vector-set! prev-b 2 (exact->inexact (hash-ref ab 'y base-y)))
           (vector-set! prev-b 4 (max 0.0 (min 1.0 (exact->inexact (hash-ref ab 'build-progress 1.0))))))] ; physics: [0,1] progress
        [(and (not (set-member? dead-tags-this-step atag))
              (not (set-member? dead-ally-tags atag))
              (not (attrition-excluded-unit-hash? ab abtype)))
         (hash-set! raw-ally-sym-ht atag abtype)
         (define sct (resolve-obs-canon-sym abtype #t))
         (define abx (exact->inexact (hash-ref ab 'x base-x)))
         (define aby (exact->inexact (hash-ref ab 'y base-y)))
         (define abprog (max 0.0 (min 1.0 (exact->inexact (hash-ref ab 'build-progress 1.0))))) ; physics: [0,1] progress
         (define-values (bm bg) (entity-cumulative-min-gas sct))
         (hash-set! known-ally-bldgs atag (vector sct abx aby (+ bm bg) abprog bm bg))])))
  (hash-set! ring-st 'recent-destroyed-min cur-rec-dest-min)
  (hash-set! ring-st 'recent-destroyed-gas cur-rec-dest-gas)
  (hash-set! ring-st 'recent-destroyed-last-frame frame)
  (define active-summon-cnt 0) ; physics: count of currently visible free summons across units and structures

  ;; Step B: Ingest currently observed enemy structures
  ;; L86D: Spatial dedup across SC2 Protobuf `Snapshot` tag-churn! Every time an enemy structure
  ;; enters fog of war, SC2 assigns a brand-new `Snapshot` tag ID (and morphs change type).
  ;; Before inserting `tag`, evict any existing `old-tag != tag` of the same structure family
  ;; within footprint-safe radius (`4.0t` for TownHalls/Geysers, `1.5t` for 2x2 structures so
  ;; adjacent 2.0t side-by-side Turrets/Cannons/Pylons never merge, `2.5t` for 3x3+ structures),
  ;; carrying forward earliest `start-f`, `ready-f`, max `build-progress` (same type), and lowest
  ;; positive `vespene-contents` WITHOUT poisoning `dead-tags`!
  (define (same-bldg-family? ct1 ct2)
    (or (sc2-same-identity-family? ct1 ct2)
        (and (hash-has-key? GEYSER-BLDG-SYM-SET ct1)
             (hash-has-key? GEYSER-BLDG-SYM-SET ct2))))
  ;; Tumors occupy one tile. A neighbor one tile away is a different
  ;; structure. A snapshot, a new spawn and the burrowed form can all
  ;; report the same tile with different tags. Index remembered positions
  ;; only on frames where a previously unknown tumor tag arrives.
  (define (tumor? sym)
    (memq sym '(creep-tumor creep-tumor-burrowed creep-tumor-queen)))
  (define tumor-by-tile #f)
  (define (tumor-tile x y) (cons (exact-floor x) (exact-floor y)))
  (define (previous-tumor tile)
    (unless tumor-by-tile
      (set! tumor-by-tile (make-hash))
      (for ([(id rec) (in-hash known-bldgs)]
            #:when (tumor? (tracked-enemy-bldg-type rec)))
        (hash-set! tumor-by-tile
                   (tumor-tile (tracked-enemy-bldg-x rec) (tracked-enemy-bldg-y rec)) id)))
    (hash-ref tumor-by-tile tile #f))
  (define (bldg-dedup-r2 ct)
    (cond
      [(or (hash-has-key? TOWNHALL-SYM-SET ct)
           (hash-has-key? GEYSER-BLDG-SYM-SET ct))
       16.0] ; 4.0t (distinct TownHalls >= 5.0t, distinct Geysers >= 5.0t)
      [(memq ct '(pylon supply-depot photon-cannon shield-battery missile-turret
                  spine-crawler spore-crawler sensor-tower dark-shrine))
       2.25] ; 1.5t (distinct adjacent 2x2 buildings are >= 2.0t apart -> dist2 >= 4.0)
      [else
       6.25])) ; 2.5t (distinct adjacent 3x3+ buildings are >= 3.0t apart -> dist2 >= 9.0)
  (define seen-bldg-tags-now (mutable-seteqv))
  (define live-seen-bldg-tags-now (mutable-seteqv))
  (for ([b (in-list enemy-bldgs)] #:when (hash? b))
    (define tag (hash-ref b 'id 0))
    (define btype (unit-type-sym b))
    (define b-snapshot?
      (or (eq? (hash-ref b 'snapshot? #f) #t)
          (equal? (hash-ref b 'display-type 1) 2)))
    (define bx0 (exact->inexact (hash-ref b 'x enemy-x)))
    (define by0 (exact->inexact (hash-ref b 'y enemy-y)))
    (define bprog0 (max 0.0 (min 1.0 (exact->inexact (hash-ref b 'build-progress 1.0)))))
    (define b-incomplete-snap? (and b-snapshot? (< bprog0 SC2-BUILD-COMPLETE-PROGRESS))) ; physics: only incomplete fog snapshots lack completion confirmation
    (define ctype0 (sc2-canonical-structure-sym btype))
    (define decayed-pts0 (hash-ref ring-st 'decayed-ghost-th-pts '()))
    (define decayed-ghost-snap?
      (and b-snapshot?
           (< bprog0 0.99)
           (hash-has-key? TOWNHALL-SYM-SET ctype0)
           (for/or ([dpt (in-list decayed-pts0)])
             (<= (dist2 bx0 by0 (car dpt) (cdr dpt)) 100.0)))) ; physics: 10.0t^2 decayed ghost TH pad match
    (when (and (not decayed-ghost-snap?)
               (pair? decayed-pts0)
               (hash-has-key? TOWNHALL-SYM-SET ctype0)
               (or (not b-snapshot?) (>= bprog0 0.99)))
      (hash-set! ring-st 'decayed-ghost-th-pts
                 (filter (lambda (dpt) (> (dist2 bx0 by0 (car dpt) (cdr dpt)) 100.0)) ; physics: 10.0t^2 pad match
                         decayed-pts0)))
    (define b-halluc?
      (or (eq? (hash-ref b 'is-hallucination #f) #t)
          (eq? (hash-ref b 'hallucination #f) #t)
          (eq? (hash-ref b 'hallucination? #f) #t)
          (eq? btype 'hallucination)))
    (define fresh-tile
      (and (tumor? btype) (exact-positive-integer? tag)
           (not b-halluc?) (not (set-member? dead-tags-this-step tag))
           (not (hash-has-key? known-bldgs tag))
           (tumor-tile bx0 by0)))
    (define tile-owner (and fresh-tile (previous-tumor fresh-tile)))
    (cond
      [decayed-ghost-snap? (void)]
      [(and b-snapshot? tile-owner (set-member? live-seen-bldg-tags-now tile-owner))
       (void)]
      [(or b-halluc? (free-summon-unit-sym? btype))
       (set! active-summon-cnt (add1 active-summon-cnt))
       (unless b-halluc?
         (for ([p (in-list (implied-tech-prereqs btype))])
           (set-add! implied-set p)))]
      [(and (exact-integer? tag) (> tag 0) (not (set-member? dead-tags-this-step tag)))
       (set-add! seen-bldg-tags-now tag)
       (unless b-snapshot?
         (set-add! live-seen-bldg-tags-now tag))
       (define prev-direct (hash-ref known-bldgs tag #f))
       (define bx bx0)
       (define by by0)
       (define bhp (max 1 (exact-round (hash-ref b 'hp 500)))) ; physics: 500 fallback building HP
       (define bprog bprog0)
       (define vcont (hash-ref b 'vespene-contents 0))
       (define act? (not (not (or (hash-ref b 'active? #f) (hash-ref b 'active #f)))))
       (define prox? (not (not (hash-ref b 'is-proxy? #f))))
       (cond
         ;; L86E O(1) Fast Path (~99% of calls): already-tracked tag with unchanged type skips
         ;; full-hash spatial dedup scan, `implied-tech-prereqs`, and `near-pad` scan completely!
         [(and prev-direct (eq? (tracked-enemy-bldg-type prev-direct) btype))
          (define old-vcont (tracked-enemy-bldg-vespene-contents prev-direct))
          (define best-vcont
            (cond
              [(and (exact-integer? vcont) (> vcont 0))
               (if (> old-vcont 0) (min vcont old-vcont) vcont)]
              [(> old-vcont 0) old-vcont]
              [else 0]))
          (define eff-seen-f
            (if b-incomplete-snap? (tracked-enemy-bldg-last-seen-frame prev-direct) frame))
          ;; A stalled SCV can move completion later. Keep the original
          ;; foundation time and never advance the clock on a fog snapshot.
          (define old-progress (tracked-enemy-bldg-build-progress prev-direct))
          (define progress (if b-incomplete-snap? old-progress (max bprog old-progress)))
          (define old-ready (tracked-enemy-bldg-ready-frame prev-direct))
          (define ready
            (cond [b-incomplete-snap? old-ready]
                  [(>= progress SC2-BUILD-COMPLETE-PROGRESS) (min frame old-ready)]
                  [else (+ frame (remaining-build-frames ctype0 progress))]))
          (hash-set! known-bldgs tag
                     (tracked-enemy-bldg tag
                                         btype
                                         (tracked-enemy-bldg-canon-type prev-direct)
                                         bx by bhp
                                         progress
                                         (tracked-enemy-bldg-start-frame prev-direct)
                                         ready
                                         best-vcont
                                         act? prox? eff-seen-f
                                         (tracked-enemy-bldg-min-cost prev-direct)
                                         (tracked-enemy-bldg-gas-cost prev-direct)))]
        [else
         (define ctype (sc2-canonical-structure-sym btype))
         (when (eq? ctype 'warp-gate)
           (set-add! observed-upgs 'warp-gate-research))
         (when (set-member? dead-tags tag)
           (set-remove! dead-tags tag))
         (set-remove! destroyed-tech ctype)
         (for ([p (in-list (implied-tech-prereqs ctype))])
           (set-add! implied-set p))
         ;; Spatial dedup ONLY runs on genuinely new/Snapshot tags (`not prev-direct`)!
         (define replaced-recs
           (cond
             [prev-direct '()]
             [fresh-tile
              (hash-set! tumor-by-tile fresh-tile tag)
              (if tile-owner (list (cons tile-owner (hash-ref known-bldgs tile-owner))) '())]
             [else
              (define dedup-r2 (bldg-dedup-r2 ctype))
              (for/list ([(old-tag old-rec) (in-hash known-bldgs)]
                         #:when (and (not (= old-tag tag))
                                     (same-bldg-family? (tracked-enemy-bldg-canon-type old-rec) ctype)
                                     (let ([d2 (dist2 bx by (tracked-enemy-bldg-x old-rec) (tracked-enemy-bldg-y old-rec))])
                                       (if (set-member? seen-bldg-tags-now old-tag)
                                           (<= d2 1.0)
                                           (<= d2 dedup-r2)))))
                (cons old-tag old-rec))]))
         (for ([pair (in-list replaced-recs)])
           (hash-remove! known-bldgs (car pair)))
         (define prior-recs
           (if prev-direct
               (cons prev-direct (map cdr replaced-recs))
               (map cdr replaced-recs)))
         (define b-frames (structure-build-frames ctype))
         (define start-f
           (if (pair? prior-recs)
               (apply min (map tracked-enemy-bldg-start-frame prior-recs))
               (cond
                 [(< bprog SC2-BUILD-COMPLETE-PROGRESS)
                  (max 0 (- frame (exact-round (* bprog b-frames))))]
                 [else
                  ;; Seen already completed: bound earliest start by pad `last-cleared-frame` if near a pad
                  (define near-pad
                    (for/first ([pd (in-list (opponent-world-model-pads owm))]
                                #:when (<= (dist2 bx by (pad-belief-entry-x pd) (pad-belief-entry-y pd)) 144.0))
                      pd))
                  (if (and near-pad (> (pad-belief-entry-last-cleared-frame near-pad) 0))
                      (pad-belief-entry-last-cleared-frame near-pad)
                      (max 0 (- frame b-frames)))])))
         (define best-bprog
           (for/fold ([bp bprog]) ([pr (in-list prior-recs)])
             (if (eq? (tracked-enemy-bldg-canon-type pr) ctype)
                 (max bp (tracked-enemy-bldg-build-progress pr))
                 bp)))
         ;; A Hatchery retains its original expansion date during a Lair
         ;; morph. The Lair itself cannot be ready before its morph ends.
         (define same-ready
           (for/fold ([rf #f]) ([pr (in-list prior-recs)]
                                 #:when (eq? (tracked-enemy-bldg-canon-type pr) ctype))
             (define old (tracked-enemy-bldg-ready-frame pr))
             (if rf (min rf old) old)))
         (define ready-f
           (cond
             [(and b-incomplete-snap? same-ready) same-ready]
             [(< best-bprog SC2-BUILD-COMPLETE-PROGRESS)
              (+ frame (exact-round (* (- 1.0 best-bprog) b-frames)))]
             [same-ready (min frame same-ready)]
             [(pair? prior-recs) frame]
             [else (min frame (+ start-f b-frames))]))
         ;; Preserve lowest observed positive vespene-contents (`snapshot` buildings often report 0)
         (define best-vcont
           (let ([pos-vals
                  (append (if (and (exact-integer? vcont) (> vcont 0)) (list vcont) '())
                          (for/list ([pr (in-list prior-recs)]
                                     #:when (> (tracked-enemy-bldg-vespene-contents pr) 0))
                            (tracked-enemy-bldg-vespene-contents pr)))])
             (if (pair? pos-vals) (apply min pos-vals) 0)))
         (define-values (bldg-cum-m bldg-cum-g) (entity-cumulative-min-gas ctype))
         (define eff-seen-f2
           (if (and b-incomplete-snap? (pair? prior-recs))
               (apply max (map tracked-enemy-bldg-last-seen-frame prior-recs))
               frame))
         (hash-set! known-bldgs tag
                    (tracked-enemy-bldg tag btype ctype bx by bhp best-bprog start-f ready-f
                                        best-vcont act? prox? eff-seen-f2
                                        bldg-cum-m
                                        bldg-cum-g))
         (record-tech-first-seen! ctype ready-f)
         (when (eq? ctype 'hydralisk-den)
           (record-tech-first-seen! 'hydralisk-tech ready-f))])]))

  ;; Step C: Sight-clear static structures that disappeared while in our direct footprint vision.
  ;; L85B: Ground scouts walking down an enemy ramp (low ground, `6-8.5t` away in 2D) CANNOT see
  ;; up cliffs into high-ground fog! Require flying sight (`<= 7.0t`, geysers `<= 5.0t`) or direct
  ;; ground footprint overlap (`<= 4.0t`, geysers `<= 3.5t`) so high-ground Refineries/Factories/
  ;; Barracks are NEVER falsely deleted into `dead-tags` when a ground scout retreats down the ramp!
  (define (ally-flying-scout? u)
    (or (eq? (hash-ref u 'flying #f) #t)
        (eq? (hash-ref u 'is-flying #f) #t)
        (not (not (memq (unit-type-sym u)
                        '(overlord overseer overlord-transport dropperlord observer phoenix
                          oracle warp-prism warp-prism-phasing void-ray viking-fighter
                          banshee medivac raven liberator mutalisk corruptor))))))
  (define (ally-can-sight-clear-bldg? rec)
    (define bx (tracked-enemy-bldg-x rec))
    (define by (tracked-enemy-bldg-y rec))
    (define is-geyser? (hash-has-key? GEYSER-BLDG-SYM-SET (tracked-enemy-bldg-canon-type rec)))
    (define fly-r2 (if is-geyser? 25.0 49.0))
    (define gnd-r2 (if is-geyser? 12.25 16.0))
    (for/or ([u (in-list ally-units)] #:when (hash? u))
      (define ux (hash-ref u 'x -999.0))
      (define uy (hash-ref u 'y -999.0))
      (define r2 (if (ally-flying-scout? u) fly-r2 gnd-r2))
      (<= (dist2 ux uy bx by) r2)))
  ;; L86E: Only check `replaced-by-live-alias?` lazily when a building is unseen AND about to be
  ;; sight-cleared (eliminates eager O(N*M) nested scan over `seen-bldg-tags-now` every step!).
  (define tags-to-sight-clear
    (for/list ([(tag rec) (in-hash known-bldgs)]
               #:when (and (not (set-member? seen-bldg-tags-now tag))
                           (not (memq (tracked-enemy-bldg-type rec)
                                      '(barracks-flying factory-flying starport-flying
                                        command-center-flying orbital-command-flying
                                        spine-crawler-uprooted spore-crawler-uprooted)))
                           (ally-can-sight-clear-bldg? rec)
                           ;; The tile lookup already removed replaced tumor tags.
                           (or (tumor? (tracked-enemy-bldg-type rec))
                               (let* ([ct (tracked-enemy-bldg-canon-type rec)]
                                      [r2 (bldg-dedup-r2 ct)]
                                      [rx (tracked-enemy-bldg-x rec)]
                                      [ry (tracked-enemy-bldg-y rec)])
                                 (not (for/or ([stag (in-set seen-bldg-tags-now)])
                                        (define srec (hash-ref known-bldgs stag #f))
                                        (and srec
                                             (same-bldg-family? (tracked-enemy-bldg-canon-type srec) ct)
                                             (<= (dist2 rx ry
                                                        (tracked-enemy-bldg-x srec)
                                                        (tracked-enemy-bldg-y srec))
                                                 r2))))))))
      (cons tag rec)))
  (for ([kv (in-list tags-to-sight-clear)])
    (define tag (car kv))
    (define rec (cdr kv))
    (define ct (tracked-enemy-bldg-canon-type rec))
    (define liftable-bldg?
      (not (not (memq ct '(command-center orbital-command barracks factory starport)))))
    (hash-remove! known-bldgs tag)
    ;; L86B: Do NOT permanently poison `dead-tags` when sight-clearing liftable Terran structures
    ;; (e.g. a Command Center floated to an expansion pad and morphed into a Planetary Fortress!).
    (unless liftable-bldg?
      (set-add! dead-tags tag)
      (unless (or (attrition-excluded-sym? ct)
                  (attrition-excluded-sym? (tracked-enemy-bldg-type rec)))
        (set-add! destroyed-tech ct)
        (define bval
          (let ([v (attrition-entity-resource-val ct)])
            (if (> v 0) ; physics: positive total LotV structure value
                v
                (+ (tracked-enemy-bldg-min-cost rec) (tracked-enemy-bldg-gas-cost rec)))))
        (when (> bval 0) ; physics: positive sight-cleared enemy structure value
          (set! cur-enemy-struct-dest (+ cur-enemy-struct-dest bval))
          (set! cur-enemy-kill-evs (cons (cons frame bval) cur-enemy-kill-evs)))
        (hash-update! ring-st 'destroyed-struct-min
                      (lambda (v) (+ v (tracked-enemy-bldg-min-cost rec))) 0) ; physics: sight-cleared destroyed structure minerals
        (hash-update! ring-st 'destroyed-struct-gas
                      (lambda (v) (+ v (tracked-enemy-bldg-gas-cost rec))) 0) ; physics: sight-cleared destroyed structure vespene
        (set-opponent-world-model-confirmed-destroyed-min!
         owm (+ (opponent-world-model-confirmed-destroyed-min owm) (tracked-enemy-bldg-min-cost rec)))
        (set-opponent-world-model-confirmed-destroyed-gas!
         owm (+ (opponent-world-model-confirmed-destroyed-gas owm) (tracked-enemy-bldg-gas-cost rec))))))

  ;; Step D: Ingest currently observed enemy units (separating free summons!)
  (define active-locust-cnt 0)
  (define seen-unit-tags-now (mutable-seteqv))
  (define ally-is-zerg?
    (for/or ([au (in-list ally-units)] #:when (hash? au))
      (eq? (hash-ref RACE-DETECTION-HT (unit-type-sym au) #f) 'Zerg)))
  (define (record-kinematic-hit! upg-sym req-hits)
    (unless (set-member? observed-upgs upg-sym)
      (define nxt (add1 (hash-ref kinematic-hits upg-sym 0)))
      (hash-set! kinematic-hits upg-sym nxt)
      (when (>= nxt req-hits)
        (set-add! observed-upgs upg-sym))))
  (define (near-own-creep-free-main? ux uy)
    (and (not ally-is-zerg?)
         (<= frame 13440)
         (<= (dist2 ux uy base-x base-y) 324.0)
         (not (for/or ([rec (in-hash-values known-bldgs)])
                (and (memq (tracked-enemy-bldg-canon-type rec)
                           '(hatchery lair hive creep-tumor creep-tumor-burrowed creep-tumor-queen))
                     (<= (dist2 ux uy (tracked-enemy-bldg-x rec) (tracked-enemy-bldg-y rec)) 256.0))))))

  ;; Bayesian verification of real Stargate Phoenix vs undetected Sentry Hallucination scout
  (define vis-phoenix-pts
    (for/list ([eu (in-list enemy-units)]
               #:when (and (hash? eu)
                           (eq? (unit-type-sym eu) 'phoenix)
                           (not (or (hash-ref eu 'is-hallucination #f) (hash-ref eu 'hallucination #f)))
                           (not (equal? (hash-ref eu 'display-type 1) 2))))
      (cons (exact->inexact (hash-ref eu 'x enemy-x))
            (exact->inexact (hash-ref eu 'y enemy-y)))))
  (define vis-other-sg-air?
    (or (for/or ([eu (in-list enemy-units)])
          (and (hash? eu)
               (not (or (hash-ref eu 'is-hallucination #f) (hash-ref eu 'hallucination #f)))
               (memq (unit-type-sym eu) '(oracle void-ray voidray carrier tempest mothership))))
        (for/or ([rec (in-hash-values known-units)])
          (memq (tracked-enemy-unit-type rec) '(oracle void-ray voidray carrier tempest mothership)))))
  (define obs-stargate-bldg?
    (for/or ([rec (in-hash-values known-bldgs)])
      (memq (tracked-enemy-bldg-canon-type rec) '(stargate fleet-beacon))))
  (define ally-flyer-hp-ht (hash-ref! ring-st 'ally-flyer-hp-ht (lambda () (make-hasheqv))))
  (define graviton-or-phoenix-air-dmg?
    (for/fold ([hit? #f]) ([au (in-list ally-units)] #:when (hash? au))
      (define grav? (fp-graviton-beam? au))
      (define fly? (ally-flying-scout? au))
      (define atag (hash-ref au 'id 0))
      (define cur-hp (exact->inexact (hash-ref au 'hp 100.0)))
      (define cur-sh (exact->inexact (hash-ref au 'shield 0.0)))
      (define cur-ehp (+ cur-hp cur-sh))
      (define prev-ehp (and (exact-integer? atag) (> atag 0) (hash-ref ally-flyer-hp-ht atag #f)))
      (when (and fly? (exact-integer? atag) (> atag 0))
        (hash-set! ally-flyer-hp-ht atag cur-ehp))
      (define near-phx?
        (and fly? (pair? vis-phoenix-pts)
             (let ([ax (exact->inexact (hash-ref au 'x base-x))]
                   [ay (exact->inexact (hash-ref au 'y base-y))])
               (for/or ([pt (in-list vis-phoenix-pts)])
                 (<= (dist2 ax ay (car pt) (cdr pt)) 72.25))))) ; physics: <= 8.5t^2 Anion Phoenix weapon envelope
      (define took-air-dmg?
        ;; Keep tracking HP through Storm so an old wound cannot verify a Phoenix on expiry.
        (and near-phx? (not (fp-psi-storm? au))
             (or (and (real? prev-ehp) (< cur-ehp (- prev-ehp 0.5)))
                 (and (not prev-ehp) (hash-has-key? au 'max-hp)
                      (< cur-hp (- (exact->inexact (hash-ref au 'max-hp cur-hp)) 0.5))))))
      (or hit? grav? took-air-dmg?)))
  (define friendly-scans
    (let ([effects (hash-ref obs 'effects '())])
      (if (pair? effects)
          (filter (lambda (e) (eq? (fp-scan-side e) 'ally)) effects)
          '())))
  ;; Use the same active detectors for identifying hallucinations and
  ;; clearing sightings. Stationary modes have a larger detection area.
  (define (revealed? x y [limit +inf.0])
    (or (for/or ([ef (in-list friendly-scans)])
          (define r (min limit (fp-scan-radius ef)))
          (<= (dist2 x y (hash-ref ef 'x) (hash-ref ef 'y)) (* r r)))
        (for/or ([d (in-list detectors)])
          (define r
            (min limit
                 (case (unit-type-sym d)
                   [(observer-siege-mode overseer-siege-mode) 13.75] ; sc2-constant: stationary detect_range
                   [else 11.0]))) ; sc2-constant: mobile and static detect_range
          (<= (dist2 x y (hash-ref d 'x) (hash-ref d 'y)) (* r r)))))
  (define phoenix-inside-det-85?
    (for/or ([pt (in-list vis-phoenix-pts)])
      (revealed? (car pt) (cdr pt) 8.5))) ; physics: inner confirmation radius
  (define prev-phx-det-f (hash-ref ring-st 'non-halluc-phoenix-det-last-frame -9999)) ; physics: uninitialized frame sentinel
  (define prev-phx-det-streak (hash-ref ring-st 'non-halluc-phoenix-det-streak 0))
  (define phx-det-streak-now
    (cond
      [(not phoenix-inside-det-85?) 0]
      [(= frame prev-phx-det-f) prev-phx-det-streak]
      [(and (> frame prev-phx-det-f) (<= (- frame prev-phx-det-f) 48)) ; physics: <= 48f (~2.1s) consecutive observation step
       (+ prev-phx-det-streak 1)]
      [else 1]))
  (hash-set! ring-st 'non-halluc-phoenix-det-streak phx-det-streak-now)
  (when phoenix-inside-det-85?
    (hash-set! ring-st 'non-halluc-phoenix-det-last-frame frame))
  (define confirmed-detected-non-halluc-phoenix?
    (and phoenix-inside-det-85?
         (>= phx-det-streak-now 2))) ; physics: >= 2 consecutive obs frames <= 8.5t inside detector range excludes single-frame hallucination edge
  (define real-phoenix-verified?
    (and (or (hash-ref ring-st 'real-phoenix-verified? #f)
             obs-stargate-bldg?
             (>= (length vis-phoenix-pts) 3) ; physics: 1 Sentry Hallucinate: Phoenix cast spawns 2 Phoenixes; >= 3 proves real/multi-Stargate
             vis-other-sg-air?
             graviton-or-phoenix-air-dmg?
             confirmed-detected-non-halluc-phoenix?)
         #t))
  (hash-set! ring-st 'real-phoenix-verified? real-phoenix-verified?)
  (define sentry-or-stalker-seen?
    (or (for/or ([eu (in-list enemy-units)])
          (and (hash? eu) (memq (unit-type-sym eu) '(sentry stalker))))
        (for/or ([rec (in-hash-values known-units)])
          (memq (tracked-enemy-unit-type rec) '(sentry stalker)))
        (> (+ (hash-ref killed-unit-counts-ht 'sentry 0)
              (hash-ref killed-unit-counts-ht 'stalker 0))
           0)))
  (define unverified-lone-phoenix-suspect?
    (and (eq? erace 'Protoss)
         (not real-phoenix-verified?)
         (<= (length vis-phoenix-pts) 2) ; physics: single Sentry Hallucinate: Phoenix cast produces 2 Phoenixes
         sentry-or-stalker-seen?))
  (hash-set! ring-st 'unverified-lone-phoenix? unverified-lone-phoenix-suspect?)

  (for ([u (in-list enemy-units)] #:when (hash? u))
    (define utype (unit-type-sym u))
    (define halluc? (or (hash-ref u 'is-hallucination #f) (hash-ref u 'hallucination #f)))
    (define visible-unit? (not (equal? (hash-ref u 'display-type 1) 2)))
    (define has-atk-key? (or (hash-has-key? u 'attack-upgrade-level) (hash-has-key? u 'atk-upg)))
    (define has-arm-key? (or (hash-has-key? u 'armor-upgrade-level) (hash-has-key? u 'arm-upg)))
    (define atk-lvl (or (hash-ref u 'attack-upgrade-level #f) (hash-ref u 'atk-upg 0)))
    (define arm-lvl (or (hash-ref u 'armor-upgrade-level #f) (hash-ref u 'arm-upg 0)))
    (define shd-lvl (or (hash-ref u 'shield-upgrade-level #f) (hash-ref u 'shd-upg 0)))
    (when (and (exact-integer? atk-lvl) (> atk-lvl 0))
      (when (> atk-lvl (opponent-world-model-max-atk-upg owm))
        (set-opponent-world-model-max-atk-upg! owm atk-lvl))
      (when (>= atk-lvl 1) (set-add! observed-upgs 'enemy-weapons-1))
      (when (>= atk-lvl 2) (set-add! observed-upgs 'enemy-weapons-2))
      (when (>= atk-lvl 3) (set-add! observed-upgs 'enemy-weapons-3)))
    (when (and (exact-integer? arm-lvl) (> arm-lvl 0))
      (when (> arm-lvl (opponent-world-model-max-arm-upg owm))
        (set-opponent-world-model-max-arm-upg! owm arm-lvl))
      (when (>= arm-lvl 1) (set-add! observed-upgs 'enemy-armor-1))
      (when (>= arm-lvl 2) (set-add! observed-upgs 'enemy-armor-2))
      (when (>= arm-lvl 3) (set-add! observed-upgs 'enemy-armor-3)))
    (when (and (exact-integer? shd-lvl) (> shd-lvl 0))
      (when (> shd-lvl (opponent-world-model-max-shd-upg owm))
        (set-opponent-world-model-max-shd-upg! owm shd-lvl))
      (when (>= shd-lvl 1) (set-add! observed-upgs 'enemy-shields-1))
      (when (>= shd-lvl 2) (set-add! observed-upgs 'enemy-shields-2))
      (when (>= shd-lvl 3) (set-add! observed-upgs 'enemy-shields-3)))
    (when (and visible-unit? (not halluc?))
      (record-direct-unit-tier-upgrades! observed-upgs utype atk-lvl arm-lvl shd-lvl)
      (define mhp-obs (or (hash-ref u 'max-hp #f) (hash-ref u 'hp #f)))
      (record-unupgraded-evidence! unupg-seen-ht utype frame
                                   (and has-atk-key? atk-lvl)
                                   (and has-arm-key? arm-lvl)
                                   mhp-obs)
      (when (memq utype '(hydralisk hydralisk-burrowed))
        (record-tech-first-seen! 'hydralisk-tech frame))
      (let ([u-buffs (hash-ref u 'buffs '())])
        (when (pair? u-buffs)
          (for ([bf (in-list u-buffs)])
            (case bf
              [(stimpack stimpack-marauder) (set-add! observed-upgs 'stimpack)]
              [(neural-parasite) (set-add! observed-upgs 'neural-parasite)]
              [else (void)])))))
    (let ([u-upgs (hash-ref u 'upgrades '())])
      (when (pair? u-upgs)
        (for ([eu (in-list u-upgs)])
          (cond
            [(symbol? eu) (set-add! observed-upgs eu)]
            [(and (string? eu) (> (string-length (string-trim eu)) 0))
             (set-add! observed-upgs (string->symbol (string-downcase (string-trim eu))))]))))
    (when (and (eq? utype 'marine) (not (set-member? observed-upgs 'combat-shield)))
      (define mhp (or (hash-ref u 'max-hp #f) (hash-ref u 'hp 0)))
      (when (and (real? mhp) (>= mhp 55.0))
        (set-add! observed-upgs 'combat-shield)))
    (when (and (eq? utype 'zergling) (not (set-member? observed-upgs 'zergling-movementspeed)))
      (define spd (hash-ref u 'speed 0.0))
      (when (and (real? spd) (> spd 3.5))
        (set-add! observed-upgs 'zergling-movementspeed)))
    (when (and (eq? utype 'roach) (not (set-member? observed-upgs 'glial-reconstitution)))
      (define spd (hash-ref u 'speed 0.0))
      (when (and (real? spd) (> spd 2.5))
        (set-add! observed-upgs 'glial-reconstitution)))
    (when (and (eq? utype 'banshee) (not (set-member? observed-upgs 'cloaking-field)))
      (define clk-val (hash-ref u 'cloak 0))
      (when (or (hash-ref u 'cloaked? #f)
                (hash-ref u 'cloaked #f)
                (hash-ref u 'is-cloaked #f)
                (and (exact-integer? clk-val) (>= clk-val 1) (<= clk-val 3)))
        (set-add! observed-upgs 'cloaking-field)))
    (when (and (eq? utype 'ghost) (not (set-member? observed-upgs 'personal-cloaking)))
      (define clk-val (hash-ref u 'cloak 0))
      (when (or (hash-ref u 'cloaked? #f)
                (hash-ref u 'cloaked #f)
                (hash-ref u 'is-cloaked #f)
                (and (exact-integer? clk-val) (>= clk-val 1) (<= clk-val 3)))
        (set-add! observed-upgs 'personal-cloaking)))
    (define graph-utype (tracker-unit-str->canonical-sym utype))
    (define is-morph-cocoon? (sc2-is-morph-cocoon? graph-utype))
    (define u-burrowed?
      (and (not is-morph-cocoon?)
           (not (not (or (memq utype '(roach-burrowed zergling-burrowed baneling-burrowed
                                       hydralisk-burrowed drone-burrowed infestor-burrowed
                                       swarm-host-burrowed queen-burrowed ultralisk-burrowed))
                         (hash-ref u 'burrowed? #f)
                         (hash-ref u 'burrowed #f)
                         (hash-ref u 'is-burrowed #f))))))
    (when (and (not is-morph-cocoon?)
               (not (set-member? observed-upgs 'burrow))
               (or (memq utype '(roach-burrowed zergling-burrowed baneling-burrowed
                                 hydralisk-burrowed drone-burrowed infestor-burrowed
                                 swarm-host-burrowed queen-burrowed ultralisk-burrowed))
                   (and (eq? erace 'Zerg)
                        (not (memq utype '(lurker lurker-mp lurker-burrowed lurker-mp-burrowed
                                           creep-tumor creep-tumor-burrowed creep-tumor-queen)))
                        u-burrowed?)))
      (set-add! observed-upgs 'burrow))

    ;; L87C Track 1: Zero-FP kinematic speed observation across consecutive visible frames.
    ;; Measures actual Faster-speed tiles/sec (`dist / ((frame - prev-f) / 22.4)`) against hard
    ;; SC2 LotV engine speed ceilings (even on creep!) to detect speed upgrades directly without
    ;; relying on an absent protobuf `speed` field or noisy elapsed-clock priors.
    (when (and visible-unit?
               (not halluc?)
               (not is-morph-cocoon?)
               (real? (hash-ref u 'x #f))
               (real? (hash-ref u 'y #f)))
      (define ktag (hash-ref u 'id 0))
      (when (and (exact-integer? ktag) (> ktag 0) (not (set-member? dead-tags ktag)))
        (define kux (exact->inexact (hash-ref u 'x)))
        (define kuy (exact->inexact (hash-ref u 'y)))
        (define prev-k (hash-ref kinematic-anchors ktag #f))
        (cond
          [(or (not prev-k)
               (not (eq? (vector-ref prev-k 0) utype))
               (not (eq? (vector-ref prev-k 1) u-burrowed?))
               (< frame (vector-ref prev-k 4))
               (> (- frame (vector-ref prev-k 4)) 72))
           (hash-set! kinematic-anchors ktag (vector utype u-burrowed? kux kuy frame))]
          [(>= (- frame (vector-ref prev-k 4)) 16)
           (define dt-s (/ (exact->inexact (- frame (vector-ref prev-k 4))) 22.4))
           (define dx (- kux (vector-ref prev-k 2)))
           (define dy (- kuy (vector-ref prev-k 3)))
           (define dist (sqrt (+ (* dx dx) (* dy dy))))
           (define vel (/ dist dt-s))
           (case utype
             [(zergling)
              (when (and (not u-burrowed?) (>= dist 1.8) (>= vel 5.85) (<= vel 10.5))
                (record-kinematic-hit! 'zergling-movementspeed 2))]
             [(roach roach-burrowed)
              (cond
                [u-burrowed?
                 (when (and (>= dist 1.2) (>= vel 0.8) (<= vel 5.5))
                   (set-add! observed-upgs 'tunneling-claws)
                   (set-add! observed-upgs 'burrow))]
                [(and (>= dist 1.8) (>= vel 4.50) (<= vel 7.0))
                 (record-kinematic-hit! 'glial-reconstitution 2)]
                [(and (>= dist 1.8) (>= vel 3.75) (<= vel 5.0) (near-own-creep-free-main? kux kuy))
                 (record-kinematic-hit! 'glial-reconstitution 3)])]
             [(hydralisk)
              (cond
                [(and (not u-burrowed?) (>= dist 1.8) (>= vel 4.45) (<= vel 6.8))
                 (record-kinematic-hit! 'muscular-augments 2)]
                [(and (not u-burrowed?) (>= dist 1.8) (>= vel 3.60) (<= vel 4.50)
                      (near-own-creep-free-main? kux kuy))
                 (record-kinematic-hit! 'muscular-augments 3)])]
             [(overlord overlord-transport)
              (when (and (>= dist 1.1) (>= vel 1.65) (<= vel 4.0))
                (record-kinematic-hit! 'pneumatized-carapace 2))]
             [(baneling)
              (when (and (not u-burrowed?) (>= dist 1.8) (>= vel 4.85) (<= vel 6.8))
                (record-kinematic-hit! 'centrifugal-hooks 2))]
             [(zealot)
              (when (and (>= dist 1.8) (>= vel 3.85) (<= vel 12.0))
                (record-kinematic-hit! 'charge 2))]
             [(banshee)
              (when (and (>= dist 1.8) (>= vel 4.55) (<= vel 7.0))
                (record-kinematic-hit! 'hyperflight-rotors 2))]
             [else (void)])
           (hash-set! kinematic-anchors ktag (vector utype u-burrowed? kux kuy frame))]
          [else (void)])))

    (cond
      [(or halluc? (attrition-excluded-unit-hash? u utype))
       (hash-remove! combat-sightings (hash-ref u 'id 0))
       (set! active-summon-cnt (add1 active-summon-cnt))
       ;; L43-P0-2a: Hallucinations NEVER imply real enemy tech or locust waves!
       (unless halluc?
         (when (hash-has-key? LOCUST-SUMMON-SET utype)
           (set! active-locust-cnt (add1 active-locust-cnt)))
         (for ([p (in-list (implied-tech-prereqs utype))])
           (set-add! implied-set p)))]
      [else
       (define tag (hash-ref u 'id 0))
       (define imp-ut (if is-morph-cocoon? graph-utype utype))
       (for ([p (in-list (implied-tech-prereqs imp-ut))]
             #:unless (and unverified-lone-phoenix-suspect?
                           (eq? imp-ut 'phoenix)
                           (eq? p 'stargate)))
         (set-add! implied-set p))
       (when (and real-phoenix-verified? (eq? imp-ut 'phoenix))
         (set-add! implied-set 'stargate))
       (when (and (exact-integer? tag) (> tag 0) (not (set-member? dead-tags tag)))
         (set-add! seen-unit-tags-now tag)
         (define prev-u (hash-ref known-units tag #f))
         (define ctype (if is-morph-cocoon? graph-utype (sc2-canonical-unit-sym utype)))
         (define ux (exact->inexact (hash-ref u 'x enemy-x)))
         (define uy (exact->inexact (hash-ref u 'y enemy-y)))
         (define uhp (max 1 (exact-round (hash-ref u 'hp 45))))
         (when (and unverified-lone-phoenix-suspect? (not prev-u) (eq? ctype 'phoenix))
           (for ([okv (in-list (hash->list known-units))]
                 #:when (and (not (= (car okv) tag))
                             (not (set-member? seen-unit-tags-now (car okv)))
                             (eq? (tracked-enemy-unit-type (cdr okv)) 'phoenix)))
             (hash-remove! known-units (car okv))
             (hash-remove! raw-unit-types (car okv))
             (hash-remove! kinematic-anchors (car okv))))
         ;; Snapshot worker ghost eviction: when a scouting worker crosses fog boundaries,
         ;; SC2 assigns a fresh Snapshot tag ID. Evict at most ONE prior unseen (`< frame`)
         ;; enemy worker within physical worker travel radius (`max(3.5, 4.0 * dt_sec)`)
         ;; without touching `dead-tags` or simultaneously visible workers!
         (when (and (not prev-u) (hash-has-key? WORKER-SYM-SET ctype))
           (define best-ghost #f)
           (define best-ghost-d2 +inf.0)
           (for ([(old-tag old-rec) (in-hash known-units)]
                 #:when (and (not (= old-tag tag))
                             (not (set-member? seen-unit-tags-now old-tag))
                             (hash-has-key? WORKER-SYM-SET (tracked-enemy-unit-type old-rec))
                             (< (tracked-enemy-unit-last-seen-frame old-rec) frame)))
             (define dt-s (/ (exact->inexact (- frame (tracked-enemy-unit-last-seen-frame old-rec))) 22.4)) ; physics: 22.4 fps
             (when (<= dt-s 10.0) ; pro-data: <= 10.0s scouting worker Snapshot re-entry horizon
               (define max-r (min 18.0 (max 3.5 (* 4.0 dt-s)))) ; physics: 3.94 t/s Faster worker travel envelope
               (define d2 (dist2 ux uy (tracked-enemy-unit-x old-rec) (tracked-enemy-unit-y old-rec)))
               (when (and (<= d2 (* max-r max-r)) (< d2 best-ghost-d2))
                 (set! best-ghost old-tag)
                 (set! best-ghost-d2 d2))))
           (when best-ghost
             (hash-remove! known-units best-ghost)
             (hash-remove! raw-unit-types best-ghost)
             (hash-remove! kinematic-anchors best-ghost)))
         (define carried (hash-ref carried-enemy-cost-ht tag #f))
         (define-values (um ug)
           (cond
             [carried (values (car carried) (cdr carried))]
             [(and prev-u (eq? (tracked-enemy-unit-type prev-u) ctype))
              (values (tracked-enemy-unit-min-cost prev-u)
                      (tracked-enemy-unit-gas-cost prev-u))]
             [else (entity-cumulative-min-gas ctype)]))
         (when (equal? (hash-ref u 'display-type 1) 1)
           (if (or is-morph-cocoon? (hash-has-key? WORKER-SYM-SET ctype)
                   (hash-has-key? NONCOMBAT-UNIT-SET ctype)
                   (hash-has-key? FREE-SUMMON-SET ctype)
                   (not (real? (hash-ref u 'x #f))) (not (real? (hash-ref u 'y #f))))
               (hash-remove! combat-sightings tag)
               (hash-set! combat-sightings tag (cons frame u))))
         (when (eq? utype 'siege-tank-sieged)
           (hash-set! deployed-tanks tag
                      (hasheq 'type utype 'id tag 'x ux 'y uy 'last-seen-frame frame
                              'radius (hash-ref u 'radius #f))))
         (hash-set! raw-unit-types tag utype)
         (if (hash-has-key? WEAPONLESS-TRANSPORT-SET ctype)
             (hash-set! transport-cargo-ht tag (enemy-unit-cargo-taken u))
             (hash-remove! transport-cargo-ht tag))
         (hash-set! known-units tag
                    (tracked-enemy-unit tag ctype ux uy uhp frame
                                        (unit-speed-tps ctype)
                                        (entity-cumulative-supply ctype)
                                        um
                                        ug)))]))

  ;; Direct persistent-effect spell upgrade observation (`psi-storm` -> `psi-storm-tech`)
  (when (eq? erace 'Protoss)
    (let ([effs (hash-ref obs 'effects '())])
      (when (list? effs)
        (for ([ef (in-list effs)] #:when (hash? ef))
          (when (or (eq? (hash-ref ef 'type #f) 'psi-storm)
                    (equal? (hash-ref ef 'effect-id #f) 1))
            (set-add! observed-upgs 'psi-storm-tech))))))

  (when (>= active-locust-cnt 2)
    (set-opponent-world-model-last-locust-wave-frame! owm frame))

  ;; Age out very stale unobserved combat units (`> 2464` frames = `110s`), transferring their sunk cost
  ;; so total mined resources remain accounted for without phantom immortal ghosts forever!
  (for ([kv (in-list (hash->list known-units))])
    (define tag (car kv))
    (define rec (cdr kv))
    (define unverified-phx-rec?
      (and unverified-lone-phoenix-suspect?
           (eq? (tracked-enemy-unit-type rec) 'phoenix)))
    (define max-age-f
      (if unverified-phx-rec? 960 2464)) ; physics: 960f (42.9s) LotV Hallucination lifespan vs 2464f (110s)
    (when (and (not (set-member? seen-unit-tags-now tag))
               (> (- frame (tracked-enemy-unit-last-seen-frame rec)) max-age-f))
      (hash-remove! known-units tag)
      (hash-remove! raw-unit-types tag)
      (hash-remove! transport-cargo-ht tag)
      (hash-remove! kinematic-anchors tag)
      (unless unverified-phx-rec?
        (set-opponent-world-model-expired-sunk-min!
         owm (+ (opponent-world-model-expired-sunk-min owm) (tracked-enemy-unit-min-cost rec)))
        (set-opponent-world-model-expired-sunk-gas!
         owm (+ (opponent-world-model-expired-sunk-gas owm) (tracked-enemy-unit-gas-cost rec))))))

  ;; L48-WR: First-class purely physical early worker-rush detector:
  ;; Count recently observed (<= 5s = 112f) enemy workers within 32t of our main/natural
  ;; and outside the enemy's own base (`> 20t` from enemy main on normal maps).
  ;; When >= 4 enemy workers attack/approach before 2:30 (`< 3360f`) with 0 enemy combat
  ;; units and < 6 ally combat supply, latch `early-worker-rush-active?` so `stopped-expanding?`
  ;; flips immediately AND the rush posterior stays floored at 0.91 (no 137.5s decay!).
  (define map-wide-wr? (> (dist2 base-x base-y enemy-x enemy-y) 1600.0))
  (define (worker-near-our-base? ux uy)
    (define d2-our (min (dist2 ux uy base-x base-y)
                        (dist2 ux uy nat-x nat-y)))
    (define d2-en (dist2 ux uy enemy-x enemy-y))
    (if map-wide-wr?
        (and (<= d2-our 1024.0) (> d2-en 400.0))
        (and (<= d2-our 400.0) (<= d2-our d2-en))))
  ;; Spatially deduplicate unseen (`not in seen-unit-tags-now`) enemy worker records in `known-units`
  ;; across distinct `last-seen-frame`s (`dist <= max(3.5, 4.0 * dt_sec)`), while keeping ALL
  ;; simultaneously visible workers (`af == wf`) 100% distinct so 1 scouting Probe crossing fog
  ;; 4-5 times yields `1` (`#f`) while 4+ real rushing workers yield `4+` (`#t`).
  (define visible-near-worker-anchors
    (append
     (for/list ([u (in-list enemy-units)]
                #:when (and (hash? u)
                            (let ([tag (hash-ref u 'id 0)])
                              (or (not (exact-integer? tag)) (<= tag 0)))
                            (hash-has-key? WORKER-SYM-SET (unit-type-sym u))
                            (worker-near-our-base? (exact->inexact (hash-ref u 'x enemy-x))
                                                   (exact->inexact (hash-ref u 'y enemy-y)))))
       (vector (exact->inexact (hash-ref u 'x enemy-x))
               (exact->inexact (hash-ref u 'y enemy-y))
               frame))
     (for/list ([(tag rec) (in-hash known-units)]
                #:when (and (set-member? seen-unit-tags-now tag)
                            (hash-has-key? WORKER-SYM-SET (tracked-enemy-unit-type rec))
                            (worker-near-our-base? (tracked-enemy-unit-x rec)
                                                   (tracked-enemy-unit-y rec))))
       (vector (tracked-enemy-unit-x rec)
               (tracked-enemy-unit-y rec)
               frame))))
  (define unseen-near-worker-recs
    (sort
     (for/list ([(tag rec) (in-hash known-units)]
                #:when (and (not (set-member? seen-unit-tags-now tag))
                            (hash-has-key? WORKER-SYM-SET (tracked-enemy-unit-type rec))
                            (<= (- frame (tracked-enemy-unit-last-seen-frame rec)) 112) ; physics: 5.0s (112f) window
                            (worker-near-our-base? (tracked-enemy-unit-x rec)
                                                   (tracked-enemy-unit-y rec))))
       (vector (tracked-enemy-unit-x rec)
               (tracked-enemy-unit-y rec)
               (tracked-enemy-unit-last-seen-frame rec)))
     >
     #:key (lambda (v) (vector-ref v 2))))
  (define dedup-near-worker-anchors
    (for/fold ([anchors visible-near-worker-anchors]) ([uw (in-list unseen-near-worker-recs)])
      (define wx (vector-ref uw 0))
      (define wy (vector-ref uw 1))
      (define wf (vector-ref uw 2))
      (define alias-of-anchor?
        (for/or ([anc (in-list anchors)])
          (define af (vector-ref anc 2))
          (and (not (= af wf)) ; physics: same-frame observations are distinct physical workers
               (let* ([dt-s (/ (exact->inexact (abs (- af wf))) 22.4)] ; physics: 22.4 Faster loops/sec
                      [max-r (max 3.5 (* 4.0 dt-s))]) ; physics: 3.94 t/s worker travel cone
                 (<= (dist2 wx wy (vector-ref anc 0) (vector-ref anc 1))
                     (* max-r max-r))))))
      (if alias-of-anchor?
          anchors
          (cons uw anchors))))
  (define enemy-workers-near-us (length dedup-near-worker-anchors))
  (define untagged-enemy-combat-cnt
    (for/sum ([u (in-list enemy-units)] #:when (hash? u))
      (define tag (hash-ref u 'id 0))
      (define ut (unit-type-sym u))
      (define halluc? (or (hash-ref u 'is-hallucination #f) (hash-ref u 'hallucination #f)))
      (if (and (or (not (exact-integer? tag)) (<= tag 0))
               (not halluc?)
               (not (free-summon-unit-sym? ut))
               (not (hash-has-key? WORKER-SYM-SET ut))
               (not (hash-has-key? NONCOMBAT-UNIT-SET ut)))
          1
          0)))
  (define tracked-enemy-combat-cnt
    (for/sum ([rec (in-hash-values known-units)])
      (define ut (tracked-enemy-unit-type rec))
      (if (and (not (hash-has-key? WORKER-SYM-SET ut))
               (not (hash-has-key? NONCOMBAT-UNIT-SET ut))
               (not (free-summon-unit-sym? ut)))
          1
          0)))
  (define enemy-combat-cnt-now (+ tracked-enemy-combat-cnt untagged-enemy-combat-cnt))
  (define ally-combat-sup-now
    (let ([explicit-sup (hash-ref obs 'army-supply #f)])
      (if (real? explicit-sup)
          (max 0.0 (exact->inexact explicit-sup))
          (for/sum ([u (in-list ally-units)] #:when (hash? u))
            (define ut (unit-type-sym u))
            (if (or (hash-has-key? WORKER-SYM-SET ut)
                    (hash-has-key? NONCOMBAT-UNIT-SET ut)
                    (free-summon-unit-sym? ut)
                    (hash-has-key? TOWNHALL-SYM-SET ut)
                    (hash-has-key? GEYSER-BLDG-SYM-SET ut)
                    (hash-has-key? PROD-FACILITY-SYM-SET ut))
                0.0
                (max 0.0 (exact->inexact (sc2-supply-cost ut))))))))
  (define prev-wr-f (hash-ref owm-last-worker-rush-frame-table owm -9999))
  (define early-worker-rush-active?
    (and (>= enemy-workers-near-us 4)
         (= enemy-combat-cnt-now 0)
         (< ally-combat-sup-now 6.0)
         (or (< frame 3360)
             (and (>= prev-wr-f 0)
                  (<= (- frame prev-wr-f) 672)
                  (< frame 5376)))))
  (when early-worker-rush-active?
    (hash-set! owm-last-worker-rush-frame-table owm frame))
  (define rush-posterior-floor (if early-worker-rush-active? 0.91 0.0))

  ;; Step E: Update 3-State Expansion Pad Belief (`Confirmed-Base` | `Confirmed-Empty` | `Unscouted`)
  (define terrain-height-fn
    (let ([fn (hash-ref obs 'terrain-height-fn #f)])
      (and (procedure? fn) fn)))
  (define pad-elev-ht
    (let ([ht (hash-ref obs 'pad-elevations #f)])
      (and (hash? ht) ht)))
  ;; Optional map-grids terrain-height lookup when `terrain-height-fn` is not explicitly provided
  (define obs-map-grids (let ([mg (hash-ref obs 'map-grids #f)]) (and (hash? mg) mg)))
  (define obs-mg-w (if obs-map-grids (hash-ref obs-map-grids 'width 0) 0))
  (define obs-mg-h (if obs-map-grids (hash-ref obs-map-grids 'height 0) 0))
  (define obs-mg-hgrid
    (and obs-map-grids (> obs-mg-w 0) (> obs-mg-h 0)
         (let ([hg (hash-ref obs-map-grids 'terrain-height #f)])
           (and (bytes? hg) (>= (bytes-length hg) (* obs-mg-w obs-mg-h)) hg))))
  (define obs-mg-href
    (and obs-map-grids
         (let ([hf (or (hash-ref obs-map-grids 'height-ref #f)
                       (hash-ref obs-map-grids 'height-pred #f))])
           (and (procedure? hf) (procedure-arity-includes? hf 2) hf))))
  (define (map-grids-pad-z px py)
    (let ([ix (exact-floor (exact->inexact px))]
          [iy (exact-floor (exact->inexact py))])
      (cond
        [(and obs-mg-href (>= ix 0) (< ix obs-mg-w) (>= iy 0) (< iy obs-mg-h))
         (define hv (obs-mg-href ix iy))
         (and (real? hv) (/ (- (exact->inexact hv) 127.0) 8.0))]
        [(and obs-mg-hgrid (>= ix 0) (< ix obs-mg-w) (>= iy 0) (< iy obs-mg-h))
         ;; Convert SC2 terrain height byte to world-Z (`(b - 127) / 8.0` -> standard SC2 Z units)
         (/ (- (exact->inexact (bytes-ref obs-mg-hgrid (+ (* iy obs-mg-w) ix))) 127.0) 8.0)]
        [else #f])))
  (define enemy-main-z
    (or (hash-ref obs 'enemy-z (hash-ref obs 'enemy-main-z #f))
        (for/first ([b (in-list enemy-bldgs)]
                    #:when (and (hash? b)
                                (real? (hash-ref b 'z #f))
                                (real? (hash-ref b 'x #f))
                                (real? (hash-ref b 'y #f))
                                (<= (dist2 (hash-ref b 'x) (hash-ref b 'y) enemy-x enemy-y) 144.0)))
          (exact->inexact (hash-ref b 'z)))))
  (define (resolve-pad-z px py [label #f])
    (cond
      [(and label pad-elev-ht (real? (hash-ref pad-elev-ht label #f)))
       (exact->inexact (hash-ref pad-elev-ht label))]
      [(and (eq? label 'enemy-main) (real? enemy-main-z))
       (exact->inexact enemy-main-z)]
      [terrain-height-fn
       (let ([hz (terrain-height-fn px py)])
         (and (real? hz) (exact->inexact hz)))]
      [(map-grids-pad-z px py) => values]
      [else #f]))
  (define ever-completed-th-pts
    (let* ([prev-pts (hash-ref ring-st 'ever-completed-th-pts '())]
           [obs-comp-pts
            (append
             (for/list ([rec (in-hash-values known-bldgs)]
                        #:when (and (hash-has-key? TOWNHALL-SYM-SET (tracked-enemy-bldg-canon-type rec))
                                    (not (tracked-enemy-bldg-is-proxy? rec))
                                    (not (memq (tracked-enemy-bldg-type rec)
                                               '(command-center-flying orbital-command-flying)))
                                    (>= (tracked-enemy-bldg-build-progress rec) 0.99))) ; physics: >= 0.99 completed TownHall
               (cons (tracked-enemy-bldg-x rec) (tracked-enemy-bldg-y rec)))
             (for/list ([b (in-list enemy-bldgs)]
                        #:when (and (hash? b)
                                    (not (hash-ref b 'is-proxy? #f))
                                    (hash-has-key? TOWNHALL-SYM-SET (sc2-canonical-structure-sym (unit-type-sym b)))
                                    (real? (hash-ref b 'x #f)) (real? (hash-ref b 'y #f))
                                    (>= (exact->inexact (hash-ref b 'build-progress 1.0)) 0.99))) ; physics: >= 0.99 completed TownHall
               (cons (exact->inexact (hash-ref b 'x)) (exact->inexact (hash-ref b 'y)))))])
      (for/fold ([acc prev-pts]) ([pt (in-list obs-comp-pts)])
        (if (for/or ([ex (in-list acc)]) (<= (dist2 (car pt) (cdr pt) (car ex) (cdr ex)) 64.0)) ; physics: 8.0t^2 pad dedup
            acc
            (cons pt acc)))))
  (hash-set! ring-st 'ever-completed-th-pts ever-completed-th-pts)
  (define raw-obs-prod-cnt
    (for/sum ([rec (in-hash-values known-bldgs)])
      (define ct (tracked-enemy-bldg-canon-type rec))
      (if (and (hash-has-key? PROD-FACILITY-SYM-SET ct) (not (memq ct '(hatchery lair hive)))) 1 0)))
  (define raw-home-prod-cnt
    (for/sum ([rec (in-hash-values known-bldgs)])
      (define ct (tracked-enemy-bldg-canon-type rec))
      (if (and (hash-has-key? PROD-FACILITY-SYM-SET ct)
               (not (memq ct '(hatchery lair hive)))
               (<= (dist2 (tracked-enemy-bldg-x rec) (tracked-enemy-bldg-y rec) enemy-x enemy-y) 484.0)) ; physics: 22.0t^2 main radius
          1 0)))
  (define raw-obs-plus-killed-combat-val
    (+ (hash-ref ring-st 'enemy-army-val-killed 0)
       (for/sum ([urec (in-hash-values known-units)])
         (define ut (tracked-enemy-unit-type urec))
         (if (or (hash-has-key? WORKER-SYM-SET ut)
                 (hash-has-key? NONCOMBAT-UNIT-SET ut)
                 (free-summon-unit-sym? ut))
             0
             (+ (tracked-enemy-unit-min-cost urec) (tracked-enemy-unit-gas-cost urec))))))
  (define raw-obs-t23-unit-cnt
    (for/sum ([urec (in-hash-values known-units)])
      (if (memq (tracked-enemy-unit-type urec)
                '(siege-tank siege-tank-sieged medivac viking-fighter liberator thor battlecruiser
                  immortal colossus high-templar archon disruptor carrier tempest
                  hydralisk lurker lurker-burrowed mutalisk corruptor ultralisk brood-lord viper))
          1 0)))
  (define (natural-pad-devoid-of-enemy-infra? tx ty)
    (and (not (for/or ([brec (in-hash-values known-bldgs)])
                (define bct (tracked-enemy-bldg-canon-type brec))
                (define bx (tracked-enemy-bldg-x brec))
                (define by (tracked-enemy-bldg-y brec))
                (define d2-nat (dist2 tx ty bx by))
                (define d2-main (dist2 enemy-x enemy-y bx by))
                (and (not (hash-has-key? TOWNHALL-SYM-SET bct))
                     (< d2-nat d2-main)
                     (if (hash-has-key? GEYSER-BLDG-SYM-SET bct)
                         (<= d2-nat 110.25) ; physics: <= 10.5t^2 Natural vespene geyser footprint
                         (<= d2-nat 64.0))))) ; physics: <= 8.0t^2 on-pad Natural structure (excludes Main cliff buildings)
         (not (for/or ([urec (in-hash-values known-units)])
                (and (<= (- frame (tracked-enemy-unit-last-seen-frame urec)) 1344) ; physics: 60.0s recent natural presence
                     (<= (dist2 tx ty (tracked-enemy-unit-x urec) (tracked-enemy-unit-y urec)) 81.0)))))) ; physics: <= 9.0t^2 Natural pad units
  (define (outer-th-onebase-flood-signal? rec)
    (or (>= raw-obs-prod-cnt 4) ; pro-data: >= 4 observed production facilities
        (>= raw-home-prod-cnt 3) ; pro-data: >= 3 main-base facilities without completed Natural
        (and (>= (tracked-enemy-bldg-start-frame rec) 2688) ; pro-data: >= 120.0s delayed/fake Natural start
             (>= raw-obs-plus-killed-combat-val 900)) ; pro-data: >= 900 1-base flood army density
        (and (< frame 8960) ; pro-data: < 6:40 pure T1 flood window without T2/T3 tech
             (= raw-obs-t23-unit-cnt 0)
             (>= raw-obs-plus-killed-combat-val 1200)))) ; pro-data: >= 1200 pure T1 1-base flood value
  (define (zerg-macro-nat-th? rec)
    (and (eq? erace 'Zerg)
         (<= (tracked-enemy-bldg-start-frame rec) 1792) ; pro-data: <= 80.0s (1792f) normal Zerg macro Natural timing
         (>= (tracked-enemy-bldg-build-progress rec) 0.30))) ; physics: >= 0.30 progress when last seen
  (define raw-known-combat-w-val
    (for/sum ([urec (in-hash-values known-units)])
      (define ut (tracked-enemy-unit-type urec))
      (if (or (hash-has-key? WORKER-SYM-SET ut) (hash-has-key? NONCOMBAT-UNIT-SET ut) (free-summon-unit-sym? ut)
              (memq ut '(overlord overlord-cocoon overlord-transport dropperlord transport-overlord-cocoon
                         overseer overseer-siege-mode overseer-cocoon observer observer-siege-mode)))
          0
          (+ (tracked-enemy-unit-min-cost urec) (exact-round (* 1.5 (tracked-enemy-unit-gas-cost urec))))))) ; physics: 1.0*M+1.5*G
  (define seen-bldg-ct-pre (for/seteq ([r (in-hash-values known-bldgs)]) (tracked-enemy-bldg-canon-type r)))
  (define (non-primary-tech-bldg-sym? ct)
    (and (not (hash-has-key? TOWNHALL-SYM-SET ct)) (not (hash-has-key? GEYSER-BLDG-SYM-SET ct))
         (not (memq ct '(barracks gateway warp-gate spawning-pool supply-depot pylon
                         bunker photon-cannon shield-battery spine-crawler spore-crawler
                         missile-turret creep-tumor creep-tumor-burrowed creep-tumor-queen)))))
  ;; The same visible level can yield both a generic and a unit-specific
  ;; symbol. Count it once before estimating spend or setting the net floor.
  (define observed-upgrade-count
    (if (set-empty? observed-upgs)
        0 ; physics: no upgrade evidence
        (set-count (distinct-upgrades observed-upgs))))
  (define raw-known-tech-upg-w-val
    (+ (* 250 (max (+ (opponent-world-model-max-atk-upg owm)
                      (opponent-world-model-max-arm-upg owm)
                      (opponent-world-model-max-shd-upg owm))
                   observed-upgrade-count)) ; physics: ~250 weighted value per combat upgrade
       (for/sum ([r (in-hash-values known-bldgs)])
         (define ct (tracked-enemy-bldg-canon-type r))
         (cond [(eq? ct 'lair) 300] ; physics: 150M + 1.5*100G Lair morph
               [(eq? ct 'hive) 725] ; physics: 350M + 1.5*250G Lair+Hive morph
               [(non-primary-tech-bldg-sym? ct)
                (+ (tracked-enemy-bldg-min-cost r) (exact-round (* 1.5 (tracked-enemy-bldg-gas-cost r))))] ; physics: 1.0*M+1.5*G
               [else 0]))
       (for/sum ([isym (in-set implied-set)]
                 #:when (and (not (set-member? seen-bldg-ct-pre isym)) (not (set-member? destroyed-tech isym))))
         (cond [(eq? isym 'lair) (if (set-member? seen-bldg-ct-pre 'hive) 0 300)] ; physics: implied Lair value
               [(eq? isym 'hive) 500] ; physics: implied Hive morph value
               [(non-primary-tech-bldg-sym? isym)
                (let-values ([(cm cg) (entity-cumulative-min-gas isym)]) (+ cm (exact-round (* 1.5 cg))))]
               [else 0]))))
  (define raw-dedup-geyser-pts-pre
    (for/fold ([pts '()]) ([r (in-hash-values known-bldgs)]
                           #:when (hash-has-key? GEYSER-BLDG-SYM-SET (tracked-enemy-bldg-canon-type r)))
      (define gx (tracked-enemy-bldg-x r))
      (define gy (tracked-enemy-bldg-y r))
      (if (for/or ([p (in-list pts)]) (<= (dist2 gx gy (car p) (cdr p)) 6.25)) ; physics: 2.5t^2 geyser dedup
          pts (cons (cons gx gy) pts))))
  (define raw-tech-or-prod-cnt-pre
    (+ (for/sum ([r (in-hash-values known-bldgs)])
         (define ct (tracked-enemy-bldg-canon-type r))
         (if (or (memq ct '(lair hive spawning-pool)) (non-primary-tech-bldg-sym? ct)
                 (and (hash-has-key? PROD-FACILITY-SYM-SET ct) (not (memq ct '(hatchery)))))
             1 0))
       (for/sum ([isym (in-set implied-set)]
                 #:when (and (not (set-member? seen-bldg-ct-pre isym)) (not (set-member? destroyed-tech isym))
                             (or (memq isym '(lair hive spawning-pool)) (non-primary-tech-bldg-sym? isym)
                                 (and (hash-has-key? PROD-FACILITY-SYM-SET isym) (not (memq isym '(hatchery)))))))
         1)))
  (define raw-t2-core-army-cnt-pre
    (for/sum ([urec (in-hash-values known-units)])
      (if (memq (tracked-enemy-unit-type urec)
                '(hydralisk hydralisk-burrowed mutalisk colossus siege-tank siege-tank-sieged
                  lurker lurker-mp lurker-burrowed lurker-mp-burrowed))
          1 0)))
  (define outer-3rd-pad-pts-pre
    (append (for/list ([pd (in-list (opponent-world-model-pads owm))]
                       #:when (not (memq (pad-belief-entry-label pd) '(enemy-main enemy-natural))))
              (cons (pad-belief-entry-x pd) (pad-belief-entry-y pd)))
            (for/list ([rp (in-list cur-ring-pads)]
                       #:when (and (> (dist2 (vector-ref rp 0) (vector-ref rp 1) enemy-x enemy-y) 196.0) ; physics: > 14.0t^2 main
                                   (> (dist2 (vector-ref rp 0) (vector-ref rp 1) enemy-nat-x enemy-nat-y) 196.0))) ; physics: > 14.0t^2 nat
              (cons (vector-ref rp 0) (vector-ref rp 1)))))
  (define (near-3rd-plus-pad? px py r2)
    (and (> (dist2 px py enemy-x enemy-y) 196.0) ; physics: > 14.0t^2 outside enemy main
         (> (dist2 px py enemy-nat-x enemy-nat-y) 196.0) ; physics: > 14.0t^2 outside enemy natural
         (> (min (dist2 px py base-x base-y) (dist2 px py nat-x nat-y)) 400.0) ; physics: > 20.0t^2 not proxy at our base
         (for/or ([op (in-list outer-3rd-pad-pts-pre)]) (<= (dist2 px py (car op) (cdr op)) r2))))
  (define raw-3rd-base-evidence?
    (or (for/or ([r (in-hash-values known-bldgs)])
          (and (not (tracked-enemy-bldg-is-proxy? r))
               (near-3rd-plus-pad? (tracked-enemy-bldg-x r) (tracked-enemy-bldg-y r) 144.0))) ; physics: <= 12.0t^2 3rd+ structure
        (for/or ([b (in-list enemy-bldgs)] #:when (and (hash? b) (real? (hash-ref b 'x #f)) (real? (hash-ref b 'y #f))))
          (and (not (hash-ref b 'is-proxy? #f))
               (near-3rd-plus-pad? (exact->inexact (hash-ref b 'x)) (exact->inexact (hash-ref b 'y)) 144.0))) ; physics: <= 12.0t^2
        (for/or ([u (in-list enemy-units)] #:when (and (hash? u) (real? (hash-ref u 'x #f)) (real? (hash-ref u 'y #f))))
          (and (memq (unit-type-sym u) '(drone scv probe queen creep-tumor creep-tumor-burrowed creep-tumor-queen))
               (near-3rd-plus-pad? (exact->inexact (hash-ref u 'x)) (exact->inexact (hash-ref u 'y)) 121.0))) ; physics: <= 11.0t^2
        (for/or ([ur (in-hash-values known-units)])
          (and (or (hash-has-key? WORKER-SYM-SET (tracked-enemy-unit-type ur))
                   (memq (tracked-enemy-unit-type ur) '(queen creep-tumor creep-tumor-burrowed creep-tumor-queen)))
               (near-3rd-plus-pad? (tracked-enemy-unit-x ur) (tracked-enemy-unit-y ur) 100.0))))) ; physics: <= 10.0t^2
  (define pad-clear-pre-ht
    (let ([ht (hash-ref ring-st 'pad-clear-verified #f)])
      (if (hash? ht) ht (let ([m (make-hasheq)]) (hash-set! ring-st 'pad-clear-verified m) m))))
  (define macro-evidence-forbids-ghost-1base?
    (or (for/or ([r (in-hash-values known-bldgs)])
          (and (hash-has-key? TOWNHALL-SYM-SET (tracked-enemy-bldg-canon-type r))
               (not (tracked-enemy-bldg-is-proxy? r))
               (> (dist2 (tracked-enemy-bldg-x r) (tracked-enemy-bldg-y r) enemy-x enemy-y) 196.0) ; physics: > 14.0t^2 outer pad
               (zerg-macro-nat-th? r)))
        (and (>= frame 6720) ; pro-data: > 1100 army+tech past 300.0s with non-zero T2/upgrade evidence
             (or (> raw-known-tech-upg-w-val 0) (> raw-t2-core-army-cnt-pre 0))
             (> (+ raw-known-combat-w-val raw-known-tech-upg-w-val) 1100))
        (set-member? seen-bldg-ct-pre 'lair) (set-member? seen-bldg-ct-pre 'hive)
        (set-member? implied-set 'lair) (set-member? implied-set 'hive)
        (>= (length raw-dedup-geyser-pts-pre) 3) ; pro-data: >= 3 observed gases require >= 2 bases
        (and (>= raw-tech-or-prod-cnt-pre 4) (>= raw-t2-core-army-cnt-pre 3)) ; pro-data: >= 4 tech/prod + >= 3 T2 core army
        raw-3rd-base-evidence?))
  (when (and macro-evidence-forbids-ghost-1base? (eq? (hash-ref ring-st 'ghost-nat-cancelled-1base? #f) #t))
    (hash-set! ring-st 'ghost-nat-cancelled-1base? #f)
    (hash-set! ring-st 'decayed-ghost-th-pts '())
    (for ([pd (in-list (opponent-world-model-pads owm))]
          #:when (memq (pad-belief-entry-label pd) (hash-ref ring-st 'ghost-decayed-pad-labels '())))
      (set-pad-belief-entry-state! pd 'unscouted)
      (set-pad-belief-entry-last-cleared-frame! pd -9999) ; physics: reset unverified synthetic ghost clear
      (hash-set! pad-clear-pre-ht (pad-belief-entry-label pd) #f))
    (hash-set! ring-st 'ghost-decayed-pad-labels '()))
  (for ([kv (in-list (hash->list known-bldgs))])
    (define tag (car kv))
    (define rec (cdr kv))
    (define tx (tracked-enemy-bldg-x rec))
    (define ty (tracked-enemy-bldg-y rec))
    (when (and (not macro-evidence-forbids-ghost-1base?)
               (hash-has-key? TOWNHALL-SYM-SET (tracked-enemy-bldg-canon-type rec))
               (not (tracked-enemy-bldg-is-proxy? rec))
               (not (zerg-macro-nat-th? rec))
               (> (dist2 tx ty enemy-x enemy-y) 196.0) ; physics: > 14.0t^2 outer/natural pad
               (not (set-member? live-seen-bldg-tags-now tag))
               (< (tracked-enemy-bldg-build-progress rec) 0.99) ; physics: < 0.99 never seen complete
               (not (for/or ([cpt (in-list ever-completed-th-pts)])
                      (<= (dist2 tx ty (car cpt) (cdr cpt)) 100.0))) ; physics: 10.0t^2 completion memory check
               (>= (- frame (tracked-enemy-bldg-last-seen-frame rec)) 3024) ; pro-data: >= 135.0s (3024f) unconfirmed incomplete TH
               (>= frame (+ (tracked-enemy-bldg-ready-frame rec) 672)) ; physics: >= 30.0s past nominal build ETA
               (natural-pad-devoid-of-enemy-infra? tx ty)
               (outer-th-onebase-flood-signal? rec))
      (hash-remove! known-bldgs tag)
      (hash-set! ring-st 'ghost-nat-cancelled-1base? #t)
      (hash-set! ring-st 'decayed-ghost-th-pts
                 (cons (cons tx ty) (hash-ref ring-st 'decayed-ghost-th-pts '())))
      (for ([pd (in-list (opponent-world-model-pads owm))]
            #:when (and (not (eq? (pad-belief-entry-label pd) 'enemy-main))
                        (<= (dist2 tx ty (pad-belief-entry-x pd) (pad-belief-entry-y pd)) 169.0))) ; physics: 13.0t^2 pad match
        (set-pad-belief-entry-state! pd 'confirmed-empty)
        (set-pad-belief-entry-base-tag! pd #f)
        (set-pad-belief-entry-last-cleared-frame! pd frame)
        (hash-set! pad-clear-pre-ht (pad-belief-entry-label pd) #t)
        (hash-set! ring-st 'ghost-decayed-pad-labels
                   (cons (pad-belief-entry-label pd) (hash-ref ring-st 'ghost-decayed-pad-labels '()))))
      (for ([rp (in-list cur-ring-pads)]
            #:when (<= (dist2 tx ty (vector-ref rp 0) (vector-ref rp 1)) 100.0)) ; physics: 10.0t^2 ring pad match
        (vector-set! rp 3 #f))))
  (define th-bldgs
    (for/list ([rec (in-hash-values known-bldgs)]
               #:when (and (hash-has-key? TOWNHALL-SYM-SET (tracked-enemy-bldg-canon-type rec))
                           (not (memq (tracked-enemy-bldg-type rec)
                                      '(command-center-flying orbital-command-flying)))
                           (not (tracked-enemy-bldg-is-proxy? rec))))
      rec))
  (define obs-mineral-pts
    (let* ([raw-m (hash-ref obs 'mineral-patches #f)]
           [m-len (if (list? raw-m) (length raw-m) 0)]
           [prev-mc (hash-ref ring-st 'cached-obs-min-pts #f)])
      (cond
        [(< m-len 4) '()] ; physics: >=4 patches form a canonical base mineral line
        [(and (pair? prev-mc) (= (car prev-mc) m-len)) (cdr prev-mc)]
        [else
         (define pts
           (for/list ([mp (in-list raw-m)]
                      #:when (and (hash? mp) (real? (hash-ref mp 'x #f)) (real? (hash-ref mp 'y #f))))
             (cons (exact->inexact (hash-ref mp 'x)) (exact->inexact (hash-ref mp 'y)))))
         (hash-set! ring-st 'cached-obs-min-pts (cons m-len pts))
         pts])))
  (define obs-geyser-pts
    (let* ([raw-g (hash-ref obs 'geysers (hash-ref obs 'vespene-geysers #f))]
           [g-len (if (list? raw-g) (length raw-g) 0)]
           [prev-gc (hash-ref ring-st 'cached-obs-gey-pts #f)])
      (cond
        [(< g-len 2) '()] ; physics: >=2 geysers indicate map resource geometry
        [(and (pair? prev-gc) (= (car prev-gc) g-len)) (cdr prev-gc)]
        [else
         (define pts
           (for/list ([gy (in-list raw-g)]
                      #:when (and (hash? gy) (real? (hash-ref gy 'x #f)) (real? (hash-ref gy 'y #f))))
             (cons (exact->inexact (hash-ref gy 'x)) (exact->inexact (hash-ref gy 'y)))))
         (hash-set! ring-st 'cached-obs-gey-pts (cons g-len pts))
         pts])))
  (define has-explicit-exp-pads?
    (let ([p1 (hash-ref obs 'expansion-pads #f)])
      (and (list? p1) (pair? p1))))
  (define has-map-pad-geometry?
    (or (and has-explicit-exp-pads? (pair? cur-ring-pads))
        (>= (length obs-mineral-pts) 4) ; physics: >=4 mineral patches define map resource geometry
        (>= (length obs-geyser-pts) 2))) ; physics: >=2 vespene geysers define map resource geometry
  (define (canonical-enemy-th-pt? tx ty)
    (or (not has-map-pad-geometry?)
        (<= (dist2 tx ty enemy-x enemy-y) 49.0) ; physics: 7.0t^2 canonical expansion pad footprint tolerance
        (<= (dist2 tx ty base-x base-y) 49.0) ; physics: 7.0t^2 canonical expansion pad footprint tolerance
        (for/or ([pd (in-list (opponent-world-model-pads owm))])
          (<= (dist2 tx ty (pad-belief-entry-x pd) (pad-belief-entry-y pd)) 49.0)) ; physics: 7.0t^2 pad tolerance
        (for/or ([rp (in-list cur-ring-pads)])
          (<= (dist2 tx ty (vector-ref rp 0) (vector-ref rp 1)) 49.0)) ; physics: 7.0t^2 ring pad tolerance
        (for/or ([mp (in-list obs-mineral-pts)])
          (<= (dist2 tx ty (car mp) (cdr mp)) 64.0)) ; physics: 8.0t^2 canonical mineral patch proximity
        (for/or ([gp (in-list obs-geyser-pts)])
          (<= (dist2 tx ty (car gp) (cdr gp)) 90.25)))) ; physics: 9.5t^2 canonical vespene geyser proximity
  (define obs-vis-grid
    (let ([vg (or (and obs-map-grids (hash-ref obs-map-grids 'visibility-grid #f))
                  (hash-ref obs 'visibility-grid #f))])
      (and vg (struct? vg) vg)))
  ;; Capture just the unseen portion once per frame for the forecast.
  ;; Clearing a location must survive losing vision again.
  (define hidden-contacts
    (for/fold ([contacts '()]) ([(tag pair) (in-hash combat-sightings)])
      (define u (cdr pair))
      (define age (- frame (car pair)))
      (define known (hash-ref known-units tag #f))
      (define travel
        (and known (/ (* age (tracked-enemy-unit-speed-tps known)) 22.4))) ; physics: loops per second
      (cond
        [(zero? age) contacts]
        [(or (not known)
             (> travel CONTACT-DEPTH)
             (and obs-vis-grid
                  (contact-cleared? obs-vis-grid (hash-ref u 'x) (hash-ref u 'y) travel)
                  ;; Ordinary vision cannot rule out a unit that just cloaked.
                  (or (not (mobile-cloak-attacker? (unit-type-sym u)))
                      (revealed? (hash-ref u 'x) (hash-ref u 'y)))))
         (hash-remove! combat-sightings tag)
         contacts]
        [else (cons u contacts)])))
  (hash-set! ring-st 'hidden-contacts hidden-contacts)
  ;; Preserve a stationary threat through fog. An empty visible tile
  ;; clears the position without writing off the unit's economic value.
  (for ([tag (in-list (hash-keys deployed-tanks))])
    (define u (hash-ref deployed-tanks tag))
    (when (or (not (hash-has-key? known-units tag))
              (not (eq? (hash-ref raw-unit-types tag #f) 'siege-tank-sieged))
              (and obs-vis-grid (< (hash-ref u 'last-seen-frame) frame)
                   (= 2 (sc2-image-grid-vis-ref obs-vis-grid
                                                (exact-floor (hash-ref u 'x))
                                                (exact-floor (hash-ref u 'y))))))
      (hash-remove! deployed-tanks tag)))
  (define ally-sight-cells
    (if obs-vis-grid
        #f
        (let ([cells (make-hasheqv)])
          (for ([u (in-list ally-units)] #:when (hash? u))
            (define ux (exact->inexact (hash-ref u 'x -999.0))) ; physics: off-map sentinel
            (define uy (exact->inexact (hash-ref u 'y -999.0))) ; physics: off-map sentinel
            (when (and (> ux -500.0) (> uy -500.0))
              (define fly? (ally-unit-flying-for-sight? u))
              (define uz (hash-ref u 'z #f))
              (define sr (hash-ref u 'sight-range #f))
              (define base-r2
                (if (and (real? sr) (> sr 0.0))
                    (* (exact->inexact sr) (exact->inexact sr))
                    (ally-unit-default-sight-r2 u fly?)))
              (define ck (+ (* (+ (quotient (inexact->exact (floor ux)) 16) 64) 256) ; physics: 16.0t sight bucket
                            (+ (quotient (inexact->exact (floor uy)) 16) 64)))
              (hash-set! cells ck (cons (vector ux uy uz fly? base-r2) (hash-ref cells ck '())))))
          cells)))
  (define (fast-ally-sees? px py max-r2 [pad-z #f] [fly-only? #f])
    (if obs-vis-grid
        (= (sc2-image-grid-vis-ref obs-vis-grid (inexact->exact (floor px)) (inexact->exact (floor py))) 2) ; physics: 2 = Visible
        (let ([cx (+ (quotient (inexact->exact (floor px)) 16) 64)]
              [cy (+ (quotient (inexact->exact (floor py)) 16) 64)]
              [mr2 (exact->inexact max-r2)])
          (for*/or ([dx (in-range -1 2)] [dy (in-range -1 2)]) ; physics: 3x3 16t cells cover <=16.0t sight radius
            (for/or ([sv (in-list (hash-ref ally-sight-cells (+ (* (+ cx dx) 256) (+ cy dy)) '()))])
              (define fly? (vector-ref sv 3))
              (and (or (not fly-only?) fly?)
                   (let ([uz (vector-ref sv 2)])
                     (or fly? (not (real? pad-z)) (not (real? uz))
                         (>= (exact->inexact uz) (- (exact->inexact pad-z) 0.5))))
                   (<= (dist2 (vector-ref sv 0) (vector-ref sv 1) px py)
                       (min mr2 (vector-ref sv 4)))))))))
  (define pad-clear-verified-ht
    (let ([ht (hash-ref ring-st 'pad-clear-verified #f)])
      (if (hash? ht)
          ht
          (let ([m (make-hasheq)])
            (hash-set! ring-st 'pad-clear-verified m)
            m))))
  (define (pad-sight-clear-status px py pz)
    (if obs-vis-grid
        (let ([vis? (= (sc2-image-grid-vis-ref obs-vis-grid (inexact->exact (floor px)) (inexact->exact (floor py))) 2)])
          (values vis? vis?))
        (let* ([fly-clears? (fast-ally-sees? px py 81.0 pz #t)]
               [elev-gnd-clears? (and (real? pz) (fast-ally-sees? px py 56.25 pz #f))]
               [close-gnd-clears? (or fly-clears? elev-gnd-clears? (fast-ally-sees? px py 25.0 pz #f))]
               [loose-gnd-clears? (or close-gnd-clears? (fast-ally-sees? px py 56.25 pz #f))])
          (values loose-gnd-clears? close-gnd-clears?))))

  (for ([pd (in-list (opponent-world-model-pads owm))])
    (define px (pad-belief-entry-x pd))
    (define py (pad-belief-entry-y pd))
    (define plabel (pad-belief-entry-label pd))
    (define pz (resolve-pad-z px py plabel))
    (define matching-th
      (for/first ([th (in-list th-bldgs)]
                  #:when (<= (dist2 (tracked-enemy-bldg-x th) (tracked-enemy-bldg-y th) px py) 169.0))
        th))
    (cond
      [matching-th
       (set-pad-belief-entry-state! pd 'confirmed-base)
       (set-pad-belief-entry-base-tag! pd (tracked-enemy-bldg-tag matching-th))
       (set-pad-belief-entry-last-seen-frame! pd frame)
       (hash-set! pad-clear-verified-ht plabel #f)]
      [(eq? plabel 'enemy-main)
       ;; Enemy main TownHall exists at frame 0 unless sight-cleared empty!
       (define-values (cleared? verified?) (pad-sight-clear-status px py pz))
       (if cleared?
           (begin
             (set-pad-belief-entry-state! pd 'confirmed-empty)
             (set-pad-belief-entry-last-cleared-frame! pd frame)
             (hash-set! pad-clear-verified-ht plabel verified?))
           (when (not (eq? (pad-belief-entry-state pd) 'confirmed-empty))
             (set-pad-belief-entry-state! pd 'confirmed-base)))]
      [else
       (define-values (cleared? verified?) (pad-sight-clear-status px py pz))
       (when cleared?
         (set-pad-belief-entry-state! pd 'confirmed-empty)
         (set-pad-belief-entry-base-tag! pd #f)
         (set-pad-belief-entry-last-cleared-frame! pd frame)
         (hash-set! pad-clear-verified-ht plabel verified?)
         (when verified?
           (hash-set! ring-st 'ghost-decayed-pad-labels
                      (remq plabel (hash-ref ring-st 'ghost-decayed-pad-labels '())))))]))

  ;; L86 Track 1 + L96B: Update full expansion-ring pad vision & canonical enemy TownHall presence
  (define visible-enemy-th-pts
    (for/list ([b (in-list enemy-bldgs)]
               #:when (and (hash? b)
                           (not (eq? (hash-ref b 'snapshot? #f) #t))
                           (not (equal? (hash-ref b 'display-type 1) 2)) ; physics: 2 = DisplayType.Snapshot
                           (not (eq? (hash-ref b 'flying? #f) #t))
                           (not (eq? (hash-ref b 'flying #f) #t))
                           (not (eq? (hash-ref b 'is-flying #f) #t))
                           (not (memq (unit-type-sym b) '(command-center-flying orbital-command-flying)))
                           (hash-has-key? TOWNHALL-SYM-SET (sc2-canonical-structure-sym (unit-type-sym b)))
                           (not (hash-ref b 'is-proxy? #f))
                           (real? (hash-ref b 'x #f))
                           (real? (hash-ref b 'y #f))))
      (cons (exact->inexact (hash-ref b 'x)) (exact->inexact (hash-ref b 'y)))))
  (define (ally-or-scan-sees-point? px py r2 [pz #f])
    (or (fast-ally-sees? px py r2 (or pz (resolve-pad-z px py #f)))
        (for/or ([ef (in-list friendly-scans)])
          (define r (fp-scan-radius ef))
          (<= (dist2 (hash-ref ef 'x) (hash-ref ef 'y) px py) (* r r)))))
  (define (visible-enemy-th-near? px py r2)
    (for/or ([pt (in-list visible-enemy-th-pts)])
      (<= (dist2 (car pt) (cdr pt) px py) r2)))
  (for ([rp (in-list cur-ring-pads)])
    (define px (vector-ref rp 0))
    (define py (vector-ref rp 1))
    (define r-pz (if (>= (vector-length rp) 7) (vector-ref rp 6) (resolve-pad-z px py #f)))
    (define vis-th? (visible-enemy-th-near? px py 100.0))
    (define tracked-th
      (and (not vis-th?)
           (for/first ([th (in-list th-bldgs)]
                       #:when (<= (dist2 (tracked-enemy-bldg-x th) (tracked-enemy-bldg-y th) px py) 100.0))
             th)))
    (define visited-now? (ally-or-scan-sees-point? px py 144.0 r-pz))
    (define cleared-now? (and (not vis-th?) (ally-or-scan-sees-point? px py 100.0 r-pz)))
    (when (or visited-now? vis-th?)
      (vector-set! rp 2 frame))
    (cond
      [vis-th?
       (vector-set! rp 3 #t)
       (vector-set! rp 4 frame)]
      [cleared-now?
       (vector-set! rp 3 #f)]
      [tracked-th
       (vector-set! rp 3 #t)
       (vector-set! rp 4 (max (vector-ref rp 4) (tracked-enemy-bldg-last-seen-frame tracked-th)))]
      [else (void)]))

  (define main-pad-empty?
    (let ([mp (and (pair? (opponent-world-model-pads owm)) (car (opponent-world-model-pads owm)))])
      (and mp (eq? (pad-belief-entry-state mp) 'confirmed-empty))))
  (define confirmed-enemy-base-pts
    (let* ([raw-pts
            (append
             (if main-pad-empty? '() (list (cons enemy-x enemy-y)))
             (for/list ([th (in-list th-bldgs)]
                        #:when (canonical-enemy-th-pt? (tracked-enemy-bldg-x th) (tracked-enemy-bldg-y th)))
               (cons (tracked-enemy-bldg-x th) (tracked-enemy-bldg-y th)))
             (for/list ([pt (in-list visible-enemy-th-pts)]
                        #:when (canonical-enemy-th-pt? (car pt) (cdr pt)))
               pt)
             (for/list ([rp (in-list cur-ring-pads)]
                        #:when (vector-ref rp 3))
               (cons (vector-ref rp 0) (vector-ref rp 1))))]
           [pruned
            (for/list ([pt (in-list raw-pts)]
                       #:when (or (visible-enemy-th-near? (car pt) (cdr pt) 100.0) ; physics: 10.0t^2 visible TH confirmation
                                  (not (ally-or-scan-sees-point? (car pt) (cdr pt) 100.0)))) ; physics: 10.0t^2 sight clear check
              pt)])
      (reverse
       (for/fold ([dedup '()]) ([pt (in-list pruned)])
         (if (for/or ([ex (in-list dedup)])
               (<= (dist2 (car pt) (cdr pt) (car ex) (cdr ex)) 196.0)) ; physics: 14.0t^2 distinct canonical base separation
             dedup
             (cons pt dedup))))))
  (hash-set! ring-st 'confirmed-enemy-base-pts confirmed-enemy-base-pts)
  ;; W57-P1-5A: Track directly-observed worker counts on mature scouted enemy TownHalls
  ;; (refreshed within <= 60s) so wiped empty mineral lines cannot lock OWM at phantom saturation.
  (define vis-enemy-worker-pts
    (for/list ([u (in-list enemy-units)]
               #:when (and (hash? u)
                           (not (equal? (hash-ref u 'display-type 1) 2)) ; physics: live visible unit (not fog snapshot)
                           (not (or (hash-ref u 'is-hallucination #f) (hash-ref u 'hallucination #f)))
                           (hash-has-key? WORKER-SYM-SET (sc2-canonical-unit-sym (unit-type-sym u)))
                           (real? (hash-ref u 'x #f))
                           (real? (hash-ref u 'y #f))))
      (cons (exact->inexact (hash-ref u 'x)) (exact->inexact (hash-ref u 'y)))))
  (define vis-workers-now (length vis-enemy-worker-pts))
  (define prev-base-w-obs (hash-ref ring-st 'base-worker-obs '()))
  (define updated-base-w-obs
    (let ([kept-obs
           (filter
            (lambda (rec)
              (and (vector? rec)
                   (>= (- frame (vector-ref rec 2)) 0)
                   (<= (- frame (vector-ref rec 2)) OWM-BASE-WORKER-SCOUT-FRESH-FRAMES)
                   (for/or ([bpt (in-list confirmed-enemy-base-pts)])
                     (<= (dist2 (vector-ref rec 0) (vector-ref rec 1) (car bpt) (cdr bpt)) 196.0)))) ; physics: 14.0t^2 surviving base match
            prev-base-w-obs)])
      (for/fold ([acc kept-obs]) ([bpt (in-list confirmed-enemy-base-pts)])
        (define bx (car bpt))
        (define by (cdr bpt))
        (define m-th
          (for/first ([th (in-list th-bldgs)]
                      #:when (<= (dist2 (tracked-enemy-bldg-x th) (tracked-enemy-bldg-y th) bx by) 196.0))
            th))
        (define mature-base?
          (or (not m-th)
              (and (>= (tracked-enemy-bldg-build-progress m-th) 0.99)
                   (>= (- frame (tracked-enemy-bldg-ready-frame m-th)) 672)))) ; physics: >= 30s post-completion mature base
        (if (and (>= frame OWM-BASE-WORKER-SCOUT-MIN-FRAME)
                 mature-base?
                 (ally-or-scan-sees-point? bx by 64.0)) ; physics: 8.0t direct sight/scan inside mineral line
            (let ([local-w
                   (for/sum ([wpt (in-list vis-enemy-worker-pts)]
                             #:when (<= (dist2 (car wpt) (cdr wpt) bx by) 256.0)) ; physics: 16.0t mineral-line radius
                     1)])
              (when (= local-w 0)
                (for ([kv (in-list (hash->list known-units))]
                      #:when (and (hash-has-key? WORKER-SYM-SET (tracked-enemy-unit-type (cdr kv)))
                                  (< (tracked-enemy-unit-last-seen-frame (cdr kv)) frame)
                                  (<= (dist2 (tracked-enemy-unit-x (cdr kv))
                                             (tracked-enemy-unit-y (cdr kv))
                                             bx by)
                                      196.0))) ; physics: 14.0t^2 direct-vision ghost worker eviction
                  (hash-remove! known-units (car kv))
                  (hash-remove! raw-unit-types (car kv))
                  (hash-remove! kinematic-anchors (car kv))))
              (cons (vector bx by frame local-w)
                    (filter (lambda (rec)
                              (> (dist2 (vector-ref rec 0) (vector-ref rec 1) bx by) 196.0))
                            acc)))
            acc))))
  (hash-set! ring-st 'base-worker-obs updated-base-w-obs)
  (define any-outer-th-completed?
    (for/or ([cpt (in-list ever-completed-th-pts)])
      (> (dist2 (car cpt) (cdr cpt) enemy-x enemy-y) 196.0))) ; physics: > 14.0t^2 outer TownHall observed complete
  (when any-outer-th-completed?
    (hash-set! ring-st 'ghost-nat-cancelled-1base? #f))
  (define outer-th-recs
    (filter (lambda (th) (> (dist2 (tracked-enemy-bldg-x th) (tracked-enemy-bldg-y th) enemy-x enemy-y) 196.0)) ; physics: > 14.0t^2
            th-bldgs))
  (define uncompleted-outer-th-blocks-b3?
    (and (not any-outer-th-completed?)
         (not macro-evidence-forbids-ghost-1base?)
         (pair? outer-th-recs)
         (for/and ([th (in-list outer-th-recs)])
           (and (not (zerg-macro-nat-th? th))
                (< (tracked-enemy-bldg-build-progress th) 0.99) ; physics: < 0.99 never observed complete
                (>= frame (+ (tracked-enemy-bldg-ready-frame th) 672)) ; physics: >= 30.0s overdue completion confirmation
                (natural-pad-devoid-of-enemy-infra? (tracked-enemy-bldg-x th) (tracked-enemy-bldg-y th))
                (or (outer-th-onebase-flood-signal? th) (>= raw-obs-prod-cnt 3)))))) ; pro-data: >= 3 facilities on unconfirmed Nat

  ;; Step F: Reconstruct Base & Geyser Timelines + Happy-Path Deviation
  ;; L86D + L96B: Filter to canonically placed enemy TownHalls and spatially deduplicate
  ;; expansion clusters (`<= 14.0t` -> `dist2 <= 196.0`) so macro Hatcheries, off-pad
  ;; TownHalls, and same-base rebuilds never inflate `confirmed-bases`.
  (define-values (dedup-exp-th-ready-frames dedup-exp-th-start-frames)
    (let ([clusters
           (for/fold ([acc '()])
                     ([th (in-list th-bldgs)]
                      #:when (and (> (dist2 (tracked-enemy-bldg-x th) (tracked-enemy-bldg-y th) enemy-x enemy-y) 196.0) ; physics: >14.0t from enemy main
                                  (canonical-enemy-th-pt? (tracked-enemy-bldg-x th) (tracked-enemy-bldg-y th))))
             (define tx (tracked-enemy-bldg-x th))
             (define ty (tracked-enemy-bldg-y th))
             (define trf (tracked-enemy-bldg-ready-frame th))
             (define tsf (tracked-enemy-bldg-start-frame th))
             (define matched? #f)
             (define next-acc
               (for/list ([cl (in-list acc)])
                 (if (and (not matched?)
                          (<= (dist2 tx ty (vector-ref cl 0) (vector-ref cl 1)) 196.0)) ; physics: 14.0t^2 canonical base cluster dedup
                     (begin
                       (set! matched? #t)
                       (vector (vector-ref cl 0)
                               (vector-ref cl 1)
                               (min trf (vector-ref cl 2))
                               (min tsf (vector-ref cl 3))))
                     cl)))
             (if matched?
                 next-acc
                 (cons (vector tx ty trf tsf) next-acc)))])
      (values (sort (map (lambda (cl) (vector-ref cl 2)) clusters) <)
              (sort (map (lambda (cl) (vector-ref cl 3)) clusters) <))))
  (define confirmed-base-ready-frames
    (cons 0 ; initial main TownHall ready at frame 0
          dedup-exp-th-ready-frames))
  (define raw-confirmed-bases-alive
    (if (equal? (hash-ref obs 'confirmed-bases #f) 0)
        0 ; physics: explicit 0-base override
        (length confirmed-enemy-base-pts)))
  (define confirmed-bases
    (max 1 raw-confirmed-bases-alive))
  (define our-race-obs
    (let ([r (or (hash-ref obs 'actual-race #f)
                 (hash-ref obs 'our-race #f)
                 (hash-ref obs 'race #f))])
      (and (memq r '(Protoss Terran Zerg)) r)))
  (define happy-bases (happy-path-expected-bases erace frame our-race-obs))

  ;; Check whether next expected pad (`natural` or `third`) was recently confirmed empty vs unscouted!
  (define pads (opponent-world-model-pads owm))
  (define nat-pad (and (>= (length pads) 2) (second pads)))
  (define third-pad (and (>= (length pads) 3) (third pads)))
  (define fourth-pad (and (>= (length pads) 4) (fourth pads)))

  (define prod-bldg-cnt
    (for/sum ([rec (in-hash-values known-bldgs)])
      (if (hash-has-key? PROD-FACILITY-SYM-SET (tracked-enemy-bldg-canon-type rec)) 1 0)))

  ;; L85/85B Gap B: Remembered enemy main scout, home production/tech counts, latched early pool,
  ;; 1-base double-gas, and latched proxy/1-base rush posterior floor (persisted across fog!).
  (define prev-proxy-vec (hash-ref owm-proxy-state-table owm #f))
  (define prev-scouted-main? (and (vector? prev-proxy-vec) (vector-ref prev-proxy-vec 2) #t))
  (define prev-early-pool? (and (vector? prev-proxy-vec) (vector-ref prev-proxy-vec 3) #t))
  (define prev-latched-kind
    (if (and (vector? prev-proxy-vec) (>= (vector-length prev-proxy-vec) 9))
        (vector-ref prev-proxy-vec 6)
        'none))
  (define prev-latched-floor
    (if (and (vector? prev-proxy-vec) (>= (vector-length prev-proxy-vec) 9))
        (vector-ref prev-proxy-vec 7)
        0.0))
  (define prev-latched-frame
    (if (and (vector? prev-proxy-vec) (>= (vector-length prev-proxy-vec) 9))
        (vector-ref prev-proxy-vec 8)
        -9999))

  ;; Main scout latch: ally ACTUALLY enters enemy main interior (`<= 11.0t` of `enemy-x,y`),
  ;; OR explicit `'scouted-enemy-main? #t`, OR we observed a main-interior production/tech
  ;; structure (`<= 14.0t` of `enemy-x,y` and `> 10.0t` from natural).
  ;; L85C: Excludes `GEYSER-BLDG-SYM-SET` (spotting main Assimilators/Refineries alone from
  ;; edge vision MUST NOT prematurely latch `scouted-enemy-main?` with `home-prod-cnt = 0`!).
  (define (main-interior-confirm-sym? ctype)
    (or (hash-has-key? PROD-FACILITY-SYM-SET ctype)
        (hash-has-key? HOME-TECH-BLDG-SYM-SET ctype)
        (eq? ctype 'spawning-pool)))
  (define saw-main-interior-bldg?
    (or (for/or ([rec (in-hash-values known-bldgs)])
          (define ctype (tracked-enemy-bldg-canon-type rec))
          (and (main-interior-confirm-sym? ctype)
               (not (tracked-enemy-bldg-is-proxy? rec))
               (<= (dist2 (tracked-enemy-bldg-x rec) (tracked-enemy-bldg-y rec) enemy-x enemy-y) 196.0)
               (> (dist2 (tracked-enemy-bldg-x rec) (tracked-enemy-bldg-y rec) enemy-nat-x enemy-nat-y) 100.0)))
        (for/or ([b (in-list enemy-bldgs)] #:when (hash? b))
          (define ctype (sc2-canonical-structure-sym (unit-type-sym b)))
          (define bx (exact->inexact (hash-ref b 'x enemy-x)))
          (define by (exact->inexact (hash-ref b 'y enemy-y)))
          (and (main-interior-confirm-sym? ctype)
               (not (hash-ref b 'is-proxy? #f))
               (<= (dist2 bx by enemy-x enemy-y) 196.0)
               (> (dist2 bx by enemy-nat-x enemy-nat-y) 100.0)))))
  (define scouted-enemy-main?
    (or prev-scouted-main?
        (eq? (hash-ref obs 'scouted-enemy-main? #f) #t)
        (fast-ally-sees? enemy-x enemy-y 121.0)
        saw-main-interior-bldg?))

  ;; L85C: Remembered home production & home tech structure counts: include buildings within
  ;; `<= 44.0t` (`1936.0`) of enemy main OR `<= 16.0t` (`256.0`) of enemy natural so natural-choke
  ;; wall Gateways (`~34.5t` from enemy main) are NEVER miscounted as missing main production!
  (define (in-enemy-home-area? bx by)
    (or (<= (dist2 bx by enemy-x enemy-y) 1936.0)
        (<= (dist2 bx by enemy-nat-x enemy-nat-y) 256.0)))
  (define known-home-prod-cnt
    (for/sum ([rec (in-hash-values known-bldgs)])
      (if (and (not (tracked-enemy-bldg-is-proxy? rec))
               (hash-has-key? PROD-FACILITY-SYM-SET (tracked-enemy-bldg-canon-type rec))
               (in-enemy-home-area? (tracked-enemy-bldg-x rec) (tracked-enemy-bldg-y rec)))
          1 0)))
  (define known-home-tech-cnt
    (for/sum ([rec (in-hash-values known-bldgs)])
      (if (and (not (tracked-enemy-bldg-is-proxy? rec))
               (hash-has-key? HOME-TECH-BLDG-SYM-SET (tracked-enemy-bldg-canon-type rec))
               (in-enemy-home-area? (tracked-enemy-bldg-x rec) (tracked-enemy-bldg-y rec)))
          1 0)))
  (define untagged-home-prod-cnt
    (for/sum ([b (in-list enemy-bldgs)] #:when (hash? b))
      (define tag (hash-ref b 'id 0))
      (define ctype (sc2-canonical-structure-sym (unit-type-sym b)))
      (define bx (exact->inexact (hash-ref b 'x enemy-x)))
      (define by (exact->inexact (hash-ref b 'y enemy-y)))
      (if (and (or (not (exact-integer? tag)) (<= tag 0))
               (not (hash-ref b 'is-proxy? #f))
               (hash-has-key? PROD-FACILITY-SYM-SET ctype)
               (in-enemy-home-area? bx by))
          1 0)))
  (define untagged-home-tech-cnt
    (for/sum ([b (in-list enemy-bldgs)] #:when (hash? b))
      (define tag (hash-ref b 'id 0))
      (define ctype (sc2-canonical-structure-sym (unit-type-sym b)))
      (define bx (exact->inexact (hash-ref b 'x enemy-x)))
      (define by (exact->inexact (hash-ref b 'y enemy-y)))
      (if (and (or (not (exact-integer? tag)) (<= tag 0))
               (not (hash-ref b 'is-proxy? #f))
               (hash-has-key? HOME-TECH-BLDG-SYM-SET ctype)
               (in-enemy-home-area? bx by))
          1 0)))
  (define home-prod-cnt (+ known-home-prod-cnt untagged-home-prod-cnt))
  (define home-tech-cnt (+ known-home-tech-cnt untagged-home-tech-cnt))

  ;; L85C: True cheese Spawning Pool latch ONLY (`12-pool` / `13-12` / `14-pool`, NEVER normal
  ;; `16-pool` / `16-hatch`!): `est-start <= 950` (`42.5s`), `bp >= 0.99` at `<= 1950` (`87s`),
  ;; `bp >= 0.50` at `<= 1450` (`65s`), or `>= 6` Zerglings at `<= 2700` (`2:00`, not 4 anti-scout Lings!).
  (define recent-zergling-cnt
    (+ (for/sum ([rec (in-hash-values known-units)])
         (if (and (eq? (tracked-enemy-unit-type rec) 'zergling)
                  (<= (- frame (tracked-enemy-unit-last-seen-frame rec)) 224))
             1 0))
       (for/sum ([u (in-list enemy-units)] #:when (hash? u))
         (define tag (hash-ref u 'id 0))
         (if (and (or (not (exact-integer? tag)) (<= tag 0))
                  (eq? (sc2-canonical-unit-sym (unit-type-sym u)) 'zergling))
             1 0))))
  (define early-zergling-cnt
    (if (> frame 2700) 0 recent-zergling-cnt))
  (define early-pool-now?
    (or (for/or ([rec (in-hash-values known-bldgs)])
          (and (eq? (tracked-enemy-bldg-canon-type rec) 'spawning-pool)
               (or (<= (tracked-enemy-bldg-start-frame rec) 950)
                   (and (>= (tracked-enemy-bldg-build-progress rec) 0.99)
                        (<= (tracked-enemy-bldg-last-seen-frame rec) 1950))
                   (and (>= (tracked-enemy-bldg-build-progress rec) 0.50)
                        (<= (tracked-enemy-bldg-last-seen-frame rec) 1450)))))
        (for/or ([b (in-list enemy-bldgs)] #:when (hash? b))
          (define ctype (sc2-canonical-structure-sym (unit-type-sym b)))
          (define bp (max 0.0 (min 1.0 (exact->inexact (hash-ref b 'build-progress 1.0)))))
          (define est-start (max 0 (- frame (exact-round (* bp (structure-build-frames 'spawning-pool))))))
          (and (eq? ctype 'spawning-pool)
               (or (<= est-start 950)
                   (and (>= bp 0.99) (<= frame 1950))
                   (and (>= bp 0.50) (<= frame 1450)))))
        (and (<= frame 2700) (>= early-zergling-cnt 6))))
  ;; Clear early-pool latch immediately on peaceful Pool-first -> Natural Hatchery (`<= 85s` natural
  ;; start or `> 27s` non-12-Pool macro Pool-first) with `< 4` Zerglings seen and `0` near our side,
  ;; or past `3:15` (`4368f`) once opponent has `>= 2` bases and `< 6` recent Zerglings.
  (define total-zerglings-seen
    (+ (for/sum ([rec (in-hash-values known-units)])
         (if (eq? (tracked-enemy-unit-type rec) 'zergling) 1 0))
       (hash-ref killed-unit-counts-ht 'zergling 0)
       (for/sum ([u (in-list enemy-units)] #:when (hash? u))
         (define tag (hash-ref u 'id 0))
         (if (and (or (not (exact-integer? tag)) (<= tag 0))
                  (eq? (sc2-canonical-unit-sym (unit-type-sym u)) 'zergling))
             1 0))))
  (define zergling-near-our-side?
    (or (for/or ([rec (in-hash-values known-units)])
          (and (eq? (tracked-enemy-unit-type rec) 'zergling)
               (let ([ux (tracked-enemy-unit-x rec)]
                     [uy (tracked-enemy-unit-y rec)])
                 (< (min (dist2 ux uy base-x base-y) (dist2 ux uy nat-x nat-y))
                    (dist2 ux uy enemy-x enemy-y)))))
        (for/or ([u (in-list enemy-units)] #:when (hash? u))
          (and (eq? (sc2-canonical-unit-sym (unit-type-sym u)) 'zergling)
               (let ([ux (exact->inexact (hash-ref u 'x enemy-x))]
                     [uy (exact->inexact (hash-ref u 'y enemy-y))])
                 (< (min (dist2 ux uy base-x base-y) (dist2 ux uy nat-x nat-y))
                    (dist2 ux uy enemy-x enemy-y)))))))
  (define earliest-exp-th-start-f
    (if (pair? dedup-exp-th-start-frames)
        (car dedup-exp-th-start-frames)
        (for/fold ([best #f]) ([b (in-list enemy-bldgs)] #:when (hash? b))
          (define ct (sc2-canonical-structure-sym (unit-type-sym b)))
          (define bx (exact->inexact (hash-ref b 'x enemy-x)))
          (define by (exact->inexact (hash-ref b 'y enemy-y)))
          (if (and (hash-has-key? TOWNHALL-SYM-SET ct)
                   (> (dist2 bx by enemy-x enemy-y) 196.0)) ; physics: > 14.0t^2 from enemy main
              (let* ([bp (max 0.0 (min 1.0 (exact->inexact (hash-ref b 'build-progress 1.0))))]
                     [sf (max 0 (- frame (exact-round (* bp (structure-build-frames ct)))))])
                (if (or (not best) (< sf best)) sf best))
              best))))
  (define earliest-pool-start-f
    (for/fold ([best #f]) ([rec (in-hash-values known-bldgs)])
      (if (eq? (tracked-enemy-bldg-canon-type rec) 'spawning-pool)
          (let ([sf (tracked-enemy-bldg-start-frame rec)])
            (if (or (not best) (< sf best)) sf best))
          best)))
  (define peaceful-pool-first-nat?
    (and (>= confirmed-bases 2) ; physics: >= 2 confirmed enemy bases (main + natural Hatchery)
         (< total-zerglings-seen 4) ; pro-data: < 4 Zerglings seen on defensive Pool-first
         (not zergling-near-our-side?)
         (or (and earliest-exp-th-start-f (<= earliest-exp-th-start-f 1904)) ; pro-data: <= 85.0s (1904f) natural Hatchery start
             (and earliest-pool-start-f (> earliest-pool-start-f 605))))) ; pro-data: > 27.0s (605f) non-12-Pool macro Pool-first
  (define early-pool-cleared-peaceful?
    (or peaceful-pool-first-nat?
        (and (>= confirmed-bases 2)
             (> frame 4368) ; pro-data: > 3:15 (4368f) peaceful 2-base expiry
             (< recent-zergling-cnt 6))))
  (define early-pool-latched?
    (and (not early-pool-cleared-peaceful?)
         (or prev-early-pool? early-pool-now?)))

  ;; L85B: Direct proxy combat/production structure remembered across fog!
  ;; Catches BOTH near-base proxies AND mid-map proxies (`> 42t` from enemy main and closer to us
  ;; than enemy main, OR `> 48t` from enemy main before `4:45`), while EXCLUDING expansion-block
  ;; `engineering-bay` / lone natural-pad `pylon` so normal macro expansion blocks never false-fire!
  (define (proxy-combat-bldg-sym? ctype)
    (or (hash-has-key? PROD-FACILITY-SYM-SET ctype)
        (not (not (memq ctype '(photon-cannon bunker spine-crawler))))))
  (define proxy-bldg-remembered?
    (for/or ([rec (in-hash-values known-bldgs)])
      (define ctype (tracked-enemy-bldg-canon-type rec))
      (define bx (tracked-enemy-bldg-x rec))
      (define by (tracked-enemy-bldg-y rec))
      (define d2-en (dist2 bx by enemy-x enemy-y))
      (define d2-us (min (dist2 bx by base-x base-y) (dist2 bx by nat-x nat-y)))
      (and (proxy-combat-bldg-sym? ctype)
           (or (tracked-enemy-bldg-is-proxy? rec)
               (and (> d2-en 1764.0)
                    (or (< d2-us d2-en)
                        (> d2-en 2304.0)))))))

  ;; L86D: Spatially dedup geysers (`<= 2.5t` -> `dist2 <= 6.25`, merging tagged + untagged)
  ;; AND cap at `<= 2` geysers within `12.0t` (`144.0`) of the same expansion pad so Snapshot
  ;; tag-churn can never inflate `confirmed-geyser-cnt` above physical SC2 geyser limits!
  (define all-raw-geyser-entries
    (append
     (for/list ([rec (in-hash-values known-bldgs)]
                #:when (hash-has-key? GEYSER-BLDG-SYM-SET (tracked-enemy-bldg-canon-type rec)))
       (vector (tracked-enemy-bldg-x rec)
               (tracked-enemy-bldg-y rec)
               (tracked-enemy-bldg-ready-frame rec)
               (tracked-enemy-bldg-last-seen-frame rec)
               (tracked-enemy-bldg-vespene-contents rec)))
     (for/list ([b (in-list enemy-bldgs)]
                #:when (and (hash? b)
                            (let ([tag (hash-ref b 'id 0)])
                              (or (not (exact-integer? tag)) (<= tag 0)))
                            (hash-has-key? GEYSER-BLDG-SYM-SET (sc2-canonical-structure-sym (unit-type-sym b)))))
       (vector (exact->inexact (hash-ref b 'x enemy-x))
               (exact->inexact (hash-ref b 'y enemy-y))
               (+ frame (remaining-build-frames
                         (sc2-canonical-structure-sym (unit-type-sym b))
                         (max 0.0 (min 1.0 (hash-ref b 'build-progress 1.0)))))
               frame
               (let ([vc (hash-ref b 'vespene-contents 0)]) (if (exact-integer? vc) vc 0))))))
  (define dedup-geyser-vecs
    (let* ([spatially-deduped
            (reverse
             (for/fold ([acc '()]) ([g (in-list all-raw-geyser-entries)])
               (define gx (vector-ref g 0))
               (define gy (vector-ref g 1))
               (define matched? #f)
               (define next-acc
                 (for/list ([ex (in-list acc)])
                   (if (and (not matched?)
                            (<= (dist2 gx gy (vector-ref ex 0) (vector-ref ex 1)) 6.25))
                       (let* ([vc1 (vector-ref ex 4)]
                              [vc2 (vector-ref g 4)]
                              [best-vc
                               (cond [(and (> vc1 0) (> vc2 0)) (min vc1 vc2)]
                                     [(> vc1 0) vc1]
                                     [(> vc2 0) vc2]
                                     [else 0])])
                         (set! matched? #t)
                         (vector (vector-ref ex 0)
                                 (vector-ref ex 1)
                                 (min (vector-ref ex 2) (vector-ref g 2))
                                 (max (vector-ref ex 3) (vector-ref g 3))
                                 best-vc))
                       ex)))
               (if matched? next-acc (cons g next-acc))))]
           [pad-anchors
            (append confirmed-enemy-base-pts
                    (for/list ([rp (in-list cur-ring-pads)])
                      (cons (vector-ref rp 0) (vector-ref rp 1))))]
           [pad-counts (make-hasheqv)])
      (reverse
       (for/fold ([kept '()]) ([g (in-list spatially-deduped)])
         (define gx (vector-ref g 0))
         (define gy (vector-ref g 1))
         (define pad-idx
           (for/first ([pa (in-list pad-anchors)]
                       [idx (in-naturals 0)]
                       #:when (<= (dist2 gx gy (car pa) (cdr pa)) 144.0))
             idx))
         (if pad-idx
             (let ([cnt (hash-ref pad-counts pad-idx 0)])
               (if (< cnt 2)
                   (begin
                     (hash-set! pad-counts pad-idx (add1 cnt))
                     (cons g kept))
                   kept))
             (cons g kept))))))
  (define known-geysers
    (for/list ([g (in-list dedup-geyser-vecs)])
      (list (vector-ref g 2) (vector-ref g 3) (vector-ref g 4))))
  ;; If gas tech/units were implied (`extractor`/`refinery`/`assimilator` in `implied-set`) and 0 geysers directly seen,
  ;; infer at least 1 geyser ready by `min(frame - 448, 1200)`!
  (define eff-geysers
    (if (and (null? known-geysers)
             (or (set-member? implied-set 'extractor)
                 (set-member? implied-set 'refinery)
                 (set-member? implied-set 'assimilator)))
        (list (list (min (max 400 (- frame 448)) 1200) frame 0))
        known-geysers))
  (define confirmed-geyser-cnt (length eff-geysers))

  ;; L85C Gap B/C: 1-base double-gas (`<= 1` confirmed base, `>= 2` remembered geysers):
  ;; - Terran: `>= 145s` (`3248f`) so normal 1-Rax FE never false-fires `< 145s`.
  ;; - Protoss: `>= 2:40` (`3584f`), OR `>= 2:00` (`2688f`) ONLY if `scouted-enemy-main?` AND
  ;;   `home-tech-cnt == 0` AND `home-prod-cnt <= 1` (catches Proxy Stargate @ 2:15 while
  ;;   normal 2-Gate 2-Gas PvP macro openings NEVER false-fire!).
  ;; - Zerg/Unknown: `>= 2:00` (`2688f`).
  (define nat-pad-confirmed-empty-since-115s?
    (and nat-pad
         (eq? (pad-belief-entry-state nat-pad) 'confirmed-empty)
         (>= (pad-belief-entry-last-cleared-frame nat-pad) 2576) ; pro-data: >= 115.0s (2576f) post-FE empty Natural check
         (hash-ref pad-clear-verified-ht (pad-belief-entry-label nat-pad) #f)))
  (define natural-verified-empty?
    (and nat-pad-confirmed-empty-since-115s?
         (<= 0 (- frame (pad-belief-entry-last-cleared-frame nat-pad))
             OWM-NEG-SCOUT-FRESH-FRAMES)))
  (define enemy-rush-army-on-our-half-val
    (+ (for/sum ([urec (in-hash-values known-units)])
         (define ut (tracked-enemy-unit-type urec))
         (define ux (tracked-enemy-unit-x urec))
         (define uy (tracked-enemy-unit-y urec))
         (if (and (not (hash-has-key? WORKER-SYM-SET ut)) (not (hash-has-key? NONCOMBAT-UNIT-SET ut))
                  (not (free-summon-unit-sym? ut))
                  (<= (- frame (tracked-enemy-unit-last-seen-frame urec)) 1008) ; physics: <= 45.0s (1008f) recent presence
                  (< (min (dist2 ux uy base-x base-y) (dist2 ux uy nat-x nat-y))
                     (min (dist2 ux uy enemy-x enemy-y) (dist2 ux uy enemy-nat-x enemy-nat-y))))
             (+ (tracked-enemy-unit-min-cost urec) (exact-round (* 1.5 (tracked-enemy-unit-gas-cost urec)))) ; physics: 1.0*M+1.5*G
             0))
       (for/sum ([u (in-list enemy-units)] #:when (hash? u))
         (define tag (hash-ref u 'id 0))
         (define ut (sc2-canonical-unit-sym (unit-type-sym u)))
         (define ux (exact->inexact (hash-ref u 'x enemy-x)))
         (define uy (exact->inexact (hash-ref u 'y enemy-y)))
         (if (and (or (not (exact-integer? tag)) (<= tag 0))
                  (not (hash-has-key? WORKER-SYM-SET ut)) (not (hash-has-key? NONCOMBAT-UNIT-SET ut))
                  (not (free-summon-unit-sym? ut))
                  (< (min (dist2 ux uy base-x base-y) (dist2 ux uy nat-x nat-y))
                     (min (dist2 ux uy enemy-x enemy-y) (dist2 ux uy enemy-nat-x enemy-nat-y))))
             (let-values ([(um ug) (entity-cumulative-min-gas ut)]) (+ um (exact-round (* 1.5 ug)))) ; physics: 1.0*M+1.5*G
             0))))
  (define has-live-scout-or-pad-context?
    (or (pair? cur-ring-pads) (pair? ally-units) (pair? ally-bldgs)
        (real? (hash-ref obs 'our-workers #f)) (real? (hash-ref obs 'our-bases #f))))
  (define unscouted-1base-clamp-forbidden-past-4m?
    (and (= confirmed-bases 1)
         (> frame 5376) ; pro-data: > 240.0s (5376f = 4:00) unscouted Natural 1-base clamp expiry
         has-live-scout-or-pad-context?
         (not nat-pad-confirmed-empty-since-115s?)
         (< enemy-rush-army-on-our-half-val 450))) ; pro-data: < 450 enemy combat value on our map half
  (define enemy-1base-double-gas?
    (and (<= confirmed-bases 1)
         (>= confirmed-geyser-cnt 2)
         (<= frame 6384)
         (or (not unscouted-1base-clamp-forbidden-past-4m?)
             (and scouted-enemy-main? (= home-tech-cnt 0))) ; pro-data: preserve missing-main-tech proxy alert
         (cond
           [(eq? erace 'Terran) (>= frame 3248)]
           [(eq? erace 'Protoss)
            (or (>= frame 3584)
                (and (>= frame 2688)
                     scouted-enemy-main?
                     (= home-tech-cnt 0)
                     (<= home-prod-cnt 1)))]
           [else (>= frame 2688)])))

  (define next-overdue-pad
    (cond
      [(and (< confirmed-bases 2) (>= happy-bases 2)) nat-pad]
      [(and (< confirmed-bases 3) (>= happy-bases 3)) third-pad]
      [(and (< confirmed-bases 4) (>= happy-bases 4)) fourth-pad]
      [else #f]))

  ;; L86C Track A: Count stale/unscouted outer expansion pads on the opponent half of the map.
  (define ring-stale-frames (SC2-SECONDS->FRAMES 60.0)) ; physics: one minute since the last sighting
  (define stale-ring-pads-now
    (let ([own-ref-pts (list (cons base-x base-y) (cons nat-x nat-y))])
      (for/sum ([rp (in-list cur-ring-pads)])
        (if (and (vector? rp)
                 (>= (vector-length rp) 6)
                 (not (pad-near-own-base? (vector-ref rp 0) (vector-ref rp 1) own-ref-pts))
                 (pad-is-stale? rp frame ring-stale-frames))
            1 0))))
  (define overdue-pad-confirmed-empty?
    (and next-overdue-pad
         (eq? (pad-belief-entry-state next-overdue-pad) 'confirmed-empty)
         (<= (- frame (pad-belief-entry-last-cleared-frame next-overdue-pad)) 1680))) ; physics: cleared within 75s
  (define overdue-pad-clear-verified?
    (and overdue-pad-confirmed-empty?
         (or (< frame OWM-NEG-SCOUT-THIRD-MIN-FRAME) ; pro-data: < 7:00 empty overdue pad verifies stopped-expanding
             (< stale-ring-pads-now 2)) ; physics: >= 7:00 with >= 2 unscouted outer pads, one empty pad does not rule out alt 3rd/4th
         (hash-ref pad-clear-verified-ht (pad-belief-entry-label next-overdue-pad) #f)))
  ;; W55-P1-5 + W60-P0-1C: Direct negative-scout pad clearance at enemy Natural (>= 4:30 / 6048f)
  ;; and enemy 3rd (>= 7:00 / 9408f), refreshed within 90s (2016f at 22.4 fps). Past 7:00, do NOT
  ;; hard-cap bases/workers from one empty pad while >= 2 outer expansion pads remain unscouted.
  (define (pad-neg-scout-cleared-fresh? pd min-frame)
    (and pd
         (>= frame min-frame)
         (eq? (pad-belief-entry-state pd) 'confirmed-empty)
         (>= (pad-belief-entry-last-cleared-frame pd) (- min-frame 1344)) ; physics: cleared within 60s before or after cutoff
         (>= frame (pad-belief-entry-last-cleared-frame pd))
         (<= (- frame (pad-belief-entry-last-cleared-frame pd)) OWM-NEG-SCOUT-FRESH-FRAMES)
         (hash-ref pad-clear-verified-ht (pad-belief-entry-label pd) #f)))
  (define nat-neg-scout-empty?
    (and (<= confirmed-bases 1)
         (or (< frame OWM-NEG-SCOUT-THIRD-MIN-FRAME) ; pro-data: < 7:00 empty Natural always anchors 1-base
             (< stale-ring-pads-now 2)) ; physics: >= 7:00 require < 2 unscouted outer pads before 1-base cap
         (pad-neg-scout-cleared-fresh? nat-pad OWM-NEG-SCOUT-NAT-MIN-FRAME)))
  (define third-neg-scout-empty?
    (and (<= confirmed-bases 2)
         (< stale-ring-pads-now 2) ; physics: >= 2 unscouted outer pads may hold alternate 3rd/4th base
         (pad-neg-scout-cleared-fresh? third-pad OWM-NEG-SCOUT-THIRD-MIN-FRAME)))
  (define neg-scout-base-cap
    (cond
      [nat-neg-scout-empty? 1] ; physics: confirmed empty Natural >= 4:30 caps unobserved phantom bases at 1
      [third-neg-scout-empty? (max 1 (min 2 confirmed-bases))] ; physics: confirmed empty 3rd >= 7:00 caps unobserved bases at <= 2
      [else #f]))

  ;; L86C Track A: Past 6:00 (`8064f`), do NOT let main/nat production density (`>= 3 * confirmed-bases`)
  ;; freeze `eff-bases` when `>= 3` outer ring pads are stale/unscouted! Keep `stopped-expanding?`
  ;; active `< 6:00` OR when `overdue-pad-clear-verified?` is genuinely true.
  (define prod-surge-blocks-expand?
    (and (>= prod-bldg-cnt (* 3 confirmed-bases))
         (not unscouted-1base-clamp-forbidden-past-4m?)
         (or (< frame 8064) ; pro-data: pre-6:00 1/2-base production surge window
             (< stale-ring-pads-now 3))))
  ;; Do NOT collapse `eff-bases` or trigger `0.85` all-in unseen weight purely from unverified
  ;; natural/3rd sight-cliff checks (`overdue-pad-clear-verified?` requires flyer, verified elevation,
  ;; or direct on-pad vision <= 5.0t). Cap 1-base double-gas inference at `<= 6384f` (`4:45`)
  ;; whenever enemy natural/ring expansion pads are unscouted or stale (`> 1344f` = `60s`).
  (define (belief-pad-stale-or-unscouted? pd)
    (and pd
         (not (eq? (pad-belief-entry-state pd) 'confirmed-base))
         (or (not (eq? (pad-belief-entry-state pd) 'confirmed-empty))
             (< (pad-belief-entry-last-cleared-frame pd) 0)
             (> (- frame (pad-belief-entry-last-cleared-frame pd)) 1344)))) ; physics: > 60.0s (1344f) stale pad check
  (define enemy-exp-pads-unscouted-or-stale?
    (if (pair? cur-ring-pads)
        (or (>= stale-ring-pads-now 2) ; physics: >= 2 stale/unscouted outer ring pads (> 60s)
            (belief-pad-stale-or-unscouted? nat-pad))
        (or (belief-pad-stale-or-unscouted? nat-pad)
            (belief-pad-stale-or-unscouted? third-pad))))
  (define one-base-double-gas-blocks-expand?
    (and (= confirmed-bases 1)
         (>= confirmed-geyser-cnt 2)
         (>= frame 3584) ; pro-data: 1-base 2-gas cutoff 2:40 (3584f)
         (not unscouted-1base-clamp-forbidden-past-4m?)
         (or (<= frame 6384) ; pro-data: 4:45 (6384f) upper cap when enemy expansion pads are stale/unscouted
             (not enemy-exp-pads-unscouted-or-stale?))))
  (define ghost-nat-1base-latched?
    (and (= confirmed-bases 1)
         (not macro-evidence-forbids-ghost-1base?)
         (eq? (hash-ref ring-st 'ghost-nat-cancelled-1base? #f) #t)))
  (define stopped-expanding?
    (or early-worker-rush-active?
        ghost-nat-1base-latched?
        (and (< confirmed-bases happy-bases)
             (or overdue-pad-clear-verified?
                 (and neg-scout-base-cap #t)
                 prod-surge-blocks-expand?
                 one-base-double-gas-blocks-expand?))))

  (define unscouted-expansion-ambiguity?
    (and (< confirmed-bases happy-bases)
         (not uncompleted-outer-th-blocks-b3?)
         (not stopped-expanding?)))

  (define own-pts
    (and (pair? cur-ring-pads)
         (append (list (cons base-x base-y) (cons nat-x nat-y))
                 (for/list ([ab (in-list ally-bldgs)]
                            #:when (and (hash? ab)
                                        (hash-has-key? TOWNHALL-SYM-SET
                                                       (sc2-canonical-structure-sym (unit-type-sym ab)))
                                        (real? (hash-ref ab 'x #f))
                                        (real? (hash-ref ab 'y #f))))
                   (cons (exact->inexact (hash-ref ab 'x))
                         (exact->inexact (hash-ref ab 'y)))))))
  (define (unclaimed-outer-pad? rp)
    (and (vector? rp) (>= (vector-length rp) 6)
         (not (vector-ref rp 3))
         (not (pad-near-own-base? (vector-ref rp 0) (vector-ref rp 1) own-pts))
         (> (dist2 (vector-ref rp 0) (vector-ref rp 1) enemy-x enemy-y) 196.0))) ; physics: outside the 14t main footprint

  ;; A count of bases does not tell us which sites are occupied. If the
  ;; expected site is known, search the enemy ring in distance order.
  ;; Uncertain ground vision still needs a scout at the original site.
  (define urgent-scout-pad
    (and unscouted-expansion-ambiguity?
         next-overdue-pad
         (let ([px (pad-belief-entry-x next-overdue-pad)]
               [py (pad-belief-entry-y next-overdue-pad)])
           (if (or (eq? (pad-belief-entry-state next-overdue-pad) 'confirmed-base)
                   (and overdue-pad-confirmed-empty?
                        (hash-ref pad-clear-verified-ht (pad-belief-entry-label next-overdue-pad) #f)))
               (for/first ([rp (in-list cur-ring-pads)]
                           #:when (and (unclaimed-outer-pad? rp)
                                       (pad-is-stale? rp frame ring-stale-frames))
                           #:do [(define x (vector-ref rp 0)) (define y (vector-ref rp 1))]
                           #:when (and (> (dist2 x y px py) 196.0) ; physics: 14t canonical base separation
                                       (< (dist2 x y enemy-x enemy-y) (dist2 x y base-x base-y))))
                 (cons x y))
               (cons px py)))))

  ;; Effective base timeline for cumulative income integration:
  ;; Enforce physical causal ready-frame floor `t_clear + build_frames` on any previously
  ;; sight-cleared outer pad, and cap stale-pad inflation to <= +1 potential ninja base when
  ;; enemy lost expansions down to 1 confirmed base under > 90s map-control silence.
  (define th-sym-causal (case erace [(Zerg) 'hatchery] [(Protoss) 'nexus] [else 'command-center]))
  (define th-build-f-causal (structure-build-frames th-sym-causal))
  (define peak-conf-bases-pre (max (hash-ref ring-st 'max-confirmed-bases 1) confirmed-bases))
  (define enemy-lost-exp-pre? (> peak-conf-bases-pre confirmed-bases))
  (define prior-silence-sec-pre
    (/ (exact->inexact (hash-ref ring-st 'map-ctrl-silence-frames 0)) 22.4)) ; physics: 22.4 Faster fps
  (define endgame-silence-ninja-cap?
    (and enemy-lost-exp-pre?
         (= confirmed-bases 1)
         (> prior-silence-sec-pre 90.0))) ; pro-data: > 90.0s map-control silence after wiping expansions caps ghost inflation
  (define causal-cand-clear-frames
    (if (pair? cur-ring-pads)
        (sort
         (for/list ([rp (in-list cur-ring-pads)] #:when (unclaimed-outer-pad? rp))
           (vector-ref rp 2))
         <)
        (sort
         (for/list ([pd (in-list (list nat-pad third-pad fourth-pad))]
                    #:when (and pd (not (eq? (pad-belief-entry-state pd) 'confirmed-base))))
           (if (eq? (pad-belief-entry-state pd) 'confirmed-empty)
               (pad-belief-entry-last-cleared-frame pd)
               -1))
         <)))
  ;; W58-P1-5B: When >= 6 enemy TownHalls are actually scouted, lift the hyper-macro base ceiling
  ;; smoothly up to 10 bases (preserving normal <= 5-base happy-path estimation 100% intact).
  (define hyper-macro-scouted?
    (>= confirmed-bases OWM-HYPER-MACRO-SCOUTED-BASES-MIN))
  (define eff-happy-bases
    (if (and hyper-macro-scouted?
             (not neg-scout-base-cap)
             (not stopped-expanding?)
             (>= stale-ring-pads-now 2) ; physics: >= 2 stale unscouted outer pads beyond 6 scouted bases
             (>= frame 16128)) ; pro-data: >= 12:00 late hyper-macro expansion horizon
        (min OWM-HYPER-MACRO-MAX-BASES
             (+ confirmed-bases (min 2 (quotient stale-ring-pads-now 2))))
        happy-bases))
  (define eff-base-ready-frames
    (cond
      [(and scouted-enemy-main? (= raw-confirmed-bases-alive 0))
       (if (and (> stale-ring-pads-now 0) (> prod-bldg-cnt 0))
           (list (max 4610 (- frame th-build-f-causal))) ; physics: at most 1 hidden remnant ninja base (~71s build)
           '())]
      [(and (or unscouted-expansion-ambiguity?
                (and hyper-macro-scouted? (> eff-happy-bases confirmed-bases)))
            (< (length confirmed-base-ready-frames) eff-happy-bases))
       (let* ([cur-cnt (length confirmed-base-ready-frames)]
              [eff-happy-cap0
               (if endgame-silence-ninja-cap?
                   (min eff-happy-bases (+ confirmed-bases 1)) ; physics: <= +1 potential ninja base under silence
                   eff-happy-bases)]
              [eff-happy-cap
               (if neg-scout-base-cap
                   (min eff-happy-cap0 neg-scout-base-cap)
                   eff-happy-cap0)]
              [happy-rfs
               (for/fold ([acc '()])
                         ([b-idx (in-range (add1 cur-cnt) (add1 eff-happy-cap))]
                          [k (in-naturals)])
                 (define raw-rf
                   (case b-idx
                     [(2) (case erace [(Zerg) 3340] [(Protoss) 4280] [else 4610])]
                     [(3) (case erace [(Zerg) 6400] [(Protoss) 9540] [else 9990])]
                     [(4) (case erace [(Zerg) 11000] [(Protoss) 13680] [else 14350])]
                     [(5) (case erace [(Zerg) 14350] [(Protoss) 17040] [else 17710])]
                     [else (case erace [(Zerg) 17710] [(Protoss) 20400] [else 21070])]))
                 (cond
                   [(and (pair? cur-ring-pads) (>= k (length causal-cand-clear-frames)))
                    acc] ; physics: no remaining outer map pad for extra hypothesized base
                   [else
                    (define t-clear
                      (if (< k (length causal-cand-clear-frames))
                          (list-ref causal-cand-clear-frames k)
                          -1))
                    (define causal-floor (if (> t-clear 0) (+ t-clear th-build-f-causal) 0))
                    (if (and (> t-clear 0) (> causal-floor frame))
                        acc ; physics: (+ t_clear build_frames) > frame -> 0 completed bases & 0 retroactive income
                        (let ([eff-rf (max raw-rf
                                           causal-floor
                                           (if endgame-silence-ninja-cap? (max 0 (- frame 672)) 0))]) ; physics: <= 30s recent ninja window
                          (cons eff-rf acc)))]))])
         (sort (append confirmed-base-ready-frames happy-rfs) <))]
      [else confirmed-base-ready-frames]))

  (define eff-workers-killed
    (max (opponent-world-model-workers-killed owm)
         (let ([wk (hash-ref obs 'enemy-workers-killed 0)])
           (if (exact-integer? wk) wk 0))))
  ;; L87B Track A: Track timestamped worker-kill deltas so `integrate-opponent-economy/rates`
  ;; naturally rebuilds old kills via active TownHalls instead of subtracting them forever!
  (define prev-recorded-wk (hash-ref ring-st 'last-recorded-workers-killed 0))
  (define cur-kill-events (hash-ref ring-st 'worker-kill-events '()))
  (when (> eff-workers-killed prev-recorded-wk)
    (define delta-wk (- eff-workers-killed prev-recorded-wk))
    (set! cur-kill-events (append cur-kill-events (list (cons frame delta-wk))))
    (hash-set! ring-st 'worker-kill-events cur-kill-events)
    (hash-set! ring-st 'last-recorded-workers-killed eff-workers-killed))
  ;; Reconcile bilateral attrition worker kills, optional score-detail overrides, and
  ;; exact 60.0s (`1344`-frame at 22.4 fps) sliding loss windows for both sides.
  (define prev-attr-wk (hash-ref ring-st 'last-attrition-enemy-wk 0))
  (when (> eff-workers-killed prev-attr-wk)
    (define attr-wk-delta (- eff-workers-killed prev-attr-wk))
    (set! cur-enemy-kill-evs (cons (cons frame (* 50 attr-wk-delta)) cur-enemy-kill-evs)) ; physics: 50M per killed enemy worker
    (hash-set! ring-st 'last-attrition-enemy-wk eff-workers-killed))
  (define obs-own-wk-ov
    (let ([v (hash-ref obs 'own-workers-lost 0)])
      (if (and (exact-integer? v) (> v 0)) v 0)))
  (when (> obs-own-wk-ov cur-own-wk-lost)
    (define d-owk (- obs-own-wk-ov cur-own-wk-lost))
    (set! cur-own-wk-lost obs-own-wk-ov)
    (set! cur-own-loss-evs (cons (cons frame (* 50 d-owk)) cur-own-loss-evs))) ; physics: 50M per lost friendly worker
  (define obs-own-army-ov
    (let ([v (hash-ref obs 'own-army-val-lost 0)])
      (if (and (exact-integer? v) (> v 0)) v 0)))
  (when (> obs-own-army-ov cur-own-army-lost)
    (define d-oa (- obs-own-army-ov cur-own-army-lost))
    (set! cur-own-army-lost obs-own-army-ov)
    (set! cur-own-loss-evs (cons (cons frame d-oa) cur-own-loss-evs)))
  (define obs-own-struct-ov
    (let ([v (hash-ref obs 'own-struct-val-lost 0)])
      (if (and (exact-integer? v) (> v 0)) v 0)))
  (when (> obs-own-struct-ov cur-own-struct-lost)
    (define d-os (- obs-own-struct-ov cur-own-struct-lost))
    (set! cur-own-struct-lost obs-own-struct-ov)
    (set! cur-own-loss-evs (cons (cons frame d-os) cur-own-loss-evs)))
  (define pruned-own-loss-evs
    (filter (lambda (ev)
              (and (pair? ev)
                   (exact-integer? (car ev))
                   (exact-integer? (cdr ev))
                   (<= (- frame (car ev)) 1344))) ; physics: 1344 frames = 60.0s Faster window
            cur-own-loss-evs))
  (define pruned-enemy-kill-evs
    (filter (lambda (ev)
              (and (pair? ev)
                   (exact-integer? (car ev))
                   (exact-integer? (cdr ev))
                   (<= (- frame (car ev)) 1344))) ; physics: 1344 frames = 60.0s Faster window
            cur-enemy-kill-evs))
  (define own-recent-60s-lost-val
    (for/sum ([ev (in-list pruned-own-loss-evs)]) (cdr ev)))
  (define enemy-recent-60s-killed-val
    (for/sum ([ev (in-list pruned-enemy-kill-evs)]) (cdr ev)))
  (define seen-workers-pre
    (for/sum ([rec (in-hash-values known-units)]
              #:when (hash-has-key? WORKER-SYM-SET (tracked-enemy-unit-type rec)))
      1))
  (define main-gas-free-early?
    (and scouted-enemy-main?
         (= confirmed-geyser-cnt 0)
         (not (or (set-member? implied-set 'extractor)
                  (set-member? implied-set 'refinery)
                  (set-member? implied-set 'assimilator)))
         (< frame 4032)))

  ;; Enemy Zerg `Drone -> Foundation` harvester drain events (excluding initial frame-0 main Hatchery)
  (define zerg-morph-events
    (if (eq? erace 'Zerg)
        (let ([skipped-init-main? #f]
              [seen-bldg-syms (for/seteq ([r (in-hash-values known-bldgs)]) (tracked-enemy-bldg-canon-type r))])
          (append
           (for/fold ([evs '()]) ([rec (in-hash-values known-bldgs)])
             (define ct (tracked-enemy-bldg-canon-type rec))
             (define consumes-drone?
               (or (sc2-foundation-consumes-worker? ct)
                   (memq ct '(lair hive))))
             (cond
               [(not consumes-drone?) evs]
               [(and (not skipped-init-main?)
                     (hash-has-key? TOWNHALL-SYM-SET ct)
                     (<= (tracked-enemy-bldg-start-frame rec) 24) ; physics: frame-0 starting main Hatchery
                     (<= (dist2 (tracked-enemy-bldg-x rec) (tracked-enemy-bldg-y rec) enemy-x enemy-y) 196.0)) ; physics: 14.0t^2 main pad
                (set! skipped-init-main? #t)
                evs]
               [else
                (cons (cons (max 1 (tracked-enemy-bldg-start-frame rec)) 1) evs)])) ; physics: 1 Drone consumed per Zerg foundation
           (for/list ([isym (in-set implied-set)]
                      #:when (and (not (set-member? seen-bldg-syms isym))
                                  (not (set-member? destroyed-tech isym))
                                  (sc2-foundation-consumes-worker? isym)))
             (cons (max 448 (- frame 896)) 1)))) ; pro-data: ~40s (896f) prior implied Zerg foundation start
        '()))

  (define econ-cache-box
    (hash-ref! ring-st 'econ-integrator-cache-box (lambda () (box #f))))
  (define-values (cum-min cum-gas est-unobs-gas est-workers est-workers-born
                  est-min-rate est-gas-rate)
    (integrate-opponent-economy/rates erace frame eff-base-ready-frames eff-geysers eff-workers-killed
                                      cur-kill-events seen-workers-pre main-gas-free-early? zerg-morph-events
                                      #:econ-cache-box econ-cache-box
                                      #:confirmed-bases confirmed-bases))

  ;; Step G: Conservation of Resources (`M_cum = Econ + Tech/Prod + AliveArmy + Dead + Bank + UnseenThreat`)
  (define f-sec (/ (exact->inexact frame) 22.4))
  (define th-cost (case erace [(Zerg) 300] [else 400]))
  (define geyser-cost (case erace [(Zerg) 25] [else 75]))
  (define eff-bases
    (if (or unscouted-expansion-ambiguity?
            (and hyper-macro-scouted? (> eff-happy-bases confirmed-bases)))
        (max confirmed-bases (length eff-base-ready-frames))
        confirmed-bases))
  (define extra-bases-built (max 0 (- eff-bases 1)))

  ;; Tech / production / static-defense structures + upgrades sunk cost
  ;; Include incremental TownHall upgrade costs (`lair +150M/100G`, `hive +350M/250G`,
  ;; `planetary-fortress +150M/150G`; `orbital-command` is accounted in `race-macro-min` below).
  (define-values (sunk-tech-bldg-min sunk-tech-bldg-gas static-ground-cnt pf-cnt static-aa-cnt)
    (for/fold ([tm 0] [tg 0] [sg-cnt 0] [pfc 0] [aa-cnt 0])
              ([rec (in-hash-values known-bldgs)])
      (define ct (tracked-enemy-bldg-canon-type rec))
      (define sg-inc (if (memq ct '(bunker shield-battery photon-cannon spine-crawler)) 1 0))
      (define pf-inc (if (eq? ct 'planetary-fortress) 1 0))
      (define aa-inc (if (memq ct '(missile-turret spore-crawler)) 1 0))
      (cond
        [(eq? ct 'lair)
         (values (+ tm 150) (+ tg 100) (+ sg-cnt sg-inc) (+ pfc pf-inc) (+ aa-cnt aa-inc))] ; physics: +150M/+100G Lair morph above Hatchery
        [(eq? ct 'hive)
         (values (+ tm 350) (+ tg 250) (+ sg-cnt sg-inc) (+ pfc pf-inc) (+ aa-cnt aa-inc))] ; physics: +350M/+250G Lair+Hive morph above Hatchery
        [(eq? ct 'planetary-fortress)
         (values (+ tm 150) (+ tg 150) (+ sg-cnt sg-inc) (+ pfc pf-inc) (+ aa-cnt aa-inc))] ; physics: +150M/+150G PF morph above Command Center
        [(or (hash-has-key? TOWNHALL-SYM-SET ct)
             (hash-has-key? GEYSER-BLDG-SYM-SET ct))
         (values tm tg (+ sg-cnt sg-inc) (+ pfc pf-inc) (+ aa-cnt aa-inc))]
        [else
         (values (+ tm (tracked-enemy-bldg-min-cost rec))
                 (+ tg (tracked-enemy-bldg-gas-cost rec))
                 (+ sg-cnt sg-inc)
                 (+ pfc pf-inc)
                 (+ aa-cnt aa-inc))])))
  (define-values (untagged-sg-cnt untagged-pf-cnt untagged-aa-cnt)
    (for/fold ([sg 0] [pfc 0] [aa 0])
              ([b (in-list enemy-bldgs)] #:when (hash? b))
      (define tag (hash-ref b 'id 0))
      (if (or (not (exact-integer? tag)) (<= tag 0))
          (let ([ct (sc2-canonical-structure-sym (unit-type-sym b))])
            (values (+ sg (if (memq ct '(bunker shield-battery photon-cannon spine-crawler)) 1 0))
                    (+ pfc (if (eq? ct 'planetary-fortress) 1 0))
                    (+ aa (if (memq ct '(missile-turret spore-crawler)) 1 0))))
          (values sg pfc aa))))
  ;; Also catch weaponized static-defense structures (e.g. planetary-fortress) if passed in `enemy-units`
  ;; without duplicating any tag already tracked in `known-bldgs`!
  (define-values (unit-list-sg-cnt unit-list-pf-cnt unit-list-aa-cnt)
    (for/fold ([sg 0] [pfc 0] [aa 0])
              ([(utag rec) (in-hash known-units)]
               #:unless (hash-has-key? known-bldgs utag))
      (define ct (sc2-canonical-structure-sym (tracked-enemy-unit-type rec)))
      (values (+ sg (if (memq ct '(bunker shield-battery photon-cannon spine-crawler)) 1 0))
              (+ pfc (if (eq? ct 'planetary-fortress) 1 0))
              (+ aa (if (memq ct '(missile-turret spore-crawler)) 1 0)))))
  (define total-static-ground-cnt (+ static-ground-cnt untagged-sg-cnt unit-list-sg-cnt))
  (define total-pf-cnt (+ pf-cnt untagged-pf-cnt unit-list-pf-cnt))
  (define total-static-aa-cnt (+ static-aa-cnt untagged-aa-cnt unit-list-aa-cnt))
  (define siege-turtle-cnt
    (+ total-static-ground-cnt total-pf-cnt (quotient total-static-aa-cnt 2)))

  ;; Add implied tech structures not yet seen directly in `known-bldgs`
  (define seen-canon-bldgs
    (for/seteq ([rec (in-hash-values known-bldgs)])
      (tracked-enemy-bldg-canon-type rec)))
  (define-values (imp-min imp-gas)
    (for/fold ([im 0] [ig 0])
              ([isym (in-set implied-set)])
      (cond
        [(or (set-member? seen-canon-bldgs isym)
             (set-member? destroyed-tech isym)
             (hash-has-key? GEYSER-BLDG-SYM-SET isym))
         (values im ig)]
        [(eq? isym 'lair)
         (if (set-member? seen-canon-bldgs 'hive)
             (values im ig)
             (values (+ im 150) (+ ig 100)))] ; physics: +150M/+100G implied unseen Lair morph
        [(eq? isym 'hive)
         (values (+ im 200) (+ ig 150))] ; physics: +200M/+150G implied unseen Hive morph above Lair
        [(hash-has-key? TOWNHALL-SYM-SET isym)
         (values im ig)]
        [(eq? isym 'greater-spire)
         (define-values (dm dg) (sc2-entity-incremental-cost 'greater-spire))
         (values (+ im dm) (+ ig dg))] ; physics: +100M/+150G Greater Spire morph above Spire
        [else
         (define-values (cm cg) (entity-cumulative-min-gas isym))
         (values (+ im cm) (+ ig cg))])))

  (define upg-levels-sum
    (+ (opponent-world-model-max-atk-upg owm)
       (opponent-world-model-max-arm-upg owm)
       (opponent-world-model-max-shd-upg owm)))
  (define sunk-upg-min (* 125 upg-levels-sum))
  (define sunk-upg-gas (* 125 upg-levels-sum))

  (define obs-sunk-tech-min (+ sunk-tech-bldg-min imp-min sunk-upg-min))
  (define obs-sunk-tech-gas (+ sunk-tech-bldg-gas imp-gas sunk-upg-gas))

  ;; Known alive combat units + reachability cone toward our front (`nat-x, nat-y` / `base-x, base-y`)
  ;; Separate non-combat support flyers (`overlord`, `overseer`, `observer`, `dropperlord`,
  ;; `overlord-transport`, `overlord-cocoon`, `transport-overlord-cocoon`) and unloaded weaponless
  ;; transports (`medivac` with 0 cargo, `warp-prism`, `warp-prism-phasing`) from `known-army-val`
  ;; while accounting for their cost in `known-support-*` (deducting base `100M` Overlord from `sunk-supply-min`).
  (define known-unit-counts-mut (make-hasheq))
  (define-values (known-army-sup known-army-min known-army-gas known-support-min known-support-gas imm-known-sup unit-siege-cnt burrow-mine-cnt siege-zone-unit-cnt)
    (for/fold ([asup 0] [amin 0] [agas 0] [smin 0] [sgas 0] [isup 0] [usiege 0] [bm-cnt 0] [sz-cnt 0])
              ([rec (in-hash-values known-units)])
      (define ut (tracked-enemy-unit-type rec))
      (define utag (tracked-enemy-unit-tag rec))
      (define tr-cargo (if (hash-has-key? WEAPONLESS-TRANSPORT-SET ut) (hash-ref transport-cargo-ht utag 0) 0))
      (hash-update! known-unit-counts-mut ut add1 0)
      (cond
        [(hash-has-key? WORKER-SYM-SET ut)
         (values asup amin agas smin sgas isup usiege bm-cnt sz-cnt)]
        [(eq? ut 'overlord)
         ;; Base 100M Overlord is accounted in `sunk-supply-min` below
         (values asup amin agas smin sgas isup usiege bm-cnt sz-cnt)]
        [(memq ut '(transport-overlord-cocoon overseer overseer-siege-mode overseer-cocoon overlord-cocoon))
         ;; Deduct base 100M Overlord already included in `sunk-supply-min`, keep incremental morph cost!
         (values asup amin agas
                 (+ smin (max 0 (- (tracked-enemy-unit-min-cost rec) 100))) ; physics: net of 100M base Overlord
                 (+ sgas (tracked-enemy-unit-gas-cost rec))
                 isup usiege bm-cnt sz-cnt)]
        [(and (memq ut '(overlord-transport dropperlord)) (<= tr-cargo 0))
         ;; Unloaded Overlord transport: exclude from armed army, account incremental morph cost in support
         (values asup amin agas
                 (+ smin (max 0 (- (tracked-enemy-unit-min-cost rec) 100))) ; physics: net of 100M base Overlord
                 (+ sgas (tracked-enemy-unit-gas-cost rec))
                 isup usiege bm-cnt sz-cnt)]
        [(memq ut '(observer observer-siege-mode))
         (values asup amin agas
                 (+ smin (tracked-enemy-unit-min-cost rec))
                 (+ sgas (tracked-enemy-unit-gas-cost rec))
                 isup usiege bm-cnt sz-cnt)]
        [(and (memq ut '(medivac warp-prism warp-prism-phasing)) (<= tr-cargo 0))
         ;; W65-P0-1 (#5188633): Exclude unloaded weaponless Medivac/WarpPrism from armed army valuation;
         ;; credit their spent cost to `known-support-*` so resource conservation never leaks into unseen army!
         (values asup amin agas
                 (+ smin (tracked-enemy-unit-min-cost rec))
                 (+ sgas (tracked-enemy-unit-gas-cost rec))
                 isup usiege bm-cnt sz-cnt)]
        [else
         (define dt-sec (/ (exact->inexact (max 0 (- frame (tracked-enemy-unit-last-seen-frame rec)))) 22.4))
         ;; Discount stale unobserved unit contribution gently after 65s
         (define freshness (if (<= dt-sec 65.0) 1.0 (max 0.35 (- 1.0 (/ (- dt-sec 65.0) 60.0)))))
         (define eff-rec-sup (if (> tr-cargo 0) (max (tracked-enemy-unit-supply rec) tr-cargo) (tracked-enemy-unit-supply rec)))
         (define usup (exact-round (* freshness eff-rec-sup)))
         (define d-home
           (sqrt (min (dist2 (tracked-enemy-unit-x rec) (tracked-enemy-unit-y rec) base-x base-y)
                      (dist2 (tracked-enemy-unit-x rec) (tracked-enemy-unit-y rec) nat-x nat-y))))
         ;; Can this unit reach our front within the next 18s given `(dt-sec + 18s) * speed`?
         (define max-reach (* (tracked-enemy-unit-speed-tps rec) (+ dt-sec 18.0)))
         (define reach-inc (if (<= d-home max-reach) usup 0))
         ;; L86C: Count ONLY deployed/burrowed/true-turtle siege units in `siege-zone-count`
         ;; using pre-canonicalized `raw-ut` so mobile unsieged `siege-tank` / un-deployed
         ;; `liberator` / unburrowed `lurker` NEVER inflate turtle siege-zone counts!
         (define raw-ut (hash-ref raw-unit-types utag ut))
         (define bm-inc
           (if (memq raw-ut '(widow-mine widow-mine-burrowed lurker-burrowed lurker-mp-burrowed))
               1 0))
         (define sz-inc
           (if (or (= bm-inc 1)
                   (memq raw-ut '(siege-tank-sieged liberator-ag tempest
                                  swarm-host swarm-host-burrowed swarm-host-mp)))
               1 0))
         (define siege-inc
           (if (or (= sz-inc 1) (eq? ut 'brood-lord))
               1 0))
         (define cargo-min-inc (if (> tr-cargo 0) (* 50 tr-cargo) 0)) ; physics: ~50M/cargo-slot loaded combat passenger value
         (values (+ asup usup)
                 (+ amin (tracked-enemy-unit-min-cost rec) cargo-min-inc)
                 (+ agas (tracked-enemy-unit-gas-cost rec))
                 smin
                 sgas
                 (+ isup reach-inc)
                 (+ usiege siege-inc)
                 (+ bm-cnt bm-inc)
                 (+ sz-cnt sz-inc))])))
  (define-values (untagged-bm-cnt untagged-sz-cnt)
    (for/fold ([bm 0] [sz 0])
              ([u (in-list enemy-units)] #:when (hash? u))
      (define tag (hash-ref u 'id 0))
      (if (or (not (exact-integer? tag)) (<= tag 0))
          (let* ([raw-ut (unit-type-sym u)]
                 [bm-i (if (memq raw-ut '(widow-mine widow-mine-burrowed lurker-burrowed lurker-mp-burrowed)) 1 0)]
                 [sz-i (if (or (= bm-i 1)
                               (memq raw-ut '(siege-tank-sieged liberator-ag tempest
                                              swarm-host swarm-host-burrowed swarm-host-mp)))
                           1 0)])
            (values (+ bm bm-i) (+ sz sz-i)))
          (values bm sz))))
  (define total-burrow-mine-cnt (+ burrow-mine-cnt untagged-bm-cnt))
  (define total-siege-zone-cnt (+ siege-zone-unit-cnt untagged-sz-cnt))
  (define turtle-breakdown-ht
    (hasheq 'static-ground-count total-static-ground-cnt
            'pf-count total-pf-cnt
            'static-aa-count total-static-aa-cnt
            'burrow-mine-count total-burrow-mine-cnt
            'siege-zone-count total-siege-zone-cnt))
  (hash-set! ring-st 'turtle-breakdown turtle-breakdown-ht)

  ;; L86C Track A: Calibrated estimated enemy bases & gases (stored strictly in weak side-tables
  ;; so `confirmed-bases` / `confirmed-geysers` remain 100% pure for early rush detection and
  ;; the 35-field `opponent-world-summary` ABI stays untouched!).
  (define estimated-enemy-bases (max 1 (min 12 (max confirmed-bases eff-bases))))
  (define max-plausible-gases (* 2 estimated-enemy-bases))
  (define obs-total-gas-spend
    (+ known-army-gas known-support-gas obs-sunk-tech-gas
       (opponent-world-model-confirmed-destroyed-gas owm)
       (opponent-world-model-expired-sunk-gas owm)))
  (define spend-implied-gases
    (if (> obs-total-gas-spend 0)
        (exact-ceiling (/ (exact->inexact obs-total-gas-spend)
                          (* 1.85 (max 30.0 (- f-sec 85.0)))))
        0))
  (define gas-tech-min-gases
    (cond
      [(and (>= obs-total-gas-spend 250) (>= frame 3360)) 2]
      [(or (> obs-total-gas-spend 0)
           (set-member? implied-set 'extractor)
           (set-member? implied-set 'refinery)
           (set-member? implied-set 'assimilator))
       1]
      [else 0]))
  ;; L87B Track A: Conservative early gas prior from >= 100s (`2240f`) when enemy main was
  ;; NOT swept gas-free, plus calibrated mid/late `g-per-base` (`1.25 -> 1.65`) while keeping
  ;; `confirmed-geyser-cnt` 100% pure for cheese/proxy detection!
  (define main-swept-gas-free?
    (and scouted-enemy-main?
         (= confirmed-geyser-cnt 0)
         (= gas-tech-min-gases 0)
         (< frame 4032)))
  (define early-prior-g
    (if (and (>= frame 2240)
             (< frame 5376)
             (not early-worker-rush-active?)
             (not main-swept-gas-free?))
        (if (and (>= frame 3136) (not (eq? erace 'Zerg))) 2 1)
        0))
  (define econ-baseline-g
    (if (and (>= frame 5376)
             (not early-worker-rush-active?)
             (not enemy-1base-double-gas?)
             (>= estimated-enemy-bases 2))
        (let ([g-per-base (min 1.65 (+ 1.25 (* 0.0011 (max 0.0 (- f-sec 240.0)))))])
          (max 2 (exact-round (* g-per-base (exact->inexact estimated-enemy-bases)))))
        0))
  (define estimated-enemy-gases
    (if (and (< frame 1344) (= confirmed-geyser-cnt 0) (= gas-tech-min-gases 0))
        0
        (min max-plausible-gases
             (max confirmed-geyser-cnt
                  gas-tech-min-gases
                  spend-implied-gases
                  early-prior-g
                  econ-baseline-g))))
  (hash-set! ring-st 'estimated-enemy-bases estimated-enemy-bases)
  (hash-set! ring-st 'estimated-enemy-gases estimated-enemy-gases)

  ;; Unavoidable macro economic overhead:
  ;;   - Workers built (`50M` each) + extra TownHalls + geysers (observed or baseline)
  ;;   - Supply providers (`100M` per 8 supply above starting 14/15 for workers + known army + 6 headroom)
  ;;   - Race macro infrastructure: Terran Orbital morphs (`150M` each once ready) & Zerg macro Queens/morphed Drones
  (define est-geysers-sunk
    (max confirmed-geyser-cnt
         (if (< f-sec 75.0) 0 (min (* 2 eff-bases) (exact-floor (/ (- f-sec 60.0) 110.0))))))
  (define start-sup (if (eq? erace 'Zerg) 14 15))
  (define base-sup-needed (max start-sup (+ est-workers known-army-sup 6)))
  (define sunk-supply-min
    (* 100 (exact-ceiling (/ (max 0 (- base-sup-needed start-sup)) 8.0))))
  (define known-queen-cnt (hash-ref known-unit-counts-mut 'queen 0))
  (define ready-base-cnt-now
    (max 1 (count (lambda (rf) (<= (/ (exact->inexact rf) 22.4) f-sec)) eff-base-ready-frames)))
  (define race-macro-min
    (case erace
      [(Terran)
       ;; Orbital morph (`150M`) at ~135s for main and ~30s after extra bases complete (3 normal, up to 6 on >=6b hyper-macro)
       (define orb-cap (if hyper-macro-scouted? 6 3)) ; pro-data: hyper-macro Terran Orbital count ceiling
       (define orb-cnt
         (min orb-cap (count (lambda (rf)
                               (define rsec (/ (exact->inexact rf) 22.4))
                               (<= (if (<= rsec 1.0) 135.0 (+ rsec 30.0)) f-sec))
                             eff-base-ready-frames)))
       (* 150 orb-cnt)]
      [(Zerg)
       ;; Macro Queens (`150M` per base once >= 135s, net of already-observed Queens)
       ;; + consumed Drones (`50M` each) net of tech-building harvest dip already modeled in `zerg-morph-events`.
       (define exp-queens (if (< f-sec 135.0) 0 (min 4 ready-base-cnt-now)))
       (define tech-drones-prior
         (if (< f-sec 90.0) 0 (min 4 (add1 (exact-floor (/ (- f-sec 90.0) 120.0))))))
       (define morph-dip-credit
         (min tech-drones-prior (length zerg-morph-events))) ; physics: avoid double-charging tech-morph harvest dip + 50M prior
       (define consumed-drones
         (max (max 0 (- (length zerg-morph-events) morph-dip-credit))
              (+ extra-bases-built
                 est-geysers-sunk
                 (- tech-drones-prior morph-dip-credit))))
       (+ (* 150 (max 0 (- exp-queens known-queen-cnt)))
          (* 50 consumed-drones))]
      [else 0]))
  (define sunk-econ-min
    (+ (* 50 (max 0 (- est-workers-born 12)))
       (* th-cost extra-bases-built)
       (* geyser-cost est-geysers-sunk)
       sunk-supply-min
       race-macro-min))

  ;; Baseline production / tech / upgrade infrastructure floor scaled by elapsed time & bases.
  ;; Uses `max` against observed/implied tech so observed buildings are never double-counted!
  (define baseline-tech-ramp (max 0.0 (min 1.0 (/ (- f-sec 50.0) 65.0))))
  (define baseline-tech-min
    (min 2500
         (exact-round
          (* baseline-tech-ramp
             (+ 125.0
                (* 1.85 (max 0.0 (- f-sec 115.0)))
                (* 130.0 extra-bases-built))))))
  (define total-est-gas (+ cum-gas est-unobs-gas))
  (define baseline-tech-gas-conf
    (if (or (<= cum-gas 0) (< f-sec 85.0))
        0
        (min (quotient (* cum-gas 50) 100)
             (exact-round (+ (* 1.45 (max 0.0 (- f-sec 85.0)))
                             (* 105.0 extra-bases-built))))))
  (define baseline-tech-gas-tot
    (if (or (<= total-est-gas 0) (< f-sec 80.0))
        0
        (min (quotient (* total-est-gas 55) 100)
             (exact-round (+ (* 1.95 (max 0.0 (- f-sec 80.0)))
                             (* 135.0 extra-bases-built))))))
  (define sunk-tech-min (max obs-sunk-tech-min baseline-tech-min))
  (define sunk-tech-gas (max obs-sunk-tech-gas baseline-tech-gas-conf))
  (define tot-sunk-tech-gas (max obs-sunk-tech-gas baseline-tech-gas-tot))

  (define known-army-val (+ known-army-min (exact-round (* 1.5 known-army-gas)))) ; physics: 1.0*M + 1.5*G tactical value
  (define tot-destroyed-min (+ (opponent-world-model-confirmed-destroyed-min owm)
                               (opponent-world-model-expired-sunk-min owm)))
  (define tot-destroyed-gas (+ (opponent-world-model-confirmed-destroyed-gas owm)
                               (opponent-world-model-expired-sunk-gas owm)))
  (define recent-destroyed-min-int (max 0 (exact-round cur-rec-dest-min))) ; physics: rolling 75s destroyed combat minerals
  (define recent-destroyed-gas-int (max 0 (exact-round cur-rec-dest-gas))) ; physics: rolling 75s destroyed combat gas
  (define recent-destroyed-val
    (max 0 (exact-round (+ cur-rec-dest-min (* 1.5 cur-rec-dest-gas))))) ; physics: rolling 75s destroyed tactical value
  (define recent-destroyed-unweighted
    (max 0 (exact-round (+ cur-rec-dest-min cur-rec-dest-gas)))) ; physics: rolling 75s destroyed unweighted value

  ;; Track peak confirmed base count in `ring-st` (zero ABI change!): if the enemy previously had
  ;; more confirmed bases than now (`enemy-lost-expansion?`), WE destroyed their expansion -- they
  ;; did NOT stop expanding to launch an all-in!
  (define max-confirmed-bases
    (max (hash-ref ring-st 'max-confirmed-bases 1) confirmed-bases))
  (hash-set! ring-st 'max-confirmed-bases max-confirmed-bases)
  (define enemy-lost-expansion? (> max-confirmed-bases confirmed-bases))

  ;; Realistic natural mineral/gas bank + in-progress construction/training queue (~20s cycle).
  ;; Tighten to `0.72x` only on corroborated `stopped-expanding-strong?`: on >= 2 bases, a single
  ;; empty-3rd flyby before 6:30 without a production surge is often just a slightly delayed or
  ;; in-main 3rd TownHall, NOT an all-in; and NEVER fire after we destroy an enemy expansion!
  (define stopped-expanding-strong?
    (and stopped-expanding?
         (not enemy-lost-expansion?)
         (or early-worker-rush-active?
             prod-surge-blocks-expand?
             one-base-double-gas-blocks-expand?
             (and overdue-pad-clear-verified? (>= confirmed-bases 2) (>= f-sec 390.0))))) ; pro-data: confirmed no-3rd past 6:30
  (define bank-raw-min
    (+ 125
       (* 70 ready-base-cnt-now)
       (exact-round (* 1.50 (max 0.0 (- f-sec 240.0))))))
  (define transient-bank-min
    (min 2600
         (if stopped-expanding-strong?
             (exact-round (* 0.72 bank-raw-min))
             bank-raw-min)))
  (define transient-bank-gas
    (min 450
         (exact-round (+ 75
                         (* 25 ready-base-cnt-now)
                         (* 0.25 (max 0.0 (- f-sec 240.0)))))))

  (define raw-unaccounted-min
    (max 0 (- cum-min (+ sunk-econ-min sunk-tech-min known-army-min known-support-min tot-destroyed-min transient-bank-min))))
  ;; Physical multi-base standing-army mineral conservation envelope (`eff-bases = 1, 2, 3+`):
  ;; Bounds phantom unseen mineral attribution by empirically calibrated Pro-corpus standing-army
  ;; capacity per base minus already-seen `known-army-min`. Keeps pure unscouted 0-known fog
  ;; (`pure-unscouted-fog?`) conservative while tightening observed midgame 2-3 base games and
  ;; discounting economies that just lost an expansion (`enemy-lost-expansion?`).
  (define eff-bases-clamped (max 1 eff-bases))
  (define pure-unscouted-fog?
    (and unscouted-expansion-ambiguity?
         (= known-army-min 0)))
  (define lost-exp-scale (if enemy-lost-expansion? 0.78 1.0)) ; physics: lost TH + mining downtime reduces standing army pool
  (define standing-army-min-envelope
    (* lost-exp-scale
       (cond
         [(= eff-bases-clamped 1)
          (min 1350.0 (* 7.2 (max 0.0 (- f-sec 65.0))))] ; pro-data: 1-base standing-army mineral envelope
         [(= eff-bases-clamped 2)
          (cond
            [stopped-expanding-strong?
             (min 1800.0 (* 6.4 (max 0.0 (- f-sec 90.0))))] ; pro-data: corroborated 2-base all-in standing-army envelope
            [pure-unscouted-fog?
             (min 1750.0 (* 5.8 (max 0.0 (- f-sec 90.0))))] ; pro-data: pure unscouted 2-base fog envelope
            [else
             (min 1500.0 (* 5.0 (max 0.0 (- f-sec 90.0))))])] ; pro-data: observed 2-base macro standing-army envelope
         [else
          (define extra-b-cap (if hyper-macro-scouted? 8.0 4.0)) ; pro-data: up to 10 bases on >=6b hyper-macro, 6 normal
          (define extra-b (min extra-b-cap (exact->inexact (- eff-bases-clamped 2))))
          ;; Base 1+2 standing army (mining since ~90s) + Base 3+ marginal army (mining since ~220s)
          ;; + post-8:00 worker-saturation shift into army production on mature 3-4+ base economies.
          (define base12-env
            (if pure-unscouted-fog?
                (min 1850.0 (* 6.0 (max 0.0 (- f-sec 90.0))))
                (min 1400.0 (* 5.0 (max 0.0 (- f-sec 90.0))))))
          (define extra-rate (if pure-unscouted-fog? 6.8 2.6)) ; pro-data: pure-fog vs observed 3rd+ base army ramp
          (define extra-cap  (if pure-unscouted-fog? 1350.0 1450.0)) ; pro-data: 3rd+ base standing-army ceiling
          (define post-sat-bonus (if pure-unscouted-fog? 0.0 (* 5.5 (max 0.0 (- f-sec 480.0))))) ; pro-data: post-8:00 worker-saturation army spend
          (min (+ (if pure-unscouted-fog? 1950.0 1500.0) (* extra-cap extra-b))
               (+ base12-env (* (* extra-rate extra-b) (max 0.0 (- f-sec 220.0))) post-sat-bonus))]))) ; pro-data: 3+ base standing-army mineral envelope
  (define eff-env-destroyed-min
    (if (= eff-bases-clamped 1) ; physics: 1-base vs multi-base destroyed-army conservation
        (max tot-destroyed-min recent-destroyed-min-int)
        recent-destroyed-min-int))
  (define eff-env-destroyed-gas
    (if (= eff-bases-clamped 1) ; physics: 1-base vs multi-base destroyed-gas conservation
        (max tot-destroyed-gas recent-destroyed-gas-int)
        recent-destroyed-gas-int))
  (define unaccounted-min
    (let ([unseen-min-cap
           (max 0 (- (exact-round standing-army-min-envelope) ; physics: nonnegative unseen mineral envelope
                     known-army-min
                     eff-env-destroyed-min))])
      (min raw-unaccounted-min unseen-min-cap)))
  (define unaccounted-gas
    (max 0 (- cum-gas (+ sunk-tech-gas known-army-gas known-support-gas tot-destroyed-gas transient-bank-gas)))) ; physics: nonnegative unaccounted gas
  ;; Conserved total unaccounted gas (including baseline unobserved gas workers) used ONLY for
  ;; army-value conservation; `unaccounted-gas` above remains strictly anchored to confirmed/implied geysers!
  (define raw-unaccounted-tot-gas
    (max unaccounted-gas
         (max 0 (- total-est-gas (+ tot-sunk-tech-gas known-army-gas known-support-gas tot-destroyed-gas transient-bank-gas))))) ; physics: nonnegative total gas
  (define standing-unobs-gas-envelope
    (* lost-exp-scale
       (cond
         [(= eff-bases-clamped 1)
          (min 500.0 (* 2.6 (max 0.0 (- f-sec 85.0))))] ; pro-data: 1-base unobserved gas army envelope
         [(= eff-bases-clamped 2)
          (if (or pure-unscouted-fog? stopped-expanding-strong?)
              (min 950.0 (* 3.4 (max 0.0 (- f-sec 110.0)))) ; pro-data: 2-base fog/all-in gas army envelope
              (min 780.0 (* 2.9 (max 0.0 (- f-sec 110.0)))))] ; pro-data: observed vs fog 2-base unobserved gas army envelope
         [else
          (define extra-b-cap (if hyper-macro-scouted? 8.0 4.0)) ; pro-data: up to 10 bases on >=6b hyper-macro, 6 normal
          (define extra-b (min extra-b-cap (exact->inexact (- eff-bases-clamped 2)))) ; pro-data: extra bases above 2
          (if pure-unscouted-fog?
              (min (+ 950.0 (* 650.0 extra-b)) ; pro-data: pure-fog 3+ base unobserved gas ceiling
                   (* (+ 3.4 (* 2.2 extra-b)) (max 0.0 (- f-sec 140.0)))) ; pro-data: pure-fog 3+ base gas ramp
              (min (+ 780.0 (* 550.0 extra-b)) ; pro-data: observed 3+ base unobserved gas ceiling
                   (* (+ 2.9 (* 1.9 extra-b)) (max 0.0 (- f-sec 140.0)))))]))) ; pro-data: 3+ base gas ramp
  (define unaccounted-tot-gas
    (let ([unseen-gas-cap
           (max 0 (- (exact-round standing-unobs-gas-envelope) ; physics: nonnegative unseen gas envelope
                     known-army-gas
                     eff-env-destroyed-gas))])
      (min raw-unaccounted-tot-gas
           (max (max 0 (- unaccounted-gas recent-destroyed-gas-int)) ; physics: deduct rolling destroyed gas
                unseen-gas-cap))))

  ;; Rational-Opponent Threat Weighting (post macro-overhead deduction):
  ;;   - Corroborated `stopped-expanding-strong?`: 85% of unaccounted M/G is Army!
  ;;   - Pure unscouted fog (`unscouted-expansion-ambiguity?`): 68%.
  ;;   - Uncorroborated `stopped-expanding?` or scouted happy-path macro: 65%.
  (define unseen-threat-weight
    (cond
      [(< frame 1568) 0.35] ; pro-data: before 1:10 opening noise is tiny
      [stopped-expanding-strong? 0.85] ; pro-data: corroborated stopped-expanding army attribution
      [pure-unscouted-fog? 0.68] ; pro-data: pure unscouted 0-known fog threat attribution
      [stopped-expanding? 0.65] ; pro-data: uncorroborated single-signal expansion check
      [else 0.65])) ; pro-data: standard macro army attribution

  ;; Respect production-facility floor minus rolling 75s combat losses so freshly wiped armies do not resurrect
  (define prod-implied-army-val
    (if (>= frame 4480) ; pro-data: 3:20 active production output floor
        (max 0 (- (* 275 (max 0 (- prod-bldg-cnt 1))) recent-destroyed-val)) ; physics: net surviving facility output
        0)) ; physics: zero pre-3:20 floor

  ;; 1) Conservation-based unseen army value (`0.87` factor reflects ~12.5M/supply provider cost for unseen army,
  ;;    and unweighted `1.0x` on unobserved gas calibrated for SC2 Faster `0.87 G/w-s` collection rate)
  (define conservation-unseen-val
    (exact-round (* unseen-threat-weight
                    (+ (* 0.87 unaccounted-min) ; physics: net of supply-provider mineral overhead
                       (* 1.0 unaccounted-tot-gas))))) ; physics: 1.0x conserved gas weight

  ;; 2) Physical production-throughput & rolling standing-army window cap:
  ;;    Caps TOTAL standing army (`known + unseen`) by economy-funded & corroborated production capacity
  ;;    over the rolling window, subtracting `known-army-val` and rolling `recent-destroyed-val` (`tau = 75s`)
  ;;    across all base counts so dead units never instantly refill as phantom unseen fog army!
  (define combat-onset-sec (if stopped-expanding-strong? 55.0 68.0)) ; pro-data: earliest combat unit completion
  (define t-combat (max 0.0 (- f-sec combat-onset-sec))) ; physics: elapsed combat production window
  (define eff-prod-bases
    (if stopped-expanding?
        confirmed-bases
        (max eff-bases happy-bases)))
  ;; W60-P0-1B: Smooth post-7:00 (420s..660s) saturation ramp for >= 3-base mid/late armies
  ;; so analytic ceilings scale cleanly to real 5,000..8,000+ 3..5-base standing armies.
  (define midlate-sat-ramp
    (if (and (>= eff-prod-bases 3) (> f-sec 420.0))
        (min 1.0 (/ (- f-sec 420.0) 240.0)) ; physics: smooth 7:00..11:00 worker-saturation shift into army
        0.0))
  (define prod-window-max-sec
    (cond
      [(<= eff-prod-bases 1) 125.0] ; pro-data: 1-base standing-army saturation horizon
      [(= eff-prod-bases 2)  145.0] ; pro-data: 2-base standing-army saturation horizon
      [else
       (+ 175.0 (* midlate-sat-ramp
                   (+ 45.0 (* 15.0 (min 3.0 (exact->inexact (- eff-prod-bases 3)))))))])) ; pro-data: 3..6+ base mid/late standing-army horizon
  (define eff-prod-window-sec
    (if (<= t-combat 110.0) ; pro-data: 110s quadratic production ramp horizon
        (* 0.5 (/ (* t-combat t-combat) 110.0)) ; physics: quadratic ramp integral
        (min prod-window-max-sec (+ 55.0 (- t-combat 110.0))))) ; physics: linear steady-state window
  (define econ-funded-army-rate-cap
    (cond
      [(<= eff-prod-bases 1) ; physics: 1-base economy cap
       (if stopped-expanding-strong? 11.0 9.5)] ; pro-data: 1-base net army spend rate/sec
      [(= eff-prod-bases 2) ; physics: 2-base economy cap
       (if stopped-expanding-strong? 15.0 13.0)] ; pro-data: 2-base net army spend rate/sec
      [else
       (define rate-b-cap (if hyper-macro-scouted? 7.5 3.5)) ; pro-data: up to 10b hyper-macro army spend scaling
       (define extra-b-rate (+ 7.5 (* 3.5 midlate-sat-ramp))) ; pro-data: post-7:00 saturated per-base army rate
       (* (if stopped-expanding-strong? 1.12 1.0) ; pro-data: stopped-expanding rate multiplier
          (+ 13.0
             (* 4.5 midlate-sat-ramp) ; pro-data: base-1+2 worker-saturation army surplus
             (* extra-b-rate (min rate-b-cap (exact->inexact (- eff-prod-bases 2))))))])) ; physics: 3+ base net army spend rate/sec
  ;; When enemy main/production is scouted early (non-Zerg, < 7:00 or <= 2 bases) and no unscouted
  ;; bases are ambiguous, also bound rate by corroborated observed production infrastructure headroom.
  (define corroborated-prod-rate-cap
    (if (and scouted-enemy-main?
             (> prod-bldg-cnt 0) ; physics: observed >= 1 production structure
             (not (eq? erace 'Zerg))
             (not unscouted-expansion-ambiguity?)
             (or (< frame 9408) (<= eff-prod-bases 2))) ; pro-data: < 7:00 or <= 2b main-concentrated production
        (min econ-funded-army-rate-cap
             (+ 5.5 (* 3.2 (exact->inexact prod-bldg-cnt)))) ; physics: observed production building throughput ceiling
        econ-funded-army-rate-cap))
  (define prod-rate-per-sec
    (min corroborated-prod-rate-cap
         (max (* 4.5 (exact->inexact prod-bldg-cnt)) ; physics: per-building production throughput
              (* (if stopped-expanding-strong? 1.15 1.0) ; pro-data: all-in production focus
                 (+ 9.5
                    (* 3.0 midlate-sat-ramp) ; pro-data: post-7:00 saturated baseline army rate
                    (* (+ 5.5 (* 3.0 midlate-sat-ramp)) ; pro-data: post-7:00 saturated per-base army rate
                       (min (if hyper-macro-scouted? 7.5 3.5) ; pro-data: up to 10b hyper-macro rate cap
                            (exact->inexact (max 0 (- eff-prod-bases 1)))))))))) ; physics: per-base army rate
  (define prod-window-cap-val
    (exact-round (* prod-rate-per-sec eff-prod-window-sec)))
  (define unseen-prod-headroom-val
    (max 0 (- prod-window-cap-val known-army-val recent-destroyed-val))) ; physics: rolling capacity minus alive and recently destroyed army

  ;; 3) Physical supply-cap headroom (`200 - est-workers` max total army supply)
  (define max-army-sup (max known-army-sup (max 0 (- 200 est-workers))))
  (define sup-headroom-val (* (max 0 (- max-army-sup known-army-sup)) 95))

  ;; W58-P1-5A: Detect early (< 8:00) single-branch T1 rush (>= 6 Reapers/Lings/Zealots/Adepts
  ;; with >= 80% concentration and 0 higher-tier tech production seen) and compute smooth
  ;; post-fight unseen-army decay from confirmed enemy combat losses.
  (define t1-rush-max-branch
    (max (hash-ref known-unit-counts-mut 'reaper 0)
         (hash-ref known-unit-counts-mut 'zergling 0)
         (hash-ref known-unit-counts-mut 'zealot 0)
         (hash-ref known-unit-counts-mut 'adept 0)))
  (define known-combat-unit-cnt
    (for/sum ([(ut cnt) (in-hash known-unit-counts-mut)]
              #:when (and (> cnt 0)
                          (not (hash-has-key? WORKER-SYM-SET ut))
                          (not (hash-has-key? FREE-SUMMON-SET ut))
                          (not (hash-has-key? NONCOMBAT-UNIT-SET ut))
                          (not (hash-has-key? TOWNHALL-SYM-SET ut))
                          (not (hash-has-key? GEYSER-BLDG-SYM-SET ut))))
      cnt))
  (define any-higher-tech-seen?
    (or (for/or ([rec (in-hash-values known-bldgs)])
          (hash-has-key? HOME-TECH-BLDG-SYM-SET (tracked-enemy-bldg-canon-type rec)))
        (for/or ([isym (in-set implied-set)])
          (and (not (set-member? destroyed-tech isym))
               (hash-has-key? HOME-TECH-BLDG-SYM-SET isym)))))
  (define early-t1-single-branch-rush?
    (and (< frame OWM-EARLY-T1-RUSH-MAX-FRAME)
         (>= t1-rush-max-branch OWM-EARLY-T1-RUSH-MIN-UNITS)
         (not any-higher-tech-seen?)
         (>= (* 5 t1-rush-max-branch) (* 4 (max 1 known-combat-unit-cnt))))) ; pro-data: >= 80% single-branch T1 rush share
  (define t1-rush-unseen-cap-w
    (min 400 (exact-round (* 0.25 (exact->inexact known-army-val))))) ; pro-data: <= 1 T1 rush wave unseen weighted margin
  (define raw-unseen-army-val0
    (min conservation-unseen-val unseen-prod-headroom-val sup-headroom-val))
  (define raw-unseen-army-val
    (if early-t1-single-branch-rush?
        (min raw-unseen-army-val0 t1-rush-unseen-cap-w)
        raw-unseen-army-val0))

  ;; Continuous unseen-army decay when all known enemy TownHalls/production are destroyed
  ;; or when our army holds continuous map control for > 90s without enemy combat contact.
  (define live-enemy-combat-visible?
    (for/or ([u (in-list enemy-units)] #:when (hash? u))
      (define ut (sc2-canonical-unit-sym (unit-type-sym u)))
      (and (not (hash-has-key? WORKER-SYM-SET ut))
           (not (hash-has-key? FREE-SUMMON-SET ut))
           (not (hash-has-key? NONCOMBAT-UNIT-SET ut))
           (not (hash-has-key? TOWNHALL-SYM-SET ut))
           (not (hash-has-key? GEYSER-BLDG-SYM-SET ut)))))
  (define combat-dmg-this-step?
    (or (for/or ([ev (in-list pruned-own-loss-evs)])
          (and (pair? ev) (= (car ev) frame)))
        (for/or ([ev (in-list pruned-enemy-kill-evs)])
          (and (pair? ev) (= (car ev) frame)))))
  (define late-mined-out-or-sweep?
    (or (>= ally-combat-sup-now 24.0) ; pro-data: >= 24.0 combat supply establishes active map presence
        (and scouted-enemy-main? (= raw-confirmed-bases-alive 0)) ; physics: all known enemy bases cleared -> sweep regime
        (and (>= frame 20160) ; pro-data: >= 15:00 (20160f) late-game mined-out economy window
             (or (let ([cr (or (hash-ref obs 'collection-rate-minerals #f)
                               (hash-ref obs 'min-rate-per-min #f))])
                   (and (real? cr) (<= cr 250))) ; physics: <= 250 M/min mined-out mineral collection rate
                 (let ([mps (hash-ref obs 'mineral-patches #f)])
                   (and (list? mps) (pair? ally-bldgs)
                        (let ([th-pts
                               (for/list ([ab (in-list ally-bldgs)]
                                          #:when (and (hash? ab)
                                                      (let ([ut (unit-type-sym ab)])
                                                        (and (not (eq? ut 'creep-tumor-burrowed))
                                                             (not (eq? ut 'creep-tumor))
                                                             (not (eq? ut 'creep-tumor-queen))
                                                             (hash-has-key? TOWNHALL-SYM-SET (sc2-canonical-structure-sym ut))))))
                                 (cons (exact->inexact (hash-ref ab 'x 9999.0))
                                       (exact->inexact (hash-ref ab 'y 9999.0))))])
                          (<= (for/sum ([m (in-list mps)] #:when (hash? m))
                                (define mx (exact->inexact (hash-ref m 'x -9999.0)))
                                (define my (exact->inexact (hash-ref m 'y -9999.0)))
                                (if (for/or ([tp (in-list th-pts)])
                                      (<= (dist2 mx my (car tp) (cdr tp)) 121.0)) ; physics: 11.0t^2 TH mineral ring
                                    (max 0 (inexact->exact (round (exact->inexact (or (hash-ref m 'mineral-contents #f) (hash-ref m 'contents 0))))))
                                    0))
                              200)))) ; physics: <= 200 remaining minerals across all owned bases
                 (and (>= frame 26880) (> ally-combat-sup-now 0.0)))))) ; pro-data: >= 20:00 endgame sweep with surviving units
  (define prev-step-f (hash-ref ring-st 'prev-silence-step-frame -1))
  (define step-dt-clamped
    (if (and (>= prev-step-f 0) (> frame prev-step-f))
        (min 224 (- frame prev-step-f)) ; physics: <= 10.0s (224f) per-step clamp ignores synthetic test jumps
        0))
  (hash-set! ring-st 'prev-silence-step-frame frame)
  (define map-ctrl-silence-frames
    (cond
      [(or live-enemy-combat-visible? combat-dmg-this-step?)
       (hash-set! ring-st 'map-ctrl-silence-frames 0)
       0]
      [late-mined-out-or-sweep?
       (define nxt (+ (hash-ref ring-st 'map-ctrl-silence-frames 0) step-dt-clamped))
       (hash-set! ring-st 'map-ctrl-silence-frames nxt)
       nxt]
      [else
       (hash-ref ring-st 'map-ctrl-silence-frames 0)]))
  (define map-ctrl-silence-sec (/ (exact->inexact map-ctrl-silence-frames) 22.4)) ; physics: 22.4 Faster fps
  (define unseen-decay-mult
    (let* ([base-cleared-mult
            (if (and scouted-enemy-main? (= raw-confirmed-bases-alive 0))
                (if (= prod-bldg-cnt 0) 0.12 0.30) ; governor-param: base/production destruction unseen decay
                1.0)]
           [silence-mult
            (if (>= map-ctrl-silence-frames 2016) ; physics: >= 90.0s (2016f) zero combat sightings/damage decays stale unseen army toward 0
                (let ([raw-d (expt 0.5 (/ (- map-ctrl-silence-sec 90.0) 30.0))]) ; physics: 30s half-life smooth decay toward 0
                  (if (< raw-d 0.01) 0.0 raw-d)) ; physics: snap < 1% residual phantom army cleanly to 0.0
                1.0)])
      (* base-cleared-mult silence-mult)))

  ;; Track enemy home & combat sighting timestamps for causal neural staleness features.
  ;; Only count ACTUAL ally/scan vision of enemy main/natural (never Snapshot fog buildings!).
  (define home-visible-now?
    (or (ally-or-scan-sees-point? enemy-x enemy-y 256.0) ; physics: 16.0t^2 enemy main vision
        (ally-or-scan-sees-point? enemy-nat-x enemy-nat-y 256.0))) ; physics: 16.0t^2 enemy natural vision
  (when home-visible-now?
    (hash-set! ring-st 'last-home-seen-frame frame))
  (when live-enemy-combat-visible?
    (hash-set! ring-st 'last-combat-seen-frame frame))
  (define last-home-seen-f (hash-ref ring-st 'last-home-seen-frame -9999)) ; physics: uninitialized frame sentinel
  (define last-combat-seen-f (hash-ref ring-st 'last-combat-seen-frame -9999)) ; physics: uninitialized frame sentinel
  (define dt-home-stale-sec
    (if (>= last-home-seen-f 0)
        (/ (exact->inexact (max 0 (- frame last-home-seen-f))) 22.4) ; physics: 22.4 Faster fps
        f-sec))
  (define dt-combat-stale-sec
    (if (>= last-combat-seen-f 0)
        (/ (exact->inexact (max 0 (- frame last-combat-seen-f))) 22.4) ; physics: 22.4 Faster fps
        f-sec))
  (define last-prod-bldg-seen-f
    (for/fold ([best -9999]) ([rec (in-hash-values known-bldgs)])
      (define ct (tracked-enemy-bldg-canon-type rec))
      (if (or (hash-has-key? TOWNHALL-SYM-SET ct)
              (hash-has-key? GEYSER-BLDG-SYM-SET ct))
          best
          (max best (tracked-enemy-bldg-last-seen-frame rec)))))
  (define last-prod-intel-f (max last-home-seen-f last-prod-bldg-seen-f))
  (define dt-prod-stale-sec
    (if (>= last-prod-intel-f 0)
        (/ (exact->inexact (max 0 (- frame last-prod-intel-f))) 22.4) ; physics: 22.4 Faster fps
        f-sec))

  ;; Narrow unseen gas profile & persistent building counts (needed for causal neural features + summary)
  (define known-bldg-counts-mut (make-hasheq))
  (for ([rec (in-hash-values known-bldgs)])
    (hash-update! known-bldg-counts-mut (tracked-enemy-bldg-canon-type rec) add1 0))
  ;; Seeing a Reaper implies a Barracks even if its production line is hidden.
  (define observed-barracks (hash-ref known-bldg-counts-mut 'barracks 0))
  ;; Record the opening before adding inferred tech. Require both pairs
  ;; by the opening scout deadline and retire the tell on contrary evidence.
  (hash-set! ring-st 'early-two-rax-gas?
             (and (or (hash-ref ring-st 'early-two-rax-gas? #f)
                      (<= frame (SC2-SECONDS->FRAMES 95.0))) ; governor-param: opening scout deadline
                  (>= observed-barracks 2) ; physics: two parallel infantry queues
                  (>= (hash-ref known-bldg-counts-mut 'refinery 0) 2) ; physics: both main geysers
                  (< confirmed-bases 2) ; physics: no observed expansion
                  (zero? (hash-ref known-bldg-counts-mut 'factory 0))
                  (zero? (hash-ref known-bldg-counts-mut 'starport 0))))
  (for ([isym (in-set implied-set)]
        #:when (and (not (set-member? destroyed-tech isym))
                    (= (hash-ref known-bldg-counts-mut isym 0) 0)))
    (hash-set! known-bldg-counts-mut isym 1))

  (define exact-geyser-depleted
    (for/sum ([g (in-list dedup-geyser-vecs)])
      (define vc (vector-ref g 4))
      (if (and (exact-integer? vc) (> vc 0) (<= vc 2250)) ; physics: 2250G standard LotV geyser capacity
          (- 2250 vc) ; physics: exact vespene extracted at observation
          0))) ; physics: zero depletion when vespene_contents unseen
  (define any-geyser-vcont-obs?
    (for/or ([g (in-list dedup-geyser-vecs)])
      (> (vector-ref g 4) 0))) ; physics: positive vespene_contents observed on >= 1 geyser

  ;; W60-P0-1A: Total standing-army wipe guard (<= 200 known army remaining after >= 2400 recent
  ;; combat losses) prevents instant phantom refill immediately post-wipe without affecting skirmishes.
  (define army-wipe-confirmed?
    (and (<= known-army-val 200) ; physics: <= 200 known enemy army remaining (complete standing army wipe)
         (>= recent-destroyed-val 2400))) ; pro-data: >= 2400 weighted recent combat losses confirms major army wipe
  (define army-wipe-unseen-scale
    (if army-wipe-confirmed?
        (max 0.15 (min 1.0 (/ 450.0 (max 450.0 (exact->inexact recent-destroyed-val))))) ; physics: smooth 1.0 -> 0.15 post-wipe unseen decay
        1.0))
  (define unseen-army-val
    (exact-round (* unseen-decay-mult army-wipe-unseen-scale (exact->inexact raw-unseen-army-val))))
  (define eff-prod-implied-army-val
    (let ([raw-pi (exact-round (* unseen-decay-mult army-wipe-unseen-scale (exact->inexact prod-implied-army-val)))])
      (if early-t1-single-branch-rush?
          (min raw-pi (+ known-army-val t1-rush-unseen-cap-w))
          raw-pi)))

  ;; Analytic baseline supply/value (preserved for `confirmed-early-greed?` & synthetic enemy-only tests)
  (define analytic-unseen-army-sup
    (exact-round (/ (exact->inexact unseen-army-val) 78.0))) ; pro-data: ~78 weighted resource/supply
  (define prod-implied-sup
    (exact-round (/ (exact->inexact eff-prod-implied-army-val) 78.0))) ; pro-data: ~78 weighted resource/supply
  (define analytic-total-army-sup
    (min max-army-sup
         (max known-army-sup
              (+ known-army-sup analytic-unseen-army-sup)
              prod-implied-sup)))
  (define analytic-total-army-val
    (min (* analytic-total-army-sup 105) ; physics: 105 max weighted resource/supply analytic bound
         (max (+ known-army-val unseen-army-val)
              eff-prod-implied-army-val)))

  (define confirmed-early-greed?
    (and (not stopped-expanding?)
         (or (> (length th-bldgs) happy-bases)
             (and (>= (length th-bldgs) 3) (<= frame 6048))) ; pro-data: 3+ TownHalls by 4:30 (6048f)
         (<= analytic-total-army-sup 10))) ; pro-data: <= 10 combat supply fast-expand greed

  ;; Evaluate 32-dim causal `owm-state-net` (`lib/neural/owm-state-net.rkt`)
  (define eff-our-race-net
    (or our-race-obs
        (for/or ([au (in-list ally-units)] #:when (hash? au))
          (hash-ref RACE-DETECTION-HT (unit-type-sym au) #f))
        (for/or ([ab (in-list ally-bldgs)] #:when (hash? ab))
          (hash-ref RACE-DETECTION-HT (unit-type-sym ab) #f))
        'Terran))
  (define eff-erace-net
    (if (memq erace '(Zerg Terran Protoss)) erace 'Terran))
  (define ally-workers-in-units
    (for/sum ([au (in-list ally-units)] #:when (hash? au))
      (if (and (hash-has-key? WORKER-SYM-SET (sc2-canonical-unit-sym (unit-type-sym au)))
               (>= (exact->inexact (hash-ref au 'build-progress 1.0)) 0.99)) ; physics: completed worker
          1 0)))
  (define ally-ths-in-obs
    (+ (for/sum ([ab (in-list ally-bldgs)] #:when (hash? ab))
         (define abt (unit-type-sym ab))
         (if (and (not (eq? abt 'creep-tumor-burrowed))
                  (not (eq? abt 'creep-tumor))
                  (not (eq? abt 'creep-tumor-queen))
                  (hash-has-key? TOWNHALL-SYM-SET (sc2-canonical-structure-sym abt))
                  (>= (exact->inexact (hash-ref ab 'build-progress 1.0)) 0.99)) ; physics: completed TownHall
             1 0))
       (for/sum ([au (in-list ally-units)] #:when (hash? au))
         (if (and (hash-has-key? TOWNHALL-SYM-SET (sc2-canonical-structure-sym (unit-type-sym au)))
                  (>= (exact->inexact (hash-ref au 'build-progress 1.0)) 0.99)
                  (let ([aid (hash-ref au 'id 0)])
                    (not (for/or ([ab (in-list ally-bldgs)] #:when (hash? ab))
                           (equal? (hash-ref ab 'id -1) aid)))))
             1 0))))
  (define ally-army-val-in-units
    (for/sum ([au (in-list ally-units)] #:when (hash? au))
      (define aut (unit-type-sym au))
      (define gc (resolve-obs-canon-sym aut #f))
      (if (or (attrition-excluded-unit-hash? au aut)
              (hash-has-key? WORKER-SYM-SET gc)
              (memq gc '(overlord overlord-cocoon overlord-transport dropperlord
                         transport-overlord-cocoon overseer observer))
              (ally-sym-is-structure? (sc2-canonical-structure-sym aut)))
          0.0
          (let-values ([(m g) (entity-cumulative-min-gas gc)])
            (+ (exact->inexact m) (* 1.5 (exact->inexact g))))))) ; physics: 1.0*M + 1.5*G friendly army value
  (define explicit-our-wk
    (let ([v (or (hash-ref obs 'our-workers #f)
                 (hash-ref obs 'food-workers #f)
                 (hash-ref obs 'mineral-harvesters #f))])
      (and (real? v) (max 0.0 (exact->inexact v)))))
  (define explicit-our-b
    (let ([v (or (hash-ref obs 'our-bases #f)
                 (hash-ref obs 'active-bases #f))])
      (and (real? v) (max 0.0 (exact->inexact v)))))
  (define explicit-our-army-w
    (let ([v (or (hash-ref obs 'our-army-val-weighted #f)
                 (hash-ref obs 'our-army-value #f))])
      (and (real? v) (max 0.0 (exact->inexact v)))))
  (define has-friendly-macro-obs?
    (not (not (or (> ally-workers-in-units 0)
                  (pair? ally-bldgs)
                  explicit-our-wk
                  explicit-our-b
                  explicit-our-army-w))))
  (define net-our-workers
    (if has-friendly-macro-obs?
        (max (exact->inexact ally-workers-in-units) (or explicit-our-wk 0.0))
        (min 66.0 (+ 12.0 (* 0.12 f-sec))))) ; pro-data: fallback friendly worker curve on enemy-only obs
  (define net-our-bases
    (if has-friendly-macro-obs?
        (max 1.0 (exact->inexact ally-ths-in-obs) (or explicit-our-b 1.0))
        (exact->inexact (happy-path-expected-bases eff-our-race-net frame eff-erace-net))))
  (define net-our-army-val-w
    (max ally-army-val-in-units (or explicit-our-army-w 0.0)))
  (define-values (vis-enemy-army-w vis-enemy-army-unw)
    (for/fold ([vw 0.0] [vu 0.0]) ([(utag rec) (in-hash known-units)])
      (define ut (tracked-enemy-unit-type rec))
      (if (and (set-member? seen-unit-tags-now utag)
               (not (hash-has-key? WORKER-SYM-SET ut))
               (not (memq ut '(overlord overlord-cocoon overlord-transport dropperlord
                               transport-overlord-cocoon overseer overseer-siege-mode
                               overseer-cocoon observer observer-siege-mode))))
          (let ([m (exact->inexact (tracked-enemy-unit-min-cost rec))]
                [g (exact->inexact (tracked-enemy-unit-gas-cost rec))])
            (values (+ vw m (* 1.5 g)) (+ vu m g))) ; physics: 1.0*M + 1.5*G weighted & M+G unweighted
          (values vw vu))))
  (define seen-primary-prod-net
    (for/sum ([ps (in-list '(barracks gateway warp-gate spawning-pool))])
      (hash-ref known-bldg-counts-mut ps 0)))
  (define seen-tech-prod-net
    (for/sum ([ts (in-list '(factory starport robotics-facility stargate
                             roach-warren baneling-nest hydralisk-den lurker-den lurker-den-mp
                             spire greater-spire ultralisk-cavern))])
      (hash-ref known-bldg-counts-mut ts 0)))
  (define seen-tech-tier-net
    (cond
      [(or (for/or ([b3 (in-list '(hive greater-spire ultralisk-cavern fusion-core
                                   robotics-bay fleet-beacon templar-archive dark-shrine))])
             (> (hash-ref known-bldg-counts-mut b3 0) 0))
           (for/or ([u3 (in-list '(ultralisk brood-lord brood-lord-cocoon viper
                                   lurker lurker-mp lurker-mp-egg battlecruiser thor
                                   colossus disruptor high-templar dark-templar archon
                                   carrier tempest mothership))])
             (> (hash-ref known-unit-counts-mut u3 0) 0)))
       1.0] ; physics: Tier-3 tech observed
      [(or (for/or ([b2 (in-list '(lair hydralisk-den lurker-den lurker-den-mp spire
                                   infestation-pit nydus-network factory starport armory
                                   ghost-academy twilight-council robotics-facility stargate))])
             (> (hash-ref known-bldg-counts-mut b2 0) 0))
           (for/or ([u2 (in-list '(hydralisk mutalisk corruptor infestor swarm-host
                                   overseer overlord-cocoon siege-tank siege-tank-sieged
                                   cyclone widow-mine hellion hellbat medivac viking-fighter
                                   liberator banshee raven ghost immortal warp-prism observer
                                   phoenix oracle void-ray))])
             (> (hash-ref known-unit-counts-mut u2 0) 0)))
       0.5] ; physics: Tier-2 tech observed
      [else 0.0])) ; physics: Tier-1 baseline
  (define seen-upgrades-net
    (max (exact->inexact upg-levels-sum)
         (exact->inexact observed-upgrade-count)))
  (define recent-empty-pads-net
    (for/sum ([pd (in-list (opponent-world-model-pads owm))])
      (if (and (eq? (pad-belief-entry-state pd) 'confirmed-empty)
               (>= (pad-belief-entry-last-cleared-frame pd) 0)
               (<= (- frame (pad-belief-entry-last-cleared-frame pd)) 1680)) ; physics: 75.0s cleared-pad freshness
          1.0 0.0)))
  (define decayed-seen-wk-net
    (for/sum ([rec (in-hash-values known-units)]
              #:when (hash-has-key? WORKER-SYM-SET (tracked-enemy-unit-type rec)))
      (define age-s (/ (exact->inexact (max 0 (- frame (tracked-enemy-unit-last-seen-frame rec)))) 22.4)) ; physics: 22.4 fps
      (expt 0.5 (/ age-s 90.0)))) ; pro-data: 90.0s half-life on seen worker sightings
  (define mc-net (lookup-pro-matchup-curve eff-erace-net eff-our-race-net))
  (define nat-med-net (pro-matchup-curve-nat-sec mc-net))
  (define third-med-net (pro-matchup-curve-third-sec mc-net))
  (define nat-delay-net
    (cond
      [(pair? dedup-exp-th-start-frames)
       (max 0.0 (- (/ (exact->inexact (car dedup-exp-th-start-frames)) 22.4) nat-med-net))] ; physics: observed nat start delay
      [(and nat-pad (eq? (pad-belief-entry-state nat-pad) 'confirmed-empty)
            (>= (pad-belief-entry-last-cleared-frame nat-pad) 0))
       (max 0.0 (- (/ (exact->inexact (pad-belief-entry-last-cleared-frame nat-pad)) 22.4) nat-med-net))]
      [(< confirmed-bases 2)
       (* 0.5 (max 0.0 (- f-sec (+ nat-med-net 20.0))))] ; pro-data: unscouted late-natural softer residual
      [else 0.0]))
  (define third-delay-net
    (cond
      [(and (pair? dedup-exp-th-start-frames) (pair? (cdr dedup-exp-th-start-frames)))
       (max 0.0 (- (/ (exact->inexact (cadr dedup-exp-th-start-frames)) 22.4) third-med-net))] ; physics: observed 3rd start delay
      [(and third-pad (eq? (pad-belief-entry-state third-pad) 'confirmed-empty)
            (>= (pad-belief-entry-last-cleared-frame third-pad) 0))
       (max 0.0 (- (/ (exact->inexact (pad-belief-entry-last-cleared-frame third-pad)) 22.4) third-med-net))]
      [(< confirmed-bases 3)
       (* 0.5 (max 0.0 (- f-sec (+ third-med-net 35.0))))] ; pro-data: unscouted late-3rd softer residual
      [else 0.0]))
  (define reaper-rush-floor
    (compute-reaper-rush-posterior-floor
     known-unit-counts-mut
     frame
     (hash-ref ring-st 'recent-comp-weights #f)))
  (define early-aggro-net
    (max (if early-worker-rush-active? 0.91 0.0) ; governor-param: worker rush aggro score
         (if proxy-bldg-remembered? 0.85 0.0)    ; pro-data: scouted proxy building aggro score
         (if enemy-1base-double-gas? 0.75 0.0)   ; pro-data: 1-base 2-gas aggro score
         (if early-pool-latched? 0.72 0.0)       ; pro-data: early pool aggro score
         reaper-rush-floor))                     ; pro-data: multi-Reaper rush aggro score
  (define own-tot-lost-net
    (+ (* 50 cur-own-wk-lost) cur-own-army-lost cur-own-struct-lost)) ; physics: 50M per friendly worker + army + structures
  (define enemy-tot-killed-net
    (+ (* 50 eff-workers-killed) cur-enemy-army-killed cur-enemy-struct-dest)) ; physics: 50M per enemy worker + army + structures
  (define eff-unscouted-pads-net
    (if (or ghost-nat-1base-latched? uncompleted-outer-th-blocks-b3?)
        0
        (if (pair? cur-ring-pads)
            stale-ring-pads-now
            (max 0 (- 6 confirmed-bases (exact-round recent-empty-pads-net)))))) ; physics: standard 6-pad opponent half fallback
  (define-values (raw-owm-net-pred net-frame)
    (owm-eval-state-net-step
     eff-our-race-net
     eff-erace-net
     f-sec
     frame
     net-our-workers
     net-our-bases
     net-our-army-val-w
     own-tot-lost-net
     enemy-tot-killed-net
     eff-workers-killed
     (length zerg-morph-events)
     raw-confirmed-bases-alive
     recent-empty-pads-net
     eff-unscouted-pads-net
     confirmed-geyser-cnt
     (max cum-gas exact-geyser-depleted)
     decayed-seen-wk-net
     seen-primary-prod-net
     seen-tech-prod-net
     seen-tech-tier-net
     seen-upgrades-net
     vis-enemy-army-w
     vis-enemy-army-unw
     (exact->inexact known-army-val)
     dt-home-stale-sec
     dt-combat-stale-sec
     nat-delay-net
     third-delay-net
     early-aggro-net
     scouted-enemy-main?))
  ;; W55-P1-5: Fuse direct negative-scout pad clearance (empty Natural >= 4:30, empty 3rd >= 7:00,
  ;; refreshed within 90s) smoothly into post-neural owm-bases/owm-workers while keeping army_MAE intact!
  (define neg-scout-anchor-age-f
    (cond
      [nat-neg-scout-empty?
       (max 0 (- frame (pad-belief-entry-last-cleared-frame nat-pad)))]
      [third-neg-scout-empty?
       (max 0 (- frame (pad-belief-entry-last-cleared-frame third-pad)))]
      [else OWM-NEG-SCOUT-FRESH-FRAMES]))
  (define neg-scout-anchor-wt
    (if neg-scout-base-cap
        (max 0.65 (min 1.0 (- 1.0 (* 0.35 (/ (max 0.0 (- (exact->inexact neg-scout-anchor-age-f) 1120.0)) 896.0))))) ; governor-param: smooth 50s..90s negative-scout anchor weight
        0.0))
  (define neg-scout-net-cap-b
    (cond
      [ghost-nat-1base-latched? 1.0] ; physics: decayed ghost natural caps at 1 base
      [neg-scout-base-cap (exact->inexact neg-scout-base-cap)] ; physics: direct empty-pad clearance past 4:30/7:00
      [(or uncompleted-outer-th-blocks-b3?
           (and (= confirmed-bases 1) stopped-expanding? (>= prod-bldg-cnt 4))) ; pro-data: >= 4 1-base flood facilities
       (exact->inexact (min 2 confirmed-bases))]
      [else #f]))
  (define owm-net-pred
    (if (and (owm-state-prediction? raw-owm-net-pred)
             neg-scout-net-cap-b)
        (let* ([raw-w (owm-state-prediction-workers raw-owm-net-pred)]
               [raw-b (owm-state-prediction-bases raw-owm-net-pred)]
               [raw-g (owm-state-prediction-gases raw-owm-net-pred)]
               [max-b neg-scout-net-cap-b]
               [phys-w-cap
                (if neg-scout-base-cap
                    (exact->inexact
                     (max seen-workers-pre
                          (+ (* 16 neg-scout-base-cap) ; physics: 16 optimal mineral harvesters per confirmed base
                             (* 3 (min (* 2 neg-scout-base-cap) estimated-enemy-gases))))) ; physics: 3 harvesters per active geyser
                    (* 26.0 max-b))] ; physics: <= 26 workers per confirmed base on flood/uncompleted cap
               [eff-w-cap (if (and neg-scout-base-cap (not ghost-nat-1base-latched?))
                              (+ (* neg-scout-anchor-wt phys-w-cap)
                                 (* (- 1.0 neg-scout-anchor-wt) raw-w))
                              phys-w-cap)]
               [eff-b-cap (if (and neg-scout-base-cap (not ghost-nat-1base-latched?))
                              (+ (* neg-scout-anchor-wt max-b)
                                 (* (- 1.0 neg-scout-anchor-wt) raw-b))
                              max-b)]
               [eff-g-cap (if (and neg-scout-base-cap (not ghost-nat-1base-latched?))
                              (+ (* neg-scout-anchor-wt (* 2.0 max-b))
                                 (* (- 1.0 neg-scout-anchor-wt) raw-g))
                              (* 2.0 max-b))])
          (owm-state-prediction
           (min raw-w eff-w-cap)
           (min raw-b eff-b-cap)
           (min raw-g eff-g-cap)
           (owm-state-prediction-army-val-p50 raw-owm-net-pred)
           (owm-state-prediction-army-val-p80 raw-owm-net-pred)
           (owm-state-prediction-army-val-unweighted-p50 raw-owm-net-pred)
           (owm-state-prediction-upgrades raw-owm-net-pred)
           (owm-state-prediction-clade-shares raw-owm-net-pred)))
        raw-owm-net-pred))

  ;; Smooth activation across `frame = 1568..2688` (`70s..120s`) when full friendly macro
  ;; observation is active, respecting `unseen-decay-mult`, `confirmed-early-greed?`, and `early-worker-rush-active?`!
  (define net-blend
    (if (and has-friendly-macro-obs?
             (not confirmed-early-greed?)
             (not early-worker-rush-active?))
        (max 0.0 (min 1.0 (/ (- f-sec 70.0) 50.0))) ; governor-param: smooth 70s..120s neural activation ramp
        0.0))
  ;; W57-P1-5A: Post-wipe phantom-economy clamp (`#5185190`), evaluated ahead of neural base/gas
  ;; blending so confirmed worker wipes strictly cap unscouted bases and geysers.
  (define recent-180s-workers-killed
    (for/sum ([ev (in-list cur-kill-events)]
              #:when (and (pair? ev)
                          (exact-integer? (car ev))
                          (exact-integer? (cdr ev))
                          (<= (- frame (car ev)) OWM-RECENT-WIPE-WK-WINDOW-FRAMES)))
      (cdr ev)))
  (define-values (scouted-zero-w-bases scouted-pos-w-bases scouted-pos-w-sum scouted-zero-max-age-f)
    (for/fold ([z-cnt 0] [p-cnt 0] [p-sum 0] [z-age 0])
              ([bpt (in-list confirmed-enemy-base-pts)])
      (define obs-rec
        (for/first ([rec (in-list updated-base-w-obs)]
                    #:when (<= (dist2 (vector-ref rec 0) (vector-ref rec 1) (car bpt) (cdr bpt)) 196.0))
          rec))
      (cond
        [(not obs-rec) (values z-cnt p-cnt p-sum z-age)]
        [(= (vector-ref obs-rec 3) 0)
         (values (add1 z-cnt) p-cnt p-sum (max z-age (max 0 (- frame (vector-ref obs-rec 2)))))]
        [else
         (values z-cnt (add1 p-cnt) (+ p-sum (vector-ref obs-rec 3)) z-age)])))
  (define heavy-180s-wk-wipe? (>= recent-180s-workers-killed OWM-HEAVY-WIPE-WK-MIN))
  (define cum-massive-wk-wipe? (and (>= eff-workers-killed OWM-CUM-WIPE-WK-MIN) (= vis-workers-now 0)))
  (define wipe-confirmed? (or heavy-180s-wk-wipe? cum-massive-wk-wipe?))

  ;; W70-P0-1: Wire `owm-state-net` calibrated `bases` (Head 1) and `gases` (Head 2) into
  ;; `final-estimated-enemy-bases` and `final-estimated-enemy-gases` while strictly respecting
  ;; physical lower bounds (`>= confirmed`), ring-pad upper bounds, and negative-scout / rush caps.
  (define analytic-est-bases-0
    (if neg-scout-base-cap
        (max confirmed-bases (min estimated-enemy-bases neg-scout-base-cap))
        estimated-enemy-bases))
  (define max-ring-bel-bases
    (max confirmed-bases (+ confirmed-bases eff-unscouted-pads-net)))
  (define allow-neural-base-blend?
    (and (> net-blend 0.0)
         (owm-state-prediction? owm-net-pred)
         (not neg-scout-base-cap)
         (not wipe-confirmed?)
         (not enemy-lost-expansion?)
         (not hyper-macro-scouted?)
         (not stopped-expanding-strong?)
         (not early-t1-single-branch-rush?)
         (not (and scouted-enemy-main? (= raw-confirmed-bases-alive 0)))))
  (define final-estimated-enemy-bases
    (if allow-neural-base-blend?
        (let* ([nb (min (exact->inexact max-ring-bel-bases)
                        (max (exact->inexact confirmed-bases)
                             (owm-state-prediction-bases owm-net-pred)))]
               [wb (* 0.65 net-blend)] ; governor-param: 0.65 causal neural base-head blend weight
               [blended-b (+ (* (- 1.0 wb) (exact->inexact analytic-est-bases-0))
                             (* wb nb))])
          (max confirmed-bases
               (min 12 max-ring-bel-bases (exact-round blended-b)))) ; physics: [confirmed, min(12, ring-pads)] base bounds
        analytic-est-bases-0))
  (define max-final-gases (* 2 final-estimated-enemy-bases)) ; physics: <= 2 geysers per base
  (define analytic-est-gases-0
    (if neg-scout-base-cap
        (max confirmed-geyser-cnt (min estimated-enemy-gases max-final-gases))
        (min max-final-gases estimated-enemy-gases)))
  (define allow-neural-gas-blend?
    (and allow-neural-base-blend?
         (not main-swept-gas-free?)
         (not enemy-1base-double-gas?)))
  (define final-estimated-enemy-gases
    (if allow-neural-gas-blend?
        (let* ([ng (min (exact->inexact max-final-gases)
                        (max (exact->inexact confirmed-geyser-cnt)
                             (owm-state-prediction-gases owm-net-pred)))]
               [wg (* 0.65 net-blend)] ; governor-param: 0.65 causal neural gas-head blend weight
               [blended-g (+ (* (- 1.0 wg) (exact->inexact analytic-est-gases-0))
                             (* wg ng))])
          (max confirmed-geyser-cnt
               (min max-final-gases (exact-round blended-g)))) ; physics: [confirmed, 2*bases] geyser bounds
        analytic-est-gases-0))
  (define neg-scout-worker-ceiling
    (and neg-scout-base-cap
         (max seen-workers-pre
              (+ (* 16 final-estimated-enemy-bases) ; physics: 16 optimal mineral harvesters per confirmed base
                 (* 3 (min (* 2 final-estimated-enemy-bases) final-estimated-enemy-gases)))))) ; physics: 3 harvesters per geyser
  (define conf-base-cnt-w (max 1 (length confirmed-enemy-base-pts)))
  (define total-bel-bases-w
    (if (and wipe-confirmed? (>= scouted-zero-w-bases 1))
        conf-base-cnt-w ; physics: confirmed-wipe sweep anchors against surviving confirmed bases, not phantom happy-bases
        (max 1 final-estimated-enemy-bases)))
  (define unscouted-worker-bases
    (max 0 (- total-bel-bases-w scouted-zero-w-bases scouted-pos-w-bases)))
  (define post-wipe-worker-ceiling
    (cond
      [(and (>= scouted-zero-w-bases 1)
            (or wipe-confirmed?
                (>= recent-180s-workers-killed 8) ; pro-data: require >= 8 recent worker kills before single empty base caps workers
                (= (+ unscouted-worker-bases scouted-pos-w-bases) 0))) ; physics: all known bases directly observed empty
       (let* ([obs-live-w
               (if wipe-confirmed?
                   (max vis-workers-now scouted-pos-w-sum)
                   (max vis-workers-now scouted-pos-w-sum (* 18 scouted-pos-w-bases)))] ; physics: active non-empty bases remain saturated when unwiped
              [empty-rebuild-trickle
               (if wipe-confirmed?
                   0
                   (let ([age-sec (/ (exact->inexact scouted-zero-max-age-f) 22.4)]) ; physics: 22.4 fps
                     (* scouted-zero-w-bases
                        (inexact->exact (floor (max 0.0 (min 2.0 (/ (- age-sec 20.0) 15.0))))))))] ; physics: gradual rebuild after 20s fog when un-wiped
              [per-unscouted-w
               (cond
                 [(= unscouted-worker-bases 0) 0]
                 [wipe-confirmed?
                  (let ([unsc-frac (/ (exact->inexact unscouted-worker-bases)
                                      (exact->inexact total-bel-bases-w))])
                    (min 8 (max 2 (exact-round (* 12.0 unsc-frac)))))] ; governor-param: decayed unscouted-base worker cap after confirmed wipe
                 [else 20])] ; physics: 16 mineral + ~4 gas workers per remaining unscouted base
              [plausible-unscouted (* unscouted-worker-bases per-unscouted-w)])
         (+ obs-live-w empty-rebuild-trickle plausible-unscouted))]
      [(and heavy-180s-wk-wipe?
            (= vis-workers-now 0)
            (<= unscouted-worker-bases 2)
            (>= frame 6720)) ; pro-data: >= 5:00 mid/late heavy worker wipe with <= 2 unscouted bases
       (let ([per-unscouted-w (max 4 (- 16 (min 12 (quotient recent-180s-workers-killed 3))))]) ; physics: decays 16 -> 4 workers/base with kill volume
         (* unscouted-worker-bases per-unscouted-w))]
      [else #f]))
  (define eff-worker-ceiling
    (cond
      [(and neg-scout-worker-ceiling post-wipe-worker-ceiling)
       (min neg-scout-worker-ceiling post-wipe-worker-ceiling)]
      [post-wipe-worker-ceiling post-wipe-worker-ceiling]
      [else neg-scout-worker-ceiling]))
  (define final-owm-net-pred
    (cond
      [(and post-wipe-worker-ceiling (owm-state-prediction? owm-net-pred))
       (owm-state-prediction
        (min (owm-state-prediction-workers owm-net-pred)
             (exact->inexact post-wipe-worker-ceiling))
        (owm-state-prediction-bases owm-net-pred)
        (owm-state-prediction-gases owm-net-pred)
        (owm-state-prediction-army-val-p50 owm-net-pred)
        (owm-state-prediction-army-val-p80 owm-net-pred)
        (owm-state-prediction-army-val-unweighted-p50 owm-net-pred)
        (owm-state-prediction-upgrades owm-net-pred)
        (owm-state-prediction-clade-shares owm-net-pred))]
      [(and hyper-macro-scouted? (not neg-scout-base-cap) (owm-state-prediction? owm-net-pred))
       (owm-state-prediction
        (max (owm-state-prediction-workers owm-net-pred) (exact->inexact est-workers))
        (max (owm-state-prediction-bases owm-net-pred) (exact->inexact final-estimated-enemy-bases))
        (max (owm-state-prediction-gases owm-net-pred) (exact->inexact final-estimated-enemy-gases))
        (owm-state-prediction-army-val-p50 owm-net-pred)
        (owm-state-prediction-army-val-p80 owm-net-pred)
        (owm-state-prediction-army-val-unweighted-p50 owm-net-pred)
        (owm-state-prediction-upgrades owm-net-pred)
        (owm-state-prediction-clade-shares owm-net-pred))]
      [else owm-net-pred]))
  ;; W70-P0-1: Continuous [0.0, 1.0] post-wipe / heavy-attrition neural trust weight.
  ;; Keeps pre-contact (< 6:30 with 0 major kills) and minor 4-base skirmishes intact while
  ;; relaxing one-sided `(max analytic neural)` clamping after substantial verified enemy
  ;; combat losses or swept-empty enemy bases (eliminating post-wipe phantom army ghosts).
  (define base-sweep-wipe-trust
    (cond
      [(or wipe-confirmed?
           army-wipe-confirmed?
           (and scouted-enemy-main? (= raw-confirmed-bases-alive 0)))
       1.0]
      [(and (>= scouted-zero-w-bases 1)
            (>= (+ (* 50 eff-workers-killed) cur-enemy-army-killed) 900)) ; physics: >= 900 verified kill value + swept empty base
       0.90] ; governor-param: swept-base neural trust
      [(and enemy-lost-expansion?
            (>= enemy-tot-killed-net 1400)) ; pro-data: destroyed expansion + >= 1400 enemy resources killed
       0.80] ; governor-param: destroyed-expansion neural trust
      [else 0.0]))
  (define recent-kill-wipe-trust
    (if (and (>= recent-destroyed-val 1750) ; pro-data: >= 1750 rolling 75s weighted combat value destroyed
             (>= (exact->inexact recent-destroyed-val)
                 (* 1.25 (max 300.0 (exact->inexact known-army-val))))) ; governor-param: >= 1.25x surviving known army
        (min 1.0 (/ (- (exact->inexact recent-destroyed-val) 1500.0) 800.0)) ; governor-param: smooth 1500..2300 ramp
        0.0))
  (define cum-attrition-wipe-trust
    (if (and (>= f-sec 390.0) ; pro-data: >= 6:30 post-opening combat window preserves < 6:30 pre-contact safety
             (>= enemy-tot-killed-net 2200) ; pro-data: >= 2200 verified cumulative enemy resources killed
             (<= dt-combat-stale-sec 45.0) ; pro-data: <= 45.0s recent combat contact confirms depleted field army
             (<= (exact->inexact known-army-val)
                 (* 0.40 (exact->inexact enemy-tot-killed-net)))) ; physics: surviving seen/retained army <= 40% of killed total
        (min 1.0
             (* (min 1.0 (/ (- (exact->inexact enemy-tot-killed-net) 1800.0) 1200.0)) ; governor-param: 1800..3000 kill ramp
                (- 1.0 (* 0.50 (/ (max 0.0 (- dt-combat-stale-sec 15.0)) 30.0))))) ; governor-param: smooth 15s..45s contact decay
        0.0))
  (define post-wipe-net-trust
    (max 0.0 (min 1.0 (max base-sweep-wipe-trust recent-kill-wipe-trust cum-attrition-wipe-trust))))
  (define eff-wipe-trust (* net-blend post-wipe-net-trust))

  ;; W60-P0-1C + W70-P0-1: Keep post-wipe decay intact, avoid downward-only neural bias under neg-scout-worker-ceiling,
  ;; reconcile midgame (>= 6:00, >= 2b) worker estimates smoothly with neural prediction, and relax one-sided
  ;; upward worker clamping when `post-wipe-net-trust > 0` without pulling crisp worker-harass drops upward.
  (define final-est-workers
    (cond
      [(and post-wipe-worker-ceiling (< post-wipe-worker-ceiling est-workers))
       (if wipe-confirmed?
           (max vis-workers-now (min est-workers eff-worker-ceiling))
           (max vis-workers-now seen-workers-pre (min est-workers eff-worker-ceiling)))]
      [neg-scout-worker-ceiling
       (let* ([capped-w (min est-workers neg-scout-worker-ceiling)]
              [blended-w
               (if (and (> net-blend 0.0) (owm-state-prediction? final-owm-net-pred))
                   (let ([nw (min (exact->inexact neg-scout-worker-ceiling)
                                  (owm-state-prediction-workers final-owm-net-pred))])
                     (exact-round (+ (* (- 1.0 (* 0.50 net-blend)) (exact->inexact capped-w)) ; governor-param: smooth post-neural worker anchor blend
                                     (* (* 0.50 net-blend) nw))))
                   capped-w)])
         (max seen-workers-pre (min neg-scout-worker-ceiling blended-w)))]
      [(and (> net-blend 0.0)
            (owm-state-prediction? final-owm-net-pred)
            (>= frame 8064) ; pro-data: >= 6:00 mid/late macro worker reconciliation
            (>= final-estimated-enemy-bases 2)
            (not hyper-macro-scouted?)
            (or (< recent-180s-workers-killed 6) (> post-wipe-net-trust 0.0))) ; pro-data: preserve crisp worker-harass drops
       (let* ([race-w-cap (case erace [(Zerg) 70.0] [(Protoss) 68.0] [else 64.0])] ; pro-data: standard macro worker ceiling by race
              [nw (min race-w-cap (owm-state-prediction-workers final-owm-net-pred))]
              [blended-w (exact-round (+ (* (- 1.0 (* 0.50 net-blend)) (exact->inexact est-workers)) ; governor-param: smooth mid/late worker reconciliation
                                         (* (* 0.50 net-blend) nw)))])
         (if (>= recent-180s-workers-killed 6) ; pro-data: >= 6 recent worker kills never pulled upward by neural prior
             (min est-workers (max vis-workers-now seen-workers-pre blended-w))
             (let ([w-floor (exact-round (+ (* (- 1.0 post-wipe-net-trust) (exact->inexact est-workers))
                                            (* post-wipe-net-trust (exact->inexact (max vis-workers-now seen-workers-pre)))))])
               (max vis-workers-now w-floor blended-w))))]
      [else est-workers]))
  (define worker-rate-scale
    (cond
      [(and (or neg-scout-base-cap post-wipe-worker-ceiling)
            (> est-workers 0)
            (< final-est-workers est-workers))
       (/ (exact->inexact final-est-workers) (exact->inexact est-workers))]
      [(and (> est-workers 0) (> final-est-workers est-workers))
       (min 1.75 (/ (exact->inexact final-est-workers) (exact->inexact est-workers)))] ; physics: scale mineral rate with reconciled mid/late workers
      [else 1.0]))
  (define final-est-min-rate
    (if (not (= worker-rate-scale 1.0))
        (exact-round (* (exact->inexact est-min-rate) worker-rate-scale)) ; physics: mineral-rate scales linearly with anchored living workers
        est-min-rate))
  (define final-est-gas-rate
    (if (and post-wipe-worker-ceiling (< worker-rate-scale 1.0))
        (exact-round (* (exact->inexact est-gas-rate) worker-rate-scale)) ; physics: gas-rate scales down with post-wipe living workers
        est-gas-rate))
  (hash-set! ring-st 'estimated-enemy-bases final-estimated-enemy-bases)
  (hash-set! ring-st 'estimated-enemy-gases final-estimated-enemy-gases)
  ;; W60-P0-1A: Single 45s rebuild-adjusted combat-loss deduction on the neural residual;
  ;; restrict production-window headroom clamping strictly to early T1 single-branch rushes
  ;; (< 8:00) or confirmed total wipes so mid/late 3..6-base armies are never crushed.
  (define fresh-wipe-deduct-val
    (max 0.0 (- (exact->inexact recent-destroyed-val) 150.0))) ; governor-param: > 150 single combat-loss deduction (45s decay)
  (define clamp-net-by-prod-window?
    (or (< frame 9408) ; pro-data: < 7:00 (9408f) prod-window headroom prevents early-mid neural over-inference; unclamped >= 7:00 mid/late 2..6b
        (< final-estimated-enemy-bases 2) ; physics: 0..1-base or wiped opponent cannot exceed production-window headroom
        early-t1-single-branch-rush?
        wipe-confirmed?
        army-wipe-confirmed?))
  (define net-unseen-headroom-w
    (let* ([base-hr
            (if clamp-net-by-prod-window?
                (max (exact->inexact unseen-army-val)
                     (exact->inexact (min unseen-prod-headroom-val sup-headroom-val)))
                (exact->inexact sup-headroom-val))]
           [rush-hr (if early-t1-single-branch-rush?
                        (min base-hr (exact->inexact t1-rush-unseen-cap-w))
                        base-hr)])
      (* unseen-decay-mult lost-exp-scale army-wipe-unseen-scale rush-hr)))
  (define net-unseen-w
    (min net-unseen-headroom-w
         (max 0.0 (* unseen-decay-mult
                     lost-exp-scale
                     (- (owm-state-prediction-army-val-p50 final-owm-net-pred)
                        (exact->inexact known-army-val)
                        fresh-wipe-deduct-val)))))
  (define net-p50-target-val
    (+ (exact->inexact known-army-val) net-unseen-w))
  (define net-vs-analytic-target-val
    (+ (* (- 1.0 post-wipe-net-trust)
          (max (exact->inexact analytic-total-army-val) net-p50-target-val))
       (* post-wipe-net-trust net-p50-target-val)))
  (define blended-net-army-val
    (exact-round (+ (* (- 1.0 net-blend) (exact->inexact analytic-total-army-val))
                    (* net-blend net-vs-analytic-target-val))))
  (define known-queen-cnt-ehp
    (if (eq? erace 'Zerg) (hash-ref known-unit-counts-mut 'queen 0) 0))
  (define ally-has-queen-burst-counter?
    (and (>= known-queen-cnt-ehp 8) ; pro-data: only scan burst counters when >= 8 enemy Queens active
         (list? ally-units)
         (for/or ([au (in-list ally-units)])
           (and (hash? au)
                (memq (unit-type-sym au) '(ghost high-templar archon viper disruptor))))))
  (define queen-transfuse-ehp-bonus
    (if (and (>= known-queen-cnt-ehp 8) (not ally-has-queen-burst-counter?)) ; pro-data: >= 8 Queens form active Transfuse sustain network
        (exact-round (* (- (owm-queen-transfuse-ehp-factor known-queen-cnt-ehp) 1.0)
                        (exact->inexact (* known-queen-cnt-ehp (sc2-min-cost 'queen)))))
        0))
  (define post-wipe-analytic-val-floor
    (exact-round (+ (* (- 1.0 eff-wipe-trust) (exact->inexact analytic-total-army-val))
                    (* eff-wipe-trust (exact->inexact known-army-val)))))
  (define believed-total-army-val
    (min (* max-army-sup 110) ; physics: 110 max weighted value per supply cap
         (+ queen-transfuse-ehp-bonus
            (max known-army-val post-wipe-analytic-val-floor blended-net-army-val))))
  (define post-wipe-analytic-sup-floor
    (exact-round (+ (* (- 1.0 eff-wipe-trust) (exact->inexact analytic-total-army-sup))
                    (* eff-wipe-trust (exact->inexact known-army-sup)))))
  (define believed-total-army-sup
    (min max-army-sup
         (max known-army-sup
              post-wipe-analytic-sup-floor
              (exact-round (/ (exact->inexact believed-total-army-val) 78.0))))) ; pro-data: ~78 weighted value/supply
  (define unseen-army-sup
    (max 0 (- believed-total-army-sup known-army-sup)))

  ;; Imminent reachable supply (`within 18s` of our bases):
  ;; Known reachable tags + fraction of unseen army when opponent stopped expanding or mid-map is unscouted!
  ;; Also credit captured Xel'Naga Watchtowers (`tid=149`, 22.0t vision radius when an ally ground unit holds <= 2.75t).
  (define mid-x (* 0.5 (+ nat-x enemy-nat-x)))
  (define mid-y (* 0.5 (+ nat-y enemy-nat-y)))
  (define mid-map-clear?
    (or (fast-ally-sees? mid-x mid-y 225.0)
        (let ([nus (hash-ref obs 'neutral-units (hash-ref obs 'watchtowers '()))])
          (and (list? nus)
               (for/or ([nu (in-list nus)])
                 (and (hash? nu)
                      (or (memq (unit-type-sym nu) '(xelnaga-tower xel-naga-tower watchtower))
                          (equal? (hash-ref nu 'unit-type-id #f) 149))
                      (let ([tx (hash-ref nu 'x -999.0)]
                            [ty (hash-ref nu 'y -999.0)])
                        (and (<= (dist2 tx ty mid-x mid-y) 484.0) ; physics: 22.0t Watchtower vision radius^2
                             (for/or ([au (in-list ally-units)])
                               (and (hash? au)
                                    (not (ally-unit-flying-for-sight? au))
                                    (<= (dist2 (hash-ref au 'x -999.0) (hash-ref au 'y -999.0) tx ty) 7.5625))))))))))) ; physics: 2.75t Watchtower capture pad^2
  (define imm-unseen-sup
    (cond
      [(< frame 2240) 0]
      [stopped-expanding?
       (exact-round (* (if mid-map-clear? 0.35 0.65) unseen-army-sup))]
      [(not mid-map-clear?)
       (exact-round (* 0.30 unseen-army-sup))]
      [else 0]))
  (define imminent-reachable-sup
    (max (min believed-total-army-sup (+ imm-known-sup imm-unseen-sup))
         (if early-worker-rush-active? enemy-workers-near-us 0)))

  (define observed-stealth-prereq-bldg?
    (not (not (for/or ([bt (in-hash-keys known-bldg-counts-mut)])
                (memq bt '(twilight-council starport starport-techlab ghost-academy
                           dark-shrine lurker-den lurker-den-mp))))))

  ;; Tighten `hidden-gas-tech-risk?`: normal 2-gas openings without confirmed stopped-expanding
  ;; or stealth-prereq tech evidence must NOT falsely force premature static detection at 3:20!
  (define hidden-gas-tech-risk?
    (and (>= frame 3360) ; >= 2:30
         (< known-army-gas 100)
         (or (and stopped-expanding?
                  (= confirmed-bases 1)
                  (>= confirmed-geyser-cnt 2)
                  (>= unaccounted-gas 350))
             (and observed-stealth-prereq-bldg?
                  (>= unaccounted-gas 375)))))

  (define pers-req-aa?
    (or (for/or ([ut (in-hash-keys known-unit-counts-mut)])
          (memq ut '(mutalisk corruptor brood-lord broodlord viper oracle phoenix void-ray voidray
                     carrier tempest mothership banshee liberator liberator-ag battlecruiser
                     viking-fighter colossus)))
        (for/or ([bt (in-hash-keys known-bldg-counts-mut)])
          (memq bt '(spire greater-spire stargate fleet-beacon starport-techlab fusion-core)))))

  (define pers-req-det?
    (or (for/or ([ut (in-hash-keys known-unit-counts-mut)])
          (memq ut '(dark-templar banshee ghost lurker lurker-mp lurker-burrowed widow-mine widow-mine-burrowed
                     roach-burrowed swarm-host-burrowed mothership oracle)))
        (for/or ([bt (in-hash-keys known-bldg-counts-mut)])
          (memq bt '(dark-shrine lurker-den lurker-den-mp ghost-academy starport-techlab)))
        ;; Only assert inferred detection at >= 4:00 (5376f) for non-Zerg when high-confidence
        ;; hidden-gas-tech-risk? holds with >= 400 unaccounted gas (1-base 2-gas rush or cloak prereq tech).
        (and hidden-gas-tech-risk?
             (>= frame 5376)
             (not (eq? erace 'Zerg))
             (>= unaccounted-gas 400))))

  ;; Locust wave (`18s` lifespan while `active-locust-cnt > 0`) vs Swarm-Host vulnerable cooldown
  ;; (`43s - 18s = 25s = 560 frames` immediately after the Locust wave expires!)
  (define last-loc-f (opponent-world-model-last-locust-wave-frame owm))
  (define dt-loc (- frame last-loc-f))
  (define locust-wave-active?
    (and (>= last-loc-f 0)
         (or (>= active-locust-cnt 2)
             (and (> active-locust-cnt 0) (>= dt-loc 0) (<= dt-loc 403)))))
  (define swarm-host-cooldown-window?
    (and (>= last-loc-f 0)
         (not locust-wave-active?)
         (= active-locust-cnt 0)
         (>= dt-loc 1)
         (<= dt-loc 515)))

  (define summary
    (opponent-world-summary
     frame
     erace
     confirmed-bases
     confirmed-geyser-cnt
     happy-bases
     final-est-workers
     eff-workers-killed
     (not (not stopped-expanding?))
     (not (not unscouted-expansion-ambiguity?))
     (not (not confirmed-early-greed?))
     urgent-scout-pad
     cum-min
     cum-gas
     sunk-econ-min
     sunk-tech-min
     sunk-tech-gas
     tot-destroyed-min
     tot-destroyed-gas
     known-army-sup
     known-army-val
     (let ([um (exact-round (* unseen-decay-mult (exact->inexact unaccounted-min)))])
       (if early-t1-single-branch-rush? (min um t1-rush-unseen-cap-w) um))
     (exact-round (* unseen-decay-mult (exact->inexact unaccounted-gas)))
     believed-total-army-sup
     believed-total-army-val
     imminent-reachable-sup
     prod-bldg-cnt
     (not (not hidden-gas-tech-risk?))
     (not (not pers-req-aa?))
     (not (not pers-req-det?))
     (not (not locust-wave-active?))
     (not (not swarm-host-cooldown-window?))
     active-summon-cnt
     (+ siege-turtle-cnt unit-siege-cnt)
     (for/hasheq ([(k v) (in-hash known-unit-counts-mut)]) (values k v))
     (for/hasheq ([(k v) (in-hash known-bldg-counts-mut)]) (values k v))))
  ;; L85B: Compute & latch confirmed early proxy / 1-base 2-gas / early-pool rush posterior floor
  ;; across fog through `~285s` (`6384f`), clearing cleanly if enemy takes a 2nd base + normal
  ;; main production (or past `~260s` [`5824f`] once we hold with safe army parity so held
  ;; cheeses immediately expand instead of stalling CC #2 / Nexus #2 past `300s`).
  (define-values (fresh-proxy-kind fresh-proxy-floor)
    (cond
      [(and proxy-bldg-remembered? (<= frame 6384))
       (values 'proxy-bldg 0.85)]
      [(and scouted-enemy-main?
            (= home-prod-cnt 0)
            (not (eq? erace 'Zerg))
            (<= confirmed-bases 1)
            (>= frame 2240)
            (<= frame 6384))
       (values 'missing-main-prod 0.82)]
      [(and enemy-1base-double-gas?
            scouted-enemy-main?
            (= home-tech-cnt 0))
       (values 'one-base-double-gas 0.80)]
      [enemy-1base-double-gas?
       (values 'one-base-double-gas 0.68)]
      [(and early-pool-latched? (<= frame 5824) (< confirmed-bases 3))
       (values 'early-pool 0.72)]
      [else
       (values 'none 0.0)]))
  (define post-hold-safe-parity?
    (and (>= frame 5824)
         (= enemy-workers-near-us 0)
         (>= ally-combat-sup-now (max 8.0 (* 1.15 (max 4.0 (exact->inexact known-army-sup)))))))
  (define normal-macro-clears-latch?
    (case prev-latched-kind
      [(early-pool) (or (>= confirmed-bases 3) early-pool-cleared-peaceful?)]
      [(proxy-bldg) (and (>= confirmed-bases 2) (>= home-prod-cnt 1) (not proxy-bldg-remembered?))]
      [(missing-main-prod) (and (>= confirmed-bases 2) (>= home-prod-cnt 1))]
      [(one-base-double-gas)
       (or (and (>= confirmed-bases 2) (>= home-prod-cnt 1))
           (and unscouted-1base-clamp-forbidden-past-4m? (> home-tech-cnt 0)))] ; pro-data: release in-base 2-gas latch past 4:00 on unscouted Nat
      [else #f]))
  (define-values (latched-kind latched-floor latched-frame)
    (cond
      [(> frame 6384)
       (values 'none 0.0 -9999)]
      [post-hold-safe-parity?
       (values 'none 0.0 -9999)]
      [(> fresh-proxy-floor 0.0)
       (if (and (not normal-macro-clears-latch?)
                (> prev-latched-floor fresh-proxy-floor)
                (or (not (eq? prev-latched-kind 'early-pool)) (<= frame 5824)))
           (values prev-latched-kind prev-latched-floor prev-latched-frame)
           (values fresh-proxy-kind fresh-proxy-floor frame))]
      [(and (> prev-latched-floor 0.0)
            (not normal-macro-clears-latch?)
            (<= frame (if (eq? prev-latched-kind 'early-pool) 5824 6384)))
       (values prev-latched-kind prev-latched-floor prev-latched-frame)]
      [else
       (values 'none 0.0 -9999)]))
  (define inferred-proxy-rush-floor
    (max (if early-worker-rush-active? 0.91 0.0)
         latched-floor
         reaper-rush-floor))

  (hash-set! owm-summary-worker-rush-table
             summary
             (vector enemy-workers-near-us
                     (not (not early-worker-rush-active?))
                     (max rush-posterior-floor reaper-rush-floor)))
  (define proxy-state-vec
    (vector home-prod-cnt
            home-tech-cnt
            (not (not scouted-enemy-main?))
            (not (not early-pool-latched?))
            (not (not enemy-1base-double-gas?))
            inferred-proxy-rush-floor
            latched-kind
            latched-floor
            latched-frame))
  (hash-set! owm-proxy-state-table owm proxy-state-vec)
  (hash-set! owm-summary-proxy-state-table summary proxy-state-vec)
  ;; L87 Track 5 + L87B Track A: Full 7-dimension calibrated belief telemetry side-table
  ;; (ZERO ABI change to 35-field `opponent-world-summary`!).
  (define seen-workers-cnt
    (for/sum ([(ut cnt) (in-hash known-unit-counts-mut)]
              #:when (hash-has-key? WORKER-SYM-SET ut))
      cnt))
  (define raw-combat-unit-counts-ht
    (for/hasheq ([(ut cnt) (in-hash known-unit-counts-mut)]
                 #:when (and (> cnt 0)
                             (not (hash-has-key? WORKER-SYM-SET ut))
                             (not (hash-has-key? FREE-SUMMON-SET ut))
                             (not (hash-has-key? TOWNHALL-SYM-SET ut))
                             (not (hash-has-key? GEYSER-BLDG-SYM-SET ut))
                             (not (memq ut '(overlord overlord-cocoon overlord-transport dropperlord
                                             transport-overlord-cocoon overseer overseer-siege-mode
                                             overseer-cocoon observer observer-siege-mode
                                             bunker photon-cannon shield-battery
                                             spine-crawler spore-crawler missile-turret
                                             creep-tumor creep-tumor-burrowed creep-tumor-queen
                                             sensor-tower nydus-worm nydus-canal
                                             supply-depot pylon)))))
      (values ut cnt)))
  ;; Update decayed recent combat composition memory (for fog retention + upgrade/prod inference)
  (define recent-comp-ht
    (let ([h (hash-ref ring-st 'recent-comp-weights #f)])
      (if (and (hash? h) (not (immutable? h)))
          h
          (let ([nh (make-hasheq)])
            (hash-set! ring-st 'recent-comp-weights nh)
            nh))))
  (for ([(ut cnt) (in-hash raw-combat-unit-counts-ht)])
    (define prev (hash-ref recent-comp-ht ut #f))
    (define prev-decayed
      (if (and (pair? prev) (real? (car prev)) (exact-integer? (cdr prev)))
          (let ([age-s (/ (exact->inexact (max 0 (- frame (cdr prev)))) 22.4)])
            (* (exact->inexact (car prev)) (expt 0.5 (/ age-s 180.0))))
          0.0))
    (hash-set! recent-comp-ht ut (cons (max (exact->inexact cnt) prev-decayed) frame)))

  ;; Econ-scaled + unit-birth-rate lower-bounded production facility counts
  (define prod-counts-ht
    (compute-owm-prod-counts known-bldgs implied-set destroyed-tech erace final-estimated-enemy-bases
                             #:frame frame
                             #:stopped-expanding? stopped-expanding?
                             #:early-worker-rush? early-worker-rush-active?
                             #:early-t1-rush? early-t1-single-branch-rush?
                             #:unit-counts raw-combat-unit-counts-ht
                             #:known-unit-counts known-unit-counts-mut
                             #:killed-unit-counts killed-unit-counts-ht
                             #:recent-comp recent-comp-ht
                             #:unverified-lone-phoenix? unverified-lone-phoenix-suspect?))

  ;; Unweighted (`1.0*M + 1.0*G`) `believed-army-val` matching SC2 ActiveForces,
  ;; deducting unseen inferred production surplus and rolling destroyed combat value.
  (define known-army-unweighted (+ known-army-min known-army-gas))
  (define-values (inferred-prod-tot-min inferred-prod-tot-gas)
    (for/fold ([pm 0] [pg 0])
              ([(psym cnt) (in-hash prod-counts-ht)]
               #:unless (memq psym '(hatchery lair hive)))
      (values (+ pm (* cnt (max 0 (sc2-min-cost psym)))) ; physics: inferred production mineral cost
              (+ pg (* cnt (max 0 (sc2-gas-cost psym))))))) ; physics: inferred production gas cost
  (define inferred-extra-prod-min (max 0 (- inferred-prod-tot-min sunk-tech-min))) ; physics: extra inferred prod minerals
  (define inferred-extra-prod-gas (max 0 (- inferred-prod-tot-gas tot-sunk-tech-gas))) ; physics: extra inferred prod gas
  (define unseen-min-unweighted (max 0 (- unaccounted-min inferred-extra-prod-min))) ; physics: net unseen minerals
  (define unseen-gas-unweighted (max 0 (- unaccounted-tot-gas inferred-extra-prod-gas))) ; physics: net unseen gas
  (define u-wt-unweighted
    (cond
      [(< frame 1568) 0.25] ; pro-data: opening noise < 1:10
      [stopped-expanding-strong? 0.65] ; pro-data: corroborated all-in unweighted attribution
      [(eq? erace 'Zerg) 0.44] ; pro-data: Zerg unweighted army attribution
      [stopped-expanding? 0.48] ; pro-data: stopped-expanding unweighted attribution
      [unscouted-expansion-ambiguity? 0.48] ; pro-data: unscouted-ambiguity unweighted attribution
      [else 0.46])) ; pro-data: standard macro unweighted attribution
  (define cons-unseen-unweighted
    (exact-round (* u-wt-unweighted
                    (+ (* 0.85 (exact->inexact unseen-min-unweighted)) ; physics: net of supply mineral overhead
                       (exact->inexact unseen-gas-unweighted)))))
  (define prod-window-cap-unweighted
    (max 0 (- (exact-round (* 0.85 (exact->inexact prod-window-cap-val))) ; physics: unweighted production window ceiling
              known-army-unweighted
              recent-destroyed-unweighted)))
  (define sup-headroom-unweighted
    (* (max 0 (- max-army-sup known-army-sup)) 80)) ; physics: 80 unweighted resources per supply headroom
  (define t1-rush-unseen-cap-unw
    (min 325 (exact-round (* 0.25 (exact->inexact known-army-unweighted))))) ; pro-data: <= 1 T1 rush wave unseen unweighted margin
  (define raw-unseen-army-unw
    (let ([u0 (min cons-unseen-unweighted prod-window-cap-unweighted sup-headroom-unweighted)])
      (if early-t1-single-branch-rush? (min u0 t1-rush-unseen-cap-unw) u0)))
  (define unseen-army-unweighted
    (exact-round (* unseen-decay-mult (exact->inexact raw-unseen-army-unw))))
  (define analytic-army-val-unweighted
    (min analytic-total-army-val
         (+ known-army-unweighted unseen-army-unweighted)))
  (define fresh-wipe-deduct-unw
    (max 0.0 (- (exact->inexact recent-destroyed-unweighted) 150.0))) ; governor-param: > 150 single unweighted combat-loss deduction (45s decay)
  (define net-unseen-headroom-unw
    (let* ([base-hr
            (if clamp-net-by-prod-window?
                (max (exact->inexact unseen-army-unweighted)
                     (exact->inexact (min prod-window-cap-unweighted sup-headroom-unweighted)))
                (exact->inexact sup-headroom-unweighted))]
           [rush-hr (if early-t1-single-branch-rush?
                        (min base-hr (exact->inexact t1-rush-unseen-cap-unw))
                        base-hr)])
      (* unseen-decay-mult lost-exp-scale rush-hr)))
  (define net-unseen-unw
    (min net-unseen-headroom-unw
         (max 0.0 (* unseen-decay-mult
                     lost-exp-scale
                     (- (owm-state-prediction-army-val-unweighted-p50 final-owm-net-pred)
                        (exact->inexact known-army-unweighted)
                        fresh-wipe-deduct-unw)))))
  (define net-unw-target
    (+ (exact->inexact known-army-unweighted) net-unseen-unw))
  (define net-vs-analytic-unw-target
    (+ (* (- 1.0 post-wipe-net-trust)
          (max (exact->inexact analytic-army-val-unweighted) net-unw-target))
       (* post-wipe-net-trust net-unw-target)))
  (define blended-net-unw
    (exact-round (+ (* (- 1.0 net-blend) (exact->inexact analytic-army-val-unweighted))
                    (* net-blend net-vs-analytic-unw-target))))
  (define post-wipe-analytic-unw-floor
    (exact-round (+ (* (- 1.0 eff-wipe-trust) (exact->inexact analytic-army-val-unweighted))
                    (* eff-wipe-trust (exact->inexact known-army-unweighted)))))
  (define believed-army-val-unweighted
    (min believed-total-army-val
         (max known-army-unweighted post-wipe-analytic-unw-floor blended-net-unw)))

  ;; Baseline Zerg Queens (lifted for mass-Queen / multi-off-pad-Hatchery openings) + fog-retained unit projection
  (define off-pad-hatcheries
    (if (eq? erace 'Zerg)
        (max 0 (- (length th-bldgs) confirmed-bases)) ; physics: non-canonical macro or forward Hatcheries
        0)) ; physics: non-Zerg has 0 Hatcheries
  (define combat-unit-counts-ht
    (compute-owm-projected-units raw-combat-unit-counts-ht
                                 recent-comp-ht
                                 erace
                                 frame
                                 final-estimated-enemy-bases
                                 believed-army-val-unweighted
                                 early-worker-rush-active?
                                 #:our-race eff-our-race-net
                                 #:observed-barracks observed-barracks
                                 #:off-pad-hatcheries off-pad-hatcheries
                                 #:unaccounted-gas unaccounted-gas))

  ;; L87B Calibration 4 + L87C Track 1 + W70-P0-1: Observed + evidence-backed canonical upgrades
  ;; fused with `owm-state-net` calibrated upgrade count (Head 6) under fog staleness while
  ;; strictly respecting zero-FP visible 0/0 unupgraded unit refutations.
  (define base-owm-upgrades-list
    (infer-owm-telemetry-upgrades
     (collect-owm-upgrade-symbols observed-upgs
                                  (opponent-world-model-max-atk-upg owm)
                                  (opponent-world-model-max-arm-upg owm)
                                  (opponent-world-model-max-shd-upg owm)
                                  erace)
     erace
     frame
     final-estimated-enemy-bases
     final-estimated-enemy-gases
     known-bldg-counts-mut
     implied-set
     raw-combat-unit-counts-ht
     recent-comp-ht
     #:known-bldgs known-bldgs
     #:confirmed-geysers confirmed-geyser-cnt
     #:unupg-seen unupg-seen-ht
     #:tech-first-seen tech-first-seen-ht))
  (define owm-upgrades-list
    (if (and (> net-blend 0.0)
             (owm-state-prediction? final-owm-net-pred)
             (not early-worker-rush-active?)
             (not early-t1-single-branch-rush?)
             (not wipe-confirmed?)
             (or (>= dt-home-stale-sec 45.0) ; pro-data: >= 45.0s enemy main/forge/ebay fog staleness
                 (>= dt-combat-stale-sec 35.0))) ; pro-data: >= 35.0s enemy combat contact staleness
        (let* ([base-cnt (exact->inexact (length base-owm-upgrades-list))]
               [net-u (max base-cnt (owm-state-prediction-upgrades final-owm-net-pred))]
               [w-u (* 0.75 net-blend)] ; governor-param: 0.75 neural upgrade-head blend weight
               [target-u (exact-round (+ (* (- 1.0 w-u) base-cnt) (* w-u net-u)))])
          (if (> target-u (length base-owm-upgrades-list))
              (augment-owm-upgrades-from-net base-owm-upgrades-list
                                             target-u
                                             erace
                                             frame
                                             final-estimated-enemy-bases
                                             final-estimated-enemy-gases
                                             combat-unit-counts-ht
                                             unupg-seen-ht)
              base-owm-upgrades-list))
        base-owm-upgrades-list))

  ;; Precompute compact O(1) causal timing and active unit ETA side-table entries
  (define obs-nat-start-frame
    (and (pair? dedup-exp-th-start-frames) (car dedup-exp-th-start-frames)))
  (define obs-third-start-frame
    (and (pair? dedup-exp-th-start-frames)
         (pair? (cdr dedup-exp-th-start-frames))
         (cadr dedup-exp-th-start-frames)))
  (define bldg-start-mut (make-hasheq))
  (define bldg-ready-mut (make-hasheq))
  (for ([rec (in-hash-values known-bldgs)])
    (define ct (tracked-enemy-bldg-canon-type rec))
    (define sf (tracked-enemy-bldg-start-frame rec))
    (define dyn-rf (tracked-enemy-bldg-ready-frame rec))
    (define prev-s (hash-ref bldg-start-mut ct #f))
    (when (or (not prev-s) (< sf prev-s))
      (hash-set! bldg-start-mut ct sf))
    (define prev-r (hash-ref bldg-ready-mut ct #f))
    (when (or (not prev-r) (< dyn-rf prev-r))
      (hash-set! bldg-ready-mut ct dyn-rf)))
  (define bldg-earliest-start-ht
    (for/hasheq ([(k v) (in-hash bldg-start-mut)]) (values k v)))
  (define bldg-earliest-ready-ht
    (for/hasheq ([(k v) (in-hash bldg-ready-mut)]) (values k v)))

  (define has-cloak-banshee-tech?
    (or (set-member? observed-upgs 'cloaking-field)
        (> (hash-ref known-bldg-counts-mut 'starport-techlab 0) 0))) ; physics: Banshee cloak prerequisite
  (define has-cloak-ghost-tech?
    (or (set-member? observed-upgs 'personal-cloaking)
        (> (hash-ref known-bldg-counts-mut 'ghost-academy 0) 0))) ; physics: Ghost cloak prerequisite
  (define active-etas-mut (make-hasheq))
  (define (record-active-eta! k eta-s)
    (define prev (hash-ref active-etas-mut k #f))
    (when (or (not prev) (< eta-s prev))
      (hash-set! active-etas-mut k eta-s)))
  (for ([rec (in-hash-values known-units)])
    (define ut (tracked-enemy-unit-type rec))
    (unless (or (hash-has-key? WORKER-SYM-SET ut)
                (hash-has-key? FREE-SUMMON-SET ut))
      (define dt-s (/ (exact->inexact (max 0 (- frame (tracked-enemy-unit-last-seen-frame rec)))) 22.4)) ; physics: 22.4 fps
      (when (<= dt-s 45.0) ; pro-data: <= 45.0s recent unit sighting window for active ETA
        (define d-home
          (sqrt (min (dist2 (tracked-enemy-unit-x rec) (tracked-enemy-unit-y rec) base-x base-y)
                     (dist2 (tracked-enemy-unit-x rec) (tracked-enemy-unit-y rec) nat-x nat-y))))
        (define spd (max 1.97 (tracked-enemy-unit-speed-tps rec))) ; physics: >= 1.97 t/s combat unit speed floor
        (define drift-s (min 12.0 dt-s)) ; governor-param: <= 12.0s bounded unseen approach drift
        (define u-eta (max 0.0 (- (/ d-home spd) drift-s))) ; physics: nonnegative travel ETA in seconds
        (when (or (memq ut '(dark-templar lurker lurker-mp lurker-burrowed lurker-mp-burrowed
                             widow-mine widow-mine-burrowed mothership))
                  (and (eq? ut 'banshee) has-cloak-banshee-tech?)
                  (and (eq? ut 'ghost) has-cloak-ghost-tech?))
          (record-active-eta! 'cloak u-eta))
        (when (memq ut '(oracle phoenix void-ray voidray banshee liberator liberator-ag
                         viking viking-fighter mutalisk corruptor viper))
          (record-active-eta! 'air-harass u-eta))
        (when (memq ut '(colossus disruptor high-templar archon siege-tank siege-tank-sieged
                         widow-mine widow-mine-burrowed baneling baneling-burrowed
                         lurker lurker-mp lurker-burrowed lurker-mp-burrowed infestor infestor-burrowed))
          (record-active-eta! 'splash u-eta))
        (when (hash-has-key? ENEMY-CAPITAL-AIR-COMBAT-SET ut)
          (record-active-eta! 'capital-air u-eta))
        (when (and (>= known-army-sup 6) (not (hash-has-key? NONCOMBAT-UNIT-SET ut))) ; pro-data: >= 6 supply squad push
          (record-active-eta! 'push u-eta)))))
  (define active-unit-etas-ht
    (for/hasheq ([(k v) (in-hash active-etas-mut)]) (values k v)))
  (define rush-dist-tiles
    (max 32.0 (sqrt (dist2 nat-x nat-y enemy-nat-x enemy-nat-y)))) ; physics: >= 32.0t natural-to-natural distance
  (define air-rush-dist-tiles
    (max 32.0 (sqrt (dist2 base-x base-y enemy-x enemy-y)))) ; physics: >= 32.0t main-to-main air distance
  (define nat-pad-cleared-f
    (if (and nat-pad (eq? (pad-belief-entry-state nat-pad) 'confirmed-empty))
        (pad-belief-entry-last-cleared-frame nat-pad)
        -9999)) ; physics: uninitialized frame sentinel
  (define third-pad-cleared-f
    (if (and third-pad (eq? (pad-belief-entry-state third-pad) 'confirmed-empty))
        (pad-belief-entry-last-cleared-frame third-pad)
        -9999)) ; physics: uninitialized frame sentinel
  (define nat-pad-unscouted?
    (and nat-pad (eq? (pad-belief-entry-state nat-pad) 'unscouted) #t))
  (define third-pad-unscouted?
    (and third-pad (eq? (pad-belief-entry-state third-pad) 'unscouted) #t))

  (hash-set! ring-st 'frame frame)
  (hash-set! ring-st 'reported-deaths dead-tags-this-step)
  (hash-set! ring-st 'enemy-race erace)
  (hash-set! ring-st 'our-race our-race-obs)
  (hash-set! ring-st 'min-rate-per-min final-est-min-rate)
  (hash-set! ring-st 'gas-rate-per-min final-est-gas-rate)
  (hash-set! ring-st 'seen-workers seen-workers-cnt)
  (hash-set! ring-st 'prod-counts prod-counts-ht)
  (hash-set! ring-st 'combat-unit-counts combat-unit-counts-ht)
  (hash-set! ring-st 'owm-upgrades owm-upgrades-list)
  (hash-set! ring-st 'believed-army-val-unweighted believed-army-val-unweighted)
  (hash-set! ring-st 'enemy-nat-pt (cons enemy-nat-x enemy-nat-y))
  (hash-set! ring-st 'known-bldg-counts (for/hasheq ([(k v) (in-hash known-bldg-counts-mut)]) (values k v)))
  (hash-set! ring-st 'exact-gas-depleted exact-geyser-depleted)
  (hash-set! ring-st 'any-geyser-vcont-obs? any-geyser-vcont-obs?)
  (hash-set! ring-st 'obs-nat-start-frame obs-nat-start-frame)
  (hash-set! ring-st 'obs-third-start-frame obs-third-start-frame)
  (hash-set! ring-st 'bldg-earliest-start bldg-earliest-start-ht)
  (hash-set! ring-st 'bldg-earliest-ready bldg-earliest-ready-ht)
  (hash-set! ring-st 'active-unit-etas active-unit-etas-ht)
  (hash-set! ring-st 'rush-dist-tiles rush-dist-tiles)
  (hash-set! ring-st 'air-rush-dist-tiles air-rush-dist-tiles)
  (hash-set! ring-st 'nat-pad-cleared-frame nat-pad-cleared-f)
  (hash-set! ring-st 'natural-verified-empty? natural-verified-empty?)
  (hash-set! ring-st 'third-pad-cleared-frame third-pad-cleared-f)
  (hash-set! ring-st 'nat-pad-unscouted? nat-pad-unscouted?)
  (hash-set! ring-st 'third-pad-unscouted? third-pad-unscouted?)
  (hash-set! ring-st 'stale-ring-pad-cnt stale-ring-pads-now)
  (hash-set! ring-st 'own-workers-lost cur-own-wk-lost)
  (hash-set! ring-st 'own-army-val-lost cur-own-army-lost)
  (hash-set! ring-st 'own-struct-val-lost cur-own-struct-lost)
  (hash-set! ring-st 'own-loss-events pruned-own-loss-evs)
  (hash-set! ring-st 'own-recent-60s-lost-val own-recent-60s-lost-val)
  (hash-set! ring-st 'enemy-workers-killed eff-workers-killed)
  (hash-set! ring-st 'enemy-army-val-killed cur-enemy-army-killed)
  (hash-set! ring-st 'enemy-struct-val-destroyed cur-enemy-struct-dest)
  (hash-set! ring-st 'enemy-kill-events pruned-enemy-kill-evs)
  (hash-set! ring-st 'enemy-recent-60s-killed-val enemy-recent-60s-killed-val)
  (hash-set! ring-st 'owm-state-pred final-owm-net-pred)
  (hash-set! ring-st 'owm-net-blend net-blend)
  (hash-set! ring-st 'owm-post-wipe-net-trust post-wipe-net-trust)
  (hash-set! ring-st 'owm-unseen-decay-mult (* unseen-decay-mult lost-exp-scale))
  (hash-set! ring-st 'dt-home-stale-sec dt-home-stale-sec)
  (hash-set! ring-st 'dt-prod-stale-sec dt-prod-stale-sec)

  (define ring-snapshot-ht
    (hasheq 'frame frame
            'hidden-contacts hidden-contacts
            'reported-deaths dead-tags-this-step
            'enemy-race erace
            'our-race our-race-obs
            'ring-pads
            (for/list ([rp (in-list cur-ring-pads)])
              (vector-immutable (vector-ref rp 0) (vector-ref rp 1)
                                (vector-ref rp 2) (vector-ref rp 3)
                                (vector-ref rp 4) (vector-ref rp 5)))
            'confirmed-enemy-base-pts confirmed-enemy-base-pts
            'turtle-breakdown turtle-breakdown-ht
            'estimated-enemy-bases final-estimated-enemy-bases
            'estimated-enemy-gases final-estimated-enemy-gases
            'min-rate-per-min final-est-min-rate
            'gas-rate-per-min final-est-gas-rate
            'seen-workers seen-workers-cnt
            'prod-counts prod-counts-ht
            'combat-unit-counts combat-unit-counts-ht
            'owm-upgrades owm-upgrades-list
            'believed-army-val-unweighted believed-army-val-unweighted
            'enemy-nat-pt (cons enemy-nat-x enemy-nat-y)
            'known-bldg-counts (for/hasheq ([(k v) (in-hash known-bldg-counts-mut)]) (values k v))
            'destroyed-struct-min (hash-ref ring-st 'destroyed-struct-min 0)
            'destroyed-struct-gas (hash-ref ring-st 'destroyed-struct-gas 0)
            'exact-gas-depleted exact-geyser-depleted
            'any-geyser-vcont-obs? any-geyser-vcont-obs?
            'obs-nat-start-frame obs-nat-start-frame
            'obs-third-start-frame obs-third-start-frame
            'bldg-earliest-start bldg-earliest-start-ht
            'bldg-earliest-ready bldg-earliest-ready-ht
            'active-unit-etas active-unit-etas-ht
            'rush-dist-tiles rush-dist-tiles
            'air-rush-dist-tiles air-rush-dist-tiles
            'nat-pad-cleared-frame nat-pad-cleared-f
            'natural-verified-empty? natural-verified-empty?
            'early-two-rax-gas? (hash-ref ring-st 'early-two-rax-gas? #f)
            'third-pad-cleared-frame third-pad-cleared-f
            'nat-pad-unscouted? nat-pad-unscouted?
            'third-pad-unscouted? third-pad-unscouted?
            'stale-ring-pad-cnt stale-ring-pads-now
            'own-workers-lost cur-own-wk-lost
            'own-army-val-lost cur-own-army-lost
            'own-struct-val-lost cur-own-struct-lost
            'own-loss-events pruned-own-loss-evs
            'own-recent-60s-lost-val own-recent-60s-lost-val
            'enemy-workers-killed eff-workers-killed
            'enemy-army-val-killed cur-enemy-army-killed
            'enemy-struct-val-destroyed cur-enemy-struct-dest
            'enemy-kill-events pruned-enemy-kill-evs
            'enemy-recent-60s-killed-val enemy-recent-60s-killed-val
            'owm-input net-frame
            'owm-state-pred final-owm-net-pred
            'owm-net-blend net-blend
            'owm-post-wipe-net-trust post-wipe-net-trust
            'owm-unseen-decay-mult (* unseen-decay-mult lost-exp-scale)
            'dt-home-stale-sec dt-home-stale-sec
            'dt-prod-stale-sec dt-prod-stale-sec
            'real-phoenix-verified? real-phoenix-verified?
            'unverified-lone-phoenix? unverified-lone-phoenix-suspect?))
  (hash-set! owm-summary-l86-ring-state-table summary ring-snapshot-ht)
  (set-opponent-world-model-last-summary! owm summary)
  summary)

;; -----------------------------------------------------------------------------
;; 5. Loop 87 Track 5 & Loop 87B Track A: Full 7-Dimension OWM Belief Telemetry
;; -----------------------------------------------------------------------------

(define (canonical-prod-facility-sym sym)
  (define cs (sc2-canonical-structure-sym sym))
  (case cs
    [(warp-gate warpgate) 'gateway]
    [(barracks factory starport gateway robotics-facility stargate hatchery lair hive) cs]
    [else #f]))

(define (zerg-th-prod-tier sym)
  (case sym
    [(hive) 3]
    [(lair) 2]
    [(hatchery) 1]
    [else 0]))

(define (recent-or-cur-unit-cnt ut raw-ht recent-ht frame)
  (define cur (if (hash? raw-ht) (hash-ref raw-ht ut 0) 0))
  (define rec (and (hash? recent-ht) (hash-ref recent-ht ut #f)))
  (define dec
    (if (and (pair? rec) (real? (car rec)) (exact-integer? (cdr rec)))
        (let ([age-s (/ (exact->inexact (max 0 (- frame (cdr rec)))) 22.4)])
          (if (<= age-s 240.0)
              (exact-round (* (exact->inexact (car rec)) (expt 0.5 (/ age-s 180.0))))
              0))
        0))
  (max cur dec))

(define (sum-recent-or-cur syms raw-ht recent-ht frame)
  (for/sum ([u (in-list syms)])
    (recent-or-cur-unit-cnt u raw-ht recent-ht frame)))

;; Merge spatially-deduped `known-bldgs` + tech-implied minimum `>= 1` + unit-birth-rate
;; conservation lower bound + econ-scaled production facility floor across all 3 races.
(define (compute-owm-prod-counts known-bldgs implied-set destroyed-tech erace est-bases
                                 #:frame [frame 0]
                                 #:stopped-expanding? [stopped-expanding? #f]
                                 #:early-worker-rush? [early-worker-rush? #f]
                                 #:early-t1-rush? [early-t1-rush? #f]
                                 #:unit-counts [unit-counts (hasheq)]
                                 #:known-unit-counts [known-unit-counts #f]
                                 #:killed-unit-counts [killed-unit-counts #f]
                                 #:recent-comp [recent-comp #f]
                                 #:unverified-lone-phoenix? [unverified-lone-phoenix? #f])
  (define non-zerg-clusters (make-hasheq)) ; psym -> list of (cons x y)
  (define zerg-th-clusters '())            ; list of (vector x y tier sym)
  (define obs-rax-reactors 0)
  (define obs-fac-reactors 0)
  (define obs-sp-reactors 0)
  (for ([rec (in-hash-values known-bldgs)])
    (define ct (tracked-enemy-bldg-canon-type rec))
    (when (eq? ct 'barracks-reactor) (set! obs-rax-reactors (add1 obs-rax-reactors)))
    (when (eq? ct 'factory-reactor) (set! obs-fac-reactors (add1 obs-fac-reactors)))
    (when (eq? ct 'starport-reactor) (set! obs-sp-reactors (add1 obs-sp-reactors)))
    (define psym (canonical-prod-facility-sym ct))
    (when psym
      (define bx (tracked-enemy-bldg-x rec))
      (define by (tracked-enemy-bldg-y rec))
      (define ztier (zerg-th-prod-tier psym))
      (if (> ztier 0) ; physics: Zerg TownHall tier > 0
          (let ([matched? #f])
            (set! zerg-th-clusters
                  (for/list ([cl (in-list zerg-th-clusters)])
                    (if (and (not matched?)
                             (<= (dist2 bx by (vector-ref cl 0) (vector-ref cl 1)) 16.0)) ; physics: 4.0t^2 same-base morph dedup
                        (begin
                          (set! matched? #t)
                          (if (> ztier (vector-ref cl 2))
                              (vector (vector-ref cl 0) (vector-ref cl 1) ztier psym)
                              cl))
                        cl)))
            (unless matched?
              (set! zerg-th-clusters (cons (vector bx by ztier psym) zerg-th-clusters))))
          (let ([pts (hash-ref non-zerg-clusters psym '())])
            (unless (for/or ([pt (in-list pts)])
                      (<= (dist2 bx by (car pt) (cdr pt)) 6.25)) ; physics: 2.5t^2 non-Zerg 3x3 structure dedup
              (hash-set! non-zerg-clusters psym (cons (cons bx by) pts)))))))
  (define prod-mut (make-hasheq))
  (for ([(psym pts) (in-hash non-zerg-clusters)])
    (when (pair? pts)
      (hash-set! prod-mut psym (length pts))))
  (for ([cl (in-list zerg-th-clusters)])
    (hash-update! prod-mut (vector-ref cl 3) add1 0))
  ;; Merge tech-implied facilities (`>= 1` unless destroyed; Hive satisfies Lair)
  (for ([isym (in-set implied-set)]
        #:unless (set-member? destroyed-tech isym))
    (define psym (canonical-prod-facility-sym isym))
    (when psym
      (cond
        [(and (eq? psym 'lair) (> (hash-ref prod-mut 'hive 0) 0)) (void)]
        [(= (hash-ref prod-mut psym 0) 0)
         (hash-set! prod-mut psym 1)]))) ; physics: >= 1 facility required by tech DAG

  ;; Cumulative unit-birth count `max(recent_peak, cur_alive + confirmed_killed)` for Little's Law facility bound
  (define (born-count syms)
    (for/sum ([u (in-list syms)])
      (define cur-c
        (max (if (hash? unit-counts) (hash-ref unit-counts u 0) 0)
             (if (hash? known-unit-counts) (hash-ref known-unit-counts u 0) 0)))
      (define killed-c (if (hash? killed-unit-counts) (hash-ref killed-unit-counts u 0) 0))
      (define rec-c (recent-or-cur-unit-cnt u unit-counts recent-comp frame))
      (max rec-c (+ cur-c killed-c))))
  (define (clade-slot-load syms build-f reactor-mult earliest-ready-f)
    (define n (born-count syms))
    (if (<= n 0) ; physics: zero observed births contribute 0 load
        0.0
        (let ([win-f (max 716.0 (exact->inexact (- frame earliest-ready-f)))]) ; physics: >= 716f (32.0s) minimum window
          (/ (* (exact->inexact n) (exact->inexact build-f))
             (* reactor-mult win-f)))))

  (define eb (max 1 est-bases))
  (case erace
    [(Zerg)
     ;; Zerg production IS Hatchery/Lair/Hive: floor total at `estimated-enemy-bases`!
     (define z-th-cnt (+ (hash-ref prod-mut 'hatchery 0)
                         (hash-ref prod-mut 'lair 0)
                         (hash-ref prod-mut 'hive 0)))
     (when (< z-th-cnt eb)
       (hash-update! prod-mut 'hatchery (lambda (c) (+ c (- eb z-th-cnt))) 0))]
    [(Terran)
     (when (and (>= frame 1456) (not early-worker-rush?)) ; physics: >= 65.0s earliest Barracks completion
       ;; General unit-birth-rate facility lower bound across all base counts (`eb >= 1`)
       (define reaper-rmult (if (> obs-rax-reactors 0) 1.65 1.0)) ; physics: naked Rax Reaper unless Reactor seen
       (define rax-birth-lb
         (min 10 ; pro-data: 10-Barracks upper sanity clamp
              (exact-ceiling
               (+ (clade-slot-load '(marine) 403 1.75 1456) ; physics: 18s Marine @ 1.75 Reactor factor from 65s
                  (clade-slot-load '(reaper) 717 reaper-rmult 1456) ; physics: 32s Reaper from 65s
                  (clade-slot-load '(marauder) 470 1.0 1850) ; physics: 21s TechLab Marauder from 82.5s
                  (clade-slot-load '(ghost) 640 1.0 3360))))) ; physics: 28.6s TechLab Ghost from 150s
       (define fac-birth-lb
         (min 6 ; pro-data: 6-Factory upper sanity clamp
              (exact-ceiling
               (+ (clade-slot-load '(hellion hellbat widow-mine widow-mine-burrowed)
                                   470 (if (> obs-fac-reactors 0) 1.85 1.65) 2419) ; physics: 21s Factory unit from 108s
                  (clade-slot-load '(cyclone siege-tank siege-tank-sieged) 717 1.0 2822) ; physics: 32s TechLab mech from 126s
                  (clade-slot-load '(thor thor-ap) 963 1.0 3808))))) ; physics: 43s Thor from 170s
       (define sp-birth-lb
         (min 6 ; pro-data: 6-Starport upper sanity clamp
              (exact-ceiling
               (+ (clade-slot-load '(viking viking-fighter viking-assault medivac)
                                   672 (if (> obs-sp-reactors 0) 1.85 1.65) 3382) ; physics: 30s Starport unit from 151s
                  (clade-slot-load '(liberator liberator-ag) 963 1.50 3382) ; physics: 43s Liberator from 151s
                  (clade-slot-load '(raven) 768 1.0 3785) ; physics: 34.3s TechLab Raven from 169s
                  (clade-slot-load '(banshee) 963 1.0 3785) ; physics: 43s TechLab Banshee from 169s
                  (clade-slot-load '(battlecruiser) 1434 1.0 4480))))) ; physics: 64s Battlecruiser from 200s
       (when (> rax-birth-lb (hash-ref prod-mut 'barracks 0))
         (hash-set! prod-mut 'barracks rax-birth-lb))
       (when (> fac-birth-lb (hash-ref prod-mut 'factory 0))
         (hash-set! prod-mut 'factory fac-birth-lb))
       (when (> sp-birth-lb (hash-ref prod-mut 'starport 0))
         (hash-set! prod-mut 'starport sp-birth-lb))
       (when (>= frame 4704) ; pro-data: >= 3:30 midgame economy-scaled production floor
         (define bio-cnt (sum-recent-or-cur '(marine marauder reaper ghost) unit-counts recent-comp frame))
         (define mech-cnt (sum-recent-or-cur '(hellion hellbat widow-mine cyclone siege-tank thor) unit-counts recent-comp frame))
         (define air-cnt (sum-recent-or-cur '(medivac viking-fighter viking liberator banshee raven battlecruiser) unit-counts recent-comp frame))
         (define cur-rax (hash-ref prod-mut 'barracks 0))
         (define cur-fac (hash-ref prod-mut 'factory 0))
         (define cur-sp (hash-ref prod-mut 'starport 0))
         (when (or (> cur-rax 0) (> bio-cnt 0) (>= frame 5376)) ; pro-data: >= 4:00 baseline Barracks
           (define rax-floor
             (cond
               [(>= frame 10752) (min 6 (max 2 (if (>= bio-cnt 10) (+ eb 1) eb)))] ; pro-data: >= 8:00 Rax per base
               [(>= frame 8064) (min 5 (max 2 (if (>= bio-cnt 8) (+ eb 1) eb)))] ; pro-data: >= 6:00 Rax per base
               [(or stopped-expanding? (>= eb 2)) 2] ; pro-data: 2-base / all-in 2-Rax floor
               [else 1])) ; physics: 1-Rax minimum
           (when (< cur-rax rax-floor)
             (hash-set! prod-mut 'barracks rax-floor)))
         (when (or (> cur-fac 0) (> mech-cnt 0) (> cur-sp 0) (> air-cnt 0)
                   (and (not early-t1-rush?) (>= frame 6048) (>= eb 2))) ; pro-data: >= 4:30 2-base Factory timing (suppressed on pure T1 rush)
           (define fac-floor
             (cond
               [(and (>= frame 10752) (>= eb 2) (>= mech-cnt 6)) 3] ; pro-data: >= 8:00 heavy mech 3-Factory floor
               [(and (>= frame 8064) (>= eb 2) (>= mech-cnt 4)) 2] ; pro-data: >= 6:00 mech 2-Factory floor
               [else 1])) ; physics: 1-Factory minimum
           (when (< cur-fac fac-floor)
             (hash-set! prod-mut 'factory fac-floor)))
         (when (or (> cur-sp 0) (> air-cnt 0)
                   (and (not early-t1-rush?) (>= frame 6720) (>= eb 2))) ; pro-data: >= 5:00 2-base Starport timing (suppressed on pure T1 rush)
           (define sp-floor
             (if (and (>= frame 7392) (>= eb 2) (>= air-cnt 4)) 2 1)) ; pro-data: >= 5:30 multi-air 2-Starport floor
           (when (< cur-sp sp-floor)
             (hash-set! prod-mut 'starport sp-floor)))))]
    [(Protoss)
     (when (and (>= frame 1456) (not early-worker-rush?)) ; physics: >= 65.0s earliest Gateway completion
       (define gw-birth-lb
         (min 10 ; pro-data: 10-Gateway upper sanity clamp
              (exact-ceiling
               (+ (clade-slot-load '(zealot) 560 1.10 1456) ; physics: 25s Zealot/WG cycle @ 1.10 Chrono factor from 65s
                  (clade-slot-load '(stalker adept sentry) 560 1.10 2195) ; physics: 25s Cyber unit cycle from 98s
                  (clade-slot-load '(high-templar dark-templar) 717 1.10 3696) ; physics: 32s Templar from 165s
                  (clade-slot-load '(archon) 1434 1.10 3696))))) ; physics: 2x Templar per Archon from 165s
       (define robo-birth-lb
         (min 5 ; pro-data: 5-Robo upper sanity clamp
              (exact-ceiling
               (+ (clade-slot-load '(observer) 470 1.10 3024) ; physics: 21s Observer from 135s
                  (clade-slot-load '(warp-prism warp-prism-phasing) 806 1.10 3024) ; physics: 36s Prism from 135s
                  (clade-slot-load '(immortal) 874 1.10 3024) ; physics: 39s Immortal from 135s
                  (clade-slot-load '(disruptor) 806 1.10 4032) ; physics: 36s Disruptor from 180s
                  (clade-slot-load '(colossus) 1210 1.10 4032))))) ; physics: 54s Colossus from 180s
       (define sg-birth-lb
         (min 6 ; pro-data: 6-Stargate upper sanity clamp
              (exact-ceiling
               (+ (if unverified-lone-phoenix?
                      0.0 ; physics: lone unverified Phoenix with 0 Stargates does not imply Stargate slot
                      (clade-slot-load '(phoenix) 560 1.10 2912)) ; physics: 25s Phoenix from 130s
                  (clade-slot-load '(oracle) 829 1.10 2912) ; physics: 37s Oracle from 130s
                  (clade-slot-load '(void-ray voidray) 963 1.10 2912) ; physics: 43s Void Ray from 130s
                  (clade-slot-load '(tempest) 963 1.10 3987) ; physics: 43s Tempest from 178s
                  (clade-slot-load '(carrier) 1434 1.10 3987) ; physics: 64s Carrier from 178s
                  (clade-slot-load '(mothership) 1770 1.10 3987))))) ; physics: 79s Mothership from 178s
       (when (> gw-birth-lb (hash-ref prod-mut 'gateway 0))
         (hash-set! prod-mut 'gateway gw-birth-lb))
       (when (> robo-birth-lb (hash-ref prod-mut 'robotics-facility 0))
         (hash-set! prod-mut 'robotics-facility robo-birth-lb))
       (when (> sg-birth-lb (hash-ref prod-mut 'stargate 0))
         (hash-set! prod-mut 'stargate sg-birth-lb))
       (when (>= frame 4704) ; pro-data: >= 3:30 midgame economy-scaled production floor
         (define gw-cnt (sum-recent-or-cur '(zealot stalker sentry adept high-templar dark-templar archon) unit-counts recent-comp frame))
         (define robo-cnt (sum-recent-or-cur '(immortal colossus disruptor warp-prism observer) unit-counts recent-comp frame))
         (define sg-cnt (sum-recent-or-cur '(phoenix void-ray oracle tempest carrier mothership) unit-counts recent-comp frame))
         (define cur-gw (hash-ref prod-mut 'gateway 0))
         (define cur-robo (hash-ref prod-mut 'robotics-facility 0))
         (define cur-sg (hash-ref prod-mut 'stargate 0))
         (when (or (> cur-gw 0) (> gw-cnt 0) (>= frame 5376)) ; pro-data: >= 4:00 baseline Gateway
           (define gw-floor
             (min 8 ; pro-data: 8-Gateway macro floor cap
                  (cond
                    [(>= eb 4) (+ eb 2)] ; pro-data: 4+ base Gateway scaling
                    [(>= eb 3) (if (>= frame 8064) 4 3)] ; pro-data: 3-base Gateway scaling
                    [(>= eb 2) (if (>= frame 7392) 3 2)] ; pro-data: 2-base Gateway scaling
                    [stopped-expanding? 2] ; pro-data: 1-base all-in 2-Gate floor
                    [else 1]))) ; physics: 1-Gateway minimum
           (when (< cur-gw gw-floor)
             (hash-set! prod-mut 'gateway gw-floor)))
         (when (and (>= cur-robo 1) (>= eb 2) (>= frame 8064) (>= robo-cnt 4) (< cur-robo 2)) ; pro-data: >= 6:00 multi-Robo
           (hash-set! prod-mut 'robotics-facility 2))
         (when (and (>= cur-sg 1) (>= eb 2) (>= frame 7392) (>= sg-cnt 4) (< cur-sg 2)) ; pro-data: >= 5:30 multi-Stargate
           (hash-set! prod-mut 'stargate 2))))]
    [else (void)])
  (for/hasheq ([(k v) (in-hash prod-mut)] #:when (> v 0))
    (values k v)))

(define (derive-prod-counts-from-bldg-hash bldg-ht erace est-bases)
  (define prod-mut (make-hasheq))
  (when (hash? bldg-ht)
    (for ([(k v) (in-hash bldg-ht)] #:when (and (exact-integer? v) (> v 0)))
      (define psym (canonical-prod-facility-sym k))
      (when psym
        (hash-update! prod-mut psym (lambda (c) (+ c v)) 0))))
  (when (eq? erace 'Zerg)
    (define z-th-cnt (+ (hash-ref prod-mut 'hatchery 0)
                        (hash-ref prod-mut 'lair 0)
                        (hash-ref prod-mut 'hive 0)))
    (when (< z-th-cnt est-bases)
      (hash-update! prod-mut 'hatchery (lambda (c) (+ c (- est-bases z-th-cnt))) 0)))
  (for/hasheq ([(k v) (in-hash prod-mut)] #:when (> v 0))
    (values k v)))

;; Baseline Zerg Queens (lifting the `min(5, est-bases)` cap whenever `seen_queens >= 6`
;; or `off_pad_hatcheries >= 2`) + fog-retained econ-proportional unit count projection.
(define UNIT-PROJECTION-SUPPORT-ONLY
  '(queen observer overseer warp-prism raven medivac))

(define (compute-owm-projected-units raw-units-ht recent-comp-ht erace frame est-bases
                                     believed-army-val-unweighted early-worker-rush?
                                     #:our-race [our-race #f]
                                     #:observed-barracks [observed-barracks 0]
                                     #:off-pad-hatcheries [off-pad-hatcheries 0]
                                     #:unaccounted-gas [unaccounted-gas 0])
  (define out (make-hasheq))
  (for ([(ut cnt) (in-hash raw-units-ht)] #:when (> cnt 0))
    (hash-set! out ut cnt))
  (define seen-or-recent-queens
    (recent-or-cur-unit-cnt 'queen raw-units-ht recent-comp-ht frame))
  (define mass-queen-active?
    (and (eq? erace 'Zerg)
         (or (>= seen-or-recent-queens 6) ; pro-data: >= 6 observed Queens signals mass-Queen army
             (>= off-pad-hatcheries 2)))) ; pro-data: >= 2 off-pad Hatcheries signals mass-Queen / macro-Hatch flood
  (define q-ehp-mult
    (if mass-queen-active?
        (owm-queen-transfuse-ehp-factor (max seen-or-recent-queens (+ est-bases (* 2 off-pad-hatcheries))))
        1.0))
  (define (support-only-unit? ut)
    (and (memq ut UNIT-PROJECTION-SUPPORT-ONLY)
         (not (and mass-queen-active? (eq? ut 'queen)))))
  ;; Baseline Zerg Queen floor (`>= 1` at 2:15+, scaling to `min(5, est-bases)` normally,
  ;; or uncapped `est-bases + 2 * off-pad-hatcheries` when `mass-queen-active?` is `#t`!)
  (when (and (eq? erace 'Zerg) (>= frame 3024) (not early-worker-rush?)) ; pro-data: >= 2:15 Queen completion
    (define q-floor
      (cond
        [(< frame 4704) 1] ; pro-data: < 3:30 initial Queen
        [mass-queen-active?
         (max seen-or-recent-queens (+ (max 1 est-bases) (* 2 off-pad-hatcheries)))] ; pro-data: mass-Hatchery Queen floor
        [else
         (min 5 (max 1 est-bases))])) ; pro-data: standard macro 1..5 Queen cap
    (when (< (hash-ref out 'queen 0) q-floor)
      (hash-set! out 'queen q-floor)))
  ;; Compute currently accounted unweighted value in `out`
  (define counted-val
    (for/sum ([(ut cnt) (in-hash out)])
      (* cnt (max 25 (+ (max 0 (sc2-min-cost ut)) (max 0 (sc2-gas-cost ut))))))) ; physics: >= 25 unweighted unit cost
  (define delta-val (max 0 (- believed-army-val-unweighted counted-val)))
  ;; Build core combat unit composition weights from currently seen units, or recently seen
  ;; fog-retained units (<= 240s) if between engagements (plus mass-Queen seed on >= 2 off-pad Hatcheries + low gas).
  (define core-weights
    (let ([cur-core
           (for/list ([(ut cnt) (in-hash raw-units-ht)]
                      #:when (and (> cnt 0) (not (support-only-unit? ut))))
             (cons ut (exact->inexact cnt)))])
      (cond
        [(pair? cur-core) cur-core]
        [(hash? recent-comp-ht)
         (define rec-core
           (for/list ([(ut pair-cf) (in-hash recent-comp-ht)]
                      #:when (and (not (support-only-unit? ut))
                                  (pair? pair-cf)
                                  (real? (car pair-cf))
                                  (exact-integer? (cdr pair-cf))
                                  (<= (/ (exact->inexact (max 0 (- frame (cdr pair-cf)))) 22.4) 240.0))) ; pro-data: 240s fog memory
             (define age-s (/ (exact->inexact (max 0 (- frame (cdr pair-cf)))) 22.4)) ; physics: 22.4 Faster fps
             (cons ut (* (exact->inexact (car pair-cf)) (expt 0.5 (/ age-s 180.0)))))) ; pro-data: 180s composition half-life
         (if (pair? rec-core)
             rec-core
             (if (and mass-queen-active? (< unaccounted-gas 200)) ; physics: low-gas multi-Hatchery mineral sink = Queens
                 (list (cons 'queen (exact->inexact (max 4 (+ est-bases (* 2 off-pad-hatcheries)))))) ; pro-data: mass-Queen weight
                 '()))]
        [(and mass-queen-active? (< unaccounted-gas 200)) ; physics: low-gas multi-Hatchery mineral sink = Queens
         (list (cons 'queen (exact->inexact (max 4 (+ est-bases (* 2 off-pad-hatcheries))))))] ; pro-data: mass-Queen weight
        [else '()])))
  (when (and (>= delta-val 125) (pair? core-weights)) ; physics: >= 125 resources projection threshold
    (define proj-budget (* 0.65 (exact->inexact delta-val))) ; governor-param: 0.65 conservative projection share
    (define tot-wt
      (for/sum ([p (in-list core-weights)])
        (define pw (if (and mass-queen-active? (eq? (car p) 'queen)) (* (cdr p) q-ehp-mult) (cdr p)))
        (define u-cost (exact->inexact (max 50 (+ (max 0 (sc2-min-cost (car p))) (max 0 (sc2-gas-cost (car p))))))) ; physics: unit cost
        (* pw u-cost)))
    (when (> tot-wt 0.0)
      (for ([p (in-list core-weights)])
        (define ut (car p))
        (define wt-cnt (cdr p))
        (define u-cost (max 50 (+ (max 0 (sc2-min-cost ut)) (max 0 (sc2-gas-cost ut))))) ; physics: unit cost floor
        (define u-sup (max 1 (sc2-supply-cost ut)))
        (define eff-wt (if (and mass-queen-active? (eq? ut 'queen)) (* wt-cnt q-ehp-mult) wt-cnt))
        (define share (* proj-budget (/ (* eff-wt (exact->inexact u-cost)) tot-wt)))
        (define raw-add (exact-floor (/ share (exact->inexact u-cost))))
        (define cap-add
          (cond
            ;; With one Barracks and one Reaper at 2:30, the median
            ;; number produced by 4:00 was one in PvT and ZvT, two
            ;; in TvT. Keep the rest of the army budget untyped.
            [(and (eq? ut 'reaper) (= observed-barracks 1)
                  (< (recent-or-cur-unit-cnt ut raw-units-ht recent-comp-ht frame) 2))
             (if (eq? our-race 'Terran) 1 0)] ; pro-data: allow one follow-up Reaper in TvT
            [(and mass-queen-active? (eq? ut 'queen))
             (max 8 (min 42 (exact-round (* 2.5 eff-wt))))] ; pro-data: Transfuse-scaled mass-Queen projection ceiling
            [(<= u-sup 1)
             (max 4 (min 18 (exact-round (* 2.5 wt-cnt))))] ; pro-data: 1-supply unit projection ceiling
            [else
             (max 1 (min 8 (exact-round (* 1.5 wt-cnt))))])) ; pro-data: 2+ supply unit projection ceiling
        (define add-n (min raw-add cap-add))
        (when (> add-n 0)
          (hash-update! out ut (lambda (c) (+ c add-n)) 0)))))
  (for/hasheq ([(k v) (in-hash out)] #:when (> v 0))
    (values k v)))

;; Smooth Transfuse-network EHP multiplier for massed Zerg Queens (`>= 8` Queens -> up to `1.65x` at `24+`).
(define (owm-queen-transfuse-ehp-factor n-queens)
  (if (< n-queens 8) ; pro-data: < 8 Queens correspond to normal creep/inject defense
      1.0
      (+ 1.0 (* 0.65 (min 1.0 (max 0.0 (/ (exact->inexact (- n-queens 6)) 18.0))))))) ; physics: 125 HP Transfuse network scaling across 6..24 Queens

;; Canonical upgrade normalization (including `burrow-or-subterranean-tech -> burrow` for Zerg
;; and dropping it for Terran/Protoss so Widow Mines never produce false-positive `burrow`!).
(define (normalize-upg-sym u [erace 'Unknown])
  (define raw-sym
    (cond
      [(symbol? u)
       (if (memq u '(#f unknown none ||)) #f u)]
      [(string? u)
       (define t (string-trim u))
       (if (or (string=? t "") (string=? t "unknown") (string=? t "none"))
           #f
           (string->symbol (string-downcase t)))]
      [else #f]))
  (and raw-sym
       (case raw-sym
         [(burrow-or-subterranean-tech)
          (if (memq erace '(Terran Protoss)) #f 'burrow)]
         [(metabolic-boost zergling-speed) 'zergling-movementspeed]
         [(roach-speed) 'glial-reconstitution]
         [(baneling-speed) 'centrifugal-hooks]
         [(banshee-cloak) 'cloaking-field]
         [(shield-wall) 'combat-shield]
         [(punisher-grenades) 'concussive-shells]
         [(warp-gate) 'warp-gate-research]
         [(psi-storm) 'psi-storm-tech]
         [(thermal-lance) 'extended-thermal-lance]
         [else raw-sym])))

(define (collect-owm-upgrade-symbols observed-upgs max-atk max-arm max-shd [erace 'Unknown])
  (define s (mutable-seteq))
  (when (generic-set? observed-upgs)
    (for ([u (in-set observed-upgs)])
      (define nu (normalize-upg-sym u erace))
      (when nu (set-add! s nu))))
  (when (and (exact-integer? max-atk) (>= max-atk 1)) (set-add! s 'enemy-weapons-1))
  (when (and (exact-integer? max-atk) (>= max-atk 2)) (set-add! s 'enemy-weapons-2))
  (when (and (exact-integer? max-atk) (>= max-atk 3)) (set-add! s 'enemy-weapons-3))
  (when (and (exact-integer? max-arm) (>= max-arm 1)) (set-add! s 'enemy-armor-1))
  (when (and (exact-integer? max-arm) (>= max-arm 2)) (set-add! s 'enemy-armor-2))
  (when (and (exact-integer? max-arm) (>= max-arm 3)) (set-add! s 'enemy-armor-3))
  (when (and (exact-integer? max-shd) (>= max-shd 1)) (set-add! s 'enemy-shields-1))
  (when (and (exact-integer? max-shd) (>= max-shd 2)) (set-add! s 'enemy-shields-2))
  (when (and (exact-integer? max-shd) (>= max-shd 3)) (set-add! s 'enemy-shields-3))
  (sort (set->list s) symbol<?))

;; L87C Track 1: Direct zero-FP mapping from visible enemy unit category + SC2 upgrade levels
;; (`attack-upgrade-level`, `armor-upgrade-level`, `shield-upgrade-level`) to exact canonical
;; upgrade symbols (tiers 1..3).
(define (add-tier-family! upg-set lvl u1 u2 u3)
  (when (and (exact-integer? lvl) (>= lvl 1))
    (set-add! upg-set u1)
    (when (>= lvl 2) (set-add! upg-set u2))
    (when (>= lvl 3) (set-add! upg-set u3))))

(define (record-direct-unit-tier-upgrades! observed-upgs utype atk-lvl arm-lvl shd-lvl)
  (when (and (exact-integer? atk-lvl) (> atk-lvl 0))
    (cond
      [(memq utype '(roach roach-burrowed ravager hydralisk hydralisk-burrowed
                     lurker lurker-mp lurker-burrowed lurker-mp-burrowed
                     locust locust-mp locust-mp-flying infested-terran))
       (add-tier-family! observed-upgs atk-lvl
                         'zerg-missile-weapons-1 'zerg-missile-weapons-2 'zerg-missile-weapons-3)]
      [(memq utype '(zergling zergling-burrowed baneling baneling-burrowed
                     ultralisk ultralisk-burrowed broodling))
       (add-tier-family! observed-upgs atk-lvl
                         'zerg-melee-weapons-1 'zerg-melee-weapons-2 'zerg-melee-weapons-3)]
      [(memq utype '(mutalisk corruptor brood-lord))
       (add-tier-family! observed-upgs atk-lvl
                         'zerg-flyer-weapons-1 'zerg-flyer-weapons-2 'zerg-flyer-weapons-3)]
      [(memq utype '(marine marauder reaper ghost))
       (add-tier-family! observed-upgs atk-lvl
                         'terran-infantry-weapons-1 'terran-infantry-weapons-2 'terran-infantry-weapons-3)]
      [(memq utype '(hellion hellbat siege-tank siege-tank-sieged cyclone thor thor-ap viking-assault))
       (add-tier-family! observed-upgs atk-lvl
                         'terran-vehicle-weapons-1 'terran-vehicle-weapons-2 'terran-vehicle-weapons-3)]
      [(memq utype '(viking viking-fighter banshee battlecruiser liberator liberator-ag))
       (add-tier-family! observed-upgs atk-lvl
                         'terran-ship-weapons-1 'terran-ship-weapons-2 'terran-ship-weapons-3)]
      [(memq utype '(zealot stalker sentry adept immortal colossus archon dark-templar high-templar))
       (add-tier-family! observed-upgs atk-lvl
                         'protoss-ground-weapons-1 'protoss-ground-weapons-2 'protoss-ground-weapons-3)]
      [(memq utype '(phoenix void-ray oracle carrier interceptor tempest mothership))
       (add-tier-family! observed-upgs atk-lvl
                         'protoss-air-weapons-1 'protoss-air-weapons-2 'protoss-air-weapons-3)]
      [else (void)]))
  (when (and (exact-integer? arm-lvl) (> arm-lvl 0))
    (cond
      [(memq utype '(zergling zergling-burrowed baneling baneling-burrowed
                     roach roach-burrowed ravager hydralisk hydralisk-burrowed
                     lurker lurker-mp lurker-burrowed lurker-mp-burrowed
                     ultralisk ultralisk-burrowed queen queen-burrowed
                     drone drone-burrowed infestor infestor-burrowed
                     swarm-host swarm-host-mp swarm-host-burrowed
                     locust locust-mp broodling))
       (add-tier-family! observed-upgs arm-lvl
                         'zerg-ground-carapace-1 'zerg-ground-carapace-2 'zerg-ground-carapace-3)]
      [(memq utype '(mutalisk corruptor brood-lord overlord overlord-transport overseer viper))
       (add-tier-family! observed-upgs arm-lvl
                         'zerg-flyer-carapace-1 'zerg-flyer-carapace-2 'zerg-flyer-carapace-3)]
      [(memq utype '(marine marauder reaper ghost))
       (add-tier-family! observed-upgs arm-lvl
                         'terran-infantry-armor-1 'terran-infantry-armor-2 'terran-infantry-armor-3)]
      [(memq utype '(hellion hellbat siege-tank siege-tank-sieged cyclone thor thor-ap
                     widow-mine widow-mine-burrowed viking viking-fighter viking-assault
                     medivac banshee raven battlecruiser liberator liberator-ag))
       (add-tier-family! observed-upgs arm-lvl
                         'terran-vehicle-and-ship-plating-1
                         'terran-vehicle-and-ship-plating-2
                         'terran-vehicle-and-ship-plating-3)]
      [(memq utype '(zealot stalker sentry adept immortal colossus archon
                     high-templar dark-templar disruptor))
       (add-tier-family! observed-upgs arm-lvl
                         'protoss-ground-armor-1 'protoss-ground-armor-2 'protoss-ground-armor-3)]
      [(memq utype '(phoenix void-ray oracle carrier tempest mothership observer warp-prism))
       (add-tier-family! observed-upgs arm-lvl
                         'protoss-air-armor-1 'protoss-air-armor-2 'protoss-air-armor-3)]
      [else (void)]))
  (when (and (exact-integer? shd-lvl) (> shd-lvl 0))
    (add-tier-family! observed-upgs shd-lvl
                      'protoss-shields-1 'protoss-shields-2 'protoss-shields-3)))

;; L87C Track 1: Record direct visible unupgraded unit observations (`atk-lvl == 0`, `arm-lvl == 0`,
;; unshielded 45-HP Marine) so fog priors NEVER hallucinate +1/+1 or Combat Shield when we literally
;; just saw unupgraded units on screen!
(define (record-unupgraded-evidence! unupg-ht utype frame atk-lvl arm-lvl mhp)
  (when (and (exact-integer? atk-lvl) (= atk-lvl 0))
    (cond
      [(memq utype '(roach roach-burrowed ravager hydralisk hydralisk-burrowed
                     lurker lurker-mp lurker-burrowed lurker-mp-burrowed))
       (hash-set! unupg-ht 'zerg-missile-atk-0 frame)]
      [(memq utype '(zergling zergling-burrowed baneling baneling-burrowed ultralisk ultralisk-burrowed))
       (hash-set! unupg-ht 'zerg-melee-atk-0 frame)]
      [(memq utype '(marine marauder))
       (hash-set! unupg-ht 'terran-inf-atk-0 frame)]
      [(memq utype '(zealot stalker adept immortal colossus archon))
       (hash-set! unupg-ht 'protoss-ground-atk-0 frame)]
      [else (void)]))
  (when (and (exact-integer? arm-lvl) (= arm-lvl 0))
    (cond
      [(memq utype '(zergling zergling-burrowed baneling baneling-burrowed
                     roach roach-burrowed ravager hydralisk hydralisk-burrowed
                     lurker lurker-mp lurker-burrowed lurker-mp-burrowed
                     ultralisk ultralisk-burrowed queen drone))
       (hash-set! unupg-ht 'zerg-ground-arm-0 frame)]
      [(memq utype '(marine marauder))
       (hash-set! unupg-ht 'terran-inf-arm-0 frame)]
      [(memq utype '(zealot stalker adept immortal colossus archon))
       (hash-set! unupg-ht 'protoss-ground-arm-0 frame)]
      [else (void)]))
  (when (and (eq? utype 'marine) (real? mhp) (> mhp 0.0) (<= mhp 46.0))
    (hash-set! unupg-ht 'terran-marine-no-cs frame)))

;; Deduplicate generic `enemy-weapons-k`/`enemy-armor-k`/`enemy-shields-k` (`k=1..3`) composite
;; tokens whenever a specific matching tier-`k` upgrade is already present in `upg-set`.
(define (dedup-generic-tier1-upgrades! upg-set)
  (when (for/or ([u (in-list '(terran-infantry-weapons-1 terran-vehicle-weapons-1 terran-ship-weapons-1
                               protoss-ground-weapons-1 protoss-air-weapons-1
                               zerg-melee-weapons-1 zerg-missile-weapons-1 zerg-flyer-weapons-1))])
          (set-member? upg-set u))
    (set-remove! upg-set 'enemy-weapons-1))
  (when (for/or ([u (in-list '(terran-infantry-weapons-2 terran-vehicle-weapons-2 terran-ship-weapons-2
                               protoss-ground-weapons-2 protoss-air-weapons-2
                               zerg-melee-weapons-2 zerg-missile-weapons-2 zerg-flyer-weapons-2))])
          (set-member? upg-set u))
    (set-remove! upg-set 'enemy-weapons-2))
  (when (for/or ([u (in-list '(terran-infantry-weapons-3 terran-vehicle-weapons-3 terran-ship-weapons-3
                               protoss-ground-weapons-3 protoss-air-weapons-3
                               zerg-melee-weapons-3 zerg-missile-weapons-3 zerg-flyer-weapons-3))])
          (set-member? upg-set u))
    (set-remove! upg-set 'enemy-weapons-3))
  (when (for/or ([u (in-list '(terran-infantry-armor-1 terran-vehicle-and-ship-plating-1
                               protoss-ground-armor-1 protoss-air-armor-1
                               zerg-ground-carapace-1 zerg-flyer-carapace-1))])
          (set-member? upg-set u))
    (set-remove! upg-set 'enemy-armor-1))
  (when (for/or ([u (in-list '(terran-infantry-armor-2 terran-vehicle-and-ship-plating-2
                               protoss-ground-armor-2 protoss-air-armor-2
                               zerg-ground-carapace-2 zerg-flyer-carapace-2))])
          (set-member? upg-set u))
    (set-remove! upg-set 'enemy-armor-2))
  (when (for/or ([u (in-list '(terran-infantry-armor-3 terran-vehicle-and-ship-plating-3
                               protoss-ground-armor-3 protoss-air-armor-3
                               zerg-ground-carapace-3 zerg-flyer-carapace-3))])
          (set-member? upg-set u))
    (set-remove! upg-set 'enemy-armor-3))
  (when (set-member? upg-set 'protoss-shields-1)
    (set-remove! upg-set 'enemy-shields-1))
  (when (set-member? upg-set 'protoss-shields-2)
    (set-remove! upg-set 'enemy-shields-2))
  (when (set-member? upg-set 'protoss-shields-3)
    (set-remove! upg-set 'enemy-shields-3)))

(define (distinct-upgrades observed [estimates '()])
  (define result (set-copy observed))
  (for ([u (in-list estimates)] #:when (symbol? u))
    (set-add! result u))
  (dedup-generic-tier1-upgrades! result)
  result)

;; Plans can use inferences, but the next frame must not see them as facts.
(define (owm-planning-upgrades owm)
  (define observed (opponent-world-model-observed-upgrades-set owm))
  (define estimates (owm-calibrated-upgrades owm))
  (if (and (set-empty? observed) (null? estimates))
      '()
      (sort (set->list (distinct-upgrades observed estimates)) symbol<?)))

;; L87B Calibration 4 + L87C Track 1: High-precision evidence-backed upgrade inference for telemetry.
(define (infer-owm-telemetry-upgrades base-upgs erace frame est-bases est-gases
                                      bldg-counts implied-set raw-units recent-comp
                                      #:known-bldgs [known-bldgs #f]
                                      #:confirmed-geysers [confirmed-geysers 0]
                                      #:unupg-seen [unupg-seen #f]
                                      #:tech-first-seen [tech-first-seen #f])
  (define s (mutable-seteq))
  (for ([u (in-list base-upgs)])
    (define nu (normalize-upg-sym u erace))
    (when nu (set-add! s nu)))
  (define (direct-bldg-count bsym)
    (if (hash? known-bldgs)
        (for/sum ([rec (in-hash-values known-bldgs)]
                  #:when (eq? (tracked-enemy-bldg-canon-type rec) bsym))
          1)
        (hash-ref bldg-counts bsym 0)))
  (define (has-direct-bldg? bsym)
    (> (direct-bldg-count bsym) 0))
  (define (earliest-bldg-ready bsym)
    (and (hash? known-bldgs)
         (for/fold ([best #f])
                   ([rec (in-hash-values known-bldgs)]
                    #:when (eq? (tracked-enemy-bldg-canon-type rec) bsym))
           (define rf (tracked-enemy-bldg-ready-frame rec))
           (if (or (not best) (< rf best)) rf best))))
  (define (has-bldg? bsym)
    (or (> (hash-ref bldg-counts bsym 0) 0)
        (and (generic-set? implied-set) (set-member? implied-set bsym))))
  (define (recently-seen-unupg? cat-sym [win 2016])
    (define lf (and (hash? unupg-seen) (hash-ref unupg-seen cat-sym #f)))
    (and (exact-integer? lf) (<= (- frame lf) win)))
  (define (tech-age-frames tech-sym)
    (define ff (and (hash? tech-first-seen) (hash-ref tech-first-seen tech-sym #f)))
    (if (exact-integer? ff) (max 0 (- frame ff)) 0))
  (define (u-cnt sym) (recent-or-cur-unit-cnt sym raw-units recent-comp frame))
  (define (u-sum syms) (sum-recent-or-cur syms raw-units recent-comp frame))
  (case erace
    [(Zerg)
     (define ling-cnt (u-cnt 'zergling))
     (define roach-cnt (u-cnt 'roach))
     (define rav-cnt (u-cnt 'ravager))
     (define hydra-cnt (u-cnt 'hydralisk))
     (define bane-cnt (u-cnt 'baneling))
     (define missile-cnt (+ roach-cnt rav-cnt hydra-cnt))
     ;; L87C Track 1: Never fire Zergling Speed on pure elapsed clock or slowling count!
     ;; Real Speedlings are detected with 0 FP via Step D kinematic speed (`>= 5.85` t/s) or
     ;; explicit `'speed`. Fallback ONLY for confirmed Ling/Bane synergy (`>= 4:30`, confirmed
     ;; gas, Baneling Nest or `>= 2` Banelings, and `>= 6` Zerglings).
     (when (and (>= frame 6048)
                (>= confirmed-geysers 1)
                (>= ling-cnt 6)
                (or (has-bldg? 'baneling-nest) (>= bane-cnt 2)))
       (set-add! s 'zergling-movementspeed))
     ;; L87C Track 1: Roach Speed (`glial-reconstitution`) is detected directly via Step D
     ;; kinematic velocity (`>= 4.50` t/s anywhere or `>= 3.75` t/s in creep-free own main)
     ;; or explicit `'speed`, never guessed from clock/Lair/Roach count (avoids FPs on
     ;; burrow/tunneling or Hatchery-tech Roach builds that skip Roach Speed).
     ;; Hydralisk Range (`grooved-spines`) & Speed (`muscular-augments`): enforce SC2 Den
     ;; research-duration physics (`71s` each, `142s` for both sequentially!).
     (define hydra-tech-age
       (max (tech-age-frames 'hydralisk-tech)
            (let ([rf (earliest-bldg-ready 'hydralisk-den)])
              (if rf (max 0 (- frame rf)) 0))))
     (when (and (>= frame 9408)
                (>= hydra-cnt 3)
                (or (has-bldg? 'hydralisk-den) (>= hydra-cnt 4))
                (>= hydra-tech-age 1008))
       (set-add! s 'grooved-spines))
     (when (and (>= frame 14784)
                (>= hydra-cnt 6)
                (has-bldg? 'hydralisk-den)
                (>= hydra-tech-age 2912))
       (set-add! s 'muscular-augments))
     ;; L87C Track 1: Zerg Evo +1 Missile/Melee/Carapace are detected with 0 FP directly from
     ;; visible unit `attack-upgrade-level` / `armor-upgrade-level` in Step D. Fog fallback
     ;; strictly requires directly-observed Evolution Chamber(s) AND no recent visible unit
     ;; with `0` attack/armor refuting the upgrade!
     (when (and (>= frame 9408)
                (has-direct-bldg? 'evolution-chamber))
       (cond
         [(and (>= missile-cnt 4) (not (recently-seen-unupg? 'zerg-missile-atk-0)))
          (set-add! s 'zerg-missile-weapons-1)]
         [(and (>= (+ ling-cnt bane-cnt) 10) (not (recently-seen-unupg? 'zerg-melee-atk-0)))
          (set-add! s 'zerg-melee-weapons-1)]))
     (when (and (>= frame 11424)
                (>= (direct-bldg-count 'evolution-chamber) 2)
                (>= (+ missile-cnt ling-cnt bane-cnt) 10)
                (not (recently-seen-unupg? 'zerg-ground-arm-0)))
       (set-add! s 'zerg-ground-carapace-1))]
    [(Terran)
     (define marine-cnt (u-cnt 'marine))
     (define marauder-cnt (u-cnt 'marauder))
     (define bio-cnt (+ marine-cnt marauder-cnt))
     (define banshee-cnt (u-cnt 'banshee))
     ;; Concussive Shells: Barracks TechLab + >= 2 Marauders past 4:00 (`5376f`)
     (when (and (>= frame 5376)
                (>= marauder-cnt 2)
                (or (has-bldg? 'barracks-techlab) (>= marauder-cnt 3)))
       (set-add! s 'concussive-shells))
     ;; Stimpack: Barracks TechLab + >= 10 bio past 6:00 (`8064f`)
     (when (and (>= frame 8064)
                (>= bio-cnt 10)
                (or (has-bldg? 'barracks-techlab) (>= marauder-cnt 2)))
       (set-add! s 'stimpack))
     ;; Combat Shield: Barracks TechLab + >= 10 Marines past 7:30 (`10080f`), unless 45-HP Marines observed
     (when (and (>= frame 10080)
                (>= marine-cnt 10)
                (or (has-bldg? 'barracks-techlab) (>= marauder-cnt 2))
                (not (recently-seen-unupg? 'terran-marine-no-cs)))
       (set-add! s 'combat-shield))
     ;; Cloaking Field: >= 2 Banshees past 4:30 (`6048f`) (direct cloak in Step D fires at any time)
     (when (and (>= frame 6048) (>= banshee-cnt 2))
       (set-add! s 'cloaking-field))
     ;; Terran Infantry +1/+1 past 6:30 / 8:00 unless recently refuted by 0-upgrade bio units
     (when (and (>= frame 8736)
                (>= bio-cnt 8)
                (or (has-bldg? 'engineering-bay) (>= est-bases 2))
                (not (recently-seen-unupg? 'terran-inf-atk-0)))
       (set-add! s 'terran-infantry-weapons-1))
     (when (and (>= frame 10752)
                (>= bio-cnt 12)
                (or (has-bldg? 'engineering-bay) (>= est-bases 3))
                (not (recently-seen-unupg? 'terran-inf-arm-0)))
       (set-add! s 'terran-infantry-armor-1))]
    [(Protoss)
     (define zealot-cnt (u-cnt 'zealot))
     (define stalker-cnt (u-cnt 'stalker))
     (define colossus-cnt (u-cnt 'colossus))
     (define gw-cnt (u-sum '(zealot stalker sentry adept)))
     (define p-ground-cnt (+ gw-cnt (u-sum '(immortal colossus archon high-templar dark-templar))))
     ;; Warp Gate Research past 4:00 (`5376f`) once CyberCore or >= 3 Gateway units seen
     (when (and (>= frame 5376)
                (or (has-bldg? 'cybernetics-core) (>= gw-cnt 3)))
       (set-add! s 'warp-gate-research))
     ;; Charge / Blink when Twilight Council observed + matching unit mass past 5:30 (`7392f`)
     ;; (Exclude DT-prereq Twilight Council with small Zealot counts; kinematic Charge still fires!)
     (when (and (>= frame 7392)
                (has-bldg? 'twilight-council)
                (>= zealot-cnt 4)
                (or (>= zealot-cnt 6) (not (has-bldg? 'dark-shrine))))
       (set-add! s 'charge))
     (when (and (>= frame 7392) (has-bldg? 'twilight-council) (>= stalker-cnt 5))
       (set-add! s 'blink))
     ;; Extended Thermal Lance when Colossus + Robo Bay past 7:30 (`10080f`)
     (when (and (>= frame 10080)
                (>= colossus-cnt 1)
                (or (has-bldg? 'robotics-bay) (>= colossus-cnt 2)))
       (set-add! s 'extended-thermal-lance))
     ;; Protoss Ground Weapons +1 past 6:30 (`8736f`) unless refuted by recent 0-attack ground units
     (when (and (>= frame 8736)
                (>= est-bases 2)
                (or (has-bldg? 'forge)
                    (and (>= est-bases 3) (>= p-ground-cnt 6)))
                (not (recently-seen-unupg? 'protoss-ground-atk-0)))
       (set-add! s 'protoss-ground-weapons-1))]
    [else (void)])
  (dedup-generic-tier1-upgrades! s)
  (sort (set->list s) symbol<?))

;; Extract observed/inferred upgrade symbols from `mmstate` (`mirror-mind-state`,
;; `enemy-tech-observation`, hash, list, or set) without importing `mirror-mind-predictor.rkt`.
(define (extract-mmstate-upgrades mmstate [erace 'Unknown])
  (define out (mutable-seteq))
  (define (add-any! x)
    (cond
      [(not x) (void)]
      [(list? x)
       (for ([elem (in-list x)])
         (define nu (normalize-upg-sym elem erace))
         (when nu (set-add! out nu)))]
      [(generic-set? x)
       (for ([elem (in-set x)])
         (define nu (normalize-upg-sym elem erace))
         (when nu (set-add! out nu)))]
      [else
       (define nu (normalize-upg-sym x erace))
       (when nu (set-add! out nu))]))
  (define (walk! obj)
    (cond
      [(not obj) (void)]
      [(or (list? obj) (generic-set? obj)) (add-any! obj)]
      [(hash? obj)
       (when (hash-has-key? obj 'last-tech-observation)
         (walk! (hash-ref obj 'last-tech-observation #f)))
       (when (hash-has-key? obj 'observed-upgrades)
         (add-any! (hash-ref obj 'observed-upgrades '())))
       (when (hash-has-key? obj 'upgrades)
         (add-any! (hash-ref obj 'upgrades '())))]
      [(struct? obj)
       (define v (struct->vector obj))
       (when (> (vector-length v) 1)
         (case (vector-ref v 0)
           [(struct:enemy-tech-observation)
            (add-any! (vector-ref v 1))]
           [(struct:mirror-mind-state)
            (for ([i (in-range 1 (vector-length v))])
              (define elem (vector-ref v i))
              (when (struct? elem)
                (define ev (struct->vector elem))
                (when (and (> (vector-length ev) 1)
                           (eq? (vector-ref ev 0) 'struct:enemy-tech-observation))
                  (add-any! (vector-ref ev 1)))))]
           [else (void)]))]
      [else (void)]))
  (walk! mmstate)
  (set->list out))

;; Exported full 7-dimension OWM belief telemetry snapshot.
;; Returns a clean immutable `hasheq` for logging (`format-owm-belief-log-line`) and
;; replay-vs-belief accuracy auditing (`tools/audit-owm-belief-accuracy.py`).
(define (owm-belief-telemetry-snapshot owm-or-sum [mmstate #f] [frame 0])
  (define owm (and (opponent-world-model? owm-or-sum) owm-or-sum))
  (define summary
    (cond
      [(opponent-world-summary? owm-or-sum) owm-or-sum]
      [owm (opponent-world-model-last-summary owm)]
      [else #f]))
  (define ring-st
    (or (and summary (owm-l86-ring-state summary))
        (and owm (owm-l86-ring-state owm))))
  (define eff-frame
    (cond
      [(and (exact-integer? frame) (> frame 0)) frame]
      [(and (real? frame) (> frame 0)) (exact-round frame)]
      [summary (opponent-world-summary-frame summary)]
      [owm (max 0 (opponent-world-model-last-frame owm))]
      [else 0]))
  (define erace
    (cond
      [summary (opponent-world-summary-enemy-race summary)]
      [owm (opponent-world-model-enemy-race owm)]
      [else 'Unknown]))
  (define conf-bases
    (if summary (opponent-world-summary-confirmed-bases summary) 1))
  (define est-bases
    (max conf-bases
         (if (hash? ring-st) (hash-ref ring-st 'estimated-enemy-bases conf-bases) conf-bases)))
  (define conf-gases
    (if summary (opponent-world-summary-confirmed-geysers summary) 0))
  (define est-gases
    (max conf-gases
         (if (hash? ring-st) (hash-ref ring-st 'estimated-enemy-gases conf-gases) conf-gases)))
  (define est-workers
    (if summary (opponent-world-summary-estimated-workers summary) 0))
  (define seen-workers
    (cond
      [(and (hash? ring-st) (hash-has-key? ring-st 'seen-workers))
       (hash-ref ring-st 'seen-workers 0)]
      [summary
       (for/sum ([(ut cnt) (in-hash (opponent-world-summary-known-unit-counts summary))]
                 #:when (hash-has-key? WORKER-SYM-SET ut))
         cnt)]
      [else 0]))
  (define est-min-rate
    (if (hash? ring-st) (hash-ref ring-st 'min-rate-per-min 0) 0))
  (define est-gas-rate
    (if (hash? ring-st) (hash-ref ring-st 'gas-rate-per-min 0) 0))
  (define cum-min
    (if summary (opponent-world-summary-cum-minerals-mined summary) 0))
  (define cum-gas
    (if summary (opponent-world-summary-cum-gas-mined summary) 0))
  (define prod-ht
    (cond
      [(and (hash? ring-st) (hash-has-key? ring-st 'prod-counts))
       (hash-ref ring-st 'prod-counts (hasheq))]
      [owm
       (compute-owm-prod-counts (opponent-world-model-known-bldgs owm)
                                (opponent-world-model-implied-tech-set owm)
                                (opponent-world-model-destroyed-tech-set owm)
                                erace
                                est-bases)]
      [summary
       (derive-prod-counts-from-bldg-hash (opponent-world-summary-known-bldg-counts summary)
                                          erace
                                          est-bases)]
      [else (hasheq)]))
  (define units-ht
    (cond
      [(and (hash? ring-st) (hash-has-key? ring-st 'combat-unit-counts))
       (hash-ref ring-st 'combat-unit-counts (hasheq))]
      [summary
       (for/hasheq ([(ut cnt) (in-hash (opponent-world-summary-known-unit-counts summary))]
                    #:when (and (> cnt 0)
                                (not (hash-has-key? WORKER-SYM-SET ut))
                                (not (hash-has-key? FREE-SUMMON-SET ut))
                                (not (hash-has-key? TOWNHALL-SYM-SET ut))
                                (not (hash-has-key? GEYSER-BLDG-SYM-SET ut))
                                (not (memq ut '(overlord overlord-cocoon overlord-transport dropperlord
                                                transport-overlord-cocoon overseer overseer-siege-mode
                                                overseer-cocoon observer observer-siege-mode
                                                bunker photon-cannon shield-battery
                                                spine-crawler spore-crawler missile-turret
                                                creep-tumor creep-tumor-burrowed creep-tumor-queen
                                                sensor-tower nydus-worm nydus-canal
                                                supply-depot pylon)))))
         (values ut cnt))]
      [else (hasheq)]))
  (define owm-upgs
    (cond
      [(and (hash? ring-st) (hash-has-key? ring-st 'owm-upgrades))
       (hash-ref ring-st 'owm-upgrades '())]
      [owm
       (collect-owm-upgrade-symbols (opponent-world-model-observed-upgrades-set owm)
                                    (opponent-world-model-max-atk-upg owm)
                                    (opponent-world-model-max-arm-upg owm)
                                    (opponent-world-model-max-shd-upg owm)
                                    erace)]
      [else '()]))
  (define merged-upgs
    (let ([s (mutable-seteq)])
      (for ([u (in-list owm-upgs)])
        (define nu (normalize-upg-sym u erace))
        (when nu (set-add! s nu)))
      (for ([u (in-list (extract-mmstate-upgrades mmstate erace))])
        (define nu (normalize-upg-sym u erace))
        (when nu (set-add! s nu)))
      (dedup-generic-tier1-upgrades! s)
      (sort (set->list s) symbol<?)))
  (define unseen-min
    (if summary (opponent-world-summary-unaccounted-minerals summary) 0))
  (define unseen-gas
    (if summary (opponent-world-summary-unaccounted-gas summary) 0))
  (define believed-army-val
    (cond
      [(and (hash? ring-st) (hash-has-key? ring-st 'believed-army-val-unweighted))
       (hash-ref ring-st 'believed-army-val-unweighted 0)]
      [summary (opponent-world-summary-believed-total-army-value summary)]
      [else 0]))
  (define causal-src (or summary owm))
  (define input (and (hash? ring-st) (hash-ref ring-st 'owm-input #f)))
  (hasheq 'frame eff-frame
          'net-input-line (and input (= eff-frame (owm-training-frame-frame input))
                               (training-frame->line input))
          'confirmed-bases conf-bases
          'estimated-bases est-bases
          'confirmed-gases conf-gases
          'estimated-gases est-gases
          'est-workers est-workers
          'seen-workers seen-workers
          'est-min-rate est-min-rate
          'est-gas-rate est-gas-rate
          'cum-min cum-min
          'cum-gas cum-gas
          'prod prod-ht
          'upgrades merged-upgs
          'units units-ht
          'unseen-min unseen-min
          'unseen-gas unseen-gas
          'believed-army-val believed-army-val
          'post-wipe-net-trust (if (hash? ring-st) (hash-ref ring-st 'owm-post-wipe-net-trust 0.0) 0.0)
          'causal-timing-residuals (owm-causal-timing-residuals causal-src #:frame eff-frame)
          'forward-threat-etas (owm-forward-threat-etas causal-src #:frame eff-frame)
          'timing-branch-posteriors (owm-timing-branch-posteriors causal-src #:frame eff-frame)
          'observed-clade-shares (owm-observed-clade-shares causal-src #:frame eff-frame)
          'bilateral-attrition (owm-bilateral-attrition causal-src #:frame eff-frame)))

;; =============================================================================
;; 7-Dimension Control-Signal Bridge (`owm-control-signals`)
;; =============================================================================
;; Canonical read-only view exposing all 7 calibrated OWM dimensions to Layer 2
;; macro game planning and Layer 4 tactical operation control without changing
;; the 35-field `opponent-world-summary` struct ABI.

(struct owm-control-signals
  (;; Dim 1: Bases & Map Control
   confirmed-bases
   estimated-bases
   happy-expected-bases
   stopped-expanding?
   unscouted-expansion-ambiguity?
   confirmed-early-greed?
   urgent-scout-pad
   ;; Dim 2: Geysers & Resource Income
   confirmed-geysers
   estimated-geysers
   est-min-rate
   est-gas-rate
   cum-minerals-mined
   cum-gas-mined
   ;; Dim 3: Workers & Eco Attrition
   estimated-workers
   workers-killed
   ;; Dim 4: Production Throughput & Reachability
   production-facility-count
   home-prod-count
   imminent-reachable-supply
   ;; Dim 5: Hidden Tech & Unaccounted Bank
   unaccounted-minerals
   unaccounted-gas
   hidden-gas-tech-risk?
   enemy-1base-double-gas?
   early-pool-latched?
   inferred-proxy-rush-floor
   requires-anti-air?
   requires-detection?
   ;; Dim 6: Standing Army, Siege/Turtle & Free-Summon Split
   known-army-supply
   known-army-value
   believed-army-supply
   believed-army-value
   enemy-siege-or-turtle-count
   locust-wave-active?
   swarm-host-cooldown-window?
   active-summon-count
   destroyed-min
   destroyed-gas
   ;; Dim 7: Upgrades & Posture
   enemy-upgrade-advantage
   enemy-posture)
  #:transparent)

;; Weak side-table attaching calibrated `ring-st` snapshot to `owm-control-signals`
;; instances without altering the 38-field `owm-control-signals` struct arity.
(define owm-signals-ring-state-table (make-weak-hasheq))
(define owm-signals-summary-table (make-weak-hasheq))

(define (owm-resolve-ring-state x)
  (cond
    [(not x) #f]
    [(owm-control-signals? x)
     (hash-ref owm-signals-ring-state-table x #f)]
    [(opponent-world-summary? x)
     (owm-l86-ring-state x)]
    [(opponent-world-model? x)
     (or (let ([ls (opponent-world-model-last-summary x)])
           (and ls (owm-l86-ring-state ls)))
         (owm-l86-ring-state x))]
    [else #f]))

(define (owm-resolve-summary x)
  (cond
    [(not x) #f]
    [(opponent-world-summary? x) x]
    [(opponent-world-model? x) (opponent-world-model-last-summary x)]
    [(owm-control-signals? x) (hash-ref owm-signals-summary-table x #f)]
    [else #f]))

(define *owm-control-signals-memo-table* (make-weak-hasheq))

(define (owm-build-control-signals owm-or-sum
                                   #:enemy-upgrade-advantage [enemy-upgrade-advantage 0.0]
                                   #:enemy-posture [enemy-posture 'MacroStandard])
  (define owm (and (opponent-world-model? owm-or-sum) owm-or-sum))
  (define summary
    (cond
      [(opponent-world-summary? owm-or-sum) owm-or-sum]
      [owm (opponent-world-model-last-summary owm)]
      [else #f]))
  (define src (or summary owm))
  (define ring-st (owm-resolve-ring-state (or summary owm)))
  (define upg-adv
    (if (and (real? enemy-upgrade-advantage)
             (not (nan? enemy-upgrade-advantage))
             (not (infinite? enemy-upgrade-advantage)))
        (exact->inexact enemy-upgrade-advantage)
        0.0)) ; physics: neutral upgrade delta fallback
  (define posture (if (symbol? enemy-posture) enemy-posture 'MacroStandard))
  (define cached-sig-rec
    (and summary (hash-ref *owm-control-signals-memo-table* summary #f)))
  (cond
    [(not summary)
     (owm-control-signals
      1 1 1 #f #f #f #f
      0 0 0 0 0 0
      0 0
      0 0 0
      0 0 #f #f #f 0.0 #f #f
      0 0 0 0 0 #f #f 0 0 0
      upg-adv posture)]
    [(and (vector? cached-sig-rec)
          (eq? (vector-ref cached-sig-rec 0) ring-st)
          (= (vector-ref cached-sig-rec 1) upg-adv)
          (eq? (vector-ref cached-sig-rec 2) posture))
     (vector-ref cached-sig-rec 3)]
    [else
     (define conf-b (opponent-world-summary-confirmed-bases summary))
     (define est-b (max conf-b (owm-estimated-enemy-bases src)))
     (define conf-g (opponent-world-summary-confirmed-geysers summary))
     (define est-g (max conf-g (owm-estimated-enemy-gases src)))
     (define cal-prod-cnt
       (let ([pht (and (hash? ring-st) (hash-ref ring-st 'prod-counts #f))])
         (if (hash? pht)
             (max (opponent-world-summary-production-facility-count summary)
                  (for/sum ([v (in-hash-values pht)])
                    (if (exact-integer? v) (max 0 v) 0)))
             (opponent-world-summary-production-facility-count summary))))
     (define cal-bel-val
       (opponent-world-summary-believed-total-army-value summary))
     (define sig
       (owm-control-signals
        conf-b
        est-b
        (opponent-world-summary-happy-expected-bases summary)
        (and (opponent-world-summary-stopped-expanding? summary) #t)
        (and (opponent-world-summary-unscouted-expansion-ambiguity? summary) #t)
        (and (opponent-world-summary-confirmed-early-greed? summary) #t)
        (opponent-world-summary-urgent-scout-pad summary)
        conf-g
        est-g
        (owm-estimated-min-rate src)
        (owm-estimated-gas-rate src)
        (opponent-world-summary-cum-minerals-mined summary)
        (opponent-world-summary-cum-gas-mined summary)
        (opponent-world-summary-estimated-workers summary)
        (opponent-world-summary-workers-killed summary)
        cal-prod-cnt
        (owm-home-prod-count src)
        (opponent-world-summary-imminent-reachable-supply summary)
        (opponent-world-summary-unaccounted-minerals summary)
        (opponent-world-summary-unaccounted-gas summary)
        (and (opponent-world-summary-hidden-gas-tech-risk? summary) #t)
        (and (owm-enemy-1base-double-gas? src) #t)
        (and (owm-early-pool-latched? src) #t)
        (exact->inexact (owm-inferred-proxy-rush-floor src))
        (and (opponent-world-summary-requires-anti-air? summary) #t)
        (and (opponent-world-summary-requires-detection? summary) #t)
        (opponent-world-summary-known-army-supply summary)
        (opponent-world-summary-known-army-value summary)
        (opponent-world-summary-believed-total-army-supply summary)
        cal-bel-val
        (opponent-world-summary-enemy-siege-or-turtle-count summary)
        (and (opponent-world-summary-locust-wave-active? summary) #t)
        (and (opponent-world-summary-swarm-host-cooldown-window? summary) #t)
        (opponent-world-summary-active-summon-count summary)
        (opponent-world-summary-destroyed-min summary)
        (opponent-world-summary-destroyed-gas summary)
        upg-adv
        posture))
     (hash-set! owm-signals-summary-table sig summary)
     (when (hash? ring-st)
       (hash-set! owm-signals-ring-state-table sig ring-st))
     (hash-set! *owm-control-signals-memo-table* summary (vector ring-st upg-adv posture sig))
     sig]))

(define ENEMY-ARMED-AIR-COMBAT-SET
  (hasheq 'mutalisk #t 'corruptor #t 'brood-lord #t 'broodlord #t 'viper #t
          'phoenix #t 'oracle #t 'void-ray #t 'voidray #t 'carrier #t 'tempest #t 'mothership #t
          'viking #t 'viking-fighter #t 'banshee #t 'liberator #t 'liberator-ag #t
          'battlecruiser #t))

(define ENEMY-CAPITAL-AIR-COMBAT-SET
  (hasheq 'battlecruiser #t 'tempest #t 'carrier #t 'brood-lord #t 'broodlord #t 'mothership #t))

(define (owm-compute-air-shares sigs)
  (if (not sigs)
      (values 0.0 0.0) ; physics: zero air share on missing belief
      (let* ([ring-st (owm-resolve-ring-state sigs)]
             [sum (owm-resolve-summary sigs)]
             [cal-ht (owm-calibrated-unit-counts sigs)]
             [raw-ht
              (cond
                [sum (opponent-world-summary-known-unit-counts sum)]
                [(hash? sigs)
                 (if (hash? (hash-ref sigs 'units #f)) (hash-ref sigs 'units) sigs)]
                [else (hasheq)])]
             [bldg-ht
              (cond
                [(and (hash? ring-st) (hash? (hash-ref ring-st 'known-bldg-counts #f)))
                 (hash-ref ring-st 'known-bldg-counts)]
                [sum (opponent-world-summary-known-bldg-counts sum)]
                [(and (hash? sigs) (hash? (hash-ref sigs 'known-bldg-counts #f)))
                 (hash-ref sigs 'known-bldg-counts)]
                [else (hasheq)])]
             [prod-ht
              (if (and (hash? ring-st) (hash? (hash-ref ring-st 'prod-counts #f)))
                  (hash-ref ring-st 'prod-counts)
                  (hasheq))]
             [merged-syms
              (remove-duplicates
               (append (if (hash? cal-ht) (hash-keys cal-ht) '())
                       (if (hash? raw-ht) (hash-keys raw-ht) '())))]
             [cap-tech-seen?
              (for/or ([bs (in-list '(fusion-core fleet-beacon greater-spire))])
                (> (hash-ref bldg-ht bs 0) 0))] ; physics: capital-ship tech structure active
             [multi-air-prod?
              (or (>= (hash-ref prod-ht 'stargate 0) 2) ; pro-data: >= 2 Stargates air commitment
                  (and (>= (hash-ref prod-ht 'starport 0) 2) ; pro-data: >= 2 Starports + TechLab/Fusion air commitment
                       (or (> (hash-ref bldg-ht 'starport-techlab 0) 0) cap-tech-seen?)))]
             [air-tech-seen?
              (or cap-tech-seen?
                  multi-air-prod?
                  (for/or ([bs (in-list '(stargate spire starport-techlab))])
                    (> (hash-ref bldg-ht bs 0) 0)))])
        (define-values (tot-val air-val cap-val)
          (for/fold ([tv 0.0] [av 0.0] [cv 0.0]) ([ut (in-list merged-syms)])
            (cond
              [(or (not (symbol? ut))
                   (hash-has-key? WORKER-SYM-SET ut)
                   (hash-has-key? FREE-SUMMON-SET ut)
                   (hash-has-key? NONCOMBAT-UNIT-SET ut)
                   (hash-has-key? TOWNHALL-SYM-SET ut)
                   (hash-has-key? GEYSER-BLDG-SYM-SET ut))
               (values tv av cv)]
              [else
               (define c1 (if (hash? cal-ht) (hash-ref cal-ht ut 0) 0))
               (define c2 (if (hash? raw-ht) (hash-ref raw-ht ut 0) 0))
               (define cnt (exact->inexact (max 0
                                                (if (real? c1) (exact-round c1) 0)
                                                (if (real? c2) (exact-round c2) 0))))
               (if (<= cnt 0.0)
                   (values tv av cv)
                   (let* ([uval (* cnt (max 50.0 (+ (exact->inexact (max 0 (sc2-min-cost ut)))
                                                    (* 1.5 (exact->inexact (max 0 (sc2-gas-cost ut)))))))] ; physics: 1.0*M + 1.5*G combat value
                          [is-cap? (hash-has-key? ENEMY-CAPITAL-AIR-COMBAT-SET ut)]
                          [is-air? (or is-cap? (hash-has-key? ENEMY-ARMED-AIR-COMBAT-SET ut))])
                     (values (+ tv uval)
                             (if is-air? (+ av uval) av)
                             (if is-cap? (+ cv uval) cv))))])))
        (define unit-air-share (if (> tot-val 0.0) (/ air-val tot-val) 0.0)) ; physics: value fraction
        (define unit-cap-share (if (> tot-val 0.0) (/ cap-val tot-val) 0.0)) ; physics: value fraction
        (define cap-tech-floor
          (if cap-tech-seen?
              (min 0.40 (/ 350.0 (max 875.0 (+ tot-val 350.0)))) ; pro-data: scouted FusionCore/FleetBeacon/GreaterSpire prior
              0.0))
        (define air-tech-floor
          (cond
            [multi-air-prod? (min 0.38 (/ 320.0 (max 850.0 (+ tot-val 320.0))))] ; pro-data: >= 2 Stargate/Starport prior
            [air-tech-seen?  (min 0.30 (/ 240.0 (max 800.0 (+ tot-val 240.0))))] ; pro-data: single air tech prior
            [else 0.0]))
        (define fin-cap (max 0.0 (min 1.0 (max unit-cap-share cap-tech-floor)))) ; physics: [0,1] share clamp
        (define fin-air (max 0.0 (min 1.0 (max unit-air-share fin-cap air-tech-floor)))) ; physics: [0,1] share clamp
        (values fin-air fin-cap))))

;; Continuous `[0.0, 1.0]` share of enemy combat army value in armed air units
;; (accepts `owm-control-signals`, `opponent-world-model`, `opponent-world-summary`, `hash`, or `#f`).
(define (owm-signals-enemy-air-share sigs)
  (define-values (air-sh _cap-sh) (owm-compute-air-shares sigs))
  air-sh)

;; Continuous `[0.0, 1.0]` share of enemy combat army value in capital ships (`battlecruiser`,
;; `tempest`, `carrier`, `brood-lord`, `mothership` + scouted capital-ship tech beacons).
(define (owm-signals-capital-air-share sigs)
  (define-values (_air-sh cap-sh) (owm-compute-air-shares sigs))
  cap-sh)

;; Exported safe helper returning calibrated OWM enemy upgrades (`0.860 F1` zero-FP
;; kinematic speed upgrades + unit-tier inference + refutation). Returns `'()` on `#f`.
(define (owm-calibrated-upgrades sig-or-sum)
  (define ring-st (owm-resolve-ring-state sig-or-sum))
  (cond
    [(not sig-or-sum) '()]
    [(and (hash? ring-st) (list? (hash-ref ring-st 'owm-upgrades #f)))
     (hash-ref ring-st 'owm-upgrades)]
    [(opponent-world-model? sig-or-sum)
     (sort (set->list (opponent-world-model-observed-upgrades-set sig-or-sum)) symbol<?)]
    [else '()]))

;; Exported safe helper returning fog-retained calibrated enemy combat unit counts
;; (`(hasheq)` on `#f`).
(define (owm-calibrated-unit-counts sig-or-sum)
  (define ring-st (owm-resolve-ring-state sig-or-sum))
  (cond
    [(not sig-or-sum) (hasheq)]
    [(and (hash? ring-st) (hash? (hash-ref ring-st 'combat-unit-counts #f)))
     (hash-ref ring-st 'combat-unit-counts)]
    [(opponent-world-summary? sig-or-sum)
     (for/hasheq ([(ut cnt) (in-hash (opponent-world-summary-known-unit-counts sig-or-sum))]
                  #:when (and (exact-integer? cnt) (> cnt 0)
                              (not (hash-has-key? WORKER-SYM-SET ut))
                              (not (hash-has-key? FREE-SUMMON-SET ut))
                              (not (hash-has-key? TOWNHALL-SYM-SET ut))
                              (not (hash-has-key? GEYSER-BLDG-SYM-SET ut))))
       (values ut cnt))]
    [(opponent-world-model? sig-or-sum)
     (let ([ls (opponent-world-model-last-summary sig-or-sum)])
       (if ls (owm-calibrated-unit-counts ls) (hasheq)))]
    [else (hasheq)]))

;; Hybrid Idea #2 (Part 1): Shannon entropy in bits `H(p) = -sum_i p_i log2(p_i)`
;; over the 4 canonical hidden-tech branches (`air`, `stealth`, `aoe-siege`, `ground-std`).
;;   - Returns `0.0` on `#f`.
;;   - Low entropy (`~0.3..0.8` bits) when opponent mined ~0 gas OR when gas spend is
;;     already explained by scouted tech structures.
;;   - High entropy (`~1.4..2.0` bits) when opponent banks unaccounted gas / 1-base 2-gas
;;     with uncollapsed tech branches, triggering Scan / Hallucination / Overlord scouts.
(define (owm-tech-posterior-entropy sig-or-sum)
  (if (not sig-or-sum)
      0.0
      (let* ([ring-st (owm-resolve-ring-state sig-or-sum)]
             [bldg-ht
              (cond
                [(and (hash? ring-st) (hash? (hash-ref ring-st 'known-bldg-counts #f)))
                 (hash-ref ring-st 'known-bldg-counts)]
                [(opponent-world-summary? sig-or-sum)
                 (opponent-world-summary-known-bldg-counts sig-or-sum)]
                [(and (opponent-world-model? sig-or-sum)
                      (opponent-world-model-last-summary sig-or-sum))
                 (opponent-world-summary-known-bldg-counts
                  (opponent-world-model-last-summary sig-or-sum))]
                [else (hasheq)])]
             [has-any-bldg?
              (lambda (syms)
                (for/or ([s (in-list syms)])
                  (> (hash-ref bldg-ht s 0) 0)))]
             [unacc-g
              (exact->inexact
               (max 0
                    (cond
                      [(owm-control-signals? sig-or-sum)
                       (owm-control-signals-unaccounted-gas sig-or-sum)]
                      [(opponent-world-summary? sig-or-sum)
                       (opponent-world-summary-unaccounted-gas sig-or-sum)]
                      [(and (opponent-world-model? sig-or-sum)
                            (opponent-world-model-last-summary sig-or-sum))
                       (opponent-world-summary-unaccounted-gas
                        (opponent-world-model-last-summary sig-or-sum))]
                      [else 0])))]
             [est-g
              (max 0
                   (cond
                     [(owm-control-signals? sig-or-sum)
                      (max (owm-control-signals-confirmed-geysers sig-or-sum)
                           (owm-control-signals-estimated-geysers sig-or-sum))]
                     [(opponent-world-summary? sig-or-sum)
                      (max (opponent-world-summary-confirmed-geysers sig-or-sum)
                           (owm-estimated-enemy-gases sig-or-sum))]
                     [(opponent-world-model? sig-or-sum)
                      (owm-estimated-enemy-gases sig-or-sum)]
                     [else 0]))]
             [hidden-risk?
              (cond
                [(owm-control-signals? sig-or-sum)
                 (or (owm-control-signals-hidden-gas-tech-risk? sig-or-sum)
                     (owm-control-signals-enemy-1base-double-gas? sig-or-sum))]
                [(opponent-world-summary? sig-or-sum)
                 (or (opponent-world-summary-hidden-gas-tech-risk? sig-or-sum)
                     (owm-enemy-1base-double-gas? sig-or-sum))]
                [(opponent-world-model? sig-or-sum)
                 (owm-enemy-1base-double-gas? sig-or-sum)]
                [else #f])]
             [req-aa?
              (cond
                [(owm-control-signals? sig-or-sum) (owm-control-signals-requires-anti-air? sig-or-sum)]
                [(opponent-world-summary? sig-or-sum) (opponent-world-summary-requires-anti-air? sig-or-sum)]
                [else #f])]
             [req-det?
              (cond
                [(owm-control-signals? sig-or-sum) (owm-control-signals-requires-detection? sig-or-sum)]
                [(opponent-world-summary? sig-or-sum) (opponent-world-summary-requires-detection? sig-or-sum)]
                [else #f])]
             [air-seen?
              (or req-aa?
                  (has-any-bldg? '(stargate fleet-beacon starport starport-techlab fusion-core spire greater-spire)))]
             [stealth-seen?
              (or req-det?
                  (has-any-bldg? '(dark-shrine ghost-academy lurker-den lurker-den-mp)))]
             [aoe-seen?
              (has-any-bldg? '(robotics-facility robotics-bay templar-archive factory factory-techlab armory
                               baneling-nest roach-warren hydralisk-den infestation-pit ultralisk-cavern))]
             [seen-clades
              (+ (if air-seen? 1 0) (if stealth-seen? 1 0) (if aoe-seen? 1 0))]
             ;; Gas-feasibility weight for hidden tech branches (150G ~ 1 Stargate/Starport/DarkShrine/Lair)
             [mystery-boost
              (cond
                [(and (= est-g 0) (< unacc-g 50.0) (not hidden-risk?)) 0.04] ; physics: gasless opponent cannot fund tech clades
                [(and (> seen-clades 0) (< unacc-g 175.0) (not hidden-risk?)) 0.12]
                [else
                 (min 2.5 (+ (if hidden-risk? 0.90 0.15)
                             (/ unacc-g 200.0)
                             (* 0.18 (min 4 est-g))))])]
             [w-air     (+ (if air-seen? 4.5 0.05) mystery-boost)]
             [w-stealth (+ (if stealth-seen? 4.5 0.05) (* 0.90 mystery-boost))]
             [w-aoe     (+ (if aoe-seen? 4.5 0.10) (* 1.05 mystery-boost))]
             [w-std     (cond
                          [(and (= est-g 0) (< unacc-g 50.0) (= seen-clades 0)) 6.5]
                          [(= seen-clades 0) (+ 0.85 (* 0.35 mystery-boost))]
                          [else 0.35])]
             [ws (list w-air w-stealth w-aoe w-std)]
             [tot (apply + ws)]
             [inv-ln2 (/ 1.0 (log 2.0))])
        (if (<= tot 0.0)
            0.0
            (for/fold ([h 0.0]) ([w (in-list ws)])
              (define p (/ w tot))
              (if (> p 1e-9)
                  (- h (* p (log p) inv-ln2))
                  h))))))

;; Hybrid Idea #2 (Part 2): Pure downward L1 + L1.5 geometric offensive map-pin check.
;; `#t` iff:
;;   1. Zero enemy threats within 38.0t of our owned TownHalls (`not enemy-near-th-38?`),
;;   2. Mobile ally combat squad (`>= 8.0` supply) has supply-weighted centroid `< 42.0t`
;;      from the opponent's natural/front base, AND
;;   3. `ally-army-supply / max(1.0, owm-believed-army-supply) >= 0.85`.
(define (owm-offensive-map-pin? fp sig-or-sum
                                #:enemy-nat-x [kw-enx #f]
                                #:enemy-nat-y [kw-eny #f])
  (and (frame-perception? fp)
       (not (not sig-or-sum))
       (not (frame-perception-enemy-near-th-38? fp))
       (let* ([ally-sup (fp-ally-army-supply fp)]
              [bel-sup
               (exact->inexact
                (max 0
                     (cond
                       [(owm-control-signals? sig-or-sum)
                        (owm-control-signals-believed-army-supply sig-or-sum)]
                       [(opponent-world-summary? sig-or-sum)
                        (opponent-world-summary-believed-total-army-supply sig-or-sum)]
                       [(and (opponent-world-model? sig-or-sum)
                             (opponent-world-model-last-summary sig-or-sum))
                        (opponent-world-summary-believed-total-army-supply
                         (opponent-world-model-last-summary sig-or-sum))]
                       [else 0])))]
              [ring-st (owm-resolve-ring-state sig-or-sum)]
              [en-pt
               (cond
                 [(and (real? kw-enx) (real? kw-eny))
                  (cons (exact->inexact kw-enx) (exact->inexact kw-eny))]
                 [(and (hash? ring-st) (pair? (hash-ref ring-st 'enemy-nat-pt #f)))
                  (hash-ref ring-st 'enemy-nat-pt)]
                 [(and (opponent-world-model? sig-or-sum)
                       (>= (length (opponent-world-model-pads sig-or-sum)) 2))
                  (define np (second (opponent-world-model-pads sig-or-sum)))
                  (cons (exact->inexact (pad-belief-entry-x np))
                        (exact->inexact (pad-belief-entry-y np)))]
                 [(and (owm-control-signals? sig-or-sum)
                       (pair? (owm-control-signals-urgent-scout-pad sig-or-sum)))
                  (owm-control-signals-urgent-scout-pad sig-or-sum)]
                 [(and (opponent-world-summary? sig-or-sum)
                       (pair? (opponent-world-summary-urgent-scout-pad sig-or-sum)))
                  (opponent-world-summary-urgent-scout-pad sig-or-sum)]
                 [else #f])])
         (and (fl>= ally-sup 8.0) ; physics: >= 8 supply squad required to pin opponent
              (fl>= (/ ally-sup (max 1.0 bel-sup)) 0.85)
              (pair? en-pt)
              (let-values ([(cx cy cnt) (fp-ally-combat-centroid fp)])
                (and (> cnt 0)
                     (< (dist2 cx cy (car en-pt) (cdr en-pt)) 1764.0))))))) ; physics: 42.0t^2 enemy-natural pin radius

;; Posterior scenario weights over opponent strategic buckets (`lib/pro-corpus-data.rkt`).
(define (owm-scenario-weights sig-or-sum [our-race #f])
  (if (not sig-or-sum)
      '()
      (let* ([ring-st (owm-resolve-ring-state sig-or-sum)]
             [sum (cond
                    [(opponent-world-summary? sig-or-sum) sig-or-sum]
                    [(opponent-world-model? sig-or-sum) (opponent-world-model-last-summary sig-or-sum)]
                    [else #f])]
             [erace
              (cond
                [sum (opponent-world-summary-enemy-race sum)]
                [(opponent-world-model? sig-or-sum) (opponent-world-model-enemy-race sig-or-sum)]
                [(and (hash? ring-st) (symbol? (hash-ref ring-st 'enemy-race #f))) (hash-ref ring-st 'enemy-race)]
                [else 'Unknown])]
             [fr
              (max 0
                   (cond
                     [sum (opponent-world-summary-frame sum)]
                     [(opponent-world-model? sig-or-sum) (opponent-world-model-last-frame sig-or-sum)]
                     [(and (hash? ring-st) (exact-integer? (hash-ref ring-st 'frame #f))) (hash-ref ring-st 'frame)]
                     [else 0]))]
             [sec (/ (exact->inexact fr) 22.4)]
             [conf-b
              (max 1
                   (cond
                     [(owm-control-signals? sig-or-sum) (owm-control-signals-confirmed-bases sig-or-sum)]
                     [sum (opponent-world-summary-confirmed-bases sum)]
                     [else (owm-estimated-enemy-bases sig-or-sum)]))]
             [conf-g
              (max 0
                   (cond
                     [(owm-control-signals? sig-or-sum) (owm-control-signals-confirmed-geysers sig-or-sum)]
                     [sum (opponent-world-summary-confirmed-geysers sum)]
                     [else (owm-estimated-enemy-gases sig-or-sum)]))]
             [bldg-ht
              (cond
                [(and (hash? ring-st) (hash? (hash-ref ring-st 'known-bldg-counts #f)))
                 (hash-ref ring-st 'known-bldg-counts)]
                [sum (opponent-world-summary-known-bldg-counts sum)]
                [else (hasheq)])]
             [tech-syms
              (if (hash? bldg-ht)
                  (for/list ([(k v) (in-hash bldg-ht)]
                             #:when (and (symbol? k) (real? v) (> v 0)))
                    k)
                  '())]
             [rush-p
              (cond
                [(owm-control-signals? sig-or-sum)
                 (owm-control-signals-inferred-proxy-rush-floor sig-or-sum)]
                [else (owm-inferred-proxy-rush-floor sig-or-sum)])]
             [eff-our
              (if (memq our-race '(Protoss Terran Zerg))
                  our-race
                  (if (memq erace '(Protoss Terran Zerg)) erace 'Terran))])
        (if (memq erace '(Protoss Terran Zerg))
            (infer-owm-scenario-weights eff-our erace sec conf-b conf-g tech-syms (fl>= (exact->inexact rush-p) 0.45))
            '()))))

;; Scenario-band anomaly classification (`'allin-base-deficit | 'greedy-fast-expand | 'within-band`).
(define (owm-scenario-anomaly sig-or-sum [our-race #f])
  (if (not sig-or-sum)
      'within-band
      (let* ([ring-st (owm-resolve-ring-state sig-or-sum)]
             [sum (cond
                    [(opponent-world-summary? sig-or-sum) sig-or-sum]
                    [(opponent-world-model? sig-or-sum) (opponent-world-model-last-summary sig-or-sum)]
                    [else #f])]
             [erace
              (cond
                [sum (opponent-world-summary-enemy-race sum)]
                [(opponent-world-model? sig-or-sum) (opponent-world-model-enemy-race sig-or-sum)]
                [(and (hash? ring-st) (symbol? (hash-ref ring-st 'enemy-race #f))) (hash-ref ring-st 'enemy-race)]
                [else 'Unknown])]
             [eff-our
              (if (memq our-race '(Protoss Terran Zerg))
                  our-race
                  (if (memq erace '(Protoss Terran Zerg)) erace 'Terran))]
             [fr
              (max 0
                   (cond
                     [sum (opponent-world-summary-frame sum)]
                     [(opponent-world-model? sig-or-sum) (opponent-world-model-last-frame sig-or-sum)]
                     [(and (hash? ring-st) (exact-integer? (hash-ref ring-st 'frame #f))) (hash-ref ring-st 'frame)]
                     [else 0]))]
             [obs-b
              (max 1
                   (cond
                     [(owm-control-signals? sig-or-sum) (owm-control-signals-confirmed-bases sig-or-sum)]
                     [sum (opponent-world-summary-confirmed-bases sum)]
                     [else (owm-estimated-enemy-bases sig-or-sum)]))]
             [obs-sup
              (exact->inexact
               (max 0
                    (cond
                      [(owm-control-signals? sig-or-sum) (owm-control-signals-believed-army-supply sig-or-sum)]
                      [sum (opponent-world-summary-believed-total-army-supply sum)]
                      [else 0])))])
        (if (memq erace '(Protoss Terran Zerg))
            (let ([mu (pro-scenario-matchup-key erace eff-our)]
                  [ws (owm-scenario-weights sig-or-sum eff-our)])
              (owm-detect-scenario-anomaly mu ws (/ (exact->inexact fr) 22.4) obs-b obs-sup))
            'within-band))))

;; =============================================================================
;; Phase-2 Regime Commitment, Economic-Horizon Asymmetry & Orthogonal T3 Punish
;; =============================================================================

;; Committed opponent/response scenario regime from OWM belief (`'macro-3base`,
;; `'tech-harass-expand`, `'two-base-timing`, `'one-base-pressure-or-cheese`,
;; or `'defensive-anti-allin`), snapping cleanly to MAP macro/tech once `threat-covered?` is `#t`.
(define (owm-committed-scenario-regime belief
                                       #:threat-covered? [threat-covered? #t]
                                       #:our-race [our-race #f]
                                       #:pressure-prob-thresh [thresh 0.35]) ; pro-data: 35% credible pressure lock threshold
  (cond
    [(not belief) 'macro-3base]
    [(and (list? belief) (pair? belief) (pair? (car belief)))
     (define-values (reg _pp)
       (select-committed-scenario-regime belief
                                         #:threat-covered? threat-covered?
                                         #:pressure-prob-thresh thresh))
     reg]
    [else
     (define sum
       (cond
         [(opponent-world-summary? belief) belief]
         [(opponent-world-model? belief) (opponent-world-model-last-summary belief)]
         [else #f]))
     (define base-ws (owm-scenario-weights belief our-race))
     (define stopped?
       (cond
         [(owm-control-signals? belief)
          (or (owm-control-signals-stopped-expanding? belief)
              (owm-control-signals-early-pool-latched? belief)
              (owm-control-signals-enemy-1base-double-gas? belief))]
         [sum
          (or (opponent-world-summary-stopped-expanding? sum)
              (opponent-world-summary-early-worker-rush-active? sum)
              (owm-early-pool-latched? sum)
              (owm-enemy-1base-double-gas? sum))]
         [(hash? belief)
          (and (hash-ref belief 'stopped-expanding? #f) #t)]
         [else #f]))
     (define est-b
       (max 1
            (cond
              [(owm-control-signals? belief) (owm-control-signals-estimated-bases belief)]
              [sum (max (opponent-world-summary-confirmed-bases sum)
                        (owm-estimated-enemy-bases sum))]
              [(opponent-world-model? belief) (owm-estimated-enemy-bases belief)]
              [(hash? belief) (hash-ref belief 'estimated-bases (hash-ref belief 'confirmed-bases 1))]
              [else 1])))
     (define adj-ws
       (if stopped?
           (let ([boost-sc (if (<= est-b 1) 'one-base-pressure-or-cheese 'two-base-timing)])
             (if (pair? base-ws)
                 (cons (cons boost-sc 0.55) base-ws) ; pro-data: stopped-expanding confirmation boost
                 (list (cons boost-sc 0.65) (cons 'macro-3base 0.35))))
           base-ws))
     (define-values (reg _pp)
       (select-committed-scenario-regime adj-ws
                                         #:threat-covered? threat-covered?
                                         #:pressure-prob-thresh thresh))
     reg]))

;; Estimate opponent's remaining extractable base value (`rem_minerals + 2.0 * rem_gas`)
;; from OWM active/estimated bases, geysers, and cumulative/elapsed mining depletion.
(define (owm-enemy-remaining-mining-value belief #:frame [frame 0])
  (if (not belief)
      4000.0 ; pro-data: neutral midgame fallback matches default ally-rem=4000.0 (1.0 ratio)
      (let* ([ring-st (owm-resolve-ring-state belief)]
             [sum
              (cond
                [(opponent-world-summary? belief) belief]
                [(opponent-world-model? belief) (opponent-world-model-last-summary belief)]
                [else #f])]
             [b-frame
              (max 0
                   (cond
                     [sum (opponent-world-summary-frame sum)]
                     [(opponent-world-model? belief) (opponent-world-model-last-frame belief)]
                     [(and (hash? ring-st) (exact-integer? (hash-ref ring-st 'frame #f)))
                      (hash-ref ring-st 'frame)]
                     [(and (hash? belief) (real? (hash-ref belief 'frame #f)))
                      (inexact->exact (round (hash-ref belief 'frame)))]
                     [else 0]))]
             [arg-frame (if (and (real? frame) (> frame 0)) (inexact->exact (round frame)) 0)]
             [eff-frame (if (> arg-frame 0) arg-frame b-frame)]
             [eff-sec (/ (exact->inexact (max 0 eff-frame)) 22.4)] ; physics: 22.4 Faster loops/sec
             [b-sec (/ (exact->inexact (max 0 b-frame)) 22.4)]
             [est-b
              (max 1
                   (cond
                     [(owm-control-signals? belief)
                      (max (owm-control-signals-confirmed-bases belief)
                           (owm-control-signals-estimated-bases belief))]
                     [sum
                      (max (opponent-world-summary-confirmed-bases sum)
                           (owm-estimated-enemy-bases sum))]
                     [(opponent-world-model? belief)
                      (owm-estimated-enemy-bases belief)]
                     [(hash? belief)
                      (max 1 (inexact->exact (round (hash-ref belief 'estimated-bases
                                                              (hash-ref belief 'confirmed-bases 1)))))]
                     [else 1]))]
             [raw-g
              (max 0
                   (cond
                     [(owm-control-signals? belief)
                      (max (owm-control-signals-confirmed-geysers belief)
                           (owm-control-signals-estimated-geysers belief))]
                     [sum
                      (max (opponent-world-summary-confirmed-geysers sum)
                           (owm-estimated-enemy-gases sum))]
                     [(opponent-world-model? belief)
                      (owm-estimated-enemy-gases belief)]
                     [(hash? belief)
                      (inexact->exact (round (hash-ref belief 'estimated-gases
                                                       (hash-ref belief 'confirmed-gases 0))))]
                     [else 0]))]
             [eff-g
              (if (> raw-g 0)
                  raw-g
                  (if (>= eff-sec 90.0) ; pro-data: standard macro geyser uptake after 1:30
                      (min (* 2 est-b) (max 1 (inexact->exact (round (* 1.5 est-b)))))
                      0))]
             [cum-m
              (max 0
                   (cond
                     [(owm-control-signals? belief) (owm-control-signals-cum-minerals-mined belief)]
                     [sum (opponent-world-summary-cum-minerals-mined sum)]
                     [(hash? belief) (hash-ref belief 'cum-min (hash-ref belief 'cum-minerals-mined 0))]
                     [else 0]))]
             [cum-g
              (max 0
                   (cond
                     [(owm-control-signals? belief) (owm-control-signals-cum-gas-mined belief)]
                     [sum (opponent-world-summary-cum-gas-mined sum)]
                     [(hash? belief) (hash-ref belief 'cum-gas (hash-ref belief 'cum-gas-mined 0))]
                     [else 0]))]
             [min-rate-pm
              (max 0
                   (cond
                     [(owm-control-signals? belief) (owm-control-signals-est-min-rate belief)]
                     [sum (owm-estimated-min-rate sum)]
                     [(opponent-world-model? belief) (owm-estimated-min-rate belief)]
                     [(hash? belief) (hash-ref belief 'est-min-rate 0)]
                     [else 0]))]
             [gas-rate-pm
              (max 0
                   (cond
                     [(owm-control-signals? belief) (owm-control-signals-est-gas-rate belief)]
                     [sum (owm-estimated-gas-rate sum)]
                     [(opponent-world-model? belief) (owm-estimated-gas-rate belief)]
                     [(hash? belief) (hash-ref belief 'est-gas-rate 0)]
                     [else 0]))]
             [mined-m0 (max 0.0 (- (exact->inexact cum-m) 50.0))] ; physics: 50M starting bank not mined from patches
             [mined-g0 (max 0.0 (exact->inexact cum-g))]
             [eff-sat-b (min 3.5 (exact->inexact est-b))] ; physics: ~70 worker cap saturates <= 3.5 mineral lines
             [extra-m
              (cond
                [(and (<= cum-m 50) (> eff-sec 5.0))
                 (if (<= eff-sec 90.0)
                     (* 10.5 (- eff-sec 5.0)) ; physics: opening 12->20 worker mineral harvest ramp
                     (+ 892.5 (* 13.5 eff-sat-b (- eff-sec 90.0))))] ; physics: ~13.5 M/sec per saturated LotV base
                [(> eff-sec b-sec)
                 (define dt (- eff-sec b-sec))
                 (if (> min-rate-pm 0)
                     (* (/ (exact->inexact min-rate-pm) 60.0) dt)
                     (* 13.5 eff-sat-b dt))]
                [else 0.0])]
             [extra-g
              (cond
                [(and (<= cum-g 0) (> eff-g 0) (> eff-sec 60.0))
                 (* 2.5 (exact->inexact (min 6 eff-g)) (- eff-sec 60.0))] ; physics: ~2.5 G/sec per active LotV geyser
                [(and (> eff-sec b-sec) (> eff-g 0))
                 (define dt (- eff-sec b-sec))
                 (if (> gas-rate-pm 0)
                     (* (/ (exact->inexact gas-rate-pm) 60.0) dt)
                     (* 2.5 (exact->inexact (min 6 eff-g)) dt))]
                [else 0.0])]
             [rem-min (max 0.0 (- (* 10800.0 (exact->inexact est-b)) (+ mined-m0 extra-m)))] ; physics: 10800M per LotV base
             [rem-gas (max 0.0 (- (* 2250.0 (exact->inexact eff-g)) (+ mined-g0 extra-g)))]) ; physics: 2250G per LotV geyser
        (+ rem-min (* 2.0 rem-gas)))))

;; Split-map economic-horizon asymmetry ratio:
;; `(ally_rem + ally_min + 2*ally_gas) / max(500.0, enemy_rem + est_enemy_bank)`.
(define (owm-economic-horizon-ratio belief
                                    #:ally-remaining-mining-val [ally-rem 4000.0]
                                    #:ally-minerals [ally-min 0.0]
                                    #:ally-gas [ally-gas 0.0]
                                    #:frame [frame 0])
  (define ally-tot
    (+ (max 0.0 (exact->inexact ally-rem))
       (max 0.0 (exact->inexact ally-min))
       (* 2.0 (max 0.0 (exact->inexact ally-gas)))))
  (define enemy-rem (owm-enemy-remaining-mining-value belief #:frame frame))
  (define sum
    (cond
      [(opponent-world-summary? belief) belief]
      [(opponent-world-model? belief) (opponent-world-model-last-summary belief)]
      [else #f]))
  (define est-enemy-bank
    (cond
      [(not belief) 0.0]
      [(and (hash? belief)
            (or (real? (hash-ref belief 'enemy-minerals #f))
                (real? (hash-ref belief 'enemy-gas #f))))
       (+ (max 0.0 (exact->inexact (hash-ref belief 'enemy-minerals 0.0)))
          (* 2.0 (max 0.0 (exact->inexact (hash-ref belief 'enemy-gas 0.0)))))]
      [else
       (define unacc-m
         (max 0.0
              (exact->inexact
               (cond
                 [(owm-control-signals? belief) (owm-control-signals-unaccounted-minerals belief)]
                 [sum (opponent-world-summary-unaccounted-minerals sum)]
                 [(hash? belief) (hash-ref belief 'unseen-min (hash-ref belief 'unaccounted-minerals 0))]
                 [else 0]))))
       (define unacc-g
         (max 0.0
              (exact->inexact
               (cond
                 [(owm-control-signals? belief) (owm-control-signals-unaccounted-gas belief)]
                 [sum (opponent-world-summary-unaccounted-gas sum)]
                 [(hash? belief) (hash-ref belief 'unseen-gas (hash-ref belief 'unaccounted-gas 0))]
                 [else 0]))))
       (define known-val
         (max 0.0
              (exact->inexact
               (cond
                 [(owm-control-signals? belief) (owm-control-signals-known-army-value belief)]
                 [sum (opponent-world-summary-known-army-value sum)]
                 [(hash? belief) (hash-ref belief 'known-army-val 0)]
                 [else 0]))))
       (define bel-val
         (max 0.0
              (exact->inexact
               (cond
                 [(owm-control-signals? belief) (owm-control-signals-believed-army-value belief)]
                 [sum (opponent-world-summary-believed-total-army-value sum)]
                 [(hash? belief) (hash-ref belief 'believed-army-val 0)]
                 [else 0]))))
       (define unacc-val (+ unacc-m (* 2.0 unacc-g)))
       (define unseen-army (max 0.0 (- bel-val known-val)))
       (max 0.0 (min 8000.0 (max (* 0.25 unacc-val) (- unacc-val unseen-army))))])) ; pro-data: unspent enemy bank cap
  (/ ally-tot (max 500.0 (+ enemy-rem est-enemy-bank)))) ; physics: 500.0 resource denominator floor

;; Recommend orthogonal Tier-3 tech switch when opponent heavily over-stacks one counter axis:
;;   - `'orthogonal-ground-t3` vs pure anti-air fighters (`>= 6` Vikings / `>= 6` Corruptors / `>= 8` Phoenixes / `>= 4` Thors)
;;     ONLY when enemy is NOT fielding anti-ground flying capital/beam ships (`tempest`, `carrier`, `battlecruiser`, `void-ray`, `brood-lord`)!
;;   - `'orthogonal-air-t3` vs stacked anti-ground siege (`>= 5` Immortals / `>= 5` Siege Tanks / `>= 5` Lurkers / `>= 4` Colossi / `>= 4` Disruptors)
;;   - `#f` when balanced or when flying capital ships are active.
(define (owm-anti-counter-t3-recommendation belief [our-race #f])
  (define _unused-race our-race)
  (if (not belief)
      #f
      (let* ([cal-ht (owm-calibrated-unit-counts belief)]
             [raw-ht
              (cond
                [(opponent-world-summary? belief)
                 (opponent-world-summary-known-unit-counts belief)]
                [(and (opponent-world-model? belief)
                      (opponent-world-model-last-summary belief))
                 (opponent-world-summary-known-unit-counts
                  (opponent-world-model-last-summary belief))]
                [(hash? belief)
                 (if (hash? (hash-ref belief 'units #f))
                     (hash-ref belief 'units)
                     belief)]
                [else (hasheq)])]
             [cnt
              (lambda (sym)
                (define v1 (if (hash? cal-ht) (hash-ref cal-ht sym 0) 0))
                (define v2 (if (hash? raw-ht) (hash-ref raw-ht sym 0) 0))
                (exact->inexact
                 (max 0
                      (if (real? v1) (inexact->exact (round v1)) 0)
                      (if (real? v2) (inexact->exact (round v2)) 0))))]
             [vikings (+ (cnt 'viking) (cnt 'viking-fighter) (cnt 'viking-assault))]
             [corruptors (cnt 'corruptor)]
             [phoenixes (cnt 'phoenix)]
             [thors (+ (cnt 'thor) (cnt 'thor-ap))]
             [flying-cap-or-ag-ships
              (+ (cnt 'tempest)
                 (cnt 'carrier)
                 (cnt 'battlecruiser)
                 (cnt 'void-ray)
                 (cnt 'voidray)
                 (cnt 'brood-lord)
                 (cnt 'broodlord))]
             [immortals (cnt 'immortal)]
             [tanks (+ (cnt 'siege-tank) (cnt 'siege-tank-sieged))]
             [lurkers (+ (cnt 'lurker) (cnt 'lurker-mp) (cnt 'lurker-burrowed) (cnt 'lurker-mp-burrowed))]
             [colossi (cnt 'colossus)]
             [disruptors (+ (cnt 'disruptor) (cnt 'disruptor-phased))]
             ;; Normalized counter-stacking scores (1.0 = heavy single-axis counter threshold).
             ;; Flying capital/beam ships (`tempest`, `carrier`, `battlecruiser`, `void-ray`, `brood-lord`)
             ;; NEVER increment `aa-score` and block `'orthogonal-ground-t3` so ground-only T3 is never recommended into them!
             [aa-score
              (+ (/ vikings 6.0)     ; pro-data: >= 6 Vikings heavy AA stack
                 (/ corruptors 6.0)  ; pro-data: >= 6 Corruptors heavy AA stack
                 (/ phoenixes 8.0)   ; pro-data: >= 8 Phoenixes heavy AA stack
                 (/ thors 4.0))]     ; pro-data: >= 4 Thors heavy AA stack
             [ag-score
              (+ (/ immortals 5.0)   ; pro-data: >= 5 Immortals heavy anti-ground stack
                 (/ tanks 5.0)       ; pro-data: >= 5 Siege Tanks heavy anti-ground stack
                 (/ lurkers 5.0)     ; pro-data: >= 5 Lurkers heavy anti-ground stack
                 (/ colossi 4.0)     ; pro-data: >= 4 Colossi heavy anti-ground stack
                 (/ disruptors 4.0))]) ; pro-data: >= 4 Disruptors heavy anti-ground stack
        (cond
          [(and (< flying-cap-or-ag-ships 1.0) ; physics: never switch to 0-AA ground T3 vs flying capital/beam ships
                (>= aa-score 1.0) ; pro-data: >= 1.0 heavy AA stack threshold
                (>= aa-score (* 1.25 ag-score))) ; governor-param: 1.25x axis dominance margin
           'orthogonal-ground-t3]
          [(and (>= ag-score 1.0) ; pro-data: >= 1.0 heavy anti-ground stack threshold
                (>= ag-score (* 1.25 aa-score))) ; governor-param: 1.25x axis dominance margin
           'orthogonal-air-t3]
          [else #f]))))

;; =============================================================================
;; Continuous Epistemic Fog Uncertainty, Upper-Quantile Tail & Capital/Siege Envelope
;; =============================================================================

;; Returns `#t` when real Stargate/Phoenix activity has been physically verified
;; (`stargate`/`fleet-beacon` observed, >= 2 simultaneous Phoenixes, other Stargate flyers,
;; `GravitonBeam` buff, or direct Phoenix air-weapon damage).
(define (owm-real-phoenix-verified? belief)
  (cond
    [(not belief) #f]
    [else
     (define ring-st (owm-resolve-ring-state belief))
     (cond
       [(and (hash? ring-st) (hash-has-key? ring-st 'real-phoenix-verified?))
        (and (hash-ref ring-st 'real-phoenix-verified? #f) #t)]
       [(hash? belief)
        (and (hash-ref belief 'real-phoenix-verified? #f) #t)]
       [else #f])]))

;; Returns seconds elapsed since enemy home/production infrastructure was directly scouted.
(define (owm-enemy-production-staleness-sec belief [cur-frame #f])
  (cond
    [(not belief) 0.0]
    [else
     (define ring-st (owm-resolve-ring-state belief))
     (cond
       [(and (hash? ring-st) (real? (hash-ref ring-st 'dt-prod-stale-sec #f)))
        (max 0.0 (exact->inexact (hash-ref ring-st 'dt-prod-stale-sec)))]
       [(and (hash? belief)
             (real? (hash-ref belief 'enemy-prod-staleness-sec
                              (hash-ref belief 'dt-prod-stale-sec #f))))
        (max 0.0 (exact->inexact
                  (hash-ref belief 'enemy-prod-staleness-sec
                            (hash-ref belief 'dt-prod-stale-sec 0.0))))]
       [(and (opponent-world-model? belief) (real? cur-frame))
        (define last-b
          (for/fold ([best -9999]) ([rec (in-hash-values (opponent-world-model-known-bldgs belief))])
            (max best (tracked-enemy-bldg-last-seen-frame rec))))
        (if (>= last-b 0)
            (/ (exact->inexact (max 0 (- (exact-round cur-frame) last-b))) 22.4) ; physics: 22.4 Faster fps
            (/ (exact->inexact (max 0 (exact-round cur-frame))) 22.4))]
       [else 0.0])]))

;; Continuous epistemic fog uncertainty `sigma_fog` in `[0.0, 1.0]` derived from:
;;   - unseen army fraction `(believed_val - known_val) / max(400.0, believed_val)`
;;   - unaccounted resource bank pressure `(unacc_m + 2.0 * unacc_g) / 3000.0`
;;   - normalized fog staleness `[0.0, 1.0]`
;;   - normalized tech posterior entropy `entropy / 1.609` (`ln(5)`)
;;   - unscouted expansion pad ambiguity
(define (owm-epistemic-fog-uncertainty belief #:fog-staleness [fog-staleness 0.20]) ; governor-param: 0.20 neutral fog-staleness prior
  (define fs
    (let ([v (if (real? fog-staleness) (exact->inexact fog-staleness) 0.20)]) ; governor-param: 0.20 fallback staleness
      (if (or (nan? v) (infinite? v)) 0.20 (max 0.0 (min 1.0 v))))) ; physics: [0, 1] probability clamp
  (if (not belief)
      (* 0.35 fs) ; governor-param: minimal staleness-only uncertainty without OWM
      (let* ([sum
              (cond
                [(opponent-world-summary? belief) belief]
                [(opponent-world-model? belief) (opponent-world-model-last-summary belief)]
                [else #f])]
             [known-val
              (max 0.0
                   (exact->inexact
                    (cond
                      [(owm-control-signals? belief) (owm-control-signals-known-army-value belief)]
                      [sum (opponent-world-summary-known-army-value sum)]
                      [(hash? belief) (hash-ref belief 'known-army-val 0)]
                      [else 0])))]
             [bel-val
              (max known-val
                   (exact->inexact
                    (cond
                      [(owm-control-signals? belief) (owm-control-signals-believed-army-value belief)]
                      [sum (opponent-world-summary-believed-total-army-value sum)]
                      [(hash? belief) (hash-ref belief 'believed-army-val 0)]
                      [else 0])))]
             [unacc-m
              (max 0.0
                   (exact->inexact
                    (cond
                      [(owm-control-signals? belief) (owm-control-signals-unaccounted-minerals belief)]
                      [sum (opponent-world-summary-unaccounted-minerals sum)]
                      [(hash? belief) (hash-ref belief 'unaccounted-minerals (hash-ref belief 'unseen-min 0))]
                      [else 0])))]
             [unacc-g
              (max 0.0
                   (exact->inexact
                    (cond
                      [(owm-control-signals? belief) (owm-control-signals-unaccounted-gas belief)]
                      [sum (opponent-world-summary-unaccounted-gas sum)]
                      [(hash? belief) (hash-ref belief 'unaccounted-gas (hash-ref belief 'unseen-gas 0))]
                      [else 0])))]
             [exp-ambig?
              (cond
                [(owm-control-signals? belief) (owm-control-signals-unscouted-expansion-ambiguity? belief)]
                [sum (opponent-world-summary-unscouted-expansion-ambiguity? sum)]
                [(hash? belief) (and (hash-ref belief 'unscouted-expansion-ambiguity? #f) #t)]
                [else #f])]
             [tech-ent (max 0.0 (exact->inexact (owm-tech-posterior-entropy belief)))]
             [u-army (max 0.0 (min 1.0 (/ (- bel-val known-val) (max 400.0 bel-val))))] ; physics: 400.0 early-squad value denominator floor
             [u-bank (max 0.0 (min 1.0 (/ (+ unacc-m (* 2.0 unacc-g)) 3000.0)))] ; pro-data: 3000.0 unaccounted bank saturation scale
             [u-tech (max 0.0 (min 1.0 (/ tech-ent 1.6094)))] ; physics: ln(5) = 1.6094 maximum 5-branch tech entropy
             [u-exp  (if exp-ambig? 0.16 0.0)]) ; governor-param: +0.16 epistemic shift under hidden expansion ambiguity
        (max 0.0
             (min 1.0 ; physics: [0, 1] unit epistemic uncertainty interval
                  (+ (* 0.45 u-army) ; governor-param: 0.45 unseen army share weight
                     (* 0.20 u-bank) ; governor-param: 0.20 unaccounted bank weight
                     (* 0.20 fs)     ; governor-param: 0.20 fog staleness weight
                     (* 0.15 u-tech) ; governor-param: 0.15 tech posterior entropy weight
                     u-exp))))))

;; Exported safe accessor returning the latest causal `owm-state-prediction` struct
;; (`lib/neural/owm-state-net.rkt`) attached to `belief`, or `#f` when unavailable.
(define (owm-learned-state-prediction belief)
  (cond
    [(not belief) #f]
    [(owm-state-prediction? belief) belief]
    [else
     (define ring-st (owm-resolve-ring-state belief))
     (define p
       (cond
         [(and (hash? ring-st) (owm-state-prediction? (hash-ref ring-st 'owm-state-pred #f)))
          (hash-ref ring-st 'owm-state-pred)]
         [(and (hash? belief) (owm-state-prediction? (hash-ref belief 'owm-state-pred #f)))
          (hash-ref belief 'owm-state-pred)]
         [else #f]))
     p]))

;; Upper-quantile enemy army value `V_upper` for downside tail / CVaR combat rollouts,
;; smoothly modulated by epistemic uncertainty `sigma_fog`, neural risk weight `lambda_risk`,
;; and `owm-state-prediction-army-val-p80` when `net-blend > 0`.
(define (owm-upper-quantile-fog-army-value belief
                                           #:sigma-fog [sigma-fog #f]
                                           #:risk-weight [risk-weight 0.50] ; governor-param: 0.50 neutral risk weight
                                           #:fog-staleness [fog-staleness 0.20]) ; governor-param: 0.20 neutral staleness prior
  (define lam
    (let ([v (if (real? risk-weight) (exact->inexact risk-weight) 0.50)]) ; governor-param: 0.50 fallback risk weight
      (if (or (nan? v) (infinite? v)) 0.50 (max 0.0 (min 1.0 v))))) ; physics: [0, 1] convex risk-aversion weight
  (if (not belief)
      0.0
      (let* ([ring-st (owm-resolve-ring-state belief)]
             [sum
              (cond
                [(opponent-world-summary? belief) belief]
                [(opponent-world-model? belief) (opponent-world-model-last-summary belief)]
                [else #f])]
             [known-val
              (max 0.0
                   (exact->inexact
                    (cond
                      [(owm-control-signals? belief) (owm-control-signals-known-army-value belief)]
                      [sum (opponent-world-summary-known-army-value sum)]
                      [(hash? belief) (hash-ref belief 'known-army-val 0)]
                      [else 0])))]
             [bel-val
              (max known-val
                   (exact->inexact
                    (cond
                      [(owm-control-signals? belief) (owm-control-signals-believed-army-value belief)]
                      [sum (opponent-world-summary-believed-total-army-value sum)]
                      [(hash? belief) (hash-ref belief 'believed-army-val 0)]
                      [else 0])))]
             [unacc-m
              (max 0.0
                   (exact->inexact
                    (cond
                      [(owm-control-signals? belief) (owm-control-signals-unaccounted-minerals belief)]
                      [sum (opponent-world-summary-unaccounted-minerals sum)]
                      [(hash? belief) (hash-ref belief 'unaccounted-minerals (hash-ref belief 'unseen-min 0))]
                      [else 0])))]
             [unacc-g
              (max 0.0
                   (exact->inexact
                    (cond
                      [(owm-control-signals? belief) (owm-control-signals-unaccounted-gas belief)]
                      [sum (opponent-world-summary-unaccounted-gas sum)]
                      [(hash? belief) (hash-ref belief 'unaccounted-gas (hash-ref belief 'unseen-gas 0))]
                      [else 0])))]
             [eff-sig
              (if (real? sigma-fog)
                  (max 0.0 (min 1.0 (exact->inexact sigma-fog))) ; physics: [0, 1] sigma clamp
                  (owm-epistemic-fog-uncertainty belief #:fog-staleness fog-staleness))]
             [unseen-val (max 0.0 (- bel-val known-val))]
             [unacc-tot (min 2400.0 (+ unacc-m (* 2.0 unacc-g)))] ; pro-data: 2400.0 single-cycle production overhang cap
             [overhang (* lam eff-sig (+ (* 0.55 unseen-val) (* 0.25 unacc-tot)))] ; governor-param: upper-quantile unseen army + bank tail
             [analytic-upper-val (+ bel-val overhang)]
             [net-pred (owm-learned-state-prediction belief)]
             [net-blend
              (if (and (hash? ring-st) (real? (hash-ref ring-st 'owm-net-blend #f)))
                  (max 0.0 (min 1.0 (exact->inexact (hash-ref ring-st 'owm-net-blend)))) ; physics: [0,1] blend
                  0.0)]
             [decay-m
              (if (and (hash? ring-st) (real? (hash-ref ring-st 'owm-unseen-decay-mult #f)))
                  (max 0.0 (min 1.0 (exact->inexact (hash-ref ring-st 'owm-unseen-decay-mult)))) ; physics: [0,1] decay
                  1.0)]
             [wipe-trust
              (if (and (hash? ring-st) (real? (hash-ref ring-st 'owm-post-wipe-net-trust #f)))
                  (max 0.0 (min 1.0 (exact->inexact (hash-ref ring-st 'owm-post-wipe-net-trust)))) ; physics: [0,1] post-wipe trust
                  0.0)])
        (if (and net-pred (> net-blend 0.0))
            (let* ([p50-d (* decay-m (owm-state-prediction-army-val-p50 net-pred))]
                   [p80-d (* decay-m (owm-state-prediction-army-val-p80 net-pred))]
                   [spread-d (max 0.0 (- p80-d p50-d))]
                   [net-q-raw (max bel-val (+ p50-d (* (* 2.0 lam) spread-d)))] ; physics: >= bel-val; equals p80*decay at neutral lam=0.50
                   [net-q-round (exact->inexact (exact-round net-q-raw))]
                   [blended-net-upper
                    (+ (* (- 1.0 net-blend) analytic-upper-val)
                       (* net-blend net-q-round))]
                   [eff-wipe-t (* net-blend wipe-trust)]
                   [upper-floor
                    (+ (* (- 1.0 eff-wipe-t) analytic-upper-val)
                       (* eff-wipe-t bel-val))])
              (max bel-val upper-floor blended-net-upper))
            analytic-upper-val))))

;; Continuous enemy capital-air, multi-siege, and Widow Mine threat envelope from OWM belief.
(define (owm-capital-and-siege-breakdown belief)
  (if (not belief)
      (hasheq 'capital-air-count 0.0
              'capital-air-value 0.0
              'siege-count 0.0
              'widow-mine-count 0.0
              'max-threat-range 0.0)
      (let* ([cal-ht (owm-calibrated-unit-counts belief)]
             [sum
              (cond
                [(opponent-world-summary? belief) belief]
                [(opponent-world-model? belief) (opponent-world-model-last-summary belief)]
                [else #f])]
             [raw-uht
              (cond
                [sum (opponent-world-summary-known-unit-counts sum)]
                [(hash? belief) (if (hash? (hash-ref belief 'units #f)) (hash-ref belief 'units) belief)]
                [else (hasheq)])]
             [raw-bht
              (cond
                [sum (opponent-world-summary-known-bldg-counts sum)]
                [(hash? belief) (if (hash? (hash-ref belief 'buildings #f)) (hash-ref belief 'buildings) (hasheq))]
                [else (hasheq)])]
             [tb (owm-enemy-turtle-breakdown belief)]
             [ucnt
              (lambda (sym)
                (define v1 (if (hash? cal-ht) (hash-ref cal-ht sym 0) 0))
                (define v2 (if (hash? raw-uht) (hash-ref raw-uht sym 0) 0))
                (exact->inexact
                 (max 0
                      (if (real? v1) (inexact->exact (round v1)) 0)
                      (if (real? v2) (inexact->exact (round v2)) 0))))]
             [bcnt
              (lambda (sym)
                (define v (if (hash? raw-bht) (hash-ref raw-bht sym 0) 0))
                (exact->inexact (max 0 (if (real? v) (inexact->exact (round v)) 0))))]
             [n-tempest (ucnt 'tempest)]
             [n-carrier (ucnt 'carrier)]
             [n-bc      (ucnt 'battlecruiser)]
             [n-bl      (+ (ucnt 'brood-lord) (ucnt 'broodlord))]
             [n-ms      (ucnt 'mothership)]
             [cap-cnt   (+ n-tempest n-carrier n-bc n-bl n-ms)]
             [cap-val
              (+ (* 425.0 n-tempest) ; physics: LotV Tempest 250M + 175G = 425 combat cost
                 (* 600.0 n-carrier) ; physics: LotV Carrier 350M + 250G = 600 combat cost
                 (* 700.0 n-bc)      ; physics: LotV Battlecruiser 400M + 300G = 700 combat cost
                 (* 550.0 n-bl)      ; physics: LotV Brood Lord 300M + 250G = 550 combat cost
                 (* 800.0 n-ms))]    ; physics: LotV Mothership 400M + 400G = 800 combat cost
             [n-tank    (+ (ucnt 'siege-tank) (ucnt 'siege-tank-sieged))]
             [n-lurk    (+ (ucnt 'lurker) (ucnt 'lurker-mp) (ucnt 'lurker-burrowed) (ucnt 'lurker-mp-burrowed))]
             [n-col     (ucnt 'colossus)]
             [n-lib     (ucnt 'liberator-ag)]
             [n-pf      (max (bcnt 'planetary-fortress)
                             (exact->inexact (hash-ref tb 'pf-count 0)))]
             [n-sdef    (max (+ (bcnt 'photon-cannon) (bcnt 'spine-crawler) (bcnt 'bunker))
                             (exact->inexact (hash-ref tb 'static-ground-count 0)))]
             [siege-cnt (+ n-tank n-lurk n-col n-lib n-pf n-sdef)]
             [wm-cnt    (max (+ (ucnt 'widow-mine) (ucnt 'widow-mine-burrowed))
                             (exact->inexact (hash-ref tb 'burrow-mine-count 0)))]
             [max-rng
              (max (if (> n-tempest 0.0) 14.0 0.0) ; physics: 14.0t Tempest Kinetic Overload air range
                   (if (> n-tank 0.0) 13.0 0.0)    ; physics: 13.0t Sieged Tank artillery range
                   (if (> n-carrier 0.0) 12.0 0.0) ; physics: 12.0t Carrier Interceptor leash envelope
                   (if (> (+ n-bl n-lib n-bc) 0.0) 10.0 0.0) ; physics: 10.0t Brood Lord / Liberator-AG / Yamato range
                   (if (> (+ n-col n-lurk) 0.0) 9.0 0.0) ; physics: 9.0t Colossus / upgraded Lurker spine range
                   (if (> (+ n-pf n-sdef) 0.0) 7.0 0.0))]) ; physics: 7.0t Cannon / Spine / Hi-Sec PF range
        (hasheq 'capital-air-count cap-cnt
                'capital-air-value cap-val
                'siege-count siege-cnt
                'widow-mine-count wm-cnt
                'max-threat-range max-rng))))

;; =============================================================================
;; Relativistic Causal Timing-Residual, Forward Reachability, Timing-Branch
;; Posteriors & Observed Clade Shares
;; =============================================================================

;; Undisturbed GM Pro optimal p25 start times `t*_min` (seconds, LotV 22.4 fps)
;; calibrated across 548 GM Pro trajectories (`/tmp/w30_discovery/causal_timing_posteriors.json`).
;; Returns `(values nat-opt-sec third-opt-sec tech1-opt-sec)`.
(define (owm-optimal-start-timings enemy-race our-race)
  (define mu-known?
    (and (memq enemy-race '(Protoss Terran Zerg))
         (memq our-race '(Protoss Terran Zerg))))
  (cond
    [mu-known?
     (case enemy-race
       [(Protoss)
        (case our-race
          [(Protoss) (values 117.7 348.4 89.1)] ; pro-data: PvP GM undisturbed p25 start times
          [(Terran)  (values 88.2  244.9 85.5)] ; pro-data: PvT GM undisturbed p25 start times
          [else      (values 84.6  241.9 94.7)])] ; pro-data: PvZ GM undisturbed p25 start times
       [(Terran)
        (case our-race
          [(Protoss) (values 99.4  350.3 102.9)] ; pro-data: TvP GM undisturbed p25 start times
          [(Terran)  (values 106.0 377.1 110.6)] ; pro-data: TvT GM undisturbed p25 start times
          [else      (values 98.4  252.5 115.6)])] ; pro-data: TvZ GM undisturbed p25 start times
       [else
        (case our-race
          [(Protoss) (values 47.6  157.5 154.9)] ; pro-data: ZvP GM undisturbed p25 start times
          [(Terran)  (values 45.3  147.2 149.6)] ; pro-data: ZvT GM undisturbed p25 start times
          [else      (values 46.5  153.6 162.6)])])] ; pro-data: ZvZ GM undisturbed p25 start times
    [else
     (case enemy-race
       [(Protoss) (values 85.7 253.3 91.7)] ; pro-data: Protoss aggregate GM p25 start times
       [(Zerg)    (values 46.3 154.0 154.9)] ; pro-data: Zerg aggregate GM p25 start times
       [else      (values 98.8 277.6 110.9)])])) ; pro-data: Terran aggregate GM p25 start times

(define (owm-hash-real ht k default-val)
  (if (hash? ht)
      (let ([v (hash-ref ht k #f)])
        (if (and (real? v) (not (nan? v)) (not (infinite? v)))
            (exact->inexact v)
            default-val))
      default-val))

(define (owm-extract-belief-frame belief ring-st sum kw-frame)
  (cond
    [(and (real? kw-frame) (>= kw-frame 0)) (exact-round kw-frame)] ; physics: caller override frame
    [sum (opponent-world-summary-frame sum)]
    [(opponent-world-model? belief) (max 0 (opponent-world-model-last-frame belief))] ; physics: nonnegative frame
    [(and (hash? ring-st) (exact-integer? (hash-ref ring-st 'frame #f)))
     (max 0 (hash-ref ring-st 'frame))] ; physics: nonnegative ring frame
    [(hash? belief)
     (max 0 (exact-round (owm-hash-real belief 'frame 0.0)))] ; physics: nonnegative hash frame
    [else 0])) ; physics: origin frame

(define (owm-extract-belief-races belief ring-st sum our-race)
  (define erace
    (cond
      [sum (opponent-world-summary-enemy-race sum)]
      [(opponent-world-model? belief) (opponent-world-model-enemy-race belief)]
      [(and (hash? ring-st) (symbol? (hash-ref ring-st 'enemy-race #f)))
       (hash-ref ring-st 'enemy-race)]
      [(and (hash? belief) (symbol? (hash-ref belief 'enemy-race #f)))
       (hash-ref belief 'enemy-race)]
      [else 'Unknown]))
  (define eff-our
    (cond
      [(memq our-race '(Protoss Terran Zerg)) our-race]
      [(and (hash? ring-st) (memq (hash-ref ring-st 'our-race #f) '(Protoss Terran Zerg)))
       (hash-ref ring-st 'our-race)]
      [(and (hash? belief) (memq (hash-ref belief 'our-race #f) '(Protoss Terran Zerg)))
       (hash-ref belief 'our-race)]
      [else #f]))
  (values erace eff-our))

;; Re-anchorable causal timing residuals from game start `s_0` shifted by verified
;; enemy worker/structure combat losses `lost_resource_val / est_income_rate`.
;; Returns `(hasheq 'nat-delay-sec ... 'third-delay-sec ... 'tech1-delay-sec ...
;;                  'combat-reset-offset-sec ... 'exact-gas-depleted ...)`.
(define (owm-causal-timing-residuals belief
                                     #:our-race [our-race #f]
                                     #:frame [kw-frame #f])
  (if (not belief)
      (hasheq 'nat-delay-sec 0.0 ; physics: zero delay without belief
              'third-delay-sec 0.0 ; physics: zero delay without belief
              'tech1-delay-sec 0.0 ; physics: zero delay without belief
              'combat-reset-offset-sec 0.0 ; physics: zero combat shift without belief
              'exact-gas-depleted 0.0) ; physics: zero gas depleted without belief
      (let* ([ring-st (owm-resolve-ring-state belief)]
             [sum (owm-resolve-summary belief)]
             [eff-f (owm-extract-belief-frame belief ring-st sum kw-frame)]
             [t-now (/ (exact->inexact eff-f) 22.4)]) ; physics: 22.4 Faster loops/sec
        (define-values (erace eff-our) (owm-extract-belief-races belief ring-st sum our-race))
        (define-values (nat-opt third-opt tech1-opt) (owm-optimal-start-timings erace eff-our))

        ;; 1. Verified enemy worker + structure combat losses -> causal economic reset offset (sec)
        (define wk-killed
          (max 0.0
               (cond
                 [(owm-control-signals? belief)
                  (exact->inexact (owm-control-signals-workers-killed belief))]
                 [sum (exact->inexact (opponent-world-summary-workers-killed sum))]
                 [(opponent-world-model? belief)
                  (exact->inexact (opponent-world-model-workers-killed belief))]
                 [(hash? belief) (owm-hash-real belief 'workers-killed 0.0)]
                 [else 0.0])))
        (define dest-struct-min
          (cond
            [(hash? ring-st) (exact->inexact (max 0 (hash-ref ring-st 'destroyed-struct-min 0)))]
            [(hash? belief) (max 0.0 (owm-hash-real belief 'destroyed-struct-min 0.0))]
            [else 0.0]))
        (define dest-struct-gas
          (cond
            [(hash? ring-st) (exact->inexact (max 0 (hash-ref ring-st 'destroyed-struct-gas 0)))]
            [(hash? belief) (max 0.0 (owm-hash-real belief 'destroyed-struct-gas 0.0))]
            [else 0.0]))
        (define extra-lost-val
          (if (hash? belief) (max 0.0 (owm-hash-real belief 'lost-resource-val 0.0)) 0.0))
        (define lost-econ-struct-val
          (+ (* 50.0 wk-killed) ; physics: 50M SC2 worker mineral cost
             dest-struct-min
             (* 1.5 dest-struct-gas) ; physics: 1.5x vespene weight on destroyed structures
             extra-lost-val))

        (define min-rate-pm
          (max 0.0
               (cond
                 [(owm-control-signals? belief)
                  (exact->inexact (owm-control-signals-est-min-rate belief))]
                 [sum (exact->inexact (owm-estimated-min-rate sum))]
                 [(opponent-world-model? belief) (exact->inexact (owm-estimated-min-rate belief))]
                 [(hash? belief) (owm-hash-real belief 'est-min-rate 0.0)]
                 [else 0.0])))
        (define gas-rate-pm
          (max 0.0
               (cond
                 [(owm-control-signals? belief)
                  (exact->inexact (owm-control-signals-est-gas-rate belief))]
                 [sum (exact->inexact (owm-estimated-gas-rate sum))]
                 [(opponent-world-model? belief) (exact->inexact (owm-estimated-gas-rate belief))]
                 [(hash? belief) (owm-hash-real belief 'est-gas-rate 0.0)]
                 [else 0.0])))
        (define est-w
          (max 8.0
               (cond
                 [(owm-control-signals? belief)
                  (exact->inexact (owm-control-signals-estimated-workers belief))]
                 [sum (exact->inexact (opponent-world-summary-estimated-workers sum))]
                 [(hash? belief) (owm-hash-real belief 'est-workers 16.0)] ; pro-data: 1-base mineral saturation fallback
                 [else 16.0]))) ; pro-data: 1-base mineral saturation fallback
        (define est-income-sec
          (max 6.0 ; physics: >= 6.0 res/sec minimum 1-base harvest floor
               (if (> (+ min-rate-pm gas-rate-pm) 0.0)
                   (/ (+ min-rate-pm (* 1.5 gas-rate-pm)) 60.0) ; physics: per-minute -> per-second weighted harvest
                   (* 0.84 est-w)))) ; physics: 0.84 M/worker-sec LotV harvest rate
        (define combat-reset-offset-sec
          (min 150.0 (/ lost-econ-struct-val est-income-sec))) ; pro-data: <= 150.0s cap on single-reset offset

        ;; 2. Exact Vespene Depletion (`sum(2250 - vespene_contents)`)
        (define conf-g
          (max 0
               (cond
                 [(owm-control-signals? belief) (owm-control-signals-confirmed-geysers belief)]
                 [sum (opponent-world-summary-confirmed-geysers sum)]
                 [(hash? belief)
                  (exact-round (owm-hash-real belief 'confirmed-geysers
                                              (owm-hash-real belief 'confirmed-gases 0.0)))]
                 [else 0])))
        (define cum-g
          (max 0.0
               (cond
                 [(owm-control-signals? belief)
                  (exact->inexact (owm-control-signals-cum-gas-mined belief))]
                 [sum (exact->inexact (opponent-world-summary-cum-gas-mined sum))]
                 [(hash? belief)
                  (owm-hash-real belief 'cum-gas-mined (owm-hash-real belief 'cum-gas 0.0))]
                 [else 0.0])))
        (define exact-gas-depleted
          (cond
            [(and (hash? belief) (real? (hash-ref belief 'exact-gas-depleted #f)))
             (max 0.0 (owm-hash-real belief 'exact-gas-depleted 0.0))]
            [(and (hash? belief) (list? (hash-ref belief 'enemy-buildings #f)))
             (for/fold ([acc 0.0]) ([b (in-list (hash-ref belief 'enemy-buildings))] #:when (hash? b))
               (define bt (sc2-canonical-structure-sym (unit-type-sym b)))
               (define vc (hash-ref b 'vespene-contents (hash-ref b 'vespene 0)))
               (if (and (hash-has-key? GEYSER-BLDG-SYM-SET bt)
                        (real? vc) (> vc 0.0) (<= vc 2250.0)) ; physics: 2250G standard LotV geyser capacity
                   (+ acc (- 2250.0 (exact->inexact vc))) ; physics: exact extracted vespene
                   acc))]
            [(and (hash? ring-st) (hash-ref ring-st 'any-geyser-vcont-obs? #f))
             (exact->inexact (max 0 (hash-ref ring-st 'exact-gas-depleted 0)))]
            [(> conf-g 0) cum-g] ; physics: confirmed-geyser harvest integral when Snapshot omits vespene_contents
            [else 0.0])) ; physics: zero confirmed gas depletion

        ;; 3. Backward-conserved Natural, 3rd Base & Tech #1 delays relative to re-anchored optimal starts
        (define conf-b
          (max 1
               (cond
                 [(owm-control-signals? belief) (owm-control-signals-confirmed-bases belief)]
                 [sum (opponent-world-summary-confirmed-bases sum)]
                 [(hash? belief) (max 1 (exact-round (owm-hash-real belief 'confirmed-bases 1.0)))]
                 [else 1])))
        (define stopped?
          (cond
            [(owm-control-signals? belief)
             (or (owm-control-signals-stopped-expanding? belief)
                 (owm-control-signals-enemy-1base-double-gas? belief)
                 (owm-control-signals-early-pool-latched? belief))]
            [sum
             (or (opponent-world-summary-stopped-expanding? sum)
                 (owm-enemy-1base-double-gas? sum)
                 (owm-early-pool-latched? sum))]
            [(hash? belief) (and (hash-ref belief 'stopped-expanding? #f) #t)]
            [else #f]))
        (define proxy-fl
          (cond
            [(owm-control-signals? belief) (owm-control-signals-inferred-proxy-rush-floor belief)]
            [(hash? belief) (owm-hash-real belief 'inferred-proxy-rush-floor 0.0)]
            [else (owm-inferred-proxy-rush-floor belief)]))

        (define obs-nat-sf (and (hash? ring-st) (hash-ref ring-st 'obs-nat-start-frame #f)))
        (define nat-clear-f (if (hash? ring-st) (hash-ref ring-st 'nat-pad-cleared-frame -9999) -9999))
        (define nat-unscouted? (and (hash? ring-st) (hash-ref ring-st 'nat-pad-unscouted? #f) #t))
        (define nat-delay-sec
          (cond
            [(and (hash? belief) (real? (hash-ref belief 'nat-delay-sec #f)))
             (max 0.0 (- (owm-hash-real belief 'nat-delay-sec 0.0) combat-reset-offset-sec))]
            [(and (hash? belief) (real? (hash-ref belief 'nat-start-sec #f)))
             (max 0.0 (- (owm-hash-real belief 'nat-start-sec 0.0) (+ nat-opt combat-reset-offset-sec)))]
            [(exact-integer? obs-nat-sf)
             (max 0.0 (- (/ (exact->inexact obs-nat-sf) 22.4) (+ nat-opt combat-reset-offset-sec)))] ; physics: 22.4 fps
            [(>= conf-b 2) 0.0] ; physics: >= 2 bases without late start record has 0 delay
            [(>= nat-clear-f 0)
             (define eff-s (if stopped? t-now (/ (exact->inexact nat-clear-f) 22.4))) ; physics: empty pad lower bound
             (max 0.0 (- eff-s (+ nat-opt combat-reset-offset-sec)))]
            [(and nat-unscouted? (not stopped?) (< proxy-fl 0.45)) ; governor-param: 0.45 proxy suspicion gate
             0.0] ; physics: unscouted natural pad cannot assert confirmed delay
            [else
             (max 0.0 (- t-now (+ nat-opt combat-reset-offset-sec)))]))

        (define obs-third-sf (and (hash? ring-st) (hash-ref ring-st 'obs-third-start-frame #f)))
        (define third-clear-f (if (hash? ring-st) (hash-ref ring-st 'third-pad-cleared-frame -9999) -9999))
        (define third-unscouted? (and (hash? ring-st) (hash-ref ring-st 'third-pad-unscouted? #f) #t))
        (define third-delay-sec
          (cond
            [(and (hash? belief) (real? (hash-ref belief 'third-delay-sec #f)))
             (max 0.0 (- (owm-hash-real belief 'third-delay-sec 0.0) combat-reset-offset-sec))]
            [(and (hash? belief) (real? (hash-ref belief 'third-start-sec #f)))
             (max 0.0 (- (owm-hash-real belief 'third-start-sec 0.0) (+ third-opt combat-reset-offset-sec)))]
            [(exact-integer? obs-third-sf)
             (max 0.0 (- (/ (exact->inexact obs-third-sf) 22.4) (+ third-opt combat-reset-offset-sec)))] ; physics: 22.4 fps
            [(>= conf-b 3) 0.0] ; physics: >= 3 bases without late start record has 0 delay
            [(>= third-clear-f 0)
             (define eff-s (if stopped? t-now (/ (exact->inexact third-clear-f) 22.4))) ; physics: empty 3rd pad lower bound
             (max 0.0 (- eff-s (+ third-opt combat-reset-offset-sec)))]
            [(and third-unscouted? (not stopped?))
             0.0] ; physics: unscouted 3rd pad cannot assert confirmed delay
            [else
             (max 0.0 (- t-now (+ third-opt combat-reset-offset-sec)))]))

        (define bldg-starts (and (hash? ring-st) (hash-ref ring-st 'bldg-earliest-start #f)))
        (define bldg-counts
          (cond
            [(and (hash? ring-st) (hash? (hash-ref ring-st 'known-bldg-counts #f)))
             (hash-ref ring-st 'known-bldg-counts)]
            [sum (opponent-world-summary-known-bldg-counts sum)]
            [(and (hash? belief) (hash? (hash-ref belief 'known-bldg-counts #f)))
             (hash-ref belief 'known-bldg-counts)]
            [else (hasheq)]))
        (define obs-tech1-sf
          (and (hash? bldg-starts)
               (for/fold ([best #f])
                         ([ts (in-list '(cybernetics-core factory roach-warren baneling-nest lair
                                         twilight-council robotics-facility stargate starport))])
                 (define sf (hash-ref bldg-starts ts #f))
                 (if (and (exact-integer? sf) (or (not best) (< sf best))) sf best))))
        (define any-tech1-implied?
          (for/or ([ts (in-list '(cybernetics-core factory roach-warren baneling-nest lair
                                  twilight-council robotics-facility stargate starport))])
            (> (hash-ref bldg-counts ts 0) 0)))
        (define scouted-main?
          (cond
            [(hash? belief) (and (hash-ref belief 'scouted-enemy-main? #f) #t)]
            [else (owm-scouted-enemy-main? belief)]))
        (define tech1-delay-sec
          (cond
            [(and (hash? belief) (real? (hash-ref belief 'tech1-delay-sec #f)))
             (max 0.0 (- (owm-hash-real belief 'tech1-delay-sec 0.0) combat-reset-offset-sec))]
            [(exact-integer? obs-tech1-sf)
             (max 0.0 (- (/ (exact->inexact obs-tech1-sf) 22.4) (+ tech1-opt combat-reset-offset-sec)))] ; physics: 22.4 fps
            [any-tech1-implied? 0.0]
            [scouted-main?
             (max 0.0 (- t-now (+ tech1-opt combat-reset-offset-sec)))]
            [else 0.0]))

        (hasheq 'nat-delay-sec nat-delay-sec
                'third-delay-sec third-delay-sec
                'tech1-delay-sec tech1-delay-sec
                'combat-reset-offset-sec combat-reset-offset-sec
                'exact-gas-depleted exact-gas-depleted))))

;; Exact physical forward-reachability lower-bound ETAs (`tau_min` seconds from *now*)
;; across `(cloak, air-harass, splash, capital-air, timing-push)` from observed buildings,
;; remaining build progress, Tech-DAG prerequisites, `(unaccounted_M, unaccounted_G)`, and travel!
(define (owm-forward-threat-etas belief
                                 #:our-race [our-race #f]
                                 #:frame [kw-frame #f]
                                 #:rush-dist [kw-rush-dist #f])
  (if (not belief)
      (hasheq 'cloak-eta-sec 180.0 ; physics: neutral uninitialized forward horizon
              'air-harass-eta-sec 150.0 ; physics: neutral uninitialized forward horizon
              'splash-eta-sec 160.0 ; physics: neutral uninitialized forward horizon
              'capital-air-eta-sec 240.0 ; physics: neutral uninitialized forward horizon
              'timing-push-eta-sec 120.0) ; physics: neutral uninitialized forward horizon
      (let* ([ring-st (owm-resolve-ring-state belief)]
             [sum (owm-resolve-summary belief)]
             [eff-f (owm-extract-belief-frame belief ring-st sum kw-frame)]
             [t-now (/ (exact->inexact eff-f) 22.4)] ; physics: 22.4 Faster loops/sec
             [res (owm-causal-timing-residuals belief #:our-race our-race #:frame eff-f)]
             [reset-off (hash-ref res 'combat-reset-offset-sec 0.0)]
             [gas-dep (hash-ref res 'exact-gas-depleted 0.0)])
        (define-values (raw-erace _eff-our) (owm-extract-belief-races belief ring-st sum our-race))
        (define erace (if (memq raw-erace '(Protoss Terran Zerg)) raw-erace 'Terran))

        (define rush-d
          (cond
            [(and (real? kw-rush-dist) (> kw-rush-dist 0.0)) (exact->inexact kw-rush-dist)]
            [(and (hash? belief) (real? (hash-ref belief 'rush-dist #f)))
             (max 24.0 (owm-hash-real belief 'rush-dist 112.0))] ; physics: >= 24.0t rush distance
            [(hash? ring-st) (max 24.0 (owm-hash-real ring-st 'rush-dist-tiles 112.0))] ; physics: >= 24.0t rush distance
            [else 112.0])) ; pro-data: standard LotV 1v1 natural-to-natural distance
        (define air-d
          (cond
            [(and (real? kw-rush-dist) (> kw-rush-dist 0.0)) (exact->inexact kw-rush-dist)]
            [(and (hash? belief) (real? (hash-ref belief 'air-rush-dist #f)))
             (max 24.0 (owm-hash-real belief 'air-rush-dist rush-d))] ; physics: >= 24.0t air distance
            [(hash? ring-st) (max 24.0 (owm-hash-real ring-st 'air-rush-dist-tiles rush-d))] ; physics: >= 24.0t air distance
            [else rush-d]))

        ;; Merge observed building ready-times (sec) from `ring-st` or synthetic `hash` `'enemy-buildings`
        (define bldg-ready-sec-ht
          (let ([mut (make-hasheq)])
            (when (and (hash? ring-st) (hash? (hash-ref ring-st 'bldg-earliest-ready #f)))
              (for ([(ct rf) (in-hash (hash-ref ring-st 'bldg-earliest-ready))])
                (hash-set! mut ct (/ (exact->inexact rf) 22.4)))) ; physics: 22.4 fps
            (when (and (hash? belief) (list? (hash-ref belief 'enemy-buildings #f)))
              (for ([b (in-list (hash-ref belief 'enemy-buildings))] #:when (hash? b))
                (define ct (sc2-canonical-structure-sym (unit-type-sym b)))
                (define bp (max 0.0 (min 1.0 (owm-hash-real b 'build-progress 1.0)))) ; physics: [0, 1] build progress
                (define b-dur (/ (exact->inexact (structure-build-frames ct)) 22.4)) ; physics: LotV build sec
                (define r-sec (+ t-now (* (- 1.0 bp) b-dur)))
                (define prev (hash-ref mut ct #f))
                (when (or (not prev) (< r-sec prev))
                  (hash-set! mut ct r-sec))))
            mut))
        (define bldg-counts
          (cond
            [(and (hash? ring-st) (hash? (hash-ref ring-st 'known-bldg-counts #f)))
             (hash-ref ring-st 'known-bldg-counts)]
            [sum (opponent-world-summary-known-bldg-counts sum)]
            [(and (hash? belief) (hash? (hash-ref belief 'known-bldg-counts #f)))
             (hash-ref belief 'known-bldg-counts)]
            [else (hasheq)]))

        (define unacc-m
          (max 0.0
               (cond
                 [(owm-control-signals? belief)
                  (exact->inexact (owm-control-signals-unaccounted-minerals belief))]
                 [sum (exact->inexact (opponent-world-summary-unaccounted-minerals sum))]
                 [(hash? belief)
                  (owm-hash-real belief 'unaccounted-minerals (owm-hash-real belief 'unseen-min 0.0))]
                 [else 0.0])))
        (define unacc-g
          (max 0.0
               (cond
                 [(owm-control-signals? belief)
                  (exact->inexact (owm-control-signals-unaccounted-gas belief))]
                 [sum (exact->inexact (opponent-world-summary-unaccounted-gas sum))]
                 [(hash? belief)
                  (owm-hash-real belief 'unaccounted-gas (owm-hash-real belief 'unseen-gas 0.0))]
                 [else 0.0])))
        ;; Deduct already-known non-chain gas spend when falling back to raw `exact-gas-depleted`
        (define known-sunk-g
          (max 0.0
               (cond
                 [sum (exact->inexact (+ (opponent-world-summary-sunk-tech-gas sum)
                                         (opponent-world-summary-destroyed-gas sum)))]
                 [(hash? belief) (owm-hash-real belief 'sunk-tech-gas 0.0)]
                 [else 0.0])))
        (define avail-unseen-g
          (max unacc-g (max 0.0 (- gas-dep known-sunk-g)))) ; physics: unspent extracted vespene available for unseen DAG

        (define conf-g
          (max 0
               (cond
                 [(owm-control-signals? belief)
                  (max (owm-control-signals-confirmed-geysers belief)
                       (owm-control-signals-estimated-geysers belief))]
                 [sum (max (opponent-world-summary-confirmed-geysers sum)
                           (owm-estimated-enemy-gases sum))]
                 [(hash? belief)
                  (exact-round (max (owm-hash-real belief 'confirmed-geysers 0.0)
                                    (owm-hash-real belief 'estimated-gases (if (> gas-dep 0.0) 1.0 0.0))))]
                 [else (if (> gas-dep 0.0) 1 0)])))
        (define gas-rate-pm
          (max 0.0
               (cond
                 [(owm-control-signals? belief)
                  (exact->inexact (owm-control-signals-est-gas-rate belief))]
                 [sum (exact->inexact (owm-estimated-gas-rate sum))]
                 [(hash? belief) (owm-hash-real belief 'est-gas-rate 0.0)]
                 [else 0.0])))
        (define eff-gas-rate-sec
          (cond
            [(> gas-rate-pm 0.0) (max 2.2 (/ gas-rate-pm 60.0))] ; physics: >= 2.2 G/sec active geyser harvest
            [(> conf-g 0) (* 2.61 (exact->inexact (min 4 conf-g)))] ; physics: 2.61 G/sec per saturated LotV geyser
            [else 0.0])) ; physics: 0 G/sec with 0 geysers
        (define min-rate-pm
          (max 0.0
               (cond
                 [(owm-control-signals? belief)
                  (exact->inexact (owm-control-signals-est-min-rate belief))]
                 [sum (exact->inexact (owm-estimated-min-rate sum))]
                 [(hash? belief) (owm-hash-real belief 'est-min-rate 0.0)]
                 [else 0.0])))
        (define eff-min-rate-sec
          (if (> min-rate-pm 0.0) (/ min-rate-pm 60.0) 11.5)) ; physics: 11.5 M/sec 1-base harvest fallback

        ;; Additional time from `t-now` required to harvest `deficit-g` additional Vespene
        (define (gas-deficit-wait-sec deficit-g)
          (if (<= deficit-g 0.0)
              0.0 ; physics: zero wait when gas already harvested
              (if (> eff-gas-rate-sec 0.1)
                  (/ deficit-g eff-gas-rate-sec) ; physics: active geyser harvest duration
                  (let ([gas-site (case erace [(Zerg) 'extractor] [(Protoss) 'assimilator] [else 'refinery])])
                    (+ (/ (structure-build-frames gas-site) SC2-FASTER-FPS)
                       (/ deficit-g 2.61)))))) ; physics: 2.61 G/s harvest per geyser

        ;; Evaluate exact physical arrival ETA from *now* along a sequential Tech-DAG chain:
        ;; Each step names the required structure first, its alternatives and the gas cost.
        ;; Observed or tech-implied structures have already paid their gas cost!
        (define (eval-dag-chain-eta anchor0-sec steps unit-build-sec unit-gas travel-sec)
          (define-values (chain-ready-sec unseen-bldg-gas)
            (for/fold ([prev-r (+ anchor0-sec reset-off)]
                       [u-gas 0.0])
                      ([st (in-list steps)])
              (define syms (car st))
              (define dur-s (/ (structure-build-frames (car syms)) SC2-FASTER-FPS))
              (define st-gas (cadr st))
              (define obs-ready
                (for/fold ([best #f]) ([s (in-list syms)])
                  (define r1 (hash-ref bldg-ready-sec-ht s #f))
                  (cond
                    [(and r1 (or (not best) (< r1 best))) r1]
                    [(and (not r1) (> (hash-ref bldg-counts s 0) 0))
                     (define imp-r (min t-now (+ prev-r dur-s)))
                     (if (or (not best) (< imp-r best)) imp-r best)]
                    [else best])))
              (if obs-ready
                  (values obs-ready u-gas) ; physics: observed/implied structure already paid its cost
                  (let* ([next-u-gas (+ u-gas st-gas)]
                         [def-g (- next-u-gas avail-unseen-g)]
                         [gas-rdy-sec
                          (if (> def-g 0.0)
                              (+ t-now (gas-deficit-wait-sec def-g)) ; physics: cannot start until gas deficit mined
                              (max 0.0 (- t-now (/ (- avail-unseen-g next-u-gas)
                                                   (max 2.61 eff-gas-rate-sec)))))] ; physics: earliest past gas threshold
                         [earliest-st (max prev-r gas-rdy-sec)])
                    (values (+ earliest-st dur-s) next-u-gas)))))
          (define tot-unseen-gas (+ unseen-bldg-gas unit-gas))
          (define u-def-g (- tot-unseen-gas avail-unseen-g))
          (define u-gas-rdy-sec
            (if (> u-def-g 0.0)
                (+ t-now (gas-deficit-wait-sec u-def-g))
                0.0))
          (define u-start-sec (max chain-ready-sec u-gas-rdy-sec))
          (max 0.0 (- (+ u-start-sec unit-build-sec travel-sec) t-now))) ; physics: nonnegative ETA from t-now

        (define active-etas
          (if (and (hash? ring-st) (hash? (hash-ref ring-st 'active-unit-etas #f)))
              (hash-ref ring-st 'active-unit-etas)
              (hasheq)))
        (define (with-active k dag-eta)
          (define a (hash-ref active-etas k #f))
          (if (real? a) (min (exact->inexact a) dag-eta) dag-eta))

        ;; Race-exact SC2 LotV Faster (`22.4 fps`) DAG shortest-path bounds
        (define-values (dag-cloak dag-air dag-splash dag-cap)
          (case erace
            [(Protoss)
             (define dt-eta
               (eval-dag-chain-eta
                38.0 ; pro-data: earliest Protoss Gateway start (~38s)
                (list (list '(gateway warp-gate) 0.0)
                      (list '(cybernetics-core) 0.0)
                      (list '(twilight-council) 100.0)
                      (list '(dark-shrine) 150.0))
                3.60 125.0 (/ rush-d 3.94))) ; physics: 3.6s Warp-In DT (125G) + 3.94 t/s walk
             (define sg-air-eta
               (eval-dag-chain-eta
                38.0 ; pro-data: earliest Gateway start
                (list (list '(gateway warp-gate) 0.0)
                      (list '(cybernetics-core) 0.0)
                      (list '(stargate) 150.0))
                37.0 150.0 (/ air-d 5.60))) ; physics: 37s Oracle (150G) + 5.60 t/s flight
             (define col-eta
               (eval-dag-chain-eta
                38.0
                (list (list '(gateway warp-gate) 0.0)
                      (list '(cybernetics-core) 0.0)
                      (list '(robotics-facility) 100.0)
                      (list '(robotics-bay) 150.0))
                36.0 150.0 (/ rush-d 3.15))) ; physics: 36s Disruptor / 54s Colossus + 3.15 t/s walk
             (define ht-eta
               (eval-dag-chain-eta
                38.0
                (list (list '(gateway warp-gate) 0.0)
                      (list '(cybernetics-core) 0.0)
                      (list '(twilight-council) 100.0)
                      (list '(templar-archive) 200.0))
                12.0 200.0 (/ rush-d 3.15))) ; physics: Archon merge (4s+8s, 2x100G+25G) + walk
             (define cap-eta
               (eval-dag-chain-eta
                38.0
                (list (list '(gateway warp-gate) 0.0)
                      (list '(cybernetics-core) 0.0)
                      (list '(stargate) 150.0)
                      (list '(fleet-beacon) 200.0))
                43.0 175.0 (/ air-d 3.15))) ; physics: 43s Tempest (175G) + 3.15 t/s flight
             (values dt-eta sg-air-eta (min col-eta ht-eta) cap-eta)]

            [(Zerg)
             (define lurk-eta
               (eval-dag-chain-eta
                44.0 ; pro-data: earliest macro Pool start (~44s; observed early pool overrides via ready-ht)
                (list (list '(spawning-pool) 0.0)
                      (list '(lair hive) 100.0)
                      (list '(hydralisk-den) 100.0)
                      (list '(lurker-den lurker-den-mp) 150.0))
                18.0 100.0 (/ rush-d 4.13))) ; physics: 18s Lurker morph (100G) + 4.13 t/s walk
             (define muta-eta
               (eval-dag-chain-eta
                44.0
                (list (list '(spawning-pool) 0.0)
                      (list '(lair hive) 100.0)
                      (list '(spire greater-spire) 200.0))
                24.0 100.0 (/ air-d 5.60))) ; physics: 24s Mutalisk (100G) + 5.60 t/s flight
             (define bane-eta
               (eval-dag-chain-eta
                44.0
                (list (list '(spawning-pool) 0.0)
                      (list '(baneling-nest) 50.0))
                14.0 25.0 (/ rush-d 4.13))) ; physics: 14s Baneling morph (25G) + 4.13 t/s run
             (define bl-eta
               (eval-dag-chain-eta
                44.0
                (list (list '(spawning-pool) 0.0)
                      (list '(lair hive) 100.0)
                      (list '(infestation-pit) 100.0)
                      (list '(hive) 150.0)
                      (list '(greater-spire) 150.0))
                24.0 150.0 (/ air-d 1.97))) ; physics: 24s Brood Lord morph + 1.97 t/s flight
             (values lurk-eta muta-eta (min bane-eta lurk-eta) bl-eta)]

            [else ;; Terran
             (define banshee-cloak-eta
               (eval-dag-chain-eta
                39.0 ; pro-data: earliest Terran Barracks start (~39s)
                (list (list '(barracks) 0.0)
                      (list '(factory) 100.0)
                      (list '(starport) 100.0)
                      (list '(starport-techlab) 25.0))
                43.0 200.0 (/ air-d 3.85))) ; physics: 43s Banshee + Cloak (200G) + 3.85 t/s flight
             (define ghost-cloak-eta
               (eval-dag-chain-eta
                39.0
                (list (list '(barracks) 0.0)
                      (list '(barracks-techlab) 25.0)
                      (list '(ghost-academy) 50.0))
                29.0 275.0 (/ rush-d 3.94))) ; physics: 29s Ghost (125G) + Cloak (150G) + walk
             (define sp-air-eta
               (eval-dag-chain-eta
                39.0
                (list (list '(barracks) 0.0)
                      (list '(factory) 100.0)
                      (list '(starport) 100.0))
                30.0 100.0 (/ air-d 4.13))) ; physics: 30s Medivac/Viking/Liberator + flight
             (define tank-eta
               (eval-dag-chain-eta
                39.0
                (list (list '(barracks) 0.0)
                      (list '(factory) 100.0)
                      (list '(factory-techlab) 25.0))
                32.0 125.0 (/ rush-d 3.15))) ; physics: 32s Siege Tank (125G) + 3.15 t/s march
             (define bc-eta
               (eval-dag-chain-eta
                39.0
                (list (list '(barracks) 0.0)
                      (list '(factory) 100.0)
                      (list '(starport) 100.0)
                      (list '(starport-techlab) 25.0)
                      (list '(fusion-core) 150.0))
                64.0 300.0 0.0)) ; physics: 64s Battlecruiser (300G) + 0.0s Tactical Jump!
             (values (min banshee-cloak-eta ghost-cloak-eta) sp-air-eta tank-eta bc-eta)]))

        ;; Timing-push / proxy wave forward ETA
        (define wr-active?
          (and sum (opponent-world-summary-early-worker-rush-active? sum)))
        (define proxy-fl
          (cond
            [(owm-control-signals? belief) (owm-control-signals-inferred-proxy-rush-floor belief)]
            [(hash? belief) (owm-hash-real belief 'inferred-proxy-rush-floor 0.0)]
            [else (owm-inferred-proxy-rush-floor belief)]))
        (define nat-del (hash-ref res 'nat-delay-sec 0.0))
        (define proxy-likely?
          (or (>= proxy-fl 0.55) ; pro-data: latched proxy threshold
              (and (>= nat-del 14.0) (< gas-dep 55.0)))) ; pro-data: late nat + gasless proxy signature
        (define eff-push-dist (if proxy-likely? (* 0.35 rush-d) rush-d)) ; physics: proxy cuts travel to ~35% rush distance
        (define min-def-wait
          (/ (max 0.0 (- 200.0 unacc-m)) (max 6.0 eff-min-rate-sec))) ; physics: 200M wave funding wait
        (define prim-prod-eta
          (eval-dag-chain-eta
           (case erace [(Protoss) 38.0] [(Zerg) 44.0] [else 39.0]) ; pro-data: earliest primary prod start
           (list (list (case erace
                         [(Protoss) '(gateway warp-gate)]
                         [(Zerg) '(spawning-pool)]
                         [else '(barracks)])
                       0.0))
           (+ 18.0 min-def-wait) ; physics: 18s combat unit cycle + mineral funding wait
           0.0
           (/ eff-push-dist 4.13))) ; physics: 4.13 t/s ground rush speed
        (define push-eta
          (if wr-active?
              0.0 ; physics: active worker rush already at home
              (with-active 'push prim-prod-eta)))

        (hasheq 'cloak-eta-sec (with-active 'cloak dag-cloak)
                'air-harass-eta-sec (with-active 'air-harass dag-air)
                'splash-eta-sec (with-active 'splash dag-splash)
                'capital-air-eta-sec (with-active 'capital-air dag-cap)
                'timing-push-eta-sec push-eta))))

;; Calibrated 5-way Boltzmann posterior over `'proxy-aggro`, `'hidden-tech-cloak`,
;; `'two-base-timing`, `'hidden-expand`, and `'standard-macro` grounded in causal
;; timing residuals, exact geyser depletion, and unaccounted `(M, G)` conservation.
(define (owm-timing-branch-posteriors belief
                                      #:our-race [our-race #f]
                                      #:frame [kw-frame #f]
                                      #:residuals [kw-residuals #f])
  (if (not belief)
      (hasheq 'proxy-aggro 0.06 ; pro-data: empirical neutral prior
              'hidden-tech-cloak 0.14 ; pro-data: empirical neutral prior
              'two-base-timing 0.28 ; pro-data: empirical neutral prior
              'hidden-expand 0.18 ; pro-data: empirical neutral prior
              'standard-macro 0.34) ; pro-data: empirical neutral prior
      (let* ([ring-st (owm-resolve-ring-state belief)]
             [sum (owm-resolve-summary belief)]
             [res (if (hash? kw-residuals)
                      kw-residuals
                      (owm-causal-timing-residuals belief #:our-race our-race #:frame kw-frame))]
             [nat-del (max 0.0 (owm-hash-real res 'nat-delay-sec 0.0))]
             [third-del (max 0.0 (owm-hash-real res 'third-delay-sec 0.0))]
             [gas-dep (max 0.0 (owm-hash-real res 'exact-gas-depleted 0.0))]
             [unacc-m
              (max 0.0
                   (cond
                     [(owm-control-signals? belief)
                      (exact->inexact (owm-control-signals-unaccounted-minerals belief))]
                     [sum (exact->inexact (opponent-world-summary-unaccounted-minerals sum))]
                     [(hash? belief)
                      (owm-hash-real belief 'unaccounted-minerals (owm-hash-real belief 'unseen-min 0.0))]
                     [else 0.0]))]
             [unacc-g
              (max 0.0
                   (cond
                     [(owm-control-signals? belief)
                      (exact->inexact (owm-control-signals-unaccounted-gas belief))]
                     [sum (exact->inexact (opponent-world-summary-unaccounted-gas sum))]
                     [(hash? belief)
                      (owm-hash-real belief 'unaccounted-gas (owm-hash-real belief 'unseen-gas 0.0))]
                     [else 0.0]))]
             [conf-b
              (max 1
                   (cond
                     [(owm-control-signals? belief) (owm-control-signals-confirmed-bases belief)]
                     [sum (opponent-world-summary-confirmed-bases sum)]
                     [(hash? belief) (max 1 (exact-round (owm-hash-real belief 'confirmed-bases 1.0)))]
                     [else 1]))]
             [happy-b
              (max 1
                   (cond
                     [(owm-control-signals? belief) (owm-control-signals-happy-expected-bases belief)]
                     [sum (opponent-world-summary-happy-expected-bases sum)]
                     [(hash? belief) (max 1 (exact-round (owm-hash-real belief 'happy-expected-bases 1.0)))]
                     [else 1]))]
             [one-base-2gas?
              (cond
                [(owm-control-signals? belief) (owm-control-signals-enemy-1base-double-gas? belief)]
                [sum (owm-enemy-1base-double-gas? sum)]
                [(hash? belief) (and (hash-ref belief 'enemy-1base-double-gas? #f) #t)]
                [else (owm-enemy-1base-double-gas? belief)])]
             [proxy-fl
              (cond
                [(owm-control-signals? belief) (owm-control-signals-inferred-proxy-rush-floor belief)]
                [(hash? belief) (owm-hash-real belief 'inferred-proxy-rush-floor 0.0)]
                [else (owm-inferred-proxy-rush-floor belief)])]
             [early-greed?
              (cond
                [(owm-control-signals? belief) (owm-control-signals-confirmed-early-greed? belief)]
                [sum (opponent-world-summary-confirmed-early-greed? sum)]
                [(hash? belief) (and (hash-ref belief 'confirmed-early-greed? #f) #t)]
                [else #f])]
             [exp-ambig?
              (cond
                [(owm-control-signals? belief) (owm-control-signals-unscouted-expansion-ambiguity? belief)]
                [sum (opponent-world-summary-unscouted-expansion-ambiguity? sum)]
                [(hash? belief) (and (hash-ref belief 'unscouted-expansion-ambiguity? #f) #t)]
                [else #f])]
             [stopped?
              (cond
                [(owm-control-signals? belief) (owm-control-signals-stopped-expanding? belief)]
                [sum (opponent-world-summary-stopped-expanding? sum)]
                [(hash? belief) (and (hash-ref belief 'stopped-expanding? #f) #t)]
                [else #f])]
             [bldg-counts
              (cond
                [(and (hash? ring-st) (hash? (hash-ref ring-st 'known-bldg-counts #f)))
                 (hash-ref ring-st 'known-bldg-counts)]
                [sum (opponent-world-summary-known-bldg-counts sum)]
                [(and (hash? belief) (hash? (hash-ref belief 'known-bldg-counts #f)))
                 (hash-ref belief 'known-bldg-counts)]
                [else (hasheq)])]
             [cloak-or-air-tech-seen?
              (for/or ([bs (in-list '(dark-shrine ghost-academy starport-techlab lurker-den stargate spire))])
                (> (hash-ref bldg-counts bs 0) 0))]
             [stale-pads (if (hash? ring-st) (hash-ref ring-st 'stale-ring-pad-cnt 0) 0)]
             [eff-belief-frame
              (owm-extract-belief-frame belief ring-st sum kw-frame)]
             [unit-counts-tb
              (cond
                [(and (hash? ring-st) (hash? (hash-ref ring-st 'combat-unit-counts #f)))
                 (hash-ref ring-st 'combat-unit-counts)]
                [sum (opponent-world-summary-known-unit-counts sum)]
                [(and (hash? belief) (hash? (hash-ref belief 'known-unit-counts #f)))
                 (hash-ref belief 'known-unit-counts)]
                [(and (hash? belief) (hash? (hash-ref belief 'units #f)))
                 (hash-ref belief 'units)]
                [else (owm-calibrated-unit-counts belief)])]
             [reaper-rush-fl
              (compute-reaper-rush-posterior-floor
               unit-counts-tb
               eff-belief-frame
               (and (hash? ring-st) (hash-ref ring-st 'recent-comp-weights #f)))]

             ;; Smooth physical conservation features
             [eff-gas (max gas-dep unacc-g)]
             [gasless-fac (exp (- (/ eff-gas 45.0)))] ; pro-data: 45G gasless proxy decay scale
             [high-gas-fac (- 1.0 (exp (- (/ (max 0.0 (- eff-gas 65.0)) 95.0))))] ; pro-data: 65G..160G hidden-tech gas ramp
             [nat-late-n (tanh (/ nat-del 16.0))] ; pro-data: 16s late-natural residual scale
             [third-late-n (tanh (/ third-del 32.0))] ; pro-data: 32s late-third residual scale
             [unacc-tot (+ unacc-m (* 1.5 unacc-g))] ; physics: 1.5x vespene resource weighting
             [unacc-surge-n (tanh (/ unacc-tot 550.0))] ; pro-data: 550 resource unaccounted surge scale

             ;; 5-branch logits calibrated against 8,626 empirical checkpoint windows
             [l-proxy
              (+ -1.65 ; pro-data: baseline proxy prior logit
                 (* 3.65 nat-late-n gasless-fac) ; pro-data: late nat + 0G mined -> proxy aggro spike
                 (if (and (>= proxy-fl 0.70) (not one-base-2gas?) (< eff-gas 110.0))
                     2.30 ; pro-data: remembered proxy structure / early-pool / worker-rush boost
                     0.0)
                 (if (and (>= conf-b 2) (< nat-del 8.0) (<= reaper-rush-fl 0.0))
                     -1.40 ; pro-data: on-time 2nd base refutes 1-base proxy aggro unless Reaper rush
                     0.0))]
             [l-hidden-tech
              (+ -1.35 ; pro-data: baseline hidden-tech prior logit
                 (* -1.25 gasless-fac) ; physics: vespene-free economy cannot fund cloak/air tech
                 (* 3.70 nat-late-n high-gas-fac) ; pro-data: late nat + >=140G geyser depletion -> cloak/air tech spike
                 (if one-base-2gas? 1.15 0.0) ; pro-data: 1-base double-gas log-odds boost
                 (if (and cloak-or-air-tech-seen? (or (<= conf-b 1) (> nat-del 10.0)))
                     1.35 ; pro-data: direct stealth/stargate/techlab tech confirmation
                     0.0)
                 (* 0.85 third-late-n (tanh (/ (max 0.0 (- unacc-g 160.0)) 200.0))))] ; pro-data: 2-base banked-gas tech switch
             [l-two-base
              (+ -0.95 ; pro-data: baseline 2-base timing prior logit
                 (* 2.65 third-late-n (+ 0.45 (* 0.55 unacc-surge-n))) ; pro-data: on-time nat + late 3rd + army surge
                 (if (and (>= conf-b 2) stopped?) 0.75 0.0) ; pro-data: confirmed stopped-expanding on 2 bases
                 (* -0.75 nat-late-n))] ; physics: still delayed on 1st expansion reduces 2-base timing odds
             [l-hidden-exp
              (+ -1.45 ; pro-data: baseline hidden-expand prior logit
                 (if early-greed? 2.25 0.0) ; pro-data: confirmed fast 3rd / low-army greed
                 (if (and exp-ambig? (>= stale-pads 2)) 1.15 0.0) ; pro-data: unscouted outer pads ambiguity
                 (if (and (>= nat-del 14.0) (>= unacc-m 380.0) (< eff-gas 75.0) (>= stale-pads 2))
                     1.05 ; pro-data: missing natural + mineral sink + unscouted ring -> hidden ninja base
                     0.0))]
             [l-std
              (+ 0.35 ; pro-data: standard macro baseline prior logit
                 (* -2.25 nat-late-n) ; pro-data: late natural residual penalty
                 (* -1.75 third-late-n) ; pro-data: late third residual penalty
                 (if (and (>= conf-b happy-b) (not early-greed?) (< nat-del 8.0))
                     0.45 ; pro-data: on-curve base count confirmation
                     0.0))]
             [m-max (max l-proxy l-hidden-tech l-two-base l-hidden-exp l-std)]
             [w-proxy-raw (exp (- l-proxy m-max))]
             [w-htech (exp (- l-hidden-tech m-max))]
             [w-2base (exp (- l-two-base m-max))]
             [w-hexp  (exp (- l-hidden-exp m-max))]
             [w-std   (exp (- l-std m-max))]
             [w-other (+ w-htech w-2base w-hexp w-std)]
             [w-proxy
              (if (> reaper-rush-fl 0.0)
                  (max w-proxy-raw
                       (* (/ reaper-rush-fl (max 0.04 (- 1.0 reaper-rush-fl))) w-other)) ; pro-data: Reaper rush posterior odds floor
                  w-proxy-raw)]
             [w-tot   (+ w-proxy w-other)])
        (hasheq 'proxy-aggro (/ w-proxy w-tot)
                'hidden-tech-cloak (/ w-htech w-tot)
                'two-base-timing (/ w-2base w-tot)
                'hidden-expand (/ w-hexp w-tot)
                'standard-macro (/ w-std w-tot)))))

(define ENEMY-CLADE-BIO-LIGHT-SET
  (hasheq 'marine #t 'marauder #t 'reaper #t 'ghost #t
          'zealot #t 'adept #t
          'zergling #t 'zergling-burrowed #t 'hydralisk #t 'hydralisk-burrowed #t
          'queen #t 'queen-burrowed #t 'dark-templar #t))

(define ENEMY-CLADE-ARMORED-MECH-ROBO-SET
  (hasheq 'hellion #t 'hellbat #t 'hellion-tank #t 'cyclone #t 'thor #t 'thor-ap #t 'viking-assault #t
          'stalker #t 'sentry #t 'immortal #t
          'roach #t 'roach-burrowed #t 'ravager #t 'ravager-burrowed #t
          'ultralisk #t 'ultralisk-burrowed #t 'swarm-host #t 'swarm-host-mp #t 'swarm-host-burrowed #t))

(define ENEMY-CLADE-SPLASH-SIEGE-SET
  (hasheq 'siege-tank #t 'siege-tank-sieged #t 'widow-mine #t 'widow-mine-burrowed #t
          'colossus #t 'disruptor #t 'disruptor-phased #t 'high-templar #t 'archon #t
          'baneling #t 'baneling-burrowed #t
          'lurker #t 'lurker-mp #t 'lurker-burrowed #t 'lurker-mp-burrowed #t
          'infestor #t 'infestor-burrowed #t))

(define ENEMY-CLADE-FLYER-HARASS-SET
  (hasheq 'banshee #t 'viking #t 'viking-fighter #t 'liberator #t 'liberator-ag #t
          'oracle #t 'phoenix #t 'void-ray #t 'voidray #t
          'mutalisk #t 'corruptor #t 'viper #t))

;; Grounded 5-clade combat value posterior (`'bio-light`, `'armored-mech-robo`,
;; `'splash-siege`, `'flyer-harass`, `'capital-air`) summing strictly to `1.0`.
;; Combines observed + fog-retained units, observed tech structures, and causal
;; timing-branch posteriors while strictly zeroing phantom `'capital-air` when
;; `0` capital air units/beacons exist and unseen gas cannot fund capital ships!
(define (owm-observed-clade-shares belief
                                   #:our-race [our-race #f]
                                   #:frame [kw-frame #f])
  (if (not belief)
      (hasheq 'bio-light 0.45 ; pro-data: neutral prior clade share
              'armored-mech-robo 0.28 ; pro-data: neutral prior clade share
              'splash-siege 0.17 ; pro-data: neutral prior clade share
              'flyer-harass 0.09 ; pro-data: neutral prior clade share
              'capital-air 0.01) ; pro-data: minimal neutral capital-air prior
      (let* ([ring-st (owm-resolve-ring-state belief)]
             [sum (owm-resolve-summary belief)]
             [cal-ht (owm-calibrated-unit-counts belief)]
             [raw-ht
              (cond
                [sum (opponent-world-summary-known-unit-counts sum)]
                [(hash? belief)
                 (if (hash? (hash-ref belief 'units #f)) (hash-ref belief 'units) belief)]
                [else (hasheq)])]
             [bldg-ht
              (cond
                [(and (hash? ring-st) (hash? (hash-ref ring-st 'known-bldg-counts #f)))
                 (hash-ref ring-st 'known-bldg-counts)]
                [sum (opponent-world-summary-known-bldg-counts sum)]
                [(and (hash? belief) (hash? (hash-ref belief 'known-bldg-counts #f)))
                 (hash-ref belief 'known-bldg-counts)]
                [(and (hash? belief) (hash? (hash-ref belief 'buildings #f)))
                 (hash-ref belief 'buildings)]
                [else (hasheq)])]
             [unacc-g
              (max 0.0
                   (cond
                     [(owm-control-signals? belief)
                      (exact->inexact (owm-control-signals-unaccounted-gas belief))]
                     [sum (exact->inexact (opponent-world-summary-unaccounted-gas sum))]
                     [(hash? belief)
                      (owm-hash-real belief 'unaccounted-gas (owm-hash-real belief 'unseen-gas 0.0))]
                     [else 0.0]))]
             [merged-syms
              (remove-duplicates
               (append (if (hash? cal-ht) (hash-keys cal-ht) '())
                       (if (hash? raw-ht) (hash-keys raw-ht) '())))])

        ;; 1. Accumulate observed + fog-retained combat unit value by clade
        (define-values (v-bio v-mech v-splash v-flyer v-cap)
          (for/fold ([vb 0.0] [vm 0.0] [vs 0.0] [vf 0.0] [vc 0.0])
                    ([ut (in-list merged-syms)])
            (cond
              [(or (not (symbol? ut))
                   (hash-has-key? WORKER-SYM-SET ut)
                   (hash-has-key? FREE-SUMMON-SET ut)
                   (hash-has-key? NONCOMBAT-UNIT-SET ut)
                   (hash-has-key? TOWNHALL-SYM-SET ut)
                   (hash-has-key? GEYSER-BLDG-SYM-SET ut))
               (values vb vm vs vf vc)]
              [else
               (define c1 (if (hash? cal-ht) (hash-ref cal-ht ut 0) 0))
               (define c2 (if (hash? raw-ht) (hash-ref raw-ht ut 0) 0))
               (define cnt
                 (exact->inexact
                  (max 0
                       (if (real? c1) (exact-round c1) 0)
                       (if (real? c2) (exact-round c2) 0))))
               (if (<= cnt 0.0)
                   (values vb vm vs vf vc)
                   (let ([uval (* cnt (max 50.0 (+ (exact->inexact (max 0 (sc2-min-cost ut)))
                                                   (* 1.5 (exact->inexact (max 0 (sc2-gas-cost ut)))))))]) ; physics: 1.0*M + 1.5*G combat value
                     (cond
                       [(hash-has-key? ENEMY-CAPITAL-AIR-COMBAT-SET ut)
                        (values vb vm vs vf (+ vc uval))]
                       [(hash-has-key? ENEMY-CLADE-FLYER-HARASS-SET ut)
                        (values vb vm vs (+ vf uval) vc)]
                       [(hash-has-key? ENEMY-CLADE-SPLASH-SIEGE-SET ut)
                        (values vb vm (+ vs uval) vf vc)]
                       [(hash-has-key? ENEMY-CLADE-ARMORED-MECH-ROBO-SET ut)
                        (values vb (+ vm uval) vs vf vc)]
                       [(hash-has-key? ENEMY-CLADE-BIO-LIGHT-SET ut)
                        (values (+ vb uval) vm vs vf vc)]
                       [else
                        (values (+ vb (* 0.5 uval)) (+ vm (* 0.5 uval)) vs vf vc)])))])))

        (define obs-tot (+ v-bio v-mech v-splash v-flyer v-cap))
        (define (has-any-bldg? syms)
          (for/or ([s (in-list syms)]) (> (hash-ref bldg-ht s 0) 0)))
        (define cap-tech-seen? (has-any-bldg? '(fusion-core fleet-beacon greater-spire)))
        (define flyer-tech-seen? (has-any-bldg? '(stargate spire starport-techlab)))
        (define splash-tech-seen?
          (has-any-bldg? '(robotics-bay templar-archive factory-techlab baneling-nest lurker-den infestation-pit)))
        (define mech-tech-seen?
          (has-any-bldg? '(robotics-facility factory roach-warren armory ultralisk-cavern)))
        (define bio-tech-seen?
          (has-any-bldg? '(barracks gateway warp-gate spawning-pool hydralisk-den dark-shrine ghost-academy)))

        ;; 2. Decaying causal timing-branch + neural opponent-state prior mass
        ;;    (fades smoothly as observed army mass grows; strictly preserves `capital-air = 0.0`
        ;;     when `unacc-g < 350` and `0` capital air units/beacons exist!)
        (define br-post (owm-timing-branch-posteriors belief #:our-race our-race #:frame kw-frame))
        (define p-proxy (hash-ref br-post 'proxy-aggro 0.06))
        (define p-htech (hash-ref br-post 'hidden-tech-cloak 0.14))
        (define prior-mass (* 220.0 (exp (- (/ obs-tot 850.0))))) ; governor-param: 220-val prior decaying over 850 observed val
        (define bldg-decay (exp (- (/ obs-tot 2200.0)))) ; governor-param: structure pseudocount decay under large observed armies
        (define an-p-bio (+ (* 0.68 p-proxy) (* 0.28 p-htech) (* 0.44 (- 1.0 (+ p-proxy p-htech)))))
        (define an-p-mech (+ (* 0.22 p-proxy) (* 0.16 p-htech) (* 0.30 (- 1.0 (+ p-proxy p-htech)))))
        (define an-p-splash (+ (* 0.06 p-proxy) (* 0.20 p-htech) (* 0.18 (- 1.0 (+ p-proxy p-htech)))))
        (define an-p-flyer (+ (* 0.04 p-proxy) (* 0.36 p-htech) (* 0.08 (- 1.0 (+ p-proxy p-htech)))))
        (define cap-allowed?
          (or cap-tech-seen? (> v-cap 0.0) (>= unacc-g 350.0))) ; physics: >= 350G unseen gas minimum for beacon + capital ship
        (define net-pred (owm-learned-state-prediction belief))
        (define net-cs (and net-pred (owm-state-prediction-clade-shares net-pred)))
        (define net-blend
          (cond
            [(and (hash? ring-st) (real? (hash-ref ring-st 'owm-net-blend #f)))
             (max 0.0 (min 1.0 (exact->inexact (hash-ref ring-st 'owm-net-blend))))] ; physics: [0,1] blend
            [net-pred 1.0] ; physics: full blend on direct prediction struct/hash
            [else 0.0]))
        (define-values (eff-p-bio eff-p-mech eff-p-splash eff-p-flyer net-p-cap)
          (if (and (hash? net-cs) (> net-blend 0.0))
              (let* ([nb (max 0.0 (exact->inexact (hash-ref net-cs 'bio-light 0.0)))]
                     [nm (max 0.0 (exact->inexact (hash-ref net-cs 'armored-mech-robo 0.0)))]
                     [ns (max 0.0 (exact->inexact (hash-ref net-cs 'splash-siege 0.0)))]
                     [nf (max 0.0 (exact->inexact (hash-ref net-cs 'flyer-harass 0.0)))]
                     [nc (max 0.0 (exact->inexact (hash-ref net-cs 'capital-air 0.0)))]
                     [n4-sum (max 1e-9 (+ nb nm ns nf))] ; physics: positive 4-clade simplex normalizer
                     [adj-nb (if cap-allowed? nb (/ nb n4-sum))]
                     [adj-nm (if cap-allowed? nm (/ nm n4-sum))]
                     [adj-ns (if cap-allowed? ns (/ ns n4-sum))]
                     [adj-nf (if cap-allowed? nf (/ nf n4-sum))]
                     [adj-nc (if cap-allowed? nc 0.0)]
                     [b1 (- 1.0 net-blend)])
                (values (+ (* b1 an-p-bio) (* net-blend adj-nb))
                        (+ (* b1 an-p-mech) (* net-blend adj-nm))
                        (+ (* b1 an-p-splash) (* net-blend adj-ns))
                        (+ (* b1 an-p-flyer) (* net-blend adj-nf))
                        (* net-blend adj-nc)))
              (values an-p-bio an-p-mech an-p-splash an-p-flyer 0.0)))
        ;; W70-P0-1: Weight `owm-state-net` clade posteriors (Heads 7..11) by unseen fog army mass
        ;; when enemy home infrastructure is stale (> 20s), while keeping freshly scouted home
        ;; compositions (`dt-home-stale-sec <= 20s`) dominated by directly observed units.
        (define bel-val-clade
          (max obs-tot
               (cond
                 [(owm-control-signals? belief)
                  (exact->inexact (owm-control-signals-believed-army-value belief))]
                 [sum (exact->inexact (opponent-world-summary-believed-total-army-value sum))]
                 [(owm-state-prediction? net-pred)
                  (max obs-tot (owm-state-prediction-army-val-p50 net-pred))]
                 [(hash? belief)
                  (owm-hash-real belief 'believed-total-army-value
                                 (owm-hash-real belief 'believed-army-val obs-tot))]
                 [else obs-tot])))
        (define dt-home-clade-s
          (cond
            [(and (hash? ring-st) (real? (hash-ref ring-st 'dt-home-stale-sec #f)))
             (max 0.0 (exact->inexact (hash-ref ring-st 'dt-home-stale-sec)))]
            [(owm-state-prediction? belief) 90.0] ; pro-data: direct neural prediction represents fog-state query
            [(hash? belief)
             (max 0.0 (owm-hash-real belief 'dt-home-stale-sec 0.0))]
            [else 0.0]))
        (define fog-unseen-clade-mass
          (if (and (hash? net-cs) (> net-blend 0.0) (> dt-home-clade-s 20.0)) ; pro-data: > 20.0s home fog staleness
              (let ([stale-w (min 1.0 (/ (- dt-home-clade-s 20.0) 70.0))] ; pro-data: 20s..90s home staleness ramp
                    [unseen-v (max 0.0 (- bel-val-clade obs-tot))])
                (min 1400.0 (* 0.45 net-blend stale-w unseen-v))) ; governor-param: bounded unseen-army neural clade weight
              0.0))
        (define eff-prior-mass (+ prior-mass fog-unseen-clade-mass))

        (define w-bio
          (+ v-bio
             (if bio-tech-seen? (* 90.0 bldg-decay) 0.0) ; pro-data: primary bio/light structure evidence
             (* eff-prior-mass eff-p-bio)))
        (define w-mech
          (+ v-mech
             (if mech-tech-seen? (* 80.0 bldg-decay) 0.0) ; pro-data: mech/robo structure evidence
             (* eff-prior-mass eff-p-mech)))
        (define w-splash
          (+ v-splash
             (if splash-tech-seen? (* 110.0 bldg-decay) 0.0) ; pro-data: splash tech bay evidence
             (* eff-prior-mass eff-p-splash)))
        (define w-flyer
          (+ v-flyer
             (if flyer-tech-seen? (* 135.0 bldg-decay) 0.0) ; pro-data: Stargate/Spire/StarportTechLab evidence
             (* eff-prior-mass eff-p-flyer)))
        ;; Capital air requires EITHER observed capital air units, observed capital tech beacon
        ;; (`fusion-core`, `fleet-beacon`, `greater-spire`), OR >= 350G of genuinely unaccounted gas!
        ;; Pure 6-Rax Bio-Tank (`0` StarportTechLab, `0` FusionCore, low unseen gas) stays at `0.0`!
        (define w-cap
          (+ v-cap
             (if cap-tech-seen? 320.0 0.0) ; pro-data: scouted capital-ship beacon pseudocount
             (if cap-allowed?
                 (+ (* eff-prior-mass net-p-cap)
                    (if (and (not cap-tech-seen?) (<= v-cap 0.0) (>= unacc-g 350.0)) ; physics: >= 350G unseen gas minimum for beacon + capital ship
                        (min 90.0 (* 0.15 (- unacc-g 350.0))) ; governor-param: bounded deep-fog banked-gas capital tail
                        0.0))
                 0.0)))
        (define w-tot (max 1e-9 (+ w-bio w-mech w-splash w-flyer w-cap))) ; physics: positive denominator
        (hasheq 'bio-light (/ w-bio w-tot)
                'armored-mech-robo (/ w-mech w-tot)
                'splash-siege (/ w-splash w-tot)
                'flyer-harass (/ w-flyer w-tot)
                'capital-air (/ w-cap w-tot)))))

;; -----------------------------------------------------------------------------
;; Bilateral Attrition & Permanent Lost-Resource Ledger (`owm-bilateral-attrition`)
;; -----------------------------------------------------------------------------
;; Returns cumulative + sliding 60.0s (`1344`-frame) permanent resource losses
;; across workers, combat/support army, and structures for both sides (strictly
;; excluding temporary/free summons), plus net trade differentials and the
;; Laplace-smoothed 60s trade ratio.

(define DEFAULT-BILATERAL-ATTRITION
  (hasheq 'own-workers-lost 0
          'own-army-val-lost 0
          'own-struct-val-lost 0
          'own-total-resources-lost 0
          'own-recent-60s-lost-val 0
          'enemy-workers-killed 0
          'enemy-army-val-killed 0
          'enemy-struct-val-destroyed 0
          'enemy-total-resources-lost 0
          'enemy-recent-60s-killed-val 0
          'net-workers-killed-diff 0
          'net-army-trade-diff 0
          'net-resources-lost-diff 0
          'rolling-60s-trade-ratio 1.0)) ; physics: 1.0 neutral trade parity

(define (owm-nonneg-int ht k fallback)
  (if (hash? ht)
      (let ([v (hash-ref ht k fallback)])
        (if (and (real? v) (not (nan? v)) (not (infinite? v)))
            (max 0 (exact-round v))
            fallback))
      fallback))

(define (owm-bilateral-attrition belief #:frame [kw-frame #f])
  (if (not belief)
      DEFAULT-BILATERAL-ATTRITION
      (let* ([ring-st (owm-resolve-ring-state belief)]
             [sum (owm-resolve-summary belief)]
             [src-ht (cond [(hash? ring-st) ring-st]
                           [(hash? belief) belief]
                           [else #f])]
             [step-f (if (hash? src-ht) (owm-nonneg-int src-ht 'frame 0) 0)]
             [eff-f (owm-extract-belief-frame belief ring-st sum kw-frame)]
             [own-wk (owm-nonneg-int src-ht 'own-workers-lost 0)]
             [own-army (owm-nonneg-int src-ht 'own-army-val-lost 0)]
             [own-struct (owm-nonneg-int src-ht 'own-struct-val-lost 0)]
             [own-tot
              (max (+ (* 50 own-wk) own-army own-struct) ; physics: 50M per lost friendly worker
                   (owm-nonneg-int src-ht 'own-total-resources-lost 0))]
             [enemy-wk
              (max (owm-nonneg-int src-ht 'enemy-workers-killed 0)
                   (cond
                     [(owm-control-signals? belief) (owm-control-signals-workers-killed belief)]
                     [sum (opponent-world-summary-workers-killed sum)]
                     [(opponent-world-model? belief) (opponent-world-model-workers-killed belief)]
                     [else 0]))]
             [enemy-army (owm-nonneg-int src-ht 'enemy-army-val-killed 0)]
             [enemy-struct (owm-nonneg-int src-ht 'enemy-struct-val-destroyed 0)]
             [enemy-tot
              (max (+ (* 50 enemy-wk) enemy-army enemy-struct) ; physics: 50M per killed enemy worker
                   (owm-nonneg-int src-ht 'enemy-total-resources-lost 0))]
             [recompute-60s?
              (and (real? kw-frame)
                   (not (= eff-f step-f))
                   (hash? src-ht)
                   (or (hash-has-key? src-ht 'own-loss-events)
                       (hash-has-key? src-ht 'enemy-kill-events)))]
             [own-60s
              (if recompute-60s?
                  (for/sum ([ev (in-list (hash-ref src-ht 'own-loss-events '()))]
                            #:when (and (pair? ev)
                                        (exact-integer? (car ev))
                                        (exact-integer? (cdr ev))
                                        (>= eff-f (car ev))
                                        (<= (- eff-f (car ev)) 1344))) ; physics: 1344 frames = 60.0s Faster window
                    (cdr ev))
                  (owm-nonneg-int src-ht 'own-recent-60s-lost-val 0))]
             [enemy-60s
              (if recompute-60s?
                  (for/sum ([ev (in-list (hash-ref src-ht 'enemy-kill-events '()))]
                            #:when (and (pair? ev)
                                        (exact-integer? (car ev))
                                        (exact-integer? (cdr ev))
                                        (>= eff-f (car ev))
                                        (<= (- eff-f (car ev)) 1344))) ; physics: 1344 frames = 60.0s Faster window
                    (cdr ev))
                  (owm-nonneg-int src-ht 'enemy-recent-60s-killed-val 0))]
             [net-wk-diff (- enemy-wk own-wk)]
             [net-army-diff (- enemy-army own-army)]
             [net-res-diff (- enemy-tot own-tot)]
             [r60-ratio
              (/ (+ (exact->inexact enemy-60s) 100.0) ; governor-param: 100.0 Laplace smoothing pseudocount
                 (+ (exact->inexact own-60s) 100.0))]) ; governor-param: 100.0 Laplace smoothing pseudocount
        (hasheq 'own-workers-lost own-wk
                'own-army-val-lost own-army
                'own-struct-val-lost own-struct
                'own-total-resources-lost own-tot
                'own-recent-60s-lost-val own-60s
                'enemy-workers-killed enemy-wk
                'enemy-army-val-killed enemy-army
                'enemy-struct-val-destroyed enemy-struct
                'enemy-total-resources-lost enemy-tot
                'enemy-recent-60s-killed-val enemy-60s
                'net-workers-killed-diff net-wk-diff
                'net-army-trade-diff net-army-diff
                'net-resources-lost-diff net-res-diff
                'rolling-60s-trade-ratio r60-ratio))))

;; Placed at module tail so keyword-application lift indices of all pre-existing
;; exported functions above remain 100% invariant against pre-compiled `.zo` dependents.
(define (owm-eval-state-net-step our-r en-r f-sec frame
                                 our-wk our-b our-arm-w
                                 own-lost en-killed en-wk-k zb-cnt
                                 conf-b empty-p unsc-p conf-g dep-g dec-wk
                                 prim-p tech-p tech-tier seen-u
                                 vis-w vis-unw ret-w
                                 dt-home dt-combat nat-d third-d aggro scouted-main?)
  (define feats
    (make-owm-obs-features
     #:our-race our-r
     #:enemy-race en-r
     #:elapsed-sec f-sec
     #:frame frame
     #:our-workers our-wk
     #:our-bases our-b
     #:our-army-val-weighted our-arm-w
     #:own-total-resources-lost own-lost
     #:confirmed-enemy-resources-killed en-killed
     #:confirmed-enemy-workers-killed en-wk-k
     #:seen-zerg-foundation-bldgs zb-cnt
     #:confirmed-enemy-bases conf-b
     #:recent-confirmed-empty-pads empty-p
     #:stale-unscouted-pads unsc-p
     #:confirmed-enemy-gases conf-g
     #:confirmed-or-depleted-gas dep-g
     #:decayed-seen-enemy-workers dec-wk
     #:seen-primary-prod prim-p
     #:seen-tech-prod tech-p
     #:seen-tech-tier tech-tier
     #:seen-enemy-upgrades seen-u
     #:visible-enemy-army-val-weighted vis-w
     #:fog-retained-army-val-weighted ret-w
     #:dt-since-enemy-main-or-nat-seen dt-home
     #:dt-since-enemy-combat-seen dt-combat
     #:nat-delay-sec nat-d
     #:third-delay-sec third-d
     #:early-aggro-signal aggro))
  (define x (owm-obs-features->flvector feats))
  (define production (+ prim-p tech-p))
  (values
   (evaluate-owm-state-net-flvec
    x
    #:visible-army-val-weighted vis-w
    #:visible-army-val-unweighted vis-unw
    #:confirmed-bases conf-b
    #:confirmed-gases conf-g
    #:seen-prod-count production
    #:scouted-enemy-main? scouted-main?
    #:seen-upgrades seen-u)
   (owm-training-frame frame x vis-w vis-unw conf-b conf-g production
                       scouted-main? seen-u ret-w dt-combat)))

;; Continuous [0.78, 0.96] rush/aggression posterior floor for multi-Reaper pressure
;; and sustained Reaper-heavy compositions (placed at module tail with fixed arity
;; so all pre-existing exported lift indices remain 100% invariant).
(define (compute-reaper-rush-posterior-floor unit-counts frame recent-comp)
  (if (not (hash? unit-counts))
      0.0
      (let* ([fr (if (real? frame) (max 0.0 (exact->inexact frame)) 0.0)]
             [f-sec (/ fr 22.4)] ; physics: 22.4 Faster loops/sec
             [cur-reapers
              (let ([v (hash-ref unit-counts 'reaper 0)])
                (if (real? v) (max 0.0 (exact->inexact v)) 0.0))]
             [rec-reapers
              (if (hash? recent-comp)
                  (let ([p (hash-ref recent-comp 'reaper #f)])
                    (if (and (pair? p) (real? (car p)) (exact-integer? (cdr p)))
                        (let ([age-s (/ (max 0.0 (- fr (exact->inexact (cdr p)))) 22.4)]) ; physics: 22.4 Faster loops/sec
                          (if (<= age-s 180.0) ; pro-data: 180s fog retention horizon
                              (* (max 0.0 (exact->inexact (car p))) (expt 0.5 (/ age-s 150.0)))
                              0.0))
                        0.0))
                  0.0)]
             [eff-reapers (max cur-reapers rec-reapers)])
        (if (< eff-reapers 2.0) ; pro-data: 1 scouting Reaper is standard macro opening
            0.0
            (let-values ([(reaper-val non-reaper-val)
                          (for/fold ([rv (* eff-reapers 125.0)] [nrv 0.0]) ; physics: 50M + 1.5*50G = 125 weighted Reaper value
                                    ([(ut raw-cnt) (in-hash unit-counts)])
                            (cond
                              [(or (not (symbol? ut))
                                   (eq? ut 'reaper)
                                   (hash-has-key? WORKER-SYM-SET ut)
                                   (hash-has-key? FREE-SUMMON-SET ut)
                                   (hash-has-key? NONCOMBAT-UNIT-SET ut)
                                   (hash-has-key? TOWNHALL-SYM-SET ut)
                                   (hash-has-key? GEYSER-BLDG-SYM-SET ut))
                               (values rv nrv)]
                              [else
                               (define c (if (real? raw-cnt) (max 0.0 (exact->inexact raw-cnt)) 0.0))
                               (if (<= c 0.0)
                                   (values rv nrv)
                                   (let ([uval (* c (max 50.0 (+ (exact->inexact (max 0 (sc2-min-cost ut)))
                                                                 (* 1.5 (exact->inexact (max 0 (sc2-gas-cost ut)))))))]) ; physics: 1.0*M + 1.5*G combat value
                                     (values rv (+ nrv uval))))]))])
              (define tot-val (+ reaper-val non-reaper-val))
              (define reaper-share (if (> tot-val 0.0) (/ reaper-val tot-val) 0.0))
              (define active-reaper-rush?
                (or (>= reaper-share 0.35) ; pro-data: >= 35% army value in Reapers indicates committed Reaper play
                    (and (< f-sec 360.0)   ; pro-data: < 360s multi-Reaper opening aggression window
                         (or (>= reaper-share 0.25)
                             (< non-reaper-val 500.0))))) ; pro-data: < 500 non-Reaper combat value before transition
              (if (not active-reaper-rush?)
                  0.0
                  (let* ([cnt-excess (max 0.0 (- eff-reapers 2.0))]
                         [prod-rate-pm
                          (if (> f-sec 40.0)
                              (/ (* 60.0 eff-reapers) (max 50.0 (- f-sec 35.0))) ; physics: Reapers/min after 35s Barracks start
                              (* 1.5 eff-reapers))]
                         [rate-term (tanh (/ (max 0.0 (- prod-rate-pm 1.2)) 4.5))] ; pro-data: multi-Barracks Reaper rate scale
                         [share-term (max 0.0 (min 1.0 (/ (- reaper-share 0.30) 0.70)))] ; physics: [0,1] normalized share excess
                         [ramp (tanh (+ (* 0.19 cnt-excess)
                                        (* 0.30 rate-term)
                                        (* 0.16 share-term)))]
                         [raw-p (+ 0.78 (* 0.18 ramp))]) ; governor-param: continuous [0.78, 0.96] rush posterior band
                    (max 0.78 (min 0.96 raw-p)))))))))

;; W70-P0-1: Placed at module tail with positional arguments so all pre-existing
;; exported keyword-application lift indices remain 100% invariant.

;; Augments observed/inferred upgrade symbols up to `target-cnt` from `owm-state-net` Head 6
;; under fog staleness while strictly honoring SC2 research-time physics and 0/0 unit refutations.
(define (augment-owm-upgrades-from-net base-upgs target-cnt erace frame est-bases est-gases combat-units unupg-seen)
  (define s (mutable-seteq))
  (for ([u (in-list base-upgs)])
    (define nu (normalize-upg-sym u erace))
    (when nu (set-add! s nu)))
  (define f-sec (/ (exact->inexact (max 0 frame)) 22.4)) ; physics: 22.4 Faster loops/sec
  (define (not-refuted? cat-sym)
    (define lf (and (hash? unupg-seen) (hash-ref unupg-seen cat-sym #f)))
    (not (and (exact-integer? lf) (<= (- frame lf) 2016)))) ; pro-data: 90.0s (2016f) visible 0/0 refutation window
  (define (uc sym)
    (if (hash? combat-units) (hash-ref combat-units sym 0) 0))
  (define candidates
    (case erace
      [(Terran)
       (define mech-c (+ (uc 'siege-tank) (uc 'hellion) (uc 'hellbat) (uc 'thor) (uc 'cyclone)))
       (define bio-c (+ (uc 'marine) (uc 'marauder) (uc 'ghost)))
       (filter
        values
        (list (and (>= f-sec 330.0) (>= est-gases 1) (<= mech-c bio-c) 'stimpack) ; pro-data: 5:30 Terran Bio Stimpack
              (and (>= f-sec 390.0) (>= est-bases 2)
                   (if (> mech-c bio-c)
                       'terran-vehicle-weapons-1
                       (and (not-refuted? 'terran-inf-atk-0) 'terran-infantry-weapons-1))) ; pro-data: 6:30 +1 Weapons
              (and (>= f-sec 430.0) (>= est-gases 1) (<= mech-c bio-c)
                   (not-refuted? 'terran-marine-no-cs) 'combat-shield) ; pro-data: 7:10 Combat Shield
              (and (>= f-sec 490.0) (>= est-bases 2)
                   (if (> mech-c bio-c)
                       'terran-vehicle-plating-1
                       (and (not-refuted? 'terran-inf-arm-0) 'terran-infantry-armor-1))) ; pro-data: 8:10 +1 Armor
              (and (>= f-sec 610.0) (>= est-bases 3)
                   (if (> mech-c bio-c)
                       'terran-vehicle-weapons-2
                       (and (not-refuted? 'terran-inf-atk-0) 'terran-infantry-weapons-2))) ; pro-data: 10:10 +2 Weapons
              (and (>= f-sec 690.0) (>= est-bases 3)
                   (if (> mech-c bio-c)
                       'terran-vehicle-plating-2
                       (and (not-refuted? 'terran-inf-arm-0) 'terran-infantry-armor-2)))))] ; pro-data: 11:30 +2 Armor
      [(Protoss)
       (define stalk-c (uc 'stalker))
       (define zeal-c (uc 'zealot))
       (filter
        values
        (list (and (>= f-sec 235.0) (>= est-gases 1) 'warp-gate-research) ; pro-data: ~3:55 Warp Gate completion
              (and (>= f-sec 390.0) (>= est-bases 2)
                   (not-refuted? 'protoss-ground-atk-0) 'protoss-ground-weapons-1) ; pro-data: 6:30 +1 Ground Weapons
              (and (>= f-sec 435.0) (>= est-bases 2) (>= est-gases 2)
                   (if (> stalk-c zeal-c) 'blink 'charge)) ; pro-data: ~7:15 Twilight Blink/Charge
              (and (>= f-sec 525.0) (>= est-bases 3) 'protoss-ground-armor-1) ; pro-data: ~8:45 +1 Ground Armor
              (and (>= f-sec 620.0) (>= est-bases 3)
                   (not-refuted? 'protoss-ground-atk-0) 'protoss-ground-weapons-2) ; pro-data: ~10:20 +2 Ground Weapons
              (and (>= f-sec 720.0) (>= est-bases 3) 'protoss-ground-armor-2)))] ; pro-data: ~12:00 +2 Ground Armor
      [(Zerg)
       (define mis-c (+ (uc 'roach) (uc 'ravager) (uc 'hydralisk) (uc 'lurker)))
       (define mel-c (+ (uc 'zergling) (uc 'baneling) (uc 'ultralisk)))
       (filter
        values
        (list (and (>= f-sec 240.0) (>= est-gases 1) 'zergling-movementspeed) ; pro-data: 4:00 Metabolic Boost
              (and (>= f-sec 390.0) (>= est-bases 2) (>= est-gases 2)
                   (if (>= mis-c (max 1 mel-c))
                       (and (not-refuted? 'zerg-missile-atk-0) 'zerg-missile-weapons-1)
                       (and (not-refuted? 'zerg-melee-atk-0) 'zerg-melee-weapons-1))) ; pro-data: 6:30 +1 Zerg Weapons
              (and (>= f-sec 470.0) (>= est-bases 3) (>= est-gases 3)
                   (not-refuted? 'zerg-ground-arm-0) 'zerg-ground-carapace-1) ; pro-data: ~7:50 +1 Carapace
              (and (>= f-sec 590.0) (>= est-bases 3) (>= est-gases 4)
                   (if (>= mis-c (max 1 mel-c))
                       (and (not-refuted? 'zerg-missile-atk-0) 'zerg-missile-weapons-2)
                       (and (not-refuted? 'zerg-melee-atk-0) 'zerg-melee-weapons-2))) ; pro-data: ~9:50 +2 Zerg Weapons
              (and (>= f-sec 650.0) (>= est-bases 3) (>= est-gases 4)
                   (not-refuted? 'zerg-ground-arm-0) 'zerg-ground-carapace-2)))] ; pro-data: ~10:50 +2 Carapace
      [else '()]))
  (for ([cand (in-list candidates)]
        #:when (< (set-count s) target-cnt))
    (set-add! s cand))
  (dedup-generic-tier1-upgrades! s)
  (sort (set->list s) symbol<?))

;; Canonical neural-calibrated 5-clade combat value posterior (`'bio-light`,
;; `'armored-mech-robo`, `'splash-siege`, `'flyer-harass`, `'capital-air`) summing to `1.0`.
(define (owm-calibrated-clade-shares belief [our-race #f] [frame #f])
  (owm-observed-clade-shares belief #:our-race our-race #:frame frame))

(define OWM-COUNT-EQUIV-SYMS-HT
  (hasheq
   'viking               '(viking viking-fighter)
   'viking-fighter       '(viking viking-fighter)
   'viking-assault       '(viking-assault viking)
   'siege-tank           '(siege-tank siege-tank-sieged)
   'siege-tank-sieged    '(siege-tank siege-tank-sieged)
   'widow-mine           '(widow-mine widow-mine-burrowed)
   'widow-mine-burrowed  '(widow-mine widow-mine-burrowed)
   'thor                 '(thor thor-ap)
   'thor-ap              '(thor thor-ap)
   'liberator            '(liberator liberator-ag)
   'liberator-ag         '(liberator liberator-ag)
   'lurker               '(lurker lurker-mp lurker-burrowed lurker-mp-burrowed)
   'lurker-mp            '(lurker lurker-mp lurker-burrowed lurker-mp-burrowed)
   'lurker-burrowed      '(lurker lurker-mp lurker-burrowed lurker-mp-burrowed)
   'lurker-mp-burrowed   '(lurker lurker-mp lurker-burrowed lurker-mp-burrowed)
   'warp-prism           '(warp-prism warp-prism-phasing)
   'warp-prism-phasing   '(warp-prism warp-prism-phasing)
   'brood-lord           '(brood-lord broodlord)
   'broodlord            '(brood-lord broodlord)
   'void-ray             '(void-ray voidray)
   'voidray              '(void-ray voidray)
   'roach                '(roach roach-burrowed)
   'roach-burrowed       '(roach roach-burrowed)
   'zergling             '(zergling zergling-burrowed)
   'zergling-burrowed    '(zergling zergling-burrowed)
   'baneling             '(baneling baneling-burrowed)
   'baneling-burrowed    '(baneling baneling-burrowed)
   'ravager              '(ravager ravager-burrowed)
   'ravager-burrowed     '(ravager ravager-burrowed)
   'hydralisk            '(hydralisk hydralisk-burrowed)
   'hydralisk-burrowed   '(hydralisk hydralisk-burrowed)
   'infestor             '(infestor infestor-burrowed)
   'infestor-burrowed    '(infestor infestor-burrowed)
   'swarm-host           '(swarm-host swarm-host-mp swarm-host-burrowed swarmhost)
   'swarm-host-mp        '(swarm-host swarm-host-mp swarm-host-burrowed swarmhost)
   'swarm-host-burrowed  '(swarm-host swarm-host-mp swarm-host-burrowed swarmhost)
   'swarmhost            '(swarm-host swarm-host-mp swarm-host-burrowed swarmhost)
   'ultralisk            '(ultralisk ultralisk-burrowed)
   'ultralisk-burrowed   '(ultralisk ultralisk-burrowed)
   'queen                '(queen queen-burrowed)
   'queen-burrowed       '(queen queen-burrowed)
   'observer             '(observer observer-siege-mode)
   'observer-siege-mode  '(observer observer-siege-mode)
   'overseer             '(overseer overseer-siege-mode)
   'overseer-siege-mode  '(overseer overseer-siege-mode)
   'lurker-den           '(lurker-den lurker-den-mp)
   'lurker-den-mp        '(lurker-den lurker-den-mp)
   'starport-techlab     '(starport-techlab starport-tech-lab)
   'starport-tech-lab    '(starport-techlab starport-tech-lab)
   'barracks-techlab     '(barracks-techlab barracks-tech-lab)
   'barracks-tech-lab    '(barracks-techlab barracks-tech-lab)
   'factory-techlab      '(factory-techlab factory-tech-lab)
   'factory-tech-lab     '(factory-techlab factory-tech-lab)
   'supply-depot         '(supply-depot supply-depot-lowered)
   'supply-depot-lowered '(supply-depot supply-depot-lowered)
   'spire                '(spire greater-spire)
   'lair                 '(lair hive)
   'gateway              '(gateway warp-gate warpgate)
   'warp-gate            '(warp-gate warpgate)
   'warpgate             '(warp-gate warpgate)
   'barracks             '(barracks barracks-flying)
   'factory              '(factory factory-flying)
   'starport             '(starport starport-flying)))

(define OWM-MODE-SUBSTATE-SET
  (hasheq 'widow-mine-burrowed #t
          'lurker-burrowed #t
          'lurker-mp-burrowed #t
          'warp-prism-phasing #t
          'siege-tank-sieged #t
          'thor-ap #t
          'liberator-ag #t
          'viking-assault #t))

;; Mirrors `FP-SYM-ALIAS` in `frame-perception.rkt` so summing `fp-enemy-count`
;; across equivalence classes never double-counts two symbols referencing the same FP bucket.
(define OWM-FP-BUCKET-ALIAS-HT
  (hasheq 'lurker-mp 'lurker
          'lurker-mp-burrowed 'lurker-burrowed
          'lurker-mp-egg 'lurker-egg
          'lurker-den-mp 'lurker-den
          'swarm-host-mp 'swarm-host
          'swarm-host-burrowed-mp 'swarm-host-burrowed
          'swarmhost 'swarm-host
          'viking-fighter 'viking
          'voidray 'void-ray
          'broodlord 'brood-lord
          'warpgate 'warp-gate
          'barracks-tech-lab 'barracks-techlab
          'factory-tech-lab 'factory-techlab
          'starport-tech-lab 'starport-techlab
          'command-center-flying 'command-center
          'orbital-command-flying 'orbital-command
          'barracks-flying 'barracks
          'factory-flying 'factory
          'starport-flying 'starport
          'supply-depot-lowered 'supply-depot))

;; Canonical fog-safe enemy unit & tech/building count accessor.
;; Takes `max` over live visible `frame-perception` (`fp-enemy-count`), OWM fog-retained
;; `owm-calibrated-unit-counts`, remembered `known-unit-counts` / `known-bldg-counts`,
;; and unit-implied `opponent-world-model-implied-tech-set` (excluding destroyed tech),
;; so downstream layers never drop enemy threats/tech to 0 when units step into fog.
(define *owm-fp-buckets-memo-ht* (make-hasheq))

(define (owm-fp-buckets-for-sym sym eq-syms)
  (or (hash-ref *owm-fp-buckets-memo-ht* sym #f)
      (let* ([raw-fp-syms (if (hash-has-key? OWM-MODE-SUBSTATE-SET sym) (list sym) eq-syms)]
             [bs (remove-duplicates
                  (map (lambda (s) (hash-ref OWM-FP-BUCKET-ALIAS-HT s s)) raw-fp-syms)
                  eq?)])
        (hash-set! *owm-fp-buckets-memo-ht* sym bs)
        bs)))

(define (owm-or-fp-enemy-count owm fp sym)
  (if (not (symbol? sym))
      0
      (let* ([eq-syms (hash-ref OWM-COUNT-EQUIV-SYMS-HT sym (list sym))]
             [fp-buckets (owm-fp-buckets-for-sym sym eq-syms)]
             [fp-cnt
              (if (frame-perception? fp)
                  (for/sum ([b (in-list fp-buckets)])
                    (max 0 (fp-enemy-count fp b)))
                  0)])
        (if (not owm)
            fp-cnt
            (let* ([ring-st (owm-resolve-ring-state owm)]
                   [sum (owm-resolve-summary owm)]
                   [cal-uht (owm-calibrated-unit-counts owm)]
                   [known-uht
                    (cond
                      [sum (opponent-world-summary-known-unit-counts sum)]
                      [(opponent-world-model? owm)
                       (define h (make-hasheq))
                       (for ([rec (in-hash-values (opponent-world-model-known-units owm))])
                         (hash-update! h (tracked-enemy-unit-type rec) add1 0))
                       h]
                      [(hash? owm)
                       (cond
                         [(hash? (hash-ref owm 'known-unit-counts #f)) (hash-ref owm 'known-unit-counts)]
                         [(hash? (hash-ref owm 'units #f)) (hash-ref owm 'units)]
                         [else owm])]
                      [else #f])]
                   [known-bht
                    (cond
                      [(and (hash? ring-st) (hash? (hash-ref ring-st 'known-bldg-counts #f)))
                       (hash-ref ring-st 'known-bldg-counts)]
                      [sum (opponent-world-summary-known-bldg-counts sum)]
                      [(opponent-world-model? owm)
                       (define h (make-hasheq))
                       (for ([rec (in-hash-values (opponent-world-model-known-bldgs owm))])
                         (hash-update! h (tracked-enemy-bldg-canon-type rec) add1 0))
                       h]
                      [(hash? owm)
                       (cond
                         [(hash? (hash-ref owm 'known-bldg-counts #f)) (hash-ref owm 'known-bldg-counts)]
                         [(hash? (hash-ref owm 'buildings #f)) (hash-ref owm 'buildings)]
                         [else #f])]
                      [else #f])]
                   [implied-cnt
                    (if (opponent-world-model? owm)
                        (let ([iset (opponent-world-model-implied-tech-set owm)]
                              [dset (opponent-world-model-destroyed-tech-set owm)])
                          (if (for/or ([s (in-list eq-syms)])
                                (and (set-member? iset s)
                                     (not (set-member? dset s))))
                              1
                              0))
                        0)]
                   [sum-ht
                    (lambda (ht)
                      (if (hash? ht)
                          (for/sum ([s (in-list eq-syms)])
                            (define v (hash-ref ht s 0))
                            (if (and (real? v) (> v 0) (not (nan? v)) (not (infinite? v)))
                                (inexact->exact (round v))
                                0))
                          0))])
              (max fp-cnt
                   (sum-ht cal-uht)
                   (sum-ht known-uht)
                   (sum-ht known-bht)
                   implied-cnt))))))



