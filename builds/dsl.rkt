#lang racket/base

;; =============================================================================
;; Layer 1 Human-Friendly Build-Order DSL & S-Exp Compiler (`builds/dsl.rkt`)
;;
;; Compiles concise 15-to-25-line declarative `(define-build ...)` definitions
;; (and external `(build ...)` `.sexp` files) into immutable `bo-playbook`
;; structs, running full 10-rule `validate-bo-playbook!` validation on load.
;; =============================================================================

(require racket/list
         racket/match
         racket/math
         racket/string
         "../lib/sc2-types.rkt"
         "../lib/sc2-tech-graph.rkt"
         "schema.rkt"
         "validator.rkt")

(provide define-build
         compile-build-sexp
         load-build-sexp-file
         parse-bo-time-literal)

;; -----------------------------------------------------------------------------
;; 1. Shorthand Milestone & Time Literal Parsers
;; -----------------------------------------------------------------------------

(define MILESTONE-ALIASES
  (hasheq 'pool          'spawning-pool
          'rax           'barracks
          'fac           'factory
          'starport      'starport
          'cyber         'cybernetics-core
          'stargate      'stargate
          'robo          'robotics-facility
          'robo-bay      'robotics-bay
          'twilight      'twilight-council
          'templar       'templar-archive
          'dark-shrine   'dark-shrine
          'fleet-beacon  'fleet-beacon
          'forge         'forge
          'ebay          'engineering-bay
          'armory        'armory
          'lair          'lair
          'hive          'hive
          'spire         'spire
          'roach-warren  'roach-warren
          'baneling-nest 'baneling-nest
          'hydra-den     'hydralisk-den
          'lurker-den    'lurker-den
          'nydus         'nydus-network))

(define (resolve-milestone-alias sym)
  (hash-ref MILESTONE-ALIASES sym sym))

(define (parse-bo-time-literal v)
  (cond
    [(and (real? v) (not (nan? v)) (not (infinite? v)) (>= v 0))
     (exact->inexact v)]
    [(or (symbol? v) (string? v))
     (define s (if (symbol? v) (symbol->string v) (string-trim v)))
     (cond
       [(regexp-match #rx"^([0-9]+):([0-5][0-9])$" s)
        => (lambda (m)
             (+ (* 60.0 (string->number (cadr m)))
                (exact->inexact (string->number (caddr m)))))]
       [(string->number s)
        => (lambda (n)
             (and (real? n) (>= n 0) (exact->inexact n)))]
       [else #f])]
    [else #f]))

(define (parse-step-trigger raw-trig guard-sexp build-id step-idx)
  (cond
    [(exact-integer? raw-trig)
     (bo-trigger 'supply raw-trig #f guard-sexp)]
    [(symbol? raw-trig)
     (define s (symbol->string raw-trig))
     (cond
       [(not (string-prefix? s "@"))
        (raise-arguments-error 'compile-build-sexp
                               "step trigger symbol must start with '@' (e.g. @pool, @gas>=100, @time>=3:50) or be an integer supply"
                               "build" build-id "step-index" step-idx "trigger" raw-trig)]
       [(regexp-match #rx"^@gas>=([0-9]+(?:\\.[0-9]+)?)$" s)
        => (lambda (m)
             (bo-trigger 'gas-at-least (exact->inexact (string->number (cadr m))) #f guard-sexp))]
       [(regexp-match #rx"^@min>=([0-9]+(?:\\.[0-9]+)?)$" s)
        => (lambda (m)
             (bo-trigger 'min-at-least (exact->inexact (string->number (cadr m))) #f guard-sexp))]
       [(regexp-match #rx"^@time>=(.+)$" s)
        => (lambda (m)
             (define tsec (parse-bo-time-literal (cadr m)))
             (unless tsec
               (raise-arguments-error 'compile-build-sexp
                                      "invalid @time>= literal (expected MM:SS or seconds)"
                                      "build" build-id "step-index" step-idx "trigger" raw-trig))
             (bo-trigger 'time-at-least tsec #f guard-sexp))]
       [(regexp-match #rx"^@started:(.+)$" s)
        => (lambda (m)
             (define msym (resolve-milestone-alias (string->symbol (cadr m))))
             (bo-trigger 'milestone-started 0.0 msym guard-sexp))]
       [else
        (define msym (resolve-milestone-alias (string->symbol (substring s 1))))
        (bo-trigger 'milestone-ready 0.0 msym guard-sexp)])]
    [else
     (raise-arguments-error 'compile-build-sexp
                            "invalid step trigger"
                            "build" build-id "step-index" step-idx "trigger" raw-trig)]))

;; -----------------------------------------------------------------------------
;; 2. Keyword Property List Parser Helpers
;; -----------------------------------------------------------------------------

(define (parse-plist kws build-id ctx)
  (define ht (make-hash))
  (let loop ([rem kws])
    (cond
      [(null? rem) ht]
      [(or (not (pair? rem))
           (not (keyword? (car rem)))
           (null? (cdr rem)))
       (raise-arguments-error 'compile-build-sexp
                              (format "malformed keyword arguments in ~a" ctx)
                              "build" build-id "remaining" rem)]
      [else
       (hash-set! ht (car rem) (cadr rem))
       (loop (cddr rem))])))

(define (matchup->race m-sym build-id)
  (case m-sym
    [(ZvZ ZvT ZvP) 'Zerg]
    [(TvZ TvT TvP) 'Terran]
    [(PvZ PvT PvP) 'Protoss]
    [else
     (raise-arguments-error 'compile-build-sexp
                            "invalid #:matchup (expected ZvZ, ZvT, ZvP, TvZ, TvT, TvP, PvZ, PvT, or PvP)"
                            "build" build-id "matchup" m-sym)]))

;; -----------------------------------------------------------------------------
;; 3. Step, Energy, Branch, Handoff, and Cheese Section Compilers
;; -----------------------------------------------------------------------------

(define (compile-steps raw-steps race build-id)
  (unless (list? raw-steps)
    (raise-arguments-error 'compile-build-sexp "#:steps must be a list of step forms" "build" build-id))
  (define th-sym (case race [(Zerg) 'hatchery] [(Terran) 'command-center] [else 'nexus]))
  (define w-sym  (case race [(Zerg) 'drone]    [(Terran) 'scv]            [else 'probe]))

  ;; Track cumulative counts during compilation so incremental steps (`[16 gateway]`,
  ;; `[48 gateway +2]`) compile into exact stateless cumulative `target-count` integers.
  (define cum-counts (make-hasheq))
  (hash-set! cum-counts th-sym 1)
  (hash-set! cum-counts w-sym 12)
  (when (eq? race 'Zerg)
    (hash-set! cum-counts 'overlord 1))

  (define raw-compiled
    (for/list ([form (in-list raw-steps)]
               [idx (in-naturals 0)])
      (unless (and (list? form) (>= (length form) 2))
        (raise-arguments-error 'compile-build-sexp
                               "each step must be [TRIGGER ITEM ...]"
                               "build" build-id "step-index" idx "step" form))
      (define raw-trig (first form))
      (define raw-item (second form))
      (unless (symbol? raw-item)
        (raise-arguments-error 'compile-build-sexp
                               "step item must be a symbol"
                               "build" build-id "step-index" idx "item" raw-item))

      (define rest-tokens (cddr form))
      (define-values (pos-count kw-tokens)
        (if (and (pair? rest-tokens) (not (keyword? (car rest-tokens))))
            (values (car rest-tokens) (cdr rest-tokens))
            (values #f rest-tokens)))
      (when (and pos-count (not (exact-integer? pos-count)))
        (raise-arguments-error 'compile-build-sexp
                               "positional step count must be an exact integer (or use #:total N)"
                               "build" build-id "step-index" idx "count" pos-count))

      (define kw-ht (parse-plist kw-tokens build-id (format "step #~a" idx)))
      (define guard-sexp (hash-ref kw-ht '#:when #f))
      (define trig (parse-step-trigger raw-trig guard-sexp build-id idx))

      (define expand-alias? (eq? raw-item 'expand))
      (define target-sym (if expand-alias? th-sym raw-item))
      (define node (lookup-sc2-tech-node target-sym))
      (define kind
        (cond
          [expand-alias? 'expand]
          [node (sc2-tech-node-kind node)]
          [else 'build])) ; unknown symbol preserved for validator R1 Levenshtein error
      (define unique? (and node (sc2-tech-node-unique? node)))
      (define prev-cnt (hash-ref cum-counts target-sym 0))

      (define total-kw (hash-ref kw-ht '#:total #f))
      (define add-kw   (hash-ref kw-ht '#:add #f))
      (when (and total-kw add-kw)
        (raise-arguments-error 'compile-build-sexp
                               "step cannot specify both #:total and #:add"
                               "build" build-id "step-index" idx))

      (define target-count
        (cond
          [total-kw
           (unless (exact-positive-integer? total-kw)
             (raise-arguments-error 'compile-build-sexp "#:total must be a positive integer"
                                    "build" build-id "step-index" idx "total" total-kw))
           total-kw]
          [add-kw
           (unless (exact-positive-integer? add-kw)
             (raise-arguments-error 'compile-build-sexp "#:add must be a positive integer"
                                    "build" build-id "step-index" idx "add" add-kw))
           (+ prev-cnt add-kw)]
          [pos-count
           (cond
             ;; Singleton/research with explicit count passes straight through so validator R6 checks `= 1`
             [unique? pos-count]
             ;; Train / unit-morph: bare integer N is cumulative opening unit count
             ;; (except 'overlord where +N or cumulative N > prev-cnt works naturally)
             [(or (eq? kind 'train)
                  (and (eq? kind 'morph)
                       (not (memq target-sym '(orbital-command planetary-fortress lair hive greater-spire)))))
              pos-count]
             ;; Multi-instance build / expand / addon / townhall-morph: `+K` (read by Racket as K) adds K!
             [else
              (+ prev-cnt pos-count)])]
          [else
           (if unique? 1 (add1 prev-cnt))]))

      (hash-set! cum-counts target-sym (max prev-cnt target-count))

      (define default-basis
        (if (and (or (eq? kind 'train)
                     (and (eq? kind 'morph)
                          (not (memq target-sym '(orbital-command planetary-fortress lair hive greater-spire)))))
                 (not (memq target-sym '(overlord queen))))
            'produced-or-retire
            'live-or-in-progress))
      (define count-basis (hash-ref kw-ht '#:basis default-basis))

      (define chrono? (not (not (hash-ref kw-ht '#:chrono #f))))
      (define pull-gas (hash-ref kw-ht '#:pull-off-gas 0))
      (unless (exact-nonnegative-integer? pull-gas)
        (raise-arguments-error 'compile-build-sexp "#:pull-off-gas must be a non-negative integer"
                               "build" build-id "step-index" idx "pull-off-gas" pull-gas))
      (define resat-gas? (not (not (hash-ref kw-ht '#:resaturate-gas #f))))
      (define placement (hash-ref kw-ht '#:placement 'auto))
      (define swap-addon (hash-ref kw-ht '#:swap-addon #f))
      (define explicit-parallel (hash-ref kw-ht '#:parallel 'unset))

      (list idx kind target-sym target-count count-basis trig
            (if node (sc2-tech-node-prereqs node) '())
            (if node (sc2-tech-node-producer-slot node) 'worker)
            chrono? pull-gas resat-gas? placement swap-addon explicit-parallel)))

  ;; Finalize `parallel?`: infer `#t` on adjacent identical `@milestone` triggers using disjoint producer slots
  (define vec (list->vector raw-compiled))
  (define n (vector-length vec))
  (for/list ([i (in-range n)])
    (match-define (list idx kind tsym tcnt basis trig prereqs pslot
                        chrono? pull-gas resat-gas? placement swap-addon exp-par)
      (vector-ref vec i))
    (define inferred-par?
      (cond
        [(boolean? exp-par) exp-par]
        [(< (add1 i) n)
         (define nxt (vector-ref vec (add1 i)))
         (define nxt-trig (list-ref nxt 5))
         (define nxt-pslot (list-ref nxt 7))
         (and (eq? (bo-trigger-kind trig) 'milestone-ready)
              (eq? (bo-trigger-kind nxt-trig) 'milestone-ready)
              (eq? (bo-trigger-milestone-sym trig) (bo-trigger-milestone-sym nxt-trig))
              (not (eq? pslot nxt-pslot)))]
        [else #f]))
    (bo-step idx kind tsym tcnt basis trig prereqs pslot
             (bo-directives chrono? pull-gas resat-gas? placement swap-addon inferred-par?))))

(define (compile-energy raw-energy build-id)
  (cond
    [(or (not raw-energy) (null? raw-energy))
     (bo-energy-hints '() #t 'hold-one-scan-on-cloak-risk 225.0 'inject-first-then-creep)]
    [(list? raw-energy)
     (define kw-ht (parse-plist raw-energy build-id "#:energy"))
     (define chrono-targets (hash-ref kw-ht '#:chrono-targets '()))
     (define recall-res? (not (not (hash-ref kw-ht '#:recall-reserve-under-attack? #t))))
     (define mule-pol (hash-ref kw-ht '#:mule-policy 'hold-one-scan-on-cloak-risk))
     (define scan-sec-raw (hash-ref kw-ht '#:scan-reserve-sec 225.0))
     (define scan-sec (or (parse-bo-time-literal scan-sec-raw) 225.0))
     (define queen-pol (hash-ref kw-ht '#:queen-policy 'inject-first-then-creep))
     (bo-energy-hints chrono-targets recall-res? mule-pol scan-sec queen-pol)]
    [else
     (raise-arguments-error 'compile-build-sexp "#:energy must be a keyword plist" "build" build-id)]))

(define (compile-branches raw-branches build-id)
  (unless (list? raw-branches)
    (raise-arguments-error 'compile-build-sexp "#:branches must be a list of branch clauses" "build" build-id))
  (for/list ([clause (in-list raw-branches)]
             [bidx (in-naturals 0)])
    (match clause
      [(list pred '-> (list 'abort-to-handoff '#:posture (? symbol? posture)))
       (bo-branch-rule pred 'abort-to-handoff #f posture)]
      [(list pred '-> (? symbol? target-id))
       (bo-branch-rule pred 'switch-playbook target-id #f)]
      [_
       (raise-arguments-error 'compile-build-sexp
                              "branch clause must be [PRED -> TARGET-ID] or [PRED -> (abort-to-handoff #:posture POSTURE)]"
                              "build" build-id "branch-index" bidx "clause" clause)])))

(define (compile-handoff raw-handoff build-id)
  (unless (and (list? raw-handoff) (pair? raw-handoff))
    (raise-arguments-error 'compile-build-sexp "#:handoff is required and must be a keyword plist" "build" build-id))
  (define kw-ht (parse-plist raw-handoff build-id "#:handoff"))
  (define at-sexp (hash-ref kw-ht '#:at '(all-steps-started?)))
  (define raw-comp (hash-ref kw-ht '#:comp #f))
  (unless (and (list? raw-comp) (pair? raw-comp))
    (raise-arguments-error 'compile-build-sexp "#:handoff requires non-empty #:comp ([unit weight] ...)" "build" build-id))
  (define comp-ht
    (for/fold ([h (hasheq)]) ([entry (in-list raw-comp)])
      (match entry
        [(list (? symbol? u) (? real? w))
         (hash-set h u (exact->inexact w))]
        [_
         (raise-arguments-error 'compile-build-sexp
                                "#:comp entry must be [unit-sym weight]"
                                "build" build-id "entry" entry)])))
  (define tech-chain (hash-ref kw-ht '#:tech-chain '()))
  (define upgrades   (hash-ref kw-ht '#:upgrades '()))
  (define wcap       (hash-ref kw-ht '#:worker-cap #f))
  (define rel-raw    (hash-ref kw-ht '#:release-at 0.0))
  (define rel-sec    (or (parse-bo-time-literal rel-raw) 0.0))
  (define max-bases  (hash-ref kw-ht '#:max-bases #f))
  (bo-handoff-spec at-sexp comp-ht tech-chain upgrades wcap rel-sec max-bases))

(define (compile-cheese raw-cheese build-id)
  (and raw-cheese
       (let* ([kw-ht (parse-plist raw-cheese build-id "#:cheese")]
              [wcap (hash-ref kw-ht '#:worker-cap 22)]
              [mbases (hash-ref kw-ht '#:max-bases 1)]
              [pkind (hash-ref kw-ht '#:proxy-kind 'none)]
              [pdisp (or (parse-bo-time-literal (hash-ref kw-ht '#:proxy-dispatch-sec 0.0)) 0.0)]
              [pwcnt (hash-ref kw-ht '#:proxy-workers 0)]
              [pbldgs (hash-ref kw-ht '#:proxy-buildings '())]
              [raw-hit (hash-ref kw-ht '#:hit-trigger '())]
              [hit-kw (parse-plist raw-hit build-id "#:hit-trigger")]
              [hit-ht (hasheq 'min-combat-supply (hash-ref hit-kw '#:min-combat-supply 6)
                              'min-sec (or (parse-bo-time-literal (hash-ref hit-kw '#:min-sec 150.0)) 150.0)
                              'key-unit-req (hash-ref hit-kw '#:unit #f)
                              'key-upgrade-req (hash-ref hit-kw '#:upgrade #f))]
              [pull-w (hash-ref kw-ht '#:pull-workers 0)]
              [fb-sec (or (parse-bo-time-literal (hash-ref kw-ht '#:fallback-sec 390.0)) 390.0)]
              [followup (hash-ref kw-ht '#:followup #f)])
         (bo-cheese-meta wcap mbases pkind pdisp pwcnt pbldgs hit-ht pull-w fb-sec followup))))

;; -----------------------------------------------------------------------------
;; 4. Public S-Exp Compiler, File Loader, & `define-build` Macro
;; -----------------------------------------------------------------------------

(define (compile-build-sexp sexp)
  (match sexp
    [(list 'build (? symbol? raw-id) body ...)
     (define kw-ht (parse-plist body raw-id "top-level build"))
     (define eff-id (hash-ref kw-ht '#:id raw-id))
     (define matchup (hash-ref kw-ht '#:matchup #f))
     (unless (symbol? matchup)
       (raise-arguments-error 'compile-build-sexp "missing required #:matchup" "build" eff-id))
     (define race (hash-ref kw-ht '#:race (matchup->race matchup eff-id)))
     (define archetype (hash-ref kw-ht '#:archetype 'macro-3base))
     (define summary (hash-ref kw-ht '#:summary ""))
     (define name (hash-ref kw-ht '#:name (symbol->string eff-id)))
     (define steps (compile-steps (hash-ref kw-ht '#:steps '()) race eff-id))
     (define energy (compile-energy (hash-ref kw-ht '#:energy #f) eff-id))
     (define branches (compile-branches (hash-ref kw-ht '#:branches '()) eff-id))
     (define handoff (compile-handoff (hash-ref kw-ht '#:handoff #f) eff-id))
     (define cheese-meta (compile-cheese (hash-ref kw-ht '#:cheese #f) eff-id))
     (define pb
       (bo-playbook eff-id matchup race name archetype summary steps energy branches handoff cheese-meta))
     (validate-bo-playbook! pb)]
    [_
     (raise-arguments-error 'compile-build-sexp
                            "expected (build <id> #:matchup <Matchup> ...)"
                            "sexp" sexp)]))

(define (load-build-sexp-file path)
  (define datum (call-with-input-file path read))
  (when (eof-object? datum)
    (raise-arguments-error 'load-build-sexp-file "empty build file" "path" path))
  (compile-build-sexp datum))

(define-syntax-rule (define-build build-id body ...)
  (define build-id
    (compile-build-sexp '(build build-id body ...))))
