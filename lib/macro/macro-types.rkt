#lang racket/base

;; =============================================================================
;; Layer 2/3 Clean-Sheet Macro Engine Contracts (`lib/macro/macro-types.rkt`)
;; =============================================================================

(provide (struct-out ledger-request)
         (struct-out ledger-reservation)
         (struct-out flow-stoichiometry-report)
         (struct-out macro-engine-state)
         (struct-out macro-order)
         (struct-out macro-step-input)
         (struct-out macro-step-output)
         (struct-out legacy-macro-decision))

(struct ledger-request
  (id                   ;; Symbol
   controller           ;; 'supply | 'bo | 'worker-expand | 'counter-comp | 'infra
   tier                 ;; 'T0-survival | 'T1-core | 'T2-macro | 'T3-scaling
   action-kind          ;; 'train | 'build | 'expand | 'morph-unit | 'morph-bldg | 'addon | 'research
   min-cost             ;; Exact-Nonnegative-Integer
   gas-cost             ;; Exact-Nonnegative-Integer
   supply-cost          ;; Exact-Nonnegative-Integer
   producer-slot        ;; Symbol
   slot-duration-sec    ;; Flonum
   count                ;; Exact-Positive-Integer
   hint-xy              ;; #f or (cons Flonum Flonum)
   reason)              ;; Symbol
  #:transparent)

(struct ledger-reservation
  (req                  ;; ledger-request
   cum-min-needed       ;; Flonum
   cum-gas-needed       ;; Flonum
   eta-fund-sec         ;; Flonum
   locks-slot?)         ;; Boolean
  #:transparent)

(struct flow-stoichiometry-report
  (m-rate-sec           ;; Flonum
   g-rate-sec           ;; Flonum
   m-facility-drain-sec ;; Flonum
   g-facility-drain-sec ;; Flonum
   reserved-min-total   ;; Exact-Nonnegative-Integer
   reserved-gas-total   ;; Exact-Nonnegative-Integer
   forward-tech-gas-sec ;; Flonum
   mineral-demand-rate  ;; Flonum
   gas-demand-rate      ;; Flonum
   target-gas-workers)  ;; Exact-Nonnegative-Integer
  #:transparent)

(struct macro-engine-state
  (active-playbook      ;; #f or bo-playbook
   bo-branched-reason   ;; #f or Symbol
   bo-handoff-active?   ;; Boolean
   produced-units       ;; Mutable-HashTable: Symbol -> Exact-Nonnegative-Integer
   prev-unit-counts     ;; Immutable-HashTable: Symbol -> Exact-Nonnegative-Integer
   last-posture         ;; Symbol
   cap-air-latched?     ;; Boolean
   policy-latch         ;; Any (macro-policy-latch)
   last-comp-mix        ;; Immutable-HashTable: Symbol -> Flonum
   last-flow-report)    ;; #f or flow-stoichiometry-report
  #:mutable #:transparent)

(struct macro-order
  (kind                 ;; 'train-batch | 'warp-in-batch | 'morph-unit-batch | 'morph-bldg | 'build | 'expand | 'addon | 'swap-addon | 'research | 'macro-ability
   sym                  ;; Symbol
   count                ;; Exact-Positive-Integer
   producer-slot        ;; Symbol
   placement-directive  ;; 'auto | 'main | 'natural | 'natural-wall | 'third | 'in-main-safe | 'proxy
   chrono?              ;; Boolean
   hint-xy              ;; #f or (cons Flonum Flonum)
   tier                 ;; 'T0-survival | 'T1-core | 'T2-macro | 'T3-scaling
   reason)              ;; Symbol
  #:transparent)

(struct macro-step-input
  (frame                ;; Exact-Nonnegative-Integer
   race                 ;; 'Zerg | 'Terran | 'Protoss
   enemy-race           ;; Symbol
   minerals             ;; Exact-Nonnegative-Integer
   gas                  ;; Exact-Nonnegative-Integer
   supply-used          ;; Exact-Nonnegative-Integer
   supply-cap           ;; Exact-Nonnegative-Integer
   pending-supply       ;; Supply points from pending providers only. Town halls use counts and ETAs.
   larva-count          ;; Exact-Nonnegative-Integer
   mineral-harvesters   ;; Exact-Nonnegative-Integer
   gas-harvesters       ;; Exact-Nonnegative-Integer
   ready-bldg-counts    ;; Immutable-HashTable: Symbol -> Exact-Nonnegative-Integer
   total-bldg-counts    ;; Immutable-HashTable: Symbol -> Exact-Nonnegative-Integer
   unit-counts          ;; Immutable-HashTable: Symbol -> Exact-Nonnegative-Integer
   produced-unit-counts ;; #f or Immutable-HashTable: Symbol -> Exact-Nonnegative-Integer
   researched-upgrades  ;; (Listof Symbol)
   pending-upgrades     ;; (Listof Symbol)
   open-slots           ;; Immutable-HashTable: Symbol -> Exact-Nonnegative-Integer
   slot-next-free-sec   ;; Immutable-HashTable: Symbol -> Flonum
   in-progress-etas-sec ;; Immutable-HashTable: Symbol -> Flonum
   physical-refusals    ;; Any
   perception           ;; Any (frame-perception)
   owm                  ;; Any (opponent-world-model or summary)
   override-playbook    ;; #f or bo-playbook
   anchors-xy)          ;; Immutable-HashTable
  #:transparent)

(struct macro-step-output
  (orders               ;; (Listof macro-order)
   reservations         ;; (Listof ledger-reservation)
   flow-report          ;; flow-stoichiometry-report
   bo-front             ;; Any (bo-front-result)
   posture              ;; Symbol
   worker-target        ;; Exact-Nonnegative-Integer
   target-bases         ;; Exact-Positive-Integer
   army-safety-floor    ;; Flonum
   comp-mix             ;; Immutable-HashTable: Symbol -> Flonum
   desired-addons       ;; Immutable-HashTable
   cycling-raid         ;; Any
   ability-decisions    ;; Immutable-HashTable
   telemetry-line)      ;; String
  #:transparent)

(struct legacy-macro-decision
  (scheduled-actions    ;; (Listof Any)
   scheduled-ids        ;; (Listof Symbol)
   saving-for           ;; Symbol
   reserved-min-floor   ;; Exact-Nonnegative-Integer
   reserved-gas-floor   ;; Exact-Nonnegative-Integer
   reserved-slots       ;; (Listof Symbol)
   bo-active-goal       ;; Any
   repaired-prereqs     ;; (Listof Symbol)
   priority-schedule    ;; Any
   log-line             ;; String
   flow-demand          ;; Immutable-HashTable
   desired-addons)      ;; Immutable-HashTable
  #:transparent)
