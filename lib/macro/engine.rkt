#lang racket/base

;; =============================================================================
;; Layer 2/3 Clean-Sheet Macro Engine Entry (`lib/macro/engine.rkt`)
;;
;; Single-authority, zero-global-state macro pipeline executing Stages 1..5
;; against `resource-ledger.rkt`, delegating macro caster energy to
;; `lib/plan/macro-ability-policy.rkt`, and synthesizing batched `macro-order`
;; directives plus a drop-in legacy compatibility projection.
;; =============================================================================

(require racket/format
         racket/list
         racket/math
         "../../builds/schema.rkt"
         "../sc2-game-constants.rkt"
         "../perception/frame-perception.rkt"
         "../opponent-world-model.rkt"
         (only-in "../plan/pro-curves.rkt" pro-natural-frame)
         "../plan/macro-ability-policy.rkt"
         "../plan/endgame-supply-cycling.rkt"
         "../neural/goal-cortex.rkt"
         "macro-types.rkt"
         "tech-dag.rkt"
         "resource-ledger.rkt"
         "supply-governor.rkt"
         (only-in "bo-executor.rkt"
                  fp-home-threat-values
                  fp-inner-home-threat-values
                  playbook-owns-pre16-supply?
                  reaper-expand-window?
                  build-bo-eval-world-and-scouts
                  run-bo-executor!
                  bo-exec-outcome-front-result
                  bo-exec-outcome-directives-by-sym
                  bo-exec-outcome-swap-orders)
         "worker-and-expand-governor.rkt"
         "counter-comp-solver.rkt"
         "infra-scaler.rkt")

(provide (all-from-out "macro-types.rkt")
         MACRO-GAS-STAFFING-BANK
         make-macro-engine-state
         reset-macro-engine-state!
         step-macro-engine!
         macro-step-output-goal-directive
         macro-step-output->legacy-decision)

(define *engine-comp-memo-table* (make-weak-hasheq))
(define *engine-step-memo-table* (make-weak-hasheq))
(define *engine-pending-cyber-table* (make-weak-hasheq))
(define *macro-output-directive-table* (make-weak-hasheq))

(define (macro-step-output-goal-directive out)
  (and (or (macro-step-output? out)
           (macro-engine-state? out))
       (hash-ref *macro-output-directive-table* out #f)))

(define (make-macro-engine-state)
  (macro-engine-state
   #f
   #f
   #f
   (make-hasheq)
   (hasheq)
   'macro-expand
   #f
   (make-macro-policy-latch)
   (hasheq)
   #f))

(define (reset-macro-engine-state! st)
  (set-macro-engine-state-active-playbook! st #f)
  (set-macro-engine-state-bo-branched-reason! st #f)
  (set-macro-engine-state-bo-handoff-active?! st #f)
  (hash-clear! (macro-engine-state-produced-units st))
  (set-macro-engine-state-prev-unit-counts! st (hasheq))
  (set-macro-engine-state-last-posture! st 'macro-expand)
  (set-macro-engine-state-cap-air-latched?! st #f)
  (reset-macro-policy-latch! (macro-engine-state-policy-latch st))
  (set-macro-engine-state-last-comp-mix! st (hasheq))
  (set-macro-engine-state-last-flow-report! st #f)
  (reset-ledger-stoichiometry-hysteresis! st)
  (reset-detector-cooldown-state! st)
  (hash-remove! *engine-comp-memo-table* st)
  (hash-remove! *engine-step-memo-table* st)
  (hash-remove! *engine-pending-cyber-table* st)
  (void))

(define (ht-int ht k [d 0])
  (if (hash? ht)
      (let ([v (hash-ref ht k d)])
        (if (real? v) (max 0 (inexact->exact (floor v))) d))
      d))

(define (ledger-request->macro-order req directives-by-sym r-upgs)
  (define sym (ledger-request-id req))
  (define slot (ledger-request-producer-slot req))
  (define dirs (and (hash? directives-by-sym) (hash-ref directives-by-sym sym #f)))
  (define placement
    ;; Keep the solver centered on the attacked mineral line. Auto placement
    ;; can re-center a natural's hint on the main or choose a different base.
    (cond [(eq? (ledger-request-reason req) 'first-raid-detector) 'mineral-line]
          [(eq? (ledger-request-reason req) 'home-static-anchor) 'in-main-safe]
          [(eq? (ledger-request-reason req) 'reaper-rush-main-battery) 'main]
          [(eq? (ledger-request-reason req) 'early-pool-wall-gateway) 'natural-wall]
          [dirs (bo-step-directives-placement dirs)]
          [else 'auto]))
  (define chrono?
    (and dirs (bo-step-directives-chrono? dirs) #t))
  (define kind
    (case (ledger-request-action-kind req)
      [(train)
       (if (and (eq? slot 'warp-gate)
                (or (memq 'warp-gate-research r-upgs)
                    (memq 'warpgate r-upgs)
                    (memq 'warp-gate r-upgs)))
           'warp-in-batch
           'train-batch)]
      [(morph-unit) 'morph-unit-batch]
      [(morph-bldg) 'morph-bldg]
      [(build)      'build]
      [(expand)     'expand]
      [(addon)      'addon]
      [(swap-addon) 'swap-addon]
      [(research)   'research]
      [else         'train-batch]))
  (macro-order kind
               sym
               (ledger-request-count req)
               slot
               placement
               chrono?
               (ledger-request-hint-xy req)
               (ledger-request-tier req)
               (ledger-request-reason req)))

;; Coalesces adjacent or same-step identical `(kind, sym, producer-slot, placement, tier)` orders
;; so multi-controller commits never split into separate single-unit orders on the same tick.
(define (coalesce-macro-orders orders)
  (define keys-in-order '())
  (define by-key (make-hash))
  (for ([o (in-list orders)])
    (define mergeable?
      (memq (macro-order-kind o) '(train-batch warp-in-batch morph-unit-batch)))
    (if (not mergeable?)
        (let ([uk (gensym 'ord)])
          (set! keys-in-order (cons uk keys-in-order))
          (hash-set! by-key uk o))
        (let ([k (list (macro-order-kind o)
                       (macro-order-sym o)
                       (macro-order-producer-slot o)
                       (macro-order-placement-directive o))])
          (define prev (hash-ref by-key k #f))
          (if prev
              (hash-set! by-key k
                         (macro-order (macro-order-kind prev)
                                      (macro-order-sym prev)
                                      (+ (macro-order-count prev) (macro-order-count o))
                                      (macro-order-producer-slot prev)
                                      (macro-order-placement-directive prev)
                                      (or (macro-order-chrono? prev) (macro-order-chrono? o))
                                      (or (macro-order-hint-xy prev) (macro-order-hint-xy o))
                                      (macro-order-tier prev)
                                      (macro-order-reason prev)))
              (begin
                (set! keys-in-order (cons k keys-in-order))
                (hash-set! by-key k o))))))
  (for/list ([k (in-list (reverse keys-in-order))])
    (hash-ref by-key k)))

;; A MULE can empty an Orbital if a full Scan will regenerate by the build's deadline.
(define scan-recharge-frames
  (exact-ceiling (* SC2-FASTER-FPS (/ SC2-ORBITAL-SCAN-ENERGY 0.7875)))) ; physics: Faster energy per second

;; Extracts `macro-ability-policy.rkt` decisions from `frame-perception`, `owm`, and `bo-energy-hints`.
(define (evaluate-step-macro-abilities st input bo-front posture cloak-risk scouts enemy-bases)
  (define race (macro-step-input-race input))
  (define frame (macro-step-input-frame input))
  (define fp (macro-step-input-perception input))
  (define owm (macro-step-input-owm input))
  (define latch (macro-engine-state-policy-latch st))
  (define hints (and (bo-front-result? bo-front) (bo-front-result-energy-hints bo-front)))
  (define under-pressure? (memq posture '(defend-worker-rush defend-rush)))
  (define entropy (owm-tech-posterior-entropy owm))

  (cond
    [(not (frame-perception? fp))
     (hasheq 'race race 'entropy entropy 'cloak-risk cloak-risk)]

    [(eq? race 'Terran)
     (define ths (frame-perception-ally-ths fp))
     (define ready-ocs
       (filter-map
        (lambda (u)
          (and (hash? u)
               (memq (hash-ref u 'type (hash-ref u 'unit-type #f)) '(orbital-command))
               (>= (exact->inexact (hash-ref u 'build-progress 1.0)) SC2-BUILD-COMPLETE-PROGRESS)
               (macro-oc-info (or (hash-ref u 'id #f) (hash-ref u 'tag 0))
                              (exact->inexact (hash-ref u 'x 32.0))
                              (exact->inexact (hash-ref u 'y 32.0))
                              (exact->inexact (hash-ref u 'energy 50.0)))))
        ths))
     (define th-infos
       (filter-map
        (lambda (u)
          (and (hash? u)
               (macro-th-info (or (hash-ref u 'id #f) (hash-ref u 'tag 0))
                              (or (hash-ref u 'type #f) (hash-ref u 'unit-type 'command-center))
                              (exact->inexact (hash-ref u 'x 32.0))
                              (exact->inexact (hash-ref u 'y 32.0))
                              (>= (exact->inexact (hash-ref u 'build-progress 1.0)) SC2-BUILD-COMPLETE-PROGRESS)
                              (and (hash-ref u 'flying? #f) #t))))
        ths))
     (define enemy-infos
       (filter-map
        (lambda (e)
          (and (hash? e)
               (macro-enemy-info (or (hash-ref e 'type #f) (hash-ref e 'unit-type 'unknown))
                                 (hash-ref e 'unit-type-id 0)
                                 (exact->inexact (hash-ref e 'x 0.0))
                                 (exact->inexact (hash-ref e 'y 0.0))
                                 (exact->inexact (hash-ref e 'z 8.0))
                                 (hash-ref e 'cloak 0)
                                 (and (hash-ref e 'burrowed? #f) #t)
                                 (and (hash-ref e 'flying? #f) #t))))
        (append (frame-perception-enemy-combat-units fp)
                (frame-perception-enemy-cloaked-or-burrowed fp))))
     (define self-infos
       (filter-map
        (lambda (u)
          (and (hash? u)
               (macro-self-unit-info (or (hash-ref u 'type #f) (hash-ref u 'unit-type 'marine))
                                     (hash-ref u 'unit-type-id 0)
                                     (exact->inexact (hash-ref u 'x 32.0))
                                     (exact->inexact (hash-ref u 'y 32.0))
                                     (exact->inexact (hash-ref u 'z 8.0))
                                     #f #f #t)))
        (append (frame-perception-ally-combat-units fp)
                (frame-perception-ally-detectors fp)
                (frame-perception-ally-transports fp))))
     (define hold-scan-hint?
       (and hints
            (eq? (bo-energy-hints-mule-policy hints) 'hold-one-scan-on-cloak-risk)
            (> (+ frame scan-recharge-frames)
               (SC2-SECONDS->FRAMES (bo-energy-hints-scan-reserve-sec hints)))))
     (define cloak-known-ab? (or (>= cloak-risk 0.45) hold-scan-hint?)) ; governor-param: >= 0.45 cloak risk holds Scan energy
     (define anchors-ab (macro-step-input-anchors-xy input))
     (define nuke-alert-ab?
       (and (hash? anchors-ab) (and (hash-ref anchors-ab 'nuke-alert-active? #f) #t)))
     (define nuke-pts-ab
       (if (hash? anchors-ab) (hash-ref anchors-ab 'nuke-points '()) '()))
     (define mule-pol
       (evaluate-terran-mule-policy
        #:latch latch
        #:loop frame
        #:ready-ocs ready-ocs
        #:self-units self-infos
        #:enemy-units enemy-infos
        #:townhalls th-infos
        #:worker-count (+ (macro-step-input-mineral-harvesters input)
                          (macro-step-input-gas-harvesters input))
        #:known-enemy-race (macro-step-input-enemy-race input)
        #:under-pressure? under-pressure?
        #:cloak-threat-known? cloak-known-ab?
        #:owm-tech-entropy entropy
        #:nuke-alert-active? nuke-alert-ab?
        #:nuke-points nuke-pts-ab
        #:supply-used (macro-step-input-supply-used input)
        #:minerals (macro-step-input-minerals input)
        #:perception fp
        #:owm owm))
     (define depot-infos
       (extract-terran-supply-drop-depots fp))
     (define depot-nearly-done?
       (terran-depot-nearly-done? input fp))
     (define-values (_hv34-ab _hv18-ab _hs34-ab inner-ht-ab?)
       (fp-inner-home-threat-values fp (macro-step-input-anchors-xy input)))
     (define sdrop-dec
       (evaluate-terran-supply-drop-policy
        #:loop frame
        #:supply-used (macro-step-input-supply-used input)
        #:supply-cap (macro-step-input-supply-cap input)
        #:ready-ocs ready-ocs
        #:depots depot-infos
        #:under-pressure? (or under-pressure? inner-ht-ab?)
        #:cloak-seen? cloak-known-ab?
        #:depot-nearly-done? depot-nearly-done?
        #:mule-policy mule-pol))
     (define sdrop-oc-tag
       (and (terran-supply-drop-decision? sdrop-dec)
            (terran-supply-drop-decision-oc-tag sdrop-dec)))
     (define allowed-mule-ocs
       (for/list ([oc (in-list ready-ocs)]
                  #:when (and (terran-oc-mule-allowed? mule-pol
                                                       (macro-oc-info-tag oc)
                                                       (macro-oc-info-energy oc))
                              (or (not sdrop-oc-tag)
                                  (not (= (macro-oc-info-tag oc) sdrop-oc-tag))
                                  (>= (exact->inexact (macro-oc-info-energy oc)) 100.0)))) ; physics: >= 100.0e funds 50e Supply Drop + 50e MULE
         (macro-oc-info-tag oc)))
     (define-values (fog-splash-xy en-tech-x en-tech-y)
       (resolve-terran-fog-splash-and-tech-xy input owm fp frame posture))
     (define runtime-scan-loop
       (and (hash? anchors-ab)
            (real? (hash-ref anchors-ab 'last-proactive-scan-loop #f))
            (inexact->exact (round (hash-ref anchors-ab 'last-proactive-scan-loop -9999))))) ; physics: wire-confirmed scan loop from runtime
     (define prev-scan-loop
       (if runtime-scan-loop
           (if (> runtime-scan-loop frame) -9999 runtime-scan-loop)
           (let ([pl (hash-ref engine-proactive-scan-loop-table latch -9999)])
             (if (> pl frame) -9999 pl))))
     (define scan-dec
       (evaluate-terran-proactive-scan-policy
        #:loop frame
        #:ready-ocs ready-ocs
        #:self-units self-infos
        #:enemy-units enemy-infos
        #:owm-tech-entropy entropy
        #:enemy-tech-x en-tech-x
        #:enemy-tech-y en-tech-y
        #:cloak-seen? (>= cloak-risk 0.45)
        #:mule-policy mule-pol
        #:fog-splash-threat-xy fog-splash-xy
        #:last-proactive-scan-loop prev-scan-loop
        #:perception fp))
     (when (and (not runtime-scan-loop)
                (terran-scanner-sweep-decision-oc-tag scan-dec))
       (hash-set! engine-proactive-scan-loop-table latch frame))
     (hasheq 'race 'Terran
             'mule-policy mule-pol
             'allowed-mule-oc-tags allowed-mule-ocs
             'supply-drop sdrop-dec
             'proactive-scan scan-dec)]

    [(eq? race 'Protoss)
     (define ready-nxs
       (filter-map
        (lambda (u)
          (and (hash? u)
               (eq? (or (hash-ref u 'type #f) (hash-ref u 'unit-type #f)) 'nexus)
               (>= (exact->inexact (hash-ref u 'build-progress 1.0)) SC2-BUILD-COMPLETE-PROGRESS)
               (macro-nexus-info (or (hash-ref u 'id #f) (hash-ref u 'tag 0))
                                 (exact->inexact (hash-ref u 'x 32.0))
                                 (exact->inexact (hash-ref u 'y 32.0))
                                 (exact->inexact (hash-ref u 'energy 50.0))
                                 #f
                                 (let ([bs (hash-ref u 'buffs '())])
                                   (and (list? bs) (or (memv 281 bs) (memq 'chrono-boost bs)) #t)))))
        (frame-perception-ally-ths fp)))
     (define casters
       (filter-map
        (lambda (c)
          (and (hash? c)
               (macro-caster-info (or (hash-ref c 'id #f) (hash-ref c 'tag 0))
                                  (or (hash-ref c 'type #f) (hash-ref c 'unit-type 'high-templar))
                                  (exact->inexact (hash-ref c 'x 32.0))
                                  (exact->inexact (hash-ref c 'y 32.0))
                                  (exact->inexact (hash-ref c 'energy 50.0))
                                  (and (hash-ref c 'hallucination? #f) #t))))
        (frame-perception-ally-spellcasters fp)))
     (define rech-dec
       (evaluate-protoss-nexus-recharge-policy
        #:ready-nexuses ready-nxs
        #:ally-casters casters
        #:enemy-units-present? (pair? (frame-perception-enemy-combat-units fp))
        #:recharge-available? #t
        #:recharge-off-cooldown? #t
        #:enemy-x (and under-pressure? (pair? ready-nxs) (macro-nexus-info-x (car ready-nxs)))
        #:enemy-y (and under-pressure? (pair? ready-nxs) (macro-nexus-info-y (car ready-nxs)))
        #:loop frame
        #:perception fp))
     (hasheq 'race 'Protoss
             'recharge-decision rech-dec
             'chrono-opening
             (cond
               [(or (not (eq? (macro-step-input-enemy-race input) 'Zerg))
                    (positive? (fp-ally-army-supply fp))) 'normal]
               [(bo-scout-signals-enemy-early-pool? scouts) 'early-pool]
               [(and (< enemy-bases 2) (= (fp-ally-total-count fp 'nexus) 1)
                     (zero? (fp-ally-count fp 'gateway))
                     (zero? (fp-ally-total-count fp 'cybernetics-core))
                     (zero? (fp-ally-total-count fp 'forge))) 'unscouted]
               [else 'normal])
             'chrono-hint-targets (if hints (bo-energy-hints-chrono-targets hints) '()))]

    [else
     (define active-tumor-cnt (resolve-active-tumor-count input fp))
     (define queen-dec
       (plan-zerg-queen-macro-abilities
        #:queens (frame-perception-ally-queens fp)
        #:hatcheries (frame-perception-ally-ths fp)
        #:loop frame
        #:perception fp
        #:under-pressure? under-pressure?
        #:active-tumor-count active-tumor-cnt
        #:supply-used (macro-step-input-supply-used input)
        #:total-larva-count (macro-step-input-larva-count input)))
     (hasheq 'race 'Zerg
             'active-tumor-count active-tumor-cnt
             'queen-decision queen-dec)]))

(define (clamp-fl v lo hi)
  (max lo (min hi (exact->inexact v))))

(define (resolve-owm-summary owm)
  (cond
    [(opponent-world-summary? owm) owm]
    [(opponent-world-model? owm) (opponent-world-model-last-summary owm)]
    [else #f]))

;; Builds normalized 28-dim `goal-features` and evaluates canonical `goal-directive`
;; (`goal-activations`, `goal-flow-simplex`, `goal-posture-simplex`, `Phi_theta`, `nabla Phi_theta`)
;; for the Goal-Activation Cortex (`lib/neural/goal-cortex.rkt`) via `make-belief-consistent-goal-features`
;; with full bilateral attrition, OWM production-fog staleness, and `fog-sigma` matching Layer 5.
(define (evaluate-macro-goal-directive ledger input bo-front)
  (define race (macro-step-input-race input))
  (define frame (macro-step-input-frame input))
  (define sec (/ (exact->inexact frame) SC2-FASTER-FPS))
  (define rdy (macro-step-input-ready-bldg-counts input))
  (define tot (macro-step-input-total-bldg-counts input))
  (define units (macro-step-input-unit-counts input))
  (define r-upgs (macro-step-input-researched-upgrades input))
  (define fp (macro-step-input-perception input))
  (define owm (macro-step-input-owm input))
  (define sum (resolve-owm-summary owm))
  (define owm-enemy-upgs
    (if (opponent-world-model? owm) (owm-calibrated-upgrades owm) '()))
  (define raw-enemy-upg-adv
    (- (length owm-enemy-upgs) (length r-upgs)))
  (define sig
    (owm-build-control-signals owm
                               #:enemy-upgrade-advantage raw-enemy-upg-adv))

  (define workers
    (max (+ (macro-step-input-mineral-harvesters input)
            (macro-step-input-gas-harvesters input))
         (count-equivalent-units units (race-worker-sym race))))
  (define r-bases
    (max 1
         (case race
           [(Zerg)    (count-equivalent-structures rdy 'hatchery)]
           [(Protoss) (count-equivalent-structures rdy 'nexus)]
           [else      (count-equivalent-structures rdy 'command-center)])))
  (define t-bases
    (max r-bases
         (case race
           [(Zerg)    (count-equivalent-structures tot 'hatchery)]
           [(Protoss) (count-equivalent-structures tot 'nexus)]
           [else      (count-equivalent-structures tot 'command-center)])))
  (define-values (r-geysers _pend-geysers _occ-vents)
    (active-geyser-counts-for-input input))

  (define m-rate (resource-ledger-m-rate-sec ledger))
  (define g-rate (resource-ledger-g-rate-sec ledger))

  (define-values (fac-drain-sec fac-gas-drain-sec open-prim tot-prim missing-addon-frac)
    (case race
      [(Terran)
       (define n-rax (count-equivalent-structures tot 'barracks))
       (define n-fac (count-equivalent-structures tot 'factory))
       (define n-sp  (count-equivalent-structures tot 'starport))
       (define rdy-f (+ (ht-int rdy 'barracks) (ht-int rdy 'factory) (ht-int rdy 'starport)))
       (define tot-addons
         (+ (count-equivalent-structures tot 'barracks-techlab)
            (count-equivalent-structures tot 'barracks-reactor)
            (count-equivalent-structures tot 'factory-techlab)
            (count-equivalent-structures tot 'factory-reactor)
            (count-equivalent-structures tot 'starport-techlab)
            (count-equivalent-structures tot 'starport-reactor)))
       (define open-p
         (+ (ledger-open-slot-count ledger 'barracks)
            (ledger-open-slot-count ledger 'factory)
            (ledger-open-slot-count ledger 'starport)))
       (values (+ (* 5.0 (exact->inexact n-rax))  ; physics: ~5.0 resources/sec per Barracks
                  (* 6.5 (exact->inexact n-fac))  ; physics: ~6.5 resources/sec per Factory
                  (* 6.5 (exact->inexact n-sp)))  ; physics: ~6.5 resources/sec per Starport
               (+ (* 0.8 (exact->inexact n-rax))  ; physics: ~0.8 Vespene/sec Marauder/Reaper share per Barracks
                  (* 2.8 (exact->inexact n-fac))  ; physics: ~2.8 Vespene/sec Tank/Mine/Cyclone share per Factory
                  (* 3.6 (exact->inexact n-sp)))  ; physics: ~3.6 Vespene/sec Medivac/Viking/Liberator share per Starport
               open-p
               (max 1 (+ n-rax n-fac n-sp))
               (clamp-fl (/ (exact->inexact (max 0 (- rdy-f tot-addons)))
                            (exact->inexact (max 1 rdy-f)))
                         0.0 1.0))]
      [(Protoss)
       (define n-gw   (count-equivalent-structures tot 'gateway))
       (define n-robo (count-equivalent-structures tot 'robotics-facility))
       (define n-sg   (count-equivalent-structures tot 'stargate))
       (define open-p
         (+ (ledger-open-slot-count ledger 'gateway)
            (ledger-open-slot-count ledger 'robotics-facility)
            (ledger-open-slot-count ledger 'stargate)))
       (values (+ (* 5.2 (exact->inexact n-gw))   ; physics: ~5.2 resources/sec per Gateway/WarpGate
                  (* 8.0 (exact->inexact n-robo)) ; physics: ~8.0 resources/sec per Robotics Facility
                  (* 7.5 (exact->inexact n-sg)))  ; physics: ~7.5 resources/sec per Stargate
               (+ (* 1.5 (exact->inexact n-gw))   ; physics: ~1.5 Vespene/sec Stalker/Templar share per Gateway
                  (* 3.4 (exact->inexact n-robo)) ; physics: ~3.4 Vespene/sec Immortal/Colossus share per Robo
                  (* 3.8 (exact->inexact n-sg)))  ; physics: ~3.8 Vespene/sec VoidRay/Oracle/Tempest share per Stargate
               open-p
               (max 1 (+ n-gw n-robo n-sg))
               0.0)]
      [else
       (define n-h (max 1 (count-equivalent-structures tot 'hatchery)))
       (define open-lv (ledger-open-slot-count ledger 'larva))
       (values (* 9.5 (exact->inexact n-h)) ; physics: ~9.5 resources/sec Larva spend per Hatchery+Queen
               (* 2.2 (exact->inexact n-h)) ; physics: ~2.2 Vespene/sec Roach/Hydra/Ravager share per Hatchery
               open-lv
               (max 3 (* 3 n-h))            ; physics: 3 natural Larva baseline per Hatchery
               0.0)]))

  (define gas-drain-ratio
    (clamp-fl (/ fac-gas-drain-sec (max 1.0 g-rate)) 0.0 3.0)) ; physics: normalized facility Vespene drain ratio
  (define min-drain-ratio
    (clamp-fl (/ (max 0.0 (- fac-drain-sec fac-gas-drain-sec)) (max 2.0 m-rate)) 0.0 3.0)) ; physics: normalized facility mineral drain ratio

  (define patch-depletion-urg
    (if (frame-perception? fp)
        (let-values ([(min-h exp-b _rem) (fp-base-half-depletion-horizon-sec fp)])
          (if (> exp-b 0)
              1.0
              (clamp-fl (- 1.0 (/ min-h 120.0)) 0.0 1.0))) ; physics: 120s mineral patch halving lead window
        0.0))

  (define enemy-bases
    (max 1
         (owm-estimated-enemy-bases owm)
         (if sum (opponent-world-summary-confirmed-bases sum) 1)))

  (define pb (and (bo-front-result? bo-front) (bo-front-result-active-playbook bo-front)))
  (define cm (and (bo-playbook? pb) (bo-playbook-cheese-meta pb)))
  (define cheese-window-rem
    (if (and cm
             (> (bo-cheese-meta-fallback-macro-sec cm) 0.0)
             (< sec (bo-cheese-meta-fallback-macro-sec cm)))
        (let* ([fb-sec (exact->inexact (bo-cheese-meta-fallback-macro-sec cm))]
               [rem (clamp-fl (/ (- fb-sec sec) fb-sec) 0.0 1.0)])
          ;; While still below `cheese-worker-cap`, attenuate `cheese-window-rem` so workers
          ;; saturate cleanly up to the opening's declared `worker-cap` (`19..42`).
          (if (< workers (bo-cheese-meta-worker-cap cm))
              (* 0.20 rem) ; governor-param: 0.20 pre-cap cheese ramp attenuation
              rem))
        0.0))

  (define t2-ready
    (case race
      [(Zerg)    (if (> (count-equivalent-structures rdy 'lair) 0) 1.0 0.0)]
      [(Protoss) (if (> (+ (count-equivalent-structures rdy 'robotics-facility)
                           (count-equivalent-structures rdy 'twilight-council)
                           (count-equivalent-structures rdy 'stargate))
                        0)
                     1.0
                     0.0)]
      [else      (if (> (count-equivalent-structures rdy 'factory) 0) 1.0 0.0)]))
  (define t3-ready
    (case race
      [(Zerg)    (if (> (count-equivalent-structures rdy 'hive) 0) 1.0 0.0)]
      [(Protoss) (if (> (+ (count-equivalent-structures rdy 'robotics-bay)
                           (count-equivalent-structures rdy 'templar-archive)
                           (count-equivalent-structures rdy 'fleet-beacon))
                        0)
                     1.0
                     0.0)]
      [else      (if (> (+ (count-equivalent-structures rdy 'armory)
                           (count-equivalent-structures rdy 'ghost-academy)
                           (count-equivalent-structures rdy 'fusion-core))
                        0)
                     1.0
                     0.0)]))

  (define ts (and (frame-perception? fp) (frame-perception-threat-summary fp)))
  (define req-aa?
    (or (owm-control-signals-requires-anti-air? sig)
        (and sum (opponent-world-summary-requires-anti-air? sum))
        (and ts (> (threat-summary-air-combat-cnt ts) 0))))

  (define ally-army-sup (estimate-ally-army-supply input))

  (define ally-val
    (if (frame-perception? fp)
        (exact->inexact (fp-ally-army-val fp))
        (* 75.0 ally-army-sup))) ; physics: ~75 resource value per army supply
  (define ally-aa-val
    (for/fold ([acc 0.0]) ([u (in-list (race-combat-unit-syms race))])
      (define cu (if (eq? u 'viking-fighter) 'viking u))
      (define cnt (count-equivalent-units units u))
      (if (and (> cnt 0) (sc2-unit-can-attack-air? cu))
          (+ acc (* (exact->inexact cnt)
                    (exact->inexact (max 25 (sc2-combat-unit-resource-value cu))))) ; physics: >= 25 value floor
          acc)))
  (define ally-aa-share
    (if (> ally-val 0.0)
        (clamp-fl (/ ally-aa-val ally-val) 0.0 1.0)
        0.0))

  (define-values (vis-enemy-val vis-enemy-air-val)
    (if (frame-perception? fp)
        (for/fold ([tv 0.0] [av 0.0]) ([e (in-list (frame-perception-enemy-combat-units fp))])
          (define sym (and (hash? e) (or (hash-ref e 'type #f) (hash-ref e 'unit-type #f))))
          (define v (exact->inexact (if sym (max 25 (sc2-combat-unit-resource-value sym)) 50))) ; physics: >= 25 combat value floor
          (define fly? (or (and (hash? e) (hash-ref e 'flying? #f))
                           (and sym (sc2-unit-is-flying-sym? sym))))
          (values (+ tv v) (if fly? (+ av v) av)))
        (values 0.0 0.0)))
  (define vis-air-share
    (if (> vis-enemy-val 0.0) (/ vis-enemy-air-val vis-enemy-val) 0.0))
  (define enemy-air-share
    (max (owm-signals-enemy-air-share sig) vis-air-share))
  (define cap-breakdown-eng (owm-capital-and-siege-breakdown owm))
  (define enemy-cap-air-cnt
    (if (hash? cap-breakdown-eng)
        (exact->inexact (hash-ref cap-breakdown-eng 'capital-air-count 0.0))
        0.0))

  (define-values (home-val-34 _home-val-18 _home-sup-34 real-home-threat?)
    (fp-inner-home-threat-values fp (macro-step-input-anchors-xy input)))
  (define imm-enemy-sup
    (exact->inexact
     (max (owm-control-signals-imminent-reachable-supply sig)
          (if sum (opponent-world-summary-imminent-reachable-supply sum) 0))))
  (define bel-enemy-sup
    (exact->inexact
     (max (owm-control-signals-believed-army-supply sig)
          (if sum (opponent-world-summary-believed-total-army-supply sum) 0))))
  (define bel-enemy-val
    (max vis-enemy-val
         (exact->inexact (if sum (opponent-world-summary-believed-total-army-value sum) 0))
         (* 75.0 bel-enemy-sup))) ; physics: ~75 resource value per believed army supply

  (define power-spike-active
    (if (and (pair? r-upgs) (>= ally-army-sup 20.0)) 1.0 0.0)) ; pro-data: researched upgrade + >= 20 army supply timing
  (define prod-stale-sec
    (if owm (owm-enemy-production-staleness-sec owm frame) 0.0))
  (define fog-staleness
    (clamp-fl (max (/ prod-stale-sec 120.0) ; physics: 120.0s production/pad staleness horizon matching Layer 5
                   (* 0.45 (owm-tech-posterior-entropy owm))) ; governor-param: normalized fog entropy floor
              0.0 1.0))
  (define fog-sigma
    (owm-epistemic-fog-uncertainty owm #:fog-staleness fog-staleness))

  ;; Extract bilateral permanent attrition matching Layer 5 (`squad-registry.rkt`) to eliminate L4-vs-L5 activation skew
  (define bilat (extract-bilateral-attrition input))
  (define own-wk-lost (exact->inexact (hash-ref bilat 'own-workers-lost 0)))
  (define enemy-wk-killed (exact->inexact (hash-ref bilat 'enemy-workers-killed 0)))
  (define own-army-lost (exact->inexact (hash-ref bilat 'own-army-val-lost 0.0)))
  (define enemy-army-killed (exact->inexact (hash-ref bilat 'enemy-army-val-killed 0.0)))
  (define own-res-lost (exact->inexact (hash-ref bilat 'own-total-resources-lost 0.0)))
  (define enemy-res-lost (exact->inexact (hash-ref bilat 'enemy-total-resources-lost 0.0)))
  (define r60-ratio (exact->inexact (hash-ref bilat 'rolling-60s-trade-ratio 1.0)))
  (define bilat-present?
    (or (> own-wk-lost 0.0)
        (> enemy-wk-killed 0.0)
        (> own-res-lost 0.0)
        (> enemy-res-lost 0.0)
        (not (= r60-ratio 1.0))))

  (define gf
    (make-belief-consistent-goal-features
     #:race race
     #:workers workers
     #:ready-bases r-bases
     #:ready-geysers r-geysers
     #:avail-min (resource-ledger-avail-min ledger)
     #:avail-gas (resource-ledger-avail-gas ledger)
     #:min-rate-sec m-rate
     #:gas-rate-sec g-rate
     #:facility-drain-sec fac-drain-sec
     #:gas-drain-ratio gas-drain-ratio
     #:open-slots open-prim
     #:total-slots tot-prim
     #:patch-depletion-urg patch-depletion-urg
     #:our-bases t-bases
     #:enemy-estimated-bases enemy-bases
     #:missing-addon-frac missing-addon-frac
     #:cheese-window-rem cheese-window-rem
     #:t2-ready t2-ready
     #:t3-ready t3-ready
     #:our-upgrade-count (length r-upgs)
     #:enemy-upgrade-count (length owm-enemy-upgs)
     #:enemy-upgrade-advantage (owm-control-signals-enemy-upgrade-advantage sig)
     #:enemy-air-share enemy-air-share
     #:enemy-capital-air-count enemy-cap-air-cnt
     #:ally-aa-share ally-aa-share
     #:requires-anti-air? req-aa?
     #:ally-army-supply ally-army-sup
     #:supply-used (macro-step-input-supply-used input)
     #:ally-army-val ally-val
     #:visible-enemy-val vis-enemy-val
     #:believed-enemy-val bel-enemy-val
     #:home-enemy-val (if real-home-threat? home-val-34 0.0)
     #:imminent-enemy-supply imm-enemy-sup
     #:own-workers-lost (and bilat-present? own-wk-lost)
     #:enemy-workers-killed (and bilat-present? enemy-wk-killed)
     #:own-army-lost (and bilat-present? own-army-lost)
     #:enemy-army-killed (and bilat-present? enemy-army-killed)
     #:own-resources-lost (and bilat-present? own-res-lost)
     #:enemy-resources-lost (and bilat-present? enemy-res-lost)
     #:rolling-60s-trade-ratio (and bilat-present? r60-ratio)
     #:power-spike-active power-spike-active
     #:fog-staleness fog-staleness
     #:fog-sigma fog-sigma
     #:elapsed-sec sec))

  (evaluate-canonical-goal-directive
   gf
   #:gas-drain-ratio gas-drain-ratio
   #:min-drain-ratio min-drain-ratio
   #:own-workers-lost (and bilat-present? own-wk-lost)
   #:enemy-workers-killed (and bilat-present? enemy-wk-killed)
   #:own-army-lost (and bilat-present? own-army-lost)
   #:enemy-army-killed (and bilat-present? enemy-army-killed)
   #:own-resources-lost (and bilat-present? own-res-lost)
   #:enemy-resources-lost (and bilat-present? enemy-res-lost)
   #:rolling-60s-trade-ratio (and bilat-present? r60-ratio)))

(define ENGINE-CYBERCORE-TRANSIT-LATCH-FRAMES 180) ; physics: <= 8.0s (180f @ 22.4fps) Probe walk transit window before CyberCore footprint appears

(define (input-confirmed-cybercore-count inp)
  (define rdy (macro-step-input-ready-bldg-counts inp))
  (define tot (macro-step-input-total-bldg-counts inp))
  (define p-tot (perception-aware-total-bldgs inp))
  (define etas (macro-step-input-in-progress-etas-sec inp))
  (define eta-cnt
    (if (and (hash? etas)
             (let ([v (hash-ref etas 'cybernetics-core #f)])
               (and (real? v) (>= v 0.0))))
        1
        0))
  (max (count-equivalent-structures rdy 'cybernetics-core)
       (count-equivalent-structures tot 'cybernetics-core)
       (count-equivalent-structures p-tot 'cybernetics-core)
       eta-cnt))

(define (deduplicate-cybercore-orders orders block-all?)
  (define emitted-cyber? #f)
  (define filtered
    (for/fold ([acc '()]) ([o (in-list orders)])
      (cond
        [(and (eq? (macro-order-kind o) 'build)
              (eq? (macro-order-sym o) 'cybernetics-core))
         (cond
           [(or block-all? emitted-cyber?)
            acc]
           [else
            (set! emitted-cyber? #t)
            (cons (if (> (macro-order-count o) 1)
                      (struct-copy macro-order o [count 1])
                      o)
                  acc)])]
        [else
         (cons o acc)])))
  (values (reverse filtered) emitted-cyber?))

(define (step-macro-engine! st raw-input)
  (define raw-race (macro-step-input-race raw-input))
  (define frame-raw (macro-step-input-frame raw-input))
  (define actual-cybers-in
    (if (eq? raw-race 'Protoss)
        (input-confirmed-cybercore-count raw-input)
        0))
  (when (and (eq? raw-race 'Protoss)
             (macro-engine-state? st))
    (define prev-latched-fr (hash-ref *engine-pending-cyber-table* st #f))
    (when (and prev-latched-fr
               (or (>= actual-cybers-in 1)
                   (< frame-raw prev-latched-fr)
                   (> (- frame-raw prev-latched-fr) ENGINE-CYBERCORE-TRANSIT-LATCH-FRAMES)
                   (refusal-active? (macro-step-input-physical-refusals raw-input)
                                    'cybernetics-core
                                    frame-raw)))
      (hash-remove! *engine-pending-cyber-table* st)))
  (define cyber-transit-latched?
    (and (eq? raw-race 'Protoss)
         (not (frame-perception? (macro-step-input-perception raw-input))) ; physics: live perception tracks actual Probe AbilityId 894 order
         (= actual-cybers-in 0)
         (macro-engine-state? st)
         (integer? (hash-ref *engine-pending-cyber-table* st #f))))
  (define input
    (if cyber-transit-latched?
        (let ([tot0 (macro-step-input-total-bldg-counts raw-input)]
              [etas0 (macro-step-input-in-progress-etas-sec raw-input)])
          (struct-copy macro-step-input raw-input
                       [total-bldg-counts
                        (hash-set (if (hash? tot0) tot0 (hasheq)) 'cybernetics-core 1)]
                       [in-progress-etas-sec
                        (hash-set (if (hash? etas0) etas0 (hasheq)) 'cybernetics-core 36.0)])) ; sc2-constant: 36.0s Cybernetics Core warp-in time
        raw-input))
  (define race (macro-step-input-race input))
  (define fp (macro-step-input-perception input))
  (define owm (macro-step-input-owm input))
  (define sum (resolve-owm-summary owm))
  (define frame-in (macro-step-input-frame input))
  (define cur-min-in (macro-step-input-minerals input))
  (define cur-gas-in (macro-step-input-gas input))
  (define step-memo-eligible?
    (and (macro-engine-state? st)
         (not (macro-step-input-override-playbook input))
         (or (macro-engine-state-bo-handoff-active? st)
             (and (macro-engine-state-active-playbook st)
                  (>= (macro-step-input-supply-used input) 60))))) ; pro-data: >= 60 supply post-opening steady-state eligibility
  (define step-memo-sig
    (and step-memo-eligible?
         (vector race
                 (macro-step-input-enemy-race input)
                 (macro-step-input-supply-used input)
                 (macro-step-input-supply-cap input)
                 (macro-step-input-pending-supply input)
                 (macro-step-input-larva-count input)
                 (macro-step-input-mineral-harvesters input)
                 (macro-step-input-gas-harvesters input)
                 (macro-step-input-ready-bldg-counts input)
                 (macro-step-input-total-bldg-counts input)
                 (macro-step-input-unit-counts input)
                 (macro-step-input-researched-upgrades input)
                 (macro-step-input-pending-upgrades input)
                 (macro-step-input-open-slots input)
                 (macro-step-input-physical-refusals input)
                 (and sum (opponent-world-summary-confirmed-bases sum))
                 (and sum (quotient (max 0 (inexact->exact (round (opponent-world-summary-believed-total-army-value sum)))) 150)) ; physics: 150v OWM passive-drift quantization bucket
                 (and sum (quotient (max 0 (inexact->exact (round (opponent-world-summary-believed-total-army-supply sum)))) 4)) ; physics: 4-supply OWM passive-drift quantization bucket
                 (and sum (opponent-world-summary-known-unit-counts sum))
                 (and sum (opponent-world-summary-known-bldg-counts sum))
                 (and (frame-perception? fp) (frame-perception-enemy-counts fp))
                 (and (frame-perception? fp) (inexact->exact (round (fp-enemy-visible-army-val fp))))
                 (and (frame-perception? fp) (inexact->exact (round (fp-ally-army-val fp)))))))
  (define cached-step-recs
    (if step-memo-sig (hash-ref *engine-step-memo-table* st '()) '()))
  (define (step-rec-matches? rec)
    (and (vector? rec)
         (let* ([c-frame (vector-ref rec 0)]
                [c-hits  (vector-ref rec 1)]
                [c-sig   (vector-ref rec 2)]
                [c-out   (vector-ref rec 3)]
                [c-min   (vector-ref rec 5)]
                [c-gas   (vector-ref rec 6)]
                [df      (- frame-in c-frame)]
                [exact-bank? (and (= cur-min-in c-min) (= cur-gas-in c-gas))]
                [same-25-cost-lattice?
                 (and (<= 1 df 4) ; governor-param: <= 4f (0.18s) combat micro sub-tick reuse
                      (= c-hits 0) ; governor-param: at most 1 sub-tick reuse before fresh evaluation
                      (andmap (lambda (o) (not (memq (macro-order-kind o) '(train morph morph-unit))))
                              (macro-step-output-orders c-out))
                      (>= cur-min-in c-min)
                      (>= cur-gas-in c-gas)
                      (= (quotient cur-min-in 25) (quotient c-min 25)) ; sc2-constant: all SC2 unit/structure/upgrade costs are multiples of 25M
                      (= (quotient cur-gas-in 25) (quotient c-gas 25)))] ; sc2-constant: all SC2 Vespene costs are multiples of 25G
                [high-bank-subtick?
                 (and (<= 1 df 12) ; governor-param: <= 12f (0.54s) high-bank sub-tick reuse between fresh macro sweeps
                      (< c-hits 3) ; governor-param: <= 3 sub-tick hits (3x4f = 12f) before fresh evaluation
                      (or (null? (macro-step-output-orders c-out))
                          (<= df 12)) ; governor-param: <= 12f (0.54s) high-bank reuse when open-slots, larva & unit-counts in step-memo-sig are identical
                      (>= (min c-min cur-min-in) 1500) ; physics: >= 1500M surplus bank exceeds all SC2 unit/structure/upgrade costs
                      (>= (min c-gas cur-gas-in) 900)  ; physics: >= 900G surplus bank exceeds all SC2 Vespene thresholds
                      (or (and (>= c-min 1800) (>= cur-min-in 1800))
                          (and (< c-min 1800) (< cur-min-in 1800))) ; physics: never straddle 1800M dual-expand surge threshold
                      (<= (abs (- cur-min-in c-min)) 500) ; physics: <= 500M <=12f ledger/harvest bank delta above 1500M/1800M threshold
                      (<= (abs (- cur-gas-in c-gas)) 350))]) ; physics: <= 350G <=12f ledger/harvest bank delta above 900G threshold
           (and (or (and exact-bank? (<= 1 df 24) (< c-hits 6)) ; governor-param: <= 24f (1.07s) / <= 6x4f hits exact-state 3-slot LRU reuse
                    same-25-cost-lattice?
                    high-bank-subtick?)
                (equal? step-memo-sig c-sig)))))
  (define hit-step-rec (findf step-rec-matches? cached-step-recs))
  (cond
    [hit-step-rec
     (define cached-out (vector-ref hit-step-rec 3))
     (define cached-dir (vector-ref hit-step-rec 4))
     (define updated-rec
       (vector (vector-ref hit-step-rec 0)
               (add1 (vector-ref hit-step-rec 1))
               step-memo-sig
               cached-out
               cached-dir
               (vector-ref hit-step-rec 5)
               (vector-ref hit-step-rec 6)))
     (hash-set! *engine-step-memo-table* st
                (cons updated-rec (remq hit-step-rec cached-step-recs)))
     (set-macro-engine-state-last-flow-report! st (macro-step-output-flow-report cached-out))
     (set-macro-engine-state-last-posture! st (macro-step-output-posture cached-out))
     (set-macro-engine-state-last-comp-mix! st (macro-step-output-comp-mix cached-out))
     (when cached-dir
       (hash-set! *macro-output-directive-table* cached-out cached-dir)
       (hash-set! *macro-output-directive-table* st cached-dir))
     cached-out]
    [else
     (step-macro-engine-core! st input race fp owm sum frame-in step-memo-sig cur-min-in cur-gas-in cached-step-recs
                              actual-cybers-in cyber-transit-latched?)]))

(define (step-macro-engine-core! st input race fp owm sum frame-in step-memo-sig cur-min-in cur-gas-in cached-step-recs
                                 [actual-cybers-in 0] [cyber-transit-latched? #f])
  (define rich-geysers
    (if (frame-perception? fp) (fp-ally-rich-geyser-count fp) 0))

  ;; 0. Initialize orthogonal per-step resource & disjoint producer-slot ledger
  (define ledger
    (make-resource-ledger input #:rich-geysers rich-geysers #:state-key st))
  (define-values (home-val-34 home-val-18 home-sup-34 real-home-threat?)
    (fp-inner-home-threat-values fp (macro-step-input-anchors-xy input)))
  (define workers-now
    (+ (macro-step-input-mineral-harvesters input)
       (macro-step-input-gas-harvesters input)))
  (define ally-sup-now (estimate-ally-army-supply input))
  (define ally-val-now
    (if (frame-perception? fp)
        (exact->inexact (fp-ally-army-val fp))
        (* 75.0 ally-sup-now))) ; physics: ~75 resource value per army supply
  (define bel-enemy-val-now
    (max home-val-34
         (exact->inexact (if sum (opponent-world-summary-believed-total-army-value sum) 0))))
  (define rdy-eng (macro-step-input-ready-bldg-counts input))
  (define r-bases-eng
    (max 1
         (case race
           [(Zerg)    (count-equivalent-structures rdy-eng 'hatchery)]
           [(Protoss) (count-equivalent-structures rdy-eng 'nexus)]
           [else      (count-equivalent-structures rdy-eng 'command-center)])))
  ;; Law A (`#5171242` fix): `'T0-survival` combat units only preempt `'T1-core` tech/enabler
  ;; reservations when home is under immediate inner breach (`< 3` bases or enemy within `18t` of TH)
  ;; AND `army_parity < 0.85`! Outer `26t` siege/air pokes on `>= 3` bases keep T1-core escrow intact.
  (define inner-th-breach?
    (and (frame-perception? fp)
         (or (and (<= r-bases-eng 3) (fp-enemy-near-th-14? fp)) ; pro-data: <= 3 bases allows 14t TH perimeter check
             (>= home-val-18 150.0)))) ; governor-param: >= 150 inner-18t enemy army value at inner <=38t home bases marks real TH breach
  (set-ledger-crisis-preempt?!
   ledger
   (and real-home-threat?
        (or (< r-bases-eng 3) ; pro-data: < 3 bases early/2-base defense allows crisis preemption
            inner-th-breach?)
        (< ally-val-now (* 0.85 (max 150.0 bel-enemy-val-now))))) ; governor-param: < 0.85 army parity crisis preemption gate

  (define-values (bo-world bo-scouts)
    (build-bo-eval-world-and-scouts st input))

  (define cur-pb
    (or (macro-step-input-override-playbook input)
        (macro-engine-state-active-playbook st)))
  (define pre16-owned?
    (playbook-owns-pre16-supply? cur-pb bo-world (macro-engine-state-bo-handoff-active? st)))

  (define sig-eng (owm-build-control-signals owm))
  (define fp-distinct-enemy-ths-eng
    (if (and (frame-perception? fp) (pair? (frame-perception-enemy-ths fp)))
        (let loop ([ths (frame-perception-enemy-ths fp)] [pts '()])
          (cond
            [(null? ths) (length pts)]
            [else
             (define u (car ths))
             (define tx (if (hash? u) (hash-ref u 'x #f) #f))
             (define ty (if (hash? u) (hash-ref u 'y #f) #f))
             (if (and (real? tx) (real? ty)
                      (> (+ (abs (exact->inexact tx)) (abs (exact->inexact ty))) 1.0) ; physics: exclude dummy (0,0) coordinates
                      (not (for/or ([pt (in-list pts)])
                             (let ([dx (- (exact->inexact tx) (car pt))]
                                   [dy (- (exact->inexact ty) (cdr pt))])
                               (< (+ (* dx dx) (* dy dy)) 100.0))))) ; physics: >= 10.0t separates distinct TownHalls
                 (loop (cdr ths) (cons (cons (exact->inexact tx) (exact->inexact ty)) pts))
                 (loop (cdr ths) pts))]))
        0))
  (define scouted-eb-eng
    (max 1
         (owm-control-signals-confirmed-bases sig-eng)
         (if sum (opponent-world-summary-confirmed-bases sum) 1)
         fp-distinct-enemy-ths-eng))

  ;; Stage 1: Supply Lead-Time Governor
  (run-supply-governor! ledger input #:bo-owns-pre16-supply? pre16-owned?
                        #:wall-pressure?
                        (and (not (macro-engine-state-bo-handoff-active? st))
                             (early-pool-wall-pressure?
                              (macro-engine-state-active-playbook st) fp
                              (and sum (opponent-world-summary-known-unit-counts sum))))
                        #:early-pool? (bo-scout-signals-enemy-early-pool? bo-scouts)
                        #:reaper-expand? (and (not real-home-threat?)
                                              (not (macro-engine-state-bo-handoff-active? st))
                                              (reaper-expand-window? cur-pb bo-world bo-scouts scouted-eb-eng)))

  (schedule-first-raid-detector! ledger input)

  ;; Stage 2: Declarative Build-Order Executor
  (define bo-out
    (run-bo-executor! st ledger input bo-world bo-scouts))
  (define bo-front (bo-exec-outcome-front-result bo-out))

  ;; Stage 2b: Evaluate Canonical Neural Goal-Activation Directive (`28 -> 32 -> 32 -> 10` + 6-way simplex + `nabla Phi_theta`)
  (define goal-dir (evaluate-macro-goal-directive ledger input bo-front))
  (set-ledger-neural-directive! ledger goal-dir)
  (define goals (goal-directive-activations goal-dir))

  ;; Stage 3: Worker, Expansion & TownHall Governor (Disjoint P/T workers -> Expand -> OC/PF)
  (define sec-eng (/ (exact->inexact (macro-step-input-frame input)) SC2-FASTER-FPS)) ; physics: Faster game seconds
  (define t-bases-eng
    (max r-bases-eng
         (case race
           [(Zerg)    (count-equivalent-structures (macro-step-input-total-bldg-counts input) 'hatchery)]
           [(Protoss) (count-equivalent-structures (macro-step-input-total-bldg-counts input) 'nexus)]
           [else      (count-equivalent-structures (macro-step-input-total-bldg-counts input) 'command-center)])))
  (define enemy-nat-pro-sec-eng
    (/ (exact->inexact (pro-natural-frame (macro-step-input-enemy-race input) race)) SC2-FASTER-FPS))
  (define est-eb-eng
    (max 1 (owm-estimated-enemy-bases owm) scouted-eb-eng))
  (define bo-front-for-we
    (let ([pb-we (and (bo-front-result? bo-front) (bo-front-result-active-playbook bo-front))])
      (if (and (not (eq? race 'Zerg))
               (<= scouted-eb-eng 1) ; physics: <= 1 scouted enemy base
               (or (and (eq? race 'Protoss) (eq? (macro-step-input-enemy-race input) 'Protoss))
                   (and (>= sec-eng (+ enemy-nat-pro-sec-eng 30.0)) ; pro-data: >= 30s past enemy pro Natural timing
                        (or (<= est-eb-eng 1)
                            (bo-scout-signals-enemy-1base-allin? bo-scouts)
                            (bo-scout-signals-enemy-proxy-or-missing-prod? bo-scouts)
                            (bo-scout-signals-enemy-1base-double-gas? bo-scouts))))
               (< ally-sup-now 28.0) ; pro-data: >= 28 army supply before 3rd Nexus/CC vs 1-base opponent
               (< sec-eng 390.0) ; pro-data: >= 390.0s safety timer unlocks 3rd base
               (>= t-bases-eng 2)
               (bo-playbook? pb-we)
               (bo-playbook-cheese-meta pb-we))
          (struct-copy bo-front-result bo-front
                       [active-playbook (struct-copy bo-playbook pb-we [cheese-meta #f])])
          bo-front)))
  (define we-plan
    (plan-worker-and-expand! st ledger input bo-front-for-we #:goals goals))
  (define posture-now (worker-expand-plan-posture we-plan))
  (define imminent-home-danger-eng?
    (or real-home-threat?
        (eq? posture-now 'defend-worker-rush)
        (and (eq? posture-now 'defend-rush)
             (or (< r-bases-eng 3) ; pro-data: < 3 bases rush defense holds home guard
                 (and (frame-perception? fp) (fp-enemy-near-th-38? fp))))))
  (define imminent-crisis-outnumbered?
    (and imminent-home-danger-eng?
         (or (eq? posture-now 'defend-worker-rush)
             (< r-bases-eng 3) ; pro-data: mature >= 3-base economy protects T1-core Spire/Stargate/+2/+3 escrow unless inner TH breached
             inner-th-breach?)
         (or (< ally-val-now (* 0.85 (max 150.0 bel-enemy-val-now))) ; governor-param: < 0.85 value parity
             (< ally-sup-now (* 0.85 (max 4.0 home-sup-34 (worker-expand-plan-army-safety-floor we-plan))))))) ; governor-param: < 0.85 supply parity
  (set-ledger-crisis-preempt?! ledger imminent-crisis-outnumbered?)

  ;; 4-Frame Target-Comp & Candidate-Score Memoization when unit/building/tech counts are unchanged
  (define frame-eng (macro-step-input-frame input))
  (define handoff-memo-key
    (let ([ho (and (bo-front-result? bo-front) (bo-front-result-handoff bo-front))])
      (and ho (bo-handoff-spec-base-comp ho))))
  (define (ht-memo-digest h)
    (if (hash? h)
        (for/fold ([acc (hash-count h)]) ([(k v) (in-hash h)])
          (bitwise-xor acc (equal-hash-code (cons k v))))
        0)) ; physics: 0 empty hash digest
  (define (ht-unit-comp-digest h)
    (if (hash? h)
        (for/fold ([acc 0]) ([(k v) (in-hash h)] #:when (and (real? v) (> v 0)))
          (define iv (inexact->exact (floor v)))
          (define bv (if (memq k '(raven viper warp-prism medivac sentry ghost mothership))
                         iv ; physics: exact count for singleton/capped casters & transports
                         (quotient iv 4))) ; governor-param: 4-unit coarse bucket keeps Lanchester scores warm across 1-2 cocoon morphs
          (if (> bv 0) (bitwise-xor acc (equal-hash-code (cons k bv))) acc))
        0)) ; physics: 0 empty hash digest
  (define comp-memo-sig
    (vector race
            (macro-step-input-enemy-race input)
            posture-now
            handoff-memo-key
            workers-now
            (ht-unit-comp-digest (macro-step-input-unit-counts input))
            (ht-memo-digest (macro-step-input-ready-bldg-counts input))
            (macro-step-input-researched-upgrades input)
            (ht-memo-digest (and (frame-perception? fp) (frame-perception-enemy-counts fp)))
            (ht-memo-digest (and sum (opponent-world-summary-known-unit-counts sum)))
            (ht-memo-digest (and sum (opponent-world-summary-known-bldg-counts sum)))
            (quotient (max 0 (inexact->exact (floor (macro-step-input-supply-used input)))) 4))) ; governor-param: 4-supply pinch bucket
  (define prev-memo-rec (hash-ref *engine-comp-memo-table* st #f))
  (define memo-hit-vec
    (and (vector? prev-memo-rec)
         (let ([c-frame (vector-ref prev-memo-rec 0)]
               [c-hits (vector-ref prev-memo-rec 1)]
               [c-sig (vector-ref prev-memo-rec 2)]
               [c-vec (vector-ref prev-memo-rec 3)])
           (and (<= 0 (- frame-eng c-frame) 32) ; governor-param: <= 32f (1.43s) comp-score memo window across step-memo cycles
                (< c-hits 3) ; governor-param: at most 3 cached reuses per fresh evaluation
                (equal? comp-memo-sig c-sig)
                (begin
                  (hash-set! *engine-comp-memo-table* st
                             (vector c-frame (add1 c-hits) c-sig c-vec))
                  c-vec)))))
  (define comp-memo-box (box memo-hit-vec))

  ;; Post-190 Maxout Supply-Cycling & T1 Clutter Suppression (`endgame-supply-cycling.rkt`)
  (define-values (owm-enemy-base-pts enemy-main-x enemy-main-y)
    (resolve-endgame-enemy-bases-and-main input owm fp))
  (define corner-float-eng? (suspect-terran-corner-float? st input))
  (define flyer-aa-sup-eng (ally-mobile-flyer-aa-supply race (macro-step-input-unit-counts input)))
  (define reserve-air-hunter-eng?
    (and corner-float-eng? (< flyer-aa-sup-eng 8.0))) ; physics: 8.0 supply reserved strictly for mobile air hunters
  (define believed-enemy-air-val-eng
    (if memo-hit-vec
        (vector-ref memo-hit-vec 2)
        (let ([cal-u-e (owm-calibrated-unit-counts owm)]
              [kn-u-e (if sum (opponent-world-summary-known-unit-counts sum) (hasheq))]
              [fp-u-e (if (and (frame-perception? fp) (hash? (frame-perception-enemy-counts fp)))
                          (frame-perception-enemy-counts fp)
                          (hasheq))])
          (for/fold ([av 0.0]) ([s (in-list '(mutalisk corruptor brood-lord viper viking viking-fighter
                                              banshee liberator liberator-ag battlecruiser raven
                                              phoenix void-ray oracle carrier tempest mothership))])
            (define c (max (if (hash? cal-u-e) (hash-ref cal-u-e s 0.0) 0.0)
                           (if (hash? kn-u-e) (hash-ref kn-u-e s 0.0) 0.0)
                           (if (hash? fp-u-e) (hash-ref fp-u-e s 0.0) 0.0)))
            (+ av (* (exact->inexact c) 150.0)))))) ; physics: >= 150.0 combat value per armed enemy flyer
  (define (ledger-used-sup-now)
    (define init-avail (max 0 (- (macro-step-input-supply-cap input) (macro-step-input-supply-used input))))
    (define spent-now (max 0 (- init-avail (resource-ledger-avail-supply ledger))))
    (+ (macro-step-input-supply-used input) spent-now))
  (define cycling-dir
    (evaluate-maxout-supply-cycling
     race
     #:supply-used (macro-step-input-supply-used input)
     #:supply-cap (macro-step-input-supply-cap input)
     #:minerals (resource-ledger-avail-min ledger)
     #:gas (resource-ledger-avail-gas ledger)
     #:mineral-rate (resource-ledger-m-rate-sec ledger)
     #:gas-rate (resource-ledger-g-rate-sec ledger)
     #:enemy-base-pts owm-enemy-base-pts
     #:enemy-main-x enemy-main-x
     #:enemy-main-y enemy-main-y
     #:desired-comp-mix (macro-engine-state-last-comp-mix st)
     #:ready-bldg-counts (macro-step-input-ready-bldg-counts input)
     #:researched-upgrades (macro-step-input-researched-upgrades input)
     #:under-immediate-attack? imminent-home-danger-eng?
     #:require-air-hunter-headroom? reserve-air-hunter-eng?
     #:believed-enemy-air-val believed-enemy-air-val-eng
     #:perception fp))
  (define suppressed-t1
    (if (maxout-cycling-directive-suppress-t1-fillers? cycling-dir)
        (maxout-cycling-directive-suppressed-unit-types cycling-dir)
        '()))

  ;; Stage 4 & 5: Addon-Before-Filler -> Tech/Upgrades -> Neural Larva Split & Infra -> Combat Units
  (define pt-backbone-target-eng
    (cond
      [(eq? race 'Terran)
       (cond [(and (>= r-bases-eng 4) (>= workers-now 50)) 8] ; pro-data: 4b >= 50 SCVs targets 8 Barracks
             [(and (>= r-bases-eng 3) (>= workers-now 54)) 8] ; pro-data: 3b >= 54 SCVs targets 8 Barracks
             [(and (>= r-bases-eng 3) (>= workers-now 48)) 7] ; pro-data: 3b >= 48 SCVs targets 7 Barracks
             [else 0])]
      [(eq? race 'Protoss)
       (cond [(and (>= r-bases-eng 4) (>= workers-now 56)) 10] ; pro-data: 4b >= 56 Probes targets 10..12 Gateways
             [(and (>= r-bases-eng 3) (>= workers-now 48)) 8]  ; pro-data: 3b >= 48 Probes targets 8 Gateways
             [else 0])]
      [else 0]))
  (define (pt-backbone-need-resv-now? cm)
    (and (> pt-backbone-target-eng 0)
         (not imminent-crisis-outnumbered?)
         (< (count-equivalent-structures (perception-aware-total-bldgs input)
                                         (if (eq? race 'Terran) 'barracks 'gateway))
            pt-backbone-target-eng)
         (= (idle-core-tech-unit-min-headroom ledger input we-plan cm
                                              #:suppressed-units suppressed-t1)
            0)))
  (define infra-ran? #f)
  (define desired-addons (hasheq))
  (define cc-out
    (run-counter-comp-solver! st ledger input bo-front we-plan
                              #:suppressed-units suppressed-t1
                              #:comp-memo-box comp-memo-box
                              #:worker-training-allowed?
                              (lambda ()
                                (not (and reserve-air-hunter-eng?
                                          (>= (ledger-used-sup-now) (- SC2-MAX-SUPPLY 8))))) ; physics: 192/200 ground cap
                              #:safe-infra-proc
                              (lambda (cm)
                                (set! infra-ran? #t)
                                (define allow-bb-res?
                                  (and (< (resource-ledger-avail-min ledger) 150) ; sc2-constant: 150M Barracks/Gateway cost
                                       (pt-backbone-need-resv-now? cm)))
                                (set! desired-addons
                                      (run-infra-scaler! ledger input bo-front we-plan cm
                                                         #:reserve-air-hunter-supply? reserve-air-hunter-eng?
                                                         #:allow-backbone-reserve? allow-bb-res?)))))
  (when (and (not memo-hit-vec) (vector? (unbox comp-memo-box)))
    (hash-set! *engine-comp-memo-table* st
               (vector frame-eng 0 comp-memo-sig (unbox comp-memo-box))))
  (define comp-mix (counter-comp-outcome-comp-mix cc-out))
  (when (= (hash-count desired-addons) 0)
    (set! desired-addons (counter-comp-outcome-desired-addons cc-out)))

  ;; Top off any leftover unspent Zerg Larvae into Drones up to `W*` when not in acute breach,
  ;; and run fallback Infra Scaler if deferred during Step 5b.
  ;; W70-P0-2: Consult OWM remembered enemy structures + believed enemy air value (never visible-only `fp-enemy-count`)
  ;; so AA Queen mineral reservation holds even after our Overlord leaves vision of the enemy Stargate/Spire!
  (define fp-topoff (macro-step-input-perception input))
  (define enemy-kb-topoff
    (if sum (opponent-world-summary-known-bldg-counts sum) (hasheq)))
  (define (enemy-air-bldg-known? bsym)
    (> (max (owm-or-fp-enemy-count owm fp-topoff bsym)
            (ht-int enemy-kb-topoff bsym 0))
       0))
  (define owm-or-vis-enemy-air-tech?
    (or (enemy-air-bldg-known? 'stargate)
        (enemy-air-bldg-known? 'fleet-beacon)
        (enemy-air-bldg-known? 'spire)
        (enemy-air-bldg-known? 'greater-spire)
        (>= believed-enemy-air-val-eng 150.0))) ; physics: OWM-remembered or visible enemy air tech bay or >= 1 armed enemy flyer
  (define hold-topoff-for-aa-queen?
    (and (eq? race 'Zerg)
         owm-or-vis-enemy-air-tech?
         (< (count-equivalent-units (macro-step-input-unit-counts input) 'queen) 6) ; pro-data: 6 AA Queens target
         (>= workers-now 34) ; pro-data: >= 34w 2-base Drone floor established
         (> (ledger-open-slot-count ledger 'townhall-any) 0)
         (< (resource-ledger-avail-min ledger) 150))) ; physics: hold < 150M topoff so open Hatchery trains AA Queen next step
  (when (and (eq? race 'Zerg)
             (not hold-topoff-for-aa-queen?)
             (not (and reserve-air-hunter-eng?
                       (>= (ledger-used-sup-now) (- SC2-MAX-SUPPLY 8)))) ; physics: preserve 192..200 supply for air hunters
             (> (worker-expand-plan-zerg-worker-frac we-plan) 0.0)
             (not (and (<= (macro-step-input-frame input) 10800)
                       (>= workers-now (if (eq? (macro-step-input-enemy-race input) 'Zerg) 54 64)))) ; pro-data: hold post-Step-6 topoff once 8m worker target met
             (not (and (>= workers-now (if (eq? (macro-step-input-enemy-race input) 'Zerg) 54 64)) ; pro-data: 64w 8m floor met
                       (>= (resource-ledger-avail-gas ledger) 250) ; physics: >= 250G unspent Vespene needs >=100M for Hydra/Roach/Corruptor
                       (< (resource-ledger-avail-min ledger) 200)))) ; physics: preserve < 200M for Step 6 gas army instead of Zeno 50M Drone nibble
    (run-worker-training! ledger input we-plan #:tier 'T2-macro))
  (unless infra-ran?
    (define post-cc-core-hm
      (if (and (macro-engine-state-cap-air-latched? st)
               (>= r-bases-eng 3) ; pro-data: >= 3 bases anti-capital fleet scaling
               (>= ally-sup-now (* 0.75 (worker-expand-plan-army-safety-floor we-plan)))) ; governor-param: >= 0.75x AA parity
          0
          (idle-core-tech-unit-min-headroom ledger input we-plan comp-mix
                                            #:suppressed-units suppressed-t1)))
    (define allow-fallback-bb-res?
      (and (= post-cc-core-hm 0)
           (pt-backbone-need-resv-now? comp-mix)))
    (when (or (= post-cc-core-hm 0)
              (>= (resource-ledger-avail-min ledger) (+ post-cc-core-hm 150)) ; physics: 150M Gate/Rax + <=275M core tech headroom
              allow-fallback-bb-res?)
      (set! desired-addons
            (run-infra-scaler! ledger input bo-front we-plan comp-mix
                               #:reserve-air-hunter-supply? reserve-air-hunter-eng?
                               #:allow-backbone-reserve? allow-fallback-bb-res?))))

  ;; Stage 5c: Endgame Split-Map Continuous Pre-Expansion, Orthogonal T3 Pre-Unlock & Air Chaining
  (apply-endgame-split-map-goals! ledger input owm fp r-bases-eng workers-now imminent-home-danger-eng?)

  ;; Decoupled Gas Stoichiometry Report (`G*` strictly independent of `worker-target` & mineral `sav=`)
  (define gas-pull-cnt
    (if (bo-front-result? bo-front)
        (bo-front-result-active-gas-pull-count bo-front)
        0))
  (define bo-owns-geysers?
    (and (bo-front-result? bo-front)
         (not (bo-front-result-handoff-active? bo-front))
         (< (macro-step-input-supply-used input) 38))) ; pro-data: past 38 supply, closed-loop G* paces 2-base gas
  (define flow-report
    (compute-flow-stoichiometry ledger input
                                #:comp-mix comp-mix
                                #:active-gas-pull-count gas-pull-cnt
                                #:rich-geysers rich-geysers
                                #:bo-saturate-geysers? bo-owns-geysers?
                                #:posture (worker-expand-plan-posture we-plan)
                                #:goals goals
                                #:hysteresis-key st))
  (set-macro-engine-state-last-flow-report! st flow-report)

  ;; Macro Energy Ability Delegation (`macro-ability-policy.rkt`)
  (define ability-decs
    (evaluate-step-macro-abilities st
                                   input
                                   bo-front
                                   (worker-expand-plan-posture we-plan)
                                   (counter-comp-outcome-cloak-risk cc-out)
                                   bo-scouts scouted-eb-eng))

  ;; Synthesize & coalesce batched `macro-order` outputs
  (define dirs-by-sym (bo-exec-outcome-directives-by-sym bo-out))
  (define r-upgs (macro-step-input-researched-upgrades input))
  (define raw-orders
    (append (bo-exec-outcome-swap-orders bo-out)
            (for/list ([req (in-list (ledger-committed-requests ledger))])
              (ledger-request->macro-order req dirs-by-sym r-upgs))))
  (define orders0 (coalesce-macro-orders raw-orders))
  (define-values (orders cyber-emitted-now?)
    (if (eq? race 'Protoss)
        (deduplicate-cybercore-orders orders0 (or (>= actual-cybers-in 1) cyber-transit-latched?))
        (values orders0 #f)))
  (when (and cyber-emitted-now?
             (not (frame-perception? fp))
             (= actual-cybers-in 0)
             (macro-engine-state? st))
    (hash-set! *engine-pending-cyber-table* st frame-in))
  (define reservations
    (if (and (eq? race 'Protoss)
             (or (>= actual-cybers-in 1) cyber-transit-latched? cyber-emitted-now?))
        (filter (lambda (rv)
                  (not (eq? (ledger-request-id (ledger-reservation-req rv)) 'cybernetics-core)))
                (resource-ledger-reservations ledger))
        (resource-ledger-reservations ledger)))

  (define saving-sym
    (if (pair? reservations)
        (ledger-request-id (ledger-reservation-req (car reservations)))
        'none))
  (define expansion
    (for/first ([order (in-list orders)] #:when (eq? (macro-order-kind order) 'expand))
      order))
  (define telemetry
    (format "[MACRO_V2] f=~a r=~a post=~a W*=~a B*=~a G*=~a safe=~a ord=~a sav=~a ~a~a"
            (macro-step-input-frame input)
            race
            (worker-expand-plan-posture we-plan)
            (worker-expand-plan-worker-target we-plan)
            (worker-expand-plan-target-bases we-plan)
            (flow-stoichiometry-report-target-gas-workers flow-report)
            (real->decimal-string (worker-expand-plan-army-safety-floor we-plan) 1)
            (length orders)
            saving-sym
            (format-goal-activations-line goals)
            (if expansion
                (format " expansion=~a ~a" (macro-order-reason expansion)
                        (expansion-mining-summary ledger))
                "")))

  (define out
    (macro-step-output
     orders
     reservations
     flow-report
     bo-front
     (worker-expand-plan-posture we-plan)
     (worker-expand-plan-worker-target we-plan)
     (worker-expand-plan-target-bases we-plan)
     (worker-expand-plan-army-safety-floor we-plan)
     comp-mix
     desired-addons
     cycling-dir
     ability-decs
     telemetry))
  (hash-set! *macro-output-directive-table* out goal-dir)
  (when (macro-engine-state? st)
    (hash-set! *macro-output-directive-table* st goal-dir)
    (when step-memo-sig
      (define fresh-rec (vector frame-in 0 step-memo-sig out goal-dir cur-min-in cur-gas-in))
      (define pruned
        (for/list ([r (in-list cached-step-recs)]
                   #:when (and (vector? r)
                               (<= 0 (- frame-in (vector-ref r 0)) 24) ; governor-param: <= 24f recent window
                               (not (and (= (vector-ref r 5) cur-min-in)
                                         (= (vector-ref r 6) cur-gas-in)
                                         (equal? (vector-ref r 2) step-memo-sig)))))
          r))
      (hash-set! *engine-step-memo-table* st
                 (cons fresh-rec (take pruned (min 2 (length pruned))))))) ; governor-param: 3-slot exact-state LRU
  out)

;; Pure drop-in adapter projecting `macro-step-output` to `legacy-macro-decision`
;; without importing `lib/priority-macro-brain.rkt`.
(define (macro-step-output->legacy-decision out)
  (define orders (macro-step-output-orders out))
  (define reservations (macro-step-output-reservations out))
  (define fr (macro-step-output-flow-report out))
  (define bo-front (macro-step-output-bo-front out))

  (define sched-actions
    (for/list ([o (in-list orders)])
      (case (macro-order-kind o)
        [(expand)           (list 'expand (macro-order-sym o))]
        [(build addon)      (list 'build (macro-order-sym o) (macro-order-placement-directive o))]
        [(morph-bldg)       (list 'morph (macro-order-sym o))]
        [(research)         (list 'research (macro-order-sym o))]
        [(swap-addon)       (list 'swap-addon (macro-order-sym o))]
        [(warp-in-batch)    (list 'warp-in (macro-order-sym o) (macro-order-count o))]
        [(morph-unit-batch) (list 'morph-unit (macro-order-sym o) (macro-order-count o))]
        [else               (list 'train (macro-order-sym o) (macro-order-count o))])))
  (define sched-ids (map macro-order-sym orders))
  (define saving-for
    (if (pair? reservations)
        (ledger-request-id (ledger-reservation-req (car reservations)))
        'none))
  (define res-slots
    (remove-duplicates
     (for/list ([r (in-list reservations)] #:when (ledger-reservation-locks-slot? r))
       (ledger-request-producer-slot (ledger-reservation-req r)))))
  (define bo-goal
    (and (bo-front-result? bo-front)
         (pair? (bo-front-result-frontier-steps bo-front))
         (bo-step-target-sym (car (bo-front-result-frontier-steps bo-front)))))
  (define flow-demand
    (hasheq 'mineral-demand-rate (flow-stoichiometry-report-mineral-demand-rate fr)
            'gas-demand-rate     (flow-stoichiometry-report-gas-demand-rate fr)
            'desired-gas-workers (flow-stoichiometry-report-target-gas-workers fr)))

  (legacy-macro-decision
   sched-actions
   sched-ids
   saving-for
   (flow-stoichiometry-report-reserved-min-total fr)
   (flow-stoichiometry-report-reserved-gas-total fr)
   res-slots
   bo-goal
   '()
   #f
   (macro-step-output-telemetry-line out)
   flow-demand
   (macro-step-output-desired-addons out)))

;; =============================================================================
;; Wave 32 Tail Helpers (fixed positional arity for 100% `.zo` linklet invariance)
;; =============================================================================

(define ENGINE-SINGLETON-TECH-SYMS
  '(spawning-pool roach-warren baneling-nest hydralisk-den lurker-den lurker-den-mp
    infestation-pit spire greater-spire ultralisk-cavern
    cybernetics-core twilight-council robotics-bay templar-archive dark-shrine fleet-beacon
    ghost-academy fusion-core))

(define (resolve-active-tumor-count input fp)
  (define anchors (macro-step-input-anchors-xy input))
  (define explicit-cnt
    (and (hash? anchors)
         (let ([v (hash-ref anchors 'active-tumor-count #f)])
           (and (real? v) (max 0 (inexact->exact (floor v)))))))
  (cond
    [explicit-cnt explicit-cnt]
    [else
     (define tot (macro-step-input-total-bldg-counts input))
     (define units (macro-step-input-unit-counts input))
     (define from-tot
       (+ (ht-int tot 'creep-tumor 0)
          (ht-int tot 'creep-tumor-burrowed 0)
          (ht-int tot 'creep-tumor-queen 0)))
     (define from-units
       (+ (ht-int units 'creep-tumor 0)
          (ht-int units 'creep-tumor-burrowed 0)
          (ht-int units 'creep-tumor-queen 0)))
     (define from-fp
       (if (frame-perception? fp)
           (+ (fp-ally-total-count fp 'creep-tumor)
              (fp-ally-total-count fp 'creep-tumor-burrowed)
              (fp-ally-total-count fp 'creep-tumor-queen))
           0))
     (max from-tot from-units from-fp)]))

(define (resolve-endgame-enemy-bases-and-main input owm fp)
  (define anchors (macro-step-input-anchors-xy input))
  (define anchor-main
    (and (hash? anchors)
         (or (let ([p (hash-ref anchors 'enemy-main #f)])
               (and (pair? p) (real? (car p)) (real? (cdr p))
                    (cons (exact->inexact (car p)) (exact->inexact (cdr p)))))
             (let ([ex (hash-ref anchors 'enemy-x #f)]
                   [ey (hash-ref anchors 'enemy-y #f)])
               (and (real? ex) (real? ey)
                    (cons (exact->inexact ex) (exact->inexact ey)))))))
  (define anchor-pts
    (if (and (hash? anchors) (list? (hash-ref anchors 'enemy-base-pts #f)))
        (filter (lambda (p) (and (pair? p) (real? (car p)) (real? (cdr p))))
                (hash-ref anchors 'enemy-base-pts '()))
        '()))
  (define owm-pts
    (if owm (owm-confirmed-enemy-base-pts owm) '()))
  (define ring-pts
    (if owm
        (for/list ([pe (in-list (owm-expansion-ring-pad-entries owm))]
                   #:when (and (pad-belief-entry? pe)
                               (eq? (pad-belief-entry-state pe) 'confirmed-base)))
          (cons (exact->inexact (pad-belief-entry-x pe))
                (exact->inexact (pad-belief-entry-y pe))))
        '()))
  (define fp-pts
    (if (frame-perception? fp)
        (filter-map
         (lambda (th)
           (and (hash? th)
                (real? (hash-ref th 'x #f))
                (real? (hash-ref th 'y #f))
                (cons (exact->inexact (hash-ref th 'x))
                      (exact->inexact (hash-ref th 'y)))))
         (frame-perception-enemy-ths fp))
        '()))
  (define merged-pts
    (let loop ([rem (append anchor-pts owm-pts ring-pts fp-pts)] [acc '()])
      (cond
        [(null? rem) (reverse acc)]
        [else
         (define p (car rem))
         (define px (exact->inexact (car p)))
         (define py (exact->inexact (cdr p)))
         (define dup?
           (for/or ([q (in-list acc)])
             (define dx (- px (car q)))
             (define dy (- py (cdr q)))
             (<= (+ (* dx dx) (* dy dy)) 64.0))) ; physics: 8.0t^2 duplicate enemy TownHall pad dedup radius
         (loop (cdr rem) (if dup? acc (cons (cons px py) acc)))])))
  (define main-pt
    (or anchor-main
        (and (pair? owm-pts) (car owm-pts))
        (and (pair? merged-pts) (car merged-pts))))
  (values merged-pts
          (and main-pt (car main-pt))
          (and main-pt (cdr main-pt))))

(define (apply-endgame-split-map-goals! ledger input owm fp r-bases workers imminent-home-danger?)
  (define sup-used (macro-step-input-supply-used input))
  (define avail-m (resource-ledger-avail-min ledger))
  (define avail-g (resource-ledger-avail-gas ledger))
  (define has-min-core-resv?
    (for/or ([rv (in-list (resource-ledger-reservations ledger))])
      (define rq (ledger-reservation-req rv))
      (and (eq? (ledger-request-tier rq) 'T1-core)
           (> (ledger-request-min-cost rq) 0))))
  (when (and (>= r-bases 3) ; pro-data: >= 3 ready bases before endgame split-map planner engages
             (not imminent-home-danger?)
             (or (>= avail-m 1200) ; pro-data: >= 1200M mineral bank split-map / remax window
                 (and (>= sup-used 184) ; pro-data: >= 184 supply near-maxout pre-unlock window
                      (>= avail-m 450)  ; physics: >= 450M ensures +2/+3 250M upgrades are never starved
                      (not has-min-core-resv?))))
    (define race (macro-step-input-race input))
    (define rdy (macro-step-input-ready-bldg-counts input))
    (define tot0 (macro-step-input-total-bldg-counts input))
    (define r-upgs (macro-step-input-researched-upgrades input))
    (define p-upgs0 (macro-step-input-pending-upgrades input))
    (define live-tot (make-hasheq))
    (when (hash? tot0)
      (for ([(k v) (in-hash tot0)])
        (hash-set! live-tot k (ht-int tot0 k 0))))
    (define live-p-upgs p-upgs0)
    (for ([req (in-list (ledger-committed-requests ledger))])
      (define rid (ledger-request-id req))
      (if (eq? (ledger-request-action-kind req) 'research)
          (unless (memq rid live-p-upgs)
            (set! live-p-upgs (cons rid live-p-upgs)))
          (hash-set! live-tot rid (+ (hash-ref live-tot rid 0) (ledger-request-count req)))))
    (for ([res (in-list (resource-ledger-reservations ledger))])
      (define req (ledger-reservation-req res))
      (define rid (ledger-request-id req))
      (if (eq? (ledger-request-action-kind req) 'research)
          (unless (memq rid live-p-upgs)
            (set! live-p-upgs (cons rid live-p-upgs)))
          (hash-set! live-tot rid (+ (hash-ref live-tot rid 0) (ledger-request-count req)))))
    (define t-bases
      (max r-bases
           (case race
             [(Zerg)    (count-equivalent-structures live-tot 'hatchery)]
             [(Protoss) (count-equivalent-structures live-tot 'nexus)]
             [else      (count-equivalent-structures live-tot 'command-center)])))
    (define-values (min-half-sec exp-bases _rem-val)
      (if (frame-perception? fp)
          (fp-base-half-depletion-horizon-sec fp)
          (values +inf.0 0 0.0)))
    (define anti-hint (if owm (owm-anti-counter-t3-recommendation owm) #f))
    (define split-plan
      (plan-endgame-split-map-goals
       race
       #:active-bases r-bases
       #:total-bases t-bases
       #:depleting-bases exp-bases
       #:min-base-half-deplete-sec min-half-sec
       #:expiring-base-count exp-bases
       #:minerals avail-m
       #:gas avail-g
       #:supply-used sup-used
       #:workers workers
       #:ready-bldg-counts rdy
       #:total-bldg-counts live-tot
       #:researched-upgrades r-upgs
       #:pending-upgrades live-p-upgs
       #:enemy-anti-counter-hint anti-hint
       #:under-rush-crisis? imminent-home-danger?))
    (define units (macro-step-input-unit-counts input))
    (define refusals (macro-step-input-physical-refusals input))
    (define frame (macro-step-input-frame input))
    (for ([g (in-list (endgame-split-map-plan-goal-specs split-plan))])
      (define gid (endgame-goal-spec-id g))
      (define gkind (endgame-goal-spec-kind g))
      (define gtgt (endgame-goal-spec-target-count g))
      (define node (lookup-sc2-tech-node gid))
      (when (and node
                 (not (refusal-active? refusals gid frame))
                 (tech-prereqs-ready? gid rdy units r-upgs))
        (define cur-cnt
          (if (eq? gkind 'research)
              (if (or (memq gid r-upgs) (memq gid live-p-upgs)) 1 0)
              (count-equivalent-structures live-tot gid)))
        (define eff-tgt
          (if (memq gid ENGINE-SINGLETON-TECH-SYMS)
              (min 1 gtgt)
              gtgt))
        (when (< cur-cnt eff-tgt)
          (define slot (resolve-producer-slot-for-node ledger gid))
          (define tier
            (if (memq (endgame-goal-spec-track g) '(economy-expansion tech-infrastructure))
                'T1-core
                'T3-scaling))
          (define mc (sc2-tech-node-min-cost node))
          (define gc (sc2-tech-node-gas-cost node))
          (define req
            (ledger-request gid
                            'infra
                            tier
                            (tech-node-action-kind node)
                            mc
                            gc
                            0
                            slot
                            (tech-node-slot-duration-sec node)
                            1
                            #f
                            (endgame-goal-spec-reason g)))
          (define dt-fund
            (max (/ (exact->inexact (max 0 (- mc (resource-ledger-avail-min ledger))))
                    (max 0.5 (resource-ledger-m-rate-sec ledger))) ; physics: >= 0.5 M/s floor
                 (if (> gc 0)
                     (/ (exact->inexact (max 0 (- gc (resource-ledger-avail-gas ledger))))
                        (max 0.25 (resource-ledger-g-rate-sec ledger))) ; physics: >= 0.25 G/s floor
                     0.0)))
          (cond
            [(ledger-try-commit! ledger req)
             (if (eq? gkind 'research)
                 (set! live-p-upgs (cons gid live-p-upgs))
                 (hash-set! live-tot gid (add1 (hash-ref live-tot gid 0))))]
            [(and (eq? tier 'T1-core)
                  (not (eq? (tech-node-action-kind node) 'morph-bldg))
                  (<= dt-fund 28.0)) ; governor-param: <= 28.0s funding window for endgame expansion / orthogonal T3 unlock
             (when (ledger-reserve! ledger req)
               (if (eq? gkind 'research)
                   (set! live-p-upgs (cons gid live-p-upgs))
                   (hash-set! live-tot gid (add1 (hash-ref live-tot gid 0)))))])))))
  (void))

(define (extract-terran-supply-drop-depots fp)
  (if (not (frame-perception? fp))
      '()
      (let ([by-tag (frame-perception-ally-by-tag fp)]
            [acc '()])
        (for ([b (in-hash-values by-tag)] #:when (hash? b))
          (define raw-sym (or (hash-ref b 'type #f) (hash-ref b 'unit-type #f)))
          (when (memq raw-sym '(supply-depot supply-depot-lowered))
            (define dtag (or (hash-ref b 'id #f) (hash-ref b 'tag 0)))
            (define bp-raw (or (hash-ref b 'build-progress #f) (hash-ref b 'build_progress 1.0)))
            (define done?
              (and (>= (if (real? bp-raw) (exact->inexact bp-raw) 1.0) SC2-BUILD-COMPLETE-PROGRESS)
                   (not (eq? (hash-ref b 'under-construction #f) #t))
                   (not (eq? (hash-ref b 'is-completed #t) #f))))
            (define buffs (hash-ref b 'buffs '()))
            (define buff-ids (hash-ref b 'buff-ids (hash-ref b 'buff_ids '())))
            (define already-up?
              (or (eq? (hash-ref b 'already-upgraded? #f) #t)
                  (eq? (hash-ref b 'supply-drop? #f) #t)
                  (and (list? buffs)
                       (or (memv 12 buffs) ; physics: SC2 BuffId.SUPPLYDROP = 12
                           (memq 'supply-drop buffs)
                           (memq 'supplydrop buffs)
                           (memq 'extra-supplies buffs)
                           (memq 'calldown-extra-supplies buffs)))
                  (and (list? buff-ids)
                       (memv 12 buff-ids)))) ; physics: SC2 BuffId.SUPPLYDROP = 12
            (when (and (exact-integer? dtag) (> dtag 0) done? (not already-up?))
              (set! acc
                    (cons (macro-depot-info dtag
                                            raw-sym
                                            (exact->inexact (hash-ref b 'x 32.0))
                                            (exact->inexact (hash-ref b 'y 32.0))
                                            #t
                                            #f)
                          acc)))))
        acc)))

(define (terran-depot-nearly-done? input fp)
  (define etas (macro-step-input-in-progress-etas-sec input))
  (define eta-near?
    (and (hash? etas)
         (let ([d-eta (hash-ref etas 'supply-depot #f)])
           (and (real? d-eta) (> d-eta 0.0) (<= d-eta 3.5))))) ; physics: <= 3.5s remaining on completing SupplyDepot
  (or eta-near?
      (and (frame-perception? fp)
           (for/or ([ib (in-list (frame-perception-ally-in-prog-bldgs fp))])
             (and (hash? ib)
                  (memq (or (hash-ref ib 'type #f) (hash-ref ib 'unit-type #f))
                        '(supply-depot supply-depot-lowered))
                  (let ([bp (or (hash-ref ib 'build-progress #f) (hash-ref ib 'build_progress 0.0))])
                    (and (real? bp)
                         (>= (exact->inexact bp) 0.84) ; physics: >= 84% progress = <= 3.4s left on 21s SupplyDepot
                         (< (exact->inexact bp) SC2-BUILD-COMPLETE-PROGRESS))))))))

(define engine-proactive-scan-loop-table (make-weak-hasheq))

(define ENGINE-FOG-SPLASH-SYMS
  '(siege-tank siege-tank-sieged lurker lurker-mp lurker-burrowed lurker-mp-burrowed
    high-templar disruptor colossus widow-mine-burrowed))

(define (resolve-terran-fog-splash-and-tech-xy input owm fp frame posture)
  (define anchors (macro-step-input-anchors-xy input))
  (define-values (eb-pts en-main-x en-main-y)
    (resolve-endgame-enemy-bases-and-main input owm fp))
  (define explicit-fog-xy
    (and (hash? anchors)
         (let ([p (hash-ref anchors 'fog-splash-threat-xy #f)])
           (and (pair? p) (real? (car p)) (real? (cdr p))
                (cons (exact->inexact (car p)) (exact->inexact (cdr p)))))))
  (define-values (acx acy acnt)
    (if (and (frame-perception? fp) (pair? (frame-perception-ally-combat-units fp)))
        (for/fold ([sx 0.0] [sy 0.0] [n 0]) ([cu (in-list (frame-perception-ally-combat-units fp))])
          (if (and (hash? cu) (real? (hash-ref cu 'x #f)) (real? (hash-ref cu 'y #f)))
              (values (+ sx (exact->inexact (hash-ref cu 'x)))
                      (+ sy (exact->inexact (hash-ref cu 'y)))
                      (add1 n))
              (values sx sy n)))
        (values 0.0 0.0 0)))
  (define army-cx (and (> acnt 0) (/ acx (exact->inexact acnt))))
  (define army-cy (and (> acnt 0) (/ acy (exact->inexact acnt))))
  (define ally-cus
    (if (and (frame-perception? fp) (pair? (frame-perception-ally-combat-units fp)))
        (frame-perception-ally-combat-units fp)
        '()))
  (define owm-fog-unit-xy
    (and (not explicit-fog-xy)
         army-cx army-cy
         (opponent-world-model? owm)
         (let ([best-pt #f] [best-d2 +inf.0])
           (for ([rec (in-hash-values (opponent-world-model-known-units owm))])
             (define age (- frame (tracked-enemy-unit-last-seen-frame rec)))
             (when (and (memq (tracked-enemy-unit-type rec) ENGINE-FOG-SPLASH-SYMS)
                        (> age 8) ; physics: > 8f unseen in fog (not currently in visible frame)
                        (<= age 1568)) ; pro-data: <= 70.0s recent fogged siege/splash sighting
               (define ux (tracked-enemy-unit-x rec))
               (define uy (tracked-enemy-unit-y rec))
               (define-values (fsx fsy fn)
                 (for/fold ([sx 0.0] [sy 0.0] [n 0]) ([cu (in-list ally-cus)])
                   (if (and (hash? cu) (real? (hash-ref cu 'x #f)) (real? (hash-ref cu 'y #f)))
                       (let ([cx0 (exact->inexact (hash-ref cu 'x))]
                             [cy0 (exact->inexact (hash-ref cu 'y))])
                         (if (<= (+ (sqr (- ux cx0)) (sqr (- uy cy0))) 784.0) ; physics: <= 28.0t^2 forward push vanguard
                             (values (+ sx cx0) (+ sy cy0) (add1 n))
                             (values sx sy n)))
                       (values sx sy n))))
               (define ref-cx (if (>= fn 6) (/ fsx (exact->inexact fn)) army-cx)) ; pro-data: >= 6 vanguard units override home-rally skew
               (define ref-cy (if (>= fn 6) (/ fsy (exact->inexact fn)) army-cy))
               (define d2 (+ (sqr (- ux ref-cx)) (sqr (- uy ref-cy))))
               (when (and (>= d2 100.0) (<= d2 625.0) (< d2 best-d2)) ; physics: 10.0..25.0t pre-push scan band
                 (set! best-d2 d2)
                 (set! best-pt (cons ux uy)))))
           best-pt)))
  (define sum (resolve-owm-summary owm))
  (define enemy-has-siege-or-splash?
    (or (and sum (> (opponent-world-summary-enemy-siege-or-turtle-count sum) 0))
        (and sum
             (let ([ku (opponent-world-summary-known-unit-counts sum)])
               (for/or ([s (in-list ENGINE-FOG-SPLASH-SYMS)]) (> (ht-int ku s 0) 0))))
        (and (eq? (macro-step-input-enemy-race input) 'Terran)
             (>= frame 4032)))) ; pro-data: >= 3:00 TvT/TvX front push risks fogged 13t Siege Tanks
  (define vis-splash-already-close?
    (and army-cx army-cy (frame-perception? fp)
         (for/or ([eu (in-list (frame-perception-enemy-combat-units fp))])
           (and (hash? eu)
                (memq (or (hash-ref eu 'type #f) (hash-ref eu 'unit-type #f)) ENGINE-FOG-SPLASH-SYMS)
                (real? (hash-ref eu 'x #f)) (real? (hash-ref eu 'y #f))
                (<= (+ (sqr (- (exact->inexact (hash-ref eu 'x)) army-cx))
                       (sqr (- (exact->inexact (hash-ref eu 'y)) army-cy)))
                    182.25))))) ; physics: <= 13.5t^2 already spotted in live vision
  (define owm-front-pad-xy
    (and (not explicit-fog-xy)
         (not owm-fog-unit-xy)
         army-cx army-cy
         (not (memq posture '(defend-worker-rush defend-rush)))
         enemy-has-siege-or-splash?
         (not vis-splash-already-close?)
         (let ([best-pt #f] [best-d2 +inf.0])
           (for ([bp (in-list eb-pts)])
             (define d2 (+ (sqr (- (car bp) army-cx)) (sqr (- (cdr bp) army-cy))))
             (when (and (>= d2 169.0) (<= d2 529.0) (< d2 best-d2)) ; physics: 13.0..23.0t approaching enemy front
               (set! best-d2 d2)
               (set! best-pt bp)))
           best-pt)))
  (values (or explicit-fog-xy owm-fog-unit-xy owm-front-pad-xy) en-main-x en-main-y))
