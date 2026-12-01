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
         "../plan/macro-ability-policy.rkt"
         "../plan/endgame-supply-cycling.rkt"
         "macro-types.rkt"
         "tech-dag.rkt"
         "resource-ledger.rkt"
         "supply-governor.rkt"
         "bo-executor.rkt"
         "worker-and-expand-governor.rkt"
         "counter-comp-solver.rkt"
         "infra-scaler.rkt")

(provide (all-from-out "macro-types.rkt")
         make-macro-engine-state
         reset-macro-engine-state!
         step-macro-engine!
         macro-step-output->legacy-decision)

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
    (if dirs (bo-step-directives-placement dirs) 'auto))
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

;; Extracts `macro-ability-policy.rkt` decisions from `frame-perception`, `owm`, and `bo-energy-hints`.
(define (evaluate-step-macro-abilities st input bo-front posture cloak-risk)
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
                (frame-perception-ally-detectors fp))))
     (define hold-scan-hint?
       (and hints (eq? (bo-energy-hints-mule-policy hints) 'hold-one-scan-on-cloak-risk)))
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
        #:cloak-threat-known? (or (>= cloak-risk 0.45) hold-scan-hint?)
        #:owm-tech-entropy entropy
        #:perception fp))
     (define allowed-mule-ocs
       (for/list ([oc (in-list ready-ocs)]
                  #:when (terran-oc-mule-allowed? mule-pol
                                                  (macro-oc-info-tag oc)
                                                  (macro-oc-info-energy oc)))
         (macro-oc-info-tag oc)))
     (define scan-dec
       (evaluate-terran-proactive-scan-policy
        #:loop frame
        #:ready-ocs ready-ocs
        #:self-units self-infos
        #:enemy-units enemy-infos
        #:owm-tech-entropy entropy
        #:cloak-seen? (>= cloak-risk 0.45)
        #:mule-policy mule-pol
        #:perception fp))
     (hasheq 'race 'Terran
             'mule-policy mule-pol
             'allowed-mule-oc-tags allowed-mule-ocs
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
        #:loop frame
        #:perception fp))
     (hasheq 'race 'Protoss
             'recharge-decision rech-dec
             'chrono-hint-targets (if hints (bo-energy-hints-chrono-targets hints) '()))]

    [else
     (define queen-dec
       (plan-zerg-queen-macro-abilities
        #:queens (frame-perception-ally-queens fp)
        #:hatcheries (frame-perception-ally-ths fp)
        #:loop frame
        #:perception fp
        #:under-pressure? under-pressure?
        #:supply-used (macro-step-input-supply-used input)
        #:total-larva-count (macro-step-input-larva-count input)))
     (hasheq 'race 'Zerg
             'queen-decision queen-dec)]))

(define (step-macro-engine! st input)
  (define race (macro-step-input-race input))
  (define fp (macro-step-input-perception input))
  (define rich-geysers
    (if (frame-perception? fp) (fp-ally-rich-geyser-count fp) 0))

  ;; 0. Initialize orthogonal per-step resource & disjoint producer-slot ledger
  (define ledger
    (make-resource-ledger input #:rich-geysers rich-geysers))
  (define-values (bo-world bo-scouts)
    (build-bo-eval-world-and-scouts st input))

  (define cur-pb
    (or (macro-step-input-override-playbook input)
        (macro-engine-state-active-playbook st)))
  (define pre16-owned?
    (playbook-owns-pre16-supply? cur-pb bo-world (macro-engine-state-bo-handoff-active? st)))

  ;; Stage 1: Supply Lead-Time Governor
  (run-supply-governor! ledger input #:bo-owns-pre16-supply? pre16-owned?)

  ;; Stage 2: Declarative Build-Order Executor
  (define bo-out
    (run-bo-executor! st ledger input bo-world bo-scouts))
  (define bo-front (bo-exec-outcome-front-result bo-out))

  ;; Stage 3: Worker, Expansion & TownHall Governor (expansions + OC/PF morphs first)
  (define we-plan
    (plan-worker-and-expand! st ledger input bo-front))

  ;; Post-190 Maxout Supply-Cycling & T1 Clutter Suppression (`endgame-supply-cycling.rkt`)
  (define cycling-dir
    (evaluate-maxout-supply-cycling
     race
     #:supply-used (macro-step-input-supply-used input)
     #:supply-cap (macro-step-input-supply-cap input)
     #:minerals (resource-ledger-avail-min ledger)
     #:gas (resource-ledger-avail-gas ledger)
     #:mineral-rate (resource-ledger-m-rate-sec ledger)
     #:gas-rate (resource-ledger-g-rate-sec ledger)
     #:desired-comp-mix (macro-engine-state-last-comp-mix st)
     #:ready-bldg-counts (macro-step-input-ready-bldg-counts input)
     #:researched-upgrades (macro-step-input-researched-upgrades input)
     #:under-immediate-attack? (memq (worker-expand-plan-posture we-plan)
                                     '(defend-worker-rush defend-rush))
     #:perception fp))
  (define suppressed-t1
    (if (maxout-cycling-directive-suppress-t1-fillers? cycling-dir)
        (maxout-cycling-directive-suppressed-unit-types cycling-dir)
        '()))

  ;; Stage 4 & 5: Discrete Tech/Upgrades -> Safe Workers & Infra -> Combat Unit Batches
  (define infra-ran? #f)
  (define desired-addons (hasheq))
  (define cc-out
    (run-counter-comp-solver! st ledger input bo-front we-plan
                              #:suppressed-units suppressed-t1
                              #:worker-train-thunk
                              (lambda () (run-worker-training! ledger input we-plan))
                              #:safe-infra-proc
                              (lambda (cm)
                                (set! infra-ran? #t)
                                (set! desired-addons
                                      (run-infra-scaler! ledger input bo-front we-plan cm)))))
  (define comp-mix (counter-comp-outcome-comp-mix cc-out))

  ;; Deferred Zerg Drone training & Infra Scaling when under uncovered threat (`ally-sup < s-safe`)
  (when (worker-expand-plan-zerg-yield-larva? we-plan)
    (run-worker-training! ledger input we-plan))
  (unless infra-ran?
    (set! desired-addons
          (run-infra-scaler! ledger input bo-front we-plan comp-mix)))

  ;; Decoupled Gas Stoichiometry Report (`G*` strictly independent of `worker-target`)
  (define gas-pull-cnt
    (if (bo-front-result? bo-front)
        (bo-front-result-active-gas-pull-count bo-front)
        0))
  (define bo-owns-geysers?
    (and (bo-front-result? bo-front)
         (not (bo-front-result-handoff-active? bo-front))))
  (define flow-report
    (compute-flow-stoichiometry ledger input
                                #:comp-mix comp-mix
                                #:active-gas-pull-count gas-pull-cnt
                                #:rich-geysers rich-geysers
                                #:bo-saturate-geysers? bo-owns-geysers?))
  (set-macro-engine-state-last-flow-report! st flow-report)

  ;; Macro Energy Ability Delegation (`macro-ability-policy.rkt`)
  (define ability-decs
    (evaluate-step-macro-abilities st
                                   input
                                   bo-front
                                   (worker-expand-plan-posture we-plan)
                                   (counter-comp-outcome-cloak-risk cc-out)))

  ;; Synthesize & coalesce batched `macro-order` outputs
  (define dirs-by-sym (bo-exec-outcome-directives-by-sym bo-out))
  (define r-upgs (macro-step-input-researched-upgrades input))
  (define raw-orders
    (append (bo-exec-outcome-swap-orders bo-out)
            (for/list ([req (in-list (ledger-committed-requests ledger))])
              (ledger-request->macro-order req dirs-by-sym r-upgs))))
  (define orders (coalesce-macro-orders raw-orders))
  (define reservations (resource-ledger-reservations ledger))

  (define saving-sym
    (if (pair? reservations)
        (ledger-request-id (ledger-reservation-req (car reservations)))
        'none))
  (define telemetry
    (format "[MACRO_V2] f=~a r=~a post=~a W*=~a B*=~a G*=~a safe=~a ord=~a sav=~a"
            (macro-step-input-frame input)
            race
            (worker-expand-plan-posture we-plan)
            (worker-expand-plan-worker-target we-plan)
            (worker-expand-plan-target-bases we-plan)
            (flow-stoichiometry-report-target-gas-workers flow-report)
            (~r (worker-expand-plan-army-safety-floor we-plan) #:precision '(= 1))
            (length orders)
            saving-sym))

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
