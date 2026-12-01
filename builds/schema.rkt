#lang racket/base

;; =============================================================================
;; Layer 1 Declarative Build-Order Schema (`builds/schema.rkt`)
;;
;; Note: Sub-struct is named `bo-directives` (with `make-bo-step-directives`,
;; `bo-step-directives?`, and `bo-step-directives-*` field accessor aliases) so
;; `(bo-step-directives step)` on `(struct bo-step ... directives)` never collides
;; with the sub-struct constructor identifier in `#lang racket/base`.
;; =============================================================================

(provide (struct-out bo-trigger)
         (struct-out bo-directives)
         make-bo-step-directives
         bo-step-directives?
         bo-step-directives-chrono?
         bo-step-directives-pull-off-gas
         bo-step-directives-resaturate-gas?
         bo-step-directives-placement
         bo-step-directives-swap-addon
         bo-step-directives-parallel?
         (struct-out bo-step)
         (struct-out bo-energy-hints)
         (struct-out bo-branch-rule)
         (struct-out bo-handoff-spec)
         (struct-out bo-cheese-meta)
         (struct-out bo-playbook)
         (struct-out bo-eval-world)
         (struct-out bo-scout-signals)
         (struct-out bo-front-result))

(struct bo-trigger
  (kind             ;; 'supply | 'milestone-ready | 'milestone-started | 'gas-at-least | 'min-at-least | 'time-at-least
   threshold        ;; Real
   milestone-sym    ;; (Option Symbol)
   guard-sexp)      ;; (Option Any)
  #:transparent)

(struct bo-directives
  (chrono?          ;; Boolean
   pull-off-gas     ;; Exact-Nonnegative-Integer
   resaturate-gas?  ;; Boolean
   placement        ;; 'auto | 'main | 'natural | 'natural-wall | 'third | 'in-main-safe | 'proxy
   swap-addon       ;; #f | 'reactor | 'techlab
   parallel?)       ;; Boolean
  #:transparent)

(define make-bo-step-directives bo-directives)
(define bo-step-directives? bo-directives?)
(define bo-step-directives-chrono? bo-directives-chrono?)
(define bo-step-directives-pull-off-gas bo-directives-pull-off-gas)
(define bo-step-directives-resaturate-gas? bo-directives-resaturate-gas?)
(define bo-step-directives-placement bo-directives-placement)
(define bo-step-directives-swap-addon bo-directives-swap-addon)
(define bo-step-directives-parallel? bo-directives-parallel?)

(struct bo-step
  (index            ;; Exact-Nonnegative-Integer
   kind             ;; 'build | 'expand | 'morph | 'addon | 'train | 'research
   target-sym       ;; Symbol
   target-count     ;; Exact-Positive-Integer
   count-basis      ;; 'live-or-in-progress | 'produced-or-retire
   trigger          ;; bo-trigger
   prereqs          ;; (Listof Symbol)
   producer-slot    ;; Symbol
   directives)      ;; bo-directives (accessed via bo-step-directives)
  #:transparent)

(struct bo-energy-hints
  (chrono-targets               ;; (Listof Symbol)
   recall-reserve-under-attack? ;; Boolean
   mule-policy                  ;; 'immediate | 'hold-one-scan-on-cloak-risk | 'save-for-push
   scan-reserve-sec             ;; Flonum
   queen-policy)                ;; 'inject-first-then-creep | 'creep-first-after-first-inject
  #:transparent)

(struct bo-branch-rule
  (predicate-sexp   ;; Any
   action-kind      ;; 'switch-playbook | 'abort-to-handoff
   target-build-id  ;; (Option Symbol)
   posture)         ;; (Option Symbol)
  #:transparent)

(struct bo-handoff-spec
  (at-sexp                  ;; Any
   base-comp                ;; Immutable-HashTable: Symbol -> Flonum
   tech-chain               ;; (Listof Symbol)
   upgrade-chain            ;; (Listof Symbol)
   worker-cap               ;; (Option Exact-Positive-Integer)
   worker-cap-release-sec   ;; Flonum
   max-bases)               ;; (Option Exact-Positive-Integer)
  #:transparent)

(struct bo-cheese-meta
  (worker-cap               ;; Exact-Positive-Integer
   max-bases                ;; Exact-Positive-Integer
   proxy-kind               ;; Symbol
   proxy-dispatch-sec       ;; Flonum
   proxy-worker-count       ;; Exact-Nonnegative-Integer
   proxy-buildings          ;; (Listof Symbol)
   hit-trigger              ;; Immutable-HashTable
   pull-workers-at-hit      ;; Exact-Nonnegative-Integer
   fallback-macro-sec       ;; Flonum
   followup-build-id)       ;; (Option Symbol)
  #:transparent)

(struct bo-playbook
  (id               ;; Symbol
   matchup          ;; Symbol
   race             ;; Symbol
   name             ;; String
   archetype        ;; Symbol
   summary          ;; String
   steps            ;; (Listof bo-step)
   energy-hints     ;; bo-energy-hints
   branches         ;; (Listof bo-branch-rule)
   handoff          ;; bo-handoff-spec
   cheese-meta)     ;; (Option bo-cheese-meta)
  #:transparent)

(struct bo-eval-world
  (race                     ;; Symbol
   enemy-race               ;; Symbol
   frame                    ;; Exact-Nonnegative-Integer
   minerals                 ;; Exact-Nonnegative-Integer
   gas                      ;; Exact-Nonnegative-Integer
   supply-used              ;; Exact-Nonnegative-Integer
   supply-cap               ;; Exact-Nonnegative-Integer
   workers                  ;; Exact-Nonnegative-Integer
   ready-bases              ;; Exact-Nonnegative-Integer
   total-bases              ;; Exact-Nonnegative-Integer
   ready-buildings          ;; HashTable: Symbol -> Exact-Nonnegative-Integer
   total-buildings          ;; HashTable: Symbol -> Exact-Nonnegative-Integer
   live-units               ;; HashTable: Symbol -> Exact-Nonnegative-Integer
   produced-units           ;; HashTable: Symbol -> Exact-Nonnegative-Integer
   researched-upgrades      ;; (Listof Symbol)
   pending-upgrades         ;; (Listof Symbol)
   natural-safe?)           ;; Boolean
  #:transparent)

(struct bo-scout-signals
  (enemy-worker-rush?           ;; Boolean
   enemy-early-pool?            ;; Boolean
   enemy-proxy-or-missing-prod? ;; Boolean
   enemy-cannon-rush?           ;; Boolean
   enemy-1base-allin?           ;; Boolean
   enemy-1base-double-gas?      ;; Boolean
   natural-blocked?)            ;; Boolean
  #:transparent)

(struct bo-front-result
  (active-playbook          ;; bo-playbook
   branched-reason          ;; (Option Symbol)
   handoff-active?          ;; Boolean
   forced-posture           ;; (Option Symbol)
   frontier-steps           ;; (Listof bo-step)
   active-gas-pull-count    ;; Exact-Nonnegative-Integer
   energy-hints             ;; bo-energy-hints
   handoff)                 ;; bo-handoff-spec
  #:transparent)
