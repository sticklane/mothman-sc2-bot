#lang racket/base

;; =============================================================================
;; Stage 3 Controller: Worker, Expansion & TownHall Governor
;; (`lib/macro/worker-and-expand-governor.rkt`)
;;
;;   1. Computes posture and OWM arrival safety floor (`army-safety-floor`).
;;   2. Computes `W* = min(bo_cap, endgame_cap, ceil(pro_curve), W_phys + W_buf)`,
;;      eliminating 1-base/2-base worker overproduction under pressure.
;;   3. Enforces Zerg shared-larva safety yielding vs P/T disjoint-townhall training.
;;   4. Runs the 4-trigger expansion controller (pro/OWM curve, exact patch-halving
;;      horizon `fp-base-half-depletion-horizon-sec`, `owm-offensive-map-pin?`
;;      saturation, and >= 1000M bank surge), bare-CC Orbital/PF morphs, and
;;      demand-driven Vespene geyser construction (`pro-target-geysers-at`).
;; =============================================================================

(require racket/list
         racket/math
         "../../builds/schema.rkt"
         "../sc2-game-constants.rkt"
         "../perception/frame-perception.rkt"
         "../opponent-world-model.rkt"
         "../plan/pro-curves.rkt"
         "../plan/endgame-supply-cycling.rkt"
         "macro-types.rkt"
         "tech-dag.rkt"
         "resource-ledger.rkt"
         (only-in "bo-executor.rkt"
                  BO-HOME-THREAT-VAL-34
                  fp-home-threat-values
                  verified-proxy-or-missing-prod?
                  verified-enemy-stopped-expanding?))

(provide (struct-out worker-expand-plan)
         plan-worker-and-expand!
         run-worker-training!)

(define WE-SAFETY-PARITY-FACTOR       0.90)   ; governor-param: 0.90 Lanchester defender advantage parity
(define WE-PINNED-SAT-THRESH          0.68)   ; pro-data: 0.68 mineral saturation expand trigger when pinning enemy
(define WE-STANDARD-SAT-THRESH        0.85)   ; pro-data: 0.85 mineral saturation expand trigger
(define WE-BANK-SURGE-EXPAND-MIN      1000)   ; physics: >= 1000M on >= 2 bases triggers surge expansion
(define WE-DUAL-EXPAND-BANK-MIN       1800)   ; physics: >= 1800M bank allows 2 concurrent expansions
(define WE-OVERSAT-BUFFER-PER-BASE    4)      ; physics: 4 pre-trained workers/base ready to transfer on expand finish
(define WE-PENDING-BASE-PRETRAIN-MAX  8)      ; physics: up to 8 pre-trained workers for nearly-done expansion
(define WE-PT-SURVIVAL-MIN-CUTOFF     150)    ; physics: < 150M under acute home breach pauses Probe/SCV for defender
(define WE-GEYSER-MIN-STARVED-CUTOFF  135)    ; physics: < 135M with surplus gas suppresses new geyser builds
(define WE-GEYSER-SURPLUS-GAS-CUTOFF  260)    ; physics: >= 260G surplus gas while mineral-poor pauses geysers
(define WE-ORBITAL-MAX-BASES          3)      ; pro-data: bases 1..3 morph to Orbital Command; 4th+ frontier -> PF

(struct worker-expand-plan
  (posture               ;; Symbol
   worker-target         ;; Exact-Nonnegative-Integer
   target-bases          ;; Exact-Positive-Integer
   army-safety-floor     ;; Flonum
   ally-army-supply      ;; Flonum
   zerg-yield-larva?)    ;; Boolean
  #:transparent)

(define (ht-int ht k [d 0])
  (if (hash? ht)
      (let ([v (hash-ref ht k d)])
        (if (real? v) (max 0 (inexact->exact (floor v))) d))
      d))

(define (ht-fl ht k [d 0.0])
  (if (hash? ht)
      (let ([v (hash-ref ht k d)])
        (if (and (real? v) (< v +inf.0) (> v -inf.0))
            (max 0.0 (exact->inexact v))
            d))
      d))

(define (clamp-fl v lo hi)
  (max lo (min hi (exact->inexact v))))

(define (resolve-owm-summary owm)
  (cond
    [(opponent-world-summary? owm) owm]
    [(opponent-world-model? owm) (opponent-world-model-last-summary owm)]
    [else #f]))

(define (estimate-ally-army-supply input)
  (define fp (macro-step-input-perception input))
  (cond
    [(and (frame-perception? fp) (> (fp-ally-army-supply fp) 0.0))
     (exact->inexact (fp-ally-army-supply fp))]
    [else
     (define workers (+ (macro-step-input-mineral-harvesters input)
                        (macro-step-input-gas-harvesters input)))
     (max 0.0 (exact->inexact (- (macro-step-input-supply-used input) workers)))]))

(define (reservation-has-expand? ledger)
  (for/or ([r (in-list (resource-ledger-reservations ledger))])
    (eq? (ledger-request-action-kind (ledger-reservation-req r)) 'expand)))

(define (plan-worker-and-expand! st ledger input bo-front)
  (define race (macro-step-input-race input))
  (define enemy-race (macro-step-input-enemy-race input))
  (define frame (macro-step-input-frame input))
  (define sec (/ (exact->inexact frame) SC2-FASTER-FPS))
  (define rdy (macro-step-input-ready-bldg-counts input))
  (define tot (macro-step-input-total-bldg-counts input))
  (define etas (macro-step-input-in-progress-etas-sec input))
  (define fp (macro-step-input-perception input))
  (define owm (macro-step-input-owm input))
  (define sum (resolve-owm-summary owm))
  (define sig (owm-build-control-signals owm))

  (define mw (max 0 (macro-step-input-mineral-harvesters input)))
  (define gw (max 0 (macro-step-input-gas-harvesters input)))
  (define workers
    (max (+ mw gw)
         (count-equivalent-units (macro-step-input-unit-counts input)
                                 (race-worker-sym race))))

  (define r-bases
    (case race
      [(Zerg)    (count-equivalent-structures rdy 'hatchery)]
      [(Protoss) (count-equivalent-structures rdy 'nexus)]
      [else      (count-equivalent-structures rdy 'command-center)]))
  (define t-bases
    (case race
      [(Zerg)    (count-equivalent-structures tot 'hatchery)]
      [(Protoss) (count-equivalent-structures tot 'nexus)]
      [else      (count-equivalent-structures tot 'command-center)]))
  (define pend-bases (max 0 (- t-bases r-bases)))

  (define geyser-sym (race-geyser-sym race))
  (define r-geysers
    (+ (ht-int rdy geyser-sym)
       (ht-int rdy (string->symbol (string-append (symbol->string geyser-sym) "-rich")))))
  (define t-geysers
    (+ (ht-int tot geyser-sym)
       (ht-int tot (string->symbol (string-append (symbol->string geyser-sym) "-rich")))))
  (define rich-geysers
    (+ (if (frame-perception? fp) (fp-ally-rich-geyser-count fp) 0)
       (ht-int rdy (string->symbol (string-append (symbol->string geyser-sym) "-rich")))))

  ;; 1. OWM Arrival Safety Floor (`S_safe`) across Dim 1..6 signals
  (define ally-army-sup (estimate-ally-army-supply input))
  (define bel-enemy-sup
    (exact->inexact
     (max (owm-control-signals-believed-army-supply sig)
          (if sum (opponent-world-summary-believed-total-army-supply sum) 0))))
  (define imm-enemy-sup
    (exact->inexact
     (max (owm-control-signals-imminent-reachable-supply sig)
          (if sum (opponent-world-summary-imminent-reachable-supply sum) 0))))
  (define-values (home-val-34 _home-val-18 home-sup-34 real-home-threat?)
    (fp-home-threat-values fp))
  (define vis-near-sup
    (if real-home-threat?
        (max home-sup-34 (/ home-val-34 75.0)) ; physics: ~75 val/supply visible perimeter threat
        0.0))
  (define under-attack? real-home-threat?)
  (define nat-pro-sec
    (/ (exact->inexact (pro-natural-frame enemy-race race)) SC2-FASTER-FPS))
  (define enemy-stopped-exp?
    (and (>= sec nat-pro-sec)
         (or (owm-control-signals-stopped-expanding? sig)
             (and sum (opponent-world-summary-stopped-expanding? sum)))
         (verified-enemy-stopped-expanding? owm fp race enemy-race frame)))
  (define proxy-p
    (if (verified-proxy-or-missing-prod? owm fp enemy-race frame)
        (max 0.70 ; pro-data: >= 0.70 arrival probability on verified physical/scouted proxy
             (owm-inferred-proxy-rush-floor owm)
             (owm-control-signals-inferred-proxy-rush-floor sig))
        0.0))
  (define sat-ramp (clamp-fl (/ (exact->inexact (- workers 20)) 40.0) 0.15 0.85)) ; pro-data: 20->60 worker safety ramp
  (define p-arrival
    (max (if under-attack? 1.0 0.0)
         proxy-p
         (if enemy-stopped-exp? 0.95 0.0) ; pro-data: stopped-expanding opponent funnels resources to army
         sat-ramp))
  (define s-enemy-eff (max vis-near-sup imm-enemy-sup (* 0.85 bel-enemy-sup)))
  (define s-safe (* WE-SAFETY-PARITY-FACTOR s-enemy-eff p-arrival))

  ;; 2. Strategic Posture Resolution
  (define pb (and (bo-front-result? bo-front) (bo-front-result-active-playbook bo-front)))
  (define cheese-meta (and (bo-playbook? pb) (bo-playbook-cheese-meta pb)))
  (define forced-p (and (bo-front-result? bo-front) (bo-front-result-forced-posture bo-front)))
  (define turtle-cnt
    (max (owm-control-signals-enemy-siege-or-turtle-count sig)
         (if sum (opponent-world-summary-enemy-siege-or-turtle-count sum) 0)))
  (define enemy-est-bases
    (max 1
         (owm-estimated-enemy-bases owm)
         (if sum (opponent-world-summary-confirmed-bases sum) 1)))
  (define enemy-happy-bases
    (max 1 (if sum (opponent-world-summary-happy-expected-bases sum) enemy-est-bases)))
  (define enemy-est-workers
    (max 0 (if sum (opponent-world-summary-estimated-workers sum) 0)))
  (define enemy-workers-killed
    (max 0 (if sum (opponent-world-summary-workers-killed sum) 0)))
  (void enemy-happy-bases enemy-est-workers)

  (define posture
    (cond
      [(eq? forced-p 'defend-worker-rush) 'defend-worker-rush]
      [(or (eq? forced-p 'defend-rush)
           (and under-attack?
                (>= home-val-34 BO-HOME-THREAT-VAL-34)
                (< ally-army-sup (max 4.0 s-safe)))) ; physics: >= 175 val rush outnumbering local defenders
       'defend-rush]
      [(and cheese-meta (< sec (bo-cheese-meta-fallback-macro-sec cheese-meta)))
       'cheese-commit]
      [(and (>= turtle-cnt 3) (>= t-bases enemy-est-bases) (not under-attack?)) ; pro-data: >= 3 static/siege = turtle
       'anti-turtle]
      [(or (>= ally-army-sup (max 28.0 (* 1.25 (max 14.0 bel-enemy-sup)))) ; pro-data: >= 28 supply & >= 1.25x army advantage timing
           (and (>= enemy-workers-killed 8) (>= ally-army-sup s-safe))     ; pro-data: >= 8 worker kills punish window
           (owm-control-signals-swarm-host-cooldown-window? sig))
       'counter-timing]
      [else 'macro-expand]))
  (set-macro-engine-state-last-posture! st posture)

  ;; 3. 4-Trigger Expansion Controller (runs post-handoff, or emergency if 0 bases)
  (define handoff-active?
    (or (not (bo-front-result? bo-front))
        (bo-front-result-handoff-active? bo-front)))
  (define handoff (and (bo-front-result? bo-front) (bo-front-result-handoff bo-front)))
  (define max-bases-cap
    (cond
      [(and (eq? posture 'cheese-commit) cheese-meta)
       (bo-cheese-meta-max-bases cheese-meta)]
      [(and handoff (bo-handoff-spec-max-bases handoff))
       (bo-handoff-spec-max-bases handoff)]
      [else 8])) ; sc2-constant: max practical expansion pads per side

  (define scen-weights (owm-scenario-weights owm race))
  (define threat-covered? (>= ally-army-sup (* 0.85 s-safe)))
  (define pro-bases
    (pro-target-bases-at race enemy-race frame
                         #:scenario-weights (and (pair? scen-weights) scen-weights)
                         #:threat-covered? threat-covered?))
  (define zerg-ahead-bonus
    (if (and (eq? race 'Zerg)
             (or (< t-bases 3)
                 (>= workers (if (= t-bases 3) 40 48)))) ; pro-data: 40w before 4th Hatch, 48w before 5th+ Hatch
        1
        0))
  (define owm-match-bases
    (+ enemy-est-bases
       zerg-ahead-bonus
       (if (eq? posture 'anti-turtle) 1 0)))

  (define-values (min-half-deplete-sec expiring-bases _tot-rem-min)
    (if (frame-perception? fp)
        (fp-base-half-depletion-horizon-sec fp)
        (values +inf.0 0 0.0)))
  (define th-lead-sec (race-townhall-half-deplete-lead-sec race))
  (define patch-halving-due?
    (or (<= min-half-deplete-sec th-lead-sec) (> expiring-bases 0)))

  (define map-pinned? (owm-offensive-map-pin? fp owm))
  (define sat-thresh (if map-pinned? WE-PINNED-SAT-THRESH WE-STANDARD-SAT-THRESH))
  (define sat-ratio
    (/ (exact->inexact workers)
       (exact->inexact (max 1 (* SC2-IDEAL-WORKERS-PER-MINERAL-LINE (max 1 r-bases))))))
  (define sat-expand-due? (and (>= r-bases 1) (>= sat-ratio sat-thresh)))
  ;; Zerg open Larvae represent ~60M/Larva of immediate production capacity, not idle float!
  (define larva-spend-headroom
    (if (eq? race 'Zerg)
        (* 60 (ledger-open-slot-count ledger 'larva)) ; physics: ~60M/larva immediate morph capacity
        0))
  (define bank-surge-due?
    (and (>= r-bases 2)
         (>= (- (resource-ledger-avail-min ledger) larva-spend-headroom)
             WE-BANK-SURGE-EXPAND-MIN)))

  (define desired-bases-raw
    (max 1
         pro-bases
         (if threat-covered? owm-match-bases 1)
         (if (or patch-halving-due? sat-expand-due? bank-surge-due?)
             (add1 t-bases)
             t-bases)))
  (define target-bases (min max-bases-cap desired-bases-raw))

  (define max-pend-exp
    (if (>= (resource-ledger-avail-min ledger) WE-DUAL-EXPAND-BANK-MIN) 2 1))
  (define expand-safe?
    (and (not (memq posture '(defend-worker-rush defend-rush cheese-commit)))
         (or (= t-bases 0)
             (and (= t-bases 1) (not under-attack?)) ; pro-data: never lock peaceful 1-base macro out of natural
             threat-covered?
             (and (not under-attack?) (>= ally-army-sup (* 0.50 s-safe))) ; governor-param: peaceful map allows >= 0.50x s-safe expand
             map-pinned?
             bank-surge-due?)))

  (when (or (= t-bases 0)
            (and handoff-active?
                 expand-safe?
                 (< t-bases target-bases)
                 (< pend-bases max-pend-exp)))
    (define exp-sym (race-expand-sym race))
    (define exp-node (lookup-sc2-tech-node exp-sym))
    (define anchors (macro-step-input-anchors-xy input))
    (define exp-xy
      (and (hash? anchors)
           (cond
             [(= t-bases 1) (hash-ref anchors 'natural #f)]
             [(= t-bases 2) (hash-ref anchors 'third #f)]
             [else #f])))
    (define exp-req
      (ledger-request exp-sym
                      'worker-expand
                      'T1-core
                      'expand
                      (sc2-tech-node-min-cost exp-node)
                      0
                      0
                      'worker
                      0.0
                      1
                      exp-xy
                      (cond
                        [patch-halving-due? 'expand-patch-depletion]
                        [bank-surge-due?    'expand-bank-surge]
                        [sat-expand-due?    'expand-saturation]
                        [else               'expand-pro-curve])))
    (unless (ledger-try-commit! ledger exp-req)
      (ledger-reserve! ledger exp-req)))

  ;; 4. Terran Bare Command Center Morphs (`orbital-command` on 1..3, `planetary-fortress` on 4+)
  ;; Pause greedy 150M Orbital morphs during active rush defense unless bank >= 350M (`econ-20..22`).
  (when (and (eq? race 'Terran)
             (> (ledger-open-slot-count ledger 'townhall-bare) 0)
             (or (not (memq posture '(defend-worker-rush defend-rush)))
                 (>= (resource-ledger-avail-min ledger) 350))) ; physics: >= 350M covers defenders + Bunker + OC
    (define morph-sym
      (if (and (>= r-bases (add1 WE-ORBITAL-MAX-BASES))
               (> (count-equivalent-structures rdy 'engineering-bay) 0))
          'planetary-fortress
          (and (> (count-equivalent-structures rdy 'barracks) 0)
               'orbital-command)))
    (when morph-sym
      (define mnode (lookup-sc2-tech-node morph-sym))
      (define mreq
        (ledger-request morph-sym
                        'worker-expand
                        'T1-core
                        'morph-bldg
                        (sc2-tech-node-min-cost mnode)
                        (sc2-tech-node-gas-cost mnode)
                        0
                        'townhall-bare
                        (tech-node-slot-duration-sec mnode)
                        1
                        #f
                        'morph-bare-townhall))
      (unless (ledger-try-commit! ledger mreq)
        (ledger-reserve! ledger mreq))))

  ;; 5. Physical + Pro-Curve Worker Target (`W*`)
  (define exp-active? (or (> pend-bases 0) (reservation-has-expand? ledger)))
  (define exp-sym (race-expand-sym race))
  (define th-build-sec
    (/ (exact->inexact (sc2-tech-node-build-frames (lookup-sc2-tech-node exp-sym)))
       SC2-FASTER-FPS))
  (define pend-eta (ht-fl etas exp-sym (* 0.5 th-build-sec)))
  (define pend-prog (clamp-fl (- 1.0 (/ pend-eta (max 1.0 th-build-sec))) 0.0 1.0))
  (define pretrain-pend
    (if (> pend-bases 0)
        (* pend-bases
           (inexact->exact
            (round (* (exact->inexact WE-PENDING-BASE-PRETRAIN-MAX)
                      (clamp-fl (/ (- pend-prog 0.35) 0.65) 0.0 1.0))))) ; physics: ramp worker pre-train over final 65% of TH build
        0))
  (define std-g (max 0 (- r-geysers rich-geysers)))
  (define w-phys
    (+ (* SC2-IDEAL-WORKERS-PER-MINERAL-LINE (max 1 r-bases))
       (* SC2-IDEAL-WORKERS-PER-GEYSER std-g)
       (* 2 rich-geysers) ; physics: rich geyser saturates efficiently with ~2 harvesters
       pretrain-pend))
  ;; Opening pre-natural 1-base grace: allow up to 21 workers before 2:45 while ramping to natural
  (define opening-nat-grace
    (if (and (= r-bases 1) (< frame 3696) (not (eq? posture 'defend-rush))) ; pro-data: <= 2:45 1-base FE ramp
        (max 0 (- 21 w-phys)) ; pro-data: 20-21 worker 1-base FE natural timing
        0))
  (define w-buf
    (if exp-active?
        (max opening-nat-grace (* 3 (max 1 r-bases))) ; physics: 3-worker transfer buffer per ready base while expanding
        opening-nat-grace))

  ;; Only blend defensive/cheese `scen-weights` into worker target when actively defending
  ;; a rush or executing a cheese; in standard macro, track the clean pro macro worker curve!
  (define pro-w0
    (pro-target-workers-at race enemy-race frame
                           #:scenario-weights
                           (and (memq posture '(defend-worker-rush defend-rush cheese-commit))
                                (pair? scen-weights)
                                scen-weights)))
  ;; Avoid 0s->120s linear-interpolation worker pause before 2:10 during opening BO ramp
  (define pro-w
    (if (and (not handoff-active?)
             (not cheese-meta)
             (not (eq? posture 'defend-rush))
             (< frame 2912)) ; pro-data: < 2:10 opening continuous worker ramp
        (max pro-w0 (+ 2.0 (pro-target-workers-at race enemy-race 2688))) ; pro-data: 2:00 knot + morph margin
        pro-w0))
  (define bo-w-cap
    (cond
      [(and (eq? posture 'cheese-commit) cheese-meta)
       (bo-cheese-meta-worker-cap cheese-meta)]
      [(and handoff
            (bo-handoff-spec-worker-cap handoff)
            (or (<= (bo-handoff-spec-worker-cap-release-sec handoff) 0.0)
                (< sec (bo-handoff-spec-worker-cap-release-sec handoff))))
       (bo-handoff-spec-worker-cap handoff)]
      [else #f]))
  (define race-macro-cap
    (case race
      [(Zerg)    76] ; pro-data: Zerg macro worker cap (<= 78 ceiling)
      [(Protoss) 70] ; pro-data: Protoss macro worker cap (<= 72 ceiling)
      [else      66])) ; pro-data: Terran macro worker cap (<= 68 ceiling, MULE-adjusted)
  (define raw-end-w-cap
    (compute-endgame-worker-cap
     race
     #:active-bases (max 1 r-bases)
     #:pending-bases pend-bases
     #:active-gases r-geysers
     #:pro-worker-target pro-w
     #:supply-used (macro-step-input-supply-used input)
     #:minerals (macro-step-input-minerals input)
     #:gas (macro-step-input-gas input)
     #:orbital-count (ht-int rdy 'orbital-command)
     #:rich-geyser-count rich-geysers
     #:live-workers workers
     #:cheese-worker-cap bo-w-cap))
  (define end-w-cap
    (if (or (>= frame 14784) ; pro-data: >= 11:00 endgame worker shedding window
            (>= (macro-step-input-supply-used input) 192)) ; physics: >= 192 maxout supply pinch
        (min race-macro-cap raw-end-w-cap)
        race-macro-cap))

  ;; Zerg structures consume a live Drone when morphed; keep +2 Drone morph-replacement lead
  ;; post-handoff (strictly bounded by `race-macro-cap` and physical slots).
  (define zerg-morph-lead
    (if (and (eq? race 'Zerg) handoff-active?) 2.0 0.0)) ; physics: 2-Drone structure-morph replacement buffer
  (define w-star
    (max SC2-STARTING-WORKERS
         (min (or bo-w-cap race-macro-cap)
              end-w-cap
              (inexact->exact (ceiling (+ pro-w zerg-morph-lead)))
              (+ w-phys w-buf))))

  ;; 6. Post-Handoff Demand-Driven Vespene Geysers
  (define gas-pull-active?
    (and (bo-front-result? bo-front)
         (> (bo-front-result-active-gas-pull-count bo-front) 0)))
  (define prev-flow (macro-engine-state-last-flow-report st))
  (define max-rdy-gas-rate-min (* 54.0 3.0 (exact->inexact r-geysers))) ; physics: 162 G/min per saturated geyser
  (define flow-wants-geyser?
    (and (flow-stoichiometry-report? prev-flow)
         (> (flow-stoichiometry-report-gas-demand-rate prev-flow)
            (* 1.12 (max 50.0 max-rdy-gas-rate-min)))))
  (define pro-geysers (pro-target-geysers-at race enemy-race frame workers t-bases))
  (define min-starved-surplus-gas?
    (and (< (macro-step-input-minerals input) WE-GEYSER-MIN-STARVED-CUTOFF)
         (>= (macro-step-input-gas input) WE-GEYSER-SURPLUS-GAS-CUTOFF)))
  (define max-geysers-by-workers
    (cond
      [(>= workers 66) 8] ; pro-data: >= 66 workers unlocks 7th-8th late-game geysers
      [(>= workers 50) 6] ; pro-data: >= 50 workers unlocks 5th-6th geysers (preserving 32+ mineral workers)
      [(>= workers 37) 4] ; pro-data: >= 37 workers unlocks 3rd-4th geysers
      [(>= workers 20) 2] ; pro-data: >= 20 workers unlocks 2nd geyser
      [else            1]))
  (define pend-geysers (max 0 (- t-geysers r-geysers)))

  (when (and handoff-active?
             (not gas-pull-active?)
             (not min-starved-surplus-gas?)
             (not (memq posture '(defend-worker-rush defend-rush)))
             (< t-geysers (min max-geysers-by-workers (* 2 (max 1 r-bases))))
             (< pend-geysers 2)
             (or (< t-geysers pro-geysers)
                 (and flow-wants-geyser? (< (macro-step-input-gas input) 250)))) ; physics: avoid extra geysers when floating >= 250G
    (define gnode (lookup-sc2-tech-node geyser-sym))
    (define greq
      (ledger-request geyser-sym
                      'worker-expand
                      'T2-macro
                      'build
                      (sc2-tech-node-min-cost gnode)
                      0
                      0
                      'worker
                      0.0
                      1
                      #f
                      'geyser-stoichiometry))
    (ledger-try-commit! ledger greq))

  ;; Zerg shared-larva safety rule: yield `'larva` to Stage 4 combat units first when under
  ;; active attack/rush or with < 6 army supply, without starving peaceful 3-base Drone
  ;; saturation against fog-of-war enemy economy estimates.
  (define zerg-yield-larva?
    (and (eq? race 'Zerg)
         (or (memq posture '(defend-worker-rush defend-rush))
             (and under-attack? (< ally-army-sup s-safe))
             (< ally-army-sup 6.0)))) ; governor-param: < 6 standing army supply yields Larva first

  (worker-expand-plan
   posture
   w-star
   target-bases
   s-safe
   ally-army-sup
   zerg-yield-larva?))

;; Commits batched worker training up to `worker-target` subject to safety & ledger slack.
(define (run-worker-training! ledger input plan)
  (define race (macro-step-input-race input))
  (define posture (worker-expand-plan-posture plan))
  (define w-star (worker-expand-plan-worker-target plan))
  (define s-safe (worker-expand-plan-army-safety-floor plan))
  (define ally-sup (worker-expand-plan-ally-army-supply plan))
  (define fp (macro-step-input-perception input))
  (define w-sym (race-worker-sym race))
  (define workers
    (max (+ (macro-step-input-mineral-harvesters input)
            (macro-step-input-gas-harvesters input))
         (count-equivalent-units (macro-step-input-unit-counts input) w-sym)))
  (define deficit (- w-star workers))

  ;; P/T disjoint-TownHall pause ONLY during acute home breach (`w18-tac-2` 12-Pool survival)
  (define pt-acute-pause?
    (and (not (eq? race 'Zerg))
         (or (eq? posture 'defend-worker-rush)
             (and (eq? posture 'defend-rush)
                  (< ally-sup s-safe)
                  (or (< (resource-ledger-avail-min ledger) WE-PT-SURVIVAL-MIN-CUTOFF)
                      (and (frame-perception? fp) (fp-enemy-near-th-26? fp)))))))

  (cond
    [(or (<= deficit 0)
         (eq? posture 'defend-worker-rush)
         pt-acute-pause?)
     0]
    [else
     (define w-node (lookup-sc2-tech-node w-sym))
     (define slot (resolve-producer-slot-for-node ledger w-sym))
     (define open-cnt (ledger-open-slot-count ledger slot))
     (define batch (min deficit (max 0 open-cnt)))
     (cond
       [(<= batch 0) 0]
       [else
        (define req
          (ledger-request w-sym
                          'worker-expand
                          'T2-macro
                          'train
                          (* batch (sc2-tech-node-min-cost w-node))
                          0
                          (* batch (sc2-tech-node-supply-cost w-node))
                          slot
                          (tech-node-slot-duration-sec w-node)
                          batch
                          #f
                          'worker-saturation))
        (define committed (ledger-try-commit! ledger req))
        (if committed (ledger-request-count committed) 0)])]))
