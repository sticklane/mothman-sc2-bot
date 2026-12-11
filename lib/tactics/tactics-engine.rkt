#lang racket/base

;; =============================================================================
;; `lib/tactics/tactics-engine.rkt`
;; Clean-Sheet Layer 3/4 Squad & Combat Simulation Engine Top-Level Entry Point
;;
;; Orchestrates:
;;   1. Single-owner squad partition & Schmitt-trigger FSM (`squad-registry.rkt`)
;;   2. 16-step physics combat simulation (`combat-sim.rkt`)
;;   3. Camera-coupled squad abilities & cohort micro (`squad-abilities.rkt`, `squad-micro.rkt`)
;;   4. Hard runtime disjointness & fair-play invariants (`assert-disjoint-squad-commands!`)
;; =============================================================================

(require racket/flonum
         racket/list
         racket/set
         "../neural/goal-cortex.rkt"
         "../perception/frame-perception.rkt"
         "tactics-types.rkt"
         "combat-sim.rkt"
         "squad-registry.rkt"
         "squad-abilities.rkt"
         "squad-micro.rkt"
         "order-ledger.rkt")

(provide
 (all-from-out "tactics-types.rkt")
 (struct-out tactics-engine-state)
 make-tactics-engine-state
 reset-tactics-engine-state!
 assert-squads-pairwise-disjoint!
 assert-disjoint-squad-commands!
 record-batches-in-order-ledger!
 step-tactics-engine!)

;; -----------------------------------------------------------------------------
;; 1. Per-Instance Engine State (Zero Module-Global Mutable State)
;; -----------------------------------------------------------------------------

(struct tactics-engine-state
  (registry
   ability-state)
  #:mutable
  #:transparent)

;; Weak per-instance membership & CG-sync cache (preserves 2-field struct ABI)
(define engine-membership-cache-ht (make-weak-hasheq))
(define engine-registry-step-cache-ht (make-weak-hasheq))

(define (unit-rec-identical? u1 u2)
  (or (eq? u1 u2)
      (and (hash? u1) (hash? u2)
           (equal? (hash-ref u1 'id #f) (hash-ref u2 'id #f))
           (equal? (hash-ref u1 'x #f) (hash-ref u2 'x #f))
           (equal? (hash-ref u1 'y #f) (hash-ref u2 'y #f))
           (equal? (hash-ref u1 'hp #f) (hash-ref u2 'hp #f))
           (equal? (hash-ref u1 'shield #f) (hash-ref u2 'shield #f))
           (equal? (hash-ref u1 'energy #f) (hash-ref u2 'energy #f))
           (equal? (hash-ref u1 'order-ability-id #f) (hash-ref u2 'order-ability-id #f))
           (equal? (hash-ref u1 'build-progress #f) (hash-ref u2 'build-progress #f))
           (equal? (hash-ref u1 'cargo-space-taken #f) (hash-ref u2 'cargo-space-taken #f)))))

(define (unit-list-identical? l1 l2)
  (or (eq? l1 l2)
      (and (pair? l1) (pair? l2)
           (unit-rec-identical? (car l1) (car l2))
           (unit-list-identical? (cdr l1) (cdr l2)))
      (and (null? l1) (null? l2))))

(define (fp-registry-inputs-identical? fp1 fp2)
  (or (eq? fp1 fp2)
      (and (= (spatial-grid-count (frame-perception-ally-all-grid fp1))
              (spatial-grid-count (frame-perception-ally-all-grid fp2)))
           (= (spatial-grid-count (frame-perception-enemy-all-grid fp1))
              (spatial-grid-count (frame-perception-enemy-all-grid fp2)))
           (unit-list-identical? (frame-perception-ally-combat-units fp1)
                                 (frame-perception-ally-combat-units fp2))
           (unit-list-identical? (frame-perception-ally-transports fp1)
                                 (frame-perception-ally-transports fp2))
           (unit-list-identical? (frame-perception-ally-detectors fp1)
                                 (frame-perception-ally-detectors fp2))
           (unit-list-identical? (frame-perception-ally-queens fp1)
                                 (frame-perception-ally-queens fp2))
           (unit-list-identical? (frame-perception-ally-ths fp1)
                                 (frame-perception-ally-ths fp2))
           (unit-list-identical? (frame-perception-ally-in-prog-bldgs fp1)
                                 (frame-perception-ally-in-prog-bldgs fp2))
           (unit-list-identical? (frame-perception-enemy-combat-units fp1)
                                 (frame-perception-enemy-combat-units fp2))
           (unit-list-identical? (frame-perception-enemy-workers fp1)
                                 (frame-perception-enemy-workers fp2))
           (unit-list-identical? (frame-perception-enemy-ths fp1)
                                 (frame-perception-enemy-ths fp2)))))

(define (flvec-within-tol? v1 v2 tol)
  (or (eq? v1 v2)
      (and (flvector? v1) (flvector? v2)
           (= (flvector-length v1) (flvector-length v2))
           (for/and ([i (in-range (flvector-length v1))])
             (fl<= (flabs (fl- (flvector-ref v1 i) (flvector-ref v2 i))) tol)))))

(define (goal-directive-tactical-memo-compatible? gd1 gd2)
  (or (eq? gd1 gd2)
      (and (goal-directive? gd1) (goal-directive? gd2)
           (flvec-within-tol? (goal-directive-posture-simplex gd1)
                              (goal-directive-posture-simplex gd2)
                              0.02) ; governor-param: <=2% posture simplex sub-second clock-drift tolerance
           (flvec-within-tol? (goal-directive-iql-tactical-advantages gd1)
                              (goal-directive-iql-tactical-advantages gd2)
                              0.02)))) ; governor-param: <=0.02 Twin-IQL advantage sub-second clock-drift tolerance

(define (make-tactics-engine-state)
  (tactics-engine-state
   (make-squad-registry)
   (make-squad-ability-state)))

(define (reset-tactics-engine-state! st)
  (hash-remove! engine-membership-cache-ht st)
  (hash-remove! engine-registry-step-cache-ht st)
  (reset-squad-registry! (tactics-engine-state-registry st))
  (reset-squad-ability-state! (tactics-engine-state-ability-state st)))

;; -----------------------------------------------------------------------------
;; 2. Hard Runtime Invariant Gates (`assert-squads-pairwise-disjoint!` & Commands)
;; -----------------------------------------------------------------------------

(define (assert-squads-pairwise-disjoint! reg squad-views)
  (define seen (make-hasheqv))
  (for ([sv (in-list squad-views)])
    (define sid (squad-view-id sv))
    (for ([t (in-list (squad-view-unit-tags sv))])
      (when (hash-has-key? seen t)
        (error 'assert-squads-pairwise-disjoint!
               "unit tag ~a appears in both ~a and ~a"
               t (hash-ref seen t) sid))
      (when reg
        (define owner (squad-registry-owner-of reg t))
        (when (and owner (not (eq? owner sid)))
          (error 'assert-squads-pairwise-disjoint!
                 "unit tag ~a owned by ~a in registry but listed in ~a"
                 t owner sid)))
      (hash-set! seen t sid)))
  #t)

(define (assert-disjoint-squad-commands! reg batches)
  (cond
    [(null? batches) #t]
    [else
     (define acted-tags (make-hasheqv))
     (for ([b (in-list batches)])
    (unless (tactical-command-batch? b)
      (error 'assert-disjoint-squad-commands! "expected tactical-command-batch, got ~v" b))
    (define sid (tactical-command-batch-squad-id b))
    (define tags (tactical-command-batch-unit-tags b))
    (when (null? tags)
      (error 'assert-disjoint-squad-commands!
             "empty unit-tags in batch for squad ~a" sid))
    ;; Off-screen fair-play invariant: only coarse move/attack-pos or global no-target toggle allowed off-camera
    (unless (tactical-command-batch-requires-viewport? b)
      (unless (or (and (memq (tactical-command-batch-kind b) '(batch-attack-pos batch-move))
                       (zero? (tactical-command-batch-target-tag b)))
                  (eq? (tactical-command-batch-kind b) 'batch-ability-no-target))
        (error 'assert-disjoint-squad-commands!
               "illegal off-screen targeted command ~a in squad ~a"
               (tactical-command-batch-kind b) sid)))
    ;; Archon pair invariant: ability 'archon-warp must carry exact 2 tags
    (when (eq? (tactical-command-batch-ability-sym b) 'archon-warp)
      (unless (= (length tags) 2)
        (error 'assert-disjoint-squad-commands!
               "archon-warp requires exact 2 Templar tags, got ~a" (length tags))))
    ;; Single-owner & zero same-tick duplicate tag invariant
    (for ([t (in-list tags)])
      (unless (exact-positive-integer? t)
        (error 'assert-disjoint-squad-commands! "invalid unit tag ~v" t))
      (when reg
        (define owner (squad-registry-owner-of reg t))
        (when (and owner (not (eq? owner sid)))
          (error 'assert-disjoint-squad-commands!
                 "squad ~a emitted command for tag ~a owned by ~a"
                 sid t owner)))
      (when (hash-has-key? acted-tags t)
        (error 'assert-disjoint-squad-commands!
               "duplicate same-tick command for unit tag ~a (~a vs ~a)"
               t (hash-ref acted-tags t) sid))
      (hash-set! acted-tags t sid)))
     #t]))

;; -----------------------------------------------------------------------------
;; 3. Control-Group Sync & Order-Ledger Recording
;; -----------------------------------------------------------------------------

(define (build-control-group-sync squad-views budget)
  (define cg-map (fairplay-tactical-budget-assigned-control-groups budget))
  (for/fold ([out (hasheqv)]) ([sv (in-list squad-views)])
    (define sid (squad-view-id sv))
    (define cg-slot (and (hash? cg-map) (hash-ref cg-map sid #f)))
    (if (and (exact-nonnegative-integer? cg-slot) (<= cg-slot 9))
        (hash-set out cg-slot (squad-view-unit-tags sv))
        out)))

(define (batch-primary-ability-id b)
  (define ab (tactical-command-batch-ability-sym b))
  (case (tactical-command-batch-kind b)
    [(batch-move) (if (eq? ab 'patrol) 17 16)] ; physics: SC2 17 PATROL, 16 MOVE
    [(batch-attack-pos batch-attack-unit) 23]  ; physics: SC2 23 ATTACK
    [(batch-hold) 18]                          ; physics: SC2 18 HOLD_POSITION
    [else #f]))

(define (sig-collection-contains? coll key)
  (cond
    [(hash? coll) (hash-has-key? coll key)]
    [(set? coll) (set-member? coll key)]
    [(generic-set? coll) (set-member? coll key)]
    [else #f]))

(define (record-batches-in-order-ledger! oledger batches frame
                                         #:emitted-sigs [emitted-sigs #f]
                                         #:emitted-actor-tags [emitted-actor-tags #f])
  (when (in-progress-order-ledger? oledger)
    (for ([b (in-list batches)])
      (define kind
        (case (tactical-command-batch-kind b)
          [(batch-move) 'move]
          [(batch-attack-pos) 'attack-pos]
          [(batch-attack-unit) 'attack-unit]
          [(batch-hold) 'hold-position]
          [else 'cast-spell]))
      (define ab (tactical-command-batch-ability-sym b))
      (define ab-id (batch-primary-ability-id b))
      (define tt (tactical-command-batch-target-tag b))
      (define tx (tactical-command-batch-target-x b))
      (define ty (tactical-command-batch-target-y b))
      (for ([uid (in-list (tactical-command-batch-unit-tags b))])
        (define admitted?
          (cond
            [(procedure? emitted-sigs)
             (emitted-sigs uid b)]
            [emitted-sigs
             (or (and ab-id (sig-collection-contains? emitted-sigs (cons uid ab-id)))
                 (sig-collection-contains? emitted-sigs (cons uid ab))
                 (and emitted-actor-tags (sig-collection-contains? emitted-actor-tags uid)))]
            [emitted-actor-tags
             (sig-collection-contains? emitted-actor-tags uid)]
            [else #t]))
        (when admitted?
          (order-ledger-record-issued! oledger uid kind ab
                                       #:target-id tt
                                       #:target-x tx
                                       #:target-y ty
                                       #:frame frame))))))

;; Keep combat-sim export linked for re-use in callers.
(define _sim-ref simulate-squad-engagement)
(void _sim-ref)

;; -----------------------------------------------------------------------------
;; 4. Single Deterministic Step Entry Point
;; -----------------------------------------------------------------------------

(define (step-tactics-engine! state fp owm [intent-arg #f] [budget-arg #f] [oledger #f]
                              #:ally-upgrades [ally-upgrades '()]
                              #:effects [effects '()]
                              #:chokes [chokes '()]
                              #:goal-directive [goal-directive #f]
                              #:commit-ledger? [commit-ledger? #f])
  (define st (or state (make-tactics-engine-state)))
  (define frame (if (frame-perception? fp) (frame-perception-frame fp) 0))
  (define intent (or intent-arg (make-default-macro-tactical-intent)))
  (define raw-budget (or budget-arg (make-default-fairplay-tactical-budget #:frame frame)))
  (define prev-b-frame (fairplay-tactical-budget-frame raw-budget))
  (define eff-fixated?
    (or (fairplay-tactical-budget-camera-fixated? raw-budget)
        (and (> prev-b-frame 0) (>= (- frame prev-b-frame) 4)))) ; physics: 4-loop post-saccade visual fixation window
  (define eff-max-on
    (if (and eff-fixated? (zero? (fairplay-tactical-budget-max-onscreen-batches raw-budget)))
        4 ; governor-param: restore standard 4-batch screen allowance once 4f visual fixation completes
        (fairplay-tactical-budget-max-onscreen-batches raw-budget)))
  (define budget
    (if (and (frame-perception? fp)
             (or (not (= prev-b-frame frame))
                 (not (eq? (fairplay-tactical-budget-camera-fixated? raw-budget) eff-fixated?))
                 (not (= (fairplay-tactical-budget-max-onscreen-batches raw-budget) eff-max-on))))
        (struct-copy fairplay-tactical-budget raw-budget
                     [frame frame]
                     [camera-fixated? eff-fixated?]
                     [max-onscreen-batches eff-max-on])
        raw-budget))
  (define reg (tactics-engine-state-registry st))
  (define ab-st (tactics-engine-state-ability-state st))

  (cond
    [(not (frame-perception? fp))
     (tactics-step-result st '() '() '() (hasheqv) #f #f)]
    [else
     (define owm-sig (extract-owm-tactical-context owm 0)) ; governor-param: 0 frame-invariant OWM belief context signature
     (define eff-goal-dir (or goal-directive (current-tactical-goal-directive)))
     (define prev-reg-memo (hash-ref engine-registry-step-cache-ht st #f))
     (define-values (squad-views needs-det? home-breach?)
       (if (and (vector? prev-reg-memo)
                (= (vector-length prev-reg-memo) 11) ; governor-param: 11-slot registry step memoization record
                (<= 1 (- frame (vector-ref prev-reg-memo 0)) 12) ; governor-param: <=12f (0.54s) exact-state registry reuse ceiling
                (< (vector-ref prev-reg-memo 1) 2) ; governor-param: <=2 hits per live registry evaluation
                (equal? intent (vector-ref prev-reg-memo 3))
                (equal? ally-upgrades (vector-ref prev-reg-memo 4))
                (= (length chokes) (vector-ref prev-reg-memo 5))
                (equal? owm-sig (vector-ref prev-reg-memo 6))
                (goal-directive-tactical-memo-compatible? eff-goal-dir (vector-ref prev-reg-memo 10))
                (fp-registry-inputs-identical? fp (vector-ref prev-reg-memo 2)))
           (begin
             (vector-set! prev-reg-memo 1 (add1 (vector-ref prev-reg-memo 1)))
             (values (vector-ref prev-reg-memo 7)
                     (vector-ref prev-reg-memo 8)
                     (vector-ref prev-reg-memo 9)))
           (let-values ([(svs nd? hb?)
                         (step-squad-registry! reg fp owm intent
                                               #:ally-upgrades ally-upgrades
                                               #:chokes chokes
                                               #:goal-directive eff-goal-dir)])
             (if (not hb?)
                 (hash-set! engine-registry-step-cache-ht st
                            (vector frame 0 fp intent ally-upgrades (length chokes) owm-sig svs nd? hb? eff-goal-dir))
                 (hash-remove! engine-registry-step-cache-ht st))
             (values svs nd? hb?))))
     (define cur-mem-sig
       (for/list ([sv (in-list squad-views)])
         (cons (squad-view-id sv) (squad-view-unit-tags sv))))
     (define prev-cache (hash-ref engine-membership-cache-ht st #f))
     (define mem-unchanged?
       (and (vector? prev-cache)
            (equal? cur-mem-sig (vector-ref prev-cache 0))))
     (unless mem-unchanged?
       (assert-squads-pairwise-disjoint! reg squad-views))
     (define cam-reqs
       (compute-squad-camera-requests fp squad-views home-breach? effects))
     (define batches
       (step-squad-micro! reg ab-st fp squad-views budget oledger
                          #:ally-upgrades ally-upgrades
                          #:effects effects))
     (when (pair? batches)
       (assert-disjoint-squad-commands! reg batches))
     (when commit-ledger?
       (record-batches-in-order-ledger! oledger batches (fairplay-tactical-budget-frame budget)))
     (define cg-map (fairplay-tactical-budget-assigned-control-groups budget))
     (define cg-sync
       (if (and mem-unchanged? (equal? cg-map (vector-ref prev-cache 1)))
           (vector-ref prev-cache 2)
           (let ([sync (build-control-group-sync squad-views budget)])
             (hash-set! engine-membership-cache-ht st (vector cur-mem-sig cg-map sync))
             sync)))
     (tactics-step-result st
                          batches
                          cam-reqs
                          squad-views
                          cg-sync
                          needs-det?
                          home-breach?)]))
