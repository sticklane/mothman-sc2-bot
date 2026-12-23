#lang racket/base

;; Run from the repository root:
;; racket crates/mothman/tools/export-books.rkt > crates/mothman/src/books.json
(require json
         racket/match
         racket/runtime-path
         "../../../builds/registry.rkt"
         "../../../builds/schema.rkt"
         "../../../lib/sc2-tech-graph.rkt")

(define-runtime-path repo-root "../../..")

(define (to-json value)
  (cond
    [(symbol? value) (symbol->string value)]
    [(keyword? value) (format "~a" value)]
    [(list? value) (map to-json value)]
    [(or (boolean? value) (string? value)
         (exact-integer? value) (and (real? value) (inexact? value)))
     value]
    [else (error 'export-books "unsupported declarative value: ~e" value)]))

(define (optional value)
  (if value (to-json value) 'null))

(define (trigger->json trigger)
  (match-define (bo-trigger kind threshold milestone guard) trigger)
  (hasheq 'kind (to-json kind)
          'threshold threshold
          'milestone_sym (optional milestone)
          'guard_sexp (optional guard)))

(define (directives->json directives)
  (match-define (bo-directives chrono pull resaturate placement swap parallel) directives)
  (hasheq 'chrono chrono
          'pull_off_gas pull
          'resaturate_gas resaturate
          'placement (to-json placement)
          'swap_addon (optional swap)
          'parallel parallel))

(define (tech->json target)
  (define node (lookup-sc2-tech-node target))
  (unless node
    (error 'export-books "missing tech node for ~a" target))
  (hasheq 'mineral_cost (sc2-tech-node-min-cost node)
          'gas_cost (sc2-tech-node-gas-cost node)
          'supply_cost (sc2-tech-node-supply-cost node)
          'supply_provided (sc2-tech-node-supply-provided node)
          'build_frames (sc2-tech-node-build-frames node)
          'spawn_count (sc2-unit-spawn-count target)
          'unique (sc2-tech-node-unique? node)))

(define (step->json step)
  (match-define (bo-step index kind target count basis trigger prereqs producer directives) step)
  (hasheq 'index index
          'kind (to-json kind)
          'target_sym (to-json target)
          'target_count count
          'count_basis (to-json basis)
          'trigger (trigger->json trigger)
          'prereqs (to-json prereqs)
          'producer_slot (to-json producer)
          'directives (directives->json directives)
          'tech (tech->json target)))

(define (energy->json energy)
  (match-define (bo-energy-hints chrono recall mule scan queen) energy)
  (hasheq 'chrono_targets (to-json chrono)
          'recall_reserve_under_attack recall
          'mule_policy (to-json mule)
          'scan_reserve_sec scan
          'queen_policy (to-json queen)))

(define (branch->json branch)
  (match-define (bo-branch-rule predicate action target posture) branch)
  (hasheq 'predicate_sexp (to-json predicate)
          'action_kind (to-json action)
          'target_build_id (optional target)
          'posture (optional posture)))

(define (handoff->json handoff)
  (match-define (bo-handoff-spec at comp tech upgrades worker-cap release max-bases) handoff)
  (hasheq 'at_sexp (to-json at)
          'base_comp comp
          'tech_chain (to-json tech)
          'upgrade_chain (to-json upgrades)
          'worker_cap (optional worker-cap)
          'worker_cap_release_sec release
          'max_bases (optional max-bases)))

(define (cheese->json cheese)
  (match-define
    (bo-cheese-meta worker-cap max-bases proxy-kind dispatch proxy-workers proxy-buildings
                    hit pull fallback followup)
    cheese)
  (hasheq 'worker_cap worker-cap
          'max_bases max-bases
          'proxy_kind (to-json proxy-kind)
          'proxy_dispatch_sec dispatch
          'proxy_worker_count proxy-workers
          'proxy_buildings (to-json proxy-buildings)
          'hit_trigger (for/hasheq ([(key value) (in-hash hit)])
                         (values key (optional value)))
          'pull_workers_at_hit pull
          'fallback_macro_sec fallback
          'followup_build_id (optional followup)))

(define (book->json book directory)
  (match-define (bo-playbook id matchup race name archetype summary steps energy branches handoff cheese)
    book)
  (define source (format "builds/~a/~a.rkt" directory (string-downcase (symbol->string id))))
  (unless (eq? (dynamic-require (build-path repo-root source) id) book)
    (error 'export-books "~a does not provide the registered book ~a" source id))
  (hasheq 'id (to-json id)
          'matchup (to-json matchup)
          'race (to-json race)
          'name name
          'archetype (to-json archetype)
          'summary summary
          'steps (map step->json steps)
          'energy_hints (energy->json energy)
          'branches (map branch->json branches)
          'handoff (handoff->json handoff)
          'cheese_meta (if cheese (cheese->json cheese) 'null)
          'source source))

(module+ main
  (define books (for/list ([book (in-list CHEESE-PLAYBOOKS)])
                  (book->json book "cheese")))
  (define followups
    (append (for/list ([book (in-list MACRO-PLAYBOOKS)])
              (book->json book (string-downcase (symbol->string (bo-playbook-race book)))))
            (for/list ([book (in-list REACTIVE-PLAYBOOKS)])
              (book->json book "reactive"))))
  ;; One step per line keeps edits to a build legible in a source diff.
  (define (write-array items emit indent)
    (display "[")
    (for ([item (in-list items)] [i (in-naturals)])
      (unless (zero? i) (display ","))
      (newline)
      (display indent)
      (emit item))
    (display "]"))
  (define (write-book book)
    (display "{")
    (for ([key (in-list (sort (hash-keys book) symbol<?))] [i (in-naturals)])
      (unless (zero? i) (display ",\n    "))
      (write-json (symbol->string key))
      (display ": ")
      (define value (hash-ref book key))
      (if (memq key '(steps branches))
          (write-array value write-json "      ")
          (write-json value)))
    (display "}"))
  (display "{\n  \"version\": 1,\n  \"books\": ")
  (write-array books write-book "    ")
  (display ",\n  \"followups\": ")
  (write-array followups write-book "    ")
  (display "\n}\n"))
