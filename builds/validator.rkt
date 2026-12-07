#lang racket/base

;; =============================================================================
;; Layer 1 Build-Order Schema & Tech-Prerequisite Validator (`builds/validator.rkt`)
;;
;; Enforces all 10 compile/load-time invariants on every `bo-playbook` so typos,
;; illegal race items, missing tech prerequisites, morph/addon overflows, geyser
;; ceiling violations, supply regressions, and cyclic branches fail immediately
;; with clear `exn:fail:contract` diagnostics.
;; =============================================================================

(require racket/list
         racket/match
         racket/math
         racket/set
         racket/string
         "../lib/sc2-types.rkt"
         "../lib/sc2-tech-graph.rkt"
         "schema.rkt")

(provide validate-bo-playbook!
         validate-bo-registry-dag!
         suggest-closest-tech-sym
         valid-bo-guard-sexp?
         valid-bo-branch-pred-sexp?
         valid-bo-handoff-at-sexp?)

;; -----------------------------------------------------------------------------
;; 1. Edit-Distance Typo Suggestion Against SC2-TECH-GRAPH
;; -----------------------------------------------------------------------------

(define (levenshtein-distance s1 s2)
  (define n1 (string-length s1))
  (define n2 (string-length s2))
  (define prev (for/vector ([j (in-range (add1 n2))]) j))
  (define curr (make-vector (add1 n2) 0))
  (for ([i (in-range 1 (add1 n1))])
    (vector-set! curr 0 i)
    (define c1 (string-ref s1 (sub1 i)))
    (for ([j (in-range 1 (add1 n2))])
      (define c2 (string-ref s2 (sub1 j)))
      (define cost (if (char=? c1 c2) 0 1))
      (vector-set! curr j
                   (min (add1 (vector-ref prev j))
                        (add1 (vector-ref curr (sub1 j)))
                        (+ (vector-ref prev (sub1 j)) cost))))
    (for ([j (in-range (add1 n2))])
      (vector-set! prev j (vector-ref curr j))))
  (vector-ref prev n2))

(define (suggest-closest-tech-sym bad-sym)
  (and (symbol? bad-sym)
       (let* ([target (string-downcase (symbol->string bad-sym))]
              [target-flat (string-replace target "-" "")]
              [best-sym #f]
              [best-dist 999.0])
         (for ([cand (in-hash-keys SC2-TECH-GRAPH)])
           (define cs (string-downcase (symbol->string cand)))
           (define cs-flat (string-replace cs "-" ""))
           (define d
             (cond
               [(string=? cs-flat target-flat) 0.5]
               [(and (>= (string-length target-flat) 4)
                     (or (string-contains? cs-flat target-flat)
                         (string-contains? target-flat cs-flat)))
                1.0]
               [else
                (min (exact->inexact (levenshtein-distance target cs))
                     (+ 0.5 (exact->inexact (levenshtein-distance target-flat cs-flat))))]))
           (when (< d best-dist)
             (set! best-dist d)
             (set! best-sym cand)))
         (and (<= best-dist 4.0) best-sym))))

(define (bo-fail! pb rule-tag msg . kv)
  (apply raise-arguments-error
         'validate-bo-playbook!
         (format "[~a] ~a" rule-tag msg)
         "playbook" (bo-playbook-id pb)
         kv))

;; -----------------------------------------------------------------------------
;; 2. Declarative Predicate Grammars (Guards, Branches, Handoff)
;; -----------------------------------------------------------------------------

(define VALID-WORLD-NUMERIC-VARS
  '(workers minerals gas supply-used supply-cap ready-bases total-bases elapsed-sec))

(define (mmss-or-sec->real v)
  (cond
    [(and (real? v) (not (nan? v)) (not (infinite? v)) (>= v 0))
     (exact->inexact v)]
    [(symbol? v)
     (define m (regexp-match #rx"^([0-9]+):([0-5][0-9])$" (symbol->string v)))
     (and m
          (+ (* 60.0 (string->number (cadr m)))
             (exact->inexact (string->number (caddr m)))))]
    [else #f]))

(define (valid-bo-guard-sexp? expr [pb #f] [race #f])
  (define (check-tech-sym s)
    (define n (lookup-sc2-tech-node s))
    (cond
      [(not n)
       (when pb
         (define hint (suggest-closest-tech-sym s))
         (bo-fail! pb 'R1-unknown-symbol
                   (format "unknown tech symbol '~a in guard/condition~a"
                           s (if hint (format "; did you mean '~a?" hint) ""))
                   "expr" expr))
       #f]
      [(and race (not (eq? (sc2-tech-node-race n) race)))
       (when pb
         (bo-fail! pb 'R2-wrong-race
                   (format "symbol '~a belongs to ~a, not ~a" s (sc2-tech-node-race n) race)
                   "expr" expr))
       #f]
      [else #t]))
  (match expr
    [#f #t]
    [#t #t]
    ['(natural-safe?) #t]
    ['(all-steps-started?) #t]
    ['(all-steps-done?) #t]
    [(list (or 'done? 'ready? 'started?) (? symbol? s))
     (check-tech-sym s)]
    [(list 'time>= t)
     (not (not (mmss-or-sec->real t)))]
    [(list (or '>= '<= '> '< '=) (? symbol? var) (? real? threshold))
     (and (not (not (memq var VALID-WORLD-NUMERIC-VARS)))
          (finite-real? threshold))]
    [(cons (or 'and 'or) args)
     (and (pair? args)
          (for/and ([a (in-list args)])
            (valid-bo-guard-sexp? a pb race)))]
    [(list 'not sub)
     (valid-bo-guard-sexp? sub pb race)]
    [_ #f]))

(define (valid-bo-branch-pred-sexp? expr [pb #f] [race #f])
  (match expr
    ['(enemy-worker-rush?) #t]
    ['(enemy-early-pool?) #t]
    ['(enemy-early-pool-or-proxy?) #t]
    ['(enemy-proxy-or-missing-prod?) #t]
    ['(enemy-cannon-rush?) #t]
    ['(enemy-rush-detected?) #t]
    ['(enemy-1base-allin?) #t]
    [(list 'enemy-1base-allin? '#:by t)
     (not (not (mmss-or-sec->real t)))]
    [(list 'enemy-1base-allin-at? t)
     (not (not (mmss-or-sec->real t)))]
    ['(enemy-1base-double-gas?) #t]
    ['(natural-blocked?) #t]
    [(cons (or 'and 'or) args)
     (and (pair? args)
          (for/and ([a (in-list args)])
            (valid-bo-branch-pred-sexp? a pb race)))]
    [(list 'not sub)
     (valid-bo-branch-pred-sexp? sub pb race)]
    [_ (valid-bo-guard-sexp? expr pb race)]))

(define (valid-bo-handoff-at-sexp? expr [pb #f] [race #f])
  (valid-bo-guard-sexp? expr pb race))

;; -----------------------------------------------------------------------------
;; 3. Upgrade Chain Helpers
;; -----------------------------------------------------------------------------

(define (prev-upgrade-tier-sym upg-sym)
  (define s (symbol->string upg-sym))
  (cond
    [(string-suffix? s "-2")
     (string->symbol (string-append (substring s 0 (- (string-length s) 2)) "-1"))]
    [(string-suffix? s "-3")
     (string->symbol (string-append (substring s 0 (- (string-length s) 2)) "-2"))]
    [else #f]))

(define VALID-PLACEMENTS
  '(auto main natural natural-wall third in-main-safe proxy))

(define VALID-MULE-POLICIES
  '(immediate hold-one-scan-on-cloak-risk save-for-push))

(define VALID-QUEEN-POLICIES
  '(inject-first-then-creep creep-first-after-first-inject))

(define VALID-MATCHUPS-BY-RACE
  (hasheq 'Zerg    '(ZvZ ZvT ZvP)
          'Terran  '(TvZ TvT TvP)
          'Protoss '(PvZ PvT PvP)))

;; -----------------------------------------------------------------------------
;; 4. Full 10-Rule Playbook Validator
;; -----------------------------------------------------------------------------

(define (validate-bo-playbook! pb)
  (unless (bo-playbook? pb)
    (raise-argument-error 'validate-bo-playbook! "bo-playbook?" pb))

  (define id (bo-playbook-id pb))
  (define race (bo-playbook-race pb))
  (define matchup (bo-playbook-matchup pb))
  (define name (bo-playbook-name pb))
  (define archetype (bo-playbook-archetype pb))
  (define summary (bo-playbook-summary pb))
  (define steps (bo-playbook-steps pb))
  (define energy (bo-playbook-energy-hints pb))
  (define branches (bo-playbook-branches pb))
  (define handoff (bo-playbook-handoff pb))
  (define cmeta (bo-playbook-cheese-meta pb))

  ;; Rule 10a: Zero em-dash / en-dash hygiene
  (for ([field-pair (in-list (list (cons "name" name) (cons "summary" summary)))])
    (define txt (cdr field-pair))
    (unless (string? txt)
      (bo-fail! pb 'R10-hygiene "expected string field" "field" (car field-pair)))
    (when (or (string-contains? txt (string (integer->char #x2014)))
              (string-contains? txt (string (integer->char #x2013))))
      (bo-fail! pb 'R10-dash-gate
                "em dashes and en dashes are forbidden (EM_DASH=0, EN_DASH=0)"
                "field" (car field-pair)
                "value" txt)))

  ;; Rule 2a: Race & Matchup alignment
  (unless (memq race '(Zerg Terran Protoss))
    (bo-fail! pb 'R2-invalid-race "race must be 'Zerg, 'Terran, or 'Protoss" "race" race))
  (unless (memq matchup (hash-ref VALID-MATCHUPS-BY-RACE race '()))
    (bo-fail! pb 'R2-matchup-mismatch
              (format "matchup '~a does not belong to race '~a" matchup race)
              "matchup" matchup "race" race))

  ;; Helper for Rule 1 + Rule 2 symbol verification
  (define (require-race-tech-node sym ctx-label)
    (define node (lookup-sc2-tech-node sym))
    (unless node
      (define hint (suggest-closest-tech-sym sym))
      (bo-fail! pb 'R1-unknown-symbol
                (format "unknown SC2 tech symbol '~a in ~a~a"
                        sym ctx-label
                        (if hint (format "; did you mean '~a?" hint) ""))
                "symbol" sym))
    (unless (eq? (sc2-tech-node-race node) race)
      (bo-fail! pb 'R2-wrong-race
                (format "symbol '~a in ~a belongs to ~a, not ~a"
                        sym ctx-label (sc2-tech-node-race node) race)
                "symbol" sym))
    node)

  ;; Prefix simulation state for Rules 3, 4, 5, 6, 7, 8
  (define th-sym (case race [(Zerg) 'hatchery] [(Terran) 'command-center] [else 'nexus]))
  (define w-sym  (case race [(Zerg) 'drone]    [(Terran) 'scv]            [else 'probe]))
  (define g-sym  (case race [(Zerg) 'extractor] [(Terran) 'refinery]      [else 'assimilator]))

  (define prefix-counts (make-hasheq))
  (hash-set! prefix-counts th-sym 1)
  (hash-set! prefix-counts w-sym 12)
  (when (eq? race 'Zerg)
    (hash-set! prefix-counts 'overlord 1))

  ;; Available unconsumed morph-source units during opening steps
  (define avail-morph-units (make-hasheq))
  (when (eq? race 'Zerg)
    (hash-set! avail-morph-units 'overlord 1))

  ;; Terran per-facility attached addon tracker: parent-sym -> (cons reactors techlabs)
  (define terran-addons
    (make-hasheq (list (cons 'barracks (cons 0 0))
                       (cons 'factory  (cons 0 0))
                       (cons 'starport (cons 0 0)))))

  (define (prefix-has? ht sym)
    (case sym
      [(hatchery)
       (> (+ (hash-ref ht 'hatchery 0) (hash-ref ht 'lair 0) (hash-ref ht 'hive 0)) 0)]
      [(lair)
       (> (+ (hash-ref ht 'lair 0) (hash-ref ht 'hive 0)) 0)]
      [(spire)
       (> (+ (hash-ref ht 'spire 0) (hash-ref ht 'greater-spire 0)) 0)]
      [(command-center)
       (> (+ (hash-ref ht 'command-center 0)
             (hash-ref ht 'orbital-command 0)
             (hash-ref ht 'planetary-fortress 0))
          0)]
      [else (> (hash-ref ht sym 0) 0)]))

  (define cum-bases 1)
  (define max-supply-seen 12)
  (define zerg-drone-drops-since-max 0)
  (define seen-unique-syms (mutable-seteq))
  (define ordered-research-syms '())
  (define step-prefix-snapshots
    (list (vector -1 'initial (hash-copy prefix-counts) cum-bases max-supply-seen)))

  ;; Rule 10b: Opening step count limit for standard macro playbooks
  (when (and (not cmeta)
             (not (eq? archetype 'defensive-anti-allin))
             (> (length steps) 28))
    (bo-fail! pb 'R10-step-bloat
              "macro opening exceeds 28-step human-readability ceiling; move midgame items to #:handoff"
              "step-count" (length steps)))

  (for ([step (in-list steps)]
        [expected-idx (in-naturals 0)])
    (unless (bo-step? step)
      (bo-fail! pb 'R1-invalid-step "step must be a bo-step struct" "step" step))
    (define idx (bo-step-index step))
    (unless (= idx expected-idx)
      (bo-fail! pb 'R1-step-index "non-contiguous bo-step index" "expected" expected-idx "actual" idx))

    (define sym (bo-step-target-sym step))
    (define kind (bo-step-kind step))
    (define tgt-cnt (bo-step-target-count step))
    (define tr (bo-step-trigger step))
    (define dirs (bo-step-directives step))
    (define ctx (format "step #~a (~a)" idx sym))
    (define node (require-race-tech-node sym ctx))

    ;; Verify step kind matches tech node kind (with expand mapped to race townhall)
    (define expected-kind
      (if (eq? sym th-sym) 'expand (sc2-tech-node-kind node)))
    (unless (or (eq? kind expected-kind)
                (and (eq? sym th-sym) (eq? kind 'build)))
      (bo-fail! pb 'R1-kind-mismatch
                (format "step #~a (~a) has kind '~a, expected '~a" idx sym kind expected-kind)
                "step-index" idx))

    ;; Directives validation
    (unless (memq (bo-step-directives-placement dirs) VALID-PLACEMENTS)
      (bo-fail! pb 'R1-invalid-placement
                "invalid #:placement directive"
                "placement" (bo-step-directives-placement dirs)
                "step-index" idx))
    (unless (memq (bo-step-directives-swap-addon dirs) '(#f reactor techlab))
      (bo-fail! pb 'R4-invalid-swap-addon
                "invalid #:swap-addon directive (expected #f, 'reactor, or 'techlab)"
                "swap-addon" (bo-step-directives-swap-addon dirs)
                "step-index" idx))

    ;; Trigger validation (Rule 1, Rule 3 milestone existence, Rule 8 supply monotonicity, Rule 9 guard)
    (unless (valid-bo-guard-sexp? (bo-trigger-guard-sexp tr) pb race)
      (bo-fail! pb 'R9-invalid-guard
                "invalid #:when guard expression on step"
                "guard" (bo-trigger-guard-sexp tr)
                "step-index" idx))

    (case (bo-trigger-kind tr)
      [(supply)
       (define s (bo-trigger-threshold tr))
       (unless (and (exact-integer? s) (<= 12 s 200))
         (bo-fail! pb 'R8-supply-range
                   "supply trigger must be an exact integer in [12..200]"
                   "supply" s "step-index" idx))
       (define min-allowed
         (if (eq? race 'Zerg)
             (max 12 (- max-supply-seen zerg-drone-drops-since-max))
             max-supply-seen))
       (when (< s min-allowed)
         (bo-fail! pb 'R8-supply-regression
                   (format "non-monotonic supply trigger ~a after peak ~a (min allowed ~a)"
                           s max-supply-seen min-allowed)
                   "supply" s "step-index" idx))
       (when (>= s max-supply-seen)
         (set! max-supply-seen s)
         (set! zerg-drone-drops-since-max 0))]
      [(milestone-ready milestone-started)
       (define msym (bo-trigger-milestone-sym tr))
       (require-race-tech-node msym (format "milestone trigger on step #~a" idx))
       (unless (prefix-has? prefix-counts msym)
         (bo-fail! pb 'R3-missing-milestone-prereq
                   (format "milestone trigger '@~a' on step #~a (~a) has not been built in any prior step"
                           msym idx sym)
                   "milestone" msym "step-index" idx))]
      [(gas-at-least min-at-least time-at-least)
       (unless (and (real? (bo-trigger-threshold tr)) (>= (bo-trigger-threshold tr) 0))
         (bo-fail! pb 'R8-invalid-threshold
                   "trigger threshold must be a non-negative real"
                   "threshold" (bo-trigger-threshold tr) "step-index" idx))]
      [else
       (bo-fail! pb 'R9-invalid-trigger-kind
                 "unknown trigger kind"
                 "kind" (bo-trigger-kind tr) "step-index" idx)])

    ;; Handle Terran #:swap-addon transfer BEFORE checking step prereqs (e.g. swapping TechLab/Reactor onto Factory/Starport)
    (define swap-kind (bo-step-directives-swap-addon dirs))
    (when swap-kind
      (unless (eq? race 'Terran)
        (bo-fail! pb 'R4-swap-addon-race "#:swap-addon is only valid for Terran" "step-index" idx))
      (define dest-fac
        (let ([ps (sc2-tech-node-producer-slot node)])
          (cond
            [(memq sym '(barracks factory starport)) sym]
            [(memq ps '(barracks barracks-techlab)) 'barracks]
            [(memq ps '(factory factory-techlab))   'factory]
            [(memq ps '(starport starport-techlab)) 'starport]
            [else #f])))
      (unless dest-fac
        (bo-fail! pb 'R4-swap-addon-target
                  "#:swap-addon must be placed on a Barracks/Factory/Starport or unit/research step"
                  "step-index" idx))
      (define dest-pair (hash-ref terran-addons dest-fac))
      (define dest-fac-cnt (hash-ref prefix-counts dest-fac 0))
      (unless (< (+ (car dest-pair) (cdr dest-pair)) dest-fac-cnt)
        (bo-fail! pb 'R4-swap-no-bare-dest
                  (format "cannot swap ~a onto ~a at step #~a: no bare ~a available"
                          swap-kind dest-fac idx dest-fac)
                  "step-index" idx))
      (define donor-fac
        (for/first ([f (in-list '(barracks factory starport))]
                    #:when (and (not (eq? f dest-fac))
                                (> (if (eq? swap-kind 'reactor)
                                       (car (hash-ref terran-addons f))
                                       (cdr (hash-ref terran-addons f)))
                                   0)))
          f))
      (unless donor-fac
        (bo-fail! pb 'R4-swap-no-donor
                  (format "cannot swap ~a onto ~a at step #~a: no donor facility has built a ~a yet"
                          swap-kind dest-fac idx swap-kind)
                  "step-index" idx))
      (define dpair (hash-ref terran-addons donor-fac))
      (if (eq? swap-kind 'reactor)
          (let ([dest-rx-sym
                 (case dest-fac
                   [(barracks) 'barracks-reactor]
                   [(factory)  'factory-reactor]
                   [else       'starport-reactor])])
            (hash-set! terran-addons donor-fac (cons (sub1 (car dpair)) (cdr dpair)))
            (hash-set! terran-addons dest-fac  (cons (add1 (car dest-pair)) (cdr dest-pair)))
            (hash-update! prefix-counts dest-rx-sym add1 0))
          (let ([dest-tl-sym
                 (case dest-fac
                   [(barracks) 'barracks-techlab]
                   [(factory)  'factory-techlab]
                   [else       'starport-techlab])])
            (hash-set! terran-addons donor-fac (cons (car dpair) (sub1 (cdr dpair))))
            (hash-set! terran-addons dest-fac  (cons (car dest-pair) (add1 (cdr dest-pair))))
            (hash-update! prefix-counts dest-tl-sym add1 0))))

    ;; Rule 3: Prefix Tech-Prerequisite Check
    (for ([p (in-list (sc2-tech-node-prereqs node))])
      (unless (prefix-has? prefix-counts p)
        (bo-fail! pb 'R3-missing-prereq
                  (format "step #~a orders '~a' before prerequisite '~a' has been started"
                          idx sym p)
                  "step-index" idx "target" sym "missing-prereq" p)))

    ;; Rule 6: Singleton & Research Uniqueness
    (when (sc2-tech-node-unique? node)
      (unless (= tgt-cnt 1)
        (bo-fail! pb 'R6-singleton-count
                  (format "singleton/upgrade '~a' at step #~a must have target-count = 1 (got ~a)"
                          sym idx tgt-cnt)
                  "step-index" idx "target-count" tgt-cnt))
      (when (set-member? seen-unique-syms sym)
        (bo-fail! pb 'R6-duplicate-singleton
                  (format "duplicate singleton/upgrade '~a' at step #~a" sym idx)
                  "step-index" idx))
      (set-add! seen-unique-syms sym))

    ;; Monotonic target-count check
    (define prev-cnt
      (if (eq? sym th-sym) cum-bases (hash-ref prefix-counts sym 0)))
    (unless (and (exact-positive-integer? tgt-cnt) (> tgt-cnt prev-cnt))
      (bo-fail! pb 'R8-nonincreasing-count
                (format "step #~a (~a) target-count ~a must exceed prior count ~a"
                        idx sym tgt-cnt prev-cnt)
                "step-index" idx "target" sym "target-count" tgt-cnt "prior-count" prev-cnt))
    (define delta (- tgt-cnt prev-cnt))

    ;; Rule 8b: Zergling even count check
    (when (and (eq? sym 'zergling) (odd? tgt-cnt))
      (bo-fail! pb 'R8-odd-zergling-count
                "zergling target-count must be an even integer (1 larva spawns 2 zerglings)"
                "step-index" idx "target-count" tgt-cnt))

    ;; Rule 4: Morph-Parent & Addon-Parent Capacity
    (case kind
      [(expand)
       (set! cum-bases tgt-cnt)
       (hash-set! prefix-counts th-sym tgt-cnt)
       (when (eq? race 'Zerg)
         (set! zerg-drone-drops-since-max (add1 zerg-drone-drops-since-max)))]
      [(build)
       (hash-set! prefix-counts sym tgt-cnt)
       (when (eq? race 'Zerg)
         (set! zerg-drone-drops-since-max (add1 zerg-drone-drops-since-max)))]
      [(addon)
       (define pfac (sc2-addon-parent-facility sym))
       (define apair (hash-ref terran-addons pfac))
       (define total-pfacs (hash-ref prefix-counts pfac 0))
       (when (> (+ (car apair) (cdr apair) delta) total-pfacs)
         (bo-fail! pb 'R4-addon-exceeds-parent
                   (format "step #~a orders '~a' (delta +~a), exceeding available bare '~a' count (~a total, ~a already with addons)"
                           idx sym delta pfac total-pfacs (+ (car apair) (cdr apair)))
                   "step-index" idx "addon" sym "parent" pfac))
       (if (memq sym '(barracks-reactor factory-reactor starport-reactor))
           (hash-set! terran-addons pfac (cons (+ (car apair) delta) (cdr apair)))
           (hash-set! terran-addons pfac (cons (car apair) (+ (cdr apair) delta))))
       (hash-set! prefix-counts sym tgt-cnt)]
      [(morph)
       (cond
         [(memq sym '(orbital-command planetary-fortress))
          (define oc-cnt (if (eq? sym 'orbital-command) tgt-cnt (hash-ref prefix-counts 'orbital-command 0)))
          (define pf-cnt (if (eq? sym 'planetary-fortress) tgt-cnt (hash-ref prefix-counts 'planetary-fortress 0)))
          (when (> (+ oc-cnt pf-cnt) cum-bases)
            (bo-fail! pb 'R4-morph-exceeds-townhall
                      (format "step #~a morphs ~a Orbital/PF structures with only ~a Command Centers"
                              idx (+ oc-cnt pf-cnt) cum-bases)
                      "step-index" idx))
          (hash-set! prefix-counts sym tgt-cnt)]
         [(eq? sym 'lair)
          (when (> tgt-cnt cum-bases)
            (bo-fail! pb 'R4-lair-exceeds-hatchery "cannot morph Lair without an available Hatchery" "step-index" idx))
          (hash-set! prefix-counts 'lair tgt-cnt)]
         [(eq? sym 'hive)
          (when (> tgt-cnt (hash-ref prefix-counts 'lair 0))
            (bo-fail! pb 'R4-hive-exceeds-lair "cannot morph Hive without an available Lair" "step-index" idx))
          (hash-set! prefix-counts 'hive tgt-cnt)]
         [(eq? sym 'greater-spire)
          (when (> tgt-cnt (hash-ref prefix-counts 'spire 0))
            (bo-fail! pb 'R4-gspire-exceeds-spire "cannot morph Greater Spire without a Spire" "step-index" idx))
          (hash-set! prefix-counts 'greater-spire tgt-cnt)]
         [else
          ;; Unit morphs: baneling, ravager, lurker, archon, brood-lord, overseer, overlord-transport
          (define src-sym (sc2-tech-node-producer-slot node))
          (define needed-per (if (eq? sym 'archon) 2 1))
          (define needed (* needed-per delta))
          (define avail
            (if (eq? sym 'archon)
                (+ (hash-ref avail-morph-units 'high-templar 0)
                   (hash-ref avail-morph-units 'dark-templar 0))
                (hash-ref avail-morph-units src-sym 0)))
          (when (< avail needed)
            (bo-fail! pb 'R4-missing-morph-unit
                      (format "step #~a morphs +~a '~a' (needs ~a '~a'), only ~a available in prior steps"
                              idx delta sym needed src-sym avail)
                      "step-index" idx "morph" sym "source" src-sym))
          (if (eq? sym 'archon)
              (let* ([ht-avail (hash-ref avail-morph-units 'high-templar 0)]
                     [take-ht (min ht-avail needed)]
                     [rem (- needed take-ht)])
                (hash-set! avail-morph-units 'high-templar (- ht-avail take-ht))
                (when (> rem 0)
                  (hash-update! avail-morph-units 'dark-templar (lambda (v) (- v rem)) 0)))
              (hash-update! avail-morph-units src-sym (lambda (v) (- v needed)) 0))
          (hash-set! prefix-counts sym tgt-cnt)])]
      [(train)
       (hash-set! prefix-counts sym tgt-cnt)
       (hash-update! avail-morph-units sym (lambda (v) (+ v delta)) 0)]
      [(research)
       (hash-set! prefix-counts sym 1)
       (set! ordered-research-syms (append ordered-research-syms (list sym)))])

    ;; Rule 5: Geyser-Per-Base Physical Cap
    (define cur-geysers (hash-ref prefix-counts g-sym 0))
    (when (> cur-geysers (* 2 cum-bases))
      (bo-fail! pb 'R5-geyser-cap-exceeded
                (format "step #~a orders ~a '~a' on ~a base(s) (max 2 geysers per base = ~a)"
                        idx cur-geysers g-sym cum-bases (* 2 cum-bases))
                "step-index" idx "geysers" cur-geysers "bases" cum-bases))

    (set! step-prefix-snapshots
          (append step-prefix-snapshots
                  (list (vector idx sym (hash-copy prefix-counts) cum-bases max-supply-seen)))))

  ;; Validate Energy Hints (Rules 1 & 2)
  (unless (bo-energy-hints? energy)
    (bo-fail! pb 'R1-invalid-energy "expected bo-energy-hints struct"))
  (for ([cs (in-list (bo-energy-hints-chrono-targets energy))])
    (require-race-tech-node cs "#:chrono-targets"))
  (unless (memq (bo-energy-hints-mule-policy energy) VALID-MULE-POLICIES)
    (bo-fail! pb 'R1-invalid-mule-policy "invalid #:mule-policy" "policy" (bo-energy-hints-mule-policy energy)))
  (unless (memq (bo-energy-hints-queen-policy energy) VALID-QUEEN-POLICIES)
    (bo-fail! pb 'R1-invalid-queen-policy "invalid #:queen-policy" "policy" (bo-energy-hints-queen-policy energy)))

  ;; Validate Branch Rules (Rule 9)
  (for ([br (in-list branches)]
        [bidx (in-naturals 0)])
    (unless (bo-branch-rule? br)
      (bo-fail! pb 'R9-invalid-branch "expected bo-branch-rule" "branch-index" bidx))
    (unless (valid-bo-branch-pred-sexp? (bo-branch-rule-predicate-sexp br) pb race)
      (bo-fail! pb 'R9-invalid-branch-predicate
                "unsupported reactive branch predicate"
                "predicate" (bo-branch-rule-predicate-sexp br)
                "branch-index" bidx))
    (case (bo-branch-rule-action-kind br)
      [(switch-playbook)
       (unless (symbol? (bo-branch-rule-target-build-id br))
         (bo-fail! pb 'R9-missing-branch-target "switch-playbook requires target-build-id symbol" "branch-index" bidx))
       (when (eq? (bo-branch-rule-target-build-id br) id)
         (bo-fail! pb 'R9-self-branch "playbook cannot branch to itself" "target" id))]
      [(abort-to-handoff)
       (unless (symbol? (bo-branch-rule-posture br))
         (bo-fail! pb 'R9-missing-posture "abort-to-handoff requires #:posture symbol" "branch-index" bidx))]
      [else
       (bo-fail! pb 'R9-invalid-branch-action "unknown branch action-kind" "action" (bo-branch-rule-action-kind br))]))

  ;; Validate Handoff Spec (Rules 1, 2, 3, 6, 7, 9, 10, 11)
  (unless (bo-handoff-spec? handoff)
    (bo-fail! pb 'R10-invalid-handoff "expected bo-handoff-spec struct"))
  (define handoff-at (bo-handoff-spec-at-sexp handoff))
  (unless (valid-bo-handoff-at-sexp? handoff-at pb race)
    (bo-fail! pb 'R9-invalid-handoff-at
              "invalid #:handoff #:at expression"
              "at" handoff-at))

  ;; Rule 11: Reject unreachable trailing steps past #:handoff #:at
  (define (handoff-at-fires-on-prefix? expr p-counts c-bases max-sup)
    (define (num-var var)
      (case var
        [(workers)     (max 12 max-sup)]
        [(minerals)    500]
        [(gas)         500]
        [(supply-used) max-sup]
        [(supply-cap)  (min 200 (+ max-sup 16))]
        [(ready-bases) c-bases]
        [(total-bases) c-bases]
        [(elapsed-sec) 600.0]
        [else 0]))
    (match expr
      [#f #t]
      [#t #t]
      ['(natural-safe?) #t]
      ['(all-steps-started?) #f]
      ['(all-steps-done?) #f]
      [(list (or 'done? 'ready? 'started?) (? symbol? s))
       (prefix-has? p-counts s)]
      [(list 'time>= _t) #t]
      [(list op (? symbol? var) (? real? rhs))
       (define lhs (num-var var))
       (case op
         [(>=) (>= lhs rhs)]
         [(<=) (<= lhs rhs)]
         [(>)  (> lhs rhs)]
         [(<)  (< lhs rhs)]
         [(=)  (= lhs rhs)]
         [else #f])]
      [(cons 'and args)
       (for/and ([a (in-list args)])
         (handoff-at-fires-on-prefix? a p-counts c-bases max-sup))]
      [(cons 'or args)
       (for/or ([a (in-list args)])
         (handoff-at-fires-on-prefix? a p-counts c-bases max-sup))]
      [(list 'not sub)
       (not (handoff-at-fires-on-prefix? sub p-counts c-bases max-sup))]
      [_ #f]))

  (define total-step-count (length steps))
  (when (> total-step-count 0)
    (for ([snap (in-list step-prefix-snapshots)])
      (define snap-idx (vector-ref snap 0))
      (define snap-sym (vector-ref snap 1))
      (define snap-counts (vector-ref snap 2))
      (define snap-bases (vector-ref snap 3))
      (define snap-sup (vector-ref snap 4))
      (when (and (< snap-idx (sub1 total-step-count))
                 (handoff-at-fires-on-prefix? handoff-at snap-counts snap-bases snap-sup))
        (define unreachable-cnt (- (sub1 total-step-count) snap-idx))
        (bo-fail! pb 'R11-truncated-steps
                  (format "#:handoff #:at triggers after step #~a (~a), truncating ~a unreachable trailing step(s); use (all-steps-started?) or (all-steps-done?)"
                          snap-idx snap-sym unreachable-cnt)
                  "at" handoff-at
                  "trigger-step-index" snap-idx
                  "unreachable-step-count" unreachable-cnt))))

  (define post-tech (hash-copy prefix-counts))
  (define seen-tech-chain-unique-syms (mutable-seteq))
  (for ([tsym (in-list (bo-handoff-spec-tech-chain handoff))])
    (define tnode (require-race-tech-node tsym "#:handoff #:tech-chain"))
    (unless (memq (sc2-tech-node-kind tnode) '(build morph addon expand))
      (bo-fail! pb 'R3-invalid-tech-chain-kind
                (format "'~a' in #:tech-chain is '~a', expected structure/morph/addon"
                        tsym (sc2-tech-node-kind tnode))
                "symbol" tsym))
    (when (and (sc2-tech-node-unique? tnode) (set-member? seen-tech-chain-unique-syms tsym))
      (bo-fail! pb 'R6-duplicate-tech-chain
                (format "singleton '~a' in #:tech-chain appears multiple times in #:tech-chain" tsym)
                "symbol" tsym))
    (for ([p (in-list (sc2-tech-node-prereqs tnode))])
      (unless (prefix-has? post-tech p)
        (bo-fail! pb 'R3-missing-tech-chain-prereq
                  (format "'~a' in #:tech-chain is missing prerequisite '~a'" tsym p)
                  "symbol" tsym "missing-prereq" p)))
    (when (sc2-tech-node-unique? tnode)
      (set-add! seen-tech-chain-unique-syms tsym)
      (set-add! seen-unique-syms tsym))
    (if (sc2-tech-node-unique? tnode)
        (hash-set! post-tech tsym (max 1 (hash-ref post-tech tsym 0))) ; physics: 1 singleton tech structure
        (hash-update! post-tech tsym add1 0)))

  ;; Rule 10c + Rule 3 on #:comp
  (define comp (bo-handoff-spec-base-comp handoff))
  (when (or (not (hash? comp)) (zero? (hash-count comp)))
    (bo-fail! pb 'R10-empty-comp "#:handoff #:comp must be a non-empty unit weight table"))
  (define weight-sum
    (for/fold ([acc 0.0]) ([(usym w) (in-hash comp)])
      (define unode (require-race-tech-node usym "#:handoff #:comp"))
      (unless (or (memq (sc2-tech-node-kind unode) '(train morph))
                  (eq? usym 'nydus-worm))
        (bo-fail! pb 'R3-invalid-comp-unit
                  (format "'~a' in #:comp is not a trainable/morphable unit" usym)
                  "unit" usym))
      (when (memq usym '(drone scv probe overlord))
        (bo-fail! pb 'R10-worker-in-comp
                  (format "'~a' is an economy/supply unit and must not appear in combat #:comp" usym)
                  "unit" usym))
      (for ([p (in-list (sc2-tech-node-prereqs unode))])
        (unless (prefix-has? post-tech p)
          (bo-fail! pb 'R3-missing-comp-prereq
                    (format "unit '~a' in #:comp requires '~a', which is absent from #:steps and #:tech-chain"
                            usym p)
                    "unit" usym "missing-prereq" p)))
      (when (eq? (sc2-tech-node-kind unode) 'morph)
        (define msrc (sc2-tech-node-producer-slot unode))
        (define mnode (lookup-sc2-tech-node msrc))
        (when mnode
          (for ([mp (in-list (sc2-tech-node-prereqs mnode))])
            (unless (prefix-has? post-tech mp)
              (bo-fail! pb 'R3-missing-morph-comp-prereq
                        (format "morphed unit '~a' in #:comp requires parent '~a' prereq '~a'"
                                usym msrc mp)
                        "unit" usym "missing-prereq" mp)))))
      (unless (and (finite-real? w) (> w 0.0))
        (bo-fail! pb 'R10-invalid-comp-weight
                  (format "weight for '~a' in #:comp must be a finite real > 0.0" usym)
                  "unit" usym "weight" w))
      (+ acc (exact->inexact w))))
  (unless (<= (abs (- weight-sum 1.0)) 0.015)
    (bo-fail! pb 'R10-comp-weight-sum
              (format "#:handoff #:comp weights must sum to 1.0 (+/- 0.015), got ~a" weight-sum)
              "sum" weight-sum))

  ;; Rule 3 + Rule 6 + Rule 7 on #:upgrades
  (for ([upgsym (in-list (bo-handoff-spec-upgrade-chain handoff))])
    (define upgnode (require-race-tech-node upgsym "#:handoff #:upgrades"))
    (unless (eq? (sc2-tech-node-kind upgnode) 'research)
      (bo-fail! pb 'R3-not-an-upgrade
                (format "'~a' in #:upgrades has kind '~a', expected 'research"
                        upgsym (sc2-tech-node-kind upgnode))
                "symbol" upgsym))
    (when (set-member? seen-unique-syms upgsym)
      (bo-fail! pb 'R6-duplicate-upgrade
                (format "upgrade '~a' in #:upgrades duplicates #:steps or earlier #:upgrades" upgsym)
                "upgrade" upgsym))
    (for ([p (in-list (sc2-tech-node-prereqs upgnode))])
      (unless (prefix-has? post-tech p)
        (bo-fail! pb 'R3-missing-upgrade-prereq
                  (format "upgrade '~a' in #:upgrades requires '~a', which is absent from #:steps and #:tech-chain"
                          upgsym p)
                  "upgrade" upgsym "missing-prereq" p)))
    (set-add! seen-unique-syms upgsym)
    (set! ordered-research-syms (append ordered-research-syms (list upgsym))))

  ;; Rule 7: Upgrade level chain (level 2 requires level 1 earlier; level 3 requires level 2 earlier)
  (define seen-research-so-far (mutable-seteq))
  (for ([u (in-list ordered-research-syms)])
    (define prev-u (prev-upgrade-tier-sym u))
    (when (and prev-u (not (set-member? seen-research-so-far prev-u)))
      (bo-fail! pb 'R7-upgrade-tier-order
                (format "upgrade '~a' ordered before prerequisite tier '~a'" u prev-u)
                "upgrade" u "missing-prior-tier" prev-u))
    (set-add! seen-research-so-far u))

  ;; Validate optional Cheese Metadata
  (when cmeta
    (unless (bo-cheese-meta? cmeta)
      (bo-fail! pb 'R1-invalid-cheese-meta "expected bo-cheese-meta struct"))
    (for ([pbldg (in-list (bo-cheese-meta-proxy-buildings cmeta))])
      (require-race-tech-node pbldg "#:cheese #:proxy-buildings"))
    (define ht (bo-cheese-meta-hit-trigger cmeta))
    (when (hash? ht)
      (define ku (hash-ref ht 'key-unit-req #f))
      (define kup (hash-ref ht 'key-upgrade-req #f))
      (when ku (require-race-tech-node ku "#:cheese hit-trigger unit"))
      (when kup (require-race-tech-node kup "#:cheese hit-trigger upgrade"))))

  pb)

;; -----------------------------------------------------------------------------
;; 5. Whole-Registry Branch Resolution & Acyclicity Validator (Rule 9)
;; -----------------------------------------------------------------------------

(define (validate-bo-registry-dag! playbooks-by-id)
  (for ([(id pb) (in-hash playbooks-by-id)])
    (define race (bo-playbook-race pb))
    (for ([br (in-list (bo-playbook-branches pb))]
          #:when (eq? (bo-branch-rule-action-kind br) 'switch-playbook))
      (define tid (bo-branch-rule-target-build-id br))
      (define target-pb (hash-ref playbooks-by-id tid #f))
      (unless target-pb
        (bo-fail! pb 'R9-unresolved-branch-target
                  (format "branch target '~a' does not exist in builds/registry.rkt" tid)
                  "target" tid))
      (unless (eq? (bo-playbook-race target-pb) race)
        (bo-fail! pb 'R9-cross-race-branch
                  (format "playbook '~a' (~a) cannot branch to '~a' (~a)"
                          id race tid (bo-playbook-race target-pb))
                  "target" tid)))
    (define cm (bo-playbook-cheese-meta pb))
    (when (and cm (bo-cheese-meta-followup-build-id cm))
      (define fid (bo-cheese-meta-followup-build-id cm))
      (define fpb (hash-ref playbooks-by-id fid #f))
      (unless fpb
        (bo-fail! pb 'R9-unresolved-followup
                  (format "cheese followup '~a' does not exist in builds/registry.rkt" fid)
                  "followup" fid))
      (unless (eq? (bo-playbook-race fpb) race)
        (bo-fail! pb 'R9-cross-race-followup
                  (format "cheese '~a' (~a) cannot follow up into '~a' (~a)"
                          id race fid (bo-playbook-race fpb))
                  "followup" fid))))

  ;; DFS cycle check across switch-playbook + followup-build-id edges
  (define state-ht (make-hasheq)) ; 'visiting | 'visited
  (define (dfs! u path)
    (case (hash-ref state-ht u 'unvisited)
      [(visited) (void)]
      [(visiting)
       (raise-arguments-error 'validate-bo-registry-dag!
                              "[R9-branch-cycle] cycle detected in playbook branch/followup graph"
                              "cycle" (reverse (cons u path)))]
      [else
       (hash-set! state-ht u 'visiting)
       (define pb (hash-ref playbooks-by-id u))
       (define branch-targets
         (for/list ([br (in-list (bo-playbook-branches pb))]
                    #:when (eq? (bo-branch-rule-action-kind br) 'switch-playbook))
           (bo-branch-rule-target-build-id br)))
       (define cm (bo-playbook-cheese-meta pb))
       (define all-targets
         (if (and cm (bo-cheese-meta-followup-build-id cm))
             (cons (bo-cheese-meta-followup-build-id cm) branch-targets)
             branch-targets))
       (for ([v (in-list all-targets)])
         (dfs! v (cons u path)))
       (hash-set! state-ht u 'visited)]))

  (for ([id (in-hash-keys playbooks-by-id)])
    (dfs! id '()))
  #t)
