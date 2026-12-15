#lang racket/base

;; =============================================================================
;; Layer 1 Pure Stateless Build-Order Frontier & Branch Evaluator
;; (`builds/evaluator.rkt`)
;;
;; Consumed by `lib/macro/bo-executor.rkt` on every macro step. Evaluates
;; reactive `#:branches` (projecting world state onto switched playbooks with
;; zero duplicate structures), `#:handoff` completion, gas-pull directives, and
;; the active sequential + disjoint-slot step frontier.
;; =============================================================================

(require racket/flonum
         racket/list
         racket/match
         racket/math
         racket/set
         racket/string
         "../lib/sc2-tech-graph.rkt"
         "schema.rkt")

(provide bo-step-satisfied?
         bo-step-trigger-ready?
         bo-step-prereqs-ready?
         evaluate-bo-step-front
         opening-viability
         register-bo-playbook-lookup!
         playbook-ground-only-cheese?
         enemy-air-or-cloak-tech-confirmed?
         register-bo-scout-air-or-cloak-tech!
         bo-scout-enemy-air-or-cloak-tech?)

;; Populated statically by `builds/registry.rkt` on module load (static require only).
(define *playbook-lookup-proc* (box (lambda (_id) #f)))

(define (register-bo-playbook-lookup! proc)
  (set-box! *playbook-lookup-proc* proc))

;; -----------------------------------------------------------------------------
;; 1. Equivalence-Aware World Count Accessors
;; -----------------------------------------------------------------------------

(define (ht-nat ht k)
  (if (hash? ht)
      (let ([v (hash-ref ht k 0)])
        (if (and (real? v) (> v 0)) (inexact->exact (floor v)) 0))
      0))

(define (equiv-bldg-count ht sym)
  (case sym
    [(hatchery)
     (+ (ht-nat ht 'hatchery) (ht-nat ht 'lair) (ht-nat ht 'hive))]
    [(lair)
     (max (ht-nat ht 'lair) (ht-nat ht 'hive))]
    [(spire)
     (+ (ht-nat ht 'spire) (ht-nat ht 'greater-spire))]
    [(command-center)
     (+ (ht-nat ht 'command-center)
        (ht-nat ht 'command-center-flying)
        (ht-nat ht 'orbital-command)
        (ht-nat ht 'orbital-command-flying)
        (ht-nat ht 'planetary-fortress))]
    [(orbital-command)
     (+ (ht-nat ht 'orbital-command) (ht-nat ht 'orbital-command-flying))]
    [(barracks)
     (+ (ht-nat ht 'barracks) (ht-nat ht 'barracks-flying))]
    [(factory)
     (+ (ht-nat ht 'factory) (ht-nat ht 'factory-flying))]
    [(starport)
     (+ (ht-nat ht 'starport) (ht-nat ht 'starport-flying))]
    [(gateway)
     (+ (ht-nat ht 'gateway) (ht-nat ht 'warp-gate))]
    [(barracks-reactor factory-reactor starport-reactor)
     (+ (ht-nat ht sym) (ht-nat ht 'reactor))]
    [(barracks-techlab factory-techlab starport-techlab)
     (+ (ht-nat ht sym) (ht-nat ht 'tech-lab) (ht-nat ht 'techlab))]
    [(nydus-worm)
     (+ (ht-nat ht 'nydus-worm) (ht-nat ht 'nydus-canal))]
    [else
     (ht-nat ht sym)]))

(define (equiv-unit-count ht sym)
  (case sym
    [(siege-tank)
     (+ (ht-nat ht 'siege-tank) (ht-nat ht 'siege-tank-sieged))]
    [(viking-fighter)
     (+ (ht-nat ht 'viking-fighter) (ht-nat ht 'viking-assault) (ht-nat ht 'viking))]
    [(liberator)
     (+ (ht-nat ht 'liberator) (ht-nat ht 'liberator-ag))]
    [(widow-mine)
     (+ (ht-nat ht 'widow-mine) (ht-nat ht 'widow-mine-burrowed))]
    [(thor)
     (+ (ht-nat ht 'thor) (ht-nat ht 'thor-ap))]
    [(hellion)
     (+ (ht-nat ht 'hellion) (ht-nat ht 'hellbat) (ht-nat ht 'hellion-tank))]
    [(lurker)
     (+ (ht-nat ht 'lurker) (ht-nat ht 'lurker-mp)
        (ht-nat ht 'lurker-burrowed) (ht-nat ht 'lurker-mp-burrowed))]
    [(overseer)
     (+ (ht-nat ht 'overseer) (ht-nat ht 'overseer-siege-mode) (ht-nat ht 'overlord-cocoon))]
    [(overlord-transport)
     (+ (ht-nat ht 'overlord-transport) (ht-nat ht 'transport-overlord-cocoon))]
    [(overlord)
     (+ (ht-nat ht 'overlord)
        (ht-nat ht 'overseer) (ht-nat ht 'overseer-siege-mode)
        (ht-nat ht 'overlord-transport))]
    [(warp-prism)
     (+ (ht-nat ht 'warp-prism) (ht-nat ht 'warp-prism-phasing))]
    [(observer)
     (+ (ht-nat ht 'observer) (ht-nat ht 'observer-siege-mode))]
    [else
     (ht-nat ht sym)]))

(define UNIT-MORPH-SYMS
  '(baneling ravager lurker archon brood-lord overseer overlord-transport))

;; -----------------------------------------------------------------------------
;; 2. Declarative Guard, Handoff, & Branch Expression Evaluators
;; -----------------------------------------------------------------------------

(define (parse-time-sec v)
  (cond
    [(real? v) (exact->inexact v)]
    [(symbol? v)
     (define m (regexp-match #rx"^([0-9]+):([0-5][0-9])$" (symbol->string v)))
     (if m
         (+ (* 60.0 (string->number (cadr m)))
            (exact->inexact (string->number (caddr m))))
         0.0)]
    [else 0.0]))

(define (world-num-var world var)
  (case var
    [(workers)     (bo-eval-world-workers world)]
    [(minerals)    (bo-eval-world-minerals world)]
    [(gas)         (bo-eval-world-gas world)]
    [(supply-used) (bo-eval-world-supply-used world)]
    [(supply-cap)  (bo-eval-world-supply-cap world)]
    [(ready-bases) (bo-eval-world-ready-bases world)]
    [(total-bases) (bo-eval-world-total-bases world)]
    [(elapsed-sec) (/ (exact->inexact (bo-eval-world-frame world)) 22.4)] ; physics: 22.4 fps Faster
    [else 0]))

(define (sym-ready-in-world? sym world)
  (or (> (equiv-bldg-count (bo-eval-world-ready-buildings world) sym) 0)
      (> (equiv-unit-count (bo-eval-world-live-units world) sym) 0)
      (not (not (memq sym (bo-eval-world-researched-upgrades world))))))

(define (sym-started-in-world? sym world)
  (or (> (equiv-bldg-count (bo-eval-world-total-buildings world) sym) 0)
      (> (equiv-unit-count (bo-eval-world-produced-units world) sym) 0)
      (> (equiv-unit-count (bo-eval-world-live-units world) sym) 0)
      (not (not (memq sym (bo-eval-world-researched-upgrades world))))
      (not (not (memq sym (bo-eval-world-pending-upgrades world))))))

(define (eval-world-guard expr world [all-steps-started? #f] [all-steps-done? #f])
  (define elapsed-sec (/ (exact->inexact (bo-eval-world-frame world)) 22.4))
  (match expr
    [#f #t]
    [#t #t]
    ['(natural-safe?) (bo-eval-world-natural-safe? world)]
    ['(all-steps-started?) all-steps-started?]
    ['(all-steps-done?) all-steps-done?]
    [(list (or 'done? 'ready?) (? symbol? s))
     (sym-ready-in-world? s world)]
    [(list 'started? (? symbol? s))
     (sym-started-in-world? s world)]
    [(list 'time>= t)
     (>= elapsed-sec (parse-time-sec t))]
    [(list op (? symbol? var) (? real? rhs))
     (define lhs (world-num-var world var))
     (case op
       [(>=) (>= lhs rhs)]
       [(<=) (<= lhs rhs)]
       [(>)  (> lhs rhs)]
       [(<)  (< lhs rhs)]
       [(=)  (= lhs rhs)]
       [else #f])]
    [(cons 'and args)
     (for/and ([a (in-list args)])
       (eval-world-guard a world all-steps-started? all-steps-done?))]
    [(cons 'or args)
     (for/or ([a (in-list args)])
       (eval-world-guard a world all-steps-started? all-steps-done?))]
    [(list 'not sub)
     (not (eval-world-guard sub world all-steps-started? all-steps-done?))]
    [_ #f]))

(define SC2-ANTI-AIR-COMBAT-SYMS
  (hasheq 'marine #t 'ghost #t 'cyclone #t 'widow-mine #t 'thor #t 'thor-ap #t
          'viking-fighter #t 'viking #t 'liberator #t 'battlecruiser #t
          'stalker #t 'sentry #t 'archon #t 'phoenix #t 'void-ray #t
          'tempest #t 'carrier #t 'mothership #t
          'queen #t 'hydralisk #t 'mutalisk #t 'corruptor #t 'infestor #t 'viper #t))

(define (playbook-ground-only-cheese? pb)
  (and (bo-playbook? pb)
       (bo-cheese-meta? (bo-playbook-cheese-meta pb))
       (let* ([ho (bo-playbook-handoff pb)]
              [comp (and (bo-handoff-spec? ho) (bo-handoff-spec-base-comp ho))])
         (and (hash? comp)
              (<= (for/fold ([aa-w 0.0]) ([(u w) (in-hash comp)])
                    (if (and (hash-ref SC2-ANTI-AIR-COMBAT-SYMS u #f) (real? w) (> w 0))
                        (+ aa-w (exact->inexact w))
                        aa-w))
                  0.0)))))

(define (enemy-air-or-cloak-tech-confirmed?
         #:known-buildings [kb (hasheq)]
         #:known-units [ku (hasheq)]
         #:known-upgrades [upgs '()])
  (define upg-list (if (list? upgs) upgs '()))
  (not (not (or (>= (equiv-bldg-count kb 'starport-techlab) 1)
                (>= (ht-nat ku 'banshee) 1)
                (>= (ht-nat ku 'battlecruiser) 1)
                (>= (ht-nat kb 'fusion-core) 1)
                (memq 'cloaking-field upg-list)
                (memq 'personal-cloaking upg-list)
                (memq 'hyperflight-rotors upg-list)
                (>= (equiv-bldg-count kb 'spire) 1)
                (>= (ht-nat ku 'mutalisk) 1)
                (>= (ht-nat ku 'brood-lord) 1)
                (>= (ht-nat kb 'dark-shrine) 1)
                (>= (ht-nat ku 'dark-templar) 1)
                (>= (ht-nat kb 'stargate) 2)
                (>= (ht-nat kb 'fleet-beacon) 1)
                (>= (ht-nat ku 'void-ray) 1)
                (>= (+ (ht-nat ku 'oracle)
                       (ht-nat ku 'void-ray)
                       (ht-nat ku 'carrier)
                       (ht-nat ku 'tempest))
                    2)))))

(define BO-SCOUT-AIR-CLOAK-TECH-HT (make-weak-hasheq))

(define (register-bo-scout-air-or-cloak-tech! scouts flag?)
  (when (bo-scout-signals? scouts)
    (if flag?
        (hash-set! BO-SCOUT-AIR-CLOAK-TECH-HT scouts #t)
        (hash-remove! BO-SCOUT-AIR-CLOAK-TECH-HT scouts)))
  scouts)

(define (bo-scout-enemy-air-or-cloak-tech? scouts)
  (and (bo-scout-signals? scouts)
       (hash-ref BO-SCOUT-AIR-CLOAK-TECH-HT scouts #f)))

(define (eval-branch-pred expr world scouts)
  (define elapsed-sec (/ (exact->inexact (bo-eval-world-frame world)) 22.4))
  (if (not (bo-scout-signals? scouts))
      #f
      (match expr
        ['(enemy-worker-rush?) (bo-scout-signals-enemy-worker-rush? scouts)]
        ['(enemy-early-pool?)  (bo-scout-signals-enemy-early-pool? scouts)]
        ['(enemy-early-pool-or-proxy?)
         (or (bo-scout-signals-enemy-early-pool? scouts)
             (bo-scout-signals-enemy-proxy-or-missing-prod? scouts))]
        ['(enemy-proxy-or-missing-prod?)
         (bo-scout-signals-enemy-proxy-or-missing-prod? scouts)]
        ['(enemy-cannon-rush?) (bo-scout-signals-enemy-cannon-rush? scouts)]
        ['(enemy-rush-detected?)
         (or (bo-scout-signals-enemy-early-pool? scouts)
             (bo-scout-signals-enemy-proxy-or-missing-prod? scouts)
             (bo-scout-signals-enemy-cannon-rush? scouts)
             (bo-scout-signals-enemy-1base-allin? scouts)
             (and (not (bo-eval-world-natural-safe? world))
                  (not (bo-scout-signals-natural-blocked? scouts))))]
        ['(enemy-1base-allin?) (bo-scout-signals-enemy-1base-allin? scouts)]
        [(list 'enemy-1base-allin? '#:by t)
         (and (bo-scout-signals-enemy-1base-allin? scouts)
              (<= elapsed-sec (parse-time-sec t)))]
        [(list 'enemy-1base-allin-at? t)
         (and (bo-scout-signals-enemy-1base-allin? scouts)
              (>= elapsed-sec (parse-time-sec t)))]
        ['(enemy-1base-double-gas?) (bo-scout-signals-enemy-1base-double-gas? scouts)]
        ['(enemy-air-or-cloak-tech?) (bo-scout-enemy-air-or-cloak-tech? scouts)]
        ['(natural-blocked?) (bo-scout-signals-natural-blocked? scouts)]
        [(cons 'and args)
         (for/and ([a (in-list args)]) (eval-branch-pred a world scouts))]
        [(cons 'or args)
         (for/or ([a (in-list args)]) (eval-branch-pred a world scouts))]
        [(list 'not sub)
         (not (eval-branch-pred sub world scouts))]
        [_ (eval-world-guard expr world #f #f)])))

(define (branch-pred->reason-sym expr)
  (match expr
    [(cons (? symbol? head) _) head]
    [(? symbol? s) s]
    [_ 'reactive-branch]))

;; -----------------------------------------------------------------------------
;; 3. Step Satisfaction, Trigger Readiness, & Prerequisite Readiness
;; -----------------------------------------------------------------------------

(define (bo-step-satisfied? step world [playbook-has-swap-reactor? #f] [playbook-has-swap-techlab? #f])
  (define sym (bo-step-target-sym step))
  (define tgt (bo-step-target-count step))
  (define kind (bo-step-kind step))
  (define basis (bo-step-count-basis step))
  (define tr (bo-step-trigger step))
  (define total-bldgs (bo-eval-world-total-buildings world))
  (define live-units  (bo-eval-world-live-units world))
  (define prod-units  (bo-eval-world-produced-units world))

  (case kind
    [(expand)
     (>= (bo-eval-world-total-bases world) tgt)]
    [(build)
     (define have
       (if (eq? sym 'nydus-worm)
           (max (equiv-bldg-count total-bldgs sym)
                (equiv-unit-count prod-units sym)
                (equiv-unit-count live-units sym))
           (equiv-bldg-count total-bldgs sym)))
     (>= have tgt)]
    [(addon)
     (define direct (equiv-bldg-count total-bldgs sym))
     (define swapped-total
       (cond
         [(and playbook-has-swap-reactor?
               (memq sym '(barracks-reactor factory-reactor starport-reactor)))
          (+ (ht-nat total-bldgs 'barracks-reactor)
             (ht-nat total-bldgs 'factory-reactor)
             (ht-nat total-bldgs 'starport-reactor)
             (ht-nat total-bldgs 'reactor))]
         [(and playbook-has-swap-techlab?
               (memq sym '(barracks-techlab factory-techlab starport-techlab)))
          (+ (ht-nat total-bldgs 'barracks-techlab)
             (ht-nat total-bldgs 'factory-techlab)
             (ht-nat total-bldgs 'starport-techlab)
             (ht-nat total-bldgs 'tech-lab)
             (ht-nat total-bldgs 'techlab))]
         [else direct]))
     (>= (max direct swapped-total) tgt)]
     [(morph)
      (if (memq sym UNIT-MORPH-SYMS)
          (let ([cnt (if (eq? basis 'produced-or-retire)
                         (max (equiv-unit-count prod-units sym)
                              (equiv-unit-count live-units sym))
                         (equiv-unit-count live-units sym))])
            (or (>= cnt tgt)
                (and (eq? basis 'produced-or-retire)
                     (or (and (eq? (bo-trigger-kind tr) 'supply)
                              (>= (bo-eval-world-supply-used world) (+ (bo-trigger-threshold tr) 18)))
                         (>= (/ (exact->inexact (bo-eval-world-frame world)) 22.4) 300.0))))) ; pro-data: >= 5:00 opening unit retire horizon
          (>= (equiv-bldg-count total-bldgs sym) tgt))]
     [(research)
      (or (not (not (memq sym (bo-eval-world-researched-upgrades world))))
          (not (not (memq sym (bo-eval-world-pending-upgrades world)))))]
     [(train)
      (cond
        [(eq? sym 'overlord)
         (or (>= (equiv-unit-count live-units 'overlord) tgt)
             (>= (equiv-unit-count prod-units 'overlord) tgt)
             (and (eq? (bo-trigger-kind tr) 'supply)
                  (>= (bo-eval-world-supply-cap world) (+ (bo-trigger-threshold tr) 10))))]
        [(eq? basis 'produced-or-retire)
         (or (>= (max (equiv-unit-count prod-units sym)
                      (equiv-unit-count live-units sym))
                 tgt)
             (and (eq? (bo-trigger-kind tr) 'supply)
                  (>= (bo-eval-world-supply-used world) (+ (bo-trigger-threshold tr) 18)))
             (>= (/ (exact->inexact (bo-eval-world-frame world)) 22.4) 300.0))] ; pro-data: >= 5:00 opening unit retire horizon
        [else
         (>= (equiv-unit-count live-units sym) tgt)])]
    [else #t]))

(define (bo-step-trigger-ready? step world)
  (define tr (bo-step-trigger step))
  (define primary-ok?
    (case (bo-trigger-kind tr)
      [(supply)
       (>= (bo-eval-world-supply-used world) (bo-trigger-threshold tr))]
      [(milestone-ready)
       (define m (bo-trigger-milestone-sym tr))
       (or (not m) (sym-ready-in-world? m world))]
      [(milestone-started)
       (define m (bo-trigger-milestone-sym tr))
       (or (not m) (sym-started-in-world? m world))]
      [(gas-at-least)
       (>= (bo-eval-world-gas world) (bo-trigger-threshold tr))]
      [(min-at-least)
       (>= (bo-eval-world-minerals world) (bo-trigger-threshold tr))]
      [(time-at-least)
       (>= (/ (exact->inexact (bo-eval-world-frame world)) 22.4)
           (bo-trigger-threshold tr))]
      [else #t]))
  (and primary-ok?
       (eval-world-guard (bo-trigger-guard-sexp tr) world #f #f)))

(define (bo-step-prereqs-ready? step world)
  (define rdy (bo-eval-world-ready-buildings world))
  (define live (bo-eval-world-live-units world))
  (define upgs (bo-eval-world-researched-upgrades world))
  (define sym (bo-step-target-sym step))
  (define dirs (bo-step-directives step))
  (define swap-kind (bo-step-directives-swap-addon dirs))

  (define base-prereqs-ok?
    (for/and ([p (in-list (bo-step-prereqs step))])
      (or (> (equiv-bldg-count rdy p) 0)
          (not (not (memq p upgs)))
          (and (eq? swap-kind 'techlab)
               (memq p '(barracks-techlab factory-techlab starport-techlab))
               (> (+ (ht-nat rdy 'barracks-techlab)
                     (ht-nat rdy 'factory-techlab)
                     (ht-nat rdy 'starport-techlab)
                     (ht-nat rdy 'tech-lab)
                     (ht-nat rdy 'techlab))
                  0)))))

  (define morph-parent-ok?
    (if (eq? (bo-step-kind step) 'morph)
        (case sym
          [(orbital-command planetary-fortress)
           (> (+ (ht-nat rdy 'command-center) (ht-nat rdy 'command-center-flying)) 0)]
          [(lair)
           (> (ht-nat rdy 'hatchery) 0)]
          [(hive)
           (> (ht-nat rdy 'lair) 0)]
          [(greater-spire)
           (> (ht-nat rdy 'spire) 0)]
          [(archon)
           (>= (+ (ht-nat live 'high-templar) (ht-nat live 'dark-templar)) 2)]
          [else
           (> (equiv-unit-count live (bo-step-producer-slot step)) 0)])
        #t))

  (and base-prereqs-ok? morph-parent-ok?))

;; -----------------------------------------------------------------------------
;; 4. Full Playbook Frontier & Reactive Branch Evaluation
;; -----------------------------------------------------------------------------

(define MAX-FRONTIER-STEPS 3)

(define (compute-active-gas-pull steps world swap-rx? swap-tl? release-sec)
  (define elapsed-sec (/ (exact->inexact (bo-eval-world-frame world)) 22.4))
  (if (>= elapsed-sec release-sec)
      0
      (let loop ([rem steps] [pull 0])
        (cond
          [(null? rem) pull]
          [else
           (define s (car rem))
           (define dirs (bo-step-directives s))
           (define sat? (bo-step-satisfied? s world swap-rx? swap-tl?))
           (define rdy? (bo-step-trigger-ready? s world))
           (cond
             [(and (bo-step-directives-resaturate-gas? dirs) (or sat? rdy?))
              (loop (cdr rem) 0)]
             [(and (> (bo-step-directives-pull-off-gas dirs) 0) sat?)
              (loop (cdr rem) (bo-step-directives-pull-off-gas dirs))]
             [else
              (loop (cdr rem) pull)])]))))

(define (collect-frontier pending world)
  (cond
    [(null? pending) '()]
    [else
     (define s0 (car pending))
     (define used-slots (mutable-seteq (bo-step-producer-slot s0)))
     (let loop ([rem (cdr pending)]
                [prev s0]
                [acc (list s0)])
       (cond
         [(or (null? rem) (>= (length acc) MAX-FRONTIER-STEPS))
          (reverse acc)]
         [else
          (define cur (car rem))
          (define prev-par? (bo-step-directives-parallel? (bo-step-directives prev)))
          (define slot (bo-step-producer-slot cur))
          (define disjoint-ready?
            (and (not (set-member? used-slots slot))
                 (bo-step-trigger-ready? cur world)
                 (bo-step-prereqs-ready? cur world)))
          (if (or prev-par? disjoint-ready?)
              (begin
                (set-add! used-slots slot)
                (loop (cdr rem) cur (cons cur acc)))
              (reverse acc))]))]))

(define (evaluate-bo-step-front current-playbook world scouts)
  ;; 1. Check bounded cheese lifecycle (`fallback-macro-sec` -> `followup-build-id`) & reactive branches
  (define elapsed-sec (/ (exact->inexact (bo-eval-world-frame world)) 22.4)) ; physics: 22.4 fps Faster
  (define cmeta0 (bo-playbook-cheese-meta current-playbook))
  (define-values (eff-pb branch-reason forced-posture aborted?)
    (let ([fb-sec (and cmeta0 (bo-cheese-meta-fallback-macro-sec cmeta0))]
          [fu-id  (and cmeta0 (bo-cheese-meta-followup-build-id cmeta0))])
      (cond
        [(and cmeta0
              (real? fb-sec) (> fb-sec 0.0)
              fu-id
              (>= elapsed-sec fb-sec))
         (define lookup-fn (unbox *playbook-lookup-proc*))
         (define next-pb (lookup-fn fu-id))
         (if (and (bo-playbook? next-pb)
                  (not (eq? (bo-playbook-id next-pb) (bo-playbook-id current-playbook))))
             (values next-pb 'cheese-fallback-followup #f #f)
             (values current-playbook #f #f #f))]
        [(and cmeta0
              fu-id
              (playbook-ground-only-cheese? current-playbook)
              (bo-scout-enemy-air-or-cloak-tech? scouts))
         (define lookup-fn (unbox *playbook-lookup-proc*))
         (define next-pb (lookup-fn fu-id))
         (if (and (bo-playbook? next-pb)
                  (not (eq? (bo-playbook-id next-pb) (bo-playbook-id current-playbook))))
             (values next-pb 'enemy-air-or-cloak-tech? #f #f)
             (values current-playbook #f #f #f))]
        [else
         (let check-branches ([rem (bo-playbook-branches current-playbook)])
           (cond
             [(null? rem) (values current-playbook #f #f #f)]
             [else
              (define br (car rem))
              (if (eval-branch-pred (bo-branch-rule-predicate-sexp br) world scouts)
                  (let ([rsym (branch-pred->reason-sym (bo-branch-rule-predicate-sexp br))])
                    (case (bo-branch-rule-action-kind br)
                      [(abort-to-handoff)
                       (values current-playbook rsym (bo-branch-rule-posture br) #t)]
                      [(switch-playbook)
                       (define lookup-fn (unbox *playbook-lookup-proc*))
                       (define next-pb (lookup-fn (bo-branch-rule-target-build-id br)))
                       (if (and (bo-playbook? next-pb)
                                (not (eq? (bo-playbook-id next-pb) (bo-playbook-id current-playbook))))
                           (values next-pb rsym (bo-branch-rule-posture br) #f)
                           (values current-playbook #f #f #f))]
                      [else
                       (check-branches (cdr rem))]))
                  (check-branches (cdr rem)))]))])))

  (define steps (bo-playbook-steps eff-pb))
  (define handoff (bo-playbook-handoff eff-pb))
  (define energy (bo-playbook-energy-hints eff-pb))
  ;; A capped timing can start its mineral-heavy wave after the normal gas
  ;; pull window. Its explicit worker release or an earlier handoff ends it.
  (define cap-release (bo-handoff-spec-worker-cap-release-sec handoff))
  (define pull-release
    (if (and (bo-cheese-meta? (bo-playbook-cheese-meta eff-pb))
             (real? cap-release) (positive? cap-release))
        cap-release
        210.0)) ; pro-data: standard opening gas pull ends at 3:30

  (define swap-rx?
    (for/or ([s (in-list steps)])
      (eq? (bo-step-directives-swap-addon (bo-step-directives s)) 'reactor)))
  (define swap-tl?
    (for/or ([s (in-list steps)])
      (eq? (bo-step-directives-swap-addon (bo-step-directives s)) 'techlab)))

  (define pending
    (filter (lambda (s) (not (bo-step-satisfied? s world swap-rx? swap-tl?)))
            steps))
  (define all-started? (null? pending))
  (define all-done?
    (and all-started?
         (for/and ([s (in-list steps)])
           (sym-ready-in-world? (bo-step-target-sym s) world))))

  (define handoff-now?
    (or aborted?
        all-started?
        (eval-world-guard (bo-handoff-spec-at-sexp handoff) world all-started? all-done?)))

  (if handoff-now?
      (bo-front-result eff-pb branch-reason #t forced-posture '() 0 energy handoff)
      (bo-front-result eff-pb
                       branch-reason
                       #f
                       forced-posture
                       (collect-frontier pending world)
                       (compute-active-gas-pull steps world swap-rx? swap-tl? pull-release)
                       energy
                       handoff)))

;; -----------------------------------------------------------------------------
;; 6. Continuous Physical Opening & Pressure Viability (`opening-viability`)
;; -----------------------------------------------------------------------------
;; Evaluates opening/cheese viability `P_viable` in `[0.0, 1.0]` by combining
;; structural/economic readiness with bilateral permanent resource attrition:
;;   - Profitable early damage (`net-resources-lost-diff > +250` or
;;     `net-workers-killed-diff >= +4`) sustains and lifts viability so winning
;;     pressure holds or graduates cleanly from an economic lead.
;;   - Fruitless unit bleed (`own-total-resources-lost >= 450` alongside
;;     `net-resources-lost-diff <= -350`) smoothly decays `P_viable` via a
;;     continuous harmonic excess exponent so stalled all-ins pivot early.

(define (ov-finite-fl x fallback)
  (if (and (real? x) (not (nan? x)) (not (infinite? x)))
      (exact->inexact x)
      fallback))

(define (ov-attr-real ht k fallback)
  (if (hash? ht)
      (ov-finite-fl (hash-ref ht k fallback) fallback)
      fallback))

(define (opening-viability
         [base-or-attr 1.0] ; physics: 1.0 default baseline opening viability
         #:base-viability [kw-base #f]
         #:proxy-viability [proxy-v #f]
         #:econ-viability [econ-v #f]
         #:bilateral-attrition [attr-ht #f]
         #:own-total-resources-lost [kw-own-lost #f]
         #:enemy-total-resources-lost [kw-enemy-lost #f]
         #:net-resources-lost-diff [kw-net-res-diff #f]
         #:net-workers-killed-diff [kw-net-wk-diff #f]
         #:rolling-60s-trade-ratio [kw-r60-ratio #f])
  (define eff-attr
    (cond
      [(hash? attr-ht) attr-ht]
      [(hash? base-or-attr) base-or-attr]
      [else #f]))
  (define eff-proxy
    (if (real? proxy-v) (flmin 1.0 (flmax 0.0 (ov-finite-fl proxy-v 1.0))) #f))
  (define eff-econ
    (if (real? econ-v) (flmin 1.0 (flmax 0.0 (ov-finite-fl econ-v 1.0))) #f))
  (define raw-base
    (cond
      [(and eff-proxy eff-econ) (fl* eff-proxy eff-econ)]
      [(real? kw-base) (ov-finite-fl kw-base 1.0)]
      [(real? base-or-attr) (ov-finite-fl base-or-attr 1.0)]
      [else 1.0])) ; physics: 1.0 default baseline viability
  (define base-v (flmin 1.0 (flmax 0.0 raw-base))) ; physics: [0.0, 1.0] probability bounds
  ;; Hard structural collapse (wiped proxy or cannon rush inside our main) stays collapsed
  (define hard-structural-collapse?
    (or (and eff-proxy (fl< eff-proxy 0.18)) ; governor-param: <0.18 destroyed/deadlocked proxy structure
        (and eff-econ (fl<= eff-econ 0.10)) ; governor-param: <=0.10 home-cheese emergency abort
        (fl<= base-v 0.10))) ; governor-param: <=0.10 collapsed baseline ceiling
  (define own-lost
    (flmax 0.0
           (if (real? kw-own-lost)
               (ov-finite-fl kw-own-lost 0.0)
               (ov-attr-real eff-attr 'own-total-resources-lost 0.0))))
  (define has-enemy-lost?
    (or (real? kw-enemy-lost)
        (and (hash? eff-attr) (real? (hash-ref eff-attr 'enemy-total-resources-lost #f)))))
  (define enemy-lost
    (flmax 0.0
           (if (real? kw-enemy-lost)
               (ov-finite-fl kw-enemy-lost 0.0)
               (ov-attr-real eff-attr 'enemy-total-resources-lost 0.0))))
  (define net-res-diff
    (cond
      [(real? kw-net-res-diff) (ov-finite-fl kw-net-res-diff 0.0)]
      [(and (hash? eff-attr) (real? (hash-ref eff-attr 'net-resources-lost-diff #f)))
       (ov-attr-real eff-attr 'net-resources-lost-diff 0.0)]
      [has-enemy-lost? (fl- enemy-lost own-lost)]
      [else (fl- 0.0 own-lost)]))
  (define net-wk-diff
    (if (real? kw-net-wk-diff)
        (ov-finite-fl kw-net-wk-diff 0.0)
        (ov-attr-real eff-attr 'net-workers-killed-diff 0.0)))
  (define r60-ratio
    (if (real? kw-r60-ratio)
        (ov-finite-fl kw-r60-ratio 1.0)
        (ov-attr-real eff-attr 'rolling-60s-trade-ratio 1.0)))
  (cond
    [hard-structural-collapse?
     base-v]
    [else
     ;; 1. Positive economic/structure damage sustains or lifts opening viability
     (define lead-boost
       (if (or (fl> net-res-diff 250.0) ; pro-data: > +250 net resource damage confirms profitable opening pressure
               (fl>= net-wk-diff 4.0)) ; pro-data: >= +4 net worker kills confirms economic edge
           (let* ([res-ex (flmax 0.0 (fl- net-res-diff 250.0))] ; pro-data: surplus net damage above +250
                  [wk-ex  (flmax 0.0 (fl* 50.0 (fl- net-wk-diff 3.0)))] ; physics: 50M per net worker kill above +3
                  [sig    (exact->inexact (tanh (fl/ (fl+ 150.0 (fl+ res-ex wk-ex)) 450.0)))]) ; governor-param: smooth saturation scale
             (fl* 0.34 sig)) ; governor-param: up to +0.34 viability sustainment boost
           0.0))
     (define v-after-lead
       (if (fl> lead-boost 0.0)
           (flmin 1.0 (flmax (fl+ base-v lead-boost) (flmin 0.78 (fl+ 0.42 lead-boost)))) ; governor-param: post-damage economic sustain floor
           base-v))
     ;; 2. Continuous harmonic excess decay when bleeding units for zero/minimal kills
     ;;    (`own-total-resources-lost >= 450` and `net-resources-lost-diff <= -350`)
     (define u-own (fl/ (flmax 0.0 (fl- own-lost 325.0)) 125.0)) ; pro-data: 325->450 own-loss onset scale
     (define v-def (fl/ (flmax 0.0 (fl- -225.0 net-res-diff)) 125.0)) ; pro-data: -225->-350 net-deficit onset scale
     (define h-bleed
       (if (and (fl> u-own 0.0) (fl> v-def 0.0))
           (fl/ (fl* 2.0 (fl* u-own v-def)) (fl+ u-own v-def)) ; physics: harmonic mean vanishes if trade is balanced
           0.0))
     (define r60-extra
       (if (and (fl>= own-lost 450.0)
                (fl<= net-res-diff -350.0)
                (fl< r60-ratio 0.55)) ; pro-data: <0.55x acute 60s trade bleed
           (fl* 0.30 (fl- 0.55 (flmax 0.0 r60-ratio))) ; governor-param: acute recent-bleed slope
           0.0))
     (define bleed-mult
       (if (fl> h-bleed 0.0)
           (flexp (fl* -0.82 (fl+ h-bleed r60-extra))) ; governor-param: smooth exponential bleed decay
           1.0)) ; physics: 1.0 unpenalized trade multiplier
     (flmin 1.0 (flmax 0.0 (fl* v-after-lead bleed-mult)))]))

