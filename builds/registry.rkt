#lang racket/base

;; =============================================================================
;; Layer 1 Static Build-Order Playbook Registry (`builds/registry.rkt`)
;;
;; Statically requires all 33 declarative playbooks (9 macro + 6 reactive +
;; 18 cheese) so `compiler/embed` bundles 100% of playbooks into `.rackprog`
;; with static `require` only and zero runtime filesystem dependencies.
;; Validates whole-registry branch/followup DAG acyclicity on module load and
;; registers `lookup-playbook-by-id` with `builds/evaluator.rkt`.
;; =============================================================================

(require racket/list
         racket/math
         racket/set
         racket/string
         "../lib/sc2-types.rkt"
         "schema.rkt"
         "validator.rkt"
         "evaluator.rkt"
         ;; 9 Standard Pro Macro Playbooks (3 Zerg + 3 Terran + 3 Protoss)
         "zerg/zvz-16-hatch-bane-roach.rkt"
         "zerg/zvt-16-hatch-macro.rkt"
         "zerg/zvp-16-hatch-roach-hydra.rkt"
         "terran/tvz-reaper-fe-111-bio-tank.rkt"
         "terran/tvt-double-gas-111-raven-tank.rkt"
         "terran/tvp-reaper-fe-3rax-stim.rkt"
         "protoss/pvz-19-nexus-stargate-oracle-archon.rkt"
         "protoss/pvt-19-nexus-blink-colossus.rkt"
         "protoss/pvp-2gate-expand-blink-immortal.rkt"
         ;; 6 Reactive Anti-All-In / Anti-Rush Playbooks
         "reactive/pvz-anti-early-pool.rkt"
         "reactive/pvt-anti-1base-proxy.rkt"
         "reactive/pvp-anti-1base-allin.rkt"
         "reactive/tvz-anti-early-pool.rkt"
         "reactive/tvx-anti-proxy-bunker-tank.rkt"
         "reactive/zvx-anti-early-rush.rkt"
         ;; 18 Pro < 6:00 Cheese Playbooks (2 per matchup: primary + secondary)
         "cheese/zvz-13-12-ling-bane.rkt"
         "cheese/zvz-12pool-proxy-spine.rkt"
         "cheese/zvp-19d-speedling-roach-ravager.rkt"
         "cheese/zvp-12pool-ling-flood.rkt"
         "cheese/zvt-26d-roach-ravager-bust.rkt"
         "cheese/zvt-42d-queen-ling-nydus.rkt"
         "cheese/tvp-proxy-2rax-marauder.rkt"
         "cheese/tvp-1base-2gas-cyclone.rkt"
         "cheese/tvt-proxy-2rax-reaper.rkt"
         "cheese/tvt-1base-111-tank-bunker.rkt"
         "cheese/tvz-proxy-2rax-bunker.rkt"
         "cheese/tvz-reaper-fe-hellion-banshee.rkt"
         "cheese/pvz-32p-8gate-chargelot-prism.rkt"
         "cheese/pvz-cannon-rush.rkt"
         "cheese/pvt-proxy-4gate-zealot-stalker.rkt"
         "cheese/pvt-proxy-stargate-voidray.rkt"
         "cheese/pvp-proxy-robo-immortal.rkt"
         "cheese/pvp-cannon-rush.rkt")

(provide (struct-out cheese-build-spec)
         ALL-PLAYBOOKS
         MACRO-PLAYBOOKS
         REACTIVE-PLAYBOOKS
         CHEESE-PLAYBOOKS
         PLAYBOOKS-BY-ID
         lookup-default-playbook
         lookup-playbook-by-id
         list-playbooks-for-matchup
         playbook->legacy-build-order-spec
         playbook->legacy-cheese-build-spec
         lookup-cheese-build-spec
         select-cheese-build-spec
         cheese-transport-timing?
         cheese-combat-morph-timing?
         cheese-muster-producer
         cheese-followup-plan)

;; Exact 15-field ABI compatibility struct (`ABI = 19/35/14/15` in generality audit)
(struct cheese-build-spec
  (id                   ;; Symbol
   matchup              ;; MatchupSym
   race                 ;; KnownRace
   bo-spec              ;; build-order-spec
   worker-cap           ;; Positive-Integer
   max-bases            ;; Positive-Integer
   proxy-kind           ;; Symbol
   proxy-dispatch-sec   ;; Real
   proxy-worker-count   ;; Nonnegative-Integer
   proxy-buildings      ;; (Listof Symbol)
   hit-trigger          ;; Immutable-HashTable
   pull-workers-at-hit  ;; Nonnegative-Integer
   fallback-macro-sec   ;; Real
   army-comp            ;; (Listof Symbol)
   key-upgrades)        ;; (Listof Symbol)
  #:transparent)

;; -----------------------------------------------------------------------------
;; 1. Canonical Playbook Tables
;; -----------------------------------------------------------------------------

(define MACRO-PLAYBOOKS
  (list ZvZ-16-HATCH-BANE-ROACH
        ZvT-16-HATCH-MACRO
        ZvP-16-HATCH-ROACH-HYDRA
        TvZ-REAPER-FE-111-BIO-TANK
        TvT-DOUBLE-GAS-111-RAVEN-TANK
        TvP-REAPER-FE-3RAX-STIM
        PvZ-19-NEXUS-STARGATE-ORACLE-ARCHON
        PvT-19-NEXUS-BLINK-COLOSSUS
        PvP-2GATE-EXPAND-BLINK-IMMORTAL))

(define REACTIVE-PLAYBOOKS
  (list PvZ-ANTI-EARLY-POOL
        PvT-ANTI-1BASE-PROXY
        PvP-ANTI-1BASE-ALLIN
        TvZ-ANTI-EARLY-POOL
        TvX-ANTI-PROXY-BUNKER-TANK
        ZvX-ANTI-EARLY-RUSH))

(define CHEESE-PLAYBOOKS
  (list zvz-13-12-ling-bane
        zvz-12pool-proxy-spine
        zvp-19d-speedling-roach-ravager
        zvp-12pool-ling-flood
        zvt-26d-roach-ravager-bust
        zvt-42d-queen-ling-nydus
        tvp-proxy-2rax-marauder
        tvp-1base-2gas-cyclone
        tvt-proxy-2rax-reaper
        tvt-1base-111-tank-bunker
        tvz-proxy-2rax-bunker
        tvz-reaper-fe-hellion-banshee
        pvz-32p-8gate-chargelot-prism
        pvz-cannon-rush
        pvt-proxy-4gate-zealot-stalker
        pvt-proxy-stargate-voidray
        pvp-proxy-robo-immortal
        pvp-cannon-rush))

(define ALL-PLAYBOOKS
  (append MACRO-PLAYBOOKS REACTIVE-PLAYBOOKS CHEESE-PLAYBOOKS))

(define DEFAULT-MACRO-BY-MATCHUP
  (hasheq 'ZvZ ZvZ-16-HATCH-BANE-ROACH
          'ZvT ZvT-16-HATCH-MACRO
          'ZvP ZvP-16-HATCH-ROACH-HYDRA
          'TvZ TvZ-REAPER-FE-111-BIO-TANK
          'TvT TvT-DOUBLE-GAS-111-RAVEN-TANK
          'TvP TvP-REAPER-FE-3RAX-STIM
          'PvZ PvZ-19-NEXUS-STARGATE-ORACLE-ARCHON
          'PvT PvT-19-NEXUS-BLINK-COLOSSUS
          'PvP PvP-2GATE-EXPAND-BLINK-IMMORTAL))

(define CHEESE-BY-MATCHUP
  (hasheq 'ZvZ (list zvz-13-12-ling-bane zvz-12pool-proxy-spine)
          'ZvP (list zvp-19d-speedling-roach-ravager zvp-12pool-ling-flood)
          'ZvT (list zvt-26d-roach-ravager-bust zvt-42d-queen-ling-nydus)
          'TvP (list tvp-1base-2gas-cyclone tvp-proxy-2rax-marauder)
          'TvT (list tvt-1base-111-tank-bunker tvt-proxy-2rax-reaper)
          'TvZ (list tvz-reaper-fe-hellion-banshee tvz-proxy-2rax-bunker)
          'PvZ (list pvz-32p-8gate-chargelot-prism pvz-cannon-rush)
          'PvT (list pvt-proxy-stargate-voidray pvz-32p-8gate-chargelot-prism)
          'PvP (list pvp-proxy-robo-immortal pvp-cannon-rush)))

(define PLAYBOOKS-BY-ID
  (for/fold ([h (hasheq)]) ([pb (in-list ALL-PLAYBOOKS)])
    (define id (bo-playbook-id pb))
    (when (hash-has-key? h id)
      (raise-arguments-error 'builds/registry "duplicate playbook id" "id" id))
    (hash-set h id pb)))

(define PLAYBOOKS-BY-LOWER-STR
  (for/hash ([pb (in-list ALL-PLAYBOOKS)])
    (values (string-downcase (symbol->string (bo-playbook-id pb))) pb)))

;; -----------------------------------------------------------------------------
;; 2. Public Lookup Functions
;; -----------------------------------------------------------------------------

(define (parse-matchup-sym m)
  (cond
    [(matchup-sym? m) m]
    [(or (symbol? m) (string? m))
     (define up (string-upcase (if (symbol? m) (symbol->string m) (string-trim m))))
     (case (string->symbol up)
       [(ZVZ) 'ZvZ] [(ZVT) 'ZvT] [(ZVP) 'ZvP]
       [(TVZ) 'TvZ] [(TVT) 'TvT] [(TVP) 'TvP]
       [(PVZ) 'PvZ] [(PVT) 'PvT] [(PVP) 'PvP]
       [else (resolve-matchup-symbol m 'Unknown)])]
    [else (resolve-matchup-symbol m 'Unknown)]))

(define (lookup-default-playbook race [enemy-race 'Unknown])
  (define mu (resolve-matchup-symbol race enemy-race))
  (hash-ref DEFAULT-MACRO-BY-MATCHUP mu TvZ-REAPER-FE-111-BIO-TANK))

(define (lookup-playbook-by-id id)
  (cond
    [(symbol? id)
     (or (hash-ref PLAYBOOKS-BY-ID id #f)
         (hash-ref PLAYBOOKS-BY-LOWER-STR (string-downcase (symbol->string id)) #f))]
    [(string? id)
     (hash-ref PLAYBOOKS-BY-LOWER-STR (string-downcase (string-trim id)) #f)]
    [else #f]))

(define (list-playbooks-for-matchup matchup #:cheese? [cheese? #f])
  (define mu (parse-matchup-sym matchup))
  (if cheese?
      (filter (lambda (pb) (eq? (bo-playbook-matchup pb) mu)) CHEESE-PLAYBOOKS)
      (let ([macro-pb (hash-ref DEFAULT-MACRO-BY-MATCHUP mu #f)]
            [reac-pbs (filter (lambda (pb) (eq? (bo-playbook-matchup pb) mu)) REACTIVE-PLAYBOOKS)])
        (if macro-pb (cons macro-pb reac-pbs) reac-pbs))))

;; -----------------------------------------------------------------------------
;; 3. Legacy Compatibility Projections (`build-order-spec` & `cheese-build-spec`)
;; -----------------------------------------------------------------------------

(define (playbook->legacy-build-order-spec pb)
  (unless (bo-playbook? pb)
    (raise-argument-error 'playbook->legacy-build-order-spec "bo-playbook?" pb))
  (define last-supply 12)
  (define legacy-steps
    (for/list ([s (in-list (bo-playbook-steps pb))])
      (define tr (bo-step-trigger s))
      (define min-sup
        (if (eq? (bo-trigger-kind tr) 'supply)
            (let ([sv (inexact->exact (round (bo-trigger-threshold tr)))])
              (set! last-supply sv)
              sv)
            last-supply))
      (define prereq-sym
        (cond
          [(and (memq (bo-trigger-kind tr) '(milestone-ready milestone-started))
                (symbol? (bo-trigger-milestone-sym tr)))
           (bo-trigger-milestone-sym tr)]
          [(pair? (bo-step-prereqs s))
           (car (bo-step-prereqs s))]
          [else #f]))
      (define tsec
        (if (eq? (bo-trigger-kind tr) 'time-at-least)
            (bo-trigger-threshold tr)
            0.0))
      (define leg-kind
        (if (eq? (bo-step-kind s) 'addon) 'build (bo-step-kind s)))
      (pro-bo-goal leg-kind
                   (bo-step-target-sym s)
                   (bo-step-target-count s)
                   min-sup
                   prereq-sym
                   tsec)))
  (build-order-spec (bo-playbook-matchup pb)
                    (bo-playbook-race pb)
                    (bo-playbook-name pb)
                    (bo-playbook-archetype pb)
                    (bo-playbook-summary pb)
                    legacy-steps
                    '()
                    '()
                    '()))

(define (playbook->legacy-cheese-build-spec pb)
  (unless (bo-playbook? pb)
    (raise-argument-error 'playbook->legacy-cheese-build-spec "bo-playbook?" pb))
  (define cm (bo-playbook-cheese-meta pb))
  (and cm
       (let* ([handoff (bo-playbook-handoff pb)]
              [comp-ht (bo-handoff-spec-base-comp handoff)]
              [sorted-comp
               (map car
                    (sort (hash->list comp-ht)
                          (lambda (a b)
                            (if (= (cdr a) (cdr b))
                                (symbol<? (car a) (car b))
                                (> (cdr a) (cdr b))))))]
              [step-upgs
               (for/list ([s (in-list (bo-playbook-steps pb))]
                          #:when (eq? (bo-step-kind s) 'research))
                 (bo-step-target-sym s))]
              [all-upgs
               (remove-duplicates (append step-upgs (bo-handoff-spec-upgrade-chain handoff)) eq?)])
         (cheese-build-spec (bo-playbook-id pb)
                            (bo-playbook-matchup pb)
                            (bo-playbook-race pb)
                            (playbook->legacy-build-order-spec pb)
                            (bo-cheese-meta-worker-cap cm)
                            (bo-cheese-meta-max-bases cm)
                            (bo-cheese-meta-proxy-kind cm)
                            (bo-cheese-meta-proxy-dispatch-sec cm)
                            (bo-cheese-meta-proxy-worker-count cm)
                            (bo-cheese-meta-proxy-buildings cm)
                            (bo-cheese-meta-hit-trigger cm)
                            (bo-cheese-meta-pull-workers-at-hit cm)
                            (bo-cheese-meta-fallback-macro-sec cm)
                            sorted-comp
                            all-upgs))))

;; -----------------------------------------------------------------------------
;; 4. Cheese Spec Selection & Follow-Up Compatibility Helpers
;; -----------------------------------------------------------------------------

(define RANDOM-CHEESE-BY-MATCHUP
  (hasheq 'ZvZ (list zvz-12pool-proxy-spine zvz-13-12-ling-bane)
          'ZvP (list zvp-12pool-ling-flood zvp-19d-speedling-roach-ravager)
          'ZvT (list zvt-26d-roach-ravager-bust zvt-42d-queen-ling-nydus)
          'TvP (list tvp-1base-2gas-cyclone tvp-proxy-2rax-marauder)
          'TvT (list tvt-1base-111-tank-bunker tvt-proxy-2rax-reaper)
          'TvZ (list tvz-reaper-fe-hellion-banshee tvz-proxy-2rax-bunker)
          'PvZ (list pvz-cannon-rush pvz-32p-8gate-chargelot-prism)
          'PvT (list pvt-proxy-stargate-voidray pvz-32p-8gate-chargelot-prism)
          'PvP (list pvp-cannon-rush pvp-proxy-robo-immortal)))

(define RANDOM-VS-UNKNOWN-CHEESE-BY-RACE
  (hasheq 'Zerg    (list zvz-13-12-ling-bane)
          'Terran  (list tvt-proxy-2rax-reaper)
          'Protoss (list pvz-32p-8gate-chargelot-prism)))

(define (lookup-cheese-build-spec id)
  (define pb (lookup-playbook-by-id id))
  (and pb (playbook->legacy-cheese-build-spec pb)))

(define (select-cheese-build-spec race enemy-race [profile 'auto] [seed 0]
                                  #:started-as-random? [started-as-random? #f])
  (define explicit
    (and profile
         (not (eq? profile 'auto))
         (not (and (string? profile)
                   (member (string-downcase (string-trim profile)) '("" "auto"))))
         (lookup-cheese-build-spec profile)))
  (cond
    [explicit explicit]
    [else
     (define my-r (normalize-known-race race))
     (define er-unk?
       (or (not enemy-race)
           (memq enemy-race '(Random Unknown random unknown))))
     (define mu (resolve-matchup-symbol my-r (or enemy-race 'Unknown)))
     (define pool
       (cond
         [er-unk?
          (hash-ref RANDOM-VS-UNKNOWN-CHEESE-BY-RACE my-r (list zvz-13-12-ling-bane))]
         [started-as-random?
          (hash-ref RANDOM-CHEESE-BY-MATCHUP mu '())]
         [else
          (hash-ref CHEESE-BY-MATCHUP mu '())]))
     (define s-int (if (exact-integer? seed) (abs seed) 0))
     (define picked-pb
       (if (pair? pool)
           (list-ref pool (modulo s-int (length pool)))
           zvp-19d-speedling-roach-ravager))
     (playbook->legacy-cheese-build-spec picked-pb)]))

;; A transport in the hit trigger is part of the attack plan. Merely
;; including one in the production list does not hold an opening at home.
(define (cheese-transport-timing? spec)
  (and (eq? (cheese-build-spec-proxy-kind spec) 'none)
       (memq (hash-ref (cheese-build-spec-hit-trigger spec) 'key-unit-req #f)
             '(warp-prism medivac overlord-transport))
       #t))

;; The opening needs its fighting units intact until the required morph
;; finishes. An optional follow-up morph does not delay a normal attack.
(define (cheese-combat-morph-timing? spec)
  (and (cheese-build-spec? spec)
       (eq? (cheese-build-spec-proxy-kind spec) 'none)
       (memq (hash-ref (cheese-build-spec-hit-trigger spec) 'key-unit-req #f)
             '(baneling ravager))
       #t))

(define (cheese-muster-producer spec)
  (and (cheese-build-spec? spec)
       (eq? (hash-ref (cheese-build-spec-hit-trigger spec) 'key-unit-req #f) 'immortal)
       (memq 'robotics-facility (cheese-build-spec-proxy-buildings spec))
       'robotics-facility))

(define (cheese-followup-plan id-or-spec [enemy-race 'Unknown])
  (define id
    (if (cheese-build-spec? id-or-spec)
        (cheese-build-spec-id id-or-spec)
        id-or-spec))
  (define pb (lookup-playbook-by-id id))
  (define cm (and pb (bo-playbook-cheese-meta pb)))
  (and pb cm
       (let* ([fb-sec (exact->inexact (bo-cheese-meta-fallback-macro-sec cm))]
              [fu-id (bo-cheese-meta-followup-build-id cm)]
              [static-fu (and fu-id (lookup-playbook-by-id fu-id))]
              [known-er? (and (memq enemy-race '(Zerg Terran Protoss)) #t)]
              [real-mu (and known-er? (resolve-matchup-symbol (bo-playbook-race pb) enemy-race))]
              [fu-pb (or (and static-fu
                              (or (not real-mu)
                                  (eq? (bo-playbook-matchup static-fu) real-mu))
                              static-fu)
                         (lookup-default-playbook (bo-playbook-race pb)
                                                  (if known-er? enemy-race 'Unknown)))]
              [fu-ho (bo-playbook-handoff fu-pb)]
              [fu-bo (playbook->legacy-build-order-spec fu-pb)]
              [comp-keys (hash-keys (bo-handoff-spec-base-comp fu-ho))])
         (hasheq 'followup-build-id (bo-playbook-id fu-pb)
                 'max-bases (or (bo-handoff-spec-max-bases fu-ho) 3) ; pro-data: 3-base macro followup floor
                 'worker-cap (or (bo-handoff-spec-worker-cap fu-ho) 44) ; pro-data: 44-worker macro followup floor
                 'bo-steps (build-order-spec-steps fu-bo)
                 'army-comp comp-keys
                 'tech-chain (bo-handoff-spec-tech-chain fu-ho)
                 'tech-upgrades (bo-handoff-spec-upgrade-chain fu-ho)
                 'edge-sec (max 165.0 (- fb-sec 185.0)) ; pro-data: >= 2:45 early damage followup onset
                 'held-sec (max 215.0 (- fb-sec 135.0)) ; pro-data: >= 3:35 held-cheese followup onset
                 'graduate-sec fb-sec))))

;; -----------------------------------------------------------------------------
;; 5. Load-Time Whole-Registry DAG Check & Evaluator Hook Registration
;; -----------------------------------------------------------------------------

(void (validate-bo-registry-dag! PLAYBOOKS-BY-ID))
(register-bo-playbook-lookup! lookup-playbook-by-id)
